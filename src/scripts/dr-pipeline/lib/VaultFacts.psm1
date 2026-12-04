#Requires -Version 7.4

<#
.SYNOPSIS
    The vault facts of the protection posture reader (the protection-posture group, PIF-1): what Azure says about the Recovery Services and Backup vaults in scope.

.DESCRIPTION
        Get-VaultFacts -Context <pscustomobject> [-Options <hashtable>]
            Returns { vaults: object[]; coverage: object }. A vault is { id, name, type, location, subscriptionId, facts, readErrors }, and facts holds
            the nine members that the vault fact shapes pin (immutability, resourceGuard, softDelete, cmk, publicAccess, privateEndpoint,
            redundancy, crossRegionRestore, crossSubscriptionRestore). A fact that cannot be read is Unknown, never absent, and never a guess.

    The module reads Azure only through Invoke-ScanAzGraph and Invoke-ScanAzRest (the scan foundation helpers, used unchanged), and only with GET and with the
    query POST of Resource Graph. The vault rows come from Resource Graph, one query for each
    subscription that holds a vault in scope; the backup-policy rows come from Resource Graph too; the Resource Guard proxies of each vault come
    from one ARM GET, and the subscriptions of the caller from one ARM GET that is read at most once and only when a guard is in another subscription.

    Scope: the explicit options.vaultIds, else the vaults that protect an item of Context.SourceCellRg (the placeholder group of a standalone call is no
    group), else every vault of Context.SubscriptionId. At most options.maxVaults vaults (default 25, at most 100) are read, in id order; the rest
    are counted as skipped and the coverage is partial(vault-limit). The options of a module's entry that are not the reader's own are ignored.

    The facts are read once for each Context.RunId and remembered (the first call decides the scope); a result that holds a timeout is not
    remembered, because the next caller has a deadline of its own. Every caller gets a copy.

    Failures: a denied read (HTTP 401 or 403) adds the entry rbac to that vault and never throws; a deadline adds timeout and any other failure
    engine-error. The coverage is complete only when every vault in scope was read without an entry. VaultReadError (an ErrorRecord whose id is the
    name) is raised for an argument that is not valid and for an error of a kind that this module does not know; its message holds no value.

    Reading rules: an immutability member that the answer lacks on a vault that was read successfully (provisioningState
    Succeeded, securitySettings present) is Disabled with the evidence marked absent; a private endpoint connection member that the answer lacks is a
    count of 0 with the evidence marked absent; an encryption member that the answer lacks is PlatformManaged with the evidence marked absent. The
    immutability configuration and duration are null: no vault read exposes them, so no check can use them yet. longestPolicyRetentionDays is the
    longest retention of the backup-policy rows of the vault (months count 31 days and years 366, the upper bound) and null when there is none or
    when it cannot be read. A Backup vault has no public access setting (NotApplicable) and no private endpoint here.

    The module is ASCII, holds no GUID literal and exports one function. unverified: the Backup vault property paths (no Backup vault was available to read) and the KQL of the item query against the real Resource Graph.
#>

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

# A plain import, no -Force: a test that mocks az in the scope of ScanEngine.Common keeps its mock.
Import-Module (Join-Path $PSScriptRoot 'ScanEngine.Common.psm1')
Import-Module (Join-Path $PSScriptRoot 'ScanQuery.psm1')

# ---- constants: hosts, api-versions, limits and reasons ----

$script:ArmHost = 'https://management.azure.com'
$script:SubscriptionListApiVersion = '2022-12-01'
$script:DefaultMaxVaults = 25
$script:MaxVaultsLimit = 100
$script:MemoLimit = 16
$script:PlaceholderSourceGroup = 'posture-scope'
$script:BackupVaultSoftDeleteGaRegion = @('australiaeast', 'westcentralus', 'eastasia')
$script:MaxWalkDepth = 12

# The coverage reasons and the read-error entries that this module emits. ProtectionPosture.psm1 holds the one block of reasons of the group, and a
# test proves that every one of these is in it.
$script:ReasonRbac = 'rbac'
$script:ReasonTimeout = 'timeout'
$script:ReasonEngineError = 'engine-error'
$script:ReasonNoVaults = 'no-vaults-found'
$script:ReasonVaultLimit = 'vault-limit'

$script:RegexOptions = [System.Text.RegularExpressions.RegexOptions]::IgnoreCase -bor [System.Text.RegularExpressions.RegexOptions]::CultureInvariant
$script:ExactOptions = [System.Text.RegularExpressions.RegexOptions]::CultureInvariant
# Printable ASCII first, so that a case-insensitive match cannot fold a non-ASCII letter (the Kelvin sign) into an ASCII one.
$script:AsciiPattern = [regex]::new('\A[\x21-\x7E]{1,512}\z', $script:ExactOptions)
$script:GuidText = '[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}'
$script:VaultIdPattern = [regex]::new('\A/subscriptions/(?<sub>' + $script:GuidText + ')/resourcegroups/(?<group>[a-z0-9._()-]{1,90})/providers/microsoft\.(?<kind>recoveryservices/vaults|dataprotection/backupvaults)/(?<name>[a-z0-9][a-z0-9-]{1,49})\z', $script:RegexOptions)
$script:VaultPrefixPattern = [regex]::new('\A(?<id>/subscriptions/' + $script:GuidText + '/resourcegroups/[a-z0-9._()-]{1,90}/providers/microsoft\.(?:recoveryservices/vaults|dataprotection/backupvaults)/[a-z0-9][a-z0-9-]{1,49})(?:/|\z)', $script:RegexOptions)
$script:GuidPattern = [regex]::new('\A' + $script:GuidText + '\z', $script:RegexOptions)
$script:GroupPattern = [regex]::new('\A[a-z0-9._()-]{1,90}\z', $script:RegexOptions)
$script:GuardSubscriptionPattern = [regex]::new('\A/subscriptions/(?<sub>' + $script:GuidText + ')/', $script:RegexOptions)
$script:IsoDurationPattern = [regex]::new('\AP(?:(?<y>[0-9]{1,4})Y)?(?:(?<m>[0-9]{1,5})M)?(?:(?<w>[0-9]{1,5})W)?(?:(?<d>[0-9]{1,6})D)?\z', $script:ExactOptions)

# What each kind of vault is called, and the api-version of its Resource Guard proxy read. The Recovery Services api-version is the one that a
# live read answered (2026-10-01); the Backup vault one is pinned at 2026-07-01, which no read confirmed (no Backup vault was available to read).
$script:KindTable = [System.Collections.Generic.Dictionary[string, object]]::new([System.StringComparer]::OrdinalIgnoreCase)
$script:KindTable['recoveryservices/vaults'] = [pscustomobject]@{ Kind = 'RecoveryServices'; Type = 'Microsoft.RecoveryServices/vaults'; GuardApiVersion = '2026-10-01' }
$script:KindTable['dataprotection/backupvaults'] = [pscustomobject]@{ Kind = 'Backup'; Type = 'Microsoft.DataProtection/backupVaults'; GuardApiVersion = '2026-07-01' }

