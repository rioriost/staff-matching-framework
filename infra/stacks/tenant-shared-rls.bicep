@description('Tenant ID (UUID or slug) for Shared Pool + RLS tenant onboarding')
param tenantId string

@description('Tenant display name')
param tenantName string

@description('Existing shared Storage Account name')
param sharedStorageAccountName string

var enforcedTags = {
  SecurityControl: 'Ignore'
  CostControl: 'Ignore'
  'staff-matching-managed': 'true'
  'staff-matching-tenant-id': tenantId
  'staff-matching-isolation-mode': 'SharedPoolRls'
}

resource sharedStorage 'Microsoft.Storage/storageAccounts@2023-05-01' existing = {
  name: sharedStorageAccountName
}

resource blobService 'Microsoft.Storage/storageAccounts/blobServices@2023-05-01' existing = {
  parent: sharedStorage
  name: 'default'
}

resource tenantContainer 'Microsoft.Storage/storageAccounts/blobServices/containers@2023-05-01' = {
  parent: blobService
  name: 'tenant-${toLower(replace(tenantId, '_', '-'))}'
  properties: {
    publicAccess: 'None'
    metadata: {
      tenantId: tenantId
      tenantName: tenantName
      isolationMode: 'SharedPoolRls'
      securityControl: 'Ignore'
      costControl: 'Ignore'
    }
  }
}

output tenantContainerName string = tenantContainer.name
output appliedTags object = enforcedTags
