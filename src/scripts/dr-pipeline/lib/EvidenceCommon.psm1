#Requires -Version 7.4

<#
.SYNOPSIS
    EvidenceCommon: the one canonical-JSON serializer, the one hash recipe and the one date-safe JSON reader of the repository.

.DESCRIPTION
    Every hash that the evidence chain records (a bundle, an artifact, a trigger id, an incident key) is computed here, over the bytes that ConvertTo-CanonicalJson writes, so that PowerShell, C# and the
    consumers of this module agree to the byte. The pinned names are ConvertTo-CanonicalJson and Get-EvidenceHash; Read-EvidenceJson is the date-safe
    reader that the incident-response group's Read-AireJson delegates to. A second canonicalizer, hash function or reader anywhere in the repository is a defect.

    The one hash recipe. Every hash is Get-EvidenceHash -InputObject <object> (the Object set, which canonicalizes first). The text that ConvertTo-CanonicalJson returns is never passed to -InputObject: that
    hashes a JSON string and gives another digest. -Bytes and -Path serve read-backs and bundle.json, and agree with the object form on the same bytes. An incident id is hashed as the object
    @{incidentId = <id>}, never as a bare string.

    This module reads no clock, no file other than the one a caller names and no environment variable, and writes nothing.
#>

Set-StrictMode -Version Latest

$script:Invariant = [System.Globalization.CultureInfo]::InvariantCulture
$script:Utf8NoBom = [System.Text.UTF8Encoding]::new($false)
$script:Utf8Strict = [System.Text.UTF8Encoding]::new($false, $true)
# The deepest nesting of containers that is written or read: 64 levels, the default of System.Text.Json. A circular reference ends here.
$script:MaxDepth = 64
# A string that holds only characters that are written as they are: U+0020 to U+007E without the quote (U+0022) and the backslash (U+005C).
$script:PlainText = [regex]::new('\A[\x20\x21\x23-\x5B\x5D-\x7E]*\z', [System.Text.RegularExpressions.RegexOptions]::CultureInvariant)
$script:SafeKey = [regex]::new('\A[A-Za-z0-9_.-]{1,64}\z', [System.Text.RegularExpressions.RegexOptions]::CultureInvariant)

# The limits of the raw-content guard (Assert-EvidenceContent): a string value, an artifact and a bundle.
$script:MaxStringLength = 2048
$script:MaxArtifactBytes = 1048576
$script:MaxBundleBytes = 20971520
# The canaries of the raw-content guard, each with the reason word of the refusal: a PEM private key block, AccountKey=, SharedAccessSignature, a bearer token, a JWT-shaped string and client_secret.
$script:Canary = @(
    [pscustomobject]@{ Reason = 'private-key'; Pattern = [regex]::new('-----BEGIN [A-Z0-9 ]{0,40}PRIVATE KEY[A-Z ]{0,10}-----', [System.Text.RegularExpressions.RegexOptions]::CultureInvariant) }
    [pscustomobject]@{ Reason = 'account-key'; Pattern = [regex]::new('AccountKey\s*=', [System.Text.RegularExpressions.RegexOptions]::CultureInvariant -bor [System.Text.RegularExpressions.RegexOptions]::IgnoreCase) }
    [pscustomobject]@{ Reason = 'shared-access-signature'; Pattern = [regex]::new('SharedAccessSignature', [System.Text.RegularExpressions.RegexOptions]::CultureInvariant -bor [System.Text.RegularExpressions.RegexOptions]::IgnoreCase) }
    [pscustomobject]@{ Reason = 'bearer-token'; Pattern = [regex]::new('\bBearer\s+[A-Za-z0-9\-._~+/]{16,}=*', [System.Text.RegularExpressions.RegexOptions]::CultureInvariant -bor [System.Text.RegularExpressions.RegexOptions]::IgnoreCase) }
    [pscustomobject]@{ Reason = 'jwt'; Pattern = [regex]::new('\beyJ[A-Za-z0-9_-]{5,}\.[A-Za-z0-9_-]{4,}\.[A-Za-z0-9_-]*', [System.Text.RegularExpressions.RegexOptions]::CultureInvariant) }
    [pscustomobject]@{ Reason = 'client-secret'; Pattern = [regex]::new('client_secret', [System.Text.RegularExpressions.RegexOptions]::CultureInvariant -bor [System.Text.RegularExpressions.RegexOptions]::IgnoreCase) }
)

