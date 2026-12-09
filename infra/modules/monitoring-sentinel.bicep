@description('Azure region for monitoring resources')
param location string

@description('Resource tags including SecurityControl=Ignore and CostControl=Ignore')
param tags object

@description('Log Analytics Workspace name')
param logAnalyticsName string

@description('Application Insights resource name')
param appInsightsName string

@description('Display name for the SaaS Provider Azure Monitor Workbook')
param workbookDisplayName string

var enforcedTags = union(tags, {
  SecurityControl: 'Ignore'
  CostControl: 'Ignore'
})

resource logAnalytics 'Microsoft.OperationalInsights/workspaces@2023-09-01' = {
  name: logAnalyticsName
  location: location
  tags: enforcedTags
  properties: {
    sku: {
      name: 'PerGB2018'
    }
    retentionInDays: 30
    features: {
      enableLogAccessUsingOnlyResourcePermissions: true
    }
  }
}

resource appInsights 'Microsoft.Insights/components@2020-02-02' = {
  name: appInsightsName
  location: location
  kind: 'web'
  tags: enforcedTags
  properties: {
    Application_Type: 'web'
    WorkspaceResourceId: logAnalytics.id
    IngestionMode: 'LogAnalytics'
  }
}

var workbookGuid = guid(resourceGroup().id, 'staff-matching-saas-ops-workbook')

resource saasOpsWorkbook 'Microsoft.Insights/workbooks@2023-06-01' = {
  name: workbookGuid
  location: location
  kind: 'shared'
  tags: enforcedTags
  properties: {
    displayName: workbookDisplayName
    category: 'workbook'
    sourceId: logAnalytics.id
    serializedData: string({
      version: 'Notebook/1.0'
      items: [
        {
          type: 1
          content: {
            json: '## Staff Matching SaaS Control Plane — Performance & Security Workbook\nMonitors HorizonDB DiskANN latency, MCMF Solver throughput, and PII velocity anomalies across Shared Pool RLS and Deployment Stamp tenants.'
          }
          name: 'header'
        }
      ]
      isLocked: false
      fallbackResourceIds: [
        logAnalytics.id
      ]
    })
  }
}

output logAnalyticsWorkspaceId string = logAnalytics.id
output logAnalyticsCustomerId string = logAnalytics.properties.customerId
output appInsightsConnectionString string = appInsights.properties.ConnectionString
output appInsightsInstrumentationKey string = appInsights.properties.InstrumentationKey
output workbookResourceId string = saasOpsWorkbook.id
