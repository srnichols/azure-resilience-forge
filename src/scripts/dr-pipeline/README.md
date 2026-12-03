# Drill pipeline scripts

PowerShell code that resolves and checks what a validation drill would run: the scan catalog and its profile resolver, the stage-module catalog and its resolver, the scenario templates, the result builders and validators for scan and stage modules, the stage orchestrator, the scan orchestrator, the validator of the manifest extension, two stage modules, four scan modules of the core-security group with the query libraries that they use, the evidence libraries with the ten stage modules that write, seal and check the evidence of a drill, the recovery-score engine (the measured recovery times, the score and the two stage modules that compute them), and three plan scripts that print what a drill would do.

**Status: built and tested offline, not yet validated live.** No validation drill has run the code in this folder against a real Azure environment. The unit tests use fixtures and mocks; where a test could reach Azure it runs behind a stand-in for `az` that fails closed. The core-security scan modules were written against answers that live services gave to manual reads: the comments in them that report a measured value (a time, a count, an api-version) come from those reads, and no recording of the reads is part of this repository. The same holds for the evidence modules that talk to an Azure service (the ledger anchor, the report signer, the retention manager and the evidence export): they follow the documented behavior of those services, and a check that needs the recording of a live read skips with a reason. The recovery-score engine computes from the results of the other stages and from the clock readings of a drill; its tests feed it made-up inputs, so no score that this code has computed describes a real recovery. The control plane in `src/control-plane` has its own C# resolvers; the golden files that this PowerShell code wrote are what the C# tests compare them with.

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
| `lib/EvidenceCommon.psm1` | What the evidence code shares: the canonical JSON, the one hash recipe, the date-safe JSON reader, the file-name constants of the evidence run directory and of the bundle, and the raw-content guard that keeps a secret or an oversize value out of a bundle. |
| `lib/EvidenceBundle.psm1` | `New-EvidenceBundle`, `Test-EvidenceBundle` and `Get-EvidenceRun`: write the evidence bundle of a drill (`bundle.json` and the detached seal files), read it back and check it. The stage module `evidence-bundle.ps1` is its entrypoint. |
| `lib/ReportSigner.psm1` | Signs the SHA-256 of `bundle.json` with one version of an Azure Key Vault EC P-256 key (ES256), checks a signature against a pinned thumbprint, and builds the invocation of the optional cosign adapter. |
| `lib/LedgerAnchor.psm1` | Anchors the bundle hash in an Azure confidential ledger (a write-ahead record, the write, the receipt) and verifies the receipt offline. |
| `lib/EvidenceStore.psm1` | Publishes a bundle to immutable (WORM) storage: create-only upload, bounded reads and the retention state. |
| `lib/EvidenceExport.psm1` | Checks that the results table of a drill is exported to storage, by the blob listing or by metrics, and builds the two custom roles that the check needs. |
| `lib/EvidenceFormats.psm1` | The optional OSCAL assessment results, CloudEvents and OTLP/JSON projections of one run, each validated against its schema before it is written. |
| `lib/ComplianceMapping.psm1` | Resolves the compliance frameworks that a manifest names against the catalog in `src/manifests/catalog/compliance` and writes the mapping that the auditor report reads. |
| `lib/AuditorReport.psm1` | Renders the auditor report from the run, the bundle and the mapping, with the template in `src/manifests/catalog/evidence-templates`. |
| `lib/MeasuredRecovery.psm1` | `Get-MeasuredRecovery`, `Get-RecoveryTargets`, `ConvertTo-RecoveryDuration` and `ConvertTo-MeasuredTelemetry`: turn the clock readings in the results of a drill into the recovery clocks (T0, RTO-data, RTO-app and RPO), each with its source, confidence and bound, compare them with the recovery targets of a manifest, and say met, missed or unknown for each. A value that is not known is `null`, never 0, and an estimate never counts as met. |
| `lib/ScoreV2.psm1` | `Get-ScoreV2`: the evidence-derived score of a drill. It computes four dimensions (data, infrastructure, recovery and security) from the findings, the coverage and the measured verdicts of every stage. No stage supplies its own dimension score, a value that is unknown or a module that did not run never raises a score, and a missed target caps the recovery dimension at 0.5 and fails the drill. |
| `lib/ScoreInput.psm1` | `Get-ScoreV2Input`: turns the records of a run, the resolved stage profile and the descriptors of the catalog into the stage results, the recommended modules, the weights and the failed gates that `Get-ScoreV2` takes. |
| `lib/ConfidenceScore.psm1` | `Get-ConfidenceScore`, `Get-CoverageAwareSecurityHealth` and `Get-DrillOverallResult`: the earlier score formula (a weighted sum of the four dimensions on a scale of 0 to 100), the coverage-aware security dimension and the verdict of a drill. `Get-ScoreV2` computes its overall with the same expression, so the tests of `ScoreV2` use this module as their oracle. |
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
| `stage-modules/score/` (the evidence modules) | The `score` stage modules `evidence-bundle`, `compliance-mapper`, `auditor-report`, `report-signer`, `ledger-anchor`, `retention-manager`, `evidence-export`, `oscal-exporter`, `cloudevents-emitter` and `otel-spans`. Each one is a thin entrypoint over a library above; all ten are off in every CELL type by default. |
| `stage-modules/score/target-comparison.ps1`, `score-v2.ps1` | The two `score` stage modules of the recovery-score engine. `target-comparison` turns each missed or unknown recovery target into a finding and writes nothing else. `score-v2` calls `Get-ScoreV2` and writes `score-v2-result.json` below the artifacts folder it is given. Both read what the drill driver hands over in the context extension and call no Azure API; `target-comparison` is on and advisory in every CELL type by default and `score-v2` is off. |
| `stage-modules/score/grafana-rollup.ps1` | A `score` stage module that renders the recoverability dashboard JSON for an Azure Monitor workspace. It is an offline template renderer and writes only below the folder it is given. |
| `schema/` | JSON schemas of the results: a scan module, a stage module, a restore provider, a stage artifact, a restored reference, the capture of the Resiliency in Azure goal assignments, the compliance catalog, the evidence bundle, the subset of OTLP/JSON spans that the evidence formats write, the measured recovery clocks of a drill and the score result of a drill. `schema/vendored` holds the CloudEvents and OSCAL schemas with their licenses (see its README). |

