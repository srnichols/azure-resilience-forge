#Requires -Version 7.4
#Requires -Modules Pester

# what the wiring changed in the provider azure-backup-vm (src/scripts/dr-pipeline/stage-modules/restore/azure-backup-vm.ps1), in tests that are new:
# options.index ( the position of the VM in a batch, 0 to 499, the index of the names of the VM, its NIC and the staging account) and, in later parts
# of this file, the selection of the point, the eligibility and the target, and the warm shell. The cloud is the world of CoherenceVmWorld.ps1: the fake az of tests/azure-backup-restore/_common.ps1
# behind the real Invoke-ScanAzRest, so the real doors, the real executor and the real handlers run. Nothing reaches Azure: the offline guard is on and az is a shim.

[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSAvoidGlobalVars', '', Justification = 'The replies of the fake az run under the provider script, where only a global variable reaches the state of the test.')]
[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'The helpers of the test build objects and routes in memory.')]
param()

BeforeDiscovery {
    $script:BadIndexCase = @(
        @{ Name = '500, one past the last'; Value = 500 }
        @{ Name = '-1'; Value = -1 }
        @{ Name = '10000'; Value = 10000 }
        @{ Name = 'the fraction 1.5'; Value = 1.5 }
        @{ Name = 'a double that is a whole number'; Value = 3.0 }
        @{ Name = 'the text 3'; Value = '3' }
        @{ Name = 'the boolean true'; Value = $true }
        @{ Name = 'a list of one number'; Value = @(3) }
        @{ Name = 'an empty text'; Value = '' }
    )
    $script:GoodIndexCase = @(
        @{ Name = 'none (the default is 0)'; Value = $null; Expected = 0 }
        @{ Name = '0'; Value = 0; Expected = 0 }
        @{ Name = '3'; Value = 3; Expected = 3 }
        @{ Name = 'a long 7'; Value = [long]7; Expected = 7 }
        @{ Name = '499, the last'; Value = 499; Expected = 499 }
    )
}

BeforeAll {
    . (Join-Path $PSScriptRoot '..' '..' 'azure-backup-restore' '_common.ps1')
    . (Join-Path $PSScriptRoot 'CoherenceVmWorld.ps1')
    $script:RepoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..' '..' '..')).Path
    $script:LibDir = Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'lib'
    $script:ProviderPath = Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'stage-modules' 'restore' 'azure-backup-vm.ps1'
    $script:ModuleNamesBefore = @(Get-Module -All | ForEach-Object { $_.Name })
    $script:NoAzure = Enter-NoAzureGuard -Root $TestDrive
    $script:ExitCodeBefore = Get-TestExitCodeState
    foreach ($name in @('ScanEngine.Common', 'ForgeRunTag', 'RestoreProvider', 'RestorePreflight', 'RestoreRole', 'AzureBackupRest', 'RestoreWarmShell', 'RestoreWaves', 'StageModule.Common')) {
        Import-Module (Join-Path $script:LibDir "$name.psm1") -ErrorAction Stop
    }
    # The cleanup path polls every five seconds for the 404 after a removal; a test shortens it (the one place that the module lets a test set).
    & (Get-Module RestoreProvider) { $script:CleanupDeleteTiming = @{ PollSeconds = 0; DefaultBudgetSeconds = 60 } }
    $script:Run = 'dr-20261105-0a1b2c3d'
    # A wait of the provider's own code that never ends (a resource that stays missing, with the sleep mocked) must fail the test and not spin for hours.
    $global:CoherenceSleeps = 0
    Mock Start-Sleep -MockWith {
        $global:CoherenceSleeps++
        if ($global:CoherenceSleeps -gt 2000) { throw 'The provider slept more than 2000 times in one scenario: a wait that does not end.' }
    }
    Mock Start-Sleep -ModuleName AzureBackupRest -MockWith {}
    Mock Start-Sleep -ModuleName RestoreRole -MockWith {}

    function Get-VmNameSet {
        # The three names that carry an index: the VM (General kind), its NIC and the staging account, as the provider derives them from the run id and the index.
        param([int]$Index = 0, [string]$OsType = 'Linux')
        $kind = $(if ($OsType -ceq 'Windows') { 'WindowsComputer' } else { 'General' })
        [pscustomobject]@{
            Vm      = New-RestoreResourceName -RunId $script:Run -Index $Index -Prefix 'vm' -Kind $kind
            Nic     = New-RestoreResourceName -RunId $script:Run -Index $Index -Prefix 'nic'
            Staging = New-RestoreResourceName -RunId $script:Run -Index $Index -Prefix 'stg' -Kind 'StorageAccount'
        }
    }

    function Start-VmWorld {
        param([hashtable]$Setting = @{}, [string[]]$Name = @('vm-source-01'), [string]$Artifacts = '')
        $script:Sleeps = 0
        $global:CoherenceSleeps = 0
        $arguments = @{ Setting = $Setting; VmName = $Name; RunId = $script:Run }
        if ($Artifacts.Length -gt 0) { $arguments['ArtifactsDir'] = $Artifacts }
        $script:World = New-CoherenceVmWorld @arguments
        $script:World
    }

    function Get-RefId {
        param([Parameter(Mandatory)][pscustomobject]$World, [Parameter(Mandatory)][string]$Kind)
        $found = @($World.Context.Restore.CleanupRefs | Where-Object { $_.kind -ceq $Kind })
        if ($found.Count -eq 0) { return $null }
        [string]$found[0].resourceId
    }

    # The functions of the provider and the constants that they read, as text: a test makes them again in its own scope (the script body is not run), so that a function of the provider
    # can be called on its own and a function of a module that it imports can be mocked (the provider imports the modules in its own scope, where a mock of the test does not reach).
    function Get-VmProviderText {
        $tokens = $null
        $errors = $null
        $ast = [System.Management.Automation.Language.Parser]::ParseFile($script:ProviderPath, [ref]$tokens, [ref]$errors)
        $name = @('$script:ProviderId', '$script:ProviderVersion', '$script:ProviderKind', '$script:RecoverySource', '$script:FindingSpec', '$script:Invariant', '$script:GuidShape')
        $text = [System.Collections.Generic.List[string]]::new()
        foreach ($statement in @($ast.EndBlock.Statements)) {
            if ($statement -is [System.Management.Automation.Language.FunctionDefinitionAst]) { $text.Add($statement.Extent.Text) }
            elseif ($statement -is [System.Management.Automation.Language.AssignmentStatementAst] -and $name -contains $statement.Left.Extent.Text) { $text.Add($statement.Extent.Text) }
        }
        $text -join "`n"
    }
}

AfterAll {
    Remove-CoherenceVmWorld
    Remove-Variable -Name CoherenceSleeps -Scope Global -ErrorAction SilentlyContinue
    & (Get-Module RestoreProvider) { Remove-Variable -Name CleanupDeleteTiming -Scope Script -ErrorAction SilentlyContinue }
    Restore-TestExitCodeState -State $script:ExitCodeBefore
    Exit-NoAzureGuard -Saved $script:NoAzure
    Remove-TestModuleSince -Before $script:ModuleNamesBefore -RepoRoot $script:RepoRoot
}

