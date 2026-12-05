#Requires -Version 7.4

<#
.SYNOPSIS
    The validator of the manifest extension of the stage-module framework (the manifest-extension contract, an extension of the manifest schema).

.DESCRIPTION
    Test-ManifestExtension checks the optional members that the manifest-extension contract adds to a CELL manifest: spec.source.backupProvider and the deprecated
    backupPartner, spec.restore, spec.validation.integrity, .functional and .testPacks, spec.recovery.blueprint, spec.evidence,
    spec.schedule and spec.scenario. The declarative contract is src/manifests/schema/manifest-extension.schema.json; this module states
    the same rules in code, with a message for each, and also refuses what a schema cannot say: a date that does not exist, a blackout
    window that ends before it starts, backupProvider and backupPartner that disagree, and a cron range written backwards. The patterns,
    words and bounds of the two are kept equal by tests.

    Only the members that the manifest-extension contract adds are checked. The root of a manifest, spec, spec.source and spec.validation stay open, so a manifest that
    validates today still does, and spec.modules, spec.restore.options and spec.evidence.export are never looked into. Every added section
    is closed: an unknown key is an error and a key that starts x- passes with a warning. A manifest without a source section has no source
    to judge; a source section needs backupProvider or the deprecated backupPartner.

    The input is a parsed manifest: a PSCustomObject (ConvertFrom-Json), a Hashtable, an ordered or generic dictionary (a YAML reader). It is
    never JSON or YAML text, and this module reads no file and no YAML. Member names and every word are compared with ordinal operations,
    every pattern is anchored with (?![\s\S]) because $ also matches before a final newline, numbers are judged by their value whatever
    their CLR type, and a pattern spells its classes out ([0-9], \p{Z}) because Test-Json reads \s as ASCII white space only, where .NET
    reads it as Unicode white space. An instant is a string with a zone, or a DateTime that is not of kind Unspecified, or a
    DateTimeOffset; ConvertFrom-Json reads some looser spellings (24:00:00, a lower case z, +0000) as a DateTime, which is an instant, so
    only a string is held to the strict form. A text member that ConvertFrom-Json turned into a DateTime (an ISO date written as a name)
    is refused as not being text.

    The result is { valid, errors, warnings }. It never throws, never changes its input, reads no clock and gives the same answer every
    time. Errors name the member by its path (spec.schedule.blackoutWindows[0].end), and a key that is echoed is cleaned of control
    characters and cut at 64 characters.
#>

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$script:CronStep = '(?:/[1-9][0-9]?)?'
$script:CronValue = @('[0-5]?[0-9]', '(?:[01]?[0-9]|2[0-3])', '(?:0?[1-9]|[12][0-9]|3[01])', '(?:0?[1-9]|1[0-2])', '0?[0-7]')
$script:CronField = foreach ($cronValue in $script:CronValue) {
    $cronItem = '(?:\*{0}|{1}-{1}{0}|{1})' -f $script:CronStep, $cronValue
    '{0}(?:,{0})*' -f $cronItem
}

# The patterns, words and bounds of the manifest-extension contract. The schema holds the same ones, and a test compares the two.
$script:ExtensionRule = [ordered]@{
    BackupProviders       = [string[]]@('azure-backup', 'azure-site-recovery', 'mars', 'mabs', 'restic', 'kopia', 'velero', 'pgbackrest', 'walg', 'azure-sql', 'azure-cosmos-db', 'azure-postgresql', 'azure-mysql')
    PartnerPrefix         = 'partner:'
    LowerIdPattern        = '^[a-z][a-z0-9-]{1,62}(?![\s\S])'
    TokenPattern          = '^[a-z0-9][a-z0-9-]{0,63}(?![\s\S])'
    PackVersionPattern    = '^[A-Za-z0-9.-]{1,32}(?![\s\S])'
    TextPattern           = '^[^\p{C}\p{Z}]([^\p{C}]*[^\p{C}\p{Z}])?(?![\s\S])'
    InstantPattern        = '^[0-9]{4}-(0[1-9]|1[0-2])-(0[1-9]|[12][0-9]|3[01])T([01][0-9]|2[0-3]):[0-5][0-9]:[0-5][0-9](\.[0-9]{1,7})?(Z|[+-]([01][0-9]|2[0-3]):[0-5][0-9])(?![\s\S])'
    Selections            = [string[]]@('latest', 'at')
    DefaultSelection      = 'latest'
    TierPreferences       = [string[]]@('snapshot', 'vault', 'any')
    DefaultTierPreference = 'snapshot'
    SigningValues         = [string[]]@('none', 'sigstore', 'cosign-keyvault')
    DefaultSigning        = 'none'
    RetentionDaysMinimum  = 1
    RetentionDaysMaximum  = 146000
    Frequencies           = [string[]]@('weekly', 'monthly', 'quarterly')
    TtlMinutesMinimum     = 30
    TtlMinutesMaximum     = 1440
    TtlMinutesDefault     = 480
    TextMaximum           = [ordered]@{
        'blueprint.name'      = 128
        'blueprint.path'      = 260
        'ledger.name'         = 128
        'ledger.collectionId' = 128
        'frameworks item'     = 64
        'blackout reason'     = 256
    }
    CronPattern           = '^' + ($script:CronField -join ' ') + '(?![\s\S])'
}

