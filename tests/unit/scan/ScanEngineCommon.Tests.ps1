#Requires -Version 7.4
#Requires -Modules Pester

# ScanEngine.Common.psm1 (the scan-result contract builders and scoring inputs, scan-module-context wrapper and context).
# What it guards: the builders produce objects the scan-result schema accepts and refuse what it cannot express; the severity
# table and the coverage factor are the ones of the scan-result contract and the scan-scoring contract and an unknown state or severity is never read as
# harmless; the legacy adapter never raises coverage above what a v1 result shows; and Invoke-ScanAzRest is a thin,
# strict, mockable wrapper over az rest: its argument array, one-line temporary files that are always removed, typed
# fixed-template errors that hold no text of the service answer, a deadline that stops the call before az starts, and
# no way past that deadline except a fresh context from Get-ScanCleanupContext. az is mocked and unreachable here: no
# test calls Azure.

BeforeDiscovery {
    $script:SeverityCases = @(
        @{ Severity = 'critical'; Score = 0.0 }
        @{ Severity = 'high'; Score = 0.25 }
        @{ Severity = 'medium'; Score = 0.6 }
        @{ Severity = 'low'; Score = 0.85 }
        @{ Severity = 'info'; Score = 1.0 }
    )
    $script:MethodCases = @(
        @{ Method = 'GET'; Verb = 'get' }
        @{ Method = 'PUT'; Verb = 'put' }
        @{ Method = 'POST'; Verb = 'post' }
        @{ Method = 'PATCH'; Verb = 'patch' }
        @{ Method = 'DELETE'; Verb = 'delete' }
    )
    # The characters the Windows az.cmd shim damages, plus the line breaks, one case each.
    $script:UnsafeCharacterCases = @(
        @{ Name = 'ampersand'; Code = 38 }
        @{ Name = 'percent'; Code = 37 }
        @{ Name = 'caret'; Code = 94 }
        @{ Name = 'pipe'; Code = 124 }
        @{ Name = 'less-than'; Code = 60 }
        @{ Name = 'greater-than'; Code = 62 }
        @{ Name = 'open parenthesis'; Code = 40 }
        @{ Name = 'close parenthesis'; Code = 41 }
        @{ Name = 'double quote'; Code = 34 }
        @{ Name = 'line feed'; Code = 10 }
        @{ Name = 'carriage return'; Code = 13 }
    )
    $script:FailureCases = @(
        @{
            Title = 'a leading status number and a service code'
            Text = @('ERROR: 404 Client Error: Not Found for url: https://example.invalid/x', '{"error":{"code":"ResourceNotFound","message":"SERVICE-ANSWER-TEXT"}}')
            Status = 404; Service = 'ResourceNotFound'; Inner = @()
        }
        @{
            Title = 'an HTTP reason phrase and nested codes in order'
            Text = @('ERROR: Bad Request({"error":{"code":"InvalidQuery","message":"SERVICE-ANSWER-TEXT","details":[{"code":"SEM0100"},{"code":"Other.Code-2"}]}})')
            Status = 400; Service = 'InvalidQuery'; Inner = @('SEM0100', 'Other.Code-2')
        }
        @{
            Title = 'a reason phrase with a space'
            Text = @('ERROR: Too Many Requests', '{"code":"TooManyRequests"}')
            Status = 429; Service = 'TooManyRequests'; Inner = @()
        }
        @{
            Title = 'a reason phrase followed by text'
            Text = @('ERROR: Forbidden (the caller lacks permission) SERVICE-ANSWER-TEXT')
            Status = 403; Service = $null; Inner = @()
        }
        @{
            Title = 'text that names no status and no code'
            Text = @('ERROR: something else happened SERVICE-ANSWER-TEXT')
            Status = $null; Service = $null; Inner = @()
        }
        @{
            Title = 'no ERROR line at all'
            Text = @('boom SERVICE-ANSWER-TEXT')
            Status = $null; Service = $null; Inner = @()
        }
        @{
            Title = 'a status word that only starts like a phrase'
            Text = @('ERROR: Forbiddenly')
            Status = $null; Service = $null; Inner = @()
        }
    )

    # Every HTTP reason phrase that the wrapper reads, with the status it must give. The table is written here on its own, so that a phrase
    # that is dropped from the module or given another number fails a case.
    $script:PhraseCases = @(
        @{ Phrase = 'Bad Request'; Status = 400 }
        @{ Phrase = 'Unauthorized'; Status = 401 }
        @{ Phrase = 'Forbidden'; Status = 403 }
        @{ Phrase = 'Not Found'; Status = 404 }
        @{ Phrase = 'Method Not Allowed'; Status = 405 }
        @{ Phrase = 'Request Timeout'; Status = 408 }
        @{ Phrase = 'Conflict'; Status = 409 }
        @{ Phrase = 'Gone'; Status = 410 }
        @{ Phrase = 'Precondition Failed'; Status = 412 }
        @{ Phrase = 'Unprocessable Entity'; Status = 422 }
        @{ Phrase = 'Too Many Requests'; Status = 429 }
        @{ Phrase = 'Internal Server Error'; Status = 500 }
        @{ Phrase = 'Bad Gateway'; Status = 502 }
        @{ Phrase = 'Service Unavailable'; Status = 503 }
        @{ Phrase = 'Gateway Timeout'; Status = 504 }
    )
}

BeforeAll {
    $script:RepoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..' '..' '..')).Path
    $script:ModulePath = Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'lib' 'ScanEngine.Common.psm1'
    $script:SchemaText = Get-Content -LiteralPath (Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'schema' 'scan-engine-result.schema.json') -Raw
    $script:FixtureDir = Join-Path $script:RepoRoot 'tests' 'drill-pipeline' 'fixtures'
    $script:Utf8NoBom = [System.Text.UTF8Encoding]::new($false)

    # A real az must never run here: take it off the path and give a stray one an empty configuration folder.
    $script:SavedPath = $env:PATH
    $script:SavedAzureConfigDir = $env:AZURE_CONFIG_DIR
    $script:SavedTemp = @{ TMP = $env:TMP; TEMP = $env:TEMP; TMPDIR = $env:TMPDIR }
    $separator = [System.IO.Path]::PathSeparator
    $kept = @($env:PATH -split [regex]::Escape($separator) | Where-Object {
            $_ -and -not (Test-Path -LiteralPath (Join-Path $_ 'az.cmd') -PathType Leaf) -and -not (Test-Path -LiteralPath (Join-Path $_ 'az.exe') -PathType Leaf) -and -not (Test-Path -LiteralPath (Join-Path $_ 'az') -PathType Leaf)
        })
    $env:PATH = $kept -join $separator
    $env:AZURE_CONFIG_DIR = Join-Path $TestDrive 'azure-config-empty'

    # The wrapper writes its temporary files to the temp folder; point that at $TestDrive so a leftover is visible.
    $script:TempFolder = Join-Path $TestDrive 'tmp'
    $null = New-Item -ItemType Directory -Path $script:TempFolder -Force
    $env:TMP = $script:TempFolder
    $env:TEMP = $script:TempFolder
    $env:TMPDIR = $script:TempFolder

    # Test-Json answers true for every input when the schema text cannot be parsed: prove it can refuse.
    if (Test-Json -Json '{}' -Schema $script:SchemaText -ErrorAction SilentlyContinue) { throw 'The result schema accepted an empty object, so Test-Json cannot be trusted here.' }

    # A fail-closed stand-in at global scope: Mock -ModuleName only finds a command that is visible from the module scope,
    # and a call that escapes the mock stops here instead of reaching a real az.
    function global:az { $global:LASTEXITCODE = 99; throw 'az was called without a mock' }

    # No -Force: a mock of az in this module's scope must survive the import.
    Import-Module $script:ModulePath

    function Get-Failure {
        param([Parameter(Mandatory)][scriptblock]$Script)
        try {
            $null = & $Script
            $null
        }
        catch {
            $_
        }
    }

    function Test-ResultSchema {
        param([Parameter(Mandatory)]$Result)
        [bool](ConvertTo-Json -InputObject $Result -Depth 20 -Compress | Test-Json -Schema $script:SchemaText -ErrorAction SilentlyContinue)
    }

    function New-Scope {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
        param([long]$Total = 10, [long]$Inspected = 10, [long]$Skipped = 0, [long]$TimedOut = 0, [long]$Failed = 0)
        @{ unit = 'files'; total = $Total; inspected = $Inspected; skipped = $Skipped; timedOut = $TimedOut; failed = $Failed }
    }

    function New-LegacyResult {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
        param(
            [hashtable]$Data = @{},
            [string[]]$Remove = @(),
            [string]$Status = 'success'
        )
        $merged = [ordered]@{ checksRun = 10; checksPassed = 10; itemsProcessed = 10; itemsFailed = 0; details = 'ok'; findings = @() }
        foreach ($name in $Data.Keys) { $merged[$name] = $Data[$name] }
        foreach ($name in $Remove) { $merged.Remove($name) }
        [pscustomobject]@{ stage = 'security-scan'; status = $Status; timestamp = '2026-10-26T10:00:00Z'; durationMs = 1500; data = [pscustomobject]$merged }
    }

    function New-TestContext {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
        param([AllowNull()][object]$DeadlineUtc = $null, [ValidateSet('', 'plan')][string]$PreflightMode = '')
        $context = [pscustomobject]@{ RunId = 'run-test'; CellType = 'recovery-twin-ephemeral'; Region = 'westus3'; ArtifactsDir = Join-Path $TestDrive 'artifacts' }
        if ($null -ne $DeadlineUtc) { Add-Member -InputObject $context -NotePropertyName 'DeadlineUtc' -NotePropertyValue $DeadlineUtc }
        if ($PreflightMode.Length -gt 0) { Add-Member -InputObject $context -NotePropertyName 'PreflightMode' -NotePropertyValue $PreflightMode }
        $context
    }
}

AfterAll {
    Remove-Item -LiteralPath 'Function:\az' -Force -ErrorAction SilentlyContinue
    $env:PATH = $script:SavedPath
    foreach ($name in @('AZURE_CONFIG_DIR')) {
        if ($null -eq $script:SavedAzureConfigDir) { Remove-Item -LiteralPath "Env:\$name" -ErrorAction SilentlyContinue } else { Set-Item -LiteralPath "Env:\$name" -Value $script:SavedAzureConfigDir }
    }
    foreach ($name in @('TMP', 'TEMP', 'TMPDIR')) {
        if ($null -eq $script:SavedTemp[$name]) { Remove-Item -LiteralPath "Env:\$name" -ErrorAction SilentlyContinue } else { Set-Item -LiteralPath "Env:\$name" -Value $script:SavedTemp[$name] }
    }
}

Describe 'the module surface' {

    It 'exports exactly the eleven documented functions' {
        $exported = @((Get-Module ScanEngine.Common).ExportedFunctions.Keys | Sort-Object)
        ($exported -join ',') | Should -BeExactly 'ConvertTo-ScanDouble,ConvertTo-ScanEngineResultFromLegacy,ConvertTo-ScanRedactedMessage,Get-CoverageFactor,Get-DerivedEngineScore,Get-ScanCleanupContext,Get-ScanDeadline,Invoke-ScanAzRest,New-PlanPreflightContext,New-ScanEngineResult,New-ScanFinding'
    }

    It 'defines the three typed errors, each an Exception' {
        foreach ($name in @('ScanDeadlineExceeded', 'ScanAzRestRefused', 'ScanAzRestFailed')) {
            $type = $name -as [type]
            $type | Should -Not -BeNullOrEmpty -Because "the type $name must exist"
            [System.Exception].IsAssignableFrom($type) | Should -BeTrue
        }
        $members = @('ExitCode', 'StatusCode', 'ServiceErrorCode', 'InnerErrorCodes')
        foreach ($member in $members) { ('ScanAzRestFailed' -as [type]).GetProperty($member) | Should -Not -BeNullOrEmpty }
    }
}

