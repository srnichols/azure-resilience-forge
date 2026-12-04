#Requires -Version 7.4

<#
.SYNOPSIS
    The run and expiry tags of a drill and their one mapping to blob container metadata.

.DESCRIPTION
    Get-ForgeRunTag is the one writer of the tags that every resource Forge creates for a run carries: drillId (the key that the
    provenance proofs of the cleanup executor read) and forge-drill-id (the key that Assert-NoOrphans.ps1 queries), both with the same run
    id, forge-ttl-minutes and forge-expires-utc (the instant plus the TTL, as yyyy-MM-ddTHH:mm:ssZ), and the informational forge-role and
    forge-lab when they are given. Every value is a string, so the map goes to the CLI or to a Bicep object as it is.

    Test-ForgeRunTag is the pure proof that a tag set belongs to one run. Assert-OrchestratedRunId is the stricter rule of an orchestrated
    drill (dr-<yyyyMMdd>-<8 hex digits>, lower case, ASCII digits, nothing after the last character).

    A blob container accepts a metadata name that is ASCII letters, digits and underscores, never a hyphen. ConvertTo-ContainerMetadata is
    the one place where a run tag becomes container metadata: each tag name has one pinned metadata name (drillId stays, every other name
    replaces its hyphens by underscores), forge-drill-id is accepted and dropped, any other key is refused, and so is a value that is not a
    string of printable ASCII. Assert-ContainerMetadataName is the rule of a name. The table below is checked against the committed fixture
    tests/stage-framework/fixtures/restore/restore-surface.json, which holds the pinned map.

    The module is pure: it calls no Azure, reads no file and keeps no state that a caller can change. Every comparison is ordinal, so a
    character that only looks like another (a zero-width space, a soft hyphen, the Kelvin sign) never passes for it. It throws only these
    typed errors (throw <ErrorRecord>, so the FullyQualifiedErrorId is the name), none with the refused value in its message:

        ContainerMetadataNameInvalid   Reason invalid-name, unknown-key, duplicate-name, non-string-value or non-ascii-value, and Key, the
                                       name or tag that was refused, shown with anything but printable ASCII as ?
        OrchestratedRunIdError         the run id is not an orchestrated drill id

    The module is ASCII.
#>

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

# Typed errors: one exception class for each name, thrown inside an ErrorRecord whose id is exactly the name. Each class has a guard and an Add-Type of its own:
# a guard vouches for the one name it checks, so a class that another script of the process defined first (a test double defines ContainerMetadataNameInvalid
# alone) must not make this module skip the other one.
if (-not ('ContainerMetadataNameInvalid' -as [type])) {
    Add-Type -TypeDefinition @'
public class ContainerMetadataNameInvalid : System.Exception {
    public string Reason { get; private set; }
    public string Key { get; private set; }
    public ContainerMetadataNameInvalid(string reason, string key, string message) : base(message) { Reason = reason; Key = key; }
}
'@
}
if (-not ('OrchestratedRunIdError' -as [type])) {
    Add-Type -TypeDefinition @'
public class OrchestratedRunIdError : System.Exception { public OrchestratedRunIdError(string message) : base(message) { } }
'@
}

$script:ContainerMetadataMap = [System.Collections.Generic.Dictionary[string, string]]::new([System.StringComparer]::OrdinalIgnoreCase)
$script:ContainerMetadataMap['drillId'] = 'drillId'
$script:ContainerMetadataMap['forge-expires-utc'] = 'forge_expires_utc'
$script:ContainerMetadataMap['forge-ttl-minutes'] = 'forge_ttl_minutes'
$script:ContainerMetadataMap['forge-role'] = 'forge_role'
$script:ContainerMetadataMap['forge-lab'] = 'forge_lab'
$script:ContainerMetadataIgnored = [System.Collections.Generic.HashSet[string]]::new([string[]]@('forge-drill-id'), [System.StringComparer]::OrdinalIgnoreCase)
$script:ExpiryFormat = 'yyyy-MM-dd\THH:mm:ss\Z'
$script:MaxTtlMinutes = 20160

