#Requires -Version 7.4
#Requires -Modules Pester

# src/scripts/dr-pipeline/stage-modules/restore/azure-backup-files.ps1, the restore provider that restores an Azure Files recovery point of a Recovery Services
# vault into a NEW folder, named from the run id, of a NEW file share of a run-scoped storage account in the twin group. What it guards: the options are read with literal keys
# and a wrong one is a customer-config check that names it; the Files limits are enforced one bound at a time (at most 99 items, the 20th restore of the day is refused, item-level
# restore only from a snapshot-tier point, a vault-tier point only whole, a source account with shared-key access off is refused for a vault-tier point); -Preflight sends only
# reads; the call records the ref of the target account BEFORE it creates the account (in the region of the VAULT, with the whole run tag and the staging profile), creates a
# share, sends ONE restore request (AlternateLocation, the conflict option Skip and never Overwrite, a folder named from the run id), finds the job by listing, polls it without
# ever cancelling it, and hands the account over in cleanupRefs; a call that does not complete removes what it created in its finally block and says why in failure{reason,
# detail}; the result validates against the restore-provider-result contract and converts to a stage-module result. Both providers rest on documentation only (Learn, read 2026-11-09): every shape is synthetic, no
# test says that a Files restore was validated, and every answer is the fake az behind the real Invoke-ScanAzRest (tests/azure-backup-restore/_common.ps1). Nothing here reaches
# Azure and every test writes only under $TestDrive.

