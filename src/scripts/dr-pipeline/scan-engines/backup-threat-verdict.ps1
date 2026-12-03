#Requires -Version 7.4

<#
.SYNOPSIS
    Scan module backup-threat-verdict: the verdict that Azure Backup threat detection gives for the restored recovery points.

.DESCRIPTION
    Follows the scan-module-context entrypoint. For every restored reference of the vm-disk shape whose restorePointId is the full resource id of a
    recovery point, the module reads the recovery point, its protected item and the vault that holds them, one GET each through
    Invoke-ScanAzRest (the vault and the item once, however many restore points they hold), and maps what Azure Backup reports to a
    verdict. The channel is the recovery point property: no alert is read and no log is queried.

    The module changes nothing. It sends no body, names no verb but the default one and never touches the action that enables the
    source scan, because enabling threat detection cannot be undone and is the decision of the customer. A vault where the feature is
    off is reported with that remediation text and left alone.

    Verdict of one restore point. It is suspicious when its threatStatus is UnHealthy or Warning, when its threatInfo lists any entry
    (whatever its state: an ignored or resolved threat is still in the data of the restore point, so only the reported severity counts),
    or when its protected item reports Suspicious and the point itself is not Healthy. A suspicious point is a finding of category malware
    with the severity of its worst signal, naming the restore point and no data of the answer. It is clean only when its threatStatus is
    Healthy, its protected item reports the source scan as configured, nothing suspicious and nothing unrecognized was seen, and it is at
    least options.verdictWindowHours old (default 48: a clean answer is not final before an active ransomware alert could arrive).
    Everything else is unknown. The table of documented values (portal names included) is the variable ValueRow: a value it does not hold,
    in another letter case or of another type, becomes unknown with an info finding that names it, and is never read as clean.

    Applicability and reasons. No vm-disk shape in WorkloadShapes is not-applicable(no-vm-shape). A vm-disk shape with no readable
    restore point at all is unavailable(no-restored-refs), before any read, and when vm-disk references exist one info finding counts
    them (this is unchanged). A vault in UAE Central, Israel Central, Qatar Central or Israel North West
    is region-unsupported; a vault whose source scan is Disabled, or a protected item that is not configured (or whose configuration
    failed), is customer-config. A failed read is engine-error and a passed deadline is timeout. A point that is skipped for one of the
    reasons verdict-unknown, verdict-pending-window, region-unsupported or customer-config, or that failed or timed out, is not inspected.
    A vm-disk reference that names no readable restore point (no restorePointId, or one that is not the full id of a recovery point),
    beside readable ones, is one skipped unit with the reason no-restored-refs: it was never examined, so it is never read as clean, and
    it makes the run partial. One info finding, "N VM reference(s) name no readable restore point", counts such references and says what
    to record.

    Coverage. The unit is restore-points and total = inspected + skipped + timedOut + failed. Every readable restore point is one unit,
    and so is every vm-disk reference that names no readable restore point: total counts it and skipped includes it, so a run that has
    such a reference is never complete (it is partial, and its fraction is inspected over total, as the builder derives it). The result
    is complete when every unit is inspected, partial when some are, and unavailable when none was reached. The reason of a partial or
    unavailable result is the first of timeout, engine-error, no-restored-refs, region-unsupported, customer-config, verdict-unknown and
    verdict-pending-window that applies: no-restored-refs outranks the verdict-pending-window of a fresh backup, so that a defect of the
    restore record is not hidden behind the wait that is expected. When every readable point ended unreached (region-unsupported,
    customer-config, engine-error or timeout) and such references exist, the result is unavailable and the first reason of that order
    decides; the preflight does not stop such a run for the region, so a run by the orchestrator answers as a direct run does.

    The Defender for Servers plan, a prerequisite in the descriptor, is not checked: nothing the module reads depends on it. The prerequisite
    customer-config is reported by the run and not by the preflight, so that its remediation text reaches the operator.

.PARAMETER Context
    The ScanContext. RestoredRefs and WorkloadShapes select the work; DeadlineUtc stops it.

.PARAMETER Options
    Options of the descriptor. verdictWindowHours is the age, in hours, at which a clean answer becomes final (default 48; a value that is
    not a positive number falls back to the default). remediation is none and timeoutMinutes is read by the orchestrator.

.PARAMETER Preflight
    Checks the one prerequisite that stops the run and returns its row (region-unsupported: id, ok, kind, message) instead of a result. The row
    fails only when every source vault is in an excluded region and every vm-disk reference names a readable restore point: a reference that
    names none outranks the region in the order of the reasons, so the row passes and the run reports both (unavailable(no-restored-refs) with
    its findings). A vault whose source scan is disabled, or that cannot be read, passes too: the run reports it, and the findings of its
    result carry the remediation text that a failing row could not pass on (the orchestrator keeps the id of a failing row and nothing else).
    It reads each vault once, has no other side effect, and returns no row when no restore point is named.

