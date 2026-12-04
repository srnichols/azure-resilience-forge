#Requires -Version 7.4
#Requires -Modules Pester

[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSAvoidGlobalVars', '', Justification = 'The module-scope EvidenceStore mock records argument-array state through a global object.')]
param()

BeforeAll {
    $script:ModulesBefore = @(Get-Module -All | ForEach-Object { $_.Name })
    . (Join-Path $PSScriptRoot 'EvidenceBundle.Support.ps1')
    $script:RepoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..' '..' '..')).Path
    $script:LibraryRoot = Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'lib'
    $script:RetentionScript = Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'stage-modules' 'score' 'retention-manager.ps1'
    $script:CatalogDir = Join-Path $script:RepoRoot 'src' 'manifests' 'catalog' 'compliance'
    Import-Module (Join-Path $script:LibraryRoot 'EvidenceCommon.psm1') -Force
    Import-Module (Join-Path $script:LibraryRoot 'EvidenceStore.psm1') -Force
    Import-Module (Join-Path $script:LibraryRoot 'ComplianceMapping.psm1')
    $script:Account = 'stevidence0001'
    $script:Container = 'evidence-bundles'
    $script:Blob = 'run-0001/results/score-auditor-report.json'

    function Initialize-RetentionBundle {
        [CmdletBinding()]
        param([Parameter(Mandatory)][string]$ArtifactsDir)

        $bundle = Join-Path $ArtifactsDir 'evidence' 'bundle'
        [void][System.IO.Directory]::CreateDirectory((Join-Path $bundle 'seal'))
        [void][System.IO.Directory]::CreateDirectory((Join-Path $bundle 'results'))
        $file = @{
            'report.html' = '<!doctype html><html lang="en"><body>report</body></html>'
            'results/score-auditor-report.json' = '{"schemaVersion":"2.0"}'
            'seal/signature.json' = '{"schema":"forge.evidence-signature/1"}'
            'bundle.json' = '{"schemaVersion":"1.0"}'
        }
        foreach ($relative in $file.Keys) {
            $path = Join-Path $bundle ($relative.Replace('/', [string][System.IO.Path]::DirectorySeparatorChar))
            [void][System.IO.Directory]::CreateDirectory((Split-Path -Parent $path))
            [System.IO.File]::WriteAllText($path, [string]$file[$relative], [System.Text.UTF8Encoding]::new($false))
        }
        $bundle
    }

    function Write-RetentionLedgerSidecar {
        # The sidecar of the ledger step, as the states that LedgerAnchor.psm1 writes it in: only an anchored one is final.
        [CmdletBinding()]
        param([Parameter(Mandatory)][string]$BundleDirectory, [Parameter(Mandatory)][string]$Text)

        [System.IO.File]::WriteAllText((Join-Path $BundleDirectory 'seal' 'ledger.json'), $Text, [System.Text.UTF8Encoding]::new($false))
    }

    function New-RetentionContext {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'Builds a test context object in memory.')]
        [CmdletBinding()]
        param([Parameter(Mandatory)][string]$ArtifactsDir)

        [pscustomobject][ordered]@{
            RunId = 'run-0001'
            ArtifactsDir = $ArtifactsDir
            Manifest = [pscustomobject][ordered]@{
                metadata = [pscustomobject][ordered]@{ name = 'fixture' }
                spec = [pscustomobject][ordered]@{
                    evidence = [pscustomobject][ordered]@{ retentionDays = 30; frameworks = @('SYN-1') }
                }
            }
        }
    }

    function Get-ThrownError {
        [CmdletBinding()]
        param([Parameter(Mandatory)][scriptblock]$Script)
        try { & $Script }
        catch { return $_ }
        $null
    }
}

AfterAll {
    Remove-Variable -Name XEvidenceRetentionUpload, XEvidenceRetentionBytes, XEvidenceRetentionExpiry -Scope Global -ErrorAction SilentlyContinue
    Remove-ModuleLoadedSince -Before $script:ModulesBefore -RepoRoot $script:RepoRoot
}

