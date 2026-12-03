#Requires -Version 7.4

[CmdletBinding(SupportsShouldProcess)]
param(
    [Parameter(Mandatory)][pscustomobject]$Context,
    [hashtable]$Options = @{},
    [switch]$Preflight
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$libDir = Join-Path (Split-Path -Parent (Split-Path -Parent $PSScriptRoot)) 'lib'
Import-Module (Join-Path $libDir 'EvidenceCommon.psm1')
Import-Module (Join-Path $libDir 'StageModule.Common.psm1')
Import-Module (Join-Path $libDir 'ScanQuery.psm1')
Import-Module (Join-Path $libDir 'LedgerAnchor.psm1')

function Get-LedgerStageMember {
    [CmdletBinding()]
    param([AllowNull()][object]$InputObject, [Parameter(Mandatory)][string]$Name)

    if ($null -eq $InputObject) { return $null }
    if ($InputObject -is [System.Collections.IDictionary]) {
        if ($InputObject.Contains($Name)) { return $InputObject[$Name] }
        return $null
    }
    $property = $InputObject.PSObject.Properties[$Name]
    if ($null -eq $property) { $null } else { $property.Value }
}

function Get-LedgerStageOption {
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][pscustomobject]$Context,
        [Parameter(Mandatory)][hashtable]$Options
    )

    $problem = $null
    foreach ($name in @($Options.Keys)) {
        if ([string]$name -cnotin @('ledger', 'settleSeconds', 'timeoutSeconds')) {
            $problem = 'The module option is not defined by its descriptor.'
            break
        }
    }

    $optionLedger = Get-LedgerStageMember -InputObject $Options -Name 'ledger'
    $manifest = Get-LedgerStageMember -InputObject $Context -Name 'Manifest'
    $spec = Get-LedgerStageMember -InputObject $manifest -Name 'spec'
    $evidence = Get-LedgerStageMember -InputObject $spec -Name 'evidence'
    $manifestLedger = Get-LedgerStageMember -InputObject $evidence -Name 'ledger'
    $ledger = [ordered]@{}
    foreach ($name in @('name', 'collectionId', 'ledgerUri', 'identityServiceUri', 'ledgerType')) {
        $value = Get-LedgerStageMember -InputObject $optionLedger -Name $name
        if ($null -eq $value -and $name -in @('name', 'collectionId')) { $value = Get-LedgerStageMember -InputObject $manifestLedger -Name $name }
        if ($null -ne $value) { $ledger[$name] = $value }
    }
    foreach ($name in @('name', 'collectionId')) {
        if (-not $ledger.Contains($name) -or $ledger[$name] -isnot [string] -or [string]::IsNullOrWhiteSpace([string]$ledger[$name])) {
            $problem = "The ledger configuration has no $name."
        }
    }

    $settleSeconds = if ($Options.ContainsKey('settleSeconds')) { $Options['settleSeconds'] } else { 120 }
    $timeoutSeconds = if ($Options.ContainsKey('timeoutSeconds')) { $Options['timeoutSeconds'] } else { 120 }
    if ($settleSeconds -isnot [int] -and $settleSeconds -isnot [long]) { $problem = 'settleSeconds is not an integer.' }
    elseif ([long]$settleSeconds -lt 0 -or [long]$settleSeconds -gt 600) { $problem = 'settleSeconds is outside the bound 0 to 600.' }
    if ($timeoutSeconds -isnot [int] -and $timeoutSeconds -isnot [long]) { $problem = 'timeoutSeconds is not an integer.' }
    elseif ([long]$timeoutSeconds -lt 1 -or [long]$timeoutSeconds -gt 600) { $problem = 'timeoutSeconds is outside the bound 1 to 600.' }

    [pscustomobject]@{
        Problem = $problem
        Ledger = $ledger
        SettleSeconds = [int]$settleSeconds
        TimeoutSeconds = [int]$timeoutSeconds
    }
}

