targetScope = 'subscription'

@description('Tenant slug identifier for Dedicated Deployment Stamp')
param tenantSlug string

@description('Tenant display name')
param tenantName string

@description('Azure region for the Dedicated Stamp')
param location string

@description('Whether to also deploy a dedicated HorizonDB cluster inside the tenant stamp')
param deployDedicatedHorizonDb bool = true

var stampToken = toLower(uniqueString(subscription().id, tenantSlug, location))

var stampTags = {
  SecurityControl: 'Ignore'
  CostControl: 'Ignore'
  'staff-matching-managed': 'true'
  'staff-matching-tenant-slug': tenantSlug
  'staff-matching-tenant-name': tenantName
  'staff-matching-isolation-mode': 'DeploymentStamp'
}

resource stampRg 'Microsoft.Resources/resourceGroups@2024-03-01' = {
  name: 'rg-staffmatch-stamp-${tenantSlug}'
  location: location
  tags: stampTags
}

module stampStorage '../modules/storage.bicep' = {
  name: 'stamp-storage-${tenantSlug}'
  scope: stampRg
  params: {
    location: location
    tags: stampTags
    storageAccountName: 'ststamp${take(stampToken, 16)}'
  }
}

module stampHorizonDb '../modules/horizondb.bicep' = {
  name: 'stamp-hdb-${tenantSlug}'
  scope: stampRg
  params: {
    location: location
    tags: stampTags
    clusterName: 'hdb-stamp-${take(stampToken, 12)}'
    deployCluster: deployDedicatedHorizonDb
  }
}

output stampResourceGroupName string = stampRg.name
output stampStorageAccountName string = stampStorage.outputs.storageAccountName
output stampHorizonDbFqdn string = stampHorizonDb.outputs.fqdn
output appliedTags object = stampTags