$script:Ordinal = [System.StringComparison]::Ordinal
$script:PatternOptions = [System.Text.RegularExpressions.RegexOptions]::CultureInvariant
$script:InstantFormats = [string[]]@("yyyy-MM-dd'T'HH:mm:ssK", "yyyy-MM-dd'T'HH:mm:ss.FFFFFFFK")
$script:NumberTypes = [System.Collections.Generic.HashSet[type]]::new([type[]]@(
        [byte], [sbyte], [int16], [uint16], [int], [uint32], [long], [uint64], [single], [double], [decimal], [System.Numerics.BigInteger]))
$script:IntegralTypes = [System.Collections.Generic.HashSet[type]]::new([type[]]@(
        [byte], [sbyte], [int16], [uint16], [int], [uint32], [long], [uint64], [System.Numerics.BigInteger]))
$script:MaximumListed = 100

$script:LowerIdWords = '2 to 63 characters: lower case letters, digits and hyphens, starting with a letter'
$script:TokenWords = '1 to 64 characters: lower case letters, digits and hyphens, starting with a letter or a digit'
$script:InstantWords = 'an ISO 8601 instant with a zone, for example '
$script:EntryKeys = [string[]]@('enabled', 'mode', 'required', 'options')

function Add-ExtensionError {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][pscustomobject]$State,
        [Parameter(Mandatory)][string]$Message
    )

    if ($State.Errors.Count -lt $script:MaximumListed) { $State.Errors.Add($Message) }
    else { $State.ErrorsCut = $true }
}

function Add-ExtensionWarning {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][pscustomobject]$State,
        [Parameter(Mandatory)][string]$Message
    )

    if ($State.Warnings.Count -lt $script:MaximumListed) { $State.Warnings.Add($Message) }
    else { $State.WarningsCut = $true }
}

function ConvertTo-ExtensionSafeText {
    [CmdletBinding()]
    [OutputType([string])]
    param([AllowNull()][AllowEmptyString()][string]$Text)

    if ($null -eq $Text) { return '' }
    $clean = [System.Text.RegularExpressions.Regex]::Replace($Text, '[\p{C}\p{Zl}\p{Zp}]', '?', $script:PatternOptions)
    if ($clean.Length -gt 64) { $clean = $clean.Substring(0, 64) + '...' }
    $clean
}

function Get-ExtensionKind {
    [CmdletBinding()]
    [OutputType([string])]
    param([AllowNull()][object]$Value)

    if ($null -eq $Value) { return 'null' }
    if ($Value -is [string]) { return 'string' }
    if ($Value -is [bool]) { return 'boolean' }
    if ($Value -is [System.Collections.IDictionary]) { return 'object' }
    if ($script:NumberTypes.Contains($Value.GetType())) { return 'number' }
    if ([string]::Equals($Value.GetType().FullName, 'System.Management.Automation.PSCustomObject', $script:Ordinal)) { return 'object' }
    if ($Value -is [System.Collections.IEnumerable]) { return 'array' }
    'other'
}

# The members of an object as a table with ordinal keys. A Hashtable and a property lookup ignore case, and this table does not.
function Get-ExtensionMember {
    [CmdletBinding()]
    [OutputType([System.Collections.Generic.Dictionary[string, object]])]
    param([Parameter(Mandatory)][object]$Object)

    $table = [System.Collections.Generic.Dictionary[string, object]]::new([System.StringComparer]::Ordinal)
    if ($Object -is [System.Collections.IDictionary]) {
        foreach ($key in @($Object.Keys)) {
            $name = if ($key -is [string]) { $key } else { [System.Convert]::ToString($key, [System.Globalization.CultureInfo]::InvariantCulture) }
            $table[$name] = $Object[$key]
        }
    }
    else {
        foreach ($property in $Object.PSObject.Properties) { $table[$property.Name] = $property.Value }
    }
    , $table
}

function Get-ExtensionSortedName {
    [CmdletBinding()]
    [OutputType([string[]])]
    param([Parameter(Mandatory)][System.Collections.Generic.Dictionary[string, object]]$Member)

    $names = [string[]]@($Member.Keys)
    [System.Array]::Sort($names, [System.StringComparer]::Ordinal)
    , $names
}

