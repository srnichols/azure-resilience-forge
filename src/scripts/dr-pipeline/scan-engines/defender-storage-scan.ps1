#Requires -Version 7.4

<#
.SYNOPSIS
    The defender-storage-scan scan module: an on-demand Defender for Storage malware scan of the storage
    accounts that the restore returned.

.DESCRIPTION
    Follows the scan-module-context entrypoint. -Preflight reads the Defender for Storage setting and the latest scan of each account in scope
    and answers rows for the prerequisites defender-plan, rbac and region; it starts nothing. Without -Preflight the script runs the
    scans one after the other and returns one scan result. Azure is reached only through Invoke-ScanAzRest (settings, size, scan
    start, scan reads) and Invoke-ScanLogQuery (the results table). The script writes nothing.

    Scope. Only a restored reference with shape files and kind blob-container or file-share counts. A drill whose shapes hold no
    files shape is not-applicable(no-files-shape); no reference in scope is unavailable(no-restored-refs). The references are grouped by
    storage account (the account is read from the resource id).

    Scans (the api-versions below are the ones that a live read measured).
      - A reference with a container and a prefix that does not end in a slash names one blob (the prefix is the whole blob name). It
        is scanned with the filter properties.filters.blobs{container,blob}, both members Exact, case kept, on the preview api-version.
        A refused filtered start is unavailable(scan-failed): there is never a fallback to an unfiltered scan.
      - Any other reference (no container, a container alone, a prefix that ends in a slash) and every file share is scanned by the
        unfiltered start on the stable api-version, once for the account, after the size of the account (the UsedCapacity metric) was
        checked against options.maxScanGb in decimal gigabytes. Above the cap nothing starts and the result is partial(scan-cap-exceeded);
        a size that is not known (a new account has no metric for hours) starts nothing either: partial(account-size-unknown).
      - A scan that is already running is awaited at options.pollSeconds until the deadline (unavailable(scan-in-progress) after it); a
        409 on the start is waited out the same way. The scan is read through malwareScans/latest, whose scanId is compared with the one
        of the start answer: Completed finishes it, a status that starts with failed, cancel or error is unavailable(scan-failed), any
        other status (Queued, WaitingForCompletion, InProgress) keeps polling until the deadline (timeout).

    Coverage comes from the scan summary alone: scanned = totalBlobsScanned, total = scanned + skipped + failed, inspected = scanned.
    A skipped or failed object is never complete, zero objects is unavailable(no-objects-matched) and a count that is missing is
    unavailable(summary-unreadable). unverified: whether totalBlobsScanned already holds the skipped and the failed objects (both were
    0 in every measured scan). A malicious count above zero is one critical malware finding of the scan and does not change the
    coverage. A file share is not verified (no files part of the summary was measured): it counts as one skipped unit and the result is
    partial(file-share-unverified).

    Per-object results (StorageMalwareScanningResults) are a late, optional channel: the rows arrive 68 to 481 seconds after the scan, and
    the table exists only when the ScanResults diagnostic setting is on. The engine reads it once after the scan, never waits for it,
    and never reads a missing row as a clean object: fewer rows than the summary counts is an information finding (evidence pending),
    and the verdict rests on the summary. A row of a malicious type is a critical finding with the container and the blob as pointer
    (at most options.maxFindings, the rest in one information finding); unverified: the real result type of a malicious blob.

    The module never changes anything: it does not enable the Defender plan, change a setting, cancel a scan or touch a blob. The one
    write toward Azure is the scan start, in Invoke-ScanStartRequest. The main block asks ShouldProcess before the first call, so
    -WhatIf passed to this script gives skipped(what-if) with no call at all (a test runs it); the start asks ShouldProcess again
    before it sends (a pattern test shows that it does).

    Reasons: no-files-shape, no-restored-refs, invalid-restored-ref, invalid-option, defender-plan, rbac, scan-in-progress, scan-failed,
    summary-unreadable, no-objects-matched, timeout, engine-error, scan-cap-exceeded, account-size-unknown, skipped-objects,
    failed-objects, file-share-unverified, what-if.

.PARAMETER Context
    The ScanContext: RestoredRefs, WorkloadShapes, WorkspaceResourceId and DeadlineUtc are read.

.PARAMETER Options
    pollSeconds (1 to 300, default 30), maxFindings (1 to 1000, default 100), maxScanGb (1 to 10000, default 500) and remediation
    (none only). Anything else is ignored; a value out of range is unavailable(invalid-option).

.PARAMETER Preflight
    Answers the prerequisite rows and starts nothing.

.EXAMPLE
    & ./defender-storage-scan.ps1 -Context $context -Options @{ pollSeconds = 30; maxFindings = 100; maxScanGb = 500; remediation = 'none' }
#>

