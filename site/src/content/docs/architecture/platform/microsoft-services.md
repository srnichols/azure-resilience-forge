---
title: Microsoft services
description: How Forge composes Microsoft services for protection, validation, evidence, security, and isolated recovery drills.
sidebar:
  order: 2
  badge:
    text: In development
    variant: caution
---

:::caution[Preview]
The public preview includes the control plane's deployed platform services and external results reader. Several recovery integrations remain project-source-only, and demo responses are simulated. Check the status in each row before treating an integration as usable or as live evidence.
:::

Azure Resilience Forge composes Microsoft services instead of replacing them. Forge creates an isolated Forge Cell, coordinates a drill, reads signals from the services you already use, records evidence, and removes temporary resources when the drill ends.

This page lists the Microsoft services in the current architecture and how Forge uses each one.

## Design choice: compose, don't replace

Forge is a harness and dashboard for recovery proof. It doesn't become your backup system, security information and event management (SIEM), identity provider, or network firewall. Instead, it uses purpose-built Microsoft services at the point where each one is strongest:

- Protection services provide recovery points or replication paths.
- Security services scan the isolated copy before you trust it.
- Evidence services protect keys, identities, and audit records.
- Validation services check that the recovered workload matches expectations.
- Platform services host the drill runner, data store, and isolated network.

This keeps Forge small and auditable. It also means each integration must be explicit about status. A service marked **Preview** has a usable public path with stated limits. **In development** means the implementation or complete evidence path remains incomplete or pending public import. **Planned** means it is designed but not built.

:::note[Episodic use]
Forge turns drill-scoped security and validation tooling on for the isolated Forge Cell, then removes it with the cell. You pay for the drill window and retained evidence, not for a long-running duplicate recovery environment. Actual charges depend on your Azure configuration and the services you enable.
:::

## Protection and recovery

