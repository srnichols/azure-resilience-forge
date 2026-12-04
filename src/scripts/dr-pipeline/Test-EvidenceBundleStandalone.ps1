#Requires -Version 7.4

<#
.SYNOPSIS
    Verifies the evidence bundle of one drill with PowerShell and .NET alone: no Forge module, no network.

.DESCRIPTION
    This is one file. It loads no module, runs no other script and makes no network call, so an auditor needs only PowerShell 7.4, the bundle folder, the public key that should have signed the bundle and
    the identity certificate of the Confidential Ledger. It repeats, in its own code, the checks of Test-EvidenceBundle that need no Forge code:

      manifest       bundle.json must be JSON, satisfy the bundle schema that this file carries and be its own canonical bytes.
      artifact-order the artifacts that bundle.json lists must be in ordinal order, once each.
      artifact       every listed file must be there with the listed size and SHA-256 (one row for each file).
      unlisted       no other file may sit in the folder outside seal/.
      signature      seal/signature.json: ES256 over the SHA-256 of bundle.json, checked against -PublicKey.
      ledger         seal/ledger.json: the entry names this drill and the SHA-256 of bundle.json, the receipt is recomputed offline (leaf, Merkle root, node signature) and the node certificate is checked
                     against -LedgerCertificate. Nothing is read from the ledger service.

    Every check ends as passed, failed or not-checked. not-checked means that the script could not make the check (no key given, no certificate given, a sidecar that is absent or not final, an attestation
    of another tool): it is never a pass, and a result that has one reads not-verified, not valid. A check that can be made without the key or the certificate still runs, so a damaged signature or receipt
    is reported as failed even when the key or the certificate is missing.

    The output is one object: Verdict (valid, invalid or not-verified), Valid (true only for valid), Export (the state of the export that bundle.json embeds, as Test-EvidenceBundle reports it),
    BundleSha256 (the SHA-256 of bundle.json) and Checks (one row each: Check, Result, Reason, File). The reason words are those of Test-EvidenceBundle, Test-ReportSignature and Test-LedgerAnchor where
    they have one. The exit code is 0 for valid, 1 when any check failed and 2 when nothing failed and something was not checked.

    The bundle schema below is a copy of src/scripts/dr-pipeline/schema/evidence-bundle.schema.json: a test keeps the two equal. Every comparison of a text that came from the bundle is ordinal, because
    a culture-aware comparison can ignore characters such as U+00AD and U+200B.

.PARAMETER Path
    The bundle folder, or its bundle.json.

.PARAMETER PublicKey
    The public key of the signer that you trust: PEM text (a PUBLIC KEY block), the path of a file that holds it, or the base64 of its DER SubjectPublicKeyInfo. Without it the signature is not-checked.

.PARAMETER LedgerCertificate
    The identity certificate of the ledger that anchored the bundle (PEM text or the path of a file). Without it the ledger check is not-checked once every check that needs no certificate has passed.

.PARAMETER RequireSigned
    A bundle without a signature sidecar fails the signature check; without this switch that check is not-checked.

.PARAMETER RequireAnchored
    A bundle without a ledger sidecar, or whose ledger sidecar is pending or failed, fails the ledger check; without this switch that check is not-checked.

.EXAMPLE
    ./Test-EvidenceBundleStandalone.ps1 -Path ./evidence/bundle -PublicKey ./signer-key.pem -LedgerCertificate ./ledger-identity.pem -RequireSigned -RequireAnchored
#>
[CmdletBinding(PositionalBinding = $false)]
[OutputType([pscustomobject])]
param(
    [Parameter(Mandatory)][ValidateNotNullOrEmpty()][string]$Path,
    [string]$PublicKey,
    [string]$LedgerCertificate,
    [switch]$RequireSigned,
    [switch]$RequireAnchored
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$script:Utf8Strict = [System.Text.UTF8Encoding]::new($false, $true)
$script:Utf8NoBom = [System.Text.UTF8Encoding]::new($false)
$script:Invariant = [System.Globalization.CultureInfo]::InvariantCulture
$script:RegexOption = [System.Text.RegularExpressions.RegexOptions]::CultureInvariant
$script:PlainTextRule = [regex]::new('\A[\x20\x21\x23-\x5B\x5D-\x7E]*\z', $script:RegexOption)
$script:Sha256Rule = [regex]::new('\A[0-9a-f]{64}\z', $script:RegexOption)
$script:HexRule = [regex]::new('\A[0-9A-Fa-f]{64}\z', $script:RegexOption)
$script:CommitEvidenceRule = [regex]::new('\Ace:[0-9]+\.[0-9]+:[0-9A-Fa-f]{64}\z', $script:RegexOption)
$script:SafePathRule = [regex]::new('\A[A-Za-z0-9._/-]{1,200}\z', $script:RegexOption)
$script:SafeCodeRule = [regex]::new('\A[A-Za-z0-9._-]{1,128}\z', $script:RegexOption)
$script:PemRule = [regex]::new('-----BEGIN (?<label>[A-Z0-9 ]{1,40})-----(?<body>[A-Za-z0-9+/=\s]*)-----END \k<label>-----', $script:RegexOption)
$script:MaxJsonDepth = 64
$script:MaxManifestBytes = 20971520
$script:MaxSidecarBytes = 1048576
$script:MaxAttestationBytes = 1048576
$script:ManifestFile = 'bundle.json'
$script:SignatureFile = 'seal/signature.json'
$script:LedgerFile = 'seal/ledger.json'
$script:AttestationFile = 'seal/attestation.json'
$script:SignatureSchemaText = $null

function Test-OrdinalEqual {
    # True only for two strings that are the same characters. A value that is no string is never equal to anything.
    [CmdletBinding()]
    [OutputType([bool])]
    param([AllowNull()][object]$Left, [AllowNull()][object]$Right)

    ($Left -is [string]) -and ($Right -is [string]) -and [string]::Equals([string]$Left, [string]$Right, [System.StringComparison]::Ordinal)
}

function Get-Sha256Hex {
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][AllowEmptyCollection()][byte[]]$Bytes)

    [System.Convert]::ToHexString([System.Security.Cryptography.SHA256]::HashData($Bytes)).ToLowerInvariant()
}

function Get-FileSha256Hex {
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][string]$FilePath)

    $stream = [System.IO.File]::OpenRead($FilePath)
    try { [System.Convert]::ToHexString([System.Security.Cryptography.SHA256]::HashData($stream)).ToLowerInvariant() }
    finally { $stream.Dispose() }
}

function Join-BundlePath {
    # The local path of a bundle-relative path (forward slashes) under a directory.
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][string]$Directory, [Parameter(Mandatory)][string]$Relative)

    [System.IO.Path]::Combine($Directory, $Relative.Replace('/', [string][System.IO.Path]::DirectorySeparatorChar))
}

function ConvertFrom-JsonElement {
    # A JSON element as a tree that keeps what the text says: a string stays a string (a timestamp is not turned into a date), an integer is a long or an exact BigInteger, another number is a double, an
    # object is an ordered dictionary with ordinal keys and an array is an object[]. A member written twice is refused.
    [CmdletBinding()]
    param([Parameter(Mandatory)][System.Text.Json.JsonElement]$Element)

    $kind = $Element.ValueKind
    if ($kind -eq [System.Text.Json.JsonValueKind]::Object) {
        $map = [System.Collections.Specialized.OrderedDictionary]::new([System.StringComparer]::Ordinal)
        foreach ($property in $Element.EnumerateObject()) {
            if ($map.Contains($property.Name)) { throw [System.FormatException]::new('The JSON writes a member twice.') }
            $map.Add($property.Name, (ConvertFrom-JsonElement -Element $property.Value))
        }
        return $map
    }
    if ($kind -eq [System.Text.Json.JsonValueKind]::Array) {
        $items = [System.Collections.Generic.List[object]]::new()
        foreach ($item in $Element.EnumerateArray()) { $items.Add((ConvertFrom-JsonElement -Element $item)) }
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
        throw [System.FormatException]::new('A number of the JSON is outside the range of a double.')
    }
    $null
}

function Read-JsonValue {
    # The tree of a JSON text. Invalid JSON, a member written twice, nesting deeper than 64 levels and a byte order mark in the text are errors.
    [CmdletBinding()]
    param([Parameter(Mandatory)][AllowEmptyString()][string]$Text)

    $options = [System.Text.Json.JsonDocumentOptions]::new()
    $options.CommentHandling = [System.Text.Json.JsonCommentHandling]::Disallow
    $options.AllowTrailingCommas = $false
    $options.MaxDepth = $script:MaxJsonDepth
    $document = [System.Text.Json.JsonDocument]::Parse($Text, $options)
    try { $value = ConvertFrom-JsonElement -Element $document.RootElement }
    finally { $document.Dispose() }
    if ($value -is [object[]]) { , $value }
    else { $value }
}