[CmdletBinding(SupportsShouldProcess)]
param(
    [Parameter(Mandatory)][pscustomobject]$Context,
    [hashtable]$Options = @{},
    [switch]$Preflight
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

# A plain import, no -Force: a test that mocks az in the scope of ScanEngine.Common keeps its mock.
$libraryFolder = [System.IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..' 'lib'))
Import-Module (Join-Path $libraryFolder 'ScanEngine.Common.psm1')
Import-Module (Join-Path $libraryFolder 'ScanQuery.psm1')

$script:EngineId = 'defender-storage-scan'
$script:EngineVersion = '1.0.0'
$script:ArmHost = 'https://management.azure.com'
# Each api-version is named once. The stable one serves the settings, the unfiltered start and the reads of malwareScans/latest; the
# preview one only the filtered start (no stable version has the filter); the metrics one the size read. All three are the versions
# that a live read measured.
$script:StableApiVersion = '2025-06-01'
$script:PreviewApiVersion = '2026-01-01-preview'
$script:MetricsApiVersion = '2018-01-01'
$script:ResultsTable = 'StorageMalwareScanningResults'
$script:ResultsTimespan = 'PT6H'
$script:BytesPerCapGb = 1000000000
$script:SettingsAction = 'Microsoft.Security/defenderForStorageSettings/read'
$script:ScanReadAction = 'Microsoft.Security/defenderForStorageSettings/malwareScans/read'
$script:ScanStartAction = 'Microsoft.Security/defenderForStorageSettings/startMalwareScan/action'
$script:MetricsAction = 'Microsoft.Insights/metrics/read'
$script:FailedStatusWord = @('failed', 'cancel', 'error')
$script:CleanResultPattern = '(?i)\A\s*no\s+threats?\s+found\s*\z'
$script:ThreatResultPattern = '(?i)malicious|malware|infected|virus|threat'
$script:ObjectPathPattern = '\A[A-Za-z][A-Za-z0-9+.-]*://[^/?#]+/(?<path>[^?#]*)'
# The patterns that carry (?i) are matched with CultureInvariant too, so that no culture folds a letter into another.
$script:RegexCulture = [System.Text.RegularExpressions.RegexOptions]::CultureInvariant
$script:AccountPattern = '(?i)\A/subscriptions/(?<subscription>[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12})/resourcegroups/(?<group>[A-Za-z0-9._-]{1,90})/providers/microsoft\.storage/storageaccounts/(?<account>[a-z0-9]{3,24})(?:/(?:blobservices/default/containers|fileservices/default/shares)/[A-Za-z0-9$_.-]{1,63})?\z'

function Read-Member {
    [CmdletBinding()]
    param(
        [AllowNull()][object]$InputObject,
        [Parameter(Mandatory)][string]$Name
    )

    if ($null -eq $InputObject) { return $null }
    if ($InputObject -is [System.Collections.IDictionary]) {
        if ($InputObject.Contains($Name)) { return $InputObject[$Name] }
        return $null
    }
    $property = $InputObject.PSObject.Properties[$Name]
    if ($null -eq $property) { return $null }
    $property.Value
}

# A member of an answer of Defender for Storage: at the top level (the form that was measured) or inside a properties wrapper
# (the form of the documentation).
function Get-AnswerField {
    [CmdletBinding()]
    param(
        [AllowNull()][object]$Answer,
        [Parameter(Mandatory)][string]$Name
    )

    $direct = Read-Member -InputObject $Answer -Name $Name
    if ($null -ne $direct) { return $direct }
    Read-Member -InputObject (Read-Member -InputObject $Answer -Name 'properties') -Name $Name
}

function ConvertTo-ObjectCount {
    [CmdletBinding()]
    param([AllowNull()][object]$Value)

    $number = ConvertTo-ScanDouble -Value $Value
    if ($null -eq $number -or $number -lt 0 -or $number -gt 9007199254740991 -or $number -ne [Math]::Floor($number)) { return $null }
    [long]$number
}

function ConvertTo-NonNegativeNumber {
    [CmdletBinding()]
    param([AllowNull()][object]$Value)

    $number = ConvertTo-ScanDouble -Value $Value
    if ($null -eq $number -or $number -lt 0) { return $null }
    $number
}

function Get-ScanOption {
    [CmdletBinding()]
    param([AllowNull()][object]$Option)

    $settings = @{ PollSeconds = 30; MaxFindings = 100; MaxScanGb = 500.0 }
    $whole = @{ pollSeconds = @{ Key = 'PollSeconds'; Minimum = 1; Maximum = 300 }; maxFindings = @{ Key = 'MaxFindings'; Minimum = 1; Maximum = 1000 } }
    foreach ($name in @('pollSeconds', 'maxFindings')) {
        $value = Read-Member -InputObject $Option -Name $name
        if ($null -eq $value) { continue }
        $number = ConvertTo-ScanDouble -Value $value
        $rule = $whole[$name]
        if ($null -eq $number -or $number -ne [Math]::Floor($number) -or $number -lt $rule.Minimum -or $number -gt $rule.Maximum) { return [pscustomobject]@{ Valid = $false; Name = $name } }
        $settings[$rule.Key] = [int]$number
    }
    $cap = Read-Member -InputObject $Option -Name 'maxScanGb'
    if ($null -ne $cap) {
        $number = ConvertTo-ScanDouble -Value $cap
        if ($null -eq $number -or $number -lt 1 -or $number -gt 10000) { return [pscustomobject]@{ Valid = $false; Name = 'maxScanGb' } }
        $settings['MaxScanGb'] = $number
    }
    $remediation = Read-Member -InputObject $Option -Name 'remediation'
    if ($null -ne $remediation -and ($remediation -isnot [string] -or -not [string]::Equals($remediation, 'none', [System.StringComparison]::Ordinal))) {
        return [pscustomobject]@{ Valid = $false; Name = 'remediation' }
    }
    [pscustomobject]@{ Valid = $true; Name = ''; PollSeconds = $settings['PollSeconds']; MaxFindings = $settings['MaxFindings']; MaxScanGb = $settings['MaxScanGb'] }
}

function Get-FailureInfo {
    [CmdletBinding()]
    param([Parameter(Mandatory)][System.Management.Automation.ErrorRecord]$ErrorRecord)

    $exception = $ErrorRecord.Exception
    if ($exception -is [ScanDeadlineExceeded]) { return [pscustomobject]@{ Kind = 'deadline'; Status = $null; Code = '' } }
    if ($exception -isnot [ScanAzRestFailed]) { return [pscustomobject]@{ Kind = 'other'; Status = $null; Code = '' } }
    $status = ConvertTo-ScanDouble -Value $exception.StatusCode
    $code = if ([string]::IsNullOrEmpty($exception.ServiceErrorCode)) { '' } else { [string]$exception.ServiceErrorCode }
    $kind = 'failed'
    if ($null -ne $status) {
        if ($status -eq 403) { $kind = 'forbidden' }
        elseif ($status -eq 404) { $kind = 'not-found' }
        elseif ($status -eq 409) { $kind = 'conflict' }
    }
    [pscustomobject]@{ Kind = $kind; Status = $(if ($null -ne $status) { [int]$status } else { $null }); Code = $code }
}

function Format-HttpStatus {
    [CmdletBinding()]
    param([AllowNull()][object]$Info)

    if ($null -eq $Info -or $null -eq $Info.Status) { return '' }
    ' (HTTP {0})' -f $Info.Status
}

function ConvertTo-AccountIdentity {
    [CmdletBinding()]
    param([AllowNull()][object]$ResourceId)

    if ($ResourceId -isnot [string] -or $ResourceId.Length -gt 400) { return $null }
    $match = [regex]::Match($ResourceId, $script:AccountPattern, $script:RegexCulture)
    if (-not $match.Success) { return $null }
    $name = $match.Groups['account'].Value.ToLowerInvariant()
    [pscustomobject]@{
        Id   = '/subscriptions/{0}/resourceGroups/{1}/providers/Microsoft.Storage/storageAccounts/{2}' -f $match.Groups['subscription'].Value.ToLowerInvariant(), $match.Groups['group'].Value, $name
        Name = $name
    }
}

function Test-FilterText {
    [CmdletBinding()]
    param([AllowNull()][object]$Value)

    $Value -is [string] -and $Value.Length -gt 0 -and $Value.Length -le 1024 -and -not [regex]::IsMatch($Value, '[\x00-\x1F\x7F]')
}

function Resolve-ScanScope {
    [CmdletBinding()]
    param([Parameter(Mandatory)][pscustomobject]$Context)

    $shapes = @(Read-Member -InputObject $Context -Name 'WorkloadShapes' | Where-Object { $_ -is [string] -and $_.Length -gt 0 })
    if ($shapes.Count -gt 0 -and $shapes -cnotcontains 'files') {
        return [pscustomobject]@{ State = 'not-applicable'; Reason = 'no-files-shape'; Account = @(); Invalid = 0 }
    }
    $inScope = @(foreach ($ref in @(Read-Member -InputObject $Context -Name 'RestoredRefs')) {
            if ($null -eq $ref) { continue }
            $kind = Read-Member -InputObject $ref -Name 'kind'
            if ((Read-Member -InputObject $ref -Name 'shape') -ceq 'files' -and $kind -cin @('blob-container', 'file-share')) { $ref }
        })
    if ($inScope.Count -eq 0) {
        return [pscustomobject]@{ State = 'unavailable'; Reason = 'no-restored-refs'; Account = @(); Invalid = 0 }
    }

    # Accounts are told apart without regard to case, as ARM does. A blob name is not: two names that differ in case are two blobs.
    $group = [System.Collections.Generic.Dictionary[string, object]]::new([System.StringComparer]::OrdinalIgnoreCase)
    $invalid = 0
    foreach ($ref in $inScope) {
        $identity = ConvertTo-AccountIdentity -ResourceId (Read-Member -InputObject $ref -Name 'resourceId')
        $container = Read-Member -InputObject $ref -Name 'container'
        $prefix = Read-Member -InputObject $ref -Name 'prefix'
        $textOk = ($null -eq $container -or (Test-FilterText -Value $container)) -and ($null -eq $prefix -or $prefix -is [string])
        if ($null -eq $identity -or -not $textOk) { $invalid++; continue }
        $key = $identity.Id
        if (-not $group.ContainsKey($key)) {
            $group[$key] = @{ Id = $identity.Id; Name = $identity.Name; Filter = [System.Collections.Generic.Dictionary[string, object]]::new([System.StringComparer]::Ordinal); Whole = $false; Share = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase) }
        }
        $entry = $group[$key]
        if ((Read-Member -InputObject $ref -Name 'kind') -ceq 'file-share') {
            $null = $entry.Share.Add([string](Read-Member -InputObject $ref -Name 'resourceId'))
        }
        elseif ((Test-FilterText -Value $container) -and (Test-FilterText -Value $prefix) -and -not $prefix.EndsWith('/', [System.StringComparison]::Ordinal)) {
            $entry.Filter["$container`n$prefix"] = [pscustomobject]@{ Container = $container; Blob = $prefix }
        }
        else {
            $entry.Whole = $true
        }
    }

    $account = [System.Collections.Generic.List[object]]::new()
    foreach ($entry in $group.Values) {
        $filter = [System.Collections.Generic.List[object]]::new(@($entry.Filter.Values))
        $filter.Sort([System.Comparison[object]] { param($left, $right) $order = [string]::CompareOrdinal($left.Container, $right.Container); if ($order -ne 0) { $order } else { [string]::CompareOrdinal($left.Blob, $right.Blob) } })
        $account.Add([pscustomobject]@{ Id = $entry.Id; Name = $entry.Name; Filtered = $filter.ToArray(); Whole = $entry.Whole; ShareCount = $entry.Share.Count })
    }
    $account.Sort([System.Comparison[object]] { param($left, $right) $order = [string]::CompareOrdinal($left.Name, $right.Name); if ($order -ne 0) { $order } else { [string]::CompareOrdinal($left.Id.ToLowerInvariant(), $right.Id.ToLowerInvariant()) } })
    if ($account.Count -eq 0) {
        return [pscustomobject]@{ State = 'unavailable'; Reason = 'invalid-restored-ref'; Account = @(); Invalid = $invalid }
    }
    [pscustomobject]@{ State = 'ready'; Reason = ''; Account = $account.ToArray(); Invalid = $invalid }
}

function Get-DefenderPath {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$AccountId,
        [string]$Suffix = ''
    )

    '{0}{1}/providers/Microsoft.Security/defenderForStorageSettings/current{2}' -f $script:ArmHost, $AccountId, $Suffix
}

