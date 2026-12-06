---
title: First validation drill
description: Source procedure for the six-stage mock drill; not runnable until the Bicep and PowerShell files are publicly imported.
sidebar:
  order: 1
  badge:
    text: In development
    variant: caution
---

:::caution[Public release boundary]
The complete Bicep and PowerShell drill path is implemented in project source and pending public import. This public preview contains part of that path in `src/scripts/dr-pipeline`, including the scan, stage and scenario resolvers, the scan and stage orchestrators, three plan scripts that print what a drill would run, four scan modules, the evidence libraries with the evidence pack runner and the stand-alone verifier, the recovery-score engine, the protection-posture libraries, the restore-provider framework with the Azure Backup REST client, the four Azure Backup restore providers, the six data-service restore providers and the three replication restore providers, the drill lifecycle jobs (a scheduler, a runner, a TTL sweeper and a daily cost job), the twin fidelity code (a topology reader, the isolated network rules, a twin builder with its Deployment Stack, guardrails and a drift engine), and some stage modules. They are built, tested offline where the public tree has the tests, and not yet validated live.

It does not contain the drill driver `Invoke-DrDrill.ps1`, the six stage scripts, the scripts of the connect, ingest and egress cost modules, the restore providers for hybrid backup, the Bicep templates of the drill lifecycle jobs and of the twin, or the Forge Cell templates, so the commands below are not runnable from this release tree. The public-preview portal runs a separate simulated drill workflow.
:::

A complete validation drill targets restoring a workload into an isolated Validation Twin, scanning it, testing it, scoring it, retaining evidence, and cleaning it up. The project-source PowerShell pipeline has been exercised only with a mock backup plug-in, not with real backup platform restores.

:::note[What has run in project source]
The deploy and cleanup ends of the project-source pipeline have run on real Azure in a test subscription. A source drill deployed a Validation Twin, stages 2 to 5 ran on the mock plug-in, the score was graded **Simulated** and marked not quotable, and an operator then ran cleanup and removed the twin in about five minutes. That is source-test evidence, not a runnable public-preview result or proof that anything can be recovered.
:::

Use this page as a controlled, non-production source procedure after public import.

## What the project-source drill does

The pending project-source driver runs six stages in order; these files are not present in this public preview:

| Stage | Name | Source-path purpose |
| --- | --- | --- |
| 1 | Deploy | Deploy an ephemeral Validation Twin |
| 2 | Restore | Restore or simulate backup data into the twin |
| 3 | Integrity | Verify data integrity |
| 4 | Security scan | Run security checks against restored data |
| 5 | Functional | Run smoke tests |
| 6 | Score | Compute a recovery confidence score |

![PROJECT SOURCE: a six-stage mock-backed drill implemented upstream with separate operator-run cleanup. PUBLIC PREVIEW: no runnable pipeline. TARGET: real restore, complete checks, measured RTO/RPO, Sentinel publication, retained validation proof, and automatic cleanup.](../../../../assets/diagrams/drill-steps-and-clock-1.svg)

_Figure: The pending source path uses mock stages 2 to 5, so the RTO/RPO clock is conceptual and operator cleanup is not automatic. No public-preview or simulated score is live recovery proof._

The project-source script accepts `-WhatIf` because it uses PowerShell `SupportsShouldProcess`.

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

### Optional parameters for scan modules and restore providers

| Parameter | What it does | Example |
| --- | --- | --- |
| `ScanProfilePath` | A JSON file that maps scan module IDs to `enabled`, `mode`, `required`, and `options`. It turns on [scan modules](/azure-resilience-forge/manual/foundations/drill-pipeline/#scan-modules) in stage 4 only, and the driver prints the scan plan first. | `.\scan-profile.json` |
| `CellType` | The kind of Forge Cell whose scan defaults apply: `validation-twin`, `recovery-twin-ephemeral`, `recovery-twin-persistent`, `forensic`, or `analytics`. It also turns on scan modules. Without it, the scan plan and stage 4 use `validation-twin`. | `validation-twin` |
| `StageProfilePath` | A JSON file, either a stage profile or a manifest, that makes the run orchestrated and is passed to every stage that takes it. | `.\stage-profile.json` |
| `RestoreMode` | `legacy` (the default) or `provider`. Provider mode needs `StageProfilePath` and `CellType`, and it removes the resources that the restore created when the drill ends. | `provider` |
| `ArtifactsDir` | The folder for the run's artifacts. Keep the default for a real drill: stages 1, 3, and 5 always use the default folder, so another folder makes stage 6 fail closed. | Default folder |
| `WorkspaceResourceId` | The resource ID of a Log Analytics workspace. It's passed, with the start and end of the drill, to a stage that takes it. | Resource ID of your workspace |

An orchestrated run (one with `StageProfilePath` or `RestoreMode provider`) accepts only run IDs of the form `dr-yyyyMMdd-xxxxxxxx`, where the last part is eight lowercase hexadecimal digits. In provider mode, a removal that fails at the end of the drill is recorded in `cleanup-result.json`, and a drill that would otherwise succeed exits with code 3. The public release has the framework that runs a provider, the four Azure Backup restore providers, the six data-service restore providers, the three replication restore providers and eighteen cleanup handlers, built and tested offline and not yet validated live. The provider adapters for hybrid backup and their own cleanup handlers exist in project source, and live end-to-end restore acceptance is incomplete for all of them.

## Target preflight after public import

These steps apply to the project-source procedure after the missing scripts and templates are imported. They are not runnable in this public preview tree.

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

## Target dry run after public import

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

## Target drill after public import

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

![Score inputs from drill stages, the 30-20-30-20 calculation on simulated and target branches, and the target live-evidence eligibility gate](../../../../assets/diagrams/validation-score-evidence-flow-1.svg)

_Figure: The score is calculated on simulated, unverified, and target branches. Only complete live target evidence makes a score eligible for a live pass; simulated portal or pipeline values are never completed recovery evidence._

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

This section is a target operator procedure after public import. It is not an automatic public-preview cleanup path.

1. Run the project-source cleanup script, `Invoke-TtlCleanup.ps1`. At the end of a source run, the driver prints the exact command because it doesn't remove the twin itself. Automatic cleanup is a target, and this script is not present in the public preview. Then confirm that the twin resource group is gone.
2. Confirm the source resource count matches the preflight value.
3. Read the source run result in the console output and in the stage 6 result file, `stage-6-result.json`, in the pipeline's artifacts folder. The file holds the score, its grade, and whether it's quotable. Sending results to Microsoft Sentinel is a target, so the pending project-source pipeline doesn't write them to a Sentinel table.
4. Save the run ID and findings in your operating notes.

## Watch a drill in the portal

The public-preview control plane has its own simulated drill workflow, `workflow_dr_drill`, which you start from an MCP client. Its steps are select cell, deploy an ephemeral Validation Twin, restore, smoke test, inject faults, compute a score, and destroy the twin.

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
