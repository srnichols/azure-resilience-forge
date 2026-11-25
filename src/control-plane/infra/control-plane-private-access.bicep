// ============================================================================
// Forge Control Plane — private access to a Cosmos DB account
// ----------------------------------------------------------------------------
// What a Cosmos DB account needs before a control plane in the private network can use it:
//   • a private endpoint (group Sql) in the endpoint subnet, with a DNS zone group, so that the account's name resolves
//     to its private address; and
//   • the built-in Data Contributor role of Cosmos DB's own role system, at account scope, for the principal that runs the
//     app. The account has local authentication off, and an Azure RBAC role does not reach its data.
// control-plane.bicep uses it for its own account. A restored account can be wired up with the same module because a
// restore brings back neither the private endpoint nor the data-plane roles.
// ============================================================================

targetScope = 'resourceGroup'

@description('Azure region for the private endpoint (the region of its virtual network).')
param location string = resourceGroup().location

@description('Name of the Cosmos DB account, which must already exist in this resource group.')
param cosmosAccountName string

@description('Name of the private endpoint, for example pe-forge-cp-cosmos-{env}-{region}.')
param privateEndpointName string

@description('Resource ID of the subnet the private endpoint goes in.')
param privateEndpointSubnetId string

@description('Resource ID of the private DNS zone (privatelink.documents.azure.com) that the endpoint registers in.')
param privateDnsZoneId string

@description('Object ID of the principal that runs the app (the control plane\'s managed identity). It gets Cosmos DB Built-in Data Contributor.')
param dataContributorPrincipalId string

@description('Tags applied to the private endpoint.')
param tags object = {}

// Cosmos DB's own role system, not Azure RBAC: its role definitions live under the account.
var dataContributorDefinition = '00000000-0000-0000-0000-000000000002' // Cosmos DB Built-in Data Contributor

resource cosmosAccount 'Microsoft.DocumentDB/databaseAccounts@2026-03-15' existing = {
  name: cosmosAccountName
}

resource privateEndpoint 'Microsoft.Network/privateEndpoints@2025-09-01' = {
  name: privateEndpointName
  location: location
  tags: tags
  properties: {
    subnet: {
      id: privateEndpointSubnetId
    }
    privateLinkServiceConnections: [
      {
        name: 'sql-connection'
        properties: {
          privateLinkServiceId: cosmosAccount.id
          groupIds: [
            'Sql'
          ]
        }
      }
    ]
  }
}

// Without a zone group nothing writes the endpoint's record into the zone, and the account's name keeps resolving to its
// public address, which is refused.
resource privateDnsZoneGroup 'Microsoft.Network/privateEndpoints/privateDnsZoneGroups@2025-09-01' = {
  parent: privateEndpoint
  name: 'default'
  properties: {
    privateDnsZoneConfigs: [
      {
        name: 'sql'
        properties: {
          privateDnsZoneId: privateDnsZoneId
        }
      }
    ]
  }
}

// Account scope, because the readiness probe is an account-level read and the account holds only the control plane's
// database.
resource dataContributorRole 'Microsoft.DocumentDB/databaseAccounts/sqlRoleAssignments@2026-03-15' = {
  parent: cosmosAccount
  name: guid(cosmosAccount.id, dataContributorPrincipalId, dataContributorDefinition)
  properties: {
    roleDefinitionId: '${cosmosAccount.id}/sqlRoleDefinitions/${dataContributorDefinition}'
    principalId: dataContributorPrincipalId
    scope: cosmosAccount.id
  }
}

output privateEndpointId string = privateEndpoint.id
