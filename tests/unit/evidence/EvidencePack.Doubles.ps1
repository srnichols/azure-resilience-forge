#Requires -Version 7.4

# The offline doubles of the Azure seams under the evidence pack, for EvidencePack.Chain.Tests.ps1 (dot-sourced).
#
# What is doubled, and nothing else: the Key Vault REST calls (Invoke-ScanAzRest of ReportSigner), the export-rule read (Invoke-ScanAzRest of EvidenceExport), the blob data plane (Invoke-EvidenceAz of EvidenceStore),
# the ledger HTTP calls (Invoke-LedgerRequest of LedgerAnchor), the public identity-service read (Get-LedgerIdentityCertificate) and the 35-second retention wait (Start-Sleep). The modules, the stage scripts,
# the runner, the orchestrator, the verifiers and the receipt arithmetic are the real ones, so a signature is checked with the key that made it, a receipt with the certificates that made it, and a blob read-back
# with the bytes that were uploaded. Every key and certificate lives in memory: nothing is written to disk and nothing reaches Azure or the network.
#
# unverified: the shapes of the doubles follow the documented REST and CLI surfaces, not a live answer; the naming of an export container in particular is a guess (lowercase, hyphens: a real container name cannot hold
# an uppercase letter or an underscore), and the Azure CLI's blob show spelling (policyMode, hasLegalHold) is the likely one, not a read.

function Get-ChainConstant {
    # A function and not a script-scope variable: a module-bound mock calls the helpers below with the scope of the module, which holds none of the variables of the test file.
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][ValidateSet('Account', 'ExportContainer')][string]$Name)

    switch ($Name) {
        'Account' { 'stevidence0001' }
        'ExportContainer' { 'am-bcdrvalidationresult-cl' }
    }
}

function ConvertTo-ChainBase64Url {
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][byte[]]$Bytes)

    [Convert]::ToBase64String($Bytes).TrimEnd('=').Replace('+', '-').Replace('/', '_')
}

function ConvertFrom-ChainBase64Url {
    [CmdletBinding()]
    [OutputType([byte[]])]
    param([Parameter(Mandatory)][string]$Text)

    $normal = $Text.Replace('-', '+').Replace('_', '/')
    , [Convert]::FromBase64String($normal.PadRight($normal.Length + ((4 - ($normal.Length % 4)) % 4), '='))
}

function New-ChainCertificate {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'It makes a throwaway in-memory certificate.')]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Name,
        [System.Security.Cryptography.X509Certificates.X509Certificate2]$Issuer,
        [switch]$CertificateAuthority
    )

    $notBefore = [datetimeoffset]::UtcNow.AddDays(-1)
    # The issuer must outlive what it issues, to the second: a certificate authority holds two days, anything else one.
    $notAfter = [datetimeoffset]::UtcNow.AddDays($(if ($CertificateAuthority) { 2 } else { 1 }))
    $key = [System.Security.Cryptography.ECDsa]::Create([System.Security.Cryptography.ECCurve+NamedCurves]::nistP256)
    $request = [System.Security.Cryptography.X509Certificates.CertificateRequest]::new(
        [System.Security.Cryptography.X509Certificates.X500DistinguishedName]::new("CN=$Name"),
        $key,
        [System.Security.Cryptography.HashAlgorithmName]::SHA256)
    $request.CertificateExtensions.Add([System.Security.Cryptography.X509Certificates.X509BasicConstraintsExtension]::new([bool]$CertificateAuthority, $false, 0, $true))
    $usage = if ($CertificateAuthority) { [System.Security.Cryptography.X509Certificates.X509KeyUsageFlags]::KeyCertSign -bor [System.Security.Cryptography.X509Certificates.X509KeyUsageFlags]::DigitalSignature }
    else { [System.Security.Cryptography.X509Certificates.X509KeyUsageFlags]::DigitalSignature }
    $request.CertificateExtensions.Add([System.Security.Cryptography.X509Certificates.X509KeyUsageExtension]::new($usage, $true))
    if ($CertificateAuthority) {
        $request.CertificateExtensions.Add([System.Security.Cryptography.X509Certificates.X509SubjectKeyIdentifierExtension]::new($request.PublicKey, $false))
    }
    if ($null -eq $Issuer) {
        return [pscustomobject]@{ Key = $key; Certificate = $request.CreateSelfSigned($notBefore, $notAfter) }
    }
    $serial = [byte[]]@(for ($index = 0; $index -lt 16; $index++) { [byte](Get-Random -Minimum 1 -Maximum 255) })
    $publicCertificate = $request.Create($Issuer, $notBefore, $notAfter, $serial)
    try { $certificate = [System.Security.Cryptography.X509Certificates.ECDsaCertificateExtensions]::CopyWithPrivateKey($publicCertificate, $key) }
    finally { $publicCertificate.Dispose() }
    [pscustomobject]@{ Key = $key; Certificate = $certificate }
}

