#Requires -Version 7.4
#Requires -Modules Pester

# src/scripts/dr-pipeline/stage-modules/restore/azure-backup-disk.ps1, the restore provider that restores a managed-disk recovery point of a Backup
# vault (Data Protection) to a NEW disk in the twin group. What it guards: the options are read with literal keys and a wrong one is a customer-config check that
# names it; every pre-flight check has its reason (vault, identity, point, tier, region, key access, role, target group, network) and -Preflight sends only reads; the
# call grants the vault identity the CUSTOM role Forge Backup Disk Restore Target on the twin group through Invoke-WithRestoreRole, which it reads by name and hands to the
# helper exactly as it read it (a definition that holds a star or a write of Microsoft.Authorization is unavailable(role), is never trimmed to pass and is never granted;
# the real helper agrees on every list that these tests send it), validates the restore BEFORE it sends it, records the ref
# of the disk BEFORE the one restore request (FailIfExists, OperationalStore, a disk id in the twin group), finds the job by listing, polls it without ever
# cancelling it, tags the disk it made by PATCH of the disk itself, revokes the role, and hands the disk over in cleanupRefs; a call that does not complete removes
# what it created in its finally block and says why in failure{reason, detail}; a second call of the same run adopts the disk and creates nothing; the result
# validates against the restore-provider-result contract and converts to a stage-module result. Every answer is the fake az behind the real Invoke-ScanAzRest (tests/azure-backup-restore/_common.ps1) and
# every shape is synthetic (no Backup vault was available to read): nothing here reaches Azure and every test writes only under $TestDrive.

