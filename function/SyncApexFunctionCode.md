# SyncApex Azure Function – Line-by-Line Documentation

This document explains every part of the Azure Function located at `function/SyncApex/index.js`. It is written for readers who may have little or no prior experience with Node.js or the Azure SDK for JavaScript.

---

## 1. Purpose (What the Function Does)

This function listens to Azure Event Grid events that indicate an **apex A record** (`@`) in a **source** Azure Private DNS zone was written (created or updated). When such an event occurs, it:

1. Identifies the source DNS zone and extracts its IP addresses.
2. Maps the first label of the source zone name to a record inside a **central (target) Private DNS zone**.
3. Ensures the corresponding A record (with that label) exists in the target zone with the same IP addresses.
4. Skips doing anything if the target already matches (idempotent behavior).

---

## 2. High-Level Sequence

```mermaid
sequenceDiagram
    autonumber
    participant EG as Event Grid
    participant Func as SyncApex Function
    participant Src as Source Private DNS Zone
    participant Tgt as Target Private DNS Zone

    EG->>Func: Event (apex A write)
    Func->>Func: Parse event + target info
    alt Event contains response body IPs
        Func->>Func: Extract IPs directly
    else No IPs in event
        Func->>Src: Read apex A record
        Src-->>Func: Source IP list
    end
    Func->>Tgt: Read existing labelled A record
    alt Different or missing
        Func->>Tgt: Upsert A record with new IP set
    else Same
        Func-->>EG: Log no-change
    end
```

---

## 3. Control Flow Overview (Logic Decision Graph)

```mermaid
flowchart TD
  A([Start: Event Received]) --> B{Apex A write?}
  B -->|No| Z[End / Skip]
  B -->|Yes| C[Parse target zone ID]
  C --> D[Parse source zone]
  D --> E{Source suffix matches target?}
  E -->|No| Z
  E -->|Yes| F{IPs in event body?}
  F -->|Yes| H[Have IP list]
  F -->|No| G[Fetch source apex]
  G --> H
  H --> I{Any IPs?}
  I -->|No| Z
  I -->|Yes| J[Read target record]
  J --> K{IPs differ?}
  K -->|No| Z
  K -->|Yes| L[Upsert target record]
  L --> Z
```

---

## 4. Environment Inputs

| Name | Required | Purpose |
|------|----------|---------|
| `TARGET_RESOURCE_ID` | Yes | Full Azure resource ID of the **target** Private DNS zone. |
| `TGT_TTL` | No | Optional TTL override (seconds) for target A record. |
| Managed Identity | Yes | Used implicitly via `DefaultAzureCredential` (no secrets). |

> The function does **not** need the source subscription ID in advance; it parses it from the incoming event.

---

## 5. External Libraries Used

| Module | Why It Is Used |
|--------|----------------|
| `@azure/identity` | Provides the `DefaultAzureCredential`, which automatically picks up the Function's managed identity in Azure. |
| `@azure/arm-privatedns` | Azure SDK client for interacting with Private DNS zones and record sets. |

---

## 6. Full Source (Reference Copy)

> This is the version documented below. If you change the original file, line numbers here may drift.

```javascript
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
```

---

## 7. Detailed Explanation by Sections

Below each section of code is explained. (Line numbers refer to the reference copy above.)

### 7.1 Header Comments (Lines 1–6)

Describe what the function does, the trigger type (Event Grid), and which environment variables might be expected. Some variables listed are *legacy / unused* in the current implemented logic (e.g. `TARGET_ZONE_NAME`), because the active implementation relies instead on `TARGET_RESOURCE_ID`.

### 7.2 Imports (Lines 8–9)

```javascript
const { DefaultAzureCredential } = require('@azure/identity');
const { PrivateDnsManagementClient } = require('@azure/arm-privatedns');
```

- `require(...)` loads external modules.
- `DefaultAzureCredential` automatically finds **how to authenticate** (managed identity in Azure, developer CLI login locally, etc.).
- `PrivateDnsManagementClient` is the Azure SDK client for Private DNS operations.

### 7.3 Create Credential Instance (Line 11)

```javascript
const credential = new DefaultAzureCredential();
```

Creates a reusable credential object passed to new service clients.

### 7.4 Client Cache (Lines 13–17)

```javascript
const clientCache = {};
function getClient(subId) {
  if (!subId) throw new Error('Missing subscription id');
  return clientCache[subId] ||= new PrivateDnsManagementClient(credential, subId);
}
```

- Maintains one SDK client per subscription ID (saves time + sockets).
- `||=` operator: assign right side only if left side is currently falsy.
- Throws an error early if no subscription is provided.

### 7.5 Parsers (Lines 19–27)

Two helper functions extract structured info from text strings:

1. `parseZoneResourceId(resourceId)`: Reads a *target zone* resource ID and extracts: subscriptionId, resourceGroup, zoneName.
2. `parseApexEvent(event)`: Reads the event subject (or nested `resourceId`) specifically for an **apex A record** path ending with `/A/@`.