.EXAMPLE
    $result = & .\backup-threat-verdict.ps1 -Context $context -Options @{ verdictWindowHours = 48 }
    $result.coverage.state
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

if ($null -eq (Get-Command -Name 'Invoke-ScanAzRest' -ErrorAction SilentlyContinue)) {
    Import-Module -Name (Join-Path -Path (Split-Path -Parent $PSScriptRoot) -ChildPath 'lib' | Join-Path -ChildPath 'ScanEngine.Common.psm1')
}

$script:EngineId = 'backup-threat-verdict'
$script:EngineVersion = '1.0.0'
$script:ArmHost = 'https://management.azure.com'
$script:VaultApiVersion = '2026-07-01'
$script:BackupApiVersion = '2026-07-01'
$script:DefaultWindowHours = 48
# The regions where threat detection is not available. The descriptor lists the same regions as data.
$script:UnsupportedRegion = @('uaecentral', 'israelcentral', 'qatarcentral', 'israelnorthwest')
$script:RemediationEnable = 'enable threat detection in the vault; Forge never does'
$script:RemediationRepair = 'repair the threat detection configuration of the protected item in the vault; Forge never does'
$script:RemediationRecord = 'record the full resource id of the recovery point as restorePointId when the restore stage restores a VM disk'
$script:RemediationSuspicious = 'review the detection in the vault and in Defender for Cloud before this restore point is used; Forge never changes the vault'
$script:UnreadableText = '(unreadable value)'

# field|value|meaning|severity: every value that the service documents for the recovery point and the protected
# item, with the portal names beside the REST names. Exact letter case. A value that is not here is unrecognized. The state of a threat
# (open or closed) is listed so that an unknown state is reported; it does not change a severity.
$script:ValueRow = @(
    'threatStatus|Healthy|clean|'
    'threatStatus|UnHealthy|suspicious|high'
    'threatStatus|Warning|suspicious|medium'
    'threatStatus|Unknown|unknown|'
    'threatStatus|NotAvailable|unknown|'
    'threatState|Active|open|'
    'threatState|InProgress|open|'
    'threatState|Ignored|closed|'
    'threatState|Resolved|closed|'
    'threatSeverity|Critical|severity|critical'
    'threatSeverity|High|severity|high'
    'threatSeverity|Warning|severity|medium'
    'threatSeverity|Informational|severity|low'
    'sourceSideScanStatus|Configured|configured|'
    'sourceSideScanStatus|NotConfigured|not-configured|'
    'sourceSideScanStatus|Not Configured|not-configured|'
    'sourceSideScanStatus|ConfigurationFailed|configuration-failed|'
    'sourceSideScanStatus|Configuration Failed|configuration-failed|'
    'sourceSideScanStatus|NotApplicable|not-applicable|'
    'sourceSideScanStatus|Not Applicable|not-applicable|'
    'sourceSideScanSummary|Unknown|unknown|'
    'sourceSideScanSummary|NotApplicable|not-applicable|'
    'sourceSideScanSummary|Not Applicable|not-applicable|'
    'sourceSideScanSummary|Suspicious|suspicious|high'
    'sourceSideScanSummary|Suspicious RPs found|suspicious|high'
    'sourceSideScanSummary|Healthy|clean|'
    'sourceSideScanSummary|NoThreatsReported|clean|'
    'sourceSideScanSummary|No Threats Reported|clean|'
)
$script:ValueMap = [System.Collections.Generic.Dictionary[string, object]]::new([System.StringComparer]::Ordinal)
foreach ($row in $script:ValueRow) {
    $part = $row.Split('|')
    $script:ValueMap[$part[0] + '|' + $part[1]] = [pscustomobject]@{ Meaning = $part[2]; Severity = $part[3] }
}

