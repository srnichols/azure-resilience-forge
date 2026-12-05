---
title: Manifest schema
description: Understand the preview Forge manifest shape, schema files, templates, and a minimal sanitized example.
sidebar:
  order: 2
  badge:
    text: Preview
    variant: tip
---

The Forge manifest describes the intended shape of a Forge Cell and the policies that drive recovery validation. The public control plane validates saved manifests and their supported `spec.modules` entries. Treat the schema as a preview contract until the first release.

## Primary manifest shape

| Field | Purpose |
| --- | --- |
| `apiVersion` | Manifest API version, such as `bcdr/v1` |
| `kind` | Manifest kind, such as `CellManifest` |
| `metadata` | Name, customer, tier, creation date, version |
| `spec.cell` | Region, secondary region, availability zones, tenancy, recovery mode, size |
| `spec.source` | Production resource group and the backup provider (`backupProvider`) |
| `spec.backupPolicies` | RPO, RTO, targets, schedule, and retention |
| `spec.validation` | Drill schedule, smoke tests, optional chaos experiments |
| `spec.restore` | Optional. The restore provider, its options, and the recovery point to use |
| `spec.health` | Last validation result and recovery confidence dimensions |
| `spec.compliance` | Data residency, classification, and evidence requirements |
| `spec.blastRadius` | Isolation scope and affected customer list |
| `spec.modules` | Optional capability modules enabled for the cell, including [scan modules](#scan-modules-in-the-manifest) |
| `spec.pairing` | Optional multi-region pairing settings |

## Important values

| Setting | Preview values |
| --- | --- |
| Tier | `gold`, `silver`, `bronze` |
| Tenancy | `dedicated`, `shared` |
| Recovery mode | `persistent`, `ephemeral`, `hybrid` |
| Cell size | `standard`, `large`, `xlarge` |
| Validation cadence | `weekly`, `monthly`, `quarterly` |
| Result | `pass`, `fail`, `partial`, `error` |

## Backup provider

`spec.source.backupProvider` says where the backups come from. The restore stage picks its provider from it: an Azure service first, then an open-source tool, then a third-party adapter. The value is one of these:

| Value | Meaning |
| --- | --- |
| `azure-backup`, `azure-site-recovery`, `mars`, `mabs` | Azure services: Azure Backup, Azure Site Recovery, the Azure Recovery Services agent (MARS), and Azure Backup Server (MABS). |
| `azure-sql`, `azure-cosmos-db`, `azure-postgresql`, `azure-mysql` | The built-in backups of an Azure data service, which Azure Backup doesn't hold: the automated backups and the long-term retention of Azure SQL Database and Azure SQL Managed Instance (`azure-sql`), the continuous backup of Azure Cosmos DB (`azure-cosmos-db`), and the built-in backups of Azure Database for PostgreSQL flexible server (`azure-postgresql`) and Azure Database for MySQL flexible server (`azure-mysql`). The [data-service restore providers](/azure-resilience-forge/manual/foundations/drill-pipeline/#data-service-restore-providers) serve them. |
| `restic`, `kopia`, `velero`, `pgbackrest`, `walg` | Open-source tools that write to your own Azure storage. Planned. |
| `partner:<id>` | A third-party adapter. The id is 2 to 63 lowercase letters, digits, and hyphens, and starts with a letter. |

`backupPartner` is deprecated. It still validates, with a warning. When a manifest has both fields, `backupProvider` has to be `partner:` followed by the `backupPartner` value. A `spec.source` that names neither field is rejected.

The manifest also accepts optional `spec.restore`, `spec.validation.integrity`, `spec.validation.functional` (with `testPacks`), `spec.recovery.blueprint`, `spec.evidence`, `spec.schedule`, and `spec.scenario` sections. They're accepted so that a manifest you write today stays valid. The capabilities behind them are in development or planned. The public repository holds their schema, `src/manifests/schema/manifest-extension.schema.json`, and a PowerShell validator, `Test-ManifestExtension` in `src/scripts/dr-pipeline/lib/ManifestExtension.psm1`; both are built and tested offline and not yet validated live. Each added section is closed, so an unknown key is an error and a key that starts with `x-` passes (the validator adds a warning), while the rest of a manifest stays open.

## Scan modules in the manifest

The `spec.modules` map switches the modules of a Forge Cell. An entry for a scan module takes `enabled` and, optionally, `mode` (`gate` or `advisory`), `required`, and `options`. `required: true` is valid only with `mode: gate`. Keys that aren't scan modules pass through untouched. What a scan module returns, its findings and its coverage, is a separate contract.

The public control plane extracts and validates scan entries wherever it reads a saved manifest. It resolves the Forge Cell type defaults, applies `spec.modules` overrides, and rejects entries that break the scan-module rules. The Manifest Designer, GraphQL, and `scan_profile_resolve` MCP tool all use that same resolution path.

The public release doesn't include the PowerShell drill driver; it holds the resolvers, the scan orchestrator, the plan scripts and the scripts of four scan modules, built and tested offline and not yet validated live. In the upstream drill driver, a resolved profile still has to be passed to Stage 4 with `-ScanProfilePath`; manifest resolution in the control plane doesn't execute a scan. See [scan modules](/azure-resilience-forge/manual/foundations/drill-pipeline/#scan-modules).

## Schema and template files

| File | Purpose |
| --- | --- |
| `bcdr-manifest.schema.json` | Preview cell manifest schema |
| `agent-state-manifest.schema.json` | Agent state backup and validation schema |
| `recovery-kit-manifest.schema.json` | Recovery kit schema for 3-2-1+ evidence |
| `recovery-twin-cell.template.yaml` | Recovery Twin template |
| `dt-cell.template.yaml` | Validation Twin template |
| `forensic-cell.template.yaml` | Forensic Twin template |
| `analytics-cell.template.yaml` | Analytics Twin template |
| `agent-state.template.yaml` | Agent state template |
| `recovery-kit.template.yaml` | Recovery kit template |

Some template names are documented as intended assets even where implementation is still evolving.

## Minimal example

```yaml
apiVersion: bcdr/v1
kind: CellManifest

metadata:
  name: contoso-validation-cell
  customer: contoso
  tier: silver
  created: 2026-10-01
  version: 0.1.0

spec:
  cell:
    region: eastus2
    secondaryRegion: westus3
    availabilityZones: 3
    tenancy: dedicated
    recoveryMode: ephemeral
    cellSize: standard

  source:
    production: rg-forge-dev-eastus2
    backupProvider: azure-backup

  backupPolicies:
    - name: standard-validation
      rpo: PT1H
      rto: PT4H
      targets:
        - workload-placeholder
      schedule: weekly
      retentionDays: 30

  validation:
    schedule: weekly
    smokeTests:
      - app-health-endpoint
      - sql-query

  health:
    lastValidation: null
    lastResult: partial
    confidenceScore: 0
    dataHealth: 0
    infraHealth: 0
    recoveryHealth: 0
    securityHealth: 0

  compliance:
    dataResidency: eastus2
    classification: internal

  blastRadius:
    scope: dedicated
    affectedCustomers:
      - contoso
```

For schemas that require a GUID, use placeholder values such as `00000000-0000-0000-0000-000000000000` in examples.

## Validation guidance

1. Validate the manifest against the matching JSON schema.
2. Keep secrets out of manifests. Store secret values in Azure Key Vault.
3. Use placeholder or generic identifiers in examples and test data.
4. Keep module names and recovery modes aligned with the architecture pages.
5. Treat generated manifests as deployment intent; validate infrastructure separately before applying it.

## Author manifests in the portal

The portal has two pages for manifests:

- **Manifest Templates** offers prebuilt starting points: Basic Recovery, Enterprise DR, and Forensic Investigation. Select **Create from template** to start a new manifest for a customer.
- **Manifest Designer** edits a manifest's YAML. Select **Save** first to enable validation and module resolution. The **Scan modules** panel resolves the current Forge Cell type defaults and saved manifest overrides, shows what will run or be skipped, and can produce a YAML snippet without changing the saved manifest.

![The Manifest Templates page showing three templates: Basic Recovery, Enterprise DR, and Forensic Investigation](../../../../assets/screenshots/portal-manifest-templates.png)

_Figure: Manifest templates._

![The Manifest Designer with a customer selector, a manifest name field, a YAML editor, and Validation and Resolved Modules panels](../../../../assets/screenshots/portal-manifest-designer.png)

_Figure: The Manifest Designer before the first save._

## Related

- [Forge cells and twins](/azure-resilience-forge/manual/foundations/forge-cells-and-twins/)
- [Bicep modules](/azure-resilience-forge/manual/reference/bicep-modules/)
- [Data model reference](/azure-resilience-forge/architecture/reference/data-model/)
- [Interfaces reference](/azure-resilience-forge/architecture/reference/interfaces/)
