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

Three words describe the same drill at different levels, so it helps to keep them apart.

| Word | What it means | How many |
| --- | --- | --- |
| Step | The plain-language view of a drill: create the cell, restore, check, test, score and clean up. This is how the rest of the documentation talks about a drill. | 5 |
| Stage | One script in the PowerShell pipeline that runs a drill. | 6 |
| Station | One of the five jobs a plug-in can do in the control plane's pipeline view: Ingest, Scan, Forensics, Validate, and Recover. | 5 |

The steps and stages line up like this: step 1 is stage 1, step 2 is stage 2, step 3 is stages 3 and 4, step 4 is stage 5, and step 5 is stage 6. Cleanup isn't one of the six stages. Every Validation Twin records an expiry time, and a separate cleanup script, `Invoke-TtlCleanup.ps1`, deletes it when you run it. The script deletes a resource group only when the group's own tags show that it belongs to the drill, and it refuses otherwise. The drill driver doesn't run it for you. [First validation drill](/azure-resilience-forge/manual/recovery/first-validation-drill/#postflight-cleanup) shows how to run it and confirm that it's gone.

## Pipeline stages

The current PowerShell driver runs six stages in order:

| Stage | Script | Purpose |
| --- | --- | --- |
| 1. Deploy | `stage-1-deploy.ps1` | Run `what-if`, then deploy an ephemeral Validation Twin when approved. |
| 2. Restore | `stage-2-restore.ps1` | Invoke a plug-in dispatcher to restore or mount backup data. |
| 3. Integrity | `stage-3-integrity.ps1` | Check restored data for integrity failures. |
| 4. Security scan | `stage-4-security-scan.ps1` | Fail closed on high or critical findings from the scan stage. |
| 5. Functional | `stage-5-functional.ps1` | Run functional checks such as service health and network isolation checks. |
| 6. Score | `stage-6-score.ps1` | Aggregate results into a recovery confidence score. |

The top-level drill driver refuses to run if the target twin resource group matches the source cell resource group. This protects production-like environments from accidental overwrite.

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
| `recoveryHealth` | 30% | RTO, RPO, and functional recovery outcomes. |
| `securityHealth` | 20% | Identity, network, and security scan posture. |

Scores are returned on a 0-100 scale with grades:

| Score | Grade |
| --- | --- |
| 85-100 | Excellent |
| 70-84.9 | Good |
| 50-69.9 | Fair |
| 0-49.9 | Poor |

The current pass threshold is 70. A missing dimension fails closed instead of returning a misleading success. A score of 70 or more on live evidence is a pass, but a pass doesn't by itself mean that every recovery target was met, because the score blends several dimensions. Read the recovery time and recovery point results as well.

A score is quotable only when every stage that feeds it used live evidence. When the mock plug-in supplied the evidence, the score is graded **Simulated**. When a plug-in didn't mark its evidence as live, it's graded **Unverified**. Neither is a pass or a recovery result, whatever the number says. The last line of a drill's output says which case applies: see [Interpret the result](/azure-resilience-forge/manual/recovery/first-validation-drill/#interpret-the-result).

:::note[Portal scores]
The confidence values in the operations portal come from the control plane's drill workflow, which uses an interim formula (RTO 30%, RPO 30%, and application test pass rate 40%) with simulated inputs in the preview. The two scoring paths will be unified before the first release.
:::

## Planned drift detection

Configuration drift detection is planned. The design compares production and recovery configuration with Azure Resource Graph, ignores non-material fields such as IDs and timestamps, and reports a drift score. When built, this should help answer a key question before a drill starts: "Does the recovery environment still resemble the workload it is supposed to recover?"

## Related

- [First validation drill](/azure-resilience-forge/manual/recovery/first-validation-drill/)
- [Validation drill architecture](/azure-resilience-forge/architecture/patterns/validation-drill/)
- [Plug-in pipeline](/azure-resilience-forge/architecture/platform/plugin-pipeline/)
