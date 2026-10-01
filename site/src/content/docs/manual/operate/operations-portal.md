---
title: Operations portal
description: Use the in-development Blazor portal to inspect cells, operations, reports, plug-ins, manifests, and agent queues.
sidebar:
  order: 1
  badge:
    text: In development
    variant: caution
---

:::caution[Preview]
This procedure hasn't been validated end to end yet. Commands and parameters may change before the first release.
:::

The Forge operations portal is the human-facing control plane for Azure Resilience Forge. It is a .NET control plane hosted on Azure Container Apps with a Blazor operations portal, GraphQL endpoint, Model Context Protocol (MCP) server, WebSocket event hub, health endpoint, and discovery document.

Use the portal to understand current state before you run a drill or change infrastructure. The control plane is **in development**. Some back ends are simulated today, including infrastructure discovery, recovery confidence inputs, and Microsoft Security Copilot responses.

## What the portal includes

| Area | What you use it for | Status |
| --- | --- | --- |
| Dashboard | Review platform health, recent operations, and recovery confidence trends | In development |
| Cells | Inspect Forge Cell health, size, region, pairing, and operation history | In development |
| Customers | Track sample customer records and cell assignments | In development |
| Operations | Follow drill, restore, validation, deployment, and cleanup operations | In development |
| DR reports | Review validation results and recovery confidence evidence | In development |
| Clean room | Track clean-room recovery sessions and attestation status | In development |
| Infrastructure | Discover resource groups and classify Forge resources | In development; simulated in preview |
| Plug-ins | View plug-in health, failures, and audit activity | In development |
| Pipeline | Follow deployment and validation pipeline stages | In development |
| Deployments | Review deployment state and outcomes | In development |
| Manifest templates and designer | Start from templates or draft cell manifests | In development |
| Agents and confirmation queue | Review agent status and approve or reject proposed actions | In development |
| Capability partners and modules | Register provider configuration and resolve enabled modules | In development |
| Configuration | Manage platform settings such as notification preferences | In development |

## Endpoints

| Endpoint | Protocol | Purpose |
| --- | --- | --- |
| `/` | HTTPS | Blazor operations portal |
| `/graphql` | HTTPS | Hot Chocolate GraphQL API |
| `/mcp` | Server-sent events | MCP server for GitHub Copilot and other MCP clients |
| `/ws/events` | WebSocket | Real-time events with late-join replay |
| `/health` | HTTPS | Health probe |
| `/.well-known/forge.json` | HTTPS | Agent and capability discovery |

## Before you sign in

1. Confirm the control plane Container App is healthy in the Azure portal.
2. Confirm Microsoft Entra ID authentication is configured for the deployed environment.
3. Confirm your account has the right role:
   - `authenticated` for read access.
   - `operator` for operational actions.
   - `platform.admin` for configuration, destructive actions, agent enablement, and queue approvals.
4. Confirm the Log Analytics workspace is receiving portal and control-plane logs.

Development mode may run without authentication and with in-memory data. Do not treat development data as evidence.

## Daily triage workflow

1. Open the portal and start on the dashboard.
2. Review alerts, failed operations, degraded plug-ins, and cells with low confidence scores.
3. Open **Operations** and filter for failed or in-progress work.
4. Open **DR reports** for the most recent validation outcomes.
5. Open **Plug-ins** if any validation stage failed during ingest, scan, validate, or recover.
6. Open **Infrastructure** to compare the discovered resource groups with the expected deployment.
7. If the agent queue shows pending confirmations, review the proposed action, impact, and expiry before approving anything.

:::note
Agent surfaces are designed for human confirmation. Treat any scoped-write or destructive proposal as a request for review, not as an automatic instruction.
:::

## What to avoid in preview

- Don't use simulated infrastructure discovery as the only source of truth.
- Don't rely on preview confidence scores as compliance evidence.
- Don't approve destructive agent proposals unless you can independently verify the target, impact, and rollback path.
- Don't paste secrets into portal fields. Store references in Azure Key Vault and use managed identity wherever possible.

## Related

- [Monitoring](/azure-resilience-forge/manual/operate/monitoring/)
- [Troubleshooting](/azure-resilience-forge/manual/operate/troubleshooting/)
- [MCP and agents](/azure-resilience-forge/manual/extend/mcp-and-agents/)
- [Control plane architecture](/azure-resilience-forge/architecture/platform/control-plane/)
