#Requires -Version 7.4
#Requires -Modules Pester

Describe 'report signing' {
BeforeAll {
    . (Join-Path $PSScriptRoot 'EvidenceBundle.Support.ps1')
    $script:ModulesBefore = @(Get-Module -All | ForEach-Object { $_.Name })
    $script:RepoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..' '..' '..')).Path
    $script:LibDir = Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'lib'
    $script:ModulePath = Join-Path $script:LibDir 'ReportSigner.psm1'
    $script:StagePath = Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'stage-modules' 'score' 'report-signer.ps1'
    $script:FixturePath = Join-Path $script:RepoRoot 'tests' 'evidence' 'fixtures' 'signing' 'signed-bundle'
    $script:OutcomePath = Join-Path $script:RepoRoot 'tests' 'evidence' 'fixtures' 'api' 'outcome.json'
    $script:Utf8 = [System.Text.UTF8Encoding]::new($false)
    $script:Clock = [datetime]::new(2026, 12, 1, 12, 34, 56, [System.DateTimeKind]::Utc)
    $script:Curve = [System.Security.Cryptography.ECCurve]::CreateFromFriendlyName('nistP256')
    $script:SigningKey = [System.Security.Cryptography.ECDsa]::Create($script:Curve)

    Import-Module (Join-Path $script:LibDir 'EvidenceCommon.psm1') -Force
    Import-Module (Join-Path $script:LibDir 'StageModule.Common.psm1')
    Import-Module (Join-Path $script:LibDir 'EvidenceBundle.psm1')
    Import-Module $script:ModulePath -Force

    function ConvertTo-TestBase64Url {
        param([Parameter(Mandatory)][AllowEmptyCollection()][byte[]]$Bytes)
        [Convert]::ToBase64String($Bytes).TrimEnd('=').Replace('+', '-').Replace('/', '_')
    }

    function Write-TestFile {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'The helper writes only below Pester TestDrive.')]
        [CmdletBinding()]
        param(
            [Parameter(Mandatory)][string]$Path,
            [Parameter(Mandatory)][AllowEmptyCollection()][byte[]]$Bytes
        )
        [void][System.IO.Directory]::CreateDirectory([System.IO.Path]::GetDirectoryName($Path))
        [System.IO.File]::WriteAllBytes($Path, $Bytes)
    }

    function Write-TestJson {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'The helper writes only below Pester TestDrive.')]
        [CmdletBinding()]
        param([Parameter(Mandatory)][string]$Path, [Parameter(Mandatory)][object]$Value)
        Write-TestFile -Path $Path -Bytes (ConvertTo-CanonicalJson -InputObject $Value -AsBytes)
    }

    function New-TestBundle {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'It creates a bundle only under Pester TestDrive.')]
        [CmdletBinding()]
        param(
            [Parameter(Mandatory)][string]$Root,
            [ValidateSet('verified', 'missing')][string]$ExportState = 'verified',
            [AllowEmptyString()][string]$ArtifactText = '<p>synthetic report</p>'
        )

        $bundleDir = Join-Path $Root 'evidence' 'bundle'
        $export = [ordered]@{
            state     = $ExportState
            checkedAt = '2026-12-01T12:00:00Z'
            channel   = if ($ExportState -ceq 'verified') { 'blob-list' } else { 'none' }
            tables    = if ($ExportState -ceq 'verified') { [object[]]@('BCDRValidationResult_CL') } else { [object[]]@() }
        }
        if ($ExportState -ceq 'verified') { $export['observedAt'] = '2026-12-01T11:59:00Z' }
        else { $export['reason'] = 'no export observed' }

        $artifact = [ordered]@{}
        $artifactBytes = $script:Utf8.GetBytes($ArtifactText)
        $artifactPath = 'report.html'
        if ($ArtifactText.Length -gt 0) {
            Write-TestFile -Path (Join-Path $bundleDir $artifactPath) -Bytes $artifactBytes
            $artifact = [ordered]@{
                path   = $artifactPath
                sha256 = Get-EvidenceHash -Bytes $artifactBytes
                bytes  = [long]$artifactBytes.Length
            }
        }

        $bundle = [ordered]@{
            schemaVersion = '1.0'
            run           = [ordered]@{
                id           = 'drill-signing-test-001'
                cellType     = 'validation-twin'
                startedAt    = '2026-12-01T11:00:00Z'
                completedAt  = '2026-12-01T11:30:00Z'
                manifestName = 'signing-test'
            }
            measurements  = [object[]]@()
            coverage      = [ordered]@{ modules = [object[]]@() }
            mappings      = [object[]]@()
            export        = $export
            artifacts     = if ($ArtifactText.Length -gt 0) { [object[]]@($artifact) } else { [object[]]@() }
            integrity     = [ordered]@{ algorithm = 'SHA-256' }
        }
        Write-TestJson -Path (Join-Path $bundleDir 'bundle.json') -Value $bundle
        $bundleDir
    }

    function New-TestStageContext {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'It creates an in-memory stage-context object only.')]
        [CmdletBinding()]
        param(
            [Parameter(Mandatory)][string]$ArtifactsDir,
            [ValidateSet('none', 'cosign-keyvault', 'sigstore')][string]$Signing = 'cosign-keyvault'
        )
        [pscustomobject]@{
            RunId       = 'drill-signing-test-001'
            CellType    = 'validation-twin'
            ArtifactsDir = $ArtifactsDir
            Manifest    = [pscustomobject]@{
                metadata = [pscustomobject]@{ name = 'signing-test' }
                spec     = [pscustomobject]@{ evidence = [pscustomobject]@{ signing = $Signing } }
            }
            DeadlineUtc = [datetime]::UtcNow.AddMinutes(5)
        }
    }

    function Get-TestKeyReference {
        [pscustomobject]@{
            VaultUri   = 'https://synthetic-vault.vault.azure.net'
            KeyName    = 'synthetic-key'
            KeyVersion = 'synthetic-version-1'
            Context    = [pscustomobject]@{ DeadlineUtc = [datetime]::UtcNow.AddMinutes(5) }
        }
    }

    function Get-TestPublicKeyResponse {
        $parameters = $script:SigningKey.ExportParameters($false)
        [pscustomobject]@{
            key = [pscustomobject]@{
                kid = 'https://synthetic-vault.vault.azure.net/keys/synthetic-key/synthetic-version-1'
                kty = 'EC'
                crv = 'P-256'
                x   = ConvertTo-TestBase64Url -Bytes $parameters.Q.X
                y   = ConvertTo-TestBase64Url -Bytes $parameters.Q.Y
            }
        }
    }

}

