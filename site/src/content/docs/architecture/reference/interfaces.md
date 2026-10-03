---
title: Interfaces
description: Preview interfaces exposed by the Forge control plane, including MCP, GraphQL, events, health, and discovery.
sidebar:
  order: 1
  badge:
    text: In development
    variant: caution
---

The Forge control plane exposes agent, portal, event, health, and discovery interfaces for operating Forge Cells, Validation Twins, Recovery Twins, manifests, and plug-ins.

:::caution[Preview]
The control plane is in development. MCP, GraphQL, and WebSocket interfaces exist in the repository, but names and shapes may change before the first release. REST, a `forge` CLI, and SDKs are planned.
:::

## Endpoint summary

| Endpoint | Interface | Purpose | Status |
| --- | --- | --- | --- |
| `/mcp` | Model Context Protocol (MCP) over stateless Streamable HTTP | Agent-facing tool surface for cell, customer, validation, recovery, plug-in, catalog, and workflow operations. | In development |
| `/graphql` | GraphQL | Portal and automation query/mutation surface for typed control-plane operations. | In development |
| `/ws/events` | WebSocket | Task event stream with late-join replay and heartbeat. | In development |
| `/health` | HTTP health endpoint | Liveness and platform health checks. | In development |
| `/.well-known/forge.json` | Discovery document | Generated endpoint discovery document. Capability details are exposed through `platform_capabilities`. | In development |

## Authentication

Remote control-plane calls use Microsoft Entra ID bearer tokens. Clients send an `Authorization: Bearer <token>` header to the protected control-plane endpoints. Authorization is enforced per interface and per operation in the control-plane service.

The public documentation does not publish tenant IDs, application IDs, scopes, or environment-specific host names. Configure those values in your deployment environment and avoid storing tokens in source control.

## MCP over Streamable HTTP

MCP is the agent-first interface for Forge. It lets tools such as GitHub Copilot or an operator agent discover the tool catalog, call tools with structured arguments, and receive structured results.

The preview MCP endpoint is `/mcp`. It uses the stateless Streamable HTTP transport: the server keeps no client sessions, so any control-plane replica can serve any request, and responses can stream as server-sent events within a single HTTP response. Tool metadata is available through normal MCP tool discovery. The generated Forge discovery document at `/.well-known/forge.json` lists the control-plane endpoints, while detailed capability metadata is returned by the `platform_capabilities` tool.

### Cell tools

| Tool | Purpose |
| --- | --- |
| `cell_list` | List Forge Cells visible to the caller. |
| `cell_get` | Get details for a specific Forge Cell. |
| `cell_create` | Create or request a new Forge Cell. |
| `cell_delete` | Delete or decommission a Forge Cell. |
| `cell_health` | Return health information for a Forge Cell. |
| `cell_assign` | Assign a Forge Cell to a customer or workload scope. |
| `cell_capacity` | Report capacity information for a Forge Cell or region. |

### Customer tools

| Tool | Purpose |
| --- | --- |
| `customer_list` | List customer records visible to the caller. |
| `customer_get` | Get a customer record by identifier. |
| `customer_create` | Create a customer record. |
| `customer_onboard` | Start or complete onboarding steps for a customer. |
| `customer_update` | Update customer metadata. |

### Validation tools

| Tool | Purpose |
| --- | --- |
| `dr_trigger` | Start a validation drill for a selected scope. |
| `dr_status` | Get the status of a validation operation. |
| `dr_confidence` | Return the recovery confidence result for a validation operation. |
| `dr_history` | List previous validation operations and scores. |
| `dr_schedule` | Create or update a validation schedule. |

### Plug-in tools

| Tool | Purpose |
| --- | --- |
| `plugin_health` | Check health for plug-in instances in a Forge Cell. |
| `plugin_list` | List plug-in instances. |
| `plugin_restart` | Restart a plug-in instance. |
| `plugin_audit` | Return recent plug-in audit activity. |

### Infrastructure and manifest tools

| Tool | Purpose |
| --- | --- |
| `infra_discover` | Discover Azure infrastructure for classification and planning. |
| `infra_capacity` | Estimate or report infrastructure capacity. |
| `infra_classify` | Classify discovered infrastructure for Forge planning. |
| `manifest_get` | Get a recovery manifest. |
| `manifest_validate` | Validate manifest syntax and rules. |
| `manifest_diff` | Compare two manifest versions or a manifest and current state. |

