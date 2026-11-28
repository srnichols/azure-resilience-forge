---
title: MCP and agents
description: Connect MCP clients to the public-preview Forge MCP server and understand the agent model, confirmation queue, and kill switch.
sidebar:
  order: 2
  badge:
    text: Preview
    variant: tip
---

:::caution[Preview]
This procedure hasn't been validated end to end yet. Commands and parameters may change before the first release.
:::

The Forge control plane exposes an MCP server at `/mcp` so GitHub Copilot and other MCP clients can inspect and operate Forge through a governed tool surface. The MCP server is in **public preview**; live authorization and end-to-end operator workflows remain release gates. The broader agent layer is partly implemented and partly planned.

Forge also exposes GraphQL at `/graphql`, WebSocket events at `/ws/events`, and discovery at `/.well-known/forge.json`.

## MCP surface

The MCP server currently registers **55 tools in 12 domains**. The count comes from the source and the live `platform_capabilities` response; it is not inferred from the manual.

| Domain | Tools | Example purpose |
| --- | ---: | --- |
| `cell` | 8 | Create, inspect, assign, delete, and check Forge Cells |
| `customer` | 5 | Manage customer records used by the control plane |
| `dr` | 6 | Trigger validation, inspect confidence, history, and scan coverage |
| `plugin` | 4 | Check plug-in health, restart sandboxed plug-ins, and read audit records |
| `infra` | 3 | Discover and classify Azure resources |
| `manifest` | 3 | Get, validate, and compare cell manifests |
| `recovery` | 3 | Activate, inspect, and attest clean-room recovery |
| `platform` | 3 | Check platform health, status, and capabilities |
| `catalog` | 10 | Manage capability publishers and modules |
| `scan` | 3 | List scan modules, inspect a module, and resolve a scan profile |
| `forensics` | 1 | Support forensic investigation actions |
| `workflow` | 6 | Run composite onboarding, drill, incident, health, drift, and plug-in workflows |

The scan additions are `scan_module_list`, `scan_module_get`, `scan_profile_resolve`, and `dr_scan_coverage`. They are read-only: the catalog comes from checked-in descriptors, a profile is resolved in memory, and scan coverage is read from a succeeded drill operation. They do not call Azure or mutate control-plane state.

Workflow tools include `workflow_full_onboarding`, `workflow_dr_drill`, `workflow_incident_response`, `workflow_health_audit`, `workflow_drift_remediation`, and `workflow_plugin_rollout`.

Lists are paged, errors start with a stable code, and optional arguments have defaults. See [Tool conventions](/azure-resilience-forge/architecture/reference/interfaces/#tool-conventions) for the details.

## Connect an MCP client

The MCP server uses the stateless Streamable HTTP transport. It keeps no client sessions, so any control-plane replica can serve any request.

1. Deploy the control plane and confirm `/health` returns success.
2. Register the client application in Microsoft Entra ID.
3. Grant the client only the roles it needs.
4. Configure the MCP client to use the control plane's `/mcp` endpoint.
5. Configure Entra ID bearer-token authentication for the endpoint.
6. Read `/.well-known/forge.json` to discover the endpoints, then call the `platform_capabilities` tool for the tool catalog.
7. Start with read-only tools before enabling any write-capable workflows.

Example client configuration for Visual Studio Code:

```json
{
  "servers": {
    "forge": {
      "type": "http",
      "url": "https://forge.contoso.example/mcp",
      "headers": {
        "Authorization": "Bearer ${input:forgeToken}"
      }
    }
  },
  "inputs": [
    {
      "id": "forgeToken",
      "type": "promptString",
      "description": "Microsoft Entra ID access token for the Forge control plane",
      "password": true
    }
  ]
}
```

Don't store bearer tokens in source control. Use your client's secure input or secret store.

To try the tools without Azure, run the control plane locally in Development mode and use `https://localhost:5001/mcp` without the `headers` and `inputs` blocks. See [Try Forge in 10 minutes](/azure-resilience-forge/manual/get-started/explore-the-portal/).

### Workflow tool arguments

Set every required argument. Leave an optional argument out to use its default. For example, `workflow_dr_drill` requires `cellId`, `region`, and `customerId`. It also takes an optional `testProfile`, which is `full` unless you set it to `smoke`, `chaos`, or `minimal`. Don't send `null` for an optional argument: the call is refused and the error names the argument.

## Tool safety

| Tool class | Expected control |
| --- | --- |
| Read-mostly | Allowed for operators with read access |
| Scoped write | Requires explicit role and audit logging |
| Destructive | Requires human confirmation and strong review |
| Workflow | Treat as multi-step operations; inspect prerequisites and impact |

The MCP server is the boundary. Agents shouldn't call internal service classes directly.

Read-only tools run for the `operator`, `platform.admin`, and `Forge.Automation` roles. Tools that change state, and every workflow except `workflow_health_audit`, need `platform.admin`. A caller without the role gets an authorization error instead of a tool result.

## Agent model

Forge distinguishes two agent types:

| Type | Status | Behavior |
| --- | --- | --- |
| Operator agents | Planned and in development | Human-in-the-loop assistants that read state, summarize, and propose actions |
| Autonomous agents | Planned | Scheduled or event-driven agents with strict capability allow-lists |

Autonomous agents must have:

1. A named human owner.
2. A documented kill switch.
3. A rate limit.
4. A confirmation queue for scoped-write proposals.
5. Immutable audit logging for tool calls and decisions.

:::note
Agents are not a replacement for operator judgment. Use them to summarize, triage, and propose. Keep humans in the loop for destructive changes.
:::

## Confirmation queue

The confirmation queue is intended for agent proposals that need review. An operator should see:

- Agent name.
- Proposed action.
- Target.
- Impact.
- Rationale.
- Age and expiry time.
- Approve or reject action.

Expired proposals should be treated as rejected. Rejected proposals should include a reason so the agent can avoid repeating the same request.

## Kill switch

Every autonomous agent must be disabled quickly if it behaves unexpectedly.

Use the portal's agent detail page when available, or the control-plane administrative path defined by your deployment. Disabling an agent should stop new invocations while allowing already-running work to complete or fail safely.

:::note[In the portal]
The preview portal's **Intelligence** group (Agents, Memory, and Quarantine) shows a sample agent registry with kill switches, a confirmation queue, and a live activity feed. Agents don't run in the preview; these pages show sample records only.
:::

## Related

- [Operations portal](/azure-resilience-forge/manual/operate/operations-portal/)
- [Plug-ins](/azure-resilience-forge/manual/extend/plug-ins/)
- [Control plane architecture](/azure-resilience-forge/architecture/platform/control-plane/)
- [Interfaces reference](/azure-resilience-forge/architecture/reference/interfaces/)