# The mapping tables, as data. A word that is not in a table reads as Unknown, whatever the case.
function New-ValueMap {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
    [CmdletBinding()]
    [OutputType([System.Collections.Generic.Dictionary[string, string]])]
    param([Parameter(Mandatory)][string[]]$Pair)

    $map = [System.Collections.Generic.Dictionary[string, string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    for ($index = 0; $index -lt $Pair.Count; $index += 2) { $map[$Pair[$index]] = $Pair[$index + 1] }
    , $map
}

$script:ImmutabilityMap = New-ValueMap -Pair @('Disabled', 'Disabled', 'Unlocked', 'Unlocked', 'Locked', 'Locked')
$script:SoftDeleteMap = New-ValueMap -Pair @('Disabled', 'Off', 'Enabled', 'On', 'AlwaysOn', 'AlwaysOn', 'Off', 'Off', 'On', 'On')
$script:PublicAccessMap = New-ValueMap -Pair @('Enabled', 'Enabled', 'Disabled', 'Disabled')
$script:RedundancyMap = New-ValueMap -Pair @('GeoRedundant', 'GeoRedundant', 'LocallyRedundant', 'LocallyRedundant', 'ZoneRedundant', 'ZoneRedundant')
$script:CrossRegionMap = New-ValueMap -Pair @('Enabled', 'Enabled', 'Disabled', 'Disabled')
$script:CrossSubscriptionMap = New-ValueMap -Pair @('Enabled', 'Enabled', 'Disabled', 'Disabled', 'PermanentlyDisabled', 'PermanentlyDisabled')
$script:BackupKeyMap = New-ValueMap -Pair @('Enabled', 'CustomerManaged', 'Disabled', 'PlatformManaged')
$script:EnabledFlagMap = New-ValueMap -Pair @('Enabled', 'true', 'Disabled', 'false')
$script:RetentionUnitDays = [System.Collections.Generic.Dictionary[string, int]]::new([System.StringComparer]::OrdinalIgnoreCase)
$script:RetentionUnitDays['Days'] = 1
$script:RetentionUnitDays['Weeks'] = 7
$script:RetentionUnitDays['Months'] = 31
$script:RetentionUnitDays['Years'] = 366

$script:FactMemo = [System.Collections.Generic.Dictionary[string, object]]::new([System.StringComparer]::Ordinal)
$script:FactMemoOrder = [System.Collections.Generic.Queue[string]]::new()

# ---- errors ----

function New-VaultReadError {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
    [CmdletBinding()]
    [OutputType([System.Management.Automation.ErrorRecord])]
    param([Parameter(Mandatory)][string]$Message)

    [System.Management.Automation.ErrorRecord]::new([System.InvalidOperationException]::new($Message), 'VaultReadError', [System.Management.Automation.ErrorCategory]::InvalidArgument, $null)
}

function Get-FailureToken {
    # The entry that a failed read adds to a vault. Only the type and the status of the failure are read, never its text.
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][System.Management.Automation.ErrorRecord]$ErrorRecord)

    $exception = $ErrorRecord.Exception
    $typeName = $exception.GetType().Name
    if ([string]::Equals($typeName, 'ScanDeadlineExceeded', [System.StringComparison]::Ordinal)) { return $script:ReasonTimeout }
    if ([string]::Equals($typeName, 'ScanAzRestRefused', [System.StringComparison]::Ordinal)) { return $script:ReasonEngineError }
    if ([string]::Equals($typeName, 'ScanAzRestFailed', [System.StringComparison]::Ordinal)) {
        $status = $exception.StatusCode
        if ($status -is [int] -and ($status -eq 401 -or $status -eq 403)) { return $script:ReasonRbac }
        return $script:ReasonEngineError
    }
    throw (New-VaultReadError -Message "The read of the vault facts failed with an error of the type $typeName.")
}

# ---- reading members of an answer ----

function Get-JsonPath {
    # The member at a path of names (compared without regard to case) in an object or a dictionary. Found is false for an absent member and for a null.
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [AllowNull()][object]$InputObject,
        [Parameter(Mandatory)][string[]]$Path
    )

    $current = $InputObject
    foreach ($segment in $Path) {
        if ($null -eq $current -or $current -is [string] -or $current -is [System.ValueType] -or $current -is [System.Array]) { return [pscustomobject]@{ Found = $false; Value = $null } }
        $next = $null
        $hit = $false
        if ($current -is [System.Collections.IDictionary]) {
            foreach ($key in $current.Keys) {
                if ([string]::Equals([string]$key, $segment, [System.StringComparison]::OrdinalIgnoreCase)) { $next = $current[$key]; $hit = $true; break }
            }
        }
        else {
            foreach ($property in $current.PSObject.Properties) {
                if ([string]::Equals($property.Name, $segment, [System.StringComparison]::OrdinalIgnoreCase)) { $next = $property.Value; $hit = $true; break }
            }
        }
        if (-not $hit) { return [pscustomobject]@{ Found = $false; Value = $null } }
        $current = $next
    }
    [pscustomobject]@{ Found = ($null -ne $current); Value = $current }
}

function Get-TextAt {
    [CmdletBinding()]
    [OutputType([string])]
    param([AllowNull()][object]$InputObject, [Parameter(Mandatory)][string[]]$Path)

    $found = Get-JsonPath -InputObject $InputObject -Path $Path
    if ($found.Found -and $found.Value -is [string]) { return [string]$found.Value }
    $null
}

function ConvertTo-NullableInt {
    # A whole number of any number type (a JSON number arrives as an int, a long or a double), else null.
    [CmdletBinding()]
    [OutputType([object])]
    param([AllowNull()][object]$Value)

    if ($Value -is [int] -or $Value -is [long] -or $Value -is [short] -or $Value -is [byte]) { return [long]$Value }
    if ($Value -is [double] -or $Value -is [float] -or $Value -is [decimal]) {
        $number = [double]$Value
        if ([double]::IsFinite($number) -and [System.Math]::Floor($number) -eq $number -and [System.Math]::Abs($number) -lt 1e15) { return [long]$number }
    }
    $null
}

function Get-MappedState {
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)][System.Collections.Generic.Dictionary[string, string]]$Map,
        [AllowNull()][string]$Text
    )

    if ([string]::IsNullOrWhiteSpace($Text)) { return 'Unknown' }
    $mapped = $null
    if ($Map.TryGetValue($Text.Trim(), [ref]$mapped)) { return $mapped }
    'Unknown'
}

