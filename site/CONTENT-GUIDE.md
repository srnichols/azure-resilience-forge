# Site content guide

This guide applies to every page in the website, the Architecture Center, and the Forge Manual. Follow it for new pages and when porting older material.

## Positioning

Azure Resilience Forge is a **free, public, MIT-licensed community project** for Azure customers. It's a harness and dashboard designed to prove workloads can be recovered by running isolated recovery drills, measuring actual recovery time and recovery point, asking Microsoft Defender for Cloud about restored data, and keeping evidence. The source is public, but it is not a generally available production-recovery product.

- Forge **complements** Microsoft first-party services: Resiliency in Azure, Azure Backup, Azure Site Recovery, Microsoft Defender for Cloud, and Microsoft Sentinel. It consumes their data and APIs and never claims to replace them.
- Forge is **partner-neutral**. Third-party backup platforms can integrate through a sandboxed plug-in contract.
- Forge is **not an official Microsoft product**. Never imply Microsoft endorsement, support, or ownership.

## Be honest about status

Everything we publish must be true today. Label capabilities with exactly one status:

| Status | Meaning | Markdown | MDX |
|---|---|---|---|
| Preview | The public repository contains a runnable path. It may be limited to demo mode, require external evidence, or lack end-to-end validation, but the documented surface is usable now. | Sidebar badge or `(preview)` | `<Badge text="Preview" variant="tip" />` |
| In development | The implementation exists in project source, but the complete public path, evidence, or end-to-end validation is incomplete. | Sidebar badge or `(in development)` | `<Badge text="In development" variant="caution" />` |
| Planned | Designed, but not built | Sidebar badge or `(planned)` | `<Badge text="Planned" variant="note" />` |
| Future | An idea on the roadmap | Sidebar badge or `(future)` | `<Badge text="Future" variant="default" />` |

Use **Preview** only when a reader can run or use the documented path from the public
release tree. Use **In development** when the complete path exists only in project
source, is pending public import, or has not been completed and validated end to end.
Preview is not a general-availability or live-recovery claim.

Put this aside at the top of any procedure that hasn't been validated end to end:

```md
:::caution[Preview]
This procedure hasn't been validated end to end yet. Commands and parameters may change before the first release.
:::
```

Current implementation status lives in one place: the [What works today](./src/content/docs/manual/foundations/what-works-today.md) page. Update that page whenever the product changes, and use its status labels here. Don't keep a second copy of the table in this guide.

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

There is one exception for open-source tools that are literal values in the product, such as the open-source tool names that `backupProvider` accepts. Name them only in reference tables, next to the status of the capability. Never name them in positioning copy, and don't imply support, certification, or partnership.

## Terminology

| Use | Instead of |
|---|---|
| Azure Resilience Forge (first mention), then Forge | ACRF, ARF, BCDR Digital Twin |
| Forge Cell on first mention and in product-facing nouns; `the cell` or `cells` where context is unambiguous | CELL (except a literal UI label), stamp (for a recovery environment) |
| Recovery Twin | AIRE, isolated recovery environment (as a product name) |
| Validation Twin, validation drill | Digital Twin drill, DR drill (as a product name) |
| Forensic Twin, Analytics Twin, Breach Twin | Forensic CELL, Analytics CELL |
| plug-in, plug-in pipeline | plugin, Partner Plugin Pipeline |
| recovery confidence score | DR Confidence Score |
| stations: Ingest, Scan, Forensics, Validate, Recover | INGEST, SCAN, FORENSICS, VALIDATE, RECOVER |
| scan module, stage module, restore provider | scan engine, or plug-in (a plug-in is a sandboxed add-on, not one of Forge's own modules) |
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