function Get-StorageSetting {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][pscustomobject]$Context,
        [Parameter(Mandatory)][string]$AccountId
    )

    Invoke-ScanAzRest -Context $Context -Method GET -Uri ('{0}?api-version={1}' -f (Get-DefenderPath -AccountId $AccountId), $script:StableApiVersion)
}

# 'on', 'off' or 'unknown': the account setting and on-upload malware scanning must both be true. Nothing is assumed on.
function Get-PlanState {
    [CmdletBinding()]
    param([AllowNull()][object]$Settings)

    $enabled = Get-AnswerField -Answer $Settings -Name 'isEnabled'
    $upload = Read-Member -InputObject (Get-AnswerField -Answer $Settings -Name 'malwareScanning') -Name 'onUpload'
    $uploadEnabled = Read-Member -InputObject $upload -Name 'isEnabled'
    if ($enabled -isnot [bool] -or $uploadEnabled -isnot [bool]) { return 'unknown' }
    if ($enabled -and $uploadEnabled) { return 'on' }
    'off'
}

# The latest scan of the account, or $null when it has none (404 ScanNotFound is no earlier scan, not a failure).
function Get-LatestScan {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][pscustomobject]$Context,
        [Parameter(Mandatory)][string]$AccountId
    )

    try {
        Invoke-ScanAzRest -Context $Context -Method GET -Uri ('{0}?api-version={1}' -f (Get-DefenderPath -AccountId $AccountId -Suffix '/malwareScans/latest'), $script:StableApiVersion)
    }
    catch {
        $caught = $_
        $info = Get-FailureInfo -ErrorRecord $caught
        if ($info.Kind -ceq 'not-found' -and [string]::Equals($info.Code, 'ScanNotFound', [System.StringComparison]::Ordinal)) { return $null }
        throw $caught
    }
}

# The size of the account in bytes: the largest hourly average of UsedCapacity over the last 24 hours, or $null when the metric holds no value.
function Get-AccountSize {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][pscustomobject]$Context,
        [Parameter(Mandatory)][string]$AccountId
    )

    $culture = [System.Globalization.CultureInfo]::InvariantCulture
    $now = [datetime]::UtcNow
    $window = '{0}/{1}' -f $now.AddHours(-24).ToString('yyyy-MM-ddTHH:mm:ssZ', $culture), $now.ToString('yyyy-MM-ddTHH:mm:ssZ', $culture)
    $answer = Invoke-ScanAzRest -Context $Context -Method GET -Uri ('{0}{1}/providers/Microsoft.Insights/metrics?api-version={2}' -f $script:ArmHost, $AccountId, $script:MetricsApiVersion) -UriParameter @{ metricnames = 'UsedCapacity'; aggregation = 'Average'; interval = 'PT1H'; timespan = $window }
    $largest = $null
    foreach ($metric in @(Read-Member -InputObject $answer -Name 'value')) {
        foreach ($series in @(Read-Member -InputObject $metric -Name 'timeseries')) {
            foreach ($point in @(Read-Member -InputObject $series -Name 'data')) {
                $average = ConvertTo-NonNegativeNumber -Value (Read-Member -InputObject $point -Name 'average')
                if ($null -ne $average -and ($null -eq $largest -or $average -gt $largest)) { $largest = $average }
            }
        }
    }
    $largest
}

# The one write toward Azure: the start of a scan. It asks ShouldProcess before it sends, a second time: the main block asks first.
function Invoke-ScanStartRequest {
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [Parameter(Mandatory)][pscustomobject]$Context,
        [Parameter(Mandatory)][string]$AccountId,
        [AllowNull()][object]$Filter = $null
    )

    if (-not $PSCmdlet.ShouldProcess($AccountId, 'start an on-demand Defender for Storage malware scan')) { return $null }
    $arguments = @{ Context = $Context; Method = 'POST' }
    $path = Get-DefenderPath -AccountId $AccountId -Suffix '/startMalwareScan'
    if ($null -eq $Filter) {
        $arguments['Uri'] = '{0}?api-version={1}' -f $path, $script:StableApiVersion
    }
    else {
        $arguments['Uri'] = '{0}?api-version={1}' -f $path, $script:PreviewApiVersion
        $arguments['Body'] = [ordered]@{ properties = [ordered]@{ filters = [ordered]@{ blobs = [ordered]@{
                        container = [ordered]@{ value = $Filter.Container; match = 'Exact' }
                        blob      = [ordered]@{ value = $Filter.Blob; match = 'Exact' }
                    } } } }
    }
    Invoke-ScanAzRest @arguments
}

