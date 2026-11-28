// ============================================================================
// Forge Control Plane Infrastructure
// ----------------------------------------------------------------------------
// Deploys the full control-plane stack. One template serves the demo (demoMode on, resilienceTier none) and a private
// deployment (demoMode off; production uses resilienceTier zone), and the parameters choose between them:
//   • Azure Cosmos DB with the containers the app expects (CosmosContainerFactory), by resilience tier: serverless in
//     one region for the demo (none), or provisioned with database-level autoscale, zone redundancy and 30-day
//     continuous backup (zone). Public network access and local authentication are off in every environment, and
//     outside demo mode the app identity also holds the native Data Contributor role.
//   • Container Apps Environment + Container App, from minReplicas to 5 replicas: minReplicas defaults to 2 for
//     tier zone (which refuses less), 1 in prod and 0 elsewhere. In demo mode without built-in authentication the
//     ingress is sealed to an IP allow-list (`demoAllowedIpRanges`).
//   • Outside demo mode only: a virtual network with private DNS zones (control-plane-network.bicep); private endpoints
//     for Cosmos DB (control-plane-private-access.bicep), Key Vault and Blob storage, with the zone groups that write
//     their DNS records; and the Container Apps environment inside that network, on a Consumption workload profile,
//     zone redundant with tier zone. The app starts after its private access exists, and its ingress stays external.
//   • Azure Container Registry (SKU parameterized — Premium in prod, Basic elsewhere)
//   • Application Insights + Log Analytics workspace
//   • Key Vault, with the manifest signing key, and the seal storage account, with the manifest seals (immutable,
//     versioned); public network access is disabled on both in every environment
//   • User-assigned Managed Identity with RBAC
//   • Optional (persistDataProtectionKeys): a shared Data Protection key ring in Blob Storage,
//     wrapped by Key Vault. Needs private network access to both, which only the private deployment has.
//   • A configuration guard: a combination of parameters that cannot work (configurationProblems) fails the deployment
//     with a message that names the parameters.
//
// Naming: globally unique Cosmos/ACR names use a resource-group suffix; other resources keep the Forge environment/region convention.
// ============================================================================

targetScope = 'resourceGroup'

// ----------------------------------------------------------------------------
// Parameters
// ----------------------------------------------------------------------------

@description('Environment short name — used in resource names and tags.')
@allowed(['dev', 'test', 'stg', 'prod'])
param environmentName string

@description('Azure region for all resources.')
param location string = resourceGroup().location

@description('Cosmos DB account name override. Default: a resource-group-unique cosmos-forge-{env}-{suffix}.')
param cosmosAccountName string = take('cosmos-forge-${environmentName}-${uniqueString(resourceGroup().id)}', 44)

@description('Resilience tier of the control plane\'s own state. none: a serverless Cosmos DB account in one region with no backup policy and no zone redundancy, as the demo runs. zone: a provisioned account with database-level autoscale, zone redundancy and 30-day continuous backup, the seal storage account on zone-redundant storage outside prod, and at least two replicas (minReplicas defaults to 2, and a lower value is refused). prod requires zone, and zone is refused in demo mode. An account does not change tier in place: a different tier means a new account, restored into it.')
@allowed(['none', 'zone'])
param resilienceTier string = 'none'

@description('Highest throughput in RU/s that the control plane\'s database autoscales to, shared by its eight containers; it scales between a tenth of it and it. Cosmos DB accepts multiples of 1000 only. Used by tier zone only.')
@allowed([1000, 2000, 3000, 4000, 5000, 6000, 7000, 8000, 9000, 10000])
param cosmosAutoscaleMaxThroughput int = 1000

@description('Address space (CIDR) of the virtual network the control plane runs in outside demo mode, for example 10.40.0.0/24. Required outside demo mode; empty and unused in demo mode.')
param vnetAddressPrefix string = ''

@description('Container Registry name override. Default: a resource-group-unique acrforge{env}{suffix} (no dashes, max 50 chars).')
param containerRegistryName string = take('acrforge${environmentName}${uniqueString(resourceGroup().id)}', 50)

@description('Container Registry SKU. Default: Premium in prod (required for partner scope-maps + tokens), Basic elsewhere to control dev cost.')
@allowed(['Basic', 'Standard', 'Premium'])
param acrSku string = environmentName == 'prod' ? 'Premium' : 'Basic'

@description('Application Insights name override. Default: appi-forge-{env}-{region}.')
param appInsightsName string = 'appi-forge-${environmentName}-${location}'

@description('Container App image. Default: mcr.microsoft.com/dotnet/samples:aspnetapp (placeholder).')
param containerImage string = 'mcr.microsoft.com/dotnet/samples:aspnetapp'

@description('Create the Container App. The Private installer sets this to false for the infrastructure-only bootstrap deployment, then enables it for the real control-plane image. Defaults to true for the demo and all direct Bicep deployments.')
param deployContainerApp bool = true

@description('Minimum Container App replicas. Default: 2 for tier zone; 1 in prod; 0 elsewhere (scale to zero when idle — first request after idle cold-starts). Tier zone refuses a value below 2: with one replica, the loss of its zone takes the app down.')
@minValue(0)
@maxValue(5)
param minReplicas int = resilienceTier == 'zone' ? 2 : (environmentName == 'prod' ? 1 : 0)

@description('Run the control plane as a public demo: in-memory sample data, every visitor signed in as platform.admin, scenario and brand pickers on. Opt-in, and ignored when environmentName is prod.')
param demoMode bool = false

