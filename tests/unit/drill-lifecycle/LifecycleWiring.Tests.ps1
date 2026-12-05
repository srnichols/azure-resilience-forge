#Requires -Version 7.4

# The two guarded pieces that the lifecycle libraries leave to the entrypoints, wired into the real scripts and run in this process over fakes.
# (1) The default admission set of Invoke-DrillScheduler.ps1: when -AdmissionCheck is NOT bound the dispatcher holds a window for the orphan gate and for the
# budget gate; a bound list, even an empty one, is used as it is. The two gates are Test-OrphanGate and Test-DrillBudget, with the month-to-date spend of Get-ScheduleSpendMonthToDate;
# the two reads are mocked in the scope of this file (a mock in the scope of the module does not reach a script that imports it) and Test-DrillBudget is the real pure function.
# (2) The default post-drill hooks of Invoke-ScheduledDrill.ps1: when -PostDrillHook is NOT bound the runner builds the cost hook and, when a workspace is configured, the regression hook, and runs them after the claim
# has ended and before drill.completed is written; a bound list, even an empty one, is used as it is. The Azure doors (the claim, the Resource Graph read, the log query) are mocks; every other command is the real one, and the drill
# script is a stand-in that is started as a real child process.

BeforeAll {
    Set-StrictMode -Version Latest
    $script:RepoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..' '..' '..')).Path
    $script:LibDir = Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'lib'
    $script:ModulesBefore = @(Get-Module -All | ForEach-Object { $_.Name + '|' + $_.Path })
    foreach ($name in @('DrillLifecycle.Common', 'ScanEngine.Common', 'ScanQuery', 'DrillSchedule', 'TtlSweeper', 'DrillCost', 'DrillNotify')) { Import-Module (Join-Path $script:LibDir ($name + '.psm1')) }
    $script:DispatcherPath = Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'Invoke-DrillScheduler.ps1'
    $script:Now = [datetime]::new(2026, 10, 26, 4, 0, 0, [System.DateTimeKind]::Utc)
    $script:Sub = '00000000-0000-0000-0000-000000000000'
    $script:JobId = "/subscriptions/$($script:Sub)/resourceGroups/rg-forge-lc/providers/Microsoft.App/jobs/ca-forge-lc-runner-dev-westus"
    $script:SettingVariable = @('FORGE_SCHEDULES', 'FORGE_RUNNER_JOB_ID', 'FORGE_START_WINDOW_MINUTES', 'FORGE_WORKSPACE_RESOURCE_ID', 'FORGE_PROTECTED_RGS', 'FORGE_GLOBAL_MAX_CONCURRENT_DRILLS', 'FORGE_PER_CUSTOMER_MAX_CONCURRENT_DRILLS', 'FORGE_REQUIRED_VCPUS', 'FORGE_MAX_RUN_MINUTES', 'FORGE_REQUESTS', 'FORGE_ORPHAN_GATE', 'FORGE_BUDGET_GATE')
    $script:RunnerJobJson = ConvertTo-Json -Compress -Depth 8 -InputObject ([ordered]@{
            name = 'ca-forge-lc-runner-dev-westus'
            properties = [ordered]@{ configuration = [ordered]@{ triggerType = 'Manual' }; template = [ordered]@{ containers = @([ordered]@{ name = 'runner'; env = @([ordered]@{ name = 'FORGE_HEARTBEAT_MINUTES'; value = '10' }) }) } }
        })

    # What the mock of the ARM answers: no marker group exists, the runner job can be read and started. It keeps its record in a global variable, because a mock body runs in the scope of the module.
    $script:RestMock = {
        $world = Get-Variable -Name WiringWorld -Scope Global -ValueOnly
        $method = Get-Variable -Name Method -ValueOnly -ErrorAction SilentlyContinue
        if ($method -isnot [string]) { $method = 'GET' }
        $path = ($Uri -split '\?')[0]
        $world.Rest.Add($method + ' ' + $path)
        if ($method -ceq 'GET' -and $path -match '^/subscriptions/[^/]+/resourcegroups/[^/]+$') {
            $exception = [ScanAzRestFailed]::new(1, 404, 'ResourceGroupNotFound', [string[]]@(), 'az rest failed: status 404.')
            throw [System.Management.Automation.ErrorRecord]::new($exception, 'ScanAzRestFailed', [System.Management.Automation.ErrorCategory]::InvalidOperation, $null)
        }
        if ($method -ceq 'POST' -and $path -like '*/providers/Microsoft.App/jobs/*/start') { $world.Post.Add($path); return (ConvertFrom-Json -InputObject '{"name":"exec-1"}') }
        if ($method -ceq 'GET' -and $path -like '*/providers/Microsoft.App/jobs/*') { return (ConvertFrom-Json -InputObject $world.RunnerJobJson) }
        throw "the fake has no answer for $method $path"
    }

    function New-WiringWorld {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
        [CmdletBinding()]
        param()
        $world = [pscustomobject]@{
            RunnerJobJson = $script:RunnerJobJson
            Rest          = [System.Collections.Generic.List[string]]::new()
            Post          = [System.Collections.Generic.List[string]]::new()
            OrphanAnswer  = $null
            OrphanThrow   = $false
            OrphanCall    = [System.Collections.Generic.List[object]]::new()
            Spend         = @{}
            SpendThrow    = $false
            SpendCall     = [System.Collections.Generic.List[object]]::new()
        }
        Set-Variable -Name WiringWorld -Scope Global -Value $world
        $world
    }

    # The text of FORGE_SCHEDULES for a table of entries (Id, Customer, Cron, optional Budget), as Export-DrillSchedules writes the entries.
    function New-WiringSchedule {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
        [CmdletBinding()]
        param([Parameter(Mandatory)][object[]]$Entry)
        $list = foreach ($item in $Entry) {
            [ordered]@{
                scheduleId = $item.Id; customerId = $item.Customer; cellId = $item.Id; region = 'westus'; sourceCellRg = 'rg-forge-demo-source'; cron = $item.Cron
                ttlMinutes = 120; budgetUsd = $(if ($item.ContainsKey('Budget')) { $item.Budget } else { $null }); blackoutWindows = @()
            }
        }
        ConvertTo-Json -InputObject ([ordered]@{ schedules = @($list); skipped = @() }) -Compress -Depth 8
    }

    function New-WiringRequest {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
        [CmdletBinding()]
        param([string]$Id = 'req-test-0001', [string]$Customer = 'cust-a', [string]$Cell = 'a1', [string]$RequestedUtc = '2026-10-26T03:30:00Z')
        $approval = [ordered]@{ required = $false; state = 'not-required'; approver = $null; decidedUtc = $null }
        ConvertTo-Json -Compress -Depth 4 -InputObject ([ordered]@{ schema = 'forge.drill-request/1'; requestId = $Id; origin = 'manual'; signalIds = @(); customerId = $Customer; cellId = $Cell; requestedUtc = $RequestedUtc; approval = $approval })
    }

    function Set-WiringSpend {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
        [CmdletBinding()]
        param([Parameter(Mandatory)][string]$Schedule, [AllowNull()][object]$SpendUsd, [AllowNull()][object]$ExpectedUsd = $null, [int]$PendingRuns = 0, [string]$Reason = '')
        $script:World.Spend[$Schedule] = [pscustomobject][ordered]@{ spendUsd = $SpendUsd; spendReason = $(if ($Reason.Length -gt 0) { $Reason } else { $null }); measuredRuns = 1; pendingRuns = $PendingRuns; expectedUsd = $ExpectedUsd }
    }

    # Runs the dispatcher in this process with the variables that it reads set for the run only (every one of them is cleared first and given back as it was, with [NullString]::Value for one that was not set),
    # and the error stream of the console read for the run.
    function Invoke-WiringDispatcher {
        [CmdletBinding()]
        param([string]$SchedulesText, [hashtable]$Param = @{}, [hashtable]$Setting = @{})
        $lines = [System.Collections.Generic.List[string]]::new()
        $arguments = @{ RunnerJobId = $script:JobId; NowUtc = $script:Now; EventSink = { param($line) $lines.Add($line) }.GetNewClosure() }
        foreach ($key in $Param.Keys) { $arguments[$key] = $Param[$key] }
        $values = @{}
        foreach ($key in $script:SettingVariable) { $values[$key] = [NullString]::Value }
        $values['FORGE_SCHEDULES'] = $SchedulesText
        foreach ($key in $Setting.Keys) { $values[$key] = $Setting[$key] }
        $saved = @{}
        foreach ($key in $values.Keys) { $saved[$key] = [System.Environment]::GetEnvironmentVariable($key); [System.Environment]::SetEnvironmentVariable($key, $values[$key]) }
        $writer = [System.IO.StringWriter]::new()
        $oldError = [System.Console]::Error
        [System.Console]::SetError($writer)
        try {
            Set-Variable -Name LASTEXITCODE -Scope Global -Value -1
            & $script:DispatcherPath @arguments
            $exit = $LASTEXITCODE
        }
        finally {
            [System.Console]::SetError($oldError)
            foreach ($key in $saved.Keys) { if ($null -eq $saved[$key]) { [System.Environment]::SetEnvironmentVariable($key, [NullString]::Value) } else { [System.Environment]::SetEnvironmentVariable($key, $saved[$key]) } }
        }
        [pscustomobject]@{ Exit = $exit; Line = @($lines); Event = @($lines | ForEach-Object { ConvertFrom-Json -InputObject $_ }); Error = $writer.ToString() }
    }

    function Get-EventTypeList {
        param([Parameter(Mandatory)]$Run)
        @($Run.Event | ForEach-Object { $_.type })
    }
    function Get-HeldReason {
        param([Parameter(Mandatory)]$Run)
        @($Run.Event | Where-Object { $_.type -ceq 'admission.held' } | ForEach-Object { $_.reason })
    }
    $script:Daily0330 = '30 3 * * *'

    # The runner half: the script, the variables that it reads, a stand-in drill script (it writes the result that the test names and exits 0; it never touches Azure) and the history of earlier drills.
    $script:RunnerPath = Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'Invoke-ScheduledDrill.ps1'
    $script:Workspace = "/subscriptions/$($script:Sub)/resourceGroups/rg-x/providers/Microsoft.OperationalInsights/workspaces/log-forge-test"
    $script:RunnerVariable = @('FORGE_REGRESSION_POINTS', 'FORGE_WORKSPACE_RESOURCE_ID', 'FORGE_DRILL_SCRIPT', 'FORGE_SUBSCRIPTION_ID', 'CONTAINER_APP_JOB_EXECUTION_NAME', 'FORGE_HEARTBEAT_MINUTES', 'FORGE_MAX_RUN_MINUTES', 'FORGE_PROTECTED_RGS', 'FORGE_STAGE_PROFILE_PATH', 'FORGE_RESTORE_MODE', 'FORGE_RUN_ID', 'FORGE_SCHEDULE_ID', 'FORGE_WINDOW_START_UTC', 'FORGE_TARGET_JSON', 'STANDIN_RESULT')
    $script:StandIn = @'
[CmdletBinding(SupportsShouldProcess, ConfirmImpact = 'High')]
param([Parameter(Mandatory)][string]$SubscriptionId, [Parameter(Mandatory)][string]$Region, [Parameter(Mandatory)][string]$SourceCellRg, [Parameter(Mandatory)][string]$TwinRg, [string]$RunId, [int]$TtlMinutes = 480, [string]$ArtifactsDir)
if ($env:STANDIN_RESULT) { [System.IO.File]::WriteAllText((Join-Path $ArtifactsDir 'stage-6-result.json'), $env:STANDIN_RESULT) }
exit 0
'@

    function New-WiringRunnerWorld {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
        [CmdletBinding()]
        param()
        # What the mocks of the Azure doors answer and record. A mock body of a module runs in the scope of that module, so the record lives in a global variable.
        $world = [pscustomobject]@{
            Order         = [System.Collections.Generic.List[string]]::new()
            Graph         = [pscustomobject]@{ Rows = @([pscustomobject]@{ total = 3; tagged = 3 }); Truncated = $false }
            GraphFault    = ''
            GraphDelayMs  = 0
            GraphCall     = [System.Collections.Generic.List[object]]::new()
            Row           = @()
            QueryFault    = ''
            QueryPartial  = $false
            QueryCall     = [System.Collections.Generic.List[object]]::new()
            LineCall      = [System.Collections.Generic.List[object]]::new()
            RegressionCall = [System.Collections.Generic.List[object]]::new()
        }
        Set-Variable -Name WiringRunnerWorld -Scope Global -Value $world
        $world
    }

    # A drill.completed row of the console log: the line is the one that the runner writes (Write-LifecycleEvent), the time is the time of the row (five minutes after the window start).
    function New-HistoryRow {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
        [CmdletBinding()]
        param([Parameter(Mandatory)][string]$Start, [Parameter(Mandatory)][string]$Overall, [AllowNull()][object]$Score, [string]$Schedule = 'weekly-validation')
        $captured = [System.Collections.Generic.List[string]]::new()
        $field = [ordered]@{ runId = (Get-DrillRunId -ScheduleId $Schedule -WindowStartUtc $Start); scheduleId = $Schedule; overall = $Overall; score = $Score; durationSeconds = 5; state = 'completed'; exitCode = 0 }
        $severity = switch ($Overall) { 'pass' { 'info' } 'partial' { 'warning' } default { 'high' } }
        Write-LifecycleEvent -Type 'drill.completed' -Severity $severity -Field $field -Sink { param($line) $captured.Add($line) }.GetNewClosure()
        $style = [System.Globalization.DateTimeStyles]::AdjustToUniversal -bor [System.Globalization.DateTimeStyles]::AssumeUniversal
        [pscustomobject]@{ EventUtc = [datetime]::Parse($Start, [System.Globalization.CultureInfo]::InvariantCulture, $style).AddMinutes(5); Log_s = $captured[0] }
    }

    # -Count earlier drills of one schedule, a week apart, all with the same verdict and score, the newest first (-Offset weeks before the newest of the default set).
    function New-HistorySet {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
        [CmdletBinding()]
        param([Parameter(Mandatory)][int]$Count, [AllowNull()][object]$Score, [string]$Overall = 'pass', [string]$Schedule = 'weekly-validation', [int]$Offset = 0)
        $newest = [datetime]::new(2026, 10, 18, 2, 0, 0, [System.DateTimeKind]::Utc)
        @(for ($index = 0; $index -lt $Count; $index++) {
                New-HistoryRow -Start ($newest.AddDays(-7 * ($index + $Offset)).ToString('yyyy-MM-dd\THH:mm:ss\Z', [System.Globalization.CultureInfo]::InvariantCulture)) -Overall $Overall -Score $Score -Schedule $Schedule
            })
    }

    # Runs the runner in process: the claim, the end of the claim, the heartbeat and the readiness check are mocks of this file (the real child process is the stand-in), the variables that it reads are cleared
    # first and given back as they were, and the error stream of the console is read for the run.
    function Invoke-WiringRunner {
        [CmdletBinding()]
        param([hashtable]$Param = @{}, [hashtable]$Setting = @{}, [string]$Result = '{"overallResult":"pass","overall":60}')
        $lines = [System.Collections.Generic.List[string]]::new()
        $window = [pscustomobject]@{ scheduleId = 'weekly-validation'; windowStartUtc = '2026-10-25T02:00:00Z'; runId = (Get-DrillRunId -ScheduleId 'weekly-validation' -WindowStartUtc '2026-10-25T02:00:00Z') }
        $target = ConvertTo-Json -Compress -InputObject ([ordered]@{ customerId = 'contoso-demo'; cellId = 'weekly-validation'; region = 'westus'; sourceCellRg = 'rg-source'; ttlMinutes = 480 })
        $arguments = @{
            SubscriptionId = $script:Sub; ExecutionName = 'exec-a'; RunId = $window.runId; ScheduleId = $window.scheduleId; WindowStartUtc = $window.windowStartUtc; TargetJson = $target
            HeartbeatMinutes = 10; MaxRunMinutes = 300; SettleSeconds = 0; ArtifactsDir = $script:Artifacts; DrillScript = 'stand-in.ps1'; DrillScriptRoot = $script:StandInRoot
            EventSink = { param($line) $lines.Add($line) }.GetNewClosure()
        }
        foreach ($key in $Param.Keys) { $arguments[$key] = $Param[$key] }
        $values = @{}
        foreach ($key in $script:RunnerVariable) { $values[$key] = [NullString]::Value }
        $values['STANDIN_RESULT'] = $Result
        foreach ($key in $Setting.Keys) { $values[$key] = $Setting[$key] }
        $saved = @{}
        foreach ($key in $values.Keys) { $saved[$key] = [System.Environment]::GetEnvironmentVariable($key); [System.Environment]::SetEnvironmentVariable($key, $values[$key]) }
        $writer = [System.IO.StringWriter]::new()
        $oldError = [System.Console]::Error
        [System.Console]::SetError($writer)
        try {
            Set-Variable -Name LASTEXITCODE -Scope Global -Value -1
            & $script:RunnerPath @arguments
            $exit = $LASTEXITCODE
        }
        finally {
            [System.Console]::SetError($oldError)
            foreach ($key in $saved.Keys) { if ($null -eq $saved[$key]) { [System.Environment]::SetEnvironmentVariable($key, [NullString]::Value) } else { [System.Environment]::SetEnvironmentVariable($key, $saved[$key]) } }
        }
        [pscustomobject]@{ Exit = $exit; Line = @($lines); Event = @($lines | ForEach-Object { ConvertFrom-Json -InputObject $_ }); Error = $writer.ToString(); Window = $window }
    }
}

