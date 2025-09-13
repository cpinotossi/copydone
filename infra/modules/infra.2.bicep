@description('Prefix used for naming (also default event subscription name).')
param prefix string
@description('Resource group name of the existing Function App.')
param functionAppId string
param targetDNSZoneName string = 'adb.eu-frankfurt-1.oraclecloud.com'
param functionName string

var sourceDNSZoneNameFilter = '.${targetDNSZoneName}/A/@'

resource systemTopics 'Microsoft.EventGrid/systemTopics@2025-02-15' = {
  name: prefix
  location: 'global'
  properties: {
    source: subscription().id
    topicType: 'Microsoft.Resources.Subscriptions'
  }
}

resource systemTopics_newApexRecord_name_cptdazadbdns 'Microsoft.EventGrid/systemTopics/eventSubscriptions@2025-04-01-preview' = {
  parent: systemTopics
  name: prefix
  properties: {
    destination: {
      properties: {
        resourceId: '${functionAppId}/functions/${functionName}'
      }
      endpointType: 'AzureFunction'
    }
    filter: {
      subjectEndsWith: sourceDNSZoneNameFilter
      isSubjectCaseSensitive: false
      includedEventTypes: [
        'Microsoft.Resources.ResourceWriteSuccess'
      ]
      enableAdvancedFilteringOnArrays: true
      advancedFilters: [
        {
          values: [
            'MICROSOFT.NETWORK/PRIVATEDNSZONES/A/WRITE'
          ]
          operatorType: 'StringIn'
          key: 'data.operationName'
        }
      ]
    }
    labels: []
    eventDeliverySchema: 'EventGridSchema'
    retryPolicy: {
      maxDeliveryAttempts: 30
      eventTimeToLiveInMinutes: 1440
    }
  }
}