[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSAvoidGlobalVars', '', Justification = 'A Pester mock of a module runs in the scope of that module, where $script: is not the one of this file, so the throttle of the tests lives in one table in the global scope that AfterEach removes.')]
param()

BeforeDiscovery {
    # Case: the name of a change that Set-FilesCase makes to the world; Expect: the checks that are then unavailable, each with its reason, and no other.
    $script:PreflightCase = @(
        @{ Name = 'a source storage account id that is the id of a virtual machine'; Case = 'source-id-vm'; Expect = @{ 'customer-config' = 'source-account-id-invalid' } }
        @{ Name = 'a share name with an upper-case letter'; Case = 'share-upper'; Expect = @{ 'customer-config' = 'share-name-invalid' } }
        @{ Name = 'a share name with two dashes in a row'; Case = 'share-double-dash'; Expect = @{ 'customer-config' = 'share-name-invalid' } }
        @{ Name = 'a share name of two characters'; Case = 'share-short'; Expect = @{ 'customer-config' = 'share-name-invalid' } }
        @{ Name = 'items that are one text'; Case = 'items-text'; Expect = @{ 'customer-config' = 'items-invalid' } }
        @{ Name = 'an item with no type'; Case = 'items-no-type'; Expect = @{ 'customer-config' = 'items-invalid' } }
        @{ Name = 'an item of the type Folder'; Case = 'items-type-folder'; Expect = @{ 'customer-config' = 'items-invalid' } }
        @{ Name = 'an item with an empty path'; Case = 'items-empty-path'; Expect = @{ 'customer-config' = 'items-invalid' } }
        @{ Name = '100 items (the limit is 99)'; Case = 'items-100'; Expect = @{ 'customer-config' = 'items-too-many' } }
        @{ Name = 'a staging profile that is not closed or shared-key'; Case = 'profile-bad'; Expect = @{ 'customer-config' = 'staging-profile-invalid' } }
        @{ Name = 'timeoutMinutes 0'; Case = 'timeout-zero'; Expect = @{ 'customer-config' = 'timeout-minutes-invalid' } }
        @{ Name = 'timeoutMinutes as text'; Case = 'timeout-text'; Expect = @{ 'customer-config' = 'timeout-minutes-invalid' } }
        @{ Name = 'no recovery point in the options or the context and no vault named'; Case = 'point-none'; Expect = @{ 'customer-config' = 'vault-id-missing' } }
        @{ Name = 'no recovery point and a vault that is the id of a Backup vault, which is not a Recovery Services vault'; Case = 'vault-not-rs'; Expect = @{ 'customer-config' = 'vault-id-invalid' } }
        @{ Name = 'no recovery point and an empty text for the vault, which is an absent vault (Disk, VM and Blob say vault-id-missing for it too)'; Case = 'vault-empty-text'; Expect = @{ 'customer-config' = 'vault-id-missing' } }
        @{ Name = 'no recovery point and a vault that is white space only, which is not an absent vault but an id that is no vault'; Case = 'vault-blank'; Expect = @{ 'customer-config' = 'vault-id-invalid' } }
        @{ Name = 'no recovery point and a vault that is a number, which is not the id of a vault'; Case = 'vault-number'; Expect = @{ 'customer-config' = 'vault-id-invalid' } }
        @{ Name = 'a recovery point of the options and an empty text for the vault: the vault is absent, so the vault of the point is used and no check is refused'; Case = 'vault-empty-text-point'; Expect = @{} }
        @{ Name = 'a recovery point of the context and an empty text for the vault: the vault is absent, so the vault of the point is used and no check is refused'; Case = 'vault-empty-text-point-context'; Expect = @{} }
        @{ Name = 'a recovery point of the options and a vault that is white space only: it is not absent, so it is refused as an id that is no vault'; Case = 'vault-blank-point'; Expect = @{ 'customer-config' = 'vault-id-invalid' } }
        @{ Name = 'a recovery point that is the point of a managed disk'; Case = 'point-disk'; Expect = @{ 'customer-config' = 'recovery-point-invalid'; 'region' = 'vault-unknown'; 'role' = 'vault-unknown'; 'quota' = 'vault-unknown'; 'private-endpoint' = 'vault-unknown'; 'private-dns' = 'vault-unknown' } }
        @{ Name = 'an empty text for the id of the recovery point, and no point in the context'; Case = 'point-empty-text'; Expect = @{ 'customer-config' = 'recovery-point-not-of-vault'; 'region' = 'vault-unknown'; 'role' = 'vault-unknown'; 'quota' = 'vault-unknown'; 'private-endpoint' = 'vault-unknown'; 'private-dns' = 'vault-unknown' } }
        @{ Name = 'an empty text for the id of the recovery point and a valid point in the context, which the empty text does not fall through to'; Case = 'point-empty-text-context'; Expect = @{ 'customer-config' = 'recovery-point-not-of-vault'; 'region' = 'vault-unknown'; 'role' = 'vault-unknown'; 'quota' = 'vault-unknown'; 'private-endpoint' = 'vault-unknown'; 'private-dns' = 'vault-unknown' } }
        @{ Name = 'an id of the recovery point that is a number (it keeps recovery-point-invalid, the word of a text that is no point)'; Case = 'point-id-number'; Expect = @{ 'customer-config' = 'recovery-point-invalid'; 'region' = 'vault-unknown'; 'role' = 'vault-unknown'; 'quota' = 'vault-unknown'; 'private-endpoint' = 'vault-unknown'; 'private-dns' = 'vault-unknown' } }
        @{ Name = 'a blank id of the recovery point (white space only: Files keeps recovery-point-invalid)'; Case = 'point-blank'; Expect = @{ 'customer-config' = 'recovery-point-invalid'; 'region' = 'vault-unknown'; 'role' = 'vault-unknown'; 'quota' = 'vault-unknown'; 'private-endpoint' = 'vault-unknown'; 'private-dns' = 'vault-unknown' } }
        @{ Name = 'a vault that does not exist'; Case = 'vault-404'; Expect = @{ 'customer-config' = 'vault-not-found'; 'region' = 'vault-not-found'; 'role' = 'vault-not-found'; 'quota' = 'vault-not-found'; 'private-endpoint' = 'vault-not-found'; 'private-dns' = 'vault-not-found' } }
        @{ Name = 'a vault that names no location'; Case = 'vault-no-location'; Expect = @{ 'region' = 'vault-region-unknown' } }
        @{ Name = 'a backup item that does not exist'; Case = 'item-404'; Expect = @{ 'customer-config' = 'item-not-found' } }
        @{ Name = 'a backup item of another storage account'; Case = 'item-other-account'; Expect = @{ 'customer-config' = 'item-not-of-source-account' } }
        @{ Name = 'a backup item of another share'; Case = 'item-other-share'; Expect = @{ 'customer-config' = 'item-not-of-share' } }
        @{ Name = 'a recovery point that does not exist'; Case = 'point-404'; Expect = @{ 'retention' = 'recovery-point-not-restorable' } }
        @{ Name = 'a vault-tier point restored by item'; Case = 'vault-point-items'; Expect = @{ 'customer-config' = 'item-level-needs-snapshot-tier' } }
        @{ Name = 'a point of the tier unknown (IASnapshotRP) restored by item'; Case = 'ia-point-items'; Expect = @{ 'customer-config' = 'item-level-needs-snapshot-tier'; 'retention' = 'retention-no-usable-copy' } }
        @{ Name = 'a point of the tier unknown (IASnapshotRP) restored whole'; Case = 'ia-point-whole'; Expect = @{ 'retention' = 'tier-not-supported' } }
        @{ Name = 'a vault-tier point and a source account with shared-key access off'; Case = 'vault-point-no-shared-key'; Expect = @{ 'customer-config' = 'source-shared-key-off-for-vault-tier' } }
        @{ Name = 'a snapshot-tier point and a source account with shared-key access off'; Case = 'snapshot-point-no-shared-key'; Expect = @{} }
        @{ Name = 'a vault-tier point restored whole'; Case = 'vault-point-whole'; Expect = @{} }
        @{ Name = '99 items (the limit is 99)'; Case = 'items-99'; Expect = @{} }
        @{ Name = 'a source storage account that does not exist'; Case = 'source-404'; Expect = @{ 'customer-config' = 'source-account-not-found' } }
        @{ Name = 'no right to create a storage account in the twin group'; Case = 'perm-no-write'; Expect = @{ 'role' = 'action-not-granted' } }
        @{ Name = 'permissions that cannot be read'; Case = 'perm-403'; Expect = @{ 'role' = 'probe-unavailable' } }
        @{ Name = 'a twin group that does not exist'; Case = 'group-404'; Expect = @{ 'target-group' = 'group-not-found' } }
        @{ Name = '19 restores today in the vault (the limit is 20)'; Case = 'quota-19'; Expect = @{} }
        @{ Name = '20 restores today in the vault'; Case = 'quota-20'; Expect = @{ 'quota' = 'restores-per-day' } }
        @{ Name = '25 restores today in the vault'; Case = 'quota-25'; Expect = @{ 'quota' = 'restores-per-day' } }
        @{ Name = '20 restores of yesterday, which do not count'; Case = 'quota-yesterday'; Expect = @{} }
        @{ Name = '20 restores that started one minute before the start of the UTC day, which do not count (the day is the UTC day and not the last 24 hours)'; Case = 'quota-before-midnight'; Expect = @{} }
        @{ Name = '20 jobs of today that are not restores, which do not count'; Case = 'quota-not-restore'; Expect = @{} }
        @{ Name = 'a job list that cannot be read to its end'; Case = 'quota-incomplete'; Expect = @{ 'quota' = 'job-list-unreadable' } }
        @{ Name = 'a vault with public access disabled and no private endpoint'; Case = 'net-disabled'; Expect = @{ 'private-endpoint' = 'no-private-endpoint' } }
        @{ Name = 'a vault with public access disabled and a pending private endpoint'; Case = 'net-pending'; Expect = @{ 'private-endpoint' = 'private-endpoint-not-approved' } }
        @{ Name = 'a vault that says another word than Enabled or Disabled'; Case = 'net-unknown'; Expect = @{ 'private-endpoint' = 'check-error'; 'private-dns' = 'check-error' } }
    )

    # A call that ends with a failure result. Reason and Detail: failure.reason and a text that failure.detail holds; Restores: the restore requests that were sent; Request: whether
    # the service accepted the request (requestedAt and the point are then set); Started and Completed: whether the job gave its start and its end; Deleted: the target accounts that the
    # call removed in its finally block (a disk of the other provider is never proven by a missing tag, but an account is created with the tag of the run, so it is proven and removed).
    $script:FailureCase = @(
        @{ Name = 'an account that is refused with 403'; Case = 'account-403'; Reason = 'staging-storage'; Detail = 'status 403'; Restores = 0; Request = $false; Started = $false; Completed = $false; Deleted = 0 }
        @{ Name = 'an account that is refused with 409'; Case = 'account-409'; Reason = 'staging-storage'; Detail = 'status 409'; Restores = 0; Request = $false; Started = $false; Completed = $false; Deleted = 0 }
        @{ Name = 'an account that ends in the state Failed'; Case = 'account-failed'; Reason = 'staging-storage'; Detail = 'did not reach the state Succeeded'; Restores = 0; Request = $false; Started = $false; Completed = $false; Deleted = 1 }
        @{ Name = 'an account that is not ready before the deadline'; Case = 'account-slow'; Reason = 'timeout'; Detail = '*'; Restores = 0; Request = $false; Started = $false; Completed = $false; Deleted = 1 }
        @{ Name = 'a share that is refused with 403'; Case = 'share-403'; Reason = 'staging-storage'; Detail = 'status 403'; Restores = 0; Request = $false; Started = $false; Completed = $false; Deleted = 1 }
        @{ Name = 'a restore request that is refused with 403'; Case = 'restore-403'; Reason = 'role'; Detail = 'status 403'; Restores = 1; Request = $false; Started = $false; Completed = $false; Deleted = 1 }
        @{ Name = 'a restore request that is refused with 409'; Case = 'restore-409'; Reason = 'engine-error'; Detail = 'status 409'; Restores = 1; Request = $false; Started = $false; Completed = $false; Deleted = 1 }
        @{ Name = 'a restore request that is refused with 500'; Case = 'restore-500'; Reason = 'engine-error'; Detail = 'status 500'; Restores = 1; Request = $false; Started = $false; Completed = $false; Deleted = 1 }
        @{ Name = 'a restore job that is never listed'; Case = 'no-job'; Reason = 'timeout'; Detail = 'no restore job of the vault was listed'; Restores = 1; Request = $true; Started = $false; Completed = $false; Deleted = 1 }
        @{ Name = 'a restore job that started before the request'; Case = 'old-job'; Reason = 'timeout'; Detail = 'no restore job of the vault was listed'; Restores = 1; Request = $true; Started = $false; Completed = $false; Deleted = 1 }
        @{ Name = 'two restore jobs of the same share after the request'; Case = 'two-jobs-same-share'; Reason = 'engine-error'; Detail = 'more than one restore job'; Restores = 1; Request = $true; Started = $false; Completed = $false; Deleted = 1 }
        @{ Name = 'two restore jobs and neither is of the share'; Case = 'two-jobs-other-shares'; Reason = 'engine-error'; Detail = 'more than one restore job'; Restores = 1; Request = $true; Started = $false; Completed = $false; Deleted = 1 }
        @{ Name = 'a restore job that ended Failed with an error code'; Case = 'job-failed'; Reason = 'engine-error'; Detail = 'ended Failed with the code 400111'; Restores = 1; Request = $true; Started = $true; Completed = $false; Deleted = 1 }
        @{ Name = 'a restore job that ended Cancelled'; Case = 'job-cancelled'; Reason = 'engine-error'; Detail = 'ended Cancelled'; Restores = 1; Request = $true; Started = $true; Completed = $false; Deleted = 1 }
        @{ Name = 'a restore job that is still running when the wait ends'; Case = 'job-timeout'; Reason = 'timeout'; Detail = 'did not end before the deadline'; Restores = 1; Request = $true; Started = $true; Completed = $false; Deleted = 1 }
        @{ Name = 'a deadline that passes while the job is polled'; Case = 'deadline-poll'; Reason = 'timeout'; Detail = 'deadline'; Restores = 1; Request = $true; Started = $false; Completed = $false; Deleted = 1 }
    )
}

BeforeAll {
    . (Join-Path $PSScriptRoot '..' '..' 'azure-backup-restore' '_common.ps1')
    $script:RepoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..' '..' '..')).Path
    $script:LibDir = Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'lib'
    $script:RestoreRoot = Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'stage-modules' 'restore'
    $script:ProviderPath = Join-Path $script:RestoreRoot 'azure-backup-files.ps1'
    $script:FixtureDir = Join-Path $script:RepoRoot 'tests' 'azure-backup-restore' 'fixtures' 'providers' 'azure-backup-files' 'synthetic'
    $script:VmFixtureDir = Join-Path $script:RepoRoot 'tests' 'azure-backup-restore' 'fixtures' 'api' 'azure-backup-vm'
    # What this file may remove at the end: only what it loaded itself. CI runs every file of tests/unit in one process.
    $script:ModuleNamesBefore = @(Get-Module -All | ForEach-Object { $_.Name })
    $script:NoAzure = Enter-NoAzureGuard -Root $TestDrive
    $script:ExitCodeBefore = Get-TestExitCodeState

    foreach ($name in 'ScanEngine.Common', 'ForgeRunTag', 'AzureBackupRest', 'RestorePreflight', 'RestoreProvider', 'StageModule.Common') {
        Import-Module (Join-Path $script:LibDir "$name.psm1") -ErrorAction Stop
    }
    # The delete of the cleanup path polls the resource until it reads not found: the module variable that its timing reads is shortened here.
    & (Get-Module RestoreProvider) { $script:CleanupDeleteTiming = @{ PollSeconds = 0.01; DefaultBudgetSeconds = 300 } }

    # The ids of the fixtures; the subscription is the all-ones one that the fixtures and the context share.
    $script:Sub = '00000000-0000-0000-0000-000000000003'
    $script:VaultId = "/subscriptions/$($script:Sub)/resourceGroups/rg-bkp-vault/providers/Microsoft.RecoveryServices/vaults/rsv-files-01"
    $script:ItemId = "$($script:VaultId)/backupFabrics/Azure/protectionContainers/storagecontainer;Storage;rg-source;stsrc01/protectedItems/azurefileshare;shareitem01"
    $script:PointId = "$($script:ItemId)/recoveryPoints/rp-f0001"
    $script:VaultPointId = "$($script:ItemId)/recoveryPoints/rp-f0002"
    $script:IaPointId = "$($script:ItemId)/recoveryPoints/rp-f0003"
    $script:SourceAccountId = "/subscriptions/$($script:Sub)/resourceGroups/rg-source/providers/Microsoft.Storage/storageAccounts/stsrc01"
    $script:ShareName = 'share-src-01'
    $script:TwinGroupName = 'rg-forge-dt-test'
    $script:RunId = 'dr-20261105-0a1b2c3d'

    function Read-FilesFixture {
        param([Parameter(Mandatory)][string]$Name)
        $text = Get-Content -LiteralPath (Join-Path $script:FixtureDir $Name) -Raw -Encoding utf8
        (ConvertFrom-Json -InputObject $text -AsHashtable)['body']
    }

    # A fake az with a Recovery Services vault in eastus (the twin is in westus), a protected Azure Files item, three recovery points (snapshot, vault and unknown tier), the
    # source storage account, and the permissions of an operator who may do everything. The account PUT makes the target account, the share PUT the share, the restore request
    # a completed restore job, and a DELETE removes the account. The routes that change with the state are put in front of the defaults at the moment of the change; a test puts its
    # own routes in front of all of them (Add-FilesRoute).
    function New-FilesWorld {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'It builds objects in memory and changes nothing.')]
        param([string]$TwinRg = $script:TwinGroupName, [switch]$AccountThere)

        $context = New-RestoreTestContext -TwinRg $TwinRg
        $twinGroup = "/subscriptions/$($script:Sub)/resourceGroups/$TwinRg"
        $accountName = New-RestoreResourceName -RunId $context.RunId -Index 0 -Prefix 'rsf' -Kind 'StorageAccount'
        $accountId = "$twinGroup/providers/Microsoft.Storage/storageAccounts/$accountName"
        $shareId = "$accountId/fileServices/default/shares/$($script:ShareName)"
        $jobCompleted = Read-FilesFixture -Name 'job-restore-completed.json'
        $jobOther = Read-FilesFixture -Name 'job-restore-other-share.json'
        $accountTemplate = Read-FilesFixture -Name 'target-account.json'
        $accountTemplate['id'] = $accountId
        $accountTemplate['name'] = $accountName
        $state = New-AzRestState
        $store = @{
            Account = $null; Share = $null; AccountStates = @(); AccountState = $null; OnAccountPut = $null; OnRestore = $null
            AccountPuts = [System.Collections.Generic.List[object]]::new(); SharePuts = [System.Collections.Generic.List[object]]::new()
            RestoreCount = 0; AccountDeleted = 0; RefsAtAccountPut = $null; RefsAtRestore = $null; AccountAtRestore = $false; ShareAtRestore = $false
            DefaultCount = 0; MiddleCount = 0
            Existing = @(); Jobs = @($jobCompleted); JobDetail = @{ 'job-f0001' = $jobCompleted; 'job-f0099' = $jobOther }
        }
        $accountPattern = [regex]::Escape($accountId) + '$'
        $accountTagsPattern = [regex]::Escape($accountId) + '/providers/Microsoft\.Resources/tags/default$'
        $sharePattern = [regex]::Escape($shareId) + '$'
        $vaultJobs = [regex]::Escape("$($script:VaultId)/backupJobs") + '$'
        $notFound = @{ Status = 404; Code = 'ResourceNotFound' }

        $insert = {
            param($Route)
            $state.Routes.Insert($state.Routes.Count - $store.DefaultCount - $store.MiddleCount, $Route)
            $store.MiddleCount = 1 + $store.MiddleCount
        }.GetNewClosure()
        $goneRoute = New-AzRestRoute -Entry @{ Method = 'GET'; Pattern = "($accountPattern|$accountTagsPattern|$sharePattern)"; Fail = $notFound }
        $accountReply = {
            $account = $store.Account
            if ($store.AccountStates.Count -gt 0) {
                $account['properties']['provisioningState'] = $store.AccountStates[0]
                $store.AccountStates = @($store.AccountStates | Select-Object -Skip 1)
            }
            elseif ($null -ne $store.AccountState) { $account['properties']['provisioningState'] = $store.AccountState }
            $account
        }.GetNewClosure()
        $existsRoute = New-AzRestRoute -Entry @{ Method = 'GET'; Pattern = $accountPattern; Reply = $accountReply }
        $tagsRoute = New-AzRestRoute -Entry @{ Method = 'GET'; Pattern = $accountTagsPattern; Reply = { $tags = $store.Account['tags']; if ($null -eq $tags) { $tags = @{} }; @{ properties = @{ tags = $tags } } }.GetNewClosure() }
        $shareRoute = New-AzRestRoute -Entry @{ Method = 'GET'; Pattern = $sharePattern; Reply = { $store.Share }.GetNewClosure() }
        $jobsRoute = New-AzRestRoute -Entry @{ Method = 'GET'; Pattern = $vaultJobs; Reply = { @{ value = @(@($store.Existing) + @($store.Jobs)) } }.GetNewClosure() }

        $accountPut = {
            param($Call)
            $store.AccountPuts.Add($Call)
            $store.RefsAtAccountPut = @(@($context.Restore.CleanupRefs) | ForEach-Object { '{0}|{1}' -f $_.kind, $_.resourceId })
            $account = $accountTemplate.Clone()
            $account['location'] = $Call.Body['location']
            $account['tags'] = $Call.Body['tags']
            $account['properties'] = @{ provisioningState = 'Succeeded' }
            $store.Account = $account
            & $insert $existsRoute
            & $insert $tagsRoute
            if ($null -ne $store.OnAccountPut) { & $store.OnAccountPut }
            $account
        }.GetNewClosure()
        $sharePut = {
            param($Call)
            $store.SharePuts.Add($Call)
            $store.Share = @{ id = $shareId; name = ($shareId -split '/')[-1]; properties = @{ shareQuota = $Call.Body['properties']['shareQuota'] } }
            & $insert $shareRoute
            $store.Share
        }.GetNewClosure()
        $restoreReply = {
            $store.RestoreCount = 1 + $store.RestoreCount
            $store.RefsAtRestore = @(@($context.Restore.CleanupRefs) | ForEach-Object { '{0}|{1}' -f $_.kind, $_.resourceId })
            $store.AccountAtRestore = $null -ne $store.Account
            $store.ShareAtRestore = $null -ne $store.Share
            if ($null -ne $store.OnRestore) { & $store.OnRestore }
            & $insert $jobsRoute
            $null
        }.GetNewClosure()
        $accountDelete = {
            $store.AccountDeleted = 1 + $store.AccountDeleted
            $store.Account = $null
            $store.Share = $null
            & $insert $goneRoute
            $null
        }.GetNewClosure()
        $jobDetail = { param($Call) $store.JobDetail[($Call.Path -split '/')[-1]] }.GetNewClosure()
        $jobList = { @{ value = @($store.Existing) } }.GetNewClosure()

        $allowAll = @{ value = @(@{ actions = @('*'); notActions = @(); dataActions = @(); notDataActions = @() }) }
        [void](Set-AzRestRoutes -State $state -Route @(
                @{ Method = 'GET'; Pattern = [regex]::Escape($script:VaultId) + '$'; Body = (Read-FilesFixture -Name 'recovery-services-vault.json') }
                @{ Method = 'GET'; Pattern = [regex]::Escape($script:ItemId) + '$'; Body = (Read-FilesFixture -Name 'protected-item.json') }
                @{ Method = 'GET'; Pattern = [regex]::Escape($script:PointId) + '$'; Body = (Read-FilesFixture -Name 'recovery-point-snapshot.json') }
                @{ Method = 'GET'; Pattern = [regex]::Escape($script:VaultPointId) + '$'; Body = (Read-FilesFixture -Name 'recovery-point-vault-tier.json') }
                @{ Method = 'GET'; Pattern = [regex]::Escape($script:IaPointId) + '$'; Body = (Read-FilesFixture -Name 'recovery-point-ia-snapshot.json') }
                @{ Method = 'GET'; Pattern = [regex]::Escape($script:SourceAccountId) + '$'; Body = (Read-FilesFixture -Name 'source-account.json') }
                @{ Method = 'GET'; Pattern = [regex]::Escape($twinGroup) + '/providers/Microsoft\.Resources/tags/default$'; Body = @{ properties = @{ tags = @{} } } }
                @{ Method = 'GET'; Pattern = '/providers/Microsoft\.Authorization/permissions$'; Body = $allowAll }
                @{ Method = 'POST'; Pattern = '/recoveryPoints/[^/]+/restore$'; Reply = $restoreReply }
                @{ Method = 'GET'; Pattern = $vaultJobs; Reply = $jobList }
                @{ Method = 'GET'; Pattern = [regex]::Escape("$($script:VaultId)/backupJobs/") + '[^/]+$'; Reply = $jobDetail }
                @{ Method = 'GET'; Pattern = "($accountPattern|$accountTagsPattern|$sharePattern)"; Fail = $notFound }
                @{ Method = 'PUT'; Pattern = $accountPattern; Reply = $accountPut }
                @{ Method = 'PUT'; Pattern = $sharePattern; Reply = $sharePut }
                @{ Method = 'DELETE'; Pattern = $accountPattern; Reply = $accountDelete }
            ))
        $store.DefaultCount = $state.Routes.Count
        if ($AccountThere) {
            $account = $accountTemplate.Clone()
            $account['tags'] = @{ drillId = $context.RunId }
            $store.Account = $account
            & $insert $existsRoute
            & $insert $tagsRoute
        }
        [pscustomobject]@{
            State     = $state
            Store     = $store
            Context   = $context
            Options   = @{ sourceStorageAccountId = $script:SourceAccountId; shareName = $script:ShareName; recoveryPoint = @{ id = $script:PointId } }
            TwinId    = $twinGroup
            AccountId = $accountId
            ShareId   = $shareId
            Template  = $accountTemplate
        }
    }

    function Add-FilesRoute {
        param([Parameter(Mandatory)][pscustomobject]$World, [Parameter(Mandatory)][hashtable]$Entry)
        [void](Set-AzRestRoutes -State $World.State -Route @($Entry))
    }

    # What the provider answers, and the error when it raised one. The working folder is $TestDrive, so that nothing can be written into the repository.
    function Invoke-FilesProvider {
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

    function Get-FilesCall {
        param([Parameter(Mandatory)][pscustomobject]$World, [string]$Method, [string]$Like)
        $calls = @($World.State.Calls | Where-Object { ([string]::IsNullOrEmpty($Method) -or $_.Method -ceq $Method) -and ([string]::IsNullOrEmpty($Like) -or $_.Path -like $Like) })
        , $calls
    }

    function Get-FilesWrite {
        param([Parameter(Mandatory)][pscustomobject]$World)
        $calls = @($World.State.Calls | Where-Object { $_.Method -cne 'GET' })
        , $calls
    }

    function ConvertTo-FilesStageResult {
        param([Parameter(Mandatory)][pscustomobject]$Result)
        $converted = ConvertTo-RestoreModuleResult -Result $Result
        [pscustomobject]@{ Stage = $converted; Check = (Test-StageModuleResult -Result $converted) }
    }

    # The jobs of the vault that were listed before the call (the restores of the day): Count of them, started at Start (a text), all of the operation Operation.
    function Get-FilesTodayJob {
        param([Parameter(Mandatory)][int]$Count, [string]$Start = '2099-01-01T00:00:00Z', [string]$Operation = 'Restore')
        $jobs = foreach ($index in 1..$Count) {
            $job = Read-FilesFixture -Name 'job-restore-completed.json'
            $job['name'] = 'job-t{0:D4}' -f $index
            $job['id'] = "$($script:VaultId)/backupJobs/$($job['name'])"
            $job['properties']['startTime'] = $Start
            $job['properties']['endTime'] = $Start
            $job['properties']['operation'] = $Operation
            $job
        }
        , @($jobs)
    }

    # One change that a pre-flight case makes to a world: an option, the context, or a route in front of the defaults.
    function Set-FilesCase {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'It changes a fake in memory.')]
        param([Parameter(Mandatory)][pscustomobject]$World, [Parameter(Mandatory)][string]$Case)

        $notFound = @{ Status = 404; Code = 'ResourceNotFound' }
        $vaultRoute = [regex]::Escape($script:VaultId) + '$'
        $itemRoute = [regex]::Escape($script:ItemId) + '$'
        $sourceRoute = [regex]::Escape($script:SourceAccountId) + '$'
        $twinPermissions = [regex]::Escape($World.TwinId) + '/providers/Microsoft\.Authorization/permissions$'
        $vaultWith = {
            param($Properties)
            $vault = Read-FilesFixture -Name 'recovery-services-vault.json'
            foreach ($key in $Properties.Keys) { $vault['properties'][$key] = $Properties[$key] }
            $vault
        }
        $itemWith = {
            param($Name, $Value)
            $item = Read-FilesFixture -Name 'protected-item.json'
            $item['properties'][$Name] = $Value
            $item
        }
        $items = {
            param($Count)
            , @(foreach ($index in 1..$Count) { @{ path = "dir$index/file$index.txt"; type = 'File' } })
        }
        switch ($Case) {
            'source-id-vm' { $World.Options['sourceStorageAccountId'] = "/subscriptions/$($script:Sub)/resourceGroups/rg-source/providers/Microsoft.Compute/virtualMachines/vm-src-01" }
            'share-upper' { $World.Options['shareName'] = 'Share-Src-01' }
            'share-double-dash' { $World.Options['shareName'] = 'share--src' }
            'share-short' { $World.Options['shareName'] = 'sh' }
            'items-text' { $World.Options['items'] = 'dir/file.txt' }
            'items-no-type' { $World.Options['items'] = @(@{ path = 'dir/file.txt' }) }
            'items-type-folder' { $World.Options['items'] = @(@{ path = 'dir'; type = 'Folder' }) }
            'items-empty-path' { $World.Options['items'] = @(@{ path = ''; type = 'File' }) }
            'items-100' { $World.Options['items'] = (& $items 100) }
            'items-99' { $World.Options['items'] = (& $items 99) }
            'profile-bad' { $World.Options['stagingProfile'] = 'open' }
            'timeout-zero' { $World.Options['timeoutMinutes'] = 0 }
            'timeout-text' { $World.Options['timeoutMinutes'] = '60' }
            'point-none' { $World.Options.Remove('recoveryPoint') }
            'vault-not-rs' { $World.Options.Remove('recoveryPoint'); $World.Options['vaultId'] = "/subscriptions/$($script:Sub)/resourceGroups/rg-bkp-vault/providers/Microsoft.DataProtection/backupVaults/bv-disk-01" }
            'vault-empty-text' { [void]$World.Options.Remove('recoveryPoint'); $World.Options['vaultId'] = '' }
            'vault-blank' { [void]$World.Options.Remove('recoveryPoint'); $World.Options['vaultId'] = '   ' }
            'vault-number' { [void]$World.Options.Remove('recoveryPoint'); $World.Options['vaultId'] = 5 }
            'vault-empty-text-point' { $World.Options['vaultId'] = '' }
            'vault-empty-text-point-context' {
                [void]$World.Options.Remove('recoveryPoint')
                $World.Options['vaultId'] = ''
                $World.Context.Restore.RecoveryPoint = [pscustomobject]@{ id = $script:PointId; createdAt = '2026-11-09T20:00:00.0000000Z'; tier = 'snapshot'; tierNative = 'AzureStorage'; consistency = 'unknown'; source = 'azure-backup' }
            }
            'vault-blank-point' { $World.Options['vaultId'] = '   ' }
            'point-disk' { $World.Options['recoveryPoint'] = @{ id = "/subscriptions/$($script:Sub)/resourceGroups/rg-bkp-vault/providers/Microsoft.DataProtection/backupVaults/bv-disk-01/backupInstances/bi-disk-01/recoveryPoints/rp-0001" } }
            'point-empty-text' { $World.Options['recoveryPoint'] = @{ id = '' } }
            'point-empty-text-context' {
                $World.Options['recoveryPoint'] = @{ id = '' }
                $World.Context.Restore.RecoveryPoint = [pscustomobject]@{ id = $script:PointId; createdAt = '2026-11-09T20:00:00.0000000Z'; tier = 'snapshot'; tierNative = 'AzureStorage'; consistency = 'unknown'; source = 'azure-backup' }
            }
            'point-id-number' { $World.Options['recoveryPoint'] = @{ id = 5 } }
            'point-blank' { $World.Options['recoveryPoint'] = @{ id = '   ' } }
            'vault-404' { Add-FilesRoute -World $World -Entry @{ Method = 'GET'; Pattern = $vaultRoute; Fail = $notFound } }
            'vault-no-location' {
                $vault = Read-FilesFixture -Name 'recovery-services-vault.json'
                $vault.Remove('location')
                Add-FilesRoute -World $World -Entry @{ Method = 'GET'; Pattern = $vaultRoute; Body = $vault }
            }
            'item-404' { Add-FilesRoute -World $World -Entry @{ Method = 'GET'; Pattern = $itemRoute; Fail = $notFound } }
            'item-other-account' { Add-FilesRoute -World $World -Entry @{ Method = 'GET'; Pattern = $itemRoute; Body = (& $itemWith 'sourceResourceId' $script:SourceAccountId.Replace('stsrc01', 'stother01')) } }
            'item-other-share' { Add-FilesRoute -World $World -Entry @{ Method = 'GET'; Pattern = $itemRoute; Body = (& $itemWith 'friendlyName' 'share-other-01') } }
            'point-404' { Add-FilesRoute -World $World -Entry @{ Method = 'GET'; Pattern = [regex]::Escape($script:PointId) + '$'; Fail = $notFound } }
            'vault-point-items' { $World.Options['recoveryPoint'] = @{ id = $script:VaultPointId }; $World.Options['items'] = (& $items 2) }
            'ia-point-items' { $World.Options['recoveryPoint'] = @{ id = $script:IaPointId }; $World.Options['items'] = (& $items 2) }
            'ia-point-whole' { $World.Options['recoveryPoint'] = @{ id = $script:IaPointId } }
            'vault-point-no-shared-key' {
                $World.Options['recoveryPoint'] = @{ id = $script:VaultPointId }
                Add-FilesRoute -World $World -Entry @{ Method = 'GET'; Pattern = $sourceRoute; Body = (Read-FilesFixture -Name 'source-account-no-shared-key.json') }
            }
            'snapshot-point-no-shared-key' { Add-FilesRoute -World $World -Entry @{ Method = 'GET'; Pattern = $sourceRoute; Body = (Read-FilesFixture -Name 'source-account-no-shared-key.json') } }
            'vault-point-whole' { $World.Options['recoveryPoint'] = @{ id = $script:VaultPointId } }
            'source-404' { Add-FilesRoute -World $World -Entry @{ Method = 'GET'; Pattern = $sourceRoute; Fail = $notFound } }
            'perm-no-write' {
                $rights = @('Microsoft.Storage/storageAccounts/read', 'Microsoft.Storage/storageAccounts/fileServices/shares/read', 'Microsoft.Storage/storageAccounts/fileServices/shares/write')
                Add-FilesRoute -World $World -Entry @{ Method = 'GET'; Pattern = $twinPermissions; Body = @{ value = @(@{ actions = $rights; notActions = @() }) } }
            }
            'perm-403' { Add-FilesRoute -World $World -Entry @{ Method = 'GET'; Pattern = '/providers/Microsoft\.Authorization/permissions$'; Fail = @{ Status = 403; Code = 'AuthorizationFailed' } } }
            'group-404' { Add-FilesRoute -World $World -Entry @{ Method = 'GET'; Pattern = [regex]::Escape($World.TwinId) + '/providers/Microsoft\.Resources/tags/default$'; Fail = $notFound } }
            'quota-19' { $World.Store.Existing = (Get-FilesTodayJob -Count 19) }
            'quota-20' { $World.Store.Existing = (Get-FilesTodayJob -Count 20) }
            'quota-25' { $World.Store.Existing = (Get-FilesTodayJob -Count 25) }
            'quota-yesterday' { $World.Store.Existing = (Get-FilesTodayJob -Count 20 -Start '2020-01-01T00:00:00Z') }
            'quota-before-midnight' { $World.Store.Existing = (Get-FilesTodayJob -Count 20 -Start ([datetime]::UtcNow.Date.AddMinutes(-1).ToString("yyyy-MM-dd'T'HH:mm:ss'Z'", [System.Globalization.CultureInfo]::InvariantCulture))) }
            'quota-not-restore' { $World.Store.Existing = (Get-FilesTodayJob -Count 20 -Operation 'Backup') }
            'quota-incomplete' {
                $link = "https://management.azure.com/subscriptions/$($script:Sub)/resourceGroups/elsewhere/providers/Microsoft.RecoveryServices/vaults/other/backupJobs?api-version=2026-01-01&token=x"
                Add-FilesRoute -World $World -Entry @{ Method = 'GET'; Pattern = [regex]::Escape("$($script:VaultId)/backupJobs") + '$'; Body = @{ value = @(); nextLink = $link } }
            }
            'net-disabled' { Add-FilesRoute -World $World -Entry @{ Method = 'GET'; Pattern = $vaultRoute; Body = (& $vaultWith @{ publicNetworkAccess = 'Disabled' }) } }
            'net-pending' {
                $connection = @(@{ properties = @{ privateLinkServiceConnectionState = @{ status = 'Pending' } } })
                Add-FilesRoute -World $World -Entry @{ Method = 'GET'; Pattern = $vaultRoute; Body = (& $vaultWith @{ publicNetworkAccess = 'Disabled'; privateEndpointConnections = $connection }) }
            }
            'net-unknown' { Add-FilesRoute -World $World -Entry @{ Method = 'GET'; Pattern = $vaultRoute; Body = (& $vaultWith @{ publicNetworkAccess = 'SecuredByPerimeter' }) } }
            default { throw "no such case: $Case" }
        }
    }

    # One way in which a call fails after the pre-flight passed.
    function Set-FilesFailure {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'It changes a fake in memory.')]
        param([Parameter(Mandatory)][pscustomobject]$World, [Parameter(Mandatory)][string]$Case)

        $account = [regex]::Escape($World.AccountId) + '$'
        $share = [regex]::Escape($World.ShareId) + '$'
        $restore = '/recoveryPoints/[^/]+/restore$'
        $jobOne = [regex]::Escape("$($script:VaultId)/backupJobs/job-f0001") + '$'
        $refuse = {
            param($Method, $Pattern, $Status, $Code)
            Add-FilesRoute -World $World -Entry @{ Method = $Method; Pattern = $Pattern; Fail = @{ Status = $Status; Code = $Code } }
        }
        switch ($Case) {
            'account-403' { & $refuse 'PUT' $account 403 'AuthorizationFailed' }
            'account-409' { & $refuse 'PUT' $account 409 'StorageAccountAlreadyExists' }
            'account-failed' { $World.Store.AccountStates = @('Failed') }
            'account-slow' {
                $World.Store.AccountState = 'Creating'
                $context = $World.Context
                $World.Store.OnAccountPut = { $context.DeadlineUtc = [datetime]::UtcNow.AddSeconds(3) }.GetNewClosure()
            }
            'share-403' { & $refuse 'PUT' $share 403 'AuthorizationFailed' }
            'restore-403' { & $refuse 'POST' $restore 403 'AuthorizationFailed' }
            'restore-409' { & $refuse 'POST' $restore 409 'Conflict' }
            'restore-429' { & $refuse 'POST' $restore 429 'TooManyRequests' }
            'restore-500' { & $refuse 'POST' $restore 500 'InternalServerError' }
            'no-job' { $World.Store.Jobs = @() }
            'old-job' {
                $old = Read-FilesFixture -Name 'job-restore-completed.json'
                $old['properties']['startTime'] = '2020-01-01T00:00:05Z'
                $old['properties']['endTime'] = '2020-01-01T00:12:10Z'
                $World.Store.Jobs = @($old)
                $World.Store.JobDetail['job-f0001'] = $old
            }
            'two-jobs-same-share' {
                $second = Read-FilesFixture -Name 'job-restore-completed.json'
                $second['name'] = 'job-f0002'
                $second['id'] = $second['id'].Replace('job-f0001', 'job-f0002')
                $World.Store.Jobs = @($World.Store.Jobs[0], $second)
                $World.Store.JobDetail['job-f0002'] = $second
            }
            'two-jobs-other-shares' {
                $first = Read-FilesFixture -Name 'job-restore-other-share.json'
                $first['name'] = 'job-f0098'
                $first['id'] = $first['id'].Replace('job-f0099', 'job-f0098')
                $World.Store.Jobs = @($first, $World.Store.JobDetail['job-f0099'])
                $World.Store.JobDetail['job-f0098'] = $first
            }
            'job-failed' {
                $job = Read-FilesFixture -Name 'job-restore-failed.json'
                $World.Store.Jobs = @($job)
                $World.Store.JobDetail['job-f0001'] = $job
            }
            'job-cancelled' {
                $job = Read-FilesFixture -Name 'job-restore-failed.json'
                $job['properties']['status'] = 'Cancelled'
                $job['properties']['errorDetails'] = @()
                $World.Store.Jobs = @($job)
                $World.Store.JobDetail['job-f0001'] = $job
            }
            'job-timeout' {
                Mock Wait-AzureBackupJob -MockWith {
                    [pscustomobject]@{ id = 'job-f0001'; name = 'job-f0001'; operation = 'Restore'; status = 'InProgress'; startTime = [datetime]::new(2099, 1, 1, 0, 0, 5, [System.DateTimeKind]::Utc); endTime = $null; errorCode = $null; timedOut = $true }
                }
            }
            'deadline-poll' {
                $context = $World.Context
                $inProgress = Read-FilesFixture -Name 'job-restore-in-progress.json'
                $World.Store.Jobs = @($inProgress)
                $reply = { $context.DeadlineUtc = [datetime]::UtcNow.AddSeconds(-1); $inProgress }.GetNewClosure()
                Add-FilesRoute -World $World -Entry @{ Method = 'GET'; Pattern = $jobOne; Reply = $reply }
            }
            default { throw "no such failure: $Case" }
        }
    }
}