Describe 'New-PlanPreflightContext' {

    It 'copies a context and labels a plan without changing the original' {
        $original = New-TestContext
        $deadline = [datetime]::UtcNow.AddMinutes(5)
        $copy = New-PlanPreflightContext -Context $original -DeadlineUtc $deadline -PriorResults @()
        [object]::ReferenceEquals($copy, $original) | Should -BeFalse
        $copy.PreflightMode | Should -BeExactly 'plan'
        $copy.DeadlineUtc | Should -Be $deadline
        @($copy.PriorResults) | Should -HaveCount 0
        $original.PSObject.Properties['PreflightMode'] | Should -BeNullOrEmpty
    }

    It 'leaves members that the caller did not ask to replace alone' {
        $original = New-TestContext -DeadlineUtc ([datetime]::UtcNow.AddMinutes(1))
        $copy = New-PlanPreflightContext -Context $original
        $copy.PreflightMode | Should -BeExactly 'plan'
        $copy.DeadlineUtc | Should -Be $original.DeadlineUtc
        $copy.PSObject.Properties['PriorResults'] | Should -BeNullOrEmpty
    }
}

Describe 'New-ScanFinding' {

    It 'builds a finding with exactly the four required members when nothing else is given' {
        $finding = New-ScanFinding -Id 'f-001' -Severity high -Category malware -Title 'Malicious file detected'
        (@($finding.PSObject.Properties.Name) -join ',') | Should -BeExactly 'id,severity,category,title'
        $finding.severity | Should -BeExactly 'high'
    }

    It 'sets the optional members under their schema names only when they are given' {
        $finding = New-ScanFinding -Id 'f-002' -Severity low -Category posture -Title 'Public access' -ResourceRef 'restored/a.bin' -EvidenceRef 'evidence/a.json' -Remediation 'Disable it' -Confidence 0.5
        (@($finding.PSObject.Properties.Name) -join ',') | Should -BeExactly 'id,severity,category,title,resourceRef,evidenceRef,remediation,confidence'
        $finding.confidence | Should -Be 0.5
        $finding.resourceRef | Should -BeExactly 'restored/a.bin'
    }

    It 'builds a finding that the scan-result schema accepts inside a result' {
        $finding = New-ScanFinding -Id 'f-003' -Severity critical -Category secret -Title 'Key in a file' -Confidence 1
        $result = New-ScanEngineResult -EngineId 'mock-complete' -CoverageState complete -Scope (New-Scope) -Finding $finding
        Test-ResultSchema -Result $result | Should -BeTrue
    }

    It 'refuses the severity <Value>' -ForEach @(
        @{ Value = 'HIGH' }
        @{ Value = 'severe' }
        @{ Value = 'Info' }
    ) {
        { New-ScanFinding -Id 'f' -Severity $Value -Category malware -Title 't' } | Should -Throw
    }

    It 'refuses a severity that only the culture-insensitive ValidateSet lets through (a soft hyphen)' {
        $failure = Get-Failure { New-ScanFinding -Id 'f' -Severity ('high' + [char]0xAD) -Category malware -Title 't' }
        $failure | Should -Not -BeNullOrEmpty
        $failure.FullyQualifiedErrorId | Should -BeExactly 'ScanResultInvalid'
    }

    It 'refuses a category that only the culture-insensitive ValidateSet lets through (a soft hyphen)' {
        $failure = Get-Failure { New-ScanFinding -Id 'f' -Severity high -Category ('malware' + [char]0xAD) -Title 't' }
        $failure | Should -Not -BeNullOrEmpty
        $failure.FullyQualifiedErrorId | Should -BeExactly 'ScanResultInvalid'
    }

    It 'refuses an unknown category' {
        { New-ScanFinding -Id 'f' -Severity high -Category 'networking' -Title 't' } | Should -Throw
    }

    It 'allows the category advisory only with severity info' {
        (New-ScanFinding -Id 'f' -Severity info -Category advisory -Title 'Summary').category | Should -BeExactly 'advisory'
        foreach ($severity in @('low', 'medium', 'high', 'critical')) {
            $failure = Get-Failure { New-ScanFinding -Id 'f' -Severity $severity -Category advisory -Title 't' }
            $failure | Should -Not -BeNullOrEmpty
            $failure.FullyQualifiedErrorId | Should -BeExactly 'ScanResultInvalid'
        }
    }

    It 'refuses a confidence outside 0 to 1, also a fraction of a unit beyond the edge, and an empty id or title' {
        foreach ($value in @(1.01, 1.4, 2, -0.01, -0.4, -1)) {
            { New-ScanFinding -Id 'f' -Severity low -Category posture -Title 't' -Confidence $value } | Should -Throw -Because "a confidence of $value is outside 0 to 1"
        }
        foreach ($value in @(0, 0.5, 1)) {
            (New-ScanFinding -Id 'f' -Severity low -Category posture -Title 't' -Confidence $value).confidence | Should -Be $value
        }
        { New-ScanFinding -Id '' -Severity low -Category posture -Title 't' } | Should -Throw
        { New-ScanFinding -Id 'f' -Severity low -Category posture -Title '' } | Should -Throw
    }
}

Describe 'Get-DerivedEngineScore' {

    It 'gives 1.0 when there are no findings' {
        Get-DerivedEngineScore -Finding @() | Should -Be 1.0
        Get-DerivedEngineScore | Should -Be 1.0
    }

    It '<Severity> gives <Score>' -ForEach $script:SeverityCases {
        $finding = New-ScanFinding -Id 'f' -Severity $Severity -Category posture -Title 't'
        Get-DerivedEngineScore -Finding $finding | Should -Be $Score
    }

    It 'takes the minimum of several findings' {
        $findings = @(
            (New-ScanFinding -Id 'a' -Severity low -Category posture -Title 't')
            (New-ScanFinding -Id 'b' -Severity high -Category posture -Title 't')
            (New-ScanFinding -Id 'c' -Severity info -Category posture -Title 't')
        )
        Get-DerivedEngineScore -Finding $findings | Should -Be 0.25
    }

    It 'reads the findings of a whole result' {
        $result = New-ScanEngineResult -EngineId 'mock-complete' -CoverageState complete -Scope (New-Scope) -Finding (New-ScanFinding -Id 'a' -Severity medium -Category posture -Title 't')
        Get-DerivedEngineScore -Result $result | Should -Be 0.6
    }

    It 'throws for a finding whose severity is <Title> (never read as harmless)' -ForEach @(
        @{ Title = 'missing'; Severity = 'absent' }
        @{ Title = 'null'; Severity = 'null' }
        @{ Title = 'upper case'; Severity = 'HIGH' }
        @{ Title = 'not in the table'; Severity = 'severe' }
        @{ Title = 'a number'; Severity = 3 }
        @{ Title = 'spelled with a soft hyphen'; Severity = ('high' + [char]0xAD) }
    ) {
        # The words absent and null stand for a missing member and a null one: a $null in the data above would make the
        # discovery meta-test (tests/unit/meta) flag this file, because this file also assigns to $null in its run phase.
        $finding = [pscustomobject]@{ id = 'a' }
        if ($Severity -is [string] -and $Severity -ceq 'null') { Add-Member -InputObject $finding -NotePropertyName 'severity' -NotePropertyValue $null }
        elseif (-not ($Severity -is [string] -and $Severity -ceq 'absent')) { Add-Member -InputObject $finding -NotePropertyName 'severity' -NotePropertyValue $Severity }
        $failure = Get-Failure { Get-DerivedEngineScore -Finding @($finding) }
        $failure | Should -Not -BeNullOrEmpty
        $failure.FullyQualifiedErrorId | Should -BeExactly 'ScanResultInvalid'
    }
}

Describe 'Get-CoverageFactor' {

    It 'gives 1 for complete' {
        Get-CoverageFactor -Coverage ([pscustomobject]@{ state = 'complete'; fraction = 1 }) | Should -Be 1.0
    }

    It 'gives the fraction for partial, held to 0 to 1' -ForEach @(
        @{ Fraction = 0.4; Expected = 0.4 }
        @{ Fraction = 0; Expected = 0.0 }
        @{ Fraction = 1; Expected = 1.0 }
        @{ Fraction = 1.5; Expected = 1.0 }
        @{ Fraction = -2; Expected = 0.0 }
    ) {
        Get-CoverageFactor -Coverage ([pscustomobject]@{ state = 'partial'; fraction = $Fraction }) | Should -Be $Expected
    }

    It 'gives 0 for <State> and skipped and unavailable never count as covered' -ForEach @(
        @{ State = 'skipped' }
        @{ State = 'unavailable' }
        @{ State = 'not-applicable' }
    ) {
        Get-CoverageFactor -Coverage ([pscustomobject]@{ state = $State; fraction = 1; reason = 'x' }) | Should -Be 0.0
    }

    It 'throws for a partial coverage whose fraction is <Title>' -ForEach @(
        @{ Title = 'missing'; Fraction = 'absent' }
        @{ Title = 'text'; Fraction = 'half' }
        @{ Title = 'a boolean'; Fraction = $true }
        @{ Title = 'null'; Fraction = 'null' }
    ) {
        $coverage = [pscustomobject]@{ state = 'partial' }
        if ($Fraction -is [string] -and $Fraction -ceq 'null') { Add-Member -InputObject $coverage -NotePropertyName 'fraction' -NotePropertyValue $null }
        elseif (-not ($Fraction -is [string] -and $Fraction -ceq 'absent')) { Add-Member -InputObject $coverage -NotePropertyName 'fraction' -NotePropertyValue $Fraction }
        $failure = Get-Failure { Get-CoverageFactor -Coverage $coverage }
        $failure | Should -Not -BeNullOrEmpty
        $failure.FullyQualifiedErrorId | Should -BeExactly 'ScanResultInvalid'
    }

    It 'throws for a coverage whose state is <Title>, so a result is never read as covered by mistake' -ForEach @(
        @{ Title = 'missing'; State = 'absent' }
        @{ Title = 'in the wrong case'; State = 'Complete' }
        @{ Title = 'unknown'; State = 'done' }
        @{ Title = 'spelled with a soft hyphen'; State = ('complete' + [char]0xAD) }
        @{ Title = 'null'; State = 'null' }
    ) {
        $coverage = [pscustomobject]@{ fraction = 1 }
        if ($State -is [string] -and $State -ceq 'null') { Add-Member -InputObject $coverage -NotePropertyName 'state' -NotePropertyValue $null }
        elseif (-not ($State -is [string] -and $State -ceq 'absent')) { Add-Member -InputObject $coverage -NotePropertyName 'state' -NotePropertyValue $State }
        $failure = Get-Failure { Get-CoverageFactor -Coverage $coverage }
        $failure | Should -Not -BeNullOrEmpty
        $failure.FullyQualifiedErrorId | Should -BeExactly 'ScanResultInvalid'
    }

    It 'reads the coverage of a whole result' {
        $result = New-ScanEngineResult -EngineId 'mock-partial' -CoverageState partial -Reason timeout -Scope (New-Scope -Total 10 -Inspected 3) -Fraction 0.3
        Get-CoverageFactor -Result $result | Should -Be 0.3
    }
}

