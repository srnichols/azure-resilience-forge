#Requires -Version 7.4

<#
.SYNOPSIS
    The mock stage module mock-unavailable: an unavailable result for the reason customer-config (the scenario unavailable of
    Invoke-MockStageModule.ps1).
#>

[CmdletBinding()]
param(
    [Parameter(Mandatory)][pscustomobject]$Context,
    [hashtable]$Options = @{},
    [switch]$Preflight
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

& (Join-Path $PSScriptRoot 'Invoke-MockStageModule.ps1') -Scenario 'unavailable' -ModuleId 'mock-unavailable' -Context $Context -Options $Options -Preflight:$Preflight
