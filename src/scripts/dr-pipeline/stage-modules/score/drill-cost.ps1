#Requires -Version 7.4

<#
.SYNOPSIS
    The stage module drill-cost: the cost line of one drill, as a stage-module result (stage score, class cost-reporter).

.DESCRIPTION
    The cost stage module of the drill-lifecycle group. It reads nothing that it does not need and changes nothing in Azure:
      1. counts the resources of the drill group with and without the run-id tag (one Resource Graph query: Test-DrillTagCoverage);
      2. reads the estimate that the egress cost model left in stage-0-protect-result.json (Get-DrillEstimate; none when no egress cost model wrote one);
      3. builds the cost line of the run (Get-DrillCostLine): pending inside the lag, then measured or unavailable from the Cost Management query;
      4. writes that line as one drill.cost event on standard output (Write-DrillCostEvent), which the reconcile job reads back and copies the estimate and the tag
         coverage from; set the option writeEvent to false to write none;
      5. returns ConvertTo-DrillCostResult of the line: cost.measuredUsd only for a measured line in USD, cost.estimatedUsd for the estimate, coverage that says the state
         (measured: complete; another currency: partial with currency-not-usd; pending: partial with cost-pending; unavailable with its reason), one finding when
         a resource of the group has no run-id tag (the reason tag-missing; never a silent pass) and one low finding, tag-coverage-unknown, when the group could not be read
         (the coverage is then not known, which is not a clean coverage: it is no reason and changes no state).

    The amount travels in the line, the drill.cost event and cost.measuredUsd; only coverage and finding counts reach telemetry.

    With -Preflight the script has no side effect and never throws: it returns { id, ok, kind, message } rows for the prerequisite customer-config (the run id, the twin group,
    the drill window and the options are there and are of the right kind). A row that is not ok makes the module unavailable(customer-config).

.PARAMETER Context
    The ScanContext of the stage: RunId, TwinRg, SubscriptionId, DrillWindow { Start, End }, DeadlineUtc and, when there is one, ArtifactsDir and ScheduleId.

.PARAMETER Options
    lagHours (1 to 720, default 72): hours after the end of the drill before the cost is read. bandwidthMeterCategory (text, no default): the meter category of the network
    egress; without it no bandwidth subtotal and no variance are written. writeEvent (true or false, default true): whether the line is also written as a drill.cost event.

.PARAMETER Preflight
    Returns the checks of the prerequisites and does nothing else.
#>