@description('The app runs behind Container Apps built-in authentication (Easy Auth), which passes the signed-in identity to the app in the X-MS-CLIENT-PRINCIPAL header. Demo mode then shows who is signed in, with the demo roles, and treats a request without that identity as anonymous; sign-out also ends the platform session. Turn it on only together with built-in authentication: without it in front of the app, anyone could send the header.')
param platformSignIn bool = false

@description('Microsoft Entra ID directory domain shown in the portal\'s account menu (AzureAd:Domain), for example contoso.onmicrosoft.com. Optional.')
param entraTenantDomain string = ''

@description('Application (client) ID of the Microsoft Entra app registration the portal signs people in with and the API validates tokens for (AzureAd:ClientId). Required outside demo mode: without it the app cannot build its sign-in and answers every request with an error. Empty and unused in demo mode.')
param entraClientId string = ''

@description('ID of the Microsoft Entra tenant (directory) the sign-in and the token validation use (AzureAd:TenantId). Required outside demo mode, like entraClientId; empty and unused in demo mode.')
param entraTenantId string = ''

@description('The ApexCharts license your organization holds for the portal\'s charts, recorded for the Licenses page (Forge:Licensing:ChartsEdition). Community is the free license, for organizations that, together with their parent company, affiliates and any entity under common control, are under $2 million USD in annual revenue, operating budget, funding or equivalent financial resources (non-profits and schools included). At or above that, ApexCharts requires a paid Commercial license, and shipping Forge inside a product that other people use or configure may need an OEM license. Forge does not verify this: it is a record for your administrators and auditors.')
@allowed(['Community', 'Commercial', 'Oem'])
param chartsLicenseEdition string = 'Community'

@description('Source IP ranges (IPv4 CIDR) allowed through the ingress while demo mode runs without built-in authentication (platformSignIn = false). Demo mode signs every caller in as an administrator, so the ingress is then the only gate: leave this empty to seal it, so every request is refused, and open it for a session by adding your address as another Allow rule (az containerapp ingress access-restriction set). Keep each range to /24 or narrower. Every deployment resets the ingress to this list. Ignored outside demo mode and when platformSignIn is on.')
param demoAllowedIpRanges string[] = []

@description('Keep the Data Protection key ring (antiforgery tokens, sign-in cookies, persisted Blazor state) in Blob Storage, wrapped by a Key Vault key, so every replica and revision shares it and it survives restarts. Needs a network path to the private seal storage account and Key Vault: VNet integration with private endpoints. Without one, leave it off; the keys then stay with each container.')
param persistDataProtectionKeys bool = false

@description('Resource ID of a persistent Log Analytics workspace containing scan results. Empty keeps the feed off.')
param scanResultsWorkspaceResourceId string = ''

@description('Tags applied to every resource.')
param tags object = {}

// ----------------------------------------------------------------------------
// Variables — naming
// ----------------------------------------------------------------------------

var logAnalyticsName = 'log-forge-${environmentName}-${location}'
var containerAppsEnvName = 'cae-forge-${environmentName}-${location}'
var containerAppName = 'ca-forge-cp-${environmentName}-${location}'
var managedIdentityName = 'id-forge-cp-${environmentName}-${location}'
// Key Vault names are globally unique and capped at 24 chars.
var keyVaultName = take('kv-fcp-${environmentName}-${uniqueString(resourceGroup().id)}', 24)
var manifestSigningKeyName = 'forge-manifest-signing'

// Storage account for WORM-sealed Recovery Kit Manifests.
// Storage account names: 3-24 chars, lowercase alphanumeric, globally unique.
var sealStorageAccountName = take('stfgseal${environmentName}${uniqueString(resourceGroup().id, 'manifest-seal')}', 24)
var manifestSealsContainerName = 'manifest-seals'

// Data Protection key ring (persistDataProtectionKeys): one blob in its own container of the seal storage
// account, without the seals' immutability, wrapped by an RSA key in the control plane's Key Vault.
var dataProtectionContainerName = 'dataprotection-keys'
var dataProtectionKeyName = 'forge-dataprotection'

var commonTags = union(tags, {
  Environment: environmentName
  Workload: 'forge-control-plane'
  ManagedBy: 'Bicep'
})

// Demo mode signs every visitor in as an administrator, so prod never gets it; the app also refuses
// it in the Production environment. Deployed environments never run as 'Development',
// which would also turn on the developer exception page for anonymous visitors.
var demoModeEnabled = demoMode && environmentName != 'prod'
var aspNetCoreEnvironment = environmentName == 'prod' ? 'Production' : 'Staging'

var scanResultsWorkspaceParts = split(scanResultsWorkspaceResourceId, '/')
var scanResultsPartsKnown = length(scanResultsWorkspaceParts) > 4
var scanResultsInOwnScope = scanResultsPartsKnown ? (toLower(scanResultsWorkspaceParts[2]) == toLower(subscription().subscriptionId) && toLower(scanResultsWorkspaceParts[4]) == toLower(resourceGroup().name)) : false
var scanResultsEnabled = !empty(scanResultsWorkspaceResourceId) && !demoModeEnabled && !scanResultsInOwnScope