function Add-CanonicalString {
    [CmdletBinding()]
    param([Parameter(Mandatory)][System.Text.StringBuilder]$Builder, [Parameter(Mandatory)][AllowEmptyString()][string]$Text)

    [void]$Builder.Append('"')
    if ($script:PlainTextRule.IsMatch($Text)) { [void]$Builder.Append($Text) }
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

function Add-CanonicalValue {
    # The canonical JSON of the repository for the values that Read-JsonValue returns: keys sorted ordinally at every depth, no white space, every character outside U+0020 to U+007E as a lowercase \u escape,
    # integers as plain digits and a double as its round-trip text (a zero, negative zero included, as 0).
    [CmdletBinding()]
    param([AllowNull()][object]$Value, [Parameter(Mandatory)][System.Text.StringBuilder]$Builder)

    if ($null -eq $Value) { [void]$Builder.Append('null') }
    elseif ($Value -is [string]) { Add-CanonicalString -Builder $Builder -Text $Value }
    elseif ($Value -is [bool]) { [void]$Builder.Append($(if ($Value) { 'true' } else { 'false' })) }
    elseif ($Value -is [long]) { [void]$Builder.Append($Value.ToString($script:Invariant)) }
    elseif ($Value -is [System.Numerics.BigInteger]) { [void]$Builder.Append($Value.ToString('D', $script:Invariant)) }
    elseif ($Value -is [double]) {
        if ($Value -eq 0) { [void]$Builder.Append('0') } else { [void]$Builder.Append($Value.ToString('R', $script:Invariant)) }
    }
    elseif ($Value -is [System.Collections.IDictionary]) {
        $members = [System.Collections.Generic.SortedDictionary[string, object]]::new([System.StringComparer]::Ordinal)
        foreach ($key in $Value.Keys) { $members[[string]$key] = $Value[$key] }
        [void]$Builder.Append('{')
        $first = $true
        foreach ($pair in $members.GetEnumerator()) {
            if (-not $first) { [void]$Builder.Append(',') }
            $first = $false
            Add-CanonicalString -Builder $Builder -Text $pair.Key
            [void]$Builder.Append(':')
            Add-CanonicalValue -Value $pair.Value -Builder $Builder
        }
        [void]$Builder.Append('}')
    }
    elseif ($Value -is [System.Collections.IList]) {
        [void]$Builder.Append('[')
        $index = 0
        foreach ($element in $Value) {
            if ($index -gt 0) { [void]$Builder.Append(',') }
            Add-CanonicalValue -Value $element -Builder $Builder
            $index++
        }
        [void]$Builder.Append(']')
    }
    else { throw [System.FormatException]::new('A value of the JSON has no canonical form.') }
}

function ConvertTo-CanonicalText {
    [CmdletBinding()]
    [OutputType([string])]
    param([AllowNull()][object]$Value)

    $builder = [System.Text.StringBuilder]::new()
    Add-CanonicalValue -Value $Value -Builder $builder
    $builder.ToString()
}

function Get-JsonMember {
    # The value of an object member by its exact name (the first of the names that the object has), or $null when the value is no object or has none of them.
    [CmdletBinding()]
    param([AllowNull()][object]$InputObject, [Parameter(Mandatory)][string[]]$Name)

    if ($InputObject -isnot [System.Collections.IDictionary]) { return $null }
    foreach ($candidate in $Name) {
        if ($InputObject.Contains($candidate)) { return , $InputObject[$candidate] }
    }
    $null
}

function ConvertTo-LongOrNull {
    [CmdletBinding()]
    param([AllowNull()][object]$Value)

    if ($Value -is [long]) { return $Value }
    $null
}

function Test-JsonSchema {
    [CmdletBinding()]
    [OutputType([bool])]
    param([Parameter(Mandatory)][AllowEmptyString()][string]$Json, [Parameter(Mandatory)][string]$Schema)

    [bool](Test-Json -Json $Json -Schema $Schema -ErrorAction SilentlyContinue)
}

function Get-SignatureSchemaText {
    # The schema of seal/signature.json: the signatureSidecar definition of the bundle schema, as a schema of its own.
    [CmdletBinding()]
    [OutputType([string])]
    param()

    if ($null -eq $script:SignatureSchemaText) {
        $schema = ConvertFrom-Json -InputObject $script:BundleSchemaText -AsHashtable
        $wrapper = [ordered]@{
            '$schema' = $schema['$schema']
            '$id'     = 'https://example.invalid/report-signature.schema.json'
            '$defs'   = $schema['$defs']
            '$ref'    = '#/$defs/signatureSidecar'
        }
        $script:SignatureSchemaText = ConvertTo-Json -InputObject $wrapper -Depth 100 -Compress
    }
    $script:SignatureSchemaText
}

function ConvertTo-CheckRow {
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][string]$Check,
        [Parameter(Mandatory)][ValidateSet('passed', 'failed', 'not-checked', IgnoreCase = $false)][string]$Result,
        [Parameter(Mandatory)][string]$Reason,
        [AllowNull()][object]$File = $null
    )

    [pscustomobject][ordered]@{ Check = $Check; Result = $Result; Reason = $Reason; File = $File }
}

function ConvertTo-FailedRow {
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([Parameter(Mandatory)][string]$Check, [Parameter(Mandatory)][string]$File, [Parameter(Mandatory)][string]$Reason)

    ConvertTo-CheckRow -Check $Check -Result 'failed' -Reason $Reason -File $File
}

function ConvertTo-OpenSealRow {
    # A seal that is absent or not final: failed when the caller asked for it, else not-checked. It is never passed.
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([Parameter(Mandatory)][string]$Check, [Parameter(Mandatory)][string]$File, [Parameter(Mandatory)][string]$Reason, [Parameter(Mandatory)][bool]$Require)

    $result = if ($Require) { 'failed' } else { 'not-checked' }
    ConvertTo-CheckRow -Check $Check -Result $result -Reason $Reason -File $File
}

function Read-BundleManifest {
    # What bundle.json is, read and never written. Failure is the first reason word that applies (missing, too-large, json-invalid, schema, not-canonical) or $null. Parsed is the tree of the JSON when
    # the text could be parsed, whatever the schema said; Sha256 and Length are those of the bytes of the file; Export is the state word of the embedded export once the schema passed.
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([Parameter(Mandatory)][string]$Directory)

    $info = [pscustomobject][ordered]@{ Failure = $null; Parsed = $null; Sha256 = $null; Length = [long]0; Export = 'unknown' }
    $path = Join-BundlePath -Directory $Directory -Relative $script:ManifestFile
    if (-not [System.IO.File]::Exists($path)) { $info.Failure = 'missing'; return $info }
    $info.Length = [System.IO.FileInfo]::new($path).Length
    if ($info.Length -gt $script:MaxManifestBytes) { $info.Failure = 'too-large'; return $info }
    $bytes = [System.IO.File]::ReadAllBytes($path)
    $info.Sha256 = Get-Sha256Hex -Bytes $bytes
    try {
        $text = $script:Utf8Strict.GetString($bytes)
        $info.Parsed = Read-JsonValue -Text $text
    }
    catch { $info.Failure = 'json-invalid'; return $info }
    if (-not (Test-JsonSchema -Json $text -Schema $script:BundleSchemaText)) { $info.Failure = 'schema'; return $info }
    $info.Export = [string]$info.Parsed['export']['state']
    $canonical = $script:Utf8NoBom.GetBytes((ConvertTo-CanonicalText -Value $info.Parsed))
    if (-not [System.Linq.Enumerable]::SequenceEqual([byte[]]$bytes, [byte[]]$canonical)) { $info.Failure = 'not-canonical' }
    $info
}

function Get-ArtifactRow {
    # The rows for the artifacts that a valid manifest lists: their order, each file (size, then SHA-256) and the files that the manifest does not list.
    [CmdletBinding()]
    [OutputType([object[]])]
    param([Parameter(Mandatory)][string]$Directory, [Parameter(Mandatory)][System.Collections.IDictionary]$Manifest)

    $rows = [System.Collections.Generic.List[object]]::new()
    $artifacts = @($Manifest['artifacts'])
    $ordered = $true
    for ($index = 1; $index -lt $artifacts.Count; $index++) {
        if ([string]::CompareOrdinal([string]$artifacts[$index - 1]['path'], [string]$artifacts[$index]['path']) -ge 0) { $ordered = $false; break }
    }
    if ($ordered) { $rows.Add((ConvertTo-CheckRow -Check 'artifact-order' -Result 'passed' -Reason 'verified' -File $script:ManifestFile)) }
    else { $rows.Add((ConvertTo-FailedRow -Check 'artifact-order' -File $script:ManifestFile -Reason 'artifact-order')) }

    $listed = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
    foreach ($artifact in $artifacts) {
        $relative = [string]$artifact['path']
        [void]$listed.Add($relative)
        $file = Join-BundlePath -Directory $Directory -Relative $relative
        if (-not [System.IO.File]::Exists($file)) { $rows.Add((ConvertTo-FailedRow -Check 'artifact' -File $relative -Reason 'missing')); continue }
        if ([System.IO.FileInfo]::new($file).Length -ne [long]$artifact['bytes']) { $rows.Add((ConvertTo-FailedRow -Check 'artifact' -File $relative -Reason 'size-mismatch')); continue }
        if (-not [string]::Equals((Get-FileSha256Hex -FilePath $file), [string]$artifact['sha256'], [System.StringComparison]::Ordinal)) {
            $rows.Add((ConvertTo-FailedRow -Check 'artifact' -File $relative -Reason 'hash-mismatch'))
            continue
        }
        $rows.Add((ConvertTo-CheckRow -Check 'artifact' -Result 'passed' -Reason 'verified' -File $relative))
    }

    $sealPrefix = 'seal/'
    $unlisted = [System.Collections.Generic.List[string]]::new()
    foreach ($file in [System.IO.Directory]::EnumerateFiles($Directory, '*', [System.IO.SearchOption]::AllDirectories)) {
        $relative = $file.Substring($Directory.Length).TrimStart('\', '/').Replace('\', '/')
        if ([string]::Equals($relative, $script:ManifestFile, [System.StringComparison]::Ordinal) -or $relative.StartsWith($sealPrefix, [System.StringComparison]::Ordinal) -or $listed.Contains($relative)) { continue }
        $unlisted.Add($relative)
    }
    if ($unlisted.Count -gt 0) {
        $first = [string[]]$unlisted.ToArray()
        [System.Array]::Sort($first, [System.StringComparer]::Ordinal)
        $name = if ($script:SafePathRule.IsMatch($first[0])) { $first[0] } else { 'file' }
        $rows.Add((ConvertTo-FailedRow -Check 'unlisted' -File $name -Reason 'unlisted'))
    }
    else { $rows.Add((ConvertTo-CheckRow -Check 'unlisted' -Result 'passed' -Reason 'verified' -File $null)) }
    $rows.ToArray()
}

function Test-BundleIntegrity {
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([Parameter(Mandatory)][string]$Directory)

    $manifest = Read-BundleManifest -Directory $Directory
    $rows = [System.Collections.Generic.List[object]]::new()
    if ($null -ne $manifest.Failure) {
        $rows.Add((ConvertTo-FailedRow -Check 'manifest' -File $script:ManifestFile -Reason $manifest.Failure))
        $rows.Add((ConvertTo-CheckRow -Check 'artifact' -Result 'not-checked' -Reason 'manifest-invalid' -File $null))
        $rows.Add((ConvertTo-CheckRow -Check 'unlisted' -Result 'not-checked' -Reason 'manifest-invalid' -File $null))
    }
    else {
        $rows.Add((ConvertTo-CheckRow -Check 'manifest' -Result 'passed' -Reason 'verified' -File $script:ManifestFile))
        foreach ($row in @(Get-ArtifactRow -Directory $Directory -Manifest $manifest.Parsed)) { $rows.Add($row) }
    }
    [pscustomobject][ordered]@{ Rows = $rows.ToArray(); Manifest = $manifest }
}

function Get-InputText {
    # The text of an argument that is either the text itself or the path of a file that holds it.
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][string]$Value)

    if ($Value.Contains('-----BEGIN', [System.StringComparison]::Ordinal) -or $Value.Contains("`n", [System.StringComparison]::Ordinal)) { return $Value }
    try {
        $candidate = $PSCmdlet.GetUnresolvedProviderPathFromPSPath($Value)
        if ([System.IO.File]::Exists($candidate)) { return [System.IO.File]::ReadAllText($candidate, $script:Utf8Strict) }
    }
    catch { return $Value }
    $Value
}

