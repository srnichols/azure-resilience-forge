#Requires -Version 7.4
#Requires -Modules Pester

BeforeAll {
    . (Join-Path $PSScriptRoot '..' '..' 'data-service-restore' '_common.ps1')
    $script:RepoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..' '..' '..')).Path
    $script:Lib = Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'lib'
    $script:ModuleState = Get-DataRestoreModuleState
    $script:NoAzure = Enter-OfflineEnvironment
    $script:ExitCodeBefore = Get-DataRestoreExitCodeState
    Import-Module (Join-Path $script:Lib 'StageOrchestrator.psm1') -ErrorAction Stop
    Import-Module (Join-Path $script:Lib 'RestoreProvider.psm1') -ErrorAction Stop
    Import-Module (Join-Path $script:Lib 'DataServiceRestore.Common.psm1') -ErrorAction Stop

    function New-OwnershipContext {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'A test helper that builds an in-memory context.')]
        [CmdletBinding()]
        param()

        New-DataRestoreTestContext -ArtifactsDir (Join-Path $TestDrive 'artifacts') -RunId 'dr-20261121-a35b2c3d' -Option @{}
    }

    function Write-ProviderScript {
        param([Parameter(Mandatory)][string]$Root, [Parameter(Mandatory)][string]$Text)

        [void][System.IO.Directory]::CreateDirectory($Root)
        [System.IO.File]::WriteAllText((Join-Path $Root 'probe.ps1'), $Text, [System.Text.UTF8Encoding]::new($false))
    }
}

AfterAll {
    Restore-DataRestoreExitCodeState -State $script:ExitCodeBefore
    Exit-OfflineEnvironment -State $script:NoAzure
    Remove-DataRestoreModuleSince -State $script:ModuleState
}

Describe 'the data-service-restore group cleanup ownership across a provider invocation' {
    BeforeEach {
        $script:Context = New-OwnershipContext
        $script:ResourceId = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-forge-vtwin-dr-20261121-a35b2c3d/providers/Microsoft.Storage/storageAccounts/stownera35'
        $script:Ref = Add-RestoreCleanupRef -Context $script:Context -Kind 'storage-account' -ResourceId $script:ResourceId
        $script:Plan = [pscustomobject]@{ chosen = 'probe'; chosenKind = 'native'; skipped = @(); warnings = @() }
        $script:ProviderRoot = Join-Path $TestDrive ('providers-' + [guid]::NewGuid().ToString('N'))
        [void][System.IO.Directory]::CreateDirectory($script:ProviderRoot)
    }

    It 'clears a stale adopted marker when the ref is reused by a resource created in the current call, and restores it for a proven prior resource' {
        Add-Member -InputObject $script:Ref -NotePropertyName adopted -NotePropertyValue $true -Force

        [void](Set-RestoreCleanupProof -Context $script:Context -Kind 'storage-account' -ResourceId $script:ResourceId -Proof @{ adopted = $false })
        $script:Ref.adopted | Should -BeFalse

        [void](Set-RestoreCleanupProof -Context $script:Context -Kind 'storage-account' -ResourceId $script:ResourceId -Proof @{ adopted = $true })
        $script:Ref.adopted | Should -BeTrue
    }

    It 'sets and clears adopted as a dictionary key when a cleanup ref is a table' {
        $ref = [ordered]@{ kind = 'storage-account'; resourceId = $script:ResourceId; createdByRunId = $script:Context.RunId; adopted = $true }
        $script:Context.Restore.CleanupRefs = @($ref)

        [void](Set-RestoreCleanupProof -Context $script:Context -Kind 'storage-account' -ResourceId $script:ResourceId -Proof @{ adopted = $false })
        $ref.Contains('adopted') | Should -BeTrue
        $ref['adopted'] | Should -BeFalse

        [void](Set-RestoreCleanupProof -Context $script:Context -Kind 'storage-account' -ResourceId $script:ResourceId -Proof @{ adopted = $true })
        $ref['adopted'] | Should -BeTrue
    }

    It 'hands a pre-existing ref through an unavailable pre-flight without running the main provider call' {
        Write-ProviderScript -Root $script:ProviderRoot -Text @'
[CmdletBinding()]
param([pscustomobject]$Context, [hashtable]$Options, [switch]$Preflight)
if ($Preflight) {
    return [pscustomobject]@{ checks = @([pscustomobject]@{ id = 'target-vnet'; state = 'unavailable'; reason = 'offline-test' }) }
}
throw 'the main provider call ran'
'@

        $result = Invoke-RestoreProvider -Plan $script:Plan -Context $script:Context -ProviderRoot $script:ProviderRoot

        @($result.cleanupRefs).Count | Should -Be 1
        $result.cleanupRefs[0].resourceId | Should -BeExactly $script:ResourceId
        $result.cleanupRefs[0].adopted | Should -BeTrue
    }

    It 'marks a dictionary-backed resume ref adopted before an unavailable pre-flight' {
        $ref = [ordered]@{ kind = 'storage-account'; resourceId = $script:ResourceId; createdByRunId = $script:Context.RunId }
        $script:Context.Restore.CleanupRefs = @($ref)
        Write-ProviderScript -Root $script:ProviderRoot -Text @'
[CmdletBinding()]
param([pscustomobject]$Context, [hashtable]$Options, [switch]$Preflight)
return [pscustomobject]@{ checks = @([pscustomobject]@{ id = 'target-vnet'; state = 'unavailable'; reason = 'offline-test' }) }
'@

        $result = Invoke-RestoreProvider -Plan $script:Plan -Context $script:Context -ProviderRoot $script:ProviderRoot

        @($result.cleanupRefs).Count | Should -Be 1
        $result.cleanupRefs[0]['adopted'] | Should -BeTrue
    }

    It 'hands a pre-existing ref through a missing-provider failure' {
        $failure = $null
        try { Invoke-RestoreProvider -Plan $script:Plan -Context $script:Context -ProviderRoot $script:ProviderRoot }
        catch { $failure = [pscustomobject]@{ Id = $_.FullyQualifiedErrorId; Result = $_.Exception.Result } }

        $failure.Id | Should -BeExactly 'RestoreProviderError'
        @($failure.Result.cleanupRefs).Count | Should -Be 1
        $failure.Result.cleanupRefs[0].resourceId | Should -BeExactly $script:ResourceId
        $failure.Result.cleanupRefs[0].adopted | Should -BeTrue
    }
}
