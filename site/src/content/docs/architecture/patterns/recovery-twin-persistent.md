---
title: Persistent Recovery Twin
description: How Forge can pre-stage an isolated recovery environment for workloads that need shorter activation time.
sidebar:
  order: 3
  badge:
    text: Planned
    variant: note
---

:::caution[Preview]
This page describes a planned recovery pattern. The reusable Forge Cell infrastructure is in development, but persistent Recovery Twin operations are not validated end to end.
:::

A persistent Recovery Twin keeps part of the recovery environment pre-staged so activation can start faster during an incident. Instead of creating the entire cell at event time, you keep selected networking, storage, monitoring, and optionally deallocated compute ready in advance.

This pattern trades higher standing cost for lower activation risk. It is best for workloads with strict RTO targets or complex dependency chains that you want to validate before an incident.

![Persistent Recovery Twin with isolated network, management access, platform services, and optional return path](../../../../assets/diagrams/recovery-twin-persistent-1.svg)

_Figure: Persistent Recovery Twin architecture._

## When to use it

Use this pattern when:

- The workload has a short RTO and cannot wait for full cell provisioning.
- You need to pre-approve network routes, private endpoints, monitoring, or access workflows.
- Recovery runbooks require repeated operator training in the same isolated envelope.
- The cost of standing infrastructure is acceptable compared with the risk of delayed activation.

Use an [ephemeral Recovery Twin](/azure-resilience-forge/architecture/patterns/recovery-twin-ephemeral/) when cost minimization matters more than activation speed.

## How it works

The persistent pattern keeps the recovery envelope ready while leaving workload compute off or scaled down until needed.

| Layer | Standing state | Activation state |
| --- | --- | --- |
| Network | Isolated VNet, subnets, route tables, NSGs, private endpoints, and DNS are deployed. | Firewall allow-lists and any temporary routes are activated through change control. |
| Identity | Managed identities, Key Vault, and privileged access policies are configured. | Time-bound operator access is enabled through Microsoft Entra ID governance. |
| Compute | Recovery VMs or hosts may be deallocated. Container or PaaS runtime choices are planned. | Compute starts, plug-ins run, and workloads restore. |
| Monitoring | Log Analytics and Microsoft Sentinel wiring exists. | Recovery activity, alerts, and validation results stream into the workspace. |
| Evidence | Storage accounts and report locations exist. | Recovery results are retained after incident activities finish. |

## Components

| Component | Role |
| --- | --- |
| Isolated Forge Cell network | Provides the pre-staged boundary for recovery traffic. |
| Azure Bastion | Provides private administrative access without exposing RDP or SSH ports. |
| Azure Key Vault | Stores keys, certificates, and configuration secrets used during activation. |
| Managed identities | Avoid long-lived service credentials. |
| Microsoft Defender for Cloud | Supplies posture and workload protection signals during activation. |
| Microsoft Sentinel | Stores recovery telemetry and investigation evidence. |
| Backup plug-in runtime | Restores data through the vendor-neutral plug-in contract. |

## Design decisions

- **Pre-stage only what you can govern.** Persistent resources should have clear owners, tags, budgets, and patching responsibilities.
- **Keep compute deallocated unless needed.** This reduces cost and standing attack surface.
- **Do not create trust to production by default.** Any route back to production or on-premises must be explicit, time-bound, and logged.
- **Use the same cell contract.** Persistent and ephemeral Recovery Twins should use the same network, identity, telemetry, and evidence conventions.
- **Practice activation.** The value of a persistent pattern comes from repeated activation tests, not from idle resources.

## Status

| Area | Status | Notes |
| --- | --- | --- |
| Shared Forge Cell modules | In development | Core network, identity, storage, monitoring, and governance modules exist. |
| Persistent Recovery Twin workflow | Planned | The architecture is defined, but activation, validation, and rollback are not validated end to end. |
| Plug-in restore adapters | In development | Vendor adapters are prototypes or stubs. |
| Incident response integration | Future | Forge does not provide incident-response commitments or third-party services. Your team owns response execution. |

## Related pages

- [Ephemeral Recovery Twin](/azure-resilience-forge/architecture/patterns/recovery-twin-ephemeral/)
- [Network isolation](/azure-resilience-forge/architecture/patterns/network-isolation/)
- [Platform failover](/azure-resilience-forge/manual/recovery/platform-failover/)
