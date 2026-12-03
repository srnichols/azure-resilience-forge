#Requires -Version 7.4

<#
.SYNOPSIS
    The result library of the stage-module framework: the canonical registry and its one reader, the builders of a
    result and of a measurement, the validator, and the two adapters to a legacy scan result.

.DESCRIPTION
    Exports exactly six functions; every helper in this file is private.

        Get-CanonicalMeasurementName [-Name <string>]   the one reader of canonical-registry.json
        New-StageMeasurement                            one stage-result measurement, valid by construction
        New-StageModuleResult                           one native stage-module result, valid by construction
        Test-StageModuleResult                          the stage-result contract plus the rules a schema cannot say: { Valid, Errors, Warnings }
        ConvertTo-StageModuleResultFromScan             a scan result (1.0) to a native result of the stage scan
        ConvertTo-ScanEngineResultFromStage             the way back, refused when the scan-result contract cannot hold the result

    Get-CanonicalMeasurementName reads canonical-registry.json, the machine-readable copy of the two tables of the stage-module specification (the canonical
    measurement names with their units, and the canonical unavailable reasons). With no -Name it returns every row of the registry as
    { Name, Unit, Informational }, in the order of the file. With -Name it returns the
    one row of exactly that name, and $null when the name is not canonical: a name that is well formed and absent, one in another letter case,
    a malformed one, the empty string and $null alike. The function asks whether -Name was BOUND, never whether its value is empty, so a variable
    that happens to hold $null is a request for one row (and gets $null), not a request for every row. Names are compared ordinally. Every call
    returns new objects: editing a returned row changes nothing that the next call returns.

    The registry is read by one private loader, Read-CanonicalRegistry, which opens the file from an absolute path built from the folder of this
    module (never from the working directory) and is the only code that opens it. It never reads the Markdown of the specification, and no
    other code of this module parses it. A file that is missing or invalid raises the typed
    CanonicalRegistryError (an exception of that name, thrown in an ErrorRecord with the same ErrorId) with .Reason registry-missing or
    registry-invalid and .Member, the member at fault (a name from the code, or the name of an unknown member; never a value of the file). It
    never returns an empty list, because an empty answer would switch every unit check off. The file is read on every call and nothing is kept,
    so a changed file is seen by the next call. The builders and the validator take units and reasons from the same loader.

    The registry names. A registry name is dot-separated ASCII letters and digits that starts with a lowercase letter. The stage-result measurement
    name (stage-module-result.schema.json) is narrower: lowercase letters and digits only. Every canonical name of the stage-module specification follows it (the compound
    words are lowercase, for example posture.items.neverdrilled); the registry holds the names as the specification spells them, and the builder of a measurement applies the stage-result rule.

    The result functions. The stage-result schema is read from the schema folder by an absolute path built from this module's folder. A result is
    checked as JSON text: an object is written first (a date as its text in UTC), and the text is read back by System.Text.Json into a tree that
    keeps what the text says, so a timestamp keeps its zone and its fractional digits and a number keeps its digits. The errors name places and
    members and never repeat a value; a failure of the builders is the typed StageModuleResultInvalid, of the adapters StageResultConversionRefused,
    and of a schema that is missing or accepts an empty object StageModuleSchemaInvalid.
#>

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

# No -Force: the orchestrator and the profile module load the same two modules, and a second load would replace the ones they hold.
Import-Module (Join-Path $PSScriptRoot 'ScanJson.psm1')
Import-Module (Join-Path $PSScriptRoot 'ScanEngine.Common.psm1')

# The typed error: an exception of this name with the same ErrorId. Declared once per process; a second import finds the type and keeps it.
if (-not ('CanonicalRegistryError' -as [type])) {
    Add-Type -TypeDefinition @'
public class CanonicalRegistryError : System.Exception {
    public string Reason { get; private set; }
    public string Member { get; private set; }
    public CanonicalRegistryError(string reason, string member, string message) : base(message) { Reason = reason; Member = member; }
}
'@
}

$script:RegistryPath = [System.IO.Path]::GetFullPath([System.IO.Path]::Combine($PSScriptRoot, '..', '..', '..', 'manifests', 'catalog', 'stage-modules', 'canonical-registry.json'))
$script:Utf8Strict = [System.Text.UTF8Encoding]::new($false, $true)
$script:RegistryNamePattern = '\A[a-z][A-Za-z0-9]*(\.[A-Za-z0-9]+)+\z'
$script:RegistryUnitPattern = '\A[a-z%][a-z0-9%/._-]{0,15}\z'
$script:RegistryReasonPattern = '\A[a-z0-9][a-z0-9-]{0,63}\z'
$script:RegistryMemberPattern = '\A[A-Za-z][A-Za-z0-9_]{0,31}\z'
$script:RegistryRootMember = @('schemaVersion', 'measurements', 'unavailableReasons')
$script:RegistryRowMember = @('name', 'unit', 'informational')

# The result library. The schema is read from the schema folder next to the lib folder, by an absolute path from this module's folder.
$script:SchemaPath = [System.IO.Path]::GetFullPath([System.IO.Path]::Combine($PSScriptRoot, '..', 'schema', 'stage-module-result.schema.json'))
$script:Invariant = [System.Globalization.CultureInfo]::InvariantCulture
$script:MeasurementNamePattern = '\A[a-z][a-z0-9]*(\.[a-z0-9]+)+\z'
$script:TokenPattern = '\A[a-z0-9][a-z0-9-]{0,63}\z'
$script:SafeNamePattern = '\A[A-Za-z][A-Za-z0-9_]{0,31}\z'
$script:ScanSchemaVersion = '1.0'
$script:NativeSchemaVersion = '2.0'
$script:MaxDepth = 20
$script:Sources = [System.Collections.Generic.HashSet[string]]::new([string[]]@('platform', 'forge-timer', 'in-guest'), [System.StringComparer]::Ordinal)
$script:InGuestStage = [System.Collections.Generic.HashSet[string]]::new([string[]]@('integrity', 'functional'), [System.StringComparer]::Ordinal)
$script:ScanCategories = [System.Collections.Generic.HashSet[string]]::new(
    [string[]]@('malware', 'posture', 'threat-intel', 'classification', 'isolation', 'vulnerability', 'secret', 'anomaly', 'policy', 'ai-safety', 'advisory'),
    [System.StringComparer]::Ordinal)
$script:FindingOrder = @('id', 'severity', 'category', 'title', 'resourceRef', 'evidenceRef', 'remediation', 'confidence')
$script:MeasurementOrder = @('name', 'value', 'unit', 'source', 'observedAt')
$script:ScopeCount = @('total', 'inspected', 'skipped', 'timedOut', 'failed')
# The schema texts that passed the check "refuses an empty object", by hash. Only a pass is kept, so a schema that is changed on disk is checked again.
$script:SchemaVerified = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
# The timestamp of the stage-result contract, read by a pattern and then by an exact parse: the schema checks the shape and not whether the date exists.
$script:InstantRule = [regex]::new(
    '\A(?<head>[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2})(?:\.(?<fraction>[0-9]+))?(?<zone>Z|[+-][0-9]{2}:[0-9]{2})\z',
    [System.Text.RegularExpressions.RegexOptions]::CultureInvariant)
# What a result may not carry: a signed token, a SAS signature and a storage key. The shapes are narrow on purpose (a long value after the name),
# so that a sentence about a token passes. Only the place of a match is ever reported.
$script:SecretShape = @(
    [regex]::new('eyJ[A-Za-z0-9_-]{6,}\.eyJ[A-Za-z0-9_-]{6,}\.[A-Za-z0-9_-]*', [System.Text.RegularExpressions.RegexOptions]::CultureInvariant)
    [regex]::new('(?:^|[?&;,\s])sig=[A-Za-z0-9%+/_=-]{16,}', [System.Text.RegularExpressions.RegexOptions]::CultureInvariant -bor [System.Text.RegularExpressions.RegexOptions]::IgnoreCase)
    [regex]::new('(?:AccountKey|SharedAccessKey|SharedAccessSignature)=[A-Za-z0-9+/_-]{20,}={0,2}', [System.Text.RegularExpressions.RegexOptions]::CultureInvariant -bor [System.Text.RegularExpressions.RegexOptions]::IgnoreCase)
)

