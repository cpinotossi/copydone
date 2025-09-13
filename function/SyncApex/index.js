// Azure Function: SyncApex - Event Grid -> Apex A record replication using Azure SDK (no az CLI)
// Trigger: Event Grid (native binding)
// Environment variables required:
//  TARGET_ZONE_NAME, TARGET_ZONE_RG, (TARGET_SUBSCRIPTION_ID or AZURE_SUBSCRIPTION_ID)
// Optional: TGT_TTL (default 3600)
// Source subscription id is auto-extracted from the Event Grid event payload.

const { DefaultAzureCredential } = require('@azure/identity');
const { PrivateDnsManagementClient } = require('@azure/arm-privatedns');

const credential = new DefaultAzureCredential();

// step 3: simplified client acquisition with cache
const clientCache = {};
function getClient(subId) {
  if (!subId) throw new Error('Missing subscription id');
  return clientCache[subId] ||= new PrivateDnsManagementClient(credential, subId);
}

// step 2: unified parsers
function parseZoneResourceId(resourceId = '') {
  const m = resourceId.match(/\/subscriptions\/([^\/]+)\/resourceGroups\/([^\/]+)\/providers\/Microsoft\.Network\/privateDnsZones\/([^\/]+)$/i);
  return m && { subscriptionId: m[1], resourceGroup: m[2], zoneName: m[3] };
}
function parseApexEvent(event) {
  const subject = event?.subject || event?.data?.resourceId || '';
  const m = subject.match(/\/subscriptions\/([^\/]+)\/resourceGroups\/([^\/]+)\/providers\/Microsoft\.Network\/privateDnsZones\/([^\/]+)\/A\/@$/i);
  return m && { subscriptionId: m[1], resourceGroup: m[2], zoneName: m[3] };
}

// step 4: compact getApex with concise logging
async function getApex(subId, rg, zone) {
  // ...existing code (used now only for source apex)...
  try {
    const rs = await getClient(subId).recordSets.get(rg, zone, 'A', '@');
    const ips = (rs.aRecords || []).map(r => r.ipv4Address).filter(Boolean).sort();
    console.log(`[getApex] sub=${subId} rg=${rg} zone=${zone} ttl=${rs.ttl} ips=${ips.join(',')}`);
    return { ips, ttl: rs.ttl || 3600 };
  } catch (e) {
    if ((e.statusCode === 404 || e.code === 'NotFound')) {
      console.log(`[getApex] no apex record (404) sub=${subId} zone=${zone}`);
      return { ips: [], ttl: 3600 };
    }
    console.error('[getApex] error', e.message);
    throw e;
  }
}

// New generic A record getter for arbitrary relative name (used for target label)
async function getARecord(subId, rg, zone, relativeName) {
  try {
    const rs = await getClient(subId).recordSets.get(rg, zone, 'A', relativeName);
    const ips = (rs.aRecords || []).map(r => r.ipv4Address).filter(Boolean).sort();
    console.log(`[getARecord] name=${relativeName} sub=${subId} zone=${zone} ttl=${rs.ttl} ips=${ips.join(',')}`);
    return { ips, ttl: rs.ttl || 3600 };
  } catch (e) {
    if (e.statusCode === 404 || e.code === 'NotFound') {
      console.log(`[getARecord] not found name=${relativeName} sub=${subId} zone=${zone}`);
      return { ips: [], ttl: 3600 };
    }
    console.error('[getARecord] error', e.message);
    throw e;
  }
}

// step 5: condensed upsert
async function upsertARecord(subId, rg, zone, relativeName, ips, ttl) {
  const body = { ttl, aRecords: ips.map(ip => ({ ipv4Address: ip })) };
  console.log('[upsertARecord] writing', { subId, rg, zone, relativeName, ttl, ips });
  await getClient(subId).recordSets.createOrUpdate(rg, zone, 'A', relativeName, body);
}

// step 6: zone inspection only when DEBUG
async function logZoneDetails(subId, rg, zone, label) {
  try {
    const z = await getClient(subId).privateZones.get(rg, zone);
    console.log(`[ZoneInspect:${label}]`, {
      id: z.id,
      name: z.name,
      recSets: z.numberOfRecordSets,
      maxRecSets: z.maxNumberOfRecordSets
    });
  } catch (e) {
    console.log(`[ZoneInspect:${label}] failed: ${e.message}`);
  }
}

module.exports = async function (context, event) {
  console.log('EVENT:', JSON.stringify(event, null, 2));
  console.log('BINDING DATA:', JSON.stringify(context.bindingData, null, 2));

  // target resource id (retain existing fallback since step 7 not chosen)
  const deliveryAttributes = event.deliveryAttributes || {};
  const targetResourceId = process.env.TARGET_RESOURCE_ID;
  const targetInfo = parseZoneResourceId(targetResourceId);
  if (!targetInfo) return console.log('[skip] invalid target resource id');
  console.log('[target]', targetInfo);

  const op = event.data?.operationName;
  const rid = event.data?.resourceId || event.subject || '';
  if (!(op === 'Microsoft.Network/privateDnsZones/A/write' && /\/A\/@$/.test(rid))) {
    console.log('[skip] not apex A write', { op, rid });
    return;
  }

  const sourceInfo = parseApexEvent(event);
  if (!sourceInfo) return console.log('[skip] cannot parse source apex info');
  console.log('[source]', sourceInfo);
  await logZoneDetails(sourceInfo.subscriptionId, sourceInfo.resourceGroup, sourceInfo.zoneName, 'source');

  // Derive first label and validate suffix relationship to target zone
  const firstLabel = sourceInfo.zoneName.split('.')[0];
  const remainder = sourceInfo.zoneName.slice(firstLabel.length + 1); // after first label and dot
  if (remainder.toLowerCase() !== targetInfo.zoneName.toLowerCase()) {
    console.log('[skip] source zone does not end with target zone name', { sourceZone: sourceInfo.zoneName, expectedSuffix: targetInfo.zoneName });
    return;
  }
  console.log('[mapping] firstLabel -> target record', { firstLabel, targetZone: targetInfo.zoneName });

  // attempt to read IPs from response body first (same as before)
  let ips = [];
  try {
    const raw = event.data?.properties?.responseBody;
    if (raw) {
      const parsed = typeof raw === 'string' ? JSON.parse(raw) : raw;
      ips = (parsed.properties?.aRecords || []).map(r => r.ipv4Address).filter(Boolean).sort();
      console.log('[responseBodyIps]', ips);
    }
  } catch (e) {
    console.log('[responseBodyParseFail]', e.message);
  }
  if (!ips.length) {
    console.log('[fallback] live apex read (source)');
    const srcState = await getApex(sourceInfo.subscriptionId, sourceInfo.resourceGroup, sourceInfo.zoneName);
    ips = srcState.ips;
  }
  if (!ips.length) return console.log('[skip] no IPs resolved for source apex');

  // Get existing target label record
  const targetState = await getARecord(targetInfo.subscriptionId, targetInfo.resourceGroup, targetInfo.zoneName, firstLabel);
  const ttl = (Number(deliveryAttributes.targetTtl || process.env.TGT_TTL) || targetState.ttl || 3600);
  const same = targetState.ips.length === ips.length && targetState.ips.every((v,i)=>v===ips[i]);
  if (same) return console.log('[no-change]', { firstLabel, ips });

  await upsertARecord(targetInfo.subscriptionId, targetInfo.resourceGroup, targetInfo.zoneName, firstLabel, ips, ttl);
  console.log('[synced-label]', { label: firstLabel, ips, ttl });
};
