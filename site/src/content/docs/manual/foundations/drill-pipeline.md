---
title: The drill pipeline
description: Understand the in-development validation drill pipeline, stations, scoring, and planned drift checks.
sidebar:
  order: 6
  badge:
    text: In development
    variant: caution
---

The validation drill pipeline is the target repeatable workflow that turns a backup into evidence. It creates or uses an isolated Validation Twin, restores data, checks that data and the environment, then produces a recovery confidence score. The goal is the [recovery proof](/azure-resilience-forge/manual/foundations/recovery-proof/): one real recovery, with no simulated stage in the chain.

:::caution[Public release boundary]
The six-stage Bicep/PowerShell implementation described here exists in project source and is pending public import. It is not runnable from this public preview release tree. The public-preview portal has a separate simulated workflow.
:::

In project source, the pipeline has been exercised with a mock backup plug-in, not with real production backups. Its deploy and cleanup ends have also run on real Azure in a test subscription, but the score from that run isn't evidence that anything can be recovered, because the mock plug-in supplied stages 2 to 5. Cleanup uses a separate operator-run script and is not automatic.

![PROJECT SOURCE: a six-stage mock-backed pipeline implemented upstream and pending public import. PUBLIC PREVIEW: portal simulation only. TARGET: real restore, measured RTO/RPO, Sentinel publication, retained live evidence, and automatic cleanup.](../../../../assets/diagrams/drill-steps-and-clock-1.svg)

_Figure: Source stages 2 to 5 use mock evidence and are not present in the public release tree. RTO/RPO measurement and automatic cleanup are target capabilities._

## Steps, stages, and stations

Four words describe the same drill at different levels, so it helps to keep them apart.

| Word | What it means | How many |
| --- | --- | --- |
| Step | The plain-language view of a drill: create the cell, restore, check, test, score and clean up. This is how the rest of the documentation talks about a drill. | 5 |
| Stage | One script in the PowerShell pipeline that runs a drill. | 6 |
| Station | One of the five jobs a plug-in can do in the control plane's pipeline view: Ingest, Scan, Forensics, Validate, and Recover. | 5 |
| Module | One switchable check or action that runs inside a stage, such as a scan module in stage 4. A module isn't a plug-in. | Varies |

In project source, the steps and stages line up like this: step 1 is stage 1, step 2 is stage 2, step 3 is stages 3 and 4, step 4 is stage 5, and step 5 is stage 6. These scripts are pending public import. Cleanup isn't one of the six stages. Every project-source Validation Twin records an expiry time, and a separate operator-run script, `Invoke-TtlCleanup.ps1`, deletes it when an operator runs the script. The script deletes a resource group only when the group's own tags show that it belongs to the drill, and it refuses otherwise. The driver doesn't run it automatically. In restore-provider mode, the project-source driver removes the resources that the restore created when the drill ends, but never the twin. [First validation drill](/azure-resilience-forge/manual/recovery/first-validation-drill/#postflight-cleanup) documents the source procedure after public import.

## Pipeline stages

The project-source PowerShell driver runs six stages in order. The public preview release tree does not contain these scripts:

