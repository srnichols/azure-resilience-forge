---
title: The drill pipeline
description: Understand the in-development validation drill pipeline, stations, scoring, and planned drift checks.
sidebar:
  order: 6
  badge:
    text: In development
    variant: caution
---

The validation drill pipeline is the repeatable workflow that turns a backup into evidence. It creates or uses an isolated Validation Twin, restores data, checks that data and the environment, then produces a recovery confidence score.

The implementation is in development. It has been exercised with a mock backup plug-in, not with real production backups. Its deploy and cleanup ends have also run on real Azure in a test subscription, but the score from that run isn't evidence that anything can be recovered, because the mock plug-in supplied stages 2 to 5.

![Five plain steps (create the cell, restore, check the restore, test the application, score and clean up) mapped to the six stages of the pipeline, with a timeline showing the recovery point as the recent data you would lose and the recovery time as how long you are down](../../../../assets/diagrams/drill-steps-and-clock-1.svg)

_Figure: A drill in five steps, and what recovery time and recovery point mean._

## Steps, stages, and stations

Four words describe the same drill at different levels, so it helps to keep them apart.

| Word | What it means | How many |
| --- | --- | --- |
| Step | The plain-language view of a drill: create the cell, restore, check, test, score and clean up. This is how the rest of the documentation talks about a drill. | 5 |
| Stage | One script in the PowerShell pipeline that runs a drill. | 6 |
| Station | One of the five jobs a plug-in can do in the control plane's pipeline view: Ingest, Scan, Forensics, Validate, and Recover. | 5 |
| Module | One switchable check or action that runs inside a stage, such as a scan module in stage 4. A module isn't a plug-in. | Varies |

The steps and stages line up like this: step 1 is stage 1, step 2 is stage 2, step 3 is stages 3 and 4, step 4 is stage 5, and step 5 is stage 6. Cleanup isn't one of the six stages. Every Validation Twin records an expiry time, and a separate cleanup script, `Invoke-TtlCleanup.ps1`, deletes it when you run it. The script deletes a resource group only when the group's own tags show that it belongs to the drill, and it refuses otherwise. The drill driver doesn't run it for you. In restore-provider mode the driver does remove the resources that the restore created when the drill ends, but never the twin. [First validation drill](/azure-resilience-forge/manual/recovery/first-validation-drill/#postflight-cleanup) shows how to run the cleanup script and confirm that the twin is gone.

## Pipeline stages

The current PowerShell driver runs six stages in order:

