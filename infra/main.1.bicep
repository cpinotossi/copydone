targetScope = 'subscription'

@description('Azure region for resources')
param location string = 'northeurope'
@description('Short unique prefix for globally unique resources')
param prefix string
@description('Target Private DNS zone name')
param targetDNSZoneName string = 'adb.eu-frankfurt-1.oraclecloud.com'

// Create or ensure resource group
resource rg 'Microsoft.Resources/resourceGroups@2024-03-01' = {
  name: prefix
  location: location
}

module rgDeployment 'modules/infra.1.bicep' = {
  name: 'rgDeployment'
  scope: rg
  params: {
    prefix: prefix
    location: location
    targetDNSZoneName: targetDNSZoneName
  }
}