They use **regular expressions** (`/.../i`) to match patterns in the resource ID.

### 7.6 getApex (Lines 29–45)

Reads the apex (`@`) A record from a zone.

- Calls `recordSets.get()` with record type `'A'` and name `'@'`.
- Extracts IPv4 addresses from `rs.aRecords`.
- Sorts them for consistent ordering.
- Handles 404 by returning empty list + default TTL.
- Logs success or failure.

### 7.7 getARecord (Lines 47–61)

Generic version for any relative A record name (e.g. `test1`). Same structure as `getApex` but parameterized by `relativeName`.

### 7.8 upsertARecord (Lines 63–67)

- Builds the request body with `ttl` and array of `aRecords` objects: `{ ipv4Address: ip }`.
- Calls `createOrUpdate` to write the record.

### 7.9 logZoneDetails (Lines 69–81)

- Fetches metadata of the zone (count of record sets, etc.).
- Wrapped in try/catch to avoid failing the whole run if inspection fails.

### 7.10 Main Exported Function (Lines 83–147)

This is what Azure executes when an event arrives.

Key parts:

1. **Logging raw event** (Lines 84–85) – Useful for diagnostics.
2. **Read env + parse target** (Lines 88–91): Pull `TARGET_RESOURCE_ID` and run through `parseZoneResourceId`.
3. **Guard: invalid target** (Line 92): Exit early if parsing fails.
4. **Filter correctness** (Lines 95–99): Ensure the event is an apex A write (operation + path ends with `/A/@`).
5. **Parse source zone** (Lines 101–104) – Using `parseApexEvent`.
6. **Optional zone metadata logging** (Line 105).
7. **Derive mapping label** (Lines 108–112): First label of source zone becomes the record name in target zone. Validates suffix equality.
8. **Extract IPs** (Lines 115–124): Try event body first (saves an API call).
9. **Fallback live read** (Lines 125–128) if no IPs.
10. **Exit if still empty** (Line 129).
11. **Read existing target record** (Lines 132–133).
12. **Compute TTL** (Line 134): Priority: delivery attribute override → env var → existing record TTL → default 3600.
13. **Compare arrays** (Line 135) – Only proceed if any difference.
14. **Upsert** (Lines 137–138) – Create/update record.
15. **Log success** (Line 139).

### 7.11 Comparison Logic Detail (Line 135)

```javascript
const same = targetState.ips.length === ips.length && targetState.ips.every((v,i)=>v===ips[i]);
```

- First checks lengths match.
- Then confirms each IP at the same index is identical. (Earlier sorting ensures ordering is stable.)

### 7.12 Error Handling Philosophy

- Most errors inside helper functions are re-thrown so Event Grid can retry.
- Controlled skips (non-apex, invalid target, no IPs) return early with a log rather than throwing.

---

## 8. Idempotency & Safety

| Aspect | Technique |
|--------|-----------|
| Duplicate events | Safe: identical IP sets produce `[no-change]` log and exit. |
| Partial failures | Exception bubbles out → Event Grid retries. |
| Missing record | 404 is converted to empty state so creation occurs. |
| Ordering differences | IPs sorted before comparison. |

---

## 9. Possible Enhancements

| Idea | Benefit |
|------|---------|
| Structured JSON logging | Easier KQL parsing and dashboards. |
| Propagate deletions (empty apex) | Remove obsolete target records. |
| Support AAAA records | IPv6 compatibility. |
| Conditional ETag updates | Avoid unnecessary overwrite if record changed between read and write. |
| Allowlist of source zones | Additional security boundary. |

---

## 10. Troubleshooting Tips

| Symptom | Likely Cause | Action |
|---------|--------------|--------|
| `[skip] invalid target resource id` | Env var missing or malformed | Confirm `TARGET_RESOURCE_ID` app setting. |
| No updates happening | Event filter mismatch | Verify Event Grid subscription filters. |
| Upserts but wrong label | Source zone naming not ending with target zone | Ensure naming convention or adjust suffix logic. |
| Retried events in Event Grid | Transient API errors | Check Function logs, network throttling, permissions. |

---

## 11. Quick Test Strategy (Local)

1. Run `func start` after setting `TARGET_RESOURCE_ID` in `local.settings.json`.
2. Craft a sample Event Grid JSON payload (matching apex A write) and POST it using a tool like `curl` if you temporarily wrap the handler in an HTTP trigger for local simulation.
3. Observe logs for `[mapping]`, `[responseBodyIps]`, or `[fallback]` messages.

---

## 12. Summary

The `SyncApex` function is a **minimal, resilient, and identity-based** synchronization component that keeps a central private DNS zone in sync with apex records from multiple source zones. Its design focuses on safety (idempotency), clarity (small cohesive helpers), and operational robustness (retry-friendly, skip on invalid cases, fallback strategies).

---

*End of documentation.*