function New-RegistryError {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
    [CmdletBinding()]
    [OutputType([System.Management.Automation.ErrorRecord])]
    param(
        [Parameter(Mandatory)][ValidateSet('registry-missing', 'registry-invalid', IgnoreCase = $false)][string]$Reason,
        [AllowEmptyString()][string]$Member = '',
        [Parameter(Mandatory)][string]$Message
    )

    # A member name that comes from the file is quoted only when it looks like a plain identifier, so no text of the file reaches a message.
    $safe = if ($Member -cmatch $script:RegistryMemberPattern) { $Member } else { '' }
    $text = if ($safe.Length -gt 0) { "$Message (member: $safe)" } else { $Message }
    $exception = [CanonicalRegistryError]::new($Reason, $safe, $text)
    [System.Management.Automation.ErrorRecord]::new($exception, 'CanonicalRegistryError', [System.Management.Automation.ErrorCategory]::InvalidData, $null)
}

function Read-RegistryObject {
    # The members of one JSON object as an ordinal dictionary: a member written twice, a member that is not in -Allowed and a member of -Required
    # that is absent are errors, and the error names the member.
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][System.Text.Json.JsonElement]$Element,
        [Parameter(Mandatory)][string[]]$Allowed,
        [Parameter(Mandatory)][string[]]$Required
    )

    $members = [System.Collections.Generic.Dictionary[string, object]]::new([System.StringComparer]::Ordinal)
    foreach ($property in $Element.EnumerateObject()) {
        if ($members.ContainsKey($property.Name)) { throw (New-RegistryError -Reason 'registry-invalid' -Member $property.Name -Message 'The canonical registry holds a member twice.') }
        if ($Allowed -cnotcontains $property.Name) { throw (New-RegistryError -Reason 'registry-invalid' -Member $property.Name -Message 'The canonical registry holds a member that it does not define.') }
        $members.Add($property.Name, $property.Value)
    }
    foreach ($name in $Required) {
        if (-not $members.ContainsKey($name)) { throw (New-RegistryError -Reason 'registry-invalid' -Member $name -Message 'The canonical registry lacks a member.') }
    }
    , $members
}

function Read-CanonicalRegistry {
    <#
    .SYNOPSIS
        The one loader of canonical-registry.json. Private: it is not exported, so no second reader exists.

    .DESCRIPTION
        Opens the file from the absolute path built from this module's folder, reads it as strict UTF-8, parses it with System.Text.Json (no
        comments, no trailing commas) and checks every member. Returns Measurements (new { Name, Unit, Informational } objects, in file order)
        and UnavailableReasons. Throws CanonicalRegistryError for anything else; the message names a member and never a value.
    #>
    [CmdletBinding()]
    param()

    if (-not (Test-Path -LiteralPath $script:RegistryPath -PathType Leaf)) {
        throw (New-RegistryError -Reason 'registry-missing' -Message 'The canonical registry canonical-registry.json was not found.')
    }
    try { $text = [System.IO.File]::ReadAllText($script:RegistryPath, $script:Utf8Strict) }
    catch { throw (New-RegistryError -Reason 'registry-invalid' -Message 'The canonical registry cannot be read as UTF-8 text.') }

    $options = [System.Text.Json.JsonDocumentOptions]::new()
    $options.CommentHandling = [System.Text.Json.JsonCommentHandling]::Disallow
    $options.AllowTrailingCommas = $false
    $options.MaxDepth = 8
    try { $document = [System.Text.Json.JsonDocument]::Parse($text, $options) }
    catch { throw (New-RegistryError -Reason 'registry-invalid' -Message 'The canonical registry is not valid JSON.') }

    try {
        $root = $document.RootElement
        if ($root.ValueKind -ne [System.Text.Json.JsonValueKind]::Object) { throw (New-RegistryError -Reason 'registry-invalid' -Message 'The canonical registry is not a JSON object.') }
        $members = Read-RegistryObject -Element $root -Allowed $script:RegistryRootMember -Required $script:RegistryRootMember

        $version = 0
        $versionElement = [System.Text.Json.JsonElement]$members['schemaVersion']
        if ($versionElement.ValueKind -ne [System.Text.Json.JsonValueKind]::Number -or -not $versionElement.TryGetInt32([ref]$version) -or $version -ne 1) {
            throw (New-RegistryError -Reason 'registry-invalid' -Member 'schemaVersion' -Message 'The canonical registry has a schema version other than 1.')
        }

        $list = [System.Text.Json.JsonElement]$members['measurements']
        if ($list.ValueKind -ne [System.Text.Json.JsonValueKind]::Array -or $list.GetArrayLength() -eq 0) {
            throw (New-RegistryError -Reason 'registry-invalid' -Member 'measurements' -Message 'The canonical registry has no measurements, so it would switch the unit check off.')
        }
        $seen = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
        $rows = [System.Collections.Generic.List[object]]::new()
        foreach ($item in $list.EnumerateArray()) {
            if ($item.ValueKind -ne [System.Text.Json.JsonValueKind]::Object) { throw (New-RegistryError -Reason 'registry-invalid' -Member 'measurements' -Message 'A measurement of the canonical registry is not an object.') }
            $row = Read-RegistryObject -Element $item -Allowed $script:RegistryRowMember -Required $script:RegistryRowMember
            $nameElement = [System.Text.Json.JsonElement]$row['name']
            $unitElement = [System.Text.Json.JsonElement]$row['unit']
            $flagElement = [System.Text.Json.JsonElement]$row['informational']
            $name = if ($nameElement.ValueKind -eq [System.Text.Json.JsonValueKind]::String) { $nameElement.GetString() } else { $null }
            if ($null -eq $name -or $name -cnotmatch $script:RegistryNamePattern -or -not $seen.Add($name)) {
                throw (New-RegistryError -Reason 'registry-invalid' -Member 'name' -Message 'A measurement name of the canonical registry is malformed or repeated.')
            }
            $unit = if ($unitElement.ValueKind -eq [System.Text.Json.JsonValueKind]::String) { $unitElement.GetString() } else { $null }
            if ($null -eq $unit -or $unit -cnotmatch $script:RegistryUnitPattern) {
                throw (New-RegistryError -Reason 'registry-invalid' -Member 'unit' -Message 'A measurement unit of the canonical registry is malformed.')
            }
            if ($flagElement.ValueKind -ne [System.Text.Json.JsonValueKind]::True -and $flagElement.ValueKind -ne [System.Text.Json.JsonValueKind]::False) {
                throw (New-RegistryError -Reason 'registry-invalid' -Member 'informational' -Message 'The informational flag of a measurement is not a boolean.')
            }
            $rows.Add([pscustomobject][ordered]@{ Name = $name; Unit = $unit; Informational = ($flagElement.ValueKind -eq [System.Text.Json.JsonValueKind]::True) })
        }

        $reasonList = [System.Text.Json.JsonElement]$members['unavailableReasons']
        if ($reasonList.ValueKind -ne [System.Text.Json.JsonValueKind]::Array) {
            throw (New-RegistryError -Reason 'registry-invalid' -Member 'unavailableReasons' -Message 'The unavailable reasons of the canonical registry are not an array.')
        }
        $reasons = [System.Collections.Generic.List[string]]::new()
        $seenReason = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
        foreach ($item in $reasonList.EnumerateArray()) {
            $reason = if ($item.ValueKind -eq [System.Text.Json.JsonValueKind]::String) { $item.GetString() } else { $null }
            if ($null -eq $reason -or $reason -cnotmatch $script:RegistryReasonPattern -or -not $seenReason.Add($reason)) {
                throw (New-RegistryError -Reason 'registry-invalid' -Member 'unavailableReasons' -Message 'An unavailable reason of the canonical registry is malformed or repeated.')
            }
            $reasons.Add($reason)
        }
        [pscustomobject]@{ Measurements = $rows.ToArray(); UnavailableReasons = $reasons.ToArray() }
    }
    finally { $document.Dispose() }
}

