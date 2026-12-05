#Requires -Version 7.4

<#
.SYNOPSIS
    The dispatcher job of the drill lifecycle: it starts one execution of the runner job for each drill window that is open and that no runner has claimed.

.DESCRIPTION
    A Container Apps Schedule job runs this script every few minutes (the deployment of the job sets the cron; -TickMinutes only reports it). Each run

      1. reads the schedules, as Export-DrillSchedules wrote them: the file -SchedulesPath, else the text of FORGE_SCHEDULES;
      2. lists the windows that are open now (Get-OpenWindows: the cron occurrences of the last -StartWindowMinutes, outside every blackout window);
      3. calls Invoke-DrillTrigger for each window: the runner job is started only when no marker group rg-forge-dt-<RunId> exists and no admission check holds the window,
         and a start is never retried (a second trigger for the same window starts nothing: the runner and the marker group are what make it one drill);
      4. writes lifecycle events: drill.started (origin dispatcher, the run context of New-DrillRunContext) for a runner that was started, drill.skipped for a schedule that was
         skipped and for a window that was not started (duplicate-trigger, window-expired, claim-failed, what-if), admission.held for a window that a check holds, and last
         schedule.tick, the heartbeat that the alert on a silent scheduler counts.

    With a limit configured (-GlobalMaxConcurrentDrills or -PerCustomerMaxConcurrentDrills, or the variable of either) the drill queue is on and step 3 changes: every
    window, of a schedule or of an approved request, is first checked for its marker group (a window that is already started is drill.skipped duplicate-trigger and never waits, and one whose
    marker cannot be read is claim-failed), the drills that are running are read once (DrillQueue.psm1: the marker groups through Resource Graph, and the executions of the runner job), and
    Get-DrillAdmission says for each waiting window admit, hold (admission.held with the reason, the wait in minutes and the place in the line) or expire (drill.skipped window-expired). Only an admitted
    window goes on to Invoke-DrillTrigger. A queue that cannot read what runs starts nothing: drill.skipped active-unreadable for each waiting window, and the next tick tries again. With no limit the
    queue is off: the script does what it did before, reads nothing of the queue and imports neither DrillQueue.psm1 nor ContinuousSignals.psm1 (only a request text imports ContinuousSignals.psm1).
    -RequestsPath (or FORGE_REQUESTS) holds the drill requests that no producer writes yet: Get-DrillRequestsDue turns each request that may start into a window of its target schedule, and writes
    drill.skipped for a request that is not valid (invalid-drill-request), has no target (no-schedule-target) or lies in a blackout window (blackout).

    The default admission set is built when -AdmissionCheck is not given, and holds a window for two things, in this order. The orphan gate
    (reason orphans): Test-OrphanGate of TtlSweeper.psm1, read once for the tick when the first window reaches it, holds the window when it answers block (any answer but allow or warn is a block, and a
    read that fails holds the window with the reason admission-blocked). The budget gate (reason budget): a window whose schedule sets no budgetUsd is admitted and nothing is read; otherwise the month-to-date
    spend of the schedule is read once for the tick from Get-ScheduleSpendMonthToDate of DrillCost.psm1 (the key is the targetScheduleId of a request window and else the scheduleId, so a request is budgeted
    by the schedule that it targets) and Test-DrillBudget decides: allow and warn admit, block holds the window; an unknown spend only warns. The modes are the variables FORGE_ORPHAN_GATE and FORGE_BUDGET_GATE,
    exactly block or warn, block when the variable is not set; any other value ends the run with exit 1, one line on the error stream that does not repeat it, and no event and no call.

    It never runs a drill itself and never claims a window: the runner does (Invoke-ScheduledDrill.ps1). It writes no tag and no group, and it overrides nothing but the four values
    that Start-DrillRunnerExecution sets. The identity of the job may start the runner job and nothing else (a custom role of the lifecycle template, Forge Drill Runner Starter, scoped to the runner job; the template is not in this repository yet).

    Exit code 0 unless the run itself fails (the schedules text is not readable, the runner job id or another setting is refused, an event cannot be written): then it prints one
    line to the error stream and exits 1, and no schedule.tick is written, so that the alert on a silent scheduler fires. A window that cannot be started is not a failure of the run: it is
    a drill.skipped event with the reason claim-failed.