[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSAvoidGlobalVars', '', Justification = 'A Pester mock of a module runs in the scope of that module, where $script: is not the one of this file, so the throttle of the tests lives in one table in the global scope that AfterEach removes.')]
param()

BeforeDiscovery {
    # Case: the name of a change that Set-DiskCase makes to the world; Expect: the checks that are then unavailable, each with its reason, and no other.
    $script:PreflightCase = @(
        @{ Name = 'the id of a Recovery Services vault'; Case = 'vault-id-rs'; Expect = @{ 'customer-config' = 'vault-id-invalid' } }
        @{ Name = 'no vaultId (one word for an absent vault)'; Case = 'vault-id-absent'; Expect = @{ 'customer-config' = 'vault-id-missing' } }
        @{ Name = 'a vaultId that is an empty text'; Case = 'vault-id-empty'; Expect = @{ 'customer-config' = 'vault-id-missing' } }
        @{ Name = 'a vaultId that is not an id'; Case = 'vault-id-garbage'; Expect = @{ 'customer-config' = 'vault-id-invalid' } }
        @{ Name = 'a vaultId that is a number'; Case = 'vault-id-number'; Expect = @{ 'customer-config' = 'vault-id-invalid' } }
        @{ Name = 'a source disk id that is the id of a virtual machine'; Case = 'source-id-vm'; Expect = @{ 'customer-config' = 'source-disk-id-invalid' } }
        @{ Name = 'a target disk name with a slash'; Case = 'target-name-slash'; Expect = @{ 'customer-config' = 'target-disk-name-invalid' } }
        @{ Name = 'a target disk name that ends in a dash'; Case = 'target-name-dash'; Expect = @{ 'customer-config' = 'target-disk-name-invalid' } }
        @{ Name = 'timeoutMinutes 0'; Case = 'timeout-zero'; Expect = @{ 'customer-config' = 'timeout-minutes-invalid' } }
        @{ Name = 'timeoutMinutes 1441'; Case = 'timeout-high'; Expect = @{ 'customer-config' = 'timeout-minutes-invalid' } }
        @{ Name = 'timeoutMinutes as text'; Case = 'timeout-text'; Expect = @{ 'customer-config' = 'timeout-minutes-invalid' } }
        @{ Name = 'timeoutMinutes 1.5'; Case = 'timeout-fraction'; Expect = @{ 'customer-config' = 'timeout-minutes-invalid' } }
        @{ Name = 'propagationBudgetSeconds 0'; Case = 'budget-zero'; Expect = @{ 'customer-config' = 'propagation-budget-invalid' } }
        @{ Name = 'propagationBudgetSeconds 3601'; Case = 'budget-high'; Expect = @{ 'customer-config' = 'propagation-budget-invalid' } }
        @{ Name = 'no recovery point in the options or the context and the vault does not list the instance'; Case = 'point-none'; Expect = @{ 'retention' = 'protected-item-not-found' } }
        @{ Name = 'a recovery point of another vault'; Case = 'point-other-vault'; Expect = @{ 'customer-config' = 'recovery-point-not-of-vault' } }
        @{ Name = 'a recovery point id that names the backup instance only'; Case = 'point-instance-only'; Expect = @{ 'customer-config' = 'recovery-point-not-of-vault' } }
        @{ Name = 'an empty text for the id of the recovery point, and no point in the context'; Case = 'point-empty-text'; Expect = @{ 'customer-config' = 'recovery-point-not-of-vault' } }
        @{ Name = 'an empty text for the id of the recovery point and a valid point in the context, which the empty text does not fall through to'; Case = 'point-empty-text-context'; Expect = @{ 'customer-config' = 'recovery-point-not-of-vault' } }
        @{ Name = 'an id of the recovery point that is a number'; Case = 'point-id-number'; Expect = @{ 'customer-config' = 'recovery-point-not-of-vault' } }
        @{ Name = 'a blank id of the recovery point (white space only: Disk keeps the word of its shape rule)'; Case = 'point-blank'; Expect = @{ 'customer-config' = 'recovery-point-not-of-vault' } }
        @{ Name = 'a vault that does not exist'; Case = 'vault-404'; Expect = @{ 'customer-config' = 'vault-not-found'; 'private-endpoint' = 'vault-not-found'; 'private-dns' = 'vault-not-found' } }
        @{ Name = 'a vault with no identity'; Case = 'vault-no-identity'; Expect = @{ 'vault-identity' = 'no-system-identity' } }
        @{ Name = 'a vault with a user-assigned identity only'; Case = 'vault-user-assigned'; Expect = @{ 'vault-identity' = 'no-system-identity' } }
        @{ Name = 'a vault whose principal id is not a GUID'; Case = 'vault-principal-bad'; Expect = @{ 'vault-identity' = 'no-system-identity' } }
        @{ Name = 'a backup instance that does not exist'; Case = 'instance-404'; Expect = @{ 'customer-config' = 'instance-not-found' } }
        @{ Name = 'a backup instance of another disk'; Case = 'instance-other-disk'; Expect = @{ 'customer-config' = 'instance-not-of-source-disk' } }
        @{ Name = 'a recovery point that does not exist'; Case = 'point-404'; Expect = @{ 'retention' = 'recovery-point-not-restorable' } }
        @{ Name = 'a recovery point of the vault tier'; Case = 'point-vault-tier'; Expect = @{ 'retention' = 'tier-not-supported' } }
        @{ Name = 'a recovery point of the context that is of the vault tier'; Case = 'context-point-vault-tier'; Expect = @{ 'retention' = 'tier-not-supported' } }
        @{ Name = 'a source disk that does not exist'; Case = 'source-404'; Expect = @{ 'region' = 'source-disk-not-found'; 'key-access' = 'source-disk-not-found' } }
        @{ Name = 'a source disk in another region than the twin'; Case = 'source-region'; Expect = @{ 'region' = 'region-mismatch' } }
        @{ Name = 'a source disk with a customer-managed key'; Case = 'source-cmk'; Expect = @{ 'key-access' = 'no-proof' } }
        @{ Name = 'no right to write role assignments in the twin group'; Case = 'perm-no-assign'; Expect = @{ 'role' = 'action-not-granted' } }
        @{ Name = 'a right that a notAction takes away'; Case = 'perm-not-action'; Expect = @{ 'role' = 'action-not-granted' } }
        @{ Name = 'permissions that cannot be read'; Case = 'perm-403'; Expect = @{ 'role' = 'probe-unavailable' } }
        @{ Name = 'a twin group that does not exist'; Case = 'group-404'; Expect = @{ 'target-group' = 'group-not-found' } }
        @{ Name = 'a vault with public access disabled and no private endpoint'; Case = 'net-disabled'; Expect = @{ 'private-endpoint' = 'no-private-endpoint' } }
        @{ Name = 'a vault with public access disabled and a pending private endpoint'; Case = 'net-pending'; Expect = @{ 'private-endpoint' = 'private-endpoint-not-approved' } }
        @{ Name = 'a vault with public access disabled and an approved private endpoint (the zone cannot be judged)'; Case = 'net-approved'; Expect = @{ 'private-dns' = 'private-dns-not-evaluated' } }
        @{ Name = 'a vault that says another word than Enabled or Disabled'; Case = 'net-unknown'; Expect = @{ 'private-endpoint' = 'vault-network-unreadable'; 'private-dns' = 'vault-network-unreadable' } }
    )

    # The role definitions that the pre-flight must not grant. Case: the change that Set-DiskCase makes to the answer of the roleDefinitions read; Reason: the reason of the role check.
    # The definition is judged as it was read: the first three are no custom role, the others hold what Invoke-WithRestoreRole refuses or a role that cannot be named.
    $script:RoleCase = @(
        @{ Name = 'no role definition of the name of the custom role'; Case = 'roledef-empty'; Reason = 'custom-role-missing' }
        @{ Name = 'only the built-in Disk Restore Operator, which is another name'; Case = 'roledef-builtin'; Reason = 'custom-role-missing' }
        @{ Name = 'two role definitions of that name'; Case = 'roledef-two'; Reason = 'custom-role-ambiguous' }
        @{ Name = 'the built-in definition with its star under the name of the custom role'; Case = 'roledef-builtin-copy'; Reason = 'role-definition-privileged' }
        @{ Name = 'a custom role with the action *'; Case = 'roledef-star'; Reason = 'role-definition-privileged' }
        @{ Name = 'a custom role with a star for one provider'; Case = 'roledef-provider-star'; Reason = 'role-definition-privileged' }
        @{ Name = 'a custom role that writes a lock'; Case = 'roledef-lock-write'; Reason = 'role-definition-privileged' }
        @{ Name = 'a custom role that deletes a lock'; Case = 'roledef-lock-delete'; Reason = 'role-definition-privileged' }
        @{ Name = 'a custom role that writes role assignments'; Case = 'roledef-assignment-write'; Reason = 'role-definition-privileged' }
        @{ Name = 'a custom role whose second block of permissions holds a privileged action'; Case = 'roledef-second-block'; Reason = 'role-definition-privileged' }
        @{ Name = 'a custom role with a star in its data actions'; Case = 'roledef-data-star'; Reason = 'role-definition-privileged' }
        @{ Name = 'a custom role with a star and an action that is no operation of a provider'; Case = 'roledef-star-and-garbage'; Reason = 'role-definition-privileged' }
        @{ Name = 'a custom role with no action'; Case = 'roledef-no-actions'; Reason = 'role-definition-invalid' }
        @{ Name = 'a custom role with no permissions'; Case = 'roledef-no-permissions'; Reason = 'role-definition-invalid' }
        @{ Name = 'a custom role with an action that is a number'; Case = 'roledef-action-number'; Reason = 'role-definition-invalid' }
        @{ Name = 'a custom role with an action that is no operation of a provider'; Case = 'roledef-action-format'; Reason = 'role-definition-invalid' }
        @{ Name = 'a custom role of another subscription'; Case = 'roledef-id-other-subscription'; Reason = 'role-definition-invalid' }
        @{ Name = 'a custom role of a management group'; Case = 'roledef-id-management-group'; Reason = 'role-definition-invalid' }
        @{ Name = 'a custom role with a data action that is a number'; Case = 'roledef-data-number'; Reason = 'role-definition-privileged' }
        @{ Name = 'a custom role with a block of permissions that is a text'; Case = 'roledef-block-text'; Reason = 'role-definition-invalid' }
    )
    $script:PreflightCase = @($script:PreflightCase) + @($script:RoleCase | ForEach-Object { @{ Name = $_.Name; Case = $_.Case; Expect = @{ 'role' = $_.Reason } } })

    # The lists of actions that the real Invoke-WithRestoreRole and the provider must judge alike. The base is the list of the custom role of the fixture; Extra is added to it; Source takes the
    # list of a recorded role; Reason is what the provider says (privileged: a star or a write of Microsoft.Authorization; invalid: no list or no operations), and Verdict
    # says whether the helper takes the list. A list that the helper refuses is never passed to it and never trimmed until it is taken.
    $script:RoleParity = @(
        @{ Name = 'the actions of the custom role of the fixture'; Extra = @(); Source = ''; Verdict = 'taken'; Reason = '' }
        @{ Name = 'those actions and a read of locks'; Extra = @('Microsoft.Authorization/locks/read'); Source = ''; Verdict = 'taken'; Reason = '' }
        @{ Name = 'those actions and a read of role assignments, in other letters'; Extra = @('microsoft.authorization/roleassignments/READ'); Source = ''; Verdict = 'taken'; Reason = '' }
        @{ Name = 'those actions twice'; Extra = @('Microsoft.Compute/disks/read'); Source = ''; Verdict = 'taken'; Reason = '' }
        @{ Name = 'those actions and the write of a lock'; Extra = @('Microsoft.Authorization/locks/write'); Source = ''; Verdict = 'refused'; Reason = 'role-definition-privileged' }
        @{ Name = 'those actions and the delete of a lock'; Extra = @('Microsoft.Authorization/locks/delete'); Source = ''; Verdict = 'refused'; Reason = 'role-definition-privileged' }
        @{ Name = 'those actions and the write of a role assignment'; Extra = @('Microsoft.Authorization/roleAssignments/write'); Source = ''; Verdict = 'refused'; Reason = 'role-definition-privileged' }
        @{ Name = 'those actions and an Authorization action in capitals'; Extra = @('MICROSOFT.AUTHORIZATION/locks/write'); Source = ''; Verdict = 'refused'; Reason = 'role-definition-privileged' }
        @{ Name = 'those actions and elevateAccess'; Extra = @('Microsoft.Authorization/elevateAccess/action'); Source = ''; Verdict = 'refused'; Reason = 'role-definition-privileged' }
        @{ Name = 'those actions and the action *'; Extra = @('*'); Source = ''; Verdict = 'refused'; Reason = 'role-definition-privileged' }
        @{ Name = 'those actions and a star for one provider'; Extra = @('Microsoft.Compute/*'); Source = ''; Verdict = 'refused'; Reason = 'role-definition-privileged' }
        @{ Name = 'those actions and the star read of Microsoft.Authorization'; Extra = @('Microsoft.Authorization/*/read'); Source = ''; Verdict = 'refused'; Reason = 'role-definition-privileged' }
        @{ Name = 'those actions and a text that is no action'; Extra = @('disks/read'); Source = ''; Verdict = 'refused'; Reason = 'role-definition-invalid' }
        @{ Name = 'those actions and a provider with no operation'; Extra = @('Microsoft.Compute'); Source = ''; Verdict = 'refused'; Reason = 'role-definition-invalid' }
        @{ Name = 'those actions and an action with a space at its end'; Extra = @('Microsoft.Compute/disks/read '); Source = ''; Verdict = 'refused'; Reason = 'role-definition-invalid' }
        @{ Name = 'those actions and a number'; Extra = @(5); Source = ''; Verdict = 'refused'; Reason = 'role-definition-invalid' }
        @{ Name = 'a list with no action'; Extra = @(); Source = 'empty'; Verdict = 'refused'; Reason = 'role-definition-invalid' }
        @{ Name = 'the built-in Disk Restore Operator as its recorded definition lists it'; Extra = @(); Source = 'builtin-disk'; Verdict = 'refused'; Reason = 'role-definition-privileged' }
        @{ Name = 'the built-in Storage Account Backup Contributor as its recorded definition lists it'; Extra = @(); Source = 'builtin-storage'; Verdict = 'refused'; Reason = 'role-definition-privileged' }
    )

    # A call that ends with a failure result. Reason and Detail: failure.reason and a text that failure.detail holds; Restores: the restore requests that were sent; Request: whether
    # the service accepted the request (requestedAt and the point are then set); Started and Completed: whether the job gave its start and its end; Refs: the cleanup refs that remain;
    # Deleted: the disks that the call removed in its finally (a disk that the service made after the request and that the call could not tag is attributed
    # to the run and removed; a call whose disk was never made, or whose tag write is refused for good, deletes nothing).
    $script:FailureCase = @(
        @{ Name = 'a validation that is refused with 403 until the budget of the role ends'; Case = 'validate-403'; Reason = 'role'; Detail = 'budget-exhausted'; Restores = 0; Request = $false; Started = $false; Completed = $false; Refs = 0; Deleted = 0 }
        @{ Name = 'a validation that is refused with 400'; Case = 'validate-400'; Reason = 'engine-error'; Detail = 'status 400'; Restores = 0; Request = $false; Started = $false; Completed = $false; Refs = 0; Deleted = 0 }
        @{ Name = 'a validation that is refused with 404'; Case = 'validate-404'; Reason = 'target-group'; Detail = 'status 404'; Restores = 0; Request = $false; Started = $false; Completed = $false; Refs = 0; Deleted = 0 }
        @{ Name = 'a restore request that is refused with 403'; Case = 'restore-403'; Reason = 'role'; Detail = 'status 403'; Restores = 1; Request = $false; Started = $false; Completed = $false; Refs = 1; Deleted = 0 }
        @{ Name = 'a restore request that is refused with 409'; Case = 'restore-409'; Reason = 'engine-error'; Detail = 'status 409'; Restores = 1; Request = $false; Started = $false; Completed = $false; Refs = 1; Deleted = 0 }
        @{ Name = 'a restore request that is refused with 500'; Case = 'restore-500'; Reason = 'engine-error'; Detail = 'status 500'; Restores = 1; Request = $false; Started = $false; Completed = $false; Refs = 1; Deleted = 0 }
        @{ Name = 'a restore job that is never listed'; Case = 'no-job'; Reason = 'timeout'; Detail = 'no restore job of the instance was listed'; Restores = 1; Request = $true; Started = $false; Completed = $false; Refs = 1; Deleted = 1 }
        @{ Name = 'a restore job that started before the request'; Case = 'old-job'; Reason = 'timeout'; Detail = 'no restore job of the instance was listed'; Restores = 1; Request = $true; Started = $false; Completed = $false; Refs = 1; Deleted = 1 }
        @{ Name = 'two restore jobs of the instance after the request'; Case = 'two-jobs'; Reason = 'engine-error'; Detail = 'two restore jobs'; Restores = 1; Request = $true; Started = $false; Completed = $false; Refs = 1; Deleted = 1 }
        @{ Name = 'a restore job that ended Failed with an error code'; Case = 'job-failed'; Reason = 'engine-error'; Detail = 'ended Failed with the code SyntheticRestoreFailure'; Restores = 1; Request = $true; Started = $true; Completed = $false; Refs = 1; Deleted = 0 }
        @{ Name = 'a restore job that ended Cancelled'; Case = 'job-cancelled'; Reason = 'engine-error'; Detail = 'ended Cancelled'; Restores = 1; Request = $true; Started = $true; Completed = $false; Refs = 1; Deleted = 0 }
        @{ Name = 'a restore job that is still running when the wait ends'; Case = 'job-timeout'; Reason = 'timeout'; Detail = 'did not end before the deadline'; Restores = 1; Request = $true; Started = $true; Completed = $false; Refs = 1; Deleted = 1 }
        @{ Name = 'a completed job and no disk in the twin group'; Case = 'disk-missing'; Reason = 'engine-error'; Detail = 'the disk is not in the twin group'; Restores = 1; Request = $true; Started = $true; Completed = $true; Refs = 1; Deleted = 0 }
        @{ Name = 'a disk that cannot be tagged (403)'; Case = 'tag-403'; Reason = 'engine-error'; Detail = 'could not be tagged (status 403)'; Restores = 1; Request = $true; Started = $true; Completed = $true; Refs = 1; Deleted = 0 }
        @{ Name = 'a deadline that passes while the job is polled'; Case = 'deadline-poll'; Reason = 'timeout'; Detail = 'deadline'; Restores = 1; Request = $true; Started = $false; Completed = $false; Refs = 1; Deleted = 1 }
    )
}

BeforeAll {
    . (Join-Path $PSScriptRoot '..' '..' 'azure-backup-restore' '_common.ps1')
    $script:RepoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..' '..' '..')).Path
    $script:LibDir = Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'lib'
    $script:RestoreRoot = Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'stage-modules' 'restore'
    $script:ProviderPath = Join-Path $script:RestoreRoot 'azure-backup-disk.ps1'
    $script:FixtureDir = Join-Path $script:RepoRoot 'tests' 'azure-backup-restore' 'fixtures' 'providers' 'azure-backup-disk' 'synthetic'
    $script:VmFixtureDir = Join-Path $script:RepoRoot 'tests' 'azure-backup-restore' 'fixtures' 'api' 'azure-backup-vm'
    # What this file may remove at the end: only what it loaded itself. CI runs every file of tests/unit in one process.
    $script:ModuleNamesBefore = @(Get-Module -All | ForEach-Object { $_.Name })
    $script:NoAzure = Enter-NoAzureGuard -Root $TestDrive
    $script:ExitCodeBefore = Get-TestExitCodeState

    foreach ($name in 'ScanEngine.Common', 'ForgeRunTag', 'AzureBackupRest', 'RestorePreflight', 'RestoreRole', 'RestoreProvider', 'StageModule.Common') {
        Import-Module (Join-Path $script:LibDir "$name.psm1") -ErrorAction Stop
    }
    # The delete of the cleanup path polls the resource until it reads not found: the module variable that its timing reads is shortened here.
    & (Get-Module RestoreProvider) { $script:CleanupDeleteTiming = @{ PollSeconds = 0.01; DefaultBudgetSeconds = 300 } }

    # The ids and the values that the fixtures hold as <guid-n> placeholders; the subscription is the all-ones one that the fixtures and the context share.
    $script:Sub = '00000000-0000-0000-0000-000000000003'
    $script:Principal = 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa'
    $script:Tenant = 'bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb'
    $script:RoleGuid = '55555555-5555-5555-5555-555555555555'
    $script:VaultId = "/subscriptions/$($script:Sub)/resourceGroups/rg-bkp-vault/providers/Microsoft.DataProtection/backupVaults/bv-disk-01"
    $script:InstanceId = "$($script:VaultId)/backupInstances/bi-disk-01"
    $script:PointId = "$($script:InstanceId)/recoveryPoints/rp-0001"
    $script:VaultPointId = "$($script:InstanceId)/recoveryPoints/rp-0002"
    $script:SourceDiskId = "/subscriptions/$($script:Sub)/resourceGroups/rg-source/providers/Microsoft.Compute/disks/disk-src-01"
    $script:TwinGroupName = 'rg-forge-dt-test'
    $script:RoleName = 'Forge Backup Disk Restore Target'
    $script:BuiltInRoleName = 'Disk Restore Operator'
    $script:RoleAssignmentPattern = '/providers/Microsoft\.Authorization/roleAssignments/[0-9a-fA-F-]{36}$'

    function Read-DiskFixture {
        param([Parameter(Mandatory)][string]$Name, [hashtable]$Replace = @{}, [string]$Directory = $script:FixtureDir)
        $text = Get-Content -LiteralPath (Join-Path $Directory $Name) -Raw -Encoding utf8
        foreach ($key in $Replace.Keys) { $text = $text.Replace([string]$key, [string]$Replace[$key]) }
        $document = ConvertFrom-Json -InputObject $text -AsHashtable
        if ($document.ContainsKey('body')) { return $document['body'] }
        @{ value = $document['value'] }
    }

    function Read-DiskVault {
        param([string]$Name = 'backup-vault.json')
        Read-DiskFixture -Name $Name -Replace @{ '<guid-1>' = $script:Principal; '<guid-2>' = $script:Tenant }
    }

    # The answer of the roleDefinitions read for the custom role of the fixture: one definition, the id of a role of the subscription, one block of permissions with five concrete actions.
    function Read-DiskRoleList {
        Read-DiskFixture -Name 'role-custom-disk-restore-target.json' -Replace @{ '<guid-5>' = $script:RoleGuid }
    }

    # The same answer with one change: the blocks of permissions (each a hashtable with actions and dataActions), the id or the name of the definition.
    function Get-DiskRoleList {
        param([object[]]$Permission, [string]$Id, [string]$Name)
        $list = Read-DiskRoleList
        $definition = $list['value'][0]
        if ($PSBoundParameters.ContainsKey('Permission')) { $definition['properties']['permissions'] = @($Permission) }
        if ($PSBoundParameters.ContainsKey('Id')) { $definition['id'] = $Id }
        if ($PSBoundParameters.ContainsKey('Name')) { $definition['properties']['roleName'] = $Name }
        $list
    }

    # The actions of the custom role of the fixture, or of a recorded role (the actions as the files hold them, so that no copy of them can drift).
    function Get-DiskRoleFileAction {
        param([ValidateSet('custom', 'builtin-disk', 'builtin-storage', IgnoreCase = $false)][string]$Source = 'custom')
        $list = switch ($Source) {
            'custom' { Read-DiskRoleList }
            'builtin-disk' { Read-DiskFixture -Name 'role-disk-restore-operator.json' -Directory $script:VmFixtureDir -Replace @{ '<guid-1>' = $script:Sub; '<guid-5>' = $script:RoleGuid } }
            'builtin-storage' { Read-DiskFixture -Name 'role-storage-account-backup-contributor.json' -Directory $script:VmFixtureDir -Replace @{ '<guid-1>' = $script:Sub; '<guid-6>' = $script:RoleGuid } }
        }
        @($list['value'][0]['properties']['permissions']) | ForEach-Object { @($_['actions']) }
    }

    # The list of one row of the parity table, one action at a time: the actions of the custom role of the fixture and the extra ones, or the list of a recorded role, or none.
    function Get-DiskParityList {
        param([string]$Source, [object[]]$Extra)
        switch ($Source) {
            'empty' { }
            'builtin-disk' { Get-DiskRoleFileAction -Source 'builtin-disk' }
            'builtin-storage' { Get-DiskRoleFileAction -Source 'builtin-storage' }
            default { Get-DiskRoleFileAction -Source 'custom'; $Extra }
        }
    }

    # A fake az with a Backup vault, a backup instance with one snapshot-tier recovery point, a source disk, the role definition, and the permissions of an operator
    # who may do everything. The restore request makes the (untagged) disk and a completed restore job, a DELETE removes the disk or the assignment, and the routes
    # that change with the state are put in front of the defaults at the moment of the change: a test puts its own routes in front of all of them (Add-DiskRoute).
    function New-DiskWorld {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'It builds objects in memory and changes nothing.')]
        param([string]$TwinRg = $script:TwinGroupName, [string]$TargetName = '', [switch]$DiskThere)

        $context = New-RestoreTestContext -TwinRg $TwinRg
        $twinGroup = "/subscriptions/$($script:Sub)/resourceGroups/$TwinRg"
        $targetName = $(if ($TargetName.Length -gt 0) { $TargetName } else { New-RestoreResourceName -RunId $context.RunId -Index 0 -Prefix 'rst' })
        $target = "$twinGroup/providers/Microsoft.Compute/disks/$targetName"
        $jobCompleted = Read-DiskFixture -Name 'job-restore-completed.json'
        $jobOther = Read-DiskFixture -Name 'job-restore-other-instance.json'
        $diskTemplate = Read-DiskFixture -Name 'restored-disk.json'
        $diskTemplate['id'] = $target
        $diskTemplate['name'] = $targetName
        $state = New-AzRestState
        $store = @{
            Disk = $null; CreateDisk = $true; Assignments = @{}
            AssignmentPuts = [System.Collections.Generic.List[string]]::new(); Revoked = [System.Collections.Generic.List[string]]::new(); Patches = [System.Collections.Generic.List[object]]::new()
            ValidateCount = 0; RestoreCount = 0; DiskDeleted = 0; RefsAtRestore = $null; AssignmentsAtValidate = -1; AssignmentsAtRestore = -1
            DefaultCount = 0; MiddleCount = 0
            Jobs = @($jobCompleted); JobDetail = @{ 'job-0001' = $jobCompleted; 'job-0099' = $jobOther }
            # what a test can hook into: a block that runs when the disk is read, when a job is read and when the restore is validated, and the block that makes the disk the way the service does
            OnDiskRead = $null; OnJobRead = $null; OnValidate = $null; MakeDisk = $null
        }
        $targetPattern = [regex]::Escape($target) + '$'
        $targetTagsPattern = [regex]::Escape($target) + '/providers/Microsoft\.Resources/tags/default$'
        $vaultJobs = [regex]::Escape("$($script:VaultId)/jobs") + '$'
        $notFound = @{ Status = 404; Code = 'ResourceNotFound' }

        $insert = {
            param($Route)
            $state.Routes.Insert($state.Routes.Count - $store.DefaultCount - $store.MiddleCount, $Route)
            $store.MiddleCount = 1 + $store.MiddleCount
        }.GetNewClosure()
        $goneRoute = New-AzRestRoute -Entry @{ Method = 'GET'; Pattern = "($targetPattern|$targetTagsPattern)"; Fail = $notFound }
        $existsRoute = New-AzRestRoute -Entry @{ Method = 'GET'; Pattern = $targetPattern; Reply = { if ($null -ne $store.OnDiskRead) { & $store.OnDiskRead }; $store.Disk }.GetNewClosure() }
        $tagsRoute = New-AzRestRoute -Entry @{ Method = 'GET'; Pattern = $targetTagsPattern; Reply = { $tags = $store.Disk['tags']; if ($null -eq $tags) { $tags = @{} }; @{ properties = @{ tags = $tags } } }.GetNewClosure() }
        $jobsRoute = New-AzRestRoute -Entry @{ Method = 'GET'; Pattern = $vaultJobs; Reply = { @{ value = @($store.Jobs) } }.GetNewClosure() }
        $assignmentGone = New-AzRestRoute -Entry @{ Method = 'GET'; Pattern = $script:RoleAssignmentPattern; Fail = $notFound }

        $assignmentPut = {
            param($Call)
            $store.Assignments[$Call.Path] = $Call.Body
            $store.AssignmentPuts.Add($Call.Path)
            @{ id = $Call.Path; name = ($Call.Path -split '/')[-1]; properties = $Call.Body['properties'] }
        }.GetNewClosure()
        $assignmentGet = {
            param($Call)
            $stored = $store.Assignments[$Call.Path]
            if ($null -eq $stored) { $stored = @{ properties = @{} } }
            @{ id = $Call.Path; name = ($Call.Path -split '/')[-1]; properties = $stored['properties'] }
        }.GetNewClosure()
        $assignmentDelete = {
            param($Call)
            $store.Assignments.Remove($Call.Path)
            $store.Revoked.Add($Call.Path)
            & $insert $assignmentGone
            $null
        }.GetNewClosure()
        $validateReply = {
            $store.ValidateCount = 1 + $store.ValidateCount
            $store.AssignmentsAtValidate = $store.Assignments.Count
            if ($null -ne $store.OnValidate) { & $store.OnValidate }
            $null
        }.GetNewClosure()
        $restoreReply = {
            $store.RestoreCount = 1 + $store.RestoreCount
            $store.RefsAtRestore = @(@($context.Restore.CleanupRefs) | ForEach-Object { '{0}|{1}' -f $_.kind, $_.resourceId })
            $store.AssignmentsAtRestore = $store.Assignments.Count
            if ($store.CreateDisk) {
                $store.Disk = $diskTemplate
                & $insert $existsRoute
                & $insert $tagsRoute
            }
            & $insert $jobsRoute
            $null
        }.GetNewClosure()
        $jobDetail = { param($Call) if ($null -ne $store.OnJobRead) { & $store.OnJobRead }; $store.JobDetail[($Call.Path -split '/')[-1]] }.GetNewClosure()
        $patchReply = {
            param($Call)
            $store.Patches.Add($Call.Body)
            $store.Disk['tags'] = $Call.Body['tags']
            $store.Disk
        }.GetNewClosure()
        $diskDelete = {
            $store.DiskDeleted = 1 + $store.DiskDeleted
            $store.Disk = $null
            & $insert $goneRoute
            $null
        }.GetNewClosure()

        $roleList = Read-DiskRoleList
        $allowAll = @{ value = @(@{ actions = @('*'); notActions = @(); dataActions = @(); notDataActions = @() }) }
        [void](Set-AzRestRoutes -State $state -Route @(
                @{ Method = 'GET'; Pattern = [regex]::Escape($script:VaultId) + '$'; Body = (Read-DiskVault) }
                @{ Method = 'GET'; Pattern = [regex]::Escape($script:InstanceId) + '$'; Body = (Read-DiskFixture -Name 'backup-instance.json') }
                @{ Method = 'GET'; Pattern = [regex]::Escape($script:PointId) + '$'; Body = (Read-DiskFixture -Name 'recovery-point-operational.json') }
                @{ Method = 'GET'; Pattern = [regex]::Escape($script:VaultPointId) + '$'; Body = (Read-DiskFixture -Name 'recovery-point-vault-tier.json') }
                @{ Method = 'GET'; Pattern = [regex]::Escape($script:SourceDiskId) + '$'; Body = (Read-DiskFixture -Name 'source-disk.json') }
                @{ Method = 'GET'; Pattern = '/providers/Microsoft\.Authorization/roleDefinitions$'; RequireParameter = '$filter'; Body = $roleList }
                @{ Method = 'GET'; Pattern = '/providers/Microsoft\.Authorization/permissions$'; Body = $allowAll }
                @{ Method = 'GET'; Pattern = [regex]::Escape($twinGroup) + '/providers/Microsoft\.Resources/tags/default$'; Body = @{ properties = @{ tags = @{} } } }
                @{ Method = 'PUT'; Pattern = $script:RoleAssignmentPattern; Reply = $assignmentPut }
                @{ Method = 'GET'; Pattern = $script:RoleAssignmentPattern; Reply = $assignmentGet }
                @{ Method = 'DELETE'; Pattern = $script:RoleAssignmentPattern; Reply = $assignmentDelete }
                @{ Method = 'POST'; Pattern = [regex]::Escape($script:InstanceId) + '/validateRestore$'; Reply = $validateReply }
                @{ Method = 'POST'; Pattern = [regex]::Escape($script:InstanceId) + '/restore$'; Reply = $restoreReply }
                @{ Method = 'GET'; Pattern = $vaultJobs; Body = @{ value = @() } }
                @{ Method = 'GET'; Pattern = [regex]::Escape("$($script:VaultId)/jobs/") + '[^/]+$'; Reply = $jobDetail }
                @{ Method = 'GET'; Pattern = "($targetPattern|$targetTagsPattern)"; Fail = $notFound }
                @{ Method = 'PATCH'; Pattern = $targetPattern; Reply = $patchReply }
                @{ Method = 'DELETE'; Pattern = $targetPattern; Reply = $diskDelete }
            ))
        $store.DefaultCount = $state.Routes.Count
        # the disk as the service makes it: there from then on, untagged, and read, tagged and removed like any other
        $store.MakeDisk = {
            $store.Disk = $diskTemplate
            & $insert $existsRoute
            & $insert $tagsRoute
        }.GetNewClosure()
        if ($DiskThere) {
            $store.Disk = $diskTemplate
            & $insert $existsRoute
            & $insert $tagsRoute
        }
        [pscustomobject]@{
            State    = $state
            Store    = $store
            Context  = $context
            Options  = @{ vaultId = $script:VaultId; sourceDiskId = $script:SourceDiskId; recoveryPoint = @{ id = $script:PointId } }
            TwinId   = $twinGroup
            TargetId = $target
            Template = $diskTemplate
        }
    }

    function Add-DiskRoute {
        param([Parameter(Mandatory)][pscustomobject]$World, [Parameter(Mandatory)][hashtable]$Entry)
        [void](Set-AzRestRoutes -State $World.State -Route @($Entry))
    }

    # What the provider answers, and the error when it raised one. The working folder is $TestDrive, so that nothing can be written into the repository.
    function Invoke-DiskProvider {
        param([Parameter(Mandatory)][pscustomobject]$World, [switch]$Preflight)
        Push-Location $TestDrive
        try {
            $arguments = @{ Context = $World.Context; Options = $World.Options }
            if ($Preflight) { $arguments['Preflight'] = $true }
            $output = @(& $script:ProviderPath @arguments)
            [pscustomobject]@{ Output = $output; Error = $null }
        }
        catch { [pscustomobject]@{ Output = @(); Error = $_ } }
        finally { Pop-Location }
    }

    function Get-DiskCall {
        param([Parameter(Mandatory)][pscustomobject]$World, [string]$Method, [string]$Like)
        $calls = @($World.State.Calls | Where-Object { ([string]::IsNullOrEmpty($Method) -or $_.Method -ceq $Method) -and ([string]::IsNullOrEmpty($Like) -or $_.Path -like $Like) })
        , $calls
    }

    function Get-DiskWrite {
        param([Parameter(Mandatory)][pscustomobject]$World)
        $calls = @($World.State.Calls | Where-Object { $_.Method -cne 'GET' })
        , $calls
    }

    function ConvertTo-DiskStageResult {
        param([Parameter(Mandatory)][pscustomobject]$Result)
        $converted = ConvertTo-RestoreModuleResult -Result $Result
        [pscustomobject]@{ Stage = $converted; Check = (Test-StageModuleResult -Result $converted) }
    }

    # One change that a pre-flight case makes to a world: an option, the context, or a route in front of the defaults.
    function Set-DiskCase {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'It changes a fake in memory.')]
        param([Parameter(Mandatory)][pscustomobject]$World, [Parameter(Mandatory)][string]$Case)

        $notFound = @{ Status = 404; Code = 'ResourceNotFound' }
        $vaultRoute = [regex]::Escape($script:VaultId) + '$'
        $twinPermissions = [regex]::Escape($World.TwinId) + '/providers/Microsoft\.Authorization/permissions$'
        $vaultWith = {
            param($Properties)
            $vault = Read-DiskVault
            foreach ($key in $Properties.Keys) { $vault['properties'][$key] = $Properties[$key] }
            $vault
        }
        # what the roleDefinitions read answers instead, and the actions of the custom role of the fixture that a case adds to
        $roleAnswer = {
            param($List)
            Add-DiskRoute -World $World -Entry @{ Method = 'GET'; Pattern = '/providers/Microsoft\.Authorization/roleDefinitions$'; RequireParameter = '$filter'; Body = $List }
        }
        $customAction = @(Get-DiskRoleFileAction -Source 'custom')
        switch ($Case) {
            'vault-id-rs' { $World.Options['vaultId'] = "/subscriptions/$($script:Sub)/resourceGroups/rg-bkp-vault/providers/Microsoft.RecoveryServices/vaults/rsv-01" }
            'vault-id-absent' { $World.Options.Remove('vaultId') }
            'vault-id-empty' { $World.Options['vaultId'] = '' }
            'vault-id-garbage' { $World.Options['vaultId'] = 'bv-example' }
            'vault-id-number' { $World.Options['vaultId'] = 5 }
            'source-id-vm' { $World.Options['sourceDiskId'] = "/subscriptions/$($script:Sub)/resourceGroups/rg-source/providers/Microsoft.Compute/virtualMachines/vm-src-01" }
            'target-name-slash' { $World.Options['targetDiskName'] = 'bad/name' }
            'target-name-dash' { $World.Options['targetDiskName'] = 'name-' }
            'timeout-zero' { $World.Options['timeoutMinutes'] = 0 }
            'timeout-high' { $World.Options['timeoutMinutes'] = 1441 }
            'timeout-text' { $World.Options['timeoutMinutes'] = '60' }
            'timeout-fraction' { $World.Options['timeoutMinutes'] = 1.5 }
            'budget-zero' { $World.Options['propagationBudgetSeconds'] = 0 }
            'budget-high' { $World.Options['propagationBudgetSeconds'] = 3601 }
            'point-none' {
                $World.Options.Remove('recoveryPoint')
                Add-DiskRoute -World $World -Entry @{ Method = 'GET'; Pattern = [regex]::Escape($script:VaultId) + '/backupInstances$'; Body = @{ value = @() } }
            }
            'point-other-vault' { $World.Options['recoveryPoint'] = @{ id = $script:PointId.Replace('bv-disk-01', 'bv-other') } }
            'point-instance-only' { $World.Options['recoveryPoint'] = @{ id = $script:InstanceId } }
            'point-empty-text' { $World.Options['recoveryPoint'] = @{ id = '' } }
            'point-empty-text-context' {
                $World.Options['recoveryPoint'] = @{ id = '' }
                $World.Context.Restore.RecoveryPoint = [pscustomobject]@{ id = $script:PointId; createdAt = '2026-11-09T20:00:00.0000000Z'; tier = 'snapshot'; tierNative = 'OperationalStore'; consistency = 'unknown'; source = 'azure-backup' }
            }
            'point-id-number' { $World.Options['recoveryPoint'] = @{ id = 5 } }
            'point-blank' { $World.Options['recoveryPoint'] = @{ id = '   ' } }
            'vault-404' { Add-DiskRoute -World $World -Entry @{ Method = 'GET'; Pattern = $vaultRoute; Fail = $notFound } }
            'vault-no-identity' { Add-DiskRoute -World $World -Entry @{ Method = 'GET'; Pattern = $vaultRoute; Body = (Read-DiskVault -Name 'backup-vault-no-identity.json') } }
            'vault-user-assigned' {
                $vault = Read-DiskVault
                $vault['identity'] = @{ type = 'UserAssigned'; userAssignedIdentities = @{} }
                Add-DiskRoute -World $World -Entry @{ Method = 'GET'; Pattern = $vaultRoute; Body = $vault }
            }
            'vault-principal-bad' {
                $vault = Read-DiskVault
                $vault['identity']['principalId'] = 'not-a-guid'
                Add-DiskRoute -World $World -Entry @{ Method = 'GET'; Pattern = $vaultRoute; Body = $vault }
            }
            'instance-404' { Add-DiskRoute -World $World -Entry @{ Method = 'GET'; Pattern = [regex]::Escape($script:InstanceId) + '$'; Fail = $notFound } }
            'instance-other-disk' {
                $instance = Read-DiskFixture -Name 'backup-instance.json'
                $instance['properties']['dataSourceInfo']['resourceID'] = $script:SourceDiskId.Replace('disk-src-01', 'disk-src-02')
                Add-DiskRoute -World $World -Entry @{ Method = 'GET'; Pattern = [regex]::Escape($script:InstanceId) + '$'; Body = $instance }
            }
            'point-404' { Add-DiskRoute -World $World -Entry @{ Method = 'GET'; Pattern = [regex]::Escape($script:PointId) + '$'; Fail = $notFound } }
            'point-vault-tier' { $World.Options['recoveryPoint'] = @{ id = $script:VaultPointId } }
            'context-point-vault-tier' {
                $World.Context.Restore.RecoveryPoint = [pscustomobject]@{ id = $script:PointId; createdAt = '2026-11-09T20:00:00.0000000Z'; tier = 'vault'; tierNative = 'VaultStore'; consistency = 'unknown'; source = 'azure-backup' }
            }
            'source-404' { Add-DiskRoute -World $World -Entry @{ Method = 'GET'; Pattern = [regex]::Escape($script:SourceDiskId) + '$'; Fail = $notFound } }
            'source-region' {
                $disk = Read-DiskFixture -Name 'source-disk.json'
                $disk['location'] = 'eastus'
                Add-DiskRoute -World $World -Entry @{ Method = 'GET'; Pattern = [regex]::Escape($script:SourceDiskId) + '$'; Body = $disk }
            }
            'source-cmk' { Add-DiskRoute -World $World -Entry @{ Method = 'GET'; Pattern = [regex]::Escape($script:SourceDiskId) + '$'; Body = (Read-DiskFixture -Name 'source-disk-cmk.json') } }
            'perm-no-assign' {
                $rights = @('Microsoft.Compute/disks/read', 'Microsoft.Compute/disks/write', 'Microsoft.Authorization/roleAssignments/delete')
                Add-DiskRoute -World $World -Entry @{ Method = 'GET'; Pattern = $twinPermissions; Body = @{ value = @(@{ actions = $rights; notActions = @() }) } }
            }
            'perm-not-action' {
                Add-DiskRoute -World $World -Entry @{ Method = 'GET'; Pattern = $twinPermissions; Body = @{ value = @(@{ actions = @('*'); notActions = @('Microsoft.Authorization/roleAssignments/write') }) } }
            }
            'perm-403' { Add-DiskRoute -World $World -Entry @{ Method = 'GET'; Pattern = '/providers/Microsoft\.Authorization/permissions$'; Fail = @{ Status = 403; Code = 'AuthorizationFailed' } } }
            'roledef-empty' { & $roleAnswer @{ value = @() } }
            'roledef-builtin' { & $roleAnswer (Read-DiskFixture -Name 'role-disk-restore-operator.json' -Directory $script:VmFixtureDir -Replace @{ '<guid-1>' = $script:Sub; '<guid-5>' = $script:RoleGuid }) }
            'roledef-two' {
                $list = Read-DiskRoleList
                $list['value'] = @($list['value'][0], $list['value'][0])
                & $roleAnswer $list
            }
            'roledef-builtin-copy' {
                $builtIn = Read-DiskFixture -Name 'role-disk-restore-operator.json' -Directory $script:VmFixtureDir -Replace @{ '<guid-1>' = $script:Sub; '<guid-5>' = $script:RoleGuid }
                $builtIn['value'][0]['properties']['roleName'] = $script:RoleName
                & $roleAnswer $builtIn
            }
            'roledef-star' { & $roleAnswer (Get-DiskRoleList -Permission @(@{ actions = @('*'); dataActions = @() })) }
            'roledef-provider-star' { & $roleAnswer (Get-DiskRoleList -Permission @(@{ actions = @('Microsoft.Compute/disks/read', 'Microsoft.Compute/*'); dataActions = @() })) }
            'roledef-lock-write' { & $roleAnswer (Get-DiskRoleList -Permission @(@{ actions = @($customAction + 'Microsoft.Authorization/locks/write'); dataActions = @() })) }
            'roledef-lock-delete' { & $roleAnswer (Get-DiskRoleList -Permission @(@{ actions = @($customAction + 'Microsoft.Authorization/locks/delete'); dataActions = @() })) }
            'roledef-assignment-write' { & $roleAnswer (Get-DiskRoleList -Permission @(@{ actions = @($customAction + 'Microsoft.Authorization/roleAssignments/write'); dataActions = @() })) }
            'roledef-second-block' { & $roleAnswer (Get-DiskRoleList -Permission @(@{ actions = @($customAction); dataActions = @() }, @{ actions = @('Microsoft.Authorization/locks/write'); dataActions = @() })) }
            'roledef-data-star' { & $roleAnswer (Get-DiskRoleList -Permission @(@{ actions = @($customAction); dataActions = @('Microsoft.Storage/storageAccounts/blobServices/containers/blobs/*') })) }
            'roledef-star-and-garbage' { & $roleAnswer (Get-DiskRoleList -Permission @(@{ actions = @($customAction + '*' + 'disks/read'); dataActions = @() })) }
            'roledef-no-actions' { & $roleAnswer (Get-DiskRoleList -Permission @(@{ actions = @(); dataActions = @() })) }
            'roledef-no-permissions' { & $roleAnswer (Get-DiskRoleList -Permission @()) }
            'roledef-action-number' { & $roleAnswer (Get-DiskRoleList -Permission @(@{ actions = @($customAction + 5); dataActions = @() })) }
            'roledef-action-format' { & $roleAnswer (Get-DiskRoleList -Permission @(@{ actions = @($customAction + 'disks/read'); dataActions = @() })) }
            'roledef-id-other-subscription' { & $roleAnswer (Get-DiskRoleList -Id "/subscriptions/00000000-0000-0000-0000-000000000002/providers/Microsoft.Authorization/roleDefinitions/$($script:RoleGuid)") }
            'roledef-id-management-group' { & $roleAnswer (Get-DiskRoleList -Id "/providers/Microsoft.Management/managementGroups/mg-forge/providers/Microsoft.Authorization/roleDefinitions/$($script:RoleGuid)") }
            'roledef-data-number' { & $roleAnswer (Get-DiskRoleList -Permission @(@{ actions = @($customAction); dataActions = @(5) })) }
            'roledef-block-text' { & $roleAnswer (Get-DiskRoleList -Permission @('a text')) }
            'group-404' { Add-DiskRoute -World $World -Entry @{ Method = 'GET'; Pattern = [regex]::Escape($World.TwinId) + '/providers/Microsoft\.Resources/tags/default$'; Fail = $notFound } }
            'net-disabled' { Add-DiskRoute -World $World -Entry @{ Method = 'GET'; Pattern = $vaultRoute; Body = (& $vaultWith @{ publicNetworkAccess = 'Disabled' }) } }
            'net-pending' {
                $connection = @(@{ properties = @{ privateLinkServiceConnectionState = @{ status = 'Pending' } } })
                Add-DiskRoute -World $World -Entry @{ Method = 'GET'; Pattern = $vaultRoute; Body = (& $vaultWith @{ publicNetworkAccess = 'Disabled'; privateEndpointConnections = $connection }) }
            }
            'net-approved' {
                $connection = @(@{ properties = @{ privateLinkServiceConnectionState = @{ status = 'Approved' } } })
                Add-DiskRoute -World $World -Entry @{ Method = 'GET'; Pattern = $vaultRoute; Body = (& $vaultWith @{ publicNetworkAccess = 'Disabled'; privateEndpointConnections = $connection }) }
            }
            'net-unknown' { Add-DiskRoute -World $World -Entry @{ Method = 'GET'; Pattern = $vaultRoute; Body = (& $vaultWith @{ publicNetworkAccess = 'SecuredByPerimeter' }) } }
            default { throw "no such case: $Case" }
        }
    }

    # One way in which a call fails after the pre-flight passed.
    function Set-DiskFailure {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'It changes a fake in memory.')]
        param([Parameter(Mandatory)][pscustomobject]$World, [Parameter(Mandatory)][string]$Case)

        $validate = [regex]::Escape($script:InstanceId) + '/validateRestore$'
        $restore = [regex]::Escape($script:InstanceId) + '/restore$'
        $jobOne = [regex]::Escape("$($script:VaultId)/jobs/job-0001") + '$'
        $refuse = {
            param($Pattern, $Status, $Code)
            Add-DiskRoute -World $World -Entry @{ Method = 'POST'; Pattern = $Pattern; Fail = @{ Status = $Status; Code = $Code } }
        }
        switch ($Case) {
            'validate-403' { $World.Options['propagationBudgetSeconds'] = 1; & $refuse $validate 403 'AuthorizationFailed' }
            'validate-400' { & $refuse $validate 400 'BadRequest' }
            'validate-404' { & $refuse $validate 404 'ResourceGroupNotFound' }
            'validate-429' { & $refuse $validate 429 'TooManyRequests' }
            'restore-403' { & $refuse $restore 403 'AuthorizationFailed' }
            'restore-409' { & $refuse $restore 409 'Conflict' }
            'restore-429' { & $refuse $restore 429 'TooManyRequests' }
            'restore-500' { & $refuse $restore 500 'InternalServerError' }
            'no-job' { $World.Store.Jobs = @() }
            'no-job-tagged' {
                $World.Store.Jobs = @()
                $World.Template['tags'] = @{ drillId = 'dr-20261105-0a1b2c3d' }
            }
            'old-job' {
                $old = Read-DiskFixture -Name 'job-restore-completed.json'
                $old['properties']['startTime'] = '2020-01-01T00:00:05Z'
                $old['properties']['endTime'] = '2020-01-01T00:12:10Z'
                $World.Store.Jobs = @($old)
                $World.Store.JobDetail['job-0001'] = $old
            }
            'two-jobs' {
                $second = Read-DiskFixture -Name 'job-restore-completed.json'
                $second['name'] = 'job-0002'
                $second['id'] = $second['id'].Replace('job-0001', 'job-0002')
                $World.Store.Jobs = @($World.Store.Jobs[0], $second)
                $World.Store.JobDetail['job-0002'] = $second
            }
            'job-failed' {
                $job = Read-DiskFixture -Name 'job-restore-failed.json'
                $World.Store.Jobs = @($job)
                $World.Store.JobDetail['job-0001'] = $job
                $World.Store.CreateDisk = $false
            }
            'job-cancelled' {
                $job = Read-DiskFixture -Name 'job-restore-failed.json'
                $job['properties']['status'] = 'Cancelled'
                $job['properties']['errorDetails'] = @()
                $World.Store.Jobs = @($job)
                $World.Store.JobDetail['job-0001'] = $job
                $World.Store.CreateDisk = $false
            }
            'job-timeout' {
                Mock Wait-AzureBackupJob -MockWith {
                    [pscustomobject]@{ id = 'job-0001'; name = 'job-0001'; operation = 'Restore'; status = 'InProgress'; startTime = [datetime]::new(2099, 1, 1, 0, 0, 5, [System.DateTimeKind]::Utc); endTime = $null; errorCode = $null; timedOut = $true }
                }
            }
            'disk-missing' { $World.Store.CreateDisk = $false }
            'tag-403' { Add-DiskRoute -World $World -Entry @{ Method = 'PATCH'; Pattern = [regex]::Escape($World.TargetId) + '$'; Fail = @{ Status = 403; Code = 'AuthorizationFailed' } } }
            'deadline-poll' {
                $context = $World.Context
                $inProgress = Read-DiskFixture -Name 'job-restore-in-progress.json'
                $World.Store.Jobs = @($inProgress)
                $reply = { $context.DeadlineUtc = [datetime]::UtcNow.AddSeconds(-1); $inProgress }.GetNewClosure()
                Add-DiskRoute -World $World -Entry @{ Method = 'GET'; Pattern = $jobOne; Reply = $reply }
            }
            # the call ends with no job, as in 'no-job', and the disk that the service made is one that the call may not take for its own
            'no-job-old-disk' {
                $World.Store.Jobs = @()
                $World.Template['properties']['timeCreated'] = '2020-01-01T00:00:00Z'
            }
            'no-job-no-time' {
                $World.Store.Jobs = @()
                [void]$World.Template['properties'].Remove('timeCreated')
            }
            'no-job-held-disk' {
                $World.Store.Jobs = @()
                $World.Template['managedBy'] = "/subscriptions/$($script:Sub)/resourceGroups/$($script:TwinGroupName)/providers/Microsoft.Compute/virtualMachines/vm-1"
            }
            'no-job-other-run' {
                $World.Store.Jobs = @()
                $World.Template['tags'] = @{ drillId = 'dr-20261105-ffffffff' }
            }
            default { throw "no such failure: $Case" }
        }
    }

    # The tag write of the restored disk fails once with 500 and then works: the refusal is taken out of the fake by the first read of the disk that follows it.
    function Set-DiskTagFailsOnce {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'It changes a fake in memory.')]
        param([Parameter(Mandatory)][pscustomobject]$World)

        $refusal = New-AzRestRoute -Entry @{ Method = 'PATCH'; Pattern = [regex]::Escape($World.TargetId) + '$'; Fail = @{ Status = 500; Code = 'InternalServerError' } }
        $routes = $World.State.Routes
        $routes.Insert(0, $refusal)
        $World.Store.OnDiskRead = { if ($refusal.Hits -ge 1) { [void]$routes.Remove($refusal) } }.GetNewClosure()
    }
}