function Get-ShownText {
    <#
    .SYNOPSIS
        A text with anything but printable ASCII shown as ?, cut at 100 characters, so an error never repeats an invisible character.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([AllowNull()][AllowEmptyString()][string]$Text)

    if ([string]::IsNullOrEmpty($Text)) { return '' }
    $shown = [regex]::Replace($Text, '[^\x20-\x7E]', '?')
    if ($shown.Length -gt 100) { $shown = $shown.Substring(0, 100) + '...' }
    $shown
}

function New-ContainerMetadataError {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
    [CmdletBinding()]
    [OutputType([System.Management.Automation.ErrorRecord])]
    param(
        [Parameter(Mandatory)][ValidateSet('invalid-name', 'unknown-key', 'duplicate-name', 'non-string-value', 'non-ascii-value')][string]$Reason,
        [Parameter(Mandatory)][AllowNull()][AllowEmptyString()][string]$Key,
        [Parameter(Mandatory)][string]$Message
    )

    $exception = [ContainerMetadataNameInvalid]::new($Reason, (Get-ShownText -Text $Key), $Message)
    [System.Management.Automation.ErrorRecord]::new($exception, 'ContainerMetadataNameInvalid', [System.Management.Automation.ErrorCategory]::InvalidArgument, $null)
}

function Get-ForgeRunTag {
    <#
    .SYNOPSIS
        The run and expiry tags of one run, every value a string.

    .DESCRIPTION
        Returns a hashtable with drillId and forge-drill-id (the same run id), forge-ttl-minutes and forge-expires-utc, and forge-role and
        forge-lab when they are given. -RunId is 1 to 40 lower-case letters, digits and dashes and starts with a letter or a digit;
        -TtlMinutes is 1 to 20160; -Role and -Lab are 1 to 63 of the same characters. -Now is the instant that the expiry counts from: a UTC
        or a local date and time (a local one is converted), never one of unspecified kind, which could be read an hour off; its fraction of
        a second is dropped, so the expiry is never rounded up. Without -Now the current UTC time is used.
    #>
    [CmdletBinding()]
    [OutputType([hashtable])]
    param(
        [Parameter(Mandatory)][ValidatePattern('^[a-z0-9][a-z0-9-]{0,39}\z', Options = 'None')][string]$RunId,
        [Parameter(Mandatory)][ValidateRange(1, 20160)][int]$TtlMinutes,
        [datetime]$Now,
        [ValidatePattern('^[a-z0-9][a-z0-9-]{0,62}\z', Options = 'None')][string]$Role,
        [ValidatePattern('^[a-z0-9][a-z0-9-]{0,62}\z', Options = 'None')][string]$Lab
    )

    if ($PSBoundParameters.ContainsKey('Now')) {
        if ($Now.Kind -eq [System.DateTimeKind]::Unspecified) {
            throw [System.ArgumentException]::new('Now must be a UTC or a local date and time. One of unspecified kind is refused, because it could be read an hour too early or too late.', 'Now')
        }
        $instant = $Now.ToUniversalTime()
    }
    else { $instant = [datetime]::UtcNow }
    $instant = [datetime]::new($instant.Ticks - ($instant.Ticks % [System.TimeSpan]::TicksPerSecond), [System.DateTimeKind]::Utc)

    $tag = @{
        'drillId'           = $RunId
        'forge-drill-id'    = $RunId
        'forge-ttl-minutes' = $TtlMinutes.ToString([System.Globalization.CultureInfo]::InvariantCulture)
        'forge-expires-utc' = $instant.AddMinutes($TtlMinutes).ToString($script:ExpiryFormat, [System.Globalization.CultureInfo]::InvariantCulture)
    }
    if ($PSBoundParameters.ContainsKey('Role')) { $tag['forge-role'] = $Role }
    if ($PSBoundParameters.ContainsKey('Lab')) { $tag['forge-lab'] = $Lab }
    $tag
}

function Get-RunTagEntry {
    <#
    .SYNOPSIS
        The tags of a dictionary or of a custom object as a case-insensitive dictionary, or $null when there are none to read or two names
        differ only by letter case.
    #>
    [CmdletBinding()]
    param([AllowNull()][object]$RunTag)

    $byName = [System.Collections.Generic.Dictionary[string, object]]::new([System.StringComparer]::OrdinalIgnoreCase)
    if ($RunTag -is [System.Collections.IDictionary]) {
        foreach ($item in $RunTag.GetEnumerator()) {
            if (-not $byName.TryAdd([string]$item.Key, $item.Value)) { return $null }
        }
        return , $byName
    }
    if ($RunTag -is [System.Management.Automation.PSCustomObject]) {
        foreach ($property in $RunTag.PSObject.Properties) {
            if (-not $byName.TryAdd([string]$property.Name, $property.Value)) { return $null }
        }
        return , $byName
    }
    $null
}

