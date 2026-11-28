---
title: Design principles
description: Public design principles that guide Forge infrastructure, recovery, identity, and operations.
sidebar:
  order: 4
---

Forge is built for recovery work, so the design principles are intentionally conservative. The platform assumes that recovery data is sensitive, recovery environments are attack targets, and every deployment must be repeatable from infrastructure as code.

![Four recovery risks mapped to the safeguards that contain them: immutable data, isolated execution, least-privilege identity, and validated recoverable tooling](../../../../assets/diagrams/principle-risk-decision-1.svg)

_Figure: Forge principles turn recovery risks into safeguards that must be demonstrated before a change is applied._

## Core principles

| Principle | What it means in practice |
| --- | --- |
| Immutable recovery data | Backup and evidence data use write-once, read-many (WORM) storage patterns, versioning, soft delete, and purge protection where supported. |
| Isolated execution | Forge Cells isolate networking, identity, storage, and plug-in execution from production and from other cells. |
| Least-privilege identity | Managed identities are preferred. Privileged access is time-bound, audited, and scoped to the cell or resource group that needs it. |
| Recovery platform resilience | The tooling used to recover workloads must itself be recoverable from source templates, manifests, exported Sentinel content, and geo-redundant storage. |
| Same-geography resilience | Cross-region designs use Azure paired regions in the same geography where data residency requires it. |
| Azure Landing Zone alignment | Forge fits into your existing Azure governance model instead of creating a parallel one. |
| Validate before apply | Bicep linting, build, and `what-if` are part of the deployment path, not optional cleanup. |

## Forbidden patterns

The following patterns are unsafe for a recovery validation platform:

| Do not do this | Safer Forge pattern |
| --- | --- |
| Store secrets or passwords in Bicep, PowerShell, YAML, or parameters. | Use Azure Key Vault, managed identities, and environment-specific secret stores. |
| Deploy without a `what-if` or equivalent plan. | Preview and review infrastructure changes before applying them. |
| Create storage for recovery data without immutability or soft-delete protections. | Use immutable blob containers and retention policies appropriate for the environment. |
| Give plug-ins unrestricted network egress. | Use firewall allow-lists and per-cell managed identity scopes. |
| Sync recovery identities back into production. | Keep any shadow or recovery identity flow one-way into the recovery environment. |
| Leave ephemeral cells for manual cleanup. | Apply a time-to-live (TTL) and use automated cleanup checks. |
| Hardcode names, locations, SKUs, or customer values. | Parameterize and tag resources consistently. |

## Why the principles exist

### Ransomware changes the storage model

Backups are a target. Mutable backup data is a liability because an attacker can encrypt or delete it before the recovery team needs it. Forge uses immutable containers, soft-delete, and versioning so drill and recovery data is harder to tamper with.

### Recovery environments must not become production

A Forge Cell is temporary or purpose-bound. Even persistent recovery cells are separated by network rules, private endpoints, managed identities, and scoped monitoring. This keeps drills from becoming a second production environment with a larger attack surface.

### Plug-ins need a hard boundary

Third-party backup platforms may integrate through plug-ins, but plug-ins should not receive broad access to the cell or to production. The sandbox pattern limits network destinations, identity scope, CPU, memory, runtime, and audit behavior.

### Evidence must survive the incident

Drill results, manifests, and platform configuration need a recovery path. Forge treats templates, manifests, Sentinel definitions, and evidence exports as part of the recoverable platform.

## Related

- [Forge Cells and twins](/azure-resilience-forge/manual/foundations/forge-cells-and-twins/)
- [Network isolation](/azure-resilience-forge/architecture/patterns/network-isolation/)
- [Identity and trust](/azure-resilience-forge/architecture/foundation/identity-and-trust/)
