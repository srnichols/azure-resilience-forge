# Azure Resilience Forge

**Prove your recovery before you need it.**

Azure Resilience Forge is a free, open-source harness and dashboard for proving recoverability on Azure. It builds on Microsoft first-party services, including Resiliency in Azure, Azure Backup, Azure Site Recovery, Microsoft Defender for Cloud, and Microsoft Sentinel. It adds the layer those services don't provide on their own: scheduled, isolated recovery drills with measured recovery time and recovery point, malware-checked restores, and signed evidence you can hand to an auditor.

> [!IMPORTANT]
> **Status: pre-MVP, private preview.** Interfaces, templates, and documentation will change without notice. Don't use it for production recovery yet.

> [!NOTE]
> Azure Resilience Forge is a community project. It is **not an official Microsoft product** and isn't supported under any Microsoft standard support program or service. The Azure services it deploys are governed by their own terms, pricing, and SLAs.

## Why

Most organizations back up their workloads. Far fewer can show, on demand, that those backups restore cleanly, within their recovery objectives, without reintroducing malware. Restore testing is manual, expensive, and easy to skip until an incident or an audit makes it urgent.

## What it does

| Capability | Description | Status |
|---|---|---|
| Recoverability dashboard | Shows protected workloads and when each was last proven restorable | Planned for MVP |
| Isolated recovery drills | Restores into an ephemeral, network-isolated **Forge Cell**, runs your smoke tests, measures actual recovery time and recovery point, then tears the cell down | In progress |
| Clean-restore checks | Scans restored data with Microsoft Defender before it's trusted | In progress |
| Drill evidence | Signed drill reports and telemetry in your own Log Analytics or Microsoft Sentinel workspace | In progress |
| Plug-in framework | Sandboxed adapters that third-party backup platforms can publish | Future |

## How it fits with Microsoft services

Azure Resilience Forge complements first-party services rather than replacing them.

| Service | What the service does | What Forge adds |
|---|---|---|
| Resiliency in Azure | BCDR posture and protection management | Drill orchestration, results, and evidence on top of your protection data |
| Azure Backup and Azure Site Recovery | Backup, replication, restore, and test failover | Drives restores and test failovers into isolated drill environments |
| Microsoft Defender for Cloud | Malware and threat detection | Scans restored data during drills |
| Microsoft Sentinel and Log Analytics | Security telemetry and workbooks | Receives drill results, scores, and evidence |
| Azure Chaos Studio | Fault injection | Optional resilience checks on restored workloads |

## Repository layout

| Path | Contents |
|---|---|
| `src/bicep/` | Bicep modules for Forge Cells and drill workflows |
| `src/control-plane/` | .NET control plane: dashboard, APIs, and agent (MCP) tools |
| `src/plugins/` | Plug-in contract and adapters |
| `src/scripts/` | PowerShell automation, including the drill pipeline |
| `src/sentinel/` | Sentinel tables, analytics rules, and workbooks |
| `src/manifests/` | Drill and cell manifest schemas and templates |
| `infra/` | Platform deployment entry points |
| `deploy/` | One-click and Azure Developer CLI deployment experiences |
| `scripts/` | Repository tooling, such as the content gate |
| `tests/` | Pester and .NET tests |
| `site/` | Product website and manual, published to GitHub Pages |
| `docs/` | Contributor documentation |

Source is being imported in stages. The control plane (`src/control-plane/`) and the Bicep module its tests check (`src/bicep/foundation/dev-data-plane/`) are in; the other folders arrive in later stages, so some don't exist yet.

## Getting started

Deployment instructions ship with the MVP: a **Deploy to Azure** button for evaluation and an Azure Developer CLI (`azd`) path for production use. See [deploy/README.md](deploy/README.md) and [docs/release-model.md](docs/release-model.md).

To run the control plane on your machine in demo mode (in-memory sample data, no Azure resources), see [src/control-plane/README.md](src/control-plane/README.md).

## Website and documentation

The product website, the Architecture Center, and the Forge Manual live in [`site/`](site/README.md). To preview them locally, run `npm ci` and then `npm run dev` from that folder.

## Contributing

See [CONTRIBUTING.md](CONTRIBUTING.md). Every change must pass the [content gate](docs/content-policy.md).

## Security

See [SECURITY.md](SECURITY.md). Don't report vulnerabilities in public issues.

## Support

See [SUPPORT.md](SUPPORT.md).

## License

The license will be finalized before public release.

## Trademarks

Microsoft, Azure, and related marks are trademarks of the Microsoft group of companies. Their use in this project doesn't imply endorsement by Microsoft.
