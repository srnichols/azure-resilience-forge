#Requires -Version 7.4
#Requires -Modules Pester

BeforeDiscovery {
    $script:LearnCase = @(
        @{ Id = 'p256'; File = 'learn-receipt-p256.json'; Curve = 'nistP256'; Claims = $false }
        @{ Id = 'p384-claims'; File = 'learn-receipt-p384-claims.json'; Curve = 'nistP384'; Claims = $true }
    )
}

BeforeAll {
    $script:ModulesBefore = @(Get-Module -All | ForEach-Object { $_.Name })
    . (Join-Path $PSScriptRoot 'EvidenceBundle.Support.ps1')
    $script:RepoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..' '..' '..')).Path
    $script:LibDir = Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'lib'
    $script:FixtureDir = Join-Path $script:RepoRoot 'tests' 'evidence' 'fixtures' 'ledger'
    Import-Module (Join-Path $script:LibDir 'EvidenceCommon.psm1')
    Import-Module (Join-Path $script:LibDir 'LedgerAnchor.psm1') -ErrorAction Stop
    $script:Utf8 = [System.Text.UTF8Encoding]::new($false)

    function Get-ByteHex {
        param([Parameter(Mandatory)][byte[]]$Bytes)
        [System.Convert]::ToHexString($Bytes).ToLowerInvariant()
    }

    function Get-TestLeafHash {
        param([Parameter(Mandatory)]$Receipt)
        $leaf = $Receipt['leafComponents']
        $commit = [System.Security.Cryptography.SHA256]::HashData($script:Utf8.GetBytes([string]$leaf['commitEvidence']))
        $joined = [byte[]]([System.Convert]::FromHexString([string]$leaf['writeSetDigest']) + $commit + [System.Convert]::FromHexString([string]$leaf['claimsDigest']))
        [System.Security.Cryptography.SHA256]::HashData($joined)
    }

    function Get-TestRootHash {
        param([Parameter(Mandatory)][byte[]]$Leaf, [Parameter(Mandatory)][object[]]$Proof)
        $current = $Leaf
        foreach ($step in $Proof) {
            if ($step.Contains('left')) {
                $joined = [byte[]]([System.Convert]::FromHexString([string]$step['left']) + $current)
            }
            else {
                $joined = [byte[]]($current + [System.Convert]::FromHexString([string]$step['right']))
            }
            $current = [System.Security.Cryptography.SHA256]::HashData($joined)
        }
        $current
    }

    function New-TestCertificateAuthority {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'It creates throwaway in-memory test certificates.')]
        param(
            [Parameter(Mandatory)][string]$Name,
            [System.Security.Cryptography.X509Certificates.X509Certificate2]$Issuer,
            [Parameter(Mandatory)][datetimeoffset]$NotBefore,
            [Parameter(Mandatory)][datetimeoffset]$NotAfter
        )

        $key = [System.Security.Cryptography.ECDsa]::Create([System.Security.Cryptography.ECCurve+NamedCurves]::nistP256)
        $request = [System.Security.Cryptography.X509Certificates.CertificateRequest]::new(
            [System.Security.Cryptography.X509Certificates.X500DistinguishedName]::new("CN=$Name"),
            $key,
            [System.Security.Cryptography.HashAlgorithmName]::SHA256)
        $request.CertificateExtensions.Add([System.Security.Cryptography.X509Certificates.X509BasicConstraintsExtension]::new($true, $false, 0, $true))
        $request.CertificateExtensions.Add([System.Security.Cryptography.X509Certificates.X509KeyUsageExtension]::new(
                [System.Security.Cryptography.X509Certificates.X509KeyUsageFlags]::KeyCertSign -bor [System.Security.Cryptography.X509Certificates.X509KeyUsageFlags]::DigitalSignature,
                $true))
        $request.CertificateExtensions.Add([System.Security.Cryptography.X509Certificates.X509SubjectKeyIdentifierExtension]::new($request.PublicKey, $false))
        $serial = [byte[]]@(for ($index = 0; $index -lt 16; $index++) { [byte](Get-Random -Minimum 1 -Maximum 255) })
        $certificate = if ($null -eq $Issuer) {
            $request.CreateSelfSigned($notBefore, $notAfter)
        }
        else {
            $publicCertificate = $request.Create($Issuer, $notBefore, $notAfter, $serial)
            try { [System.Security.Cryptography.X509Certificates.ECDsaCertificateExtensions]::CopyWithPrivateKey($publicCertificate, $key) }
            finally { $publicCertificate.Dispose() }
        }
        [pscustomobject]@{ Key = $key; Certificate = $certificate }
    }

    function New-TestNodeCertificate {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'It creates a throwaway in-memory test certificate.')]
        param(
            [Parameter(Mandatory)][System.Security.Cryptography.X509Certificates.X509Certificate2]$Issuer,
            [Parameter(Mandatory)][datetimeoffset]$NotBefore,
            [Parameter(Mandatory)][datetimeoffset]$NotAfter
        )

        $key = [System.Security.Cryptography.ECDsa]::Create([System.Security.Cryptography.ECCurve+NamedCurves]::nistP256)
        $request = [System.Security.Cryptography.X509Certificates.CertificateRequest]::new(
            [System.Security.Cryptography.X509Certificates.X500DistinguishedName]::new('CN=Node'),
            $key,
            [System.Security.Cryptography.HashAlgorithmName]::SHA256)
        $request.CertificateExtensions.Add([System.Security.Cryptography.X509Certificates.X509BasicConstraintsExtension]::new($false, $false, 0, $true))
        $request.CertificateExtensions.Add([System.Security.Cryptography.X509Certificates.X509KeyUsageExtension]::new(
                [System.Security.Cryptography.X509Certificates.X509KeyUsageFlags]::DigitalSignature,
                $true))
        $serial = [byte[]]@(for ($index = 0; $index -lt 16; $index++) { [byte](Get-Random -Minimum 1 -Maximum 255) })
        $publicCertificate = $request.Create($Issuer, $notBefore, $notAfter, $serial)
        try { $certificate = [System.Security.Cryptography.X509Certificates.ECDsaCertificateExtensions]::CopyWithPrivateKey($publicCertificate, $key) }
        finally { $publicCertificate.Dispose() }
        [pscustomobject]@{ Key = $key; Certificate = $certificate }
    }

    function New-TestReceipt {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'It builds a receipt object and throwaway certificates in memory.')]
        param([switch]$WithEndorsement, [switch]$WithClaims)

        $notBefore = [datetimeoffset]::UtcNow.AddDays(-1)
        $notAfter = [datetimeoffset]::UtcNow.AddDays(1)
        $service = New-TestCertificateAuthority -Name 'Service' -NotBefore $notBefore -NotAfter $notAfter
        $endorser = $service
        $endorsement = @()
        if ($WithEndorsement) {
            $endorser = New-TestCertificateAuthority -Name 'Previous Service' -Issuer $service.Certificate -NotBefore $notBefore -NotAfter $notAfter
            $endorsement = @($endorser.Certificate.ExportCertificatePem())
        }
        $node = New-TestNodeCertificate -Issuer $endorser.Certificate -NotBefore $notBefore -NotAfter $notAfter
        $contents = [ordered]@{ message = 'synthetic' }
        $collection = 'subledger:0'
        $claims = @()
        $claimsDigest = [byte[]]::new(32)
        if ($WithClaims) {
            $secret = [byte[]](1..32)
            $hmac = [System.Security.Cryptography.HMACSHA256]::new($secret)
            try {
                $collectionDigest = $hmac.ComputeHash($script:Utf8.GetBytes($collection))
                $contentsText = ConvertTo-CanonicalJson -InputObject $contents
                $contentsDigest = $hmac.ComputeHash($script:Utf8.GetBytes($contentsText))
                $ledgerDigest = [System.Security.Cryptography.SHA256]::HashData([byte[]]($collectionDigest + $contentsDigest))
                $protocol = 'LedgerEntryV1'
                $claimDigest = [System.Security.Cryptography.SHA256]::HashData([byte[]]($script:Utf8.GetBytes($protocol) + $ledgerDigest))
                $count = [System.BitConverter]::GetBytes([int]1)
                $claimsDigest = [System.Security.Cryptography.SHA256]::HashData([byte[]]($count + $claimDigest))
            }
            finally { $hmac.Dispose() }
            $claims = @([ordered]@{
                    kind = 'LedgerEntry'
                    ledgerEntry = [ordered]@{
                        collectionId = $collection
                        contents = $contentsText
                        protocol = $protocol
                        secretKey = [System.Convert]::ToBase64String($secret)
                    }
                })
        }

        $leaf = [ordered]@{
            claimsDigest = Get-ByteHex -Bytes $claimsDigest
            commitEvidence = 'ce:1.2:' + ('a' * 64)
            writeSetDigest = Get-ByteHex -Bytes ([byte[]]@(1..32))
        }
        $nodePublicKey = [System.Security.Cryptography.X509Certificates.ECDsaCertificateExtensions]::GetECDsaPublicKey($node.Certificate)
        try { $nodeId = Get-ByteHex -Bytes ([System.Security.Cryptography.SHA256]::HashData($nodePublicKey.ExportSubjectPublicKeyInfo())) }
        finally { $nodePublicKey.Dispose() }
        $receipt = [ordered]@{
            cert = $node.Certificate.ExportCertificatePem()
            nodeId = $nodeId
            serviceEndorsements = $endorsement
            leafComponents = $leaf
            proof = @([ordered]@{ left = Get-ByteHex -Bytes ([byte[]]@(32..63)) })
            signature = ''
        }
        $root = Get-TestRootHash -Leaf (Get-TestLeafHash -Receipt $receipt) -Proof $receipt.proof
        $receipt.signature = [System.Convert]::ToBase64String($node.Key.SignHash($root, [System.Security.Cryptography.DSASignatureFormat]::Rfc3279DerSequence))
        $answer = [ordered]@{ receipt = $receipt; state = 'Ready'; transactionId = '1.2' }
        if ($WithClaims) { $answer['applicationClaims'] = $claims }
        [pscustomobject][ordered]@{
            Answer = $answer
            ServiceCertificatePem = $service.Certificate.ExportCertificatePem()
            ExpectedContents = $contents
            ExpectedCollectionId = $collection
            Service = $service
            Endorser = $endorser
            Node = $node
        }
    }
}

