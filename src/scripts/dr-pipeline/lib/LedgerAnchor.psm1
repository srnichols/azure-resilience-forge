#Requires -Version 7.4

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

Import-Module (Join-Path $PSScriptRoot 'EvidenceCommon.psm1')

$script:LedgerApiVersion = '2026-02-23'
$script:LedgerTokenAudience = 'https://confidential-ledger.azure.com'
$script:IdentityServiceHost = 'https://identity.confidential-ledger.core.azure.com'
$script:DefaultHttpTimeoutSeconds = 30
$script:DefaultCommitTimeoutSeconds = 60
$script:DefaultReceiptTimeoutSeconds = 90
$script:DefaultSettleSeconds = 120
$script:DefaultAnchorTimeoutSeconds = 120
$script:MaximumLedgerContentBytes = 8192
$script:MaximumCollectionIdBytes = 256
$script:MaximumTagCount = 5
$script:MaximumTagLength = 63
$script:MaximumResultFirst = 50
$script:Utf8Strict = [System.Text.UTF8Encoding]::new($false, $true)
$script:TagRule = [regex]::new('\A[A-Za-z0-9_.~-]{1,63}\z', [System.Text.RegularExpressions.RegexOptions]::CultureInvariant)
$script:Hex32Rule = [regex]::new('\A[0-9A-Fa-f]{64}\z', [System.Text.RegularExpressions.RegexOptions]::CultureInvariant)
$script:TransactionIdRule = [regex]::new('\A[0-9]+\.[0-9]+\z', [System.Text.RegularExpressions.RegexOptions]::CultureInvariant)
$script:CommitEvidenceRule = [regex]::new('\Ace:[0-9]+\.[0-9]+:[0-9A-Fa-f]{64}\z', [System.Text.RegularExpressions.RegexOptions]::CultureInvariant)
$script:LedgerNameRule = [regex]::new('\A[A-Za-z0-9][A-Za-z0-9-]{1,30}[A-Za-z0-9]\z', [System.Text.RegularExpressions.RegexOptions]::CultureInvariant)

function New-LedgerError {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'It creates an error record in memory.')]
    [CmdletBinding()]
    [OutputType([System.Management.Automation.ErrorRecord])]
    param(
        [Parameter(Mandatory)][string]$ErrorId,
        [Parameter(Mandatory)][string]$Reason,
        [Parameter(Mandatory)][string]$Message,
        [System.Exception]$Inner,
        [int]$StatusCode
    )

    $exception = if ($PSBoundParameters.ContainsKey('Inner')) {
        [System.InvalidOperationException]::new($Message, $Inner)
    }
    else {
        [System.InvalidOperationException]::new($Message)
    }
    $exception.Data['Reason'] = $Reason
    if ($PSBoundParameters.ContainsKey('StatusCode')) { $exception.Data['StatusCode'] = $StatusCode }
    [System.Management.Automation.ErrorRecord]::new(
        $exception,
        $ErrorId,
        [System.Management.Automation.ErrorCategory]::InvalidData,
        $Reason)
}

function Get-LedgerMember {
    [CmdletBinding()]
    param(
        [AllowNull()][object]$InputObject,
        [Parameter(Mandatory)][string[]]$Name
    )

    if ($null -eq $InputObject) { return $null }
    if ($InputObject -is [System.Collections.IDictionary]) {
        foreach ($candidate in $Name) {
            foreach ($key in @($InputObject.Keys)) {
                if ($key -is [string] -and [string]::Equals([string]$key, $candidate, [System.StringComparison]::Ordinal)) {
                    return , $InputObject[$key]
                }
            }
        }
        return $null
    }
    foreach ($candidate in $Name) {
        $property = $InputObject.PSObject.Properties[$candidate]
        if ($null -ne $property) { return , $property.Value }
    }
    $null
}

function Test-LedgerMember {
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [AllowNull()][object]$InputObject,
        [Parameter(Mandatory)][string]$Name
    )

    if ($null -eq $InputObject) { return $false }
    if ($InputObject -is [System.Collections.IDictionary]) {
        foreach ($key in @($InputObject.Keys)) {
            if ($key -is [string] -and [string]::Equals([string]$key, $Name, [System.StringComparison]::Ordinal)) { return $true }
        }
        return $false
    }
    $null -ne $InputObject.PSObject.Properties[$Name]
}

function Test-LedgerTag {
    [CmdletBinding()]
    [OutputType([bool])]
    param([AllowNull()][object]$Tag)

    $Tag -is [string] -and $script:TagRule.IsMatch([string]$Tag)
}

function Get-LedgerAnchorTag {
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][string]$DrillId)

    $candidate = 'drill-' + $DrillId
    if (Test-LedgerTag -Tag $candidate) { return $candidate }
    $suffix = (Get-EvidenceHash -InputObject @{ incidentId = $DrillId }).Substring(0, 32)
    'drill-' + $suffix
}

function ConvertFrom-LedgerCertificatePem {
    [CmdletBinding()]
    [OutputType([System.Security.Cryptography.X509Certificates.X509Certificate2])]
    param([Parameter(Mandatory)][string]$Pem, [Parameter(Mandatory)][string]$Role)

    try { return [System.Security.Cryptography.X509Certificates.X509Certificate2]::CreateFromPem($Pem) }
    catch {
        throw (New-LedgerError -ErrorId 'LedgerCertificateInvalid' -Reason 'certificate-invalid' -Message "The $Role certificate is not a valid PEM certificate." -Inner $_.Exception)
    }
}

function Get-LedgerCertificateSignaturePart {
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([Parameter(Mandatory)][System.Security.Cryptography.X509Certificates.X509Certificate2]$Certificate)

    $reader = [System.Formats.Asn1.AsnReader]::new($Certificate.RawData, [System.Formats.Asn1.AsnEncodingRules]::DER)
    $certificateSequence = $reader.ReadSequence()
    $tbsCertificate = $certificateSequence.ReadEncodedValue().ToArray()
    $null = $certificateSequence.ReadSequence()
    $unusedBits = 0
    $signature = $certificateSequence.ReadBitString([ref]$unusedBits)
    if ($unusedBits -ne 0) { throw (New-LedgerError -ErrorId 'LedgerCertificateInvalid' -Reason 'certificate-signature-invalid' -Message 'The certificate signature has unused bits.') }
    $certificateSequence.ThrowIfNotEmpty()
    $reader.ThrowIfNotEmpty()
    $hashName = switch ($Certificate.SignatureAlgorithm.Value) {
        '1.2.840.10045.4.3.2' { [System.Security.Cryptography.HashAlgorithmName]::SHA256 }
        '1.2.840.10045.4.3.3' { [System.Security.Cryptography.HashAlgorithmName]::SHA384 }
        '1.2.840.10045.4.3.4' { [System.Security.Cryptography.HashAlgorithmName]::SHA512 }
        default { throw (New-LedgerError -ErrorId 'LedgerCertificateInvalid' -Reason 'certificate-signature-algorithm-invalid' -Message 'The certificate signature algorithm is not supported.') }
    }
    $hash = [System.Security.Cryptography.IncrementalHash]::CreateHash($hashName)
    try {
        $hash.AppendData($tbsCertificate)
        $digest = $hash.GetHashAndReset()
    }
    finally { $hash.Dispose() }
    [pscustomobject]@{ Digest = $digest; Signature = $signature }
}

function Test-LedgerCertificateEndorsement {
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [Parameter(Mandatory)][string]$NodeCertificatePem,
        [Parameter(Mandatory)][string]$ServiceCertificatePem,
        [AllowEmptyCollection()][string[]]$ServiceEndorsementPem = @()
    )

    $certificate = [System.Collections.Generic.List[System.Security.Cryptography.X509Certificates.X509Certificate2]]::new()
    try {
        $certificate.Add((ConvertFrom-LedgerCertificatePem -Pem $NodeCertificatePem -Role 'node'))
        foreach ($pem in $ServiceEndorsementPem) {
            $certificate.Add((ConvertFrom-LedgerCertificatePem -Pem $pem -Role 'service endorsement'))
        }
        $certificate.Add((ConvertFrom-LedgerCertificatePem -Pem $ServiceCertificatePem -Role 'service'))
        for ($index = 0; $index -lt ($certificate.Count - 1); $index++) {
            $part = Get-LedgerCertificateSignaturePart -Certificate $certificate[$index]
            $endorser = [System.Security.Cryptography.X509Certificates.ECDsaCertificateExtensions]::GetECDsaPublicKey($certificate[$index + 1])
            try {
                if ($null -eq $endorser -or -not $endorser.VerifyHash($part.Digest, $part.Signature, [System.Security.Cryptography.DSASignatureFormat]::Rfc3279DerSequence)) {
                    return $false
                }
            }
            finally { if ($null -ne $endorser) { $endorser.Dispose() } }
        }
        $true
    }
    catch { $false }
    finally { foreach ($item in $certificate) { $item.Dispose() } }
}

