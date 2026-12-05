---
title: Workload coverage
description: Intended workload coverage for Forge recovery drills, with current status and recovery runtime choices.
sidebar:
  order: 5
  badge:
    text: Planned
    variant: note
---

:::caution[Preview]
Restore providers for several workload paths are built and tested offline, and none has been validated live. The validation drill pipeline has been exercised with a mock backup plug-in only.
:::

Forge is designed around a stable abstraction: restore a workload into an isolated Forge Cell, scan it, validate it, score it, and keep evidence. The cell boundary stays the same across workload types. What changes is the restore adapter and the runtime used inside the cell.

This page describes intended coverage, not released support. Today, the reusable cell infrastructure, plug-in contract, Sentinel content, and mock validation pipeline are in development. Real backup platform adapters are prototypes or stubs, apart from the Azure Backup restore providers, the restore providers for Azure data services and the replication restore providers for Azure Site Recovery and Azure Migrate, which are built and tested offline and not yet validated live.

![Intended workload source categories mapped to Forge Cell recovery runtime options](../../../../assets/diagrams/workload-coverage-1.svg)

_Figure: Intended workload coverage. Coverage varies by backup platform and adapter maturity._

## When to use it

Use this page to plan which workloads should be candidates for future Forge drills. Use the status table below to decide whether a workload belongs in a near-term drill, a prototype, or the roadmap.

## Coverage status

| Workload category | Intended recovery runtime | Current Forge status |
| --- | --- | --- |
| Azure virtual machines and managed disks | Azure VMs in an isolated Forge Cell. | In development for infrastructure, and the Azure Backup restore providers for virtual machines and managed disks are built and tested offline; real backup restore is not validated. A test failover of replicated virtual machines through Azure Site Recovery is built and tested offline too, and it has not run against Azure. |
| File shares and NAS data | Windows or Linux file server in the cell, or Azure Files where appropriate. | In development for Azure Files, where an Azure Backup restore provider is built and tested offline and real backup restore is not validated. Planned for other file shares and NAS data. |
| SQL Server and other databases on VMs | Database engine restored on recovery VMs, then queried by smoke tests. | In development for SQL Server databases that Azure Backup protects in Windows VMs, where a restore provider is built and tested offline and real backup restore is not validated. Planned for other databases on VMs. |
| Kubernetes workloads | AKS, lightweight Kubernetes, or container runtime in the cell. | In development for AKS, where an Azure Backup for AKS restore provider is built and tested offline and real backup restore is not validated. Planned for other Kubernetes workloads. |
| Microsoft 365 and SaaS data | Export or restore through the backup platform into an isolated validation target. | Future. |
| Physical servers | Physical-to-virtual restore into Azure VM where the backup platform supports it. | Future. |
| Azure PaaS services | Service-specific restore APIs and validation probes. | In development for Blob data, and for Azure SQL Database and SQL Managed Instance, Azure Cosmos DB, and PostgreSQL and MySQL flexible servers, where a restore provider is built and tested offline and real restore is not validated. Future for other services, such as App Service. |

## How it works

All workload types follow the same high-level flow:

1. **Select a recovery point.** The plug-in identifies the backup, snapshot, replica, or export to test.
2. **Provision the cell.** Forge creates the isolated runtime, network controls, identities, storage, and monitoring.
3. **Restore into the runtime.** The adapter chooses the right restore path: disk attach, file copy, database restore, container volume restore, or service API restore.
4. **Scan and validate.** Defender, plug-in checks, and workload probes verify that the restore is clean and usable.
5. **Score and report.** Forge records RTO, RPO, test results, and confidence score inputs.
6. **Clean up.** Temporary resources are destroyed and evidence is retained.

## Runtime choices

| Runtime | Best fit | Notes |
| --- | --- | --- |
| Azure VMs | VM restore, databases, file servers, and physical-to-virtual conversions. | The most direct runtime for early validation because the cell infrastructure is VM-ready. |
| Containers | Containerized apps, validation tools, scanners, and plug-in sandboxes. | The plug-in sandbox uses Azure Container Apps in the in-development design. |
| Azure PaaS | App Service, Azure SQL Database, Azure Cosmos DB, PostgreSQL and MySQL flexible servers, storage, and other service-specific recovery targets. | Restore providers for Blob data, Azure SQL Database, Azure Cosmos DB and the two flexible servers are built and tested offline and not yet validated live. Other services, such as App Service, are future work. Each service needs a validation contract and restore semantics. |

## Design decisions

- **The cell is the common boundary.** Network, identity, storage, monitoring, and evidence remain consistent across workload types.
- **Adapters own workload specifics.** The backup platform or adapter translates a recovery point into files, disks, databases, or service-specific restores.
- **Tests are explicit.** Forge should not infer success from restore completion alone. Each workload needs health checks and data-integrity probes.
- **Status is visible.** Pages and reports should distinguish infrastructure readiness from real restore validation.
- **Vendor-neutral contract.** Third-party backup platforms can integrate through plug-ins, but no partnership or support claim is implied.

## Components

| Component | Role |
| --- | --- |
| Plug-in contract | Defines how adapters ingest, scan, validate, and recover workload data. |
| Azure Container Apps sandbox | Runs plug-in code with network and identity boundaries. |
| Forge Cell infrastructure | Supplies the common isolated runtime. |
| Microsoft Sentinel | Stores telemetry, test results, and score records. |
| Microsoft Defender for Cloud | Contributes malware and posture signals where configured. |
| Manifest schema | Describes workload targets, tests, RTO/RPO targets, and restore parameters. |

## Status

| Area | Status | Notes |
| --- | --- | --- |
| VM-ready cell runtime | In development | Infrastructure exists; real backup restore is not validated. |
| Plug-in contract and sandbox | In development | Contract and Azure Container Apps sandbox exist; adapters are prototypes or stubs. |
| Workload-specific validation libraries | Planned | Database, Kubernetes, SaaS, and file validation probes need implementation. The restore providers for data services restore a resource and, where they create a server, an account or a cluster, check that it's private. None of them reads the restored data. |
| Broad workload coverage | Future | Coverage depends on backup platform APIs and community plug-ins. |

## Related pages

- [Manifest schema](/azure-resilience-forge/manual/reference/manifest-schema/)
- [Plug-ins](/azure-resilience-forge/manual/extend/plug-ins/)
- [Plug-in pipeline](/azure-resilience-forge/architecture/platform/plugin-pipeline/)
