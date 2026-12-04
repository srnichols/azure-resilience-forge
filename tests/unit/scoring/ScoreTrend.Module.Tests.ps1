#Requires -Version 7.4
#Requires -Modules Pester

<#
.SYNOPSIS
    The run of the module score-trend, first half: the query that Invoke-ScoreTrend builds, the CELL id that it refuses, its options, its workspace and -Preflight.

.DESCRIPTION
    Every case runs the real Invoke-ScoreTrend and Get-ScoreTrend with only the door mocked (Invoke-ScanLogQuery in the scope of the module ScoreTrend) and the clock (Get-TrendNow). The query text is pinned
    exactly, and it stays unverified until a live read: no live read of the table exists, and every row here is derived. The answers, the findings, the failures and the result are in ScoreTrend.Result.Tests.ps1,
    the entrypoint and the descriptor in ScoreTrend.Descriptor.Tests.ps1.
#>

BeforeDiscovery {
    $script:BadCharacter = @(
        @{ Name = 'a double quote'; Text = '"' }
        @{ Name = 'a single quote'; Text = "'" }
        @{ Name = 'a backslash'; Text = '\' }
        @{ Name = 'a pipe'; Text = '|' }
        @{ Name = 'a space'; Text = ' ' }
        @{ Name = 'a semicolon'; Text = ';' }
        @{ Name = 'a slash'; Text = '/' }
        @{ Name = 'an equals sign'; Text = '=' }
        @{ Name = 'a line feed'; Text = "`n" }
        @{ Name = 'a carriage return'; Text = "`r" }
        @{ Name = 'a tab'; Text = "`t" }
        @{ Name = 'a zero-width space (U+200B)'; Text = [string][char]0x200B }
        @{ Name = 'an accented letter (U+00E9)'; Text = [string][char]0x00E9 }
        @{ Name = 'a full-width letter (U+FF21)'; Text = [string][char]0xFF21 }
        @{ Name = 'an Arabic-Indic digit (U+0661)'; Text = [string][char]0x0661 }
        @{ Name = 'the Kelvin sign (U+212A)'; Text = [string][char]0x212A }
    )
    $script:BadCell = foreach ($entry in $script:BadCharacter) {
        @{ Case = "$($entry.Name) at the first position"; Id = $entry.Text + 'cell1' }
        @{ Case = "$($entry.Name) at a later position"; Id = 'cell' + $entry.Text + '1' }
        @{ Case = "$($entry.Name) at the last position"; Id = 'cell1' + $entry.Text }
    }
    $script:BadCellMore = @(
        @{ Case = 'an empty text'; Id = '' }
        @{ Case = 'a text of 129 characters'; Id = ('a' * 129) }
        @{ Case = 'a text that starts with a hyphen'; Id = '-cell' }
        @{ Case = 'a text that starts with a dot'; Id = '.cell' }
        @{ Case = 'a text that starts with an underscore'; Id = '_cell' }
        @{ Case = 'a number'; Id = 5 }
        @{ Case = 'a boolean'; Id = $true }
        @{ Case = 'a list'; Id = @('cell1') }
        @{ Case = 'a GUID object'; Id = [guid]::new('3f2504e0-4f89-11d3-9a0c-0305e82c3301') }
    )
    $script:GoodCell = @(
        @{ Case = 'one letter'; Id = 'a' }
        @{ Case = 'one digit'; Id = '0' }
        @{ Case = 'a name with a hyphen'; Id = 'vtwin-dev-001' }
        @{ Case = 'a name with a dot and an underscore'; Id = 'cell_1.v2-x' }
        @{ Case = 'capitals'; Id = 'CELL-Prod-01' }
        @{ Case = 'the longest text, 128 characters'; Id = ('a' * 128) }
    )
    $script:Lookback = @(
        @{ Days = 1 }
        @{ Days = 7 }
        @{ Days = 90 }
        @{ Days = 365 }
    )
    $script:BadOption = @(
        @{ Case = 'a key that is not an option'; Option = @{ nonsense = 1 }; Message = 'The options hold a key that this module does not have.' }
        @{ Case = 'a known key in another letter case'; Option = @{ Window = 5 }; Message = 'The options hold a key that this module does not have.' }
        @{ Case = 'a known key next to an unknown one'; Option = @{ window = 5; nonsense = 1 }; Message = 'The options hold a key that this module does not have.' }
        @{ Case = 'lookbackDays 0'; Option = @{ lookbackDays = 0 }; Message = 'The option lookbackDays cannot be used.' }
        @{ Case = 'lookbackDays 366'; Option = @{ lookbackDays = 366 }; Message = 'The option lookbackDays cannot be used.' }
        @{ Case = 'lookbackDays as a text'; Option = @{ lookbackDays = '90' }; Message = 'The option lookbackDays cannot be used.' }
        @{ Case = 'lookbackDays null'; Option = @{ lookbackDays = $null }; Message = 'The option lookbackDays cannot be used.' }
        @{ Case = 'lookbackDays 1.5'; Option = @{ lookbackDays = 1.5 }; Message = 'The option lookbackDays cannot be used.' }
        @{ Case = 'lookbackDays a boolean'; Option = @{ lookbackDays = $true }; Message = 'The option lookbackDays cannot be used.' }
        @{ Case = 'lookbackDays a list'; Option = @{ lookbackDays = @(90) }; Message = 'The option lookbackDays cannot be used.' }
        @{ Case = 'lookbackDays not a number (NaN)'; Option = @{ lookbackDays = [double]::NaN }; Message = 'The option lookbackDays cannot be used.' }
        @{ Case = 'lookbackDays infinite'; Option = @{ lookbackDays = [double]::PositiveInfinity }; Message = 'The option lookbackDays cannot be used.' }
        @{ Case = 'window 1'; Option = @{ window = 1; minDrills = 2 }; Message = 'The option window cannot be used.' }
        @{ Case = 'window 101'; Option = @{ window = 101 }; Message = 'The option window cannot be used.' }
        @{ Case = 'window as a text'; Option = @{ window = '10' }; Message = 'The option window cannot be used.' }
        @{ Case = 'minDrills 1'; Option = @{ minDrills = 1 }; Message = 'The option minDrills cannot be used.' }
        @{ Case = 'minDrills 101'; Option = @{ window = 100; minDrills = 101 }; Message = 'The option minDrills cannot be used.' }
        @{ Case = 'minDrills above the default window'; Option = @{ minDrills = 11 }; Message = 'The option minDrills cannot be used.' }
        @{ Case = 'minDrills above a window that is given'; Option = @{ window = 4; minDrills = 5 }; Message = 'The option minDrills cannot be used.' }
        @{ Case = 'tolerancePercent -1'; Option = @{ tolerancePercent = -1 }; Message = 'The option tolerancePercent cannot be used.' }
        @{ Case = 'tolerancePercent 100.5'; Option = @{ tolerancePercent = 100.5 }; Message = 'The option tolerancePercent cannot be used.' }
        @{ Case = 'tolerancePercent as a text'; Option = @{ tolerancePercent = '10' }; Message = 'The option tolerancePercent cannot be used.' }
        @{ Case = 'timeoutMinutes 0'; Option = @{ timeoutMinutes = 0 }; Message = 'The option timeoutMinutes cannot be used.' }
        @{ Case = 'timeoutMinutes 241'; Option = @{ timeoutMinutes = 241 }; Message = 'The option timeoutMinutes cannot be used.' }
        @{ Case = 'timeoutMinutes as a text'; Option = @{ timeoutMinutes = '15' }; Message = 'The option timeoutMinutes cannot be used.' }
    )
    $script:GoodOption = @(
        @{ Case = 'no option at all'; Option = @{} }
        @{ Case = 'the defaults, all five'; Option = @{ lookbackDays = 90; window = 10; minDrills = 3; tolerancePercent = 10; timeoutMinutes = 15 } }
        @{ Case = 'the lowest of each'; Option = @{ lookbackDays = 1; window = 2; minDrills = 2; tolerancePercent = 0; timeoutMinutes = 1 } }
        @{ Case = 'the highest of each'; Option = @{ lookbackDays = 365; window = 100; minDrills = 100; tolerancePercent = 100; timeoutMinutes = 240 } }
        @{ Case = 'whole numbers that are doubles'; Option = @{ lookbackDays = 30.0; window = 5.0; minDrills = 2.0; tolerancePercent = 7.5; timeoutMinutes = 30.0 } }
        @{ Case = 'minDrills equal to window'; Option = @{ window = 6; minDrills = 6 } }
    )
    $script:NoWorkspace = @(
        @{ Case = 'an empty text'; Value = '' }
        @{ Case = 'a text of spaces'; Value = '   ' }
        @{ Case = 'a tab and a line feed'; Value = "`t`n" }
        @{ Case = 'null'; Value = $null }
        @{ Case = 'a number'; Value = 7 }
        @{ Case = 'a list'; Value = @('/subscriptions/x') }
    )
}

BeforeAll {
    . (Join-Path $PSScriptRoot 'TelemetryTrendTestSupport.ps1')
    $script:Import = Import-TelemetryTrendModule -Orchestrator
    $script:ModuleText = [System.IO.File]::ReadAllText((Join-Path $script:Import.Root 'src' 'scripts' 'dr-pipeline' 'lib' 'ScoreTrend.psm1'))
    $script:Clock = [datetime]::new(2026, 11, 14, 12, 0, 0, [System.DateTimeKind]::Utc)
    $script:Dir = Join-Path $TestDrive 'trend-artifacts'
    $script:Expected = 'BCDRValidationResult_CL | where TimeGenerated > ago(90d) | where CellId == "vtwin-dev-001" | where isnotempty(ScoreVersion) | project TimeGenerated, ValidationId, ScoreVersion, ConfidenceScore, MeasuredRto, MeasuredRpo | order by TimeGenerated desc | take 1000'

    function Initialize-RunDoor {
        # The door and the clock are the only mocks. The door records its calls and answers $script:Answer, or throws $script:Failure; nothing else of the module is replaced.
        $script:Calls = [System.Collections.Generic.List[object]]::new()
        $script:Answer = [pscustomobject]@{ Rows = [object[]]@(); Partial = $false }
        $script:Failure = $null
        Mock Invoke-ScanLogQuery -ModuleName ScoreTrend {
            $script:Calls.Add([pscustomobject]@{ Query = $Query; Timespan = $Timespan; TableName = $TableName })
            if ($null -ne $script:Failure) { throw $script:Failure }
            $script:Answer
        }
        Mock Invoke-ScanAzRest -ModuleName ScoreTrend { throw 'the module must not call Azure by itself' }
        Mock Get-TrendNow -ModuleName ScoreTrend { $script:Clock }
    }

    function Invoke-RunOnce {
        param([hashtable]$Option = @{}, [hashtable]$ContextArgument = @{}, [switch]$Preflight)

        Invoke-TelemetryTrendRun -ArtifactsDir $script:Dir -Option $Option -ContextArgument $ContextArgument -Preflight:$Preflight
    }

    function Get-RunWarning {
        param([Parameter(Mandatory)][object]$Result)

        Get-TelemetryTrendWarning -Result $Result
    }
}

AfterAll {
    Remove-TelemetryTrendModule -State $script:Import
}

Describe 'Invoke-ScoreTrend: the query' {
    BeforeEach { Initialize-RunDoor }

    It 'reads once through Invoke-ScanLogQuery: the exact text, the table name and the lookback as an ISO 8601 duration' {
        $result = Invoke-RunOnce
        $result.coverage.state | Should -BeExactly 'complete'
        Should -Invoke Invoke-ScanLogQuery -ModuleName ScoreTrend -Times 1 -Exactly
        Should -Invoke Invoke-ScanLogQuery -ModuleName ScoreTrend -Times 1 -Exactly -ParameterFilter { $TableName -ceq 'BCDRValidationResult_CL' -and $Timespan -ceq 'P90D' }
        $script:Calls | Should -HaveCount 1
        $script:Calls[0].Query | Should -BeExactly $script:Expected
        $script:Calls[0].Timespan | Should -BeExactly 'P90D'
        $script:Calls[0].TableName | Should -BeExactly 'BCDRValidationResult_CL'
    }

    It 'asks for a lookback of <Days> days as ago(<Days>d) in the text and P<Days>D as the timespan' -ForEach $script:Lookback {
        $null = Invoke-RunOnce -Option @{ lookbackDays = $Days }
        $script:Calls | Should -HaveCount 1
        $script:Calls[0].Timespan | Should -BeExactly "P${Days}D"
        $script:Calls[0].Query | Should -BeExactly $script:Expected.Replace('ago(90d)', "ago(${Days}d)")
    }

    It 'builds the clauses in this order: the table, the time, the CELL, the version, the projection, the order and the limit' {
        $null = Invoke-RunOnce
        $clause = $script:Calls[0].Query -split ' \| '
        $clause | Should -HaveCount 7
        $clause[0] | Should -BeExactly 'BCDRValidationResult_CL'
        $clause[1] | Should -BeExactly 'where TimeGenerated > ago(90d)'
        $clause[2] | Should -BeExactly 'where CellId == "vtwin-dev-001"'
        $clause[3] | Should -BeExactly 'where isnotempty(ScoreVersion)'
        $clause[4] | Should -BeExactly 'project TimeGenerated, ValidationId, ScoreVersion, ConfidenceScore, MeasuredRto, MeasuredRpo'
        $clause[5] | Should -BeExactly 'order by TimeGenerated desc'
        $clause[6] | Should -BeExactly 'take 1000'
    }

    It 'holds the CELL id once, inside the quoted literal of its clause, and nowhere else' {
        $null = Invoke-RunOnce -ContextArgument @{ CellId = 'cell-once-9' }
        $text = $script:Calls[0].Query
        ([regex]::Matches($text, 'cell-once-9')).Count | Should -Be 1
        $text | Should -Match ([regex]::Escape('where CellId == "cell-once-9" |'))
    }

    It 'makes no other call: the module owns no Azure code, so Invoke-ScanAzRest is never called by it' {
        $null = Invoke-RunOnce
        Should -Invoke Invoke-ScanAzRest -ModuleName ScoreTrend -Times 0 -Exactly
    }

    It 'holds the row limit as a named constant of 1000 and the table name as one, and the text of the query is built in one function' {
        $script:ModuleText | Should -Match '\$script:RunRowLimit = 1000\b'
        $script:ModuleText | Should -Match "\`$script:RunTable = 'BCDRValidationResult_CL'"
        $tree = [System.Management.Automation.Language.Parser]::ParseInput($script:ModuleText, [ref]$null, [ref]$null)
        $literal = @($tree.FindAll({ param($node) $node -is [System.Management.Automation.Language.StringConstantExpressionAst] -and $node.Value -like '*isnotempty*' }, $true))
        $literal | Should -HaveCount 1
        $owner = $literal[0].Parent
        while ($null -ne $owner -and $owner -isnot [System.Management.Automation.Language.FunctionDefinitionAst]) { $owner = $owner.Parent }
        $owner.Name | Should -BeExactly 'Get-TrendQuery'
    }

    It 'refuses, in the function that builds the text, a CELL id of the wrong shape and a lookback outside 1 to 365, even when it is called on its own' {
        InModuleScope -ModuleName ScoreTrend -ScriptBlock {
            { Get-TrendQuery -CellId 'a"b' -LookbackDays 90 } | Should -Throw
            { Get-TrendQuery -CellId '' -LookbackDays 90 } | Should -Throw
            { Get-TrendQuery -CellId 'ok' -LookbackDays 0 } | Should -Throw
            { Get-TrendQuery -CellId 'ok' -LookbackDays 366 } | Should -Throw
            Get-TrendQuery -CellId 'ok' -LookbackDays 365 | Should -BeExactly 'BCDRValidationResult_CL | where TimeGenerated > ago(365d) | where CellId == "ok" | where isnotempty(ScoreVersion) | project TimeGenerated, ValidationId, ScoreVersion, ConfidenceScore, MeasuredRto, MeasuredRpo | order by TimeGenerated desc | take 1000'
        }
    }
}

Describe 'Invoke-ScoreTrend: the CELL id' {
    BeforeEach { Initialize-RunDoor }

    It 'accepts <Case> and puts it into the query' -ForEach $script:GoodCell {
        $result = Invoke-RunOnce -ContextArgument @{ CellId = $Id }
        $result.coverage.state | Should -BeExactly 'complete'
        $script:Calls | Should -HaveCount 1
        $script:Calls[0].Query | Should -Match ([regex]::Escape('where CellId == "' + $Id + '" |'))
    }

    It 'refuses <Case> with unavailable(input-format) before any query, with no finding and one registry warning' -ForEach $script:BadCell {
        $result = Invoke-RunOnce -ContextArgument @{ CellId = $Id }
        $result.coverage.state | Should -BeExactly 'unavailable'
        $result.coverage.reason | Should -BeExactly 'input-format'
        @($result.findings) | Should -HaveCount 0
        Should -Invoke Invoke-ScanLogQuery -ModuleName ScoreTrend -Times 0 -Exactly
        $warning = @(Get-RunWarning -Result $result)
        $warning | Should -HaveCount 1
        $warning[0] | Should -BeExactly "coverage/reason: the unavailable reason 'input-format' is not in the canonical registry"
    }

    It 'refuses a CELL id that is <Case> with unavailable(input-format) before any query' -ForEach $script:BadCellMore {
        $result = Invoke-RunOnce -ContextArgument @{ CellId = $Id }
        $result.coverage.state | Should -BeExactly 'unavailable'
        $result.coverage.reason | Should -BeExactly 'input-format'
        Should -Invoke Invoke-ScanLogQuery -ModuleName ScoreTrend -Times 0 -Exactly
    }

    It 'reads a CELL id that is missing as unavailable(customer-config), never as input-format: an absent member and a null one' -ForEach @(@{ Case = 'absent'; Omit = $true }, @{ Case = 'null'; Omit = $false }) {
        $argument = @{ CellId = $null }
        if ($Omit) { $argument = @{ OmitCell = $true } }
        $result = Invoke-RunOnce -ContextArgument $argument
        $result.coverage.state | Should -BeExactly 'unavailable'
        $result.coverage.reason | Should -BeExactly 'customer-config'
        @(Get-RunWarning -Result $result) | Should -HaveCount 0
        Should -Invoke Invoke-ScanLogQuery -ModuleName ScoreTrend -Times 0 -Exactly
    }

    It 'decides the order: the options first, then the shape of a CELL id that is there, then the workspace, then a missing CELL id' {
        (Invoke-RunOnce -Option @{ window = 0 } -ContextArgument @{ CellId = 'a"b'; Workspace = '' }).coverage.reason | Should -BeExactly 'customer-config'
        (Invoke-RunOnce -ContextArgument @{ CellId = 'a"b'; Workspace = '' }).coverage.reason | Should -BeExactly 'input-format'
        (Invoke-RunOnce -ContextArgument @{ OmitCell = $true; Workspace = '' }).coverage.reason | Should -BeExactly 'customer-config'
        Should -Invoke Invoke-ScanLogQuery -ModuleName ScoreTrend -Times 0 -Exactly
    }

    It 'compares the pattern case-sensitively and to the very end: a trailing line feed is refused although a dollar sign would let it pass' {
        InModuleScope -ModuleName ScoreTrend -ScriptBlock {
            Test-TrendCellId -Value "cell1`n" | Should -BeFalse
            Test-TrendCellId -Value 'cell1' | Should -BeTrue
            Test-TrendCellId -Value $null | Should -BeFalse
        }
        $script:ModuleText | Should -Match ([regex]::Escape("`$script:RunCellIdPattern = '\A[A-Za-z0-9][A-Za-z0-9._-]{0,127}\z'"))
    }
}

Describe 'Invoke-ScoreTrend: the options' {
    BeforeEach { Initialize-RunDoor }

    It 'uses the defaults 90, 10, 3 and 10 and no timeout of its own when no option is given' {
        InModuleScope -ModuleName ScoreTrend -ScriptBlock {
            $parsed = Get-TrendOption -Option @{}
            $parsed.Problem | Should -BeNullOrEmpty
            $parsed.LookbackDays | Should -Be 90
            $parsed.Window | Should -Be 10
            $parsed.MinDrills | Should -Be 3
            $parsed.TolerancePercent | Should -Be 10
        }
    }

    It 'can use <Case>, and reads the options with no call before the query' -ForEach $script:GoodOption {
        $result = Invoke-RunOnce -Option $Option
        $result.coverage.state | Should -BeExactly 'complete'
        Should -Invoke Invoke-ScanLogQuery -ModuleName ScoreTrend -Times 1 -Exactly
    }

    It 'answers unavailable(customer-config) with no call and no finding for <Case>' -ForEach $script:BadOption {
        $result = Invoke-RunOnce -Option $Option
        $result.coverage.state | Should -BeExactly 'unavailable'
        $result.coverage.reason | Should -BeExactly 'customer-config'
        @($result.findings) | Should -HaveCount 0
        @(Get-RunWarning -Result $result) | Should -HaveCount 0
        Should -Invoke Invoke-ScanLogQuery -ModuleName ScoreTrend -Times 0 -Exactly
    }

    It 'names the first option that cannot be used and never repeats a value or a made-up key, in the -Preflight row for <Case>' -ForEach $script:BadOption {
        $row = @(Invoke-RunOnce -Option $Option -Preflight)
        $row | Should -HaveCount 1
        $row[0].ok | Should -BeFalse
        $row[0].message | Should -BeExactly $Message
        $row[0].remediation | Should -BeExactly 'Give the option a value inside the range that the descriptor declares, or remove it.'
        Should -Invoke Invoke-ScanLogQuery -ModuleName ScoreTrend -Times 0 -Exactly
    }

    It 'gives the window, minDrills and tolerancePercent to the trend: the same four drills are worsening, stable or too few as the options say' {
        $series = foreach ($day in 0..3) { New-TelemetryTrendRow -Day $day -Rto @(@{ w = 'web'; v = @(100, 100, 100, 200)[$day] }) }
        $script:Answer = [pscustomobject]@{ Rows = [object[]]@($series); Partial = $false }
        $worse = @((Invoke-RunOnce).findings | Where-Object { $_.id -ceq 'score-trend-worsening' })
        $worse | Should -HaveCount 1
        @((Invoke-RunOnce -Option @{ tolerancePercent = 100 }).findings) | Should -HaveCount 0
        $short = @((Invoke-RunOnce -Option @{ minDrills = 5; window = 10 }).findings)
        $short | Should -HaveCount 1
        $short[0].id | Should -BeExactly 'score-trend-insufficient-history'
        $window = @((Invoke-RunOnce -Option @{ window = 2; minDrills = 2 }).findings | Where-Object { $_.id -ceq 'score-trend-worsening' })
        $window | Should -HaveCount 1
        $narrow = @((Invoke-RunOnce -Option @{ window = 2; minDrills = 2; tolerancePercent = 100 }).findings)
        $narrow | Should -HaveCount 0
    }

    It 'checks timeoutMinutes and does not use it: the deadline is the one of the context' {
        $null = Invoke-RunOnce -Option @{ timeoutMinutes = 240 }
        $script:ModuleText | Should -Not -Match 'Get-ScanDeadline'
    }
}

Describe 'Invoke-ScoreTrend: the workspace and -Preflight' {
    BeforeEach { Initialize-RunDoor }

    It 'answers unavailable(customer-config) with no call when the WorkspaceResourceId of the context is <Case>' -ForEach $script:NoWorkspace {
        $context = New-TelemetryTrendContext -ArtifactsDir $script:Dir
        $context.WorkspaceResourceId = $Value
        $result = Invoke-ScoreTrend -Context $context -Options @{}
        $result.coverage.state | Should -BeExactly 'unavailable'
        $result.coverage.reason | Should -BeExactly 'customer-config'
        @($result.findings) | Should -HaveCount 0
        Should -Invoke Invoke-ScanLogQuery -ModuleName ScoreTrend -Times 0 -Exactly
        $row = @(Invoke-ScoreTrend -Context $context -Options @{} -Preflight)
        $row | Should -HaveCount 1
        $row[0].ok | Should -BeFalse
        $row[0].message | Should -BeExactly 'The context names no Log Analytics workspace.'
    }

    It 'answers unavailable(customer-config) when the WorkspaceResourceId member is absent from the context, and makes no call' {
        $context = New-TelemetryTrendContext -ArtifactsDir $script:Dir
        $context.PSObject.Properties.Remove('WorkspaceResourceId')
        $result = Invoke-ScoreTrend -Context $context -Options @{}
        $result.coverage.reason | Should -BeExactly 'customer-config'
        Should -Invoke Invoke-ScanLogQuery -ModuleName ScoreTrend -Times 0 -Exactly
    }

    It 'makes no call and writes nothing for -Preflight, and gives one row of the documented shape' {
        $row = @(Invoke-RunOnce -Preflight)
        $row | Should -HaveCount 1
        ($row[0].PSObject.Properties.Name -join ',') | Should -BeExactly 'id,ok,kind,message'
        $row[0].id | Should -BeExactly 'customer-config'
        $row[0].kind | Should -BeExactly 'customer-config'
        $row[0].ok | Should -BeTrue
        $row[0].message | Should -BeExactly 'The options can be used, and the context names a Log Analytics workspace and a CELL.'
        Should -Invoke Invoke-ScanLogQuery -ModuleName ScoreTrend -Times 0 -Exactly
        Test-Path -LiteralPath $script:Dir | Should -BeFalse
    }

    It 'says in the -Preflight row what is missing: <Case>' -ForEach @(
        @{ Case = 'the workspace'; Argument = @{ Workspace = '' }; Message = 'The context names no Log Analytics workspace.'; Remediation = 'Give the stage context the resource id of the Log Analytics workspace that holds the table BCDRValidationResult_CL.' }
        @{ Case = 'the CELL'; Argument = @{ OmitCell = $true }; Message = 'The context names no CELL.'; Remediation = 'Give the stage context the id of the CELL whose drills the trend reads.' }
        @{ Case = 'a CELL id of the wrong shape'; Argument = @{ CellId = 'a b' }; Message = 'The CELL id of the context has the wrong shape.'; Remediation = 'Give the context the id of the CELL: 1 to 128 letters, digits, dots, underscores and hyphens, starting with a letter or a digit.' }
    ) {
        $row = @(Invoke-RunOnce -ContextArgument $Argument -Preflight)
        $row | Should -HaveCount 1
        ($row[0].PSObject.Properties.Name -join ',') | Should -BeExactly 'id,ok,kind,message,remediation'
        $row[0].ok | Should -BeFalse
        $row[0].message | Should -BeExactly $Message
        $row[0].remediation | Should -BeExactly $Remediation
        Should -Invoke Invoke-ScanLogQuery -ModuleName ScoreTrend -Times 0 -Exactly
    }

    It 'never repeats the workspace id, the CELL id or an option value in what it says' {
        $row = @(Invoke-RunOnce -Option @{ canaryoption = 'CANARY-VALUE' } -ContextArgument @{ CellId = 'CANARY CELL'; Workspace = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-canary/providers/Microsoft.OperationalInsights/workspaces/law-canary' } -Preflight)
        (ConvertTo-Json -InputObject $row -Depth 5) | Should -Not -Match 'CANARY|canaryoption'
        $result = Invoke-RunOnce -Option @{ canaryoption = 'CANARY-VALUE' } -ContextArgument @{ CellId = 'CANARY CELL' }
        (ConvertTo-Json -InputObject $result -Depth 10) | Should -Not -Match 'CANARY|canaryoption'
    }
}
