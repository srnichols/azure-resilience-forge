# Release model

> [!NOTE]
> This document describes the staged MVP release model. The control-plane source and a clean evaluation installer are available here; the full recovery-product release has not happened yet.

## Repositories

| Repository | Purpose |
|---|---|
| Private product staging repository | Primary engineering workspace for plans, live-environment work, partner-sensitive material, and release preparation. It is never mirrored as a whole. |
| `azure-resilience-forge` (this repository) | Partner-neutral product source, infrastructure as code, tests, release automation, website, and manual for each reviewed public release. |
| Deployment starter (future) | A thin GitHub template that contains only parameters and workflows pinned to a release. |

Public content arrives through reviewed import pull requests, one release surface at a time. There is no automatic mirror or sync pipeline. Contributions made here are validated and may be ported into the private engineering tree by a maintainer. Personal deployment identifiers, internal planning material, partner-specific providers, live evidence, and environment-specific credentials are never imported.

## What each release produces

| Artifact | Used by |
|---|---|
| Checked-in control-plane Bicep plus the parameterized installer in `deploy/` | Clean evaluation and private control-plane deployment paths |
| Compiled ARM template (`azuredeploy.json`) and portal wizard (`createUiDefinition.json`) | The future **Deploy to Azure** button |
| Signed control-plane container image in a public registry | Release deployment paths, because ARM templates cannot build images |
| Azure Developer CLI template (this repository at the release tag) | Future `azd init` and `azd up` release path |
| Release notes and upgrade guide | Operators |

The checked-in installer builds the image from the selected release tree and pushes it to the registry created by that deployment. A **Deploy to Azure** link must always point to a release tag, never to `main`.

## Deployment paths

| Path | Audience | How to upgrade |
|---|---|---|
| `deploy/Deploy-ControlPlane.ps1` | Current evaluation and control-plane pilot path | Review the new what-if, rebuild the image, and apply from the selected release tag |
| **Deploy to Azure** button | Future evaluations and pilots | Deploy a newer release |
| `azd up` | Future platform-team path | Run `azd up` again at the new release tag |
| GitHub Actions with Azure Deployment Stacks | Future production and GitOps path | Bump the pinned version, review `what-if`, and apply. Deployment stacks remove resources that a release drops. |

The deployment installer supports an opt-in Private identity bootstrap: it creates or reconciles one operator-owned, marker-bound single-tenant Entra application, Forge app roles, a managed-identity federated credential, operator role assignment, and the narrow Microsoft Graph read permission in the operator's own tenant. It creates no tenant and no client secret. The image is built and pushed before any Entra mutation; a newly created app rolls back if the remaining install fails, while reused apps are retained for convergence. The future portal button does not perform those identity steps. Successful-environment teardown is explicit through `deploy/Remove-ForgePrivateIdentity.ps1`; resource-group deletion does not remove Entra objects.

## Cost-safe defaults

- The default deployment is the control plane only. Recovery cells are created on demand and expire automatically.
- Drills run in a dedicated recovery subscription. Forge never turns on subscription-wide Microsoft Defender plans in a production subscription.

## Usage telemetry

Templates will include an opt-out usage-attribution deployment (`enableTelemetry`, default `true`) that follows the [Azure Verified Modules telemetry specification](https://azure.github.io/Azure-Verified-Modules/spec/SFR3/). It records only that a deployment occurred and carries no configuration or customer data. The README and deployment docs will disclose it and explain how to opt out.

## Versioning

The project uses [Semantic Versioning](https://semver.org/). The `VERSION` file and the release tag must match.