function ConvertTo-VaultIdPart {
    # The parts of a vault resource id, or $null when the text is not the id of a Recovery Services or Backup vault.
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([AllowNull()][object]$Id)

    if ($Id -isnot [string] -or -not $script:AsciiPattern.IsMatch($Id)) { return $null }
    $match = $script:VaultIdPattern.Match($Id)
    if (-not $match.Success) { return $null }
    $kindKey = $match.Groups['kind'].Value
    $kind = $script:KindTable[$kindKey]
    [pscustomobject]@{
        Id           = $Id
        Key          = $Id.ToLowerInvariant()
        Subscription = $match.Groups['sub'].Value.ToLowerInvariant()
        Group        = $match.Groups['group'].Value
        Name         = $match.Groups['name'].Value
        Kind         = $kind.Kind
        Type         = $kind.Type
        GuardVersion = $kind.GuardApiVersion
    }
}

# ---- the arguments ----

function Get-FactSetting {
    # Validates the context and the options and returns what the reader needs. A value that is not valid is refused with VaultReadError.
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][pscustomobject]$Context,
        [Parameter(Mandatory)][hashtable]$Options
    )

    $runId = (Get-JsonPath -InputObject $Context -Path @('RunId')).Value
    if ($runId -isnot [string] -or [string]::IsNullOrWhiteSpace($runId) -or $runId.Length -gt 200) {
        throw (New-VaultReadError -Message 'The context needs a RunId that is text and not blank.')
    }
    $subscription = (Get-JsonPath -InputObject $Context -Path @('SubscriptionId')).Value
    if ($subscription -isnot [string] -or -not $script:GuidPattern.IsMatch($subscription)) {
        throw (New-VaultReadError -Message 'The context needs a SubscriptionId that is a subscription id.')
    }

    $group = $null
    $groupValue = (Get-JsonPath -InputObject $Context -Path @('SourceCellRg')).Value
    if ($groupValue -is [string] -and -not [string]::IsNullOrWhiteSpace($groupValue)) {
        if (-not $script:AsciiPattern.IsMatch($groupValue) -or -not $script:GroupPattern.IsMatch($groupValue)) {
            throw (New-VaultReadError -Message 'The source group of the context holds a character that the reader does not send in a query.')
        }
        if (-not [string]::Equals($groupValue, $script:PlaceholderSourceGroup, [System.StringComparison]::OrdinalIgnoreCase)) { $group = $groupValue }
    }

    $vaultIds = $null
    $maxVaults = $script:DefaultMaxVaults
    foreach ($key in @($Options.Keys)) {
        $name = [string]$key
        if ([string]::Equals($name, 'vaultIds', [System.StringComparison]::OrdinalIgnoreCase) -and $null -ne $Options[$key]) {
            $list = $Options[$key]
            if ($list -is [string] -or $list -is [System.Collections.IDictionary] -or $list -isnot [System.Collections.IEnumerable]) { throw (New-VaultReadError -Message 'The option vaultIds is a list of vault resource ids.') }
            $parts = [System.Collections.Generic.List[object]]::new()
            $seen = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
            foreach ($item in $list) {
                $part = ConvertTo-VaultIdPart -Id $item
                if ($null -eq $part) { throw (New-VaultReadError -Message 'The option vaultIds holds a value that is not the resource id of a vault.') }
                if ($seen.Add($part.Id)) { $parts.Add($part) }
            }
            if ($parts.Count -eq 0) { throw (New-VaultReadError -Message 'The option vaultIds holds no vault.') }
            $vaultIds = $parts.ToArray()
        }
        elseif ([string]::Equals($name, 'maxVaults', [System.StringComparison]::OrdinalIgnoreCase) -and $null -ne $Options[$key]) {
            $number = ConvertTo-NullableInt -Value $Options[$key]
            if ($null -eq $number -or $number -lt 1 -or $number -gt $script:MaxVaultsLimit) {
                throw (New-VaultReadError -Message "The option maxVaults is a whole number from 1 to $($script:MaxVaultsLimit).")
            }
            $maxVaults = [int]$number
        }
    }
    [pscustomobject]@{ RunId = $runId; SubscriptionId = $subscription.ToLowerInvariant(); SourceGroup = $group; VaultPart = $vaultIds; MaxVaults = $maxVaults }
}

# ---- Resource Graph: the discovery and the rows ----

function New-VaultQuery {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
    [CmdletBinding()]
    [OutputType([string])]
    param([string[]]$Id = @())

    $lines = [System.Collections.Generic.List[string]]::new()
    $lines.Add('resources')
    $lines.Add("| where type =~ 'microsoft.recoveryservices/vaults' or type =~ 'microsoft.dataprotection/backupvaults'")
    if (@($Id).Count -gt 0) { $lines.Add('| where id in~ (' + ((@($Id) | ForEach-Object { "'" + $_ + "'" }) -join ', ') + ')') }
    $lines.Add('| project id, name, type, location, subscriptionId, properties')
    $lines.Add('| order by id asc')
    $lines -join "`n"
}

function New-ItemQuery {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][string]$Group)

    $needle = "'/resourceGroups/" + $Group + "/'"
    @(
        'recoveryservicesresources'
        "| where (type =~ 'microsoft.recoveryservices/vaults/backupfabrics/protectioncontainers/protecteditems' and tostring(properties.sourceResourceId) contains $needle)"
        "    or (type =~ 'microsoft.dataprotection/backupvaults/backupinstances' and tostring(properties.dataSourceInfo.resourceID) contains $needle)"
        '| project id'
    ) -join "`n"
}

$script:PolicyQuery = @(
    'recoveryservicesresources'
    "| where type =~ 'microsoft.recoveryservices/vaults/backuppolicies' or type =~ 'microsoft.dataprotection/backupvaults/backuppolicies'"
    '| project id, properties'
) -join "`n"

function Invoke-GraphRead {
    # One Resource Graph query in one subscription. A failure comes back as a token and never as an exception (an unexpected kind of error excepted).
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][pscustomobject]$Context,
        [Parameter(Mandatory)][string]$Subscription,
        [Parameter(Mandatory)][string]$Query
    )

    try {
        $answer = Invoke-ScanAzGraph -Context $Context -SubscriptionId $Subscription -Query $Query
        [pscustomobject]@{ Row = @($answer.Rows); Truncated = [bool]$answer.Truncated; Token = $null }
    }
    catch {
        [pscustomobject]@{ Row = @(); Truncated = $false; Token = (Get-FailureToken -ErrorRecord $_) }
    }
}