| Stage | Script | Purpose |
| --- | --- | --- |
| 1. Deploy | `stage-1-deploy.ps1` | Run `what-if`, then deploy an ephemeral Validation Twin when approved. |
| 2. Restore | `stage-2-restore.ps1` | By default, the plug-in dispatcher restores or mounts the backup data. With `-RestoreMode provider`, a [restore provider](#stage-modules-and-restore-providers) restores it instead. |
| 3. Integrity | `stage-3-integrity.ps1` | Check restored data for integrity failures. |
| 4. Security scan | `stage-4-security-scan.ps1` | By default, one call to the plug-in dispatcher that fails closed on a high or critical finding. With `-ScanProfilePath` or `-CellType`, it runs [scan modules](#scan-modules) instead. |
| 5. Functional | `stage-5-functional.ps1` | Run functional checks such as service health and network isolation checks. |
| 6. Score | `stage-6-score.ps1` | Aggregate results into a recovery confidence score. |

The top-level drill driver refuses to run if the target twin resource group matches the source cell resource group. This protects production-like environments from accidental overwrite.

## Scan modules

Stage 4 can run a set of **scan modules** instead of one plug-in call. A scan module is one check of the restored data or the recovered environment. It returns findings together with its **coverage**, which says what it inspected. Scan modules are in development.

| Setting | What it does |
| --- | --- |
| `-ScanProfilePath` or `-CellType` | Turns scan modules on. The cell type gives the defaults for that kind of Forge Cell, and a JSON file can override them. Without either parameter, stage 4 works as before. |
| Mode | Each module can be off, **advisory** (it reports and never blocks), or **gate** (a high or critical finding fails the stage). A gate module can also be **required**, which means it must be complete or the stage fails. |
| Failure isolation | A module that throws, or returns something that isn't a valid result, becomes `unavailable` for that module only. The other modules still run. |
| Coverage | Every result says what the module inspected: complete, partial, skipped, unavailable, or not applicable. A module that is off, skipped, or only partly covered can lower `securityHealth` and never raises it. |
| Preview | A preview script shows before a drill which modules would run, which would be skipped and why, and what each one bills. The driver prints it first. |

Four scan modules exist, and twelve more are planned.

| Module | What it does | Default |
| --- | --- | --- |
| Defender for Storage malware scanning | Starts an on-demand [Microsoft Defender for Storage](https://learn.microsoft.com/azure/defender-for-cloud/defender-for-storage-introduction) malware scan of the restored storage accounts and reads the verdict. | On, as a gate. Required for Recovery Twins and Forensic Twins. |
| Microsoft Defender for Cloud posture | Reads the [Microsoft Defender for Cloud](https://learn.microsoft.com/azure/defender-for-cloud/defender-for-cloud-introduction) assessments, the Azure Policy states, and the alerts from the drill window for the twin. A resource that Defender hasn't assessed yet makes the result partial, so a drill on a twin that was built minutes ago is likely to end partial because of posture alone. | On, as advisory. |
| Azure Backup threat detection | Reads the threat-detection verdict of each virtual machine restore point. It never turns the feature on. | Off, because the Azure feature is in preview. |
| Microsoft Defender Threat Intelligence | Matches file hashes from the restored data against Microsoft Defender Threat Intelligence indicators. | On, as advisory. Off for Analytics Twins. |

:::caution[What has run]
The scan modules are tested on recorded answers. They have run against Azure once, in a reduced check on a disposable account: read-only calls and one scan of a clean file. No malware detection has been verified. A drill still restores through the mock plug-in, which records no references to restored data, so the modules that read restored data answer `unavailable` in a drill today.
:::

## Stage modules and restore providers

Scan modules are one kind of **stage module**: a switchable module that runs inside one stage and returns measurements, findings, and coverage. The same contract works at every stage, and a stage profile (`-StageProfilePath`) switches the modules on. Only scan modules exist today. Stage modules are in development.

Stage 2 has a second mode for **restore providers**. With `-RestoreMode provider`, the driver asks a restore provider to restore the recovery point. The manifest's `source.backupProvider` picks it: an Azure service first, then an open-source tool, then a third-party adapter. If the manifest names a provider that can't be used, Forge doesn't try another kind, and stage 2 fails instead.

By design, Forge conducts the restore and measures it. Your own backup service stays the data plane, Forge writes no backup data of its own, and it doesn't change your backup policy, vault settings, or replication settings during a drill.

Around the provider, the framework supplies:

- A pre-flight that checks the prerequisites before anything is created.
- A role helper that assigns an Azure role for one restore call, waits for it to take effect, and removes it afterwards.
- One cleanup executor that removes only the resources that the restore created, each through a handler that proves this run created it. A removal that fails is recorded in `cleanup-result.json`, and a drill that would otherwise succeed exits with code 3.

:::caution[What has run]
No restore provider exists yet. The framework is tested only against mock providers and a fake of Azure Resource Manager, and nothing has created or deleted a resource in Azure. By default, stage 2 still restores through the plug-in dispatcher.
:::

## Plug-in stations

The plug-in contract uses five stations. They can be implemented by Microsoft services, backup platforms, or test fixtures.

| Station | Role |
| --- | --- |
| Ingest | Bring backup metadata or restore inputs into the workflow. |
| Scan | Check restored content or metadata for threats or suspicious conditions. |
| Forensics | Preserve evidence and context for investigation. |
| Validate | Run integrity, functional, and policy checks. |
| Recover | Move from validation to recovery actions when a workflow requires it. |

Plug-ins run behind a sandbox boundary and should not reach production directly.

## Recovery confidence score

The scoring module is deterministic and uses four dimensions:

| Dimension | Weight in current module | What it represents |
| --- | --- | --- |
| `dataHealth` | 30% | Restore success, data integrity, and clean backup signals. |
| `infraHealth` | 20% | Recovery environment readiness and infrastructure checks. |
| `recoveryHealth` | 30% | Recovery and functional outcomes that the stages report. Measured RTO and RPO aren't an input yet. |
| `securityHealth` | 20% | Identity, network, and security scan posture. |

Scores are returned on a 0-100 scale with grades:

| Score | Grade |
| --- | --- |
| 85-100 | Excellent |
| 70-84.9 | Good |
| 50-69.9 | Fair |
| 0-49.9 | Poor |

The current pass threshold is 70. A missing dimension fails closed instead of returning a misleading success. A score of 70 or more on live evidence is a pass, but a pass doesn't by itself mean that every recovery target was met, because the score blends several dimensions. Nothing measures recovery time or recovery point yet, so a pass says nothing about them.

A score is quotable only when every stage that feeds it used live evidence. When the mock plug-in supplied the evidence, the score is graded **Simulated**. When a plug-in didn't mark its evidence as live, it's graded **Unverified**. Neither is a pass or a recovery result, whatever the number says. The last line of a drill's output says which case applies: see [Interpret the result](/azure-resilience-forge/manual/recovery/first-validation-drill/#interpret-the-result).

When stage 4 runs scan modules, `securityHealth` comes from the scan result and is coverage-aware: a module that is off, skipped, or only partly covered can lower it and never raises it. The stage 6 result file also records an overall result of `pass`, `partial`, `fail`, or `error`. `partial` means that nothing failed but a scored scan module wasn't complete, and it's never a pass.

:::note[Portal scores]
The confidence values in the current public preview still come from the control plane's interim formula (RTO 30%, RPO 30%, and application test pass rate 40%) with simulated inputs. The control plane also has an evidence-based score behind an opt-in `Forge:Scoring:Engine` setting, and that path is off by default. It derives recovery health from measured times, findings, and coverage, and an unknown recovery measurement is never counted as met.
:::

## Planned drift detection

Configuration drift detection is planned. The design compares production and recovery configuration with Azure Resource Graph, ignores non-material fields such as IDs and timestamps, and reports a drift score. When built, this should help answer a key question before a drill starts: "Does the recovery environment still resemble the workload it is supposed to recover?"

## Related

- [First validation drill](/azure-resilience-forge/manual/recovery/first-validation-drill/)
- [Validation drill architecture](/azure-resilience-forge/architecture/patterns/validation-drill/)
- [Plug-in pipeline](/azure-resilience-forge/architecture/platform/plugin-pipeline/)
