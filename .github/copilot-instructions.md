# Copilot instructions: Azure Resilience Forge

## Product context

Azure Resilience Forge is a free, open-source harness and dashboard that proves recoverability on Azure. It runs isolated recovery drills (restore, scan, validate, measure recovery time and recovery point, record evidence, tear down) on top of Microsoft first-party services: Resiliency in Azure, Azure Backup, Azure Site Recovery, Microsoft Defender for Cloud, and Microsoft Sentinel.

Product principles:

- **Complement first-party services; never duplicate them.** Consume their data and APIs, and add drill orchestration, results, and evidence.
- **Everything we report must be real.** Never present simulated or sample data as measured results. Label demo data explicitly.
- **Free to use.** Customers pay only for the Azure resources they deploy, so defaults must be low cost and time-bound.
- **Partner-neutral.** Third-party backup platforms integrate through the sandboxed plug-in contract.

## Repository layout

| Path | Contents |
|---|---|
| `src/bicep/` | One Bicep module, `foundation/dev-data-plane/` (a development data tier of Cosmos DB and Storage). The control-plane templates are in `src/control-plane/infra/`. The Forge Cell and drill-workflow templates are not published yet |
| `src/control-plane/` | .NET control plane: dashboard, APIs, and MCP tools |
| `src/plugins/` | Plug-in contract and adapters |
| `src/scripts/` | PowerShell of the drill pipeline: resolvers, orchestrators, plan scripts, four scan modules, the evidence libraries and modules with the evidence pack runner and the stand-alone verifier, the recovery-score engine with its platform collectors, signal readers and trend, the protection-posture libraries with their eight stage modules, and the restore-provider framework with the Azure Backup REST client and the Azure Backup restore providers for VM, disk, files and blob (not here yet: the drill driver, the stage scripts and the other restore providers) |
| `src/sentinel/` | Sentinel tables, analytics rules, and workbooks |
| `src/manifests/` | Manifest schemas and templates |
| `infra/` | Platform deployment entry points |
| `deploy/` | One-click and `azd` deployment experiences |
| `scripts/` | Repository tooling, such as the content gate |
| `tests/` | Pester and .NET tests |
| `site/` | Website and manual (GitHub Pages) |
| `docs/` | Contributor documentation |

## Non-negotiables

- **Content policy.** Never commit secrets, corporate email addresses, subscription or tenant IDs, private hostnames, customer names, partner-confidential material, or Office and PDF documents. Use placeholders such as `00000000-0000-0000-0000-000000000000` and `contoso.com`. Run `./scripts/Test-ContentGate.ps1` before committing. See `docs/content-policy.md`.
- **Bicep.** `@description` on every parameter, `@secure()` for secrets, parameterized names, locations, and SKUs, `uniqueString()` for globally unique names, recent API versions, and `parent` for child resources. Run `what-if` before any deployment.
- **Recovery safety.** Backup and evidence storage is immutable (WORM). Recovery cells are network-isolated, deny inbound and outbound traffic by default, and tear down automatically on a time limit.
- **PowerShell.** PowerShell 7.2 or later, `[CmdletBinding()]`, `$ErrorActionPreference = 'Stop'`, no `Write-Host` in reusable functions, no empty `catch` blocks, zero PSScriptAnalyzer errors, and Pester tests for new scripts.
- **.NET.** Async I/O throughout (no `.Result` or `.Wait()`), ProblemDetails for API errors, `DefaultAzureCredential` with managed identity, and no secrets in configuration files.
- **Identity.** Managed identities for workloads and OpenID Connect federation in CI/CD. No client secrets.

## Commits

Use Conventional Commits, keep pull requests small and focused, and squash merge.