# The names of Get-EvidencePath and the relative path of each (forward slashes). The directory that a name is relative to is in the help of Get-EvidencePath.
$script:EvidencePathTable = [System.Collections.Specialized.OrderedDictionary]::new([System.StringComparer]::Ordinal)
foreach ($entry in @(
        @('EvidenceDirectory', 'evidence'), @('WorkDirectory', 'evidence/work'), @('BundleDirectory', 'evidence/bundle'), @('RetentionState', 'evidence/retention-state.json'),
        @('ExportState', 'export-state.json'), @('ComplianceMapping', 'compliance-mapping.json'), @('OtelSpans', 'otel/spans.json'),
        @('ReportFile', 'report.html'), @('OscalDirectory', 'oscal'), @('CloudEventsFile', 'cloudevents.ndjson'),
        @('BundleFile', 'bundle.json'), @('ResultsDirectory', 'results'), @('SealDirectory', 'seal'),
        @('SignatureFile', 'seal/signature.json'), @('LedgerFile', 'seal/ledger.json'), @('AttestationFile', 'seal/attestation.json')
    )) { $script:EvidencePathTable.Add($entry[0], $entry[1]) }

function New-EvidenceCommonError {
    # A typed terminating error: the ErrorRecord's FullyQualifiedErrorId is the name, the Reason word is in Exception.Data and in TargetObject. The message names the rule and the position and never repeats a value.
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'It builds an object in memory and changes nothing.')]
    [CmdletBinding()]
    [OutputType([System.Management.Automation.ErrorRecord])]
    param(
        [Parameter(Mandatory)][string]$ErrorId,
        [Parameter(Mandatory)][string]$Reason,
        [Parameter(Mandatory)][string]$Message
    )

    $exception = [System.InvalidOperationException]::new($Message)
    $exception.Data['Reason'] = $Reason
    [System.Management.Automation.ErrorRecord]::new($exception, $ErrorId, [System.Management.Automation.ErrorCategory]::InvalidData, $Reason)
}

function Get-CanonicalPosition {
    # The position of a value as a JSON pointer. A key is named only when it is short and plain, so that a message never repeats data.
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][AllowEmptyCollection()][AllowEmptyString()][System.Collections.Generic.List[string]]$Stack)

    if ($Stack.Count -eq 0) { return 'the value' }
    '/' + (($Stack | ForEach-Object { if ($script:SafeKey.IsMatch($_)) { $_ } else { '<key>' } }) -join '/')
}

function Add-CanonicalString {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][System.Text.StringBuilder]$Builder,
        [Parameter(Mandatory)][AllowEmptyString()][string]$Text
    )

    [void]$Builder.Append('"')
    if ($script:PlainText.IsMatch($Text)) { [void]$Builder.Append($Text) }
    else {
        foreach ($character in $Text.ToCharArray()) {
            $code = [int]$character
            if ($code -eq 0x22) { [void]$Builder.Append('\"') }
            elseif ($code -eq 0x5C) { [void]$Builder.Append('\\') }
            elseif ($code -ge 0x20 -and $code -le 0x7E) { [void]$Builder.Append($character) }
            else { [void]$Builder.Append('\u').Append($code.ToString('x4', $script:Invariant)) }
        }
    }
    [void]$Builder.Append('"')
}

