---
title: The drill pipeline
description: Understand the in-development validation drill pipeline, stations, scoring, and planned drift checks.
sidebar:
  order: 4
  badge:
    text: In development
    variant: caution
---

The validation drill pipeline is the repeatable workflow that turns a backup into evidence. It creates or uses an isolated Validation Twin, restores data, checks that data and the environment, then produces a recovery confidence score.

The implementation is in development. It has been exercised with a mock backup plug-in, not with real production backups.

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

The current pass threshold is 70. A missing dimension fails closed instead of returning a misleading success.

:::note[Portal scores]
The confidence values in the operations portal come from the control plane's drill workflow, which uses an interim formula (RTO 30%, RPO 30%, and application test pass rate 40%) with simulated inputs in the preview. The two scoring paths will be unified before the first release.
:::

## Planned drift detection

Configuration drift detection is planned. The design compares production and recovery configuration with Azure Resource Graph, ignores non-material fields such as IDs and timestamps, and reports a drift score. When built, this should help answer a key question before a drill starts: "Does the recovery environment still resemble the workload it is supposed to recover?"

## Related

- [First validation drill](/azure-resilience-forge/manual/recovery/first-validation-drill/)
- [Validation drill architecture](/azure-resilience-forge/architecture/patterns/validation-drill/)
- [Plug-in pipeline](/azure-resilience-forge/architecture/platform/plugin-pipeline/)
