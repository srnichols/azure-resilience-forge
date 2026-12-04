#Requires -Version 7.4
#Requires -Modules Pester

# ConvertTo-EvidenceResult, the projection of a stage result into the bundle (it copies only the members of the stage-result contract, at every level, and refuses what is not one), and
# Get-EvidenceRun, the pure reader that builds the Run of New-EvidenceBundle from the files of an artifacts folder (the default; another reader may replace it). Both live in
# EvidenceBundle.psm1. Part of the EvidenceBundle suite: EvidenceBundle.Tests.ps1 (the writer) holds the writer and the static rules of the module.

BeforeDiscovery {
    . (Join-Path $PSScriptRoot 'EvidenceBundle.Support.ps1')
    # The objects of a rich native result and of a rich legacy one at which an unknown member is planted (the path says how to reach the object).
    $script:NativeLevel = @(
        @{ Level = 'the result'; Where = @() }
        @{ Level = 'module'; Where = @('module') }
        @{ Level = 'coverage'; Where = @('coverage') }
        @{ Level = 'coverage.scope'; Where = @('coverage', 'scope') }
        @{ Level = 'a finding'; Where = @('findings', 0) }
        @{ Level = 'a measurement'; Where = @('measurements', 0) }
        @{ Level = 'evidence'; Where = @('evidence') }
        @{ Level = 'cost'; Where = @('cost') }
    )
    $script:LegacyLevel = @(
        @{ Level = 'the result'; Where = @() }
        @{ Level = 'engine'; Where = @('engine') }
        @{ Level = 'coverage'; Where = @('coverage') }
        @{ Level = 'coverage.scope'; Where = @('coverage', 'scope') }
        @{ Level = 'a finding'; Where = @('findings', 0) }
        @{ Level = 'evidence'; Where = @('evidence') }
        @{ Level = 'cost'; Where = @('cost') }
    )
    # Values that are no result at all.
    $script:NotAResult = @(
        @{ Label = 'null'; Key = 'null'; Reason = 'result-type' }
        @{ Label = 'a string'; Key = 'string'; Reason = 'result-type' }
        @{ Label = 'a number'; Key = 'number'; Reason = 'result-type' }
        @{ Label = 'an array'; Key = 'array'; Reason = 'result-type' }
        @{ Label = 'an empty dictionary'; Key = 'empty'; Reason = 'result-invalid' }
    )
    # An edit of the rich native result that makes it invalid for the stage-result contract (the edit is in BeforeAll under the same key).
    $script:InvalidEdit = @(
        @{ Key = 'no-coverage'; Label = 'the coverage is missing' }
        @{ Key = 'state'; Label = 'the coverage state is not one of the five' }
        @{ Key = 'fraction'; Label = 'the fraction is above 1' }
        @{ Key = 'severity'; Label = 'a finding has a severity that is not one of the five' }
        @{ Key = 'unit'; Label = 'a measurement has the wrong unit for its canonical name' }
        @{ Key = 'in-guest'; Label = 'a restore measurement claims the source in-guest' }
        @{ Key = 'timestamp'; Label = 'a timestamp is not a real date' }
        @{ Key = 'schema-version'; Label = 'the schema version is neither 1.0 nor 2.0' }
        @{ Key = 'time-order'; Label = 'the result starts after it completed' }
    )
    # Files of an artifacts folder that make Get-EvidenceRun refuse (the break is in BeforeAll under the same key).
    $script:RunRefusal = @(
        @{ Key = 'corrupt-record'; Label = 'a stage record that is not JSON'; ErrorId = 'EvidenceBundleInvalid'; Reason = 'stage-record' }
        @{ Key = 'record-array'; Label = 'a stage record that is a JSON array'; ErrorId = 'EvidenceBundleInvalid'; Reason = 'stage-record' }
        @{ Key = 'module-results-not-list'; Label = 'a moduleResults member that is no list'; ErrorId = 'EvidenceBundleInvalid'; Reason = 'stage-record' }
        @{ Key = 'engines-not-list'; Label = 'an engines member that is no list'; ErrorId = 'EvidenceBundleInvalid'; Reason = 'stage-record' }
        @{ Key = 'export-array'; Label = 'an export state that is no object'; ErrorId = 'EvidenceBundleInvalid'; Reason = 'export-state' }
        @{ Key = 'export-corrupt'; Label = 'an export state that is not JSON'; ErrorId = 'EvidenceBundleInvalid'; Reason = 'export-state' }
        @{ Key = 'mapping-string'; Label = 'a compliance mapping file that is a string'; ErrorId = 'EvidenceBundleInvalid'; Reason = 'mappings' }
        @{ Key = 'mapping-corrupt'; Label = 'a compliance mapping file that is not JSON'; ErrorId = 'EvidenceBundleInvalid'; Reason = 'mappings' }
        @{ Key = 'measured-corrupt'; Label = 'measured-recovery.json that is not JSON'; ErrorId = 'EvidenceBundleInvalid'; Reason = 'measured' }
        @{ Key = 'measured-array'; Label = 'measured-recovery.json that is an array'; ErrorId = 'EvidenceBundleInvalid'; Reason = 'measured' }
        @{ Key = 'score-corrupt'; Label = 'score-v2-result.json that is not JSON'; ErrorId = 'EvidenceBundleInvalid'; Reason = 'score' }
        @{ Key = 'score-array'; Label = 'score-v2-result.json that is an array'; ErrorId = 'EvidenceBundleInvalid'; Reason = 'score' }
    )
    # Date objects where a timestamp is expected.
    $script:DateObject = @(
        @{ Label = 'startedAt as a DateTime'; Key = 'startedAt'; Value = [datetime]::new(2026, 10, 20, 10, 5, 0, [System.DateTimeKind]::Utc) }
        @{ Label = 'completedAt as a DateTimeOffset'; Key = 'completedAt'; Value = [datetimeoffset]::new(2026, 10, 20, 10, 25, 30, [timespan]::Zero) }
    )
}

