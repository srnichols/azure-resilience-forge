# Forge Manifest Contract Subset

This public release contains the manifest scan-module contract, the schema of the optional manifest sections that the stage modules add, the stage-module descriptors and the scenario templates used by the Forge control plane. It is intentionally narrower than the full product manifest design.

## Shipped Files

```text
src/manifests/
|-- README.md
|-- catalog/
|   |-- README.md
|   |-- compliance/
|   |   `-- <8 compliance frameworks>.json
|   |-- evidence-templates/
|   |   `-- auditor-report.html
|   |-- posture-baselines/
|   |   `-- forge-protection-baseline.json
|   |-- rollups/
|   |   `-- grafana/
|   |       `-- forge-recoverability.dashboard.json
|   |-- scan-engines/
|   |   `-- <16 scan-module descriptors>.json
|   |-- scenarios/
|   |   |-- README.md
|   |   `-- <5 scenario templates>.json
|   `-- stage-modules/
|       |-- README.md
|       |-- canonical-registry.json
|       `-- <deploy, protect, restore and score>/<stage-module descriptors>.json
`-- schema/
    |-- bcdr-manifest.schema.json
    |-- manifest-extension.schema.json
    |-- posture-baseline.schema.json
    |-- scan-engine-descriptor.schema.json
    |-- scan-module-entry.schema.json
    |-- scenario-template.schema.json
    |-- stage-module-descriptor.schema.json
    `-- stage-module-entry.schema.json
```

There are no recovery-cell templates, provider manifests, agent-state schemas, or partner catalog files in this public release. Thirteen restore providers have a script, the Azure Backup providers, the data-service providers and the replication providers in `src/scripts/dr-pipeline/stage-modules/restore`; the descriptors of the other restore providers (hybrid backup) name scripts that are not here yet. Documentation in this folder must not assume that those future surfaces exist.

## Schemas

| Schema | Responsibility |
| --- | --- |
| [`scan-module-entry.schema.json`](schema/scan-module-entry.schema.json) | Validates one `spec.modules` entry: `enabled`, `mode`, `required`, and module-specific `options`. |
| [`scan-engine-descriptor.schema.json`](schema/scan-engine-descriptor.schema.json) | Validates the identity, status, class, defaults, prerequisites, billing, egress, roles, and documentation metadata of a scan-module descriptor. |
| [`bcdr-manifest.schema.json`](schema/bcdr-manifest.schema.json) | Partially validates only the scan-module block of a BCDR manifest. The full manifest schema is not implemented here. |
| [`manifest-extension.schema.json`](schema/manifest-extension.schema.json) | Validates the optional sections that the stage modules add to a manifest: `spec.source.backupProvider`, `spec.restore`, `spec.validation.integrity`, `.functional` and `.testPacks`, `spec.recovery.blueprint`, `spec.evidence`, `spec.schedule` and `spec.scenario`. Each added section is closed and the rest of a manifest stays open. `Test-ManifestExtension` in `src/scripts/dr-pipeline/lib/ManifestExtension.psm1` is the validator that gives a message for each error. |
| [`stage-module-entry.schema.json`](schema/stage-module-entry.schema.json) | Validates one entry of a stage module in `spec.modules` or in a stage profile; the shape is that of a scan-module entry. |
| [`stage-module-descriptor.schema.json`](schema/stage-module-descriptor.schema.json) | Validates a stage-module descriptor: the scan descriptor plus its stage, class, maturity, native flag, parity tags, reasons, licence, and tool. |
| [`scenario-template.schema.json`](schema/scenario-template.schema.json) | Validates a scenario template: a bounded overlay of module entries per stage for a named recovery or validation purpose. |

## Scan Entries

The supported shape is under `spec.modules`:

```yaml
apiVersion: bcdr/v1
kind: CellManifest
spec:
  cell:
    cellType: recovery-twin-ephemeral
  modules:
    defender-storage-scan:
      enabled: true
      mode: advisory
      required: false
      options:
        maxScanGb: 100
    defender-ti:
      enabled: false
