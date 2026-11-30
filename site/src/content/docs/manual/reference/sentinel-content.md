---
title: Sentinel content
description: Reference the in-development Microsoft Sentinel tables, analytics rules, workbooks, and playbooks included with Forge.
sidebar:
  order: 4
  badge:
    text: In development
    variant: caution
---

Project source includes Microsoft Sentinel content for recovery validation, plug-in monitoring, clean-room recovery, forensic investigation, and agent audit. The content is **in development** and pending public import. [What has been tested](#what-has-been-tested) says what has run.

:::caution[Public release boundary]
This public release doesn't contain the project-source `src/sentinel/` tree. The content below is a reference and status inventory, not a set of deployable files in this repository. The control-plane Log Analytics reader is separate and is available in preview.
:::

## Custom tables

| Table | Purpose |
| --- | --- |
| `AcfrAISecurityAudit_CL` | AI and security control audit events |
| `AcfrCellLifecycle_CL` | Forge Cell lifecycle and state transitions |
| `AcfrCleanRoomAudit_CL` | Clean-room recovery operations and audit trail |
| `AcfrForensicAudit_CL` | Forensic investigation actions and evidence handling |
| `AcfrIdentityAudit_CL` | Identity creation, access, elevation, and lifecycle events |
| `AcfrPluginAudit_CL` | Plug-in execution and security audit events |
| `AcfrPluginHealth_CL` | Plug-in health checks, failures, and availability |
| `AgentStateAudit_CL` | Agent-state backup, restore, and validation audit events |
| `BCDRDriftDetection_CL` | Production-versus-recovery configuration drift results |
| `BCDRValidationResult_CL` | Validation results, RTO/RPO, and health scores, with optional columns for scan module and stage module results |
| `<Adapter>AnomalyAlert_CL` | Backup or data-protection anomaly observations |
| `<Adapter>BackupStatus_CL` | Backup job status, timing, transfer, and recovery-point metrics |
| `<Adapter>ThreatDetection_CL` | Threat and indicator findings from backup scans |
| `DefenderStorageVault_CL` | Defender for Storage alerts and integrity events for immutable backup vault storage |
| `ForgeAgentAudit_CL` | Forge agent activity, tool use, and operational audit events |

Backup-platform telemetry uses adapter-prefixed tables: each plug-in adapter writes its own `<Adapter>AnomalyAlert_CL`, `<Adapter>BackupStatus_CL`, and `<Adapter>ThreatDetection_CL` tables with a shared schema, and the cross-source analytics rules read them together.

:::note[Naming is being standardized]
The development build still uses vendor-specific names for some tables, rules, and workbooks. They're being renamed to the vendor-neutral names on this page before the source is published.
:::

## Scan and stage module results

`BCDRValidationResult_CL` has two optional columns for the modules that ran in a drill. Both hold counts, reason tokens, and measurements only. They carry no finding title, resource reference, or message.

| Column | What it holds |
| --- | --- |
| `ScanEngineResults` | One object per drill. For each scan module, its mode, whether it was required, its coverage (the state, a reason, and the fraction of what was in scope), and the number of findings at each severity. The column keeps the name from when scan modules were called scan engines. |
| `StageModuleResults` | One array per drill. For each module that ran, the stage, mode, coverage, finding counts, and measurements (name, value, and unit). The array also has entries for the protect step and the end-of-drill cleanup. It's limited to 20 measurements per module and 32 KB in all, and a `truncated` marker says when it was cut. |

A row written before these columns existed has neither. The sender adds them only when the caller supplies them, and no pipeline script posts a row yet, so drill results reach your workspace only if you post them yourself.

## Analytics rules

| Rule file | Purpose | Severity |
| --- | --- | --- |
| `agent-anomaly-toolmix.yaml` | Detects unusual agent tool-use patterns | Medium |
| `agent-state-corruption.yaml` | Detects corrupted or poisoned agent state | High |
| `agent-unauthorized-rollback.yaml` | Detects unapproved or unknown state rollbacks | High |
| `backup-anomaly.yaml` | Detects unusual backup behavior | Medium |
| `clean-room-unauthorized-access.yaml` | Detects unexpected access to a clean-room environment | High |
| `config-drift-alert.yaml` | Detects drift between production and recovery environments | Medium |
| `credential-exposure-detection.yaml` | Detects credentials in scanned backup data | High |
| `defender-posture-recovery-correlation.yaml` | Alerts when recovered workload posture is below threshold | High |
| `defender-ti-ioc-matching.yaml` | Matches threat indicators in backup data | High |
| `forensic-evidence-tampering.yaml` | Detects write attempts against read-only forensic evidence | High |
| `forensic-ioc-correlation.yaml` | Correlates forensic backup hashes with threat indicators | High |
| `vault-defender-correlation.yaml` | Correlates storage security alerts with active incidents | High |
| `vault-integrity-violation.yaml` | Detects write attempts against immutable storage | High |
| `multi-partner-anomaly.yaml` | Detects anomalous backup behavior across configured sources | Medium |
| `multi-partner-backup-status.yaml` | Detects backup job failures across configured sources | Medium |
| `multi-partner-ransomware.yaml` | Detects ransomware indicators across configured sources | High |
| `plugin-health-degraded.yaml` | Detects repeated plug-in health-check failures | Informational |
| `policy-violation.yaml` | Detects backup policy or recovery point target violations | Informational |
| `ransomware-detection.yaml` | Detects ransomware indicators in backup scans | High |
| `shadow-identity-creation.yaml` | Detects temporary recovery identity creation | Medium |
| `shadow-identity-elevation.yaml` | Detects temporary identity privilege elevation attempts | High |
| `stale-shadow-identity.yaml` | Detects temporary identities remaining after deactivation | Medium |
| `suspicious-keyvault-access.yaml` | Detects unusual secret-store access patterns | High |
| `suspicious-shadow-login.yaml` | Detects suspicious logins by temporary identities | High |

:::note[Severity]
Microsoft Sentinel has four alert severities: Informational, Low, Medium, and High. It has no Critical severity, so rules that were written to raise Critical alerts use High instead. The `vault-defender-correlation.yaml` rule keeps its severity at High, and it puts CRITICAL in the alert name when it correlates an alert with an active incident for the same Forge Cell.
:::

## Workbooks

| Workbook | Purpose |
| --- | --- |
| `agent-activity.json` | Agent activity, tool usage, confirmations, and failures |
| `backup-data-catalog.json` | Protected data catalog, classification, freshness, quality, and drift |
| `backup-health.json` | Backup freshness, job trends, integrity checks, and plug-in health |
| `clean-room-operations.json` | Clean-room status, restore-point selection, attestations, and audit |
| `dr-confidence-dashboard.json` | Recovery confidence across data, infrastructure, recovery, and security dimensions |
| `forensic-threat-hunting.json` | Ransomware indicators, identity activity, credential exposure, timelines, and evidence |
| `vault-integrity.json` | Immutable-storage health, security alerts, integrity events, and confidence impact |
| `plugin-lifecycle.workbook.json` | Plug-in lifecycle events, egress monitoring, and health trends |
| `security-posture.json` | Identity, network isolation, encryption, threat scanning, and credential posture |

## Playbooks

| Playbook | Purpose |
| --- | --- |
| `auto-isolate-cell.json` | Isolates a recovery environment after a high-severity alert |
| `clean-restore-point-select.json` | Recommends a clean restore point from backup history and threat findings |
| `clean-room-activate.json` | Requests approval, then provisions a clean-room recovery environment. It fails closed: if approval is denied, times out, or errors, nothing is provisioned |
| `post-recovery-attestation.json` | Runs post-recovery checks and records an attestation result |
| `refresh-cell-lifecycle-state.json` | Refreshes a watchlist of each Forge Cell's lifecycle state on a daily schedule |
| `staging-promotion-gate.json` | Gates staging promotion with tests, posture checks, and approval |
| `trigger-dr-validation.json` | Provisions an ephemeral environment, runs validation, and reports results |

## What has been tested

Forge ran this content in a test workspace, using sample rows posted to the custom tables. It hasn't been run in a customer or production workspace.

| Area | What happened |
| --- | --- |
| Analytics rules: import | 22 of the 24 rules imported. The other two, `clean-room-unauthorized-access.yaml` and `defender-posture-recovery-correlation.yaml`, read columns that the Forge Cell lifecycle table doesn't define. |
| Analytics rules: alerts | The sample rows raised alerts from a few of the rules. Most rules haven't been run against data. |
| Playbooks: deployment | All 7 playbooks deployed, each with a managed identity. |
| Playbooks: runs | A valid request to the clean-room activation playbook failed closed at the approval step and provisioned nothing, so the path from approval to provisioning hasn't run on real Azure. The attestation playbook stopped at its checks, so the steps that build and store its report haven't run on real Azure. |
| Restore-point scoring | The scoring steps of `clean-restore-point-select.json`, run as a copy on the real Azure Logic Apps engine, matched a separate reference implementation on 23 of 23 test cases. |

## Deployment notes

Forge doesn't include a script that deploys this content to a workspace yet, so you import it yourself.

1. Create custom tables before DCR ingestion.
2. Deploy DCRs and grant managed identity roles.
3. Deploy analytics rules.
4. Import workbooks.
5. Deploy playbooks with managed identity.
6. Attach automation rules only after testing in a non-production workspace.

Each playbook runs as its own managed identity and calls Azure services with HTTP actions, so grant that identity the roles its steps need. A new role assignment can take several minutes to reach a managed identity, so a call that fails with a 403 right after the assignment may succeed later.

The clean-room activation playbook sends its default approval email through an Office 365 Outlook connection, which the owner of the approval mailbox must authorize once after you deploy it; until then, the approval step fails and nothing is provisioned.

## Related

- [Monitoring](/azure-resilience-forge/manual/operate/monitoring/)
- [Clean-room recovery](/azure-resilience-forge/manual/recovery/clean-room-recovery/)
- [Forensic investigation](/azure-resilience-forge/manual/recovery/forensic-investigation/)
- [Microsoft services architecture](/azure-resilience-forge/architecture/platform/microsoft-services/)