function Test-LedgerServerCertificate {
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [Parameter(Mandatory)][System.Security.Cryptography.X509Certificates.X509Certificate2]$Certificate,
        [Parameter(Mandatory)][string]$PinnedCertificatePem,
        [Parameter(Mandatory)][System.Net.Security.SslPolicyErrors]$Errors,
        [System.Security.Cryptography.X509Certificates.X509Chain]$PresentedChain
    )

    if (($Errors -band [System.Net.Security.SslPolicyErrors]::RemoteCertificateNameMismatch) -ne 0) { return $false }
    $pin = $null
    $candidate = $null
    $trustChain = $null
    try {
        $pin = ConvertFrom-LedgerCertificatePem -Pem $PinnedCertificatePem -Role 'pinned service'
        $trustChain = [System.Security.Cryptography.X509Certificates.X509Chain]::new()
        $trustChain.ChainPolicy.TrustMode = [System.Security.Cryptography.X509Certificates.X509ChainTrustMode]::CustomRootTrust
        [void]$trustChain.ChainPolicy.CustomTrustStore.Add($pin)
        $trustChain.ChainPolicy.RevocationMode = [System.Security.Cryptography.X509Certificates.X509RevocationMode]::NoCheck
        $trustChain.ChainPolicy.DisableCertificateDownloads = $true
        $trustChain.ChainPolicy.VerificationFlags =
            [System.Security.Cryptography.X509Certificates.X509VerificationFlags]::IgnoreNotTimeValid -bor
            [System.Security.Cryptography.X509Certificates.X509VerificationFlags]::IgnoreEndRevocationUnknown -bor
            [System.Security.Cryptography.X509Certificates.X509VerificationFlags]::IgnoreCertificateAuthorityRevocationUnknown
        if ($null -ne $PresentedChain) {
            foreach ($element in $PresentedChain.ChainElements) {
                if ($element.Certificate.Thumbprint -cne $Certificate.Thumbprint -and $element.Certificate.Thumbprint -cne $pin.Thumbprint) {
                    [void]$trustChain.ChainPolicy.ExtraStore.Add($element.Certificate)
                }
            }
        }
        $candidate = [System.Security.Cryptography.X509Certificates.X509Certificate2]::new($Certificate)
        $trustChain.Build($candidate) -and @(
            $trustChain.ChainElements | Where-Object { $_.Certificate.Thumbprint -ceq $pin.Thumbprint }
        ).Count -gt 0
    }
    catch { $false }
    finally {
        if ($null -ne $trustChain) { $trustChain.Dispose() }
        if ($null -ne $candidate) { $candidate.Dispose() }
        if ($null -ne $pin) { $pin.Dispose() }
    }
}

function Get-LedgerIdentityCertificate {
    <#
    .SYNOPSIS
        Reads the public network identity certificate of one Confidential Ledger.

    .DESCRIPTION
        -IdentityServiceUri is used unchanged when it already ends in /ledgerIdentity/<LedgerName>; otherwise that path is appended to the supplied identity-service base. Without an identity URI, the documented public identity-service host is used. The ledger data-plane host is never derived here and no token is sent. The return value is the PEM text.
    #>
    [CmdletBinding(PositionalBinding = $false)]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)][ValidateNotNullOrEmpty()][string]$LedgerName,
        [uri]$IdentityServiceUri
    )

    $escapedName = [uri]::EscapeDataString($LedgerName)
    $suffix = '/ledgerIdentity/' + $escapedName
    if ($PSBoundParameters.ContainsKey('IdentityServiceUri')) {
        $base = [uri]$IdentityServiceUri
        $absolutePath = $base.AbsolutePath.TrimEnd('/')
        $uri = if ($absolutePath.EndsWith($suffix, [System.StringComparison]::Ordinal)) { $base }
        else { [uri]($base.AbsoluteUri.TrimEnd('/') + $suffix) }
    }
    else { $uri = [uri]($script:IdentityServiceHost + $suffix) }

    $client = [System.Net.Http.HttpClient]::new()
    $response = $null
    try {
        $client.Timeout = [timespan]::FromSeconds($script:DefaultHttpTimeoutSeconds)
        $request = [System.Net.Http.HttpRequestMessage]::new([System.Net.Http.HttpMethod]::Get, $uri)
        try { $response = $client.Send($request, [System.Net.Http.HttpCompletionOption]::ResponseContentRead) }
        finally { $request.Dispose() }
        if ($null -eq $response -or [int]$response.StatusCode -lt 200 -or [int]$response.StatusCode -gt 299) {
            throw (New-LedgerError -ErrorId 'LedgerIdentityUnavailable' -Reason 'identity-unavailable' -Message 'The ledger identity service did not return a certificate.')
        }
        $stream = $response.Content.ReadAsStream()
        $reader = [System.IO.StreamReader]::new($stream, $script:Utf8Strict, $true, 1024, $false)
        try { $body = $reader.ReadToEnd() }
        finally { $reader.Dispose() }
        $document = Read-EvidenceJson -Json $body
        $pem = [string](Get-LedgerMember -InputObject $document -Name 'ledgerTlsCertificate')
        if ([string]::IsNullOrWhiteSpace($pem)) {
            throw (New-LedgerError -ErrorId 'LedgerIdentityUnavailable' -Reason 'identity-response-invalid' -Message 'The ledger identity service answer holds no certificate.')
        }
        $certificate = ConvertFrom-LedgerCertificatePem -Pem $pem -Role 'ledger service'
        $certificate.Dispose()
        $pem
    }
    catch {
        if ($_.FullyQualifiedErrorId -in @('LedgerIdentityUnavailable', 'LedgerCertificateInvalid')) { throw }
        throw (New-LedgerError -ErrorId 'LedgerIdentityUnavailable' -Reason 'identity-request-failed' -Message 'The ledger identity certificate could not be read.' -Inner $_.Exception)
    }
    finally {
        if ($null -ne $response) { $response.Dispose() }
        $client.Dispose()
    }
}

function New-LedgerHttpClient {
    <#
    .SYNOPSIS
        Creates the one pinned-TLS HttpClient for an ARM-provided ledger endpoint.

    .DESCRIPTION
        -LedgerUri becomes the client's BaseAddress unchanged. The TLS callback accepts only a chain whose root is the supplied service identity certificate. Redirects are disabled, the client carries no token, and the caller disposes it.
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'It creates and returns an in-memory client; it performs no service write.')]
    [CmdletBinding(PositionalBinding = $false)]
    [OutputType([System.Net.Http.HttpClient])]
    param(
        [Parameter(Mandatory)][uri]$LedgerUri,
        [Parameter(Mandatory)][ValidateNotNullOrEmpty()][string]$IdentityCertificatePem,
        [ValidateRange(1, 300)][int]$TimeoutSeconds = $script:DefaultHttpTimeoutSeconds
    )

    if (-not $LedgerUri.IsAbsoluteUri -or -not [string]::Equals($LedgerUri.Scheme, 'https', [System.StringComparison]::OrdinalIgnoreCase)) {
        throw (New-LedgerError -ErrorId 'LedgerUriInvalid' -Reason 'uri-invalid' -Message 'The ledger URI is not an absolute HTTPS endpoint.')
    }
    $certificate = ConvertFrom-LedgerCertificatePem -Pem $IdentityCertificatePem -Role 'pinned service'
    $certificate.Dispose()
    $pem = $IdentityCertificatePem
    $handler = [System.Net.Http.SocketsHttpHandler]::new()
    $handler.AllowAutoRedirect = $false
    $handler.SslOptions.RemoteCertificateValidationCallback = [System.Net.Security.RemoteCertificateValidationCallback] {
        param($CertificateSender, $ServerCertificate, $Chain, $Errors)
        $null = $CertificateSender
        try {
            $presented = [System.Security.Cryptography.X509Certificates.X509Certificate2]::new($ServerCertificate)
            try { Test-LedgerServerCertificate -Certificate $presented -PinnedCertificatePem $pem -Errors $Errors -PresentedChain $Chain }
            finally { $presented.Dispose() }
        }
        catch { $false }
    }.GetNewClosure()
    $client = [System.Net.Http.HttpClient]::new($handler, $true)
    $client.BaseAddress = $LedgerUri
    $client.Timeout = [timespan]::FromSeconds($TimeoutSeconds)
    $client
}

function Get-LedgerAccessToken {
    [CmdletBinding()]
    [OutputType([string])]
    param()

    $output = $null
    try {
        $output = & az account get-access-token --resource $script:LedgerTokenAudience --output json 2>$null
        if ($LASTEXITCODE -ne 0) {
            throw (New-LedgerError -ErrorId 'LedgerAccessTokenUnavailable' -Reason 'token-unavailable' -Message 'A ledger access token could not be obtained.')
        }
        $text = [string]($output -join "`n")
        $document = Read-EvidenceJson -Json $text
        $token = [string](Get-LedgerMember -InputObject $document -Name 'accessToken')
        if ([string]::IsNullOrWhiteSpace($token)) {
            throw (New-LedgerError -ErrorId 'LedgerAccessTokenUnavailable' -Reason 'token-response-invalid' -Message 'The token response holds no access token.')
        }
        $token
    }
    catch {
        if ($_.FullyQualifiedErrorId -ceq 'LedgerAccessTokenUnavailable') { throw }
        throw (New-LedgerError -ErrorId 'LedgerAccessTokenUnavailable' -Reason 'token-unavailable' -Message 'A ledger access token could not be obtained.' -Inner $_.Exception)
    }
    finally { $output = $null }
}

function Get-LedgerRequestUri {
    [CmdletBinding()]
    [OutputType([uri])]
    param(
        [Parameter(Mandatory)][System.Net.Http.HttpClient]$Client,
        [Parameter(Mandatory)][string]$Path,
        [AllowNull()][hashtable]$Query
    )

    if ([string]::IsNullOrWhiteSpace($Path) -or -not $Path.StartsWith('/', [System.StringComparison]::Ordinal)) {
        throw (New-LedgerError -ErrorId 'LedgerPathInvalid' -Reason 'path-invalid' -Message 'A ledger request path must begin with a slash.')
    }
    if ($null -eq $Client.BaseAddress) {
        throw (New-LedgerError -ErrorId 'LedgerUriInvalid' -Reason 'uri-missing' -Message 'The ledger client has no base address.')
    }
    $builder = [uriBuilder]::new($Client.BaseAddress)
    $builder.Path = $Path
    $pairs = [System.Collections.Generic.Dictionary[string, string]]::new([System.StringComparer]::Ordinal)
    if ($null -ne $Query) {
        foreach ($key in @($Query.Keys)) {
            if ($key -isnot [string] -or [string]::IsNullOrWhiteSpace([string]$key)) {
                throw (New-LedgerError -ErrorId 'LedgerQueryInvalid' -Reason 'query-invalid' -Message 'The ledger query has an invalid key.')
            }
            $pairs[[string]$key] = [string]$Query[$key]
        }
    }
    $pairs['api-version'] = $script:LedgerApiVersion
    $name = [string[]]@($pairs.Keys)
    [System.Array]::Sort($name, [System.StringComparer]::Ordinal)
    $builder.Query = ($name | ForEach-Object { [uri]::EscapeDataString($_) + '=' + [uri]::EscapeDataString($pairs[$_]) }) -join '&'
    $builder.Uri
}