Describe 'options.index of the VM provider' {

    It 'refuses the index <Name> with an ArgumentException that names the option, before any call' -ForEach $script:BadIndexCase {
        $world = Start-VmWorld
        $option = Get-CoherenceVmOption -World $world -Override @{ index = $Value; recoveryPoint = @{ id = (Get-CoherenceVmPointId -World $world -Name 'vm-source-01') } }
        $run = Invoke-CoherenceVmProvider -ProviderPath $script:ProviderPath -Context $world.Context -Option $option -Preflight
        $run.Error | Should -Not -BeNullOrEmpty
        $run.Error.Exception | Should -BeOfType ([System.ArgumentException])
        $run.Error.Exception.Message | Should -Match "'index'"
        $world.Az.Calls.Count | Should -Be 0
    }

    It 'takes the index <Name> and makes the names of the VM, its NIC and the staging account from it, and the refs follow the names' -ForEach $script:GoodIndexCase {
        $world = Start-VmWorld
        $override = @{ recoveryPoint = @{ id = (Get-CoherenceVmPointId -World $world -Name 'vm-source-01') } }
        if ($null -ne $Value) { $override['index'] = $Value }
        $run = Invoke-CoherenceVmProvider -ProviderPath $script:ProviderPath -Context $world.Context -Option (Get-CoherenceVmOption -World $world -Override $override)
        $run.Error | Should -BeNullOrEmpty -Because "$($run.Error)"
        $result = $run.Output[0]
        $result.PSObject.Properties['failure'] | Should -BeNullOrEmpty
        $names = Get-VmNameSet -Index $Expected
        $group = $world.Cloud.Id.Group
        (Get-RefId -World $world -Kind 'vm') | Should -BeExactly "$group/providers/Microsoft.Compute/virtualMachines/$($names.Vm)"
        (Get-RefId -World $world -Kind 'network-interface') | Should -BeExactly "$group/providers/Microsoft.Network/networkInterfaces/$($names.Nic)"
        (Get-RefId -World $world -Kind 'storage-account') | Should -BeExactly "$group/providers/Microsoft.Storage/storageAccounts/$($names.Staging)"
        $put = @($world.Az.Calls | Where-Object { $_.Method -ceq 'PUT' -and $_.Path -notmatch 'roleAssignments' } | ForEach-Object { $_.Path })
        $put | Should -Contain "$group/providers/Microsoft.Storage/storageAccounts/$($names.Staging)"
        $put | Should -Contain "$group/providers/Microsoft.Network/networkInterfaces/$($names.Nic)"
        $put | Should -Contain "$group/providers/Microsoft.Compute/virtualMachines/$($names.Vm)"
        @($result.restoredRefs | Where-Object { $_.kind -ceq 'vm' })[0].resourceId | Should -BeExactly "$group/providers/Microsoft.Compute/virtualMachines/$($names.Vm)"
        @($result.cleanupRefs | ForEach-Object { $_.kind }) | Should -Be @('vm', 'network-interface', 'restored-disk-set')
        $restore = @($world.Cloud.Post)[0]
        $restore.Body['properties']['storageAccountId'] | Should -BeExactly "$group/providers/Microsoft.Storage/storageAccounts/$($names.Staging)"
    }

    It 'gives names at index 3 that differ from the names at index 0 in each of the three, and leaves the disk set ref and the disks of the service alone' {
        $zero = Get-VmNameSet -Index 0
        $three = Get-VmNameSet -Index 3
        $zero.Vm | Should -Not -BeExactly $three.Vm
        $zero.Nic | Should -Not -BeExactly $three.Nic
        $zero.Staging | Should -Not -BeExactly $three.Staging
        $three.Vm | Should -Match '^vm-0003-'
        $three.Nic | Should -Match '^nic-0003-'
        $three.Staging | Should -Match '^stg0003'
        $world = Start-VmWorld
        $override = @{ index = 3; recoveryPoint = @{ id = (Get-CoherenceVmPointId -World $world -Name 'vm-source-01') } }
        $run = Invoke-CoherenceVmProvider -ProviderPath $script:ProviderPath -Context $world.Context -Option (Get-CoherenceVmOption -World $world -Override $override)
        $run.Error | Should -BeNullOrEmpty -Because "$($run.Error)"
        (Get-RefId -World $world -Kind 'restored-disk-set') | Should -BeExactly $world.Cloud.Id.Group
        @($run.Output[0].restoredRefs | Where-Object { $_.kind -ceq 'disk' } | ForEach-Object { ($_.resourceId -split '/')[-1] } | Sort-Object) | Should -Be @('vm-source-01_datadisk_0_bbb', 'vm-source-01_osdisk_1_aaa')
    }

    It 'keeps the name of a Windows VM within 15 characters at the largest index' {
        $names = Get-VmNameSet -Index 499 -OsType 'Windows'
        $names.Vm.Length | Should -BeLessOrEqual 15
        $names.Vm | Should -Match '^vm-0499-'
    }

    It 'reads the option once, with a literal key' {
        $text = [System.IO.File]::ReadAllText($script:ProviderPath)
        [regex]::Matches($text, "\`$Options\['index'\]").Count | Should -Be 1
    }
}

