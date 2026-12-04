#Requires -Version 7.4
#Requires -Modules Pester

# The generalized schemas of the stage-module framework, the generic v2
# stage result and the widened restored ref. What it guards: every schema parses and
# Test-Json really reads it, every valid fixture passes, every invalid fixture fails and differs from its named control at
# exactly the member its name gives (so it cannot fail for another reason), the copies that the schemas keep of each other
# stay equal, every fixture of the scan foundation keeps its verdict, and the written rules (the tier of a recovery point, the value of a
# measurement, the README of the catalog) agree with what the schemas accept. Fixtures are read, never written.

BeforeDiscovery {
    $repoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..' '..' '..')).Path
    $fixtureRoot = Join-Path $repoRoot 'tests' 'stage-framework' 'fixtures' 'schemas'
    $scanFixtureRoot = Join-Path $repoRoot 'tests' 'scan' 'fixtures'

    $script:Topics = @(
        @{ Topic = 'stage-module-result'; Contract = 'the stage-result contract stage module result'; Schema = 'src/scripts/dr-pipeline/schema/stage-module-result.schema.json' }
        @{ Topic = 'restore-provider-result'; Contract = 'the restore-provider-result contract'; Schema = 'src/scripts/dr-pipeline/schema/restore-provider-result.schema.json' }
        @{ Topic = 'stage-result-v2'; Contract = 'generic v2 stage result'; Schema = 'src/scripts/dr-pipeline/schema/stage-result.v2.schema.json' }
        @{ Topic = 'stage-module-entry'; Contract = 'the stage-descriptor contract stage module entry'; Schema = 'src/manifests/schema/stage-module-entry.schema.json' }
        @{ Topic = 'stage-module-descriptor'; Contract = 'the stage-descriptor contract stage module descriptor'; Schema = 'src/manifests/schema/stage-module-descriptor.schema.json' }
        @{ Topic = 'restored-ref'; Contract = 'widened restored ref'; Schema = 'src/scripts/dr-pipeline/schema/restored-ref.schema.json' }
    )

    # topic|invalid fixture|valid control|JSON pointer of the one member that differs. A trailing * lets the difference be a whole
    # subtree under the pointer (an emptied object or array) instead of one value.
    $script:InvalidTable = @(
        'stage-module-result|missing-stage|native-minimal|/stage'
        'stage-module-result|missing-coverage|native-minimal|/coverage'
        'stage-module-result|scores-property|native-minimal|/scores'
        'stage-module-result|bad-measurement-name|native-minimal|/measurements/0/name'
        'stage-module-result|finding-without-id|native-minimal|/findings/0/id'
        'stage-module-result|finding-extra-property|native-minimal|/findings/0/note'
        'stage-module-result|measurement-extra-property|native-minimal|/measurements/0/tag'
        'stage-module-result|ninth-stage|native-minimal|/stage'
        'stage-module-result|finding-urgent-severity|native-minimal|/findings/0/severity'
        'stage-module-result|finding-unknown-category|native-minimal|/findings/0/category'
        'stage-module-result|finding-advisory-not-info|native-minimal|/findings/0/category'
        'stage-module-result|measurement-bad-source|native-minimal|/measurements/0/source'
        'stage-module-result|root-extra-property|native-minimal|/owner'
        'stage-module-result|module-without-version|native-minimal|/module/version'
        'stage-module-result|coverage-complete-fraction-below-one|native-minimal|/coverage/fraction'
        'stage-module-result|coverage-partial-without-scope|native-scan|/coverage/scope'
        'stage-module-result|coverage-skipped-without-reason|native-deploy|/coverage/reason'
        'stage-module-result|negative-measured-usd|native-measured-usd-alone|/cost/measuredUsd'
        'stage-module-result|string-measured-usd|native-measured-usd-alone|/cost/measuredUsd'
        'stage-module-result|unknown-cost-member|native-measured-usd-alone|/cost/actualUsd'
        'stage-module-result|v1-with-measured-usd|legacy-scan-with-cost|/cost/measuredUsd'
        'stage-module-result|legacy-extra-property|legacy-scan-with-cost|/owner'
        'stage-module-result|utc-value-number|native-utc-measurements|/measurements/1/value'
        'stage-module-result|utc-value-null|native-utc-measurements|/measurements/1/value'
        'stage-module-result|utc-value-offset|native-utc-measurements|/measurements/1/value'
        'stage-module-result|utc-value-trailing-newline|native-utc-measurements|/measurements/1/value'
        'stage-module-result|utc-value-date-only|native-utc-measurements|/measurements/1/value'
        'stage-module-result|utc-value-missing|native-utc-measurements|/measurements/1/value'
        'stage-module-result|seconds-value-string|native-utc-measurements|/measurements/3/value'
        'stage-module-result|milliseconds-value-string|native-utc-measurements|/measurements/4/value'
        'stage-module-result|utc-unit-uppercase-string-value|native-utc-measurements|/measurements/1/unit'
        'stage-module-result|utc-unit-mixed-case-string-value|native-utc-measurements|/measurements/1/unit'
        'stage-module-result|utc-unit-trailing-space-string-value|native-utc-measurements|/measurements/1/unit'
        'restore-provider-result|failure-without-reason|failed-call|/failure/reason'
        'restore-provider-result|failure-without-detail|failed-call|/failure/detail'
        'restore-provider-result|finding-without-id|findings-info-low-medium|/findings/0/id'
        'restore-provider-result|finding-urgent-severity|findings-info-low-medium|/findings/0/severity'
        'restore-provider-result|finding-unknown-category|findings-info-low-medium|/findings/0/category'
        'restore-provider-result|finding-extra-property|findings-info-low-medium|/findings/0/note'
        'restore-provider-result|findings-not-array|findings-info-low-medium|/findings'
        'restore-provider-result|finding-advisory-not-info|findings-info-low-medium|/findings/1/category'
        'restore-provider-result|measurement-bad-name|measurements|/measurements/0/name'
        'restore-provider-result|measurement-extra-property|measurements|/measurements/0/tag'
        'restore-provider-result|cleanup-ref-without-run-id|provider-minimal|/cleanupRefs/0/createdByRunId'
        'restore-provider-result|cleanup-ref-without-resource-id|provider-minimal|/cleanupRefs/0/resourceId'
        'restore-provider-result|cleanup-ref-without-kind|provider-minimal|/cleanupRefs/0/kind'
        'restore-provider-result|cleanup-ref-object-proof|cleanup-ref-proofs|/cleanupRefs/0/jobId'
        'restore-provider-result|cleanup-ref-array-proof|cleanup-ref-proofs|/cleanupRefs/0/jobId'
        'restore-provider-result|cleanup-ref-null-proof|cleanup-ref-proofs|/cleanupRefs/0/jobId'
        'restore-provider-result|cleanup-ref-proof-257|cleanup-ref-proof-256|/cleanupRefs/0/jobId'
        'restore-provider-result|source-vault-url|provider-minimal|/restoredRefs/0/sourceVaultId'
        'restore-provider-result|source-vault-trailing-newline|provider-minimal|/restoredRefs/0/sourceVaultId'
        'restore-provider-result|source-vault-wrong-type|provider-minimal|/restoredRefs/0/sourceVaultId'
        'restore-provider-result|tier-outside-set|provider-minimal|/recoveryPoint/tier'
        'restore-provider-result|consistency-outside-set|provider-minimal|/recoveryPoint/consistency'
        'restore-provider-result|tier-azure-word|provider-minimal|/recoveryPoint/tier'
        'restore-provider-result|consistency-azure-word|provider-minimal|/recoveryPoint/consistency'
        'restore-provider-result|tier-native-empty|provider-minimal|/recoveryPoint/tierNative'
        'restore-provider-result|tier-native-65-characters|provider-minimal|/recoveryPoint/tierNative'
        'restore-provider-result|tier-native-starts-with-digit|provider-minimal|/recoveryPoint/tierNative'
        'restore-provider-result|tier-native-with-space|provider-minimal|/recoveryPoint/tierNative'
        'restore-provider-result|tier-native-trailing-newline|provider-minimal|/recoveryPoint/tierNative'
        'restore-provider-result|tier-native-not-string|provider-minimal|/recoveryPoint/tierNative'
        'restore-provider-result|tier-native-with-unavailable|recovery-point-tier-unavailable|/recoveryPoint/tierNative'
        'restore-provider-result|restored-ref-unknown-kind|provider-minimal|/restoredRefs/0/kind'
        'restore-provider-result|restored-ref-extra-property|provider-minimal|/restoredRefs/0/note'
        'restore-provider-result|restored-ref-unknown-shape|provider-minimal|/restoredRefs/0/shape'
        'restore-provider-result|provider-kind-unknown|provider-minimal|/provider/kind'
        'restore-provider-result|scores-property|provider-minimal|/scores'
        'restore-provider-result|missing-cleanup-refs|provider-minimal|/cleanupRefs'
        'restore-provider-result|timing-bad-format|provider-minimal|/requestedAt'
        'restore-provider-result|preflight-state-unknown|provider-minimal|/preflight/checks/0/state'
        'restore-provider-result|preflight-unavailable-without-reason|unavailable-preflight|/preflight/checks/0/reason'
        'restore-provider-result|unavailable-preflight-with-recovery-point|unavailable-preflight|/recoveryPoint'
        'restore-provider-result|unavailable-preflight-with-timing|unavailable-preflight|/requestedAt'
        'stage-result-v2|stage-7|skip-record|/stage'
        'stage-result-v2|stage-negative|skip-record|/stage'
        'stage-result-v2|stage-not-integer|skip-record|/stage'
        'stage-result-v2|scores-property|skip-record|/scores'
        'stage-result-v2|status-lowercase|skip-record|/status'
        'stage-result-v2|missing-run-id|skip-record|/runId'
        'stage-result-v2|run-id-uppercase|skip-record|/runId'
        'stage-result-v2|evidence-unknown|skip-record|/evidence'
        'stage-result-v2|missing-coverage|skip-record|/coverage'
        'stage-result-v2|root-extra-property|skip-record|/owner'
        'stage-result-v2|data-not-object|skip-record|/data'
        'stage-result-v2|module-result-bad-stage|protect-record|/moduleResults/0/stage'
        'stage-result-v2|module-result-scores|protect-record|/moduleResults/0/scores'
        'stage-module-entry|missing-enabled|advisory-only|/enabled'
        'stage-module-entry|required-with-advisory|advisory-not-required|/required'
        'stage-module-entry|unknown-key|enabled-only|/colour'
        'stage-module-entry|options-not-object|gate-required|/options'
        'stage-module-entry|mode-unknown|advisory-only|/mode'
        'stage-module-entry|enabled-not-boolean|enabled-only|/enabled'
        'stage-module-descriptor|preview-required-true|preview-advisory|/defaults/byCellType/recovery-twin-ephemeral/required'
        'stage-module-descriptor|native-false-enabled|non-native-off|/defaults/byCellType/validation-twin/enabled'
        'stage-module-descriptor|oss-without-licence|oss-with-licence-and-tool|/licence'
        'stage-module-descriptor|oss-without-tool|oss-with-licence-and-tool|/tool'
        'stage-module-descriptor|unknown-role-scope|restore-provider-ga|/identityRoles/0/scope'
        'stage-module-descriptor|scan-vocabulary-role-scope|restore-provider-ga|/identityRoles/0/scope'
        'stage-module-descriptor|ninth-stage|restore-provider-ga|/stage'
        'stage-module-descriptor|reasons-duplicate|restore-provider-ga|/reasons/1'
        'stage-module-descriptor|reasons-malformed-token|restore-provider-ga|/reasons/0'
        'stage-module-descriptor|scan-class-on-restore-stage|restore-provider-ga|/class'
        'stage-module-descriptor|restore-class-on-scan-stage|scan-stage-malware|/class'
        'stage-module-descriptor|unknown-prerequisite-kind|restore-provider-ga|/prerequisites/0/kind'
        'stage-module-descriptor|unknown-class|restore-provider-ga|/class'
        'stage-module-descriptor|maturity-unknown|restore-provider-ga|/maturity'
        'stage-module-descriptor|tier-unknown|restore-provider-ga|/tier'
        'stage-module-descriptor|priority-property|restore-provider-ga|/priority'
        'stage-module-descriptor|missing-stage|restore-provider-ga|/stage'
        'stage-module-descriptor|missing-native|restore-provider-ga|/native'
        'stage-module-descriptor|group-malformed|restore-provider-ga|/group'
        'stage-module-descriptor|parity-unknown-tag|non-native-off|/parity/0'
        'stage-module-descriptor|licence-class-unknown|oss-with-licence-and-tool|/licence/class'
        'stage-module-descriptor|tool-empty|oss-with-licence-and-tool|/tool*'
        'stage-module-descriptor|classification-with-gate|scan-classification-advisory|/defaults/byCellType/forensic/mode'
        'stage-module-descriptor|ai-triage-weight-nonzero|scan-ai-triage-advisory|/weight'
        'restored-ref|unknown-kind|vm|/kind'
        'restored-ref|unknown-shape|vm|/shape'
        'restored-ref|extra-property|vm|/note'
        'restored-ref|missing-resource-id|vm|/resourceId'
    )

    $script:SchemaOfTopic = @{}
    foreach ($case in $script:Topics) { $script:SchemaOfTopic[$case.Topic] = $case.Schema }

    $script:InvalidCases = @(foreach ($line in $script:InvalidTable) {
            $part = $line -split '\|'
            @{
                Topic        = $part[0]
                Schema       = $script:SchemaOfTopic[$part[0]]
                Fixture      = $part[1]
                Control      = $part[2]
                Offender     = $part[3].TrimEnd('*')
                Subtree      = $part[3].EndsWith('*', [System.StringComparison]::Ordinal)
                Label        = ('{0}/invalid/{1}.json' -f $part[0], $part[1])
                ControlLabel = ('{0}/valid/{1}.json' -f $part[0], $part[2])
            }
        })

    $script:ValidCases = @(foreach ($case in $script:Topics) {
            foreach ($file in @(Get-ChildItem -LiteralPath (Join-Path $fixtureRoot $case.Topic 'valid') -Filter '*.json' -File -ErrorAction SilentlyContinue | Sort-Object -Property Name)) {
                @{ Topic = $case.Topic; Schema = $case.Schema; Fixture = $file.BaseName; Label = ('{0}/valid/{1}' -f $case.Topic, $file.Name) }
            }
        })

    $script:FolderCases = @(foreach ($case in $script:Topics) {
            $declared = @($script:InvalidCases | Where-Object { [string]::Equals($_.Topic, $case.Topic, [System.StringComparison]::Ordinal) } | ForEach-Object { $_.Fixture })
            $onDisk = @(Get-ChildItem -LiteralPath (Join-Path $fixtureRoot $case.Topic 'invalid') -Filter '*.json' -File -ErrorAction SilentlyContinue | ForEach-Object { $_.BaseName })
            $validOnDisk = @(Get-ChildItem -LiteralPath (Join-Path $fixtureRoot $case.Topic 'valid') -Filter '*.json' -File -ErrorAction SilentlyContinue | ForEach-Object { $_.BaseName })
            @{ Topic = $case.Topic; Declared = $declared; OnDisk = $onDisk; ValidOnDisk = $validOnDisk }
        })

    # the value of a measurement is a number, except that it is an ISO 8601 UTC string (a timestamp whose zone is the letter Z) when the
    # unit is exactly utc. The three schemas that hold the stage-result measurement definition, a valid fixture of each and the pointer of its list of
    # measurements: a case is put into that list, so that every other member of the document stays valid.
    $script:MeasurementCopies = @(
        @{ Copy = 'stage-module result'; Schema = 'src/scripts/dr-pipeline/schema/stage-module-result.schema.json'; Topic = 'stage-module-result'; Base = 'native-minimal'; List = '/measurements' }
        @{ Copy = 'restore-provider result'; Schema = 'src/scripts/dr-pipeline/schema/restore-provider-result.schema.json'; Topic = 'restore-provider-result'; Base = 'provider-minimal'; List = '/measurements' }
        @{ Copy = 'v2 stage envelope'; Schema = 'src/scripts/dr-pipeline/schema/stage-result.v2.schema.json'; Topic = 'stage-result-v2'; Base = 'protect-record'; List = '/moduleResults/0/measurements' }
    )

    # UnitJson and ValueJson are JSON text; the word absent leaves the member out.
    $script:MeasurementValidCases = @(
        @{ Shown = 'a UTC string with no fraction of a second'; UnitJson = '"utc"'; ValueJson = '"2026-10-22T08:00:00Z"' }
        @{ Shown = 'a UTC string with three fractional digits'; UnitJson = '"utc"'; ValueJson = '"2026-10-22T08:00:00.123Z"' }
        @{ Shown = 'a UTC string with seven fractional digits'; UnitJson = '"utc"'; ValueJson = '"2026-10-22T08:00:00.1234567Z"' }
        @{ Shown = 'a number with the unit s'; UnitJson = '"s"'; ValueJson = '612.4' }
        @{ Shown = 'zero with the unit s'; UnitJson = '"s"'; ValueJson = '0' }
        @{ Shown = 'a whole number with the unit ms'; UnitJson = '"ms"'; ValueJson = '5000' }
        @{ Shown = 'a number with the unit count'; UnitJson = '"count"'; ValueJson = '14' }
        @{ Shown = 'a number with the unit UTC, which is another unit'; UnitJson = '"UTC"'; ValueJson = '5' }
        @{ Shown = 'a number with the unit Utc, which is another unit'; UnitJson = '"Utc"'; ValueJson = '5' }
        @{ Shown = 'a number with the unit utc and a space, which is another unit'; UnitJson = '"utc "'; ValueJson = '5' }
    )

    $script:MeasurementInvalidCases = @(
        @{ Shown = 'a number with the unit utc'; UnitJson = '"utc"'; ValueJson = '1761120020' }
        @{ Shown = 'zero with the unit utc'; UnitJson = '"utc"'; ValueJson = '0' }
        @{ Shown = 'null with the unit utc'; UnitJson = '"utc"'; ValueJson = 'null' }
        @{ Shown = 'true with the unit utc'; UnitJson = '"utc"'; ValueJson = 'true' }
        @{ Shown = 'an array with the unit utc'; UnitJson = '"utc"'; ValueJson = '["2026-10-22T08:00:00Z"]' }
        @{ Shown = 'an object with the unit utc'; UnitJson = '"utc"'; ValueJson = '{"utc":"2026-10-22T08:00:00Z"}' }
        @{ Shown = 'no value with the unit utc'; UnitJson = '"utc"'; ValueJson = 'absent' }
        @{ Shown = 'an empty string with the unit utc'; UnitJson = '"utc"'; ValueJson = '""' }
        @{ Shown = 'an offset of +02:00 in place of Z with the unit utc'; UnitJson = '"utc"'; ValueJson = '"2026-10-22T10:00:00+02:00"' }
        @{ Shown = 'an offset of -07:00 in place of Z with the unit utc'; UnitJson = '"utc"'; ValueJson = '"2026-10-22T01:00:00-07:00"' }
        @{ Shown = 'the offset +00:00 in place of Z with the unit utc'; UnitJson = '"utc"'; ValueJson = '"2026-10-22T08:00:00+00:00"' }
        @{ Shown = 'a UTC string followed by a line feed'; UnitJson = '"utc"'; ValueJson = '"2026-10-22T08:00:00Z\n"' }
        @{ Shown = 'a UTC string followed by a carriage return'; UnitJson = '"utc"'; ValueJson = '"2026-10-22T08:00:00Z\r"' }
        @{ Shown = 'a UTC string followed by a space'; UnitJson = '"utc"'; ValueJson = '"2026-10-22T08:00:00Z "' }
        @{ Shown = 'a UTC string that starts with a space'; UnitJson = '"utc"'; ValueJson = '" 2026-10-22T08:00:00Z"' }
        @{ Shown = 'a UTC string that starts with a line feed'; UnitJson = '"utc"'; ValueJson = '"\n2026-10-22T08:00:00Z"' }
        @{ Shown = 'a date and no time with the unit utc'; UnitJson = '"utc"'; ValueJson = '"2026-10-22"' }
        @{ Shown = 'a time with no zone with the unit utc'; UnitJson = '"utc"'; ValueJson = '"2026-10-22T08:00:00"' }
        @{ Shown = 'a space in place of the T with the unit utc'; UnitJson = '"utc"'; ValueJson = '"2026-10-22 08:00:00Z"' }
        @{ Shown = 'a lowercase z with the unit utc'; UnitJson = '"utc"'; ValueJson = '"2026-10-22T08:00:00z"' }
        @{ Shown = 'a lowercase t with the unit utc'; UnitJson = '"utc"'; ValueJson = '"2026-10-22t08:00:00Z"' }
        @{ Shown = 'a year of two digits with the unit utc'; UnitJson = '"utc"'; ValueJson = '"26-10-22T08:00:00Z"' }
        @{ Shown = 'a word that ends in Z with the unit utc'; UnitJson = '"utc"'; ValueJson = '"nowZ"' }
        @{ Shown = 'the letter Z alone with the unit utc'; UnitJson = '"utc"'; ValueJson = '"Z"' }
        @{ Shown = 'a number written as text with the unit utc'; UnitJson = '"utc"'; ValueJson = '"1761120020"' }
        @{ Shown = 'a number written as text with the unit s'; UnitJson = '"s"'; ValueJson = '"612.4"' }
        @{ Shown = 'a UTC string with the unit s'; UnitJson = '"s"'; ValueJson = '"2026-10-22T08:00:00Z"' }
        @{ Shown = 'a number written as text with the unit ms'; UnitJson = '"ms"'; ValueJson = '"5000"' }
        @{ Shown = 'a number written as text with the unit count'; UnitJson = '"count"'; ValueJson = '"14"' }
        @{ Shown = 'an empty string with the unit s'; UnitJson = '"s"'; ValueJson = '""' }
        @{ Shown = 'null with the unit s'; UnitJson = '"s"'; ValueJson = 'null' }
        @{ Shown = 'true with the unit s'; UnitJson = '"s"'; ValueJson = 'true' }
        @{ Shown = 'an array with the unit s'; UnitJson = '"s"'; ValueJson = '[612.4]' }
        @{ Shown = 'an object with the unit s'; UnitJson = '"s"'; ValueJson = '{}' }
        @{ Shown = 'no value with the unit s'; UnitJson = '"s"'; ValueJson = 'absent' }
        @{ Shown = 'a UTC string with the unit UTC'; UnitJson = '"UTC"'; ValueJson = '"2026-10-22T08:00:00Z"' }
        @{ Shown = 'a UTC string with the unit Utc'; UnitJson = '"Utc"'; ValueJson = '"2026-10-22T08:00:00Z"' }
        @{ Shown = 'a UTC string with the unit utc and a space after it'; UnitJson = '"utc "'; ValueJson = '"2026-10-22T08:00:00Z"' }
        @{ Shown = 'a UTC string with the unit utc and a space before it'; UnitJson = '" utc"'; ValueJson = '"2026-10-22T08:00:00Z"' }
        @{ Shown = 'a UTC string with the unit utc and a line feed after it'; UnitJson = '"utc\n"'; ValueJson = '"2026-10-22T08:00:00Z"' }
        @{ Shown = 'a UTC string with the unit utc and a zero-width space after it'; UnitJson = '"utc\u200B"'; ValueJson = '"2026-10-22T08:00:00Z"' }
        @{ Shown = 'a UTC string with the unit utc and a soft hyphen inside it'; UnitJson = '"ut\u00ADc"'; ValueJson = '"2026-10-22T08:00:00Z"' }
        @{ Shown = 'a UTC string with the unit utc written with a full-width u'; UnitJson = '"\uFF55tc"'; ValueJson = '"2026-10-22T08:00:00Z"' }
        @{ Shown = 'a UTC string and no unit'; UnitJson = 'absent'; ValueJson = '"2026-10-22T08:00:00Z"' }
        @{ Shown = 'a UTC string and an empty unit'; UnitJson = '""'; ValueJson = '"2026-10-22T08:00:00Z"' }
        @{ Shown = 'a UTC string and a unit that is not a string'; UnitJson = '5'; ValueJson = '"2026-10-22T08:00:00Z"' }
        @{ Shown = 'a number and an empty unit'; UnitJson = '""'; ValueJson = '5' }
        @{ Shown = 'a number and no unit'; UnitJson = 'absent'; ValueJson = '5' }
    )

    # Every fixture of the scan foundation of a contract that the stage-module framework generalizes: its verdict under the new schema is the one its name gives.
    $script:ScanCases = @(foreach ($area in @(
                @{ Folder = 'engine-results'; Schema = 'src/scripts/dr-pipeline/schema/stage-module-result.schema.json'; Contract = 'the stage-result contract (legacy branch)' }
                @{ Folder = 'module-entries'; Schema = 'src/manifests/schema/stage-module-entry.schema.json'; Contract = 'the stage-descriptor contract entry' }
                @{ Folder = 'restored-refs'; Schema = 'src/scripts/dr-pipeline/schema/restored-ref.schema.json'; Contract = 'widened restored ref' }
            )) {
            foreach ($file in @(Get-ChildItem -LiteralPath (Join-Path $scanFixtureRoot $area.Folder) -Filter '*.json' -File)) {
                @{
                    Contract = $area.Contract
                    Schema   = $area.Schema
                    Label    = ('{0}/{1}' -f $area.Folder, $file.Name)
                    File     = $file.FullName
                    Accepted = $file.Name.StartsWith('valid-', [System.StringComparison]::Ordinal)
                }
            }
        })

    # The tier rule and the consistency mapping: the oracle of each rule (a native word of null means that tierNative is absent), and the
    # five live recovery points that were read from the service.
    $tierDocument = Get-Content -LiteralPath (Join-Path $fixtureRoot 'restore-provider-result' 'tier-rule' 'cases.json') -Raw | ConvertFrom-Json -Depth 20
    $script:TierCases = @(foreach ($tierCase in @($tierDocument.cases)) {
            $native = if ($null -eq $tierCase.expected.tierNative) { '<none>' } else { [string]$tierCase.expected.tierNative }
            @{
                CaseName       = [string]$tierCase.name
                Entries        = @($tierCase.entries)
                ExpectedTier   = [string]$tierCase.expected.tier
                ExpectedNative = $native
                Expected       = ('{0} / {1}' -f $tierCase.expected.tier, $native)
            }
        })
    $consistencyDocument = Get-Content -LiteralPath (Join-Path $fixtureRoot 'restore-provider-result' 'consistency-rule' 'cases.json') -Raw | ConvertFrom-Json -Depth 20
    $script:ConsistencyCases = @(foreach ($consistencyCase in @($consistencyDocument.cases)) {
            @{
                CaseName            = [string]$consistencyCase.name
                Word                = [string]$consistencyCase.word
                ExpectedConsistency = [string]$consistencyCase.consistency
                ExpectedFinding     = [bool]$consistencyCase.infoFinding
            }
        })
    $livePointsPath = Join-Path $repoRoot 'tests' 'stage-framework' 'fixtures' 'spike' 'recovery-points' 'recovery-points.json'
    $livePoints = if (Test-Path -LiteralPath $livePointsPath -PathType Leaf) { Get-Content -LiteralPath $livePointsPath -Raw | ConvertFrom-Json -Depth 30 } else { [pscustomobject]@{ value = @() } }
    $script:LivePointCases = @(if (@($livePoints.value).Count -eq 0) { @{ PointIndex = 0; Entries = @(); Word = ''; Expected = ''; Missing = $true } })
    $script:LivePointCases += @(for ($index = 0; $index -lt @($livePoints.value).Count; $index++) {
            @{
                PointIndex = $index
                Entries    = @($livePoints.value[$index].properties.recoveryPointTierDetails)
                Word       = [string]$livePoints.value[$index].properties.recoveryPointType
                Expected   = $(if ($index -le 2) { 'snapshot / InstantRP' } else { 'vault / HardenedRP' })
            }
        })
}