AfterAll {
    if ($null -ne $script:SigningKey) { $script:SigningKey.Dispose() }
    Remove-ModuleLoadedSince -Before $script:ModulesBefore -RepoRoot $script:RepoRoot
}

BeforeEach {
    $script:MockState = [pscustomobject]@{
        Key       = $script:SigningKey
        GetCalls  = [System.Collections.Generic.List[object]]::new()
        PostCalls = [System.Collections.Generic.List[object]]::new()
        Failure   = $null
        KeyBody   = Get-TestPublicKeyResponse
    }

    $clock = $script:Clock
    Mock -ModuleName ReportSigner -CommandName Get-ReportSignerNow -MockWith ({ $clock }.GetNewClosure())
    Mock -ModuleName ReportSigner -CommandName Invoke-ScanAzRest -MockWith { throw 'unexpected Azure call' }
    $state = $script:MockState
    Mock -ModuleName ReportSigner -CommandName Invoke-ScanAzRest -ParameterFilter {
        $Method -ceq 'GET' -and $Uri -match '/keys/' -and $Uri -notmatch '/sign\?'
    } -MockWith ({
        param($Context, $Uri, $Method, $Body, $UriParameter, $Headers, $Resource)
        $null = $Method, $Body, $UriParameter, $Headers
        $state.GetCalls.Add([pscustomobject]@{ Context = $Context; Uri = $Uri; Resource = $Resource })
        $state.KeyBody
    }.GetNewClosure())
    Mock -ModuleName ReportSigner -CommandName Invoke-ScanAzRest -ParameterFilter {
        $Method -ceq 'POST' -and $Uri -match '/sign\?'
    } -MockWith ({
        param($Context, $Uri, $Method, $Body, $UriParameter, $Headers, $Resource)
        $null = $Method, $UriParameter, $Headers
        $state.PostCalls.Add([pscustomobject]@{ Context = $Context; Uri = $Uri; Body = $Body; Resource = $Resource })
        if ($state.Failure -is [string]) {
            $failureException = if ($state.Failure -ceq 'timeout') { [System.TimeoutException]::new('synthetic timeout') } else { [System.UnauthorizedAccessException]::new('synthetic forbidden') }
            if ($state.Failure -ceq 'forbidden') {
                $failureException | Add-Member -MemberType NoteProperty -Name StatusCode -Value 403 -Force
            }
            else {
                $failureException.Data['Reason'] = 'timeout'
            }
            throw [System.Management.Automation.ErrorRecord]::new(
                $failureException,
                $(if ($state.Failure -ceq 'timeout') { 'ReportSignerTimeout' } else { 'ScanAzRestFailed' }),
                [System.Management.Automation.ErrorCategory]::InvalidOperation,
                $null)
        }
        $value = if ($Body -is [System.Collections.IDictionary]) { [string]$Body['value'] } else { [string]$Body.value }
        if ($value.Length -ne 43) { throw "unexpected digest text length $($value.Length)" }
        $normal = $value.Replace('-', '+').Replace('_', '/')
        $normal = $normal.PadRight($normal.Length + ((4 - ($normal.Length % 4)) % 4), '=')
        [byte[]]$digest = [Convert]::FromBase64String($normal)
        $signature = $state.Key.SignHash($digest, [System.Security.Cryptography.DSASignatureFormat]::IeeeP1363FixedFieldConcatenation)
        [pscustomobject]@{
            kid   = 'https://synthetic-vault.vault.azure.net/keys/synthetic-key/synthetic-version-1'
            value = [Convert]::ToBase64String($signature).TrimEnd('=').Replace('+', '-').Replace('/', '_')
        }
    }.GetNewClosure())
}

