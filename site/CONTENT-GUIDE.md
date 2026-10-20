# Site content guide

This guide applies to every page in the website, the Architecture Center, and the Forge Manual. Follow it for new pages and when porting older material.

## Positioning

Azure Resilience Forge is a **free, open-source community project** for Azure customers. It's a harness and dashboard that proves workloads can be recovered by running isolated recovery drills, measuring actual recovery time and recovery point, checking restores for malware, and keeping signed evidence.

- Forge **complements** Microsoft first-party services: Resiliency in Azure, Azure Backup, Azure Site Recovery, Microsoft Defender for Cloud, and Microsoft Sentinel. It consumes their data and APIs and never claims to replace them.
- Forge is **partner-neutral**. Third-party backup platforms can integrate through a sandboxed plug-in contract.
- Forge is **not an official Microsoft product**. Never imply Microsoft endorsement, support, or ownership.

## Be honest about status

Everything we publish must be true today. Label capabilities with exactly one status:

| Status | Meaning | Markdown | MDX |
|---|---|---|---|
| In development | Code exists in the repository but hasn't been released or validated end to end | Sidebar badge or `(in development)` | `<Badge text="In development" variant="caution" />` |
| Planned | Designed, but not built | Sidebar badge or `(planned)` | `<Badge text="Planned" variant="note" />` |
| Future | An idea on the roadmap | Sidebar badge or `(future)` | `<Badge text="Future" variant="default" />` |

Nothing is "available" or "generally available" until the first release.

Put this aside at the top of any procedure that hasn't been validated end to end:

```md
:::caution[Preview]
This procedure hasn't been validated end to end yet. Commands and parameters may change before the first release.
:::
```

Current implementation status (update this table as the product changes):

| Area | Status | Notes |
|---|---|---|
| Forge Cell infrastructure (Bicep) | In development | Network isolation, deny-by-default NSGs, private endpoints, optional Azure Bastion, firewall-controlled plug-in egress, Key Vault, immutable storage, managed identities, monitoring. Deployed and redeployed idempotently in a test subscription. |
| Validation drill pipeline (PowerShell) | In development | Six stages: deploy, restore, verify integrity, scan, validate, score; with automatic cleanup. Exercised with a mock backup plug-in, not yet with real backups. |
| Control plane (.NET) | In development | Operations portal (Blazor, Fluent UI), GraphQL API, MCP server with 51 tools over stateless Streamable HTTP, WebSocket event hub, on .NET 10. Deployed environments sign in with Microsoft Entra ID. Development mode runs demo mode: in-memory sample scenarios, with every visitor signed in as a demo operator, so don't expose it. Some back ends are simulated: infrastructure discovery, drill workflow results and confidence inputs, and Security Copilot responses. The portal's drill workflow uses an interim confidence formula (RTO 30%, RPO 30%, application pass rate 40%); the PowerShell pipeline uses data 30%, infrastructure 20%, recovery 30%, and security 20%. |
| Microsoft Sentinel content | In development | 16 custom tables, 24 analytics rules, 9 workbooks, 5 playbooks. |
| Plug-in contract and sandbox | In development | Five-station contract and Azure Container Apps sandbox. Vendor adapters are prototypes or stubs. |
| Confidential Ledger and Chaos Studio modules | In development | Bicep modules exist. |
| Clean-room recovery, forensic and analytics cells | In development | Workflows and templates exist; orchestration is partly simulated. |
| Multi-region platform | In development | Secondary hub and Azure Traffic Manager templates and regional failover scripts exist; not validated end to end. Standby cell activation is planned. |
| Configuration drift detection | Planned | Specified, not implemented. |
| Recoverability dashboard | Planned | "Protected but never proven restorable" view. |
| REST API, `forge` CLI, SDKs | Planned | Only MCP, GraphQL, and WebSocket interfaces exist today. |

## Never publish

- Partnership claims of any kind: "launch partner", co-engineering, joint go-to-market, or named partner commitments
- Business cases, revenue, consumption targets, funding programs, sales motions, or internal sponsors
- Microsoft-internal programs, teams, or plans, and any claim of a Microsoft-managed resource provider, first-party service, SLA, or incident-response commitment
- Compliance, certification, or sovereignty claims (FedRAMP, IL levels, and similar)
- People's names, email addresses, aliases, subscription or tenant IDs, real resource IDs, or internal hostnames
- Real customer names. Use Contoso, Fabrikam, or Northwind.
- Internal project process: phase numbers, slices, review gates, plan files, or development tooling
- Unverifiable statistics or superlatives such as "only", "first", "no equivalent", or "best-in-class"

Don't name third-party backup vendors or their products anywhere on the site, not even as examples of platforms that could integrate. Use generic wording such as "third-party backup platforms". Forge is the default brand: describe the portal's brand picker and plug-in catalog entries as samples of what a plug-in publisher could supply. The content gate's private deny-list enforces this.