AfterAll {
    Remove-Variable -Name WiringWorld, WiringRunnerWorld, WiringRealCommand -Scope Global -ErrorAction SilentlyContinue
    # Removes only the repository modules that this file loaded; a module that an earlier file loaded stays, read-only while the others go, because Remove-Module also removes the modules that the removed one imported.
    $loadedModules = @(Get-Module -All | Where-Object { $_.Path -and $_.Path.StartsWith($script:RepoRoot, [System.StringComparison]::OrdinalIgnoreCase) })
    $addedNames = @($loadedModules | Where-Object { ($_.Name + '|' + $_.Path) -notin $script:ModulesBefore } | ForEach-Object { $_.Name } | Sort-Object -Unique)
    $shielded = @($loadedModules | Where-Object { ($_.Name + '|' + $_.Path) -in $script:ModulesBefore -and $_.AccessMode -eq [System.Management.Automation.ModuleAccessMode]::ReadWrite })
    foreach ($module in $shielded) { $module.AccessMode = [System.Management.Automation.ModuleAccessMode]::ReadOnly }
    try { if ($addedNames.Count -gt 0) { Remove-Module -Name $addedNames -ErrorAction SilentlyContinue } }
    finally { foreach ($module in $shielded) { $module.AccessMode = [System.Management.Automation.ModuleAccessMode]::ReadWrite } }
}

