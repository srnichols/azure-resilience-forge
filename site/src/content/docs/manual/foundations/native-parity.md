---
title: Native parity
description: An honest capability comparison for Azure-native services, Forge, and optional open-source tools.
sidebar:
  order: 4
  badge:
    text: In development
    variant: caution
---

:::caution[Public release boundary]
This matrix describes implemented project-source behavior pending public import. It is not evidence that every recovery path has been validated end to end.
:::

Forge is a recovery-proof harness around Azure services. This table states where Azure-native building blocks, Forge code, and optional open-source tools can cover a capability, and where a verified path is absent. Five rows are marked NOT REPLICABLE, and each row says why.

| Capability | How Forge and Azure cover it | Verdict |
| --- | --- | --- |
| Workload coverage for Azure VMs, SQL, Blob, Files, AKS, Cosmos and PostgreSQL | Azure Backup and built-in SQL and Cosmos backup services cover the native workload set; Forge contributes restore proof and evidence. | NATIVE |
| Immutable, air-gapped cyber vault | A customer-owned copy can use an immutable vault, Resource Guard, a separate subscription or tenant, enhanced soft delete and Blob WORM; restic or kopia can write a separate cold copy. The neutral vault is a self-build because no Microsoft-hosted neutral vault is provided. | NATIVE |
| Anomaly detection on backup data | Backup threat detection, Defender for Storage, and Microsoft Sentinel provide signals, but backup-change-rate machine learning is not complete. | PARTIAL |
| Threat hunting on backups | Microsoft Defender and Microsoft Sentinel supply threat intelligence, while a sealed Forge Cell can run YARA against restored evidence. | NATIVE+OSS |
| Malware scanning of restore points | Defender for Storage, agentless VM scanning, and guest antivirus cover native scanning; ClamAV can remain an isolated add-on. | NATIVE |
| Sensitive-data discovery | Microsoft Purview and Defender sensitive-data discovery provide the native discovery path. | NATIVE |
| Instant recovery or zero-copy live mount | Snapshot-tier restore and a pre-staged shell with disk swap approximate the outcome, but they do not provide direct boot from backup storage. | NOT REPLICABLE |
| Orchestrated, multi-tier recovery workflows | Azure Site Recovery recovery workflows, Azure Automation, and Recovery Orchestration Plan cover a subset; Forge orchestration is needed for the wider cross-service flow. | PARTIAL |
| Automated recovery testing | Forge can drive Azure Backup restore or Azure Site Recovery test failover, then run Network Watcher, Azure Load Testing, and authored workload checks. | NATIVE |
| Clean-room recovery | A Forge Cell can combine restore, scanning, approval, and attestation without changing the source. | NATIVE |
| Identity recovery for Active Directory forest and Microsoft Entra objects | Microsoft guidance, Backup system state, the Entra recycle bin, and an Entra Connect staging server support a guarded recovery path, but push-button forest recovery is absent. | PARTIAL |
| Push-button forest recovery and whole-tenant Entra rollback | A guarded runbook can recover selected objects and rehearse a forest flow, but there is no supported whole-tenant rollback API or one-command forest recovery path. | NOT REPLICABLE |
| Reporting and compliance evidence | Azure Workbooks, Defender, Microsoft Purview, signed reports, export to immutable storage with a time-based retention policy, and Azure Confidential Ledger provide the evidence chain. Forge's own chain is in development: see [Evidence and verification](/azure-resilience-forge/architecture/platform/evidence-and-verification/). | NATIVE |
| Approvals, multifactor authentication, and quorum for destructive actions | Resource Guard, Microsoft Entra Privileged Identity Management, Conditional Access, and approval gates cover the control path. | NATIVE |
| Hybrid and multicloud sources | Azure Site Recovery, Azure Migrate, MARS, MABS, Azure Arc, and Storage Mover cover real subsets, while rclone, Velero, and restic can add selected open-source paths. | PARTIAL |
| Kubernetes protection | AKS Backup provides the native service, with Velero available for the open-source protection path. | NATIVE+OSS |
| Databases beyond Azure PaaS | SAP HANA and SQL Server in a VM have Azure-native paths; PostgreSQL can use pgBackRest, WAL-G, or Barman. Oracle remains outside the supported path. | PARTIAL |
| NAS and file-server protection | MARS, Azure File Sync, and Storage Mover cover share-level sources, with rclone or restic for selected repository workflows; array-level integration remains outside that path. | PARTIAL |
| Oracle, mainframe, and array-level NAS integration | No verified open-source or Azure-native control plane provides the required platform-integrated restore path for all three workload classes. | NOT REPLICABLE |
| Global deduplication and instant mass restore | Azure restores resources individually and Azure Backup is incremental; repository-level deduplication from restic or kopia does not provide global instant mass restore. | NOT REPLICABLE |
| Bare-metal restore to dissimilar hardware | Available paths cover agents and files, but they do not recreate arbitrary hardware as a supported dissimilar bare-metal restore. | NOT REPLICABLE |
| Scheduling and continuous validation | Azure Container Apps Jobs, Azure Logic Apps, Azure Automation, and GitHub Actions can schedule repeatable validation. | NATIVE |
| Cost transparency per test | Cost Management with run-id tags can associate cloud cost with one validation run. | NATIVE |
| Licensing | Forge is free and the customer pays for the Azure resources and any separately licensed optional tooling used by the deployment. | NATIVE |

## Microsoft resiliency services

Azure Infrastructure Resiliency Manager (preview), part of Resiliency in Azure, offers Availability Zone Down Drills and Recovery Orchestration Plans as paid usage-plan features that Microsoft bills. This table counts them as Azure building blocks, not as Forge capabilities. Forge is designed to read their posture as an optional, read-only signal. It never starts a drill, a failover, a reprotect, or a recovery plan in them.

## Non-technical gap

A free, community-supported Forge has no vendor support contract, indemnification or certified attestations. Regulated customers must weigh that gap alongside the technical coverage above.

## Related

- [Why use Forge](/azure-resilience-forge/manual/foundations/why-forge/)
- [Microsoft services](/azure-resilience-forge/architecture/platform/microsoft-services/)
- [Evidence and verification](/azure-resilience-forge/architecture/platform/evidence-and-verification/)
- [What works today](/azure-resilience-forge/manual/foundations/what-works-today/)
