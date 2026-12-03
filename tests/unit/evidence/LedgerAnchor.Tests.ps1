#Requires -Version 7.4
#Requires -Modules Pester

BeforeAll {
    . (Join-Path $PSScriptRoot 'EvidenceBundle.Support.ps1')
    $script:RepoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..' '..' '..')).Path
    $script:LibDir = Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'lib'
    $script:SamplePath = Join-Path $script:RepoRoot 'tests' 'evidence' 'fixtures' 'bundle' 'run.sample.json'
    $script:ModulePath = Join-Path $script:LibDir 'LedgerAnchor.psm1'
    $script:StagePath = Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'stage-modules' 'score' 'ledger-anchor.ps1'
    $script:DescriptorPath = Join-Path $script:RepoRoot 'src' 'manifests' 'catalog' 'stage-modules' 'score' 'ledger-anchor.json'
    $script:DescriptorSchemaPath = Join-Path $script:RepoRoot 'src' 'manifests' 'schema' 'stage-module-descriptor.schema.json'
    $script:ModulesBefore = @(Get-Module -All | ForEach-Object { $_.Name })
    Import-Module (Join-Path $script:LibDir 'EvidenceCommon.psm1')
    Import-Module (Join-Path $script:LibDir 'EvidenceBundle.psm1')
    Import-Module (Join-Path $script:LibDir 'ScanQuery.psm1')
    Import-Module $script:ModulePath -ErrorAction Stop
    $script:Utf8 = [System.Text.UTF8Encoding]::new($false)

    function New-TestClient {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'It creates an in-memory test client.')]
        param([string]$LedgerName = 'ledger-example')
        $client = [System.Net.Http.HttpClient]::new()
        $client.BaseAddress = [uri]('https://' + $LedgerName + '.confidential-ledger.azure.com/')
        $client.Timeout = [timespan]::FromSeconds(10)
        $client
    }

    function New-TestBundleDirectory {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'It creates a test directory under TestDrive.')]
        param([Parameter(Mandatory)][string]$Name)
        $root = Join-Path $TestDrive $Name
        [void][System.IO.Directory]::CreateDirectory($root)
        $run = Initialize-EvidenceRunSample -Directory $root -SamplePath $script:SamplePath
        $out = Join-Path $root 'bundle'
        $null = New-EvidenceBundle -Run $run -OutDir $out
        $out
    }

    function Get-LedgerSidecar {
        param([Parameter(Mandatory)][string]$BundleDir)
        Read-EvidenceJson -Path (Get-EvidencePath -Name LedgerFile -BaseDirectory $BundleDir)
    }

    function New-TestAnchorContext {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'It creates a test directory under TestDrive.')]
        param([Parameter(Mandatory)][string]$Name)
        $root = Join-Path $TestDrive $Name
        [void][System.IO.Directory]::CreateDirectory($root)
        $run = Initialize-EvidenceRunSample -Directory $root -SamplePath $script:SamplePath
        $bundle = Get-EvidencePath -Name BundleDirectory -BaseDirectory $root
        $null = New-EvidenceBundle -Run $run -OutDir $bundle
        [pscustomobject]@{
            RunId = $run['Id']
            CellType = $run['CellType']
            ArtifactsDir = $root
            SubscriptionId = '00000000-0000-0000-0000-000000000001'
            DeadlineUtc = [datetimeoffset]::UtcNow.AddMinutes(10)
            Manifest = [pscustomobject]@{
                spec = [pscustomobject]@{
                    evidence = [pscustomobject]@{ ledger = [pscustomobject]@{ name = 'ledger-example'; collectionId = 'collection-1' } }
                }
            }
        }
    }

    function New-ReadyReceipt {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'It creates an object in memory.')]
        param([Parameter(Mandatory)][object]$Entry, [string]$TransactionId = '1.1')
        [pscustomobject][ordered]@{
            state = 'Ready'
            transactionId = $TransactionId
            applicationClaims = @([ordered]@{
                    kind = 'LedgerEntry'
                    ledgerEntry = [ordered]@{
                        collectionId = 'collection-1'
                        contents = (ConvertTo-CanonicalJson -InputObject $Entry)
                        protocol = 'LedgerEntryV1'
                        secretKey = [System.Convert]::ToBase64String([byte[]](1..32))
                    }
                })
            receipt = [ordered]@{ cert = 'certificate'; leafComponents = @{}; proof = @(); signature = 'signature' }
        }
    }

    function Get-LedgerTestError {
        param([Parameter(Mandatory)][scriptblock]$Script)
        try { $null = & $Script }
        catch { return $_ }
        $null
    }

    function New-TestLedgerError {
        # What the module throws, for a mock that stands in for the function that throws it: the error record with the id that the callers read (a mock body does not see the private helpers of the module).
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'It builds an error record in memory.')]
        param([Parameter(Mandatory)][string]$ErrorId)
        [System.Management.Automation.ErrorRecord]::new([System.InvalidOperationException]::new('synthetic ledger failure'), $ErrorId, [System.Management.Automation.ErrorCategory]::InvalidData, $null)
    }

    function New-TestCertificateAuthority {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'It creates a throwaway certificate in memory for a test.')]
        param([Parameter(Mandatory)][string]$Name)
        $key = [System.Security.Cryptography.ECDsa]::Create([System.Security.Cryptography.ECCurve+NamedCurves]::nistP256)
        $request = [System.Security.Cryptography.X509Certificates.CertificateRequest]::new(
            [System.Security.Cryptography.X509Certificates.X500DistinguishedName]::new("CN=$Name"),
            $key,
            [System.Security.Cryptography.HashAlgorithmName]::SHA256)
        $request.CertificateExtensions.Add([System.Security.Cryptography.X509Certificates.X509BasicConstraintsExtension]::new($true, $false, 0, $true))
        $request.CertificateExtensions.Add([System.Security.Cryptography.X509Certificates.X509KeyUsageExtension]::new(
                [System.Security.Cryptography.X509Certificates.X509KeyUsageFlags]::KeyCertSign -bor [System.Security.Cryptography.X509Certificates.X509KeyUsageFlags]::DigitalSignature,
                $true))
        $certificate = $request.CreateSelfSigned([datetimeoffset]::UtcNow.AddDays(-1), [datetimeoffset]::UtcNow.AddDays(1))
        [pscustomobject]@{ Key = $key; Certificate = $certificate }
    }
}

AfterAll {
    Remove-ModuleLoadedSince -Before $script:ModulesBefore -RepoRoot $script:RepoRoot
}

