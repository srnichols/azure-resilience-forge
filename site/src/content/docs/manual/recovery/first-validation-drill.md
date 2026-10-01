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

| Signal | Meaning |
| --- | --- |
| All stages pass | The preview pipeline completed |
| One or more stages fail | Review the failed stage and rerun only after remediation |
| Twin resource group remains | Cleanup didn't complete; verify TTL cleanup or delete manually |
| Source resource count changed | Stop and investigate before rerunning |

## Postflight cleanup

1. Confirm the twin resource group is gone.
2. Confirm the source resource count matches the preflight value.
3. Query `BCDRValidationResult_CL` for the run result if Sentinel is configured.
4. Save the run ID and findings in your operating notes.

## Related

- [Drill pipeline](/azure-resilience-forge/manual/foundations/drill-pipeline/)
- [Monitoring](/azure-resilience-forge/manual/operate/monitoring/)
- [Cost management](/azure-resilience-forge/manual/operate/cost-management/)
- [Validation drill pattern](/azure-resilience-forge/architecture/patterns/validation-drill/)
