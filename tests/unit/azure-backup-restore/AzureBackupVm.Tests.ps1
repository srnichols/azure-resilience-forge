#Requires -Version 7.4
#Requires -Modules Pester

# the restore provider azure-backup-vm (src/scripts/dr-pipeline/stage-modules/restore/azure-backup-vm.ps1). What it guards: the options (a
# word that is not one of the list, a replace or an original location is refused before any call and the message never repeats the value), the pre-flight
# (nine checks in a fixed order, reads only, zero writes), the restore (the refs are recorded before the call that creates their resource, in the order vm,
# network-interface, staging storage-account, restored-disk-set; requestedAt is read once before the one restore request and the jobId follows it; the run
# tags come whole from Get-ForgeRunTag; the NIC has no public IP; the VM is created with createOption Attach), the end of a call (the try whose finally
# calls Invoke-RestoreCleanup: a complete restore removes the staging account only and hands the vm, network-interface and restored-disk-set refs over; any
# other end removes what this call created), the failures (a job that failed or was cancelled, a deadline, a warning, a lost trigger response, two restore
# jobs, a removal that fails), the idempotent second call and the restore-provider-result result with its conversion to the stage-result contract. The cloud is the fake az of
# tests/azure-backup-restore/_common.ps1 behind the real Invoke-ScanAzRest: the real doors, the real executor and the real handlers run. Nothing reaches
# Azure: a shim az that exits 9 stands first on the PATH, and the suite never starts a live call.

# The replies of the fake az run under the provider script, where a $script: variable is the scope of that script and not of this file: the state of the fake cloud is
# the one global variable VmTestCloud, set by Initialize-VmCloud and removed in the AfterAll. The helpers named Start-, Update- and the like only build objects in memory.
[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSAvoidGlobalVars', '', Justification = 'The replies of the fake az run under the provider script, where only a global variable reaches the state of the test.')]
[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'The helpers of the test build objects and routes in memory.')]
param()

BeforeDiscovery {
    $script:BadOptionCase = @(
        @{ Name = 'no sourceVmId'; Override = @{ sourceVmId = $null }; Member = 'sourceVmId'; Leak = $null }
        @{ Name = 'a sourceVmId that is a disk'; Override = @{ sourceVmId = '/subscriptions/00000000-0000-0000-0000-000000000003/resourceGroups/rg-source/providers/Microsoft.Compute/disks/diskleak1' }; Member = 'sourceVmId'; Leak = 'diskleak1' }
        @{ Name = 'a sourceVmId that is a number'; Override = @{ sourceVmId = 5 }; Member = 'sourceVmId'; Leak = $null }
        @{ Name = 'no vaultId'; Override = @{ vaultId = $null }; Member = 'vaultId'; Leak = $null }
        @{ Name = 'a vaultId of a Backup vault'; Override = @{ vaultId = '/subscriptions/00000000-0000-0000-0000-000000000003/resourceGroups/rg-vault/providers/Microsoft.DataProtection/backupVaults/bvleak1' }; Member = 'vaultId'; Leak = 'bvleak1' }
        @{ Name = 'vmCreation replace'; Override = @{ vmCreation = 'replace' }; Member = 'vmCreation'; Leak = 'replace' }
        @{ Name = 'vmCreation original-location'; Override = @{ vmCreation = 'original-location' }; Member = 'vmCreation'; Leak = 'original-location' }
        @{ Name = 'vmCreation OriginalLocation'; Override = @{ vmCreation = 'OriginalLocation' }; Member = 'vmCreation'; Leak = 'OriginalLocation' }
        @{ Name = 'vmCreation in capitals'; Override = @{ vmCreation = 'ATTACH' }; Member = 'vmCreation'; Leak = 'ATTACH' }
        @{ Name = 'vmCreation as a list'; Override = @{ vmCreation = @('attach') }; Member = 'vmCreation'; Leak = $null }
        @{ Name = 'stagingProfile open'; Override = @{ stagingProfile = 'openleak' }; Member = 'stagingProfile'; Leak = 'openleak' }
        @{ Name = 'stagingProfile in capitals'; Override = @{ stagingProfile = 'Closed' }; Member = 'stagingProfile'; Leak = 'Closed' }
        @{ Name = 'restoreIdentity managed'; Override = @{ restoreIdentity = 'managedleak' }; Member = 'restoreIdentity'; Leak = 'managedleak' }
        @{ Name = 'a diskEncryptionSetId that is a vault'; Override = @{ diskEncryptionSetId = '/subscriptions/00000000-0000-0000-0000-000000000003/resourceGroups/rg-vault/providers/Microsoft.RecoveryServices/vaults/desleak1' }; Member = 'diskEncryptionSetId'; Leak = 'desleak1' }
        @{ Name = 'a subnetId of another network'; Override = @{ subnetId = '/subscriptions/00000000-0000-0000-0000-000000000003/resourceGroups/rg-other/providers/Microsoft.Network/virtualNetworks/vnet-other/subnets/snetleak1' }; Member = 'subnetId'; Leak = 'snetleak1' }
        @{ Name = 'a subnetId that is a number'; Override = @{ subnetId = 7 }; Member = 'subnetId'; Leak = $null }
        @{ Name = 'timeoutMinutes 0'; Override = @{ timeoutMinutes = 0 }; Member = 'timeoutMinutes'; Leak = $null }
        @{ Name = 'timeoutMinutes 1441'; Override = @{ timeoutMinutes = 1441 }; Member = 'timeoutMinutes'; Leak = '1441' }
        @{ Name = 'timeoutMinutes as text'; Override = @{ timeoutMinutes = '60leak' }; Member = 'timeoutMinutes'; Leak = '60leak' }
        @{ Name = 'timeoutMinutes a fraction'; Override = @{ timeoutMinutes = 1.5 }; Member = 'timeoutMinutes'; Leak = $null }
        @{ Name = 'propagationBudgetSeconds 0'; Override = @{ propagationBudgetSeconds = 0 }; Member = 'propagationBudgetSeconds'; Leak = $null }
        @{ Name = 'propagationBudgetSeconds 3601'; Override = @{ propagationBudgetSeconds = 3601 }; Member = 'propagationBudgetSeconds'; Leak = '3601' }
        @{ Name = 'a recoveryPoint that is text'; Override = @{ recoveryPoint = 'pointleak' }; Member = 'recoveryPoint'; Leak = 'pointleak' }
        @{ Name = 'a recoveryPoint whose id is a number'; Override = @{ recoveryPoint = @{ id = 5 } }; Member = 'recoveryPoint'; Leak = $null }
    )

    $script:FailureCase = @(
        @{ Name = 'the restore job failed'; Setting = @{ JobStatus = 'Failed' }; Reason = 'engine-error'; Detail = 'UserErrorVmRestoreFailed'; Kind = @('vm', 'network-interface', 'storage-account', 'restored-disk-set'); Post = 1; Finding = $null }
        @{ Name = 'the restore job was cancelled'; Setting = @{ JobStatus = 'Cancelled' }; Reason = 'engine-error'; Detail = 'Cancelled'; Kind = @('vm', 'network-interface', 'storage-account', 'restored-disk-set'); Post = 1; Finding = $null }
        @{ Name = 'the deadline passes while the job still runs'; Setting = @{ JobStatus = 'InProgress'; DeadlineAfterTrigger = 3 }; Reason = 'timeout'; Detail = 'deadline'; Kind = @('vm', 'network-interface', 'storage-account', 'restored-disk-set'); Post = 1; Finding = $null }
        @{ Name = 'the staging account does not become ready'; Setting = @{ StagingState = 'Failed' }; Reason = 'staging-storage'; Detail = 'staging'; Kind = @('vm', 'network-interface', 'storage-account'); Post = 0; Finding = $null }
        @{ Name = 'the response of the trigger is lost and no restore job can be found'; Setting = @{ JobListed = $false }; Reason = 'engine-error'; Detail = 'job'; Kind = @('vm', 'network-interface', 'storage-account', 'restored-disk-set'); Post = 1; Finding = 'trigger-response-lost' }
        @{ Name = 'two restore jobs started after the request'; Setting = @{ ExtraJob = $true }; Reason = 'engine-error'; Detail = 'job'; Kind = @('vm', 'network-interface', 'storage-account', 'restored-disk-set'); Post = 1; Finding = 'restore-job-ambiguous' }
        @{ Name = 'the one restore job that started after the request names another machine'; Setting = @{ JobEntity = 'vm-other-02' }; Reason = 'engine-error'; Detail = 'job'; Kind = @('vm', 'network-interface', 'storage-account', 'restored-disk-set'); Post = 1; Finding = 'trigger-response-lost' }
        @{ Name = 'the one restore job that started after the request names no machine'; Setting = @{ JobEntity = $null }; Reason = 'engine-error'; Detail = 'job'; Kind = @('vm', 'network-interface', 'storage-account', 'restored-disk-set'); Post = 1; Finding = 'trigger-response-lost' }
        @{ Name = 'the restore made no disk'; Setting = @{ DiskCreated = $false }; Reason = 'engine-error'; Detail = 'disk'; Kind = @('vm', 'network-interface', 'storage-account', 'restored-disk-set'); Post = 1; Finding = $null }
        @{ Name = 'the restore made two OS disks'; Setting = @{ TwoOsDisks = $true }; Reason = 'engine-error'; Detail = 'OS disk'; Kind = @('vm', 'network-interface', 'storage-account', 'restored-disk-set'); Post = 1; Finding = $null }
        @{ Name = 'the network interface does not become ready'; Setting = @{ NicState = 'Failed' }; Reason = 'engine-error'; Detail = 'network interface'; Kind = @('vm', 'network-interface', 'storage-account', 'restored-disk-set'); Post = 1; Finding = $null }
        @{ Name = 'the virtual machine does not become ready'; Setting = @{ VmState = 'Failed' }; Reason = 'engine-error'; Detail = 'virtual machine'; Kind = @('vm', 'network-interface', 'storage-account', 'restored-disk-set'); Post = 1; Finding = $null }
    )

    $script:PreflightCase = @(
        @{ Name = 'no recovery point is named and the vault does not list the item'; Setting = @{}; Override = @{ recoveryPoint = $null }; Check = 'retention'; Reason = 'protected-item-not-found' }
        @{ Name = 'the recovery point is of another virtual machine'; Setting = @{}; Override = @{ recoveryPoint = @{ id = '/subscriptions/00000000-0000-0000-0000-000000000003/resourceGroups/rg-vault/providers/Microsoft.RecoveryServices/vaults/rsv-test-01/backupFabrics/Azure/protectionContainers/IaasVMContainer;iaasvmcontainerv2;rg-source;vm-other-02/protectedItems/VM;iaasvmcontainerv2;rg-source;vm-other-02/recoveryPoints/1' } }; Check = 'retention'; Reason = 'recovery-point-of-another-vm' }
        @{ Name = 'the recovery point id is not a point of the vault'; Setting = @{}; Override = @{ recoveryPoint = @{ id = '/subscriptions/00000000-0000-0000-0000-000000000003/resourceGroups/rg-vault/providers/Microsoft.RecoveryServices/vaults/rsv-other-01/backupFabrics/Azure/protectionContainers/c1/protectedItems/VM;iaasvmcontainerv2;rg-source;vm-source-01/recoveryPoints/1' } }; Check = 'retention'; Reason = 'recovery-point-invalid' }
        @{ Name = 'the recovery point id is blank (white space only: VM keeps the word of its shape rule)'; Setting = @{}; Override = @{ recoveryPoint = @{ id = '   ' } }; Check = 'retention'; Reason = 'recovery-point-invalid' }
        @{ Name = 'the recovery point is gone (404)'; Setting = @{ PointMissing = $true }; Override = @{}; Check = 'retention'; Reason = 'recovery-point-not-found' }
        @{ Name = 'the caller cannot restore in the vault'; Setting = @{ Permission = @('Microsoft.RecoveryServices/Vaults/read') }; Override = @{}; Check = 'role'; Reason = 'action-not-granted' }
        @{ Name = 'the permissions cannot be read'; Setting = @{ PermissionFail = $true }; Override = @{}; Check = 'role'; Reason = 'probe-unavailable' }
        @{ Name = 'the custom role of the vault identity is not defined'; Setting = @{ VaultIdentity = $true; RoleDefined = $false }; Override = @{ stagingProfile = 'closed'; restoreIdentity = 'vault-system-identity' }; Check = 'role'; Reason = 'custom-role-missing' }
        @{ Name = 'the size is not in the list of the region'; Setting = @{ SkuName = 'Standard_Other' }; Override = @{}; Check = 'quota'; Reason = 'sku-unknown' }
        @{ Name = 'the size is restricted in the region'; Setting = @{ SkuRestricted = $true }; Override = @{}; Check = 'quota'; Reason = 'sku-restricted' }
        @{ Name = 'the point does not say the size'; Setting = @{ VmSize = '' }; Override = @{}; Check = 'quota'; Reason = 'vm-size-unknown' }
        @{ Name = 'the regional cores are used up'; Setting = @{ UsageLimit = 3; UsageCurrent = 2 }; Override = @{}; Check = 'quota'; Reason = 'quota-insufficient-cores' }
        @{ Name = 'the family cores are used up'; Setting = @{ FamilyLimit = 3; FamilyCurrent = 2 }; Override = @{}; Check = 'quota'; Reason = 'quota-insufficient-family' }
        @{ Name = 'the vault is in another region than the twin'; Setting = @{ VaultLocation = 'eastus' }; Override = @{}; Check = 'region'; Reason = 'region-mismatch' }
        @{ Name = 'the twin group does not exist'; Setting = @{ GroupMissing = $true }; Override = @{}; Check = 'target-group'; Reason = 'group-not-found' }
        @{ Name = 'the twin network has no compute subnet'; Setting = @{ SubnetName = @('snet-data') }; Override = @{}; Check = 'target-vnet'; Reason = 'subnet-unresolved' }
        @{ Name = 'the twin network has two compute subnets'; Setting = @{ SubnetName = @('a-compute', 'b-compute') }; Override = @{}; Check = 'target-vnet'; Reason = 'subnet-ambiguous' }
        @{ Name = 'the only subnet has compute at the start of its name and not at the end'; Setting = @{ SubnetName = @('compute-snet') }; Override = @{}; Check = 'target-vnet'; Reason = 'subnet-unresolved' }
        @{ Name = 'the source is encrypted and no disk encryption set is given'; Setting = @{ Encrypted = $true }; Override = @{}; Check = 'key-access'; Reason = 'no-proof' }
        @{ Name = 'the source does not say whether it is encrypted'; Setting = @{ EncryptedUnknown = $true }; Override = @{}; Check = 'key-access'; Reason = 'no-proof' }
        @{ Name = 'the closed profile needs the identity of the vault and the vault has none (auto)'; Setting = @{ VaultIdentity = $false }; Override = @{ stagingProfile = $null; restoreIdentity = $null }; Check = 'vault-identity'; Reason = 'no-system-identity' }
        @{ Name = 'the identity of the vault is asked for and the vault has none'; Setting = @{ VaultIdentity = $false }; Override = @{ restoreIdentity = 'vault-system-identity' }; Check = 'vault-identity'; Reason = 'no-system-identity' }
        @{ Name = 'the vault has an identity of the user-assigned type only'; Setting = @{ VaultIdentity = $true; VaultIdentityType = 'UserAssigned' }; Override = @{ stagingProfile = $null; restoreIdentity = $null }; Check = 'vault-identity'; Reason = 'no-system-identity' }
        @{ Name = 'the closed profile is asked for with the caller as the identity'; Setting = @{ VaultIdentity = $true }; Override = @{ stagingProfile = 'closed'; restoreIdentity = 'caller' }; Check = 'staging-storage'; Reason = 'closed-needs-vault-identity' }
    )

    # The custom role of the vault identity as the roleDefinitions read can answer it, and what the provider says about it: the rule and the words of azure-backup-disk. Case: the
    # answer that Get-VmRoleSetting builds; Reason: the reason of the check role. The first four are no custom role that can be taken, the next ones hold what the role helper refuses (a star, a write of
    # Microsoft.Authorization), the last ones hold what it cannot read (no action, an entry that is not a provider operation) or an id that is not a role definition of the twin subscription.
    $script:RoleCase = @(
        @{ Name = 'no role definition of the name of the custom role'; Case = 'roledef-empty'; Reason = 'custom-role-missing' }
        @{ Name = 'only a role definition of another name'; Case = 'roledef-other-name'; Reason = 'custom-role-missing' }
        @{ Name = 'a role definition of the name that has no id'; Case = 'roledef-no-id'; Reason = 'custom-role-missing' }
        @{ Name = 'two role definitions of that name'; Case = 'roledef-two'; Reason = 'custom-role-ambiguous' }
        @{ Name = 'a custom role with the action *'; Case = 'roledef-star'; Reason = 'role-definition-privileged' }
        @{ Name = 'a custom role with a star for one provider'; Case = 'roledef-provider-star'; Reason = 'role-definition-privileged' }
        @{ Name = 'a custom role with the star read of Microsoft.Authorization'; Case = 'roledef-auth-star-read'; Reason = 'role-definition-privileged' }
        @{ Name = 'a custom role that writes a lock'; Case = 'roledef-lock-write'; Reason = 'role-definition-privileged' }
        @{ Name = 'a custom role that deletes a lock'; Case = 'roledef-lock-delete'; Reason = 'role-definition-privileged' }
        @{ Name = 'a custom role that writes role assignments'; Case = 'roledef-assignment-write'; Reason = 'role-definition-privileged' }
        @{ Name = 'a custom role with elevateAccess'; Case = 'roledef-elevate'; Reason = 'role-definition-privileged' }
        @{ Name = 'a custom role with an Authorization write in capitals'; Case = 'roledef-auth-capitals'; Reason = 'role-definition-privileged' }
        @{ Name = 'a custom role whose second block of permissions holds a privileged action'; Case = 'roledef-second-block'; Reason = 'role-definition-privileged' }
        @{ Name = 'a custom role with a star in its data actions'; Case = 'roledef-data-star'; Reason = 'role-definition-privileged' }
        @{ Name = 'a custom role with a star for one provider in its data actions'; Case = 'roledef-data-provider-star'; Reason = 'role-definition-privileged' }
        @{ Name = 'a custom role whose second block of permissions holds a star in its data actions'; Case = 'roledef-second-block-data-star'; Reason = 'role-definition-privileged' }
        @{ Name = 'a custom role with a star and an entry that is no operation of a provider'; Case = 'roledef-star-and-garbage'; Reason = 'role-definition-privileged' }
        @{ Name = 'a custom role with no action'; Case = 'roledef-no-actions'; Reason = 'role-definition-invalid' }
        @{ Name = 'a custom role with no permissions'; Case = 'roledef-no-permissions'; Reason = 'role-definition-invalid' }
        @{ Name = 'a custom role with an action that is a number'; Case = 'roledef-action-number'; Reason = 'role-definition-invalid' }
        @{ Name = 'a custom role with an action that is null'; Case = 'roledef-action-null'; Reason = 'role-definition-invalid' }
        @{ Name = 'a custom role with an action that is no operation of a provider'; Case = 'roledef-action-format'; Reason = 'role-definition-invalid' }
        @{ Name = 'a custom role of another subscription'; Case = 'roledef-id-other-subscription'; Reason = 'role-definition-invalid' }
        @{ Name = 'a custom role of a management group'; Case = 'roledef-id-management-group'; Reason = 'role-definition-invalid' }
        @{ Name = 'a custom role whose id is a bare GUID'; Case = 'roledef-id-bare-guid'; Reason = 'role-definition-invalid' }
        @{ Name = 'a custom role with a data action that is a number'; Case = 'roledef-data-number'; Reason = 'role-definition-privileged' }
        @{ Name = 'a custom role with a block of permissions that is a text'; Case = 'roledef-block-text'; Reason = 'role-definition-invalid' }
    )

    # The lists of actions that the real Invoke-WithRestoreRole and the provider must judge alike. Base: whether the list starts with the actions of the custom role of the fixture; Extra is added to it;
    # Reason is what the provider says (privileged: a star or a write of Microsoft.Authorization; invalid: no list or no operations), and Verdict says whether the helper takes the list. A list that the helper
    # refuses is never passed to it and never trimmed until it is taken.
    $script:RoleParity = @(
        @{ Name = 'the actions of the custom role of the fixture'; Base = $true; Extra = @(); Verdict = 'taken'; Reason = '' }
        @{ Name = 'those actions and a read of locks'; Base = $true; Extra = @('Microsoft.Authorization/locks/read'); Verdict = 'taken'; Reason = '' }
        @{ Name = 'those actions and a read of role assignments, in other letters'; Base = $true; Extra = @('microsoft.authorization/roleassignments/READ'); Verdict = 'taken'; Reason = '' }
        @{ Name = 'those actions twice'; Base = $true; Extra = @('Microsoft.Compute/disks/read'); Verdict = 'taken'; Reason = '' }
        @{ Name = 'those actions and the write of a lock'; Base = $true; Extra = @('Microsoft.Authorization/locks/write'); Verdict = 'refused'; Reason = 'role-definition-privileged' }
        @{ Name = 'those actions and the delete of a lock'; Base = $true; Extra = @('Microsoft.Authorization/locks/delete'); Verdict = 'refused'; Reason = 'role-definition-privileged' }
        @{ Name = 'those actions and the write of a role assignment'; Base = $true; Extra = @('Microsoft.Authorization/roleAssignments/write'); Verdict = 'refused'; Reason = 'role-definition-privileged' }
        @{ Name = 'those actions and an Authorization action in capitals'; Base = $true; Extra = @('MICROSOFT.AUTHORIZATION/locks/write'); Verdict = 'refused'; Reason = 'role-definition-privileged' }
        @{ Name = 'those actions and elevateAccess'; Base = $true; Extra = @('Microsoft.Authorization/elevateAccess/action'); Verdict = 'refused'; Reason = 'role-definition-privileged' }
        @{ Name = 'those actions and the action *'; Base = $true; Extra = @('*'); Verdict = 'refused'; Reason = 'role-definition-privileged' }
        @{ Name = 'those actions and a star for one provider'; Base = $true; Extra = @('Microsoft.Compute/*'); Verdict = 'refused'; Reason = 'role-definition-privileged' }
        @{ Name = 'those actions and the star read of Microsoft.Authorization'; Base = $true; Extra = @('Microsoft.Authorization/*/read'); Verdict = 'refused'; Reason = 'role-definition-privileged' }
        @{ Name = 'those actions and a text that is no action'; Base = $true; Extra = @('disks/read'); Verdict = 'refused'; Reason = 'role-definition-invalid' }
        @{ Name = 'those actions and a provider with no operation'; Base = $true; Extra = @('Microsoft.Compute'); Verdict = 'refused'; Reason = 'role-definition-invalid' }
        @{ Name = 'those actions and an action with a space at its end'; Base = $true; Extra = @('Microsoft.Compute/disks/read '); Verdict = 'refused'; Reason = 'role-definition-invalid' }
        @{ Name = 'those actions and a number'; Base = $true; Extra = @(5); Verdict = 'refused'; Reason = 'role-definition-invalid' }
        @{ Name = 'a list with no action'; Base = $false; Extra = @(); Verdict = 'refused'; Reason = 'role-definition-invalid' }
    )
}

