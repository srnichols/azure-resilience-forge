// ============================================================================
// Forge Foundation Module: Dev Data Plane (Cosmos DB + Storage)
//
// Deploys at RG scope a low-cost shared-dev data tier:
//   1. Cosmos DB account (Serverless, SQL API) with per-environment containers
//   2. Storage Account (Standard_LRS, Hot, blob-only) with one container
//   3. Diagnostic settings (optional) -> Log Analytics
//   4. RBAC role assignments for the supplied developer principal IDs
//   5. Subscription-scope monthly budget with email alert (cost guardrail)
//
// Design intent:
//   - DEV-ONLY. Public network access is allowed; auth is Entra ID + RBAC
//     (no shared keys returned). Local devs use `az login` -> DefaultAzureCredential.
//   - Serverless Cosmos has no minimum cost; Storage LRS is the cheapest
//     redundancy. Combined estimate <$15/month at typical dev usage.
//   - No private endpoints, no GRS, no PITR, no Defender - those belong
//     to the production data-plane module.
//
// What this module does NOT do:
//   - No production hardening (private endpoints / customer-managed keys)
//   - No data seeding (use Forge.ControlPlane.Seed)
//   - No firewall pinning (rely on RBAC)
// ============================================================================

targetScope = 'resourceGroup'

// ============ PARAMETERS ============

@description('Azure region for both resources. Keep close to dev workstations.')
param location string = resourceGroup().location

@description('Short workload tag used in resource names (3-10 lowercase chars).')
@minLength(3)
@maxLength(10)
param workload string = 'forge'

@description('Environment short code: dev | sbx | shared.')
@allowed(['dev', 'sbx', 'shared'])
param environment string = 'dev'

@description('Principal object IDs that need data-plane access (developer / CI users).')
param dataPlanePrincipalIds array = []

@description('Cosmos containers to create. Each item: { name, partitionKey }. Must match CosmosContainerFactory in the control plane (src/control-plane/src/Forge.ControlPlane/Data/CosmosContainerFactory.cs); CosmosContainerParityTests checks it.')
param cosmosContainers array = [
  {
    name: 'catalogs'
    partitionKey: '/type'
  }
  {
    name: 'customers'
    partitionKey: '/customerId'
  }
  {
    name: 'manifests'
    partitionKey: '/customerId'
  }
  {
    name: 'scenarios'
    partitionKey: '/scenarioId'
  }
  {
    name: 'cells'
    partitionKey: '/customerId'
  }
  {
    name: 'operations'
    partitionKey: '/customerId'
  }
  {
    name: 'plugins'
    partitionKey: '/cellId'
  }
  {
    name: 'recoveries'
    partitionKey: '/customerId'
  }
]

@description('Blob containers to create. Public access is always disabled.')
param blobContainers array = [
  'forge-dev-assets'
  'partner-brand-packages'
  'manifest-fixtures'
]

@description('Resource tags applied to every resource.')
param tags object = {
  workload: 'forge'
  environment: 'dev'
  costCenter: 'engineering'
  managedBy: 'bicep'
  module: 'dev-data-plane'
}

@description('Log Analytics workspace resource ID for diagnostics. Empty to skip.')
param logAnalyticsWorkspaceId string = ''

@description('Monthly budget in USD for this resource group. 0 to skip.')
@minValue(0)
@maxValue(2500)
param monthlyBudgetUsd int = 100

@description('Email addresses for budget threshold alerts.')
param budgetAlertEmails array = []

@description('First day of the budget period. Defaults to the first of the current month (Azure rejects prior months).')
param budgetStartDate string = '${utcNow('yyyy-MM')}-01'

// ============ VARIABLES ============

var nameSuffix = uniqueString(resourceGroup().id, workload, environment)
var cosmosAccountName = toLower('cosmos-${workload}-${environment}-${take(nameSuffix, 6)}')
// Storage account names: 3-24 chars, alphanumeric only.
var storageAccountName = toLower(take('st${workload}${environment}${nameSuffix}', 24))
var databaseName = '${workload}-control-plane'

// Built-in role definition IDs
var cosmosDataContributorRoleId = '00000000-0000-0000-0000-000000000002' // Cosmos DB Built-in Data Contributor
var blobDataContributorRoleId = subscriptionResourceId('Microsoft.Authorization/roleDefinitions', 'ba92f5b4-2d11-453d-a403-e96b0029c9fe') // Storage Blob Data Contributor

// ============ COSMOS DB (SERVERLESS) ============

resource cosmosAccount 'Microsoft.DocumentDB/databaseAccounts@2026-03-15' = {
  name: cosmosAccountName
  location: location
  tags: tags
  kind: 'GlobalDocumentDB'
  properties: {
    databaseAccountOfferType: 'Standard'
    enableFreeTier: false
    enableAutomaticFailover: false
    enableMultipleWriteLocations: false
    disableLocalAuth: true // Entra-only auth — no shared keys
    publicNetworkAccess: 'Enabled'
    capabilities: [
      {
        name: 'EnableServerless'
      }
    ]
    consistencyPolicy: {
      defaultConsistencyLevel: 'Session'
    }
    locations: [
      {
        locationName: location
        failoverPriority: 0
        isZoneRedundant: false
      }
    ]
    backupPolicy: {
      type: 'Periodic'
      periodicModeProperties: {
        backupIntervalInMinutes: 1440
        backupRetentionIntervalInHours: 8
        backupStorageRedundancy: 'Local'
      }
    }
  }
}

resource cosmosDatabase 'Microsoft.DocumentDB/databaseAccounts/sqlDatabases@2026-03-15' = {
  parent: cosmosAccount
  name: databaseName
  properties: {
    resource: {
      id: databaseName
    }
  }
}

