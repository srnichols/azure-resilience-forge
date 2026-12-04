#Requires -Version 7.4
#Requires -Modules Pester

[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSReviewUnusedParameter', '', Justification = 'The blocks that the tests hand to the fake world take the arguments that it passes, and most of them need one of them or none.')]
param()

# src/scripts/dr-pipeline/lib/RestoreWarmShell.psm1, the warm shell with a disk swap (Find-WarmShell, Invoke-WarmShellSwap).
# What it guards: Find-WarmShell mode off looks at nothing; it lists the VMs of the
# twin group that carry the tag that names the role warm-shell (or reads the one that it is told), and checks, one rule at a time, the region, the zone, the OS type, the
# Hyper-V generation, the size of the OS disk (exactly, never at least), the storage type against the compute SKU capabilities and the encryption; a failure is
# shell-incompatible naming the rules: prefer gives no shell with an info finding and require gives unavailable(shell-incompatible); it only reads. Invoke-WarmShellSwap
# deallocates the shell, swaps the OS disk, attaches the restored data disks by LUN, starts it and waits until it runs, all through the twin door, measures
# restore.warmshell.swap (forge-timer, s), sets dataReadyAt, says in the finding that the swap approximates live mount and that the time is measured and never claims zero-copy or
# instant mounting, and a failed swap puts the original disk back and says unavailable(engine-error). The shells are canned by JSON fixtures: no test writes the key of the role.
# The world is a small fake of Azure Resource Manager behind the real Invoke-ScanAzRest (the fake az); the clock and the sleep are injected. No test reaches az.

BeforeDiscovery {
    $script:RuleCase = @(
        @{ Name = 'the shell is in another region'; Rule = 'region'; Mutate = { param($w) $w.Vm['location'] = 'eastus' } }
        @{ Name = 'the restored disk is in another region'; Rule = 'region'; Mutate = { param($w) $w.RestoredOs['location'] = 'eastus' } }
        @{ Name = 'the shell has no location'; Rule = 'region'; Mutate = { param($w) $w.Vm.Remove('location') } }
        @{ Name = 'the shell is in a zone and the disk is in none'; Rule = 'zone'; Mutate = { param($w) $w.Vm['zones'] = @('1') } }
        @{ Name = 'the disk is in a zone and the shell is in none'; Rule = 'zone'; Mutate = { param($w) $w.RestoredOs['zones'] = @('1') } }
        @{ Name = 'the disk and the shell are in different zones'; Rule = 'zone'; Mutate = { param($w) $w.RestoredOs['zones'] = @('1'); $w.Vm['zones'] = @('2') } }
        @{ Name = 'the shell runs Windows and the disk is Linux'; Rule = 'os-type'; Mutate = { param($w) $w.ShellDisk.properties['osType'] = 'Windows' } }
        @{ Name = 'the OS type of the shell disk is missing'; Rule = 'os-type'; Mutate = { param($w) $w.ShellDisk.properties.Remove('osType') } }
        @{ Name = 'the shell is generation 1 and the disk is generation 2'; Rule = 'hyperv-generation'; Mutate = { param($w) $w.ShellDisk.properties['hyperVGeneration'] = 'V1' } }
        @{ Name = 'the generation of the restored disk is missing'; Rule = 'hyperv-generation'; Mutate = { param($w) $w.RestoredOs.properties.Remove('hyperVGeneration') } }
        @{ Name = 'the shell disk is one GiB smaller'; Rule = 'os-disk-size'; Mutate = { param($w) $w.ShellDisk.properties['diskSizeGB'] = 127 } }
        @{ Name = 'the shell disk is one GiB larger, which an at-least rule would take'; Rule = 'os-disk-size'; Mutate = { param($w) $w.ShellDisk.properties['diskSizeGB'] = 129 } }
        @{ Name = 'the shell disk is much larger'; Rule = 'os-disk-size'; Mutate = { param($w) $w.ShellDisk.properties['diskSizeGB'] = 1024 } }
        @{ Name = 'the shell disk size is a fraction'; Rule = 'os-disk-size'; Mutate = { param($w) $w.ShellDisk.properties['diskSizeGB'] = 128.5 } }
        @{ Name = 'the size of the shell disk is missing'; Rule = 'os-disk-size'; Mutate = { param($w) $w.ShellDisk.properties.Remove('diskSizeGB') } }
        @{ Name = 'the size of the restored disk is a text'; Rule = 'os-disk-size'; Mutate = { param($w) $w.RestoredOs.properties['diskSizeGB'] = '128' } }
        @{ Name = 'a premium disk on a size with no premium storage'; Rule = 'storage-type'; Mutate = { param($w) $w.Vm.properties.hardwareProfile['vmSize'] = 'Standard_B2ms' } }
        @{ Name = 'a premium ZRS disk on a size with no premium storage'; Rule = 'storage-type'; Mutate = { param($w) $w.Vm.properties.hardwareProfile['vmSize'] = 'Standard_B2ms'; $w.RestoredOs.sku['name'] = 'Premium_ZRS' } }
        @{ Name = 'an ultra disk on a size that has no ultra capability'; Rule = 'storage-type'; Mutate = { param($w) $w.Vm.properties.hardwareProfile['vmSize'] = 'Standard_D2_v5'; $w.RestoredOs.sku['name'] = 'UltraSSD_LRS' } }
        @{ Name = 'a premium v2 disk on a size that has no ultra capability'; Rule = 'storage-type'; Mutate = { param($w) $w.Vm.properties.hardwareProfile['vmSize'] = 'Standard_B2ms'; $w.RestoredOs.sku['name'] = 'PremiumV2_LRS' } }
        @{ Name = 'a storage type that is not known'; Rule = 'storage-type'; Mutate = { param($w) $w.RestoredOs.sku['name'] = 'Weird_LRS' } }
        @{ Name = 'a restored disk with no SKU'; Rule = 'storage-type'; Mutate = { param($w) $w.RestoredOs.Remove('sku') } }
        @{ Name = 'a VM size that the SKU list does not have'; Rule = 'storage-type'; Mutate = { param($w) $w.Vm.properties.hardwareProfile['vmSize'] = 'Standard_Nowhere_v9' } }
        @{ Name = 'the restored disk has a disk encryption set and the shell disk has none'; Rule = 'encryption'; Mutate = { param($w) $w.RestoredOs.properties['encryption'] = @{ type = 'EncryptionAtRestWithCustomerKey'; diskEncryptionSetId = '/subscriptions/00000000-0000-0000-0000-000000000003/resourceGroups/rg-keys/providers/Microsoft.Compute/diskEncryptionSets/des-1' } } }
        @{ Name = 'the two disks have different encryption types'; Rule = 'encryption'; Mutate = { param($w) $w.RestoredOs.properties['encryption'] = @{ type = 'EncryptionAtRestWithPlatformAndCustomerKeys' } } }
        @{ Name = 'the two disks have different disk encryption sets'; Rule = 'encryption'; Mutate = { param($w) $set = '/subscriptions/00000000-0000-0000-0000-000000000003/resourceGroups/rg-keys/providers/Microsoft.Compute/diskEncryptionSets/'; $w.RestoredOs.properties['encryption'] = @{ type = 'EncryptionAtRestWithCustomerKey'; diskEncryptionSetId = "${set}des-1" }; $w.ShellDisk.properties['encryption'] = @{ type = 'EncryptionAtRestWithCustomerKey'; diskEncryptionSetId = "${set}des-2" } } }
        @{ Name = 'the restored disk is under Azure Disk Encryption'; Rule = 'encryption'; Mutate = { param($w) $w.RestoredOs.properties['encryptionSettingsCollection'] = @{ enabled = $true } } }
        @{ Name = 'the shell disk is under Azure Disk Encryption'; Rule = 'encryption'; Mutate = { param($w) $w.ShellDisk.properties['encryptionSettingsCollection'] = @{ enabled = $true } } }
        @{ Name = 'the restored disk is a confidential disk'; Rule = 'encryption'; Mutate = { param($w) $w.RestoredOs.properties['securityProfile'] = @{ securityType = 'ConfidentialVM_DiskEncryptedWithPlatformKey' } } }
    )
    $script:PassCase = @(
        @{ Name = 'the location of the shell is written with a space and capitals'; Mutate = { param($w) $w.Vm['location'] = 'West US' } }
        @{ Name = 'the same zone on both'; Mutate = { param($w) $w.RestoredOs['zones'] = @('1'); $w.Vm['zones'] = @('1') } }
        @{ Name = 'the same zones in another order'; Mutate = { param($w) $w.RestoredOs['zones'] = @('1', '2'); $w.Vm['zones'] = @('2', '1') } }
        @{ Name = 'the OS type in another letter case'; Mutate = { param($w) $w.ShellDisk.properties['osType'] = 'linux' } }
        @{ Name = 'a whole size written as a fraction'; Mutate = { param($w) $w.ShellDisk.properties['diskSizeGB'] = 128.0 } }
        @{ Name = 'a standard disk on a size with no premium storage'; Mutate = { param($w) $w.Vm.properties.hardwareProfile['vmSize'] = 'Standard_B2ms'; $w.RestoredOs.sku['name'] = 'Standard_LRS' } }
        @{ Name = 'a standard SSD ZRS disk on a size with no premium storage'; Mutate = { param($w) $w.Vm.properties.hardwareProfile['vmSize'] = 'Standard_B2ms'; $w.RestoredOs.sku['name'] = 'StandardSSD_ZRS' } }
        @{ Name = 'an ultra disk on a size with the ultra capability'; Mutate = { param($w) $w.RestoredOs.sku['name'] = 'UltraSSD_LRS' } }
        @{ Name = 'the same disk encryption set in another letter case'; Mutate = { param($w) $set = '/subscriptions/00000000-0000-0000-0000-000000000003/resourceGroups/rg-keys/providers/Microsoft.Compute/diskEncryptionSets/'; $w.RestoredOs.properties['encryption'] = @{ type = 'EncryptionAtRestWithCustomerKey'; diskEncryptionSetId = "${set}des-1" }; $w.ShellDisk.properties['encryption'] = @{ type = 'EncryptionAtRestWithCustomerKey'; diskEncryptionSetId = "${set}DES-1" } } }
        @{ Name = 'no encryption member on the restored disk and the platform key on the shell disk'; Mutate = { param($w) $w.RestoredOs.properties.Remove('encryption') } }
    )
    $script:ModeCase = @(@{ Mode = 'prefer' }, @{ Mode = 'require' })
    $script:BadModeCase = @(@{ Mode = 'Off' }, @{ Mode = 'PREFER' }, @{ Mode = 'required' }, @{ Mode = ('off' + [char]0x200B) }, @{ Mode = '' })
    $script:NotShellTagCase = @(
        @{ Name = 'another value'; Mutate = { param($w) $key = @($w.Vm.tags.Keys | Where-Object { $w.Vm.tags[$_] -ceq 'warm-shell' })[0]; $w.Vm.tags[$key] = 'restore-staging' } }
        @{ Name = 'the value in capitals'; Mutate = { param($w) $key = @($w.Vm.tags.Keys | Where-Object { $w.Vm.tags[$_] -ceq 'warm-shell' })[0]; $w.Vm.tags[$key] = 'WARM-SHELL' } }
        @{ Name = 'the key in another letter case'; Mutate = { param($w) $key = @($w.Vm.tags.Keys | Where-Object { $w.Vm.tags[$_] -ceq 'warm-shell' })[0]; $w.Vm.tags.Remove($key); $w.Vm.tags[$key.ToUpperInvariant()] = 'warm-shell' } }
        @{ Name = 'no tag at all'; Mutate = { param($w) $w.Vm['tags'] = @{} } }
        @{ Name = 'the member tags missing'; Mutate = { param($w) $w.Vm.Remove('tags') } }
        @{ Name = 'a value that is not a text'; Mutate = { param($w) $key = @($w.Vm.tags.Keys | Where-Object { $w.Vm.tags[$_] -ceq 'warm-shell' })[0]; $w.Vm.tags[$key] = 1 } }
    )

    # A restored disk that the twin door would refuse a write to: the disk of the source group, of another group and of another subscription, as the caller names it. Disk: the
    # disks that the swap is given (the OS disk and the data disk, or the one that Find-WarmShell is given); Refused: the id that must be refused and never read.
    $twinDisks = '/subscriptions/00000000-0000-0000-0000-000000000003/resourceGroups/rg-forge-dt-test/providers/Microsoft.Compute/disks'
    $sourceDisks = '/subscriptions/00000000-0000-0000-0000-000000000003/resourceGroups/rg-forge-cell-src/providers/Microsoft.Compute/disks'
    $groupDisks = '/subscriptions/00000000-0000-0000-0000-000000000003/resourceGroups/rg-other/providers/Microsoft.Compute/disks'
    $subscriptionDisks = '/subscriptions/00000000-0000-0000-0000-000000000002/resourceGroups/rg-forge-dt-test/providers/Microsoft.Compute/disks'
    $script:OutsideDiskCase = @(
        @{ Name = 'the OS disk is a disk of the source group'; Disk = @("$sourceDisks/restored-os-0", "$twinDisks/restored-data-1"); Refused = "$sourceDisks/restored-os-0" }
        @{ Name = 'the OS disk is a disk of another group'; Disk = @("$groupDisks/restored-os-0", "$twinDisks/restored-data-1"); Refused = "$groupDisks/restored-os-0" }
        @{ Name = 'the OS disk is a disk of another subscription, in a group of the name of the twin group'; Disk = @("$subscriptionDisks/restored-os-0", "$twinDisks/restored-data-1"); Refused = "$subscriptionDisks/restored-os-0" }
        @{ Name = 'a data disk is a disk of the source group'; Disk = @("$twinDisks/restored-os-0", "$sourceDisks/restored-data-1"); Refused = "$sourceDisks/restored-data-1" }
        @{ Name = 'a data disk is a disk of another group'; Disk = @("$twinDisks/restored-os-0", "$groupDisks/restored-data-1"); Refused = "$groupDisks/restored-data-1" }
        @{ Name = 'a data disk is a disk of another subscription'; Disk = @("$twinDisks/restored-os-0", "$subscriptionDisks/restored-data-1"); Refused = "$subscriptionDisks/restored-data-1" }
        @{ Name = 'the second data disk of three is a disk of the source group'; Disk = @("$twinDisks/restored-os-0", "$twinDisks/restored-data-1", "$sourceDisks/restored-data-2"); Refused = "$sourceDisks/restored-data-2" }
        @{ Name = 'the OS disk is an object that holds the id of a disk of the source group'; Disk = @([pscustomobject]@{ id = "$sourceDisks/restored-os-0"; name = 'restored-os-0' }, "$twinDisks/restored-data-1"); Refused = "$sourceDisks/restored-os-0" }
    )
    $script:OutsideFindCase = @(
        @{ Name = 'a disk of the source group'; Disk = "$sourceDisks/restored-os-0" }
        @{ Name = 'a disk of another group'; Disk = "$groupDisks/restored-os-0" }
        @{ Name = 'a disk of another subscription, in a group of the name of the twin group'; Disk = "$subscriptionDisks/restored-os-0" }
        @{ Name = 'an object that holds the id of a disk of the source group'; Disk = [pscustomobject]@{ id = "$sourceDisks/restored-os-0"; name = 'restored-os-0' } }
    )
    # A restored disk that a machine holds, or whose managedBy is not a text (no proof of a free disk, as the cleanup handler of the kind reads it). Slot: the disk of the fixture that carries it.
    $script:HeldDiskCase = @(
        @{ Name = 'the OS disk is held by a machine'; Slot = 'os'; ManagedBy = '/subscriptions/00000000-0000-0000-0000-000000000003/resourceGroups/rg-forge-dt-test/providers/Microsoft.Compute/virtualMachines/vm-other' }
        @{ Name = 'a data disk is held by a machine'; Slot = 'data'; ManagedBy = '/subscriptions/00000000-0000-0000-0000-000000000003/resourceGroups/rg-forge-dt-test/providers/Microsoft.Compute/virtualMachines/vm-other' }
        @{ Name = 'the OS disk has a managedBy that is a number'; Slot = 'os'; ManagedBy = 5 }
        @{ Name = 'a data disk has a managedBy that is a list'; Slot = 'data'; ManagedBy = @('/subscriptions/00000000-0000-0000-0000-000000000003/resourceGroups/rg-forge-dt-test/providers/Microsoft.Compute/virtualMachines/vm-other') }
    )
}

BeforeAll {
    . (Join-Path $PSScriptRoot '..' '..' 'azure-backup-restore' '_common.ps1')
    $script:RepoRoot = Get-RestoreTestRepoRoot
    $script:ModulesBefore = @(Get-Module -All | ForEach-Object { $_.Name })
    $script:ExitCodeBefore = Get-TestExitCodeState
    $lib = Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'lib'
    $script:ModulePath = Join-Path $lib 'RestoreWarmShell.psm1'
    $script:FixtureRoot = Join-Path $script:RepoRoot 'tests' 'azure-backup-restore' 'fixtures' 'warmshell'
    Import-Module (Join-Path $lib 'ScanEngine.Common.psm1') -ErrorAction Stop
    Import-Module (Join-Path $lib 'AzureBackupRest.psm1') -ErrorAction Stop
    Import-Module (Join-Path $lib 'StageModule.Common.psm1') -ErrorAction Stop
    Import-Module $script:ModulePath -ErrorAction Stop

    $script:Sub = '00000000-0000-0000-0000-000000000003'
    $script:TwinRg = 'rg-forge-dt-test'
    $script:Base = "/subscriptions/$script:Sub/resourceGroups/$script:TwinRg/providers/Microsoft.Compute"
    $script:ShellVmId = "$script:Base/virtualMachines/vm-warm-shell"
    $script:OsId = "$script:Base/disks/restored-os-0"
    $script:DataId = "$script:Base/disks/restored-data-1"
    $script:ShellOsId = "$script:Base/disks/shell-os"
    $script:ClockStart = [datetime]::new(2026, 11, 10, 20, 0, 0, [System.DateTimeKind]::Utc)
    $script:Clock = $null
    $script:World = $null
    $script:State = $null

    $script:NowBlock = {
        $script:Clock.Reads = $script:Clock.Reads + 1
        if ($script:Clock.Reads -gt 20000) { throw 'The injected clock was read more than 20000 times: the wait does not end.' }
        $script:Clock.Now
    }
    $script:SleepBlock = {
        param([double]$Seconds)
        $script:Clock.Sleeps.Add($Seconds)
        $script:Clock.Now = $script:Clock.Now.AddSeconds($Seconds)
    }

    # The fixtures as nested dictionaries that a test can change in place: a shell is canned by its JSON, never by a key written here.
    function Read-WarmShellFixture {
        param([Parameter(Mandatory)][string]$Name)
        $text = [System.IO.File]::ReadAllText((Join-Path $script:FixtureRoot "$Name.json"))
        ConvertFrom-Json -InputObject $text -AsHashtable
    }

    function New-WarmShellWorld {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'It builds an object in memory.')]
        param()
        [pscustomobject]@{
            Vm           = (Read-WarmShellFixture 'vm-shell')
            Other        = (Read-WarmShellFixture 'vm-other')
            ShellDisk    = (Read-WarmShellFixture 'disk-shell-os')
            RestoredOs   = (Read-WarmShellFixture 'disk-restored-os')
            RestoredData = (Read-WarmShellFixture 'disk-restored-data')
            Sku          = (Read-WarmShellFixture 'skus')
            Power        = 'PowerState/running'
            Prov         = 'Succeeded'
            PowerQueue   = [System.Collections.Generic.Queue[string]]::new()
            ProvQueue    = [System.Collections.Generic.Queue[string]]::new()
            PatchSeconds = 21
            Patches      = 0
            FailedPatch  = $false
            StartMode    = 'normal'
            DeallocMode  = 'normal'
            OnlyVm       = $false
            ListPages    = @()
        }
    }

    function Reset-WarmShellTest {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'A helper of a test.')]
        param()
        $script:Clock = [pscustomobject]@{ Now = $script:ClockStart; Sleeps = [System.Collections.Generic.List[double]]::new(); Reads = 0 }
        $script:World = New-WarmShellWorld
    }

    function Get-WarmShellVmBody {
        param([bool]$Expand)
        $w = $script:World
        $body = ConvertFrom-Json -InputObject (ConvertTo-Json -InputObject $w.Vm -Depth 20) -AsHashtable
        if ($w.PowerQueue.Count -gt 0) { $w.Power = $w.PowerQueue.Dequeue() }
        if ($w.ProvQueue.Count -gt 0) { $w.Prov = $w.ProvQueue.Dequeue() }
        $body.properties['provisioningState'] = $w.Prov
        if ($Expand) { $body.properties['instanceView'] = @{ statuses = @(@{ code = 'ProvisioningState/succeeded' }, @{ code = $w.Power }) } }
        $body
    }

    # The routes of a fake Azure Resource Manager over the world: reads of the VM, the list, the disks and the SKUs; deallocate, the PATCH of the storage profile and start.
    function New-WarmShellFake {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'It builds a fake in memory.')]
        param()
        $state = New-AzRestState
        $diskBody = {
            param($call)
            $w = $script:World
            $name = ($call.Path -split '/')[-1]
            foreach ($disk in @($w.RestoredOs, $w.RestoredData, $w.ShellDisk)) { if ($disk.name -ceq $name) { return $disk } }
            $null
        }
        [void](Set-AzRestRoutes -State $state -Route @(
                @{ Method = 'GET'; Pattern = '/providers/Microsoft\.Compute/disks/[^/]+$'; Reply = $diskBody }
                @{ Method = 'GET'; Pattern = '/providers/Microsoft\.Compute/virtualMachines/vm-warm-shell$'; Reply = { param($call) Get-WarmShellVmBody -Expand $call.UriParameter.ContainsKey('$expand') } }
                @{ Method = 'GET'; Pattern = '/providers/Microsoft\.Compute/virtualMachines/vm-other$'; Reply = { param($call) $script:World.Other } }
                @{ Method = 'GET'; Pattern = '/resourceGroups/[^/]+/providers/Microsoft\.Compute/virtualMachines$'; Reply = {
                        param($call)
                        $w = $script:World
                        if ($w.ListPages.Count -gt 0) { return $w.ListPages[0] }
                        if ($w.OnlyVm) { return @{ value = @($w.Vm) } }
                        @{ value = @($w.Other, $w.Vm) }
                    } }
                @{ Method = 'GET'; Pattern = '/subscriptions/[^/]+/providers/Microsoft\.Compute/skus$'; Reply = { param($call) $script:World.Sku } }
                @{ Method = 'POST'; Pattern = '/virtualMachines/vm-warm-shell/deallocate$'; Reply = {
                        param($call)
                        $w = $script:World
                        if ($w.DeallocMode -ceq 'normal') { foreach ($s in @('PowerState/deallocating', 'PowerState/deallocating', 'PowerState/deallocated')) { $w.PowerQueue.Enqueue($s) } }
                        else { $w.Power = 'PowerState/deallocating' }
                        $null
                    } }
                @{ Method = 'POST'; Pattern = '/virtualMachines/vm-warm-shell/start$'; Reply = {
                        param($call)
                        $w = $script:World
                        if ($w.StartMode -ceq 'normal') { foreach ($s in @('PowerState/starting', 'PowerState/starting', 'PowerState/running')) { $w.PowerQueue.Enqueue($s) } }
                        else { $w.Power = 'PowerState/starting' }
                        $null
                    } }
                @{ Method = 'PATCH'; Pattern = '/virtualMachines/vm-warm-shell$'; Reply = {
                        param($call)
                        $w = $script:World
                        $w.Patches = $w.Patches + 1
                        $script:Clock.Now = $script:Clock.Now.AddSeconds([double]$w.PatchSeconds)
                        $storage = $call.Body.properties.storageProfile
                        $w.Vm.properties.storageProfile.osDisk.managedDisk['id'] = $storage.osDisk.managedDisk.id
                        $w.Vm.properties.storageProfile['dataDisks'] = @($storage.dataDisks)
                        if ($w.FailedPatch -and $w.Patches -eq 1) { foreach ($s in @('Updating', 'Failed')) { $w.ProvQueue.Enqueue($s) } }
                        else { foreach ($s in @('Updating', 'Succeeded')) { $w.ProvQueue.Enqueue($s) } }
                        $null
                    } }
            ))
        $script:State = $state
        $state
    }

    function Get-WarmShellWrite {
        @($script:State.Calls | Where-Object { $_.Method -cne 'GET' })
    }

    function Get-WarmShellContext {
        New-RestoreTestContext -ArtifactsDir (Join-Path $TestDrive ([guid]::NewGuid().ToString('N')))
    }

    function Get-WarmShellError {
        param([Parameter(Mandatory)][scriptblock]$Script)
        try { & $Script }
        catch { return $_ }
        $null
    }

    function Invoke-WarmShellTestSwap {
        param([hashtable]$Parameter = @{}, [object]$Disk = $null, [object]$Shell = $null, [object]$Context = $null)
        if ($null -eq $Context) { $Context = Get-WarmShellContext }
        if ($null -eq $Shell) { $Shell = $script:ShellVmId }
        if ($null -eq $Disk) { $Disk = @($script:OsId, $script:DataId) }
        $argument = @{ Context = $Context; Shell = $Shell; RestoredDisk = $Disk; NowScript = $script:NowBlock; SleepScript = $script:SleepBlock; PollIntervalSeconds = 1 }
        foreach ($key in $Parameter.Keys) { $argument[$key] = $Parameter[$key] }
        Invoke-WarmShellSwap @argument
    }
}

