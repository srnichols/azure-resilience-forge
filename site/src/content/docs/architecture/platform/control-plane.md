---
title: Control plane
description: How the public-preview Forge control plane routes authenticated requests to services, Forge Cells, and event streams.
sidebar:
  order: 1
  badge:
    text: Preview
    variant: tip
---

The Azure Resilience Forge control plane is the operator-facing layer that turns portal, agent, and pipeline requests into auditable recovery workflows. It runs as a .NET 10 service on Azure Container Apps and coordinates Forge Cells, manifests, evidence stores, and task events.

:::caution[Preview]
The control plane is available as a public preview. The portal, GraphQL API, MCP server, and WebSocket event hub exist, but some back ends are simulated and live Entra, Cosmos, and end-to-end acceptance remain release gates.
:::

![Request flow from clients through Microsoft Entra ID, the control plane, Forge services, Forge Cells, and event streams](../../../../assets/diagrams/forge-request-flow-1.svg)

_Figure: Control plane request flow._

## Request flow

1. **A client starts a workflow.** A user can use the Blazor operations portal, an agent can call the MCP server, or automation can call GraphQL. REST API, CLI, and SDK surfaces are Planned.
2. **Microsoft Entra ID authenticates the caller.** The control plane expects authenticated requests and applies authorization before it accepts a mutation. Every change needs the `platform.admin` role. See [Interfaces](/azure-resilience-forge/architecture/reference/interfaces/#authentication) for the roles.
3. **The API layer validates intent.** The GraphQL endpoint at `/graphql` and MCP endpoint at `/mcp` normalize requests into workflow commands. The MCP server uses stateless Streamable HTTP and the public release exposes 63 tools across 15 domains, including the read-only scan catalog, profile-resolution, and drill-coverage tools and the read-only `scenario_resolve`, stage, posture, recorded-evidence, and recoverability views.
4. **Application services load state.** Demo mode keeps sample state in memory. Outside demo mode, the core customer, cell, manifest, plug-in, recovery, and drill-operation services use their Cosmos-backed adapters; the application catalog is also stored in Cosmos DB. Every update is ETag conditional and an unavailable dependency fails as `UNAVAILABLE`, without a silent memory fallback. An optional reader can overlay recorded drill operations and confidence/coverage data from an external Log Analytics workspace; a failed read never becomes an empty result. The implemented stage read model keeps `demo`, `workspace`, and `unconfigured` separate and never fills a workspace gap with sample workload rows.
5. **The workflow creates or updates infrastructure.** Provisioning services call the Forge Cell modules that create network, identity, storage, monitoring, and compute resources.
6. **Evidence is sealed.** In a deployed environment, manifest signing uses Azure Key Vault, and sealed manifests are kept in Azure Blob Storage so they can survive cell cleanup. In demo mode, both are held in memory. A separate evidence chain, which is in development, is designed to seal a drill's results in a signed bundle that is anchored in Azure Confidential Ledger. The control plane doesn't read those bundles yet. See [Evidence and verification](/azure-resilience-forge/architecture/platform/evidence-and-verification/).
7. **Events tell operators what changed.** Every mutation emits a task event to the WebSocket event hub at `/ws/events`. Late-joining clients can replay recent events instead of polling blindly.

![TARGET ARCHITECTURE / NOT LIVE PROOF: planned activation states for request intake, provisioning, validation, live recovery, and cleanup](../../../../assets/diagrams/forge-request-flow-2.svg)

_Figure: Target activation lifecycle. Scheduled triggers, Sentinel checks, live recovery, and TTL cleanup aren't release-proven._

## Runtime components

| Component | Endpoint or store | Role |
| --- | --- | --- |
| Blazor operations portal | Web UI | Gives operators a guided view of drills, recovery workflows, evidence, and task status. It's a Blazor Server app built with Fluent UI components. |
| GraphQL API | `/graphql` | Handles structured queries and mutations for portal and automation scenarios. |
| MCP server | `/mcp` | Lets agents discover and call Forge tools with Microsoft Entra ID authentication. The read-only scan catalog starts with `scan_module_list`, followed by descriptor lookup and profile resolution tools. |
| WebSocket event hub | `/ws/events` | Streams task events and supports late-join replay for clients that connect after work has started. |
| Health endpoint | `/health` | Reports service health for platform probes and operations checks. The optional workspace reader adds a `scan-results` check without making it a readiness dependency. |
| Discovery document | `/.well-known/forge.json` | Generates a machine-readable map of Forge capabilities, interfaces, and endpoints. |
| Azure Cosmos DB | Control-plane aggregates and catalog | Stores customers, cells, manifests, operations, plug-ins, recoveries, and the partner/capability catalog outside demo mode. The Bicep template creates the eight pinned containers; the public code has two-host, ETag, ambiguity, and failure-contract tests, while live scale-out acceptance remains a release gate. |
| Azure Log Analytics | Recorded drill operations | Optionally supplies bounded `BCDRValidationResult_CL` rows to existing drill-report surfaces. The control-plane managed identity receives table-limited read access; failures are unavailable states, not empty history. |
| Azure Key Vault | Managed keys and secrets | Signs manifests in deployed environments and keeps cryptographic material out of application configuration. |
| Azure Blob Storage | Sealed manifest storage | Retains sealed manifests outside ephemeral Forge Cells in deployed environments. |

## Current status

| Area | Status | Notes |
| --- | --- | --- |
| Operations portal | In development | Blazor pages exist for operator workflows. |
| GraphQL | In development | `/graphql` is the current structured API surface. |
| MCP | In development | The public release exposes 63 tools in 15 domains, including the read-only stage, scenario, posture, evidence, and recoverability surface, with role-filtered discovery. |
| Authentication | In development | Deployed environments use Microsoft Entra ID. Outside demo mode, every protected request needs `platform.admin`, `operator`, or `Forge.Automation`; only the configured tenant is retained; `platform.admin` alone may mutate. Sign-in uses an app registration in a tenant that the operator controls, and its live acceptance hasn't run. Demo mode is local preview behavior and is refused in the Production environment. |
| State persistence | Implemented, live acceptance pending | Outside demo mode, the six core aggregates use Cosmos-backed services and no memory fallback. Demo mode remains in memory. The public code is tested with two-host/ETag/outcome-unknown cases; a real Cosmos restart and scale-out drill is still a launch gate. |
| Recorded drill results | Implemented, live connection pending | A non-demo host can read bounded recorded operations from an external Log Analytics workspace and expose them through existing drill, confidence, and scan-coverage surfaces. The reader is opt-in, table-limited, and does not publish evidence or gate readiness. |
| Evidence packs | In development | The evidence libraries and the ten stage modules that write, seal and check a drill's evidence are in the public tree, built and tested offline. The pack script that an operator runs (`Invoke-EvidencePack.ps1`) is in the public tree too, built and tested offline against doubles of the Azure seams. The control plane doesn't read bundles yet, and the end-to-end live validation hasn't run. See [Evidence and verification](/azure-resilience-forge/architecture/platform/evidence-and-verification/). |
| Event hub | In development | `/ws/events` emits task events for each mutation and supports late-join replay. |
| Discovery | In development | `/.well-known/forge.json` is generated from service capability metadata. |
| REST API, CLI, SDKs | Planned | These are designed as future interfaces, not current entry points. |
| Infrastructure discovery | In development | Responses are simulated in the preview. |
| Recovery confidence inputs | In development | Some inputs are simulated in the preview. |
| Microsoft Security Copilot responses | In development | Responses are simulated in the preview. |

## Operated service

The operated service is one of Forge's two launch goals: an operator who didn't build Forge can use the control plane. It needs non-demo sign-in through a Microsoft Entra app registration in a tenant that the operator controls, persistent state, fail-closed authorization, a non-demo deployment path with rollback, and the recorded-results feed from one approved workspace. The status table above shows where each part stands, and none has had its live acceptance run. [The recovery proof](/azure-resilience-forge/manual/foundations/recovery-proof/) describes both launch goals.

## How this differs from Deployment Stamps

Forge uses the [Deployment Stamps pattern](https://learn.microsoft.com/azure/architecture/patterns/deployment-stamp) as a reference for repeatable, region-aware infrastructure, but it adds recovery-specific control surfaces.

| Deployment Stamps concern | Forge control plane difference |
| --- | --- |
| Route users to a stamp | Resolve a request to a Forge Cell, workflow, and manifest context. |
| Scale application instances | Provision isolated recovery infrastructure for validation and recovery workflows. |
| Keep tenant data partitioned | Partition customers, cells, manifests, operations, plug-in state, recovery state, drill operations, and catalog data by customer in Cosmos DB; live scale-out and restore evidence are still release gates. |
| Observe application health | Stream every mutation as a task event and keep signed evidence outside ephemeral cells. |
| Run regular workloads | Run validation drills, Recovery Twin activation, forensic workflows, and cleanup. |

The result is still stamp-inspired, but the control plane is not only traffic routing. It is the coordinator for authentication, workflow state, cell provisioning, event streaming, and evidence preservation.

## Related

- [Architecture overview](/azure-resilience-forge/architecture/)
- [Forge Cell lifecycle](/azure-resilience-forge/architecture/foundation/forge-cell-lifecycle/)
- [Identity and trust](/azure-resilience-forge/architecture/foundation/identity-and-trust/)
- [Evidence and verification](/azure-resilience-forge/architecture/platform/evidence-and-verification/)
- [Multi-region](/azure-resilience-forge/architecture/foundation/multi-region/)
- [Operations portal](/azure-resilience-forge/manual/operate/operations-portal/)
- [MCP and agents](/azure-resilience-forge/manual/extend/mcp-and-agents/)
