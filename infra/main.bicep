targetScope = 'subscription'

@minLength(1)
@maxLength(64)
@description('Name of the environment for resource naming and azd tagging')
param environmentName string

@minLength(1)
@description('Primary Azure region for all resources')
param location string

@description('Whether the api-bff container app already exists')
param apiBffExists bool = false

@description('Whether to provision a dedicated Azure HorizonDB cluster during base foundation deployment')
param deployHorizonDbCluster bool = true

@description('HorizonDB cluster name (leave empty to auto-generate from environment token)')
param horizonDbClusterName string = ''

@secure()
@description('Optional administrator password for HorizonDB (auto-derived if empty)')
param horizonDbAdminPassword string = ''

@allowed(['production', 'demo'])
param bffExecutionMode string = 'production'

@secure()
param bffAuthSecret string = ''

@secure()
param bffDatabaseUrl string = ''

var abbrs = {
  resourceGroup: 'rg-'
  containerAppsEnv: 'cae-'
  containerApp: 'ca-'
  containerRegistry: 'cr'
  logAnalytics: 'log-'
  appInsights: 'appi-'
  keyVault: 'kv-'
  storageAccount: 'st'
  managedIdentity: 'id-'
  horizonDb: 'hdb-'
}

var resourceToken = toLower(uniqueString(subscription().id, environmentName, location))

// Mandatory tags requested by user to prevent organization policy auto-stop
var baseTags = {
  'azd-env-name': environmentName
  SecurityControl: 'Ignore'
  CostControl: 'Ignore'
  'staff-matching-framework': 'v1.0.0'
}

resource rg 'Microsoft.Resources/resourceGroups@2024-03-01' = {
  name: '${abbrs.resourceGroup}staffmatch-${environmentName}'
  location: location
  tags: baseTags
}

module monitoring './modules/monitoring-sentinel.bicep' = {
  name: 'monitoring-sentinel'
  scope: rg
  params: {
    location: location
    tags: baseTags
    logAnalyticsName: '${abbrs.logAnalytics}${resourceToken}'
    appInsightsName: '${abbrs.appInsights}${resourceToken}'
    workbookDisplayName: 'Staff Matching SaaS Ops & Security Workbook (${environmentName})'
  }
}

module security './modules/keyvault-security.bicep' = {
  name: 'keyvault-security'
  scope: rg
  params: {
    location: location
    tags: baseTags
    keyVaultName: '${abbrs.keyVault}${take(resourceToken, 16)}'
    logAnalyticsWorkspaceId: monitoring.outputs.logAnalyticsWorkspaceId
  }
}

module storage './modules/storage.bicep' = {
  name: 'storage'
  scope: rg
  params: {
    location: location
    tags: baseTags
    storageAccountName: '${abbrs.storageAccount}${take(resourceToken, 18)}'
  }
}

var effectiveHorizonDbPassword = !empty(horizonDbAdminPassword) ? horizonDbAdminPassword : 'Hdb!${uniqueString(subscription().id, rg.id, 'horizondb-admin')}9aA#'

module horizondb './modules/horizondb.bicep' = {
  name: 'horizondb'
  scope: rg
  params: {
    location: location
    tags: baseTags
    clusterName: !empty(horizonDbClusterName) ? horizonDbClusterName : '${abbrs.horizonDb}${take(resourceToken, 14)}'
    deployCluster: deployHorizonDbCluster
    administratorLogin: 'hdbadmin'
    administratorLoginPassword: effectiveHorizonDbPassword
  }
}

module containerApps './modules/container-apps.bicep' = {
  name: 'container-apps'
  scope: rg
  params: {
    location: location
    tags: baseTags
    managedIdentityName: '${abbrs.managedIdentity}${resourceToken}'
    containerRegistryName: '${abbrs.containerRegistry}${take(resourceToken, 18)}'
    containerAppsEnvName: '${abbrs.containerAppsEnv}${resourceToken}'
    containerAppName: '${abbrs.containerApp}api-bff-${take(resourceToken, 8)}'
    logAnalyticsWorkspaceId: monitoring.outputs.logAnalyticsWorkspaceId
    appInsightsConnectionString: monitoring.outputs.appInsightsConnectionString
    keyVaultUri: security.outputs.keyVaultUri
    keyVaultName: security.outputs.keyVaultName
    storageAccountName: storage.outputs.storageAccountName
    horizonDbEndpoint: horizondb.outputs.fqdn
    horizonDbReadonlyEndpoint: horizondb.outputs.readonlyEndpoint
    horizonDbClusterName: horizondb.outputs.clusterName
    executionMode: bffExecutionMode
    authSecret: bffAuthSecret
    databaseUrl: bffDatabaseUrl
    apiBffExists: apiBffExists
  }
}

output AZURE_LOCATION string = location
output AZURE_TENANT_ID string = tenant().tenantId
output AZURE_SUBSCRIPTION_ID string = subscription().subscriptionId
output AZURE_RESOURCE_GROUP string = rg.name
output AZURE_CONTAINER_REGISTRY_ENDPOINT string = containerApps.outputs.containerRegistryLoginServer
output AZURE_CONTAINER_REGISTRY_NAME string = containerApps.outputs.containerRegistryName
output SERVICE_API_BFF_NAME string = containerApps.outputs.containerAppName
output SERVICE_API_BFF_URI string = containerApps.outputs.containerAppUri
output SERVICE_API_BFF_IMAGE_NAME string = containerApps.outputs.containerAppImageName
output AZURE_KEY_VAULT_URI string = security.outputs.keyVaultUri
output AZURE_STORAGE_ACCOUNT_NAME string = storage.outputs.storageAccountName
output HORIZONDB_CLUSTER_FQDN string = horizondb.outputs.fqdn