AfterAll {
    Restore-TestExitCodeState -State $script:ExitCodeBefore
    Exit-NoAzureGuard -Saved $script:NoAzure
    Remove-TestModuleSince -Before $script:ModuleNamesBefore -RepoRoot $script:RepoRoot
}

Describe 'azure-backup-files.ps1: a complete restore of a whole share' {

    BeforeAll {
        $script:World = New-FilesWorld
        $script:Before = [datetime]::UtcNow
        $script:Run = Invoke-FilesProvider -World $script:World
        $script:After = [datetime]::UtcNow
        $script:Result = $script:Run.Output[0]
        $script:Account = $script:World.AccountId
        $script:Calls = @($script:World.State.Calls)
        $script:Writes = Get-FilesWrite -World $script:World
        $script:Restore = Get-FilesCall -World $script:World -Method 'POST' -Like '*/restore'
        $script:AccountPut = $script:World.Store.AccountPuts[0]
    }

    It 'answers exactly one object and raises nothing' {
        $script:Run.Error | Should -BeNullOrEmpty -Because "$($script:Run.Error)"
        $script:Run.Output.Count | Should -Be 1
    }

    It 'sends no call that the fake does not answer' {
        $script:World.State.Violations.Count | Should -Be 0 -Because ($script:World.State.Violations -join '; ')
    }

    It 'names itself: azure-backup-files, native, with a version' {
        $script:Result.provider.id | Should -BeExactly 'azure-backup-files'
        $script:Result.provider.kind | Should -BeExactly 'native'
        $script:Result.provider.version | Should -Match '^[0-9]+\.[0-9]+\.[0-9]+$'
    }

    It 'has exactly the members of a complete restore-provider-result result: no failure, no findings, no resolution' {
        @($script:Result.PSObject.Properties.Name) | Should -Be @('provider', 'recoveryPoint', 'requestedAt', 'jobStartedAt', 'jobCompletedAt', 'dataReadyAt', 'restoredRefs', 'cleanupRefs', 'preflight', 'cost')
    }

    It 'reports a pre-flight whose eight checks all pass, the quota among them' {
        @($script:Result.preflight.checks | ForEach-Object { $_.id }) | Should -Be @('customer-config', 'retention', 'region', 'target-group', 'role', 'quota', 'private-endpoint', 'private-dns')
        @($script:Result.preflight.checks | Where-Object { $_.state -cne 'pass' }).Count | Should -Be 0
    }

    It 'reads before it writes, and sends exactly three writes: the account, the share and the one restore request, in that order' {
        $shown = foreach ($write in $script:Writes) {
            $tail = $write.Path -replace '^.*/providers/', ''
            "$($write.Method) $tail"
        }
        @($shown) | Should -Be @(
            'PUT Microsoft.Storage/storageAccounts/rsf0000r202611050a1b2c3d'
            'PUT Microsoft.Storage/storageAccounts/rsf0000r202611050a1b2c3d/fileServices/default/shares/share-src-01'
            'POST Microsoft.RecoveryServices/vaults/rsv-files-01/backupFabrics/Azure/protectionContainers/storagecontainer;Storage;rg-source;stsrc01/protectedItems/azurefileshare;shareitem01/recoveryPoints/rp-f0001/restore'
        )
        @($script:Calls | Where-Object { $_.Index -lt $script:Writes[0].Index -and $_.Method -cne 'GET' }).Count | Should -Be 0
    }

    It 'sends no write toward the source account or the vault except the restore request, grants no role, tags no disk and deletes nothing' {
        @($script:Calls | Where-Object { $_.Path -like '*/rg-source/*' -and $_.Method -cne 'GET' }).Count | Should -Be 0
        @($script:Calls | Where-Object { $_.Path -like '*/vaults/rsv-files-01*' -and $_.Method -cne 'GET' -and $_.Path -notmatch '/restore$' }).Count | Should -Be 0
        @($script:Calls | Where-Object { $_.Path -like '*roleAssignments*' }).Count | Should -Be 0
        @($script:Calls | Where-Object { $_.Method -ceq 'DELETE' -or $_.Method -ceq 'PATCH' }).Count | Should -Be 0
        $script:World.Store.AccountDeleted | Should -Be 0
    }

    It 'records the ref of the target account BEFORE it creates the account, in the cleanup list of the context' {
        @($script:World.Store.RefsAtAccountPut) | Should -Be @("storage-account|$($script:Account)")
    }

    It 'creates the account in the twin group and in the region of the VAULT (eastus), not of the twin (westus), with the whole run tag and the closed profile' {
        $script:AccountPut.Path | Should -BeExactly $script:Account
        $script:AccountPut.Path | Should -BeLike "$($script:World.TwinId)/providers/Microsoft.Storage/storageAccounts/*"
        $script:AccountPut.ApiVersion | Should -BeExactly (Get-AzureBackupApiVersion -Family Storage)
        $body = $script:AccountPut.Body
        $body['location'] | Should -BeExactly 'eastus'
        $body['kind'] | Should -BeExactly 'StorageV2'
        $body['sku']['name'] | Should -BeExactly 'Standard_LRS'
        $tags = $body['tags']
        $tags['drillId'] | Should -BeExactly $script:RunId
        $tags['forge-drill-id'] | Should -BeExactly $script:RunId
        $tags['forge-ttl-minutes'] | Should -BeExactly '480'
        $expires = ([datetime]$tags['forge-expires-utc']).ToUniversalTime()
        $expires | Should -BeGreaterOrEqual $script:Before.AddMinutes(480).AddSeconds(-2)
        $expires | Should -BeLessOrEqual $script:After.AddMinutes(480).AddSeconds(2)
        $tags.ContainsKey('forge-role') | Should -BeFalse
        $body['properties']['allowSharedKeyAccess'] | Should -BeFalse
        $body['properties']['networkAcls']['defaultAction'] | Should -BeExactly 'Deny'
        $body['properties']['networkAcls']['bypass'] | Should -BeExactly 'AzureServices'
        $body['properties']['publicNetworkAccess'] | Should -BeExactly 'Enabled'
        $body['properties']['minimumTlsVersion'] | Should -BeExactly 'TLS1_2'
    }

    It 'creates a share of the name of the source share in that account, before the restore request' {
        $script:World.Store.SharePuts.Count | Should -Be 1
        $script:World.Store.SharePuts[0].Path | Should -BeExactly $script:World.ShareId
        $script:World.Store.SharePuts[0].Body['properties']['shareQuota'] | Should -BeGreaterThan 0
        $script:World.Store.AccountAtRestore | Should -BeTrue
        $script:World.Store.ShareAtRestore | Should -BeTrue
        @($script:World.Store.RefsAtRestore) | Should -Contain "storage-account|$($script:Account)"
    }

    It 'sends ONE restore request: AlternateLocation, the whole share, the conflict option Skip, the folder of the run, the account in targetResourceId and the share in name' {
        $script:Restore.Count | Should -Be 1
        $script:Restore[0].ApiVersion | Should -BeExactly (Get-AzureBackupApiVersion -Family RecoveryServicesBackup)
        $properties = $script:Restore[0].Body['properties']
        $properties['objectType'] | Should -BeExactly 'AzureFileShareRestoreRequest'
        $properties['recoveryType'] | Should -BeExactly 'AlternateLocation'
        $properties['restoreRequestType'] | Should -BeExactly 'FullShareRestore'
        $properties['copyOptions'] | Should -BeExactly 'Skip'
        $properties['sourceResourceId'] | Should -BeExactly $script:SourceAccountId
        $properties['targetDetails']['targetResourceId'] | Should -BeExactly $script:Account
        $properties['targetDetails']['name'] | Should -BeExactly $script:ShareName
        @($properties['restoreFileSpecs']).Count | Should -Be 1
        $properties['restoreFileSpecs'][0]['targetFolderPath'] | Should -BeExactly $script:RunId
        $properties['restoreFileSpecs'][0].ContainsKey('path') | Should -BeFalse
    }

    It 'never sends Overwrite: no call of the run carries the word in its body' {
        foreach ($call in $script:Calls) {
            if ($null -ne $call.Body) { (ConvertTo-Json -InputObject $call.Body -Depth 20 -Compress) | Should -Not -Match 'Overwrite' }
        }
    }

    It 'finds the job by listing the jobs of the vault and polls only that job' {
        @($script:Calls | Where-Object { $_.Method -ceq 'GET' -and $_.Path -like '*/vaults/rsv-files-01/backupJobs' }).Count | Should -BeGreaterOrEqual 2 -Because 'one list for the restores of the day and one for the job'
        $reads = @($script:Calls | Where-Object { $_.Method -ceq 'GET' -and $_.Path -like '*/backupJobs/*' })
        $reads.Count | Should -BeGreaterOrEqual 1
        @($reads | ForEach-Object { $_.Path } | Select-Object -Unique) | Should -Be @("$($script:VaultId)/backupJobs/job-f0001")
    }

    It 'reports the point it restored from, as the contract names it' {
        $script:Result.recoveryPoint.id | Should -BeExactly $script:PointId
        $script:Result.recoveryPoint.tier | Should -BeExactly 'snapshot'
        $script:Result.recoveryPoint.tierNative | Should -BeExactly 'InstantRP'
        $script:Result.recoveryPoint.consistency | Should -BeExactly 'file-system'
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

    It 'hands the share over in restoredRefs: the account, the share as container, the folder as prefix, the point and the vault' {
        @($script:Result.restoredRefs).Count | Should -Be 1
        $ref = $script:Result.restoredRefs[0]
        @($ref.PSObject.Properties.Name) | Should -Be @('kind', 'shape', 'resourceId', 'container', 'prefix', 'restorePointId', 'sourceVaultId')
        $ref.kind | Should -BeExactly 'file-share'
        $ref.shape | Should -BeExactly 'files'
        $ref.resourceId | Should -BeExactly $script:Account
        $ref.container | Should -BeExactly $script:ShareName
        $ref.prefix | Should -BeExactly $script:RunId
        $ref.restorePointId | Should -BeExactly $script:PointId
        $ref.sourceVaultId | Should -BeExactly $script:VaultId
    }

    It 'hands the account over in cleanupRefs and leaves exactly that ref in the context' {
        @($script:Result.cleanupRefs).Count | Should -Be 1
        $script:Result.cleanupRefs[0].kind | Should -BeExactly 'storage-account'
        $script:Result.cleanupRefs[0].resourceId | Should -BeExactly $script:Account
        $script:Result.cleanupRefs[0].createdByRunId | Should -BeExactly $script:RunId
        $refs = @($script:World.Context.Restore.CleanupRefs)
        $refs.Count | Should -Be 1
        $refs[0].kind | Should -BeExactly 'storage-account'
        $refs[0].resourceId | Should -BeExactly $script:Account
    }

    It 'validates against the restore-provider-result contract and converts to a the stage-result contract stage result with complete coverage and no warning' {
        $converted = ConvertTo-FilesStageResult -Result $script:Result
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

Describe 'azure-backup-files.ps1: the variants of a complete restore' {

    It 'restores by item from a snapshot-tier point: ItemLevelRestore with one spec for each item, each with the folder of the run' {
        $world = New-FilesWorld
        $world.Options['items'] = @(@{ path = 'dir1/file1.txt'; type = 'File' }, @{ path = 'dir2'; type = 'Directory' })
        $run = Invoke-FilesProvider -World $world
        $run.Error | Should -BeNullOrEmpty -Because "$($run.Error)"
        $restore = Get-FilesCall -World $world -Method 'POST' -Like '*/restore'
        $restore.Count | Should -Be 1
        $properties = $restore[0].Body['properties']
        $properties['restoreRequestType'] | Should -BeExactly 'ItemLevelRestore'
        @($properties['restoreFileSpecs']).Count | Should -Be 2
        $properties['restoreFileSpecs'][0]['path'] | Should -BeExactly 'dir1/file1.txt'
        $properties['restoreFileSpecs'][0]['fileSpecType'] | Should -BeExactly 'File'
        $properties['restoreFileSpecs'][1]['path'] | Should -BeExactly 'dir2'
        $properties['restoreFileSpecs'][1]['fileSpecType'] | Should -BeExactly 'Directory'
        foreach ($spec in $properties['restoreFileSpecs']) { $spec['targetFolderPath'] | Should -BeExactly $script:RunId }
        $properties['copyOptions'] | Should -BeExactly 'Skip'
    }

    It 'restores 99 items in one request' {
        $world = New-FilesWorld
        Set-FilesCase -World $world -Case 'items-99'
        $run = Invoke-FilesProvider -World $world
        $run.Error | Should -BeNullOrEmpty -Because "$($run.Error)"
        $run.Output[0].PSObject.Properties['failure'] | Should -BeNullOrEmpty
        $restore = Get-FilesCall -World $world -Method 'POST' -Like '*/restore'
        $restore.Count | Should -Be 1
        @($restore[0].Body['properties']['restoreFileSpecs']).Count | Should -Be 99
    }

    It 'restores a point of the vault tier whole, and says so in the tier of the point' {
        $world = New-FilesWorld
        Set-FilesCase -World $world -Case 'vault-point-whole'
        $run = Invoke-FilesProvider -World $world
        $run.Error | Should -BeNullOrEmpty -Because "$($run.Error)"
        $run.Output[0].PSObject.Properties['failure'] | Should -BeNullOrEmpty
        $run.Output[0].recoveryPoint.tier | Should -BeExactly 'vault'
        $run.Output[0].recoveryPoint.tierNative | Should -BeExactly 'HardenedRP'
        (Get-FilesCall -World $world -Method 'POST' -Like '*/restore')[0].Body['properties']['restoreRequestType'] | Should -BeExactly 'FullShareRestore'
    }

    It 'creates the account with the staging profile <Profile>: the mapping is pinned, a change of it fails here' -ForEach @(
        @{ Profile = 'closed'; SharedKey = $false }
        @{ Profile = 'shared-key'; SharedKey = $true }
    ) {
        $world = New-FilesWorld
        $world.Options['stagingProfile'] = $Profile
        $run = Invoke-FilesProvider -World $world
        $run.Error | Should -BeNullOrEmpty -Because "$($run.Error)"
        $properties = $world.Store.AccountPuts[0].Body['properties']
        $properties['allowSharedKeyAccess'] | Should -Be $SharedKey
        $properties['networkAcls']['defaultAction'] | Should -BeExactly 'Deny'
        $properties['networkAcls']['bypass'] | Should -BeExactly 'AzureServices'
        $properties['publicNetworkAccess'] | Should -BeExactly 'Enabled'
        @($properties.Keys | Sort-Object) | Should -Be @('allowBlobPublicAccess', 'allowSharedKeyAccess', 'minimumTlsVersion', 'networkAcls', 'publicNetworkAccess', 'supportsHttpsTrafficOnly')
    }

    It 'puts the account in the region of the vault when the twin is in the same region too' {
        $world = New-FilesWorld
        $vault = Read-FilesFixture -Name 'recovery-services-vault.json'
        $vault['location'] = 'westus'
        Add-FilesRoute -World $world -Entry @{ Method = 'GET'; Pattern = [regex]::Escape($script:VaultId) + '$'; Body = $vault }
        $run = Invoke-FilesProvider -World $world
        $run.Error | Should -BeNullOrEmpty -Because "$($run.Error)"
        $world.Store.AccountPuts[0].Body['location'] | Should -BeExactly 'westus'
    }
}

Describe 'azure-backup-files.ps1: the options and the pre-flight' {

    It 'answers one object that holds the eight checks and nothing else, in the order of the list, and sends only reads' {
        $world = New-FilesWorld
        $run = Invoke-FilesProvider -World $world -Preflight
        $run.Error | Should -BeNullOrEmpty -Because "$($run.Error)"
        $run.Output.Count | Should -Be 1
        @($run.Output[0].PSObject.Properties.Name) | Should -Be @('checks')
        @($run.Output[0].checks | ForEach-Object { $_.id }) | Should -Be @('customer-config', 'retention', 'region', 'target-group', 'role', 'quota', 'private-endpoint', 'private-dns')
        foreach ($check in $run.Output[0].checks) {
            @($check.PSObject.Properties.Name) | Should -Be @('id', 'state', 'reason')
            $check.state | Should -BeExactly 'pass'
            $check.reason | Should -BeNullOrEmpty
        }
        (Get-FilesWrite -World $world).Count | Should -Be 0
        $world.State.Violations.Count | Should -Be 0 -Because ($world.State.Violations -join '; ')
    }

    It 'reads the permissions of the operator at the vault, at the source account and at the twin group, once each' {
        $world = New-FilesWorld
        [void](Invoke-FilesProvider -World $world -Preflight)
        $reads = @($world.State.Calls | Where-Object { $_.Path -like '*/providers/Microsoft.Authorization/permissions' } | ForEach-Object { $_.Path -replace '/providers/Microsoft.Authorization/permissions$', '' })
        $reads | Should -Be @($script:VaultId, $script:SourceAccountId, $world.TwinId)
    }

    It 'reports <Name> (<Case>) and no other check' -ForEach $script:PreflightCase {
        $world = New-FilesWorld
        Set-FilesCase -World $world -Case $Case
        $run = Invoke-FilesProvider -World $world -Preflight
        $run.Error | Should -BeNullOrEmpty -Because "$($run.Error)"
        $run.Output.Count | Should -Be 1
        $unavailable = @($run.Output[0].checks | Where-Object { $_.state -ceq 'unavailable' })
        @($unavailable | ForEach-Object { $_.id } | Sort-Object) | Should -Be @($Expect.Keys | Sort-Object)
        foreach ($check in $unavailable) { $check.reason | Should -BeExactly $Expect[$check.id] }
        (Get-FilesWrite -World $world).Count | Should -Be 0
        $world.State.Violations.Count | Should -Be 0 -Because ($world.State.Violations -join '; ')
    }

    It 'creates nothing and sends no request for a point that is an empty text, in a real call as in the pre-flight: <Case>' -ForEach @(
        @{ Case = 'point-empty-text' }
        @{ Case = 'point-empty-text-context' }
    ) {
        $world = New-FilesWorld
        Set-FilesCase -World $world -Case $Case
        $run = Invoke-FilesProvider -World $world
        $run.Error | Should -BeNullOrEmpty -Because "$($run.Error)"
        $run.Output.Count | Should -Be 1
        $unavailable = @($run.Output[0].preflight.checks | Where-Object { $_.state -ceq 'unavailable' -and $_.id -ceq 'customer-config' })
        @($unavailable).Count | Should -Be 1
        $unavailable[0].reason | Should -BeExactly 'recovery-point-not-of-vault'
        $run.Output[0].PSObject.Properties.Name | Should -Not -Contain 'failure'
        (Get-FilesWrite -World $world).Count | Should -Be 0
        @($world.Context.Restore.CleanupRefs).Count | Should -Be 0
    }

    It 'refuses an empty text for the vault in a real call exactly as it refuses an absent vault: customer-config with vault-id-missing, no write, no ref, and the same result' {
        $absent = New-FilesWorld
        [void]$absent.Options.Remove('recoveryPoint')
        $empty = New-FilesWorld
        Set-FilesCase -World $empty -Case 'vault-empty-text'
        $runAbsent = Invoke-FilesProvider -World $absent
        $runEmpty = Invoke-FilesProvider -World $empty
        foreach ($run in @($runAbsent, $runEmpty)) {
            $run.Error | Should -BeNullOrEmpty -Because "$($run.Error)"
            $run.Output.Count | Should -Be 1
            $unavailable = @($run.Output[0].preflight.checks | Where-Object { $_.state -ceq 'unavailable' })
            (@($unavailable | ForEach-Object { '{0}: {1}' -f $_.id, $_.reason }) -join '; ') | Should -BeExactly 'customer-config: vault-id-missing'
            $run.Output[0].PSObject.Properties.Name | Should -Not -Contain 'failure'
        }
        (Get-FilesWrite -World $empty).Count | Should -Be 0
        @($empty.Context.Restore.CleanupRefs).Count | Should -Be 0
        (ConvertTo-Json -InputObject $runEmpty.Output[0] -Depth 10) | Should -BeExactly (ConvertTo-Json -InputObject $runAbsent.Output[0] -Depth 10)
    }

    It 'restores with an empty text for the vault and a named point as it does with no vault: the pre-flight passes, the restore completes and the vault of the result is the vault of the point' {
        $world = New-FilesWorld
        Set-FilesCase -World $world -Case 'vault-empty-text-point'
        $run = Invoke-FilesProvider -World $world
        $run.Error | Should -BeNullOrEmpty -Because "$($run.Error)"
        $run.Output.Count | Should -Be 1
        $result = $run.Output[0]
        $result.PSObject.Properties.Name | Should -Not -Contain 'failure'
        @($result.preflight.checks | Where-Object { $_.state -cne 'pass' }).Count | Should -Be 0
        @($result.restoredRefs).Count | Should -Be 1
        $result.restoredRefs[0].sourceVaultId | Should -BeExactly $script:VaultId
        (Get-FilesCall -World $world -Method 'POST' -Like '*/restore').Count | Should -Be 1
    }

    It 'protects the group of the vault: a twin group that is the group of the vault fails the target-group check' {
        $world = New-FilesWorld -TwinRg 'rg-bkp-vault'
        $run = Invoke-FilesProvider -World $world -Preflight
        $unavailable = @($run.Output[0].checks | Where-Object { $_.state -ceq 'unavailable' })
        @($unavailable | ForEach-Object { $_.id }) | Should -Be @('target-group')
        $unavailable[0].reason | Should -BeExactly 'protected-group'
    }

    It 'takes the recovery point of the context when the options name none, and reads no point (the options come first when both name one: AzureBackupFiles.Wiring.Tests.ps1)' {
        $world = New-FilesWorld
        [void]$world.Options.Remove('recoveryPoint')
        $world.Context.Restore.RecoveryPoint = [pscustomobject]@{ id = $script:PointId; createdAt = '2026-11-09T20:00:00.0000000Z'; tier = 'snapshot'; tierNative = 'InstantRP'; consistency = 'file-system'; source = 'azure-backup' }
        $run = Invoke-FilesProvider -World $world -Preflight
        @($run.Output[0].checks | Where-Object { $_.state -cne 'pass' }).Count | Should -Be 0
        @($world.State.Calls | Where-Object { $_.Path -like '*/recoveryPoints/*' }).Count | Should -Be 0
    }

    It 'turns an unavailable pre-flight in a call (the 20th restore of the day) into a result with no failure, no timing, no point and no ref, and sends no write' {
        $world = New-FilesWorld
        Set-FilesCase -World $world -Case 'quota-20'
        $run = Invoke-FilesProvider -World $world
        $run.Error | Should -BeNullOrEmpty
        $result = $run.Output[0]
        $result.PSObject.Properties['failure'] | Should -BeNullOrEmpty
        $result.recoveryPoint | Should -BeNullOrEmpty
        foreach ($name in 'requestedAt', 'jobStartedAt', 'jobCompletedAt', 'dataReadyAt') { $result.$name | Should -BeNullOrEmpty }
        @($result.restoredRefs).Count | Should -Be 0
        @($result.cleanupRefs).Count | Should -Be 0
        @($world.Context.Restore.CleanupRefs).Count | Should -Be 0
        (Get-FilesWrite -World $world).Count | Should -Be 0
        $converted = ConvertTo-FilesStageResult -Result $result
        $converted.Check.Valid | Should -BeTrue -Because ($converted.Check.Errors -join '; ')
        $converted.Stage.coverage.state | Should -BeExactly 'unavailable'
        $converted.Stage.coverage.reason | Should -BeExactly 'quota'
    }

    It 'counts the restores of the UTC day from the job list: the query is the vault, since the start of today, and the operation Restore' {
        $world = New-FilesWorld
        [void](Invoke-FilesProvider -World $world -Preflight)
        @($world.State.Calls | Where-Object { $_.Method -ceq 'GET' -and $_.Path -like '*/vaults/rsv-files-01/backupJobs' }).Count | Should -Be 1
    }
}

Describe 'azure-backup-files.ps1: a call that does not complete' {

    BeforeAll {
        # Nothing here waits for real: the retry loops of the provider and the poll of the job sleep through Start-Sleep.
        Mock Start-Sleep {}
        Mock Start-Sleep -ModuleName AzureBackupRest {}
    }

    It 'ends with the failure <Reason> for <Name> (<Case>), removes the account that it made and nothing else' -ForEach $script:FailureCase {
        $world = New-FilesWorld
        Set-FilesFailure -World $world -Case $Case
        $run = Invoke-FilesProvider -World $world
        $run.Error | Should -BeNullOrEmpty -Because "$($run.Error)"
        $run.Output.Count | Should -Be 1
        $result = $run.Output[0]
        @($result.failure.PSObject.Properties.Name) | Should -Be @('reason', 'detail')
        $result.failure.reason | Should -BeExactly $Reason
        $result.failure.detail | Should -BeLike "*$Detail*"
        $result.failure.detail.Length | Should -BeLessOrEqual 200
        $result.failure.detail | Should -Not -BeLike '*synthetic failure text*' -Because 'the message of a job is never copied'
        (Get-FilesCall -World $world -Method 'POST' -Like '*/restore').Count | Should -Be $Restores
        $world.Store.AccountDeleted | Should -Be $Deleted -Because 'the account is created with the tag of the run, so the cleanup proves it and removes it, and it removes nothing that was not made'
        @($world.State.Calls | Where-Object { $_.Method -ceq 'DELETE' -and $_.Path -notlike "*$($world.AccountId)" }).Count | Should -Be 0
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
        @($result.cleanupRefs).Count | Should -Be 1
        $result.cleanupRefs[0].kind | Should -BeExactly 'storage-account'
        @($world.Context.Restore.CleanupRefs).Count | Should -Be 1
        $converted = ConvertTo-FilesStageResult -Result $result
        $converted.Check.Valid | Should -BeTrue -Because ($converted.Check.Errors -join '; ')
        $converted.Stage.coverage.state | Should -BeExactly 'unavailable'
        $converted.Stage.coverage.reason | Should -BeExactly $Reason
        if ($Reason -ceq 'staging-storage') {
            @($converted.Check.Warnings).Count | Should -Be 1 -Because 'staging-storage is not in the canonical registry, so it is a warning and the only one'
            $converted.Check.Warnings[0] | Should -BeLike '*coverage*'
        }
        else { @($converted.Check.Warnings).Count | Should -Be 0 -Because ($converted.Check.Warnings -join '; ') }
    }

    It 'lets a throttle of the Backup door through as it is, and removes the account that it made' {
        Mock Start-Sleep -ModuleName AzureBackupRest -MockWith { throw 'the throttle of the restore request must never be waited out' }
        $world = New-FilesWorld
        Set-FilesFailure -World $world -Case 'restore-429'
        $run = Invoke-FilesProvider -World $world
        $run.Output.Count | Should -Be 0
        $run.Error.FullyQualifiedErrorId | Should -BeExactly 'AzureBackupThrottled'
        (Get-FilesCall -World $world -Method 'POST' -Like '*/restore').Count | Should -Be 1
        $world.Store.AccountDeleted | Should -Be 1
    }

    It 'waits for the job no longer than timeoutMinutes: <Minutes> minutes at most' -ForEach @(
        @{ Minutes = 90; Option = 90 }
        @{ Minutes = 360; Option = $null }
    ) {
        $world = New-FilesWorld
        if ($null -ne $Option) { $world.Options['timeoutMinutes'] = $Option }
        Set-FilesFailure -World $world -Case 'job-timeout'
        [void](Invoke-FilesProvider -World $world)
        Should -Invoke Wait-AzureBackupJob -Times 1 -Exactly -ParameterFilter { $TimeoutMinutes -gt ($Minutes - 5) -and $TimeoutMinutes -le $Minutes }
    }

    It 'waits for the job no longer than the deadline of the context when that comes first' {
        $world = New-FilesWorld
        $world.Context.DeadlineUtc = [datetime]::UtcNow.AddMinutes(10)
        Set-FilesFailure -World $world -Case 'job-timeout'
        [void](Invoke-FilesProvider -World $world)
        Should -Invoke Wait-AzureBackupJob -Times 1 -Exactly -ParameterFilter { $TimeoutMinutes -gt 5 -and $TimeoutMinutes -le 10 }
    }

    It 'turns a deadline that has already passed into a timeout result before any call, and the result is valid' {
        $world = New-FilesWorld
        $world.Context.DeadlineUtc = [datetime]::UtcNow.AddMinutes(-1)
        $run = Invoke-FilesProvider -World $world
        $run.Error | Should -BeNullOrEmpty -Because "$($run.Error)"
        $result = $run.Output[0]
        $result.failure.reason | Should -BeExactly 'timeout'
        $world.State.Calls.Count | Should -Be 0
        @($result.preflight.checks).Count | Should -Be 0
        $converted = ConvertTo-FilesStageResult -Result $result
        $converted.Check.Valid | Should -BeTrue -Because ($converted.Check.Errors -join '; ')
        $converted.Stage.coverage.reason | Should -BeExactly 'timeout'
    }

    It 'tells the job of its own share from the job of another share by the entity, when two jobs are listed' {
        $world = New-FilesWorld
        $world.Store.Jobs = @($world.Store.JobDetail['job-f0099'], $world.Store.JobDetail['job-f0001'])
        $run = Invoke-FilesProvider -World $world
        $run.Error | Should -BeNullOrEmpty -Because "$($run.Error)"
        $run.Output[0].PSObject.Properties['failure'] | Should -BeNullOrEmpty
        $run.Output[0].jobCompletedAt | Should -BeExactly '2099-01-01T00:12:10.000Z'
        (Get-FilesCall -World $world -Method 'GET' -Like '*/backupJobs/job-f0099').Count | Should -BeGreaterOrEqual 1
    }

    It 'polls a job that is still running until it completes, with the back-off of Wait-AzureBackupJob' {
        $world = New-FilesWorld
        $running = Read-FilesFixture -Name 'job-restore-in-progress.json'
        $world.Store.Jobs = @($running)
        Add-FilesRoute -World $world -Entry @{ Method = 'GET'; Pattern = [regex]::Escape("$($script:VaultId)/backupJobs/job-f0001") + '$'; Sequence = @($running, $running, $world.Store.JobDetail['job-f0001']) }
        $run = Invoke-FilesProvider -World $world
        $run.Error | Should -BeNullOrEmpty -Because "$($run.Error)"
        $run.Output[0].PSObject.Properties['failure'] | Should -BeNullOrEmpty
        (Get-FilesCall -World $world -Method 'GET' -Like '*/backupJobs/job-f0001').Count | Should -Be 3
        Should -Invoke Start-Sleep -ModuleName AzureBackupRest -Times 1
    }

    It 'reports a job that completed with warnings as a medium finding of the category recovery and still hands over the account' {
        $world = New-FilesWorld
        $job = Read-FilesFixture -Name 'job-restore-completed-with-warnings.json'
        $world.Store.Jobs = @($job)
        $world.Store.JobDetail['job-f0001'] = $job
        $run = Invoke-FilesProvider -World $world
        $run.Error | Should -BeNullOrEmpty -Because "$($run.Error)"
        $result = $run.Output[0]
        $result.PSObject.Properties['failure'] | Should -BeNullOrEmpty
        @($result.findings).Count | Should -Be 1
        $finding = $result.findings[0]
        $finding.id | Should -BeExactly 'restore-completed-with-warnings'
        $finding.severity | Should -BeExactly 'medium'
        $finding.category | Should -BeExactly 'recovery'
        $finding.title | Should -BeLike '*job-f0001*CompletedWithWarnings*'
        $finding.resourceRef | Should -BeExactly $world.AccountId
        @($result.restoredRefs).Count | Should -Be 1
        $world.Store.AccountDeleted | Should -Be 0
        $converted = ConvertTo-FilesStageResult -Result $result
        $converted.Check.Valid | Should -BeTrue -Because ($converted.Check.Errors -join '; ')
        $converted.Stage.coverage.state | Should -BeExactly 'complete'
        @($converted.Stage.findings).Count | Should -Be 1
    }
}

Describe 'azure-backup-files.ps1: a second call of the same run' {

    BeforeAll {
        Mock Start-Sleep {}
        Mock Start-Sleep -ModuleName AzureBackupRest {}
    }

    It 'uses the account and the share of the run again and creates neither twice; the restore request is the one of the call' {
        $world = New-FilesWorld
        $first = Invoke-FilesProvider -World $world
        $first.Error | Should -BeNullOrEmpty -Because "$($first.Error)"
        $second = Invoke-FilesProvider -World $world
        $second.Error | Should -BeNullOrEmpty -Because "$($second.Error)"
        $world.Store.AccountPuts.Count | Should -Be 1
        $world.Store.SharePuts.Count | Should -Be 1
        $world.Store.RestoreCount | Should -Be 2 -Because 'one restore request for each call; the conflict option Skip makes a second request harmless to files that are already there'
        $world.Store.AccountDeleted | Should -Be 0
        $result = $second.Output[0]
        $result.PSObject.Properties['failure'] | Should -BeNullOrEmpty
        @($result.restoredRefs).Count | Should -Be 1
        @($result.cleanupRefs).Count | Should -Be 1
        @($world.Context.Restore.CleanupRefs).Count | Should -Be 2 -Because 'each call records the ref of the account it hands over; the cleanup of the driver skips a ref that is gone'
        $converted = ConvertTo-FilesStageResult -Result $result
        $converted.Check.Valid | Should -BeTrue -Because ($converted.Check.Errors -join '; ')
    }

    It 'fails closed on an account of that name that is not the account of this run (<Name>): no write, no ref, nothing deleted' -ForEach @(
        @{ Name = 'an account with no tag'; Tags = $null }
        @{ Name = 'an account of another run'; Tags = @{ drillId = 'dr-20261105-ffffffff' } }
        @{ Name = 'an account of this run in another letter case'; Tags = @{ drillId = 'DR-20261105-0A1B2C3D' } }
    ) {
        $world = New-FilesWorld -AccountThere
        $world.Store.Account['tags'] = $Tags
        $run = Invoke-FilesProvider -World $world
        $run.Error | Should -BeNullOrEmpty -Because "$($run.Error)"
        $result = $run.Output[0]
        $result.failure.reason | Should -BeExactly 'customer-config'
        $result.failure.detail | Should -BeLike '*not an account of this run*'
        (Get-FilesWrite -World $world).Count | Should -Be 0
        @($result.cleanupRefs).Count | Should -Be 0
        @($world.Context.Restore.CleanupRefs).Count | Should -Be 0
        $world.Store.AccountDeleted | Should -Be 0
    }

    It 'removes nothing that the first call made when the second call fails after it began (<Case>), and hands the account over in cleanupRefs' -ForEach @(
        @{ Case = 'restore-403' }
        @{ Case = 'restore-500' }
        @{ Case = 'job-timeout' }
    ) {
        $world = New-FilesWorld
        $first = Invoke-FilesProvider -World $world
        $first.Error | Should -BeNullOrEmpty -Because "$($first.Error)"
        Set-FilesFailure -World $world -Case $Case
        $second = Invoke-FilesProvider -World $world
        $second.Error | Should -BeNullOrEmpty -Because "$($second.Error)"
        $result = $second.Output[0]
        $result.failure | Should -Not -BeNullOrEmpty
        (Get-FilesCall -World $world -Method 'DELETE').Count | Should -Be 0
        $world.Store.AccountDeleted | Should -Be 0
        $world.Store.Account | Should -Not -BeNullOrEmpty
        @($result.cleanupRefs).Count | Should -Be 1
        $result.cleanupRefs[0].resourceId | Should -BeExactly $world.AccountId
    }

    It 'still removes the account that a failing call made itself (the first call of a run fails)' {
        $world = New-FilesWorld
        Set-FilesFailure -World $world -Case 'restore-500'
        $run = Invoke-FilesProvider -World $world
        $run.Error | Should -BeNullOrEmpty -Because "$($run.Error)"
        $run.Output[0].failure.reason | Should -BeExactly 'engine-error'
        $world.Store.AccountDeleted | Should -Be 1
    }
}

Describe 'azure-backup-files.ps1: a throttle after the restore request was sent' {

    BeforeAll {
        Mock Start-Sleep {}

        # The Backup door answers 429 to the first read that matches, from the moment the restore request is sent, and the wait that the provider makes takes the refusal out of the fake: the sleep of the module is what ends it.
        function Set-FilesThrottleOnce {
            [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'It changes a fake in memory.')]
            param([Parameter(Mandatory)][pscustomobject]$World, [Parameter(Mandatory)][string]$Pattern)

            $route = New-AzRestRoute -Entry @{ Method = 'GET'; Pattern = $Pattern; Fail = @{ Status = 429; Code = 'TooManyRequests' } }
            $global:FilesThrottle = @{ Routes = $World.State.Routes; Route = $route }
            $World.Store.OnRestore = { $global:FilesThrottle.Routes.Insert(0, $global:FilesThrottle.Route) }
            Mock Start-Sleep -ModuleName AzureBackupRest -MockWith { [void]$global:FilesThrottle.Routes.Remove($global:FilesThrottle.Route) }
        }
    }

    AfterEach {
        Remove-Variable -Name FilesThrottle -Scope Global -ErrorAction SilentlyContinue
    }

    It 'waits out a throttle of <Read> and sends the restore request once' -ForEach @(
        @{ Read = 'the list of the jobs'; Two = $false; Suffix = '/backupJobs$' }
        @{ Read = 'the read of a candidate job'; Two = $true; Suffix = '/backupJobs/job-f0099$' }
        @{ Read = 'the poll of the job'; Two = $false; Suffix = '/backupJobs/job-f0001$' }
    ) {
        $world = New-FilesWorld
        if ($Two) { $world.Store.Jobs = @($world.Store.JobDetail['job-f0099'], $world.Store.JobDetail['job-f0001']) }
        Set-FilesThrottleOnce -World $world -Pattern ([regex]::Escape($script:VaultId) + $Suffix)
        $run = Invoke-FilesProvider -World $world
        $run.Error | Should -BeNullOrEmpty -Because "$($run.Error)"
        $run.Output[0].PSObject.Properties['failure'] | Should -BeNullOrEmpty
        $world.Store.RestoreCount | Should -Be 1
        (Get-FilesCall -World $world -Method 'POST' -Like '*/restore').Count | Should -Be 1
        $world.Store.AccountDeleted | Should -Be 0
        Should -Invoke Start-Sleep -ModuleName AzureBackupRest -Times 1 -Exactly
    }

    It 'ends as the failure timeout, and never with the typed throttle, when the list of the jobs is throttled until the deadline, and removes the account that it made' {
        $world = New-FilesWorld
        $context = $world.Context
        $routes = $world.State.Routes
        $throttle = New-AzRestRoute -Entry @{ Method = 'GET'; Pattern = [regex]::Escape($script:VaultId) + '/backupJobs$'; Fail = @{ Status = 429; Code = 'TooManyRequests' } }
        # the deadline of the context is near when the request is sent, and from then on the list of the jobs is throttled until it passes (the pre-flight reads the list before the request, and is not throttled)
        $world.Store.OnRestore = { $context.DeadlineUtc = [datetime]::UtcNow.AddSeconds(3); $routes.Insert(0, $throttle) }.GetNewClosure()
        Mock Start-Sleep -ModuleName AzureBackupRest {}
        $run = Invoke-FilesProvider -World $world
        $run.Error | Should -BeNullOrEmpty -Because "$($run.Error)"
        $run.Output[0].failure.reason | Should -BeExactly 'timeout'
        $world.Store.RestoreCount | Should -Be 1
        $world.Store.AccountDeleted | Should -Be 1
    }
}

Describe 'azure-backup-files.ps1: through Invoke-RestoreProvider' {

    BeforeAll {
        function Invoke-Executor {
            param([Parameter(Mandatory)][pscustomobject]$World)
            $World.Context.Manifest = [pscustomobject]@{ spec = [pscustomobject]@{ restore = [pscustomobject]@{ options = $World.Options } } }
            $plan = [pscustomobject]@{ chosen = 'azure-backup-files'; chosenKind = 'native'; skipped = @(); warnings = @() }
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
        $world = New-FilesWorld
        $executed = Invoke-Executor -World $world
        $executed.Error | Should -BeNullOrEmpty -Because "$($executed.Error)"
        $executed.Result.provider.id | Should -BeExactly 'azure-backup-files'
        $executed.Result.resolution.chosen | Should -BeExactly 'azure-backup-files'
        (Get-FilesCall -World $world -Method 'POST' -Like '*/restore').Count | Should -Be 1
        (Get-FilesCall -World $world -Method 'GET' -Like '*/vaults/rsv-files-01').Count | Should -BeGreaterOrEqual 2 -Because 'the pre-flight and the call read the vault'
        @($executed.Result.restoredRefs).Count | Should -Be 1
        $converted = ConvertTo-FilesStageResult -Result $executed.Result
        $converted.Check.Valid | Should -BeTrue -Because ($converted.Check.Errors -join '; ')
        $converted.Stage.coverage.state | Should -BeExactly 'complete'
    }

    It 'raises RestoreProviderError for a failure of the provider, with the reason, and the account that it made is gone' {
        $world = New-FilesWorld
        Set-FilesFailure -World $world -Case 'restore-409'
        $executed = Invoke-Executor -World $world
        $executed.Error.FullyQualifiedErrorId | Should -BeExactly 'RestoreProviderError'
        $executed.Error.Exception.Result.failure.reason | Should -BeExactly 'engine-error'
        @($executed.Error.Exception.Result.cleanupRefs).Count | Should -Be 0
        $world.Store.AccountDeleted | Should -Be 1
    }

    It 'returns the result of an unavailable pre-flight without running the provider: no write at all' {
        $world = New-FilesWorld
        Set-FilesCase -World $world -Case 'quota-20'
        $executed = Invoke-Executor -World $world
        $executed.Error | Should -BeNullOrEmpty -Because "$($executed.Error)"
        @($executed.Result.preflight.checks | Where-Object { $_.state -ceq 'unavailable' } | ForEach-Object { $_.id }) | Should -Be @('quota')
        $executed.Result.recoveryPoint | Should -BeNullOrEmpty
        (Get-FilesWrite -World $world).Count | Should -Be 0
    }
}

Describe 'azure-backup-files.ps1: under -WhatIf' {

    It 'sends no write under a WhatIf preference of the session, because the first write carries a body and the wrapper then makes no file for it, and deletes nothing' {
        $world = New-FilesWorld
        $before = $global:WhatIfPreference
        try {
            $global:WhatIfPreference = $true
            $run = Invoke-FilesProvider -World $world
        }
        finally { $global:WhatIfPreference = $before }
        $run.Error | Should -Not -BeNullOrEmpty
        $run.Output.Count | Should -Be 0
        (Get-FilesWrite -World $world).Count | Should -Be 0
    }
}

Describe 'azure-backup-files.ps1: the file' {

    BeforeAll {
        $script:Text = Get-Content -LiteralPath $script:ProviderPath -Raw
        $tokens = $null
        $errors = $null
        $script:Ast = [System.Management.Automation.Language.Parser]::ParseFile($script:ProviderPath, [ref]$tokens, [ref]$errors)
        $script:ParseErrors = @($errors)
        $script:Commands = @($script:Ast.FindAll({ param($node) $node -is [System.Management.Automation.Language.CommandAst] }, $true))
        $script:CommandNames = @($script:Commands | ForEach-Object { $_.GetCommandName() } | Where-Object { $null -ne $_ })
        $script:Strings = @($script:Ast.FindAll({ param($node) $node -is [System.Management.Automation.Language.StringConstantExpressionAst] }, $true) | ForEach-Object { $_.Value })
        $script:Registry = Get-Content -LiteralPath (Join-Path $script:RepoRoot 'src' 'manifests' 'catalog' 'stage-modules' 'canonical-registry.json') -Raw | ConvertFrom-Json

        # The value of a literal that the file assigns to a variable, read from the file itself and not from a copy.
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

    It 'reaches Azure only through the doors of AzureBackupRest: no az, no direct Invoke-ScanAzRest, no web cmdlet, no host output, and no role helper (the call assigns no role)' {
        foreach ($name in 'az', 'Invoke-ScanAzRest', 'Invoke-RestMethod', 'Invoke-WebRequest', 'Invoke-Expression', 'Start-Process', 'Write-Host', 'Write-Output', 'Invoke-WithRestoreRole') { $script:CommandNames | Should -Not -Contain $name }
        $script:CommandNames | Should -Contain 'Invoke-AzureBackupRest'
        $script:CommandNames | Should -Contain 'Invoke-TwinResourceRest'
    }

    It 'sends no DELETE and removes nothing itself: no string constant DELETE in any letter case, no Remove-* command, and the one removal is Invoke-RestoreCleanup in a finally block' {
        @($script:Strings | Where-Object { $_ -ieq 'DELETE' }).Count | Should -Be 0
        @($script:CommandNames | Where-Object { $_ -like 'Remove-*' }).Count | Should -Be 0
        $tries = @($script:Ast.FindAll({ param($node) $node -is [System.Management.Automation.Language.TryStatementAst] -and $null -ne $node.Finally }, $true))
        $withCleanup = @($tries | Where-Object { @($_.Finally.FindAll({ param($c) $c -is [System.Management.Automation.Language.CommandAst] -and $c.GetCommandName() -ceq 'Invoke-RestoreCleanup' }, $true)).Count -gt 0 })
        $withCleanup.Count | Should -Be 1
        @($script:CommandNames | Where-Object { $_ -ceq 'Invoke-RestoreCleanup' }).Count | Should -Be 1
    }

    It 'catches only the deadline (at the top), a refusal of a service (ScanAzRestFailed) and an incomplete list, and never mentions a throttle' {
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
        @($uses | ForEach-Object { $_.Parent.Index.Value } | Sort-Object -Unique) | Should -Be @('index', 'items', 'recoveryPoint', 'shareName', 'sourceStorageAccountId', 'stagingProfile', 'timeoutMinutes', 'vaultId')
    }

    It 'tags the account with the whole map of Get-ForgeRunTag called with -RunId and -TtlMinutes only: no -Now, no -Lab, no -Role, no forge-role key' {
        $calls = @($script:Commands | Where-Object { $_.GetCommandName() -ceq 'Get-ForgeRunTag' })
        $calls.Count | Should -Be 1
        @($calls[0].CommandElements | Where-Object { $_ -is [System.Management.Automation.Language.CommandParameterAst] } | ForEach-Object { $_.ParameterName }) | Should -Be @('RunId', 'TtlMinutes')
        $script:Strings | Should -Not -Contain 'forge-role'
    }

    It 'holds no api-version, no GUID and no subscription id as a string, and asks for none: the doors append the version of their family' {
        @($script:Strings | Where-Object { $_ -match '^[0-9]{4}-[0-9]{2}-[0-9]{2}(-preview)?$' }).Count | Should -Be 0
        @($script:Strings | Where-Object { $_ -match '[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}' }).Count | Should -Be 0
        $script:CommandNames | Should -Not -Contain 'Get-AzureBackupApiVersion'
    }

    It 'imports exactly its five modules by path from the folder of the libraries, without -Force, and never RestoreProvider or RestoreRole' {
        $imports = @($script:Commands | Where-Object { $_.GetCommandName() -ceq 'Import-Module' })
        $imports.Count | Should -Be 5
        $text = ($imports | ForEach-Object { $_.Extent.Text }) -join "`n"
        foreach ($name in 'ScanEngine.Common', 'ForgeRunTag', 'AzureBackupRest', 'AzureBackupRecoveryPoint', 'RestorePreflight') { $text | Should -Match ([regex]::Escape("$name.psm1")) }
        $text | Should -Not -Match '-Force'
        $text | Should -Not -Match 'RestoreProvider|RestoreRole'
    }

    It 'holds the conflict option in ONE constant, Skip, and never writes Overwrite or another word of the conflict options that Learn lists' {
        $script:Strings | Where-Object { $_ -ceq 'Skip' } | Should -HaveCount 1
        @($script:Strings | Where-Object { $_ -match 'Overwrite|CreateCopy|FailOnConflict' }).Count | Should -Be 0
        @(Get-ProviderLiteral -VariableName 'conflictOption') | Should -Be @('Skip')
        @(Get-ProviderLiteral -VariableName 'targetResourceReading') | Should -Be @('storage-account')
    }

    It 'pins the limits and the staging profile mapping: 99 items, 20 restores a day, the tiers, closed and shared-key' {
        @(Get-ProviderLiteral -VariableName 'maxItems') | Should -Be @(99)
        @(Get-ProviderLiteral -VariableName 'maxRestoresPerDay') | Should -Be @(20)
        @(Get-ProviderLiteral -VariableName 'wholeShareTier') | Should -Be @('snapshot', 'vault')
        @(Get-ProviderLiteral -VariableName 'itemTier') | Should -Be @('snapshot')
        $mapping = @(Get-ProviderLiteral -VariableName 'stagingProfileProperty')[0]
        @($mapping.Keys | Sort-Object) | Should -Be @('closed', 'shared-key')
        $mapping['closed']['allowSharedKeyAccess'] | Should -BeFalse
        $mapping['shared-key']['allowSharedKeyAccess'] | Should -BeTrue
        foreach ($name in 'closed', 'shared-key') {
            $mapping[$name]['defaultAction'] | Should -BeExactly 'Deny'
            $mapping[$name]['bypass'] | Should -BeExactly 'AzureServices'
            $mapping[$name]['publicNetworkAccess'] | Should -BeExactly 'Enabled'
        }
    }

    It 'asks the permissions check for actions that exist: Recovery Services and Storage ones are in the recorded catalogs of operations' {
        $requirement = @(Get-ProviderLiteral -VariableName 'roleRequirement')
        @($requirement | ForEach-Object { $_.Kind }) | Should -Be @('vault', 'source', 'twin')
        if (Skip-WhenNoRecording -Path $script:VmFixtureDir) { return }
        $catalog = Get-OperationName -File @('operations-recoveryservices.json', 'operations-storage.json')
        $all = @($requirement | ForEach-Object { $_.Action })
        $all.Count | Should -BeGreaterThan 8
        foreach ($action in $all) { $catalog.Contains($action) | Should -BeTrue -Because "$action is not an operation of the recorded catalogs" }
    }

    It 'gives only reasons of the canonical registry, except staging-storage, which is the one word that it adds (a warning, never an error)' {
        $registry = @($script:Registry.unavailableReasons)
        $order = @(Get-ProviderLiteral -VariableName 'checkOrder')
        $order.Count | Should -Be 8
        foreach ($id in $order) { $id | Should -BeIn $registry }
        $refusal = @(Get-ProviderLiteral -VariableName 'refusalReason')[0]
        foreach ($word in $refusal.Values) { $word | Should -BeIn $registry }
        $literal = @([regex]::Matches($script:Text, '(?:Get-FilesFailure -Reason|& \$partial|return \(& \$partial) ''([a-z-]+)''') | ForEach-Object { $_.Groups[1].Value })
        $refusalFunction = $script:Ast.Find({ param($node) $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -ceq 'Get-FilesRefusalReason' }, $true)
        $literal += @($refusalFunction.FindAll({ param($node) $node -is [System.Management.Automation.Language.StringConstantExpressionAst] -and $node.Value -cmatch '^[a-z]+(-[a-z]+)*$' }, $true) | ForEach-Object { $_.Value })
        $literal = @($literal | Sort-Object -Unique)
        $literal | Should -Be @('customer-config', 'engine-error', 'staging-storage', 'timeout')
        foreach ($word in $literal | Where-Object { $_ -cne 'staging-storage' }) { $word | Should -BeIn $registry }
        'staging-storage' | Should -Not -BeIn $registry
    }
}