BeforeAll {
    $script:RepoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..' '..' '..')).Path
    $script:FixtureRoot = Join-Path $script:RepoRoot 'tests' 'stage-framework' 'fixtures' 'schemas'
    $script:ScanFixtureRoot = Join-Path $script:RepoRoot 'tests' 'scan' 'fixtures'
    $script:IdPrefix = 'https://raw.githubusercontent.com/srnichols/azure-resilience-forge/main/'
    $script:ZeroGuid = '00000000-0000-0000-0000-000000000000'

    $script:ResultSchema = 'src/scripts/dr-pipeline/schema/stage-module-result.schema.json'
    $script:ProviderSchema = 'src/scripts/dr-pipeline/schema/restore-provider-result.schema.json'
    $script:EnvelopeSchema = 'src/scripts/dr-pipeline/schema/stage-result.v2.schema.json'
    $script:EntrySchema = 'src/manifests/schema/stage-module-entry.schema.json'
    $script:DescriptorSchema = 'src/manifests/schema/stage-module-descriptor.schema.json'
    $script:RefSchema = 'src/scripts/dr-pipeline/schema/restored-ref.schema.json'
    $script:ScanResultSchema = 'src/scripts/dr-pipeline/schema/scan-engine-result.schema.json'
    $script:ScanEntrySchema = 'src/manifests/schema/scan-module-entry.schema.json'
    $script:ScanDescriptorSchema = 'src/manifests/schema/scan-engine-descriptor.schema.json'
    $script:ScanStage4Schema = 'src/scripts/dr-pipeline/schema/stage-4-result.v2.schema.json'

    $script:SchemaTextCache = @{}
    $script:VerdictCache = @{}

    # The words of the restore-provider-result contract recoveryPoint.tier, tierNative and consistency, written here a second time on purpose: the schema, the README and
    # these lists must agree. The tier says what kind of copy the restore read; tierNative is the own word of the service for it, a token
    # and not an enum.
    $script:TierSet = @('snapshot', 'vault', 'pitr', 'replica', 'repository', 'unknown', 'unavailable')
    $script:ConsistencySet = @('application', 'file-system', 'crash', 'unknown')
    $script:TierNativePattern = '^[A-Za-z][A-Za-z0-9_-]{0,63}(?![\s\S])'

    # The Azure Backup derivation (VM recovery points): the order in which the tier entries of a recovery point are tried, the tier that
    # each gives (the same index), and the consistency that each recoveryPointType word gives. The restore-provider-result schema and the README say the
    # same in prose.
    $script:TierPrecedence = @('InstantRP', 'HardenedRP', 'ArchivedRP')
    $script:TierOfPrecedence = @('snapshot', 'vault', 'vault')
    $script:ConsistencyWords = @('AppConsistent', 'CrashConsistent', 'FileSystemConsistent')
    $script:ConsistencyOfWord = @('application', 'crash', 'file-system')

    # What the restore-provider-result schema and the README both have to say about them, in this order: the pieces of a sentence that a reader relies on.
    $script:TierRulePhrase = @(
        'first entry whose status is Valid', 'InstantRP gives snapshot', 'HardenedRP gives vault', 'ArchivedRP gives vault',
        'Valid entry of any other type gives unknown', 'no Valid entry gives unavailable', 'order of the entries is never read',
        'reports that tier', 'which tier it read')
    $script:ConsistencyRulePhrase = @(
        'AppConsistent gives application', 'CrashConsistent gives crash', 'FileSystemConsistent gives file-system',
        'any other word gives unknown', 'info finding that names the word')
    $script:TierNativePhrase = @('own word of the service', 'not an enum', 'absent when tier is unavailable')

    # The pre-flight rule of the restore-provider-result contract: when any check is unavailable the restore was never started, so the recovery point and the four
    # timings are null. The sentence is the same in the schema and in the README. The operations null the five members of a valid fixture.
    $script:PreflightRulePhrase = 'When any pre-flight check is unavailable, the recovery point and the four timings must be null'
    $script:PreflightNullMember = @('recoveryPoint', 'requestedAt', 'jobStartedAt', 'jobCompletedAt', 'dataReadyAt')
    $script:NullMemberOperation = @(foreach ($member in $script:PreflightNullMember) { @{ Pointer = '/' + $member; ValueJson = 'null' } })

    # The vocabularies of the stage-descriptor contract, written here a second time on purpose: the schema, the README and these lists must agree.
    $script:Stages = @('protect', 'deploy', 'restore', 'integrity', 'scan', 'functional', 'score', 'respond')
    $script:ScanClasses = @('malware', 'posture', 'threat-intel', 'classification', 'isolation', 'vulnerability', 'egress', 'ai-safety', 'ai-triage')
    $script:StageClasses = @('restore-provider', 'protection-posture', 'twin-builder', 'integrity-check', 'functional-test', 'blueprint-executor', 'respond-step',
        'evidence-exporter', 'scheduler', 'cost-reporter', 'operator-tool', 'metrics-collector', 'score-engine', 'lifecycle-job')
    $script:RoleScopes = @('twin-rg', 'workspace', 'subscription', 'vault', 'source', 'storage', 'key', 'ledger')
    $script:ScanRoleScopes = @('twin-resource-group', 'workspace', 'source-vault', 'storage-account', 'network-manager', 'purview-account', 'container-registry', 'ai-service')
    $script:PrerequisiteKinds = @('defender-plan', 'policy', 'rbac', 'region', 'license', 'customer-config', 'network', 'quota', 'tool')
    $script:CellTypes = @('validation-twin', 'recovery-twin-ephemeral', 'recovery-twin-persistent', 'forensic', 'analytics')
    $script:StageModulesReadme = 'src/manifests/catalog/stage-modules/README.md'

    function Get-RepoText {
        param([Parameter(Mandatory)][string]$Relative)
        Get-Content -LiteralPath (Join-Path $script:RepoRoot $Relative) -Raw -ErrorAction Stop
    }

    function Get-SchemaText {
        param([Parameter(Mandatory)][string]$Relative)
        if (-not $script:SchemaTextCache.ContainsKey($Relative)) {
            $script:SchemaTextCache[$Relative] = Get-RepoText -Relative $Relative
        }
        $script:SchemaTextCache[$Relative]
    }

    function Get-FixtureText {
        param(
            [Parameter(Mandatory)][string]$Topic,
            [Parameter(Mandatory)][string]$Kind,
            [Parameter(Mandatory)][string]$Name
        )
        Get-Content -LiteralPath (Join-Path $script:FixtureRoot $Topic $Kind ($Name + '.json')) -Raw -ErrorAction Stop
    }

    # Test-Json takes the schema as text. A path, or text it cannot parse, makes it say True for every instance.
    function Get-SchemaVerdict {
        param(
            [Parameter(Mandatory)][string]$Json,
            [Parameter(Mandatory)][string]$SchemaText
        )
        $isValid = $Json | Test-Json -Schema $SchemaText -ErrorAction SilentlyContinue -ErrorVariable problems
        [pscustomobject]@{
            IsValid  = [bool]$isValid
            Messages = @($problems | ForEach-Object { $_.Exception.Message })
        }
    }

    function Get-FixtureVerdict {
        param(
            [Parameter(Mandatory)][string]$Topic,
            [Parameter(Mandatory)][string]$Schema,
            [Parameter(Mandatory)][string]$Kind,
            [Parameter(Mandatory)][string]$Name
        )
        $cacheKey = '{0}/{1}/{2}' -f $Topic, $Kind, $Name
        if (-not $script:VerdictCache.ContainsKey($cacheKey)) {
            $script:VerdictCache[$cacheKey] = Get-SchemaVerdict -Json (Get-FixtureText -Topic $Topic -Kind $Kind -Name $Name) -SchemaText (Get-SchemaText -Relative $Schema)
        }
        $script:VerdictCache[$cacheKey]
    }

    # A JsonObject and a JsonArray are enumerable, so a function that returns one hands its members to the pipeline unless the
    # node travels inside a one-element array.
    function Read-JsonNode {
        param([Parameter(Mandatory)][string]$Text)
        , [System.Text.Json.Nodes.JsonNode]::Parse($Text)
    }

    # Keys sorted ordinally, so two copies of a schema compare equal whatever order their members were written in. JsonNode
    # keeps a string as written, where ConvertFrom-Json would turn an ISO date into a DateTime.
    function ConvertTo-CanonicalJson {
        param([AllowNull()]$Node)
        if ($null -eq $Node) { return 'null' }
        if ($Node -is [System.Text.Json.Nodes.JsonObject]) {
            $nameList = [System.Collections.Generic.List[string]]::new()
            foreach ($pair in $Node) { $nameList.Add([string]$pair.Key) }
            $nameArray = $nameList.ToArray()
            [Array]::Sort($nameArray, [System.StringComparer]::Ordinal)
            $parts = foreach ($name in $nameArray) { (ConvertTo-Json -InputObject $name -Compress) + ':' + (ConvertTo-CanonicalJson -Node $Node[$name]) }
            return '{' + (@($parts) -join ',') + '}'
        }
        if ($Node -is [System.Text.Json.Nodes.JsonArray]) {
            $items = foreach ($item in $Node) { ConvertTo-CanonicalJson -Node $item }
            return '[' + (@($items) -join ',') + ']'
        }
        $Node.ToJsonString()
    }

    # The JSON pointers at which two documents differ: a member that only one has, an array element that only one has, and the
    # first node at which the kinds or the values differ.
    function Get-JsonDifference {
        param(
            [AllowNull()]$Left,
            [AllowNull()]$Right,
            [string]$Pointer = ''
        )
        $found = [System.Collections.Generic.List[string]]::new()
        if ($Left -is [System.Text.Json.Nodes.JsonObject] -and $Right -is [System.Text.Json.Nodes.JsonObject]) {
            $names = [System.Collections.Generic.SortedSet[string]]::new([System.StringComparer]::Ordinal)
            foreach ($pair in $Left) { [void]$names.Add([string]$pair.Key) }
            foreach ($pair in $Right) { [void]$names.Add([string]$pair.Key) }
            foreach ($name in $names) {
                $childPointer = $Pointer + '/' + $name.Replace('~', '~0').Replace('/', '~1')
                if ($Left.ContainsKey($name) -and $Right.ContainsKey($name)) {
                    foreach ($difference in @(Get-JsonDifference -Left $Left[$name] -Right $Right[$name] -Pointer $childPointer)) { $found.Add($difference) }
                }
                else { $found.Add($childPointer) }
            }
            return $found.ToArray()
        }
        if ($Left -is [System.Text.Json.Nodes.JsonArray] -and $Right -is [System.Text.Json.Nodes.JsonArray]) {
            $longest = [Math]::Max($Left.Count, $Right.Count)
            for ($index = 0; $index -lt $longest; $index++) {
                $childPointer = '{0}/{1}' -f $Pointer, $index
                if ($index -ge $Left.Count -or $index -ge $Right.Count) { $found.Add($childPointer); continue }
                foreach ($difference in @(Get-JsonDifference -Left $Left[$index] -Right $Right[$index] -Pointer $childPointer)) { $found.Add($difference) }
            }
            return $found.ToArray()
        }
        if (-not [string]::Equals((ConvertTo-CanonicalJson -Node $Left), (ConvertTo-CanonicalJson -Node $Right), [System.StringComparison]::Ordinal)) { $found.Add($Pointer) }
        $found.ToArray()
    }

    # Sets or drops members at JSON pointers: @{ Pointer = '/stage'; ValueJson = '"archive"' } or @{ Pointer = '/coverage'; Drop = $true }.
    function Edit-JsonText {
        param(
            [Parameter(Mandatory)][string]$Json,
            [Parameter(Mandatory)][hashtable[]]$Operation
        )
        $root = [System.Text.Json.Nodes.JsonNode]::Parse($Json)
        foreach ($step in $Operation) {
            $segments = @($step.Pointer.Substring(1).Split('/') | ForEach-Object { $_.Replace('~1', '/').Replace('~0', '~') })
            $parent = $root
            for ($index = 0; $index -lt ($segments.Count - 1); $index++) {
                # An if used as a value would hand the members of a JsonObject to the pipeline, so each branch assigns.
                if ($parent -is [System.Text.Json.Nodes.JsonArray]) { $parent = $parent[[int]$segments[$index]] }
                else { $parent = $parent[$segments[$index]] }
            }
            $last = $segments[$segments.Count - 1]
            $drop = $step.ContainsKey('Drop') -and $step.Drop
            if ($parent -is [System.Text.Json.Nodes.JsonArray]) {
                if ($drop) { $parent.RemoveAt([int]$last) }
                else { $parent[[int]$last] = [System.Text.Json.Nodes.JsonNode]::Parse($step.ValueJson) }
            }
            else {
                if ($drop) { [void]$parent.Remove($last) }
                else { $parent[$last] = [System.Text.Json.Nodes.JsonNode]::Parse($step.ValueJson) }
            }
        }
        $root.ToJsonString()
    }

    function ConvertTo-JsonString {
        param([Parameter(Mandatory)][AllowEmptyString()][string]$Value)
        ConvertTo-Json -InputObject $Value -Compress
    }

    # The node at a path of member names and array indexes, or $null when the path is not there.
    function Get-JsonNodeAt {
        param(
            [AllowNull()]$Node,
            [Parameter(Mandatory)][object[]]$Path
        )
        $current = $Node
        foreach ($step in $Path) {
            if ($null -eq $current) { return $null }
            if ($current -is [System.Text.Json.Nodes.JsonArray]) {
                if ($step -isnot [int] -or $step -ge $current.Count) { return $null }
                $current = $current[[int]$step]
            }
            elseif ($current -is [System.Text.Json.Nodes.JsonObject]) {
                if (-not $current.ContainsKey([string]$step)) { return $null }
                $current = $current[[string]$step]
            }
            else { return $null }
        }
        , $current
    }

    function Get-JsonStringList {
        param([AllowNull()]$Node)
        if ($Node -isnot [System.Text.Json.Nodes.JsonArray]) { return @() }
        @(foreach ($item in $Node) { $item.ToString() })
    }

    function Get-SchemaNode {
        param([Parameter(Mandatory)][string]$Relative)
        Read-JsonNode -Text (Get-SchemaText -Relative $Relative)
    }

    function Get-DefinitionNode {
        param(
            [Parameter(Mandatory)][string]$Relative,
            [Parameter(Mandatory)][string]$Name
        )
        Get-JsonNodeAt -Node (Get-SchemaNode -Relative $Relative) -Path @('$defs', $Name)
    }

    function Get-DefinitionCanonical {
        param(
            [Parameter(Mandatory)][string]$Relative,
            [Parameter(Mandatory)][string]$Name
        )
        ConvertTo-CanonicalJson -Node (Get-DefinitionNode -Relative $Relative -Name $Name)
    }

    function Get-DefinitionName {
        param([Parameter(Mandatory)][string]$Relative)
        $definitions = Get-JsonNodeAt -Node (Get-SchemaNode -Relative $Relative) -Path @('$defs')
        if ($null -eq $definitions) { return @() }
        @(foreach ($pair in $definitions) { [string]$pair.Key })
    }

    # The schema with some top-level members taken out, canonical: the part of a copy that must stay equal to its source.
    function Get-RootCanonical {
        param(
            [Parameter(Mandatory)][string]$Relative,
            [string[]]$Without = @()
        )
        $root = Get-SchemaNode -Relative $Relative
        foreach ($name in $Without) { [void]$root.Remove($name) }
        ConvertTo-CanonicalJson -Node $root
    }

    function Get-OrdinalSorted {
        param([AllowNull()][string[]]$Value)
        $copy = [string[]]@($Value)
        [Array]::Sort($copy, [System.StringComparer]::Ordinal)
        $copy
    }

    function Get-JsonKeyList {
        param([AllowNull()]$Node)
        if ($Node -isnot [System.Text.Json.Nodes.JsonObject]) { return @() }
        Get-OrdinalSorted -Value @(foreach ($pair in $Node) { [string]$pair.Key })
    }

    # The JSON text of one member of a schema node, or a plain word when the member is absent, so that a failed assertion names what is
    # wrong (a missing closure) and does not throw on a null.
    function Get-JsonMemberText {
        param([AllowNull()]$Node, [Parameter(Mandatory)][string]$Name)
        if ($Node -isnot [System.Text.Json.Nodes.JsonObject]) { return '<not an object>' }
        $member = $Node[$Name]
        if ($null -eq $member) { return '<absent>' }
        $member.ToJsonString()
    }

    function Get-SchemaReference {
        param([AllowNull()]$Node)
        if ($Node -is [System.Text.Json.Nodes.JsonObject]) {
            foreach ($pair in $Node) {
                if ([string]::Equals([string]$pair.Key, '$ref', [System.StringComparison]::Ordinal) -and $null -ne $pair.Value) { $pair.Value.ToString() }
                Get-SchemaReference -Node $pair.Value
            }
        }
        elseif ($Node -is [System.Text.Json.Nodes.JsonArray]) {
            foreach ($item in $Node) { Get-SchemaReference -Node $item }
        }
    }

    # True when a word is a token of the restore-provider-result contract tierNative: the same pattern as the schema, so that the rule and the schema cannot disagree.
    function Test-TierNativeWord {
        param([AllowNull()][string]$Word)
        if ([string]::IsNullOrEmpty($Word)) { return $false }
        [regex]::IsMatch($Word, $script:TierNativePattern, [System.Text.RegularExpressions.RegexOptions]::CultureInvariant)
    }

    # A recovery point of Azure Backup carries one tier entry per tier. The first entry whose status is Valid, taken in the order of
    # TierPrecedence, decides: it gives its tier of TierOfPrecedence and its own type as the native word. A Valid entry of another type gives
    # unknown, with its type as the native word when that is a token (when several are Valid, the first in ordinal order, so that the order
    # of the entries is never read); no Valid entry gives unavailable and no native word. Ordinal, so a culture such as Turkish cannot
    # change the answer.
    function Get-RecoveryPointTier {
        param([AllowNull()][object[]]$TierDetails)
        $validTypes = [System.Collections.Generic.List[string]]::new()
        foreach ($entry in @($TierDetails)) {
            if ($null -eq $entry) { continue }
            $status = $entry.PSObject.Properties['status']
            $type = $entry.PSObject.Properties['type']
            if ($null -eq $status -or $null -eq $type) { continue }
            if ([string]::Equals([string]$status.Value, 'Valid', [System.StringComparison]::Ordinal)) { $validTypes.Add([string]$type.Value) }
        }
        for ($index = 0; $index -lt $script:TierPrecedence.Count; $index++) {
            foreach ($validType in $validTypes) {
                if ([string]::Equals($validType, $script:TierPrecedence[$index], [System.StringComparison]::Ordinal)) {
                    return [pscustomobject]@{ Tier = $script:TierOfPrecedence[$index]; TierNative = $script:TierPrecedence[$index] }
                }
            }
        }
        if ($validTypes.Count -eq 0) { return [pscustomobject]@{ Tier = 'unavailable'; TierNative = $null } }
        $words = [string[]]@($validTypes | Where-Object { Test-TierNativeWord -Word $_ })
        [Array]::Sort($words, [System.StringComparer]::Ordinal)
        [pscustomobject]@{ Tier = 'unknown'; TierNative = $(if ($words.Count -gt 0) { $words[0] } else { $null }) }
    }

    # What a derivation gives, in the form that the oracle states it: the tier, a slash and the native word (<none> when there is none).
    function Format-DerivedTier {
        param([Parameter(Mandatory)]$Derived)
        '{0} / {1}' -f $Derived.Tier, $(if ($null -eq $Derived.TierNative) { '<none>' } else { $Derived.TierNative })
    }

    # The edits that give a valid fixture the tier and the native word of a derivation (no tierNative member when there is no native word).
    function Get-DerivationOperation {
        param([Parameter(Mandatory)]$Derived)
        $operation = @(@{ Pointer = '/recoveryPoint/tier'; ValueJson = (ConvertTo-JsonString -Value $Derived.Tier) })
        if ($null -eq $Derived.TierNative) { $operation += @{ Pointer = '/recoveryPoint/tierNative'; Drop = $true } }
        else { $operation += @{ Pointer = '/recoveryPoint/tierNative'; ValueJson = (ConvertTo-JsonString -Value $Derived.TierNative) } }
        , $operation
    }

    # The consistency of the contract that a recoveryPointType word of Azure Backup gives, and the word that the provider names in an info
    # finding when the word is not one of the three (null when it adds none). Ordinal, so a culture cannot change the answer.
    function Get-RecoveryPointConsistency {
        param([AllowNull()][string]$Word)
        for ($index = 0; $index -lt $script:ConsistencyWords.Count; $index++) {
            if ([string]::Equals($Word, $script:ConsistencyWords[$index], [System.StringComparison]::Ordinal)) {
                return [pscustomobject]@{ Consistency = $script:ConsistencyOfWord[$index]; FindingNames = $null }
            }
        }
        [pscustomobject]@{ Consistency = 'unknown'; FindingNames = $(if ([string]::IsNullOrEmpty($Word)) { $null } else { $Word }) }
    }

    # The phrases that a text lacks or has out of order (each has to come after the one before it).
    function Get-PhraseProblem {
        param([Parameter(Mandatory)][string]$Text, [Parameter(Mandatory)][string[]]$Phrase)
        $position = -1
        foreach ($item in $Phrase) {
            $found = $Text.IndexOf($item, [System.StringComparison]::Ordinal)
            if ($found -lt 0) { 'lacks: ' + $item; continue }
            if ($found -lt $position) { 'has out of order: ' + $item; continue }
            $position = $found
        }
    }

    # What the tier rule of the restore-provider-result contract has to say in the schema and in the README alike: the order of the tiers, as the rule code tries them,
    # and every sentence of the rule, each after the one before it.
    function Get-TierRuleProblem {
        param([Parameter(Mandatory)][string]$Text)
        $order = [regex]::Match($Text, 'in the order (\w+), (\w+), (\w+);', [System.Text.RegularExpressions.RegexOptions]::CultureInvariant)
        if (-not $order.Success) { 'names no order of the tiers (in the order InstantRP, HardenedRP, ArchivedRP;)' }
        elseif ((@($order.Groups[1].Value, $order.Groups[2].Value, $order.Groups[3].Value) -join ', ') -cne ($script:TierPrecedence -join ', ')) {
            'names the order {0}, and the rule code tries {1}' -f ((@($order.Groups[1].Value, $order.Groups[2].Value, $order.Groups[3].Value)) -join ', '), ($script:TierPrecedence -join ', ')
        }
        Get-PhraseProblem -Text $Text -Phrase $script:TierRulePhrase
    }

    # The description of one member of the recovery point of the restore-provider-result contract: empty when the member or its description is not there, so that a test
    # names the sentence that is missing and does not throw on a null.
    function Get-RecoveryPointDescription {
        param([Parameter(Mandatory)][ValidateSet('tier', 'tierNative', 'consistency')][string]$Member)
        $node = Get-JsonNodeAt -Node (Get-DefinitionNode -Relative $script:ProviderSchema -Name 'recoveryPoint') -Path @('properties', $Member, 'description')
        if ($null -eq $node) { return '' }
        $node.ToString()
    }

    # A value that one of the five members of the pre-flight rule can hold when it is not null: the recovery point of a valid fixture, or a
    # timestamp.
    function Get-NonNullMemberJson {
        param([Parameter(Mandatory)][string]$Member)
        if ($Member -ceq 'recoveryPoint') {
            $minimal = Read-JsonNode -Text (Get-FixtureText -Topic 'restore-provider-result' -Kind 'valid' -Name 'provider-minimal')
            return $minimal['recoveryPoint'].ToJsonString()
        }
        '"2026-10-22T08:00:00Z"'
    }

    # The verdict of a valid descriptor fixture after some edits.
    function Test-DescriptorVariant {
        param(
            [Parameter(Mandatory)][string]$Base,
            [Parameter(Mandatory)][hashtable[]]$Operation
        )
        $json = Edit-JsonText -Json (Get-FixtureText -Topic 'stage-module-descriptor' -Kind 'valid' -Name $Base) -Operation $Operation
        (Get-SchemaVerdict -Json $json -SchemaText (Get-SchemaText -Relative $script:DescriptorSchema)).IsValid
    }

    function Get-TextLine {
        param([Parameter(Mandatory)][AllowEmptyString()][string]$Text)
        @($Text -split '\r?\n')
    }

    # The cells of the table rows under a heading (the heading line starts with the text given), up to the end of that table. The
    # separator row and the header row are left out.
    function Get-MarkdownTableRow {
        param(
            [Parameter(Mandatory)][string]$Text,
            [Parameter(Mandatory)][string]$Heading
        )
        $inSection = $false
        $headerSeen = $false
        foreach ($line in (Get-TextLine -Text $Text)) {
            if ($line.StartsWith('#', [System.StringComparison]::Ordinal)) {
                if ($inSection) { break }
                $inSection = $line.Trim().StartsWith($Heading, [System.StringComparison]::Ordinal)
                continue
            }
            if (-not $inSection) { continue }
            if (-not $line.StartsWith('|', [System.StringComparison]::Ordinal)) {
                if ($headerSeen) { break }
                continue
            }
            if ($line -match '^\|[\s:|-]+\|\s*$') { continue }
            if (-not $headerSeen) { $headerSeen = $true; continue }
            , @(($line.Trim().Trim('|') -split '\|') | ForEach-Object { $_.Trim() })
        }
    }

    function Get-MarkdownTableHeader {
        param(
            [Parameter(Mandatory)][string]$Text,
            [Parameter(Mandatory)][string]$Heading
        )
        $inSection = $false
        foreach ($line in (Get-TextLine -Text $Text)) {
            if ($line.StartsWith('#', [System.StringComparison]::Ordinal)) {
                if ($inSection) { break }
                $inSection = $line.Trim().StartsWith($Heading, [System.StringComparison]::Ordinal)
                continue
            }
            if ($inSection -and $line.StartsWith('|', [System.StringComparison]::Ordinal)) {
                return , @(($line.Trim().Trim('|') -split '\|') | ForEach-Object { $_.Trim() })
            }
        }
        , @()
    }

    # The code spans (between backticks) of one text, in order.
    function Get-CodeSpan {
        param([Parameter(Mandatory)][AllowEmptyString()][string]$Text)
        @([regex]::Matches($Text, '`([^`]+)`') | ForEach-Object { $_.Groups[1].Value })
    }

    # What the description of a measurement value has to say about the utc rule, each phrase after the one before it.
    $script:UtcValuePhrase = @('ISO 8601 UTC string', 'zone is the letter Z', 'is compared exactly', 'A string with any other unit is refused')

    # One measurement whose unit and value are the given JSON text (the word absent leaves the member out). The name, the source and the time
    # are valid, so that a refusal can come only from the unit and the value.
    function Get-MeasurementJson {
        param(
            [Parameter(Mandatory)][string]$UnitJson,
            [Parameter(Mandatory)][string]$ValueJson
        )
        $members = [System.Collections.Generic.List[string]]::new()
        $members.Add('"name":"restore.job.started"')
        if (-not [string]::Equals($ValueJson, 'absent', [System.StringComparison]::Ordinal)) { $members.Add('"value":' + $ValueJson) }
        if (-not [string]::Equals($UnitJson, 'absent', [System.StringComparison]::Ordinal)) { $members.Add('"unit":' + $UnitJson) }
        $members.Add('"source":"platform"')
        $members.Add('"observedAt":"2026-10-22T08:00:12Z"')
        '{' + ($members -join ',') + '}'
    }

    # A valid fixture of a contract whose list of measurements is replaced by that one measurement.
    function Get-MeasurementDocument {
        param(
            [Parameter(Mandatory)][string]$Topic,
            [Parameter(Mandatory)][string]$Base,
            [Parameter(Mandatory)][string]$List,
            [Parameter(Mandatory)][string]$UnitJson,
            [Parameter(Mandatory)][string]$ValueJson
        )
        $measurement = Get-MeasurementJson -UnitJson $UnitJson -ValueJson $ValueJson
        Edit-JsonText -Json (Get-FixtureText -Topic $Topic -Kind 'valid' -Name $Base) -Operation @(@{ Pointer = $List; ValueJson = ('[' + $measurement + ']') })
    }
}