function Wait-ScanPoll {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][datetime]$Deadline,
        [Parameter(Mandatory)][int]$Seconds
    )

    $remaining = [Math]::Floor(($Deadline - [datetime]::UtcNow).TotalMilliseconds)
    $milliseconds = [int][Math]::Min([double]$Seconds * 1000, [Math]::Max(0, $remaining))
    if ($milliseconds -gt 0) { Start-Sleep -Milliseconds $milliseconds }
}

# 'finished' on Completed, 'failed' on a status that starts with failed, cancel or error, 'running' on anything else (Queued,
# WaitingForCompletion, InProgress and what was never seen): an unknown status keeps polling until the deadline, it is never read as done.
function Get-ScanStatusKind {
    [CmdletBinding()]
    param([AllowNull()][object]$Status)

    if ($Status -isnot [string] -or $Status.Length -eq 0) { return 'running' }
    if ([string]::Equals($Status, 'Completed', [System.StringComparison]::OrdinalIgnoreCase)) { return 'finished' }
    foreach ($word in $script:FailedStatusWord) {
        if ($Status.StartsWith($word, [System.StringComparison]::OrdinalIgnoreCase)) { return 'failed' }
    }
    'running'
}

function Get-StatusText {
    [CmdletBinding()]
    param([AllowNull()][object]$Status)

    if ($Status -isnot [string]) { return 'unknown' }
    $text = [regex]::Replace($Status, '[^A-Za-z0-9 _-]', '')
    if ($text.Length -eq 0) { return 'unknown' }
    if ($text.Length -gt 32) { return $text.Substring(0, 32) }
    $text
}

# A malicious count that sits outside blobs.maliciousBlobsCount (a files part, a renamed member) is added, so that none is lost.
function Get-ExtraMaliciousCount {
    [CmdletBinding()]
    param(
        [AllowNull()][object]$Node,
        [Parameter(Mandatory)][AllowEmptyString()][string]$Path,
        [Parameter(Mandatory)][int]$Depth
    )

    if ($null -eq $Node -or $Depth -gt 4 -or $Node -is [string] -or $Node -is [ValueType]) { return 0L }
    $total = 0L
    $pair = if ($Node -is [System.Collections.IDictionary]) { @($Node.Keys | ForEach-Object { [pscustomobject]@{ Name = [string]$_; Value = $Node[$_] } }) } else { @($Node.PSObject.Properties | ForEach-Object { [pscustomobject]@{ Name = $_.Name; Value = $_.Value } }) }
    foreach ($item in $pair) {
        $itemPath = '{0}/{1}' -f $Path, $item.Name
        $count = ConvertTo-ObjectCount -Value $item.Value
        if ($null -ne $count -and [regex]::IsMatch($item.Name, 'malicious', [System.Text.RegularExpressions.RegexOptions]::IgnoreCase -bor $script:RegexCulture)) {
            if (-not [string]::Equals($itemPath, '/blobs/maliciousBlobsCount', [System.StringComparison]::Ordinal)) { $total += $count }
        }
        elseif ($null -eq $count) {
            $total += Get-ExtraMaliciousCount -Node $item.Value -Path $itemPath -Depth ($Depth + 1)
        }
    }
    $total
}

# The counts of a scan answer, or $null when one of the four counts is missing or is not a whole number.
function Get-ScanSummary {
    [CmdletBinding()]
    param([AllowNull()][object]$Answer)

    $summary = Get-AnswerField -Answer $Answer -Name 'scanSummary'
    $blobs = Read-Member -InputObject $summary -Name 'blobs'
    $scanned = ConvertTo-ObjectCount -Value (Read-Member -InputObject $blobs -Name 'totalBlobsScanned')
    $skipped = ConvertTo-ObjectCount -Value (Read-Member -InputObject $blobs -Name 'skippedBlobsCount')
    $failed = ConvertTo-ObjectCount -Value (Read-Member -InputObject $blobs -Name 'failedBlobsCount')
    $malicious = ConvertTo-ObjectCount -Value (Read-Member -InputObject $blobs -Name 'maliciousBlobsCount')
    if ($null -eq $scanned -or $null -eq $skipped -or $null -eq $failed -or $null -eq $malicious) { return $null }
    [pscustomobject]@{
        Scanned   = $scanned
        Skipped   = $skipped
        Failed    = $failed
        Malicious = $malicious + (Get-ExtraMaliciousCount -Node (Get-AnswerField -Answer $Answer -Name 'scanSummary') -Path '' -Depth 0)
        Gb        = ConvertTo-NonNegativeNumber -Value (Read-Member -InputObject $blobs -Name 'scannedBlobsInGB')
        Cost      = ConvertTo-NonNegativeNumber -Value (Read-Member -InputObject $summary -Name 'estimatedScanCostUSD')
    }
}

function Get-FindingSpec {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][ValidateSet('critical', 'info')][string]$Severity,
        [Parameter(Mandatory)][string]$Title,
        [ValidateSet('malware', 'posture')][string]$Category = 'posture',
        [string]$ResourceRef,
        [string]$EvidenceRef,
        [string]$Remediation
    )

    [pscustomobject]@{ Severity = $Severity; Category = $Category; Title = $Title; ResourceRef = $ResourceRef; EvidenceRef = $EvidenceRef; Remediation = $Remediation }
}

# What became of one scan target (the setting of an account, a filtered scan or the unfiltered scan of an account): completed (the
# counts are the summary), skipped (a scan that policy stopped: the cap, an unknown size) or failed (anything else).
function Get-TargetOutcome {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][ValidateSet('completed', 'skipped', 'failed')][string]$Kind,
        [string]$Reason = '',
        [Parameter(Mandatory)][AllowEmptyString()][string]$AccountId,
        [object[]]$Finding = @()
    )

    [pscustomobject]@{
        Kind      = $Kind
        Reason    = $Reason
        AccountId = $AccountId
        Finding   = [System.Collections.Generic.List[object]]::new($Finding)
        Scanned   = 0L
        Skipped   = 0L
        Failed    = 0L
        Malicious = 0L
        ScanId    = ''
        Gb        = $null
        Cost      = $null
        Filtered  = $false
        QueryId   = ''
    }
}

function Get-DeniedOutcome {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$AccountId,
        [Parameter(Mandatory)][string]$Action
    )

    $title = 'Access was denied: the scan runner lacks the action {0}' -f $Action
    Get-TargetOutcome -Kind failed -Reason 'rbac' -AccountId $AccountId -Finding @(
        Get-FindingSpec -Severity info -Title $title -ResourceRef $AccountId -Remediation 'Grant the custom role Forge Scan Runner - Storage Malware and Reader on the twin resource group (scripts/Grant-ForgeScanRbac.ps1).'
    )
}