Describe 'ReportSigner.psm1: pinned surface and native Key Vault signing' {
    It 'exports the signer, verifier, cosign converter and stage adapter, and keeps the pinned parameter sets' {
        Test-Path -LiteralPath $script:ModulePath -PathType Leaf | Should -BeTrue
        (@(Get-Module ReportSigner).ExportedFunctions.Keys | Sort-Object) -join ',' |
            Should -BeExactly 'ConvertTo-CosignInvocation,Invoke-ReportSigner,New-ReportSignature,Test-ReportSignature'

        $newCommand = Get-Command New-ReportSignature -Module ReportSigner
        ($newCommand.Parameters.Keys | Sort-Object) -join ',' | Should -Match 'BundleDir'
        ($newCommand.Parameters.Keys | Sort-Object) -join ',' | Should -Match 'KeyReference'
        $testCommand = Get-Command Test-ReportSignature -Module ReportSigner
        ($testCommand.Parameters.Keys | Sort-Object) -join ',' | Should -Match 'BundleDir'
        ($testCommand.Parameters.Keys | Sort-Object) -join ',' | Should -Match 'PinnedThumbprint'
        $pinnedAttributes = @($testCommand.Parameters['PinnedThumbprint'].Attributes | Where-Object { $_ -is [System.Management.Automation.ParameterAttribute] })
        @($pinnedAttributes | Where-Object { $_.Mandatory }).Count | Should -Be 0
    }

    It 'reads the recorded outcome and keeps the pinned signing facts' {
        if (-not (Test-Path -LiteralPath $script:OutcomePath -PathType Leaf)) {
            Set-ItResult -Skipped -Because 'the recorded outcome of the live reads is not part of this repository'
            return
        }
        $outcome = Read-EvidenceJson -Path $script:OutcomePath
        $outcome['scanAzRest']['headers'] | Should -BeTrue
        $outcome['roleActions']['key'] | Should -Contain 'Microsoft.KeyVault/vaults/keys/read'
        $outcome['roleActions']['key'] | Should -Contain 'Microsoft.KeyVault/vaults/keys/sign/action'
        $outcome['cosign']['version'] | Should -BeExactly '3.0.6'
    }

    It 'signs the exact bundle-file digest with ES256 and writes a canonical detached signature sidecar' {
        $root = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        $bundleDir = New-TestBundle -Root $root
        $before = [System.IO.File]::ReadAllBytes((Join-Path $bundleDir 'bundle.json'))
        $written = New-ReportSignature -BundleDir $bundleDir -KeyReference (Get-TestKeyReference)

        $written.signaturePath | Should -BeExactly (Get-EvidencePath -Name SignatureFile -BaseDirectory $bundleDir)
        ([Convert]::FromHexString((Get-EvidenceHash -Path (Join-Path $bundleDir 'bundle.json')))).Length | Should -Be 32
        ([System.IO.File]::ReadAllBytes((Join-Path $bundleDir 'bundle.json')) -join ',') | Should -BeExactly ($before -join ',')
        $sidecarPath = Get-EvidencePath -Name SignatureFile -BaseDirectory $bundleDir
        $sidecar = Read-EvidenceJson -Path $sidecarPath
        $sidecar['schema'] | Should -BeExactly 'forge.evidence-signature/1'
        $sidecar['provider'] | Should -BeExactly 'keyvault'
        $sidecar['subject']['path'] | Should -BeExactly 'bundle.json'
        $sidecar['subject']['sha256'] | Should -BeExactly (Get-EvidenceHash -Path (Join-Path $bundleDir 'bundle.json'))
        $sidecar['subject']['bytes'] | Should -Be ([System.IO.FileInfo]::new((Join-Path $bundleDir 'bundle.json')).Length)
        $sidecar['signedAt'] | Should -BeExactly '2026-12-01T12:34:56Z'
        $sidecar['exportVerifiedAt'] | Should -BeExactly '2026-12-01T12:00:00Z'
        $sidecar['algorithm'] | Should -BeExactly 'ES256'
        $sidecar['digestAlgorithm'] | Should -BeExactly 'SHA-256'
        ([Convert]::FromBase64String([string]$sidecar['signature'])).Length | Should -Be 64
        $sidecarBytes = [System.IO.File]::ReadAllBytes($sidecarPath)
        ($sidecarBytes -join ',') | Should -BeExactly ((ConvertTo-CanonicalJson -InputObject $sidecar -AsBytes) -join ',')
        Should -Invoke -ModuleName ReportSigner -CommandName Invoke-ScanAzRest -Times 1 -Exactly -ParameterFilter { $Method -ceq 'GET' }
        Should -Invoke -ModuleName ReportSigner -CommandName Invoke-ScanAzRest -Times 1 -Exactly -ParameterFilter {
            $Method -ceq 'POST' -and $Resource -ceq 'https://vault.azure.net' -and $Body.alg -ceq 'ES256' -and ([string]$Body.value).Length -eq 43
        }
    }

    It 'refuses a key reference without a version and the version latest before any call' {
        $bundleDir = New-TestBundle -Root (Join-Path $TestDrive ([guid]::NewGuid().ToString('N')))
        foreach ($reference in @(
                [pscustomobject]@{ VaultUri = 'https://synthetic-vault.vault.azure.net'; KeyName = 'synthetic-key' },
                [pscustomobject]@{ VaultUri = 'https://synthetic-vault.vault.azure.net'; KeyName = 'synthetic-key'; KeyVersion = 'latest' }
            )) {
            { New-ReportSignature -BundleDir $bundleDir -KeyReference $reference } | Should -Throw -ErrorId 'ReportSignerConfiguration'
        }
        Should -Invoke -ModuleName ReportSigner -CommandName Invoke-ScanAzRest -Times 0 -Exactly
    }

    It 'refuses a key vault on any host but the public-cloud vault DNS name, before any call or token' -ForEach @(
        @{ Label = 'a host outside every vault suffix'; Reference = @{ VaultUri = 'https://synthetic-vault.example.invalid' } }
        @{ Label = 'a vault name followed by another domain'; Reference = @{ VaultUri = 'https://synthetic-vault.vault.azure.net.example.invalid' } }
        @{ Label = 'two labels before the suffix'; Reference = @{ VaultUri = 'https://other.synthetic-vault.vault.azure.net' } }
        @{ Label = 'the bare suffix'; Reference = @{ VaultUri = 'https://vault.azure.net' } }
        @{ Label = 'a lookalike suffix'; Reference = @{ VaultUri = 'https://synthetic-vault.notvault.azure.net' } }
        @{ Label = 'user information'; Reference = @{ VaultUri = 'https://user:secret@synthetic-vault.vault.azure.net' } }
        @{ Label = 'a port other than the default'; Reference = @{ VaultUri = 'https://synthetic-vault.vault.azure.net:8443' } }
        @{ Label = 'an Id on another host'; Reference = @{ Id = 'https://synthetic-vault.example.invalid/keys/synthetic-key/synthetic-version-1' } }
        @{ Label = 'an Id with user information'; Reference = @{ Id = 'https://user@synthetic-vault.vault.azure.net/keys/synthetic-key/synthetic-version-1' } }
        @{ Label = 'a China cloud vault, whose token audience is not the public one'; Reference = @{ VaultUri = 'https://synthetic-vault.vault.azure.cn' } }
        @{ Label = 'a US Government cloud vault, whose token audience is not the public one'; Reference = @{ VaultUri = 'https://synthetic-vault.vault.usgovcloudapi.net' } }
        @{ Label = 'an Id in a sovereign cloud'; Reference = @{ Id = 'https://synthetic-vault.vault.azure.cn/keys/synthetic-key/synthetic-version-1' } }
    ) {
        $bundleDir = New-TestBundle -Root (Join-Path $TestDrive ([guid]::NewGuid().ToString('N')))
        $reference = [pscustomobject]($Reference + @{ KeyName = 'synthetic-key'; KeyVersion = 'synthetic-version-1' })
        $thrown = $null
        try { New-ReportSignature -BundleDir $bundleDir -KeyReference $reference }
        catch { $thrown = $_ }
        $thrown.FullyQualifiedErrorId | Should -BeExactly 'ReportSignerConfiguration'
        $thrown.Exception.Data['Reason'] | Should -BeExactly 'key-reference'
        Should -Invoke -ModuleName ReportSigner -CommandName Invoke-ScanAzRest -Times 0 -Exactly
    }

    It 'accepts the public-cloud Key Vault suffix, with its default port, and an Id on the same host' -ForEach @(
        @{ VaultUri = 'https://synthetic-vault.vault.azure.net' }
        @{ VaultUri = 'https://synthetic-vault.vault.azure.net:443/' }
        @{ Id = 'https://synthetic-vault.vault.azure.net/keys/synthetic-key/synthetic-version-1' }
    ) {
        $resolved = InModuleScope ReportSigner -Parameters @{ Reference = [pscustomobject]($_ + @{ KeyName = 'synthetic-key'; KeyVersion = 'synthetic-version-1' }) } {
            param($Reference)
            Resolve-ReportKeyReference -KeyReference $Reference
        }
        $resolved.VaultName | Should -BeExactly 'synthetic-vault'
        $resolved.Id | Should -BeExactly 'https://synthetic-vault.vault.azure.net/keys/synthetic-key/synthetic-version-1'
    }

    It 'refuses signing while the bundle export is missing and writes nothing' {
        $bundleDir = New-TestBundle -Root (Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))) -ExportState missing
        { New-ReportSignature -BundleDir $bundleDir -KeyReference (Get-TestKeyReference) } | Should -Throw -ErrorId 'ReportSignatureExportMissing'
        Test-Path -LiteralPath (Get-EvidencePath -Name SignatureFile -BaseDirectory $bundleDir) | Should -BeFalse
        Should -Invoke -ModuleName ReportSigner -CommandName Invoke-ScanAzRest -Times 0 -Exactly
    }

    It 'refuses a public key response for another key version before the POST' {
        $bundleDir = New-TestBundle -Root (Join-Path $TestDrive ([guid]::NewGuid().ToString('N')))
        $script:MockState.KeyBody.key.kid = 'https://synthetic-vault.vault.azure.net/keys/synthetic-key/another-version'
        { New-ReportSignature -BundleDir $bundleDir -KeyReference (Get-TestKeyReference) } | Should -Throw -ErrorId 'ReportSignatureInvalid'
        Should -Invoke -ModuleName ReportSigner -CommandName Invoke-ScanAzRest -Times 1 -Exactly -ParameterFilter { $Method -ceq 'GET' }
        Should -Invoke -ModuleName ReportSigner -CommandName Invoke-ScanAzRest -Times 0 -Exactly -ParameterFilter { $Method -ceq 'POST' }
    }
}