Describe 'New-ScanEngineResult' {

    It 'builds a complete result that the scan-result schema accepts, with a fraction of 1 and the profile defaults' {
        $result = New-ScanEngineResult -EngineId 'mock-complete' -CoverageState complete -Scope (New-Scope)
        Test-ResultSchema -Result $result | Should -BeTrue
        $result.schemaVersion | Should -BeExactly '1.0'
        $result.mode | Should -BeExactly 'advisory'
        $result.required | Should -BeFalse
        $result.coverage.state | Should -BeExactly 'complete'
        $result.coverage.fraction | Should -Be 1
        @($result.findings) | Should -HaveCount 0
        $result.engine.version | Should -BeExactly '1.0.0'
        @($result.engine.sources) | Should -HaveCount 0
    }

    It 'builds a <State> result that the scan-result schema accepts' -ForEach @(
        @{ State = 'partial'; Reason = 'timeout'; Scope = $true }
        @{ State = 'skipped'; Reason = 'disabled'; Scope = $false }
        @{ State = 'unavailable'; Reason = 'license'; Scope = $false }
        @{ State = 'not-applicable'; Reason = 'region-unsupported'; Scope = $false }
    ) {
        $arguments = @{ EngineId = 'mock-x'; CoverageState = $State; Reason = $Reason }
        if ($Scope) { $arguments['Scope'] = New-Scope -Total 10 -Inspected 4 -TimedOut 6 }
        $result = New-ScanEngineResult @arguments
        Test-ResultSchema -Result $result | Should -BeTrue
        $result.coverage.state | Should -BeExactly $State
        $result.coverage.reason | Should -BeExactly $Reason
    }

    It 'derives the fraction of a partial result from inspected over total when none is given' {
        $result = New-ScanEngineResult -EngineId 'mock-x' -CoverageState partial -Reason timeout -Scope (New-Scope -Total 8 -Inspected 2)
        $result.coverage.fraction | Should -Be 0.25
    }

    It 'keeps an explicit fraction of a partial result' {
        $result = New-ScanEngineResult -EngineId 'mock-x' -CoverageState partial -Reason timeout -Scope (New-Scope -Total 8 -Inspected 2) -Fraction 0.5
        $result.coverage.fraction | Should -Be 0.5
    }

    It 'gives a partial result with an empty scope a fraction of 0' {
        $result = New-ScanEngineResult -EngineId 'mock-x' -CoverageState partial -Reason timeout -Scope (New-Scope -Total 0 -Inspected 0)
        $result.coverage.fraction | Should -Be 0
        Test-ResultSchema -Result $result | Should -BeTrue
    }

    It 'gives a skipped, unavailable or not-applicable result a fraction of 0' {
        foreach ($state in @('skipped', 'unavailable', 'not-applicable')) {
            (New-ScanEngineResult -EngineId 'mock-x' -CoverageState $state -Reason 'r').coverage.fraction | Should -Be 0
        }
    }

    It 'formats the timestamps as UTC ISO text and computes the duration' {
        $started = [datetime]::new(2026, 10, 26, 10, 0, 0, [System.DateTimeKind]::Utc)
        $result = New-ScanEngineResult -EngineId 'mock-x' -CoverageState complete -Scope (New-Scope) -StartedAt $started -CompletedAt $started.AddMilliseconds(2500)
        $result.startedAt | Should -BeExactly '2026-10-26T10:00:00.000Z'
        $result.completedAt | Should -BeExactly '2026-10-26T10:00:02.500Z'
        $result.durationMs | Should -Be 2500
    }

    It 'converts a local time to UTC before it formats it' {
        $local = [datetime]::new(2026, 10, 26, 10, 0, 0, [System.DateTimeKind]::Local)
        $result = New-ScanEngineResult -EngineId 'mock-x' -CoverageState complete -Scope (New-Scope) -StartedAt $local -CompletedAt $local
        $result.startedAt | Should -BeExactly $local.ToUniversalTime().ToString('yyyy-MM-dd\THH:mm:ss.fff\Z', [System.Globalization.CultureInfo]::InvariantCulture)
    }

    It 'sets mode, required, sources, the score, the evidence pointers and the cost only as given' {
        $result = New-ScanEngineResult -EngineId 'mock-x' -EngineVersion '2.1.0' -Source @('sig-1', 'sig-2') -Mode gate -Required $true -CoverageState complete -Scope (New-Scope) -SecurityScore 0.75 -ArtifactPath 'scan-engines/mock-x.json' -QueryId @('q1', 'q2') -EstimatedUsd 1.25 -MeteredUnits 3 -CostUnit 'GB'
        Test-ResultSchema -Result $result | Should -BeTrue
        $result.mode | Should -BeExactly 'gate'
        $result.required | Should -BeTrue
        @($result.engine.sources) -join ',' | Should -BeExactly 'sig-1,sig-2'
        $result.scores.securityScore | Should -Be 0.75
        $result.evidence.artifactPath | Should -BeExactly 'scan-engines/mock-x.json'
        @($result.evidence.queryIds) -join ',' | Should -BeExactly 'q1,q2'
        $result.cost.estimatedUsd | Should -Be 1.25
        $result.cost.meteredUnits | Should -Be 3
        $result.cost.unit | Should -BeExactly 'GB'
    }

    It 'leaves out scores, evidence and cost when none is given' {
        $result = New-ScanEngineResult -EngineId 'mock-x' -CoverageState complete -Scope (New-Scope)
        $names = @($result.PSObject.Properties.Name)
        $names | Should -Not -Contain 'scores'
        $names | Should -Not -Contain 'evidence'
        $names | Should -Not -Contain 'cost'
    }

    It 'keeps the findings it is given' {
        $finding = New-ScanFinding -Id 'f-1' -Severity high -Category malware -Title 'Bad'
        $result = New-ScanEngineResult -EngineId 'mock-x' -CoverageState complete -Scope (New-Scope) -Finding $finding
        @($result.findings) | Should -HaveCount 1
        $result.findings[0].id | Should -BeExactly 'f-1'
        Test-ResultSchema -Result $result | Should -BeTrue
    }

    Context 'what it refuses (ScanResultInvalid)' {

        It '<Title>' -ForEach @(
            @{ Title = 'a complete result with no scope'; Arguments = @{ CoverageState = 'complete' } }
            @{ Title = 'a complete result that did not inspect everything'; Arguments = @{ CoverageState = 'complete'; Scope = @{ unit = 'files'; total = 10; inspected = 9; skipped = 1; timedOut = 0; failed = 0 } } }
            @{ Title = 'a complete result with a fraction below 1'; Arguments = @{ CoverageState = 'complete'; Scope = @{ unit = 'files'; total = 10; inspected = 10; skipped = 0; timedOut = 0; failed = 0 }; Fraction = 0.9 } }
            @{ Title = 'a partial result with no scope'; Arguments = @{ CoverageState = 'partial'; Reason = 'timeout' } }
            @{ Title = 'a skipped result with no reason'; Arguments = @{ CoverageState = 'skipped' } }
            @{ Title = 'an unavailable result with an empty reason'; Arguments = @{ CoverageState = 'unavailable'; Reason = '' } }
            @{ Title = 'a not-applicable result with no reason'; Arguments = @{ CoverageState = 'not-applicable' } }
            @{ Title = 'a partial result with a scope that has no inspected member'; Arguments = @{ CoverageState = 'partial'; Reason = 'timeout'; Scope = @{ unit = 'files'; total = 10 } } }
            @{ Title = 'a scope with a negative count'; Arguments = @{ CoverageState = 'partial'; Reason = 'timeout'; Scope = @{ unit = 'files'; total = 10; inspected = -1; skipped = 0; timedOut = 0; failed = 0 } } }
            @{ Title = 'a scope with a fractional count'; Arguments = @{ CoverageState = 'partial'; Reason = 'timeout'; Scope = @{ unit = 'files'; total = 10; inspected = 1.5; skipped = 0; timedOut = 0; failed = 0 } } }
            @{ Title = 'a scope with a text count'; Arguments = @{ CoverageState = 'partial'; Reason = 'timeout'; Scope = @{ unit = 'files'; total = 'ten'; inspected = 1; skipped = 0; timedOut = 0; failed = 0 } } }
            @{ Title = 'a scope with an empty unit'; Arguments = @{ CoverageState = 'partial'; Reason = 'timeout'; Scope = @{ unit = ''; total = 10; inspected = 1; skipped = 0; timedOut = 0; failed = 0 } } }
            @{ Title = 'a finding with no severity'; Arguments = @{ CoverageState = 'unavailable'; Reason = 'x'; Finding = @([pscustomobject]@{ id = 'f'; category = 'posture'; title = 't' }) } }
            @{ Title = 'a finding with an unknown severity'; Arguments = @{ CoverageState = 'unavailable'; Reason = 'x'; Finding = @([pscustomobject]@{ id = 'f'; severity = 'HIGH'; category = 'posture'; title = 't' }) } }
            @{ Title = 'a finding with an unknown category'; Arguments = @{ CoverageState = 'unavailable'; Reason = 'x'; Finding = @([pscustomobject]@{ id = 'f'; severity = 'high'; category = 'other'; title = 't' }) } }
            @{ Title = 'a finding with no title'; Arguments = @{ CoverageState = 'unavailable'; Reason = 'x'; Finding = @([pscustomobject]@{ id = 'f'; severity = 'high'; category = 'posture' }) } }
            @{ Title = 'a finding with no id'; Arguments = @{ CoverageState = 'unavailable'; Reason = 'x'; Finding = @([pscustomobject]@{ severity = 'high'; category = 'posture'; title = 't' }) } }
        ) {
            $failure = Get-Failure { New-ScanEngineResult -EngineId 'mock-x' @Arguments }
            $failure | Should -Not -BeNullOrEmpty
            $failure.FullyQualifiedErrorId | Should -BeExactly 'ScanResultInvalid'
        }

        It 'startedAt after completedAt' {
            $now = [datetime]::UtcNow
            $failure = Get-Failure { New-ScanEngineResult -EngineId 'mock-x' -CoverageState complete -Scope (New-Scope) -StartedAt $now.AddSeconds(1) -CompletedAt $now }
            $failure | Should -Not -BeNullOrEmpty
            $failure.FullyQualifiedErrorId | Should -BeExactly 'ScanResultInvalid'
        }

        It 'a state that only the culture-insensitive ValidateSet lets through (a soft hyphen)' {
            $failure = Get-Failure { New-ScanEngineResult -EngineId 'mock-x' -CoverageState ('complete' + [char]0xAD) -Scope (New-Scope) }
            $failure | Should -Not -BeNullOrEmpty
            $failure.FullyQualifiedErrorId | Should -BeExactly 'ScanResultInvalid'
        }

        It 'a mode that only the culture-insensitive ValidateSet lets through (a soft hyphen)' {
            $failure = Get-Failure { New-ScanEngineResult -EngineId 'mock-x' -Mode ('gate' + [char]0xAD) -CoverageState complete -Scope (New-Scope) }
            $failure | Should -Not -BeNullOrEmpty
            $failure.FullyQualifiedErrorId | Should -BeExactly 'ScanResultInvalid'
        }

        It 'the engine id <Value>' -ForEach @(
            @{ Value = 'Mock-X' }
            @{ Value = '-mock' }
            @{ Value = 'mock x' }
            @{ Value = ('a' * 65) }
            @{ Value = '' }
            @{ Value = "mock-x`n" }
        ) {
            { New-ScanEngineResult -EngineId $Value -CoverageState unavailable -Reason r } | Should -Throw
        }

        It 'the engine id of 64 characters is the longest it accepts' {
            (New-ScanEngineResult -EngineId ('a' * 64) -CoverageState unavailable -Reason r).engine.id.Length | Should -Be 64
        }

        It 'a fraction, a score or a cost outside its range, also by less than a unit' {
            foreach ($value in @(1.01, 1.2, 1.4, 2, -0.01, -0.4, -1)) {
                { New-ScanEngineResult -EngineId 'mock-x' -CoverageState partial -Reason r -Scope (New-Scope) -Fraction $value } | Should -Throw -Because "a fraction of $value"
                { New-ScanEngineResult -EngineId 'mock-x' -CoverageState complete -Scope (New-Scope) -SecurityScore $value } | Should -Throw -Because "a score of $value"
            }
            foreach ($value in @(-0.01, -0.4, -1)) {
                { New-ScanEngineResult -EngineId 'mock-x' -CoverageState complete -Scope (New-Scope) -EstimatedUsd $value } | Should -Throw -Because "a cost of $value"
                { New-ScanEngineResult -EngineId 'mock-x' -CoverageState complete -Scope (New-Scope) -MeteredUnits $value } | Should -Throw -Because "metered units of $value"
            }
            foreach ($value in @(0, 0.5, 1)) {
                (New-ScanEngineResult -EngineId 'mock-x' -CoverageState complete -Scope (New-Scope) -SecurityScore $value).scores.securityScore | Should -Be $value
            }
        }
    }
}

