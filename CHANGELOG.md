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

### Fixed

- Site no longer names third-party backup vendors or shows vendor branding. Diagrams use a neutral backup-platform icon, plug-in catalog wording describes publishers rather than partners, and Sentinel reference names are vendor-neutral.
- Icon captions, group labels, and step numbers in the persistent Recovery Twin diagram are visible again.