function Test-ExtensionPattern {
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [AllowNull()][object]$Value,
        [Parameter(Mandatory)][string]$Pattern
    )

    ($Value -is [string]) -and [System.Text.RegularExpressions.Regex]::IsMatch($Value, $Pattern, $script:PatternOptions)
}

function Test-ExtensionWord {
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [AllowNull()][object]$Value,
        [Parameter(Mandatory)][string[]]$Allowed
    )

    ($Value -is [string]) -and ([System.Array]::IndexOf($Allowed, $Value) -ge 0)
}

# True for a number that is above 0, judged by its value: a non-finite Double, a string and a Boolean are not numbers.
function Test-ExtensionPositiveNumber {
    [CmdletBinding()]
    [OutputType([bool])]
    param([AllowNull()][object]$Value)

    if ($null -eq $Value -or -not $script:NumberTypes.Contains($Value.GetType())) { return $false }
    if ($Value -is [System.Numerics.BigInteger]) { return $Value.Sign -gt 0 }
    if ($Value -is [decimal]) { return $Value -gt [decimal]0 }
    if ($Value -is [double] -or $Value -is [single]) {
        $double = [double]$Value
        return ([double]::IsFinite($double) -and $double -gt 0.0)
    }
    [System.Numerics.BigInteger]$Value -gt [System.Numerics.BigInteger]::Zero
}

# True for a number with a whole value from Minimum to Maximum, whatever its type: 480.0 is a whole 480, 90.5 is not.
function Test-ExtensionWholeNumber {
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [AllowNull()][object]$Value,
        [Parameter(Mandatory)][int]$Minimum,
        [Parameter(Mandatory)][int]$Maximum
    )

    if ($null -eq $Value -or -not $script:NumberTypes.Contains($Value.GetType())) { return $false }
    if ($script:IntegralTypes.Contains($Value.GetType())) {
        $whole = [System.Numerics.BigInteger]$Value
        return ($whole -ge [System.Numerics.BigInteger]$Minimum -and $whole -le [System.Numerics.BigInteger]$Maximum)
    }
    if ($Value -is [decimal]) {
        return ([decimal]::Truncate($Value) -eq $Value -and $Value -ge [decimal]$Minimum -and $Value -le [decimal]$Maximum)
    }
    $double = [double]$Value
    ([double]::IsFinite($double) -and [System.Math]::Floor($double) -eq $double -and $double -ge $Minimum -and $double -le $Maximum)
}

# An instant as a DateTimeOffset, or $null when the value is not an instant with a zone. The pattern is the schema's; TryParseExact then
# refuses a date that does not exist (the 30th of February) and an offset beyond 14 hours. A DateTime of kind Unspecified names no zone.
function ConvertTo-ExtensionInstant {
    [CmdletBinding()]
    [OutputType([object])]
    param([AllowNull()][object]$Value)

    if ($Value -is [System.DateTimeOffset]) { return $Value }
    if ($Value -is [datetime]) {
        if ($Value.Kind -eq [System.DateTimeKind]::Unspecified) { return $null }
        try { return [System.DateTimeOffset]::new($Value) }
        catch [System.ArgumentOutOfRangeException] { return $null }
    }
    if (-not (Test-ExtensionPattern -Value $Value -Pattern $script:ExtensionRule.InstantPattern)) { return $null }
    $parsed = [System.DateTimeOffset]::MinValue
    if ([System.DateTimeOffset]::TryParseExact([string]$Value, $script:InstantFormats, [System.Globalization.CultureInfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::None, [ref]$parsed)) { return $parsed }
    $null
}

# True for a cron expression of five fields: the schema's pattern, and a range that does not run backwards (5-3).
function Test-ExtensionCron {
    [CmdletBinding()]
    [OutputType([bool])]
    param([AllowNull()][object]$Value)

    if (-not (Test-ExtensionPattern -Value $Value -Pattern $script:ExtensionRule.CronPattern)) { return $false }
    foreach ($item in ([string]$Value -split '[ ,]')) {
        $range = [System.Text.RegularExpressions.Regex]::Match($item, '^([0-9]{1,2})-([0-9]{1,2})(?:/[0-9]{1,2})?(?![\s\S])', $script:PatternOptions)
        if ($range.Success -and [int]::Parse($range.Groups[1].Value, [System.Globalization.CultureInfo]::InvariantCulture) -gt [int]::Parse($range.Groups[2].Value, [System.Globalization.CultureInfo]::InvariantCulture)) { return $false }
    }
    $true
}

# The keys of a closed object that are not its own: a key that starts x- is a warning, any other is an error. Keys come in ordinal order.
function Test-ExtensionKey {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][pscustomobject]$State,
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)][System.Collections.Generic.Dictionary[string, object]]$Member,
        [Parameter(Mandatory)][string[]]$Known,
        [switch]$NoExtension
    )

    foreach ($name in (Get-ExtensionSortedName -Member $Member)) {
        if ([System.Array]::IndexOf($Known, $name) -ge 0) { continue }
        $shown = ConvertTo-ExtensionSafeText -Text $name
        if (-not $NoExtension -and $name.StartsWith('x-', $script:Ordinal)) { Add-ExtensionWarning -State $State -Message ($Path + " has the extension key '" + $shown + "' (ignored).") }
        else { Add-ExtensionError -State $State -Message ($Path + " has the unknown key '" + $shown + "'.") }
    }
}

