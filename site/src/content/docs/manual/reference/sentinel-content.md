---
title: Sentinel content
description: Reference the in-development Microsoft Sentinel tables, analytics rules, workbooks, and playbooks included with Forge.
sidebar:
  order: 4
  badge:
    text: In development
    variant: caution
---

Forge includes Microsoft Sentinel content for recovery validation, plug-in monitoring, clean-room recovery, forensic investigation, and agent audit. The content is **in development**.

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
| `BCDRValidationResult_CL` | Validation results, RTO/RPO, and health scores |
| `<Adapter>AnomalyAlert_CL` | Backup or data-protection anomaly observations |
| `<Adapter>BackupStatus_CL` | Backup job status, timing, transfer, and recovery-point metrics |
| `<Adapter>ThreatDetection_CL` | Threat and indicator findings from backup scans |
| `DefenderStorageVault_CL` | Defender for Storage alerts and integrity events for immutable backup vault storage |
| `ForgeAgentAudit_CL` | Forge agent activity, tool use, and operational audit events |

Backup-platform telemetry uses adapter-prefixed tables: each plug-in adapter writes its own `<Adapter>AnomalyAlert_CL`, `<Adapter>BackupStatus_CL`, and `<Adapter>ThreatDetection_CL` tables with a shared schema, and the cross-source analytics rules read them together.

:::note[Naming is being standardized]
The development build still uses vendor-specific names for some tables, rules, and workbooks. They're being renamed to the vendor-neutral names on this page before the source is published.
:::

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
| `forensic-evidence-tampering.yaml` | Detects write attempts against read-only forensic evidence | Critical |
| `forensic-ioc-correlation.yaml` | Correlates forensic backup hashes with threat indicators | High |
| `vault-defender-correlation.yaml` | Correlates storage security alerts with active incidents | High |
| `vault-integrity-violation.yaml` | Detects write attempts against immutable storage | Critical |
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
| `post-recovery-attestation.json` | Runs post-recovery checks and records an attestation result |
| `staging-promotion-gate.json` | Gates staging promotion with tests, posture checks, and approval |
| `trigger-dr-validation.json` | Provisions an ephemeral environment, runs validation, and reports results |

## Deployment notes

1. Create custom tables before DCR ingestion.
2. Deploy DCRs and grant managed identity roles.
3. Deploy analytics rules.
4. Import workbooks.
5. Deploy playbooks with managed identity.
6. Attach automation rules only after testing in a non-production workspace.

## Related

- [Monitoring](/azure-resilience-forge/manual/operate/monitoring/)
- [Clean-room recovery](/azure-resilience-forge/manual/recovery/clean-room-recovery/)
- [Forensic investigation](/azure-resilience-forge/manual/recovery/forensic-investigation/)
- [Microsoft services architecture](/azure-resilience-forge/architecture/platform/microsoft-services/)