function Send-LedgerHttpRequest {
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][System.Net.Http.HttpClient]$Client,
        [Parameter(Mandatory)][string]$Method,
        [Parameter(Mandatory)][uri]$Uri,
        [string]$Body,
        [Parameter(Mandatory)][string]$Authorization
    )

    $request = $null
    $response = $null
    try {
        $request = [System.Net.Http.HttpRequestMessage]::new([System.Net.Http.HttpMethod]::new($Method), $Uri)
        $request.Headers.Authorization = [System.Net.Http.Headers.AuthenticationHeaderValue]::Parse($Authorization)
        if ($PSBoundParameters.ContainsKey('Body')) {
            $request.Content = [System.Net.Http.StringContent]::new($Body, $script:Utf8Strict, 'application/json')
        }
        $response = $Client.Send($request, [System.Net.Http.HttpCompletionOption]::ResponseContentRead)
        $stream = $response.Content.ReadAsStream()
        $reader = [System.IO.StreamReader]::new($stream, $script:Utf8Strict, $true, 1024, $false)
        try { $text = $reader.ReadToEnd() }
        finally { $reader.Dispose() }
        [pscustomobject][ordered]@{ StatusCode = [int]$response.StatusCode; Body = $text }
    }
    finally {
        if ($null -ne $response) { $response.Dispose() }
        if ($null -ne $request) { $request.Dispose() }
    }
}

function Invoke-LedgerRequest {
    <#
    .SYNOPSIS
        Sends one authenticated Confidential Ledger request.

    .DESCRIPTION
        Adds the stable api-version and a bearer token obtained from the caller's Azure CLI context. Every HTTP status is returned as data. Transport timeouts and network failures are typed, while neither the bearer token nor a URL query string is logged or included in an error.
    #>
    [CmdletBinding(PositionalBinding = $false)]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][System.Net.Http.HttpClient]$Client,
        [Parameter(Mandatory)][ValidateSet('GET', 'POST')][string]$Method,
        [Parameter(Mandatory)][ValidateNotNullOrEmpty()][string]$Path,
        [hashtable]$Query,
        [string]$Body
    )

    $token = Get-LedgerAccessToken
    $uri = Get-LedgerRequestUri -Client $Client -Path $Path -Query $Query
    try {
        Send-LedgerHttpRequest -Client $Client -Method $Method -Uri $uri -Body $Body -Authorization ('Bearer ' + $token)
    }
    catch [System.OperationCanceledException] {
        throw (New-LedgerError -ErrorId 'LedgerTimeout' -Reason 'timeout' -Message 'The ledger request timed out.' -Inner $_.Exception)
    }
    catch [System.TimeoutException] {
        throw (New-LedgerError -ErrorId 'LedgerTimeout' -Reason 'timeout' -Message 'The ledger request timed out.' -Inner $_.Exception)
    }
    catch {
        if ($_.FullyQualifiedErrorId -ceq 'LedgerTimeout') { throw }
        throw (New-LedgerError -ErrorId 'LedgerNetworkError' -Reason 'network' -Message 'The ledger request failed before an HTTP answer was available.' -Inner $_.Exception)
    }
    finally { $token = $null }
}

function ConvertTo-LedgerContent {
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([Parameter(Mandatory)][AllowNull()][object]$Contents)

    try {
        $value = if ($Contents -is [string]) { Read-EvidenceJson -Json $Contents } else { $Contents }
        $text = ConvertTo-CanonicalJson -InputObject $value
        $bytes = $script:Utf8Strict.GetBytes($text)
    }
    catch {
        throw (New-LedgerError -ErrorId 'LedgerContentsInvalid' -Reason 'contents-invalid' -Message 'The ledger contents are not valid JSON with a canonical form.' -Inner $_.Exception)
    }
    [pscustomobject][ordered]@{ Text = $text; Bytes = $bytes; Value = $value }
}

function Assert-LedgerCollectionId {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$CollectionId)

    if ([string]::IsNullOrEmpty($CollectionId) -or $script:Utf8Strict.GetByteCount($CollectionId) -gt $script:MaximumCollectionIdBytes) {
        throw (New-LedgerError -ErrorId 'LedgerCollectionIdInvalid' -Reason 'collection-id-invalid' -Message 'The ledger collection id is too long or empty.')
    }
}

function Assert-LedgerTagList {
    [CmdletBinding()]
    param([AllowNull()][string[]]$Tags)

    $items = [string[]]@()
    if ($null -ne $Tags) { $items = [string[]]@($Tags) }
    if ($items.Count -gt $script:MaximumTagCount) {
        throw (New-LedgerError -ErrorId 'LedgerTagInvalid' -Reason 'tag-count' -Message 'The ledger entry has too many tags.')
    }
    foreach ($tag in $items) {
        if (-not (Test-LedgerTag -Tag $tag)) {
            throw (New-LedgerError -ErrorId 'LedgerTagInvalid' -Reason 'tag-invalid' -Message 'A ledger tag is not valid.')
        }
    }
    , $items
}

function ConvertFrom-LedgerResponse {
    [CmdletBinding()]
    param([Parameter(Mandatory)]$Response)

    try { Read-EvidenceJson -Json ([string]$Response.Body) }
    catch {
        throw (New-LedgerError -ErrorId 'LedgerResponseInvalid' -Reason 'response-invalid' -Message 'The ledger answer is not valid JSON.' -Inner $_.Exception)
    }
}

function Get-LedgerServiceErrorCode {
    [CmdletBinding()]
    [OutputType([string])]
    param([AllowNull()]$Document)

    $serviceError = Get-LedgerMember -InputObject $Document -Name 'error'
    $code = [string](Get-LedgerMember -InputObject $serviceError -Name 'code')
    if ([string]::IsNullOrWhiteSpace($code)) { $code = [string](Get-LedgerMember -InputObject $Document -Name 'code') }
    $code
}

function Add-LedgerEntry {
    <#
    .SYNOPSIS
        Adds one generic JSON entry to a Confidential Ledger collection.

    .DESCRIPTION
        The contents may be a JSON object or JSON text. The contents are canonicalized and limited to 8,192 UTF-8 bytes. Collection and tag limits are checked before any request. The service is called once; a failed write is never retried. -WhatIf performs no request.
    #>
    [CmdletBinding(SupportsShouldProcess, PositionalBinding = $false)]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][System.Net.Http.HttpClient]$Client,
        [Parameter(Mandatory)][string]$CollectionId,
        [Parameter(Mandatory)][AllowNull()][object]$Contents,
        [string[]]$Tags = @()
    )

    Assert-LedgerCollectionId -CollectionId $CollectionId
    $tag = Assert-LedgerTagList -Tags $Tags
    $canonical = ConvertTo-LedgerContent -Contents $Contents
    if ($canonical.Bytes.Length -gt $script:MaximumLedgerContentBytes) {
        throw (New-LedgerError -ErrorId 'LedgerEntryTooLarge' -Reason 'entry-too-large' -Message 'The canonical ledger entry contents exceed the service limit.')
    }
    $bodyObject = [ordered]@{ collectionId = $CollectionId; contents = [string]$canonical.Text }
    if ($tag.Count -gt 0) { $bodyObject['tags'] = [string[]]$tag }
    $body = ConvertTo-CanonicalJson -InputObject $bodyObject
    if (-not $PSCmdlet.ShouldProcess($CollectionId, 'Add one Confidential Ledger entry')) { return }

    $response = Invoke-LedgerRequest -Client $Client -Method POST -Path '/app/transactions' -Body $body
    # 401 and 403 are decided on the status alone: a gateway can answer them with a body that is not JSON, and the refusal must still read as one that proves no write.
    if ($response.StatusCode -eq 401 -or $response.StatusCode -eq 403) {
        $refusal = if ($response.StatusCode -eq 401) { 'LedgerUnauthorized' } else { 'LedgerForbidden' }
        throw (New-LedgerError -ErrorId $refusal -Reason ($refusal.Substring(6).ToLowerInvariant()) -Message 'The ledger refused the caller before accepting the write.' -StatusCode ([int]$response.StatusCode))
    }
    $document = if ([string]::IsNullOrWhiteSpace([string]$response.Body)) { $null } else { ConvertFrom-LedgerResponse -Response $response }
    if ($response.StatusCode -eq 400) {
        $code = Get-LedgerServiceErrorCode -Document $document
        if ($code -cin @('EntrySizeCapacityExceeded', 'CollectionCapacityExceeded', 'TagCapacityExceeded', 'NotAllowed')) {
            throw (New-LedgerError -ErrorId $code -Reason ($code.ToLowerInvariant()) -Message 'The ledger refused the entry without accepting the write.')
        }
    }
    if ($response.StatusCode -lt 200 -or $response.StatusCode -gt 299) {
        throw (New-LedgerError -ErrorId 'LedgerRequestFailed' -Reason 'request-failed' -Message 'The ledger entry request was not accepted.' -StatusCode ([int]$response.StatusCode))
    }
    $transactionId = [string](Get-LedgerMember -InputObject $document -Name 'transactionId')
    if (-not $script:TransactionIdRule.IsMatch($transactionId)) {
        throw (New-LedgerError -ErrorId 'LedgerResponseInvalid' -Reason 'transaction-id-invalid' -Message 'The accepted ledger write returned no valid transaction id.')
    }
    $responseTags = Get-LedgerMember -InputObject $document -Name 'tags'
    $usedTags = if ($null -eq $responseTags) { [string[]]$tag } else { [string[]]@($responseTags) }
    [pscustomobject][ordered]@{ TransactionId = $transactionId; CollectionId = $CollectionId; Tags = $usedTags }
}

function Get-LedgerNowUtc {
    [CmdletBinding()]
    [OutputType([datetime])]
    param()
    [datetime]::UtcNow
}

function Wait-LedgerDelay {
    [CmdletBinding()]
    param([ValidateRange(1, 60000)][int]$Milliseconds = 1000)
    Start-Sleep -Milliseconds $Milliseconds
}

