# Recorded drill results feed

> **Audience:** operators connecting a non-demo Forge control plane to an existing Log Analytics workspace.
>
> **Status:** the reader and table-limited access module are implemented and offline-tested. A live workspace, cross-scope role assignment, and real drill rows remain environment-specific checks.

## Purpose

The control plane can read recorded validation rows from `BCDRValidationResult_CL` and add them to the existing drill operations, confidence, and scan-coverage views. It does not trigger a drill, publish telemetry, or add an MCP, GraphQL, or REST endpoint.

The reader is selected at startup:

| State | Selected when | Portal label | Behavior |
|---|---|---|---|
| `demo` | `Forge:DemoMode` is on | **Demo data** | Uses the built-in sample drills. |
| `workspace` | Demo mode is off and a workspace ID is configured | **Workspace results** | Reads bounded recorded rows from the external workspace. |
| `unconfigured` | Demo mode is off and no workspace is configured | **Not configured** | Returns no recorded rows and does not report a workspace query failure. |

A successful query can legitimately return zero rows. Query failures are unavailable states with fixed reason codes, not empty result sets.

## Prerequisites

- Deploy the control plane with the private, non-demo profile.
- Choose a persistent Log Analytics workspace in a different resource group from the control-plane deployment. The control-plane template deliberately does not wire the reader to its own resource group scope.
- Verify that the workspace has `BCDRValidationResult_CL` and that a separate drill or evidence pipeline already writes rows to it. This public release does not yet publish those rows automatically.
- Use a deploy identity that can create the role assignment at the selected workspace scope. Review cross-subscription access separately.
- Record the complete workspace resource ID, not just the workspace customer ID.

## Configuration

The deployment installer accepts the workspace resource ID and writes it to the Bicep parameter with the same name:

```powershell
./deploy/Deploy-ControlPlane.ps1 `
  -SubscriptionId '<control-plane-subscription-id>' `
  -ResourceGroupName '<control-plane-resource-group>' `
  -EnvironmentName stg `
  -Location '<azure-region>' `
  -DeploymentProfile Private `
  -VnetAddressPrefix '<private-vnet-prefix>' `
  -EntraClientId '<entra-app-client-id>' `
  -EntraTenantId '<entra-tenant-id>' `
  -EntraTenantDomain '<tenant-domain>' `
  -ScanResultsWorkspaceResourceId '<external-workspace-resource-id>'
```

Review the `what-if` before adding `-Apply`. The installer refuses this parameter for the demo profile.

The Bicep parameter is optional and defaults to an empty string. When a valid external scope is supplied, the template:

1. deploys `src/control-plane/infra/scan-results-access.bicep`;
2. grants the control-plane managed identity **Log Analytics Data Reader** only at the selected workspace;
3. conditions table data access to `BCDRValidationResult_CL`; and
4. sets `ScanResults__Source=workspace` and `ScanResults__WorkspaceId=<workspace-customer-id>` on the Container App.

An existing broad `Reader` or `Log Analytics Reader` assignment is additive and defeats the table condition. Check inherited assignments as well as the workspace's direct assignments.

The application accepts these bounded settings:

| Setting | Default | Allowed range |
|---|---:|---:|
| `ScanResults__LookbackDays` | `30` | `1`-`90` |
| `ScanResults__MaxRows` | `50` | `1`-`100` |
| `ScanResults__QueryTimeoutSeconds` | `30` | `5`-`120` |
| `ScanResults__CacheSeconds` | `30` | `0`-`300` |
| `ScanResults__MaxConcurrentQueries` | `4` | `1`-`8` |

Invalid source/mode combinations and values outside these ranges stop the application at startup.

## Review the access diff

Before applying, confirm that the proposed role assignment is:

- **Log Analytics Data Reader** (`3b03c2da-16b3-4a49-8834-0f8130efdd3b`);
- scoped to the intended workspace;
- assigned to the control-plane user-assigned managed identity as `ServicePrincipal`; and
- limited by this condition:

```text
( ( !(ActionMatches{'Microsoft.OperationalInsights/workspaces/tables/data/read'}) ) OR ( @Resource[Microsoft.OperationalInsights/workspaces/tables:name] StringEquals 'BCDRValidationResult_CL' ) )
```

Stop if the diff adds a broad reader role, another table, another identity, or an unexpected scope. A successful template preview does not prove the deploy identity can create the assignment or that role propagation has completed.

## Verify

1. Check the custom table.

   ```kusto
   BCDRValidationResult_CL
   | sort by TimeGenerated desc
   | take 10
   ```

2. Call the control-plane health endpoint. The `scan-results` check appears on `/health`, never gates `/health/ready`, and reports only `Healthy` or `Degraded`.
3. Open **DR Reports** and confirm that the source badge says **Workspace results**.
4. Verify a known recorded operation appears as `dr-validation-recorded`.
5. Open **Scan coverage** only for rows that carry `ScanEngineResults`. Older rows remain visible without invented scan coverage.
6. Treat an empty successful query as “no rows in the selected lookback,” not as evidence that the publisher worked.

Rows without measured RTO or RPO values retain their operation and any scan coverage, but the control plane does not create a confidence result from zero-filled measurements.

## Troubleshoot

| Reason or state | Meaning | Action |
|---|---|---|
| `Not configured` | No workspace reader is configured. | Check the deployment parameter and source selection. |
| `access-denied` | The managed identity cannot read the table under the exact scope and condition. | Check direct and inherited role assignments; do not add a broad Reader role. |
| `not-found` | The workspace or `BCDRValidationResult_CL` was not found. | Check the workspace resource ID and exact table name. |
| `query-rejected` | Azure Monitor rejected the fixed query. | Check table readiness and the deployed application version. |
| `throttled` | Azure Monitor throttled the query. | Wait, then review query volume and configured concurrency. |
| `timeout` | The query exceeded its configured timeout. | Check workspace availability and latency before retrying. |
| `partial-result` | Azure Monitor returned incomplete data. | Treat the read as unavailable, not empty, and retry after the service recovers. |
| `service-error` | Another service or client failure occurred. | Inspect sanitized health and operational telemetry; raw rows and SDK messages are not exposed. |

## Disable and roll back

Remove `-ScanResultsWorkspaceResourceId` and redeploy the reviewed private profile to stop the reader and remove its app settings. An incremental Azure deployment does not delete an existing role assignment.

After deployment, list the role assignments at the selected workspace, identify the single assignment created for this reader by principal, role, condition, and scope, and delete only that assignment. Verify that no unrelated assignment was removed. Do not replace it with a broader Reader role as a rollback shortcut.

## Limits

- The reader supports one workspace and no per-customer query filter. Reassess tenant isolation before multiple customers share that workspace.
- It reads existing evidence. It does not restore a workload, trigger a drill, or prove that a backup can be recovered.
- ScoreV2 is selected separately with `Forge:Scoring:Engine`; it does not recompute a stored workspace confidence result.
- A live role-assignment and query test is still required in each deployment environment even when all offline tests and Bicep checks pass.