Describe 'Test-ReportSignature: offline verification and tamper refusal' {
    It 'returns valid with a matching pin, valid-unpinned without one and rejects another key pin case-sensitively for the thumbprint rule only' {
        $bundleDir = New-TestBundle -Root (Join-Path $TestDrive ([guid]::NewGuid().ToString('N')))
        $null = New-ReportSignature -BundleDir $bundleDir -KeyReference (Get-TestKeyReference)
        $sidecar = Read-EvidenceJson -Path (Get-EvidencePath -Name SignatureFile -BaseDirectory $bundleDir)
        $pin = [string]$sidecar['key']['thumbprintSha256']
        (Test-ReportSignature -BundleDir $bundleDir).State | Should -BeExactly 'valid-unpinned'
        (Test-ReportSignature -BundleDir $bundleDir -PinnedThumbprint $pin).State | Should -BeExactly 'valid'
        (Test-ReportSignature -BundleDir $bundleDir -PinnedThumbprint $pin.ToUpperInvariant()).State | Should -BeExactly 'valid'
        (Test-ReportSignature -BundleDir $bundleDir -PinnedThumbprint ('0' * 64)).State | Should -BeExactly 'invalid'
    }

    It 'rejects every one-byte change of bundle.json, the signature, the subject hash or the public key' {
        $cases = @('bundle', 'signature', 'subject-hash', 'public-key')
        foreach ($case in $cases) {
            $bundleDir = New-TestBundle -Root (Join-Path $TestDrive ([guid]::NewGuid().ToString('N')))
            $null = New-ReportSignature -BundleDir $bundleDir -KeyReference (Get-TestKeyReference)
            $signaturePath = Get-EvidencePath -Name SignatureFile -BaseDirectory $bundleDir
            switch ($case) {
                'bundle' {
                    $bundlePath = Join-Path $bundleDir 'bundle.json'
                    $bytes = [System.IO.File]::ReadAllBytes($bundlePath)
                    $bytes[0] = $bytes[0] -bxor 0x01
                    [System.IO.File]::WriteAllBytes($bundlePath, $bytes)
                }
                'signature' {
                    $sidecar = Read-EvidenceJson -Path $signaturePath
                    $bytes = [Convert]::FromBase64String([string]$sidecar['signature'])
                    $bytes[0] = $bytes[0] -bxor 0x01
                    $sidecar['signature'] = [Convert]::ToBase64String($bytes)
                    Write-TestJson -Path $signaturePath -Value $sidecar
                }
                'subject-hash' {
                    $sidecar = Read-EvidenceJson -Path $signaturePath
                    $hash = ([string]$sidecar['subject']['sha256']).ToCharArray()
                    $hash[0] = if ($hash[0] -ceq '0') { '1' } else { '0' }
                    $sidecar['subject']['sha256'] = -join $hash
                    Write-TestJson -Path $signaturePath -Value $sidecar
                }
                'public-key' {
                    $sidecar = Read-EvidenceJson -Path $signaturePath
                    $bytes = [Convert]::FromBase64String([string]$sidecar['key']['publicKey'])
                    $bytes[$bytes.Length - 1] = $bytes[$bytes.Length - 1] -bxor 0x01
                    $sidecar['key']['publicKey'] = [Convert]::ToBase64String($bytes)
                    Write-TestJson -Path $signaturePath -Value $sidecar
                }
            }
            (Test-ReportSignature -BundleDir $bundleDir).State | Should -BeExactly 'invalid' -Because $case
        }
    }

    It 'flows through the unchanged Test-EvidenceBundle hook, including a required signature' {
        $bundleDir = New-TestBundle -Root (Join-Path $TestDrive ([guid]::NewGuid().ToString('N')))
        $null = New-ReportSignature -BundleDir $bundleDir -KeyReference (Get-TestKeyReference)
        $sidecar = Read-EvidenceJson -Path (Get-EvidencePath -Name SignatureFile -BaseDirectory $bundleDir)
        (Test-EvidenceBundle -Path $bundleDir -RequireSigned).Signature.State | Should -BeExactly 'valid-unpinned'
        (Test-EvidenceBundle -Path $bundleDir -PinnedKeyThumbprint ([string]$sidecar['key']['thumbprintSha256']) -RequireSigned).Signature.State |
            Should -BeExactly 'valid'
        $artifact = Join-Path $bundleDir 'report.html'
        $bytes = [System.IO.File]::ReadAllBytes($artifact)
        $bytes[0] = $bytes[0] -bxor 0x01
        [System.IO.File]::WriteAllBytes($artifact, $bytes)
        (Test-EvidenceBundle -Path $bundleDir -RequireSigned).Valid | Should -BeFalse
    }

    It 'accepts the committed signed fixture unpinned and pinned, and rejects copied tampering' {
        Test-Path -LiteralPath (Join-Path $script:FixturePath 'bundle.json') -PathType Leaf | Should -BeTrue
        $sidecar = Read-EvidenceJson -Path (Join-Path $script:FixturePath 'seal' 'signature.json')
        (Test-EvidenceBundle -Path $script:FixturePath -RequireSigned).Signature.State | Should -BeExactly 'valid-unpinned'
        (Test-EvidenceBundle -Path $script:FixturePath -PinnedKeyThumbprint ([string]$sidecar['key']['thumbprintSha256']) -RequireSigned).Signature.State |
            Should -BeExactly 'valid'

        foreach ($case in @('bundle', 'artifact', 'signature', 'subject-hash')) {
            $caseRoot = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
            Copy-Item -LiteralPath $script:FixturePath -Destination $caseRoot -Recurse
            if ($case -ceq 'bundle') { $target = Join-Path $caseRoot 'bundle.json' }
            elseif ($case -ceq 'artifact') { $target = Join-Path $caseRoot 'report.html' }
            elseif ($case -ceq 'signature') { $target = Join-Path $caseRoot 'seal' 'signature.json' }
            else { $target = Join-Path $caseRoot 'seal' 'signature.json' }
            if ($case -ceq 'subject-hash') {
                $changed = Read-EvidenceJson -Path $target
                $hash = ([string]$changed['subject']['sha256']).ToCharArray()
                $hash[0] = if ($hash[0] -ceq '0') { '1' } else { '0' }
                $changed['subject']['sha256'] = -join $hash
                Write-TestJson -Path $target -Value $changed
            }
            elseif ($case -ceq 'signature') {
                $changed = Read-EvidenceJson -Path $target
                $raw = [Convert]::FromBase64String([string]$changed['signature'])
                $raw[0] = $raw[0] -bxor 0x01
                $changed['signature'] = [Convert]::ToBase64String($raw)
                Write-TestJson -Path $target -Value $changed
            }
            else {
                $bytes = [System.IO.File]::ReadAllBytes($target)
                $bytes[0] = $bytes[0] -bxor 0x01
                [System.IO.File]::WriteAllBytes($target, $bytes)
            }
            (Test-EvidenceBundle -Path $caseRoot).Valid | Should -BeFalse -Because $case
        }
    }
}

