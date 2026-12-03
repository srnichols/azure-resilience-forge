#Requires -Version 7.4

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

Import-Module (Join-Path $PSScriptRoot 'EvidenceCommon.psm1')
Import-Module (Join-Path $PSScriptRoot 'StageModule.Common.psm1')
Import-Module (Join-Path $PSScriptRoot 'ScanEngine.Common.psm1')

$script:KeyVaultSignApiVersion = '2025-07-01'
$script:KeyVaultResource = 'https://vault.azure.net'
$script:SignatureSchema = 'forge.evidence-signature/1'
$script:EvidenceSchemaPath = [System.IO.Path]::GetFullPath([System.IO.Path]::Combine($PSScriptRoot, '..', 'schema', 'evidence-bundle.schema.json'))
$script:SignatureFormat = [System.Security.Cryptography.DSASignatureFormat]::IeeeP1363FixedFieldConcatenation
$script:ThumbprintPattern = [regex]::new('\A[0-9a-f]{64}\z', [System.Text.RegularExpressions.RegexOptions]::CultureInvariant)
$script:VaultNamePattern = [regex]::new('\A[A-Za-z0-9-]{3,24}\z', [System.Text.RegularExpressions.RegexOptions]::CultureInvariant)
# The Key Vault DNS suffix of the public cloud only. The token that Invoke-ScanAzRest sends is made for https://vault.azure.net, so a key reference on any other host is refused before a token is requested: a vault of a sovereign cloud (.vault.azure.cn, .vault.usgovcloudapi.net) would refuse that token, and its audience is not checked here (unverified:).
$script:VaultHostSuffix = [string[]]@('.vault.azure.net')
$script:KeyPartPattern = [regex]::new('\A[A-Za-z0-9-._]{1,256}\z', [System.Text.RegularExpressions.RegexOptions]::CultureInvariant)
$script:ModuleStage = 'score'
$script:ModuleId = 'report-signer'
$script:ModuleVersion = '1.0.0'
$script:ModuleClass = 'evidence-exporter'
$script:ModuleMaturity = 'ga'

function New-ReportSignerError {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'It creates an ErrorRecord and changes no state.')]
    [CmdletBinding()]
    [OutputType([System.Management.Automation.ErrorRecord])]
    param(
        [Parameter(Mandatory)][string]$ErrorId,
        [Parameter(Mandatory)][string]$Reason,
        [Parameter(Mandatory)][string]$Message,
        [System.Exception]$Inner
    )

    $exception = if ($PSBoundParameters.ContainsKey('Inner')) {
        [System.InvalidOperationException]::new($Message, $Inner)
    }
    else {
        [System.InvalidOperationException]::new($Message)
    }
    $exception.Data['Reason'] = $Reason
    [System.Management.Automation.ErrorRecord]::new(
        $exception,
        $ErrorId,
        [System.Management.Automation.ErrorCategory]::InvalidData,
        $Reason)
}

function Get-ReportMember {
    [CmdletBinding()]
    [OutputType([object])]
    param(
        [AllowNull()][object]$InputObject,
        [Parameter(Mandatory)][string]$Name
    )

    if ($null -eq $InputObject) { return $null }
    if ($InputObject -is [System.Collections.IDictionary]) {
        foreach ($key in @($InputObject.Keys)) {
            if ($key -is [string] -and [string]::Equals([string]$key, $Name, [System.StringComparison]::OrdinalIgnoreCase)) {
                return , $InputObject[$key]
            }
        }
        return $null
    }
    foreach ($property in @($InputObject.PSObject.Properties)) {
        if ([string]::Equals($property.Name, $Name, [System.StringComparison]::OrdinalIgnoreCase)) {
            return , $property.Value
        }
    }
    $null
}

function Test-ReportMember {
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [AllowNull()][object]$InputObject,
        [Parameter(Mandatory)][string]$Name
    )

    if ($null -eq $InputObject) { return $false }
    if ($InputObject -is [System.Collections.IDictionary]) {
        foreach ($key in @($InputObject.Keys)) {
            if ($key -is [string] -and [string]::Equals([string]$key, $Name, [System.StringComparison]::OrdinalIgnoreCase)) { return $true }
        }
        return $false
    }
    foreach ($property in @($InputObject.PSObject.Properties)) {
        if ([string]::Equals($property.Name, $Name, [System.StringComparison]::OrdinalIgnoreCase)) { return $true }
    }
    $false
}

function ConvertTo-ReportBase64Url {
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][AllowEmptyCollection()][byte[]]$Bytes)

    [Convert]::ToBase64String($Bytes).TrimEnd('=').Replace('+', '-').Replace('/', '_')
}

function ConvertFrom-ReportBase64Url {
    [CmdletBinding()]
    [OutputType([byte[]])]
    param([Parameter(Mandatory)][string]$Text)

    $normal = $Text.Replace('-', '+').Replace('_', '/')
    $normal = $normal.PadRight($normal.Length + ((4 - ($normal.Length % 4)) % 4), '=')
    try { , [Convert]::FromBase64String($normal) }
    catch { throw (New-ReportSignerError -ErrorId 'ReportSignatureInvalid' -Reason 'base64url' -Message 'A base64url value of the signature is invalid.' -Inner $_.Exception) }
}

function ConvertFrom-ReportSignatureBase64 {
    [CmdletBinding()]
    [OutputType([byte[]])]
    param([Parameter(Mandatory)][string]$Text)

    try { , [Convert]::FromBase64String($Text) }
    catch {
        try { , (ConvertFrom-ReportBase64Url -Text $Text) }
        catch { throw (New-ReportSignerError -ErrorId 'ReportSignatureInvalid' -Reason 'base64' -Message 'A signature value is not valid base64.' -Inner $_.Exception) }
    }
}

function Get-ReportSignerNow {
    [CmdletBinding()]
    [OutputType([datetime])]
    param()

    [datetime]::UtcNow
}

function ConvertTo-ReportInstant {
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][datetime]$Value)

    $Value.ToUniversalTime().ToString("yyyy-MM-dd'T'HH:mm:ss'Z'", [System.Globalization.CultureInfo]::InvariantCulture)
}