function Get-ItemVaultId {
    # The ids of the vaults that hold the items of a list of Resource Graph rows. A soft-deleted vault and the unified items of other services have
    # no vault of the two types in their id and give nothing.
    [CmdletBinding()]
    [OutputType([string[]])]
    param([AllowNull()][object[]]$Row)

    $found = [System.Collections.Generic.Dictionary[string, string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    # The loop variable has its own name: $row would be the typed parameter Row (variable names ignore case) and would turn each item into a list.
    foreach ($item in @($Row)) {
        $itemId = (Get-JsonPath -InputObject $item -Path @('id')).Value
        if ($itemId -isnot [string] -or -not $script:AsciiPattern.IsMatch($itemId)) { continue }
        $match = $script:VaultPrefixPattern.Match($itemId)
        if ($match.Success) { $found[$match.Groups['id'].Value] = $match.Groups['id'].Value }
    }
    [string[]]@($found.Values)
}

# ---- policies ----

function ConvertTo-IsoDay {
    [CmdletBinding()]
    [OutputType([object])]
    param([AllowNull()][string]$Text)

    if ([string]::IsNullOrEmpty($Text)) { return $null }
    $match = $script:IsoDurationPattern.Match($Text)
    if (-not $match.Success -or $Text.Length -lt 3) { return $null }
    $days = 0L
    $seen = $false
    foreach ($pair in @(@('y', 366), @('m', 31), @('w', 7), @('d', 1))) {
        $group = $match.Groups[[string]$pair[0]]
        if ($group.Success) { $days += [long]$group.Value * [long]$pair[1]; $seen = $true }
    }
    if ($seen) { return $days }
    $null
}

function Get-LargerDay {
    [CmdletBinding()]
    [OutputType([object])]
    param([AllowNull()][object]$Left, [AllowNull()][object]$Right)

    if ($null -eq $Left) { return $Right }
    if ($null -eq $Right) { return $Left }
    if ([long]$Right -gt [long]$Left) { return $Right }
    $Left
}

function Get-PolicyRetentionDay {
    # The longest retention that a policy holds, in days, or $null. It walks the whole policy and reads two shapes: a retentionDuration of a
    # Recovery Services policy ({count, durationType}) and the deleteAfter duration of a Backup vault policy (an ISO 8601 duration).
    [CmdletBinding()]
    [OutputType([object])]
    param([AllowNull()][object]$Node, [int]$Depth = 0)

    if ($null -eq $Node -or $Node -is [string] -or $Node -is [System.ValueType] -or $Depth -gt $script:MaxWalkDepth) { return $null }
    $best = $null
    if ($Node -is [System.Array]) {
        foreach ($item in $Node) { $best = Get-LargerDay -Left $best -Right (Get-PolicyRetentionDay -Node $item -Depth ($Depth + 1)) }
        return $best
    }
    $retention = Get-JsonPath -InputObject $Node -Path @('retentionDuration')
    if ($retention.Found) {
        $count = ConvertTo-NullableInt -Value (Get-JsonPath -InputObject $retention.Value -Path @('count')).Value
        $unit = Get-TextAt -InputObject $retention.Value -Path @('durationType')
        $perUnit = 0
        if ($null -ne $count -and $null -ne $unit -and $script:RetentionUnitDays.TryGetValue($unit.Trim(), [ref]$perUnit) -and $count -ge 0) { $best = Get-LargerDay -Left $best -Right ([long]$count * $perUnit) }
    }
    $deleteAfter = Get-JsonPath -InputObject $Node -Path @('deleteAfter')
    if ($deleteAfter.Found) { $best = Get-LargerDay -Left $best -Right (ConvertTo-IsoDay -Text (Get-TextAt -InputObject $deleteAfter.Value -Path @('duration'))) }
    $children = if ($Node -is [System.Collections.IDictionary]) { @($Node.Values) } else { @($Node.PSObject.Properties | ForEach-Object { $_.Value }) }
    foreach ($child in $children) { $best = Get-LargerDay -Left $best -Right (Get-PolicyRetentionDay -Node $child -Depth ($Depth + 1)) }
    $best
}

# ---- the facts of one vault row ----

function New-ImmutabilityFact {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([Parameter(Mandatory)][string]$State, [AllowNull()][string]$Evidence)

    $fact = [ordered]@{ state = $State; configuration = $null; durationInDays = $null; longestPolicyRetentionDays = $null }
    if (-not [string]::IsNullOrEmpty($Evidence)) { $fact['evidence'] = $Evidence }
    [pscustomobject]$fact
}

function New-UnknownFactSet {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
    [CmdletBinding()]
    [OutputType([System.Collections.Specialized.OrderedDictionary])]
    param()

    [ordered]@{
        immutability             = New-ImmutabilityFact -State 'Unknown' -Evidence $null
        resourceGuard            = [pscustomobject][ordered]@{ state = 'Unknown'; isolation = 'unknown' }
        softDelete               = [pscustomobject][ordered]@{ state = 'Unknown'; retentionDays = $null; previewRegion = $false }
        cmk                      = [pscustomobject][ordered]@{ keySource = 'Unknown'; infrastructureEncryption = $null }
        publicAccess             = 'Unknown'
        privateEndpoint          = [pscustomobject][ordered]@{ supported = $null; approvedCount = $null }
        redundancy               = 'Unknown'
        crossRegionRestore       = 'Unknown'
        crossSubscriptionRestore = 'Unknown'
    }
}

function Get-ImmutabilityFact {
    # state from securitySettings.immutabilitySettings.state; an absent member of a vault that was read successfully is Disabled, evidence absent.
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([Parameter(Mandatory)][object]$Properties)

    $text = Get-TextAt -InputObject $Properties -Path @('securitySettings', 'immutabilitySettings', 'state')
    if ($null -ne $text) { return (New-ImmutabilityFact -State (Get-MappedState -Map $script:ImmutabilityMap -Text $text) -Evidence 'read') }
    $security = Get-JsonPath -InputObject $Properties -Path @('securitySettings')
    $provisioning = Get-TextAt -InputObject $Properties -Path @('provisioningState')
    if ($security.Found -and [string]::Equals($provisioning, 'Succeeded', [System.StringComparison]::OrdinalIgnoreCase)) { return (New-ImmutabilityFact -State 'Disabled' -Evidence 'absent') }
    New-ImmutabilityFact -State 'Unknown' -Evidence $null
}

function Get-FactSetFromProperty {
    # The facts of a vault row, by the kind of vault; the facts of the Resource Guard and the policy retention are added afterwards.
    [CmdletBinding()]
    [OutputType([System.Collections.Specialized.OrderedDictionary])]
    param(
        [Parameter(Mandatory)][object]$Properties,
        [Parameter(Mandatory)][string]$Kind,
        [AllowNull()][string]$Location
    )

    $facts = New-UnknownFactSet
    $facts['immutability'] = Get-ImmutabilityFact -Properties $Properties

    if ($Kind -ceq 'RecoveryServices') {
        $retention = ConvertTo-NullableInt -Value (Get-JsonPath -InputObject $Properties -Path @('securitySettings', 'softDeleteSettings', 'softDeleteRetentionPeriodInDays')).Value
        $facts['softDelete'] = [pscustomobject][ordered]@{
            state         = Get-MappedState -Map $script:SoftDeleteMap -Text (Get-TextAt -InputObject $Properties -Path @('securitySettings', 'softDeleteSettings', 'softDeleteState'))
            retentionDays = $retention
            previewRegion = $false
        }

        $encryption = Get-JsonPath -InputObject $Properties -Path @('encryption')
        if ($encryption.Found) {
            $keyUri = Get-TextAt -InputObject $Properties -Path @('encryption', 'keyVaultProperties', 'keyUri')
            $source = if ([string]::IsNullOrWhiteSpace($keyUri)) { 'PlatformManaged' } else { 'CustomerManaged' }
            $facts['cmk'] = [pscustomobject][ordered]@{
                keySource                = $source
                infrastructureEncryption = (ConvertTo-FlagOrNull -Text (Get-TextAt -InputObject $Properties -Path @('encryption', 'infrastructureEncryption')))
                evidence                 = 'read'
            }
        }
        else { $facts['cmk'] = [pscustomobject][ordered]@{ keySource = 'PlatformManaged'; infrastructureEncryption = $null; evidence = 'absent' } }

        $facts['publicAccess'] = Get-MappedState -Map $script:PublicAccessMap -Text (Get-TextAt -InputObject $Properties -Path @('publicNetworkAccess'))

        $connections = Get-JsonPath -InputObject $Properties -Path @('privateEndpointConnections')
        if ($connections.Found -and $connections.Value -is [System.Array]) {
            $approved = 0
            foreach ($connection in $connections.Value) {
                $status = Get-TextAt -InputObject $connection -Path @('properties', 'privateLinkServiceConnectionState', 'status')
                if ([string]::Equals($status, 'Approved', [System.StringComparison]::OrdinalIgnoreCase)) { $approved++ }
            }
            $facts['privateEndpoint'] = [pscustomobject][ordered]@{ supported = $true; approvedCount = $approved; evidence = 'read' }
        }
        else { $facts['privateEndpoint'] = [pscustomobject][ordered]@{ supported = $true; approvedCount = 0; evidence = 'absent' } }

        $facts['redundancy'] = Get-MappedState -Map $script:RedundancyMap -Text (Get-TextAt -InputObject $Properties -Path @('redundancySettings', 'standardTierStorageRedundancy'))
        $facts['crossRegionRestore'] = Get-MappedState -Map $script:CrossRegionMap -Text (Get-TextAt -InputObject $Properties -Path @('redundancySettings', 'crossRegionRestore'))
        $facts['crossSubscriptionRestore'] = Get-MappedState -Map $script:CrossSubscriptionMap -Text (Get-TextAt -InputObject $Properties -Path @('restoreSettings', 'crossSubscriptionRestoreSettings', 'crossSubscriptionRestoreState'))
        return $facts
    }

    $region = if ($null -eq $Location) { '' } else { ($Location -replace '\s', '').ToLowerInvariant() }
    $facts['softDelete'] = [pscustomobject][ordered]@{
        state         = Get-MappedState -Map $script:SoftDeleteMap -Text (Get-TextAt -InputObject $Properties -Path @('securitySettings', 'softDeleteSettings', 'state'))
        retentionDays = ConvertTo-NullableInt -Value (Get-JsonPath -InputObject $Properties -Path @('securitySettings', 'softDeleteSettings', 'retentionDurationInDays')).Value
        previewRegion = ($script:BackupVaultSoftDeleteGaRegion -cnotcontains $region)
    }
    $encryptionSettings = Get-JsonPath -InputObject $Properties -Path @('securitySettings', 'encryptionSettings')
    if ($encryptionSettings.Found) {
        $facts['cmk'] = [pscustomobject][ordered]@{
            keySource                = Get-MappedState -Map $script:BackupKeyMap -Text (Get-TextAt -InputObject $encryptionSettings.Value -Path @('state'))
            infrastructureEncryption = (ConvertTo-FlagOrNull -Text (Get-TextAt -InputObject $encryptionSettings.Value -Path @('infrastructureEncryption')))
            evidence                 = 'read'
        }
    }
    else { $facts['cmk'] = [pscustomobject][ordered]@{ keySource = 'PlatformManaged'; infrastructureEncryption = $null; evidence = 'absent' } }
    $facts['publicAccess'] = 'NotApplicable'
    $facts['privateEndpoint'] = [pscustomobject][ordered]@{ supported = $false; approvedCount = 0 }

    $storage = Get-JsonPath -InputObject $Properties -Path @('storageSettings')
    if ($storage.Found -and $storage.Value -is [System.Array] -and @($storage.Value).Count -gt 0) {
        $chosen = @($storage.Value)[0]
        foreach ($candidate in @($storage.Value)) {
            if ([string]::Equals((Get-TextAt -InputObject $candidate -Path @('datastoreType')), 'VaultStore', [System.StringComparison]::OrdinalIgnoreCase)) { $chosen = $candidate; break }
        }
        $facts['redundancy'] = Get-MappedState -Map $script:RedundancyMap -Text (Get-TextAt -InputObject $chosen -Path @('type'))
    }
    $facts['crossRegionRestore'] = Get-MappedState -Map $script:CrossRegionMap -Text (Get-TextAt -InputObject $Properties -Path @('featureSettings', 'crossRegionRestoreSettings', 'state'))
    $facts['crossSubscriptionRestore'] = Get-MappedState -Map $script:CrossSubscriptionMap -Text (Get-TextAt -InputObject $Properties -Path @('featureSettings', 'crossSubscriptionRestoreSettings', 'state'))
    $facts
}

function ConvertTo-FlagOrNull {
    [CmdletBinding()]
    [OutputType([object])]
    param([AllowNull()][string]$Text)

    if ([string]::IsNullOrWhiteSpace($Text)) { return $null }
    $mapped = $null
    if ($script:EnabledFlagMap.TryGetValue($Text.Trim(), [ref]$mapped)) { return [string]::Equals($mapped, 'true', [System.StringComparison]::Ordinal) }
    $null
}

# ---- the Resource Guard of a vault ----

function Get-CallerSubscription {
    # The subscriptions that the caller can list, read once for a whole call (the holder is filled the first time it is needed).
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][pscustomobject]$Context,
        [Parameter(Mandatory)][pscustomobject]$Holder
    )

    if ($Holder.Loaded) { return $Holder }
    $Holder.Loaded = $true
    try {
        $answer = Invoke-ScanAzRest -Context $Context -Uri ('{0}/subscriptions?api-version={1}' -f $script:ArmHost, $script:SubscriptionListApiVersion)
        $value = Get-JsonPath -InputObject $answer -Path @('value')
        if (-not $value.Found -or $value.Value -isnot [System.Array]) { $Holder.Token = $script:ReasonEngineError; return $Holder }
        foreach ($entry in $value.Value) {
            $id = Get-TextAt -InputObject $entry -Path @('subscriptionId')
            if ($null -ne $id -and $script:GuidPattern.IsMatch($id)) { $null = $Holder.Id.Add($id.ToLowerInvariant()) }
        }
        $Holder.HasMore = (Get-JsonPath -InputObject $answer -Path @('nextLink')).Found
    }
    catch { $Holder.Token = Get-FailureToken -ErrorRecord $_ }
    $Holder
}

