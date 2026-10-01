---
title: Ephemeral Recovery Twin
description: How Forge creates an on-demand isolated recovery environment that exists only for the recovery or test window.
sidebar:
  order: 2
  badge:
    text: In development
    variant: caution
---

:::caution[Preview]
This pattern describes in-development infrastructure and orchestration. It is not validated for production recovery.
:::

An ephemeral Recovery Twin is an isolated Forge Cell that is created on demand, used for a recovery event or test, and then destroyed. It is the lowest-standing-cost Recovery Twin pattern because the recovery environment does not exist until you need it.

This pattern uses the same foundation as the [validation drill](/azure-resilience-forge/architecture/patterns/validation-drill/), but the purpose is different: a validation drill proves recoverability, while a Recovery Twin gives you a clean place to recover or investigate during an incident.

![Ephemeral Recovery Twin lifecycle before, during, and after a recovery event](../../../../assets/diagrams/recovery-twin-ephemeral-1.svg)

_Figure: Ephemeral Recovery Twin lifecycle._

## When to use it

Use an ephemeral Recovery Twin when:

- You want minimal standing infrastructure cost.
- A workload can tolerate cell provisioning time before restore begins.
- You run scheduled or ad hoc recovery exercises.
- You need an isolated clean room for restored data but do not need it to stay online between events.

Use a [persistent Recovery Twin](/azure-resilience-forge/architecture/patterns/recovery-twin-persistent/) instead when recovery readiness depends on pre-staged networking or compute.

## How it works

The pattern has three states:

| State | What exists | Cost profile |
| --- | --- | --- |
| Before activation | Backups, manifests, IaC templates, and retained evidence. | Storage and normal monitoring costs only. |
| During recovery | A Forge Cell with network isolation, compute, storage, private endpoints, managed identities, monitoring, and plug-in runtime. | Azure resources consumed during the event. |
| After teardown | Temporary compute, networking, restore storage, and identities are removed. Evidence is retained. | Returns to standing storage and evidence costs. |

The activation flow starts from a manual action, schedule, alert, or agent-confirmed workflow. Forge deploys the cell using Bicep, applies tags and expiry metadata, configures monitoring, and invokes the restore plug-in. When the event ends, the teardown step deletes the temporary environment and verifies cleanup.

## Components

| Component | Role |
| --- | --- |
| Bicep cell modules | Provision network isolation, private endpoints, Key Vault, storage, optional Azure Bastion, monitoring, and managed identities. |
| Backup plug-in | Restores or mounts data into the cell through the vendor-neutral contract. |
| Azure Blob Storage | Holds immutable backup copies or restored evidence where configured. |
| Microsoft Defender for Cloud | Scans restored assets and provides security posture signals. |
| Microsoft Sentinel | Receives drill and recovery telemetry in the customer workspace. |
| Azure Resource Graph | Supports inventory and cleanup verification. |

## Design decisions

- **Disposable infrastructure.** The cell is treated as temporary infrastructure. It should be safe to delete and recreate.
- **Deny-by-default networking.** The cell does not peer with production networks by default. Private endpoints carry Azure PaaS traffic.
- **No long-lived credentials.** Services use managed identities and Key Vault. Identities created for the cell are removed with the cell.
- **Explicit egress.** Any plug-in or update endpoint access is allow-listed and routed through the configured network controls.
- **Evidence survives teardown.** Reports, logs, and score records are written outside the temporary cell boundary before deletion.

## Operational considerations

| Concern | Guidance |
| --- | --- |
| Provisioning time | Include cell deployment time in your RTO planning. The current templates are in development and timings are environment-specific. |
| Restore time | Restore duration depends on backup platform, recovery point location, data volume, and rehydration tier. |
| Cleanup | Use expiry tags and teardown verification so canceled or failed runs do not leave orphaned resources. |
| Access | Prefer Azure Bastion or private administrative paths. Do not expose SSH or RDP directly. |
| Evidence | Store reports and Sentinel records outside the ephemeral cell so they remain available after teardown. |

## Status

| Area | Status | Notes |
| --- | --- | --- |
| Ephemeral Forge Cell infrastructure | In development | Bicep modules exist and have been redeployed idempotently in a test subscription. |
| Backup plug-in restore | In development | Exercised with a mock plug-in only. |
| Clean-room recovery orchestration | In development | Workflow templates exist; some back ends are simulated. |
| Real incident use | Future | Do not rely on this pattern for production incident recovery before release validation. |

## Related pages

- [Network isolation](/azure-resilience-forge/architecture/patterns/network-isolation/)
- [Identity and trust boundaries](/azure-resilience-forge/architecture/foundation/identity-and-trust/)
- [Clean-room recovery](/azure-resilience-forge/manual/recovery/clean-room-recovery/)