function Test-ExtensionObject {
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [Parameter(Mandatory)][pscustomobject]$State,
        [Parameter(Mandatory)][string]$Path,
        [AllowNull()][object]$Value,
        [string]$Detail = ''
    )

    if ([string]::Equals((Get-ExtensionKind -Value $Value), 'object', $script:Ordinal)) { return $true }
    Add-ExtensionError -State $State -Message ($Path + ' must be an object' + $Detail + '.')
    $false
}

function Test-ExtensionList {
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [Parameter(Mandatory)][pscustomobject]$State,
        [Parameter(Mandatory)][string]$Path,
        [AllowNull()][object]$Value
    )

    if ([string]::Equals((Get-ExtensionKind -Value $Value), 'array', $script:Ordinal)) { return $true }
    Add-ExtensionError -State $State -Message ($Path + ' must be an array.')
    $false
}

function Test-ExtensionText {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][pscustomobject]$State,
        [Parameter(Mandatory)][string]$Path,
        [AllowNull()][object]$Value,
        [Parameter(Mandatory)][int]$Maximum
    )

    if (($Value -is [string]) -and $Value.Length -le $Maximum -and (Test-ExtensionPattern -Value $Value -Pattern $script:ExtensionRule.TextPattern)) { return }
    Add-ExtensionError -State $State -Message ($Path + ' must be 1 to ' + [string]$Maximum + ' characters of text, with no control character and no space at either end.')
}

function Test-ExtensionSource {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][pscustomobject]$State,
        [AllowNull()][object]$Value
    )

    if (-not (Test-ExtensionObject -State $State -Path 'spec.source' -Value $Value)) { return }
    $source = Get-ExtensionMember -Object $Value
    $hasProvider = $source.ContainsKey('backupProvider')
    $hasPartner = $source.ContainsKey('backupPartner')
    if (-not $hasProvider -and -not $hasPartner) {
        Add-ExtensionError -State $State -Message "Manifest source needs 'backupProvider' (or the deprecated 'backupPartner')."
        return
    }

    $providerValid = $false
    if ($hasProvider) {
        $provider = $source['backupProvider']
        $providerValid = (Test-ExtensionWord -Value $provider -Allowed $script:ExtensionRule.BackupProviders) -or
            (($provider -is [string]) -and $provider.StartsWith($script:ExtensionRule.PartnerPrefix, $script:Ordinal) -and
                (Test-ExtensionPattern -Value $provider.Substring($script:ExtensionRule.PartnerPrefix.Length) -Pattern $script:ExtensionRule.LowerIdPattern))
        if (-not $providerValid) {
            Add-ExtensionError -State $State -Message ('spec.source.backupProvider must be one of ' + ($script:ExtensionRule.BackupProviders -join ', ') + ', or partner:<id> (an id is ' + $script:LowerIdWords + ').')
        }
    }

    $partnerValid = $false
    if ($hasPartner) {
        Add-ExtensionWarning -State $State -Message "'backupPartner' is deprecated, use 'backupProvider'"
        $partner = $source['backupPartner']
        $partnerValid = Test-ExtensionPattern -Value $partner -Pattern $script:ExtensionRule.LowerIdPattern
        if (-not $partnerValid) { Add-ExtensionError -State $State -Message ('spec.source.backupPartner must be a partner id (' + $script:LowerIdWords + ').') }
    }

    if ($providerValid -and $partnerValid -and -not [string]::Equals([string]$source['backupProvider'], ($script:ExtensionRule.PartnerPrefix + [string]$source['backupPartner']), $script:Ordinal)) {
        Add-ExtensionError -State $State -Message ("spec.source.backupProvider and spec.source.backupPartner disagree: when both are given, backupProvider has to be 'partner:<backupPartner>'.")
    }
}

