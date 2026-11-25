// ============================================================================
// Forge Control Plane — private network
// ----------------------------------------------------------------------------
// The virtual network the control plane runs in outside demo mode, and the private DNS zones that its private endpoints
// register their names in. control-plane.bicep deploys it only when the host is not a demo, and builds the endpoints.
//   • Environment subnet: a /27 delegated to Microsoft.App/environments, for the Container Apps workload profiles
//     environment.
//   • Private endpoint subnet: a /28.
//   • Private DNS zones for Cosmos DB (SQL), Key Vault and Blob storage, each linked to the virtual network.
// Both subnets are carved from vnetAddressPrefix: a /24 holds them and leaves the rest free.
//
// Naming: Forge conventions — vnet-forge-cp-{env}-{region}
// ============================================================================

targetScope = 'resourceGroup'

@description('Environment short name — used in resource names.')
param environmentName string

@description('Azure region for the virtual network.')
param location string = resourceGroup().location

@description('Address space (CIDR) of the virtual network, for example 10.40.0.0/24. It needs room for a /27 and a /28: a /26 or larger.')
param vnetAddressPrefix string

@description('Private DNS zone that the private endpoints of Cosmos DB accounts (SQL API) register in.')
param cosmosPrivateDnsZoneName string = 'privatelink.documents.azure.com'

@description('Private DNS zone that the private endpoints of Key Vault register in.')
param keyVaultPrivateDnsZoneName string = 'privatelink.vaultcore.azure.net'

@description('Private DNS zone that the private endpoints of Blob storage register in. Derived from the storage suffix of the cloud the template runs in.')
param blobPrivateDnsZoneName string = 'privatelink.blob.${environment().suffixes.storage}'

@description('Tags applied to every resource.')
param tags object = {}

var vnetName = 'vnet-forge-cp-${environmentName}-${location}'
var environmentSubnetName = 'snet-containerapps'
var privateEndpointSubnetName = 'snet-private-endpoints'

// A /27 is the smallest subnet a workload profiles environment accepts. The /28 for the private endpoints follows it
// (the second /28 of the range, so the two never overlap).
resource vnet 'Microsoft.Network/virtualNetworks@2025-09-01' = {
  name: vnetName
  location: location
  tags: tags
  properties: {
    addressSpace: {
      addressPrefixes: [
        vnetAddressPrefix
      ]
    }
    subnets: [
      {
        name: environmentSubnetName
        properties: {
          addressPrefix: cidrSubnet(vnetAddressPrefix, 27, 0)
          delegations: [
            {
              name: 'Microsoft.App.environments'
              properties: {
                serviceName: 'Microsoft.App/environments'
              }
            }
          ]
        }
      }
      {
        name: privateEndpointSubnetName
        properties: {
          addressPrefix: cidrSubnet(vnetAddressPrefix, 28, 2)
        }
      }
    ]
  }
}

// Private DNS zones, each linked to the virtual network. The private endpoints add their records through the zone
// groups that control-plane.bicep and control-plane-private-access.bicep create.
resource cosmosPrivateDnsZone 'Microsoft.Network/privateDnsZones@2024-06-01' = {
  name: cosmosPrivateDnsZoneName
  location: 'global'
  tags: tags
}

resource cosmosPrivateDnsZoneLink 'Microsoft.Network/privateDnsZones/virtualNetworkLinks@2024-06-01' = {
  parent: cosmosPrivateDnsZone
  name: 'link-${vnetName}'
  location: 'global'
  tags: tags
  properties: {
    registrationEnabled: false
    virtualNetwork: {
      id: vnet.id
    }
  }
}

resource keyVaultPrivateDnsZone 'Microsoft.Network/privateDnsZones@2024-06-01' = {
  name: keyVaultPrivateDnsZoneName
  location: 'global'
  tags: tags
}

resource keyVaultPrivateDnsZoneLink 'Microsoft.Network/privateDnsZones/virtualNetworkLinks@2024-06-01' = {
  parent: keyVaultPrivateDnsZone
  name: 'link-${vnetName}'
  location: 'global'
  tags: tags
  properties: {
    registrationEnabled: false
    virtualNetwork: {
      id: vnet.id
    }
  }
}

resource blobPrivateDnsZone 'Microsoft.Network/privateDnsZones@2024-06-01' = {
  name: blobPrivateDnsZoneName
  location: 'global'
  tags: tags
}

resource blobPrivateDnsZoneLink 'Microsoft.Network/privateDnsZones/virtualNetworkLinks@2024-06-01' = {
  parent: blobPrivateDnsZone
  name: 'link-${vnetName}'
  location: 'global'
  tags: tags
  properties: {
    registrationEnabled: false
    virtualNetwork: {
      id: vnet.id
    }
  }
}

output vnetId string = vnet.id
output environmentSubnetId string = '${vnet.id}/subnets/${environmentSubnetName}'
output privateEndpointSubnetId string = '${vnet.id}/subnets/${privateEndpointSubnetName}'
output cosmosPrivateDnsZoneId string = cosmosPrivateDnsZone.id
output keyVaultPrivateDnsZoneId string = keyVaultPrivateDnsZone.id
output blobPrivateDnsZoneId string = blobPrivateDnsZone.id