$script:SeverityRank = @{ critical = 4; high = 3; medium = 2; low = 1 }
# Highest first: the reason of a result that is not complete is the first one here that applies to a restore point or to a VM reference that
# names no readable restore point (NoRef). no-restored-refs is above region-unsupported, customer-config, verdict-unknown and
# verdict-pending-window: a defect of the restore record must not hide behind the wait that a fresh backup nearly always has.
$script:ReasonOrder = @(
    @{ Reason = 'timeout'; Tally = 'TimedOut' }
    @{ Reason = 'engine-error'; Tally = 'Failed' }
    @{ Reason = 'no-restored-refs'; Tally = 'NoRef' }
    @{ Reason = 'region-unsupported'; Tally = 'Region' }
    @{ Reason = 'customer-config'; Tally = 'Config' }
    @{ Reason = 'verdict-unknown'; Tally = 'Unknown' }
    @{ Reason = 'verdict-pending-window'; Tally = 'Pending' }
)
$script:ReadFailed = [pscustomobject]@{ Failed = $true }
# The id of a recovery point as Azure Resource Manager writes it. Printable ASCII only (checked first, because a case-insensitive match
# would read the Kelvin sign as a k) and no character that the Windows az.cmd shim damages.
$script:PrintableAscii = [regex]::new('\A[\x21-\x7E]{1,1024}\z', [System.Text.RegularExpressions.RegexOptions]::CultureInvariant)
$script:PointIdPattern = [regex]::new(
    '\A/subscriptions/(?<subscription>[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12})' +
    '/resourceGroups/(?<group>[a-z0-9._-]{1,90})' +
    '/providers/Microsoft\.RecoveryServices/vaults/(?<vault>[a-z0-9-]{1,50})' +
    '/backupFabrics/(?<fabric>[a-z0-9._-]{1,64})' +
    '/protectionContainers/(?<container>[a-z0-9._;-]{1,260})' +
    '/protectedItems/(?<item>[a-z0-9._;-]{1,260})' +
    '/recoveryPoints/(?<point>[a-z0-9._-]{1,128})\z',
    ([System.Text.RegularExpressions.RegexOptions]::IgnoreCase -bor [System.Text.RegularExpressions.RegexOptions]::CultureInvariant))

function Get-NowUtc {
    [CmdletBinding()]
    [OutputType([datetime])]
    param()

    (Get-Date).ToUniversalTime()
}

function Get-Field {
    # One member of an object or a dictionary, or of the object under it by a path of names. Null when any step is missing.
    [CmdletBinding()]
    param(
        [AllowNull()][object]$InputObject,
        [Parameter(Mandatory)][string[]]$Path
    )

    $current = $InputObject
    foreach ($name in $Path) {
        if ($null -eq $current) { return $null }
        if ($current -is [System.Collections.IDictionary]) {
            if (-not $current.Contains($name)) { return $null }
            $current = $current[$name]
            continue
        }
        $property = $current.PSObject.Properties[$name]
        if ($null -eq $property) { return $null }
        $current = $property.Value
    }
    if ($current -is [System.Array]) { return , $current }
    $current
}

function Get-ValueRow {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Field,
        [AllowNull()][object]$Value
    )

    if ($Value -isnot [string]) { return $null }
    $row = $null
    if ($script:ValueMap.TryGetValue("$Field|$Value", [ref]$row)) { return $row }
    $null
}

function Format-ValueText {
    # A value is shown in a finding only when it is short plain text; anything else, a URL or a secret included, is not repeated.
    [CmdletBinding()]
    [OutputType([string])]
    param([AllowNull()][object]$Value)

    if ($Value -is [string] -and $Value -cmatch '\A[A-Za-z0-9 ._*-]{1,40}\z') { return "'$Value'" }
    $script:UnreadableText
}

function ConvertTo-UtcTime {
    # An instant, or null when the value does not name one: a date with no zone is ambiguous and is not read as UTC.
    [CmdletBinding()]
    param([AllowNull()][object]$Value)

    if ($Value -is [datetime]) {
        if ($Value.Kind -eq [System.DateTimeKind]::Unspecified) { return $null }
        return $Value.ToUniversalTime()
    }
    if ($Value -is [string] -and $Value -cmatch '\A\d{4}-\d{2}-\d{2}[T ]\d{2}:\d{2}(:\d{2}(\.\d{1,7})?)?(Z|[+-]\d{2}:\d{2})\z') {
        $parsed = [datetime]::MinValue
        if ([datetime]::TryParse($Value, [System.Globalization.CultureInfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::AdjustToUniversal, [ref]$parsed)) { return $parsed }
    }
    $null
}

function Test-PointFinal {
    # A clean answer is final once the restore point is at least the window old. A time that is missing, unreadable or in the future is not.
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [AllowNull()][object]$PointTime,
        [Parameter(Mandatory)][datetime]$Now,
        [Parameter(Mandatory)][double]$WindowHours
    )

    $time = ConvertTo-UtcTime -Value $PointTime
    if ($null -eq $time) { return $false }
    ($Now - $time).TotalHours -ge $WindowHours
}

function Get-WindowHour {
    [CmdletBinding()]
    [OutputType([double])]
    param([AllowNull()][System.Collections.IDictionary]$Option)

    $value = ConvertTo-ScanDouble -Value (Get-Field -InputObject $Option -Path 'verdictWindowHours')
    if ($null -eq $value -or $value -le 0) { return [double]$script:DefaultWindowHours }
    [double]$value
}

