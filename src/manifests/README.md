# Forge Manifest Contract Subset

This public release contains the manifest scan-module contract used by the Forge control plane. It is intentionally narrower than the full product manifest design.

## Shipped Files

```text
src/manifests/
|-- README.md
|-- catalog/
|   |-- README.md
|   `-- scan-engines/
|       `-- <16 scan-module descriptors>.json
`-- schema/
    |-- bcdr-manifest.schema.json
    |-- scan-engine-descriptor.schema.json
    `-- scan-module-entry.schema.json
```

There are no recovery-cell templates, provider manifests, agent-state schemas, restore scripts, or partner catalog files in this public release. Documentation in this folder must not assume that those future surfaces exist.

## Schemas

| Schema | Responsibility |
| --- | --- |
| [`scan-module-entry.schema.json`](schema/scan-module-entry.schema.json) | Validates one `spec.modules` entry: `enabled`, `mode`, `required`, and module-specific `options`. |
| [`scan-engine-descriptor.schema.json`](schema/scan-engine-descriptor.schema.json) | Validates the identity, status, class, defaults, prerequisites, billing, egress, roles, and documentation metadata of a scan-module descriptor. |
| [`bcdr-manifest.schema.json`](schema/bcdr-manifest.schema.json) | Partially validates only the scan-module block of a BCDR manifest. The full manifest schema is not implemented here. |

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

## Control-Plane Behavior

The control plane uses the descriptors for:

- Manifest `spec.modules` validation
- CELL-type default and override resolution
- MCP catalog/profile tools
- GraphQL catalog/profile fields
- Manifest Designer defaults and snippets
- Demo DR Reports scan-coverage presentation

The scan surfaces do not call Azure and do not mutate manifest or operational state. Other manifest APIs are separate and must be authorized according to the control-plane role policy.

## Validation

```powershell
./scripts/Sync-ScanCatalog.ps1 -Check
Invoke-Pester -Path ./tests/unit/scan-catalog/SyncScanCatalog.Tests.ps1 -Output Detailed
dotnet test AzureResilienceForge.slnx --configuration Release
```

See [`catalog/README.md`](catalog/README.md) for the shipped descriptor matrix and the [scan operator guide](../../docs/runbooks/scan-engine-configuration.md) for supported public workflows.