### Recovery, platform, catalog, forensics, and workflow tools

| Tool | Purpose |
| --- | --- |
| `recovery_activate_cleanroom` | Activate an isolated clean-room recovery session. |
| `recovery_status` | Get clean-room recovery status. |
| `recovery_attest` | Record or return recovery attestation status. |
| `platform_health` | Report platform health. |
| `platform_status` | Report platform status and version information. |
| `platform_capabilities` | Return detailed control-plane capability metadata. |
| `catalog_list_partners` | List registered plug-in publishers. |
| `catalog_get_partner` | Get a registered plug-in publisher record. |
| `catalog_register_partner` | Register a plug-in publisher record. |
| `catalog_suspend_partner` | Suspend a plug-in publisher record. |
| `catalog_reactivate_partner` | Reactivate a suspended plug-in publisher record. |
| `catalog_list_modules` | List submitted plug-in capability modules. |
| `catalog_get_module` | Get a capability module record. |
| `catalog_submit_module` | Submit a capability module for review. |
| `catalog_approve_module` | Approve a submitted capability module. |
| `catalog_reject_module` | Reject a submitted capability module. |
| `forensics_investigate` | Start or query a forensic investigation workflow. |
| `workflow_full_onboarding` | Run the composite onboarding workflow. |
| `workflow_dr_drill` | Run the composite validation drill workflow. |
| `workflow_incident_response` | Run the composite incident response workflow. |
| `workflow_health_audit` | Run a platform health audit workflow. |
| `workflow_drift_remediation` | Run a drift remediation workflow. |
| `workflow_plugin_rollout` | Run a plug-in rollout workflow. |

## GraphQL operations

GraphQL is the typed application interface used by the portal and automation clients. It is exposed at `/graphql`.

### Queries

| Area | Queries |
| --- | --- |
| Cells | `getCells`, `getCellById`, `getCellHealth`, `getCellCapacity`, `getCellPairStatus` |
| Customers | `getCustomers`, `getCustomerById` |
| Manifests | `getManifestById`, `getManifestValidation`, `getManifestDiff`, `getManifestTemplates` |
| Operations and validation | `getOperationStatus`, `getDrConfidence`, `getDrHistory` |
| Plug-ins | `getPlugins`, `getPluginHealth`, `getPluginAudit` |
| Recovery | `getRecoveryStatus`, `getRestorePoints` |

### Mutations and subscriptions

| Type | Operations |
| --- | --- |
| Cell mutations | `createCell`, `deleteCell`, `assignCell`, `pairCell`, `failoverCell` |
| Customer mutations | `createCustomer`, `onboardCustomer`, `updateCustomer` |
| Validation mutations | `triggerDrValidation`, `scheduleDrValidation` |
| Manifest mutations | `createManifest`, `createManifestFromTemplate`, `publishManifest` |
| Recovery mutations | `activateCleanRoom`, `attestRecovery`, `postRecoveryAttestation` |
| Subscription | `onTaskEvent` |

## Events and discovery

The `/ws/events` endpoint streams task events over WebSocket. It supports late-join replay so an operator can reconnect and receive recent events, and it sends a heartbeat so clients can detect disconnected sessions.

The `/.well-known/forge.json` document is generated by the control plane. It lists available endpoints and points clients to capability discovery. Use `platform_capabilities` for capability details such as supported tools, prerequisites, and current implementation status.

## Simulated data in the preview

Some interface responses are backed by simulated data while the implementation is being completed.

| Area | Affected operations | Status |
| --- | --- | --- |
| Infrastructure discovery | `infra_discover`, `infra_capacity`, `infra_classify` | Simulated in the preview. |
| Recovery confidence inputs | `dr_confidence`, `getDrConfidence`, validation workflow reports | Some inputs are simulated in the preview. |
| Microsoft Security Copilot responses | Forensic and security-assist portions of workflows | Simulated in the preview. |

## Planned interfaces

REST API endpoints, a `forge` command-line interface, and client SDKs are planned. They are not current interfaces. Do not build automation that depends on them until they appear in a release or in the generated discovery document.

## Related

- [Control plane](/azure-resilience-forge/architecture/platform/control-plane/)
- [Plug-in pipeline](/azure-resilience-forge/architecture/platform/plugin-pipeline/)
- [Data model](/azure-resilience-forge/architecture/reference/data-model/)
- [MCP and agents](/azure-resilience-forge/manual/extend/mcp-and-agents/)