AfterAll {
    Restore-TestExitCodeState -State $script:ExitCodeBefore
    Exit-NoAzureGuard -Saved $script:NoAzure
    Remove-TestModuleSince -Before $script:ModuleNamesBefore -RepoRoot $script:RepoRoot
}

Describe 'azure-backup-disk.ps1: a complete restore' {

    BeforeAll {
        $script:World = New-DiskWorld
        $script:Before = [datetime]::UtcNow
        $script:Run = Invoke-DiskProvider -World $script:World
        $script:After = [datetime]::UtcNow
        $script:Result = $script:Run.Output[0]
        $script:Target = $script:World.TargetId
        $script:Calls = @($script:World.State.Calls)
        $script:Writes = Get-DiskWrite -World $script:World
        $script:Restore = Get-DiskCall -World $script:World -Method 'POST' -Like '*/restore'
        $script:Validate = Get-DiskCall -World $script:World -Method 'POST' -Like '*/validateRestore'
        $script:Patch = Get-DiskCall -World $script:World -Method 'PATCH'
    }

    It 'answers exactly one object and raises nothing' {
        $script:Run.Error | Should -BeNullOrEmpty
        $script:Run.Output.Count | Should -Be 1
    }

    It 'sends no call that the fake does not answer' {
        $script:World.State.Violations.Count | Should -Be 0 -Because ($script:World.State.Violations -join '; ')
    }

    It 'names itself: azure-backup-disk, native, with a version' {
        $script:Result.provider.id | Should -BeExactly 'azure-backup-disk'
        $script:Result.provider.kind | Should -BeExactly 'native'
        $script:Result.provider.version | Should -Match '^[0-9]+\.[0-9]+\.[0-9]+$'
    }

    It 'has exactly the members of a complete restore-provider-result result: no failure, no findings, no resolution' {
        @($script:Result.PSObject.Properties.Name) | Should -Be @('provider', 'recoveryPoint', 'requestedAt', 'jobStartedAt', 'jobCompletedAt', 'dataReadyAt', 'restoredRefs', 'cleanupRefs', 'preflight', 'cost')
    }

    It 'reports a pre-flight whose nine checks all pass' {
        @($script:Result.preflight.checks | ForEach-Object { $_.id }) | Should -Be @('customer-config', 'retention', 'vault-identity', 'region', 'target-group', 'key-access', 'role', 'private-endpoint', 'private-dns')
        @($script:Result.preflight.checks | Where-Object { $_.state -cne 'pass' }).Count | Should -Be 0
    }

    It 'reads before it writes: every call before the first write is a GET, and the first write is the role assignment' {
        $first = $script:Writes[0]
        $first.Method | Should -BeExactly 'PUT'
        $first.Path | Should -BeLike "$($script:World.TwinId)/providers/Microsoft.Authorization/roleAssignments/*"
        @($script:Calls | Where-Object { $_.Index -lt $first.Index -and $_.Method -cne 'GET' }).Count | Should -Be 0
    }

    It 'sends exactly five writes: the assignment, the validation, the restore, the tag of the disk and the revoke, in that order' {
        $shown = foreach ($write in $script:Writes) {
            $tail = $write.Path -replace '^.*/providers/', ''
            $tail = $tail -replace '/[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$', '/<guid>'
            "$($write.Method) $tail"
        }
        @($shown) | Should -Be @(
            'PUT Microsoft.Authorization/roleAssignments/<guid>'
            'POST Microsoft.DataProtection/backupVaults/bv-disk-01/backupInstances/bi-disk-01/validateRestore'
            'POST Microsoft.DataProtection/backupVaults/bv-disk-01/backupInstances/bi-disk-01/restore'
            'PATCH Microsoft.Compute/disks/rst-0000-dr202611050a1b2c3d'
            'DELETE Microsoft.Authorization/roleAssignments/<guid>'
        )
    }

    It 'sends no write toward the source disk, the vault or the instance except the two POSTs, and no DELETE of a disk' {
        @($script:Calls | Where-Object { $_.Path -like '*/rg-source/*' -and $_.Method -cne 'GET' }).Count | Should -Be 0
        @($script:Calls | Where-Object { $_.Path -like '*/backupVaults/*' -and $_.Method -cne 'GET' -and $_.Path -notmatch '/(validateRestore|restore)$' }).Count | Should -Be 0
        $script:World.Store.DiskDeleted | Should -Be 0
    }

    It 'reads the role definition by its name, through a filter, and grants it to the system identity of the vault on the twin group' {
        $read = @($script:Calls | Where-Object { $_.Path -like '*/providers/Microsoft.Authorization/roleDefinitions' })
        $read.Count | Should -Be 1
        $read[0].UriParameter['$filter'] | Should -BeExactly "roleName eq '$($script:RoleName)'"
        $read[0].UriParameter['$filter'] | Should -Not -BeLike "*$($script:BuiltInRoleName)*"
        $put = $script:Writes[0]
        $put.Path | Should -BeLike "$($script:World.TwinId)/providers/Microsoft.Authorization/roleAssignments/*"
        $properties = $put.Body['properties']
        $properties['principalId'] | Should -BeExactly $script:Principal
        $properties['principalType'] | Should -BeExactly 'ServicePrincipal'
        $properties['roleDefinitionId'] | Should -BeExactly "/subscriptions/$($script:Sub)/providers/Microsoft.Authorization/roleDefinitions/$($script:RoleGuid)"
        $properties['description'] | Should -BeExactly "drillId=$($script:World.Context.RunId)"
    }

    It 'validates the restore before it requests it: one validation and then one restore, and the role works for both' {
        $script:Validate.Count | Should -Be 1
        $script:Restore.Count | Should -Be 1
        $script:Validate[0].Index | Should -BeLessThan $script:Restore[0].Index
        $script:World.Store.AssignmentsAtValidate | Should -Be 1
        $script:World.Store.AssignmentsAtRestore | Should -Be 1
    }

    It 'sends the restore body inside the validation unchanged' {
        $script:Validate[0].Body['objectType'] | Should -BeExactly 'ValidateRestoreRequestObject'
        (ConvertTo-Json -InputObject $script:Validate[0].Body['restoreRequestObject'] -Depth 10 -Compress) | Should -BeExactly (ConvertTo-Json -InputObject $script:Restore[0].Body -Depth 10 -Compress)
    }

    It 'asks for a restore of the operational store to a NEW disk in the twin group: FailIfExists, the point by its name, the region of the twin' {
        $body = $script:Restore[0].Body
        $body['objectType'] | Should -BeExactly 'AzureBackupRecoveryPointBasedRestoreRequest'
        $body['sourceDataStoreType'] | Should -BeExactly 'OperationalStore'
        $body['recoveryPointId'] | Should -BeExactly 'rp-0001'
        $info = $body['restoreTargetInfo']
        $info['recoveryOption'] | Should -BeExactly 'FailIfExists'
        $info['restoreLocation'] | Should -BeExactly 'westus'
        $info['datasourceInfo']['resourceID'] | Should -BeExactly $script:Target
        $info['datasourceInfo']['resourceName'] | Should -BeExactly 'rst-0000-dr202611050a1b2c3d'
        $info['datasourceInfo']['resourceType'] | Should -BeExactly 'Microsoft.Compute/disks'
        $script:Target | Should -BeLike "$($script:World.TwinId)/providers/Microsoft.Compute/disks/*"
    }

    It 'records the ref of the disk BEFORE the restore request, in the cleanup list of the context' {
        @($script:World.Store.RefsAtRestore) | Should -Contain "disk|$($script:Target)"
        $script:World.Store.RefsAtRestore.Count | Should -Be 2 -Because 'the assignment ref and the disk ref'
    }

    It 'finds the job by listing the jobs of the vault once and polls only that job' {
        @($script:Calls | Where-Object { $_.Method -ceq 'GET' -and $_.Path -like '*/backupVaults/bv-disk-01/jobs' }).Count | Should -Be 1
        $reads = @($script:Calls | Where-Object { $_.Method -ceq 'GET' -and $_.Path -like '*/backupVaults/bv-disk-01/jobs/*' })
        $reads.Count | Should -BeGreaterOrEqual 1
        @($reads | ForEach-Object { $_.Path } | Select-Object -Unique) | Should -Be @("$($script:VaultId)/jobs/job-0001")
    }

    It 'tags the disk after the job ended, by one PATCH of the disk itself with the whole map of the run tag' {
        $script:Patch.Count | Should -Be 1
        $script:Patch[0].Path | Should -BeExactly $script:Target
        $tags = $script:Patch[0].Body['tags']
        $tags['drillId'] | Should -BeExactly 'dr-20261105-0a1b2c3d'
        $tags['forge-drill-id'] | Should -BeExactly 'dr-20261105-0a1b2c3d'
        $tags['forge-ttl-minutes'] | Should -BeExactly '480'
        $expires = ([datetime]$tags['forge-expires-utc']).ToUniversalTime()
        $expires | Should -BeGreaterOrEqual $script:Before.AddMinutes(480).AddSeconds(-2)
        $expires | Should -BeLessOrEqual $script:After.AddMinutes(480).AddSeconds(2)
        $tags.ContainsKey('forge-role') | Should -BeFalse
        $lastJobRead = @($script:Calls | Where-Object { $_.Method -ceq 'GET' -and $_.Path -like '*/jobs/*' })[-1]
        $lastJobRead.Index | Should -BeLessThan $script:Patch[0].Index
    }

    It 'revokes the role after the tag, and nothing of the assignment is left' {
        $script:World.Store.Revoked.Count | Should -Be 1
        $script:World.Store.Assignments.Count | Should -Be 0
        $script:World.Store.AssignmentPuts.Count | Should -Be 1
        $script:World.Store.Revoked[0] | Should -BeExactly $script:World.Store.AssignmentPuts[0]
        $delete = $script:Writes[-1]
        $delete.Method | Should -BeExactly 'DELETE'
        $delete.Index | Should -BeGreaterThan $script:Patch[0].Index
    }

    It 'reports the point it restored from, as the contract names it' {
        $script:Result.recoveryPoint.id | Should -BeExactly $script:PointId
        $script:Result.recoveryPoint.tier | Should -BeExactly 'snapshot'
        $script:Result.recoveryPoint.tierNative | Should -BeExactly 'OperationalStore'
        $script:Result.recoveryPoint.source | Should -BeExactly 'azure-backup'
        $script:Result.recoveryPoint.createdAt | Should -Match '^2026-11-09T20:00:00(\.0+)?Z$'
    }

    It 'reports the four timings: the request from the clock just before it, the others from the job' {
        $requested = [datetimeoffset]::Parse($script:Result.requestedAt, [cultureinfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::AssumeUniversal).UtcDateTime
        $requested | Should -BeGreaterOrEqual $script:Before.AddSeconds(-1)
        $requested | Should -BeLessOrEqual $script:After.AddSeconds(1)
        $script:Result.jobStartedAt | Should -BeExactly '2099-01-01T00:00:05.000Z'
        $script:Result.jobCompletedAt | Should -BeExactly '2099-01-01T00:12:10.000Z'
        $script:Result.dataReadyAt | Should -BeExactly '2099-01-01T00:12:10.000Z'
    }

    It 'hands the disk over in restoredRefs, with the point and the vault that it came from' {
        @($script:Result.restoredRefs).Count | Should -Be 1
        $ref = $script:Result.restoredRefs[0]
        @($ref.PSObject.Properties.Name) | Should -Be @('kind', 'shape', 'resourceId', 'restorePointId', 'sourceVaultId')
        $ref.kind | Should -BeExactly 'disk'
        $ref.shape | Should -BeExactly 'vm-disk'
        $ref.resourceId | Should -BeExactly $script:Target
        $ref.restorePointId | Should -BeExactly $script:PointId
        $ref.sourceVaultId | Should -BeExactly $script:VaultId
    }

    It 'hands the disk over in cleanupRefs and leaves exactly that ref in the context (the assignment ref is gone with the revoke)' {
        @($script:Result.cleanupRefs).Count | Should -Be 1
        $script:Result.cleanupRefs[0].kind | Should -BeExactly 'disk'
        $script:Result.cleanupRefs[0].resourceId | Should -BeExactly $script:Target
        $script:Result.cleanupRefs[0].createdByRunId | Should -BeExactly 'dr-20261105-0a1b2c3d'
        $refs = @($script:World.Context.Restore.CleanupRefs)
        $refs.Count | Should -Be 1
        $refs[0].kind | Should -BeExactly 'disk'
        $refs[0].resourceId | Should -BeExactly $script:Target
    }

    It 'sends the api-version of the family of each call, read from AzureBackupRest and never written in the provider' {
        $dataProtection = Get-AzureBackupApiVersion -Family DataProtection
        $disk = Get-AzureBackupApiVersion -Family Disk
        $script:Restore[0].ApiVersion | Should -BeExactly $dataProtection
        $script:Validate[0].ApiVersion | Should -BeExactly $dataProtection
        $script:Patch[0].ApiVersion | Should -BeExactly $disk
        @($script:Calls | Where-Object { $_.Path -like '*/backupVaults/bv-disk-01' }).ForEach({ $_.ApiVersion }) | Should -Contain $dataProtection
    }

    It 'validates against the restore-provider-result contract and converts to a the stage-result contract stage result with complete coverage and no warning' {
        $converted = ConvertTo-DiskStageResult -Result $script:Result
        $converted.Check.Valid | Should -BeTrue -Because ($converted.Check.Errors -join '; ')
        @($converted.Check.Warnings).Count | Should -Be 0 -Because ($converted.Check.Warnings -join '; ')
        $converted.Stage.coverage.state | Should -BeExactly 'complete'
        $names = @($converted.Stage.measurements | ForEach-Object { $_.name })
        $names | Should -Contain 'restore.requested'
        $names | Should -Contain 'restore.job.duration'
        $names | Should -Contain 'restore.recoverypoint.age'
        @($converted.Stage.measurements | Where-Object { $_.name -ceq 'restore.job.duration' })[0].value | Should -Be 725
    }
}

Describe 'azure-backup-disk.ps1: the options and the pre-flight' {

    It 'answers one object that holds the nine checks and nothing else, in the order of the list, and sends only reads' {
        $world = New-DiskWorld
        $run = Invoke-DiskProvider -World $world -Preflight
        $run.Error | Should -BeNullOrEmpty
        $run.Output.Count | Should -Be 1
        @($run.Output[0].PSObject.Properties.Name) | Should -Be @('checks')
        @($run.Output[0].checks | ForEach-Object { $_.id }) | Should -Be @('customer-config', 'retention', 'vault-identity', 'region', 'target-group', 'key-access', 'role', 'private-endpoint', 'private-dns')
        foreach ($check in $run.Output[0].checks) {
            @($check.PSObject.Properties.Name) | Should -Be @('id', 'state', 'reason')
            $check.state | Should -BeExactly 'pass'
            $check.reason | Should -BeNullOrEmpty
        }
        (Get-DiskWrite -World $world).Count | Should -Be 0
        $world.State.Violations.Count | Should -Be 0 -Because ($world.State.Violations -join '; ')
    }

    It 'reads the permissions of the operator at the vault, at the source disk and at the twin group, once each' {
        $world = New-DiskWorld
        [void](Invoke-DiskProvider -World $world -Preflight)
        $reads = @($world.State.Calls | Where-Object { $_.Path -like '*/providers/Microsoft.Authorization/permissions' } | ForEach-Object { $_.Path -replace '/providers/Microsoft.Authorization/permissions$', '' })
        $reads | Should -Be @($script:VaultId, $script:SourceDiskId, $world.TwinId)
        @($world.State.Calls | Where-Object { $_.Path -like '*/providers/Microsoft.Authorization/permissions' } | ForEach-Object { $_.ApiVersion } | Select-Object -Unique) | Should -Be @('2022-04-01')
    }

    It 'reports <Name> (<Case>) and no other check' -ForEach $script:PreflightCase {

        if ($Case -in @('roledef-builtin', 'roledef-builtin-copy')) { if (Skip-WhenNoRecording -Path $script:VmFixtureDir) { return } }
        $world = New-DiskWorld
        Set-DiskCase -World $world -Case $Case
        $run = Invoke-DiskProvider -World $world -Preflight
        $run.Error | Should -BeNullOrEmpty -Because "$($run.Error)"
        $run.Output.Count | Should -Be 1
        $unavailable = @($run.Output[0].checks | Where-Object { $_.state -ceq 'unavailable' })
        @($unavailable | ForEach-Object { $_.id } | Sort-Object) | Should -Be @($Expect.Keys | Sort-Object)
        foreach ($check in $unavailable) { $check.reason | Should -BeExactly $Expect[$check.id] }
        (Get-DiskWrite -World $world).Count | Should -Be 0
        $world.State.Violations.Count | Should -Be 0 -Because ($world.State.Violations -join '; ')
    }

    It 'creates nothing and sends no request for a vault or a point that is refused with the word of its rule, in a real call as in the pre-flight: <Case>' -ForEach @(
        @{ Case = 'vault-id-absent'; Word = 'vault-id-missing' }
        @{ Case = 'vault-id-empty'; Word = 'vault-id-missing' }
        @{ Case = 'point-empty-text'; Word = 'recovery-point-not-of-vault' }
        @{ Case = 'point-empty-text-context'; Word = 'recovery-point-not-of-vault' }
    ) {
        $world = New-DiskWorld
        Set-DiskCase -World $world -Case $Case
        $run = Invoke-DiskProvider -World $world
        $run.Error | Should -BeNullOrEmpty -Because "$($run.Error)"
        $run.Output.Count | Should -Be 1
        $unavailable = @($run.Output[0].preflight.checks | Where-Object { $_.state -ceq 'unavailable' })
        @($unavailable | ForEach-Object { $_.id }) | Should -Be @('customer-config')
        $unavailable[0].reason | Should -BeExactly $Word
        $run.Output[0].PSObject.Properties.Name | Should -Not -Contain 'failure'
        (Get-DiskWrite -World $world).Count | Should -Be 0
        @($world.Context.Restore.CleanupRefs).Count | Should -Be 0
    }

    It 'protects the group of the vault: a twin group that is the group of the vault fails the target-group check' {
        $world = New-DiskWorld -TwinRg 'rg-bkp-vault'
        $run = Invoke-DiskProvider -World $world -Preflight
        $unavailable = @($run.Output[0].checks | Where-Object { $_.state -ceq 'unavailable' })
        @($unavailable | ForEach-Object { $_.id }) | Should -Be @('target-group')
        $unavailable[0].reason | Should -BeExactly 'protected-group'
    }

    It 'takes the recovery point of the context when the options name none, and reads no point (the options come first when both name one: AzureBackupDisk.Wiring.Tests.ps1)' {
        $world = New-DiskWorld
        [void]$world.Options.Remove('recoveryPoint')
        $world.Context.Restore.RecoveryPoint = [pscustomobject]@{ id = $script:PointId; createdAt = '2026-11-09T20:00:00.0000000Z'; tier = 'snapshot'; tierNative = 'OperationalStore'; consistency = 'unknown'; source = 'azure-backup' }
        $run = Invoke-DiskProvider -World $world -Preflight
        @($run.Output[0].checks | Where-Object { $_.state -cne 'pass' }).Count | Should -Be 0
        @($world.State.Calls | Where-Object { $_.Path -like '*/recoveryPoints/*' }).Count | Should -Be 0
    }

    It 'takes the options with literal keys and a name for the target disk that the caller gives' {
        $world = New-DiskWorld -TargetName 'disk-restored-01'
        $world.Options['targetDiskName'] = 'disk-restored-01'
        $world.Options['timeoutMinutes'] = 90
        $world.Options['propagationBudgetSeconds'] = 60
        $run = Invoke-DiskProvider -World $world
        $run.Error | Should -BeNullOrEmpty -Because "$($run.Error)"
        $run.Output[0].restoredRefs[0].resourceId | Should -BeExactly "$($world.TwinId)/providers/Microsoft.Compute/disks/disk-restored-01"
        $restore = Get-DiskCall -World $world -Method 'POST' -Like '*/restore'
        $restore[0].Body['restoreTargetInfo']['datasourceInfo']['resourceName'] | Should -BeExactly 'disk-restored-01'
        $world.Store.Disk['tags']['drillId'] | Should -BeExactly 'dr-20261105-0a1b2c3d'
    }

    It 'turns an unavailable pre-flight in a call into a result with no failure, no timing, no point and no ref, and sends no write' {
        $world = New-DiskWorld
        Set-DiskCase -World $world -Case 'vault-no-identity'
        $run = Invoke-DiskProvider -World $world
        $run.Error | Should -BeNullOrEmpty
        $result = $run.Output[0]
        $result.PSObject.Properties['failure'] | Should -BeNullOrEmpty
        $result.recoveryPoint | Should -BeNullOrEmpty
        foreach ($name in 'requestedAt', 'jobStartedAt', 'jobCompletedAt', 'dataReadyAt') { $result.$name | Should -BeNullOrEmpty }
        @($result.restoredRefs).Count | Should -Be 0
        @($result.cleanupRefs).Count | Should -Be 0
        @($world.Context.Restore.CleanupRefs).Count | Should -Be 0
        (Get-DiskWrite -World $world).Count | Should -Be 0
        $converted = ConvertTo-DiskStageResult -Result $result
        $converted.Check.Valid | Should -BeTrue -Because ($converted.Check.Errors -join '; ')
        $converted.Stage.coverage.state | Should -BeExactly 'unavailable'
        $converted.Stage.coverage.reason | Should -BeExactly 'vault-identity'
    }
}

Describe 'azure-backup-disk.ps1: a call that does not complete' {

    BeforeAll {
        # Nothing here waits for real: the retry loop of the provider, the poll of the job and the wait for the role each sleep through Start-Sleep.
        Mock Start-Sleep {}
        Mock Start-Sleep -ModuleName AzureBackupRest {}
        Mock Start-Sleep -ModuleName RestoreRole {}
    }

    It 'ends with the failure <Reason> for <Name> (<Case>), keeps the proof rules of the cleanup and leaves no role behind' -ForEach $script:FailureCase {
        $world = New-DiskWorld
        Set-DiskFailure -World $world -Case $Case
        $run = Invoke-DiskProvider -World $world
        $run.Error | Should -BeNullOrEmpty -Because "$($run.Error)"
        $run.Output.Count | Should -Be 1
        $result = $run.Output[0]
        @($result.failure.PSObject.Properties.Name) | Should -Be @('reason', 'detail')
        $result.failure.reason | Should -BeExactly $Reason
        $result.failure.detail | Should -BeLike "*$Detail*"
        $result.failure.detail.Length | Should -BeLessOrEqual 200
        $result.failure.detail | Should -Not -BeLike '*synthetic failure text*' -Because 'the message of a job is never copied'
        (Get-DiskCall -World $world -Method 'POST' -Like '*/restore').Count | Should -Be $Restores
        $world.Store.Revoked.Count | Should -Be 1 -Because 'the role is revoked in finally, whatever happened'
        $world.Store.Assignments.Count | Should -Be 0
        $world.Store.DiskDeleted | Should -Be $Deleted -Because 'a disk that the call made and could not tag is attributed to the run and removed in finally; a disk that does not exist, or that nothing proves, is never deleted'
        $world.Store.Patches.Count | Should -Be $Deleted -Because 'the only write of a tag in a call that did not complete is the attribution of the disk that the call removes'
        $world.State.Violations.Count | Should -Be 0 -Because ($world.State.Violations -join '; ')
        if ($Request) {
            $result.recoveryPoint.id | Should -BeExactly $script:PointId
            $result.requestedAt | Should -Not -BeNullOrEmpty
        }
        else {
            $result.recoveryPoint | Should -BeNullOrEmpty
            $result.requestedAt | Should -BeNullOrEmpty
        }
        if ($Started) { $result.jobStartedAt | Should -BeExactly '2099-01-01T00:00:05.000Z' } else { $result.jobStartedAt | Should -BeNullOrEmpty }
        if ($Completed) { $result.jobCompletedAt | Should -BeExactly '2099-01-01T00:12:10.000Z' } else { $result.jobCompletedAt | Should -BeNullOrEmpty }
        $result.dataReadyAt | Should -BeNullOrEmpty
        @($result.restoredRefs).Count | Should -Be 0
        @($result.cleanupRefs).Count | Should -Be $Refs
        @($world.Context.Restore.CleanupRefs).Count | Should -Be $Refs
        $converted = ConvertTo-DiskStageResult -Result $result
        $converted.Check.Valid | Should -BeTrue -Because ($converted.Check.Errors -join '; ')
        @($converted.Check.Warnings).Count | Should -Be 0 -Because ($converted.Check.Warnings -join '; ')
        $converted.Stage.coverage.state | Should -BeExactly 'unavailable'
        $converted.Stage.coverage.reason | Should -BeExactly $Reason
    }

    It 'sends no restore request when the validation is refused, and sends the validation again only while the role is not yet there' {
        $world = New-DiskWorld
        Set-DiskFailure -World $world -Case 'validate-403'
        [void](Invoke-DiskProvider -World $world)
        (Get-DiskCall -World $world -Method 'POST' -Like '*/restore').Count | Should -Be 0
        (Get-DiskCall -World $world -Method 'POST' -Like '*/validateRestore').Count | Should -BeGreaterOrEqual 2
        $world.Store.AssignmentPuts.Count | Should -Be 1
        $world.Store.Revoked.Count | Should -Be 1
    }

    It 'removes in its finally block a disk that it made and that carries the tag of the run (a tag that a policy of the group gives), and says why it failed' {
        $world = New-DiskWorld
        Set-DiskFailure -World $world -Case 'no-job-tagged'
        $run = Invoke-DiskProvider -World $world
        $run.Error | Should -BeNullOrEmpty -Because "$($run.Error)"
        $run.Output[0].failure.reason | Should -BeExactly 'timeout'
        $world.Store.DiskDeleted | Should -Be 1
        $world.Store.Patches.Count | Should -Be 0 -Because 'a disk that already carries the tag of the run is proven by it and needs no write'
        $world.Store.Disk | Should -BeNullOrEmpty
        (Get-DiskCall -World $world -Method 'DELETE' -Like "*/disks/*").Count | Should -Be 1
        $world.Store.Revoked.Count | Should -Be 1
    }

    It 'lets a throttle of the Backup door through as it is (<Case>), revokes the role and leaves the disk it never made alone' -ForEach @(
        @{ Case = 'validate-429'; Restores = 0; Refs = 0 }
        @{ Case = 'restore-429'; Restores = 1; Refs = 1 }
    ) {
        Mock Start-Sleep -ModuleName AzureBackupRest -MockWith { throw 'the throttle of the restore request must never be waited out' }
        $world = New-DiskWorld
        Set-DiskFailure -World $world -Case $Case
        $run = Invoke-DiskProvider -World $world
        $run.Output.Count | Should -Be 0
        $run.Error.FullyQualifiedErrorId | Should -BeExactly 'AzureBackupThrottled'
        (Get-DiskCall -World $world -Method 'POST' -Like '*/restore').Count | Should -Be $Restores
        $world.Store.Revoked.Count | Should -Be 1
        $world.Store.Assignments.Count | Should -Be 0
        $world.Store.DiskDeleted | Should -Be 0
        @($world.Context.Restore.CleanupRefs).Count | Should -Be $Refs
    }

    It 'waits for the job no longer than timeoutMinutes: <Minutes> minutes at most' -ForEach @(
        @{ Minutes = 90; Option = 90 }
        @{ Minutes = 360; Option = $null }
    ) {
        $world = New-DiskWorld
        if ($null -ne $Option) { $world.Options['timeoutMinutes'] = $Option }
        Set-DiskFailure -World $world -Case 'job-timeout'
        [void](Invoke-DiskProvider -World $world)
        Should -Invoke Wait-AzureBackupJob -Times 1 -Exactly -ParameterFilter { $TimeoutMinutes -gt ($Minutes - 5) -and $TimeoutMinutes -le $Minutes }
    }

    It 'waits for the job no longer than the deadline of the context when that comes first' {
        $world = New-DiskWorld
        $world.Context.DeadlineUtc = [datetime]::UtcNow.AddMinutes(10)
        Set-DiskFailure -World $world -Case 'job-timeout'
        [void](Invoke-DiskProvider -World $world)
        Should -Invoke Wait-AzureBackupJob -Times 1 -Exactly -ParameterFilter { $TimeoutMinutes -gt 5 -and $TimeoutMinutes -le 10 }
    }

    It 'turns a deadline that has already passed into a timeout result before any call, and the result is valid' {
        $world = New-DiskWorld
        $world.Context.DeadlineUtc = [datetime]::UtcNow.AddMinutes(-1)
        $run = Invoke-DiskProvider -World $world
        $run.Error | Should -BeNullOrEmpty -Because "$($run.Error)"
        $result = $run.Output[0]
        $result.failure.reason | Should -BeExactly 'timeout'
        $world.State.Calls.Count | Should -Be 0
        @($result.preflight.checks).Count | Should -Be 0
        $converted = ConvertTo-DiskStageResult -Result $result
        $converted.Check.Valid | Should -BeTrue -Because ($converted.Check.Errors -join '; ')
        $converted.Stage.coverage.reason | Should -BeExactly 'timeout'
    }

    It 'ignores a restore job of another backup instance and takes its own' {
        $world = New-DiskWorld
        $world.Store.Jobs = @($world.Store.JobDetail['job-0099'], $world.Store.JobDetail['job-0001'])
        $run = Invoke-DiskProvider -World $world
        $run.Error | Should -BeNullOrEmpty -Because "$($run.Error)"
        $run.Output[0].PSObject.Properties['failure'] | Should -BeNullOrEmpty
        $run.Output[0].jobCompletedAt | Should -BeExactly '2099-01-01T00:12:10.000Z'
        @((Get-DiskCall -World $world -Method 'GET' -Like '*/jobs/job-0099').Count) | Should -BeGreaterOrEqual 1
    }

    It 'polls a job that is still running until it completes, with the back-off of Wait-AzureBackupJob' {
        $world = New-DiskWorld
        $running = Read-DiskFixture -Name 'job-restore-in-progress.json'
        $world.Store.Jobs = @($running)
        Add-DiskRoute -World $world -Entry @{ Method = 'GET'; Pattern = [regex]::Escape("$($script:VaultId)/jobs/job-0001") + '$'; Sequence = @($running, $running, $world.Store.JobDetail['job-0001']) }
        $run = Invoke-DiskProvider -World $world
        $run.Error | Should -BeNullOrEmpty -Because "$($run.Error)"
        $run.Output[0].PSObject.Properties['failure'] | Should -BeNullOrEmpty
        (Get-DiskCall -World $world -Method 'GET' -Like '*/jobs/job-0001').Count | Should -Be 3
        Should -Invoke Start-Sleep -ModuleName AzureBackupRest -Times 1
        $world.Store.Patches.Count | Should -Be 1
    }

    It 'reports a job that completed with warnings as a medium finding of the category recovery and still tags and hands over the disk' {
        $world = New-DiskWorld
        $job = Read-DiskFixture -Name 'job-restore-completed-with-warnings.json'
        $world.Store.Jobs = @($job)
        $world.Store.JobDetail['job-0001'] = $job
        $run = Invoke-DiskProvider -World $world
        $run.Error | Should -BeNullOrEmpty -Because "$($run.Error)"
        $result = $run.Output[0]
        $result.PSObject.Properties['failure'] | Should -BeNullOrEmpty
        @($result.findings).Count | Should -Be 1
        $finding = $result.findings[0]
        $finding.id | Should -BeExactly 'restore-completed-with-warnings'
        $finding.severity | Should -BeExactly 'medium'
        $finding.category | Should -BeExactly 'recovery'
        $finding.title | Should -BeLike '*job-0001*CompletedWithWarnings*'
        $finding.resourceRef | Should -BeExactly $world.TargetId
        @($result.restoredRefs).Count | Should -Be 1
        $world.Store.Patches.Count | Should -Be 1
        $converted = ConvertTo-DiskStageResult -Result $result
        $converted.Check.Valid | Should -BeTrue -Because ($converted.Check.Errors -join '; ')
        $converted.Stage.coverage.state | Should -BeExactly 'complete'
        @($converted.Stage.findings).Count | Should -Be 1
    }
}

Describe 'azure-backup-disk.ps1: a disk that the Backup service made and that the call did not tag' {

    BeforeAll {
        Mock Start-Sleep {}
        Mock Start-Sleep -ModuleName AzureBackupRest {}
        Mock Start-Sleep -ModuleName RestoreRole {}
    }

    It 'tags the disk with the whole map of the run and removes it through the executor when the tag write fails once, and the call still ends with its own failure' {
        $world = New-DiskWorld
        Set-DiskTagFailsOnce -World $world
        $run = Invoke-DiskProvider -World $world
        $run.Error | Should -BeNullOrEmpty -Because "$($run.Error)"
        $result = $run.Output[0]
        $result.failure.reason | Should -BeExactly 'engine-error'
        $result.failure.detail | Should -BeLike '*could not be tagged (status 500)*'
        $world.Store.Patches.Count | Should -Be 1
        $reference = Get-ForgeRunTag -RunId $world.Context.RunId -TtlMinutes ([int]$world.Context.Extension.TtlMinutes)
        $tags = $world.Store.Patches[0]['tags']
        @($tags.Keys | Sort-Object) | Should -Be @($reference.Keys | Sort-Object)
        $tags['drillId'] | Should -BeExactly $world.Context.RunId
        @($world.State.Calls | Where-Object { $_.Path -like '*/disks/*' -and $_.Method -cne 'GET' } | ForEach-Object { $_.Method }) | Should -Be @('PATCH', 'PATCH', 'DELETE') -Because 'the refused tag write, the attribution, and then the removal'
        $world.Store.DiskDeleted | Should -Be 1
        $world.Store.Disk | Should -BeNullOrEmpty
        $world.Store.Revoked.Count | Should -Be 1
        @($result.cleanupRefs).Count | Should -Be 1
        $world.State.Violations.Count | Should -Be 0 -Because ($world.State.Violations -join '; ')
    }

    It 'does the same when the answer of the restore request is lost after the service made the disk (the request fails with 500 and the disk is there)' {
        $world = New-DiskWorld
        $world.Store.OnValidate = { & $world.Store.MakeDisk }.GetNewClosure()
        Set-DiskFailure -World $world -Case 'restore-500'
        $run = Invoke-DiskProvider -World $world
        $run.Error | Should -BeNullOrEmpty -Because "$($run.Error)"
        $run.Output[0].failure.detail | Should -BeLike '*status 500*'
        $world.Store.Patches.Count | Should -Be 1
        $world.Store.Patches[0]['tags']['drillId'] | Should -BeExactly $world.Context.RunId
        $world.Store.DiskDeleted | Should -Be 1
        $world.Store.Disk | Should -BeNullOrEmpty
        $world.Store.Revoked.Count | Should -Be 1
    }

    It 'attempts the removal and keeps the ref in cleanupRefs when the delete of the disk is refused after the tag write failed once' {
        $world = New-DiskWorld
        Set-DiskTagFailsOnce -World $world
        Add-DiskRoute -World $world -Entry @{ Method = 'DELETE'; Pattern = [regex]::Escape($world.TargetId) + '$'; Fail = @{ Status = 403; Code = 'AuthorizationFailed' } }
        $run = Invoke-DiskProvider -World $world
        $run.Error | Should -BeNullOrEmpty -Because "$($run.Error)"
        $result = $run.Output[0]
        $result.failure.reason | Should -BeExactly 'engine-error'
        (Get-DiskCall -World $world -Method 'DELETE' -Like '*/disks/*').Count | Should -Be 1 -Because 'the removal is attempted, and refused'
        $world.Store.DiskDeleted | Should -Be 0
        $world.Store.Disk | Should -Not -BeNullOrEmpty
        $world.Store.Disk['tags']['drillId'] | Should -BeExactly $world.Context.RunId
        @($result.cleanupRefs).Count | Should -Be 1
        $result.cleanupRefs[0].resourceId | Should -BeExactly $world.TargetId
        $world.Store.Revoked.Count | Should -Be 1
    }

    It 'writes nothing to a disk and removes none when <Name>, and hands the ref over' -ForEach @(
        @{ Name = 'the disk is older than the request'; Case = 'no-job-old-disk' }
        @{ Name = 'the disk carries no time of creation'; Case = 'no-job-no-time' }
        @{ Name = 'a machine holds the disk'; Case = 'no-job-held-disk' }
        @{ Name = 'the disk is the tagged disk of another run'; Case = 'no-job-other-run' }
    ) {
        $world = New-DiskWorld
        Set-DiskFailure -World $world -Case $Case
        $run = Invoke-DiskProvider -World $world
        $run.Error | Should -BeNullOrEmpty -Because "$($run.Error)"
        $run.Output[0].failure.reason | Should -BeExactly 'timeout'
        (Get-DiskCall -World $world -Method 'PATCH').Count | Should -Be 0
        (Get-DiskCall -World $world -Method 'DELETE' -Like '*/disks/*').Count | Should -Be 0
        $world.Store.DiskDeleted | Should -Be 0
        @($run.Output[0].cleanupRefs).Count | Should -Be 1
        $world.Store.Revoked.Count | Should -Be 1
    }

    It 'never touches a disk when the service refused the request with <Status>, even when a disk of that name is there' -ForEach @(
        @{ Status = 403; Case = 'restore-403' }
        @{ Status = 409; Case = 'restore-409' }
    ) {
        $world = New-DiskWorld
        $world.Store.OnValidate = { & $world.Store.MakeDisk }.GetNewClosure()
        Set-DiskFailure -World $world -Case $Case
        $run = Invoke-DiskProvider -World $world
        $run.Error | Should -BeNullOrEmpty -Because "$($run.Error)"
        $run.Output[0].failure.detail | Should -BeLike "*status $Status*"
        (Get-DiskCall -World $world -Method 'PATCH').Count | Should -Be 0
        (Get-DiskCall -World $world -Method 'DELETE' -Like '*/disks/*').Count | Should -Be 0
        $world.Store.Disk | Should -Not -BeNullOrEmpty -Because 'a disk that the call did not make is not the call''s to remove'
    }

    It 'reads no disk but the one that it chose: a disk of another name is never read, tagged or removed' {
        $world = New-DiskWorld
        Set-DiskFailure -World $world -Case 'disk-missing'
        $run = Invoke-DiskProvider -World $world
        $run.Error | Should -BeNullOrEmpty -Because "$($run.Error)"
        @($world.State.Calls | Where-Object { $_.Path -like "$($world.TwinId)/providers/Microsoft.Compute/disks/*" -and $_.Path -notlike "$($world.TargetId)*" }).Count | Should -Be 0
        (Get-DiskCall -World $world -Method 'PATCH').Count | Should -Be 0
        $world.Store.DiskDeleted | Should -Be 0
        $world.State.Violations.Count | Should -Be 0 -Because ($world.State.Violations -join '; ')
    }
}

Describe 'azure-backup-disk.ps1: a throttle after the restore request was sent' {

    BeforeAll {
        Mock Start-Sleep {}
        Mock Start-Sleep -ModuleName RestoreRole {}

        # The Backup door answers 429 to the first read that matches, and the wait that the provider makes takes the refusal out of the fake: the sleep of the module is what ends it.
        function Set-DiskThrottleOnce {
            [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'It changes a fake in memory.')]
            param([Parameter(Mandatory)][pscustomobject]$World, [Parameter(Mandatory)][string]$Pattern, [switch]$AfterFirstJobRead)

            $route = New-AzRestRoute -Entry @{ Method = 'GET'; Pattern = $Pattern; Fail = @{ Status = 429; Code = 'TooManyRequests' } }
            $global:DiskThrottle = @{ Routes = $World.State.Routes; Route = $route }
            if ($AfterFirstJobRead) {
                $World.Store.OnJobRead = { if (-not $global:DiskThrottle.Routes.Contains($global:DiskThrottle.Route) -and $global:DiskThrottle.Route.Hits -eq 0) { $global:DiskThrottle.Routes.Insert(0, $global:DiskThrottle.Route) } }
            }
            else { $World.State.Routes.Insert(0, $route) }
            Mock Start-Sleep -ModuleName AzureBackupRest -MockWith { [void]$global:DiskThrottle.Routes.Remove($global:DiskThrottle.Route) }
        }
    }

    AfterEach {
        Remove-Variable -Name DiskThrottle -Scope Global -ErrorAction SilentlyContinue
    }

    It 'waits out a throttle of <Read> and sends the restore request once' -ForEach @(
        @{ Read = 'the list of the jobs'; Late = $false; Suffix = '/jobs$' }
        @{ Read = 'the read of the candidate job'; Late = $false; Suffix = '/jobs/job-0001$' }
        @{ Read = 'the poll of the job'; Late = $true; Suffix = '/jobs/job-0001$' }
    ) {
        $world = New-DiskWorld
        Set-DiskThrottleOnce -World $world -Pattern ([regex]::Escape($script:VaultId) + $Suffix) -AfterFirstJobRead:$Late
        $run = Invoke-DiskProvider -World $world
        $run.Error | Should -BeNullOrEmpty -Because "$($run.Error)"
        $run.Output[0].PSObject.Properties['failure'] | Should -BeNullOrEmpty
        $world.Store.RestoreCount | Should -Be 1
        (Get-DiskCall -World $world -Method 'POST' -Like '*/restore').Count | Should -Be 1
        $world.Store.Patches.Count | Should -Be 1
        $world.Store.DiskDeleted | Should -Be 0
        Should -Invoke Start-Sleep -ModuleName AzureBackupRest -Times 1 -Exactly
    }

    It 'ends as the failure timeout, and never with the typed throttle, when the reads are throttled until the deadline, and removes the disk that the service made' {
        $world = New-DiskWorld
        $context = $world.Context
        # the deadline of the context is near when the restore is validated, so that the request is sent and the list of the jobs is throttled until the deadline passes
        $world.Store.OnValidate = { $context.DeadlineUtc = [datetime]::UtcNow.AddSeconds(3) }.GetNewClosure()
        Add-DiskRoute -World $world -Entry @{ Method = 'GET'; Pattern = [regex]::Escape($script:VaultId) + '/jobs$'; Fail = @{ Status = 429; Code = 'TooManyRequests' } }
        Mock Start-Sleep -ModuleName AzureBackupRest {}
        $run = Invoke-DiskProvider -World $world
        $run.Error | Should -BeNullOrEmpty -Because "$($run.Error)"
        $run.Output[0].failure.reason | Should -BeExactly 'timeout'
        $world.Store.RestoreCount | Should -Be 1
        $world.Store.DiskDeleted | Should -Be 1
        $world.Store.Revoked.Count | Should -Be 1
    }
}