function Resolve-ReportKeyReference {
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][ValidateNotNull()][object]$KeyReference,
        [AllowNull()][pscustomobject]$Context
    )

    $id = Get-ReportMember -InputObject $KeyReference -Name 'Id'
    $vaultUri = Get-ReportMember -InputObject $KeyReference -Name 'VaultUri'
    $vaultName = Get-ReportMember -InputObject $KeyReference -Name 'VaultName'
    $keyName = Get-ReportMember -InputObject $KeyReference -Name 'KeyName'
    if ($keyName -isnot [string]) { $keyName = Get-ReportMember -InputObject $KeyReference -Name 'Name' }
    $keyVersion = Get-ReportMember -InputObject $KeyReference -Name 'KeyVersion'
    if ($keyVersion -isnot [string]) { $keyVersion = Get-ReportMember -InputObject $KeyReference -Name 'Version' }
    $referenceContext = Get-ReportMember -InputObject $KeyReference -Name 'Context'

    if ($id -is [string] -and $id.Length -gt 0) {
        $keyUri = $null
        try { $keyUri = [uri]$id }
        catch { $keyUri = $null }
        if ($null -ne $keyUri -and $keyUri.IsAbsoluteUri) {
            $parts = @($keyUri.AbsolutePath.Trim('/') -split '/')
            if ($parts.Count -ge 3 -and $parts[$parts.Count - 3] -ceq 'keys') {
                if ([string]::IsNullOrEmpty($keyName)) { $keyName = [uri]::UnescapeDataString($parts[$parts.Count - 2]) }
                if ([string]::IsNullOrEmpty($keyVersion)) { $keyVersion = [uri]::UnescapeDataString($parts[$parts.Count - 1]) }
                $vaultUri = $keyUri.GetLeftPart([System.UriPartial]::Authority)
            }
        }
    }

    if ([string]::IsNullOrEmpty([string]$vaultUri)) {
        if ($vaultName -isnot [string] -or -not $script:VaultNamePattern.IsMatch($vaultName)) {
            throw (New-ReportSignerError -ErrorId 'ReportSignerConfiguration' -Reason 'key-reference' -Message 'The signing key needs a vault URI or vault name.')
        }
        $vaultUri = 'https://' + $vaultName + '.vault.azure.net'
    }
    $parsedVault = $null
    try { $parsedVault = [uri]([string]$vaultUri).TrimEnd('/') }
    catch { $parsedVault = $null }
    if ($null -eq $parsedVault -or -not $parsedVault.IsAbsoluteUri -or $parsedVault.Scheme -cne 'https') {
        throw (New-ReportSignerError -ErrorId 'ReportSignerConfiguration' -Reason 'key-reference' -Message 'The signing key vault URI is invalid.')
    }
    if ($parsedVault.Query.Length -gt 0 -or $parsedVault.Fragment.Length -gt 0) {
        throw (New-ReportSignerError -ErrorId 'ReportSignerConfiguration' -Reason 'key-reference' -Message 'The signing key vault URI must not carry a query or fragment.')
    }
    $vaultNameFromUri = $parsedVault.Host.Split('.')[0]
    # The token that Invoke-ScanAzRest sends is made for the Key Vault audience and goes to whatever host the URI names, so the host has to be one vault name under a Key Vault DNS suffix, on the default port and with no user information.
    $vaultHostName = $parsedVault.Host.ToLowerInvariant()
    $vaultSuffix = @($script:VaultHostSuffix | Where-Object { $vaultHostName.EndsWith($_, [System.StringComparison]::Ordinal) })
    $vaultLabel = if ($vaultSuffix.Count -eq 1) { $vaultHostName.Substring(0, $vaultHostName.Length - $vaultSuffix[0].Length) } else { '' }
    if ($vaultSuffix.Count -ne 1 -or -not $script:VaultNamePattern.IsMatch($vaultLabel) -or $parsedVault.UserInfo.Length -gt 0 -or -not $parsedVault.IsDefaultPort) {
        throw (New-ReportSignerError -ErrorId 'ReportSignerConfiguration' -Reason 'key-reference' -Message 'The signing key vault URI must name one public-cloud Key Vault host (vault.azure.net) on the default port.')
    }
    if ($keyName -isnot [string] -or -not $script:KeyPartPattern.IsMatch($keyName)) {
        throw (New-ReportSignerError -ErrorId 'ReportSignerConfiguration' -Reason 'key-reference' -Message 'The signing key needs a key name.')
    }
    if ($keyVersion -isnot [string] -or -not $script:KeyPartPattern.IsMatch($keyVersion) -or [string]::Equals($keyVersion, 'latest', [System.StringComparison]::OrdinalIgnoreCase)) {
        throw (New-ReportSignerError -ErrorId 'ReportSignerConfiguration' -Reason 'key-version' -Message 'The signing key version must name one version; latest is refused.')
    }

    $baseUri = $parsedVault.GetLeftPart([System.UriPartial]::Authority).TrimEnd('/')
    $keyId = '{0}/keys/{1}/{2}' -f $baseUri, [uri]::EscapeDataString($keyName), [uri]::EscapeDataString($keyVersion)
    $effectiveContext = if ($referenceContext -is [pscustomobject]) { $referenceContext } elseif ($null -ne $Context) { $Context } else { [pscustomobject]@{} }
    [pscustomobject][ordered]@{
        VaultName  = $vaultNameFromUri
        VaultUri   = $baseUri
        KeyName    = $keyName
        KeyVersion = $keyVersion
        Id         = $keyId
        Context    = $effectiveContext
    }
}

function Get-ReportBundleSubject {
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([Parameter(Mandatory)][string]$BundleDir)

    $directory = $PSCmdlet.GetUnresolvedProviderPathFromPSPath($BundleDir)
    $bundlePath = Get-EvidencePath -Name BundleFile -BaseDirectory $directory
    if (-not [System.IO.File]::Exists($bundlePath)) {
        throw (New-ReportSignerError -ErrorId 'ReportSignerConfiguration' -Reason 'bundle-missing' -Message 'The evidence bundle does not hold bundle.json.')
    }
    try { $bundle = Read-EvidenceJson -Path $bundlePath }
    catch {
        throw (New-ReportSignerError -ErrorId 'ReportSignatureInvalid' -Reason 'bundle-json' -Message 'The evidence bundle is not valid JSON.' -Inner $_.Exception)
    }
    $export = Get-ReportMember -InputObject $bundle -Name 'export'
    $state = Get-ReportMember -InputObject $export -Name 'state'
    if ($state -isnot [string] -or $state -cne 'verified') {
        throw (New-ReportSignerError -ErrorId 'ReportSignatureExportMissing' -Reason 'export-missing' -Message 'The evidence export is not verified; the report cannot be signed.')
    }
    $checkedAt = Get-ReportMember -InputObject $export -Name 'checkedAt'
    if ($checkedAt -isnot [string] -or $checkedAt.Length -eq 0) {
        throw (New-ReportSignerError -ErrorId 'ReportSignatureInvalid' -Reason 'export-time' -Message 'The verified export has no checkedAt timestamp.')
    }
    [pscustomobject][ordered]@{
        BundleDir      = $directory
        BundlePath     = $bundlePath
        Sha256         = Get-EvidenceHash -Path $bundlePath
        Bytes          = [long][System.IO.FileInfo]::new($bundlePath).Length
        ExportVerifiedAt = $checkedAt
        Bundle         = $bundle
    }
}