function Write-CanonicalValue {
    # Appends the canonical text of one value. $Depth is the number of containers around the value; $Stack holds the keys and indexes that lead to it, for a message.
    [CmdletBinding()]
    param(
        [AllowNull()][object]$Value,
        [Parameter(Mandatory)][System.Text.StringBuilder]$Builder,
        [Parameter(Mandatory)][int]$Depth,
        [Parameter(Mandatory)][AllowEmptyCollection()][AllowEmptyString()][System.Collections.Generic.List[string]]$Stack
    )

    if ($null -eq $Value) { [void]$Builder.Append('null'); return }
    $item = $Value
    if ($item -is [System.Management.Automation.PSObject] -and $item -isnot [System.Management.Automation.PSCustomObject]) { $item = $item.PSObject.BaseObject }
    if ($null -eq $item) { [void]$Builder.Append('null'); return }

    if ($item -is [string]) { Add-CanonicalString -Builder $Builder -Text $item; return }
    if ($item -is [bool]) { [void]$Builder.Append($(if ($item) { 'true' } else { 'false' })); return }
    if ($item -is [int] -or $item -is [long] -or $item -is [int16] -or $item -is [byte] -or $item -is [sbyte] -or $item -is [uint16] -or $item -is [uint32] -or $item -is [uint64]) {
        [void]$Builder.Append($item.ToString($script:Invariant))
        return
    }
    if ($item -is [System.Numerics.BigInteger]) { [void]$Builder.Append($item.ToString('D', $script:Invariant)); return }
    if ($item -is [double] -or $item -is [single] -or $item -is [decimal]) {
        $number = [double]$item
        if ([double]::IsNaN($number) -or [double]::IsInfinity($number)) {
            throw (New-EvidenceCommonError -ErrorId 'CanonicalJsonUnsupportedType' -Reason 'non-finite-number' -Message "A number that is not finite (NaN or an infinity) at $(Get-CanonicalPosition -Stack $Stack) has no canonical form.")
        }
        if ($number -eq 0) { [void]$Builder.Append('0') } else { [void]$Builder.Append($number.ToString('R', $script:Invariant)) }
        return
    }

    $isDictionary = $item -is [System.Collections.IDictionary]
    $isObject = $item -is [System.Management.Automation.PSCustomObject]
    if ($isDictionary -or $isObject) {
        if ($Depth + 1 -gt $script:MaxDepth) {
            throw (New-EvidenceCommonError -ErrorId 'CanonicalJsonUnsupportedType' -Reason 'depth' -Message "The value is nested deeper than $($script:MaxDepth) levels at $(Get-CanonicalPosition -Stack $Stack) (a circular reference ends here).")
        }
        $members = [System.Collections.Generic.SortedDictionary[string, object]]::new([System.StringComparer]::Ordinal)
        if ($isDictionary) {
            foreach ($key in $item.Keys) {
                $keyItem = $key
                if ($keyItem -is [System.Management.Automation.PSObject]) { $keyItem = $keyItem.PSObject.BaseObject }
                if ($keyItem -isnot [string]) {
                    throw (New-EvidenceCommonError -ErrorId 'CanonicalJsonUnsupportedType' -Reason 'key-not-string' -Message "A key that is not a string ($($keyItem.GetType().FullName)) at $(Get-CanonicalPosition -Stack $Stack) has no canonical form.")
                }
                $members[$keyItem] = $item[$key]
            }
        }
        else { foreach ($property in $item.PSObject.Properties) { $members[$property.Name] = $property.Value } }
        [void]$Builder.Append('{')
        $first = $true
        foreach ($pair in $members.GetEnumerator()) {
            if (-not $first) { [void]$Builder.Append(',') }
            $first = $false
            Add-CanonicalString -Builder $Builder -Text $pair.Key
            [void]$Builder.Append(':')
            $Stack.Add($pair.Key)
            Write-CanonicalValue -Value $pair.Value -Builder $Builder -Depth ($Depth + 1) -Stack $Stack
            $Stack.RemoveAt($Stack.Count - 1)
        }
        [void]$Builder.Append('}')
        return
    }

    if ($item -is [byte[]]) {
        throw (New-EvidenceCommonError -ErrorId 'CanonicalJsonUnsupportedType' -Reason 'bytes' -Message "A byte array at $(Get-CanonicalPosition -Stack $Stack) has no canonical form: pass its hash or its base64 text.")
    }
    if ($item -is [System.Collections.IList]) {
        if ($Depth + 1 -gt $script:MaxDepth) {
            throw (New-EvidenceCommonError -ErrorId 'CanonicalJsonUnsupportedType' -Reason 'depth' -Message "The value is nested deeper than $($script:MaxDepth) levels at $(Get-CanonicalPosition -Stack $Stack) (a circular reference ends here).")
        }
        [void]$Builder.Append('[')
        $index = 0
        foreach ($element in $item) {
            if ($index -gt 0) { [void]$Builder.Append(',') }
            $Stack.Add([string]$index)
            Write-CanonicalValue -Value $element -Builder $Builder -Depth ($Depth + 1) -Stack $Stack
            $Stack.RemoveAt($Stack.Count - 1)
            $index++
        }
        [void]$Builder.Append(']')
        return
    }

    $reason = if ($item -is [datetime] -or $item -is [datetimeoffset]) { 'datetime' } elseif ($item -is [scriptblock]) { 'script-block' } else { 'type' }
    $advice = if ($reason -ceq 'datetime') { ': pass an ISO 8601 string' } else { '' }
    throw (New-EvidenceCommonError -ErrorId 'CanonicalJsonUnsupportedType' -Reason $reason -Message "A value of the type $($item.GetType().FullName) at $(Get-CanonicalPosition -Stack $Stack) has no canonical form$advice.")
}

