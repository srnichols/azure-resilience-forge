# Changelog

All notable changes to this project are documented in this file. The format follows [Keep a Changelog](https://keepachangelog.com/en/1.1.0/), and the project uses [Semantic Versioning](https://semver.org/).

## [Unreleased]

### Added

- Website, Architecture Center, and Forge Manual in `site/`, built with Astro 7 and Starlight with a Fluent 2 theme. Internal links are validated on every build, and the site is published to GitHub Pages only when the `SITE_PUBLISH` repository variable is `true`.
- Site content guide (`site/CONTENT-GUIDE.md`) covering positioning, status labels, terminology, and what must never be published.
- Repository scaffolding: governance documents, contributor documentation, and issue and pull request templates.
- Content gate (`scripts/Test-ContentGate.ps1`) with tests, and a CI workflow that also runs a gitleaks secret scan.
