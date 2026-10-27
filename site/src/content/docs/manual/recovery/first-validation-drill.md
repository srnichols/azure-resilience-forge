---
title: First validation drill
description: Run the preview six-stage validation drill pipeline with placeholders and a mock backup plug-in.
sidebar:
  order: 1
  badge:
    text: In development
    variant: caution
---

:::caution[Preview]
This procedure hasn't been validated end to end yet. Commands and parameters may change before the first release.
:::

A validation drill proves that a workload can be restored into an isolated Validation Twin, scanned, tested, scored, and cleaned up. The current PowerShell pipeline is **in development** and has only been exercised with a mock backup plug-in, not with real backup platform restores.

:::note[What has run on real Azure]
The deploy and cleanup ends of this pipeline have run on real Azure in a test subscription. A drill deployed a Validation Twin, stages 2 to 5 ran on the mock plug-in, the score was graded **Simulated** and marked not quotable, and a cleanup then removed the twin in about five minutes. An orphan check found nothing left. Because the mock plug-in supplied stages 2 to 5, that score isn't evidence that anything can be recovered.
:::

Use this page for a controlled non-production drill.

## What the drill does

The driver script runs six stages in order:

| Stage | Name | Purpose |
| --- | --- | --- |
| 1 | Deploy | Deploy an ephemeral Validation Twin |
| 2 | Restore | Restore or simulate backup data into the twin |
| 3 | Integrity | Verify data integrity |
| 4 | Security scan | Run security checks against restored data |
| 5 | Functional | Run smoke tests |
| 6 | Score | Compute a recovery confidence score |

The script accepts `-WhatIf` because it uses PowerShell `SupportsShouldProcess`.

## Parameters

| Parameter | Required | Example |
| --- | --- | --- |
| `SubscriptionId` | Yes | `00000000-0000-0000-0000-000000000000` |
| `Region` | Yes | `eastus2` |
| `SourceCellRg` | Yes | `rg-forge-dev-eastus2` |
| `TwinRg` | Yes | `rg-forge-validation-eastus2` |
| `RunId` | No | `drill-20261001-001` |
| `TtlMinutes` | No | `480` |

`TtlMinutes` must be between 30 and 1440. The default in the script is 480 minutes.

## Preflight

1. Confirm Azure CLI is signed in.

   ```powershell
   az account show --query "{name:name, id:id}" --output table
   ```

2. Set the subscription.

   ```powershell
   az account set --subscription 00000000-0000-0000-0000-000000000000
   ```

3. Confirm the source cell resource group exists.

   ```powershell
   az group show --name rg-forge-dev-eastus2 --query "{name:name, location:location}" --output table
   ```

4. Record the source resource count.

   ```powershell
   $preCount = (az resource list --resource-group rg-forge-dev-eastus2 --query "length(@)" --output tsv)
   Write-Host "Source resource count: $preCount"
   ```

## Run a dry run

```powershell
$runId = "drill-$(Get-Date -Format 'yyyyMMddHHmm')"

pwsh -NoProfile -File .\src\scripts\dr-pipeline\Invoke-DrDrill.ps1 `
  -SubscriptionId "00000000-0000-0000-0000-000000000000" `
  -Region "eastus2" `
  -SourceCellRg "rg-forge-dev-eastus2" `
  -TwinRg "rg-forge-validation-eastus2" `
  -RunId $runId `
  -TtlMinutes 480 `
  -WhatIf
```

Review the stage output. Fix parameter, quota, identity, or template issues before running a live drill.

## Run the drill

```powershell
$runId = "drill-$(Get-Date -Format 'yyyyMMddHHmm')"

pwsh -NoProfile -File .\src\scripts\dr-pipeline\Invoke-DrDrill.ps1 `
  -SubscriptionId "00000000-0000-0000-0000-000000000000" `
  -Region "eastus2" `
  -SourceCellRg "rg-forge-dev-eastus2" `
  -TwinRg "rg-forge-validation-eastus2" `
  -RunId $runId `
  -TtlMinutes 480