Describe 'Add-LedgerEntry: canonical generic writes and bounds' {
    BeforeEach {
        Mock Invoke-LedgerRequest { throw 'unexpected ledger request' } -ModuleName LedgerAnchor
    }

    It 'posts the canonical contents and supplied tags without requiring a bundle' {
        Mock Invoke-LedgerRequest {
            [pscustomobject]@{ StatusCode = 200; Body = '{"transactionId":"1.2","collectionId":"collection-1","tags":["drill-1"]}' }
        } -ModuleName LedgerAnchor -ParameterFilter {
            $Method -ceq 'POST' -and $Path -ceq '/app/transactions' -and
            (Read-EvidenceJson -Json $Body)['contents'] -ceq '{"a":1,"z":"value"}' -and
            (Read-EvidenceJson -Json $Body)['collectionId'] -ceq 'collection-1'
        }
        $client = New-TestClient
        try {
            $result = Add-LedgerEntry -Client $client -CollectionId 'collection-1' -Contents @{ z = 'value'; a = 1 } -Tags @('drill-1')
            $result.TransactionId | Should -BeExactly '1.2'
            Should -Invoke Invoke-LedgerRequest -ModuleName LedgerAnchor -Times 1 -Exactly
        }
        finally { $client.Dispose() }
    }

    It 'accepts exactly 8192 canonical content bytes' {
        $text = ([string][char]0x22) + ('a' * 8190) + ([string][char]0x22)
        Mock Invoke-LedgerRequest { [pscustomobject]@{ StatusCode = 200; Body = '{"transactionId":"1.1"}' } } -ModuleName LedgerAnchor -ParameterFilter { $Method -ceq 'POST' }
        $client = New-TestClient
        try { (Add-LedgerEntry -Client $client -CollectionId 'collection-1' -Contents $text).TransactionId | Should -BeExactly '1.1' }
        finally { $client.Dispose() }
    }

    It 'throws LedgerEntryTooLarge for 8193 bytes before a request' {
        $text = ([string][char]0x22) + ('a' * 8191) + ([string][char]0x22)
        $client = New-TestClient
        try {
            $errorRecord = Get-LedgerTestError { Add-LedgerEntry -Client $client -CollectionId 'collection-1' -Contents $text }
            $errorRecord.FullyQualifiedErrorId | Should -BeExactly 'LedgerEntryTooLarge'
            Should -Invoke Invoke-LedgerRequest -ModuleName LedgerAnchor -Times 0 -Exactly
        }
        finally { $client.Dispose() }
    }

    It 'refuses invalid JSON text before a request' {
        $client = New-TestClient
        try {
            (Get-LedgerTestError { Add-LedgerEntry -Client $client -CollectionId 'collection-1' -Contents '{bad' }).FullyQualifiedErrorId |
                Should -BeExactly 'LedgerContentsInvalid'
            Should -Invoke Invoke-LedgerRequest -ModuleName LedgerAnchor -Times 0 -Exactly
        }
        finally { $client.Dispose() }
    }

    It 'allows five tags and refuses six, a 64-character tag or a forbidden character' {
        Mock Invoke-LedgerRequest { [pscustomobject]@{ StatusCode = 200; Body = '{"transactionId":"1.1"}' } } -ModuleName LedgerAnchor -ParameterFilter { $Method -ceq 'POST' }
        $client = New-TestClient
        try {
            Add-LedgerEntry -Client $client -CollectionId 'collection-1' -Contents @{} -Tags @('a', 'b', 'c', 'd', 'e') | Should -Not -BeNullOrEmpty
            foreach ($tags in @(@('1', '2', '3', '4', '5', '6'), @('a' * 64), @('bad tag'))) {
                $errorRecord = Get-LedgerTestError { Add-LedgerEntry -Client $client -CollectionId 'collection-1' -Contents @{} -Tags $tags }
                $errorRecord.FullyQualifiedErrorId | Should -BeExactly 'LedgerTagInvalid'
            }
            Should -Invoke Invoke-LedgerRequest -ModuleName LedgerAnchor -Times 1 -Exactly
        }
        finally { $client.Dispose() }
    }

    It 'refuses a collection id over 256 UTF-8 bytes before a request' {
        $client = New-TestClient
        try {
            (Get-LedgerTestError { Add-LedgerEntry -Client $client -CollectionId ('a' * 257) -Contents @{} }).FullyQualifiedErrorId |
                Should -BeExactly 'LedgerCollectionIdInvalid'
            Should -Invoke Invoke-LedgerRequest -ModuleName LedgerAnchor -Times 0 -Exactly
        }
        finally { $client.Dispose() }
    }

    It 'posts nothing under -WhatIf' {
        $client = New-TestClient
        try { $null = Add-LedgerEntry -Client $client -CollectionId 'collection-1' -Contents @{} -WhatIf }
        finally { $client.Dispose() }
        Should -Invoke Invoke-LedgerRequest -ModuleName LedgerAnchor -Times 0 -Exactly
    }

    It 'maps capacity and policy 400 answers and never retries a failed write' -ForEach @(
        @{ Code = 'EntrySizeCapacityExceeded'; Expected = 'EntrySizeCapacityExceeded' }
        @{ Code = 'CollectionCapacityExceeded'; Expected = 'CollectionCapacityExceeded' }
        @{ Code = 'TagCapacityExceeded'; Expected = 'TagCapacityExceeded' }
        @{ Code = 'NotAllowed'; Expected = 'NotAllowed' }
    ) {
        Mock Invoke-LedgerRequest { [pscustomobject]@{ StatusCode = 400; Body = ('{"error":{"code":"' + $Code + '"}}') } } -ModuleName LedgerAnchor -ParameterFilter { $Method -ceq 'POST' }
        $client = New-TestClient
        try {
            (Get-LedgerTestError { Add-LedgerEntry -Client $client -CollectionId 'collection-1' -Contents @{} }).FullyQualifiedErrorId |
                Should -BeExactly $Expected
            Should -Invoke Invoke-LedgerRequest -ModuleName LedgerAnchor -Times 1 -Exactly
        }
        finally { $client.Dispose() }
    }
    It 'types a 401 and a 403 answer with the HTTP status from the status alone and never retries a refused write' -ForEach @(
        @{ Status = 401; Expected = 'LedgerUnauthorized'; Answer = '{"error":{"code":"Unauthorized"}}' }
        @{ Status = 403; Expected = 'LedgerForbidden'; Answer = '{"error":{"code":"Forbidden"}}' }
        @{ Status = 403; Expected = 'LedgerForbidden'; Answer = '<html>gateway refusal</html>' }
    ) {
        Mock Invoke-LedgerRequest { [pscustomobject]@{ StatusCode = $Status; Body = $Answer } } -ModuleName LedgerAnchor -ParameterFilter { $Method -ceq 'POST' }
        $client = New-TestClient
        try {
            $thrown = Get-LedgerTestError { Add-LedgerEntry -Client $client -CollectionId 'collection-1' -Contents @{} }
            $thrown.FullyQualifiedErrorId | Should -BeExactly $Expected
            $thrown.Exception.Data['StatusCode'] | Should -Be $Status
            Should -Invoke Invoke-LedgerRequest -ModuleName LedgerAnchor -Times 1 -Exactly
        }
        finally { $client.Dispose() }
    }

    It 'carries the status of any other refused write in the typed error' {
        Mock Invoke-LedgerRequest { [pscustomobject]@{ StatusCode = 503; Body = '{}' } } -ModuleName LedgerAnchor -ParameterFilter { $Method -ceq 'POST' }
        $client = New-TestClient
        try {
            $thrown = Get-LedgerTestError { Add-LedgerEntry -Client $client -CollectionId 'collection-1' -Contents @{} }
            $thrown.FullyQualifiedErrorId | Should -BeExactly 'LedgerRequestFailed'
            $thrown.Exception.Data['StatusCode'] | Should -Be 503
        }
        finally { $client.Dispose() }
    }
}

