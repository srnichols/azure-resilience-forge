#Requires -Version 7.4

<#
.SYNOPSIS
    The drill-queue stage module (stage protect, class lifecycle-job): reports how long the drill waited for its start.

.DESCRIPTION
    Follows the module entrypoint contract: it returns exactly one stage-module result and nothing else, and it only reads. The queue is not a check that runs before a drill: it decides, in the
    dispatcher (Invoke-DrillScheduler.ps1 and DrillQueue.psm1), which window may start, so this module only reports what the drill itself carries.

    A drill that the runner job started carries the identity of its window in the environment that the runner passes on to the driver: FORGE_RUN_ID, FORGE_SCHEDULE_ID and FORGE_WINDOW_START_UTC.
    The module accepts that identity only when it is whole and consistent (the same rule as the drill-scheduler module: the run id is the run id of the context, the schedule id and the
    window text are of their forms, and the run id is the one that Get-DrillRunId gives for that schedule id and window start). Then the result is complete (one drill window inspected) and
    the evidence holds two pointers, window:<start of the window> and wait-minutes:<n>, where n is the whole minutes from the start of the window to the start of the drill, floored and never
    below 0. The start of the drill is Context.DrillWindow.Start when that is a DateTime of kind Utc, else the clock of the module. The wait is a pointer and not a measurement: the registry
    of canonical measurements has no name for a wait. Any other drill is a manual one: not-applicable (manual-trigger).

    It calls no Azure API, writes no file and no tag, and prints nothing. -Preflight has no prerequisite to check: it returns nothing and does nothing else.

.PARAMETER Context
    The stage context. RunId and, when there is one, DrillWindow.Start are read; nothing is changed.

.PARAMETER Options
    None: the module has no option. The hashtable is accepted because every module is called with one, and it is read by no code of this script.

.PARAMETER Preflight
    Returns no row (the module has no prerequisite) and does nothing else.

.EXAMPLE
    & ./drill-queue.ps1 -Context $context -Options @{}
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

$script:ModuleId = 'drill-queue'
$script:ModuleClass = 'lifecycle-job'
$script:RunIdShape = '\Adr-[0-9]{8}-[0-9a-f]{8}\z'
$script:ScheduleIdShape = '\A[A-Za-z0-9][A-Za-z0-9._-]{0,79}\z'
$script:InstantShape = '\A[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z\z'

function Get-WindowIdentity {
    # The identity of the window that started this drill, or $null when the drill was not started by the scheduler (a variable is missing, or it does not agree with the others).
    # The same rule as the drill-scheduler module: the original is private to that script, and the run id is derived by Get-DrillRunId in both.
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
    $start = ConvertTo-TagInstantText -Value $windowStart
    if ($null -eq $start) { return $null }
    [pscustomobject]@{ RunId = $runId; ScheduleId = $scheduleId; WindowStartUtc = $windowStart }
}

function Get-DrillStart {
    # The start of the drill: Context.DrillWindow.Start when it is a DateTime of kind Utc, else the clock of the module.
    [CmdletBinding()]
    [OutputType([datetime])]
    param([Parameter(Mandatory)][pscustomobject]$Context)

    $window = $Context.PSObject.Properties['DrillWindow']
    if ($null -ne $window -and $null -ne $window.Value) {
        $start = $window.Value.PSObject.Properties['Start']
        if ($null -ne $start -and $start.Value -is [datetime] -and $start.Value.Kind -eq [System.DateTimeKind]::Utc) { return $start.Value }
    }
    [datetime]::UtcNow
}

if ($Preflight) { return }

$started = [datetime]::UtcNow
$identity = Get-WindowIdentity -Context $Context
if ($null -eq $identity) {
    New-StageModuleResult -Stage protect -ModuleId $script:ModuleId -ModuleClass $script:ModuleClass -Maturity ga -StartedAt $started -CompletedAt ([datetime]::UtcNow) -CoverageState not-applicable -Reason 'manual-trigger'
}
else {
    $windowStart = [datetime]::ParseExact($identity.WindowStartUtc, 'yyyy-MM-dd\THH:mm:ss\Z', [System.Globalization.CultureInfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::AssumeUniversal -bor [System.Globalization.DateTimeStyles]::AdjustToUniversal)
    $seconds = ((Get-DrillStart -Context $Context) - $windowStart).TotalSeconds
    $waitMinutes = $(if ($seconds -le 0) { 0 } else { [long][System.Math]::Floor($seconds / 60.0) })
    New-StageModuleResult -Stage protect -ModuleId $script:ModuleId -ModuleClass $script:ModuleClass -Maturity ga -StartedAt $started -CompletedAt ([datetime]::UtcNow) -CoverageState complete `
        -Scope @{ unit = 'drill-window'; total = 1; inspected = 1; skipped = 0; timedOut = 0; failed = 0 } `
        -QueryId @("window:$($identity.WindowStartUtc)", "wait-minutes:$waitMinutes")
}
