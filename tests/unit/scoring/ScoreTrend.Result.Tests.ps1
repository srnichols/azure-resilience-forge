#Requires -Version 7.4
#Requires -Modules Pester

<#
.SYNOPSIS
    The run of the module score-trend, second half: the answers, the findings, the failures that are a result and the result that Invoke-ScoreTrend returns.

.DESCRIPTION
    Every case runs the real Invoke-ScoreTrend and Get-ScoreTrend with only the door (Invoke-ScanLogQuery in the scope of the module ScoreTrend), the Azure wrapper (a mock that throws, because the module owns no Azure
    code) and the clock mocked. No live read of the table exists, so every row is derived (New-TelemetryTrendRow, the history of New-TelemetryTrendGolden). A row of no kind is a complete result that says so; a worsening
    series is one low finding of the category recovery; a 403 is unavailable(role) and one info finding that names the built-in role; TableNotFound is unavailable(customer-config); the deadline is
    unavailable(timeout); a partial answer is unavailable(engine-error); any other failure goes up. The query, the CELL id, the options and -Preflight are in ScoreTrend.Module.Tests.ps1.
#>

BeforeDiscovery {
    $script:PassedFailure = @(
        @{ Case = 'the typed TableNotFound'; Kind = 'table'; Status = 0; Reason = 'customer-config'; Count = 0 }
        @{ Case = 'a 403'; Kind = 'status'; Status = 403; Reason = 'role'; Count = 1 }
        @{ Case = 'the deadline'; Kind = 'deadline'; Status = 0; Reason = 'timeout'; Count = 0 }
        @{ Case = 'the refusal of the workspace id (an ArgumentException of the parameter Context)'; Kind = 'workspace'; Status = 0; Reason = 'customer-config'; Count = 0 }
    )
    $script:ThrownFailure = @(
        @{ Case = 'a 400'; Kind = 'status'; Status = 400 }
        @{ Case = 'a 401'; Kind = 'status'; Status = 401 }
        @{ Case = 'a 404'; Kind = 'status'; Status = 404 }
        @{ Case = 'a 429'; Kind = 'status'; Status = 429 }
        @{ Case = 'a 500'; Kind = 'status'; Status = 500 }
        @{ Case = 'a plain error text'; Kind = 'text'; Status = 0 }
        @{ Case = 'an ArgumentException of another parameter'; Kind = 'other-argument'; Status = 0 }
        @{ Case = 'a TableNotFound id in another letter case'; Kind = 'other-case'; Status = 0 }
        @{ Case = 'an invalid operation with no id'; Kind = 'invalid'; Status = 0 }
    )
    $script:Label = @(
        @{ Case = 'a plain word'; Label = 'web'; Subject = 'the workload web' }
        @{ Case = 'a name with a dot, a space, an underscore and a hyphen'; Label = 'app db.v2_x-1'; Subject = 'the workload app db.v2_x-1' }
        @{ Case = 'the word drill'; Label = 'drill'; Subject = 'the drill' }
        @{ Case = 'a label of 64 characters'; Label = ('a' * 64); Subject = ('the workload ' + ('a' * 64)) }
        @{ Case = 'a label of 65 characters'; Label = ('a' * 65); Subject = 'the workload of series <n>' }
        @{ Case = 'a label with an accented letter'; Label = ('caf' + [string][char]0x00E9); Subject = 'the workload of series <n>' }
        @{ Case = 'a label with an equals sign'; Label = 'a=b'; Subject = 'the workload of series <n>' }
        @{ Case = 'a label that starts with a space'; Label = ' web'; Subject = 'the workload of series <n>' }
        @{ Case = 'a label that holds the start of a signed token'; Label = 'eyJhbGciOiJ.eyJzdWIiOiJ.c2ln'; Subject = 'the workload of series <n>' }
    )
}

