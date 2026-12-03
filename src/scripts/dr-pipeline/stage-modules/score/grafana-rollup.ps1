#Requires -Version 7.4

<#
.SYNOPSIS
    Renders the Forge recoverability dashboard for an Azure Monitor workspace.

.DESCRIPTION
    This module is an offline template renderer. It reads the Forge-authored dashboard JSON, inserts a caller-provided workspace resource id,
    validates the JSON and writes it below Options.outputFolder. It never calls Azure or provisions Grafana.

.PARAMETER Context
    The stage context.

.PARAMETER Options
    outputFolder and workspaceResourceId.

.PARAMETER Preflight
    Validates the local configuration and template without writing the dashboard.
#>
[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSReviewUnusedParameter', 'Context')]
[CmdletBinding(SupportsShouldProcess)]
param(
    [Parameter(Mandatory)][pscustomobject]$Context,
    [hashtable]$Options = @{},
    [switch]$Preflight
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

Import-Module (Join-Path $PSScriptRoot '..' '..' 'lib' 'StageModule.Common.psm1')

$script:ModuleId = 'grafana-rollup'
$script:ModuleClass = 'evidence-exporter'
$script:ModuleVersion = '1.0.0'
$script:DashboardFile = 'forge-recoverability.dashboard.json'
$script:DashboardTemplate = Join-Path $PSScriptRoot '..' '..' '..' '..' 'manifests' 'catalog' 'rollups' 'grafana' $script:DashboardFile
$script:MaximumDashboardBytes = 256KB
$script:WorkspaceToken = '${FORGE_WORKSPACE_RESOURCE_ID}'
$script:WorkspacePattern = '\A/subscriptions/[0-9A-Fa-f-]{36}/resourceGroups/[^/?#\r\n]+/providers/Microsoft\.OperationalInsights/workspaces/[^/?#\r\n]+\z'

function Get-GrafanaOption {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][hashtable]$Options,
        [Parameter(Mandatory)][string]$Name
    )

    if ($Options.ContainsKey($Name)) { return $Options[$Name] }
}

function Get-GrafanaConfiguration {
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([Parameter(Mandatory)][hashtable]$Options)

    $allowed = @('outputFolder', 'workspaceResourceId')
    if (@($Options.Keys | Where-Object { $_ -cnotin $allowed }).Count -gt 0) {
        return [pscustomobject]@{ Valid = $false; Reason = 'unknown-option'; OutputFolder = ''; WorkspaceResourceId = '' }
    }
    $outputFolder = Get-GrafanaOption -Options $Options -Name 'outputFolder'
    $workspace = Get-GrafanaOption -Options $Options -Name 'workspaceResourceId'
    if ($outputFolder -isnot [string] -or [string]::IsNullOrWhiteSpace($outputFolder)) {
        return [pscustomobject]@{ Valid = $false; Reason = 'output-folder'; OutputFolder = ''; WorkspaceResourceId = '' }
    }
    if ($workspace -isnot [string] -or $workspace -cnotmatch $script:WorkspacePattern) {
        return [pscustomobject]@{ Valid = $false; Reason = 'workspace-resource-id'; OutputFolder = ''; WorkspaceResourceId = '' }
    }
    if (-not (Test-Path -LiteralPath $script:DashboardTemplate -PathType Leaf)) {
        return [pscustomobject]@{ Valid = $false; Reason = 'dashboard-template'; OutputFolder = ''; WorkspaceResourceId = '' }
    }
    [pscustomobject]@{
        Valid = $true
        Reason = ''
        OutputFolder = [System.IO.Path]::GetFullPath($outputFolder)
        WorkspaceResourceId = $workspace
    }
}