Describe 'the generic ledger reads' {
    It 'adds the bearer token and the api-version through the one request helper without returning either in output' {
        Mock Get-LedgerAccessToken { 'marker-token-that-must-not-escape' } -ModuleName LedgerAnchor
        Mock Send-LedgerHttpRequest {
            if ($PSBoundParameters.ContainsKey('Body')) { throw 'GET unexpectedly bound a body' }
            [pscustomobject]@{ StatusCode = 200; Body = '{"value":[]}' }
        } -ModuleName LedgerAnchor -ParameterFilter {
            $Authorization -ceq 'Bearer marker-token-that-must-not-escape' -and
            $Uri.AbsoluteUri.Contains('api-version=2026-02-23')
        }
        Mock Send-LedgerHttpRequest { throw 'unexpected request arguments' } -ModuleName LedgerAnchor
        $client = New-TestClient
        try {
            $result = Invoke-LedgerRequest -Client $client -Method GET -Path '/app/transactions' -Query @{ tag = 'drill-1' }
            $result.StatusCode | Should -Be 200
            ($result | ConvertTo-Json -Depth 5) | Should -Not -Match 'marker-token'
            Should -Invoke Send-LedgerHttpRequest -ModuleName LedgerAnchor -Times 1 -Exactly
        }
        finally { $client.Dispose() }
    }

    It 'polls Wait-LedgerCommit until Committed' {
        $script:CommitRead = 0
        Mock Get-LedgerNowUtc { [datetime]::Parse('2026-01-01T00:00:00Z').ToUniversalTime().AddSeconds($script:CommitRead) } -ModuleName LedgerAnchor
        Mock Wait-LedgerDelay { $script:CommitRead++ } -ModuleName LedgerAnchor
        Mock Invoke-LedgerRequest {
            $script:CommitRead++
            if ($script:CommitRead -le 2) { [pscustomobject]@{ StatusCode = 200; Body = '{"state":"Pending"}' } }
            else { [pscustomobject]@{ StatusCode = 200; Body = '{"state":"Committed"}' } }
        } -ModuleName LedgerAnchor -ParameterFilter { $Path -eq '/app/transactions/1.1/status' }
        Mock Invoke-LedgerRequest { throw 'unexpected path' } -ModuleName LedgerAnchor
        $client = New-TestClient
        try { (Wait-LedgerCommit -Client $client -TransactionId '1.1' -TimeoutSeconds 5).State | Should -BeExactly 'Committed' }
        finally { $client.Dispose() }
        Should -Invoke Invoke-LedgerRequest -ModuleName LedgerAnchor -Times 2 -Exactly
    }

    It 'retries a Loading receipt and returns the parsed Ready answer' {
        $script:ReceiptRead = 0
        Mock Get-LedgerNowUtc { [datetime]::Parse('2026-01-01T00:00:00Z').ToUniversalTime().AddSeconds($script:ReceiptRead) } -ModuleName LedgerAnchor
        Mock Wait-LedgerDelay { $script:ReceiptRead++ } -ModuleName LedgerAnchor
        Mock Invoke-LedgerRequest {
            $script:ReceiptRead++
            if ($script:ReceiptRead -le 1) { [pscustomobject]@{ StatusCode = 202; Body = '{"state":"Loading"}' } }
            else { [pscustomobject]@{ StatusCode = 200; Body = '{"state":"Ready","transactionId":"1.1","receipt":{"signature":"x"}}' } }
        } -ModuleName LedgerAnchor -ParameterFilter { $Path -eq '/app/transactions/1.1/receipt' }
        Mock Invoke-LedgerRequest { throw 'unexpected path' } -ModuleName LedgerAnchor
        $client = New-TestClient
        try { (Get-LedgerReceipt -Client $client -TransactionId '1.1' -TimeoutSeconds 5).state | Should -BeExactly 'Ready' }
        finally { $client.Dispose() }
        Should -Invoke Invoke-LedgerRequest -ModuleName LedgerAnchor -Times 2 -Exactly
    }

    It 'returns no entry for no match and no more than First entries for a tag lookup' {
        Mock Invoke-LedgerRequest { [pscustomobject]@{ StatusCode = 200; Body = '{"value":[]}' } } -ModuleName LedgerAnchor -ParameterFilter { $Query.tag -ceq 'missing' }
        Mock Invoke-LedgerRequest {
            [pscustomobject]@{ StatusCode = 200; Body = '{"value":[{"transactionId":"1.1","collectionId":"collection-1","contents":"{\"a\":1}"},{"transactionId":"1.2","collectionId":"collection-1","contents":"{\"a\":2}"}]}' }
        } -ModuleName LedgerAnchor -ParameterFilter { $Query.tag -ceq 'drill-1' -and $Query.maxPageSize -eq 2 }
        Mock Invoke-LedgerRequest { throw 'unexpected tag query' } -ModuleName LedgerAnchor
        $client = New-TestClient
        try {
            @(Find-LedgerEntryByTag -Client $client -Tag 'missing').Count | Should -Be 0
            $rows = @(Find-LedgerEntryByTag -Client $client -Tag 'drill-1' -CollectionId 'collection-1' -First 2)
            $rows.Count | Should -Be 2
            $rows[0].TransactionId | Should -BeExactly '1.1'
            $rows[0].Contents['a'] | Should -Be 1
        }
        finally { $client.Dispose() }
    }

    It 'types a refused tag lookup with its HTTP status and keeps the pinned error id' -ForEach @(
        @{ Status = 401 }
        @{ Status = 403 }
        @{ Status = 503 }
    ) {
        Mock Invoke-LedgerRequest { [pscustomobject]@{ StatusCode = $Status; Body = '<html>refused</html>' } } -ModuleName LedgerAnchor
        $client = New-TestClient
        try {
            $thrown = Get-LedgerTestError { Find-LedgerEntryByTag -Client $client -Tag 'drill-1' -CollectionId 'collection-1' }
            $thrown.FullyQualifiedErrorId | Should -BeExactly 'LedgerTagLookupFailed'
            $thrown.Exception.Data['StatusCode'] | Should -Be $Status
        }
        finally { $client.Dispose() }
    }
}

Describe 'the pinned TLS trust' {
    It 'accepts the pinned root and rejects a different root or a host-name mismatch' {
        $case = New-TestCertificateAuthority -Name 'Pinned Service'
        $other = New-TestCertificateAuthority -Name 'Other Service'
        try {
            $result = InModuleScope LedgerAnchor -Parameters @{ Pinned = $case.Certificate.ExportCertificatePem(); Certificate = $case.Certificate; Other = $other.Certificate; Errors = [System.Net.Security.SslPolicyErrors]::RemoteCertificateChainErrors } {
                param($Pinned, $Certificate, $Other, $Errors)
                [pscustomobject]@{
                    Pinned = Test-LedgerServerCertificate -Certificate $Certificate -PinnedCertificatePem $Pinned -Errors $Errors
                    Other = Test-LedgerServerCertificate -Certificate $Other -PinnedCertificatePem $Pinned -Errors $Errors
                    NameMismatch = Test-LedgerServerCertificate -Certificate $Certificate -PinnedCertificatePem $Pinned -Errors ([System.Net.Security.SslPolicyErrors]::RemoteCertificateNameMismatch)
                }
            }
            $result.Pinned | Should -BeTrue
            $result.Other | Should -BeFalse
            $result.NameMismatch | Should -BeFalse
        }
        finally { $case.Key.Dispose(); $case.Certificate.Dispose(); $other.Key.Dispose(); $other.Certificate.Dispose() }
    }
}

