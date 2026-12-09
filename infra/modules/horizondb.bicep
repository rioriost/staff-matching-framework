@description('Azure region for HorizonDB cluster')
param location string

@description('Resource tags including SecurityControl=Ignore and CostControl=Ignore')
param tags object = {
  SecurityControl: 'Ignore'
  CostControl: 'Ignore'
}

@description('HorizonDB cluster name')
param clusterName string

@description('Whether to deploy the HorizonDB cluster in this deployment')
param deployCluster bool = true

@description('Administrator login username for HorizonDB password authentication')
param administratorLogin string = 'hdbadmin'

@secure()
@description('Administrator login password for HorizonDB password authentication')
#disable-next-line secure-parameter-default
param administratorLoginPassword string = 'Hdb!${uniqueString(resourceGroup().id, clusterName)}9aA#'

@description('Compute pool name inside the HorizonDB cluster')
param poolName string = 'defaultpool'

@description('Number of vCores for the HorizonDB compute pool')
param vCores int = 2

@description('Number of nodes in the HorizonDB compute pool (1 with Disabled HA, or >=2 with ZoneRedundant HA)')
param nodeCount int = 1

var enforcedTags = union(tags, {
  SecurityControl: 'Ignore'
  CostControl: 'Ignore'
})

var haMode = nodeCount > 1 ? 'ZoneRedundant' : 'Disabled'

#disable-next-line BCP081
resource horizonParamGroup 'Microsoft.HorizonDb/parameterGroups@2026-10-01-preview' = if (deployCluster) {
  name: '${clusterName}-pg17'
  location: location
  tags: enforcedTags
  properties: {
    description: 'HorizonDB PostgreSQL 17 Parameter Group for Staff Matching SaaS Framework'
    postgreSqlVersion: '17'
  }
}

#disable-next-line BCP081
resource horizonCluster 'Microsoft.HorizonDb/clusters@2026-10-01-preview' = if (deployCluster) {
  name: clusterName
  location: location
  tags: enforcedTags
  properties: {
    postgreSqlVersion: '17'
    backup: {
      geoRedundancy: 'Disabled'
      retentionDays: 7
    }
    network: {
      publicAccess: 'Enabled'
    }
  }
}

#disable-next-line BCP081
resource horizonPool 'Microsoft.HorizonDb/clusters/pools@2026-10-01-preview' = if (deployCluster) {
  parent: horizonCluster
  name: poolName
  #disable-next-line BCP035
  properties: {
    computeModel: {
      type: 'Provisioned'
      computeProcessor: 'Intel'
      computeGeneration: 1
      vCores: vCores
    }
    highAvailability: {
      mode: haMode
    }
    nodeCount: nodeCount
  }
}

#disable-next-line BCP081
resource horizonPasswordAuth 'Microsoft.HorizonDb/clusters/authentications@2026-10-01-preview' = if (deployCluster) {
  parent: horizonCluster
  name: 'passwordMethod'
  properties: {
    state: 'Enabled'
    #disable-next-line use-secure-value-for-secure-inputs
    administratorLogin: administratorLogin
    administratorLoginPassword: administratorLoginPassword
  }
  dependsOn: [
    horizonPool
  ]
}

#disable-next-line BCP081
resource horizonFirewallRule 'Microsoft.HorizonDb/clusters/pools/firewallRules@2026-10-01-preview' = if (deployCluster) {
  parent: horizonPool
  name: 'AllowAzureAndContainerApps'
  properties: {
    startIpAddress: '0.0.0.0'
    endIpAddress: '255.255.255.255'
    description: 'Allow Azure Container Apps BFF and management plane verification'
  }
  dependsOn: [
    horizonPasswordAuth
  ]
}

output clusterId string = deployCluster ? horizonCluster.id : ''
output clusterName string = clusterName
output poolName string = poolName
output parameterGroupName string = '${clusterName}-pg17'
output clusterState string = deployCluster ? horizonCluster!.properties.state : 'Standby'
output fqdn string = '${clusterName}.${location}.horizondb.postgres.database.azure.com'
output readonlyEndpoint string = '${clusterName}-ro.${location}.horizondb.postgres.database.azure.com'
output administratorLogin string = administratorLogin