function ConvertTo-CanonicalJson {
    <#
    .SYNOPSIS
        The canonical JSON of a value: the one text (or the one bytes) that every writer of this repository hashes, signs, anchors and writes.

    .DESCRIPTION
        Returns the canonical text as a [string], or, with -AsBytes, the same text as a [byte[]]: UTF-8 without a byte order mark and without a trailing newline, exactly the bytes that Get-EvidenceHash
        hashes and that a writer writes. The value is taken at position 0 and never from the pipeline (a pipeline would enumerate an array).

        The rules (the stage-module specification). One test of EvidenceCommon.Tests.ps1 pins each of them, and a change of one rule changes bytes that are
        hashed, signed and anchored, so every module that hashes, signs or anchors them has to agree to it:
        1. Object model. A value is $null, a [string], a [bool], an integer, a finite [double], [single] or [decimal], a dictionary (a hashtable, an ordered hashtable or any IDictionary), a [pscustomobject] or a
           list (an array, a [List] or an ArrayList). Every other type throws CanonicalJsonUnsupportedType: a [datetime] or [datetimeoffset] (pass an ISO 8601 string), a [byte[]], a script block, a set, a [guid],
           a [uri], a [char], an enum and every type not named here. Nothing is converted to text silently.
        2. Key order. The keys of an object are sorted ordinally, by UTF-16 code unit, at every depth. A key that is not a string throws CanonicalJsonUnsupportedType.
        3. Arrays keep their order and are never sorted.
        4. Strings. A quote is written \" and a backslash \\. Every other character below U+0020, U+007F and every UTF-16 code unit from U+0080 is written as a lowercase \u with four hex digits, never as \n,
           \t, \r, \b or \f; an astral character is two escaped surrogates and a lone surrogate is escaped too. Every other character is written as it is (a slash is not escaped).
        5. Numbers. Every integer type is written as plain digits, also beyond 2^53. A [double] is written with ToString('R', [CultureInfo]::InvariantCulture) and a negative zero as 0; a [single] and a
           [decimal] are converted to [double] first. NaN and an infinity throw CanonicalJsonUnsupportedType.
        6. $true is true, $false is false and $null is null. An empty object is {} and an empty array is []. Nothing is dropped.
        7. No insignificant whitespace: no space, tab or line break outside a string.
        8. The bytes are UTF-8 without a byte order mark and without a trailing newline. The text is ASCII only, so the bytes are its ASCII bytes.
        9. Depth. A value nested more than 64 levels deep, a circular reference included, throws CanonicalJsonUnsupportedType.
        A refusal is a terminating error whose FullyQualifiedErrorId is CanonicalJsonUnsupportedType and whose Exception.Data['Reason'] is a word (datetime, bytes, script-block, type, key-not-string,
        non-finite-number or depth); its message names the rule and the position and never repeats a value.

    .PARAMETER InputObject
        The value to write, at position 0.

    .PARAMETER AsBytes
        Return the bytes of the text as one [byte[]].

    .EXAMPLE
        ConvertTo-CanonicalJson -InputObject @{ b = 1; a = 'x' }    # {"a":"x","b":1}
    #>
    [CmdletBinding(PositionalBinding = $false)]
    [OutputType([string], [byte[]])]
    param(
        [Parameter(Mandatory, Position = 0)][AllowNull()][AllowEmptyString()][AllowEmptyCollection()][object]$InputObject,
        [switch]$AsBytes
    )

    $builder = [System.Text.StringBuilder]::new()
    $stack = [System.Collections.Generic.List[string]]::new()
    Write-CanonicalValue -Value $InputObject -Builder $builder -Depth 0 -Stack $stack
    $text = $builder.ToString()
    if ($AsBytes) { , $script:Utf8NoBom.GetBytes($text) }
    else { $text }
}

function Get-EvidenceHash {
    <#
    .SYNOPSIS
        The lowercase SHA-256 of a value, of bytes or of a file, as 64 hexadecimal characters.

    .DESCRIPTION
        Parameter sets: Object (the default; -InputObject <object>, canonicalized first by ConvertTo-CanonicalJson), Bytes (-Bytes <byte[]>) and Path (-Path <string>, a literal path: the exact bytes of the
        file). Each parameter is mandatory in its set and none is positional, so a value is never taken for a path. There is no algorithm parameter. Never pass the text that ConvertTo-CanonicalJson returns
        to -InputObject: that hashes a JSON string, not the canonical bytes, and gives another digest. The hash of bundle.json is Get-EvidenceHash -Path of the file, which equals Get-EvidenceHash
        -InputObject of the object that was written.

    .PARAMETER InputObject
        A value that ConvertTo-CanonicalJson accepts.

    .PARAMETER Bytes
        The bytes to hash.

    .PARAMETER Path
        A file, read as a literal path (a wildcard is a character of the name). A relative path is resolved from the current location of PowerShell.

    .EXAMPLE
        Get-EvidenceHash -InputObject @{ incidentId = 'synthetic-0001' }
    #>
    [CmdletBinding(DefaultParameterSetName = 'Object', PositionalBinding = $false)]
    [OutputType([string])]
    param(
        [Parameter(Mandatory, ParameterSetName = 'Object')][AllowNull()][AllowEmptyString()][AllowEmptyCollection()][object]$InputObject,
        [Parameter(Mandatory, ParameterSetName = 'Bytes')][AllowEmptyCollection()][byte[]]$Bytes,
        [Parameter(Mandatory, ParameterSetName = 'Path')][ValidateNotNullOrEmpty()][string]$Path
    )

    if ($PSCmdlet.ParameterSetName -ceq 'Path') {
        $full = $PSCmdlet.GetUnresolvedProviderPathFromPSPath($Path)
        if (-not [System.IO.File]::Exists($full)) {
            $missing = [System.IO.FileNotFoundException]::new('The file to hash does not exist.')
            throw [System.Management.Automation.ErrorRecord]::new($missing, 'EvidenceHashFileNotFound', [System.Management.Automation.ErrorCategory]::ObjectNotFound, $null)
        }
        $stream = [System.IO.File]::OpenRead($full)
        try { $digest = [System.Security.Cryptography.SHA256]::HashData($stream) }
        finally { $stream.Dispose() }
    }
    elseif ($PSCmdlet.ParameterSetName -ceq 'Bytes') { $digest = [System.Security.Cryptography.SHA256]::HashData($Bytes) }
    else {
        $canonical = ConvertTo-CanonicalJson -InputObject $InputObject -AsBytes
        $digest = [System.Security.Cryptography.SHA256]::HashData($canonical)
    }
    [System.Convert]::ToHexString($digest).ToLowerInvariant()
}