Describe 'ConvertTo-ScanEngineResultFromLegacy' {

    It 'adapts the clean 7E fixture to a complete gate result that is required, version v1, engine partner-scan' {
        $legacy = Get-Content -LiteralPath (Join-Path $script:FixtureDir 'security-scan-clean.json') -Raw | ConvertFrom-Json
        $result = ConvertTo-ScanEngineResultFromLegacy -LegacyResult $legacy
        Test-ResultSchema -Result $result | Should -BeTrue
        $result.engine.id | Should -BeExactly 'partner-scan'
        $result.engine.version | Should -BeExactly 'v1'
        $result.mode | Should -BeExactly 'gate'
        $result.required | Should -BeTrue
        $result.coverage.state | Should -BeExactly 'complete'
        $result.coverage.fraction | Should -Be 1
        $result.coverage.scope.unit | Should -BeExactly 'checks'
        $result.coverage.scope.total | Should -Be 42
        $result.coverage.scope.inspected | Should -Be 42
        @($result.findings) | Should -HaveCount 0
    }

    It 'takes completedAt from the legacy timestamp and startedAt from its duration' {
        $result = ConvertTo-ScanEngineResultFromLegacy -LegacyResult (New-LegacyResult)
        $result.completedAt | Should -BeExactly '2026-10-26T10:00:00.000Z'
        $result.startedAt | Should -BeExactly '2026-10-26T09:59:58.500Z'
        $result.durationMs | Should -Be 1500
    }

    It 'lowercases the severity, turns the description into the title and keeps the id and the remediation' {
        $legacy = New-LegacyResult -Data @{ findings = @([pscustomobject]@{ id = 'F-9'; severity = 'HIGH'; description = 'Open storage account'; remediation = 'Close it' }) }
        $result = ConvertTo-ScanEngineResultFromLegacy -LegacyResult $legacy
        Test-ResultSchema -Result $result | Should -BeTrue
        @($result.findings) | Should -HaveCount 1
        $result.findings[0].id | Should -BeExactly 'F-9'
        $result.findings[0].severity | Should -BeExactly 'high'
        $result.findings[0].title | Should -BeExactly 'Open storage account'
        $result.findings[0].remediation | Should -BeExactly 'Close it'
        $result.findings[0].category | Should -BeExactly 'posture'
    }

    It 'invents an id and a title for a finding that has none' {
        $legacy = New-LegacyResult -Data @{ findings = @([pscustomobject]@{ severity = 'low' }) }
        $result = ConvertTo-ScanEngineResultFromLegacy -LegacyResult $legacy
        $result.findings[0].id | Should -BeExactly 'f-1'
        $result.findings[0].title | Should -BeExactly 'f-1'
    }

    It 'keeps a complete result complete when it carries a high finding (the gate decides, not the adapter)' {
        $legacy = New-LegacyResult -Data @{ findings = @([pscustomobject]@{ id = 'F-1'; severity = 'critical'; description = 'x' }) }
        $result = ConvertTo-ScanEngineResultFromLegacy -LegacyResult $legacy
        $result.coverage.state | Should -BeExactly 'complete'
        $result.findings[0].severity | Should -BeExactly 'critical'
    }

    It 'adapts checksPassed below checksRun to a partial result with the reason checks-failed' {
        $result = ConvertTo-ScanEngineResultFromLegacy -LegacyResult (New-LegacyResult -Data @{ checksRun = 10; checksPassed = 7 })
        Test-ResultSchema -Result $result | Should -BeTrue
        $result.coverage.state | Should -BeExactly 'partial'
        $result.coverage.reason | Should -BeExactly 'checks-failed'
        $result.coverage.scope.total | Should -Be 10
        $result.coverage.scope.inspected | Should -Be 7
        $result.coverage.scope.failed | Should -Be 3
        $result.coverage.fraction | Should -Be 0.7
    }

    It 'adapts a result that ran no checks but processed items to a complete result with an empty scope' {
        $result = ConvertTo-ScanEngineResultFromLegacy -LegacyResult (New-LegacyResult -Data @{ checksRun = 0; checksPassed = 0; itemsProcessed = 5 })
        $result.coverage.state | Should -BeExactly 'complete'
        $result.coverage.scope.total | Should -Be 0
    }

    It 'fails closed to unavailable(engine-error) for <Title>' -ForEach @(
        @{ Title = 'a null result'; Legacy = 'none' }
        @{ Title = 'a status other than success'; Legacy = { New-LegacyResult -Status 'failed' } }
        @{ Title = 'a status that differs in case'; Legacy = { New-LegacyResult -Status 'Success' } }
        @{ Title = 'an empty status'; Legacy = { New-LegacyResult -Status '' } }
        @{ Title = 'a result with no data'; Legacy = { [pscustomobject]@{ stage = 'security-scan'; status = 'success' } } }
        @{ Title = 'a missing checksRun'; Legacy = { New-LegacyResult -Remove @('checksRun') } }
        @{ Title = 'a missing checksPassed'; Legacy = { New-LegacyResult -Remove @('checksPassed') } }
        @{ Title = 'a checksRun that is not a number'; Legacy = { New-LegacyResult -Data @{ checksRun = 'many' } } }
        @{ Title = 'a boolean checksRun'; Legacy = { New-LegacyResult -Data @{ checksRun = $true } } }
        @{ Title = 'a negative checksRun'; Legacy = { New-LegacyResult -Data @{ checksRun = -1; checksPassed = -1 } } }
        @{ Title = 'checksPassed above checksRun'; Legacy = { New-LegacyResult -Data @{ checksRun = 5; checksPassed = 6 } } }
        @{ Title = 'a result that checked and processed nothing'; Legacy = { New-LegacyResult -Data @{ checksRun = 0; checksPassed = 0; itemsProcessed = 0 } } }
        @{ Title = 'an itemsProcessed that is not a number'; Legacy = { New-LegacyResult -Data @{ itemsProcessed = 'some' } } }
        @{ Title = 'a finding with no severity'; Legacy = { New-LegacyResult -Data @{ findings = @([pscustomobject]@{ id = 'F-1'; description = 'x' }) } } }
        @{ Title = 'a finding with an empty severity'; Legacy = { New-LegacyResult -Data @{ findings = @([pscustomobject]@{ id = 'F-1'; severity = ''; description = 'x' }) } } }
        @{ Title = 'a finding with an unknown severity'; Legacy = { New-LegacyResult -Data @{ findings = @([pscustomobject]@{ id = 'F-1'; severity = 'severe'; description = 'x' }) } } }
        @{ Title = 'a finding whose severity is a number'; Legacy = { New-LegacyResult -Data @{ findings = @([pscustomobject]@{ id = 'F-1'; severity = 4; description = 'x' }) } } }
    ) {
        # The legacy result is built here, at run time, because New-LegacyResult does not exist while Pester discovers tests.
        $legacy = if ($Legacy -is [scriptblock]) { & $Legacy } else { $null }
        $result = ConvertTo-ScanEngineResultFromLegacy -LegacyResult $legacy
        Test-ResultSchema -Result $result | Should -BeTrue
        $result.coverage.state | Should -BeExactly 'unavailable'
        $result.coverage.reason | Should -BeExactly 'engine-error'
        $result.mode | Should -BeExactly 'gate'
        $result.required | Should -BeTrue
        @($result.findings) | Should -HaveCount 0
    }

    It 'honors the engine id, the mode, required and the category it is given' {
        $legacy = New-LegacyResult -Data @{ findings = @([pscustomobject]@{ id = 'F-1'; severity = 'medium'; description = 'x' }) }
        $result = ConvertTo-ScanEngineResultFromLegacy -LegacyResult $legacy -EngineId 'other-scan' -Mode advisory -Required $false -Category malware
        $result.engine.id | Should -BeExactly 'other-scan'
        $result.mode | Should -BeExactly 'advisory'
        $result.required | Should -BeFalse
        $result.findings[0].category | Should -BeExactly 'malware'
    }

    It 'also accepts a legacy timestamp that was read as a datetime' {
        $legacy = New-LegacyResult
        $legacy.timestamp = [datetime]::new(2026, 10, 26, 10, 0, 0, [System.DateTimeKind]::Utc)
        (ConvertTo-ScanEngineResultFromLegacy -LegacyResult $legacy).completedAt | Should -BeExactly '2026-10-26T10:00:00.000Z'
    }

    It 'adapts a result whose durationMs is <Title>, with the start at the end: the duration of a result cannot fail the adapter' -ForEach @(
        @{ Title = 'a date (ConvertFrom-Json makes one of an ISO text)'; Duration = [datetime]::new(2026, 10, 26, 10, 0, 0, [System.DateTimeKind]::Utc) }
        @{ Title = 'a time span'; Duration = [timespan]::FromSeconds(3) }
        @{ Title = 'text'; Duration = 'long' }
        @{ Title = 'a boolean'; Duration = $true }
        @{ Title = 'not a number'; Duration = [double]::NaN }
        @{ Title = 'infinity'; Duration = [double]::PositiveInfinity }
        @{ Title = 'a number larger than the time since the year 1'; Duration = 1e300 }
        @{ Title = '[double]::MaxValue'; Duration = [double]::MaxValue }
        @{ Title = '[uint64]::MaxValue'; Duration = [uint64]::MaxValue }
        @{ Title = '[long]::MaxValue'; Duration = [long]::MaxValue }
        @{ Title = '[decimal]::MaxValue'; Duration = [decimal]::MaxValue }
        @{ Title = 'a big integer above [long]::MaxValue'; Duration = [System.Numerics.BigInteger]::Pow(2, 70) }
        @{ Title = 'a big integer that no double holds'; Duration = [System.Numerics.BigInteger]::Pow(10, 400) }
        @{ Title = 'a negative number'; Duration = -5 }
        @{ Title = 'zero'; Duration = 0 }
    ) {
        $legacy = New-LegacyResult
        $legacy.durationMs = $Duration
        $result = ConvertTo-ScanEngineResultFromLegacy -LegacyResult $legacy
        Test-ResultSchema -Result $result | Should -BeTrue
        $result.coverage.state | Should -BeExactly 'complete'
        $result.startedAt | Should -BeExactly $result.completedAt
        $result.durationMs | Should -Be 0
    }

    It 'adapts a result that has no durationMs, with the start at the end' {
        $legacy = New-LegacyResult
        $legacy.PSObject.Properties.Remove('durationMs')
        $result = ConvertTo-ScanEngineResultFromLegacy -LegacyResult $legacy
        $result.coverage.state | Should -BeExactly 'complete'
        $result.startedAt | Should -BeExactly $result.completedAt
    }

    It 'reads a durationMs that is a decimal, a long or a single as milliseconds' -ForEach @(
        @{ Duration = [decimal]1500; StartedAt = '2026-10-26T09:59:58.500Z' }
        @{ Duration = [long]2000; StartedAt = '2026-10-26T09:59:58.000Z' }
        @{ Duration = [single]250; StartedAt = '2026-10-26T09:59:59.750Z' }
    ) {
        $legacy = New-LegacyResult
        $legacy.durationMs = $Duration
        $result = ConvertTo-ScanEngineResultFromLegacy -LegacyResult $legacy
        $result.completedAt | Should -BeExactly '2026-10-26T10:00:00.000Z'
        $result.startedAt | Should -BeExactly $StartedAt
    }

    # a count of a legacy result in every number type. The adapter reads checksRun, checksPassed and itemsProcessed through
    # [long]::TryParse, so a number that no [long] holds is refused as unavailable(engine-error), and nothing throws.
    It 'reads checksRun and checksPassed of <Title> as <Expected>, and the result is complete' -ForEach @(
        @{ Title = '[long]::MaxValue'; Value = [long]::MaxValue; Expected = [long]::MaxValue }
        @{ Title = '[byte] 9'; Value = [byte]9; Expected = 9L }
        @{ Title = '[uint64] 7'; Value = [uint64]7; Expected = 7L }
        @{ Title = '[bigint] 7'; Value = [System.Numerics.BigInteger]7; Expected = 7L }
        @{ Title = '[decimal] 7'; Value = [decimal]7; Expected = 7L }
        @{ Title = '[double] 7'; Value = [double]7; Expected = 7L }
        @{ Title = 'the text 7'; Value = '7'; Expected = 7L }
    ) {
        $legacy = New-LegacyResult -Data @{ checksRun = $Value; checksPassed = $Value }
        $result = ConvertTo-ScanEngineResultFromLegacy -LegacyResult $legacy
        Test-ResultSchema -Result $result | Should -BeTrue
        $result.coverage.state | Should -BeExactly 'complete'
        $result.coverage.scope.total | Should -Be $Expected
        $result.coverage.scope.inspected | Should -Be $Expected
    }

    It 'turns checksRun and checksPassed of <Title> into unavailable(engine-error) without throwing' -ForEach @(
        @{ Title = '[uint64]::MaxValue'; Value = [uint64]::MaxValue }
        @{ Title = 'a big integer above [long]::MaxValue'; Value = [System.Numerics.BigInteger]::Pow(2, 70) }
        @{ Title = '[double] 1e19'; Value = [double]1e19 }
        @{ Title = '[decimal]::MaxValue'; Value = [decimal]::MaxValue }
        @{ Title = '[double]::MaxValue'; Value = [double]::MaxValue }
        @{ Title = 'not a number'; Value = [double]::NaN }
        @{ Title = 'infinity'; Value = [double]::PositiveInfinity }
        @{ Title = 'a negative number'; Value = -1 }
        @{ Title = 'a boolean'; Value = $true }
        @{ Title = 'a half, which is no count'; Value = [decimal]0.5 }
    ) {
        $legacy = New-LegacyResult -Data @{ checksRun = $Value; checksPassed = $Value }
        $failure = $null
        $result = $null
        try { $result = ConvertTo-ScanEngineResultFromLegacy -LegacyResult $legacy } catch { $failure = $_ }
        $failure | Should -BeNullOrEmpty
        Test-ResultSchema -Result $result | Should -BeTrue
        $result.coverage.state | Should -BeExactly 'unavailable'
        $result.coverage.reason | Should -BeExactly 'engine-error'
    }

    It 'reads itemsProcessed of <Title> without throwing: the result is <State>' -ForEach @(
        @{ Title = '[long]::MaxValue'; Value = [long]::MaxValue; State = 'complete' }
        @{ Title = '[byte] 9'; Value = [byte]9; State = 'complete' }
        @{ Title = '[decimal] 7'; Value = [decimal]7; State = 'complete' }
        @{ Title = '[double] 7'; Value = [double]7; State = 'complete' }
        @{ Title = 'a negative number (checks ran, so the result stands)'; Value = -1; State = 'complete' }
        @{ Title = '[uint64]::MaxValue'; Value = [uint64]::MaxValue; State = 'unavailable' }
        @{ Title = 'a big integer above [long]::MaxValue'; Value = [System.Numerics.BigInteger]::Pow(2, 70); State = 'unavailable' }
        @{ Title = '[double] 1e19'; Value = [double]1e19; State = 'unavailable' }
        @{ Title = '[decimal]::MaxValue'; Value = [decimal]::MaxValue; State = 'unavailable' }
        @{ Title = '[double]::MaxValue'; Value = [double]::MaxValue; State = 'unavailable' }
        @{ Title = 'not a number'; Value = [double]::NaN; State = 'unavailable' }
        @{ Title = 'infinity'; Value = [double]::PositiveInfinity; State = 'unavailable' }
    ) {
        $legacy = New-LegacyResult -Data @{ itemsProcessed = $Value }
        $failure = $null
        $result = $null
        try { $result = ConvertTo-ScanEngineResultFromLegacy -LegacyResult $legacy } catch { $failure = $_ }
        $failure | Should -BeNullOrEmpty
        Test-ResultSchema -Result $result | Should -BeTrue
        $result.coverage.state | Should -BeExactly $State
        if ($State -ceq 'unavailable') { $result.coverage.reason | Should -BeExactly 'engine-error' }
    }

    It 'takes the start back to the first instant for a duration that is exactly the time since then, and keeps it at the end for one millisecond more' {
        $end = [datetime]::new(2026, 10, 26, 10, 0, 0, [System.DateTimeKind]::Utc)
        $limit = [long]($end.Ticks / [timespan]::TicksPerMillisecond)
        $legacy = New-LegacyResult
        $legacy.durationMs = $limit
        $exact = ConvertTo-ScanEngineResultFromLegacy -LegacyResult $legacy
        Test-ResultSchema -Result $exact | Should -BeTrue
        $exact.startedAt | Should -BeExactly '0001-01-01T00:00:00.000Z'
        $legacy.durationMs = $limit + 1
        $over = ConvertTo-ScanEngineResultFromLegacy -LegacyResult $legacy
        $over.startedAt | Should -BeExactly $over.completedAt
    }
}