function Get-CanonicalMeasurementName {
    <#
    .SYNOPSIS
        The one reader of canonical-registry.json: every canonical measurement row, or the row of one name.

    .DESCRIPTION
        With no -Name it returns every row as { Name, Unit, Informational } in the order of the registry. With -Name it returns the one row whose
        name is exactly that text (an ordinal comparison), and $null when there is none: a well-formed name that is not in the registry, a name in
        another letter case, a malformed name, the empty string and $null all give $null, never every row and never a binding error. The function
        asks whether -Name was bound, not whether it holds a value, so a variable that is $null is a request for one row.

        Every call returns new objects. A missing or invalid registry raises CanonicalRegistryError (.Reason registry-missing or registry-invalid,
        .Member the member at fault) and never returns an empty list.

    .PARAMETER Name
        The canonical measurement name, for example restore.job.duration. Omit it to get every row.

    .EXAMPLE
        (Get-CanonicalMeasurementName -Name 'restore.job.duration').Unit
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([string]$Name)

    $registry = Read-CanonicalRegistry
    if (-not $PSBoundParameters.ContainsKey('Name')) {
        foreach ($row in $registry.Measurements) { $row }
        return
    }
    foreach ($row in $registry.Measurements) {
        if ([string]::Equals($row.Name, $Name, [System.StringComparison]::Ordinal)) { return $row }
    }
    return $null
}

function New-StageError {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
    [CmdletBinding()]
    [OutputType([System.Management.Automation.ErrorRecord])]
    param(
        [Parameter(Mandatory)][string]$ErrorId,
        [Parameter(Mandatory)][string]$Message
    )

    [System.Management.Automation.ErrorRecord]::new([System.InvalidOperationException]::new($Message), $ErrorId, [System.Management.Automation.ErrorCategory]::InvalidData, $null)
}

function Get-StageMember {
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

function Get-SafeName {
    # A member name that may be shown: a plain identifier, or a question mark, so that no text of a document reaches a message through a name.
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][AllowEmptyString()][string]$Name)

    if ($Name -cmatch $script:SafeNamePattern) { return $Name }
    '?'
}

function Join-StagePointer {
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)][AllowEmptyString()][string]$Pointer,
        [Parameter(Mandatory)][string]$Segment
    )

    if ($Pointer.Length -eq 0) { return $Segment }
    "$Pointer/$Segment"
}

function Format-StageTimestamp {
    # The text of an instant in UTC, with seven fractional digits and the letter Z, whatever the culture and the calendar of the thread.
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][object]$Value)

    $utc = if ($Value -is [datetimeoffset]) { $Value.UtcDateTime } else { ([datetime]$Value).ToUniversalTime() }
    $utc.ToString('o', $script:Invariant)
}

function ConvertTo-StageInstant {
    # The instant that a stage-result timestamp text names, or $null when the text is none or names no real date and time (2026-02-30, the hour 24, a
    # leap second). The fraction is cut or padded to the seven digits that the exact parse reads.
    [CmdletBinding()]
    [OutputType([System.Nullable[datetimeoffset]])]
    param([AllowNull()][object]$Text)

    if ($Text -isnot [string]) { return $null }
    $match = $script:InstantRule.Match($Text)
    if (-not $match.Success) { return $null }
    $fraction = $match.Groups['fraction'].Value
    $fraction = if ($fraction.Length -gt 7) { $fraction.Substring(0, 7) } else { $fraction.PadRight(7, '0') }
    $normalized = $match.Groups['head'].Value + '.' + $fraction + $match.Groups['zone'].Value
    $parsed = [datetimeoffset]::MinValue
    if ([datetimeoffset]::TryParseExact($normalized, "yyyy-MM-dd'T'HH:mm:ss.fffffffK", $script:Invariant, [System.Globalization.DateTimeStyles]::None, [ref]$parsed)) { return $parsed }
    $null
}

function ConvertTo-StageJsonValue {
    # A copy of a value in which every date is its text in UTC and every container is an ordinal ordered dictionary or an array, so that
    # ConvertTo-Json writes what the caller meant: it would write a local time with the offset of this machine, and a utc measurement value is
    # text that ends with the letter Z. A type that is not known here is left to ConvertTo-Json.
    [CmdletBinding()]
    param(
        [AllowNull()][object]$Value,
        [Parameter(Mandatory)][int]$Level
    )

    if ($null -eq $Value -or $Value -is [string]) { return $Value }
    if ($Value -is [datetime] -or $Value -is [datetimeoffset]) { return (Format-StageTimestamp -Value $Value) }
    if ($Value -is [ValueType] -or $Level -gt $script:MaxDepth) { return $Value }
    if ($Value -is [System.Collections.IDictionary]) {
        $copy = [System.Collections.Specialized.OrderedDictionary]::new([System.StringComparer]::Ordinal)
        foreach ($pair in $Value.GetEnumerator()) { $copy[[string]$pair.Key] = ConvertTo-StageJsonValue -Value $pair.Value -Level ($Level + 1) }
        return $copy
    }
    if ($Value -is [System.Collections.IEnumerable]) {
        $items = [System.Collections.Generic.List[object]]::new()
        foreach ($child in $Value) { $items.Add((ConvertTo-StageJsonValue -Value $child -Level ($Level + 1))) }
        return , $items.ToArray()
    }
    if ($Value.PSObject.BaseObject -is [System.Management.Automation.PSCustomObject]) {
        $members = [System.Collections.Specialized.OrderedDictionary]::new([System.StringComparer]::Ordinal)
        foreach ($property in $Value.PSObject.Properties) { $members[$property.Name] = ConvertTo-StageJsonValue -Value $property.Value -Level ($Level + 1) }
        return $members
    }
    $Value
}

function ConvertTo-StageJsonText {
    [CmdletBinding()]
    [OutputType([string])]
    param([AllowNull()][object]$InputObject)

    ConvertTo-ScanJson -InputObject (ConvertTo-StageJsonValue -Value $InputObject -Level 0) -Depth $script:MaxDepth -Compress
}

function ConvertFrom-StageJsonElement {
    # A JSON element as a tree that keeps what the text says: a string stays a string (ConvertFrom-Json would turn a timestamp into a date and
    # lose its zone), an integer is a [long] or, above that, a [System.Numerics.BigInteger], another number is a [double], an object is an ordered
    # [pscustomobject] and an array an [object[]]. A member written twice, or in two letter cases that PowerShell cannot tell apart, is refused.
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][System.Text.Json.JsonElement]$Element,
        [Parameter(Mandatory)][AllowEmptyString()][string]$Pointer
    )

    $kind = $Element.ValueKind
    if ($kind -eq [System.Text.Json.JsonValueKind]::Object) {
        $seen = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
        $map = [System.Collections.Specialized.OrderedDictionary]::new([System.StringComparer]::Ordinal)
        foreach ($property in $Element.EnumerateObject()) {
            if (-not $seen.Add($property.Name)) {
                $place = if ($Pointer.Length -eq 0) { 'the result' } else { $Pointer }
                throw (New-StageError -ErrorId 'StageJsonInvalid' -Message "The JSON writes a member twice (or in two letter cases) in ${place}.")
            }
            $map.Add($property.Name, (ConvertFrom-StageJsonElement -Element $property.Value -Pointer (Join-StagePointer -Pointer $Pointer -Segment (Get-SafeName -Name $property.Name))))
        }
        return [pscustomobject]$map
    }
    if ($kind -eq [System.Text.Json.JsonValueKind]::Array) {
        $items = [System.Collections.Generic.List[object]]::new()
        foreach ($item in $Element.EnumerateArray()) { $items.Add((ConvertFrom-StageJsonElement -Element $item -Pointer (Join-StagePointer -Pointer $Pointer -Segment ([string]$items.Count)))) }
        return , $items.ToArray()
    }
    if ($kind -eq [System.Text.Json.JsonValueKind]::String) { return $Element.GetString() }
    if ($kind -eq [System.Text.Json.JsonValueKind]::True) { return $true }
    if ($kind -eq [System.Text.Json.JsonValueKind]::False) { return $false }
    if ($kind -eq [System.Text.Json.JsonValueKind]::Number) {
        $raw = $Element.GetRawText()
        if ($raw -cmatch '\A-?(0|[1-9][0-9]*)\z') {
            $whole = 0L
            if ($Element.TryGetInt64([ref]$whole)) { return $whole }
            return [System.Numerics.BigInteger]::Parse($raw, $script:Invariant)
        }
        $number = 0.0
        if ($Element.TryGetDouble([ref]$number) -and -not [double]::IsInfinity($number)) { return $number }
        throw (New-StageError -ErrorId 'StageJsonInvalid' -Message 'A number of the JSON is outside the range of a double.')
    }
    $null
}