[CmdletBinding()]
param(
    [Parameter(Mandatory)]
    [pscustomobject]$Context,

    [Parameter()]
    [hashtable]$Options = @{},

    [Parameter()]
    [switch]$Preflight
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$moduleVersion = '1.0.0'

function Get-ContextValue {
    param([AllowNull()][object]$InputObject, [Parameter(Mandatory)][string]$Name)
    if ($null -eq $InputObject) { return $null }
    if ($InputObject -is [System.Collections.IDictionary]) {
        if ($InputObject.Contains($Name)) { return $InputObject[$Name] }
        return $null
    }
    $property = $InputObject.PSObject.Properties[$Name]
    if ($null -eq $property) { return $null }
    $property.Value
}

function Get-ConfigProblem {
    # The first thing that makes the drill impossible to read, as a sentence, or $null when the context and the options are usable.
    param([AllowNull()][object]$Ctx, [Parameter(Mandatory)][hashtable]$Option)

    foreach ($name in @('RunId', 'TwinRg')) {
        $value = Get-ContextValue -InputObject $Ctx -Name $name
        if ($value -isnot [string] -or $value.Length -eq 0) { return "The context has no $name." }
    }
    # Get-DrillTwinGroupName is the one reader of the shape of a run id: it refuses a text that is not dr-yyyyMMdd-xxxxxxxx.
    try { [void](Get-DrillTwinGroupName -RunId (Get-ContextValue -InputObject $Ctx -Name 'RunId')) }
    catch { return 'The run id of the context is not a run id.' }
    $window = Get-ContextValue -InputObject $Ctx -Name 'DrillWindow'
    foreach ($name in @('Start', 'End')) {
        $instant = Get-ContextValue -InputObject $window -Name $name
        if ($instant -isnot [datetime] -or $instant.Kind -eq [System.DateTimeKind]::Unspecified) { return "The context has no drill window with a $name that is a date of a known kind." }
    }
    if ((Get-ContextValue -InputObject $window -Name 'Start') -gt (Get-ContextValue -InputObject $window -Name 'End')) { return 'The drill window starts after it ends.' }
    if ($Option.ContainsKey('lagHours')) {
        $lag = $Option['lagHours']
        if (-not ($lag -is [int] -or $lag -is [long]) -or $lag -lt 1 -or $lag -gt 720) { return 'The option lagHours must be a whole number from 1 to 720.' }
    }
    if ($Option.ContainsKey('bandwidthMeterCategory') -and ($Option['bandwidthMeterCategory'] -isnot [string] -or $Option['bandwidthMeterCategory'].Length -eq 0)) { return 'The option bandwidthMeterCategory must be a text.' }
    if ($Option.ContainsKey('writeEvent') -and $Option['writeEvent'] -isnot [bool]) { return 'The option writeEvent must be true or false.' }
    $null
}

Import-Module (Join-Path $PSScriptRoot '..' '..' 'lib' 'DrillLifecycle.Common.psm1') -ErrorAction Stop
Import-Module (Join-Path $PSScriptRoot '..' '..' 'lib' 'StageModule.Common.psm1') -ErrorAction Stop
Import-Module (Join-Path $PSScriptRoot '..' '..' 'lib' 'DrillCost.psm1') -ErrorAction Stop

if ($Preflight) {
    try { $problem = Get-ConfigProblem -Ctx $Context -Option $Options }
    catch { $problem = 'The context and the options could not be read.' }
    [pscustomobject]@{
        id      = 'customer-config'
        ok      = ($null -eq $problem)
        kind    = 'customer-config'
        message = $(if ($null -eq $problem) { 'The run, the twin group, the drill window and the options are usable.' } else { $problem })
    }
    return
}

$started = [datetime]::UtcNow
$problem = Get-ConfigProblem -Ctx $Context -Option $Options
if ($null -ne $problem) {
    New-StageModuleResult -Stage 'score' -ModuleId 'drill-cost' -ModuleClass 'cost-reporter' -Maturity 'ga' -ModuleVersion $moduleVersion -StartedAt $started -CompletedAt ([datetime]::UtcNow) -CoverageState 'unavailable' -Reason 'customer-config'
    return
}

$runId = [string](Get-ContextValue -InputObject $Context -Name 'RunId')
$twinRg = [string](Get-ContextValue -InputObject $Context -Name 'TwinRg')
$window = Get-ContextValue -InputObject $Context -Name 'DrillWindow'
$artifacts = Get-ContextValue -InputObject $Context -Name 'ArtifactsDir'
$schedule = Get-ContextValue -InputObject $Context -Name 'ScheduleId'
$lagHours = if ($Options.ContainsKey('lagHours')) { [int]$Options['lagHours'] } else { 72 }
$writeEvent = if ($Options.ContainsKey('writeEvent')) { [bool]$Options['writeEvent'] } else { $true }

try {
    $coverage = Test-DrillTagCoverage -Context $Context -RunId $runId -TwinRg $twinRg
    $estimate = Get-DrillEstimate -ArtifactsDir $(if ($artifacts -is [string]) { $artifacts } else { '' }) -RunId $runId
    $arguments = @{
        Context       = $Context
        RunId         = $runId
        ScheduleId    = $(if ($schedule -is [string]) { $schedule } else { '' })
        TwinRg        = $twinRg
        DrillStartUtc = (Get-ContextValue -InputObject $window -Name 'Start')
        DrillEndUtc   = (Get-ContextValue -InputObject $window -Name 'End')
        LagHours      = $lagHours
        TagCoverage   = $coverage
        Estimate      = $estimate
    }
    if ($Options.ContainsKey('bandwidthMeterCategory')) { $arguments['BandwidthMeterCategory'] = [string]$Options['bandwidthMeterCategory'] }
    $line = Get-DrillCostLine @arguments
}
catch [System.ArgumentException] {
    # A value that the functions refuse (a run id or a group name of the wrong shape) is a fault of the configuration, not of the engine.
    New-StageModuleResult -Stage 'score' -ModuleId 'drill-cost' -ModuleClass 'cost-reporter' -Maturity 'ga' -ModuleVersion $moduleVersion -StartedAt $started -CompletedAt ([datetime]::UtcNow) -CoverageState 'unavailable' -Reason 'customer-config'
    return
}

if ($writeEvent) {
    try { Write-DrillCostEvent -Line $line }
    catch { Write-Warning ('The drill.cost event was not written: ' + $_.Exception.GetType().Name + '.') }
}
ConvertTo-DrillCostResult -Line $line -StartedAt $started -CompletedAt ([datetime]::UtcNow)
