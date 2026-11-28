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

An ephemeral Recovery Twin is intended to create an isolated Forge Cell on demand, use it for a recovery event or test, and remove it afterwards. It targets low standing Cell compute cost because the recovery environment does not exist between events, but backups, retained evidence, monitoring, and storage still incur cost.

This pattern uses the same foundation as the [validation drill](/azure-resilience-forge/architecture/patterns/validation-drill/), but the purpose is different: the target drill validates a restore, while the target Recovery Twin gives responders a clean place to recover or investigate during an incident. The current drill uses mock stages 2 to 5, and cleanup is a separate operator-run script.

![CURRENT: retained backup/evidence costs and operator-run cleanup. TARGET: real restore, complete validation, measured RTO/RPO, Sentinel publication, retained proof, and verified automatic cleanup.](../../../../assets/diagrams/recovery-twin-ephemeral-1.svg)

_Figure: CURRENT infrastructure scaffolding versus the TARGET ephemeral Recovery Twin lifecycle. The Cell is not created automatically for an incident today, and retained costs do not fall to zero._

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
| Before activation | Backups, manifests, IaC templates, and retained evidence. | Backup/evidence storage and normal monitoring costs remain. |
| During recovery | TARGET: a Forge Cell with network isolation, compute, storage, private endpoints, managed identities, monitoring, and a real restore runtime. | Azure Cell resources are consumed during the event. |
| After teardown | CURRENT: an operator runs the cleanup script and verifies removal. TARGET: automatic, verified cleanup. Evidence is retained. | Returns to standing backup, evidence, storage, and monitoring costs. |

The target activation flow starts from a manual action, schedule, alert, or agent-confirmed workflow. Forge is intended to deploy the cell with Bicep, apply tags and expiry metadata, configure monitoring, and invoke a real restore plug-in. Today, the drill path uses mock stages 2 to 5, and the operator runs `Invoke-TtlCleanup.ps1` separately; it does not provide automatic incident cleanup.

## Components

| Component | Role |
| --- | --- |
| Bicep cell modules | Provision network isolation, private endpoints, Key Vault, storage, optional Azure Bastion, monitoring, and managed identities. |
| Backup plug-in | Restores or mounts data into the cell through the vendor-neutral contract. |
| Azure Blob Storage | Can hold retained backups or evidence where configured; those retained copies still incur storage cost. |
| Microsoft Defender for Cloud | Target source for checks and security posture signals from restored assets. |
| Microsoft Sentinel | Target publication destination in the customer workspace; end-to-end publication and proof are not verified today. |
| Azure Resource Graph | Supports inventory and operator-run cleanup verification. |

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
| Cleanup | An operator runs the cleanup script and verifies removal. Expiry tags can support that action; automatic teardown is target behavior. |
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