function ConvertFrom-StageJsonText {
    [CmdletBinding()]
    param([Parameter(Mandatory)][AllowEmptyString()][string]$Text)

    $options = [System.Text.Json.JsonDocumentOptions]::new()
    $options.CommentHandling = [System.Text.Json.JsonCommentHandling]::Disallow
    $options.AllowTrailingCommas = $false
    $options.MaxDepth = 32
    try { $document = [System.Text.Json.JsonDocument]::Parse($Text, $options) }
    catch { throw (New-StageError -ErrorId 'StageJsonInvalid' -Message 'The text is not valid JSON.') }
    try { , (ConvertFrom-StageJsonElement -Element $document.RootElement -Pointer '') }
    finally { $document.Dispose() }
}

function Find-TokenShape {
    # The places (JSON pointers) of the strings of a parsed document that have the shape of a token or of a signed URL. It returns places only.
    [CmdletBinding()]
    [OutputType([string[]])]
    param(
        [AllowNull()][object]$Node,
        [Parameter(Mandatory)][AllowEmptyString()][string]$Pointer
    )

    $found = [System.Collections.Generic.List[string]]::new()
    if ($Node -is [string]) {
        foreach ($rule in $script:SecretShape) {
            if ($rule.IsMatch($Node)) { $found.Add($(if ($Pointer.Length -eq 0) { 'the result' } else { $Pointer })); break }
        }
    }
    elseif ($Node -is [System.Array]) {
        for ($index = 0; $index -lt $Node.Length; $index++) {
            foreach ($place in @(Find-TokenShape -Node $Node[$index] -Pointer (Join-StagePointer -Pointer $Pointer -Segment ([string]$index)))) { $found.Add($place) }
        }
    }
    elseif ($Node -is [System.Management.Automation.PSCustomObject]) {
        foreach ($property in $Node.PSObject.Properties) {
            foreach ($place in @(Find-TokenShape -Node $property.Value -Pointer (Join-StagePointer -Pointer $Pointer -Segment (Get-SafeName -Name $property.Name)))) { $found.Add($place) }
        }
    }
    [string[]]$found.ToArray()
}

function Get-ResultSchemaText {
    # The text of the stage-result schema. It is read on every call, so that a change on disk is seen, and checked once for each distinct text: a schema
    # that accepts an empty object would pass every result, so it is refused (StageModuleSchemaInvalid) instead of trusted.
    [CmdletBinding()]
    [OutputType([string])]
    param()

    if (-not (Test-Path -LiteralPath $script:SchemaPath -PathType Leaf)) {
        throw (New-StageError -ErrorId 'StageModuleSchemaInvalid' -Message 'The stage-result schema stage-module-result.schema.json was not found.')
    }
    try { $text = [System.IO.File]::ReadAllText($script:SchemaPath, $script:Utf8Strict) }
    catch { throw (New-StageError -ErrorId 'StageModuleSchemaInvalid' -Message 'The stage-result schema cannot be read as UTF-8 text.') }
    $hash = [System.Convert]::ToHexString([System.Security.Cryptography.SHA256]::HashData([System.Text.Encoding]::UTF8.GetBytes($text)))
    if ($script:SchemaVerified.Contains($hash)) { return $text }

    $acceptsEmpty = $true
    try { $acceptsEmpty = [bool](Test-Json -Json '{}' -Schema $text -ErrorAction SilentlyContinue) }
    catch { throw (New-StageError -ErrorId 'StageModuleSchemaInvalid' -Message 'The stage-result schema is not a usable JSON schema.') }
    if ($acceptsEmpty) { throw (New-StageError -ErrorId 'StageModuleSchemaInvalid' -Message 'The stage-result schema accepts an empty object, so it would pass every result.') }
    $null = $script:SchemaVerified.Add($hash)
    $text
}

function Test-SchemaPart {
    # Whether a JSON text satisfies one part of the schema: the part, with the definitions of the whole schema, is made a schema of its own.
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [Parameter(Mandatory)][string]$Json,
        [Parameter(Mandatory)][System.Text.Json.Nodes.JsonObject]$Node,
        [Parameter(Mandatory)][System.Text.Json.Nodes.JsonObject]$Definition
    )

    $schema = [System.Text.Json.Nodes.JsonObject]::new()
    $schema.Add('$schema', 'https://json-schema.org/draft/2020-12/schema')
    foreach ($pair in $Node.GetEnumerator()) { $schema.Add($pair.Key, $pair.Value.DeepClone()) }
    $schema.Add('$defs', $Definition.DeepClone())
    [bool](Test-Json -Json $Json -Schema $schema.ToJsonString() -ErrorAction SilentlyContinue)
}

function Add-SchemaViolation {
    # Test-Json names no place for most violations, so the places are found by asking it about each part: a member that is required and absent,
    # a member that a closed object does not define, or else the deepest part that it refuses. Only schema names and the plain names of the
    # document are written, never a value.
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][System.Text.Json.Nodes.JsonObject]$Node,
        [Parameter(Mandatory)][System.Text.Json.JsonElement]$Element,
        [Parameter(Mandatory)][AllowEmptyString()][string]$Pointer,
        [Parameter(Mandatory)][System.Text.Json.Nodes.JsonObject]$Definition,
        [Parameter(Mandatory)][AllowEmptyCollection()][System.Collections.Generic.List[string]]$Found
    )

    $part = $Node
    $reference = $Node['$ref']
    if ($null -ne $reference) { $part = $Definition[$reference.GetValue[string]().Split('/')[-1]].AsObject() }
    if (Test-SchemaPart -Json $Element.GetRawText() -Node $part -Definition $Definition) { return }

    $place = if ($Pointer.Length -eq 0) { 'the result' } else { $Pointer }
    $before = $Found.Count
    $kind = $Element.ValueKind
    if ($kind -eq [System.Text.Json.JsonValueKind]::Object -and $null -ne $part['properties']) {
        $properties = $part['properties'].AsObject()
        $present = [System.Collections.Generic.Dictionary[string, System.Text.Json.JsonElement]]::new([System.StringComparer]::Ordinal)
        foreach ($member in $Element.EnumerateObject()) { $present[$member.Name] = $member.Value }
        if ($null -ne $part['required']) {
            foreach ($required in $part['required'].AsArray()) {
                $name = $required.GetValue[string]()
                if (-not $present.ContainsKey($name)) { $Found.Add("${place}: member '$name' is required") }
            }
        }
        $closed = $null -ne $part['additionalProperties'] -and $part['additionalProperties'].GetValueKind() -eq [System.Text.Json.JsonValueKind]::False
        foreach ($name in $present.Keys) {
            if ($properties.ContainsKey($name)) {
                Add-SchemaViolation -Node $properties[$name].AsObject() -Element $present[$name] -Pointer (Join-StagePointer -Pointer $Pointer -Segment $name) -Definition $Definition -Found $Found
            }
            elseif ($closed) { $Found.Add("${place}: member '$(Get-SafeName -Name $name)' is not defined by the stage-result contract") }
        }
    }
    elseif ($kind -eq [System.Text.Json.JsonValueKind]::Array -and $null -ne $part['items']) {
        $index = 0
        foreach ($item in $Element.EnumerateArray()) {
            Add-SchemaViolation -Node $part['items'].AsObject() -Element $item -Pointer (Join-StagePointer -Pointer $Pointer -Segment ([string]$index)) -Definition $Definition -Found $Found
            $index++
        }
    }
    if ($Found.Count -eq $before) { $Found.Add("${place}: the value does not satisfy the stage-result schema") }
}

function Get-RegistryIndex {
    # The registry for the consumers in this module: the rows by name, and the unavailable reasons, both ordinal. One read of the one loader.
    [CmdletBinding()]
    param()

    $registry = Read-CanonicalRegistry
    $row = [System.Collections.Generic.Dictionary[string, object]]::new([System.StringComparer]::Ordinal)
    foreach ($item in $registry.Measurements) { $row[$item.Name] = $item }
    [pscustomobject]@{ Row = $row; Reason = [System.Collections.Generic.HashSet[string]]::new([string[]]$registry.UnavailableReasons, [System.StringComparer]::Ordinal) }
}