AfterAll {
    Remove-ModuleLoadedSince -Before $script:ModulesBefore -RepoRoot $script:RepoRoot
}

Describe 'the two Microsoft Learn receipt fixtures' {
    It 'reads <Id> with an EC public key of the documented curve' -ForEach $script:LearnCase {
        $document = Read-EvidenceJson -Path (Join-Path $script:FixtureDir $File)
        $certificate = [System.Security.Cryptography.X509Certificates.X509Certificate2]::CreateFromPem([string]$document['receipt']['cert'])
        $publicKey = $null
        try {
            $publicKey = [System.Security.Cryptography.X509Certificates.ECDsaCertificateExtensions]::GetECDsaPublicKey($certificate)
            $publicKey | Should -Not -BeNullOrEmpty
            $expectedOid = if ($Curve -ceq 'nistP256') { '1.2.840.10045.3.1.7' } else { '1.3.132.0.34' }
            $publicKey.ExportParameters($false).Curve.Oid.Value |
                Should -BeExactly $expectedOid
        }
        finally {
            if ($null -ne $publicKey) { $publicKey.Dispose() }
            $certificate.Dispose()
        }
        $document['receipt'].Contains('proof') | Should -BeTrue
        $document.Contains('applicationClaims') | Should -Be $Claims
    }

    It 'recomputes the leaf, Merkle root and node signature of <Id>' -ForEach $script:LearnCase {
        $document = Read-EvidenceJson -Path (Join-Path $script:FixtureDir $File)
        $receipt = $document['receipt']
        $expectedLeaf = Get-TestLeafHash -Receipt $receipt
        $expectedRoot = Get-TestRootHash -Leaf $expectedLeaf -Proof $receipt['proof']
        $result = InModuleScope LedgerAnchor -Parameters @{ Receipt = $receipt; ExpectedLeaf = $expectedLeaf; ExpectedRoot = $expectedRoot } {
            param($Receipt, $ExpectedLeaf, $ExpectedRoot)
            $leaf = Get-LedgerReceiptLeafHash -Receipt $Receipt
            $root = Get-LedgerReceiptRootHash -LeafHash $leaf -Proof $Receipt['proof']
            [pscustomobject]@{
                LeafMatches = [System.Linq.Enumerable]::SequenceEqual([byte[]]$leaf, [byte[]]$ExpectedLeaf)
                RootMatches = [System.Linq.Enumerable]::SequenceEqual([byte[]]$root, [byte[]]$ExpectedRoot)
                SignatureValid = Test-LedgerReceiptNodeSignature -Receipt $Receipt -RootHash $root
            }
        }
        $result.LeafMatches | Should -BeTrue
        $result.RootMatches | Should -BeTrue
        $result.SignatureValid | Should -BeTrue
    }

    It 'recomputes the LedgerEntry application-claims digest of the P-384 example' {
        $document = Read-EvidenceJson -Path (Join-Path $script:FixtureDir 'learn-receipt-p384-claims.json')
        $digest = InModuleScope LedgerAnchor -Parameters @{ Claims = $document['applicationClaims'] } {
            param($Claims)
            Get-LedgerClaimsDigest -Claims $Claims
        }
        $digest | Should -BeExactly $document['receipt']['leafComponents']['claimsDigest']
    }
}

