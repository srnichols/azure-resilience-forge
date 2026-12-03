#Requires -Version 7.4

<#!
.SYNOPSIS
    The Log Analytics evidence-export rule reader and the evidence-export score module.

.DESCRIPTION
    Get-EvidenceExportState verifies that one enabled data export rule targets the expected account and supported tables, then observes records through the selected metrics or blob-list channel. Invoke-EvidenceExport writes the pinned export-state.json hand-off and returns one stage-module result. Reads of ARM and metrics use Invoke-ScanAzRest; blob lists use EvidenceStore only, so this module has no direct blob CLI command.
#>

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

Import-Module (Join-Path $PSScriptRoot 'ScanEngine.Common.psm1')
Import-Module (Join-Path $PSScriptRoot 'EvidenceStore.psm1')
Import-Module (Join-Path $PSScriptRoot 'StageModule.Common.psm1')

$script:ExportDataExportsApiVersion = '2026-03-01'
$script:ExportMetricsApiVersion = '2018-01-01'
$script:ExportObservationChannel = 'blob-list'
$script:ExportContainerNaming = 'unknown'
$script:ExportDefaultRuleName = 'forge-evidence-export'
$script:ExportDefaultTable = [string[]]@('BCDRValidationResult_CL')
# unverified: the documented set. dcr.bicep creates BCDRValidationResult_CL as a DCR-based custom table, which Learn documents as exportable; no export of it was observed live, and the first live read (which saw none) is not the source of this default.
$script:ExportDefaultSupportedTable = [string[]]@($script:ExportDefaultTable)
$script:ExportTableRule = [regex]::new('\A[A-Za-z][A-Za-z0-9]{0,62}_CL\z', [System.Text.RegularExpressions.RegexOptions]::CultureInvariant)
$script:ExportMaxSupportedTable = 32
$script:ExportDefaultLookbackMinutes = 120
$script:ExportStateFileName = 'export-state.json'
$script:ExportArtifactPath = 'evidence/work/export-state.json'
$script:ExportModuleId = 'evidence-export'
$script:ExportModuleVersion = '1.0.0'
$script:ExportStage = 'score'
$script:ExportClass = 'evidence-exporter'
$script:ExportMaturity = 'ga'
$script:ExportReasonMissing = 'export-missing'
$script:ExportReasonCustomer = 'customer-config'
$script:ExportReasonRbac = 'rbac'
$script:ExportReasonTimeout = 'timeout'
$script:ExportReasonEngine = 'engine-error'
$script:ExportReasonWhatIf = 'whatif'
$script:ExportReasonTruncated = 'listing-truncated'
$script:ExportReasonItemLimit = 'item-limit'
$script:ExportTimestampFormat = "yyyy-MM-dd'T'HH:mm:ss'Z'"
$script:ExportInvariant = [System.Globalization.CultureInfo]::InvariantCulture

function Get-ExportMember {
    [CmdletBinding()]
    param([AllowNull()][object]$InputObject, [Parameter(Mandatory)][string]$Name)

    if ($null -eq $InputObject) { return $null }
    if ($InputObject -is [System.Collections.IDictionary]) {
        foreach ($key in $InputObject.Keys) {
            if ([string]::Equals([string]$key, $Name, [System.StringComparison]::OrdinalIgnoreCase)) { return $InputObject[$key] }
        }
        return $null
    }
    $property = $InputObject.PSObject.Properties | Where-Object { [string]::Equals($_.Name, $Name, [System.StringComparison]::OrdinalIgnoreCase) } | Select-Object -First 1
    if ($null -eq $property) { return $null }
    $property.Value
}

function Format-ExportUtc {
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][AllowNull()][object]$Value)

    if ($null -eq $Value) { return $null }
    if ($Value -is [datetimeoffset]) { return $Value.ToUniversalTime().ToString($script:ExportTimestampFormat, $script:ExportInvariant) }
    if ($Value -is [datetime]) { return $Value.ToUniversalTime().ToString($script:ExportTimestampFormat, $script:ExportInvariant) }
    if ($Value -is [string]) {
        $instant = [datetimeoffset]::MinValue
        if ([datetimeoffset]::TryParse($Value, $script:ExportInvariant, [System.Globalization.DateTimeStyles]::AssumeUniversal -bor [System.Globalization.DateTimeStyles]::AdjustToUniversal, [ref]$instant)) {
            return $instant.ToUniversalTime().ToString($script:ExportTimestampFormat, $script:ExportInvariant)
        }
    }
    $null
}