// Combinations of parameters that cannot work, one sentence each that names the parameters; the guard below turns them
// into a failed deployment. They read demoModeEnabled, not demoMode, because prod ignores demo mode.
var configurationProblems = concat(
  resilienceTier == 'zone' && demoModeEnabled ? ['resilienceTier zone is refused in demo mode: turn demoMode off, or use resilienceTier none.'] : [],
  !demoModeEnabled && empty(vnetAddressPrefix) ? ['vnetAddressPrefix is required outside demo mode.'] : [],
  !demoModeEnabled && empty(entraClientId) ? ['entraClientId is required outside demo mode.'] : [],
  !demoModeEnabled && empty(entraTenantId) ? ['entraTenantId is required outside demo mode.'] : [],
  environmentName == 'prod' && resilienceTier != 'zone' ? ['environmentName prod requires resilienceTier zone.'] : [],
  resilienceTier == 'zone' && minReplicas < 2 ? ['minReplicas must be 2 or more with resilienceTier zone, so that the loss of one zone leaves a replica running: raise minReplicas, or use resilienceTier none.'] : []
)

// With no built-in authentication in front of it, a demo-mode app is gated by its ingress.
// Container Apps refuses a source no Allow rule matches, but allows everything when there are no rules,
// so the sealed state is one Allow rule for an address that is never a source: TEST-NET-1 (RFC 5737).
// Keep it in step with the copy the dev deploy scripts re-seal with: a test compares the two.
var sealedIpRange = '192.0.2.1/32'
var ingressGatedByIp = demoModeEnabled && !platformSignIn
var ingressAllowedIpRanges = empty(demoAllowedIpRanges) ? [sealedIpRange] : demoAllowedIpRanges
var ingressIpRules = [for (cidr, i) in ingressAllowedIpRanges: {
  name: cidr == sealedIpRange ? 'sealed' : 'allow-${i}'
  description: cidr == sealedIpRange ? 'Sealed: refuses every request' : 'Demo allow-list'
  ipAddressRange: cidr
  action: 'Allow'
}]

// Cosmos DB containers and their partition keys. They must match CosmosContainerFactory's list in the
// app (and src/bicep/foundation/dev-data-plane/main.bicep): signed in with Entra ID, the app can't create
// a missing container, and a container's partition key can't change after it's created, so a mismatch
// only surfaces when a real deployment fails to start. CosmosContainerParityTests compares the lists.
var cosmosContainers = [
  { name: 'catalogs',    partitionKey: '/type' }
  { name: 'customers',   partitionKey: '/customerId' }
  { name: 'manifests',   partitionKey: '/customerId' }
  { name: 'scenarios',   partitionKey: '/scenarioId' }
  { name: 'cells',       partitionKey: '/customerId' }
  { name: 'operations',  partitionKey: '/customerId' }
  { name: 'plugins',     partitionKey: '/cellId' }
  { name: 'recoveries',  partitionKey: '/customerId' }
]

// Built-in RBAC role definition IDs. There's no Key Vault Secrets User: the app uses Key Vault keys only (Crypto
// User below) and reads no secrets.
var readerRoleId = 'acdd72a7-3385-48ef-bd42-f606fba81ae7'                 // Reader
var logAnalyticsReaderRoleId = '73c42c96-874c-492b-b04d-ab87d138a893'     // Log Analytics Reader
var logAnalyticsDataReaderRoleId = '3b03c2da-16b3-4a49-8834-0f8130efdd3b' // Log Analytics Data Reader
var cosmosDbAccountReaderRoleId = 'fbdf93bf-df7d-467e-a4d2-9458aa1360c8' // Cosmos DB Account Reader Role
var keyVaultCryptoUserRoleId = '12338af0-0e69-4776-bea7-57ae8d297424'    // Key Vault Crypto User (sign / verify with keys)
var storageBlobDataOwnerRoleId = 'b7e6dc6d-f1e8-4753-8033-0f276bb0955b'  // Storage Blob Data Owner (write + legal hold)
var contributorRoleId = 'b24988ac-6180-42a0-ab88-20f7382dd24c'           // Contributor (registry-scoped — used for scope-map CRUD; future: custom role)
var acrPullRoleId = '7f951dda-4ed3-4680-a7ca-43fe172d538d'               // AcrPull (pull container images from the registry)

// ----------------------------------------------------------------------------
// Configuration guard
// ----------------------------------------------------------------------------
// Bicep has no assert. A nested deployment whose only parameter allows 'ok' fails the whole deployment when it is handed
// anything else, and ARM puts the text it was handed in the message. It exists only when configurationProblems is not
// empty, so a valid configuration gets no extra resource, and nothing a caller passes can switch it off: it reads
// variables, not a parameter.
// ----------------------------------------------------------------------------

#disable-next-line no-deployments-resources // inline on purpose: the check has to sit in this file, and a module would be a second file to keep in step with it
resource configurationGuard 'Microsoft.Resources/deployments@2025-04-01' = if (!empty(configurationProblems)) {
  name: 'control-plane-configuration-check'
  properties: {
    mode: 'Incremental'
    template: {
      '$schema': 'https://schema.management.azure.com/schemas/2019-04-01/deploymentTemplate.json#'
      contentVersion: '1.0.0.0'
      parameters: {
        check: {
          type: 'string'
          allowedValues: ['ok']
        }
      }
      resources: []
    }
    parameters: {
      check: {
        value: join(configurationProblems, ' ')
      }
    }
  }
}

// ----------------------------------------------------------------------------
// User-assigned Managed Identity
// ----------------------------------------------------------------------------