function Get-ReportKeyResponse {
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([Parameter(Mandatory)][pscustomobject]$Key)

    Invoke-ScanAzRest -Context $Key.Context -Method 'GET' -Uri ($Key.Id + '?api-version=' + $script:KeyVaultSignApiVersion) -Resource $script:KeyVaultResource
}

function Get-ReportPublicKey {
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][object]$Response,
        [Parameter(Mandatory)][pscustomobject]$Key
    )

    $keyJson = Get-ReportMember -InputObject $Response -Name 'key'
    $publicKey = Get-ReportMember -InputObject $Response -Name 'publicKey'
    $spki = $null
    if ($publicKey -is [string] -and $publicKey.Length -gt 0) {
        try { $spki = [Convert]::FromBase64String($publicKey) }
        catch { throw (New-ReportSignerError -ErrorId 'ReportSignatureInvalid' -Reason 'public-key' -Message 'The key service returned an invalid public key.' -Inner $_.Exception) }
    }
    else {
        $keyType = [string](Get-ReportMember -InputObject $keyJson -Name 'kty')
        $curve = [string](Get-ReportMember -InputObject $keyJson -Name 'crv')
        $xText = [string](Get-ReportMember -InputObject $keyJson -Name 'x')
        $yText = [string](Get-ReportMember -InputObject $keyJson -Name 'y')
        if ($keyType -cne 'EC' -or $curve -cne 'P-256' -or $xText.Length -eq 0 -or $yText.Length -eq 0) {
            throw (New-ReportSignerError -ErrorId 'ReportSignatureInvalid' -Reason 'public-key' -Message 'The key service did not return an EC P-256 public key.')
        }
        try {
            $x = ConvertFrom-ReportBase64Url -Text $xText
            $y = ConvertFrom-ReportBase64Url -Text $yText
            if ($x.Length -ne 32 -or $y.Length -ne 32) { throw [System.FormatException]::new('P-256 coordinates are not 32 bytes.') }
            $point = [System.Security.Cryptography.ECPoint]::new()
            $point.X = $x
            $point.Y = $y
            $parameters = [System.Security.Cryptography.ECParameters]::new()
            $parameters.Curve = [System.Security.Cryptography.ECCurve]::CreateFromFriendlyName('nistP256')
            $parameters.Q = $point
            $ecdsa = [System.Security.Cryptography.ECDsa]::Create()
            try {
                $ecdsa.ImportParameters($parameters)
                $spki = $ecdsa.ExportSubjectPublicKeyInfo()
            }
            finally { $ecdsa.Dispose() }
        }
        catch {
            if ($_.Exception -is [System.Management.Automation.RuntimeException] -and $_.FullyQualifiedErrorId -ceq 'ReportSignatureInvalid') { throw }
            throw (New-ReportSignerError -ErrorId 'ReportSignatureInvalid' -Reason 'public-key' -Message 'The key service returned an invalid EC P-256 public key.' -Inner $_.Exception)
        }
    }
    if ($null -eq $spki -or $spki.Length -eq 0) {
        throw (New-ReportSignerError -ErrorId 'ReportSignatureInvalid' -Reason 'public-key' -Message 'The key service returned no public key.')
    }
    $responseId = Get-ReportMember -InputObject $Response -Name 'kid'
    $keyId = Get-ReportMember -InputObject $keyJson -Name 'kid'
    $id = if ($responseId -is [string]) { $responseId } elseif ($keyId -is [string]) { $keyId } else { $Key.Id }
    if (-not [string]::Equals(([string]$id).TrimEnd('/'), ([string]$Key.Id).TrimEnd('/'), [System.StringComparison]::OrdinalIgnoreCase)) {
        throw (New-ReportSignerError -ErrorId 'ReportSignatureInvalid' -Reason 'key-version' -Message 'The key service returned public key material for another key version.')
    }
    [pscustomobject][ordered]@{
        Id               = $id
        Version          = $Key.KeyVersion
        Spki             = [byte[]]$spki
        PublicKey        = [Convert]::ToBase64String([byte[]]$spki)
        ThumbprintSha256 = [Convert]::ToHexString([System.Security.Cryptography.SHA256]::HashData([byte[]]$spki)).ToLowerInvariant()
    }
}

function Test-ReportSignatureFormat {
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [Parameter(Mandatory)][AllowEmptyCollection()][byte[]]$Digest,
        [Parameter(Mandatory)][AllowEmptyCollection()][byte[]]$Signature,
        [Parameter(Mandatory)][AllowEmptyCollection()][byte[]]$Spki
    )

    if ($Signature.Length -ne 64 -or $Spki.Length -eq 0) { return $false }
    $verifier = [System.Security.Cryptography.ECDsa]::Create()
    try {
        $read = 0
        $verifier.ImportSubjectPublicKeyInfo($Spki, [ref]$read)
        $verifier.VerifyHash($Digest, $Signature, $script:SignatureFormat)
    }
    catch { $false }
    finally { $verifier.Dispose() }
}

function Write-ReportSignatureSidecar {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'The public caller already guards this private atomic sidecar write.')]
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)][string]$BundleDir,
        [Parameter(Mandatory)][System.Collections.Specialized.OrderedDictionary]$Sidecar
    )

    Assert-EvidenceContent -InputObject $Sidecar -Name 'seal/signature.json'
    $bytes = ConvertTo-CanonicalJson -InputObject $Sidecar -AsBytes
    $target = Get-EvidencePath -Name SignatureFile -BaseDirectory $BundleDir
    $sealDir = [System.IO.Path]::GetDirectoryName($target)
    [void][System.IO.Directory]::CreateDirectory($sealDir)
    $temporary = $target + '.' + [guid]::NewGuid().ToString('N') + '.tmp'
    try {
        [System.IO.File]::WriteAllBytes($temporary, $bytes)
        [System.IO.File]::Move($temporary, $target, $false)
    }
    catch {
        throw (New-ReportSignerError -ErrorId 'ReportSignatureWriteFailed' -Reason 'sidecar-write' -Message 'The detached signature sidecar could not be written.' -Inner $_.Exception)
    }
    finally { if ([System.IO.File]::Exists($temporary)) { [System.IO.File]::Delete($temporary) } }
    $target
}