.PARAMETER SchedulesPath
    A file that holds the JSON of FORGE_SCHEDULES ({ "schedules": [...], "skipped": [...] }). When it is not given the text of FORGE_SCHEDULES is used, and when that is empty
    there are no schedules.

.PARAMETER RunnerJobId
    The Azure resource id of the runner job. Default: FORGE_RUNNER_JOB_ID. Its subscription is the subscription of the call context and of the twin groups.

.PARAMETER NowUtc
    The time of the tick. Default: the clock. A local time is converted; a time of unspecified kind is refused.

.PARAMETER TickMinutes
    The interval of the dispatcher job in minutes. It is only written into schedule.tick (the cron of the job is a setting of its deployment). Default 15.

.PARAMETER StartWindowMinutes
    How long after its start a window may still be started. Default: FORGE_START_WINDOW_MINUTES, else 120.

.PARAMETER WorkspaceResourceId
    The resource id of the Log Analytics workspace. Default: FORGE_WORKSPACE_RESOURCE_ID. It travels in the call context of every Azure call.

.PARAMETER ProtectedResourceGroup
    The protected groups beyond the default reject list that a drill.started record names. Default: FORGE_PROTECTED_RGS, a comma-separated list.

.PARAMETER AdmissionCheck
    Script blocks that are called with a window and return { id, decision, reason } with the decision admit or block. Any answer but admit holds the window, and so does a block that throws.
    When the parameter is not given the dispatcher builds the default set, the orphan gate and then the budget gate, in the modes of FORGE_ORPHAN_GATE and FORGE_BUDGET_GATE (see the description); a list that is given, an empty one included, is used as it is and the two variables are not read.

.PARAMETER EventSink
    A script block that receives each event line instead of the standard output (the tests use it).

.PARAMETER RequestsPath
    A file that holds the JSON of the drill requests (one request or a list). When it is not given the text of FORGE_REQUESTS is used, and when that is blank there are no requests. A text that is not
    JSON, or a list of more than 1000 requests, ends the run (exit 1, no event) like a schedules text that is not JSON.

.PARAMETER GlobalMaxConcurrentDrills
    How many drills may run at once in all (1 to 1000). Default: FORGE_GLOBAL_MAX_CONCURRENT_DRILLS. Giving it, or the limit per customer, switches the queue on; the one that is not given is 2.

.PARAMETER PerCustomerMaxConcurrentDrills
    How many drills may run at once for one customer (1 to 1000). Default: FORGE_PER_CUSTOMER_MAX_CONCURRENT_DRILLS. Giving it, or the global limit, switches the queue on; the one that is not given is 1.

.PARAMETER RequiredVcpus
    The vCPUs that one drill needs (0 to 100000). Default: FORGE_REQUIRED_VCPUS, else 0, which switches the quota rule off. Above 0 the queue holds a window (reason quota) when the compute quota of its
    region has fewer vCPUs left.

.PARAMETER MaxRunMinutes
    How long a drill may run before a marker group that still says running is read as dead (60 to 10080). Default: FORGE_MAX_RUN_MINUTES, else 300.

.EXAMPLE
    .\Invoke-DrillScheduler.ps1 -SchedulesPath .\schedules.json -RunnerJobId $runnerJobId -WhatIf
#>