Describe 'Test-LedgerReceipt: synthetic endorsement and mutation cases' {
    It 'accepts a directly endorsed P-256 node certificate' {
        $case = New-TestReceipt -WithClaims
        try {
            $result = Test-LedgerReceipt -Receipt $case.Answer -ServiceCertificatePem $case.ServiceCertificatePem -ExpectedContents $case.ExpectedContents -ExpectedCollectionId $case.ExpectedCollectionId
            $result.Valid | Should -BeTrue -Because $result.Reason
            $result.Reason | Should -BeExactly 'verified'
        }
        finally { $case.Node.Key.Dispose(); $case.Node.Certificate.Dispose(); $case.Service.Key.Dispose(); $case.Service.Certificate.Dispose() }
    }

    It 'accepts a service-endorsement chain, oldest to latest, and claims' {
        $case = New-TestReceipt -WithEndorsement -WithClaims
        try {
            $result = Test-LedgerReceipt -Receipt $case.Answer -ServiceCertificatePem $case.ServiceCertificatePem -ExpectedContents $case.ExpectedContents -ExpectedCollectionId $case.ExpectedCollectionId
            $result.Valid | Should -BeTrue -Because $result.Reason
            $result.Reason | Should -BeExactly 'verified'
        }
        finally { $case.Node.Key.Dispose(); $case.Node.Certificate.Dispose(); $case.Endorser.Key.Dispose(); $case.Endorser.Certificate.Dispose(); $case.Service.Key.Dispose(); $case.Service.Certificate.Dispose() }
    }

    It 'refuses a malformed proof before signature verification' {
        $case = New-TestReceipt
        try {
            $case.Answer['receipt']['proof'][0]['right'] = $case.Answer['receipt']['proof'][0]['left']
            $result = Test-LedgerReceipt -Receipt $case.Answer -ServiceCertificatePem $case.ServiceCertificatePem
            $result.Valid | Should -BeFalse
            $result.Reason | Should -BeExactly 'proof-invalid'
        }
        finally { $case.Node.Key.Dispose(); $case.Node.Certificate.Dispose(); $case.Service.Key.Dispose(); $case.Service.Certificate.Dispose() }
    }

    It 'refuses a malformed write-set digest, commit evidence and signature with distinct reasons' {
        $case = New-TestReceipt
        try {
            $badWriteSet = [ordered]@{}
            foreach ($key in $case.Answer.Keys) { $badWriteSet[$key] = $case.Answer[$key] }
            $badWriteSet['receipt'] = Read-EvidenceJson -Json (ConvertTo-CanonicalJson -InputObject $case.Answer['receipt'])
            $badWriteSet['receipt']['leafComponents']['writeSetDigest'] = 'not-hex'
            (Test-LedgerReceipt -Receipt $badWriteSet -ServiceCertificatePem $case.ServiceCertificatePem).Reason |
                Should -BeExactly 'write-set-digest-invalid'

            $badCommit = Read-EvidenceJson -Json (ConvertTo-CanonicalJson -InputObject $case.Answer)
            $badCommit['receipt']['leafComponents']['commitEvidence'] = 'changed'
            (Test-LedgerReceipt -Receipt $badCommit -ServiceCertificatePem $case.ServiceCertificatePem).Reason |
                Should -BeExactly 'commit-evidence-invalid'

            $badSignature = Read-EvidenceJson -Json (ConvertTo-CanonicalJson -InputObject $case.Answer)
            $badSignature['receipt']['signature'] = 'not base64'
            (Test-LedgerReceipt -Receipt $badSignature -ServiceCertificatePem $case.ServiceCertificatePem).Reason |
                Should -BeExactly 'signature-invalid'
        }
        finally { $case.Node.Key.Dispose(); $case.Node.Certificate.Dispose(); $case.Service.Key.Dispose(); $case.Service.Certificate.Dispose() }
    }

    It 'refuses changed application-claim contents and a collection mismatch' {
        $case = New-TestReceipt -WithClaims
        try {
            $changed = Read-EvidenceJson -Json (ConvertTo-CanonicalJson -InputObject $case.Answer)
            $changed['applicationClaims'][0]['ledgerEntry']['contents'] = '{"message":"other"}'
            (Test-LedgerReceipt -Receipt $changed -ServiceCertificatePem $case.ServiceCertificatePem -ExpectedContents $case.ExpectedContents -ExpectedCollectionId $case.ExpectedCollectionId).Reason |
                Should -BeExactly 'claims-digest-mismatch'
            (Test-LedgerReceipt -Receipt $case.Answer -ServiceCertificatePem $case.ServiceCertificatePem -ExpectedContents $case.ExpectedContents -ExpectedCollectionId 'other').Reason |
                Should -BeExactly 'collection-id-mismatch'
        }
        finally { $case.Node.Key.Dispose(); $case.Node.Certificate.Dispose(); $case.Service.Key.Dispose(); $case.Service.Certificate.Dispose() }
    }

    It 'refuses a node certificate that no supplied service certificate endorses' {
        $first = New-TestReceipt
        $other = New-TestReceipt
        try {
            $first.Service.Certificate.Thumbprint | Should -Not -BeExactly $other.Service.Certificate.Thumbprint
            $result = Test-LedgerReceipt -Receipt $first.Answer -ServiceCertificatePem $other.ServiceCertificatePem
            $result.Valid | Should -BeFalse -Because $result.Reason
            $result.Reason | Should -BeExactly 'endorsement-invalid'
        }
        finally {
            foreach ($case in @($first, $other)) { $case.Node.Key.Dispose(); $case.Node.Certificate.Dispose(); $case.Service.Key.Dispose(); $case.Service.Certificate.Dispose() }
        }
    }
}