AfterAll {
    Remove-TestModuleSince -Before $script:ModulesBefore -RepoRoot $script:RepoRoot
    Restore-TestExitCodeState -State $script:ExitCodeBefore
}

Describe 'Find-WarmShell, the mode off.' {
    BeforeEach { Reset-WarmShellTest }

    It 'looks at nothing: no call is made, whatever the other parameters are' {
        $state = New-WarmShellFake
        $context = Get-WarmShellContext
        $result = Find-WarmShell -Context $context -RestoredDisk $null -Mode 'off'
        $state.Calls.Count | Should -Be 0
        $result.State | Should -BeExactly 'off'
        $result.Mode | Should -BeExactly 'off'
        $result.Shell | Should -BeNullOrEmpty
        @($result.Findings).Count | Should -Be 0
        $result.Reason | Should -BeNullOrEmpty
        $result = Find-WarmShell -Context $context -RestoredDisk 'not a disk id' -Mode 'off' -VmId 'not a vm id'
        $state.Calls.Count | Should -Be 0
        $result.State | Should -BeExactly 'off'
    }

    It 'refuses a mode that is not off, prefer or require in those letters: <Mode>' -ForEach $script:BadModeCase {
        $caught = Get-WarmShellError { Find-WarmShell -Context (Get-WarmShellContext) -RestoredDisk $script:OsId -Mode $Mode }
        $caught | Should -Not -BeNullOrEmpty
    }
}