resource managedIdentity 'Microsoft.ManagedIdentity/userAssignedIdentities@2024-11-30' = {
  name: managedIdentityName
  location: location
  tags: commonTags
}

module scanResultsAccess 'scan-results-access.bicep' = if (scanResultsEnabled) {
  name: 'scan-results-access'
  scope: resourceGroup(scanResultsPartsKnown ? scanResultsWorkspaceParts[2] : subscription().subscriptionId, scanResultsPartsKnown ? scanResultsWorkspaceParts[4] : resourceGroup().name)
  params: {
    workspaceName: scanResultsPartsKnown ? last(scanResultsWorkspaceParts) : ''
    principalId: managedIdentity.properties.principalId
    roleDefinitionGuid: logAnalyticsDataReaderRoleId
  }
}

// ----------------------------------------------------------------------------
// Log Analytics workspace
// ----------------------------------------------------------------------------

resource logAnalytics 'Microsoft.OperationalInsights/workspaces@2026-03-01' = {
  name: logAnalyticsName
  location: location
  tags: commonTags
  properties: {
    retentionInDays: environmentName == 'prod' ? 90 : 30
    sku: {
      name: 'PerGB2018'
    }
  }
}

// ----------------------------------------------------------------------------
// Application Insights
// ----------------------------------------------------------------------------

resource appInsights 'Microsoft.Insights/components@2020-02-02' = {
  name: appInsightsName
  location: location
  kind: 'web'
  tags: commonTags
  properties: {
    Application_Type: 'web'
    WorkspaceResourceId: logAnalytics.id
    IngestionMode: 'LogAnalytics'
  }
}

// ----------------------------------------------------------------------------
// Azure Container Registry
// ----------------------------------------------------------------------------
// SKU is parameterized: Premium in prod (required for partner scope-maps +
// tokens used by partner provisioning), Basic in dev/test to keep cost low.
// The partner scope-map module
// (`partner-acr-scope.bicep`) is not invoked from this template — the
// control-plane creates one scope map per registered partner at runtime
// when the registry is Premium.
// ----------------------------------------------------------------------------

resource containerRegistry 'Microsoft.ContainerRegistry/registries@2025-04-01' = {
  name: containerRegistryName
  location: location
  tags: commonTags
  sku: {
    name: acrSku
  }
  properties: {
    adminUserEnabled: false
  }
}

// ----------------------------------------------------------------------------
// Key Vault — manifest signing key
// ----------------------------------------------------------------------------
// Hosts the manifest signing key. Real deployments sign with it through
// KeyVaultManifestSigner; demo mode signs in memory and never calls the vault.
// RBAC mode, purge protection on, public network access disabled in every
// environment. The control-plane managed identity gets Key Vault Crypto User below.
// ----------------------------------------------------------------------------

resource keyVault 'Microsoft.KeyVault/vaults@2026-02-01' = {
  name: keyVaultName
  location: location
  tags: commonTags
  properties: {
    sku: {
      family: 'A'
      name: 'standard'
    }
    tenantId: subscription().tenantId
    enableRbacAuthorization: true
    enableSoftDelete: true
    softDeleteRetentionInDays: 90
    enablePurgeProtection: true
    enabledForDeployment: false
    enabledForTemplateDeployment: false
    enabledForDiskEncryption: false
    // Private in every environment (host governance Modify policy enforces this; dev runs in-memory and never calls the vault).
    publicNetworkAccess: 'Disabled'
    networkAcls: {
      defaultAction: 'Deny'
      bypass: 'AzureServices'
    }
  }
}

// Manifest signing key — ECC P-256 (small signatures, fast verify); KeyVaultManifestSigner signs ES256 with it.
resource manifestSigningKey 'Microsoft.KeyVault/vaults/keys@2026-02-01' = {
  parent: keyVault
  name: manifestSigningKeyName
  properties: {
    kty: 'EC'
    curveName: 'P-256'
    keyOps: [
      'sign'
      'verify'
    ]
    attributes: {
      enabled: true
      exportable: false
    }
    rotationPolicy: {
      lifetimeActions: [
        {
          action: {
            type: 'notify'
          }
          trigger: {
            timeBeforeExpiry: 'P30D'
          }
        }
      ]
    }
  }
}

// ----------------------------------------------------------------------------
// WORM seal storage
// ----------------------------------------------------------------------------
// Storage account hosting the `manifest-seals` container with version-level
// immutability enabled. BlobManifestSealStore writes each sealed manifest as
// a versioned blob and stamps a legal hold so it cannot be deleted or
// overwritten until an operator (Storage Blob Data Owner) clears the hold.
//
// Shared-key access is disabled — all access flows through Entra ID and the
// Storage Blob Data Owner role assignment below.
// ----------------------------------------------------------------------------

resource sealStorage 'Microsoft.Storage/storageAccounts@2025-01-01' = {
  name: sealStorageAccountName
  location: location
  tags: commonTags
  sku: {
    name: environmentName == 'prod' ? 'Standard_GZRS' : (resilienceTier == 'zone' ? 'Standard_ZRS' : 'Standard_LRS')
  }
  kind: 'StorageV2'
  properties: {
    accessTier: 'Hot'
    allowBlobPublicAccess: false
    allowSharedKeyAccess: false
    minimumTlsVersion: 'TLS1_2'
    supportsHttpsTrafficOnly: true
    // Private in every environment (host governance Modify policy enforces this).
    publicNetworkAccess: 'Disabled'
    networkAcls: {
      defaultAction: 'Deny'
      bypass: 'AzureServices'
    }
  }
}