Describe 'the choice of the recovery point in the VM provider' {

    BeforeAll {
        function New-PointRow {
            param([Parameter(Mandatory)][string]$Name, [Parameter(Mandatory)][datetime]$Time, [string[]]$Tier = @('InstantRP', 'HardenedRP'))
            @{ Name = $Name; Time = (Get-CoherenceIso -Value $Time); Tier = @($Tier | ForEach-Object { @{ type = $_; status = 'Valid' } }) }
        }

        function Set-VmManifestChoice {
            param([Parameter(Mandatory)][pscustomobject]$World, [Parameter(Mandatory)][hashtable]$Choice)
            $World.Context.Manifest = [pscustomobject]@{ spec = [pscustomobject]@{ restore = [pscustomobject]@{ recoveryPoint = [pscustomobject]$Choice } } }
        }

        function Invoke-ChosenVm {
            # One call with no point named: the provider lists the points of the item and chooses one.
            param([Parameter(Mandatory)][pscustomobject]$World, [hashtable]$Extra = @{}, [switch]$Preflight)
            $set = @{}
            foreach ($key in $Extra.Keys) { $set[$key] = $Extra[$key] }
            $arguments = @{ ProviderPath = $script:ProviderPath; Context = $World.Context; Option = (Get-CoherenceVmOption -World $World -Override $set) }
            if ($Preflight) { $arguments['Preflight'] = $true }
            Invoke-CoherenceVmProvider @arguments
        }

        function Get-WriteCall {
            param([Parameter(Mandatory)][pscustomobject]$World)
            , @($World.Az.Calls | Where-Object { $_.Method -cne 'GET' })
        }

        function Get-FindingOf {
            param([Parameter(Mandatory)][pscustomobject]$Result)
            if ($null -eq $Result.PSObject.Properties['findings']) { return @() }
            @($Result.findings)
        }

        function Get-CheckOf {
            param([Parameter(Mandatory)][pscustomobject]$Result, [Parameter(Mandatory)][string]$Id)
            @($Result.preflight.checks | Where-Object { $_.id -ceq $Id })[0]
        }

        function Get-PointRead {
            param([Parameter(Mandatory)][pscustomobject]$World)
            @($World.Az.Calls | Where-Object { $_.Method -ceq 'GET' -and $_.Path -match '/recoveryPoints/\d+$' } | ForEach-Object { ($_.Path -split '/')[-1] })
        }
    }

    BeforeDiscovery {
        $script:BadManifestCase = @(
            @{ Name = 'a tierPreference that is none of the three'; Choice = @{ tierPreference = 'bogus' }; Reason = 'recovery-point-preference-invalid' }
            @{ Name = 'a selection that is neither latest nor at'; Choice = @{ selection = 'newest' }; Reason = 'recovery-point-preference-invalid' }
            @{ Name = 'a selection of at with no instant'; Choice = @{ selection = 'at' }; Reason = 'recovery-point-at-invalid' }
            @{ Name = 'an instant that is not one'; Choice = @{ at = 'yesterday' }; Reason = 'recovery-point-at-invalid' }
            @{ Name = 'an instant without a zone'; Choice = @{ at = '2026-11-01T00:00:00' }; Reason = 'recovery-point-at-invalid' }
            @{ Name = 'a selection of latest with an instant'; Choice = @{ selection = 'latest'; at = '2026-11-01T00:00:00Z' }; Reason = 'recovery-point-preference-invalid' }
        )
        $script:BadOptionCase = @(
            @{ Name = 'a selection that is neither latest nor at'; Choice = @{ selection = 'newest' } }
            @{ Name = 'a tierPreference that is none of the three'; Choice = @{ tierPreference = 'cold' } }
            @{ Name = 'an instant that is not one'; Choice = @{ at = 'tomorrow' } }
            @{ Name = 'an instant that is a number'; Choice = @{ at = 5 } }
            @{ Name = 'an instant without a zone'; Choice = @{ at = '2026-11-01T00:00:00' } }
        )
        $script:AnyWord = @(@{ Word = 'snapshot' }, @{ Word = 'any' })
    }

    It 'chooses the newest point that has a snapshot from a list in any order, and reads only that point' {
        $now = [datetime]::UtcNow
        $world = Start-VmWorld -Setting @{ PointList = @{ 'vm-source-01' = @((New-PointRow -Name '100' -Time $now.AddDays(-3)), (New-PointRow -Name '300' -Time $now.AddDays(-1)), (New-PointRow -Name '200' -Time $now.AddDays(-2))) } }
        $call = Invoke-ChosenVm -World $world
        $call.Error | Should -BeNullOrEmpty -Because "$($call.Error)"
        $result = $call.Output[0]
        $result.PSObject.Properties['failure'] | Should -BeNullOrEmpty
        $result.recoveryPoint.id | Should -BeExactly (Get-CoherenceVmPointId -World $world -Name 'vm-source-01' -Point '300')
        $result.recoveryPoint.tier | Should -BeExactly 'snapshot'
        @(Get-FindingOf -Result $result | Where-Object { $_.id -ceq 'snapshot-retention-expired' }).Count | Should -Be 0
        @(Get-PointRead -World $world) | Should -Be @('300')
    }

    It 'takes the point that the options name and not the one of the context when the two differ: the option wins, as in the other three providers' {
        $now = [datetime]::UtcNow
        $world = Start-VmWorld -Setting @{ PointList = @{ 'vm-source-01' = @((New-PointRow -Name '100' -Time $now.AddDays(-3)), (New-PointRow -Name '200' -Time $now.AddDays(-1))) } }
        $world.Context.Restore.RecoveryPoint = [pscustomobject]@{ id = (Get-CoherenceVmPointId -World $world -Name 'vm-source-01' -Point '200') }
        $call = Invoke-ChosenVm -World $world -Extra @{ recoveryPoint = @{ id = (Get-CoherenceVmPointId -World $world -Name 'vm-source-01' -Point '100') } } -Preflight
        $call.Error | Should -BeNullOrEmpty -Because "$($call.Error)"
        @(Get-PointRead -World $world) | Should -Be @('100')
    }

    It 'never chooses a point that is dated after now' {
        $now = [datetime]::UtcNow
        $world = Start-VmWorld -Setting @{ PointList = @{ 'vm-source-01' = @((New-PointRow -Name '900' -Time $now.AddDays(5)), (New-PointRow -Name '100' -Time $now.AddDays(-2))) } }
        $call = Invoke-ChosenVm -World $world
        $call.Error | Should -BeNullOrEmpty -Because "$($call.Error)"
        $call.Output[0].recoveryPoint.id | Should -BeExactly (Get-CoherenceVmPointId -World $world -Name 'vm-source-01' -Point '100')
        @(Get-PointRead -World $world) | Should -Be @('100')
    }

    It 'falls back to the newest vault copy when no point has a snapshot any more, and says so with an info finding' {
        $now = [datetime]::UtcNow
        $world = Start-VmWorld -Setting @{ PointList = @{ 'vm-source-01' = @((New-PointRow -Name '100' -Time $now.AddDays(-3) -Tier @('HardenedRP')), (New-PointRow -Name '200' -Time $now.AddDays(-1) -Tier @('HardenedRP'))) } }
        $call = Invoke-ChosenVm -World $world
        $call.Error | Should -BeNullOrEmpty -Because "$($call.Error)"
        $result = $call.Output[0]
        $result.recoveryPoint.id | Should -BeExactly (Get-CoherenceVmPointId -World $world -Name 'vm-source-01' -Point '200')
        $result.recoveryPoint.tier | Should -BeExactly 'vault'
        $expired = @(Get-FindingOf -Result $result | Where-Object { $_.id -ceq 'snapshot-retention-expired' })
        $expired.Count | Should -Be 1
        $expired[0].severity | Should -BeExactly 'info'
    }

    It 'chooses the newest point that is not after options.recoveryPoint.at' {
        $now = [datetime]::UtcNow
        $world = Start-VmWorld -Setting @{ PointList = @{ 'vm-source-01' = @((New-PointRow -Name '100' -Time $now.AddDays(-3)), (New-PointRow -Name '200' -Time $now.AddDays(-2)), (New-PointRow -Name '300' -Time $now.AddDays(-1))) } }
        $call = Invoke-ChosenVm -World $world -Extra @{ recoveryPoint = @{ selection = 'at'; at = (Get-CoherenceIso -Value $now.AddDays(-2).AddHours(1)) } }
        $call.Error | Should -BeNullOrEmpty -Because "$($call.Error)"
        $call.Output[0].recoveryPoint.id | Should -BeExactly (Get-CoherenceVmPointId -World $world -Name 'vm-source-01' -Point '200')
    }

    It 'reads the instant from the manifest when the options give none, and the options win when they give one' {
        $now = [datetime]::UtcNow
        $setting = @{ PointList = @{ 'vm-source-01' = @((New-PointRow -Name '100' -Time $now.AddDays(-3)), (New-PointRow -Name '200' -Time $now.AddDays(-2)), (New-PointRow -Name '300' -Time $now.AddDays(-1))) } }
        $world = Start-VmWorld -Setting $setting
        Set-VmManifestChoice -World $world -Choice @{ selection = 'at'; at = (Get-CoherenceIso -Value $now.AddDays(-2).AddHours(1)) }
        $fromManifest = Invoke-ChosenVm -World $world
        $fromManifest.Error | Should -BeNullOrEmpty -Because "$($fromManifest.Error)"
        $fromManifest.Output[0].recoveryPoint.id | Should -BeExactly (Get-CoherenceVmPointId -World $world -Name 'vm-source-01' -Point '200')
        $world = Start-VmWorld -Setting $setting
        Set-VmManifestChoice -World $world -Choice @{ selection = 'at'; at = (Get-CoherenceIso -Value $now.AddDays(-2).AddHours(1)) }
        $fromOption = Invoke-ChosenVm -World $world -Extra @{ recoveryPoint = @{ at = (Get-CoherenceIso -Value $now.AddDays(-3).AddHours(1)) } }
        $fromOption.Error | Should -BeNullOrEmpty -Because "$($fromOption.Error)"
        $fromOption.Output[0].recoveryPoint.id | Should -BeExactly (Get-CoherenceVmPointId -World $world -Name 'vm-source-01' -Point '100')
    }

    It 'maps a manifest tierPreference of vault to vault-only (a point whose snapshot is gone), and none or any to snapshot-first' {
        $now = [datetime]::UtcNow
        $setting = @{ PointList = @{ 'vm-source-01' = @((New-PointRow -Name '100' -Time $now.AddDays(-3) -Tier @('HardenedRP')), (New-PointRow -Name '300' -Time $now.AddDays(-1))) } }
        $world = Start-VmWorld -Setting $setting
        Set-VmManifestChoice -World $world -Choice @{ tierPreference = 'vault' }
        $vault = Invoke-ChosenVm -World $world
        $vault.Error | Should -BeNullOrEmpty -Because "$($vault.Error)"
        $vault.Output[0].recoveryPoint.id | Should -BeExactly (Get-CoherenceVmPointId -World $world -Name 'vm-source-01' -Point '100')
        $vault.Output[0].recoveryPoint.tier | Should -BeExactly 'vault'
        $world = Start-VmWorld -Setting $setting
        $none = Invoke-ChosenVm -World $world
        $none.Error | Should -BeNullOrEmpty -Because "$($none.Error)"
        $none.Output[0].recoveryPoint.id | Should -BeExactly (Get-CoherenceVmPointId -World $world -Name 'vm-source-01' -Point '300')
        $none.Output[0].recoveryPoint.tier | Should -BeExactly 'snapshot'
    }

    It 'maps a manifest tierPreference of <Word> to snapshot-first' -ForEach $script:AnyWord {
        $now = [datetime]::UtcNow
        $world = Start-VmWorld -Setting @{ PointList = @{ 'vm-source-01' = @((New-PointRow -Name '100' -Time $now.AddDays(-3) -Tier @('HardenedRP')), (New-PointRow -Name '300' -Time $now.AddDays(-1))) } }
        Set-VmManifestChoice -World $world -Choice @{ tierPreference = $Word }
        $call = Invoke-ChosenVm -World $world
        $call.Error | Should -BeNullOrEmpty -Because "$($call.Error)"
        $call.Output[0].recoveryPoint.id | Should -BeExactly (Get-CoherenceVmPointId -World $world -Name 'vm-source-01' -Point '300')
        $call.Output[0].recoveryPoint.tier | Should -BeExactly 'snapshot'
    }

    It 'lets options.recoveryPoint.tierPreference win over the manifest' {
        $now = [datetime]::UtcNow
        $world = Start-VmWorld -Setting @{ PointList = @{ 'vm-source-01' = @((New-PointRow -Name '100' -Time $now.AddDays(-3) -Tier @('HardenedRP')), (New-PointRow -Name '300' -Time $now.AddDays(-1))) } }
        Set-VmManifestChoice -World $world -Choice @{ tierPreference = 'vault' }
        $call = Invoke-ChosenVm -World $world -Extra @{ recoveryPoint = @{ tierPreference = 'snapshot' } }
        $call.Error | Should -BeNullOrEmpty -Because "$($call.Error)"
        $call.Output[0].recoveryPoint.id | Should -BeExactly (Get-CoherenceVmPointId -World $world -Name 'vm-source-01' -Point '300')
    }

    It 'reads the second page of the list too, and the newest point of it wins' {
        $now = [datetime]::UtcNow
        $world = Start-VmWorld -Setting @{ ListPaging = $true; PointList = @{ 'vm-source-01' = @((New-PointRow -Name '100' -Time $now.AddDays(-3)), (New-PointRow -Name '300' -Time $now.AddDays(-1)), (New-PointRow -Name '200' -Time $now.AddDays(-2))) } }
        $call = Invoke-ChosenVm -World $world
        $call.Error | Should -BeNullOrEmpty -Because "$($call.Error)"
        $call.Output[0].recoveryPoint.id | Should -BeExactly (Get-CoherenceVmPointId -World $world -Name 'vm-source-01' -Point '300')
        @($world.Az.Calls | Where-Object { $_.Method -ceq 'GET' -and $_.Path -match '/recoveryPoints$' }).Count | Should -Be 2
    }

    It 'takes an empty list for <Name> as unavailable(no-recovery-point) of the check retention, and writes nothing' -ForEach @(
        @{ Name = 'no point at all'; Point = @() }
        @{ Name = 'a point that is dated after now only'; Point = @('future') }
    ) {
        $setting = @{ PointList = @{ 'vm-source-01' = @() } }
        if ($Point.Count -gt 0) { $setting['PointList'] = @{ 'vm-source-01' = @((New-PointRow -Name '900' -Time ([datetime]::UtcNow.AddDays(5)))) } }
        $world = Start-VmWorld -Setting $setting
        $call = Invoke-ChosenVm -World $world
        $call.Error | Should -BeNullOrEmpty -Because "$($call.Error)"
        $result = $call.Output[0]
        $check = Get-CheckOf -Result $result -Id 'retention'
        $check.state | Should -BeExactly 'unavailable'
        $check.reason | Should -BeExactly 'no-recovery-point'
        $result.recoveryPoint | Should -BeNullOrEmpty
        (Get-WriteCall -World $world).Count | Should -Be 0
    }

    It 'refuses <Name> of the manifest as unavailable(<Reason>) of the check retention, before any list and any write' -ForEach $script:BadManifestCase {
        $world = Start-VmWorld
        Set-VmManifestChoice -World $world -Choice $Choice
        $call = Invoke-ChosenVm -World $world
        $call.Error | Should -BeNullOrEmpty -Because "$($call.Error)"
        $check = Get-CheckOf -Result $call.Output[0] -Id 'retention'
        $check.state | Should -BeExactly 'unavailable'
        $check.reason | Should -BeExactly $Reason
        (Get-WriteCall -World $world).Count | Should -Be 0
        @($world.Az.Calls | Where-Object { $_.Path -match '/recoveryPoints' }).Count | Should -Be 0
    }

    It 'refuses <Name> in options.recoveryPoint with an ArgumentException that names the option, before any call' -ForEach $script:BadOptionCase {
        $world = Start-VmWorld
        $call = Invoke-ChosenVm -World $world -Extra @{ recoveryPoint = $Choice } -Preflight
        $call.Error | Should -Not -BeNullOrEmpty
        $call.Error.Exception | Should -BeOfType ([System.ArgumentException])
        $call.Error.Exception.Message | Should -Match "'recoveryPoint'"
        $world.Az.Calls.Count | Should -Be 0
    }

    It 'derives the item of the VM by the shape that a real read shows and lists the points under it, with no read of the item itself' {
        $world = Start-VmWorld
        $call = Invoke-ChosenVm -World $world -Preflight
        $call.Error | Should -BeNullOrEmpty -Because "$($call.Error)"
        $item = $world.Cloud.Vm['vm-source-01'].ItemPath
        $item | Should -BeExactly (Get-CoherenceVmItemPath -VaultId $world.Cloud.Id.Vault -Group 'rg-source' -Name 'vm-source-01')
        @($world.Az.Calls | Where-Object { $_.Method -ceq 'GET' -and $_.Path -ceq "$item/recoveryPoints" }).Count | Should -Be 1
        @($world.Az.Calls | Where-Object { $_.Path -ceq $item }).Count | Should -Be 0
    }

    It 'still reads a point that is named as built: no list, the same call as before, and the eligibility is asked all the same' {
        $world = Start-VmWorld
        $call = Invoke-ChosenVm -World $world -Extra @{ recoveryPoint = @{ id = (Get-CoherenceVmPointId -World $world -Name 'vm-source-01') } }
        $call.Error | Should -BeNullOrEmpty -Because "$($call.Error)"
        $call.Output[0].PSObject.Properties['failure'] | Should -BeNullOrEmpty
        @($world.Az.Calls | Where-Object { $_.Path -match '/recoveryPoints$' }).Count | Should -Be 0
        @($world.Az.Calls | Where-Object { $_.Path -ceq "/subscriptions/$($world.Cloud.Id.Sub)" -or $_.Path -ceq $world.Cloud.Vm['vm-source-01'].Id }).Count | Should -Be 0
    }

    Context 'a restore into another subscription than the vault (the isolated twin)' {

        BeforeAll {
            $script:Other = '99999999-9999-9999-9999-999999999999'
            $script:TenantA = '44444444-4444-4444-4444-444444444444'
            $script:Bodies = @{
                clean  = @{ properties = @{ storageProfile = @{ osDisk = @{ name = 'os'; managedDisk = @{ id = 'x' } }; dataDisks = @() } } }
                cmk    = @{ properties = @{ storageProfile = @{ osDisk = @{ name = 'os'; managedDisk = @{ id = 'x'; diskEncryptionSet = @{ id = '/subscriptions/00000000-0000-0000-0000-000000000003/resourceGroups/rg-key/providers/Microsoft.Compute/diskEncryptionSets/des1' } } }; dataDisks = @() } } }
                legacy = @{ properties = @{ storageProfile = @{ osDisk = @{ name = 'os'; vhd = @{ uri = 'https://legacy.example.invalid/vhds/os.vhd' } }; dataDisks = @() } } }
            }
            function Get-IsolatedSetting {
                param([hashtable]$Change = @{})
                $vaultOnly = @((New-PointRow -Name '500' -Time ([datetime]::UtcNow.AddDays(-1)) -Tier @('HardenedRP')))
                $set = @{ VaultSub = $script:Other; VaultIdentity = $true; VaultTenant = $script:TenantA; SubscriptionTenant = $script:TenantA; VaultCsr = 'Enabled'; PointList = @{ 'vm-source-01' = $vaultOnly }; SourceVmBody = $script:Bodies['clean'] }
                foreach ($key in $Change.Keys) { $set[$key] = $Change[$key] }
                $set
            }
            function Get-IsolatedRead {
                param([Parameter(Mandatory)][pscustomobject]$World)
                @($World.Az.Calls | Where-Object { $_.Method -ceq 'GET' -and ($_.Path -ceq "/subscriptions/$($World.Cloud.Id.Sub)" -or $_.Path -ceq $World.Cloud.Vm['vm-source-01'].Id) } | ForEach-Object { $_.Path })
            }
        }

        BeforeDiscovery {
            $script:RefusedCase = @(
                @{ Name = 'the vault says Disabled'; Change = @{ VaultCsr = 'Disabled' }; Body = ''; Reason = 'csr-vault-disabled' }
                @{ Name = 'the vault says PermanentlyDisabled'; Change = @{ VaultCsr = 'PermanentlyDisabled' }; Body = ''; Reason = 'csr-vault-permanently-disabled' }
                @{ Name = 'the vault says nothing of it'; Change = @{ VaultCsr = $null }; Body = ''; Reason = 'csr-vault-state-unknown' }
                @{ Name = 'a disk is encrypted with a key of the customer'; Change = @{}; Body = 'cmk'; Reason = 'csr-cmk' }
                @{ Name = 'the VM has an unmanaged disk'; Change = @{}; Body = 'legacy'; Reason = 'csr-unmanaged-disk' }
                @{ Name = 'the VM is encrypted with ADE'; Change = @{ Encrypted = $true }; Body = ''; Reason = 'csr-ade' }
                @{ Name = 'the two tenants differ'; Change = @{ SubscriptionTenant = '55555555-5555-5555-5555-555555555555' }; Body = ''; Reason = 'cross-tenant' }
            )
        }

        It 'restores from the vault tier when the vault allows it and the facts are clean: the tier is changed with a finding, the tenants and the VM are read once each' {
            $world = Start-VmWorld -Setting (Get-IsolatedSetting)
            $call = Invoke-ChosenVm -World $world
            $call.Error | Should -BeNullOrEmpty -Because "$($call.Error)"
            $result = $call.Output[0]
            $result.PSObject.Properties['failure'] | Should -BeNullOrEmpty
            $result.recoveryPoint.tier | Should -BeExactly 'vault'
            @($result.preflight.checks | Where-Object { $_.state -ceq 'unavailable' }).Count | Should -Be 0
            @($result.preflight.checks | Where-Object { $_.id -ceq 'csr-constraint' }).Count | Should -Be 0
            @(Get-FindingOf -Result $result | ForEach-Object { $_.id }) | Should -Contain 'tier-changed'
            @(Get-FindingOf -Result $result | ForEach-Object { $_.id }) | Should -Not -Contain 'subnet-unresolved'
            @(Get-IsolatedRead -World $world) | Should -Be @("/subscriptions/$($world.Cloud.Id.Sub)", $world.Cloud.Vm['vm-source-01'].Id)
            @($world.Cloud.Post).Count | Should -Be 1
        }

        It 'refuses with unavailable(csr-constraint) and the reason <Reason> when <Name>, appends the check last, and writes nothing' -ForEach $script:RefusedCase {
            $change = $Change.Clone()
            if ($Body.Length -gt 0) { $change['SourceVmBody'] = $script:Bodies[$Body] }
            $world = Start-VmWorld -Setting (Get-IsolatedSetting -Change $change)
            $call = Invoke-ChosenVm -World $world
            $call.Error | Should -BeNullOrEmpty -Because "$($call.Error)"
            $result = $call.Output[0]
            $check = Get-CheckOf -Result $result -Id 'csr-constraint'
            $check.state | Should -BeExactly 'unavailable'
            $check.reason | Should -BeExactly $Reason
            @($result.preflight.checks)[-1].id | Should -BeExactly 'csr-constraint'
            @($result.preflight.checks | Where-Object { $_.id -ceq 'retention' })[0].state | Should -BeExactly 'pass'
            $result.recoveryPoint | Should -BeNullOrEmpty
            (Get-WriteCall -World $world).Count | Should -Be 0
        }

        It 'takes a VM that cannot be read for unknown facts, and unknown fails closed: csr-fact-unknown' {
            $world = Start-VmWorld -Setting (Get-IsolatedSetting -Change @{ SourceVmBody = $null })
            $call = Invoke-ChosenVm -World $world
            $call.Error | Should -BeNullOrEmpty -Because "$($call.Error)"
            $check = Get-CheckOf -Result $call.Output[0] -Id 'csr-constraint'
            $check.state | Should -BeExactly 'unavailable'
            $check.reason | Should -BeExactly 'csr-fact-unknown'
            (Get-WriteCall -World $world).Count | Should -Be 0
        }

        It 'does not refuse a restore when the tenant of the target cannot be read, and says so with the finding tenant-unverified' {
            $world = Start-VmWorld -Setting (Get-IsolatedSetting -Change @{ SubscriptionTenant = $null })
            $call = Invoke-ChosenVm -World $world
            $call.Error | Should -BeNullOrEmpty -Because "$($call.Error)"
            $result = $call.Output[0]
            $result.PSObject.Properties['failure'] | Should -BeNullOrEmpty
            @($result.preflight.checks | Where-Object { $_.id -ceq 'csr-constraint' }).Count | Should -Be 0
            $unverified = @(Get-FindingOf -Result $result | Where-Object { $_.id -ceq 'tenant-unverified' })
            $unverified.Count | Should -Be 1
            $unverified[0].severity | Should -BeExactly 'info'
        }

        It 'asks the eligibility for a point that is named too: the snapshot copy of a named point cannot be restored into another subscription' {
            $world = Start-VmWorld -Setting (Get-IsolatedSetting -Change @{ PointList = @{} })
            $call = Invoke-ChosenVm -World $world -Extra @{ recoveryPoint = @{ id = (Get-CoherenceVmPointId -World $world -Name 'vm-source-01') } }
            $call.Error | Should -BeNullOrEmpty -Because "$($call.Error)"
            $check = Get-CheckOf -Result $call.Output[0] -Id 'csr-constraint'
            $check.state | Should -BeExactly 'unavailable'
            $check.reason | Should -BeExactly 'csr-snapshot-tier'
            @($world.Az.Calls | Where-Object { $_.Path -match '/recoveryPoints$' }).Count | Should -Be 0
            (Get-WriteCall -World $world).Count | Should -Be 0
        }

        It 'refuses a vault-only choice into another subscription for a point whose snapshot still exists, with no write' {
            $both = @((New-PointRow -Name '700' -Time ([datetime]::UtcNow.AddDays(-1))))
            $world = Start-VmWorld -Setting (Get-IsolatedSetting -Change @{ PointList = @{ 'vm-source-01' = $both } })
            $call = Invoke-ChosenVm -World $world
            $call.Error | Should -BeNullOrEmpty -Because "$($call.Error)"
            $check = Get-CheckOf -Result $call.Output[0] -Id 'retention'
            $check.state | Should -BeExactly 'unavailable'
            $check.reason | Should -BeExactly 'no-recovery-point'
            (Get-WriteCall -World $world).Count | Should -Be 0
        }
    }
}