function New-ReportSignatureRecord {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'It assembles one sidecar record in memory.')]
    [CmdletBinding()]
    [OutputType([System.Collections.Specialized.OrderedDictionary])]
    param(
        [Parameter(Mandatory)][pscustomobject]$Subject,
        [Parameter(Mandatory)][ValidateSet('keyvault', 'cosign', IgnoreCase = $false)][string]$Provider,
        [Parameter(Mandatory)][AllowEmptyCollection()][byte[]]$Signature,
        [Parameter(Mandatory)][pscustomobject]$PublicKey,
        [Parameter(Mandatory)][datetime]$SignedAt
    )

    [ordered]@{
        schema           = $script:SignatureSchema
        provider         = $Provider
        subject          = [ordered]@{
            path   = 'bundle.json'
            sha256 = $Subject.Sha256
            bytes  = $Subject.Bytes
        }
        signedAt         = ConvertTo-ReportInstant -Value $SignedAt
        exportVerifiedAt = $Subject.ExportVerifiedAt
        algorithm        = 'ES256'
        digestAlgorithm  = 'SHA-256'
        signature        = [Convert]::ToBase64String($Signature)
        key              = [ordered]@{
            id               = $PublicKey.Id
            version          = $PublicKey.Version
            publicKey        = $PublicKey.PublicKey
            thumbprintSha256 = $PublicKey.ThumbprintSha256
        }
    }
}

function New-ReportSignature {
    <#
    .SYNOPSIS
        Signs the SHA-256 of bundle.json with one version of an Azure Key Vault EC P-256 key.
    .PARAMETER BundleDir
        The evidence bundle directory.
    .PARAMETER KeyReference
        A vault URI or vault name, key name and immutable key version. A stage context may be carried as Context.
    #>
    [CmdletBinding(SupportsShouldProcess, PositionalBinding = $false)]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][ValidateNotNullOrEmpty()][string]$BundleDir,
        [Parameter(Mandatory)][ValidateNotNull()][object]$KeyReference
    )

    $subject = Get-ReportBundleSubject -BundleDir $BundleDir
    $signaturePath = Get-EvidencePath -Name SignatureFile -BaseDirectory $subject.BundleDir
    if ([System.IO.File]::Exists($signaturePath)) {
        $existing = Test-ReportSignature -BundleDir $subject.BundleDir
        if ($existing.State -cin @('valid', 'valid-unpinned')) {
            return [pscustomobject]@{ signaturePath = $signaturePath; provider = 'keyvault'; state = $existing.State }
        }
        throw (New-ReportSignerError -ErrorId 'ReportSignatureWriteFailed' -Reason 'sidecar-exists' -Message 'The bundle already has a signature sidecar that cannot be reused.')
    }
    $key = Resolve-ReportKeyReference -KeyReference $KeyReference
    if (-not $PSCmdlet.ShouldProcess($signaturePath, 'Write a detached ES256 signature')) { return }
    $keyResponse = Get-ReportKeyResponse -Key $key
    $publicKey = Get-ReportPublicKey -Response $keyResponse -Key $key
    $digest = [Convert]::FromHexString($subject.Sha256)
    $signResponse = Invoke-ScanAzRest -Context $key.Context -Method 'POST' -Uri ($key.Id + '/sign?api-version=' + $script:KeyVaultSignApiVersion) -Resource $script:KeyVaultResource -Body ([ordered]@{
            alg   = 'ES256'
            value = ConvertTo-ReportBase64Url -Bytes $digest
        })
    $value = [string](Get-ReportMember -InputObject $signResponse -Name 'value')
    if ($value.Length -eq 0) {
        throw (New-ReportSignerError -ErrorId 'ReportSignatureInvalid' -Reason 'signature-missing' -Message 'The key service returned no signature.')
    }
    $signature = ConvertFrom-ReportBase64Url -Text $value
    if (-not (Test-ReportSignatureFormat -Digest $digest -Signature $signature -Spki $publicKey.Spki)) {
        throw (New-ReportSignerError -ErrorId 'ReportSignatureInvalid' -Reason 'signature' -Message 'The key service signature does not verify with the returned public key.')
    }
    $sidecar = New-ReportSignatureRecord -Subject $subject -Provider 'keyvault' -Signature $signature -PublicKey $publicKey -SignedAt (Get-ReportSignerNow)
    $written = Write-ReportSignatureSidecar -BundleDir $subject.BundleDir -Sidecar $sidecar
    [pscustomobject][ordered]@{
        signaturePath   = $written
        subjectSha256   = $subject.Sha256
        thumbprintSha256 = $publicKey.ThumbprintSha256
        provider        = 'keyvault'
    }
}

function Test-ReportSidecarSchema {
    [CmdletBinding()]
    [OutputType([bool])]
    param([Parameter(Mandatory)][string]$Json)

    try {
        $schema = ConvertFrom-Json -InputObject ([System.IO.File]::ReadAllText($script:EvidenceSchemaPath, [System.Text.UTF8Encoding]::new($false, $true))) -AsHashtable
        $wrapper = [ordered]@{
            '$schema' = $schema['$schema']
            '$id' = 'https://example.invalid/report-signature.schema.json'
            '$defs' = $schema['$defs']
            '$ref' = '#/$defs/signatureSidecar'
        }
        [bool](Test-Json -Json $Json -Schema (ConvertTo-Json -InputObject $wrapper -Depth 100 -Compress) -ErrorAction SilentlyContinue)
    }
    catch { $false }
}

