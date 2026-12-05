#Requires -Version 7.4

<#
.SYNOPSIS
    The continuous-signals stage module (stage protect, class lifecycle-job): counts the latest signals of the continuous-validation lane by kind.

.DESCRIPTION
    Follows the module entrypoint contract: it returns exactly one stage-module result and nothing else, and it only reads. The signals are written by a continuous-validation monitor that is not part of this repository; this module reads
    what exists (the option signalsPath: a file, or a folder of .json files, of signal documents of forge.signal/1) with Get-LatestSignal and reports counts, never a signal: the latest signal of each
    customer, cell and kind is counted once, and the evidence holds one pointer for each of the four kinds, signal-kind:<kind>:<count> (0 for a kind with none). No signal id, customer id or cell id
    is written to the result.

    The result is complete when every document that was read is a valid signal; partial with the reason customer-config when some documents were not valid (they are counted as skipped and never
    named); unavailable with the reason customer-config when the option is not given, is empty or is not a text, names a path that is not there, or when nothing valid was found. The scope has the
    unit signals: total is the documents read, inspected the valid ones and skipped the others.

    It calls no Azure API, writes no file and no tag, and prints nothing. -Preflight returns nothing: the one prerequisite, the option, is checked by the run itself.

.PARAMETER Context
    The stage context. It is not read; nothing is changed.

.PARAMETER Options
    signalsPath: a file, or a folder of .json files, of signal documents. No default.

.PARAMETER Preflight
    Returns no row and does nothing else.

.EXAMPLE
    & ./continuous-signals.ps1 -Context $context -Options @{ signalsPath = 'E:\signals' }
#>

[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSShouldProcess', '')]
[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSReviewUnusedParameter', 'Context', Justification = 'The module reads signal documents only: every module is called with the context, so the parameter is declared and read by no code.')]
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
Import-Module (Join-Path $libDir 'StageModule.Common.psm1')
Import-Module (Join-Path $libDir 'ContinuousSignals.psm1')

$script:ModuleId = 'continuous-signals'
$script:ModuleClass = 'lifecycle-job'

if ($Preflight) { return }

$started = [datetime]::UtcNow
$source = $Options['signalsPath']
$read = $null
if ($source -is [string] -and -not [string]::IsNullOrWhiteSpace($source)) {
    try { $read = Get-LatestSignal -Path $source }
    catch [ContinuousSignalError] { $read = $null } # a source that is not there, or too large to read, is a source that customer configuration has to put right
}
if ($null -eq $read -or $read.Valid -eq 0) {
    New-StageModuleResult -Stage protect -ModuleId $script:ModuleId -ModuleClass $script:ModuleClass -Maturity ga -StartedAt $started -CompletedAt ([datetime]::UtcNow) -CoverageState unavailable -Reason 'customer-config'
}
else {
    $queryId = foreach ($kind in (Get-SignalKindName)) { 'signal-kind:{0}:{1}' -f $kind, @($read.Signal | Where-Object { $_.kind -ceq $kind }).Count }
    $scope = @{ unit = 'signals'; total = $read.Total; inspected = $read.Valid; skipped = $read.Invalid; timedOut = 0; failed = 0 }
    if ($read.Invalid -gt 0) {
        New-StageModuleResult -Stage protect -ModuleId $script:ModuleId -ModuleClass $script:ModuleClass -Maturity ga -StartedAt $started -CompletedAt ([datetime]::UtcNow) -CoverageState partial -Reason 'customer-config' -Scope $scope -QueryId @($queryId)
    }
    else {
        New-StageModuleResult -Stage protect -ModuleId $script:ModuleId -ModuleClass $script:ModuleClass -Maturity ga -StartedAt $started -CompletedAt ([datetime]::UtcNow) -CoverageState complete -Scope $scope -QueryId @($queryId)
    }
}