| Stage | Script | Purpose |
| --- | --- | --- |
| 1. Deploy | `stage-1-deploy.ps1` | Run `what-if`, then deploy an ephemeral Validation Twin when approved. |
| 2. Restore | `stage-2-restore.ps1` | By default, the plug-in dispatcher restores or mounts the backup data. With `-RestoreMode provider`, a [restore provider](#stage-modules-and-restore-providers) restores it instead. |
| 3. Integrity | `stage-3-integrity.ps1` | Check restored data for integrity failures. In project source this stage still calls the plug-in. [Checks inside the recovered environment](#integrity-checks-inside-the-recovered-environment) are in development. |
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

The scan profile resolver, the plan script `Get-ScanPlan.ps1` that prints the preview described above, and the scan orchestrator that runs the enabled modules in one process and builds the gate outcome are in the public tree, in `src/scripts/dr-pipeline` (`lib/ScanProfile.psm1` and `lib/ScanOrchestrator.psm1`). So are the scripts of the four modules, in `src/scripts/dr-pipeline/scan-engines`, with the two query libraries that they use (`lib/ScanQuery.psm1` and `lib/ScanThreatIntel.psm1`). All of it is built and tested offline and not yet validated live. The twelve planned modules have no script yet.

:::caution[What has run]
The scan modules are tested offline against hand-written replies that have the shape of what the services answer and hold invented values. Their code was written against what live services answered to manual reads, and no recording of those reads is in the repository. No scan module has been validated live, and no malware detection has been verified. A drill still restores through the mock plug-in, which records no references to restored data, so the modules that read restored data answer `unavailable` in a drill today.
:::

## Stage modules and restore providers

Scan modules are one kind of **stage module**: a switchable module that runs inside one stage and returns measurements, findings, and coverage. The same contract works at every stage, and a stage profile (`-StageProfilePath`) switches the modules on. In project source, the deploy, restore, and score stages accept a stage profile, and the scan stage accepts a scan profile. Modules exist for protection posture, the twin build, restore providers, and scoring. The eight protection-posture modules, the four Azure Backup restore providers, the six data-service restore providers and the three replication restore providers are in the public tree, built and tested offline and not yet validated live; [Protection posture modules](#protection-posture-modules) says what the posture modules check, and [Azure Backup restore providers](#azure-backup-restore-providers), [Data-service restore providers](#data-service-restore-providers) and [Replication restore providers](#replication-restore-providers) say what the providers do. The six modules of the drill lifecycle group are in the public tree too, built and tested offline and not yet validated live, and [Drill lifecycle jobs](#drill-lifecycle-jobs) says what they and the four lifecycle jobs do. The integrity and functional stages still call the plug-in until their modules are built. Stage modules are in development.

Stage 2 has a second mode for **restore providers**. With `-RestoreMode provider`, the driver asks a restore provider to restore the recovery point. The manifest's `source.backupProvider` picks it: an Azure service first, then an open-source tool, then a third-party adapter. If the manifest names a provider that can't be used, Forge doesn't try another kind, and stage 2 fails instead.

By design, Forge conducts the restore and measures it. Your own backup service stays the data plane, Forge writes no backup data of its own, and it doesn't change your backup policy, vault settings, or replication settings during a drill.

Around the provider, the framework supplies:

- A pre-flight that checks the prerequisites before anything is created.
- A role helper that assigns an Azure role for one restore call, waits for it to take effect, and removes it afterwards.
- One cleanup executor that removes only the resources that the restore created, each through a handler that proves this run created it. In the project-source driver, a removal that fails is recorded in `cleanup-result.json`, and a drill that would otherwise succeed exits with code 3.

The framework is in the public tree, in `src/scripts/dr-pipeline/lib`, built and tested offline and not yet validated live. `RestoreProvider.psm1` chooses one provider for each call and runs it once. It skips a provider for one of six reasons (disabled, not implemented, planned, not applicable, not requested, or lower precedence), and when the manifest names a provider that it skips, it chooses none and never falls through to another. `RestorePreflight.psm1` holds the eight read-only checks (private endpoints, private DNS zones, the target group, the target network, key access, the role of the caller, vCPU quota and region), and each one fails closed. `RestoreRole.psm1` refuses Owner, Contributor, User Access Administrator, Role Based Access Control Administrator and Security Admin as roles of a module, and it revokes a role that it granted through the cleanup executor. Seventeen cleanup handlers are in `stage-modules/restore/cleanup`: four core ones that several providers share (private DNS zone, private endpoint, role assignment and storage account), four that the Azure Backup providers use (virtual machine, managed disk, network interface and restored disk set), seven that the data-service providers use (SQL server, SQL database, Cosmos DB account, PostgreSQL server, MySQL server, AKS cluster and SQL Server database in a VM) and two that the replication providers use (Site Recovery test failover and Azure Migrate test migration).

The Azure Backup REST client, `lib/AzureBackupRest.psm1`, is the one door toward Microsoft.RecoveryServices and Microsoft.DataProtection that the Azure Backup restore providers use. It sends reads and exactly three POST actions (the restore of a recovery point, the validation of a restore and the restorable time ranges of a Backup instance), and it refuses every other call before `az` starts. Its twin-side counterpart writes to Compute, Network and Storage inside the twin resource group and nowhere else, and it never sends a removal.

:::caution[What has run]
The project-source framework has provider adapters, preflight checks, role grants, and cleanup handlers, with offline contract coverage against fakes and recorded API answers. The framework (provider resolution, the pre-flight checks, the role helper, the cleanup executor with its core handlers, and a generic provider suite), the Azure Backup REST client, the four Azure Backup restore providers, the six data-service restore providers and the three replication restore providers are in the public release tree, built and tested offline and not yet validated live; the provider adapters for hybrid backup aren't, and the recorded API answers aren't published. The public tests run against a fake of Azure Resource Manager, a fake `az` and, for the replication providers, a stateful fake of the Site Recovery service, so no restore provider has run against a live subscription. End-to-end restore and cleanup acceptance for live backups isn't complete. By default, the source pipeline still uses the plug-in dispatcher.
:::

## Azure Backup restore providers

Four restore providers for Azure Backup are in the public tree, in `src/scripts/dr-pipeline/stage-modules/restore`. They plug into the framework above. Each one restores into the sealed twin resource group and never over the source, and each records a resource in the cleanup list before it creates it. A manifest can name the provider in `spec.restore.provider`. Without a name, the framework chooses among the providers that the Forge Cell type switches on, and by default that is `azure-backup-vm`. If you switch on more than one and name none, it takes the lowest id, so name the provider that you want. Restore providers are in development.

| Provider | What it restores | Default |
| --- | --- | --- |
| `azure-backup-vm` | The disks of one virtual machine, or of a batch of up to 100, from a Recovery Services vault into the twin group. By default the provider then creates a network interface with no public IP and the VM. | On in every Forge Cell type except Analytics Twins: advisory for Validation Twins, and a required gate for Recovery Twins and Forensic Twins. |
| `azure-backup-disk` | A snapshot-tier recovery point of a managed disk in a Backup vault, to a new disk in the twin group. The vault's identity holds a custom role for the length of the call, and the provider tags the disk afterwards, because the Backup service creates it without tags. | Off in every Forge Cell type. |
| `azure-backup-files` | An Azure Files share, or up to 99 files and folders of it, from a Recovery Services vault into a run-named folder of a new file share, in a new storage account that belongs to the run. A file that already exists is skipped and never overwritten. The provider assigns no role. | Off in every Forge Cell type. |
| `azure-backup-blob` | The chosen containers (up to 100) of a vaulted Blob backup in a Backup vault, into a new storage account that belongs to the run. An operational Blob backup restores in place, over the source account, so the provider answers `unavailable(in-place-only)`, reads the restorable time range, creates nothing and sends no restore request. | Off in every Forge Cell type. |

Four libraries in `src/scripts/dr-pipeline/lib` serve them:

- `AzureBackupRecoveryPoint.psm1` chooses the recovery point and applies the documented rules of where it may be restored. It picks the newest valid point that isn't later than a time that you give, or the exact point that you name, with a preference for the snapshot tier or the vault tier. The rules cover a restore into another subscription (Cross Subscription Restore), a restore into another region (Cross Region Restore) and retention. Its functions are pure: they read no clock, call no Azure service and change nothing, and a fact that isn't given counts as unknown and never lets a restore through. The virtual machine and disk providers report a restore into another region as `unavailable(region)`, because the facts that it needs haven't been observed.
- `RestoreWaves.psm1` runs a bulk restore in waves, and `azure-backup-vm` uses it for a batch. Forge knows of no published restore limit, so the defaults are Forge's own: five items to a wave, five at a time, five attempts, and a wait of 30, 60, 120, 240 and 480 seconds for an item that Azure Backup throttled. It stops starting items at a deadline, never cancels a running job, and writes a bounded report, `restore-waves.json`, that holds no request body, URL, token or error message.
- `RestoreWarmShell.psm1` is the warm shell. It finds a pre-staged VM in the twin group, checks the restored disks against it (region, zone, OS type, Hyper-V generation, OS disk size, storage type and encryption), swaps the restored disks in, starts the VM and measures the time. A failed swap puts the original disks back. `azure-backup-vm` uses it when its `warmShell` option is `prefer` or `require`, and the default is `off`. A swap approximates a live mount: it isn't zero-copy or instant, and it uses up the shell, because the restored disks stay attached to it until someone detaches them.
- `AzureBackupRest.psm1`, described above, is the door that all four providers use.

When the vault's system-assigned identity restores, the virtual machine, disk and Blob providers grant it a custom role (`Forge Backup VM Restore Target`, `Forge Backup Disk Restore Target` and `Forge Backup Blob Restore Target`) for the length of one restore. They read the role by name, and they're unavailable when it's missing, defined twice, malformed or too wide. None of them creates a role definition, and the script that grants the roles that the providers need isn't in the public tree.

Four cleanup handlers belong to these providers. `vm`, `network-interface` and `disk` each remove one resource that the run-id tag proves the run created. The Backup service creates a restored disk without tags, so the disk provider tags it, and the `disk` handler refuses a disk that has no tag of the run. `restored-disk-set` removes the disks that the Backup service named itself. It finds them through the restore job, keeps the disks that the job lists or that carry the run's tag, provided that they were created at or after the request, and removes them one by one. Neither disk handler removes a disk that a machine still holds. When the restore job can't be named, nothing is proven for the disk set and nothing is removed, and the disks stay in the twin group until the group is removed.

:::caution[What has run]
The four providers are built and tested offline, against a fake of Azure Resource Manager and a fake `az`, and no test makes an `az` call. None of them has been validated against a live Azure Backup vault, and the request shapes of the disk, files and blob providers come from documentation, and no call that uses them has been seen to work against Azure. A test that needs the recording of a live read skips with a reason, and those recordings aren't in the repository. This code has not yet judged or requested a real restore. The restore providers for hybrid backup, the script that grants the roles that the providers need, and the drill driver that runs a provider in a drill aren't in the public tree.
:::

## Data-service restore providers

Six restore providers for Azure data services are in the public tree, in `src/scripts/dr-pipeline/stage-modules/restore`. Like the Azure Backup providers, each one restores into a new resource and never over the source, and each records a resource in the cleanup list before the call that creates it. A restored server, account or cluster that isn't private isn't accepted. None of the six sets a password, and the Azure SQL and PostgreSQL providers make the administrator of the new server a Microsoft Entra object id. Restore providers are in development.

| Provider | What it restores |
| --- | --- |
| `azure-sql-restore` | An Azure SQL database into a new logical server of the twin group, by geo-restore or from a long-term retention backup, or a database into an existing SQL managed instance that you name. The new server has public network access off, TLS 1.2 and a Microsoft Entra-only administrator. A point in time that is inside the short-term retention window and has no long-term retention backup at or before it is `unavailable(pitr-same-server)`, because that restore targets the source server, and Forge never writes to it. |
| `cosmos-restore` | An Azure Cosmos DB account on continuous backup, to a point in time, into a new account. The request turns public network access and local authentication off, and the provider works through Azure Resource Manager, with no key, no connection string and no data-plane call. Forge never changes a backup mode, so a source that isn't on continuous backup, or that uses the API for Cassandra, isn't restored. |
| `postgres-flex-restore` | A PostgreSQL flexible server, to a point in time, into a new server in a delegated subnet of the twin network, with Microsoft Entra authentication on and password authentication off. A source that uses public access is `unavailable(target-vnet)`. |
| `mysql-flex-restore` | A MySQL flexible server, to a point in time, into a new server in a delegated subnet of the twin network. It uses the native point-in-time restore and makes no call to Azure Backup. |
| `sql-vm-restore` | A SQL Server database that Azure Backup protects inside a Windows VM, as a new database or as files, into a VM of the twin that you registered with the same vault beforehand. It never restores to the original location and never overwrites. |
| `aks-backup-restore` | An Azure Backup for AKS recovery point into a new private cluster of the twin, with one node. A vault-tier recovery point is unavailable as shipped, because that restore leaves resources in a staging group that no cleanup ref names. The call needs a subnet of the twin network for the node, in `options.nodeSubnetId`, and with Azure Files volumes on, which is the default, the twin has to be in the subscription and region of the source cluster. |

`azure-sql-restore`, `cosmos-restore`, `postgres-flex-restore` and `sql-vm-restore` are on by default, as gates that aren't required, in Validation Twins, ephemeral Recovery Twins and Forensic Twins, and off in persistent Recovery Twins and Analytics Twins. `mysql-flex-restore` and `aks-backup-restore` are off in every Forge Cell type. The resolver of the framework, `Resolve-RestorePlan`, doesn't choose any of the six yet: it picks a provider by the backup source that the manifest names, and the descriptors of these six list none, so it reports each of them as `not-applicable`. A stage plan still runs the preflights of the four that are on.

Each provider runs a read-only pre-flight before it creates anything. When a check doesn't pass, it answers `unavailable` with the check that failed and creates nothing. The checks include the restore window of the source, the region of the twin, which is the region of the source for most providers, and the rights that the restore needs. A provider verifies those rights and doesn't grant them, apart from the AKS provider, which gives a few built-in roles to the identity of the Backup vault and to the Backup extension for the length of one restore, through the role helper, and takes them back. The script that grants the roles that the providers need isn't in the public tree.

`lib/DataServiceRestore.Common.psm1` holds what the six providers and their cleanup handlers share, in twelve functions: the api-version of each service, the source of a restore, the check of a requested time against the restore window, the deterministic name of what a provider creates (a prefix and a hash of the run id), the Microsoft Entra administrator of a restored server, a bounded wait for a read to settle, the private access of a SQL server or a Cosmos DB account (a private DNS zone, its link, a private endpoint and its zone group), the delegated subnet and the private DNS zone of a flexible server, the rule that says whether a restored resource is private, the containment of a write, and two thin wrappers over the framework: the proof that a resource carries the run-id tag, and the one cleanup delete. The containment refuses a write to the source, to a protected group or to any group but the twin group. The one exception is a database on the SQL managed instance that you name. The library reaches Azure through `Invoke-ScanAzRest` and `Invoke-ScanAzGraph`, and it sends no removal of its own.

Seven cleanup handlers belong to these providers. `sql-server`, `sql-database`, `cosmos-account`, `postgres-server`, `mysql-server` and `aks-cluster` each remove one resource that the run-id tag proves the run created, through the one cleanup delete of the framework. The `aks-cluster` handler reads the name of the node resource group of the cluster before the delete, and counts the cluster as removed when neither the cluster nor that group can be read afterwards. `sql-vm-database` removes nothing: a database that Azure Backup restores inside a twin VM is no Azure resource and goes away with the VM, so the handler proves the ref, by the twin group of the VM and by the name or path that the run chose, and stops there.

:::caution[What has run]
The six providers are built and tested offline, against a strict fake of `az` that records every call and fails any call that no route answers, and against answers that are written by hand from the REST reference and the documentation of the services, with made-up values. None of them has restored a database, an account, a server or a cluster in a live subscription, and no call that they send has been seen to work against Azure. The tests of the providers for SQL Server on a VM and for MySQL flexible server, and of the `mysql-server` cleanup handler, aren't in the public tree, because they read the role action map, which isn't public either. For those two providers the public tests exercise the shared library and the `sql-vm-database` handler. The AKS provider keeps the storage accounts that it creates closed to the public network, and the documentation of the service doesn't say how a restore reaches a closed account, so a live restore into a private cluster may not complete until that is settled. The drill driver that runs a provider in a drill isn't in the public tree.
:::

## Replication restore providers

Three restore providers for replicated machines are in the public tree, in `src/scripts/dr-pipeline/stage-modules/restore`, with a client for the Azure Site Recovery service. Each one starts a test failover or a test migration of a machine whose replication you already run, and a cleanup handler ends the test again. None of the three enables, disables or changes replication, and none starts a planned or unplanned failover, a commit or a reprotect. Each one records the test in the cleanup list before the call that starts it. Restore providers are in development.

| Provider | What it does | Default |
| --- | --- | --- |
| `asr-test-failover` | A test failover of up to six Azure virtual machines (five by default) that Azure Site Recovery replicates from one region to another, from the Recovery Services vault that `options.vaultId` names. It starts the test from the latest processed recovery point, or from the one that `recoveryPointOption` picks, waits for the job to reach its hand-over and tags the test machine with the run. The test machine is created in the recovery resource group of the item and attached to a network of the twin. `holdMinutes` (120 by default, 480 at most) sets the expiry that the tags carry and the vm-hours that the result reports as its cost. | On, as an advisory module that isn't required, in Validation Twins and in ephemeral and persistent Recovery Twins; off in Forensic Twins and Analytics Twins. |
| `azure-local-asr` | The same test failover for a replicated Azure Local virtual machine. The provider type of an Azure Local item isn't confirmed, so the client reads every such item as another kind, and the provider answers `unavailable(provider-type-unconfirmed)` and writes nothing. | Off in every Forge Cell type. It is optional, and its descriptor gives it the maturity `preview`. |
| `migrate-test-migration` | An Azure Migrate test migration of a VMware machine that Azure Migrate replicates by the agentless method: a rehearsal before a migration, run once and never as a recurring drill. It has no replication RPO and no trend, because a migration item reports none, and it starts no migration and completes none. It reads migration items for the source cloud `on-premises`, which is the default: `azure` answers `unavailable(not-applicable)`, and `aws` and `gcp` answer `unavailable(migration-path-unconfirmed)`, both with no Azure call. | Off in every Forge Cell type. It is optional, and its descriptor gives it the maturity `preview`. |

Each provider needs the id of a Recovery Services vault in `options.vaultId`, and a stage plan that has none shows `asr-test-failover` as skipped for its options, before any Azure call. Before a provider starts anything it runs a read-only pre-flight, and when a check doesn't pass, it answers `unavailable` with the id of that check and creates nothing. The pre-flight of `asr-test-failover` checks the state of the replication (the item is protected, and its health is known and isn't Critical), the recovery point, a pending test failover that this run didn't start, the recovery group (it exists, lies in the subscription and the recovery region of the item, and isn't a protected group), the isolation of the network (the test machine goes to a network of the twin and never to the recovery network of the item, and that network lies in the recovery region of the item), and the target-network, region and role checks of the framework. `azure-local-asr` and `migrate-test-migration` run the same kind of checks on an Azure Local item and on a migration item. `asr-test-failover` never selects a classic VMware or physical item, and when you name one, or it is all that the vault holds, the answer is `unavailable(classic-retired)`. For `asr-test-failover` and `azure-local-asr`, `sourceCloud` set to `aws` or `gcp` answers `unavailable(dr-unsupported)` with no Azure call. None of the three evaluates the vCPU quota, because neither the item nor the client names the size of the test machine.

The client reads the recovery group, region and network and the replication RPO of a replicated item for Azure-to-Azure replication. The field names of the VMware and Hyper-V kinds aren't confirmed, so for those two it reads none of them. The `sourceTypes` option also lists `vmware-modernized` and `hyperv`, but for those two the recovery-group check fails closed, and `asr-replication-health` reports their RPO as `partial(rpo-unavailable)`. The summary of a migration item holds no target group and no target region yet, so the target-group check of `migrate-test-migration` fails closed as well: as built, it starts no test migration.

`lib/AsrReplication.psm1` is the Site Recovery client that the providers, the two protect modules and the two cleanup handlers share. Every call goes through `Invoke-ScanAzRest`. It reads replicated items, recovery points and jobs, and the lists of a vault (replication appliances, recovery services providers, fabrics, and migration items with their recovery points). It sends four POST actions (start and clean up a test failover, start and clean up a test migration) and one PATCH that merges the run tags into the test machine, and it writes a lease file under the artifacts folder of the run. It takes a job id from the replicated item, never from a response header, and it waits on a clock that a test can replace. `lib/AsrCleanupGuard.psm1` is the leftover guard. It finds the test failovers of a vault that still wait for their cleanup and says which run each one belongs to, by a lease file of the run or by the run tags of the test machine, and a test failover that it can't attribute to a run is never given a cleanup ref. It hands the leftovers that it can attribute, once the hold of the test has ended, to the cleanup executor, raises an error when anything of a run is left, and offers a cost guard that does plain arithmetic and fetches no price.

Two `protect` modules read one Recovery Services vault, which `options.vaultId` names, and change nothing in Azure. `asr-replication-health` lists the replicated items and reports their replication health (Normal is healthy, Warning is a medium finding, Critical is high, and any other word is medium and never read as healthy) and the worst replication RPO. With `rpoThresholdSeconds` set, an item above it is one more finding. The RPO is one measurement, `replication.rpo`, and it is left out unless every item reported an RPO. `asr-hybrid-prereqs` reads the providers, fabrics and replication appliances of the vault and reports their health, heartbeat and connection state and the expiry of the provider version. `heartbeatStaleMinutes` and `versionExpiryWarnDays` are 30 by default, both Forge defaults and not Microsoft figures. `asr-hybrid-prereqs` emits no measurement and writes no file. Both report a classic VMware or physical source with a high finding and never count it as covered. Without a vault in the options both answer `unavailable(customer-config)` before any call, and a refused read answers `unavailable(rbac)`. Like `asr-test-failover`, they are on by default, advisory and not required, in Validation Twins and in ephemeral and persistent Recovery Twins, and off in Forensic Twins and Analytics Twins.

Two cleanup handlers belong to these providers: `asr-test-failover`, which `azure-local-asr` uses as well, and `asr-test-migration`. A call that completes keeps its cleanup ref, so that the cleanup executor ends the test later, and a call that doesn't complete ends the test itself, through one cleanup run with an explicit time budget. A handler proves that the test that waits for its cleanup is the run's, by the run id of the ref and the name of the job that the provider recorded, and then asks the service to clean it up through the client. Neither handler holds a delete: the service removes the test machine when it runs the cleanup. A handler waits at most 420 seconds, a Forge default, and never for the deadline of the drill, so an expired drill doesn't stop a cleanup. When the wait runs out, the handler raises `Asr.CleanupNotFinished`, the item stays pending, and the ref stays in the list for the leftover guard.

:::caution[What has run]
The three providers, the Site Recovery client, the leftover guard, the two protect modules and the two cleanup handlers are built and tested offline, against a stateful fake of the Site Recovery service and answers that are written by hand from the Microsoft Learn pages. None of them has started a test failover or a test migration, read a replicated item or cleaned one up in a live subscription, and no call that they send has been seen to work against Azure. Several names in the request and answer shapes (the job names that an item shows while a test runs, the fields of VMware and Hyper-V items, and the members of a migration item) aren't confirmed by a live read, and the code says so where it relies on them. Live acceptance is still open. Standby activation and the failover and failback flows aren't built, and the drill driver that runs a provider in a drill isn't in the public tree.
:::

## Drill lifecycle jobs

Four job scripts of the drill lifecycle are in the public tree, in `src/scripts/dr-pipeline`, with seven libraries, five JSON schemas and six stage modules. They're made to run as Azure Container Apps jobs, and they deal with what comes before and after the six stages of a drill: starting a scheduled drill, claiming its window, removing what a drill leaves behind and reading what it cost. The lifecycle jobs are in development.

| Job script | What one run does |
| --- | --- |
| `Invoke-DrillScheduler.ps1` | The dispatcher, made to run every few minutes. It reads the schedules, lists the drill windows that are open now and starts one execution of the runner job for each window that no runner has claimed. A second trigger for the same window starts nothing. It runs no drill and claims no window itself. |
| `Invoke-ScheduledDrill.ps1` | The runner, one execution for each window. It claims the window, runs the drill script (by default `Invoke-DrDrill.ps1`) as a child process, renews the claim while the drill runs, reads the verdict from `stage-6-result.json`, ends the claim and runs the post-drill hooks: the cost line and, when a workspace is given, a regression check. A hook that fails never changes the verdict. The runner exits with code 0 once it has written `drill.completed`, whatever the verdict. |
| `Invoke-TtlSweep.ps1` | The sweeper. It finds expired drill resources by their run proof. Report mode is the default and deletes nothing. Apply mode, set by `FORGE_SWEEPER_MODE` or the switch `-Apply`, removes them. The job sends no delete of its own: it hands a resource to the restore cleanup executor and a whole twin group to the cleanup script `Invoke-TtlCleanup.ps1`. |
| `Invoke-DrillCostReconcile.ps1` | The daily cost job. It reads the `drill.completed` and `drill.cost` events of the last 30 days from the console logs of the jobs, picks the drills whose cost is due, reads the cost of each one in Cost Management (at most 20 in a run, one query at a time, 15 seconds apart by default) and writes one `drill.cost` event for each. It writes no tag and changes nothing in Azure. |

A drill is scheduled in the `spec.schedule` section of a Forge manifest ([Manifest schema](/azure-resilience-forge/manual/reference/manifest-schema/)). The section takes a `frequency` or a `cron`. The frequencies are fixed UTC crons: `weekly` is Sunday at 02:00, `monthly` is day 1 of the month at 02:00 and `quarterly` is day 1 of January, April, July and October at 02:00. A `cron` is five UTC fields of numbers, `*`, ranges, lists and steps, and it can't fire more often than once an hour. The section can also hold blackout windows, a monthly budget in USD (`budgetUsd`) and a time to live of 30 to 1,440 minutes, which is 480 when it isn't given. Each window gets one run id (`dr-`, the UTC date of the window and eight hexadecimal digits of a hash of the schedule id and the window start) and one marker group, `rg-forge-dt-<RunId>`. The dispatcher starts no runner for a window whose marker group exists. The runner claims the window by creating that group with its tags, passes it to the drill script as the twin group, renews its expiry while the drill runs and ends the claim when the drill is over. Every tag is written with the Tags API operation Merge and never Replace.

With a concurrency limit configured, the dispatcher turns the drill queue on. The queue keeps no state: each tick it reads what is running (the marker groups through Azure Resource Graph and the executions of the runner job) and says for each waiting window whether it's admitted, held or expired. A limit that isn't set takes its default, one drill at a time for each customer and two in all. A window is held with the reason `customer-limit`, `global-limit` or `quota` (the last when a vCPU requirement is set and the region has too few vCPUs left, or the number that is left can't be read), and it expires once it's older than the start window, 120 minutes by default. When the queue can't read what is running, it starts nothing, and the next tick tries again. Without a limit the dispatcher reads nothing of the queue.

When no admission check is given, which is the default of a job, the dispatcher also holds a window for two reasons, in this order. The orphan gate holds it while expired drill resources of an earlier run are still there, so that a failed teardown stops the next drill until someone resolves it. The budget gate adds up the measured cost lines of the schedule for the month, from the `drill.cost` events in the console logs, and holds the window when that spend has reached the `budgetUsd` of the schedule or, projected with the drills that aren't billed yet and one more, would go over it. A schedule with no `budgetUsd` is never held by it, and a spend that can't be read gives a warning and holds nothing. `FORGE_ORPHAN_GATE` and `FORGE_BUDGET_GATE` set each gate to `block` or `warn`, and `block` is the default. Any other value stops the run.

The sweeper needs run proof before it acts: a `drillId` tag of the form `dr-<8 digits>-<8 hex digits>`, a `forge-expires-utc` tag that passed more than 15 minutes ago, a resource group that isn't protected (a name that can't be classified counts as protected), and a read of both tags just before the action that still shows the same values. A run whose marker group says that it's still running is never a candidate. A whole twin group (`rg-forge-vtwin-*` or `rg-forge-dt-*`) goes to `Invoke-TtlCleanup.ps1` after a guard has listed everything in it and found nothing that another run owns or that must never be swept: a Key Vault, a managed HSM, a confidential ledger, a managed CCF, a Log Analytics workspace that isn't this run's, or a Recovery Services or Backup vault that holds protected items or whose items can't be read. A group with such a child is reported as a leftover and is never deleted. Every other candidate goes through the restore cleanup executor, and a resource type that has no handler is a leftover too. A sweep that would delete more than `-MaxDeletions` resources, 25 by default, is refused. The job writes `sweep.completed`, `sweep.leftover` and `sweep.refused` events and a JSON report. It exits with code 0 when clean (a report-mode run too), 1 when something is left over or the run fails, and 2 when the sweep is refused or its input isn't valid.

The cost line of a drill (`drill-cost-line.schema.json`) is `pending` until the end of the drill plus a lag, 72 hours by default. After that it's `measured`, from one Cost Management query at subscription scope that is filtered by the twin resource group and grouped by meter category, or `unavailable` with a reason (`no-usage-found`, `cost-throttled`, `role` or `engine-error`). A measured line is final. Its currency is the one that the service returned: USD is never assumed and an amount is never converted. The meter category of the bandwidth charges has no default, so without it a line has no bandwidth subtotal and no variance against the estimate. The estimate is what an egress cost model leaves in the result of the protect stage. That module's script isn't in the public tree, and this group has no estimator of its own.

Two more checks concern alerts. The regression check compares a drill with the median of the last five completed drills of the same schedule. It answers `regressed` when the score falls by at least 10 points (`FORGE_REGRESSION_POINTS` sets the bound, 1 to 100) or the verdict falls from a baseline of `pass`, and with fewer than three earlier drills it answers `insufficient-history` and never raises an alert. The notification check reads the action groups and the scheduled query rules of the subscription and tests that five alert rules (`forge-drill-failed`, `forge-drill-regressed`, `forge-sweep-leftover`, `forge-schedule-skipped` and `forge-scheduler-silent`) are deployed, enabled and list an action group. It fails an action group that uses a legacy ITSM connector or a webhook without Microsoft Entra authentication, it warns about one that has no receiver, and it never writes the name of a receiver, an address or a URI.

The continuous-validation lane has a contract and no monitor. A signal (`continuous-signal.schema.json`) is ids, counts and times, of one of four kinds: freshness, drift, compliance or risk. A drill request (`drill-request.schema.json`) asks for one drill of one customer and cell. A signal can't start a drill by itself: its request needs the approval of a person, and a request that is awaiting approval or was rejected never becomes a window. `ContinuousSignals.psm1` validates and converts the two documents and reads the latest valid signal of each customer, cell and kind from a file or a folder. The dispatcher reads requests from a file or from `FORGE_REQUESTS`, and nothing writes them yet. The monitor that would write the signals isn't in this repository.

Every job writes its events to standard output, one line of JSON each, which the console log of the job keeps. The schema, `lifecycle-event.schema.json`, has eleven types: `schedule.tick`, `drill.started`, `drill.heartbeat`, `drill.skipped`, `drill.completed`, `drill.regressed`, `drill.cost`, `admission.held`, `sweep.completed`, `sweep.leftover` and `sweep.refused`. An event holds ids, counts, times and short words, and a line of 2,048 bytes or more is refused rather than cut. `schedule.tick` is the heartbeat of the dispatcher: a run that fails writes none, so that the alert on a silent scheduler fires.

Six stage modules of the group can run inside a drill. All six are off in every Forge Cell type, advisory and not required, and none of them moves a score, so a stage plan lists them as `disabled` until a stage profile switches one on. The descriptors list the roles that they need: the built-in Reader role at subscription scope for all six, Log Analytics Reader at the workspace for the queue, the signals, the sweeper and the cost module, Cost Management Reader for the cost module, and a custom role, Forge Drill Group Writer, for the scheduler.

| Module | Stage | What it reports |
| --- | --- | --- |
| `drill-scheduler` | `protect` | The schedule, the run and the window that triggered the drill, when the runner job started it. It reads the identity of the window from `FORGE_RUN_ID`, `FORGE_SCHEDULE_ID` and `FORGE_WINDOW_START_UTC`. A drill whose identity is missing or inconsistent counts as a manual one and is `not-applicable(manual-trigger)`. It calls no Azure API and writes nothing. |
| `drill-queue` | `protect` | How long the window waited before the drill started, in whole minutes, from the same identity. A manual drill is `not-applicable(manual-trigger)`. It calls no Azure API and writes nothing. |
| `continuous-signals` | `protect` | How many of the latest signals there are of each kind, from the file or folder that its option `signalsPath` names. It never names a signal, a customer or a cell, calls no Azure API, and is `unavailable(customer-config)` without the option. |
| `ttl-sweeper` | `score` | A read-only check of how many resources of the twin group carry the run tags. A gap is a medium finding with counts (`partial(tag-missing)`), because a resource without the run tags can never be swept. It deletes nothing: the job `Invoke-TtlSweep.ps1` does the removing. |
| `drill-cost` | `score` | The cost line of the drill, written as one `drill.cost` event, and a finding when a resource of the twin group has no run-id tag. Its options are `lagHours` (1 to 720; 72 when it isn't given), `bandwidthMeterCategory` (no default) and `writeEvent` (`true` when it isn't given). |
| `drill-notify` | `score` | Whether the notification path of the five alert rules is wired, from the action groups and the scheduled query rules that it lists. It's read-only. Its option `timeoutMinutes` (15 by default, 1 to 1,440) is the deadline that the orchestrator gives it. |

:::caution[What has run]
The jobs, the libraries and the six modules are built and tested offline, against fakes of Azure Resource Manager, Azure Resource Graph, the log query and the Azure CLI and against stand-ins for the drill driver and the cleanup scripts, with made-up values. None of the jobs has run in an Azure Container Apps environment, no schedule has started a drill, no queue has held a window, no sweep has deleted a resource and no cost reconcile has read Cost Management in a live subscription. Where the code needs a service to accept something that no live read has shown, the code marks it `unverified`: the resource-group filter of the Cost Management query, the regional vCPU limit that binds a drill, and the shape of the answers that list action groups and alert rules. The Bicep templates that deploy the jobs, their roles, the budget and the notification rules, the drill driver `Invoke-DrDrill.ps1` that the runner starts, the cleanup scripts `Invoke-TtlCleanup.ps1` and `Assert-NoOrphans.ps1` that the sweeper calls, and the monitor that writes the continuous signals aren't in the public tree. Scheduled drills stay planned.
:::

## Protection posture modules

Eight stage modules form the protection-posture group of the `protect` stage. They judge how well the Recovery Services and Backup vaults in scope, and the items that those vaults protect, are protected. They are built and tested offline and not yet validated live. They make read-only calls to Azure and change no setting, and they are advisory and not required by default, so a finding reports and doesn't block.

A reader of the vaults, `lib/VaultFacts.psm1`, reports each fact as one of its documented values. A fact that can't be read is `Unknown`, never absent and never a guess. The baseline `forge-protection-baseline`, in `src/manifests/catalog/posture-baselines`, gives each check its severity and its remediation text.

| Module | What it checks |
| --- | --- |
| `vault-immutability` | Whether the immutability of a vault is off, unlocked or locked. |
| `vault-soft-delete` | Whether soft delete is off, on or always on, and whether its retention meets the minimum of the baseline. |
| `vault-resource-guard` | Whether a Resource Guard protects the vault with multi-user authorization, and whether that guard is in a different subscription from the vault. |
| `vault-cmk` | Whether a vault uses a customer-managed key where the baseline asks for one, and whether the key vault that holds a customer-managed key has soft delete and purge protection on. |
| `vault-network` | Whether a Recovery Services vault allows public network access and, when it doesn't and no private endpoint is approved, whether the restores of the items that it protects would fail. |
| `restore-readiness` | Whether the protected Azure virtual machines of a vault can be restored across regions, across subscriptions and across zones, when the twin or an option asks for that restore, and whether each of them has the vault-tier recovery point that those restores need. |
| `air-gap-pattern` | Whether a vault is in a different subscription from the workload that it protects, from its Resource Guard and from the twin that drills restore into, and, when you name an evidence storage account, whether that account has a container with an immutability policy, version-level immutability or a legal hold. |
| `recoverability-inventory` | Which protected items exist and when each of them was last drilled. It reports an item that is unprotected, has a failing backup job, was never drilled, is overdue for a drill or failed its last drill. |

Each module writes a posture file and returns findings, each with a severity and a remediation. A module never changes a setting: a remediation is text that tells you what to change. An override that names a reason and an approver lowers a finding to informational for up to 90 days. The library that builds the protection posture report, `lib/ProtectionPosture.psm1`, also works out a pass, warn or block decision for the `protect` stage, and a module in advisory mode can warn but can't block. Seven modules are on in every Forge Cell type by default. `air-gap-pattern` is on for Recovery Twins and Forensic Twins and off for Validation Twins and Analytics Twins.

:::caution[What has run]
The tests of the modules run them against a fake `az` and against fixtures that are written by hand with invented values, so no posture report that this code has produced describes a real vault. The Bicep module of the protection baseline, its what-if wrapper and the drill driver that runs these modules in a drill aren't in the public tree.
:::

## Integrity checks inside the recovered environment

Stage 3 is meant to prove that the restored environment works from the inside. The twin is sealed and has no internet access, so the integrity checks are designed to run inside it. Integrity checks are in development: the design and a live lab exist in project source, and the runner and the modules that send checks aren't built yet.

:::caution[What has run]
Live lab runs, in a disposable environment, measured how [Run Command](https://learn.microsoft.com/azure/virtual-machines/run-command-overview) behaves on Windows and Linux virtual machines in a sealed network, and the lab resources were removed afterwards. No integrity check has run against a real restored workload. Stage 3 in project source still calls the plug-in, which is a mock plug-in in the drill, so its result is graded Simulated.
:::

| Part | What it's designed to do | Where it stands |
| --- | --- | --- |
| Guest checks through Run Command | Run a bounded script inside a restored Windows or Linux virtual machine and return a bounded, redacted tail of its output. The lab showed that Run Command works in a sealed network on both operating systems. | In development. The lab measurements are recorded. The runner isn't built. |
| Integrity modules | Check boot and agent health, recovery consistency, whether the twin can still report to monitoring, database consistency on a virtual machine, object hashes, and file system and configuration state. A check that can't run reports `unavailable` with a reason and never counts as a pass, and nothing is repaired on a restored resource. | Planned |
| In-guest application probe | Run an HTTP or TCP probe inside the restored virtual machine against its own address, so that the application recovery time doesn't wait for a sealed result channel. The report says that the clock was read from inside the VM. | Planned |
| Checks from a job inside the twin network | Run network probes and checks against a platform database from a job in the twin network. A job in the twin network reached a private endpoint in the lab, but there is no sealed way to return its result, so these checks are designed to report `unavailable(no-vnet-job)`. A sealed result channel isn't designed yet. | Future |

### What isn't covered

- Network probes and checks against a platform database, such as Azure SQL Database, are designed to report `unavailable(no-vnet-job)`. They never count as a pass.
- The twin has no internet access, so a check that needs to download something can't run.
- A check that can't run, because the guest agent isn't ready or a needed shell is missing, is designed to report why. It lowers coverage and never counts as a pass.
- Output is bounded and redacted, and a check that needs a larger script or output than Run Command allows is designed to report `unavailable`.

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

The scoring module (`lib/ConfidenceScore.psm1` in `src/scripts/dr-pipeline`) is deterministic and uses four dimensions:

![Six drill stages from deployment through scoring, the four score weights, and an evidence gate that keeps simulated, unverified, or partial results from being called a pass](../../../../assets/diagrams/drill-stage-score-1.svg)

_Figure: The project-source stage flow produces a number, while live evidence and complete coverage determine whether that number can be used as a pass. The public preview does not run this pipeline._

| Dimension | Weight in the scoring module | What it represents |
| --- | --- | --- |
| `dataHealth` | 30% | Restore success, data integrity, and clean backup signals. |
| `infraHealth` | 20% | Recovery environment readiness and infrastructure checks. |
| `recoveryHealth` | 30% | Recovery and functional outcomes that the stages report. Measured RTO and RPO aren't an input to this formula; the opt-in engine below takes them. |
| `securityHealth` | 20% | Identity, network, and security scan posture. |

Scores are returned on a 0-100 scale with grades:

| Score | Grade |
| --- | --- |
| 85-100 | Excellent |
| 70-84.9 | Good |
| 50-69.9 | Fair |
| 0-49.9 | Poor |

The pass threshold is 70. A missing dimension fails closed instead of returning a misleading success. A score of 70 or more on live evidence is a pass, but a pass doesn't by itself mean that every recovery target was met, because the score blends several dimensions. The pending public source path does not measure recovery time or recovery point, so a pass says nothing about them.

A score is quotable only when every stage that feeds it used live evidence. When the mock plug-in supplied the evidence, the score is graded **Simulated**. When a plug-in didn't mark its evidence as live, it's graded **Unverified**. Neither is a pass or a recovery result, whatever the number says. The last line of a project-source drill's output says which case applies: see [Interpret the result](/azure-resilience-forge/manual/recovery/first-validation-drill/#interpret-the-result).

When stage 4 runs scan modules, `securityHealth` comes from the scan result and is coverage-aware: a module that is off, skipped, or only partly covered can lower it and never raises it. The stage 6 result file also records an overall result of `pass`, `partial`, `fail`, or `error`. `partial` means that nothing failed but a scored scan module wasn't complete, and it's never a pass.

### The opt-in score engine

The public tree also has the engine of the evidence-derived score, built and tested offline and not yet validated live. `lib/MeasuredRecovery.psm1` turns the clock readings in the results of a drill into the recovery clocks (the start, the time until the restored data is ready, the time until the application is ready, and the age of the recovery point), each with its source, confidence and bound, and compares them with the recovery targets in the manifest. A value that isn't known is `null`, never 0, and an estimate never counts as met. `lib/ScoreInput.psm1` turns the records of a run into the inputs of the engine, and `lib/ScoreV2.psm1` computes the same four dimensions from the findings, the coverage and the measured verdicts of every stage. No stage supplies its own dimension score. A recommended module that didn't run, a module that ran without full coverage, and a target whose verdict is unknown never raise the score, and a missed target caps `recoveryHealth` at 0.5 and fails the drill.

Two stage modules belong to the engine. `target-comparison` turns each missed or unknown recovery target into a finding, and it's on and advisory in every Forge Cell type by default. `score-v2` calls the engine and writes its result to a file, and it's off in every Forge Cell type.

Six more stage modules around the engine are in the public tree, built and tested offline against fakes and not yet validated live. `rto-collector` and `rpo-collector` are platform collectors. When the result of a restore provider lacks the start or the end of the restore job, or the time that the recovery point was created, a collector reads the job or the recovery point from Azure Backup or Azure Site Recovery with read-only calls and writes what it finds (the start, the end and the duration of the job, or the creation time of the recovery point) as measurements that `MeasuredRecovery` reads. `rpo-collector` also works out the age of the recovery point at the start of the restore and, for a recovery point in Site Recovery, reads the replication RPO. A collector reads the platform only for what the result of the provider lacks: when the result already carries the start and the end of the restore job, `rto-collector` makes no call, and neither does `rpo-collector` when the result already carries the creation time of a recovery point that isn't in Site Recovery. For a recovery point in Site Recovery, `rpo-collector` reads the replication RPO anyway, because it can't see whether the result of the provider holds one. A time that a collector can't read is left out, never replaced by the current time or by a guess, and no result names a vault, a job, a backup instance or a protected item. Both collectors are on and advisory in every Forge Cell type by default.

`wara-benchmark`, `advisor-signal` and `secure-score-signal` are optional signal readers that corroborate a score and never change it. `wara-benchmark` reads a Well-Architected review that a customer exported to a file, in the summary format that the module defines. `advisor-signal` reads the Azure Advisor reliability recommendations of a subscription, and `secure-score-signal` reads its Microsoft Defender for Cloud secure score. `score-trend` reads the telemetry rows of the last measured drills of a Forge Cell with one Log Analytics query, and says for each workload whether the measured recovery time, the measured recovery point and the confidence score are improving, worsening or stable. With too few drills it says that the history is too short. All four are off in every Forge Cell type by default. The telemetry sender that writes the rows that `score-trend` reads isn't in the public tree, so until a drill has sent them the module reports that no telemetry row exists.

The engine, the collectors, the signal readers and the trend run on the inputs and the fakes that a test gives them. The Stage 6 script that hands the engine its inputs, and the publisher and the telemetry sender that write a drill result to Azure Monitor, aren't in the public tree. No collector, signal reader or trend has run against a live subscription, and no live drill has produced clock readings, so no score that this code has computed describes a real recovery.

:::note[Portal scores]
The confidence values in the current public preview still come from the control plane's interim formula (RTO 30%, RPO 30%, and application test pass rate 40%) with simulated inputs. The control plane also has an evidence-based score behind an opt-in `Forge:Scoring:Engine` setting, and that path is off by default. It derives recovery health from measured times, findings, and coverage, and an unknown recovery measurement is never counted as met. It follows the PowerShell engine described above rule by rule.
:::

## Evidence after the score

After stage 6, an operator can run the evidence pack. It's designed to seal the drill's results in a bundle, keep them in storage with a time-based retention policy, sign the bundle's hash with an Azure Key Vault key, and anchor it in Azure Confidential Ledger. It's in development, it doesn't run automatically after a drill, and its live validation hasn't run. The evidence libraries and the ten `score` stage modules that write, seal and check the evidence of a drill are in the public tree, in `src/scripts/dr-pipeline`, built and tested offline and not yet validated live. The evidence pack script (`Invoke-EvidencePack.ps1`) and the stand-alone verifier (`Test-EvidenceBundleStandalone.ps1`) are in the public tree too, built and tested offline and not yet validated live; the Bicep template for the evidence export isn't. [Evidence and verification](/azure-resilience-forge/architecture/platform/evidence-and-verification/) has the detail.

## Project-source drift detection

Configuration drift detection is implemented in project source and has offline result-contract coverage. The engine compares production and recovery configuration, normalizes resource fields, and reports material drift. It still needs complete live acceptance and public import. The public control plane's `workflow_drift_remediation` is a simulated workflow surface, not the project-source drift detector.

## Related

- [First validation drill](/azure-resilience-forge/manual/recovery/first-validation-drill/)
- [Validation drill architecture](/azure-resilience-forge/architecture/patterns/validation-drill/)
- [Plug-in pipeline](/azure-resilience-forge/architecture/platform/plugin-pipeline/)
