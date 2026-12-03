#Requires -Version 7.4

<#
.SYNOPSIS
    Prints the resolved plan for a scenario template.

.DESCRIPTION
    Reads one manifest and resolves a scenario without writing the manifest or reaching Azure. The scenario id
    defaults to spec.scenario.id. A valid result exits zero even when individual rows are not applied.
#>

[CmdletBinding()]
param(
    [Parameter()][string]$Scenario,
    [Parameter(Mandatory)][string]$CellType,
    [Parameter(Mandatory)][string]$ManifestPath,
    [Parameter()][string]$PreflightPath,
    [Parameter()][string[]]$Stage,
    [Parameter()][ValidateSet('Json', 'Table')][string]$Format = 'Json'
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

Import-Module (Join-Path $PSScriptRoot 'lib' 'ScenarioTemplate.psm1')

function New-PlanScenarioInvalid {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
    [CmdletBinding()]
    [OutputType([System.Management.Automation.ErrorRecord])]
    param(
        [Parameter(Mandatory)][string]$Message,
        [AllowNull()][object]$Target = $null
    )

    [System.Management.Automation.ErrorRecord]::new(
        [ScenarioInvalid]::new($Message),
        'ScenarioInvalid',
        [System.Management.Automation.ErrorCategory]::InvalidData,
        $Target)
}

function Get-PlanJson {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Path)

    try {
        [System.IO.File]::ReadAllText($PSCmdlet.GetUnresolvedProviderPathFromPSPath($Path), [System.Text.UTF8Encoding]::new($false, $true)) |
            ConvertFrom-Json -Depth 100 -NoEnumerate -ErrorAction Stop
    }
    catch {
        throw (New-PlanScenarioInvalid -Message "The file '$Path' is not valid JSON or cannot be read." -Target $Path)
    }
}

$manifest = Get-PlanJson -Path $ManifestPath
if ($null -eq $manifest -or $manifest -isnot [System.Management.Automation.PSCustomObject]) {
    throw (New-PlanScenarioInvalid -Message 'The manifest must be a JSON object.' -Target $ManifestPath)
}

$scenarioId = $Scenario
if ([string]::IsNullOrWhiteSpace($scenarioId)) {
    $specProperty = $manifest.PSObject.Properties['spec']
    $scenarioProperty = if ($null -ne $specProperty) { $specProperty.Value.PSObject.Properties['scenario'] } else { $null }
    $idProperty = if ($null -ne $scenarioProperty) { $scenarioProperty.Value.PSObject.Properties['id'] } else { $null }
    if ($null -eq $idProperty -or [string]::IsNullOrWhiteSpace([string]$idProperty.Value)) {
        throw [ScenarioNotFound]::new("Scenario is missing: give -Scenario or set spec.scenario.id in '$ManifestPath'.")
    }
    $scenarioId = [string]$idProperty.Value
}

$scenarioDocument = Get-ScenarioTemplate -Id $scenarioId
$arguments = @{
    Scenario = $scenarioDocument
    Manifest = $manifest
    CellType = $CellType
}
if ($PSBoundParameters.ContainsKey('PreflightPath')) { $arguments['PreflightResults'] = @(Get-PlanJson -Path $PreflightPath) }
if ($PSBoundParameters.ContainsKey('Stage')) { $arguments['Stage'] = $Stage }
$result = Resolve-Scenario @arguments

if ([string]::Equals($Format, 'Json', [System.StringComparison]::Ordinal)) {
    $result | ConvertTo-Json -Depth 100
    exit 0
}

Write-Output "Scenario: $($result.scenario.id) ($($result.scenario.title))"
Write-Output "Cell type: $($result.cellType)"
Write-Output "Applicable: $($result.applicable)"
Write-Output ''
Write-Output 'Diff:'
$result.diff | Select-Object stage, module, change, `
    @{ Name = 'before'; Expression = { $_.before | ConvertTo-Json -Depth 100 -Compress } }, `
    @{ Name = 'after'; Expression = { $_.after | ConvertTo-Json -Depth 100 -Compress } }, `
    reason | Format-Table -AutoSize -Wrap
Write-Output ''
Write-Output 'Plan:'
$result.plan.rows | Format-Table -AutoSize stage, id, willRun, skipReason, mode, required, maturity, estimatedCost
$result.plan.summary | Format-List run, skipped, unverifiedPrerequisites, notApplied, byBillingModel
if (@($result.suggestions).Count -gt 0) {
    Write-Output 'Suggestions:'
    $result.suggestions | Format-Table -AutoSize path, value
}
if (@($result.warnings).Count -gt 0) {
    Write-Output 'Warnings:'
    $result.warnings
}
exit 0
