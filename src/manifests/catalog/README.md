# Scan Module Catalog

This folder contains the public source of truth for the 16 scan modules understood by the control-plane preview. Each module is described by one JSON file in [`scan-engines`](scan-engines/). The PowerShell code that reads the catalog (`Get-ScanCatalog`, `Resolve-ScanProfile`, `Get-ScanCatalogMatrix` and the plan script `Get-ScanPlan.ps1`) is in `src/scripts/dr-pipeline`; it is built and tested offline and not yet validated live.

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

The table is generated from the descriptors by `Get-ScanCatalogMatrix` (`src/scripts/dr-pipeline/lib/ScanProfile.psm1`) and is never edited by hand: `tests/unit/scan/ScanCatalog.Tests.ps1` fails when the block differs from the command's output. To refresh it after a descriptor changes, run the command and paste its output between the two marker comments:

```powershell
Import-Module ./src/scripts/dr-pipeline/lib/ScanProfile.psm1
Get-ScanCatalogMatrix
```

`On, gate` means a high or critical finding can fail the validation gate. `On, gate, required` also fails when coverage is incomplete. `On, advisory` reports without blocking. `Off` does not schedule the module.

<!-- scan-catalog-matrix:begin -->
| Module | Group | Class | Status | Weight | validation-twin | recovery-twin-ephemeral | recovery-twin-persistent | forensic | analytics |
| --- | --- | --- | --- | ---: | --- | --- | --- | --- | --- |
| `backup-threat-verdict` | core-security | malware | in-development | 1 | Off | Off | Off | Off | Off |
| `defender-posture` | core-security | posture | available | 2 | On, advisory | On, advisory | On, advisory | On, advisory | On, advisory |
| `defender-storage-scan` | core-security | malware | in-development | 3 | On, gate | On, gate, required | On, gate, required | On, gate, required | On, gate |
| `defender-ti` | core-security | threat-intel | in-development | 1 | On, advisory | On, advisory | On, advisory | On, advisory | Off |
| `defender-sensitive-data` | data-governance | classification | planned | 1 | Off | Off | Off | Off | Off |
| `defender-sql` | data-governance | vulnerability | planned | 1 | Off | Off | Off | Off | Off |
| `purview` | data-governance | classification | planned | 1 | Off | Off | Off | On, advisory | On, advisory |
| `sql-classification` | data-governance | classification | planned | 1 | Off | Off | Off | Off | Off |
| `egress-observability` | environment-assurance | egress | planned | 1 | Off | Off | Off | Off | Off |
| `isolation-proof` | environment-assurance | isolation | planned | 1 | Off | Off | Off | Off | Off |
| `mdti-premium` | environment-assurance | threat-intel | planned | 1 | Off | Off | Off | Off | Off |
| `ai-content-guard` | advanced-security | ai-safety | planned | 1 | Off | Off | Off | Off | Off |
| `defender-agentless-vm` | advanced-security | vulnerability | planned | 1 | Off | Off | Off | Off | Off |
| `defender-containers` | advanced-security | vulnerability | planned | 1 | Off | Off | Off | Off | Off |
| `guest-av-scan` | advanced-security | malware | planned | 1 | Off | Off | Off | Off | Off |
| `security-copilot` | advanced-security | ai-triage | planned | 0 | Off | Off | Off | Off | Off |
<!-- scan-catalog-matrix:end -->

The defaults: the P1 modules are on, except `backup-threat-verdict`, which stays off in every CELL type until its feature is generally available, and `defender-ti`, which is also off in the analytics CELL type; `defender-posture` and `defender-ti` are advisory; the P2 and P3 modules are off, except `purview`, which is on and advisory in the forensic and analytics CELL types, as the table above shows; and `defender-storage-scan` is required only in the two recovery CELL types and the forensic CELL type.

## Add a module

1. Write `catalog/scan-engines/<id>.json`. The id is lowercase letters, digits and hyphens and equals the file name. Copy a descriptor of the same class and change it; the schema names every required field.
2. Give it a place in the table: `priority`, `group`, `class`, `appliesTo`, `verdictSource` and `weight`, and one default for each of the five CELL types under `defaults.byCellType`. Keep `required: true` for a module that must block a drill and only with `mode: gate`.
3. Fill `prerequisites` (their ids become the reason of `unavailable(<id>)`), `billing`, `egress` (the hosts the module reaches beyond the runner, an empty list when it reaches nothing; a declaration that nothing enforces yet), `identityRoles` (no Owner, User Access Administrator, unconstrained RBAC Administrator or subscription-wide Contributor; `ScanCatalog.Tests.ps1` is stricter and refuses a role named Owner, User Access Administrator, Contributor or Role Based Access Control Administrator at any scope), `docs[]` (the documentation surfaces the module changes) and `retires[]` (terms to remove from the documents when it ships). Put every option in `options.schema` with `additionalProperties: false`, use only the keywords `type`, `enum`, `minimum`, `maximum`, `minLength`, `maxLength`, `pattern`, `items`, `maxItems`, `properties`, `required` and `additionalProperties`, and keep `remediation` at `none`: scan metadata must not promise automatic data mutation or recovery.
4. Add the module to the expected lists in `ScanCatalog.Tests.ps1`, then regenerate the table above with `Get-ScanCatalogMatrix`.
5. When the module ships, set `status`, add `implementation.script` (a plain file name under the engine root) and run `ScanEngineContract.Tests.ps1` over it.

## Profile Resolution

A profile overlays entries on the CELL-type defaults. `Resolve-ScanProfile` is the PowerShell resolver; the control plane has its own C# resolver, and the expectations that the PowerShell resolver writes are the parity fixtures in `tests/scan-parity/fixtures/parity`.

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

Edit `catalog/scan-engines/<module-id>.json`, regenerate the table with `Get-ScanCatalogMatrix`, run `Sync-ScanCatalog.ps1` and `Sync-ScanCatalog.ps1 -Check`, and run the unit tests (`tests/unit/scan`) and the .NET test suite. The steps of [Add a module](#add-a-module) apply to every field that changes.

See the [scan operator guide](../../../docs/runbooks/scan-engine-configuration.md) and the [MCP/interfaces reference](../../../site/src/content/docs/architecture/reference/interfaces.md).