function ConvertFrom-EvidenceJsonElement {
    # A JSON element as a tree that keeps what the text says: a string stays a string, an integer is a [long] or, above that, an exact [System.Numerics.BigInteger], another number is a [double], an object is an
    # ordered dictionary (ordinal keys: two keys that differ only in letter case stay apart) and an array an [object[]]. A member written twice is refused.
    [CmdletBinding()]
    param([Parameter(Mandatory)][System.Text.Json.JsonElement]$Element)

    $kind = $Element.ValueKind
    if ($kind -eq [System.Text.Json.JsonValueKind]::Object) {
        $map = [System.Collections.Specialized.OrderedDictionary]::new([System.StringComparer]::Ordinal)
        foreach ($property in $Element.EnumerateObject()) {
            if ($map.Contains($property.Name)) {
                throw (New-EvidenceCommonError -ErrorId 'EvidenceJsonInvalid' -Reason 'duplicate-key' -Message 'The JSON writes a member twice.')
            }
            $map.Add($property.Name, (ConvertFrom-EvidenceJsonElement -Element $property.Value))
        }
        return $map
    }
    if ($kind -eq [System.Text.Json.JsonValueKind]::Array) {
        $items = [System.Collections.Generic.List[object]]::new()
        foreach ($item in $Element.EnumerateArray()) { $items.Add((ConvertFrom-EvidenceJsonElement -Element $item)) }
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
        throw (New-EvidenceCommonError -ErrorId 'EvidenceJsonInvalid' -Reason 'number-out-of-range' -Message 'A number of the JSON is outside the range of a double.')
    }
    $null
}

function Read-EvidenceJson {
    <#
    .SYNOPSIS
        The date-safe JSON reader (Assumption 23): every string stays a string, where ConvertFrom-Json turns a timestamp-shaped string into a [datetime].

    .DESCRIPTION
        Parameter sets: Text (-Json <string>) and Path (-Path <string>, a literal path). It parses with System.Text.Json, which is part of the runtime, so it needs no -DateKind (PowerShell 7.5 and later only).
        An object becomes an ordered dictionary (an [OrderedDictionary] with ordinal keys, in document order), an array an [object[]], an integer a [long] (an integer beyond [long] is an exact
        [System.Numerics.BigInteger], never a [double]), another number a [double], a string a [string], true and false [bool] and null stays $null. The result always canonicalizes: it holds no [datetime].
        Invalid JSON, a member written twice, a number outside the range of a double, nesting deeper than 64 levels, bytes that are not UTF-8 and a file that does not exist throw EvidenceJsonInvalid (a terminating
        error; Exception.Data['Reason'] is a word and the message never repeats the text). A UTF-8 byte order mark at the start of a file is skipped.
        A top-level array is returned as one object: read it by plain assignment, never @(Read-EvidenceJson ...).

    .PARAMETER Json
        The JSON text.

    .PARAMETER Path
        A UTF-8 file, read as a literal path. A relative path is resolved from the current location of PowerShell.

    .EXAMPLE
        $bundle = Read-EvidenceJson -Path $bundlePath
    #>
    [CmdletBinding(DefaultParameterSetName = 'Text', PositionalBinding = $false)]
    [OutputType([System.Collections.Specialized.OrderedDictionary], [object[]], [string], [long], [double], [bool])]
    param(
        [Parameter(Mandatory, ParameterSetName = 'Text')][AllowNull()][AllowEmptyString()][string]$Json,
        [Parameter(Mandatory, ParameterSetName = 'Path')][ValidateNotNullOrEmpty()][string]$Path
    )

    $text = $Json
    if ($PSCmdlet.ParameterSetName -ceq 'Path') {
        $full = $PSCmdlet.GetUnresolvedProviderPathFromPSPath($Path)
        if (-not [System.IO.File]::Exists($full)) {
            throw (New-EvidenceCommonError -ErrorId 'EvidenceJsonInvalid' -Reason 'file-not-found' -Message 'The JSON file does not exist.')
        }
        $bytes = [System.IO.File]::ReadAllBytes($full)
        $offset = 0
        if ($bytes.Length -ge 3 -and $bytes[0] -eq 0xEF -and $bytes[1] -eq 0xBB -and $bytes[2] -eq 0xBF) { $offset = 3 }
        try { $text = $script:Utf8Strict.GetString($bytes, $offset, $bytes.Length - $offset) }
        catch { throw (New-EvidenceCommonError -ErrorId 'EvidenceJsonInvalid' -Reason 'encoding' -Message 'The JSON file is not UTF-8 text.') }
    }
    if ($null -eq $text) { $text = '' }

    $options = [System.Text.Json.JsonDocumentOptions]::new()
    $options.CommentHandling = [System.Text.Json.JsonCommentHandling]::Disallow
    $options.AllowTrailingCommas = $false
    $options.MaxDepth = $script:MaxDepth
    $document = $null
    try {
        $document = [System.Text.Json.JsonDocument]::Parse($text, $options)
        $value = ConvertFrom-EvidenceJsonElement -Element $document.RootElement
    }
    catch {
        if ($_.FullyQualifiedErrorId -ceq 'EvidenceJsonInvalid') { throw }
        throw (New-EvidenceCommonError -ErrorId 'EvidenceJsonInvalid' -Reason 'invalid' -Message 'The text is not valid JSON.')
    }
    finally { if ($null -ne $document) { $document.Dispose() } }

    if ($value -is [object[]]) { , $value }
    else { $value }
}