Describe 'Schema files' -ForEach $script:Topics {

    It '<Contract>: the schema file exists, parses and names draft 2020-12' {
        $document = Get-SchemaText -Relative $Schema | ConvertFrom-Json -Depth 50 -ErrorAction Stop
        $document.'$schema' | Should -Be 'https://json-schema.org/draft/2020-12/schema'
        $document.type | Should -Be 'object'
    }

    It '<Contract>: $id is the raw repository form of its own path' {
        $document = Get-SchemaText -Relative $Schema | ConvertFrom-Json -Depth 50
        [string]::Equals([string]$document.'$id', ($script:IdPrefix + $Schema), [System.StringComparison]::Ordinal) |
            Should -BeTrue -Because "the plan reads the `$id of a new schema as $($script:IdPrefix)<repo-relative path>"
    }

    It '<Contract>: Test-Json reads the schema (an unreadable one would accept anything)' {
        $verdict = Get-SchemaVerdict -Json '[]' -SchemaText (Get-SchemaText -Relative $Schema)
        $verdict.Messages | Should -Not -Contain 'Cannot parse the JSON schema.'
        $verdict.IsValid | Should -BeFalse -Because 'every contract is an object, so an array must be refused'
    }

    It '<Contract>: is self-contained, every $ref is a definition of the same file' {
        $references = @(Get-SchemaReference -Node (Get-SchemaNode -Relative $Schema))
        $definitions = @(Get-DefinitionName -Relative $Schema)
        $broken = foreach ($reference in $references) {
            $target = [regex]::Match($reference, '\A#/\$defs/([A-Za-z0-9]+)\z')
            if (-not $target.Success -or $target.Groups[1].Value -cnotin $definitions) { $reference }
        }
        @($broken) | Should -BeNullOrEmpty -Because 'a cross-file $ref is not resolved, so every copy is kept inline and a test keeps the copies equal'
    }

    It '<Contract>: has no definition that nothing uses' {
        $references = @(Get-SchemaReference -Node (Get-SchemaNode -Relative $Schema))
        $unused = foreach ($definition in @(Get-DefinitionName -Relative $Schema)) {
            if (('#/$defs/' + $definition) -cnotin $references) { $definition }
        }
        @($unused) | Should -BeNullOrEmpty
    }
}

Describe 'Fixture folders' -ForEach $script:FolderCases {

    It '<Topic>: holds valid and invalid fixtures' {
        @($ValidOnDisk).Count | Should -BeGreaterThan 0
        @($OnDisk).Count | Should -BeGreaterThan 0
    }

    It '<Topic>: every invalid fixture has a declared control and offender' {
        @($OnDisk | Where-Object { $_ -cnotin $Declared }) | Should -BeNullOrEmpty
    }

    It '<Topic>: every declared invalid fixture exists' {
        @($Declared | Where-Object { $_ -cnotin $OnDisk }) | Should -BeNullOrEmpty
    }
}

Describe 'Valid fixtures' {

    It 'accepts <Label>' -ForEach $script:ValidCases {
        $verdict = Get-FixtureVerdict -Topic $Topic -Schema $Schema -Kind 'valid' -Name $Fixture
        $verdict.IsValid | Should -BeTrue -Because ($verdict.Messages -join '; ')
    }
}

Describe 'Invalid fixtures break exactly one rule' {

    It 'refuses <Label>' -ForEach $script:InvalidCases {
        $verdict = Get-FixtureVerdict -Topic $Topic -Schema $Schema -Kind 'invalid' -Name $Fixture
        $verdict.IsValid | Should -BeFalse
    }

    It 'accepts the control <ControlLabel> of <Label>' -ForEach $script:InvalidCases {
        $verdict = Get-FixtureVerdict -Topic $Topic -Schema $Schema -Kind 'valid' -Name $Control
        $verdict.IsValid | Should -BeTrue -Because ($verdict.Messages -join '; ')
    }

    It 'differs from its control only at <Offender> in <Label>' -ForEach $script:InvalidCases {
        $controlNode = Read-JsonNode -Text (Get-FixtureText -Topic $Topic -Kind 'valid' -Name $Control)
        $brokenNode = Read-JsonNode -Text (Get-FixtureText -Topic $Topic -Kind 'invalid' -Name $Fixture)
        $differences = @(Get-JsonDifference -Left $controlNode -Right $brokenNode)
        $differences.Count | Should -BeGreaterThan 0 -Because 'a fixture equal to its control proves nothing'
        if ($Subtree) {
            $outside = @($differences | Where-Object { -not ([string]::Equals($_, $Offender, [System.StringComparison]::Ordinal) -or $_.StartsWith($Offender + '/', [System.StringComparison]::Ordinal)) })
            $outside | Should -BeNullOrEmpty
        }
        else {
            $differences | Should -HaveCount 1
            $differences[0] | Should -BeExactly $Offender
        }
    }
}

Describe 'Fixture hygiene' {

    It 'holds only synthetic values: the zero GUID and example hosts' {
        $offenders = foreach ($file in @(Get-ChildItem -LiteralPath $script:FixtureRoot -Recurse -Filter '*.json' -File)) {
            $text = Get-Content -LiteralPath $file.FullName -Raw
            foreach ($found in [regex]::Matches($text, '[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}')) {
                if (-not [string]::Equals($found.Value, $script:ZeroGuid, [System.StringComparison]::Ordinal)) { '{0}: a GUID that is not the zero GUID' -f $file.Name }
            }
            foreach ($found in [regex]::Matches($text, 'https?://([^/"\s]+)')) {
                if ($found.Groups[1].Value -cnotmatch '(\.example(\.com)?\z)|\Ajson-schema\.org\z|\Araw\.githubusercontent\.com\z') { '{0}: a host that is not an example host' -f $file.Name }
            }
        }
        @($offenders) | Should -BeNullOrEmpty
    }

    It 'names no vendor in a fixture, a schema, the catalog or its README' {
        $paths = @(Get-ChildItem -LiteralPath $script:FixtureRoot -Recurse -File | ForEach-Object { $_.FullName })
        $paths += @(
            foreach ($relative in @($script:ResultSchema, $script:ProviderSchema, $script:EnvelopeSchema, $script:EntrySchema, $script:DescriptorSchema,
                    'src/manifests/catalog/stage-modules/README.md')) {
                Join-Path $script:RepoRoot $relative
            })
        $offenders = foreach ($path in $paths) {
            if (-not (Test-Path -LiteralPath $path)) { continue }
            if ([regex]::IsMatch((Get-Content -LiteralPath $path -Raw), 'litware|tailspin|proseware|wingtip', [System.Text.RegularExpressions.RegexOptions]::IgnoreCase -bor [System.Text.RegularExpressions.RegexOptions]::CultureInvariant)) {
                [System.IO.Path]::GetFileName($path)
            }
        }
        @($offenders) | Should -BeNullOrEmpty
    }
}

