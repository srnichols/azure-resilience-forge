#Requires -Version 7.4

# The budget gate, Test-DrillBudget of DrillCost.psm1, and the month-to-date spend of a schedule that feeds it.
#
# What this file pins:
#   - the ten vectors, in the order of the rule (no budget allows; a measured spend at or above the budget blocks and wins over an
#     unknown input; an unknown input warns; then the projected cost; -Mode warn turns a block into a warn);
#   - the boundaries (a sum that equals the budget allows and one cent more blocks, in decimal and not in binary floating point), the order of the rules, the
#     arguments that are refused, and that the function reads no clock and calls nothing (it is pure);
#   - the reading of the spend: Get-ScheduleSpendSummary (the measured USD lines of one schedule in one calendar month, the runs whose cost is still to come, that is the runs with no
#     measured line whose latest line is pending or unavailable, and the median
#     of the last three measured lines as the expected cost of one drill) and Get-ScheduleSpendMonthToDate, which reads the drill.cost events through Invoke-ScanLogQuery
#     (a mock here: the events are the lines that Write-DrillCostEvent writes, so that the writer and the reader are tested against each other).
#
# Hygiene: one process runs every file of tests/unit (CI), so this file records which of the modules it touches were loaded before it, imports its own plainly
# (never -Force) and removes only what it loaded; its mocks keep their state in one global variable that AfterAll removes.