function Get-EvidencePath {
    <#
    .SYNOPSIS
        The file-name and directory constants of the evidence run directory and of the bundle: the one place that names them.

    .DESCRIPTION
        Without -Name it returns an ordered dictionary of every name and its relative path (a copy: changing it changes nothing). With -Name it returns the relative path of that name, with forward slashes; with
        -BaseDirectory as well it returns the path under that directory, written with the separator of the platform. The names are case-sensitive and an unknown name throws EvidencePathUnknownName.
        Each name is relative to ONE directory, and the caller picks the directory:
        - relative to the artifacts folder of a run: EvidenceDirectory (evidence), WorkDirectory (evidence/work: the hand-offs between the modules), BundleDirectory (evidence/bundle: the final bundle and its seal)
          and RetentionState (evidence/retention-state.json, beside the two);
        - relative to the work directory: ExportState (export-state.json), ComplianceMapping (compliance-mapping.json) and OtelSpans (otel/spans.json: the OTLP file is telemetry for a collector and is never bundled);
        - relative to the work directory and to the bundle directory alike: ReportFile (report.html), OscalDirectory (oscal) and CloudEventsFile (cloudevents.ndjson);
        - relative to the bundle directory: BundleFile (bundle.json), ResultsDirectory (results), SealDirectory (seal) and the three detached seal files SignatureFile (seal/signature.json), LedgerFile
          (seal/ledger.json) and AttestationFile (seal/attestation.json).
        A producer that writes a hand-off file keeps its own file name as one named constant, and a coherence test asserts that it equals the value that this function returns for the name.
        It reads no file and touches no file system.

    .PARAMETER Name
        One of the names above.

    .PARAMETER BaseDirectory
        A directory to put in front of the relative path (the caller picks the one that the name is relative to).

    .EXAMPLE
        Get-EvidencePath -Name SignatureFile -BaseDirectory $bundleDirectory
    #>
    [CmdletBinding(PositionalBinding = $false)]
    [OutputType([string], [System.Collections.Specialized.OrderedDictionary])]
    param(
        [string]$Name,
        [string]$BaseDirectory
    )

    if (-not $PSBoundParameters.ContainsKey('Name')) {
        if ($PSBoundParameters.ContainsKey('BaseDirectory')) {
            throw (New-EvidenceCommonError -ErrorId 'EvidencePathUnknownName' -Reason 'base-without-name' -Message '-BaseDirectory needs a -Name.')
        }
        $copy = [System.Collections.Specialized.OrderedDictionary]::new([System.StringComparer]::Ordinal)
        foreach ($entry in $script:EvidencePathTable.GetEnumerator()) { $copy.Add($entry.Key, $entry.Value) }
        return $copy
    }
    if (-not $script:EvidencePathTable.Contains($Name)) {
        throw (New-EvidenceCommonError -ErrorId 'EvidencePathUnknownName' -Reason 'unknown-name' -Message 'The name is not one of the evidence path names (Get-EvidencePath without a name lists them).')
    }
    $relative = [string]$script:EvidencePathTable[$Name]
    if (-not $PSBoundParameters.ContainsKey('BaseDirectory')) { return $relative }
    [System.IO.Path]::Combine($BaseDirectory, $relative.Replace('/', [string][System.IO.Path]::DirectorySeparatorChar))
}

function Get-ContentPlace {
    # The place of a value for a message: the label of the artifact (only when it is a plain relative path) and the JSON pointer of the value inside it.
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)][AllowEmptyString()][string]$Label,
        [Parameter(Mandatory)][AllowEmptyCollection()][AllowEmptyString()][System.Collections.Generic.List[string]]$Stack
    )

    $name = if ($Label -cmatch '\A[A-Za-z0-9/._-]{1,200}\z') { $Label } else { 'the value' }
    if ($Stack.Count -eq 0) { return $name }
    "$name at $(Get-CanonicalPosition -Stack $Stack)"
}