function Test-ExtensionRecoveryPoint {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][pscustomobject]$State,
        [AllowNull()][object]$Value
    )

    $path = 'spec.restore.recoveryPoint'
    if (-not (Test-ExtensionObject -State $State -Path $path -Value $Value)) { return }
    $point = Get-ExtensionMember -Object $Value
    Test-ExtensionKey -State $State -Path $path -Member $point -Known @('selection', 'tierPreference', 'at')

    $selectionIsAt = $false
    if ($point.ContainsKey('selection')) {
        if (Test-ExtensionWord -Value $point['selection'] -Allowed $script:ExtensionRule.Selections) { $selectionIsAt = [string]::Equals([string]$point['selection'], 'at', $script:Ordinal) }
        else { Add-ExtensionError -State $State -Message ($path + ".selection must be 'latest' or 'at' (default '" + $script:ExtensionRule.DefaultSelection + "').") }
    }
    if ($point.ContainsKey('tierPreference') -and -not (Test-ExtensionWord -Value $point['tierPreference'] -Allowed $script:ExtensionRule.TierPreferences)) {
        Add-ExtensionError -State $State -Message ($path + ".tierPreference must be 'snapshot', 'vault' or 'any' (default '" + $script:ExtensionRule.DefaultTierPreference + "').")
    }
    if ($point.ContainsKey('at')) {
        if ($null -eq (ConvertTo-ExtensionInstant -Value $point['at'])) { Add-ExtensionError -State $State -Message ($path + '.at must be ' + $script:InstantWords + '2026-10-21T02:00:00Z.') }
        elseif (-not $selectionIsAt) { Add-ExtensionWarning -State $State -Message ($path + ".at is ignored unless selection is 'at'.") }
    }
    elseif ($selectionIsAt) {
        Add-ExtensionError -State $State -Message ($path + ".at is required when selection is 'at'.")
    }
}

function Test-ExtensionRestore {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][pscustomobject]$State,
        [AllowNull()][object]$Value
    )

    if (-not (Test-ExtensionObject -State $State -Path 'spec.restore' -Value $Value)) { return }
    $restore = Get-ExtensionMember -Object $Value
    Test-ExtensionKey -State $State -Path 'spec.restore' -Member $restore -Known @('provider', 'options', 'recoveryPoint')
    if ($restore.ContainsKey('provider') -and -not (Test-ExtensionPattern -Value $restore['provider'] -Pattern $script:ExtensionRule.TokenPattern)) {
        Add-ExtensionError -State $State -Message ('spec.restore.provider must be a module id (' + $script:TokenWords + ').')
    }
    if ($restore.ContainsKey('options')) { [void](Test-ExtensionObject -State $State -Path 'spec.restore.options' -Value $restore['options']) }
    if ($restore.ContainsKey('recoveryPoint')) { Test-ExtensionRecoveryPoint -State $State -Value $restore['recoveryPoint'] }
}

function Test-ExtensionEntry {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][pscustomobject]$State,
        [Parameter(Mandatory)][string]$Path,
        [AllowNull()][object]$Value
    )

    if (-not (Test-ExtensionObject -State $State -Path $Path -Value $Value)) { return }
    $entry = Get-ExtensionMember -Object $Value
    Test-ExtensionKey -State $State -Path $Path -Member $entry -Known $script:EntryKeys -NoExtension

    $enabled = $false
    if (-not $entry.ContainsKey('enabled')) { Add-ExtensionError -State $State -Message ($Path + '.enabled is required.') }
    elseif ($entry['enabled'] -isnot [bool]) { Add-ExtensionError -State $State -Message ($Path + '.enabled must be true or false.') }
    else { $enabled = [bool]$entry['enabled'] }

    $mode = $null
    if ($entry.ContainsKey('mode')) {
        if (Test-ExtensionWord -Value $entry['mode'] -Allowed ([string[]]@('gate', 'advisory'))) { $mode = [string]$entry['mode'] }
        else { Add-ExtensionError -State $State -Message ($Path + ".mode must be 'gate' or 'advisory'.") }
    }

    $required = $false
    if ($entry.ContainsKey('required')) {
        if ($entry['required'] -is [bool]) { $required = [bool]$entry['required'] }
        else { Add-ExtensionError -State $State -Message ($Path + '.required must be true or false.') }
    }
    if ($entry.ContainsKey('options')) { [void](Test-ExtensionObject -State $State -Path ($Path + '.options') -Value $entry['options']) }

    # a module that is enabled and required is a gate, so an explicit advisory mode contradicts it.
    if ($enabled -and $required -and [string]::Equals($mode, 'advisory', $script:Ordinal)) {
        Add-ExtensionError -State $State -Message ($Path + ".mode must be 'gate' when enabled and required are both true.")
    }
}

function Test-ExtensionEntryMap {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][pscustomobject]$State,
        [Parameter(Mandatory)][string]$Path,
        [AllowNull()][object]$Value
    )

    if (-not (Test-ExtensionObject -State $State -Path $Path -Value $Value -Detail ' (a map of module id to entry)')) { return }
    $map = Get-ExtensionMember -Object $Value
    foreach ($name in (Get-ExtensionSortedName -Member $map)) {
        if (-not (Test-ExtensionPattern -Value $name -Pattern $script:ExtensionRule.TokenPattern)) {
            Add-ExtensionError -State $State -Message ($Path + " has the key '" + (ConvertTo-ExtensionSafeText -Text $name) + "', which is not a module id (" + $script:TokenWords + ').')
            continue
        }
        Test-ExtensionEntry -State $State -Path ($Path + '.' + $name) -Value $map[$name]
    }
}

