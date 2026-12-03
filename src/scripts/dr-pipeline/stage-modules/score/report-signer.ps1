#Requires -Version 7.4

<#
.SYNOPSIS
    The report-signer stage module for the detached evidence signature.
.DESCRIPTION
    Follows the stage-module entrypoint. It delegates all signing, verification and reason mapping to ReportSigner.psm1.
.PARAMETER Context
    The stage context produced by New-StageContext.
.PARAMETER Options
    The report-signer descriptor options: key, engine and pinnedThumbprint.
.PARAMETER Preflight
    Returns the module prerequisite row without signing.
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
Import-Module (Join-Path $libDir 'ReportSigner.psm1')

Invoke-ReportSigner -Context $Context -Options $Options -Preflight:$Preflight -WhatIf:$WhatIfPreference
