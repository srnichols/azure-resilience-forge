# Stage-Module Catalog

This folder is the source of truth for the stage modules of a DR validation drill other than the scan modules. One JSON descriptor describes one module that can run in a stage: what it is, which stage and class it belongs to, what it needs, what it costs and which Azure roles it asks for.

The catalog is metadata. It does not install a tool, grant an Azure role, call Azure, or prove that a live environment meets a prerequisite. The scan modules (stage `scan`) stay in [`../scan-engines`](../scan-engines/) and are described in [`../README.md`](../README.md).

## Layout

| Path | What it holds |
| --- | --- |
| `<stage>/<id>.json` | One descriptor. The folder is the module's `stage` and the file name is its `id`: a descriptor whose `stage` is `restore` and whose `id` is `my-module` lives at `restore/my-module.json`. |
| [`canonical-registry.json`](canonical-registry.json) | The canonical measurement names, each with its unit and an `informational` flag, and the canonical `unavailable` reasons that a module result may carry. |

The stages are `protect`, `deploy`, `restore`, `integrity`, `scan`, `functional`, `score` and `respond`. This release holds descriptors for `protect`, `deploy`, `restore` and `score`; the schema already allows the other stages, and a [scenario template](../scenarios/README.md) may name modules of them that the catalog does not hold yet.

## Contracts

- [`../../schema/stage-module-descriptor.schema.json`](../../schema/stage-module-descriptor.schema.json) validates each descriptor.
- [`../../schema/stage-module-entry.schema.json`](../../schema/stage-module-entry.schema.json) validates an entry of a stage module in `spec.modules` or in a stage profile; its shape is that of a scan-module entry.
- [`../../../control-plane/src/Forge.ControlPlane/Catalog/stage-modules`](../../../control-plane/src/Forge.ControlPlane/Catalog/stage-modules/) is a generated copy used by the application image.

## Descriptor Fields

A descriptor is the scan descriptor with `tier` in place of `priority` and with `stage`, `class`, `maturity`, `native`, `parity`, `reasons`, `licence` and `tool` added.

| Field | Required | Meaning |
| --- | --- | --- |
| `id`, `displayName` | yes | The identifier (lower case, digits and dashes; equal to the file name) and the name the portal shows. |
| `tier` | yes | The build-order tier, `P1` to `P4`. |
| `group` | yes | The group of modules that the module belongs to; the schema lists the names. |
| `status` | yes | `planned`, `spiked`, `in-development`, `available` or `deprecated`, as in the scan catalog (see [Descriptor Status](../README.md#descriptor-status)). |
| `stage`, `class` | yes | The stage the module runs in and its class. The scan classes belong to stage `scan` and the other classes to every other stage. A module that runs outside a drill stage (a scheduler, a sweeper, a notifier, a queue, an operator tool) keeps the nearest stage: `protect` before a drill and `score` after it. |
| `maturity` | yes | `ga`, `preview`, `oss` or `planned`. It describes the Azure feature or the tool that the module uses, not the module itself. |
| `native` | yes | `true` for a module that Forge runs on Azure services, `false` for an open-source or partner module. |
| `appliesTo`, `verdictSource`, `weight` | yes | The data shapes the module inspects, where its verdict comes from, and its weight in the coverage-aware score (`0` takes it out of the score). |
| `prerequisites` | yes | What must hold before the module can run. The `id` of a prerequisite becomes the reason of `unavailable(<id>)` when its check fails; a `kind` is `defender-plan`, `policy`, `rbac`, `region`, `license`, `customer-config`, `network`, `quota` or `tool`. |
| `defaults.byCellType` | yes | The only place CELL-type defaults live: `enabled`, `mode` and `required` for each of the five CELL types. |
| `options`, `billing`, `egress` | yes | The options and their JSON schema, the cost meters, and the hosts the module contacts beyond the runner baseline. |
| `identityRoles` | yes | The Azure roles the module asks for, each with a scope and a reason. A `custom` role lists its actions; a built-in role has none. |
| `docs`, `retires` | yes | The ids of the documentation surfaces the module affects (see [Documentation Surfaces](../README.md#documentation-surfaces)) and the terms removed from documents when the module ships. |
| `implementation.script` | no | The plain file name of the script that implements the module; a `planned` module has none. Eight scripts (those of the connect, ingest and egress cost modules and of the restore providers for hybrid backup) are not in this repository yet; they arrive group by group. |
| `reasons` | no | The `unavailable` reason tokens the module can return beyond its prerequisite ids. |
| `parity` | no | The verdict tags (`NATIVE`, `NATIVE+OSS`, `PARTIAL`, `NOT REPLICABLE`) of the native-parity matrix for the capability the module covers. |
| `licence`, `tool` | with `maturity: oss` | The SPDX licence and licence class of an open-source tool, and the tool's pin. |

Rules that the schema enforces:

- A `classification` or `ai-triage` module is advisory in every CELL type and never required, and an `ai-triage` module has weight `0`.
- A `preview` module is never required by default, and a module that is not `native` is never enabled by default.
- An open-source module has a `licence` and a `tool`.
- `options.defaults.remediation`, when present, is `none`: a module never alters restored data.

## What This Release Does Not Include

The descriptors name the PowerShell scripts that implement the modules. The PowerShell resolvers that wrote the golden files of the tests (`StageProfile.psm1`, `ScenarioTemplate.psm1`, `Get-StagePlan.ps1` and `Get-ScenarioPlan.ps1`) and the result schemas of the stage runner are in `src/scripts/dr-pipeline`; they are built and tested offline and are not yet validated live. Eight module scripts (those of the connect, ingest and egress cost modules and of the restore providers for hybrid backup) and the catalog of open-source tools are not in this repository yet. The control plane in this repository reads the descriptors, resolves stage profiles and scenarios with its own C# resolvers, and shows what a drill recorded; it never runs a module.

## Generated Copy

The repository sync command copies the `.json` files under this folder, and under [`../scenarios`](../scenarios/), into the control-plane project, byte for byte. The application then reads the copies once at startup. Run it from the repository root after changing a descriptor, and never edit a copy by hand:

```powershell
./scripts/Sync-StageCatalog.ps1
./scripts/Sync-StageCatalog.ps1 -Check
```

`-Check` writes nothing, lists each file that differs, is missing or is extra, and exits 1 on drift. The test `StageCatalogParityTests` fails on the same drift.

## Change a Descriptor

1. Edit or add `<stage>/<id>.json`; keep the file name equal to the `id` and the folder equal to the `stage`.
2. Keep all five CELL-type defaults and follow the rules above.
3. Set `status`, prerequisites, egress, identity roles, billing and documentation surfaces conservatively.
4. Run `Sync-StageCatalog.ps1`, `Sync-StageCatalog.ps1 -Check` and the .NET test suite.