function New-ChainAuthority {
    <#
    .SYNOPSIS
        The in-memory keys of one chain run: the Key Vault key, the ledger service certificate and a node certificate that the service certificate endorses.
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'It makes throwaway in-memory keys.')]
    [CmdletBinding()]
    param()

    $service = New-ChainCertificate -Name 'Fixture Ledger Service' -CertificateAuthority
    $node = New-ChainCertificate -Name 'Fixture Ledger Node' -Issuer $service.Certificate
    $vaultKey = [System.Security.Cryptography.ECDsa]::Create([System.Security.Cryptography.ECCurve+NamedCurves]::nistP256)
    $point = $vaultKey.ExportParameters($false).Q
    $spki = $vaultKey.ExportSubjectPublicKeyInfo()
    [pscustomobject]@{
        Service          = $service
        Node             = $node
        ServicePem       = $service.Certificate.ExportCertificatePem()
        VaultKey         = $vaultKey
        KeyId            = 'https://kv-fixture.vault.azure.net/keys/evidence/fixture'
        KeyX             = ConvertTo-ChainBase64Url -Bytes $point.X
        KeyY             = ConvertTo-ChainBase64Url -Bytes $point.Y
        KeyThumbprint    = [Convert]::ToHexString([System.Security.Cryptography.SHA256]::HashData($spki)).ToLowerInvariant()
    }
}

function Remove-ChainAuthority {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'It disposes in-memory test keys.')]
    [CmdletBinding()]
    param([AllowNull()][object]$Authority)

    if ($null -eq $Authority) { return }
    $Authority.VaultKey.Dispose()
    foreach ($pair in @($Authority.Service, $Authority.Node)) { $pair.Key.Dispose(); $pair.Certificate.Dispose() }
}

function New-ChainState {
    <#
    .SYNOPSIS
        The state that the doubles share: where the artifacts are (the scenario file sits there), the keys, the blob store, the ledger and a log of what was asked.
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'It builds an in-memory state object.')]
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$ArtifactsDir, [Parameter(Mandatory)][object]$Authority)

    [pscustomobject]@{
        ArtifactsDir  = $ArtifactsDir
        Authority     = $Authority
        KeyForbidden  = $false
        Blobs         = [System.Collections.Generic.Dictionary[string, object]]::new([System.StringComparer]::Ordinal)
        Created       = [System.Collections.Generic.List[string]]::new()
        Entries       = [System.Collections.Generic.List[object]]::new()
        Posts         = 0
        Signs         = 0
        Call          = [System.Collections.Generic.List[string]]::new()
    }
}

function Get-ChainScenario {
    [CmdletBinding()]
    param([Parameter(Mandatory)][object]$State)

    $path = [System.IO.Path]::Combine($State.ArtifactsDir, 'evidence', 'work', 'fixture-scenario.json')
    if (-not [System.IO.File]::Exists($path)) { throw 'the fixture scenario file was not written before the first Azure double was asked' }
    Read-EvidenceJson -Path $path
}

