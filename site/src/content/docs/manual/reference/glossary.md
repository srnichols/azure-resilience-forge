---
title: Glossary
description: Definitions for Azure Resilience Forge terms, Microsoft service names, and preview status labels.
sidebar:
  order: 1
---

This glossary defines the public vocabulary used across the Forge Manual and Architecture Center. Use these terms consistently in issues, pull requests, documentation, and operator notes.

## Terms

**Analytics Twin**
: An isolated environment for analysis of recovered or protected data. In older source material this may appear as an Analytics CELL.

**Azure Resilience Forge**
: A free, open-source community project for Azure customers. Forge runs isolated recovery drills, measures actual recovery time objective (RTO) and recovery point objective (RPO), checks restored data for threats, and stores evidence.

**Clean room**
: A hardened Recovery Twin used during an incident to restore and validate a candidate clean restore point before promotion.

**Clean-room session**
: One clean-room recovery, tracked in the portal's **Clean Room** page with its Forge Cell, reason, status (`active`, `attesting`, `completed`, or `failed`), and attestation.

**Control plane**
: The .NET service layer that hosts the Blazor operations portal, GraphQL API, MCP server, WebSocket event hub, health endpoint, and discovery document.

**Customer**
: In the control plane, an organization or business unit whose workloads Forge protects. A customer has an owner, a recovery tier, a data residency, and one or more Forge Cells.

**Data Collection Rule (DCR)**
: Azure Monitor configuration that routes logs or custom telemetry into a Log Analytics workspace table.

**Demo mode**
: A control-plane setting (`Forge:DemoMode`) for exploring Forge without sign-in or Azure. It signs every visitor in as a demo operator with the `platform.admin` and `operator` roles, keeps data in memory, and loads a sample scenario. It's on in the Development environment, and the control plane refuses to start with it on in the Production environment.

**Deployment Stamps pattern**
: A repeatable Azure architecture pattern where a workload is deployed as independent stamps. Forge uses the idea for isolated recovery environments.

**Forensic Twin**
: An isolated investigation environment with read-only mounts, zero egress, audit logging, and evidence packaging.

**Forge**
: Short form for Azure Resilience Forge after the first mention.

**Forge Cell**
: An isolated recovery environment containing network, identity, storage, monitoring, compute, and optional modules. A Forge Cell may host a Recovery Twin, Validation Twin, Forensic Twin, or Analytics Twin.

**GraphQL API**
: Control-plane API exposed at `/graphql` for portal and integration queries.

**In development**
: Code exists in the repository but hasn't been released or validated end to end.

**Microsoft Entra ID**
: Microsoft's identity platform. Forge uses Microsoft Entra ID for authentication and role-based access to the control plane.

**Microsoft Sentinel**
: Microsoft's cloud-native security information and event management (SIEM) service. Forge uses Microsoft Sentinel for custom tables, analytics rules, workbooks, and playbooks.

**Model Context Protocol (MCP)**
: A protocol that lets tools such as GitHub Copilot connect to external tool surfaces. Forge exposes an MCP server at `/mcp`.

**Operation**
: A long-running control-plane action, such as a validation drill, a scheduled drill, cell provisioning, a plug-in restart, or a recovery activation. The portal lists operations on its **Operations** page.

**Operations portal**
: The Blazor user interface for operators to view cells, operations, reports, plug-ins, manifests, agent queues, and configuration.

**Planned**
: Designed, but not built.

**Plug-in**
: A sandboxed adapter that lets a backup platform or supporting tool participate in Forge pipeline stations.

**Plug-in pipeline**
: The five-station pipeline used by plug-ins: Ingest, Scan, Forensics, Validate, Recover.

**Recovery confidence score**
: A preview score from 0 to 100 that summarizes data, infrastructure, recovery, and security health for a validation result. The preview portal labels it **DR Confidence**.

**Recovery Twin**
: A Forge Cell used to restore a workload for recovery. It may be persistent or ephemeral.

**Sample scenario**
: A set of sample data that the control plane loads in demo mode, such as **Default — mixed fleet** or **Ransomware — active incident**. Select one with the portal's **Scenario** picker.

**Validation Twin**
: An ephemeral Forge Cell used to run scheduled or on-demand validation drills.

**Validation drill**
: A controlled recovery exercise that deploys an isolated environment, restores data, scans it, runs smoke tests, scores the outcome, and cleans up.

**WebSocket event hub**
: Control-plane event stream exposed at `/ws/events` for real-time portal and agent updates.

## Status labels

| Label | Meaning |
| --- | --- |
| In development | Code exists, but the capability hasn't been released or validated end to end |
| Planned | Designed, but not built |
| Future | An idea on the roadmap |

## Terms to avoid

The preview operations portal still uses some of these labels. Documentation uses the replacement terms.

| Avoid | Use |
| --- | --- |
| ACRF, ARF, BCDR Digital Twin | Azure Resilience Forge, then Forge |
| CELL | Forge Cell |
| AIRE | Recovery Twin |
| Digital Twin drill | Validation Twin or validation drill |
| Forensic CELL | Forensic Twin |
| Analytics CELL | Analytics Twin |
| plugin | plug-in |
| DR Confidence Score | recovery confidence score |
| INGEST, SCAN, FORENSICS, VALIDATE, RECOVER | Ingest, Scan, Forensics, Validate, Recover |

## Related

- [What is Forge?](/azure-resilience-forge/manual/foundations/what-is-forge/)
- [Forge cells and twins](/azure-resilience-forge/manual/foundations/forge-cells-and-twins/)
- [Architecture center](/azure-resilience-forge/architecture/)
- [Data model reference](/azure-resilience-forge/architecture/reference/data-model/)
