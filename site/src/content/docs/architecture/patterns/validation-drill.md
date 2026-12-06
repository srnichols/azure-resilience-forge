---
title: Validation drill
description: How Forge runs an ephemeral Validation Twin to restore, scan, validate, score, report, and tear down a recovery drill.
sidebar:
  order: 1
  badge:
    text: In development
    variant: caution
---

:::caution[Preview]
This pattern is in development. The validation drill pipeline has been exercised with a mock backup plug-in, not with real backups end to end. The code that turns clock readings into measured recovery times and compares them with your targets is built and tested offline, but no live drill has produced those readings, and the default score still takes the health scores that the stages report.
:::

The validation drill is the flagship Azure Resilience Forge pattern. It creates an ephemeral **Validation Twin** in an isolated Forge Cell, restores a selected recovery point, scans the restore, boots the workload, measures recovery time objective (RTO) and recovery point objective (RPO), writes the result to your Microsoft Sentinel workspace, and tears down the cell.

Use this pattern when you need evidence that a protected workload can be restored, not just a backup success message. The goal is a repeatable, low-standing-cost drill that proves recoverability before an incident.

![TARGET ARCHITECTURE / NOT LIVE PROOF: planned validation-drill flow from request through restore, checks, evidence, and verified cleanup](../../../../assets/diagrams/dr-validation-drill-1.svg)

_Figure: Target validation-drill flow. Real restore, measured RTO/RPO, Sentinel publication, retained proof, and automatic cleanup aren't live today._

![Validation drill timeline and cost profile](../../../../assets/diagrams/dr-validation-drill-2.svg)

_Figure: Typical validation drill timeline. Durations are planning estimates and vary by workload size, restore source, and test suite._

## When to use it

Use a validation drill when you want to:

- Prove a critical workload can be restored into isolation.
- Measure actual RTO and RPO against documented targets.
- Check restored data for malware or indicators before trusting it.
- Produce recurring evidence for audit, risk, and recovery planning.
- Exercise the same Forge Cell infrastructure used by [ephemeral Recovery Twins](/azure-resilience-forge/architecture/patterns/recovery-twin-ephemeral/).

Do not use the validation drill as a production failover path. It is a test harness. For incident response scenarios, use a [Recovery Twin](/azure-resilience-forge/architecture/patterns/recovery-twin-ephemeral/) pattern.

## How it works

The engineering specification defines a six-stage pipeline. The current implementation follows this structure in PowerShell and cleanup automation, with mock backup plug-in validation.

| Stage | Purpose | Evidence |
| --- | --- | --- |
| Deploy | Create an isolated ephemeral Forge Cell with network, identity, storage, monitoring, and expiry controls. | Deployment result, resource inventory, and timing. |
| Restore | Ask a backup plug-in to mount or restore the selected recovery point into the cell. | Restore status, mount logs, and backup reference. |
| Verify integrity | Check that restored data is readable and consistent before application validation. | Checksums, row counts, file counts, or plug-in-specific checks. |
| Scan | Run security checks before the workload is trusted. | Microsoft Defender findings and scan status where configured. |
| Validate | Boot services and run workload health tests from the manifest. | Test results and pass/fail status. Measured RTO and RPO are in development. |
| Score and clean up | Compute the recovery confidence score, write results, and destroy the cell. | `BCDRValidationResult_CL`, report artifacts, and teardown status. |

The pipeline should always clean up, but in the current implementation the drill driver doesn't remove the twin itself: you run a separate cleanup script, including after a failed drill. If a stage fails, the failure is preserved in the result.

:::note[Not connected yet]
The pipeline doesn't send drill results to Microsoft Sentinel yet. That step is **planned**. Teardown is the separate cleanup script described above, not a pipeline stage. This applies wherever this page describes writing results to Sentinel or tearing down the cell.
:::

## Recovery confidence score

The score is a number from 0 to 100 that summarizes how well a drill went. The PowerShell drill pipeline computes it from four dimensions, each scored from 0 to 1:

