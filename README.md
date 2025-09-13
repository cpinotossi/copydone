# Apex A Record Sync via Event Grid and Azure Function

This project provides an event-driven solution to synchronize the apex A record (`@`) of many *source* Azure Private DNS zones into a *central (hub) target* Private DNS zone. The target zone represents the shared / central (hub) private DNS namespace in a hub-and-spoke (or hybrid hub + on-prem) architecture. Spoke VNets and on-prem DNS forwarders link only to this central zone, so it must always reflect the current apex addresses published by each delegated source zone.

## Central Hub & Spoke DNS Synchronization Context

In modern hub-and-spoke network topologies:

- A single Azure Subscription managed by the Cloud Plattform Team hosts the central VNet (Hub) which is linked to Private DNS zones which are also part of the same Azure Subscription. 
- Spoke VNets and optionally on-premises resolvers will consume this Private DNS zones.
- Services like Oracle Database @ Azure ADB create Azure Private DNS zones inside Spoke Subsciptions  (`<hash>.adb.eu-frankfurt-1.oraclecloud.com`) if VNet integration is used.
- Each of this ADB created Private DNS zones maintains an apex A record (`@`).
- None of this ADB private DNS Zones are linked to the central VNet.

The solution presented here automates the replication of each ADB private DNS zone's apex A record to a *labelled A record* in the central private DNS zone:

Mapping Rule:
`<hash>.adb.eu-frankfurt-1.oraclecloud.com (@ in source)`  -->  `A record named <hash> in <hash>.adb.eu-frankfurt-1.oraclecloud.com`

Example:

- Source zone: `test1.adb.eu-frankfurt-1.oraclecloud.com` (apex `@` has IPs 10.0.0.4, 10.0.0.5)
- Central target zone: `adb.eu-frankfurt-1.oraclecloud.com`
- Resulting record created/updated: `test1.adb.eu-frankfurt-1.oraclecloud.com` as an `A` record (relative name `test1`) inside the central zone with the same IP set.

### High-Level Architecture

```mermaid
flowchart LR
  subgraph Sources
    Z1["test1.ADB_ZONE apex A"] --> EG
    Z2["test2.ADB_ZONE apex A"] --> EG
    Z3["test3.ADB_ZONE apex A"] --> EG
  end
  EG["Event Grid System Topic"] --> AF["Azure Function SyncApex"]
  AF --> HUB[(Central Private DNS Zone)]
  HUB --> V1["Spoke VNet 1"]
  HUB --> V2["Spoke VNet 2"]
  HUB --> ONP["On-Prem DNS Forwarder"]
```

The Event Grid System Topic (subscription-scope) emits `ResourceWriteSuccess` events for apex A record writes which take place if a new ADB is created. 

The `SyncApex` function:

1. Validates the event corresponds to an apex A write.
2. Extracts source zone + IPs (payload or live fetch fallback).
3. Verifies the source zone suffix matches the central target zone.
4. Upserts (create/update) the corresponding labelled A record in the central zone if there is any IP delta.
5. Skips gracefully (idempotent) when no change is required.

---

## Core Functionality

The primary goal is to ensure that the IP addresses associated with the apex A record of a target Private DNS zone are always identical to those of a source zone. This is achieved by:

1. **Event-Driven Trigger**: An Event Grid subscription listens for write events (`Microsoft.Network/privateDnsZones/A/write`) on a specific Private DNS zone's apex A record.
2. **Azure Function Execution**: The event triggers a Node.js Azure Function (`SyncApex`).
3. **Secure and Idempotent Logic**: The function, using a system-assigned managed identity, securely connects to Azure APIs. It compares the source and target apex records and only performs a write operation if they differ, ensuring efficiency.
4. **Secretless Operation**: The function authenticates to both Azure Storage and Azure Private DNS using its managed identity, eliminating the need to store connection strings or secrets in application settings.

## Repository Structure

- `function/`: Contains the Node.js Azure Function project.
  - `SyncApex/index.js`: The core logic for handling events and synchronizing DNS records.
- `infra/`: Contains the Bicep templates for deploying the necessary Azure infrastructure.
  - `main.1.bicep`: Deploys the core infrastructure, including the Function App, App Service Plan, Storage Account, and Application Insights. It also configures the necessary RBAC roles for the function's managed identity.
  - `main.2.bicep`: Deploys the Event Grid subscription that connects the DNS zone events to the function.

## How It Works

```mermaid
sequenceDiagram
    autonumber
    participant User as User/Process
    participant SourceZone as Source Private DNS Zone
    participant EventGrid as Azure Event Grid
    participant FunctionApp as SyncApex Function
    participant TargetZone as Target Private DNS Zone

    User->>SourceZone: Updates Apex A Record
    SourceZone->>EventGrid: Emits 'A/write' event
    EventGrid->>FunctionApp: Triggers function with event payload
    FunctionApp->>FunctionApp: Extracts source IPs from event
    FunctionApp->>TargetZone: Reads current Target Apex A record
    alt Records are different
        FunctionApp->>TargetZone: Updates Target Apex A record
        FunctionApp-->>EventGrid: Returns 200 OK (Sync complete)
    else Records are the same
        FunctionApp-->>EventGrid: Returns 200 OK (No change needed)
    end
```

### Key Features

- **Serverless**: Runs on a consumption-based Azure Functions plan, minimizing cost.
- **Secure by Default**: Uses a system-assigned managed identity for all Azure resource interactions. RBAC roles are precisely scoped to grant least-privilege access.
- **Resilient**: Leverages Event Grid's built-in retry policies for reliable event delivery.
- **Efficient**: The function logic is idempotent, preventing unnecessary writes and API calls.
- **Cross-Subscription**: The function can synchronize zones across different Azure subscriptions.

