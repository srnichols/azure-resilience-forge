#Requires -Version 7.4
#Requires -Modules Pester

# The executor integration scenario, a part file of ProviderCoherence.Tests.ps1. The REAL Invoke-RestoreCleanup of the stage-module framework and the REAL
# cleanup handlers run against a fake ARM that refuses what is in use: a network interface that the virtual machine uses, and restored disks that it holds (they answer the machine in managedBy and
# refuse a removal with a 409), until the machine is removed. The refs are those of a COMPLETED restore of the VM provider over the world of CoherenceVmWorld.ps1, in the order that the provider hands
# them over, which is the order of their removal (vm, network-interface, restored-disk-set): the executor removes them in the order given and ends with no failed entry and with the machine, the
# interface and the disks gone. The same refs in the reverse order end with a failed entry (the executor does not reorder, so a provider that handed them over in the wrong order would fail this
# test). A restore whose trigger response was lost has no jobId in the disk-set ref: the executor removes the machine and the interface, reports the disk-set ref as skipped and leaves the disks, for
# which the TTL of the twin group is the backstop. The handlers load AzureBackupRest.psm1 themselves (the handler tests prove it in a child process); here the libraries that the
# provider script imports are loaded, so that the world can run it. unverified: Azure answers a removal of a network interface that is in use with a 409; the fake models it.

[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSAvoidGlobalVars', '', Justification = 'The replies of the fake az run in the scope of the module that holds the mock, where only a global variable reaches the state of the test.')]
[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'The helpers of the test build and drop objects in memory.')]
param()

