#Requires -Version 7.4

<#
.SYNOPSIS
    Exports the deterministic PowerShell scenario and stage-profile expectations.

.DESCRIPTION
    Resolves the five scenario seeds for five CELL types and the empty and explicit-entry fixture manifests,
    then resolves every stage profile for the same CELL types and manifests. It writes only the selected output root.
#>

[CmdletBinding(SupportsShouldProcess)]
param(
    [Parameter()][string]$OutputRoot,
    [Parameter()][string]$FixtureRoot
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$repoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..' '..')).Path
if ([string]::IsNullOrWhiteSpace($OutputRoot)) { $OutputRoot = Join-Path $PSScriptRoot 'fixtures' 'expected' }
if ([string]::IsNullOrWhiteSpace($FixtureRoot)) { $FixtureRoot = Join-Path $PSScriptRoot 'fixtures' }
$outputPath = $PSCmdlet.GetUnresolvedProviderPathFromPSPath($OutputRoot)
$fixturePath = $PSCmdlet.GetUnresolvedProviderPathFromPSPath($FixtureRoot)
$catalogRoot = Join-Path $fixturePath 'catalog'
$manifestRoot = Join-Path $fixturePath 'manifests'
$scenarioRoot = Join-Path $repoRoot 'src' 'manifests' 'catalog' 'scenarios'
$stageModulePath = Join-Path $repoRoot 'src' 'scripts' 'dr-pipeline' 'lib' 'StageProfile.psm1'
$scenarioModulePath = Join-Path $repoRoot 'src' 'scripts' 'dr-pipeline' 'lib' 'ScenarioTemplate.psm1'

Import-Module -Name $stageModulePath
Import-Module -Name $scenarioModulePath

$scenarioIds = [string[]]@(
    'ransomware-response'
    'compliance-audit-drill'
    'scheduled-validation-drill'
    'regional-outage-rehearsal'
    'confidential-workload-recovery'
)
$cellTypes = [string[]]@('validation-twin', 'recovery-twin-ephemeral', 'recovery-twin-persistent', 'forensic', 'analytics')
$stageNames = [string[]]@('protect', 'deploy', 'restore', 'integrity', 'scan', 'functional', 'score', 'respond')
$manifestNames = [string[]]@('empty', 'explicit-entries')
$utf8 = [System.Text.UTF8Encoding]::new($false)

function Write-ExpectationFile {
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)][object]$Document
    )

    if (-not $PSCmdlet.ShouldProcess($Path, 'Write scenario expectation')) { return }
    $json = ConvertTo-Json -InputObject $Document -Depth 100 -Compress
    [System.IO.File]::WriteAllText($Path, $json + "`n", $utf8)
}

$null = New-Item -ItemType Directory -Path $outputPath -Force
foreach ($stale in @(Get-ChildItem -LiteralPath $outputPath -File -Filter '*.json')) {
    if ($stale.Name -like 'scenario.*.json' -or $stale.Name -like 'profile.*.json') {
        if ($PSCmdlet.ShouldProcess($stale.FullName, 'Remove stale scenario expectation')) { Remove-Item -LiteralPath $stale.FullName -Force }
    }
}

$manifests = [ordered]@{}
foreach ($manifestName in $manifestNames) {
    $path = Join-Path $manifestRoot ($manifestName + '.json')
    $manifests[$manifestName] = [System.IO.File]::ReadAllText($path, $utf8) | ConvertFrom-Json -Depth 100 -NoEnumerate
}

foreach ($scenarioId in $scenarioIds) {
    $scenarioText = [System.IO.File]::ReadAllText((Join-Path $scenarioRoot ($scenarioId + '.json')), $utf8)
    $scenario = ConvertFrom-Json -InputObject $scenarioText -Depth 100 -NoEnumerate
    foreach ($cellType in $cellTypes) {
        foreach ($manifestName in $manifestNames) {
            $result = Resolve-Scenario -Scenario $scenario -Manifest $manifests[$manifestName] -CellType $cellType -CatalogRoot $catalogRoot
            $file = Join-Path $outputPath "scenario.$scenarioId.$cellType.$manifestName.json"
            Write-ExpectationFile -Path $file -Document $result -WhatIf:$WhatIfPreference -Confirm:$false
        }
    }
}

foreach ($stageName in $stageNames) {
    foreach ($cellType in $cellTypes) {
        foreach ($manifestName in $manifestNames) {
            $rows = @(Resolve-StageProfile -Manifest $manifests[$manifestName] -CellType $cellType -Stage $stageName -CatalogRoot $catalogRoot)
            $file = Join-Path $outputPath "profile.$stageName.$cellType.$manifestName.json"
            Write-ExpectationFile -Path $file -Document $rows -WhatIf:$WhatIfPreference -Confirm:$false
        }
    }
}