Describe 'Invoke-DrillScheduler.ps1: the default admission set' {
    BeforeEach {
        $script:World = New-WiringWorld
        Mock Invoke-ScanAzRest -ModuleName DrillSchedule -MockWith $script:RestMock
        Mock Test-OrphanGate {
            $world = Get-Variable -Name WiringWorld -Scope Global -ValueOnly
            $world.OrphanCall.Add([pscustomobject]@{ Mode = $Mode; SubscriptionId = $SubscriptionId; Now = $NowUtc; Protected = @($ProtectedGroup); MaxRunMinutes = $MaxRunMinutes })
            if ($world.OrphanThrow) { throw 'the orphan read failed' }
            if ($null -eq $world.OrphanAnswer) { throw 'Test-OrphanGate was called in a way that no test planned' }
            $world.OrphanAnswer
        }
        Mock Get-ScheduleSpendMonthToDate {
            $world = Get-Variable -Name WiringWorld -Scope Global -ValueOnly
            $world.SpendCall.Add([pscustomobject]@{ ScheduleId = $ScheduleId; MonthStartUtc = $MonthStartUtc; Now = $NowUtc })
            if ($world.SpendThrow) { throw 'the spend read failed' }
            if (-not $world.Spend.ContainsKey($ScheduleId)) { throw 'Get-ScheduleSpendMonthToDate was called in a way that no test planned' }
            $world.Spend[$ScheduleId]
        }
        $script:One = New-WiringSchedule -Entry @(@{ Id = 'a1'; Customer = 'cust-a'; Cron = $script:Daily0330; Budget = 100 })
    }

    It 'maps the two gates to a start or a hold, with the real Test-DrillBudget: <Case>' -ForEach @(
        @{ Case = 'orphans allow and no budget is set: started, and no spend is read'; Orphan = 'allow'; Budget = 'none'; Spend = 'none'; Mode = 'block'; Expect = 'started'; Reason = ''; SpendReads = 0 }
        @{ Case = 'orphans warn and no budget is set: started'; Orphan = 'warn'; Budget = 'none'; Spend = 'none'; Mode = 'block'; Expect = 'started'; Reason = ''; SpendReads = 0 }
        @{ Case = 'orphans block: held for orphans, and the budget is not read'; Orphan = 'block'; Budget = '100'; Spend = '10/5'; Mode = 'block'; Expect = 'held'; Reason = 'orphans'; SpendReads = 0 }
        @{ Case = 'orphans answer a word that is no decision: held for orphans (fail closed)'; Orphan = 'maybe'; Budget = 'none'; Spend = 'none'; Mode = 'block'; Expect = 'held'; Reason = 'orphans'; SpendReads = 0 }
        @{ Case = 'within budget (10 and 5 against 100): started'; Orphan = 'allow'; Budget = '100'; Spend = '10/5'; Mode = 'block'; Expect = 'started'; Reason = ''; SpendReads = 1 }
        @{ Case = 'measured spend at the budget: held for budget'; Orphan = 'allow'; Budget = '100'; Spend = '100/5'; Mode = 'block'; Expect = 'held'; Reason = 'budget'; SpendReads = 1 }
        @{ Case = 'projected over the budget (90 and 20 against 100): held for budget'; Orphan = 'allow'; Budget = '100'; Spend = '90/20'; Mode = 'block'; Expect = 'held'; Reason = 'budget'; SpendReads = 1 }
        @{ Case = 'an unknown spend only warns: started'; Orphan = 'allow'; Budget = '100'; Spend = 'unknown'; Mode = 'block'; Expect = 'started'; Reason = ''; SpendReads = 1 }
        @{ Case = 'an unknown expected cost only warns: started'; Orphan = 'allow'; Budget = '100'; Spend = '10/unknown'; Mode = 'block'; Expect = 'started'; Reason = ''; SpendReads = 1 }
        @{ Case = 'the budget gate in mode warn lets a breach through: started'; Orphan = 'allow'; Budget = '100'; Spend = '100/5'; Mode = 'warn'; Expect = 'started'; Reason = ''; SpendReads = 1 }
    ) {
        $script:World.OrphanAnswer = [pscustomobject]@{ Decision = $Orphan; Count = 0 }
        if ($Spend -ceq 'unknown') { Set-WiringSpend -Schedule 'a1' -SpendUsd $null -Reason 'read-failed' }
        elseif ($Spend -cne 'none') {
            $part = $Spend -split '/'
            Set-WiringSpend -Schedule 'a1' -SpendUsd ([decimal]$part[0]) -ExpectedUsd $(if ($part[1] -ceq 'unknown') { $null } else { [decimal]$part[1] })
        }
        $entry = @{ Id = 'a1'; Customer = 'cust-a'; Cron = $script:Daily0330 }
        if ($Budget -cne 'none') { $entry['Budget'] = [int]$Budget }
        $run = Invoke-WiringDispatcher -SchedulesText (New-WiringSchedule -Entry @($entry)) -Setting @{ FORGE_BUDGET_GATE = $Mode }
        $run.Exit | Should -Be 0
        $script:World.OrphanCall.Count | Should -Be 1
        $script:World.SpendCall.Count | Should -Be $SpendReads
        if ($Expect -ceq 'started') {
            Get-EventTypeList -Run $run | Should -Be @('drill.started', 'schedule.tick')
            $script:World.Post.Count | Should -Be 1
        }
        else {
            Get-EventTypeList -Run $run | Should -Be @('admission.held', 'schedule.tick')
            Get-HeldReason -Run $run | Should -Be @($Reason)
            $script:World.Post.Count | Should -Be 0 -Because 'a held window starts nothing'
        }
    }

    It 'holds the window when the orphan read fails or answers nothing, with the reason admission-blocked, and when the spend read fails' -ForEach @(
        @{ Fault = 'the orphan read throws'; OrphanThrow = $true; SpendThrow = $false }
        @{ Fault = 'the spend read throws'; OrphanThrow = $false; SpendThrow = $true }
    ) {
        $script:World.OrphanAnswer = [pscustomobject]@{ Decision = 'allow'; Count = 0 }
        $script:World.OrphanThrow = $OrphanThrow
        $script:World.SpendThrow = $SpendThrow
        $run = Invoke-WiringDispatcher -SchedulesText $script:One
        $run.Exit | Should -Be 0
        Get-EventTypeList -Run $run | Should -Be @('admission.held', 'schedule.tick')
        Get-HeldReason -Run $run | Should -Be @('admission-blocked')
        $script:World.Post.Count | Should -Be 0
    }

    It 'reads the orphan gate once for the tick and the spend once for each schedule, however many windows ask' {
        $script:World.OrphanAnswer = [pscustomobject]@{ Decision = 'allow'; Count = 0 }
        $entry = @(
            @{ Id = 'a1'; Customer = 'cust-a'; Cron = $script:Daily0330; Budget = 100 }
            @{ Id = 'b1'; Customer = 'cust-b'; Cron = $script:Daily0330; Budget = 100 }
            @{ Id = 'c1'; Customer = 'cust-c'; Cron = $script:Daily0330 }
        )
        foreach ($id in @('a1', 'b1')) { Set-WiringSpend -Schedule $id -SpendUsd ([decimal]10) -ExpectedUsd ([decimal]5) }
        $run = Invoke-WiringDispatcher -SchedulesText (New-WiringSchedule -Entry $entry)
        Get-EventTypeList -Run $run | Should -Be @('drill.started', 'drill.started', 'drill.started', 'schedule.tick')
        $script:World.OrphanCall.Count | Should -Be 1 -Because 'three windows, one read of the orphan gate'
        @($script:World.SpendCall | ForEach-Object { $_.ScheduleId } | Sort-Object) | Should -Be @('a1', 'b1') -Because 'c1 has no budget: nothing is read for it'
    }

    It 'reads the spend of the schedule that an approved request targets, once even when the schedule has its own window, and never by the request id' {
        $script:World.OrphanAnswer = [pscustomobject]@{ Decision = 'allow'; Count = 0 }
        Set-WiringSpend -Schedule 'a1' -SpendUsd ([decimal]100) -ExpectedUsd ([decimal]5)
        $request = '[' + (New-WiringRequest -Id 'req-test-0001') + ']'
        $schedule = New-WiringSchedule -Entry @(@{ Id = 'a1'; Customer = 'cust-a'; Cron = '0 1 * * *'; Budget = 100 })
        $run = Invoke-WiringDispatcher -SchedulesText $schedule -Setting @{ FORGE_REQUESTS = $request }
        $run.Exit | Should -Be 0
        @($script:World.SpendCall | ForEach-Object { $_.ScheduleId }) | Should -Be @('a1')
        Get-EventTypeList -Run $run | Should -Be @('admission.held', 'schedule.tick') -Because 'the target schedule is at its budget, and the request is held for it'
        Get-HeldReason -Run $run | Should -Be @('budget')
        $both = New-WiringSchedule -Entry @(@{ Id = 'a1'; Customer = 'cust-a'; Cron = $script:Daily0330; Budget = 100 })
        $script:World.SpendCall.Clear()
        $together = Invoke-WiringDispatcher -SchedulesText $both -Setting @{ FORGE_REQUESTS = $request }
        $together.Exit | Should -Be 0
        @($script:World.SpendCall | ForEach-Object { $_.ScheduleId }) | Should -Be @('a1') -Because 'the window of the schedule and the window of the request ask for the same key: one read'
    }

    It 'reads the month from its first instant: the first day of the month of the tick at 00:00:00 UTC, and the tick as the end' {
        $script:World.OrphanAnswer = [pscustomobject]@{ Decision = 'allow'; Count = 0 }
        Set-WiringSpend -Schedule 'a1' -SpendUsd ([decimal]1) -ExpectedUsd ([decimal]1)
        [void](Invoke-WiringDispatcher -SchedulesText $script:One)
        $script:World.SpendCall[0].MonthStartUtc | Should -Be ([datetime]::new(2026, 10, 1, 0, 0, 0, [System.DateTimeKind]::Utc))
        $script:World.SpendCall[0].MonthStartUtc.Kind | Should -Be ([System.DateTimeKind]::Utc)
        $script:World.SpendCall[0].Now | Should -Be $script:Now
    }

    It 'gives the orphan gate the subscription of the runner job, the tick, the protected groups and the longest run of the job' {
        $script:World.OrphanAnswer = [pscustomobject]@{ Decision = 'allow'; Count = 0 }
        $run = Invoke-WiringDispatcher -SchedulesText $script:One -Setting @{ FORGE_PROTECTED_RGS = 'rg-protected-one, rg-protected-two'; FORGE_MAX_RUN_MINUTES = '420' }
        $run.Exit | Should -Be 0
        $call = $script:World.OrphanCall[0]
        $call.SubscriptionId | Should -BeExactly $script:Sub
        $call.Now | Should -Be $script:Now
        @($call.Protected) | Should -Be @('rg-protected-one', 'rg-protected-two')
        $call.MaxRunMinutes | Should -Be 420
    }

    It 'takes the mode of each gate from its variable: <Case>' -ForEach @(
        @{ Case = 'the orphan gate is block when FORGE_ORPHAN_GATE is not set'; Variable = 'FORGE_ORPHAN_GATE'; Value = 'unset'; Mode = 'block' }
        @{ Case = 'the orphan gate is block when the variable is empty'; Variable = 'FORGE_ORPHAN_GATE'; Value = ''; Mode = 'block' }
        @{ Case = 'the orphan gate is block when the variable says block'; Variable = 'FORGE_ORPHAN_GATE'; Value = 'block'; Mode = 'block' }
        @{ Case = 'the orphan gate is warn when the variable says warn'; Variable = 'FORGE_ORPHAN_GATE'; Value = 'warn'; Mode = 'warn' }
    ) {
        $script:World.OrphanAnswer = [pscustomobject]@{ Decision = 'allow'; Count = 0 }
        $setting = @{}
        if ($Value -cne 'unset') { $setting[$Variable] = $Value }
        $run = Invoke-WiringDispatcher -SchedulesText $script:One -Setting $setting
        $run.Exit | Should -Be 0
        $script:World.OrphanCall[0].Mode | Should -BeExactly $Mode
        foreach ($key in @($Variable)) { [System.Environment]::GetEnvironmentVariables().Contains($key) | Should -BeFalse -Because 'the variable is given back as it was: removed' }
    }

    It 'refuses a mode that is not exactly block or warn (<Value> in <Variable>) with exit 1, one line on the error stream that does not repeat it, no event and no call' -ForEach @(
        @{ Variable = 'FORGE_ORPHAN_GATE'; Value = 'zzz-secret-mode'; Parameter = 'OrphanGate' }
        @{ Variable = 'FORGE_ORPHAN_GATE'; Value = 'Block'; Parameter = 'OrphanGate' }
        @{ Variable = 'FORGE_ORPHAN_GATE'; Value = 'WARN'; Parameter = 'OrphanGate' }
        @{ Variable = 'FORGE_ORPHAN_GATE'; Value = ' block'; Parameter = 'OrphanGate' }
        @{ Variable = 'FORGE_ORPHAN_GATE'; Value = ' '; Parameter = 'OrphanGate' }
        @{ Variable = 'FORGE_BUDGET_GATE'; Value = 'zzz-secret-mode'; Parameter = 'BudgetGate' }
        @{ Variable = 'FORGE_BUDGET_GATE'; Value = 'off'; Parameter = 'BudgetGate' }
        @{ Variable = 'FORGE_BUDGET_GATE'; Value = 'warn '; Parameter = 'BudgetGate' }
    ) {
        $script:World.OrphanAnswer = [pscustomobject]@{ Decision = 'allow'; Count = 0 }
        $run = Invoke-WiringDispatcher -SchedulesText $script:One -Setting @{ $Variable = $Value }
        $run.Exit | Should -Be 1
        $run.Line.Count | Should -Be 0 -Because 'a bad setting ends the run before any event'
        @($run.Error -split "`r?`n" | Where-Object { $_.Length -gt 0 }).Count | Should -Be 1
        $run.Error | Should -Match ('^Invoke-DrillScheduler failed: The setting ' + $Variable + ' is block or warn\.')
        if ($Value -ceq 'zzz-secret-mode') { $run.Error | Should -Not -Match 'zzz-secret-mode' }
        $script:World.Rest.Count | Should -Be 0
        $script:World.OrphanCall.Count | Should -Be 0
        $script:World.SpendCall.Count | Should -Be 0
    }

    It 'uses a bound list as it is, an empty one included: no default check, no read, and a bad value of a gate variable is not even looked at' -ForEach @(
        @{ Case = 'an empty list'; Mode = 'zzz'; Expect = 'started'; Reason = '' }
        @{ Case = 'a list of one check that blocks'; Mode = 'block'; Expect = 'held'; Reason = 'customer-limit' }
    ) {
        $check = if ($Expect -ceq 'held') { @({ [pscustomobject]@{ id = 'own'; decision = 'block'; reason = 'customer-limit' } }) } else { @() }
        $run = Invoke-WiringDispatcher -SchedulesText $script:One -Param @{ AdmissionCheck = $check } -Setting @{ FORGE_ORPHAN_GATE = $Mode; FORGE_BUDGET_GATE = $Mode }
        $run.Exit | Should -Be 0
        $script:World.OrphanCall.Count | Should -Be 0
        $script:World.SpendCall.Count | Should -Be 0
        if ($Expect -ceq 'started') { Get-EventTypeList -Run $run | Should -Be @('drill.started', 'schedule.tick') }
        else { Get-HeldReason -Run $run | Should -Be @($Reason) }
    }

    It 'imports TtlSweeper and DrillCost only inside an if statement (the set is built only when no list is bound), and never with -Force (syntax tree)' {
        $tree = [System.Management.Automation.Language.Parser]::ParseFile($script:DispatcherPath, [ref]$null, [ref]$null)
        $named = @($tree.FindAll({ param($node) $node -is [System.Management.Automation.Language.StringConstantExpressionAst] -and $node.Value -match 'TtlSweeper|DrillCost' }, $true))
        $named.Count | Should -BeGreaterOrEqual 1 -Because 'a scan that finds no import would pass for any script'
        foreach ($node in $named) {
            $ancestor = $node.Parent
            $inside = $false
            while ($null -ne $ancestor) {
                if ($ancestor -is [System.Management.Automation.Language.IfStatementAst]) { $inside = $true; break }
                $ancestor = $ancestor.Parent
            }
            $inside | Should -BeTrue -Because $node.Extent.Text
        }
        @($tree.FindAll({ param($node) $node -is [System.Management.Automation.Language.CommandParameterAst] -and $node.ParameterName -ieq 'Force' }, $true)).Count | Should -Be 0
    }

    It 'says in its help what it does when -AdmissionCheck is not given' {
        $help = Get-Help $script:DispatcherPath -Parameter AdmissionCheck
        $text = ($help.description | ForEach-Object { $_.Text }) -join ' '
        $text | Should -Match 'FORGE_ORPHAN_GATE'
        $text | Should -Match 'FORGE_BUDGET_GATE'
    }
}

