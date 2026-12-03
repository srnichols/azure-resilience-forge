---
title: Operations portal
description: Tour the public-preview Forge operations portal, including the dashboard, Forge Cells, operations, drill results, and platform pages.
sidebar:
  order: 1
  badge:
    text: Preview
    variant: tip
---

:::caution[Preview]
The operations portal is available to run locally or in demo mode. Screenshots on this page show the sample data that the portal loads in Development mode. Some sample values, such as owner email addresses and backup vendor names, are replaced with fictional placeholders.
:::

The Forge operations portal is the human-facing view of the Forge control plane. Use it to see the state of your Forge Cells, follow drills and other operations, review drill results, and manage the manifests and plug-ins that drills depend on. The portal is a Blazor app hosted with the rest of the control plane on Azure Container Apps.

:::note[Portal labels]
The preview portal still uses some earlier labels: **CELL** for Forge Cell, **DR Confidence** for the recovery confidence score, and **DR Reports & Compliance** for drill results. These labels will be aligned with this manual before the first release.
:::

## Layout

![The Forge operations portal dashboard, showing navigation on the left, a header with the scenario picker, brand picker, search, and help, and summary cards and charts for Forge Cells](../../../../assets/screenshots/portal-dashboard.png)

_Figure: The operations portal dashboard._

The header contains:

| Control | What it does |
| --- | --- |
| **Scenario** | Development mode only. Loads a set of sample data. See [Try Forge in 10 minutes](/azure-resilience-forge/manual/get-started/explore-the-portal/). |
| **Brand** | Switches the portal's visual branding. Forge is the default brand; the other entries are samples of how a plug-in publisher could supply its own branding. In development. |
| **Search** | Opens the command palette, which you can also open with `Ctrl+K`. |
| Theme and **?** | Switch between light and dark themes, and open the help drawer with keyboard shortcuts and a glossary. |

The navigation groups pages by task:

| Group | Pages | Use them to |
| --- | --- | --- |
| Dashboard | Dashboard | See Forge Cell counts, health, and recent alerts |
| Customers | Customers | Track the organizations or business units whose workloads Forge protects |
| Twins & CELLs | CELLs, Operations, Pipeline, DR Reports, Recoverability, Clean Room | Run and follow drills and recovery sessions, and see recorded recoverability |
| Platform | Infrastructure, Plugins, Manifest Templates, Manifest Designer | Manage what drills run against and with |
| Capabilities | Partners, Modules | Review the plug-in catalog |
| Intelligence | Agents, Memory, Quarantine | Agent features (in development; see [MCP and agents](/azure-resilience-forge/manual/extend/mcp-and-agents/)) |
| System | Deployments, Platform Config, Licenses | Review deployments and platform defaults, and upgrade a third-party license |

### Keyboard shortcuts

![The command palette open over the dashboard, listing pages such as Dashboard, Customers, CELLs, Operations, DR Reports, and Clean Room](../../../../assets/screenshots/portal-command-palette.png)

_Figure: The command palette._

| Shortcut | Action |
| --- | --- |
| `Ctrl+K` | Open the command palette to jump to a page or run a command |
| `?` | Open the help drawer |
| `g` then `d` | Go to the dashboard |
| `g` then `c` | Go to Forge Cells |
| `g` then `u` | Go to customers |
| `g` then `o` | Go to operations |
| `g` then `r` | Go to drill reports |
| `g` then `i` | Go to infrastructure |
| `g` then `p` | Go to plug-ins |

## Customers

![The Customers page listing three sample organizations with owner, recovery tier, data residency, deployment model, and onboarding status](../../../../assets/screenshots/portal-customers.png)

_Figure: Customers, with sample data._

A customer is an organization or business unit whose workloads Forge protects. Each customer has an owner in Microsoft Entra ID, a recovery tier, a data residency, and a deployment model, and owns one or more Forge Cells. Select **New Customer** to start the onboarding wizard.

## Forge Cells

