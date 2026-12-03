#Requires -Version 7.4

<#
.SYNOPSIS
    The mock stage module mock-complete: a complete result with no finding (the scenario complete of Invoke-MockStageModule.ps1).
#>

[CmdletBinding()]
param(
    [Parameter(Mandatory)][pscustomobject]$Context,
    [hashtable]$Options = @{},
    [switch]$Preflight
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

& (Join-Path $PSScriptRoot 'Invoke-MockStageModule.ps1') -Scenario 'complete' -ModuleId 'mock-complete' -Context $Context -Options $Options -Preflight:$Preflight