function Assert-ContentString {
    # One string (a value or a key): no canary and no more than the string limit.
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][AllowEmptyString()][string]$Text,
        [Parameter(Mandatory)][AllowEmptyString()][string]$Label,
        [Parameter(Mandatory)][AllowEmptyCollection()][AllowEmptyString()][System.Collections.Generic.List[string]]$Stack
    )

    foreach ($canary in $script:Canary) {
        if ($canary.Pattern.IsMatch($Text)) {
            throw (New-EvidenceCommonError -ErrorId 'EvidenceContentRejected' -Reason $canary.Reason -Message "Evidence content rejected ($($canary.Reason)) in $(Get-ContentPlace -Label $Label -Stack $Stack).")
        }
    }
    if ($Text.Length -gt $script:MaxStringLength) {
        throw (New-EvidenceCommonError -ErrorId 'EvidenceContentRejected' -Reason 'string-too-long' -Message "Evidence content rejected (string-too-long: more than $($script:MaxStringLength) characters) in $(Get-ContentPlace -Label $Label -Stack $Stack).")
    }
}

function Assert-ContentValue {
    # Walks a value the way ConvertTo-CanonicalJson reads it and checks every string, keys included. Numbers, booleans, null and the types that the serializer refuses are not strings and are left to it.
    [CmdletBinding()]
    param(
        [AllowNull()][object]$Value,
        [Parameter(Mandatory)][AllowEmptyString()][string]$Label,
        [Parameter(Mandatory)][int]$Depth,
        [Parameter(Mandatory)][AllowEmptyCollection()][AllowEmptyString()][System.Collections.Generic.List[string]]$Stack
    )

    if ($null -eq $Value) { return }
    $item = $Value
    if ($item -is [System.Management.Automation.PSObject] -and $item -isnot [System.Management.Automation.PSCustomObject]) { $item = $item.PSObject.BaseObject }
    if ($null -eq $item) { return }
    if ($item -is [string]) { Assert-ContentString -Text $item -Label $Label -Stack $Stack; return }
    if ($item -is [byte[]]) { return }

    $isDictionary = $item -is [System.Collections.IDictionary]
    $isObject = $item -is [System.Management.Automation.PSCustomObject]
    $isList = $item -is [System.Collections.IList]
    if (-not ($isDictionary -or $isObject -or $isList)) { return }
    if ($Depth + 1 -gt $script:MaxDepth) {
        throw (New-EvidenceCommonError -ErrorId 'EvidenceContentRejected' -Reason 'depth' -Message "Evidence content rejected (depth: more than $($script:MaxDepth) levels) in $(Get-ContentPlace -Label $Label -Stack $Stack).")
    }
    if ($isDictionary) {
        foreach ($key in @($item.Keys)) {
            $keyItem = $key
            if ($keyItem -is [System.Management.Automation.PSObject]) { $keyItem = $keyItem.PSObject.BaseObject }
            if ($keyItem -is [string]) { Assert-ContentString -Text $keyItem -Label $Label -Stack $Stack }
            $Stack.Add([string]$keyItem)
            Assert-ContentValue -Value $item[$key] -Label $Label -Depth ($Depth + 1) -Stack $Stack
            $Stack.RemoveAt($Stack.Count - 1)
        }
    }
    elseif ($isObject) {
        foreach ($property in @($item.PSObject.Properties)) {
            Assert-ContentString -Text $property.Name -Label $Label -Stack $Stack
            $Stack.Add($property.Name)
            Assert-ContentValue -Value $property.Value -Label $Label -Depth ($Depth + 1) -Stack $Stack
            $Stack.RemoveAt($Stack.Count - 1)
        }
    }
    else {
        $index = 0
        foreach ($element in $item) {
            $Stack.Add([string]$index)
            Assert-ContentValue -Value $element -Label $Label -Depth ($Depth + 1) -Stack $Stack
            $Stack.RemoveAt($Stack.Count - 1)
            $index++
        }
    }
}