Describe 'the warm shell in the VM provider' {

    BeforeAll {
        # The functions of the provider are made again in the scope of a test (Get-VmProviderText), so that Find-WarmShell and Invoke-WarmShellSwap can be mocked.
        function New-WarmRun {
            @{ Complete = $false; Failure = $null; Cleanup = $null; Findings = [System.Collections.Generic.List[object]]::new(); Disk = @(); RequestedAt = $null; JobId = $null; JobStartedAt = $null; JobCompletedAt = $null; DataReadyAt = $null; Shell = $null; Measurement = [System.Collections.Generic.List[object]]::new() }
        }

        function New-WarmOption {
            param([string]$Mode = 'prefer', [string]$VmId = $null, [bool]$Stop = $true)
            [pscustomobject]@{ WarmMode = $Mode; WarmVmId = $VmId; WarmStop = $Stop; VmCreation = 'attach'; SharedScope = $false; VaultId = '/subscriptions/00000000-0000-0000-0000-000000000003/resourceGroups/rg-vault/providers/Microsoft.RecoveryServices/vaults/rsv-test-01' }
        }

        $script:ShellVm = '/subscriptions/00000000-0000-0000-0000-000000000003/resourceGroups/rg-forge-dt-test/providers/Microsoft.Compute/virtualMachines/vm-shell'
        $script:OsDisk = '/subscriptions/00000000-0000-0000-0000-000000000003/resourceGroups/rg-forge-dt-test/providers/Microsoft.Compute/disks/os-restored'
        $script:OneDisk = @([pscustomobject]@{ id = $script:OsDisk })
        $script:Finding = { param($Id, $Severity) [pscustomobject]@{ id = $Id; severity = $Severity; category = 'recovery'; title = "the finding $Id" } }
    }

    BeforeEach {
        . ([scriptblock]::Create((Get-VmProviderText)))
        $script:Context = New-RestoreTestContext -RunId $script:Run
    }

    It 'does nothing for the mode off: no read of a shell, and the attach path goes on' {
        Mock Find-WarmShell { throw 'must not be called' }
        $run = New-WarmRun
        (Invoke-VmWarmShell -Option (New-WarmOption -Mode 'off') -Run $run -Disk $script:OneDisk -OsDiskId $script:OsDisk) | Should -BeFalse
        Should -Invoke Find-WarmShell -Times 0 -Exactly
        $run.Failure | Should -BeNullOrEmpty
        $run.Complete | Should -BeFalse
    }

    It 'swaps into a compatible shell instead of the NIC and the VM: the shell is the VM of the call, DataReadyAt is the swap, and the findings and the measurements of the swap enter the run' {
        Mock Find-WarmShell { [pscustomobject]@{ Mode = $Mode; State = 'found'; Reason = $null; Detail = $null; Shell = [pscustomobject]@{ Id = $script:ShellVm }; Findings = @() } }
        $ready = [datetime]::UtcNow
        Mock Invoke-WarmShellSwap {
            [pscustomobject]@{ State = 'completed'; Reason = $null; Detail = $null; DataReadyAt = $ready; Measurements = @([pscustomobject]@{ name = 'restore.warmshell.swap'; value = 42 }); Findings = @(& $script:Finding 'warm-shell-swap' 'info') }
        }
        $run = New-WarmRun
        $disk = @([pscustomobject]@{ id = $script:OsDisk })
        (Invoke-VmWarmShell -Option (New-WarmOption -Mode 'prefer') -Run $run -Disk $disk -OsDiskId $script:OsDisk) | Should -BeTrue
        $run.Complete | Should -BeTrue
        $run.Failure | Should -BeNullOrEmpty
        $run.Shell.Id | Should -BeExactly $script:ShellVm
        $run.DataReadyAt | Should -Be $ready
        @($run.Measurement | ForEach-Object { $_.name }) | Should -Be @('restore.warmshell.swap')
        @($run.Findings | ForEach-Object { $_.id }) | Should -Be @('warm-shell-swap')
        Should -Invoke Find-WarmShell -Times 1 -Exactly -ParameterFilter { $Mode -ceq 'prefer' -and $RestoredDisk -ceq $script:OsDisk -and -not $PSBoundParameters.ContainsKey('VmId') }
        Should -Invoke Invoke-WarmShellSwap -Times 1 -Exactly -ParameterFilter { $Shell.Id -ceq $script:ShellVm -and $StopBeforeSwap -eq $true }
    }

    It 'passes the shell that the caller names and the stop before the swap that the caller chose' {
        Mock Find-WarmShell { [pscustomobject]@{ Mode = $Mode; State = 'found'; Reason = $null; Detail = $null; Shell = [pscustomobject]@{ Id = $script:ShellVm }; Findings = @() } }
        Mock Invoke-WarmShellSwap { [pscustomobject]@{ State = 'completed'; Reason = $null; Detail = $null; DataReadyAt = [datetime]::UtcNow; Measurements = @(); Findings = @() } }
        $run = New-WarmRun
        [void](Invoke-VmWarmShell -Option (New-WarmOption -Mode 'require' -VmId $script:ShellVm -Stop $false) -Run $run -Disk $script:OneDisk -OsDiskId $script:OsDisk)
        Should -Invoke Find-WarmShell -Times 1 -Exactly -ParameterFilter { $Mode -ceq 'require' -and $VmId -ceq $script:ShellVm }
        Should -Invoke Invoke-WarmShellSwap -Times 1 -Exactly -ParameterFilter { $StopBeforeSwap -eq $false }
    }

    It 'gives the swap the OS disk by id and every data disk by id with the LUN that the disk plan gave it, whatever the order of the names' {
        $base = '/subscriptions/00000000-0000-0000-0000-000000000003/resourceGroups/rg-forge-dt-test/providers/Microsoft.Compute/disks'
        $plan = [pscustomobject]@{
            Os         = [pscustomobject]@{ Id = $script:OsDisk; Name = 'vm-source-01_osdisk_1_x'; OsType = 'Linux'; Lun = -1 }
            Data       = @(
                [pscustomobject]@{ Id = "$base/vm-source-01_datadisk_10_x"; Name = 'vm-source-01_datadisk_10_x'; OsType = $null; Lun = 0 }
                [pscustomobject]@{ Id = "$base/vm-source-01_datadisk_2_x"; Name = 'vm-source-01_datadisk_2_x'; OsType = $null; Lun = 7 }
            )
            LunAssumed = $false
        }
        $swapDisk = @(Get-VmSwapDisk -DiskPlan $plan)
        $swapDisk.Count | Should -Be 3
        $swapDisk[0].id | Should -BeExactly $script:OsDisk
        $swapDisk[0].PSObject.Properties.Name | Should -Not -Contain 'lun'
        $swapDisk[1].id | Should -BeExactly "$base/vm-source-01_datadisk_10_x"
        $swapDisk[1].lun | Should -Be 0
        $swapDisk[2].id | Should -BeExactly "$base/vm-source-01_datadisk_2_x"
        $swapDisk[2].lun | Should -Be 7
        $swapDisk[2].lun | Should -BeOfType ([int])
    }

    It 'gives the swap the OS disk alone when the restore has no data disk' {
        $plan = [pscustomobject]@{ Os = [pscustomobject]@{ Id = $script:OsDisk; Name = 'vm-source-01_osdisk_1_x'; OsType = 'Linux'; Lun = -1 }; Data = @(); LunAssumed = $false }
        $swapDisk = @(Get-VmSwapDisk -DiskPlan $plan)
        $swapDisk.Count | Should -Be 1
        $swapDisk[0].id | Should -BeExactly $script:OsDisk
    }

    It 'hands the disks that it is given to Invoke-WarmShellSwap as they are, with their LUNs' {
        Mock Find-WarmShell { [pscustomobject]@{ Mode = $Mode; State = 'found'; Reason = $null; Detail = $null; Shell = [pscustomobject]@{ Id = $script:ShellVm }; Findings = @() } }
        Mock Invoke-WarmShellSwap { [pscustomobject]@{ State = 'completed'; Reason = $null; Detail = $null; DataReadyAt = [datetime]::UtcNow; Measurements = @(); Findings = @() } }
        $data = '/subscriptions/00000000-0000-0000-0000-000000000003/resourceGroups/rg-forge-dt-test/providers/Microsoft.Compute/disks/data-restored'
        $disk = @([pscustomobject]@{ id = $script:OsDisk }, [pscustomobject]@{ id = $data; lun = 5 })
        [void](Invoke-VmWarmShell -Option (New-WarmOption -Mode 'prefer') -Run (New-WarmRun) -Disk $disk -OsDiskId $script:OsDisk)
        Should -Invoke Invoke-WarmShellSwap -Times 1 -Exactly -ParameterFilter { @($RestoredDisk).Count -eq 2 -and $RestoredDisk[0].id -ceq $script:OsDisk -and $RestoredDisk[1].lun -eq 5 }
    }

    It 'calls the warm shell with the disks of the disk plan and not with the raw list of the restore job: the one call in Invoke-VmRestoreBody names Get-VmSwapDisk for its -Disk' {
        $tokens = $null
        $errors = $null
        $ast = [System.Management.Automation.Language.Parser]::ParseFile($script:ProviderPath, [ref]$tokens, [ref]$errors)
        $call = @($ast.FindAll({ param($node) $node -is [System.Management.Automation.Language.CommandAst] -and $node.GetCommandName() -ceq 'Invoke-VmWarmShell' }, $true))
        $call.Count | Should -Be 1
        $element = @($call[0].CommandElements)
        $at = -1
        for ($index = 0; $index -lt $element.Count; $index++) {
            if ($element[$index] -is [System.Management.Automation.Language.CommandParameterAst] -and $element[$index].ParameterName -ceq 'Disk') { $at = $index }
        }
        $at | Should -BeGreaterThan 0
        $element[$at + 1].Extent.Text | Should -Match 'Get-VmSwapDisk\s+-DiskPlan\s+\$diskPlan'
    }

    It 'goes on with the attach path when prefer finds no shell, and keeps the finding of the module' {
        Mock Find-WarmShell { [pscustomobject]@{ Mode = $Mode; State = 'none'; Reason = $null; Detail = $null; Shell = $null; Findings = @(& $script:Finding 'warm-shell-skipped' 'info') } }
        Mock Invoke-WarmShellSwap { throw 'must not be called' }
        $run = New-WarmRun
        (Invoke-VmWarmShell -Option (New-WarmOption -Mode 'prefer') -Run $run -Disk $script:OneDisk -OsDiskId $script:OsDisk) | Should -BeFalse
        @($run.Findings | ForEach-Object { $_.id }) | Should -Be @('warm-shell-skipped')
        $run.Failure | Should -BeNullOrEmpty
        $run.Complete | Should -BeFalse
        Should -Invoke Invoke-WarmShellSwap -Times 0 -Exactly
    }

    It 'ends the call with the failure shell-incompatible when require finds no shell, after the restore: nothing is swapped' {
        Mock Find-WarmShell { [pscustomobject]@{ Mode = $Mode; State = 'unavailable'; Reason = 'shell-incompatible'; Detail = 'no shell has the same zone'; Shell = $null; Findings = @() } }
        Mock Invoke-WarmShellSwap { throw 'must not be called' }
        $run = New-WarmRun
        (Invoke-VmWarmShell -Option (New-WarmOption -Mode 'require') -Run $run -Disk $script:OneDisk -OsDiskId $script:OsDisk) | Should -BeTrue
        $run.Failure.reason | Should -BeExactly 'shell-incompatible'
        $run.Failure.detail | Should -BeExactly 'no shell has the same zone'
        $run.Complete | Should -BeFalse
        $run.Shell | Should -BeNullOrEmpty
        Should -Invoke Invoke-WarmShellSwap -Times 0 -Exactly
    }

    It 'ends the call with the failure of a swap that failed (the module put the original disks back), and the VM of the call is not the shell' {
        Mock Find-WarmShell { [pscustomobject]@{ Mode = $Mode; State = 'found'; Reason = $null; Detail = $null; Shell = [pscustomobject]@{ Id = $script:ShellVm }; Findings = @() } }
        Mock Invoke-WarmShellSwap { [pscustomobject]@{ State = 'unavailable'; Reason = 'engine-error'; Detail = 'the swap failed at the start step and the original disks are attached again'; DataReadyAt = $null; Measurements = @(); Findings = @(& $script:Finding 'warm-shell-swap' 'info') } }
        $run = New-WarmRun
        (Invoke-VmWarmShell -Option (New-WarmOption -Mode 'prefer') -Run $run -Disk $script:OneDisk -OsDiskId $script:OsDisk) | Should -BeTrue
        $run.Failure.reason | Should -BeExactly 'engine-error'
        $run.Complete | Should -BeFalse
        $run.Shell | Should -BeNullOrEmpty
        $run.DataReadyAt | Should -BeNullOrEmpty
    }

    It 'puts the shell in restoredRefs as a vm, never in cleanupRefs, hands over the disk set only, carries the measurement, and writes no role key' {
        $group = '/subscriptions/00000000-0000-0000-0000-000000000003/resourceGroups/rg-forge-dt-test'
        $plan = [pscustomobject]@{ GroupId = $group; VmId = "$group/providers/Microsoft.Compute/virtualMachines/vm-0000-x"; NicId = "$group/providers/Microsoft.Network/networkInterfaces/nic-0000-x"; StagingId = "$group/providers/Microsoft.Storage/storageAccounts/stg0000x" }
        foreach ($pair in @(@('vm', $plan.VmId), @('network-interface', $plan.NicId), @('storage-account', $plan.StagingId), @('restored-disk-set', $plan.GroupId))) { [void](Add-RestoreCleanupRef -Context $script:Context -Kind $pair[0] -ResourceId $pair[1]) }
        $run = New-WarmRun
        $run.Complete = $true
        $run.Shell = [pscustomobject]@{ Id = $script:ShellVm }
        $run.Disk = @([pscustomobject]@{ id = $script:OsDisk })
        $run.RequestedAt = [datetime]::UtcNow.AddMinutes(-5)
        $run.JobStartedAt = [datetime]::UtcNow.AddMinutes(-4)
        $run.JobCompletedAt = [datetime]::UtcNow.AddMinutes(-2)
        $run.DataReadyAt = [datetime]::UtcNow
        $run.Measurement.Add([pscustomobject]@{ name = 'restore.warmshell.swap'; value = 42 })
        $point = [pscustomobject]@{ recoveryPoint = [pscustomobject]@{ id = '/x/recoveryPoints/1'; createdAt = '2026-11-03T14:09:19.4822901Z'; tier = 'snapshot'; consistency = 'crash' } }
        $pre = [pscustomobject]@{ Point = $point }
        $check = @([pscustomobject]@{ id = 'retention'; state = 'pass'; reason = $null })
        $result = New-VmResult -Run $run -Option (New-WarmOption -Mode 'prefer') -Pre $pre -Plan $plan -Check $check
        @($result.restoredRefs | Where-Object { $_.kind -ceq 'vm' })[0].resourceId | Should -BeExactly $script:ShellVm
        @($result.cleanupRefs | ForEach-Object { $_.kind }) | Should -Be @('restored-disk-set')
        @($result.cleanupRefs | Where-Object { $_.resourceId -ceq $script:ShellVm }).Count | Should -Be 0
        @($result.measurements | ForEach-Object { $_.name }) | Should -Be @('restore.warmshell.swap')
        (ConvertTo-Json -InputObject $result -Depth 10) | Should -Not -Match ('forge' + '-role')
    }
}