[CmdletBinding(SupportsShouldProcess)]
param(
    [Parameter()]
    [string]$SchedulesPath,

    [Parameter()]
    [string]$RunnerJobId,

    [Parameter()]
    [datetime]$NowUtc,

    [Parameter()]
    [ValidateRange(1, 1440)]
    [int]$TickMinutes = 15,

    [Parameter()]
    [ValidateRange(1, 1440)]
    [int]$StartWindowMinutes,

    [Parameter()]
    [string]$WorkspaceResourceId,

    [Parameter()]
    [string[]]$ProtectedResourceGroup,

    [Parameter()]
    [scriptblock[]]$AdmissionCheck = @(),

    [Parameter()]
    [scriptblock]$EventSink,

    [Parameter()]
    [string]$RequestsPath,

    [Parameter()]
    [ValidateRange(1, 1000)]
    [int]$GlobalMaxConcurrentDrills,

    [Parameter()]
    [ValidateRange(1, 1000)]
    [int]$PerCustomerMaxConcurrentDrills,

    [Parameter()]
    [ValidateRange(0, 100000)]
    [int]$RequiredVcpus,

    [Parameter()]
    [ValidateRange(60, 10080)]
    [int]$MaxRunMinutes
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$deadlineMinutes = 30
$defaultStartWindowMinutes = 120
$defaultPerCustomerLimit = 1
$defaultGlobalLimit = 2
$defaultMaxRunMinutes = 300

function Get-SkipSeverity {
    # A window that is already started is the normal answer of every tick after the first; any other skip is a warning.
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][string]$Reason)

    if ([string]::Equals($Reason, 'duplicate-trigger', [System.StringComparison]::Ordinal)) { return 'info' }
    'warning'
}

function ConvertTo-WholeSetting {
    # A setting of digits only (the form of the start window), inside its range, else an ArgumentException that names the parameter and does not repeat the value.
    [CmdletBinding()]
    [OutputType([int])]
    param([AllowNull()][object]$Setting, [Parameter(Mandatory)][int]$Minimum, [Parameter(Mandatory)][int]$Maximum, [Parameter(Mandatory)][string]$Name)

    $number = 0
    if (-not [int]::TryParse([string]$Setting, [System.Globalization.NumberStyles]::None, [System.Globalization.CultureInfo]::InvariantCulture, [ref]$number) -or $number -lt $Minimum -or $number -gt $Maximum) {
        throw [System.ArgumentException]::new("The setting is a whole number from $Minimum to $Maximum.", $Name)
    }
    $number
}

function Get-GateMode {
    # The mode of a gate from its job variable: block when the variable is not set or is empty, otherwise exactly block or warn (ordinal). Any other text is an ArgumentException that names the variable and
    # never repeats the value.
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][string]$Variable, [Parameter(Mandatory)][string]$Name)

    $text = [System.Environment]::GetEnvironmentVariable($Variable)
    if ([string]::IsNullOrEmpty($text)) { return 'block' }
    if ([string]::Equals($text, 'block', [System.StringComparison]::Ordinal) -or [string]::Equals($text, 'warn', [System.StringComparison]::Ordinal)) { return $text }
    throw [System.ArgumentException]::new("The setting $Variable is block or warn.", $Name)
}

function New-WindowSkipField {
    # The fields of a drill.skipped event for a window: its run id, schedule id and start, and the reason.
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
    [CmdletBinding()]
    [OutputType([System.Collections.Specialized.OrderedDictionary])]
    param([Parameter(Mandatory)][object]$Window, [Parameter(Mandatory)][string]$Reason)

    [ordered]@{ runId = [string]$Window.runId; scheduleId = [string]$Window.scheduleId; windowStartUtc = [string]$Window.windowStartUtc; reason = $Reason }
}

