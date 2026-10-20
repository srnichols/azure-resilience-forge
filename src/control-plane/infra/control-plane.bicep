// ============================================================================
// Forge Control Plane Infrastructure — Phase 5A
// ----------------------------------------------------------------------------
// Deploys the full control-plane stack:
//   • Azure Cosmos DB (serverless) with the containers the app expects (CosmosContainerFactory)
//   • Container Apps Environment + Container App (0-5 replicas non-prod, 1-5 prod). In demo mode without
//     built-in authentication the ingress is sealed to an IP allow-list (demoAllowedIpRanges, ADR-023).
//   • Azure Container Registry (SKU parameterized — Premium in prod, Basic elsewhere)
//   • Application Insights + Log Analytics workspace
//   • User-assigned Managed Identity with RBAC
//   • Optional (persistDataProtectionKeys): a shared Data Protection key ring in Blob Storage,
//     wrapped by Key Vault. Needs private network access to both, so it's off until the app runs in a VNet.
//
// Naming: Forge conventions — cosmos-forge-{env}-{region}, ca-forge-cp-{env}-{region}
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

@description('Cosmos DB account name override. Default: cosmos-forge-{env}-{region}.')
param cosmosAccountName string = 'cosmos-forge-${environmentName}-${location}'

@description('Container Registry name override. Default: acrforge{env}{region} (no dashes, max 50 chars).')
param containerRegistryName string = take('acrforge${environmentName}${replace(location, '-', '')}', 50)

@description('Container Registry SKU. Default: Premium in prod (required for partner scope-maps + tokens), Basic elsewhere to control dev cost.')
@allowed(['Basic', 'Standard', 'Premium'])
param acrSku string = environmentName == 'prod' ? 'Premium' : 'Basic'

@description('Application Insights name override. Default: appi-forge-{env}-{region}.')
param appInsightsName string = 'appi-forge-${environmentName}-${location}'

@description('Container App image. Default: mcr.microsoft.com/dotnet/samples:aspnetapp (placeholder).')
param containerImage string = 'mcr.microsoft.com/dotnet/samples:aspnetapp'

@description('Minimum Container App replicas. Default: 1 in prod; 0 elsewhere (scale to zero when idle — first request after idle cold-starts).')
@minValue(0)
@maxValue(5)
param minReplicas int = environmentName == 'prod' ? 1 : 0

@description('Run the control plane as a public demo (ADR-023): in-memory sample data, every visitor signed in as platform.admin, scenario and brand pickers on. Opt-in, and ignored when environmentName is prod.')
param demoMode bool = false

@description('The app runs behind Container Apps built-in authentication (Easy Auth), which passes the signed-in identity to the app in the X-MS-CLIENT-PRINCIPAL header. Demo mode then shows who is signed in, with the demo roles, and treats a request without that identity as anonymous; sign-out also ends the platform session. Turn it on only together with built-in authentication: without it in front of the app, anyone could send the header.')
param platformSignIn bool = false

@description('Microsoft Entra ID directory domain shown in the portal\'s account menu (AzureAd:Domain), for example contoso.onmicrosoft.com. Optional.')
param entraTenantDomain string = ''

@description('The ApexCharts license your organization holds for the portal\'s charts, recorded for the Licenses page (Forge:Licensing:ChartsEdition). Community is the free license, for organizations that, together with their parent company, affiliates and any entity under common control, are under $2 million USD in annual revenue, operating budget, funding or equivalent financial resources (non-profits and schools included). At or above that, ApexCharts requires a paid Commercial license, and shipping Forge inside a product that other people use or configure may need an OEM license. Forge does not verify this: it is a record for your administrators and auditors.')
@allowed(['Community', 'Commercial', 'Oem'])
param chartsLicenseEdition string = 'Community'

@description('Source IP ranges (IPv4 CIDR) allowed through the ingress while demo mode runs without built-in authentication (platformSignIn = false). Demo mode signs every caller in as an administrator, so the ingress is then the only gate: leave this empty to seal it, so every request is refused, and open it for a session by adding your address as another Allow rule (az containerapp ingress access-restriction set). Keep each range to /24 or narrower. Every deployment resets the ingress to this list. Ignored outside demo mode and when platformSignIn is on.')
param demoAllowedIpRanges string[] = []

@description('Keep the Data Protection key ring (antiforgery tokens, sign-in cookies, persisted Blazor state) in Blob Storage, wrapped by a Key Vault key, so every replica and revision shares it and it survives restarts. Needs a network path to the private seal storage account and Key Vault: VNet integration with private endpoints. Without one, leave it off; the keys then stay with each container.')
param persistDataProtectionKeys bool = false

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

