---
title: Control plane
description: How the Forge control plane routes authenticated requests to services, Forge Cells, and event streams.
sidebar:
  order: 1
  badge:
    text: In development
    variant: caution
---

The Azure Resilience Forge control plane is the operator-facing layer that turns portal, agent, and pipeline requests into auditable recovery workflows. It runs as a .NET 10 service on Azure Container Apps and coordinates Forge Cells, manifests, evidence stores, and task events.

:::caution[Preview]
The control plane is in development. The portal, GraphQL API, MCP server, and WebSocket event hub exist, but some back ends are simulated and the flow hasn't been validated end to end.
:::

![Request flow from clients through Microsoft Entra ID, the control plane, Forge services, Forge Cells, and event streams](../../../../assets/diagrams/forge-request-flow-1.svg)

_Figure: Control plane request flow._

## Request flow

1. **A client starts a workflow.** A user can use the Blazor operations portal, an agent can call the MCP server, or automation can call GraphQL. REST API, CLI, and SDK surfaces are Planned.
2. **Microsoft Entra ID authenticates the caller.** The control plane expects authenticated requests and applies authorization before it accepts a mutation. Every change needs the `platform.admin` role. See [Interfaces](/azure-resilience-forge/architecture/reference/interfaces/#authentication) for the roles.
3. **The API layer validates intent.** The GraphQL endpoint at `/graphql` and MCP endpoint at `/mcp` normalize requests into workflow commands. The MCP server uses the stateless Streamable HTTP transport and exposes 51 tools across Forge domains.
4. **Application services load state.** The service layer reads its in-memory stores and the partner and capability catalog in Azure Cosmos DB, checks manifest metadata, and resolves the target Forge Cell or workflow template.
5. **The workflow creates or updates infrastructure.** Provisioning services call the Forge Cell modules that create network, identity, storage, monitoring, and compute resources.
6. **Evidence is sealed.** In a deployed environment, manifest signing uses Azure Key Vault, and sealed manifests are kept in Azure Blob Storage so they can survive cell cleanup. In demo mode, both are held in memory.
7. **Events tell operators what changed.** Every mutation emits a task event to the WebSocket event hub at `/ws/events`. Late-joining clients can replay recent events instead of polling blindly.

![Activation lifecycle showing request intake, provisioning, validation, escalation, and completion states](../../../../assets/diagrams/forge-request-flow-2.svg)

_Figure: Activation lifecycle and escalation path._

## Runtime components

| Component | Endpoint or store | Role |
| --- | --- | --- |
| Blazor operations portal | Web UI | Gives operators a guided view of drills, recovery workflows, evidence, and task status. It's a Blazor Server app built with Fluent UI components. |
| GraphQL API | `/graphql` | Handles structured queries and mutations for portal and automation scenarios. |
| MCP server | `/mcp` | Lets agents discover and call Forge tools with Microsoft Entra ID authentication. |
| WebSocket event hub | `/ws/events` | Streams task events and supports late-join replay for clients that connect after work has started. |
| Health endpoint | `/health` | Reports service health for platform probes and operations checks. |
| Discovery document | `/.well-known/forge.json` | Generates a machine-readable map of Forge capabilities, interfaces, and endpoints. |
| Azure Cosmos DB | Catalog container | Stores the partner and capability catalog, which is the only control plane state that Cosmos DB holds today. The Bicep template also creates containers for customers, cells, manifests, operations, plug-ins, and recoveries, but the control plane doesn't use them yet. |
| Azure Key Vault | Managed keys and secrets | Signs manifests in deployed environments and keeps cryptographic material out of application configuration. |
| Azure Blob Storage | Sealed manifest storage | Retains sealed manifests outside ephemeral Forge Cells in deployed environments. |

## Current status

| Area | Status | Notes |
| --- | --- | --- |
| Operations portal | In development | Blazor pages exist for operator workflows. |
| GraphQL | In development | `/graphql` is the current structured API surface. |
| MCP | In development | `/mcp` exposes 51 tools with Microsoft Entra ID authentication. |
| Authentication | In development | Deployed environments sign people in with Microsoft Entra ID and accept Entra ID bearer tokens on `/mcp`, `/graphql`, and `/ws/events`. Demo mode replaces sign-in for local exploration and is refused in the Production environment. |
| State persistence | In development | Only the partner and capability catalog (Azure Cosmos DB), the manifest signing key (Azure Key Vault), sealed manifests (Azure Blob Storage), and partner brand packages (Azure Blob Storage, when configured) survive a restart. Cells, customers, manifests, plug-in instances, clean-room sessions, and drill operations are held in memory on each replica, so a restart, a deployment, scale-in, or scale to zero loses them. Storing them in Azure Cosmos DB is planned. |
| Event hub | In development | `/ws/events` emits task events for each mutation and supports late-join replay. |
| Discovery | In development | `/.well-known/forge.json` is generated from service capability metadata. |
| REST API, CLI, SDKs | Planned | These are designed as future interfaces, not current entry points. |
| Infrastructure discovery | In development | Responses are simulated in the preview. |
| Recovery confidence inputs | In development | Some inputs are simulated in the preview. |
| Microsoft Security Copilot responses | In development | Responses are simulated in the preview. |

## How this differs from Deployment Stamps

Forge uses the [Deployment Stamps pattern](https://learn.microsoft.com/azure/architecture/patterns/deployment-stamp) as a reference for repeatable, region-aware infrastructure, but it adds recovery-specific control surfaces.

| Deployment Stamps concern | Forge control plane difference |
| --- | --- |
| Route users to a stamp | Resolve a request to a Forge Cell, workflow, and manifest context. |
| Scale application instances | Provision isolated recovery infrastructure for validation and recovery workflows. |
| Keep tenant data partitioned | Partition workflow state by customer in Azure Cosmos DB containers. The containers exist, but only the catalog is stored there today, so this part is planned. |
| Observe application health | Stream every mutation as a task event and keep signed evidence outside ephemeral cells. |
| Run regular workloads | Run validation drills, Recovery Twin activation, forensic workflows, and cleanup. |

The result is still stamp-inspired, but the control plane is not only traffic routing. It is the coordinator for authentication, workflow state, cell provisioning, event streaming, and evidence preservation.

## Related

- [Architecture overview](/azure-resilience-forge/architecture/)
- [Forge Cell lifecycle](/azure-resilience-forge/architecture/foundation/forge-cell-lifecycle/)
- [Identity and trust](/azure-resilience-forge/architecture/foundation/identity-and-trust/)
- [Multi-region](/azure-resilience-forge/architecture/foundation/multi-region/)
- [Operations portal](/azure-resilience-forge/manual/operate/operations-portal/)
- [MCP and agents](/azure-resilience-forge/manual/extend/mcp-and-agents/)