function Test-ReportSignature {
    <#
    .SYNOPSIS
        Verifies a detached evidence signature offline, with no network call.
    .PARAMETER BundleDir
        The evidence bundle directory.
    .PARAMETER PinnedThumbprint
        An optional SHA-256 thumbprint of the DER SPKI. Matching is case-insensitive.
    #>
    [CmdletBinding(PositionalBinding = $false)]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][ValidateNotNullOrEmpty()][string]$BundleDir,
        [ValidateNotNullOrEmpty()][string]$PinnedThumbprint
    )

    $sidecarPath = Get-EvidencePath -Name SignatureFile -BaseDirectory $BundleDir
    if (-not [System.IO.File]::Exists($sidecarPath)) {
        return [pscustomobject]@{ State = 'none'; Detail = 'no-sidecar' }
    }
    try {
        $subject = Get-ReportBundleSubject -BundleDir $BundleDir
        $sidecarText = [System.IO.File]::ReadAllText($sidecarPath, [System.Text.UTF8Encoding]::new($false, $true))
        if (-not (Test-ReportSidecarSchema -Json $sidecarText)) {
            return [pscustomobject]@{ State = 'invalid'; Detail = 'schema' }
        }
        $sidecar = Read-EvidenceJson -Json $sidecarText
        if (([string](Get-ReportMember -InputObject $sidecar -Name 'schema')) -cne $script:SignatureSchema) {
            return [pscustomobject]@{ State = 'invalid'; Detail = 'schema' }
        }
        $signatureSubject = Get-ReportMember -InputObject $sidecar -Name 'subject'
        if (([string](Get-ReportMember -InputObject $signatureSubject -Name 'path')) -cne 'bundle.json' -or
            ([string](Get-ReportMember -InputObject $signatureSubject -Name 'sha256')) -cne $subject.Sha256 -or
            ([long](Get-ReportMember -InputObject $signatureSubject -Name 'bytes')) -ne $subject.Bytes) {
            return [pscustomobject]@{ State = 'invalid'; Detail = 'subject' }
        }
        if (([string](Get-ReportMember -InputObject $sidecar -Name 'exportVerifiedAt')) -cne $subject.ExportVerifiedAt) {
            return [pscustomobject]@{ State = 'invalid'; Detail = 'export-time' }
        }

        $provider = [string](Get-ReportMember -InputObject $sidecar -Name 'provider')
        if ($provider -ceq 'sigstore') {
            $attestation = Get-ReportMember -InputObject $sidecar -Name 'attestation'
            if ($null -eq $attestation) {
                return [pscustomobject]@{ State = 'invalid'; Detail = 'attestation' }
            }
            $path = [string](Get-ReportMember -InputObject $attestation -Name 'path')
            $expectedPath = [string](Get-EvidencePath -Name AttestationFile)
            if ($path -cne $expectedPath) {
                return [pscustomobject]@{ State = 'invalid'; Detail = 'attestation-path' }
            }
            $attestationPath = Get-EvidencePath -Name AttestationFile -BaseDirectory $subject.BundleDir
            if (-not [System.IO.File]::Exists($attestationPath)) {
                return [pscustomobject]@{ State = 'invalid'; Detail = 'attestation-missing' }
            }
            $attestationLength = [System.IO.FileInfo]::new($attestationPath).Length
            if ($attestationLength -eq 0 -or $attestationLength -gt 1048576) {
                return [pscustomobject]@{ State = 'invalid'; Detail = 'attestation-size' }
            }
            $attestationBytes = [System.IO.File]::ReadAllBytes($attestationPath)
            try { Assert-EvidenceContent -Bytes $attestationBytes -Name $path }
            catch { return [pscustomobject]@{ State = 'invalid'; Detail = 'attestation-content' } }
            $recordedBytes = [long](Get-ReportMember -InputObject $attestation -Name 'bytes')
            $recordedHash = [string](Get-ReportMember -InputObject $attestation -Name 'sha256')
            $actualHash = Get-EvidenceHash -Bytes $attestationBytes
            if ($recordedBytes -ne $attestationBytes.Length -or $recordedHash -cne $actualHash) {
                return [pscustomobject]@{ State = 'invalid'; Detail = 'attestation-hash' }
            }
            $hasSignature = Test-ReportMember -InputObject $sidecar -Name 'signature'
            $hasKey = Test-ReportMember -InputObject $sidecar -Name 'key'
            if ($hasSignature -or $hasKey) {
                return [pscustomobject]@{ State = 'invalid'; Detail = 'sigstore-shape' }
            }
            return [pscustomobject]@{ State = 'external-unverified'; Detail = 'customer-attestation' }
        }
        if ($provider -cnotin @('keyvault', 'cosign')) {
            return [pscustomobject]@{ State = 'invalid'; Detail = 'provider' }
        }
        if (([string](Get-ReportMember -InputObject $sidecar -Name 'algorithm')) -cne 'ES256' -or
            ([string](Get-ReportMember -InputObject $sidecar -Name 'digestAlgorithm')) -cne 'SHA-256') {
            return [pscustomobject]@{ State = 'invalid'; Detail = 'algorithm' }
        }
        $signatureText = [string](Get-ReportMember -InputObject $sidecar -Name 'signature')
        $key = Get-ReportMember -InputObject $sidecar -Name 'key'
        $keyId = [string](Get-ReportMember -InputObject $key -Name 'id')
        $keyVersion = [string](Get-ReportMember -InputObject $key -Name 'version')
        $keyUri = $null
        try { $keyUri = [uri]$keyId }
        catch { $keyUri = $null }
        if ($null -eq $keyUri -or -not $keyUri.IsAbsoluteUri -or $keyUri.Scheme -cne 'https' -or
            $keyVersion.Length -eq 0 -or -not $keyUri.AbsolutePath.TrimEnd('/').EndsWith('/' + $keyVersion, [System.StringComparison]::Ordinal)) {
            return [pscustomobject]@{ State = 'invalid'; Detail = 'key-reference' }
        }
        $publicKeyText = [string](Get-ReportMember -InputObject $key -Name 'publicKey')
        $thumbprint = [string](Get-ReportMember -InputObject $key -Name 'thumbprintSha256')
        $signature = ConvertFrom-ReportSignatureBase64 -Text $signatureText
        $spki = [Convert]::FromBase64String($publicKeyText)
        $computedThumbprint = [Convert]::ToHexString([System.Security.Cryptography.SHA256]::HashData($spki)).ToLowerInvariant()
        if (-not $script:ThumbprintPattern.IsMatch($thumbprint) -or $computedThumbprint -cne $thumbprint) {
            return [pscustomobject]@{ State = 'invalid'; Detail = 'thumbprint' }
        }
        if ($PSBoundParameters.ContainsKey('PinnedThumbprint') -and
            -not [string]::Equals($PinnedThumbprint, $thumbprint, [System.StringComparison]::OrdinalIgnoreCase)) {
            return [pscustomobject]@{ State = 'invalid'; Detail = 'pin' }
        }
        if (-not (Test-ReportSignatureFormat -Digest ([Convert]::FromHexString($subject.Sha256)) -Signature $signature -Spki $spki)) {
            return [pscustomobject]@{ State = 'invalid'; Detail = 'signature' }
        }
        $state = if ($PSBoundParameters.ContainsKey('PinnedThumbprint')) { 'valid' } else { 'valid-unpinned' }
        [pscustomobject]@{ State = $state; Detail = 'verified' }
    }
    catch {
        $errorId = [string]$_.FullyQualifiedErrorId
        $safeId = if ($errorId -cmatch '\A[A-Za-z0-9_.-]{1,80}\z') { $errorId.ToLowerInvariant() } else { 'error' }
        $reason = [string]$_.Exception.Data['Reason']
        $safeReason = if ($reason -cmatch '\A[a-z0-9-]{1,40}\z') { $reason } else { 'unknown' }
        $errorType = $_.Exception.GetType().Name.ToLowerInvariant()
        $line = [int]$_.InvocationInfo.ScriptLineNumber
        [pscustomobject]@{ State = 'invalid'; Detail = "verifier-$safeId-$safeReason-$errorType-line-$line" }
    }
}