function Get-KqlLiteral {
    [CmdletBinding()]
    param([AllowNull()][string]$Value)

    if ([string]::IsNullOrEmpty($Value) -or $Value.Length -gt 128 -or [regex]::IsMatch($Value, '[\x00-\x1F\x7F]')) { return $null }
    $Value.Replace('\', '\\').Replace("'", "\'")
}

function Get-ObjectPath {
    [CmdletBinding()]
    param([AllowNull()][object]$Uri)

    if ($Uri -isnot [string]) { return '' }
    $match = [regex]::Match($Uri, $script:ObjectPathPattern)
    if ($match.Success) { return $match.Groups['path'].Value }
    ''
}

# The per-object results of one scan from StorageMalwareScanningResults. Read once, never waited for: the rows arrive minutes after the
# scan, so fewer rows than the summary counts is evidence that is pending, never a clean object. Returns the findings and the query id.
function Get-ResultEvidence {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][pscustomobject]$Context,
        [Parameter(Mandatory)][string]$AccountId,
        [Parameter(Mandatory)][string]$ScanId,
        [Parameter(Mandatory)][long]$Scanned,
        [Parameter(Mandatory)][int]$MaxFindings
    )

    $finding = [System.Collections.Generic.List[object]]::new()
    $unreadable = Get-FindingSpec -Severity info -Title 'The per-object results could not be read; the verdict rests on the scan summary' -ResourceRef $AccountId
    $workspace = Read-Member -InputObject $Context -Name 'WorkspaceResourceId'
    if ($workspace -isnot [string] -or $workspace.Length -eq 0) {
        $finding.Add((Get-FindingSpec -Severity info -Title 'Per-object results were not read: the context holds no Log Analytics workspace' -ResourceRef $AccountId))
        return [pscustomobject]@{ Finding = $finding.ToArray(); QueryId = '' }
    }
    $literal = Get-KqlLiteral -Value $ScanId
    if ($null -eq $literal) {
        $finding.Add($unreadable)
        return [pscustomobject]@{ Finding = $finding.ToArray(); QueryId = '' }
    }
    $clean = "ScanResultType !in~ ('No threats found', 'No Threat Found')"
    $countQuery = "$script:ResultsTable | where AggregatedScanId == '$literal' | summarize Rows = count(), NotClean = countif($clean)"
    try {
        $counted = Invoke-ScanLogQuery -Context $Context -Query $countQuery -Timespan $script:ResultsTimespan -TableName $script:ResultsTable
    }
    catch {
        $caught = $_
        if ([string]::Equals($caught.FullyQualifiedErrorId, 'TableNotFound', [System.StringComparison]::Ordinal)) {
            $finding.Add((Get-FindingSpec -Severity info -Title 'The results table is not configured: the ScanResults diagnostic setting is off, so per-object results are not available' -ResourceRef $AccountId))
        }
        else {
            $finding.Add($unreadable)
        }
        return [pscustomobject]@{ Finding = $finding.ToArray(); QueryId = '' }
    }
    $row = @($counted.Rows)
    $rows = if ($row.Count -gt 0) { ConvertTo-ObjectCount -Value (Read-Member -InputObject $row[0] -Name 'Rows') } else { $null }
    $notClean = if ($row.Count -gt 0) { ConvertTo-ObjectCount -Value (Read-Member -InputObject $row[0] -Name 'NotClean') } else { $null }
    if ($null -eq $rows -or $null -eq $notClean) {
        $finding.Add($unreadable)
        return [pscustomobject]@{ Finding = $finding.ToArray(); QueryId = '' }
    }
    $queryId = '{0}:{1}' -f $script:ResultsTable, $ScanId
    if ($rows -lt $Scanned) {
        $finding.Add((Get-FindingSpec -Severity info -Title ('Evidence pending: {0} of {1} per-object results are readable yet; the counts come from the scan summary' -f $rows, $Scanned) -ResourceRef $AccountId))
    }
    if ($notClean -gt 0) {
        $listQuery = "$script:ResultsTable | where AggregatedScanId == '$literal' and $clean | project ScanResultType, ScannedObjectUri | take $($MaxFindings + 1)"
        try {
            $listed = Invoke-ScanLogQuery -Context $Context -Query $listQuery -Timespan $script:ResultsTimespan -TableName $script:ResultsTable
        }
        catch {
            $finding.Add($unreadable)
            return [pscustomobject]@{ Finding = $finding.ToArray(); QueryId = $queryId }
        }
        $threat = 0
        $other = 0
        foreach ($item in @($listed.Rows)) {
            $type = [string](Read-Member -InputObject $item -Name 'ScanResultType')
            if ([regex]::IsMatch($type, $script:CleanResultPattern, $script:RegexCulture)) { continue }
            if (-not [regex]::IsMatch($type, $script:ThreatResultPattern, $script:RegexCulture)) { $other++; continue }
            $threat++
            if ($threat -le $MaxFindings) {
                $path = Get-ObjectPath -Uri (Read-Member -InputObject $item -Name 'ScannedObjectUri')
                $reference = if ($path.Length -gt 0) { $path } else { $AccountId }
                $finding.Add((Get-FindingSpec -Severity critical -Category malware -Title 'Malicious object reported by the Defender for Storage scan' -ResourceRef $reference -EvidenceRef ('{0}/{1}' -f $script:ResultsTable, $ScanId)))
            }
        }
        if ($threat -gt $MaxFindings) {
            $finding.Add((Get-FindingSpec -Severity info -Title ('More threat results exist than the limit of {0} findings; the scan summary counts them' -f $MaxFindings) -ResourceRef $AccountId))
        }
        if ($other -gt 0) {
            $finding.Add((Get-FindingSpec -Severity info -Title ('{0} object(s) have a scan result that is neither clean nor a threat' -f $other) -ResourceRef $AccountId))
        }
    }
    [pscustomobject]@{ Finding = $finding.ToArray(); QueryId = $queryId }
}

function Get-TimeoutOutcome {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$AccountId,
        [string]$Detail = ''
    )

    $title = if ($Detail.Length -gt 0) { 'Scan did not finish before the deadline ({0})' -f $Detail } else { 'Scan did not finish before the deadline' }
    Get-TargetOutcome -Kind failed -Reason 'timeout' -AccountId $AccountId -Finding @(Get-FindingSpec -Severity info -Title $title -ResourceRef $AccountId)
}

function Get-InProgressOutcome {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$AccountId)

    Get-TargetOutcome -Kind failed -Reason 'scan-in-progress' -AccountId $AccountId -Finding @(
        Get-FindingSpec -Severity info -Title 'Scan not started: another scan was still running when the deadline passed' -ResourceRef $AccountId
    )
}

function Get-ScanFailedOutcome {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$AccountId,
        [Parameter(Mandatory)][string]$Title
    )

    Get-TargetOutcome -Kind failed -Reason 'scan-failed' -AccountId $AccountId -Finding @(Get-FindingSpec -Severity info -Title $Title -ResourceRef $AccountId)
}