// Storage account for WORM-sealed Recovery Kit Manifests (Phase-11 Slice C1).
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
// it in the Production environment (ADR-023). Deployed environments never run as 'Development',
// which would also turn on the developer exception page for anonymous visitors.
var demoModeEnabled = demoMode && environmentName != 'prod'
var aspNetCoreEnvironment = environmentName == 'prod' ? 'Production' : 'Staging'

// With no built-in authentication in front of it, a demo-mode app is gated by its ingress (ADR-023).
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
var cosmosDbAccountReaderRoleId = 'fbdf93bf-df7d-467e-a4d2-9458aa1360c8' // Cosmos DB Account Reader Role
var keyVaultCryptoUserRoleId = '12338af0-0e69-4776-bea7-57ae8d297424'    // Key Vault Crypto User (sign / verify with keys)
var storageBlobDataOwnerRoleId = 'b7e6dc6d-f1e8-4753-8033-0f276bb0955b'  // Storage Blob Data Owner (write + legal hold)
var contributorRoleId = 'b24988ac-6180-42a0-ab88-20f7382dd24c'           // Contributor (registry-scoped — used for scope-map CRUD; future: custom role)
var acrPullRoleId = '7f951dda-4ed3-4680-a7ca-43fe172d538d'               // AcrPull (pull container images from the registry)

// ----------------------------------------------------------------------------
// User-assigned Managed Identity
// ----------------------------------------------------------------------------

resource managedIdentity 'Microsoft.ManagedIdentity/userAssignedIdentities@2024-11-30' = {
  name: managedIdentityName
  location: location
  tags: commonTags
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
// tokens used by Phase-11 Slice C2 partner provisioning), Basic in dev/test
// to keep cost low. The partner scope-map module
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
    // Private in every environment (subscription governance policy enforces this; dev runs in-memory and never calls the vault).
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
// WORM seal storage — Phase-11 Slice C1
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
    name: environmentName == 'prod' ? 'Standard_GZRS' : 'Standard_LRS'
  }
  kind: 'StorageV2'
  properties: {
    accessTier: 'Hot'
    allowBlobPublicAccess: false
    allowSharedKeyAccess: false
    minimumTlsVersion: 'TLS1_2'
    supportsHttpsTrafficOnly: true
    // Private in every environment (subscription governance policy enforces this).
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
// Azure Cosmos DB — Serverless account + the control plane's containers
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
    capabilities: [
      { name: 'EnableServerless' }
    ]
    locations: [
      {
        locationName: location
        failoverPriority: 0
        isZoneRedundant: false
      }
    ]
    // Entra-only and private in every environment (subscription governance policies enforce both anyway).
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
    zoneRedundant: environmentName == 'prod'
  }
}

// ----------------------------------------------------------------------------
// Container App — Forge Control Plane (minReplicas-5 replicas)
// ----------------------------------------------------------------------------

resource containerApp 'Microsoft.App/containerApps@2026-01-01' = {
  name: containerAppName
  location: location
  tags: commonTags
  identity: {
    type: 'UserAssigned'
    userAssignedIdentities: {
      '${managedIdentity.id}': {}
    }
  }
  properties: {
    managedEnvironmentId: containerAppsEnv.id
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
            // Shared Data Protection key ring (ForgeDataProtection.cs); without these, keys stay with each container.
            ...(persistDataProtectionKeys ? [
              { name: 'DataProtection__BlobUri',        value: '${sealStorage.properties.primaryEndpoints.blob}${dataProtectionContainer.name}/keys.xml' }
              { name: 'DataProtection__KeyUri',         value: dataProtectionKey!.properties.keyUri }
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
              // Dependencies (Cosmos outside demo mode) must answer before the replica takes traffic.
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

output cosmosEndpoint string = cosmosAccount.properties.documentEndpoint
output cosmosDatabaseName string = cosmosDatabase.name
output containerAppFqdn string = containerApp.properties.configuration.ingress.fqdn
output containerAppUrl string = 'https://${containerApp.properties.configuration.ingress.fqdn}'
output containerRegistryLoginServer string = containerRegistry.properties.loginServer
output containerRegistrySku string = containerRegistry.sku.name
output appInsightsConnectionString string = appInsights.properties.ConnectionString
output managedIdentityId string = managedIdentity.id
output managedIdentityClientId string = managedIdentity.properties.clientId
output keyVaultName string = keyVault.name
output keyVaultUri string = keyVault.properties.vaultUri
output manifestSigningKeyName string = manifestSigningKey.name
output manifestSigningKeyId string = manifestSigningKey.properties.keyUriWithVersion
output manifestSealStorageAccountName string = sealStorage.name
output manifestSealStorageUrl string = sealStorage.properties.primaryEndpoints.blob
output manifestSealContainerName string = manifestSealsContainerName