Describe 'azure-backup-disk.ps1: a second call of the same run' {

    It 'adopts the disk of the run: nothing is validated, requested, granted or written a second time' {
        $world = New-DiskWorld
        $first = Invoke-DiskProvider -World $world
        $first.Error | Should -BeNullOrEmpty -Because "$($first.Error)"
        $writes = (Get-DiskWrite -World $world).Count
        $second = Invoke-DiskProvider -World $world
        $second.Error | Should -BeNullOrEmpty -Because "$($second.Error)"
        (Get-DiskWrite -World $world).Count | Should -Be $writes
        $world.Store.RestoreCount | Should -Be 1
        $world.Store.ValidateCount | Should -Be 1
        $world.Store.AssignmentPuts.Count | Should -Be 1
        $world.Store.Patches.Count | Should -Be 1
        $result = $second.Output[0]
        $result.PSObject.Properties['failure'] | Should -BeNullOrEmpty
        $result.recoveryPoint.id | Should -BeExactly $script:PointId
        foreach ($name in 'requestedAt', 'jobStartedAt', 'jobCompletedAt', 'dataReadyAt') { $result.$name | Should -BeNullOrEmpty -Because 'a call that requested nothing has no time to report' }
        @($result.restoredRefs).Count | Should -Be 1
        $result.restoredRefs[0].resourceId | Should -BeExactly $world.TargetId
        @($result.cleanupRefs).Count | Should -Be 1
        @($world.Context.Restore.CleanupRefs).Count | Should -Be 2 -Because 'each call records the ref of the disk it hands over; the cleanup of the driver skips a ref that is gone'
        $converted = ConvertTo-DiskStageResult -Result $result
        $converted.Check.Valid | Should -BeTrue -Because ($converted.Check.Errors -join '; ')
        $converted.Stage.coverage.state | Should -BeExactly 'complete'
    }

    It 'adopts a disk of the run that a process left before it (a fresh context): no write at all' {
        $world = New-DiskWorld -DiskThere
        $world.Store.Disk['tags'] = @{ drillId = 'dr-20261105-0a1b2c3d'; 'forge-ttl-minutes' = '480' }
        $run = Invoke-DiskProvider -World $world
        $run.Error | Should -BeNullOrEmpty -Because "$($run.Error)"
        (Get-DiskWrite -World $world).Count | Should -Be 0
        $run.Output[0].PSObject.Properties['failure'] | Should -BeNullOrEmpty
        @($run.Output[0].restoredRefs).Count | Should -Be 1
        @($world.Context.Restore.CleanupRefs).Count | Should -Be 1
    }

    It 'fails closed on a disk of that name that is not a disk of this run (<Name>): no request, no role, no ref, nothing deleted' -ForEach @(
        @{ Name = 'a disk with no tag'; Tags = $null; ManagedBy = $null }
        @{ Name = 'a disk of another run'; Tags = @{ drillId = 'dr-20261105-ffffffff' }; ManagedBy = $null }
        @{ Name = 'a disk of this run in another letter case'; Tags = @{ drillId = 'DR-20261105-0A1B2C3D' }; ManagedBy = $null }
        @{ Name = 'a disk of this run that a machine holds'; Tags = @{ drillId = 'dr-20261105-0a1b2c3d' }; ManagedBy = '/subscriptions/00000000-0000-0000-0000-000000000003/resourceGroups/rg-forge-dt-test/providers/Microsoft.Compute/virtualMachines/vm-1' }
    ) {
        $world = New-DiskWorld -DiskThere
        if ($null -ne $Tags) { $world.Store.Disk['tags'] = $Tags }
        if ($null -ne $ManagedBy) { $world.Store.Disk['managedBy'] = $ManagedBy }
        $run = Invoke-DiskProvider -World $world
        $run.Error | Should -BeNullOrEmpty -Because "$($run.Error)"
        $result = $run.Output[0]
        $result.failure.reason | Should -BeExactly 'customer-config'
        $result.failure.detail | Should -BeLike '*not a disk of this run*'
        (Get-DiskWrite -World $world).Count | Should -Be 0
        @($result.cleanupRefs).Count | Should -Be 0
        @($world.Context.Restore.CleanupRefs).Count | Should -Be 0
        $world.Store.DiskDeleted | Should -Be 0
    }

    It 'sends no DELETE of a disk in either branch of a second call: it adopts the disk of the first call, or it refuses a disk that is not the one of the run' {
        $world = New-DiskWorld
        $first = Invoke-DiskProvider -World $world
        $first.Error | Should -BeNullOrEmpty -Because "$($first.Error)"
        $second = Invoke-DiskProvider -World $world
        $second.Error | Should -BeNullOrEmpty -Because "$($second.Error)"
        $second.Output[0].PSObject.Properties['failure'] | Should -BeNullOrEmpty
        (Get-DiskCall -World $world -Method 'DELETE' -Like '*/disks/*').Count | Should -Be 0
        $world.Store.Disk['tags']['drillId'] | Should -BeExactly $world.Context.RunId

        $refused = New-DiskWorld -DiskThere
        $refusal = Invoke-DiskProvider -World $refused
        $refusal.Output[0].failure.reason | Should -BeExactly 'customer-config'
        (Get-DiskCall -World $refused -Method 'DELETE' -Like '*/disks/*').Count | Should -Be 0
        $refused.Store.Disk | Should -Not -BeNullOrEmpty
    }

    It 'removes nothing that the first call made when a read of the second call fails' {
        $world = New-DiskWorld
        $first = Invoke-DiskProvider -World $world
        $first.Error | Should -BeNullOrEmpty -Because "$($first.Error)"
        $world.State.Routes.Insert(0, (New-AzRestRoute -Entry @{ Method = 'GET'; Pattern = [regex]::Escape($world.TargetId) + '$'; Fail = @{ Status = 500; Code = 'InternalServerError' } }))
        $second = Invoke-DiskProvider -World $world
        $second.Error | Should -Not -BeNullOrEmpty
        (Get-DiskCall -World $world -Method 'DELETE' -Like '*/disks/*').Count | Should -Be 0
        $world.Store.DiskDeleted | Should -Be 0
        $world.Store.Disk['tags']['drillId'] | Should -BeExactly $world.Context.RunId
    }
}