# One scan target: the size check (unfiltered only), the wait for a running scan, the start, the polling and the summary.
function Invoke-TargetScan {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][pscustomobject]$Context,
        [Parameter(Mandatory)][string]$AccountId,
        [AllowNull()][object]$Filter,
        [Parameter(Mandatory)][pscustomobject]$Option,
        [Parameter(Mandatory)][datetime]$Deadline
    )

    if ($null -eq $Filter) {
        try {
            $size = Get-AccountSize -Context $Context -AccountId $AccountId
        }
        catch {
            $caught = $_
            $info = Get-FailureInfo -ErrorRecord $caught
            if ($info.Kind -ceq 'other') { throw $caught }
            if ($info.Kind -ceq 'deadline') { return (Get-TimeoutOutcome -AccountId $AccountId) }
            if ($info.Kind -ceq 'forbidden') { return (Get-DeniedOutcome -AccountId $AccountId -Action $script:MetricsAction) }
            $size = $null
        }
        if ($null -eq $size) {
            return (Get-TargetOutcome -Kind skipped -Reason 'account-size-unknown' -AccountId $AccountId -Finding @(
                    Get-FindingSpec -Severity info -Title 'Scan not started: the size of the storage account is unknown (the UsedCapacity metric holds no value yet)' -ResourceRef $AccountId
                ))
        }
        if ($size -gt ($Option.MaxScanGb * $script:BytesPerCapGb)) {
            $culture = [System.Globalization.CultureInfo]::InvariantCulture
            $title = 'Scan not started: the storage account is larger than the scan cap ({0} GB of {1} GB)' -f ($size / $script:BytesPerCapGb).ToString('0.0', $culture), $Option.MaxScanGb.ToString('0.#', $culture)
            return (Get-TargetOutcome -Kind skipped -Reason 'scan-cap-exceeded' -AccountId $AccountId -Finding @(Get-FindingSpec -Severity info -Title $title -ResourceRef $AccountId))
        }
    }

    # A scan that is already running is awaited; ours starts after it.
    $waiting = $false
    while ($true) {
        if ([datetime]::UtcNow -ge $Deadline) { return $(if ($waiting) { Get-InProgressOutcome -AccountId $AccountId } else { Get-TimeoutOutcome -AccountId $AccountId }) }
        try {
            $previous = Get-LatestScan -Context $Context -AccountId $AccountId
        }
        catch {
            $caught = $_
            $info = Get-FailureInfo -ErrorRecord $caught
            if ($info.Kind -ceq 'other') { throw $caught }
            if ($info.Kind -ceq 'deadline') { continue }
            if ($info.Kind -ceq 'forbidden') { return (Get-DeniedOutcome -AccountId $AccountId -Action $script:ScanReadAction) }
            return (Get-ScanFailedOutcome -AccountId $AccountId -Title ('The scan state could not be read{0}' -f (Format-HttpStatus -Info $info)))
        }
        if ($null -eq $previous -or (Get-ScanStatusKind -Status (Get-AnswerField -Answer $previous -Name 'scanStatus')) -cne 'running') { break }
        $waiting = $true
        Wait-ScanPoll -Deadline $Deadline -Seconds $Option.PollSeconds
    }

    $scanId = ''
    $conflicted = $false
    while ($scanId.Length -eq 0) {
        if ([datetime]::UtcNow -ge $Deadline) { return $(if ($conflicted) { Get-InProgressOutcome -AccountId $AccountId } else { Get-TimeoutOutcome -AccountId $AccountId }) }
        try {
            $started = Invoke-ScanStartRequest -Context $Context -AccountId $AccountId -Filter $Filter
        }
        catch {
            $caught = $_
            $info = Get-FailureInfo -ErrorRecord $caught
            if ($info.Kind -ceq 'other') { throw $caught }
            if ($info.Kind -ceq 'deadline') { continue }
            if ($info.Kind -ceq 'forbidden') { return (Get-DeniedOutcome -AccountId $AccountId -Action $script:ScanStartAction) }
            if ($info.Kind -cne 'conflict') {
                return (Get-ScanFailedOutcome -AccountId $AccountId -Title ('The scan start was refused or failed{0}' -f (Format-HttpStatus -Info $info)))
            }
            # A scan began between the read and the start: wait as for any running scan, then start again.
            $conflicted = $true
            Wait-ScanPoll -Deadline $Deadline -Seconds $Option.PollSeconds
            continue
        }
        $startedId = Get-AnswerField -Answer $started -Name 'scanId'
        if ($startedId -isnot [string] -or $startedId.Length -eq 0) {
            return (Get-ScanFailedOutcome -AccountId $AccountId -Title 'The scan start was refused or failed: its answer holds no scan id')
        }
        $scanId = $startedId
    }

    $seen = $null
    $answer = $null
    $finished = $false
    while (-not $finished) {
        if ([datetime]::UtcNow -ge $Deadline) {
            $detail = ''
            $partial = Get-ScanSummary -Answer $seen
            if ($null -ne $partial) { $detail = 'scanned so far: {0}, not final' -f $partial.Scanned }
            return (Get-TimeoutOutcome -AccountId $AccountId -Detail $detail)
        }
        try {
            $answer = Get-LatestScan -Context $Context -AccountId $AccountId
        }
        catch {
            $caught = $_
            $info = Get-FailureInfo -ErrorRecord $caught
            if ($info.Kind -ceq 'other') { throw $caught }
            if ($info.Kind -ceq 'deadline') { continue }
            if ($info.Kind -ceq 'forbidden') { return (Get-DeniedOutcome -AccountId $AccountId -Action $script:ScanReadAction) }
            return (Get-ScanFailedOutcome -AccountId $AccountId -Title ('The scan state could not be read{0}' -f (Format-HttpStatus -Info $info)))
        }
        $answerId = Get-AnswerField -Answer $answer -Name 'scanId'
        if ($answerId -is [string] -and [string]::Equals($answerId, $scanId, [System.StringComparison]::Ordinal)) {
            $status = Get-AnswerField -Answer $answer -Name 'scanStatus'
            $kind = Get-ScanStatusKind -Status $status
            if ($kind -ceq 'failed') {
                return (Get-ScanFailedOutcome -AccountId $AccountId -Title ('Defender for Storage reported the scan as {0}' -f (Get-StatusText -Status $status)))
            }
            if ($kind -ceq 'finished') { $finished = $true; continue }
            $seen = $answer
        }
        Wait-ScanPoll -Deadline $Deadline -Seconds $Option.PollSeconds
    }

    $summary = Get-ScanSummary -Answer $answer
    if ($null -eq $summary) {
        return (Get-TargetOutcome -Kind failed -Reason 'summary-unreadable' -AccountId $AccountId -Finding @(
                Get-FindingSpec -Severity info -Title 'The scan summary could not be read: a count is missing or is not a whole number' -ResourceRef $AccountId
            ))
    }
    $empty = ($summary.Scanned + $summary.Skipped + $summary.Failed) -eq 0
    $outcome = Get-TargetOutcome -Kind $(if ($empty) { 'failed' } else { 'completed' }) -Reason $(if ($empty) { 'no-objects-matched' } else { '' }) -AccountId $AccountId
    $outcome.ScanId = $scanId
    $outcome.Malicious = $summary.Malicious
    $outcome.Filtered = $null -ne $Filter
    if ($empty) {
        $outcome.Finding.Add((Get-FindingSpec -Severity info -Title 'No objects matched the scan scope' -ResourceRef $AccountId))
        return $outcome
    }
    $outcome.Scanned = $summary.Scanned
    $outcome.Skipped = $summary.Skipped
    $outcome.Failed = $summary.Failed
    $outcome.Gb = $summary.Gb
    $outcome.Cost = $summary.Cost
    if ($null -eq $Filter) {
        $outcome.Finding.Add((Get-FindingSpec -Severity info -Title 'Scan covered the whole storage account, not only the restored reference' -ResourceRef $AccountId))
    }
    if ($summary.Skipped -gt 0 -or $summary.Failed -gt 0) {
        $outcome.Finding.Add((Get-FindingSpec -Severity info -Title ('{0} object(s) were skipped and {1} failed in the scan (counts from the scan summary)' -f $summary.Skipped, $summary.Failed) -ResourceRef $AccountId))
    }
    $evidence = Get-ResultEvidence -Context $Context -AccountId $AccountId -ScanId $scanId -Scanned $summary.Scanned -MaxFindings $Option.MaxFindings
    foreach ($item in $evidence.Finding) { $outcome.Finding.Add($item) }
    $outcome.QueryId = $evidence.QueryId
    $outcome
}