function Test-ExtensionTestPack {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][pscustomobject]$State,
        [Parameter(Mandatory)][string]$Path,
        [AllowNull()][object]$Value
    )

    if (-not (Test-ExtensionObject -State $State -Path $Path -Value $Value -Detail " with an 'id' (the string form '<id>@<version>' is not valid in a manifest)")) { return }
    $pack = Get-ExtensionMember -Object $Value
    Test-ExtensionKey -State $State -Path $Path -Member $pack -Known @('id', 'version')
    if (-not $pack.ContainsKey('id')) { Add-ExtensionError -State $State -Message ($Path + '.id is required.') }
    elseif (-not (Test-ExtensionPattern -Value $pack['id'] -Pattern $script:ExtensionRule.LowerIdPattern)) {
        Add-ExtensionError -State $State -Message ($Path + '.id must be a pack id (' + $script:LowerIdWords + ').')
    }
    if ($pack.ContainsKey('version') -and -not (Test-ExtensionPattern -Value $pack['version'] -Pattern $script:ExtensionRule.PackVersionPattern)) {
        Add-ExtensionError -State $State -Message ($Path + '.version must be 1 to 32 letters, digits, dots and dashes.')
    }
}

function Test-ExtensionValidation {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][pscustomobject]$State,
        [AllowNull()][object]$Value
    )

    if (-not (Test-ExtensionObject -State $State -Path 'spec.validation' -Value $Value)) { return }
    $validation = Get-ExtensionMember -Object $Value
    foreach ($map in @('integrity', 'functional')) {
        if ($validation.ContainsKey($map)) { Test-ExtensionEntryMap -State $State -Path ('spec.validation.' + $map) -Value $validation[$map] }
    }
    if ($validation.ContainsKey('testPacks')) {
        $path = 'spec.validation.testPacks'
        if (Test-ExtensionList -State $State -Path $path -Value $validation['testPacks']) {
            $index = 0
            foreach ($pack in $validation['testPacks']) {
                Test-ExtensionTestPack -State $State -Path ($path + '[' + [string]$index + ']') -Value $pack
                $index++
            }
        }
    }
}

function Test-ExtensionRecovery {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][pscustomobject]$State,
        [AllowNull()][object]$Value
    )

    if (-not (Test-ExtensionObject -State $State -Path 'spec.recovery' -Value $Value)) { return }
    $recovery = Get-ExtensionMember -Object $Value
    Test-ExtensionKey -State $State -Path 'spec.recovery' -Member $recovery -Known @('blueprint')
    if (-not $recovery.ContainsKey('blueprint')) { return }
    $path = 'spec.recovery.blueprint'
    if (-not (Test-ExtensionObject -State $State -Path $path -Value $recovery['blueprint'])) { return }
    $blueprint = Get-ExtensionMember -Object $recovery['blueprint']
    Test-ExtensionKey -State $State -Path $path -Member $blueprint -Known @('name', 'path')
    if ($blueprint.ContainsKey('name')) { Test-ExtensionText -State $State -Path ($path + '.name') -Value $blueprint['name'] -Maximum $script:ExtensionRule.TextMaximum['blueprint.name'] }
    else { Add-ExtensionError -State $State -Message ($path + '.name is required.') }
    if ($blueprint.ContainsKey('path')) { Test-ExtensionText -State $State -Path ($path + '.path') -Value $blueprint['path'] -Maximum $script:ExtensionRule.TextMaximum['blueprint.path'] }
}

