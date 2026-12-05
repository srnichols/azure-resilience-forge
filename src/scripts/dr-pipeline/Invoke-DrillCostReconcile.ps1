#Requires -Version 7.4

<#
.SYNOPSIS
    The daily cost job of the drill lifecycle: reads the cost of the drills whose cost is due and writes one drill.cost event for each.

.DESCRIPTION
    The daily cost reconcile of the drill-lifecycle group. One tick reads the drill.completed and drill.cost events of the last 30 days from the console logs of the jobs
    (ContainerAppConsoleLogs_CL), picks the runs that are due, reads the cost of each in Cost Management and writes the drill.cost event that carries the result as one line
    on standard output, which the job's console log keeps. Everything that decides what is due, what is read and what a line says is in DrillCost.psm1
    (Invoke-DrillCostReconcilePass); this script only reads its settings, checks them before it calls anything, builds the call context and reports.

    A run is due when its drill.completed event is in the window, none of its cost events is measured, the end of the drill plus -LagHours has passed and, when its latest cost
    event is an unavailable one, that event is at least 24 hours old. A measured run is final and is never read again. At most -MaxRuns (20) runs are read in a tick, the oldest
    first, one query at a time with -PaceSeconds (15) between two queries (a pause, because the Cost Management query API throttles with HTTP 429). A query that is
    answered with HTTP 429 is retried three times (inside DrillCost.psm1) and then written as unavailable(cost-throttled); the next tick tries again.

    What it reads: the console logs of the workspace and Cost Management (POST on the cost query, which is a read). What it writes: drill.cost events on standard output, and a
    summary line on the information stream. It writes no tag and calls no Azure command that changes anything. -WhatIf still reads and writes no event.

    Fail closed: a missing or malformed subscription id or workspace resource id stops the script with exit code 2 before any call.

    Roles that the identity that runs it needs: Cost Management Reader on the subscription (the cost query) and Log Analytics Reader on the workspace (the event read).

.PARAMETER SubscriptionId
    The subscription that holds the drill groups, a GUID. Default: the environment variable FORGE_SUBSCRIPTION_ID.

.PARAMETER WorkspaceResourceId
    The resource id of the Log Analytics workspace that holds the console logs of the jobs. Default: the environment variable FORGE_WORKSPACE_RESOURCE_ID.

.PARAMETER LagHours
    Hours after the end of a drill before its cost is read, 1 to 720. Default 72, the pay-as-you-go ceiling (enterprise and MCA data arrive in 8 to 24 hours).

.PARAMETER BandwidthMeterCategory
    The meter category of the network egress that the variance compares with the estimate. No default: without it no bandwidth subtotal and no variance are written.
    Default: the environment variable FORGE_BANDWIDTH_METER_CATEGORY.

.PARAMETER PaceSeconds
    Seconds between two cost queries, 0 to 600. Default 15.

.PARAMETER MaxRuns
    The most runs that one tick reads, 1 to 20. Default 20.

.PARAMETER DeadlineMinutes
    Minutes after which a call of the tick is no longer started, 1 to 240. Default 30.

.EXAMPLE
    ./Invoke-DrillCostReconcile.ps1 -SubscriptionId <subscription id> -WorkspaceResourceId <workspace resource id> -WhatIf

.NOTES
    Exit code 0: the tick ran (a run that is unavailable is a line, not a failure). 1: a run could not be processed, or the tick failed. 2: a setting is missing or malformed.
#>

[CmdletBinding(SupportsShouldProcess, ConfirmImpact = 'Low')]
param(
    [Parameter()]
    [string]$SubscriptionId = $env:FORGE_SUBSCRIPTION_ID,

    [Parameter()]
    [string]$WorkspaceResourceId = $env:FORGE_WORKSPACE_RESOURCE_ID,

    [Parameter()]
    [ValidateRange(1, 720)]
    [int]$LagHours = 72,

    [Parameter()]
    [string]$BandwidthMeterCategory = $env:FORGE_BANDWIDTH_METER_CATEGORY,

    [Parameter()]
    [ValidateRange(0, 600)]
    [int]$PaceSeconds = 15,

    [Parameter()]
    [ValidateRange(1, 20)]
    [int]$MaxRuns = 20,

    [Parameter()]
    [ValidateRange(1, 240)]
    [int]$DeadlineMinutes = 30
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

function Exit-CostJob {
    param([Parameter(Mandatory)][int]$Code, [Parameter(Mandatory)][string]$Message)
    $Host.UI.WriteErrorLine('drill-cost-reconcile: ' + $Message)
    exit $Code
}

# A setting that is missing is refused here, before any module is loaded or any call is made: New-DrillCallContext would accept an empty id.
if ([string]::IsNullOrEmpty($SubscriptionId)) { Exit-CostJob -Code 2 -Message 'No subscription: pass -SubscriptionId or set FORGE_SUBSCRIPTION_ID. Nothing was called.' }
if ([string]::IsNullOrEmpty($WorkspaceResourceId)) { Exit-CostJob -Code 2 -Message 'No workspace: pass -WorkspaceResourceId or set FORGE_WORKSPACE_RESOURCE_ID. Nothing was called.' }

Import-Module (Join-Path $PSScriptRoot 'lib' 'DrillLifecycle.Common.psm1')
Import-Module (Join-Path $PSScriptRoot 'lib' 'DrillCost.psm1')

try {
    $context = New-DrillCallContext -DeadlineUtc ([datetime]::UtcNow.AddMinutes($DeadlineMinutes)) -SubscriptionId $SubscriptionId -WorkspaceResourceId $WorkspaceResourceId
}
catch {
    Exit-CostJob -Code 2 -Message 'The subscription id must be a GUID and the workspace id the resource id of a Log Analytics workspace. Nothing was called.'
}

# The closure keeps the cmdlet, so that -WhatIf and -Confirm decide whether an event is written. The reads below are not state changes.
$cmdlet = $PSCmdlet
$emit = {
    param($Line)
    if ($cmdlet.ShouldProcess(('drill.cost event of run ' + $Line.runId), 'write')) { Write-DrillCostEvent -Line $Line }
}.GetNewClosure()

$arguments = @{ Context = $context; LagHours = $LagHours; PaceSeconds = $PaceSeconds; MaxRun = $MaxRuns; Emit = $emit }
if (-not [string]::IsNullOrEmpty($BandwidthMeterCategory)) { $arguments['BandwidthMeterCategory'] = $BandwidthMeterCategory }

# The wrappers of the Azure calls pass a body in a temporary file, which the cmdlets under them refuse to make when -WhatIf is in effect.
$WhatIfPreference = $false
try {
    $summary = Invoke-DrillCostReconcilePass @arguments
}
catch {
    Exit-CostJob -Code 1 -Message ('The tick failed: ' + $_.Exception.GetType().Name + '.')
}

$text = 'drill-cost-reconcile: runs {0}, measured {1}, not due {2}, no completed event {3}, due {4}, queried {5}, emitted {6}, deferred {7}, failed {8}, unreadable rows {9}, partial {10}, table missing {11}.' -f
    $summary.Runs, $summary.Measured, $summary.NotDue, $summary.NoCompleted, $summary.Due, $summary.Queried, $summary.Emitted, $summary.Deferred, $summary.Failed, $summary.Invalid, $summary.Partial, $summary.TableMissing
Write-Information -MessageData $text -InformationAction Continue
if ($summary.Failed -gt 0) { exit 1 }
exit 0