function New-SigstoreSignature {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'It writes the detached Sigstore signature only when the public caller has accepted the operation.')]
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([Parameter(Mandatory)][string]$BundleDir)

    $subject = Get-ReportBundleSubject -BundleDir $BundleDir
    $attestationPath = Get-EvidencePath -Name AttestationFile -BaseDirectory $subject.BundleDir
    if (-not [System.IO.File]::Exists($attestationPath)) {
        throw (New-ReportSignerError -ErrorId 'ReportSignerConfiguration' -Reason 'customer-config' -Message 'The customer Sigstore attestation file is absent.')
    }
    if ([System.IO.FileInfo]::new($attestationPath).Length -gt 1048576) {
        throw (New-ReportSignerError -ErrorId 'ReportSignerConfiguration' -Reason 'customer-config' -Message 'The customer Sigstore attestation is larger than 1 MiB.')
    }
    $attestationBytes = [System.IO.File]::ReadAllBytes($attestationPath)
    Assert-EvidenceContent -Bytes $attestationBytes -Name (Get-EvidencePath -Name AttestationFile)
    $sidecar = [ordered]@{
        schema           = $script:SignatureSchema
        provider         = 'sigstore'
        subject          = [ordered]@{
            path   = 'bundle.json'
            sha256 = $subject.Sha256
            bytes  = $subject.Bytes
        }
        signedAt         = ConvertTo-ReportInstant -Value (Get-ReportSignerNow)
        exportVerifiedAt = $subject.ExportVerifiedAt
        attestation      = [ordered]@{
            path   = Get-EvidencePath -Name AttestationFile
            sha256 = Get-EvidenceHash -Bytes $attestationBytes
            bytes  = [long]$attestationBytes.Length
        }
    }
    $written = Write-ReportSignatureSidecar -BundleDir $subject.BundleDir -Sidecar $sidecar
    [pscustomobject]@{ signaturePath = $written; subjectSha256 = $subject.Sha256; provider = 'sigstore' }
}

function ConvertTo-CosignInvocation {
    <#
    .SYNOPSIS
        Builds the partial invocation for the optional cosign tool-gateway adapter.
    #>
    [CmdletBinding(PositionalBinding = $false)]
    [OutputType([System.Collections.Specialized.OrderedDictionary])]
    param(
        [Parameter(Mandatory)][ValidateNotNullOrEmpty()][string]$BundleDir,
        [Parameter(Mandatory)][ValidateNotNull()][object]$KeyReference,
        [Parameter(Mandatory)][Alias('CosignVersion')][ValidateNotNullOrEmpty()][string]$Version
    )

    $null = $PSCmdlet.GetUnresolvedProviderPathFromPSPath($BundleDir)
    $key = Resolve-ReportKeyReference -KeyReference $KeyReference
    [ordered]@{
        tool       = 'cosign'
        version    = $Version
        invocation = [ordered]@{
            command = [string[]]@(
                'sign-blob'
                '--key'
                ('azurekms://' + $key.VaultName + '/' + $key.KeyName)
                '--bundle'
                'seal/cosign.bundle.json'
                '--yes'
                'bundle.json'
            )
        }
    }
}

function ConvertFrom-ReportDerSignature {
    [CmdletBinding()]
    [OutputType([byte[]])]
    param([Parameter(Mandatory)][AllowEmptyCollection()][byte[]]$Bytes)

    if ($Bytes.Length -eq 64) { return , ([byte[]]$Bytes.Clone()) }
    try {
        $offset = 0
        if ($Bytes[$offset] -ne 0x30) { throw [System.FormatException]::new() }
        $offset++
        $length = [int]$Bytes[$offset]
        $offset++
        if (($length -band 0x80) -ne 0) {
            $count = $length -band 0x7F
            if ($count -lt 1 -or $count -gt 2 -or $offset + $count -gt $Bytes.Length) { throw [System.FormatException]::new() }
            $length = 0
            for ($index = 0; $index -lt $count; $index++) { $length = ($length -shl 8) -bor $Bytes[$offset]; $offset++ }
        }
        if ($offset + $length -ne $Bytes.Length -or $Bytes[$offset] -ne 0x02) { throw [System.FormatException]::new() }
        $offset++
        $rLength = [int]$Bytes[$offset]
        $offset++
        if ($offset + $rLength + 2 -gt $Bytes.Length) { throw [System.FormatException]::new() }
        $r = [byte[]]$Bytes[$offset..($offset + $rLength - 1)]
        $offset += $rLength
        if ($Bytes[$offset] -ne 0x02) { throw [System.FormatException]::new() }
        $offset++
        $sLength = [int]$Bytes[$offset]
        $offset++
        if ($offset + $sLength -ne $Bytes.Length) { throw [System.FormatException]::new() }
        $s = [byte[]]$Bytes[$offset..($offset + $sLength - 1)]
        while ($r.Length -gt 1 -and $r[0] -eq 0) { $r = [byte[]]$r[1..($r.Length - 1)] }
        while ($s.Length -gt 1 -and $s[0] -eq 0) { $s = [byte[]]$s[1..($s.Length - 1)] }
        if ($r.Length -gt 32 -or $s.Length -gt 32) { throw [System.FormatException]::new() }
        $raw = [byte[]]::new(64)
        [array]::Copy($r, 0, $raw, 32 - $r.Length, $r.Length)
        [array]::Copy($s, 0, $raw, 64 - $s.Length, $s.Length)
        , $raw
    }
    catch { throw (New-ReportSignerError -ErrorId 'ReportSignatureInvalid' -Reason 'der-signature' -Message 'The cosign signature is not an ES256 signature.' -Inner $_.Exception) }
}