```

Resolution applies the CELL-type defaults first, then the explicit module entries. The control plane returns all validation problems together and refuses an invalid profile rather than silently ignoring it.

Known validation rules:

- `enabled` is required and must be Boolean.
- `mode` is `gate` or `advisory`.
- `required: true` is allowed only with `mode: gate`.
- `classification` and `ai-triage` classes are advisory only.
- Descriptor options use a restricted JSON Schema vocabulary and refuse unknown keys.
- Unknown scan IDs are rejected; unrelated partner or platform module keys pass through.
- Manifest text is parsed as YAML only inside the bounded scan-module validation path. Unsupported YAML aliases, anchors, merge keys, or custom tags are refused.

## Catalog Ownership

[`catalog/scan-engines`](catalog/scan-engines/) is the source of truth for the 16 descriptors. The control plane ships a generated copy because its container build context cannot see the repository-level catalog.

Run the repository-level sync command after changing a descriptor:

```powershell
./scripts/Sync-ScanCatalog.ps1
./scripts/Sync-ScanCatalog.ps1 -Check
```

Do not edit `src/control-plane/src/Forge.ControlPlane/Catalog/scan-engines` directly.

The stage-module descriptors in [`catalog/stage-modules`](catalog/stage-modules/) and the scenario templates in [`catalog/scenarios`](catalog/scenarios/) are the source of truth for their own generated copies in `src/control-plane/src/Forge.ControlPlane/Catalog/`, for the same reason. Run the sync command after changing a descriptor or a template, and never edit a copy by hand:

```powershell
./scripts/Sync-StageCatalog.ps1
./scripts/Sync-StageCatalog.ps1 -Check
```

## Stage Modules and Scenario Templates

A stage module is one step of a drill (`protect`, `deploy`, `restore`, `integrity`, `scan`, `functional`, `score` or `respond`). A descriptor describes what the module is and needs; it does not install a tool, grant an Azure role, call Azure, or prove that a live environment meets a prerequisite. The descriptors name the PowerShell scripts that implement the modules. The PowerShell resolvers that wrote the golden files of the tests (`StageProfile.psm1`, `ScenarioTemplate.psm1` and the plan scripts `Get-StagePlan.ps1`, `Get-ScanPlan.ps1` and `Get-ScenarioPlan.ps1` in `src/scripts/dr-pipeline`) are part of this repository, built and tested offline and not yet validated live; eight module scripts (those of the connect, ingest and egress cost modules and of the restore providers for hybrid backup) are not here yet and arrive group by group, so the C# resolvers in the control plane are the shipped resolvers. A scenario template names the stage modules a recovery or validation purpose turns on or off, and can suggest a schedule frequency or a recovery-point tier. Resolving one against a manifest returns a plan and a diff and never changes the manifest. The [stage-module catalog](catalog/stage-modules/README.md) and the [scenario catalog](catalog/scenarios/README.md) describe the fields.

## Control-Plane Behavior

The control plane uses the descriptors for:

- Manifest `spec.modules` validation
- CELL-type default and override resolution
- MCP catalog/profile tools
- GraphQL catalog/profile fields
- Manifest Designer defaults and snippets
- Demo DR Reports scan-coverage presentation
- Stage and scenario MCP tools and GraphQL fields, the scenario picker of the Manifest Designer, and the Recoverability page

The scan, stage and scenario surfaces do not call Azure and do not mutate manifest or operational state. Other manifest APIs are separate and must be authorized according to the control-plane role policy.

## Validation

```powershell
./scripts/Sync-ScanCatalog.ps1 -Check
./scripts/Sync-StageCatalog.ps1 -Check
Invoke-Pester -Path ./tests/unit/scan-catalog/SyncScanCatalog.Tests.ps1 -Output Detailed
Invoke-Pester -Path ./tests/unit/stage-catalog -Output Detailed
dotnet test AzureResilienceForge.slnx --configuration Release
```

See [`catalog/README.md`](catalog/README.md) for the shipped descriptor matrix and the [scan operator guide](../../docs/runbooks/scan-engine-configuration.md) for supported public workflows.