Describe 'the warm shell in the VM provider over the real Find-WarmShell of the landed module' {

    BeforeAll {
        function Invoke-WarmCall {
            param([Parameter(Mandatory)][pscustomobject]$World, [Parameter(Mandatory)][hashtable]$Warm)
            $option = Get-CoherenceVmOption -World $World -Override @{ warmShell = $Warm }
            Invoke-CoherenceVmProvider -ProviderPath $script:ProviderPath -Context $World.Context -Option $option
        }

        $script:ShellWrite = '/(deallocate|start)$'
    }

    It 'prefer with no pre-staged shell: the real module judges the restored OS disk and reads the machines of the twin group, finds none, and the attach path makes the VM' {
        $world = Start-VmWorld
        $call = Invoke-WarmCall -World $world -Warm @{ mode = 'prefer' }
        $call.Error | Should -BeNullOrEmpty -Because "$($call.Error)"
        $result = $call.Output[0]
        $result.PSObject.Properties['failure'] | Should -BeNullOrEmpty
        @($result.findings | Where-Object { $_.id -ceq 'warm-shell-skipped' }).Count | Should -Be 1
        @($result.restoredRefs | Where-Object { $_.kind -ceq 'vm' }).Count | Should -Be 1
        @($world.Az.Calls | Where-Object { $_.Method -ceq 'GET' -and $_.Path -match '/providers/Microsoft\.Compute/virtualMachines$' }).Count | Should -Be 1
        @($world.Az.Calls | Where-Object { $_.Method -ceq 'POST' -and $_.Path -match $script:ShellWrite }).Count | Should -Be 0
        @($world.Az.Calls | Where-Object { $_.Method -ceq 'PUT' -and $_.Path -match '/virtualMachines/' }).Count | Should -Be 1
    }

    It 'require with no pre-staged shell: the real module says shell-incompatible after the restore, nothing is swapped, and the call leaves nothing in the twin group' {
        $world = Start-VmWorld
        $call = Invoke-WarmCall -World $world -Warm @{ mode = 'require' }
        $call.Error | Should -BeNullOrEmpty -Because "$($call.Error)"
        $result = $call.Output[0]
        $result.failure.reason | Should -BeExactly 'shell-incompatible'
        $result.failure.detail | Should -Match 'no-candidate'
        @($world.Az.Calls | Where-Object { $_.Method -ceq 'POST' -and $_.Path -match $script:ShellWrite }).Count | Should -Be 0
        @($world.Az.Calls | Where-Object { $_.Method -ceq 'PUT' -and $_.Path -match '/(virtualMachines|networkInterfaces)/' }).Count | Should -Be 0
        @($world.Cloud.Resource.Keys | Where-Object { $_ -match '/microsoft\.(compute|network|storage)/' }).Count | Should -Be 0 -Because 'the staging account and the restored disks are removed by the finally of the call'
    }

    It 'a restored OS disk that a machine holds is refused by the real module with an ArgumentException for RestoredDisk before any write to a machine, and the call removes what it made' {
        $holder = '/subscriptions/00000000-0000-0000-0000-000000000003/resourceGroups/rg-forge-dt-test/providers/Microsoft.Compute/virtualMachines/vm-other'
        $world = Start-VmWorld -Setting @{ DiskManagedBy = $holder }
        $call = Invoke-WarmCall -World $world -Warm @{ mode = 'prefer' }
        $call.Error | Should -Not -BeNullOrEmpty
        $call.Error.Exception | Should -BeOfType ([System.ArgumentException])
        $call.Error.Exception.ParamName | Should -BeExactly 'RestoredDisk'
        $call.Error.Exception.Message | Should -Match 'held by a machine'
        @($world.Az.Calls | Where-Object { $_.Method -ceq 'POST' -and $_.Path -match $script:ShellWrite }).Count | Should -Be 0
        @($world.Az.Calls | Where-Object { $_.Method -ceq 'PUT' -and $_.Path -match '/(virtualMachines|networkInterfaces)/' }).Count | Should -Be 0
        @($world.Cloud.Deleted | Where-Object { $_ -match '/storageAccounts/' }).Count | Should -BeGreaterOrEqual 1
    }
}