function Get-GuardFromProperty {
    # What a vault row says about its Resource Guard, used only when the proxy list cannot be read: a Recovery Services vault says multiUserAuthorization,
    # a Backup vault isVaultProtectedByResourceGuard.
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][object]$Properties, [Parameter(Mandatory)][string]$Kind)

    if ($Kind -ceq 'RecoveryServices') {
        $text = Get-TextAt -InputObject $Properties -Path @('securitySettings', 'multiUserAuthorization')
        if ([string]::Equals($text, 'Enabled', [System.StringComparison]::OrdinalIgnoreCase)) { return 'Enabled' }
        if ([string]::Equals($text, 'Disabled', [System.StringComparison]::OrdinalIgnoreCase)) { return 'None' }
        return 'Unknown'
    }
    $flag = (Get-JsonPath -InputObject $Properties -Path @('isVaultProtectedByResourceGuard')).Value
    if ($flag -is [bool]) { if ($flag) { return 'Enabled' } else { return 'None' } }
    'Unknown'
}

function Read-VaultGuard {
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][pscustomobject]$Context,
        [Parameter(Mandatory)][pscustomobject]$Part,
        [Parameter(Mandatory)][string]$VaultId,
        [AllowNull()][object]$Properties,
        [Parameter(Mandatory)][pscustomobject]$Holder
    )

    $uri = '{0}{1}/backupResourceGuardProxies?api-version={2}' -f $script:ArmHost, $VaultId, $Part.GuardVersion
    try { $answer = Invoke-ScanAzRest -Context $Context -Uri $uri }
    catch {
        $token = Get-FailureToken -ErrorRecord $_
        return [pscustomobject]@{ State = (Get-GuardFromProperty -Properties $Properties -Kind $Part.Kind); Isolation = 'unknown'; Token = $token }
    }
    $list = Get-JsonPath -InputObject $answer -Path @('value')
    if (-not $list.Found -or $list.Value -isnot [System.Array]) {
        return [pscustomobject]@{ State = (Get-GuardFromProperty -Properties $Properties -Kind $Part.Kind); Isolation = 'unknown'; Token = $script:ReasonEngineError }
    }
    $proxy = @($list.Value)
    if ($proxy.Count -eq 0) { return [pscustomobject]@{ State = 'None'; Isolation = 'unknown'; Token = $null } }

    $guardId = $null
    foreach ($item in $proxy) {
        $candidate = Get-TextAt -InputObject $item -Path @('properties', 'resourceGuardResourceId')
        if ($null -ne $candidate -and $script:AsciiPattern.IsMatch($candidate) -and $script:GuardSubscriptionPattern.IsMatch($candidate)) { $guardId = $candidate; break }
    }
    if ($null -eq $guardId) { return [pscustomobject]@{ State = 'Enabled'; Isolation = 'unknown'; Token = $null } }
    $guardSubscription = $script:GuardSubscriptionPattern.Match($guardId).Groups['sub'].Value.ToLowerInvariant()
    if ([string]::Equals($guardSubscription, $Part.Subscription, [System.StringComparison]::Ordinal)) { return [pscustomobject]@{ State = 'Enabled'; Isolation = 'same-subscription'; Token = $null } }

    $callerList = Get-CallerSubscription -Context $Context -Holder $Holder
    if ($null -ne $callerList.Token) { return [pscustomobject]@{ State = 'Enabled'; Isolation = 'unknown'; Token = $callerList.Token } }
    if ($callerList.Id.Contains($guardSubscription)) { return [pscustomobject]@{ State = 'Enabled'; Isolation = 'different-subscription'; Token = $null } }
    # A list that has a continuation cannot be followed (the wrapper refuses the ampersand of the link), so a subscription that is not on the first
    # page is not known to be missing.
    if ($callerList.HasMore) { return [pscustomobject]@{ State = 'Enabled'; Isolation = 'unknown'; Token = $null } }
    [pscustomobject]@{ State = 'Enabled'; Isolation = 'different-tenant-inferred'; Token = $null }
}