Describe 'report-signer.ps1: signing mode and reason mapping' {
    It 'maps signing none to not-applicable(customer-config) and writes nothing' {
        $root = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        $bundleDir = New-TestBundle -Root $root
        $result = & $script:StagePath -Context (New-TestStageContext -ArtifactsDir $root -Signing none) -Options @{}
        $result.coverage.state | Should -BeExactly 'not-applicable'
        $result.coverage.reason | Should -BeExactly 'customer-config'
        Test-Path -LiteralPath (Get-EvidencePath -Name SignatureFile -BaseDirectory $bundleDir) | Should -BeFalse
    }

    It 'maps a missing export to unavailable(export-missing) and makes no Azure call' {
        $root = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        $bundleDir = New-TestBundle -Root $root -ExportState missing
        $result = & $script:StagePath -Context (New-TestStageContext -ArtifactsDir $root) -Options @{
            key = @{ vaultName = 'synthetic-vault'; keyName = 'synthetic-key'; keyVersion = 'synthetic-version-1' }
        }
        $result.coverage.state | Should -BeExactly 'unavailable'
        $result.coverage.reason | Should -BeExactly 'export-missing'
        Test-Path -LiteralPath (Get-EvidencePath -Name SignatureFile -BaseDirectory $bundleDir) | Should -BeFalse
        Should -Invoke -ModuleName ReportSigner -CommandName Invoke-ScanAzRest -Times 0 -Exactly
    }

    It 'maps a 403 to unavailable(rbac) and a timeout to unavailable(timeout)' {
        foreach ($case in @(
                @{ Failure = 'forbidden'; Reason = 'rbac' },
                @{ Failure = 'timeout'; Reason = 'timeout' }
            )) {
            $root = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
            $null = New-TestBundle -Root $root
            $script:MockState.Failure = $case.Failure
            $result = & $script:StagePath -Context (New-TestStageContext -ArtifactsDir $root) -Options @{
                key = @{ vaultName = 'synthetic-vault'; keyName = 'synthetic-key'; keyVersion = 'synthetic-version-1' }
            }
            $result.coverage.state | Should -BeExactly 'unavailable'
            $result.coverage.reason | Should -BeExactly $case.Reason
            $script:MockState.Failure = $null
        }
    }

    It 'maps no key configuration to unavailable(customer-config)' {
        $root = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        $null = New-TestBundle -Root $root
        $result = & $script:StagePath -Context (New-TestStageContext -ArtifactsDir $root) -Options @{}
        $result.coverage.state | Should -BeExactly 'unavailable'
        $result.coverage.reason | Should -BeExactly 'customer-config'
        Should -Invoke -ModuleName ReportSigner -CommandName Invoke-ScanAzRest -Times 0 -Exactly
    }

    It 'records a customer Sigstore attestation as external-unverified and never reports it signed' {
        $root = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        $bundleDir = New-TestBundle -Root $root
        $attestationPath = Get-EvidencePath -Name AttestationFile -BaseDirectory $bundleDir
        Write-TestJson -Path $attestationPath -Value ([ordered]@{ subject = 'synthetic'; predicateType = 'https://example.invalid/predicate' })
        $result = & $script:StagePath -Context (New-TestStageContext -ArtifactsDir $root -Signing sigstore) -Options @{}
        $result.coverage.state | Should -BeExactly 'complete'
        $signature = Test-ReportSignature -BundleDir $bundleDir
        $signature.State | Should -BeExactly 'external-unverified' -Because $signature.Detail
        (Test-EvidenceBundle -Path $bundleDir -RequireSigned).Valid | Should -BeFalse
        (Read-EvidenceJson -Path (Get-EvidencePath -Name SignatureFile -BaseDirectory $bundleDir))['provider'] | Should -BeExactly 'sigstore'
    }

    It 'maps a missing Sigstore attestation to unavailable(customer-config)' {
        $root = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        $null = New-TestBundle -Root $root
        $result = & $script:StagePath -Context (New-TestStageContext -ArtifactsDir $root -Signing sigstore) -Options @{}
        $result.coverage.state | Should -BeExactly 'unavailable'
        $result.coverage.reason | Should -BeExactly 'customer-config'
    }

    It 'signs natively by default and returns a complete stage-module result without changing bundle.json' {
        $root = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        $bundleDir = New-TestBundle -Root $root
        $bundlePath = Join-Path $bundleDir 'bundle.json'
        $before = [System.IO.File]::ReadAllBytes($bundlePath)
        $result = & $script:StagePath -Context (New-TestStageContext -ArtifactsDir $root) -Options @{
            key = @{ vaultName = 'synthetic-vault'; keyName = 'synthetic-key'; keyVersion = 'synthetic-version-1' }
        }
        $result.coverage.state | Should -BeExactly 'complete'
        $result.evidence.artifactPath | Should -BeExactly 'evidence/bundle/seal/signature.json'
        ([System.IO.File]::ReadAllBytes($bundlePath) -join ',') | Should -BeExactly ($before -join ',')
        (Test-ReportSignature -BundleDir $bundleDir).State | Should -BeExactly 'valid-unpinned'
    }
}

