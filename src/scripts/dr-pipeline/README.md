# Drill pipeline scripts

PowerShell code that resolves and checks what a validation drill would run: the scan catalog and its profile resolver, the stage-module catalog and its resolver, the scenario templates, the result builders and validators for scan and stage modules, the stage orchestrator, the scan orchestrator, the validator of the manifest extension, two stage modules, four scan modules of the core-security group with the query libraries that they use, and three plan scripts that print what a drill would do.

**Status: built and tested offline, not yet validated live.** No validation drill has run the code in this folder against a real Azure environment. The unit tests use fixtures and mocks; where a test could reach Azure it runs behind a stand-in for `az` that fails closed. The core-security scan modules were written against answers that live services gave to manual reads: the comments in them that report a measured value (a time, a count, an api-version) come from those reads, and no recording of the reads is part of this repository. The control plane in `src/control-plane` has its own C# resolvers; the golden files that this PowerShell code wrote are what the C# tests compare them with.

## What is here

| Path | What it is |
| --- | --- |
| `Get-ScanPlan.ps1` | Prints which scan modules a drill would run for a CELL type, which it would skip and why, and what each one bills. It scans nothing. |
| `Get-StagePlan.ps1` | The same for the modules of every stage of a drill (`protect`, `deploy`, `restore`, `integrity`, `scan`, `functional`, `score` and `respond`). |
| `Get-ScenarioPlan.ps1` | Prints the plan and the diff that a scenario template gives for a JSON manifest. It never writes the manifest. |
| `lib/ScanProfile.psm1` | `Get-ScanCatalog`, `Resolve-ScanProfile` and `Get-ScanCatalogMatrix`: the scan catalog and the profile resolver. |
| `lib/ScanEngine.Common.psm1` | What a scan module uses: builders for findings and results, the scoring inputs, `Invoke-ScanAzRest` (the only way a module reaches Azure) and the redaction of messages. |
| `lib/ScanJson.psm1` | A JSON writer that keeps the digits of big integers. |
| `lib/ScanQuery.psm1` | `Invoke-ScanAzGraph` and `Invoke-ScanLogQuery`: the two query wrappers (Azure Resource Graph and Log Analytics) that a scan module reads through. Both reach Azure only through `Invoke-ScanAzRest`. |
| `lib/ScanThreatIntel.psm1` | The query builder and the finding converter of the `defender-ti` scan module. They call no Azure API. |
| `lib/ScanOrchestrator.psm1` | `Invoke-ScanEngines` and `Get-ScanGateOutcome`: runs the enabled scan modules one after the other in this process, turns a module that throws or answers wrongly into an `unavailable` result, writes each result below the artifacts folder and says whether the results fail the stage. It also builds the counts-only payload of the scan results. |
| `lib/StageProfile.psm1` | `Get-StageModuleCatalog` and `Resolve-StageProfile`: the stage-module catalog and the stage profile resolver. |
| `lib/StageModule.Common.psm1` | Builders and validator for the result of a stage module, measurements, and the reader of the canonical measurement registry. |
| `lib/StageOrchestrator.psm1` | `New-StageContext`, `Invoke-StageModules` and `Get-StageGateOutcome`: the context that each module receives and the gate over their results. |
| `lib/ScenarioTemplate.psm1` | `Get-ScenarioTemplate`, `Test-ScenarioTemplate` and `Resolve-Scenario`. |
| `lib/DrPipeline.Common.psm1` | The shared helpers of the plan scripts (`Get-StagePlan.ps1` reaches them through the stage orchestrator): stage results with an evidence label, run ids and the guards that keep a drill away from its source environment. |
| `lib/ManifestExtension.psm1` | `Test-ManifestExtension`: validates the optional manifest sections that the stage modules add (`spec.source.backupProvider`, `spec.restore`, `spec.evidence`, `spec.schedule`, `spec.scenario` and others) and returns the errors and the warnings. The declarative form is `src/manifests/schema/manifest-extension.schema.json`. |
| `lib/ForgeRunTag.psm1` | The run and expiry tags that every resource a drill creates carries, the proof that a tag set belongs to one run, and the one mapping of those tags to blob container metadata. |
| `scan-engines/` | The four scan modules of the core-security group. `backup-threat-verdict.ps1` reads the verdict that Azure Backup threat detection gives for a restore point; `defender-posture.ps1` reads the Defender for Cloud assessments, the Azure Policy compliance and the security alerts of the twin resource group; `defender-storage-scan.ps1` starts an on-demand Defender for Storage malware scan of the restored storage accounts and reads its result; `defender-ti.ps1` matches file hashes against the threat-intelligence indicators of a Log Analytics workspace. Each one only reads, apart from the scan start of `defender-storage-scan.ps1`. The scan catalog lists them as in development, with advisory defaults. |
| `stage-modules/protect/resiliency-posture.ps1` | A `protect` stage module that reads the goal assignments of Resiliency in Azure. Until a sanitized capture of the answer is committed it returns `unavailable(shape-unconfirmed)` and makes no call. |
| `stage-modules/score/grafana-rollup.ps1` | A `score` stage module that renders the recoverability dashboard JSON for an Azure Monitor workspace. It is an offline template renderer and writes only below the folder it is given. |
| `schema/` | JSON schemas of the results: a scan module, a stage module, a restore provider, a stage artifact, a restored reference, and the capture of the Resiliency in Azure goal assignments. |

The catalogs that these scripts read are in `src/manifests/catalog`, and their descriptor schemas are in `src/manifests/schema`.

## What is not here yet

The module scripts that a descriptor names in `implementation.script` (the restore providers and most of the other stage modules), the drill driver, and the scripts that deploy or clean up a Validation Twin are not in this repository yet. A plan script reports a module whose script is missing as `not-implemented`; it never invents one. The other twelve scan modules are planned in the catalog and name no script. The plan scripts call a module's `-Preflight` only when the module is switched on and its script is present.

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
| `tests/unit/scan` | The scan catalog, the profile resolver, the scan orchestrator, and the helpers and contract of a scan module. |
| `tests/unit/scan-parity` | That the PowerShell profile resolver and the expectations that the control plane repeats agree. |
| `tests/unit/core-security` | The four core-security scan modules (descriptor, preflight, result, coverage and safety rules), the two query libraries, and the helpers that redact and check a fixture. |
| `tests/unit/stage-framework` | The stage-module catalog and resolver, the result library and the schemas, the orchestrator and its parity with the scan orchestrator, the manifest extension, the run tag, the pinned function surfaces and the plan script. |
| `tests/unit/stage-surfaces` | Scenario templates, the scenario seeds and the scenario expectations, and the two stage modules above. |
| `tests/unit/dr-pipeline` | The shared helpers of the drill stages. |

Fixtures, mock modules and mock scan modules are in the matching folders of `tests`. `tests/core-security/_common.ps1` holds the helpers that check a fixture for values that must never be committed (`Get-FixtureLeak` and `ConvertTo-RedactedFixture`) and the guard that makes an unmocked `az` call fail. `tests/stage-surfaces/Get-ResiliencyCapture.ps1` is the operator's script that reduces what Resiliency in Azure answers to a small capture file; the tests never run it against Azure. The answers that the tests of the core-security scan modules replay are hand-written files in `tests/core-security/fixtures/replies` (see its README); they have the shape of the service answers and hold invented values. A check that needs the recording of a live read skips with a reason.