resource sealStorageBlobServices 'Microsoft.Storage/storageAccounts/blobServices@2025-01-01' = {
  parent: sealStorage
  name: 'default'
  properties: {
    isVersioningEnabled: true
    deleteRetentionPolicy: {
      enabled: true
      days: environmentName == 'prod' ? 30 : 7
      allowPermanentDelete: false
    }
    containerDeleteRetentionPolicy: {
      enabled: true
      days: environmentName == 'prod' ? 30 : 7
    }
  }
}

resource manifestSealsContainer 'Microsoft.Storage/storageAccounts/blobServices/containers@2025-01-01' = {
  parent: sealStorageBlobServices
  name: manifestSealsContainerName
  properties: {
    publicAccess: 'None'
    defaultEncryptionScope: '$account-encryption-key'
    denyEncryptionScopeOverride: false
    immutableStorageWithVersioning: {
      enabled: true
    }
  }
}

// The app's managed identity already has Storage Blob Data Owner on this account and Key Vault Crypto
// User on the vault (role assignments below), which covers reading and writing the key ring and
// wrapping and unwrapping its keys.
resource dataProtectionContainer 'Microsoft.Storage/storageAccounts/blobServices/containers@2025-01-01' = if (persistDataProtectionKeys) {
  parent: sealStorageBlobServices
  name: dataProtectionContainerName
  properties: {
    publicAccess: 'None'
    defaultEncryptionScope: '$account-encryption-key'
    denyEncryptionScopeOverride: false
  }
}

// Wraps the Data Protection keys at rest. Rotating adds a key version; keys wrapped by older versions
// still unwrap, because each records the version that wrapped it.
resource dataProtectionKey 'Microsoft.KeyVault/vaults/keys@2026-02-01' = if (persistDataProtectionKeys) {
  parent: keyVault
  name: dataProtectionKeyName
  properties: {
    kty: 'RSA'
    keySize: 3072
    keyOps: [
      'wrapKey'
      'unwrapKey'
    ]
    attributes: {
      enabled: true
      exportable: false
    }
    rotationPolicy: {
      lifetimeActions: [
        {
          action: {
            type: 'rotate'
          }
          trigger: {
            timeAfterCreate: 'P1Y'
          }
        }
      ]
    }
  }
}

// ----------------------------------------------------------------------------
// Azure Cosmos DB — the account by resilience tier + the control plane's containers
// ----------------------------------------------------------------------------

resource cosmosAccount 'Microsoft.DocumentDB/databaseAccounts@2026-03-15' = {
  name: cosmosAccountName
  location: location
  tags: commonTags
  kind: 'GlobalDocumentDB'
  properties: {
    databaseAccountOfferType: 'Standard'
    enableAutomaticFailover: true
    consistencyPolicy: {
      defaultConsistencyLevel: 'Session'
    }
    // Serverless is the demo's tier and is single-region; tier zone is provisioned (autoscale is set on the database).
    capabilities: resilienceTier == 'none' ? [
      { name: 'EnableServerless' }
    ] : null
    locations: [
      {
        locationName: location
        failoverPriority: 0
        isZoneRedundant: resilienceTier == 'zone'
      }
    ]
    // Point-in-time restore for 30 days: continuous backup, which the demo's serverless account does not have.
    backupPolicy: resilienceTier == 'zone' ? {
      type: 'Continuous'
      continuousModeProperties: {
        tier: 'Continuous30Days'
      }
    } : null
    // Entra-only and private in every environment (host governance Modify policies enforce both anyway).
    publicNetworkAccess: 'Disabled'
    disableLocalAuth: true
    minimalTlsVersion: 'Tls12'
  }
}

resource cosmosDatabase 'Microsoft.DocumentDB/databaseAccounts/sqlDatabases@2026-03-15' = {
  parent: cosmosAccount
  name: 'forge-control-plane'
  properties: {
    resource: {
      id: 'forge-control-plane'
    }
    // Tier zone: one autoscale maximum shared by the eight containers, none of which sets a throughput of its own.
    options: resilienceTier == 'zone' ? {
      autoscaleSettings: {
        maxThroughput: cosmosAutoscaleMaxThroughput
      }
    } : null
  }
}

@batchSize(1)
resource cosmosContainer 'Microsoft.DocumentDB/databaseAccounts/sqlDatabases/containers@2026-03-15' = [
  for container in cosmosContainers: {
    parent: cosmosDatabase
    name: container.name
    properties: {
      resource: {
        id: container.name
        partitionKey: {
          paths: [container.partitionKey]
          kind: 'Hash'
          version: 2
        }
        indexingPolicy: {
          automatic: true
          indexingMode: 'consistent'
        }
      }
    }
  }
]

// ----------------------------------------------------------------------------
// Private network — outside demo mode
// ----------------------------------------------------------------------------
// Cosmos DB, Key Vault and the seal storage account have public network access disabled in every environment, so a control
// plane that uses them (any host that is not a demo) reaches them through private endpoints in its own virtual network.
// The demo runs in memory, never calls them, and has no network of its own.
// ----------------------------------------------------------------------------

module network 'control-plane-network.bicep' = if (!demoModeEnabled) {
  name: 'control-plane-network'
  params: {
    environmentName: environmentName
    location: location
    vnetAddressPrefix: vnetAddressPrefix
    tags: commonTags
  }
}