function Get-MeasurementProblem {
    # What is wrong with one measurement, as { Member, Text } objects: the name (the stage-result contract takes lowercase letters and digits), the unit (the registry's
    # when the name is canonical, compared exactly) and the value (a number, except that the unit utc takes a real UTC timestamp that ends with Z). The texts name members and registry units and never a value that the caller passed.
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [AllowNull()][object]$Name,
        [AllowNull()][object]$Value,
        [AllowNull()][object]$Unit,
        [Parameter(Mandatory)][object]$Index
    )

    $problem = [System.Collections.Generic.List[object]]::new()
    $row = $null
    if ($Name -isnot [string] -or $Name -cnotmatch $script:MeasurementNamePattern) {
        if ($Name -is [string] -and $Index.Row.ContainsKey($Name)) {
            $problem.Add([pscustomobject]@{ Member = 'name'; Text = 'is a canonical name that a measurement cannot carry: the stage-result contract takes lowercase letters and digits only in a name' })
        }
        else { $problem.Add([pscustomobject]@{ Member = 'name'; Text = 'must be lowercase letters and digits in dotted segments, for example restore.job.duration' }) }
    }
    else { $null = $Index.Row.TryGetValue($Name, [ref]$row) }

    $isUtc = $Unit -is [string] -and [string]::Equals($Unit, 'utc', [System.StringComparison]::Ordinal)
    if ($Unit -isnot [string] -or $Unit.Length -eq 0) { $problem.Add([pscustomobject]@{ Member = 'unit'; Text = 'must be a text that is not empty' }) }
    elseif ($null -ne $row -and -not [string]::Equals($Unit, $row.Unit, [System.StringComparison]::Ordinal)) {
        $problem.Add([pscustomobject]@{ Member = 'unit'; Text = "must be '$($row.Unit)' for a canonical name" })
    }

    if ($isUtc) {
        if ($Value -isnot [string] -or $null -eq (ConvertTo-StageInstant -Text $Value) -or -not $Value.EndsWith('Z', [System.StringComparison]::Ordinal)) {
            $problem.Add([pscustomobject]@{ Member = 'value'; Text = 'must be a real date and time in UTC written with the letter Z when the unit is utc' })
        }
    }
    elseif ($null -eq (ConvertTo-ScanDouble -Value $Value)) {
        $problem.Add([pscustomobject]@{ Member = 'value'; Text = 'must be a finite number unless the unit is utc' })
    }
    $problem.ToArray()
}

function Test-ResultRule {
    # The rules that a schema cannot say, for a result that the schema accepts (the tree is the parsed text, so every string is what it says).
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][object]$Tree,
        [Parameter(Mandatory)][AllowEmptyCollection()][System.Collections.Generic.List[string]]$Errors,
        [Parameter(Mandatory)][AllowEmptyCollection()][System.Collections.Generic.List[string]]$Warnings
    )

    $native = [string]::Equals([string]$Tree.schemaVersion, $script:NativeSchemaVersion, [System.StringComparison]::Ordinal)
    $started = ConvertTo-StageInstant -Text $Tree.startedAt
    $completed = ConvertTo-StageInstant -Text $Tree.completedAt
    if ($null -eq $started) { $Errors.Add('startedAt: is not a real date and time') }
    if ($null -eq $completed) { $Errors.Add('completedAt: is not a real date and time') }
    if ($null -ne $started -and $null -ne $completed -and $started -gt $completed) { $Errors.Add('startedAt: is after completedAt') }

    $coverage = $Tree.coverage
    $state = [string]$coverage.state
    $isUnavailable = [string]::Equals($state, 'unavailable', [System.StringComparison]::Ordinal)
    if ([string]::Equals($state, 'complete', [System.StringComparison]::Ordinal)) {
        if ([System.Numerics.BigInteger]$coverage.scope.inspected -ne [System.Numerics.BigInteger]$coverage.scope.total) {
            $Errors.Add('coverage/scope: a complete result inspected everything, so inspected must equal total')
        }
    }
    elseif ([string]::Equals($state, 'not-applicable', [System.StringComparison]::Ordinal) -and @($Tree.findings).Count -gt 0) {
        $Errors.Add('findings: a not-applicable result carries no finding')
    }

    $measurements = @()
    if ($native) { $measurements = @($Tree.measurements) }
    $index = if ($measurements.Count -gt 0 -or $isUnavailable) { Get-RegistryIndex } else { $null }
    if ($isUnavailable) {
        $reason = [string]$coverage.reason
        if (-not $index.Reason.Contains($reason)) {
            $shown = if ($reason -cmatch $script:TokenPattern) { "'$reason'" } else { 'that is not a token' }
            $Warnings.Add("coverage/reason: the unavailable reason $shown is not in the canonical registry")
        }
    }
    for ($position = 0; $position -lt $measurements.Count; $position++) {
        $measurement = $measurements[$position]
        $place = "measurements/$position"
        foreach ($item in @(Get-MeasurementProblem -Name $measurement.name -Value $measurement.value -Unit $measurement.unit -Index $index)) {
            $Errors.Add("${place}: member $($item.Member) $($item.Text)")
        }
        if ([string]::Equals([string]$measurement.source, 'in-guest', [System.StringComparison]::Ordinal) -and -not $script:InGuestStage.Contains([string]$Tree.stage)) {
            $Errors.Add("${place}: member source in-guest is for the stages integrity and functional only")
        }
        if (-not $index.Row.ContainsKey([string]$measurement.name)) {
            $Warnings.Add("${place}: the name '$($measurement.name)' is not in the canonical registry")
        }
    }
}

function Invoke-ResultCheck {
    # The whole check of a result text, in this order: the JSON (no member twice), the secrets, the stage-result schema (the verdict is Test-Json's, on
    # the whole schema; the places are found branch by branch) and then the rules that a schema cannot say. Returns Valid, Errors, Warnings and
    # the parsed Tree, which is $null when the text is no JSON.
    [CmdletBinding()]
    param([Parameter(Mandatory)][AllowEmptyString()][string]$Text)

    $errors = [System.Collections.Generic.List[string]]::new()
    $warnings = [System.Collections.Generic.List[string]]::new()
    $tree = $null
    try { $tree = ConvertFrom-StageJsonText -Text $Text }
    catch { $errors.Add($(if ($_.FullyQualifiedErrorId -ceq 'StageJsonInvalid') { $_.Exception.Message } else { 'The text could not be read as JSON.' })) }

    if ($errors.Count -eq 0) {
        foreach ($place in @(Find-TokenShape -Node $tree -Pointer '')) { $errors.Add("${place}: a string that has the shape of a token or of a signed URL") }
        $schemaText = Get-ResultSchemaText
        $accepted = $false
        try { $accepted = [bool](Test-Json -Json $Text -Schema $schemaText -ErrorAction SilentlyContinue) }
        catch { $accepted = $false }
        if ($accepted) { Test-ResultRule -Tree $tree -Errors $errors -Warnings $warnings }
        else {
            $version = Get-StageMember -InputObject $tree -Name 'schemaVersion'
            $branch = $null
            if ($tree -isnot [System.Management.Automation.PSCustomObject]) { $errors.Add('the result: is not a JSON object') }
            elseif ($version -is [string] -and [string]::Equals($version, $script:NativeSchemaVersion, [System.StringComparison]::Ordinal)) { $branch = 'nativeResult' }
            elseif ($version -is [string] -and [string]::Equals($version, $script:ScanSchemaVersion, [System.StringComparison]::Ordinal)) { $branch = 'legacyScanResult' }
            else { $errors.Add("the result: schemaVersion must be '$script:NativeSchemaVersion' (a stage module result) or '$script:ScanSchemaVersion' (a scan result)") }
            if ($null -ne $branch) {
                $definition = [System.Text.Json.Nodes.JsonNode]::Parse($schemaText).AsObject()['$defs'].AsObject()
                $document = [System.Text.Json.JsonDocument]::Parse($Text)
                try {
                    $found = [System.Collections.Generic.List[string]]::new()
                    Add-SchemaViolation -Node $definition[$branch].AsObject() -Element $document.RootElement -Pointer '' -Definition $definition -Found $found
                    foreach ($violation in $found) { $errors.Add($violation) }
                }
                finally { $document.Dispose() }
            }
            if ($errors.Count -eq 0) { $errors.Add('the result: does not satisfy the stage-result schema') }
        }
    }
    [pscustomobject]@{ Valid = ($errors.Count -eq 0); Errors = [string[]]$errors.ToArray(); Warnings = [string[]]$warnings.ToArray(); Tree = $tree }
}