function Get-LedgerStageResult {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'It creates a stage-module result in memory.')]
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][datetime]$StartedAt,
        [Parameter(Mandatory)][ValidateSet('complete', 'partial', 'unavailable', 'not-applicable')][string]$State,
        [string]$Reason,
        [object[]]$Finding = @(),
        [string]$ArtifactPath
    )

    $completed = [datetime]::UtcNow
    if ($completed -lt $StartedAt) { $completed = $StartedAt }
    $arguments = @{
        Stage = 'score'
        ModuleId = 'ledger-anchor'
        ModuleVersion = '1.0.0'
        ModuleClass = 'evidence-exporter'
        Maturity = 'ga'
        StartedAt = $StartedAt
        CompletedAt = $completed
        CoverageState = $State
        Finding = $Finding
    }
    if (-not [string]::IsNullOrEmpty($Reason)) { $arguments['Reason'] = $Reason }
    if ($State -ceq 'complete') { $arguments['Scope'] = @{ unit = 'ledger-entry'; total = 1; inspected = 1; skipped = 0; timedOut = 0; failed = 0 } }
    elseif ($State -ceq 'partial') { $arguments['Scope'] = @{ unit = 'ledger-entry'; total = 1; inspected = 0; skipped = 0; timedOut = 0; failed = 1 } }
    if (-not [string]::IsNullOrEmpty($ArtifactPath)) { $arguments['ArtifactPath'] = $ArtifactPath }
    New-StageModuleResult @arguments
}

function Resolve-LedgerStageConfiguration {
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][pscustomobject]$Context,
        [Parameter(Mandatory)][System.Collections.Specialized.OrderedDictionary]$Ledger
    )

    $name = [string]$Ledger['name']
    if ($name -cnotmatch '\A[A-Za-z][A-Za-z0-9-]{1,34}[A-Za-z0-9]\z') {
        return [pscustomobject]@{ Problem = 'The ledger name is not valid.'; Value = $null }
    }
    $value = [ordered]@{}
    foreach ($nameToCopy in @($Ledger.Keys)) { $value[$nameToCopy] = $Ledger[$nameToCopy] }

    $missingProperty = @(@('ledgerUri', 'identityServiceUri', 'ledgerType') | Where-Object {
            -not $value.Contains($_) -or $value[$_] -isnot [string] -or [string]::IsNullOrWhiteSpace([string]$value[$_])
        })
    if ($missingProperty.Count -gt 0) {
        $query = "Resources | where type =~ 'microsoft.confidentialledger/ledgers' | where name == '$name' | project name, ledgerUri=tostring(properties.ledgerUri), identityServiceUri=tostring(properties.identityServiceUri), ledgerType=tostring(properties.ledgerType)"
        try { $answer = Invoke-ScanAzGraph -Context $Context -Query $query }
        catch { return [pscustomobject]@{ Problem = 'The ledger ARM resource could not be read.'; Value = $null } }
        if ($answer.Truncated -or @($answer.Rows).Count -ne 1) {
            return [pscustomobject]@{ Problem = 'The ledger ARM resource is missing or ambiguous.'; Value = $null }
        }
        $row = @($answer.Rows)[0]
        foreach ($property in @('ledgerUri', 'identityServiceUri', 'ledgerType')) {
            if (-not $value.Contains($property) -or [string]::IsNullOrWhiteSpace([string]$value[$property])) {
                $resolved = Get-LedgerStageMember -InputObject $row -Name $property
                if ($null -ne $resolved) { $value[$property] = [string]$resolved }
            }
        }
    }
    foreach ($property in @('ledgerUri', 'identityServiceUri')) {
        if (-not $value.Contains($property) -or $value[$property] -isnot [string]) {
            return [pscustomobject]@{ Problem = "The ledger configuration has no $property."; Value = $null }
        }
        $uri = $null
        if (-not [uri]::TryCreate([string]$value[$property], [System.UriKind]::Absolute, [ref]$uri) -or -not [string]::Equals($uri.Scheme, 'https', [System.StringComparison]::OrdinalIgnoreCase)) {
            return [pscustomobject]@{ Problem = "The ledger $property is not an absolute HTTPS URI."; Value = $null }
        }
        $value[$property] = $uri
    }
    if (-not $value.Contains('ledgerType') -or $value['ledgerType'] -isnot [string]) {
        return [pscustomobject]@{ Problem = 'The ledger configuration has no ledgerType.'; Value = $null }
    }
    [pscustomobject]@{ Problem = $null; Value = $value }
}

$startedAt = [datetime]::UtcNow
$option = Get-LedgerStageOption -Context $Context -Options $Options
$artifactsDir = [string](Get-LedgerStageMember -InputObject $Context -Name 'ArtifactsDir')
$bundleDir = if ([string]::IsNullOrEmpty($artifactsDir)) { $null } else { Get-EvidencePath -Name BundleDirectory -BaseDirectory $artifactsDir }
$planProblem = $option.Problem
if ($null -eq $planProblem -and ([string]::IsNullOrEmpty($bundleDir) -or -not [System.IO.Directory]::Exists($bundleDir))) {
    $planProblem = 'The context has no evidence/bundle directory from the evidence-bundle module.'
}
if ($Preflight) {
    $row = [ordered]@{
        id = 'customer-config'
        ok = ($null -eq $planProblem)
        kind = 'customer-config'
        message = $(if ($null -eq $planProblem) { 'The ledger name, collection and evidence bundle are configured.' } else { $planProblem })
    }
    if ($null -ne $planProblem) { $row['remediation'] = 'Configure spec.evidence.ledger or the ledger-anchor option, and run evidence-bundle before this module.' }
    return [pscustomobject]$row
}
if ($null -ne $planProblem) { return (Get-LedgerStageResult -StartedAt $startedAt -State unavailable -Reason 'customer-config') }
if ($WhatIfPreference) { return (Get-LedgerStageResult -StartedAt $startedAt -State not-applicable -Reason 'whatif') }

