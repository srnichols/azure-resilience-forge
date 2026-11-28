---
title: Identity and trust boundaries
description: Managed identities, privileged access, and the boundaries that keep recovery isolated.
sidebar:
  order: 3
  badge:
    text: In development
    variant: caution
---

Forge assumes a recovery environment must not trust production blindly. During a ransomware event or a validation drill, the production identity system might be unavailable, misconfigured, or compromised. Forge uses managed identities, Microsoft Entra ID controls, privileged access workflows, and time-bounded shadow identities to keep each Forge Cell isolated.

![TARGET ARCHITECTURE / NOT LIVE PROOF: planned one-way shadow identity boundaries, PIM, managed identity, Sentinel audit, and approved cleanup](../../../../assets/diagrams/identity-trust-boundaries-1.svg)

_Figure: Target identity and trust boundaries. Shadow identity, Sentinel automation, and breach cleanup aren't validated end to end._

## Components

| Component | Purpose |
| --- | --- |
| Microsoft Entra ID | Authenticates users and governs access to the Forge control plane and Azure resources. |
| Managed identities | Let Azure resources call other Azure services without stored credentials. |
| Privileged Identity Management (PIM) | Provides just-in-time privileged access with approval, multifactor authentication, justification, and expiry. |
| Shadow identities | Temporary, scoped identities used inside a Forge Cell when workloads need directory-like access. |
| Microsoft Sentinel | Collects identity telemetry, suspicious access events, and cleanup signals. |
| Azure Key Vault | Stores keys and, where needed, emergency access material under strict logging and approval. |

## How it works

Forge separates identity into two planes.

The **control plane** uses Microsoft Entra ID for administrators, operators, and automation. Access is role-based and should use PIM for elevated actions such as starting a recovery workflow, approving plug-in access, or reading sensitive evidence.

The **cell plane** uses managed identities wherever possible. Each resource receives a scoped identity for the Azure services it needs, such as Key Vault, storage, monitoring, or Sentinel ingestion. The identity is created with the resource and removed when the cell is destroyed.

Some restored workloads still expect directory services. For those cases, Forge can use **one-way, time-bounded shadow identities**. The model copies only the minimum identity information required to run the drill or investigation. It doesn't sync passwords back and doesn't create a trust path from the cell to production. Shadow identities expire with the workflow or are removed during cleanup.

## Trust boundaries

| Boundary | Rule |
| --- | --- |
| Production to cell | One-way, scoped provisioning only. No reverse trust. |
| Cell to production | No lateral movement path. Network and identity controls block it. |
| Cell to cell | Cells don't share credentials, networks, or storage. |
| Plug-in to platform | Plug-ins use scoped identities and controlled egress. They don't receive broad platform credentials. |
| Operator to privileged action | PIM, justification, approval, and logging are required for elevated access. |

## Design decisions

- **Prefer managed identity over secrets.** Stored service principal secrets are hard to rotate and easy to leak. Managed identities align permissions with resource lifetime.
- **Use time limits on human access.** Recovery work can be urgent, but urgency shouldn't create standing administrator accounts.
- **Keep identity cleanup visible.** A drill is not complete until temporary users, groups, assignments, and credentials are removed or expired.
- **Audit identity events centrally.** Microsoft Sentinel content is in development for Forge telemetry, including identity and plug-in activity.

## Current implementation status

| Part | Status | Notes |
| --- | --- | --- |
| Managed identities in Bicep | In development | Core cell resources use managed identities and scoped role assignments. |
| PIM operating model | Planned | The architecture requires it, but tenant-specific PIM configuration remains customer-owned. |
| Shadow identity workflow | In development | Workflows and templates exist; orchestration is partly simulated. |
| Identity telemetry | In development | Sentinel custom tables and analytics rules exist in the repository. |
| Break-glass operations | Planned | The pattern is documented, but final operator runbooks aren't validated end to end. |

For the network side of the same boundary, see [Network isolation](/azure-resilience-forge/architecture/patterns/network-isolation/). For automation interfaces, see [Interfaces](/azure-resilience-forge/architecture/reference/interfaces/).