Describe 'Get-ScanDeadline' {

    It 'is the start plus 15 minutes when the options name no timeout: <Label>' -ForEach @(
        @{ Label = 'an empty dictionary'; Option = @{} }
        @{ Label = 'other options only'; Option = @{ scenario = 'complete'; timeoutSeconds = 3 } }
        @{ Label = 'something that is not a dictionary'; Option = 'timeoutMinutes' }
        @{ Label = 'a list'; Option = @(3) }
    ) {
        $start = [datetime]::new(2026, 10, 26, 10, 0, 0, [System.DateTimeKind]::Utc)
        (Get-ScanDeadline -Start $start -Option $Option) | Should -Be $start.AddMinutes(15)
    }

    It 'is the start plus 15 minutes when there are no options' {
        $start = [datetime]::new(2026, 10, 26, 10, 0, 0, [System.DateTimeKind]::Utc)
        (Get-ScanDeadline -Start $start -Option $null) | Should -Be $start.AddMinutes(15)
    }

    It 'is the start plus options.timeoutMinutes when that is a number above zero: <Label>' -ForEach @(
        @{ Label = 'an integer'; Option = 3; Minutes = 3.0 }
        @{ Label = 'a fraction'; Option = 2.5; Minutes = 2.5 }
        @{ Label = 'a decimal'; Option = [decimal]1.5; Minutes = 1.5 }
        @{ Label = 'a long'; Option = [long]4; Minutes = 4.0 }
        @{ Label = 'a single'; Option = [single]0.5; Minutes = 0.5 }
        @{ Label = 'a byte'; Option = [byte]9; Minutes = 9.0 }
        @{ Label = 'an unsigned long'; Option = [uint64]7; Minutes = 7.0 }
        @{ Label = 'a big integer'; Option = [System.Numerics.BigInteger]8; Minutes = 8.0 }
        @{ Label = 'a large number, which is not capped'; Option = 1000; Minutes = 1000.0 }
    ) {
        $start = [datetime]::new(2026, 10, 26, 10, 0, 0, [System.DateTimeKind]::Utc)
        (Get-ScanDeadline -Start $start -Option @{ timeoutMinutes = $Option }) | Should -Be $start.AddMinutes($Minutes)
    }

    It 'keeps the 15 minutes when options.timeoutMinutes is <Label>' -ForEach @(
        @{ Label = 'zero'; Option = 0 }
        @{ Label = 'a negative number'; Option = -2 }
        @{ Label = 'text'; Option = 'ten' }
        @{ Label = 'a boolean'; Option = $true }
        @{ Label = 'a date, which is what ConvertFrom-Json makes of an ISO text'; Option = [datetime]::new(2026, 10, 26, 0, 0, 0, [System.DateTimeKind]::Utc) }
        @{ Label = 'a time span'; Option = [timespan]::FromMinutes(5) }
        @{ Label = 'a character'; Option = [char]'a' }
        @{ Label = 'not a number'; Option = [double]::NaN }
        @{ Label = 'positive infinity'; Option = [double]::PositiveInfinity }
        @{ Label = 'negative infinity'; Option = [double]::NegativeInfinity }
        @{ Label = 'a big integer that no double holds (it is an infinity to the reader)'; Option = [System.Numerics.BigInteger]::Pow(10, 400) }
        @{ Label = 'a list'; Option = @(3) }
    ) {
        $start = [datetime]::new(2026, 10, 26, 10, 0, 0, [System.DateTimeKind]::Utc)
        (Get-ScanDeadline -Start $start -Option @{ timeoutMinutes = $Option }) | Should -Be $start.AddMinutes(15)
    }

    It 'keeps the 15 minutes when options.timeoutMinutes is null' {
        $start = [datetime]::new(2026, 10, 26, 10, 0, 0, [System.DateTimeKind]::Utc)
        (Get-ScanDeadline -Start $start -Option @{ timeoutMinutes = $null }) | Should -Be $start.AddMinutes(15)
    }

    It 'gives the latest date there is for a number too large for a date, and does not throw' {
        $start = [datetime]::new(2026, 10, 26, 10, 0, 0, [System.DateTimeKind]::Utc)
        $deadline = Get-ScanDeadline -Start $start -Option @{ timeoutMinutes = 1e300 }
        $deadline.Ticks | Should -Be ([datetime]::MaxValue.Ticks)
        $deadline.Kind | Should -Be ([System.DateTimeKind]::Utc)
        (Get-ScanDeadline -Start $start -Option @{ timeoutMinutes = [double]::MaxValue }).Ticks | Should -Be ([datetime]::MaxValue.Ticks)
        (Get-ScanDeadline -Start $start -Option @{ timeoutMinutes = [uint64]::MaxValue }).Ticks | Should -Be ([datetime]::MaxValue.Ticks)
        (Get-ScanDeadline -Start $start -Option @{ timeoutMinutes = [long]::MaxValue }).Ticks | Should -Be ([datetime]::MaxValue.Ticks)
        (Get-ScanDeadline -Start $start -Option @{ timeoutMinutes = [System.Numerics.BigInteger]::Pow(2, 70) }).Ticks | Should -Be ([datetime]::MaxValue.Ticks)
        (Get-ScanDeadline -Start $start -Option @{ timeoutMinutes = [decimal]::MaxValue }).Ticks | Should -Be ([datetime]::MaxValue.Ticks)
    }

    It 'keeps the kind of the start, so a UTC start gives a UTC deadline' {
        $start = [datetime]::new(2026, 10, 26, 10, 0, 0, [System.DateTimeKind]::Utc)
        (Get-ScanDeadline -Start $start -Option @{ timeoutMinutes = 3 }).Kind | Should -Be ([System.DateTimeKind]::Utc)
    }

    It 'does not change the options it was given' {
        $options = @{ timeoutMinutes = 3; scenario = 'complete' }
        $null = Get-ScanDeadline -Start ([datetime]::UtcNow) -Option $options
        (@($options.Keys | Sort-Object) -join ',') | Should -BeExactly 'scenario,timeoutMinutes'
        $options['timeoutMinutes'] | Should -Be 3
    }
}

