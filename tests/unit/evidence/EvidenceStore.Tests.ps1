#Requires -Version 7.4
#Requires -Modules Pester

[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSAvoidGlobalVars', '', Justification = 'The native az stub and module-scope mocks need one global recording state that AfterAll removes.')]
param()

BeforeDiscovery {
    $script:ForbiddenArgument = @(
        @{ Label = 'a missing auth mode'; Argument = @('storage', 'blob', 'show', '--account-name', 'stevidence0001') }
        @{ Label = 'a key flag'; Argument = @('storage', 'blob', 'show', '--account-key', 'secret', '--auth-mode', 'login') }
        @{ Label = 'a SAS flag'; Argument = @('storage', 'blob', 'show', '--sas-token', 'secret', '--auth-mode', 'login') }
        @{ Label = 'a connection string flag'; Argument = @('storage', 'blob', 'show', '--connection-string', 'secret', '--auth-mode', 'login') }
        @{ Label = 'a blob URL flag'; Argument = @('storage', 'blob', 'show', '--blob-url', 'secret', '--auth-mode', 'login') }
        @{ Label = 'key auth'; Argument = @('storage', 'blob', 'show', '--auth-mode', 'key') }
        @{ Label = 'equals key auth'; Argument = @('storage', 'blob', 'show', '--auth-mode=key') }
        @{ Label = 'duplicate login auth'; Argument = @('storage', 'blob', 'show', '--auth-mode', 'login', '--auth-mode', 'login') }
    )
    $script:ForbiddenCommand = @('delete', 'delete-batch', 'immutability-policy', 'copy', 'set-tier')
}

BeforeAll {
    $script:ModulesBefore = @(Get-Module -All | ForEach-Object { $_.Name })
    . (Join-Path $PSScriptRoot 'EvidenceBundle.Support.ps1')
    $script:RepoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..' '..' '..')).Path
    $script:LibDirectory = Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'lib'
    $script:ModulePath = Join-Path $script:LibDirectory 'EvidenceStore.psm1'
    $script:FixtureRoot = Join-Path $script:RepoRoot 'tests' 'evidence' 'fixtures' 'export'
    Import-Module (Join-Path $script:LibDirectory 'EvidenceCommon.psm1')
    Import-Module $script:ModulePath

    $script:Account = 'stevidence0001'
    $script:Container = 'am-bcdrvalidationresult-cl'
    $script:Name = '2026/10/20/11-00/row-00001.json'
    $script:StorageVariable = @('AZURE_STORAGE_KEY', 'AZURE_STORAGE_SAS_TOKEN', 'AZURE_STORAGE_CONNECTION_STRING', 'AZURE_STORAGE_SERVICE_ENDPOINT')
    $script:PreviousFunction = Get-Command -Name az -CommandType Function -ErrorAction SilentlyContinue
    $global:XEvidenceAzCalls = [System.Collections.Generic.List[object]]::new()
    $global:XEvidenceAzAction = { throw 'unexpected native az call' }

    function global:az {
        param([Parameter(ValueFromRemainingArguments = $true)][object[]]$ArgumentList)
        $argsText = [string[]]@($ArgumentList | ForEach-Object { [string]$_ })
        $environment = [ordered]@{}
        foreach ($name in $script:StorageVariable) {
            $environment[$name] = [System.Environment]::GetEnvironmentVariable($name)
        }
        $global:XEvidenceAzCalls.Add([pscustomobject]@{ Argument = $argsText; Environment = $environment })
        & $global:XEvidenceAzAction $argsText
    }

    function Get-ThrownError {
        [CmdletBinding()]
        param([Parameter(Mandatory)][scriptblock]$Script)
        try { & $Script }
        catch { return $_ }
        $null
    }

    function Get-ArgumentText {
        [CmdletBinding()]
        param([Parameter(Mandatory)][object[]]$Argument)
        $Argument | ForEach-Object { [string]$_ }
    }
}

AfterAll {
    if ($null -ne $script:PreviousFunction) {
        Set-Item -LiteralPath 'Function:\az' -Value ([scriptblock]::Create($script:PreviousFunction.Definition))
    }
    else {
        Remove-Item -LiteralPath 'Function:\az' -ErrorAction SilentlyContinue
    }
    Remove-Variable -Name XEvidenceAzCalls, XEvidenceAzAction -Scope Global -ErrorAction SilentlyContinue
    Remove-ModuleLoadedSince -Before $script:ModulesBefore -RepoRoot $script:RepoRoot
}

Describe 'EvidenceStore public argument arrays' {
    BeforeEach {
        Mock -ModuleName EvidenceStore -CommandName Invoke-EvidenceAz { throw 'unexpected evidence az call' }
        Mock -ModuleName EvidenceStore -CommandName Invoke-EvidenceAz -ParameterFilter {
            (($ArgumentList | Select-Object -First 3) -join ' ') -ceq 'storage blob upload'
        } { 'created' }
        Mock -ModuleName EvidenceStore -CommandName Invoke-EvidenceAz -ParameterFilter {
            (($ArgumentList | Select-Object -First 3) -join ' ') -ceq 'storage blob show'
        } { [System.IO.File]::ReadAllText((Join-Path $script:FixtureRoot 'blob-show.json')) }
        Mock -ModuleName EvidenceStore -CommandName Invoke-EvidenceAz -ParameterFilter {
            (($ArgumentList | Select-Object -First 3) -join ' ') -ceq 'storage blob download'
        } {
            $fileAt = [array]::IndexOf($ArgumentList, '--file') + 1
            [System.IO.File]::WriteAllBytes([string]$ArgumentList[$fileAt], [byte[]](1, 2, 3, 4, 5))
            ''
        }
        Mock -ModuleName EvidenceStore -CommandName Invoke-EvidenceAz -ParameterFilter {
            (($ArgumentList | Select-Object -First 3) -join ' ') -ceq 'storage container list'
        } { [System.IO.File]::ReadAllText((Join-Path $script:FixtureRoot 'containers.json')) }
        Mock -ModuleName EvidenceStore -CommandName Invoke-EvidenceAz -ParameterFilter {
            (($ArgumentList | Select-Object -First 3) -join ' ') -ceq 'storage blob list'
        } { [System.IO.File]::ReadAllText((Join-Path $script:FixtureRoot 'blobs-recent.json')) }
    }

    It 'writes a Path upload with the exact create-only arguments and sorted metadata' {
        $path = Join-Path $TestDrive 'upload.bin'
        [System.IO.File]::WriteAllBytes($path, [byte[]](1, 2, 3))
        Write-EvidenceBlob -Account $script:Account -Container $script:Container -Name $script:Name -Path $path -Metadata @{ zebra = 'z'; alpha = 'a' } |
            Should -BeExactly 'created'
        Should -Invoke -ModuleName EvidenceStore -CommandName Invoke-EvidenceAz -Times 1 -Exactly -ParameterFilter {
            (Get-ArgumentText -Argument $ArgumentList) -join "`n" -ceq (@(
                    'storage', 'blob', 'upload'
                    '--account-name', $script:Account
                    '--container-name', $script:Container
                    '--name', $script:Name
                    '--file', $path
                    '--overwrite', 'false'
                    '--no-progress'
                    '--metadata', 'alpha=a', 'zebra=z'
                    '--auth-mode', 'login'
                ) -join "`n")
        }
    }

    It 'writes Content from a scratch file containing the exact bytes and removes it' {
        $global:XEvidenceCapturedPath = $null
        try {
            Mock -ModuleName EvidenceStore -CommandName Invoke-EvidenceAz -ParameterFilter {
                (($ArgumentList | Select-Object -First 3) -join ' ') -ceq 'storage blob upload'
            } {
                $fileAt = [array]::IndexOf($ArgumentList, '--file') + 1
                $global:XEvidenceCapturedPath = [string]$ArgumentList[$fileAt]
                @([System.IO.File]::ReadAllBytes($global:XEvidenceCapturedPath)) | Should -Be @(7, 8, 9)
                'created'
            }
            $result = Write-EvidenceBlob -Account $script:Account -Container $script:Container -Name $script:Name -Content ([byte[]](7, 8, 9))
            $result | Should -BeExactly 'created'
            $global:XEvidenceCapturedPath | Should -Not -BeNullOrEmpty
            Test-Path -LiteralPath $global:XEvidenceCapturedPath | Should -BeFalse
        }
        finally {
            Remove-Variable -Name XEvidenceCapturedPath -Scope Global -ErrorAction SilentlyContinue
        }
    }

    It 'shows and downloads with the exact read arguments' {
        $read = Read-EvidenceBlob -Account $script:Account -Container $script:Container -Name $script:Name -MaxBytes 10
        $read.Length | Should -Be 5
        @($read.Bytes) | Should -Be @(1, 2, 3, 4, 5)
        (Get-EvidenceHash -Bytes $read.Bytes) | Should -BeExactly (Get-EvidenceHash -Bytes ([byte[]](1, 2, 3, 4, 5)))
        Should -Invoke -ModuleName EvidenceStore -CommandName Invoke-EvidenceAz -Times 1 -Exactly -ParameterFilter {
            (($ArgumentList | Select-Object -First 3) -join ' ') -ceq 'storage blob show' -and $ArgumentList -contains '--auth-mode' -and $ArgumentList[-1] -ceq 'login'
        }
        Should -Invoke -ModuleName EvidenceStore -CommandName Invoke-EvidenceAz -Times 1 -Exactly -ParameterFilter {
            (($ArgumentList | Select-Object -First 3) -join ' ') -ceq 'storage blob download' -and $ArgumentList -contains '--no-progress'
        }
    }

    It 'lists containers and blobs with First plus one and truncates the returned items' {
        $containers = Get-EvidenceContainerList -Account $script:Account -Prefix 'am-' -First 2
        $containers.Truncated | Should -BeTrue
        @($containers.Items).Count | Should -Be 2
        $containers.Items[0].Account | Should -BeExactly $script:Account
        Should -Invoke -ModuleName EvidenceStore -CommandName Invoke-EvidenceAz -Times 1 -Exactly -ParameterFilter {
            (($ArgumentList | Select-Object -First 3) -join ' ') -ceq 'storage container list' -and
            $ArgumentList -contains '--prefix' -and $ArgumentList -contains 'am-' -and
            $ArgumentList -contains '--num-results' -and $ArgumentList -contains '3'
        }

        $blobs = Get-EvidenceBlobList -Account $script:Account -Container $script:Container -First 2
        $blobs.Truncated | Should -BeFalse
        @($blobs.Items).Count | Should -Be 1
        $blobs.Items[0].Container | Should -BeExactly $script:Container
        Should -Invoke -ModuleName EvidenceStore -CommandName Invoke-EvidenceAz -Times 1 -Exactly -ParameterFilter {
            (($ArgumentList | Select-Object -First 3) -join ' ') -ceq 'storage blob list' -and $ArgumentList -contains '--num-results' -and $ArgumentList -contains '3'
        }
    }

    It 'shows the current blob state with the exact argument list' {
        $state = Get-EvidenceBlobState -Account $script:Account -Container $script:Container -Name $script:Name
        $state.Exists | Should -BeTrue
        $state.VersionId | Should -BeExactly '2026-10-20T11:05:00.0000000Z'
        Should -Invoke -ModuleName EvidenceStore -CommandName Invoke-EvidenceAz -Times 1 -Exactly -ParameterFilter {
            (Get-ArgumentText -Argument $ArgumentList) -join "`n" -ceq (@(
                    'storage', 'blob', 'show'
                    '--account-name', $script:Account
                    '--container-name', $script:Container
                    '--name', $script:Name
                    '--auth-mode', 'login'
                ) -join "`n")
        }
    }
}

Describe 'EvidenceStore create-only validation and bounds' {
    BeforeEach {
        Mock -ModuleName EvidenceStore -CommandName Invoke-EvidenceAz { throw 'unexpected evidence az call' }
    }

    It 'does not call the seam under -WhatIf' {
        $path = Join-Path $TestDrive 'whatif.bin'
        [System.IO.File]::WriteAllBytes($path, [byte[]](1))
        Write-EvidenceBlob -Account $script:Account -Container $script:Container -Name $script:Name -Path $path -WhatIf | Should -BeNullOrEmpty
        Should -Invoke -ModuleName EvidenceStore -CommandName Invoke-EvidenceAz -Times 0 -Exactly
    }

    It 'returns exists for BlobAlreadyExists and never retries' {
        Mock -ModuleName EvidenceStore -CommandName Invoke-EvidenceAz {
            throw [EvidenceStoreCallFailed]::new(1, 'BlobAlreadyExists', 'The blob exists.')
        } -ParameterFilter { (($ArgumentList | Select-Object -First 3) -join ' ') -ceq 'storage blob upload' }
        $path = Join-Path $TestDrive 'exists.bin'
        [System.IO.File]::WriteAllBytes($path, [byte[]](1))
        Write-EvidenceBlob -Account $script:Account -Container $script:Container -Name $script:Name -Path $path | Should -BeExactly 'exists'
        Should -Invoke -ModuleName EvidenceStore -CommandName Invoke-EvidenceAz -Times 1 -Exactly
    }

    It 'refuses string Content with content-not-bytes before a call' {
        $errorRecord = Get-ThrownError -Script { Write-EvidenceBlob -Account $script:Account -Container $script:Container -Name $script:Name -Content 'not bytes' }
        $errorRecord.FullyQualifiedErrorId | Should -BeExactly 'EvidenceStoreArgumentInvalid'
        $errorRecord.Exception.Reason | Should -BeExactly 'content-not-bytes'
        Should -Invoke -ModuleName EvidenceStore -CommandName Invoke-EvidenceAz -Times 0 -Exactly
    }

    It 'refuses both Path and Content and requires one in each parameter set' {
        $path = Join-Path $TestDrive 'binding.bin'
        [System.IO.File]::WriteAllBytes($path, [byte[]](1))
        { Write-EvidenceBlob -Account $script:Account -Container $script:Container -Name $script:Name -Path $path -Content ([byte[]](1)) } | Should -Throw
        $pathSet = @(Get-Command -Name Write-EvidenceBlob -Module EvidenceStore).ParameterSets | Where-Object { $_.Name -ceq 'Path' }
        $contentSet = @(Get-Command -Name Write-EvidenceBlob -Module EvidenceStore).ParameterSets | Where-Object { $_.Name -ceq 'Content' }
        @($pathSet.Parameters | Where-Object { $_.Name -ceq 'Path' }).IsMandatory | Should -BeTrue
        @($contentSet.Parameters | Where-Object { $_.Name -ceq 'Content' }).IsMandatory | Should -BeTrue
        Should -Invoke -ModuleName EvidenceStore -CommandName Invoke-EvidenceAz -Times 0 -Exactly
    }

    It 'refuses invalid names, forbidden metadata values, a seventeenth entry and oversized content before a call' {
        $path = Join-Path $TestDrive 'valid.bin'
        [System.IO.File]::WriteAllBytes($path, [byte[]](1))
        $cases = @(
            { Write-EvidenceBlob -Account 'A1' -Container $script:Container -Name $script:Name -Path $path }
            { Write-EvidenceBlob -Account $script:Account -Container 'bad--container' -Name $script:Name -Path $path }
            { Write-EvidenceBlob -Account $script:Account -Container $script:Container -Name 'folder/../blob' -Path $path }
            { Write-EvidenceBlob -Account $script:Account -Container $script:Container -Name $script:Name -Path $path -Metadata @{ sha256 = 'bad&value' } }
            { Write-EvidenceBlob -Account $script:Account -Container $script:Container -Name $script:Name -Path $path -Metadata @{ sha256 = ('x' * 257) } }
            { Write-EvidenceBlob -Account $script:Account -Container $script:Container -Name $script:Name -Content ([byte[]]::new(20971521)) }
        )
        $metadata = @{}
        for ($index = 0; $index -lt 17; $index++) { $metadata["key$index"] = 'v' }
        $cases += { Write-EvidenceBlob -Account $script:Account -Container $script:Container -Name $script:Name -Path $path -Metadata $metadata }
        foreach ($case in $cases) {
            $errorRecord = Get-ThrownError -Script $case
            $errorRecord.FullyQualifiedErrorId | Should -BeExactly 'EvidenceStoreArgumentInvalid'
        }
        Should -Invoke -ModuleName EvidenceStore -CommandName Invoke-EvidenceAz -Times 0 -Exactly
    }

    It 'uses the real metadata guard and does not bypass a guard that throws' {
        $path = Join-Path $TestDrive 'metadata.bin'
        [System.IO.File]::WriteAllBytes($path, [byte[]](1))
        $errorRecord = Get-ThrownError -Script { Write-EvidenceBlob -Account $script:Account -Container $script:Container -Name $script:Name -Path $path -Metadata @{ 'forge-expires-utc' = '2026-01-01T00:00:00Z' } }
        $errorRecord.FullyQualifiedErrorId | Should -BeExactly 'ContainerMetadataNameInvalid'

        Mock -ModuleName EvidenceStore -CommandName Assert-ContainerMetadataName { throw [ContainerMetadataNameInvalid]::new('invalid-name', 'sha256', 'guard refusal') } -ParameterFilter { $Name -ceq 'sha256' }
        Mock -ModuleName EvidenceStore -CommandName Assert-ContainerMetadataName { throw 'unexpected metadata guard call' }
        { Write-EvidenceBlob -Account $script:Account -Container $script:Container -Name $script:Name -Path $path -Metadata @{ sha256 = 'abcd' } } |
            Should -Throw '*guard refusal*'
        Should -Invoke -ModuleName EvidenceStore -CommandName Assert-ContainerMetadataName -Times 1 -Exactly -ParameterFilter { $Name -ceq 'sha256' }
        Should -Invoke -ModuleName EvidenceStore -CommandName Invoke-EvidenceAz -Times 0 -Exactly
    }

    It 'refuses MaxBytes and First outside the pinned ranges' {
        { Read-EvidenceBlob -Account $script:Account -Container $script:Container -Name $script:Name -MaxBytes 0 } | Should -Throw
        { Read-EvidenceBlob -Account $script:Account -Container $script:Container -Name $script:Name -MaxBytes 20971521 } | Should -Throw
        { Get-EvidenceContainerList -Account $script:Account -First 0 } | Should -Throw
        { Get-EvidenceContainerList -Account $script:Account -First 251 } | Should -Throw
        { Get-EvidenceBlobList -Account $script:Account -Container $script:Container -First 0 } | Should -Throw
        { Get-EvidenceBlobList -Account $script:Account -Container $script:Container -First 501 } | Should -Throw
        Should -Invoke -ModuleName EvidenceStore -CommandName Invoke-EvidenceAz -Times 0 -Exactly
    }

    It 'refuses an oversized blob after show and makes no download call' {
        Mock -ModuleName EvidenceStore -CommandName Invoke-EvidenceAz -ParameterFilter {
            (($ArgumentList | Select-Object -First 3) -join ' ') -ceq 'storage blob show'
        } { '{"size":21,"properties":{"contentLength":21}}' }
        $errorRecord = Get-ThrownError -Script { Read-EvidenceBlob -Account $script:Account -Container $script:Container -Name $script:Name -MaxBytes 20 }
        $errorRecord.FullyQualifiedErrorId | Should -BeExactly 'EvidenceBlobTooLarge'
        Should -Invoke -ModuleName EvidenceStore -CommandName Invoke-EvidenceAz -Times 1 -Exactly -ParameterFilter { (($ArgumentList | Select-Object -First 3) -join ' ') -ceq 'storage blob show' }
        Should -Invoke -ModuleName EvidenceStore -CommandName Invoke-EvidenceAz -Times 0 -Exactly -ParameterFilter { (($ArgumentList | Select-Object -First 3) -join ' ') -ceq 'storage blob download' }
    }
}

Describe 'EvidenceStore state, errors and round trips' {
    BeforeEach {
        Mock -ModuleName EvidenceStore -CommandName Invoke-EvidenceAz { throw 'unexpected evidence az call' }
    }

    It 'maps the blob show fixture to the pinned state shape and caps metadata values' {
        Mock -ModuleName EvidenceStore -CommandName Invoke-EvidenceAz -ParameterFilter { (($ArgumentList | Select-Object -First 3) -join ' ') -ceq 'storage blob show' } {
            $document = ConvertFrom-Json -InputObject ([System.IO.File]::ReadAllText((Join-Path $script:FixtureRoot 'blob-show.json'))) -Depth 20
            $document.metadata | Add-Member -NotePropertyName long -NotePropertyValue ('x' * 300) -Force
            ConvertTo-Json -InputObject $document -Depth 20 -Compress
        }
        $state = Get-EvidenceBlobState -Account $script:Account -Container $script:Container -Name $script:Name
        $state.Account | Should -BeExactly $script:Account
        $state.Exists | Should -BeTrue
        $state.Length | Should -Be 5
        $state.ImmutabilityMode | Should -BeExactly 'Unlocked'
        $state.ImmutableUntil | Should -BeExactly '2027-10-20T11:05:00Z'
        $state.LegalHold | Should -BeTrue
        $state.Metadata.long.Length | Should -Be 256
    }

    It 'returns Exists false for an absent blob or container and never invents other state' {
        Mock -ModuleName EvidenceStore -CommandName Invoke-EvidenceAz -ParameterFilter { (($ArgumentList | Select-Object -First 3) -join ' ') -ceq 'storage blob show' } {
            throw [EvidenceBlobNotFound]::new('The blob does not exist.')
        }
        $state = Get-EvidenceBlobState -Account $script:Account -Container $script:Container -Name $script:Name
        $state.Exists | Should -BeFalse
        foreach ($member in @('Length', 'LastModified', 'VersionId', 'ImmutabilityMode', 'ImmutableUntil', 'LegalHold', 'Metadata')) {
            $state.$member | Should -BeNullOrEmpty
        }
        { Read-EvidenceBlob -Account $script:Account -Container $script:Container -Name $script:Name } | Should -Throw
    }

    It 'reads the Azure CLI spellings hasLegalHold and policyMode as well as the hand-written ones' -ForEach @(
        @{ Label = 'hasLegalHold true with policyMode'; Answer = '{"size":5,"properties":{"contentLength":5,"immutabilityPolicy":{"policyMode":"Unlocked","expiryTime":"2027-10-20T11:05:00Z"},"hasLegalHold":true}}'; Hold = $true; Mode = 'Unlocked' }
        @{ Label = 'hasLegalHold false with policyMode'; Answer = '{"size":5,"properties":{"contentLength":5,"immutabilityPolicy":{"policyMode":"Unlocked","expiryTime":"2027-10-20T11:05:00Z"},"hasLegalHold":false}}'; Hold = $false; Mode = 'Unlocked' }
        @{ Label = 'legalHold in the properties'; Answer = '{"size":5,"properties":{"contentLength":5,"immutabilityPolicy":{"mode":"Unlocked","expiryTime":"2027-10-20T11:05:00Z"},"legalHold":true}}'; Hold = $true; Mode = 'Unlocked' }
        @{ Label = 'legalHold at the top level'; Answer = '{"size":5,"properties":{"contentLength":5},"legalHold":true}'; Hold = $true; Mode = 'None' }
        @{ Label = 'no hold member at all'; Answer = '{"size":5,"properties":{"contentLength":5}}'; Hold = $false; Mode = 'None' }
    ) {
        Mock -ModuleName EvidenceStore -CommandName Invoke-EvidenceAz -ParameterFilter { (($ArgumentList | Select-Object -First 3) -join ' ') -ceq 'storage blob show' } { $Answer }
        $state = Get-EvidenceBlobState -Account $script:Account -Container $script:Container -Name $script:Name
        $state.LegalHold | Should -Be $Hold
        $state.ImmutabilityMode | Should -BeExactly $Mode
    }

    It 'preserves write bytes as the bytes a later read hashes' {
        $content = [byte[]](10, 20, 30, 40)
        Mock -ModuleName EvidenceStore -CommandName Invoke-EvidenceAz -ParameterFilter { (($ArgumentList | Select-Object -First 3) -join ' ') -ceq 'storage blob upload' } {
            'created'
        }
        Write-EvidenceBlob -Account $script:Account -Container $script:Container -Name $script:Name -Content $content | Should -BeExactly 'created'
        Mock -ModuleName EvidenceStore -CommandName Invoke-EvidenceAz -ParameterFilter { (($ArgumentList | Select-Object -First 3) -join ' ') -ceq 'storage blob show' } { '{"size":4,"properties":{"contentLength":4}}' }
        Mock -ModuleName EvidenceStore -CommandName Invoke-EvidenceAz -ParameterFilter { (($ArgumentList | Select-Object -First 3) -join ' ') -ceq 'storage blob download' } {
            $fileAt = [array]::IndexOf($ArgumentList, '--file') + 1
            [System.IO.File]::WriteAllBytes([string]$ArgumentList[$fileAt], [byte[]](10, 20, 30, 40))
            ''
        }
        $read = Read-EvidenceBlob -Account $script:Account -Container $script:Container -Name $script:Name
        (Get-EvidenceHash -Bytes $read.Bytes) | Should -BeExactly (Get-EvidenceHash -Bytes $content)
    }
}

Describe 'Invoke-EvidenceAz auth, environment and redaction' {
    BeforeEach {
        $global:XEvidenceAzCalls.Clear()
        $global:XEvidenceAzAction = { throw 'unexpected native az call' }
        $global:LASTEXITCODE = 0
        foreach ($name in $script:StorageVariable) {
            [System.Environment]::SetEnvironmentVariable($name, 'canary-' + $name)
        }
    }

    AfterEach {
        foreach ($name in $script:StorageVariable) {
            [System.Environment]::SetEnvironmentVariable($name, [NullString]::Value)
        }
    }

    It 'refuses <Label> before the native process starts' -ForEach $script:ForbiddenArgument {
        $errorRecord = Get-ThrownError -Script {
            InModuleScope EvidenceStore -Parameters @{ Value = $Argument } { param($Value) Invoke-EvidenceAz -ArgumentList $Value }
        }
        $errorRecord.FullyQualifiedErrorId | Should -BeExactly 'EvidenceStoreAuthModeRefused'
        $global:XEvidenceAzCalls.Count | Should -Be 0
    }

    It 'refuses the command <_> before the native process starts' -ForEach $script:ForbiddenCommand {
        $argument = @('storage', 'blob', $_, '--auth-mode', 'login')
        $errorRecord = Get-ThrownError -Script {
            InModuleScope EvidenceStore -Parameters @{ Value = $argument } { param($Value) Invoke-EvidenceAz -ArgumentList $Value }
        }
        $errorRecord.FullyQualifiedErrorId | Should -BeExactly 'EvidenceStoreArgumentInvalid'
        $errorRecord.Exception.Reason | Should -BeExactly 'command-not-allowed'
        $global:XEvidenceAzCalls.Count | Should -Be 0
    }

    It 'requires login auth exactly once and restores the storage environment for a successful call' {
        $global:XEvidenceAzAction = {
            $global:LASTEXITCODE = 0
            '{"ok":true}'
        }
        $answer = InModuleScope EvidenceStore {
            Invoke-EvidenceAz -ArgumentList @('storage', 'blob', 'show', '--auth-mode', 'login')
        }
        $answer | Should -Match '"ok":true'
        $global:XEvidenceAzCalls.Count | Should -Be 1
        foreach ($name in $script:StorageVariable) {
            $global:XEvidenceAzCalls[0].Environment[$name] | Should -BeNullOrEmpty
            [System.Environment]::GetEnvironmentVariable($name) | Should -BeExactly ('canary-' + $name)
        }
    }

    It 'restores the storage environment when the native call throws' {
        $global:XEvidenceAzAction = { throw 'native failure' }
        { InModuleScope EvidenceStore { Invoke-EvidenceAz -ArgumentList @('storage', 'blob', 'show', '--auth-mode', 'login') } } | Should -Throw
        foreach ($name in $script:StorageVariable) {
            [System.Environment]::GetEnvironmentVariable($name) | Should -BeExactly ('canary-' + $name)
        }
    }

    It 'answers a call and fails typed, without a variable error, when no native command has run in the session' {
        $held = Get-Variable -Name LASTEXITCODE -Scope Global -ErrorAction SilentlyContinue
        $heldValue = if ($null -ne $held) { $held.Value } else { 0 }
        try {
            Remove-Variable -Name LASTEXITCODE -Scope Global -ErrorAction SilentlyContinue
            $global:XEvidenceAzAction = { '{"ok":true}' }
            $answer = InModuleScope EvidenceStore { Invoke-EvidenceAz -ArgumentList @('storage', 'blob', 'show', '--auth-mode', 'login') }
            $answer | Should -Match '"ok":true'

            Remove-Variable -Name LASTEXITCODE -Scope Global -ErrorAction SilentlyContinue
            $global:XEvidenceAzAction = { throw 'az is not installed' }
            $errorRecord = Get-ThrownError -Script {
                InModuleScope EvidenceStore { Invoke-EvidenceAz -ArgumentList @('storage', 'blob', 'show', '--auth-mode', 'login') }
            }
            $errorRecord.FullyQualifiedErrorId | Should -BeExactly 'EvidenceStoreCallFailed'
            $errorRecord.Exception.ExitCode | Should -Be 1
        }
        finally { $global:LASTEXITCODE = $heldValue }
    }

    It 'redacts successful output, including SAS URLs, JWTs, keys and connection strings' {
        $global:XEvidenceAzAction = {
            $global:LASTEXITCODE = 0
            'https://synthetic.blob.core.windows.net/container/blob?sv=1&sig=supersecret Authorization=Bearer abc eyJabc.eyJdef.signature AccountKey=secret DefaultEndpointsProtocol=https;AccountName=x;AccountKey=other'
        }
        $output = InModuleScope EvidenceStore { Invoke-EvidenceAz -ArgumentList @('storage', 'blob', 'show', '--auth-mode', 'login') }
        $output | Should -Match '\[redacted\]'
        foreach ($secret in @('supersecret', 'abc eyJ', 'AccountKey=secret', 'DefaultEndpointsProtocol=', 'https://')) {
            $output | Should -Not -Match ([regex]::Escape($secret))
        }
    }

    It 'redacts failed output and bounds the typed CLI error text to 512 characters' {
        $global:XEvidenceAzAction = {
            $global:LASTEXITCODE = 17
            ('DefaultEndpointsProtocol=https;AccountKey=secret;EndpointSuffix=core.windows.net ' + ('x' * 900))
        }
        $errorRecord = Get-ThrownError -Script {
            InModuleScope EvidenceStore { Invoke-EvidenceAz -ArgumentList @('storage', 'blob', 'show', '--auth-mode', 'login') }
        }
        $errorRecord.FullyQualifiedErrorId | Should -BeExactly 'EvidenceStoreCallFailed'
        $errorRecord.Exception.Message.Length | Should -BeLessOrEqual 620
        $errorRecord.Exception.Message | Should -Match '\[redacted\]'
        $errorRecord.Exception.Message | Should -Not -Match 'secret'
        $errorRecord.Exception.Message | Should -Not -Match 'DefaultEndpointsProtocol='
    }
}
