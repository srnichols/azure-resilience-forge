# Website and manual

The Azure Resilience Forge website: the marketing home page, the Architecture Center, and the Forge Manual. It's built with [Astro](https://astro.build) and [Starlight](https://starlight.astro.build), styled with the Microsoft Fluent 2 palette, and published to GitHub Pages by the [Site workflow](../.github/workflows/site.yml).

**Live site:** [srnichols.github.io/azure-resilience-forge](https://srnichols.github.io/azure-resilience-forge/)

Before you write or port content, read the [content guide](CONTENT-GUIDE.md).

## Stack

| Component | Version | Purpose |
|---|---|---|
| Node.js | 24 LTS (22.12 or later works) | Runtime |
| Astro | 7.4 | Static site framework |
| Starlight | 0.43 | Documentation framework, search (Pagefind), and navigation |
| starlight-sidebar-topics | 0.9 | Separate sidebars for the Manual and the Architecture Center |
| starlight-links-validator | 0.27 | Fails the build on broken internal links |
| starlight-image-zoom | 0.16 | Zoom for architecture diagrams |
| TypeScript | 6.0 | Type checking with `astro check` |

Dependabot proposes updates weekly.

## Work on the site

From this folder:

| Task | Command |
|---|---|
| Install dependencies | `npm ci` |
| Start the dev server | `npm run dev` |
| Type-check | `npm run check` |
| Build and validate links | `npm run build` |
| Preview the build | `npm run preview` |

The site is served under the `/azure-resilience-forge/` base path. To host it elsewhere, set the `SITE_URL` and `SITE_BASE` environment variables at build time, and update the base path in internal links.

The lockfile is registry-neutral: [`.npmrc`](.npmrc) sets `omit-lockfile-registry-resolved=true`, so `package-lock.json` pins exact versions and integrity hashes without recording registry URLs. Each environment installs from its own configured registry, whether that's public npm in CI and Dependabot or a corporate proxy on your machine. The content gate fails the build if an internal package feed URL appears in the repository.

## Structure

| Path | Contents |
|---|---|
| `src/content/docs/index.mdx` | Home page |
| `src/content/docs/manual/` | Forge Manual |
| `src/content/docs/architecture/` | Architecture Center |
| `src/assets/diagrams/` | Self-contained architecture diagrams (SVG) |
| `src/components/` | Header and footer overrides |
| `src/styles/fluent-theme.css` | Fluent 2 theme |
| `astro.config.mjs` | Site, sidebar, and plug-in configuration |

## Publishing

Every pull request builds the site and validates internal links. A push to `main` that changes `site/` or the Site workflow builds the static output again and, when the `SITE_PUBLISH` repository variable is `true`, publishes that output to the `gh-pages` branch. GitHub Pages is configured to serve the root of that branch.

If `SITE_PUBLISH` is removed or changed from `true`, the publish step is skipped and the existing [live Pages site](https://srnichols.github.io/azure-resilience-forge/) remains unchanged.

## Diagrams and icons

Architecture diagrams use the Azure architecture icons, which Microsoft permits in architecture diagrams and documentation. Don't use Microsoft logos in the site's design.