function Test-StageModuleResult {
    <#
    .SYNOPSIS
        Checks a stage module result against the stage-result contract and the rules that a schema cannot say.

    .DESCRIPTION
        Give the result as an object (-Result), as JSON text (-Json) or as a file (-Path). Returns { Valid, Errors, Warnings } and never throws
        for a value that is no result: null, a number, broken JSON and an empty text give Valid false with an error that says so. It throws only
        when the environment is broken: CanonicalRegistryError for a registry that is missing or invalid, StageModuleSchemaInvalid for a
        stage-result schema that is missing, unreadable or accepts an empty object.

        The verdict of the schema is Test-Json's, on the whole schema (a native result, schemaVersion 2.0, or a legacy scan result, 1.0). An
        object is written as JSON text first, with a date as its text in UTC, and read back as text, so a timestamp with seven fractional digits
        and an offset is checked as written. The errors name the place of a violation as a JSON pointer, for example coverage/reason or
        measurements/0/unit, and never a value.

        Beyond the schema: startedAt and completedAt are real instants and the start is not after the end (compared as instants, not as text);
        a complete result inspected everything; a not-applicable result carries no finding; in a native result a measurement has the unit
        that the registry gives its canonical name, a number for a value except that the unit utc takes a real UTC timestamp that ends with Z, and the source in-guest only in a module of the stage integrity or functional; no string has the shape of a signed token, of a
        SAS signature or of a storage key; and a member is never written twice.

        A measurement name that is well formed and not in the registry, and an unavailable reason that the registry does not list, are
        warnings and never errors: the registry grows by amendment, and a module may be ahead of it.

    .PARAMETER Result
        The result as an object: a custom object, a dictionary, or what ConvertFrom-Json gives.

    .PARAMETER Json
        The result as JSON text.

    .PARAMETER Path
        The path of a UTF-8 JSON file.

    .EXAMPLE
        (Test-StageModuleResult -Json $text).Errors
    #>
    [CmdletBinding(DefaultParameterSetName = 'Result')]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory, Position = 0, ParameterSetName = 'Result')][AllowNull()][object]$Result,
        [Parameter(Mandatory, ParameterSetName = 'Json')][AllowNull()][AllowEmptyString()][string]$Json,
        [Parameter(Mandatory, ParameterSetName = 'Path')][ValidateNotNullOrEmpty()][string]$Path
    )

    $text = $null
    $unreadable = $null
    switch ($PSCmdlet.ParameterSetName) {
        'Json' { $text = [string]$Json }
        'Path' {
            try { $text = [System.IO.File]::ReadAllText($PSCmdlet.GetUnresolvedProviderPathFromPSPath($Path), $script:Utf8Strict) }
            catch { $unreadable = 'the file cannot be read as UTF-8 text' }
        }
        default {
            try { $text = ConvertTo-StageJsonText -InputObject $Result }
            catch { $unreadable = 'the value cannot be written as JSON' }
        }
    }
    if ($null -ne $unreadable) { return [pscustomobject][ordered]@{ Valid = $false; Errors = [string[]]@($unreadable); Warnings = [string[]]@() } }

    $check = Invoke-ResultCheck -Text $text
    [pscustomobject][ordered]@{ Valid = $check.Valid; Errors = $check.Errors; Warnings = $check.Warnings }
}

function New-StageMeasurement {
    <#
    .SYNOPSIS
        Builds one stage-result measurement { name, value, unit, source, observedAt } that is valid by construction.

    .DESCRIPTION
        The name is lowercase letters and digits in dotted segments (restore.job.duration). When the name is canonical the unit is the
        registry's, compared exactly. The value is a finite number, except that the unit utc takes a real UTC timestamp written with the letter Z: give a [datetime], a [datetimeoffset] or the text, and a date is written as its text in UTC with seven fractional digits. The unit
        is compared exactly, so UTC, Utc and utc followed by a space are other units, which take a number. A violation throws
        StageModuleResultInvalid; the message names the member (name, unit, value or source) and never repeats what was passed.

        Every canonical name of the stage-module specification is spelt in lowercase letters, digits and dots (posture.items.neverDrilled was renamed to
        posture.items.neverdrilled), so a call with a canonical name passes the stage-result contract name rule.

    .PARAMETER ObservedAt
        When the value was observed; the default is now.

    .EXAMPLE
        New-StageMeasurement -Name 'restore.job.duration' -Value 612.4 -Unit 's' -Source platform
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][string]$Name,
        [Parameter(Mandatory)][object]$Value,
        [Parameter(Mandatory)][ValidateNotNullOrEmpty()][string]$Unit,
        [Parameter(Mandatory)][ValidateSet('platform', 'forge-timer', 'in-guest', IgnoreCase = $false)][string]$Source,
        [datetimeoffset]$ObservedAt = [datetimeoffset]::UtcNow
    )

    # ValidateSet compares with the culture, so a value with an ignorable character can pass it: check again, ordinally.
    if (-not $script:Sources.Contains($Source)) { throw (New-StageError -ErrorId 'StageModuleResultInvalid' -Message 'The measurement is not valid: member source must be platform, forge-timer or in-guest.') }
    $written = $Value
    if ([string]::Equals($Unit, 'utc', [System.StringComparison]::Ordinal) -and ($Value -is [datetime] -or $Value -is [datetimeoffset])) { $written = Format-StageTimestamp -Value $Value }
    $problem = @(Get-MeasurementProblem -Name $Name -Value $written -Unit $Unit -Index (Get-RegistryIndex))
    if ($problem.Count -gt 0) {
        throw (New-StageError -ErrorId 'StageModuleResultInvalid' -Message ('The measurement is not valid: ' + (($problem | ForEach-Object { "member $($_.Member) $($_.Text)" }) -join '; ') + '.'))
    }
    [pscustomobject][ordered]@{ name = $Name; value = $written; unit = $Unit; source = $Source; observedAt = (Format-StageTimestamp -Value $ObservedAt) }
}

function ConvertTo-OrderedMember {
    # The members of a dictionary or a custom object as an ordinal ordered dictionary: the names of -Order first, in that order, then every other
    # member as it is. A member in another letter case is another member here, and the schema refuses it. $null for anything else.
    [CmdletBinding()]
    [OutputType([System.Collections.Specialized.OrderedDictionary])]
    param(
        [AllowNull()][object]$InputObject,
        [Parameter(Mandatory)][string[]]$Order
    )

    $own = [System.Collections.Specialized.OrderedDictionary]::new([System.StringComparer]::Ordinal)
    if ($InputObject -is [System.Collections.IDictionary]) {
        foreach ($pair in $InputObject.GetEnumerator()) { $own[[string]$pair.Key] = $pair.Value }
    }
    elseif ($null -ne $InputObject -and $InputObject -isnot [string] -and $InputObject.PSObject.BaseObject -is [System.Management.Automation.PSCustomObject]) {
        foreach ($property in $InputObject.PSObject.Properties) { $own[$property.Name] = $property.Value }
    }
    else { return $null }

    $ordered = [System.Collections.Specialized.OrderedDictionary]::new([System.StringComparer]::Ordinal)
    foreach ($name in $Order) { if ($own.Contains($name)) { $ordered[$name] = $own[$name] } }
    foreach ($name in $own.Keys) { if (-not $ordered.Contains($name)) { $ordered[$name] = $own[$name] } }
    $ordered
}

function ConvertTo-StageScope {
    # The scope of a coverage as the stage-result contract writes it: unit, then total, inspected, skipped, timedOut and failed as non-negative whole numbers.
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([Parameter(Mandatory)][object]$Scope)

    $unit = Get-StageMember -InputObject $Scope -Name 'unit'
    if ($unit -isnot [string] -or $unit.Length -eq 0) { throw (New-StageError -ErrorId 'StageModuleResultInvalid' -Message 'The scope has no unit, or the unit is not a text that is not empty.') }
    $normalized = [ordered]@{ unit = $unit }
    foreach ($name in $script:ScopeCount) {
        $value = Get-StageMember -InputObject $Scope -Name $name
        if ($null -eq $value) { throw (New-StageError -ErrorId 'StageModuleResultInvalid' -Message "The scope has no '$name'.") }
        $number = 0L
        if ($value -is [bool] -or -not [long]::TryParse([string]$value, [System.Globalization.NumberStyles]::Integer, $script:Invariant, [ref]$number) -or $number -lt 0) {
            throw (New-StageError -ErrorId 'StageModuleResultInvalid' -Message "The scope '$name' must be a non-negative whole number.")
        }
        $normalized[$name] = $number
    }
    [pscustomobject]$normalized
}