function Test-ExtensionEvidence {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][pscustomobject]$State,
        [AllowNull()][object]$Value
    )

    $path = 'spec.evidence'
    if (-not (Test-ExtensionObject -State $State -Path $path -Value $Value)) { return }
    $evidence = Get-ExtensionMember -Object $Value
    Test-ExtensionKey -State $State -Path $path -Member $evidence -Known @('export', 'signing', 'ledger', 'retentionDays', 'frameworks')
    if ($evidence.ContainsKey('export')) { [void](Test-ExtensionObject -State $State -Path ($path + '.export') -Value $evidence['export']) }
    if ($evidence.ContainsKey('signing') -and -not (Test-ExtensionWord -Value $evidence['signing'] -Allowed $script:ExtensionRule.SigningValues)) {
        Add-ExtensionError -State $State -Message ($path + ".signing must be 'none', 'sigstore' or 'cosign-keyvault' (default '" + $script:ExtensionRule.DefaultSigning + "').")
    }
    if ($evidence.ContainsKey('ledger') -and (Test-ExtensionObject -State $State -Path ($path + '.ledger') -Value $evidence['ledger'])) {
        $ledger = Get-ExtensionMember -Object $evidence['ledger']
        Test-ExtensionKey -State $State -Path ($path + '.ledger') -Member $ledger -Known @('name', 'collectionId')
        foreach ($name in @('name', 'collectionId')) {
            if ($ledger.ContainsKey($name)) { Test-ExtensionText -State $State -Path ($path + '.ledger.' + $name) -Value $ledger[$name] -Maximum $script:ExtensionRule.TextMaximum['ledger.' + $name] }
        }
    }
    if ($evidence.ContainsKey('retentionDays') -and -not (Test-ExtensionWholeNumber -Value $evidence['retentionDays'] -Minimum $script:ExtensionRule.RetentionDaysMinimum -Maximum $script:ExtensionRule.RetentionDaysMaximum)) {
        Add-ExtensionError -State $State -Message ($path + '.retentionDays must be an integer from ' + [string]$script:ExtensionRule.RetentionDaysMinimum + ' to ' + [string]$script:ExtensionRule.RetentionDaysMaximum + ' (days).')
    }
    if ($evidence.ContainsKey('frameworks') -and (Test-ExtensionList -State $State -Path ($path + '.frameworks') -Value $evidence['frameworks'])) {
        $index = 0
        foreach ($framework in $evidence['frameworks']) {
            Test-ExtensionText -State $State -Path ($path + '.frameworks[' + [string]$index + ']') -Value $framework -Maximum $script:ExtensionRule.TextMaximum['frameworks item']
            $index++
        }
    }
}

function Test-ExtensionBlackoutWindow {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][pscustomobject]$State,
        [Parameter(Mandatory)][string]$Path,
        [AllowNull()][object]$Value
    )

    if (-not (Test-ExtensionObject -State $State -Path $Path -Value $Value)) { return }
    $window = Get-ExtensionMember -Object $Value
    Test-ExtensionKey -State $State -Path $Path -Member $window -Known @('start', 'end', 'reason')
    $instant = @{}
    foreach ($name in @('start', 'end')) {
        if (-not $window.ContainsKey($name)) { Add-ExtensionError -State $State -Message ($Path + '.' + $name + ' is required.'); continue }
        $parsed = ConvertTo-ExtensionInstant -Value $window[$name]
        if ($null -eq $parsed) { Add-ExtensionError -State $State -Message ($Path + '.' + $name + ' must be ' + $script:InstantWords + '2026-12-24T00:00:00Z.') }
        else { $instant[$name] = $parsed }
    }
    if ($instant.ContainsKey('start') -and $instant.ContainsKey('end') -and -not ($instant['start'].UtcTicks -lt $instant['end'].UtcTicks)) {
        Add-ExtensionError -State $State -Message ($Path + '.end must be later than its start.')
    }
    if ($window.ContainsKey('reason')) { Test-ExtensionText -State $State -Path ($Path + '.reason') -Value $window['reason'] -Maximum $script:ExtensionRule.TextMaximum['blackout reason'] }
}

function Test-ExtensionSchedule {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][pscustomobject]$State,
        [AllowNull()][object]$Value
    )

    $path = 'spec.schedule'
    if (-not (Test-ExtensionObject -State $State -Path $path -Value $Value)) { return }
    $schedule = Get-ExtensionMember -Object $Value
    Test-ExtensionKey -State $State -Path $path -Member $schedule -Known @('frequency', 'cron', 'blackoutWindows', 'budgetUsd', 'ttlMinutes')

    $hasFrequency = $schedule.ContainsKey('frequency')
    $hasCron = $schedule.ContainsKey('cron')
    if ($hasFrequency -and $hasCron) { Add-ExtensionError -State $State -Message ($path + " takes one of 'frequency' or 'cron', not both.") }
    elseif (-not $hasFrequency -and -not $hasCron) { Add-ExtensionError -State $State -Message ($path + " needs one of 'frequency' or 'cron'.") }
    if ($hasFrequency -and -not (Test-ExtensionWord -Value $schedule['frequency'] -Allowed $script:ExtensionRule.Frequencies)) {
        Add-ExtensionError -State $State -Message ($path + ".frequency must be 'weekly', 'monthly' or 'quarterly'.")
    }
    if ($hasCron -and -not (Test-ExtensionCron -Value $schedule['cron'])) {
        Add-ExtensionError -State $State -Message ($path + '.cron must be a five-field cron expression (minute hour day-of-month month day-of-week; evaluated in UTC; numbers, *, ranges, lists and steps only).')
    }
    if ($schedule.ContainsKey('blackoutWindows') -and (Test-ExtensionList -State $State -Path ($path + '.blackoutWindows') -Value $schedule['blackoutWindows'])) {
        $index = 0
        foreach ($window in $schedule['blackoutWindows']) {
            Test-ExtensionBlackoutWindow -State $State -Path ($path + '.blackoutWindows[' + [string]$index + ']') -Value $window
            $index++
        }
    }
    if ($schedule.ContainsKey('budgetUsd') -and -not (Test-ExtensionPositiveNumber -Value $schedule['budgetUsd'])) {
        Add-ExtensionError -State $State -Message 'spec.schedule.budgetUsd must be a number greater than 0 (a monthly ceiling in USD for the schedule).'
    }
    if ($schedule.ContainsKey('ttlMinutes') -and -not (Test-ExtensionWholeNumber -Value $schedule['ttlMinutes'] -Minimum $script:ExtensionRule.TtlMinutesMinimum -Maximum $script:ExtensionRule.TtlMinutesMaximum)) {
        Add-ExtensionError -State $State -Message ('spec.schedule.ttlMinutes must be an integer from ' + [string]$script:ExtensionRule.TtlMinutesMinimum + ' to ' + [string]$script:ExtensionRule.TtlMinutesMaximum + ' (minutes; default ' + [string]$script:ExtensionRule.TtlMinutesDefault + ').')
    }
}