resource cosmosContainerResources 'Microsoft.DocumentDB/databaseAccounts/sqlDatabases/containers@2026-03-15' = [for c in cosmosContainers: {
  parent: cosmosDatabase
  name: c.name
  properties: {
    resource: {
      id: c.name
      partitionKey: {
        paths: [c.partitionKey]
        kind: 'Hash'
      }
      indexingPolicy: {
        indexingMode: 'consistent'
        automatic: true
      }
    }
  }
}]

// Grant data-plane RBAC for each developer principal
resource cosmosRoleAssignments 'Microsoft.DocumentDB/databaseAccounts/sqlRoleAssignments@2026-03-15' = [for principalId in dataPlanePrincipalIds: {
  parent: cosmosAccount
  name: guid(cosmosAccount.id, principalId, cosmosDataContributorRoleId)
  properties: {
    roleDefinitionId: '${cosmosAccount.id}/sqlRoleDefinitions/${cosmosDataContributorRoleId}'
    principalId: principalId
    scope: cosmosAccount.id
  }
}]

// ============ STORAGE ACCOUNT (STANDARD_LRS) ============

resource storageAccount 'Microsoft.Storage/storageAccounts@2025-01-01' = {
  name: storageAccountName
  location: location
  tags: tags
  sku: {
    name: 'Standard_LRS'
  }
  kind: 'StorageV2'
  properties: {
    accessTier: 'Hot'
    allowBlobPublicAccess: false
    allowSharedKeyAccess: false // Entra-only
    minimumTlsVersion: 'TLS1_2'
    supportsHttpsTrafficOnly: true
    publicNetworkAccess: 'Enabled'
    encryption: {
      services: {
        blob: {
          enabled: true
          keyType: 'Account'
        }
      }
      keySource: 'Microsoft.Storage'
    }
    networkAcls: {
      defaultAction: 'Allow'
      bypass: 'AzureServices'
    }
  }
}

resource blobService 'Microsoft.Storage/storageAccounts/blobServices@2025-01-01' = {
  parent: storageAccount
  name: 'default'
  properties: {
    deleteRetentionPolicy: {
      enabled: true
      days: 7
    }
    containerDeleteRetentionPolicy: {
      enabled: true
      days: 7
    }
  }
}

resource blobContainerResources 'Microsoft.Storage/storageAccounts/blobServices/containers@2025-01-01' = [for c in blobContainers: {
  parent: blobService
  name: c
  properties: {
    publicAccess: 'None'
  }
}]

// Grant Storage Blob Data Contributor for each developer principal
resource blobRoleAssignments 'Microsoft.Authorization/roleAssignments@2022-04-01' = [for principalId in dataPlanePrincipalIds: {
  scope: storageAccount
  name: guid(storageAccount.id, principalId, blobDataContributorRoleId)
  properties: {
    roleDefinitionId: blobDataContributorRoleId
    principalId: principalId
    principalType: 'User'
  }
}]

// ============ DIAGNOSTICS (optional) ============

#disable-next-line use-recent-api-versions // the newest diagnosticSettings version; its only GA version (2016-09-01) lacks categoryGroup
resource cosmosDiag 'Microsoft.Insights/diagnosticSettings@2021-05-01-preview' = if (!empty(logAnalyticsWorkspaceId)) {
  scope: cosmosAccount
  name: 'diag-cosmos'
  properties: {
    workspaceId: logAnalyticsWorkspaceId
    logs: [
      {
        categoryGroup: 'allLogs'
        enabled: true
      }
    ]
    metrics: [
      {
        category: 'Requests'
        enabled: true
      }
    ]
  }
}

#disable-next-line use-recent-api-versions // the newest diagnosticSettings version; its only GA version (2016-09-01) lacks categoryGroup
resource storageDiag 'Microsoft.Insights/diagnosticSettings@2021-05-01-preview' = if (!empty(logAnalyticsWorkspaceId)) {
  scope: blobService
  name: 'diag-storage-blob'
  properties: {
    workspaceId: logAnalyticsWorkspaceId
    logs: [
      {
        category: 'StorageRead'
        enabled: true
      }
      {
        category: 'StorageWrite'
        enabled: true
      }
      {
        category: 'StorageDelete'
        enabled: true
      }
    ]
    metrics: [
      {
        category: 'Transaction'
        enabled: true
      }
    ]
  }
}

// ============ BUDGET (optional) ============

resource rgBudget 'Microsoft.Consumption/budgets@2026-06-01' = if (monthlyBudgetUsd > 0 && !empty(budgetAlertEmails)) {
  name: 'budget-${workload}-${environment}'
  properties: {
    timePeriod: {
      startDate: budgetStartDate
    }
    timeGrain: 'Monthly'
    amount: monthlyBudgetUsd
    category: 'Cost'
    notifications: {
      actual_80: {
        enabled: true
        operator: 'GreaterThan'
        threshold: 80
        thresholdType: 'Actual'
        contactEmails: budgetAlertEmails
      }
      forecast_100: {
        enabled: true
        operator: 'GreaterThan'
        threshold: 100
        thresholdType: 'Forecasted'
        contactEmails: budgetAlertEmails
      }
    }
  }
}

// ============ OUTPUTS ============

output cosmosAccountName string = cosmosAccount.name
output cosmosEndpoint string = cosmosAccount.properties.documentEndpoint
output cosmosDatabaseName string = cosmosDatabase.name
output storageAccountName string = storageAccount.name
output blobEndpoint string = storageAccount.properties.primaryEndpoints.blob
output blobContainerNames array = blobContainers