Describe 'ConvertTo-ScanDouble' {

    It 'is exported, with a help block that says what a number is here' {
        (Get-Module ScanEngine.Common).ExportedFunctions.Keys | Should -Contain 'ConvertTo-ScanDouble'
        $help = Get-Help ConvertTo-ScanDouble
        $help.Synopsis | Should -Not -BeNullOrEmpty
        @($help.Examples.Example) | Should -Not -HaveCount 0
        $help.Description.Text -join ' ' | Should -Match 'big integer'
    }

    It 'reads <Label> as the number it holds' -ForEach @(
        @{ Label = 'a byte'; Value = [byte]7; Expected = 7.0 }
        @{ Label = 'a signed byte'; Value = [sbyte]-7; Expected = -7.0 }
        @{ Label = 'a short'; Value = [int16]300; Expected = 300.0 }
        @{ Label = 'an unsigned short'; Value = [uint16]300; Expected = 300.0 }
        @{ Label = 'an int'; Value = 5; Expected = 5.0 }
        @{ Label = 'an unsigned int'; Value = [uint32]5; Expected = 5.0 }
        @{ Label = 'a long'; Value = [int64]6; Expected = 6.0 }
        @{ Label = 'an unsigned long'; Value = [uint64]6; Expected = 6.0 }
        @{ Label = 'a single'; Value = [single]0.5; Expected = 0.5 }
        @{ Label = 'a double'; Value = 2.5; Expected = 2.5 }
        @{ Label = 'a decimal'; Value = [decimal]1.25; Expected = 1.25 }
        # ConvertFrom-Json makes a big integer of an integer above [long]::MaxValue, and a count in a module result can be any number type.
        @{ Label = 'a big integer'; Value = [System.Numerics.BigInteger]5; Expected = 5.0 }
        @{ Label = 'a big integer above [long]::MaxValue'; Value = [System.Numerics.BigInteger]::Pow(2, 70); Expected = 1180591620717411303424.0 }
        @{ Label = 'a negative big integer'; Value = [System.Numerics.BigInteger]::Negate([System.Numerics.BigInteger]::Pow(2, 70)); Expected = -1180591620717411303424.0 }
        @{ Label = '[uint64]::MaxValue'; Value = [uint64]::MaxValue; Expected = 18446744073709551616.0 }
        @{ Label = '[long]::MaxValue'; Value = [long]::MaxValue; Expected = 9223372036854775808.0 }
        @{ Label = '[decimal]::MaxValue'; Value = [decimal]::MaxValue; Expected = 7.9228162514264338E+28 }
        @{ Label = '[double]::MaxValue'; Value = [double]::MaxValue; Expected = [double]::MaxValue }
    ) {
        $number = ConvertTo-ScanDouble -Value $Value
        $number | Should -BeOfType ([double])
        $number | Should -Be $Expected
    }

    It 'gives nothing for <Label>, which is not a finite number' -ForEach @(
        @{ Label = 'text that looks like a number'; Value = '5' }
        @{ Label = 'a boolean'; Value = $true }
        @{ Label = 'a character'; Value = [char]'a' }
        @{ Label = 'a character whose code is one'; Value = [char]1 }
        @{ Label = 'a date'; Value = [datetime]::new(2026, 10, 26, 0, 0, 0, [System.DateTimeKind]::Utc) }
        @{ Label = 'a time span'; Value = [timespan]::FromMinutes(5) }
        @{ Label = 'a list'; Value = @(1, 2) }
        @{ Label = 'not a number'; Value = [double]::NaN }
        @{ Label = 'positive infinity'; Value = [double]::PositiveInfinity }
        @{ Label = 'negative infinity'; Value = [double]::NegativeInfinity }
        @{ Label = 'a single that is not a number'; Value = [single]::NaN }
        @{ Label = 'a big integer that no double holds (it becomes an infinity)'; Value = [System.Numerics.BigInteger]::Pow(10, 400) }
        @{ Label = 'a negative big integer that no double holds'; Value = [System.Numerics.BigInteger]::Negate([System.Numerics.BigInteger]::Pow(10, 400)) }
    ) {
        $number = ConvertTo-ScanDouble -Value $Value
        $number | Should -BeNullOrEmpty
    }

    It 'gives nothing for null' {
        $number = ConvertTo-ScanDouble -Value $null
        $number | Should -BeNullOrEmpty
    }
}