function Test-VmShape {
    [CmdletBinding()]
    [OutputType([bool])]
    param([Parameter(Mandatory)][pscustomobject]$Context)

    $shapes = Get-Field -InputObject $Context -Path 'WorkloadShapes'
    if ($null -eq $shapes) { return $false }
    foreach ($shape in @($shapes)) {
        if ($shape -is [string] -and [string]::Equals($shape, 'vm-disk', [System.StringComparison]::Ordinal)) { return $true }
    }
    $false
}

function Test-UnsupportedRegion {
    [CmdletBinding()]
    [OutputType([bool])]
    param([AllowNull()][object]$Location)

    if ($Location -isnot [string] -or $Location -cnotmatch '\A[\x20-\x7E]{1,64}\z') { return $false }
    $key = [regex]::Replace($Location, '[\s_-]', '').ToLowerInvariant()
    $script:UnsupportedRegion -contains $key
}

function ConvertTo-RecoveryPointUnit {
    # The unit of work for a restorePointId, or null when the id is not a recovery point that this module can read.
    [CmdletBinding()]
    param([AllowNull()][object]$Id)

    if ($Id -isnot [string] -or -not $script:PrintableAscii.IsMatch($Id)) { return $null }
    $match = $script:PointIdPattern.Match($Id)
    if (-not $match.Success) { return $null }
    foreach ($name in @('group', 'vault', 'fabric', 'container', 'item', 'point')) {
        if ($match.Groups[$name].Value -cmatch '\A\.+\z') { return $null }
    }
    $vault = $match.Groups['vault']
    $item = $match.Groups['item']
    $vaultId = $Id.Substring(0, $vault.Index + $vault.Length)
    $itemId = $Id.Substring(0, $item.Index + $item.Length)
    [pscustomobject]@{
        Id       = $Id
        Key      = $Id.ToLowerInvariant()
        VaultId  = $vaultId
        VaultKey = $vaultId.ToLowerInvariant()
        ItemId   = $itemId
        ItemKey  = $itemId.ToLowerInvariant()
    }
}

function Get-RestoredVmRef {
    [CmdletBinding()]
    param([Parameter(Mandatory)][pscustomobject]$Context)

    $refs = Get-Field -InputObject $Context -Path 'RestoredRefs'
    if ($null -eq $refs) { return }
    foreach ($ref in @($refs)) {
        $shape = Get-Field -InputObject $ref -Path 'shape'
        if ($shape -is [string] -and [string]::Equals($shape, 'vm-disk', [System.StringComparison]::Ordinal)) { $ref }
    }
}

function Resolve-RestorePointUnit {
    # The distinct readable restore points in a fixed order, and the number of VM references that name none.
    [CmdletBinding()]
    param([Parameter(Mandatory)][pscustomobject]$Context)

    $byKey = [System.Collections.Generic.Dictionary[string, object]]::new([System.StringComparer]::Ordinal)
    $unreadable = 0
    foreach ($ref in @(Get-RestoredVmRef -Context $Context)) {
        $unit = ConvertTo-RecoveryPointUnit -Id (Get-Field -InputObject $ref -Path 'restorePointId')
        if ($null -eq $unit) { $unreadable++ }
        elseif (-not $byKey.ContainsKey($unit.Key)) { $byKey[$unit.Key] = $unit }
    }
    $keys = [string[]]@($byKey.Keys)
    [System.Array]::Sort($keys, [System.StringComparer]::Ordinal)
    [pscustomobject]@{ Unit = @(foreach ($key in $keys) { $byKey[$key] }); Unreadable = $unreadable }
}

function Get-RunState {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][pscustomobject]$Context,
        [Parameter(Mandatory)][double]$WindowHours,
        [Parameter(Mandatory)][datetime]$Now,
        [int]$NoRefCount = 0
    )

    @{
        Context     = $Context
        WindowHours = $WindowHours
        Now         = $Now
        VaultRead   = [System.Collections.Generic.Dictionary[string, object]]::new([System.StringComparer]::Ordinal)
        ItemRead    = [System.Collections.Generic.Dictionary[string, object]]::new([System.StringComparer]::Ordinal)
        Finding     = [System.Collections.Generic.List[object]]::new()
        Gap         = [System.Collections.Generic.List[object]]::new()
        GapSeen     = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
        Tally       = @{ Inspected = 0; Pending = 0; Unknown = 0; Region = 0; Config = 0; TimedOut = 0; Failed = 0; NoRef = $NoRefCount }
    }
}

function Read-ArmResource {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][pscustomobject]$Context,
        [Parameter(Mandatory)][string]$Id,
        [Parameter(Mandatory)][string]$ApiVersion
    )

    Invoke-ScanAzRest -Context $Context -Uri ($script:ArmHost + $Id + '?api-version=' + $ApiVersion)
}