function ConvertTo-DerBlob {
    # The DER bytes of a PEM block with the given label, or of bare base64 text. A block with another label (a private key, say) is refused.
    [CmdletBinding()]
    [OutputType([byte[]])]
    param([Parameter(Mandatory)][string]$Text, [Parameter(Mandatory)][string]$Label)

    $body = $Text
    if ($Text.Contains('-----BEGIN', [System.StringComparison]::Ordinal)) {
        $match = $script:PemRule.Match($Text)
        if (-not $match.Success -or -not (Test-OrdinalEqual -Left $match.Groups['label'].Value -Right $Label)) { throw [System.FormatException]::new('The PEM block is not a ' + $Label + '.') }
        $body = $match.Groups['body'].Value
    }
    , [System.Convert]::FromBase64String([regex]::Replace($body, '\s', ''))
}

function Test-NistP256 {
    [CmdletBinding()]
    [OutputType([bool])]
    param([Parameter(Mandatory)][System.Security.Cryptography.ECDsa]$Key)

    $curve = $Key.ExportParameters($false).Curve
    $curve.IsNamed -and ([string]::Equals([string]$curve.Oid.Value, '1.2.840.10045.3.1.7', [System.StringComparison]::Ordinal) -or [string]::Equals([string]$curve.Oid.FriendlyName, 'nistP256', [System.StringComparison]::Ordinal))
}

function Get-PublicKeyInfo {
    # The key that the auditor gave: State is not-given, invalid (it cannot be read as a P-256 public key) or given, with the DER SubjectPublicKeyInfo and its SHA-256.
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([AllowNull()][AllowEmptyString()][string]$Value)

    $info = [pscustomobject][ordered]@{ State = 'not-given'; Spki = $null; Thumbprint = $null }
    if ([string]::IsNullOrWhiteSpace($Value)) { return $info }
    $info.State = 'invalid'
    $ecdsa = $null
    try {
        $der = ConvertTo-DerBlob -Text (Get-InputText -Value $Value) -Label 'PUBLIC KEY'
        $ecdsa = [System.Security.Cryptography.ECDsa]::Create()
        $read = 0
        $ecdsa.ImportSubjectPublicKeyInfo($der, [ref]$read)
        if (Test-NistP256 -Key $ecdsa) {
            $spki = [byte[]]$ecdsa.ExportSubjectPublicKeyInfo()
            $info.State = 'given'
            $info.Spki = $spki
            $info.Thumbprint = Get-Sha256Hex -Bytes $spki
        }
    }
    catch { $info.State = 'invalid' }
    finally { if ($null -ne $ecdsa) { $ecdsa.Dispose() } }
    $info
}

function Get-CertificateInfo {
    # The ledger identity certificate that the auditor gave: State is not-given, invalid (no certificate can be read from it) or given, with the PEM text.
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([AllowNull()][AllowEmptyString()][string]$Value)

    $info = [pscustomobject][ordered]@{ State = 'not-given'; Pem = $null }
    if ([string]::IsNullOrWhiteSpace($Value)) { return $info }
    $info.State = 'invalid'
    $certificate = $null
    try {
        $text = Get-InputText -Value $Value
        $certificate = [System.Security.Cryptography.X509Certificates.X509Certificate2]::CreateFromPem($text)
        $info.State = 'given'
        $info.Pem = $text
    }
    catch { $info.State = 'invalid' }
    finally { if ($null -ne $certificate) { $certificate.Dispose() } }
    $info
}

function Get-ExportProblem {
    # Why bundle.json cannot be the subject of a signature (the rules of the signer: the export is verified and says when it was checked), or $null.
    [CmdletBinding()]
    param([Parameter(Mandatory)][pscustomobject]$Manifest)

    if ($null -eq $Manifest.Parsed) { return $(if (Test-OrdinalEqual -Left $Manifest.Failure -Right 'missing') { 'bundle-missing' } else { 'bundle-json' }) }
    $export = Get-JsonMember -InputObject $Manifest.Parsed -Name 'export'
    if (-not (Test-OrdinalEqual -Left (Get-JsonMember -InputObject $export -Name 'state') -Right 'verified')) { return 'export-missing' }
    $checkedAt = Get-JsonMember -InputObject $export -Name 'checkedAt'
    if ($checkedAt -isnot [string] -or $checkedAt.Length -eq 0) { return 'export-time' }
    $null
}

function Get-SubjectProblem {
    # Why the sidecar does not name this bundle.json (its path, SHA-256 and size) and the time of the verified export, or $null.
    [CmdletBinding()]
    param([Parameter(Mandatory)][pscustomobject]$Manifest, [Parameter(Mandatory)][System.Collections.IDictionary]$Sidecar)

    if (-not (Test-OrdinalEqual -Left (Get-JsonMember -InputObject $Sidecar -Name 'schema') -Right 'forge.evidence-signature/1')) { return 'schema' }
    $subject = Get-JsonMember -InputObject $Sidecar -Name 'subject'
    if (-not (Test-OrdinalEqual -Left (Get-JsonMember -InputObject $subject -Name 'path') -Right $script:ManifestFile) -or
        -not (Test-OrdinalEqual -Left (Get-JsonMember -InputObject $subject -Name 'sha256') -Right $Manifest.Sha256) -or
        (ConvertTo-LongOrNull -Value (Get-JsonMember -InputObject $subject -Name 'bytes')) -ne $Manifest.Length) { return 'subject' }
    $checkedAt = Get-JsonMember -InputObject (Get-JsonMember -InputObject $Manifest.Parsed -Name 'export') -Name 'checkedAt'
    if (-not (Test-OrdinalEqual -Left (Get-JsonMember -InputObject $Sidecar -Name 'exportVerifiedAt') -Right $checkedAt)) { return 'export-time' }
    $null
}

function Test-SignatureValue {
    # ES256 over a SHA-256 digest: the 64 bytes of R then S, checked with a DER SubjectPublicKeyInfo.
    [CmdletBinding()]
    [OutputType([bool])]
    param([Parameter(Mandatory)][byte[]]$Digest, [Parameter(Mandatory)][byte[]]$Signature, [Parameter(Mandatory)][byte[]]$Spki)

    if ($Signature.Length -ne 64 -or $Spki.Length -eq 0) { return $false }
    $verifier = [System.Security.Cryptography.ECDsa]::Create()
    try {
        $read = 0
        $verifier.ImportSubjectPublicKeyInfo($Spki, [ref]$read)
        $verifier.VerifyHash($Digest, $Signature, [System.Security.Cryptography.DSASignatureFormat]::IeeeP1363FixedFieldConcatenation)
    }
    catch { $false }
    finally { $verifier.Dispose() }
}

function Get-SignatureMaterial {
    # The signature and the key that a keyvault or cosign sidecar carries. Reason is the first word that says why they are unusable, or $null.
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([Parameter(Mandatory)][System.Collections.IDictionary]$Sidecar)

    $material = [pscustomobject][ordered]@{ Reason = $null; Signature = $null; Spki = $null; Thumbprint = $null }
    if (-not (Test-OrdinalEqual -Left (Get-JsonMember -InputObject $Sidecar -Name 'algorithm') -Right 'ES256') -or -not (Test-OrdinalEqual -Left (Get-JsonMember -InputObject $Sidecar -Name 'digestAlgorithm') -Right 'SHA-256')) {
        $material.Reason = 'algorithm'
        return $material
    }
    $key = Get-JsonMember -InputObject $Sidecar -Name 'key'
    $keyId = [string](Get-JsonMember -InputObject $key -Name 'id')
    $keyVersion = [string](Get-JsonMember -InputObject $key -Name 'version')
    $keyUri = $null
    if (-not [uri]::TryCreate($keyId, [System.UriKind]::Absolute, [ref]$keyUri) -or -not (Test-OrdinalEqual -Left $keyUri.Scheme -Right 'https') -or $keyVersion.Length -eq 0 -or
        -not $keyUri.AbsolutePath.TrimEnd('/').EndsWith('/' + $keyVersion, [System.StringComparison]::Ordinal)) {
        $material.Reason = 'key-reference'
        return $material
    }
    try { $material.Signature = [byte[]][System.Convert]::FromBase64String([string](Get-JsonMember -InputObject $Sidecar -Name 'signature')) }
    catch { $material.Reason = 'signature'; return $material }
    try { $material.Spki = [byte[]][System.Convert]::FromBase64String([string](Get-JsonMember -InputObject $key -Name 'publicKey')) }
    catch { $material.Reason = 'public-key'; return $material }
    $material.Thumbprint = Get-Sha256Hex -Bytes $material.Spki
    $stated = Get-JsonMember -InputObject $key -Name 'thumbprintSha256'
    if (-not ($stated -is [string] -and $script:Sha256Rule.IsMatch($stated)) -or -not (Test-OrdinalEqual -Left $stated -Right $material.Thumbprint)) { $material.Reason = 'thumbprint' }
    $material
}