Describe 'Invoke-ScheduledDrill.ps1: the default post-drill hooks, the cost line and the regression' {
    BeforeAll {
        $script:RunTemp = Join-Path ([System.IO.Path]::GetTempPath()) ('wiring-runner-' + [guid]::NewGuid().ToString('N'))
        $script:StandInRoot = Join-Path $script:RunTemp 'root'
        $script:Artifacts = Join-Path $script:RunTemp 'artifacts'
        foreach ($folder in @($script:StandInRoot, $script:Artifacts)) { $null = New-Item -ItemType Directory -Path $folder -Force }
        [System.IO.File]::WriteAllText((Join-Path $script:StandInRoot 'stand-in.ps1'), $script:StandIn)
        $script:RunId = Get-DrillRunId -ScheduleId 'weekly-validation' -WindowStartUtc '2026-10-25T02:00:00Z'
        $script:Marker = Get-DrillTwinGroupName -RunId $script:RunId
        $script:Instant = [System.Globalization.CultureInfo]::InvariantCulture
        $script:AsUtc = [System.Globalization.DateTimeStyles]::AdjustToUniversal -bor [System.Globalization.DateTimeStyles]::AssumeUniversal
        # The real commands, taken before any mock exists: a mock hooks the name of a command, also the name that a module puts in front of it, so a spy reaches the real one through its command object.
        Set-Variable -Name WiringRealCommand -Scope Global -Value @{
            Line       = Get-Command -Name Get-DrillCostLine -Module DrillCost -CommandType Function
            Regression = Get-Command -Name Get-DrillRegression -Module DrillNotify -CommandType Function
        }
    }
    AfterAll {
        Remove-Item -LiteralPath $script:RunTemp -Recurse -Force -ErrorAction SilentlyContinue
    }
    BeforeEach {
        Get-ChildItem -LiteralPath $script:Artifacts -Force | Remove-Item -Recurse -Force
        $script:RWorld = New-WiringRunnerWorld
        Mock Test-DrillDriverReady { $true }
        Mock Send-DrillHeartbeat { $true }
        Mock Enter-DrillRun {
            $world = Get-Variable -Name WiringRunnerWorld -Scope Global -ValueOnly
            $world.Order.Add('claim')
            [pscustomobject]@{ Outcome = 'claimed'; Reason = $null; ClaimedUtc = '2026-10-25T02:00:05Z'; ExecutionName = $ExecutionName; MarkerGroup = (Get-DrillTwinGroupName -RunId ([string]$Window.runId)) }
        }
        Mock Exit-DrillRun {
            $world = Get-Variable -Name WiringRunnerWorld -Scope Global -ValueOnly
            $world.Order.Add('exit:' + $State)
        }
        Mock Invoke-ScanAzGraph -ModuleName DrillCost -MockWith {
            $world = Get-Variable -Name WiringRunnerWorld -Scope Global -ValueOnly
            $world.Order.Add('graph')
            $world.GraphCall.Add([pscustomobject]@{ Context = $Context; Query = $Query })
            if ($world.GraphDelayMs -gt 0) { Start-Sleep -Milliseconds $world.GraphDelayMs }
            if ($world.GraphFault -ceq 'plain') { throw 'the graph read failed: a message that must never reach the error stream' }
            if ($world.GraphFault -ceq 'wrapper') {
                $exception = [ScanAzRestFailed]::new(1, 500, 'InternalServerError', [string[]]@(), 'az rest failed: status 500.')
                throw [System.Management.Automation.ErrorRecord]::new($exception, 'ScanAzRestFailed', [System.Management.Automation.ErrorCategory]::InvalidOperation, $null)
            }
            $world.Graph
        }
        Mock Invoke-ScanLogQuery {
            $world = Get-Variable -Name WiringRunnerWorld -Scope Global -ValueOnly
            $world.Order.Add('query')
            $world.QueryCall.Add([pscustomobject]@{ Context = $Context; Query = $Query; Timespan = $Timespan; TableName = $TableName })
            if ($world.QueryFault -ceq 'plain') { throw 'the log read failed: a message that must never reach the error stream' }
            if ($world.QueryFault -ceq 'table') { throw [System.Management.Automation.ErrorRecord]::new([System.InvalidOperationException]::new('the table is not there'), 'TableNotFound', [System.Management.Automation.ErrorCategory]::ObjectNotFound, $TableName) }
            [pscustomobject]@{ Rows = @($world.Row); Partial = [bool]$world.QueryPartial }
        }
        # Two spies: they record what the hook passed and then run the real function.
        Mock Get-DrillCostLine {
            $world = Get-Variable -Name WiringRunnerWorld -Scope Global -ValueOnly
            $world.LineCall.Add([pscustomobject]@{ RunId = $RunId; ScheduleId = $ScheduleId; TwinRg = $TwinRg; Start = $DrillStartUtc; End = $DrillEndUtc; Now = $NowUtc; TagCoverage = $TagCoverage; Estimate = $Estimate })
            & (Get-Variable -Name WiringRealCommand -Scope Global -ValueOnly).Line @PesterBoundParameters
        }
        Mock Get-DrillRegression {
            $world = Get-Variable -Name WiringRunnerWorld -Scope Global -ValueOnly
            $world.RegressionCall.Add([pscustomobject]@{ History = @($History); Current = $Current; Points = $Points })
            & (Get-Variable -Name WiringRealCommand -Scope Global -ValueOnly).Regression @PesterBoundParameters
        }
    }

    It 'runs the cost hook and then the regression hook, after the claim has ended and before drill.completed: started, cost, regressed, completed' {
        $script:RWorld.Row = @(New-HistorySet -Count 5 -Score 90)
        $before = [datetime]::UtcNow
        $run = Invoke-WiringRunner -Param @{ WorkspaceResourceId = $script:Workspace } -Result '{"overallResult":"partial","overall":55}'
        $after = [datetime]::UtcNow
        $run.Exit | Should -Be 0
        @($run.Event | ForEach-Object { $_.type }) | Should -Be @('drill.started', 'drill.cost', 'drill.regressed', 'drill.completed')
        @($script:RWorld.Order) | Should -Be @('claim', 'exit:completed', 'graph', 'query') -Because 'both hooks run after Exit-DrillRun, the cost hook first'
        $run.Error | Should -BeExactly ''
        $cost = $run.Event[1]
        ($cost.runId, $cost.scheduleId, $cost.state, $cost.reason, $cost.severity) -join ',' | Should -BeExactly "$($script:RunId),weekly-validation,pending,cost-pending,info"
        $cost.amount | Should -BeNullOrEmpty
        ($cost.tagCoverage.tagged, $cost.tagCoverage.untagged) -join ',' | Should -BeExactly '3,0'
        @($cost.PSObject.Properties.Name) | Should -Not -Contain 'estimate'
        $next = [datetime]::ParseExact([regex]::Match($run.Line[1], '"nextCheckUtc":"([^"]+)"').Groups[1].Value, 'yyyy-MM-dd\THH:mm:ss\Z', $script:Instant, $script:AsUtc)
        $next | Should -BeGreaterOrEqual $before.AddHours(72).AddSeconds(-1) -Because 'the drill ends when the hook runs, and the first check is the end plus 72 hours'
        $next | Should -BeLessOrEqual $after.AddHours(72).AddSeconds(1)
        $call = $script:RWorld.LineCall[0]
        ($call.RunId, $call.ScheduleId, $call.TwinRg) -join ',' | Should -BeExactly "$($script:RunId),weekly-validation,$($script:Marker)"
        $call.Now | Should -Be $call.End -Because 'the line is made at the end of the drill, so that it is pending and nothing is read'
        $call.End | Should -BeGreaterOrEqual $before
        $call.End | Should -BeLessOrEqual $after
        [int][System.Math]::Round(($call.End - $call.Start).TotalSeconds) | Should -Be $run.Event[3].durationSeconds -Because 'the drill started its duration before the hook'
        ($call.TagCoverage.tagged, $call.TagCoverage.untagged) -join ',' | Should -BeExactly '3,0'
        $call.Estimate | Should -BeNullOrEmpty
        $query = $script:RWorld.GraphCall[0].Query
        $query | Should -Match ([regex]::Escape($script:Marker)) -Because 'the coverage is read over the marker group of the run'
        $query | Should -Match ([regex]::Escape($script:RunId)) -Because 'and counts the resources that carry the id of the run'
        $regressed = $run.Event[2]
        ($regressed.runId, $regressed.scheduleId, $regressed.baseline, $regressed.current, $regressed.drop, $regressed.points, $regressed.baselineOverall, $regressed.overall, $regressed.basis, $regressed.severity) -join ',' |
            Should -BeExactly "$($script:RunId),weekly-validation,90,55,35,10,pass,partial,both,warning"
        ($run.Event[3].overall, $run.Event[3].score, $run.Event[3].state, $run.Event[3].exitCode) -join ',' | Should -BeExactly 'partial,55,completed,0'
    }

    It 'gives each hook a call context of its own, built when the hook starts: this subscription, this workspace and a deadline ten minutes ahead (not the end of the longest run)' {
        $script:RWorld.GraphDelayMs = 1500
        $script:RWorld.Row = @(New-HistorySet -Count 5 -Score 90)
        $before = [datetime]::UtcNow
        $null = Invoke-WiringRunner -Param @{ WorkspaceResourceId = $script:Workspace }
        $after = [datetime]::UtcNow
        $costContext = $script:RWorld.GraphCall[0].Context
        $queryContext = $script:RWorld.QueryCall[0].Context
        foreach ($context in @($costContext, $queryContext)) {
            $context.SubscriptionId | Should -BeExactly $script:Sub
            $context.WorkspaceResourceId | Should -BeExactly $script:Workspace
            $context.DeadlineUtc.Kind | Should -Be ([System.DateTimeKind]::Utc)
            $context.DeadlineUtc | Should -BeGreaterThan $before.AddMinutes(10) -Because 'the hook starts after the run has started'
            $context.DeadlineUtc | Should -BeLessOrEqual $after.AddMinutes(10) -Because 'the claim context of the run ends at its start plus the longest run, which is far later'
        }
        $queryContext.DeadlineUtc | Should -BeGreaterThan $costContext.DeadlineUtc.AddSeconds(1) -Because 'the regression hook starts after the 1.5 seconds that the cost hook took, and builds its own context then'
    }

    It 'builds no regression hook when no workspace is configured, because the history cannot be read: no log query, and the cost hook still runs' -ForEach @(
        @{ Via = 'no workspace at all' }
        @{ Via = 'a workspace that is an empty text' }
    ) {
        $script:RWorld.Row = @(New-HistorySet -Count 5 -Score 90)
        $param = @{}
        if ($Via -cne 'no workspace at all') { $param['WorkspaceResourceId'] = '' }
        $run = Invoke-WiringRunner -Param $param -Result '{"overallResult":"partial","overall":55}'
        $run.Exit | Should -Be 0
        @($run.Event | ForEach-Object { $_.type }) | Should -Be @('drill.started', 'drill.cost', 'drill.completed')
        $script:RWorld.QueryCall.Count | Should -Be 0
        $script:RWorld.GraphCall.Count | Should -Be 1
        $script:RWorld.GraphCall[0].Context.WorkspaceResourceId | Should -BeExactly ''
    }

    It 'takes the workspace from the variable of the job as well as from the parameter' {
        $script:RWorld.Row = @(New-HistorySet -Count 5 -Score 90)
        $run = Invoke-WiringRunner -Setting @{ FORGE_WORKSPACE_RESOURCE_ID = $script:Workspace } -Result '{"overallResult":"partial","overall":55}'
        @($run.Event | ForEach-Object { $_.type }) | Should -Be @('drill.started', 'drill.cost', 'drill.regressed', 'drill.completed')
        $script:RWorld.QueryCall[0].Context.WorkspaceResourceId | Should -BeExactly $script:Workspace
    }

    It 'uses a bound list as it is, an empty one included: no default hook is built and nothing is read, a bound hook gets the six members, and a bound hook that fails has the line without a name: <Case>' -ForEach @(
        @{ Case = 'an empty list'; Hook = 'none' }
        @{ Case = 'a hook that records'; Hook = 'record' }
        @{ Case = 'a hook that throws'; Hook = 'throw' }
    ) {
        $seen = [pscustomobject]@{ Calls = 0; Info = $null }
        $param = @{ WorkspaceResourceId = $script:Workspace }
        if ($Hook -ceq 'none') { $param['PostDrillHook'] = [scriptblock[]]@() }
        elseif ($Hook -ceq 'record') { $param['PostDrillHook'] = [scriptblock[]]@({ param($info) $seen.Calls++; $seen.Info = $info }.GetNewClosure()) }
        else { $param['PostDrillHook'] = [scriptblock[]]@({ param($info) throw "a hook failed for $($info.RunId): a message that must never reach the error stream" }) }
        $script:RWorld.Row = @(New-HistorySet -Count 5 -Score 90)
        $run = Invoke-WiringRunner -Param $param -Result '{"overallResult":"partial","overall":55}'
        $run.Exit | Should -Be 0
        @($run.Event | ForEach-Object { $_.type }) | Should -Be @('drill.started', 'drill.completed')
        $script:RWorld.GraphCall.Count | Should -Be 0
        $script:RWorld.QueryCall.Count | Should -Be 0
        $failure = @($run.Error -split "`r?`n" | Where-Object { $_.Length -gt 0 })
        if ($Hook -ceq 'record') {
            $seen.Calls | Should -Be 1
            @($seen.Info.PSObject.Properties.Name) | Should -Be @('RunId', 'Overall', 'Score', 'DurationSeconds', 'ArtifactsDir', 'MarkerGroup')
            ($seen.Info.RunId, $seen.Info.Overall, $seen.Info.Score, $seen.Info.ArtifactsDir, $seen.Info.MarkerGroup) -join ',' | Should -BeExactly "$($script:RunId),partial,55,$($script:Artifacts),$($script:Marker)"
            $failure.Count | Should -Be 0
        }
        elseif ($Hook -ceq 'throw') { $failure | Should -Be @('A post-drill hook failed; the verdict is unchanged.') }
        else { $failure.Count | Should -Be 0 }
    }

    It 'hands the estimate of the drill to the cost line only when the protect result in the artifacts folder is the one of this run: <Case>' -ForEach @(
        @{ Case = 'a result of this run'; Write = 'own'; Expect = $true }
        @{ Case = 'a result of another run'; Write = 'other'; Expect = $false }
        @{ Case = 'no result file'; Write = 'none'; Expect = $false }
    ) {
        if ($Write -cne 'none') {
            $owner = if ($Write -ceq 'own') { $script:RunId } else { 'dr-20261018-00000000' }
            $module = [ordered]@{ module = [ordered]@{ id = 'egress-cost-model' }; cost = [ordered]@{ estimatedUsd = 1.25 }; findings = @([ordered]@{ severity = 'info'; title = 'Estimated egress cost of the drill: 1.25 USD' }) }
            [System.IO.File]::WriteAllText((Join-Path $script:Artifacts 'stage-0-protect-result.json'), (ConvertTo-Json -InputObject ([ordered]@{ runId = $owner; moduleResults = @($module) }) -Depth 6))
        }
        $run = Invoke-WiringRunner
        $cost = $run.Event[1]
        $cost.type | Should -BeExactly 'drill.cost'
        if ($Expect) {
            ($cost.estimate.usd, $cost.estimate.line) -join '|' | Should -BeExactly '1.25|Estimated egress cost of the drill: 1.25 USD'
            $script:RWorld.LineCall[0].Estimate.usd | Should -Be 1.25
        }
        else {
            @($cost.PSObject.Properties.Name) | Should -Not -Contain 'estimate'
            $script:RWorld.LineCall[0].Estimate | Should -BeNullOrEmpty
        }
    }

    It 'writes the cost line with no tag coverage when the coverage read fails the way that the Azure wrappers fail: an unknown coverage is never passed off as a clean one' {
        $script:RWorld.GraphFault = 'wrapper'
        $run = Invoke-WiringRunner
        $run.Exit | Should -Be 0
        @($run.Event | ForEach-Object { $_.type }) | Should -Be @('drill.started', 'drill.cost', 'drill.completed')
        $run.Error | Should -BeExactly ''
        $run.Event[1].tagCoverage | Should -BeNullOrEmpty
        $script:RWorld.LineCall[0].TagCoverage | Should -BeNullOrEmpty
    }

    It 'keeps the verdict, the exit code and the other events when a default hook fails, and says on the error stream which hook failed and nothing else: <Hook>' -ForEach @(
        @{ Hook = 'cost'; Fault = 'GraphFault'; Expect = @('drill.started', 'drill.regressed', 'drill.completed') }
        @{ Hook = 'regression'; Fault = 'QueryFault'; Expect = @('drill.started', 'drill.cost', 'drill.completed') }
    ) {
        $script:RWorld.Row = @(New-HistorySet -Count 5 -Score 90)
        $script:RWorld.$Fault = 'plain'
        $run = Invoke-WiringRunner -Param @{ WorkspaceResourceId = $script:Workspace } -Result '{"overallResult":"partial","overall":55}'
        $run.Exit | Should -Be 0
        @($run.Event | ForEach-Object { $_.type }) | Should -Be $Expect
        ($run.Event[-1].overall, $run.Event[-1].score, $run.Event[-1].state, $run.Event[-1].exitCode) -join ',' | Should -BeExactly 'partial,55,completed,0'
        @($script:RWorld.Order | Where-Object { $_ -like 'exit:*' }) | Should -Be @('exit:completed')
        @($run.Error -split "`r?`n" | Where-Object { $_.Length -gt 0 }) | Should -Be @("A post-drill hook failed: $Hook; the verdict is unchanged.")
    }

    It 'writes drill.regressed only for a regressed drill, with the bound of the job: <Case>' -ForEach @(
        @{ Case = 'a score of 88 against a baseline of 90 is within the bound'; Earlier = 5; Result = '{"overallResult":"pass","overall":88}'; Bound = ''; Expect = 'none'; Points = 10 }
        @{ Case = 'a score of 55 against 90 falls by 35, more than the default bound of 10'; Earlier = 5; Result = '{"overallResult":"pass","overall":55}'; Bound = ''; Expect = 'score'; Points = 10 }
        @{ Case = 'the same fall with FORGE_REGRESSION_POINTS=50 is within the bound'; Earlier = 5; Result = '{"overallResult":"pass","overall":55}'; Bound = '50'; Expect = 'none'; Points = 50 }
        @{ Case = 'the same fall with FORGE_REGRESSION_POINTS=30 is a regression'; Earlier = 5; Result = '{"overallResult":"pass","overall":55}'; Bound = '30'; Expect = 'score'; Points = 30 }
        @{ Case = 'two earlier drills are too few to judge, and too few is never an alert'; Earlier = 2; Result = '{"overallResult":"pass","overall":55}'; Bound = ''; Expect = 'none'; Points = 10 }
        @{ Case = 'a drill that left no result is an error with no score: regressed by its verdict against a passing baseline'; Earlier = 5; Result = ''; Bound = ''; Expect = 'verdict'; Points = 10 }
    ) {
        $script:RWorld.Row = @(New-HistorySet -Count $Earlier -Score 90)
        $setting = @{}
        if ($Bound -cne '') { $setting['FORGE_REGRESSION_POINTS'] = $Bound }
        $run = Invoke-WiringRunner -Param @{ WorkspaceResourceId = $script:Workspace } -Setting $setting -Result $Result
        $run.Exit | Should -Be 0
        $run.Error | Should -BeExactly ''
        $script:RWorld.RegressionCall.Count | Should -Be 1
        $script:RWorld.RegressionCall[0].Points | Should -Be $Points
        $type = @($run.Event | ForEach-Object { $_.type })
        if ($Expect -ceq 'none') { $type | Should -Be @('drill.started', 'drill.cost', 'drill.completed') }
        else {
            $type | Should -Be @('drill.started', 'drill.cost', 'drill.regressed', 'drill.completed')
            ($run.Event[2].basis, $run.Event[2].points) -join ',' | Should -BeExactly "$Expect,$Points"
        }
    }

    It 'reads the earlier drills with one query of the drill.completed events of the console log of the last 90 days' {
        $script:RWorld.Row = @(New-HistorySet -Count 5 -Score 90)
        $null = Invoke-WiringRunner -Param @{ WorkspaceResourceId = $script:Workspace }
        $script:RWorld.QueryCall.Count | Should -Be 1
        $call = $script:RWorld.QueryCall[0]
        $call.TableName | Should -BeExactly 'ContainerAppConsoleLogs_CL'
        $call.Timespan | Should -BeExactly 'P90D'
        $call.Query | Should -BeExactly (Get-DrillEventQuery -Type 'drill.completed')
    }

    It 'hands Get-DrillRegression the earlier drills of the schedule of the window only, each with the score that its line carries, and the current drill without the history of its own run' {
        $own = @(New-HistorySet -Count 5 -Score 90)
        $unscored = @(New-HistorySet -Count 2 -Score $null -Offset 5)
        $other = @(New-HistorySet -Count 5 -Score 10 -Schedule 'other-schedule')
        $script:RWorld.Row = @($other + $own + $unscored)
        $run = Invoke-WiringRunner -Param @{ WorkspaceResourceId = $script:Workspace } -Result '{"overallResult":"pass","overall":60}'
        $call = $script:RWorld.RegressionCall[0]
        @($call.History).Count | Should -Be 7 -Because 'the five scored and the two unscored drills of this schedule, and none of the five of the other one'
        @($call.History | ForEach-Object { $_.scheduleId } | Sort-Object -Unique) | Should -Be @('weekly-validation')
        @($call.History | Where-Object { $null -eq $_.score }).Count | Should -Be 2
        @($call.History | Where-Object { $_.score -eq 90 }).Count | Should -Be 5
        @($call.History[0].PSObject.Properties.Name) | Should -Be @('runId', 'scheduleId', 'overall', 'score', 'completedUtc')
        $call.History[0].completedUtc | Should -Match '^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$'
        $call.History[0].overall | Should -BeExactly 'pass'
        @($call.Current.PSObject.Properties.Name) | Should -Be @('runId', 'scheduleId', 'overall', 'score')
        ($call.Current.runId, $call.Current.scheduleId, $call.Current.overall, $call.Current.score) -join ',' | Should -BeExactly "$($script:RunId),weekly-validation,pass,60"
        $regressed = @($run.Event | Where-Object { $_.type -ceq 'drill.regressed' })
        $regressed.Count | Should -Be 1
        ($regressed[0].baseline, $regressed[0].current, $regressed[0].drop) -join ',' | Should -BeExactly '90,60,30' -Because 'the baseline is the median of the five scored drills of the schedule'
    }

    It 'says nothing and writes nothing about the regression when the log table does not exist yet: the history is empty, and that is no failure' {
        $script:RWorld.QueryFault = 'table'
        $run = Invoke-WiringRunner -Param @{ WorkspaceResourceId = $script:Workspace } -Result '{"overallResult":"partial","overall":55}'
        $run.Exit | Should -Be 0
        @($run.Event | ForEach-Object { $_.type }) | Should -Be @('drill.started', 'drill.cost', 'drill.completed')
        $run.Error | Should -BeExactly ''
        @($script:RWorld.RegressionCall[0].History).Count | Should -Be 0
    }

    It 'fails the regression hook, with the line that names it and no event, for a history that may be incomplete or a bound that is not a bound: <Case>' -ForEach @(
        @{ Case = 'a partial answer of the log query'; Fault = 'partial'; Bound = '' }
        @{ Case = 'FORGE_REGRESSION_POINTS=abc'; Fault = 'none'; Bound = 'abc' }
        @{ Case = 'FORGE_REGRESSION_POINTS=0'; Fault = 'none'; Bound = '0' }
        @{ Case = 'FORGE_REGRESSION_POINTS=101'; Fault = 'none'; Bound = '101' }
    ) {
        $script:RWorld.Row = @(New-HistorySet -Count 5 -Score 90)
        if ($Fault -ceq 'partial') { $script:RWorld.QueryPartial = $true }
        $setting = @{}
        if ($Bound -cne '') { $setting['FORGE_REGRESSION_POINTS'] = $Bound }
        $run = Invoke-WiringRunner -Param @{ WorkspaceResourceId = $script:Workspace } -Setting $setting -Result '{"overallResult":"partial","overall":55}'
        $run.Exit | Should -Be 0
        @($run.Event | ForEach-Object { $_.type }) | Should -Be @('drill.started', 'drill.cost', 'drill.completed')
        @($run.Error -split "`r?`n" | Where-Object { $_.Length -gt 0 }) | Should -Be @('A post-drill hook failed: regression; the verdict is unchanged.')
    }

    It 'imports DrillCost, DrillNotify and ScanQuery only inside an if statement (the hooks are built only when no list is bound), and never with -Force (syntax tree)' {
        $tree = [System.Management.Automation.Language.Parser]::ParseFile($script:RunnerPath, [ref]$null, [ref]$null)
        $named = @($tree.FindAll({ param($node) $node -is [System.Management.Automation.Language.StringConstantExpressionAst] -and $node.Value -cmatch '^(DrillCost|DrillNotify|ScanQuery)$' }, $true))
        $named.Count | Should -Be 3 -Because 'a scan that finds no import would pass for any script'
        foreach ($node in $named) {
            $ancestor = $node.Parent
            $inside = $false
            while ($null -ne $ancestor) {
                if ($ancestor -is [System.Management.Automation.Language.IfStatementAst]) { $inside = $true; break }
                $ancestor = $ancestor.Parent
            }
            $inside | Should -BeTrue -Because $node.Extent.Text
        }
        @($tree.FindAll({ param($node) $node -is [System.Management.Automation.Language.CommandAst] -and $node.GetCommandName() -ieq 'Import-Module' -and @($node.CommandElements | Where-Object { $_ -is [System.Management.Automation.Language.CommandParameterAst] -and $_.ParameterName -ieq 'Force' }).Count -gt 0 }, $true)).Count | Should -Be 0
    }

    It 'says in its help what it does when -PostDrillHook is not given' {
        $help = Get-Help $script:RunnerPath -Parameter PostDrillHook
        $text = ($help.description | ForEach-Object { $_.Text }) -join ' '
        $text | Should -Match 'cost line'
        $text | Should -Match 'regression'
        $text | Should -Not -Match 'fills it'
    }
}