function Read-Vault {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][pscustomobject]$Context,
        [Parameter(Mandatory)][pscustomobject]$Unit
    )

    $reply = Read-ArmResource -Context $Context -Id $Unit.VaultId -ApiVersion $script:VaultApiVersion
    if ($reply -isnot [pscustomobject]) { throw 'The vault answer is not an object.' }
    $scan = Get-Field -InputObject $reply -Path @('properties', 'securitySettings', 'sourceScanConfiguration', 'state')
    $kind = 'ok'
    if (Test-UnsupportedRegion -Location (Get-Field -InputObject $reply -Path 'location')) { $kind = 'region' }
    elseif ($scan -is [string] -and [string]::Equals($scan, 'Disabled', [System.StringComparison]::OrdinalIgnoreCase)) { $kind = 'config' }
    [pscustomobject]@{ Kind = $kind }
}

function Read-ProtectedItem {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][pscustomobject]$Context,
        [Parameter(Mandatory)][pscustomobject]$Unit
    )

    $reply = Read-ArmResource -Context $Context -Id $Unit.ItemId -ApiVersion $script:BackupApiVersion
    if ($reply -isnot [pscustomobject]) { throw 'The protected item answer is not an object.' }
    $info = Get-Field -InputObject $reply -Path @('properties', 'sourceSideScanInfo')
    $unrecognized = [System.Collections.Generic.List[object]]::new()
    $meaning = @{ sourceSideScanStatus = $null; sourceSideScanSummary = $null }
    foreach ($field in @('sourceSideScanStatus', 'sourceSideScanSummary')) {
        $value = Get-Field -InputObject $info -Path $field
        if ($null -eq $value) { continue }
        $row = Get-ValueRow -Field $field -Value $value
        if ($null -eq $row) { $unrecognized.Add((Get-UnrecognizedSpec -Field $field -Value $value -ResourceId $Unit.ItemId -Pointer "#properties.sourceSideScanInfo.$field")) }
        else { $meaning[$field] = $row }
    }
    $status = $meaning['sourceSideScanStatus']
    $summary = $meaning['sourceSideScanSummary']
    [pscustomobject]@{
        Id              = $Unit.ItemId
        StatusMeaning   = $(if ($null -ne $status) { $status.Meaning } else { '' })
        SummaryMeaning  = $(if ($null -ne $summary) { $summary.Meaning } else { '' })
        SummarySeverity = $(if ($null -ne $summary) { $summary.Severity } else { '' })
        Unrecognized    = $unrecognized.ToArray()
        Emitted         = $false
    }
}

function Test-ReadFailed {
    [CmdletBinding()]
    [OutputType([bool])]
    param([AllowNull()][object]$Value)

    [object]::ReferenceEquals($Value, $script:ReadFailed)
}

function Get-CachedRead {
    # Reads a vault or a protected item once. A failure other than the deadline is kept and not repeated; the deadline is not kept, it stops the run.
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][hashtable]$Run,
        [Parameter(Mandatory)][ValidateSet('vault', 'item')][string]$Kind,
        [Parameter(Mandatory)][pscustomobject]$Unit
    )

    $isVault = $Kind -ceq 'vault'
    $cache = if ($isVault) { $Run.VaultRead } else { $Run.ItemRead }
    $key = if ($isVault) { $Unit.VaultKey } else { $Unit.ItemKey }
    if ($cache.ContainsKey($key)) { return $cache[$key] }
    try {
        $value = if ($isVault) { Read-Vault -Context $Run.Context -Unit $Unit } else { Read-ProtectedItem -Context $Run.Context -Unit $Unit }
    }
    catch {
        if ($_.Exception -is [ScanDeadlineExceeded]) { throw }
        $value = $script:ReadFailed
    }
    $cache[$key] = $value
    $value
}

function Get-UnrecognizedSpec {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Field,
        [AllowNull()][object]$Value,
        [Parameter(Mandatory)][string]$ResourceId,
        [Parameter(Mandatory)][string]$Pointer
    )

    @{
        Severity    = 'info'
        Category    = 'malware'
        Title       = "Unrecognized $Field value $(Format-ValueText -Value $Value), read as Unknown and never as clean"
        ResourceRef = $ResourceId
        EvidenceRef = $ResourceId + $Pointer
    }
}

function Get-GapSpec {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][ValidateSet('region', 'vault-disabled', 'item-not-configured', 'item-failed')][string]$Kind,
        [Parameter(Mandatory)][string]$ResourceId
    )

    $spec = @{ Severity = 'info'; Category = 'posture'; ResourceRef = $ResourceId }
    switch ($Kind) {
        'region' { $spec['Title'] = 'Threat detection is not available in the region of the source vault' }
        'vault-disabled' {
            $spec['Title'] = 'Threat detection is not enabled on the source vault'
            $spec['Remediation'] = $script:RemediationEnable
        }
        'item-not-configured' {
            $spec['Title'] = 'Threat detection is not configured on the protected item'
            $spec['Remediation'] = $script:RemediationEnable
        }
        'item-failed' {
            $spec['Title'] = 'Threat detection configuration failed on the protected item'
            $spec['Remediation'] = $script:RemediationRepair
        }
    }
    $spec
}