![The CELLs page listing Forge Cells by type, region, capacity, recovery confidence, and status, with the details panel open for one cell](../../../../assets/screenshots/portal-cell-detail.png)

_Figure: Forge Cells, with the details panel open._

The **CELLs** page lists every Forge Cell with its type, region, capacity, latest recovery confidence score, status, and plug-in. Select a row to open its details, then select **View operations** to see its history. To learn what each cell type is for, see [Forge Cells and twins](/azure-resilience-forge/manual/foundations/forge-cells-and-twins/).

## Operations

![The Operations page listing drills, cell provisioning, and plug-in restarts with customer, cell, status, duration, and confidence](../../../../assets/screenshots/portal-operations.png)

_Figure: Operations, with sample data._

Every long-running action is an operation: validation drills, scheduled drills, cell provisioning, plug-in restarts, and recovery activations. Filter by type to find failed or in-progress work.

## Pipeline

The **Pipeline** page is a live view of control-plane events, laid out as the five stations: Ingest, Scan, Forensics, Validate, and Recover. Each event is matched to a station by keywords in its name. When an event matches a station, the view marks that station active and the stations before it complete.

:::note
In the preview, the Pipeline view infers progress from event names. A station shown as complete didn't necessarily run. For example, a validation drill's events light up **Validate** and mark **Ingest**, **Scan**, and **Forensics** complete, even though the drill doesn't run those stations. Use **Operations** and **DR Reports** for actual results.
:::

