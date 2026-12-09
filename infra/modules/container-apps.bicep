@description('Azure region for Container Apps')
param location string

@description('Resource tags including SecurityControl=Ignore and CostControl=Ignore')
param tags object

@description('User-Assigned Managed Identity name')
param managedIdentityName string

@description('Azure Container Registry name')
param containerRegistryName string

@description('Container Apps Managed Environment name')
param containerAppsEnvName string

@description('Container App name for api-bff')
param containerAppName string

@description('Log Analytics Workspace resource ID')
param logAnalyticsWorkspaceId string

@description('Application Insights Connection String')
param appInsightsConnectionString string

@description('Key Vault URI')
param keyVaultUri string

@description('Key Vault name')
param keyVaultName string

@description('Storage Account name')
param storageAccountName string

@description('HorizonDB cluster FQDN')
param horizonDbEndpoint string

@description('HorizonDB read-only replica endpoint FQDN')
param horizonDbReadonlyEndpoint string = ''

@description('HorizonDB cluster resource name')
param horizonDbClusterName string = ''

@description('HorizonDB administrator login')
param horizonDbAdminLogin string = 'hdbadmin'

@secure()
@description('HorizonDB administrator password')
param horizonDbAdminPassword string = ''

@description('Whether the container app already exists')
param apiBffExists bool = false

var enforcedTags = union(tags, {
  SecurityControl: 'Ignore'
  CostControl: 'Ignore'
})

var serviceTags = union(enforcedTags, {
  'azd-service-name': 'api-bff'
})

resource managedIdentity 'Microsoft.ManagedIdentity/userAssignedIdentities@2023-01-31' = {
  name: managedIdentityName
  location: location
  tags: enforcedTags
}

resource containerRegistry 'Microsoft.ContainerRegistry/registries@2023-07-01' = {
  name: containerRegistryName
  location: location
  tags: enforcedTags
  sku: {
    name: 'Basic'
  }
  properties: {
    adminUserEnabled: false
    publicNetworkAccess: 'Enabled'
  }
}

// AcrPull role assignment for User-Assigned Managed Identity
var acrPullRoleId = subscriptionResourceId('Microsoft.Authorization/roleDefinitions', '7f951dda-4ed3-4680-a7ca-43fe172d538d')

resource acrPullRoleAssignment 'Microsoft.Authorization/roleAssignments@2022-04-01' = {
  name: guid(containerRegistry.id, managedIdentity.id, acrPullRoleId)
  scope: containerRegistry
  properties: {
    principalId: managedIdentity.properties.principalId
    principalType: 'ServicePrincipal'
    roleDefinitionId: acrPullRoleId
  }
}

// Storage Blob Data Contributor role assignment for User-Assigned Managed Identity
resource existingStorage 'Microsoft.Storage/storageAccounts@2023-05-01' existing = {
  name: storageAccountName
}

var storageBlobContributorRoleId = subscriptionResourceId('Microsoft.Authorization/roleDefinitions', 'ba92f5b4-2d11-453d-a403-e96b0029c9fe')

resource storageRoleAssignment 'Microsoft.Authorization/roleAssignments@2022-04-01' = {
  name: guid(existingStorage.id, managedIdentity.id, storageBlobContributorRoleId)
  scope: existingStorage
  properties: {
    principalId: managedIdentity.properties.principalId
    principalType: 'ServicePrincipal'
    roleDefinitionId: storageBlobContributorRoleId
  }
}

// Key Vault Secrets User role assignment for User-Assigned Managed Identity
resource existingKeyVault 'Microsoft.KeyVault/vaults@2023-07-01' existing = {
  name: keyVaultName
}

var kvSecretsUserRoleId = subscriptionResourceId('Microsoft.Authorization/roleDefinitions', '4633458b-17de-408a-b874-0445c86b69e6')

resource kvRoleAssignment 'Microsoft.Authorization/roleAssignments@2022-04-01' = {
  name: guid(existingKeyVault.id, managedIdentity.id, kvSecretsUserRoleId)
  scope: existingKeyVault
  properties: {
    principalId: managedIdentity.properties.principalId
    principalType: 'ServicePrincipal'
    roleDefinitionId: kvSecretsUserRoleId
  }
}