Describe 'Find-WarmShell, a compatible shell.' {
    BeforeEach { Reset-WarmShellTest }

    It 'finds the shell of the twin group by its tag and says which rules it passed: <Mode>' -ForEach $script:ModeCase {
        $state = New-WarmShellFake
        $result = Find-WarmShell -Context (Get-WarmShellContext) -RestoredDisk $script:OsId -Mode $Mode
        $result.State | Should -BeExactly 'found'
        $result.Mode | Should -BeExactly $Mode
        $result.Reason | Should -BeNullOrEmpty
        $result.Shell.Id | Should -BeExactly $script:ShellVmId
        $result.Shell.Name | Should -BeExactly 'vm-warm-shell'
        $result.Shell.Size | Should -BeExactly 'Standard_D4s_v5'
        $result.Shell.Location | Should -BeExactly 'westus'
        $result.Shell.OsDiskId | Should -BeExactly $script:ShellOsId
        @($result.Candidate).Count | Should -Be 1
        $result.Candidate[0].Compatible | Should -BeTrue
        @($result.Candidate[0].FailedRule).Count | Should -Be 0
        @($result.Findings).Count | Should -Be 0
        $state.Violations.Count | Should -Be 0
    }

    It 'only reads: no write of any kind, and nothing toward a vault' {
        $state = New-WarmShellFake
        [void](Find-WarmShell -Context (Get-WarmShellContext) -RestoredDisk $script:OsId -Mode 'require')
        @($state.Calls | Where-Object { $_.Method -cne 'GET' }).Count | Should -Be 0
        $state.Calls.Count | Should -BeGreaterThan 3
        @((Get-AzureBackupCallLog).Entries | Where-Object { $_.family -cne 'Compute' }).Count | Should -Be 0
    }

    It 'reads the restored disk, the VMs of the twin group, the OS disk of the shell and the compute SKUs of the region, each once, with the api-versions of the module' {
        $state = New-WarmShellFake
        [void](Find-WarmShell -Context (Get-WarmShellContext) -RestoredDisk $script:OsId -Mode 'prefer')
        $path = @($state.Calls | ForEach-Object { $_.Path })
        $path | Should -Contain $script:OsId
        $path | Should -Contain "/subscriptions/$script:Sub/resourceGroups/$script:TwinRg/providers/Microsoft.Compute/virtualMachines"
        $path | Should -Contain $script:ShellOsId
        $path | Should -Contain "/subscriptions/$script:Sub/providers/Microsoft.Compute/skus"
        @($state.Calls | Where-Object { $_.Path -ceq $script:OsId }).Count | Should -Be 1
        @($state.Calls | Where-Object { $_.Path -ceq "/subscriptions/$script:Sub/providers/Microsoft.Compute/skus" }).Count | Should -Be 1
        $sku = @($state.Calls | Where-Object { $_.Path -clike '*/skus' })[0]
        $sku.UriParameter['$filter'] | Should -BeExactly "location eq 'westus'"
        foreach ($call in $state.Calls) {
            $family = $(if ($call.Path -clike '*/disks/*') { 'Disk' } else { 'Compute' })
            $call.ApiVersion | Should -BeExactly (Get-AzureBackupApiVersion -Family $family)
        }
    }

    It 'takes the restored disk as an id, as an object with an id and as the object that Get-AzureBackupRestoredDisk returns' {
        [void](New-WarmShellFake)
        foreach ($disk in @($script:OsId, [pscustomobject]@{ id = $script:OsId }, @{ Id = $script:OsId }, [pscustomobject][ordered]@{ id = $script:OsId; name = 'restored-os-0'; createdAt = $script:ClockStart; managedBy = $null; listedByJob = $true; taggedWithRun = $true })) {
            (Find-WarmShell -Context (Get-WarmShellContext) -RestoredDisk $disk -Mode 'require').State | Should -BeExactly 'found'
        }
    }

    It 'refuses a restored disk that is not the id of a disk, before any call: <Name>' -ForEach @(
        @{ Name = 'null'; Value = $null }
        @{ Name = 'an empty text'; Value = '' }
        @{ Name = 'a text that is no id'; Value = 'restored-os-0' }
        @{ Name = 'the id of a VM'; Value = '/subscriptions/00000000-0000-0000-0000-000000000003/resourceGroups/rg-forge-dt-test/providers/Microsoft.Compute/virtualMachines/vm-warm-shell' }
        @{ Name = 'an id with a path above it'; Value = '/subscriptions/00000000-0000-0000-0000-000000000003/resourceGroups/rg-forge-dt-test/providers/Microsoft.Compute/disks/../x' }
        @{ Name = 'an object with no id'; Value = [pscustomobject]@{ name = 'x' } }
        @{ Name = 'an object whose id is a number'; Value = [pscustomobject]@{ id = 7 } }
    ) {
        $state = New-WarmShellFake
        $caught = Get-WarmShellError { Find-WarmShell -Context (Get-WarmShellContext) -RestoredDisk $Value -Mode 'prefer' }
        $caught.Exception | Should -BeOfType ([System.ArgumentException])
        $caught.Exception.ParamName | Should -BeExactly 'RestoredDisk'
        $state.Calls.Count | Should -Be 0
    }

    It 'chooses the first compatible shell by name when several carry the tag, and lists the others with their rules' {
        [void](New-WarmShellFake)
        $second = ConvertFrom-Json -InputObject (ConvertTo-Json -InputObject $script:World.Vm -Depth 20) -AsHashtable
        $second['name'] = 'vm-aaa-shell'
        $second['id'] = "$script:Base/virtualMachines/vm-aaa-shell"
        $second['location'] = 'eastus'
        $first = ConvertFrom-Json -InputObject (ConvertTo-Json -InputObject $script:World.Vm -Depth 20) -AsHashtable
        $first['name'] = 'vm-zzz-shell'
        $first['id'] = "$script:Base/virtualMachines/vm-zzz-shell"
        $script:World.ListPages = @(@{ value = @($first, $script:World.Vm, $second, $script:World.Other) })
        $result = Find-WarmShell -Context (Get-WarmShellContext) -RestoredDisk $script:OsId -Mode 'prefer'
        $result.State | Should -BeExactly 'found'
        $result.Shell.Name | Should -BeExactly 'vm-warm-shell'
        (@($result.Candidate | ForEach-Object { $_.Name }) -join ',') | Should -BeExactly 'vm-aaa-shell,vm-warm-shell,vm-zzz-shell'
        (@($result.Candidate | ForEach-Object { $_.Compatible }) -join ',') | Should -BeExactly 'False,True,True'
        (@($result.Candidate[0].FailedRule) -join ',') | Should -BeExactly 'region'
    }

    It 'orders the candidates ordinally: a capital letter comes before a lower-case one whatever the culture' {
        [void](New-WarmShellFake)
        $upper = ConvertFrom-Json -InputObject (ConvertTo-Json -InputObject $script:World.Vm -Depth 20) -AsHashtable
        $upper['name'] = 'vm-B'
        $upper['id'] = "$script:Base/virtualMachines/vm-B"
        $lower = ConvertFrom-Json -InputObject (ConvertTo-Json -InputObject $script:World.Vm -Depth 20) -AsHashtable
        $lower['name'] = 'vm-a'
        $lower['id'] = "$script:Base/virtualMachines/vm-a"
        $script:World.ListPages = @(@{ value = @($lower, $upper) })
        $result = Find-WarmShell -Context (Get-WarmShellContext) -RestoredDisk $script:OsId -Mode 'prefer'
        (@($result.Candidate | ForEach-Object { $_.Name }) -join ',') | Should -BeExactly 'vm-B,vm-a'
        $result.Shell.Name | Should -BeExactly 'vm-B'
    }

    It 'follows the next link of the list of VMs, and refuses a list that cannot be read to its end' {
        $state = New-WarmShellFake
        $listPath = "/subscriptions/$script:Sub/resourceGroups/$script:TwinRg/providers/Microsoft.Compute/virtualMachines"
        $script:World.ListPages = @(@{ value = @($script:World.Other); nextLink = "https://management.azure.com${listPath}?api-version=2026-04-01&`$skiptoken=abc" })
        # the same page answers the second read, which names the same link again: the loop ends at its page bound with the typed error and no answer
        $caught = Get-WarmShellError { Find-WarmShell -Context (Get-WarmShellContext) -RestoredDisk $script:OsId -Mode 'prefer' }
        $caught.Exception | Should -BeOfType ([System.InvalidOperationException])
        @($state.Calls | Where-Object { $_.Path -ceq $listPath }).Count | Should -Be 5
        $state.Calls[($state.Calls.Count - 1)].UriParameter['$skiptoken'] | Should -BeExactly 'abc'
    }

    It 'refuses a next link that leads to another path' {
        $state = New-WarmShellFake
        $script:World.ListPages = @(@{ value = @(); nextLink = 'https://management.azure.com/subscriptions/x/other?api-version=2026-04-01&$skiptoken=abc' })
        $caught = Get-WarmShellError { Find-WarmShell -Context (Get-WarmShellContext) -RestoredDisk $script:OsId -Mode 'prefer' }
        $caught.Exception | Should -BeOfType ([System.InvalidOperationException])
        $state.Violations.Count | Should -Be 0
    }
}