Describe 'the stage-result contract stage module result' {

    It 'is a oneOf of exactly a native branch and a legacy branch, and has no anyOf' {
        $root = Get-SchemaNode -Relative $script:ResultSchema
        $branches = Get-JsonNodeAt -Node $root -Path @('oneOf')
        ($null -eq $branches) | Should -BeFalse -Because 'the root must hold a oneOf: the two branches fix schemaVersion at different values, so a result matches exactly one'
        $branches.Count | Should -Be 2
        @(foreach ($branch in $branches) { $branch['$ref'].ToString() }) | Should -Be @('#/$defs/nativeResult', '#/$defs/legacyScanResult')
        $root.ContainsKey('anyOf') | Should -BeFalse
    }

    It 'the native branch is closed and requires the members of the contract' {
        $native = Get-DefinitionNode -Relative $script:ResultSchema -Name 'nativeResult'
        Get-JsonMemberText -Node $native -Name 'additionalProperties' | Should -BeExactly 'false'
        Get-OrdinalSorted -Value (Get-JsonStringList -Node $native['required']) |
            Should -Be (Get-OrdinalSorted -Value @('schemaVersion', 'stage', 'module', 'mode', 'required', 'startedAt', 'completedAt', 'durationMs', 'coverage', 'findings', 'measurements'))
    }

    It 'the native branch takes evidence and cost and has no scores' {
        $native = Get-DefinitionNode -Relative $script:ResultSchema -Name 'nativeResult'
        Get-JsonKeyList -Node $native['properties'] |
            Should -Be (Get-OrdinalSorted -Value @('schemaVersion', 'stage', 'module', 'mode', 'required', 'startedAt', 'completedAt', 'durationMs', 'coverage', 'findings', 'measurements', 'evidence', 'cost'))
    }

    It 'names exactly the eight stages' {
        $stages = Get-JsonNodeAt -Node (Get-DefinitionNode -Relative $script:ResultSchema -Name 'nativeResult') -Path @('properties', 'stage', 'enum')
        Get-JsonStringList -Node $stages | Should -Be @('protect', 'deploy', 'restore', 'integrity', 'scan', 'functional', 'score', 'respond')
    }

    It 'covers every definition of the scan-result schema' {
        Get-OrdinalSorted -Value @(Get-DefinitionName -Relative $script:ScanResultSchema) |
            Should -Be (Get-OrdinalSorted -Value @('engine', 'coverage', 'scope', 'severity', 'category', 'finding', 'scores', 'evidence', 'cost'))
    }

    It 'keeps the shared definition <DefinitionName> equal to the scan-result contract definition' -ForEach @(
        @{ DefinitionName = 'coverage' }
        @{ DefinitionName = 'scope' }
        @{ DefinitionName = 'severity' }
        @{ DefinitionName = 'evidence' }
        @{ DefinitionName = 'finding' }
    ) {
        Get-DefinitionCanonical -Relative $script:ResultSchema -Name $DefinitionName |
            Should -BeExactly (Get-DefinitionCanonical -Relative $script:ScanResultSchema -Name $DefinitionName)
    }

    It 'the native category is the eleven scan-result categories and the six new ones' {
        $source = Get-JsonStringList -Node (Get-JsonNodeAt -Node (Get-DefinitionNode -Relative $script:ScanResultSchema -Name 'category') -Path @('enum'))
        $native = Get-JsonStringList -Node (Get-JsonNodeAt -Node (Get-DefinitionNode -Relative $script:ResultSchema -Name 'category') -Path @('enum'))
        $source.Count | Should -Be 11
        $native | Should -Be (@($source) + @('integrity', 'availability', 'performance', 'configuration', 'recovery', 'compliance'))
    }

    It 'the native cost is the scan-result contract cost plus measuredUsd, a number of at least 0' {
        $expected = Get-DefinitionNode -Relative $script:ScanResultSchema -Name 'cost'
        $expected['properties']['measuredUsd'] = Read-JsonNode -Text '{ "type": "number", "minimum": 0 }'
        ConvertTo-CanonicalJson -Node $expected | Should -BeExactly (Get-DefinitionCanonical -Relative $script:ResultSchema -Name 'cost')
    }

    It 'the legacy definition <Legacy> restates the scan-result contract definition <Source>' -ForEach @(
        @{ Source = 'engine'; Legacy = 'legacyEngine' }
        @{ Source = 'finding'; Legacy = 'legacyFinding' }
        @{ Source = 'category'; Legacy = 'legacyCategory' }
        @{ Source = 'scores'; Legacy = 'legacyScores' }
        @{ Source = 'cost'; Legacy = 'legacyCost' }
    ) {
        $text = Get-DefinitionCanonical -Relative $script:ResultSchema -Name $Legacy
        foreach ($suffix in @('Engine', 'Finding', 'Category', 'Scores', 'Cost')) { $text = $text.Replace('#/$defs/legacy' + $suffix, '#/$defs/' + $suffix.ToLowerInvariant()) }
        $text | Should -BeExactly (Get-DefinitionCanonical -Relative $script:ScanResultSchema -Name $Source)
    }

    It 'the legacy branch is the scan-result contract root: the same members and the same rules' {
        $text = ConvertTo-CanonicalJson -Node (Get-DefinitionNode -Relative $script:ResultSchema -Name 'legacyScanResult')
        foreach ($suffix in @('Engine', 'Finding', 'Category', 'Scores', 'Cost')) { $text = $text.Replace('#/$defs/legacy' + $suffix, '#/$defs/' + $suffix.ToLowerInvariant()) }
        $text | Should -BeExactly (Get-RootCanonical -Relative $script:ScanResultSchema -Without @('$schema', '$id', 'title', 'description', '$defs'))
    }

    It 'accepts the measurement name <MeasureName>' -ForEach @(
        @{ MeasureName = 'restore.job.duration' }
        @{ MeasureName = 'restore.recoverypoint.age' }
        @{ MeasureName = 'replication.rpo' }
        @{ MeasureName = 'a.b' }
        @{ MeasureName = 'app.ready' }
        @{ MeasureName = 'a1.b2.c3' }
    ) {
        $json = Edit-JsonText -Json (Get-FixtureText -Topic 'stage-module-result' -Kind 'valid' -Name 'native-minimal') -Operation @(@{ Pointer = '/measurements/0/name'; ValueJson = (ConvertTo-JsonString -Value $MeasureName) })
        (Get-SchemaVerdict -Json $json -SchemaText (Get-SchemaText -Relative $script:ResultSchema)).IsValid | Should -BeTrue
    }

    It 'refuses the measurement name <Shown>' -ForEach @(
        @{ Shown = 'Foo.bar'; MeasureName = 'Foo.bar' }
        @{ Shown = 'foo, one segment'; MeasureName = 'foo' }
        @{ Shown = 'foo. with an empty segment'; MeasureName = 'foo.' }
        @{ Shown = '.foo with a leading dot'; MeasureName = '.foo' }
        @{ Shown = 'foo..bar with an empty segment'; MeasureName = 'foo..bar' }
        @{ Shown = 'foo.Bar with an uppercase letter'; MeasureName = 'foo.Bar' }
        @{ Shown = '1foo.bar with a leading digit'; MeasureName = '1foo.bar' }
        @{ Shown = 'foo-bar.baz with a dash'; MeasureName = 'foo-bar.baz' }
        @{ Shown = 'foo.bar_baz with an underscore'; MeasureName = 'foo.bar_baz' }
        @{ Shown = 'foo.bar followed by a space'; MeasureName = 'foo.bar ' }
        @{ Shown = 'foo.bar followed by a line feed'; MeasureName = "foo.bar`n" }
        @{ Shown = 'a segment of an Arabic-Indic digit'; MeasureName = ('foo.' + [char]0x0661) }
        @{ Shown = 'the empty string'; MeasureName = '' }
    ) {
        $json = Edit-JsonText -Json (Get-FixtureText -Topic 'stage-module-result' -Kind 'valid' -Name 'native-minimal') -Operation @(@{ Pointer = '/measurements/0/name'; ValueJson = (ConvertTo-JsonString -Value $MeasureName) })
        (Get-SchemaVerdict -Json $json -SchemaText (Get-SchemaText -Relative $script:ResultSchema)).IsValid | Should -BeFalse
    }

    It 'accepts each of the eight stages and no ninth one' {
        $stages = @('protect', 'deploy', 'restore', 'integrity', 'scan', 'functional', 'score', 'respond')
        $schemaText = Get-SchemaText -Relative $script:ResultSchema
        $base = Get-FixtureText -Topic 'stage-module-result' -Kind 'valid' -Name 'native-minimal'
        $wrong = foreach ($candidate in ($stages + @('archive', 'Protect', '', 'security-scan', 'stage-2'))) {
            $json = Edit-JsonText -Json $base -Operation @(@{ Pointer = '/stage'; ValueJson = (ConvertTo-JsonString -Value $candidate) })
            $isValid = (Get-SchemaVerdict -Json $json -SchemaText $schemaText).IsValid
            if ($isValid -ne ($stages -ccontains $candidate)) { 'stage "{0}" is {1}' -f $candidate, $(if ($isValid) { 'accepted' } else { 'refused' }) }
        }
        @($wrong) | Should -BeNullOrEmpty
    }

    It 'accepts the five severities and the seventeen categories and nothing else' {
        $schemaText = Get-SchemaText -Relative $script:ResultSchema
        $base = Get-FixtureText -Topic 'stage-module-result' -Kind 'valid' -Name 'native-minimal'
        $severities = @('critical', 'high', 'medium', 'low', 'info')
        $categories = @('malware', 'posture', 'threat-intel', 'classification', 'isolation', 'vulnerability', 'secret', 'anomaly', 'policy', 'ai-safety', 'advisory',
            'integrity', 'availability', 'performance', 'configuration', 'recovery', 'compliance')
        $wrong = [System.Collections.Generic.List[string]]::new()
        foreach ($candidate in ($severities + @('urgent', 'Critical', ''))) {
            $json = Edit-JsonText -Json $base -Operation @(@{ Pointer = '/findings/0/severity'; ValueJson = (ConvertTo-JsonString -Value $candidate) })
            if ((Get-SchemaVerdict -Json $json -SchemaText $schemaText).IsValid -ne ($severities -ccontains $candidate)) { $wrong.Add('severity "{0}"' -f $candidate) }
        }
        foreach ($candidate in ($categories + @('virus', 'Integrity', ''))) {
            # An advisory finding must be info, so the severity moves with the category.
            $json = Edit-JsonText -Json $base -Operation @(@{ Pointer = '/findings/0/category'; ValueJson = (ConvertTo-JsonString -Value $candidate) }, @{ Pointer = '/findings/0/severity'; ValueJson = '"info"' })
            if ((Get-SchemaVerdict -Json $json -SchemaText $schemaText).IsValid -ne ($categories -ccontains $candidate)) { $wrong.Add('category "{0}"' -f $candidate) }
        }
        $wrong | Should -BeNullOrEmpty
    }

    It 'accepts the three measurement sources and the four maturities and nothing else' {
        $schemaText = Get-SchemaText -Relative $script:ResultSchema
        $base = Get-FixtureText -Topic 'stage-module-result' -Kind 'valid' -Name 'native-minimal'
        $sources = @('platform', 'forge-timer', 'in-guest')
        $maturities = @('ga', 'preview', 'oss', 'planned')
        $wrong = [System.Collections.Generic.List[string]]::new()
        foreach ($candidate in ($sources + @('agent', 'Platform', ''))) {
            $json = Edit-JsonText -Json $base -Operation @(@{ Pointer = '/measurements/0/source'; ValueJson = (ConvertTo-JsonString -Value $candidate) })
            if ((Get-SchemaVerdict -Json $json -SchemaText $schemaText).IsValid -ne ($sources -ccontains $candidate)) { $wrong.Add('source "{0}"' -f $candidate) }
        }
        foreach ($candidate in ($maturities + @('beta', 'GA', ''))) {
            $json = Edit-JsonText -Json $base -Operation @(@{ Pointer = '/module'; ValueJson = ('{{"id":"example-integrity-check","version":"0.1.0","maturity":{0}}}' -f (ConvertTo-JsonString -Value $candidate)) })
            if ((Get-SchemaVerdict -Json $json -SchemaText $schemaText).IsValid -ne ($maturities -ccontains $candidate)) { $wrong.Add('maturity "{0}"' -f $candidate) }
        }
        $wrong | Should -BeNullOrEmpty
    }

    It 'checks the timestamps, the duration and the arrays' {
        $schemaText = Get-SchemaText -Relative $script:ResultSchema
        $base = Get-FixtureText -Topic 'stage-module-result' -Kind 'valid' -Name 'native-minimal'
        $cases = @(
            @{ Pointer = '/startedAt'; ValueJson = '"2026-10-22T08:00:00.123Z"'; Valid = $true }
            @{ Pointer = '/startedAt'; ValueJson = '"2026-10-22T08:00:00+02:00"'; Valid = $true }
            @{ Pointer = '/startedAt'; ValueJson = '"2026-10-22T08:00:00.1234567-07:00"'; Valid = $true }
            @{ Pointer = '/startedAt'; ValueJson = '"2026-10-22"'; Valid = $false }
            @{ Pointer = '/startedAt'; ValueJson = '"2026-10-22 08:00:00Z"'; Valid = $false }
            @{ Pointer = '/startedAt'; ValueJson = '"2026-10-22T08:00:00"'; Valid = $false }
            @{ Pointer = '/startedAt'; ValueJson = '"2026-10-22T08:00:00Z\n"'; Valid = $false }
            @{ Pointer = '/completedAt'; ValueJson = '"yesterday"'; Valid = $false }
            @{ Pointer = '/measurements/0/observedAt'; ValueJson = '"2026-10-22T08:00:05Z\n"'; Valid = $false }
            @{ Pointer = '/measurements/0/observedAt'; ValueJson = '5'; Valid = $false }
            @{ Pointer = '/durationMs'; ValueJson = '0'; Valid = $true }
            @{ Pointer = '/durationMs'; ValueJson = '5000.5'; Valid = $true }
            @{ Pointer = '/durationMs'; ValueJson = '-1'; Valid = $false }
            @{ Pointer = '/durationMs'; ValueJson = '"5"'; Valid = $false }
            @{ Pointer = '/durationMs'; ValueJson = 'null'; Valid = $false }
            @{ Pointer = '/findings'; ValueJson = '[]'; Valid = $true }
            @{ Pointer = '/findings'; ValueJson = 'null'; Valid = $false }
            @{ Pointer = '/measurements'; ValueJson = '[]'; Valid = $true }
            @{ Pointer = '/measurements'; ValueJson = '"none"'; Valid = $false }
            @{ Pointer = '/mode'; ValueJson = '"block"'; Valid = $false }
            @{ Pointer = '/required'; ValueJson = '"false"'; Valid = $false }
            @{ Pointer = '/schemaVersion'; ValueJson = '"2.1"'; Valid = $false }
            @{ Pointer = '/measurements/0/value'; ValueJson = '"5"'; Valid = $false }
            @{ Pointer = '/measurements/0/unit'; ValueJson = '""'; Valid = $false }
        )
        $wrong = foreach ($case in $cases) {
            $json = Edit-JsonText -Json $base -Operation @(@{ Pointer = $case.Pointer; ValueJson = $case.ValueJson })
            if ((Get-SchemaVerdict -Json $json -SchemaText $schemaText).IsValid -ne $case.Valid) { '{0} = {1} should be {2}' -f $case.Pointer, $case.ValueJson, $(if ($case.Valid) { 'accepted' } else { 'refused' }) }
        }
        @($wrong) | Should -BeNullOrEmpty
    }

    It 'applies the scan-result contract coverage rules to a native result' {
        $schemaText = Get-SchemaText -Relative $script:ResultSchema
        $base = Get-FixtureText -Topic 'stage-module-result' -Kind 'valid' -Name 'native-minimal'
        $scope = '{"unit":"checks","total":3,"inspected":3,"skipped":0,"timedOut":0,"failed":0}'
        $cases = @(
            @{ Coverage = '{"state":"unavailable","reason":"target-vnet","fraction":0}'; Valid = $true }
            @{ Coverage = '{"state":"unavailable","fraction":0}'; Valid = $false }
            @{ Coverage = '{"state":"not-applicable","reason":"no-incident","fraction":0}'; Valid = $true }
            @{ Coverage = ('{{"state":"complete","scope":{0},"fraction":1}}' -f $scope); Valid = $true }
            @{ Coverage = '{"state":"complete","fraction":1}'; Valid = $false }
            @{ Coverage = ('{{"state":"partial","reason":"timeout","scope":{0},"fraction":0.5}}' -f $scope); Valid = $true }
            @{ Coverage = '{"state":"partial","reason":"timeout","fraction":0.5}'; Valid = $false }
            @{ Coverage = '{"state":"mystery","reason":"x","fraction":0}'; Valid = $false }
            @{ Coverage = '{"state":"skipped","reason":"x","fraction":1.5}'; Valid = $false }
            @{ Coverage = '{"state":"skipped","reason":"x","fraction":-0.1}'; Valid = $false }
            @{ Coverage = '{"state":"skipped","reason":"x","fraction":0,"extra":1}'; Valid = $false }
        )
        $wrong = foreach ($case in $cases) {
            $json = Edit-JsonText -Json $base -Operation @(@{ Pointer = '/coverage'; ValueJson = $case.Coverage })
            if ((Get-SchemaVerdict -Json $json -SchemaText $schemaText).IsValid -ne $case.Valid) { '{0} should be {1}' -f $case.Coverage, $(if ($case.Valid) { 'accepted' } else { 'refused' }) }
        }
        @($wrong) | Should -BeNullOrEmpty
    }

    It 'takes a measuredUsd, estimatedUsd and meteredUnits of at least 0 and a unit that is not empty' {
        $schemaText = Get-SchemaText -Relative $script:ResultSchema
        $base = Get-FixtureText -Topic 'stage-module-result' -Kind 'valid' -Name 'native-minimal'
        $cases = @(
            @{ Cost = '{"measuredUsd":0}'; Valid = $true }
            @{ Cost = '{"estimatedUsd":0.25,"measuredUsd":0.31,"meteredUnits":1,"unit":"restore"}'; Valid = $true }
            @{ Cost = '{}'; Valid = $true }
            @{ Cost = '{"estimatedUsd":-1}'; Valid = $false }
            @{ Cost = '{"meteredUnits":-1}'; Valid = $false }
            @{ Cost = '{"measuredUsd":null}'; Valid = $false }
            @{ Cost = '{"unit":""}'; Valid = $false }
            @{ Cost = '{"measuredUsd":true}'; Valid = $false }
        )
        $wrong = foreach ($case in $cases) {
            $json = Edit-JsonText -Json $base -Operation @(@{ Pointer = '/cost'; ValueJson = $case.Cost })
            if ((Get-SchemaVerdict -Json $json -SchemaText $schemaText).IsValid -ne $case.Valid) { '{0} should be {1}' -f $case.Cost, $(if ($case.Valid) { 'accepted' } else { 'refused' }) }
        }
        @($wrong) | Should -BeNullOrEmpty
    }
}

Describe 'measurement value and unit in the <Copy>' -ForEach $script:MeasurementCopies {

    It 'accepts <Shown>' -ForEach $script:MeasurementValidCases {
        $document = Get-MeasurementDocument -Topic $Topic -Base $Base -List $List -UnitJson $UnitJson -ValueJson $ValueJson
        $verdict = Get-SchemaVerdict -Json $document -SchemaText (Get-SchemaText -Relative $Schema)
        $verdict.IsValid | Should -BeTrue -Because ($verdict.Messages -join '; ')
    }

    It 'refuses <Shown>' -ForEach $script:MeasurementInvalidCases {
        $document = Get-MeasurementDocument -Topic $Topic -Base $Base -List $List -UnitJson $UnitJson -ValueJson $ValueJson
        (Get-SchemaVerdict -Json $document -SchemaText (Get-SchemaText -Relative $Schema)).IsValid | Should -BeFalse
    }

    It 'holds the rule on the measurement itself: if the unit is exactly utc a timestamp whose zone is Z, else a number' {
        $definition = Get-DefinitionNode -Relative $Schema -Name 'measurement'
        $value = Get-JsonNodeAt -Node $definition -Path @('properties', 'value')
        Get-JsonMemberText -Node $value -Name 'type' | Should -BeExactly '["number","string"]'
        ConvertTo-CanonicalJson -Node (Get-JsonNodeAt -Node $definition -Path @('if')) | Should -BeExactly '{"properties":{"unit":{"const":"utc"}},"required":["unit"]}'
        Get-JsonKeyList -Node (Get-JsonNodeAt -Node $definition -Path @('then')) | Should -Be @('properties')
        Get-JsonKeyList -Node (Get-JsonNodeAt -Node $definition -Path @('then', 'properties')) | Should -Be @('value')
        Get-JsonKeyList -Node (Get-JsonNodeAt -Node $definition -Path @('then', 'properties', 'value')) | Should -Be @('allOf')
        ConvertTo-CanonicalJson -Node (Get-JsonNodeAt -Node $definition -Path @('then', 'properties', 'value', 'allOf', 0)) | Should -BeExactly '{"$ref":"#/$defs/timestamp"}'
        ConvertTo-CanonicalJson -Node (Get-JsonNodeAt -Node $definition -Path @('then', 'properties', 'value', 'allOf', 1, 'pattern')) | Should -BeExactly '"Z"'
        ($null -eq (Get-JsonNodeAt -Node $definition -Path @('then', 'properties', 'value', 'allOf', 2))) | Should -BeTrue -Because 'the timestamp and the zone are the only two conditions'
        ConvertTo-CanonicalJson -Node (Get-JsonNodeAt -Node $definition -Path @('else')) | Should -BeExactly '{"properties":{"value":{"type":"number"}}}'
        Get-OrdinalSorted -Value (Get-JsonStringList -Node (Get-JsonNodeAt -Node $definition -Path @('required'))) |
            Should -Be (Get-OrdinalSorted -Value @('name', 'value', 'unit', 'source', 'observedAt'))
    }

    It 'writes the utc rule into the description of the value' {
        $node = Get-JsonNodeAt -Node (Get-DefinitionNode -Relative $Schema -Name 'measurement') -Path @('properties', 'value', 'description')
        $problems = if ($null -eq $node) { @('the value has no description') } else { @(Get-PhraseProblem -Text $node.ToString() -Phrase $script:UtcValuePhrase) }
        $problems | Should -BeNullOrEmpty
    }
}

