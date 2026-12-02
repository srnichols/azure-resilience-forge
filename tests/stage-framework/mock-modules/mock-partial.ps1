#Requires -Version 7.4

<#
.SYNOPSIS
    The mock stage module mock-partial: a partial result for the reason timeout (the scenario partial of Invoke-MockStageModule.ps1).
#>

[CmdletBinding()]
param(
    [Parameter(Mandatory)][pscustomobject]$Context,
    [hashtable]$Options = @{},
    [switch]$Preflight
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

& (Join-Path $PSScriptRoot 'Invoke-MockStageModule.ps1') -Scenario 'partial' -ModuleId 'mock-partial' -Context $Context -Options $Options -Preflight:$Preflight