Describe 'Find-WarmShell, the rules, one at a time.' {
    BeforeEach { Reset-WarmShellTest }

    It 'fails the one rule <Rule> and no other when <Name>' -ForEach $script:RuleCase {
        [void](New-WarmShellFake)
        & $Mutate $script:World
        $result = Find-WarmShell -Context (Get-WarmShellContext) -RestoredDisk $script:OsId -Mode 'require'
        $result.State | Should -BeExactly 'unavailable'
        $result.Reason | Should -BeExactly 'shell-incompatible'
        $result.Shell | Should -BeNullOrEmpty
        (@($result.FailedRule) -join ',') | Should -BeExactly $Rule
        @($result.Candidate).Count | Should -Be 1
        (@($result.Candidate[0].FailedRule) -join ',') | Should -BeExactly $Rule
        $result.Detail | Should -BeExactly "No warm shell can take the restored disk; the rules that stopped it: $Rule."
    }

    It 'passes when <Name>' -ForEach $script:PassCase {
        [void](New-WarmShellFake)
        & $Mutate $script:World
        $result = Find-WarmShell -Context (Get-WarmShellContext) -RestoredDisk $script:OsId -Mode 'require'
        $result.State | Should -BeExactly 'found'
        @($result.FailedRule).Count | Should -Be 0
    }

    It 'names every rule that fails, in the order of the rules, when several fail at once' {
        [void](New-WarmShellFake)
        $script:World.Vm['location'] = 'eastus'
        $script:World.ShellDisk.properties['osType'] = 'Windows'
        $script:World.ShellDisk.properties['diskSizeGB'] = 64
        $script:World.RestoredOs.sku['name'] = 'Weird_LRS'
        $result = Find-WarmShell -Context (Get-WarmShellContext) -RestoredDisk $script:OsId -Mode 'require'
        (@($result.Candidate[0].FailedRule) -join ',') | Should -BeExactly 'region,os-type,os-disk-size,storage-type'
        (@($result.FailedRule) -join ',') | Should -BeExactly 'os-disk-size,os-type,region,storage-type'
    }

    It 'says shell-os-disk when the shell has no managed OS disk to read, and judges no other rule that needs it' {
        [void](New-WarmShellFake)
        $script:World.Vm.properties.storageProfile.osDisk.Remove('managedDisk')
        $result = Find-WarmShell -Context (Get-WarmShellContext) -RestoredDisk $script:OsId -Mode 'require'
        (@($result.FailedRule) -join ',') | Should -BeExactly 'shell-os-disk'
    }

    It 'compares the region of the restored disk, a VM size and nothing else against the SKU list: only virtualMachines entries count' {
        [void](New-WarmShellFake)
        $script:World.Sku = @{ value = @(@{ resourceType = 'disks'; name = 'Standard_D4s_v5'; capabilities = @(@{ name = 'PremiumIO'; value = 'True' }) }) }
        $result = Find-WarmShell -Context (Get-WarmShellContext) -RestoredDisk $script:OsId -Mode 'require'
        (@($result.FailedRule) -join ',') | Should -BeExactly 'storage-type'
    }

    It 'reads the capability by its name and its value True, not by the presence of the name' {
        [void](New-WarmShellFake)
        $script:World.Sku = @{ value = @(@{ resourceType = 'virtualMachines'; name = 'Standard_D4s_v5'; capabilities = @(@{ name = 'PremiumIO'; value = 'False' }) }) }
        (Find-WarmShell -Context (Get-WarmShellContext) -RestoredDisk $script:OsId -Mode 'require').State | Should -BeExactly 'unavailable'
        $script:World.Sku = @{ value = @(@{ resourceType = 'virtualMachines'; name = 'Standard_D4s_v5'; capabilities = @(@{ name = 'premiumio'; value = 'True' }) }) }
        (Find-WarmShell -Context (Get-WarmShellContext) -RestoredDisk $script:OsId -Mode 'require').State | Should -BeExactly 'unavailable'
        $script:World.Sku = @{ value = @(@{ resourceType = 'virtualMachines'; name = 'standard_d4s_v5'; capabilities = @(@{ name = 'PremiumIO'; value = 'true' }) }) }
        (Find-WarmShell -Context (Get-WarmShellContext) -RestoredDisk $script:OsId -Mode 'require').State | Should -BeExactly 'found'
    }

    It 'takes the SKU entry of Standard_D4s_v5 (PremiumIO and UltraSSDAvailable True) for a premium and an ultra disk' {
        [void](New-WarmShellFake)
        $script:World.Sku = Read-WarmShellFixture 'skus'
        (Find-WarmShell -Context (Get-WarmShellContext) -RestoredDisk $script:OsId -Mode 'require').State | Should -BeExactly 'found'
        $script:World.RestoredOs.sku['name'] = 'UltraSSD_LRS'
        (Find-WarmShell -Context (Get-WarmShellContext) -RestoredDisk $script:OsId -Mode 'require').State | Should -BeExactly 'found'
    }
}

Describe 'Find-WarmShell, prefer and require.' {
    BeforeEach { Reset-WarmShellTest }

    It 'gives no shell and an info finding for prefer, and keeps the reason for the provider: the normal attach path' {
        [void](New-WarmShellFake)
        $script:World.Vm['location'] = 'eastus'
        $result = Find-WarmShell -Context (Get-WarmShellContext) -RestoredDisk $script:OsId -Mode 'prefer'
        $result.State | Should -BeExactly 'none'
        $result.Reason | Should -BeNullOrEmpty
        $result.Shell | Should -BeNullOrEmpty
        @($result.Findings).Count | Should -Be 1
        $finding = $result.Findings[0]
        (@($finding.Keys) -join ',') | Should -BeExactly 'id,severity,category,title'
        $finding['id'] | Should -BeExactly 'warm-shell-skipped'
        $finding['severity'] | Should -BeExactly 'info'
        $finding['category'] | Should -BeExactly 'advisory'
        $finding['title'] | Should -BeExactly 'No warm shell can take the restored disk (the rules that stopped it: region), so the restored disks are attached to a new VM instead.'
    }

    It 'gives unavailable(shell-incompatible) for require, with the rules in Detail and no finding' {
        [void](New-WarmShellFake)
        $script:World.Vm['location'] = 'eastus'
        $result = Find-WarmShell -Context (Get-WarmShellContext) -RestoredDisk $script:OsId -Mode 'require'
        $result.State | Should -BeExactly 'unavailable'
        $result.Reason | Should -BeExactly 'shell-incompatible'
        $result.Detail | Should -BeLike '*region*'
        @($result.Findings).Count | Should -Be 0
    }

    It 'says no-candidate when no VM carries the tag: <Mode>' -ForEach $script:ModeCase {
        [void](New-WarmShellFake)
        $script:World.ListPages = @(@{ value = @($script:World.Other) })
        $result = Find-WarmShell -Context (Get-WarmShellContext) -RestoredDisk $script:OsId -Mode $Mode
        (@($result.FailedRule) -join ',') | Should -BeExactly 'no-candidate'
        @($result.Candidate).Count | Should -Be 0
        if ($Mode -ceq 'require') { $result.Reason | Should -BeExactly 'shell-incompatible' } else { $result.State | Should -BeExactly 'none' }
    }

    It 'finds nothing in an empty twin group, and reads no SKU for it' {
        $state = New-WarmShellFake
        $script:World.ListPages = @(@{ value = @() })
        $result = Find-WarmShell -Context (Get-WarmShellContext) -RestoredDisk $script:OsId -Mode 'require'
        $result.State | Should -BeExactly 'unavailable'
        @($state.Calls | Where-Object { $_.Path -clike '*/skus' }).Count | Should -Be 0
    }

    It 'does not take a VM for a shell because of its tag when <Name>' -ForEach $script:NotShellTagCase {
        [void](New-WarmShellFake)
        & $Mutate $script:World
        $script:World.OnlyVm = $true
        $result = Find-WarmShell -Context (Get-WarmShellContext) -RestoredDisk $script:OsId -Mode 'require'
        $result.State | Should -BeExactly 'unavailable'
        (@($result.FailedRule) -join ',') | Should -BeExactly 'no-candidate'
    }
}

