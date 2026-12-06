---
title: Deployment Stamps foundation
description: How Forge applies the Deployment Stamps pattern from geography down to individual Forge Cells.
sidebar:
  order: 1
  badge:
    text: In development
    variant: caution
---

Azure Resilience Forge uses the [Deployment Stamps pattern](https://learn.microsoft.com/azure/architecture/patterns/deployment-stamp) to create repeatable, isolated recovery environments. A stamp gives you a bounded unit of infrastructure that can be deployed, monitored, scaled, and removed consistently. In Forge, the unit at the bottom of the hierarchy is a **Forge Cell**.

:::caution[Preview]
The Forge Cell infrastructure is in development. The Bicep modules deploy and redeploy idempotently in a test subscription, but the project hasn't shipped its first release.
:::

![TARGET ARCHITECTURE / NOT LIVE PROOF: planned shared Deployment Stamps foundation for recovery and validation workflows](../../../../assets/diagrams/shared-foundation-1.svg)

_Figure: Target shared foundation. Scheduled triggers, Sentinel publication, recovery stages, and automatic cleanup remain unvalidated._

## Components

| Level | Purpose | Forge use |
| --- | --- | --- |
| Geography | Data residency and routing boundary | Groups the regions where a workload is allowed to run. |
| Region | Azure location for shared services and cells | Hosts hub networking, monitoring, Key Vault, and one or more stamps. |
| Availability zone | In-region fault domain | Places critical resources across zones when the selected Azure region supports them. |
| Forge Cell | Isolated execution unit | Hosts a validation drill, Recovery Twin, Forensic Twin, or Analytics Twin. |

The foundation includes shared Azure services that every cell needs: virtual networks, deny-by-default network security groups, private endpoints, Azure Firewall egress control for plug-ins, Azure Key Vault, immutable storage, managed identities, and monitoring.

## How it works

Forge treats infrastructure as a repeatable hierarchy instead of a single large environment. Shared services live at the region or stamp level. Recovery workloads run in cells. A cell has its own network boundary, identity boundary, storage, monitoring scope, and lifetime.

The same foundation supports both dedicated and shared tenancy:

- **Dedicated cells** place one workload or tenant in one isolated cell. Use this when isolation, blast-radius control, or custom sizing matters more than cost.
- **Shared cells** can host multiple routine validation jobs when the implementation can isolate data and execution safely. Shared cells are cost-efficient, but they need stronger policy, tagging, and lifecycle controls.

Forge prefers horizontal scale. If you need more capacity, add cells or stamps instead of turning a single cell into a large, long-lived environment. This keeps recovery tests repeatable and limits the effect of a failed deployment or compromised workload.

## Design decisions

| Decision | Why it matters |
| --- | --- |
| Use Deployment Stamps | Each recovery environment is created from the same modules and policies. This reduces drift and makes cleanup predictable. |
| Isolate at the cell boundary | A failed drill, malicious restore point, or misconfigured workload should not reach production or another cell. |
| Keep shared services outside cells | Firewall, monitoring, DNS, and Key Vault can be operated consistently while cells remain ephemeral. |
| Parameterize location and size | The same modules can deploy in different Azure regions and support different workload profiles. |
| Use managed identities | Cells don't need stored service principal secrets. Identities can be scoped and destroyed with the cell. |

## Current implementation status

| Part | Status | Notes |
| --- | --- | --- |
| Core Forge Cell Bicep modules | In development | Network isolation, private endpoints, Key Vault, immutable storage, managed identities, and monitoring exist. |
| Validation drill use of cells | In development | The PowerShell pipeline has been exercised with a mock backup plug-in. |
| Dedicated tenancy | In development | The cell model naturally supports one workload per cell. |
| Shared tenancy | Planned | The architecture supports it, but shared execution needs more validation before release. |
| Configuration drift detection | In development | A drift engine and its result contract, which compare the resource group of a twin with its source resource group, are in the public tree with offline tests against fakes. The engine is off in every Forge Cell type, and complete live acceptance remains open. |

For lifecycle details, see [Forge Cell lifecycle](/azure-resilience-forge/architecture/foundation/forge-cell-lifecycle/). For cell network boundaries, see [Network isolation](/azure-resilience-forge/architecture/patterns/network-isolation/).