function Test-AttestationSeal {
    # A sidecar of provider sigstore carries no signature of its own: the attestation file must be the one that it names, and the verdict is left to the tool that made it (not-checked, never passed).
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([Parameter(Mandatory)][string]$Directory, [Parameter(Mandatory)][System.Collections.IDictionary]$Sidecar)

    $attestation = Get-JsonMember -InputObject $Sidecar -Name 'attestation'
    if ($null -eq $attestation) { return (ConvertTo-FailedRow -Check 'signature' -File $script:SignatureFile -Reason 'attestation') }
    if (-not (Test-OrdinalEqual -Left (Get-JsonMember -InputObject $attestation -Name 'path') -Right $script:AttestationFile)) { return (ConvertTo-FailedRow -Check 'signature' -File $script:SignatureFile -Reason 'attestation-path') }
    $path = Join-BundlePath -Directory $Directory -Relative $script:AttestationFile
    if (-not [System.IO.File]::Exists($path)) { return (ConvertTo-FailedRow -Check 'signature' -File $script:AttestationFile -Reason 'attestation-missing') }
    $length = [System.IO.FileInfo]::new($path).Length
    if ($length -eq 0 -or $length -gt $script:MaxAttestationBytes) { return (ConvertTo-FailedRow -Check 'signature' -File $script:AttestationFile -Reason 'attestation-size') }
    $recordedBytes = ConvertTo-LongOrNull -Value (Get-JsonMember -InputObject $attestation -Name 'bytes')
    if ($recordedBytes -ne $length -or -not (Test-OrdinalEqual -Left (Get-JsonMember -InputObject $attestation -Name 'sha256') -Right (Get-FileSha256Hex -FilePath $path))) {
        return (ConvertTo-FailedRow -Check 'signature' -File $script:AttestationFile -Reason 'attestation-hash')
    }
    ConvertTo-CheckRow -Check 'signature' -Result 'not-checked' -Reason 'external-unverified' -File $script:SignatureFile
}

function Get-SignatureRow {
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][string]$Directory,
        [Parameter(Mandatory)][pscustomobject]$Manifest,
        [Parameter(Mandatory)][pscustomobject]$Key
    )

    $problem = Get-ExportProblem -Manifest $Manifest
    if ($null -ne $problem) { return (ConvertTo-FailedRow -Check 'signature' -File $script:SignatureFile -Reason $problem) }
    $sidecarPath = Join-BundlePath -Directory $Directory -Relative $script:SignatureFile
    if ([System.IO.FileInfo]::new($sidecarPath).Length -gt $script:MaxSidecarBytes) { return (ConvertTo-FailedRow -Check 'signature' -File $script:SignatureFile -Reason 'sidecar-too-large') }
    try {
        $text = [System.IO.File]::ReadAllText($sidecarPath, $script:Utf8Strict)
        if (-not (Test-JsonSchema -Json $text -Schema (Get-SignatureSchemaText))) { return (ConvertTo-FailedRow -Check 'signature' -File $script:SignatureFile -Reason 'schema') }
        $sidecar = Read-JsonValue -Text $text
    }
    catch { return (ConvertTo-FailedRow -Check 'signature' -File $script:SignatureFile -Reason 'sidecar-invalid') }
    $problem = Get-SubjectProblem -Manifest $Manifest -Sidecar $sidecar
    if ($null -ne $problem) { return (ConvertTo-FailedRow -Check 'signature' -File $script:SignatureFile -Reason $problem) }
    $provider = Get-JsonMember -InputObject $sidecar -Name 'provider'
    if (Test-OrdinalEqual -Left $provider -Right 'sigstore') { return (Test-AttestationSeal -Directory $Directory -Sidecar $sidecar) }
    if (-not (Test-OrdinalEqual -Left $provider -Right 'keyvault') -and -not (Test-OrdinalEqual -Left $provider -Right 'cosign')) { return (ConvertTo-FailedRow -Check 'signature' -File $script:SignatureFile -Reason 'provider') }
    $material = Get-SignatureMaterial -Sidecar $sidecar
    if ($null -ne $material.Reason) { return (ConvertTo-FailedRow -Check 'signature' -File $script:SignatureFile -Reason $material.Reason) }
    $spki = $material.Spki
    if (Test-OrdinalEqual -Left $Key.State -Right 'given') {
        if (-not (Test-OrdinalEqual -Left $Key.Thumbprint -Right $material.Thumbprint)) { return (ConvertTo-FailedRow -Check 'signature' -File $script:SignatureFile -Reason 'pin') }
        $spki = $Key.Spki
    }
    if (-not (Test-SignatureValue -Digest ([System.Convert]::FromHexString($Manifest.Sha256)) -Signature $material.Signature -Spki $spki)) {
        return (ConvertTo-FailedRow -Check 'signature' -File $script:SignatureFile -Reason 'signature')
    }
    if (Test-OrdinalEqual -Left $Key.State -Right 'given') { return (ConvertTo-CheckRow -Check 'signature' -Result 'passed' -Reason 'verified' -File $script:SignatureFile) }
    $reason = if (Test-OrdinalEqual -Left $Key.State -Right 'invalid') { 'public-key-invalid' } else { 'public-key-not-given' }
    ConvertTo-CheckRow -Check 'signature' -Result 'not-checked' -Reason $reason -File $script:SignatureFile
}

function Test-SignatureSeal {
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][string]$Directory,
        [Parameter(Mandatory)][pscustomobject]$Manifest,
        [Parameter(Mandatory)][pscustomobject]$Key,
        [Parameter(Mandatory)][bool]$Require
    )

    if (-not [System.IO.File]::Exists((Join-BundlePath -Directory $Directory -Relative $script:SignatureFile))) {
        return (ConvertTo-OpenSealRow -Check 'signature' -File $script:SignatureFile -Reason 'no-sidecar' -Require $Require)
    }
    try { Get-SignatureRow -Directory $Directory -Manifest $Manifest -Key $Key }
    catch { ConvertTo-FailedRow -Check 'signature' -File $script:SignatureFile -Reason 'verifier-error' }
}

function Get-ClaimDigest {
    # The claims digest of a receipt, rebuilt from its application claims: for a LedgerEntry claim the HMAC-SHA256 digests of the collection id and of the contents (keyed with the secret key of the claim) are
    # hashed together and then with the protocol name; the digests of all claims, behind their count as a little-endian int32, are hashed once more.
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][object[]]$Claims)

    $digests = [System.Collections.Generic.List[byte[]]]::new()
    foreach ($claim in $Claims) {
        $kind = [string](Get-JsonMember -InputObject $claim -Name 'kind')
        if (Test-OrdinalEqual -Left $kind -Right 'LedgerEntry') {
            $entry = Get-JsonMember -InputObject $claim -Name 'ledgerEntry'
            $collection = [string](Get-JsonMember -InputObject $entry -Name 'collectionId')
            $contents = [string](Get-JsonMember -InputObject $entry -Name 'contents')
            $protocol = [string](Get-JsonMember -InputObject $entry -Name 'protocol')
            $secretText = [string](Get-JsonMember -InputObject $entry -Name 'secretKey')
            if ([string]::IsNullOrEmpty($collection) -or [string]::IsNullOrEmpty($contents) -or -not (Test-OrdinalEqual -Left $protocol -Right 'LedgerEntryV1') -or [string]::IsNullOrEmpty($secretText)) {
                throw [System.FormatException]::new('A LedgerEntry claim is not valid.')
            }
            $hmac = [System.Security.Cryptography.HMACSHA256]::new([System.Convert]::FromBase64String($secretText))
            try {
                $collectionDigest = $hmac.ComputeHash($script:Utf8Strict.GetBytes($collection))
                $contentsDigest = $hmac.ComputeHash($script:Utf8Strict.GetBytes($contents))
            }
            finally { $hmac.Dispose() }
            $entryDigest = [System.Security.Cryptography.SHA256]::HashData([byte[]]($collectionDigest + $contentsDigest))
            $claimDigest = [System.Security.Cryptography.SHA256]::HashData([byte[]]($script:Utf8Strict.GetBytes($protocol) + $entryDigest))
        }
        elseif (Test-OrdinalEqual -Left $kind -Right 'ClaimDigest') {
            $digest = Get-JsonMember -InputObject $claim -Name 'digest'
            $protocol = [string](Get-JsonMember -InputObject $digest -Name 'protocol')
            $value = [string](Get-JsonMember -InputObject $digest -Name 'value')
            if ([string]::IsNullOrEmpty($protocol) -or -not $script:HexRule.IsMatch($value)) { throw [System.FormatException]::new('A ClaimDigest claim is not valid.') }
            $claimDigest = [System.Security.Cryptography.SHA256]::HashData([byte[]]($script:Utf8Strict.GetBytes($protocol) + [System.Convert]::FromHexString($value)))
        }
        else { throw [System.FormatException]::new('An application claim kind is not supported.') }
        $digests.Add([byte[]]$claimDigest)
    }
    $count = [int]$digests.Count
    $joined = [System.Collections.Generic.List[byte]]::new()
    foreach ($shift in 0, 8, 16, 24) { $joined.Add([byte](($count -shr $shift) -band 0xFF)) }
    foreach ($digest in $digests) { $joined.AddRange($digest) }
    [System.Convert]::ToHexString([System.Security.Cryptography.SHA256]::HashData($joined.ToArray())).ToLowerInvariant()
}