$config = Resolve-LedgerStageConfiguration -Context $Context -Ledger $option.Ledger
if ($null -ne $config.Problem) { return (Get-LedgerStageResult -StartedAt $startedAt -State unavailable -Reason 'customer-config') }
$ledger = $config.Value
if ([string]$ledger['ledgerType'] -cne 'Public') {
    $finding = @([ordered]@{ id = 'ledger-not-public'; severity = 'medium'; category = 'configuration'; title = 'The configured ledger is not Public; tag recovery is unavailable.' })
    return (Get-LedgerStageResult -StartedAt $startedAt -State unavailable -Reason 'customer-config' -Finding $finding)
}

$client = $null
try {
    $serviceCertificatePem = Get-LedgerIdentityCertificate -LedgerName ([string]$ledger['name']) -IdentityServiceUri ([uri]$ledger['identityServiceUri'])
    $client = New-LedgerHttpClient -LedgerUri ([uri]$ledger['ledgerUri']) -IdentityCertificatePem $serviceCertificatePem -TimeoutSeconds ([int]$option.TimeoutSeconds)
    $anchor = New-LedgerAnchor -BundleDir $bundleDir -Client $client -CollectionId ([string]$ledger['collectionId']) -ServiceCertificatePem $serviceCertificatePem -SettleSeconds ([int]$option.SettleSeconds) -TimeoutSeconds ([int]$option.TimeoutSeconds) -WhatIf:$WhatIfPreference
}
catch {
    $reason = if ($_.FullyQualifiedErrorId -cin @('LedgerTimeout', 'LedgerReceiptTimeout')) { 'timeout' } elseif ($_.FullyQualifiedErrorId -cin @('LedgerAccessTokenUnavailable')) { 'rbac' } else { 'engine-error' }
    $finding = @([ordered]@{ id = 'ledger-anchor-failed'; severity = 'high'; category = 'integrity'; title = 'The evidence bundle was not anchored in Confidential Ledger.' })
    return (Get-LedgerStageResult -StartedAt $startedAt -State unavailable -Reason $reason -Finding $finding)
}
finally { if ($null -ne $client) { $client.Dispose() } }

$artifactPath = Get-EvidencePath -Name LedgerFile -BaseDirectory (Get-EvidencePath -Name BundleDirectory -BaseDirectory $artifactsDir)
if ([string]$anchor.State -ceq 'anchored') {
    return (Get-LedgerStageResult -StartedAt $startedAt -State complete -ArtifactPath $artifactPath)
}
if ([string]$anchor.State -ceq 'conflict') {
    $finding = @([ordered]@{ id = 'ledger-anchor-conflict'; severity = 'high'; category = 'integrity'; title = 'The drill tag already names an entry for another bundle hash.' })
    return (Get-LedgerStageResult -StartedAt $startedAt -State partial -Reason 'engine-error' -Finding $finding -ArtifactPath $artifactPath)
}
$detail = [string]$anchor.Detail
$failedReason = 'engine-error'
if ($detail -cin @('ledger-unauthorized', 'ledger-forbidden', 'ledger-token-unavailable')) { $failedReason = 'rbac' }
elseif ($detail -cin @('LedgerTimeout', 'LedgerReceiptTimeout')) { $failedReason = 'timeout' }
$failedTitle = 'The evidence bundle remains unanchored after the ledger attempt.'
if ($detail -cmatch '\A[A-Za-z0-9][A-Za-z0-9-]{0,63}\z') { $failedTitle = 'The evidence bundle remains unanchored after the ledger attempt (' + $detail + ').' }
$finding = @([ordered]@{ id = 'ledger-anchor-failed'; severity = 'high'; category = 'integrity'; title = $failedTitle })
Get-LedgerStageResult -StartedAt $startedAt -State unavailable -Reason $failedReason -Finding $finding -ArtifactPath $artifactPath
