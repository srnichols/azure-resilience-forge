# Changelog

All notable changes to this project are documented in this file. The format follows [Keep a Changelog](https://keepachangelog.com/en/1.1.0/), and the project uses [Semantic Versioning](https://semver.org/).

## [Unreleased]

### Added

- Website, Architecture Center, and Forge Manual in `site/`, built with Astro 7 and Starlight with a Fluent 2 theme. Internal links are validated on every build, and the site is published to GitHub Pages only when the `SITE_PUBLISH` repository variable is `true`.
- Site content guide (`site/CONTENT-GUIDE.md`) covering positioning, status labels, terminology, and what must never be published.
- Repository scaffolding: governance documents, contributor documentation, and issue and pull request templates.
- Content gate (`scripts/Test-ContentGate.ps1`) with tests, and a CI workflow that also runs a gitleaks secret scan.
- Content gate decodes text payloads in base64 data URIs, such as icons embedded in SVG diagrams, and reports their findings with an `(embedded)` suffix. Private deny-list literals prefixed with `~` match anywhere, including inside identifiers.
- Content gate allow-list entries that start with `token:` permit a private-literal match only when it sits entirely inside a named longer token, such as an ASP.NET Core Data Protection API name. The literal on its own is still reported.
- Control plane (`src/control-plane/`): a .NET 10 Blazor operations portal with a GraphQL API, an MCP server (stateless Streamable HTTP) and a WebSocket event hub, with its xUnit, bUnit and Pester tests, a Dockerfile, and Bicep (`src/control-plane/infra/`). It runs in demo mode on in-memory sample data with no Azure resources. The sample backup partners in the catalog, the brand picker, and the demo scenarios are fictional publishers (Litware, Tailspin, Proseware, and Wingtip).
- `CI - .NET` workflow: builds the solution with warnings as errors, runs the tests with coverage, and builds the container image without pushing it.
- Control plane recorded-results feed: an optional, table-limited Log Analytics reader adds validated recorded drill operations, confidence, and scan coverage to the existing portal, GraphQL, and MCP read surfaces. Source labels distinguish demo data, workspace results, and an unconfigured host; workspace failures never become empty results. The Bicep module and control-plane health check are included with focused tests.
- The parameterized deployment path accepts an external workspace for private control planes, and the public Forge Manual now documents recorded-result setup, bounded query settings, source badges, health behavior, failure reasons, rollback, and the fact that the reader does not publish evidence.
- Manual pages now describe the scan modules, stage modules, and restore-provider contract that are in development: the status page, the drill pipeline, the manifest schema (`backupProvider`, `spec.restore`, and scan module entries), the Sentinel columns for module results, the glossary, and the Microsoft tool matrix. They say what has run (recorded answers and one reduced check on a disposable Azure account) and what hasn't (no malware detection verified, no restore provider).

### Fixed

- Site no longer names third-party backup vendors or shows vendor branding. Diagrams use a neutral backup-platform icon, plug-in catalog wording describes publishers rather than partners, and Sentinel reference names are vendor-neutral.
- Icon captions, group labels, and step numbers in the persistent Recovery Twin diagram are visible again.
- The control plane page and the service and tool matrices no longer say that Azure Cosmos DB stores cells, customers, manifests, and drill operations. Only the partner and capability catalog is stored there, and the rest is held in memory. The site description and the README plug-in row no longer describe planned capabilities as present. The validation drill pattern no longer lists a drift score and measured RTO and RPO as score inputs, or cites an out-of-date scoring weight.
