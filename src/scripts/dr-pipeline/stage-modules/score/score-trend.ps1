#Requires -Version 7.4

<#
.SYNOPSIS
    The score-trend stage module (stage score): the rolling trend of the measured drills of one CELL, read from the table BCDRValidationResult_CL of the workspace.

.DESCRIPTION
    Follows the module entrypoint: -Context, -Options and -Preflight. A normal run returns one native stage-module result for the module score-trend in the stage score. -Preflight returns the
    prerequisite row and makes no call and writes nothing. The work is Invoke-ScoreTrend of ScoreTrend.psm1: it only reads (one query through Invoke-ScanLogQuery, the one door to Log Analytics, which
    goes through Invoke-ScanAzRest), creates and changes nothing in Azure, writes no file and prints nothing. No caller sends the columns that it reads yet, so until a drill has
    sent them the result is complete and says that no telemetry row exists.

    -WhatIf. The module has nothing to withhold under -WhatIf, because it only reads: the common parameter is accepted and this script does not look at it. It makes no ShouldProcess call; the
    suppression below is the one that defender-ti.ps1 carries for the same reason.

.PARAMETER Context
    The stage context (New-StageContext). WorkspaceResourceId and DeadlineUtc are read, and so is CellId when the caller adds it; nothing is changed.

.PARAMETER Options
    lookbackDays (1 to 365, default 90), window (2 to 100, default 10), minDrills (2 to 100 and not above window, default 3), tolerancePercent (0 to 100, default 10) and timeoutMinutes (1 to 240,
    default 15: the deadline is the one of the context, and the number is only checked).

.PARAMETER Preflight
    Returns the prerequisite row (id, ok, kind, message, remediation when not met) and does nothing else.

.EXAMPLE
    & ./score-trend.ps1 -Context $context -Options @{ lookbackDays = 30 }
#>

[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSShouldProcess', '')]
[CmdletBinding(SupportsShouldProcess)]
param(
    [Parameter(Mandatory)][pscustomobject]$Context,
    [hashtable]$Options = @{},
    [switch]$Preflight
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

# A plain import without a forced reload: a test that mocks Invoke-ScanLogQuery in the scope of ScoreTrend keeps its mock.
$libDir = Join-Path (Split-Path -Parent (Split-Path -Parent $PSScriptRoot)) 'lib'
Import-Module (Join-Path $libDir 'ScoreTrend.psm1')

Invoke-ScoreTrend -Context $Context -Options $Options -Preflight:$Preflight