function Get-CosignSignature {
    [CmdletBinding()]
    [OutputType([byte[]])]
    param([Parameter(Mandatory)][object]$Bundle)

    $messageSignature = Get-ReportMember -InputObject $Bundle -Name 'messageSignature'
    $text = Get-ReportMember -InputObject $messageSignature -Name 'signature'
    if ($text -isnot [string]) {
        $content = Get-ReportMember -InputObject $Bundle -Name 'content'
        $messageSignature = Get-ReportMember -InputObject $content -Name 'messageSignature'
        $text = Get-ReportMember -InputObject $messageSignature -Name 'signature'
    }
    if ($text -isnot [string]) {
        $envelope = Get-ReportMember -InputObject $Bundle -Name 'dsseEnvelope'
        $signatures = @(Get-ReportMember -InputObject $envelope -Name 'signatures')
        if ($signatures.Count -gt 0) { $text = [string](Get-ReportMember -InputObject $signatures[0] -Name 'sig') }
    }
    if ([string]::IsNullOrEmpty([string]$text)) {
        throw (New-ReportSignerError -ErrorId 'ReportSignatureInvalid' -Reason 'cosign-bundle' -Message 'The cosign bundle does not hold one signature.')
    }
    $encoded = ConvertFrom-ReportSignatureBase64 -Text $text
    ConvertFrom-ReportDerSignature -Bytes $encoded
}

function Invoke-CosignReportSignature {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'The public adapter delegates a state-changing operation to the one tool gateway.')]
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][string]$BundleDir,
        [Parameter(Mandatory)][object]$KeyReference,
        [Parameter(Mandatory)][string]$Version
    )

    $commands = @(Get-Command -Name Invoke-OssTool -CommandType Function, Cmdlet -ErrorAction SilentlyContinue)
    if ($commands.Count -eq 0) {
        throw (New-ReportSignerError -ErrorId 'ReportSignerToolGateway' -Reason 'tool-gateway' -Message 'The optional cosign tool gateway is not available.')
    }
    $subject = Get-ReportBundleSubject -BundleDir $BundleDir
    $key = Resolve-ReportKeyReference -KeyReference $KeyReference
    $keyResponse = Get-ReportKeyResponse -Key $key
    $publicKey = Get-ReportPublicKey -Response $keyResponse -Key $key
    $invocation = ConvertTo-CosignInvocation -BundleDir $subject.BundleDir -KeyReference $key -Version $Version
    $answer = Invoke-OssTool -Invocation $invocation
    if (([string](Get-ReportMember -InputObject $answer -Name 'state')) -cne 'succeeded') {
        throw (New-ReportSignerError -ErrorId 'ReportSignerToolGateway' -Reason 'engine-error' -Message 'The cosign tool gateway did not complete the signature.')
    }
    $cosignPath = [System.IO.Path]::Combine($subject.BundleDir, 'seal', 'cosign.bundle.json')
    if (-not [System.IO.File]::Exists($cosignPath)) {
        throw (New-ReportSignerError -ErrorId 'ReportSignatureInvalid' -Reason 'cosign-bundle' -Message 'The cosign gateway produced no cosign bundle.')
    }
    $cosign = Read-EvidenceJson -Path $cosignPath
    $signature = Get-CosignSignature -Bundle $cosign
    $digest = [Convert]::FromHexString($subject.Sha256)
    if (-not (Test-ReportSignatureFormat -Digest $digest -Signature $signature -Spki $publicKey.Spki)) {
        throw (New-ReportSignerError -ErrorId 'ReportSignatureInvalid' -Reason 'signature' -Message 'The cosign signature does not verify with the Key Vault public key.')
    }
    $sidecar = New-ReportSignatureRecord -Subject $subject -Provider 'cosign' -Signature $signature -PublicKey $publicKey -SignedAt (Get-ReportSignerNow)
    $written = Write-ReportSignatureSidecar -BundleDir $subject.BundleDir -Sidecar $sidecar
    [pscustomobject]@{ signaturePath = $written; subjectSha256 = $subject.Sha256; provider = 'cosign' }
}

function Get-ReportSigningMode {
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][pscustomobject]$Context)

    $manifest = Get-ReportMember -InputObject $Context -Name 'Manifest'
    $spec = Get-ReportMember -InputObject $manifest -Name 'spec'
    $evidence = Get-ReportMember -InputObject $spec -Name 'evidence'
    $signing = Get-ReportMember -InputObject $evidence -Name 'signing'
    if ($null -eq $signing -or ([string]$signing).Length -eq 0) { return 'none' }
    [string]$signing
}

function New-ReportModuleResult {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'It builds one stage-module result in memory.')]
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][datetime]$Started,
        [Parameter(Mandatory)][ValidateSet('complete', 'unavailable', 'not-applicable', IgnoreCase = $false)][string]$State,
        [string]$Reason,
        [string]$ArtifactPath
    )

    $completed = Get-ReportSignerNow
    if ($completed -lt $Started) { $completed = $Started }
    $argument = @{
        Stage         = $script:ModuleStage
        ModuleId      = $script:ModuleId
        ModuleVersion = $script:ModuleVersion
        ModuleClass   = $script:ModuleClass
        Maturity      = $script:ModuleMaturity
        StartedAt     = $Started
        CompletedAt   = $completed
        CoverageState = $State
    }
    if ($State -ceq 'complete') {
        $argument['Scope'] = @{ unit = 'signature'; total = 1; inspected = 1; skipped = 0; timedOut = 0; failed = 0 }
        if (-not [string]::IsNullOrEmpty($ArtifactPath)) { $argument['ArtifactPath'] = $ArtifactPath }
    }
    elseif (-not [string]::IsNullOrEmpty($Reason)) { $argument['Reason'] = $Reason }
    New-StageModuleResult @argument
}