BeforeAll {
    . (Join-Path $PSScriptRoot 'EvidenceBundle.Support.ps1')
    $script:RepoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..' '..' '..')).Path
    $script:LibDir = Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'lib'
    $script:SamplePath = Join-Path $script:RepoRoot 'tests' 'evidence' 'fixtures' 'bundle' 'run.sample.json'
    $script:ModulesBefore = @(Get-Module -All | ForEach-Object { $_.Name })
    Import-Module (Join-Path $script:LibDir 'EvidenceCommon.psm1')
    Import-Module (Join-Path $script:LibDir 'StageModule.Common.psm1')
    Import-Module (Join-Path $script:LibDir 'EvidenceBundle.psm1')
    $script:Utf8 = [System.Text.UTF8Encoding]::new($false)
    $script:Temp = Join-Path ([System.IO.Path]::GetTempPath()) ('evidence-run-' + [guid]::NewGuid().ToString('N'))
    [void][System.IO.Directory]::CreateDirectory($script:Temp)
    $script:Marker = 'zz-marker-7f3a'

    function Get-ErrorOf {
        param([Parameter(Mandatory)][scriptblock]$Script)
        try { $null = & $Script }
        catch { return $_ }
        $null
    }

    function Get-Canonical {
        param([AllowNull()][object]$Value)
        ConvertTo-CanonicalJson -InputObject $Value
    }

    # The object at the end of a path of keys and indexes.
    function Get-AtPath {
        param([Parameter(Mandatory)][object]$Root, [Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Where)
        $node = $Root
        foreach ($step in $Where) { $node = $node[$step] }
        $node
    }

    # A native result with every member that the stage-result contract has, and a legacy one likewise (both valid).
    function Get-RichNative {
        [ordered]@{
            schemaVersion = '2.0'
            stage         = 'restore'
            module        = [ordered]@{ id = 'azure-backup-vm'; version = '1.0.0'; class = 'restore-provider'; maturity = 'ga'; sources = [object[]]@('api 2025-02-01') }
            mode          = 'gate'
            required      = $true
            startedAt     = '2026-10-20T10:05:00Z'
            completedAt   = '2026-10-20T10:25:30Z'
            durationMs    = 1230000
            coverage      = [ordered]@{ state = 'complete'; scope = [ordered]@{ unit = 'restored-ref'; total = 1; inspected = 1; skipped = 0; timedOut = 0; failed = 0 }; fraction = 1 }
            findings      = [object[]]@([ordered]@{ id = 'azure-backup-vm-0001'; severity = 'low'; category = 'recovery'; title = 'The restore took longer than the median'; resourceRef = 'restored/vm-twin-example'; evidenceRef = 'results/restore-azure-backup-vm.json'; remediation = 'Review the restore point size.'; confidence = 0.8 })
            measurements  = [object[]]@(
                [ordered]@{ name = 'restore.requested'; value = '2026-10-20T10:05:00Z'; unit = 'utc'; source = 'forge-timer'; observedAt = '2026-10-20T10:05:00Z' }
                [ordered]@{ name = 'restore.job.duration'; value = 1230; unit = 's'; source = 'platform'; observedAt = '2026-10-20T10:25:30Z' }
            )
            evidence      = [ordered]@{ artifactPath = 'evidence/work/restore.json'; queryIds = [object[]]@('q-1') }
            cost          = [ordered]@{ estimatedUsd = 1.5; measuredUsd = 1.25; meteredUnits = 3; unit = 'GB' }
        }
    }

    function Get-RichLegacy {
        [ordered]@{
            schemaVersion = '1.0'
            engine        = [ordered]@{ id = 'defender-posture'; version = '1.0.0'; sources = [object[]]@('definitions 2026.10.20') }
            mode          = 'advisory'
            required      = $false
            startedAt     = '2026-10-20T10:27:00Z'
            completedAt   = '2026-10-20T10:27:41Z'
            durationMs    = 41000
            coverage      = [ordered]@{ state = 'complete'; scope = [ordered]@{ unit = 'resources'; total = 12; inspected = 12; skipped = 0; timedOut = 0; failed = 0 }; fraction = 1 }
            findings      = [object[]]@([ordered]@{ id = 'defender-posture-0001'; severity = 'low'; category = 'posture'; title = 'One restored resource has no diagnostic setting'; resourceRef = 'restored/vm-twin-example' })
            scores        = [ordered]@{ securityScore = 0.85 }
            evidence      = [ordered]@{ artifactPath = 'evidence/work/scan.json'; queryIds = [object[]]@('q-2') }
            cost          = [ordered]@{ estimatedUsd = 0.5; meteredUnits = 2; unit = 'GB' }
        }
    }

    function Get-InvalidValue {
        param([Parameter(Mandatory)][string]$Key)
        switch ($Key) {
            'null' { return $null }
            'string' { return 'text' }
            'number' { return 42 }
            'array' { return , [object[]]@(1, 2) }
            'empty' { return [ordered]@{} }
        }
    }

    $script:Edit = @{
        'no-coverage'    = { param($r) $r.Remove('coverage') }
        'state'          = { param($r) $r['coverage']['state'] = 'zz-marker-7f3a' }
        'fraction'       = { param($r) $r['coverage']['fraction'] = 1.5 }
        'severity'       = { param($r) $r['findings'][0]['severity'] = 'zz-marker-7f3a' }
        'unit'           = { param($r) $r['measurements'][1]['unit'] = 'min' }
        'in-guest'       = { param($r) $r['measurements'][1]['source'] = 'in-guest' }
        'timestamp'      = { param($r) $r['startedAt'] = '2026-02-30T10:00:00Z' }
        'schema-version' = { param($r) $r['schemaVersion'] = '3.0' }
        'time-order'     = { param($r) $r['startedAt'] = '2026-10-20T11:00:00Z' }
    }

    # An artifacts folder of a run, written the way a drill writes it: the stage records, the hand-offs under evidence/work, measured-recovery.json and score-v2-result.json.
    function Write-ByteFile {
        param([Parameter(Mandatory)][string]$Path, [Parameter(Mandatory)][AllowEmptyCollection()][byte[]]$Bytes)
        [void][System.IO.Directory]::CreateDirectory([System.IO.Path]::GetDirectoryName($Path))
        [System.IO.File]::WriteAllBytes($Path, $Bytes)
    }

    function Write-Json {
        param([Parameter(Mandatory)][string]$Path, [AllowNull()][object]$Value)
        Write-ByteFile -Path $Path -Bytes (ConvertTo-CanonicalJson -InputObject $Value -AsBytes)
    }

    function Write-Text {
        param([Parameter(Mandatory)][string]$Path, [Parameter(Mandatory)][AllowEmptyString()][string]$Text)
        Write-ByteFile -Path $Path -Bytes $script:Utf8.GetBytes($Text)
    }

    function Get-StageRecord {
        param([AllowNull()][object[]]$ModuleResult, [AllowNull()][object[]]$Engine)
        $record = [ordered]@{ schemaVersion = '2.0'; runId = 'drill-synthetic-0001'; status = 'success' }
        if ($null -ne $ModuleResult) { $record['moduleResults'] = [object[]]$ModuleResult }
        if ($null -ne $Engine) { $record['engines'] = [object[]]$Engine }
        $record
    }

    function Get-ArtifactsCase {
        param([switch]$NoWork, [switch]$NoStage6Files)
        $dir = Join-Path $script:Temp ([guid]::NewGuid().ToString('N').Substring(0, 8))
        $artifacts = Join-Path $dir 'artifacts'
        [void][System.IO.Directory]::CreateDirectory($artifacts)
        $sample = Initialize-EvidenceRunSample -Directory $dir -SamplePath $script:SamplePath
        $results = $sample['Results']
        Write-Json -Path (Join-Path $artifacts 'stage-0-protect-result.json') -Value (Get-StageRecord -ModuleResult @($results[3]))
        Write-Json -Path (Join-Path $artifacts 'stage-1-result.json') -Value ([ordered]@{ runId = 'drill-synthetic-0001'; status = 'success'; scores = [ordered]@{ dataHealth = 0.9 } })
        Write-Json -Path (Join-Path $artifacts 'stage-2-result.json') -Value (Get-StageRecord -ModuleResult @($results[2]))
        Write-Json -Path (Join-Path $artifacts 'stage-3-result.json') -Value (Get-StageRecord -ModuleResult @())
        Write-Json -Path (Join-Path $artifacts 'stage-4-result.json') -Value (Get-StageRecord -Engine @($results[1]))
        Write-Json -Path (Join-Path $artifacts 'stage-6-result.json') -Value (Get-StageRecord -ModuleResult @($results[0]))
        if (-not $NoStage6Files) {
            Write-Json -Path (Join-Path $artifacts 'measured-recovery.json') -Value $sample['Measured']
            Write-Json -Path (Join-Path $artifacts 'score-v2-result.json') -Value $sample['Score']
        }
        $work = Join-Path (Join-Path $artifacts 'evidence') 'work'
        if (-not $NoWork) {
            Write-Json -Path (Join-Path $work 'export-state.json') -Value $sample['Export']
            Write-Json -Path (Join-Path $work 'compliance-mapping.json') -Value $sample['Mappings']
            foreach ($relative in 'report.html', 'cloudevents.ndjson', 'oscal/assessment-results.json') {
                $source = Join-Path (Join-Path $dir 'work') $relative.Replace('/', [string][System.IO.Path]::DirectorySeparatorChar)
                Write-ByteFile -Path (Join-Path $work $relative.Replace('/', [string][System.IO.Path]::DirectorySeparatorChar)) -Bytes ([System.IO.File]::ReadAllBytes($source))
            }
            Write-Text -Path (Join-Path (Join-Path $work 'otel') 'spans.json') -Text '{"resourceSpans":[]}'
        }
        $context = [pscustomobject]@{ RunId = 'drill-synthetic-0001'; CellType = 'validation-twin'; ArtifactsDir = $artifacts; Manifest = [pscustomobject]@{ metadata = [pscustomobject]@{ name = 'synthetic-validation-cell' } } }
        [pscustomobject]@{ Dir = $dir; Artifacts = $artifacts; Work = $work; Context = $context; Sample = $sample }
    }

    $script:RunBreak = @{
        'corrupt-record'          = { param($c) Write-Text -Path (Join-Path $c.Artifacts 'stage-2-result.json') -Text '{ not json' }
        'record-array'            = { param($c) Write-Text -Path (Join-Path $c.Artifacts 'stage-2-result.json') -Text '[1,2]' }
        'module-results-not-list' = { param($c) Write-Json -Path (Join-Path $c.Artifacts 'stage-2-result.json') -Value ([ordered]@{ moduleResults = 'text' }) }
        'engines-not-list'        = { param($c) Write-Json -Path (Join-Path $c.Artifacts 'stage-4-result.json') -Value ([ordered]@{ engines = 7 }) }
        'export-array'            = { param($c) Write-Text -Path (Join-Path $c.Work 'export-state.json') -Text '[]' }
        'export-corrupt'          = { param($c) Write-Text -Path (Join-Path $c.Work 'export-state.json') -Text '{ nope' }
        'mapping-string'          = { param($c) Write-Text -Path (Join-Path $c.Work 'compliance-mapping.json') -Text '"text"' }
        'mapping-corrupt'         = { param($c) Write-Text -Path (Join-Path $c.Work 'compliance-mapping.json') -Text '[{' }
        'measured-corrupt'        = { param($c) Write-Text -Path (Join-Path $c.Artifacts 'measured-recovery.json') -Text '{ nope' }
        'measured-array'          = { param($c) Write-Text -Path (Join-Path $c.Artifacts 'measured-recovery.json') -Text '[]' }
        'score-corrupt'           = { param($c) Write-Text -Path (Join-Path $c.Artifacts 'score-v2-result.json') -Text '{ nope' }
        'score-array'             = { param($c) Write-Text -Path (Join-Path $c.Artifacts 'score-v2-result.json') -Text '[]' }
    }
}

AfterAll {
    if (Test-Path -LiteralPath $script:Temp) { Remove-Item -LiteralPath $script:Temp -Recurse -Force -ErrorAction SilentlyContinue }
    Remove-ModuleLoadedSince -Before $script:ModulesBefore -RepoRoot $script:RepoRoot
}

Describe 'ConvertTo-EvidenceResult: the projection of a stage result' {
    It 'keeps a native result that has only stage-result members as it is (the canonical JSON is equal)' {
        $source = Get-RichNative
        (Get-Canonical (ConvertTo-EvidenceResult -Result $source)) | Should -BeExactly (Get-Canonical $source)
    }

    It 'has two rich examples that are valid for the stage-result contract, so that every refusal below is caused by its one edit' {
        (Test-StageModuleResult -Result (Get-RichNative)).Valid | Should -BeTrue
        (Test-StageModuleResult -Result (Get-RichLegacy)).Valid | Should -BeTrue
    }

    It 'drops an unknown member at <Level> of a native result and never copies it' -ForEach $script:NativeLevel {
        $source = Get-RichNative
        $reference = Get-Canonical (Get-RichNative)
        (Get-AtPath -Root $source -Where $Where)['zzUnknown'] = $script:Marker
        $text = Get-Canonical (ConvertTo-EvidenceResult -Result $source)
        $text | Should -Not -Match $script:Marker
        $text | Should -BeExactly $reference
    }

    It 'drops an unknown member at <Level> of a legacy result and never copies it' -ForEach $script:LegacyLevel {
        $source = Get-RichLegacy
        $reference = Get-Canonical (ConvertTo-EvidenceResult -Result (Get-RichLegacy))
        (Get-AtPath -Root $source -Where $Where)['zzUnknown'] = $script:Marker
        $text = Get-Canonical (ConvertTo-EvidenceResult -Result $source)
        $text | Should -Not -Match $script:Marker
        $text | Should -BeExactly $reference
    }

    It 'turns a legacy scan result (schemaVersion 1.0) into a native result of the stage scan, without scores and with no measurement' {
        $output = ConvertTo-EvidenceResult -Result (Get-RichLegacy)
        $output['schemaVersion'] | Should -BeExactly '2.0'
        $output['stage'] | Should -BeExactly 'scan'
        $output['module']['id'] | Should -BeExactly 'defender-posture'
        $output['module']['version'] | Should -BeExactly '1.0.0'
        @($output['module']['sources']) | Should -Be @('definitions 2026.10.20')
        $output.Contains('engine') | Should -BeFalse
        $output.Contains('scores') | Should -BeFalse
        @($output['measurements']).Count | Should -Be 0
        @($output['findings']).Count | Should -Be 1
        $output['cost'].Contains('estimatedUsd') | Should -BeTrue
        $output['evidence']['artifactPath'] | Should -BeExactly 'evidence/work/scan.json'
        (Test-StageModuleResult -Result $output).Valid | Should -BeTrue
    }

    It 'returns an ordered dictionary of ordered dictionaries and arrays that canonicalize without an error' {
        $output = ConvertTo-EvidenceResult -Result (Get-RichNative)
        $output | Should -BeOfType ([System.Collections.Specialized.OrderedDictionary])
        $output['module'] | Should -BeOfType ([System.Collections.Specialized.OrderedDictionary])
        , $output['findings'] | Should -BeOfType ([object[]])
        { Get-Canonical $output } | Should -Not -Throw
    }

    It 'does not change its input' {
        $source = Get-RichNative
        $source['zzUnknown'] = $script:Marker
        $source['coverage']['zzUnknown'] = $script:Marker
        $before = Get-Canonical $source
        $null = ConvertTo-EvidenceResult -Result $source
        (Get-Canonical $source) | Should -BeExactly $before
    }

    It 'reads a custom object that a module returns and a dictionary that Read-EvidenceJson gives alike' {
        $built = New-StageModuleResult -Stage score -ModuleId 'evidence-bundle' -CoverageState complete -Scope @{ unit = 'bundle'; total = 1; inspected = 1; skipped = 0; timedOut = 0; failed = 0 } -StartedAt ([datetime]::new(2026, 10, 20, 10, 0, 0, [System.DateTimeKind]::Utc)) -CompletedAt ([datetime]::new(2026, 10, 20, 10, 0, 1, [System.DateTimeKind]::Utc))
        $fromObject = ConvertTo-EvidenceResult -Result $built
        $json = ($built | ConvertTo-Json -Depth 10)
        $fromJson = ConvertTo-EvidenceResult -Result (Read-EvidenceJson -Json $json)
        (Get-Canonical $fromObject) | Should -BeExactly (Get-Canonical $fromJson)
        $fromObject['module']['id'] | Should -BeExactly 'evidence-bundle'
    }

    It 'keeps the type of a value: a number stays a number and a utc value stays a string' {
        $text = Get-Canonical (ConvertTo-EvidenceResult -Result (Get-RichNative))
        $text | Should -Match '"value":1230[,}]'
        $text | Should -Match '"value":"2026-10-20T10:05:00Z"'
    }

    It 'refuses <Label> with EvidenceBundleInvalid (<Reason>)' -ForEach $script:NotAResult {
        $err = Get-ErrorOf { ConvertTo-EvidenceResult -Result (Get-InvalidValue -Key $Key) }
        $err.FullyQualifiedErrorId | Should -BeExactly 'EvidenceBundleInvalid'
        $err.Exception.Data['Reason'] | Should -BeExactly $Reason
    }

    It 'refuses a native result when <Label>, with EvidenceBundleInvalid (result-invalid) and a message that repeats no value' -ForEach $script:InvalidEdit {
        $source = Get-RichNative
        & $script:Edit[$Key] $source
        $err = Get-ErrorOf { ConvertTo-EvidenceResult -Result $source }
        $err.FullyQualifiedErrorId | Should -BeExactly 'EvidenceBundleInvalid'
        $err.Exception.Data['Reason'] | Should -BeExactly 'result-invalid'
        $err.Exception.Message | Should -Not -Match $script:Marker
    }

    It 'refuses a legacy result that is not valid, with EvidenceBundleInvalid (result-invalid)' {
        $source = Get-RichLegacy
        $source['coverage']['state'] = $script:Marker
        $err = Get-ErrorOf { ConvertTo-EvidenceResult -Result $source }
        $err.FullyQualifiedErrorId | Should -BeExactly 'EvidenceBundleInvalid'
        $err.Exception.Data['Reason'] | Should -BeExactly 'result-invalid'
        $err.Exception.Message | Should -Not -Match $script:Marker
    }

    It 'refuses a date object where a timestamp is expected (<Label>): a date loses its text and its offset' -ForEach $script:DateObject {
        $source = Get-RichNative
        $source[$Key] = $Value
        $err = Get-ErrorOf { ConvertTo-EvidenceResult -Result $source }
        $err.FullyQualifiedErrorId | Should -BeExactly 'EvidenceBundleInvalid'
        $err.Exception.Data['Reason'] | Should -BeExactly 'datetime'
    }

    It 'refuses a date object inside a measurement' {
        $source = Get-RichNative
        $source['measurements'][0]['value'] = [datetime]::new(2026, 10, 20, 10, 5, 0, [System.DateTimeKind]::Utc)
        (Get-ErrorOf { ConvertTo-EvidenceResult -Result $source }).Exception.Data['Reason'] | Should -BeExactly 'datetime'
    }

    It 'raises EvidenceContentRejected for a JWT-shaped string in a finding, before the stage-result contract check says that it has the shape of a token' {
        $source = Get-RichNative
        $source['findings'][0]['title'] = (-join @('eyJhbGciOiJIUzI1NiJ9', '.', 'eyJzdWIiOiIxMjM0NTY3ODkwIn0', '.', 'c2lnbmF0dXJl'))
        $err = Get-ErrorOf { ConvertTo-EvidenceResult -Result $source }
        $err.FullyQualifiedErrorId | Should -BeExactly 'EvidenceContentRejected'
        $err.Exception.Data['Reason'] | Should -BeExactly 'jwt'
        $err.Exception.Message | Should -Not -Match 'eyJ'
    }

    It 'raises EvidenceContentRejected for a string of 2,049 characters in a result and accepts one of 2,048' {
        $long = Get-RichNative
        $long['findings'][0]['title'] = ('a' * 2049)
        $err = Get-ErrorOf { ConvertTo-EvidenceResult -Result $long }
        $err.FullyQualifiedErrorId | Should -BeExactly 'EvidenceContentRejected'
        $err.Exception.Data['Reason'] | Should -BeExactly 'string-too-long'
        $fits = Get-RichNative
        $fits['findings'][0]['title'] = ('a' * 2048)
        { ConvertTo-EvidenceResult -Result $fits } | Should -Not -Throw
    }

    It 'does not look at a member that it drops: a canary in an unknown member of a result is neither a refusal nor a copy' {
        $source = Get-RichNative
        $source['zzUnknown'] = (-join @('-----BEGIN ', 'PRIVATE KEY-----'))
        $text = Get-Canonical (ConvertTo-EvidenceResult -Result $source)
        $text | Should -Not -Match 'PRIVATE KEY'
    }
}

Describe 'Get-EvidenceRun: the Run of the bundle from the files of an artifacts folder' {
    It 'returns the members of the Run in the order of RunMember, with Id and CellType from the context and ManifestName from metadata.name' {
        $case = Get-ArtifactsCase
        $run = Get-EvidenceRun -ArtifactsDir $case.Artifacts -Context $case.Context
        $run | Should -BeOfType ([System.Collections.Specialized.OrderedDictionary])
        (@($run.Keys) -join ',') | Should -BeExactly 'Id,CellType,StartedAt,CompletedAt,ManifestName,Results,Measured,Score,Export,Mappings,Artifacts'
        $run['Id'] | Should -BeExactly 'drill-synthetic-0001'
        $run['CellType'] | Should -BeExactly 'validation-twin'
        $run['ManifestName'] | Should -BeExactly 'synthetic-validation-cell'
    }

    It 'takes ManifestName from the base name of -ManifestPath when the manifest has no name, and unnamed when there is no path either' {
        $case = Get-ArtifactsCase
        $case.Context.Manifest = [pscustomobject]@{ metadata = [pscustomobject]@{} }
        (Get-EvidenceRun -ArtifactsDir $case.Artifacts -Context $case.Context -ManifestPath (Join-Path $case.Dir 'cells' 'recovery-cell.yaml'))['ManifestName'] | Should -BeExactly 'recovery-cell'
        (Get-EvidenceRun -ArtifactsDir $case.Artifacts -Context $case.Context)['ManifestName'] | Should -BeExactly 'unnamed'
        $case.Context.Manifest = [pscustomobject]@{}
        (Get-EvidenceRun -ArtifactsDir $case.Artifacts -Context $case.Context)['ManifestName'] | Should -BeExactly 'unnamed'
    }

    It 'reads the results of every stage record that has moduleResults or engines, the protect record included, in the order of the file names' {
        $case = Get-ArtifactsCase
        $results = @((Get-EvidenceRun -ArtifactsDir $case.Artifacts -Context $case.Context)['Results'])
        $results.Count | Should -Be 4
        $results[0]['module']['id'] | Should -BeExactly 'vault-immutability'
        $results[1]['module']['id'] | Should -BeExactly 'azure-backup-vm'
        $results[2]['engine']['id'] | Should -BeExactly 'defender-posture'
        $results[2]['schemaVersion'] | Should -BeExactly '1.0'
        $results[3]['module']['id'] | Should -BeExactly 'score-v2'
    }

    It 'sets StartedAt to the earliest startedAt and CompletedAt to the latest completedAt of the results, compared as instants and written as the result wrote them' {
        $case = Get-ArtifactsCase
        $run = Get-EvidenceRun -ArtifactsDir $case.Artifacts -Context $case.Context
        $run['StartedAt'] | Should -BeExactly '2026-10-20T10:00:05Z'
        $run['CompletedAt'] | Should -BeExactly '2026-10-20T10:38:02Z'
        $record = Read-EvidenceJson -Path (Join-Path $case.Artifacts 'stage-2-result.json')
        $record['moduleResults'][0]['startedAt'] = '2026-10-20T12:00:00.25+02:00'
        $record['moduleResults'][0]['completedAt'] = '2026-10-20T13:40:00+02:00'
        Write-Json -Path (Join-Path $case.Artifacts 'stage-2-result.json') -Value $record
        $shifted = Get-EvidenceRun -ArtifactsDir $case.Artifacts -Context $case.Context
        $shifted['StartedAt'] | Should -BeExactly '2026-10-20T12:00:00.25+02:00'
        $shifted['CompletedAt'] | Should -BeExactly '2026-10-20T13:40:00+02:00'
    }

    It 'reads the export state, the mappings and the artifacts of the work directory, and never the OTLP file' {
        $case = Get-ArtifactsCase
        $run = Get-EvidenceRun -ArtifactsDir $case.Artifacts -Context $case.Context
        $run['Export']['state'] | Should -BeExactly 'verified'
        @($run['Mappings']).Count | Should -Be 1
        $run['Mappings'][0]['id'] | Should -BeExactly 'synthetic-framework'
        $paths = @($run['Artifacts'] | ForEach-Object { $_['Path'] })
        ($paths -join ',') | Should -BeExactly 'cloudevents.ndjson,oscal/assessment-results.json,report.html'
        foreach ($artifact in $run['Artifacts']) {
            [System.IO.Path]::IsPathRooted($artifact['SourcePath']) | Should -BeTrue
            Test-Path -LiteralPath $artifact['SourcePath'] -PathType Leaf | Should -BeTrue
            (@($artifact.Keys) -join ',') | Should -BeExactly 'Path,SourcePath'
        }
        $paths | Should -Not -Contain 'otel/spans.json'
    }

    It 'takes a compliance mapping file that holds one mapping object as a list of one' {
        $case = Get-ArtifactsCase
        Write-Json -Path (Join-Path $case.Work 'compliance-mapping.json') -Value $case.Sample['Mappings'][0]
        $run = Get-EvidenceRun -ArtifactsDir $case.Artifacts -Context $case.Context
        @($run['Mappings']).Count | Should -Be 1
        $run['Mappings'][0]['id'] | Should -BeExactly 'synthetic-framework'
    }

    It 'reads Measured from measured-recovery.json and Score from score-v2-result.json, and gives null for both when the files are not there' {
        $case = Get-ArtifactsCase
        $run = Get-EvidenceRun -ArtifactsDir $case.Artifacts -Context $case.Context
        $run['Measured']['schemaVersion'] | Should -BeExactly '1.0'
        $run['Score']['scoreVersion'] | Should -BeExactly '2.0'
        $bare = Get-ArtifactsCase -NoStage6Files
        $none = Get-EvidenceRun -ArtifactsDir $bare.Artifacts -Context $bare.Context
        $none['Measured'] | Should -BeNullOrEmpty
        $none['Score'] | Should -BeNullOrEmpty
        $none.Contains('Measured') | Should -BeTrue
        $none.Contains('Score') | Should -BeTrue
    }

    It 'gives no export, no mappings and no artifacts when there is no work directory' {
        $case = Get-ArtifactsCase -NoWork
        $run = Get-EvidenceRun -ArtifactsDir $case.Artifacts -Context $case.Context
        $run['Export'] | Should -BeNullOrEmpty
        @($run['Mappings']).Count | Should -Be 0
        , $run['Mappings'] | Should -BeOfType ([object[]])
        @($run['Artifacts']).Count | Should -Be 0
        @($run['Results']).Count | Should -Be 4
    }

    It 'gives an empty Results and no times when no stage record holds a result' {
        $case = Get-ArtifactsCase
        foreach ($file in Get-ChildItem -LiteralPath $case.Artifacts -Filter 'stage-*-result.json') { Remove-Item -LiteralPath $file.FullName -Force }
        $run = Get-EvidenceRun -ArtifactsDir $case.Artifacts -Context $case.Context
        @($run['Results']).Count | Should -Be 0
        $run['StartedAt'] | Should -BeNullOrEmpty
        $run['CompletedAt'] | Should -BeNullOrEmpty
        (Get-ErrorOf { New-EvidenceBundle -Run $run -OutDir (Join-Path $case.Dir 'out') }).Exception.Data['Reason'] | Should -BeExactly 'no-results'
    }

    It 'leaves a file that is not a stage record alone: a name that the pattern does not allow, a backup copy and a file in a folder' {
        $case = Get-ArtifactsCase
        Write-Text -Path (Join-Path $case.Artifacts 'stage-x y-result.json') -Text '{ not json'
        Write-Text -Path (Join-Path $case.Artifacts 'stage-9-result.json.bak') -Text '{ not json'
        Write-Text -Path (Join-Path (Join-Path $case.Artifacts 'sub') 'stage-5-result.json') -Text '{ not json'
        @((Get-EvidenceRun -ArtifactsDir $case.Artifacts -Context $case.Context)['Results']).Count | Should -Be 4
    }

    It 'only reads: no file is created, changed or removed, and nothing is written under evidence/bundle' {
        $case = Get-ArtifactsCase
        $before = Get-EvidenceTreeSnapshot -Directory $case.Dir
        $null = Get-EvidenceRun -ArtifactsDir $case.Artifacts -Context $case.Context
        (Get-EvidenceTreeSnapshot -Directory $case.Dir) | Should -BeExactly $before
        Test-Path -LiteralPath (Join-Path (Join-Path $case.Artifacts 'evidence') 'bundle') | Should -BeFalse
    }

    It 'is deterministic: two calls give the same Run' {
        $case = Get-ArtifactsCase
        (Get-Canonical (Get-EvidenceRun -ArtifactsDir $case.Artifacts -Context $case.Context)) | Should -BeExactly (Get-Canonical (Get-EvidenceRun -ArtifactsDir $case.Artifacts -Context $case.Context))
    }

    It 'refuses <Label> with <ErrorId> (<Reason>)' -ForEach $script:RunRefusal {
        $case = Get-ArtifactsCase
        & $script:RunBreak[$Key] $case
        $err = Get-ErrorOf { Get-EvidenceRun -ArtifactsDir $case.Artifacts -Context $case.Context }
        $err.FullyQualifiedErrorId | Should -BeExactly $ErrorId
        $err.Exception.Data['Reason'] | Should -BeExactly $Reason
    }

    It 'refuses an artifacts folder that does not exist (artifacts-dir)' {
        $case = Get-ArtifactsCase
        $err = Get-ErrorOf { Get-EvidenceRun -ArtifactsDir (Join-Path $case.Dir 'nothing-here') -Context $case.Context }
        $err.FullyQualifiedErrorId | Should -BeExactly 'EvidenceBundleInvalid'
        $err.Exception.Data['Reason'] | Should -BeExactly 'artifacts-dir'
    }

    It 'gives a Run that New-EvidenceBundle writes: the four results, the measured record, the score, the verified export and the mapping' {
        $case = Get-ArtifactsCase
        $out = Join-Path $case.Dir 'out'
        $written = New-EvidenceBundle -Run (Get-EvidenceRun -ArtifactsDir $case.Artifacts -Context $case.Context) -OutDir $out
        $bundle = Read-EvidenceJson -Path $written.bundlePath
        @($bundle['coverage']['modules']).Count | Should -Be 4
        $bundle['measured']['schemaVersion'] | Should -BeExactly '1.0'
        $bundle['score']['overallResult'] | Should -BeExactly 'pass'
        $bundle['export']['state'] | Should -BeExactly 'verified'
        @($bundle['mappings']).Count | Should -Be 1
        @($bundle['artifacts']).Count | Should -Be 7
    }

    It 'has the pinned surface: -ArtifactsDir and -Context are mandatory, -ManifestPath is optional, nothing is positional' {
        $command = Get-Command Get-EvidenceRun
        $command.Parameters['ArtifactsDir'].Attributes.Where({ $_ -is [System.Management.Automation.ParameterAttribute] }).Mandatory | Should -BeTrue
        $command.Parameters['Context'].Attributes.Where({ $_ -is [System.Management.Automation.ParameterAttribute] }).Mandatory | Should -BeTrue
        $command.Parameters['Context'].ParameterType.FullName | Should -BeExactly 'System.Management.Automation.PSObject'
        $command.Parameters['ManifestPath'].Attributes.Where({ $_ -is [System.Management.Automation.ParameterAttribute] }).Mandatory | Should -BeFalse
        $command.Parameters.ContainsKey('WhatIf') | Should -BeFalse
        ($command.ScriptBlock.Attributes | Where-Object { $_ -is [System.Management.Automation.CmdletBindingAttribute] }).PositionalBinding | Should -BeFalse
    }
}