function New-GrafanaResult {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][datetime]$StartedAt,
        [Parameter(Mandatory)][hashtable]$Detail
    )

    $argument = @{
        Stage = 'score'
        ModuleId = $script:ModuleId
        ModuleVersion = $script:ModuleVersion
        ModuleClass = $script:ModuleClass
        Maturity = 'ga'
        StartedAt = $StartedAt
        CompletedAt = [datetime]::UtcNow
        CoverageState = [string]$Detail.State
        Finding = @(Get-GrafanaOption -Options $Detail -Name 'Finding')
    }
    $reason = Get-GrafanaOption -Options $Detail -Name 'Reason'
    $scope = Get-GrafanaOption -Options $Detail -Name 'Scope'
    $artifact = Get-GrafanaOption -Options $Detail -Name 'ArtifactPath'
    if ($null -ne $reason -and $reason.Length -gt 0) { $argument['Reason'] = [string]$reason }
    if ($null -ne $scope) { $argument['Scope'] = $scope }
    if ($null -ne $artifact -and $artifact.Length -gt 0) { $argument['ArtifactPath'] = [string]$artifact }
    New-StageModuleResult @argument
}

$started = [datetime]::UtcNow
$configuration = Get-GrafanaConfiguration -Options $Options
if ($Preflight) {
    $row = [ordered]@{
        id = 'customer-config'
        ok = $configuration.Valid
        kind = 'customer-config'
        message = $(if ($configuration.Valid) { 'The Grafana dashboard template and local output options are valid.' } else { "The Grafana roll-up configuration has a $($configuration.Reason) problem." })
    }
    if (-not $configuration.Valid) { $row['remediation'] = 'Set workspaceResourceId to an Azure Log Analytics workspace resource id and set outputFolder.' }
    [pscustomobject]$row
    return
}
if (-not $configuration.Valid) {
    New-GrafanaResult -StartedAt $started -Detail @{ State = 'unavailable'; Reason = 'customer-config' }
    return
}

try {
    $template = [System.IO.File]::ReadAllText($script:DashboardTemplate, [System.Text.UTF8Encoding]::new($false, $true))
    if (-not $template.Contains($script:WorkspaceToken, [System.StringComparison]::Ordinal)) { throw [System.InvalidOperationException]::new('The dashboard template has no workspace token.') }
    $workspaceJson = [System.Text.Json.JsonEncodedText]::Encode($configuration.WorkspaceResourceId).ToString()
    $rendered = $template.Replace($script:WorkspaceToken, $workspaceJson)
    $renderedBytes = [System.Text.UTF8Encoding]::new($false).GetByteCount($rendered)
    if (-not (Test-Json -Json $rendered -ErrorAction Stop) -or $renderedBytes -ge $script:MaximumDashboardBytes) {
        throw [System.InvalidOperationException]::new('The rendered dashboard is invalid or too large.')
    }
}
catch {
    New-GrafanaResult -StartedAt $started -Detail @{ State = 'unavailable'; Reason = 'engine-error' }
    return
}

$outputPath = Join-Path $configuration.OutputFolder $script:DashboardFile
if (-not $PSCmdlet.ShouldProcess($outputPath, 'Render the Forge recoverability dashboard')) {
    New-GrafanaResult -StartedAt $started -Detail @{ State = 'not-applicable'; Reason = 'whatif' }
    return
}
try {
    $null = [System.IO.Directory]::CreateDirectory($configuration.OutputFolder)
    [System.IO.File]::WriteAllText($outputPath, $rendered, [System.Text.UTF8Encoding]::new($false))
}
catch {
    New-GrafanaResult -StartedAt $started -Detail @{ State = 'unavailable'; Reason = 'engine-error' }
    return
}

$finding = [pscustomobject]@{
    id = 'grafana-dashboard-import'
    severity = 'info'
    category = 'advisory'
    title = 'Import the rendered Forge recoverability dashboard into Grafana.'
    remediation = "Import $outputPath in Grafana's dashboard import page."
}
New-GrafanaResult -StartedAt $started -Detail @{
    State = 'complete'
    Scope = @{ unit = 'dashboard'; total = 1; inspected = 1; skipped = 0; timedOut = 0; failed = 0 }
    Finding = @($finding)
    ArtifactPath = $outputPath
}