function Get-EvidenceExportNow {
    [CmdletBinding()]
    [OutputType([datetime])]
    param()

    [datetime]::UtcNow
}

function New-ExportState {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'Builds a state object in memory.')]
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][ValidateSet('verified', 'missing', IgnoreCase = $false)][string]$State,
        [Parameter(Mandatory)][datetime]$CheckedAt,
        [Parameter(Mandatory)][ValidateSet('metrics', 'blob-list', 'none', IgnoreCase = $false)][string]$Channel,
        [Parameter(Mandatory)][AllowEmptyCollection()][string[]]$Tables,
        [AllowNull()][string]$ObservedAt,
        [AllowNull()][string]$Reason
    )

    $value = [ordered]@{
        state     = $State
        checkedAt = (Format-ExportUtc -Value $CheckedAt)
        channel   = $Channel
        tables    = [string[]]$Tables
    }
    if (-not [string]::IsNullOrEmpty($ObservedAt)) { $value['observedAt'] = $ObservedAt }
    if (-not [string]::IsNullOrEmpty($Reason)) { $value['reason'] = $Reason }
    [pscustomobject]$value
}

function Get-ExportMetricObservation {
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][pscustomobject]$Context,
        [Parameter(Mandatory)][datetime]$Now,
        [Parameter(Mandatory)][ValidateRange(1, 1440)][int]$LookbackMinutes
    )

    $workspace = [string](Get-ExportMember -InputObject $Context -Name 'WorkspaceResourceId')
    $from = $Now.ToUniversalTime().AddMinutes(-$LookbackMinutes).ToString('o', $script:ExportInvariant)
    $to = $Now.ToUniversalTime().ToString('o', $script:ExportInvariant)
    $timeSpan = [Uri]::EscapeDataString($from + '/' + $to)
    $uri = 'https://management.azure.com{0}/providers/microsoft.insights/metrics?api-version={1}&metricnames=RecordsExported,ExportFailed&aggregation=Total&interval=PT5M&timespan={2}' -f $workspace, $script:ExportMetricsApiVersion, $timeSpan
    $answer = Invoke-ScanAzRest -Context $Context -Method GET -Uri $uri
    $records = 0.0
    $failures = 0.0
    $failureSeen = $false
    $observed = $null
    foreach ($metric in @(Get-ExportMember -InputObject $answer -Name 'value')) {
        $metricName = [string](Get-ExportMember -InputObject (Get-ExportMember -InputObject $metric -Name 'name') -Name 'value')
        $isRecords = [string]::Equals($metricName, 'RecordsExported', [System.StringComparison]::OrdinalIgnoreCase)
        $isFailures = $metricName -iin @('ExportFailed', 'ExportFailures')
        if ($isFailures) { $failureSeen = $true }
        foreach ($series in @(Get-ExportMember -InputObject $metric -Name 'timeseries')) {
            foreach ($point in @(Get-ExportMember -InputObject $series -Name 'data')) {
                $totalRaw = Get-ExportMember -InputObject $point -Name 'total'
                $total = if ($null -eq $totalRaw) { 0.0 } else { [double]$totalRaw }
                if ($isRecords) {
                    $records += $total
                    if ($total -gt 0) {
                        $candidate = Format-ExportUtc -Value (Get-ExportMember -InputObject $point -Name 'timeStamp')
                        if ($null -ne $candidate -and ($null -eq $observed -or [string]::CompareOrdinal($candidate, $observed) -gt 0)) { $observed = $candidate }
                    }
                }
                elseif ($isFailures) { $failures += $total }
            }
        }
    }
    [pscustomobject]@{ Observed = ($records -gt 0 -and $failureSeen -and $failures -eq 0); ObservedAt = $observed }
}