function Add-GapFinding {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][hashtable]$Run,
        [Parameter(Mandatory)][string]$Key,
        [Parameter(Mandatory)][hashtable]$Spec
    )

    if ($Run.GapSeen.Add($Key)) { $Run.Gap.Add($Spec) }
}

function Read-ThreatStatus {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][pscustomobject]$Unit,
        [AllowNull()][object]$Properties,
        [Parameter(Mandatory)][hashtable]$State
    )

    $value = Get-Field -InputObject $Properties -Path 'threatStatus'
    if ($null -eq $value) { return }
    $row = Get-ValueRow -Field 'threatStatus' -Value $value
    if ($null -eq $row) {
        $State.Unrecognized.Add((Get-UnrecognizedSpec -Field 'threatStatus' -Value $value -ResourceId $Unit.Id -Pointer '#properties.threatStatus'))
    }
    elseif ($row.Meaning -ceq 'clean') { $State.Healthy = $true }
    elseif ($row.Meaning -ceq 'suspicious') { $State.Signal.Add(@{ Severity = $row.Severity; Evidence = $Unit.Id + '#properties.threatStatus' }) }
}

function Read-ThreatInfo {
    # Any entry of threatInfo is a signal, whatever its state: a threat that was ignored or resolved in the portal is still in the data of this
    # restore point, so the state does not lower the severity. An entry keeps the severity it reports, and high when that is missing or not
    # recognized. A state or severity that the table does not hold is also named in an info finding.
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][pscustomobject]$Unit,
        [AllowNull()][object]$Properties,
        [Parameter(Mandatory)][hashtable]$State
    )

    $entries = Get-Field -InputObject $Properties -Path 'threatInfo'
    if ($null -eq $entries) { return }
    foreach ($entry in @($entries)) {
        $severity = 'high'
        foreach ($field in @('threatState', 'threatSeverity')) {
            $value = Get-Field -InputObject $entry -Path $field
            if ($null -eq $value) { continue }
            $row = Get-ValueRow -Field $field -Value $value
            if ($null -eq $row) { $State.Unrecognized.Add((Get-UnrecognizedSpec -Field $field -Value $value -ResourceId $Unit.Id -Pointer '#properties.threatInfo')) }
            elseif ($row.Meaning -ceq 'severity') { $severity = $row.Severity }
        }
        $State.Signal.Add(@{ Severity = $severity; Evidence = $Unit.Id + '#properties.threatInfo' })
    }
}

function Select-TopSignal {
    [CmdletBinding()]
    param([Parameter(Mandatory)][AllowEmptyCollection()][System.Collections.Generic.List[object]]$Signal)

    $top = $null
    foreach ($candidate in $Signal) {
        if ($null -eq $top -or $script:SeverityRank[$candidate.Severity] -gt $script:SeverityRank[$top.Severity]) { $top = $candidate }
    }
    $top
}

function Get-PointVerdict {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][pscustomobject]$Unit,
        [Parameter(Mandatory)][pscustomobject]$Reply,
        [Parameter(Mandatory)][pscustomobject]$Item
    )

    $properties = Get-Field -InputObject $Reply -Path 'properties'
    $state = @{ Healthy = $false; Signal = [System.Collections.Generic.List[object]]::new(); Unrecognized = [System.Collections.Generic.List[object]]::new() }
    Read-ThreatStatus -Unit $Unit -Properties $properties -State $state
    Read-ThreatInfo -Unit $Unit -Properties $properties -State $state
    # The summary of the item speaks for all its restore points: it flags this one only when the point itself does not say Healthy.
    if ($Item.SummaryMeaning -ceq 'suspicious' -and -not $state.Healthy) {
        $state.Signal.Add(@{ Severity = $Item.SummarySeverity; Evidence = $Item.Id + '#properties.sourceSideScanInfo.sourceSideScanSummary' })
    }
    $top = Select-TopSignal -Signal $state.Signal
    $unrecognizedCount = $state.Unrecognized.Count + @($Item.Unrecognized).Count
    $canBeClean = $state.Healthy -and $null -eq $top -and $unrecognizedCount -eq 0 -and
        $Item.StatusMeaning -ceq 'configured' -and $Item.SummaryMeaning -cne 'not-applicable'
    [pscustomobject]@{
        Suspicious   = ($null -ne $top)
        Severity     = $(if ($null -ne $top) { $top.Severity } else { '' })
        Evidence     = $(if ($null -ne $top) { $top.Evidence } else { '' })
        CanBeClean   = $canBeClean
        Unrecognized = $state.Unrecognized.ToArray()
    }
}

