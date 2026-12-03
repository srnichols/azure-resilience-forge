#Requires -Version 7.4

<#
.SYNOPSIS
    The wara-benchmark stage module (stage score): a Well-Architected review that the customer exported to a file, read as corroboration.

.DESCRIPTION
    Follows the module entrypoint: -Context, -Options and -Preflight. A normal run returns one native stage-module result for the module
    wara-benchmark in the stage score. -Preflight returns the prerequisite row and opens no file. The work is Invoke-WaraBenchmark of ScoreSignals.psm1:
    it reads the file at Options.resultPath (at most 5 MiB, never written, never fetched from the network), calls no API and prints nothing. The module
    corroborates and never scores: it is off by default in every CELL type, advisory and never required.

    -WhatIf. The module has nothing to withhold under -WhatIf, because it only reads: the common parameter is accepted and this script does not look at
    it. It makes no ShouldProcess call; the suppression below is the one that defender-ti.ps1 carries for the same reason.

.PARAMETER Context
    The stage context (New-StageContext). This module does not read it.

.PARAMETER Options
    resultPath (the path of the benchmark file; no default) and timeoutMinutes (1 to 240, default 15: the deadline is the one of the context, and the
    number is only checked).

.PARAMETER Preflight
    Returns the prerequisite row (id, ok, kind, message, remediation when not met) and does nothing else.

.EXAMPLE
    & ./wara-benchmark.ps1 -Context $context -Options @{ resultPath = 'C:\exports\benchmark.json' }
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

# A plain import without a forced reload: a test that mocks a command in the scope of ScoreSignals keeps its mock.
$libDir = Join-Path (Split-Path -Parent (Split-Path -Parent $PSScriptRoot)) 'lib'
Import-Module (Join-Path $libDir 'ScoreSignals.psm1')

Invoke-WaraBenchmark -Context $Context -Options $Options -Preflight:$Preflight
