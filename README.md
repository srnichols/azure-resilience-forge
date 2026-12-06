# Azure Resilience Forge

**Prove your recovery before you need it.**

**Website and Forge Manual:** [srnichols.github.io/azure-resilience-forge](https://srnichols.github.io/azure-resilience-forge/)

Azure Resilience Forge (Forge for short) is a free tool that helps you find out, before a bad day, whether you can really recover an Azure workload.

It's designed to restore a backup into a temporary, sealed environment in your own Azure subscription, check the restored data and that the application works, time the recovery, and keep the results as evidence. Then a cleanup script removes the environment. It builds on Azure services you may already use, including Resiliency in Azure, Azure Backup, Azure Site Recovery, Microsoft Defender for Cloud, and Microsoft Sentinel, and is meant to add one end-to-end rehearsal across them.

![A backup is restored into a temporary Forge Cell that has no network path to production. In the cell the restore is scanned and tested, recovery time is measured, and a score is produced. The score and a report go to your own workspace, and a cleanup script removes the cell afterwards.](site/src/assets/diagrams/forge-big-picture-1.svg)

> [!IMPORTANT]
> **Status: pre-MVP, shared for early feedback.** Interfaces, templates, and documentation can still change. Don't use it for production recovery yet. The control plane, its Azure Container Apps template, Cosmos adapters, role and tenant boundary, 63-tool/15-domain MCP surface, and scan-profile surfaces are implemented and tested. A real dev control-plane deployment completed its 6/6 read-only smoke checks, but no real backup has been restored end to end and the default drill still uses simulated evidence until a restore provider feeds it measured results. [What works today](site/src/content/docs/manual/foundations/what-works-today.md) has the detail.
>
> The public repository contains the preview source and manual; production-recovery claims remain governed by [docs/release-model.md](docs/release-model.md) and the content gate.

> [!NOTE]
> Azure Resilience Forge is a public, MIT-licensed community project. It is **not an official Microsoft product** and isn't supported under any Microsoft standard support program or service. The Azure services it deploys are governed by their own terms, pricing, and SLAs.

## Why

A backup tells you that you have a copy. It doesn't tell you that the copy restores, how long the restore takes, or whether the data in it is clean. Restore testing is manual, expensive, and easy to skip until an incident or an audit makes it urgent. [Why use Forge](site/src/content/docs/manual/foundations/why-forge.md) goes through the gaps and where Forge fits next to the Azure services above.

## What it does

| Capability | Description | Status |
|---|---|---|
| Recoverability dashboard | Shows each Forge Cell's recorded score, recovery time, and recovery point, with a label that says whether the data is sample data, recorded results, or not configured. It is built and tested offline and not yet validated live. | In development |
| Isolated recovery drills | Restores into an ephemeral, network-isolated **Forge Cell**, runs your smoke tests, measures recovery time and recovery point, then a cleanup script removes the cell. Drills start on demand. | In development |
| Clean-restore checks | Checks restored data for integrity problems and asks Microsoft Defender for Cloud about it before it's trusted | In development |
| Drill evidence | Drill reports, an optional read-only feed of recorded `BCDRValidationResult_CL` rows from an external Log Analytics workspace, and telemetry in your own monitoring environment. The feed does not publish evidence or prove a restore by itself. | In development |
| Plug-in framework | A five-station contract and a sandbox for adapters that third-party backup platforms can publish. No real adapter exists yet. | In development |

## Try it in 10 minutes

You can run the operations portal on your own machine with sample data. You need Git, access to this repository, and the [.NET 10 SDK](https://dotnet.microsoft.com/download/dotnet/10.0) (version 10.0.400 or later). You don't need an Azure subscription.

```shell
git clone https://github.com/srnichols/azure-resilience-forge.git
cd azure-resilience-forge/src/control-plane
dotnet run --project src/Forge.ControlPlane
```

Then open <http://localhost:5000>. The portal opens in demo mode with a sample fleet, and you can switch to a ransomware scenario from the header. Demo mode signs every visitor in as an administrator, so run it only on your own machine. [Try Forge in 10 minutes](site/src/content/docs/manual/get-started/explore-the-portal.md) walks through it, including how to run a simulated drill, which also needs PowerShell 7 or an MCP client such as GitHub Copilot.

## How it fits with Microsoft services

Azure Resilience Forge complements first-party services rather than replacing them. Forge's side of each row is in development or planned.

| Service | What the service does | What Forge adds |
|---|---|---|
| Resiliency in Azure | BCDR posture and protection management, including zone-outage drills | Restore-from-backup drills, with results and evidence, on top of your protection data |
| Azure Backup and Azure Site Recovery | Backup, replication, restore, and test failover | Drives restores and test failovers into isolated drill environments |
| Microsoft Defender for Cloud | Malware and threat detection | Asks Defender about restored data during drills |
| Microsoft Sentinel and Log Analytics | Security telemetry and workbooks | Receives drill results, scores, and evidence |
| Azure Chaos Studio | Fault injection | Optional resilience checks on restored workloads |

## Repository layout

| Path | Contents |
|---|---|
| `src/bicep/` | One Bicep module, `foundation/dev-data-plane/` (a development data tier of Cosmos DB and Storage). The control-plane templates are in `src/control-plane/infra/`. The Forge Cell and drill-workflow templates are not published yet |
| `src/control-plane/` | .NET control plane: dashboard, APIs, and agent (MCP) tools |
| `src/plugins/` | Not published yet: the plug-in contract and the plug-in adapters. The plug-in service, the plug-in health page, and the partner and capability catalog of the control plane are in `src/control-plane/` |
| `src/scripts/` | PowerShell of the drill pipeline: resolvers, orchestrators, plan scripts, four scan modules, the evidence libraries and modules with the evidence pack runner and the stand-alone verifier, the recovery-score engine with its platform collectors, signal readers and trend, the protection-posture libraries with their eight stage modules, and the restore-provider framework with the Azure Backup REST client and the Azure Backup restore providers for VM, disk, files and blob, the data-service restore providers for Azure SQL, SQL Server on a VM, PostgreSQL and MySQL flexible servers, Cosmos DB and AKS, the replication restore providers for an Azure Site Recovery test failover and an Azure Migrate test migration with the Site Recovery client and two `protect` modules, and the drill lifecycle jobs (the dispatcher, the runner, the TTL sweeper and the daily cost job) with their libraries and six stage modules, and the twin fidelity code: the topology reader, the isolated network rules, the twin builder with its Deployment Stack, the guardrails and the drift engine, with nine `deploy` stage modules and a teardown script (not here yet: the drill driver, the stage scripts, the Bicep templates of the lifecycle jobs and of the twin, and the restore providers for hybrid backup) |
| `src/sentinel/` | Not published yet: the Microsoft Sentinel tables, analytics rules, playbooks, and workbooks. The manual's Sentinel content page lists them and says what has been tested |
| `src/manifests/` | A subset of the manifest design: the partial manifest schema and the schemas of module entries, optional sections, descriptors and scenario templates, the scan-module and stage-module descriptors, the scenario templates, the compliance mappings, the protection baseline, the auditor report template, and a Grafana dashboard. The full manifest schema and the Forge Cell manifest templates are not published yet |
| `infra/` | Not published yet: the platform deployment entry points. The control-plane templates are in `src/control-plane/infra/`, and the control-plane installer is in `deploy/` |
| `deploy/` | The parameterized control-plane installer. `Deploy-ControlPlane.ps1` runs a validation and `what-if` preview, and with `-Apply` deploys `src/control-plane/infra/control-plane.bicep` and builds and pushes the container image. `ForgePrivateIdentity.psm1` and `Remove-ForgePrivateIdentity.ps1` set up and remove the Entra application of a Private (non-demo) deployment. A README and an example parameter file are included |
| `scripts/` | Repository tooling, such as the content gate |
| `tests/` | Pester tests and their fixtures. The .NET tests are in `src/control-plane/tests/` |
| `site/` | Product website and manual, published to GitHub Pages |
| `docs/` | Contributor documentation |

The release repository now includes the current control-plane release surface, its tested Bicep template, persistence and authorization code, scan catalog/profile/coverage tools, the stage-module catalog and the five scenario templates with their read-only tools, the scenario picker of the Manifest Designer and the Recoverability page (built and tested offline, not yet validated live), the ScoreV2 opt-in scoring path, and an optional table-limited reader for recorded drill rows. The fixtures needed to reproduce the .NET and Bicep tests are included. Broader CELL, partner, Sentinel and restore-provider imports continue in reviewed stages; partner-specific provider code and internal deployment data are intentionally excluded.

The control plane's demo data remains simulated. A private deployment can opt in to recorded workspace results, but a workspace connection reads existing evidence and does not by itself restore a backup or produce a measured result. See the [recorded-results runbook](docs/runbooks/scan-results-feed.md) and [Forge Manual](site/src/content/docs/manual/operate/recorded-drill-results.md).

## Getting started

For a clean Azure evaluation install, use the parameterized installer in [deploy/README.md](deploy/README.md). It previews before apply, builds the container from this repository, deploys the checked-in control-plane Bicep, and leaves demo ingress sealed unless you provide an IPv4 allow-list. A public **Deploy to Azure** button and the complete `azd` release package remain follow-up release work; see [docs/release-model.md](docs/release-model.md).

To run the control plane on your machine in demo mode (in-memory sample data, no Azure resources), see [src/control-plane/README.md](src/control-plane/README.md).

## Website and documentation

The [published website](https://srnichols.github.io/azure-resilience-forge/) includes the product overview, [Forge Manual](https://srnichols.github.io/azure-resilience-forge/manual/), and [Architecture Center](https://srnichols.github.io/azure-resilience-forge/architecture/). Their source lives in [`site/`](site/README.md). To preview the site locally, run `npm ci` and then `npm run dev` from that folder.

## Contributing

See [CONTRIBUTING.md](CONTRIBUTING.md). Every change must pass the [content gate](docs/content-policy.md).

## Security

See [SECURITY.md](SECURITY.md). Don't report vulnerabilities in public issues.

## Support

See [SUPPORT.md](SUPPORT.md).

## License

Azure Resilience Forge is licensed under the [MIT License](LICENSE). Contributions are accepted under the same license; see [CONTRIBUTING.md](CONTRIBUTING.md). Third-party components keep their own licenses, as described next.

### Third-party components

Forge's dashboard charts use ApexCharts.js, which is free for organizations under $2 million USD in annual revenue, operating budget or funding (counting their parent company and affiliates), and paid at or above that. The portal's **Licenses** page (System, then Licenses; administrators only) says which case applies and links to ApexCharts to upgrade. See [Third-party licenses](site/src/content/docs/manual/reference/third-party-licenses.md). Every other component is listed, with its license, in [THIRD-PARTY-NOTICES.md](THIRD-PARTY-NOTICES.md).

## Trademarks

Microsoft, Azure, and related marks are trademarks of the Microsoft group of companies. Their use in this project doesn't imply endorsement by Microsoft.