function Get-ClaimMismatch {
    # The reason that the claims of the receipt do not hold this entry in this collection, or $null: the contents must be the canonical text of the entry of the sidecar.
    [CmdletBinding()]
    param([AllowNull()][object[]]$Claims, [AllowNull()][object]$Entry, [AllowNull()][string]$CollectionId)

    if ($null -eq $Claims -or $Claims.Count -eq 0) { return 'expected-claims-missing' }
    $expected = ConvertTo-CanonicalText -Value $Entry
    $collectionMatched = $false
    $contentsMatched = $false
    foreach ($claim in $Claims) {
        if (-not (Test-OrdinalEqual -Left (Get-JsonMember -InputObject $claim -Name 'kind') -Right 'LedgerEntry')) { continue }
        $ledgerEntry = Get-JsonMember -InputObject $claim -Name 'ledgerEntry'
        $collection = [string](Get-JsonMember -InputObject $ledgerEntry -Name 'collectionId')
        $contents = [string](Get-JsonMember -InputObject $ledgerEntry -Name 'contents')
        if (Test-OrdinalEqual -Left $collection -Right $CollectionId) {
            $collectionMatched = $true
            if (Test-OrdinalEqual -Left $contents -Right $expected) { $contentsMatched = $true }
        }
    }
    if (-not $collectionMatched) { return 'collection-id-mismatch' }
    if (-not $contentsMatched) { return 'contents-mismatch' }
    $null
}

function Get-ReceiptLeaf {
    # The Merkle leaf of a receipt: SHA-256 of the write-set digest, the SHA-256 of the commit evidence text and the claims digest. Reason says why it cannot be computed, or is $null.
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([AllowNull()][object]$Receipt)

    $leaf = [pscustomobject][ordered]@{ Reason = $null; Hash = $null }
    $components = Get-JsonMember -InputObject $Receipt -Name 'leafComponents', 'leaf_components'
    if ($null -eq $components) { $leaf.Reason = 'leaf-invalid'; return $leaf }
    $writeSet = [string](Get-JsonMember -InputObject $components -Name 'writeSetDigest', 'write_set_digest')
    $claims = [string](Get-JsonMember -InputObject $components -Name 'claimsDigest', 'claims_digest')
    $commitEvidence = [string](Get-JsonMember -InputObject $components -Name 'commitEvidence', 'commit_evidence')
    if (-not $script:HexRule.IsMatch($writeSet)) { $leaf.Reason = 'write-set-digest-invalid'; return $leaf }
    if (-not $script:HexRule.IsMatch($claims)) { $leaf.Reason = 'claims-digest-invalid'; return $leaf }
    if (-not $script:CommitEvidenceRule.IsMatch($commitEvidence)) { $leaf.Reason = 'commit-evidence-invalid'; return $leaf }
    $commitDigest = [System.Security.Cryptography.SHA256]::HashData($script:Utf8Strict.GetBytes($commitEvidence))
    $leaf.Hash = [System.Security.Cryptography.SHA256]::HashData([byte[]]([System.Convert]::FromHexString($writeSet) + $commitDigest + [System.Convert]::FromHexString($claims)))
    $leaf
}

function Get-ReceiptRoot {
    # The Merkle root that the proof leads to from the leaf: each step puts the sibling first (left) or last (right) and hashes with SHA-256. $null when a step is malformed.
    [CmdletBinding()]
    [OutputType([byte[]])]
    param([Parameter(Mandatory)][byte[]]$Leaf, [AllowNull()][object]$Proof)

    if ($Proof -isnot [System.Collections.IList]) { return $null }
    $current = [byte[]]$Leaf
    foreach ($element in $Proof) {
        if ($element -isnot [System.Collections.IDictionary]) { return $null }
        $hasLeft = $element.Contains('left')
        $hasRight = $element.Contains('right')
        if ($hasLeft -eq $hasRight) { return $null }
        $siblingText = [string]$(if ($hasLeft) { $element['left'] } else { $element['right'] })
        if (-not $script:HexRule.IsMatch($siblingText)) { return $null }
        $sibling = [System.Convert]::FromHexString($siblingText)
        $joined = if ($hasLeft) { [byte[]]($sibling + $current) } else { [byte[]]($current + $sibling) }
        $current = [System.Security.Cryptography.SHA256]::HashData($joined)
    }
    , $current
}

function Test-ReceiptNodeSignature {
    # The signature of the ledger node over the Merkle root (a pre-hashed digest, DER), checked with the public key of the node certificate that the receipt carries; the node id, when given, is the SHA-256 of that key.
    [CmdletBinding()]
    [OutputType([bool])]
    param([AllowNull()][object]$Receipt, [Parameter(Mandatory)][byte[]]$Root)

    $certificate = $null
    $ecdsa = $null
    try {
        $certificate = [System.Security.Cryptography.X509Certificates.X509Certificate2]::CreateFromPem([string](Get-JsonMember -InputObject $Receipt -Name 'cert'))
        $ecdsa = [System.Security.Cryptography.X509Certificates.ECDsaCertificateExtensions]::GetECDsaPublicKey($certificate)
        if ($null -eq $ecdsa) { return $false }
        $nodeId = [string](Get-JsonMember -InputObject $Receipt -Name 'nodeId', 'node_id')
        if (-not [string]::IsNullOrEmpty($nodeId) -and -not (Test-OrdinalEqual -Left $nodeId -Right (Get-Sha256Hex -Bytes $ecdsa.ExportSubjectPublicKeyInfo()))) { return $false }
        $signature = [System.Convert]::FromBase64String([string](Get-JsonMember -InputObject $Receipt -Name 'signature'))
        $ecdsa.VerifyHash($Root, $signature, [System.Security.Cryptography.DSASignatureFormat]::Rfc3279DerSequence)
    }
    catch { $false }
    finally {
        if ($null -ne $ecdsa) { $ecdsa.Dispose() }
        if ($null -ne $certificate) { $certificate.Dispose() }
    }
}

function Get-CertificateSignaturePart {
    # The digest of the TBSCertificate of a certificate and its signature, with the hash that the signature algorithm names (ecdsa-with-SHA256, SHA384 or SHA512).
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([Parameter(Mandatory)][System.Security.Cryptography.X509Certificates.X509Certificate2]$Certificate)

    $reader = [System.Formats.Asn1.AsnReader]::new($Certificate.RawData, [System.Formats.Asn1.AsnEncodingRules]::DER)
    $sequence = $reader.ReadSequence()
    $tbsCertificate = $sequence.ReadEncodedValue().ToArray()
    $null = $sequence.ReadSequence()
    $unusedBits = 0
    $signature = $sequence.ReadBitString([ref]$unusedBits)
    if ($unusedBits -ne 0) { throw [System.FormatException]::new('The certificate signature has unused bits.') }
    $sequence.ThrowIfNotEmpty()
    $reader.ThrowIfNotEmpty()
    $algorithm = $Certificate.SignatureAlgorithm.Value
    if (Test-OrdinalEqual -Left $algorithm -Right '1.2.840.10045.4.3.2') { $digest = [System.Security.Cryptography.SHA256]::HashData($tbsCertificate) }
    elseif (Test-OrdinalEqual -Left $algorithm -Right '1.2.840.10045.4.3.3') { $digest = [System.Security.Cryptography.SHA384]::HashData($tbsCertificate) }
    elseif (Test-OrdinalEqual -Left $algorithm -Right '1.2.840.10045.4.3.4') { $digest = [System.Security.Cryptography.SHA512]::HashData($tbsCertificate) }
    else { throw [System.FormatException]::new('The certificate signature algorithm is not supported.') }
    [pscustomobject]@{ Digest = $digest; Signature = $signature }
}

function Test-ReceiptEndorsement {
    # The chain from the node certificate of the receipt, through the service endorsements it lists (oldest to latest), to the identity certificate of the ledger: each certificate must be signed by the next one.
    [CmdletBinding()]
    [OutputType([bool])]
    param([AllowNull()][object]$Receipt, [Parameter(Mandatory)][string]$ServiceCertificatePem)

    $chain = [System.Collections.Generic.List[System.Security.Cryptography.X509Certificates.X509Certificate2]]::new()
    try {
        $chain.Add([System.Security.Cryptography.X509Certificates.X509Certificate2]::CreateFromPem([string](Get-JsonMember -InputObject $Receipt -Name 'cert')))
        $endorsements = Get-JsonMember -InputObject $Receipt -Name 'serviceEndorsements', 'service_endorsements'
        if ($null -ne $endorsements) {
            foreach ($pem in @($endorsements)) { $chain.Add([System.Security.Cryptography.X509Certificates.X509Certificate2]::CreateFromPem([string]$pem)) }
        }
        $chain.Add([System.Security.Cryptography.X509Certificates.X509Certificate2]::CreateFromPem($ServiceCertificatePem))
        for ($index = 0; $index -lt ($chain.Count - 1); $index++) {
            $part = Get-CertificateSignaturePart -Certificate $chain[$index]
            $endorser = [System.Security.Cryptography.X509Certificates.ECDsaCertificateExtensions]::GetECDsaPublicKey($chain[$index + 1])
            try {
                if ($null -eq $endorser -or -not $endorser.VerifyHash($part.Digest, $part.Signature, [System.Security.Cryptography.DSASignatureFormat]::Rfc3279DerSequence)) { return $false }
            }
            finally { if ($null -ne $endorser) { $endorser.Dispose() } }
        }
        $true
    }
    catch { $false }
    finally { foreach ($item in $chain) { $item.Dispose() } }
}

