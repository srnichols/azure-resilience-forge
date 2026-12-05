#Requires -Version 7.4

<#
.SYNOPSIS
    The runner job of the drill lifecycle: it claims one drill window, runs the drill script as a child process while it renews the claim, and reports the verdict.

.DESCRIPTION
    The dispatcher (Invoke-DrillScheduler.ps1) starts one execution of this job for a window and overrides four variables: FORGE_RUN_ID, FORGE_SCHEDULE_ID, FORGE_WINDOW_START_UTC and
    FORGE_TARGET_JSON. Everything else comes from the job's own settings (the parameters below show each variable). The run

      1. refuses a -DrillScript that is not a plain file name inside the script folder, before it does anything else (a test names a stand-in staged beside the driver);
      2. asks Test-DrillDriverReady: when Stages 2 to 5 of the driver do not take the cell type the run writes drill.skipped (stage-not-orchestrated), claims nothing,
         creates no group, calls no Azure API, and exits 0;
      3. claims the window (Enter-DrillRun creates the marker group rg-forge-dt-<RunId> with its tags and reads it again): another execution that holds the window ends the run as
         drill.skipped (duplicate-trigger) with exit 0; a claim that cannot be made ends it as drill.skipped (claim-failed) with exit 1, so that the platform retries; the same execution
         name finds its own claim again and resumes (a platform retry);
      4. writes drill.started (origin runner: the run context, with claimedUtc and executionName, from which the sweeper rebuilds its cleanup context);
      5. deletes a stale stage-6-result.json from the artifacts folder and runs the drill script as a child pwsh process with -SubscriptionId, -Region, -SourceCellRg, -TwinRg (the marker
         group), -RunId, -TtlMinutes and, only when the script declares them and the value is not empty, -StageProfilePath, -RestoreMode, -ArtifactsDir and -WorkspaceResourceId,
         and last -Confirm:$false (the driver has ConfirmImpact High and nobody answers a prompt in a job);
      6. waits for it in slices of -HeartbeatMinutes and renews the claim after every slice in which it was still running (Send-DrillHeartbeat: never past the claim plus
         -MaxRunMinutes), and sends none after the process has exited;
      7. reads the verdict from the key overallResult of stage-6-result.json (pass, partial, fail or error; the legacy boolean pass only when the key is absent; no readable file is
         error), ends the claim (Exit-DrillRun: forge-run-state completed, or failed for the verdict error) and runs the post-drill hooks (-PostDrillHook: by default the cost hook and,
         with a workspace, the regression hook), whose failures never change the verdict;
      8. writes drill.completed (runId, scheduleId, overall, score, durationSeconds, state and the exit code of the child).

    Exit code 0 once drill.completed is written, whatever the verdict. Exit code 1 when the runner itself fails (a setting is refused, the claim could not be made, an unexpected
    error): it prints one line to the error stream and, when it holds a claim, ends the claim as failed first. The run never changes a group but the marker group of its own run id.

.PARAMETER DrillScript
    A plain file name inside the script folder. Default: FORGE_DRILL_SCRIPT, else Invoke-DrDrill.ps1.

.PARAMETER StageProfilePath
    The stage profile that makes the drill orchestrated. Default: FORGE_STAGE_PROFILE_PATH.

.PARAMETER RestoreMode
    legacy or provider. Default: FORGE_RESTORE_MODE.

.PARAMETER SubscriptionId
    The subscription of the drill. Default: FORGE_SUBSCRIPTION_ID.

.PARAMETER ExecutionName
    The name of this execution of the job. Default: CONTAINER_APP_JOB_EXECUTION_NAME (the platform sets it). It is the value of forge-claimed-by.

.PARAMETER RunId
    The run id of the window. Default: FORGE_RUN_ID. It must be the run id of the schedule id and the window start.

.PARAMETER ScheduleId
    The schedule id of the window. Default: FORGE_SCHEDULE_ID.

