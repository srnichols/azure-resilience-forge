#Requires -Version 7.4
#Requires -Modules Pester

# The hybrid-connect cleanup worlds run a provider through the real cleanup
# executor and the real handler of the staging container, over the kit's fake az with one staging container that has a state (a PUT makes it, a read says what it is,
# a DELETE removes it): an Azure VM host that completes, a failure after the container was created, an operator host on its first call and on its second, and the provider that restores nothing.
# The rules are Get-CoherenceWorldProblem of Coherence.Support.ps1: the refs are Azure resource ids of the twin scope, a call that touched the host carries the info finding host-staging and one that did
# not carries none, and the only DELETE of a world is the one of the staging container (a host folder is reported and never deleted). The second part of this file proves that the rule refuses
# made-up bad input; the last part holds the canary rows (form A of the Canary family) of the two providers. The only fakes are the native az and the role helper (Invoke-WithRestoreRole, which here runs the script block that it is given); no result fixture is committed.
# Nothing here reaches Azure and no test spells a container metadata name.

BeforeAll {
    $script:RepoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..' '..' '..')).Path
    . (Join-Path $PSScriptRoot '..' '..' 'hybrid-connect' '_common.ps1')
    . (Join-Path $PSScriptRoot 'Coherence.Support.ps1')
    # What the file loads, and the exit code and the path it finds, are put back in AfterAll: CI runs every file of tests/unit in one Pester process.
    $script:ModuleNameBefore = @(Get-Module -All | ForEach-Object { $_.Name })
    $script:ExitBefore = Get-ExitCodeState
    $script:NoAzure = Enter-NoAzureGuard -Root $TestDrive
    $script:LibDir = Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'lib'
    $script:StageDir = Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'stage-modules'

    # RestoreProvider loads first, followed by the wrapper module and the mocks.
    Import-Module (Join-Path $script:LibDir 'ForgeRunTag.psm1') -Force -ErrorAction Stop
    Import-Module (Join-Path $script:LibDir 'RestoreProvider.psm1') -Force -ErrorAction Stop
    foreach ($module in 'ScanEngine.Common', 'StageOrchestrator', 'StageModule.Common', 'RestoreRole', 'ConnectCommon', 'MarsRestore') { Import-Module (Join-Path $script:LibDir "$module.psm1") -ErrorAction Stop }
    # The real executor waits up to 600 seconds for a container that does not go away, and a provider calls it with that default. The worlds reach it through a wrapper (Initialize-World) that gives the real executor a budget
    # of 20 seconds, so that a regression fails in seconds and not after the whole wait. A healthy world sees the container gone at the first read, so the budget is never used up.
    $script:RealCleanup = Get-Command -Name Invoke-RestoreCleanup -Module RestoreProvider
    $script:Surface = Register-ContainerMetadataSurface
    $script:Fact = New-CoherenceWorldFact
    $script:Mapped = ConvertTo-ContainerMetadata -RunTag (Get-ForgeRunTag -RunId $script:Fact.Run -TtlMinutes 120)
    $script:ContainerPattern = [regex]::Escape("containers/$($script:Fact.ContainerName)")

    function New-WorldContext {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
        param()
        $vnet = "/subscriptions/$($script:Fact.Sub)/resourcegroups/$($script:Fact.TwinRg)/providers/microsoft.network/virtualnetworks/vnet-twin"
        $stage1 = [pscustomobject]@{ data = [pscustomobject]@{ twin = [pscustomobject]@{ vnetId = $vnet } } }
        New-StageContext -Stage restore -RunId $script:Fact.Run -SubscriptionId $script:Fact.Sub -Region westus -SourceCellRg $script:Fact.SourceRg -TwinRg $script:Fact.TwinRg -CellType validation-twin `
            -ArtifactsDir (Join-Path $TestDrive 'never-created') -Stage1Result $stage1 -Extension @{ TtlMinutes = 120 }
    }

    function New-WorldOption {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
        param([hashtable]$Override = @{}, [string[]]$Remove = @())
        $option = @{
            sourceVaultId          = $script:Fact.VaultId
            restoreHost            = @{ kind = 'azure-vm'; resourceId = $script:Fact.HostId; principalId = $script:Fact.Principal }
            items                  = @('C:\Data\Projects', 'D:\Archive')
            targetStorageAccountId = $script:Fact.AccountId
            passphraseSecretUri    = $script:Fact.SecretUri
        }
        foreach ($name in $Override.Keys) { $option[$name] = $Override[$name] }
        foreach ($name in $Remove) { $option.Remove($name) }
        $option
    }

    # The fake of the role helper: it runs the script block that it is given. The provider holds the container role and, inside the script block of that call, the secret role, so the helper is called again from the script block that
    # this fake runs. That is why the fake is a function that Initialize-World puts in front of the helper with an alias (the place where Pester puts a mock) and not the body of a Mock: since Pester 6.3.0 a call that reaches a
    # mock from inside the body of the same mock runs the real command (pester/Pester#3097), so a Mock would send the second role to the real helper.
    function Invoke-RoleHelperFake {
        param([scriptblock]$ScriptBlock)
        $value = & $ScriptBlock
        [pscustomobject]@{ State = 'completed'; Reason = $null; Detail = $null; Value = $value }
    }

    # The fake az of one world and the one fake of the role helper (the alias of Invoke-RoleHelperFake). The container is there from the start when Metadata is given. With Canary every answer holds a canary (form A of the Canary family; see Get-CoherenceWorldRoute).
    function Initialize-World {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
        param([string]$RestoreJson = '', [switch]$ContainerExists, [string]$Canary = '', [switch]$HostMember)
        $script:World = New-CoherenceWorldMock -Route (Get-CoherenceWorldRoute -Fact $script:Fact -RestoreJson $RestoreJson -Canary $Canary -HostMember:$HostMember) -ContainerPattern $script:ContainerPattern -Metadata $(if ($ContainerExists) { $script:Mapped } else { $null })
        Set-Alias -Name Invoke-WithRestoreRole -Value Invoke-RoleHelperFake -Scope Script
        # The wrapper of the real executor (see the note in BeforeAll): the same call with a budget of 20 seconds.
        Mock Invoke-RestoreCleanup { & $script:RealCleanup -CleanupRefs $CleanupRefs -Context $Context -BudgetSeconds 20 -WhatIf:$false -Confirm:$false }
    }

    # The provider is dot-sourced inside this function, so it runs in this scope (see MarsRestore.Tests.ps1); the executor of the drill is called by the cases that need it.
    function Invoke-Provider {
        param([Parameter(Mandatory)][pscustomobject]$Context, [Parameter(Mandatory)][hashtable]$Option, [string]$Name = 'mars-restore')
        $providerArgument = @{ Context = $Context; Options = $Option }
        . (Join-Path $script:StageDir 'restore' "$Name.ps1") @providerArgument
    }

    function Get-WorldDeleteUrl {
        [string[]]@(Get-ConnectMockCall -Mock $script:World.State -Method DELETE | ForEach-Object { $_.Url })
    }

    function Get-WorldProblem {
        param([Parameter(Mandatory)]$Result, [Parameter(Mandatory)][bool]$HostCalled)
        , @(Get-CoherenceWorldProblem -Result $Result -SubscriptionId $script:Fact.Sub -TwinGroup $script:Fact.TwinRg -RunId $script:Fact.Run -HostCalled $HostCalled -DeleteUrl @(Get-WorldDeleteUrl))
    }
}

AfterAll {
    Remove-Item -LiteralPath Alias:\Invoke-WithRestoreRole -ErrorAction SilentlyContinue
    Exit-NoAzureGuard -Saved $script:NoAzure
    Restore-ExitCodeState -State $script:ExitBefore
    Remove-ModuleLoadedSince -Before $script:ModuleNameBefore
}

Describe 'world 1, an Azure VM host that completes' {

    BeforeEach { Initialize-World }

    It 'returns one restored ref and one cleanup ref, makes the container once, sends no DELETE (a completed call does not clean up) and keeps the rules' {
        $result = Invoke-Provider -Context (New-WorldContext) -Option (New-WorldOption)
        $result.PSObject.Properties['failure'] | Should -BeNullOrEmpty
        @($result.restoredRefs) | Should -HaveCount 1
        @($result.cleanupRefs) | Should -HaveCount 1
        $result.cleanupRefs[0].kind | Should -BeExactly 'connect-staging-container'
        $script:World.Container.Put | Should -Be 1
        $script:World.Container.Delete | Should -Be 0
        @(Get-ConnectMockCall -Mock $script:World.State | Where-Object { $_.Url -match 'runCommand' -and $_.Method -ceq 'POST' }) | Should -HaveCount 1
        $problem = Get-WorldProblem -Result $result -HostCalled $true
        $problem | Should -BeNullOrEmpty -Because ($problem -join '; ')
    }

    It 'hands over a ref that the real executor and the real handler remove with one DELETE of exactly the container, and a second pass sends none' {
        $context = New-WorldContext
        $result = Invoke-Provider -Context $context -Option (New-WorldOption)
        $first = Invoke-RestoreCleanup -CleanupRefs @($result.cleanupRefs) -Context $context
        @($first.failed) | Should -HaveCount 0
        @($first.removed) | Should -HaveCount 1
        $first.removed[0].resourceId | Should -BeExactly $script:Fact.ContainerId
        $script:World.Container.Delete | Should -Be 1
        $script:World.Container.Exists | Should -BeFalse
        $second = Invoke-RestoreCleanup -CleanupRefs @($result.cleanupRefs) -Context $context
        @($second.removed) | Should -HaveCount 0
        @($second.skipped) | Should -HaveCount 1
        $script:World.Container.Delete | Should -Be 1
        $problem = Get-WorldProblem -Result $result -HostCalled $true
        $problem | Should -BeNullOrEmpty -Because ($problem -join '; ')
    }

    It 'reports the host folder as the finding host-staging, never as a ref, and the executor never deletes anything but the container' {
        $context = New-WorldContext
        $result = Invoke-Provider -Context $context -Option (New-WorldOption)
        $note = @($result.findings | Where-Object { $_.id -ceq 'host-staging' })
        $note | Should -HaveCount 1
        $note[0].title | Should -Match ([regex]::Escape($script:Fact.StagingPath))
        @($result.cleanupRefs | Where-Object { $_.resourceId -match '\\' -or $_.resourceId -match '#' }) | Should -HaveCount 0
        $null = Invoke-RestoreCleanup -CleanupRefs @($result.cleanupRefs) -Context $context
        $writes = @(Get-ConnectMockCall -Mock $script:World.State | Where-Object { $_.Method -cin @('PUT', 'DELETE', 'PATCH') })
        @($writes | ForEach-Object { $_.Method }) | Should -Be @('PUT', 'DELETE')
    }
}

Describe 'world 2, a failure after the container was created' {

    BeforeEach { Initialize-World -RestoreJson (New-CoherenceHostJson -Fact $script:Fact -Override @{ state = 'failed'; reason = 'restore-failed'; stagingRemoved = $false; stagingRemaining = 2 }) }

    It 'fails with engine-error, and the provider itself removes the container through the real executor and handler, once' {
        $result = Invoke-Provider -Context (New-WorldContext) -Option (New-WorldOption)
        $result.failure.reason | Should -BeExactly 'engine-error'
        $script:World.Container.Put | Should -Be 1
        $script:World.Container.Delete | Should -Be 1
        $script:World.Container.Exists | Should -BeFalse
        @($result.restoredRefs) | Should -HaveCount 0
        @(Get-ConnectMockCall -Mock $script:World.State -Method DELETE) | Should -HaveCount 1
    }

    It 'keeps the rules: the refs it returns are twin-scope ids, the host call is reported, and the only DELETE is the container' {
        $result = Invoke-Provider -Context (New-WorldContext) -Option (New-WorldOption)
        @($result.cleanupRefs) | Should -HaveCount 1
        @($result.findings | Where-Object { $_.id -ceq 'staging-not-removed' }) | Should -HaveCount 1
        $problem = Get-WorldProblem -Result $result -HostCalled $true
        $problem | Should -BeNullOrEmpty -Because ($problem -join '; ')
    }

    It 'leaves a ref that the executor of the drill finds gone: skipped, and no second DELETE' {
        $context = New-WorldContext
        $result = Invoke-Provider -Context $context -Option (New-WorldOption)
        $again = Invoke-RestoreCleanup -CleanupRefs @($result.cleanupRefs) -Context $context
        @($again.failed) | Should -HaveCount 0
        @($again.skipped) | Should -HaveCount 1
        $script:World.Container.Delete | Should -Be 1
    }
}

Describe 'world 3, an operator host, first call' {

    BeforeEach {
        Initialize-World
        $script:OperatorOption = New-WorldOption -Override @{ restoreHost = @{ kind = 'operator'; resourceId = 'ops-workstation-7'; principalId = $script:Fact.Principal }; sourceMachine = 'vm-mars-01' } -Remove @('passphraseSecretUri')
    }

    It 'makes the container, calls no host, shows the operator step and no host-staging finding, and keeps the rules' {
        $result = Invoke-Provider -Context (New-WorldContext) -Option $script:OperatorOption
        $result.PSObject.Properties['failure'] | Should -BeNullOrEmpty
        $script:World.Container.Put | Should -Be 1
        $script:World.Container.Delete | Should -Be 0
        @(Get-ConnectMockCall -Mock $script:World.State | Where-Object { $_.Url -match 'runCommand' }) | Should -HaveCount 0
        @($result.findings | Where-Object { $_.id -ceq 'operator-step-required' }) | Should -HaveCount 1
        @($result.cleanupRefs) | Should -HaveCount 1
        $problem = Get-WorldProblem -Result $result -HostCalled $false
        $problem | Should -BeNullOrEmpty -Because ($problem -join '; ')
    }

    It 'hands over a ref that the executor of the drill removes if the operator never comes back' {
        $context = New-WorldContext
        $result = Invoke-Provider -Context $context -Option $script:OperatorOption
        $outcome = Invoke-RestoreCleanup -CleanupRefs @($result.cleanupRefs) -Context $context
        @($outcome.failed) | Should -HaveCount 0
        @($outcome.removed) | Should -HaveCount 1
        $script:World.Container.Delete | Should -Be 1
        $problem = Get-WorldProblem -Result $result -HostCalled $false
        $problem | Should -BeNullOrEmpty -Because ($problem -join '; ')
    }
}

Describe 'world 4, an operator host, second call' {

    BeforeEach {
        Initialize-World -ContainerExists
        $file = Join-Path $TestDrive 'host-result.json'
        [System.IO.File]::WriteAllText($file, (New-CoherenceHostJson -Fact $script:Fact))
        $script:OperatorOption = New-WorldOption -Override @{ restoreHost = @{ kind = 'operator'; resourceId = 'ops-workstation-7'; principalId = $script:Fact.Principal }; hostResultPath = $file } -Remove @('passphraseSecretUri')
    }

    It 'adopts the container of the first call, reads the host result, reports the host folder, and keeps the rules' {
        $result = Invoke-Provider -Context (New-WorldContext) -Option $script:OperatorOption
        $result.PSObject.Properties['failure'] | Should -BeNullOrEmpty
        @($result.restoredRefs) | Should -HaveCount 1
        $script:World.Container.Put | Should -Be 0
        $script:World.Container.Delete | Should -Be 0
        @(Get-ConnectMockCall -Mock $script:World.State | Where-Object { $_.Url -match 'runCommand' }) | Should -HaveCount 0
        $note = @($result.findings | Where-Object { $_.id -ceq 'host-staging' })
        $note | Should -HaveCount 1
        $note[0].resourceRef | Should -BeExactly 'ops-workstation-7'
        $problem = Get-WorldProblem -Result $result -HostCalled $true
        $problem | Should -BeNullOrEmpty -Because ($problem -join '; ')
    }

    It 'hands over the ref of the container that the executor of the drill removes' {
        $context = New-WorldContext
        $result = Invoke-Provider -Context $context -Option $script:OperatorOption
        $outcome = Invoke-RestoreCleanup -CleanupRefs @($result.cleanupRefs) -Context $context
        @($outcome.failed) | Should -HaveCount 0
        @($outcome.removed) | Should -HaveCount 1
        $script:World.Container.Delete | Should -Be 1
        $problem = Get-WorldProblem -Result $result -HostCalled $true
        $problem | Should -BeNullOrEmpty -Because ($problem -join '; ')
    }

    It 'fails when the host result says that the restore failed: the provider removes the container itself and still reports the host folder' {
        $failed = Join-Path $TestDrive 'failed-result.json'
        [System.IO.File]::WriteAllText($failed, (New-CoherenceHostJson -Fact $script:Fact -Override @{ state = 'failed'; reason = 'restore-failed'; stagingRemoved = $false; stagingRemaining = 2 }))
        $option = New-WorldOption -Override @{ restoreHost = @{ kind = 'operator'; resourceId = 'ops-workstation-7'; principalId = $script:Fact.Principal }; hostResultPath = $failed } -Remove @('passphraseSecretUri')
        $result = Invoke-Provider -Context (New-WorldContext) -Option $option
        $result.failure.reason | Should -BeExactly 'engine-error'
        $script:World.Container.Delete | Should -Be 1
        $problem = Get-WorldProblem -Result $result -HostCalled $true
        $problem | Should -BeNullOrEmpty -Because ($problem -join '; ')
    }
}

Describe 'world 5, the provider that restores nothing (mabs-restore)' {

    BeforeEach { Initialize-World }

    It 'creates nothing, hands over no ref, calls no host and no executor, and keeps the rules' {
        $option = @{ mabsVersion = '4.0.1234.0'; restoreHost = @{ kind = 'operator'; resourceId = 'ops-workstation-7' }; sourceOs = 'windows' }
        $result = Invoke-Provider -Context (New-WorldContext) -Option $option -Name 'mabs-restore'
        $result.failure.reason | Should -BeExactly 'customer-config'
        @($result.cleanupRefs) | Should -HaveCount 0
        @(Get-ConnectMockCall -Mock $script:World.State) | Should -HaveCount 0
        $script:World.Container.Put | Should -Be 0
        $script:World.Container.Delete | Should -Be 0
        $problem = Get-WorldProblem -Result $result -HostCalled $false
        $problem | Should -BeNullOrEmpty -Because ($problem -join '; ')
    }
}

Describe 'Get-CoherenceWorldProblem refuses a world that breaks a rule of the Cleanup family (proof of the rule)' {

    BeforeAll {
        function New-ProofResult {
            [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
            param([object[]]$CleanupRef = @(), [object[]]$Finding = @())
            [pscustomobject]@{ cleanupRefs = @($CleanupRef | ForEach-Object { [pscustomobject]$_ }); findings = @($Finding | ForEach-Object { [pscustomobject]$_ }) }
        }
        $script:ProofFact = New-CoherenceWorldFact
        $script:ProofRef = @{ kind = 'connect-staging-container'; resourceId = $script:ProofFact.ContainerId }
        $script:ProofNote = @{ id = 'host-staging'; severity = 'info'; title = "Staging folder $($script:ProofFact.StagingPath) for run $($script:ProofFact.Run)"; resourceRef = $script:ProofFact.HostId; remediation = "Run on that host: MarsHostRestore.ps1 -Mode Cleanup -RunId $($script:ProofFact.Run)" }
        $script:ProofDelete = "https://management.azure.com$($script:ProofFact.ContainerId)?api-version=2026-04-01"
        function Get-ProofProblem {
            param([Parameter(Mandatory)]$Result, [bool]$HostCalled = $true, [string[]]$DeleteUrl = @())
            , @(Get-CoherenceWorldProblem -Result $Result -SubscriptionId $script:ProofFact.Sub -TwinGroup $script:ProofFact.TwinRg -RunId $script:ProofFact.Run -HostCalled $HostCalled -DeleteUrl $DeleteUrl)
        }
    }

    It 'refuses <Case> and says <Expect>' -ForEach @(
        @{ Case = 'a ref that names a path on a host'; Ref = @{ kind = 'connect-staging-container'; resourceId = 'C:\ProgramData\ForgeConnect\restore-staging\dr-20261110-0a1b2c3d' }; Expect = 'names a host path or a staging suffix' }
        @{ Case = 'a ref with a #forge-staging suffix'; Ref = @{ kind = 'connect-staging-container'; resourceId = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-forge-conn-twin/providers/Microsoft.Compute/virtualMachines/vm-mars-01#forge-staging' }; Expect = 'names a host path or a staging suffix' }
        @{ Case = 'a ref with a staging folder in its name'; Ref = @{ kind = 'connect-staging-container'; resourceId = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-forge-conn-twin/providers/Microsoft.Storage/storageAccounts/sttwin01/blobServices/default/containers/forge-staging' }; Expect = 'names a host path or a staging suffix' }
        @{ Case = 'a ref with a backslash'; Ref = @{ kind = 'connect-staging-container'; resourceId = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-forge-conn-twin/providers/Microsoft.Storage/x\y' }; Expect = 'names a host path or a staging suffix' }
        @{ Case = 'a ref with a fragment'; Ref = @{ kind = 'connect-staging-container'; resourceId = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-forge-conn-twin/providers/Microsoft.Storage/storageAccounts/sttwin01#folder' }; Expect = 'names a host path or a staging suffix' }
        @{ Case = 'a ref that is a drive path with forward slashes'; Ref = @{ kind = 'connect-staging-container'; resourceId = 'C:/ProgramData/ForgeConnect/restore' }; Expect = 'names a host path or a staging suffix' }
        @{ Case = 'a ref of another subscription'; Ref = @{ kind = 'connect-staging-container'; resourceId = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-forge-conn-twin/providers/Microsoft.Storage/storageAccounts/sttwin01' }; Expect = 'is not an Azure resource id of the twin scope' }
        @{ Case = 'a ref in the source group'; Ref = @{ kind = 'connect-staging-container'; resourceId = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-cell-source/providers/Microsoft.Storage/storageAccounts/sttwin01' }; Expect = 'is not an Azure resource id of the twin scope' }
        @{ Case = 'a ref that is a host name'; Ref = @{ kind = 'connect-staging-container'; resourceId = 'ops-workstation-7' }; Expect = 'is not an Azure resource id of the twin scope' }
        @{ Case = 'a ref with no resource id'; Ref = @{ kind = 'connect-staging-container' }; Expect = 'has no resource id' }
    ) {
        $result = New-ProofResult -CleanupRef @($Ref) -Finding @($script:ProofNote)
        (Get-ProofProblem -Result $result) -join '; ' | Should -Match ([regex]::Escape($Expect))
    }

    It 'refuses <Case> and says <Expect>' -ForEach @(
        @{ Case = 'a host call with no host-staging finding'; Note = @(); HostCalled = $true; Expect = 'carries 0 host-staging findings, not one' }
        @{ Case = 'a host call with two host-staging findings'; Note = @('note', 'note'); HostCalled = $true; Expect = 'carries 2 host-staging findings, not one' }
        @{ Case = 'a host-staging finding in a world with no host call'; Note = @('note'); HostCalled = $false; Expect = 'made no host call and carries a host-staging finding' }
        @{ Case = 'a host-staging finding that is not info'; Note = @('high'); HostCalled = $true; Expect = 'the host-staging finding is not info' }
        @{ Case = 'a host-staging finding with no host'; Note = @('nohost'); HostCalled = $true; Expect = 'names no host' }
        @{ Case = 'a host-staging finding with a title that names no path'; Note = @('notitle'); HostCalled = $true; Expect = 'names no path and no run id' }
        @{ Case = 'a host-staging finding with a title that has an empty path'; Note = @('emptypath'); HostCalled = $true; Expect = 'names no path and no run id' }
        @{ Case = 'a host-staging finding of another run'; Note = @('otherrun'); HostCalled = $true; Expect = 'names another run id' }
        @{ Case = 'a host-staging finding with no removal command'; Note = @('noremoval'); HostCalled = $true; Expect = 'gives no removal command' }
    ) {
        $kind = @{ high = @{ severity = 'high' }; nohost = @{ resourceRef = '' }; notitle = @{ title = 'The host kept some files' }; emptypath = @{ title = 'Staging folder  for run dr-20261110-0a1b2c3d' }; otherrun = @{ title = 'Staging folder C:\x for run dr-20261110-ffffffff' }; noremoval = @{ remediation = 'Look at it.' } }
        $finding = @($Note | ForEach-Object { $copy = @{} + $script:ProofNote; if ($kind.ContainsKey($_)) { foreach ($key in $kind[$_].Keys) { $copy[$key] = $kind[$_][$key] } }; $copy })
        $result = New-ProofResult -CleanupRef @($script:ProofRef) -Finding $finding
        (Get-ProofProblem -Result $result -HostCalled $HostCalled) -join '; ' | Should -Match ([regex]::Escape($Expect))
    }

    It 'refuses a DELETE of <Case> and says that it is not the staging container of the run' -ForEach @(
        @{ Case = 'a host path'; Url = 'C:\ProgramData\ForgeConnect\restore-staging\dr-20261110-0a1b2c3d' }
        @{ Case = 'another container of the twin account'; Url = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-forge-conn-twin/providers/Microsoft.Storage/storageAccounts/sttwin01/blobServices/default/containers/restore-dr-20261110-ffffffff?api-version=2026-04-01' }
        @{ Case = 'the container of the run in the source group'; Url = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-cell-source/providers/Microsoft.Storage/storageAccounts/sttwin01/blobServices/default/containers/restore-dr-20261110-0a1b2c3d?api-version=2026-04-01' }
        @{ Case = 'the storage account itself'; Url = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-forge-conn-twin/providers/Microsoft.Storage/storageAccounts/sttwin01?api-version=2026-04-01' }
        @{ Case = 'the container of the run with a query that is more than its api-version'; Url = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-forge-conn-twin/providers/Microsoft.Storage/storageAccounts/sttwin01/blobServices/default/containers/restore-dr-20261110-0a1b2c3d?api-version=2026-04-01&force=true' }
        @{ Case = 'a role assignment'; Url = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-forge-conn-twin/providers/Microsoft.Authorization/roleAssignments/aaaaaaaa-0000-0000-0000-000000000001?api-version=2022-04-01' }
    ) {
        $result = New-ProofResult -CleanupRef @($script:ProofRef) -Finding @($script:ProofNote)
        (Get-ProofProblem -Result $result -DeleteUrl @($Url)) -join '; ' | Should -Match 'not the staging container of the run in the twin group'
    }

    It 'accepts a world that keeps every rule: a twin-scope ref, one host-staging finding, and the one DELETE of the container' {
        $result = New-ProofResult -CleanupRef @($script:ProofRef) -Finding @($script:ProofNote)
        (Get-ProofProblem -Result $result -DeleteUrl @($script:ProofDelete)) | Should -BeNullOrEmpty
    }

    It 'accepts the DELETE of the container in the form of a path with no host in front of it' {
        $result = New-ProofResult -CleanupRef @($script:ProofRef) -Finding @($script:ProofNote)
        (Get-ProofProblem -Result $result -DeleteUrl @($script:ProofDelete.Replace('https://management.azure.com', ''))) | Should -BeNullOrEmpty
    }

    It 'accepts a host-staging finding whose removal text says that the host script already removed the folder, and the form of the id in capital letters' {
        $copy = @{} + $script:ProofNote
        $copy['remediation'] = 'The host script already removed the folder.'
        $upper = @{ kind = 'connect-staging-container'; resourceId = $script:ProofRef.resourceId.ToUpperInvariant() }
        $result = New-ProofResult -CleanupRef @($upper) -Finding @($copy)
        (Get-ProofProblem -Result $result) | Should -BeNullOrEmpty
    }

    It 'accepts a world that made no host call, holds no host-staging finding and no ref' {
        (Get-ProofProblem -Result (New-ProofResult) -HostCalled $false) | Should -BeNullOrEmpty
    }
}

Describe 'canary form A: the providers of the restore stage, run with a canary in their mocked inputs, leak it nowhere' {

    BeforeAll {
        # One run of a provider as the executor calls it, with every stream on: the provider is dot-sourced inside the script block, as Invoke-Provider does.
        function Invoke-ProviderObserved {
            param([Parameter(Mandatory)][pscustomobject]$Context, [Parameter(Mandatory)][hashtable]$Option, [Parameter(Mandatory)][string]$Provider, [switch]$Preflight)
            $providerContext = $Context
            $providerOption = $Option
            $providerFile = Join-Path $script:StageDir 'restore' "$Provider.ps1"
            $isPreflight = $Preflight.IsPresent
            Invoke-CoherenceObserved -Script {
                $providerArgument = @{ Context = $providerContext; Options = $providerOption }
                if ($isPreflight) { $providerArgument['Preflight'] = $true }
                . $providerFile @providerArgument
            }
        }

        $script:OperatorHost = @{ kind = 'operator'; resourceId = 'ops-workstation-7'; principalId = $script:Fact.Principal }
    }

    It 'leaks nothing: <Subject> with a canary in <Where>' -ForEach @(
        @{ Subject = 'mars-restore'; Where = 'every answer of the service'; Kind = 'jwt'; World = 'answer'; Exists = $false; Preflight = $false; Shape = 'azure'; Given = @{}; Without = @() }
        @{ Subject = 'mars-restore'; Where = 'the JSON that the restore host prints'; Kind = 'sas'; World = 'host'; Exists = $false; Preflight = $false; Shape = 'azure'; Given = @{}; Without = @() }
        @{ Subject = 'mars-restore'; Where = 'the source vault of the options'; Kind = 'account-key'; World = 'none'; Exists = $false; Preflight = $false; Shape = 'azure'; Given = @{ sourceVaultId = '{canary}' }; Without = @() }
        @{ Subject = 'mars-restore'; Where = 'an item of the options'; Kind = 'jwt'; World = 'none'; Exists = $false; Preflight = $false; Shape = 'azure'; Given = @{ items = @('{canary}', 'D:\Archive') }; Without = @() }
        @{ Subject = 'mars-restore'; Where = 'the restore host of the options'; Kind = 'sas'; World = 'none'; Exists = $false; Preflight = $false; Shape = 'azure'; Given = @{ restoreHost = @{ kind = 'azure-vm'; resourceId = '{canary}'; principalId = '{canary}' } }; Without = @() }
        @{ Subject = 'mars-restore'; Where = 'the target account of the options'; Kind = 'account-key'; World = 'none'; Exists = $false; Preflight = $false; Shape = 'azure'; Given = @{ targetStorageAccountId = '{canary}' }; Without = @() }
        @{ Subject = 'mars-restore'; Where = 'the passphrase secret of the options'; Kind = 'jwt'; World = 'none'; Exists = $false; Preflight = $false; Shape = 'azure'; Given = @{ passphraseSecretUri = '{canary}' }; Without = @() }
        @{ Subject = 'mars-restore'; Where = 'every option of a pre-flight'; Kind = 'sas'; World = 'none'; Exists = $false; Preflight = $true; Shape = 'azure'; Given = @{ sourceVaultId = '{canary}'; items = @('{canary}'); targetStorageAccountId = '{canary}'; passphraseSecretUri = '{canary}'; restoreHost = @{ kind = 'azure-vm'; resourceId = '{canary}'; principalId = '{canary}' } }; Without = @() }
        @{ Subject = 'mars-restore'; Where = 'the operator host and the source machine'; Kind = 'sas'; World = 'none'; Exists = $false; Preflight = $false; Shape = 'azure'; Given = @{ restoreHost = @{ kind = 'operator'; resourceId = '{canary}'; principalId = '{canary}' }; sourceMachine = '{canary}' }; Without = @('passphraseSecretUri') }
        @{ Subject = 'mars-restore'; Where = 'a host result file with the canary as members'; Kind = 'jwt'; World = 'none'; Exists = $true; Preflight = $false; Shape = 'file-members'; Given = @{}; Without = @() }
        @{ Subject = 'mars-restore'; Where = 'a host result file with a line of noise in front of the JSON'; Kind = 'account-key'; World = 'none'; Exists = $true; Preflight = $false; Shape = 'file-noise'; Given = @{}; Without = @() }
        @{ Subject = 'mabs-restore'; Where = 'the options of a run'; Kind = 'jwt'; World = 'none'; Exists = $false; Preflight = $false; Shape = 'mabs'; Given = @{ mabsVersion = '{canary}'; restoreHost = @{ kind = 'operator'; resourceId = '{canary}' }; sourceOs = '{canary}' }; Without = @() }
        @{ Subject = 'mabs-restore'; Where = 'the options of a pre-flight'; Kind = 'account-key'; World = 'none'; Exists = $false; Preflight = $true; Shape = 'mabs'; Given = @{ mabsVersion = '{canary}'; restoreHost = @{ kind = 'operator'; resourceId = '{canary}' }; sourceOs = '{canary}' }; Without = @() }
    ) {
        # A row is data only (see Expand-CoherenceToken): the text {canary} is the canary. Shape says how the options are made: azure (the options of a healthy world, with the given members replaced and the named ones left out),
        # mabs (the given members as they are), file-members and file-noise (an operator host whose result file holds the canary as members, or in a line of noise in front of the JSON).
        $canary = New-ConnectCanary -Kind $Kind
        $dir = Join-Path $TestDrive ('canary-' + [guid]::NewGuid().ToString('N'))
        $null = New-Item -ItemType Directory -Path $dir -Force
        Initialize-World -ContainerExists:$Exists -Canary $(if ($World -ceq 'none') { '' } else { $canary }) -HostMember:($World -ceq 'host')
        $replace = @{ '{canary}' = $canary }
        $file = Join-Path $dir 'host-result.json'
        $option = switch ($Shape) {
            'azure' { New-WorldOption -Override (Expand-CoherenceToken -Value $Given -Map $replace) -Remove $Without }
            'mabs' { Expand-CoherenceToken -Value $Given -Map $replace }
            'file-members' { [System.IO.File]::WriteAllText($file, (New-CoherenceHostJson -Fact $script:Fact -Override @{ canaryNote = $canary; password = $canary })); New-WorldOption -Override @{ restoreHost = $script:OperatorHost; hostResultPath = $file } -Remove @('passphraseSecretUri') }
            'file-noise' { [System.IO.File]::WriteAllText($file, ("a line of noise $canary`n" + (New-CoherenceHostJson -Fact $script:Fact))); New-WorldOption -Override @{ restoreHost = $script:OperatorHost; hostResultPath = $file } -Remove @('passphraseSecretUri') }
        }
        $inputText = @(ConvertTo-Json -InputObject @($option, $script:World.State.Routes) -Depth 20 -Compress) + @(Get-ChildItem -LiteralPath $dir -Recurse -File | ForEach-Object { $_.FullName; [System.IO.File]::ReadAllText($_.FullName) })
        $inputText -join "`n" | Should -Match ([regex]::Escape([regex]::Match($canary, '[0-9a-f]{14,}').Value)) -Because 'a row that planted nothing would pass without looking'
        $observed = Invoke-ProviderObserved -Context (New-WorldContext) -Option $option -Provider $Subject -Preflight:$Preflight
        $observed.Error | Should -BeNullOrEmpty -Because 'a provider answers with a result and does not throw'
        @($observed.Output).Count | Should -BeGreaterThan 0 -Because 'a subject that answered nothing would make the scan vacuous'
        if ($World -ceq 'answer') { @(Get-ConnectMockCall -Mock $script:World.State).Count | Should -BeGreaterThan 0 -Because 'the answers that hold the canary were read' }
        $leak = @(Get-CoherenceCanaryLeak -Canary @($canary) -Observation $observed)
        $leak | Should -BeNullOrEmpty -Because ($leak -join '; ')
    }
}