Describe 'azure-backup-disk.ps1: through Invoke-RestoreProvider' {

    BeforeAll {
        function Invoke-Executor {
            param([Parameter(Mandatory)][pscustomobject]$World)
            $World.Context.Manifest = [pscustomobject]@{ spec = [pscustomobject]@{ restore = [pscustomobject]@{ options = $World.Options } } }
            $plan = [pscustomobject]@{ chosen = 'azure-backup-disk'; chosenKind = 'native'; skipped = @(); warnings = @() }
            Push-Location $TestDrive
            try {
                $result = Invoke-RestoreProvider -Plan $plan -Context $World.Context -ProviderRoot $script:RestoreRoot
                [pscustomobject]@{ Result = $result; Error = $null }
            }
            catch { [pscustomobject]@{ Result = $null; Error = $_ } }
            finally { Pop-Location }
        }
    }

    It 'runs the pre-flight first and the provider once: a complete restore that validates and converts' {
        $world = New-DiskWorld
        $executed = Invoke-Executor -World $world
        $executed.Error | Should -BeNullOrEmpty -Because "$($executed.Error)"
        $executed.Result.provider.id | Should -BeExactly 'azure-backup-disk'
        $executed.Result.resolution.chosen | Should -BeExactly 'azure-backup-disk'
        (Get-DiskCall -World $world -Method 'POST' -Like '*/restore').Count | Should -Be 1
        (Get-DiskCall -World $world -Method 'GET' -Like '*/backupVaults/bv-disk-01').Count | Should -Be 2 -Because 'one read of the vault for the pre-flight and one for the call'
        @($executed.Result.restoredRefs).Count | Should -Be 1
        $converted = ConvertTo-DiskStageResult -Result $executed.Result
        $converted.Check.Valid | Should -BeTrue -Because ($converted.Check.Errors -join '; ')
        $converted.Stage.coverage.state | Should -BeExactly 'complete'
    }

    It 'raises RestoreProviderError for a failure of the provider, with the reason and the refs that could not be removed' {
        $world = New-DiskWorld
        Set-DiskFailure -World $world -Case 'validate-400'
        $executed = Invoke-Executor -World $world
        $executed.Error.FullyQualifiedErrorId | Should -BeExactly 'RestoreProviderError'
        $executed.Error.Exception.Result.failure.reason | Should -BeExactly 'engine-error'
        @($executed.Error.Exception.Result.cleanupRefs).Count | Should -Be 0
        $world.Store.Revoked.Count | Should -Be 1
        (Get-DiskCall -World $world -Method 'POST' -Like '*/restore').Count | Should -Be 0
    }

    It 'returns the result of an unavailable pre-flight without running the provider: no write at all' {
        $world = New-DiskWorld
        Set-DiskCase -World $world -Case 'vault-no-identity'
        $executed = Invoke-Executor -World $world
        $executed.Error | Should -BeNullOrEmpty -Because "$($executed.Error)"
        @($executed.Result.preflight.checks | Where-Object { $_.state -ceq 'unavailable' } | ForEach-Object { $_.id }) | Should -Be @('vault-identity')
        $executed.Result.recoveryPoint | Should -BeNullOrEmpty
        (Get-DiskWrite -World $world).Count | Should -Be 0
        (Get-DiskCall -World $world -Method 'GET' -Like '*/backupVaults/bv-disk-01').Count | Should -Be 1
    }
}