[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSAvoidGlobalVars', '', Justification = 'A mock runs in the scope of the module under test, where $script: is the module''s, so its state lives in one global that AfterAll removes.')]
param()

BeforeDiscovery {
    # The ten vectors, in the order of the rule. The word unknown stands for $null (the discovery
    # check of tests/unit/meta refuses a null in a -ForEach row), none for no budget.
    $script:Vector = @(
        @{ Case = 'no budget'; Measured = '500'; Pending = 0; Expected = '5'; Budget = 'none'; Mode = 'block'; Decision = 'allow'; Reason = 'no-budget' }
        @{ Case = 'measured reaches the budget'; Measured = '100'; Pending = 0; Expected = '5'; Budget = '100'; Mode = 'block'; Decision = 'block'; Reason = 'measured-at-budget' }
        @{ Case = 'one cent under, next drill would exceed'; Measured = '99.99'; Pending = 0; Expected = '5'; Budget = '100'; Mode = 'block'; Decision = 'block'; Reason = 'projected-over-budget' }
        @{ Case = 'sum equals the budget'; Measured = '90'; Pending = 1; Expected = '5'; Budget = '100'; Mode = 'block'; Decision = 'allow'; Reason = 'within-budget' }
        @{ Case = 'sum one cent over'; Measured = '90.01'; Pending = 1; Expected = '5'; Budget = '100'; Mode = 'block'; Decision = 'block'; Reason = 'projected-over-budget' }
        @{ Case = 'no expected cost yet'; Measured = '50'; Pending = 0; Expected = 'unknown'; Budget = '100'; Mode = 'block'; Decision = 'warn'; Reason = 'expected-unknown' }
        @{ Case = 'measured read failed'; Measured = 'unknown'; Pending = 0; Expected = '5'; Budget = '100'; Mode = 'block'; Decision = 'warn'; Reason = 'spend-unknown' }
        @{ Case = 'measured reaches the budget, expected cost unknown'; Measured = '100'; Pending = 0; Expected = 'unknown'; Budget = '100'; Mode = 'block'; Decision = 'block'; Reason = 'measured-at-budget' }
        @{ Case = 'measured above the budget, expected cost unknown, warn mode'; Measured = '120'; Pending = 0; Expected = 'unknown'; Budget = '100'; Mode = 'warn'; Decision = 'warn'; Reason = 'measured-at-budget' }
        @{ Case = 'warn mode'; Measured = '100'; Pending = 0; Expected = '5'; Budget = '100'; Mode = 'warn'; Decision = 'warn'; Reason = 'measured-at-budget' }
    )
    # The same decisions at the edges of each rule, one case each. A mutant that moves a bound by one, drops a rule or swaps two of them changes at least one row.
    $script:Edge = @(
        @{ Case = 'measured one cent under the budget with nothing pending and an expected cost of zero'; Measured = '99.99'; Pending = 0; Expected = '0'; Budget = '100'; Mode = 'block'; Decision = 'allow'; Reason = 'within-budget' }
        @{ Case = 'measured equal to the budget with an expected cost of zero (the measured rule wins)'; Measured = '100'; Pending = 0; Expected = '0'; Budget = '100'; Mode = 'block'; Decision = 'block'; Reason = 'measured-at-budget' }
        @{ Case = 'measured one cent over the budget'; Measured = '100.01'; Pending = 0; Expected = '5'; Budget = '100'; Mode = 'block'; Decision = 'block'; Reason = 'measured-at-budget' }
        @{ Case = 'the projection equals the budget with nothing pending'; Measured = '95'; Pending = 0; Expected = '5'; Budget = '100'; Mode = 'block'; Decision = 'allow'; Reason = 'within-budget' }
        @{ Case = 'the projection is one cent over with nothing pending'; Measured = '95.01'; Pending = 0; Expected = '5'; Budget = '100'; Mode = 'block'; Decision = 'block'; Reason = 'projected-over-budget' }
        @{ Case = 'two pending runs that fit exactly'; Measured = '85'; Pending = 2; Expected = '5'; Budget = '100'; Mode = 'block'; Decision = 'allow'; Reason = 'within-budget' }
        @{ Case = 'three pending runs that no longer fit (the pending runs count)'; Measured = '85'; Pending = 3; Expected = '5'; Budget = '100'; Mode = 'block'; Decision = 'block'; Reason = 'projected-over-budget' }
        @{ Case = 'pending runs and an unknown expected cost'; Measured = '10'; Pending = 4; Expected = 'unknown'; Budget = '100'; Mode = 'block'; Decision = 'warn'; Reason = 'expected-unknown' }
        @{ Case = 'an unknown spend with an expected cost of zero (an unknown input warns)'; Measured = 'unknown'; Pending = 0; Expected = '0'; Budget = '100'; Mode = 'block'; Decision = 'warn'; Reason = 'spend-unknown' }
        @{ Case = 'an unknown spend and an unknown expected cost'; Measured = 'unknown'; Pending = 2; Expected = 'unknown'; Budget = '100'; Mode = 'block'; Decision = 'warn'; Reason = 'spend-unknown' }
        @{ Case = 'warn mode with a projection over the budget'; Measured = '96'; Pending = 0; Expected = '5'; Budget = '100'; Mode = 'warn'; Decision = 'warn'; Reason = 'projected-over-budget' }
        @{ Case = 'warn mode with a spend that fits (allow stays allow)'; Measured = '10'; Pending = 0; Expected = '5'; Budget = '100'; Mode = 'warn'; Decision = 'allow'; Reason = 'within-budget' }
        @{ Case = 'warn mode without a budget'; Measured = '500'; Pending = 0; Expected = '5'; Budget = 'none'; Mode = 'warn'; Decision = 'allow'; Reason = 'no-budget' }
        @{ Case = 'no budget and nothing known'; Measured = 'unknown'; Pending = 0; Expected = 'unknown'; Budget = 'none'; Mode = 'block'; Decision = 'allow'; Reason = 'no-budget' }
        @{ Case = 'a small budget in fractions of a cent'; Measured = '0.1'; Pending = 1; Expected = '0.1'; Budget = '0.3'; Mode = 'block'; Decision = 'allow'; Reason = 'within-budget' }
        @{ Case = 'a small budget one tenth of a cent over'; Measured = '0.1'; Pending = 1; Expected = '0.1001'; Budget = '0.3'; Mode = 'block'; Decision = 'block'; Reason = 'projected-over-budget' }
        @{ Case = 'a very large budget and a very large spend'; Measured = '79228162514264337593543950334'; Pending = 0; Expected = '0'; Budget = '79228162514264337593543950335'; Mode = 'block'; Decision = 'allow'; Reason = 'within-budget' }
    )
}

BeforeAll {
    $script:RepoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..' '..' '..')).Path
    $script:LibDir = Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'lib'
    $script:ModulePath = Join-Path $script:LibDir 'DrillCost.psm1'
    $script:FixtureDir = Join-Path $script:RepoRoot 'tests' 'drill-lifecycle' 'fixtures' 'cost'

    $script:OwnModuleName = @('DrillCost', 'DrillLifecycle.Common', 'ScanEngine.Common', 'ScanQuery', 'StageModule.Common', 'ScanJson')
    $script:ModulesBefore = @(Get-Module -All | Where-Object { $_.Name -in $script:OwnModuleName } | ForEach-Object { $_.Name })

    Import-Module (Join-Path $script:LibDir 'DrillLifecycle.Common.psm1')
    Import-Module (Join-Path $script:LibDir 'ScanEngine.Common.psm1')
    Import-Module $script:ModulePath

    function ConvertTo-Input {
        # The word unknown is $null, the word none is no budget; any other text is the decimal that it spells (in the invariant culture).
        param([Parameter(Mandatory)][string]$Text)
        if ($Text -ceq 'unknown' -or $Text -ceq 'none') { return $null }
        [decimal]::Parse($Text, [System.Globalization.CultureInfo]::InvariantCulture)
    }

    function Get-Refusal {
        param([Parameter(Mandatory)][scriptblock]$Script)
        try { [void](& $Script) }
        catch { return $_ }
        $null
    }

    # The state that the mock of Invoke-ScanLogQuery keeps, in one global that AfterAll removes.
    $global:DrillBudgetTest = @{ Calls = [System.Collections.Generic.List[object]]::new(); Reply = $null; Failure = $null }

    function Get-CostLineOf {
        # A cost line as Get-DrillCostLine writes it, for one run of the schedule weekly (a month, a state, an amount and a currency; an unavailable line has the reason that is given).
        param(
            [Parameter(Mandatory)][string]$Run,
            [Parameter(Mandatory)][string]$From,
            [Parameter(Mandatory)][string]$State,
            [AllowNull()][object]$Amount = $null,
            [AllowNull()][string]$Currency = $null,
            [string]$Schedule = 'weekly',
            [string]$Reason = 'engine-error'
        )
        [pscustomobject][ordered]@{
            runId           = $Run
            scheduleId      = $Schedule
            state           = $State
            amount          = $Amount
            bandwidthAmount = $null
            currency        = $Currency
            reason          = $(if ($State -ceq 'pending') { 'cost-pending' } elseif ($State -ceq 'unavailable') { $Reason } else { $null })
            queryWindow     = [pscustomobject][ordered]@{ fromUtc = $From; toUtc = $From.Substring(0, 10) + 'T23:59:59Z' }
            lagHours        = 72
            nextCheckUtc    = $(if ($State -ceq 'measured') { $null } else { '2026-12-31T00:00:00Z' })
            tagCoverage     = $null
        }
    }

    function Get-CostEventOf {
        # What Read-DrillLogEvent gives for a drill.cost line: the envelope members, the time of the row and the line.
        param([Parameter(Mandatory)][object]$Line, [Parameter(Mandatory)][string]$EventUtc)
        [pscustomobject][ordered]@{ Type = 'drill.cost'; EventUtc = $EventUtc; EventTime = [datetime]::new(2026, 1, 1, 0, 0, 0, [System.DateTimeKind]::Utc); RunId = $Line.runId; ScheduleId = $Line.scheduleId; Line = $Line }
    }

    function Get-LogRow {
        # A row of the answer of Invoke-ScanLogQuery: the line that a job wrote and the row time (a [datetime] of kind Utc, as ConvertFrom-Json makes it).
        param([Parameter(Mandatory)][object]$Line, [Parameter(Mandatory)][datetime]$Time)
        [pscustomobject]@{ EventUtc = $Time; Log_s = (New-LifecycleEvent -Type 'drill.cost' -Severity 'info' -Field (ConvertTo-DrillCostEventField -Line $Line)) }
    }

    function Use-LogReply {
        param([AllowEmptyCollection()][object[]]$Row = @(), [bool]$Partial = $false, [AllowNull()][object]$Failure = $null)
        $global:DrillBudgetTest.Calls.Clear()
        $global:DrillBudgetTest.Reply = [pscustomobject]@{ Rows = @($Row); Partial = $Partial }
        $global:DrillBudgetTest.Failure = $Failure
    }
}

AfterAll {
    Remove-Variable -Name DrillBudgetTest -Scope Global -ErrorAction SilentlyContinue
    foreach ($name in @('DrillCost', 'StageModule.Common', 'ScanQuery', 'ScanEngine.Common', 'DrillLifecycle.Common')) {
        if ($name -cin $script:ModulesBefore) { continue }
        Get-Module -Name $name -ErrorAction SilentlyContinue | ForEach-Object { Remove-Module -ModuleInfo $_ -ErrorAction SilentlyContinue }
    }
    # Removing a module that nests a shared one (StageModule.Common nests ScanJson) takes the shared module out of the table too, and the module that still holds it keeps a copy that nobody can see:
    # put back what was there before.
    if ('ScanJson' -cin $script:ModulesBefore -and $null -eq (Get-Module -Name 'ScanJson' -All -ErrorAction SilentlyContinue)) { Import-Module (Join-Path $script:LibDir 'ScanJson.psm1') }
}

Describe 'Test-DrillBudget: the ten vectors and the order of the rules' {
    It 'decides <Decision> (<Reason>) for: <Case>' -ForEach $script:Vector {
        $result = Test-DrillBudget -MeasuredUsd (ConvertTo-Input -Text $Measured) -PendingRuns $Pending -ExpectedUsd (ConvertTo-Input -Text $Expected) -BudgetUsd (ConvertTo-Input -Text $Budget) -Mode $Mode
        $result.decision | Should -BeExactly $Decision
        $result.reason | Should -BeExactly $Reason
    }

    It 'decides <Decision> (<Reason>) for the edge: <Case>' -ForEach $script:Edge {
        $result = Test-DrillBudget -MeasuredUsd (ConvertTo-Input -Text $Measured) -PendingRuns $Pending -ExpectedUsd (ConvertTo-Input -Text $Expected) -BudgetUsd (ConvertTo-Input -Text $Budget) -Mode $Mode
        $result.decision | Should -BeExactly $Decision
        $result.reason | Should -BeExactly $Reason
    }

    It 'has the two members decision and reason, in that order, and nothing else' {
        $result = Test-DrillBudget -MeasuredUsd 1 -PendingRuns 0 -ExpectedUsd 1 -BudgetUsd 100
        @($result.PSObject.Properties.Name) | Should -Be @('decision', 'reason')
        $result.decision | Should -BeOfType ([string])
    }

    It 'blocks a measured breach when the expected cost is unknown, before it warns about the unknown (the measured rule wins)' {
        (Test-DrillBudget -MeasuredUsd 100 -ExpectedUsd $null -BudgetUsd 100).decision | Should -BeExactly 'block'
        (Test-DrillBudget -MeasuredUsd 100.01 -PendingRuns 3 -ExpectedUsd $null -BudgetUsd 100).decision | Should -BeExactly 'block'
    }

    It 'never blocks without a budget, in any mode and for any spend' {
        foreach ($mode in @('block', 'warn')) {
            foreach ($measured in @($null, 0, 1000000)) {
                (Test-DrillBudget -MeasuredUsd $measured -PendingRuns 9 -ExpectedUsd 1000 -BudgetUsd $null -Mode $mode).decision | Should -BeExactly 'allow'
            }
        }
    }

    It 'never blocks in warn mode: every block is a warn with the reason of the rule that would have blocked' {
        foreach ($measured in @(0, 50, 99.99, 100, 100.01, 1000)) {
            foreach ($pending in @(0, 1, 5)) {
                foreach ($expected in @($null, 0, 5, 500)) {
                    (Test-DrillBudget -MeasuredUsd $measured -PendingRuns $pending -ExpectedUsd $expected -BudgetUsd 100 -Mode warn).decision | Should -Not -BeExactly 'block' -Because "$measured $pending $expected"
                }
            }
        }
    }

    It 'takes block as the default mode' {
        (Test-DrillBudget -MeasuredUsd 100 -ExpectedUsd 1 -BudgetUsd 100).decision | Should -BeExactly 'block'
    }

    It 'is exact in decimal: three tenths allow a budget of three tenths where binary floating point would block' {
        (0.1 + 0.2 -gt 0.3) | Should -BeTrue -Because 'the double sum is above 0.3, which is why the money is decimal'
        (Test-DrillBudget -MeasuredUsd ([decimal]0.1) -PendingRuns 1 -ExpectedUsd ([decimal]0.1) -BudgetUsd ([decimal]0.3)).decision | Should -BeExactly 'allow'
    }

    It 'reads a double that is passed as the decimal that it spells: 99.99 is 99.99' {
        (Test-DrillBudget -MeasuredUsd 99.99 -PendingRuns 0 -ExpectedUsd 0.01 -BudgetUsd 100).decision | Should -BeExactly 'allow'
        (Test-DrillBudget -MeasuredUsd 99.99 -PendingRuns 0 -ExpectedUsd 0.02 -BudgetUsd 100).decision | Should -BeExactly 'block'
    }

    It 'is pure: it reads no clock and no environment, and gives the same answer for the same input, called again' {
        $first = Test-DrillBudget -MeasuredUsd 90 -PendingRuns 1 -ExpectedUsd 5 -BudgetUsd 100
        $second = Test-DrillBudget -MeasuredUsd 90 -PendingRuns 1 -ExpectedUsd 5 -BudgetUsd 100
        $first.decision | Should -BeExactly $second.decision
        $first.reason | Should -BeExactly $second.reason
        $command = (Get-Command Test-DrillBudget).ScriptBlock.Ast
        $names = @($command.FindAll({ param($node) $node -is [System.Management.Automation.Language.CommandAst] }, $true) | ForEach-Object { $_.GetCommandName() })
        @($names | Where-Object { $_ -match '^(Invoke-|Get-Date|Get-Item|Get-Content|Start-Sleep|Write-)' }) | Should -BeNullOrEmpty
        $text = $command.Extent.Text
        $text | Should -Not -Match 'UtcNow|Get-Date|\$env:'
    }
}

Describe 'Test-DrillBudget: the arguments that it refuses' {
    It 'refuses a mode that is not exactly block or warn: <Mode>' -ForEach @(
        @{ Mode = 'Block' }
        @{ Mode = 'WARN' }
        @{ Mode = 'warn ' }
        @{ Mode = ' block' }
        @{ Mode = '' }
        @{ Mode = 'stop' }
        @{ Mode = 'bloc' }
    ) {
        $refusal = Get-Refusal { Test-DrillBudget -MeasuredUsd 1 -ExpectedUsd 1 -BudgetUsd 100 -Mode $Mode }
        $refusal | Should -Not -BeNullOrEmpty
        $refusal.Exception | Should -BeOfType ([System.ArgumentException])
        $refusal.Exception.ParamName | Should -BeExactly 'Mode'
    }

    It 'refuses a budget at or below zero: it is no budget, and a budget of zero would block every drill' {
        foreach ($budget in @(0, -1, -0.01)) {
            $refusal = Get-Refusal { Test-DrillBudget -MeasuredUsd 1 -ExpectedUsd 1 -BudgetUsd $budget }
            $refusal.Exception.ParamName | Should -BeExactly 'BudgetUsd' -Because "$budget"
        }
    }

    It 'refuses a spend or an expected cost below zero, and a count of pending runs below zero' {
        (Get-Refusal { Test-DrillBudget -MeasuredUsd -1 -ExpectedUsd 1 -BudgetUsd 100 }).Exception.ParamName | Should -BeExactly 'MeasuredUsd'
        (Get-Refusal { Test-DrillBudget -MeasuredUsd 1 -ExpectedUsd -1 -BudgetUsd 100 }).Exception.ParamName | Should -BeExactly 'ExpectedUsd'
        (Get-Refusal { Test-DrillBudget -MeasuredUsd 1 -PendingRuns -1 -ExpectedUsd 1 -BudgetUsd 100 }) | Should -Not -BeNullOrEmpty
    }

    It 'does not repeat a refused value in its message' {
        $refusal = Get-Refusal { Test-DrillBudget -MeasuredUsd 1 -ExpectedUsd 1 -BudgetUsd 100 -Mode 'SECRET-MODE-WORD' }
        $refusal.Exception.Message | Should -Not -Match 'SECRET-MODE-WORD'
    }
}

Describe 'Get-ScheduleSpendSummary: the spend of one calendar month and the expected cost of one drill' {
    BeforeAll {
        $script:October = [datetime]::new(2026, 10, 1, 0, 0, 0, [System.DateTimeKind]::Utc)
        $script:November = [datetime]::new(2026, 11, 1, 0, 0, 0, [System.DateTimeKind]::Utc)
        # Eight run ids: the summary groups by the run id, which it never parses.
        $script:Run = @(1..8 | ForEach-Object { 'dr-2026100' + $_ + '-0000000' + $_ })
    }

    It 'has no spend, no pending run and no expected cost for no event: nothing measured is a spend of zero, and zero is known' {
        $summary = Get-ScheduleSpendSummary -CostEvent @() -MonthStartUtc $script:October
        $summary.spendUsd | Should -Be 0
        $summary.spendReason | Should -BeNullOrEmpty
        $summary.measuredRuns | Should -Be 0
        $summary.pendingRuns | Should -Be 0
        $summary.expectedUsd | Should -BeNullOrEmpty
    }

    It 'sums the measured USD lines of the month, and only of the month: the month is the one of the first day of the query window' {
        $events = @(
            (Get-CostEventOf -EventUtc '2026-10-05T00:00:00Z' -Line (Get-CostLineOf -Run $script:Run[0] -From '2026-10-03T00:00:00Z' -State measured -Amount 10.5 -Currency USD))
            (Get-CostEventOf -EventUtc '2026-10-12T00:00:00Z' -Line (Get-CostLineOf -Run $script:Run[1] -From '2026-10-10T00:00:00Z' -State measured -Amount 4.25 -Currency USD))
            (Get-CostEventOf -EventUtc '2026-11-04T00:00:00Z' -Line (Get-CostLineOf -Run $script:Run[2] -From '2026-10-31T00:00:00Z' -State measured -Amount 1 -Currency USD))
            (Get-CostEventOf -EventUtc '2026-11-06T00:00:00Z' -Line (Get-CostLineOf -Run $script:Run[3] -From '2026-11-01T00:00:00Z' -State measured -Amount 100 -Currency USD))
            (Get-CostEventOf -EventUtc '2026-09-20T00:00:00Z' -Line (Get-CostLineOf -Run $script:Run[4] -From '2026-09-30T00:00:00Z' -State measured -Amount 1000 -Currency USD))
        )
        $october = Get-ScheduleSpendSummary -CostEvent $events -MonthStartUtc $script:October
        $october.spendUsd | Should -Be 15.75
        $october.measuredRuns | Should -Be 3
        $november = Get-ScheduleSpendSummary -CostEvent $events -MonthStartUtc $script:November
        $november.spendUsd | Should -Be 100
        $november.measuredRuns | Should -Be 1
    }

    It 'counts the month of the start of a drill that ends in the next month, and counts a run measured twice once' {
        $events = @(
            (Get-CostEventOf -EventUtc '2026-11-04T00:00:00Z' -Line (Get-CostLineOf -Run $script:Run[0] -From '2026-10-31T00:00:00Z' -State measured -Amount 7 -Currency USD))
            (Get-CostEventOf -EventUtc '2026-11-05T00:00:00Z' -Line (Get-CostLineOf -Run $script:Run[0] -From '2026-10-31T00:00:00Z' -State measured -Amount 7 -Currency USD))
        )
        $summary = Get-ScheduleSpendSummary -CostEvent $events -MonthStartUtc $script:October
        $summary.spendUsd | Should -Be 7
        $summary.measuredRuns | Should -Be 1
    }

    It 'takes the month from any day of the month that is given, and reads a local time as the instant that it is' {
        $events = @((Get-CostEventOf -EventUtc '2026-10-05T00:00:00Z' -Line (Get-CostLineOf -Run $script:Run[0] -From '2026-10-03T00:00:00Z' -State measured -Amount 3 -Currency USD)))
        (Get-ScheduleSpendSummary -CostEvent $events -MonthStartUtc ([datetime]::new(2026, 10, 17, 9, 0, 0, [System.DateTimeKind]::Utc))).spendUsd | Should -Be 3
        (Get-ScheduleSpendSummary -CostEvent $events -MonthStartUtc ([datetime]::new(2026, 10, 31, 23, 59, 59, [System.DateTimeKind]::Utc))).spendUsd | Should -Be 3
        (Get-ScheduleSpendSummary -CostEvent $events -MonthStartUtc ([datetime]::new(2026, 11, 1, 0, 0, 0, [System.DateTimeKind]::Utc))).spendUsd | Should -Be 0
        $refusal = Get-Refusal { Get-ScheduleSpendSummary -CostEvent $events -MonthStartUtc ([datetime]::new(2026, 10, 1, 0, 0, 0, [System.DateTimeKind]::Unspecified)) }
        $refusal.Exception | Should -BeOfType ([System.ArgumentException])
    }

    It 'makes the spend unknown when a measured line of the month is in another currency, and never converts or skips it' {
        $events = @(
            (Get-CostEventOf -EventUtc '2026-10-05T00:00:00Z' -Line (Get-CostLineOf -Run $script:Run[0] -From '2026-10-03T00:00:00Z' -State measured -Amount 10 -Currency USD))
            (Get-CostEventOf -EventUtc '2026-10-12T00:00:00Z' -Line (Get-CostLineOf -Run $script:Run[1] -From '2026-10-10T00:00:00Z' -State measured -Amount 5 -Currency EUR))
        )
        $summary = Get-ScheduleSpendSummary -CostEvent $events -MonthStartUtc $script:October
        $summary.spendUsd | Should -BeNullOrEmpty
        $summary.spendReason | Should -BeExactly 'currency-not-usd'
    }

    It 'does not count a measured line of another currency in another month, and a currency written as usd or Usd is not USD' {
        $other = @((Get-CostEventOf -EventUtc '2026-09-12T00:00:00Z' -Line (Get-CostLineOf -Run $script:Run[0] -From '2026-09-10T00:00:00Z' -State measured -Amount 5 -Currency EUR)))
        (Get-ScheduleSpendSummary -CostEvent $other -MonthStartUtc $script:October).spendUsd | Should -Be 0
        foreach ($currency in @('usd', 'Usd', 'US')) {
            $events = @((Get-CostEventOf -EventUtc '2026-10-12T00:00:00Z' -Line (Get-CostLineOf -Run $script:Run[0] -From '2026-10-10T00:00:00Z' -State measured -Amount 5 -Currency $currency)))
            (Get-ScheduleSpendSummary -CostEvent $events -MonthStartUtc $script:October).spendReason | Should -BeExactly 'currency-not-usd' -Because $currency
        }
    }

    It 'makes the spend unknown when a measured line has no amount or no currency' {
        $noAmount = @((Get-CostEventOf -EventUtc '2026-10-12T00:00:00Z' -Line (Get-CostLineOf -Run $script:Run[0] -From '2026-10-10T00:00:00Z' -State measured -Amount $null -Currency USD)))
        (Get-ScheduleSpendSummary -CostEvent $noAmount -MonthStartUtc $script:October).spendReason | Should -BeExactly 'unreadable'
        $noCurrency = @((Get-CostEventOf -EventUtc '2026-10-12T00:00:00Z' -Line (Get-CostLineOf -Run $script:Run[0] -From '2026-10-10T00:00:00Z' -State measured -Amount 5 -Currency $null)))
        (Get-ScheduleSpendSummary -CostEvent $noCurrency -MonthStartUtc $script:October).spendReason | Should -BeExactly 'unreadable'
    }

    It 'counts the runs of the month that have no measured line and whose latest line is pending or unavailable, once each, and no run that is measured or of another month: a failed read is a cost still to come' {
        $events = @(
            (Get-CostEventOf -EventUtc '2026-10-05T00:00:00Z' -Line (Get-CostLineOf -Run $script:Run[0] -From '2026-10-03T00:00:00Z' -State pending))
            (Get-CostEventOf -EventUtc '2026-10-06T00:00:00Z' -Line (Get-CostLineOf -Run $script:Run[0] -From '2026-10-03T00:00:00Z' -State pending))
            (Get-CostEventOf -EventUtc '2026-10-12T00:00:00Z' -Line (Get-CostLineOf -Run $script:Run[1] -From '2026-10-10T00:00:00Z' -State pending))
            (Get-CostEventOf -EventUtc '2026-10-14T00:00:00Z' -Line (Get-CostLineOf -Run $script:Run[2] -From '2026-10-12T00:00:00Z' -State pending))
            (Get-CostEventOf -EventUtc '2026-10-17T00:00:00Z' -Line (Get-CostLineOf -Run $script:Run[2] -From '2026-10-12T00:00:00Z' -State measured -Amount 2 -Currency USD))
            (Get-CostEventOf -EventUtc '2026-10-18T00:00:00Z' -Line (Get-CostLineOf -Run $script:Run[3] -From '2026-10-15T00:00:00Z' -State pending))
            (Get-CostEventOf -EventUtc '2026-10-19T00:00:00Z' -Line (Get-CostLineOf -Run $script:Run[3] -From '2026-10-15T00:00:00Z' -State unavailable))
            (Get-CostEventOf -EventUtc '2026-11-03T00:00:00Z' -Line (Get-CostLineOf -Run $script:Run[4] -From '2026-11-02T00:00:00Z' -State pending))
        )
        $summary = Get-ScheduleSpendSummary -CostEvent $events -MonthStartUtc $script:October
        # The runs 0 and 1 are pending and the run 3 ended unavailable: three runs whose cost is still to come. The run 2 is measured and the run 4 is of November.
        $summary.pendingRuns | Should -Be 3
        $summary.measuredRuns | Should -Be 1
        $summary.spendUsd | Should -Be 2
        (Get-ScheduleSpendSummary -CostEvent $events -MonthStartUtc $script:November).pendingRuns | Should -Be 1
    }

    It 'counts a run whose only line is unavailable as pending, whatever its reason, and gives it no amount and no guess: <Reason>' -ForEach @(
        @{ Reason = 'no-usage-found' }
        @{ Reason = 'cost-throttled' }
        @{ Reason = 'role' }
        @{ Reason = 'engine-error' }
    ) {
        $events = @((Get-CostEventOf -EventUtc '2026-10-19T00:00:00Z' -Line (Get-CostLineOf -Run $script:Run[0] -From '2026-10-15T00:00:00Z' -State unavailable -Reason $Reason)))
        $summary = Get-ScheduleSpendSummary -CostEvent $events -MonthStartUtc $script:October
        $summary.pendingRuns | Should -Be 1
        $summary.measuredRuns | Should -Be 0
        $summary.spendUsd | Should -Be 0
        $summary.spendReason | Should -BeNullOrEmpty
        $summary.expectedUsd | Should -BeNullOrEmpty
        (Get-ScheduleSpendSummary -CostEvent $events -MonthStartUtc $script:November).pendingRuns | Should -Be 0
    }

    It 'counts a run once, whatever the number, the kind and the order of its lines that are pending or unavailable' {
        $events = @(
            (Get-CostEventOf -EventUtc '2026-10-16T00:00:00Z' -Line (Get-CostLineOf -Run $script:Run[0] -From '2026-10-15T00:00:00Z' -State pending))
            (Get-CostEventOf -EventUtc '2026-10-17T00:00:00Z' -Line (Get-CostLineOf -Run $script:Run[0] -From '2026-10-15T00:00:00Z' -State unavailable))
            (Get-CostEventOf -EventUtc '2026-10-18T00:00:00Z' -Line (Get-CostLineOf -Run $script:Run[0] -From '2026-10-15T00:00:00Z' -State pending))
            (Get-CostEventOf -EventUtc '2026-10-19T00:00:00Z' -Line (Get-CostLineOf -Run $script:Run[0] -From '2026-10-15T00:00:00Z' -State unavailable -Reason 'cost-throttled'))
            (Get-CostEventOf -EventUtc '2026-10-20T00:00:00Z' -Line (Get-CostLineOf -Run $script:Run[0] -From '2026-10-15T00:00:00Z' -State unavailable -Reason 'no-usage-found'))
        )
        (Get-ScheduleSpendSummary -CostEvent $events -MonthStartUtc $script:October).pendingRuns | Should -Be 1
        (Get-ScheduleSpendSummary -CostEvent @($events[4], $events[3], $events[2], $events[1], $events[0]) -MonthStartUtc $script:October).pendingRuns | Should -Be 1
        (Get-ScheduleSpendSummary -CostEvent @($events[1], $events[4], $events[0], $events[3], $events[2]) -MonthStartUtc $script:October).pendingRuns | Should -Be 1
    }

    It 'does not count a run that has a measured line, whether the line that is not measured comes before it or after it: a measured line is final, and an unavailable line after it is no downgrade: <Case>' -ForEach @(
        @{ Case = 'unavailable then measured'; Order = @('unavailable', 'measured') }
        @{ Case = 'measured then unavailable'; Order = @('measured', 'unavailable') }
        @{ Case = 'measured then pending'; Order = @('measured', 'pending') }
        @{ Case = 'pending then measured'; Order = @('pending', 'measured') }
        @{ Case = 'pending, unavailable, measured'; Order = @('pending', 'unavailable', 'measured') }
        @{ Case = 'measured, unavailable, pending'; Order = @('measured', 'unavailable', 'pending') }
    ) {
        $events = @(for ($index = 0; $index -lt $Order.Count; $index++) {
                Get-CostEventOf -EventUtc ('2026-10-1{0}T00:00:00Z' -f ($index + 5)) -Line (Get-CostLineOf -Run $script:Run[0] -From '2026-10-12T00:00:00Z' -State $Order[$index] -Amount $(if ($Order[$index] -ceq 'measured') { [decimal]6 } else { $null }) -Currency $(if ($Order[$index] -ceq 'measured') { 'USD' } else { $null }))
            })
        $summary = Get-ScheduleSpendSummary -CostEvent $events -MonthStartUtc $script:October
        $summary.pendingRuns | Should -Be 0
        $summary.measuredRuns | Should -Be 1
        $summary.spendUsd | Should -Be 6
        $reversed = Get-ScheduleSpendSummary -CostEvent @($events[($events.Count - 1)..0]) -MonthStartUtc $script:October
        $reversed.pendingRuns | Should -Be 0
        $reversed.measuredRuns | Should -Be 1
    }

    It 'counts a run that is pending or unavailable in the month of its own window only: the month of the start of the drill, and none of the other months' {
        $events = @(
            (Get-CostEventOf -EventUtc '2026-11-02T00:00:00Z' -Line (Get-CostLineOf -Run $script:Run[0] -From '2026-10-30T00:00:00Z' -State unavailable))
            (Get-CostEventOf -EventUtc '2026-11-02T00:00:00Z' -Line (Get-CostLineOf -Run $script:Run[1] -From '2026-11-01T00:00:00Z' -State unavailable))
            (Get-CostEventOf -EventUtc '2026-11-03T00:00:00Z' -Line (Get-CostLineOf -Run $script:Run[2] -From '2026-11-02T00:00:00Z' -State pending))
        )
        (Get-ScheduleSpendSummary -CostEvent $events -MonthStartUtc $script:October).pendingRuns | Should -Be 1
        (Get-ScheduleSpendSummary -CostEvent $events -MonthStartUtc $script:November).pendingRuns | Should -Be 2
        (Get-ScheduleSpendSummary -CostEvent $events -MonthStartUtc ([datetime]::new(2026, 12, 1, 0, 0, 0, [System.DateTimeKind]::Utc))).pendingRuns | Should -Be 0
    }

    It 'reads a run by the time of its events, whatever the order of the list: a run that was pending and then ended unavailable counts once, and one that was unavailable and then measured not at all' {
        $events = @(
            (Get-CostEventOf -EventUtc '2026-10-19T00:00:00Z' -Line (Get-CostLineOf -Run $script:Run[0] -From '2026-10-15T00:00:00Z' -State unavailable))
            (Get-CostEventOf -EventUtc '2026-10-18T00:00:00Z' -Line (Get-CostLineOf -Run $script:Run[0] -From '2026-10-15T00:00:00Z' -State pending))
        )
        (Get-ScheduleSpendSummary -CostEvent $events -MonthStartUtc $script:October).pendingRuns | Should -Be 1
        (Get-ScheduleSpendSummary -CostEvent @($events[1], $events[0]) -MonthStartUtc $script:October).pendingRuns | Should -Be 1
        $later = @(
            (Get-CostEventOf -EventUtc '2026-10-21T00:00:00Z' -Line (Get-CostLineOf -Run $script:Run[0] -From '2026-10-15T00:00:00Z' -State measured -Amount 3 -Currency USD))
            (Get-CostEventOf -EventUtc '2026-10-19T00:00:00Z' -Line (Get-CostLineOf -Run $script:Run[0] -From '2026-10-15T00:00:00Z' -State unavailable))
        )
        (Get-ScheduleSpendSummary -CostEvent $later -MonthStartUtc $script:October).pendingRuns | Should -Be 0
        (Get-ScheduleSpendSummary -CostEvent @($later[1], $later[0]) -MonthStartUtc $script:October).pendingRuns | Should -Be 0
    }

    It 'takes the median of the last three measured lines as the expected cost: 10, 20 and 40 give 20, not the mean, not the last and not the middle of five' {
        $events = @(
            (Get-CostEventOf -EventUtc '2026-10-05T00:00:00Z' -Line (Get-CostLineOf -Run $script:Run[0] -From '2026-10-01T00:00:00Z' -State measured -Amount 1000 -Currency USD))
            (Get-CostEventOf -EventUtc '2026-10-12T00:00:00Z' -Line (Get-CostLineOf -Run $script:Run[1] -From '2026-10-08T00:00:00Z' -State measured -Amount 10 -Currency USD))
            (Get-CostEventOf -EventUtc '2026-10-19T00:00:00Z' -Line (Get-CostLineOf -Run $script:Run[2] -From '2026-10-15T00:00:00Z' -State measured -Amount 20 -Currency USD))
            (Get-CostEventOf -EventUtc '2026-10-26T00:00:00Z' -Line (Get-CostLineOf -Run $script:Run[3] -From '2026-10-22T00:00:00Z' -State measured -Amount 40 -Currency USD))
        )
        (Get-ScheduleSpendSummary -CostEvent $events -MonthStartUtc $script:October).expectedUsd | Should -Be 20
        (Get-ScheduleSpendSummary -CostEvent @($events[3], $events[0], $events[2], $events[1]) -MonthStartUtc $script:October).expectedUsd | Should -Be 20
    }

    It 'gives the one value for one measured line and the mean of two for two (the median of what there is), and nothing for none: <Name>' -ForEach @(
        @{ Name = 'one line'; Amount = @('12.5'); Expected = '12.5' }
        @{ Name = 'two lines'; Amount = @('10', '20'); Expected = '15' }
        @{ Name = 'two lines that are equal'; Amount = @('7', '7'); Expected = '7' }
        @{ Name = 'three lines with a repeated value'; Amount = @('5', '5', '9'); Expected = '5' }
    ) {
        $events = @(for ($index = 0; $index -lt $Amount.Count; $index++) {
                Get-CostEventOf -EventUtc ('2026-10-1{0}T00:00:00Z' -f $index) -Line (Get-CostLineOf -Run $script:Run[$index] -From ('2026-10-0{0}T00:00:00Z' -f ($index + 1)) -State measured -Amount ([decimal]$Amount[$index]) -Currency USD)
            })
        (Get-ScheduleSpendSummary -CostEvent $events -MonthStartUtc $script:October).expectedUsd | Should -Be ([decimal]$Expected)
    }

    It 'looks across months for the last three measured lines, and by the start of the drill and not by the time of the event' {
        $events = @(
            (Get-CostEventOf -EventUtc '2026-12-30T00:00:00Z' -Line (Get-CostLineOf -Run $script:Run[0] -From '2026-08-01T00:00:00Z' -State measured -Amount 999 -Currency USD))
            (Get-CostEventOf -EventUtc '2026-10-05T00:00:00Z' -Line (Get-CostLineOf -Run $script:Run[1] -From '2026-09-01T00:00:00Z' -State measured -Amount 2 -Currency USD))
            (Get-CostEventOf -EventUtc '2026-10-06T00:00:00Z' -Line (Get-CostLineOf -Run $script:Run[2] -From '2026-09-08T00:00:00Z' -State measured -Amount 4 -Currency USD))
            (Get-CostEventOf -EventUtc '2026-10-07T00:00:00Z' -Line (Get-CostLineOf -Run $script:Run[3] -From '2026-09-15T00:00:00Z' -State measured -Amount 6 -Currency USD))
        )
        (Get-ScheduleSpendSummary -CostEvent $events -MonthStartUtc $script:October).expectedUsd | Should -Be 4
    }

    It 'has no expected cost when one of the last three lines is not in USD or has no amount, and ignores a line of another currency that is older than the last three' {
        $events = @(
            (Get-CostEventOf -EventUtc '2026-09-05T00:00:00Z' -Line (Get-CostLineOf -Run $script:Run[0] -From '2026-09-01T00:00:00Z' -State measured -Amount 1 -Currency EUR))
            (Get-CostEventOf -EventUtc '2026-10-06T00:00:00Z' -Line (Get-CostLineOf -Run $script:Run[1] -From '2026-10-08T00:00:00Z' -State measured -Amount 4 -Currency USD))
            (Get-CostEventOf -EventUtc '2026-10-07T00:00:00Z' -Line (Get-CostLineOf -Run $script:Run[2] -From '2026-10-15T00:00:00Z' -State measured -Amount 6 -Currency USD))
            (Get-CostEventOf -EventUtc '2026-10-08T00:00:00Z' -Line (Get-CostLineOf -Run $script:Run[3] -From '2026-10-22T00:00:00Z' -State measured -Amount 8 -Currency USD))
        )
        (Get-ScheduleSpendSummary -CostEvent $events -MonthStartUtc $script:October).expectedUsd | Should -Be 6
        $recent = @($events[1], $events[2], (Get-CostEventOf -EventUtc '2026-10-08T00:00:00Z' -Line (Get-CostLineOf -Run $script:Run[3] -From '2026-10-22T00:00:00Z' -State measured -Amount 8 -Currency EUR)))
        (Get-ScheduleSpendSummary -CostEvent $recent -MonthStartUtc $script:October).expectedUsd | Should -BeNullOrEmpty
    }

    It 'breaks a tie of two runs that started on the same day by the run id, and does not count a pending or unavailable run in the expected cost' {
        $events = @(
            (Get-CostEventOf -EventUtc '2026-10-05T00:00:00Z' -Line (Get-CostLineOf -Run $script:Run[0] -From '2026-10-01T00:00:00Z' -State measured -Amount 1 -Currency USD))
            (Get-CostEventOf -EventUtc '2026-10-05T00:00:00Z' -Line (Get-CostLineOf -Run $script:Run[1] -From '2026-10-01T00:00:00Z' -State measured -Amount 2 -Currency USD))
            (Get-CostEventOf -EventUtc '2026-10-05T00:00:00Z' -Line (Get-CostLineOf -Run $script:Run[2] -From '2026-10-01T00:00:00Z' -State measured -Amount 3 -Currency USD))
            (Get-CostEventOf -EventUtc '2026-10-05T00:00:00Z' -Line (Get-CostLineOf -Run $script:Run[3] -From '2026-10-01T00:00:00Z' -State measured -Amount 400 -Currency USD))
            (Get-CostEventOf -EventUtc '2026-10-06T00:00:00Z' -Line (Get-CostLineOf -Run $script:Run[4] -From '2026-10-09T00:00:00Z' -State pending))
            (Get-CostEventOf -EventUtc '2026-10-06T00:00:00Z' -Line (Get-CostLineOf -Run $script:Run[5] -From '2026-10-09T00:00:00Z' -State unavailable))
        )
        # The runs 4, 3 and 2 are the last three (the highest run ids of the day): the median of 400, 3 and 2.
        (Get-ScheduleSpendSummary -CostEvent $events -MonthStartUtc $script:October).expectedUsd | Should -Be 3
    }

    It 'is exact in decimal when it adds' {
        $events = @(
            (Get-CostEventOf -EventUtc '2026-10-05T00:00:00Z' -Line (Get-CostLineOf -Run $script:Run[0] -From '2026-10-01T00:00:00Z' -State measured -Amount ([decimal]0.1) -Currency USD))
            (Get-CostEventOf -EventUtc '2026-10-06T00:00:00Z' -Line (Get-CostLineOf -Run $script:Run[1] -From '2026-10-02T00:00:00Z' -State measured -Amount ([decimal]0.2) -Currency USD))
        )
        (Get-ScheduleSpendSummary -CostEvent $events -MonthStartUtc $script:October).spendUsd | Should -BeExactly ([decimal]0.3)
    }

    It 'has the five members of the summary, in this order' {
        @((Get-ScheduleSpendSummary -CostEvent @() -MonthStartUtc $script:October).PSObject.Properties.Name) | Should -Be @('spendUsd', 'spendReason', 'measuredRuns', 'pendingRuns', 'expectedUsd')
    }
}

Describe 'Get-ScheduleSpendMonthToDate: the read of the drill.cost events of one schedule' {
    BeforeAll {
        $script:Context = [pscustomobject]@{ DeadlineUtc = [datetime]::UtcNow.AddMinutes(30); SubscriptionId = '00000000-0000-0000-0000-000000000000'; WorkspaceResourceId = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-example/providers/Microsoft.OperationalInsights/workspaces/law-example' }
        $script:Now = [datetime]::new(2026, 11, 11, 8, 0, 0, [System.DateTimeKind]::Utc)
        $script:November = [datetime]::new(2026, 11, 1, 0, 0, 0, [System.DateTimeKind]::Utc)
        $script:Run = @(1..5 | ForEach-Object { 'dr-2026110' + $_ + '-0000000' + $_ })
    }

    BeforeEach {
        Mock Invoke-ScanLogQuery -ModuleName DrillCost {
            $global:DrillBudgetTest.Calls.Add([pscustomobject]@{ Query = $Query; Timespan = $Timespan; TableName = $TableName })
            if ($null -ne $global:DrillBudgetTest.Failure) { throw $global:DrillBudgetTest.Failure }
            $global:DrillBudgetTest.Reply
        }
    }

    It 'sends one query: the marker, the type drill.cost and the schedule, no job column and no limit, over the interval from the month (or 90 days back) to now, for the console table' {
        Use-LogReply -Row @()
        [void](Get-ScheduleSpendMonthToDate -Context $script:Context -ScheduleId 'weekly' -MonthStartUtc $script:November -NowUtc $script:Now)
        $global:DrillBudgetTest.Calls.Count | Should -Be 1
        $call = $global:DrillBudgetTest.Calls[0]
        $call.TableName | Should -BeExactly 'ContainerAppConsoleLogs_CL'
        $call.Query | Should -BeExactly (Get-DrillEventQuery -Type 'drill.cost' -ScheduleId 'weekly')
        $call.Query | Should -Match 'startswith ''\{"schema":"forge\.lifecycle/1"'''
        $call.Query | Should -Match 'contains ''"type":"drill\.cost"'''
        $call.Query | Should -Match 'contains ''"scheduleId":"weekly"'''
        $call.Query | Should -Not -Match '(?i)job|\btake\b|\blimit\b|\btop\b'
        $call.Timespan | Should -BeExactly '2026-08-13T08:00:00Z/2026-11-11T08:00:00Z'
    }

    It 'reads from the first day of the month when that is earlier than 90 days back (a month that began long ago)' {
        Use-LogReply -Row @()
        [void](Get-ScheduleSpendMonthToDate -Context $script:Context -ScheduleId 'weekly' -MonthStartUtc ([datetime]::new(2026, 5, 20, 0, 0, 0, [System.DateTimeKind]::Utc)) -NowUtc $script:Now)
        $global:DrillBudgetTest.Calls[0].Timespan | Should -BeExactly '2026-05-01T00:00:00Z/2026-11-11T08:00:00Z'
    }

    It 'reads the lines that Write-DrillCostEvent writes: the writer and the reader agree, and the spend is the sum of the measured USD lines of the month' {
        $lines = @(
            (Get-CostLineOf -Run $script:Run[0] -From '2026-11-02T00:00:00Z' -State measured -Amount 12.5 -Currency USD)
            (Get-CostLineOf -Run $script:Run[1] -From '2026-11-04T00:00:00Z' -State measured -Amount 7.25 -Currency USD)
            (Get-CostLineOf -Run $script:Run[2] -From '2026-11-09T00:00:00Z' -State pending)
        )
        Use-LogReply -Row @(for ($index = 0; $index -lt $lines.Count; $index++) { Get-LogRow -Line $lines[$index] -Time ([datetime]::new(2026, 11, 5 + $index, 3, 0, 0, [System.DateTimeKind]::Utc)) })
        $summary = Get-ScheduleSpendMonthToDate -Context $script:Context -ScheduleId 'weekly' -MonthStartUtc $script:November -NowUtc $script:Now
        $summary.spendUsd | Should -Be 19.75
        $summary.pendingRuns | Should -Be 1
        $summary.measuredRuns | Should -Be 2
        $summary.expectedUsd | Should -Be 9.875
        $summary.spendReason | Should -BeNullOrEmpty
    }

    It 'never holds the lines of another schedule, whatever the query returned: the filter of the query is not trusted' {
        $own = Get-CostLineOf -Run $script:Run[0] -From '2026-11-02T00:00:00Z' -State measured -Amount 10 -Currency USD
        $foreign = Get-CostLineOf -Run $script:Run[1] -From '2026-11-02T00:00:00Z' -State measured -Amount 500 -Currency USD -Schedule 'weekly-2'
        $prefix = Get-CostLineOf -Run $script:Run[2] -From '2026-11-02T00:00:00Z' -State measured -Amount 600 -Currency USD -Schedule 'weekl'
        $manual = Get-CostLineOf -Run $script:Run[3] -From '2026-11-02T00:00:00Z' -State measured -Amount 700 -Currency USD -Schedule ''
        Use-LogReply -Row @((Get-LogRow -Line $own -Time $script:Now.AddDays(-5)), (Get-LogRow -Line $foreign -Time $script:Now.AddDays(-5)), (Get-LogRow -Line $prefix -Time $script:Now.AddDays(-5)), (Get-LogRow -Line $manual -Time $script:Now.AddDays(-5)))
        $summary = Get-ScheduleSpendMonthToDate -Context $script:Context -ScheduleId 'weekly' -MonthStartUtc $script:November -NowUtc $script:Now
        $summary.spendUsd | Should -Be 10
        $summary.measuredRuns | Should -Be 1
    }

    It 'makes the spend unknown (and never zero) when the read fails: <Name>' -ForEach @(
        @{ Name = 'a refused read'; Kind = 'rest'; Reason = 'read-failed' }
        @{ Name = 'a passed deadline'; Kind = 'deadline'; Reason = 'read-failed' }
        @{ Name = 'a table that is not there'; Kind = 'table'; Reason = 'table-missing' }
        @{ Name = 'a partial answer'; Kind = 'partial'; Reason = 'partial-read' }
        @{ Name = 'a line that is not an event'; Kind = 'garbage'; Reason = 'unreadable-event' }
        @{ Name = 'a row with no time'; Kind = 'notime'; Reason = 'unreadable-event' }
        @{ Name = 'a row with a local time'; Kind = 'localtime'; Reason = 'unreadable-event' }
        @{ Name = 'a line with a fraction in its window'; Kind = 'badwindow'; Reason = 'unreadable-event' }
    ) {
        $good = Get-CostLineOf -Run $script:Run[0] -From '2026-11-02T00:00:00Z' -State measured -Amount 10 -Currency USD
        switch ($Kind) {
            'rest' { Use-LogReply -Failure ([System.Management.Automation.ErrorRecord]::new([ScanAzRestFailed]::new(1, 500, '500', [string[]]@(), 'az rest POST failed.'), 'ScanAzRestFailed', [System.Management.Automation.ErrorCategory]::InvalidOperation, $null)) }
            'deadline' { Use-LogReply -Failure ([System.Management.Automation.ErrorRecord]::new([ScanDeadlineExceeded]::new('The module deadline passed before the request was sent.'), 'ScanDeadlineExceeded', [System.Management.Automation.ErrorCategory]::InvalidOperation, $null)) }
            'table' { Use-LogReply -Failure ([System.Management.Automation.ErrorRecord]::new([System.InvalidOperationException]::new('The table is not in the workspace.'), 'TableNotFound', [System.Management.Automation.ErrorCategory]::ObjectNotFound, 'ContainerAppConsoleLogs_CL')) }
            'partial' { Use-LogReply -Row @((Get-LogRow -Line $good -Time $script:Now.AddDays(-5))) -Partial $true }
            'garbage' { Use-LogReply -Row @((Get-LogRow -Line $good -Time $script:Now.AddDays(-5)), [pscustomobject]@{ EventUtc = $script:Now.AddDays(-4); Log_s = '{"schema":"forge.lifecycle/1","type":"drill.cost"' }) }
            'notime' { Use-LogReply -Row @([pscustomobject]@{ EventUtc = $null; Log_s = (Get-LogRow -Line $good -Time $script:Now).Log_s }) }
            'localtime' { Use-LogReply -Row @([pscustomobject]@{ EventUtc = [datetime]::new(2026, 11, 6, 3, 0, 0, [System.DateTimeKind]::Local); Log_s = (Get-LogRow -Line $good -Time $script:Now).Log_s }) }
            'badwindow' { Use-LogReply -Row @([pscustomobject]@{ EventUtc = $script:Now.AddDays(-3); Log_s = (Get-LogRow -Line $good -Time $script:Now).Log_s.Replace('2026-11-02T00:00:00Z', '2026-02-30T00:00:00Z') }) }
        }
        $summary = Get-ScheduleSpendMonthToDate -Context $script:Context -ScheduleId 'weekly' -MonthStartUtc $script:November -NowUtc $script:Now
        $summary.spendUsd | Should -BeNullOrEmpty
        $summary.spendReason | Should -BeExactly $Reason
        $summary.pendingRuns | Should -Be 0
        $summary.expectedUsd | Should -BeNullOrEmpty
    }

    It 'throws a mistake of the caller instead of calling it unknown: a schedule id that a query cannot carry, and a time of unspecified kind' {
        Use-LogReply -Row @()
        foreach ($id in @('', "a'b", 'a b', '-a', ('a' * 81), "a`n")) { (Get-Refusal { Get-ScheduleSpendMonthToDate -Context $script:Context -ScheduleId $id -MonthStartUtc $script:November -NowUtc $script:Now }) | Should -Not -BeNullOrEmpty -Because "[$id]" }
        (Get-Refusal { Get-ScheduleSpendMonthToDate -Context $script:Context -ScheduleId 'weekly' -MonthStartUtc ([datetime]::new(2026, 11, 1, 0, 0, 0, [System.DateTimeKind]::Unspecified)) -NowUtc $script:Now }) | Should -Not -BeNullOrEmpty
        $global:DrillBudgetTest.Calls.Count | Should -Be 0
    }

    It 'feeds the gate: the spend, the pending runs and the expected cost go to Test-DrillBudget, and an unknown spend warns' {
        $lines = @(
            (Get-CostLineOf -Run $script:Run[0] -From '2026-11-02T00:00:00Z' -State measured -Amount 40 -Currency USD)
            (Get-CostLineOf -Run $script:Run[1] -From '2026-11-04T00:00:00Z' -State measured -Amount 50 -Currency USD)
            (Get-CostLineOf -Run $script:Run[2] -From '2026-11-09T00:00:00Z' -State pending)
        )
        Use-LogReply -Row @(for ($index = 0; $index -lt $lines.Count; $index++) { Get-LogRow -Line $lines[$index] -Time ([datetime]::new(2026, 11, 5 + $index, 3, 0, 0, [System.DateTimeKind]::Utc)) })
        $summary = Get-ScheduleSpendMonthToDate -Context $script:Context -ScheduleId 'weekly' -MonthStartUtc $script:November -NowUtc $script:Now
        # 90 spent, one drill pending at 45 each, one more drill: 90 + 45 + 45 = 180.
        (Test-DrillBudget -MeasuredUsd $summary.spendUsd -PendingRuns $summary.pendingRuns -ExpectedUsd $summary.expectedUsd -BudgetUsd 180).decision | Should -BeExactly 'allow'
        (Test-DrillBudget -MeasuredUsd $summary.spendUsd -PendingRuns $summary.pendingRuns -ExpectedUsd $summary.expectedUsd -BudgetUsd 179.99).decision | Should -BeExactly 'block'
        Use-LogReply -Row @() -Partial $true
        $unknown = Get-ScheduleSpendMonthToDate -Context $script:Context -ScheduleId 'weekly' -MonthStartUtc $script:November -NowUtc $script:Now
        (Test-DrillBudget -MeasuredUsd $unknown.spendUsd -PendingRuns $unknown.pendingRuns -ExpectedUsd $unknown.expectedUsd -BudgetUsd 100).decision | Should -BeExactly 'warn'
    }

    It 'feeds the gate a drill whose read failed as a drill whose cost is still to come: an unavailable run is pending, so that a failed read is never read as a free drill' {
        $lines = @(
            (Get-CostLineOf -Run $script:Run[0] -From '2026-11-02T00:00:00Z' -State measured -Amount 40 -Currency USD)
            (Get-CostLineOf -Run $script:Run[1] -From '2026-11-04T00:00:00Z' -State measured -Amount 50 -Currency USD)
            (Get-CostLineOf -Run $script:Run[2] -From '2026-11-09T00:00:00Z' -State unavailable -Reason 'cost-throttled')
        )
        Use-LogReply -Row @(for ($index = 0; $index -lt $lines.Count; $index++) { Get-LogRow -Line $lines[$index] -Time ([datetime]::new(2026, 11, 5 + $index, 3, 0, 0, [System.DateTimeKind]::Utc)) })
        $summary = Get-ScheduleSpendMonthToDate -Context $script:Context -ScheduleId 'weekly' -MonthStartUtc $script:November -NowUtc $script:Now
        $summary.spendUsd | Should -Be 90
        $summary.spendReason | Should -BeNullOrEmpty
        $summary.measuredRuns | Should -Be 2
        $summary.pendingRuns | Should -Be 1
        $summary.expectedUsd | Should -Be 45
        # The numbers of the pending run above: 90 spent, one drill to come at 45 and one more drill: 90 + 45 + 45 = 180.
        (Test-DrillBudget -MeasuredUsd $summary.spendUsd -PendingRuns $summary.pendingRuns -ExpectedUsd $summary.expectedUsd -BudgetUsd 180).decision | Should -BeExactly 'allow'
        $blocked = Test-DrillBudget -MeasuredUsd $summary.spendUsd -PendingRuns $summary.pendingRuns -ExpectedUsd $summary.expectedUsd -BudgetUsd 179.99
        $blocked.decision | Should -BeExactly 'block'
        $blocked.reason | Should -BeExactly 'projected-over-budget'
    }
}