function Wait-LedgerCommit {
    <#
    .SYNOPSIS
        Waits for one accepted transaction to reach Committed.

    .DESCRIPTION
        Polls the transaction status until the service reports Committed. A timeout raises LedgerTimeout. No write is made.
    #>
    [CmdletBinding(PositionalBinding = $false)]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][System.Net.Http.HttpClient]$Client,
        [Parameter(Mandatory)][ValidateNotNullOrEmpty()][string]$TransactionId,
        [ValidateRange(1, 600)][int]$TimeoutSeconds = $script:DefaultCommitTimeoutSeconds
    )

    if (-not $script:TransactionIdRule.IsMatch($TransactionId)) {
        throw (New-LedgerError -ErrorId 'LedgerTransactionIdInvalid' -Reason 'transaction-id-invalid' -Message 'The transaction id is not valid.')
    }
    $deadline = (Get-LedgerNowUtc).AddSeconds($TimeoutSeconds)
    while ($true) {
        $response = Invoke-LedgerRequest -Client $Client -Method GET -Path ('/app/transactions/' + $TransactionId + '/status')
        $document = ConvertFrom-LedgerResponse -Response $response
        $state = [string](Get-LedgerMember -InputObject $document -Name 'state')
        if ([string]::Equals($state, 'Committed', [System.StringComparison]::Ordinal)) {
            return [pscustomobject][ordered]@{ TransactionId = $TransactionId; State = 'Committed' }
        }
        if ((Get-LedgerNowUtc) -ge $deadline) {
            throw (New-LedgerError -ErrorId 'LedgerTimeout' -Reason 'timeout' -Message 'The transaction did not commit before the bound.')
        }
        Wait-LedgerDelay -Milliseconds 1000
    }
}

function Get-LedgerReceipt {
    <#
    .SYNOPSIS
        Gets and retries one committed write-transaction receipt.

    .DESCRIPTION
        Retries while the service reports Loading and returns the parsed receipt answer when it is Ready. A timeout raises LedgerTimeout.
    #>
    [CmdletBinding(PositionalBinding = $false)]
    [OutputType([System.Collections.Specialized.OrderedDictionary])]
    param(
        [Parameter(Mandatory)][System.Net.Http.HttpClient]$Client,
        [Parameter(Mandatory)][ValidateNotNullOrEmpty()][string]$TransactionId,
        [ValidateRange(1, 600)][int]$TimeoutSeconds = $script:DefaultReceiptTimeoutSeconds
    )

    if (-not $script:TransactionIdRule.IsMatch($TransactionId)) {
        throw (New-LedgerError -ErrorId 'LedgerTransactionIdInvalid' -Reason 'transaction-id-invalid' -Message 'The transaction id is not valid.')
    }
    $deadline = (Get-LedgerNowUtc).AddSeconds($TimeoutSeconds)
    while ($true) {
        $response = Invoke-LedgerRequest -Client $Client -Method GET -Path ('/app/transactions/' + $TransactionId + '/receipt')
        $document = ConvertFrom-LedgerResponse -Response $response
        $state = [string](Get-LedgerMember -InputObject $document -Name 'state')
        if ([string]::Equals($state, 'Ready', [System.StringComparison]::Ordinal)) { return $document }
        if (-not [string]::Equals($state, 'Loading', [System.StringComparison]::Ordinal) -or (Get-LedgerNowUtc) -ge $deadline) {
            throw (New-LedgerError -ErrorId 'LedgerTimeout' -Reason 'receipt-timeout' -Message 'The ledger receipt did not become ready before the bound.')
        }
        Wait-LedgerDelay -Milliseconds 1000
    }
}

function Find-LedgerEntryByTag {
    <#
    .SYNOPSIS
        Finds at most First entries carrying one public-ledger tag.

    .DESCRIPTION
        Sends one tag lookup. A missing match is an empty pipeline result. A lookup that is not answered with a 2xx status throws LedgerTagLookupFailed, with the HTTP status in Exception.Data['StatusCode']. Returned contents are parsed as JSON when possible.
    #>
    [CmdletBinding(PositionalBinding = $false)]
    [OutputType([object[]])]
    param(
        [Parameter(Mandatory)][System.Net.Http.HttpClient]$Client,
        [Parameter(Mandatory)][string]$Tag,
        [string]$CollectionId,
        [ValidateRange(1, 50)][int]$First = 10
    )

    if (-not (Test-LedgerTag -Tag $Tag)) {
        throw (New-LedgerError -ErrorId 'LedgerTagInvalid' -Reason 'tag-invalid' -Message 'The lookup tag is not valid.')
    }
    if ($PSBoundParameters.ContainsKey('CollectionId')) { Assert-LedgerCollectionId -CollectionId $CollectionId }
    $query = @{ tag = $Tag; maxPageSize = $First }
    if ($PSBoundParameters.ContainsKey('CollectionId')) { $query['collectionId'] = $CollectionId }
    $response = Invoke-LedgerRequest -Client $Client -Method GET -Path '/app/transactions' -Query $query
    if ($response.StatusCode -lt 200 -or $response.StatusCode -gt 299) {
        throw (New-LedgerError -ErrorId 'LedgerTagLookupFailed' -Reason 'tag-lookup-failed' -Message 'The ledger tag lookup was not answered successfully.' -StatusCode ([int]$response.StatusCode))
    }
    $document = ConvertFrom-LedgerResponse -Response $response
    $rows = Get-LedgerMember -InputObject $document -Name @('value', 'entries', 'transactions')
    if ($null -eq $rows) { return }
    $count = 0
    foreach ($row in @($rows)) {
        if ($count -ge $First) { break }
        $transactionId = [string](Get-LedgerMember -InputObject $row -Name @('transactionId', 'transaction_id'))
        $rowCollection = [string](Get-LedgerMember -InputObject $row -Name @('collectionId', 'collection_id'))
        $rawContents = Get-LedgerMember -InputObject $row -Name 'contents'
        $contents = $rawContents
        if ($rawContents -is [string]) {
            try { $contents = Read-EvidenceJson -Json $rawContents }
            catch { $contents = $rawContents }
        }
        [pscustomobject][ordered]@{ TransactionId = $transactionId; CollectionId = $rowCollection; Contents = $contents }
        $count++
    }
}

function ConvertTo-LedgerReceiptDocument {
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([Parameter(Mandatory)][AllowNull()][object]$Receipt)

    $document = if ($Receipt -is [string]) { Read-EvidenceJson -Json $Receipt } else { $Receipt }
    $inner = Get-LedgerMember -InputObject $document -Name @('receipt', 'Receipt')
    if ($null -ne $inner) {
        $claims = Get-LedgerMember -InputObject $document -Name @('applicationClaims', 'application_claims')
        return [pscustomobject][ordered]@{ Receipt = $inner; Claims = $claims }
    }
    [pscustomobject][ordered]@{ Receipt = $document; Claims = $null }
}

function Get-LedgerReceiptLeafHash {
    [CmdletBinding()]
    [OutputType([byte[]])]
    param([Parameter(Mandatory)][object]$Receipt)

    $leaf = Get-LedgerMember -InputObject $Receipt -Name @('leafComponents', 'leaf_components')
    if ($null -eq $leaf) { throw (New-LedgerError -ErrorId 'LedgerReceiptInvalid' -Reason 'receipt-leaf-missing' -Message 'The receipt has no leaf components.') }
    $writeSetText = [string](Get-LedgerMember -InputObject $leaf -Name @('writeSetDigest', 'write_set_digest'))
    $claimsText = [string](Get-LedgerMember -InputObject $leaf -Name @('claimsDigest', 'claims_digest'))
    $commitEvidence = [string](Get-LedgerMember -InputObject $leaf -Name @('commitEvidence', 'commit_evidence'))
    if (-not $script:Hex32Rule.IsMatch($writeSetText)) {
        throw (New-LedgerError -ErrorId 'LedgerWriteSetDigestInvalid' -Reason 'write-set-digest-invalid' -Message 'The write-set digest is not a SHA-256 hexadecimal value.')
    }
    if (-not $script:Hex32Rule.IsMatch($claimsText)) {
        throw (New-LedgerError -ErrorId 'LedgerClaimsDigestInvalid' -Reason 'claims-digest-invalid' -Message 'The claims digest is not a SHA-256 hexadecimal value.')
    }
    if (-not $script:CommitEvidenceRule.IsMatch($commitEvidence)) {
        throw (New-LedgerError -ErrorId 'LedgerCommitEvidenceInvalid' -Reason 'commit-evidence-invalid' -Message 'The commit evidence is not valid.')
    }
    try {
        $commitDigest = [System.Security.Cryptography.SHA256]::HashData($script:Utf8Strict.GetBytes($commitEvidence))
        $joined = [byte[]]([System.Convert]::FromHexString($writeSetText) + $commitDigest + [System.Convert]::FromHexString($claimsText))
        return [System.Security.Cryptography.SHA256]::HashData($joined)
    }
    catch {
        throw (New-LedgerError -ErrorId 'LedgerReceiptInvalid' -Reason 'receipt-leaf-invalid' -Message 'The receipt leaf could not be computed.' -Inner $_.Exception)
    }
}