// One code path for the account's private endpoint and its data role: a restored account is wired up with the same module.
module cosmosPrivateAccess 'control-plane-private-access.bicep' = if (!demoModeEnabled) {
  name: 'control-plane-cosmos-private-access'
  params: {
    location: location
    cosmosAccountName: cosmosAccount.name
    privateEndpointName: 'pe-forge-cp-cosmos-${environmentName}-${location}'
    privateEndpointSubnetId: network!.outputs.privateEndpointSubnetId
    privateDnsZoneId: network!.outputs.cosmosPrivateDnsZoneId
    dataContributorPrincipalId: managedIdentity.properties.principalId
    tags: commonTags
  }
}

resource keyVaultPrivateEndpoint 'Microsoft.Network/privateEndpoints@2025-09-01' = if (!demoModeEnabled) {
  name: 'pe-forge-cp-kv-${environmentName}-${location}'
  location: location
  tags: commonTags
  properties: {
    subnet: {
      id: network!.outputs.privateEndpointSubnetId
    }
    privateLinkServiceConnections: [
      {
        name: 'vault-connection'
        properties: {
          privateLinkServiceId: keyVault.id
          groupIds: [
            'vault'
          ]
        }
      }
    ]
  }
}

// The zone group writes the endpoint's record into the zone. Without it the name keeps resolving to the public address,
// which is refused.
resource keyVaultPrivateDnsZoneGroup 'Microsoft.Network/privateEndpoints/privateDnsZoneGroups@2025-09-01' = if (!demoModeEnabled) {
  parent: keyVaultPrivateEndpoint
  name: 'default'
  properties: {
    privateDnsZoneConfigs: [
      {
        name: 'vault'
        properties: {
          privateDnsZoneId: network!.outputs.keyVaultPrivateDnsZoneId
        }
      }
    ]
  }
}

resource blobPrivateEndpoint 'Microsoft.Network/privateEndpoints@2025-09-01' = if (!demoModeEnabled) {
  name: 'pe-forge-cp-blob-${environmentName}-${location}'
  location: location
  tags: commonTags
  properties: {
    subnet: {
      id: network!.outputs.privateEndpointSubnetId
    }
    privateLinkServiceConnections: [
      {
        name: 'blob-connection'
        properties: {
          privateLinkServiceId: sealStorage.id
          groupIds: [
            'blob'
          ]
        }
      }
    ]
  }
}

resource blobPrivateDnsZoneGroup 'Microsoft.Network/privateEndpoints/privateDnsZoneGroups@2025-09-01' = if (!demoModeEnabled) {
  parent: blobPrivateEndpoint
  name: 'default'
  properties: {
    privateDnsZoneConfigs: [
      {
        name: 'blob'
        properties: {
          privateDnsZoneId: network!.outputs.blobPrivateDnsZoneId
        }
      }
    ]
  }
}

// ----------------------------------------------------------------------------
// Container Apps Environment
// ----------------------------------------------------------------------------

resource containerAppsEnv 'Microsoft.App/managedEnvironments@2026-01-01' = {
  name: containerAppsEnvName
  location: location
  tags: commonTags
  properties: {
    appLogsConfiguration: {
      destination: 'log-analytics'
      logAnalyticsConfiguration: {
        customerId: logAnalytics.properties.customerId
        sharedKey: logAnalytics.listKeys().primarySharedKey
      }
    }
    // Outside demo mode the environment runs in the virtual network, on a Consumption workload profile. It stays external, so
    // the ingress stays reachable from outside.
    vnetConfiguration: !demoModeEnabled ? {
      infrastructureSubnetId: network!.outputs.environmentSubnetId
      internal: false
    } : null
    workloadProfiles: !demoModeEnabled ? [
      {
        name: 'Consumption'
        workloadProfileType: 'Consumption'
      }
    ] : null
    // Zone redundancy needs the virtual network. Always emitted, because Container Apps cannot change it in place: the
    // demo has always sent an explicit false.
    zoneRedundant: resilienceTier == 'zone' && !demoModeEnabled
  }
}

// ----------------------------------------------------------------------------
// Container App — Forge Control Plane (minReplicas-5 replicas)
// ----------------------------------------------------------------------------