BeforeAll {
    . (Join-Path $PSScriptRoot 'TelemetryTrendTestSupport.ps1')
    $script:Import = Import-TelemetryTrendModule -Orchestrator
    $script:Clock = [datetime]::new(2026, 11, 14, 12, 0, 0, [System.DateTimeKind]::Utc)
    $script:Dir = Join-Path $TestDrive 'trend-artifacts'

    function Initialize-RunDoor {
        # The door, the Azure wrapper and the clock are the only mocks. The door records its calls and answers $script:Answer, or throws $script:Failure; the clock answers $script:Clock, or the next of $script:Tick.
        $script:Calls = [System.Collections.Generic.List[object]]::new()
        $script:Answer = [pscustomobject]@{ Rows = [object[]]@(); Partial = $false }
        $script:Failure = $null
        $script:Tick = [System.Collections.Generic.Queue[datetime]]::new()
        Mock Invoke-ScanLogQuery -ModuleName ScoreTrend {
            $script:Calls.Add([pscustomobject]@{ Query = $Query; Timespan = $Timespan; TableName = $TableName })
            if ($null -ne $script:Failure) { throw $script:Failure }
            $script:Answer
        }
        Mock Invoke-ScanAzRest -ModuleName ScoreTrend { throw 'the module must not call Azure by itself' }
        Mock Get-TrendNow -ModuleName ScoreTrend { if ($script:Tick.Count -gt 0) { $script:Tick.Dequeue() } else { $script:Clock } }
    }

    function Invoke-RunOnce {
        param([hashtable]$Option = @{}, [hashtable]$ContextArgument = @{}, [switch]$Preflight)

        Invoke-TelemetryTrendRun -ArtifactsDir $script:Dir -Option $Option -ContextArgument $ContextArgument -Preflight:$Preflight
    }

    function Get-RunFinding {
        param([Parameter(Mandatory)][object]$Result, [Parameter(Mandatory)][string]$Id)

        @($Result.findings | Where-Object { $_.id -ceq $Id })
    }

    function Set-RunAnswer {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
        param([Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Row, [switch]$Partial)

        $script:Answer = [pscustomobject]@{ Rows = [object[]]$Row; Partial = [bool]$Partial }
    }
}

AfterAll {
    Remove-TelemetryTrendModule -State $script:Import
}

Describe 'Invoke-ScoreTrend: no row, and the history of the golden drills' {
    BeforeEach { Initialize-RunDoor }

    It 'is complete with the scope of no series and one info finding when the query gives no row at all: no telemetry row exists yet' -ForEach @(@{ Case = 'an empty list'; Kind = 'list' }, @{ Case = 'null'; Kind = 'nothing' }) {
        $script:Answer = [pscustomobject]@{ Rows = $(if ($Kind -ceq 'list') { [object[]]@() } else { $null }); Partial = $false }
        $result = Invoke-RunOnce
        $result.coverage.state | Should -BeExactly 'complete'
        $result.coverage.fraction | Should -Be 1
        ($result.coverage.scope | ConvertTo-Json -Compress) | Should -BeExactly '{"unit":"series","total":0,"inspected":0,"skipped":0,"timedOut":0,"failed":0}'
        @($result.findings) | Should -HaveCount 1
        $result.findings[0].id | Should -BeExactly 'score-trend-no-telemetry'
        $result.findings[0].severity | Should -BeExactly 'info'
        $result.findings[0].category | Should -BeExactly 'recovery'
        $result.findings[0].title | Should -BeExactly 'No telemetry row with a score version exists yet for this CELL, so there is no trend to report.'
        ($result.findings[0].PSObject.Properties.Name -join ',') | Should -BeExactly 'id,severity,category,title'
        @($result.measurements) | Should -HaveCount 0
        Should -Invoke Invoke-ScanLogQuery -ModuleName ScoreTrend -Times 1 -Exactly
    }

    It 'is complete with one info finding when rows exist but no series can be made of them: a confidence that is no number and no measured object' {
        Set-RunAnswer -Row @((New-TelemetryTrendRow -Day 0 -Confidence 'n/a'), (New-TelemetryTrendRow -Day 1 -Confidence 'n/a'))
        $result = Invoke-RunOnce
        $result.coverage.state | Should -BeExactly 'complete'
        $result.coverage.scope.total | Should -Be 0
        @($result.findings) | Should -HaveCount 1
        $result.findings[0].id | Should -BeExactly 'score-trend-no-series'
        $result.findings[0].severity | Should -BeExactly 'info'
        $result.findings[0].title | Should -BeExactly 'No telemetry row holds a measured value or a confidence score that a trend can use yet.'
    }

    It 'counts a row without a confidence as a point of the confidence series that has no value, so that the series is too short for a trend' {
        Set-RunAnswer -Row @(foreach ($day in 0..3) { New-TelemetryTrendRow -Day $day -Confidence $null })
        $result = Invoke-RunOnce
        $result.coverage.scope.total | Should -Be 1
        @($result.findings) | Should -HaveCount 1
        $result.findings[0].id | Should -BeExactly 'score-trend-insufficient-history'
        $result.findings[0].title | Should -BeExactly 'Too few drills for a trend (fewer than 3 with a value): 1 of 1 series.'
    }

    It 'reports the golden history: five series all inspected, one low finding for the worsening series and one info finding for the series with too few drills' {
        Set-RunAnswer -Row (New-TelemetryTrendGolden)
        $result = Invoke-RunOnce
        $result.coverage.state | Should -BeExactly 'complete'
        ($result.coverage.scope | ConvertTo-Json -Compress) | Should -BeExactly '{"unit":"series","total":5,"inspected":5,"skipped":0,"timedOut":0,"failed":0}'
        $finding = @($result.findings)
        $finding | Should -HaveCount 2
        $finding[0].id | Should -BeExactly 'score-trend-worsening'
        $finding[0].severity | Should -BeExactly 'low'
        $finding[0].category | Should -BeExactly 'recovery'
        $finding[0].title | Should -BeExactly 'The measured RTO of the workload web is worsening: the latest value is 200 seconds and the median of the earlier drills is 100 seconds (4 earlier drills with a value).'
        $finding[0].remediation | Should -BeExactly 'Compare the latest drill with the earlier ones and find out what changed.'
        ($finding[0].PSObject.Properties.Name -join ',') | Should -BeExactly 'id,severity,category,title,remediation'
        $finding[1].id | Should -BeExactly 'score-trend-insufficient-history'
        $finding[1].severity | Should -BeExactly 'info'
        $finding[1].category | Should -BeExactly 'recovery'
        $finding[1].title | Should -BeExactly 'Too few drills for a trend (fewer than 3 with a value): 1 of 5 series.'
        ($finding[1].PSObject.Properties.Name -join ',') | Should -BeExactly 'id,severity,category,title'
        Should -Invoke Invoke-ScanLogQuery -ModuleName ScoreTrend -Times 1 -Exactly
    }

    It 'says nothing about a series that is improving or stable, and does not report the order of the rows' {
        $newestFirst = New-TelemetryTrendGolden
        Set-RunAnswer -Row $newestFirst
        $first = (Invoke-RunOnce).findings | ConvertTo-Json -Compress -Depth 5
        Set-RunAnswer -Row ([object[]]@($newestFirst | Sort-Object -Property TimeGenerated))
        (Invoke-RunOnce).findings | ConvertTo-Json -Compress -Depth 5 | Should -BeExactly $first
        $first | Should -Not -Match 'db'
        $first | Should -Not -Match 'confidence'
    }

    It 'reports a confidence that falls as worsening, with no unit, and one that rises as nothing' {
        Set-RunAnswer -Row @(foreach ($day in 0..3) { New-TelemetryTrendRow -Day $day -Confidence @(90, 90, 90, 50)[$day] })
        $worse = @((Invoke-RunOnce).findings)
        $worse | Should -HaveCount 1
        $worse[0].title | Should -BeExactly 'The confidence score of the drill is worsening: the latest value is 50 and the median of the earlier drills is 90 (3 earlier drills with a value).'
        Set-RunAnswer -Row @(foreach ($day in 0..3) { New-TelemetryTrendRow -Day $day -Confidence @(50, 50, 50, 90)[$day] })
        @((Invoke-RunOnce).findings) | Should -HaveCount 0
    }

    It 'names the drill as a whole, not a workload, for a measured object with no byWorkload list, and says RPO for the other metric' {
        Set-RunAnswer -Row @(foreach ($day in 0..3) { New-TelemetryTrendRow -Day $day -DrillLevel -Rpo @(@{ w = 'ignored'; v = @(60, 60, 60, 120)[$day] }) -Confidence 90 })
        $worse = @((Invoke-RunOnce).findings)
        $worse | Should -HaveCount 1
        $worse[0].title | Should -BeExactly 'The measured RPO of the drill is worsening: the latest value is 120 seconds and the median of the earlier drills is 60 seconds (3 earlier drills with a value).'
    }

    It 'trends the latest score version only and reports nothing of an older version, never blending them' {
        $old = foreach ($day in 0..3) { New-TelemetryTrendRow -Version '1.0' -Day $day -Rto @(@{ w = 'web'; v = @(100, 100, 100, 900)[$day] }) -Confidence 90 }
        $new = foreach ($day in 4..7) { New-TelemetryTrendRow -Version '2.0' -Day $day -Rto @(@{ w = 'web'; v = 100 }) -Confidence 90 }
        Set-RunAnswer -Row @($old + $new)
        $result = Invoke-RunOnce
        $result.coverage.scope.total | Should -Be 2
        @($result.findings) | Should -HaveCount 0
    }

    It 'gives a list of one row to the trend as a list: a single row is one point of each series and one info finding, not an error' {
        Set-RunAnswer -Row @(New-TelemetryTrendRow -Day 0 -Rto @(@{ w = 'web'; v = 100 }) -Confidence 90)
        $result = Invoke-RunOnce
        $result.coverage.state | Should -BeExactly 'complete'
        @($result.findings) | Should -HaveCount 1
        $result.findings[0].title | Should -BeExactly 'Too few drills for a trend (fewer than 3 with a value): 2 of 2 series.'
    }

    It 'names the series of a label that is not plain text by its number, so that a result never carries a token shape: <Case>' -ForEach $script:Label {
        $rows = foreach ($day in 0..3) {
            $rto = @(@{ w = 'aaa'; v = 100 }, @{ w = 'bbb'; v = 100 }, @{ w = 'ccc'; v = 100 }, @{ w = $Label; v = @(100, 100, 100, 200)[$day] })
            New-TelemetryTrendRow -Day $day -Rto $rto -Confidence 'n/a'
        }
        Set-RunAnswer -Row @($rows)
        $order = [string[]]@('aaa', 'bbb', 'ccc', $Label)
        [array]::Sort($order, [System.StringComparer]::Ordinal)
        $expected = $Subject.Replace('<n>', ([array]::IndexOf($order, $Label) + 1).ToString())
        $result = Invoke-RunOnce
        $worse = @(Get-RunFinding -Result $result -Id 'score-trend-worsening')
        $worse | Should -HaveCount 1
        $worse[0].title | Should -BeLike "The measured RTO of $expected is worsening:*"
        (Test-StageModuleResult -Result $result).Valid | Should -BeTrue
        ($result | ConvertTo-Json -Depth 10) | Should -Not -Match 'eyJ'
    }

    It 'repeats no CELL id, no workspace and no validation id in the result' {
        $rows = New-TelemetryTrendGolden
        foreach ($row in $rows) { $row.ValidationId = 'VALIDATION-CANARY-1' }
        Set-RunAnswer -Row $rows
        $result = Invoke-RunOnce -ContextArgument @{ CellId = 'cell-canary-1'; Workspace = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-canary/providers/Microsoft.OperationalInsights/workspaces/law-canary' }
        ($result | ConvertTo-Json -Depth 10) | Should -Not -Match 'canary'
    }
}

Describe 'Invoke-ScoreTrend: the failures that are a result, and those that go up' {
    BeforeEach { Initialize-RunDoor }

    It 'turns <Case> into unavailable(<Reason>) with <Count> finding(s), after exactly one call of the door' -ForEach $script:PassedFailure {
        $script:Failure = $(switch ($Kind) {
                'status' { New-TelemetryTrendFailure -Kind status -Status $Status }
                'deadline' { New-TelemetryTrendFailure -Kind deadline }
                'table' { New-TelemetryTrendFailure -Kind table }
                default { New-TelemetryTrendFailure -Kind workspace }
            })
        Set-RunAnswer -Row (New-TelemetryTrendGolden)
        $result = Invoke-RunOnce
        $result.coverage.state | Should -BeExactly 'unavailable'
        $result.coverage.reason | Should -BeExactly $Reason
        @($result.findings) | Should -HaveCount $Count
        $check = Test-StageModuleResult -Result $result
        $check.Valid | Should -BeTrue
        @($check.Warnings) | Should -HaveCount 0
        $result.coverage.PSObject.Properties.Name | Should -Not -Contain 'scope'
        Should -Invoke Invoke-ScanLogQuery -ModuleName ScoreTrend -Times 1 -Exactly
        Should -Invoke Invoke-ScanAzRest -ModuleName ScoreTrend -Times 0 -Exactly
    }

    It 'names the built-in role in the one info finding of a 403, with the category configuration and a remediation, and no resource name' {
        $script:Failure = New-TelemetryTrendFailure -Kind status -Status 403
        $result = Invoke-RunOnce -ContextArgument @{ Workspace = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-canary/providers/Microsoft.OperationalInsights/workspaces/law-canary' }
        $finding = @($result.findings)
        $finding | Should -HaveCount 1
        $finding[0].id | Should -BeExactly 'score-trend-role-missing'
        $finding[0].severity | Should -BeExactly 'info'
        $finding[0].category | Should -BeExactly 'configuration'
        $finding[0].title | Should -BeExactly 'The built-in role Log Analytics Reader is missing at the scope of the workspace.'
        $finding[0].remediation | Should -BeExactly 'Assign the built-in role at the scope of the workspace.'
        ($finding[0].PSObject.Properties.Name -join ',') | Should -BeExactly 'id,severity,category,title,remediation'
        ($result | ConvertTo-Json -Depth 10) | Should -Not -Match 'canary'
    }

    It 'reads the status of a 403 as the number or as its text, and no other text as a 403' -ForEach @(
        @{ Status = 403; Reason = 'role' }
        @{ Status = '403'; Reason = 'role' }
        @{ Status = 'unknown'; Reason = 'none' }
        @{ Status = '(null)'; Reason = 'none' }
        @{ Status = 4030; Reason = 'none' }
    ) {
        $given = $(if ($Status -ceq '(null)') { $null } else { $Status })
        $expected = $(if ($Reason -ceq 'none') { $null } else { $Reason })
        InModuleScope -ModuleName ScoreTrend -Parameters @{ Status = $given; Reason = $expected } -ScriptBlock {
            $failure = [ScanAzRestFailed]::new(1, $Status, $null, [string[]]@(), 'az rest POST failed.')
            $record = [System.Management.Automation.ErrorRecord]::new($failure, 'ScanAzRestFailed', [System.Management.Automation.ErrorCategory]::InvalidOperation, $null)
            $answer = Get-TrendFailure -ErrorRecord $record
            if ($null -eq $Reason) { $answer | Should -BeNullOrEmpty } else { $answer | Should -BeExactly $Reason }
        }
    }

    It 'lets <Case> go up unchanged, after one call, with no result' -ForEach $script:ThrownFailure {
        $script:Failure = $(switch ($Kind) {
                'status' { New-TelemetryTrendFailure -Kind status -Status $Status }
                'text' { 'the workspace is unreachable' }
                'other-argument' { New-TelemetryTrendFailure -Kind workspace -ParamName 'Query' }
                'other-case' { [System.Management.Automation.ErrorRecord]::new([System.InvalidOperationException]::new('missing'), 'tablenotfound', [System.Management.Automation.ErrorCategory]::ObjectNotFound, 'BCDRValidationResult_CL') }
                default { [System.Management.Automation.ErrorRecord]::new([System.InvalidOperationException]::new('no id'), 'NoSuchId', [System.Management.Automation.ErrorCategory]::InvalidOperation, $null) }
            })
        { Invoke-RunOnce } | Should -Throw
        Should -Invoke Invoke-ScanLogQuery -ModuleName ScoreTrend -Times 1 -Exactly
    }

    It 'lets a plain error go up with its own message' {
        $script:Failure = 'the workspace is unreachable'
        { Invoke-RunOnce } | Should -Throw -ExpectedMessage 'the workspace is unreachable'
    }

    It 'answers unavailable(engine-error) with no finding when the answer is partial, although it holds rows' {
        $script:Answer = [pscustomobject]@{ Rows = [object[]](New-TelemetryTrendGolden); Partial = $true }
        $result = Invoke-RunOnce
        $result.coverage.state | Should -BeExactly 'unavailable'
        $result.coverage.reason | Should -BeExactly 'engine-error'
        @($result.findings) | Should -HaveCount 0
        $check = Test-StageModuleResult -Result $result
        $check.Valid | Should -BeTrue
        @($check.Warnings) | Should -HaveCount 0
    }

    It 'answers unavailable(timeout) with no call when the deadline of the context has passed: <Case>' -ForEach @(
        @{ Case = 'a second ago'; Seconds = -1; Called = 0 }
        @{ Case = 'exactly now'; Seconds = 0; Called = 0 }
        @{ Case = 'a second away'; Seconds = 1; Called = 1 }
    ) {
        $result = Invoke-RunOnce -ContextArgument @{ DeadlineUtc = $script:Clock.AddSeconds($Seconds) }
        if ($Called -eq 0) {
            $result.coverage.state | Should -BeExactly 'unavailable'
            $result.coverage.reason | Should -BeExactly 'timeout'
        }
        else { $result.coverage.state | Should -BeExactly 'complete' }
        Should -Invoke Invoke-ScanLogQuery -ModuleName ScoreTrend -Times $Called -Exactly
    }

    It 'runs the query when the context has no deadline at all' {
        $context = New-TelemetryTrendContext -ArtifactsDir $script:Dir
        $context.DeadlineUtc = $null
        (Invoke-ScoreTrend -Context $context -Options @{}).coverage.state | Should -BeExactly 'complete'
        Should -Invoke Invoke-ScanLogQuery -ModuleName ScoreTrend -Times 1 -Exactly
    }

    It 'puts the options and the CELL id before the deadline: a refused input is customer-config or input-format, not timeout' {
        (Invoke-RunOnce -Option @{ window = 0 } -ContextArgument @{ DeadlineUtc = $script:Clock.AddSeconds(-5) }).coverage.reason | Should -BeExactly 'customer-config'
        (Invoke-RunOnce -ContextArgument @{ CellId = 'a b'; DeadlineUtc = $script:Clock.AddSeconds(-5) }).coverage.reason | Should -BeExactly 'input-format'
    }
}

Describe 'Invoke-ScoreTrend: the result' {
    BeforeEach { Initialize-RunDoor }

    It 'is one native stage-module result of the stage score for the module, advisory and not required, with no source, no measurement, no evidence, no cost and no scores' {
        Set-RunAnswer -Row (New-TelemetryTrendGolden)
        $result = Invoke-RunOnce
        $check = Test-StageModuleResult -Result $result
        $check.Valid | Should -BeTrue
        @($check.Errors) | Should -HaveCount 0
        @($check.Warnings) | Should -HaveCount 0
        ($result.PSObject.Properties.Name -join ',') | Should -BeExactly 'schemaVersion,stage,module,mode,required,startedAt,completedAt,durationMs,coverage,findings,measurements'
        $result.schemaVersion | Should -BeExactly '2.0'
        $result.stage | Should -BeExactly 'score'
        $result.module.id | Should -BeExactly 'score-trend'
        $result.module.version | Should -BeExactly '1.0.0'
        $result.module.class | Should -BeExactly 'metrics-collector'
        $result.module.maturity | Should -BeExactly 'ga'
        @($result.module.sources) | Should -HaveCount 0
        $result.mode | Should -BeExactly 'advisory'
        $result.required | Should -BeFalse
        @($result.measurements) | Should -HaveCount 0
    }

    It 'takes its times from the clock: the start before the query and the completion after it' {
        $script:Tick.Enqueue([datetime]::new(2026, 11, 14, 12, 0, 0, [System.DateTimeKind]::Utc))
        $script:Tick.Enqueue([datetime]::new(2026, 11, 14, 12, 0, 2, 500, [System.DateTimeKind]::Utc))
        $result = Invoke-RunOnce
        $result.startedAt | Should -BeExactly '2026-11-14T12:00:00.0000000Z'
        $result.completedAt | Should -BeExactly '2026-11-14T12:00:02.5000000Z'
        $result.durationMs | Should -Be 2500
    }

    It 'never completes before it started, even when the clock goes back' {
        $script:Tick.Enqueue([datetime]::new(2026, 11, 14, 12, 0, 5, [System.DateTimeKind]::Utc))
        $script:Tick.Enqueue([datetime]::new(2026, 11, 14, 12, 0, 0, [System.DateTimeKind]::Utc))
        $result = Invoke-RunOnce
        $result.completedAt | Should -BeExactly $result.startedAt
        $result.durationMs | Should -Be 0
        (Test-StageModuleResult -Result $result).Valid | Should -BeTrue
    }

    It 'gives the same result for the same rows, whatever their order, apart from nothing: the clock is fixed' {
        $rows = New-TelemetryTrendGolden
        Set-RunAnswer -Row $rows
        $first = Invoke-RunOnce | ConvertTo-Json -Depth 10
        Set-RunAnswer -Row ([object[]]@($rows | Sort-Object -Property TimeGenerated))
        Invoke-RunOnce | ConvertTo-Json -Depth 10 | Should -BeExactly $first
    }

    It 'writes nothing: the artifacts folder of the context is never created' {
        Set-RunAnswer -Row (New-TelemetryTrendGolden)
        $null = Invoke-RunOnce
        Test-Path -LiteralPath $script:Dir | Should -BeFalse
    }

    It 'has the same coverage rules for every state: a complete result has the scope and a fraction of 1, every other state has a reason and no scope' {
        $complete = Invoke-RunOnce
        $complete.coverage.state | Should -BeExactly 'complete'
        $complete.coverage.PSObject.Properties.Name | Should -Not -Contain 'reason'
        $refused = Invoke-RunOnce -Option @{ window = 0 }
        $refused.coverage.state | Should -BeExactly 'unavailable'
        $refused.coverage.PSObject.Properties.Name | Should -Not -Contain 'scope'
        $refused.coverage.fraction | Should -Be 0
    }
}

Describe 'the name of a series in a finding' {

    It 'is <Subject> for <Case>' -ForEach $script:Label {
        InModuleScope -ModuleName ScoreTrend -Parameters @{ Label = $Label; Expected = $Subject.Replace('<n>', '4') } -ScriptBlock {
            Get-TrendSubject -Workload $Label -Position 4 | Should -BeExactly $Expected
        }
    }
}