Describe 'New-LedgerAnchor: fail-closed, write-ahead and idempotent' {
    BeforeEach {
        Mock Get-LedgerNowUtc { [datetime]::Parse('2026-01-02T03:04:05Z').ToUniversalTime() } -ModuleName LedgerAnchor
        Mock Get-LedgerReceipt { New-ReadyReceipt -Entry ([ordered]@{ schema = 'forge.evidence-anchor/1'; drillId = 'synthetic-drill-001'; bundleSha256 = ('0' * 64); bundleBytes = 1; createdAt = '2026-01-02T03:04:05Z' }) } -ModuleName LedgerAnchor
        Mock Test-LedgerReceipt { [pscustomobject]@{ Valid = $true; Reason = 'verified' } } -ModuleName LedgerAnchor
    }

    It 'looks up before POST, writes pending before acceptance and returns anchored only after verification' {
        Mock Find-LedgerEntryByTag { @() } -ModuleName LedgerAnchor
        Mock Add-LedgerEntry {
            $sidecar = Get-EvidencePath -Name LedgerFile -BaseDirectory $script:CurrentBundle
            [System.IO.File]::Exists($sidecar) | Should -BeTrue
            (Read-EvidenceJson -Path $sidecar)['state'] | Should -BeExactly 'pending'
            [pscustomobject]@{ TransactionId = '1.1'; CollectionId = $CollectionId; Tags = $Tags }
        } -ModuleName LedgerAnchor
        Mock Wait-LedgerCommit { [pscustomobject]@{ TransactionId = '1.1'; State = 'Committed' } } -ModuleName LedgerAnchor
        $bundle = New-TestBundleDirectory -Name 'anchor-first'
        $script:CurrentBundle = $bundle
        $client = New-TestClient
        try {
            $result = New-LedgerAnchor -BundleDir $bundle -Client $client -CollectionId 'collection-1' -ServiceCertificatePem 'service-pem'
            $result.State | Should -BeExactly 'anchored'
            $sidecar = Get-LedgerSidecar -BundleDir $bundle
            $sidecar['state'] | Should -BeExactly 'anchored'
            $sidecar['transactionId'] | Should -BeExactly '1.1'
            $sidecar['entry']['drillId'] | Should -Not -BeNullOrEmpty
            Should -Invoke Add-LedgerEntry -ModuleName LedgerAnchor -Times 1 -Exactly
        }
        finally { $client.Dispose(); Remove-Item Variable:script:CurrentBundle -ErrorAction SilentlyContinue }
    }

    It 'never writes a second entry on an anchored rerun' {
        Mock Find-LedgerEntryByTag { @() } -ModuleName LedgerAnchor
        Mock Add-LedgerEntry { [pscustomobject]@{ TransactionId = '1.1'; CollectionId = $CollectionId; Tags = $Tags } } -ModuleName LedgerAnchor
        Mock Wait-LedgerCommit { [pscustomobject]@{ TransactionId = '1.1'; State = 'Committed' } } -ModuleName LedgerAnchor
        $bundle = New-TestBundleDirectory -Name 'anchor-twice'
        $client = New-TestClient
        try {
            (New-LedgerAnchor -BundleDir $bundle -Client $client -CollectionId 'collection-1' -ServiceCertificatePem 'service-pem').State | Should -BeExactly 'anchored'
            (New-LedgerAnchor -BundleDir $bundle -Client $client -CollectionId 'collection-1' -ServiceCertificatePem 'service-pem').State | Should -BeExactly 'anchored'
            Should -Invoke Add-LedgerEntry -ModuleName LedgerAnchor -Times 1 -Exactly
            Should -Invoke Find-LedgerEntryByTag -ModuleName LedgerAnchor -Times 1 -Exactly
        }
        finally { $client.Dispose() }
    }

    It 'refuses a rejected tag lookup before any POST and writes a failed sidecar' {
        Mock Find-LedgerEntryByTag { throw 'tags are rejected' } -ModuleName LedgerAnchor
        Mock Add-LedgerEntry { throw 'must not post' } -ModuleName LedgerAnchor
        $bundle = New-TestBundleDirectory -Name 'anchor-tags-refused'
        $client = New-TestClient
        try {
            $result = New-LedgerAnchor -BundleDir $bundle -Client $client -CollectionId 'collection-1' -ServiceCertificatePem 'service-pem'
            $result.State | Should -BeExactly 'failed'
            $result.Detail | Should -BeExactly 'ledger-tags-unavailable'
            (Get-LedgerSidecar -BundleDir $bundle)['state'] | Should -BeExactly 'failed'
            Should -Invoke Add-LedgerEntry -ModuleName LedgerAnchor -Times 0 -Exactly
        }
        finally { $client.Dispose() }
    }

    It 'writes failed, posts nothing and names the refusal when the tag lookup answers 401 or 403, and lets exactly one later run write' -ForEach @(
        @{ Status = 401; Code = 'LedgerUnauthorized'; Detail = 'ledger-unauthorized' }
        @{ Status = 403; Code = 'LedgerForbidden'; Detail = 'ledger-forbidden' }
    ) {
        Mock Wait-LedgerCommit { [pscustomobject]@{ TransactionId = '1.1'; State = 'Committed' } } -ModuleName LedgerAnchor
        Mock Invoke-LedgerRequest { throw 'unexpected ledger request' } -ModuleName LedgerAnchor
        Mock Invoke-LedgerRequest { [pscustomobject]@{ StatusCode = $Status; Body = '<html>gateway refusal</html>' } } -ModuleName LedgerAnchor -ParameterFilter { $Method -ceq 'GET' }
        $bundle = New-TestBundleDirectory -Name ('anchor-lookup-denied-' + $Status)
        $client = New-TestClient
        try {
            $result = New-LedgerAnchor -BundleDir $bundle -Client $client -CollectionId 'collection-1' -ServiceCertificatePem 'service-pem'
            $result.State | Should -BeExactly 'failed'
            $result.Detail | Should -BeExactly $Detail
            $sidecar = Get-LedgerSidecar -BundleDir $bundle
            $sidecar['state'] | Should -BeExactly 'failed'
            $sidecar['error']['code'] | Should -BeExactly $Code
            (Test-LedgerAnchor -BundleDir $bundle).Detail | Should -BeExactly $Code
            Should -Invoke Invoke-LedgerRequest -ModuleName LedgerAnchor -Times 0 -Exactly -ParameterFilter { $Method -ceq 'POST' }

            Mock Invoke-LedgerRequest { [pscustomobject]@{ StatusCode = 200; Body = '{"value":[]}' } } -ModuleName LedgerAnchor -ParameterFilter { $Method -ceq 'GET' }
            Mock Invoke-LedgerRequest { [pscustomobject]@{ StatusCode = 200; Body = '{"transactionId":"1.1"}' } } -ModuleName LedgerAnchor -ParameterFilter { $Method -ceq 'POST' }
            $later = New-LedgerAnchor -BundleDir $bundle -Client $client -CollectionId 'collection-1' -ServiceCertificatePem 'service-pem'
            $later.State | Should -BeExactly 'anchored'
            Should -Invoke Invoke-LedgerRequest -ModuleName LedgerAnchor -Times 1 -Exactly -ParameterFilter { $Method -ceq 'POST' }
        }
        finally { $client.Dispose() }
    }

    It 'keeps any other failed tag lookup as tags unavailable' {
        Mock Invoke-LedgerRequest { throw 'unexpected ledger request' } -ModuleName LedgerAnchor
        Mock Invoke-LedgerRequest { [pscustomobject]@{ StatusCode = 503; Body = '{}' } } -ModuleName LedgerAnchor -ParameterFilter { $Method -ceq 'GET' }
        $bundle = New-TestBundleDirectory -Name 'anchor-lookup-unavailable'
        $client = New-TestClient
        try {
            $result = New-LedgerAnchor -BundleDir $bundle -Client $client -CollectionId 'collection-1' -ServiceCertificatePem 'service-pem'
            $result.State | Should -BeExactly 'failed'
            $result.Detail | Should -BeExactly 'ledger-tags-unavailable'
            (Get-LedgerSidecar -BundleDir $bundle)['error']['code'] | Should -BeExactly 'ledger-tags-unavailable'
            Should -Invoke Invoke-LedgerRequest -ModuleName LedgerAnchor -Times 0 -Exactly -ParameterFilter { $Method -ceq 'POST' }
        }
        finally { $client.Dispose() }
    }

    It 'writes failed and posts nothing when no access token can be had for the tag lookup' {
        Mock Get-LedgerAccessToken { throw (New-TestLedgerError -ErrorId 'LedgerAccessTokenUnavailable') } -ModuleName LedgerAnchor
        Mock Send-LedgerHttpRequest { throw 'a request must not leave without a token' } -ModuleName LedgerAnchor
        Mock Add-LedgerEntry { throw 'must not post' } -ModuleName LedgerAnchor
        $bundle = New-TestBundleDirectory -Name 'anchor-lookup-no-token'
        $client = New-TestClient
        try {
            $result = New-LedgerAnchor -BundleDir $bundle -Client $client -CollectionId 'collection-1' -ServiceCertificatePem 'service-pem'
            $result.State | Should -BeExactly 'failed'
            $result.Detail | Should -BeExactly 'ledger-token-unavailable'
            $sidecar = Get-LedgerSidecar -BundleDir $bundle
            $sidecar['state'] | Should -BeExactly 'failed'
            $sidecar['error']['code'] | Should -BeExactly 'LedgerAccessTokenUnavailable'
            Should -Invoke Send-LedgerHttpRequest -ModuleName LedgerAnchor -Times 0 -Exactly
            Should -Invoke Add-LedgerEntry -ModuleName LedgerAnchor -Times 0 -Exactly
        }
        finally { $client.Dispose() }
    }

    It 'returns conflict and keeps an existing sidecar when the tag already names another hash' {
        Mock Add-LedgerEntry { throw 'must not post' } -ModuleName LedgerAnchor
        $bundle = New-TestBundleDirectory -Name 'anchor-conflict'
        $document = Read-EvidenceJson -Path (Join-Path $bundle 'bundle.json')
        Mock Find-LedgerEntryByTag {
            @([pscustomobject]@{
                    TransactionId = '9.1'
                    CollectionId = 'collection-1'
                    Contents = [ordered]@{ schema = 'forge.evidence-anchor/1'; drillId = $document['run']['id']; bundleSha256 = ('f' * 64); bundleBytes = 1; createdAt = '2026-01-02T03:04:05Z' }
                })
        } -ModuleName LedgerAnchor
        $client = New-TestClient
        try {
            $before = Get-EvidenceTreeSnapshot -Directory $bundle
            $result = New-LedgerAnchor -BundleDir $bundle -Client $client -CollectionId 'collection-1' -ServiceCertificatePem 'service-pem'
            $result.State | Should -BeExactly 'conflict'
            $result.Detail | Should -BeExactly 'ledger-anchor-conflict'
            (Get-EvidenceTreeSnapshot -Directory $bundle) | Should -BeExactly $before
            Should -Invoke Add-LedgerEntry -ModuleName LedgerAnchor -Times 0 -Exactly
        }
        finally { $client.Dispose() }
    }

    It 'adopts a late-visible matching entry without POST' {
        $bundle = New-TestBundleDirectory -Name 'anchor-late-visible'
        $bundleObject = Read-EvidenceJson -Path (Join-Path $bundle 'bundle.json')
        $entry = [ordered]@{
            schema = 'forge.evidence-anchor/1'
            drillId = $bundleObject['run']['id']
            bundleSha256 = Get-EvidenceHash -Path (Join-Path $bundle 'bundle.json')
            bundleBytes = [long](Get-Item -LiteralPath (Join-Path $bundle 'bundle.json')).Length
            createdAt = '2026-01-02T03:04:05Z'
        }
        $script:LookupCount = 0
        $script:AnchorNow = [datetime]::Parse('2026-01-02T03:04:05Z').ToUniversalTime()
        Mock Get-LedgerNowUtc { $script:AnchorNow } -ModuleName LedgerAnchor
        Mock Wait-LedgerDelay { $script:AnchorNow = $script:AnchorNow.AddSeconds(1) } -ModuleName LedgerAnchor
        Mock Find-LedgerEntryByTag {
            $script:LookupCount++
            if ($script:LookupCount -lt 2) { return @() }
            @([pscustomobject]@{ TransactionId = '2.1'; CollectionId = 'collection-1'; Contents = $entry })
        } -ModuleName LedgerAnchor
        Mock Add-LedgerEntry { throw 'connection dropped after acceptance' } -ModuleName LedgerAnchor
        Mock Get-LedgerReceipt { New-ReadyReceipt -Entry $entry -TransactionId '2.1' } -ModuleName LedgerAnchor
        Mock Wait-LedgerCommit { [pscustomobject]@{ TransactionId = '2.1'; State = 'Committed' } } -ModuleName LedgerAnchor
        $client = New-TestClient
        try {
            $first = New-LedgerAnchor -BundleDir $bundle -Client $client -CollectionId 'collection-1' -ServiceCertificatePem 'service-pem' -SettleSeconds 5
            $first.State | Should -BeExactly 'failed'
            (Get-LedgerSidecar -BundleDir $bundle)['state'] | Should -BeExactly 'pending'
            $result = New-LedgerAnchor -BundleDir $bundle -Client $client -CollectionId 'collection-1' -ServiceCertificatePem 'service-pem' -SettleSeconds 5
            $result.State | Should -BeExactly 'anchored'
            Should -Invoke Add-LedgerEntry -ModuleName LedgerAnchor -Times 1 -Exactly
            $script:LookupCount | Should -BeGreaterOrEqual 2
        }
        finally { $client.Dispose() }
    }

    It 'keeps pending and posts nothing when a restart cannot find the accepted entry before the settle bound' {
        $bundle = New-TestBundleDirectory -Name 'anchor-indeterminate'
        $bundlePath = Join-Path $bundle 'bundle.json'
        $bundleObject = Read-EvidenceJson -Path $bundlePath
        $entry = [ordered]@{ schema = 'forge.evidence-anchor/1'; drillId = $bundleObject['run']['id']; bundleSha256 = Get-EvidenceHash -Path $bundlePath; bundleBytes = [long](Get-Item $bundlePath).Length; createdAt = '2026-01-02T03:04:05Z' }
        $pending = [ordered]@{ schema = 'forge.evidence-ledger/1'; state = 'pending'; ledger = [ordered]@{ name = 'ledger-example'; collectionId = 'collection-1' }; apiVersion = '2026-02-23'; subject = [ordered]@{ sha256 = $entry['bundleSha256']; bytes = $entry['bundleBytes'] }; entry = $entry; tags = @('drill-synthetic'); createdAt = '2026-01-02T03:04:05Z' }
        [void][System.IO.Directory]::CreateDirectory((Get-EvidencePath -Name SealDirectory -BaseDirectory $bundle))
        [System.IO.File]::WriteAllBytes((Get-EvidencePath -Name LedgerFile -BaseDirectory $bundle), (ConvertTo-CanonicalJson -InputObject $pending -AsBytes))
        $script:AnchorNow = [datetime]::Parse('2026-01-02T03:04:05Z').ToUniversalTime()
        Mock Get-LedgerNowUtc { $script:AnchorNow } -ModuleName LedgerAnchor
        Mock Wait-LedgerDelay { $script:AnchorNow = $script:AnchorNow.AddSeconds(2) } -ModuleName LedgerAnchor
        Mock Find-LedgerEntryByTag { @() } -ModuleName LedgerAnchor
        Mock Add-LedgerEntry { throw 'must not post on indeterminate restart' } -ModuleName LedgerAnchor
        $client = New-TestClient
        try {
            $result = New-LedgerAnchor -BundleDir $bundle -Client $client -CollectionId 'collection-1' -ServiceCertificatePem 'service-pem' -SettleSeconds 3
            $result.State | Should -BeExactly 'failed'
            $result.Detail | Should -BeExactly 'ledger-anchor-indeterminate'
            (Get-LedgerSidecar -BundleDir $bundle)['state'] | Should -BeExactly 'pending'
            Should -Invoke Add-LedgerEntry -ModuleName LedgerAnchor -Times 0 -Exactly
        }
        finally { $client.Dispose() }
    }

    It 'keeps pending after a transport failure that may have followed an accepted POST' {
        Mock Find-LedgerEntryByTag { @() } -ModuleName LedgerAnchor
        Mock Add-LedgerEntry { throw 'connection dropped' } -ModuleName LedgerAnchor
        $bundle = New-TestBundleDirectory -Name 'anchor-transport'
        $client = New-TestClient
        try {
            $result = New-LedgerAnchor -BundleDir $bundle -Client $client -CollectionId 'collection-1' -ServiceCertificatePem 'service-pem'
            $result.State | Should -BeExactly 'failed'
            (Get-LedgerSidecar -BundleDir $bundle)['state'] | Should -BeExactly 'pending'
        }
        finally { $client.Dispose() }
    }

    It 'writes failed for a refusal that proves the write did not occur' {
        Mock Find-LedgerEntryByTag { @() } -ModuleName LedgerAnchor
        Mock Add-LedgerEntry { $exception = [System.InvalidOperationException]::new('refused'); throw [System.Management.Automation.ErrorRecord]::new($exception, 'NotAllowed', [System.Management.Automation.ErrorCategory]::PermissionDenied, $null) } -ModuleName LedgerAnchor
        $bundle = New-TestBundleDirectory -Name 'anchor-refused'
        $client = New-TestClient
        try {
            $result = New-LedgerAnchor -BundleDir $bundle -Client $client -CollectionId 'collection-1' -ServiceCertificatePem 'service-pem'
            $result.State | Should -BeExactly 'failed'
            (Get-LedgerSidecar -BundleDir $bundle)['state'] | Should -BeExactly 'failed'
            (Get-LedgerSidecar -BundleDir $bundle)['error']['code'] | Should -BeExactly 'NotAllowed'
        }
        finally { $client.Dispose() }
    }
    It 'writes failed for a 401 or 403 through the real write path and lets exactly one later run write' -ForEach @(
        @{ Status = 401; Code = 'LedgerUnauthorized'; Detail = 'ledger-unauthorized' }
        @{ Status = 403; Code = 'LedgerForbidden'; Detail = 'ledger-forbidden' }
    ) {
        Mock Find-LedgerEntryByTag { @() } -ModuleName LedgerAnchor
        Mock Wait-LedgerCommit { [pscustomobject]@{ TransactionId = '1.1'; State = 'Committed' } } -ModuleName LedgerAnchor
        Mock Invoke-LedgerRequest { throw 'unexpected ledger request' } -ModuleName LedgerAnchor
        Mock Invoke-LedgerRequest { [pscustomobject]@{ StatusCode = $Status; Body = '{"error":{"code":"Refused"}}' } } -ModuleName LedgerAnchor -ParameterFilter { $Method -ceq 'POST' }
        $bundle = New-TestBundleDirectory -Name ('anchor-denied-' + $Status)
        $client = New-TestClient
        try {
            $result = New-LedgerAnchor -BundleDir $bundle -Client $client -CollectionId 'collection-1' -ServiceCertificatePem 'service-pem'
            $result.State | Should -BeExactly 'failed'
            $result.Detail | Should -BeExactly $Detail
            $sidecar = Get-LedgerSidecar -BundleDir $bundle
            $sidecar['state'] | Should -BeExactly 'failed'
            $sidecar['error']['code'] | Should -BeExactly $Code
            $verified = Test-LedgerAnchor -BundleDir $bundle
            $verified.State | Should -BeExactly 'failed'
            $verified.Detail | Should -BeExactly $Code

            Mock Invoke-LedgerRequest { [pscustomobject]@{ StatusCode = 200; Body = '{"transactionId":"1.1"}' } } -ModuleName LedgerAnchor -ParameterFilter { $Method -ceq 'POST' }
            $later = New-LedgerAnchor -BundleDir $bundle -Client $client -CollectionId 'collection-1' -ServiceCertificatePem 'service-pem'
            $later.State | Should -BeExactly 'anchored'
            Should -Invoke Invoke-LedgerRequest -ModuleName LedgerAnchor -Times 2 -Exactly -ParameterFilter { $Method -ceq 'POST' }
        }
        finally { $client.Dispose() }
    }

    It 'writes failed, sends nothing and names the token when no access token can be had for the write, and lets exactly one later run write' {
        Mock Find-LedgerEntryByTag { @() } -ModuleName LedgerAnchor
        Mock Wait-LedgerCommit { [pscustomobject]@{ TransactionId = '1.1'; State = 'Committed' } } -ModuleName LedgerAnchor
        Mock Get-LedgerAccessToken { throw (New-TestLedgerError -ErrorId 'LedgerAccessTokenUnavailable') } -ModuleName LedgerAnchor
        Mock Send-LedgerHttpRequest { throw 'a request must not leave without a token' } -ModuleName LedgerAnchor
        $bundle = New-TestBundleDirectory -Name 'anchor-write-no-token'
        $client = New-TestClient
        try {
            $result = New-LedgerAnchor -BundleDir $bundle -Client $client -CollectionId 'collection-1' -ServiceCertificatePem 'service-pem'
            $result.State | Should -BeExactly 'failed'
            $result.Detail | Should -BeExactly 'ledger-token-unavailable'
            $sidecar = Get-LedgerSidecar -BundleDir $bundle
            $sidecar['state'] | Should -BeExactly 'failed'
            $sidecar['error']['code'] | Should -BeExactly 'LedgerAccessTokenUnavailable'
            Should -Invoke Send-LedgerHttpRequest -ModuleName LedgerAnchor -Times 0 -Exactly

            Mock Get-LedgerAccessToken { 'synthetic-token' } -ModuleName LedgerAnchor
            Mock Send-LedgerHttpRequest { [pscustomobject]@{ StatusCode = 200; Body = '{"transactionId":"1.1"}' } } -ModuleName LedgerAnchor -ParameterFilter { $Method -ceq 'POST' }
            $later = New-LedgerAnchor -BundleDir $bundle -Client $client -CollectionId 'collection-1' -ServiceCertificatePem 'service-pem'
            $later.State | Should -BeExactly 'anchored'
            Should -Invoke Send-LedgerHttpRequest -ModuleName LedgerAnchor -Times 1 -Exactly
        }
        finally { $client.Dispose() }
    }

    It 'keeps pending, with its transaction id, when the token fails after the write was accepted' {
        Mock Find-LedgerEntryByTag { @() } -ModuleName LedgerAnchor
        Mock Add-LedgerEntry { [pscustomobject]@{ TransactionId = '1.1'; CollectionId = $CollectionId; Tags = $Tags } } -ModuleName LedgerAnchor
        Mock Wait-LedgerCommit { throw (New-TestLedgerError -ErrorId 'LedgerAccessTokenUnavailable') } -ModuleName LedgerAnchor
        $bundle = New-TestBundleDirectory -Name 'anchor-token-after-accept'
        $client = New-TestClient
        try {
            $result = New-LedgerAnchor -BundleDir $bundle -Client $client -CollectionId 'collection-1' -ServiceCertificatePem 'service-pem'
            $result.State | Should -BeExactly 'failed'
            $result.TransactionId | Should -BeExactly '1.1'
            $result.Detail | Should -BeExactly 'LedgerAccessTokenUnavailable'
            $sidecar = Get-LedgerSidecar -BundleDir $bundle
            $sidecar['state'] | Should -BeExactly 'pending'
            $sidecar['transactionId'] | Should -BeExactly '1.1'
        }
        finally { $client.Dispose() }
    }

    It 'keeps pending after a <Label> of the real write path, which may have followed an accepted POST, and posts nothing on a restart that finds no entry' -ForEach @(
        @{ Label = 'timeout'; Kind = 'timeout' }
        @{ Label = 'network failure'; Kind = 'network' }
    ) {
        Mock Find-LedgerEntryByTag { @() } -ModuleName LedgerAnchor
        Mock Get-LedgerAccessToken { 'synthetic-token' } -ModuleName LedgerAnchor
        Mock Send-LedgerHttpRequest {
            if ($Kind -ceq 'timeout') { throw [System.TimeoutException]::new('synthetic timeout') }
            throw [System.InvalidOperationException]::new('synthetic network failure')
        } -ModuleName LedgerAnchor
        $bundle = New-TestBundleDirectory -Name ('anchor-transport-' + $Kind)
        $client = New-TestClient
        try {
            $result = New-LedgerAnchor -BundleDir $bundle -Client $client -CollectionId 'collection-1' -ServiceCertificatePem 'service-pem'
            $result.State | Should -BeExactly 'failed'
            $result.Detail | Should -BeExactly 'ledger-anchor-indeterminate'
            (Get-LedgerSidecar -BundleDir $bundle)['state'] | Should -BeExactly 'pending'
            Should -Invoke Send-LedgerHttpRequest -ModuleName LedgerAnchor -Times 1 -Exactly

            $script:AnchorNow = [datetime]::Parse('2026-01-02T03:04:05Z').ToUniversalTime()
            Mock Get-LedgerNowUtc { $script:AnchorNow } -ModuleName LedgerAnchor
            Mock Wait-LedgerDelay { $script:AnchorNow = $script:AnchorNow.AddSeconds(2) } -ModuleName LedgerAnchor
            $restart = New-LedgerAnchor -BundleDir $bundle -Client $client -CollectionId 'collection-1' -ServiceCertificatePem 'service-pem' -SettleSeconds 3
            $restart.State | Should -BeExactly 'failed'
            $restart.Detail | Should -BeExactly 'ledger-anchor-indeterminate'
            (Get-LedgerSidecar -BundleDir $bundle)['state'] | Should -BeExactly 'pending'
            Should -Invoke Send-LedgerHttpRequest -ModuleName LedgerAnchor -Times 1 -Exactly
        }
        finally { $client.Dispose() }
    }

    It 'keeps pending after a write status that does not prove the write did not occur' {
        Mock Find-LedgerEntryByTag { @() } -ModuleName LedgerAnchor
        Mock Invoke-LedgerRequest { throw 'unexpected ledger request' } -ModuleName LedgerAnchor
        Mock Invoke-LedgerRequest { [pscustomobject]@{ StatusCode = 503; Body = '{}' } } -ModuleName LedgerAnchor -ParameterFilter { $Method -ceq 'POST' }
        $bundle = New-TestBundleDirectory -Name 'anchor-unavailable'
        $client = New-TestClient
        try {
            $result = New-LedgerAnchor -BundleDir $bundle -Client $client -CollectionId 'collection-1' -ServiceCertificatePem 'service-pem'
            $result.State | Should -BeExactly 'failed'
            $result.Detail | Should -BeExactly 'ledger-anchor-indeterminate'
            (Get-LedgerSidecar -BundleDir $bundle)['state'] | Should -BeExactly 'pending'
        }
        finally { $client.Dispose() }
    }
}