function Get-ChainArgument {
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][string[]]$ArgumentList, [Parameter(Mandatory)][string]$Name)

    $at = [array]::IndexOf($ArgumentList, $Name)
    if ($at -lt 0 -or $at + 1 -ge $ArgumentList.Count) { return $null }
    $ArgumentList[$at + 1]
}

function New-ChainCliFailure {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'It builds an exception object.')]
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$ServiceCode)

    [EvidenceStoreCallFailed]::new(1, $ServiceCode, "The Azure CLI evidence call failed with exit code 1, service error $ServiceCode.")
}

function Get-ChainBlobJson {
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][string]$Container, [Parameter(Mandatory)][string]$Name, [Parameter(Mandatory)][object]$Blob)

    $properties = [ordered]@{
        contentLength = [long]$Blob.Bytes.Length
        lastModified  = $Blob.LastModified
        hasLegalHold  = [bool]$Blob.LegalHold
    }
    if ($null -ne $Blob.ExpiryTime) {
        $properties['immutabilityPolicy'] = [ordered]@{ expiryTime = $Blob.ExpiryTime; policyMode = $Blob.PolicyMode }
    }
    ConvertTo-Json -InputObject ([ordered]@{
            container  = $Container
            name       = $Name
            versionId  = $Blob.LastModified
            properties = $properties
            metadata   = $Blob.Metadata
        }) -Depth 10 -Compress
}