### Detailed Function Code Walkthrough

A full, line-by-line explanation (aimed at readers without Node.js experience), including diagrams and troubleshooting tips, is available here: [SyncApex Function Documentation](function/SyncApexFunctionCode.md).

## Deployment

Deployment Prerequisites

- Azure CLI >= 2.60
- Functions Core Tools v4
- Node.js 20.x LTS
- Permissions: Ability to create system topic + private DNS + assign RBAC in each subscription used

Deployment is a three-step process.

1. you deploy the core infrastructure.
2. you deploy the function code.
3. you deploy the Event Grid subscription that connects everything.

All steps are considered to be done by the cloud platform team.

### 1. Deploy Bicep Infrastructure (`main.1.bicep`)

This file creates the Function App, Storage Account, DNS Zone, and the necessary role assignments for the managed identity.

```powershell
az login
az account show
# Switch to a subscription which will represent the hub,
az account set -s "sub-ora2az-03" 
# Set variables for your deployment
$prefix = "copydone" # MUST be globally unique
$location = "northeurope"
$targetDNSZoneName = "adb.eu-frankfurt-1.oraclecloud.com"
# az group delete --name $rg --yes
# Deploy the main infrastructure Bicep file
az deployment sub create -n $prefix -l $location -f ./infra/main.1.bicep -p prefix=$prefix targetDNSZoneName=$targetDNSZoneName
```

### 2. Deploy Function App Code

The following commands will package your function code into a zip file and deploy it directly using the Azure CLI. This is more reliable than using `func publish`.

```bash
# Navigate to the function directory
cd function
npm i
# Deploy the zipped package to the Function App
func azure functionapp publish $prefix
# back to root folder
cd ..
```

This command uploads the package and automatically configures the `WEBSITE_RUN_FROM_PACKAGE` setting on the Function App.

### 3. Deploy Event Grid Subscription (`main.2.bicep`)

This final step creates the Event Grid subscription that listens for DNS changes and triggers your function.
The Cloud Platform team will need to ensure that every subscription which will include Oracle Database @ Azure (ADB) includes this Event Grid subscription.
This can be done during the creation of the subscription or via a policy driven approach. A more conservative approach would be to add this by default to each subscription if it is not clear if the subscription is going to include Oracle Database @ Azure (ADB) or not

```powershell
# Retrieve function app principal ID
$functionAppPrincipalId = az functionapp identity show -g $prefix -n $prefix --query principalId -o tsv
# retrieve function app resource ID
$functionAppId = az functionapp show -g $prefix -n $prefix --query id -o tsv
# switch to a different subscription to simulate the case of an spoke subscription
ez account set -s "sub-ora2az-04"
az deployment sub create -l $location -f ./infra/main.2.bicep -p prefix=$prefix functionAppId=$functionAppId targetDNSZoneName=$targetDNSZoneName functionAppPrincipalId=$functionAppPrincipalId functionName="SyncApex"
```

### Test by deploying Source Private DNS Zone (`main.3.bicep`)

We will simplify the test by not creating an Oracle Database @ Azure (ADB) instance, but instead just creating a Private DNS zone that mimics the ADB zone format and adding an apex A record to it. This will trigger the Event Grid and subsequently the function to sync the record to the central zone.

```powershell
# Define the ADB DNS zone name and resource group
$srcPDNSZone1 = "test1.${targetDNSZoneName}"
$srcRgTestName = "$prefix-test1"
# Create resource group
az group create -n $srcRgTestName -l "germanywestcentral"
# Create the source DNS zone with an initial apex A record
az deployment group create -n "test1" -g $srcRgTestName -f infra\main.3.bicep -p sourceDNSZoneName=$srcPDNSZone1
```

After completing these steps, any change to the apex A record of the source zone will automatically trigger the synchronization process.

### Areas to Improve / Hardening

- Add structured logging (JSON) for easier KQL queries
- Add retry/backoff only around idempotent read paths (SDK already retries some transient failures)
- Validate and fail-fast if TARGET_RESOURCE_ID missing / malformed
- Support propagation of deletions (if source apex emptied => remove target record)
- Extend to AAAA records (IPv6) & optional CNAME mapping
- Emit metrics (custom App Insights events for sync latency, change count)

## Cross-Subscription Notes

- main.1.bicep: Deploys target zone + function (subscription A)
- main.2.bicep: Creates Event Grid subscription (can be same or different subscription). Must reference functionAppId and principalId
- main.3.bicep: Source DNS zones can live in arbitrary resource groups/subscriptions. Only writes in those zones generate events (system topic at subscription scope)

## Security & RBAC

Roles granted to the Function identity:

- Private DNS Zone Contributor (target zone) – create/update A records
- Storage Blob Data Owner / Queue Data Contributor / Table Data Contributor – host runtime needs for identity-based storage (host keys, logs, triggers)
- Monitoring Metrics Publisher – emit metrics to Application Insights

Hardening suggestions:

- Add resource locks on DNS + Function after stabilization
- Use a user-assigned identity if rotating principal IDs required

## Cost Considerations

- Function: Pay per execution + GB-s (very small footprint)
- Event Grid: Small per million operations cost
- Private DNS zone: Standard zone pricing
- Log Analytics ingestion: Monitor verbose logging volume; consider sampling or structured compression

## Misc

### Git

~~~powershell
$repoName = "copydone"
gh repo create --public $repoName
git init
git remote -v
git remote add origin https://github.com/cpinotossi/$repoName.git
git status
~~~