Describe 'ledger-anchor.ps1 and ledger-anchor.json' {
    It 'has a valid default-off descriptor with the two ledger roles' {
        $text = [System.IO.File]::ReadAllText($script:DescriptorPath)
        $schema = [System.IO.File]::ReadAllText($script:DescriptorSchemaPath)
        [bool](Test-Json -Json $text -Schema $schema -ErrorAction SilentlyContinue) | Should -BeTrue
        $descriptor = Read-EvidenceJson -Json $text
        $descriptor['id'] | Should -BeExactly 'ledger-anchor'
        $descriptor['stage'] | Should -BeExactly 'score'
        $descriptor['class'] | Should -BeExactly 'evidence-exporter'
        @($descriptor['reasons']) | Should -Contain 'rbac'
        @($descriptor['reasons']) | Should -Contain 'timeout'
        $descriptor['required'] | Should -BeNullOrEmpty
        @($descriptor['identityRoles'] | ForEach-Object { $_['name'] } | Sort-Object) -join ',' |
            Should -BeExactly 'Contributor,Reader'
        foreach ($name in @($descriptor['defaults']['byCellType'].Keys)) {
            $descriptor['defaults']['byCellType'][$name]['enabled'] | Should -BeFalse
            $descriptor['defaults']['byCellType'][$name]['required'] | Should -BeFalse
        }
    }

    It 'passes ARM ledger endpoints unchanged and writes one complete stage-module result' {
        Mock Invoke-ScanAzGraph { throw 'a direct endpoint option must not read ARM' }
        Mock Get-LedgerIdentityCertificate { throw 'unexpected identity URI' }
        Mock Get-LedgerIdentityCertificate { 'service-pem' } -ParameterFilter {
            $IdentityServiceUri.AbsoluteUri -ceq 'https://identity.example.invalid/ledgerIdentity/ledger-example'
        }
        Mock New-LedgerHttpClient { throw 'unexpected ledger URI' }
        Mock New-LedgerHttpClient {
            $client = [System.Net.Http.HttpClient]::new()
            $client.BaseAddress = $LedgerUri
            $client
        } -ParameterFilter {
            $LedgerUri.AbsoluteUri -ceq 'https://ledger.example.invalid/' -and $IdentityCertificatePem -ceq 'service-pem'
        }
        Mock New-LedgerAnchor { [pscustomobject]@{ State = 'anchored'; TransactionId = '1.1'; Detail = 'verified' } }
        $context = New-TestAnchorContext -Name 'stage-direct'
        $options = @{ ledger = @{ name = 'ledger-example'; collectionId = 'collection-1'; ledgerUri = 'https://ledger.example.invalid/'; identityServiceUri = 'https://identity.example.invalid/ledgerIdentity/ledger-example'; ledgerType = 'Public' } }
        $result = & $script:StagePath -Context $context -Options $options
        Should -Invoke Invoke-ScanAzGraph -Times 0 -Exactly
        Should -Invoke Get-LedgerIdentityCertificate -Times 1 -Exactly
        Should -Invoke New-LedgerHttpClient -Times 1 -Exactly
        Should -Invoke New-LedgerAnchor -Times 1 -Exactly
        $result.coverage.state | Should -BeExactly 'complete' -Because ($result | ConvertTo-Json -Depth 12 -Compress)
        $result.module.id | Should -BeExactly 'ledger-anchor'
    }

    It 'uses one ARM lookup to fill endpoint fields and preserves the returned URIs' {
        Mock Invoke-ScanAzGraph { throw 'unexpected ARM query' }
        Mock Invoke-ScanAzGraph {
            [pscustomobject]@{ Rows = @([pscustomobject]@{ name = 'ledger-example'; ledgerUri = 'https://arm-ledger.example.invalid/'; identityServiceUri = 'https://arm-identity.example.invalid/ledgerIdentity/ledger-example'; ledgerType = 'Public' }); Truncated = $false }
        } -ParameterFilter { $Query.Contains("name == 'ledger-example'") }
        Mock Get-LedgerIdentityCertificate { 'service-pem' }
        Mock New-LedgerHttpClient {
            $client = [System.Net.Http.HttpClient]::new()
            $client.BaseAddress = $LedgerUri
            $client
        }
        Mock New-LedgerAnchor { [pscustomobject]@{ State = 'anchored'; TransactionId = '1.1'; Detail = 'verified' } }
        $context = New-TestAnchorContext -Name 'stage-arm'
        $result = & $script:StagePath -Context $context -Options @{ ledger = @{ name = 'ledger-example'; collectionId = 'collection-1' } }
        Should -Invoke Invoke-ScanAzGraph -Times 1 -Exactly
        Should -Invoke Get-LedgerIdentityCertificate -Times 1 -Exactly
        Should -Invoke New-LedgerHttpClient -Times 1 -Exactly
        Should -Invoke New-LedgerAnchor -Times 1 -Exactly
        $result.coverage.state | Should -BeExactly 'complete' -Because ($result | ConvertTo-Json -Depth 12 -Compress)
        Should -Invoke New-LedgerHttpClient -Times 1 -Exactly -ParameterFilter { $LedgerUri.AbsoluteUri -ceq 'https://arm-ledger.example.invalid/' }
        Should -Invoke Get-LedgerIdentityCertificate -Times 1 -Exactly -ParameterFilter { $IdentityServiceUri.AbsoluteUri -ceq 'https://arm-identity.example.invalid/ledgerIdentity/ledger-example' }
    }

    It 'refuses a private ledger before creating a client' {
        Mock Invoke-ScanAzGraph { throw 'direct private option must not read ARM' }
        Mock Get-LedgerIdentityCertificate { throw 'private ledger must not fetch a certificate' }
        Mock New-LedgerHttpClient { throw 'private ledger must not create a client' }
        Mock New-LedgerAnchor { throw 'private ledger must not anchor' }
        $context = New-TestAnchorContext -Name 'stage-private'
        $options = @{ ledger = @{ name = 'ledger-example'; collectionId = 'collection-1'; ledgerUri = 'https://ledger.example.invalid/'; identityServiceUri = 'https://identity.example.invalid/ledgerIdentity/ledger-example'; ledgerType = 'Private' } }
        $result = & $script:StagePath -Context $context -Options $options
        $result.coverage.state | Should -BeExactly 'unavailable'
        $result.coverage.reason | Should -BeExactly 'customer-config'
        @($result.findings | Where-Object { $_.id -ceq 'ledger-not-public' }).Count | Should -Be 1
        Should -Invoke New-LedgerHttpClient -Times 0 -Exactly
        Should -Invoke New-LedgerAnchor -Times 0 -Exactly
    }

    It 'returns the preflight row without a graph, certificate, client or anchor call' {
        Mock Invoke-ScanAzGraph { throw 'preflight must not read ARM' }
        Mock Get-LedgerIdentityCertificate { throw 'preflight must not fetch a certificate' }
        Mock New-LedgerHttpClient { throw 'preflight must not create a client' }
        Mock New-LedgerAnchor { throw 'preflight must not anchor' }
        $context = New-TestAnchorContext -Name 'stage-preflight'
        $row = & $script:StagePath -Context $context -Options @{ ledger = @{ name = 'ledger-example'; collectionId = 'collection-1'; ledgerUri = 'https://ledger.example.invalid/'; identityServiceUri = 'https://identity.example.invalid/ledgerIdentity/ledger-example'; ledgerType = 'Public' } } -Preflight
        $row.id | Should -BeExactly 'customer-config'
        $row.ok | Should -BeTrue
    }

    It 'maps a failed anchor to its reason and shows the detail in the finding' -ForEach @(
        @{ Detail = 'ledger-forbidden'; Reason = 'rbac' }
        @{ Detail = 'ledger-unauthorized'; Reason = 'rbac' }
        @{ Detail = 'ledger-token-unavailable'; Reason = 'rbac' }
        @{ Detail = 'LedgerTimeout'; Reason = 'timeout' }
        @{ Detail = 'ledger-anchor-indeterminate'; Reason = 'engine-error' }
    ) {
        Mock Invoke-ScanAzGraph { throw 'direct endpoint option must not read ARM' }
        Mock Get-LedgerIdentityCertificate { 'service-pem' }
        Mock New-LedgerHttpClient {
            $client = [System.Net.Http.HttpClient]::new()
            $client.BaseAddress = $LedgerUri
            $client
        }
        Mock New-LedgerAnchor { [pscustomobject]@{ State = 'failed'; TransactionId = $null; Detail = $Detail } }
        $context = New-TestAnchorContext -Name ('stage-failed-' + $Detail)
        $options = @{ ledger = @{ name = 'ledger-example'; collectionId = 'collection-1'; ledgerUri = 'https://ledger.example.invalid/'; identityServiceUri = 'https://identity.example.invalid/ledgerIdentity/ledger-example'; ledgerType = 'Public' } }
        $result = & $script:StagePath -Context $context -Options $options
        $result.coverage.state | Should -BeExactly 'unavailable'
        $result.coverage.reason | Should -BeExactly $Reason
        $finding = @($result.findings | Where-Object { $_.id -ceq 'ledger-anchor-failed' })
        $finding.Count | Should -Be 1
        $finding[0].title | Should -Match ([regex]::Escape('(' + $Detail + ')'))
    }

    It 'maps a conflicting hash to a partial high-integrity result' {
        Mock Invoke-ScanAzGraph { throw 'direct endpoint option must not read ARM' }
        Mock Get-LedgerIdentityCertificate { 'service-pem' }
        Mock New-LedgerHttpClient {
            $client = [System.Net.Http.HttpClient]::new()
            $client.BaseAddress = $LedgerUri
            $client
        }
        Mock New-LedgerAnchor { [pscustomobject]@{ State = 'conflict'; TransactionId = $null; Detail = 'ledger-anchor-conflict' } }
        $context = New-TestAnchorContext -Name 'stage-conflict'
        $options = @{ ledger = @{ name = 'ledger-example'; collectionId = 'collection-1'; ledgerUri = 'https://ledger.example.invalid/'; identityServiceUri = 'https://identity.example.invalid/ledgerIdentity/ledger-example'; ledgerType = 'Public' } }
        $result = & $script:StagePath -Context $context -Options $options
        $result.coverage.state | Should -BeExactly 'partial' -Because ($result | ConvertTo-Json -Depth 12 -Compress)
        @($result.findings | Where-Object { $_.id -ceq 'ledger-anchor-conflict' -and $_.severity -ceq 'high' -and $_.category -ceq 'integrity' }).Count | Should -Be 1
    }
}