.PARAMETER WindowStartUtc
    The window start, text of the form yyyy-MM-ddTHH:mm:ssZ. Default: FORGE_WINDOW_START_UTC.

.PARAMETER TargetJson
    The launch fields of the window. Default: FORGE_TARGET_JSON.

.PARAMETER HeartbeatMinutes
    The length of a slice of the wait and so the interval of the heartbeat, in minutes (0.01 to 1440). Default: FORGE_HEARTBEAT_MINUTES, else 10.

.PARAMETER MaxRunMinutes
    The longest run, in minutes (60 to 10080): the deadline of the Azure calls and the bound of the renewal of the claim. Default: FORGE_MAX_RUN_MINUTES, else 300.

.PARAMETER SettleSeconds
    The wait between the claim and the read that proves it (0 to 300). Default 5.

.PARAMETER ArtifactsDir
    The folder of the artifacts of the drill. Default: artifacts/drill-pipeline under the root of the repository (the folder that holds src), like the driver.

.PARAMETER WorkspaceResourceId
    The resource id of the Log Analytics workspace. Default: FORGE_WORKSPACE_RESOURCE_ID.

.PARAMETER ProtectedResourceGroup
    The protected groups beyond the default reject list that drill.started names. Default: FORGE_PROTECTED_RGS, a comma-separated list.

.PARAMETER DrillScriptRoot
    The folder that holds the drill script and the stage scripts that Test-DrillDriverReady reads. Default: the folder of this script. The tests stage a stand-in
    there; a job never sets it (its command line holds no parameter).

.PARAMETER PostDrillHook
    Script blocks that are called once with { RunId, Overall, Score, DurationSeconds, ArtifactsDir, MarkerGroup } after the claim has ended and before drill.completed is written. When the parameter is not given the
    runner builds two: the cost hook (the tag coverage of the marker group, the estimate of the drill and the cost line, which is pending at that moment, written as a drill.cost event) and, when a workspace is
    configured, the regression hook (the drill against the median of its earlier drills of the schedule, read from the console log of the last 90 days; FORGE_REGRESSION_POINTS is the bound, written as a drill.regressed
    event for a regressed drill only). A list that is given, even an empty one, is used as it is. Each hook runs in its own try with a call context of its own (a deadline 10 minutes ahead), and a hook that fails
    never changes the verdict or the exit code: one line on the error stream names the hook, never the cause. The cost line of a run whose cost hook failed is made by the daily cost job.

.PARAMETER EventSink
    A script block that receives each event line instead of the standard output (the tests use it).
#>

[CmdletBinding(SupportsShouldProcess)]
param(
    [Parameter()]
    [string]$DrillScript,

    [Parameter()]
    [string]$StageProfilePath,

    [Parameter()]
    [string]$RestoreMode,

    [Parameter()]
    [string]$SubscriptionId,

    [Parameter()]
    [string]$ExecutionName,

    [Parameter()]
    [string]$RunId,

    [Parameter()]
    [string]$ScheduleId,

    [Parameter()]
    [string]$WindowStartUtc,

    [Parameter()]
    [string]$TargetJson,

    [Parameter()]
    [ValidateRange(0.01, 1440)]
    [double]$HeartbeatMinutes,

    [Parameter()]
    [ValidateRange(60, 10080)]
    [int]$MaxRunMinutes,

    [Parameter()]
    [ValidateRange(0, 300)]
    [int]$SettleSeconds = 5,

    [Parameter()]
    [string]$ArtifactsDir,

    [Parameter()]
    [string]$WorkspaceResourceId,

    [Parameter()]
    [string[]]$ProtectedResourceGroup,

    [Parameter()]
    [string]$DrillScriptRoot,

    [Parameter()]
    [scriptblock[]]$PostDrillHook = @(),

    [Parameter()]
    [scriptblock]$EventSink
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$defaultHeartbeatMinutes = 10
$defaultMaxRunMinutes = 300
$resultFileName = 'stage-6-result.json'
$hookDeadlineMinutes = 10
$historyTimespan = 'P90D'
$consoleLogTable = 'ContainerAppConsoleLogs_CL'

function Get-RequiredText {
    [CmdletBinding()]
    [OutputType([string])]
    param([AllowNull()][object]$Value, [Parameter(Mandatory)][string]$Name)

    $text = [string]$Value
    if ([string]::IsNullOrWhiteSpace($text)) { throw [System.ArgumentException]::new("The setting $Name is missing.", $Name) }
    $text
}

function Get-DrillSeverity {
    # The severity of drill.completed: a pass is information, a partial result a warning, a failed or errored drill high.
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][string]$Overall)

    switch ($Overall) {
        'pass' { 'info' }
        'partial' { 'warning' }
        default { 'high' }
    }
}