function Get-LedgerReceiptRootHash {
    [CmdletBinding()]
    [OutputType([byte[]])]
    param(
        [Parameter(Mandatory)][byte[]]$LeafHash,
        [Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Proof
    )

    $current = [byte[]]$LeafHash
    try {
        foreach ($element in $Proof) {
            $hasLeft = Test-LedgerMember -InputObject $element -Name 'left'
            $hasRight = Test-LedgerMember -InputObject $element -Name 'right'
            if ($hasLeft -eq $hasRight) {
                throw (New-LedgerError -ErrorId 'LedgerProofInvalid' -Reason 'proof-invalid' -Message 'A receipt proof element must have exactly one side.')
            }
            $siblingText = [string](Get-LedgerMember -InputObject $element -Name $(if ($hasLeft) { 'left' } else { 'right' }))
            if (-not $script:Hex32Rule.IsMatch($siblingText)) {
                throw (New-LedgerError -ErrorId 'LedgerProofInvalid' -Reason 'proof-invalid' -Message 'A receipt proof node is not a SHA-256 hexadecimal value.')
            }
            $sibling = [System.Convert]::FromHexString($siblingText)
            $joined = if ($hasLeft) { [byte[]]($sibling + $current) } else { [byte[]]($current + $sibling) }
            $current = [System.Security.Cryptography.SHA256]::HashData($joined)
        }
        return $current
    }
    catch {
        if ($_.FullyQualifiedErrorId -ceq 'LedgerProofInvalid') { throw }
        throw (New-LedgerError -ErrorId 'LedgerProofInvalid' -Reason 'proof-invalid' -Message 'The receipt Merkle proof could not be evaluated.' -Inner $_.Exception)
    }
}

function Get-LedgerClaimsDigest {
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Claims)

    if ($Claims.Count -eq 0) {
        throw (New-LedgerError -ErrorId 'LedgerClaimsInvalid' -Reason 'claims-empty' -Message 'The application claims list is empty.')
    }
    $digests = [System.Collections.Generic.List[byte[]]]::new()
    foreach ($claim in $Claims) {
        $kind = [string](Get-LedgerMember -InputObject $claim -Name 'kind')
        if ([string]::Equals($kind, 'LedgerEntry', [System.StringComparison]::Ordinal)) {
            $ledgerEntry = Get-LedgerMember -InputObject $claim -Name 'ledgerEntry'
            $collection = [string](Get-LedgerMember -InputObject $ledgerEntry -Name 'collectionId')
            $contents = [string](Get-LedgerMember -InputObject $ledgerEntry -Name 'contents')
            $protocol = [string](Get-LedgerMember -InputObject $ledgerEntry -Name 'protocol')
            $secretText = [string](Get-LedgerMember -InputObject $ledgerEntry -Name 'secretKey')
            if ([string]::IsNullOrEmpty($collection) -or [string]::IsNullOrEmpty($contents) -or $protocol -cne 'LedgerEntryV1' -or [string]::IsNullOrEmpty($secretText)) {
                throw (New-LedgerError -ErrorId 'LedgerClaimsInvalid' -Reason 'claims-invalid' -Message 'A LedgerEntry application claim is not valid.')
            }
            try { $secret = [System.Convert]::FromBase64String($secretText) }
            catch { throw (New-LedgerError -ErrorId 'LedgerClaimsInvalid' -Reason 'claims-invalid' -Message 'A LedgerEntry secret key is not base64.') }
            $hmac = [System.Security.Cryptography.HMACSHA256]::new($secret)
            try {
                $collectionDigest = $hmac.ComputeHash($script:Utf8Strict.GetBytes($collection))
                $contentsDigest = $hmac.ComputeHash($script:Utf8Strict.GetBytes($contents))
                $entryDigest = [System.Security.Cryptography.SHA256]::HashData([byte[]]($collectionDigest + $contentsDigest))
                $claimDigest = [System.Security.Cryptography.SHA256]::HashData([byte[]]($script:Utf8Strict.GetBytes($protocol) + $entryDigest))
            }
            finally { $hmac.Dispose() }
        }
        elseif ([string]::Equals($kind, 'ClaimDigest', [System.StringComparison]::Ordinal)) {
            $digestObject = Get-LedgerMember -InputObject $claim -Name 'digest'
            $protocol = [string](Get-LedgerMember -InputObject $digestObject -Name 'protocol')
            $value = [string](Get-LedgerMember -InputObject $digestObject -Name 'value')
            if ([string]::IsNullOrEmpty($protocol) -or -not $script:Hex32Rule.IsMatch($value)) {
                throw (New-LedgerError -ErrorId 'LedgerClaimsInvalid' -Reason 'claims-invalid' -Message 'A ClaimDigest application claim is not valid.')
            }
            $claimDigest = [System.Security.Cryptography.SHA256]::HashData([byte[]]($script:Utf8Strict.GetBytes($protocol) + [System.Convert]::FromHexString($value)))
        }
        else {
            throw (New-LedgerError -ErrorId 'LedgerClaimsInvalid' -Reason 'claims-kind-invalid' -Message 'An application claim kind is not supported.')
        }
        $digests.Add([byte[]]$claimDigest)
    }
    $count = [System.BitConverter]::GetBytes([int]$digests.Count)
    $joined = [System.Collections.Generic.List[byte]]::new()
    foreach ($item in $count) { $joined.Add($item) }
    foreach ($digest in $digests) { foreach ($item in $digest) { $joined.Add($item) } }
    [System.Convert]::ToHexString([System.Security.Cryptography.SHA256]::HashData($joined.ToArray())).ToLowerInvariant()
}

function Test-LedgerReceiptNodeSignature {
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [Parameter(Mandatory)][object]$Receipt,
        [Parameter(Mandatory)][byte[]]$RootHash
    )

    $certificate = $null
    $ecdsa = $null
    try {
        $pem = [string](Get-LedgerMember -InputObject $Receipt -Name 'cert')
        $signatureText = [string](Get-LedgerMember -InputObject $Receipt -Name 'signature')
        $nodeId = [string](Get-LedgerMember -InputObject $Receipt -Name @('nodeId', 'node_id'))
        $certificate = ConvertFrom-LedgerCertificatePem -Pem $pem -Role 'receipt node'
        $ecdsa = [System.Security.Cryptography.X509Certificates.ECDsaCertificateExtensions]::GetECDsaPublicKey($certificate)
        if ($null -eq $ecdsa) { return $false }
        $publicKey = $ecdsa.ExportSubjectPublicKeyInfo()
        $publicKeyHash = [System.Convert]::ToHexString([System.Security.Cryptography.SHA256]::HashData($publicKey)).ToLowerInvariant()
        if (-not [string]::IsNullOrEmpty($nodeId) -and -not [string]::Equals($nodeId, $publicKeyHash, [System.StringComparison]::Ordinal)) { return $false }
        $signature = [System.Convert]::FromBase64String($signatureText)
        $ecdsa.VerifyHash($RootHash, $signature, [System.Security.Cryptography.DSASignatureFormat]::Rfc3279DerSequence)
    }
    catch { $false }
    finally {
        if ($null -ne $ecdsa) { $ecdsa.Dispose() }
        if ($null -ne $certificate) { $certificate.Dispose() }
    }
}

function Test-LedgerReceiptClaimsMatch {
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [AllowNull()][object[]]$Claims,
        [Parameter(Mandatory)][object]$ExpectedContents,
        [Parameter(Mandatory)][string]$ExpectedCollectionId
    )

    if ($null -eq $Claims -or @($Claims).Count -eq 0) {
        return [pscustomobject]@{ Valid = $false; Reason = 'expected-claims-missing' }
    }
    $expectedText = ConvertTo-CanonicalJson -InputObject $ExpectedContents
    $collectionMatched = $false
    $contentsMatched = $false
    foreach ($claim in @($Claims)) {
        if ([string](Get-LedgerMember -InputObject $claim -Name 'kind') -cne 'LedgerEntry') { continue }
        $entry = Get-LedgerMember -InputObject $claim -Name 'ledgerEntry'
        $collection = [string](Get-LedgerMember -InputObject $entry -Name 'collectionId')
        $contents = [string](Get-LedgerMember -InputObject $entry -Name 'contents')
        if ([string]::Equals($collection, $ExpectedCollectionId, [System.StringComparison]::Ordinal)) { $collectionMatched = $true }
        if ([string]::Equals($collection, $ExpectedCollectionId, [System.StringComparison]::Ordinal) -and [string]::Equals($contents, $expectedText, [System.StringComparison]::Ordinal)) { $contentsMatched = $true }
    }
    if (-not $collectionMatched) { return [pscustomobject]@{ Valid = $false; Reason = 'collection-id-mismatch' } }
    if (-not $contentsMatched) { return [pscustomobject]@{ Valid = $false; Reason = 'contents-mismatch' } }
    [pscustomobject]@{ Valid = $true; Reason = 'verified' }
}

function Test-LedgerReceipt {
    <#
    .SYNOPSIS
        Verifies a Confidential Ledger receipt offline.

    .DESCRIPTION
        Verifies the leaf, ordered Merkle proof, node ECDSA signature and service-certificate endorsement. Exposed application claims are recomputed and compared. Expected contents are canonicalized before comparison. No network request is made.
    #>
    [CmdletBinding(PositionalBinding = $false)]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][AllowNull()][object]$Receipt,
        [Parameter(Mandatory)][ValidateNotNullOrEmpty()][string]$ServiceCertificatePem,
        [AllowNull()][object]$ExpectedContents,
        [string]$ExpectedCollectionId
    )

    try { $document = ConvertTo-LedgerReceiptDocument -Receipt $Receipt }
    catch { return [pscustomobject]@{ Valid = $false; Reason = 'receipt-invalid' } }
    $inner = $document.Receipt
    if ($null -eq $inner) { return [pscustomobject]@{ Valid = $false; Reason = 'receipt-invalid' } }
    $claims = if ($null -eq $document.Claims) { $null } else { [object[]]@($document.Claims) }
    if ($null -ne $claims -and $claims.Count -gt 0) {
        try {
            $computedClaims = Get-LedgerClaimsDigest -Claims $claims
            $leaf = Get-LedgerMember -InputObject $inner -Name @('leafComponents', 'leaf_components')
            $claimed = [string](Get-LedgerMember -InputObject $leaf -Name @('claimsDigest', 'claims_digest'))
            if (-not [string]::Equals($computedClaims, $claimed, [System.StringComparison]::Ordinal)) {
                return [pscustomobject]@{ Valid = $false; Reason = 'claims-digest-mismatch' }
            }
        }
        catch { return [pscustomobject]@{ Valid = $false; Reason = 'claims-digest-mismatch' } }
    }
    if ($PSBoundParameters.ContainsKey('ExpectedContents') -or $PSBoundParameters.ContainsKey('ExpectedCollectionId')) {
        if (-not $PSBoundParameters.ContainsKey('ExpectedContents') -or -not $PSBoundParameters.ContainsKey('ExpectedCollectionId')) {
            return [pscustomobject]@{ Valid = $false; Reason = 'expected-receipt-input-invalid' }
        }
        $match = Test-LedgerReceiptClaimsMatch -Claims $claims -ExpectedContents $ExpectedContents -ExpectedCollectionId $ExpectedCollectionId
        if (-not $match.Valid) { return $match }
    }

    try { $leafHash = Get-LedgerReceiptLeafHash -Receipt $inner }
    catch {
        $reason = switch ($_.FullyQualifiedErrorId) {
            'LedgerWriteSetDigestInvalid' { 'write-set-digest-invalid' }
            'LedgerCommitEvidenceInvalid' { 'commit-evidence-invalid' }
            'LedgerClaimsDigestInvalid' { 'claims-digest-invalid' }
            default { 'leaf-invalid' }
        }
        return [pscustomobject]@{ Valid = $false; Reason = $reason }
    }
    $proof = Get-LedgerMember -InputObject $inner -Name 'proof'
    if ($null -eq $proof -or $proof -isnot [System.Collections.IList]) { return [pscustomobject]@{ Valid = $false; Reason = 'proof-invalid' } }
    try { $rootHash = Get-LedgerReceiptRootHash -LeafHash $leafHash -Proof ([object[]]@($proof)) }
    catch { return [pscustomobject]@{ Valid = $false; Reason = 'proof-invalid' } }
    if (-not (Test-LedgerReceiptNodeSignature -Receipt $inner -RootHash $rootHash)) {
        return [pscustomobject]@{ Valid = $false; Reason = 'signature-invalid' }
    }
    $nodePem = [string](Get-LedgerMember -InputObject $inner -Name 'cert')
    $endorsementsValue = Get-LedgerMember -InputObject $inner -Name @('serviceEndorsements', 'service_endorsements')
    $endorsement = if ($null -eq $endorsementsValue) { [string[]]@() } else { [string[]]@($endorsementsValue) }
    if (-not (Test-LedgerCertificateEndorsement -NodeCertificatePem $nodePem -ServiceCertificatePem $ServiceCertificatePem -ServiceEndorsementPem $endorsement)) {
        return [pscustomobject]@{ Valid = $false; Reason = 'endorsement-invalid' }
    }
    [pscustomobject]@{ Valid = $true; Reason = 'verified' }
}

