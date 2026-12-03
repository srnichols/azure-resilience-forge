#Requires -Version 7.4

<#
.SYNOPSIS
    The mock stage module mock-throws: throws a plain error (the scenario throws of Invoke-MockStageModule.ps1). It sits in faults/ because the
    contract kit would fail it by design; StageOrchestrator.Tests.ps1 runs it.
#>

[CmdletBinding()]
param(
    [Parameter(Mandatory)][pscustomobject]$Context,
    [hashtable]$Options = @{},
    [switch]$Preflight
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

& (Join-Path $PSScriptRoot '..' 'Invoke-MockStageModule.ps1') -Scenario 'throws' -ModuleId 'mock-throws' -Context $Context -Options $Options -Preflight:$Preflight
