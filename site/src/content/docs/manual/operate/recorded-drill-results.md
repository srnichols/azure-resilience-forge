---
title: Recorded drill results
description: Connect a private Forge control plane to recorded validation rows in an existing Log Analytics workspace.
sidebar:
  order: 3
  badge:
    text: Preview
    variant: tip
---

:::caution[Preview]
The reader is implemented and offline-tested, but the project has not yet validated a live workspace in every deployment environment. Connecting the reader does not create a real drill result or prove that a backup is recoverable.
:::

The operations portal can add recorded rows from `BCDRValidationResult_CL` to the existing **DR Reports**, drill confidence, and **Scan coverage** views. The feed reads data; it doesn't run a drill, restore a backup, or publish telemetry.

## Identify the source

The badge on **DR Reports** shows which result source the control plane selected at startup:

| Badge | Meaning |
| --- | --- |
| **Demo data** | Demo mode is on. The portal uses built-in sample drills and simulated values. |
| **Workspace results** | Demo mode is off and the external Log Analytics reader is configured. Recorded rows can appear alongside stored control-plane operations. |
| **Not configured** | Demo mode is off but no workspace is configured. This is a configuration state, not a query failure. |

![Recorded-results source state from startup mode selection through demo data, workspace results, or not configured, then a workspace query that can yield rows, no rows, or a fixed failure reason](../../../../assets/diagrams/recorded-results-source-state.svg)

_Figure: Source selection, empty results, and read failures are separate states._

A workspace query can return no rows. That is different from an unavailable workspace: failures carry a fixed reason and are not shown as an empty history.

## Prerequisites

- A private, non-demo control-plane deployment.
- An existing persistent Log Analytics workspace in a different resource group from the control plane.
- The custom table `BCDRValidationResult_CL` in that workspace.
- A separate drill or evidence pipeline that already writes recorded rows. The public release does not yet publish those rows automatically.
- A deploy identity that may create the table-limited role assignment at the workspace scope.

Use the complete Azure resource ID of the workspace. The workspace customer ID used by the query API is read from the deployed resource by Bicep.

## Enable the reader

Pass the workspace resource ID to the private deployment path:

```powershell
./deploy/Deploy-ControlPlane.ps1 `
  -SubscriptionId $subscriptionId `
  -ResourceGroupName 'rg-forge-control-plane-private' `
  -EnvironmentName stg `
  -Location $location `
  -DeploymentProfile Private `
  -VnetAddressPrefix '10.40.0.0/24' `
  -EntraClientId '<your-entra-app-client-id>' `
  -EntraTenantId '<your-entra-tenant-id>' `
  -EntraTenantDomain '<your-tenant-domain>' `
  -ScanResultsWorkspaceResourceId '<external-log-analytics-workspace-resource-id>'
```

Run the preview first and review the complete diff. Add `-Apply` only after the role, principal, workspace, and table condition are the ones you expected. Demo mode rejects this parameter.

The template grants the control-plane managed identity **Log Analytics Data Reader** at the selected workspace, with data-read actions conditioned to `BCDRValidationResult_CL`. It sets `ScanResults__Source=workspace` and the workspace customer ID on the app. It does not grant a broad workspace Reader role.

## Query and cache settings

| Environment setting | Default | Allowed |
| --- | ---: | ---: |
| `ScanResults__LookbackDays` | 30 days | 1-90 |
| `ScanResults__MaxRows` | 50 | 1-100 |
| `ScanResults__QueryTimeoutSeconds` | 30 seconds | 5-120 |
| `ScanResults__CacheSeconds` | 30 seconds | 0-300 |
| `ScanResults__MaxConcurrentQueries` | 4 | 1-8 |

The default Bicep path sets the source and workspace ID. Set the optional bounded values only when your workload needs different query behavior. Invalid values or an invalid source/mode combination stop the app at startup.

## Verify the result source

1. Query the source table:

   ```kusto
   BCDRValidationResult_CL
   | sort by TimeGenerated desc
   | take 10
   ```

2. Call `https://<container-app-fqdn>/health` and check the `scan-results` entry. A workspace read is `Healthy` or `Degraded`; it never makes `/health/ready` fail.
3. Open **DR Reports** and confirm the **Workspace results** badge.
4. Confirm that a known row appears as a recorded drill. Rows written before scan-module payloads existed remain visible, but have no invented scan coverage.
5. Open a recorded row's scan coverage only when the row contains scan-module results.

A role assignment can take several minutes to propagate. Do not broaden the role or widen its scope while waiting.

## What else reads these rows

:::note[In development]
The reader in the public release feeds the **DR Reports**, confidence, and **Scan coverage** views. The project source that's pending import reads more of the same table: the optional stage-result, measured recovery time, measured recovery point, and score-version columns. The **Recoverability dashboard**, the stage queries, and the `dr_run_evidence` and `dr_recoverability_list` tools use them through the same reader and the same source badge.
:::

Those views copy the recorded score, score version, and measured recovery time and recovery point exactly as stored, and they never recompute them. A row written before those columns existed stays visible, and the view says that no stage results or measurements were recorded. A workspace failure is unavailable, never sample data.

In project source, an explicit post-run script is designed to post one row for a drill that was scored from measurements, once for each validation. It skips a drill that wasn't measured and says why. That script isn't part of the public release yet.

## Failure states

| State | Meaning |
| --- | --- |
| `access-denied` | The identity, scope, condition, or inherited assignments do not permit the table read. |
| `not-found` | The configured workspace or `BCDRValidationResult_CL` was not found. |
| `query-rejected` | Azure Monitor rejected the fixed query. |
| `throttled` | The query service limited the request. |
| `timeout` | The query exceeded its configured timeout. |
| `partial-result` | The service returned an incomplete result; treat it as unavailable. |
| `service-error` | Another sanitized service or client failure occurred. |

Raw row text, workspace identifiers, SDK messages, and KQL text are not exposed in fixed error messages.

## Disable the connection

Remove `-ScanResultsWorkspaceResourceId` and redeploy. Incremental Bicep does not delete an existing role assignment, so an operator must identify and delete only the exact assignment created for this feature. Recheck the workspace and its ancestors before and after removal.

## Related

- [Deployment guide](/azure-resilience-forge/manual/deploy/deployment-guide/)
- [Monitoring](/azure-resilience-forge/manual/operate/monitoring/)
- [Operations portal](/azure-resilience-forge/manual/operate/operations-portal/)
- [Control plane architecture](/azure-resilience-forge/architecture/platform/control-plane/)
- [Recorded-results operator runbook](https://github.com/srnichols/azure-resilience-forge/blob/main/docs/runbooks/scan-results-feed.md)