Describe 'the role check of the VM provider asks for the two writes of the warm shell, and only when the warm shell is used' {

    BeforeAll {
        # The table of the provider as the role check reads it, and an operator who holds the actions of that table and nothing else, so that an action that the table lacks is not granted.
        function Get-VmTable {
            . ([scriptblock]::Create((Get-VmProviderText)))
            Get-VmRoleRequirement
        }

        function Get-HeldAction {
            param([switch]$WithShell)
            $table = Get-VmTable
            $held = @($table['vault']) + @($table['source']) + @($table['twin']) + @($table['twinVaultRole'])
            if ($WithShell) { $held += @($table['warmShell']) }
            , @($held)
        }

        $script:ShellWrite = @('Microsoft.Compute/virtualMachines/deallocate/action', 'Microsoft.Compute/virtualMachines/start/action')
    }

    It 'names the two writes of Invoke-WarmShellSwap beyond virtualMachines/write under warmShell, and in no other kind of the table' {
        $table = Get-VmTable
        @($table['warmShell']) | Should -Be $script:ShellWrite
        foreach ($kind in @('vault', 'source', 'twin', 'twinVaultRole', 'identityRole')) {
            foreach ($action in $script:ShellWrite) { @($table[$kind]) | Should -Not -Contain $action -Because "the kind $kind is held whether or not the warm shell is used" }
        }
        @($table['twin']) | Should -Contain 'Microsoft.Compute/virtualMachines/write'
    }

    It 'gives the role check <Expect> for the warm shell mode <Name> when the operator holds <Held>' -ForEach @(
        @{ Name = 'none'; Mode = $null; Shell = $false; Held = 'the actions of the table'; Expect = 'pass' }
        @{ Name = 'off'; Mode = 'off'; Shell = $false; Held = 'the actions of the table'; Expect = 'pass' }
        @{ Name = 'prefer'; Mode = 'prefer'; Shell = $false; Held = 'the actions of the table'; Expect = 'unavailable' }
        @{ Name = 'require'; Mode = 'require'; Shell = $false; Held = 'the actions of the table'; Expect = 'unavailable' }
        @{ Name = 'prefer'; Mode = 'prefer'; Shell = $true; Held = 'the actions of the table and the two of the warm shell'; Expect = 'pass' }
        @{ Name = 'require'; Mode = 'require'; Shell = $true; Held = 'the actions of the table and the two of the warm shell'; Expect = 'pass' }
    ) {
        $world = Start-VmWorld -Setting @{ Permission = (Get-HeldAction -WithShell:$Shell) }
        $override = @{ recoveryPoint = @{ id = (Get-CoherenceVmPointId -World $world -Name 'vm-source-01') } }
        if ($null -ne $Mode) { $override['warmShell'] = @{ mode = $Mode } }
        $run = Invoke-CoherenceVmProvider -ProviderPath $script:ProviderPath -Context $world.Context -Option (Get-CoherenceVmOption -World $world -Override $override) -Preflight
        $run.Error | Should -BeNullOrEmpty -Because "$($run.Error)"
        $role = @($run.Output[0].checks | Where-Object { $_.id -ceq 'role' })
        $role.Count | Should -Be 1
        $role[0].state | Should -BeExactly $Expect
        if ($Expect -ceq 'unavailable') { $role[0].reason | Should -BeExactly 'action-not-granted' }
        @($world.Az.Calls | Where-Object { $_.Method -cne 'GET' }).Count | Should -Be 0
    }
}