Describe 'ConvertTo-CosignInvocation: the optional tool-gateway adapter' {
    It 'builds the exact partial invocation from the committed cosign version' {
        $root = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        $bundleDir = New-TestBundle -Root $root
        $invocation = ConvertTo-CosignInvocation -BundleDir $bundleDir -KeyReference (Get-TestKeyReference) -Version '3.0.6'
        $invocation.tool | Should -BeExactly 'cosign'
        $invocation.version | Should -BeExactly '3.0.6'
        (@($invocation.invocation.command) -join '|') | Should -BeExactly 'sign-blob|--key|azurekms://synthetic-vault/synthetic-key|--bundle|seal/cosign.bundle.json|--yes|bundle.json'
    }

    It 'runs cosign only through an Invoke-OssTool test double and records the returned P1363 signature as provider cosign' {
        $root = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        $bundleDir = New-TestBundle -Root $root
        $state = $script:MockState
        $state | Add-Member -NotePropertyName BundleDir -NotePropertyValue $bundleDir -Force
        $state | Add-Member -NotePropertyName GatewayCalls -NotePropertyValue ([System.Collections.Generic.List[object]]::new()) -Force
        function global:Invoke-OssTool {
            param([Parameter(Mandatory)][object]$Invocation)
            $null = $Invocation
        }
        try {
            $captured = $state
            Mock -ModuleName ReportSigner -CommandName Invoke-OssTool -MockWith ({
                param($Invocation)
                $captured.GatewayCalls.Add($Invocation)
                $bundlePath = Join-Path $captured.BundleDir 'bundle.json'
                $digest = [System.Security.Cryptography.SHA256]::HashData([System.IO.File]::ReadAllBytes($bundlePath))
                $signature = $captured.Key.SignHash($digest, [System.Security.Cryptography.DSASignatureFormat]::IeeeP1363FixedFieldConcatenation)
                $output = Join-Path $captured.BundleDir 'seal' 'cosign.bundle.json'
                [void][System.IO.Directory]::CreateDirectory([System.IO.Path]::GetDirectoryName($output))
                $cosignBundle = [ordered]@{ messageSignature = [ordered]@{ signature = [Convert]::ToBase64String($signature) } }
                [System.IO.File]::WriteAllText($output, (ConvertTo-Json -InputObject $cosignBundle -Depth 5 -Compress), [System.Text.UTF8Encoding]::new($false))
                [pscustomobject]@{ state = 'succeeded'; exitCode = 0; stdout = ''; stderr = '' }
            }.GetNewClosure())

            $result = & $script:StagePath -Context (New-TestStageContext -ArtifactsDir $root) -Options @{
                engine = 'cosign'
                key = @{ vaultName = 'synthetic-vault'; keyName = 'synthetic-key'; keyVersion = 'synthetic-version-1' }
            }
            $because = 'stage coverage ' + (ConvertTo-Json -InputObject $result.coverage -Depth 6 -Compress)
            $state.GatewayCalls.Count | Should -Be 1 -Because $because
            Test-Path -LiteralPath (Join-Path $bundleDir 'seal' 'cosign.bundle.json') -PathType Leaf | Should -BeTrue
            $result.coverage.state | Should -BeExactly 'complete' -Because $because
            (@($state.GatewayCalls[0].invocation.command) -join '|') | Should -BeExactly 'sign-blob|--key|azurekms://synthetic-vault/synthetic-key|--bundle|seal/cosign.bundle.json|--yes|bundle.json'
            $sidecar = Read-EvidenceJson -Path (Get-EvidencePath -Name SignatureFile -BaseDirectory $bundleDir)
            $sidecar['provider'] | Should -BeExactly 'cosign'
            (Test-ReportSignature -BundleDir $bundleDir).State | Should -BeExactly 'valid-unpinned'
            Should -Invoke -ModuleName ReportSigner -CommandName Invoke-OssTool -Times 1 -Exactly
        }
        finally {
            Remove-Item -Path 'Function:\global:Invoke-OssTool' -Force -ErrorAction SilentlyContinue
            Remove-Item -Path 'Function:\Invoke-OssTool' -Force -ErrorAction SilentlyContinue
        }
    }

    It 'maps cosign without Invoke-OssTool to unavailable(tool-gateway) without direct process or network calls' {
        Remove-Item -Path 'Function:\global:Invoke-OssTool' -Force -ErrorAction SilentlyContinue
        Remove-Item -Path 'Function:\Invoke-OssTool' -Force -ErrorAction SilentlyContinue
        $root = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        $null = New-TestBundle -Root $root
        Remove-Module -Name OssToolGateway -Force -ErrorAction SilentlyContinue
        $result = & $script:StagePath -Context (New-TestStageContext -ArtifactsDir $root) -Options @{
            engine = 'cosign'
            key = @{ vaultName = 'synthetic-vault'; keyName = 'synthetic-key'; keyVersion = 'synthetic-version-1' }
        }
        $result.coverage.state | Should -BeExactly 'unavailable'
        $result.coverage.reason | Should -BeExactly 'tool-gateway'
        Should -Invoke -ModuleName ReportSigner -CommandName Invoke-ScanAzRest -Times 0 -Exactly
    }
}