$exitCode = 0
$claim = $null
$ended = $false
try {
    $jobStart = [datetime]::UtcNow
    foreach ($name in @('DrillLifecycle.Common', 'DrillSchedule')) { Import-Module (Join-Path $PSScriptRoot 'lib' ($name + '.psm1')) }
    $whatIf = [bool]$WhatIfPreference

    $drillName = [string](Get-DrillSetting -Given ($PSBoundParameters.ContainsKey('DrillScript')) -Value $DrillScript -Variable 'FORGE_DRILL_SCRIPT' -Default 'Invoke-DrDrill.ps1')
    $stageProfile = [string](Get-DrillSetting -Given ($PSBoundParameters.ContainsKey('StageProfilePath')) -Value $StageProfilePath -Variable 'FORGE_STAGE_PROFILE_PATH' -Default '')
    $restore = [string](Get-DrillSetting -Given ($PSBoundParameters.ContainsKey('RestoreMode')) -Value $RestoreMode -Variable 'FORGE_RESTORE_MODE' -Default '')
    $subscription = Get-RequiredText -Name 'SubscriptionId' -Value (Get-DrillSetting -Given ($PSBoundParameters.ContainsKey('SubscriptionId')) -Value $SubscriptionId -Variable 'FORGE_SUBSCRIPTION_ID' -Default $null)
    $execution = Get-RequiredText -Name 'ExecutionName' -Value (Get-DrillSetting -Given ($PSBoundParameters.ContainsKey('ExecutionName')) -Value $ExecutionName -Variable 'CONTAINER_APP_JOB_EXECUTION_NAME' -Default $null)
    $workspace = [string](Get-DrillSetting -Given ($PSBoundParameters.ContainsKey('WorkspaceResourceId')) -Value $WorkspaceResourceId -Variable 'FORGE_WORKSPACE_RESOURCE_ID' -Default '')
    $protectedText = Get-DrillSetting -Given ($PSBoundParameters.ContainsKey('ProtectedResourceGroup')) -Value $ProtectedResourceGroup -Variable 'FORGE_PROTECTED_RGS' -Default @()
    $protected = @(@($protectedText) | ForEach-Object { ([string]$_) -split ',' } | ForEach-Object { $_.Trim() } | Where-Object { $_.Length -gt 0 })

    $heartbeatText = Get-DrillSetting -Given ($PSBoundParameters.ContainsKey('HeartbeatMinutes')) -Value $HeartbeatMinutes -Variable 'FORGE_HEARTBEAT_MINUTES' -Default $defaultHeartbeatMinutes
    $heartbeat = 0.0
    if (-not [double]::TryParse([string]$heartbeatText, [System.Globalization.NumberStyles]::Float, [System.Globalization.CultureInfo]::InvariantCulture, [ref]$heartbeat) -or $heartbeat -lt 0.01 -or $heartbeat -gt 1440) {
        throw [System.ArgumentException]::new('The heartbeat is a number of minutes from 0.01 to 1440.', 'HeartbeatMinutes')
    }
    $maxRunText = Get-DrillSetting -Given ($PSBoundParameters.ContainsKey('MaxRunMinutes')) -Value $MaxRunMinutes -Variable 'FORGE_MAX_RUN_MINUTES' -Default $defaultMaxRunMinutes
    $maxRun = 0
    if (-not [int]::TryParse([string]$maxRunText, [System.Globalization.NumberStyles]::None, [System.Globalization.CultureInfo]::InvariantCulture, [ref]$maxRun) -or $maxRun -lt 60 -or $maxRun -gt 10080) {
        throw [System.ArgumentException]::new('The longest run is a whole number of minutes from 60 to 10080.', 'MaxRunMinutes')
    }

    $window = New-DrillRunWindow `
        -RunId (Get-RequiredText -Name 'RunId' -Value (Get-DrillSetting -Given ($PSBoundParameters.ContainsKey('RunId')) -Value $RunId -Variable 'FORGE_RUN_ID' -Default $null)) `
        -ScheduleId (Get-RequiredText -Name 'ScheduleId' -Value (Get-DrillSetting -Given ($PSBoundParameters.ContainsKey('ScheduleId')) -Value $ScheduleId -Variable 'FORGE_SCHEDULE_ID' -Default $null)) `
        -WindowStartUtc (Get-RequiredText -Name 'WindowStartUtc' -Value (Get-DrillSetting -Given ($PSBoundParameters.ContainsKey('WindowStartUtc')) -Value $WindowStartUtc -Variable 'FORGE_WINDOW_START_UTC' -Default $null)) `
        -TargetJson (Get-RequiredText -Name 'TargetJson' -Value (Get-DrillSetting -Given ($PSBoundParameters.ContainsKey('TargetJson')) -Value $TargetJson -Variable 'FORGE_TARGET_JSON' -Default $null))

    $scriptFolder = if ($PSBoundParameters.ContainsKey('DrillScriptRoot')) { $DrillScriptRoot } else { $PSScriptRoot }
    $repositoryRoot = [System.IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..' '..' '..'))
    $artifacts = if ($PSBoundParameters.ContainsKey('ArtifactsDir') -and -not [string]::IsNullOrEmpty($ArtifactsDir)) { $ArtifactsDir } else { Join-Path $repositoryRoot 'artifacts' 'drill-pipeline' }
    $about = [ordered]@{ runId = [string]$window.runId; scheduleId = [string]$window.scheduleId; windowStartUtc = [string]$window.windowStartUtc }

    $childArgument = New-DrillChildArgument -ScriptRoot $scriptFolder -DrillScript $drillName -SubscriptionId $subscription -Region ([string]$window.region) -SourceCellRg ([string]$window.sourceCellRg) `
        -TwinRg (Get-DrillTwinGroupName -RunId ([string]$window.runId)) -RunId ([string]$window.runId) -TtlMinutes ([int]$window.ttlMinutes) -StageProfilePath $stageProfile -RestoreMode $restore `
        -ArtifactsDir $artifacts -WorkspaceResourceId $workspace

    if (-not (Test-DrillDriverReady -ScriptRoot $scriptFolder -DrillScript $drillName -StageProfilePath $stageProfile -RestoreMode $restore)) {
        $about['reason'] = 'stage-not-orchestrated'
        Write-LifecycleEvent -Type 'drill.skipped' -Severity 'warning' -Field $about -Sink $EventSink
    }
    else {
        $context = New-DrillCallContext -DeadlineUtc $jobStart.AddMinutes($maxRun) -SubscriptionId $subscription -WorkspaceResourceId $workspace
        $claim = Enter-DrillRun -Context $context -SubscriptionId $subscription -Window $window -ExecutionName $execution -SettleSeconds $SettleSeconds -WhatIf:$whatIf -Confirm:$false
        if ($claim.Outcome -cne 'claimed' -and $claim.Outcome -cne 'resumed') {
            $about['reason'] = if ([string]::Equals($claim.Outcome, 'what-if', [System.StringComparison]::Ordinal)) { 'what-if' } else { [string]$claim.Reason }
            Write-LifecycleEvent -Type 'drill.skipped' -Severity $(if ($claim.Outcome -ceq 'duplicate-trigger') { 'info' } else { 'warning' }) -Field $about -Sink $EventSink
            if ($claim.Outcome -ceq 'unavailable') { $exitCode = 1 }
            $claim = $null
        }
        else {
            Write-LifecycleEvent -Type 'drill.started' -Sink $EventSink -Field (New-DrillRunContext -Origin runner -Window $window -SubscriptionId $subscription -ProtectedResourceGroup $protected `
                    -ClaimedUtc ([string]$claim.ClaimedUtc) -ExecutionName ([string]$claim.ExecutionName))

            $null = New-Item -ItemType Directory -Path $artifacts -Force
            if (-not (Test-Path -LiteralPath $artifacts -PathType Container)) { throw [System.IO.IOException]::new('The artifacts folder could not be made.') }
            $resultPath = Join-Path $artifacts $resultFileName
            if (Test-Path -LiteralPath $resultPath) { Remove-Item -LiteralPath $resultPath -Force }

            $start = [System.Diagnostics.ProcessStartInfo]::new([System.Diagnostics.Process]::GetCurrentProcess().MainModule.FileName)
            foreach ($argument in $childArgument) { $start.ArgumentList.Add($argument) }
            $start.UseShellExecute = $false
            $watch = [System.Diagnostics.Stopwatch]::StartNew()
            $process = [System.Diagnostics.Process]::Start($start)
            try {
                $beat = { [void](Send-DrillHeartbeat -Context $context -SubscriptionId $subscription -Claim $claim -MaxRunMinutes $maxRun -EventSink $EventSink -Confirm:$false) }
                $waited = Wait-DrillProcess -Process $process -SliceSeconds ($heartbeat * 60) -Beat $beat
            }
            finally { $process.Dispose() }
            $watch.Stop()

            $resultText = if (Test-Path -LiteralPath $resultPath -PathType Leaf) { [System.IO.File]::ReadAllText($resultPath) } else { $null }
            $verdict = Get-DrillVerdict -Json $resultText
            $state = if ([string]::Equals($verdict.Overall, 'error', [System.StringComparison]::Ordinal)) { 'failed' } else { 'completed' }
            [void](Exit-DrillRun -Context $context -SubscriptionId $subscription -Claim $claim -State $state -Confirm:$false)
            $ended = $true

            $seconds = [int][System.Math]::Round($watch.Elapsed.TotalSeconds)
            $hookArgument = [pscustomobject][ordered]@{ RunId = [string]$window.runId; Overall = $verdict.Overall; Score = $verdict.Score; DurationSeconds = $seconds; ArtifactsDir = $artifacts; MarkerGroup = [string]$claim.MarkerGroup }
            $hooks = [System.Collections.Generic.List[object]]::new()
            if ($PSBoundParameters.ContainsKey('PostDrillHook')) {
                foreach ($given in @($PostDrillHook | Where-Object { $null -ne $_ })) { $hooks.Add([pscustomobject]@{ Failure = 'A post-drill hook failed; the verdict is unchanged.'; Block = $given }) }
            }
            else {
                # No list was given: the cost hook, and the regression hook when a workspace is configured (without one the earlier drills cannot be read). Each hook loads its libraries inside its own
                # try, and builds a call context of its own when it starts: the context of the claim ends at the start plus the longest run, which a long drill may have used up.
                $load = { foreach ($library in @('DrillCost', 'DrillNotify', 'ScanQuery')) { Import-Module (Join-Path $PSScriptRoot 'lib' ($library + '.psm1')) } }
                $costHook = {
                    param($info)
                    & $load
                    $hookTime = [datetime]::UtcNow
                    $hookContext = New-DrillCallContext -DeadlineUtc $hookTime.AddMinutes($hookDeadlineMinutes) -SubscriptionId $subscription -WorkspaceResourceId $workspace
                    $coverage = Test-DrillTagCoverage -Context $hookContext -RunId $info.RunId -TwinRg $info.MarkerGroup
                    $estimate = Get-DrillEstimate -ArtifactsDir $info.ArtifactsDir -RunId $info.RunId
                    $line = Get-DrillCostLine -Context $hookContext -RunId $info.RunId -ScheduleId ([string]$window.scheduleId) -TwinRg $info.MarkerGroup -DrillStartUtc $hookTime.AddSeconds(-$info.DurationSeconds) `
                        -DrillEndUtc $hookTime -NowUtc $hookTime -TagCoverage $coverage -Estimate $estimate
                    Write-DrillCostEvent -Line $line -Sink $EventSink
                }
                $hooks.Add([pscustomobject]@{ Failure = 'A post-drill hook failed: cost; the verdict is unchanged.'; Block = $costHook })
                if ($workspace.Length -gt 0) {
                    $regressionHook = {
                        param($info)
                        & $load
                        $points = Get-DrillRegressionBound
                        $hookContext = New-DrillCallContext -DeadlineUtc ([datetime]::UtcNow.AddMinutes($hookDeadlineMinutes)) -SubscriptionId $subscription -WorkspaceResourceId $workspace
                        $answer = $null
                        try { $answer = Invoke-ScanLogQuery -Context $hookContext -Query (Get-DrillEventQuery -Type 'drill.completed') -Timespan $historyTimespan -TableName $consoleLogTable }
                        catch { if ($_.FullyQualifiedErrorId -cne 'TableNotFound') { throw } }
                        if ($null -ne $answer -and $answer.Partial) { throw [System.InvalidOperationException]::new('The history of the drills is partial.') }
                        # The query has no schedule filter for this type, so the rows are filtered here; the score is read from the line of each row, because the reader of the events does not carry it.
                        $history = [System.Collections.Generic.List[object]]::new()
                        foreach ($row in @(if ($null -ne $answer) { $answer.Rows })) {
                            foreach ($earlier in @((Read-DrillLogEvent -Row @($row)).Event)) {
                                if ($earlier.Type -cne 'drill.completed' -or $earlier.ScheduleId -cne [string]$window.scheduleId) { continue }
                                $score = $null
                                try { $score = (ConvertFrom-Json -InputObject ([string]$row.Log_s)).score } catch { $score = $null }
                                $history.Add([pscustomobject][ordered]@{ runId = $earlier.RunId; scheduleId = $earlier.ScheduleId; overall = $earlier.Overall; score = $score; completedUtc = $earlier.EventUtc })
                            }
                        }
                        $current = [pscustomobject][ordered]@{ runId = $info.RunId; scheduleId = [string]$window.scheduleId; overall = $info.Overall; score = $info.Score }
                        Write-DrillRegression -Regression (Get-DrillRegression -History @($history) -Current $current -Points $points) -Sink $EventSink
                    }
                    $hooks.Add([pscustomobject]@{ Failure = 'A post-drill hook failed: regression; the verdict is unchanged.'; Block = $regressionHook })
                }
            }
            foreach ($item in $hooks) {
                try { [void](& $item.Block $hookArgument) }
                catch { [System.Console]::Error.WriteLine($item.Failure) }
            }
            Write-LifecycleEvent -Type 'drill.completed' -Severity (Get-DrillSeverity -Overall $verdict.Overall) -Sink $EventSink -Field ([ordered]@{
                    runId           = [string]$window.runId
                    scheduleId      = [string]$window.scheduleId
                    overall         = $verdict.Overall
                    score           = $verdict.Score
                    durationSeconds = $seconds
                    state           = $state
                    exitCode        = $waited.ExitCode
                })
        }
    }
}
catch {
    [System.Console]::Error.WriteLine("Invoke-ScheduledDrill failed: $($_.Exception.Message)")
    $exitCode = 1
    if ($null -ne $claim -and -not $ended) {
        try { [void](Exit-DrillRun -Context $context -SubscriptionId $subscription -Claim $claim -State failed -Confirm:$false) }
        catch { [System.Console]::Error.WriteLine('The claim could not be ended; the sweeper ends it after its expiry.') }
    }
}
exit $exitCode