function Invoke-AccountScan {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][pscustomobject]$Context,
        [Parameter(Mandatory)][pscustomobject]$Account,
        [Parameter(Mandatory)][pscustomobject]$Option,
        [Parameter(Mandatory)][datetime]$Deadline
    )

    try {
        $settings = Get-StorageSetting -Context $Context -AccountId $Account.Id
    }
    catch {
        $caught = $_
        $info = Get-FailureInfo -ErrorRecord $caught
        if ($info.Kind -ceq 'other') { throw $caught }
        if ($info.Kind -ceq 'deadline') { return @(Get-TimeoutOutcome -AccountId $Account.Id) }
        if ($info.Kind -ceq 'forbidden') { return @(Get-DeniedOutcome -AccountId $Account.Id -Action $script:SettingsAction) }
        return @(Get-TargetOutcome -Kind failed -Reason 'defender-plan' -AccountId $Account.Id -Finding @(
                Get-FindingSpec -Severity info -Title ('The Defender for Storage setting could not be read{0}' -f (Format-HttpStatus -Info $info)) -ResourceRef $Account.Id
            ))
    }
    $plan = Get-PlanState -Settings $settings
    if ($plan -cne 'on') {
        $title = if ($plan -ceq 'off') { 'Defender for Storage malware scanning is off for the storage account' } else { 'The Defender for Storage setting could not be read: it holds no switch for the plan' }
        return @(Get-TargetOutcome -Kind failed -Reason 'defender-plan' -AccountId $Account.Id -Finding @(
                Get-FindingSpec -Severity info -Title $title -ResourceRef $Account.Id -Remediation 'An operator enables Microsoft Defender for Storage with on-upload malware scanning on this storage account; Forge never changes the setting.'
            ))
    }

    $outcome = [System.Collections.Generic.List[object]]::new()
    foreach ($filter in $Account.Filtered) {
        $outcome.Add((Invoke-TargetScan -Context $Context -AccountId $Account.Id -Filter $filter -Option $Option -Deadline $Deadline))
    }
    if ($Account.Whole -or $Account.ShareCount -gt 0) {
        $outcome.Add((Invoke-TargetScan -Context $Context -AccountId $Account.Id -Filter $null -Option $Option -Deadline $Deadline))
    }
    $outcome.ToArray()
}

# The specs of the findings as scan-result findings, with ids in the order of the list.
function ConvertTo-FindingObject {
    [CmdletBinding()]
    param([AllowEmptyCollection()][object[]]$Spec = @())

    $number = 0
    foreach ($item in $Spec) {
        $number++
        $arguments = @{ Id = ('dss-{0:000}' -f $number); Severity = $item.Severity; Category = $item.Category; Title = $item.Title }
        if (-not [string]::IsNullOrEmpty($item.ResourceRef)) { $arguments['ResourceRef'] = $item.ResourceRef }
        if (-not [string]::IsNullOrEmpty($item.EvidenceRef)) { $arguments['EvidenceRef'] = $item.EvidenceRef }
        if (-not [string]::IsNullOrEmpty($item.Remediation)) { $arguments['Remediation'] = $item.Remediation }
        New-ScanFinding @arguments
    }
}

# The scan result of the run: the counts of the finished scans, one unit for every target that did not finish, and the state that follows.
function ConvertTo-EngineResult {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][object[]]$Outcome,
        [Parameter(Mandatory)][int]$ShareCount,
        [Parameter(Mandatory)][datetime]$StartedAt
    )

    $scanned = 0L
    $skipped = [long]$ShareCount
    $failed = 0L
    $summarySkipped = 0L
    $summaryFailed = 0L
    $completed = 0
    $gb = $null
    $cost = $null
    $filteredScans = 0
    $finding = [System.Collections.Generic.List[object]]::new()
    $queryId = [System.Collections.Generic.List[string]]::new()
    foreach ($item in $Outcome) {
        if ($item.Malicious -gt 0) {
            $finding.Add((Get-FindingSpec -Severity critical -Category malware -Title ('{0} malicious blob(s) reported by the Defender for Storage scan' -f $item.Malicious) -ResourceRef $item.AccountId -EvidenceRef ('malwareScans/{0}' -f $item.ScanId)))
        }
        foreach ($spec in $item.Finding) { $finding.Add($spec) }
        if ($item.QueryId.Length -gt 0) { $queryId.Add($item.QueryId) }
        if ($item.Filtered) { $filteredScans++ }
        if ($item.Kind -ceq 'completed') {
            $completed++
            $scanned += $item.Scanned
            $skipped += $item.Skipped
            $failed += $item.Failed
            $summarySkipped += $item.Skipped
            $summaryFailed += $item.Failed
            if ($null -ne $item.Gb) { $gb = [double]$gb + $item.Gb }
            if ($null -ne $item.Cost) { $cost = [double]$cost + $item.Cost }
        }
        elseif ($item.Kind -ceq 'skipped') { $skipped++ }
        else { $failed++ }
    }
    if ($ShareCount -gt 0) {
        $finding.Add((Get-FindingSpec -Severity info -Title ('{0} file share reference(s) are not verified: no files part of a scan summary was measured, so a share counts as one skipped unit' -f $ShareCount)))
    }

    $notCompleted = @($Outcome | Where-Object { $_.Kind -cne 'completed' })
    $state = 'complete'
    $reason = ''
    if ($completed -eq 0) {
        $reason = $notCompleted[0].Reason
        $state = if (@($notCompleted | Where-Object { $_.Kind -cne 'skipped' }).Count -eq 0) { 'partial' } else { 'unavailable' }
    }
    elseif ($notCompleted.Count -gt 0) { $state = 'partial'; $reason = $notCompleted[0].Reason }
    elseif ($summarySkipped -gt 0) { $state = 'partial'; $reason = 'skipped-objects' }
    elseif ($summaryFailed -gt 0) { $state = 'partial'; $reason = 'failed-objects' }
    elseif ($ShareCount -gt 0) { $state = 'partial'; $reason = 'file-share-unverified' }

    $source = @('defender-for-storage-api-' + $script:StableApiVersion)
    if ($filteredScans -gt 0) { $source += 'defender-for-storage-api-' + $script:PreviewApiVersion }
    $builder = @{
        EngineId      = $script:EngineId
        EngineVersion = $script:EngineVersion
        Source        = $source
        StartedAt     = $StartedAt
        CompletedAt   = [datetime]::UtcNow
        CoverageState = $state
        Finding       = @(ConvertTo-FindingObject -Spec $finding.ToArray())
    }
    if ($state -cne 'complete') { $builder['Reason'] = $reason }
    if ($state -ceq 'complete' -or $state -ceq 'partial') {
        $builder['Scope'] = @{ unit = 'objects'; total = $scanned + $skipped + $failed; inspected = $scanned; skipped = $skipped; timedOut = 0; failed = $failed }
    }
    if ($queryId.Count -gt 0) { $builder['QueryId'] = $queryId.ToArray() }
    if ($null -ne $cost) { $builder['EstimatedUsd'] = $cost }
    if ($null -ne $gb) { $builder['MeteredUnits'] = $gb; $builder['CostUnit'] = 'GB scanned' }
    New-ScanEngineResult @builder
}

