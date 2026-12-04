#Requires -Version 7.4
#Requires -Modules Pester

# the bulk restore of the VM provider: sourceVmIds, the shared staging account and the single role grant of a batch, the context of each item, the merged
# result and the cleanup, the options that a batch refuses, and the block of one item. The cloud is the world of CoherenceVmWorld.ps1: the fake az of tests/azure-backup-restore/_common.ps1 behind the real
# Invoke-ScanAzRest, so the real doors, the real waves and the real provider script run. The scheduler of these tests is InProcess; the plumbing of Threads is tested with a block that holds
# nothing of its caller, and the real block is run under Threads with a stub for the script of an item (unverified: the real block against a service under Threads). Nothing reaches Azure.

[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSAvoidGlobalVars', '', Justification = 'The replies of the fake az run under the provider script, where only a global variable reaches the state of the test.')]
[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'The helpers of the test build objects and routes in memory.')]
param()

BeforeDiscovery {
    $script:BadIdsCase = @(
        @{ Name = 'a text and not a list'; Value = 'vm-a' }
        @{ Name = 'an object and not a list'; Value = @{ id = 'x' } }
        @{ Name = 'an empty list'; Value = @() }
        @{ Name = 'a list of numbers'; Value = @(1, 2) }
        @{ Name = 'a list with an id that is not a virtual machine'; Value = @('/subscriptions/00000000-0000-0000-0000-000000000003/resourceGroups/rg-source/providers/Microsoft.Compute/disks/d1', '/subscriptions/00000000-0000-0000-0000-000000000003/resourceGroups/rg-source/providers/Microsoft.Compute/virtualMachines/vm-a') }
        @{ Name = 'the same id twice (letter case ignored)'; Value = @('/subscriptions/00000000-0000-0000-0000-000000000003/resourceGroups/rg-source/providers/Microsoft.Compute/virtualMachines/vm-a', '/subscriptions/00000000-0000-0000-0000-000000000003/resourceGroups/rg-source/providers/Microsoft.Compute/virtualMachines/VM-A') }
    )
    $script:BadBatchCase = @(
        @{ Name = 'an index'; OptionName = 'index'; Value = 2 }
        @{ Name = 'a warm shell'; OptionName = 'warmShell'; Value = @{ mode = 'prefer' } }
        @{ Name = 'a point id'; OptionName = 'recoveryPoint'; Value = @{ id = '/subscriptions/00000000-0000-0000-0000-000000000003/resourceGroups/rg-vault/providers/Microsoft.RecoveryServices/vaults/rsv-test-01/backupFabrics/Azure/protectionContainers/c/protectedItems/i/recoveryPoints/1' } }
    )
    $script:BadWarmCase = @(
        @{ Name = 'a bare word'; Value = 'prefer' }
        @{ Name = 'an unknown member'; Value = @{ mode = 'prefer'; replace = $true } }
        @{ Name = 'a mode that is none of the three'; Value = @{ mode = 'always' } }
        @{ Name = 'a mode in another letter case'; Value = @{ mode = 'Prefer' } }
        @{ Name = 'a shell that is not a virtual machine id'; Value = @{ mode = 'prefer'; vmId = 'vm-shell' } }
        @{ Name = 'a stopBeforeSwap that is not a boolean'; Value = @{ mode = 'prefer'; stopBeforeSwap = 'yes' } }
    )
    $script:BadSwitchCase = @(
        @{ Name = 'a scheduler that is neither Threads nor InProcess'; OptionName = 'scheduler'; Value = 'Parallel' }
        @{ Name = 'a scheduler in another letter case'; OptionName = 'scheduler'; Value = 'threads' }
        @{ Name = 'a sharedScope that is not a boolean'; OptionName = 'sharedScope'; Value = 'true' }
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
    foreach ($name in @('ScanEngine.Common', 'ForgeRunTag', 'RestoreProvider', 'RestorePreflight', 'RestoreRole', 'AzureBackupRest', 'RestoreWaves', 'StageModule.Common')) {
        Import-Module (Join-Path $script:LibDir "$name.psm1") -ErrorAction Stop
    }
    & (Get-Module RestoreProvider) { $script:CleanupDeleteTiming = @{ PollSeconds = 0; DefaultBudgetSeconds = 60 } }
    $script:Run = 'dr-20261105-0a1b2c3d'
    $script:Name = @('vm-a', 'vm-b', 'vm-c', 'vm-d', 'vm-e', 'vm-f')
    $global:CoherenceSleeps = 0
    Mock Start-Sleep -MockWith {
        $global:CoherenceSleeps++
        if ($global:CoherenceSleeps -gt 5000) { throw 'The provider slept more than 5000 times in one scenario: a wait that does not end.' }
    }
    Mock Start-Sleep -ModuleName AzureBackupRest -MockWith {}
    Mock Start-Sleep -ModuleName RestoreRole -MockWith {}
    Mock Start-Sleep -ModuleName RestoreWaves -MockWith {}

    function Get-VmNameSet {
        param([int]$Index = 0)
        [pscustomobject]@{
            Vm      = New-RestoreResourceName -RunId $script:Run -Index $Index -Prefix 'vm' -Kind 'General'
            Nic     = New-RestoreResourceName -RunId $script:Run -Index $Index -Prefix 'nic'
            Staging = New-RestoreResourceName -RunId $script:Run -Index $Index -Prefix 'stg' -Kind 'StorageAccount'
        }
    }

    function Start-BatchWorld {
        param([hashtable]$Setting = @{}, [string[]]$VmName = $script:Name)
        $global:CoherenceSleeps = 0
        $dir = Join-Path $TestDrive ([guid]::NewGuid().ToString('n'))
        [void](New-Item -ItemType Directory -Path $dir)
        $world = New-CoherenceVmWorld -VmName $VmName -Setting $Setting -RunId $script:Run -ArtifactsDir $dir
        $world | Add-Member -NotePropertyName Dir -NotePropertyValue $dir -PassThru
    }

    function Get-BatchOption {
        param([Parameter(Mandatory)][pscustomobject]$World, [hashtable]$Extra = @{})
        $override = @{ sourceVmId = $null; sourceVmIds = @($World.Vm.Keys | ForEach-Object { $World.Vm[$_].Id }); scheduler = 'InProcess' }
        foreach ($key in $Extra.Keys) { $override[$key] = $Extra[$key] }
        Get-CoherenceVmOption -World $World -Override $override
    }

    function Invoke-Batch {
        param([Parameter(Mandatory)][pscustomobject]$World, [hashtable]$Extra = @{}, [switch]$Preflight)
        $arguments = @{ ProviderPath = $script:ProviderPath; Context = $World.Context; Option = (Get-BatchOption -World $World -Extra $Extra) }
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
}

AfterAll {
    Remove-CoherenceVmWorld
    Remove-Variable -Name CoherenceSleeps -Scope Global -ErrorAction SilentlyContinue
    & (Get-Module RestoreProvider) { Remove-Variable -Name CleanupDeleteTiming -Scope Script -ErrorAction SilentlyContinue }
    Restore-TestExitCodeState -State $script:ExitCodeBefore
    Exit-NoAzureGuard -Saved $script:NoAzure
    Remove-TestModuleSince -Before $script:ModuleNamesBefore -RepoRoot $script:RepoRoot
}

Describe 'the options of a batch' {

    It 'refuses sourceVmIds as <Name> with an ArgumentException that names the option, before any call' -ForEach $script:BadIdsCase {
        $world = Start-BatchWorld
        $call = Invoke-Batch -World $world -Extra @{ sourceVmIds = $Value } -Preflight
        $call.Error | Should -Not -BeNullOrEmpty
        $call.Error.Exception | Should -BeOfType ([System.ArgumentException])
        $call.Error.Exception.Message | Should -Match "'sourceVmIds'"
        $world.Az.Calls.Count | Should -Be 0
    }

    It 'refuses 101 ids, and takes 100' {
        $world = Start-BatchWorld
        $make = { param($Count) @(1..$Count | ForEach-Object { '/subscriptions/00000000-0000-0000-0000-000000000003/resourceGroups/rg-source/providers/Microsoft.Compute/virtualMachines/vm-{0:D3}' -f $_ }) }
        $many = Invoke-Batch -World $world -Extra @{ sourceVmIds = (& $make 101) } -Preflight
        $many.Error.Exception | Should -BeOfType ([System.ArgumentException])
        $many.Error.Exception.Message | Should -Match "'sourceVmIds'"
        $world.Az.Calls.Count | Should -Be 0
        $limit = Get-BatchOption -World $world -Extra @{ sourceVmIds = (& $make 100) }
        $limit['sourceVmIds'].Count | Should -Be 100
    }

    It 'refuses sourceVmId and sourceVmIds together, and names sourceVmIds' {
        $world = Start-BatchWorld
        $call = Invoke-Batch -World $world -Extra @{ sourceVmId = $world.Vm['vm-a'].Id } -Preflight
        $call.Error.Exception | Should -BeOfType ([System.ArgumentException])
        $call.Error.Exception.Message | Should -Match "'sourceVmIds'"
        $world.Az.Calls.Count | Should -Be 0
    }

    It 'refuses <Name> for a batch with an ArgumentException that names the option' -ForEach $script:BadBatchCase {
        $world = Start-BatchWorld
        $call = Invoke-Batch -World $world -Extra @{ $OptionName = $Value } -Preflight
        $call.Error.Exception | Should -BeOfType ([System.ArgumentException])
        $call.Error.Exception.Message | Should -Match "'$OptionName'"
        $world.Az.Calls.Count | Should -Be 0
    }

    It 'refuses a point that the context names for a batch' {
        $world = Start-BatchWorld
        $world.Context.Restore.RecoveryPoint = [pscustomobject]@{ id = (Get-CoherenceVmPointId -World $world -Name 'vm-a') }
        $call = Invoke-Batch -World $world -Preflight
        $call.Error.Exception | Should -BeOfType ([System.ArgumentException])
        $call.Error.Exception.Message | Should -Match "'recoveryPoint'"
    }

    It 'refuses the warm shell as <Name>, and names the option' -ForEach $script:BadWarmCase {
        $world = Start-BatchWorld -VmName @('vm-a')
        $option = Get-CoherenceVmOption -World $world -Override @{ warmShell = $Value }
        $call = Invoke-CoherenceVmProvider -ProviderPath $script:ProviderPath -Context $world.Context -Option $option -Preflight
        $call.Error.Exception | Should -BeOfType ([System.ArgumentException])
        $call.Error.Exception.Message | Should -Match "'warmShell'"
        $world.Az.Calls.Count | Should -Be 0
    }

    It 'refuses a warm shell for vmCreation backup-service: the Backup service makes that VM' {
        $world = Start-BatchWorld -VmName @('vm-a')
        $option = Get-CoherenceVmOption -World $world -Override @{ vmCreation = 'backup-service'; warmShell = @{ mode = 'prefer' } }
        $call = Invoke-CoherenceVmProvider -ProviderPath $script:ProviderPath -Context $world.Context -Option $option -Preflight
        $call.Error.Exception.Message | Should -Match "'warmShell'"
    }

    It 'refuses <Name> and names the option' -ForEach $script:BadSwitchCase {
        $world = Start-BatchWorld -VmName @('vm-a')
        $set = Get-CoherenceVmOption -World $world -Override @{ $OptionName = $Value }
        $call = Invoke-CoherenceVmProvider -ProviderPath $script:ProviderPath -Context $world.Context -Option $set -Preflight
        $call.Error.Exception | Should -BeOfType ([System.ArgumentException])
        $call.Error.Exception.Message | Should -Match "'$OptionName'"
    }

    It 'takes one id of sourceVmIds for the single flow as built: the names of index 0, no report of waves' {
        $world = Start-BatchWorld -VmName @('vm-a')
        $option = Get-CoherenceVmOption -World $world -Override @{ sourceVmId = $null; sourceVmIds = @($world.Vm['vm-a'].Id); scheduler = 'InProcess' }
        $call = Invoke-CoherenceVmProvider -ProviderPath $script:ProviderPath -Context $world.Context -Option $option
        $call.Error | Should -BeNullOrEmpty -Because "$($call.Error)"
        $call.Output[0].PSObject.Properties['failure'] | Should -BeNullOrEmpty
        $names = Get-VmNameSet -Index 0
        @($call.Output[0].restoredRefs | Where-Object { $_.kind -ceq 'vm' })[0].resourceId | Should -BeExactly "$($world.Cloud.Id.Group)/providers/Microsoft.Compute/virtualMachines/$($names.Vm)"
        Test-Path -LiteralPath (Join-Path $world.Dir 'restore-waves.json') | Should -BeFalse
    }
}

Describe 'a batch of six VMs, run InProcess against the fake' {

    It 'restores six VMs: six jobs of six different ids, the names of the indexes, one staging account made once and removed once, the refs of the six VMs handed over' {
        $world = Start-BatchWorld
        $call = Invoke-Batch -World $world
        $call.Error | Should -BeNullOrEmpty -Because "$($call.Error)"
        $result = $call.Output[0]
        $result.PSObject.Properties['failure'] | Should -BeNullOrEmpty
        $group = $world.Cloud.Id.Group
        $world.Cloud.Job.Count | Should -Be 6
        @($world.Cloud.Job | ForEach-Object { $_.Name } | Sort-Object -Unique).Count | Should -Be 6
        @($world.Cloud.Post).Count | Should -Be 6
        @($world.Cloud.Post | ForEach-Object { $_.Path } | Sort-Object -Unique).Count | Should -Be 6
        $vmRef = @($result.restoredRefs | Where-Object { $_.kind -ceq 'vm' } | ForEach-Object { ($_.resourceId -split '/')[-1] } | Sort-Object)
        $vmRef | Should -Be @(0..5 | ForEach-Object { (Get-VmNameSet -Index $_).Vm } | Sort-Object)
        $staging = "$group/providers/Microsoft.Storage/storageAccounts/$((Get-VmNameSet -Index 0).Staging)"
        @($world.Az.Calls | Where-Object { $_.Method -ceq 'PUT' -and $_.Path -match '/storageAccounts/' } | ForEach-Object { $_.Path }) | Should -Be @($staging)
        @($world.Cloud.Deleted | Where-Object { $_ -match '/storageAccounts/' }) | Should -Be @($staging)
        foreach ($kind in 'vm', 'network-interface', 'restored-disk-set') { @($result.cleanupRefs | Where-Object { $_.kind -ceq $kind }).Count | Should -Be 6 }
        @($result.cleanupRefs | Where-Object { $_.kind -ceq 'storage-account' }).Count | Should -Be 0
        @($world.Cloud.Resource.Keys | Where-Object { $_ -match '/storageaccounts/' }).Count | Should -Be 0
        @($world.Cloud.Resource.Keys | Where-Object { $_ -match '/virtualmachines/' }).Count | Should -Be 6
    }

    It 'gives the batch one start, the oldest point, the earliest job start and the latest job end, and names the report of the waves' {
        $world = Start-BatchWorld
        $call = Invoke-Batch -World $world
        $result = $call.Output[0]
        $result.recoveryPoint | Should -Not -BeNullOrEmpty
        $jobStart = ($world.Cloud.Job | ForEach-Object { $_.Start.ToUniversalTime().Ticks } | Measure-Object -Minimum).Minimum
        $jobEnd = ($world.Cloud.Job | ForEach-Object { $_.End.ToUniversalTime().Ticks } | Measure-Object -Maximum).Maximum
        ([datetime]::Parse($result.jobStartedAt, [cultureinfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::RoundtripKind)).ToUniversalTime().Ticks | Should -Be $jobStart
        ([datetime]::Parse($result.jobCompletedAt, [cultureinfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::RoundtripKind)).ToUniversalTime().Ticks | Should -Be $jobEnd
        [datetime]$result.requestedAt | Should -BeLessThan ([datetime]$result.jobStartedAt)
        $result.dataReadyAt | Should -Not -BeNullOrEmpty
        $report = @(Get-FindingOf -Result $result | Where-Object { $_.id -ceq 'restore-batch-report' })
        $report.Count | Should -Be 1
        $report[0].severity | Should -BeExactly 'info'
        $report[0].title | Should -Match 'restore-waves\.json'
        $document = Get-Content -LiteralPath (Join-Path $world.Dir 'restore-waves.json') -Raw | ConvertFrom-Json
        @($document.items).Count | Should -Be 6
        $result.preflight.checks | Where-Object { $_.state -ceq 'unavailable' } | Should -BeNullOrEmpty
    }

    It 'takes the oldest of the points that the VMs chose as the point of the batch' {
        $now = [datetime]::UtcNow
        $row = { param($Name, $Time) @{ Name = $Name; Time = (Get-CoherenceIso -Value $Time); Tier = @(@{ type = 'InstantRP'; status = 'Valid' }) } }
        $list = @{ 'vm-a' = @(& $row '700' $now.AddDays(-1)); 'vm-b' = @(& $row '500' $now.AddDays(-3)); 'vm-c' = @(& $row '600' $now.AddDays(-2)) }
        $world = Start-BatchWorld -VmName @('vm-a', 'vm-b', 'vm-c') -Setting @{ PointList = $list }
        $call = Invoke-Batch -World $world
        $call.Error | Should -BeNullOrEmpty -Because "$($call.Error)"
        $call.Output[0].recoveryPoint.id | Should -BeExactly (Get-CoherenceVmPointId -World $world -Name 'vm-b' -Point '500')
    }

    It 'merges the pre-flight of every VM and writes nothing in a pre-flight of the batch' {
        $world = Start-BatchWorld
        $call = Invoke-Batch -World $world -Preflight
        $call.Error | Should -BeNullOrEmpty -Because "$($call.Error)"
        @($call.Output[0].checks | Where-Object { $_.state -ceq 'unavailable' }).Count | Should -Be 0
        @($call.Output[0].checks | ForEach-Object { $_.id }) | Should -Contain 'retention'
        (Get-WriteCall -World $world).Count | Should -Be 0
    }

    It 'takes a check for unavailable when it is unavailable for any VM, with its reason, and makes nothing: no staging account, no restore request' {
        $world = Start-BatchWorld -Setting @{ PointList = @{ 'vm-c' = @() } }
        $call = Invoke-Batch -World $world
        $call.Error | Should -BeNullOrEmpty -Because "$($call.Error)"
        $result = $call.Output[0]
        $check = @($result.preflight.checks | Where-Object { $_.id -ceq 'retention' })[0]
        $check.state | Should -BeExactly 'unavailable'
        $check.reason | Should -BeExactly 'no-recovery-point'
        $result.recoveryPoint | Should -BeNullOrEmpty
        (Get-WriteCall -World $world).Count | Should -Be 0
        Test-Path -LiteralPath (Join-Path $world.Dir 'restore-waves.json') | Should -BeFalse
    }

    It 'is a success with a finding for the VM that failed, never its id, and the report says partial; the failed VM leaves nothing behind' {
        $world = Start-BatchWorld -Setting @{ JobStatusByVm = @{ 'vm-c' = 'Failed' } }
        $call = Invoke-Batch -World $world
        $call.Error | Should -BeNullOrEmpty -Because "$($call.Error)"
        $result = $call.Output[0]
        $result.PSObject.Properties['failure'] | Should -BeNullOrEmpty
        $failed = @(Get-FindingOf -Result $result | Where-Object { $_.id -ceq 'restore-item-failed' })
        $failed.Count | Should -Be 1
        $failed[0].severity | Should -BeExactly 'medium'
        $failed[0].title | Should -Match 'Item 2 '
        $failed[0].title | Should -Match 'engine-error'
        $failed[0].title | Should -Not -Match 'vm-c'
        @($result.restoredRefs | Where-Object { $_.kind -ceq 'vm' }).Count | Should -Be 5
        (Get-Content -LiteralPath (Join-Path $world.Dir 'restore-waves.json') -Raw | ConvertFrom-Json).state | Should -BeExactly 'partial'
        @($world.Cloud.Resource.Keys | Where-Object { $_ -match (Get-VmNameSet -Index 2).Vm.ToLowerInvariant() }).Count | Should -Be 0
    }

    It 'is a failure when no VM completed, with the reason that the VMs share, and removes everything including the staging account' {
        $status = @{}
        foreach ($name in $script:Name) { $status[$name] = 'Failed' }
        $world = Start-BatchWorld -Setting @{ JobStatusByVm = $status }
        $call = Invoke-Batch -World $world
        $call.Error | Should -BeNullOrEmpty -Because "$($call.Error)"
        $result = $call.Output[0]
        $result.failure.reason | Should -BeExactly 'engine-error'
        $result.recoveryPoint | Should -BeNullOrEmpty
        @(Get-FindingOf -Result $result | Where-Object { $_.id -ceq 'restore-item-failed' }).Count | Should -Be 6
        @($world.Cloud.Resource.Keys | Where-Object { $_ -match '/storageaccounts/|/virtualmachines/|/networkinterfaces/' }).Count | Should -Be 0
        $staging = "$($world.Cloud.Id.Group)/providers/Microsoft.Storage/storageAccounts/$((Get-VmNameSet -Index 0).Staging)"
        @($world.Cloud.Deleted | Where-Object { $_ -ceq $staging }).Count | Should -BeGreaterOrEqual 1
    }

    It 'sends one restore request per VM when a poll of a job is throttled: the typed throttle never leaves a call after the request was sent, so the waves never retry an accepted request' {
        $world = Start-BatchWorld -Setting @{ PollThrottle = @{ 'vm-b' = 2; 'vm-d' = 1 } }
        $call = Invoke-Batch -World $world
        $call.Error | Should -BeNullOrEmpty -Because "$($call.Error)"
        $result = $call.Output[0]
        $result.PSObject.Properties['failure'] | Should -BeNullOrEmpty
        $world.Cloud.PollThrottled['vm-b'] | Should -Be 2
        $world.Cloud.PollThrottled['vm-d'] | Should -Be 1
        @($world.Az.Calls | Where-Object { $_.Method -ceq 'POST' -and $_.Path -match '/recoveryPoints/[^/]+/restore$' }).Count | Should -Be 6
        @($world.Cloud.Post).Count | Should -Be 6
        @($result.restoredRefs | Where-Object { $_.kind -ceq 'vm' }).Count | Should -Be 6
        $document = Get-Content -LiteralPath (Join-Path $world.Dir 'restore-waves.json') -Raw | ConvertFrom-Json
        @($document.waits).Count | Should -Be 0
    }

    It 'retries a VM whose restore request was throttled after the back-off of the waves, and records the wait' {
        $world = Start-BatchWorld -Setting @{ Throttle = @{ 'vm-b' = 1 } }
        $call = Invoke-Batch -World $world
        $call.Error | Should -BeNullOrEmpty -Because "$($call.Error)"
        $result = $call.Output[0]
        $result.PSObject.Properties['failure'] | Should -BeNullOrEmpty
        @($result.restoredRefs | Where-Object { $_.kind -ceq 'vm' }).Count | Should -Be 6
        $world.Cloud.Throttled['vm-b'] | Should -Be 1
        $document = Get-Content -LiteralPath (Join-Path $world.Dir 'restore-waves.json') -Raw | ConvertFrom-Json
        $wait = @($document.waits)
        $wait.Count | Should -Be 1
        $wait[0].itemId | Should -BeExactly 'item-0001'
        $wait[0].attempt | Should -Be 1
        $wait[0].waitSeconds | Should -Be 30
    }

    It 'gives the same refs and the same names in two batches of the same run, on the same inputs' {
        $first = Invoke-Batch -World (Start-BatchWorld)
        $second = Invoke-Batch -World (Start-BatchWorld)
        $shape = { param($Result) @($Result.restoredRefs | ForEach-Object { '{0}|{1}' -f $_.kind, ($_.resourceId -split '/')[-1] }) + @($Result.cleanupRefs | ForEach-Object { '{0}|{1}' -f $_.kind, ($_.resourceId -split '/')[-1] }) }
        (& $shape $first.Output[0]) | Should -Be (& $shape $second.Output[0])
        $first.Output[0].recoveryPoint.id | Should -BeExactly $second.Output[0].recoveryPoint.id
    }

    It 'refuses a context that already holds the disk-set ref of a batch: customer-config, and nothing is written' {
        $world = Start-BatchWorld
        [void](Add-RestoreCleanupRef -Context $world.Context -Kind 'restored-disk-set' -ResourceId $world.Cloud.Id.Group)
        $call = Invoke-Batch -World $world
        $call.Error | Should -BeNullOrEmpty -Because "$($call.Error)"
        $call.Output[0].failure.reason | Should -BeExactly 'customer-config'
        (Get-WriteCall -World $world).Count | Should -Be 0
    }

    It 'grants the role of the vault identity once for the whole batch and revokes it once' {
        $world = Start-BatchWorld -Setting @{ VaultIdentity = $true }
        $call = Invoke-Batch -World $world -Extra @{ stagingProfile = 'closed'; restoreIdentity = 'auto' }
        $call.Error | Should -BeNullOrEmpty -Because "$($call.Error)"
        $call.Output[0].PSObject.Properties['failure'] | Should -BeNullOrEmpty
        @($world.Az.Calls | Where-Object { $_.Method -ceq 'PUT' -and $_.Path -match '/roleAssignments/' }).Count | Should -Be 1
        @($world.Az.Calls | Where-Object { $_.Method -ceq 'DELETE' -and $_.Path -match '/roleAssignments/' }).Count | Should -Be 1
    }
}

Describe 'the finally of a batch that restores no VM: it removes what its attempts made and never what an earlier call of the run made' {

    BeforeAll {
        # The second call of one run: a fresh context of the same run and the same artifacts folder, so that the leases of the first call are there, over the world of the first call.
        function New-SecondCall {
            param([Parameter(Mandatory)][pscustomobject]$World)
            $context = New-RestoreTestContext -RunId $script:Run -SubscriptionId $World.Cloud.Id.Sub -TwinRg 'rg-forge-dt-test' -Region 'westus' -ArtifactsDir $World.Dir
            [pscustomobject]@{ Context = $context; Az = $World.Az; Cloud = $World.Cloud; Vm = $World.Vm; Dir = $World.Dir }
        }

        # The ids that the VM at a place of sourceVmIds gets in the twin group: the machine, the interface and the staging account of its name set.
        function Get-PlannedTwinId {
            param([Parameter(Mandatory)][pscustomobject]$World, [Parameter(Mandatory)][int]$Index)
            $name = Get-VmNameSet -Index $Index
            $group = $World.Cloud.Id.Group
            [pscustomobject]@{ Vm = "$group/providers/Microsoft.Compute/virtualMachines/$($name.Vm)"; Nic = "$group/providers/Microsoft.Network/networkInterfaces/$($name.Nic)"; Staging = "$group/providers/Microsoft.Storage/storageAccounts/$($name.Staging)" }
        }

        # The disks that the first call restored are gone, so that a VM of the second call that adopts its machine finds nothing to hand over and fails.
        function Remove-RestoredDisk {
            param([Parameter(Mandatory)][pscustomobject]$World)
            foreach ($key in @($World.Cloud.Resource.Keys | Where-Object { $_ -match '/microsoft\.compute/disks/' })) { Unregister-CoherenceResource -Path ([string]$World.Cloud.Resource[$key].id) }
        }

        function Get-RefText {
            param([Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Ref)
            $text = @($Ref | ForEach-Object { '{0}|{1}' -f $_.kind, $_.resourceId } | Sort-Object)
            $text -join "`n"
        }
    }

    AfterEach {
        Remove-Variable -Name BatchCleanupCall -Scope Global -ErrorAction SilentlyContinue
    }

    It 'removes nothing that the first call made when no VM of the second call restores: the machines and the interfaces stay, the staging account of the batch is removed, and the adopted refs are handed over' {
        $world = Start-BatchWorld -VmName @('vm-a', 'vm-b')
        $first = Invoke-Batch -World $world
        $first.Error | Should -BeNullOrEmpty -Because "$($first.Error)"
        $first.Output[0].PSObject.Properties['failure'] | Should -BeNullOrEmpty
        Remove-RestoredDisk -World $world
        $deletedBefore = $world.Cloud.Deleted.Count
        $second = New-SecondCall -World $world
        $call = Invoke-Batch -World $second
        $call.Error | Should -BeNullOrEmpty -Because "$($call.Error)"
        $result = $call.Output[0]
        $result.failure.reason | Should -BeExactly 'engine-error'
        $result.recoveryPoint | Should -BeNullOrEmpty
        $planned = @(0..1 | ForEach-Object { Get-PlannedTwinId -World $world -Index $_ })
        foreach ($id in @(@($planned.Vm) + @($planned.Nic))) { $world.Cloud.Resource.ContainsKey($id.ToLowerInvariant()) | Should -BeTrue -Because "a batch that failed removed $id, which the first call made" }
        $removed = @($world.Cloud.Deleted | Select-Object -Skip $deletedBefore)
        @($removed | Where-Object { $_ -match '/virtualMachines/|/networkInterfaces/' }).Count | Should -Be 0 -Because ($removed -join '; ')
        @($removed | Where-Object { $_ -ceq $planned[0].Staging }).Count | Should -Be 1
        $expected = @(foreach ($id in $planned) { [pscustomobject]@{ kind = 'vm'; resourceId = $id.Vm }; [pscustomobject]@{ kind = 'network-interface'; resourceId = $id.Nic }; [pscustomobject]@{ kind = 'restored-disk-set'; resourceId = $world.Cloud.Id.Group } })
        (Get-RefText -Ref @($result.cleanupRefs)) | Should -BeExactly (Get-RefText -Ref $expected)
    }

    It 'hands the executor the staging account and what the VM that failed made and nothing that the two adopted VMs made: an adopted VM and a VM that fails in one batch, and the one disk-set ref of the group is the ref of the VM that made it' {
        $world = Start-BatchWorld -VmName @('vm-a', 'vm-b', 'vm-c') -Setting @{ JobStatusByVm = @{ 'vm-c' = 'Failed' } }
        $first = Invoke-Batch -World $world -Extra @{ sourceVmIds = @($world.Vm['vm-a'].Id, $world.Vm['vm-b'].Id) }
        $first.Error | Should -BeNullOrEmpty -Because "$($first.Error)"
        $first.Output[0].PSObject.Properties['failure'] | Should -BeNullOrEmpty
        Remove-RestoredDisk -World $world
        $global:BatchCleanupCall = [System.Collections.Generic.List[object]]::new()
        Mock Invoke-RestoreCleanup -MockWith {
            $global:BatchCleanupCall.Add([pscustomobject]@{ Ref = @($CleanupRefs | ForEach-Object { [pscustomobject]@{ kind = [string]$_.kind; resourceId = [string]$_.resourceId } }); Context = $Context })
            [pscustomobject]@{ removed = @(); failed = @(); skipped = @(); wouldRemove = @() }
        }
        $second = New-SecondCall -World $world
        $call = Invoke-Batch -World $second -Extra @{ sourceVmIds = @($world.Vm['vm-a'].Id, $world.Vm['vm-b'].Id, $world.Vm['vm-c'].Id) }
        $call.Error | Should -BeNullOrEmpty -Because "$($call.Error)"
        $result = $call.Output[0]
        $result.failure.reason | Should -BeExactly 'engine-error'
        @(Get-FindingOf -Result $result | Where-Object { $_.id -ceq 'restore-item-failed' }).Count | Should -Be 3
        $planned = @(0..2 | ForEach-Object { Get-PlannedTwinId -World $world -Index $_ })
        $batch = @($global:BatchCleanupCall | Where-Object { [object]::ReferenceEquals($_.Context, $second.Context) })
        $batch.Count | Should -Be 1 -Because 'the finally of the batch asks the executor once, with the context of the batch'
        $expected = @(
            [pscustomobject]@{ kind = 'vm'; resourceId = $planned[2].Vm }
            [pscustomobject]@{ kind = 'network-interface'; resourceId = $planned[2].Nic }
            [pscustomobject]@{ kind = 'restored-disk-set'; resourceId = $world.Cloud.Id.Group }
            [pscustomobject]@{ kind = 'storage-account'; resourceId = $planned[0].Staging }
        )
        (Get-RefText -Ref @($batch[0].Ref)) | Should -BeExactly (Get-RefText -Ref $expected)
        $adopted = @(foreach ($id in $planned[0..1]) { [pscustomobject]@{ kind = 'vm'; resourceId = $id.Vm }; [pscustomobject]@{ kind = 'network-interface'; resourceId = $id.Nic }; [pscustomobject]@{ kind = 'restored-disk-set'; resourceId = $world.Cloud.Id.Group } })
        (Get-RefText -Ref @($result.cleanupRefs)) | Should -BeExactly (Get-RefText -Ref $adopted) -Because 'the refs of the adopted VMs are handed over for the cleanup of the end of the drill'
    }

    It 'removes only the staging account when an adopted VM completes and another VM fails: the batch ended normally, so no ref of an attempt is removed by its finally' {
        $world = Start-BatchWorld -VmName @('vm-a', 'vm-b', 'vm-c') -Setting @{ JobStatusByVm = @{ 'vm-c' = 'Failed' } }
        $first = Invoke-Batch -World $world -Extra @{ sourceVmIds = @($world.Vm['vm-a'].Id, $world.Vm['vm-b'].Id) }
        $first.Error | Should -BeNullOrEmpty -Because "$($first.Error)"
        $global:BatchCleanupCall = [System.Collections.Generic.List[object]]::new()
        Mock Invoke-RestoreCleanup -MockWith {
            $global:BatchCleanupCall.Add([pscustomobject]@{ Ref = @($CleanupRefs | ForEach-Object { [pscustomobject]@{ kind = [string]$_.kind; resourceId = [string]$_.resourceId } }); Context = $Context })
            [pscustomobject]@{ removed = @(); failed = @(); skipped = @(); wouldRemove = @() }
        }
        $second = New-SecondCall -World $world
        $call = Invoke-Batch -World $second -Extra @{ sourceVmIds = @($world.Vm['vm-a'].Id, $world.Vm['vm-b'].Id, $world.Vm['vm-c'].Id) }
        $call.Error | Should -BeNullOrEmpty -Because "$($call.Error)"
        $result = $call.Output[0]
        $result.PSObject.Properties['failure'] | Should -BeNullOrEmpty
        @(Get-FindingOf -Result $result | Where-Object { $_.id -ceq 'restore-item-failed' }).Count | Should -Be 1
        $planned = @(0..2 | ForEach-Object { Get-PlannedTwinId -World $world -Index $_ })
        $batch = @($global:BatchCleanupCall | Where-Object { [object]::ReferenceEquals($_.Context, $second.Context) })
        $batch.Count | Should -Be 1
        (Get-RefText -Ref @($batch[0].Ref)) | Should -BeExactly (Get-RefText -Ref @([pscustomobject]@{ kind = 'storage-account'; resourceId = $planned[0].Staging }))
    }

    It 'leaves the restore state of the context of a call that is run alone as it was: only a VM of a batch tells the batch what it adopted' {
        $world = Start-BatchWorld -VmName @('vm-a')
        $call = Invoke-CoherenceVmProvider -ProviderPath $script:ProviderPath -Context $world.Context -Option (Get-CoherenceVmOption -World $world)
        $call.Error | Should -BeNullOrEmpty -Because "$($call.Error)"
        $call.Output[0].PSObject.Properties['failure'] | Should -BeNullOrEmpty
        @($world.Context.Restore.PSObject.Properties.Name) | Should -Not -Contain 'AdoptedResourceIds'
    }

    It 'removes what a VM made after it resumed the job of an earlier request and never the disk set of that job: the call adopts the disk set, makes the interface and the machine, and fails, and the batch removes the two it made, not the one it adopted' {
        $world = Start-BatchWorld -VmName @('vm-a', 'vm-b') -Setting @{ VmState = 'Failed'; JobStatusByVm = @{ 'vm-b' = 'Failed' } }
        $planned = @(0..1 | ForEach-Object { Get-PlannedTwinId -World $world -Index $_ })
        # An earlier call of the run sent the request of vm-a and ended before its machine was made: the job is complete, the lease says accepted, and nothing but the disks of the job is there.
        Start-CoherenceRestore -Call ([pscustomobject]@{ Body = @{ properties = @{ recoveryType = 'RestoreDisks' } } }) -VmName 'vm-a'
        [void](Set-RestoreLease -Context $world.Context -Provider 'azure-backup-vm' -Key $planned[0].Vm -State 'accepted' -RequestedAt ([datetime]::UtcNow.AddSeconds(-5)) -VaultId $world.Cloud.Id.Vault -JobId 'job-restore-vm-a')
        $global:BatchCleanupCall = [System.Collections.Generic.List[object]]::new()
        Mock Invoke-RestoreCleanup -MockWith {
            $global:BatchCleanupCall.Add([pscustomobject]@{ Ref = @($CleanupRefs | ForEach-Object { [pscustomobject]@{ kind = [string]$_.kind; resourceId = [string]$_.resourceId } }); Context = $Context })
            [pscustomobject]@{ removed = @(); failed = @(); skipped = @(); wouldRemove = @() }
        }
        $call = Invoke-Batch -World $world
        $call.Error | Should -BeNullOrEmpty -Because "$($call.Error)"
        $result = $call.Output[0]
        $result.failure.reason | Should -BeExactly 'engine-error'
        @(Get-FindingOf -Result $result | Where-Object { $_.id -ceq 'restore-item-failed' }).Count | Should -Be 2
        $madeCall = @($world.Az.Calls | Where-Object { $_.Method -ceq 'PUT' -and $_.Path -match '/(virtualMachines|networkInterfaces)/' } | ForEach-Object { $_.Path })
        @($madeCall | Where-Object { $_ -ceq $planned[0].Vm }).Count | Should -Be 1 -Because 'the VM that resumed the job made its machine'
        @($madeCall | Where-Object { $_ -ceq $planned[0].Nic }).Count | Should -Be 1 -Because 'the VM that resumed the job made its interface'
        $batch = @($global:BatchCleanupCall | Where-Object { [object]::ReferenceEquals($_.Context, $world.Context) })
        $batch.Count | Should -Be 1 -Because 'the finally of the batch asks the executor once, with the context of the batch'
        $expected = @(
            [pscustomobject]@{ kind = 'vm'; resourceId = $planned[0].Vm }
            [pscustomobject]@{ kind = 'network-interface'; resourceId = $planned[0].Nic }
            [pscustomobject]@{ kind = 'vm'; resourceId = $planned[1].Vm }
            [pscustomobject]@{ kind = 'network-interface'; resourceId = $planned[1].Nic }
            [pscustomobject]@{ kind = 'restored-disk-set'; resourceId = $world.Cloud.Id.Group }
            [pscustomobject]@{ kind = 'storage-account'; resourceId = $planned[0].Staging }
        )
        (Get-RefText -Ref @($batch[0].Ref)) | Should -BeExactly (Get-RefText -Ref $expected) -Because 'the machine and the interface that the resumed VM made are removed, the disk set that it adopted is not asked of the executor by it, and the one ref of the disk set is the ref of the VM that sent a request'
    }
}

Describe 'the custom role of the vault identity in a batch: read once more right before the first write' {

    BeforeAll {
        function Get-BatchRoleRead {
            param([Parameter(Mandatory)][pscustomobject]$World)
            , @($World.Az.Calls | Where-Object { $_.Method -ceq 'GET' -and $_.Path -match '/providers/Microsoft\.Authorization/roleDefinitions$' })
        }

        function New-BatchRoleDefinition {
            param([Parameter(Mandatory)][pscustomobject]$World, [Parameter(Mandatory)][string[]]$Action, [string]$Id = '')
            $given = $(if ($Id.Length -gt 0) { $Id } else { $World.Cloud.Id.RoleId })
            @{ id = $given; name = ($given.Split('/'))[-1]; properties = @{ roleName = $World.Cloud.Id.RoleName; permissions = @(@{ actions = @($Action); dataActions = @(); notActions = @(); notDataActions = @() }) } }
        }
    }

    It 'reads the role definition in the pre-flight of every VM and once more before the first write, and assigns the role once' {
        $world = Start-BatchWorld -Setting @{ VaultIdentity = $true }
        $call = Invoke-Batch -World $world -Extra @{ stagingProfile = 'closed'; restoreIdentity = 'auto' }
        $call.Error | Should -BeNullOrEmpty -Because "$($call.Error)"
        $call.Output[0].PSObject.Properties['failure'] | Should -BeNullOrEmpty
        $firstWrite = @($world.Az.Calls | Where-Object { $_.Method -cne 'GET' })[0]
        $before = @((Get-BatchRoleRead -World $world) | Where-Object { $_.Index -lt $firstWrite.Index })
        $before.Count | Should -Be ($script:Name.Count + 1) -Because 'each pre-flight judges the role, and the batch reads it once more right before its first write'
        @($world.Az.Calls | Where-Object { $_.Method -ceq 'PUT' -and $_.Path -match '/roleAssignments/' }).Count | Should -Be 1
    }

    It 'ends as unavailable(role) with nothing created, recorded or assigned when the definition that is read right before the first write is not acceptable any more' {
        $world = Start-BatchWorld -Setting @{ VaultIdentity = $true; RoleListLaterAfter = $script:Name.Count }
        $world.Cloud.S.RoleListLater = @(New-BatchRoleDefinition -World $world -Action @('Microsoft.Compute/disks/read', 'Microsoft.Compute/*'))
        $call = Invoke-Batch -World $world -Extra @{ stagingProfile = 'closed'; restoreIdentity = 'auto' }
        $call.Error | Should -BeNullOrEmpty -Because "$($call.Error)"
        $result = $call.Output[0]
        @($result.preflight.checks | Where-Object { $_.state -ceq 'unavailable' } | ForEach-Object { $_.id }) | Should -Be @('role')
        @($result.preflight.checks | Where-Object { $_.id -ceq 'role' })[0].reason | Should -BeExactly 'role-definition-privileged'
        $result.PSObject.Properties['failure'] | Should -BeNullOrEmpty
        $result.recoveryPoint | Should -BeNullOrEmpty
        @($result.restoredRefs).Count | Should -Be 0
        @($result.cleanupRefs).Count | Should -Be 0
        (Get-WriteCall -World $world).Count | Should -Be 0 -Because 'no staging account, no role assignment and no restore request'
        @($world.Context.Restore.CleanupRefs).Count | Should -Be 0
        Test-Path -LiteralPath (Join-Path $world.Dir 'restore-waves.json') | Should -BeFalse
    }

    It 'hands the role helper the id and every action of the definition that it read right before the first write, in order and none dropped, and assigns that role' {
        Mock Resolve-RestoreRoleDefinition -ModuleName RestoreRole -MockWith { [pscustomobject]@{ Id = $RoleDefinition.Id; Actions = [string[]]@($RoleDefinition.Actions) } }
        $world = Start-BatchWorld -Setting @{ VaultIdentity = $true; RoleListLaterAfter = $script:Name.Count }
        $later = '/subscriptions/00000000-0000-0000-0000-000000000003/providers/Microsoft.Authorization/roleDefinitions/44444444-4444-4444-4444-444444444444'
        $action = @('Microsoft.Resources/subscriptions/resourceGroups/read', 'Microsoft.Compute/disks/write', 'Microsoft.Compute/disks/read', 'Microsoft.Authorization/locks/read')
        $world.Cloud.S.RoleListLater = @(New-BatchRoleDefinition -World $world -Action $action -Id $later)
        $call = Invoke-Batch -World $world -Extra @{ stagingProfile = 'closed'; restoreIdentity = 'auto' }
        $call.Error | Should -BeNullOrEmpty -Because "$($call.Error)"
        $call.Output[0].PSObject.Properties['failure'] | Should -BeNullOrEmpty
        # the filter is text, so that it does not depend on the scope that Pester runs it in
        $filter = [scriptblock]::Create("`$RoleDefinition.Id -ceq '$later' -and @(`$RoleDefinition.Actions).Count -eq 4 -and (@(`$RoleDefinition.Actions) -join '|') -ceq '$($action -join '|')'")
        Should -Invoke Resolve-RestoreRoleDefinition -ModuleName RestoreRole -Times 1 -Exactly -ParameterFilter $filter
        $put = @($world.Az.Calls | Where-Object { $_.Method -ceq 'PUT' -and $_.Path -match '/roleAssignments/' })
        $put.Count | Should -Be 1
        $put[0].Body['properties']['roleDefinitionId'] | Should -BeExactly $later
    }

    It 'reads the role once in a VM of a batch, in its own pre-flight, and neither reads it again nor assigns it: the batch grants it' {
        $world = Start-BatchWorld -VmName @('vm-a') -Setting @{ VaultIdentity = $true }
        $stagingId = "$($world.Cloud.Id.Group)/providers/Microsoft.Storage/storageAccounts/$((Get-VmNameSet -Index 0).Staging)"
        [void](Register-CoherenceResource -Path $stagingId -Body @{ location = 'westus'; tags = @{ drillId = $script:Run } })
        $option = Get-CoherenceVmOption -World $world -Override @{ sharedScope = $true; index = 3; stagingProfile = 'closed'; restoreIdentity = 'auto' }
        $call = Invoke-CoherenceVmProvider -ProviderPath $script:ProviderPath -Context $world.Context -Option $option
        $call.Error | Should -BeNullOrEmpty -Because "$($call.Error)"
        $call.Output[0].PSObject.Properties['failure'] | Should -BeNullOrEmpty
        (Get-BatchRoleRead -World $world).Count | Should -Be 1
        @($world.Az.Calls | Where-Object { $_.Method -ceq 'PUT' -and $_.Path -match '/roleAssignments/' }).Count | Should -Be 0
    }
}

Describe 'a VM of a batch finds the staging account of the batch and never makes it' {

    It 'fails with staging-storage when the account is not there, and makes, records and removes none' {
        $world = Start-BatchWorld -VmName @('vm-a')
        $option = Get-CoherenceVmOption -World $world -Override @{ sharedScope = $true; index = 3 }
        $call = Invoke-CoherenceVmProvider -ProviderPath $script:ProviderPath -Context $world.Context -Option $option
        $call.Error | Should -BeNullOrEmpty -Because "$($call.Error)"
        $call.Output[0].failure.reason | Should -BeExactly 'staging-storage'
        @($world.Az.Calls | Where-Object { $_.Method -ceq 'PUT' -and $_.Path -match '/storageAccounts/' }).Count | Should -Be 0
        @($world.Context.Restore.CleanupRefs | Where-Object { $_.kind -ceq 'storage-account' }).Count | Should -Be 0
    }

    It 'restores into the account of index 0 whatever its own index, and does not hand it over or remove it' {
        $world = Start-BatchWorld -VmName @('vm-a')
        $stagingId = "$($world.Cloud.Id.Group)/providers/Microsoft.Storage/storageAccounts/$((Get-VmNameSet -Index 0).Staging)"
        [void](Register-CoherenceResource -Path $stagingId -Body @{ location = 'westus'; tags = @{ drillId = $script:Run } })
        $option = Get-CoherenceVmOption -World $world -Override @{ sharedScope = $true; index = 3 }
        $call = Invoke-CoherenceVmProvider -ProviderPath $script:ProviderPath -Context $world.Context -Option $option
        $call.Error | Should -BeNullOrEmpty -Because "$($call.Error)"
        $call.Output[0].PSObject.Properties['failure'] | Should -BeNullOrEmpty
        @($world.Cloud.Post)[0].Body['properties']['storageAccountId'] | Should -BeExactly $stagingId
        @($call.Output[0].cleanupRefs | Where-Object { $_.kind -ceq 'storage-account' }).Count | Should -Be 0
        @($world.Cloud.Deleted | Where-Object { $_ -match '/storageAccounts/' }).Count | Should -Be 0
        @($world.Az.Calls | Where-Object { $_.Method -ceq 'PUT' -and $_.Path -match '/storageAccounts/' }).Count | Should -Be 0
        $names = Get-VmNameSet -Index 3
        @($call.Output[0].restoredRefs | Where-Object { $_.kind -ceq 'vm' })[0].resourceId | Should -BeExactly "$($world.Cloud.Id.Group)/providers/Microsoft.Compute/virtualMachines/$($names.Vm)"
    }

    It 'refuses an account that does not carry the tag of the run' {
        $world = Start-BatchWorld -VmName @('vm-a')
        $stagingId = "$($world.Cloud.Id.Group)/providers/Microsoft.Storage/storageAccounts/$((Get-VmNameSet -Index 0).Staging)"
        [void](Register-CoherenceResource -Path $stagingId -Body @{ location = 'westus'; tags = @{ drillId = 'dr-20200101-ffffffff' } })
        $option = Get-CoherenceVmOption -World $world -Override @{ sharedScope = $true }
        $call = Invoke-CoherenceVmProvider -ProviderPath $script:ProviderPath -Context $world.Context -Option $option
        $call.Output[0].failure.reason | Should -BeExactly 'staging-storage'
        @($world.Cloud.Post).Count | Should -Be 0
    }
}

Describe 'the block of one item and the waves under Threads' {

    BeforeAll {
        function Get-ItemBlock {
            $tokens = $null
            $errors = $null
            $ast = [System.Management.Automation.Language.Parser]::ParseFile($script:ProviderPath, [ref]$tokens, [ref]$errors)
            $assign = @($ast.FindAll({ param($node) $node -is [System.Management.Automation.Language.AssignmentStatementAst] -and $node.Left.Extent.Text -ceq '$script:BatchItemBlock' }, $true))
            $assign.Count | Should -Be 1
            $assign[0].Right.Expression
        }
    }

    It 'holds nothing of its caller: it knows $Item and what it makes itself, and calls no function of the provider' {
        $block = Get-ItemBlock
        $tokens = $null
        $errors = $null
        $ast = [System.Management.Automation.Language.Parser]::ParseFile($script:ProviderPath, [ref]$tokens, [ref]$errors)
        $function = @($ast.FindAll({ param($node) $node -is [System.Management.Automation.Language.FunctionDefinitionAst] }, $true) | ForEach-Object { $_.Name })
        $function.Count | Should -BeGreaterThan 20
        $assigned = @($block.FindAll({ param($node) $node -is [System.Management.Automation.Language.AssignmentStatementAst] -and $node.Left -is [System.Management.Automation.Language.VariableExpressionAst] }, $true) | ForEach-Object { $_.Left.VariablePath.UserPath })
        $foreachVariable = @($block.FindAll({ param($node) $node -is [System.Management.Automation.Language.ForEachStatementAst] }, $true) | ForEach-Object { $_.Variable.VariablePath.UserPath })
        $allowed = @('Item', 'null', 'true', 'false') + $assigned + $foreachVariable
        $used = @($block.FindAll({ param($node) $node -is [System.Management.Automation.Language.VariableExpressionAst] }, $true) | ForEach-Object { $_.VariablePath })
        foreach ($path in $used) {
            $path.IsScript | Should -BeFalse
            $path.IsGlobal | Should -BeFalse
            $allowed | Should -Contain $path.UserPath
        }
        $command = @($block.FindAll({ param($node) $node -is [System.Management.Automation.Language.CommandAst] }, $true) | ForEach-Object { $_.GetCommandName() } | Where-Object { $null -ne $_ })
        foreach ($name in $command) { $function | Should -Not -Contain $name }
    }

    It 'runs the waves under Threads with a block that holds nothing of its caller: the items overlap, their results come back in the order of the items' {
        $dir = Join-Path $TestDrive ([guid]::NewGuid().ToString('n'))
        [void](New-Item -ItemType Directory -Path $dir)
        $context = New-RestoreTestContext -RunId $script:Run -ArtifactsDir $dir
        $item = @(0..3 | ForEach-Object { [pscustomobject]@{ Id = ('item-{0:D4}' -f $_); Index = $_ } })
        $block = {
            param($Item, $Info)
            $begin = [datetime]::UtcNow
            Start-Sleep -Milliseconds 600
            [pscustomobject]@{ id = $Item.Id; attempt = $Info.Attempt; begin = $begin; end = [datetime]::UtcNow }
        }
        $waves = Invoke-RestoreWaves -Context $context -Items $item -InvokeItem $block -Scheduler 'Threads' -MaxParallel 4 -WaveSize 4
        $waves.State | Should -BeExactly 'complete'
        @($waves.Items | ForEach-Object { $_.Result.id }) | Should -Be @('item-0000', 'item-0001', 'item-0002', 'item-0003')
        $overlap = 0
        foreach ($left in $waves.Items) { foreach ($right in $waves.Items) { if ($left.Index -lt $right.Index -and $left.Result.begin -lt $right.Result.end -and $right.Result.begin -lt $left.Result.end) { $overlap++ } } }
        $overlap | Should -BeGreaterThan 0
    }

    It 'runs the real block under Threads with a stub for the script of an item: each item has a context and an attempt of its own, with the index of its place' {
        $dir = Join-Path $TestDrive ([guid]::NewGuid().ToString('n'))
        [void](New-Item -ItemType Directory -Path $dir)
        $stub = Join-Path $dir 'stub.ps1'
        [System.IO.File]::WriteAllText($stub, "param(`$Context, `$Options)`n[pscustomobject]@{ vm = `$Options['sourceVmId']; index = `$Options['index']; refs = @(`$Context.Restore.CleanupRefs).Count; recoveryPoint = 'point' }`n")
        $context = New-RestoreTestContext -RunId $script:Run -ArtifactsDir $dir
        [void](Add-RestoreCleanupRef -Context $context -Kind 'storage-account' -ResourceId '/subscriptions/00000000-0000-0000-0000-000000000003/resourceGroups/rg/providers/Microsoft.Storage/storageAccounts/stx')
        $item = @(0..2 | ForEach-Object { [pscustomobject]@{ Id = ('item-{0:D4}' -f $_); Index = $_; ScriptPath = $stub; Context = $context; Options = @{ sourceVmId = "vm-$_"; sharedScope = $true; index = 99 }; Attempts = [System.Collections.Generic.List[object]]::new(); Result = $null } })
        $block = (Get-ItemBlock).ScriptBlock.GetScriptBlock()
        $waves = Invoke-RestoreWaves -Context $context -Items $item -InvokeItem $block -Scheduler 'Threads' -MaxParallel 3 -WaveSize 3
        $waves.State | Should -BeExactly 'complete'
        @($waves.Items | ForEach-Object { $_.Result.index }) | Should -Be @(0, 1, 2)
        @($waves.Items | ForEach-Object { $_.Result.vm }) | Should -Be @('vm-0', 'vm-1', 'vm-2')
        @($waves.Items | ForEach-Object { $_.Result.refs }) | Should -Be @(0, 0, 0)
        foreach ($one in $item) {
            $one.Attempts.Count | Should -Be 1
            @($one.Attempts[0].Restore.CleanupRefs).Count | Should -Be 0
        }
        @($context.Restore.CleanupRefs).Count | Should -Be 1
    }
}