function Test-ReceiptOffline {
    # Everything about a receipt that needs no certificate of the ledger: the claims digest, the claims against this entry and collection, the leaf, the Merkle root and the node signature. Reason is the word of the
    # first failure (as Test-LedgerReceipt words it, without the receipt- prefix), or $null; Receipt is the receipt proper, for the endorsement.
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([AllowNull()][object]$Document, [AllowNull()][object]$Entry, [AllowNull()][string]$CollectionId)

    $verdict = [pscustomobject][ordered]@{ Reason = $null; Receipt = $null }
    if ($Document -isnot [System.Collections.IDictionary]) { $verdict.Reason = 'invalid'; return $verdict }
    $receipt = Get-JsonMember -InputObject $Document -Name 'receipt', 'Receipt'
    $claims = $null
    if ($null -ne $receipt) { $claims = Get-JsonMember -InputObject $Document -Name 'applicationClaims', 'application_claims' }
    else { $receipt = $Document }
    $verdict.Receipt = $receipt
    $claimList = if ($null -eq $claims) { $null } else { [object[]]@($claims) }
    if ($null -ne $claimList -and $claimList.Count -gt 0) {
        try { $computed = Get-ClaimDigest -Claims $claimList }
        catch { $verdict.Reason = 'claims-digest-mismatch'; return $verdict }
        $components = Get-JsonMember -InputObject $receipt -Name 'leafComponents', 'leaf_components'
        if (-not (Test-OrdinalEqual -Left $computed -Right (Get-JsonMember -InputObject $components -Name 'claimsDigest', 'claims_digest'))) { $verdict.Reason = 'claims-digest-mismatch'; return $verdict }
    }
    $verdict.Reason = Get-ClaimMismatch -Claims $claimList -Entry $Entry -CollectionId $CollectionId
    if ($null -ne $verdict.Reason) { return $verdict }
    $leaf = Get-ReceiptLeaf -Receipt $receipt
    if ($null -ne $leaf.Reason) { $verdict.Reason = $leaf.Reason; return $verdict }
    $root = Get-ReceiptRoot -Leaf $leaf.Hash -Proof (Get-JsonMember -InputObject $receipt -Name 'proof')
    if ($null -eq $root) { $verdict.Reason = 'proof-invalid'; return $verdict }
    if (-not (Test-ReceiptNodeSignature -Receipt $receipt -Root $root)) { $verdict.Reason = 'signature-invalid' }
    $verdict
}

function Get-AnchoredLedgerRow {
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][System.Collections.IDictionary]$Sidecar,
        [Parameter(Mandatory)][pscustomobject]$Manifest,
        [Parameter(Mandatory)][pscustomobject]$Certificate
    )

    if ($null -eq $Manifest.Sha256) {
        $reason = if (Test-OrdinalEqual -Left $Manifest.Failure -Right 'missing') { 'bundle-missing' } else { 'subject-mismatch' }
        return (ConvertTo-FailedRow -Check 'ledger' -File $script:LedgerFile -Reason $reason)
    }
    $subject = Get-JsonMember -InputObject $Sidecar -Name 'subject'
    $entry = Get-JsonMember -InputObject $Sidecar -Name 'entry'
    if (-not (Test-OrdinalEqual -Left (Get-JsonMember -InputObject $subject -Name 'sha256') -Right $Manifest.Sha256) -or
        (ConvertTo-LongOrNull -Value (Get-JsonMember -InputObject $subject -Name 'bytes')) -ne $Manifest.Length -or
        -not (Test-OrdinalEqual -Left (Get-JsonMember -InputObject $entry -Name 'bundleSha256') -Right $Manifest.Sha256) -or
        (ConvertTo-LongOrNull -Value (Get-JsonMember -InputObject $entry -Name 'bundleBytes')) -ne $Manifest.Length) {
        return (ConvertTo-FailedRow -Check 'ledger' -File $script:LedgerFile -Reason 'subject-mismatch')
    }
    $collection = [string](Get-JsonMember -InputObject (Get-JsonMember -InputObject $Sidecar -Name 'ledger') -Name 'collectionId')
    $verdict = Test-ReceiptOffline -Document (Get-JsonMember -InputObject $Sidecar -Name 'receipt') -Entry $entry -CollectionId $collection
    if ($null -ne $verdict.Reason) { return (ConvertTo-FailedRow -Check 'ledger' -File $script:LedgerFile -Reason ('receipt-' + $verdict.Reason)) }
    # The entry that the receipt proves must name this drill: a receipt of the same bundle hash that was written for another drill is not an anchor of this one. Test-LedgerAnchor does not ask this.
    $drill = Get-JsonMember -InputObject (Get-JsonMember -InputObject $Manifest.Parsed -Name 'run') -Name 'id'
    if (-not (Test-OrdinalEqual -Left $drill -Right (Get-JsonMember -InputObject $entry -Name 'drillId'))) { return (ConvertTo-FailedRow -Check 'ledger' -File $script:LedgerFile -Reason 'drill-mismatch') }
    if (-not (Test-OrdinalEqual -Left $Certificate.State -Right 'given')) {
        $reason = if (Test-OrdinalEqual -Left $Certificate.State -Right 'invalid') { 'ledger-certificate-invalid' } else { 'ledger-certificate-not-given' }
        return (ConvertTo-CheckRow -Check 'ledger' -Result 'not-checked' -Reason $reason -File $script:LedgerFile)
    }
    if (-not (Test-ReceiptEndorsement -Receipt $verdict.Receipt -ServiceCertificatePem $Certificate.Pem)) { return (ConvertTo-FailedRow -Check 'ledger' -File $script:LedgerFile -Reason 'receipt-endorsement-invalid') }
    ConvertTo-CheckRow -Check 'ledger' -Result 'passed' -Reason 'verified' -File $script:LedgerFile
}

function Get-LedgerRow {
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][string]$Directory,
        [Parameter(Mandatory)][pscustomobject]$Manifest,
        [Parameter(Mandatory)][pscustomobject]$Certificate,
        [Parameter(Mandatory)][bool]$Require
    )

    $sidecarPath = Join-BundlePath -Directory $Directory -Relative $script:LedgerFile
    if ([System.IO.FileInfo]::new($sidecarPath).Length -gt $script:MaxSidecarBytes) { return (ConvertTo-FailedRow -Check 'ledger' -File $script:LedgerFile -Reason 'sidecar-too-large') }
    try { $sidecar = Read-JsonValue -Text ([System.IO.File]::ReadAllText($sidecarPath, $script:Utf8Strict)) }
    catch { return (ConvertTo-FailedRow -Check 'ledger' -File $script:LedgerFile -Reason 'sidecar-invalid') }
    if ($sidecar -isnot [System.Collections.IDictionary]) { return (ConvertTo-FailedRow -Check 'ledger' -File $script:LedgerFile -Reason 'sidecar-invalid') }
    $state = [string](Get-JsonMember -InputObject $sidecar -Name 'state')
    if (Test-OrdinalEqual -Left $state -Right 'pending') { return (ConvertTo-OpenSealRow -Check 'ledger' -File $script:LedgerFile -Reason 'pending' -Require $Require) }
    if (Test-OrdinalEqual -Left $state -Right 'failed') {
        $code = [string](Get-JsonMember -InputObject (Get-JsonMember -InputObject $sidecar -Name 'error') -Name 'code')
        $reason = if ($script:SafeCodeRule.IsMatch($code)) { $code } else { 'failed' }
        return (ConvertTo-OpenSealRow -Check 'ledger' -File $script:LedgerFile -Reason $reason -Require $Require)
    }
    if (-not (Test-OrdinalEqual -Left $state -Right 'anchored')) { return (ConvertTo-FailedRow -Check 'ledger' -File $script:LedgerFile -Reason 'state-invalid') }
    Get-AnchoredLedgerRow -Sidecar $sidecar -Manifest $Manifest -Certificate $Certificate
}

function Test-LedgerSeal {
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][string]$Directory,
        [Parameter(Mandatory)][pscustomobject]$Manifest,
        [Parameter(Mandatory)][pscustomobject]$Certificate,
        [Parameter(Mandatory)][bool]$Require
    )

    if (-not [System.IO.File]::Exists((Join-BundlePath -Directory $Directory -Relative $script:LedgerFile))) {
        return (ConvertTo-OpenSealRow -Check 'ledger' -File $script:LedgerFile -Reason 'no-sidecar' -Require $Require)
    }
    try { Get-LedgerRow -Directory $Directory -Manifest $Manifest -Certificate $Certificate -Require $Require }
    catch { ConvertTo-FailedRow -Check 'ledger' -File $script:LedgerFile -Reason 'verifier-error' }
}

function Resolve-BundleDirectory {
    # The folder of the bundle that Path names (the folder itself, or the folder of its bundle.json), or the reason word that says why there is none.
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([Parameter(Mandatory)][string]$BundlePath)

    $full = $PSCmdlet.GetUnresolvedProviderPathFromPSPath($BundlePath)
    if ([System.IO.Directory]::Exists($full)) { return [pscustomobject]@{ Path = [System.IO.Path]::TrimEndingDirectorySeparator($full); Reason = $null } }
    if (-not [System.IO.File]::Exists($full)) { return [pscustomobject]@{ Path = $null; Reason = 'missing' } }
    if (Test-OrdinalEqual -Left ([System.IO.Path]::GetFileName($full)) -Right $script:ManifestFile) { return [pscustomobject]@{ Path = [System.IO.Path]::GetDirectoryName($full); Reason = $null } }
    [pscustomobject]@{ Path = $null; Reason = 'not-a-bundle' }
}

