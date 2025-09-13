targetScope = 'resourceGroup'

// Keep a short prefix for globally unique resources
param prefix string
@description('Primary Azure region for function and supporting resources.')
param location string = 'germanywestcentral'
param targetDNSZoneName string
// param functionRuntime string = '~4'

// Public (unauthenticated) Function deployment: removed Easy Auth parameters & resource for initial setup.

// ########################################################################
// DNS
// ########################################################################

resource pdns 'Microsoft.Network/privateDnsZones@2024-06-01' = {
  name: targetDNSZoneName
  location: 'Global'
}

// ########################################################################
// Monitor
// ########################################################################

resource law 'Microsoft.OperationalInsights/workspaces@2025-02-01' = {
  name: prefix
  location: location
}


// ########################################################################
// Function
// ########################################################################

resource sa 'Microsoft.Storage/storageAccounts@2025-01-01' = {
  name: prefix
  location: location
  sku: {
    name: 'Standard_LRS'
  }
  kind: 'StorageV2'
  properties: {
    minimumTlsVersion: 'TLS1_2'
    allowBlobPublicAccess: false
    supportsHttpsTrafficOnly: true
  }
}

resource sab 'Microsoft.Storage/storageAccounts/blobServices@2025-01-01' = {
  parent: sa
  name: 'default'
}

// Create Container for Function deployment package
resource container 'Microsoft.Storage/storageAccounts/blobServices/containers@2025-01-01' = {
  parent: sab
  name: prefix
}

resource plan 'Microsoft.Web/serverfarms@2024-11-01' = {
  name: prefix
  location: location
  sku: {
      name: 'FC1'
      tier: 'FlexConsumption'
    }
  kind: 'functionapp'
  properties: {
    reserved: true
  }
}

resource functionApp 'Microsoft.Web/sites@2024-11-01' = {
  name: prefix
  location: location
  kind: 'functionapp,linux'
  identity: {
    type: 'SystemAssigned'
  }
  properties: {
    enabled: true
    hostNameSslStates: [
      {
        name: '${prefix}.azurewebsites.net'
        sslState: 'Disabled'
        hostType: 'Standard'
      }
      {
        name: '${prefix}.scm.azurewebsites.net'
        sslState: 'Disabled'
        hostType: 'Repository'
      }
    ]
    serverFarmId: plan.id
    functionAppConfig: {
      deployment: {
        storage: {
          type: 'blobcontainer'
          value: 'https://${prefix}.blob.${environment().suffixes.storage}/${prefix}'
          authentication: {
            type: 'systemassignedidentity'
          }
        }
      }
      runtime: {
        name: 'node'
        version: '20'
      }
      scaleAndConcurrency: {
        maximumInstanceCount: 100
        instanceMemoryMB: 2048
      }
    }
    httpsOnly: true
    publicNetworkAccess: 'Enabled'
    storageAccountRequired: false
    // siteConfig: {
    //   appSettings: union(baseAppSettings, aiSettings)
    //   linuxFxVersion: 'NODE|18-lts'
    //   ftpsState: 'Disabled'
    // }
  }
  dependsOn: [
    sa
    appInsights
    law
  ]
}

resource siteconfig 'Microsoft.Web/sites/config@2024-11-01' = {
  parent: functionApp
  name: 'web'
  // location: location
  properties: {
    publicNetworkAccess: 'Enabled'
  }
}

resource appServiceLogging 'Microsoft.Web/sites/config@2020-06-01' = {
  parent: functionApp
  name: 'appsettings'
  properties: {
    APPINSIGHTS_INSTRUMENTATIONKEY: appInsights.properties.InstrumentationKey
    APPLICATIONINSIGHTS_CONNECTION_STRING: appInsights.properties.ConnectionString
    // Identity-based Azure Functions host storage settings
    AzureWebJobsStorage__accountName: sa.name
    AzureWebJobsStorage__credential: 'managedidentity'
    AzureWebJobsStorage__blobServiceUri: 'https://${sa.name}.blob.${environment().suffixes.storage}'
    AzureWebJobsStorage__queueServiceUri: 'https://${sa.name}.queue.${environment().suffixes.storage}'
    AzureWebJobsStorage__tableServiceUri: 'https://${sa.name}.table.${environment().suffixes.storage}'
    AzureWebJobsSecretStorageType: 'Blob'
    TARGET_RESOURCE_ID: pdns.id
  }
}