resource containerApp 'Microsoft.App/containerApps@2026-01-01' = if (deployContainerApp) {
  name: containerAppName
  location: location
  tags: commonTags
  identity: {
    type: 'UserAssigned'
    userAssignedIdentities: {
      '${managedIdentity.id}': {}
    }
  }
  // Outside demo mode the app starts only after the private access it reads at start-up exists: the Cosmos endpoint with its DNS
  // record and data role, and the zone groups that write the Key Vault and Blob records (the endpoints alone do not). ARM drops
  // a dependency on a resource that is not deployed, so the demo's deploy order does not change; no demo resource is listed.
  dependsOn: [
    cosmosPrivateAccess
    keyVaultPrivateDnsZoneGroup
    blobPrivateDnsZoneGroup
  ]
  properties: {
    managedEnvironmentId: containerAppsEnv.id
    // Named, not left to a default, because the environment has workload profiles outside demo mode; the demo's environment has none.
    workloadProfileName: !demoModeEnabled ? 'Consumption' : null
    configuration: {
      // Sticky sessions (below) are only accepted in single revision mode, and the resource
      // provider checks the request body, not the app's current mode — so state it explicitly.
      activeRevisionsMode: 'Single'
      ingress: {
        external: true
        targetPort: 8080
        transport: 'http'
        allowInsecure: false
        ipSecurityRestrictions: ingressGatedByIp ? ingressIpRules : null
        // A Blazor Server circuit lives on one replica: keep each browser on it when scaled out.
        stickySessions: {
          affinity: 'sticky'
        }
      }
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
          name: 'forge-control-plane'
          image: containerImage
          resources: {
            cpu: json('0.5')
            memory: '1Gi'
          }
          env: [
            { name: 'ASPNETCORE_ENVIRONMENT',           value: aspNetCoreEnvironment }
            { name: 'Forge__DemoMode',                  value: string(demoModeEnabled) }
            { name: 'Forge__Auth__PlatformSignIn',      value: string(platformSignIn) }
            { name: 'Forge__Licensing__ChartsEdition',  value: chartsLicenseEdition }
            { name: 'AzureAd__Domain',                  value: entraTenantDomain }
            // TLS ends at the ingress: honour X-Forwarded-Proto so the app sees https (HSTS, OIDC redirect URIs).
            { name: 'ASPNETCORE_FORWARDEDHEADERS_ENABLED', value: 'true' }
            // DefaultAzureCredential: use this app's user-assigned identity, and only production credential types.
            { name: 'AZURE_CLIENT_ID',                  value: managedIdentity.properties.clientId }
            { name: 'AZURE_TOKEN_CREDENTIALS',          value: 'prod' }
            { name: 'APPLICATIONINSIGHTS_CONNECTION_STRING', value: appInsights.properties.ConnectionString }
            { name: 'COSMOS_ENDPOINT',                  value: cosmosAccount.properties.documentEndpoint }
            { name: 'COSMOS_DATABASE',                  value: cosmosDatabase.name }
            { name: 'KEYVAULT_URI',                     value: keyVault.properties.vaultUri }
            { name: 'MANIFEST_SIGNING_KEY_NAME',        value: manifestSigningKeyName }
            { name: 'MANIFEST_SEAL_STORAGE_URL',        value: sealStorage.properties.primaryEndpoints.blob }
            { name: 'MANIFEST_SEAL_CONTAINER_NAME',     value: manifestSealsContainerName }
            { name: 'PARTNER_ACR_SUBSCRIPTION_ID',      value: subscription().subscriptionId }
            { name: 'PARTNER_ACR_RESOURCE_GROUP',       value: resourceGroup().name }
            { name: 'PARTNER_ACR_REGISTRY_NAME',        value: acrSku == 'Premium' ? containerRegistry.name : '' }
            // Entra ID sign-in (ForgeAuthentication.cs): the sign-in endpoint of this cloud, and the tenant and the app
            // registration the portal and the API use. Microsoft.Identity.Web needs them to build the sign-in, so outside demo
            // mode the app answers every request with an error without them.
            ...(!demoModeEnabled ? [
              { name: 'AzureAd__Instance',              value: environment().authentication.loginEndpoint }
              { name: 'AzureAd__TenantId',              value: entraTenantId }
              { name: 'AzureAd__ClientId',              value: entraClientId }
              { name: 'AzureAd__ClientCredentials__0__SourceType', value: 'SignedAssertionFromManagedIdentity' }
              { name: 'AzureAd__ClientCredentials__0__ManagedIdentityClientId', value: managedIdentity.properties.clientId }
            ] : [])
            // Shared Data Protection key ring (ForgeDataProtection.cs); without these, keys stay with each container.
            ...(persistDataProtectionKeys ? [
              { name: 'DataProtection__BlobUri',        value: '${sealStorage.properties.primaryEndpoints.blob}${dataProtectionContainer.name}/keys.xml' }
              { name: 'DataProtection__KeyUri',         value: dataProtectionKey!.properties.keyUri }
            ] : [])
            ...(scanResultsEnabled ? [
              { name: 'ScanResults__Source',            value: 'workspace' }
              { name: 'ScanResults__WorkspaceId',       value: scanResultsAccess!.outputs.workspaceCustomerId }
            ] : [])
          ]
          probes: [
            {
              type: 'Liveness'
              httpGet: {
                path: '/health/live'
                port: 8080
              }
              periodSeconds: 30
              failureThreshold: 3
            }
            {
              // Outside demo mode /health/ready checks Cosmos DB, Key Vault and the seal storage account (three remote calls), so
              // a replica takes traffic only when it can use all three; in demo mode it checks none.
              type: 'Readiness'
              httpGet: {
                path: '/health/ready'
                port: 8080
              }
              initialDelaySeconds: 10
              periodSeconds: 10
            }
          ]
        }
      ]
      scale: {
        minReplicas: minReplicas
        maxReplicas: 5
        rules: [
          {
            name: 'http-scaling'
            http: {
              metadata: {
                concurrentRequests: '50'
              }
            }
          }
        ]
      }
    }
  }
}

// ----------------------------------------------------------------------------
// RBAC Role Assignments for Managed Identity
// ----------------------------------------------------------------------------

resource readerRole 'Microsoft.Authorization/roleAssignments@2022-04-01' = {
  name: guid(subscription().id, managedIdentity.id, readerRoleId)
  properties: {
    roleDefinitionId: subscriptionResourceId('Microsoft.Authorization/roleDefinitions', readerRoleId)
    principalId: managedIdentity.properties.principalId
    principalType: 'ServicePrincipal'
  }
}

