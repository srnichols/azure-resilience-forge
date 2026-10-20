---
title: Forge Cells and twins
description: Learn how Forge Cells, Recovery Twins, Validation Twins, sizes, tenancy, and pairing modes fit together.
sidebar:
  order: 5
  badge:
    text: In development
    variant: caution
---

A **Forge Cell** is a sealed, temporary environment in Azure where a restore is tested or a recovery is run. It combines governance, networking, identity, storage, monitoring, and compute modules into one unit that can host a recovery workload, validation drill, forensic investigation, or analysis workflow.

A **twin** is a Forge Cell doing one job. The cell is the environment, and the twin name says what it's for: validating, recovering, investigating, or analyzing.

![A Forge Cell built from six modules (governance, networking, identity, storage, monitoring, and compute), and the four jobs it can do: Validation Twin, Recovery Twin, Forensic Twin, and Analytics Twin](../../../../assets/diagrams/cell-and-twins-1.svg)

_Figure: One Forge Cell, four jobs._

## Cell building blocks

Forge Cell infrastructure is in development. The current Bicep contract organizes a cell into six modules deployed in order:

| Module | Purpose |
| --- | --- |
| `cell-governance` | Azure Policy assignments, required tags, time-to-live settings, and budgets. |
| `cell-networking` | Isolated virtual network, subnets, network security groups, private endpoints, and optional Azure Bastion. |
| `cell-identity` | User-assigned managed identity, scoped role assignments, and recovery identity configuration. |
| `cell-storage` | Immutable storage containers, Azure Key Vault, soft delete, versioning, and recovery disks. |
| `cell-monitoring` | Log Analytics, Microsoft Sentinel integration, Defender settings, and diagnostics. |
| `cell-compute` | Virtual machines or workload hosts for restored systems and validation checks. |

## Twin types

| Twin | Typical lifetime | Primary use |
| --- | --- | --- |
| Recovery Twin | Persistent, ephemeral, or hybrid | Restore workloads for recovery or recovery rehearsal. |
| Validation Twin | Ephemeral | Run an on-demand drill, then clean up. Scheduled drills are planned. |
| Forensic Twin | Incident-scoped | Inspect suspected backups or restored systems without touching production. |
| Analytics Twin | Task-scoped or persistent | Analyze recovered or archival data away from production. |
| Breach Twin | Pattern, not a separate module | Combine forensic and analytics workflows during an incident. |

Use the Recovery Twin when you need a place to recover. Use the Validation Twin when you need proof that recovery works.

## Cell sizes

The manifest model defines three size profiles:

| Size | Typical shape | Use when |
| --- | --- | --- |
| `standard` | Smaller VM fleet and about 1 TB of data disk capacity. | You are testing a small workload or first drill. |
| `large` | More compute and about 4 TB of data disk capacity. | You need room for multiple applications or deeper validation. |
| `xlarge` | Highest profile with about 16 TB of data disk capacity. | You need larger-scale recovery tests or analysis. |

Treat these as starting points. Validate quota, cost, and workload requirements before using them in production-like environments.

## Tenancy

| Tenancy | Isolation level | When to use |
| --- | --- | --- |
| `dedicated` | One customer or workload group per cell. | Regulated workloads, incident response, or high isolation needs. |
| `shared` | Namespace and access isolation within a shared cell. | Development, lower-risk validation, or cost-sensitive testing. |

The public deployment guidance emphasizes customer-managed standalone deployments. In that model, you choose the subscription, resource group, policies, and workspace boundaries.

## Pairing modes

Persistent cells can be paired with a secondary cell in an Azure paired region:

| Pairing mode | Secondary posture | Use when |
| --- | --- | --- |
| `none` | No secondary cell. | Ephemeral validation or low-cost development. |
| `warm-standby` | Secondary exists but compute can be stopped or deallocated. | You need faster regional recovery without running everything twice. |
| `active-passive` | Secondary is running but idle. | You need lower recovery time with manual promotion. |
| `active-sync` | Secondary participates continuously. | Future high-end patterns that need near-real-time synchronization. |

Configuration drift detection is planned. Until it is implemented, treat pairing configuration as infrastructure that must be reviewed and validated through `what-if`, tests, and operational checks.

## Related

- [The drill pipeline](/azure-resilience-forge/manual/foundations/drill-pipeline/)
- [Forge Cell lifecycle](/azure-resilience-forge/architecture/foundation/forge-cell-lifecycle/)
- [Persistent Recovery Twin](/azure-resilience-forge/architecture/patterns/recovery-twin-persistent/)
- [Ephemeral Recovery Twin](/azure-resilience-forge/architecture/patterns/recovery-twin-ephemeral/)