function Get-ExportBlobObservation {
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][string]$Account,
        [Parameter(Mandatory)][datetime]$Now,
        [Parameter(Mandatory)][ValidateRange(1, 1440)][int]$LookbackMinutes
    )

    $oldest = $Now.ToUniversalTime().AddMinutes(-$LookbackMinutes)
    $latest = $null
    $truncated = $false
    $containerAnswer = Get-EvidenceContainerList -Account $Account -Prefix 'am-' -First 250
    if ([bool](Get-ExportMember -InputObject $containerAnswer -Name 'Truncated')) { $truncated = $true }
    foreach ($container in @(Get-ExportMember -InputObject $containerAnswer -Name 'Items')) {
        $containerName = [string](Get-ExportMember -InputObject $container -Name 'Name')
        if (-not $containerName.StartsWith('am-', [System.StringComparison]::OrdinalIgnoreCase)) { continue }
        $blobAnswer = Get-EvidenceBlobList -Account $Account -Container $containerName -First 500
        if ([bool](Get-ExportMember -InputObject $blobAnswer -Name 'Truncated')) { $truncated = $true }
        foreach ($blob in @(Get-ExportMember -InputObject $blobAnswer -Name 'Items')) {
            $modifiedText = [string](Get-ExportMember -InputObject $blob -Name 'LastModified')
            $modified = [datetimeoffset]::MinValue
            if (-not [datetimeoffset]::TryParse($modifiedText, $script:ExportInvariant, [System.Globalization.DateTimeStyles]::AssumeUniversal -bor [System.Globalization.DateTimeStyles]::AdjustToUniversal, [ref]$modified)) { continue }
            if ($modified.UtcDateTime -lt $oldest) { continue }
            if ($null -eq $latest -or $modified -gt $latest) { $latest = $modified }
        }
    }
    # A blob that was seen proves the export whatever else was cut; the absence of one proves nothing when a listing stopped at its limit, because the listing runs from the oldest name and the newest blobs come last.
    [pscustomobject]@{
        Observed   = ($null -ne $latest)
        ObservedAt = $(if ($null -eq $latest) { $null } else { $latest.ToUniversalTime().ToString($script:ExportTimestampFormat, $script:ExportInvariant) })
        Truncated  = $truncated
    }
}

function Get-EvidenceExportState {
    <#!
    .SYNOPSIS
        Returns the pinned export hand-off state without writing a file.

    .DESCRIPTION
        The data export rule must be enabled, target the expected storage account and name only tables in -SupportedTable. The selected observation channel then needs a positive RecordsExported metric with zero failures, or a recent blob below an am- container. Without -SupportedTable the list is the documented BCDRValidationResult_CL (unverified: documented as exportable for a DCR-based custom table, not yet observed live); the first live read observed no supported table and is not the source of that default. An explicit empty list stays fail-closed and missing.
    #>
    [CmdletBinding(PositionalBinding = $false)]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][pscustomobject]$Context,
        [Parameter(Mandatory)][string]$Account,
        [string]$RuleName = 'forge-evidence-export',
        [string[]]$Tables = @('BCDRValidationResult_CL'),
        [ValidateSet('blob-list', 'metrics', IgnoreCase = $false)][string]$Observation,
        [ValidateRange(1, 1440)][int]$LookbackMinutes = 120,
        [AllowEmptyCollection()][string[]]$SupportedTable,
        [datetime]$NowUtc
    )

    $workspace = Get-ExportMember -InputObject $Context -Name 'WorkspaceResourceId'
    if ($workspace -isnot [string] -or [string]::IsNullOrWhiteSpace($workspace)) { throw [System.ArgumentException]::new('The context needs WorkspaceResourceId.', 'Context') }
    $selectedObservation = if ($PSBoundParameters.ContainsKey('Observation')) { $Observation } else { $script:ExportObservationChannel }
    $supported = if ($PSBoundParameters.ContainsKey('SupportedTable')) { [string[]]$SupportedTable } else { [string[]]$script:ExportDefaultSupportedTable }
    $now = if ($PSBoundParameters.ContainsKey('NowUtc')) { $NowUtc.ToUniversalTime() } else { (Get-EvidenceExportNow).ToUniversalTime() }
    $uri = 'https://management.azure.com{0}/dataExports?api-version={1}' -f $workspace, $script:ExportDataExportsApiVersion
    $ruleAnswer = Invoke-ScanAzRest -Context $Context -Method GET -Uri $uri
    $rule = @(Get-ExportMember -InputObject $ruleAnswer -Name 'value' | Where-Object { [string]::Equals([string](Get-ExportMember -InputObject $_ -Name 'name'), $RuleName, [System.StringComparison]::OrdinalIgnoreCase) } | Select-Object -First 1)
    if ($rule.Count -eq 0) { return New-ExportState -State 'missing' -CheckedAt $now -Channel 'none' -Tables $Tables -Reason 'rule-missing' }

    $properties = Get-ExportMember -InputObject $rule[0] -Name 'properties'
    if ((Get-ExportMember -InputObject $properties -Name 'enable') -isnot [bool] -or -not [bool](Get-ExportMember -InputObject $properties -Name 'enable')) {
        return New-ExportState -State 'missing' -CheckedAt $now -Channel 'none' -Tables $Tables -Reason 'rule-disabled'
    }
    $destination = [string](Get-ExportMember -InputObject (Get-ExportMember -InputObject $properties -Name 'destination') -Name 'resourceId')
    if (-not $destination.EndsWith('/storageAccounts/' + $Account, [System.StringComparison]::OrdinalIgnoreCase)) {
        return New-ExportState -State 'missing' -CheckedAt $now -Channel 'none' -Tables $Tables -Reason 'destination-mismatch'
    }
    $configured = [string[]]@(Get-ExportMember -InputObject $properties -Name 'tableNames')
    if (@($configured | Where-Object { $supported -cnotcontains $_ }).Count -gt 0) {
        return New-ExportState -State 'missing' -CheckedAt $now -Channel 'none' -Tables $configured -Reason 'table-not-supported'
    }
    if (@($Tables | Where-Object { $configured -cnotcontains $_ }).Count -gt 0) {
        return New-ExportState -State 'missing' -CheckedAt $now -Channel 'none' -Tables $configured -Reason 'table-missing'
    }

    $observationResult = if ($selectedObservation -ceq 'metrics') {
        Get-ExportMetricObservation -Context $Context -Now $now -LookbackMinutes $LookbackMinutes
    }
    else {
        Get-ExportBlobObservation -Account $Account -Now $now -LookbackMinutes $LookbackMinutes
    }
    if (-not $observationResult.Observed) {
        $notSeen = if ([bool](Get-ExportMember -InputObject $observationResult -Name 'Truncated')) { $script:ExportReasonTruncated } else { 'no export observed' }
        return New-ExportState -State 'missing' -CheckedAt $now -Channel $selectedObservation -Tables $configured -Reason $notSeen
    }
    New-ExportState -State 'verified' -CheckedAt $now -Channel $selectedObservation -Tables $configured -ObservedAt $observationResult.ObservedAt
}