function Assert-EvidenceContent {
    <#
    .SYNOPSIS
        The raw-content guard of the evidence bundle: nothing that looks like a secret, no long string, no oversize artifact and no oversize bundle gets in.

    .DESCRIPTION
        Throws EvidenceContentRejected (a terminating error; Exception.Data['Reason'] is a word and the message names the rule and the place and never repeats the text) and returns nothing when the content is
        acceptable. Three parameter sets:
        - Value (-InputObject, optional -Name): walks a value the way ConvertTo-CanonicalJson reads it and checks every string, keys included.
        - Artifact (-Bytes and -Name, the path of the artifact in the bundle): at most 1 MiB (1,048,576 bytes), UTF-8 text, no canary anywhere in the text; a .json artifact is also parsed (Read-EvidenceJson) and
          every string of it is checked like a value, and so is every line of a .ndjson artifact; an artifact that is HTML is checked as text.
        - Bundle (-TotalBytes): at most 20 MiB (20,971,520 bytes) for the bundle (every artifact and bundle.json).
        The checks of a string: no canary, and no more than 2,048 characters. The canaries, each with its reason word: a PEM private key block (private-key), AccountKey= (account-key),
        SharedAccessSignature (shared-access-signature), a bearer token (bearer-token), a JWT-shaped string (jwt) and client_secret (client-secret). The other reasons are string-too-long, artifact-too-large,
        bundle-too-large, not-utf8, json-invalid and depth.

    .PARAMETER InputObject
        The value to check.

    .PARAMETER Name
        The label of a value in a message, and, with -Bytes, the path of the artifact in the bundle (its extension tells the kind).

    .PARAMETER Bytes
        The content of an artifact.

    .PARAMETER TotalBytes
        The size of the whole bundle in bytes.

    .EXAMPLE
        Assert-EvidenceContent -Bytes $bytes -Name 'results/stage-2-restore.json'
    #>
    [CmdletBinding(DefaultParameterSetName = 'Value', PositionalBinding = $false)]
    param(
        [Parameter(Mandatory, ParameterSetName = 'Value')][AllowNull()][AllowEmptyString()][AllowEmptyCollection()][object]$InputObject,
        [Parameter(ParameterSetName = 'Value')][Parameter(Mandatory, ParameterSetName = 'Artifact')][ValidateNotNullOrEmpty()][string]$Name,
        [Parameter(Mandatory, ParameterSetName = 'Artifact')][AllowEmptyCollection()][byte[]]$Bytes,
        [Parameter(Mandatory, ParameterSetName = 'Bundle')][ValidateRange(0, [long]::MaxValue)][long]$TotalBytes
    )

    $stack = [System.Collections.Generic.List[string]]::new()
    if ($PSCmdlet.ParameterSetName -ceq 'Bundle') {
        if ($TotalBytes -gt $script:MaxBundleBytes) {
            throw (New-EvidenceCommonError -ErrorId 'EvidenceContentRejected' -Reason 'bundle-too-large' -Message "Evidence content rejected (bundle-too-large: more than $($script:MaxBundleBytes) bytes)." )
        }
        return
    }
    if ($PSCmdlet.ParameterSetName -ceq 'Value') {
        $label = if ($PSBoundParameters.ContainsKey('Name')) { $Name } else { 'the value' }
        Assert-ContentValue -Value $InputObject -Label $label -Depth 0 -Stack $stack
        return
    }

    if ($Bytes.Length -gt $script:MaxArtifactBytes) {
        throw (New-EvidenceCommonError -ErrorId 'EvidenceContentRejected' -Reason 'artifact-too-large' -Message "Evidence content rejected (artifact-too-large: more than $($script:MaxArtifactBytes) bytes) in $(Get-ContentPlace -Label $Name -Stack $stack).")
    }
    try { $text = $script:Utf8Strict.GetString($Bytes) }
    catch { throw (New-EvidenceCommonError -ErrorId 'EvidenceContentRejected' -Reason 'not-utf8' -Message "Evidence content rejected (not-utf8) in $(Get-ContentPlace -Label $Name -Stack $stack).") }
    foreach ($canary in $script:Canary) {
        if ($canary.Pattern.IsMatch($text)) {
            throw (New-EvidenceCommonError -ErrorId 'EvidenceContentRejected' -Reason $canary.Reason -Message "Evidence content rejected ($($canary.Reason)) in $(Get-ContentPlace -Label $Name -Stack $stack).")
        }
    }
    $extension = [System.IO.Path]::GetExtension($Name).ToLowerInvariant()
    if ($extension -ceq '.json' -or $extension -ceq '.ndjson') {
        $documents = [System.Collections.Generic.List[string]]::new()
        if ($extension -ceq '.json') { $documents.Add($text.TrimStart([char]0xFEFF)) }
        else { foreach ($line in $text.Split("`n")) { $trimmed = $line.Trim([char]0xFEFF, "`r"); if ($trimmed.Length -gt 0) { $documents.Add($trimmed) } } }
        $number = 0
        foreach ($document in $documents) {
            $number++
            try { $value = Read-EvidenceJson -Json $document }
            catch { throw (New-EvidenceCommonError -ErrorId 'EvidenceContentRejected' -Reason 'json-invalid' -Message "Evidence content rejected (json-invalid) in $(Get-ContentPlace -Label $Name -Stack $stack)$(if ($extension -ceq '.ndjson') { ", line $number" }).") }
            Assert-ContentValue -Value $value -Label $Name -Depth 0 -Stack $stack
        }
    }
}

Export-ModuleMember -Function ConvertTo-CanonicalJson, Get-EvidenceHash, Read-EvidenceJson, Get-EvidencePath, Assert-EvidenceContent
