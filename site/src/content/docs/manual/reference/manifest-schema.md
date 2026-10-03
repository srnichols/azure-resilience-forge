---
title: Manifest schema
description: Understand the preview Forge manifest shape, schema files, templates, and a minimal sanitized example.
sidebar:
  order: 2
  badge:
    text: In development
    variant: caution
---

The Forge manifest describes the intended shape of a Forge Cell and the policies that drive recovery validation. The schema is **in development**. Treat it as a preview contract until the first release.

## Primary manifest shape

| Field | Purpose |
| --- | --- |
| `apiVersion` | Manifest API version, such as `bcdr/v1` |
| `kind` | Manifest kind, such as `CellManifest` |
| `metadata` | Name, customer, tier, creation date, version |
| `spec.cell` | Region, secondary region, availability zones, tenancy, recovery mode, size |
| `spec.source` | Production resource group and backup platform reference |
| `spec.backupPolicies` | RPO, RTO, targets, schedule, and retention |
| `spec.validation` | Drill schedule, smoke tests, optional chaos experiments |
| `spec.health` | Last validation result and recovery confidence dimensions |
| `spec.compliance` | Data residency, classification, and evidence requirements |
| `spec.blastRadius` | Isolation scope and affected customer list |
| `spec.modules` | Optional capability modules enabled for the cell |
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
    backupPartner: contoso-backup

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
- **Manifest Designer** edits a manifest's YAML. Select **Save** first. **Validate** and **Resolve Modules** become available once the manifest is saved. Resolving modules lists the infrastructure modules the manifest depends on.

![The Manifest Templates page showing three templates: Basic Recovery, Enterprise DR, and Forensic Investigation](../../../../assets/screenshots/portal-manifest-templates.png)

_Figure: Manifest templates._

![The Manifest Designer with a customer selector, a manifest name field, a YAML editor, and Validation and Resolved Modules panels](../../../../assets/screenshots/portal-manifest-designer.png)

_Figure: The Manifest Designer before the first save._

## Related

- [Forge cells and twins](/azure-resilience-forge/manual/foundations/forge-cells-and-twins/)
- [Bicep modules](/azure-resilience-forge/manual/reference/bicep-modules/)
- [Data model reference](/azure-resilience-forge/architecture/reference/data-model/)
- [Interfaces reference](/azure-resilience-forge/architecture/reference/interfaces/)
