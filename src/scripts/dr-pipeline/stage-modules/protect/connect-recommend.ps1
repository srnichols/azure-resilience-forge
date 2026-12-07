#Requires -Version 7.4

<#
.SYNOPSIS
    The stage module connect-recommend: the Tier A steps to add for a discovery report. An operator tool of the protect stage, never part of a drill.

.DESCRIPTION
    The stage entrypoint takes -Context, -Options and -Preflight. It reads the discovery report from options.reportPath only (a validated path, a file of at most 1 MiB,
    JSON, free of secrets: Read-ConnectRecommendReport; no member of a context carries a report), asks Get-ConnectRecommendation for the plan and returns one native stage-module result (New-StageModuleResult): one finding for each step (category configuration, severity info), one for each optional item and each finding of the recommendation, an
    evidence pointer to the plan (the recommendation as JSON, written under Context.ArtifactsDir), and the coverage of the sections that could be read (partial when the report
    is partial). It makes no Azure call, emits no measurement and no score, and writes nothing outside Context.ArtifactsDir (and nothing under -WhatIf or -Preflight).

    Options:
      reportPath           the full path of the discovery report that connect-discovery wrote
      allowPreviewSources  true to offer the preview items in optional[] (default false)
      preferGateway        true to give the Arc gateway although no endpoint is blocked (default false)

    With no report, with a report that cannot be used and with an option that is not a boolean, -Preflight answers one row customer-config that is not ok, and a run answers
    unavailable(customer-config). A message never holds the path or a word of the report.
#>