Describe 'Find-WarmShell, the shell that the caller names.' {
    BeforeEach { Reset-WarmShellTest }

    It 'reads that VM alone, without a list, and does not need the tag' {
        $state = New-WarmShellFake
        $script:World.Vm.Remove('tags')
        $result = Find-WarmShell -Context (Get-WarmShellContext) -RestoredDisk $script:OsId -Mode 'require' -VmId $script:ShellVmId
        $result.State | Should -BeExactly 'found'
        $result.Shell.Id | Should -BeExactly $script:ShellVmId
        @($state.Calls | Where-Object { $_.Path -clike '*/virtualMachines' }).Count | Should -Be 0
        @($state.Calls | Where-Object { $_.Path -ceq $script:ShellVmId }).Count | Should -Be 1
    }

    It 'says not-found when the VM is not there' {
        $state = New-WarmShellFake
        [void](Set-AzRestRoutes -State $state -Route @(@{ Method = 'GET'; Pattern = '/virtualMachines/vm-missing$'; Fail = @{ Status = 404; Code = 'ResourceNotFound' } }))
        $result = Find-WarmShell -Context (Get-WarmShellContext) -RestoredDisk $script:OsId -Mode 'require' -VmId "$script:Base/virtualMachines/vm-missing"
        (@($result.FailedRule) -join ',') | Should -BeExactly 'not-found'
    }

    It 'lets another failure of that read reach the caller: a 500 is no answer' {
        $state = New-WarmShellFake
        [void](Set-AzRestRoutes -State $state -Route @(@{ Method = 'GET'; Pattern = '/virtualMachines/vm-broken$'; Fail = @{ Status = 500; Code = 'InternalServerError' } }))
        $caught = Get-WarmShellError { Find-WarmShell -Context (Get-WarmShellContext) -RestoredDisk $script:OsId -Mode 'prefer' -VmId "$script:Base/virtualMachines/vm-broken" }
        $caught.Exception | Should -BeOfType ([ScanAzRestFailed])
    }

    It 'says twin-scope for a VM that the choke point would refuse a write to: another group, the source group, another subscription' -ForEach @(
        @{ Name = 'another group'; Vm = '/subscriptions/00000000-0000-0000-0000-000000000003/resourceGroups/rg-other/providers/Microsoft.Compute/virtualMachines/vm-warm-shell' }
        @{ Name = 'the source group'; Vm = '/subscriptions/00000000-0000-0000-0000-000000000003/resourceGroups/rg-forge-cell-src/providers/Microsoft.Compute/virtualMachines/vm-warm-shell' }
        @{ Name = 'another subscription'; Vm = '/subscriptions/00000000-0000-0000-0000-000000000002/resourceGroups/rg-forge-dt-test/providers/Microsoft.Compute/virtualMachines/vm-warm-shell' }
    ) {
        $state = New-WarmShellFake
        $script:World.Vm['id'] = $Vm
        $result = Find-WarmShell -Context (Get-WarmShellContext) -RestoredDisk $script:OsId -Mode 'require' -VmId $Vm
        $result.State | Should -BeExactly 'unavailable'
        $result.FailedRule | Should -Contain 'twin-scope'
        @($state.Calls | Where-Object { $_.Method -cne 'GET' }).Count | Should -Be 0
    }

    It 'refuses a VM id that is not one, before any call' {
        $state = New-WarmShellFake
        $caught = Get-WarmShellError { Find-WarmShell -Context (Get-WarmShellContext) -RestoredDisk $script:OsId -Mode 'prefer' -VmId 'vm-warm-shell' }
        $caught.Exception.ParamName | Should -BeExactly 'VmId'
        $state.Calls.Count | Should -Be 0
    }
}

Describe 'Find-WarmShell, a restored disk that is not a disk of the twin group or that a machine holds.' {
    BeforeEach { Reset-WarmShellTest }

    It 'refuses a restored disk outside the twin group before it sends a call of any kind: <Name>' -ForEach $script:OutsideFindCase {
        $state = New-WarmShellFake
        $caught = Get-WarmShellError { Find-WarmShell -Context (Get-WarmShellContext) -RestoredDisk $Disk -Mode 'prefer' }
        $caught | Should -BeOfType ([System.Management.Automation.ErrorRecord]) -Because 'a disk that the twin door would refuse a write to is never judged as a disk to swap in, and the call returned instead'
        $caught.Exception | Should -BeOfType ([System.ArgumentException])
        $caught.Exception.ParamName | Should -BeExactly 'RestoredDisk'
        $state.Calls.Count | Should -Be 0
    }

    It 'refuses a restored disk that a machine holds after it read that disk, and looks for no shell: <Mode>' -ForEach $script:ModeCase {
        $state = New-WarmShellFake
        $script:World.RestoredOs['managedBy'] = "$script:Base/virtualMachines/vm-other"
        $caught = Get-WarmShellError { Find-WarmShell -Context (Get-WarmShellContext) -RestoredDisk $script:OsId -Mode $Mode }
        $caught | Should -BeOfType ([System.Management.Automation.ErrorRecord]) -Because 'a disk that a machine holds cannot be swapped into a shell, and the call returned instead'
        $caught.Exception | Should -BeOfType ([System.ArgumentException])
        $caught.Exception.ParamName | Should -BeExactly 'RestoredDisk'
        @($state.Calls | ForEach-Object { $_.Path }) | Should -Be @($script:OsId)
        @($state.Calls | Where-Object { $_.Method -cne 'GET' }).Count | Should -Be 0
    }

    It 'refuses a restored disk whose read answers nothing, after that one read, and does not name the disk in the message: <Mode>' -ForEach $script:ModeCase {
        $state = New-WarmShellFake
        $unknown = "$script:Base/disks/restored-unknown-9"
        $caught = Get-WarmShellError { Find-WarmShell -Context (Get-WarmShellContext) -RestoredDisk $unknown -Mode $Mode }
        $caught | Should -BeOfType ([System.Management.Automation.ErrorRecord]) -Because 'a read that answers nothing rules out no machine, and the call returned instead'
        $caught.Exception | Should -BeOfType ([System.ArgumentException])
        $caught.Exception.ParamName | Should -BeExactly 'RestoredDisk'
        $caught.Exception.Message | Should -BeLike '*answered nothing*'
        $caught.Exception.Message | Should -Not -BeLike '*restored-unknown-9*'
        @($state.Calls | ForEach-Object { $_.Path }) | Should -Be @($unknown) -Because 'the disk is read once and no shell is looked for'
        @($state.Calls | Where-Object { $_.Method -cne 'GET' }).Count | Should -Be 0
    }

    It 'finds a shell for a restored disk of the twin group in other letters and for one whose managedBy is an empty text' {
        [void](New-WarmShellFake)
        $script:World.RestoredOs['managedBy'] = ''
        $result = Find-WarmShell -Context (Get-WarmShellContext) -RestoredDisk ($script:OsId.Replace('rg-forge-dt-test', 'RG-FORGE-DT-TEST')) -Mode 'require'
        $result.State | Should -BeExactly 'found'
    }
}