Describe 'EvidenceStore retention support commands' {
    BeforeEach {
        Mock -ModuleName EvidenceStore -CommandName Invoke-EvidenceAz { throw 'unexpected evidence az call' }
        Mock -ModuleName EvidenceStore -CommandName Invoke-EvidenceAz -ParameterFilter {
            (($ArgumentList | Select-Object -First 3) -join ' ') -ceq 'storage blob show'
        } {
            '{"size":12,"properties":{"contentLength":12,"immutabilityPolicy":{"mode":"Unlocked","expiryTime":"2027-01-01T00:00:00Z"},"legalHold":false}}'
        }
        Mock -ModuleName EvidenceStore -CommandName Invoke-EvidenceAz -ParameterFilter {
            (($ArgumentList | Select-Object -First 4) -join ' ') -ceq 'storage blob immutability-policy set'
        } { '' }
        Mock -ModuleName EvidenceStore -CommandName Invoke-EvidenceAz -ParameterFilter {
            (($ArgumentList | Select-Object -First 3) -join ' ') -ceq 'storage blob set-legal-hold'
        } { '' }
    }

    It 'extends the unlocked per-blob policy through the one seam' {
        InModuleScope EvidenceStore -Parameters @{
            Account = $script:Account
            Container = $script:Container
            Blob = $script:Blob
        } {
            param($Account, $Container, $Blob)
            Set-EvidenceBlobPolicy -Account $Account -Container $Container -Name $Blob -PolicyMode Unlocked -ImmutableUntil '2027-02-01T00:00:00Z'
        }

        Should -Invoke -ModuleName EvidenceStore -CommandName Invoke-EvidenceAz -Times 1 -Exactly -ParameterFilter {
            (($ArgumentList | Select-Object -First 4) -join ' ') -ceq 'storage blob immutability-policy set' -and
            $ArgumentList -contains '--policy-mode' -and $ArgumentList -contains 'Unlocked' -and
            $ArgumentList -contains '--expiry-time' -and $ArgumentList -contains '2027-02-01T00:00:00Z' -and
            $ArgumentList -contains '--auth-mode' -and $ArgumentList -contains 'login'
        }
    }

    It 'refuses Locked and an earlier expiry before a state-changing call' -ForEach @(
        @{ Label = 'Locked'; PolicyMode = 'Locked'; ImmutableUntil = '2028-01-01T00:00:00Z'; Reason = 'policy-mode' }
        @{ Label = 'shorter'; PolicyMode = 'Unlocked'; ImmutableUntil = '2026-12-31T23:59:59Z'; Reason = 'immutability-expiry' }
    ) {
        $errorRecord = Get-ThrownError -Script {
            InModuleScope EvidenceStore -Parameters @{
                Account = $script:Account
                Container = $script:Container
                Blob = $script:Blob
                PolicyMode = $PolicyMode
                ImmutableUntil = $ImmutableUntil
            } {
                param($Account, $Container, $Blob, $PolicyMode, $ImmutableUntil)
                Set-EvidenceBlobPolicy -Account $Account -Container $Container -Name $Blob -PolicyMode $PolicyMode -ImmutableUntil $ImmutableUntil
            }
        }
        $errorRecord.FullyQualifiedErrorId | Should -BeExactly 'EvidenceStoreArgumentInvalid'
        $errorRecord.Exception.Reason | Should -BeExactly $Reason
        Should -Invoke -ModuleName EvidenceStore -CommandName Invoke-EvidenceAz -Times 0 -Exactly -ParameterFilter {
            (($ArgumentList | Select-Object -First 4) -join ' ') -ceq 'storage blob immutability-policy set'
        }
    }

    It 'requires approval before setting or clearing a legal hold' {
        { InModuleScope EvidenceStore { Set-EvidenceLegalHold -Account 'stevidence0001' -Container 'evidence-bundles' -Name 'run/a.json' } } |
            Should -Throw
        { InModuleScope EvidenceStore { Clear-EvidenceLegalHold -Account 'stevidence0001' -Container 'evidence-bundles' -Name 'run/a.json' } } |
            Should -Throw
        Should -Invoke -ModuleName EvidenceStore -CommandName Invoke-EvidenceAz -Times 0 -Exactly -ParameterFilter {
            (($ArgumentList | Select-Object -First 3) -join ' ') -ceq 'storage blob set-legal-hold'
        }
    }

    It 'sets and clears legal hold only after approval' {
        InModuleScope EvidenceStore {
            Set-EvidenceLegalHold -Account 'stevidence0001' -Container 'evidence-bundles' -Name 'run/a.json' -Approved
            Clear-EvidenceLegalHold -Account 'stevidence0001' -Container 'evidence-bundles' -Name 'run/a.json' -Approved
        }

        Should -Invoke -ModuleName EvidenceStore -CommandName Invoke-EvidenceAz -Times 1 -Exactly -ParameterFilter {
            (($ArgumentList | Select-Object -First 3) -join ' ') -ceq 'storage blob set-legal-hold' -and
            $ArgumentList -contains '--legal-hold' -and $ArgumentList -contains 'true'
        }
        Should -Invoke -ModuleName EvidenceStore -CommandName Invoke-EvidenceAz -Times 1 -Exactly -ParameterFilter {
            (($ArgumentList | Select-Object -First 3) -join ' ') -ceq 'storage blob set-legal-hold' -and
            $ArgumentList -contains '--legal-hold' -and $ArgumentList -contains 'false'
        }
    }

    It 'keeps the pinned public surface at five commands' {
        (@((Get-Module EvidenceStore).ExportedFunctions.Keys | Sort-Object) -join ',') |
            Should -BeExactly 'Get-EvidenceBlobList,Get-EvidenceBlobState,Get-EvidenceContainerList,Read-EvidenceBlob,Write-EvidenceBlob'
    }
}