try {
    $jobStart = [datetime]::UtcNow
    foreach ($name in @('DrillLifecycle.Common', 'DrillSchedule')) { Import-Module (Join-Path $PSScriptRoot 'lib' ($name + '.psm1')) }

    $runner = Get-DrillSetting -Given ($PSBoundParameters.ContainsKey('RunnerJobId')) -Value $RunnerJobId -Variable 'FORGE_RUNNER_JOB_ID' -Default $null
    if ([string]::IsNullOrEmpty([string]$runner)) { throw [System.ArgumentException]::new('The runner job id is missing: pass -RunnerJobId or set FORGE_RUNNER_JOB_ID.', 'RunnerJobId') }
    $job = Get-DrillJobIdPart -RunnerJobId ([string]$runner)

    $startWindowSetting = Get-DrillSetting -Given ($PSBoundParameters.ContainsKey('StartWindowMinutes')) -Value $StartWindowMinutes -Variable 'FORGE_START_WINDOW_MINUTES' -Default $defaultStartWindowMinutes
    $startWindow = 0
    if (-not [int]::TryParse([string]$startWindowSetting, [System.Globalization.NumberStyles]::None, [System.Globalization.CultureInfo]::InvariantCulture, [ref]$startWindow) -or $startWindow -lt 1 -or $startWindow -gt 1440) {
        throw [System.ArgumentException]::new('The start window is a whole number of minutes from 1 to 1440.', 'StartWindowMinutes')
    }

    $now = [datetime]::UtcNow
    if ($PSBoundParameters.ContainsKey('NowUtc')) {
        switch ($NowUtc.Kind) {
            ([System.DateTimeKind]::Utc) { $now = $NowUtc }
            ([System.DateTimeKind]::Local) { $now = $NowUtc.ToUniversalTime() }
            default { throw [System.ArgumentException]::new('The time of the tick must be UTC or local; one of unspecified kind could be read hours off.', 'NowUtc') }
        }
    }

    $workspace = [string](Get-DrillSetting -Given ($PSBoundParameters.ContainsKey('WorkspaceResourceId')) -Value $WorkspaceResourceId -Variable 'FORGE_WORKSPACE_RESOURCE_ID' -Default '')
    $protectedText = Get-DrillSetting -Given ($PSBoundParameters.ContainsKey('ProtectedResourceGroup')) -Value $ProtectedResourceGroup -Variable 'FORGE_PROTECTED_RGS' -Default @()
    $protected = @(@($protectedText) | ForEach-Object { ([string]$_) -split ',' } | ForEach-Object { $_.Trim() } | Where-Object { $_.Length -gt 0 })

    $globalSetting = Get-DrillSetting -Given ($PSBoundParameters.ContainsKey('GlobalMaxConcurrentDrills')) -Value $GlobalMaxConcurrentDrills -Variable 'FORGE_GLOBAL_MAX_CONCURRENT_DRILLS' -Default $null
    $customerSetting = Get-DrillSetting -Given ($PSBoundParameters.ContainsKey('PerCustomerMaxConcurrentDrills')) -Value $PerCustomerMaxConcurrentDrills -Variable 'FORGE_PER_CUSTOMER_MAX_CONCURRENT_DRILLS' -Default $null
    $queueOn = ($null -ne $globalSetting) -or ($null -ne $customerSetting)
    $globalLimit = $defaultGlobalLimit
    if ($null -ne $globalSetting) { $globalLimit = ConvertTo-WholeSetting -Setting $globalSetting -Minimum 1 -Maximum 1000 -Name 'GlobalMaxConcurrentDrills' }
    $customerLimit = $defaultPerCustomerLimit
    if ($null -ne $customerSetting) { $customerLimit = ConvertTo-WholeSetting -Setting $customerSetting -Minimum 1 -Maximum 1000 -Name 'PerCustomerMaxConcurrentDrills' }
    $vcpusPerDrill = ConvertTo-WholeSetting -Setting (Get-DrillSetting -Given ($PSBoundParameters.ContainsKey('RequiredVcpus')) -Value $RequiredVcpus -Variable 'FORGE_REQUIRED_VCPUS' -Default 0) -Minimum 0 -Maximum 100000 -Name 'RequiredVcpus'
    $runLimitMinutes = ConvertTo-WholeSetting -Setting (Get-DrillSetting -Given ($PSBoundParameters.ContainsKey('MaxRunMinutes')) -Value $MaxRunMinutes -Variable 'FORGE_MAX_RUN_MINUTES' -Default $defaultMaxRunMinutes) -Minimum 60 -Maximum 10080 -Name 'MaxRunMinutes'

    # The default admission set is built only when no list is given. Its two modes are read here, with the other settings, so that a bad one ends the run before any call and any event.
    $defaultChecks = -not $PSBoundParameters.ContainsKey('AdmissionCheck')
    $orphanMode = 'block'
    $budgetMode = 'block'
    if ($defaultChecks) {
        $orphanMode = Get-GateMode -Variable 'FORGE_ORPHAN_GATE' -Name 'OrphanGate'
        $budgetMode = Get-GateMode -Variable 'FORGE_BUDGET_GATE' -Name 'BudgetGate'
    }

    $schedulesText = if ($PSBoundParameters.ContainsKey('SchedulesPath')) { Get-Content -LiteralPath $SchedulesPath -Raw } else { [System.Environment]::GetEnvironmentVariable('FORGE_SCHEDULES') }
    $export = ConvertFrom-DrillScheduleExport -Json $schedulesText
    $requestsText = if ($PSBoundParameters.ContainsKey('RequestsPath')) { Get-Content -LiteralPath $RequestsPath -Raw } else { [System.Environment]::GetEnvironmentVariable('FORGE_REQUESTS') }

    $context = New-DrillCallContext -DeadlineUtc $jobStart.AddMinutes($deadlineMinutes) -SubscriptionId $job.SubscriptionId -WorkspaceResourceId $workspace
    $whatIf = [bool]$WhatIfPreference

    if ($defaultChecks) {
        foreach ($name in @('TtlSweeper', 'DrillCost')) { Import-Module (Join-Path $PSScriptRoot 'lib' ($name + '.psm1')) }
        # One state for the tick: the answer of the orphan gate (or the error of its read) and the spend of each schedule that was asked for. The blocks run in the scope of this script.
        $gateState = @{ Orphan = $null; OrphanError = $null; Spend = @{} }
        $monthStart = [datetime]::new($now.Year, $now.Month, 1, 0, 0, 0, [System.DateTimeKind]::Utc)
        $orphanCheck = {
            if ($null -eq $gateState.Orphan -and $null -eq $gateState.OrphanError) {
                try { $gateState.Orphan = Test-OrphanGate -Context $context -SubscriptionId $job.SubscriptionId -Mode $orphanMode -NowUtc $now -ProtectedGroup $protected -MaxRunMinutes $runLimitMinutes }
                catch { $gateState.OrphanError = $_ }
            }
            if ($null -ne $gateState.OrphanError) { throw $gateState.OrphanError }
            $decision = [string]$gateState.Orphan.Decision
            if ([string]::Equals($decision, 'allow', [System.StringComparison]::Ordinal) -or [string]::Equals($decision, 'warn', [System.StringComparison]::Ordinal)) { return [pscustomobject]@{ id = 'orphans'; decision = 'admit' } }
            [pscustomobject]@{ id = 'orphans'; decision = 'block'; reason = 'orphans' }
        }
        $budgetCheck = {
            param($Window)
            $budgetMember = $Window.PSObject.Properties['budgetUsd']
            if ($null -eq $budgetMember -or $null -eq $budgetMember.Value) { return [pscustomobject]@{ id = 'budget'; decision = 'admit' } }
            $targetMember = $Window.PSObject.Properties['targetScheduleId']
            $key = $(if ($null -ne $targetMember -and -not [string]::IsNullOrEmpty([string]$targetMember.Value)) { [string]$targetMember.Value } else { [string]$Window.scheduleId })
            if (-not $gateState.Spend.ContainsKey($key)) { $gateState.Spend[$key] = Get-ScheduleSpendMonthToDate -Context $context -ScheduleId $key -MonthStartUtc $monthStart -NowUtc $now }
            $spend = $gateState.Spend[$key]
            $answer = Test-DrillBudget -MeasuredUsd $spend.spendUsd -PendingRuns $spend.pendingRuns -ExpectedUsd $spend.expectedUsd -BudgetUsd $budgetMember.Value -Mode $budgetMode
            if ([string]::Equals([string]$answer.decision, 'block', [System.StringComparison]::Ordinal)) { return [pscustomobject]@{ id = 'budget'; decision = 'block'; reason = 'budget' } }
            [pscustomobject]@{ id = 'budget'; decision = 'admit' }
        }
        $AdmissionCheck = @($orphanCheck, $budgetCheck)
    }

    # The requests are read before any event is written: a text that cannot be read ends the run with no event and no tick. With no queue nothing says window-expired, so no extra start window is kept.
    $intake = $null
    if (-not [string]::IsNullOrWhiteSpace($requestsText)) {
        Import-Module (Join-Path $PSScriptRoot 'lib' 'ContinuousSignals.psm1')
        $extraStartWindows = if ($queueOn) { 1 } else { 0 }
        $intake = Get-DrillRequestsDue -Request $requestsText -Schedule $export.Schedule -NowUtc $now -StartWindowMinutes $startWindow -ExtraStartWindows $extraStartWindows
    }
    foreach ($item in $export.Skipped) {
        $field = [ordered]@{ reason = [string]$item.reason }
        if ($null -ne $item.scheduleId) { $field['scheduleId'] = [string]$item.scheduleId }
        if ($null -ne $item.key) { $field['key'] = [string]$item.key }
        Write-LifecycleEvent -Type 'drill.skipped' -Severity (Get-SkipSeverity -Reason ([string]$item.reason)) -Field $field -Sink $EventSink
    }
    $intakeSkipped = 0
    if ($null -ne $intake) {
        foreach ($item in $intake.Skipped) {
            $field = [ordered]@{ reason = [string]$item.reason }
            foreach ($name in @('scheduleId', 'runId', 'windowStartUtc')) { if ($null -ne $item.$name) { $field[$name] = [string]$item.$name } }
            Write-LifecycleEvent -Type 'drill.skipped' -Severity (Get-SkipSeverity -Reason ([string]$item.reason)) -Field $field -Sink $EventSink
            $intakeSkipped++
        }
    }

    $windows = Get-OpenWindows -Schedule $export.Schedule -NowUtc $now -StartWindowMinutes $startWindow
    if ($null -ne $intake) { $windows = @($windows) + @($intake.Window) }
    $started = 0
    $skipped = 0
    $held = 0
    $direct = $windows
    $waitMinutes = @{}
    if ($queueOn) {
        Import-Module (Join-Path $PSScriptRoot 'lib' 'DrillQueue.psm1')
        # A window whose marker group is there never waits (the group would hold it for ever), and one whose group cannot be read is never read as not started.
        $waiting = [System.Collections.Generic.List[object]]::new()
        foreach ($open in $windows) {
            $present = $false
            $unread = $false
            try { $present = Test-WindowStarted -Context $context -SubscriptionId $job.SubscriptionId -RunId ([string]$open.runId) }
            catch { $unread = $true }
            if ($unread) {
                $skipped++
                Write-LifecycleEvent -Type 'drill.skipped' -Severity (Get-SkipSeverity -Reason 'claim-failed') -Field (New-WindowSkipField -Window $open -Reason 'claim-failed') -Sink $EventSink
            }
            elseif ($present) {
                $skipped++
                Write-LifecycleEvent -Type 'drill.skipped' -Severity (Get-SkipSeverity -Reason 'duplicate-trigger') -Field (New-WindowSkipField -Window $open -Reason 'duplicate-trigger') -Sink $EventSink
            }
            else { $waiting.Add($open) }
        }
        $admitted = [System.Collections.Generic.List[object]]::new()
        if ($waiting.Count -gt 0) {
            $active = $null
            try { $active = Get-ActiveDrills -Context $context -SubscriptionId $job.SubscriptionId -RunnerJobId ([string]$runner) -NowUtc $now -MaxRunMinutes $runLimitMinutes }
            catch [DrillQueueError] { $active = $null } # what runs could not be read completely: nothing is admitted on a guess, and the next tick reads again
            if ($null -eq $active) {
                foreach ($open in $waiting) {
                    $skipped++
                    Write-LifecycleEvent -Type 'drill.skipped' -Severity (Get-SkipSeverity -Reason 'active-unreadable') -Field (New-WindowSkipField -Window $open -Reason 'active-unreadable') -Sink $EventSink
                }
            }
            else {
                $headroom = $null
                if ($vcpusPerDrill -gt 0) { $headroom = Get-RegionQuotaHeadroom -Context $context -SubscriptionId $job.SubscriptionId -Region ([string[]]@($waiting | ForEach-Object { [string]$_.region })) }
                $limits = @{ perCustomerMaxConcurrentDrills = $customerLimit; globalMaxConcurrentDrills = $globalLimit; startWindowMinutes = $startWindow }
                $verdicts = @(Get-DrillAdmission -Waiting $waiting.ToArray() -Active $active -Limits $limits -NowUtc $now -RequiredVcpus $vcpusPerDrill -QuotaHeadroom $headroom)
                $byRun = @{}
                foreach ($open in $waiting) { $byRun[[string]$open.runId] = $open }
                foreach ($verdict in $verdicts) {
                    $open = $byRun[[string]$verdict.runId]
                    switch ($verdict.decision) {
                        'admit' {
                            $admitted.Add($open)
                            $waitMinutes[[string]$verdict.runId] = [int]$verdict.waitMinutes
                        }
                        'hold' {
                            $held++
                            $heldField = @{ Window = $open; Reason = [string]$verdict.reason; WaitMinutes = [int]$verdict.waitMinutes }
                            if ([int]$verdict.position -gt 0) { $heldField['Position'] = [int]$verdict.position }
                            Write-LifecycleEvent -Type 'admission.held' -Severity 'warning' -Field (New-AdmissionHeldField @heldField) -Sink $EventSink
                        }
                        default {
                            $skipped++
                            Write-LifecycleEvent -Type 'drill.skipped' -Severity (Get-SkipSeverity -Reason 'window-expired') -Field (New-WindowSkipField -Window $open -Reason 'window-expired') -Sink $EventSink
                        }
                    }
                }
            }
        }
        $direct = $admitted.ToArray()
    }
    foreach ($open in $direct) {
        $result = Invoke-DrillTrigger -Context $context -Window $open -RunnerJobId ([string]$runner) -NowUtc $now -StartWindowMinutes $startWindow -AdmissionCheck $AdmissionCheck -WhatIf:$whatIf -Confirm:$false
        $about = [ordered]@{ runId = [string]$open.runId; scheduleId = [string]$open.scheduleId; windowStartUtc = [string]$open.windowStartUtc }
        switch ($result.decision) {
            'started' {
                $started++
                Write-LifecycleEvent -Type 'drill.started' -Field (New-DrillRunContext -Origin dispatcher -Window $open -SubscriptionId $job.SubscriptionId -ProtectedResourceGroup $protected) -Sink $EventSink
            }
            'held' {
                $held++
                $about['reason'] = [string]$result.reason
                # A window that the queue admitted and a check then held has left the line: the wait and the customer, no position.
                if ($queueOn) { $about = New-AdmissionHeldField -Window $open -Reason ([string]$result.reason) -WaitMinutes $waitMinutes[[string]$open.runId] }
                Write-LifecycleEvent -Type 'admission.held' -Severity 'warning' -Field $about -Sink $EventSink
            }
            default {
                $skipped++
                $about['reason'] = [string]$result.reason
                Write-LifecycleEvent -Type 'drill.skipped' -Severity (Get-SkipSeverity -Reason ([string]$result.reason)) -Field $about -Sink $EventSink
            }
        }
    }

    Write-LifecycleEvent -Type 'schedule.tick' -Sink $EventSink -Field ([ordered]@{
            schedules   = @($export.Schedule).Count
            windows     = @($windows).Count
            started     = $started
            skipped     = $skipped + @($export.Skipped).Count + $intakeSkipped
            held        = $held
            tickMinutes = $TickMinutes
            nowUtc      = $now.ToString('yyyy-MM-dd\THH:mm:ss\Z', [System.Globalization.CultureInfo]::InvariantCulture)
        })
}
catch {
    [System.Console]::Error.WriteLine("Invoke-DrillScheduler failed: $($_.Exception.Message)")
    exit 1
}
exit 0
