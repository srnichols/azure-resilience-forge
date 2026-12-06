---
title: Forge Cells and twins
description: Learn how Forge Cells, Recovery Twins, Validation Twins, sizes, tenancy, and pairing modes fit together.
sidebar:
  order: 5
  badge:
    text: In development
    variant: caution
---

A **Forge Cell** is the target sealed, temporary environment in Azure where a restore is tested or a recovery is run. It combines governance, networking, identity, storage, monitoring, and compute modules into one unit that can host a recovery workload, validation drill, forensic investigation, or analysis workflow.

A **twin** is a Forge Cell doing one job. The cell is the environment, and the twin name says what it's for: validating, recovering, investigating, or analyzing.

:::caution[Public release boundary]
The six-module Forge Cell foundation and mock-backed Validation Twin path are implemented in project source and pending public import. The public preview release tree does not contain the full Bicep/drill pipeline, so it cannot deploy or run these cells. The portal's sample workflows are not live recovery evidence.
:::

![PROJECT SOURCE: six Forge Cell Bicep modules and a mock-backed Validation Twin path, implemented upstream and pending public import. PUBLIC PREVIEW: simulated portal workflows only. TARGET: four twin workflows with complete live proof and validated cleanup.](../../../../assets/diagrams/cell-and-twins-1.svg)

_Figure: The foundation is source-implemented but not present as a runnable public-preview path. The twin roles are targets, and operator-run cleanup is not automatic._

## Cell building blocks

Forge Cell infrastructure is in development. The project-source Bicep contract organizes a cell into the six modules below, but those modules are pending public import and cannot be deployed from this release tree:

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

In the target design, job-based twin selection follows complete live validation. The Validation Twin is the proof path; after live evidence exists, use a Recovery, Forensic, or Analytics Twin for the next job.

![Target-state selection after live validation from a Forge Cell's job to a Validation Twin, Recovery Twin, Forensic Twin, or Analytics Twin, with the Breach Twin shown as a combined pattern](../../../../assets/diagrams/twin-selection-flow-1.svg)

_Figure: Target twin selection follows live validation. The twin name describes the job, and a Breach Twin combines forensic and analytics work as a pattern, not a separate module._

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

The drift engine, which compares the resource group of a Validation Twin with its source resource group, is in the public tree, built and tested offline and not yet validated live, and it doesn't compare the two cells of a pair. Until a drift check covers pairing, treat pairing configuration as infrastructure that must be reviewed and validated through `what-if`, tests, and operational checks.

## Related

- [The drill pipeline](/azure-resilience-forge/manual/foundations/drill-pipeline/)
- [Forge Cell lifecycle](/azure-resilience-forge/architecture/foundation/forge-cell-lifecycle/)
- [Persistent Recovery Twin](/azure-resilience-forge/architecture/patterns/recovery-twin-persistent/)
- [Ephemeral Recovery Twin](/azure-resilience-forge/architecture/patterns/recovery-twin-ephemeral/)