| Dimension | Weight | Inputs |
| --- | ---: | --- |
| Data health | 30% | Successful restores compared with attempted restores, and data integrity. |
| Infrastructure health | 20% | Cell readiness and infrastructure checks that the stages report. Drift isn't an input of this formula yet: the drift engine, which is off by default, reports its own drift percentage and severity. |
| Recovery health | 30% | Recovery and functional outcomes that the stages report. Measured RTO and RPO aren't an input to this formula; the opt-in engine below takes them. |
| Security health | 20% | Identity and network test results, plus scan outcomes. |

:::note[Evidence-based scoring]
The control plane's default preview workflow still feeds **DR Confidence** from a simpler interim formula: RTO 30%, RPO 30%, and application test pass rate 40%, with simulated inputs. An evidence-based score is available behind the opt-in `Forge:Scoring:Engine` setting and is off by default. It derives recovery health from measured times, findings, and coverage, and never counts an unknown measurement as met.

The PowerShell drill pipeline has the engine that this score follows rule by rule, `lib/ScoreV2.psm1` in `src/scripts/dr-pipeline`, with the code that computes the measured recovery times and compares them with your targets (`lib/MeasuredRecovery.psm1`). A missed target caps recovery health at 0.5 and fails the drill. Both libraries are built and tested offline and not yet validated live, and the engine runs on the inputs that a test gives it: the Stage 6 script that hands it its inputs isn't in the public tree. The platform collectors in `lib/RecoveryCollectors.psm1` read the times of a restore job and of a recovery point from Azure Backup and Azure Site Recovery. The optional signal readers in `lib/ScoreSignals.psm1` corroborate a score without changing it, and `lib/ScoreTrend.psm1` works out the trend of the last drills. These libraries are in the public tree too, built and tested offline against fakes, and none has run against a live subscription.
:::

Forge writes the score and stage details to Microsoft Sentinel custom tables so workbooks can show trends over time. The current Sentinel content is in development and includes custom tables, analytics rules, workbooks, and playbooks.

## Components

| Component | Role |
| --- | --- |
| Forge Cell infrastructure | Creates the isolated VNet, deny-by-default network controls, private endpoints, optional Azure Bastion, managed identities, Key Vault, immutable storage, and monitoring. |
| Backup plug-in | Provides the restore implementation. The pipeline has been exercised with a mock plug-in; vendor adapters are prototypes or stubs. |
| Microsoft Defender for Cloud | Supplies restore-time security checks where configured. |
| Microsoft Sentinel and Log Analytics | Stores drill telemetry, stage results, and score records. |
| Azure Key Vault and Azure Confidential Ledger | Support signed or tamper-evident evidence paths in the in-development architecture. |
| Azure Chaos Studio | Optional resilience checks. The Bicep module exists, but end-to-end use is still in development. |

## Design decisions

- **Ephemeral by default.** The Validation Twin exists only for the drill window. Standing cost is limited to retained evidence and any external backup storage.
- **No production path.** The drill cell has no production VNet peering. Any required outbound access is explicit and controlled.
- **Evidence before cleanup.** Drill results are written before teardown. Cleanup removes temporary compute, networking, identities, and restore storage.
- **Manifest-driven tests.** Workload-specific tests belong in the manifest and plug-in contract, not in the core orchestrator.
- **Agent-ready but human governed.** MCP tools can drive drill workflows, but destructive actions must remain explicit and auditable.

## Status

| Area | Status | Notes |
| --- | --- | --- |
| Forge Cell infrastructure | In development | Deployed and redeployed idempotently in a test subscription. |
| Validation drill pipeline | In development | Six-stage PowerShell pipeline and a separate cleanup script that you run; exercised with a mock backup plug-in only. |
| Recovery confidence score | In development | Algorithm is specified; implementation is being integrated. The score libraries are in `src/scripts/dr-pipeline/lib`, built and tested offline and not yet validated live. The Stage 6 script that gives them their inputs isn't in the public tree yet. |
| Sentinel results | In development | Custom tables and workbooks exist, but reporting continues to evolve. |
| Real backup vendor restores | Future | The plug-in contract is vendor-neutral; production adapters are not validated end to end. |

## Related pages

- [Forge Cell lifecycle](/azure-resilience-forge/architecture/foundation/forge-cell-lifecycle/)
- [Plug-in pipeline](/azure-resilience-forge/architecture/platform/plugin-pipeline/)
- [First validation drill](/azure-resilience-forge/manual/recovery/first-validation-drill/)