```

The script refuses to run if `TwinRg` equals `SourceCellRg`.

## Interpret the result

The last line of the output says how to read the result.

| Signal | Meaning |
| --- | --- |
| Last line says `SIMULATED` | All stages passed, but stages 2 to 5 used the mock plug-in; the score isn't quotable and isn't a recovery result |
| Last line says `UNVERIFIED` | All stages passed, but the plug-in didn't mark its evidence as live; the score isn't a recovery result |
| Last line says `PASSED` | All stages passed, and every stage that feeds the score used live evidence |
| Last line says `FAILED` or `INCOMPLETE` | A stage failed or was skipped; review it and rerun only after remediation |
| Twin resource group remains | The drill driver doesn't remove the twin; run the cleanup script, then confirm the group is gone |
| Source resource count changed | Stop and investigate before rerunning |

## Postflight cleanup

1. Run the cleanup script, `Invoke-TtlCleanup.ps1`. At the end of a real run, the driver prints the exact command, because it doesn't remove the twin itself. Then confirm that the twin resource group is gone.
2. Confirm the source resource count matches the preflight value.
3. Read the run result in the console output and in the stage 6 result file, `stage-6-result.json`, in the pipeline's artifacts folder. The file holds the score, its grade, and whether it's quotable. Sending results to Microsoft Sentinel is planned, so the pipeline doesn't write them to a Sentinel table yet.
4. Save the run ID and findings in your operating notes.

## Watch a drill in the portal

The control plane has its own drill workflow, `workflow_dr_drill`, which you start from an MCP client. Its steps are select cell, deploy an ephemeral Validation Twin, restore, smoke test, inject faults, compute a score, and destroy the twin.

:::note
In the preview, `workflow_dr_drill` runs against the control plane's data with simulated results. It doesn't call the PowerShell pipeline on this page, and it doesn't create Azure resources. Use it to see how drills appear in the portal. To try it without an Azure deployment, see [Try Forge in 10 minutes](/azure-resilience-forge/manual/get-started/explore-the-portal/).
:::

1. Open the portal and go to **Pipeline**.
2. Connect GitHub Copilot or another MCP client to the control plane's `/mcp` endpoint. See [MCP and agents](/azure-resilience-forge/manual/extend/mcp-and-agents/#connect-an-mcp-client).
3. Ask the client to run `workflow_dr_drill` with these arguments:

   | Argument | Example | Notes |
   | --- | --- | --- |
   | `cellId` | `cell-con-eus-01` | The source Forge Cell to validate |
   | `region` | `eastus2` | Region for the ephemeral Validation Twin |
   | `customerId` | `cust-contoso` | Customer that owns the source cell |
   | `testProfile` | `full` | Optional. One of `full` (the default), `smoke`, `chaos`, or `minimal`. Leave it out to use `full`. |

4. Watch the **Pipeline** view update as the workflow reports progress.

   ![The Pipeline view after a drill, with the Ingest, Scan, Forensics, and Validate stations marked complete, Recover pending, and the drill event in the activity log](../../../../assets/screenshots/portal-pipeline-live.png)

   _Figure: The Pipeline view during a drill. Station progress is inferred from event names, so stations marked complete didn't necessarily run._

5. Open **Operations** to find the new **DR Validation** operation and its confidence score.

   ![The Operations page with a new succeeded DR Validation operation at the top of the list](../../../../assets/screenshots/portal-operations-after-drill.png)

   _Figure: The completed drill in Operations. In the preview, the duration and score are simulated, and the operation lists the ephemeral Validation Twin rather than the source cell._

6. Open **DR Reports** to see the result in the confidence trend.

## Related

- [Drill pipeline](/azure-resilience-forge/manual/foundations/drill-pipeline/)
- [Operations portal](/azure-resilience-forge/manual/operate/operations-portal/)
- [Monitoring](/azure-resilience-forge/manual/operate/monitoring/)
- [Cost management](/azure-resilience-forge/manual/operate/cost-management/)
- [Validation drill pattern](/azure-resilience-forge/architecture/patterns/validation-drill/)