# ---- one read of the whole scope ----

function Add-Token {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
    [CmdletBinding()]
    param([Parameter(Mandatory)][AllowEmptyCollection()][System.Collections.Generic.List[string]]$List, [AllowNull()][string]$Token)

    if (-not [string]::IsNullOrEmpty($Token) -and -not $List.Contains($Token)) { $List.Add($Token) }
}

function New-VaultEntry {
    # One vault of the result. A part with no row is a vault that the caller cannot see (or that is gone): its facts are Unknown.
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][pscustomobject]$Part,
        [AllowNull()][object]$Row,
        [Parameter(Mandatory)][AllowEmptyCollection()][System.Collections.Generic.List[string]]$Token,
        [Parameter(Mandatory)][pscustomobject]$Context,
        [Parameter(Mandatory)][pscustomobject]$Holder,
        [AllowNull()][object]$PolicyDay
    )

    $id = $Part.Id
    $name = $Part.Name
    $location = $null
    $facts = New-UnknownFactSet
    if ($null -ne $Row) {
        $rowId = (Get-JsonPath -InputObject $Row -Path @('id')).Value
        if ($rowId -is [string]) { $id = $rowId }
        $rowName = (Get-JsonPath -InputObject $Row -Path @('name')).Value
        if ($rowName -is [string]) { $name = $rowName }
        $rowLocation = (Get-JsonPath -InputObject $Row -Path @('location')).Value
        if ($rowLocation -is [string]) { $location = $rowLocation }
        $properties = (Get-JsonPath -InputObject $Row -Path @('properties')).Value
        if ($null -eq $properties -or $properties -is [string] -or $properties -is [System.ValueType]) { Add-Token -List $Token -Token $script:ReasonEngineError }
        else {
            $facts = Get-FactSetFromProperty -Properties $properties -Kind $Part.Kind -Location $location
            $guard = Read-VaultGuard -Context $Context -Part $Part -VaultId $id -Properties $properties -Holder $Holder
            $facts['resourceGuard'] = [pscustomobject][ordered]@{ state = $guard.State; isolation = $guard.Isolation }
            Add-Token -List $Token -Token $guard.Token
            if ($null -ne $PolicyDay) { $facts['immutability'].longestPolicyRetentionDays = [long]$PolicyDay }
        }
    }
    [pscustomobject][ordered]@{
        id             = $id
        name           = $name
        type           = $Part.Type
        location       = $location
        subscriptionId = $Part.Subscription
        facts          = [pscustomobject]$facts
        readErrors     = [string[]]$Token.ToArray()
    }
}