Describe 'the scan foundation fixtures keep their verdict' {

    It 'keeps the verdict of <Label> under <Contract>: accepted is <Accepted>' -ForEach $script:ScanCases {
        $verdict = Get-SchemaVerdict -Json (Get-Content -LiteralPath $File -Raw -ErrorAction Stop) -SchemaText (Get-SchemaText -Relative $Schema)
        $verdict.IsValid | Should -Be $Accepted -Because ($verdict.Messages -join '; ')
    }

    It 'accepts every restored ref of the scan foundation stage 2 result under the widened schema' {
        $stage2 = Read-JsonNode -Text (Get-Content -LiteralPath (Join-Path $script:ScanFixtureRoot 'stage-2-with-restored-refs.json') -Raw -ErrorAction Stop)
        $references = Get-JsonNodeAt -Node $stage2 -Path @('data', 'restoredRefs')
        $references.Count | Should -Be 2
        foreach ($reference in $references) {
            $verdict = Get-SchemaVerdict -Json $reference.ToJsonString() -SchemaText (Get-SchemaText -Relative $script:RefSchema)
            $verdict.IsValid | Should -BeTrue -Because ($verdict.Messages -join '; ')
        }
    }
}

Describe 'widened restored ref' {

    It 'lists the six the scan foundation kinds first and the seven new kinds after them' {
        $kinds = Get-JsonStringList -Node (Get-JsonNodeAt -Node (Get-SchemaNode -Relative $script:RefSchema) -Path @('properties', 'kind', 'enum'))
        $kinds | Should -Be @('blob-container', 'file-share', 'vm', 'sql-database', 'container-registry', 'ai-corpus',
            'disk', 'storage-account', 'sql-server', 'postgres-server', 'mysql-server', 'cosmos-account', 'aks-cluster')
    }

    It 'keeps the shapes, the required members, the optional members and the closure of the scan foundation' {
        $root = Get-SchemaNode -Relative $script:RefSchema
        Get-JsonStringList -Node (Get-JsonNodeAt -Node $root -Path @('properties', 'shape', 'enum')) |
            Should -Be @('files', 'vm-disk', 'database', 'container', 'environment', 'ai-content')
        Get-JsonMemberText -Node $root -Name 'additionalProperties' | Should -BeExactly 'false'
        Get-OrdinalSorted -Value (Get-JsonStringList -Node $root['required']) | Should -Be (Get-OrdinalSorted -Value @('kind', 'shape', 'resourceId'))
        Get-JsonKeyList -Node $root['properties'] | Should -Be (Get-OrdinalSorted -Value @('kind', 'shape', 'resourceId', 'container', 'prefix', 'restorePointId', 'sourceVaultId'))
        foreach ($name in @('resourceId', 'container', 'restorePointId', 'sourceVaultId')) {
            (ConvertTo-CanonicalJson -Node $root['properties'][$name]) | Should -BeExactly '{"minLength":1,"type":"string"}'
        }
        (ConvertTo-CanonicalJson -Node $root['properties']['prefix']) | Should -BeExactly '{"type":"string"}'
    }

    It 'accepts each of the thirteen kinds and refuses any other' {
        $kinds = @('blob-container', 'file-share', 'vm', 'sql-database', 'container-registry', 'ai-corpus',
            'disk', 'storage-account', 'sql-server', 'postgres-server', 'mysql-server', 'cosmos-account', 'aks-cluster')
        $schemaText = Get-SchemaText -Relative $script:RefSchema
        $base = Get-FixtureText -Topic 'restored-ref' -Kind 'valid' -Name 'vm'
        $wrong = foreach ($candidate in ($kinds + @('redis-cache', 's3-bucket', 'Disk', ''))) {
            $json = Edit-JsonText -Json $base -Operation @(@{ Pointer = '/kind'; ValueJson = (ConvertTo-JsonString -Value $candidate) })
            if ((Get-SchemaVerdict -Json $json -SchemaText $schemaText).IsValid -ne ($kinds -ccontains $candidate)) { 'kind "{0}"' -f $candidate }
        }
        @($wrong) | Should -BeNullOrEmpty
    }
}

Describe 'the stage-descriptor contract stage module entry' {

    It 'is the scan-profile schema apart from its identity' {
        $without = @('$id', 'title', 'description')
        Get-RootCanonical -Relative $script:EntrySchema -Without $without | Should -BeExactly (Get-RootCanonical -Relative $script:ScanEntrySchema -Without $without)
    }

    It 'follows the scan-profile rule for every combination of enabled, mode and required' {
        $schemaText = Get-SchemaText -Relative $script:EntrySchema
        $wrong = foreach ($enabled in @($null, $true, $false)) {
            foreach ($mode in @($null, 'gate', 'advisory')) {
                foreach ($required in @($null, $true, $false)) {
                    $members = [System.Collections.Generic.List[string]]::new()
                    if ($null -ne $enabled) { $members.Add('"enabled":' + $enabled.ToString().ToLowerInvariant()) }
                    if ($null -ne $mode) { $members.Add('"mode":"' + $mode + '"') }
                    if ($null -ne $required) { $members.Add('"required":' + $required.ToString().ToLowerInvariant()) }
                    $json = '{' + ($members -join ',') + '}'
                    # enabled is required; required true is valid only with mode gate (or no mode), and only while enabled.
                    $shouldBeValid = ($null -ne $enabled) -and -not ($enabled -eq $true -and $required -eq $true -and $null -ne $mode -and $mode -ne 'gate')
                    if ((Get-SchemaVerdict -Json $json -SchemaText $schemaText).IsValid -ne $shouldBeValid) { '{0} should be {1}' -f $json, $(if ($shouldBeValid) { 'accepted' } else { 'refused' }) }
                }
            }
        }
        @($wrong) | Should -BeNullOrEmpty
    }
}

Describe 'the restore-provider-result contract' {

    It 'is closed, requires the members of the contract and takes no scores' {
        $root = Get-SchemaNode -Relative $script:ProviderSchema
        Get-JsonMemberText -Node $root -Name 'additionalProperties' | Should -BeExactly 'false'
        $required = @('provider', 'recoveryPoint', 'requestedAt', 'jobStartedAt', 'jobCompletedAt', 'dataReadyAt', 'restoredRefs', 'cleanupRefs', 'preflight', 'cost')
        Get-OrdinalSorted -Value (Get-JsonStringList -Node $root['required']) | Should -Be (Get-OrdinalSorted -Value $required)
        Get-JsonKeyList -Node $root['properties'] | Should -Be (Get-OrdinalSorted -Value ($required + @('failure', 'measurements', 'findings', 'resolution')))
    }

    It 'keeps the inline definition <DefinitionName> equal to the stage-result contract definition' -ForEach @(
        @{ DefinitionName = 'finding' }
        @{ DefinitionName = 'category' }
        @{ DefinitionName = 'severity' }
        @{ DefinitionName = 'measurement' }
        @{ DefinitionName = 'timestamp' }
        @{ DefinitionName = 'token' }
    ) {
        Get-DefinitionCanonical -Relative $script:ProviderSchema -Name $DefinitionName |
            Should -BeExactly (Get-DefinitionCanonical -Relative $script:ResultSchema -Name $DefinitionName)
    }

    It 'keeps the inline cost equal to the scan-result contract cost, which has no measuredUsd' {
        Get-DefinitionCanonical -Relative $script:ProviderSchema -Name 'cost' | Should -BeExactly (Get-DefinitionCanonical -Relative $script:ScanResultSchema -Name 'cost')
    }

    It 'keeps the inline restoredRef equal to the widened restored-ref schema, apart from the vault id pattern' {
        $copy = Get-DefinitionNode -Relative $script:ProviderSchema -Name 'restoredRef'
        $pattern = Get-JsonNodeAt -Node $copy -Path @('properties', 'sourceVaultId', 'pattern')
        ($null -eq $pattern) | Should -BeFalse -Because 'sourceVaultId is the vault resource id, never the URL that the service returns as vaultId'
        [void]$copy['properties']['sourceVaultId'].AsObject().Remove('pattern')
        ConvertTo-CanonicalJson -Node $copy | Should -BeExactly (Get-RootCanonical -Relative $script:RefSchema -Without @('$schema', '$id', 'title', 'description'))
    }

    It 'takes the three provider kinds and an id, a version and a check id of the right shape' {
        $schemaText = Get-SchemaText -Relative $script:ProviderSchema
        $base = Get-FixtureText -Topic 'restore-provider-result' -Kind 'valid' -Name 'provider-minimal'
        $cases = @(
            @{ Pointer = '/provider/kind'; ValueJson = '"oss"'; Valid = $true }
            @{ Pointer = '/provider/kind'; ValueJson = '"partner"'; Valid = $true }
            @{ Pointer = '/provider/kind'; ValueJson = '"Native"'; Valid = $false }
            @{ Pointer = '/provider/id'; ValueJson = '"asr-test-failover"'; Valid = $true }
            @{ Pointer = '/provider/id'; ValueJson = '"Asr_Test"'; Valid = $false }
            @{ Pointer = '/provider/id'; ValueJson = '""'; Valid = $false }
            @{ Pointer = '/provider/version'; ValueJson = '""'; Valid = $false }
            @{ Pointer = '/provider'; ValueJson = '{"id":"a","version":"1","kind":"native","extra":1}'; Valid = $false }
            @{ Pointer = '/preflight/checks/0/id'; ValueJson = '"Target_Vnet"'; Valid = $false }
            @{ Pointer = '/preflight/checks'; ValueJson = '[]'; Valid = $true }
            @{ Pointer = '/preflight'; ValueJson = '{}'; Valid = $false }
            @{ Pointer = '/preflight/checks/0/reason'; ValueJson = 'null'; Valid = $true }
            @{ Pointer = '/preflight/checks/0/reason'; ValueJson = '"fine"'; Valid = $true }
            @{ Pointer = '/preflight/checks/0/reason'; ValueJson = '5'; Valid = $false }
            @{ Pointer = '/preflight/checks/0'; ValueJson = '{"id":"target-vnet","state":"unavailable","reason":""}'; Valid = $false; Nulled = $true }
            @{ Pointer = '/preflight/checks/0'; ValueJson = '{"id":"target-vnet","state":"unavailable","reason":null}'; Valid = $false; Nulled = $true }
            @{ Pointer = '/preflight/checks/0'; ValueJson = '{"id":"target-vnet","state":"unavailable","reason":"private-dns"}'; Valid = $true; Nulled = $true }
            @{ Pointer = '/preflight/checks/0'; ValueJson = '{"id":"target-vnet","state":"pass","extra":1}'; Valid = $false }
        )
        $wrong = foreach ($case in $cases) {
            $operation = @(@{ Pointer = $case.Pointer; ValueJson = $case.ValueJson })
            # An unavailable check leaves the recovery point and the four timings null, so these cases keep them null and test the reason rule alone.
            if ($case.ContainsKey('Nulled')) { $operation += $script:NullMemberOperation }
            $json = Edit-JsonText -Json $base -Operation $operation
            if ((Get-SchemaVerdict -Json $json -SchemaText $schemaText).IsValid -ne $case.Valid) { '{0} = {1} should be {2}' -f $case.Pointer, $case.ValueJson, $(if ($case.Valid) { 'accepted' } else { 'refused' }) }
        }
        @($wrong) | Should -BeNullOrEmpty
    }

    It 'takes null or a timestamp for each of the four timings, and nothing else' {
        $schemaText = Get-SchemaText -Relative $script:ProviderSchema
        $base = Get-FixtureText -Topic 'restore-provider-result' -Kind 'valid' -Name 'provider-minimal'
        $wrong = foreach ($timing in @('requestedAt', 'jobStartedAt', 'jobCompletedAt', 'dataReadyAt')) {
            foreach ($case in @(
                    @{ ValueJson = 'null'; Valid = $true }
                    @{ ValueJson = '"2026-10-22T08:10:30Z"'; Valid = $true }
                    @{ ValueJson = '"2026-10-22T08:10:30.5+02:00"'; Valid = $true }
                    @{ ValueJson = '5'; Valid = $false }
                    @{ ValueJson = '"yesterday"'; Valid = $false }
                    @{ ValueJson = '""'; Valid = $false }
                    @{ ValueJson = '"2026-10-22T08:10:30Z\n"'; Valid = $false }
                )) {
                $json = Edit-JsonText -Json $base -Operation @(@{ Pointer = '/' + $timing; ValueJson = $case.ValueJson })
                if ((Get-SchemaVerdict -Json $json -SchemaText $schemaText).IsValid -ne $case.Valid) { '{0} = {1} should be {2}' -f $timing, $case.ValueJson, $(if ($case.Valid) { 'accepted' } else { 'refused' }) }
            }
        }
        @($wrong) | Should -BeNullOrEmpty
    }

    It 'takes null or a complete recovery point, and checks its members' {
        $schemaText = Get-SchemaText -Relative $script:ProviderSchema
        $base = Get-FixtureText -Topic 'restore-provider-result' -Kind 'valid' -Name 'provider-minimal'
        $cases = @(
            @{ Pointer = '/recoveryPoint'; ValueJson = 'null'; Valid = $true }
            @{ Pointer = '/recoveryPoint'; ValueJson = '[]'; Valid = $false }
            @{ Pointer = '/recoveryPoint'; ValueJson = '{}'; Valid = $false }
            @{ Pointer = '/recoveryPoint/id'; ValueJson = '""'; Valid = $false }
            @{ Pointer = '/recoveryPoint/createdAt'; ValueJson = 'null'; Valid = $false }
            @{ Pointer = '/recoveryPoint/createdAt'; ValueJson = '"2026-10-22"'; Valid = $false }
            @{ Pointer = '/recoveryPoint/source'; ValueJson = '""'; Valid = $false }
            @{ Pointer = '/recoveryPoint/source'; ValueJson = '"azure-site-recovery"'; Valid = $true }
            @{ Pointer = '/recoveryPoint/extra'; ValueJson = '1'; Valid = $false }
        )
        $wrong = foreach ($case in $cases) {
            $json = Edit-JsonText -Json $base -Operation @(@{ Pointer = $case.Pointer; ValueJson = $case.ValueJson })
            if ((Get-SchemaVerdict -Json $json -SchemaText $schemaText).IsValid -ne $case.Valid) { '{0} = {1} should be {2}' -f $case.Pointer, $case.ValueJson, $(if ($case.Valid) { 'accepted' } else { 'refused' }) }
        }
        @($wrong) | Should -BeNullOrEmpty
    }

    It 'takes the optional resolution, failure, measurements and findings in their shapes' {
        $schemaText = Get-SchemaText -Relative $script:ProviderSchema
        $base = Get-FixtureText -Topic 'restore-provider-result' -Kind 'valid' -Name 'provider-minimal'
        $cases = @(
            @{ Pointer = '/resolution'; ValueJson = '{"chosen":"example-restore-provider","skipped":[{"id":"example-oss-restore","reason":"lower-precedence"}]}'; Valid = $true }
            @{ Pointer = '/resolution'; ValueJson = '{"chosen":null,"skipped":[]}'; Valid = $true }
            @{ Pointer = '/resolution'; ValueJson = '{"chosen":null}'; Valid = $false }
            @{ Pointer = '/resolution'; ValueJson = '{"chosen":"a","skipped":[{"id":"b"}]}'; Valid = $false }
            @{ Pointer = '/resolution'; ValueJson = '{"chosen":"a","skipped":[{"id":"b","reason":"c","extra":1}]}'; Valid = $false }
            @{ Pointer = '/resolution'; ValueJson = '{"chosen":"a","skipped":[],"extra":1}'; Valid = $false }
            @{ Pointer = '/failure'; ValueJson = '{"reason":"job-failed","detail":""}'; Valid = $true }
            @{ Pointer = '/failure'; ValueJson = '{"reason":"","detail":"x"}'; Valid = $false }
            @{ Pointer = '/failure'; ValueJson = '{"reason":"job-failed","detail":"x","extra":1}'; Valid = $false }
            @{ Pointer = '/failure'; ValueJson = 'null'; Valid = $false }
            @{ Pointer = '/measurements'; ValueJson = '[]'; Valid = $true }
            @{ Pointer = '/measurements'; ValueJson = '{}'; Valid = $false }
            @{ Pointer = '/findings'; ValueJson = 'null'; Valid = $false }
        )
        $wrong = foreach ($case in $cases) {
            $json = Edit-JsonText -Json $base -Operation @(@{ Pointer = $case.Pointer; ValueJson = $case.ValueJson })
            if ((Get-SchemaVerdict -Json $json -SchemaText $schemaText).IsValid -ne $case.Valid) { '{0} = {1} should be {2}' -f $case.Pointer, $case.ValueJson, $(if ($case.Valid) { 'accepted' } else { 'refused' }) }
        }
        @($wrong) | Should -BeNullOrEmpty
    }

    It 'takes a cost of three members of at least 0, and no measuredUsd, which only a stage result carries' {
        $schemaText = Get-SchemaText -Relative $script:ProviderSchema
        $base = Get-FixtureText -Topic 'restore-provider-result' -Kind 'valid' -Name 'provider-minimal'
        $cases = @(
            @{ Cost = '{}'; Valid = $true }
            @{ Cost = '{"estimatedUsd":0,"meteredUnits":2,"unit":"vm-hour"}'; Valid = $true }
            @{ Cost = '{"measuredUsd":0.31}'; Valid = $false }
            @{ Cost = '{"estimatedUsd":-1}'; Valid = $false }
            @{ Cost = '{"unit":""}'; Valid = $false }
        )
        $wrong = foreach ($case in $cases) {
            $json = Edit-JsonText -Json $base -Operation @(@{ Pointer = '/cost'; ValueJson = $case.Cost })
            if ((Get-SchemaVerdict -Json $json -SchemaText $schemaText).IsValid -ne $case.Valid) { '{0} should be {1}' -f $case.Cost, $(if ($case.Valid) { 'accepted' } else { 'refused' }) }
        }
        @($wrong) | Should -BeNullOrEmpty
    }

    It 'takes a scalar proof of at most 256 characters on a cleanup ref, never an object, an array or null, and keeps the three members' {
        $schemaText = Get-SchemaText -Relative $script:ProviderSchema
        $base = Get-FixtureText -Topic 'restore-provider-result' -Kind 'valid' -Name 'provider-minimal'
        $cases = @(
            @{ Pointer = '/cleanupRefs/0/jobId'; ValueJson = '"job-example-0001"'; Valid = $true }
            @{ Pointer = '/cleanupRefs/0/jobId'; ValueJson = '""'; Valid = $true }
            @{ Pointer = '/cleanupRefs/0/jobId'; ValueJson = ('"' + ('x' * 256) + '"'); Valid = $true }
            @{ Pointer = '/cleanupRefs/0/jobId'; ValueJson = ('"' + ('x' * 257) + '"'); Valid = $false }
            @{ Pointer = '/cleanupRefs/0/attempts'; ValueJson = '0'; Valid = $true }
            @{ Pointer = '/cleanupRefs/0/attempts'; ValueJson = '-1.5'; Valid = $true }
            @{ Pointer = '/cleanupRefs/0/retained'; ValueJson = 'true'; Valid = $true }
            @{ Pointer = '/cleanupRefs/0/retained'; ValueJson = 'false'; Valid = $true }
            @{ Pointer = '/cleanupRefs/0/jobId'; ValueJson = '{}'; Valid = $false }
            @{ Pointer = '/cleanupRefs/0/jobId'; ValueJson = '{"id":"job"}'; Valid = $false }
            @{ Pointer = '/cleanupRefs/0/jobId'; ValueJson = '[]'; Valid = $false }
            @{ Pointer = '/cleanupRefs/0/jobId'; ValueJson = '["job"]'; Valid = $false }
            @{ Pointer = '/cleanupRefs/0/jobId'; ValueJson = 'null'; Valid = $false }
            @{ Pointer = '/cleanupRefs/0/kind'; ValueJson = '5'; Valid = $false }
            @{ Pointer = '/cleanupRefs/0/kind'; ValueJson = '""'; Valid = $false }
            @{ Pointer = '/cleanupRefs/0/resourceId'; ValueJson = '""'; Valid = $false }
            @{ Pointer = '/cleanupRefs/0/createdByRunId'; ValueJson = '""'; Valid = $false }
            @{ Pointer = '/cleanupRefs/0/createdByRunId'; ValueJson = '5'; Valid = $false }
            @{ Pointer = '/cleanupRefs'; ValueJson = '[]'; Valid = $true }
            @{ Pointer = '/cleanupRefs'; ValueJson = 'null'; Valid = $false }
        )
        $wrong = foreach ($case in $cases) {
            $json = Edit-JsonText -Json $base -Operation @(@{ Pointer = $case.Pointer; ValueJson = $case.ValueJson })
            if ((Get-SchemaVerdict -Json $json -SchemaText $schemaText).IsValid -ne $case.Valid) {
                $shown = if ($case.ValueJson.Length -gt 40) { $case.ValueJson.Substring(0, 37) + '...' } else { $case.ValueJson }
                '{0} = {1} should be {2}' -f $case.Pointer, $shown, $(if ($case.Valid) { 'accepted' } else { 'refused' })
            }
        }
        @($wrong) | Should -BeNullOrEmpty
    }

    It 'takes the vault resource id as sourceVaultId and refuses a URL or anything else' {
        $schemaText = Get-SchemaText -Relative $script:ProviderSchema
        $base = Get-FixtureText -Topic 'restore-provider-result' -Kind 'valid' -Name 'provider-minimal'
        $subscription = '/subscriptions/' + $script:ZeroGuid
        $cases = @(
            @{ Value = ($subscription + '/resourceGroups/rg-source-example/providers/Microsoft.RecoveryServices/vaults/rsv-example'); Valid = $true }
            @{ Value = ($subscription + '/resourceGroups/rg-source-example/providers/Microsoft.DataProtection/backupVaults/bvault-example'); Valid = $true }
            @{ Value = ('/Subscriptions/' + $script:ZeroGuid + '/resourcegroups/rg/providers/microsoft.recoveryservices/vaults/rsv'); Valid = $true }
            @{ Value = '/subscriptions/<guid-1>/resourceGroups/<name-3>/providers/Microsoft.RecoveryServices/vaults/<name-4>'; Valid = $true }
            @{ Value = ('https://vault-host.example' + $subscription + '/resourceGroups/rg/providers/Microsoft.RecoveryServices/vaults/rsv'); Valid = $false }
            @{ Value = ('http://vault-host.example' + $subscription + '/resourceGroups/rg/providers/Microsoft.RecoveryServices/vaults/rsv'); Valid = $false }
            @{ Value = ('vault-host.example' + $subscription + '/resourceGroups/rg/providers/Microsoft.RecoveryServices/vaults/rsv'); Valid = $false }
            @{ Value = 'rsv-example'; Valid = $false }
            @{ Value = ($subscription + '/resourceGroups/rg/providers/Microsoft.Storage/storageAccounts/stexample'); Valid = $false }
            @{ Value = ($subscription + '/resourceGroups/rg/providers/Microsoft.RecoveryServices/vaults/'); Valid = $false }
            @{ Value = ($subscription + '/resourceGroups/rg/providers/Microsoft.RecoveryServices/vaults/rsv/'); Valid = $false }
            @{ Value = ($subscription + '/resourceGroups/rg/providers/Microsoft.RecoveryServices/vaults/rsv/backupFabrics/Azure'); Valid = $false }
            @{ Value = ($subscription + '/resourceGroups/rg/providers/Microsoft.RecoveryServices/vaults/rsv '); Valid = $false }
            @{ Value = ($subscription + '/resourceGroups/rg/providers/Microsoft.RecoveryServices/vaults/rsv' + "`n"); Valid = $false }
            @{ Value = ($subscription + '/resourceGroups/rg/providers/Microsoft.RecoveryServices/vaults/rsv name'); Valid = $false }
        )
        $wrong = foreach ($case in $cases) {
            $json = Edit-JsonText -Json $base -Operation @(@{ Pointer = '/restoredRefs/0/sourceVaultId'; ValueJson = (ConvertTo-JsonString -Value $case.Value) })
            if ((Get-SchemaVerdict -Json $json -SchemaText $schemaText).IsValid -ne $case.Valid) { 'sourceVaultId {0} should be {1}' -f (ConvertTo-JsonString -Value $case.Value), $(if ($case.Valid) { 'accepted' } else { 'refused' }) }
        }
        @($wrong) | Should -BeNullOrEmpty
    }

    It 'lists the thirteen restored kinds, so a new kind of the widened schema is accepted here too' {
        $inline = Get-JsonStringList -Node (Get-JsonNodeAt -Node (Get-DefinitionNode -Relative $script:ProviderSchema -Name 'restoredRef') -Path @('properties', 'kind', 'enum'))
        $widened = Get-JsonStringList -Node (Get-JsonNodeAt -Node (Get-SchemaNode -Relative $script:RefSchema) -Path @('properties', 'kind', 'enum'))
        $inline | Should -Be $widened
        $inline.Count | Should -Be 13
    }
}