resource appInsights 'Microsoft.Insights/components@2020-02-02' = {
  name: prefix
  location: location
  kind: 'web'
  properties: {
    Application_Type: 'web'
    WorkspaceResourceId: law.id
  }
}

resource storageBlobDataOwner 'Microsoft.Authorization/roleAssignments@2022-04-01' = {
  name: guid(sa.id, 'blob-data-owner')
  scope: sa
  properties: {
    roleDefinitionId: resourceId('Microsoft.Authorization/roleDefinitions', 'b7e6dc6d-f1e8-4753-8033-0f276bb0955b') // Storage Blob Data Owner
    principalId: functionApp.identity.principalId
    principalType: 'ServicePrincipal'
  }
}

resource monitoringMetricsPublisher 'Microsoft.Authorization/roleAssignments@2022-04-01' = {
  name: guid(sa.id, 'Monitoring-Metrics-Publisher')
  scope: appInsights
  properties: {
    roleDefinitionId: resourceId('Microsoft.Authorization/roleDefinitions', '3913510d-42f4-4e42-8a64-420c390055eb') // Monitoring Metrics Publisher
    principalId: functionApp.identity.principalId
    principalType: 'ServicePrincipal'
  }
}

// Grant Private DNS Zone Contributor to the Function's managed identity on the target private DNS zone
resource targetPrivateDNSZoneContrib 'Microsoft.Authorization/roleAssignments@2022-04-01' = {
  name: guid(pdns.id, 'private-dns-contrib')
  scope: pdns
  properties: {                                                                         
    roleDefinitionId: resourceId('Microsoft.Authorization/roleDefinitions', 'b12aa53e-6015-4669-85d0-8515ebb3ae7f') // Private DNS Zone Contributor
    principalId: functionApp.identity.principalId
    principalType: 'ServicePrincipal'
  }
}

resource storageQueueDataContrib 'Microsoft.Authorization/roleAssignments@2022-04-01' = {
  name: guid(sa.id, 'queue-data-contrib')
  scope: sa
  properties: {
    roleDefinitionId: subscriptionResourceId('Microsoft.Authorization/roleDefinitions', '974c5e8b-45b9-4653-ba55-5f855dd0fb88') // Storage Queue Data Contributor
    principalId: functionApp.identity.principalId
    principalType: 'ServicePrincipal'
  }
}

// RBAC: Assign Storage Table Data Contributor for host startup
resource storageTableDataContrib 'Microsoft.Authorization/roleAssignments@2022-04-01' = {
  name: guid(sa.id, 'table-data-contrib')
  scope: sa
  properties: {
    roleDefinitionId: subscriptionResourceId('Microsoft.Authorization/roleDefinitions', '0a9a7e1f-b9d0-4cc4-a60d-0319b160aaa3') // Storage Table Data Contributor
    principalId: functionApp.identity.principalId
    principalType: 'ServicePrincipal'
  }
}

resource functionAppDiagnostics 'Microsoft.Insights/diagnosticSettings@2021-05-01-preview' = {
  name: '${prefix}-func-diag'
  scope: functionApp
  properties: {
    workspaceId: law.id
    logs: [
      for cat in [
        'FunctionAppLogs'
      ]: {
        category: cat
        enabled: true
        retentionPolicy: {
          enabled: false
          days: 0
        }
      }
    ]
    metrics: [
      {
        category: 'AllMetrics'
        enabled: true
        retentionPolicy: {
          enabled: false
          days: 0
        }
      }
    ]
  }
}


