#Requires -Version 7.4

<#
.SYNOPSIS
    The secure-score-signal stage module (stage score): the Defender for Cloud secure score of the subscription, read as corroboration.

.DESCRIPTION
    Follows the module entrypoint: -Context, -Options and -Preflight. A normal run returns one native stage-module result for the module
    secure-score-signal in the stage score. -Preflight returns the prerequisite row and makes no call. The work is Invoke-SecureScoreSignal of
    ScoreSignals.psm1: it only reads (GET, through Invoke-ScanAzRest, the one Azure door), creates and changes nothing in Azure, writes no file and prints
    nothing. The module corroborates and never scores: it is off by default in every CELL type, advisory and never required, and its one finding is info.

    -WhatIf. The module has nothing to withhold under -WhatIf, because it only reads: the common parameter is accepted and this script does not look at
    it. It makes no ShouldProcess call; the suppression below is the one that defender-ti.ps1 carries for the same reason.

.PARAMETER Context
    The stage context (New-StageContext). SubscriptionId and DeadlineUtc are read; nothing is changed.

.PARAMETER Options
    timeoutMinutes (1 to 240, default 15: the deadline is the one of the context, and the number is only checked).

.PARAMETER Preflight
    Returns the prerequisite row (id, ok, kind, message, remediation when not met) and does nothing else.

.EXAMPLE
    & ./secure-score-signal.ps1 -Context $context -Options @{}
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

# A plain import without a forced reload: a test that mocks Invoke-ScanAzRest in the scope of ScoreSignals keeps its mock.
$libDir = Join-Path (Split-Path -Parent (Split-Path -Parent $PSScriptRoot)) 'lib'
Import-Module (Join-Path $libDir 'ScoreSignals.psm1')

Invoke-SecureScoreSignal -Context $Context -Options $Options -Preflight:$Preflight