Describe 'Invoke-ScanAzRest' {

    BeforeEach {
        $state = @{
            Calls      = [System.Collections.Generic.List[object]]::new()
            Violations = [System.Collections.Generic.List[string]]::new()
            ExitCode   = 0
            Output     = @('{"ok":true}')
        }
        # One fake az for the module scope. It is as strict as the real one behind the Windows shim: it knows only the
        # options the wrapper may send, reads each @file while it still exists, and flags an argument that cmd.exe
        # would take as syntax.
        Mock az -ModuleName ScanEngine.Common -MockWith ({
                $arguments = @($args | ForEach-Object { "$_" })
                $files = [ordered]@{}
                foreach ($argument in $arguments) {
                    if ($argument.StartsWith('@')) {
                        if (Test-Path -LiteralPath $argument.Substring(1) -PathType Leaf) { $files[$argument] = [System.IO.File]::ReadAllText($argument.Substring(1)) }
                        else { $state.Violations.Add("the file of $argument does not exist") }
                    }
                    elseif ($argument -match '[&%^|<>()"\r\n]') { $state.Violations.Add('an argument holds a character that cmd.exe reads as syntax') }
                }
                $state.Calls.Add([pscustomobject]@{ Arguments = $arguments; Files = $files })
                $valueOptions = @('--method', '--url', '--resource', '--body', '--headers', '--uri-parameters', '-o')
                if ($arguments.Count -lt 1 -or $arguments[0] -cne 'rest') { $state.Violations.Add('the first argument is not rest') }
                for ($index = 1; $index -lt $arguments.Count; $index++) {
                    $name = $arguments[$index]
                    if ($valueOptions -ccontains $name) {
                        if ($index + 1 -ge $arguments.Count) { $state.Violations.Add("the option $name has no value") }
                        $index++
                    }
                    elseif ($name -cne '--only-show-errors') { $state.Violations.Add("unknown argument $name") }
                }
                if ($arguments -cnotcontains '--only-show-errors') { $state.Violations.Add('--only-show-errors is missing') }
                $outputIndex = [array]::IndexOf($arguments, '-o')
                if ($outputIndex -lt 0 -or $arguments[$outputIndex + 1] -cne 'json') { $state.Violations.Add('-o json is missing') }
                $global:LASTEXITCODE = $state.ExitCode
                $state.Output
            }.GetNewClosure())
    }

    AfterEach {
        $state.Violations | Should -HaveCount 0 -Because 'the fake az rejects what the real one would damage'
        $leftover = @(Get-ChildItem -LiteralPath $script:TempFolder -Force)
        foreach ($item in $leftover) { Remove-Item -LiteralPath $item.FullName -Force }
        $leftover | Should -HaveCount 0 -Because 'the wrapper removes its temporary files in a finally block'
    }

    It 'reaches the mocked az exactly once (proof that no real az can run in this suite)' {
        $null = Invoke-ScanAzRest -Context (New-TestContext) -Uri '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-test?api-version=2021-04-01'
        Should -Invoke az -ModuleName ScanEngine.Common -Exactly 1 -Scope It
        $state.Calls | Should -HaveCount 1
    }

    It 'calls az rest --method get --url with the uri, --only-show-errors and -o json and nothing more for a plain read' {
        $uri = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-test?api-version=2021-04-01'
        $null = Invoke-ScanAzRest -Context (New-TestContext) -Uri $uri
        ($state.Calls[0].Arguments -join ' ') | Should -BeExactly "rest --method get --url $uri --only-show-errors -o json"
        $state.Calls[0].Files.Count | Should -Be 0
    }

    It 'sends the lowercase verb for <Method>' -ForEach $script:MethodCases {
        $null = Invoke-ScanAzRest -Context (New-TestContext) -Uri '/x?api-version=1' -Method $Method
        $state.Calls[0].Arguments[1] | Should -BeExactly '--method'
        $state.Calls[0].Arguments[2] | Should -BeExactly $Verb
    }

    It 'defaults the method to GET' {
        $null = Invoke-ScanAzRest -Context (New-TestContext) -Uri '/x?api-version=1'
        $state.Calls[0].Arguments[2] | Should -BeExactly 'get'
    }

    It 'allows <Method> <Uri> in a plan preflight' -ForEach @(
        @{ Method = 'GET'; Uri = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-test?api-version=2021-04-01' }
        @{ Method = 'POST'; Uri = 'https://management.azure.com/providers/Microsoft.ResourceGraph/resources?api-version=2022-10-01' }
        @{ Method = 'POST'; Uri = 'https://api.loganalytics.io/v1/workspaces/00000000-0000-0000-0000-000000000001/query' }
        @{ Method = 'POST'; Uri = '/subscriptions/00000000-0000-0000-0000-000000000000/providers/Microsoft.DataProtection/backupVaults/vault/backupInstances/item/findRestorableTimeRanges?api-version=2025-01-01' }
    ) {
        $null = Invoke-ScanAzRest -Context (New-TestContext -PreflightMode plan) -Uri $Uri -Method $Method -Body @{ query = 'probe' }
        $state.Calls | Should -HaveCount 1
        $state.Calls[0].Arguments[2] | Should -BeExactly $Method.ToLowerInvariant()
    }

    It 'refuses <Method> <Uri> in a plan preflight before it makes a temp file or starts az' -ForEach @(
        @{ Method = 'POST'; Uri = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-test/providers/Microsoft.Compute/virtualMachines/vm-test/runCommand?api-version=2024-07-01' }
        @{ Method = 'POST'; Uri = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-test/providers/Microsoft.Storage/storageAccounts/st-test/listKeys?api-version=2023-05-01' }
        @{ Method = 'PUT'; Uri = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-test/providers/Microsoft.Storage/storageAccounts/st-test?api-version=2023-05-01' }
        @{ Method = 'PATCH'; Uri = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-test?api-version=2021-04-01' }
        @{ Method = 'DELETE'; Uri = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-test?api-version=2021-04-01' }
    ) {
        $failure = Get-Failure { Invoke-ScanAzRest -Context (New-TestContext -PreflightMode plan) -Uri $Uri -Method $Method -Body @{ probe = $true } }
        $failure.FullyQualifiedErrorId | Should -BeExactly 'ScanAzRestRefused'
        $failure.Exception.Message | Should -BeExactly "A plan preflight cannot send a non-read request with -Method $Method."
        $failure.Exception.Message | Should -Not -Match ([regex]::Escape($Uri))
        $state.Calls | Should -HaveCount 0
    }

    It 'keeps the full verb set when a run has no plan marker' {
        $null = Invoke-ScanAzRest -Context (New-TestContext) -Uri '/x?api-version=1' -Method POST -Body @{ probe = $true }
        $state.Calls | Should -HaveCount 1
        $state.Calls[0].Arguments[2] | Should -BeExactly 'post'
    }

    It 'refuses a method that is not one of the five, with a soft hyphen too' {
        { Invoke-ScanAzRest -Context (New-TestContext) -Uri '/x' -Method 'get' } | Should -Throw
        { Invoke-ScanAzRest -Context (New-TestContext) -Uri '/x' -Method 'HEAD' } | Should -Throw
        $failure = Get-Failure { Invoke-ScanAzRest -Context (New-TestContext) -Uri '/x' -Method ('GET' + [char]0xAD) }
        $failure | Should -Not -BeNullOrEmpty
        $failure.FullyQualifiedErrorId | Should -BeExactly 'ScanAzRestRefused'
        $state.Calls | Should -HaveCount 0
    }

    It 'passes the body as a one-line JSON file (ConvertTo-Json -Depth 20 -Compress) and removes the file' {
        $body = @{ properties = @{ name = 'a'; items = @(1, 2, 3); nested = @{ deep = @{ deeper = 'x' } } } }
        $null = Invoke-ScanAzRest -Context (New-TestContext) -Uri '/x?api-version=1' -Method PUT -Body $body
        $argumentList = $state.Calls[0].Arguments
        $bodyIndex = [array]::IndexOf($argumentList, '--body')
        $bodyIndex | Should -BeGreaterThan 0
        $reference = $argumentList[$bodyIndex + 1]
        $reference.StartsWith('@') | Should -BeTrue
        $text = $state.Calls[0].Files[$reference]
        $text | Should -BeExactly (ConvertTo-Json -InputObject $body -Depth 20 -Compress)
        $text | Should -Not -Match '[\r\n]'
        Test-Path -LiteralPath $reference.Substring(1) | Should -BeFalse
    }

    It 'serializes a body nested deeper than the default depth' {
        $deep = @{ l1 = @{ l2 = @{ l3 = @{ l4 = @{ l5 = @{ l6 = @{ l7 = 'bottom' } } } } } } }
        $null = Invoke-ScanAzRest -Context (New-TestContext) -Uri '/x?api-version=1' -Method POST -Body $deep
        ($state.Calls[0].Files.Values | Select-Object -First 1) | Should -Match 'bottom'
    }

    It 'passes headers as a JSON file that keeps the double quotes of an ETag, and removes the file' {
        $null = Invoke-ScanAzRest -Context (New-TestContext) -Uri '/x?api-version=1' -Method PUT -Body @{ a = 1 } -Headers @{ 'If-Match' = '"0x8DB1"' }
        $argumentList = $state.Calls[0].Arguments
        $headersIndex = [array]::IndexOf($argumentList, '--headers')
        $headersIndex | Should -BeGreaterThan 0
        $reference = $argumentList[$headersIndex + 1]
        $text = $state.Calls[0].Files[$reference]
        $text | Should -Not -Match '[\r\n]'
        $text | Should -Match '\\"0x8DB1\\"' -Because 'the ETag keeps its double quotes inside the file'
        ($text | ConvertFrom-Json).'If-Match' | Should -BeExactly '"0x8DB1"'
        ($argumentList -join ' ') | Should -Not -Match '0x8DB1' -Because 'a header value never travels as an argument'
    }

    It 'passes query parameters as a JSON file under --uri-parameters' {
        $null = Invoke-ScanAzRest -Context (New-TestContext) -Uri '/x?api-version=1' -UriParameter @{ '$filter' = "name eq 'a'" }
        $argumentList = $state.Calls[0].Arguments
        $index = [array]::IndexOf($argumentList, '--uri-parameters')
        $index | Should -BeGreaterThan 0
        $text = $state.Calls[0].Files[$argumentList[$index + 1]]
        $text | Should -Not -Match '[\r\n]'
        ($text | ConvertFrom-Json).'$filter' | Should -BeExactly "name eq 'a'"
        ($argumentList -join ' ') | Should -Not -Match 'filter' -Because 'a query parameter never travels as an argument'
    }

    It 'adds --resource right after the url when -Resource is given' {
        $null = Invoke-ScanAzRest -Context (New-TestContext) -Uri 'https://api.loganalytics.io/v1/workspaces/w/query' -Method POST -Body @{ query = 'T | take 1' } -Resource 'https://api.loganalytics.io'
        $argumentList = $state.Calls[0].Arguments
        $argumentList[3] | Should -BeExactly '--url'
        $argumentList[5] | Should -BeExactly '--resource'
        $argumentList[6] | Should -BeExactly 'https://api.loganalytics.io'
    }

    It 'sends an empty headers or parameter table as no option at all' {
        $null = Invoke-ScanAzRest -Context (New-TestContext) -Uri '/x?api-version=1' -Headers @{} -UriParameter @{}
        $state.Calls[0].Arguments | Should -Not -Contain '--headers'
        $state.Calls[0].Arguments | Should -Not -Contain '--uri-parameters'
    }

    It 'returns the parsed JSON body' {
        $state.Output = @('{"value":[{"name":"a"},{"name":"b"}],"nextLink":null}')
        $body = Invoke-ScanAzRest -Context (New-TestContext) -Uri '/x?api-version=1'
        @($body.value) | Should -HaveCount 2
        $body.value[1].name | Should -BeExactly 'b'
    }

    It 'joins output that az prints over several lines' {
        $state.Output = @('{', '  "a": 1,', '  "b": [1, 2]', '}')
        (Invoke-ScanAzRest -Context (New-TestContext) -Uri '/x?api-version=1').a | Should -Be 1
    }

    It 'returns $null for an empty body or white space' -ForEach @(
        @{ Lines = @() }
        @{ Lines = @('') }
        @{ Lines = @('   ', '') }
    ) {
        $state.Output = $Lines
        Invoke-ScanAzRest -Context (New-TestContext) -Uri '/x?api-version=1' | Should -BeNullOrEmpty
    }

    It 'does not read the error stream of az as part of the body' {
        $state.Output = @('{"a":1}', [System.Management.Automation.ErrorRecord]::new([System.Exception]::new('a warning on stderr'), 'Warn', [System.Management.Automation.ErrorCategory]::NotSpecified, $null))
        (Invoke-ScanAzRest -Context (New-TestContext) -Uri '/x?api-version=1').a | Should -Be 1
    }

    It 'raises ScanAzRestFailed with exit code 0 and a fixed message for output that is not JSON' {
        $state.Output = @('this is SERVICE-ANSWER-TEXT, not json')
        $failure = Get-Failure { Invoke-ScanAzRest -Context (New-TestContext) -Uri '/x?api-version=1' }
        $failure | Should -Not -BeNullOrEmpty
        $failure.FullyQualifiedErrorId | Should -BeExactly 'ScanAzRestFailed'
        $failure.Exception.GetType().Name | Should -BeExactly 'ScanAzRestFailed'
        $failure.Exception.ExitCode | Should -Be 0
        $failure.Exception.Message | Should -BeExactly 'az rest returned output that is not JSON.'
    }

    It 'maps a non-zero exit with <Title> to a typed error with the right members and a fixed message' -ForEach $script:FailureCases {
        $state.ExitCode = 3
        $state.Output = $Text
        $failure = Get-Failure { Invoke-ScanAzRest -Context (New-TestContext) -Uri '/subscriptions/00000000-0000-0000-0000-000000000000/x?api-version=1' }
        $failure | Should -Not -BeNullOrEmpty
        $failure.FullyQualifiedErrorId | Should -BeExactly 'ScanAzRestFailed'
        $failure.Exception.ExitCode | Should -Be 3
        $failure.Exception.StatusCode | Should -Be $Status
        $failure.Exception.ServiceErrorCode | Should -Be $Service
        (@($failure.Exception.InnerErrorCodes) -join '|') | Should -BeExactly ($Inner -join '|')
        $statusText = if ($null -ne $Status) { [string]$Status } else { 'unknown' }
        $serviceText = if ($null -ne $Service) { $Service } else { 'none' }
        $failure.Exception.Message | Should -BeExactly "az rest GET failed: exit code 3, status $statusText, service code $serviceText."
        $failure.Exception.Message | Should -Not -Match 'SERVICE-ANSWER-TEXT'
        $failure.Exception.Message | Should -Not -Match '00000000'
    }

    It 'reads the reason phrase <Phrase> as the status <Status>' -ForEach $script:PhraseCases {
        $state.ExitCode = 3
        $state.Output = @("ERROR: $Phrase")
        $failure = Get-Failure { Invoke-ScanAzRest -Context (New-TestContext) -Uri '/x?api-version=1' }
        $failure | Should -Not -BeNullOrEmpty
        $failure.Exception.StatusCode | Should -Be $Status
        $failure.Exception.Message | Should -BeExactly "az rest GET failed: exit code 3, status $Status, service code none."
    }

    It 'has a case for each reason phrase that the module reads, and for no other' -ForEach @(@{ Phrases = @($script:PhraseCases | ForEach-Object { $_.Phrase }) }) {
        $module = @(& (Get-Module ScanEngine.Common) { $script:HttpPhrases.Keys })
        ((@($module) | Sort-Object) -join '|') | Should -BeExactly ((@($Phrases) | Sort-Object) -join '|')
    }

    It 'reads the exit code from az, not from the text' {
        $state.ExitCode = 1
        $state.Output = @('{"looks":"fine"}')
        $failure = Get-Failure { Invoke-ScanAzRest -Context (New-TestContext) -Uri '/x?api-version=1' }
        $failure.FullyQualifiedErrorId | Should -BeExactly 'ScanAzRestFailed'
        $failure.Exception.ExitCode | Should -Be 1
    }

    It 'removes the temporary files also when az fails' {
        $state.ExitCode = 1
        $state.Output = @('ERROR: 500 Internal Server Error')
        $failure = Get-Failure { Invoke-ScanAzRest -Context (New-TestContext) -Uri '/x?api-version=1' -Method PUT -Body @{ a = 1 } -Headers @{ h = 'v' } -UriParameter @{ p = 'q' } }
        $failure.FullyQualifiedErrorId | Should -BeExactly 'ScanAzRestFailed'
        $state.Calls | Should -HaveCount 1
        $state.Calls[0].Files.Count | Should -Be 3
    }

    It 'stops at the deadline before az starts: ScanDeadlineExceeded with a fixed message, nothing sent' {
        $context = New-TestContext -DeadlineUtc ([datetime]::UtcNow.AddSeconds(-5))
        $failure = Get-Failure { Invoke-ScanAzRest -Context $context -Uri '/x?api-version=1' }
        $failure | Should -Not -BeNullOrEmpty
        $failure.FullyQualifiedErrorId | Should -BeExactly 'ScanDeadlineExceeded'
        $failure.Exception.GetType().Name | Should -BeExactly 'ScanDeadlineExceeded'
        $failure.Exception.Message | Should -BeExactly 'The module deadline passed before the request was sent.'
        Should -Invoke az -ModuleName ScanEngine.Common -Times 0 -Exactly -Scope It
    }

    It 'treats a deadline equal to now as passed' {
        $context = New-TestContext -DeadlineUtc ([datetime]::UtcNow)
        (Get-Failure { Invoke-ScanAzRest -Context $context -Uri '/x?api-version=1' }).FullyQualifiedErrorId | Should -BeExactly 'ScanDeadlineExceeded'
    }

    It 'reads a deadline given as a local time' {
        $past = [datetime]::UtcNow.AddMinutes(-1).ToLocalTime()
        (Get-Failure { Invoke-ScanAzRest -Context (New-TestContext -DeadlineUtc $past) -Uri '/x?api-version=1' }).FullyQualifiedErrorId | Should -BeExactly 'ScanDeadlineExceeded'
        $future = [datetime]::UtcNow.AddMinutes(5).ToLocalTime()
        $null = Invoke-ScanAzRest -Context (New-TestContext -DeadlineUtc $future) -Uri '/x?api-version=1'
        $state.Calls | Should -HaveCount 1
    }

    It 'calls az when the deadline is in the future and when the context has no deadline at all' {
        $null = Invoke-ScanAzRest -Context (New-TestContext -DeadlineUtc ([datetime]::UtcNow.AddMinutes(5))) -Uri '/x?api-version=1'
        $null = Invoke-ScanAzRest -Context (New-TestContext) -Uri '/x?api-version=1'
        $state.Calls | Should -HaveCount 2
    }

    It 'refuses -Uri that holds a <Name> before az starts, and the message never holds the value' -ForEach $script:UnsafeCharacterCases {
        $uri = "https://example.invalid/path$([char]$Code)CANARY-VALUE?api-version=1"
        $failure = Get-Failure { Invoke-ScanAzRest -Context (New-TestContext) -Uri $uri }
        $failure | Should -Not -BeNullOrEmpty
        $failure.FullyQualifiedErrorId | Should -BeExactly 'ScanAzRestRefused'
        $failure.Exception.GetType().Name | Should -BeExactly 'ScanAzRestRefused'
        $failure.Exception.Message | Should -BeExactly 'The parameter -Uri cannot be passed to az safely.'
        $failure.Exception.Message | Should -Not -Match 'CANARY'
        Should -Invoke az -ModuleName ScanEngine.Common -Times 0 -Exactly -Scope It
    }

    It 'refuses -Resource that holds a <Name>' -ForEach $script:UnsafeCharacterCases {
        $failure = Get-Failure { Invoke-ScanAzRest -Context (New-TestContext) -Uri '/x?api-version=1' -Resource "https://example.invalid$([char]$Code)CANARY" }
        $failure | Should -Not -BeNullOrEmpty
        $failure.FullyQualifiedErrorId | Should -BeExactly 'ScanAzRestRefused'
        $failure.Exception.Message | Should -BeExactly 'The parameter -Resource cannot be passed to az safely.'
        Should -Invoke az -ModuleName ScanEngine.Common -Times 0 -Exactly -Scope It
    }

    It 'refuses a string -Body and names the parameter only' {
        $failure = Get-Failure { Invoke-ScanAzRest -Context (New-TestContext) -Uri '/x?api-version=1' -Method PUT -Body '{"secret":"CANARY"}' }
        $failure | Should -Not -BeNullOrEmpty
        $failure.FullyQualifiedErrorId | Should -BeExactly 'ScanAzRestRefused'
        $failure.Exception.Message | Should -BeExactly 'The parameter -Body cannot be passed to az safely.'
        Should -Invoke az -ModuleName ScanEngine.Common -Times 0 -Exactly -Scope It
    }

    It 'refuses a header whose <Part> holds a line break' -ForEach @(
        @{ Part = 'value'; Headers = @{ 'If-Match' = "a`nb" } }
        @{ Part = 'value (carriage return)'; Headers = @{ 'If-Match' = "a`rb" } }
        @{ Part = 'name'; Headers = @{ "If-`nMatch" = 'a' } }
    ) {
        $failure = Get-Failure { Invoke-ScanAzRest -Context (New-TestContext) -Uri '/x?api-version=1' -Headers $Headers }
        $failure | Should -Not -BeNullOrEmpty
        $failure.FullyQualifiedErrorId | Should -BeExactly 'ScanAzRestRefused'
        $failure.Exception.Message | Should -BeExactly 'The parameter -Headers cannot be passed to az safely.'
        Should -Invoke az -ModuleName ScanEngine.Common -Times 0 -Exactly -Scope It
    }

    It 'accepts the ordinary characters of an Azure URL, an api-version query and a quoted ETag header value' {
        $uri = "https://management.azure.com/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-a_b.c/providers/Microsoft.Storage/storageAccounts/stacct1?api-version=2023-05-01"
        $null = Invoke-ScanAzRest -Context (New-TestContext) -Uri $uri -Headers @{ 'If-Match' = '"etag"' }
        $state.Calls | Should -HaveCount 1
    }

    It 'passes a query other than api-version, a verb that changes data and a host that is not Azure to az, as its help says' {
        $uri = 'https://example.invalid/anything?$filter=x'
        $null = Invoke-ScanAzRest -Context (New-TestContext) -Uri $uri -Method DELETE
        $state.Calls | Should -HaveCount 1
        ($state.Calls[0].Arguments -join ' ') | Should -BeExactly "rest --method delete --url $uri --only-show-errors -o json"
    }

    It 'checks the deadline before it checks the arguments' {
        $context = New-TestContext -DeadlineUtc ([datetime]::UtcNow.AddSeconds(-1))
        (Get-Failure { Invoke-ScanAzRest -Context $context -Uri 'https://example.invalid/a&b' }).FullyQualifiedErrorId | Should -BeExactly 'ScanDeadlineExceeded'
    }

    It 'has no switch that skips the deadline' {
        $parameters = @((Get-Command Invoke-ScanAzRest).Parameters.Keys)
        ($parameters | Where-Object { $_ -match 'Deadline|Force|Bypass|NoDeadline|Ignore' }) | Should -BeNullOrEmpty
    }

    It 'lets a cleanup run after the deadline through Get-ScanCleanupContext' {
        $expired = New-TestContext -DeadlineUtc ([datetime]::UtcNow.AddSeconds(-30))
        (Get-Failure { Invoke-ScanAzRest -Context $expired -Uri '/x?api-version=1' }).FullyQualifiedErrorId | Should -BeExactly 'ScanDeadlineExceeded'
        $cleanup = Get-ScanCleanupContext -Context $expired -BudgetSeconds 60
        $null = Invoke-ScanAzRest -Context $cleanup -Uri '/x?api-version=1' -Method DELETE
        $state.Calls | Should -HaveCount 1
        $state.Calls[0].Arguments[2] | Should -BeExactly 'delete'
    }
}

Describe 'Invoke-ScanAzRest: what its help says the wrapper enforces and what it leaves to the core-security group' {

    BeforeAll {
        $script:WrapperHelp = ((Get-Help -Name Invoke-ScanAzRest -Full).description | Out-String) -replace '\s+', ' '
        $script:UriHelp = ((Get-Help -Name Invoke-ScanAzRest -Parameter Uri).description | Out-String) -replace '\s+', ' '
        $script:ModuleHeader = (Get-Content -LiteralPath $script:ModulePath -Raw) -replace '\s+', ' '
    }

    It 'says what is enforced: the deadline, the five verbs, the characters of -Uri and -Resource, a header line break and a string body' {
        $script:WrapperHelp | Should -Match 'What the wrapper enforces: the deadline, exactly one of the five verbs, none of & % \^ \| < > \( \) " or a line break in -Uri and -Resource, no line break in a header and a body that is not a string'
    }

    It 'says that -Uri holds one query parameter at most and that nothing checks it to be api-version' {
        $script:WrapperHelp | Should -Match 'Because & is refused, -Uri holds one query parameter at most, but nothing checks that it is api-version \(\?\$filter=x passes\); other query parameters go in -UriParameter'
    }

    It 'says that a plan context allows GET and the three read-query POST shapes and refuses every other request' {
        $script:WrapperHelp | Should -Match 'A plan preflight is the caller that sets Context\.PreflightMode to plan\. For that caller, GET and the three known read-query POST shapes are allowed'
        $script:WrapperHelp | Should -Match 'Every other verb and path is refused before a body file is made or az starts'
        $script:WrapperHelp | Should -Match 'The real orchestrator leaves PreflightMode absent'
    }

    It 'says that the host, the path and the verb are not limited outside a plan context' {
        $script:WrapperHelp | Should -Match 'What it does not enforce outside a plan context: the host and the path of -Uri, and the verb beyond the list, so PUT, PATCH and DELETE are allowed and so is any host that az rest accepts'
    }

    It 'says that never changing restored data and the declared egress are design rules that nothing checks yet' {
        $script:WrapperHelp | Should -Match 'That a scan module never changes restored data and that it reaches only the hosts its descriptor declares in egress are design rules, and the run side does not check them yet'
    }

    It 'says that -WhatIf is not looked at and that a call with -Body, -Headers or -UriParameter fails under it' {
        $script:WrapperHelp | Should -Match '-WhatIf is not looked at either: the cmdlets that the wrapper calls inherit it, so under -WhatIf a call with -Body, -Headers or -UriParameter fails, because New-TemporaryFile then makes no file'
    }

    It 'names the core-security group as the place where all of it is revisited' {
        $script:WrapperHelp | Should -Match 'the core-security group, which builds the first modules that call Azure, revisits all of this'
    }

    It 'says in the help of -Uri that the shim characters and the plan read policy are checked, and no longer that it carries at most ?api-version' {
        $script:UriHelp | Should -Match 'It must not hold & % \^ \| < > \( \) " or a line break, the characters that the Windows az\.cmd shim damages\. A plan context also checks the path to the allow-list of read operations'
        $script:UriHelp | Should -Match 'a URI holds one query parameter at most, and it is not checked to be \?api-version=<value>'
        $script:UriHelp | Should -Match 'Other query parameters go in -UriParameter'
        $script:UriHelp | Should -Not -Match 'with at most \?api-version'
    }

    It 'no longer says in the module help that -Uri carries at most ?api-version' {
        $script:ModuleHeader | Should -Not -Match 'and -Uri carries at most \?api-version'
        $script:ModuleHeader | Should -Match 'A plan preflight context also applies a read-request policy: GET and the known query POST endpoints are allowed, and every other request is refused before az starts'
    }
}

Describe 'Get-ScanCleanupContext' {

    It 'returns a copy with a fresh deadline of now plus the budget and leaves the original alone' {
        $original = New-TestContext -DeadlineUtc ([datetime]::new(2020, 1, 1, 0, 0, 0, [System.DateTimeKind]::Utc))
        $before = [datetime]::UtcNow
        $copy = Get-ScanCleanupContext -Context $original -BudgetSeconds 120
        $after = [datetime]::UtcNow
        $copy.DeadlineUtc | Should -BeGreaterOrEqual $before.AddSeconds(120)
        $copy.DeadlineUtc | Should -BeLessOrEqual $after.AddSeconds(120)
        $original.DeadlineUtc | Should -Be ([datetime]::new(2020, 1, 1, 0, 0, 0, [System.DateTimeKind]::Utc))
        [object]::ReferenceEquals($copy, $original) | Should -BeFalse
    }

    It 'defaults the budget to 600 seconds' {
        $before = [datetime]::UtcNow
        $copy = Get-ScanCleanupContext -Context (New-TestContext)
        $copy.DeadlineUtc | Should -BeGreaterOrEqual $before.AddSeconds(600)
        $copy.DeadlineUtc | Should -BeLessOrEqual ([datetime]::UtcNow.AddSeconds(600))
    }

    It 'keeps every other member and adds a deadline when the original has none' {
        $original = New-TestContext
        $original.PSObject.Properties.Name | Should -Not -Contain 'DeadlineUtc'
        $copy = Get-ScanCleanupContext -Context $original -BudgetSeconds 10
        foreach ($name in @('RunId', 'CellType', 'Region', 'ArtifactsDir')) { $copy.$name | Should -BeExactly $original.$name }
        $copy.PSObject.Properties.Name | Should -Contain 'DeadlineUtc'
        $original.PSObject.Properties.Name | Should -Not -Contain 'DeadlineUtc'
    }

    It 'holds the budget to 1 to 3600 seconds' {
        { Get-ScanCleanupContext -Context (New-TestContext) -BudgetSeconds 0 } | Should -Throw
        { Get-ScanCleanupContext -Context (New-TestContext) -BudgetSeconds 3601 } | Should -Throw
        { Get-ScanCleanupContext -Context (New-TestContext) -BudgetSeconds 1 } | Should -Not -Throw
        { Get-ScanCleanupContext -Context (New-TestContext) -BudgetSeconds 3600 } | Should -Not -Throw
    }

    It 'is not a way to extend a context by mutation: changing the copy does not change the original' {
        $original = New-TestContext -DeadlineUtc ([datetime]::UtcNow.AddSeconds(5))
        $copy = Get-ScanCleanupContext -Context $original -BudgetSeconds 600
        $copy.RunId = 'changed'
        $original.RunId | Should -BeExactly 'run-test'
    }
}

Describe 'ScanEngine.Common.psm1: repository rules' {

    BeforeAll {
        $script:Text = Get-Content -LiteralPath $script:ModulePath -Raw
    }

    It 'is ASCII only' {
        [regex]::IsMatch($script:Text, '[^\x00-\x7F]') | Should -BeFalse
    }

    It 'sets strict mode and the Stop error preference' {
        $script:Text | Should -Match 'Set-StrictMode -Version Latest'
        $script:Text | Should -Match "\`$ErrorActionPreference = 'Stop'"
    }

    It 'has no empty catch block' {
        [regex]::IsMatch($script:Text, 'catch\s*(\[[^\]]+\]\s*)?\{\s*\}') | Should -BeFalse
    }

    It 'has no Write-Host' {
        $script:Text | Should -Not -Match 'Write-Host'
    }

    It 'calls Azure only through az and never through an HTTP cmdlet or a shell-out' {
        $script:Text | Should -Not -Match 'Invoke-RestMethod|Invoke-WebRequest|Get-AzResource|Invoke-Expression|Start-Process|Start-Job|Start-ThreadJob|\bcurl\b|\bwget\b'
    }

    It 'holds no GUID literal other than the all-zero one (the pinned 7E gate scans every script)' {
        $guidMatches = [regex]::Matches($script:Text, '[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}')
        foreach ($guid in $guidMatches) { $guid.Value | Should -BeExactly '00000000-0000-0000-0000-000000000000' }
    }

    It 'has comment-based help with a synopsis and an example on each exported function' {
        foreach ($name in (Get-Module ScanEngine.Common).ExportedFunctions.Keys) {
            $help = Get-Help $name
            $help.Synopsis | Should -Not -BeNullOrEmpty -Because "$name needs a synopsis"
            @($help.Examples.Example) | Should -Not -HaveCount 0 -Because "$name needs an example"
        }
    }
}
