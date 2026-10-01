# Release model

> [!NOTE]
> This document describes the target model for the MVP. Nothing below has been released yet.

## Repositories

| Repository | Purpose |
|---|---|
| `azure-resilience-forge` (this repository) | Product source, infrastructure as code, tests, release automation, website, and manual |
| Deployment starter (future) | A thin GitHub template that contains only parameters and workflows pinned to a release. It will be created once versioned releases exist. |

All development happens in this repository. There's no mirror or sync pipeline.

## What each release produces

| Artifact | Used by |
|---|---|
| Compiled ARM template (`azuredeploy.json`) and portal wizard (`createUiDefinition.json`) | The **Deploy to Azure** button |
| Signed control-plane container image in a public registry | All deployment paths, because ARM templates can't build images |
| Azure Developer CLI template (this repository at the release tag) | `azd init` and `azd up` |
| Release notes and upgrade guide | Operators |

**Deploy to Azure** links always point to a release tag, never to `main`.

## Deployment paths

| Path | Audience | How to upgrade |
|---|---|---|
| **Deploy to Azure** button | Evaluations and pilots | Deploy a newer release |
| `azd up` | Platform teams | Run `azd up` again at the new release tag |
| GitHub Actions with Azure Deployment Stacks | Production and GitOps | Bump the pinned version, review `what-if`, and apply. Deployment stacks remove resources that a release drops. |

The portal button can't reliably create Microsoft Entra app registrations, so identity setup runs as an `azd` hook or a post-deployment script.

## Cost-safe defaults

- The default deployment is the control plane only. Recovery cells are created on demand and expire automatically.
- Drills run in a dedicated recovery subscription. Forge never turns on subscription-wide Microsoft Defender plans in a production subscription.

## Usage telemetry

Templates will include an opt-out usage-attribution deployment (`enableTelemetry`, default `true`) that follows the [Azure Verified Modules telemetry specification](https://azure.github.io/Azure-Verified-Modules/spec/SFR3/). It records only that a deployment occurred and carries no configuration or customer data. The README and deployment docs will disclose it and explain how to opt out.

## Versioning

The project uses [Semantic Versioning](https://semver.org/). The `VERSION` file and the release tag must match.