Describe 'the options that the wiring added to the VM provider have their defaults' {

    BeforeEach {
        . ([scriptblock]::Create((Get-VmProviderText)))
        $script:Context = New-RestoreTestContext -RunId $script:Run
        $script:VmA = '/subscriptions/00000000-0000-0000-0000-000000000003/resourceGroups/rg-source/providers/Microsoft.Compute/virtualMachines/vm-a'
        $script:VmB = '/subscriptions/00000000-0000-0000-0000-000000000003/resourceGroups/rg-source/providers/Microsoft.Compute/virtualMachines/vm-b'
        $script:VaultOfOptions = '/subscriptions/00000000-0000-0000-0000-000000000003/resourceGroups/rg-vault/providers/Microsoft.RecoveryServices/vaults/rsv-test-01'
    }

    It 'runs the waves under Threads, with no warm shell, no shared scope and the index 0, when none of them is given' {
        $option = Get-VmOption -Options @{ sourceVmId = $script:VmA; vaultId = $script:VaultOfOptions }
        $option.Scheduler | Should -BeExactly 'Threads'
        $option.WarmMode | Should -BeExactly 'off'
        $option.WarmVmId | Should -BeNullOrEmpty
        $option.WarmStop | Should -BeTrue
        $option.SharedScope | Should -BeFalse
        $option.Index | Should -Be 0
        $option.IsBatch | Should -BeFalse
        @($option.SourceVmIds).Count | Should -Be 0
    }

    It 'takes sourceVmIds of two ids for a batch under Threads, and of one id for the single flow' {
        $batch = Get-VmOption -Options @{ sourceVmIds = @($script:VmA, $script:VmB); vaultId = $script:VaultOfOptions }
        $batch.IsBatch | Should -BeTrue
        $batch.Scheduler | Should -BeExactly 'Threads'
        @($batch.SourceVmIds) | Should -Be @($script:VmA, $script:VmB)
        $single = Get-VmOption -Options @{ sourceVmIds = @($script:VmB); vaultId = $script:VaultOfOptions }
        $single.IsBatch | Should -BeFalse
        $single.SourceVmId | Should -BeExactly $script:VmB
    }

    It 'takes the words that are given: the scheduler InProcess, a warm shell of the mode require with its VM and its stop, and a shared scope' {
        $option = Get-VmOption -Options @{ sourceVmId = $script:VmA; vaultId = $script:VaultOfOptions; scheduler = 'InProcess'; sharedScope = $true; warmShell = @{ mode = 'require'; vmId = $script:VmB; stopBeforeSwap = $false } }
        $option.Scheduler | Should -BeExactly 'InProcess'
        $option.SharedScope | Should -BeTrue
        $option.WarmMode | Should -BeExactly 'require'
        $option.WarmVmId | Should -BeExactly $script:VmB
        $option.WarmStop | Should -BeFalse
    }

    It 'hands the scheduler of the options on to the waves, with the items, the block and the deadline of the batch: Threads by default, and InProcess when it is given (<Name>)' -ForEach @(
        @{ Name = 'none, so the default'; Given = $null; Expected = 'Threads' }
        @{ Name = 'Threads'; Given = 'Threads'; Expected = 'Threads' }
        @{ Name = 'InProcess'; Given = 'InProcess'; Expected = 'InProcess' }
    ) {
        $script:ExpectedScheduler = $Expected
        $options = @{ sourceVmIds = @($script:VmA, $script:VmB); vaultId = $script:VaultOfOptions }
        if ($null -ne $Given) { $options['scheduler'] = $Given }
        $script:HandedDeadline = [datetime]::UtcNow.AddHours(1)
        $script:BatchItemBlock = { param($Item) $Item }
        $script:Batch = @{ Item = @([pscustomobject]@{ Id = 'item-0000' }); Option = (Get-VmOption -Options $options); Deadline = $script:HandedDeadline; Waves = $null }
        Mock Invoke-RestoreWaves { [pscustomobject]@{ State = 'complete'; Items = @() } }
        Invoke-VmBatchWave
        Should -Invoke Invoke-RestoreWaves -Times 1 -Exactly -ParameterFilter { $Scheduler -ceq $script:ExpectedScheduler -and $DeadlineUtc -eq $script:HandedDeadline -and @($Items).Count -eq 1 -and $InvokeItem.ToString() -ceq $script:BatchItemBlock.ToString() }
        $script:Batch.Waves.State | Should -BeExactly 'complete'
    }
}