function Test-ForgeRunTag {
    <#
    .SYNOPSIS
        Whether a tag set belongs to the run, without throwing.

    .DESCRIPTION
        True only for a set whose drillId equals -RunId (ordinal) and that carries forge-ttl-minutes (1 to 20160) and forge-expires-utc
        (yyyy-MM-ddTHH:mm:ssZ), with forge-role and forge-lab well formed when they are present. When forge-drill-id is present it must
        equal -RunId too. Tag names are read without regard to letter case, as Azure does; two names that differ only by case are
        ambiguous and give false, and so does a value that is not a string. A null or empty -RunId, and anything that is not a dictionary
        or a custom object, give false.
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [Parameter(Mandatory)][AllowNull()][object]$RunTag,
        [Parameter(Mandatory)][AllowNull()][AllowEmptyString()][string]$RunId
    )

    try {
        if ([string]::IsNullOrEmpty($RunId)) { return $false }
        $byName = Get-RunTagEntry -RunTag $RunTag
        if ($null -eq $byName) { return $false }
        foreach ($required in @('drillId', 'forge-ttl-minutes', 'forge-expires-utc')) {
            if (-not $byName.ContainsKey($required)) { return $false }
            if ($byName[$required] -isnot [string]) { return $false }
        }
        if (-not [string]::Equals($byName['drillId'], $RunId, [System.StringComparison]::Ordinal)) { return $false }
        if ($byName.ContainsKey('forge-drill-id')) {
            if ($byName['forge-drill-id'] -isnot [string]) { return $false }
            if (-not [string]::Equals($byName['forge-drill-id'], $RunId, [System.StringComparison]::Ordinal)) { return $false }
        }

        $minutes = [string]$byName['forge-ttl-minutes']
        if ($minutes -cnotmatch '^[0-9]{1,5}\z') { return $false }
        if ([int]$minutes -lt 1 -or [int]$minutes -gt $script:MaxTtlMinutes) { return $false }

        $expires = [string]$byName['forge-expires-utc']
        if ($expires -cnotmatch '^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z\z') { return $false }
        $parsed = [datetime]::MinValue
        $styles = [System.Globalization.DateTimeStyles]::AssumeUniversal -bor [System.Globalization.DateTimeStyles]::AdjustToUniversal
        if (-not [datetime]::TryParseExact($expires, $script:ExpiryFormat, [System.Globalization.CultureInfo]::InvariantCulture, $styles, [ref]$parsed)) { return $false }

        foreach ($optional in @('forge-role', 'forge-lab')) {
            if (-not $byName.ContainsKey($optional)) { continue }
            if ($byName[$optional] -isnot [string]) { return $false }
            if ($byName[$optional] -cnotmatch '^[a-z0-9][a-z0-9-]{0,62}\z') { return $false }
        }
        $true
    }
    catch {
        # A tag set that cannot be read is not proof of anything, and the proof never throws.
        $false
    }
}

function Assert-OrchestratedRunId {
    <#
    .SYNOPSIS
        Returns the run id when it is an orchestrated drill id, and throws OrchestratedRunIdError when it is not.

    .DESCRIPTION
        The rule is ^dr-[0-9]{8}-[0-9a-f]{8} anchored at the very end: lower case, ASCII digits and nothing after the last character
        (not a line feed, not a space). The message names the rule and never the value.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][AllowNull()][AllowEmptyString()][string]$RunId)

    if ($RunId -cnotmatch '^dr-[0-9]{8}-[0-9a-f]{8}\z') {
        $exception = [OrchestratedRunIdError]::new('The run id is not the id of an orchestrated drill. The rule is ^dr-[0-9]{8}-[0-9a-f]{8} followed by the end of the text: lower case, ASCII digits and nothing after the last character.')
        throw [System.Management.Automation.ErrorRecord]::new($exception, 'OrchestratedRunIdError', [System.Management.Automation.ErrorCategory]::InvalidArgument, $null)
    }
    $RunId
}