resource existingLogAnalytics 'Microsoft.OperationalInsights/workspaces@2023-09-01' existing = {
  name: last(split(logAnalyticsWorkspaceId, '/'))
}

resource containerAppsEnv 'Microsoft.App/managedEnvironments@2024-03-01' = {
  name: containerAppsEnvName
  location: location
  tags: enforcedTags
  properties: {
    appLogsConfiguration: {
      destination: 'log-analytics'
      logAnalyticsConfiguration: {
        customerId: existingLogAnalytics.properties.customerId
        sharedKey: existingLogAnalytics.listKeys().primarySharedKey
      }
    }
  }
}

resource existingApp 'Microsoft.App/containerApps@2024-03-01' existing = if (apiBffExists) {
  name: containerAppName
}

var effectiveImage = apiBffExists ? existingApp!.properties.template.containers[0].image : 'mcr.microsoft.com/azuredocs/containerapps-helloworld:latest'

resource containerApp 'Microsoft.App/containerApps@2024-03-01' = {
  name: containerAppName
  location: location
  tags: serviceTags
  identity: {
    type: 'UserAssigned'
    userAssignedIdentities: {
      '${managedIdentity.id}': {}
    }
  }
  properties: {
    managedEnvironmentId: containerAppsEnv.id
    configuration: {
      activeRevisionsMode: 'Single'
      ingress: {
        external: true
        targetPort: 8080
        transport: 'auto'
        allowInsecure: false
      }
      secrets: empty(horizonDbAdminPassword) ? [] : [
        {
          name: 'horizondb-admin-password'
          value: horizonDbAdminPassword
        }
      ]
      registries: [
        {
          server: containerRegistry.properties.loginServer
          identity: managedIdentity.id
        }
      ]
    }
    template: {
      containers: [
        {
          name: 'api-bff'
          image: effectiveImage
          resources: {
            cpu: json('0.5')
            memory: '1Gi'
          }
          env: [
            {
              name: 'PORT'
              value: '8080'
            }
            {
              name: 'AZURE_CLIENT_ID'
              value: managedIdentity.properties.clientId
            }
            {
              name: 'APPLICATIONINSIGHTS_CONNECTION_STRING'
              value: appInsightsConnectionString
            }
            {
              name: 'AZURE_KEY_VAULT_URI'
              value: keyVaultUri
            }
            {
              name: 'AZURE_STORAGE_ACCOUNT_NAME'
              value: storageAccountName
            }
            {
              name: 'HORIZONDB_ENDPOINT'
              value: horizonDbEndpoint
            }
            {
              name: 'HORIZONDB_READONLY_ENDPOINT'
              value: horizonDbReadonlyEndpoint
            }
            {
              name: 'HORIZONDB_CLUSTER_NAME'
              value: horizonDbClusterName
            }
            {
              name: 'HORIZONDB_USER'
              value: horizonDbAdminLogin
            }
            {
              name: 'HORIZONDB_DBNAME'
              value: 'postgres'
            }
            {
              name: 'HORIZONDB_PASSWORD'
              secretRef: empty(horizonDbAdminPassword) ? null : 'horizondb-admin-password'
            }
            {
              name: 'MANDATORY_TAGS'
              value: 'SecurityControl=Ignore,CostControl=Ignore'
            }
          ]
        }
      ]
      scale: {
        minReplicas: 1
        maxReplicas: 5
      }
    }
  }
  dependsOn: [
    acrPullRoleAssignment
  ]
}

output managedIdentityId string = managedIdentity.id
output managedIdentityClientId string = managedIdentity.properties.clientId
output containerRegistryName string = containerRegistry.name
output containerRegistryLoginServer string = containerRegistry.properties.loginServer
output containerAppName string = containerApp.name
output containerAppUri string = 'https://${containerApp.properties.configuration.ingress.fqdn}'
output containerAppImageName string = effectiveImage