To see the Pipeline view during a drill, see [Your first validation drill](/azure-resilience-forge/manual/recovery/first-validation-drill/#watch-a-drill-in-the-portal).

## Drill results and clean-room sessions

- **DR Reports** shows the recovery confidence trend, results for each drill, attestation records, and a read-only **Scan coverage** action for succeeded drills. The coverage view shows the verdict, security health, module state/fraction, reasons, finding counts, and recommended modules that did not run. A drill with no scan coverage says so explicitly. You can export report results to CSV. The source badge says **Demo data**, **Workspace results**, or **Not configured**. Demo values are simulated; a private deployment can opt in to recorded rows from the `BCDRValidationResult_CL` Log Analytics table without adding a new API or trigger. See [Recorded drill results](/azure-resilience-forge/manual/operate/recorded-drill-results/) and [Monitoring](/azure-resilience-forge/manual/operate/monitoring/#review-drill-results-in-the-portal).
- **Clean Room** lists clean-room recovery sessions with their status and attestation. See [Clean-room recovery](/azure-resilience-forge/manual/recovery/clean-room-recovery/#follow-a-session-in-the-portal).

### Scenario and recoverability previews

**In development.** The Manifest Designer includes a scenario template picker that previews applicability, module changes, conflicts, prerequisites, and cost meters before it offers a snippet. It doesn't change the manifest. The **Recoverability dashboard** and its detail blade show recorded score, score version, overall result, and measured RTO/RPO from the selected source. The public preview release still shows sample data. Both are built and tested offline and not yet validated live.

The source badge remains part of the view. Workspace mode has no fallback to demo workloads, and a read failure is unavailable rather than an empty success. The optional Grafana dashboard is an importable file. Power BI is a link to a report the customer configures; no report is embedded.

## Platform pages

### Infrastructure

![The Infrastructure Discovery page showing capacity per region and Forge resource groups grouped by classification](../../../../assets/screenshots/portal-infrastructure.png)

_Figure: Infrastructure discovery. Simulated in the preview._

**Infrastructure** groups discovered resource groups by classification and shows capacity per region. In the preview, discovery is simulated and doesn't query your subscription.

### Plug-ins, manifests, and the plug-in catalog

- **Plugins** shows plug-in health. See [Plug-ins](/azure-resilience-forge/manual/extend/plug-ins/#monitor-plug-ins-in-the-portal).
- **Manifest Templates** and **Manifest Designer** start and edit drill manifests. The Designer's Scan modules panel resolves the current Forge Cell type, applies the manifest's `spec.modules` overrides, and produces a snippet without changing the manifest automatically. See [Manifest schema](/azure-resilience-forge/manual/reference/manifest-schema/#author-manifests-in-the-portal).
- **Capabilities** lists registered plug-in vendors and the modules they submit for review. See [Plug-ins](/azure-resilience-forge/manual/extend/plug-ins/#plug-in-catalog).

### Deployments and platform configuration

![The Deployment Status page listing control plane, Forge Cell, Sentinel, and landing zone deployments by environment with status, duration, and rollback actions](../../../../assets/screenshots/portal-deployments.png)

_Figure: Deployment status, with sample data._

**Deployments** lists Bicep deployments by environment with their status and duration, and offers **Rollback** for completed deployments. In the preview, this page shows sample data. **Platform Config** holds default time-to-live (TTL) values, budget alert thresholds, and notification settings. See [Cost management](/azure-resilience-forge/manual/operate/cost-management/#set-platform-defaults).

### Licenses

![The Licenses page showing the free Community License, a short guide to which license applies, and buttons to upgrade or read the license terms](../../../../assets/screenshots/portal-licenses.png)

_Figure: The Licenses page. Administrators only._

**Licenses** shows which license the portal's charts library (ApexCharts.js) is used under. The library is free for organizations under $2 million USD and paid at or above that. The page says which case applies, links to ApexCharts to upgrade or read the terms, and explains how to record the license you hold. See [Third-party licenses](/azure-resilience-forge/manual/reference/third-party-licenses/).

## Endpoints

| Endpoint | Protocol | Purpose |
| --- | --- | --- |
| `/` | HTTPS | Operations portal |
| `/graphql` | HTTPS | GraphQL API |
| `/mcp` | MCP over Streamable HTTP | MCP server for GitHub Copilot and other MCP clients |
| `/ws/events` | WebSocket | Real-time events with late-join replay |
| `/health` | HTTPS | Health probe |
| `/.well-known/forge.json` | HTTPS | Endpoint discovery |

## Sign-in and roles

Deployed environments use Microsoft Entra ID. Outside demo mode, a protected page or API call needs a Forge role and must come from the configured tenant; a plain authenticated identity with no Forge role is denied. Changing anything still has a stricter role:

| Role | Allows |
| --- | --- |
| `platform.admin` | Every change, such as starting drills and changing cells, customers, and manifests. Also the administration pages (platform configuration, licenses, capability modules and partners, customer onboarding, the confirmation queue, and quarantine) and agent enablement. |
| `operator` | Read access to every page and to the read-only MCP tools. Operators can't change anything. |
| `Forge.Automation` | The same read access for pipelines and other unattended callers. It's an application role, and it never changes anything. |

:::danger[Never expose demo mode]
In Development mode (`ASPNETCORE_ENVIRONMENT=Development`), the portal runs in demo mode. It skips sign-in, treats every visitor as a demo operator with the `platform.admin` and `operator` roles, and loads in-memory sample data. Use it only on your own machine or a private network. The control plane refuses to start with demo mode on in the Production environment. Demo data isn't evidence.
:::

## Daily triage workflow

1. Start on the dashboard. Review alerts, degraded cells, and low confidence scores.
2. Open **Operations** and filter for failed or in-progress work.
3. Open **DR Reports** for the latest drill results.
4. Open **Plugins** if a drill failed during a plug-in stage.
5. Review pending confirmations before you approve any agent action.

## What to avoid in preview

- Don't treat simulated infrastructure discovery or preview confidence scores as evidence.
- Don't approve a destructive action unless you can independently verify its target, impact, and rollback.
- Don't paste secrets into portal fields. Store them in Azure Key Vault and use managed identities.

## Related

- [Try Forge in 10 minutes](/azure-resilience-forge/manual/get-started/explore-the-portal/)
- [Monitoring](/azure-resilience-forge/manual/operate/monitoring/)
- [MCP and agents](/azure-resilience-forge/manual/extend/mcp-and-agents/)
- [Control plane architecture](/azure-resilience-forge/architecture/platform/control-plane/)