function Get-LedgerBundleInfo {
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([Parameter(Mandatory)][string]$BundleDir)

    $bundleDirectory = $PSCmdlet.GetUnresolvedProviderPathFromPSPath($BundleDir)
    $bundlePath = Get-EvidencePath -Name BundleFile -BaseDirectory $bundleDirectory
    if (-not [System.IO.File]::Exists($bundlePath)) {
        throw (New-LedgerError -ErrorId 'LedgerBundleInvalid' -Reason 'bundle-missing' -Message 'The bundle has no bundle.json.')
    }
    $command = Get-Command -Name Test-EvidenceBundle -CommandType Function -ErrorAction SilentlyContinue
    if ($null -eq $command) { Import-Module (Join-Path $PSScriptRoot 'EvidenceBundle.psm1') -ErrorAction Stop }
    $verification = Test-EvidenceBundle -Path $bundleDirectory
    if ($null -eq $verification -or $verification.Integrity.State -cne 'valid') {
        throw (New-LedgerError -ErrorId 'LedgerBundleInvalid' -Reason 'bundle-integrity' -Message 'The evidence bundle does not pass its integrity check.')
    }
    $bundle = Read-EvidenceJson -Path $bundlePath
    $run = Get-LedgerMember -InputObject $bundle -Name 'run'
    $drillId = [string](Get-LedgerMember -InputObject $run -Name 'id')
    if ([string]::IsNullOrWhiteSpace($drillId)) {
        throw (New-LedgerError -ErrorId 'LedgerBundleInvalid' -Reason 'run-id-missing' -Message 'The bundle has no run id.')
    }
    [pscustomobject][ordered]@{
        Directory = $bundleDirectory
        Path = $bundlePath
        DrillId = $drillId
        Sha256 = Get-EvidenceHash -Path $bundlePath
        Bytes = [long][System.IO.FileInfo]::new($bundlePath).Length
    }
}

function Get-LedgerNameFromClient {
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][System.Net.Http.HttpClient]$Client)

    if ($null -eq $Client.BaseAddress -or -not $Client.BaseAddress.IsAbsoluteUri) {
        throw (New-LedgerError -ErrorId 'LedgerUriInvalid' -Reason 'uri-missing' -Message 'The ledger client has no endpoint.')
    }
    $name = ($Client.BaseAddress.Host -split '\.', 2)[0]
    if (-not $script:LedgerNameRule.IsMatch($name)) {
        throw (New-LedgerError -ErrorId 'LedgerNameInvalid' -Reason 'ledger-name-invalid' -Message 'The ledger endpoint does not expose a valid ledger name.')
    }
    $name
}

function New-LedgerSubject {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'It creates a dictionary in memory.')]
    [CmdletBinding()]
    [OutputType([System.Collections.Specialized.OrderedDictionary])]
    param([Parameter(Mandatory)]$Bundle)

    [ordered]@{ sha256 = $Bundle.Sha256; bytes = [long]$Bundle.Bytes }
}

function New-LedgerEntryDocument {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'It creates a dictionary in memory.')]
    [CmdletBinding()]
    [OutputType([System.Collections.Specialized.OrderedDictionary])]
    param(
        [Parameter(Mandatory)]$Bundle,
        [Parameter(Mandatory)][string]$CreatedAt
    )

    [ordered]@{
        schema = 'forge.evidence-anchor/1'
        drillId = $Bundle.DrillId
        bundleSha256 = $Bundle.Sha256
        bundleBytes = [long]$Bundle.Bytes
        createdAt = $CreatedAt
    }
}

function New-LedgerSidecarDocument {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'It creates a dictionary in memory.')]
    [CmdletBinding()]
    [OutputType([System.Collections.Specialized.OrderedDictionary])]
    param(
        [Parameter(Mandatory)][string]$State,
        [Parameter(Mandatory)][string]$LedgerName,
        [Parameter(Mandatory)][string]$CollectionId,
        [Parameter(Mandatory)]$Subject
    )

    [ordered]@{
        schema = 'forge.evidence-ledger/1'
        state = $State
        ledger = [ordered]@{ name = $LedgerName; collectionId = $CollectionId }
        apiVersion = $script:LedgerApiVersion
        subject = $Subject
    }
}

function Save-LedgerSidecar {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'It is a private atomic sidecar implementation called by a ShouldProcess surface.')]
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Path, [Parameter(Mandatory)][object]$Document)

    $bytes = ConvertTo-CanonicalJson -InputObject $Document -AsBytes
    $directory = [System.IO.Path]::GetDirectoryName($Path)
    [void][System.IO.Directory]::CreateDirectory($directory)
    $temp = [System.IO.Path]::Combine($directory, ('.ledger-' + [guid]::NewGuid().ToString('N') + '.tmp'))
    $stream = $null
    try {
        $stream = [System.IO.FileStream]::new($temp, [System.IO.FileMode]::CreateNew, [System.IO.FileAccess]::Write, [System.IO.FileShare]::None)
        $stream.Write($bytes, 0, $bytes.Length)
        $stream.Flush($true)
        $stream.Dispose()
        $stream = $null
        [System.IO.File]::Move($temp, $Path, $true)
    }
    catch {
        if ($null -ne $stream) { $stream.Dispose() }
        if ([System.IO.File]::Exists($temp)) { [System.IO.File]::Delete($temp) }
        throw (New-LedgerError -ErrorId 'LedgerSidecarWriteFailed' -Reason 'sidecar-write' -Message 'The ledger sidecar could not be written atomically.' -Inner $_.Exception)
    }
}

function Read-LedgerSidecar {
    [CmdletBinding()]
    [OutputType([object])]
    param([Parameter(Mandatory)][string]$Path)

    try { Read-EvidenceJson -Path $Path }
    catch { throw (New-LedgerError -ErrorId 'LedgerSidecarInvalid' -Reason 'sidecar-invalid' -Message 'The ledger sidecar is not valid JSON.' -Inner $_.Exception) }
}

function New-LedgerAnchorResult {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'It creates a result in memory.')]
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([Parameter(Mandatory)][string]$State, [AllowNull()][string]$TransactionId, [Parameter(Mandatory)][string]$Detail)

    [pscustomobject][ordered]@{ State = $State; TransactionId = $TransactionId; Detail = $Detail }
}

function Get-LedgerErrorName {
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][System.Management.Automation.ErrorRecord]$ErrorRecord)

    $name = [string]$ErrorRecord.FullyQualifiedErrorId
    if ($name -cmatch '\A[A-Za-z][A-Za-z0-9]{0,63}\z') { $name } else { 'LedgerAnchorFailed' }
}

function Get-LedgerRefusal {
    <#
    .SYNOPSIS
        Names the failures that prove the ledger accepted nothing: the code that the failed sidecar keeps and the detail that the result and the stage read. Any other failure gives $null.

    .DESCRIPTION
        A 401 and a 403 are read from the status alone, whether the write or the tag lookup was refused (the lookup carries its status in Exception.Data). The four capacity and policy answers refuse a write.
        A missing access token means that no request was sent: Invoke-LedgerRequest takes the token before it calls Send-LedgerHttpRequest, and Add-LedgerEntry and Find-LedgerEntryByTag make their one request through it.
        Wait-LedgerCommit and Get-LedgerReceipt make requests too, but only after a write was accepted and its transaction id was saved, and Complete-LedgerAnchor handles their failures: they never come here.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([Parameter(Mandatory)][System.Management.Automation.ErrorRecord]$ErrorRecord)

    $name = Get-LedgerErrorName -ErrorRecord $ErrorRecord
    if ($name -ceq 'LedgerTagLookupFailed' -and $ErrorRecord.Exception.Data.Contains('StatusCode')) {
        $status = [int]$ErrorRecord.Exception.Data['StatusCode']
        if ($status -eq 401) { $name = 'LedgerUnauthorized' }
        elseif ($status -eq 403) { $name = 'LedgerForbidden' }
    }
    $detail = switch -CaseSensitive ($name) {
        'LedgerUnauthorized' { 'ledger-unauthorized' }
        'LedgerForbidden' { 'ledger-forbidden' }
        'LedgerAccessTokenUnavailable' { 'ledger-token-unavailable' }
        { $_ -cin @('EntrySizeCapacityExceeded', 'CollectionCapacityExceeded', 'TagCapacityExceeded', 'NotAllowed') } { $name.ToLowerInvariant() }
        default { $null }
    }
    if ($null -eq $detail) { return $null }
    [pscustomobject][ordered]@{ Code = $name; Detail = $detail; NoRequest = ($name -ceq 'LedgerAccessTokenUnavailable') }
}