$script:BundleSchemaText = @'
{
  "$schema": "https://json-schema.org/draft/2020-12/schema",
  "$id": "https://raw.githubusercontent.com/srnichols/azure-resilience-forge/main/src/scripts/dr-pipeline/schema/evidence-bundle.schema.json",
  "title": "Evidence bundle",
  "description": "bundle.json, the manifest of the evidence bundle of one drill, and in $defs the two detached seal files that sit beside it (signatureSidecar for seal/signature.json and ledgerSidecar for seal/ledger.json). bundle.json is written once, as canonical JSON bytes, and holds no signature and no ledger reference, because a signed object cannot contain its own signature: every object is closed, so a seal or signature member is refused. Hashes are lowercase SHA-256 hex. Artifacts are listed by ordinal path (a writer and Test-EvidenceBundle check the order, which a schema cannot say), never list bundle.json or seal/, and are limited to report.html, results/*.json, oscal/*.json and cloudevents.ndjson. measured and score are optional: a run whose Stage 6 artifacts are absent writes neither.",
  "type": "object",
  "additionalProperties": false,
  "required": ["schemaVersion", "run", "measurements", "coverage", "mappings", "export", "artifacts", "integrity"],
  "properties": {
    "schemaVersion": { "const": "1.0" },
    "run": { "$ref": "#/$defs/run" },
    "measurements": {
      "type": "array",
      "description": "The flat union of the measurements of every result: the module id plus the members of a stage-result measurement.",
      "items": { "$ref": "#/$defs/measurement" }
    },
    "coverage": {
      "type": "object",
      "additionalProperties": false,
      "required": ["modules"],
      "description": "One row per module result and no aggregate state.",
      "properties": {
        "modules": { "type": "array", "items": { "$ref": "#/$defs/moduleCoverage" } }
      }
    },
    "measured": { "$ref": "#/$defs/measured" },
    "score": { "$ref": "#/$defs/score" },
    "mappings": { "type": "array", "items": { "$ref": "#/$defs/mapping" } },
    "export": { "$ref": "#/$defs/exportState" },
    "artifacts": { "type": "array", "items": { "$ref": "#/$defs/artifact" } },
    "integrity": {
      "type": "object",
      "additionalProperties": false,
      "required": ["algorithm"],
      "properties": { "algorithm": { "const": "SHA-256" } }
    }
  },
  "$defs": {
    "timestamp": {
      "type": "string",
      "pattern": "^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}(\\.[0-9]+)?(Z|[+-][0-9]{2}:[0-9]{2})(?![\\s\\S])"
    },
    "instant": {
      "type": "string",
      "pattern": "^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}(\\.[0-9]{0,6}[1-9])?Z(?![\\s\\S])"
    },
    "token": { "type": "string", "pattern": "^[a-z0-9][a-z0-9-]{0,63}(?![\\s\\S])" },
    "sha256": { "type": "string", "pattern": "^[0-9a-f]{64}(?![\\s\\S])" },
    "stage": { "enum": ["protect", "deploy", "restore", "integrity", "scan", "functional", "score", "respond"] },
    "artifactPath": {
      "type": "string",
      "description": "report.html, cloudevents.ndjson, results/<name>.json or oscal/<name>.json: relative, one folder deep, ASCII letters, digits, dot, underscore and hyphen, no dot segment, no device name (con, prn, aux, nul, com0 to com9, lpt0 to lpt9).",
      "pattern": "^(?:report\\.html|cloudevents\\.ndjson|(?:results|oscal)/(?!(?:[Cc][Oo][Nn]|[Pp][Rr][Nn]|[Aa][Uu][Xx]|[Nn][Uu][Ll]|[Cc][Oo][Mm][0-9]|[Ll][Pp][Tt][0-9])(?:\\.|(?![\\s\\S])))(?![^/]*\\.\\.)[A-Za-z0-9][A-Za-z0-9._-]{0,127}\\.json)(?![\\s\\S])"
    },
    "run": {
      "type": "object",
      "additionalProperties": false,
      "required": ["id", "cellType", "startedAt", "completedAt", "manifestName"],
      "properties": {
        "id": { "type": "string", "pattern": "^[a-z0-9][a-z0-9-]{0,39}(?![\\s\\S])" },
        "cellType": { "enum": ["validation-twin", "recovery-twin-ephemeral", "recovery-twin-persistent", "forensic", "analytics"] },
        "startedAt": { "$ref": "#/$defs/timestamp" },
        "completedAt": { "$ref": "#/$defs/timestamp" },
        "manifestName": { "type": "string", "maxLength": 128, "pattern": "^[^\\u0000-\\u001F\\u007F]+(?![\\s\\S])" }
      }
    },
    "measurement": {
      "type": "object",
      "additionalProperties": false,
      "required": ["module", "name", "value", "unit", "source", "observedAt"],
      "properties": {
        "module": { "$ref": "#/$defs/token" },
        "name": { "type": "string", "pattern": "^[a-z][a-z0-9]*(\\.[a-z0-9]+)+(?![\\s\\S])" },
        "value": { "type": ["number", "string"] },
        "unit": { "type": "string", "minLength": 1 },
        "source": { "enum": ["platform", "forge-timer", "in-guest"] },
        "observedAt": { "$ref": "#/$defs/timestamp" }
      }
    },
    "moduleCoverage": {
      "type": "object",
      "additionalProperties": false,
      "required": ["id", "stage", "state", "fraction"],
      "properties": {
        "id": { "$ref": "#/$defs/token" },
        "stage": { "$ref": "#/$defs/stage" },
        "state": { "enum": ["complete", "partial", "skipped", "unavailable", "not-applicable"] },
        "fraction": { "type": "number", "minimum": 0, "maximum": 1 },
        "reason": { "type": "string", "minLength": 1 }
      },
      "if": { "properties": { "state": { "const": "complete" } }, "required": ["state"] },
      "then": { "properties": { "fraction": { "const": 1 } } },
      "else": { "required": ["reason"] }
    },
    "measured": {
      "type": "object",
      "additionalProperties": false,
      "description": "The measured recovery metrics of the run (Get-MeasuredRecovery): the members of measured-recovery.json.",
      "required": ["schemaVersion", "t0", "clocks", "comparison", "drill"],
      "properties": {
        "schemaVersion": { "const": "1.0" },
        "runId": { "type": "string", "pattern": "^[a-z0-9][a-z0-9-]{0,39}(?![\\s\\S])" },
        "t0": { "anyOf": [{ "$ref": "#/$defs/instant" }, { "type": "null" }] },
        "clocks": { "type": "object" },
        "comparison": { "type": "array", "items": { "type": "object" } },
        "drill": { "type": "object" }
      }
    },
    "score": {
      "type": "object",
      "additionalProperties": false,
      "description": "The ScoreV2 result of the run (Get-ScoreV2): the members of score-v2-result.json.",
      "required": ["scoreVersion", "overall", "grade", "pass", "overallResult"],
      "properties": {
        "scoreVersion": { "const": "2.0" },
        "overall": { "type": "number", "minimum": 0, "maximum": 100 },
        "grade": { "enum": ["Excellent", "Good", "Fair", "Poor"] },
        "pass": { "type": "boolean" },
        "overallResult": { "enum": ["pass", "partial", "fail", "error"] },
        "dataHealth": { "type": "number", "minimum": 0, "maximum": 1 },
        "infraHealth": { "type": "number", "minimum": 0, "maximum": 1 },
        "recoveryHealth": { "type": "number", "minimum": 0, "maximum": 1 },
        "securityHealth": { "type": "number", "minimum": 0, "maximum": 1 },
        "dimensions": { "type": "array", "items": { "type": "object" } },
        "caps": { "type": "array", "items": { "type": "object" } },
        "reasons": { "type": "array", "items": { "type": "string" } },
        "corroboration": { "type": "array", "items": { "type": "object" } }
      }
    },
    "mapping": {
      "type": "object",
      "additionalProperties": false,
      "required": ["id", "label", "microsoftSource", "sources", "controls", "evidenceCategories", "note"],
      "properties": {
        "id": { "$ref": "#/$defs/token" },
        "label": { "type": "string", "minLength": 1, "maxLength": 128 },
        "microsoftSource": { "type": "boolean" },
        "sources": { "type": "array", "items": { "$ref": "#/$defs/mappingSource" } },
        "controls": { "type": "array", "items": { "$ref": "#/$defs/mappingControl" } },
        "evidenceCategories": { "type": "array", "items": { "$ref": "#/$defs/token" } },
        "note": { "type": "string", "maxLength": 1024 }
      }
    },
    "mappingSource": {
      "type": "object",
      "additionalProperties": false,
      "required": ["kind", "standardId", "displayName", "version", "retrievedOn", "url"],
      "properties": {
        "kind": { "$ref": "#/$defs/token" },
        "standardId": { "type": "string", "minLength": 1, "maxLength": 256 },
        "displayName": { "type": "string", "minLength": 1, "maxLength": 256 },
        "version": { "type": "string", "minLength": 1, "maxLength": 64 },
        "retrievedOn": { "type": "string", "pattern": "^[0-9]{4}-[0-9]{2}-[0-9]{2}(?![\\s\\S])" },
        "url": { "type": "string", "maxLength": 1024, "pattern": "^https://[^\\s?]+(?![\\s\\S])" }
      }
    },
    "mappingControl": {
      "type": "object",
      "additionalProperties": false,
      "required": ["id", "source", "title", "evidence", "reviewStatus"],
      "properties": {
        "id": { "type": "string", "minLength": 1, "maxLength": 256 },
        "source": { "$ref": "#/$defs/token" },
        "title": { "type": "string", "minLength": 1, "maxLength": 512 },
        "evidence": {
          "type": "array",
          "items": {
            "type": "object",
            "additionalProperties": false,
            "required": ["kind", "ref"],
            "properties": {
              "kind": { "$ref": "#/$defs/token" },
              "ref": { "$ref": "#/$defs/artifactPath" }
            }
          }
        },
        "reviewStatus": { "enum": ["unreviewed", "reviewed"] }
      }
    },
    "exportState": {
      "type": "object",
      "additionalProperties": false,
      "description": "The export state that evidence-export writes to work/export-state.json and the bundle embeds as export.",
      "required": ["state", "checkedAt", "channel", "tables"],
      "properties": {
        "state": { "enum": ["verified", "missing"] },
        "checkedAt": { "$ref": "#/$defs/timestamp" },
        "channel": { "enum": ["metrics", "blob-list", "none"] },
        "tables": { "type": "array", "items": { "type": "string", "pattern": "^[A-Za-z][A-Za-z0-9_]{0,127}(?![\\s\\S])" } },
        "observedAt": { "$ref": "#/$defs/timestamp" },
        "reason": { "type": "string", "minLength": 1, "maxLength": 512 }
      }
    },
    "artifact": {
      "type": "object",
      "additionalProperties": false,
      "required": ["path", "sha256", "bytes"],
      "properties": {
        "path": { "$ref": "#/$defs/artifactPath" },
        "sha256": { "$ref": "#/$defs/sha256" },
        "bytes": { "type": "integer", "minimum": 0, "maximum": 1048576 }
      }
    },
    "sealSubject": {
      "type": "object",
      "additionalProperties": false,
      "required": ["sha256", "bytes"],
      "properties": {
        "sha256": { "$ref": "#/$defs/sha256" },
        "bytes": { "type": "integer", "minimum": 1, "maximum": 20971520 }
      }
    },
    "signatureSidecar": {
      "type": "object",
      "additionalProperties": false,
      "description": "seal/signature.json (forge.evidence-signature/1), written by the report signer and never inside bundle.json. A keyvault or cosign signature has algorithm, digestAlgorithm, signature (base64 of the 64-byte R then S) and key; a sigstore sidecar has attestation instead and carries no signature and no key.",
      "required": ["schema", "provider", "subject", "signedAt", "exportVerifiedAt"],
      "properties": {
        "schema": { "const": "forge.evidence-signature/1" },
        "provider": { "enum": ["keyvault", "cosign", "sigstore"] },
        "subject": {
          "type": "object",
          "additionalProperties": false,
          "required": ["path", "sha256", "bytes"],
          "properties": {
            "path": { "const": "bundle.json" },
            "sha256": { "$ref": "#/$defs/sha256" },
            "bytes": { "type": "integer", "minimum": 1, "maximum": 20971520 }
          }
        },
        "signedAt": { "$ref": "#/$defs/timestamp" },
        "exportVerifiedAt": { "$ref": "#/$defs/timestamp" },
        "algorithm": { "const": "ES256" },
        "digestAlgorithm": { "const": "SHA-256" },
        "signature": { "type": "string", "pattern": "^[A-Za-z0-9+/]{86}==(?![\\s\\S])" },
        "key": {
          "type": "object",
          "additionalProperties": false,
          "required": ["id", "version", "publicKey", "thumbprintSha256"],
          "properties": {
            "id": { "type": "string", "minLength": 1, "maxLength": 256 },
            "version": { "type": "string", "minLength": 1, "maxLength": 256 },
            "publicKey": { "type": "string", "pattern": "^[A-Za-z0-9+/]{8,}={0,2}(?![\\s\\S])" },
            "thumbprintSha256": { "$ref": "#/$defs/sha256" }
          }
        },
        "attestation": {
          "type": "object",
          "additionalProperties": false,
          "required": ["path", "sha256", "bytes"],
          "properties": {
            "path": { "const": "seal/attestation.json" },
            "sha256": { "$ref": "#/$defs/sha256" },
            "bytes": { "type": "integer", "minimum": 1, "maximum": 1048576 }
          }
        }
      },
      "if": { "properties": { "provider": { "const": "sigstore" } }, "required": ["provider"] },
      "then": {
        "required": ["attestation"],
        "not": { "anyOf": [{ "required": ["algorithm"] }, { "required": ["digestAlgorithm"] }, { "required": ["signature"] }, { "required": ["key"] }] }
      },
      "else": {
        "required": ["algorithm", "digestAlgorithm", "signature", "key"],
        "not": { "required": ["attestation"] }
      }
    },
    "ledgerSidecar": {
      "type": "object",
      "additionalProperties": false,
      "description": "seal/ledger.json (forge.evidence-ledger/1), written by the ledger anchor and never inside bundle.json. pending is the write-ahead record (written before the POST: entry, tags and createdAt, and transactionId once the service accepted the write; no receipt); anchored holds the receipt and the service certificate; failed holds the refusal.",
      "required": ["schema", "state", "ledger", "apiVersion", "subject"],
      "properties": {
        "schema": { "const": "forge.evidence-ledger/1" },
        "state": { "enum": ["pending", "anchored", "failed"] },
        "ledger": {
          "type": "object",
          "additionalProperties": false,
          "required": ["name", "collectionId"],
          "properties": {
            "name": { "type": "string", "pattern": "^[A-Za-z0-9][A-Za-z0-9-]{1,30}[A-Za-z0-9](?![\\s\\S])" },
            "collectionId": { "type": "string", "minLength": 1, "maxLength": 256 }
          }
        },
        "apiVersion": { "type": "string", "pattern": "^[0-9]{4}-[0-9]{2}-[0-9]{2}(?![\\s\\S])" },
        "subject": { "$ref": "#/$defs/sealSubject" },
        "transactionId": { "type": "string", "pattern": "^[0-9]+\\.[0-9]+(?![\\s\\S])" },
        "tags": {
          "type": "array",
          "minItems": 1,
          "maxItems": 5,
          "items": { "type": "string", "pattern": "^[A-Za-z0-9_.~-]{1,63}(?![\\s\\S])" }
        },
        "entry": { "type": "object" },
        "createdAt": { "$ref": "#/$defs/timestamp" },
        "receipt": { "type": "object" },
        "serviceCertificatePem": { "type": "string", "maxLength": 16384, "pattern": "^-----BEGIN CERTIFICATE-----[\\s\\S]*-----END CERTIFICATE-----\\n?(?![\\s\\S])" },
        "anchoredAt": { "$ref": "#/$defs/timestamp" },
        "error": {
          "type": "object",
          "additionalProperties": false,
          "required": ["code", "message"],
          "properties": {
            "code": { "type": "string", "minLength": 1, "maxLength": 128 },
            "message": { "type": "string", "maxLength": 512 }
          }
        }
      },
      "allOf": [
        {
          "if": { "properties": { "state": { "const": "pending" } }, "required": ["state"] },
          "then": {
            "required": ["entry", "tags", "createdAt"],
            "not": { "anyOf": [{ "required": ["receipt"] }, { "required": ["serviceCertificatePem"] }, { "required": ["anchoredAt"] }, { "required": ["error"] }] }
          }
        },
        {
          "if": { "properties": { "state": { "const": "anchored" } }, "required": ["state"] },
          "then": {
            "required": ["transactionId", "tags", "entry", "receipt", "serviceCertificatePem", "anchoredAt"],
            "not": { "required": ["error"] }
          }
        },
        {
          "if": { "properties": { "state": { "const": "failed" } }, "required": ["state"] },
          "then": {
            "required": ["error"],
            "not": { "anyOf": [{ "required": ["receipt"] }, { "required": ["serviceCertificatePem"] }, { "required": ["anchoredAt"] }] }
          }
        }
      ]
    }
  }
}
'@