resource logAnalyticsReaderRole 'Microsoft.Authorization/roleAssignments@2022-04-01' = {
  name: guid(logAnalytics.id, managedIdentity.id, logAnalyticsReaderRoleId)
  scope: logAnalytics
  properties: {
    roleDefinitionId: subscriptionResourceId('Microsoft.Authorization/roleDefinitions', logAnalyticsReaderRoleId)
    principalId: managedIdentity.properties.principalId
    principalType: 'ServicePrincipal'
  }
}

resource cosmosReaderRole 'Microsoft.Authorization/roleAssignments@2022-04-01' = {
  name: guid(cosmosAccount.id, managedIdentity.id, cosmosDbAccountReaderRoleId)
  scope: cosmosAccount
  properties: {
    roleDefinitionId: subscriptionResourceId('Microsoft.Authorization/roleDefinitions', cosmosDbAccountReaderRoleId)
    principalId: managedIdentity.properties.principalId
    principalType: 'ServicePrincipal'
  }
}

// Cosmos DB's data-plane role for the app identity (Cosmos DB Built-in Data Contributor, at account scope) comes with the
// private endpoint, from control-plane-private-access.bicep: the account's own role system is not Azure RBAC, and
// scripts/Grant-ForgeDeployRbac.ps1 delegates every `var ...RoleId = '<guid>'` of this file as an Azure role the deploy
// identity may assign, so the native role stays out of this file's role ids.

// Key Vault Crypto User — required to sign/verify manifests with manifestSigningKey.
resource keyVaultCryptoUserRole 'Microsoft.Authorization/roleAssignments@2022-04-01' = {
  name: guid(keyVault.id, managedIdentity.id, keyVaultCryptoUserRoleId)
  scope: keyVault
  properties: {
    roleDefinitionId: subscriptionResourceId('Microsoft.Authorization/roleDefinitions', keyVaultCryptoUserRoleId)
    principalId: managedIdentity.properties.principalId
    principalType: 'ServicePrincipal'
  }
}

// Storage Blob Data Owner — required to write sealed manifests AND set/clear
// legal holds on the `manifest-seals` container.
resource sealStorageBlobOwnerRole 'Microsoft.Authorization/roleAssignments@2022-04-01' = {
  name: guid(sealStorage.id, managedIdentity.id, storageBlobDataOwnerRoleId)
  scope: sealStorage
  properties: {
    roleDefinitionId: subscriptionResourceId('Microsoft.Authorization/roleDefinitions', storageBlobDataOwnerRoleId)
    principalId: managedIdentity.properties.principalId
    principalType: 'ServicePrincipal'
  }
}

// AcrPull on the Container Registry — required for the Container App's managed
// identity to pull the Forge control-plane image from the registry. Without
// this, swapping the placeholder image for the ACR-hosted image fails with
// an image-pull authorization error.
resource acrPullRole 'Microsoft.Authorization/roleAssignments@2022-04-01' = {
  name: guid(containerRegistry.id, managedIdentity.id, acrPullRoleId)
  scope: containerRegistry
  properties: {
    roleDefinitionId: subscriptionResourceId('Microsoft.Authorization/roleDefinitions', acrPullRoleId)
    principalId: managedIdentity.properties.principalId
    principalType: 'ServicePrincipal'
  }
}

// Contributor on the Container Registry — required to create / delete
// per-partner scope maps via `Microsoft.ContainerRegistry/registries/scopeMaps`.
// Only assigned on Premium registries (scope-maps are unavailable on Basic /
// Standard) so dev / test do not get extra rights. Future: replace with a
// custom role limited to scopeMaps/{read,write,delete} for least privilege.
resource acrScopeMapAdminRole 'Microsoft.Authorization/roleAssignments@2022-04-01' = if (acrSku == 'Premium') {
  name: guid(containerRegistry.id, managedIdentity.id, contributorRoleId)
  scope: containerRegistry
  properties: {
    roleDefinitionId: subscriptionResourceId('Microsoft.Authorization/roleDefinitions', contributorRoleId)
    principalId: managedIdentity.properties.principalId
    principalType: 'ServicePrincipal'
  }
}

// ----------------------------------------------------------------------------
// Outputs
// ----------------------------------------------------------------------------

output cosmosAccountName string = cosmosAccount.name
output cosmosEndpoint string = cosmosAccount.properties.documentEndpoint
output cosmosDatabaseName string = cosmosDatabase.name
output containerAppName string = deployContainerApp ? containerApp!.name : ''
output containerAppFqdn string = deployContainerApp ? containerApp!.properties.configuration.ingress.fqdn : ''
output containerAppUrl string = deployContainerApp ? 'https://${containerApp!.properties.configuration.ingress.fqdn}' : ''
output containerRegistryLoginServer string = containerRegistry.properties.loginServer
output containerRegistrySku string = containerRegistry.sku.name
output appInsightsConnectionString string = appInsights.properties.ConnectionString
output managedIdentityId string = managedIdentity.id
output managedIdentityClientId string = managedIdentity.properties.clientId
output managedIdentityPrincipalId string = managedIdentity.properties.principalId
output keyVaultName string = keyVault.name
output keyVaultUri string = keyVault.properties.vaultUri
output manifestSigningKeyName string = manifestSigningKey.name
output manifestSigningKeyId string = manifestSigningKey.properties.keyUriWithVersion
output manifestSealStorageAccountName string = sealStorage.name
output manifestSealStorageUrl string = sealStorage.properties.primaryEndpoints.blob
output manifestSealContainerName string = manifestSealsContainerName