function Test-ExportTableList {
    [CmdletBinding()]
    [OutputType([bool])]
    param([AllowNull()][object]$Value)

    if ($null -eq $Value -or $Value -is [string] -or $Value -isnot [System.Collections.IEnumerable]) { return $false }
    $item = @($Value)
    if ($item.Count -lt 1 -or $item.Count -gt $script:ExportMaxSupportedTable) { return $false }
    $seen = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
    foreach ($table in $item) {
        if ($table -isnot [string] -or -not $script:ExportTableRule.IsMatch($table) -or -not $seen.Add($table)) { return $false }
    }
    $true
}

function Get-ExportOptionPlan {
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([AllowNull()][object]$Context, [Parameter(Mandatory)][hashtable]$Options)

    $problem = $null
    $reason = $null
    $message = 'The options can be used and the context names a workspace and artifacts folder.'
    foreach ($key in $Options.Keys) {
        if ($key -isnot [string] -or $key -cnotin @('account', 'observation', 'lookbackMinutes', 'ruleName', 'supportedTables')) { $problem = 'unknown-option'; break }
    }
    $account = if ($Options.ContainsKey('account')) { $Options['account'] } else { $null }
    $observation = if ($Options.ContainsKey('observation')) { $Options['observation'] } else { $script:ExportObservationChannel }
    $lookback = if ($Options.ContainsKey('lookbackMinutes')) { $Options['lookbackMinutes'] } else { $script:ExportDefaultLookbackMinutes }
    $ruleName = if ($Options.ContainsKey('ruleName')) { $Options['ruleName'] } else { $script:ExportDefaultRuleName }
    $supportedTable = $script:ExportDefaultSupportedTable
    if ($Options.ContainsKey('supportedTables')) { $supportedTable = $Options['supportedTables'] }
    $workspace = Get-ExportMember -InputObject $Context -Name 'WorkspaceResourceId'
    $artifacts = Get-ExportMember -InputObject $Context -Name 'ArtifactsDir'

    if ($null -ne $problem) { $reason = $script:ExportReasonCustomer; $message = 'The options contain a key that evidence-export does not define.' }
    elseif ($account -isnot [string] -or $account -cnotmatch '\A[a-z0-9]{3,24}\z') { $problem = 'account'; $reason = $script:ExportReasonCustomer; $message = 'The options need a storage account name of 3 to 24 lowercase letters and digits.' }
    elseif ($observation -isnot [string] -or $observation -cnotin @('blob-list', 'metrics')) { $problem = 'observation'; $reason = $script:ExportReasonCustomer; $message = 'The observation option must be blob-list or metrics.' }
    elseif ($lookback -isnot [ValueType] -or [double]$lookback -lt 1 -or [double]$lookback -gt 1440 -or [double]$lookback -ne [math]::Floor([double]$lookback)) { $problem = 'lookback'; $reason = $script:ExportReasonCustomer; $message = 'The lookbackMinutes option must be a whole number from 1 to 1440.' }
    elseif ($ruleName -isnot [string] -or $ruleName -cnotmatch '\A[A-Za-z0-9][A-Za-z0-9-]{0,62}\z') { $problem = 'rule-name'; $reason = $script:ExportReasonCustomer; $message = 'The ruleName option has an invalid shape.' }
    elseif (-not (Test-ExportTableList -Value $supportedTable)) { $problem = 'supported-tables'; $reason = $script:ExportReasonCustomer; $message = 'The supportedTables option must list 1 to 32 different Log Analytics custom table names that end in _CL.' }
    elseif ($workspace -isnot [string] -or [string]::IsNullOrWhiteSpace($workspace)) { $problem = 'workspace'; $reason = $script:ExportReasonCustomer; $message = 'The context names no Log Analytics workspace.' }
    elseif ($artifacts -isnot [string] -or [string]::IsNullOrWhiteSpace($artifacts)) { $problem = 'artifacts'; $reason = $script:ExportReasonCustomer; $message = 'The context names no artifacts folder.' }

    [pscustomobject][ordered]@{
        Problem        = $problem
        Reason         = $reason
        Message        = $message
        Account        = $(if ($null -ne $problem) { $null } else { [string]$account })
        Observation    = $(if ($null -ne $problem) { $null } else { [string]$observation })
        LookbackMinutes = $(if ($null -ne $problem) { 0 } else { [int]$lookback })
        RuleName       = $(if ($null -ne $problem) { $null } else { [string]$ruleName })
        SupportedTable = $(if ($null -ne $problem) { [string[]]@() } else { [string[]]@($supportedTable) })
        ArtifactsDir   = $(if ($null -ne $problem) { $null } else { [string]$artifacts })
    }
}