function New-StageModuleResult {
    <#
    .SYNOPSIS
        Builds one native stage-module result (schemaVersion 2.0) that is valid by construction.

    .DESCRIPTION
        A module knows neither its mode nor whether it is required: the profile decides, and the orchestrator stamps both on the result it keeps,
        so they default to advisory and false. The builder writes the members in the order of the contract and the times in UTC with seven
        fractional digits and a Z, and derives durationMs from them. findings and measurements are always arrays, and there are no scores,
        because dimension scores are derived.
        StartedAt and CompletedAt are [datetime] values that are written in UTC: a value of the kind Unspecified is read as local time, as .NET
        reads it, so give a value of the kind Utc when the instant matters.

        The builder checks what has a clear message (a state other than complete needs a reason; complete and partial need a scope; complete
        needs inspected equal to total and a fraction of 1; a partial result with no fraction gets inspected over total; startedAt is not after
        completedAt) and then passes the object through Test-StageModuleResult, so a result that leaves this function is valid. A violation
        throws StageModuleResultInvalid; the message names members and places and never repeats a value the caller passed. The arguments are not
        changed.

        A finding or a measurement is a hashtable or an object with the members of the stage-result contract; its members are written in the order of the contract and
        a member that the stage-result contract does not define is kept, so that the check refuses it. Build a measurement with New-StageMeasurement.

    .PARAMETER Scope
        A hashtable or object with unit, total, inspected, skipped, timedOut and failed.

    .EXAMPLE
        New-StageModuleResult -Stage restore -ModuleId 'example-restore-provider' -CoverageState complete -Scope @{ unit = 'restored-ref'; total = 1; inspected = 1; skipped = 0; timedOut = 0; failed = 0 }
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][ValidateSet('protect', 'deploy', 'restore', 'integrity', 'scan', 'functional', 'score', 'respond', IgnoreCase = $false)][string]$Stage,
        [Parameter(Mandatory)][ValidatePattern('^[a-z0-9][a-z0-9-]{0,63}(?![\s\S])', Options = 'None')][string]$ModuleId,
        [ValidateNotNullOrEmpty()][string]$ModuleVersion = '1.0.0',
        [ValidatePattern('^[a-z0-9][a-z0-9-]{0,63}(?![\s\S])', Options = 'None')][string]$ModuleClass,
        [ValidateSet('ga', 'preview', 'oss', 'planned', IgnoreCase = $false)][string]$Maturity,
        [string[]]$Source = @(),
        [ValidateSet('gate', 'advisory', IgnoreCase = $false)][string]$Mode = 'advisory',
        [bool]$Required = $false,
        [datetime]$StartedAt = [datetime]::UtcNow,
        [datetime]$CompletedAt = [datetime]::UtcNow,
        [Parameter(Mandatory)][ValidateSet('complete', 'partial', 'skipped', 'unavailable', 'not-applicable', IgnoreCase = $false)][string]$CoverageState,
        [string]$Reason,
        [object]$Scope,
        [ValidateRange(0.0, 1.0)][double]$Fraction,
        [AllowNull()][AllowEmptyCollection()][object[]]$Finding = @(),
        [AllowNull()][AllowEmptyCollection()][object[]]$Measurement = @(),
        [string]$ArtifactPath,
        [string[]]$QueryId = @(),
        [ValidateRange(0.0, [double]::MaxValue)][double]$EstimatedUsd,
        [ValidateRange(0.0, [double]::MaxValue)][double]$MeasuredUsd,
        [ValidateRange(0.0, [double]::MaxValue)][double]$MeteredUnits,
        [string]$CostUnit
    )

    if ($StartedAt.ToUniversalTime() -gt $CompletedAt.ToUniversalTime()) { throw (New-StageError -ErrorId 'StageModuleResultInvalid' -Message 'startedAt is after completedAt.') }
    $isComplete = [string]::Equals($CoverageState, 'complete', [System.StringComparison]::Ordinal)
    $isPartial = [string]::Equals($CoverageState, 'partial', [System.StringComparison]::Ordinal)
    if (-not $isComplete -and [string]::IsNullOrEmpty($Reason)) { throw (New-StageError -ErrorId 'StageModuleResultInvalid' -Message "A coverage state of '$CoverageState' needs a reason.") }
    if (($isComplete -or $isPartial) -and $null -eq $Scope) { throw (New-StageError -ErrorId 'StageModuleResultInvalid' -Message "A coverage state of '$CoverageState' needs a scope.") }

    $coverage = [ordered]@{ state = $CoverageState }
    if (-not [string]::IsNullOrEmpty($Reason)) { $coverage['reason'] = $Reason }
    $derivedFraction = 0.0
    if ($null -ne $Scope) {
        $scopeOut = ConvertTo-StageScope -Scope $Scope
        $coverage['scope'] = $scopeOut
        if ($isComplete) {
            if ($scopeOut.inspected -ne $scopeOut.total) { throw (New-StageError -ErrorId 'StageModuleResultInvalid' -Message 'A complete result inspected everything: inspected must equal total.') }
            $derivedFraction = 1.0
        }
        elseif ($isPartial -and $scopeOut.total -gt 0) { $derivedFraction = [System.Math]::Min(1.0, [double]$scopeOut.inspected / [double]$scopeOut.total) }
    }
    $coverageFraction = $derivedFraction
    if ($PSBoundParameters.ContainsKey('Fraction')) { $coverageFraction = $Fraction }
    if ($isComplete -and $coverageFraction -ne 1.0) { throw (New-StageError -ErrorId 'StageModuleResultInvalid' -Message 'A complete result has a fraction of 1.') }
    $coverage['fraction'] = $coverageFraction

    $module = [ordered]@{ id = $ModuleId; version = $ModuleVersion }
    if ($PSBoundParameters.ContainsKey('ModuleClass')) { $module['class'] = $ModuleClass }
    if ($PSBoundParameters.ContainsKey('Maturity')) { $module['maturity'] = $Maturity }
    $module['sources'] = [string[]]@($Source)

    $findings = [System.Collections.Generic.List[object]]::new()
    foreach ($item in @($Finding)) {
        if ($null -eq $item) { continue }
        $copy = ConvertTo-OrderedMember -InputObject $item -Order $script:FindingOrder
        if ($null -eq $copy) { throw (New-StageError -ErrorId 'StageModuleResultInvalid' -Message 'A finding is not an object.') }
        $findings.Add([pscustomobject]$copy)
    }
    $measurements = [System.Collections.Generic.List[object]]::new()
    foreach ($item in @($Measurement)) {
        if ($null -eq $item) { continue }
        $copy = ConvertTo-OrderedMember -InputObject $item -Order $script:MeasurementOrder
        if ($null -eq $copy) { throw (New-StageError -ErrorId 'StageModuleResultInvalid' -Message 'A measurement is not an object.') }
        $measurements.Add([pscustomobject]$copy)
    }

    $result = [ordered]@{
        schemaVersion = $script:NativeSchemaVersion
        stage         = $Stage
        module        = [pscustomobject]$module
        mode          = $Mode
        required      = $Required
        startedAt     = Format-StageTimestamp -Value $StartedAt
        completedAt   = Format-StageTimestamp -Value $CompletedAt
        durationMs    = [long][System.Math]::Round(($CompletedAt.ToUniversalTime() - $StartedAt.ToUniversalTime()).TotalMilliseconds)
        coverage      = [pscustomobject]$coverage
        findings      = $findings.ToArray()
        measurements  = $measurements.ToArray()
    }
    if (-not [string]::IsNullOrEmpty($ArtifactPath) -or @($QueryId).Count -gt 0) {
        $evidence = [ordered]@{}
        if (-not [string]::IsNullOrEmpty($ArtifactPath)) { $evidence['artifactPath'] = $ArtifactPath }
        if (@($QueryId).Count -gt 0) { $evidence['queryIds'] = [string[]]@($QueryId) }
        $result['evidence'] = [pscustomobject]$evidence
    }
    $cost = [ordered]@{}
    if ($PSBoundParameters.ContainsKey('EstimatedUsd')) { $cost['estimatedUsd'] = $EstimatedUsd }
    if ($PSBoundParameters.ContainsKey('MeasuredUsd')) { $cost['measuredUsd'] = $MeasuredUsd }
    if ($PSBoundParameters.ContainsKey('MeteredUnits')) { $cost['meteredUnits'] = $MeteredUnits }
    if (-not [string]::IsNullOrEmpty($CostUnit)) { $cost['unit'] = $CostUnit }
    if ($cost.Count -gt 0) { $result['cost'] = [pscustomobject]$cost }

    $built = [pscustomobject]$result
    $check = Test-StageModuleResult -Result $built
    if (-not $check.Valid) { throw (New-StageError -ErrorId 'StageModuleResultInvalid' -Message ('The stage module result is not valid: ' + ($check.Errors -join '; ') + '.')) }
    $built
}