function Get-ReportFailureReason {
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][System.Management.Automation.ErrorRecord]$ErrorRecord)

    $id = [string]$ErrorRecord.FullyQualifiedErrorId
    $dataReason = [string]$ErrorRecord.Exception.Data['Reason']
    $statusProperty = $ErrorRecord.Exception.PSObject.Properties['StatusCode']
    $statusCode = if ($null -ne $statusProperty) { $statusProperty.Value } else { $ErrorRecord.Exception.Data['StatusCode'] }
    $innerStatusProperty = if ($null -ne $ErrorRecord.Exception.InnerException) { $ErrorRecord.Exception.InnerException.PSObject.Properties['StatusCode'] } else { $null }
    $innerStatus = if ($null -ne $innerStatusProperty) { $innerStatusProperty.Value } elseif ($null -ne $ErrorRecord.Exception.InnerException) { $ErrorRecord.Exception.InnerException.Data['StatusCode'] } else { $null }
    if ([int]$statusCode -eq 403 -or [int]$innerStatus -eq 403) { return 'rbac' }
    if ($ErrorRecord.Exception -is [System.TimeoutException] -or
        $null -ne $ErrorRecord.Exception.InnerException -and $ErrorRecord.Exception.InnerException -is [System.TimeoutException] -or
        $dataReason -in @('timeout', 'timed-out') -or $id -cmatch 'Timeout') { return 'timeout' }
    if ($id -ceq 'ReportSignatureExportMissing' -or $dataReason -ceq 'export-missing') { return 'export-missing' }
    if ($dataReason -ceq 'tool-gateway') { return 'tool-gateway' }
    if ($id -in @('ReportSignerConfiguration', 'ReportSignerToolGateway') -and $dataReason -ceq 'customer-config') { return 'customer-config' }
    if ($id -ceq 'ReportSignerConfiguration') { return 'customer-config' }
    'engine-error'
}

function Invoke-ReportSigner {
    <#
    .SYNOPSIS
        Runs the report-signer stage module logic and returns one stage-module result.
    #>
    [CmdletBinding(SupportsShouldProcess, PositionalBinding = $false)]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][ValidateNotNull()][pscustomobject]$Context,
        [hashtable]$Options = @{},
        [switch]$Preflight
    )

    $started = Get-ReportSignerNow
    $mode = Get-ReportSigningMode -Context $Context
    if ($Preflight) {
        $ok = $mode -cin @('none', 'cosign-keyvault', 'sigstore')
        $row = [ordered]@{
            id      = 'customer-config'
            ok      = $ok
            kind    = 'customer-config'
            message = if ($ok) { 'The report signing mode is configured.' } else { 'The report signing mode is not supported.' }
        }
        if (-not $ok) { $row['remediation'] = 'Set spec.evidence.signing to none, cosign-keyvault or sigstore.' }
        return [pscustomobject]$row
    }
    if ($mode -ceq 'none') { return (New-ReportModuleResult -Started $started -State 'not-applicable' -Reason 'customer-config') }
    if ($mode -cnotin @('cosign-keyvault', 'sigstore')) {
        return (New-ReportModuleResult -Started $started -State 'unavailable' -Reason 'customer-config')
    }

    $artifactsDir = [string](Get-ReportMember -InputObject $Context -Name 'ArtifactsDir')
    if ([string]::IsNullOrEmpty($artifactsDir) -or -not [System.IO.Directory]::Exists($artifactsDir)) {
        return (New-ReportModuleResult -Started $started -State 'unavailable' -Reason 'customer-config')
    }
    $bundleDir = Get-EvidencePath -Name BundleDirectory -BaseDirectory $artifactsDir
    $allowedOptions = [System.Collections.Generic.HashSet[string]]::new([string[]]@('key', 'engine', 'pinnedThumbprint'), [System.StringComparer]::Ordinal)
    foreach ($name in @($Options.Keys)) {
        if ($name -isnot [string] -or -not $allowedOptions.Contains([string]$name)) {
            return (New-ReportModuleResult -Started $started -State 'unavailable' -Reason 'customer-config')
        }
    }

    try {
        if ($mode -ceq 'sigstore') {
            $null = Get-ReportBundleSubject -BundleDir $bundleDir
            $written = New-SigstoreSignature -BundleDir $bundleDir
            $artifactPath = (Get-EvidencePath -Name BundleDirectory) + '/' + (Get-EvidencePath -Name SignatureFile)
            return (New-ReportModuleResult -Started $started -State 'complete' -ArtifactPath $artifactPath)
        }

        $keyOption = Get-ReportMember -InputObject $Options -Name 'key'
        if ($null -eq $keyOption) { return (New-ReportModuleResult -Started $started -State 'unavailable' -Reason 'customer-config') }
        $engine = Get-ReportMember -InputObject $Options -Name 'engine'
        if ($null -eq $engine -or ([string]$engine).Length -eq 0) { $engine = 'native' }
        if ($engine -isnot [string] -or $engine -cnotin @('native', 'cosign')) {
            return (New-ReportModuleResult -Started $started -State 'unavailable' -Reason 'customer-config')
        }
        $keyReference = [ordered]@{}
        foreach ($name in @('vaultUri', 'vaultName', 'keyName', 'keyVersion', 'version', 'id')) {
            if (Test-ReportMember -InputObject $keyOption -Name $name) { $keyReference[$name] = Get-ReportMember -InputObject $keyOption -Name $name }
        }
        $keyReference['Context'] = $Context
        if ($engine -ceq 'native') {
            $written = New-ReportSignature -BundleDir $bundleDir -KeyReference $keyReference -WhatIf:$WhatIfPreference
            if ($null -eq $written) { return (New-ReportModuleResult -Started $started -State 'not-applicable' -Reason 'whatif') }
        }
        else {
            $gateway = @(Get-Command -Name Invoke-OssTool -CommandType Function, Cmdlet -ErrorAction SilentlyContinue)
            if ($gateway.Count -eq 0) {
                return (New-ReportModuleResult -Started $started -State 'unavailable' -Reason 'tool-gateway')
            }
            $written = Invoke-CosignReportSignature -BundleDir $bundleDir -KeyReference $keyReference -Version '3.0.6'
        }
        $pin = Get-ReportMember -InputObject $Options -Name 'pinnedThumbprint'
        $verification = if ($pin -is [string] -and $pin.Length -gt 0) { Test-ReportSignature -BundleDir $bundleDir -PinnedThumbprint $pin } else { Test-ReportSignature -BundleDir $bundleDir }
        if ($verification.State -cnotin @('valid', 'valid-unpinned')) {
            return (New-ReportModuleResult -Started $started -State 'unavailable' -Reason 'customer-config')
        }
        $artifactPath = (Get-EvidencePath -Name BundleDirectory) + '/' + (Get-EvidencePath -Name SignatureFile)
        New-ReportModuleResult -Started $started -State 'complete' -ArtifactPath $artifactPath
    }
    catch {
        New-ReportModuleResult -Started $started -State 'unavailable' -Reason (Get-ReportFailureReason -ErrorRecord $_)
    }
}

Export-ModuleMember -Function New-ReportSignature, Test-ReportSignature, ConvertTo-CosignInvocation, Invoke-ReportSigner
