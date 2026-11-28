---
title: Multi-region infrastructure
description: How Forge can spread across regions so the recovery platform can survive a regional outage.
sidebar:
  order: 4
  badge:
    text: In development
    variant: caution
---

Multi-region infrastructure is in development. Bicep templates for a secondary hub and global routing with Azure Traffic Manager exist, along with regional failover and failback scripts, but none of it has been validated end to end. Standby cell activation is still planned.

:::caution[Preview]
This page describes a multi-region architecture that is in development. Don't treat the failover timings, routing behavior, or standby patterns as validated release commitments.
:::

![TARGET ARCHITECTURE / NOT LIVE PROOF: planned primary and standby regional stamps, routing, replication, and approved failover](../../../../assets/diagrams/multi-region-infrastructure-1.svg)

_Figure: Target multi-region infrastructure. Standby activation, failover timing, and live RTO/RPO remain unvalidated._

## Components

| Component | Purpose |
| --- | --- |
| Global routing | Azure Front Door or Azure Traffic Manager can route users to a healthy region. |
| Regional hub | Shared Azure Firewall, Azure Bastion, DNS, logging, and private connectivity services. |
| Regional stamp | Spoke virtual network that hosts one or more Forge Cells. |
| Primary cells | Active validation or recovery cells in the selected region. |
| Standby cells | Planned cells in another region that can be deployed or activated if the primary region fails. |
| Replicated storage | Azure Storage redundancy can keep backup copies available across regions, depending on the chosen storage account configuration. |
| Monitoring | Log Analytics and Microsoft Sentinel correlate events across regions. |

## How it works

A multi-region deployment starts with the same [Deployment Stamps foundation](/azure-resilience-forge/architecture/foundation/stamps-foundation/) used for a single region. Each region has a hub for shared services and one or more stamps for cells. Cells remain isolated even when regions are paired.

Global routing decides which region receives portal, API, or automation traffic. For HTTP workloads, Azure Front Door can provide edge routing and web application firewall policies. For DNS-based failover, Azure Traffic Manager can direct clients to the healthiest regional endpoint.

Within each region, hub-spoke networking keeps shared controls separate from recovery workloads. Forced tunneling and private endpoints keep cell traffic on controlled paths. Azure Bastion can provide administrative access without public SSH or RDP exposure.

For backup data, the architecture depends on the selected backup and storage model. Azure Storage redundancy options can replicate immutable backup copies. Backup platform plug-ins can also move or expose recovery points through private endpoints. Forge shouldn't claim a universal recovery point objective (RPO), because RPO depends on the source platform, replication lag, and workload design.

## Design decisions

| Decision | Why |
| --- | --- |
| Keep region stamps symmetrical | Similar modules and tags make failover testing and cost reporting easier. |
| Use standby capacity intentionally | Some workloads need pre-created standby cells; others can deploy cells on demand. |
| Avoid cross-region trust shortcuts | A standby region must not become a backdoor into production or another cell. |
| Measure failover during drills | Regional resilience is only useful when the team has practiced the route, restore, validate, and cleanup steps. |
| Keep claims workload-specific | RTO and RPO must be measured for each workload instead of promised by the platform architecture. |

## Current implementation status

| Part | Status | Notes |
| --- | --- | --- |
| Single-region Forge Cell infrastructure | In development | Core Bicep modules exist and have been redeployed in a test subscription. |
| Regional hub-spoke pattern | In development | Network isolation, private endpoints, optional Azure Bastion, and firewall-controlled egress are in the infrastructure work. |
| Cross-region cell pairing | In development | Pairing modes are modeled in manifests and the control plane, but not validated end to end. |
| Global routing failover | In development | Azure Traffic Manager templates exist; no release-ready failover flow exists yet. |
| Control plane regional failover | In development | A secondary hub template and failover and failback scripts exist; they need a validation pass. |
| Backup platform plug-in failover | Future | Vendor-neutral plug-ins are in development; production adapters are not release-ready. |

For control plane details, see [Control plane](/azure-resilience-forge/architecture/platform/control-plane/). For recovery procedures, see [Platform failover](/azure-resilience-forge/manual/recovery/platform-failover/).