function ConvertTo-StageModuleResultFromScan {
    <#
    .SYNOPSIS
        Adapts a legacy scan result (the scan-result contract, schemaVersion 1.0) to a native stage result of the stage scan.

    .DESCRIPTION
        The scan result is read as text, so a string stays what it says: the timestamps keep their fractional digits and their offset, and a number
        keeps its digits. engine becomes module (id, version and sources; the class and the maturity only when the caller gives them), the stage is
        scan, measurements is empty, and every other member is carried as it is. The input is checked first as a scan result, and the result as a
        native one. A date in the input (what ConvertFrom-Json gives) is written as UTC text, which is the one place where a zone is not kept: it
        is the type that lost it. A violation throws StageResultConversionRefused.

        The native contract has no scores, because dimension scores are derived, so the reverse direction cannot give back scores.securityScore.

    .PARAMETER ScanResult
        A scan result, as what ConvertFrom-Json gives or as an object that keeps its text.

    .EXAMPLE
        ConvertTo-StageModuleResultFromScan -ScanResult $scanResult -ModuleClass malware -Maturity ga
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][object]$ScanResult,
        [ValidatePattern('^[a-z0-9][a-z0-9-]{0,63}(?![\s\S])', Options = 'None')][string]$ModuleClass,
        [ValidateSet('ga', 'preview', 'oss', 'planned', IgnoreCase = $false)][string]$Maturity
    )

    $scan = Invoke-ResultCheck -Text (ConvertTo-StageJsonText -InputObject $ScanResult)
    if (-not $scan.Valid -or -not [string]::Equals([string](Get-StageMember -InputObject $scan.Tree -Name 'schemaVersion'), $script:ScanSchemaVersion, [System.StringComparison]::Ordinal)) {
        throw (New-StageError -ErrorId 'StageResultConversionRefused' -Message ('The input is not a valid scan result (schemaVersion 1.0): ' + ($scan.Errors -join '; ') + '.'))
    }
    $tree = $scan.Tree
    $module = [ordered]@{ id = $tree.engine.id; version = $tree.engine.version }
    if ($PSBoundParameters.ContainsKey('ModuleClass')) { $module['class'] = $ModuleClass }
    if ($PSBoundParameters.ContainsKey('Maturity')) { $module['maturity'] = $Maturity }
    if ($null -ne $tree.engine.PSObject.Properties['sources']) { $module['sources'] = $tree.engine.sources }

    $native = [ordered]@{
        schemaVersion = $script:NativeSchemaVersion
        stage         = 'scan'
        module        = [pscustomobject]$module
        mode          = $tree.mode
        required      = $tree.required
        startedAt     = $tree.startedAt
        completedAt   = $tree.completedAt
        durationMs    = $tree.durationMs
        coverage      = $tree.coverage
        findings      = $tree.findings
        measurements  = [object[]]@()
    }
    foreach ($name in @('evidence', 'cost')) { if ($null -ne $tree.PSObject.Properties[$name]) { $native[$name] = $tree.$name } }

    $built = [pscustomobject]$native
    $check = Test-StageModuleResult -Result $built
    if (-not $check.Valid) { throw (New-StageError -ErrorId 'StageResultConversionRefused' -Message ('The scan result does not make a valid stage result: ' + ($check.Errors -join '; ') + '.')) }
    $built
}

function ConvertTo-ScanEngineResultFromStage {
    <#
    .SYNOPSIS
        Adapts a native stage result of the stage scan back to a legacy scan result (the scan-result contract, schemaVersion 1.0).

    .DESCRIPTION
        The result is checked first as a native result. It is refused (StageResultConversionRefused) when the scan-result contract cannot hold it: a stage other than
        scan, a measurement, or a finding in a category that only the stage-result contract has. module becomes engine (id, version and sources); the class and the
        maturity, which are descriptor metadata, and cost.measuredUsd, the one cost member that the scan-result contract does not have, are dropped, and a cost that
        had only that member is dropped whole. No scores member is written. The text of every other member is carried as it is.

    .PARAMETER Result
        A native stage result, as an object or as what ConvertFrom-Json gives.

    .EXAMPLE
        ConvertTo-ScanEngineResultFromStage -Result $native
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([Parameter(Mandatory)][object]$Result)

    $stage = Invoke-ResultCheck -Text (ConvertTo-StageJsonText -InputObject $Result)
    if (-not $stage.Valid -or -not [string]::Equals([string](Get-StageMember -InputObject $stage.Tree -Name 'schemaVersion'), $script:NativeSchemaVersion, [System.StringComparison]::Ordinal)) {
        throw (New-StageError -ErrorId 'StageResultConversionRefused' -Message ('The input is not a valid stage module result (schemaVersion 2.0): ' + ($stage.Errors -join '; ') + '.'))
    }
    $tree = $stage.Tree
    if (-not [string]::Equals([string]$tree.stage, 'scan', [System.StringComparison]::Ordinal)) {
        throw (New-StageError -ErrorId 'StageResultConversionRefused' -Message 'Only a result of the stage scan can be written as a scan result.')
    }
    if (@($tree.measurements).Count -gt 0) { throw (New-StageError -ErrorId 'StageResultConversionRefused' -Message 'A scan result has no measurements, so a result that carries one cannot be written as a scan result.') }
    foreach ($finding in @($tree.findings)) {
        if (-not $script:ScanCategories.Contains([string]$finding.category)) {
            throw (New-StageError -ErrorId 'StageResultConversionRefused' -Message 'A finding is in a category that only the stage-result contract has, so the result cannot be written as a scan result.')
        }
    }

    $engine = [ordered]@{ id = $tree.module.id; version = $tree.module.version }
    if ($null -ne $tree.module.PSObject.Properties['sources']) { $engine['sources'] = $tree.module.sources }
    $scan = [ordered]@{
        schemaVersion = $script:ScanSchemaVersion
        engine        = [pscustomobject]$engine
        mode          = $tree.mode
        required      = $tree.required
        startedAt     = $tree.startedAt
        completedAt   = $tree.completedAt
        durationMs    = $tree.durationMs
        coverage      = $tree.coverage
        findings      = $tree.findings
    }
    if ($null -ne $tree.PSObject.Properties['evidence']) { $scan['evidence'] = $tree.evidence }
    if ($null -ne $tree.PSObject.Properties['cost']) {
        $cost = [ordered]@{}
        foreach ($property in $tree.cost.PSObject.Properties) { if (-not [string]::Equals($property.Name, 'measuredUsd', [System.StringComparison]::Ordinal)) { $cost[$property.Name] = $property.Value } }
        if ($cost.Count -gt 0) { $scan['cost'] = [pscustomobject]$cost }
    }

    $built = [pscustomobject]$scan
    $check = Test-StageModuleResult -Result $built
    if (-not $check.Valid) { throw (New-StageError -ErrorId 'StageResultConversionRefused' -Message ('The stage result does not make a valid scan result: ' + ($check.Errors -join '; ') + '.')) }
    $built
}

Export-ModuleMember -Function New-StageModuleResult, New-StageMeasurement, Test-StageModuleResult, Get-CanonicalMeasurementName, ConvertTo-StageModuleResultFromScan, ConvertTo-ScanEngineResultFromStage
