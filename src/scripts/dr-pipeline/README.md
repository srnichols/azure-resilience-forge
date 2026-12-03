# Drill pipeline scripts

PowerShell code that resolves and checks what a validation drill would run: the scan catalog and its profile resolver, the stage-module catalog and its resolver, the scenario templates, the result builders and validators for scan and stage modules, the stage orchestrator, and three plan scripts that print what a drill would do.

**Status: built and tested offline, not yet validated live.** Nothing in this folder has been run against a real Azure environment. The unit tests use fixtures and mocks; where a test could reach Azure it runs behind a stand-in for `az` that fails closed. The control plane in `src/control-plane` has its own C# resolvers; the golden files that this PowerShell code wrote are what the C# tests compare them with.

## What is here

| Path | What it is |
| --- | --- |
| `Get-ScanPlan.ps1` | Prints which scan modules a drill would run for a CELL type, which it would skip and why, and what each one bills. It scans nothing. |
| `Get-StagePlan.ps1` | The same for the modules of every stage of a drill (`protect`, `deploy`, `restore`, `integrity`, `scan`, `functional`, `score` and `respond`). |
| `Get-ScenarioPlan.ps1` | Prints the plan and the diff that a scenario template gives for a JSON manifest. It never writes the manifest. |
| `lib/ScanProfile.psm1` | `Get-ScanCatalog`, `Resolve-ScanProfile` and `Get-ScanCatalogMatrix`: the scan catalog and the profile resolver. |
| `lib/ScanEngine.Common.psm1` | What a scan module uses: builders for findings and results, the scoring inputs, `Invoke-ScanAzRest` (the only way a module reaches Azure) and the redaction of messages. |
| `lib/ScanJson.psm1` | A JSON writer that keeps the digits of big integers. |
| `lib/StageProfile.psm1` | `Get-StageModuleCatalog` and `Resolve-StageProfile`: the stage-module catalog and the stage profile resolver. |
| `lib/StageModule.Common.psm1` | Builders and validator for the result of a stage module, measurements, and the reader of the canonical measurement registry. |
| `lib/StageOrchestrator.psm1` | `New-StageContext`, `Invoke-StageModules` and `Get-StageGateOutcome`: the context that each module receives and the gate over their results. |
| `lib/ScenarioTemplate.psm1` | `Get-ScenarioTemplate`, `Test-ScenarioTemplate` and `Resolve-Scenario`. |
| `lib/DrPipeline.Common.psm1` | The shared helpers of the plan scripts (`Get-StagePlan.ps1` reaches them through the stage orchestrator): stage results with an evidence label, run ids and the guards that keep a drill away from its source environment. |
| `schema/` | JSON schemas of the results: a scan module, a stage module, a stage artifact and a restored reference. |

The catalogs that these scripts read are in `src/manifests/catalog`, and their descriptor schemas are in `src/manifests/schema`.

## What is not here yet

The module scripts that a descriptor names in `implementation.script` (the scan modules, the restore providers and the other stage modules), the drill driver, and the scripts that deploy or clean up a Validation Twin are not in this repository yet. A plan script reports a module whose script is missing as `not-implemented`; it never invents one. The plan scripts call a module's `-Preflight` only when the module is switched on and its script is present.

## Run the plan scripts

```powershell
./src/scripts/dr-pipeline/Get-ScanPlan.ps1 -CellType validation-twin
./src/scripts/dr-pipeline/Get-StagePlan.ps1 -CellType validation-twin -Stage protect -Format Json
./src/scripts/dr-pipeline/Get-ScenarioPlan.ps1 -CellType validation-twin -ManifestPath ./manifest.json
```

The plan scripts read the catalogs and the files they are given, and print. They create no folder and call no Azure API of their own.

## Tests

The unit tests are in `tests/unit` and run in CI with the rest of that folder (`.github/workflows/ci-powershell.yml`). Run one folder with Pester 5.5 or later:

```powershell
Invoke-Pester -Path tests/unit/scan
Invoke-Pester -Path tests/unit/stage-framework
```

| Folder | What it tests |
| --- | --- |
| `tests/unit/scan` | The scan catalog, the profile resolver, and the helpers and contract of a scan module. |
| `tests/unit/scan-parity` | That the PowerShell profile resolver and the expectations that the control plane repeats agree. |
| `tests/unit/stage-framework` | The stage-module catalog and resolver, the result library, the orchestrator and the plan script. |
| `tests/unit/stage-surfaces` | Scenario templates, the scenario seeds and the scenario expectations. |
| `tests/unit/dr-pipeline` | The shared helpers of the drill stages. |

Fixtures, mock modules and mock scan modules are in the matching folders of `tests`.