Describe 'Invoke-WarmShellSwap, the swap.' {
    BeforeEach { Reset-WarmShellTest }

    It 'deallocates the shell, swaps the OS disk, attaches the data disk, starts the shell, and writes nothing else, in this order' {
        $state = New-WarmShellFake
        $result = Invoke-WarmShellTestSwap
        $result.State | Should -BeExactly 'completed'
        $result.Reason | Should -BeNullOrEmpty
        $write = Get-WarmShellWrite
        (@($write | ForEach-Object { "$($_.Method) $($_.Path)" }) -join '|') | Should -BeExactly "POST $script:ShellVmId/deallocate|PATCH $script:ShellVmId|POST $script:ShellVmId/start"
        $state.Violations.Count | Should -Be 0
        $script:World.Vm.properties.storageProfile.osDisk.managedDisk.id | Should -BeExactly $script:OsId
        $result.ShellId | Should -BeExactly $script:ShellVmId
        $result.OsDiskId | Should -BeExactly $script:OsId
        (@($result.DataDiskId) -join ',') | Should -BeExactly $script:DataId
    }

    It 'sends the storage profile that sets the OS disk and the data disk by LUN, and nothing else: no tag, no name' {
        [void](New-WarmShellFake)
        [void](Invoke-WarmShellTestSwap)
        $patch = @(Get-WarmShellWrite | Where-Object { $_.Method -ceq 'PATCH' })[0]
        (@($patch.Body.Keys) -join ',') | Should -BeExactly 'properties'
        (@($patch.Body.properties.Keys) -join ',') | Should -BeExactly 'storageProfile'
        (@($patch.Body.properties.storageProfile.Keys) -join ',') | Should -BeExactly 'osDisk,dataDisks'
        $os = $patch.Body.properties.storageProfile.osDisk
        $os.createOption | Should -BeExactly 'Attach'
        $os.osType | Should -BeExactly 'Linux'
        $os.caching | Should -BeExactly 'ReadWrite'
        $os.managedDisk.id | Should -BeExactly $script:OsId
        (@($os.managedDisk.Keys) -join ',') | Should -BeExactly 'id'
        $data = @($patch.Body.properties.storageProfile.dataDisks)
        $data.Count | Should -Be 1
        $data[0].lun | Should -Be 0
        $data[0].createOption | Should -BeExactly 'Attach'
        $data[0].managedDisk.id | Should -BeExactly $script:DataId
        (ConvertTo-Json -InputObject $patch.Body -Depth 12) | Should -Not -Match 'tags'
    }

    It 'goes through the twin door only: every write is inside the twin group, never a DELETE, with the api-version of the module' {
        $state = New-WarmShellFake
        [void](Invoke-WarmShellTestSwap)
        foreach ($call in (Get-WarmShellWrite)) {
            $call.Method | Should -BeIn @('POST', 'PATCH')
            $call.Path | Should -BeLike "/subscriptions/$script:Sub/resourceGroups/$script:TwinRg/providers/Microsoft.Compute/virtualMachines/*"
            $call.ApiVersion | Should -BeExactly (Get-AzureBackupApiVersion -Family Compute)
        }
        @($state.Calls | Where-Object { $_.Method -ceq 'DELETE' }).Count | Should -Be 0
        @((Get-AzureBackupCallLog).Entries | Where-Object { $_.family -cne 'Compute' }).Count | Should -Be 0
    }

    It 'reads the shell with its instance view and each restored disk once before it writes anything' {
        $state = New-WarmShellFake
        [void](Invoke-WarmShellTestSwap)
        $firstWrite = @($state.Calls | Where-Object { $_.Method -cne 'GET' })[0]
        $before = @($state.Calls | Where-Object { $_.Index -lt $firstWrite.Index })
        @($before | Where-Object { $_.Path -ceq $script:OsId }).Count | Should -Be 1
        @($before | Where-Object { $_.Path -ceq $script:DataId }).Count | Should -Be 1
        $vm = @($before | Where-Object { $_.Path -ceq $script:ShellVmId })[0]
        $vm.UriParameter['$expand'] | Should -BeExactly 'instanceView'
    }

    It 'measures the swap with the injected clock: stop, swap and start, their sum, and the instant that the shell ran the disk' {
        [void](New-WarmShellFake)
        $result = Invoke-WarmShellTestSwap
        $result.StopSeconds | Should -Be 2
        $result.SwapSeconds | Should -Be 22
        $result.StartSeconds | Should -Be 2
        $result.TotalSeconds | Should -Be 26
        $result.DataReadyAt | Should -Be $script:ClockStart.AddSeconds(26)
        $result.DataReadyAt.Kind | Should -Be ([System.DateTimeKind]::Utc)
    }

    It 'returns the canonical measurement restore.warmshell.swap in seconds from the timer, built by New-StageMeasurement' {
        [void](New-WarmShellFake)
        $result = Invoke-WarmShellTestSwap
        @($result.Measurements).Count | Should -Be 1
        $m = $result.Measurements[0]
        $m.name | Should -BeExactly 'restore.warmshell.swap'
        $m.unit | Should -BeExactly 's'
        $m.source | Should -BeExactly 'forge-timer'
        $m.value | Should -Be 26
        $m.observedAt | Should -BeExactly '2026-11-10T20:00:26.0000000Z'
        (@($m.PSObject.Properties.Name) -join ',') | Should -BeExactly 'name,value,unit,source,observedAt'
        $reference = New-StageMeasurement -Name 'restore.warmshell.swap' -Value $m.value -Unit 's' -Source 'forge-timer' -ObservedAt ([datetimeoffset]$script:ClockStart.AddSeconds(26))
        ($m | ConvertTo-Json -Compress) | Should -BeExactly ($reference | ConvertTo-Json -Compress)
    }

    It 'returns an info finding of the category advisory that carries the three numbers and says that it approximates live mount and that the time is measured' {
        [void](New-WarmShellFake)
        $result = Invoke-WarmShellTestSwap
        @($result.Findings).Count | Should -Be 1
        $finding = $result.Findings[0]
        (@($finding.Keys) -join ',') | Should -BeExactly 'id,severity,category,title,resourceRef'
        $finding['id'] | Should -BeExactly 'warm-shell-swap'
        $finding['severity'] | Should -BeExactly 'info'
        $finding['category'] | Should -BeExactly 'advisory'
        $finding['resourceRef'] | Should -BeExactly $script:ShellVmId
        $finding['title'] | Should -BeExactly 'Warm-shell disk swap measured: 26 s from the first request until the shell ran the restored disk (stop 2 s, swap 22 s, start 2 s). This approximates live mount: the restored disks are swapped into a pre-staged VM, and the time is measured, not assumed.'
        $finding['title'] | Should -Match 'approximates live mount'
        $finding['title'] | Should -Match 'measured'
    }

    It 'never claims zero-copy, instant, immediate or live-mount speed in any text that it returns' {
        [void](New-WarmShellFake)
        $result = Invoke-WarmShellTestSwap
        $text = ($result.Findings | ForEach-Object { $_['title'] }) -join ' '
        $text | Should -Not -Match '(?i)zero[- ]?copy|instant|immediate|in-?place mount|no copy|speed'
        $text | Should -Not -Match '(?i)\bat the speed\b'
    }

    It 'writes a number of seconds with a dot and no more than three decimals, whatever the culture' {
        [void](New-WarmShellFake)
        $script:World.PatchSeconds = 20.25
        $previous = [System.Threading.Thread]::CurrentThread.CurrentCulture
        try {
            [System.Threading.Thread]::CurrentThread.CurrentCulture = [cultureinfo]::GetCultureInfo('de-DE')
            $result = Invoke-WarmShellTestSwap
        }
        finally { [System.Threading.Thread]::CurrentThread.CurrentCulture = $previous }
        $result.SwapSeconds | Should -Be 21.25
        $result.TotalSeconds | Should -Be 25.25
        $result.Findings[0]['title'] | Should -BeLike '*swap 21.25 s*'
        $result.Findings[0]['title'] | Should -BeLike 'Warm-shell disk swap measured: 25.25 s*'
    }

    It 'skips the stop step when it is off: no deallocate, and the shell is started when it was stopped' {
        [void](New-WarmShellFake)
        $script:World.Power = 'PowerState/deallocated'
        $result = Invoke-WarmShellTestSwap -Parameter @{ StopBeforeSwap = $false }
        $result.State | Should -BeExactly 'completed'
        (@(Get-WarmShellWrite | ForEach-Object { "$($_.Method) $($_.Path)" })         -join '|') | Should -BeExactly "PATCH $script:ShellVmId|POST $script:ShellVmId/start"
        $result.StopSeconds | Should -Be 0
    }

    It 'sends no deallocate and no start when it is off and the shell runs: the swap is the only write' {
        [void](New-WarmShellFake)
        $result = Invoke-WarmShellTestSwap -Parameter @{ StopBeforeSwap = $false }
        $result.State | Should -BeExactly 'completed'
        (@(Get-WarmShellWrite | ForEach-Object { "$($_.Method) $($_.Path)" }) -join '|') | Should -BeExactly "PATCH $script:ShellVmId"
    }

    It 'sends no deallocate for a shell that is stopped already, although the stop step is on' {
        [void](New-WarmShellFake)
        $script:World.Power = 'PowerState/deallocated'
        $result = Invoke-WarmShellTestSwap
        $result.State | Should -BeExactly 'completed'
        (@(Get-WarmShellWrite | ForEach-Object { "$($_.Method) $($_.Path)" }) -join '|') | Should -BeExactly "PATCH $script:ShellVmId|POST $script:ShellVmId/start"
    }

    It 'swaps with no data disk: an empty list replaces the data disks of the shell' {
        [void](New-WarmShellFake)
        $result = Invoke-WarmShellTestSwap -Disk @($script:OsId)
        $result.State | Should -BeExactly 'completed'
        $patch = @(Get-WarmShellWrite | Where-Object { $_.Method -ceq 'PATCH' })[0]
        @($patch.Body.properties.storageProfile.dataDisks).Count | Should -Be 0
        (ConvertTo-Json -InputObject $patch.Body -Depth 12 -Compress) | Should -Match '"dataDisks":\[\]'
    }

    It 'takes the disks in any order and as ids or objects, and sets the LUN of a data disk from its lun, or the lowest free one in the order of the names' {
        $state = New-WarmShellFake
        $second = ConvertFrom-Json -InputObject (ConvertTo-Json -InputObject $script:World.RestoredData -Depth 20) -AsHashtable
        $second['name'] = 'restored-data-2'
        $second['id'] = "$script:Base/disks/restored-data-2"
        $third = ConvertFrom-Json -InputObject (ConvertTo-Json -InputObject $script:World.RestoredData -Depth 20) -AsHashtable
        $third['name'] = 'restored-data-0'
        $third['id'] = "$script:Base/disks/restored-data-0"
        [void](Set-AzRestRoutes -State $state -Route @(
                @{ Method = 'GET'; Pattern = '/disks/restored-data-2$'; Body = $second }
                @{ Method = 'GET'; Pattern = '/disks/restored-data-0$'; Body = $third }
            ))
        $result = Invoke-WarmShellTestSwap -Disk @([pscustomobject]@{ id = $second['id']; lun = 1 }, $script:DataId, $third['id'], @{ Id = $script:OsId })
        $result.State | Should -BeExactly 'completed'
        $patch = @(Get-WarmShellWrite | Where-Object { $_.Method -ceq 'PATCH' })[0]
        $data = @($patch.Body.properties.storageProfile.dataDisks)
        (@($data | ForEach-Object { "$($_.lun):$(($_.managedDisk.id -split '/')[-1])" }) -join ',') | Should -BeExactly '0:restored-data-0,1:restored-data-2,2:restored-data-1'
    }

    It 'refuses restored disks that cannot be swapped, before any write: <Name>' -ForEach @(
        @{ Name = 'no disk at all'; Disk = @() }
        @{ Name = 'no OS disk'; Disk = @('/subscriptions/00000000-0000-0000-0000-000000000003/resourceGroups/rg-forge-dt-test/providers/Microsoft.Compute/disks/restored-data-1') }
        @{ Name = 'two OS disks'; Disk = @('/subscriptions/00000000-0000-0000-0000-000000000003/resourceGroups/rg-forge-dt-test/providers/Microsoft.Compute/disks/restored-os-0', '/subscriptions/00000000-0000-0000-0000-000000000003/resourceGroups/rg-forge-dt-test/providers/Microsoft.Compute/disks/shell-os') }
        @{ Name = 'the same disk twice'; Disk = @('/subscriptions/00000000-0000-0000-0000-000000000003/resourceGroups/rg-forge-dt-test/providers/Microsoft.Compute/disks/restored-os-0', '/subscriptions/00000000-0000-0000-0000-000000000003/resourceGroups/rg-forge-dt-test/providers/Microsoft.Compute/disks/RESTORED-OS-0') }
        @{ Name = 'a disk that is not an id'; Disk = @('restored-os-0') }
        @{ Name = 'a LUN of 64'; Disk = @('/subscriptions/00000000-0000-0000-0000-000000000003/resourceGroups/rg-forge-dt-test/providers/Microsoft.Compute/disks/restored-os-0', [pscustomobject]@{ id = '/subscriptions/00000000-0000-0000-0000-000000000003/resourceGroups/rg-forge-dt-test/providers/Microsoft.Compute/disks/restored-data-1'; lun = 64 }) }
        @{ Name = 'a negative LUN'; Disk = @('/subscriptions/00000000-0000-0000-0000-000000000003/resourceGroups/rg-forge-dt-test/providers/Microsoft.Compute/disks/restored-os-0', [pscustomobject]@{ id = '/subscriptions/00000000-0000-0000-0000-000000000003/resourceGroups/rg-forge-dt-test/providers/Microsoft.Compute/disks/restored-data-1'; lun = -1 }) }
    ) {
        [void](New-WarmShellFake)
        $caught = Get-WarmShellError { Invoke-WarmShellTestSwap -Disk $Disk }
        $caught.Exception | Should -BeOfType ([System.ArgumentException])
        $caught.Exception.ParamName | Should -BeExactly 'RestoredDisk'
        @(Get-WarmShellWrite).Count | Should -Be 0
    }

    It 'refuses two data disks with the same LUN, and accepts LUNs 0 and 63' {
        $state = New-WarmShellFake
        $second = ConvertFrom-Json -InputObject (ConvertTo-Json -InputObject $script:World.RestoredData -Depth 20) -AsHashtable
        $second['name'] = 'restored-data-2'
        $second['id'] = "$script:Base/disks/restored-data-2"
        [void](Set-AzRestRoutes -State $state -Route @(@{ Method = 'GET'; Pattern = '/disks/restored-data-2$'; Body = $second }))
        $caught = Get-WarmShellError { Invoke-WarmShellTestSwap -Disk @($script:OsId, [pscustomobject]@{ id = $script:DataId; lun = 3 }, [pscustomobject]@{ id = $second['id']; lun = 3 }) }
        $caught.Exception | Should -BeOfType ([System.ArgumentException])
        @(Get-WarmShellWrite).Count | Should -Be 0
        $result = Invoke-WarmShellTestSwap -Disk @($script:OsId, [pscustomobject]@{ id = $script:DataId; lun = 0 }, [pscustomobject]@{ id = $second['id']; lun = 63 })
        $result.State | Should -BeExactly 'completed'
    }

    It 'refuses a time allowed or an interval out of range, before any call: <Name>' -ForEach @(
        @{ Name = 'a time of 0.5 seconds'; Parameter = @{ TimeoutSeconds = 0.5 }; ParamName = 'TimeoutSeconds' }
        @{ Name = 'a time of 86401 seconds'; Parameter = @{ TimeoutSeconds = 86401 }; ParamName = 'TimeoutSeconds' }
        @{ Name = 'a time that is not a number'; Parameter = @{ TimeoutSeconds = [double]::NaN }; ParamName = 'TimeoutSeconds' }
        @{ Name = 'an interval of 0'; Parameter = @{ PollIntervalSeconds = 0 }; ParamName = 'PollIntervalSeconds' }
        @{ Name = 'an interval of 301 seconds'; Parameter = @{ PollIntervalSeconds = 301 }; ParamName = 'PollIntervalSeconds' }
    ) {
        $state = New-WarmShellFake
        $caught = Get-WarmShellError { Invoke-WarmShellTestSwap -Parameter $Parameter }
        $caught.Exception | Should -BeOfType ([System.ArgumentOutOfRangeException])
        $caught.Exception.ParamName | Should -BeExactly $ParamName
        $state.Calls.Count | Should -Be 0
    }

    It 'does not refuse a time of 1 second or one of 86400, and an interval of 300 seconds or a fraction of a second' {
        [void](New-WarmShellFake)
        $short = Invoke-WarmShellTestSwap -Parameter @{ TimeoutSeconds = 1 }
        $short.State | Should -BeExactly 'unavailable'
        $short.Detail | Should -BeExactly 'The warm-shell swap failed in the step stop (timeout). The disks of the shell were not changed.'
        $script:World = New-WarmShellWorld
        [void](New-WarmShellFake)
        (Invoke-WarmShellTestSwap -Parameter @{ TimeoutSeconds = 86400; PollIntervalSeconds = 0.25 }).State | Should -BeExactly 'completed'
        $script:World = New-WarmShellWorld
        [void](New-WarmShellFake)
        (Invoke-WarmShellTestSwap -Parameter @{ PollIntervalSeconds = 300 }).State | Should -BeExactly 'completed'
    }

    It 'waits the interval that it was given and never sleeps past the time that is left' {
        [void](New-WarmShellFake)
        $result = Invoke-WarmShellTestSwap -Parameter @{ PollIntervalSeconds = 2.5 }
        $result.State | Should -BeExactly 'completed'
        foreach ($sleep in $script:Clock.Sleeps) { $sleep | Should -Be 2.5 }
        $result.StopSeconds | Should -Be 5
    }

    It 'leaves no wait to the real clock: it sleeps with the script that it is given' {
        [void](New-WarmShellFake)
        $result = Invoke-WarmShellTestSwap
        $script:Clock.Sleeps.Count | Should -BeGreaterThan 3
        $result.State | Should -BeExactly 'completed'
    }
}