## Terminology

| Use | Instead of |
|---|---|
| Azure Resilience Forge (first mention), then Forge | ACRF, ARF, BCDR Digital Twin |
| Forge Cell | CELL, cell (in prose), stamp (for a recovery environment) |
| Recovery Twin | AIRE, isolated recovery environment (as a product name) |
| Validation Twin, validation drill | Digital Twin drill, DR drill (as a product name) |
| Forensic Twin, Analytics Twin, Breach Twin | Forensic CELL, Analytics CELL |
| plug-in, plug-in pipeline | plugin, Partner Plugin Pipeline |
| recovery confidence score | DR Confidence Score |
| stations: Ingest, Scan, Forensics, Validate, Recover | INGEST, SCAN, FORENSICS, VALIDATE, RECOVER |
| Deployment Stamps pattern | ASPA |

Use exact Microsoft product names: Resiliency in Azure, Azure Backup, Azure Site Recovery, Microsoft Defender for Cloud, Microsoft Sentinel, Azure Chaos Studio, Azure Confidential Ledger, Azure Key Vault, Azure Container Apps, Microsoft Entra ID, Azure Resource Graph, Azure Bastion, Azure Firewall, Azure Private Link, Microsoft Purview, Microsoft Security Copilot, GitHub Copilot, and Azure Developer CLI (`azd`).

## Voice and style

Follow the [Microsoft Writing Style Guide](https://learn.microsoft.com/style-guide/welcome/):

- Second person ("you"), active voice, present tense. Contractions are fine.
- Sentence-case headings and titles.
- Short sentences and paragraphs. Lead with what the reader needs.
- Spell out an acronym on first use, for example "recovery time objective (RTO)".
- Prefer tables and numbered steps over long prose.

## Files and frontmatter

- Pages live in `site/src/content/docs/<section>/<group>/<slug>.md`. Use kebab-case slugs.
- Use `.md` by default. Use `.mdx` only when you need components such as `CardGrid`, `Steps`, `Tabs`, or `LinkCard`.

```yaml
---
title: Forge Cell lifecycle
description: How Forge Cells are provisioned, used, and torn down. One sentence, 160 characters or fewer.
sidebar:
  order: 2
  badge:
    text: In development
    variant: caution
---
```

## Links

- Internal links are absolute, include the base path, and end with a slash: `/azure-resilience-forge/architecture/foundation/forge-cell-lifecycle/`. The link validator rejects relative links and fails the build on broken links.
- Link to Microsoft documentation with locale-free URLs, such as `https://learn.microsoft.com/azure/backup/backup-overview`.

## Diagrams

- Diagrams are self-contained SVG files in `site/src/assets/diagrams/`. Reference them with a relative Markdown image path and meaningful alt text, then add a caption line:

  ```md
  ![Forge Cell lifecycle from request through provisioning, drill, and teardown](../../../../assets/diagrams/cell-lifecycle-1.svg)

  _Figure: Forge Cell lifecycle._
  ```

- You may edit `<text>` elements to apply this guide. Keep the file well-formed XML: escape `&` as `&amp;`, and don't use HTML named entities such as `&mdash;`. Use the Unicode character instead.
- Don't use a diagram whose core message conflicts with this guide. Describe the architecture in text or a table instead.

## Screenshots

Screenshots of the operations portal live in `site/src/assets/screenshots/`. The content gate can't read images, so every screenshot needs these checks:

1. **Capture from Development mode sample data**, never from an environment with real customer, partner, or tenant data.
2. **Replace sample values, never product labels.** You may replace sample data, such as owner email addresses, backup vendor names, plug-in and module names, and sample deployment-model values, with fictional placeholders (Contoso, Fabrikam, Northwind, Adatum). Never change portal labels, headings, defaults, or behavior to make the product look different than it is.
3. **Scan the visible text.** Save the page's visible text after replacements and run it through the content gate (`Test-ContentGate.ps1 -Path <folder> -AllFiles -ConfigPath .content-gate`).
4. **Review every image visually** for anything the text scan can't see.
5. **Say what the reader is looking at.** Captions note sample data and anything simulated in the preview.

Don't publish screenshots of the **Intelligence** pages (Agents, Memory, Quarantine) or **Capabilities > Partners** until the portal's labels and sample data match this guide.

Capture at 1440 × 900 in the light theme, with the welcome toast dismissed. Use descriptive file names such as `portal-dr-reports.png`.

## MDX pitfalls

- `{`, `}`, and `<` in prose are parsed as code. Wrap them in backticks or escape them.
- Use `{/* comment */}`, not `<!-- comment -->`.
- Import components from `@astrojs/starlight/components`.

## Before you open a pull request

From the repository root:

```powershell
./scripts/Test-ContentGate.ps1   # must return nothing
```

From `site/`:

```powershell
npm run build   # builds the site and validates every internal link
```
