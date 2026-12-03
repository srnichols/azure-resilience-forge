#Requires -Version 7.4

<#!
.SYNOPSIS
    The evidence-export stage module.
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

$libDir = Join-Path (Split-Path -Parent (Split-Path -Parent $PSScriptRoot)) 'lib'
Import-Module (Join-Path $libDir 'EvidenceExport.psm1')

Invoke-EvidenceExport -Context $Context -Options $Options -Preflight:$Preflight -WhatIf:$WhatIfPreference