Describe 'azure-backup-disk.ps1: the role of the vault identity' {

    It 'refuses <Name> (<Case>) in a call: nothing is granted, written or recorded, the helper is not asked, and the result says unavailable(role) with <Reason>' -ForEach $script:RoleCase {

        if ($Case -in @('roledef-builtin', 'roledef-builtin-copy')) { if (Skip-WhenNoRecording -Path $script:VmFixtureDir) { return } }
        Mock Resolve-RestoreRoleDefinition -ModuleName RestoreRole -MockWith { [pscustomobject]@{ Id = $RoleDefinition['Id']; Actions = [string[]]@($RoleDefinition['Actions']) } }
        $world = New-DiskWorld
        Set-DiskCase -World $world -Case $Case
        $run = Invoke-DiskProvider -World $world
        $run.Error | Should -BeNullOrEmpty -Because "$($run.Error)"
        $run.Output.Count | Should -Be 1
        $result = $run.Output[0]
        $result.PSObject.Properties['failure'] | Should -BeNullOrEmpty
        @($result.preflight.checks | Where-Object { $_.state -ceq 'unavailable' } | ForEach-Object { $_.id }) | Should -Be @('role')
        @($result.preflight.checks | Where-Object { $_.id -ceq 'role' })[0].reason | Should -BeExactly $Reason
        Should -Invoke Resolve-RestoreRoleDefinition -ModuleName RestoreRole -Times 0 -Exactly
        (Get-DiskWrite -World $world).Count | Should -Be 0 -Because 'the role is not assigned and the restore is neither validated nor requested'
        @($world.Context.Restore.CleanupRefs).Count | Should -Be 0
        $result.recoveryPoint | Should -BeNullOrEmpty
        $converted = ConvertTo-DiskStageResult -Result $result
        $converted.Check.Valid | Should -BeTrue -Because ($converted.Check.Errors -join '; ')
        $converted.Stage.coverage.state | Should -BeExactly 'unavailable'
        $converted.Stage.coverage.reason | Should -BeExactly 'role'
        $world.State.Violations.Count | Should -Be 0 -Because ($world.State.Violations -join '; ')
    }

    It 'hands the helper the id and every action of the definition it read, from every block of permissions, in order: none dropped, none added, none merged' {
        Mock Resolve-RestoreRoleDefinition -ModuleName RestoreRole -MockWith { [pscustomobject]@{ Id = $RoleDefinition['Id']; Actions = [string[]]@($RoleDefinition['Actions']) } }
        $world = New-DiskWorld
        $first = @('Microsoft.Resources/subscriptions/resourceGroups/read', 'Microsoft.Compute/disks/write', 'Microsoft.Compute/disks/read', 'Microsoft.Authorization/locks/read')
        $second = @('Microsoft.Compute/disks/beginGetAccess/action', 'Microsoft.Compute/disks/endGetAccess/action', 'Microsoft.Authorization/roleAssignments/read', 'Microsoft.Compute/disks/read')
        Add-DiskRoute -World $world -Entry @{ Method = 'GET'; Pattern = '/providers/Microsoft\.Authorization/roleDefinitions$'; RequireParameter = '$filter'; Body = (Get-DiskRoleList -Permission @(@{ actions = $first; dataActions = @() }, @{ actions = $second; dataActions = @() })) }
        $run = Invoke-DiskProvider -World $world
        $run.Error | Should -BeNullOrEmpty -Because "$($run.Error)"
        $run.Output[0].PSObject.Properties['failure'] | Should -BeNullOrEmpty
        @($run.Output[0].restoredRefs).Count | Should -Be 1
        $expectedId = "/subscriptions/$($script:Sub)/providers/Microsoft.Authorization/roleDefinitions/$($script:RoleGuid)"
        $expectedList = (@($first) + @($second)) -join '|'
        # the filter is text, so that it does not depend on the scope that Pester runs it in
        $filter = [scriptblock]::Create("`$RoleDefinition -is [hashtable] -and `$RoleDefinition.Count -eq 2 -and `$RoleDefinition['Id'] -ceq '$expectedId' -and @(`$RoleDefinition['Actions']).Count -eq 8 -and (@(`$RoleDefinition['Actions']) -join '|') -ceq '$expectedList'")
        Should -Invoke Resolve-RestoreRoleDefinition -ModuleName RestoreRole -Times 1 -Exactly -ParameterFilter $filter
        $writes = Get-DiskWrite -World $world
        $writes[0].Body['properties']['roleDefinitionId'] | Should -BeExactly $expectedId
    }

    It 'judges <Name> as the real Invoke-WithRestoreRole does (the list is <Verdict> by the helper) and says role-definition-privileged or role-definition-invalid for a list that the helper refuses' -ForEach $script:RoleParity {

        if ($Source -like 'builtin-*') { if (Skip-WhenNoRecording -Path $script:VmFixtureDir) { return } }
        $list = @(Get-DiskParityList -Source $Source -Extra $Extra)
        $roleId = "/subscriptions/$($script:Sub)/providers/Microsoft.Authorization/roleDefinitions/$($script:RoleGuid)"

        # the provider, on a world whose role definition holds that list in one block; its pre-flight sends reads only
        $world = New-DiskWorld
        Add-DiskRoute -World $world -Entry @{ Method = 'GET'; Pattern = '/providers/Microsoft\.Authorization/roleDefinitions$'; RequireParameter = '$filter'; Body = (Get-DiskRoleList -Permission @(@{ actions = $list; dataActions = @() })) }
        $run = Invoke-DiskProvider -World $world -Preflight
        $run.Error | Should -BeNullOrEmpty -Because "$($run.Error)"
        $check = @($run.Output[0].checks | Where-Object { $_.id -ceq 'role' })[0]
        if ($Verdict -ceq 'taken') { $check.state | Should -BeExactly 'pass' }
        else {
            $check.state | Should -BeExactly 'unavailable'
            $check.reason | Should -BeExactly $Reason
        }
        (Get-DiskWrite -World $world).Count | Should -Be 0

        # the real helper, with the same id and the same list, on a world of its own (the fake az of the last world answers)
        $helperWorld = New-DiskWorld
        $thrown = $null
        $grant = $null
        try { $grant = Invoke-WithRestoreRole -PrincipalId $script:Principal -Scope $helperWorld.TwinId -RoleDefinition @{ Id = $roleId; Actions = $list } -PropagationBudgetSeconds 5 -Probe { $true } -Context $helperWorld.Context -ScriptBlock { 'ran' } }
        catch { $thrown = $_ }
        if ($Verdict -ceq 'taken') {
            $thrown | Should -BeNullOrEmpty -Because "$thrown"
            $grant.State | Should -BeExactly 'completed'
            $helperWorld.Store.AssignmentPuts.Count | Should -Be 1
            $helperWorld.Store.Revoked.Count | Should -Be 1
        }
        else {
            $thrown | Should -Not -BeNullOrEmpty
            $thrown.FullyQualifiedErrorId | Should -BeExactly 'RestoreRoleInvalid'
            (Get-DiskWrite -World $helperWorld).Count | Should -Be 0 -Because 'the helper refuses before it sends anything'
        }
    }

    It 'has the real helper refuse the ids that the provider calls role-definition-invalid: a role of another subscription than the twin and a role of a management group' {
        $helperWorld = New-DiskWorld
        $custom = @(Get-DiskRoleFileAction -Source 'custom')
        foreach ($id in @("/subscriptions/00000000-0000-0000-0000-000000000002/providers/Microsoft.Authorization/roleDefinitions/$($script:RoleGuid)", "/providers/Microsoft.Management/managementGroups/mg-forge/providers/Microsoft.Authorization/roleDefinitions/$($script:RoleGuid)")) {
            $thrown = $null
            try { [void](Invoke-WithRestoreRole -PrincipalId $script:Principal -Scope $helperWorld.TwinId -RoleDefinition @{ Id = $id; Actions = $custom } -PropagationBudgetSeconds 5 -Probe { $true } -Context $helperWorld.Context -ScriptBlock { 'ran' }) }
            catch { $thrown = $_ }
            $thrown | Should -Not -BeNullOrEmpty -Because $id
            $thrown.FullyQualifiedErrorId | Should -BeExactly 'RestoreRoleInvalid'
        }
        (Get-DiskWrite -World $helperWorld).Count | Should -Be 0
    }

    It 'pins the actions of the custom role of the fixture to the concrete actions of the recorded built-in Disk Restore Operator: its star is the one thing left out' {
        $custom = @(Get-DiskRoleFileAction -Source 'custom')
        if (Skip-WhenNoRecording -Path $script:VmFixtureDir) { return }
        $builtIn = @(Get-DiskRoleFileAction -Source 'builtin-disk')
        @($builtIn | Where-Object { $_.Contains('*') }) | Should -Be @('Microsoft.Authorization/*/read')
        @($custom | Sort-Object) | Should -Be @($builtIn | Where-Object { -not $_.Contains('*') } | Sort-Object)
        @($custom | Where-Object { $_.Contains('*') -or ($_ -like 'Microsoft.Authorization/*' -and $_ -notlike '*/read') }).Count | Should -Be 0
        $custom.Count | Should -Be 5
    }
}