Describe 'report-signer.json and hygiene' {
    It 'has the exact descriptor, defaults, options, key role and reason mappings' {
        $descriptorPath = Join-Path $script:RepoRoot 'src' 'manifests' 'catalog' 'stage-modules' 'score' 'report-signer.json'
        Test-Path -LiteralPath $descriptorPath -PathType Leaf | Should -BeTrue
        $descriptorSchema = [System.IO.File]::ReadAllText((Join-Path $script:RepoRoot 'src' 'manifests' 'schema' 'stage-module-descriptor.schema.json'))
        $descriptorText = [System.IO.File]::ReadAllText($descriptorPath)
        Test-Json -Json $descriptorText -Schema $descriptorSchema | Should -BeTrue
        $descriptor = Read-EvidenceJson -Path $descriptorPath
        $descriptor['stage'] | Should -BeExactly 'score'
        $descriptor['class'] | Should -BeExactly 'evidence-exporter'
        $descriptor['maturity'] | Should -BeExactly 'ga'
        $descriptor['native'] | Should -BeTrue
        $descriptor['required'] | Should -BeNullOrEmpty
        foreach ($cell in @($descriptor['defaults']['byCellType'].Values)) {
            $cell['enabled'] | Should -BeFalse
            $cell['mode'] | Should -BeExactly 'advisory'
            $cell['required'] | Should -BeFalse
        }
        $descriptor['options']['schema']['properties'].Contains('key') | Should -BeTrue
        $descriptor['options']['schema']['properties'].Contains('engine') | Should -BeTrue
        $descriptor['options']['schema']['properties'].Contains('pinnedThumbprint') | Should -BeTrue
        @($descriptor['reasons']) | Should -Contain 'export-missing'
        $keyRole = @($descriptor['identityRoles'] | Where-Object { $_['scope'] -ceq 'key' })
        $keyRole.Count | Should -Be 1
        $keyRole[0]['actions'] | Should -Contain 'Microsoft.KeyVault/vaults/keys/read'
        $keyRole[0]['actions'] | Should -Contain 'Microsoft.KeyVault/vaults/keys/sign/action'
    }

    It 'never uses a direct process, web call or Write-Host in the signer library, and no private-key block occurs in the signer files' {
        $moduleText = [System.IO.File]::ReadAllText($script:ModulePath)
        $moduleText | Should -Not -Match '\b(Invoke-WebRequest|Invoke-RestMethod|Start-Process|Write-Host)\b'
        $moduleText | Should -Not -Match '-----BEGIN ([A-Z0-9 ]*PRIVATE KEY)-----'
        $moduleText | Should -Not -Match 'ExportECPrivateKey|ExportPkcs8PrivateKey'
        $stageText = [System.IO.File]::ReadAllText($script:StagePath)
        $stageText | Should -Not -Match '\b(Invoke-WebRequest|Invoke-RestMethod|Start-Process|Write-Host)\b'
    }
}
}
