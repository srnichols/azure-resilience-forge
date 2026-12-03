#Requires -Version 7.4

<#
.SYNOPSIS
    Runs the compliance mapper stage module for the score stage.

.DESCRIPTION
    Resolves the catalog entries for the manifest framework lists and writes the mapping hand-off under evidence/work. The module is offline and makes no Azure call.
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

$libDirectory = Join-Path (Split-Path -Parent (Split-Path -Parent $PSScriptRoot)) 'lib'
Import-Module (Join-Path $libDirectory 'ComplianceMapping.psm1')

Invoke-ComplianceMapper -Context $Context -Options $Options -Preflight:$Preflight -WhatIf:$WhatIfPreference
