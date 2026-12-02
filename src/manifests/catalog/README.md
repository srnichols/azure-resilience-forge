# Scan Module Catalog

This folder contains the public source of truth for the 16 scan modules understood by the control-plane preview. Each module is described by one JSON file in [`scan-engines`](scan-engines/).

The catalog is metadata. It does not install a partner engine, grant Azure roles, call a scanner, or prove that a live environment meets a prerequisite.

The stage modules of the other stages of a drill are described in [`stage-modules`](stage-modules/README.md) and the scenario templates that overlay them in [`scenarios`](scenarios/README.md). [`rollups/grafana`](rollups/grafana/) holds an importable Grafana dashboard that reads the recorded validation table: pick the Azure Monitor data source on import and replace the `FORGE_WORKSPACE_RESOURCE_ID` placeholder with the resource ID of your Log Analytics workspace.

## Contracts

- [`../schema/scan-engine-descriptor.schema.json`](../schema/scan-engine-descriptor.schema.json) validates each descriptor.
- [`../schema/scan-module-entry.schema.json`](../schema/scan-module-entry.schema.json) validates profile overrides.
- [`../schema/bcdr-manifest.schema.json`](../schema/bcdr-manifest.schema.json) validates only the scan-module subset of a manifest.
- [`../../control-plane/src/Forge.ControlPlane/Catalog/scan-engines`](../../control-plane/src/Forge.ControlPlane/Catalog/scan-engines/) is a generated copy used by the application image.

Every descriptor ID must match its file name. `defaults.byCellType` is the only source of CELL-type defaults. A `classification` or `ai-triage` module is advisory-only and can never be required.

## Descriptor Status

| Status | Metadata contract | Runtime claim |
| --- | --- | --- |
| `available` | A descriptor names an implementation. | No live-tenant readiness claim. |
| `in-development` | Implementation metadata exists but is not treated as a complete public engine release. | No live detection or integration proof. |
| `planned` | No implementation script is named. | An enabled entry resolves to `not-implemented`. |

## CELL-Type Defaults

`On, gate` means a high or critical finding can fail the validation gate. `On, gate, required` also fails when coverage is incomplete. `On, advisory` reports without blocking. `Off` does not schedule the module.

| Module | Class | Status | Weight | validation-twin | recovery-twin-ephemeral | recovery-twin-persistent | forensic | analytics |
| --- | --- | --- | ---: | --- | --- | --- | --- | --- |
| `backup-threat-verdict` | malware | in-development | 1 | Off | Off | Off | Off | Off |
| `defender-posture` | posture | available | 2 | On, advisory | On, advisory | On, advisory | On, advisory | On, advisory |
| `defender-storage-scan` | malware | in-development | 3 | On, gate | On, gate, required | On, gate, required | On, gate, required | On, gate |
| `defender-ti` | threat-intel | in-development | 1 | On, advisory | On, advisory | On, advisory | On, advisory | Off |
| `defender-sensitive-data` | classification | planned | 1 | Off | Off | Off | Off | Off |
| `defender-sql` | vulnerability | planned | 1 | Off | Off | Off | Off | Off |
| `purview` | classification | planned | 1 | Off | Off | Off | On, advisory | On, advisory |
| `sql-classification` | classification | planned | 1 | Off | Off | Off | Off | Off |
| `egress-observability` | egress | planned | 1 | Off | Off | Off | Off | Off |
| `isolation-proof` | isolation | planned | 1 | Off | Off | Off | Off | Off |
| `mdti-premium` | threat-intel | planned | 1 | Off | Off | Off | Off | Off |
| `ai-content-guard` | ai-safety | planned | 1 | Off | Off | Off | Off | Off |
| `defender-agentless-vm` | vulnerability | planned | 1 | Off | Off | Off | Off | Off |
| `defender-containers` | vulnerability | planned | 1 | Off | Off | Off | Off | Off |
| `guest-av-scan` | malware | planned | 1 | Off | Off | Off | Off | Off |
| `security-copilot` | ai-triage | planned | 0 | Off | Off | Off | Off | Off |

## Profile Resolution

A profile overlays entries on the CELL-type defaults.

```json
{
  "defender-storage-scan": {
    "enabled": true,
    "mode": "advisory",
    "required": false,
    "options": {
      "maxScanGb": 100
    }
  },
  "defender-ti": {
    "enabled": false
  }
}
```

Rules enforced by the control plane:

- `enabled` must be Boolean.
- `mode` must be `gate` or `advisory`.
- `required: true` requires `mode: gate`.
- `classification` and `ai-triage` modules are advisory-only.
- Options are validated against the descriptor's restricted schema.
- A disabled entry keeps only the shape check; stale option values are not evaluated for a disabled module.
- An unknown scan ID is rejected. A key with no scan fields passes through as a non-scan module entry.
- Entries are resolved deterministically by ordinal module ID.

The result includes `enabled`, `mode`, `required`, `options`, `source`, `willRun`, and an optional `skipReason` for every catalog module. `willRun` reflects only the resolved profile plus the presence of descriptor implementation metadata; it is not a live readiness check.

## Documentation Surfaces

The `docs` array uses stable public IDs. These IDs are returned by MCP and GraphQL and displayed in the portal; they do not expose private planning artifacts.

| ID | Public surface |
| --- | --- |
| `S01` | Control-plane architecture and capability overview |
| `S04` | Operator runbooks |
| `S05` | MCP and agent interface reference |
| `S06` | GraphQL and interface reference |
| `S07` | Operations portal guide |
| `S10` | Identity and authorization guide |
| `S12` | Scan catalog and profile operator guide |
| `S13` | Partner and plug-in catalog boundary |

## Generated Copy

The repository sync command copies files under [`scan-engines`](scan-engines/) into the control-plane project. The application then reads the already-generated project content once at startup. Synchronize the copy from the repository root:

```powershell
./scripts/Sync-ScanCatalog.ps1
./scripts/Sync-ScanCatalog.ps1 -Check
```

The sync command:

- compares and copies byte for byte;
- creates a missing destination folder;
- removes descriptors that no longer exist at the source;
- writes nothing with `-Check` and exits 1 on drift;
- leaves non-JSON files alone.

## Change a Descriptor

1. Edit or add `scan-engines/<module-id>.json`.
2. Validate the descriptor shape and all five CELL-type defaults.
3. Keep `options.schema.additionalProperties` at `false` and use the restricted schema vocabulary implemented by the control plane.
4. Keep `remediation` at `none`; scan metadata must not promise automatic data mutation or recovery.
5. Set `status`, implementation metadata, prerequisites, egress, identity roles, billing, and documentation surfaces conservatively.
6. Run `Sync-ScanCatalog.ps1`, `Sync-ScanCatalog.ps1 -Check`, and the .NET test suite.

See the [scan operator guide](../../../docs/runbooks/scan-engine-configuration.md) and the [MCP/interfaces reference](../../../site/src/content/docs/architecture/reference/interfaces.md).