function Invoke-ChainBlobDouble {
    <#
    .SYNOPSIS
        The blob data plane in memory: the five commands of the evidence store seam and the one policy extension, answered the way the Azure CLI answers them (unverified: the field spellings are the likely ones).
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][object]$State, [Parameter(Mandatory)][string[]]$ArgumentList)

    $command = ($ArgumentList | Select-Object -First 3) -join ' '
    if ($ArgumentList.Count -ge 4 -and $ArgumentList[2] -ceq 'immutability-policy') { $command = ($ArgumentList | Select-Object -First 4) -join ' ' }
    $State.Call.Add('az ' + $command)
    $container = Get-ChainArgument -ArgumentList $ArgumentList -Name '--container-name'
    $name = Get-ChainArgument -ArgumentList $ArgumentList -Name '--name'
    $key = "$container/$name"
    $now = [datetime]::UtcNow
    switch ($command) {
        'storage container list' {
            $scenario = Get-ChainScenario -State $State
            $prefix = Get-ChainArgument -ArgumentList $ArgumentList -Name '--prefix'
            $row = [System.Collections.Generic.List[object]]::new()
            if ($scenario['exportState'] -ceq 'verified') {
                $row.Add([ordered]@{ name = (Get-ChainConstant -Name ExportContainer); properties = [ordered]@{ lastModified = $now.AddMinutes(-10).ToString('o') } })
            }
            foreach ($container in @($State.Blobs.Keys | ForEach-Object { $_.Split('/')[0] } | Sort-Object -Unique)) {
                $row.Add([ordered]@{ name = $container; properties = [ordered]@{ lastModified = $now.AddMinutes(-10).ToString('o') } })
            }
            $listed = @($row | Where-Object { [string]::IsNullOrEmpty($prefix) -or ([string]$_.name).StartsWith($prefix, [System.StringComparison]::Ordinal) })
            return (ConvertTo-Json -InputObject $listed -Depth 6 -Compress)
        }
        'storage blob list' {
            if ($container -ceq (Get-ChainConstant -Name ExportContainer)) {
                $exported = @([ordered]@{ name = '2026/12/02/00-00/export.json'; properties = [ordered]@{ contentLength = 512; lastModified = $now.AddMinutes(-5).ToString('o') } })
                return (ConvertTo-Json -InputObject $exported -Depth 6 -Compress)
            }
            return '[]'
        }
        'storage blob upload' {
            if ($State.Blobs.ContainsKey($key)) { throw (New-ChainCliFailure -ServiceCode 'BlobAlreadyExists') }
            $metadata = [ordered]@{}
            $at = [array]::IndexOf($ArgumentList, '--metadata')
            if ($at -ge 0) {
                for ($index = $at + 1; $index -lt $ArgumentList.Count -and -not $ArgumentList[$index].StartsWith('--', [System.StringComparison]::Ordinal); $index++) {
                    $pair = $ArgumentList[$index].Split('=', 2)
                    $metadata[$pair[0]] = $pair[1]
                }
            }
            $State.Blobs[$key] = [pscustomobject]@{
                Bytes        = [byte[]]([System.IO.File]::ReadAllBytes((Get-ChainArgument -ArgumentList $ArgumentList -Name '--file')))
                Metadata     = $metadata
                LastModified = $now.ToString('o')
                PolicyMode   = 'Unlocked'
                ExpiryTime   = $now.AddDays(1).ToString('o')
                LegalHold    = $false
            }
            # The names that were created, in the order of creation: a create-only store never creates a name twice, so a name that is listed once was written once.
            $State.Created.Add($key)
            return ''
        }
        'storage blob show' {
            if ($container -ceq (Get-ChainConstant -Name ExportContainer)) { throw (New-ChainCliFailure -ServiceCode 'BlobNotFound') }
            if (-not $State.Blobs.ContainsKey($key)) { throw (New-ChainCliFailure -ServiceCode 'BlobNotFound') }
            return (Get-ChainBlobJson -Container $container -Name $name -Blob $State.Blobs[$key])
        }
        'storage blob download' {
            if (-not $State.Blobs.ContainsKey($key)) { throw (New-ChainCliFailure -ServiceCode 'BlobNotFound') }
            [System.IO.File]::WriteAllBytes((Get-ChainArgument -ArgumentList $ArgumentList -Name '--file'), [byte[]]$State.Blobs[$key].Bytes)
            return ''
        }
        'storage blob immutability-policy set' {
            if (-not $State.Blobs.ContainsKey($key)) { throw (New-ChainCliFailure -ServiceCode 'BlobNotFound') }
            if ((Get-ChainArgument -ArgumentList $ArgumentList -Name '--policy-mode') -cne 'Unlocked') { throw 'the double refuses any policy mode but Unlocked' }
            $blob = $State.Blobs[$key]
            $requested = [datetimeoffset]::Parse((Get-ChainArgument -ArgumentList $ArgumentList -Name '--expiry-time'), [System.Globalization.CultureInfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::AssumeUniversal)
            if ($null -ne $blob.ExpiryTime -and $requested -le [datetimeoffset]::Parse([string]$blob.ExpiryTime, [System.Globalization.CultureInfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::AssumeUniversal)) {
                throw (New-ChainCliFailure -ServiceCode 'BlobImmutableDueToPolicy')
            }
            $blob.ExpiryTime = $requested.UtcDateTime.ToString('o')
            return ''
        }
        default { throw "the blob double has no answer for 'az $command'" }
    }
}

function Get-ChainRuleReply {
    [CmdletBinding()]
    param([Parameter(Mandatory)][object]$State)

    $scenario = Get-ChainScenario -State $State
    if ($scenario['exportState'] -cne 'verified') { return [pscustomobject]@{ value = @() } }
    [pscustomobject]@{
        value = @([pscustomobject]@{
                name       = 'forge-evidence-export'
                properties = [pscustomobject]@{
                    enable      = $true
                    destination = [pscustomobject]@{ resourceId = ('/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-evidence-fixture/providers/Microsoft.Storage/storageAccounts/' + (Get-ChainConstant -Name Account)) }
                    tableNames  = @('BCDRValidationResult_CL')
                }
            })
    }
}

function Invoke-ChainVaultDouble {
    <#
    .SYNOPSIS
        The two Key Vault calls of the signer: the key read and the ES256 sign of a digest, with the in-memory key.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][object]$State, [Parameter(Mandatory)][string]$Method, [Parameter(Mandatory)][string]$Uri, [AllowNull()][object]$Body)

    $State.Call.Add("vault $Method")
    if ($State.KeyForbidden) { throw [ScanAzRestFailed]::new(1, 403, 'Forbidden', [string[]]@(), 'The caller may not use the key.') }
    $authority = $State.Authority
    if ($Method -ceq 'GET') {
        return [pscustomobject]@{ key = [pscustomobject]@{ kid = $authority.KeyId; kty = 'EC'; crv = 'P-256'; x = $authority.KeyX; y = $authority.KeyY } }
    }
    if ($Method -ceq 'POST' -and $Uri.Contains('/sign?')) {
        $State.Signs++
        $digest = ConvertFrom-ChainBase64Url -Text ([string]$Body['value'])
        $signature = $authority.VaultKey.SignHash($digest, [System.Security.Cryptography.DSASignatureFormat]::IeeeP1363FixedFieldConcatenation)
        return [pscustomobject]@{ kid = $authority.KeyId; value = (ConvertTo-ChainBase64Url -Bytes $signature) }
    }
    throw "the vault double has no answer for $Method $Uri"
}