Describe 'retention-manager' {
    BeforeEach {
        $script:CaseDirectory = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        [void][System.IO.Directory]::CreateDirectory($script:CaseDirectory)
        $script:BundleDirectory = Initialize-RetentionBundle -ArtifactsDir $script:CaseDirectory
        $script:Context = New-RetentionContext -ArtifactsDir $script:CaseDirectory
        $script:UploadName = [System.Collections.Generic.List[string]]::new()
        $script:StoreBytes = [System.Collections.Generic.Dictionary[string, byte[]]]::new([System.StringComparer]::Ordinal)
        $global:XEvidenceRetentionUpload = $script:UploadName
        $global:XEvidenceRetentionBytes = $script:StoreBytes

        Mock -ModuleName EvidenceStore -CommandName Invoke-EvidenceAz { throw 'unexpected evidence az call' }
        Mock -ModuleName EvidenceStore -CommandName Invoke-EvidenceAz -ParameterFilter {
            (($ArgumentList | Select-Object -First 3) -join ' ') -ceq 'storage blob upload'
        } {
            $nameAt = [array]::IndexOf($ArgumentList, '--name') + 1
            $fileAt = [array]::IndexOf($ArgumentList, '--file') + 1
            $blobName = [string]$ArgumentList[$nameAt]
            # create-only, as the service is: a name that is stored answers BlobAlreadyExists and no upload happens
            if ($global:XEvidenceRetentionBytes.ContainsKey($blobName)) { throw [EvidenceStoreCallFailed]::new(1, 'BlobAlreadyExists', 'The blob already exists.') }
            $global:XEvidenceRetentionUpload.Add($blobName)
            $global:XEvidenceRetentionBytes[$blobName] = [byte[]]([System.IO.File]::ReadAllBytes([string]$ArgumentList[$fileAt]))
            ''
        }
        Mock -ModuleName EvidenceStore -CommandName Invoke-EvidenceAz -ParameterFilter {
            (($ArgumentList | Select-Object -First 3) -join ' ') -ceq 'storage blob show'
        } {
            $nameAt = [array]::IndexOf($ArgumentList, '--name') + 1
            $blobName = [string]$ArgumentList[$nameAt]
            $length = if ($global:XEvidenceRetentionBytes.ContainsKey($blobName)) { $global:XEvidenceRetentionBytes[$blobName].Length } else { 0 }
            ConvertTo-Json -InputObject ([ordered]@{
                    size = $length
                    properties = [ordered]@{
                        contentLength = $length
                        immutabilityPolicy = [ordered]@{ mode = 'Unlocked'; expiryTime = '2099-01-01T00:00:00Z' }
                        legalHold = $false
                        lastModified = '2026-12-01T00:00:00Z'
                    }
                    versionId = '2026-12-01T00:00:00Z'
                    metadata = [ordered]@{}
                }) -Depth 10 -Compress
        }
        Mock -ModuleName EvidenceStore -CommandName Invoke-EvidenceAz -ParameterFilter {
            (($ArgumentList | Select-Object -First 3) -join ' ') -ceq 'storage blob download'
        } {
            $nameAt = [array]::IndexOf($ArgumentList, '--name') + 1
            $fileAt = [array]::IndexOf($ArgumentList, '--file') + 1
            $blobName = [string]$ArgumentList[$nameAt]
            [System.IO.File]::WriteAllBytes([string]$ArgumentList[$fileAt], [byte[]]$global:XEvidenceRetentionBytes[$blobName])
            ''
        }
        Mock -CommandName Start-Sleep { }
    }

    It 'publishes create-only files, verifies every blob and writes bundle.json last' {
        $result = & $script:RetentionScript -Context $script:Context -Options @{ account = $script:Account; container = $script:Container } -Confirm:$false

        $result.coverage.state | Should -BeExactly 'complete' -Because (($result.findings.title -join '; '))
        @($script:UploadName).Count | Should -Be 4
        @($script:UploadName)[-1] | Should -BeExactly 'run-0001/bundle.json'
        Should -Invoke -ModuleName EvidenceStore -CommandName Invoke-EvidenceAz -Times 4 -Exactly -ParameterFilter {
            (($ArgumentList | Select-Object -First 3) -join ' ') -ceq 'storage blob upload'
        }
        Should -Invoke -ModuleName EvidenceStore -CommandName Invoke-EvidenceAz -Times 4 -Exactly -ParameterFilter {
            (($ArgumentList | Select-Object -First 3) -join ' ') -ceq 'storage blob download'
        }
        Should -Invoke -CommandName Start-Sleep -Times 1 -Exactly -ParameterFilter { $Seconds -eq 35 }
        $statePath = Join-Path $script:CaseDirectory 'evidence' 'retention-state.json'
        $state = Read-EvidenceJson -Path $statePath
        $state.retentionDays | Should -Be 30
        @($state.blobs).Count | Should -Be 4
        @($state.blobs | Where-Object { $_.hashVerified -eq $true }).Count | Should -Be 4
    }

    It 'takes the largest reviewed hint of the manifest frameworks, as the mapper maps them, and not the hint of another framework' {
        $catalog = Join-Path $script:CaseDirectory 'catalog'
        [void][System.IO.Directory]::CreateDirectory($catalog)
        $hint = @{ 'nis2' = '[{ "days": 450, "source": "synthetic-policy", "reviewStatus": "reviewed" }]'; 'hipaa' = '[{ "days": 5000, "source": "another-framework", "reviewStatus": "reviewed" }]'; 'soc2' = '[]' }
        foreach ($id in $hint.Keys) {
            $text = [System.IO.File]::ReadAllText((Join-Path $script:CatalogDir ($id + '.json'))).Replace('"retentionHints": []', '"retentionHints": ' + $hint[$id])
            [System.IO.File]::WriteAllText((Join-Path $catalog ($id + '.json')), $text, [System.Text.UTF8Encoding]::new($false))
        }
        $script:Context.Manifest.spec.evidence.frameworks = @('NIS2')
        $original = InModuleScope ComplianceMapping { $script:DefaultCatalogDirectory }
        InModuleScope ComplianceMapping -Parameters @{ Directory = $catalog } { param($Directory) $script:DefaultCatalogDirectory = $Directory }
        try {
            $mapper = Invoke-ComplianceMapper -Context $script:Context -Confirm:$false
            $result = & $script:RetentionScript -Context $script:Context -Options @{ account = $script:Account; container = $script:Container } -Confirm:$false
        }
        finally { InModuleScope ComplianceMapping -Parameters @{ Directory = $original } { param($Directory) $script:DefaultCatalogDirectory = $Directory } }

        $mapper.coverage.state | Should -BeExactly 'complete' -Because (ConvertTo-Json -InputObject $mapper -Depth 8 -Compress)
        @((Read-EvidenceJson -Path (Join-Path $script:CaseDirectory 'evidence' 'work' 'compliance-mapping.json')) | ForEach-Object { $_['id'] }) | Should -Be @('nis2')
        $result.coverage.state | Should -BeExactly 'complete' -Because (($result.findings.title -join '; '))
        $state = Read-EvidenceJson -Path (Join-Path $script:CaseDirectory 'evidence' 'retention-state.json')
        $state.retentionDays | Should -Be 450
        $state.retentionSource | Should -BeExactly 'compliance-hint'
        $state.retentionHint.source | Should -BeExactly 'synthetic-policy'
    }

    It 'keeps the manifest period when no framework of the manifest has a reviewed hint, whatever the catalog holds' {
        $catalog = Join-Path $script:CaseDirectory 'catalog'
        [void][System.IO.Directory]::CreateDirectory($catalog)
        foreach ($id in @('nis2', 'hipaa')) {
            $text = [System.IO.File]::ReadAllText((Join-Path $script:CatalogDir ($id + '.json')))
            if ($id -ceq 'hipaa') { $text = $text.Replace('"retentionHints": []', '"retentionHints": [{ "days": 5000, "source": "another-framework", "reviewStatus": "reviewed" }]') }
            [System.IO.File]::WriteAllText((Join-Path $catalog ($id + '.json')), $text, [System.Text.UTF8Encoding]::new($false))
        }
        $script:Context.Manifest.spec.evidence.frameworks = @('NIS2')
        $original = InModuleScope ComplianceMapping { $script:DefaultCatalogDirectory }
        InModuleScope ComplianceMapping -Parameters @{ Directory = $catalog } { param($Directory) $script:DefaultCatalogDirectory = $Directory }
        try { $result = & $script:RetentionScript -Context $script:Context -Options @{ account = $script:Account; container = $script:Container } -Confirm:$false }
        finally { InModuleScope ComplianceMapping -Parameters @{ Directory = $original } { param($Directory) $script:DefaultCatalogDirectory = $Directory } }

        $result.coverage.state | Should -BeExactly 'complete' -Because (($result.findings.title -join '; '))
        $state = Read-EvidenceJson -Path (Join-Path $script:CaseDirectory 'evidence' 'retention-state.json')
        $state.retentionDays | Should -Be 30
        $state.retentionSource | Should -BeExactly 'manifest-or-default'
    }

    It 'extends a short policy and accepts the read-back of the extension at any clock reading' {
        $global:XEvidenceRetentionExpiry = [System.Collections.Generic.Dictionary[string, string]]::new([System.StringComparer]::Ordinal)
        Mock -ModuleName EvidenceStore -CommandName Invoke-EvidenceAz -ParameterFilter {
            (($ArgumentList | Select-Object -First 3) -join ' ') -ceq 'storage blob show'
        } {
            $blobName = [string]$ArgumentList[[array]::IndexOf($ArgumentList, '--name') + 1]
            $length = if ($global:XEvidenceRetentionBytes.ContainsKey($blobName)) { $global:XEvidenceRetentionBytes[$blobName].Length } else { 0 }
            $expiry = if ($global:XEvidenceRetentionExpiry.ContainsKey($blobName)) { $global:XEvidenceRetentionExpiry[$blobName] } else { '2000-01-01T00:00:00Z' }
            ConvertTo-Json -InputObject ([ordered]@{
                    size = $length
                    properties = [ordered]@{ contentLength = $length; immutabilityPolicy = [ordered]@{ mode = 'Unlocked'; expiryTime = $expiry }; legalHold = $false; lastModified = '2026-12-01T00:00:00Z' }
                    versionId = '2026-12-01T00:00:00Z'
                    metadata = [ordered]@{}
                }) -Depth 10 -Compress
        }
        Mock -ModuleName EvidenceStore -CommandName Invoke-EvidenceAz -ParameterFilter {
            (($ArgumentList | Select-Object -First 4) -join ' ') -ceq 'storage blob immutability-policy set'
        } {
            $global:XEvidenceRetentionExpiry[[string]$ArgumentList[[array]::IndexOf($ArgumentList, '--name') + 1]] = [string]$ArgumentList[[array]::IndexOf($ArgumentList, '--expiry-time') + 1]
            ''
        }

        $before = [datetimeoffset]::UtcNow
        $result = & $script:RetentionScript -Context $script:Context -Options @{ account = $script:Account; container = $script:Container } -Confirm:$false

        $result.coverage.state | Should -BeExactly 'complete' -Because (($result.findings.title -join '; '))
        Should -Invoke -ModuleName EvidenceStore -CommandName Invoke-EvidenceAz -Times 4 -Exactly -ParameterFilter {
            (($ArgumentList | Select-Object -First 4) -join ' ') -ceq 'storage blob immutability-policy set'
        }
        $state = Read-EvidenceJson -Path (Join-Path $script:CaseDirectory 'evidence' 'retention-state.json')
        foreach ($blob in @($state.blobs)) {
            [datetimeoffset]::Parse([string]$blob.immutableUntil, [System.Globalization.CultureInfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::AssumeUniversal) | Should -BeGreaterOrEqual $before.AddDays(30)
        }
    }

    It 'stores only the files that are not stored yet on a later run, replaces its own state and waits for nothing it did not write' {
        $first = & $script:RetentionScript -Context $script:Context -Options @{ account = $script:Account; container = $script:Container } -Confirm:$false
        $first.coverage.state | Should -BeExactly 'complete' -Because (($first.findings.title -join '; '))
        @($script:UploadName).Count | Should -Be 4

        Write-RetentionLedgerSidecar -BundleDirectory $script:BundleDirectory -Text '{"schema":"forge.evidence-ledger/1","state":"anchored","transactionId":"2.1"}'
        $second = & $script:RetentionScript -Context $script:Context -Options @{ account = $script:Account; container = $script:Container } -Confirm:$false
        $second.coverage.state | Should -BeExactly 'complete' -Because (($second.findings.title -join '; '))
        @($script:UploadName).Count | Should -Be 5
        @($script:UploadName)[-1] | Should -BeExactly 'run-0001/seal/ledger.json'
        $state = Read-EvidenceJson -Path (Join-Path $script:CaseDirectory 'evidence' 'retention-state.json')
        @($state.blobs).Count | Should -Be 5
        @($state.blobs | Where-Object { $_.path -ceq 'seal/ledger.json' -and $_.hashVerified -eq $true }).Count | Should -Be 1

        $third = & $script:RetentionScript -Context $script:Context -Options @{ account = $script:Account; container = $script:Container } -Confirm:$false
        $third.coverage.state | Should -BeExactly 'complete' -Because (($third.findings.title -join '; '))
        @($script:UploadName).Count | Should -Be 5
        Should -Invoke -CommandName Start-Sleep -Times 2 -Exactly
    }

    It 'refuses to replace a retention state that is unreadable or belongs to another run, account or container' -ForEach @(
        @{ Label = 'unreadable'; Text = '{"runId":' }
        @{ Label = 'another run'; Text = '{"schemaVersion":"1.0","runId":"run-9999","account":"stevidence0001","container":"evidence-bundles","blobs":[]}' }
        @{ Label = 'another account'; Text = '{"schemaVersion":"1.0","runId":"run-0001","account":"stother000002","container":"evidence-bundles","blobs":[]}' }
        @{ Label = 'another container'; Text = '{"schemaVersion":"1.0","runId":"run-0001","account":"stevidence0001","container":"other-container","blobs":[]}' }
    ) {
        $statePath = Join-Path $script:CaseDirectory 'evidence' 'retention-state.json'
        [System.IO.File]::WriteAllText($statePath, $Text, [System.Text.UTF8Encoding]::new($false))

        $result = & $script:RetentionScript -Context $script:Context -Options @{ account = $script:Account; container = $script:Container } -Confirm:$false

        $result.coverage.state | Should -BeExactly 'unavailable'
        $result.coverage.reason | Should -BeExactly 'retention'
        @($result.findings | Where-Object { $_.id -ceq 'retention-state-invalid' }).Count | Should -Be 1
        @($script:UploadName).Count | Should -Be 0
        [System.IO.File]::ReadAllText($statePath) | Should -BeExactly $Text
    }

    It 'publishes an anchored ledger sidecar after the signature and before bundle.json' {
        Write-RetentionLedgerSidecar -BundleDirectory $script:BundleDirectory -Text '{"schema":"forge.evidence-ledger/1","state":"anchored","transactionId":"2.1"}'

        $result = & $script:RetentionScript -Context $script:Context -Options @{ account = $script:Account; container = $script:Container } -Confirm:$false

        $result.coverage.state | Should -BeExactly 'complete' -Because (($result.findings.title -join '; '))
        @($script:UploadName).Count | Should -Be 5
        @($script:UploadName)[-3..-1] | Should -Be @('run-0001/seal/signature.json', 'run-0001/seal/ledger.json', 'run-0001/bundle.json')
    }

    It 'keeps a ledger sidecar that is <Label> out of the publication, says why and stays partial' -ForEach @(
        @{ Label = 'pending'; Text = '{"schema":"forge.evidence-ledger/1","state":"pending"}' }
        @{ Label = 'failed'; Text = '{"schema":"forge.evidence-ledger/1","state":"failed","error":{"code":"LedgerForbidden","message":"refused"}}' }
        @{ Label = 'not JSON'; Text = '{"state":' }
        @{ Label = 'without a state'; Text = '{"schema":"forge.evidence-ledger/1"}' }
        @{ Label = 'in a state that nobody writes'; Text = '{"schema":"forge.evidence-ledger/1","state":"unanchored"}' }
        @{ Label = 'a state inside an array'; Text = '{"schema":"forge.evidence-ledger/1","state":["anchored"]}' }
        @{ Label = 'a member spelled State'; Text = '{"schema":"forge.evidence-ledger/1","State":"anchored"}' }
        @{ Label = 'a state with a soft hyphen in it'; Text = '{"schema":"forge.evidence-ledger/1","state":"anch\u00ADored"}' }
        @{ Label = 'a state with a zero-width space after it'; Text = '{"schema":"forge.evidence-ledger/1","state":"anchored\u200B"}' }
    ) {
        Write-RetentionLedgerSidecar -BundleDirectory $script:BundleDirectory -Text $Text

        $result = & $script:RetentionScript -Context $script:Context -Options @{ account = $script:Account; container = $script:Container } -Confirm:$false

        $result.coverage.state | Should -BeExactly 'partial' -Because (ConvertTo-Json -InputObject $result.coverage -Depth 6 -Compress)
        $result.coverage.reason | Should -BeExactly 'retention'
        $result.coverage.scope.total | Should -Be 5
        $result.coverage.scope.inspected | Should -Be 4
        $result.coverage.scope.skipped | Should -Be 1
        $finding = @($result.findings | Where-Object { $_.id -ceq 'ledger-sidecar-not-final' })
        $finding.Count | Should -Be 1
        $finding[0].severity | Should -BeExactly 'medium'
        $finding[0].evidenceRef | Should -BeExactly 'seal/ledger.json'
        @($result.findings | Where-Object { $_.id -ceq 'retention-verified' }).Count | Should -Be 0
        @($script:UploadName).Count | Should -Be 4
        @($script:UploadName) | Should -Not -Contain 'run-0001/seal/ledger.json'
        @($script:UploadName)[-1] | Should -BeExactly 'run-0001/bundle.json'
        $state = Read-EvidenceJson -Path (Join-Path $script:CaseDirectory 'evidence' 'retention-state.json')
        @($state['blobs']).Count | Should -Be 4
        @($state['skipped']).Count | Should -Be 1
        $state['skipped'][0]['path'] | Should -BeExactly 'seal/ledger.json'
        $state['skipped'][0]['reason'] | Should -BeExactly 'ledger-sidecar-not-final'
    }

    It 'publishes the sidecar on a later run once it is anchored, and the state then names every file' {
        Write-RetentionLedgerSidecar -BundleDirectory $script:BundleDirectory -Text '{"schema":"forge.evidence-ledger/1","state":"pending"}'
        $first = & $script:RetentionScript -Context $script:Context -Options @{ account = $script:Account; container = $script:Container } -Confirm:$false
        $first.coverage.state | Should -BeExactly 'partial'
        @($script:UploadName).Count | Should -Be 4

        Write-RetentionLedgerSidecar -BundleDirectory $script:BundleDirectory -Text '{"schema":"forge.evidence-ledger/1","state":"anchored","transactionId":"2.1"}'
        $second = & $script:RetentionScript -Context $script:Context -Options @{ account = $script:Account; container = $script:Container } -Confirm:$false

        $second.coverage.state | Should -BeExactly 'complete' -Because (($second.findings.title -join '; '))
        @($script:UploadName).Count | Should -Be 5
        @($script:UploadName)[-1] | Should -BeExactly 'run-0001/seal/ledger.json'
        $state = Read-EvidenceJson -Path (Join-Path $script:CaseDirectory 'evidence' 'retention-state.json')
        @($state['blobs']).Count | Should -Be 5
        $state.Contains('skipped') | Should -BeFalse
    }

    It 'reaches the signature before a ledger sidecar that the store holds with other bytes, and overwrites nothing' {
        $published = [System.Text.UTF8Encoding]::new($false).GetBytes('{"schema":"forge.evidence-ledger/1","state":"failed","error":{"code":"LedgerForbidden","message":"refused"}}')
        $script:StoreBytes['run-0001/seal/ledger.json'] = [byte[]]$published
        Write-RetentionLedgerSidecar -BundleDirectory $script:BundleDirectory -Text '{"schema":"forge.evidence-ledger/1","state":"anchored","transactionId":"2.1"}'

        $result = & $script:RetentionScript -Context $script:Context -Options @{ account = $script:Account; container = $script:Container } -Confirm:$false

        $result.coverage.state | Should -BeExactly 'unavailable'
        $result.coverage.reason | Should -BeExactly 'retention'
        $finding = @($result.findings | Where-Object { $_.id -ceq 'retention-existing-hash-mismatch' -and $_.severity -ceq 'high' })
        $finding.Count | Should -Be 1
        $finding[0].evidenceRef | Should -BeExactly 'run-0001/seal/ledger.json'
        @($script:UploadName) | Should -Contain 'run-0001/seal/signature.json'
        @($script:UploadName) | Should -Not -Contain 'run-0001/seal/ledger.json'
        Get-EvidenceHash -Bytes ([byte[]]$script:StoreBytes['run-0001/seal/ledger.json']) | Should -BeExactly (Get-EvidenceHash -Bytes ([byte[]]$published))
        Test-Path -LiteralPath (Join-Path $script:CaseDirectory 'evidence' 'retention-state.json') | Should -BeFalse
    }

    It 'fails closed when a create-only exists result reads back different bytes' {
        Mock -ModuleName EvidenceStore -CommandName Invoke-EvidenceAz -ParameterFilter {
            (($ArgumentList | Select-Object -First 3) -join ' ') -ceq 'storage blob upload' -and
            (($ArgumentList[[array]::IndexOf($ArgumentList, '--name') + 1]) -ceq 'run-0001/report.html')
        } {
            $global:XEvidenceRetentionUpload.Add('run-0001/report.html')
            throw [EvidenceStoreCallFailed]::new(1, 'BlobAlreadyExists', 'The blob already exists.')
        }
        Mock -ModuleName EvidenceStore -CommandName Invoke-EvidenceAz -ParameterFilter {
            (($ArgumentList | Select-Object -First 3) -join ' ') -ceq 'storage blob download' -and
            (($ArgumentList[[array]::IndexOf($ArgumentList, '--name') + 1]) -ceq 'run-0001/report.html')
        } {
            $fileAt = [array]::IndexOf($ArgumentList, '--file') + 1
            [System.IO.File]::WriteAllBytes([string]$ArgumentList[$fileAt], [byte[]](1, 2, 3))
            ''
        }
        Mock -ModuleName EvidenceStore -CommandName Invoke-EvidenceAz -ParameterFilter {
            (($ArgumentList | Select-Object -First 3) -join ' ') -ceq 'storage blob show' -and
            (($ArgumentList[[array]::IndexOf($ArgumentList, '--name') + 1]) -ceq 'run-0001/report.html')
        } { '{"size":3,"properties":{"contentLength":3}}' }

        $result = & $script:RetentionScript -Context $script:Context -Options @{ account = $script:Account; container = $script:Container } -Confirm:$false

        $result.coverage.state | Should -BeExactly 'unavailable'
        $result.coverage.reason | Should -BeExactly 'retention'
        @($result.findings | Where-Object { $_.severity -ceq 'high' }).Count | Should -BeGreaterThan 0
        Test-Path -LiteralPath (Join-Path $script:CaseDirectory 'evidence' 'retention-state.json') | Should -BeFalse
    }
}