$bundleFolder = Resolve-BundleDirectory -BundlePath $Path
$publicKeyInfo = Get-PublicKeyInfo -Value $PublicKey
$certificateInfo = Get-CertificateInfo -Value $LedgerCertificate
$checks = [System.Collections.Generic.List[object]]::new()
$bundleSha256 = $null
$export = 'unknown'
if ($null -ne $bundleFolder.Reason) {
    $checks.Add((ConvertTo-FailedRow -Check 'manifest' -File $script:ManifestFile -Reason $bundleFolder.Reason))
    foreach ($check in 'artifact', 'unlisted', 'signature', 'ledger') { $checks.Add((ConvertTo-CheckRow -Check $check -Result 'not-checked' -Reason 'no-bundle' -File $null)) }
}
else {
    $integrity = Test-BundleIntegrity -Directory $bundleFolder.Path
    foreach ($row in $integrity.Rows) { $checks.Add($row) }
    $bundleSha256 = $integrity.Manifest.Sha256
    $export = $integrity.Manifest.Export
    $checks.Add((Test-SignatureSeal -Directory $bundleFolder.Path -Manifest $integrity.Manifest -Key $publicKeyInfo -Require ([bool]$RequireSigned)))
    $checks.Add((Test-LedgerSeal -Directory $bundleFolder.Path -Manifest $integrity.Manifest -Certificate $certificateInfo -Require ([bool]$RequireAnchored)))
}

$failedCount = 0
$notCheckedCount = 0
foreach ($row in $checks) {
    if (Test-OrdinalEqual -Left $row.Result -Right 'failed') { $failedCount++ }
    elseif (Test-OrdinalEqual -Left $row.Result -Right 'not-checked') { $notCheckedCount++ }
}
if ($failedCount -gt 0) { $verdict = 'invalid'; $exitCode = 1 }
elseif ($notCheckedCount -gt 0) { $verdict = 'not-verified'; $exitCode = 2 }
else { $verdict = 'valid'; $exitCode = 0 }

[pscustomobject][ordered]@{
    Verdict      = $verdict
    Valid        = ($exitCode -eq 0)
    Export       = $export
    BundleSha256 = $bundleSha256
    Checks       = $checks.ToArray()
}
exit $exitCode