Describe 'Test-LedgerAnchor: the bundle hook states' {
    It 'returns none for no sidecar' {
        $bundle = New-TestBundleDirectory -Name 'hook-none'
        $result = Test-LedgerAnchor -BundleDir $bundle
        $result.State | Should -BeExactly 'none'
    }

    It 'reads pending as failed with detail pending' {
        $bundle = New-TestBundleDirectory -Name 'hook-pending'
        $bundlePath = Join-Path $bundle 'bundle.json'
        $sidecar = [ordered]@{
            schema = 'forge.evidence-ledger/1'; state = 'pending'; ledger = [ordered]@{ name = 'ledger-example'; collectionId = 'collection-1' }; apiVersion = '2026-02-23';
            subject = [ordered]@{ sha256 = Get-EvidenceHash -Path $bundlePath; bytes = [long](Get-Item $bundlePath).Length };
            entry = [ordered]@{ schema = 'forge.evidence-anchor/1'; drillId = 'drill-1'; bundleSha256 = Get-EvidenceHash -Path $bundlePath; bundleBytes = [long](Get-Item $bundlePath).Length; createdAt = '2026-01-02T03:04:05Z' };
            tags = @('drill-drill-1'); createdAt = '2026-01-02T03:04:05Z'
        }
        [void][System.IO.Directory]::CreateDirectory((Get-EvidencePath -Name SealDirectory -BaseDirectory $bundle))
        [System.IO.File]::WriteAllBytes((Get-EvidencePath -Name LedgerFile -BaseDirectory $bundle), (ConvertTo-CanonicalJson -InputObject $sidecar -AsBytes))
        $result = Test-LedgerAnchor -BundleDir $bundle -ServiceCertificatePem 'pem'
        $result.State | Should -BeExactly 'failed'
        $result.Detail | Should -BeExactly 'pending'
    }

    It 'is consumed by Test-EvidenceBundle without editing that module' {
        Mock Test-LedgerReceipt { [pscustomobject]@{ Valid = $true; Reason = 'verified' } } -ModuleName LedgerAnchor
        $bundle = New-TestBundleDirectory -Name 'hook-bundle'
        $seal = Join-Path $bundle 'seal'
        [void][System.IO.Directory]::CreateDirectory($seal)
        [System.IO.File]::WriteAllBytes((Join-Path $seal 'ledger.json'), $script:Utf8.GetBytes('{"schema":"forge.evidence-ledger/1","state":"failed","ledger":{"name":"ledger-example","collectionId":"collection-1"},"apiVersion":"2026-02-23","subject":{"sha256":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","bytes":1},"error":{"code":"test","message":"test"}}'))
        $result = Test-EvidenceBundle -Path $bundle -LedgerServiceCertificatePem 'pem'
        $result.Anchor.State | Should -BeExactly 'failed'
        $result.Valid | Should -BeTrue
    }
}
