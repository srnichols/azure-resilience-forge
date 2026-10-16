// ---------------------------------------------------------------------------
// Partner ACR scope-map module — Phase-11 Slice C2
// ---------------------------------------------------------------------------
// Provisions a least-privilege scope map for a single partner. Each registered
// partner gets one scope map that restricts container-image push / pull to a
// per-partner repository prefix (`partner/{partnerId}/*`).
//
// The control-plane invokes this module at runtime (via ARM template deploy
// or Azure SDK) when a partner is registered through the catalog. It is NOT
// invoked from `control-plane.bicep` — the control-plane provisions ACR with
// `acrSku` and decides per-tenant scope-map lifecycle through its own service.
//
// Pre-requisite: parent ACR must be Premium SKU (scope maps are not available
// on Basic / Standard). The control-plane fast-fails partner registration if
// the registry is not Premium.
//
// Layer: infrastructure module (data-access analogue). Holds no business
// rules — `partnerId` is sanitized by the calling service before deploy.
// ---------------------------------------------------------------------------

@description('Name of the parent Azure Container Registry (must be Premium SKU).')
param acrName string

@description('Partner identifier from the catalog. Used in scope-map name and repository prefix. Must match ^[a-z0-9][a-z0-9-]{2,30}[a-z0-9]$.')
@minLength(4)
@maxLength(32)
param partnerId string

@description('Human-readable description shown in the Azure portal.')
param scopeMapDescription string = 'Forge partner scope map — restricts pull/push to partner/${partnerId}/*'

// Scope-map name limits: 5–50 chars, [a-zA-Z0-9-_]. `partner-` prefix keeps
// scope maps grouped and visually distinct from any user-managed maps.
var scopeMapName = 'partner-${partnerId}'
var repositoryPrefix = 'partner/${partnerId}'

resource acr 'Microsoft.ContainerRegistry/registries@2025-04-01' existing = {
  name: acrName
}

resource partnerScopeMap 'Microsoft.ContainerRegistry/registries/scopeMaps@2025-04-01' = {
  parent: acr
  name: scopeMapName
  properties: {
    description: scopeMapDescription
    actions: [
      'repositories/${repositoryPrefix}/*/content/read'
      'repositories/${repositoryPrefix}/*/content/write'
      'repositories/${repositoryPrefix}/*/content/delete'
      'repositories/${repositoryPrefix}/*/metadata/read'
      'repositories/${repositoryPrefix}/*/metadata/write'
    ]
  }
}

output scopeMapId string = partnerScopeMap.id
output scopeMapName string = partnerScopeMap.name
output repositoryPrefix string = repositoryPrefix