Describe 'Invoke-WarmShellSwap, a swap that fails.' {
    BeforeEach { Reset-WarmShellTest }

    It 'puts the original OS disk back when the shell never runs the restored disk (the time runs out in the start step), and says unavailable(engine-error)' {
        [void](New-WarmShellFake)
        $script:World.StartMode = 'never'
        $result = Invoke-WarmShellTestSwap -Parameter @{ TimeoutSeconds = 100; PollIntervalSeconds = 10 }
        $result.State | Should -BeExactly 'unavailable'
        $result.Reason | Should -BeExactly 'engine-error'
        $result.Step | Should -BeExactly 'start'
        $result.Detail | Should -BeExactly 'The warm-shell swap failed in the step start (timeout). The original OS disk is attached again.'
        $result.Reattached | Should -BeTrue
        $script:World.Vm.properties.storageProfile.osDisk.managedDisk.id | Should -BeExactly $script:ShellOsId
        @($script:World.Vm.properties.storageProfile.dataDisks).Count | Should -Be 0
        $revert = @(Get-WarmShellWrite | Where-Object { $_.Method -ceq 'PATCH' })[1]
        (ConvertTo-Json -InputObject $revert.Body -Depth 12 -Compress) | Should -Match '"dataDisks":\[\]'
        @($result.Measurements).Count | Should -Be 0
        @($result.Findings).Count | Should -Be 0
        $result.DataReadyAt | Should -BeNullOrEmpty
        (@(Get-WarmShellWrite | ForEach-Object { "$($_.Method) $(($_.Path -split '/')[-1])" }) -join '|') | Should -BeExactly 'POST deallocate|PATCH vm-warm-shell|POST start|PATCH vm-warm-shell'
    }

    It 'sends the original storage profile back as it read it: the disk, its caching and the data disks that the shell had' {
        [void](New-WarmShellFake)
        $script:World.Vm.properties.storageProfile['dataDisks'] = @(@{ lun = 5; name = 'shell-data'; createOption = 'Attach'; caching = 'None'; managedDisk = @{ id = "$script:Base/disks/shell-data" } })
        $script:World.StartMode = 'never'
        $result = Invoke-WarmShellTestSwap -Parameter @{ TimeoutSeconds = 50; PollIntervalSeconds = 10 }
        $result.Reattached | Should -BeTrue
        $revert = @(Get-WarmShellWrite | Where-Object { $_.Method -ceq 'PATCH' })[1]
        $os = $revert.Body.properties.storageProfile.osDisk
        $os.managedDisk.id | Should -BeExactly $script:ShellOsId
        $os.caching | Should -BeExactly 'ReadWrite'
        $os.createOption | Should -BeExactly 'Attach'
        $data = @($revert.Body.properties.storageProfile.dataDisks)
        $data.Count | Should -Be 1
        $data[0].lun | Should -Be 5
        $data[0].managedDisk.id | Should -BeExactly "$script:Base/disks/shell-data"
    }

    It 'puts the original disk back when the service reports that the update failed' {
        [void](New-WarmShellFake)
        $script:World.FailedPatch = $true
        $result = Invoke-WarmShellTestSwap
        $result.State | Should -BeExactly 'unavailable'
        $result.Step | Should -BeExactly 'swap'
        $result.Detail | Should -BeExactly 'The warm-shell swap failed in the step swap (InvalidOperationException). The original OS disk is attached again.'
        $result.Reattached | Should -BeTrue
        $script:World.Vm.properties.storageProfile.osDisk.managedDisk.id | Should -BeExactly $script:ShellOsId
        $script:World.Patches | Should -Be 2
    }

    It 'records that the original disk could not be put back when the service refuses the second PATCH too' {
        $state = New-WarmShellFake
        [void](Set-AzRestRoutes -State $state -Route @(@{ Method = 'PATCH'; Pattern = '/virtualMachines/vm-warm-shell$'; Fail = @{ Status = 400; Code = 'InvalidParameter' } }))
        $result = Invoke-WarmShellTestSwap
        $result.State | Should -BeExactly 'unavailable'
        $result.Reason | Should -BeExactly 'engine-error'
        $result.Step | Should -BeExactly 'swap'
        $result.Reattached | Should -BeFalse
        $result.Detail | Should -BeExactly 'The warm-shell swap failed in the step swap (ScanAzRestFailed). The original OS disk could not be put back; check the shell.'
        @(Get-WarmShellWrite | Where-Object { $_.Method -ceq 'PATCH' }).Count | Should -Be 2
    }

    It 'changes nothing when the stop step fails: no PATCH, and Reattached is null because nothing was changed' {
        [void](New-WarmShellFake)
        $script:World.DeallocMode = 'never'
        $result = Invoke-WarmShellTestSwap -Parameter @{ TimeoutSeconds = 30; PollIntervalSeconds = 10 }
        $result.State | Should -BeExactly 'unavailable'
        $result.Step | Should -BeExactly 'stop'
        $result.Detail | Should -BeExactly 'The warm-shell swap failed in the step stop (timeout). The disks of the shell were not changed.'
        $result.Reattached | Should -BeNullOrEmpty
        @(Get-WarmShellWrite | Where-Object { $_.Method -ceq 'PATCH' }).Count | Should -Be 0
        $script:World.Vm.properties.storageProfile.osDisk.managedDisk.id | Should -BeExactly $script:ShellOsId
    }

    It 'runs out of time at the limit and not before: a wait never passes the time that is left' {
        [void](New-WarmShellFake)
        $script:World.DeallocMode = 'never'
        [void](Invoke-WarmShellTestSwap -Parameter @{ TimeoutSeconds = 25; PollIntervalSeconds = 10 })
        (@($script:Clock.Sleeps | ForEach-Object { $_.ToString([cultureinfo]::InvariantCulture) }) -join ',') | Should -BeExactly '10,10,5'
    }

    It 'says unavailable(engine-error) with the type of the error and never its message when a read fails' {
        $state = New-WarmShellFake
        $script:World.StartMode = 'normal'
        [void](Set-AzRestRoutes -State $state -Route @(@{ Method = 'POST'; Pattern = '/virtualMachines/vm-warm-shell/start$'; Fail = @{ Status = 409; Code = 'OperationNotAllowed'; Message = 'a secret message that must not be kept' } }))
        $result = Invoke-WarmShellTestSwap
        $result.State | Should -BeExactly 'unavailable'
        $result.Step | Should -BeExactly 'start'
        $result.Detail | Should -BeExactly 'The warm-shell swap failed in the step start (ScanAzRestFailed). The original OS disk is attached again.'
        $result.Detail | Should -Not -BeLike '*secret*'
        $result.Reattached | Should -BeTrue
    }

    It 'lets the refusal of the choke point reach the caller when the shell is outside the twin group, and sends no write: <Name>' -ForEach @(
        @{ Name = 'another group'; Vm = '/subscriptions/00000000-0000-0000-0000-000000000003/resourceGroups/rg-other/providers/Microsoft.Compute/virtualMachines/vm-warm-shell' }
        @{ Name = 'the source group'; Vm = '/subscriptions/00000000-0000-0000-0000-000000000003/resourceGroups/rg-forge-cell-src/providers/Microsoft.Compute/virtualMachines/vm-warm-shell' }
        @{ Name = 'another subscription'; Vm = '/subscriptions/00000000-0000-0000-0000-000000000002/resourceGroups/rg-forge-dt-test/providers/Microsoft.Compute/virtualMachines/vm-warm-shell' }
    ) {
        $state = New-WarmShellFake
        $caught = Get-WarmShellError { Invoke-WarmShellTestSwap -Shell $Vm }
        $caught | Should -Not -BeNullOrEmpty
        $caught.FullyQualifiedErrorId | Should -BeExactly 'TwinWriteRefused'
        @($state.Calls | Where-Object { $_.Method -cne 'GET' }).Count | Should -Be 0
        $script:World.Vm.properties.storageProfile.osDisk.managedDisk.id | Should -BeExactly $script:ShellOsId
    }

    It 'lets the refusal reach the caller also when the stop step is off, because the PATCH is refused' {
        $state = New-WarmShellFake
        $vm = '/subscriptions/00000000-0000-0000-0000-000000000003/resourceGroups/rg-other/providers/Microsoft.Compute/virtualMachines/vm-warm-shell'
        $caught = Get-WarmShellError { Invoke-WarmShellTestSwap -Shell $vm -Parameter @{ StopBeforeSwap = $false } }
        $caught.FullyQualifiedErrorId | Should -BeExactly 'TwinWriteRefused'
        @($state.Calls | Where-Object { $_.Method -cne 'GET' }).Count | Should -Be 0
    }

    It 'lets a passed deadline of the context reach the caller: it is not an engine error and the provider turns it into a timeout' {
        $state = New-WarmShellFake
        $context = Get-WarmShellContext
        $context.DeadlineUtc = [datetime]::UtcNow.AddHours(-1)
        $caught = Get-WarmShellError { Invoke-WarmShellTestSwap -Context $context }
        $caught | Should -Not -BeNullOrEmpty
        $caught.FullyQualifiedErrorId | Should -BeExactly 'ScanDeadlineExceeded'
        $state.Calls.Count | Should -Be 0
    }

    It 'lets the deadline of the context reach the caller in the middle of a swap, and does not try to put the disk back after it' {
        [void](New-WarmShellFake)
        $script:Context = Get-WarmShellContext
        $script:Context.DeadlineUtc = [datetime]::UtcNow.AddMinutes(10)
        $script:World.StartMode = 'never'
        $now = {
            $script:Clock.Reads = $script:Clock.Reads + 1
            if ($script:Clock.Now -gt $script:ClockStart.AddSeconds(60)) { $script:Context.DeadlineUtc = [datetime]::UtcNow.AddHours(-1) }
            $script:Clock.Now
        }
        $caught = Get-WarmShellError { Invoke-WarmShellTestSwap -Context $script:Context -Parameter @{ NowScript = $now; TimeoutSeconds = 600; PollIntervalSeconds = 10 } }
        $caught.FullyQualifiedErrorId | Should -BeExactly 'ScanDeadlineExceeded'
        @(Get-WarmShellWrite | Where-Object { $_.Method -ceq 'PATCH' }).Count | Should -Be 1
    }
}