function Test-ExtensionScenario {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][pscustomobject]$State,
        [AllowNull()][object]$Value
    )

    if (-not (Test-ExtensionObject -State $State -Path 'spec.scenario' -Value $Value)) { return }
    $scenario = Get-ExtensionMember -Object $Value
    Test-ExtensionKey -State $State -Path 'spec.scenario' -Member $scenario -Known @('id')
    if (-not $scenario.ContainsKey('id')) { Add-ExtensionError -State $State -Message 'spec.scenario.id is required.' }
    elseif (-not (Test-ExtensionPattern -Value $scenario['id'] -Pattern $script:ExtensionRule.LowerIdPattern)) {
        Add-ExtensionError -State $State -Message ('spec.scenario.id must be a scenario id (' + $script:LowerIdWords + ').')
    }
}

function Test-ExtensionManifest {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][pscustomobject]$State,
        [AllowNull()][object]$Manifest
    )

    if (-not [string]::Equals((Get-ExtensionKind -Value $Manifest), 'object', $script:Ordinal)) {
        Add-ExtensionError -State $State -Message 'Manifest must be an object (a parsed manifest).'
        return
    }
    $root = Get-ExtensionMember -Object $Manifest
    if (-not $root.ContainsKey('spec')) { return }
    if (-not (Test-ExtensionObject -State $State -Path 'spec' -Value $root['spec'])) { return }
    $spec = Get-ExtensionMember -Object $root['spec']
    $section = [ordered]@{
        source     = ${function:Test-ExtensionSource}
        restore    = ${function:Test-ExtensionRestore}
        validation = ${function:Test-ExtensionValidation}
        recovery   = ${function:Test-ExtensionRecovery}
        evidence   = ${function:Test-ExtensionEvidence}
        schedule   = ${function:Test-ExtensionSchedule}
        scenario   = ${function:Test-ExtensionScenario}
    }
    foreach ($name in $section.Keys) {
        if ($spec.ContainsKey($name)) { & $section[$name] -State $State -Value $spec[$name] }
    }
}

function Test-ManifestExtension {
    <#
    .SYNOPSIS
        Checks the members that the manifest-extension contract adds to a parsed CELL manifest and returns { valid, errors, warnings }.

    .DESCRIPTION
        valid is true when errors is empty. A warning never makes a manifest invalid. The manifest is a PSCustomObject, a Hashtable or a
        dictionary, not text. The function never throws and never changes the manifest.

    .PARAMETER Manifest
        The parsed manifest.

    .OUTPUTS
        A PSCustomObject with valid (bool), errors (string[]) and warnings (string[]).
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory, Position = 0)]
        [AllowNull()]
        [AllowEmptyString()]
        [AllowEmptyCollection()]
        [object]$Manifest
    )

    $state = [pscustomobject]@{
        Errors      = [System.Collections.Generic.List[string]]::new()
        Warnings    = [System.Collections.Generic.List[string]]::new()
        ErrorsCut   = $false
        WarningsCut = $false
    }
    try { Test-ExtensionManifest -State $state -Manifest $Manifest }
    catch { Add-ExtensionError -State $state -Message ('The manifest could not be checked (' + $_.Exception.GetBaseException().GetType().Name + ').') }
    if ($state.ErrorsCut) { $state.Errors.Add('More than ' + [string]$script:MaximumListed + ' problems: the rest are not listed.') }
    if ($state.WarningsCut) { $state.Warnings.Add('More than ' + [string]$script:MaximumListed + ' warnings: the rest are not listed.') }

    [pscustomobject]@{
        valid    = ($state.Errors.Count -eq 0)
        errors   = [string[]]$state.Errors.ToArray()
        warnings = [string[]]$state.Warnings.ToArray()
    }
}

Export-ModuleMember -Function Test-ManifestExtension