function Measure-RestorePoint {
    # Reads what one restore point needs and says what became of it: Inspected, Pending, Unknown, Region, Config or Failed.
    # A passed deadline is not handled here: it stops the run.
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)][hashtable]$Run,
        [Parameter(Mandatory)][pscustomobject]$Unit
    )

    $vault = Get-CachedRead -Run $Run -Kind 'vault' -Unit $Unit
    if (Test-ReadFailed -Value $vault) { return 'Failed' }
    if ($vault.Kind -cne 'ok') {
        $gap = if ($vault.Kind -ceq 'region') { 'region' } else { 'vault-disabled' }
        Add-GapFinding -Run $Run -Key ('vault|' + $Unit.VaultKey) -Spec (Get-GapSpec -Kind $gap -ResourceId $Unit.VaultId)
        return $(if ($vault.Kind -ceq 'region') { 'Region' } else { 'Config' })
    }

    $item = Get-CachedRead -Run $Run -Kind 'item' -Unit $Unit
    if (Test-ReadFailed -Value $item) { return 'Failed' }
    if (-not $item.Emitted) {
        $item.Emitted = $true
        foreach ($spec in $item.Unrecognized) { $Run.Finding.Add($spec) }
    }
    if ($item.StatusMeaning -cin @('not-configured', 'configuration-failed')) {
        $gap = if ($item.StatusMeaning -ceq 'not-configured') { 'item-not-configured' } else { 'item-failed' }
        Add-GapFinding -Run $Run -Key ('item|' + $Unit.ItemKey) -Spec (Get-GapSpec -Kind $gap -ResourceId $Unit.ItemId)
        return 'Config'
    }

    $reply = Read-ArmResource -Context $Run.Context -Id $Unit.Id -ApiVersion $script:BackupApiVersion
    if ($reply -isnot [pscustomobject]) { return 'Failed' }
    $verdict = Get-PointVerdict -Unit $Unit -Reply $reply -Item $item
    if ($verdict.Suspicious) {
        $Run.Finding.Add(@{
                Severity    = $verdict.Severity
                Category    = 'malware'
                Title       = 'Azure Backup reports this restore point as suspicious'
                ResourceRef = $Unit.Id
                EvidenceRef = $verdict.Evidence
                Remediation = $script:RemediationSuspicious
            })
    }
    foreach ($spec in $verdict.Unrecognized) { $Run.Finding.Add($spec) }
    if ($verdict.Suspicious) { return 'Inspected' }
    if (-not $verdict.CanBeClean) { return 'Unknown' }
    $time = Get-Field -InputObject $reply -Path @('properties', 'recoveryPointTime')
    if (Test-PointFinal -PointTime $time -Now $Run.Now -WindowHours $Run.WindowHours) { return 'Inspected' }
    'Pending'
}

function ConvertTo-FindingObject {
    [CmdletBinding()]
    param([Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Spec)

    $number = 0
    foreach ($entry in $Spec) {
        $number++
        $arguments = @{ Id = ('{0}-{1:D3}' -f $script:EngineId, $number); Severity = $entry.Severity; Category = $entry.Category; Title = $entry.Title }
        foreach ($name in @('ResourceRef', 'EvidenceRef', 'Remediation')) {
            if ($entry.ContainsKey($name)) { $arguments[$name] = $entry[$name] }
        }
        New-ScanFinding @arguments
    }
}

function Get-ResultObject {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][datetime]$Started,
        [Parameter(Mandatory)][string]$State,
        [string]$Reason,
        [AllowNull()][hashtable]$Scope,
        [AllowNull()][AllowEmptyCollection()][object[]]$Finding = @()
    )

    $completed = Get-NowUtc
    if ($completed -lt $Started) { $completed = $Started }
    $arguments = @{
        EngineId      = $script:EngineId
        EngineVersion = $script:EngineVersion
        StartedAt     = $Started
        CompletedAt   = $completed
        CoverageState = $State
        Finding       = @($Finding)
    }
    if ($Reason) { $arguments['Reason'] = $Reason }
    if ($null -ne $Scope) { $arguments['Scope'] = $Scope }
    New-ScanEngineResult @arguments
}

function Get-FirstReason {
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][hashtable]$Tally)

    foreach ($row in $script:ReasonOrder) {
        if ($Tally[$row.Tally] -gt 0) { return $row.Reason }
    }
    ''
}

