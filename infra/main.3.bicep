targetScope = 'resourceGroup'

param sourceDNSZoneName string //'test.adb.eu-frankfurt-1.oraclecloud.com'


// ########################################################################
// DNS
// ########################################################################

resource pdns 'Microsoft.Network/privateDnsZones@2024-06-01' = {
  name: sourceDNSZoneName
  location: 'Global'
}

resource apexARecord 'Microsoft.Network/privateDnsZones/A@2024-06-01' = {
  name: '@'
  parent: pdns
  properties: {
    aRecords: [
      {
        ipv4Address: '10.0.0.4'
      }
    ]
    ttl: 30
  }
}

