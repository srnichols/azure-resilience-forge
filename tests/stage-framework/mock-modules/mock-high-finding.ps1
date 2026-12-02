#Requires -Version 7.4

<#
.SYNOPSIS
    The mock stage module mock-high-finding: a complete result with one high finding (the scenario high-finding of Invoke-MockStageModule.ps1).
#>

[CmdletBinding()]
param(
    [Parameter(Mandatory)][pscustomobject]$Context,
    [hashtable]$Options = @{},
    [switch]$Preflight
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

& (Join-Path $PSScriptRoot 'Invoke-MockStageModule.ps1') -Scenario 'high-finding' -ModuleId 'mock-high-finding' -Context $Context -Options $Options -Preflight:$Preflight
