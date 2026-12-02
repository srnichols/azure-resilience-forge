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
| Azure Key Vault | Stores keys and, where needed, emergency access material under strict logging and approval. In the evidence chain, which is in development, it's also designed to sign a drill's evidence bundle hash with an ES256 key, so that Forge never holds the private key. |

## How it works

Forge separates identity into two planes.

The **control plane** uses Microsoft Entra ID for administrators, operators, and automation. Access is role-based and should use PIM for elevated actions such as starting a recovery workflow, approving plug-in access, or reading sensitive evidence.

An operated control plane is designed to sign operators in through a Microsoft Entra app registration in a tenant that the operator controls. Outside demo mode, the control plane accepts tokens from the configured tenant, checks Forge app roles, and fails closed when a dependency is unavailable. Demo mode, which signs every visitor in as an administrator, is refused in the Production environment. Live sign-in acceptance hasn't run. See [Interfaces](/azure-resilience-forge/architecture/reference/interfaces/#authentication) for the roles.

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
| Drill to evidence key | The evidence signing identity can read the public part of one pinned key version and sign a bundle hash with it. It has no other permission on the key. |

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
| Operator sign-in outside demo mode | In development | A Microsoft Entra app registration in a tenant that the operator controls, with the configured tenant and Forge app roles checked on every request. The installer's identity bootstrap has offline coverage, and live sign-in acceptance hasn't run. |
| Evidence signing | In development | Azure Key Vault is designed to sign a drill's bundle hash through a role scoped to one pinned key version. It's tested offline, and its live validation hasn't run. See [Evidence and verification](/azure-resilience-forge/architecture/platform/evidence-and-verification/). |

For the network side of the same boundary, see [Network isolation](/azure-resilience-forge/architecture/patterns/network-isolation/). For automation interfaces, see [Interfaces](/azure-resilience-forge/architecture/reference/interfaces/).