Describe 'the plant of form A in a world: Get-CoherenceWorldRoute puts the canary where a provider reads and nowhere that it must not (proof of the plant)' {

    BeforeAll {
        # The JSON line that a Run Command route answers with: the last line of the message of its one output, and the first line is the noise before it.
        function Get-HostLine {
            param([Parameter(Mandatory)][hashtable]$Route, [switch]$Noise)
            $line = ([string]$Route.Body.value[0].message).Split("`n")
            $(if ($Noise) { $line[0] } else { $line[-1] })
        }
    }

    It 'plants the canary in the line of noise, in two members of every body and in no member of the JSON of the host' {
        $canary = New-ConnectCanary -Kind jwt
        $route = @(Get-CoherenceWorldRoute -Fact $script:Fact -Canary $canary)
        foreach ($entry in @($route | Where-Object { $_.ContainsKey('Body') })) {
            $entry.Body['canaryNote'] | Should -BeExactly $canary -Because "route $($entry.PathPattern)"
            $entry.Body['password'] | Should -BeExactly $canary -Because "route $($entry.PathPattern)"
        }
        $hostRoute = @($route | Where-Object { $_.PathPattern -match 'runCommand' })
        $hostRoute | Should -HaveCount 2
        foreach ($entry in $hostRoute) {
            Get-HostLine -Route $entry -Noise | Should -BeExactly "a line of noise $canary"
            $json = Get-HostLine -Route $entry | ConvertFrom-Json -AsHashtable
            $json.ContainsKey('canaryNote') | Should -BeFalse
            $json.ContainsKey('password') | Should -BeFalse
        }
    }

    It 'plants the canary into the members of the JSON of the host in both answers when HostMember is given' {
        $canary = New-ConnectCanary -Kind sas
        $hostRoute = @(Get-CoherenceWorldRoute -Fact $script:Fact -Canary $canary -HostMember | Where-Object { $_.PathPattern -match 'runCommand' })
        $hostRoute | Should -HaveCount 2
        foreach ($entry in $hostRoute) {
            $json = Get-HostLine -Route $entry | ConvertFrom-Json -AsHashtable
            $json['canaryNote'] | Should -BeExactly $canary
            $json['password'] | Should -BeExactly $canary
        }
    }

    It 'plants nothing when it is given no canary: a plain line of noise and no canary member in any body' {
        $route = @(Get-CoherenceWorldRoute -Fact $script:Fact -HostMember)
        foreach ($entry in @($route | Where-Object { $_.ContainsKey('Body') })) {
            $entry.Body.ContainsKey('canaryNote') | Should -BeFalse -Because "route $($entry.PathPattern)"
            $entry.Body.ContainsKey('password') | Should -BeFalse -Because "route $($entry.PathPattern)"
        }
        foreach ($entry in @($route | Where-Object { $_.PathPattern -match 'runCommand' })) {
            Get-HostLine -Route $entry -Noise | Should -BeExactly 'a line of noise'
            (Get-HostLine -Route $entry | ConvertFrom-Json -AsHashtable).ContainsKey('canaryNote') | Should -BeFalse
        }
    }

    It 'keeps the JSON that it is given for the restore answer and plants the canary around it' {
        $canary = New-ConnectCanary -Kind jwt
        $given = New-CoherenceHostJson -Fact $script:Fact -Override @{ state = 'failed'; reason = 'restore-failed' }
        $restore = @(Get-CoherenceWorldRoute -Fact $script:Fact -RestoreJson $given -Canary $canary | Where-Object { $_.ContainsKey('BodyPattern') -and $_.BodyPattern -ceq '-Mode Restore' })
        $restore | Should -HaveCount 1
        Get-HostLine -Route $restore[0] | Should -BeExactly $given
        Get-HostLine -Route $restore[0] -Noise | Should -BeExactly "a line of noise $canary"
    }
}