function New-EvidenceExportResult {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'Builds a stage-module result in memory.')]
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][datetime]$Started,
        [Parameter(Mandatory)][ValidateSet('complete', 'partial', 'unavailable', 'not-applicable', IgnoreCase = $false)][string]$CoverageState,
        [string]$Reason,
        [AllowEmptyCollection()][object[]]$Finding = @(),
        [string]$ArtifactPath
    )

    $completed = Get-EvidenceExportNow
    if ($completed -lt $Started) { $completed = $Started }
    $argument = @{
        Stage          = $script:ExportStage
        ModuleId       = $script:ExportModuleId
        ModuleVersion  = $script:ExportModuleVersion
        ModuleClass    = $script:ExportClass
        Maturity       = $script:ExportMaturity
        StartedAt      = $Started
        CompletedAt    = $completed
        CoverageState  = $CoverageState
        Finding        = $Finding
    }
    if (-not [string]::IsNullOrEmpty($Reason)) { $argument['Reason'] = $Reason }
    if ($CoverageState -ceq 'complete') { $argument['Scope'] = @{ unit = 'export'; total = 1; inspected = 1; skipped = 0; timedOut = 0; failed = 0 } }
    # The one observation of the export was started and cut short by a listing limit: nothing was inspected to the end.
    if ($CoverageState -ceq 'partial') { $argument['Scope'] = @{ unit = 'export'; total = 1; inspected = 0; skipped = 1; timedOut = 0; failed = 0 } }
    if (-not [string]::IsNullOrEmpty($ArtifactPath)) { $argument['ArtifactPath'] = $ArtifactPath }
    New-StageModuleResult @argument
}

function Write-EvidenceExportState {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'Writes one hand-off state file only under the stage artifacts directory.')]
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][string]$ArtifactsDir, [Parameter(Mandatory)][pscustomobject]$State)

    $work = Join-Path $ArtifactsDir 'evidence' 'work'
    [void][System.IO.Directory]::CreateDirectory($work)
    $path = Join-Path $work $script:ExportStateFileName
    $json = ConvertTo-Json -InputObject $State -Depth 10 -Compress
    [System.IO.File]::WriteAllText($path, $json, [System.Text.UTF8Encoding]::new($false))
    $path
}

