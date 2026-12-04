#Requires -Version 7.4

<#!
.SYNOPSIS
    Prepares the deterministic fixture drill and invokes the evidence-pack runner.

.DESCRIPTION
    This is a test driver. It writes only under the supplied artifacts directory and
    carries the fixture scenario as data (evidence/work/fixture-scenario.json, which the
    Azure doubles of tests/unit/evidence/EvidencePack.Doubles.ps1 read to decide what
    the export rule, the key vault and the ledger answer). Azure clients and module writers
    are supplied by the Pester mocks of the caller; unmatched calls remain blocked by the
    offline harness. RunnerPath is overridable so the fixture shape can be tested without
    executing product modules.
#>

[CmdletBinding(SupportsShouldProcess)]
param(
    [Parameter(Mandatory)][ValidateNotNullOrEmpty()][string]$ArtifactsDir,
    [ValidateSet('complete', 'export-missing', 'ledger-failure', IgnoreCase = $false)]
    [string]$Scenario = 'complete',
    [string]$RunnerPath = (Join-Path (Split-Path -Parent (Split-Path -Parent $PSScriptRoot)) 'src' 'scripts' 'dr-pipeline' 'Invoke-EvidencePack.ps1'),
    [switch]$Resume
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$repoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..' '..')).Path
Import-Module (Join-Path $repoRoot 'src' 'scripts' 'dr-pipeline' 'lib' 'EvidenceCommon.psm1')

$fixtureRoot = Join-Path $PSScriptRoot 'fixtures' 'fixturedrill'
$manifestPath = Join-Path $fixtureRoot 'manifest.json'
$profilePath = Join-Path $fixtureRoot 'profile.json'
$runSamplePath = Join-Path $PSScriptRoot 'fixtures' 'bundle' 'run.sample.json'
$subscriptionId = '00000000-0000-0000-0000-000000000000'
$runId = 'drill-fixture-pack'
$region = 'westus'
$sourceGroup = 'rg-source-fixture'
$twinGroup = 'rg-twin-fixture'
$workspaceResourceId = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-monitoring-fixture/providers/Microsoft.OperationalInsights/workspaces/law-fixture'

if (-not [System.IO.File]::Exists($manifestPath) -or -not [System.IO.File]::Exists($profilePath) -or -not [System.IO.File]::Exists($runSamplePath)) {
    throw [System.IO.FileNotFoundException]::new('A fixed fixture-drill input is missing.')
}
if (-not [System.IO.File]::Exists($RunnerPath)) { throw [System.IO.FileNotFoundException]::new('The fixture runner path does not exist.') }
$artifactsRoot = $PSCmdlet.GetUnresolvedProviderPathFromPSPath($ArtifactsDir)
if (-not $PSCmdlet.ShouldProcess($artifactsRoot, 'Prepare the offline fixture evidence drill')) { return }

[void][System.IO.Directory]::CreateDirectory($artifactsRoot)
$workDirectory = Get-EvidencePath -Name WorkDirectory -BaseDirectory $artifactsRoot
[void][System.IO.Directory]::CreateDirectory($workDirectory)

$stageOne = [ordered]@{
    stage = 'deploy'
    status = 'Pass'
    runId = $runId
    timestamp = '2026-10-20T10:05:00Z'
    durationMs = 1000
    evidence = 'mock'
    data = [ordered]@{
        twin = [ordered]@{
            vnetId = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-twin-fixture/providers/Microsoft.Network/virtualNetworks/vnet-fixture'
        }
    }
}
$sample = Read-EvidenceJson -Path $runSamplePath
$fixtureRecord = [ordered]@{
    schemaVersion = '1.0'
    runId = $runId
    stage = 'fixture'
    moduleResults = [object[]]$sample['Results']
}
$scenarioState = [ordered]@{
    schemaVersion = '1.0'
    scenario = $Scenario
    exportState = $(if ($Scenario -ceq 'export-missing') { 'missing' } else { 'verified' })
    ledgerState = $(if ($Scenario -ceq 'ledger-failure') { 'failed' } else { 'anchored' })
}

foreach ($entry in @(
        [pscustomobject]@{ Path = (Join-Path $artifactsRoot 'stage-1-result.json'); Value = $stageOne }
        [pscustomobject]@{ Path = (Join-Path $artifactsRoot 'stage-fixture-result.json'); Value = $fixtureRecord }
        [pscustomobject]@{ Path = (Get-EvidencePath -Name EvidenceDirectory -BaseDirectory $artifactsRoot | Join-Path -ChildPath 'work/fixture-scenario.json'); Value = $scenarioState }
    )) {
    $target = [string]$entry.Path
    if ($Resume -and [System.IO.File]::Exists($target)) { continue }
    [void][System.IO.Directory]::CreateDirectory([System.IO.Path]::GetDirectoryName($target))
    [System.IO.File]::WriteAllBytes($target, (ConvertTo-CanonicalJson -InputObject $entry.Value -AsBytes))
}

$argument = @{
    ArtifactsDir = $artifactsRoot
    RunId = $runId
    Manifest = $manifestPath
    SubscriptionId = $subscriptionId
    Region = $region
    SourceCellRg = $sourceGroup
    TwinRg = $twinGroup
    Profile = $profilePath
    CellType = 'validation-twin'
    WorkspaceResourceId = $workspaceResourceId
    Confirm = $false
}
if ($Resume) { $argument['Resume'] = $true }
& $RunnerPath @argument
