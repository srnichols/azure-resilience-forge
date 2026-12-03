#Requires -Version 7.4

<#
.SYNOPSIS
    The evidence-bundle stage module (stage score): the evidence bundle of the drill, written under evidence/bundle of the artifacts folder.

.DESCRIPTION
    Follows the module entrypoint: -Context, -Options and -Preflight. A normal run returns one native stage-module result for the module evidence-bundle in the stage score. -Preflight returns
    the prerequisite row and makes no call and writes nothing. The work is Invoke-EvidenceBundle of EvidenceBundle.psm1: it reads the hand-off files that the earlier modules left in evidence/work of the
    artifacts folder, writes the bundle (bundle.json last, as canonical bytes, with the artifacts it lists) into evidence/bundle, and answers with the path and the SHA-256 of bundle.json. It calls no
    Azure service and no web service, starts no process and needs no role: it writes local files only. The module is off in every CELL type until an operator turns it on.

    -WhatIf. The writer validates the whole bundle and writes nothing; the answer is not-applicable with the reason whatif.

.PARAMETER Context
    The stage context (New-StageContext). ArtifactsDir, RunId, CellType and Manifest are read; nothing is changed in it.

.PARAMETER Options
    None: the module takes no option, and an option makes it answer unavailable(customer-config).

.PARAMETER Preflight
    Returns the prerequisite row (id, ok, kind, message, remediation when not met) and does nothing else.

.EXAMPLE
    & ./evidence-bundle.ps1 -Context $context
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

# A plain import without a forced reload: a test that mocks Get-EvidenceBundleNow in the scope of EvidenceBundle keeps its mock.
$libDir = Join-Path (Split-Path -Parent (Split-Path -Parent $PSScriptRoot)) 'lib'
Import-Module (Join-Path $libDir 'EvidenceBundle.psm1')

Invoke-EvidenceBundle -Context $Context -Options $Options -Preflight:$Preflight -WhatIf:$WhatIfPreference