Describe 'restore-provider-result contract: recovery point tier and consistency' {

    It 'the tier is one of the five words of the contract and the two states unknown and unavailable' {
        $tiers = Get-JsonNodeAt -Node (Get-DefinitionNode -Relative $script:ProviderSchema -Name 'recoveryPoint') -Path @('properties', 'tier', 'enum')
        Get-JsonStringList -Node $tiers | Should -Be $script:TierSet
    }

    It 'the consistency is one of the four words of the contract' {
        $values = Get-JsonNodeAt -Node (Get-DefinitionNode -Relative $script:ProviderSchema -Name 'recoveryPoint') -Path @('properties', 'consistency', 'enum')
        Get-JsonStringList -Node $values | Should -Be $script:ConsistencySet
    }

    It 'every word of the committed live manifest gives a tier and a consistency of the sets, and is kept as the native word' {
        $manifestPath = Join-Path $script:RepoRoot 'tests' 'stage-framework' 'fixtures' 'spike' 'outcome.json'
        if (-not (Test-Path -LiteralPath $manifestPath -PathType Leaf)) {
            Set-ItResult -Skipped -Because 'the recorded live manifest is not part of this repository'
            return
        }
        $manifest = Get-Content -LiteralPath $manifestPath -Raw -ErrorAction Stop | ConvertFrom-Json -Depth 20
        @($manifest.recoveryPointTierValues).Count | Should -BeGreaterThan 0
        @($manifest.consistencyValues).Count | Should -BeGreaterThan 0
        foreach ($observed in @($manifest.recoveryPointTierValues)) {
            $derived = Get-RecoveryPointTier -TierDetails @([pscustomobject]@{ type = [string]$observed; status = 'Valid' })
            $script:TierSet | Should -Contain $derived.Tier
            @('unknown', 'unavailable') | Should -Not -Contain $derived.Tier -Because "the live word $observed is one that the rule knows"
            $derived.TierNative | Should -BeExactly ([string]$observed)
        }
        foreach ($observed in @($manifest.consistencyValues)) {
            $derived = Get-RecoveryPointConsistency -Word ([string]$observed)
            $script:ConsistencySet | Should -Contain $derived.Consistency
            $derived.Consistency | Should -Not -BeExactly 'unknown' -Because "the live word $observed is one that the mapping knows"
        }
    }

    It 'accepts each tier and each consistency of its set and refuses a value outside it' {
        $schemaText = Get-SchemaText -Relative $script:ProviderSchema
        $base = Get-FixtureText -Topic 'restore-provider-result' -Kind 'valid' -Name 'provider-minimal'
        $wrong = [System.Collections.Generic.List[string]]::new()
        foreach ($candidate in ($script:TierSet + @('InstantRP', 'HardenedRP', 'ArchivedRP', 'IASnapshotRP', 'Premium', 'Snapshot', 'SNAPSHOT', 'snapshot ', 'Unknown', 'application', 'crash', ''))) {
            # The tier unavailable takes no native word, so the member that the base fixture carries goes with it.
            $operation = @(@{ Pointer = '/recoveryPoint/tier'; ValueJson = (ConvertTo-JsonString -Value $candidate) })
            if ($candidate -ceq 'unavailable') { $operation += @{ Pointer = '/recoveryPoint/tierNative'; Drop = $true } }
            $json = Edit-JsonText -Json $base -Operation $operation
            if ((Get-SchemaVerdict -Json $json -SchemaText $schemaText).IsValid -ne ($script:TierSet -ccontains $candidate)) { $wrong.Add('tier "{0}"' -f $candidate) }
        }
        foreach ($candidate in ($script:ConsistencySet + @('CrashConsistent', 'AppConsistent', 'FileSystemConsistent', 'Application', 'Crash', 'crashconsistent', 'Consistent', 'snapshot', 'file system', 'filesystem', ''))) {
            $json = Edit-JsonText -Json $base -Operation @(@{ Pointer = '/recoveryPoint/consistency'; ValueJson = (ConvertTo-JsonString -Value $candidate) })
            if ((Get-SchemaVerdict -Json $json -SchemaText $schemaText).IsValid -ne ($script:ConsistencySet -ccontains $candidate)) { $wrong.Add('consistency "{0}"' -f $candidate) }
        }
        $wrong | Should -BeNullOrEmpty
    }

    It 'writes the tier rule into the description of the tier, in the order the rule code uses' {
        @(Get-TierRuleProblem -Text (Get-RecoveryPointDescription -Member 'tier')) | Should -BeNullOrEmpty
    }

    It 'writes the consistency mapping into the description of the consistency' {
        @(Get-PhraseProblem -Text (Get-RecoveryPointDescription -Member 'consistency') -Phrase $script:ConsistencyRulePhrase) | Should -BeNullOrEmpty
    }

    It 'derives <Expected> for the case <CaseName>' -ForEach $script:TierCases {
        Format-DerivedTier -Derived (Get-RecoveryPointTier -TierDetails $Entries) | Should -BeExactly $Expected
    }

    It 'derives <Expected> for the case <CaseName> whatever the order of the entries' -ForEach $script:TierCases {
        $reversed = [System.Collections.Generic.List[object]]::new(@($Entries))
        $reversed.Reverse()
        Format-DerivedTier -Derived (Get-RecoveryPointTier -TierDetails $reversed.ToArray()) | Should -BeExactly $Expected
    }

    It 'derives <Expected> for the case <CaseName> under the Turkish culture' -ForEach $script:TierCases {
        $previous = [System.Threading.Thread]::CurrentThread.CurrentCulture
        try {
            [System.Threading.Thread]::CurrentThread.CurrentCulture = [System.Globalization.CultureInfo]::GetCultureInfo('tr-TR')
            Format-DerivedTier -Derived (Get-RecoveryPointTier -TierDetails $Entries) | Should -BeExactly $Expected
        }
        finally { [System.Threading.Thread]::CurrentThread.CurrentCulture = $previous }
    }

    It 'derives <Expected> for the live recovery point <PointIndex>, which carries two tier entries' -ForEach $script:LivePointCases {
        if ($Missing) {
            Set-ItResult -Skipped -Because 'the recording of live recovery points is not part of this repository'
            return
        }
        @($Entries).Count | Should -Be 2
        Format-DerivedTier -Derived (Get-RecoveryPointTier -TierDetails $Entries) | Should -BeExactly $Expected
    }

    It 'gives the case <CaseName> a tier and a native word that the schema accepts' -ForEach $script:TierCases {
        $derived = Get-RecoveryPointTier -TierDetails $Entries
        $script:TierSet | Should -Contain $derived.Tier
        $json = Edit-JsonText -Json (Get-FixtureText -Topic 'restore-provider-result' -Kind 'valid' -Name 'provider-minimal') -Operation (Get-DerivationOperation -Derived $derived)
        $verdict = Get-SchemaVerdict -Json $json -SchemaText (Get-SchemaText -Relative $script:ProviderSchema)
        $verdict.IsValid | Should -BeTrue -Because ($verdict.Messages -join '; ')
    }

    It 'gives unavailable and no native word for no entries at all' {
        Format-DerivedTier -Derived (Get-RecoveryPointTier -TierDetails $null) | Should -BeExactly 'unavailable / <none>'
        Format-DerivedTier -Derived (Get-RecoveryPointTier -TierDetails @()) | Should -BeExactly 'unavailable / <none>'
    }

    It 'maps the word of the case <CaseName> to <ExpectedConsistency>, and names it in an info finding only when it is not one of the three' -ForEach $script:ConsistencyCases {
        $derived = Get-RecoveryPointConsistency -Word $Word
        $derived.Consistency | Should -BeExactly $ExpectedConsistency
        ($null -ne $derived.FindingNames) | Should -Be $ExpectedFinding
        if ($ExpectedFinding) { $derived.FindingNames | Should -BeExactly $Word }
    }

    It 'maps the word of the case <CaseName> to <ExpectedConsistency> under the Turkish culture' -ForEach $script:ConsistencyCases {
        $previous = [System.Threading.Thread]::CurrentThread.CurrentCulture
        try {
            [System.Threading.Thread]::CurrentThread.CurrentCulture = [System.Globalization.CultureInfo]::GetCultureInfo('tr-TR')
            (Get-RecoveryPointConsistency -Word $Word).Consistency | Should -BeExactly $ExpectedConsistency
        }
        finally { [System.Threading.Thread]::CurrentThread.CurrentCulture = $previous }
    }

    It 'gives the word of the case <CaseName> a consistency that the schema accepts' -ForEach $script:ConsistencyCases {
        $derived = Get-RecoveryPointConsistency -Word $Word
        $json = Edit-JsonText -Json (Get-FixtureText -Topic 'restore-provider-result' -Kind 'valid' -Name 'provider-minimal') -Operation @(@{ Pointer = '/recoveryPoint/consistency'; ValueJson = (ConvertTo-JsonString -Value $derived.Consistency) })
        $verdict = Get-SchemaVerdict -Json $json -SchemaText (Get-SchemaText -Relative $script:ProviderSchema)
        $verdict.IsValid | Should -BeTrue -Because ($verdict.Messages -join '; ')
    }

    It 'maps the recoveryPointType of the live recovery point <PointIndex> to crash' -ForEach $script:LivePointCases {
        if ($Missing) {
            Set-ItResult -Skipped -Because 'the recording of live recovery points is not part of this repository'
            return
        }
        (Get-RecoveryPointConsistency -Word $Word).Consistency | Should -BeExactly 'crash'
    }

    It 'gives unknown and names no word when there is no word at all' {
        foreach ($word in @($null, '')) {
            $derived = Get-RecoveryPointConsistency -Word $word
            $derived.Consistency | Should -BeExactly 'unknown'
            $derived.FindingNames | Should -BeNullOrEmpty
        }
    }
}

Describe 'restore-provider-result contract: recovery point native tier word' {

    It 'is an optional member of the closed recovery point, the only member that is new' {
        $recoveryPoint = Get-DefinitionNode -Relative $script:ProviderSchema -Name 'recoveryPoint'
        Get-JsonMemberText -Node $recoveryPoint -Name 'additionalProperties' | Should -BeExactly 'false'
        Get-OrdinalSorted -Value (Get-JsonStringList -Node $recoveryPoint['required']) | Should -Be (Get-OrdinalSorted -Value @('id', 'createdAt', 'tier', 'consistency', 'source'))
        Get-JsonKeyList -Node $recoveryPoint['properties'] | Should -Be (Get-OrdinalSorted -Value @('id', 'createdAt', 'tier', 'tierNative', 'consistency', 'source'))
    }

    It 'is a string that a pattern fixes, and not an enum' {
        $property = Get-JsonNodeAt -Node (Get-DefinitionNode -Relative $script:ProviderSchema -Name 'recoveryPoint') -Path @('properties', 'tierNative')
        Get-JsonMemberText -Node $property -Name 'type' | Should -BeExactly '"string"'
        $pattern = Get-JsonNodeAt -Node $property -Path @('pattern')
        ($null -ne $pattern) | Should -BeTrue -Because 'tierNative is fixed by a pattern'
        $pattern.ToString() | Should -BeExactly $script:TierNativePattern
        Get-JsonMemberText -Node $property -Name 'enum' | Should -BeExactly '<absent>'
    }

    It 'takes a token of 1 to 64 characters and nothing else' {
        $schemaText = Get-SchemaText -Relative $script:ProviderSchema
        $base = Get-FixtureText -Topic 'restore-provider-result' -Kind 'valid' -Name 'provider-minimal'
        $word64 = 'A' + ('b' * 63)
        $cases = @(
            @{ ValueJson = '"InstantRP"'; Valid = $true }
            @{ ValueJson = '"A"'; Valid = $true }
            @{ ValueJson = '"a"'; Valid = $true }
            @{ ValueJson = '"Z9"'; Valid = $true }
            @{ ValueJson = '"Instant_RP"'; Valid = $true }
            @{ ValueJson = '"Instant-RP"'; Valid = $true }
            @{ ValueJson = ('"' + $word64 + '"'); Valid = $true }
            @{ ValueJson = ('"' + $word64 + 'b"'); Valid = $false }
            @{ ValueJson = '""'; Valid = $false }
            @{ ValueJson = '"9RP"'; Valid = $false }
            @{ ValueJson = '"_RP"'; Valid = $false }
            @{ ValueJson = '"-RP"'; Valid = $false }
            @{ ValueJson = '"Instant RP"'; Valid = $false }
            @{ ValueJson = '" InstantRP"'; Valid = $false }
            @{ ValueJson = '"InstantRP "'; Valid = $false }
            @{ ValueJson = '"InstantRP\n"'; Valid = $false }
            @{ ValueJson = '"\nInstantRP"'; Valid = $false }
            @{ ValueJson = '"InstantRP\r"'; Valid = $false }
            @{ ValueJson = '"Instant.RP"'; Valid = $false }
            @{ ValueJson = '"Instant/RP"'; Valid = $false }
            @{ ValueJson = '"\u0131nstantRP"'; Valid = $false }
            @{ ValueJson = '"\u0130nstantRP"'; Valid = $false }
            @{ ValueJson = '"\u212Aelvin"'; Valid = $false }
            @{ ValueJson = '"Instant\u00ADRP"'; Valid = $false }
            @{ ValueJson = '"Instant\u200BRP"'; Valid = $false }
            @{ ValueJson = '"\uFF29nstantRP"'; Valid = $false }
            @{ ValueJson = 'null'; Valid = $false }
            @{ ValueJson = '7'; Valid = $false }
            @{ ValueJson = 'true'; Valid = $false }
            @{ ValueJson = '{}'; Valid = $false }
            @{ ValueJson = '[]'; Valid = $false }
            @{ ValueJson = '["InstantRP"]'; Valid = $false }
            @{ ValueJson = '{"word":"InstantRP"}'; Valid = $false }
        )
        $wrong = foreach ($case in $cases) {
            $json = Edit-JsonText -Json $base -Operation @(@{ Pointer = '/recoveryPoint/tierNative'; ValueJson = $case.ValueJson })
            if ((Get-SchemaVerdict -Json $json -SchemaText $schemaText).IsValid -ne $case.Valid) {
                $shown = if ($case.ValueJson.Length -gt 40) { $case.ValueJson.Substring(0, 37) + '...' } else { $case.ValueJson }
                'tierNative {0} should be {1}' -f $shown, $(if ($case.Valid) { 'accepted' } else { 'refused' })
            }
        }
        @($wrong) | Should -BeNullOrEmpty
    }

    It 'takes no native word next to the tier unavailable, and takes one or none next to every other tier' {
        $schemaText = Get-SchemaText -Relative $script:ProviderSchema
        $base = Get-FixtureText -Topic 'restore-provider-result' -Kind 'valid' -Name 'provider-minimal'
        $cases = [System.Collections.Generic.List[hashtable]]::new()
        foreach ($tier in @('snapshot', 'vault', 'pitr', 'replica', 'repository', 'unknown')) {
            $setTier = @{ Pointer = '/recoveryPoint/tier'; ValueJson = ('"' + $tier + '"') }
            $cases.Add(@{ Shown = ($tier + ' with a native word'); Operation = @($setTier); Valid = $true })
            $cases.Add(@{ Shown = ($tier + ' without a native word'); Operation = @($setTier, @{ Pointer = '/recoveryPoint/tierNative'; Drop = $true }); Valid = $true })
        }
        $setUnavailable = @{ Pointer = '/recoveryPoint/tier'; ValueJson = '"unavailable"' }
        $cases.Add(@{ Shown = 'unavailable with a native word'; Operation = @($setUnavailable); Valid = $false })
        $cases.Add(@{ Shown = 'unavailable without a native word'; Operation = @($setUnavailable, @{ Pointer = '/recoveryPoint/tierNative'; Drop = $true }); Valid = $true })
        $wrong = foreach ($case in $cases) {
            $json = Edit-JsonText -Json $base -Operation $case.Operation
            if ((Get-SchemaVerdict -Json $json -SchemaText $schemaText).IsValid -ne $case.Valid) { '{0} should be {1}' -f $case.Shown, $(if ($case.Valid) { 'accepted' } else { 'refused' }) }
        }
        @($wrong) | Should -BeNullOrEmpty
    }

    It 'writes what the native word is into its description' {
        @(Get-PhraseProblem -Text (Get-RecoveryPointDescription -Member 'tierNative') -Phrase $script:TierNativePhrase) | Should -BeNullOrEmpty
    }
}