function Get-ChainHex {
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][byte[]]$Bytes)

    [Convert]::ToHexString($Bytes).ToLowerInvariant()
}

function ConvertTo-ChainReceipt {
    <#
    .SYNOPSIS
        A receipt for one written entry that Test-LedgerReceipt accepts: the leaf, the one-step Merkle proof and the node signature are computed with the algorithm of the documented verification steps, with the
        in-memory node key, and the application claim carries the contents that were written.
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'It builds a receipt object in memory.')]
    [CmdletBinding()]
    param([Parameter(Mandatory)][object]$Authority, [Parameter(Mandatory)][string]$TransactionId, [Parameter(Mandatory)][string]$CollectionId, [Parameter(Mandatory)][string]$Contents)

    $utf8 = [System.Text.UTF8Encoding]::new($false)
    $secret = [byte[]](1..32)
    $hmac = [System.Security.Cryptography.HMACSHA256]::new($secret)
    try {
        $collectionDigest = $hmac.ComputeHash($utf8.GetBytes($CollectionId))
        $contentsDigest = $hmac.ComputeHash($utf8.GetBytes($Contents))
    }
    finally { $hmac.Dispose() }
    $entryDigest = [System.Security.Cryptography.SHA256]::HashData([byte[]]($collectionDigest + $contentsDigest))
    $claimDigest = [System.Security.Cryptography.SHA256]::HashData([byte[]]($utf8.GetBytes('LedgerEntryV1') + $entryDigest))
    $claimsDigest = [System.Security.Cryptography.SHA256]::HashData([byte[]]([System.BitConverter]::GetBytes([int]1) + $claimDigest))

    $writeSet = [System.Security.Cryptography.SHA256]::HashData($utf8.GetBytes("write-set:$TransactionId"))
    $commitEvidence = 'ce:{0}:{1}' -f $TransactionId, (Get-ChainHex -Bytes ([System.Security.Cryptography.SHA256]::HashData($utf8.GetBytes("commit:$TransactionId"))))
    $leaf = [System.Security.Cryptography.SHA256]::HashData([byte[]]($writeSet + [System.Security.Cryptography.SHA256]::HashData($utf8.GetBytes($commitEvidence)) + $claimsDigest))
    $sibling = [System.Security.Cryptography.SHA256]::HashData($utf8.GetBytes("sibling:$TransactionId"))
    $root = [System.Security.Cryptography.SHA256]::HashData([byte[]]($sibling + $leaf))
    $nodeKey = $Authority.Node.Key
    $nodeIdentifier = Get-ChainHex -Bytes ([System.Security.Cryptography.SHA256]::HashData($nodeKey.ExportSubjectPublicKeyInfo()))
    [ordered]@{
        state             = 'Ready'
        transactionId     = $TransactionId
        receipt           = [ordered]@{
            cert                = $Authority.Node.Certificate.ExportCertificatePem()
            nodeId              = $nodeIdentifier
            serviceEndorsements = @()
            leafComponents      = [ordered]@{
                claimsDigest   = Get-ChainHex -Bytes $claimsDigest
                commitEvidence = $commitEvidence
                writeSetDigest = Get-ChainHex -Bytes $writeSet
            }
            proof               = @([ordered]@{ left = Get-ChainHex -Bytes $sibling })
            signature           = [Convert]::ToBase64String($nodeKey.SignHash($root, [System.Security.Cryptography.DSASignatureFormat]::Rfc3279DerSequence))
        }
        applicationClaims = @([ordered]@{
                kind        = 'LedgerEntry'
                ledgerEntry = [ordered]@{ collectionId = $CollectionId; contents = $Contents; protocol = 'LedgerEntryV1'; secretKey = [Convert]::ToBase64String($secret) }
            })
    }
}

