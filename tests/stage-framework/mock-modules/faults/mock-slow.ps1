#Requires -Version 7.4

<#
.SYNOPSIS
    The mock stage module mock-slow: waits until the deadline of its context has passed and then makes a call that the deadline stops (the
    scenario slow of Invoke-MockStageModule.ps1). It sits in faults/ because the contract kit would fail it by design; StageOrchestrator.Tests.ps1
    runs it.
#>

[CmdletBinding()]
param(
    [Parameter(Mandatory)][pscustomobject]$Context,
    [hashtable]$Options = @{},
    [switch]$Preflight
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

& (Join-Path $PSScriptRoot '..' 'Invoke-MockStageModule.ps1') -Scenario 'slow' -ModuleId 'mock-slow' -Context $Context -Options $Options -Preflight:$Preflight