The catalogs that these scripts read are in `src/manifests/catalog`, and their descriptor schemas are in `src/manifests/schema`.

## What is not here yet

The module scripts that a descriptor names in `implementation.script` (the restore providers and most of the other stage modules), the drill driver, and the scripts that deploy or clean up a Validation Twin are not in this repository yet. A plan script reports a module whose script is missing as `not-implemented`; it never invents one. The other twelve scan modules are planned in the catalog and name no script. The evidence pack (`Invoke-EvidencePack.ps1`) and the stand-alone verifier of an evidence bundle (`Test-EvidenceBundleStandalone.ps1`) are not here yet. The rest of the recovery-score group is not here yet either: the collectors that read the recovery times from the platform, the three signal readers (a Well-Architected review that a customer exports, Azure Advisor and the Defender for Cloud secure score), the score trend, the Stage 6 script that hands the engine its inputs, and the publisher and the telemetry sender that write a drill result to Azure Monitor. The engine runs on the inputs that a test gives it. The plan scripts call a module's `-Preflight` only when the module is switched on and its script is present.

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
| `tests/unit/evidence` | The evidence libraries and their stage modules: the canonical JSON and hash recipe, the bundle (write, read back, verify), the report signer, the ledger anchor, the retention and export checks, the compliance mapping, the auditor report, the optional formats, and the pinned export surfaces. |
| `tests/unit/scoring` | The recovery-score engine: the measured recovery clocks and targets, the score input, `ScoreV2` (its rules, properties that hold for generated inputs, verdicts and the schema of its result), the earlier score formula that `ScoreV2` is checked against, the two score stage modules, and the descriptor vocabulary that they rely on. |
| `tests/unit/stage-framework` | The stage-module catalog and resolver, the result library and the schemas, the orchestrator and its parity with the scan orchestrator, the manifest extension, the run tag, the pinned function surfaces and the plan script. |
| `tests/unit/stage-surfaces` | Scenario templates, the scenario seeds and the scenario expectations, and the two stage modules above. |
| `tests/unit/dr-pipeline` | The shared helpers of the drill stages. |

Fixtures, mock modules and mock scan modules are in the matching folders of `tests`. `tests/core-security/_common.ps1` holds the helpers that check a fixture for values that must never be committed (`Get-FixtureLeak` and `ConvertTo-RedactedFixture`) and the guard that makes an unmocked `az` call fail. `tests/stage-surfaces/Get-ResiliencyCapture.ps1` is the operator's script that reduces what Resiliency in Azure answers to a small capture file; the tests never run it against Azure. The answers that the tests of the core-security scan modules replay are hand-written files in `tests/core-security/fixtures/replies` (see its README); they have the shape of the service answers and hold invented values. A check that needs the recording of a live read skips with a reason. The fixtures of the evidence tests are in `tests/evidence/fixtures`; `ledger/learn-receipt-p384-claims.json` is a sample receipt of a Microsoft Learn page (see the README beside it) and the repository's gitleaks configuration allows it by name. The fixtures of the recovery-score tests are made-up inputs with their expected results: `tests/scoring/fixtures/score` is shared with the C# tests of the control plane, `tests/scoring/fixtures/measured` holds the inputs and results of the measured-recovery tests, and `tests/scan/fixtures/scoring/scoring-cases.json` holds the cases of the earlier score formula.
