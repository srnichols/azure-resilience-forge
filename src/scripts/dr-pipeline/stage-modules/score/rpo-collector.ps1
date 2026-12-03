#Requires -Version 7.4

<#
.SYNOPSIS
    The rpo-collector stage module (stage score): the platform recovery point time, its age and the replication RPO of a restore, read from Azure Backup or Azure Site Recovery.

.DESCRIPTION
    Follows the module entrypoint: -Context, -Options and -Preflight. A normal run returns one native stage-module result for the module
    rpo-collector in the stage score. -Preflight returns the prerequisite row and makes no call and writes nothing. The work is Invoke-RpoCollector of
    RecoveryCollectors.psm1: it only reads (GET, through Invoke-ScanAzRest, the one Azure door), creates and changes nothing in Azure, writes one evidence
    file under Context.ArtifactsDir and prints nothing. When the provider result already carries the recovery point time it makes no call.

    -WhatIf. The module has nothing to withhold under -WhatIf, because it only reads: the common parameter is accepted and this script does not look at
    it. It makes no ShouldProcess call; the suppression below is the one that defender-ti.ps1 carries for the same reason.

.PARAMETER Context
    The stage context (New-StageContext). Restore, ArtifactsDir and DeadlineUtc are read; nothing is changed.

.PARAMETER Options
    jobResourceId (the resource id of a restore job of either vault kind, at most 512 characters), lookbackMinutes (1 to 1440, default 480) and
    timeoutMinutes (1 to 240, default 15: the deadline is the one of the context, and the number is only checked).

.PARAMETER Preflight
    Returns the prerequisite rows (id, ok, kind, message, remediation when not met) and does nothing else.

.EXAMPLE
    & ./rpo-collector.ps1 -Context $context -Options @{}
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

# A plain import without a forced reload: a test that mocks Invoke-ScanAzRest in the scope of RecoveryCollectors keeps its mock.
$libDir = Join-Path (Split-Path -Parent (Split-Path -Parent $PSScriptRoot)) 'lib'
Import-Module (Join-Path $libDir 'RecoveryCollectors.psm1')

Invoke-RpoCollector -Context $Context -Options $Options -Preflight:$Preflight