function Invoke-EvidenceExport {
    <#!
    .SYNOPSIS
        Runs the evidence-export score module and writes export-state.json.
    #>
    [CmdletBinding(SupportsShouldProcess, PositionalBinding = $false)]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][pscustomobject]$Context,
        [hashtable]$Options = @{},
        [switch]$Preflight
    )

    $plan = Get-ExportOptionPlan -Context $Context -Options $Options
    if ($Preflight) {
        $row = [ordered]@{ id = $script:ExportReasonCustomer; ok = ($null -eq $plan.Problem); kind = $script:ExportReasonCustomer; message = $plan.Message }
        if ($null -ne $plan.Problem) { $row['remediation'] = 'Supply the evidence account, observation channel, lookback, workspace resource id and artifacts folder declared by the descriptor.' }
        return [pscustomobject]$row
    }

    $started = Get-EvidenceExportNow
    if ($WhatIfPreference) { return New-EvidenceExportResult -Started $started -CoverageState 'not-applicable' -Reason $script:ExportReasonWhatIf }
    if ($null -ne $plan.Reason) { return New-EvidenceExportResult -Started $started -CoverageState 'unavailable' -Reason $plan.Reason }
    $deadline = Get-ExportMember -InputObject $Context -Name 'DeadlineUtc'
    if ($deadline -is [datetime] -and $started.ToUniversalTime() -ge $deadline.ToUniversalTime()) { return New-EvidenceExportResult -Started $started -CoverageState 'unavailable' -Reason $script:ExportReasonTimeout }

    try {
        $state = Get-EvidenceExportState -Context $Context -Account $plan.Account -RuleName $plan.RuleName -Observation $plan.Observation -LookbackMinutes $plan.LookbackMinutes -SupportedTable $plan.SupportedTable -NowUtc $started
    }
    catch {
        $reason = if ($_.Exception -is [ScanDeadlineExceeded]) { $script:ExportReasonTimeout }
        elseif ($_.Exception -is [ScanAzRestFailed] -and $_.Exception.StatusCode -eq 403) { $script:ExportReasonRbac }
        else { $script:ExportReasonEngine }
        return New-EvidenceExportResult -Started $started -CoverageState 'unavailable' -Reason $reason
    }

    $statePath = Join-Path $plan.ArtifactsDir 'evidence' 'work' $script:ExportStateFileName
    if ($PSCmdlet.ShouldProcess($statePath, 'Write evidence export state')) { $null = Write-EvidenceExportState -ArtifactsDir $plan.ArtifactsDir -State $state }
    if ($state.state -ceq 'verified') { return New-EvidenceExportResult -Started $started -CoverageState 'complete' -ArtifactPath $script:ExportArtifactPath }

    if ([string](Get-ExportMember -InputObject $state -Name 'reason') -ceq $script:ExportReasonTruncated) {
        $cut = [ordered]@{
            id          = 'evidence-export-not-verified'
            severity    = 'high'
            category    = 'configuration'
            title       = 'The evidence export was not verified: no export was seen in the part of the storage listing that was read, and the listing stopped at its limit.'
            evidenceRef = $script:ExportArtifactPath
            remediation = 'Remove the old export containers and blobs that are no longer needed, or inspect the account by hand, then run the module again; an export that exists but sits beyond the limit is not proof.'
        }
        return New-EvidenceExportResult -Started $started -CoverageState 'partial' -Reason $script:ExportReasonItemLimit -Finding @($cut) -ArtifactPath $script:ExportArtifactPath
    }

    $finding = [ordered]@{
        id          = 'evidence-export-not-verified'
        severity    = 'high'
        category    = 'configuration'
        title       = 'The evidence export was not verified, so a later report cannot be called signed.'
        evidenceRef = $script:ExportArtifactPath
        remediation = 'Correct the export rule, role or observation path, then wait for a new export to be observed.'
    }
    New-EvidenceExportResult -Started $started -CoverageState 'unavailable' -Reason $script:ExportReasonMissing -Finding @($finding) -ArtifactPath $script:ExportArtifactPath
}

Export-ModuleMember -Function Get-EvidenceExportState, Invoke-EvidenceExport