BeforeAll {
    $script:RepoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..' '..' '..')).Path
    . (Join-Path $script:RepoRoot 'tests' 'azure-backup-restore' '_common.ps1')
    . (Join-Path $PSScriptRoot 'CoherenceVmWorld.ps1')
    $script:LibDir = Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'lib'
    $script:ProviderPath = Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'stage-modules' 'restore' 'azure-backup-vm.ps1'
    $script:HandlerRoot = Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'stage-modules' 'restore' 'cleanup'
    # What this file may remove at the end: only what it loaded itself. CI runs every file of tests/unit in one process.
    $script:ModuleNamesBefore = @(Get-Module -All | ForEach-Object { $_.Name })
    $script:NoAzure = Enter-NoAzureGuard -Root $TestDrive
    $script:ExitCodeBefore = Get-TestExitCodeState
    foreach ($name in @('ScanEngine.Common', 'ForgeRunTag', 'RestoreProvider', 'RestorePreflight', 'RestoreRole', 'AzureBackupRest', 'RestoreWarmShell', 'RestoreWaves', 'StageModule.Common')) {
        Import-Module (Join-Path $script:LibDir "$name.psm1") -ErrorAction Stop
    }
    # The cleanup path polls every five seconds for the 404 after a removal; the world shortens it (the one place that the module lets a test set).
    & (Get-Module RestoreProvider) { $script:CleanupDeleteTiming = @{ PollSeconds = 0; DefaultBudgetSeconds = 60 } }
    Mock Start-Sleep -MockWith {}
    Mock Start-Sleep -ModuleName AzureBackupRest -MockWith {}
    Mock Start-Sleep -ModuleName RestoreRole -MockWith {}

    # A completed restore of the VM provider, and the fake ARM that the executor then runs against: the network interface is in use and the restored disks are attached while the machine exists, and
    # removing the machine frees both. Resource ids come back as the providers write them.
    function New-ExecutorScenario {
        $world = New-CoherenceVmWorld -ArtifactsDir (Join-Path $TestDrive ('artifacts-' + [guid]::NewGuid().ToString('N')))
        $call = Invoke-CoherenceVmProvider -ProviderPath $script:ProviderPath -Context $world.Context -Option (Get-CoherenceVmOption -World $world)
        if ($null -ne $call.Error) { throw "The VM provider raised $($call.Error.FullyQualifiedErrorId): $($call.Error.Exception.Message)" }
        $result = $call.Output[0]
        $ref = @($result.cleanupRefs)
        $vm = [string]@($ref | Where-Object { $_.kind -ceq 'vm' })[0].resourceId
        $nic = [string]@($ref | Where-Object { $_.kind -ceq 'network-interface' })[0].resourceId
        $disk = @($world.Cloud.Resource.Values | Where-Object { ([string]$_['id']) -clike '*/providers/Microsoft.Compute/disks/*' } | ForEach-Object { [string]$_['id'] })
        foreach ($id in $disk) { $world.Cloud.Resource[$id.ToLowerInvariant()]['managedBy'] = $vm }
        $global:ExecutorScenario = @{ State = $world.Az; Disk = $disk; Refusal = @() }
        $route = @(
            @{ Method = 'DELETE'; Pattern = [regex]::Escape($nic) + '$'; Fail = @{ Status = 409; Code = 'NicInUseByVirtualMachine' } }
            @{ Method = 'DELETE'; Pattern = '(' + (@($disk | ForEach-Object { [regex]::Escape($_) }) -join '|') + ')$'; Fail = @{ Status = 409; Code = 'OperationNotAllowed' } }
            @{ Method = 'DELETE'; Pattern = [regex]::Escape($vm) + '$'; Reply = {
                    param($call)
                    $scenario = $global:ExecutorScenario
                    $cloud = $global:CoherenceCloud
                    $cloud.Deleted.Add($call.Path)
                    Unregister-CoherenceResource -Path $call.Path
                    foreach ($id in $scenario.Disk) {
                        $held = $cloud.Resource[$id.ToLowerInvariant()]
                        if ($null -ne $held) { [void]$held.Remove('managedBy') }
                    }
                    foreach ($refusal in $scenario.Refusal) { [void]$scenario.State.Routes.Remove($refusal) }
                    $null
                } }
        )
        [void](Set-AzRestRoutes -State $world.Az -Route $route)
        $global:ExecutorScenario.Refusal = @($world.Az.Routes | Select-Object -First 2)
        [pscustomobject]@{ World = $world; Ref = $ref; Vm = $vm; Nic = $nic; Disk = $disk; Before = $world.Cloud.Deleted.Count }
    }

    function Invoke-ExecutorCleanup {
        param([Parameter(Mandatory)][pscustomobject]$Scenario, [Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Ref)
        Invoke-RestoreCleanup -CleanupRefs $Ref -Context $Scenario.World.Context -HandlerRoot $script:HandlerRoot
    }

    # The refs without the jobId of the disk set: what the provider records when the answer of the restore request was lost.
    function Remove-DiskSetJobId {
        param([Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Ref)
        foreach ($one in $Ref) {
            if ($one.kind -cne 'restored-disk-set') { $one; continue }
            $copy = [ordered]@{}
            foreach ($property in $one.PSObject.Properties) { if ($property.Name -cne 'jobId') { $copy[$property.Name] = $property.Value } }
            [pscustomobject]$copy
        }
    }

    function Get-LeftOver {
        param([Parameter(Mandatory)][pscustomobject]$Scenario)
        @($Scenario.World.Cloud.Resource.Values | ForEach-Object { [string]$_['id'] } | Sort-Object)
    }
}

AfterAll {
    Remove-Variable -Name ExecutorScenario -Scope Global -ErrorAction SilentlyContinue
    Remove-CoherenceVmWorld
    & (Get-Module RestoreProvider) { Remove-Variable -Name CleanupDeleteTiming -Scope Script -ErrorAction SilentlyContinue }
    Restore-TestExitCodeState -State $script:ExitCodeBefore
    Exit-NoAzureGuard -Saved $script:NoAzure
    Remove-TestModuleSince -Before $script:ModuleNamesBefore -RepoRoot $script:RepoRoot
}

Describe 'the real executor over a fake ARM that refuses what is in use' {

    It 'gets the refs of a completed restore in the order of their removal: the machine, then its network interface, then the disk set' {
        $scenario = New-ExecutorScenario
        @($scenario.Ref | ForEach-Object { $_.kind }) | Should -Be @('vm', 'network-interface', 'restored-disk-set')
        $scenario.Disk.Count | Should -Be 2
        @(Get-LeftOver -Scenario $scenario).Count | Should -Be 4 -Because 'the machine, the interface and the two disks exist when the drill ends'
    }

    It 'removes the refs of a completed restore in the order that the provider handed them over, with no failed entry, and leaves the machine, the interface and the disks gone' {
        $scenario = New-ExecutorScenario
        $outcome = Invoke-ExecutorCleanup -Scenario $scenario -Ref $scenario.Ref
        @($outcome.failed).Count | Should -Be 0 -Because (($outcome.failed | ForEach-Object { "$($_.kind) $($_.reason)" }) -join '; ')
        @($outcome.removed | ForEach-Object { $_.kind }) | Should -Be @('vm', 'network-interface', 'restored-disk-set')
        @(Get-LeftOver -Scenario $scenario).Count | Should -Be 0
        $deleted = @($scenario.World.Cloud.Deleted | Select-Object -Skip $scenario.Before)
        $deleted.Count | Should -Be 4 -Because 'one removal for each of the machine, the interface and the two disks (the provider removed its staging account itself, before the drill ends)'
        $deleted[0] | Should -BeExactly $scenario.Vm
        $deleted[1] | Should -BeExactly $scenario.Nic
        @($scenario.World.Az.Violations).Count | Should -Be 0
    }

    It 'does nothing a second time: every ref is skipped, none removed and none failed, so a repeated end of the drill is safe' {
        $scenario = New-ExecutorScenario
        [void](Invoke-ExecutorCleanup -Scenario $scenario -Ref $scenario.Ref)
        $again = Invoke-ExecutorCleanup -Scenario $scenario -Ref $scenario.Ref
        @($again.removed).Count | Should -Be 0
        @($again.failed).Count | Should -Be 0
        @($again.skipped).Count | Should -Be 3
    }

    It 'reports a failed entry when the same refs come in the reverse order: the executor removes in the order given and the interface and the disks are still in use' {
        $scenario = New-ExecutorScenario
        $reverse = @($scenario.Ref)
        [array]::Reverse($reverse)
        $outcome = Invoke-ExecutorCleanup -Scenario $scenario -Ref $reverse
        @($outcome.failed).Count | Should -BeGreaterThan 0
        @($outcome.failed | ForEach-Object { $_.kind }) | Should -Contain 'network-interface'
        @($outcome.failed | Where-Object { $_.kind -ceq 'network-interface' })[0].reason | Should -BeExactly 'conflict'
        @($outcome.removed | ForEach-Object { $_.kind }) | Should -Contain 'vm'
        $left = @(Get-LeftOver -Scenario $scenario)
        $left | Should -Contain $scenario.Nic -Because 'the interface was in use when its turn came'
        foreach ($id in $scenario.Disk) { $left | Should -Contain $id -Because 'the disks were attached when their turn came, and a disk that a machine holds is never removed' }
    }

    It 'leaves the disks and reports the disk-set ref as skipped when the answer of the restore request was lost (no jobId): the TTL of the twin group is the backstop' {
        $scenario = New-ExecutorScenario
        $lost = @(Remove-DiskSetJobId -Ref $scenario.Ref)
        @($lost | Where-Object { $_.kind -ceq 'restored-disk-set' })[0].PSObject.Properties.Name | Should -Not -Contain 'jobId'
        $outcome = Invoke-ExecutorCleanup -Scenario $scenario -Ref $lost
        @($outcome.failed).Count | Should -Be 0
        @($outcome.removed | ForEach-Object { $_.kind }) | Should -Be @('vm', 'network-interface')
        @($outcome.skipped | ForEach-Object { $_.kind }) | Should -Be @('restored-disk-set')
        $left = @(Get-LeftOver -Scenario $scenario)
        $left.Count | Should -Be 2
        foreach ($id in $scenario.Disk) { $left | Should -Contain $id }
        @($scenario.World.Cloud.Deleted | Select-Object -Skip $scenario.Before | Where-Object { $_ -clike '*/disks/*' }).Count | Should -Be 0 -Because 'a disk set with no job proves nothing and removes nothing'
        $scenario.World.Context.Extension.TtlMinutes | Should -BeGreaterThan 0 -Because 'the twin group carries a TTL that removes what the executor leaves'
    }
}