| Service | What it does | How Forge uses it | Forge integration status |
| --- | --- | --- | --- |
| [Resiliency in Azure](https://learn.microsoft.com/azure/resiliency/resiliency-overview) and [Azure Infrastructure Resiliency Manager](https://learn.microsoft.com/azure/resiliency/infrastructure-resiliency-manager-overview) (preview) | Brings infrastructure resiliency (including zone-outage drills), data resiliency (backup and replication at scale), and cyber recovery into one experience for assessing and strengthening resiliency posture. Infrastructure Resiliency Manager holds goals, posture, drills, and recovery plans. Posture, goals, and recommendations cost nothing extra without a usage plan, and [drills and recovery plans](https://learn.microsoft.com/azure/resiliency/infrastructure-resiliency-manager-pricing) are paid usage-plan features that Microsoft bills. | An optional, read-only signal. A read-only adapter is designed to read goal and posture data through a preview API, with GET requests. It's off by default, reports `unavailable(shape-unconfirmed)`, and stays planned until a reviewed, sanitized capture confirms the response shape. Forge never starts a drill, a failover, a reprotect, or a recovery plan in these services. | Planned |
| [Azure Backup](https://learn.microsoft.com/azure/backup/backup-overview) | Protects Azure and hybrid workloads with backups, vaults, restore operations, soft delete, and immutability options. | Forge asks a backup implementation to restore or mount a selected recovery point into an isolated Forge Cell, then measures whether the restored workload meets recovery time objective (RTO) and recovery point objective (RPO) targets. The current drill pipeline has been exercised with a mock backup plug-in. The Azure Backup restore providers for virtual machines, managed disks, Azure Files and Blob ask Azure Backup to restore into the twin resource group and never over the source; they're built and tested offline and not yet validated live. The restore providers for SQL Server databases in virtual machines and for AKS (through Azure Backup for AKS) also ask Azure Backup to restore, into a VM of the twin and a new private cluster of the twin; they're built and tested offline and not yet validated live too. The protection-posture modules read the settings, backup policies and protected items of your Recovery Services and Backup vaults and their Resource Guard proxies, with read-only Azure Resource Graph queries and Azure Resource Manager GET calls; they're built and tested offline and not yet validated live. | In development |
| Azure SQL Database, SQL Managed Instance, Azure Cosmos DB, and Azure Database for PostgreSQL and MySQL flexible servers | Back up their own data and offer point-in-time restore, geo-restore or long-term retention, depending on the service. | Forge's restore providers for these services restore a database, an account or a server into a new, private resource of the twin resource group and never over the source. They're built and tested offline and not yet validated live, and none of them reads the restored data. | In development |
| [Azure Site Recovery](https://learn.microsoft.com/azure/site-recovery/site-recovery-overview) | Replicates supported workloads and can run test failovers into an isolated network. | A restore provider maps a test failover into the restore stage and cleanup contract: it starts a test failover of a replicated Azure virtual machine into an isolated network of the twin, and a cleanup handler ends it. Two `protect` modules read the replication health and the hybrid prerequisites of a vault with read-only calls, and an optional provider rehearses an Azure Migrate test migration. They're in the public tree, built and tested offline against a stateful fake of the Site Recovery service, and they haven't run against Azure. Live end-to-end acceptance remains open. Standby cell activation is still planned. | In development |

## Security

| Service | What it does | How Forge uses it | Forge integration status |
| --- | --- | --- | --- |
| [Microsoft Defender for Cloud](https://learn.microsoft.com/azure/defender-for-cloud/defender-for-cloud-introduction) | Provides cloud security posture management and workload protection signals across Azure and hybrid resources. | Forge reads Defender assessments and alerts through a scan module, as part of restore-time security checks and the recovery confidence score. | In development |
| [Defender for Storage malware scanning](https://learn.microsoft.com/azure/defender-for-cloud/defender-for-storage-introduction) | Scans newly uploaded blobs for malware when configured on a storage account. | A scan module starts an on-demand scan of the restored storage accounts and reads the verdict before validation steps trust the content. No malware detection has been verified yet. | In development |
| [Microsoft Sentinel and Log Analytics](https://learn.microsoft.com/azure/sentinel/overview) | Collects security telemetry, runs analytics rules, supports hunting, and hosts workbooks. | Forge is designed to write drill events, station results, and score records to custom Sentinel tables (sending drill results is planned) and uses workbooks for operational views. Sentinel content is in development. | In development |
| Microsoft Security Copilot | Assists security teams with natural-language investigation and summarization over supported security data. | Forge previews AI-assisted drill summaries and investigation prompts. In the current control plane, Security Copilot responses are simulated. | In development |

## Evidence and trust

| Service | What it does | How Forge uses it | Forge integration status |
| --- | --- | --- | --- |
| [Azure Key Vault](https://learn.microsoft.com/azure/key-vault/general/overview) | Stores keys, secrets, and certificates behind Azure identity and access controls. | Forge uses Key Vault for drill-scoped secrets, signing material, and managed identity based access patterns. In the evidence chain, Key Vault is designed to sign a drill's bundle hash with an ES256 key, and Forge never holds the private key. Secrets shouldn't be stored in manifests, scripts, or source. | In development |
| [Azure Confidential Ledger](https://learn.microsoft.com/azure/confidential-ledger/overview) | Provides an append-only ledger for tamper-evident records. | In the evidence chain, Forge is designed to write one entry for each drill that holds the hash of the drill's evidence bundle, and to check the entry's receipt offline. That step writes to a ledger that already exists. It's built and tested offline and hasn't written to a real ledger yet. | In development |
| [Azure Blob Storage](https://learn.microsoft.com/azure/storage/blobs/storage-blobs-introduction) | Stores blobs, and can apply a time-based retention policy to them as [immutable storage](https://learn.microsoft.com/azure/storage/blobs/immutable-storage-overview). | A Log Analytics data export is designed to copy the Forge result table to a storage account that is separate from the twin, and Forge is designed to publish each evidence bundle there, so that deleting the twin doesn't delete the evidence. Forge creates the retention policy unlocked and never locks it. | In development |
| Microsoft Entra ID | Provides identity, authentication, authorization, and managed identity integration for Azure resources. | The public control-plane deployment uses Microsoft Entra ID roles and managed identity. The Private installer can create or reconcile the app, roles, operator assignment, and federated credential; live sign-in acceptance remains a release gate. | Preview |

## Validation

| Service | What it does | How Forge uses it | Forge integration status |
| --- | --- | --- | --- |
| [Azure Chaos Studio](https://learn.microsoft.com/azure/chaos-studio/chaos-studio-overview) | Runs controlled fault-injection experiments against supported Azure resources. | Forge can use Chaos Studio experiments to prove the recovered workload survives selected faults after restore. Bicep modules exist, but end-to-end use is still in development. | In development |
| [Azure Resource Graph](https://learn.microsoft.com/azure/governance/resource-graph/overview) | Queries Azure resource inventory across subscriptions with a KQL-like query language. | Forge uses inventory queries to compare expected cell topology with deployed resources and to support validation evidence. Some infrastructure discovery inputs are simulated. The protection-posture modules also use read-only queries to list the Recovery Services and Backup vaults in scope, their backup policies and their protected items; they're built and tested offline and not yet validated live. The topology reader reads a source resource group through nine read-only queries, and the drift engine compares a source group with a twin group; both are built and tested offline, are off in every Forge Cell type and are not yet validated live. | In development |
| [Azure Policy](https://learn.microsoft.com/azure/governance/policy/overview) | Evaluates and enforces resource compliance rules. | With the option `profile` set to `full`, the drift engine reads the non-compliant policy states of a source group and of a twin group through Azure Resource Graph, and the guardrails module plans three policy assignments of built-in definitions on the twin group and reads them back. Both are built, tested offline where the public tree has the tests, and not yet validated live, and both are off in every Forge Cell type. | In development |

## Platform

| Service | What it does | How Forge uses it | Forge integration status |
| --- | --- | --- | --- |
| [Azure Container Apps](https://learn.microsoft.com/azure/container-apps/overview) | Runs containerized applications and jobs without managing Kubernetes clusters. | The public control plane runs on Container Apps with health probes and managed identity. Project-source plug-in and drill jobs use separate sandbox patterns. | Preview |
| [Azure Cosmos DB](https://learn.microsoft.com/azure/cosmos-db/introduction) | Provides a globally distributed NoSQL database service. | Outside demo mode, the public control plane selects Cosmos-backed operational stores and fails closed when they aren't available. Live restart, scale-out, and first-customer acceptance are still release gates. | Preview |
| [Azure Firewall](https://learn.microsoft.com/azure/firewall/overview) | Provides managed network firewalling, filtering, and controlled egress. | Forge uses firewall-controlled egress so isolated cells and plug-ins reach only approved endpoints. | In development |
| [Azure Private Link](https://learn.microsoft.com/azure/private-link/private-link-overview) | Provides private connectivity to supported Azure services over private endpoints. | The public Private control-plane deployment supports private connectivity and fail-closed ingress. Forge Cell private endpoints remain project-source modules pending import. | Preview |
| [Azure Bastion](https://learn.microsoft.com/azure/bastion/bastion-overview) | Provides browser-based Remote Desktop Protocol (RDP) and Secure Shell (SSH) access to virtual machines without public IP addresses. | Forge can include Bastion for controlled operator access to isolated cells when debugging or recovery procedures require it. | In development |

## Related

- [Control plane](/azure-resilience-forge/architecture/platform/control-plane/)
- [Microsoft tool matrix](/azure-resilience-forge/architecture/platform/microsoft-tool-matrix/)
- [Evidence and verification](/azure-resilience-forge/architecture/platform/evidence-and-verification/)
- [Plug-in pipeline](/azure-resilience-forge/architecture/platform/plugin-pipeline/)
- [Validation drill](/azure-resilience-forge/architecture/patterns/validation-drill/)
- [Monitoring](/azure-resilience-forge/manual/operate/monitoring/)