Describe 'restore-provider-result contract: pre-flight that is unavailable' {

    It 'refuses a <Member> that is not null next to an unavailable check, and accepts the same value next to a pass-only pre-flight' -ForEach @(
        @{ Member = 'recoveryPoint' }
        @{ Member = 'requestedAt' }
        @{ Member = 'jobStartedAt' }
        @{ Member = 'jobCompletedAt' }
        @{ Member = 'dataReadyAt' }
    ) {
        $schemaText = Get-SchemaText -Relative $script:ProviderSchema
        $allNull = Get-FixtureText -Topic 'restore-provider-result' -Kind 'valid' -Name 'unavailable-preflight'
        $control = Get-SchemaVerdict -Json $allNull -SchemaText $schemaText
        $control.IsValid | Should -BeTrue -Because ('the control, with every member null, is valid: ' + ($control.Messages -join '; '))
        $withValue = Edit-JsonText -Json $allNull -Operation @(@{ Pointer = '/' + $Member; ValueJson = (Get-NonNullMemberJson -Member $Member) })
        (Get-SchemaVerdict -Json $withValue -SchemaText $schemaText).IsValid | Should -BeFalse -Because "an unavailable check leaves $Member null"
        $passOnly = Edit-JsonText -Json $withValue -Operation @(@{ Pointer = '/preflight/checks/0'; ValueJson = '{"id":"target-vnet","state":"pass"}' })
        $verdict = Get-SchemaVerdict -Json $passOnly -SchemaText $schemaText
        $verdict.IsValid | Should -BeTrue -Because ('the same value of {0} is valid when no check is unavailable: {1}' -f $Member, ($verdict.Messages -join '; '))
    }

    It 'refuses an unavailable check wherever it stands and however many there are, and accepts a pre-flight with none, when the recovery point and the timings are set' {
        $schemaText = Get-SchemaText -Relative $script:ProviderSchema
        $base = Get-FixtureText -Topic 'restore-provider-result' -Kind 'valid' -Name 'provider-minimal'
        $unavailable = '{"id":"target-vnet","state":"unavailable","reason":"target-vnet"}'
        $otherUnavailable = '{"id":"region","state":"unavailable","reason":"region"}'
        $pass = '{"id":"region","state":"pass"}'
        $cases = @(
            @{ Checks = "[$unavailable]"; Valid = $false }
            @{ Checks = "[$unavailable,$pass]"; Valid = $false }
            @{ Checks = "[$pass,$unavailable]"; Valid = $false }
            @{ Checks = "[$pass,$pass,$unavailable]"; Valid = $false }
            @{ Checks = "[$pass,$unavailable,$pass]"; Valid = $false }
            @{ Checks = "[$unavailable,$otherUnavailable]"; Valid = $false }
            @{ Checks = "[$pass]"; Valid = $true }
            @{ Checks = "[$pass,$pass]"; Valid = $true }
            @{ Checks = '[]'; Valid = $true }
        )
        $wrong = foreach ($case in $cases) {
            $json = Edit-JsonText -Json $base -Operation @(@{ Pointer = '/preflight/checks'; ValueJson = $case.Checks })
            if ((Get-SchemaVerdict -Json $json -SchemaText $schemaText).IsValid -ne $case.Valid) { 'checks {0} should be {1}' -f $case.Checks, $(if ($case.Valid) { 'accepted' } else { 'refused' }) }
        }
        @($wrong) | Should -BeNullOrEmpty
    }

    It 'accepts every list of checks, with an unavailable one or without, when the recovery point and the four timings are all null' {
        $schemaText = Get-SchemaText -Relative $script:ProviderSchema
        $base = Get-FixtureText -Topic 'restore-provider-result' -Kind 'valid' -Name 'provider-minimal'
        $unavailable = '{"id":"target-vnet","state":"unavailable","reason":"target-vnet"}'
        $otherUnavailable = '{"id":"region","state":"unavailable","reason":"region"}'
        $pass = '{"id":"region","state":"pass"}'
        $wrong = foreach ($checks in @("[$unavailable]", "[$pass,$unavailable]", "[$unavailable,$otherUnavailable]", "[$pass]", '[]')) {
            $operation = @(@{ Pointer = '/preflight/checks'; ValueJson = $checks }) + $script:NullMemberOperation
            $json = Edit-JsonText -Json $base -Operation $operation
            if (-not (Get-SchemaVerdict -Json $json -SchemaText $schemaText).IsValid) { 'checks {0} with every member null should be accepted' -f $checks }
        }
        @($wrong) | Should -BeNullOrEmpty
    }

    It 'judges only the recovery point and the four timings: refs, a failure, measurements, findings, a resolution and a cost stay free' {
        $schemaText = Get-SchemaText -Relative $script:ProviderSchema
        $allNull = Get-FixtureText -Topic 'restore-provider-result' -Kind 'valid' -Name 'unavailable-preflight'
        $minimal = Read-JsonNode -Text (Get-FixtureText -Topic 'restore-provider-result' -Kind 'valid' -Name 'provider-minimal')
        $cases = @(
            @{ Pointer = '/restoredRefs'; ValueJson = $minimal['restoredRefs'].ToJsonString() }
            @{ Pointer = '/cleanupRefs'; ValueJson = $minimal['cleanupRefs'].ToJsonString() }
            @{ Pointer = '/failure'; ValueJson = '{"reason":"target-vnet","detail":"The target network is not there."}' }
            @{ Pointer = '/measurements'; ValueJson = '[{"name":"restore.warmshell.swap","value":42,"unit":"s","source":"forge-timer","observedAt":"2026-10-22T08:10:30Z"}]' }
            @{ Pointer = '/findings'; ValueJson = '[{"id":"f-001","severity":"info","category":"configuration","title":"The pre-flight was unavailable"}]' }
            @{ Pointer = '/resolution'; ValueJson = '{"chosen":null,"skipped":[{"id":"example-oss-restore","reason":"lower-precedence"}]}' }
            @{ Pointer = '/cost'; ValueJson = '{"estimatedUsd":0.25,"unit":"restore"}' }
        )
        $wrong = foreach ($case in $cases) {
            $json = Edit-JsonText -Json $allNull -Operation @(@{ Pointer = $case.Pointer; ValueJson = $case.ValueJson })
            if (-not (Get-SchemaVerdict -Json $json -SchemaText $schemaText).IsValid) { '{0} next to an unavailable check should be accepted' -f $case.Pointer }
        }
        @($wrong) | Should -BeNullOrEmpty
    }

    It 'holds the rule as one if/then at the root, whose then names the five members and nothing else' {
        $root = Get-SchemaNode -Relative $script:ProviderSchema
        $then = Get-JsonNodeAt -Node $root -Path @('then')
        ($null -ne (Get-JsonNodeAt -Node $root -Path @('if'))) | Should -BeTrue -Because 'the root holds the if of the rule'
        ($null -ne $then) | Should -BeTrue -Because 'the root holds the then of the rule'
        Get-JsonKeyList -Node $then | Should -Be @('properties')
        $members = Get-JsonNodeAt -Node $then -Path @('properties')
        Get-JsonKeyList -Node $members | Should -Be (Get-OrdinalSorted -Value $script:PreflightNullMember)
        $wrong = foreach ($member in $script:PreflightNullMember) {
            if ((Get-JsonMemberText -Node $members[$member] -Name 'type') -cne '"null"') { $member }
        }
        @($wrong) | Should -BeNullOrEmpty -Because 'each of the five members must be null'
    }
}

Describe 'generic v2 stage result' {

    It 'is closed, requires the members of the envelope and has no scores' {
        $root = Get-SchemaNode -Relative $script:EnvelopeSchema
        Get-JsonMemberText -Node $root -Name 'additionalProperties' | Should -BeExactly 'false'
        $required = @('schemaVersion', 'runId', 'evidence', 'stage', 'status', 'timestamp', 'durationMs', 'data', 'moduleResults', 'coverage')
        Get-OrdinalSorted -Value (Get-JsonStringList -Node $root['required']) | Should -Be (Get-OrdinalSorted -Value $required)
        Get-JsonKeyList -Node $root['properties'] | Should -Be (Get-OrdinalSorted -Value $required)
    }

    It 'keeps the inline definition <DefinitionName> equal to the stage-result contract definition' -ForEach @(
        @{ DefinitionName = 'nativeResult' }
        @{ DefinitionName = 'module' }
        @{ DefinitionName = 'finding' }
        @{ DefinitionName = 'category' }
        @{ DefinitionName = 'severity' }
        @{ DefinitionName = 'measurement' }
        @{ DefinitionName = 'evidence' }
        @{ DefinitionName = 'cost' }
        @{ DefinitionName = 'coverage' }
        @{ DefinitionName = 'scope' }
        @{ DefinitionName = 'timestamp' }
        @{ DefinitionName = 'token' }
    ) {
        Get-DefinitionCanonical -Relative $script:EnvelopeSchema -Name $DefinitionName |
            Should -BeExactly (Get-DefinitionCanonical -Relative $script:ResultSchema -Name $DefinitionName)
    }

    It 'keeps the definition <DefinitionName> equal to the scan foundation stage 4 definition' -ForEach @(
        @{ DefinitionName = 'stageCoverage' }
        @{ DefinitionName = 'token' }
        @{ DefinitionName = 'timestamp' }
    ) {
        Get-DefinitionCanonical -Relative $script:EnvelopeSchema -Name $DefinitionName |
            Should -BeExactly (Get-DefinitionCanonical -Relative $script:ScanStage4Schema -Name $DefinitionName)
    }

    It 'lists only native stage-module results in moduleResults' {
        $items = Get-JsonNodeAt -Node (Get-SchemaNode -Relative $script:EnvelopeSchema) -Path @('properties', 'moduleResults', 'items', '$ref')
        $items.ToString() | Should -BeExactly '#/$defs/nativeResult'
    }

    It 'takes the stages 0 to 6 and no other number' {
        $schemaText = Get-SchemaText -Relative $script:EnvelopeSchema
        $base = Get-FixtureText -Topic 'stage-result-v2' -Kind 'valid' -Name 'skip-record'
        $wrong = foreach ($case in @(
                @{ ValueJson = '0'; Valid = $true }, @{ ValueJson = '1'; Valid = $true }, @{ ValueJson = '2'; Valid = $true }, @{ ValueJson = '3'; Valid = $true }
                @{ ValueJson = '4'; Valid = $true }, @{ ValueJson = '5'; Valid = $true }, @{ ValueJson = '6'; Valid = $true }
                @{ ValueJson = '7'; Valid = $false }, @{ ValueJson = '-1'; Valid = $false }, @{ ValueJson = '2.5'; Valid = $false }
                @{ ValueJson = '"2"'; Valid = $false }, @{ ValueJson = 'null'; Valid = $false }, @{ ValueJson = '"security-scan"'; Valid = $false }
            )) {
            $json = Edit-JsonText -Json $base -Operation @(@{ Pointer = '/stage'; ValueJson = $case.ValueJson })
            if ((Get-SchemaVerdict -Json $json -SchemaText $schemaText).IsValid -ne $case.Valid) { 'stage {0} should be {1}' -f $case.ValueJson, $(if ($case.Valid) { 'accepted' } else { 'refused' }) }
        }
        @($wrong) | Should -BeNullOrEmpty
    }

    It 'takes the statuses, the evidence labels, the run ids, the timestamp, the duration and the data of the envelope' {
        $schemaText = Get-SchemaText -Relative $script:EnvelopeSchema
        $base = Get-FixtureText -Topic 'stage-result-v2' -Kind 'valid' -Name 'skip-record'
        $cases = @(
            @{ Pointer = '/status'; ValueJson = '"Pass"'; Valid = $true }
            @{ Pointer = '/status'; ValueJson = '"Fail"'; Valid = $true }
            @{ Pointer = '/status'; ValueJson = '"success"'; Valid = $true }
            @{ Pointer = '/status'; ValueJson = '"failure"'; Valid = $true }
            @{ Pointer = '/status'; ValueJson = '"Success"'; Valid = $false }
            @{ Pointer = '/status'; ValueJson = '"partial"'; Valid = $false }
            @{ Pointer = '/status'; ValueJson = '"PASS"'; Valid = $false }
            @{ Pointer = '/evidence'; ValueJson = '"mock"'; Valid = $true }
            @{ Pointer = '/evidence'; ValueJson = '"plugin"'; Valid = $true }
            @{ Pointer = '/evidence'; ValueJson = '"live"'; Valid = $true }
            @{ Pointer = '/evidence'; ValueJson = '"mixed"'; Valid = $false }
            @{ Pointer = '/evidence'; ValueJson = '""'; Valid = $false }
            @{ Pointer = '/runId'; ValueJson = '"dr-20261022-0a1b2c3d"'; Valid = $true }
            @{ Pointer = '/runId'; ValueJson = '"a"'; Valid = $true }
            @{ Pointer = '/runId'; ValueJson = '"0"'; Valid = $true }
            @{ Pointer = '/runId'; ValueJson = '"a-b"'; Valid = $true }
            @{ Pointer = '/runId'; ValueJson = ('"a' + ('b' * 39) + '"'); Valid = $true }
            @{ Pointer = '/runId'; ValueJson = ('"a' + ('b' * 40) + '"'); Valid = $false }
            @{ Pointer = '/runId'; ValueJson = '""'; Valid = $false }
            @{ Pointer = '/runId'; ValueJson = '"-a"'; Valid = $false }
            @{ Pointer = '/runId'; ValueJson = '"a_b"'; Valid = $false }
            @{ Pointer = '/runId'; ValueJson = '"dr-20261022-0a1b2c3d\n"'; Valid = $false }
            @{ Pointer = '/timestamp'; ValueJson = '"2026-10-22"'; Valid = $false }
            @{ Pointer = '/timestamp'; ValueJson = '"2026-10-22T08:20:00Z\n"'; Valid = $false }
            @{ Pointer = '/durationMs'; ValueJson = '-1'; Valid = $false }
            @{ Pointer = '/data'; ValueJson = '{"gate":{"outcome":"pass","reasons":[]},"anything":1}'; Valid = $true }
            @{ Pointer = '/data'; ValueJson = 'null'; Valid = $false }
            @{ Pointer = '/moduleResults'; ValueJson = 'null'; Valid = $false }
            @{ Pointer = '/coverage'; ValueJson = '{"fraction":1.5,"recommended":[],"incomplete":[],"requiredIncomplete":[]}'; Valid = $false }
            @{ Pointer = '/coverage'; ValueJson = '{"fraction":1,"recommended":[],"incomplete":[]}'; Valid = $false }
            @{ Pointer = '/coverage'; ValueJson = '{"fraction":1,"recommended":[],"incomplete":[],"requiredIncomplete":[],"extra":1}'; Valid = $false }
            @{ Pointer = '/coverage'; ValueJson = '{"fraction":0.5,"recommended":["example-malware"],"incomplete":["example-malware"],"requiredIncomplete":["example-malware"]}'; Valid = $true }
            @{ Pointer = '/coverage'; ValueJson = '{"fraction":0.5,"recommended":["Example Malware"],"incomplete":[],"requiredIncomplete":[]}'; Valid = $false }
        )
        $wrong = foreach ($case in $cases) {
            $json = Edit-JsonText -Json $base -Operation @(@{ Pointer = $case.Pointer; ValueJson = $case.ValueJson })
            if ((Get-SchemaVerdict -Json $json -SchemaText $schemaText).IsValid -ne $case.Valid) {
                $shown = if ($case.ValueJson.Length -gt 50) { $case.ValueJson.Substring(0, 47) + '...' } else { $case.ValueJson }
                '{0} = {1} should be {2}' -f $case.Pointer, $shown, $(if ($case.Valid) { 'accepted' } else { 'refused' })
            }
        }
        @($wrong) | Should -BeNullOrEmpty
    }

    It 'refuses a legacy scan result as a module result' {
        $legacy = Get-FixtureText -Topic 'stage-module-result' -Kind 'valid' -Name 'legacy-scan-with-cost'
        $json = Edit-JsonText -Json (Get-FixtureText -Topic 'stage-result-v2' -Kind 'valid' -Name 'skip-record') -Operation @(@{ Pointer = '/moduleResults'; ValueJson = ('[' + $legacy + ']') })
        (Get-SchemaVerdict -Json $json -SchemaText (Get-SchemaText -Relative $script:EnvelopeSchema)).IsValid | Should -BeFalse
    }

    It 'carries the module result <Native> of the stage-result fixtures unchanged in <Envelope>' -ForEach @(
        @{ Envelope = 'protect-record'; Native = 'native-protect' }
        @{ Envelope = 'stage-2-orchestrated'; Native = 'native-restore' }
        @{ Envelope = 'stage-2-utc-measurements'; Native = 'native-utc-measurements' }
    ) {
        $inner = Get-JsonNodeAt -Node (Read-JsonNode -Text (Get-FixtureText -Topic 'stage-result-v2' -Kind 'valid' -Name $Envelope)) -Path @('moduleResults', 0)
        ConvertTo-CanonicalJson -Node $inner | Should -BeExactly (ConvertTo-CanonicalJson -Node (Read-JsonNode -Text (Get-FixtureText -Topic 'stage-module-result' -Kind 'valid' -Name $Native)))
    }
}

