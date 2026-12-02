# Scenario Templates

A scenario template is a bounded overlay of stage-module entries for a named recovery or validation purpose, such as a ransomware response or a scheduled validation drill. It chooses stage modules, and it can suggest a schedule frequency or a recovery-point tier. It never writes a manifest.

The files in this folder are the source of truth for the generated copy in [`../../../control-plane/src/Forge.ControlPlane/Catalog/scenarios`](../../../control-plane/src/Forge.ControlPlane/Catalog/scenarios/), which the application image reads once at startup. [`../../schema/scenario-template.schema.json`](../../schema/scenario-template.schema.json) validates each template.

## Shape

| Member | Meaning |
| --- | --- |
| `id`, `title`, `purpose` | The identifier (lower case, digits and dashes; equal to the file name), the name and a one-sentence purpose. |
| `appliesTo` | The CELL types the scenario is for, at most five. An entry is never applied to another CELL type. |
| `stages` | For each stage, a `modules` map from a module id to an entry: `enabled` and, optionally, `mode`, `required` and `options`. `required: true` is valid only with `mode: gate`. A template names at most 60 modules across all stages. |
| `defaults` | Optional suggestions: `schedule.frequency` (`weekly`, `monthly` or `quarterly`) and `restore.recoveryPoint.tierPreference` (`snapshot`, `vault` or `any`). |
| `docs` | HTTPS links to public documentation. |

## Resolution

The control plane resolves a template against a CELL type and a manifest without changing either. The explicit entries of the manifest always win. A scenario entry is not applied when its CELL type is not one the scenario is for, when the catalog has no such module, when the module is not `available`, when its licence needs an opt-in that the manifest does not give, or when a pre-flight result says a prerequisite is unmet; the diff row says which. The result is a diff (`added`, `changed`, `disabled` and the rows that were not applied), the resulting plan with the cost meters of each module, suggestions and warnings. The `ScenarioSnippet` service turns the applied rows into YAML to copy; nothing writes it into the manifest.

The five templates in this release name modules of the stages `integrity`, `functional` and `respond` whose descriptors are not part of the [stage-module catalog](../stage-modules/README.md) yet, and most of the descriptors that are there are `in-development`. Only a module whose status is `available` is applied, so most rows of a resolved scenario are reported as `not-applied` with the reason (`not-in-catalog` or `not-available:<status>`), and the rest of the scenario still resolves.

## Change a Template

1. Edit or add `<id>.json`; keep the file name equal to the `id`.
2. Keep the template within the schema and use module ids that the catalog holds, or accept that the diff reports the others as not applied.
3. Run `scripts/Sync-StageCatalog.ps1`, `scripts/Sync-StageCatalog.ps1 -Check` and the .NET test suite.