function Get-PreflightRowObject {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Id,
        [Parameter(Mandatory)][bool]$Ok,
        [Parameter(Mandatory)][string]$Message,
        [string]$Kind = '',
        [string]$Remediation = ''
    )

    $row = [ordered]@{ id = $Id; ok = $Ok; kind = $(if ($Kind.Length -gt 0) { $Kind } else { $Id }); message = $Message }
    if (-not $Ok -and $Remediation.Length -gt 0) { $row['remediation'] = $Remediation }
    [pscustomobject]$row
}

# The rows of -Preflight. It reads the setting and the latest scan of each account (reads only) and never starts a scan.
function Get-PreflightResult {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][pscustomobject]$Context,
        [Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Account
    )

    $planFailure = $null
    $accessFailure = $null
    $accessRemediation = 'Grant the custom role Forge Scan Runner - Storage Malware and Reader on the twin resource group (scripts/Grant-ForgeScanRbac.ps1).'
    foreach ($item in $Account) {
        try {
            $settings = Get-StorageSetting -Context $Context -AccountId $item.Id
        }
        catch {
            $caught = $_
            $info = Get-FailureInfo -ErrorRecord $caught
            if ($info.Kind -ceq 'deadline') { throw $caught }
            if ($info.Kind -ceq 'forbidden') {
                if ($null -eq $accessFailure) { $accessFailure = 'The scan runner lacks the action {0} on storage account {1}' -f $script:SettingsAction, $item.Name }
            }
            elseif ($null -eq $planFailure) {
                $planFailure = 'The Defender for Storage setting of storage account {0} could not be read' -f $item.Name
            }
            continue
        }
        $state = Get-PlanState -Settings $settings
        if ($state -cne 'on') {
            if ($null -eq $planFailure) {
                $planFailure = if ($state -ceq 'off') { 'Defender for Storage malware scanning is off for storage account {0}' -f $item.Name } else { 'The Defender for Storage setting of storage account {0} could not be read: it holds no switch for the plan' -f $item.Name }
            }
            continue
        }
        try {
            $null = Get-LatestScan -Context $Context -AccountId $item.Id
        }
        catch {
            $caught = $_
            $info = Get-FailureInfo -ErrorRecord $caught
            if ($info.Kind -ceq 'deadline') { throw $caught }
            if ($info.Kind -ceq 'forbidden' -and $null -eq $accessFailure) {
                $accessFailure = 'The scan runner lacks the action {0} on storage account {1}' -f $script:ScanReadAction, $item.Name
            }
        }
    }
    $planRow = if ($null -eq $planFailure) {
        Get-PreflightRowObject -Id 'defender-plan' -Ok $true -Message 'Defender for Storage malware scanning is on for every storage account of the restored references, or there is none to check'
    }
    else {
        Get-PreflightRowObject -Id 'defender-plan' -Ok $false -Message $planFailure -Remediation 'An operator enables Microsoft Defender for Storage with on-upload malware scanning on the storage account; Forge never changes the setting.'
    }
    $accessRow = if ($null -eq $accessFailure) {
        Get-PreflightRowObject -Id 'rbac' -Ok $true -Message 'The settings and the latest scan can be read, or there is no storage account to check'
    }
    else {
        Get-PreflightRowObject -Id 'rbac' -Ok $false -Message $accessFailure -Remediation $accessRemediation
    }
    $regionRow = Get-PreflightRowObject -Id 'region' -Ok $true -Message 'The region of the storage account is not checked: no unsupported region was measured, and a region that is not supported shows as a failed scan'
    @($planRow, $accessRow, $regionRow)
}

$startedAt = [datetime]::UtcNow
try {
    $workContext = $Context.PSObject.Copy()
    $deadline = Read-Member -InputObject $Context -Name 'DeadlineUtc'
    if ($deadline -is [datetime]) { $deadline = $deadline.ToUniversalTime() }
    else { $deadline = Get-ScanDeadline -Start $startedAt -Option $Options }
    Add-Member -InputObject $workContext -NotePropertyName 'DeadlineUtc' -NotePropertyValue $deadline -Force

    $scope = Resolve-ScanScope -Context $Context
    if ($Preflight) {
        if ($scope.State -cne 'ready') { return (Get-PreflightResult -Context $workContext -Account @()) }
        $option = Get-ScanOption -Option $Options
        if (-not $option.Valid) {
            return @(Get-PreflightRowObject -Id 'invalid-option' -Kind 'customer-config' -Ok $false -Message ('The option {0} is not valid' -f $option.Name) -Remediation 'Set the option within the range of the descriptor schema; remediation accepts only none.')
        }
        return (Get-PreflightResult -Context $workContext -Account $scope.Account)
    }

    if ($scope.State -cne 'ready') {
        return (New-ScanEngineResult -EngineId $script:EngineId -EngineVersion $script:EngineVersion -StartedAt $startedAt -CoverageState $scope.State -Reason $scope.Reason)
    }
    $option = Get-ScanOption -Option $Options
    if (-not $option.Valid) {
        $title = 'The option {0} is not valid: nothing was scanned' -f $option.Name
        return (New-ScanEngineResult -EngineId $script:EngineId -EngineVersion $script:EngineVersion -StartedAt $startedAt -CoverageState unavailable -Reason 'invalid-option' -Finding @(New-ScanFinding -Id 'dss-001' -Severity info -Category posture -Title $title))
    }
    if (-not $PSCmdlet.ShouldProcess('the storage accounts of the restored references', 'start on-demand Defender for Storage malware scans')) {
        return (New-ScanEngineResult -EngineId $script:EngineId -EngineVersion $script:EngineVersion -StartedAt $startedAt -CoverageState skipped -Reason 'what-if')
    }

    $outcome = [System.Collections.Generic.List[object]]::new()
    for ($index = 0; $index -lt $scope.Invalid; $index++) {
        $outcome.Add((Get-TargetOutcome -Kind failed -Reason 'invalid-restored-ref' -AccountId '' -Finding @(Get-FindingSpec -Severity info -Title 'A restored reference holds no usable storage resource id and was not scanned')))
    }
    $shareCount = 0
    foreach ($account in $scope.Account) {
        $shareCount += $account.ShareCount
        foreach ($item in @(Invoke-AccountScan -Context $workContext -Account $account -Option $option -Deadline $deadline)) { $outcome.Add($item) }
    }
    return (ConvertTo-EngineResult -Outcome $outcome.ToArray() -ShareCount $shareCount -StartedAt $startedAt)
}
catch {
    $caught = $_
    if ($Preflight) { throw $caught }
    $reason = if ($caught.Exception -is [ScanDeadlineExceeded]) { 'timeout' } else { 'engine-error' }
    # The text of an error of the engine itself is kept, redacted as the orchestrator redacts it; the wrapper's own errors have fixed
    # templates that hold no text of an answer.
    $stopped = @()
    if ($reason -ceq 'engine-error') {
        $stopped = @(New-ScanFinding -Id 'dss-001' -Severity info -Category posture -Title ('The engine stopped with an error: {0}' -f (ConvertTo-ScanRedactedMessage -Text $caught.Exception.Message)))
    }
    return (New-ScanEngineResult -EngineId $script:EngineId -EngineVersion $script:EngineVersion -StartedAt $startedAt -CoverageState unavailable -Reason $reason -Finding $stopped)
}