function New-VaultCoverage {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][string]$State,
        [AllowNull()][string]$Reason,
        [int]$Total,
        [int]$Inspected,
        [int]$Skipped,
        [int]$TimedOut,
        [int]$Failed
    )

    $fraction = 0.0
    if ($State -ceq 'complete') { $fraction = 1.0 }
    elseif ($State -ceq 'partial' -and $Total -gt 0) { $fraction = [System.Math]::Min(1.0, [double]$Inspected / [double]$Total) }
    $coverage = [ordered]@{ state = $State }
    if (-not [string]::IsNullOrEmpty($Reason)) { $coverage['reason'] = $Reason }
    $coverage['scope'] = [pscustomobject][ordered]@{ unit = 'vaults'; total = $Total; inspected = $Inspected; skipped = $Skipped; timedOut = $TimedOut; failed = $Failed }
    $coverage['fraction'] = $fraction
    [pscustomobject]$coverage
}

function New-UnavailableResult {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([Parameter(Mandatory)][string]$Reason)

    [pscustomobject][ordered]@{ vaults = [object[]]@(); coverage = (New-VaultCoverage -State 'unavailable' -Reason $Reason -Total 0 -Inspected 0 -Skipped 0 -TimedOut 0 -Failed 0) }
}

function Read-VaultFactSet {
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][pscustomobject]$Context,
        [Parameter(Mandatory)][pscustomobject]$Setting
    )

    $truncated = $false

    # 1. The vaults in scope, as parts of a resource id.
    $parts = $null
    $rowByKey = [System.Collections.Generic.Dictionary[string, object]]::new([System.StringComparer]::OrdinalIgnoreCase)
    $subscriptionMode = $false
    if ($null -ne $Setting.VaultPart) { $parts = @($Setting.VaultPart) }
    elseif ($null -ne $Setting.SourceGroup) {
        $items = Invoke-GraphRead -Context $Context -Subscription $Setting.SubscriptionId -Query (New-ItemQuery -Group $Setting.SourceGroup)
        if ($null -ne $items.Token) { return (New-UnavailableResult -Reason $items.Token) }
        $truncated = $items.Truncated
        $parts = @(Get-ItemVaultId -Row $items.Row | ForEach-Object { ConvertTo-VaultIdPart -Id $_ } | Where-Object { $null -ne $_ })
    }
    else {
        $subscriptionMode = $true
        $all = Invoke-GraphRead -Context $Context -Subscription $Setting.SubscriptionId -Query (New-VaultQuery)
        if ($null -ne $all.Token) { return (New-UnavailableResult -Reason $all.Token) }
        $truncated = $all.Truncated
        $parts = @()
        foreach ($row in $all.Row) {
            $part = ConvertTo-VaultIdPart -Id (Get-JsonPath -InputObject $row -Path @('id')).Value
            if ($null -eq $part) { continue }
            $rowByKey[$part.Key] = $row
            $parts += $part
        }
    }
    if (@($parts).Count -eq 0) {
        if ($truncated) { return (New-UnavailableResult -Reason $script:ReasonTimeout) }
        return (New-UnavailableResult -Reason $script:ReasonNoVaults)
    }

    # 2. Id order (ordinal, on the lower-case id) and the cap.
    $unique = [System.Collections.Generic.Dictionary[string, object]]::new([System.StringComparer]::OrdinalIgnoreCase)
    foreach ($part in $parts) { $unique[$part.Key] = $part }
    $keys = [string[]]@($unique.Keys)
    [System.Array]::Sort($keys, [System.StringComparer]::Ordinal)
    $total = $keys.Count
    $selectedKey = [string[]]@($keys | Select-Object -First ([System.Math]::Min($total, $Setting.MaxVaults)))
    $skipped = $total - $selectedKey.Count
    $selected = @($selectedKey | ForEach-Object { $unique[$_] })

    # 3. The rows and the policies, one query of each for every subscription that holds a selected vault.
    $groupToken = [System.Collections.Generic.Dictionary[string, string]]::new([System.StringComparer]::Ordinal)
    $policyDay = [System.Collections.Generic.Dictionary[string, object]]::new([System.StringComparer]::OrdinalIgnoreCase)
    $policyToken = [System.Collections.Generic.Dictionary[string, string]]::new([System.StringComparer]::Ordinal)
    $groupTruncated = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
    foreach ($subscription in @($selected | ForEach-Object { $_.Subscription } | Sort-Object -Unique)) {
        $inSubscription = @($selected | Where-Object { [string]::Equals($_.Subscription, $subscription, [System.StringComparison]::Ordinal) })
        if (-not $subscriptionMode) {
            $read = Invoke-GraphRead -Context $Context -Subscription $subscription -Query (New-VaultQuery -Id @($inSubscription | ForEach-Object { $_.Id }))
            if ($null -ne $read.Token) { $groupToken[$subscription] = $read.Token }
            if ($read.Truncated) { $null = $groupTruncated.Add($subscription) }
            foreach ($row in $read.Row) {
                $rowPart = ConvertTo-VaultIdPart -Id (Get-JsonPath -InputObject $row -Path @('id')).Value
                if ($null -ne $rowPart) { $rowByKey[$rowPart.Key] = $row }
            }
        }
        if ($groupToken.ContainsKey($subscription)) { continue }
        $policies = Invoke-GraphRead -Context $Context -Subscription $subscription -Query $script:PolicyQuery
        if ($null -ne $policies.Token) { $policyToken[$subscription] = $policies.Token; continue }
        if ($policies.Truncated) { $policyToken[$subscription] = $script:ReasonTimeout }
        foreach ($row in $policies.Row) {
            $policyId = (Get-JsonPath -InputObject $row -Path @('id')).Value
            if ($policyId -isnot [string] -or -not $script:AsciiPattern.IsMatch($policyId)) { continue }
            $prefix = $script:VaultPrefixPattern.Match($policyId)
            if (-not $prefix.Success) { continue }
            $days = Get-PolicyRetentionDay -Node (Get-JsonPath -InputObject $row -Path @('properties')).Value
            $key = $prefix.Groups['id'].Value
            $existing = $null
            $null = $policyDay.TryGetValue($key, [ref]$existing)
            $policyDay[$key] = Get-LargerDay -Left $existing -Right $days
        }
    }

    # 4. The vaults, in id order.
    $holder = [pscustomobject]@{ Loaded = $false; Id = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal); HasMore = $false; Token = $null }
    $entry = [System.Collections.Generic.List[object]]::new()
    foreach ($part in $selected) {
        $token = [System.Collections.Generic.List[string]]::new()
        $row = $null
        if (-not $rowByKey.TryGetValue($part.Key, [ref]$row)) {
            $row = $null
            if ($groupToken.ContainsKey($part.Subscription)) { Add-Token -List $token -Token $groupToken[$part.Subscription] }
            elseif ($groupTruncated.Contains($part.Subscription)) { Add-Token -List $token -Token $script:ReasonTimeout }
            else { Add-Token -List $token -Token $script:ReasonRbac }
        }
        elseif ($policyToken.ContainsKey($part.Subscription)) { Add-Token -List $token -Token $policyToken[$part.Subscription] }
        $day = $null
        $null = $policyDay.TryGetValue($part.Key, [ref]$day)
        $entry.Add((New-VaultEntry -Part $part -Row $row -Token $token -Context $Context -Holder $holder -PolicyDay $day))
    }

    # 5. The coverage: complete only when every vault in scope was read, and no entry on any vault.
    $timedOut = 0
    $failed = 0
    $hasRbac = $false
    $hasEngine = $false
    foreach ($vault in $entry) {
        $tokens = @($vault.readErrors)
        if ($tokens.Count -eq 0) { continue }
        if ($tokens -ccontains $script:ReasonTimeout) { $timedOut++ } else { $failed++ }
        if ($tokens -ccontains $script:ReasonRbac) { $hasRbac = $true }
        if ($tokens -ccontains $script:ReasonEngineError) { $hasEngine = $true }
    }
    $inspected = $entry.Count - $timedOut - $failed
    $hasTimeout = ($timedOut -gt 0) -or $truncated -or ($groupTruncated.Count -gt 0)
    $state = 'complete'
    $reason = $null
    if ($hasTimeout -or $failed -gt 0 -or $timedOut -gt 0 -or $skipped -gt 0) {
        $state = 'partial'
        if ($hasTimeout) { $reason = $script:ReasonTimeout }
        elseif ($hasRbac) { $reason = $script:ReasonRbac }
        elseif ($hasEngine) { $reason = $script:ReasonEngineError }
        else { $reason = $script:ReasonVaultLimit }
    }
    [pscustomobject][ordered]@{
        vaults   = [object[]]$entry.ToArray()
        coverage = (New-VaultCoverage -State $state -Reason $reason -Total $total -Inspected $inspected -Skipped $skipped -TimedOut $timedOut -Failed $failed)
    }
}