function Invoke-ChainLedgerDouble {
    <#
    .SYNOPSIS
        The ledger data plane in memory: tag lookup, write, commit status and receipt. The ledger-local role is withdrawn by the scenario of the drill driver (ledgerState failed): the answer is then 403, the refusal that proves no write.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][object]$State, [Parameter(Mandatory)][string]$Method, [Parameter(Mandatory)][string]$Path, [AllowNull()][hashtable]$Query, [AllowNull()][string]$Body)

    $State.Call.Add("ledger $Method $Path")
    $reply = { param([int]$Status, [object]$Document) [pscustomobject]@{ StatusCode = $Status; Body = (ConvertTo-Json -InputObject $Document -Depth 20 -Compress) } }
    if ($Method -ceq 'GET' -and $Path -ceq '/app/transactions') {
        $tag = [string]$Query['tag']
        $found = @($State.Entries | Where-Object { $tag -in $_.Tags -and ($null -eq $Query['collectionId'] -or $_.CollectionId -ceq [string]$Query['collectionId']) } |
                ForEach-Object { [ordered]@{ transactionId = $_.TransactionId; collectionId = $_.CollectionId; contents = $_.Contents; tags = $_.Tags } })
        return (& $reply 200 ([ordered]@{ value = $found }))
    }
    if ($Method -ceq 'POST' -and $Path -ceq '/app/transactions') {
        $State.Posts++
        # The ledger-local Contributor role is the one a writer lacks first: a reader may look up the tag, and the write is refused with 403, which proves that nothing was written.
        if ((Get-ChainScenario -State $State)['ledgerState'] -ceq 'failed') { return (& $reply 403 ([ordered]@{ error = [ordered]@{ code = 'Forbidden'; message = 'The caller holds no ledger-local role.' } })) }
        $document = Read-EvidenceJson -Json $Body
        $transactionId = '2.{0}' -f ($State.Entries.Count + 1)
        $State.Entries.Add([pscustomobject]@{ TransactionId = $transactionId; CollectionId = [string]$document['collectionId']; Contents = [string]$document['contents']; Tags = [string[]]@($document['tags']) })
        return (& $reply 200 ([ordered]@{ transactionId = $transactionId }))
    }
    if ($Method -ceq 'GET' -and $Path -match '\A/app/transactions/(?<id>[0-9]+\.[0-9]+)/(?<kind>status|receipt)\z') {
        $entry = @($State.Entries | Where-Object { $_.TransactionId -ceq $Matches['id'] })[0]
        if ($null -eq $entry) { return (& $reply 404 ([ordered]@{ error = [ordered]@{ code = 'TransactionNotFound' } })) }
        if ($Matches['kind'] -ceq 'status') { return (& $reply 200 ([ordered]@{ transactionId = $entry.TransactionId; state = 'Committed' })) }
        return (& $reply 200 (ConvertTo-ChainReceipt -Authority $State.Authority -TransactionId $entry.TransactionId -CollectionId $entry.CollectionId -Contents $entry.Contents))
    }
    throw "the ledger double has no answer for $Method $Path"
}