function Invoke-BackupVerdict {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][pscustomobject]$Context,
        [AllowNull()][System.Collections.IDictionary]$Option
    )

    $started = Get-NowUtc
    if (-not (Test-VmShape -Context $Context)) { return (Get-ResultObject -Started $started -State 'not-applicable' -Reason 'no-vm-shape') }

    $resolved = Resolve-RestorePointUnit -Context $Context
    $unreadable = [System.Collections.Generic.List[object]]::new()
    if ($resolved.Unreadable -gt 0) {
        $unreadable.Add(@{ Severity = 'info'; Category = 'posture'; Title = "$($resolved.Unreadable) VM reference(s) name no readable restore point"; Remediation = $script:RemediationRecord })
    }
    $units = @($resolved.Unit)
    if ($units.Count -eq 0) {
        return (Get-ResultObject -Started $started -State 'unavailable' -Reason 'no-restored-refs' -Finding @(ConvertTo-FindingObject -Spec $unreadable.ToArray()))
    }

    $run = Get-RunState -Context $Context -WindowHours (Get-WindowHour -Option $Option) -Now $started -NoRefCount $resolved.Unreadable
    for ($index = 0; $index -lt $units.Count; $index++) {
        try { $outcome = Measure-RestorePoint -Run $run -Unit $units[$index] }
        catch {
            if ($_.Exception -is [ScanDeadlineExceeded]) {
                $run.Tally.TimedOut = $units.Count - $index
                break
            }
            $outcome = 'Failed'
        }
        $run.Tally[$outcome]++
    }

    $tally = $run.Tally
    $specs = [System.Collections.Generic.List[object]]::new()
    $specs.AddRange($run.Finding)
    $specs.AddRange($run.Gap)
    $specs.AddRange($unreadable)
    $finding = @(ConvertTo-FindingObject -Spec $specs.ToArray())
    $reason = Get-FirstReason -Tally $tally
    $reached = $tally.Inspected + $tally.Pending + $tally.Unknown
    if ($reached -eq 0) { return (Get-ResultObject -Started $started -State 'unavailable' -Reason $reason -Finding $finding) }
    # A VM reference that names no readable restore point is one skipped unit: it is in the total and in skipped, so it is never complete.
    $total = $units.Count + $tally.NoRef
    $scope = @{
        unit      = 'restore-points'
        total     = $total
        inspected = $tally.Inspected
        skipped   = $tally.Pending + $tally.Unknown + $tally.Region + $tally.Config + $tally.NoRef
        timedOut  = $tally.TimedOut
        failed    = $tally.Failed
    }
    if ($tally.Inspected -eq $total) { return (Get-ResultObject -Started $started -State 'complete' -Scope $scope -Finding $finding) }
    Get-ResultObject -Started $started -State 'partial' -Reason $reason -Scope $scope -Finding $finding
}

function Get-PreflightObject {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Id,
        [Parameter(Mandatory)][bool]$Ok,
        [Parameter(Mandatory)][string]$Kind,
        [Parameter(Mandatory)][string]$Message
    )

    [pscustomobject][ordered]@{ id = $Id; ok = $Ok; kind = $Kind; message = $Message }
}

function Get-PreflightRow {
    # One read of each vault. Only the region stops the run, and only when every vault is in an excluded region and every vm-disk reference names
    # a readable restore point: a reference that names none outranks the region in the order of the reasons, so the row passes and the run reports
    # both. A vault whose source scan is disabled, or that cannot be read, is not a failing row either: the orchestrator keeps the id of a failing
    # row and nothing else, so the run would never start and the remediation text could not reach the operator. The run reports it, and the
    # findings of the result carry the text.
    [CmdletBinding()]
    param([Parameter(Mandatory)][pscustomobject]$Context)

    $resolved = Resolve-RestorePointUnit -Context $Context
    if (@($resolved.Unit).Count -eq 0) { return }
    $run = Get-RunState -Context $Context -WindowHours $script:DefaultWindowHours -Now (Get-NowUtc)
    $excluded = 0
    $seen = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
    foreach ($unit in @($resolved.Unit)) {
        if (-not $seen.Add($unit.VaultKey)) { continue }
        $vault = Get-CachedRead -Run $run -Kind 'vault' -Unit $unit
        if (-not (Test-ReadFailed -Value $vault) -and $vault.Kind -ceq 'region') { $excluded++ }
    }
    $message = '{0} of {1} source vault(s) are in a region where threat detection is not available.' -f $excluded, $seen.Count
    Get-PreflightObject -Id 'region-unsupported' -Ok (($excluded -lt $seen.Count) -or ($resolved.Unreadable -gt 0)) -Kind 'region' -Message $message
}

if ($Preflight) { Get-PreflightRow -Context $Context }
else { Invoke-BackupVerdict -Context $Context -Option $Options }
