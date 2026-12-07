---
title: Microsoft tool matrix
description: Which Microsoft tools apply at each Forge drill station and how each integration is currently tracked.
sidebar:
  order: 3
  badge:
    text: In development
    variant: caution
---

:::caution[Preview]
This matrix describes an in-development architecture. It doesn't mean every integration has been validated end to end.
:::

Forge organizes recovery work into five stations: Ingest, Scan, Forensics, Validate, and Recover. Each station can use different Microsoft services, depending on the workload, the recovery pattern, and which integrations you enable.

The tables below keep the scope factual. They show where a Microsoft tool fits, what Forge does with it, and whether the Forge integration is **In development** or **Planned**. They don't describe service availability or licensing. They mention pricing once, for the drills and recovery plans of Microsoft's resiliency services, because Forge never starts them and Microsoft bills them.

## Ingest

Ingest captures or identifies the protected data that a drill will restore. Forge doesn't replace backup or replication products. It records the selected recovery point and hands the restore work to the appropriate implementation.

| Tool | What it does at this station | Forge integration status |
| --- | --- | --- |
| [Azure Backup](https://learn.microsoft.com/azure/backup/backup-overview) | Supplies protected recovery points for supported Azure and hybrid workloads. Forge uses the selected recovery point as drill input. The protection-posture modules read the settings, backup policies and protected items of your Recovery Services and Backup vaults and their Resource Guard proxies, with read-only Azure Resource Graph queries and Azure Resource Manager GET calls; they're built and tested offline and not yet validated live. | In development |
| Azure Storage Mover and Azure File Sync | Provide health facts for file and object ingest paths. The readers, lag measurement and synthetic coverage are built and tested offline, not yet validated live; no live file ingest is claimed. | In development |
| Azure Arc Gateway | Provides a read path for host and gateway discovery. Discovery uses GET and Resource Graph through the shared wrappers, is built and tested offline, not yet validated live, and never uses Arc Run Command. | In development |
| [Azure Site Recovery](https://learn.microsoft.com/azure/site-recovery/site-recovery-overview) | Supplies replicated workload state and test failover paths for supported workloads. Forge can treat a test failover as a validation source: a restore provider starts a test failover of a replicated Azure virtual machine into an isolated network of the twin, and a cleanup handler ends it. Two `protect` modules read the replication health and the hybrid prerequisites of a vault, with read-only calls, and an optional provider rehearses an Azure Migrate test migration. They're built and tested offline against a stateful fake of the Site Recovery service and not yet validated live, and none of them has started a test failover or read a replicated item in a live subscription. | In development |
| [Azure Resource Graph](https://learn.microsoft.com/azure/governance/resource-graph/overview) | Finds protected resources, vaults, tags, and inventory metadata that help scope the drill. Some discovery inputs are simulated today. The protection-posture modules use read-only queries to list the vaults in scope, their backup policies and their protected items; they're built and tested offline and not yet validated live. | In development |
| [Azure Policy](https://learn.microsoft.com/azure/governance/policy/overview) | Checks whether source and target resources meet tagging, location, and governance expectations before a drill starts. | In development |
| [Resiliency in Azure](https://learn.microsoft.com/azure/resiliency/resiliency-overview) and [Azure Infrastructure Resiliency Manager](https://learn.microsoft.com/azure/resiliency/infrastructure-resiliency-manager-overview) (preview) | An optional, read-only signal. An adapter that reads a preview API can summarize goal-assignment and goal-resource posture once a reviewed, sanitized capture of the response shape is committed. It's off by default, uses GET requests, and never starts a drill, a failover, a reprotect, or a recovery plan. Those are paid usage-plan features that Microsoft bills. | Planned |

## Scan

Scan evaluates restored or staged content before Forge treats it as trustworthy. The station is intentionally separate from validation so a drill can fail early when restored data appears unsafe.

| Tool | What it does at this station | Forge integration status |
| --- | --- | --- |
| [Defender for Storage malware scanning](https://learn.microsoft.com/azure/defender-for-cloud/defender-for-storage-introduction) | A scan module starts an on-demand malware scan of the restored storage accounts and reads the verdict, where the feature is configured. The module is built and tested offline against hand-written replies and not yet validated live. No malware detection has been verified. | In development |
| [Microsoft Defender for Cloud](https://learn.microsoft.com/azure/defender-for-cloud/defender-for-cloud-introduction) | Provides workload protection and security posture signals for restored resources. A scan module reads the assessments, the Azure Policy states, and the alerts for the twin, and a resource that hasn't been assessed yet makes the result partial. Forge can include those findings in drill evidence. | In development |
| Azure Backup threat detection (preview) | Reports a threat-detection verdict for each virtual machine restore point. A scan module reads it and never turns the feature on. It's off by default because the Azure feature is in preview. | In development |
| Microsoft Defender Threat Intelligence | Provides threat indicators. A scan module matches file hashes from the restored data against them. The module is built and tested offline against hand-written replies and not yet validated live, so it hasn't matched anything in a real workspace. | In development |
| [Microsoft Sentinel and Log Analytics](https://learn.microsoft.com/azure/sentinel/overview) | Stores scan events, findings, and station outcomes so operators can review them with drill telemetry. | In development |
| Microsoft Security Copilot | Summarizes security findings for review. Current Forge responses are simulated in the preview control plane. | In development |

## Forensics

Forensics helps operators inspect a recovered copy or incident dataset without connecting it back to production. Not every validation drill needs this station.

| Tool | What it does at this station | Forge integration status |
| --- | --- | --- |
| [Microsoft Sentinel and Log Analytics](https://learn.microsoft.com/azure/sentinel/overview) | Provides the investigation workspace for drill logs, analytics rules, hunting queries, and workbooks. | In development |
| Microsoft Security Copilot | Drafts investigation summaries and helps explain findings. Forge currently simulates these responses. | In development |
| [Azure Key Vault](https://learn.microsoft.com/azure/key-vault/general/overview) | Protects keys, secrets, and signing material used by the forensic workflow. | In development |
| [Azure Confidential Ledger](https://learn.microsoft.com/azure/confidential-ledger/overview) | Holds the one entry for each drill that the evidence chain writes, with the hash of the evidence bundle. No forensic event is written to it. | In development |
| Microsoft Entra ID | Provides identity boundaries and managed identities for forensic tooling and operator access. | In development |

## Validate

Validate proves that the recovered workload is usable. Forge checks deployment shape, service health, application probes, and optional resilience experiments.

| Tool | What it does at this station | Forge integration status |
| --- | --- | --- |
| [Azure Resource Graph](https://learn.microsoft.com/azure/governance/resource-graph/overview) | Compares deployed cell resources with the expected topology and records inventory evidence. | In development |
| [Azure Policy](https://learn.microsoft.com/azure/governance/policy/overview) | Evaluates whether the cell and restored resources remain within expected guardrails. | In development |
| [Azure Chaos Studio](https://learn.microsoft.com/azure/chaos-studio/chaos-studio-overview) | Runs optional fault-injection experiments after restore. Bicep modules exist, but end-to-end experiments are still in development. | In development |
| [Microsoft Sentinel and Log Analytics](https://learn.microsoft.com/azure/sentinel/overview) | Stores validation outcomes, station timing, and recovery confidence score inputs. | In development |
| [Azure Container Apps](https://learn.microsoft.com/azure/container-apps/overview) | Runs drill jobs, probes, or plug-in workers with scoped managed identities. | In development |

## Recover

Recover uses validated evidence to support a restoration decision. Forge can coordinate recovery evidence and target-state checks, but production recovery remains an explicit operator action.

| Tool | What it does at this station | Forge integration status |
| --- | --- | --- |
| [Azure Backup](https://learn.microsoft.com/azure/backup/backup-overview) | Restores protected data or workloads through supported restore operations. Forge tracks the selected recovery point and outcome. Its restore providers for virtual machines, managed disks, Azure Files and Blob ask Azure Backup to restore into the twin resource group and never over the source; they're built and tested offline and not yet validated live. The providers for SQL Server databases in virtual machines and for AKS (through Azure Backup for AKS) also ask Azure Backup to restore, into a VM of the twin and a new private cluster of the twin, with the same status. | In development |
| MARS and Microsoft Azure Backup Server (MABS) | MARS is Windows-only and supplies a file restore adapter; the optional MABS adapter remains unavailable unless a documented scripted restore exists. Both are off in every Forge Cell type and built and tested offline, not yet validated live. MARS uses an Azure VM Run Command `Check` only in a real drill preflight; a plan never sends that command, and no live MARS or MABS restore has run. | In development |
| Azure SQL Database, SQL Managed Instance, Azure Cosmos DB, and Azure Database for PostgreSQL and MySQL flexible servers | Restore a database, an account or a server from the service's own backups. Forge's restore providers for these services restore into a new, private resource of the twin resource group and never over the source; they're built and tested offline and not yet validated live. | In development |
| [Azure Site Recovery](https://learn.microsoft.com/azure/site-recovery/site-recovery-overview) | Supports failover and failback patterns for replicated workloads. Forge integration for these flows is planned. | Planned |
| [Microsoft Defender for Cloud](https://learn.microsoft.com/azure/defender-for-cloud/defender-for-cloud-introduction) | Checks posture of recovered resources before they are trusted. | In development |
| [Azure Key Vault](https://learn.microsoft.com/azure/key-vault/general/overview) | Protects signing keys, credentials, and controlled recovery secrets. | In development |
| [Azure Confidential Ledger](https://learn.microsoft.com/azure/confidential-ledger/overview) | Holds the one entry for each drill that the evidence chain writes, with the hash of the evidence bundle. No recovery event is written to it. | In development |
| Microsoft Entra ID | Controls access to recovery actions through Azure identity and managed identities. | In development |

## Cross-station platform tools

Some services aren't tied to a single station. They provide the hosting and network boundary that makes the station model safe to run.

| Tool | Where it applies | What Forge uses it for | Forge integration status |
| --- | --- | --- | --- |
| [Azure Container Apps](https://learn.microsoft.com/azure/container-apps/overview) | Ingest, Scan, Validate | Sandboxed plug-in workers and drill runner jobs. | In development |
| [Azure Cosmos DB](https://learn.microsoft.com/azure/cosmos-db/introduction) | All stations | The partner and capability catalog today. Other control-plane state is held in memory, and storing it here is planned. | In development |
| [Azure Firewall](https://learn.microsoft.com/azure/firewall/overview) | All stations | Controlled egress from isolated cells and plug-in sandboxes. | In development |
| [Azure Private Link](https://learn.microsoft.com/azure/private-link/private-link-overview) | All stations | Private connectivity to supported Azure services. | In development |
| [Azure Bastion](https://learn.microsoft.com/azure/bastion/bastion-overview) | Forensics, Validate, Recover | Controlled operator RDP or SSH access without public IP addresses. | In development |

## Evidence after the stations

After a drill is scored, the evidence chain is designed to seal its results. It isn't a station, and it's in development. [Evidence and verification](/azure-resilience-forge/architecture/platform/evidence-and-verification/) has the detail.

| Tool | What it's designed to do in the evidence chain | Forge integration status |
| --- | --- | --- |
| [Log Analytics data export](https://learn.microsoft.com/azure/azure-monitor/logs/logs-data-export) | Copy the Forge result table to the evidence storage account. | In development |
| [Azure Blob Storage](https://learn.microsoft.com/azure/storage/blobs/storage-blobs-introduction) | Keep the exported table and the evidence bundle in a storage account that is separate from the twin, with a time-based retention policy that Forge creates unlocked and never locks. | In development |
| [Azure Key Vault](https://learn.microsoft.com/azure/key-vault/general/overview) | Sign the bundle hash with an ES256 key. Forge never holds the private key. | In development |
| [Azure Confidential Ledger](https://learn.microsoft.com/azure/confidential-ledger/overview) | Hold one entry for each drill with the bundle hash, with a receipt that is checked offline. | In development |
| [Azure Policy](https://learn.microsoft.com/azure/governance/policy/overview) and [Microsoft Purview](https://learn.microsoft.com/purview/compliance-manager) | Azure Policy supplies the control identifiers that categories of evidence are mapped to. Microsoft Purview assessments are portal-only and carry no identifiers here. A mapping supports review. It doesn't state that a framework has been attained. | In development |

## Related

- [Microsoft services](/azure-resilience-forge/architecture/platform/microsoft-services/)
- [Evidence and verification](/azure-resilience-forge/architecture/platform/evidence-and-verification/)
- [Plug-in pipeline](/azure-resilience-forge/architecture/platform/plugin-pipeline/)
- [Validation drill](/azure-resilience-forge/architecture/patterns/validation-drill/)
- [Clean-room recovery](/azure-resilience-forge/manual/recovery/clean-room-recovery/)
- [Manifest schema](/azure-resilience-forge/manual/reference/manifest-schema/)