Describe 'azure-backup-disk.ps1: under -WhatIf' {

    It 'sends no write under a WhatIf preference of the session, because the reads that carry a query parameter fail first, and records no ref' {
        $world = New-DiskWorld
        $before = $global:WhatIfPreference
        try {
            $global:WhatIfPreference = $true
            $run = Invoke-DiskProvider -World $world
        }
        finally { $global:WhatIfPreference = $before }
        $run.Error | Should -Not -BeNullOrEmpty
        $run.Output.Count | Should -Be 0
        (Get-DiskWrite -World $world).Count | Should -Be 0
        @($world.Context.Restore.CleanupRefs).Count | Should -Be 0
    }

    It 'never asks for a role in a pre-flight' {
        Mock Invoke-WithRestoreRole {}
        $world = New-DiskWorld
        $run = Invoke-DiskProvider -World $world -Preflight
        $run.Error | Should -BeNullOrEmpty -Because "$($run.Error)"
        Should -Invoke Invoke-WithRestoreRole -Times 0 -Exactly
        (Get-DiskWrite -World $world).Count | Should -Be 0 -Because 'a role that was asked for would have been assigned with a PUT'
    }
}

Describe 'azure-backup-disk.ps1: the file' {

    BeforeAll {
        $script:Language = 'System.Management.Automation.Language'
        $script:Text = Get-Content -LiteralPath $script:ProviderPath -Raw
        $tokens = $null
        $errors = $null
        $script:Ast = [System.Management.Automation.Language.Parser]::ParseFile($script:ProviderPath, [ref]$tokens, [ref]$errors)
        $script:ParseErrors = @($errors)
        $script:Commands = @($script:Ast.FindAll({ param($node) $node -is [System.Management.Automation.Language.CommandAst] }, $true))
        $script:CommandNames = @($script:Commands | ForEach-Object { $_.GetCommandName() } | Where-Object { $null -ne $_ })
        $script:Strings = @($script:Ast.FindAll({ param($node) $node -is [System.Management.Automation.Language.StringConstantExpressionAst] }, $true) | ForEach-Object { $_.Value })
        $script:Registry = Get-Content -LiteralPath (Join-Path $script:RepoRoot 'src' 'manifests' 'catalog' 'stage-modules' 'canonical-registry.json') -Raw | ConvertFrom-Json

        # The value of a literal that the file assigns to a variable, read from the file itself and not from a copy: the array of the role requirement, the order of the checks.
        function Get-ProviderLiteral {
            param([Parameter(Mandatory)][string]$VariableName)
            $assignment = $script:Ast.Find({
                    param($node)
                    $node -is [System.Management.Automation.Language.AssignmentStatementAst] -and $node.Left -is [System.Management.Automation.Language.VariableExpressionAst] -and $node.Left.VariablePath.UserPath -ceq $VariableName
                }, $true)
            if ($null -eq $assignment) { throw "the file assigns no variable $VariableName" }
            $value = [scriptblock]::Create($assignment.Right.Extent.Text).Invoke()
            $value
        }

        function Get-OperationName {
            param([Parameter(Mandatory)][string[]]$File)
            $names = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
            foreach ($name in $File) {
                $text = Get-Content -LiteralPath (Join-Path $script:VmFixtureDir $name) -Raw
                foreach ($match in [regex]::Matches($text, '"name"\s*:\s*"(Microsoft\.[^"]+)"')) { [void]$names.Add($match.Groups[1].Value) }
            }
            , $names
        }
    }

    It 'parses without an error and declares the parameters Context, Options and Preflight, with no CmdletBinding and no ShouldProcess' {
        $script:ParseErrors.Count | Should -Be 0
        @($script:Ast.ParamBlock.Parameters | ForEach-Object { $_.Name.VariablePath.UserPath }) | Should -Be @('Context', 'Options', 'Preflight')
        @($script:Ast.ParamBlock.Attributes | ForEach-Object { $_.TypeName.FullName }) | Should -Be @('Diagnostics.CodeAnalysis.SuppressMessageAttribute') -Because 'no CmdletBinding: the provider is a plain script with three parameters'
        $script:Text | Should -Not -Match 'ShouldProcess'
    }

    It 'reaches Azure only through the doors of AzureBackupRest and the role helper: no az, no direct Invoke-ScanAzRest, no web cmdlet, no host output' {
        foreach ($name in 'az', 'Invoke-ScanAzRest', 'Invoke-RestMethod', 'Invoke-WebRequest', 'Invoke-Expression', 'Start-Process', 'Write-Host', 'Write-Output') { $script:CommandNames | Should -Not -Contain $name }
        $script:CommandNames | Should -Contain 'Invoke-AzureBackupRest'
        $script:CommandNames | Should -Contain 'Invoke-TwinResourceRest'
        $script:CommandNames | Should -Contain 'Invoke-WithRestoreRole'
    }

    It 'sends no DELETE and removes nothing itself: no string constant DELETE in any letter case, no Remove-* command, and the one removal is Invoke-RestoreCleanup in a finally block' {
        @($script:Strings | Where-Object { $_ -ieq 'DELETE' }).Count | Should -Be 0
        @($script:CommandNames | Where-Object { $_ -like 'Remove-*' }).Count | Should -Be 0
        $tries = @($script:Ast.FindAll({ param($node) $node -is [System.Management.Automation.Language.TryStatementAst] -and $null -ne $node.Finally }, $true))
        $withCleanup = @($tries | Where-Object { @($_.Finally.FindAll({ param($c) $c -is [System.Management.Automation.Language.CommandAst] -and $c.GetCommandName() -ceq 'Invoke-RestoreCleanup' }, $true)).Count -gt 0 })
        $withCleanup.Count | Should -Be 1
        @($script:CommandNames | Where-Object { $_ -ceq 'Invoke-RestoreCleanup' }).Count | Should -Be 1
    }

    It 'catches only the deadline (at the top), a refusal of a service (ScanAzRestFailed) and a list that the pager could not finish (AzureBackupListIncomplete), and never mentions a throttle' {
        $ids = @([regex]::Matches($script:Text, 'FullyQualifiedErrorId\s+-c(?:eq|ne)\s+''([A-Za-z]+)''') | ForEach-Object { $_.Groups[1].Value } | Sort-Object -Unique)
        $ids | Should -Be @('AzureBackupListIncomplete', 'ScanAzRestFailed', 'ScanDeadlineExceeded')
        $script:Text | Should -Not -Match 'AzureBackupThrottled'
    }

    It 'reads the options with literal keys and never hands $Options on' {
        $uses = @($script:Ast.FindAll({ param($node) $node -is [System.Management.Automation.Language.VariableExpressionAst] -and $node.VariablePath.UserPath -ceq 'Options' }, $true) | Where-Object { $_.Parent -isnot [System.Management.Automation.Language.ParameterAst] })
        $uses.Count | Should -BeGreaterThan 4
        foreach ($use in $uses) {
            $use.Parent | Should -BeOfType ([System.Management.Automation.Language.IndexExpressionAst])
            $use.Parent.Index | Should -BeOfType ([System.Management.Automation.Language.StringConstantExpressionAst])
        }
        @($uses | ForEach-Object { $_.Parent.Index.Value } | Sort-Object -Unique) | Should -Be @('index', 'propagationBudgetSeconds', 'recoveryPoint', 'sourceDiskId', 'targetDiskName', 'timeoutMinutes', 'vaultId')
    }

    It 'tags with the whole map of Get-ForgeRunTag called with -RunId and -TtlMinutes only: no -Now, no -Lab, no -Role, no forge-role key' {
        $calls = @($script:Commands | Where-Object { $_.GetCommandName() -ceq 'Get-ForgeRunTag' })
        $calls.Count | Should -Be 1
        @($calls[0].CommandElements | Where-Object { $_ -is [System.Management.Automation.Language.CommandParameterAst] } | ForEach-Object { $_.ParameterName }) | Should -Be @('RunId', 'TtlMinutes')
        $script:Strings | Should -Not -Contain 'forge-role'
    }

    It 'holds no api-version, no GUID and no subscription id as a string: every version comes from Get-AzureBackupApiVersion' {
        @($script:Strings | Where-Object { $_ -match '^[0-9]{4}-[0-9]{2}-[0-9]{2}(-preview)?$' }).Count | Should -Be 0
        @($script:Strings | Where-Object { $_ -match '[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}' }).Count | Should -Be 0
        $script:CommandNames | Should -Not -Contain 'Get-AzureBackupApiVersion' -Because 'the doors append the version of their family, so the provider never asks for one'
    }

    It 'imports exactly its six modules by path from the folder of the libraries, without -Force, and never RestoreProvider' {
        $imports = @($script:Commands | Where-Object { $_.GetCommandName() -ceq 'Import-Module' })
        $imports.Count | Should -Be 6
        $text = ($imports | ForEach-Object { $_.Extent.Text }) -join "`n"
        foreach ($name in 'ScanEngine.Common', 'ForgeRunTag', 'AzureBackupRest', 'AzureBackupRecoveryPoint', 'RestorePreflight', 'RestoreRole') { $text | Should -Match ([regex]::Escape("$name.psm1")) }
        $text | Should -Not -Match '-Force'
        $text | Should -Not -Match 'RestoreProvider'
    }

    It 'writes the words of the request once each: FailIfExists, OperationalStore and the name of the custom role; never Overwrite or Skip, and never the name of the built-in role' {
        @($script:Strings | Where-Object { $_ -ceq 'FailIfExists' }).Count | Should -Be 1
        @($script:Strings | Where-Object { $_ -ceq 'OperationalStore' }).Count | Should -Be 1
        @($script:Strings | Where-Object { $_ -ceq $script:RoleName }).Count | Should -Be 1
        @($script:Strings | Where-Object { $_ -ieq $script:BuiltInRoleName }).Count | Should -Be 0 -Because 'a built-in role that the helper refuses is never granted by Forge'
        @($script:Strings | Where-Object { $_ -match 'Overwrite|OverwriteIfExists|^Skip$' }).Count | Should -Be 0
    }

    It 'asks the permissions check for actions that exist: Data Protection and Compute ones are in the recorded catalogs of operations, the two Authorization ones are as documented' {
        $requirement = @(Get-ProviderLiteral -VariableName 'roleRequirement')
        @($requirement | ForEach-Object { $_.Kind }) | Should -Be @('vault', 'source', 'twin')
        if (Skip-WhenNoRecording -Path $script:VmFixtureDir) { return }
        $catalog = Get-OperationName -File @('operations-dataprotection.json', 'operations-compute.json')
        $all = @($requirement | ForEach-Object { $_.Action })
        $all.Count | Should -BeGreaterThan 8
        foreach ($action in $all) {
            if ($action -like 'Microsoft.Authorization/*') { $action | Should -BeIn @('Microsoft.Authorization/roleAssignments/write', 'Microsoft.Authorization/roleAssignments/delete') }
            else { $catalog.Contains($action) | Should -BeTrue -Because "$action is not an operation of the recorded catalogs" }
        }
    }

    It 'gives only reasons of the canonical registry: the ids of its checks, the words of a refusal and the reasons of its failures' {
        $registry = @($script:Registry.unavailableReasons)
        $order = @(Get-ProviderLiteral -VariableName 'checkOrder')
        $order.Count | Should -Be 9
        foreach ($id in $order) { $id | Should -BeIn $registry }
        $refusal = @(Get-ProviderLiteral -VariableName 'refusalReason')[0]
        foreach ($word in $refusal.Values) { $word | Should -BeIn $registry }
        $literal = @([regex]::Matches($script:Text, '(?:Get-DiskFailure -Reason|& \$partial) ''([a-z-]+)''') | ForEach-Object { $_.Groups[1].Value })
        $refusalFunction = $script:Ast.Find({ param($node) $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -ceq 'Get-DiskRefusalReason' }, $true)
        $literal += @($refusalFunction.FindAll({ param($node) $node -is [System.Management.Automation.Language.StringConstantExpressionAst] -and $node.Value -cmatch '^[a-z]+(-[a-z]+)*$' }, $true) | ForEach-Object { $_.Value })
        $literal = @($literal | Sort-Object -Unique)
        $literal | Should -Be @('customer-config', 'engine-error', 'timeout')
        foreach ($word in $literal + @('role')) { $word | Should -BeIn $registry }
    }
}
