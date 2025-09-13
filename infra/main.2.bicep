targetScope = 'subscription'

@description('Azure region for resources')
param location string = 'northeurope'
@description('Short unique prefix for globally unique resources')
param prefix string
@description('Target Private DNS zone name')
param targetDNSZoneName string = 'adb.eu-frankfurt-1.oraclecloud.com'
@description('Resource group name of the existing Function App.')
param functionAppId string
param functionName string
param functionAppPrincipalId string

// Create or ensure resource group
resource rg 'Microsoft.Resources/resourceGroups@2024-03-01' = {
  name: prefix
  location: location
}

// Grant Private DNS Zone Contributor to the Function's managed identity on the target private DNS zone
resource targetPrivateDNSZoneContrib 'Microsoft.Authorization/roleAssignments@2022-04-01' = {
  name: guid(rg.id, 'private-dns-contrib')
  properties: {                                                                         
    roleDefinitionId: resourceId('Microsoft.Authorization/roleDefinitions', 'b12aa53e-6015-4669-85d0-8515ebb3ae7f') // Private DNS Zone Contributor
    principalId: functionAppPrincipalId
    principalType: 'ServicePrincipal'
  }
}

module rgDeployment 'modules/infra.2.bicep' = {
  name: 'rgDeployment'
  scope: rg
  params: {
    prefix: prefix
    functionAppId: functionAppId
    functionName: functionName
    targetDNSZoneName: targetDNSZoneName
  }
}