function Assert-ContainerMetadataName {
    <#
    .SYNOPSIS
        Returns the name when a blob container accepts it as a metadata name, and throws ContainerMetadataNameInvalid when it does not.

    .DESCRIPTION
        The rule is ^[A-Za-z_][A-Za-z0-9_]* anchored at the very end: ASCII letters, digits and underscores, never a hyphen, and not a
        digit first. The exception has the Reason invalid-name and the Key shown with anything but printable ASCII as ?.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][AllowNull()][AllowEmptyString()][string]$Name)

    if ($Name -cnotmatch '^[A-Za-z_][A-Za-z0-9_]*\z') {
        throw (New-ContainerMetadataError -Reason 'invalid-name' -Key $Name -Message ("The container metadata name '{0}' is not valid. A name is ASCII letters, digits and underscores, never a hyphen, and does not start with a digit (^[A-Za-z_][A-Za-z0-9_]*)." -f (Get-ShownText -Text $Name)))
    }
    $Name
}

function ConvertTo-ContainerMetadata {
    <#
    .SYNOPSIS
        A run tag set as the metadata of a blob container.

    .DESCRIPTION
        Each tag name has one pinned metadata name; the result is a new hashtable and nothing the caller holds changes. A tag name is read
        without regard to letter case and written in the pinned spelling. forge-drill-id is accepted and dropped. The refusals are
        ContainerMetadataNameInvalid with the Reason unknown-key (a key that is no run tag, the metadata spelling included),
        non-string-value (a value that is not a string), non-ascii-value (a character outside printable ASCII, 0x20 to 0x7E), invalid-name
        (a pinned name that a container would refuse) and duplicate-name (two tags that map to one name, as two that differ only by letter
        case do). Keys are read in ordinal order so that the first refusal is the same on every run; the message names the key and never
        the value.
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseSingularNouns', '', Justification = 'The name of the function is pinned by the tag contract, and metadata names a set.')]
    [CmdletBinding()]
    [OutputType([hashtable])]
    param([Parameter(Mandatory)][hashtable]$RunTag)

    $byText = [System.Collections.Generic.Dictionary[string, object]]::new([System.StringComparer]::Ordinal)
    foreach ($item in $RunTag.GetEnumerator()) { $byText[[string]$item.Key] = $item.Value }
    [string[]]$names = @($byText.Keys)
    [System.Array]::Sort($names, [System.StringComparer]::Ordinal)

    $result = @{}
    $used = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
    foreach ($name in $names) {
        $dropped = $script:ContainerMetadataIgnored.Contains($name)
        $mapped = $null
        if (-not $dropped -and -not $script:ContainerMetadataMap.TryGetValue($name, [ref]$mapped)) {
            throw (New-ContainerMetadataError -Reason 'unknown-key' -Key $name -Message ("The tag '{0}' has no container metadata name. Only the run tags are mapped." -f (Get-ShownText -Text $name)))
        }
        $value = $byText[$name]
        if ($value -isnot [string]) {
            throw (New-ContainerMetadataError -Reason 'non-string-value' -Key $name -Message ("The value of the tag '{0}' is not a string." -f (Get-ShownText -Text $name)))
        }
        if ($value -cmatch '[^\x20-\x7E]') {
            throw (New-ContainerMetadataError -Reason 'non-ascii-value' -Key $name -Message ("The value of the tag '{0}' holds a character outside printable ASCII (0x20 to 0x7E)." -f (Get-ShownText -Text $name)))
        }
        if ($dropped) { continue }
        $null = Assert-ContainerMetadataName -Name $mapped
        if (-not $used.Add($mapped)) {
            throw (New-ContainerMetadataError -Reason 'duplicate-name' -Key $name -Message ("Two tags map to the container metadata name '{0}'." -f $mapped))
        }
        $result[$mapped] = $value
    }
    $result
}

Export-ModuleMember -Function Get-ForgeRunTag, Test-ForgeRunTag, Assert-OrchestratedRunId, Assert-ContainerMetadataName, ConvertTo-ContainerMetadata