function Save-LedgerFailedSidecar {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'It is a private helper of New-LedgerAnchor, which owns ShouldProcess.')]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)][string]$LedgerName,
        [Parameter(Mandatory)][string]$CollectionId,
        [Parameter(Mandatory)]$Subject,
        [Parameter(Mandatory)][string]$Code,
        [Parameter(Mandatory)][string]$Message,
        [AllowNull()][object]$Entry,
        [AllowNull()][string[]]$Tags,
        [AllowNull()][string]$CreatedAt
    )

    $document = New-LedgerSidecarDocument -State failed -LedgerName $LedgerName -CollectionId $CollectionId -Subject $Subject
    if ($null -ne $Entry) { $document['entry'] = $Entry }
    if ($null -ne $Tags -and $Tags.Count -gt 0) { $document['tags'] = [string[]]$Tags }
    if (-not [string]::IsNullOrEmpty($CreatedAt)) { $document['createdAt'] = $CreatedAt }
    $document['error'] = [ordered]@{ code = $Code; message = $Message }
    Save-LedgerSidecar -Path $Path -Document $document
}

function Save-LedgerPendingSidecar {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'It is a private helper of New-LedgerAnchor, which owns ShouldProcess.')]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)][string]$LedgerName,
        [Parameter(Mandatory)][string]$CollectionId,
        [Parameter(Mandatory)]$Subject,
        [Parameter(Mandatory)][object]$Entry,
        [Parameter(Mandatory)][string[]]$Tags,
        [Parameter(Mandatory)][string]$CreatedAt,
        [string]$TransactionId
    )

    $document = New-LedgerSidecarDocument -State pending -LedgerName $LedgerName -CollectionId $CollectionId -Subject $Subject
    $document['entry'] = $Entry
    $document['tags'] = [string[]]$Tags
    $document['createdAt'] = $CreatedAt
    if ($PSBoundParameters.ContainsKey('TransactionId')) { $document['transactionId'] = $TransactionId }
    Save-LedgerSidecar -Path $Path -Document $document
}

function Complete-LedgerAnchor {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'It writes the pending/anchored sidecar within the ShouldProcess of New-LedgerAnchor.')]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$SidecarPath,
        [Parameter(Mandatory)][System.Net.Http.HttpClient]$Client,
        [Parameter(Mandatory)][string]$LedgerName,
        [Parameter(Mandatory)][string]$CollectionId,
        [Parameter(Mandatory)]$Subject,
        [Parameter(Mandatory)][object]$Entry,
        [Parameter(Mandatory)][string[]]$Tags,
        [Parameter(Mandatory)][string]$CreatedAt,
        [Parameter(Mandatory)][string]$TransactionId,
        [Parameter(Mandatory)][string]$ServiceCertificatePem,
        [Parameter(Mandatory)][int]$TimeoutSeconds
    )

    Save-LedgerPendingSidecar -Path $SidecarPath -LedgerName $LedgerName -CollectionId $CollectionId -Subject $Subject -Entry $Entry -Tags $Tags -CreatedAt $CreatedAt -TransactionId $TransactionId
    try { $null = Wait-LedgerCommit -Client $Client -TransactionId $TransactionId -TimeoutSeconds $TimeoutSeconds }
    catch { return (New-LedgerAnchorResult -State failed -TransactionId $TransactionId -Detail (Get-LedgerErrorName -ErrorRecord $_)) }
    try { $receipt = Get-LedgerReceipt -Client $Client -TransactionId $TransactionId -TimeoutSeconds $TimeoutSeconds }
    catch { return (New-LedgerAnchorResult -State failed -TransactionId $TransactionId -Detail (Get-LedgerErrorName -ErrorRecord $_)) }
    $verified = Test-LedgerReceipt -Receipt $receipt -ServiceCertificatePem $ServiceCertificatePem -ExpectedContents $Entry -ExpectedCollectionId $CollectionId
    if (-not $verified.Valid) {
        return (New-LedgerAnchorResult -State failed -TransactionId $TransactionId -Detail ('ledger-receipt-' + $verified.Reason))
    }
    $anchored = New-LedgerSidecarDocument -State anchored -LedgerName $LedgerName -CollectionId $CollectionId -Subject $Subject
    $anchored['transactionId'] = $TransactionId
    $anchored['tags'] = [string[]]$Tags
    $anchored['entry'] = $Entry
    $anchored['receipt'] = $receipt
    $anchored['serviceCertificatePem'] = $ServiceCertificatePem
    $anchored['anchoredAt'] = (Get-LedgerNowUtc).ToString('yyyy-MM-ddTHH:mm:ssZ', [System.Globalization.CultureInfo]::InvariantCulture)
    Save-LedgerSidecar -Path $SidecarPath -Document $anchored
    New-LedgerAnchorResult -State anchored -TransactionId $TransactionId -Detail 'verified'
}

function Test-LedgerAnchorEntry {
    [CmdletBinding()]
    [OutputType([string])]
    param([AllowNull()][object]$Contents, [Parameter(Mandatory)]$Bundle)

    $drillId = [string](Get-LedgerMember -InputObject $Contents -Name 'drillId')
    $sha256 = [string](Get-LedgerMember -InputObject $Contents -Name 'bundleSha256')
    $schema = [string](Get-LedgerMember -InputObject $Contents -Name 'schema')
    if ($schema -cne 'forge.evidence-anchor/1' -or [string]::IsNullOrEmpty($drillId) -or [string]::IsNullOrEmpty($sha256)) { return 'unknown' }
    if ([string]::Equals($drillId, $Bundle.DrillId, [System.StringComparison]::Ordinal) -and [string]::Equals($sha256, $Bundle.Sha256, [System.StringComparison]::Ordinal)) { return 'same' }
    'conflict'
}

function Find-LedgerAnchorMatch {
    [CmdletBinding()]
    [OutputType([object])]
    param(
        [Parameter(Mandatory)][System.Net.Http.HttpClient]$Client,
        [Parameter(Mandatory)][string]$Tag,
        [Parameter(Mandatory)][string]$CollectionId,
        [Parameter(Mandatory)]$Bundle
    )

    $match = $null
    $unknown = $false
    foreach ($row in @(Find-LedgerEntryByTag -Client $Client -Tag $Tag -CollectionId $CollectionId)) {
        $kind = Test-LedgerAnchorEntry -Contents $row.Contents -Bundle $Bundle
        if ($kind -ceq 'same' -and $null -eq $match) { $match = $row; continue }
        if ($kind -cne 'same') { $unknown = $true }
    }
    [pscustomobject]@{ Match = $match; Conflict = $unknown }
}