Describe 'the stage-descriptor contract stage module descriptor' {

    It 'is the scan-descriptor descriptor with tier for priority and the members of the stage-descriptor contract added' {
        $scanSchema = Get-SchemaNode -Relative $script:ScanDescriptorSchema
        $stageSchema = Get-SchemaNode -Relative $script:DescriptorSchema
        Get-JsonMemberText -Node $stageSchema -Name 'additionalProperties' | Should -BeExactly 'false'
        $requiredSource = @(Get-JsonStringList -Node $scanSchema['required'] | Where-Object { $_ -cne 'priority' })
        Get-OrdinalSorted -Value (Get-JsonStringList -Node $stageSchema['required']) |
            Should -Be (Get-OrdinalSorted -Value ($requiredSource + @('tier', 'stage', 'maturity', 'native')))
        $propertiesSource = @(Get-JsonKeyList -Node $scanSchema['properties'] | Where-Object { $_ -cne 'priority' })
        Get-JsonKeyList -Node $stageSchema['properties'] |
            Should -Be (Get-OrdinalSorted -Value ($propertiesSource + @('tier', 'stage', 'maturity', 'native', 'parity', 'licence', 'tool', 'reasons')))
    }

    It 'keeps the scan-descriptor contract property <PropertyName> unchanged' -ForEach @(
        @{ PropertyName = 'id' }
        @{ PropertyName = 'displayName' }
        @{ PropertyName = 'status' }
        @{ PropertyName = 'appliesTo' }
        @{ PropertyName = 'verdictSource' }
        @{ PropertyName = 'weight' }
        @{ PropertyName = 'prerequisites' }
        @{ PropertyName = 'defaults' }
        @{ PropertyName = 'options' }
        @{ PropertyName = 'billing' }
        @{ PropertyName = 'egress' }
        @{ PropertyName = 'identityRoles' }
        @{ PropertyName = 'implementation' }
        @{ PropertyName = 'docs' }
        @{ PropertyName = 'retires' }
    ) {
        $actual = Get-JsonNodeAt -Node (Get-SchemaNode -Relative $script:DescriptorSchema) -Path @('properties', $PropertyName)
        $source = Get-JsonNodeAt -Node (Get-SchemaNode -Relative $script:ScanDescriptorSchema) -Path @('properties', $PropertyName)
        ConvertTo-CanonicalJson -Node $actual | Should -BeExactly (ConvertTo-CanonicalJson -Node $source)
    }

    It 'keeps the scan-descriptor contract definition <DefinitionName> unchanged' -ForEach @(
        @{ DefinitionName = 'token' }
        @{ DefinitionName = 'cellDefault' }
        @{ DefinitionName = 'byCellType' }
        @{ DefinitionName = 'advisoryCellDefault' }
        @{ DefinitionName = 'advisoryOnlyByCellType' }
        @{ DefinitionName = 'options' }
        @{ DefinitionName = 'billing' }
        @{ DefinitionName = 'implementation' }
    ) {
        Get-DefinitionCanonical -Relative $script:DescriptorSchema -Name $DefinitionName |
            Should -BeExactly (Get-DefinitionCanonical -Relative $script:ScanDescriptorSchema -Name $DefinitionName)
    }

    It 'extends the prerequisite kinds of the scan-descriptor contract by network, quota and tool and changes nothing else' {
        $expected = Get-DefinitionNode -Relative $script:ScanDescriptorSchema -Name 'prerequisite'
        $expected['properties']['kind']['enum'] = Read-JsonNode -Text ('[' + ((@($script:PrerequisiteKinds) | ForEach-Object { ConvertTo-JsonString -Value $_ }) -join ',') + ']')
        ConvertTo-CanonicalJson -Node $expected | Should -BeExactly (Get-DefinitionCanonical -Relative $script:DescriptorSchema -Name 'prerequisite')
    }

    It 'replaces the role scopes of the scan-descriptor contract by the eight of the stage-descriptor contract and changes nothing else' {
        $expected = Get-DefinitionNode -Relative $script:ScanDescriptorSchema -Name 'identityRole'
        $expected['properties']['scope']['enum'] = Read-JsonNode -Text ('[' + ((@($script:RoleScopes) | ForEach-Object { ConvertTo-JsonString -Value $_ }) -join ',') + ']')
        ConvertTo-CanonicalJson -Node $expected | Should -BeExactly (Get-DefinitionCanonical -Relative $script:DescriptorSchema -Name 'identityRole')
    }

    It 'the scan-descriptor contract role scopes are the ones that the README lists for a scan descriptor' {
        $scopes = Get-JsonStringList -Node (Get-JsonNodeAt -Node (Get-DefinitionNode -Relative $script:ScanDescriptorSchema -Name 'identityRole') -Path @('properties', 'scope', 'enum'))
        $scopes | Should -Be $script:ScanRoleScopes
    }

    It 'lists the nine scan classes of the scan-descriptor contract and then the fourteen others, and the eight stages' {
        $properties = (Get-SchemaNode -Relative $script:DescriptorSchema)['properties']
        Get-JsonStringList -Node (Get-JsonNodeAt -Node $properties -Path @('class', 'enum')) | Should -Be ($script:ScanClasses + $script:StageClasses)
        Get-JsonStringList -Node (Get-JsonNodeAt -Node $properties -Path @('stage', 'enum')) | Should -Be $script:Stages
        $source = Get-JsonStringList -Node (Get-JsonNodeAt -Node (Get-SchemaNode -Relative $script:ScanDescriptorSchema) -Path @('properties', 'class', 'enum'))
        $source | Should -Be $script:ScanClasses
    }

    It 'keeps both scan-descriptor rules for classification and ai-triage' {
        $scanSchema = (Get-SchemaNode -Relative $script:ScanDescriptorSchema)['allOf']
        $stageSchema = (Get-SchemaNode -Relative $script:DescriptorSchema)['allOf']
        $present = @(foreach ($rule in $stageSchema) { ConvertTo-CanonicalJson -Node $rule })
        foreach ($rule in $scanSchema) { $present | Should -Contain (ConvertTo-CanonicalJson -Node $rule) }
    }

    It 'accepts a class only on the right side of the scan stage' {
        $wrong = foreach ($stage in $script:Stages) {
            foreach ($class in ($script:ScanClasses + $script:StageClasses)) {
                $isValid = Test-DescriptorVariant -Base 'non-native-off' -Operation @(@{ Pointer = '/stage'; ValueJson = (ConvertTo-JsonString -Value $stage) }, @{ Pointer = '/class'; ValueJson = (ConvertTo-JsonString -Value $class) })
                $shouldBeValid = ([string]::Equals($stage, 'scan', [System.StringComparison]::Ordinal)) -eq ($script:ScanClasses -ccontains $class)
                if ($isValid -ne $shouldBeValid) { '{0} on the {1} stage should be {2}' -f $class, $stage, $(if ($shouldBeValid) { 'accepted' } else { 'refused' }) }
            }
        }
        @($wrong) | Should -BeNullOrEmpty
    }

    It 'lets a lifecycle job and an operator tool take the stage that is nearest to where they run' {
        Test-DescriptorVariant -Base 'non-native-off' -Operation @(@{ Pointer = '/stage'; ValueJson = '"protect"' }, @{ Pointer = '/class'; ValueJson = '"operator-tool"' }) | Should -BeTrue
        Test-DescriptorVariant -Base 'non-native-off' -Operation @(@{ Pointer = '/stage'; ValueJson = '"score"' }, @{ Pointer = '/class'; ValueJson = '"lifecycle-job"' }) | Should -BeTrue
        Test-DescriptorVariant -Base 'non-native-off' -Operation @(@{ Pointer = '/stage'; ValueJson = '"respond"' }, @{ Pointer = '/class'; ValueJson = '"lifecycle-job"' }) | Should -BeTrue
    }

    It 'accepts the eight stage-module role scopes and refuses the scan-only spellings' {
        $wrong = foreach ($scope in ($script:RoleScopes + $script:ScanRoleScopes + @('tenant', 'Twin-RG', ''))) {
            $isValid = Test-DescriptorVariant -Base 'restore-provider-ga' -Operation @(@{ Pointer = '/identityRoles/0/scope'; ValueJson = (ConvertTo-JsonString -Value $scope) })
            if ($isValid -ne ($script:RoleScopes -ccontains $scope)) { 'scope "{0}" is {1}' -f $scope, $(if ($isValid) { 'accepted' } else { 'refused' }) }
        }
        @($wrong) | Should -BeNullOrEmpty
    }

    It 'accepts the nine prerequisite kinds and refuses any other' {
        $wrong = foreach ($kind in ($script:PrerequisiteKinds + @('firewall', 'Network', ''))) {
            $isValid = Test-DescriptorVariant -Base 'restore-provider-ga' -Operation @(@{ Pointer = '/prerequisites/0/kind'; ValueJson = (ConvertTo-JsonString -Value $kind) })
            if ($isValid -ne ($script:PrerequisiteKinds -ccontains $kind)) { 'kind "{0}" is {1}' -f $kind, $(if ($isValid) { 'accepted' } else { 'refused' }) }
        }
        @($wrong) | Should -BeNullOrEmpty
    }

    It 'takes unique reason tokens, at most 64 of them' {
        $sixtyFour = @(0..63 | ForEach-Object { 'r' + $_.ToString('D2') })
        $sixtyFive = @(0..64 | ForEach-Object { 'r' + $_.ToString('D2') })
        $toArray = { param([string[]]$Tokens) '[' + ((@($Tokens) | ForEach-Object { ConvertTo-JsonString -Value $_ }) -join ',') + ']' }
        $cases = @(
            @{ Reasons = '[]'; Valid = $true; Shown = 'no reason' }
            @{ Reasons = (& $toArray @('in-place-only')); Valid = $true; Shown = 'one reason' }
            @{ Reasons = (& $toArray $sixtyFour); Valid = $true; Shown = '64 reasons' }
            @{ Reasons = (& $toArray $sixtyFive); Valid = $false; Shown = '65 reasons' }
            @{ Reasons = (& $toArray @('a', 'a')); Valid = $false; Shown = 'a repeated reason' }
            @{ Reasons = (& $toArray @('a', 'A')); Valid = $false; Shown = 'a reason with a capital' }
            @{ Reasons = '"in-place-only"'; Valid = $false; Shown = 'a string instead of an array' }
        )
        $wrong = foreach ($case in $cases) {
            if ((Test-DescriptorVariant -Base 'restore-provider-ga' -Operation @(@{ Pointer = '/reasons'; ValueJson = $case.Reasons })) -ne $case.Valid) { '{0} should be {1}' -f $case.Shown, $(if ($case.Valid) { 'accepted' } else { 'refused' }) }
        }
        @($wrong) | Should -BeNullOrEmpty
    }

    It 'takes a reason token of the reason-token shape: lowercase letters, digits and dashes, at most 64 characters' {
        $wrong = foreach ($case in @(
                @{ Token = 'a'; Valid = $true }
                @{ Token = '0a'; Valid = $true }
                @{ Token = 'in-place-only'; Valid = $true }
                @{ Token = ('a' * 64); Valid = $true }
                @{ Token = ('a' * 65); Valid = $false }
                @{ Token = '-a'; Valid = $false }
                @{ Token = 'A'; Valid = $false }
                @{ Token = 'a_b'; Valid = $false }
                @{ Token = 'a b'; Valid = $false }
                @{ Token = ''; Valid = $false }
                @{ Token = "in-place-only`n"; Valid = $false }
            )) {
            $isValid = Test-DescriptorVariant -Base 'restore-provider-ga' -Operation @(@{ Pointer = '/reasons'; ValueJson = ('[' + (ConvertTo-JsonString -Value $case.Token) + ']') })
            if ($isValid -ne $case.Valid) { 'token of {0} characters should be {1}' -f $case.Token.Length, $(if ($case.Valid) { 'accepted' } else { 'refused' }) }
        }
        @($wrong) | Should -BeNullOrEmpty
    }

    It 'takes the four tiers, the group names and the parity tags' {
        $cases = @(
            @{ Base = 'restore-provider-ga'; Pointer = '/tier'; ValueJson = '"P1"'; Valid = $true }
            @{ Base = 'restore-provider-ga'; Pointer = '/tier'; ValueJson = '"P4"'; Valid = $true }
            @{ Base = 'restore-provider-ga'; Pointer = '/tier'; ValueJson = '"P0"'; Valid = $false }
            @{ Base = 'restore-provider-ga'; Pointer = '/tier'; ValueJson = '"p1"'; Valid = $false }
            @{ Base = 'restore-provider-ga'; Pointer = '/tier'; ValueJson = '""'; Valid = $false }
            @{ Base = 'restore-provider-ga'; Pointer = '/group'; ValueJson = '"stage-framework"'; Valid = $true }
            @{ Base = 'restore-provider-ga'; Pointer = '/group'; ValueJson = '"core-security"'; Valid = $true }
            @{ Base = 'restore-provider-ga'; Pointer = '/group'; ValueJson = '"recoverability-surfaces"'; Valid = $true }
            @{ Base = 'restore-provider-ga'; Pointer = '/group'; ValueJson = '"1A"'; Valid = $false }
            @{ Base = 'restore-provider-ga'; Pointer = '/group'; ValueJson = '"STAGE-FRAMEWORK"'; Valid = $false }
            @{ Base = 'restore-provider-ga'; Pointer = '/group'; ValueJson = '"131A"'; Valid = $false }
            @{ Base = 'restore-provider-ga'; Pointer = '/group'; ValueJson = '"13AB"'; Valid = $false }
            @{ Base = 'restore-provider-ga'; Pointer = '/group'; ValueJson = '"Core-Security"'; Valid = $false }
            @{ Base = 'restore-provider-ga'; Pointer = '/group'; ValueJson = '"stage-framework\n"'; Valid = $false }
            @{ Base = 'non-native-off'; Pointer = '/parity'; ValueJson = '["NATIVE"]'; Valid = $true }
            @{ Base = 'non-native-off'; Pointer = '/parity'; ValueJson = '["NATIVE","NATIVE+OSS","PARTIAL","NOT REPLICABLE"]'; Valid = $true }
            @{ Base = 'non-native-off'; Pointer = '/parity'; ValueJson = '["EXACT"]'; Valid = $false }
            @{ Base = 'non-native-off'; Pointer = '/parity'; ValueJson = '["native"]'; Valid = $false }
            @{ Base = 'non-native-off'; Pointer = '/parity'; ValueJson = '["PARTIAL","PARTIAL"]'; Valid = $false }
            @{ Base = 'non-native-off'; Pointer = '/parity'; ValueJson = '"PARTIAL"'; Valid = $false }
            @{ Base = 'restore-provider-ga'; Pointer = '/native'; ValueJson = '"true"'; Valid = $false }
            @{ Base = 'restore-provider-ga'; Pointer = '/weight'; ValueJson = '-1'; Valid = $false }
            @{ Base = 'restore-provider-ga'; Pointer = '/appliesTo'; ValueJson = '[]'; Valid = $false }
            @{ Base = 'restore-provider-ga'; Pointer = '/docs'; ValueJson = '["S5"]'; Valid = $false }
        )
        $wrong = foreach ($case in $cases) {
            if ((Test-DescriptorVariant -Base $case.Base -Operation @(@{ Pointer = $case.Pointer; ValueJson = $case.ValueJson })) -ne $case.Valid) { '{0} = {1} should be {2}' -f $case.Pointer, $case.ValueJson, $(if ($case.Valid) { 'accepted' } else { 'refused' }) }
        }
        @($wrong) | Should -BeNullOrEmpty
    }

    It 'takes ga, preview and planned, and oss only with a licence and a tool' {
        $wrong = foreach ($case in @(
                @{ Maturity = 'ga'; Valid = $true }, @{ Maturity = 'preview'; Valid = $true }, @{ Maturity = 'planned'; Valid = $true }
                @{ Maturity = 'oss'; Valid = $false }, @{ Maturity = 'beta'; Valid = $false }, @{ Maturity = 'GA'; Valid = $false }
            )) {
            $isValid = Test-DescriptorVariant -Base 'non-native-off' -Operation @(@{ Pointer = '/maturity'; ValueJson = (ConvertTo-JsonString -Value $case.Maturity) })
            if ($isValid -ne $case.Valid) { 'maturity "{0}" should be {1}' -f $case.Maturity, $(if ($case.Valid) { 'accepted' } else { 'refused' }) }
        }
        Test-DescriptorVariant -Base 'oss-with-licence-and-tool' -Operation @(@{ Pointer = '/licence'; Drop = $true }, @{ Pointer = '/tool'; Drop = $true }) | Should -BeFalse
        @($wrong) | Should -BeNullOrEmpty
    }

    It 'forbids a default required true in every CELL type of a preview module' {
        $wrong = foreach ($cellType in $script:CellTypes) {
            $pointer = '/defaults/byCellType/' + $cellType
            $required = Test-DescriptorVariant -Base 'preview-advisory' -Operation @(@{ Pointer = $pointer; ValueJson = '{"enabled":true,"mode":"gate","required":true}' })
            $notRequired = Test-DescriptorVariant -Base 'preview-advisory' -Operation @(@{ Pointer = $pointer; ValueJson = '{"enabled":true,"mode":"gate","required":false}' })
            if ($required) { '{0}: required true is accepted on a preview module' -f $cellType }
            if (-not $notRequired) { '{0}: required false is refused on a preview module' -f $cellType }
        }
        $wrongGa = foreach ($cellType in $script:CellTypes) {
            if (-not (Test-DescriptorVariant -Base 'restore-provider-ga' -Operation @(@{ Pointer = ('/defaults/byCellType/' + $cellType); ValueJson = '{"enabled":true,"mode":"gate","required":true}' }))) { '{0}: required true is refused on a ga module' -f $cellType }
        }
        @($wrong) + @($wrongGa) | Should -BeNullOrEmpty
    }

    It 'forbids a default enabled true in every CELL type of a module that is not native' {
        $wrong = foreach ($cellType in $script:CellTypes) {
            $pointer = '/defaults/byCellType/' + $cellType
            $enabled = Test-DescriptorVariant -Base 'non-native-off' -Operation @(@{ Pointer = $pointer; ValueJson = '{"enabled":true,"mode":"advisory","required":false}' })
            $nativeEnabled = Test-DescriptorVariant -Base 'non-native-off' -Operation @(@{ Pointer = '/native'; ValueJson = 'true' }, @{ Pointer = $pointer; ValueJson = '{"enabled":true,"mode":"advisory","required":false}' })
            if ($enabled) { '{0}: enabled true is accepted on a module that is not native' -f $cellType }
            if (-not $nativeEnabled) { '{0}: enabled true is refused on a native module' -f $cellType }
        }
        @($wrong) | Should -BeNullOrEmpty
    }

    It 'keeps classification and ai-triage advisory and never required, and gives ai-triage the weight 0' {
        $wrong = [System.Collections.Generic.List[string]]::new()
        foreach ($cellType in $script:CellTypes) {
            $pointer = '/defaults/byCellType/' + $cellType
            if (Test-DescriptorVariant -Base 'scan-classification-advisory' -Operation @(@{ Pointer = $pointer; ValueJson = '{"enabled":true,"mode":"gate","required":false}' })) { $wrong.Add('classification: gate accepted in ' + $cellType) }
            if (Test-DescriptorVariant -Base 'scan-classification-advisory' -Operation @(@{ Pointer = $pointer; ValueJson = '{"enabled":true,"mode":"gate","required":true}' })) { $wrong.Add('classification: required accepted in ' + $cellType) }
            if (Test-DescriptorVariant -Base 'scan-ai-triage-advisory' -Operation @(@{ Pointer = $pointer; ValueJson = '{"enabled":true,"mode":"gate","required":false}' })) { $wrong.Add('ai-triage: gate accepted in ' + $cellType) }
        }
        if (-not (Test-DescriptorVariant -Base 'scan-ai-triage-advisory' -Operation @(@{ Pointer = '/weight'; ValueJson = '0' }))) { $wrong.Add('ai-triage: weight 0 refused') }
        foreach ($weight in @('0.5', '1', '3')) {
            if (Test-DescriptorVariant -Base 'scan-ai-triage-advisory' -Operation @(@{ Pointer = '/weight'; ValueJson = $weight })) { $wrong.Add('ai-triage: weight ' + $weight + ' accepted') }
        }
        if (-not (Test-DescriptorVariant -Base 'scan-classification-advisory' -Operation @(@{ Pointer = '/weight'; ValueJson = '3' }))) { $wrong.Add('classification: weight 3 refused') }
        $wrong | Should -BeNullOrEmpty
    }

    It 'takes a licence of three members and a tool that is a non-empty object' {
        $cases = @(
            @{ Pointer = '/licence/class'; ValueJson = '"separate-process"'; Valid = $true }
            @{ Pointer = '/licence/class'; ValueJson = '"customer-opt-in"'; Valid = $true }
            @{ Pointer = '/licence/class'; ValueJson = '"free"'; Valid = $false }
            @{ Pointer = '/licence/invocation'; ValueJson = '"Container"'; Valid = $false }
            @{ Pointer = '/licence/spdx'; ValueJson = '""'; Valid = $false }
            @{ Pointer = '/licence'; ValueJson = '{"spdx":"MIT","class":"bundle"}'; Valid = $false }
            @{ Pointer = '/licence'; ValueJson = '{"spdx":"MIT","class":"bundle","invocation":"container","extra":1}'; Valid = $false }
            @{ Pointer = '/tool'; ValueJson = '{"tool":"example-backup-tool"}'; Valid = $true }
            @{ Pointer = '/tool'; ValueJson = '{}'; Valid = $false }
            @{ Pointer = '/tool'; ValueJson = '[]'; Valid = $false }
            @{ Pointer = '/tool'; ValueJson = '"example-backup-tool"'; Valid = $false }
        )
        $wrong = foreach ($case in $cases) {
            if ((Test-DescriptorVariant -Base 'oss-with-licence-and-tool' -Operation @(@{ Pointer = $case.Pointer; ValueJson = $case.ValueJson })) -ne $case.Valid) { '{0} = {1} should be {2}' -f $case.Pointer, $case.ValueJson, $(if ($case.Valid) { 'accepted' } else { 'refused' }) }
        }
        @($wrong) | Should -BeNullOrEmpty
    }
}

Describe 'stage-modules README' {

    BeforeAll {
        $script:ReadmeText = Get-RepoText -Relative $script:StageModulesReadme
        $script:DescriptorFiles = @(Get-ChildItem -LiteralPath (Join-Path $script:RepoRoot 'src' 'manifests' 'catalog' 'stage-modules') -Recurse -Filter '*.json' -File -ErrorAction SilentlyContinue | Where-Object { $script:Stages -ccontains $_.Directory.Name })
    }

    It 'names the descriptor schema and the entry schema that it describes' {
        foreach ($name in @('stage-module-descriptor.schema.json', 'stage-module-entry.schema.json')) {
            $script:ReadmeText.Contains($name) | Should -BeTrue -Because "the README must name $name"
        }
    }

    It 'states the layout of a descriptor file' {
        $script:ReadmeText.Contains('<stage>/<id>.json') | Should -BeTrue
    }

    It 'names the eight stages in order' {
        $line = @(Get-TextLine -Text $script:ReadmeText | Where-Object { $_.StartsWith('The stages are ', [System.StringComparison]::Ordinal) })
        $line.Count | Should -Be 1
        $first = ($line[0] -split '\. ')[0]
        @(Get-CodeSpan -Text $first) | Should -Be $script:Stages
    }

    It 'documents every property of the descriptor schema in the Descriptor Fields table' {
        $header = Get-MarkdownTableHeader -Text $script:ReadmeText -Heading '## Descriptor Fields'
        $header[0] | Should -BeExactly 'Field'
        $documented = @(foreach ($row in @(Get-MarkdownTableRow -Text $script:ReadmeText -Heading '## Descriptor Fields')) {
                foreach ($span in @(Get-CodeSpan -Text $row[0])) { ($span -split '\.')[0] }
            })
        $properties = (Get-SchemaNode -Relative $script:DescriptorSchema)['properties']
        (Get-OrdinalSorted -Value @($documented | Select-Object -Unique)) -join ' ' | Should -BeExactly ((Get-JsonKeyList -Node $properties) -join ' ')
    }

    It 'finds every descriptor on disk valid, in the folder of its stage and named after its id' {
        $problems = foreach ($file in $script:DescriptorFiles) {
            $text = Get-Content -LiteralPath $file.FullName -Raw
            if (-not (Get-SchemaVerdict -Json $text -SchemaText (Get-SchemaText -Relative $script:DescriptorSchema)).IsValid) { '{0} does not validate against the descriptor schema' -f $file.Name }
            $node = Read-JsonNode -Text $text
            if (-not [string]::Equals($file.Directory.Name, $node['stage'].ToString(), [System.StringComparison]::Ordinal)) { '{0} is not in the folder of its stage' -f $file.Name }
            if (-not [string]::Equals($file.BaseName, $node['id'].ToString(), [System.StringComparison]::Ordinal)) { '{0} is not named after its id' -f $file.Name }
        }
        @($problems) | Should -BeNullOrEmpty
    }

    It 'says how to change a descriptor in numbered steps that name the file and the sync script' {
        $inSection = $false
        $section = foreach ($line in (Get-TextLine -Text $script:ReadmeText)) {
            if ($line.StartsWith('## ', [System.StringComparison]::Ordinal)) {
                $inSection = $line.Trim().StartsWith('## Change a Descriptor', [System.StringComparison]::Ordinal)
                continue
            }
            if ($inSection) { $line }
        }
        $text = @($section) -join "`n"
        @($section | Where-Object { $_ -match '^\d+\.\s' }).Count | Should -BeGreaterOrEqual 3
        foreach ($phrase in @('<stage>/<id>.json', 'Sync-StageCatalog.ps1')) {
            $text.Contains($phrase) | Should -BeTrue -Because "the steps must mention $phrase"
        }
    }
}

Describe 'restore-provider-result contract: the rules in the description of the schema' {

    It 'states the tier rule in the same words and the same order as the reference' {
        @(Get-TierRuleProblem -Text (Get-RecoveryPointDescription -Member 'tier')) | Should -BeNullOrEmpty
    }

    It 'states the consistency mapping and the native word in the same words as the reference' {
        @(Get-PhraseProblem -Text (Get-RecoveryPointDescription -Member 'consistency') -Phrase $script:ConsistencyRulePhrase) | Should -BeNullOrEmpty
        @(Get-PhraseProblem -Text (Get-RecoveryPointDescription -Member 'tierNative') -Phrase $script:TierNativePhrase) | Should -BeNullOrEmpty
    }

    It 'states the pre-flight rule in the same words as the reference' {
        $description = (Get-SchemaNode -Relative $script:ProviderSchema)['description'].ToString()
        $description.Contains($script:PreflightRulePhrase) | Should -BeTrue -Because "the schema must say: $($script:PreflightRulePhrase)"
    }
}
