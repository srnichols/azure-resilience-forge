#Requires -Version 7.4

<#
.SYNOPSIS
    The drill-scheduler stage module (stage protect, class scheduler): reports who triggered the drill.

.DESCRIPTION
    Follows the module entrypoint contract: it returns exactly one stage-module result and nothing else, and it only reads. The scheduler is not a check that runs before a drill: it is
    what starts the drill (Invoke-DrillScheduler.ps1 and Invoke-ScheduledDrill.ps1), so this module only reports the trigger that the run carries.

    A drill that the runner job started carries the identity of its window in the environment that the runner passes on to the driver: FORGE_RUN_ID, FORGE_SCHEDULE_ID and
    FORGE_WINDOW_START_UTC. The module accepts that identity only when it is whole and consistent: the run id is the run id of the context, the schedule id and the window text are of
    their forms, and the run id is the one that Get-DrillRunId gives for that schedule id and window start. Then the result is complete (one drill window inspected), with the schedule,
    the run and the window as pointers into the lifecycle events. Any other drill is a manual one: not-applicable (manual-trigger).

    It calls no Azure API, writes no file and no tag, and prints nothing. -Preflight has no prerequisite to check: it returns nothing and does nothing else.

.PARAMETER Context
    The stage context. Only RunId is read; nothing is changed.

.PARAMETER Options
    None: the module has no option. The hashtable is accepted because every module is called with one, and it is read by no code of this script.

.PARAMETER Preflight
    Returns no row (the module has no prerequisite) and does nothing else.

.EXAMPLE
    & ./drill-scheduler.ps1 -Context $context -Options @{}
#>

[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSShouldProcess', '')]
[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSReviewUnusedParameter', 'Options', Justification = 'The module has no option: every module is called with the hashtable, so the parameter is declared and read by no code.')]
[CmdletBinding(SupportsShouldProcess)]
param(
    [Parameter(Mandatory)][pscustomobject]$Context,
    [hashtable]$Options = @{},
    [switch]$Preflight
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

# Plain imports without a forced reload, like the other modules of the stage.
$libDir = Join-Path $PSScriptRoot '..' '..' 'lib'
Import-Module (Join-Path $libDir 'DrillLifecycle.Common.psm1')
Import-Module (Join-Path $libDir 'StageModule.Common.psm1')

$script:ModuleId = 'drill-scheduler'
$script:ModuleClass = 'scheduler'
$script:RunIdShape = '\Adr-[0-9]{8}-[0-9a-f]{8}\z'
$script:ScheduleIdShape = '\A[A-Za-z0-9][A-Za-z0-9._-]{0,79}\z'
$script:InstantShape = '\A[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z\z'

function Get-SchedulerIdentity {
    # The identity of the window that started this drill, or $null when the drill was not started by the scheduler (a variable is missing, or it does not agree with the others).
    [CmdletBinding()]
    param([Parameter(Mandatory)][pscustomobject]$Context)

    $runId = [System.Environment]::GetEnvironmentVariable('FORGE_RUN_ID')
    $scheduleId = [System.Environment]::GetEnvironmentVariable('FORGE_SCHEDULE_ID')
    $windowStart = [System.Environment]::GetEnvironmentVariable('FORGE_WINDOW_START_UTC')
    if ([string]::IsNullOrEmpty($runId) -or [string]::IsNullOrEmpty($scheduleId) -or [string]::IsNullOrEmpty($windowStart)) { return $null }
    if ($runId -cnotmatch $script:RunIdShape -or $scheduleId -cnotmatch $script:ScheduleIdShape -or $windowStart -cnotmatch $script:InstantShape) { return $null }
    $contextRun = $Context.PSObject.Properties['RunId']
    if ($null -eq $contextRun -or $contextRun.Value -isnot [string] -or -not [string]::Equals($contextRun.Value, $runId, [System.StringComparison]::Ordinal)) { return $null }
    try { $expected = Get-DrillRunId -ScheduleId $scheduleId -WindowStartUtc $windowStart }
    catch { return $null }
    if (-not [string]::Equals($expected, $runId, [System.StringComparison]::Ordinal)) { return $null }
    [pscustomobject]@{ RunId = $runId; ScheduleId = $scheduleId; WindowStartUtc = $windowStart }
}

if ($Preflight) { return }

$started = [datetime]::UtcNow
$identity = Get-SchedulerIdentity -Context $Context
if ($null -eq $identity) {
    New-StageModuleResult -Stage protect -ModuleId $script:ModuleId -ModuleClass $script:ModuleClass -Maturity ga -StartedAt $started -CompletedAt ([datetime]::UtcNow) -CoverageState not-applicable -Reason 'manual-trigger'
}
else {
    New-StageModuleResult -Stage protect -ModuleId $script:ModuleId -ModuleClass $script:ModuleClass -Maturity ga -StartedAt $started -CompletedAt ([datetime]::UtcNow) -CoverageState complete `
        -Scope @{ unit = 'drill-window'; total = 1; inspected = 1; skipped = 0; timedOut = 0; failed = 0 } `
        -QueryId @("schedule:$($identity.ScheduleId)", "run:$($identity.RunId)", "window:$($identity.WindowStartUtc)")
}