function New-LedgerAnchor {
    <#
    .SYNOPSIS
        Anchors one evidence bundle exactly once in a public Confidential Ledger.

    .DESCRIPTION
        Verifies bundle integrity, derives the drill tag, and performs a read-only lookup before any write. The pending sidecar is written atomically before one POST, and the accepted transaction id is persisted immediately. Restarts adopt matching entries by tag, resume accepted transactions, preserve indeterminate pending sidecars and never overwrite a conflicting hash. A rejected tag lookup writes a failed sidecar and posts nothing; its detail is ledger-unauthorized or ledger-forbidden for a 401 or 403, ledger-token-unavailable when no access token could be had, and ledger-tags-unavailable for any other failure. A refusal that proves no write (the four capacity and policy answers, 401 and 403, and a missing access token, which is raised before any request is sent) replaces the pending sidecar with a failed one, so one later run may write; any other failure of the write leaves it pending, and so does a failure after the write was accepted (the pending sidecar then holds the transaction id).
    #>
    [CmdletBinding(SupportsShouldProcess, PositionalBinding = $false)]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][ValidateNotNullOrEmpty()][string]$BundleDir,
        [Parameter(Mandatory)][System.Net.Http.HttpClient]$Client,
        [Parameter(Mandatory)][string]$CollectionId,
        [Parameter(Mandatory)][ValidateNotNullOrEmpty()][string]$ServiceCertificatePem,
        [ValidateRange(0, 600)][int]$SettleSeconds = $script:DefaultSettleSeconds,
        [ValidateRange(1, 600)][int]$TimeoutSeconds = $script:DefaultAnchorTimeoutSeconds
    )

    Assert-LedgerCollectionId -CollectionId $CollectionId
    $bundle = Get-LedgerBundleInfo -BundleDir $BundleDir
    $ledgerName = Get-LedgerNameFromClient -Client $Client
    $subject = New-LedgerSubject -Bundle $bundle
    $sidecarPath = Get-EvidencePath -Name LedgerFile -BaseDirectory $bundle.Directory
    $tag = Get-LedgerAnchorTag -DrillId $bundle.DrillId
    $createdAt = (Get-LedgerNowUtc).ToString('yyyy-MM-ddTHH:mm:ssZ', [System.Globalization.CultureInfo]::InvariantCulture)
    $entry = New-LedgerEntryDocument -Bundle $bundle -CreatedAt $createdAt
    if (-not $PSCmdlet.ShouldProcess($bundle.Path, 'Anchor the evidence bundle in Confidential Ledger')) { return }

    if ([System.IO.File]::Exists($sidecarPath)) {
        $existing = Read-LedgerSidecar -Path $sidecarPath
        $existingState = [string](Get-LedgerMember -InputObject $existing -Name 'state')
        $existingTransaction = [string](Get-LedgerMember -InputObject $existing -Name 'transactionId')
        if ($existingState -ceq 'anchored') {
            $hook = Test-LedgerAnchor -BundleDir $bundle.Directory -ServiceCertificatePem $ServiceCertificatePem
            if ($hook.State -cin @('valid', 'valid-unpinned')) {
                return (New-LedgerAnchorResult -State anchored -TransactionId $existingTransaction -Detail 'already-anchored')
            }
        }
        if ($existingState -ceq 'pending' -and $script:TransactionIdRule.IsMatch($existingTransaction)) {
            $existingEntry = Get-LedgerMember -InputObject $existing -Name 'entry'
            $existingTags = [string[]]@(Get-LedgerMember -InputObject $existing -Name 'tags')
            $existingCreatedAt = [string](Get-LedgerMember -InputObject $existing -Name 'createdAt')
            return (Complete-LedgerAnchor -SidecarPath $sidecarPath -Client $Client -LedgerName $ledgerName -CollectionId $CollectionId -Subject $subject -Entry $existingEntry -Tags $existingTags -CreatedAt $existingCreatedAt -TransactionId $existingTransaction -ServiceCertificatePem $ServiceCertificatePem -TimeoutSeconds $TimeoutSeconds)
        }
        if ($existingState -ceq 'pending' -and -not $script:TransactionIdRule.IsMatch($existingTransaction)) {
            $deadline = (Get-LedgerNowUtc).AddSeconds($SettleSeconds)
            do {
                try { $found = Find-LedgerAnchorMatch -Client $Client -Tag $tag -CollectionId $CollectionId -Bundle $bundle }
                catch { $found = [pscustomobject]@{ Match = $null; Conflict = $false } }
                if ($null -ne $found.Match) {
                    return (Complete-LedgerAnchor -SidecarPath $sidecarPath -Client $Client -LedgerName $ledgerName -CollectionId $CollectionId -Subject $subject -Entry (Get-LedgerMember -InputObject $found.Match -Name 'Contents') -Tags @($tag) -CreatedAt $createdAt -TransactionId $found.Match.TransactionId -ServiceCertificatePem $ServiceCertificatePem -TimeoutSeconds $TimeoutSeconds)
                }
                if ($found.Conflict) { return (New-LedgerAnchorResult -State conflict -TransactionId $null -Detail 'ledger-anchor-conflict') }
                if ((Get-LedgerNowUtc) -ge $deadline) { break }
                Wait-LedgerDelay -Milliseconds 1000
            } while ((Get-LedgerNowUtc) -lt $deadline -or $SettleSeconds -eq 0)
            return (New-LedgerAnchorResult -State failed -TransactionId $null -Detail 'ledger-anchor-indeterminate')
        }
    }

    try { $lookup = Find-LedgerAnchorMatch -Client $Client -Tag $tag -CollectionId $CollectionId -Bundle $bundle }
    catch {
        # Nothing was written at this point, so the sidecar is failed whatever the lookup answered. A refusal that names the caller (401 or 403) and a missing access token get their own words; any other failure stays a lookup that could not be proven available.
        $refusal = Get-LedgerRefusal -ErrorRecord $_
        $failedCode = 'ledger-tags-unavailable'
        $failedDetail = 'ledger-tags-unavailable'
        $failedMessage = 'The ledger tag lookup could not be proven available.'
        if ($null -ne $refusal) {
            $failedCode = $refusal.Code
            $failedDetail = $refusal.Detail
            $failedMessage = if ($refusal.NoRequest) { 'No ledger access token could be obtained, so no request was sent.' } else { 'The ledger refused the tag lookup, so nothing was written.' }
        }
        Save-LedgerFailedSidecar -Path $sidecarPath -LedgerName $ledgerName -CollectionId $CollectionId -Subject $subject -Code $failedCode -Message $failedMessage -Entry $entry -Tags @($tag) -CreatedAt $createdAt
        return (New-LedgerAnchorResult -State failed -TransactionId $null -Detail $failedDetail)
    }
    if ($lookup.Conflict) {
        return (New-LedgerAnchorResult -State conflict -TransactionId $null -Detail 'ledger-anchor-conflict')
    }
    if ($null -ne $lookup.Match) {
        return (Complete-LedgerAnchor -SidecarPath $sidecarPath -Client $Client -LedgerName $ledgerName -CollectionId $CollectionId -Subject $subject -Entry (Get-LedgerMember -InputObject $lookup.Match -Name 'Contents') -Tags @($tag) -CreatedAt $createdAt -TransactionId $lookup.Match.TransactionId -ServiceCertificatePem $ServiceCertificatePem -TimeoutSeconds $TimeoutSeconds)
    }

    Save-LedgerPendingSidecar -Path $sidecarPath -LedgerName $ledgerName -CollectionId $CollectionId -Subject $subject -Entry $entry -Tags @($tag) -CreatedAt $createdAt
    try {
        $accepted = Add-LedgerEntry -Client $Client -CollectionId $CollectionId -Contents $entry -Tags @($tag)
    }
    catch {
        $refusal = Get-LedgerRefusal -ErrorRecord $_
        if ($null -ne $refusal) {
            $refusedMessage = if ($refusal.NoRequest) { 'No ledger access token could be obtained, so no request was sent.' } else { 'The ledger refused the write before accepting it.' }
            Save-LedgerFailedSidecar -Path $sidecarPath -LedgerName $ledgerName -CollectionId $CollectionId -Subject $subject -Code $refusal.Code -Message $refusedMessage -Entry $entry -Tags @($tag) -CreatedAt $createdAt
            return (New-LedgerAnchorResult -State failed -TransactionId $null -Detail $refusal.Detail)
        }
        return (New-LedgerAnchorResult -State failed -TransactionId $null -Detail 'ledger-anchor-indeterminate')
    }
    Complete-LedgerAnchor -SidecarPath $sidecarPath -Client $Client -LedgerName $ledgerName -CollectionId $CollectionId -Subject $subject -Entry $entry -Tags @($tag) -CreatedAt $createdAt -TransactionId $accepted.TransactionId -ServiceCertificatePem $ServiceCertificatePem -TimeoutSeconds $TimeoutSeconds
}

function Test-LedgerAnchor {
    <#
    .SYNOPSIS
        Verifies the detached ledger sidecar of an evidence bundle offline.

    .DESCRIPTION
        No sidecar returns none. A pending sidecar returns failed/pending and a failed sidecar returns its refusal code. An anchored sidecar is checked against bundle.json and its receipt is verified with the supplied certificate or the certificate stored in the sidecar. No network request is made.
    #>
    [CmdletBinding(PositionalBinding = $false)]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][ValidateNotNullOrEmpty()][string]$BundleDir,
        [ValidateNotNullOrEmpty()][string]$ServiceCertificatePem
    )

    $sidecarPath = Get-EvidencePath -Name LedgerFile -BaseDirectory $BundleDir
    if (-not [System.IO.File]::Exists($sidecarPath)) { return [pscustomobject]@{ State = 'none'; Detail = 'no-sidecar' } }
    try { $sidecar = Read-LedgerSidecar -Path $sidecarPath }
    catch { return [pscustomobject]@{ State = 'invalid'; Detail = 'sidecar-invalid' } }
    $state = [string](Get-LedgerMember -InputObject $sidecar -Name 'state')
    if ($state -ceq 'pending') { return [pscustomobject]@{ State = 'failed'; Detail = 'pending' } }
    if ($state -ceq 'failed') {
        $errorValue = Get-LedgerMember -InputObject $sidecar -Name 'error'
        $code = [string](Get-LedgerMember -InputObject $errorValue -Name 'code')
        return [pscustomobject]@{ State = 'failed'; Detail = $(if ($code.Length -gt 0) { $code } else { 'failed' }) }
    }
    if ($state -cne 'anchored') { return [pscustomobject]@{ State = 'invalid'; Detail = 'state-invalid' } }

    try {
        $bundlePath = Get-EvidencePath -Name BundleFile -BaseDirectory $BundleDir
        if (-not [System.IO.File]::Exists($bundlePath)) { return [pscustomobject]@{ State = 'invalid'; Detail = 'bundle-missing' } }
        $subject = Get-LedgerMember -InputObject $sidecar -Name 'subject'
        $subjectHash = [string](Get-LedgerMember -InputObject $subject -Name 'sha256')
        $subjectBytes = [long](Get-LedgerMember -InputObject $subject -Name 'bytes')
        $actualHash = Get-EvidenceHash -Path $bundlePath
        $actualBytes = [long][System.IO.FileInfo]::new($bundlePath).Length
        $entry = Get-LedgerMember -InputObject $sidecar -Name 'entry'
        $entryHash = [string](Get-LedgerMember -InputObject $entry -Name 'bundleSha256')
        $entryBytes = [long](Get-LedgerMember -InputObject $entry -Name 'bundleBytes')
        if ($subjectHash -cne $actualHash -or $subjectBytes -ne $actualBytes -or $entryHash -cne $actualHash -or $entryBytes -ne $actualBytes) {
            return [pscustomobject]@{ State = 'invalid'; Detail = 'subject-mismatch' }
        }
        $pinned = $PSBoundParameters.ContainsKey('ServiceCertificatePem')
        $certificatePem = if ($pinned) { $ServiceCertificatePem } else { [string](Get-LedgerMember -InputObject $sidecar -Name 'serviceCertificatePem') }
        if ([string]::IsNullOrWhiteSpace($certificatePem)) { return [pscustomobject]@{ State = 'invalid'; Detail = 'certificate-missing' } }
        $ledger = Get-LedgerMember -InputObject $sidecar -Name 'ledger'
        $collectionId = [string](Get-LedgerMember -InputObject $ledger -Name 'collectionId')
        $receipt = Get-LedgerMember -InputObject $sidecar -Name 'receipt'
        $verification = Test-LedgerReceipt -Receipt $receipt -ServiceCertificatePem $certificatePem -ExpectedContents $entry -ExpectedCollectionId $collectionId
        if (-not $verification.Valid) { return [pscustomobject]@{ State = 'invalid'; Detail = ('receipt-' + $verification.Reason) } }
        [pscustomobject]@{ State = $(if ($pinned) { 'valid' } else { 'valid-unpinned' }); Detail = 'verified' }
    }
    catch { [pscustomobject]@{ State = 'invalid'; Detail = 'sidecar-invalid' } }
}

Export-ModuleMember -Function Get-LedgerIdentityCertificate, New-LedgerHttpClient, Invoke-LedgerRequest, Add-LedgerEntry, Wait-LedgerCommit, Get-LedgerReceipt, Find-LedgerEntryByTag, Test-LedgerReceipt, New-LedgerAnchor, Test-LedgerAnchor