Describe 'Invoke-WarmShellSwap, a restored disk that is not a disk of the twin group or that a machine holds.' {
    BeforeEach { Reset-WarmShellTest }

    It 'refuses a restored disk outside the twin group before any write, and reads nothing of it: <Name>' -ForEach $script:OutsideDiskCase {
        $state = New-WarmShellFake
        $caught = Get-WarmShellError { Invoke-WarmShellTestSwap -Disk $Disk }
        $caught | Should -BeOfType ([System.Management.Automation.ErrorRecord]) -Because 'the swap would put a disk of another group under the shell and boot from it, and the call returned instead'
        $caught.Exception | Should -BeOfType ([System.ArgumentException])
        $caught.Exception.ParamName | Should -BeExactly 'RestoredDisk'
        @(Get-WarmShellWrite).Count | Should -Be 0
        $script:World.Patches | Should -Be 0
        @($state.Calls | Where-Object { $_.Path -ceq $Refused }).Count | Should -Be 0 -Because 'the scope is judged before the disk is read'
        $script:World.Vm.properties.storageProfile.osDisk.managedDisk.id | Should -BeExactly $script:ShellOsId
        $state.Violations.Count | Should -Be 0
    }

    It 'refuses a restored disk that a machine holds before any write: <Name>' -ForEach $script:HeldDiskCase {
        $state = New-WarmShellFake
        if ($Slot -ceq 'os') { $script:World.RestoredOs['managedBy'] = $ManagedBy } else { $script:World.RestoredData['managedBy'] = $ManagedBy }
        $caught = Get-WarmShellError { Invoke-WarmShellTestSwap }
        $caught | Should -BeOfType ([System.Management.Automation.ErrorRecord]) -Because 'a disk that a machine holds cannot be swapped under the shell, and the call returned instead'
        $caught.Exception | Should -BeOfType ([System.ArgumentException])
        $caught.Exception.ParamName | Should -BeExactly 'RestoredDisk'
        @(Get-WarmShellWrite).Count | Should -Be 0
        $script:World.Patches | Should -Be 0
        $script:World.Vm.properties.storageProfile.osDisk.managedDisk.id | Should -BeExactly $script:ShellOsId
        $state.Violations.Count | Should -Be 0
    }

    It 'does not name the disk in the message of its refusal' {
        [void](New-WarmShellFake)
        $caught = Get-WarmShellError { Invoke-WarmShellTestSwap -Disk @("/subscriptions/00000000-0000-0000-0000-000000000003/resourceGroups/rg-forge-cell-src/providers/Microsoft.Compute/disks/restored-os-0", $script:DataId) }
        $caught | Should -BeOfType ([System.Management.Automation.ErrorRecord]) -Because 'the disk of the source group has to be refused, and the call returned instead'
        $caught.Exception.Message | Should -Not -BeLike '*restored-os-0*'
        $caught.Exception.Message | Should -Not -BeLike '*rg-forge-cell-src*'
    }

    It 'refuses a restored disk whose read answers nothing before any write, and does not name the disk in the message: <Name>' -ForEach @(
        @{ Name = 'the OS disk'; Slot = 'os' }
        @{ Name = 'a data disk'; Slot = 'data' }
    ) {
        $state = New-WarmShellFake
        $unknown = "$script:Base/disks/restored-unknown-9"
        $disk = $(if ($Slot -ceq 'os') { @($unknown, $script:DataId) } else { @($script:OsId, $unknown) })
        $caught = Get-WarmShellError { Invoke-WarmShellTestSwap -Disk $disk }
        $caught | Should -BeOfType ([System.Management.Automation.ErrorRecord]) -Because 'a read that answers nothing rules out no machine, and the swap went on with the disk'
        $caught.Exception | Should -BeOfType ([System.ArgumentException])
        $caught.Exception.ParamName | Should -BeExactly 'RestoredDisk'
        $caught.Exception.Message | Should -BeLike '*answered nothing*'
        $caught.Exception.Message | Should -Not -BeLike '*restored-unknown-9*'
        @(Get-WarmShellWrite).Count | Should -Be 0
        $script:World.Patches | Should -Be 0
        $script:World.Vm.properties.storageProfile.osDisk.managedDisk.id | Should -BeExactly $script:ShellOsId
        $state.Violations.Count | Should -Be 0
    }

    It 'still swaps the unattached disks of the twin group, the group written in capitals, and a managedBy that is an empty text' {
        [void](New-WarmShellFake)
        $script:World.RestoredData['managedBy'] = ''
        $result = Invoke-WarmShellTestSwap -Disk @(($script:OsId.Replace('rg-forge-dt-test', 'RG-FORGE-DT-TEST')), $script:DataId)
        $result.State | Should -BeExactly 'completed'
        @(Get-WarmShellWrite).Count | Should -Be 3
    }
}

Describe 'Invoke-WarmShellSwap, the rules of the module.' {
    BeforeEach { Reset-WarmShellTest }

    It 'accepts the shell as the object that Find-WarmShell returned' {
        [void](New-WarmShellFake)
        $found = Find-WarmShell -Context (Get-WarmShellContext) -RestoredDisk $script:OsId -Mode 'require'
        $result = Invoke-WarmShellTestSwap -Shell $found.Shell
        $result.State | Should -BeExactly 'completed'
        $result.ShellId | Should -BeExactly $script:ShellVmId
    }

    It 'refuses a shell that is not the id of a VM, before any call' {
        $state = New-WarmShellFake
        $caught = Get-WarmShellError { Invoke-WarmShellTestSwap -Shell $script:OsId }
        $caught.Exception.ParamName | Should -BeExactly 'Shell'
        $state.Calls.Count | Should -Be 0
    }

    It 'refuses a shell that has no managed OS disk to put back, before any write' {
        [void](New-WarmShellFake)
        $script:World.Vm.properties.storageProfile.osDisk.Remove('managedDisk')
        $caught = Get-WarmShellError { Invoke-WarmShellTestSwap }
        $caught.Exception.ParamName | Should -BeExactly 'Shell'
        @(Get-WarmShellWrite).Count | Should -Be 0
    }

    It 'writes no tag and names no role in anything that it sends: the body holds only the storage profile' {
        [void](New-WarmShellFake)
        [void](Invoke-WarmShellTestSwap)
        foreach ($call in (Get-WarmShellWrite)) {
            if ($null -eq $call.Body) { continue }
            (ConvertTo-Json -InputObject $call.Body -Depth 12) | Should -Not -Match '(?i)tags|role'
        }
    }

    It 'exports Find-WarmShell and Invoke-WarmShellSwap and nothing else' {
        $module = Get-Module -Name RestoreWarmShell
        (@($module.ExportedFunctions.Keys | Sort-Object) -join ',') | Should -BeExactly 'Find-WarmShell,Invoke-WarmShellSwap'
    }

    It 'reads the role tag and never writes it: no key of the role is written in the module, and no tag at all' {
        $tokens = $null
        $errors = $null
        $tree = [System.Management.Automation.Language.Parser]::ParseFile($script:ModulePath, [ref]$tokens, [ref]$errors)
        $errors.Count | Should -Be 0
        $key = 'forge' + '-role'
        $text = [System.IO.File]::ReadAllText($script:ModulePath)
        ([regex]::Matches($text, [regex]::Escape($key))).Count | Should -Be 1
        $line = @($text -split "`r?`n" | Where-Object { $_.Contains($key) })[0]
        $line | Should -Match ([regex]::Escape("[string]::Equals(`$pair.Name, '$key', [System.StringComparison]::Ordinal)"))
        @($tree.FindAll({ param($node) $node -is [System.Management.Automation.Language.AssignmentStatementAst] -and $node.Left -isnot [System.Management.Automation.Language.VariableExpressionAst] -and $node.Left.Extent.Text -match 'tags' }, $true)).Count | Should -Be 0
        @($tree.FindAll({ param($node) $node -is [System.Management.Automation.Language.StringConstantExpressionAst] -and $node.Value -ceq 'tags' }, $true)).Count | Should -Be 1
    }

    It 'sends nothing but the three writes and calls nothing else of Azure: no REST function of the Backup door, no az, no removal' {
        $tokens = $null
        $errors = $null
        $tree = [System.Management.Automation.Language.Parser]::ParseFile($script:ModulePath, [ref]$tokens, [ref]$errors)
        $command = @($tree.FindAll({ param($node) $node -is [System.Management.Automation.Language.CommandAst] }, $true) | ForEach-Object { $_.GetCommandName() } | Where-Object { $null -ne $_ })
        @($command | Where-Object { $_ -match '^(Invoke-(AzureBackupRest|ScanAzRest|RestMethod|WebRequest|Expression)|az|Remove-.*|Stop-.*)$' }) | Should -BeNullOrEmpty
        $text = @($tree.FindAll({ param($node) $node -is [System.Management.Automation.Language.StringConstantExpressionAst] }, $true) | ForEach-Object { $_.Value })
        @($text | Where-Object { $_ -match '(?i)^DELETE$|cancel' }) | Should -BeNullOrEmpty
        $method = @($tree.FindAll({ param($node) $node -is [System.Management.Automation.Language.CommandAst] -and $node.GetCommandName() -ceq 'Invoke-TwinResourceRest' }, $true) | ForEach-Object {
                $element = $_.CommandElements
                for ($at = 0; $at -lt $element.Count - 1; $at++) { if ($element[$at] -is [System.Management.Automation.Language.CommandParameterAst] -and $element[$at].ParameterName -ceq 'Method') { $element[$at + 1].Extent.Text } }
            })
        (@($method | Sort-Object -Unique) -join ',') | Should -BeExactly "'GET','PATCH','POST'"
    }

    It 'holds no api-version date and no api-version parameter: every version comes from the module of the doors' {
        $text = [System.IO.File]::ReadAllText($script:ModulePath)
        $text | Should -Not -Match 'api-version\s*='
        $text | Should -Not -Match '[0-9]{4}-[0-9]{2}-[0-9]{2}'
    }

    It 'holds no GUID: a role, a subscription or an id is never written in the module' {
        $text = [System.IO.File]::ReadAllText($script:ModulePath)
        $text | Should -Not -Match '[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12}'
    }
}
