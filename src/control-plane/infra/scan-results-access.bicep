targetScope = 'resourceGroup'

@description('Name of the existing Log Analytics workspace containing the scan results.')
param workspaceName string

@description('Principal ID of the control plane managed identity.')
param principalId string

@description('The one table the identity may read.')
param tableName string = 'BCDRValidationResult_CL'

@description('Built-in Log Analytics Data Reader role definition GUID.')
@allowed(['3b03c2da-16b3-4a49-8834-0f8130efdd3b'])
param roleDefinitionGuid string

var tableReadCondition = '( ( !(ActionMatches{\'Microsoft.OperationalInsights/workspaces/tables/data/read\'}) ) OR ( @Resource[Microsoft.OperationalInsights/workspaces/tables:name] StringEquals \'${tableName}\' ) )'

resource workspace 'Microsoft.OperationalInsights/workspaces@2026-03-01' existing = {
  name: workspaceName
}

resource dataReader 'Microsoft.Authorization/roleAssignments@2022-04-01' = {
  name: guid(workspace.id, principalId, roleDefinitionGuid)
  scope: workspace
  properties: {
    roleDefinitionId: subscriptionResourceId('Microsoft.Authorization/roleDefinitions', roleDefinitionGuid)
    principalId: principalId
    principalType: 'ServicePrincipal'
    condition: tableReadCondition
    conditionVersion: '2.0'
  }
}

@description('Workspace customer ID used by the query API.')
output workspaceCustomerId string = workspace.properties.customerId