[CmdletBinding(SupportsShouldProcess)]
param(
    [Parameter(Mandatory)][pscustomobject]$Context,
    [hashtable]$Options = @{},
    [switch]$Preflight
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$lib = Join-Path $PSScriptRoot '..' '..' 'lib'
Import-Module (Join-Path $lib 'StageModule.Common.psm1')
Import-Module (Join-Path $lib 'ConnectRecommend.psm1')

$ordinal = [System.StringComparison]::Ordinal
# The sections of the report that the rules read (host, arc, connectivity, backup, defender, sources, limits): the scope of the coverage.
$sectionTotal = 7
$artifactFolder = 'connect-recommend'
$artifactFile = 'recommendation.json'

$message = @{
    'not-set'    = 'options.reportPath is not set.'
    'bad-path'   = 'options.reportPath is not a usable path.'
    'not-found'  = 'The report file does not exist.'
    'too-large'  = 'The report file is larger than 1 MiB.'
    'not-json'   = 'The report file is not JSON.'
    'not-object' = 'The report file does not hold a JSON object.'
    'secret'     = 'The report holds a secret-shaped value; remove it and run discovery again.'
    'options'    = 'An option is not valid: allowPreviewSources and preferGateway are booleans.'
}
$remediation = 'Give options.reportPath the full path of the discovery report that connect-discovery wrote (a JSON file of at most 1 MiB with no secret), and give the options true or false.'

# The report and the options, or the closed reason why they cannot be used. Only the typed errors of the reader and of the recommendation are turned into a reason.
function Get-InputState {
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([Parameter(Mandatory)][hashtable]$Option)

    $state = [pscustomobject]@{ Ok = $false; Reason = 'not-set'; Report = $null }
    $found = $false
    $value = $null
    foreach ($key in $Option.Keys) {
        if ([string]::Equals([string]$key, 'reportPath', [System.StringComparison]::Ordinal)) { $found = $true; $value = $Option[$key] }
    }
    if (-not $found -or $null -eq $value) { return $state }
    if ($value -isnot [string]) { $state.Reason = 'bad-path'; return $state }
    try {
        $state.Report = Read-ConnectRecommendReport -Path $value
        $null = Get-ConnectRecommendation -Report @{} -Options $Option
        $state.Ok = $true
        $state.Reason = ''
    }
    catch {
        $id = $_.FullyQualifiedErrorId
        if (-not ([string]::Equals($id, 'ConnectConfigError', [System.StringComparison]::Ordinal) -or [string]::Equals($id, 'ConnectSecretError', [System.StringComparison]::Ordinal))) { throw }
        $reason = $_.Exception.Data['Reason']
        $state.Report = $null
        $state.Reason = if ($reason -is [string]) { $reason } else { 'unreadable' }
    }
    $state
}

if ($Preflight) {
    $row = [ordered]@{ id = 'customer-config'; ok = $false; kind = 'customer-config'; message = 'The discovery report could not be read.' }
    try {
        $inputState = Get-InputState -Option $Options
        if ($inputState.Ok) { $row['ok'] = $true; $row['message'] = 'The discovery report is given and can be read.' }
        elseif ($message.ContainsKey($inputState.Reason)) { $row['message'] = $message[$inputState.Reason] }
    }
    catch { $row['message'] = 'The discovery report could not be read.' }
    if (-not $row['ok']) { $row['remediation'] = $remediation }
    return @([pscustomobject]$row)
}

$started = [datetime]::UtcNow
$common = @{
    Stage         = 'protect'
    ModuleId      = 'connect-recommend'
    ModuleVersion = '1.0.0'
    ModuleClass   = 'operator-tool'
    Maturity      = 'ga'
    Mode          = 'advisory'
    Required      = $false
    StartedAt     = $started
}

$inputState = Get-InputState -Option $Options
if (-not $inputState.Ok) {
    New-StageModuleResult @common -CompletedAt ([datetime]::UtcNow) -CoverageState unavailable -Reason 'customer-config'
    return
}

$recommendation = Get-ConnectRecommendation -Report $inputState.Report -Options $Options

$skipped = 0
foreach ($finding in $recommendation.findings) {
    if ([string]::Equals([string]$finding.id, 'discovery-incomplete', $ordinal)) { $skipped = @($finding.sections).Count }
}
$inspected = $sectionTotal - $skipped
$reportComplete = $false
$coverage = $inputState.Report.PSObject.Properties['coverage']
if ($null -ne $coverage -and $coverage.Value -is [System.Management.Automation.PSCustomObject]) {
    $reportState = $coverage.Value.PSObject.Properties['state']
    if ($null -ne $reportState -and $reportState.Value -is [string] -and [string]::Equals($reportState.Value, 'complete', $ordinal)) { $reportComplete = $true }
}

# The plan is evidence, and a pointer only: the recommendation as JSON under the artifacts folder of the context, a relative path.
$artifactPath = ''
$directory = $Context.PSObject.Properties['ArtifactsDir']
if ($null -ne $directory -and $directory.Value -is [string] -and $directory.Value.Length -gt 0) {
    $folder = [System.IO.Path]::Combine($directory.Value, $artifactFolder)
    $file = [System.IO.Path]::Combine($folder, $artifactFile)
    if ($PSCmdlet.ShouldProcess($file, 'Write the recommendation')) {
        [void][System.IO.Directory]::CreateDirectory($folder)
        $json = (ConvertTo-Json -InputObject $recommendation -Depth 8).Replace("`r`n", "`n") + "`n"
        [System.IO.File]::WriteAllText($file, $json, [System.Text.UTF8Encoding]::new($false))
        $artifactPath = "$artifactFolder/$artifactFile"
    }
}

$findings = [System.Collections.Generic.List[object]]::new()
$item = @(
    @($recommendation.steps | ForEach-Object { @{ Prefix = 'step-'; Place = 'steps'; Item = $_ } })
    @($recommendation.optional | ForEach-Object { @{ Prefix = 'optional-'; Place = 'optional'; Item = $_ } })
)
foreach ($entry in $item) {
    $label = if ([string]::Equals($entry.Prefix, 'step-', $ordinal)) { 'Recommended Tier A step' } else { 'Optional Tier A item' }
    $preview = if ([string]::Equals([string]$entry.Item.maturity, 'preview', $ordinal)) { ' (preview)' } else { '' }
    $row = [ordered]@{
        id          = $entry.Prefix + $entry.Item.id
        severity    = 'info'
        category    = 'configuration'
        title       = "${label}: $($entry.Item.id)$preview"
        remediation = "$($entry.Item.why) Prerequisite: $($entry.Item.prerequisite)"
    }
    if ($artifactPath.Length -gt 0) { $row['evidenceRef'] = "$artifactPath#$($entry.Place)/$($entry.Item.id)" }
    $findings.Add($row)
}
foreach ($finding in $recommendation.findings) {
    $row = [ordered]@{ id = [string]$finding.id; severity = [string]$finding.severity; category = 'configuration'; title = [string]$finding.title; remediation = [string]$finding.remediation }
    if ($artifactPath.Length -gt 0) { $row['evidenceRef'] = "$artifactPath#findings/$($finding.id)" }
    $findings.Add($row)
}

if ($artifactPath.Length -gt 0) { $common['ArtifactPath'] = $artifactPath }
$scope = @{ unit = 'section'; total = $sectionTotal; inspected = $inspected; skipped = $skipped; timedOut = 0; failed = 0 }
$completed = [datetime]::UtcNow
if ($inspected -le 0) {
    New-StageModuleResult @common -CompletedAt $completed -CoverageState unavailable -Reason 'customer-config' -Finding ([object[]]$findings.ToArray())
}
elseif ($reportComplete -and $skipped -eq 0) {
    New-StageModuleResult @common -CompletedAt $completed -CoverageState complete -Scope $scope -Finding ([object[]]$findings.ToArray())
}
else {
    New-StageModuleResult @common -CompletedAt $completed -CoverageState partial -Reason 'customer-config' -Scope $scope -Finding ([object[]]$findings.ToArray())
}