# ---- one read for each RunId ----

function Copy-FactValue {
    # A deep copy of a result: objects, lists and scalars. The caller of Get-VaultFacts may change what it gets without changing what others get.
    [CmdletBinding()]
    [OutputType([object])]
    param([AllowNull()][object]$Value)

    if ($null -eq $Value -or $Value -is [string] -or $Value -is [System.ValueType]) { return $Value }
    if ($Value -is [System.Array]) {
        $items = [System.Collections.Generic.List[object]]::new()
        foreach ($item in $Value) { $items.Add((Copy-FactValue -Value $item)) }
        if ($Value -is [string[]]) { return , [string[]]$items.ToArray() }
        return , [object[]]$items.ToArray()
    }
    $copy = [ordered]@{}
    foreach ($property in $Value.PSObject.Properties) { $copy[$property.Name] = Copy-FactValue -Value $property.Value }
    [pscustomobject]$copy
}

function Test-ResultHasTimeout {
    [CmdletBinding()]
    [OutputType([bool])]
    param([Parameter(Mandatory)][pscustomobject]$Result)

    $coverage = $Result.coverage
    if ($coverage.PSObject.Properties['reason'] -and [string]::Equals([string]$coverage.reason, $script:ReasonTimeout, [System.StringComparison]::Ordinal)) { return $true }
    foreach ($vault in @($Result.vaults)) { if (@($vault.readErrors) -ccontains $script:ReasonTimeout) { return $true } }
    $false
}

function Set-RememberedFact {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$RunId, [Parameter(Mandatory)][pscustomobject]$Result)

    if (-not $script:FactMemo.ContainsKey($RunId)) { $script:FactMemoOrder.Enqueue($RunId) }
    $script:FactMemo[$RunId] = Copy-FactValue -Value $Result
    while ($script:FactMemoOrder.Count -gt $script:MemoLimit) { $null = $script:FactMemo.Remove($script:FactMemoOrder.Dequeue()) }
}

function Get-VaultFacts {
    <#
    .SYNOPSIS
        The facts of the Recovery Services and Backup vaults in scope, read once for each run.

    .DESCRIPTION
        See the module help for the scope, the shapes, the reading rules and the failures. Only GET and the query POST of Resource Graph are sent.
        A denied read adds the entry rbac to that vault and never throws.

    .PARAMETER Context
        The StageContext of the run. RunId and SubscriptionId are needed; SourceCellRg and DeadlineUtc are read when the context has them.

    .PARAMETER Options
        The options of the module's entry. vaultIds (a list of vault resource ids) and maxVaults (1 to 100, default 25) are the reader's own; any
        other member is ignored.

    .OUTPUTS
        A [pscustomobject] with vaults (an array) and coverage (state, reason when not complete, scope in the unit vaults, fraction).

    .EXAMPLE
        $facts = Get-VaultFacts -Context $Context -Options $Options
        if ($facts.coverage.state -ceq 'unavailable') { return }
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseSingularNouns', '', Justification = 'PIF-1 of the posture interface table names the function Get-VaultFacts.')]
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][pscustomobject]$Context,
        [hashtable]$Options = @{}
    )

    $setting = Get-FactSetting -Context $Context -Options $Options
    $remembered = $null
    if ($script:FactMemo.TryGetValue($setting.RunId, [ref]$remembered)) { return (Copy-FactValue -Value $remembered) }
    $result = Read-VaultFactSet -Context $Context -Setting $setting
    if (-not (Test-ResultHasTimeout -Result $result)) { Set-RememberedFact -RunId $setting.RunId -Result $result }
    Copy-FactValue -Value $result
}

Export-ModuleMember -Function Get-VaultFacts