BeforeAll {
    . (Join-Path $PSScriptRoot '..' '..' 'azure-backup-restore' '_common.ps1')
    $script:RepoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..' '..' '..')).Path
    $script:LibDir = Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'lib'
    $script:ProviderPath = Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'stage-modules' 'restore' 'azure-backup-vm.ps1'
    # What this file may remove at the end: only what it loaded itself. CI runs every file of tests/unit in one process.
    $script:ModuleNamesBefore = @(Get-Module -All | ForEach-Object { $_.Name })
    $script:NoAzure = Enter-NoAzureGuard -Root $TestDrive
    $script:ExitCodeBefore = Get-TestExitCodeState

    foreach ($name in @('ScanEngine.Common', 'ForgeRunTag', 'RestoreProvider', 'RestorePreflight', 'RestoreRole', 'AzureBackupRest', 'StageModule.Common')) {
        Import-Module (Join-Path $script:LibDir "$name.psm1") -ErrorAction Stop
    }
    # The cleanup path polls every five seconds for the 404 after a removal; a test shortens it (the one place that the module lets a test set).
    & (Get-Module RestoreProvider) { $script:CleanupDeleteTiming = @{ PollSeconds = 0; DefaultBudgetSeconds = 60 } }

    $script:Sub = '00000000-0000-0000-0000-000000000003'
    $script:CheckOrder = @('retention', 'role', 'quota', 'region', 'target-group', 'target-vnet', 'key-access', 'vault-identity', 'staging-storage')
    $script:Run = 'dr-20261105-0a1b2c3d'
    $script:TwinRg = 'rg-forge-dt-test'
    $script:GroupId = "/subscriptions/$script:Sub/resourceGroups/$script:TwinRg"
    $script:VnetId = "$script:GroupId/providers/Microsoft.Network/virtualNetworks/vnet-twin"
    $script:SubnetId = "$script:VnetId/subnets/snet-compute"
    $script:VaultId = "/subscriptions/$script:Sub/resourceGroups/rg-vault/providers/Microsoft.RecoveryServices/vaults/rsv-test-01"
    $script:SourceVmId = "/subscriptions/$script:Sub/resourceGroups/rg-source/providers/Microsoft.Compute/virtualMachines/vm-source-01"
    $script:ItemPath = "$script:VaultId/backupFabrics/Azure/protectionContainers/IaasVMContainer;iaasvmcontainerv2;rg-source;vm-source-01/protectedItems/VM;iaasvmcontainerv2;rg-source;vm-source-01"
    $script:PointId = "$script:ItemPath/recoveryPoints/1103801683491530"
    $script:PrincipalId = '22222222-2222-2222-2222-222222222222'
    $script:RoleId = "/subscriptions/$script:Sub/providers/Microsoft.Authorization/roleDefinitions/33333333-3333-3333-3333-333333333333"
    $script:RoleName = 'Forge Backup VM Restore Target'

    # A wait of the provider's own code that never ends (a resource that stays missing, with the sleep mocked) must fail the test and not spin for the hours of the default bound.
    $global:VmTestSleeps = 0
    Mock Start-Sleep -MockWith {
        $global:VmTestSleeps++
        if ($global:VmTestSleeps -gt 2000) { throw 'The provider slept more than 2000 times in one scenario: a wait that does not end.' }
    }
    Mock Start-Sleep -ModuleName AzureBackupRest -MockWith {}
    Mock Start-Sleep -ModuleName RestoreRole -MockWith {}

    function Get-IsoTime {
        param([Parameter(Mandatory)][datetime]$Value)
        $Value.ToUniversalTime().ToString('o', [cultureinfo]::InvariantCulture)
    }

    function Get-ResourceId {
        param([Parameter(Mandatory)][string]$Type, [Parameter(Mandatory)][string]$Name)
        "$script:GroupId/providers/$Type/$Name"
    }

    # An array that keeps its shape under strict mode: a count of nothing and of one item both read through .Count.
    function Get-Call {
        param([Parameter(Mandatory)][string]$Method)
        , @($script:Az.Calls | Where-Object { $_.Method -ceq $Method })
    }

    function Get-PathCall {
        param([Parameter(Mandatory)][string]$Method, [Parameter(Mandatory)][string]$Pattern)
        , @($script:Az.Calls | Where-Object { $_.Method -ceq $Method -and $_.Path -match $Pattern })
    }

    # The helpers below run from the replies of the fake az, that is under the provider script: there $script: is the scope of that script and not of this file,
    # so they reach the cloud through the one global variable VmTestCloud, which Initialize-VmCloud sets and the AfterAll removes.
    function Save-RefSnapshot {
        param([Parameter(Mandatory)][pscustomobject]$Call)
        $cloud = $global:VmTestCloud
        $held = [System.Collections.Generic.List[object]]::new()
        foreach ($ref in @($cloud.Context.Restore.CleanupRefs)) {
            $copy = [ordered]@{}
            foreach ($property in $ref.PSObject.Properties) { $copy[$property.Name] = $property.Value }
            $held.Add([pscustomobject]$copy)
        }
        $cloud.Snapshot[$Call.Index] = $held.ToArray()
        $label = switch -Regex ($Call.Path) {
            '/storageAccounts/' { 'staging' }
            '/networkInterfaces/' { 'nic' }
            '/virtualMachines/' { 'vm' }
            '/restore$' { 'restore' }
            '/roleAssignments/' { 'role-assignment' }
            '/disks/' { 'disk' }
            default { 'other' }
        }
        $cloud.Order.Add("write:$($Call.Method) $label")
    }

    # The writes that no scenario may make: anything outside the twin group other than the one restore request of the vault, a second restore request, an original location or a public IP.
    function Get-ForbiddenWrite {
        $found = [System.Collections.Generic.List[string]]::new()
        $restore = "$script:PointId/restore"
        $posts = 0
        foreach ($call in @($script:Az.Calls | Where-Object { $_.Method -cne 'GET' })) {
            if ($call.Method -ceq 'POST') {
                if ($call.Path -ceq $restore) { $posts++ }
                else { $found.Add("$($call.Method) $($call.Path)") }
            }
            elseif ($call.Path -notlike "$script:GroupId/*") { $found.Add("$($call.Method) $($call.Path)") }
            if ((ConvertTo-Json -InputObject $call.Body -Depth 20 -Compress) -match '(?i)OriginalLocation|publicIP') { $found.Add("a body of $($call.Method) $($call.Path)") }
        }
        if ($posts -gt 1) { $found.Add('more than one restore request') }
        , $found.ToArray()
    }

    function Get-CloudResourceId {
        param([Parameter(Mandatory)][string]$Type, [Parameter(Mandatory)][string]$Name)
        "$($global:VmTestCloud.Id.Group)/providers/$Type/$Name"
    }

    function Get-ProvisioningState {
        param([Parameter(Mandatory)][string]$Path)
        $setting = $global:VmTestCloud.S
        if ($Path -match '/virtualMachines/') { return $setting.VmState }
        if ($Path -match '/networkInterfaces/') { return $setting.NicState }
        if ($Path -match '/storageAccounts/') { return $setting.StagingState }
        'Succeeded'
    }

    # The resource exists from now on: a read answers it, and so does its tags read (the tag proof of the cleanup handlers reads them).
    function Register-CloudResource {
        param([Parameter(Mandatory)][string]$Path, [AllowNull()][object]$Body)
        $cloud = $global:VmTestCloud
        $tags = [ordered]@{}
        $properties = [ordered]@{}
        $extra = [ordered]@{}
        if ($Body -is [System.Collections.IDictionary]) {
            if ($Body.Contains('tags') -and $Body['tags'] -is [System.Collections.IDictionary]) { foreach ($key in $Body['tags'].Keys) { $tags[$key] = $Body['tags'][$key] } }
            if ($Body.Contains('properties') -and $Body['properties'] -is [System.Collections.IDictionary]) { foreach ($key in $Body['properties'].Keys) { $properties[$key] = $Body['properties'][$key] } }
            foreach ($key in @('zones', 'location', 'sku', 'kind', 'managedBy')) { if ($Body.Contains($key)) { $extra[$key] = $Body[$key] } }
        }
        if (-not $properties.Contains('provisioningState')) { $properties['provisioningState'] = (Get-ProvisioningState -Path $Path) }
        $resource = [ordered]@{ id = $Path; name = ($Path.Split('/'))[-1]; tags = $tags; properties = $properties }
        foreach ($key in $extra.Keys) { $resource[$key] = $extra[$key] }
        $cloud.Resource[$Path.ToLowerInvariant()] = $resource
        $escaped = [regex]::Escape($Path)
        [void](Set-AzRestRoutes -State $cloud.Az -Route @(
                @{ Method = 'GET'; Pattern = "$escaped`$"; Body = $resource }
                @{ Method = 'GET'; Pattern = "$escaped/providers/Microsoft\.Resources/tags/default`$"; Body = @{ properties = @{ tags = $tags } } }
            ))
        $resource
    }

    function Unregister-CloudResource {
        param([Parameter(Mandatory)][string]$Path)
        $cloud = $global:VmTestCloud
        [void]$cloud.Resource.Remove($Path.ToLowerInvariant())
        $escaped = [regex]::Escape($Path)
        [void](Set-AzRestRoutes -State $cloud.Az -Route @(
                @{ Method = 'GET'; Pattern = "$escaped`$"; Fail = @{ Status = 404; Code = 'ResourceNotFound' } }
                @{ Method = 'GET'; Pattern = "$escaped/providers/Microsoft\.Resources/tags/default`$"; Fail = @{ Status = 404; Code = 'ResourceNotFound' } }
            ))
    }

    function Update-CloudTag {
        param([Parameter(Mandatory)][string]$Path, [Parameter(Mandatory)][System.Collections.IDictionary]$Tag)
        $cloud = $global:VmTestCloud
        $resource = $cloud.Resource[$Path.ToLowerInvariant()]
        $resource['tags'] = $Tag
        $escaped = [regex]::Escape($Path)
        [void](Set-AzRestRoutes -State $cloud.Az -Route @(
                @{ Method = 'GET'; Pattern = "$escaped`$"; Body = $resource }
                @{ Method = 'GET'; Pattern = "$escaped/providers/Microsoft\.Resources/tags/default`$"; Body = @{ properties = @{ tags = $Tag } } }
            ))
    }

    function Get-PointBody {
        $cloud = $global:VmTestCloud
        $setting = $cloud.S
        $properties = [ordered]@{
            objectType               = 'IaasVMRecoveryPoint'
            osType                   = $setting.OsType
            virtualMachineSize       = $setting.VmSize
            recoveryPointTime        = '2026-11-03T14:09:19.4822901Z'
            recoveryPointType        = 'CrashConsistent'
            recoveryPointTierDetails = @(@{ status = 'Valid'; type = 'InstantRP' }, @{ status = 'Valid'; type = 'HardenedRP' })
            sourceVMStorageType      = 'NormalStorage'
            isManagedVirtualMachine  = $true
        }
        if (-not $setting.EncryptedUnknown) { $properties['isSourceVMEncrypted'] = [bool]$setting.Encrypted }
        if (@($setting.Zone).Count -gt 0) { $properties['zones'] = @($setting.Zone) }
        if ($null -ne $setting.DiskConfiguration) { $properties['recoveryPointDiskConfiguration'] = $setting.DiskConfiguration }
        [ordered]@{ id = $cloud.Id.Point; name = '1103801683491530'; properties = $properties }
    }

    function Get-JobBody {
        param([Parameter(Mandatory)][hashtable]$Job)
        $bag = [ordered]@{}
        $index = 0
        foreach ($disk in @($Job.Disk)) {
            $bag["Restored Disk $index"] = $disk
            $index++
        }
        $properties = [ordered]@{ operation = $Job.Operation; status = $Job.Status; entityFriendlyName = $Job.Entity; startTime = (Get-IsoTime -Value $Job.Start); extendedInfo = [ordered]@{ propertyBag = $bag } }
        if ($null -ne $Job.End) { $properties['endTime'] = (Get-IsoTime -Value $Job.End) }
        if ($Job.Status -ceq 'Failed') { $properties['errorDetails'] = @(@{ errorCode = 'UserErrorVmRestoreFailed'; errorString = 'the message of the service' }) }
        [ordered]@{ id = "$($global:VmTestCloud.Id.Vault)/backupJobs/$($Job.Name)"; name = $Job.Name; properties = $properties }
    }

    # What the Backup service does when the restore is requested: it starts a job (or two), and it creates the disks in the twin group. For AlternateLocation it
    # creates the virtual machine too, at the id that the request names, with a network interface that it names itself.
    function Start-CloudRestore {
        param([Parameter(Mandatory)][pscustomobject]$Call)
        $cloud = $global:VmTestCloud
        $setting = $cloud.S
        $now = [datetime]::UtcNow
        $diskId = [System.Collections.Generic.List[string]]::new()
        if ($setting.DiskCreated) {
            $names = [System.Collections.Generic.List[string]]::new()
            $names.Add('vm-source-01_osdisk_1_aaa')
            for ($index = 0; $index -lt $setting.DataDisk; $index++) { $names.Add(('vm-source-01_datadisk_{0}_bbb' -f $index)) }
            foreach ($name in $names) {
                $path = Get-CloudResourceId -Type 'Microsoft.Compute/disks' -Name $name
                $isOs = $name -like '*_osdisk_*'
                $properties = [ordered]@{ timeCreated = (Get-IsoTime -Value $now.AddMilliseconds(5)); diskState = 'Unattached' }
                if ($isOs -or $setting.TwoOsDisks) { $properties['osType'] = $setting.OsType }
                [void](Register-CloudResource -Path $path -Body @{ tags = @{}; properties = $properties })
                $diskId.Add($path)
            }
        }
        $cloud.DiskId = $diskId.ToArray()
        if ($Call.Body['properties']['recoveryType'] -ceq 'AlternateLocation') {
            $nicPath = Get-CloudResourceId -Type 'Microsoft.Network/networkInterfaces' -Name 'nic-service-01'
            [void](Register-CloudResource -Path $nicPath -Body @{ tags = @{}; properties = @{} })
            [void](Register-CloudResource -Path ([string]$Call.Body['properties']['targetVirtualMachineId']) -Body @{ tags = @{}; properties = @{ networkProfile = @{ networkInterfaces = @(@{ id = $nicPath }) } } })
            $cloud.ServiceNicId = $nicPath
        }
        if (-not $setting.JobListed) { return }
        $listed = $(if ($setting.JobListsDisks) { $diskId.ToArray() } else { @() })
        $end = $(if ($setting.JobStatus -ceq 'InProgress') { $null } else { $now.AddMinutes(1) })
        $cloud.Job.Add(@{ Name = $setting.JobName; Operation = 'Restore'; Status = $setting.JobStatus; Entity = $setting.JobEntity; Start = $now.AddSeconds(1); End = $end; Disk = $listed })
        if ($setting.ExtraJob) { $cloud.Job.Add(@{ Name = 'job-restore-02'; Operation = 'Restore'; Status = 'InProgress'; Entity = 'vm-source-01'; Start = $now.AddSeconds(2); End = $null; Disk = @() }) }
        for ($index = 0; $index -lt $setting.OtherJob; $index++) {
            $cloud.Job.Add(@{ Name = "job-restore-other-$index"; Operation = 'Restore'; Status = 'Completed'; Entity = "vm-other-$index"; Start = $now.AddSeconds(3 + $index); End = $now.AddMinutes(1); Disk = @() })
        }
    }

    function Initialize-VmCloud {
        param([hashtable]$Setting = @{})
        $default = @{
            VmSize = 'Standard_D2s_v3'; SkuName = 'Standard_D2s_v3'; Family = 'standardDSv3Family'; Vcpu = '2'; OsType = 'Linux'; Encrypted = $false; EncryptedUnknown = $false; Zone = @()
                        DiskConfiguration = @{ includedDiskList = @(0..3 | ForEach-Object { @{ name = "datadisk_$_"; lun = $_ } }) }; PointMissing = $false; VaultLocation = 'westus'; VaultIdentity = $false; VaultIdentityType = 'SystemAssigned'; RoleDefined = $true
            Permission = @('*'); PermissionFail = $false; SkuRestricted = $false; UsageLimit = 100; UsageCurrent = 4; FamilyLimit = 100; FamilyCurrent = 4
            GroupMissing = $false; SubnetName = @('snet-compute'); DataDisk = 1; DiskCreated = $true; TwoOsDisks = $false; JobName = 'job-restore-01'; JobStatus = 'Completed'
            JobListsDisks = $true; JobListed = $true; JobEntity = 'vm-source-01'; ExtraJob = $false; OtherJob = 0; TriggerReply = 'empty'; RunningBackup = $false; VmState = 'Succeeded'; NicState = 'Succeeded'; StagingState = 'Succeeded'
            DeleteRefuse = @(); DeadlineAfterTrigger = 60; RoleList = $null; RoleListLater = $null; DeadlinePassesAtTrigger = $false; AfterPostRoute = $null
        }
        foreach ($key in $Setting.Keys) {
            if (-not $default.ContainsKey($key)) { throw "The cloud has no setting $key." }
            $default[$key] = $Setting[$key]
        }
        $global:VmTestCloud = @{
            S         = $default
            Az        = $script:Az
            Context   = $script:Context
            Id        = @{ Sub = $script:Sub; Group = $script:GroupId; Vnet = $script:VnetId; Vault = $script:VaultId; Point = $script:PointId; PrincipalId = $script:PrincipalId; RoleId = $script:RoleId; RoleName = $script:RoleName; Vm = $script:VmId }
            LeaseAtPost = $null
            Snapshot  = [System.Collections.Generic.Dictionary[int, object]]::new()
            Resource  = [System.Collections.Generic.Dictionary[string, object]]::new([System.StringComparer]::Ordinal)
            Job       = [System.Collections.Generic.List[hashtable]]::new()
            Post      = [System.Collections.Generic.List[object]]::new()
            Deleted   = [System.Collections.Generic.List[string]]::new()
            CleanupCall = [System.Collections.Generic.List[object]]::new()
            Order     = [System.Collections.Generic.List[string]]::new()
            DiskId    = @()
            TriggerAt = $null
            RoleRead  = 0
        }
        $script:Cloud = $global:VmTestCloud
        $script:Cloud.Job.Add(@{ Name = 'job-restore-old'; Operation = 'Restore'; Status = 'Completed'; Entity = 'vm-source-01'; Start = [datetime]::UtcNow.AddDays(-1); End = [datetime]::UtcNow.AddDays(-1).AddMinutes(5); Disk = @() })
        # Jobs that must not count as a backup that runs: a backup of this machine that is over, a backup of another machine that is in progress and a restore of this machine that is in progress.
        $script:Cloud.Job.Add(@{ Name = 'job-backup-old'; Operation = 'Backup'; Status = 'Completed'; Entity = 'vm-source-01'; Start = [datetime]::UtcNow.AddDays(-2); End = [datetime]::UtcNow.AddDays(-2).AddMinutes(9); Disk = @() })
        $script:Cloud.Job.Add(@{ Name = 'job-backup-other'; Operation = 'Backup'; Status = 'InProgress'; Entity = 'vm-other-01'; Start = [datetime]::UtcNow.AddMinutes(-4); End = $null; Disk = @() })
        $script:Cloud.Job.Add(@{ Name = 'job-restore-running'; Operation = 'Restore'; Status = 'InProgress'; Entity = 'vm-source-01'; Start = [datetime]::UtcNow.AddMinutes(-30); End = $null; Disk = @() })
        if ($default.RunningBackup) { $script:Cloud.Job.Add(@{ Name = 'job-backup-01'; Operation = 'Backup'; Status = 'InProgress'; Entity = 'vm-source-01'; Start = [datetime]::UtcNow.AddMinutes(-3); End = $null; Disk = @() }) }

        $group = [regex]::Escape($script:GroupId)
        $vault = [regex]::Escape($script:VaultId)
        $notFound = @{ Status = 404; Code = 'ResourceNotFound' }
        [void](Set-AzRestRoutes -State $script:Az -Route @(@{ Method = 'GET'; Pattern = "$group/providers/.*`$"; Fail = $notFound }))
        $route = [System.Collections.Generic.List[hashtable]]::new()
        # A removal that the service refuses answers first; every other removal makes the resource gone.
        foreach ($name in @($default.DeleteRefuse)) {
            $route.Add(@{ Method = 'DELETE'; Pattern = "/$([regex]::Escape($name))`$"; Fail = @{ Status = 403; Code = 'AuthorizationFailed' } })
        }
        if ($default.PermissionFail) { $route.Add(@{ Method = 'GET'; Pattern = '/providers/Microsoft\.Authorization/permissions$'; Fail = @{ Status = 403; Code = 'AuthorizationFailed' } }) }
        else { $route.Add(@{ Method = 'GET'; Pattern = '/providers/Microsoft\.Authorization/permissions$'; Reply = { @{ value = @(@{ actions = @($global:VmTestCloud.S.Permission); notActions = @() }) } } }) }
        if ($default.PointMissing) { $route.Add(@{ Method = 'GET'; Pattern = "$([regex]::Escape($script:PointId))`$"; Fail = $notFound }) }
        else { $route.Add(@{ Method = 'GET'; Pattern = "$([regex]::Escape($script:PointId))`$"; Reply = { Get-PointBody } }) }
        $route.Add(@{ Method = 'GET'; Pattern = "$vault`$"; Reply = {
                    $cloud = $global:VmTestCloud
                    $body = [ordered]@{ id = $cloud.Id.Vault; name = 'rsv-test-01'; location = $cloud.S.VaultLocation; properties = [ordered]@{ provisioningState = 'Succeeded'; publicNetworkAccess = 'Enabled' } }
                    if ($cloud.S.VaultIdentity) { $body['identity'] = [ordered]@{ type = $cloud.S.VaultIdentityType; principalId = $cloud.Id.PrincipalId; tenantId = $cloud.Id.PrincipalId } }
                    $body
                } })
        $route.Add(@{ Method = 'GET'; Pattern = "/subscriptions/$script:Sub/providers/Microsoft\.Compute/skus`$"; Reply = {
                    $setting = $global:VmTestCloud.S
                    $restriction = $(if ($setting.SkuRestricted) { @(@{ type = 'Location'; reasonCode = 'NotAvailableForSubscription' }) } else { @() })
                    @{ value = @(
                            @{ resourceType = 'disks'; name = 'Premium_LRS'; capabilities = @() }
                            @{ resourceType = 'virtualMachines'; name = $setting.SkuName; family = $setting.Family; capabilities = @(@{ name = 'MemoryGB'; value = '8' }, @{ name = 'vCPUs'; value = $setting.Vcpu }); restrictions = $restriction }
                        ) }
                } })
        $route.Add(@{ Method = 'GET'; Pattern = "/subscriptions/$script:Sub/providers/Microsoft\.Compute/locations/westus/usages`$"; Reply = {
                    $setting = $global:VmTestCloud.S
                    @{ value = @(
                            @{ name = @{ value = 'cores' }; currentValue = $setting.UsageCurrent; limit = $setting.UsageLimit }
                            @{ name = @{ value = $setting.Family }; currentValue = $setting.FamilyCurrent; limit = $setting.FamilyLimit }
                        ) }
                } })
        if (-not $default.GroupMissing) { $route.Add(@{ Method = 'GET'; Pattern = "$group/providers/Microsoft\.Resources/tags/default`$"; Body = @{ properties = @{ tags = @{} } } }) }
        $route.Add(@{ Method = 'GET'; Pattern = "$([regex]::Escape($script:VnetId))`$"; Reply = {
                    $cloud = $global:VmTestCloud
                    @{ id = $cloud.Id.Vnet; name = 'vnet-twin'; properties = @{ subnets = @(@($cloud.S.SubnetName) | ForEach-Object { @{ name = $_; id = "$($cloud.Id.Vnet)/subnets/$_" } }) } }
                } })
        # The roleDefinitions read answers the custom role of the fixture, or the list that a scenario sets (RoleList), or from the second read on another list (RoleListLater: a role that changed after the pre-flight).
        $route.Add(@{ Method = 'GET'; Pattern = "$group/providers/Microsoft\.Authorization/roleDefinitions`$"; Reply = {
                    $cloud = $global:VmTestCloud
                    $cloud.RoleRead = $cloud.RoleRead + 1
                    if ($cloud.RoleRead -gt 1 -and $null -ne $cloud.S.RoleListLater) { return @{ value = @($cloud.S.RoleListLater) } }
                    if ($null -ne $cloud.S.RoleList) { return @{ value = @($cloud.S.RoleList) } }
                    if (-not $cloud.S.RoleDefined) { return @{ value = @() } }
                    @{ value = @(@{ id = $cloud.Id.RoleId; name = '33333333-3333-3333-3333-333333333333'; properties = @{ roleName = $cloud.Id.RoleName; permissions = @(@{ actions = @('Microsoft.Compute/disks/read', 'Microsoft.Compute/disks/write'); notActions = @() }) } }) }
                } })
        $route.Add(@{ Method = 'GET'; Pattern = "$vault/backupJobs`$"; Reply = {
                    @{ value = @($global:VmTestCloud.Job | ForEach-Object { Get-JobBody -Job $_ }) }
                } })
        $route.Add(@{ Method = 'GET'; Pattern = "$vault/backupJobs/[^/]+`$"; Reply = {
                    param($call)
                    $name = ($call.Path.Split('/'))[-1]
                    $job = @($global:VmTestCloud.Job | Where-Object { $_.Name -ceq $name })
                    if ($job.Count -eq 0) { return @{ name = $name; properties = @{ status = 'Unknown' } } }
                    Get-JobBody -Job $job[0]
                } })
        $route.Add(@{ Method = 'POST'; Pattern = "$([regex]::Escape($script:PointId))/restore`$"; Reply = {
                    param($call)
                    $cloud = $global:VmTestCloud
                    Save-RefSnapshot -Call $call
                    $cloud.Post.Add($call)
                    $cloud.LeaseAtPost = Get-RestoreLease -Context $cloud.Context -Provider 'azure-backup-vm' -Key $cloud.Id.Vm
                    $cloud.TriggerAt = [datetime]::UtcNow
                    # A wait that never ends (a job that stays in progress, with the sleeps mocked) must fail the test and not spin for the six hours of the default bound: after the
                    # request every scenario has a deadline, and a scenario that sets a nearer one keeps it.
                    $limit = [datetime]::UtcNow.AddSeconds($cloud.S.DeadlineAfterTrigger)
                    if ($cloud.S.DeadlineAfterTrigger -gt 0 -and ($null -eq $cloud.Context.DeadlineUtc -or $cloud.Context.DeadlineUtc -gt $limit)) { $cloud.Context.DeadlineUtc = $limit }
                    Start-CloudRestore -Call $call
                    # a route that starts to answer when the request is answered (a throttle that begins after the request, while the pre-flight has read the same path before it)
                    if ($null -ne $cloud.S.AfterPostRoute) { $cloud.Az.Routes.Insert(0, $cloud.S.AfterPostRoute) }
                    if ($cloud.S.DeadlinePassesAtTrigger) { $cloud.Context.DeadlineUtc = [datetime]::UtcNow.AddSeconds(-1) }
                    if ($cloud.S.TriggerReply -ceq 'job') { return @{ properties = @{ jobId = $cloud.S.JobName } } }
                    $null
                } })
        $route.Add(@{ Method = 'PUT'; Pattern = "$group/providers/Microsoft\.(Compute/virtualMachines|Network/networkInterfaces|Storage/storageAccounts)/[A-Za-z0-9._-]+`$"; Reply = {
                    param($call)
                    Save-RefSnapshot -Call $call
                    Register-CloudResource -Path $call.Path -Body $call.Body
                } })
        $route.Add(@{ Method = 'PATCH'; Pattern = "$group/providers/Microsoft\.(Compute|Network|Storage)/[A-Za-z]+/[A-Za-z0-9._-]+`$"; Reply = {
                    param($call)
                    Save-RefSnapshot -Call $call
                    if ($global:VmTestCloud.Resource.ContainsKey($call.Path.ToLowerInvariant())) { Update-CloudTag -Path $call.Path -Tag $call.Body['tags'] }
                    @{ id = $call.Path }
                } })
        $route.Add(@{ Method = 'GET'; Pattern = "$group/providers/Microsoft\.Compute/disks`$"; Reply = {
                    $cloud = $global:VmTestCloud
                    @{ value = @($cloud.Resource.Keys | Where-Object { $_ -match '/microsoft\.compute/disks/' } | ForEach-Object { $cloud.Resource[$_] }) }
                } })
        $route.Add(@{ Method = 'PUT'; Pattern = "$group/providers/Microsoft\.Authorization/roleAssignments/[^/]+`$"; Reply = {
                    param($call)
                    Save-RefSnapshot -Call $call
                    Register-CloudResource -Path $call.Path -Body $call.Body
                } })
        $route.Add(@{ Method = 'DELETE'; Pattern = "$group/providers/.*`$"; Reply = {
                    param($call)
                    $global:VmTestCloud.Deleted.Add($call.Path)
                    Unregister-CloudResource -Path $call.Path
                    $null
                } })
        [void](Set-AzRestRoutes -State $script:Az -Route $route.ToArray())
    }

    function Get-VmOptionSet {
        param([hashtable]$Override = @{})
        $set = @{ sourceVmId = $script:SourceVmId; vaultId = $script:VaultId; stagingProfile = 'shared-key'; restoreIdentity = 'caller'; recoveryPoint = @{ id = $script:PointId } }
        foreach ($key in $Override.Keys) {
            if ($null -eq $Override[$key]) { [void]$set.Remove($key) }
            else { $set[$key] = $Override[$key] }
        }
        $set
    }

    # One call of the provider over the fake cloud: the context, the fake az and the options are made fresh. Every scenario has an artifacts folder of its own under TestDrive: the lease of the
    # provider is a file there, and one folder shared by every test would make a later scenario meet the lease of an earlier one.
    function Start-VmScenario {
        param([hashtable]$Setting = @{}, [hashtable]$Override = @{}, [int]$DeadlineSeconds = 0)
        $folder = Join-Path $TestDrive ('vm-artifacts-' + [guid]::NewGuid().ToString('N'))
        $script:Context = New-RestoreTestContext -RunId $script:Run -SubscriptionId $script:Sub -TwinRg $script:TwinRg -ArtifactsDir $folder
        $global:VmTestSleeps = 0
        if ($DeadlineSeconds -gt 0) { $script:Context.DeadlineUtc = [datetime]::UtcNow.AddSeconds($DeadlineSeconds) }
        $script:Az = New-AzRestState
        Initialize-VmCloud -Setting $Setting
        $script:Option = Get-VmOptionSet -Override $Override
    }

    # A second call of the same run on the same fake cloud: a new context (no refs, no start of the drill) with the same run id and the same artifacts folder, or with none.
    function Start-VmFreshCall {
        param([switch]$WithoutFolder)
        $folder = $script:Context.ArtifactsDir
        if ([string]::IsNullOrEmpty($folder)) { $folder = Join-Path $TestDrive 'unused-artifacts' }
        $script:Context = New-RestoreTestContext -RunId $script:Run -SubscriptionId $script:Sub -TwinRg $script:TwinRg -ArtifactsDir $folder
        if ($WithoutFolder) { Add-Member -InputObject $script:Context -NotePropertyName 'ArtifactsDir' -NotePropertyValue '' -Force }
        $global:VmTestCloud.Context = $script:Context
        $script:Option = Get-VmOptionSet
    }

    # The call of the provider, and the error that it raised instead of a result.
    function Invoke-VmProviderCatching {
        try { [pscustomobject]@{ Output = @(& $script:ProviderPath -Context $script:Context -Options $script:Option); Error = $null } }
        catch { [pscustomobject]@{ Output = @(); Error = $_ } }
    }

    # The lease of the planned machine of the run, or $null.
    function Get-VmLease {
        Get-RestoreLease -Context $script:Context -Provider 'azure-backup-vm' -Key $script:VmId
    }

    # What the service did when the request was taken and the call that sent it never learned of it: a job and the disks, without a request from this call.
    function Start-ServiceRestoreOnly {
        Start-CloudRestore -Call ([pscustomobject]@{ Body = @{ properties = @{ recoveryType = 'RestoreDisks' } } })
    }

    function Invoke-VmProvider {
        param([switch]$Preflight)
        if ($Preflight) { return , @(& $script:ProviderPath -Context $script:Context -Options $script:Option -Preflight) }
        , @(& $script:ProviderPath -Context $script:Context -Options $script:Option)
    }

    # The actions of the custom role of the fixture (the answer of the roleDefinitions read when a scenario sets none), and the roles that the tests of the role read build from them.
    $script:RoleAction = @('Microsoft.Compute/disks/read', 'Microsoft.Compute/disks/write')

    function New-VmPermission {
        param([AllowEmptyCollection()][object[]]$Action = @(), [AllowEmptyCollection()][object[]]$DataAction = @())
        @{ actions = @($Action); dataActions = @($DataAction); notActions = @(); notDataActions = @() }
    }

    # One role definition as the roleDefinitions read answers it: the id and the name of the fixture unless they are given, and the blocks of permissions as they are given.
    function New-VmRoleDefinition {
        param([AllowEmptyCollection()][object[]]$Permission = @(), [string]$Id = '', [string]$Name = '')
        $definitionId = $(if ($Id.Length -gt 0) { $Id } else { $script:RoleId })
        $roleName = $(if ($Name.Length -gt 0) { $Name } else { $script:RoleName })
        @{ id = $definitionId; name = ($definitionId.Split('/'))[-1]; properties = @{ roleName = $roleName; permissions = @($Permission) } }
    }

    # The settings of a scenario whose vault has a system identity and whose custom role is answered as the case says; the options of the closed profile with the automatic identity read it.
    function Get-VmRoleSetting {
        param([Parameter(Mandatory)][string]$Case)
        $base = $script:RoleAction
        $other = "/subscriptions/$script:Sub/providers/Microsoft.Authorization/roleDefinitions/44444444-4444-4444-4444-444444444444"
        $list = @()
        switch ($Case) {
            'roledef-empty' { $list = @() }
            'roledef-other-name' { $list = @(New-VmRoleDefinition -Name 'Forge Backup Disk Restore Target' -Permission @(New-VmPermission -Action $base)) }
            'roledef-no-id' {
                $definition = New-VmRoleDefinition -Permission @(New-VmPermission -Action $base)
                [void]$definition.Remove('id')
                $list = @($definition)
            }
            'roledef-two' { $list = @((New-VmRoleDefinition -Permission @(New-VmPermission -Action $base)), (New-VmRoleDefinition -Id $other -Permission @(New-VmPermission -Action $base))) }
            'roledef-star' { $list = @(New-VmRoleDefinition -Permission @(New-VmPermission -Action @('*'))) }
            'roledef-provider-star' { $list = @(New-VmRoleDefinition -Permission @(New-VmPermission -Action ($base + 'Microsoft.Compute/*'))) }
            'roledef-auth-star-read' { $list = @(New-VmRoleDefinition -Permission @(New-VmPermission -Action ($base + 'Microsoft.Authorization/*/read'))) }
            'roledef-lock-write' { $list = @(New-VmRoleDefinition -Permission @(New-VmPermission -Action ($base + 'Microsoft.Authorization/locks/write'))) }
            'roledef-lock-delete' { $list = @(New-VmRoleDefinition -Permission @(New-VmPermission -Action ($base + 'Microsoft.Authorization/locks/delete'))) }
            'roledef-assignment-write' { $list = @(New-VmRoleDefinition -Permission @(New-VmPermission -Action ($base + 'Microsoft.Authorization/roleAssignments/write'))) }
            'roledef-elevate' { $list = @(New-VmRoleDefinition -Permission @(New-VmPermission -Action ($base + 'Microsoft.Authorization/elevateAccess/action'))) }
            'roledef-auth-capitals' { $list = @(New-VmRoleDefinition -Permission @(New-VmPermission -Action ($base + 'MICROSOFT.AUTHORIZATION/locks/write'))) }
            'roledef-second-block' { $list = @(New-VmRoleDefinition -Permission @((New-VmPermission -Action $base), (New-VmPermission -Action @('Microsoft.Authorization/locks/write')))) }
            'roledef-data-star' { $list = @(New-VmRoleDefinition -Permission @(New-VmPermission -Action $base -DataAction @('*'))) }
            'roledef-data-provider-star' { $list = @(New-VmRoleDefinition -Permission @(New-VmPermission -Action $base -DataAction @('Microsoft.Storage/storageAccounts/blobServices/containers/blobs/*'))) }
            'roledef-second-block-data-star' { $list = @(New-VmRoleDefinition -Permission @((New-VmPermission -Action $base), (New-VmPermission -Action @() -DataAction @('*')))) }
            'roledef-star-and-garbage' { $list = @(New-VmRoleDefinition -Permission @(New-VmPermission -Action ($base + '*' + 'disks/read'))) }
            'roledef-no-actions' { $list = @(New-VmRoleDefinition -Permission @(New-VmPermission -Action @())) }
            'roledef-no-permissions' { $list = @(New-VmRoleDefinition -Permission @()) }
            'roledef-action-number' { $list = @(New-VmRoleDefinition -Permission @(New-VmPermission -Action ($base + 5))) }
            'roledef-action-null' { $list = @(New-VmRoleDefinition -Permission @(New-VmPermission -Action ($base + $null))) }
            'roledef-action-format' { $list = @(New-VmRoleDefinition -Permission @(New-VmPermission -Action ($base + 'disks/read'))) }
            'roledef-id-other-subscription' { $list = @(New-VmRoleDefinition -Id '/subscriptions/00000000-0000-0000-0000-000000000002/providers/Microsoft.Authorization/roleDefinitions/33333333-3333-3333-3333-333333333333' -Permission @(New-VmPermission -Action $base)) }
            'roledef-id-management-group' { $list = @(New-VmRoleDefinition -Id '/providers/Microsoft.Management/managementGroups/mg-forge/providers/Microsoft.Authorization/roleDefinitions/33333333-3333-3333-3333-333333333333' -Permission @(New-VmPermission -Action $base)) }
            'roledef-id-bare-guid' { $list = @(New-VmRoleDefinition -Id '33333333-3333-3333-3333-333333333333' -Permission @(New-VmPermission -Action $base)) }
            'roledef-data-number' { $list = @(New-VmRoleDefinition -Permission @(New-VmPermission -Action $base -DataAction @(5))) }
            'roledef-block-text' { $list = @(New-VmRoleDefinition -Permission @('a text')) }
            default { throw "The role case $Case is not known." }
        }
        @{ VaultIdentity = $true; RoleList = $list }
    }

    function Get-RoleAssignmentPut {
        , @($script:Az.Calls | Where-Object { $_.Method -ceq 'PUT' -and $_.Path -match 'roleAssignments/' })
    }

    function Get-RefKind {
        $script:Context.Restore.CleanupRefs | ForEach-Object { $_.kind }
    }

    function Get-ProviderAst {
        $tokens = $null
        $errors = $null
        $ast = [System.Management.Automation.Language.Parser]::ParseFile($script:ProviderPath, [ref]$tokens, [ref]$errors)
        [pscustomobject]@{ Ast = $ast; Errors = @($errors) }
    }

    function Get-CommandAst {
        param([Parameter(Mandatory)]$Ast, [Parameter(Mandatory)][string]$Name)
        $wanted = $Name
        , @($Ast.FindAll({ param($node) $node -is [System.Management.Automation.Language.CommandAst] -and [string]::Equals($node.GetCommandName(), $wanted, [System.StringComparison]::OrdinalIgnoreCase) }, $true))
    }

    function Get-StringConstant {
        param([Parameter(Mandatory)]$Ast)
        @($Ast.FindAll({ param($node) $node -is [System.Management.Automation.Language.StringConstantExpressionAst] }, $true) | ForEach-Object { $_.Value })
    }

    # The ids that a call of the provider makes from the run id: the same run id gives the same names.
    $script:VmId = Get-ResourceId -Type 'Microsoft.Compute/virtualMachines' -Name (New-RestoreResourceName -RunId $script:Run -Index 0 -Prefix 'vm' -Kind 'General')
    $script:NicId = Get-ResourceId -Type 'Microsoft.Network/networkInterfaces' -Name (New-RestoreResourceName -RunId $script:Run -Index 0 -Prefix 'nic')
    $script:StagingId = Get-ResourceId -Type 'Microsoft.Storage/storageAccounts' -Name (New-RestoreResourceName -RunId $script:Run -Index 0 -Prefix 'stg' -Kind 'StorageAccount')
    $script:AllKind = @('vm', 'network-interface', 'storage-account', 'restored-disk-set')
    $script:CanonicalMeasurement = @('restore.requested', 'restore.job.started', 'restore.job.completed', 'restore.data.ready', 'restore.job.duration', 'restore.recoverypoint.created', 'restore.recoverypoint.age')

    function Get-WriteCall {
        , @($script:Az.Calls | Where-Object { $_.Method -cne 'GET' })
    }

    function Get-FirstCall {
        param([Parameter(Mandatory)][string]$Method, [Parameter(Mandatory)][string]$Pattern)
        $found = @($script:Az.Calls | Where-Object { $_.Method -ceq $Method -and $_.Path -match $Pattern })
        if ($found.Count -eq 0) { return $null }
        $found[0]
    }

    function Get-FindingOf {
        param([Parameter(Mandatory)][pscustomobject]$Result, [Parameter(Mandatory)][string]$Id)
        if ($null -eq $Result.PSObject.Properties['findings']) { return $null }
        $found = @($Result.findings | Where-Object { $_.id -ceq $Id })
        if ($found.Count -eq 0) { return $null }
        $found[0]
    }

    function Get-DiskSetProof {
        param([Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Snapshot)
        $found = @($Snapshot | Where-Object { $_.kind -ceq 'restored-disk-set' })
        if ($found.Count -eq 0) { return $null }
        $found[0]
    }
}

AfterAll {
    Remove-Variable -Name VmTestCloud, VmTestSleeps -Scope Global -ErrorAction SilentlyContinue
    & (Get-Module RestoreProvider) { Remove-Variable -Name CleanupDeleteTiming -Scope Script -ErrorAction SilentlyContinue }
    Restore-TestExitCodeState -State $script:ExitCodeBefore
    Exit-NoAzureGuard -Saved $script:NoAzure
    Remove-TestModuleSince -Before $script:ModuleNamesBefore -RepoRoot $script:RepoRoot
}

Describe 'the provider script and its rules' {

    It 'exists, parses without an error, is ASCII and declares PowerShell 7.4' {
        Test-Path -LiteralPath $script:ProviderPath -PathType Leaf | Should -BeTrue
        (Get-ProviderAst).Errors.Count | Should -Be 0
        $bad = @([System.IO.File]::ReadAllBytes($script:ProviderPath) | Where-Object { $_ -gt 127 })
        $bad.Count | Should -Be 0
        [System.IO.File]::ReadAllText($script:ProviderPath) | Should -Match '(?m)\A#Requires -Version 7\.4'
    }

    It 'takes exactly Context, Options and the switch Preflight, and has no ShouldProcess of its own' {
        $ast = (Get-ProviderAst).Ast
        $parameter = @($ast.ParamBlock.Parameters)
        @($parameter | ForEach-Object { $_.Name.VariablePath.UserPath }) | Should -Be @('Context', 'Options', 'Preflight')
        $parameter[0].StaticType.Name | Should -BeExactly 'PSObject'
        $parameter[1].StaticType.Name | Should -BeExactly 'Hashtable'
        $parameter[2].StaticType.Name | Should -BeExactly 'SwitchParameter'
        $text = [System.IO.File]::ReadAllText($script:ProviderPath)
        $text | Should -Not -Match 'SupportsShouldProcess'
        $text | Should -Not -Match '\$PSCmdlet\.ShouldProcess'
    }

    It 'has a try whose finally calls Invoke-RestoreCleanup, the check of the generic suite by syntax tree' {
        $ast = (Get-ProviderAst).Ast
        $try = @($ast.FindAll({ param($node) $node -is [System.Management.Automation.Language.TryStatementAst] -and $null -ne $node.Finally }, $true))
        $withCleanup = @($try | Where-Object { (Get-CommandAst -Ast $_.Finally -Name 'Invoke-RestoreCleanup').Count -gt 0 })
        $withCleanup.Count | Should -BeGreaterOrEqual 1
    }

    It 'sends no removal of its own: no string or bareword DELETE, no Remove-Az command, no Remove-Item and no Write-Host' {
        $ast = (Get-ProviderAst).Ast
        @(Get-StringConstant -Ast $ast | Where-Object { [string]::Equals($_, 'DELETE', [System.StringComparison]::OrdinalIgnoreCase) }).Count | Should -Be 0
        $tokens = $null
        $errors = $null
        [void][System.Management.Automation.Language.Parser]::ParseFile($script:ProviderPath, [ref]$tokens, [ref]$errors)
        @($tokens | Where-Object { [string]::Equals($_.Text.Trim([char]39, [char]34), 'DELETE', [System.StringComparison]::OrdinalIgnoreCase) }).Count | Should -Be 0
        $bad = @($ast.FindAll({ param($node) $node -is [System.Management.Automation.Language.CommandAst] -and "$($node.GetCommandName())" -match '(?i)^(Remove-Az.*|Remove-Item|Write-Host|Invoke-RestMethod|Invoke-WebRequest|Invoke-ScanAzRest|az)$' }, $true))
        $bad.Count | Should -Be 0
    }

    It 'reaches Azure only through the two doors of AzureBackupRest and the checks of Test-RestorePreflight, and writes no api-version value or date literal' {
        $ast = (Get-ProviderAst).Ast
        (Get-CommandAst -Ast $ast -Name 'Invoke-AzureBackupRest').Count | Should -BeGreaterOrEqual 3
        (Get-CommandAst -Ast $ast -Name 'Invoke-TwinResourceRest').Count | Should -BeGreaterOrEqual 5
        foreach ($text in (Get-StringConstant -Ast $ast)) {
            $text | Should -Not -Match '(?i)api-version='
            $text | Should -Not -Match '[0-9]{4}-[0-9]{2}-[0-9]{2}'
        }
    }

    It 'never writes a source, an original location or a replace: the restore types are RestoreDisks and AlternateLocation only' {
        $ast = (Get-ProviderAst).Ast
        $constants = Get-StringConstant -Ast $ast
        @($constants | Where-Object { $_ -match '(?i)original-?location|replace' }).Count | Should -Be 0
        $constants | Should -Contain 'RestoreDisks'
        $constants | Should -Contain 'AlternateLocation'
    }

    It 'makes the run tags with Get-ForgeRunTag and nothing else: two calls, one with -Role, no -Lab, no -Now and no role key written by hand' {
        $ast = (Get-ProviderAst).Ast
        $call = Get-CommandAst -Ast $ast -Name 'Get-ForgeRunTag'
        $call.Count | Should -Be 2
        $withRole = @($call | Where-Object { $_.CommandElements | Where-Object { $_ -is [System.Management.Automation.Language.CommandParameterAst] -and $_.ParameterName -ceq 'Role' } })
        $withRole.Count | Should -Be 1
        foreach ($command in $call) {
            $names = @($command.CommandElements | Where-Object { $_ -is [System.Management.Automation.Language.CommandParameterAst] } | ForEach-Object { $_.ParameterName })
            $names | Should -Not -Contain 'Lab'
            $names | Should -Not -Contain 'Now'
        }
        [System.IO.File]::ReadAllText($script:ProviderPath) | Should -Not -Match ('forge' + '-role')
    }

    It 'reads each option once with a literal key inside Get-VmOption and nowhere else' {
        $ast = (Get-ProviderAst).Ast
        $index = @($ast.FindAll({ param($node) $node -is [System.Management.Automation.Language.IndexExpressionAst] -and $node.Target -is [System.Management.Automation.Language.VariableExpressionAst] -and $node.Target.VariablePath.UserPath -ceq 'Options' }, $true))
        $index.Count | Should -Be 15
        foreach ($node in $index) {
            $inside = $false
            for ($parent = $node.Parent; $null -ne $parent; $parent = $parent.Parent) { if ($parent -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $parent.Name -ceq 'Get-VmOption') { $inside = $true } }
            $inside | Should -BeTrue
            $node.Index | Should -BeOfType ([System.Management.Automation.Language.StringConstantExpressionAst])
        }
        @($index | ForEach-Object { $_.Index.Value } | Sort-Object -Unique).Count | Should -Be 15
    }

    It 'writes no GUID and no privileged role: no Owner, Contributor or User Access Administrator, and no GUID literal' {
        $text = [System.IO.File]::ReadAllText($script:ProviderPath)
        $text | Should -Not -Match '[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12}'
        $text | Should -Not -Match '(?i)\b(Owner|Contributor|User Access Administrator)\b'
    }

    It 'has no empty catch block' {
        $ast = (Get-ProviderAst).Ast
        $empty = @($ast.FindAll({ param($node) $node -is [System.Management.Automation.Language.CatchClauseAst] -and @($node.Body.Statements).Count -eq 0 }, $true))
        $empty.Count | Should -Be 0
    }
}

Describe 'the options' {

    BeforeEach {
        Start-VmScenario
    }

    It 'refuses <Name> before any call, names the option and never repeats the value' -ForEach $script:BadOptionCase {
        $script:Option = Get-VmOptionSet -Override $Override
        $caught = $null
        try { [void](Invoke-VmProvider -Preflight) }
        catch { $caught = $_ }
        $caught | Should -Not -BeNullOrEmpty
        $caught.Exception | Should -BeOfType ([System.ArgumentException])
        $caught.Exception.Message | Should -Match "'$Member'"
        if ($null -ne $Leak) { $caught.Exception.Message | Should -Not -MatchExactly ([regex]::Escape($Leak)) }
        $script:Az.Calls.Count | Should -Be 0
    }

    It 'gives <Word> as the rule of the refusal of <Name>, names the option and repeats no value, with a point in the context: <WithContextPoint>' -ForEach @(
        @{ Name = 'no vaultId'; Override = @{ vaultId = $null }; Member = 'vaultId'; Word = 'vault-id-missing'; WithContextPoint = $false }
        @{ Name = 'an empty text for vaultId'; Override = @{ vaultId = '' }; Member = 'vaultId'; Word = 'vault-id-missing'; WithContextPoint = $false }
        @{ Name = 'an empty text for the id of the recovery point'; Override = @{ recoveryPoint = @{ id = '' } }; Member = 'recoveryPoint'; Word = 'recovery-point-not-of-vault'; WithContextPoint = $false }
        @{ Name = 'an empty text for the id of the recovery point'; Override = @{ recoveryPoint = @{ id = '' } }; Member = 'recoveryPoint'; Word = 'recovery-point-not-of-vault'; WithContextPoint = $true }
    ) {
        if ($WithContextPoint) { $script:Context.Restore.RecoveryPoint = [pscustomobject]@{ id = $script:PointId } }
        $script:Option = Get-VmOptionSet -Override $Override
        foreach ($preflight in @($true, $false)) {
            $caught = $null
            try { if ($preflight) { [void](Invoke-VmProvider -Preflight) } else { [void](Invoke-VmProvider) } }
            catch { $caught = $_ }
            $caught | Should -Not -BeNullOrEmpty
            $caught.Exception | Should -BeOfType ([System.ArgumentException])
            $caught.Exception.Message | Should -BeLike "The option '$Member' is not valid: $Word.*"
            $script:Az.Calls.Count | Should -Be 0
            $script:Context.Restore.CleanupRefs.Count | Should -Be 0
        }
    }

    It 'keeps its own text for a vault id that is there and is no Recovery Services vault, and for an id of the recovery point that is not a text: neither says the new words' -ForEach @(
        @{ Override = @{ vaultId = 'rsv-not-an-id' }; Member = 'vaultId'; Text = 'it is required and is the id of a Recovery Services vault' }
        @{ Override = @{ recoveryPoint = @{ id = 5 } }; Member = 'recoveryPoint'; Text = 'its id is text' }
    ) {
        $script:Option = Get-VmOptionSet -Override $Override
        $caught = $null
        try { [void](Invoke-VmProvider -Preflight) }
        catch { $caught = $_ }
        $caught.Exception | Should -BeOfType ([System.ArgumentException])
        $caught.Exception.Message | Should -BeLike "The option '$Member' is not valid: $Text.*"
        $caught.Exception.Message | Should -Not -BeLike '*vault-id-missing*'
        $caught.Exception.Message | Should -Not -BeLike '*recovery-point-not-of-vault*'
        $script:Az.Calls.Count | Should -Be 0
    }

    It 'refuses the same options in a real run (not only in -Preflight) with no call and no ref' -ForEach @(
        @{ Override = @{ vmCreation = 'replace' } }
        @{ Override = @{ vmCreation = 'original-location' } }
        @{ Override = @{ sourceVmId = $null } }
    ) {
        $script:Option = Get-VmOptionSet -Override $Override
        { [void](Invoke-VmProvider) } | Should -Throw -ExceptionType ([System.ArgumentException])
        $script:Az.Calls.Count | Should -Be 0
        $script:Context.Restore.CleanupRefs.Count | Should -Be 0
    }

    It 'accepts the defaults: attach, the closed profile and the automatic identity, with a recovery point given by the option or by the context' {
        $script:Option = Get-VmOptionSet -Override @{ stagingProfile = $null; restoreIdentity = $null; recoveryPoint = $null }
        $script:Context.Restore.RecoveryPoint = [pscustomobject]@{ id = $script:PointId }
        $answer = Invoke-VmProvider -Preflight
        $answer.Count | Should -Be 1
        @($answer[0].checks | Where-Object { $_.id -ceq 'retention' }).Count | Should -Be 1
        ($answer[0].checks | Where-Object { $_.id -ceq 'retention' }).state | Should -BeExactly 'pass'
    }

    It 'accepts <Name> as the edge of its range' -ForEach @(
        @{ Name = 'timeoutMinutes 1'; Override = @{ timeoutMinutes = 1 } }
        @{ Name = 'timeoutMinutes 1440'; Override = @{ timeoutMinutes = 1440 } }
        @{ Name = 'propagationBudgetSeconds 1'; Override = @{ propagationBudgetSeconds = 1 } }
        @{ Name = 'propagationBudgetSeconds 3600'; Override = @{ propagationBudgetSeconds = 3600 } }
    ) {
        $script:Option = Get-VmOptionSet -Override $Override
        $answer = Invoke-VmProvider -Preflight
        $answer.Count | Should -Be 1
        @($answer[0].checks).Count | Should -Be 9
    }
}

Describe 'the pre-flight' {

    BeforeEach {
        Start-VmScenario
    }

    It 'answers exactly one object with the nine checks in the fixed order, every one passing, and sends only reads' {
        $answer = Invoke-VmProvider -Preflight
        $answer.Count | Should -Be 1
        @($answer[0].PSObject.Properties.Name) | Should -Be @('checks')
        @($answer[0].checks | ForEach-Object { $_.id }) | Should -Be $script:CheckOrder
        foreach ($check in $answer[0].checks) {
            $check.state | Should -BeExactly 'pass' -Because "the check $($check.id)"
            $check.reason | Should -BeNullOrEmpty
        }
        @($script:Az.Calls | Where-Object { $_.Method -cne 'GET' }).Count | Should -Be 0
        @($script:Az.Violations).Count | Should -Be 0
        $script:Context.Restore.CleanupRefs.Count | Should -Be 0
    }

    It 'checks the closed profile with the identity of the vault: the pre-flight reads the custom role by its name and still writes nothing' {
        Start-VmScenario -Setting @{ VaultIdentity = $true } -Override @{ stagingProfile = $null; restoreIdentity = $null }
        $answer = Invoke-VmProvider -Preflight
        @($answer[0].checks | Where-Object { $_.state -cne 'pass' }).Count | Should -Be 0
        $read = Get-PathCall -Method 'GET' -Pattern 'roleDefinitions$'
        $read.Count | Should -Be 1
        $read[0].UriParameter['$filter'] | Should -BeExactly "roleName eq '$script:RoleName'"
        @($script:Az.Calls | Where-Object { $_.Method -cne 'GET' }).Count | Should -Be 0
    }

    It 'asks the permissions of the caller at the vault, the source machine and the twin group, with the actions of the table of the provider' {
        [void](Invoke-VmProvider -Preflight)
        $permission = @($script:Az.Calls | Where-Object { $_.Path -match 'Microsoft\.Authorization/permissions$' })
        @($permission | ForEach-Object { $_.Path }) | Should -Be @("$script:VaultId/providers/Microsoft.Authorization/permissions", "$script:SourceVmId/providers/Microsoft.Authorization/permissions", "$script:GroupId/providers/Microsoft.Authorization/permissions")
    }

    It 'reports <Name> as unavailable(<Reason>) of the check <Check> and writes nothing' -ForEach $script:PreflightCase {
        Start-VmScenario -Setting $Setting -Override $Override
        $answer = Invoke-VmProvider -Preflight
        $answer.Count | Should -Be 1
        $check = @($answer[0].checks | Where-Object { $_.id -ceq $Check })
        $check.Count | Should -Be 1
        $check[0].state | Should -BeExactly 'unavailable'
        $check[0].reason | Should -BeExactly $Reason
        @($answer[0].checks | ForEach-Object { $_.id }) | Should -Be $script:CheckOrder
        @($script:Az.Calls | Where-Object { $_.Method -cne 'GET' }).Count | Should -Be 0
        $script:Context.Restore.CleanupRefs.Count | Should -Be 0
    }

    It 'passes the key-access check for an encrypted source when a disk encryption set is given' {
        Start-VmScenario -Setting @{ Encrypted = $true } -Override @{ diskEncryptionSetId = "/subscriptions/$script:Sub/resourceGroups/rg-keys/providers/Microsoft.Compute/diskEncryptionSets/des-01" }
        $answer = Invoke-VmProvider -Preflight
        ($answer[0].checks | Where-Object { $_.id -ceq 'key-access' }).state | Should -BeExactly 'pass'
    }

    It 'uses options.subnetId when it is given and then does not read the twin network' {
        Start-VmScenario -Setting @{ SubnetName = @('snet-data') } -Override @{ subnetId = "$script:VnetId/subnets/snet-data" }
        $answer = Invoke-VmProvider -Preflight
        ($answer[0].checks | Where-Object { $_.id -ceq 'target-vnet' }).state | Should -BeExactly 'pass'
        (Get-PathCall -Method 'GET' -Pattern 'virtualNetworks/vnet-twin$').Count | Should -Be 0
    }

    It 'reads at most five pages of the SKU list and then calls the size unknown' {
        Start-VmScenario
        $script:Cloud.S['Pages'] = 0
        [void](Set-AzRestRoutes -State $script:Az -Route @(@{ Method = 'GET'; Pattern = "/subscriptions/$script:Sub/providers/Microsoft\.Compute/skus`$"; Reply = {
                        $global:VmTestCloud.S['Pages'] = $global:VmTestCloud.S['Pages'] + 1
                        @{ value = @(@{ resourceType = 'virtualMachines'; name = 'Standard_Other'; capabilities = @() }); nextLink = "https://management.example.invalid/subscriptions/x/providers/Microsoft.Compute/skus?api-version=2021-07-01&`$skiptoken=page$($global:VmTestCloud.S['Pages'])" }
                    } }))
        $answer = Invoke-VmProvider -Preflight
        ($answer[0].checks | Where-Object { $_.id -ceq 'quota' }).reason | Should -BeExactly 'sku-unknown'
        $script:Cloud.S['Pages'] | Should -Be 5
        (Get-PathCall -Method 'GET' -Pattern 'Microsoft\.Compute/skus$').Count | Should -Be 5
    }

    It 'follows the continuation of the SKU list to the page that holds the size and sends its token unescaped, with no api-version of its own' {
        Start-VmScenario
        [void](Set-AzRestRoutes -State $script:Az -Route @(@{ Method = 'GET'; Pattern = "/subscriptions/$script:Sub/providers/Microsoft\.Compute/skus`$"; Reply = {
                        param($call)
                        $setting = $global:VmTestCloud.S
                        if ($call.UriParameter.ContainsKey('$skiptoken')) {
                            return @{ value = @(@{ resourceType = 'virtualMachines'; name = $setting.SkuName; family = $setting.Family; capabilities = @(@{ name = 'vCPUs'; value = $setting.Vcpu }); restrictions = @() }) }
                        }
                        @{ value = @(@{ resourceType = 'virtualMachines'; name = 'Standard_Other'; capabilities = @() }); nextLink = 'https://management.example.invalid/subscriptions/x/providers/Microsoft.Compute/skus?api-version=2021-07-01&%24skiptoken=a%2Fb%3D%3D' }
                    } }))
        $answer = Invoke-VmProvider -Preflight
        ($answer[0].checks | Where-Object { $_.id -ceq 'quota' }).state | Should -BeExactly 'pass'
        $page = Get-PathCall -Method 'GET' -Pattern 'Microsoft\.Compute/skus$'
        $page.Count | Should -Be 2
        $page[1].UriParameter['$skiptoken'] | Should -BeExactly 'a/b=='
        $page[1].UriParameter.ContainsKey('api-version') | Should -BeFalse
    }

    It 'takes the compute subnet whatever the letter case of its name' {
        Start-VmScenario -Setting @{ SubnetName = @('SNET-COMPUTE') }
        $answer = Invoke-VmProvider -Preflight
        ($answer[0].checks | Where-Object { $_.id -ceq 'target-vnet' }).state | Should -BeExactly 'pass'
    }

    It 'is a real run that stops at an unavailable check: the result holds the checks, no timing, no ref, no failure and not one write' {
        Start-VmScenario -Setting @{ SkuRestricted = $true }
        $answer = Invoke-VmProvider
        $answer.Count | Should -Be 1
        $result = $answer[0]
        ($result.preflight.checks | Where-Object { $_.id -ceq 'quota' }).reason | Should -BeExactly 'sku-restricted'
        $result.requestedAt | Should -BeNullOrEmpty
        $result.jobStartedAt | Should -BeNullOrEmpty
        $result.jobCompletedAt | Should -BeNullOrEmpty
        $result.dataReadyAt | Should -BeNullOrEmpty
        $result.recoveryPoint | Should -BeNullOrEmpty
        @($result.restoredRefs).Count | Should -Be 0
        @($result.cleanupRefs).Count | Should -Be 0
        $result.PSObject.Properties.Name | Should -Not -Contain 'failure'
        @($script:Az.Calls | Where-Object { $_.Method -cne 'GET' }).Count | Should -Be 0
        $script:Context.Restore.CleanupRefs.Count | Should -Be 0
        $converted = ConvertTo-RestoreModuleResult -Result $result
        $converted.coverage.state | Should -BeExactly 'unavailable'
        $converted.coverage.reason | Should -BeExactly 'quota'
    }
}

Describe 'a complete restore: attach, the shared-key staging profile and the caller as the identity' {

    BeforeAll {
        Start-VmScenario -Setting @{ DataDisk = 1; DiskConfiguration = @{ includedDiskList = @(@{ name = 'datadisk_0'; lun = 2 }) } }
        $script:Answer = Invoke-VmProvider
        $script:Result = $script:Answer[0]
        $script:Write = Get-WriteCall
    }

    It 'returns exactly one object, the restore-provider-result result, with the nine checks passing and no failure and no finding' {
        $script:Answer.Count | Should -Be 1
        $script:Result.provider.id | Should -BeExactly 'azure-backup-vm'
        $script:Result.provider.kind | Should -BeExactly 'native'
        $script:Result.PSObject.Properties.Name | Should -Not -Contain 'failure'
        $script:Result.PSObject.Properties.Name | Should -Not -Contain 'findings'
        @($script:Result.preflight.checks | ForEach-Object { $_.id }) | Should -Be $script:CheckOrder
        @($script:Result.preflight.checks | Where-Object { $_.state -cne 'pass' }).Count | Should -Be 0
    }

    It 'writes only inside the twin group and sends the one restore request: nothing toward the source group, the source machine or the vault, no original location and no public IP' {
        $post = @($script:Write | Where-Object { $_.Method -ceq 'POST' })
        $post.Count | Should -Be 1
        $post[0].Path | Should -BeExactly "$script:PointId/restore"
        foreach ($call in @($script:Write | Where-Object { $_.Method -cne 'POST' })) {
            $call.Path | Should -BeLike "$script:GroupId/*" -Because "the write $($call.Method) $($call.Path)"
            $call.Path | Should -Not -Match 'rg-source|rg-vault|rg-forge-cell-src'
        }
        foreach ($call in $script:Write) {
            (ConvertTo-Json -InputObject $call.Body -Depth 20 -Compress) | Should -Not -Match '(?i)OriginalLocation|publicIP'
        }
        @($script:Write | Where-Object { $_.Method -ceq 'PUT' }).Count | Should -Be 3
        @($script:Write | Where-Object { $_.Method -ceq 'PATCH' }).Count | Should -Be 2
        @($script:Az.Violations).Count | Should -Be 0
    }

    It 'sends the restore request as RestoreDisks into the twin group, with the staging account and the region of the twin' {
        $properties = $script:Cloud.Post[0].Body['properties']
        $properties['objectType'] | Should -BeExactly 'IaasVMRestoreRequest'
        $properties['recoveryType'] | Should -BeExactly 'RestoreDisks'
        $properties['recoveryPointId'] | Should -BeExactly '1103801683491530'
        $properties['sourceResourceId'] | Should -BeExactly $script:SourceVmId
        $properties['targetResourceGroupId'] | Should -BeExactly $script:GroupId
        $properties['storageAccountId'] | Should -BeExactly $script:StagingId
        $properties['region'] | Should -BeExactly 'westus'
        $properties['restoreWithManagedDisks'] | Should -BeTrue
        $properties.ContainsKey('targetVirtualMachineId') | Should -BeFalse
        $properties.ContainsKey('identityInfo') | Should -BeFalse
        $script:Cloud.Post[0].ApiVersion | Should -BeExactly (Get-AzureBackupApiVersion -Family 'RecoveryServicesBackup')
    }

    It 'creates the staging account with the profile that was asked for: shared-key access on and the firewall open, Standard_LRS, TLS 1.2 and no public blob access' {
        $call = Get-FirstCall -Method 'PUT' -Pattern 'storageAccounts/'
        $call.Path | Should -BeExactly $script:StagingId
        $call.Body['sku']['name'] | Should -BeExactly 'Standard_LRS'
        $call.Body['kind'] | Should -BeExactly 'StorageV2'
        $call.Body['location'] | Should -BeExactly 'westus'
        $setting = $call.Body['properties']
        $setting['allowSharedKeyAccess'] | Should -BeTrue
        $setting['networkAcls']['defaultAction'] | Should -BeExactly 'Allow'
        $setting['minimumTlsVersion'] | Should -BeExactly 'TLS1_2'
        $setting['allowBlobPublicAccess'] | Should -BeFalse
        $setting['supportsHttpsTrafficOnly'] | Should -BeTrue
        $call.ApiVersion | Should -BeExactly (Get-AzureBackupApiVersion -Family 'Storage')
    }

    It 'creates the network interface in the compute subnet with no public IP and the machine with createOption Attach for the OS disk and the data disk' {
        $nic = Get-FirstCall -Method 'PUT' -Pattern 'networkInterfaces/'
        $nic.Path | Should -BeExactly $script:NicId
        $configuration = @($nic.Body['properties']['ipConfigurations'])
        $configuration.Count | Should -Be 1
        $configuration[0]['properties']['subnet']['id'] | Should -BeExactly $script:SubnetId
        $configuration[0]['properties'].ContainsKey('publicIPAddress') | Should -BeFalse
        (ConvertTo-Json -InputObject $nic.Body -Depth 20 -Compress) | Should -Not -Match '(?i)publicIP'
        $vm = Get-FirstCall -Method 'PUT' -Pattern 'virtualMachines/'
        $vm.Path | Should -BeExactly $script:VmId
        $storage = $vm.Body['properties']['storageProfile']
        $storage['osDisk']['createOption'] | Should -BeExactly 'Attach'
        $storage['osDisk']['osType'] | Should -BeExactly 'Linux'
        $storage['osDisk']['managedDisk']['id'] | Should -BeExactly (Get-ResourceId -Type 'Microsoft.Compute/disks' -Name 'vm-source-01_osdisk_1_aaa')
        $data = @($storage['dataDisks'])
        $data.Count | Should -Be 1
        $data[0]['createOption'] | Should -BeExactly 'Attach'
        $data[0]['lun'] | Should -Be 2
        $data[0]['managedDisk']['id'] | Should -BeExactly (Get-ResourceId -Type 'Microsoft.Compute/disks' -Name 'vm-source-01_datadisk_0_bbb')
        $vm.Body['properties']['hardwareProfile']['vmSize'] | Should -BeExactly 'Standard_D2s_v3'
        @($vm.Body['properties']['networkProfile']['networkInterfaces'])[0]['id'] | Should -BeExactly $script:NicId
        $vm.Body['properties'].ContainsKey('osProfile') | Should -BeFalse
    }

    It 'records the refs in the order vm, network-interface, storage-account, restored-disk-set, each before the call that creates its resource' {
        @(Get-RefKind) | Should -Be $script:AllKind
        $staging = Get-FirstCall -Method 'PUT' -Pattern 'storageAccounts/'
        @($script:Cloud.Snapshot[$staging.Index] | ForEach-Object { $_.kind }) | Should -Be @('vm', 'network-interface', 'storage-account')
        foreach ($call in @($staging, (Get-FirstCall -Method 'PUT' -Pattern 'networkInterfaces/'), (Get-FirstCall -Method 'PUT' -Pattern 'virtualMachines/'))) {
            @($script:Cloud.Snapshot[$call.Index] | Where-Object { $_.resourceId -ceq $call.Path }).Count | Should -Be 1 -Because "the ref of $($call.Path) comes before its creation"
        }
        @($script:Cloud.Snapshot[$script:Cloud.Post[0].Index] | ForEach-Object { $_.kind }) | Should -Be $script:AllKind
    }

    It 'reads requestedAt once before the single request, writes it with the vault into the scope-level ref and adds the jobId after the trigger' {
        $post = $script:Cloud.Post[0]
        $atTrigger = Get-DiskSetProof -Snapshot $script:Cloud.Snapshot[$post.Index]
        $atTrigger.resourceId | Should -BeExactly $script:GroupId
        $atTrigger.vaultId | Should -BeExactly $script:VaultId
        $atTrigger.PSObject.Properties.Name | Should -Not -Contain 'jobId'
        $requested = [datetimeoffset]::Parse($atTrigger.requestedAt, [cultureinfo]::InvariantCulture).UtcDateTime
        $requested | Should -BeLessOrEqual $script:Cloud.TriggerAt
        $nic = Get-FirstCall -Method 'PUT' -Pattern 'networkInterfaces/'
        (Get-DiskSetProof -Snapshot $script:Cloud.Snapshot[$nic.Index]).jobId | Should -BeExactly 'job-restore-01'
        $script:Result.requestedAt | Should -BeExactly $atTrigger.requestedAt
        $script:Cloud.Post.Count | Should -Be 1
    }

    It 'finds the job by listing when the trigger does not name it: the one restore job that started at or after requestedAt, never the older one' {
        (Get-DiskSetProof -Snapshot @($script:Context.Restore.CleanupRefs)).jobId | Should -BeExactly 'job-restore-01'
        (Get-PathCall -Method 'GET' -Pattern 'backupJobs/job-restore-old$').Count | Should -Be 0
    }

    It 'carries the timings: requestedAt of the call, the start and the end of the platform job, and the moment the machine is ready' {
        $job = @($script:Cloud.Job | Where-Object { $_.Name -ceq 'job-restore-01' })[0]
        $started = [datetimeoffset]::Parse($script:Result.jobStartedAt, [cultureinfo]::InvariantCulture).UtcDateTime
        $completed = [datetimeoffset]::Parse($script:Result.jobCompletedAt, [cultureinfo]::InvariantCulture).UtcDateTime
        $ready = [datetimeoffset]::Parse($script:Result.dataReadyAt, [cultureinfo]::InvariantCulture).UtcDateTime
        $requested = [datetimeoffset]::Parse($script:Result.requestedAt, [cultureinfo]::InvariantCulture).UtcDateTime
        [math]::Abs(($started - $job.Start.ToUniversalTime()).TotalMilliseconds) | Should -BeLessThan 1
        [math]::Abs(($completed - $job.End.ToUniversalTime()).TotalMilliseconds) | Should -BeLessThan 1
        $ready | Should -BeGreaterOrEqual $requested
    }

    It 'names the recovery point that was used, with its tier and consistency' {
        $point = $script:Result.recoveryPoint
        $point.id | Should -BeExactly $script:PointId
        $point.createdAt | Should -BeExactly '2026-11-03T14:09:19.4822901Z'
        $point.tier | Should -BeExactly 'snapshot'
        $point.consistency | Should -BeExactly 'crash'
        $point.source | Should -BeExactly 'azure-backup'
    }

    It 'hands the machine and one disk for each disk to the next stages in restoredRefs, each with the point and the vault' {
        $refs = @($script:Result.restoredRefs)
        $refs.Count | Should -Be 3
        $refs[0].kind | Should -BeExactly 'vm'
        $refs[0].resourceId | Should -BeExactly $script:VmId
        @($refs | Select-Object -Skip 1 | ForEach-Object { $_.kind } | Sort-Object -Unique) | Should -Be @('disk')
        @($refs | ForEach-Object { $_.shape } | Sort-Object -Unique) | Should -Be @('vm-disk')
        foreach ($ref in $refs) {
            $ref.restorePointId | Should -BeExactly $script:PointId
            $ref.sourceVaultId | Should -BeExactly $script:VaultId
        }
        $expected = @((Get-ResourceId -Type 'Microsoft.Compute/disks' -Name 'vm-source-01_osdisk_1_aaa'), (Get-ResourceId -Type 'Microsoft.Compute/disks' -Name 'vm-source-01_datadisk_0_bbb')) | Sort-Object
        @($refs | Select-Object -Skip 1 | ForEach-Object { $_.resourceId } | Sort-Object) | Should -Be $expected
    }

    It 'removes only the staging account at the end and hands the machine, the interface and the disk set over in cleanupRefs, in that order' {
        @($script:Cloud.Deleted) | Should -Be @($script:StagingId)
        @($script:Result.cleanupRefs | ForEach-Object { $_.kind }) | Should -Be @('vm', 'network-interface', 'restored-disk-set')
        $script:Cloud.Resource.ContainsKey($script:VmId.ToLowerInvariant()) | Should -BeTrue
        $script:Cloud.Resource.ContainsKey($script:NicId.ToLowerInvariant()) | Should -BeTrue
        $script:Cloud.Resource.ContainsKey($script:StagingId.ToLowerInvariant()) | Should -BeFalse
        @($script:Cloud.Resource.Keys | Where-Object { $_ -match '/disks/' }).Count | Should -Be 2
    }

    It 'tags the restored disks, the interface and the machine with the run tags, and the staging account with the same tags plus its role' {
        $disk = @($script:Write | Where-Object { $_.Method -ceq 'PATCH' })
        $disk.Count | Should -Be 2
        foreach ($call in $disk) { $call.Body['tags']['drillId'] | Should -BeExactly $script:Run }
        $plain = (Get-FirstCall -Method 'PUT' -Pattern 'networkInterfaces/').Body['tags']
        $vmTag = (Get-FirstCall -Method 'PUT' -Pattern 'virtualMachines/').Body['tags']
        $stagingTag = (Get-FirstCall -Method 'PUT' -Pattern 'storageAccounts/').Body['tags']
        $plain['drillId'] | Should -BeExactly $script:Run
        @($vmTag.Keys | Sort-Object) | Should -Be @($plain.Keys | Sort-Object)
        foreach ($key in $plain.Keys) { $vmTag[$key] | Should -BeExactly $plain[$key] }
        $stagingTag['drillId'] | Should -BeExactly $script:Run
        $stagingTag.Count | Should -BeGreaterThan $plain.Count
    }

    It 'converts to a valid stage-module result with complete coverage and canonical measurement names only' {
        $converted = ConvertTo-RestoreModuleResult -Result $script:Result
        $converted.coverage.state | Should -BeExactly 'complete'
        @($converted.measurements | ForEach-Object { $_.name } | Where-Object { $script:CanonicalMeasurement -cnotcontains $_ }).Count | Should -Be 0
        @($converted.measurements | ForEach-Object { $_.name }) | Should -Contain 'restore.data.ready'
        $validation = Test-StageModuleResult -Result $converted
        $validation.Valid | Should -BeTrue
        @($validation.Errors).Count | Should -Be 0
        @($validation.Warnings).Count | Should -Be 0
    }

    It 'finishes the reads of the pre-flight before the first write and assigns no role when the caller is the identity' {
        $firstWrite = @($script:Az.Calls | Where-Object { $_.Method -cne 'GET' })[0].Index
        $lastCheck = (@($script:Az.Calls | Where-Object { $_.Path -match 'Microsoft\.Authorization/permissions$|/usages$|/skus$' } | ForEach-Object { $_.Index }) | Measure-Object -Maximum).Maximum
        $lastCheck | Should -BeLessThan $firstWrite
        @($script:Az.Calls | Where-Object { $_.Path -match 'roleAssignments' }).Count | Should -Be 0
        @(Get-RefKind | Where-Object { $_ -ceq 'role-assignment' }).Count | Should -Be 0
    }
}

Describe 'the run tags' {

    BeforeAll {
        Mock Get-ForgeRunTag -MockWith {
            $marker = $(if ($Role) { "marker-role-$Role" } else { 'marker-plain' })
            @{ drillId = $RunId; 'test-marker' = $marker }
        }
        Start-VmScenario
        $script:Result = (Invoke-VmProvider)[0]
        $script:Write = Get-WriteCall
    }

    It 'asks Get-ForgeRunTag twice, once with the role restore-staging and once without a role, and the calls bind no -Lab and no -Now' {
        Should -Invoke Get-ForgeRunTag -Times 2 -Exactly -Scope Describe
        Should -Invoke Get-ForgeRunTag -Times 1 -Exactly -Scope Describe -ParameterFilter { $Role -ceq 'restore-staging' }
        Should -Invoke Get-ForgeRunTag -Times 1 -Exactly -Scope Describe -ParameterFilter { -not $Role }
        $script:Result.PSObject.Properties.Name | Should -Not -Contain 'failure'
    }

    It 'puts the whole map of the role call into the create call of the staging account, and nothing else' {
        $tag = (Get-FirstCall -Method 'PUT' -Pattern 'storageAccounts/').Body['tags']
        @($tag.Keys | Sort-Object) | Should -Be @('drillId', 'test-marker')
        $tag['test-marker'] | Should -BeExactly 'marker-role-restore-staging'
    }

    It 'puts the whole map of the call without a role into the network interface, the machine and every restored disk' {
        $set = @((Get-FirstCall -Method 'PUT' -Pattern 'networkInterfaces/').Body['tags'], (Get-FirstCall -Method 'PUT' -Pattern 'virtualMachines/').Body['tags'])
        foreach ($call in @($script:Write | Where-Object { $_.Method -ceq 'PATCH' })) { $set += $call.Body['tags'] }
        $set.Count | Should -Be 4
        foreach ($tag in $set) {
            @($tag.Keys | Sort-Object) | Should -Be @('drillId', 'test-marker')
            $tag['test-marker'] | Should -BeExactly 'marker-plain'
        }
    }

    It 'makes no forbidden write' {
        (Get-ForbiddenWrite).Count | Should -Be 0
    }
}

Describe 'the closed staging profile with the system identity of the vault' {

    BeforeAll {
        Start-VmScenario -Setting @{ VaultIdentity = $true } -Override @{ stagingProfile = $null; restoreIdentity = $null }
        $script:Result = (Invoke-VmProvider)[0]
        $script:Write = Get-WriteCall
        $script:Assignment = Get-FirstCall -Method 'PUT' -Pattern 'roleAssignments/'
    }

    It 'completes, and the result carries no failure' {
        $script:Result.PSObject.Properties.Name | Should -Not -Contain 'failure'
        @($script:Result.restoredRefs).Count | Should -Be 3
        @($script:Result.cleanupRefs | ForEach-Object { $_.kind }) | Should -Be @('vm', 'network-interface', 'restored-disk-set')
    }

    It 'gives the custom role of the platform to the principal of the vault at the twin group alone, marked with the run id' {
        $script:Assignment.Path | Should -BeLike "$script:GroupId/providers/Microsoft.Authorization/roleAssignments/*"
        $body = $script:Assignment.Body['properties']
        $body['principalId'] | Should -BeExactly $script:PrincipalId
        $body['roleDefinitionId'] | Should -BeExactly $script:RoleId
        $body['principalType'] | Should -BeExactly 'ServicePrincipal'
        $body['description'] | Should -BeExactly "drillId=$script:Run"
        @($script:Az.Calls | Where-Object { $_.Method -ceq 'PUT' -and $_.Path -match 'roleAssignments/' }).Count | Should -Be 1
    }

    It 'holds the role while the work and its finally run: assigned before the first create, revoked after the staging account is removed' {
        $assign = $script:Assignment.Index
        $stagingPut = (Get-FirstCall -Method 'PUT' -Pattern 'storageAccounts/').Index
        $vmPut = (Get-FirstCall -Method 'PUT' -Pattern 'virtualMachines/').Index
        $stagingDelete = (Get-FirstCall -Method 'DELETE' -Pattern 'storageAccounts/').Index
        $revoke = (Get-FirstCall -Method 'DELETE' -Pattern 'roleAssignments/').Index
        $assign | Should -BeLessThan $stagingPut
        $vmPut | Should -BeLessThan $stagingDelete
        $stagingDelete | Should -BeLessThan $revoke
        @($script:Cloud.Deleted)[-1] | Should -BeLike '*roleAssignments/*'
        @($script:Result.cleanupRefs | Where-Object { $_.kind -ceq 'role-assignment' }).Count | Should -Be 0
    }

    It 'records the role assignment ref before it assigns the role' {
        $atAssign = $script:Cloud.Snapshot[$script:Assignment.Index]
        @($atAssign | Where-Object { $_.kind -ceq 'role-assignment' }).Count | Should -Be 1
        @($atAssign | Where-Object { $_.kind -ceq 'role-assignment' })[0].resourceId | Should -BeExactly $script:Assignment.Path
    }

    It 'asks for the identity-based restore: the identity of the vault and the staging account as its target' {
        $properties = $script:Cloud.Post[0].Body['properties']
        $properties['identityInfo']['isSystemAssignedIdentity'] | Should -BeTrue
        $properties['identityBasedRestoreDetails']['targetStorageAccountId'] | Should -BeExactly $script:StagingId
        $properties['recoveryType'] | Should -BeExactly 'RestoreDisks'
    }

    It 'creates the staging account closed: no shared-key access, the firewall denies all but the trusted Microsoft services' {
        $setting = (Get-FirstCall -Method 'PUT' -Pattern 'storageAccounts/').Body['properties']
        $setting['allowSharedKeyAccess'] | Should -BeFalse
        $setting['networkAcls']['defaultAction'] | Should -BeExactly 'Deny'
        $setting['networkAcls']['bypass'] | Should -BeExactly 'AzureServices'
        $setting['minimumTlsVersion'] | Should -BeExactly 'TLS1_2'
        $setting['allowBlobPublicAccess'] | Should -BeFalse
    }

    It 'makes no forbidden write: the role assignment is inside the twin group too' {
        (Get-ForbiddenWrite).Count | Should -Be 0
    }
}

Describe 'the custom role of the vault identity: the whole definition is judged, and nothing is created before it is' {

    It 'refuses <Name> in the pre-flight: the check role is unavailable with the reason <Reason>, no other check is, and nothing is written' -ForEach $script:RoleCase {
        Start-VmScenario -Setting (Get-VmRoleSetting -Case $Case) -Override @{ stagingProfile = $null; restoreIdentity = $null }
        $answer = Invoke-VmProvider -Preflight
        $answer.Count | Should -Be 1
        @($answer[0].checks | Where-Object { $_.state -ceq 'unavailable' } | ForEach-Object { $_.id }) | Should -Be @('role')
        @($answer[0].checks | Where-Object { $_.id -ceq 'role' })[0].reason | Should -BeExactly $Reason
        @($answer[0].checks | ForEach-Object { $_.id }) | Should -Be $script:CheckOrder
        (Get-WriteCall).Count | Should -Be 0
        $script:Context.Restore.CleanupRefs.Count | Should -Be 0
    }

    It 'refuses <Name> in a call: unavailable(role) with <Reason>, nothing is created, assigned or recorded, and the role helper is not asked' -ForEach $script:RoleCase {
        Mock Resolve-RestoreRoleDefinition -ModuleName RestoreRole -MockWith { [pscustomobject]@{ Id = $RoleDefinition.Id; Actions = [string[]]@($RoleDefinition.Actions) } }
        Start-VmScenario -Setting (Get-VmRoleSetting -Case $Case) -Override @{ stagingProfile = $null; restoreIdentity = $null }
        $answer = Invoke-VmProvider
        $answer.Count | Should -Be 1
        $outcome = $answer[0]
        @($outcome.preflight.checks | Where-Object { $_.state -ceq 'unavailable' } | ForEach-Object { $_.id }) | Should -Be @('role')
        @($outcome.preflight.checks | Where-Object { $_.id -ceq 'role' })[0].reason | Should -BeExactly $Reason
        $outcome.PSObject.Properties.Name | Should -Not -Contain 'failure'
        Should -Invoke Resolve-RestoreRoleDefinition -ModuleName RestoreRole -Times 0 -Exactly
        (Get-WriteCall).Count | Should -Be 0 -Because 'the role is not assigned, no resource is created and the restore is not requested'
        (Get-RoleAssignmentPut).Count | Should -Be 0
        $script:Context.Restore.CleanupRefs.Count | Should -Be 0
        $outcome.recoveryPoint | Should -BeNullOrEmpty
        @($outcome.restoredRefs).Count | Should -Be 0
        @($outcome.cleanupRefs).Count | Should -Be 0
        $converted = ConvertTo-RestoreModuleResult -Result $outcome
        $converted.coverage.state | Should -BeExactly 'unavailable'
        $converted.coverage.reason | Should -BeExactly 'role'
        (Test-StageModuleResult -Result $converted).Valid | Should -BeTrue
        @($script:Az.Violations).Count | Should -Be 0
    }

    It 'assigns no role for a definition with a star in its data actions, with the real role helper behind the provider' {
        Start-VmScenario -Setting (Get-VmRoleSetting -Case 'roledef-data-star') -Override @{ stagingProfile = $null; restoreIdentity = $null }
        $outcome = (Invoke-VmProvider)[0]
        (Get-RoleAssignmentPut).Count | Should -Be 0 -Because 'the real helper reads the actions only, so the provider is the one guard against the data actions'
        (Get-WriteCall).Count | Should -Be 0
        @($outcome.preflight.checks | Where-Object { $_.id -ceq 'role' })[0].reason | Should -BeExactly 'role-definition-privileged'
    }

    It 'shows that the real role helper alone would assign that role: it is handed the actions only and cannot see the data actions' {
        Start-VmScenario -Setting (Get-VmRoleSetting -Case 'roledef-data-star')
        $grant = Invoke-WithRestoreRole -PrincipalId $script:PrincipalId -Scope $script:GroupId -RoleDefinition @{ Id = $script:RoleId; Actions = $script:RoleAction } -PropagationBudgetSeconds 5 -Probe { $true } -Context $script:Context -ScriptBlock { 'ran' }
        $grant.State | Should -BeExactly 'completed'
        (Get-RoleAssignmentPut).Count | Should -Be 1
    }

    It 'reads the role again right before the first write and stops when the definition has become one that it refuses: nothing is created, assigned or recorded, and the role helper is not asked' {
        Mock Resolve-RestoreRoleDefinition -ModuleName RestoreRole -MockWith { [pscustomobject]@{ Id = $RoleDefinition.Id; Actions = [string[]]@($RoleDefinition.Actions) } }
        $good = @(New-VmRoleDefinition -Permission @(New-VmPermission -Action $script:RoleAction))
        $changed = @(New-VmRoleDefinition -Permission @(New-VmPermission -Action $script:RoleAction -DataAction @('*')))
        Start-VmScenario -Setting @{ VaultIdentity = $true; RoleList = $good; RoleListLater = $changed } -Override @{ stagingProfile = $null; restoreIdentity = $null }
        $outcome = (Invoke-VmProvider)[0]
        (Get-PathCall -Method 'GET' -Pattern 'roleDefinitions$').Count | Should -Be 2
        @($outcome.preflight.checks | Where-Object { $_.state -ceq 'unavailable' } | ForEach-Object { $_.id }) | Should -Be @('role')
        @($outcome.preflight.checks | Where-Object { $_.id -ceq 'role' })[0].reason | Should -BeExactly 'role-definition-privileged'
        $outcome.PSObject.Properties.Name | Should -Not -Contain 'failure'
        Should -Invoke Resolve-RestoreRoleDefinition -ModuleName RestoreRole -Times 0 -Exactly
        (Get-WriteCall).Count | Should -Be 0
        (Get-RoleAssignmentPut).Count | Should -Be 0
        $script:Context.Restore.CleanupRefs.Count | Should -Be 0
    }

    It 'reads the role definition twice in a call that completes: in the pre-flight and again before the first write' {
        Start-VmScenario -Setting @{ VaultIdentity = $true } -Override @{ stagingProfile = $null; restoreIdentity = $null }
        $outcome = (Invoke-VmProvider)[0]
        $outcome.PSObject.Properties.Name | Should -Not -Contain 'failure'
        $read = Get-PathCall -Method 'GET' -Pattern 'roleDefinitions$'
        $read.Count | Should -Be 2
        $firstWrite = @($script:Az.Calls | Where-Object { $_.Method -cne 'GET' })[0]
        $read[1].Index | Should -BeLessThan $firstWrite.Index
        $read[0].Index | Should -BeLessThan $read[1].Index
    }

    It 'grants a definition with two blocks of permissions and concrete data actions, and hands the helper its id and every action as it was read, in order: none dropped, none added, none merged' {
        Mock Resolve-RestoreRoleDefinition -ModuleName RestoreRole -MockWith { [pscustomobject]@{ Id = $RoleDefinition.Id; Actions = [string[]]@($RoleDefinition.Actions) } }
        $first = @('Microsoft.Resources/subscriptions/resourceGroups/read', 'Microsoft.Compute/disks/write', 'Microsoft.Compute/disks/read', 'Microsoft.Authorization/locks/read')
        $second = @('Microsoft.Storage/storageAccounts/blobServices/containers/read', 'Microsoft.Authorization/roleAssignments/read', 'Microsoft.Compute/disks/read')
        $role = New-VmRoleDefinition -Permission @((New-VmPermission -Action $first -DataAction @('Microsoft.Storage/storageAccounts/blobServices/containers/blobs/read')), (New-VmPermission -Action $second))
        Start-VmScenario -Setting @{ VaultIdentity = $true; RoleList = @($role) } -Override @{ stagingProfile = $null; restoreIdentity = $null }
        $outcome = (Invoke-VmProvider)[0]
        $outcome.PSObject.Properties.Name | Should -Not -Contain 'failure'
        $expectedList = (@($first) + @($second)) -join '|'
        # the filter is text, so that it does not depend on the scope that Pester runs it in
        $filter = [scriptblock]::Create("`$RoleDefinition.Id -ceq '$script:RoleId' -and @(`$RoleDefinition.Actions).Count -eq 7 -and (@(`$RoleDefinition.Actions) -join '|') -ceq '$expectedList'")
        Should -Invoke Resolve-RestoreRoleDefinition -ModuleName RestoreRole -Times 1 -Exactly -ParameterFilter $filter
        (Get-RoleAssignmentPut).Count | Should -Be 1
        (Get-RoleAssignmentPut)[0].Body['properties']['roleDefinitionId'] | Should -BeExactly $script:RoleId
    }

    It 'does not read or judge the custom role when the caller restores, whatever the role definition says' {
        Start-VmScenario -Setting (Get-VmRoleSetting -Case 'roledef-star')
        $outcome = (Invoke-VmProvider)[0]
        $outcome.PSObject.Properties.Name | Should -Not -Contain 'failure'
        (Get-PathCall -Method 'GET' -Pattern 'roleDefinitions$').Count | Should -Be 0
        (Get-RoleAssignmentPut).Count | Should -Be 0
        @($outcome.restoredRefs).Count | Should -Be 3
    }

    It 'judges <Name> as the real Invoke-WithRestoreRole does (the list is <Verdict> by the helper), and says role-definition-privileged or role-definition-invalid for a list that the helper refuses' -ForEach $script:RoleParity {
        $list = @($(if ($Base) { $script:RoleAction } else { @() })) + @($Extra)

        # the provider, on a scenario whose role definition holds that list in one block: its pre-flight sends reads only
        Start-VmScenario -Setting @{ VaultIdentity = $true; RoleList = @(New-VmRoleDefinition -Permission @(New-VmPermission -Action $list)) } -Override @{ stagingProfile = $null; restoreIdentity = $null }
        $answer = Invoke-VmProvider -Preflight
        $check = @($answer[0].checks | Where-Object { $_.id -ceq 'role' })[0]
        if ($Verdict -ceq 'taken') { $check.state | Should -BeExactly 'pass' }
        else {
            $check.state | Should -BeExactly 'unavailable'
            $check.reason | Should -BeExactly $Reason
        }
        (Get-WriteCall).Count | Should -Be 0

        # the real helper, with the same id and the same list, on a scenario of its own
        Start-VmScenario
        $thrown = $null
        $grant = $null
        try { $grant = Invoke-WithRestoreRole -PrincipalId $script:PrincipalId -Scope $script:GroupId -RoleDefinition @{ Id = $script:RoleId; Actions = $list } -PropagationBudgetSeconds 5 -Probe { $true } -Context $script:Context -ScriptBlock { 'ran' } }
        catch { $thrown = $_ }
        if ($Verdict -ceq 'taken') {
            $thrown | Should -BeNullOrEmpty -Because "$thrown"
            $grant.State | Should -BeExactly 'completed'
            (Get-RoleAssignmentPut).Count | Should -Be 1
        }
        else {
            $thrown | Should -Not -BeNullOrEmpty
            $thrown.FullyQualifiedErrorId | Should -BeExactly 'RestoreRoleInvalid'
            (Get-WriteCall).Count | Should -Be 0 -Because 'the helper refuses before it sends anything'
        }
    }

    It 'has the real helper refuse the ids that the provider calls role-definition-invalid: a role of another subscription than the twin and a role of a management group' {
        Start-VmScenario
        foreach ($id in @("/subscriptions/00000000-0000-0000-0000-000000000002/providers/Microsoft.Authorization/roleDefinitions/33333333-3333-3333-3333-333333333333", '/providers/Microsoft.Management/managementGroups/mg-forge/providers/Microsoft.Authorization/roleDefinitions/33333333-3333-3333-3333-333333333333')) {
            $thrown = $null
            try { [void](Invoke-WithRestoreRole -PrincipalId $script:PrincipalId -Scope $script:GroupId -RoleDefinition @{ Id = $id; Actions = $script:RoleAction } -PropagationBudgetSeconds 5 -Probe { $true } -Context $script:Context -ScriptBlock { 'ran' }) }
            catch { $thrown = $_ }
            $thrown | Should -Not -BeNullOrEmpty -Because $id
            $thrown.FullyQualifiedErrorId | Should -BeExactly 'RestoreRoleInvalid'
        }
        (Get-WriteCall).Count | Should -Be 0
    }

    It 'says the four words of a role definition in one place, the judge of AzureBackupRest, and no provider writes one: VM, Disk and Blob call that judge and hold none of the words themselves' {
        $wanted = @('custom-role-ambiguous', 'custom-role-missing', 'role-definition-invalid', 'role-definition-privileged')
        $family = '\A(custom-role|role-definition)-[a-z]+\z'
        $parse = {
            param([string]$Path)
            $tokens = $null
            $errors = $null
            $tree = [System.Management.Automation.Language.Parser]::ParseFile($Path, [ref]$tokens, [ref]$errors)
            $errors.Count | Should -Be 0
            $tree
        }
        $lib = Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'lib'
        $restore = Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'stage-modules' 'restore'
        @(Get-StringConstant -Ast (& $parse (Join-Path $lib 'AzureBackupRest.psm1')) | Where-Object { $_ -cmatch $family } | Sort-Object -Unique) | Should -Be $wanted
        foreach ($name in @('azure-backup-vm.ps1', 'azure-backup-disk.ps1', 'azure-backup-blob.ps1')) {
            $tree = & $parse (Join-Path $restore $name)
            @(Get-StringConstant -Ast $tree | Where-Object { $_ -cmatch $family }).Count | Should -Be 0 -Because "$name takes the four words from the judge and writes none"
            (Get-CommandAst -Ast $tree -Name 'Get-BackupRoleDefinition').Count | Should -Be 1 -Because "$name calls the judge once"
        }
    }
}

Describe 'the Backup-created machine (vmCreation backup-service)' {

    BeforeAll {
        Start-VmScenario -Override @{ vmCreation = 'backup-service' }
        $script:Result = (Invoke-VmProvider)[0]
        $script:Write = Get-WriteCall
    }

    It 'leaves the lease completed, with the job that the result reports (the Backup-created machine completes the restore too)' {
        (Get-VmLease).State | Should -BeExactly 'completed'
        (Get-VmLease).JobId | Should -BeExactly 'job-restore-01'
    }

    It 'sends AlternateLocation with the twin group, the network, the subnet, the staging account and a machine id that the provider chose inside the twin group' {
        $properties = $script:Cloud.Post[0].Body['properties']
        $properties['recoveryType'] | Should -BeExactly 'AlternateLocation'
        $properties['targetVirtualMachineId'] | Should -BeExactly $script:VmId
        $properties['virtualNetworkId'] | Should -BeExactly $script:VnetId
        $properties['subnetId'] | Should -BeExactly $script:SubnetId
        $properties['storageAccountId'] | Should -BeExactly $script:StagingId
        $properties['targetResourceGroupId'] | Should -BeExactly $script:GroupId
        (ConvertTo-Json -InputObject $script:Cloud.Post[0].Body -Depth 20 -Compress) | Should -Not -Match '(?i)OriginalLocation'
    }

    It 'records no ref for the network interface, which the service names, and records the machine ref before the request' {
        @(Get-RefKind) | Should -Be @('vm', 'storage-account', 'restored-disk-set')
        @($script:Cloud.Snapshot[$script:Cloud.Post[0].Index] | ForEach-Object { $_.kind }) | Should -Be @('vm', 'storage-account', 'restored-disk-set')
    }

    It 'creates neither the network interface nor the machine itself, and tags the machine, its interface and the disks as soon as the job lists them' {
        (Get-PathCall -Method 'PUT' -Pattern 'virtualMachines/|networkInterfaces/').Count | Should -Be 0
        $patched = @($script:Write | Where-Object { $_.Method -ceq 'PATCH' } | ForEach-Object { $_.Path })
        $patched | Should -Contain $script:VmId
        $patched | Should -Contain $script:Cloud.ServiceNicId
        @($patched | Where-Object { $_ -match '/disks/' }).Count | Should -Be 2
    }

    It 'hands the machine and the disk set over, removes the staging account, and lists the machine and its disks in restoredRefs' {
        @($script:Cloud.Deleted) | Should -Be @($script:StagingId)
        @($script:Result.cleanupRefs | ForEach-Object { $_.kind }) | Should -Be @('vm', 'restored-disk-set')
        $script:Result.restoredRefs[0].kind | Should -BeExactly 'vm'
        @($script:Result.restoredRefs).Count | Should -Be 3
    }

    It 'makes no forbidden write' {
        (Get-ForbiddenWrite).Count | Should -Be 0
    }
}

Describe 'the zones, the disk encryption set and the order of the LUNs' {

    It 'sends the zone of the point and the disk encryption set in the request and creates the machine in that zone' {
        $set = "/subscriptions/$script:Sub/resourceGroups/rg-keys/providers/Microsoft.Compute/diskEncryptionSets/des-01"
        Start-VmScenario -Setting @{ Zone = @('2'); Encrypted = $true } -Override @{ diskEncryptionSetId = $set }
        $result = (Invoke-VmProvider)[0]
        $result.PSObject.Properties.Name | Should -Not -Contain 'failure'
        $properties = $script:Cloud.Post[0].Body['properties']
        @($properties['zones']) | Should -Be @('2')
        $properties['diskEncryptionSetId'] | Should -BeExactly $set
        @((Get-FirstCall -Method 'PUT' -Pattern 'virtualMachines/').Body['zones']) | Should -Be @('2')
    }

    It 'sends two zones of the point in the request and creates the machine in none of them: a machine has one zone and the point does not say which' {
        Start-VmScenario -Setting @{ Zone = @('1', '2') }
        $result = (Invoke-VmProvider)[0]
        $result.PSObject.Properties.Name | Should -Not -Contain 'failure'
        @($script:Cloud.Post[0].Body['properties']['zones']) | Should -Be @('1', '2')
        (Get-FirstCall -Method 'PUT' -Pattern 'virtualMachines/').Body.Contains('zones') | Should -BeFalse
    }

    It 'gives every data disk the LUN that the restore configuration names, whatever the order of the names, with no finding' {
        $configuration = @{ includedDiskList = @(@{ name = 'datadisk_0'; lun = 5 }, @{ name = 'datadisk_1'; lun = 1 }) }
        Start-VmScenario -Setting @{ DataDisk = 2; DiskConfiguration = $configuration }
        $result = (Invoke-VmProvider)[0]
        $data = @((Get-FirstCall -Method 'PUT' -Pattern 'virtualMachines/').Body['properties']['storageProfile']['dataDisks'])
        $lun = @{}
        foreach ($disk in $data) { $lun[($disk['managedDisk']['id'].Split('/'))[-1]] = $disk['lun'] }
        $lun['vm-source-01_datadisk_0_bbb'] | Should -Be 5
        $lun['vm-source-01_datadisk_1_bbb'] | Should -Be 1
        $result.PSObject.Properties.Name | Should -Not -Contain 'findings'
    }

    It 'attaches the data disks in the ascending order of their names when the point names no LUN, and says so with an info finding' {
        Start-VmScenario -Setting @{ DataDisk = 2; DiskConfiguration = $null }
        $result = (Invoke-VmProvider)[0]
        $data = @((Get-FirstCall -Method 'PUT' -Pattern 'virtualMachines/').Body['properties']['storageProfile']['dataDisks'])
        $lun = @{}
        foreach ($disk in $data) { $lun[($disk['managedDisk']['id'].Split('/'))[-1]] = $disk['lun'] }
        $lun['vm-source-01_datadisk_0_bbb'] | Should -Be 0
        $lun['vm-source-01_datadisk_1_bbb'] | Should -Be 1
        $finding = Get-FindingOf -Result $result -Id 'disk-lun-order-assumed'
        $finding | Should -Not -BeNullOrEmpty
        $finding.severity | Should -BeExactly 'info'
        $finding.category | Should -BeExactly 'recovery'
    }
}

Describe 'a restore with warnings, a trigger that names its job and a backup that runs' {

    BeforeAll {
        Start-VmScenario -Setting @{ JobStatus = 'CompletedWithWarnings'; TriggerReply = 'job'; RunningBackup = $true; DataDisk = 0 }
        $script:Result = (Invoke-VmProvider)[0]
    }

    It 'completes with a medium finding in the recovery category and coverage complete (CompletedWithWarnings)' {
        $script:Result.PSObject.Properties.Name | Should -Not -Contain 'failure'
        $finding = Get-FindingOf -Result $script:Result -Id 'completed-with-warnings'
        $finding.severity | Should -BeExactly 'medium'
        $finding.category | Should -BeExactly 'recovery'
        @($script:Result.restoredRefs).Count | Should -Be 2
        $converted = ConvertTo-RestoreModuleResult -Result $script:Result
        $converted.coverage.state | Should -BeExactly 'complete'
        @($converted.findings | Where-Object { $_.id -ceq 'completed-with-warnings' }).Count | Should -Be 1
        (Test-StageModuleResult -Result $converted).Valid | Should -BeTrue
    }

    It 'takes the job id from the answer of the trigger and does not list the jobs after it' {
        (Get-DiskSetProof -Snapshot @($script:Context.Restore.CleanupRefs)).jobId | Should -BeExactly 'job-restore-01'
        (Get-PathCall -Method 'GET' -Pattern 'backupJobs$').Count | Should -Be 1
    }

    It 'does not let a running backup of the source block the restore: an info finding names the recovery point that was used' {
        $finding = Get-FindingOf -Result $script:Result -Id 'backup-job-running'
        $finding.severity | Should -BeExactly 'info'
        $finding.title | Should -Match '1103801683491530'
        $finding.resourceRef | Should -BeExactly $script:SourceVmId
        $script:Cloud.Post.Count | Should -Be 1
    }
}

Describe 'the restore job that is found by listing when the answer of the trigger names none' {

    It 'adopts the one job that names this machine among five restore jobs that started after the request, and reads each of the five once' {
        Start-VmScenario -Setting @{ OtherJob = 4 }
        $result = (Invoke-VmProvider)[0]
        $result.PSObject.Properties.Name | Should -Not -Contain 'failure'
        (Get-PathCall -Method 'GET' -Pattern 'backupJobs/job-restore-other-').Count | Should -Be 4
        (Get-PathCall -Method 'GET' -Pattern 'backupJobs/job-restore-01$').Count | Should -BeGreaterOrEqual 1
        $script:Cloud.Post.Count | Should -Be 1
    }

    It 'reads no job and adopts none when more than five restore jobs started after the request: restore-job-ambiguous' {
        Start-VmScenario -Setting @{ OtherJob = 5 }
        $result = (Invoke-VmProvider)[0]
        $result.failure.reason | Should -BeExactly 'engine-error'
        (Get-FindingOf -Result $result -Id 'restore-job-ambiguous') | Should -Not -BeNullOrEmpty
        (Get-PathCall -Method 'GET' -Pattern 'backupJobs/job-restore-').Count | Should -Be 0
        (Get-PathCall -Method 'GET' -Pattern 'backupJobs$').Count | Should -Be 2 -Because 'the pre-flight lists the jobs once and the call lists them once after the request; the finally does not look for the job again when the call already did'
        $script:Cloud.Post.Count | Should -Be 1
    }

    It 'compares the name of the machine without regard to the letter case' {
        Start-VmScenario -Setting @{ JobEntity = 'VM-SOURCE-01' }
        $result = (Invoke-VmProvider)[0]
        $result.PSObject.Properties.Name | Should -Not -Contain 'failure'
        (Get-DiskSetProof -Snapshot @($script:Context.Restore.CleanupRefs)).jobId | Should -BeExactly 'job-restore-01'
    }
}

Describe 'a call that does not end in a complete restore, with the executor mocked' {

    Context '<Name>' -ForEach $script:FailureCase {

        BeforeAll {
            Mock Invoke-RestoreCleanup -MockWith {
                $global:VmTestCloud.CleanupCall.Add([pscustomobject]@{ Kind = @($CleanupRefs | ForEach-Object { $_.kind }); Id = @($CleanupRefs | ForEach-Object { $_.resourceId }); Context = $Context })
                [pscustomobject]@{ removed = @(); failed = @(); skipped = @(); wouldRemove = @() }
            }
            Start-VmScenario -Setting $Setting
            $script:Result = (Invoke-VmProvider)[0]
        }

        It 'fails with <Reason> and a detail that names the stage and no message of the service' {
            $script:Result.failure.reason | Should -BeExactly $Reason
            $script:Result.failure.detail | Should -Match $Detail
            $script:Result.failure.detail | Should -Not -Match 'the message of the service'
            $script:Result.dataReadyAt | Should -BeNullOrEmpty
            @($script:Result.restoredRefs).Count | Should -Be 0
        }

        It 'calls the executor once, from the finally, with the refs that the call recorded, in the order of their removal' {
            $script:Cloud.CleanupCall.Count | Should -Be 1
            $script:Cloud.CleanupCall[0].Kind | Should -Be $Kind
            [object]::ReferenceEquals($script:Cloud.CleanupCall[0].Context, $script:Context) | Should -BeTrue
        }

        It 'sends the restore request <Post> time(s) and never anything that cancels a job' {
            $script:Cloud.Post.Count | Should -Be $Post
            @($script:Az.Calls | Where-Object { $_.Method -ceq 'POST' }).Count | Should -Be $Post
            @($script:Az.Calls | Where-Object { $_.Method -ceq 'DELETE' }).Count | Should -Be 0
        }

        It 'converts to unavailable(<Reason>) and a valid stage-module result' {
            $converted = ConvertTo-RestoreModuleResult -Result $script:Result
            $converted.coverage.state | Should -BeExactly 'unavailable'
            $converted.coverage.reason | Should -BeExactly $Reason
            (Test-StageModuleResult -Result $converted).Errors.Count | Should -Be 0
        }

        It 'carries the finding that this case needs, when there is one' {
            if ($null -eq $Finding) {
                $script:Result.PSObject.Properties.Name | Should -Not -Contain 'findings'
                return
            }
            $found = Get-FindingOf -Result $script:Result -Id $Finding
            $found | Should -Not -BeNullOrEmpty
            $found.severity | Should -BeExactly 'medium'
            $found.category | Should -BeExactly 'recovery'
            $found.title | Should -Match $script:TwinRg
            $found.title | Should -Match '480'
            @((Get-DiskSetProof -Snapshot @($script:Context.Restore.CleanupRefs)).PSObject.Properties.Name) | Should -Not -Contain 'jobId'
        }

        It 'makes no forbidden write' {
            (Get-ForbiddenWrite).Count | Should -Be 0
        }
    }
}

Describe 'a failure with the real executor and the real handlers' {

    It 'removes everything that the call created, the machine first, then the interface, the staging account and the disks, and hands nothing over' {
        Start-VmScenario -Setting @{ VmState = 'Failed' }
        $result = (Invoke-VmProvider)[0]
        $result.failure.reason | Should -BeExactly 'engine-error'
        @($result.cleanupRefs).Count | Should -Be 0
        @($script:Cloud.Deleted)[0] | Should -BeExactly $script:VmId
        @($script:Cloud.Deleted)[1] | Should -BeExactly $script:NicId
        @($script:Cloud.Deleted)[2] | Should -BeExactly $script:StagingId
        @($script:Cloud.Deleted | Select-Object -Skip 3 | Where-Object { $_ -match '/disks/' }).Count | Should -Be 2
        $script:Cloud.Resource.Count | Should -Be 0
        $result.PSObject.Properties.Name | Should -Not -Contain 'findings'
        (Get-ForbiddenWrite).Count | Should -Be 0
    }

    It 'keeps the ref of what it could not remove in cleanupRefs and says so with a high finding' {
        $vmName = (Split-Path $script:VmId -Leaf)
        Start-VmScenario -Setting @{ VmState = 'Failed'; DeleteRefuse = @($vmName) }
        $result = (Invoke-VmProvider)[0]
        $result.failure.reason | Should -BeExactly 'engine-error'
        @($result.cleanupRefs | ForEach-Object { $_.kind }) | Should -Be @('vm')
        $result.cleanupRefs[0].resourceId | Should -BeExactly $script:VmId
        $finding = Get-FindingOf -Result $result -Id 'cleanup-failed'
        $finding.severity | Should -BeExactly 'high'
        $finding.category | Should -BeExactly 'recovery'
        $finding.resourceRef | Should -BeExactly $script:VmId
        $script:Cloud.Resource.ContainsKey($script:NicId.ToLowerInvariant()) | Should -BeFalse
        $script:Cloud.Resource.ContainsKey($script:StagingId.ToLowerInvariant()) | Should -BeFalse
        (Get-ForbiddenWrite).Count | Should -Be 0
    }
}

Describe 'a second call with the same run id' {

    BeforeAll {
        Start-VmScenario
        $script:First = (Invoke-VmProvider)[0]
        $script:RefsAfterFirst = @(Get-RefKind)
        $script:ResourceCount = $script:Cloud.Resource.Count
        $script:Second = (Invoke-VmProvider)[0]
    }

    It 'sends no second restore request and no second staging account' {
        $script:Cloud.Post.Count | Should -Be 1
        (Get-PathCall -Method 'PUT' -Pattern 'storageAccounts/').Count | Should -Be 1
        (Get-ForbiddenWrite).Count | Should -Be 0
    }

    It 'records no ref twice and creates no resource twice' {
        @(Get-RefKind) | Should -Be $script:RefsAfterFirst
        $script:Cloud.Resource.Count | Should -Be $script:ResourceCount
    }

    It 'reuses the jobId and the requestedAt of the first call and hands over the same refs' {
        $script:Second.requestedAt | Should -BeExactly $script:First.requestedAt
        $script:Second.PSObject.Properties.Name | Should -Not -Contain 'failure'
        @($script:Second.restoredRefs | ForEach-Object { $_.resourceId }) | Should -Be @($script:First.restoredRefs | ForEach-Object { $_.resourceId })
        @($script:Second.cleanupRefs | ForEach-Object { $_.kind }) | Should -Be @('vm', 'network-interface', 'restored-disk-set')
        (Get-DiskSetProof -Snapshot @($script:Context.Restore.CleanupRefs)).jobId | Should -BeExactly 'job-restore-01'
    }
}

Describe 'a second call of one run on a fresh context: the restore lease' {

    Context 'after a complete first call, with the artifacts folder of the run' {

        BeforeAll {
            Start-VmScenario
            $script:First = (Invoke-VmProvider)[0]
            $script:FirstCallCount = $script:Az.Calls.Count
            $script:FirstLeaseAtPost = $script:Cloud.LeaseAtPost
            $script:FirstLease = Get-VmLease
            Start-VmFreshCall
            $script:Second = (Invoke-VmProvider)[0]
            $script:SecondCall = @($script:Az.Calls | Select-Object -Skip $script:FirstCallCount)
        }

        It 'writes the lease just before the request, with the vault and the instant of the request and no job yet (state requested)' {
            $script:FirstLeaseAtPost | Should -Not -BeNullOrEmpty
            $script:FirstLeaseAtPost.State | Should -BeExactly 'requested'
            $script:FirstLeaseAtPost.JobId | Should -BeNullOrEmpty
            $script:FirstLeaseAtPost.VaultId | Should -BeExactly $script:VaultId
            $script:FirstLeaseAtPost.Key | Should -BeExactly $script:VmId
        }

        It 'leaves the lease completed, with the job and the instant that the result reports' {
            $script:FirstLease.State | Should -BeExactly 'completed'
            $script:FirstLease.JobId | Should -BeExactly 'job-restore-01'
            (Get-IsoTime -Value $script:FirstLease.RequestedAt) | Should -BeExactly $script:First.requestedAt
        }

        It 'sends no restore request on a second call, and no write at all: no staging account, no machine, no interface (I1)' {
            $script:Cloud.Post.Count | Should -Be 1
            @($script:SecondCall | Where-Object { $_.Method -cne 'GET' }).Count | Should -Be 0 -Because (@($script:SecondCall | Where-Object { $_.Method -cne 'GET' } | ForEach-Object { "$($_.Method) $($_.Path)" }) -join '; ')
            (Get-ForbiddenWrite).Count | Should -Be 0
        }

        It 'completes, hands over the refs and the restored resources of the first call and reports its request time (I3)' {
            $script:Second.PSObject.Properties.Name | Should -Not -Contain 'failure'
            $script:Second.requestedAt | Should -BeExactly $script:First.requestedAt
            @($script:Second.cleanupRefs | ForEach-Object { '{0}|{1}' -f $_.kind, $_.resourceId }) | Should -Be @($script:First.cleanupRefs | ForEach-Object { '{0}|{1}' -f $_.kind, $_.resourceId })
            @($script:Second.restoredRefs | ForEach-Object { '{0}|{1}' -f $_.kind, $_.resourceId }) | Should -Be @($script:First.restoredRefs | ForEach-Object { '{0}|{1}' -f $_.kind, $_.resourceId })
            $script:Second.recoveryPoint.id | Should -BeExactly $script:First.recoveryPoint.id
            @($script:Context.Restore.CleanupRefs | Where-Object { $_.kind -ceq 'storage-account' }).Count | Should -Be 0 -Because 'a call that adopts creates no staging account and records no ref for one'
        }

        It 'knows what it cannot know: no moment when the data was ready, and the job times that it reads' {
            $script:Second.dataReadyAt | Should -BeNullOrEmpty
            $script:Second.jobStartedAt | Should -Not -BeNullOrEmpty
            $script:Second.jobCompletedAt | Should -Not -BeNullOrEmpty
        }

        It 'removes nothing, and leaves the lease completed' {
            @($script:SecondCall | Where-Object { $_.Method -ceq 'DELETE' }).Count | Should -Be 0
            (Get-VmLease).State | Should -BeExactly 'completed'
        }
    }

    Context 'after a complete first call, when a read of the second call fails (a failing call removes nothing that the first made)' {

        BeforeAll {
            Start-VmScenario
            [void](Invoke-VmProvider)
            $script:DeletedAfterFirst = $script:Cloud.Deleted.Count
            Start-VmFreshCall
            [void](Set-AzRestRoutes -State $script:Az -Route @(@{ Method = 'GET'; Pattern = "$([regex]::Escape($script:VaultId))/backupJobs/[^/]+`$"; Fail = @{ Status = 500; Code = 'InternalServerError' } }))
            $script:Call = Invoke-VmProviderCatching
        }

        It 'raises the error of the read, sends no removal and leaves the machine, the interface and the disks of the first call' {
            $script:Call.Error | Should -Not -BeNullOrEmpty
            $script:Call.Error.FullyQualifiedErrorId | Should -BeExactly 'ScanAzRestFailed'
            $script:Cloud.Post.Count | Should -Be 1
            $script:Cloud.Deleted.Count | Should -Be $script:DeletedAfterFirst
            $script:Cloud.Resource.ContainsKey($script:VmId.ToLowerInvariant()) | Should -BeTrue
            $script:Cloud.Resource.ContainsKey($script:NicId.ToLowerInvariant()) | Should -BeTrue
            @($script:Cloud.Resource.Keys | Where-Object { $_ -match '/disks/' }).Count | Should -Be 2
        }

        It 'leaves the lease completed: a failing call never abandons what it only adopted' {
            (Get-VmLease).State | Should -BeExactly 'completed'
        }
    }

    Context 'after a complete first call, when the disks of the first call are gone: a failure that is a result and not an error' {

        BeforeAll {
            Start-VmScenario
            [void](Invoke-VmProvider)
            $script:DeletedBeforeGone = $script:Cloud.Deleted.Count
            foreach ($key in @($script:Cloud.Resource.Keys | Where-Object { $_ -match '/microsoft\.compute/disks/' })) { [void]$script:Cloud.Resource.Remove($key) }
            Start-VmFreshCall
            $script:GoneCall = Invoke-VmProviderCatching
        }

        It 'ends as engine-error, removes nothing and hands over the refs that it adopted (the machine, the interface and the disk set of the first call)' {
            $script:GoneCall.Error | Should -BeNullOrEmpty -Because "$($script:GoneCall.Error)"
            $script:GoneCall.Output[0].failure.reason | Should -BeExactly 'engine-error'
            $script:Cloud.Deleted.Count | Should -Be $script:DeletedBeforeGone
            @($script:GoneCall.Output[0].cleanupRefs | ForEach-Object { $_.kind }) | Should -Be @('vm', 'network-interface', 'restored-disk-set')
        }
    }

    Context 'with no artifacts folder (the degraded path, as before the lease)' {

        It 'sends the restore request again for the same run on a fresh context, and the call completes' {
            Start-VmScenario
            Add-Member -InputObject $script:Context -NotePropertyName 'ArtifactsDir' -NotePropertyValue '' -Force
            [void](Invoke-VmProvider)
            # the fake starts a job a second after its request, so the second request must come later than that or it would count the first job as its own
            [System.Threading.Thread]::Sleep(1500)
            Start-VmFreshCall -WithoutFolder
            $second = (Invoke-VmProvider)[0]
            $why = $(if ($null -ne $second.PSObject.Properties['failure']) { "$($second.failure.reason): $($second.failure.detail)" } else { '' })
            $second.PSObject.Properties.Name | Should -Not -Contain 'failure' -Because $why
            $script:Cloud.Post.Count | Should -Be 2
        }

        It 'writes no lease anywhere, and a failing second call removes nothing that the first call made' {
            Start-VmScenario
            Add-Member -InputObject $script:Context -NotePropertyName 'ArtifactsDir' -NotePropertyValue '' -Force
            $first = (Invoke-VmProvider)[0]
            $first.PSObject.Properties.Name | Should -Not -Contain 'failure'
            $deletedAfterFirst = $script:Cloud.Deleted.Count
            Start-VmFreshCall -WithoutFolder
            [void](Set-AzRestRoutes -State $script:Az -Route @(@{ Method = 'POST'; Pattern = "$([regex]::Escape($script:PointId))/restore`$"; Fail = @{ Status = 403; Code = 'AuthorizationFailed' } }))
            $call = Invoke-VmProviderCatching
            $call.Error.FullyQualifiedErrorId | Should -BeExactly 'ScanAzRestFailed'
            @($script:Cloud.Deleted | Select-Object -Skip $deletedAfterFirst | Where-Object { $_ -match '/virtualMachines/|/networkInterfaces/|/disks/' }).Count | Should -Be 0
            $script:Cloud.Resource.ContainsKey($script:VmId.ToLowerInvariant()) | Should -BeTrue
            $script:Cloud.Resource.ContainsKey($script:NicId.ToLowerInvariant()) | Should -BeTrue
            Get-VmLease | Should -BeNullOrEmpty
        }
    }

    Context 'a lease that an earlier call left' {

        It 'requested, with the one job that names this machine after the request: adopts the job and sends no request (the lease becomes completed)' {
            Start-VmScenario
            [void](Set-RestoreLease -Context $script:Context -Provider 'azure-backup-vm' -Key $script:VmId -State 'requested' -RequestedAt ([datetime]::UtcNow.AddSeconds(-5)) -VaultId $script:VaultId)
            Start-ServiceRestoreOnly
            $result = (Invoke-VmProvider)[0]
            $result.PSObject.Properties.Name | Should -Not -Contain 'failure'
            $script:Cloud.Post.Count | Should -Be 0
            (Get-PathCall -Method 'POST' -Pattern '/restore$').Count | Should -Be 0
            @($result.restoredRefs | Where-Object { $_.kind -ceq 'disk' }).Count | Should -Be 2
            (Get-VmLease).State | Should -BeExactly 'completed'
            (Get-VmLease).JobId | Should -BeExactly 'job-restore-01'
        }

        It 'requested, with no job after the request: sends no request, writes nothing, fails as engine-error with the finding that the response was lost, and leaves the lease requested' {
            Start-VmScenario -Setting @{ JobListed = $false }
            [void](Set-RestoreLease -Context $script:Context -Provider 'azure-backup-vm' -Key $script:VmId -State 'requested' -RequestedAt ([datetime]::UtcNow.AddSeconds(-5)) -VaultId $script:VaultId)
            Start-ServiceRestoreOnly
            $result = (Invoke-VmProvider)[0]
            $result.failure.reason | Should -BeExactly 'engine-error'
            (Get-FindingOf -Result $result -Id 'trigger-response-lost') | Should -Not -BeNullOrEmpty
            (Get-WriteCall).Count | Should -Be 0
            (Get-VmLease).State | Should -BeExactly 'requested'
        }

        It 'requested, with two jobs that name this machine: sends no request, writes nothing, names the ambiguity and leaves the lease requested' {
            Start-VmScenario -Setting @{ ExtraJob = $true }
            [void](Set-RestoreLease -Context $script:Context -Provider 'azure-backup-vm' -Key $script:VmId -State 'requested' -RequestedAt ([datetime]::UtcNow.AddSeconds(-5)) -VaultId $script:VaultId)
            Start-ServiceRestoreOnly
            $result = (Invoke-VmProvider)[0]
            $result.failure.reason | Should -BeExactly 'engine-error'
            (Get-FindingOf -Result $result -Id 'restore-job-ambiguous') | Should -Not -BeNullOrEmpty
            (Get-WriteCall).Count | Should -Be 0
            (Get-VmLease).State | Should -BeExactly 'requested'
        }

        It 'requested, with the only job naming another machine: sends no request and adopts nothing' {
            Start-VmScenario -Setting @{ JobEntity = 'vm-other-02' }
            [void](Set-RestoreLease -Context $script:Context -Provider 'azure-backup-vm' -Key $script:VmId -State 'requested' -RequestedAt ([datetime]::UtcNow.AddSeconds(-5)) -VaultId $script:VaultId)
            Start-ServiceRestoreOnly
            $result = (Invoke-VmProvider)[0]
            $result.failure.reason | Should -BeExactly 'engine-error'
            (Get-PathCall -Method 'POST' -Pattern '/restore$').Count | Should -Be 0
            (Get-WriteCall).Count | Should -Be 0
        }

        It 'accepted: resumes at the job of the lease, sends no request and no staging account, and makes the machine' {
            Start-VmScenario
            [void](Set-RestoreLease -Context $script:Context -Provider 'azure-backup-vm' -Key $script:VmId -State 'accepted' -RequestedAt ([datetime]::UtcNow.AddSeconds(-5)) -VaultId $script:VaultId -JobId 'job-restore-01')
            Start-ServiceRestoreOnly
            $result = (Invoke-VmProvider)[0]
            $result.PSObject.Properties.Name | Should -Not -Contain 'failure'
            (Get-PathCall -Method 'POST' -Pattern '/restore$').Count | Should -Be 0
            (Get-PathCall -Method 'PUT' -Pattern 'storageAccounts/').Count | Should -Be 0
            (Get-PathCall -Method 'PUT' -Pattern 'virtualMachines/').Count | Should -Be 1
            (Get-VmLease).State | Should -BeExactly 'completed'
        }

        It 'abandoned: sends a new request' {
            Start-VmScenario
            [void](Set-RestoreLease -Context $script:Context -Provider 'azure-backup-vm' -Key $script:VmId -State 'abandoned' -RequestedAt ([datetime]::UtcNow.AddSeconds(-5)) -VaultId $script:VaultId)
            $result = (Invoke-VmProvider)[0]
            $result.PSObject.Properties.Name | Should -Not -Contain 'failure'
            $script:Cloud.Post.Count | Should -Be 1
            (Get-VmLease).State | Should -BeExactly 'completed'
        }

        It 'abandoned, even when the machine of the run is there: sends a new request (an abandoned lease frees the request whatever else exists)' {
            Start-VmScenario
            $first = (Invoke-VmProvider)[0]
            $first.PSObject.Properties.Name | Should -Not -Contain 'failure'
            [void](Set-RestoreLease -Context $script:Context -Provider 'azure-backup-vm' -Key $script:VmId -State 'abandoned' -RequestedAt ([datetime]::UtcNow.AddSeconds(-5)) -VaultId $script:VaultId)
            # the fake starts a job a second after its request: the job of the first call must not count as the job of the second request
            [void]$script:Cloud.Job.RemoveAll([System.Predicate[hashtable]]{ param($job) $job.Name -ceq 'job-restore-01' })
            Start-VmFreshCall
            $second = (Invoke-VmProvider)[0]
            $why = $(if ($null -ne $second.PSObject.Properties['failure']) { "$($second.failure.reason): $($second.failure.detail)" } else { '' })
            $second.PSObject.Properties.Name | Should -Not -Contain 'failure' -Because $why
            $script:Cloud.Post.Count | Should -Be 2
        }

        It 'completed, when the machine is gone: counts as abandoned and sends a new request' {
            Start-VmScenario
            [void](Set-RestoreLease -Context $script:Context -Provider 'azure-backup-vm' -Key $script:VmId -State 'completed' -RequestedAt ([datetime]::UtcNow.AddSeconds(-5)) -VaultId $script:VaultId -JobId 'job-restore-01')
            $result = (Invoke-VmProvider)[0]
            $result.PSObject.Properties.Name | Should -Not -Contain 'failure'
            $script:Cloud.Post.Count | Should -Be 1
        }

        It 'of another vault is no lease of this restore: a new request is sent' {
            Start-VmScenario
            [void](Set-RestoreLease -Context $script:Context -Provider 'azure-backup-vm' -Key $script:VmId -State 'accepted' -RequestedAt ([datetime]::UtcNow.AddSeconds(-5)) -VaultId ($script:VaultId -replace 'rsv-test-01', 'rsv-other-01') -JobId 'job-restore-01')
            $result = (Invoke-VmProvider)[0]
            $result.PSObject.Properties.Name | Should -Not -Contain 'failure'
            $script:Cloud.Post.Count | Should -Be 1
        }
    }

    Context 'a request that the service refused or that was lost' {

        It 'abandons the lease when the service refuses the request with <Status>, and a later call sends it again' -ForEach @(
            @{ Status = 403; Code = 'AuthorizationFailed' }
            @{ Status = 400; Code = 'BadRequest' }
            @{ Status = 429; Code = 'TooManyRequests' }
        ) {
            Start-VmScenario
            $refusal = New-AzRestRoute -Entry @{ Method = 'POST'; Pattern = "$([regex]::Escape($script:PointId))/restore`$"; Fail = @{ Status = $Status; Code = $Code } }
            $script:Az.Routes.Insert(0, $refusal)
            $call = Invoke-VmProviderCatching
            $call.Error | Should -Not -BeNullOrEmpty
            (Get-VmLease).State | Should -BeExactly 'abandoned'
            $script:Cloud.Post.Count | Should -Be 0
            [void]$script:Az.Routes.Remove($refusal)
            Start-VmFreshCall
            $second = (Invoke-VmProvider)[0]
            $second.PSObject.Properties.Name | Should -Not -Contain 'failure'
            $script:Cloud.Post.Count | Should -Be 1
            (Get-PathCall -Method 'POST' -Pattern '/restore$').Count | Should -Be 2
        }

        It 'leaves the lease requested when the refusal proves nothing (<Status>), and a later call finds no job and sends no request' -ForEach @(
            @{ Status = 500; Code = 'InternalServerError' }
            @{ Status = 503; Code = 'ServiceUnavailable' }
            @{ Status = 408; Code = 'RequestTimeout' }
        ) {
            Start-VmScenario -Setting @{ JobListed = $false }
            $refusal = New-AzRestRoute -Entry @{ Method = 'POST'; Pattern = "$([regex]::Escape($script:PointId))/restore`$"; Fail = @{ Status = $Status; Code = $Code } }
            $script:Az.Routes.Insert(0, $refusal)
            $call = Invoke-VmProviderCatching
            $call.Error | Should -Not -BeNullOrEmpty
            (Get-VmLease).State | Should -BeExactly 'requested'
            [void]$script:Az.Routes.Remove($refusal)
            Start-VmFreshCall
            $second = (Invoke-VmProvider)[0]
            $second.failure.reason | Should -BeExactly 'engine-error'
            (Get-PathCall -Method 'POST' -Pattern '/restore$').Count | Should -Be 1
        }
    }

    Context 'a call that ends without a complete restore, when it began the lease' {

        It 'abandons the lease when the job failed and the call removed everything that it recorded: a retry may send the request again' {
            Start-VmScenario -Setting @{ JobStatus = 'Failed' }
            $result = (Invoke-VmProvider)[0]
            $result.failure.reason | Should -BeExactly 'engine-error'
            (Get-VmLease).State | Should -BeExactly 'abandoned'
        }

        It 'keeps the lease accepted when the job was still running at the deadline: the job may still make disks, so a later call resumes at it' {
            Mock Wait-AzureBackupJob -MockWith {
                [pscustomobject]@{ id = 'x'; name = 'job-restore-01'; operation = 'Restore'; status = 'InProgress'; startTime = [datetime]::UtcNow; endTime = $null; errorCode = $null; timedOut = $true }
            }
            Start-VmScenario -Setting @{ JobStatus = 'InProgress' }
            $result = (Invoke-VmProvider)[0]
            $result.failure.reason | Should -BeExactly 'timeout'
            (Get-VmLease).State | Should -BeExactly 'accepted'
            (Get-VmLease).JobId | Should -BeExactly 'job-restore-01'
        }

        It 'keeps the lease accepted when the call fails after the job completed and the cleanup could not remove everything' {
            Start-VmScenario -Setting @{ VmState = 'Failed'; DeleteRefuse = @((Split-Path $script:VmId -Leaf)) }
            $result = (Invoke-VmProvider)[0]
            $result.failure.reason | Should -BeExactly 'engine-error'
            (Get-VmLease).State | Should -BeExactly 'accepted'
        }
    }
}

Describe 'the finally of a call that ends before it knows the job: it names the job as the call did and removes what the job made' {

    It 'removes the disks that the service made, through the executor, when the deadline passes right after the request and the answer named no job' {
        Start-VmScenario -Setting @{ DeadlinePassesAtTrigger = $true }
        $result = (Invoke-VmProvider)[0]
        $result.failure.reason | Should -BeExactly 'timeout'
        $script:Cloud.Post.Count | Should -Be 1
        @($script:Cloud.Deleted | Where-Object { $_ -match '/disks/' }).Count | Should -Be 2
        @($script:Cloud.Resource.Keys | Where-Object { $_ -match '/disks/' }).Count | Should -Be 0
        @($script:Cloud.Deleted) | Should -Contain $script:StagingId
        $script:Context.Restore.CleanupRefs | Where-Object { $_.kind -ceq 'restored-disk-set' } | ForEach-Object { $_.jobId } | Should -BeExactly 'job-restore-01'
        (Get-ForbiddenWrite).Count | Should -Be 0
    }

    It 'abandons the lease when the job that it names is over and what the job made is removed' {
        Start-VmScenario -Setting @{ DeadlinePassesAtTrigger = $true }
        [void](Invoke-VmProvider)
        (Get-VmLease).State | Should -BeExactly 'abandoned'
    }

    It 'adopts none and removes nothing when two restore jobs of the vault name this machine after the request: the disks stay, with the finding' {
        Start-VmScenario -Setting @{ DeadlinePassesAtTrigger = $true; ExtraJob = $true }
        $result = (Invoke-VmProvider)[0]
        $result.failure.reason | Should -BeExactly 'timeout'
        @($script:Cloud.Deleted | Where-Object { $_ -match '/disks/' }).Count | Should -Be 0
        @($script:Cloud.Resource.Keys | Where-Object { $_ -match '/disks/' }).Count | Should -Be 2
        (Get-FindingOf -Result $result -Id 'restore-job-ambiguous') | Should -Not -BeNullOrEmpty
        (Get-VmLease).State | Should -BeExactly 'requested'
    }

    It 'adopts none and removes nothing when the only job that started after the request names another machine' {
        Start-VmScenario -Setting @{ DeadlinePassesAtTrigger = $true; JobEntity = 'vm-other-02' }
        $result = (Invoke-VmProvider)[0]
        $result.failure.reason | Should -BeExactly 'timeout'
        @($script:Cloud.Deleted | Where-Object { $_ -match '/disks/' }).Count | Should -Be 0
        @($script:Cloud.Resource.Keys | Where-Object { $_ -match '/disks/' }).Count | Should -Be 2
        (Get-FindingOf -Result $result -Id 'trigger-response-lost') | Should -Not -BeNullOrEmpty
    }

    It 'adopts none and removes nothing when no restore job is listed' {
        Start-VmScenario -Setting @{ DeadlinePassesAtTrigger = $true; JobListed = $false }
        $result = (Invoke-VmProvider)[0]
        $result.failure.reason | Should -BeExactly 'timeout'
        @($script:Cloud.Deleted | Where-Object { $_ -match '/disks/' }).Count | Should -Be 0
        (Get-FindingOf -Result $result -Id 'trigger-response-lost') | Should -Not -BeNullOrEmpty
    }

    It 'still removes what it created when the resolution of the job fails: nothing is proven, and the cleanup of the machine, the interface and the staging account runs' {
        Start-VmScenario -Setting @{ DeadlinePassesAtTrigger = $true }
        [void](Set-AzRestRoutes -State $script:Az -Route @(@{ Method = 'GET'; Pattern = "$([regex]::Escape($script:VaultId))/backupJobs`$"; Fail = @{ Status = 500; Code = 'InternalServerError' } }))
        $result = (Invoke-VmProvider)[0]
        $result.failure.reason | Should -BeExactly 'timeout'
        @($script:Cloud.Deleted) | Should -Contain $script:StagingId
        @($script:Cloud.Deleted | Where-Object { $_ -match '/disks/' }).Count | Should -Be 0
    }
}

Describe 'a throttle after the request was sent never leaves the call' {

    BeforeAll {
        $global:VmThrottle = $null
        $global:VmThrottleSleeps = 0
        Mock Start-Sleep -ModuleName AzureBackupRest -MockWith {
            $global:VmThrottleSleeps++
            if ($null -ne $global:VmThrottle) { [void]$global:VmTestCloud.Az.Routes.Remove($global:VmThrottle) }
        }
    }

    BeforeEach {
        $global:VmThrottleSleeps = 0
        $global:VmThrottle = $null
    }

    AfterAll {
        Remove-Variable -Name VmThrottle, VmThrottleSleeps -Scope Global -ErrorAction SilentlyContinue
    }

    It 'waits out a throttled read of the job (<Name>), sends the restore request once and completes' -ForEach @(
        @{ Name = 'the job named by the answer of the request: the poll'; Reply = 'job'; Suffix = '/backupJobs/[^/]+$' }
        @{ Name = 'the job found by listing: the read of each candidate'; Reply = 'empty'; Suffix = '/backupJobs/[^/]+$' }
        @{ Name = 'the job found by listing: the list of the jobs'; Reply = 'empty'; Suffix = '/backupJobs$' }
    ) {
        $global:VmThrottle = New-AzRestRoute -Entry @{ Method = 'GET'; Pattern = [regex]::Escape($script:VaultId) + $Suffix; Fail = @{ Status = 429; Code = 'TooManyRequests' } }
        Start-VmScenario -Setting @{ TriggerReply = $Reply; AfterPostRoute = $global:VmThrottle }
        $call = Invoke-VmProviderCatching
        $call.Error | Should -BeNullOrEmpty -Because "$($call.Error)"
        $call.Output[0].PSObject.Properties.Name | Should -Not -Contain 'failure'
        $global:VmThrottle.Hits | Should -BeGreaterOrEqual 1
        $global:VmThrottleSleeps | Should -BeGreaterOrEqual 1
        $script:Cloud.Post.Count | Should -Be 1
    }

    It 'waits out a throttled read of the job that lists the restored disks' {
        Start-VmScenario
        $script:ThrottleRoute = New-AzRestRoute -Entry @{ Method = 'GET'; Pattern = "$([regex]::Escape($script:VaultId))/backupJobs/[^/]+`$"; Fail = @{ Status = 429; Code = 'TooManyRequests' } }
        $global:VmThrottle = $script:ThrottleRoute
        Mock Wait-AzureBackupJob -MockWith {
            $global:VmTestCloud.Az.Routes.Insert(0, $global:VmThrottle)
            [pscustomobject]@{ id = 'x'; name = 'job-restore-01'; operation = 'Restore'; status = 'Completed'; startTime = [datetime]::UtcNow; endTime = [datetime]::UtcNow; errorCode = $null; timedOut = $false }
        }
        $call = Invoke-VmProviderCatching
        $call.Error | Should -BeNullOrEmpty -Because "$($call.Error)"
        $call.Output[0].PSObject.Properties.Name | Should -Not -Contain 'failure'
        $script:ThrottleRoute.Hits | Should -BeGreaterOrEqual 1
        $script:Cloud.Post.Count | Should -Be 1
    }

    It 'asks the wait to wait a throttle out' {
        Mock Wait-AzureBackupJob -MockWith {
            [pscustomobject]@{ id = 'x'; name = 'job-restore-01'; operation = 'Restore'; status = 'Completed'; startTime = [datetime]::UtcNow; endTime = [datetime]::UtcNow; errorCode = $null; timedOut = $false }
        }
        Start-VmScenario
        [void](Invoke-VmProvider)
        Should -Invoke Wait-AzureBackupJob -Times 1 -Exactly -ParameterFilter { $WaitOutThrottle.IsPresent }
    }

    It 'lets the throttle of the restore request itself through, as before: the call raises it and the lease is abandoned' {
        Mock Start-Sleep -ModuleName AzureBackupRest -MockWith { throw 'the throttle of the restore request must never be waited out' }
        Start-VmScenario
        [void](Set-AzRestRoutes -State $script:Az -Route @(@{ Method = 'POST'; Pattern = "$([regex]::Escape($script:PointId))/restore`$"; Fail = @{ Status = 429; Code = 'TooManyRequests' } }))
        $call = Invoke-VmProviderCatching
        $call.Error.FullyQualifiedErrorId | Should -BeExactly 'AzureBackupThrottled'
        (Get-VmLease).State | Should -BeExactly 'abandoned'
    }

    It 'never lets a lease that cannot be written replace the refusal of the request: the call raises the throttle and the lease stays requested' {
        Mock Start-Sleep -ModuleName AzureBackupRest -MockWith { throw 'the throttle of the restore request must never be waited out' }
        Start-VmScenario
        [void](Set-AzRestRoutes -State $script:Az -Route @(@{ Method = 'POST'; Pattern = "$([regex]::Escape($script:PointId))/restore`$"; Fail = @{ Status = 429; Code = 'TooManyRequests' } }))
        Mock Write-RestoreLeaseFile -ModuleName AzureBackupRest -MockWith { if ($Text -match '"state":\s*"abandoned"') { throw [System.IO.IOException]::new('held for a moment by a scanner') }; [System.IO.File]::WriteAllText($Path, $Text, [System.Text.Encoding]::ASCII) }
        $call = Invoke-VmProviderCatching
        $call.Error.FullyQualifiedErrorId | Should -BeExactly 'AzureBackupThrottled'
        (Get-VmLease).State | Should -BeExactly 'requested'
    }
}

Describe 'the deadline of the call' {

    It 'is the smaller of the context deadline and the time of the option timeoutMinutes' -ForEach @(
        @{ Name = 'the option'; Minute = 7; DeadlineSeconds = 0; Minimum = 5.5; Maximum = 7.0 }
        @{ Name = 'the context'; Minute = 60; DeadlineSeconds = 180; Minimum = 1.5; Maximum = 3.0 }
    ) {
        Mock Wait-AzureBackupJob -MockWith {
            $global:VmTestCloud.WaitMinute = $TimeoutMinutes
            [pscustomobject]@{ id = 'x'; name = 'job-restore-01'; operation = 'Restore'; status = 'Completed'; startTime = [datetime]::UtcNow; endTime = [datetime]::UtcNow; errorCode = $null; timedOut = $false }
        }
        Start-VmScenario -Override @{ timeoutMinutes = $Minute } -DeadlineSeconds $DeadlineSeconds
        $result = (Invoke-VmProvider)[0]
        $result.PSObject.Properties.Name | Should -Not -Contain 'failure'
        $script:Cloud.WaitMinute | Should -BeGreaterThan $Minimum -Because "the time left after $Name"
        $script:Cloud.WaitMinute | Should -BeLessOrEqual $Maximum
    }
}

Describe 'a restore job that is still running at the deadline' {

    BeforeAll {
        Mock Wait-AzureBackupJob -MockWith {
            [pscustomobject]@{ id = 'x'; name = 'job-restore-01'; operation = 'Restore'; status = 'InProgress'; startTime = [datetime]::UtcNow; endTime = $null; errorCode = $null; timedOut = $true }
        }
        Start-VmScenario -Setting @{ JobStatus = 'InProgress' }
        $script:Result = (Invoke-VmProvider)[0]
    }

    It 'fails with timeout, says that the job was not cancelled, and removes what the call created through the real executor, the staging account and the disks that the job lists' {
        $script:Result.failure.reason | Should -BeExactly 'timeout'
        $script:Result.failure.detail | Should -Match 'not cancelled'
        $script:Result.dataReadyAt | Should -BeNullOrEmpty
        @($script:Result.restoredRefs).Count | Should -Be 0
        @($script:Result.cleanupRefs).Count | Should -Be 0
        @($script:Cloud.Deleted) | Should -Contain $script:StagingId
        @($script:Cloud.Deleted | Where-Object { $_ -match '/disks/' }).Count | Should -Be 2
        @($script:Az.Calls | Where-Object { $_.Method -ceq 'POST' }).Count | Should -Be 1
        (Get-ForbiddenWrite).Count | Should -Be 0
    }
}

Describe 'the provider under the executor of the stage-module framework (Invoke-RestoreProvider)' {

    BeforeAll {
        Start-VmScenario
        $script:Context.Manifest = [pscustomobject]@{ spec = [pscustomobject]@{ restore = [pscustomobject]@{ options = [pscustomobject]$script:Option } } }
        $plan = [pscustomobject]@{ chosen = 'azure-backup-vm'; chosenKind = 'native' }
        $script:Result = Invoke-RestoreProvider -Plan $plan -Context $script:Context -ProviderRoot (Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'stage-modules' 'restore')
    }

    It 'runs the pre-flight and the restore and returns the result with the resolution added' {
        $script:Result.provider.id | Should -BeExactly 'azure-backup-vm'
        $script:Result.resolution.chosen | Should -BeExactly 'azure-backup-vm'
        @($script:Result.restoredRefs).Count | Should -Be 3
        $script:Cloud.Post.Count | Should -Be 1
    }

    It 'converts to a valid stage-module result' {
        $converted = ConvertTo-RestoreModuleResult -Result $script:Result
        $converted.coverage.state | Should -BeExactly 'complete'
        (Test-StageModuleResult -Result $converted).Valid | Should -BeTrue
    }
}

Describe 'the order of the refs, the proofs and the writes (calls of Add-RestoreCleanupRef and Set-RestoreCleanupProof recorded between the calls of the fake az)' {

    BeforeAll {
        $global:VmRealAddRef = Get-Command -Name Add-RestoreCleanupRef -Module RestoreProvider
        $global:VmRealSetProof = Get-Command -Name Set-RestoreCleanupProof -Module RestoreProvider
        Mock Add-RestoreCleanupRef -MockWith {
            $global:VmTestCloud.Order.Add("ref:$Kind")
            if ($null -ne $Proof) { & $global:VmRealAddRef -Context $Context -Kind $Kind -ResourceId $ResourceId -Proof $Proof }
            else { & $global:VmRealAddRef -Context $Context -Kind $Kind -ResourceId $ResourceId }
        }
        Mock Set-RestoreCleanupProof -MockWith {
            $global:VmTestCloud.Order.Add("proof:$(@($Proof.Keys | Sort-Object) -join ',')")
            & $global:VmRealSetProof -Context $Context -Kind $Kind -ResourceId $ResourceId -Proof $Proof
        }
        Start-VmScenario
        $script:Result = (Invoke-VmProvider)[0]
    }

    AfterAll {
        Remove-Variable -Name VmRealAddRef, VmRealSetProof -Scope Global -ErrorAction SilentlyContinue
    }

    It 'records every ref before the call that creates its resource, the disk set last and just before the restore request, and the jobId after the request' {
        $script:Result.PSObject.Properties.Name | Should -Not -Contain 'failure'
        @($script:Cloud.Order) | Should -Be @(
            'ref:vm'
            'ref:network-interface'
            'ref:storage-account'
            'write:PUT staging'
            'ref:restored-disk-set'
            'write:POST restore'
            'proof:jobId'
            'write:PATCH disk'
            'write:PATCH disk'
            'write:PUT nic'
            'write:PUT vm'
        )
    }

    It 'calls Add-RestoreCleanupRef four times and Set-RestoreCleanupProof once, and the proof of the disk set holds requestedAt and the vault' {
        Should -Invoke Add-RestoreCleanupRef -Times 4 -Exactly -Scope Describe
        Should -Invoke Set-RestoreCleanupProof -Times 1 -Exactly -Scope Describe
        Should -Invoke Add-RestoreCleanupRef -Times 1 -Exactly -Scope Describe -ParameterFilter { $Kind -ceq 'restored-disk-set' -and $ResourceId -ceq $script:GroupId -and $Proof.ContainsKey('requestedAt') -and $Proof.ContainsKey('vaultId') -and -not $Proof.ContainsKey('jobId') }
    }
}

Describe 'a call under WhatIf' {

    It 'is refused by the parameter binder: the provider has no ShouldProcess, so nothing is sent' {
        Start-VmScenario
        { & $script:ProviderPath -Context $script:Context -Options $script:Option -WhatIf } | Should -Throw
        $script:Az.Calls.Count | Should -Be 0
        $script:Context.Restore.CleanupRefs.Count | Should -Be 0
    }
}

# <<END>>
