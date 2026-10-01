---
title: Network isolation
description: Network topology and controls that keep Forge recovery environments separate from production and the internet.
sidebar:
  order: 4
  badge:
    text: In development
    variant: caution
---

:::caution[Preview]
The network modules are in development and have been redeployed in a test subscription. Review and adapt all CIDR ranges, routes, and allow-lists before use.
:::

Network isolation is the control that makes a Forge Cell safe to use. A recovery environment should be able to restore and validate data without giving restored workloads a route back to production or a broad path to the internet.

Forge uses deny-by-default network rules, private access to Azure platform services, managed identities, and explicit egress to reduce the blast radius of a failed restore, compromised backup, or operator mistake.

![Recovery Twin network isolation topology with firewall, recovery, management, and private endpoint subnets](../../../../assets/diagrams/recovery-twin-network-isolation-1.svg)

_Figure: Recovery Twin network isolation topology._

## When to use it

Use this topology for:

- [Validation drills](/azure-resilience-forge/architecture/patterns/validation-drill/) that restore production-like data into a temporary environment.
- [Ephemeral Recovery Twins](/azure-resilience-forge/architecture/patterns/recovery-twin-ephemeral/) created during a test or incident.
- [Persistent Recovery Twins](/azure-resilience-forge/architecture/patterns/recovery-twin-persistent/) that need pre-approved isolation.
- Plug-in sandboxes that require controlled egress to backup platforms or scanning services.

## How it works

The topology separates management, recovery, and Azure platform service access.

| Boundary | Default | Allowed path |
| --- | --- | --- |
| Internet inbound | Blocked. No public IPs on recovery workloads. | Administrative access through Azure Bastion when enabled. |
| Production network | No peering by default. | Optional, time-bound routes only for approved restore-back scenarios. |
| Recovery subnet | Deny by default. | Private endpoint subnet, Bastion, and explicitly approved egress. |
| Azure PaaS | Public endpoints disabled where supported. | Azure Private Link and private DNS. |
| Plug-in egress | Deny by default. | Allow-listed endpoints through Azure Firewall or equivalent controls. |

This model supports both ephemeral and persistent cells. Ephemeral cells create and remove the network boundary during each run. Persistent cells keep the boundary deployed and activate compute only when needed.

## Components

| Component | Role |
| --- | --- |
| Azure Virtual Network | The cell boundary. It should not be peered to production by default. |
| Network security groups | Enforce deny-by-default inbound and outbound rules at subnet level. |
| Azure Firewall | Centralizes allow-listed egress and logs traffic decisions. |
| Azure Bastion | Provides private administrative access without exposing SSH or RDP. |
| Azure Private Link | Keeps Azure PaaS traffic on private IPs. |
| Azure Private DNS | Resolves storage, Key Vault, and monitoring endpoints to private addresses. |
| Log Analytics and Microsoft Sentinel | Receive flow, firewall, platform, and workload telemetry. |

## Design decisions

- **No production peering by default.** The cell is a recovery and validation boundary, not an extension of production.
- **Private endpoints for PaaS.** Storage, Key Vault, and monitoring paths should use private IPs where supported.
- **Explicit egress.** Backup plug-ins and scanners get only the endpoints they need.
- **Recorded administration.** Operator access should use private, auditable paths such as Azure Bastion.
- **Cleanup is part of security.** Ephemeral cells need teardown verification to prevent forgotten routes, endpoints, or identities.

## Operational checks

Before you trust a cell, verify:

1. No workload NIC has a public IP address.
2. Production VNet peering is absent unless a change record explicitly allows it.
3. Private DNS resolves Azure PaaS services to private endpoint addresses.
4. NSG and firewall logs reach Log Analytics or Microsoft Sentinel.
5. Egress rules are documented and reviewed.
6. Expiry tags exist for ephemeral resources.

## Status

| Area | Status | Notes |
| --- | --- | --- |
| Network isolation modules | In development | Deny-by-default NSGs, private endpoints, optional Azure Bastion, and firewall-controlled plug-in egress exist in Bicep. |
| Multi-cell routing | In development | The design supports isolated cells, but production-scale route governance is not released. |
| Restore-back connectivity | Planned | Optional connectivity back to production or on-premises requires project-specific design and approval. |

## Related pages

- [Identity and trust boundaries](/azure-resilience-forge/architecture/foundation/identity-and-trust/)
- [Multi-region infrastructure](/azure-resilience-forge/architecture/foundation/multi-region/)
- [Troubleshooting](/azure-resilience-forge/manual/operate/troubleshooting/)