function Get-ChainBound {
    # An optional parameter that the caller left out is unset in a mock body, and an unset variable throws under strict mode: read it from the bound parameters.
    [CmdletBinding()]
    param([Parameter(Mandatory)][System.Collections.IDictionary]$Bound, [Parameter(Mandatory)][string]$Name)

    if ($Bound.Contains($Name)) { return $Bound[$Name] }
    $null
}

function Install-ChainDouble {
    <#
    .SYNOPSIS
        Installs the Pester mocks of the seams. Call it from BeforeEach or an It body, after the real modules are loaded; every mock is bound to the module that owns the seam, so it holds inside the stage scripts that the
        orchestrator runs. The state travels through one global variable because a module-bound mock body does not see the variables of the test file.
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSAvoidGlobalVars', '', Justification = 'A module-bound mock body reaches the shared double state only through a global variable, removed again in AfterAll.')]
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'It registers Pester mocks.')]
    [CmdletBinding()]
    param([Parameter(Mandatory)][object]$State)

    $global:XEvidenceChain = $State
    # A double that fails records why in the call log before it rethrows, so that a swallowed engine-error of a stage module can be read back.
    Mock -ModuleName EvidenceExport -CommandName Invoke-ScanAzRest { throw 'unexpected Azure REST call from evidence-export' }
    Mock -ModuleName EvidenceExport -CommandName Invoke-ScanAzRest -ParameterFilter { $Method -ceq 'GET' -and $Uri -match '/dataExports\?api-version=' } {
        try { Get-ChainRuleReply -State $global:XEvidenceChain } catch { $global:XEvidenceChain.Call.Add('double failed: ' + $_.Exception.Message); throw }
    }
    Mock -ModuleName ReportSigner -CommandName Invoke-ScanAzRest { throw 'unexpected Azure REST call from report-signer' }
    Mock -ModuleName ReportSigner -CommandName Invoke-ScanAzRest -ParameterFilter { $Uri -match '\.vault\.azure\.net/keys/' } {
        try { Invoke-ChainVaultDouble -State $global:XEvidenceChain -Method $Method -Uri $Uri -Body (Get-ChainBound -Bound $PesterBoundParameters -Name 'Body') } catch { $global:XEvidenceChain.Call.Add('double failed: ' + $_.Exception.Message); throw }
    }
    Mock -ModuleName EvidenceStore -CommandName Invoke-EvidenceAz { throw 'unexpected evidence az call' }
    Mock -ModuleName EvidenceStore -CommandName Invoke-EvidenceAz -ParameterFilter { $ArgumentList.Count -ge 3 -and $ArgumentList[0] -ceq 'storage' } {
        try { Invoke-ChainBlobDouble -State $global:XEvidenceChain -ArgumentList $ArgumentList } catch { $global:XEvidenceChain.Call.Add('double failed: ' + $_.Exception.Message); throw }
    }
    Mock -ModuleName LedgerAnchor -CommandName Invoke-LedgerRequest { throw 'unexpected ledger request' }
    Mock -ModuleName LedgerAnchor -CommandName Invoke-LedgerRequest -ParameterFilter { $Path -like '/app/transactions*' } {
        try { Invoke-ChainLedgerDouble -State $global:XEvidenceChain -Method $Method -Path $Path -Query (Get-ChainBound -Bound $PesterBoundParameters -Name 'Query') -Body (Get-ChainBound -Bound $PesterBoundParameters -Name 'Body') } catch { $global:XEvidenceChain.Call.Add('double failed: ' + $_.Exception.Message); throw }
    }
    Mock -ModuleName StageOrchestrator -CommandName Get-LedgerIdentityCertificate { $global:XEvidenceChain.Authority.ServicePem }
    Mock -ModuleName StageOrchestrator -CommandName Start-Sleep { }
}
