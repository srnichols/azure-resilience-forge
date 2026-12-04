#Requires -Version 7.4
#Requires -Modules Pester

# src/scripts/dr-pipeline/lib/AzureBackupRest.psm1, the one door toward Microsoft.RecoveryServices and Microsoft.DataProtection,
# the twin-side door, and the helpers that read what a restore produced.
# What it guards: Invoke-AzureBackupRest sends reads and exactly three POST actions (restore, validate-restore, restorable time ranges) and refuses
# everything else with the typed AzureBackupWriteRefused before az starts: every PUT, PATCH and DELETE (also to a path that the allow-list allows),
# every other POST (with and without a body, so that the path rule is judged alone), a host other than Azure Resource Manager, a malformed path and
# a path outside the two namespaces; a restore body that is not RestoreDisks or AlternateLocation; the call log keeps method, family and action only
# and at most 500 entries; a 429 and the two documented in-progress codes become the typed AzureBackupThrottled, every other failure passes through;
# Invoke-TwinResourceRest reads anywhere and writes Compute, Network and Storage only inside Context.Twin.ResourceGroup of the twin subscription,
# never refuses less for a same-named group in another subscription and never sends a removal; ConvertTo-RestoreRecoveryPoint, Get-AzureBackupJob,
# Wait-AzureBackupJob, Get-AzureBackupRestoredDisk and New-RestoreResourceName follow the rules that they document; every api-version is one named constant.
# Get-RestoreLease, Set-RestoreLease and Test-RestoreRequestRefused (the lease of a restore request) keep one record for a run, a provider and a key,
# write and answer nothing without a full artifacts folder, never replace a job id by nothing, skip a malformed file, try a refused write again 3 times and judge as proof that the
# service did not take the request only a refusal before anything was sent and a status of 400 to 499 other than 408.
# az is never reached: a shim az that exits 9 stands first on the PATH and the tests mock az in the scope of ScanEngine.Common, where the real
# Invoke-ScanAzRest calls it. Every test writes only under $TestDrive.

[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSAvoidGlobalVars', '', Justification = 'A Pester mock body of a module runs in the scope of that module, where $script: is not the one of this file, so what the mocks record lives in one table in the global scope that AfterEach removes.')]
param()

BeforeDiscovery {
    $sub = '00000000-0000-0000-0000-000000000003'
    $otherSub = '00000000-0000-0000-0000-000000000002'
    $rsVault = "/subscriptions/$sub/resourceGroups/rg-vault/providers/Microsoft.RecoveryServices/vaults/rsv-test-01"
    $rsContainer = "$rsVault/backupFabrics/Azure/protectionContainers/IaasVMContainer;iaasvmcontainerv2;rg-src;vm-src"
    $rsItem = "$rsContainer/protectedItems/VM;iaasvmcontainerv2;rg-src;vm-src"
    $rsPoint = "$rsItem/recoveryPoints/1103801683491530"
    $dpVault = "/subscriptions/$sub/resourceGroups/rg-vault/providers/Microsoft.DataProtection/backupVaults/bv-test-01"
    $dpInstance = "$dpVault/backupInstances/bi-disk-01"
    $rsRestore = "$rsPoint/restore"
    $dpRestore = "$dpInstance/restore"
    $dpValidate = "$dpInstance/validateRestore"
    $dpRanges = "$dpInstance/findRestorableTimeRanges"
    # The segments of a path that Azure answers with key material, a PIN or a secret; both doors refuse a path that holds one, whatever the method.
    $secretWord = @('extendedInformation', 'certs', 'backupSecurityPIN', 'securityPIN', 'registeredIdentities', 'listKeys', 'listCredentials', 'generateCredentials', 'listConnectionStrings')

    $allowed = [System.Collections.Generic.List[object]]::new()
    $addAllowed = {
        param($Name, $Method, $Path, $Family, $Action, $ApiFamily)
        $allowed.Add(@{ Name = $Name; Method = $Method; Path = $Path; Family = $Family; Action = $Action; ApiFamily = $ApiFamily })
    }
    & $addAllowed 'a read of a Recovery Services vault' 'GET' $rsVault 'RecoveryServices' 'read' 'RecoveryServicesVault'
    & $addAllowed 'a read of its jobs' 'GET' "$rsVault/backupJobs" 'RecoveryServices' 'read' 'RecoveryServicesBackup'
    & $addAllowed 'a read of one job' 'GET' "$rsVault/backupJobs/11111111-aaaa-bbbb-cccc-000000000001" 'RecoveryServices' 'read' 'RecoveryServicesBackup'
    & $addAllowed 'a read of its protected items' 'GET' "$rsVault/backupProtectedItems" 'RecoveryServices' 'read' 'RecoveryServicesBackup'
    & $addAllowed 'a read of one protected item' 'GET' $rsItem 'RecoveryServices' 'read' 'RecoveryServicesBackup'
    & $addAllowed 'a read of the recovery points of an item' 'GET' "$rsItem/recoveryPoints" 'RecoveryServices' 'read' 'RecoveryServicesBackup'
    & $addAllowed 'a read of one recovery point' 'GET' $rsPoint 'RecoveryServices' 'read' 'RecoveryServicesBackup'
    & $addAllowed 'a read of its backup policies' 'GET' "$rsVault/backupPolicies" 'RecoveryServices' 'read' 'RecoveryServicesBackup'
    & $addAllowed 'a read of one operation result' 'GET' "$rsVault/backupOperationResults/abc123" 'RecoveryServices' 'read' 'RecoveryServicesBackup'
    & $addAllowed 'a read with the namespace in lower case' 'GET' ($rsVault -replace 'Microsoft\.RecoveryServices', 'microsoft.recoveryservices') 'RecoveryServices' 'read' 'RecoveryServicesVault'
    & $addAllowed 'a read of the vaults of a subscription' 'GET' "/subscriptions/$sub/providers/Microsoft.RecoveryServices/vaults" 'RecoveryServices' 'read' 'RecoveryServicesVault'
    & $addAllowed 'a read of the operations of the provider' 'GET' '/providers/Microsoft.RecoveryServices/operations' 'RecoveryServices' 'read' 'RecoveryServicesBackup'
    & $addAllowed 'a read of the permissions of the caller at a vault' 'GET' "$rsVault/providers/Microsoft.Authorization/permissions" 'RecoveryServices' 'read' 'Authorization'
    & $addAllowed 'a read of a Backup vault' 'GET' $dpVault 'DataProtection' 'read' 'DataProtection'
    & $addAllowed 'a read of its instances' 'GET' "$dpVault/backupInstances" 'DataProtection' 'read' 'DataProtection'
    & $addAllowed 'a read of one instance' 'GET' $dpInstance 'DataProtection' 'read' 'DataProtection'
    & $addAllowed 'a read of the recovery points of an instance' 'GET' "$dpInstance/recoveryPoints" 'DataProtection' 'read' 'DataProtection'
    & $addAllowed 'a read of the jobs of a Backup vault' 'GET' "$dpVault/jobs" 'DataProtection' 'read' 'DataProtection'
    & $addAllowed 'a read of the Backup vaults of a subscription' 'GET' "/subscriptions/$sub/providers/Microsoft.DataProtection/backupVaults" 'DataProtection' 'read' 'DataProtection'
    & $addAllowed 'the restore POST of a Recovery Services recovery point' 'POST' $rsRestore 'RecoveryServices' 'restore' 'RecoveryServicesBackup'
    & $addAllowed 'the restore POST of a Backup instance' 'POST' $dpRestore 'DataProtection' 'restore' 'DataProtection'
    & $addAllowed 'the validate-restore POST of a Backup instance' 'POST' $dpValidate 'DataProtection' 'validate-restore' 'DataProtection'
    & $addAllowed 'the restorable-time-ranges POST of a Backup instance' 'POST' $dpRanges 'DataProtection' 'restorable-time-ranges' 'DataProtection'
    & $addAllowed 'the restore POST with its last segment in capitals' 'POST' ($dpRestore -replace '/restore$', '/RESTORE') 'DataProtection' 'restore' 'DataProtection'
    & $addAllowed 'a read in a group whose name has 90 characters, the longest that Azure allows' 'GET' ($rsVault -replace 'rg-vault', ('g' * 90)) 'RecoveryServices' 'read' 'RecoveryServicesVault'
    & $addAllowed 'a read in a group whose name holds a period, a hyphen and an underscore' 'GET' ($rsVault -replace 'rg-vault', 'rg.vault-1_a') 'RecoveryServices' 'read' 'RecoveryServicesVault'
    # The canonical reads of the restore providers stay allowed next to the secret-segment rule: the operation results and the operation status of both vault kinds.
    & $addAllowed 'a read of one operation of a Recovery Services vault' 'GET' "$rsVault/backupOperations/abc123" 'RecoveryServices' 'read' 'RecoveryServicesBackup'
    & $addAllowed 'a read of the operation result of a protected item' 'GET' "$rsItem/operationResults/abc123" 'RecoveryServices' 'read' 'RecoveryServicesBackup'
    & $addAllowed 'a read of the operation result of a Backup vault location' 'GET' "/subscriptions/$sub/providers/Microsoft.DataProtection/locations/westus/operationResults/abc123" 'DataProtection' 'read' 'DataProtection'
    & $addAllowed 'a read of the operation status of a Backup vault location in a group' 'GET' "/subscriptions/$sub/resourceGroups/rg-vault/providers/Microsoft.DataProtection/locations/westus/operationStatus/abc123" 'DataProtection' 'read' 'DataProtection'
    # A name that holds a word of the list inside it is not that word: the rule compares whole segments.
    foreach ($word in $secretWord) {
        & $addAllowed "a read of a vault whose name ends with $word" 'GET' ($rsVault -replace 'rsv-test-01', "rsv-$word") 'RecoveryServices' 'read' 'RecoveryServicesVault'
        & $addAllowed "a read of a vault whose name starts with $word" 'GET' ($rsVault -replace 'rsv-test-01', "$word-rsv") 'RecoveryServices' 'read' 'RecoveryServicesVault'
        & $addAllowed "a read of a job whose name starts with $word" 'GET' "$rsVault/backupJobs/${word}2" 'RecoveryServices' 'read' 'RecoveryServicesBackup'
    }
    $script:BackupAllowedCase = $allowed.ToArray()
    $script:PostSummaryCase = @(@{ Posts = @($allowed | Where-Object { $_.Method -ceq 'POST' }) })

    $refused = [System.Collections.Generic.List[object]]::new()
    $addRefused = {
        param($Name, $Method, $Path, $Reason)
        $refused.Add(@{ Name = $Name; Method = $Method; Path = $Path; Reason = $Reason })
    }
    # A write method to a path of every kind of resource: vault, policy, protected item, instance, container, job, recovery point.
    $writeTarget = [ordered]@{
        'a Recovery Services vault'          = $rsVault
        'a backup policy'                    = "$rsVault/backupPolicies/DefaultPolicy"
        'a protected item'                   = $rsItem
        'a protection container'             = $rsContainer
        'a backup job'                       = "$rsVault/backupJobs/11111111-aaaa-bbbb-cccc-000000000001"
        'a recovery point'                   = $rsPoint
        'a Backup vault'                     = $dpVault
        'a policy of a Backup vault'         = "$dpVault/backupPolicies/pol-1"
        'a Backup instance'                  = $dpInstance
        'the restore path of a recovery point' = $rsRestore
        'the restore path of an instance'    = $dpRestore
        'the validate path of an instance'   = $dpValidate
        'the ranges path of an instance'     = $dpRanges
        'a vault in a subscription list'     = "/subscriptions/$sub/providers/Microsoft.RecoveryServices/vaults"
    }
    foreach ($method in @('PUT', 'PATCH', 'DELETE')) {
        foreach ($target in $writeTarget.Keys) { & $addRefused "$method to $target" $method $writeTarget[$target] 'method' }
    }
    # A POST that is not one of the three actions: the backup trigger, cancel, stop protection, unregister, and every sibling.
    $otherPost = [ordered]@{
        'the backup trigger of a protected item'          = "$rsItem/backup"
        'the cancel of a job'                             = "$rsVault/backupJobs/11111111-aaaa-bbbb-cccc-000000000001/cancel"
        'the refresh of the containers'                   = "$rsVault/backupFabrics/Azure/refreshContainers"
        'the unregister of a container'                   = "$rsContainer/unregister"
        'the validate operation of a vault'               = "$rsVault/backupValidateOperation"
        'the instant item recovery of a point'            = "$rsPoint/provisionInstantItemRecovery"
        'the move of a recovery point'                    = "$rsPoint/move"
        'a POST to the vault itself'                      = $rsVault
        'a POST to a list of jobs'                        = "$rsVault/backupJobs"
        'the restore path with an extra segment'          = "$rsRestore/extra"
        'a restore path one segment short'                = "$rsItem/restore"
        'the Backup instance adhoc backup'                = "$dpInstance/backup"
        'the stop of protection of an instance'           = "$dpInstance/stopProtection"
        'the suspend of backups of an instance'           = "$dpInstance/suspendBackups"
        'the resume of backups of an instance'            = "$dpInstance/resumeBackups"
        'the resume of protection of an instance'         = "$dpInstance/resumeProtection"
        'the sync of an instance'                         = "$dpInstance/sync"
        'the validate-for-backup of an instance'          = "$dpInstance/validateForBackup"
        'the rehydration of a point'                      = "$dpInstance/recoveryPoints/rp1/rehydrate"
        'the cross region restore of a vault'             = "$dpVault/validateCrossRegionRestore"
        'the check of a name'                             = "/subscriptions/$sub/resourceGroups/rg-vault/providers/Microsoft.DataProtection/locations/westus/checkNameAvailability"
        'the Backup restore path with an extra segment'   = "$dpRestore/again"
        'the ranges path with an extra segment'           = "$dpRanges/again"
        'the validate path of a Recovery Services vault'  = "$rsVault/backupInstances/bi-1/validateRestore"
        'the Backup restore path of a Recovery Services vault' = "$rsVault/backupInstances/bi-1/restore"
        'the Recovery Services restore path of a Backup vault' = "$dpVault/backupFabrics/Azure/protectionContainers/c1/protectedItems/i1/recoveryPoints/r1/restore"
        'a restore with a trailing action name in the item' = "$rsItem/recoveryPoints/restore"
        'a restore path with the vault of another namespace' = "$rsVault/restore"
    }
    foreach ($target in $otherPost.Keys) { & $addRefused "$target" 'POST' $otherPost[$target] 'post-action' }
    # The host check: a read, so that no other rule can be the one that refuses it.
    $hostPath = "/subscriptions/$sub/resourceGroups/rg-vault/providers/Microsoft.RecoveryServices/vaults/rsv-test-01/backupJobs"
    & $addRefused 'a read from another host' 'GET' "https://evil.example$hostPath" 'host'
    & $addRefused 'a read over http' 'GET' "http://management.azure.com$hostPath" 'host'
    & $addRefused 'a read from a host that starts with the Resource Manager name' 'GET' "https://management.azure.com.evil.example$hostPath" 'host'
    & $addRefused 'a read from a host that ends with the Resource Manager name' 'GET' "https://evil.management.azure.com$hostPath" 'host'
    & $addRefused 'a read with a user in front of the host' 'GET' "https://user@management.azure.com$hostPath" 'host'
    & $addRefused 'a read with a port' 'GET' "https://management.azure.com:8443$hostPath" 'host'
    & $addRefused 'a read from a protocol-relative url' 'GET' "//evil.example$hostPath" 'host'
    & $addRefused 'a read from another scheme' 'GET' "ftp://management.azure.com$hostPath" 'host'
    & $addRefused 'a read from the host of the data plane' 'GET' "https://rsv-test-01.vault.azure.net$hostPath" 'host'
    # The same, to a path that the allow-list allows for a POST: the host rule and the method rule are two rules.
    & $addRefused 'the restore POST sent to another host' 'POST' "https://evil.example$dpRestore" 'host'
    # The shape of the path.
    & $addRefused 'an empty path' 'GET' '' 'path'
    & $addRefused 'a path with no leading slash' 'GET' ($hostPath.Substring(1)) 'path'
    & $addRefused 'a path with a query string' 'GET' "${hostPath}?api-version=2019-05-13" 'path'
    & $addRefused 'a path with a fragment' 'GET' "$hostPath#x" 'path'
    & $addRefused 'a path with a dot segment' 'GET' "$rsVault/backupJobs/./x" 'path'
    & $addRefused 'a path with a dot-dot segment' 'GET' "$rsVault/../rsv-other/backupJobs" 'path'
    & $addRefused 'a path with an empty segment' 'GET' "$rsVault//backupJobs" 'path'
    & $addRefused 'a path with a trailing slash' 'GET' "$rsVault/backupJobs/" 'path'
    & $addRefused 'a path with a backslash' 'GET' ($rsVault + '\backupJobs') 'path'
    & $addRefused 'a path with a percent escape' 'GET' "$rsVault/backupJobs%2fx" 'path'
    & $addRefused 'a path with a space' 'GET' "$rsVault/backup Jobs" 'path'
    & $addRefused 'a path with a tab' 'GET' "$rsVault/backup`tJobs" 'path'
    & $addRefused 'a path with a line feed after the name' 'GET' "$rsVault/backupJobs`n" 'path'
    & $addRefused 'a path with a line feed inside a name' 'GET' "$rsVault/backup`nJobs" 'path'
    & $addRefused 'a path with a NUL character' 'GET' "$rsVault/backup$([char]0)Jobs" 'path'
    & $addRefused 'a path with a zero-width space' 'GET' "$rsVault/backupJobs$([char]0x200B)" 'path'
    & $addRefused 'a path with a soft hyphen' 'GET' "$rsVault/backup$([char]0xAD)Jobs" 'path'
    & $addRefused 'a path with a letter that only looks Latin' 'GET' "$rsVault/backup$([char]0x0455)Jobs" 'path'
    & $addRefused 'a path with an ampersand' 'GET' "$rsVault/backupJobs&x" 'path'
    & $addRefused 'a path with a pipe' 'GET' "$rsVault/backupJobs|x" 'path'
    & $addRefused 'a path with a quote' 'GET' "$rsVault/backup'Jobs" 'path'
    & $addRefused 'a path with a question mark and nothing after it' 'GET' "${hostPath}?" 'path'
    & $addRefused 'a path with a question mark and a word, and no equal sign' 'GET' "${hostPath}?x" 'path'
    & $addRefused 'a read in a group whose name has 91 characters' 'GET' ($rsVault -replace 'rg-vault', ('g' * 91)) 'path'
    & $addRefused 'a read in a group whose name ends with a period' 'GET' ($rsVault -replace 'rg-vault', 'rg-vault.') 'path'
    & $addRefused 'a subscription that is no GUID' 'GET' '/subscriptions/not-a-guid/providers/Microsoft.RecoveryServices/vaults' 'path'
    & $addRefused 'a resource group with no subscription' 'GET' '/resourceGroups/rg-vault/providers/Microsoft.RecoveryServices/vaults/v1' 'path'
    & $addRefused 'a restore POST with a dot-dot segment' 'POST' "$dpInstance/../bi-other/restore" 'path'
    & $addRefused 'a restore POST with a trailing slash' 'POST' "$dpRestore/" 'path'
    & $addRefused 'a restore POST with a query string' 'POST' "${dpRestore}?api-version=2021-01-01" 'path'
    & $addRefused 'a restore POST with a line feed after the last segment' 'POST' "$dpRestore`n" 'path'
    # The namespaces.
    & $addRefused 'a read of a virtual machine' 'GET' "/subscriptions/$sub/resourceGroups/rg-src/providers/Microsoft.Compute/virtualMachines/vm-src" 'family'
    & $addRefused 'a read of a storage account' 'GET' "/subscriptions/$sub/resourceGroups/rg-src/providers/Microsoft.Storage/storageAccounts/stsrc" 'family'
    & $addRefused 'a read of a resource group' 'GET' "/subscriptions/$sub/resourceGroups/rg-src" 'family'
    & $addRefused 'a read of a subscription' 'GET' "/subscriptions/$sub" 'family'
    & $addRefused 'a read of the provider operations of another provider' 'GET' '/providers/Microsoft.Compute/operations' 'family'
    & $addRefused 'a read whose first provider is another namespace and holds the vault namespace as an extension' 'GET' "/subscriptions/$sub/resourceGroups/rg-src/providers/Microsoft.Compute/virtualMachines/vm-src/providers/Microsoft.RecoveryServices/vaults/x" 'family'
    & $addRefused 'a read of a namespace that only starts like Recovery Services' 'GET' "/subscriptions/$sub/resourceGroups/rg-vault/providers/Microsoft.RecoveryServicesX/vaults/v1" 'family'
    & $addRefused 'a read of a Recovery Services namespace that is followed by a hyphen' 'GET' ($rsVault -replace 'Microsoft\.RecoveryServices', 'Microsoft.RecoveryServices-x') 'path'
    & $addRefused 'a read of a Recovery Services namespace that is followed by an underscore' 'GET' ($rsVault -replace 'Microsoft\.RecoveryServices', 'Microsoft.RecoveryServices_x') 'path'
    & $addRefused 'a read of a Recovery Services namespace that is followed by a semicolon' 'GET' ($rsVault -replace 'Microsoft\.RecoveryServices', 'Microsoft.RecoveryServices;x') 'path'
    & $addRefused 'a read of a namespace with no dot in it' 'GET' ($rsVault -replace 'Microsoft\.RecoveryServices', 'RecoveryServices') 'path'
    & $addRefused 'a read of a Backup path with an extension resource of an unlisted namespace' 'GET' "$rsVault/providers/Microsoft.Insights/diagnosticSettings" 'family'
    & $addRefused 'a read of a Backup path whose second namespace is the permissions one and whose third is another' 'GET' "$rsVault/providers/Microsoft.Authorization/permissions/providers/Microsoft.Insights/x" 'family'
    & $addRefused 'a read of a Backup path with the permissions namespace twice and then another' 'GET' "$dpVault/providers/Microsoft.Authorization/permissions/providers/Microsoft.Authorization/permissions/providers/Microsoft.Compute/x" 'family'
    & $addRefused 'a POST to a virtual machine, which is outside the two namespaces, is refused for its family and not for its action' 'POST' "/subscriptions/$sub/resourceGroups/rg-src/providers/Microsoft.Compute/virtualMachines/vm-src/deallocate" 'family'
    & $addRefused 'a POST to a resource group is refused for its family' 'POST' "/subscriptions/$sub/resourceGroups/rg-src" 'family'
    # The method.
    & $addRefused 'a lower-case get' 'get' $rsVault 'method'
    & $addRefused 'a get with a trailing space' 'GET ' $rsVault 'method'
    & $addRefused 'a get with a zero-width space' ('GET' + [string][char]0x200B) $rsVault 'method'
    & $addRefused 'a post in lower case' 'post' $rsRestore 'method'
    & $addRefused 'an empty method' '' $rsVault 'method'
    & $addRefused 'a HEAD' 'HEAD' $rsVault 'method'
    & $addRefused 'an OPTIONS' 'OPTIONS' $rsVault 'method'
    & $addRefused 'a MERGE' 'MERGE' $rsVault 'method'
    & $addRefused 'a TRACE' 'TRACE' $rsVault 'method'
    & $addRefused 'a GET with a soft hyphen inside' "G$([char]0xAD)ET" $rsVault 'method'
    # A path that holds a segment of the secret list is refused, whatever the method and wherever the segment stands; the reason is path, the nearest
    # existing word (no earlier reason changes: the checks of the door that were there run first).
    foreach ($word in $secretWord) {
        & $addRefused "a read of $word under a Recovery Services vault" 'GET' "$rsVault/$word" 'path'
        & $addRefused "a read of $word under a Backup vault" 'GET' "$dpVault/$word" 'path'
        & $addRefused "a read of a path that goes on after $word" 'GET' "$rsVault/$word/child" 'path'
        & $addRefused "a read of $word under an instance of a Backup vault" 'GET' "$dpInstance/$word" 'path'
        & $addRefused "a read of $word in capitals" 'GET' "$rsVault/$($word.ToUpperInvariant())" 'path'
        & $addRefused "a read of $word in lower case" 'GET' "$dpVault/$($word.ToLowerInvariant())" 'path'
    }
    & $addRefused 'a read of the extended information of a vault' 'GET' "$rsVault/extendedInformation/vaultExtendedInfo" 'path'
    & $addRefused 'a read of the extended information of a recovery point of a Backup instance' 'GET' "$dpInstance/recoveryPoints/rp-1/extendedInformation" 'path'
    & $addRefused 'a read of the certificates of a vault' 'GET' "$rsVault/certs" 'path'
    & $addRefused 'a read of the security PIN of a vault' 'GET' "$rsVault/backupSecurityPIN" 'path'
    & $addRefused 'a read of the registered identities of a vault' 'GET' "$rsVault/registeredIdentities" 'path'
    & $addRefused 'a read of a secret path in mixed letter case' 'GET' "$rsVault/Certs" 'path'
    & $addRefused 'a read of the permissions below a secret segment' 'GET' "$rsVault/certs/providers/Microsoft.Authorization/permissions" 'path'
    & $addRefused 'a read of a secret segment named by the full url of Resource Manager' 'GET' "https://management.azure.com$rsVault/backupSecurityPIN" 'path'
    & $addRefused 'the restore POST of a Backup instance that is named like a secret segment' 'POST' "$dpVault/backupInstances/certs/restore" 'path'
    & $addRefused 'the ranges POST of a Backup instance that is named like a secret segment' 'POST' "$dpVault/backupInstances/securityPIN/findRestorableTimeRanges" 'path'
    & $addRefused 'the restore POST of a Recovery Services recovery point of an item that is named like a secret segment' 'POST' "$rsVault/backupFabrics/Azure/protectionContainers/c1/protectedItems/listKeys/recoveryPoints/1/restore" 'path'
    # A POST that is none of the three actions keeps the reason that it had before: post-action runs first.
    & $addRefused 'a POST to the security PIN of a vault' 'POST' "$rsVault/backupSecurityPIN" 'post-action'
    & $addRefused 'a POST to the extended information of a vault' 'POST' "$rsVault/extendedInformation/vaultExtendedInfo" 'post-action'
    $script:BackupRefusedCase = $refused.ToArray()

    $script:RestoreBodyCase = @(
        @{ Name = 'RestoreDisks'; Type = 'RestoreDisks'; Accepted = $true }
        @{ Name = 'AlternateLocation'; Type = 'AlternateLocation'; Accepted = $true }
        @{ Name = 'OriginalLocation'; Type = 'OriginalLocation'; Accepted = $false }
        @{ Name = 'OriginalLocation in lower case'; Type = 'originallocation'; Accepted = $false }
        @{ Name = 'RestoreDisks in lower case'; Type = 'restoredisks'; Accepted = $false }
        @{ Name = 'RestoreDisks with a zero-width space'; Type = ('RestoreDisks' + [string][char]0x200B); Accepted = $false }
        @{ Name = 'AlternateLocation with a soft hyphen inside'; Type = ('Alternate' + [string][char]0xAD + 'Location'); Accepted = $false }
        @{ Name = 'Invalid'; Type = 'Invalid'; Accepted = $false }
        @{ Name = 'Offline'; Type = 'Offline'; Accepted = $false }
        @{ Name = 'an empty word'; Type = ''; Accepted = $false }
        @{ Name = 'a number'; Type = 5; Accepted = $false }
        @{ Name = 'a list that holds RestoreDisks'; Type = @('RestoreDisks'); Accepted = $false }
    )

    $script:ThrottleCase = @(
        @{ Name = 'a 429 with no service code'; Status = 429; Code = ''; Inner = @(); Reason = 'throttled'; Mapped = $true }
        @{ Name = 'a 429 with a service code'; Status = 429; Code = 'TooManyRequests'; Inner = @(); Reason = 'throttled'; Mapped = $true }
        @{ Name = 'a 429 that also names an in-progress code'; Status = 429; Code = 'UserErrorBackupOperationInProgress'; Inner = @(); Reason = 'throttled'; Mapped = $true }
        @{ Name = 'the in-progress code as the service code'; Status = 409; Code = 'UserErrorBackupOperationInProgress'; Inner = @(); Reason = 'operation-in-progress'; Mapped = $true }
        @{ Name = 'the locked-object code as the service code'; Status = 400; Code = 'BMSUserErrorObjectLocked'; Inner = @(); Reason = 'operation-in-progress'; Mapped = $true }
        @{ Name = 'the in-progress code as an inner code'; Status = 409; Code = 'BMSUserError'; Inner = @('Other', 'UserErrorBackupOperationInProgress'); Reason = 'operation-in-progress'; Mapped = $true }
        @{ Name = 'the locked-object code as an inner code'; Status = 400; Code = 'BMSUserError'; Inner = @('BMSUserErrorObjectLocked'); Reason = 'operation-in-progress'; Mapped = $true }
        @{ Name = 'an in-progress code with no status at all'; Status = $null; Code = 'UserErrorBackupOperationInProgress'; Inner = @(); Reason = 'operation-in-progress'; Mapped = $true }
        @{ Name = 'a 404'; Status = 404; Code = 'ResourceNotFound'; Inner = @(); Reason = ''; Mapped = $false }
        @{ Name = 'a 500'; Status = 500; Code = 'InternalError'; Inner = @(); Reason = ''; Mapped = $false }
        @{ Name = 'a 409 with another code'; Status = 409; Code = 'UserErrorSomethingElse'; Inner = @(); Reason = ''; Mapped = $false }
        @{ Name = 'a 403'; Status = 403; Code = 'AuthorizationFailed'; Inner = @(); Reason = ''; Mapped = $false }
        @{ Name = 'a status of 4290'; Status = 4290; Code = ''; Inner = @(); Reason = ''; Mapped = $false }
        @{ Name = 'a status of 428'; Status = 428; Code = ''; Inner = @(); Reason = ''; Mapped = $false }
        @{ Name = 'a status of 430'; Status = 430; Code = ''; Inner = @(); Reason = ''; Mapped = $false }
        @{ Name = 'the in-progress code in lower case'; Status = 409; Code = 'usererrorbackupoperationinprogress'; Inner = @(); Reason = ''; Mapped = $false }
        @{ Name = 'the in-progress code in capitals'; Status = 409; Code = 'USERERRORBACKUPOPERATIONINPROGRESS'; Inner = @(); Reason = ''; Mapped = $false }
        @{ Name = 'the locked-object code in another letter case'; Status = 409; Code = 'BmsUserErrorObjectLocked'; Inner = @(); Reason = ''; Mapped = $false }
        @{ Name = 'the in-progress code with a zero-width space'; Status = 409; Code = ('UserErrorBackupOperationInProgress' + [string][char]0x200B); Inner = @(); Reason = ''; Mapped = $false }
        @{ Name = 'the in-progress code with a soft hyphen inside'; Status = 409; Code = ('UserErrorBackup' + [string][char]0xAD + 'OperationInProgress'); Inner = @(); Reason = ''; Mapped = $false }
        @{ Name = 'an inner code in another letter case'; Status = 409; Code = 'BMSUserError'; Inner = @('USERERRORBACKUPOPERATIONINPROGRESS'); Reason = ''; Mapped = $false }
        @{ Name = 'an inner code with a zero-width space'; Status = 409; Code = 'BMSUserError'; Inner = @(('BMSUserErrorObjectLocked' + [string][char]0x200B)); Reason = ''; Mapped = $false }
        @{ Name = 'the in-progress code as a prefix of another code'; Status = 409; Code = 'UserErrorBackupOperationInProgressX'; Inner = @(); Reason = ''; Mapped = $false }
    )

    $twinGroup = 'rg-forge-dt-test'
    $sourceGroup = 'rg-forge-cell-src'
    $twinBase = "/subscriptions/$sub/resourceGroups/$twinGroup/providers"
    $twinVm = "$twinBase/Microsoft.Compute/virtualMachines/vm-restored-1"
    $twinDisk = "$twinBase/Microsoft.Compute/disks/disk-1"
    $twinNic = "$twinBase/Microsoft.Network/networkInterfaces/nic-1"
    $twinStorage = "$twinBase/Microsoft.Storage/storageAccounts/strst0001"
    $twinShare = "$twinStorage/fileServices/default/shares/restore"
    $twinExtension = "$twinVm/extensions/ext1"

    $twinAllowed = [System.Collections.Generic.List[object]]::new()
    $addTwinAllowed = {
        param($Name, $Method, $Path, $Family, $Action, $ApiFamily)
        $twinAllowed.Add(@{ Name = $Name; Method = $Method; Path = $Path; Family = $Family; Action = $Action; ApiFamily = $ApiFamily })
    }
    & $addTwinAllowed 'a read of a restored VM in the twin group' 'GET' $twinVm 'Compute' 'read' 'Compute'
    & $addTwinAllowed 'a PUT of a VM in the twin group' 'PUT' $twinVm 'Compute' 'write' 'Compute'
    & $addTwinAllowed 'a PATCH of a VM in the twin group' 'PATCH' $twinVm 'Compute' 'write' 'Compute'
    & $addTwinAllowed 'a PATCH of a disk in the twin group' 'PATCH' $twinDisk 'Compute' 'write' 'Disk'
    & $addTwinAllowed 'a PUT of a disk in the twin group' 'PUT' $twinDisk 'Compute' 'write' 'Disk'
    & $addTwinAllowed 'a read of the disks of the twin group' 'GET' "$twinBase/Microsoft.Compute/disks" 'Compute' 'read' 'Disk'
    & $addTwinAllowed 'a PUT of a snapshot in the twin group' 'PUT' "$twinBase/Microsoft.Compute/snapshots/snap-1" 'Compute' 'write' 'Disk'
    & $addTwinAllowed 'a PUT of a disk access in the twin group' 'PUT' "$twinBase/Microsoft.Compute/diskAccesses/da-1" 'Compute' 'write' 'Disk'
    & $addTwinAllowed 'a PUT of a disk encryption set in the twin group' 'PUT' "$twinBase/Microsoft.Compute/diskEncryptionSets/des-1" 'Compute' 'write' 'Disk'
    & $addTwinAllowed 'a read of the disk encryption sets of the twin group, the type in capitals' 'GET' "$twinBase/Microsoft.Compute/DISKENCRYPTIONSETS" 'Compute' 'read' 'Disk'
    & $addTwinAllowed 'a read of the images of the twin group, a Compute type that is none of the four disk types' 'GET' "$twinBase/Microsoft.Compute/images" 'Compute' 'read' 'Compute'
    & $addTwinAllowed 'a read of a Compute type that only starts like a disk type' 'GET' "$twinBase/Microsoft.Compute/disksX" 'Compute' 'read' 'Compute'
    & $addTwinAllowed 'a PUT of a network interface in the twin group' 'PUT' $twinNic 'Network' 'write' 'Network'
    & $addTwinAllowed 'a PUT of a storage account in the twin group' 'PUT' $twinStorage 'Storage' 'write' 'Storage'
    & $addTwinAllowed 'a PUT of a file share in the twin group' 'PUT' $twinShare 'Storage' 'write' 'Storage'
    & $addTwinAllowed 'a PUT of a VM extension in the twin group' 'PUT' $twinExtension 'Compute' 'write' 'Compute'
    & $addTwinAllowed 'a deallocate POST of a VM in the twin group' 'POST' "$twinVm/deallocate" 'Compute' 'write' 'Compute'
    & $addTwinAllowed 'a write with the twin group in capitals' 'PUT' ($twinVm -replace 'rg-forge-dt-test', 'RG-FORGE-DT-TEST') 'Compute' 'write' 'Compute'
    & $addTwinAllowed 'a read of the source VM in the source group' 'GET' "/subscriptions/$sub/resourceGroups/$sourceGroup/providers/Microsoft.Compute/virtualMachines/vm-src" 'Compute' 'read' 'Compute'
    & $addTwinAllowed 'a read of a storage account in another subscription' 'GET' "/subscriptions/$otherSub/resourceGroups/rg-other/providers/Microsoft.Storage/storageAccounts/stother" 'Storage' 'read' 'Storage'
    & $addTwinAllowed 'a read of a virtual network' 'GET' "$twinBase/Microsoft.Network/virtualNetworks/vnet-twin" 'Network' 'read' 'Network'
    & $addTwinAllowed 'a read of the restore point collections of a group' 'GET' "/subscriptions/$sub/resourceGroups/AzureBackupRG_westus_1/providers/Microsoft.Compute/restorePointCollections" 'Compute' 'read' 'Compute'
    & $addTwinAllowed 'a read of the compute usages of a region' 'GET' "/subscriptions/$sub/providers/Microsoft.Compute/locations/westus/usages" 'Compute' 'read' 'Compute'
    & $addTwinAllowed 'a read of the compute SKUs' 'GET' "/subscriptions/$sub/providers/Microsoft.Compute/skus" 'Compute' 'read' 'Compute'
    & $addTwinAllowed 'a read of a resource group' 'GET' "/subscriptions/$sub/resourceGroups/$twinGroup" 'Resources' 'read' 'Resources'
    & $addTwinAllowed 'a read of the tags of a resource' 'GET' "$twinVm/providers/Microsoft.Resources/tags/default" 'Resources' 'read' 'Resources'
    & $addTwinAllowed 'a read of the role definitions of a subscription' 'GET' "/subscriptions/$sub/providers/Microsoft.Authorization/roleDefinitions" 'Authorization' 'read' 'Authorization'
    & $addTwinAllowed 'a read of the permissions of the caller on a resource' 'GET' "$twinVm/providers/Microsoft.Authorization/permissions" 'Authorization' 'read' 'Authorization'
    & $addTwinAllowed 'a read of the operations of a provider' 'GET' '/providers/Microsoft.Authorization/providerOperations/Microsoft.Compute' 'Authorization' 'read' 'Authorization'
    # A name that holds a word of the secret list inside it is not that word: the rule compares whole segments, for a read and for a write.
    foreach ($word in $secretWord) {
        & $addTwinAllowed "a read of a VM whose name starts with $word" 'GET' "$twinBase/Microsoft.Compute/virtualMachines/$word-vm" 'Compute' 'read' 'Compute'
        & $addTwinAllowed "a read of a VM whose name ends with $word" 'GET' "$twinBase/Microsoft.Compute/virtualMachines/vm-$word" 'Compute' 'read' 'Compute'
        & $addTwinAllowed "a PUT of a disk whose name ends with $word" 'PUT' "$twinBase/Microsoft.Compute/disks/disk-$word" 'Compute' 'write' 'Disk'
    }
    $script:TwinAllowedCase = $twinAllowed.ToArray()

    $twinRefused = [System.Collections.Generic.List[object]]::new()
    $addTwinRefused = {
        param($Name, $Method, $Path, $Reason)
        $twinRefused.Add(@{ Name = $Name; Method = $Method; Path = $Path; Reason = $Reason })
    }
    $removalTarget = [ordered]@{
        'a VM'                       = $twinVm
        'a disk'                     = $twinDisk
        'a network interface'        = $twinNic
        'a storage account'          = $twinStorage
        'a file share'               = $twinShare
        'a VM extension'             = $twinExtension
        'a virtual network'          = "$twinBase/Microsoft.Network/virtualNetworks/vnet-twin"
        'the twin group'             = "/subscriptions/$sub/resourceGroups/$twinGroup"
        'the source VM'              = "/subscriptions/$sub/resourceGroups/$sourceGroup/providers/Microsoft.Compute/virtualMachines/vm-src"
        'the role definitions'       = "/subscriptions/$sub/providers/Microsoft.Authorization/roleDefinitions"
    }
    foreach ($target in $removalTarget.Keys) { & $addTwinRefused "a removal of $target" 'DELETE' $removalTarget[$target] 'method' }
    & $addTwinRefused 'a PUT in the source group' 'PUT' "/subscriptions/$sub/resourceGroups/$sourceGroup/providers/Microsoft.Compute/virtualMachines/vm-src" 'source-group'
    & $addTwinRefused 'a PATCH in the source group' 'PATCH' "/subscriptions/$sub/resourceGroups/$sourceGroup/providers/Microsoft.Compute/disks/d1" 'source-group'
    & $addTwinRefused 'a POST in the source group' 'POST' "/subscriptions/$sub/resourceGroups/$sourceGroup/providers/Microsoft.Compute/virtualMachines/vm-src/deallocate" 'source-group'
    & $addTwinRefused 'a PUT in the source group in capitals' 'PUT' "/subscriptions/$sub/resourceGroups/RG-FORGE-CELL-SRC/providers/Microsoft.Compute/virtualMachines/vm-src" 'source-group'
    & $addTwinRefused 'a PUT in another group of the subscription' 'PUT' "/subscriptions/$sub/resourceGroups/rg-other/providers/Microsoft.Compute/virtualMachines/vm-x" 'group'
    & $addTwinRefused 'a PUT in a group whose name starts like the twin group' 'PUT' "/subscriptions/$sub/resourceGroups/$twinGroup-2/providers/Microsoft.Compute/virtualMachines/vm-x" 'group'
    & $addTwinRefused 'a PUT in a group whose name ends like the twin group' 'PUT' "/subscriptions/$sub/resourceGroups/x$twinGroup/providers/Microsoft.Compute/virtualMachines/vm-x" 'group'
    & $addTwinRefused 'a PUT in a group of a subscription with the name of the twin group' 'PUT' "/subscriptions/$otherSub/resourceGroups/$twinGroup/providers/Microsoft.Compute/virtualMachines/vm-x" 'subscription'
    & $addTwinRefused 'a PUT in a group of a subscription with the name of the source group' 'PUT' "/subscriptions/$otherSub/resourceGroups/$sourceGroup/providers/Microsoft.Compute/virtualMachines/vm-x" 'subscription'
    & $addTwinRefused 'a PATCH in a group of a subscription with the name of the twin group' 'PATCH' "/subscriptions/$otherSub/resourceGroups/$twinGroup/providers/Microsoft.Compute/disks/d1" 'subscription'
    & $addTwinRefused 'a POST in a group of a subscription with the name of the twin group' 'POST' "/subscriptions/$otherSub/resourceGroups/$twinGroup/providers/Microsoft.Compute/virtualMachines/vm-x/deallocate" 'subscription'
    & $addTwinRefused 'a PUT at subscription level' 'PUT' "/subscriptions/$sub/providers/Microsoft.Compute/virtualMachines/vm-x" 'group'
    & $addTwinRefused 'a PUT with no subscription' 'PUT' '/providers/Microsoft.Compute/virtualMachines/vm-x' 'group'
    & $addTwinRefused 'a PUT of the twin group itself' 'PUT' "/subscriptions/$sub/resourceGroups/$twinGroup" 'namespace'
    & $addTwinRefused 'a PATCH of the tags API in the twin group' 'PATCH' "$twinVm/providers/Microsoft.Resources/tags/default" 'namespace'
    & $addTwinRefused 'a PUT of a role assignment in the twin group' 'PUT' "$twinBase/Microsoft.Authorization/roleAssignments/11111111-aaaa-bbbb-cccc-000000000002" 'namespace'
    & $addTwinRefused 'a PUT of a role assignment on a VM' 'PUT' "$twinVm/providers/Microsoft.Authorization/roleAssignments/11111111-aaaa-bbbb-cccc-000000000002" 'namespace'
    & $addTwinRefused 'a PUT of a key vault in the twin group' 'PUT' "$twinBase/Microsoft.KeyVault/vaults/kv-1" 'namespace'
    & $addTwinRefused 'a PUT of a Compute namespace that is followed by a hyphen' 'PUT' "$twinBase/Microsoft.Compute-x/virtualMachines/vm-x" 'path'
    & $addTwinRefused 'a PUT of a private endpoint on a storage account' 'PUT' "$twinStorage/providers/Microsoft.Insights/diagnosticSettings/x" 'namespace'
    & $addTwinRefused 'a read of a key vault' 'GET' "$twinBase/Microsoft.KeyVault/vaults/kv-1" 'namespace'
    & $addTwinRefused 'a read of an unlisted namespace at subscription level' 'GET' "/subscriptions/$sub/providers/Microsoft.Web/sites" 'namespace'
    & $addTwinRefused 'a PUT of a vault in the twin group' 'PUT' "$twinBase/Microsoft.RecoveryServices/vaults/rsv-1" 'family'
    & $addTwinRefused 'a PUT of a Backup vault in the twin group' 'PUT' "$twinBase/Microsoft.DataProtection/backupVaults/bv-1" 'family'
    & $addTwinRefused 'a POST of a restore through the twin door' 'POST' "$rsPoint/restore" 'family'
    & $addTwinRefused 'a read of a Recovery Services vault' 'GET' "/subscriptions/$sub/resourceGroups/rg-vault/providers/Microsoft.RecoveryServices/vaults/rsv-test-01" 'family'
    & $addTwinRefused 'a read of a Backup vault' 'GET' "/subscriptions/$sub/resourceGroups/rg-vault/providers/Microsoft.DataProtection/backupVaults/bv-test-01" 'family'
    & $addTwinRefused 'a read of the vault namespace as an extension of a VM' 'GET' "$twinVm/providers/Microsoft.RecoveryServices/backupProtectedItems" 'family'
    & $addTwinRefused 'a read of the permissions at a vault, which belongs to the Backup door' 'GET' "/subscriptions/$sub/resourceGroups/rg-vault/providers/Microsoft.RecoveryServices/vaults/rsv-test-01/providers/Microsoft.Authorization/permissions" 'family'
    foreach ($action in @('listKeys', 'listAccountSas', 'listServiceSas', 'regenerateKey', 'revokeUserDelegationKeys', 'LISTKEYS', 'listCredentials', 'grantAccess', 'runCommand', 'retrieveBootDiagnosticsData')) {
        & $addTwinRefused "a $action POST on a storage account of the twin group" 'POST' "$twinStorage/$action" 'post-action'
    }
    & $addTwinRefused 'a read from another host' 'GET' "https://evil.example$twinVm" 'host'
    & $addTwinRefused 'a read over http' 'GET' "http://management.azure.com$twinVm" 'host'
    & $addTwinRefused 'a read with a port' 'GET' "https://management.azure.com:8443$twinVm" 'host'
    & $addTwinRefused 'a PUT to another host' 'PUT' "https://evil.example$twinVm" 'host'
    & $addTwinRefused 'a read from a protocol-relative url' 'GET' "//evil.example$twinVm" 'host'
    & $addTwinRefused 'a path with a query string' 'GET' "${twinVm}?api-version=2019-05-13" 'path'
    & $addTwinRefused 'a path with a dot-dot segment' 'GET' "$twinVm/../vm-x" 'path'
    & $addTwinRefused 'a write path with a dot-dot segment that leaves the twin group' 'PUT' "$twinBase/Microsoft.Compute/virtualMachines/../../../../$sourceGroup/providers/Microsoft.Compute/virtualMachines/vm-src" 'path'
    & $addTwinRefused 'a path with a trailing slash' 'GET' "$twinVm/" 'path'
    & $addTwinRefused 'a path with a backslash' 'GET' ($twinVm + '\x') 'path'
    & $addTwinRefused 'a path with a percent escape' 'GET' "$twinVm%2fx" 'path'
    & $addTwinRefused 'a write path with a zero-width space in the group name' 'PUT' ($twinVm -replace 'rg-forge-dt-test', ('rg-forge-dt-test' + [string][char]0x200B)) 'path'
    & $addTwinRefused 'a write path with a line feed after the name' 'PUT' "$twinVm`n" 'path'
    & $addTwinRefused 'a write path with a space' 'PUT' "$twinBase/Microsoft.Compute/virtualMachines/vm x" 'path'
    & $addTwinRefused 'an empty path' 'GET' '' 'path'
    & $addTwinRefused 'a subscription that is no GUID' 'GET' '/subscriptions/not-a-guid/resourceGroups/rg-x' 'path'
    & $addTwinRefused 'a lower-case put' 'put' $twinVm 'method'
    & $addTwinRefused 'a put with a trailing space' 'PUT ' $twinVm 'method'
    & $addTwinRefused 'a PUT with a zero-width space' ('PUT' + [string][char]0x200B) $twinVm 'method'
    & $addTwinRefused 'an empty method' '' $twinVm 'method'
    & $addTwinRefused 'a HEAD' 'HEAD' $twinVm 'method'
    & $addTwinRefused 'a TRACE' 'TRACE' $twinVm 'method'
    # A path that holds a segment of the secret list is refused, whatever the method and wherever the segment stands; the reason is path, the nearest
    # existing word. A POST that the older secret-action rule refuses keeps its reason post-action, which runs first.
    foreach ($word in $secretWord) {
        & $addTwinRefused "a read of $word under a storage account of the twin group" 'GET' "$twinStorage/$word" 'path'
        & $addTwinRefused "a read of $word under a VM of the twin group" 'GET' "$twinVm/$word" 'path'
        & $addTwinRefused "a read of a path that goes on after $word" 'GET' "$twinStorage/$word/child" 'path'
        & $addTwinRefused "a read of $word in capitals" 'GET' "$twinStorage/$($word.ToUpperInvariant())" 'path'
        & $addTwinRefused "a read of $word in lower case" 'GET' "$twinStorage/$($word.ToLowerInvariant())" 'path'
        & $addTwinRefused "a read of $word outside the twin group" 'GET' "/subscriptions/$otherSub/resourceGroups/rg-other/providers/Microsoft.Storage/storageAccounts/stother/$word" 'path'
        & $addTwinRefused "a PUT to $word in the twin group" 'PUT' "$twinStorage/$word" 'path'
        & $addTwinRefused "a PATCH to $word in the twin group" 'PATCH' "$twinVm/$word" 'path'
    }
    & $addTwinRefused 'a read of the keys of a storage account as a GET' 'GET' "$twinStorage/listKeys" 'path'
    & $addTwinRefused 'a read of the extended information of a VM' 'GET' "$twinVm/extendedInformation/vaultExtendedInfo" 'path'
    & $addTwinRefused 'a read of a secret segment named by the full url of Resource Manager' 'GET' "https://management.azure.com$twinStorage/listKeys" 'path'
    & $addTwinRefused 'a generateCredentials POST in the twin group' 'POST' "$twinStorage/generateCredentials" 'path'
    & $addTwinRefused 'a POST to a secret segment inside the twin group, below a VM' 'POST' "$twinVm/certs" 'path'
    & $addTwinRefused 'a listConnectionStrings POST in the twin group keeps the reason of the older rule' 'POST' "$twinStorage/listConnectionStrings" 'post-action'
    & $addTwinRefused 'a PUT to a secret segment in the source group keeps the reason of the older rule' 'PUT' "/subscriptions/$sub/resourceGroups/$sourceGroup/providers/Microsoft.Storage/storageAccounts/st/listKeys" 'source-group'
    & $addTwinRefused 'a PUT to a secret segment in another subscription keeps the reason of the older rule' 'PUT' "/subscriptions/$otherSub/resourceGroups/$twinGroup/providers/Microsoft.Storage/storageAccounts/st/listKeys" 'subscription'
    & $addTwinRefused 'a PUT to a secret segment in a namespace that the twin never writes keeps the reason of the older rule' 'PUT' "$twinBase/Microsoft.KeyVault/vaults/kv-1/certs" 'namespace'
    $script:TwinRefusedCase = $twinRefused.ToArray()

    # RB02 (follow-up F2): one sentence is the text of the reason path for a malformed path and for a path that names a secret, and it is what an operator reads.
    # No segment of these paths is a word of that sentence, so a segment that a message repeats can only be a leak.
    $script:BackupPathSentenceCase = @(
        @{ Name = 'a read of the extended information of a vault'; Fragment = 'names a secret'; Method = 'GET'; Path = "$rsVault/extendedInformation/vaultExtendedInfo" }
        @{ Name = 'a read of the security PIN of a Backup vault'; Fragment = 'names a secret'; Method = 'GET'; Path = "$dpVault/backupSecurityPIN" }
        @{ Name = 'a read of a path with a space in a name'; Fragment = 'not a well-formed Azure resource path'; Method = 'GET'; Path = "$rsVault/backup Jobs" }
        @{ Name = 'a read of a path with a trailing slash'; Fragment = 'not a well-formed Azure resource path'; Method = 'GET'; Path = "$rsVault/backupJobs/" }
    )
    $script:TwinPathSentenceCase = @(
        @{ Name = 'a read of the keys of a storage account'; Fragment = 'names a secret'; Method = 'GET'; Path = "$twinStorage/listKeys" }
        @{ Name = 'a read of the extended information of a VM'; Fragment = 'names a secret'; Method = 'GET'; Path = "$twinVm/extendedInformation/vaultExtendedInfo" }
        @{ Name = 'a read of a path with a trailing slash'; Fragment = 'not a well-formed Azure resource path'; Method = 'GET'; Path = "$twinVm/" }
        @{ Name = 'a write to a path with a space in a name'; Fragment = 'not a well-formed Azure resource path'; Method = 'PUT'; Path = "$twinBase/Microsoft.Compute/virtualMachines/vm x" }
    )
}

BeforeAll {
    . (Join-Path $PSScriptRoot '..' '..' 'azure-backup-restore' '_common.ps1')
    $script:RepoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..' '..' '..')).Path
    $script:ModulePath = Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'lib' 'AzureBackupRest.psm1'
    # What this file may remove at the end: only what it loaded itself. CI runs every file of tests/unit in one process.
    $script:ModuleNamesBefore = @(Get-Module -All | ForEach-Object { $_.Name })
    $script:NoAzure = Enter-NoAzureGuard -Root $TestDrive
    $script:ExitCodeBefore = Get-TestExitCodeState

    Import-Module $script:ModulePath -ErrorAction Stop
    $script:Sub = '00000000-0000-0000-0000-000000000003'
    $script:OtherSub = '00000000-0000-0000-0000-000000000002'
    $script:Context = New-RestoreTestContext
    $script:RsVault = "/subscriptions/$script:Sub/resourceGroups/rg-vault/providers/Microsoft.RecoveryServices/vaults/rsv-test-01"
    $script:RsItem = "$script:RsVault/backupFabrics/Azure/protectionContainers/IaasVMContainer;iaasvmcontainerv2;rg-src;vm-src/protectedItems/VM;iaasvmcontainerv2;rg-src;vm-src"
    $script:DpVault = "/subscriptions/$script:Sub/resourceGroups/rg-vault/providers/Microsoft.DataProtection/backupVaults/bv-test-01"
    $script:DpInstance = "$script:DpVault/backupInstances/bi-disk-01"

    # The exception of a failed call, or $null; the script block runs in this scope, so a test passes it inline.
    function Get-Failure {
        param([Parameter(Mandatory)][scriptblock]$Script)
        try { [void](& $Script) }
        catch { return $_ }
        $null
    }

    function Get-RestoreBody {
        param([object]$Type = 'RestoreDisks')
        @{ properties = @{ objectType = 'IaasVMRestoreRequest'; recoveryType = $Type; sourceResourceId = 'x' } }
    }

    # The words of a path that a message repeats: the whole path and each of its segments, compared ordinally and ignoring letter case.
    function Get-RepeatedPathWord {
        param([Parameter(Mandatory)][string]$Message, [Parameter(Mandatory)][string]$Path)
        $candidate = @($Path) + @($Path -split '/' | Where-Object { $_.Length -gt 0 })
        @($candidate | Where-Object { $Message.IndexOf($_, [System.StringComparison]::OrdinalIgnoreCase) -ge 0 } | Select-Object -Unique)
    }
}

AfterAll {
    Restore-TestExitCodeState -State $script:ExitCodeBefore
    Exit-NoAzureGuard -Saved $script:NoAzure
    Remove-TestModuleSince -Before $script:ModuleNamesBefore -RepoRoot $script:RepoRoot
}

Describe 'Test-AzureBackupRequest, the classifier of the Backup door' {

    It 'allows <Name>' -ForEach $script:BackupAllowedCase {
        $decision = Test-AzureBackupRequest -Method $Method -Path $Path
        $decision.Allowed | Should -BeTrue
        $decision.Reason | Should -BeNullOrEmpty
        $decision.Family | Should -BeExactly $Family
        $decision.Action | Should -BeExactly $Action
        $decision.ApiFamily | Should -BeExactly $ApiFamily
    }

    It 'refuses <Name> with the reason <Reason>' -ForEach $script:BackupRefusedCase {
        $decision = Test-AzureBackupRequest -Method $Method -Path $Path
        $decision.Allowed | Should -BeFalse
        $decision.Reason | Should -BeExactly $Reason
        $decision.Action | Should -BeNullOrEmpty
    }

    It 'allows exactly three POST actions: of the allowed rows, the POSTs are the restore of each family, the validate and the ranges' -ForEach $script:PostSummaryCase {
        $Posts.Count | Should -Be 5
        @($Posts | ForEach-Object { $_.Action } | Sort-Object -Unique) | Should -Be @('restorable-time-ranges', 'restore', 'validate-restore')
    }
}

Describe 'Invoke-AzureBackupRest' {

    BeforeEach {
        Clear-AzureBackupCallLog
        $script:Az = New-AzRestState
        [void](Set-AzRestRoutes -State $script:Az -Route @(@{ Method = '*'; Pattern = '.*'; Body = @{ value = @() } }))
    }

    It 'sends <Name> once, to its path, with the api-version of its family and the verb in lower case' -ForEach $script:BackupAllowedCase {
        $body = $null
        if ($Method -ceq 'POST') { $body = Get-RestoreBody }
        if ($Method -ceq 'POST') { [void](Invoke-AzureBackupRest -Context $script:Context -Method $Method -Path $Path -Body $body) }
        else { [void](Invoke-AzureBackupRest -Context $script:Context -Method $Method -Path $Path) }
        $script:Az.Calls.Count | Should -Be 1
        $call = $script:Az.Calls[0]
        $call.Method | Should -BeExactly $Method
        $call.Path | Should -BeExactly $Path
        $call.ApiVersion | Should -BeExactly (Get-AzureBackupApiVersion -Family $ApiFamily)
        $log = Get-AzureBackupCallLog
        $log.Entries.Count | Should -Be 1
        $log.Entries[0].method | Should -BeExactly $Method
        $log.Entries[0].family | Should -BeExactly $Family
        $log.Entries[0].action | Should -BeExactly $Action
    }

    It 'refuses <Name> with AzureBackupWriteRefused (<Reason>), with and without a body, before az is started, and logs nothing' -ForEach $script:BackupRefusedCase {
        foreach ($variant in @('no body', 'a body')) {
            $failure = $null
            if ($variant -ceq 'a body') { $failure = Get-Failure { Invoke-AzureBackupRest -Context $script:Context -Method $Method -Path $Path -Body (Get-RestoreBody) } }
            else { $failure = Get-Failure { Invoke-AzureBackupRest -Context $script:Context -Method $Method -Path $Path } }
            $failure | Should -Not -BeNullOrEmpty -Because "the call with $variant was not refused"
            $failure.FullyQualifiedErrorId | Should -BeExactly 'AzureBackupWriteRefused' -Because "the call with $variant"
            $failure.Exception.GetType().Name | Should -BeExactly 'AzureBackupWriteRefused'
            $failure.Exception.Reason | Should -BeExactly $Reason -Because "the call with $variant"
        }
        $script:Az.Calls.Count | Should -Be 0 -Because 'az must not start for a refused request'
        $script:Az.Violations.Count | Should -Be 0
        (Get-AzureBackupCallLog).Entries.Count | Should -Be 0
    }

    It 'accepts the full Resource Manager url of a read and sends only its path' {
        [void](Invoke-AzureBackupRest -Context $script:Context -Method 'GET' -Path "https://management.azure.com$script:RsVault/backupJobs")
        $script:Az.Calls.Count | Should -Be 1
        $script:Az.Calls[0].Path | Should -BeExactly "$script:RsVault/backupJobs"
        $script:Az.Calls[0].Url | Should -Not -Match '^https'
        (Test-AzureBackupRequest -Method 'GET' -Path "HTTPS://Management.Azure.COM$script:RsVault").Allowed | Should -BeTrue
    }

    It 'never puts a path, a name or a body in the message of a refusal' {
        $failure = Get-Failure { Invoke-AzureBackupRest -Context $script:Context -Method 'PUT' -Path $script:RsVault -Body @{ marker = 'body-marker-xyz' } }
        $failure.Exception.Message | Should -Not -Match 'rsv-test-01|body-marker-xyz|rg-vault|subscriptions'
        $failure.Exception.Message | Should -Match 'method'
    }

    It 'words the refusal of <Name> so that it says "<Fragment>" in these letters, and repeats no word of the path (RB02)' -ForEach $script:BackupPathSentenceCase {
        $failure = Get-Failure { Invoke-AzureBackupRest -Context $script:Context -Method $Method -Path $Path }
        $failure | Should -Not -BeNullOrEmpty -Because 'the call was not refused'
        $failure.FullyQualifiedErrorId | Should -BeExactly 'AzureBackupWriteRefused'
        $failure.Exception.Reason | Should -BeExactly 'path'
        $failure.Exception.Message | Should -MatchExactly ([regex]::Escape($Fragment)) -Because 'the sentence of the reason path is what an operator reads, and it says both that a path may be malformed and that it may name a secret'
        $repeated = @(Get-RepeatedPathWord -Message $failure.Exception.Message -Path $Path)
        $repeated.Count | Should -Be 0 -Because "a refusal never repeats the path or a word of it, and this one holds: $($repeated -join ' | ')"
        $script:Az.Calls.Count | Should -Be 0
    }

    It 'finds the words of a path that a message repeats, whole or in other letters, so that the check of the path refusals can fail (RB02)' {
        $path = "$script:RsVault/certs"
        $real = (Get-Failure { Invoke-AzureBackupRest -Context $script:Context -Method 'GET' -Path $path }).Exception.Message
        @(Get-RepeatedPathWord -Message $real -Path $path).Count | Should -Be 0
        @(Get-RepeatedPathWord -Message "$real $path" -Path $path) | Should -Contain $path
        @(Get-RepeatedPathWord -Message "$real RSV-TEST-01" -Path $path) -join '|' | Should -BeExactly 'rsv-test-01'
        @(Get-RepeatedPathWord -Message "$real CERTS" -Path $path) -join '|' | Should -BeExactly 'certs'
        @(Get-RepeatedPathWord -Message "CERTS $real" -Path $path) -join '|' | Should -BeExactly 'certs'
        @(Get-RepeatedPathWord -Message "$real $script:Sub" -Path $path) -join '|' | Should -BeExactly $script:Sub
    }

    It 'refuses a read that carries a body, with the reason body' {
        $failure = Get-Failure { Invoke-AzureBackupRest -Context $script:Context -Method 'GET' -Path $script:RsVault -Body @{ a = 1 } }
        $failure.FullyQualifiedErrorId | Should -BeExactly 'AzureBackupWriteRefused'
        $failure.Exception.Reason | Should -BeExactly 'body'
        $script:Az.Calls.Count | Should -Be 0
    }

    It 'accepts a restore body of type <Name>: <Accepted>' -ForEach $script:RestoreBodyCase {
        $path = "$script:RsItem/recoveryPoints/1103801683491530/restore"
        $failure = Get-Failure { Invoke-AzureBackupRest -Context $script:Context -Method 'POST' -Path $path -Body (Get-RestoreBody -Type $Type) }
        if ($Accepted) {
            $failure | Should -BeNullOrEmpty
            $script:Az.Calls.Count | Should -Be 1
        }
        else {
            $failure.FullyQualifiedErrorId | Should -BeExactly 'AzureBackupWriteRefused'
            $failure.Exception.Reason | Should -BeExactly 'restore-type'
            $script:Az.Calls.Count | Should -Be 0
        }
    }

    It 'refuses a Recovery Services restore with <Name>, with the reason restore-type' -ForEach @(
        @{ Name = 'no body'; Variant = 'none' }
        @{ Name = 'a body without properties'; Variant = 'bare' }
        @{ Name = 'properties without recoveryType'; Variant = 'empty-properties' }
        @{ Name = 'properties that are a list'; Variant = 'list' }
        @{ Name = 'a body that is not an object'; Variant = 'number' }
    ) {
        $path = "$script:RsItem/recoveryPoints/1103801683491530/restore"
        $failure = $null
        switch ($Variant) {
            'none' { $failure = Get-Failure { Invoke-AzureBackupRest -Context $script:Context -Method 'POST' -Path $path } }
            'bare' { $failure = Get-Failure { Invoke-AzureBackupRest -Context $script:Context -Method 'POST' -Path $path -Body @{ recoveryType = 'RestoreDisks' } } }
            'empty-properties' { $failure = Get-Failure { Invoke-AzureBackupRest -Context $script:Context -Method 'POST' -Path $path -Body @{ properties = @{ objectType = 'x' } } } }
            'list' { $failure = Get-Failure { Invoke-AzureBackupRest -Context $script:Context -Method 'POST' -Path $path -Body @{ properties = @(@{ recoveryType = 'RestoreDisks' }) } } }
            'number' { $failure = Get-Failure { Invoke-AzureBackupRest -Context $script:Context -Method 'POST' -Path $path -Body 5 } }
        }
        $failure.FullyQualifiedErrorId | Should -BeExactly 'AzureBackupWriteRefused'
        $failure.Exception.Reason | Should -BeExactly 'restore-type'
        $script:Az.Calls.Count | Should -Be 0
    }

    It 'reads a restore body given as a custom object, as ConvertFrom-Json makes it' {
        $body = '{"properties":{"recoveryType":"AlternateLocation"}}' | ConvertFrom-Json
        $path = "$script:RsItem/recoveryPoints/1103801683491530/restore"
        $failure = Get-Failure { Invoke-AzureBackupRest -Context $script:Context -Method 'POST' -Path $path -Body $body }
        $failure | Should -BeNullOrEmpty
        $script:Az.Calls.Count | Should -Be 1
    }

    It 'does not look at the body of a Backup vault restore: the provider decides what it sends' {
        $failure = Get-Failure { Invoke-AzureBackupRest -Context $script:Context -Method 'POST' -Path "$script:DpInstance/restore" -Body @{ objectType = 'AzureBackupRecoveryPointBasedRestoreRequest' } }
        $failure | Should -BeNullOrEmpty
    }

    It 'sends the body of an allowed POST as the JSON that the caller gave' {
        [void](Invoke-AzureBackupRest -Context $script:Context -Method 'POST' -Path "$script:DpInstance/findRestorableTimeRanges" -Body @{ sourceDataStoreType = 'OperationalStore'; startTime = 'a'; endTime = 'b' })
        $script:Az.Calls[0].Body.sourceDataStoreType | Should -BeExactly 'OperationalStore'
        $script:Az.Calls[0].Body.startTime | Should -BeExactly 'a'
    }

    It 'returns what the wrapper returns' {
        [void](Set-AzRestRoutes -State $script:Az -Route @(@{ Method = 'GET'; Pattern = '/backupJobs$'; Body = @{ value = @(@{ name = 'j1' }) } }))
        $answer = Invoke-AzureBackupRest -Context $script:Context -Method 'GET' -Path "$script:RsVault/backupJobs"
        $answer.value[0].name | Should -BeExactly 'j1'
    }

    Context 'the query parameters' {
        It 'sends a parameter that is not the api-version, as a parameter file and not in the url' {
            [void](Invoke-AzureBackupRest -Context $script:Context -Method 'GET' -Path "$script:RsVault/backupJobs" -UriParameter @{ '$filter' = "operation eq 'Restore'" })
            $script:Az.Calls[0].UriParameter['$filter'] | Should -BeExactly "operation eq 'Restore'"
            $script:Az.Calls[0].Url | Should -Not -Match '\$filter'
        }

        It 'refuses the parameter <Name>, with the reason parameter, before az is started' -ForEach @(
            @{ Name = 'api-version'; Parameters = @{ 'api-version' = '2019-05-13' } }
            @{ Name = 'api-version in capitals'; Parameters = @{ 'API-VERSION' = '2019-05-13' } }
            @{ Name = 'a number as the value'; Parameters = @{ '$top' = 5 } }
            @{ Name = 'a name with an ampersand'; Parameters = @{ 'a&b' = 'x' } }
            @{ Name = 'an empty name'; Parameters = @{ '' = 'x' } }
            @{ Name = 'a value with a line feed'; Parameters = @{ '$filter' = "a`nb" } }
            @{ Name = 'a value of 4097 characters'; Parameters = @{ '$filter' = ('a' * 4097) } }
            @{ Name = 'a value with the control character 0x00'; Parameters = @{ '$filter' = "a$([char]0x00)b" } }
            @{ Name = 'a value with the control character 0x1F'; Parameters = @{ '$filter' = "a$([char]0x1F)b" } }
            @{ Name = 'a value with the control character 0x7F'; Parameters = @{ '$filter' = "a$([char]0x7F)b" } }
            @{ Name = 'a name of 65 characters'; Parameters = @{ ('a' * 65) = 'x' } }
            @{ Name = 'a name that starts with a digit'; Parameters = @{ '1top' = 'x' } }
        ) {
            $failure = Get-Failure { Invoke-AzureBackupRest -Context $script:Context -Method 'GET' -Path "$script:RsVault/backupJobs" -UriParameter $Parameters }
            $failure.FullyQualifiedErrorId | Should -BeExactly 'AzureBackupWriteRefused'
            $failure.Exception.Reason | Should -BeExactly 'parameter'
            $script:Az.Calls.Count | Should -Be 0
        }

        It 'sends the parameter <Name>, as a parameter file and not in the url' -ForEach @(
            @{ Name = 'a value of 4096 characters'; Parameters = @{ '$filter' = ('a' * 4096) } }
            @{ Name = 'a value with a space, the first character above the control characters'; Parameters = @{ '$filter' = 'a b' } }
            @{ Name = 'a value that is one space'; Parameters = @{ '$filter' = ' ' } }
            @{ Name = 'a value with a tilde, the last printable character of ASCII'; Parameters = @{ '$filter' = 'a~b' } }
            @{ Name = 'a name of 64 characters'; Parameters = @{ ('a' * 64) = 'x' } }
            @{ Name = 'a name that starts with a dollar sign and holds a period, an underscore and a hyphen'; Parameters = @{ '$a.b_c-d' = 'x' } }
        ) {
            [void](Invoke-AzureBackupRest -Context $script:Context -Method 'GET' -Path "$script:RsVault/backupJobs" -UriParameter $Parameters)
            $script:Az.Calls.Count | Should -Be 1
            $name = @($Parameters.Keys)[0]
            $script:Az.Calls[0].UriParameter[$name] | Should -BeExactly $Parameters[$name]
            $script:Az.Calls[0].Url | Should -Not -Match ([regex]::Escape($name))
        }
    }

    Context 'the same refusals through the real wrapper, with az itself watched' {
        It 'never starts az for a write, a malformed path or an unknown host' {
            foreach ($case in @(
                    @('DELETE', $script:RsVault), @('PUT', $script:DpInstance), @('PATCH', "$script:RsVault/backupPolicies/DefaultPolicy"),
                    @('POST', "$script:RsItem/backup"), @('GET', 'https://evil.example/subscriptions/x'), @('GET', "$script:RsVault/../x"))) {
                $failure = Get-Failure { Invoke-AzureBackupRest -Context $script:Context -Method $case[0] -Path $case[1] }
                $failure.FullyQualifiedErrorId | Should -BeExactly 'AzureBackupWriteRefused'
            }
            $script:Az.Calls.Count | Should -Be 0
            $script:Az.Violations.Count | Should -Be 0
        }
    }
}

Describe 'the call log' {

    BeforeEach {
        Clear-AzureBackupCallLog
        $script:Az = New-AzRestState
        [void](Set-AzRestRoutes -State $script:Az -Route @(@{ Method = '*'; Pattern = '.*'; Body = @{ value = @() } }))
    }

    It 'keeps method, family and action and nothing else: no body, no url, no name, no token' {
        $body = @{ properties = @{ recoveryType = 'RestoreDisks'; marker = 'body-marker-xyz'; storageAccountId = 'storage-marker-abc' } }
        [void](Invoke-AzureBackupRest -Context $script:Context -Method 'POST' -Path "$script:RsItem/recoveryPoints/1103801683491530/restore" -Body $body -UriParameter @{ '$skipToken' = 'token-marker-123' })
        $entry = (Get-AzureBackupCallLog).Entries[0]
        (@($entry.PSObject.Properties.Name) -join ',') | Should -BeExactly 'method,family,action'
        $text = ConvertTo-Json -InputObject (Get-AzureBackupCallLog) -Depth 6
        foreach ($forbidden in @('body-marker-xyz', 'storage-marker-abc', 'token-marker-123', 'rsv-test-01', 'rg-vault', $script:Sub, 'api-version', 'recoveryPoints', 'subscriptions')) {
            $text | Should -Not -Match ([regex]::Escape($forbidden))
        }
    }

    It 'logs the calls in the order they were sent, with the family of the vault' {
        [void](Invoke-AzureBackupRest -Context $script:Context -Method 'GET' -Path "$script:RsVault/backupJobs")
        [void](Invoke-AzureBackupRest -Context $script:Context -Method 'POST' -Path "$script:DpInstance/validateRestore" -Body @{ a = 1 })
        [void](Invoke-AzureBackupRest -Context $script:Context -Method 'GET' -Path "$script:DpVault/backupInstances")
        $entries = (Get-AzureBackupCallLog).Entries
        $entries.Count | Should -Be 3
        (@($entries | ForEach-Object { "$($_.method) $($_.family) $($_.action)" })) | Should -Be @('GET RecoveryServices read', 'POST DataProtection validate-restore', 'GET DataProtection read')
    }

    It 'logs a call that the service failed, because it was sent' {
        [void](Set-AzRestRoutes -State $script:Az -Route @(@{ Method = 'GET'; Pattern = '/backupJobs$'; Fail = @{ Status = 404; Code = 'ResourceNotFound' } }))
        $failure = Get-Failure { Invoke-AzureBackupRest -Context $script:Context -Method 'GET' -Path "$script:RsVault/backupJobs" }
        $failure.FullyQualifiedErrorId | Should -BeExactly 'ScanAzRestFailed'
        (Get-AzureBackupCallLog).Entries.Count | Should -Be 1
    }

    It 'does not log a refused call' {
        [void](Get-Failure { Invoke-AzureBackupRest -Context $script:Context -Method 'PUT' -Path $script:RsVault })
        (Get-AzureBackupCallLog).Entries.Count | Should -Be 0
        (Get-AzureBackupCallLog).Dropped | Should -Be 0
    }

    It 'keeps the newest 500 entries and counts what it dropped, at 499, 500, 501 and 600 calls' {
        [void](Invoke-AzureBackupRest -Context $script:Context -Method 'POST' -Path "$script:DpInstance/restore" -Body @{ a = 1 })
        for ($index = 1; $index -lt 499; $index++) { [void](Invoke-AzureBackupRest -Context $script:Context -Method 'GET' -Path "$script:RsVault/backupJobs") }
        $log = Get-AzureBackupCallLog
        $log.Entries.Count | Should -Be 499
        $log.Dropped | Should -Be 0
        $log.Limit | Should -Be 500
        [void](Invoke-AzureBackupRest -Context $script:Context -Method 'GET' -Path "$script:RsVault/backupJobs")
        $log = Get-AzureBackupCallLog
        $log.Entries.Count | Should -Be 500
        $log.Dropped | Should -Be 0
        $log.Entries[0].action | Should -BeExactly 'restore' -Because 'at 500 nothing is dropped yet'
        [void](Invoke-AzureBackupRest -Context $script:Context -Method 'GET' -Path "$script:RsVault/backupJobs")
        $log = Get-AzureBackupCallLog
        $log.Entries.Count | Should -Be 500
        $log.Dropped | Should -Be 1
        $log.Entries[0].action | Should -BeExactly 'read' -Because 'the oldest entry is the one that goes'
        for ($index = 0; $index -lt 99; $index++) { [void](Invoke-AzureBackupRest -Context $script:Context -Method 'GET' -Path "$script:RsVault/backupJobs") }
        $log = Get-AzureBackupCallLog
        $log.Entries.Count | Should -Be 500
        $log.Dropped | Should -Be 100
    }

    It 'hands out a copy: changing it changes nothing' {
        [void](Invoke-AzureBackupRest -Context $script:Context -Method 'GET' -Path "$script:RsVault/backupJobs")
        $first = Get-AzureBackupCallLog
        $first.Entries[0].action = 'changed'
        $first.Dropped = 99
        (Get-AzureBackupCallLog).Entries[0].action | Should -BeExactly 'read'
        (Get-AzureBackupCallLog).Dropped | Should -Be 0
    }

    It 'is emptied by Clear-AzureBackupCallLog, the count of dropped entries too' {
        for ($index = 0; $index -lt 502; $index++) { [void](Invoke-AzureBackupRest -Context $script:Context -Method 'GET' -Path "$script:RsVault/backupJobs") }
        (Get-AzureBackupCallLog).Dropped | Should -Be 2
        Clear-AzureBackupCallLog
        (Get-AzureBackupCallLog).Entries.Count | Should -Be 0
        (Get-AzureBackupCallLog).Dropped | Should -Be 0
    }

    It 'logs the calls of the twin door too, as a read or a write of the family of the resource' {
        [void](Invoke-TwinResourceRest -Context $script:Context -Method 'GET' -Path "/subscriptions/$script:Sub/resourceGroups/rg-forge-dt-test/providers/Microsoft.Compute/disks")
        [void](Invoke-TwinResourceRest -Context $script:Context -Method 'PUT' -Path "/subscriptions/$script:Sub/resourceGroups/rg-forge-dt-test/providers/Microsoft.Network/networkInterfaces/nic-1" -Body @{ location = 'westus' })
        $entries = (Get-AzureBackupCallLog).Entries
        (@($entries | ForEach-Object { "$($_.method) $($_.family) $($_.action)" })) | Should -Be @('GET Compute read', 'PUT Network write')
    }
}

Describe 'AzureBackupThrottled, the typed throttle error' {

    BeforeEach {
        Clear-AzureBackupCallLog
        $script:Az = New-AzRestState
        [void](Set-AzRestRoutes -State $script:Az -Route @(@{ Method = '*'; Pattern = '.*'; Body = @{ value = @() } }))
    }

    Context 'through the real wrapper and a failing az' {
        It 'maps <Name>: <Mapped>' -ForEach $script:ThrottleCase {
            [void](Set-AzRestRoutes -State $script:Az -Route @(@{ Method = 'GET'; Pattern = '/backupJobs$'; Fail = @{ Status = $Status; Code = $Code; Inner = $Inner } }))
            $failure = Get-Failure { Invoke-AzureBackupRest -Context $script:Context -Method 'GET' -Path "$script:RsVault/backupJobs" }
            $failure | Should -Not -BeNullOrEmpty
            if ($Mapped) {
                $failure.FullyQualifiedErrorId | Should -BeExactly 'AzureBackupThrottled'
                $failure.Exception.GetType().Name | Should -BeExactly 'AzureBackupThrottled'
                $failure.Exception.Reason | Should -BeExactly $Reason
            }
            else {
                $failure.FullyQualifiedErrorId | Should -BeExactly 'ScanAzRestFailed'
            }
        }
    }

    Context 'through an injected failure, so that any shape of the code can be tried' {
        It 'maps <Name>: <Mapped>, and keeps the status, the service code and a message that repeats neither' -ForEach $script:ThrottleCase {
            $original = [ScanAzRestFailed]::new(1, $Status, $Code, [string[]]$Inner, 'original message')
            $record = [System.Management.Automation.ErrorRecord]::new($original, 'ScanAzRestFailed', [System.Management.Automation.ErrorCategory]::InvalidOperation, $null)
            Mock Invoke-ScanAzRest -ModuleName AzureBackupRest -MockWith ({ throw $record }.GetNewClosure())
            $failure = Get-Failure { Invoke-AzureBackupRest -Context $script:Context -Method 'GET' -Path "$script:RsVault/backupJobs" }
            if ($Mapped) {
                $failure.FullyQualifiedErrorId | Should -BeExactly 'AzureBackupThrottled'
                $failure.Exception.Reason | Should -BeExactly $Reason
                if ($null -eq $Status) { $failure.Exception.StatusCode | Should -BeNullOrEmpty } else { $failure.Exception.StatusCode | Should -Be $Status }
                $failure.Exception.ServiceErrorCode | Should -BeExactly $Code
                $failure.Exception.Message | Should -Not -Match 'original message'
                if ($Code.Length -gt 0) { $failure.Exception.Message | Should -Not -Match ([regex]::Escape($Code)) }
            }
            else {
                $failure.FullyQualifiedErrorId | Should -BeExactly 'ScanAzRestFailed'
                [object]::ReferenceEquals($failure.Exception, $original) | Should -BeTrue -Because 'every other failure passes through unchanged'
            }
        }

        It 'passes a failure that is not the wrapper''s through unchanged, even when its text names a throttle' {
            $foreign = [System.InvalidOperationException]::new('429 UserErrorBackupOperationInProgress')
            Mock Invoke-ScanAzRest -ModuleName AzureBackupRest -MockWith ({ throw $foreign }.GetNewClosure())
            $failure = Get-Failure { Invoke-AzureBackupRest -Context $script:Context -Method 'GET' -Path "$script:RsVault/backupJobs" }
            [object]::ReferenceEquals($failure.Exception, $foreign) | Should -BeTrue
        }

        It 'maps the failure of a POST action in the same way' {
            $record = [System.Management.Automation.ErrorRecord]::new([ScanAzRestFailed]::new(1, 429, 'x', [string[]]@(), 'm'), 'ScanAzRestFailed', [System.Management.Automation.ErrorCategory]::InvalidOperation, $null)
            Mock Invoke-ScanAzRest -ModuleName AzureBackupRest -MockWith ({ throw $record }.GetNewClosure())
            $failure = Get-Failure { Invoke-AzureBackupRest -Context $script:Context -Method 'POST' -Path "$script:DpInstance/restore" -Body @{ a = 1 } }
            $failure.FullyQualifiedErrorId | Should -BeExactly 'AzureBackupThrottled'
        }

        It 'does not map a failure of the twin door: only the Backup door raises the typed error' {
            $record = [System.Management.Automation.ErrorRecord]::new([ScanAzRestFailed]::new(1, 429, 'x', [string[]]@(), 'm'), 'ScanAzRestFailed', [System.Management.Automation.ErrorCategory]::InvalidOperation, $null)
            Mock Invoke-ScanAzRest -ModuleName AzureBackupRest -MockWith ({ throw $record }.GetNewClosure())
            $failure = Get-Failure { Invoke-TwinResourceRest -Context $script:Context -Method 'GET' -Path "/subscriptions/$script:Sub/resourceGroups/rg-forge-dt-test/providers/Microsoft.Compute/disks" }
            $failure.FullyQualifiedErrorId | Should -BeExactly 'ScanAzRestFailed'
        }

        It 'gives the typed throttle error the category LimitsExceeded, for a throttle and for an operation in progress' -ForEach @(
            @{ Status = 429; Code = 'TooManyRequests' }
            @{ Status = 409; Code = 'UserErrorBackupOperationInProgress' }
        ) {
            $record = [System.Management.Automation.ErrorRecord]::new([ScanAzRestFailed]::new(1, $Status, $Code, [string[]]@(), 'm'), 'ScanAzRestFailed', [System.Management.Automation.ErrorCategory]::InvalidOperation, $null)
            Mock Invoke-ScanAzRest -ModuleName AzureBackupRest -MockWith ({ throw $record }.GetNewClosure())
            $failure = Get-Failure { Invoke-AzureBackupRest -Context $script:Context -Method 'GET' -Path "$script:RsVault/backupJobs" }
            $failure.FullyQualifiedErrorId | Should -BeExactly 'AzureBackupThrottled'
            $failure.CategoryInfo.Category | Should -BeExactly 'LimitsExceeded'
        }
    }
}

Describe 'Test-TwinResourceRequest and Invoke-TwinResourceRest, the twin-side door' {

    BeforeEach {
        Clear-AzureBackupCallLog
        $script:Az = New-AzRestState
        [void](Set-AzRestRoutes -State $script:Az -Route @(@{ Method = '*'; Pattern = '.*'; Body = @{ value = @() } }))
    }

    It 'classifies <Name> as allowed' -ForEach $script:TwinAllowedCase {
        $decision = Test-TwinResourceRequest -Context $script:Context -Method $Method -Path $Path
        $decision.Allowed | Should -BeTrue
        $decision.Reason | Should -BeNullOrEmpty
        $decision.Family | Should -BeExactly $Family
        $decision.Action | Should -BeExactly $Action
        $decision.ApiFamily | Should -BeExactly $ApiFamily
    }

    It 'classifies <Name> as refused with the reason <Reason>' -ForEach $script:TwinRefusedCase {
        $decision = Test-TwinResourceRequest -Context $script:Context -Method $Method -Path $Path
        $decision.Allowed | Should -BeFalse
        $decision.Reason | Should -BeExactly $Reason
    }

    It 'sends <Name> once, with the api-version of its family' -ForEach $script:TwinAllowedCase {
        if ($Method -ceq 'GET') { [void](Invoke-TwinResourceRest -Context $script:Context -Method $Method -Path $Path) }
        else { [void](Invoke-TwinResourceRest -Context $script:Context -Method $Method -Path $Path -Body @{ location = 'westus' }) }
        $script:Az.Calls.Count | Should -Be 1
        $script:Az.Calls[0].Method | Should -BeExactly $Method
        $script:Az.Calls[0].Path | Should -BeExactly $Path
        $script:Az.Calls[0].ApiVersion | Should -BeExactly (Get-AzureBackupApiVersion -Family $ApiFamily)
    }

    It 'refuses <Name> with TwinWriteRefused (<Reason>), with and without a body, before az is started' -ForEach $script:TwinRefusedCase {
        foreach ($variant in @('no body', 'a body')) {
            $failure = $null
            if ($variant -ceq 'a body') { $failure = Get-Failure { Invoke-TwinResourceRest -Context $script:Context -Method $Method -Path $Path -Body @{ location = 'westus' } } }
            else { $failure = Get-Failure { Invoke-TwinResourceRest -Context $script:Context -Method $Method -Path $Path } }
            $failure | Should -Not -BeNullOrEmpty -Because "the call with $variant was not refused"
            $failure.FullyQualifiedErrorId | Should -BeExactly 'TwinWriteRefused' -Because "the call with $variant"
            $failure.Exception.GetType().Name | Should -BeExactly 'TwinWriteRefused'
            $failure.Exception.Reason | Should -BeExactly $Reason -Because "the call with $variant"
        }
        $script:Az.Calls.Count | Should -Be 0
        $script:Az.Violations.Count | Should -Be 0
        (Get-AzureBackupCallLog).Entries.Count | Should -Be 0
    }

    It 'never sends a removal, whichever resource it names' {
        foreach ($path in @("/subscriptions/$script:Sub/resourceGroups/rg-forge-dt-test/providers/Microsoft.Compute/disks/disk-1", "/subscriptions/$script:Sub/resourceGroups/rg-forge-dt-test")) {
            $failure = Get-Failure { Invoke-TwinResourceRest -Context $script:Context -Method 'DELETE' -Path $path }
            $failure.Exception.Reason | Should -BeExactly 'method'
        }
        @($script:Az.Calls | Where-Object { $_.Method -ceq 'DELETE' }).Count | Should -Be 0
    }

    It 'gives every refusal the category PermissionDenied and the id of its typed error, in both doors' {
        $backup = Get-Failure { Invoke-AzureBackupRest -Context $script:Context -Method 'PUT' -Path $script:RsVault -Body @{ a = 1 } }
        $backup.CategoryInfo.Category | Should -BeExactly 'PermissionDenied'
        $backup.FullyQualifiedErrorId | Should -BeExactly 'AzureBackupWriteRefused'
        $twin = Get-Failure { Invoke-TwinResourceRest -Context $script:Context -Method 'DELETE' -Path "/subscriptions/$script:Sub/resourceGroups/rg-forge-dt-test" }
        $twin.CategoryInfo.Category | Should -BeExactly 'PermissionDenied'
        $twin.FullyQualifiedErrorId | Should -BeExactly 'TwinWriteRefused'
    }

    It 'words the refusal of <Name> so that it says "<Fragment>" in these letters, and repeats no word of the path (RB02)' -ForEach $script:TwinPathSentenceCase {
        $failure = Get-Failure { Invoke-TwinResourceRest -Context $script:Context -Method $Method -Path $Path }
        $failure | Should -Not -BeNullOrEmpty -Because 'the call was not refused'
        $failure.FullyQualifiedErrorId | Should -BeExactly 'TwinWriteRefused'
        $failure.Exception.Reason | Should -BeExactly 'path'
        $failure.Exception.Message | Should -MatchExactly ([regex]::Escape($Fragment)) -Because 'the sentence of the reason path is what an operator reads, and it says both that a path may be malformed and that it may name a secret'
        $repeated = @(Get-RepeatedPathWord -Message $failure.Exception.Message -Path $Path)
        $repeated.Count | Should -Be 0 -Because "a refusal never repeats the path or a word of it, and this one holds: $($repeated -join ' | ')"
        $script:Az.Calls.Count | Should -Be 0
    }

    It 'sends the body of a write as the JSON that the caller gave' {
        [void](Invoke-TwinResourceRest -Context $script:Context -Method 'PATCH' -Path "/subscriptions/$script:Sub/resourceGroups/rg-forge-dt-test/providers/Microsoft.Compute/disks/disk-1" -Body @{ tags = @{ drillId = 'dr-1' } })
        $script:Az.Calls[0].Body.tags.drillId | Should -BeExactly 'dr-1'
    }

    It 'accepts the full Resource Manager url and sends only its path' {
        [void](Invoke-TwinResourceRest -Context $script:Context -Method 'GET' -Path "https://management.azure.com/subscriptions/$script:Sub/resourceGroups/rg-forge-dt-test")
        $script:Az.Calls[0].Path | Should -BeExactly "/subscriptions/$script:Sub/resourceGroups/rg-forge-dt-test"
    }

    It 'refuses a query parameter named api-version and one that is not text' {
        foreach ($parameters in @(@{ 'api-version' = '2019-05-13' }, @{ '$top' = 5 })) {
            $failure = Get-Failure { Invoke-TwinResourceRest -Context $script:Context -Method 'GET' -Path "/subscriptions/$script:Sub/resourceGroups/rg-forge-dt-test/providers/Microsoft.Compute/disks" -UriParameter $parameters }
            $failure.FullyQualifiedErrorId | Should -BeExactly 'TwinWriteRefused'
            $failure.Exception.Reason | Should -BeExactly 'parameter'
        }
        $script:Az.Calls.Count | Should -Be 0
    }

    It 'refuses a read that carries a body, with the reason body, before az is started' {
        $failure = Get-Failure { Invoke-TwinResourceRest -Context $script:Context -Method 'GET' -Path "/subscriptions/$script:Sub/resourceGroups/rg-forge-dt-test/providers/Microsoft.Compute/disks" -Body @{ a = 1 } }
        $failure.FullyQualifiedErrorId | Should -BeExactly 'TwinWriteRefused'
        $failure.Exception.Reason | Should -BeExactly 'body'
        $script:Az.Calls.Count | Should -Be 0
        (Get-AzureBackupCallLog).Entries.Count | Should -Be 0
    }

    Context 'the context' {
        It 'refuses every write of a context that holds no twin, and still allows a read' {
            $bare = [pscustomobject]@{ RunId = 'dr-1'; SourceCellRg = 'rg-forge-cell-src' }
            $failure = Get-Failure { Invoke-TwinResourceRest -Context $bare -Method 'PUT' -Path "/subscriptions/$script:Sub/resourceGroups/rg-forge-dt-test/providers/Microsoft.Compute/disks/d" -Body @{ a = 1 } }
            $failure.FullyQualifiedErrorId | Should -BeExactly 'TwinWriteRefused'
            $failure.Exception.Reason | Should -BeExactly 'context'
            [void](Invoke-TwinResourceRest -Context $bare -Method 'GET' -Path "/subscriptions/$script:Sub/resourceGroups/rg-forge-dt-test/providers/Microsoft.Compute/disks")
            $script:Az.Calls.Count | Should -Be 1
        }

        It 'refuses every write of a context whose twin subscription or group is blank' {
            foreach ($twin in @(
                    [pscustomobject]@{ SubscriptionId = ''; ResourceGroup = 'rg-forge-dt-test' },
                    [pscustomobject]@{ SubscriptionId = $script:Sub; ResourceGroup = '' },
                    [pscustomobject]@{ SubscriptionId = $script:Sub })) {
                $weak = [pscustomobject]@{ RunId = 'dr-1'; SourceCellRg = 'rg-forge-cell-src'; Twin = $twin }
                $failure = Get-Failure { Invoke-TwinResourceRest -Context $weak -Method 'PUT' -Path "/subscriptions/$script:Sub/resourceGroups/rg-forge-dt-test/providers/Microsoft.Compute/disks/d" -Body @{ a = 1 } }
                $failure.FullyQualifiedErrorId | Should -BeExactly 'TwinWriteRefused'
                $failure.Exception.Reason | Should -BeExactly 'context'
            }
            $script:Az.Calls.Count | Should -Be 0
        }

        It 'refuses every write of a context whose source group is <Name>, with the reason context, and still allows a read' -ForEach @(
            @{ Name = 'empty'; Source = '' }
            @{ Name = 'null'; Source = $null }
            @{ Name = 'white space'; Source = '   ' }
            @{ Name = 'a tab'; Source = "`t" }
        ) {
            $path = "/subscriptions/$script:Sub/resourceGroups/rg-forge-dt-test/providers/Microsoft.Compute/disks"
            $weak = [pscustomobject]@{ RunId = 'dr-1'; SourceCellRg = $Source; Twin = [pscustomobject]@{ SubscriptionId = $script:Sub; ResourceGroup = 'rg-forge-dt-test' } }
            $failure = Get-Failure { Invoke-TwinResourceRest -Context $weak -Method 'PUT' -Path "$path/d" -Body @{ a = 1 } }
            $failure.FullyQualifiedErrorId | Should -BeExactly 'TwinWriteRefused'
            $failure.Exception.Reason | Should -BeExactly 'context'
            $script:Az.Calls.Count | Should -Be 0
            [void](Invoke-TwinResourceRest -Context $weak -Method 'GET' -Path $path)
            $script:Az.Calls.Count | Should -Be 1
        }

        It 'refuses every write of a context that has no source group at all, with the reason context' {
            $path = "/subscriptions/$script:Sub/resourceGroups/rg-forge-dt-test/providers/Microsoft.Compute/disks/d"
            $weak = [pscustomobject]@{ RunId = 'dr-1'; Twin = [pscustomobject]@{ SubscriptionId = $script:Sub; ResourceGroup = 'rg-forge-dt-test' } }
            $failure = Get-Failure { Invoke-TwinResourceRest -Context $weak -Method 'PUT' -Path $path -Body @{ a = 1 } }
            $failure.FullyQualifiedErrorId | Should -BeExactly 'TwinWriteRefused'
            $failure.Exception.Reason | Should -BeExactly 'context'
            $script:Az.Calls.Count | Should -Be 0
        }

        It 'refuses every write when the twin group of the context is the source group, with the guard of the pipeline, and still allows a read' {
            $same = [pscustomobject]@{ RunId = 'dr-1'; SourceCellRg = 'rg-forge-same'; Twin = [pscustomobject]@{ SubscriptionId = $script:Sub; ResourceGroup = 'RG-FORGE-SAME' } }
            $path = "/subscriptions/$script:Sub/resourceGroups/rg-forge-same/providers/Microsoft.Compute/disks/d"
            $failure = Get-Failure { Invoke-TwinResourceRest -Context $same -Method 'PUT' -Path $path -Body @{ a = 1 } }
            $failure.FullyQualifiedErrorId | Should -BeExactly 'TwinWriteRefused'
            $failure.Exception.Reason | Should -BeExactly 'source-group'
            $script:Az.Calls.Count | Should -Be 0
            [void](Invoke-TwinResourceRest -Context $same -Method 'GET' -Path $path)
            $script:Az.Calls.Count | Should -Be 1
        }

        It 'refuses every write when the source group of the context is the twin group with a space around it, because the guard of the pipeline trims' {
            $path = "/subscriptions/$script:Sub/resourceGroups/rg-forge-same/providers/Microsoft.Compute/disks/d"
            foreach ($source in @('rg-forge-same ', ' rg-forge-same', "`trg-forge-same")) {
                $padded = [pscustomobject]@{ RunId = 'dr-1'; SourceCellRg = $source; Twin = [pscustomobject]@{ SubscriptionId = $script:Sub; ResourceGroup = 'rg-forge-same' } }
                $failure = Get-Failure { Invoke-TwinResourceRest -Context $padded -Method 'PUT' -Path $path -Body @{ a = 1 } }
                $failure.FullyQualifiedErrorId | Should -BeExactly 'TwinWriteRefused'
                $failure.Exception.Reason | Should -BeExactly 'source-group'
            }
            $script:Az.Calls.Count | Should -Be 0
        }

        It 'compares the subscription of the twin without regard to letter case, as Azure does' {
            $upper = [pscustomobject]@{ RunId = 'dr-1'; SourceCellRg = 'rg-forge-cell-src'; Twin = [pscustomobject]@{ SubscriptionId = '00000000-0000-0000-0000-00000000000A'; ResourceGroup = 'rg-forge-dt-test' } }
            $failure = Get-Failure { Invoke-TwinResourceRest -Context $upper -Method 'PUT' -Path '/subscriptions/00000000-0000-0000-0000-00000000000a/resourceGroups/rg-forge-dt-test/providers/Microsoft.Compute/disks/d' -Body @{ a = 1 } }
            $failure | Should -BeNullOrEmpty
        }

        It 'is given the context of New-StageContext and reads Twin from it' {
            $script:Context.Twin.ResourceGroup | Should -BeExactly 'rg-forge-dt-test'
            $script:Context.SourceCellRg | Should -BeExactly 'rg-forge-cell-src'
            $script:Context.Twin.SubscriptionId | Should -BeExactly $script:Sub
        }
    }
}

Describe 'ConvertTo-RestoreRecoveryPoint' {

    BeforeAll {
        $script:C203Schema = Get-Content -LiteralPath (Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'schema' 'restore-provider-result.schema.json') -Raw | ConvertFrom-Json
        $script:RecoveryPointSchema = ConvertTo-Json -InputObject ([ordered]@{ '$schema' = 'https://json-schema.org/draft/2020-12/schema'; '$defs' = $script:C203Schema.'$defs'; '$ref' = '#/$defs/recoveryPoint' }) -Depth 30

        function Test-RecoveryPointSchema {
            param([Parameter(Mandatory)][object]$Point)
            $json = ConvertTo-Json -InputObject $Point -Depth 10 -Compress
            $messages = $null
            $valid = $json | Test-Json -Schema $script:RecoveryPointSchema -ErrorAction SilentlyContinue -ErrorVariable messages
            [pscustomobject]@{ Valid = [bool]$valid; Message = (@($messages | ForEach-Object { $_.Exception.Message }) -join '; ') }
        }

        function New-VmPoint {
            [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
            param(
                [object]$Tier = @(@{ type = 'InstantRP'; status = 'Valid' }, @{ type = 'HardenedRP'; status = 'Valid' }),
                [object]$Consistency = 'CrashConsistent',
                [object]$Time = '2026-11-03T14:09:19.4822901Z',
                [string]$Id = "$script:RsItem/recoveryPoints/1103801683491530",
                [switch]$NoTier,
                [hashtable]$Extra = @{}
            )
            $properties = [ordered]@{ objectType = 'IaasVMRecoveryPoint'; osType = 'Linux'; virtualMachineSize = 'Standard_B1s'; isSourceVMEncrypted = $false; isManagedVirtualMachine = $true; sourceVMStorageType = 'NormalStorage'; zones = @('1') }
            if ($null -ne $Time) { $properties['recoveryPointTime'] = $Time }
            if (-not $NoTier) { $properties['recoveryPointTierDetails'] = $Tier }
            if ($null -ne $Consistency) { $properties['recoveryPointType'] = $Consistency }
            foreach ($key in $Extra.Keys) { $properties[$key] = $Extra[$key] }
            $point = [ordered]@{ id = $Id; name = '1103801683491530'; type = 'Microsoft.RecoveryServices/vaults/backupFabrics/protectionContainers/protectedItems/recoveryPoints'; properties = $properties }
            ConvertFrom-Json -InputObject (ConvertTo-Json -InputObject $point -Depth 10)
        }

        function New-DataProtectionPoint {
            [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
            param([object]$Store = @(@{ type = 'OperationalStore'; state = 'COMMITTED' }, @{ type = 'VaultStore'; state = 'COMMITTED' }), [string]$Type = 'Incremental')
            $properties = [ordered]@{ objectType = 'AzureBackupDiscreteRecoveryPoint'; recoveryPointTime = '2026-11-03T14:09:19.4822901Z'; recoveryPointType = $Type; recoveryPointDataStoresDetails = $Store }
            ConvertFrom-Json -InputObject (ConvertTo-Json -InputObject ([ordered]@{ id = "$script:DpInstance/recoveryPoints/rp-0001"; name = 'rp-0001'; properties = $properties }) -Depth 10)
        }

        function New-FilePoint {
            [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
            param([object]$Tier = $null)
            $properties = [ordered]@{ objectType = 'AzureFileShareRecoveryPoint'; recoveryPointTime = '2026-11-03T14:09:19.4822901Z'; recoveryPointType = 'FileSystemConsistent'; recoveryPointSizeInGB = 5; fileShareSnapshotUri = 'https://account.file.core.windows.net/share?sharesnapshot=2026' }
            if ($null -ne $Tier) { $properties['recoveryPointTierDetails'] = $Tier }
            $itemId = "$script:RsVault/backupFabrics/Azure/protectionContainers/StorageContainer;storage;rg-src;account/protectedItems/AzureFileShare;share"
            ConvertFrom-Json -InputObject (ConvertTo-Json -InputObject ([ordered]@{ id = "$itemId/recoveryPoints/9001"; name = '9001'; properties = $properties }) -Depth 10)
        }
    }

    Context 'the tier of a Recovery Services point' {
        It 'reads <Name> as <Tier> (<Native>)' -ForEach @(
            @{ Name = 'a point with a Valid InstantRP and a Valid HardenedRP'; Entries = @(@{ type = 'InstantRP'; status = 'Valid' }, @{ type = 'HardenedRP'; status = 'Valid' }); Tier = 'snapshot'; Native = 'InstantRP' }
            @{ Name = 'the same entries in the other order, because the order is never read'; Entries = @(@{ type = 'HardenedRP'; status = 'Valid' }, @{ type = 'InstantRP'; status = 'Valid' }); Tier = 'snapshot'; Native = 'InstantRP' }
            @{ Name = 'a point whose snapshot was Deleted and whose vault copy is Valid'; Entries = @(@{ type = 'InstantRP'; status = 'Deleted' }, @{ type = 'HardenedRP'; status = 'Valid' }); Tier = 'vault'; Native = 'HardenedRP' }
            @{ Name = 'a point whose vault copy was Deleted and whose snapshot is Valid'; Entries = @(@{ type = 'InstantRP'; status = 'Valid' }, @{ type = 'HardenedRP'; status = 'Deleted' }); Tier = 'snapshot'; Native = 'InstantRP' }
            @{ Name = 'a point with only a Valid snapshot'; Entries = @(@{ type = 'InstantRP'; status = 'Valid' }); Tier = 'snapshot'; Native = 'InstantRP' }
            @{ Name = 'a point with only a Valid vault copy'; Entries = @(@{ type = 'HardenedRP'; status = 'Valid' }); Tier = 'vault'; Native = 'HardenedRP' }
            @{ Name = 'a point with a Rehydrated snapshot entry and a Valid vault copy'; Entries = @(@{ type = 'InstantRP'; status = 'Rehydrated' }, @{ type = 'HardenedRP'; status = 'Valid' }); Tier = 'vault'; Native = 'HardenedRP' }
            @{ Name = 'a point with a Valid archive copy and a Valid vault copy'; Entries = @(@{ type = 'ArchivedRP'; status = 'Valid' }, @{ type = 'HardenedRP'; status = 'Valid' }); Tier = 'vault'; Native = 'HardenedRP' }
            @{ Name = 'a point with a Valid archive copy and a Valid snapshot'; Entries = @(@{ type = 'ArchivedRP'; status = 'Valid' }, @{ type = 'InstantRP'; status = 'Valid' }); Tier = 'snapshot'; Native = 'InstantRP' }
            @{ Name = 'a point with a Deleted and a Valid entry of the same tier'; Entries = @(@{ type = 'InstantRP'; status = 'Deleted' }, @{ type = 'InstantRP'; status = 'Valid' }); Tier = 'snapshot'; Native = 'InstantRP' }
            @{ Name = 'a point with an entry that is not an object, and a Valid vault copy'; Entries = @('InstantRP', @{ type = 'HardenedRP'; status = 'Valid' }); Tier = 'vault'; Native = 'HardenedRP' }
            @{ Name = 'a point with an entry that has no status, and a Valid vault copy'; Entries = @(@{ type = 'InstantRP' }, @{ type = 'HardenedRP'; status = 'Valid' }); Tier = 'vault'; Native = 'HardenedRP' }
            @{ Name = 'a point with a Valid entry of a type that this module does not know'; Entries = @(@{ type = 'IASnapshotRP'; status = 'Valid' }); Tier = 'unknown'; Native = 'IASnapshotRP' }
            @{ Name = 'a point with an unknown Valid type and a Valid vault copy'; Entries = @(@{ type = 'IASnapshotRP'; status = 'Valid' }, @{ type = 'HardenedRP'; status = 'Valid' }); Tier = 'vault'; Native = 'HardenedRP' }
            @{ Name = 'a point with a snapshot type in another letter case'; Entries = @(@{ type = 'instantrp'; status = 'Valid' }); Tier = 'unknown'; Native = 'instantrp' }
            @{ Name = 'a point with a snapshot type that holds a zero-width space'; Entries = @(@{ type = ('InstantRP' + [string][char]0x200B); status = 'Valid' }); Tier = 'unknown'; Native = '' }
        ) {
            $point = New-VmPoint -Tier $Entries
            $result = @(ConvertTo-RestoreRecoveryPoint -Point $point)
            $result.Count | Should -Be 1
            $result[0].recoveryPoint.tier | Should -BeExactly $Tier
            if ($Native.Length -gt 0) { $result[0].recoveryPoint.tierNative | Should -BeExactly $Native }
            else { $result[0].recoveryPoint.PSObject.Properties['tierNative'] | Should -BeNullOrEmpty }
            (Test-RecoveryPointSchema -Point $result[0].recoveryPoint).Valid | Should -BeTrue -Because (Test-RecoveryPointSchema -Point $result[0].recoveryPoint).Message
        }

        It 'excludes <Name>' -ForEach @(
            @{ Name = 'a point with only a Valid archive copy'; Entries = @(@{ type = 'ArchivedRP'; status = 'Valid' }) }
            @{ Name = 'a point whose every entry is Deleted'; Entries = @(@{ type = 'InstantRP'; status = 'Deleted' }, @{ type = 'HardenedRP'; status = 'Deleted' }) }
            @{ Name = 'a point with an empty list of entries'; Entries = @() }
            @{ Name = 'a point whose only snapshot entry says valid in lower case'; Entries = @(@{ type = 'InstantRP'; status = 'valid' }) }
            @{ Name = 'a point whose only snapshot entry says VALID'; Entries = @(@{ type = 'InstantRP'; status = 'VALID' }) }
            @{ Name = 'a point whose only snapshot entry says Valid with a trailing space'; Entries = @(@{ type = 'InstantRP'; status = 'Valid ' }) }
            @{ Name = 'a point whose only snapshot entry says Valid with a zero-width space'; Entries = @(@{ type = 'InstantRP'; status = ('Valid' + [string][char]0x200B) }) }
            @{ Name = 'a point whose only snapshot entry says Valid with a soft hyphen inside'; Entries = @(@{ type = 'InstantRP'; status = ('Va' + [string][char]0xAD + 'lid') }) }
            @{ Name = 'a point whose snapshot entry is Rehydrated'; Entries = @(@{ type = 'InstantRP'; status = 'Rehydrated' }) }
            @{ Name = 'a point whose snapshot entry is Invalid'; Entries = @(@{ type = 'InstantRP'; status = 'Invalid' }) }
            @{ Name = 'a point whose tier entries are a text and not a list'; Entries = 'InstantRP' }
            @{ Name = 'a point whose tier entries are one object and not a list'; Entries = @{ type = 'InstantRP'; status = 'Valid' } }
            @{ Name = 'a point whose tier entries are a number'; Entries = 5 }
            @{ Name = 'a point whose tier entries are the value true'; Entries = $true }
        ) {
            @(ConvertTo-RestoreRecoveryPoint -Point (New-VmPoint -Tier $Entries)).Count | Should -Be 0
        }

        It 'keeps a point with no tier entries at all, with the tier unknown and no native word' {
            $result = @(ConvertTo-RestoreRecoveryPoint -Point (New-VmPoint -NoTier))
            $result.Count | Should -Be 1
            $result[0].recoveryPoint.tier | Should -BeExactly 'unknown'
            $result[0].recoveryPoint.PSObject.Properties['tierNative'] | Should -BeNullOrEmpty
        }

        It 'keeps every entry it read in tiers, in the order of the service' {
            $result = @(ConvertTo-RestoreRecoveryPoint -Point (New-VmPoint -Tier @(@{ type = 'HardenedRP'; status = 'Valid' }, @{ type = 'InstantRP'; status = 'Deleted' })))
            @($result[0].tiers | ForEach-Object { "$($_.type)=$($_.status)" }) | Should -Be @('HardenedRP=Valid', 'InstantRP=Deleted')
        }
    }

    Context 'the consistency of a point' {
        It 'reads <Name> as <Expected>' -ForEach @(
            @{ Name = 'CrashConsistent'; Value = 'CrashConsistent'; Expected = 'crash' }
            @{ Name = 'AppConsistent'; Value = 'AppConsistent'; Expected = 'application' }
            @{ Name = 'FileSystemConsistent'; Value = 'FileSystemConsistent'; Expected = 'file-system' }
            @{ Name = 'ApplicationConsistent'; Value = 'ApplicationConsistent'; Expected = 'unknown' }
            @{ Name = 'crashconsistent in lower case'; Value = 'crashconsistent'; Expected = 'unknown' }
            @{ Name = 'APPCONSISTENT in capitals'; Value = 'APPCONSISTENT'; Expected = 'unknown' }
            @{ Name = 'CrashConsistent with a zero-width space'; Value = ('CrashConsistent' + [string][char]0x200B); Expected = 'unknown' }
            @{ Name = 'AppConsistent with a soft hyphen inside'; Value = ('App' + [string][char]0xAD + 'Consistent'); Expected = 'unknown' }
            @{ Name = 'FileSystemConsistent with a trailing space'; Value = 'FileSystemConsistent '; Expected = 'unknown' }
            @{ Name = 'an empty word'; Value = ''; Expected = 'unknown' }
            @{ Name = 'Incremental'; Value = 'Incremental'; Expected = 'unknown' }
            @{ Name = 'a number'; Value = 5; Expected = 'unknown' }
            @{ Name = 'a list that holds CrashConsistent'; Value = @('CrashConsistent'); Expected = 'unknown' }
        ) {
            $result = @(ConvertTo-RestoreRecoveryPoint -Point (New-VmPoint -Consistency $Value))
            $result.Count | Should -Be 1
            $result[0].recoveryPoint.consistency | Should -BeExactly $Expected
        }

        It 'reads a point that names no consistency as unknown' {
            @(ConvertTo-RestoreRecoveryPoint -Point (New-VmPoint -Consistency $null))[0].recoveryPoint.consistency | Should -BeExactly 'unknown'
        }
    }

    Context 'the time of a point' {
        It 'writes <Name> as the UTC instant <Expected>' -ForEach @(
            @{ Name = 'a UTC time that ConvertFrom-Json made a date'; Time = '2026-11-03T14:09:19.4822901Z'; Expected = '2026-11-03T14:09:19.4822901Z' }
            @{ Name = 'a UTC time with no fraction'; Time = '2026-11-03T14:09:19Z'; Expected = '2026-11-03T14:09:19.0000000Z' }
            @{ Name = 'a time with an offset, which ConvertFrom-Json turns into local time'; Time = '2026-11-03T16:09:19.4822901+02:00'; Expected = '2026-11-03T14:09:19.4822901Z' }
            @{ Name = 'a time with a negative offset'; Time = '2026-11-03T06:09:19.4822901-08:00'; Expected = '2026-11-03T14:09:19.4822901Z' }
            @{ Name = 'a time with an offset of zero'; Time = '2026-11-03T14:09:19.4822901+00:00'; Expected = '2026-11-03T14:09:19.4822901Z' }
        ) {
            $result = @(ConvertTo-RestoreRecoveryPoint -Point (New-VmPoint -Time $Time))
            $result.Count | Should -Be 1
            $result[0].recoveryPoint.createdAt | Should -BeExactly $Expected
            $result[0].createdAtUtc.Kind | Should -Be ([System.DateTimeKind]::Utc)
            $result[0].createdAtUtc.ToString('o', [cultureinfo]::InvariantCulture) | Should -BeExactly $Expected
        }

        It 'excludes a point whose time is <Name>' -ForEach @(
            @{ Name = 'a time with no zone, which ConvertFrom-Json reads as a date of unspecified kind'; Time = '2026-11-03T14:09:19' }
            @{ Name = 'a time with eight fractional digits, which stays text'; Time = '2026-11-03T14:09:19.48229011Z' }
            @{ Name = 'a time with a space for the T, which stays text'; Time = '2026-11-03 14:09:19Z' }
            @{ Name = 'a word'; Time = 'yesterday' }
            @{ Name = 'a day that does not exist'; Time = '2026-02-30T14:09:19Z' }
            @{ Name = 'a number'; Time = 5 }
            @{ Name = 'an empty text'; Time = '' }
        ) {
            @(ConvertTo-RestoreRecoveryPoint -Point (New-VmPoint -Time $Time)).Count | Should -Be 0
        }

        It 'excludes a point that has no time' {
            @(ConvertTo-RestoreRecoveryPoint -Point (New-VmPoint -Time $null)).Count | Should -Be 0
        }

        It 'reads a time that was already a UTC date, a local date and a date offset alike' {
            $utc = [datetime]::new(2026, 11, 3, 14, 9, 19, [System.DateTimeKind]::Utc)
            foreach ($time in @($utc, $utc.ToLocalTime(), [datetimeoffset]::new($utc))) {
                $point = New-VmPoint
                $point.properties.recoveryPointTime = $time
                $result = @(ConvertTo-RestoreRecoveryPoint -Point $point)
                $result.Count | Should -Be 1
                $result[0].recoveryPoint.createdAt | Should -BeExactly '2026-11-03T14:09:19.0000000Z'
            }
        }
    }

    Context 'the shapes of the four providers' {
        It 'normalizes a virtual machine point: ids, family, kind and the routing fields' {
            $result = @(ConvertTo-RestoreRecoveryPoint -Point (New-VmPoint))[0]
            $result.recoveryPoint.id | Should -BeExactly "$script:RsItem/recoveryPoints/1103801683491530"
            $result.recoveryPoint.source | Should -BeExactly 'azure-backup'
            $result.vaultId | Should -BeExactly $script:RsVault
            $result.itemId | Should -BeExactly $script:RsItem
            $result.family | Should -BeExactly 'RecoveryServices'
            $result.kind | Should -BeExactly 'vm'
            $result.osType | Should -BeExactly 'Linux'
            $result.vmSize | Should -BeExactly 'Standard_B1s'
            $result.isEncrypted | Should -BeFalse
            $result.diskKind | Should -BeExactly 'NormalStorage'
            @($result.zones) | Should -Be @('1')
        }

        It 'reads the encryption flag of a virtual machine only when the service sent a boolean: <Name>' -ForEach @(
            @{ Name = 'true'; Value = $true; Expected = $true }
            @{ Name = 'false'; Value = $false; Expected = $false }
            @{ Name = 'the text true'; Value = 'true'; Expected = $null }
            @{ Name = 'the text false'; Value = 'false'; Expected = $null }
            @{ Name = 'the number 1'; Value = 1; Expected = $null }
            @{ Name = 'the number 0'; Value = 0; Expected = $null }
            @{ Name = 'a list that holds true'; Value = @($true); Expected = $null }
            @{ Name = 'null'; Value = $null; Expected = $null }
        ) {
            $result = @(ConvertTo-RestoreRecoveryPoint -Point (New-VmPoint -Extra @{ isSourceVMEncrypted = $Value }))[0]
            if ($null -eq $Expected) { $result.isEncrypted | Should -BeNullOrEmpty }
            else {
                $result.isEncrypted | Should -BeOfType ([bool])
                $result.isEncrypted | Should -Be $Expected
            }
        }

        It 'gives no encryption flag for an Azure Files point or a Backup vault point, whatever the point says' {
            $share = New-FilePoint
            $share.properties | Add-Member -NotePropertyName isSourceVMEncrypted -NotePropertyValue $true
            @(ConvertTo-RestoreRecoveryPoint -Point $share)[0].isEncrypted | Should -BeNullOrEmpty
            $disk = New-DataProtectionPoint
            $disk.properties | Add-Member -NotePropertyName isSourceVMEncrypted -NotePropertyValue $true
            @(ConvertTo-RestoreRecoveryPoint -Point $disk)[0].isEncrypted | Should -BeNullOrEmpty
        }

        It 'normalizes an Azure Files point: the share size, no url, the tier from its entries when it has them' {
            $result = @(ConvertTo-RestoreRecoveryPoint -Point (New-FilePoint -Tier @(@{ type = 'InstantRP'; status = 'Valid' })))[0]
            $result.kind | Should -BeExactly 'files'
            $result.family | Should -BeExactly 'RecoveryServices'
            $result.recoveryPoint.tier | Should -BeExactly 'snapshot'
            $result.recoveryPoint.consistency | Should -BeExactly 'file-system'
            $result.sizeGb | Should -Be 5
            (ConvertTo-Json -InputObject $result -Depth 6) | Should -Not -Match 'file\.core\.windows\.net|sharesnapshot'
            @(ConvertTo-RestoreRecoveryPoint -Point (New-FilePoint))[0].recoveryPoint.tier | Should -BeExactly 'unknown'
        }

        It 'normalizes a Backup vault point: the instance, the data stores, snapshot for the operational store and vault for the vault store' {
            $both = @(ConvertTo-RestoreRecoveryPoint -Point (New-DataProtectionPoint))[0]
            $both.family | Should -BeExactly 'DataProtection'
            $both.kind | Should -BeExactly 'datasource'
            $both.vaultId | Should -BeExactly $script:DpVault
            $both.itemId | Should -BeExactly $script:DpInstance
            $both.recoveryPoint.tier | Should -BeExactly 'snapshot'
            $both.recoveryPoint.tierNative | Should -BeExactly 'OperationalStore'
            $both.recoveryPoint.consistency | Should -BeExactly 'unknown'
            $vaulted = @(ConvertTo-RestoreRecoveryPoint -Point (New-DataProtectionPoint -Store @(@{ type = 'VaultStore'; state = 'COMMITTED' })))[0]
            $vaulted.recoveryPoint.tier | Should -BeExactly 'vault'
            $vaulted.recoveryPoint.tierNative | Should -BeExactly 'VaultStore'
        }

        It 'excludes a Backup vault point that only the archive store holds, or whose store is not committed' {
            @(ConvertTo-RestoreRecoveryPoint -Point (New-DataProtectionPoint -Store @(@{ type = 'ArchiveStore'; state = 'COMMITTED' }))).Count | Should -Be 0
            @(ConvertTo-RestoreRecoveryPoint -Point (New-DataProtectionPoint -Store @(@{ type = 'OperationalStore'; state = 'DELETED' }))).Count | Should -Be 0
            @(ConvertTo-RestoreRecoveryPoint -Point (New-DataProtectionPoint -Store @())).Count | Should -Be 0
        }

        It 'excludes a Backup vault point whose store entries are <Name>' -ForEach @(
            @{ Name = 'a text and not a list'; Store = 'OperationalStore' }
            @{ Name = 'one object and not a list'; Store = @{ type = 'OperationalStore'; state = 'COMMITTED' } }
            @{ Name = 'a number'; Store = 5 }
        ) {
            @(ConvertTo-RestoreRecoveryPoint -Point (New-DataProtectionPoint -Store $Store)).Count | Should -Be 0
        }

        It 'excludes a point of a shape that it does not know, one without an id, and one whose id names no vault' {
            $unknown = New-VmPoint
            $unknown.properties.objectType = 'SomethingElseRecoveryPoint'
            @(ConvertTo-RestoreRecoveryPoint -Point $unknown).Count | Should -Be 0
            @(ConvertTo-RestoreRecoveryPoint -Point (New-VmPoint -Id '')).Count | Should -Be 0
            @(ConvertTo-RestoreRecoveryPoint -Point (New-VmPoint -Id '/subscriptions/x/resourceGroups/y/providers/Microsoft.Compute/virtualMachines/z/recoveryPoints/1')).Count | Should -Be 0
            $noProperties = New-VmPoint
            $noProperties.PSObject.Properties.Remove('properties')
            @(ConvertTo-RestoreRecoveryPoint -Point $noProperties).Count | Should -Be 0
        }

        It 'keeps the id exactly as the service wrote it, in its own letter case' {
            $mixed = "$script:RsItem/recoveryPoints/AbC123"
            @(ConvertTo-RestoreRecoveryPoint -Point (New-VmPoint -Id $mixed))[0].recoveryPoint.id | Should -BeExactly $mixed
        }
    }

    Context 'what a caller gets' {
        It 'gives exactly the members of the contract in recoveryPoint, which the schema of the restore-provider-result contract accepts' {
            $result = @(ConvertTo-RestoreRecoveryPoint -Point (New-VmPoint))[0]
            (@($result.recoveryPoint.PSObject.Properties.Name) -join ',') | Should -BeExactly 'id,createdAt,tier,tierNative,consistency,source'
            (Test-RecoveryPointSchema -Point $result.recoveryPoint).Valid | Should -BeTrue
        }

        It 'takes a list as one argument, and the pipeline one point at a time, and keeps the order of what it keeps' {
            $first = New-VmPoint -Id "$script:RsItem/recoveryPoints/1"
            $drop = New-VmPoint -Tier @(@{ type = 'ArchivedRP'; status = 'Valid' }) -Id "$script:RsItem/recoveryPoints/2"
            $last = New-VmPoint -Id "$script:RsItem/recoveryPoints/3"
            @(ConvertTo-RestoreRecoveryPoint -Point @($first, $drop, $last)).Count | Should -Be 2
            $piped = @($first, $drop, $last) | ConvertTo-RestoreRecoveryPoint
            @($piped | ForEach-Object { $_.recoveryPoint.id.Substring($_.recoveryPoint.id.LastIndexOf('/') + 1) }) | Should -Be @('1', '3')
        }

        It 'skips a null and gives nothing for it' {
            @(ConvertTo-RestoreRecoveryPoint -Point $null).Count | Should -Be 0
            @($null, (New-VmPoint)) | ConvertTo-RestoreRecoveryPoint | Should -HaveCount 1
        }

        It 'does not change the point it was given' {
            $point = New-VmPoint
            $before = ConvertTo-Json -InputObject $point -Depth 10
            [void](ConvertTo-RestoreRecoveryPoint -Point $point)
            (ConvertTo-Json -InputObject $point -Depth 10) | Should -BeExactly $before
        }
    }
}

Describe 'Get-AzureBackupJob and Wait-AzureBackupJob' {

    BeforeAll {
        $script:JobName = '11111111-aaaa-bbbb-cccc-000000000001'
        $script:RsJobsPath = "$script:RsVault/backupJobs"

        function New-RestJob {
            [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
            param(
                [string]$Name = $script:JobName, [string]$Status = 'InProgress', [string]$Operation = 'Restore',
                [object]$Start = '2026-11-06T08:00:00.1234567Z', [object]$End = $null, [object]$ErrorDetails = $null, [switch]$DataProtection
            )
            $properties = [ordered]@{ status = $Status; operation = $Operation; startTime = $Start }
            if ($DataProtection) { $properties['operationCategory'] = $Operation }
            if ($null -ne $End) { $properties['endTime'] = $End }
            if ($null -ne $ErrorDetails) { $properties['errorDetails'] = $ErrorDetails }
            $base = $(if ($DataProtection) { "$script:DpVault/jobs" } else { $script:RsJobsPath })
            [ordered]@{ id = "$base/$Name"; name = $Name; properties = $properties }
        }

        function New-FakeClock {
            [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
            param()
            $clock = [pscustomobject]@{ Now = [datetime]::new(2026, 11, 6, 8, 0, 0, [System.DateTimeKind]::Utc); Sleeps = [System.Collections.Generic.List[double]]::new(); Reads = 0 }
            $clock
        }

        # The bodies that successive reads of one job answer: this many InProgress, then the last status for every read after.
        function New-JobSequence {
            [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
            param([int]$InProgress, [string]$Last = 'Completed')
            $bodies = [System.Collections.Generic.List[object]]::new()
            for ($index = 0; $index -lt $InProgress; $index++) { $bodies.Add((New-RestJob -Status 'InProgress')) }
            $bodies.Add((New-RestJob -Status $Last -End '2026-11-06T09:00:00.0000000Z'))
            , $bodies.ToArray()
        }
    }

    BeforeEach {
        Clear-AzureBackupCallLog
        $script:Az = New-AzRestState
        [void](Set-AzRestRoutes -State $script:Az -Route @(@{ Method = '*'; Pattern = '.*'; Fail = @{ Status = 404; Code = 'ResourceNotFound' } }))
    }

    Context 'Get-AzureBackupJob reads one job' {
        It 'normalizes a Recovery Services job by its name' {
            [void](Set-AzRestRoutes -State $script:Az -Route @(@{ Method = 'GET'; Pattern = "/backupJobs/$script:JobName`$"; Body = (New-RestJob -Status 'Completed' -Start '2026-11-06T08:00:00.1234567Z' -End '2026-11-06T08:41:12.5000000Z') }))
            $job = Get-AzureBackupJob -Context $script:Context -VaultId $script:RsVault -JobId $script:JobName
            $job.id | Should -BeExactly "$script:RsJobsPath/$script:JobName"
            $job.name | Should -BeExactly $script:JobName
            $job.operation | Should -BeExactly 'Restore'
            $job.status | Should -BeExactly 'Completed'
            $job.startTime.Kind | Should -Be ([System.DateTimeKind]::Utc)
            $job.startTime.ToString('o', [cultureinfo]::InvariantCulture) | Should -BeExactly '2026-11-06T08:00:00.1234567Z'
            $job.endTime.ToString('o', [cultureinfo]::InvariantCulture) | Should -BeExactly '2026-11-06T08:41:12.5000000Z'
            $job.errorCode | Should -BeNullOrEmpty
            (@($job.PSObject.Properties.Name) -join ',') | Should -BeExactly 'id,name,operation,status,startTime,endTime,errorCode'
        }

        It 'reads a job by its full id when the id is a job of that vault' {
            [void](Set-AzRestRoutes -State $script:Az -Route @(@{ Method = 'GET'; Pattern = "/backupJobs/$script:JobName`$"; Body = (New-RestJob) }))
            (Get-AzureBackupJob -Context $script:Context -VaultId $script:RsVault -JobId "$script:RsJobsPath/$script:JobName").name | Should -BeExactly $script:JobName
            $script:Az.Calls.Count | Should -Be 1
            $script:Az.Calls[0].Path | Should -BeExactly "$script:RsJobsPath/$script:JobName"
        }

        It 'refuses a job id of another vault, a path in the place of a name and a name with odd characters, before any call' {
            foreach ($bad in @("$script:RsVault-other/backupJobs/$script:JobName", "$script:DpVault/jobs/$script:JobName", '../x', 'a/b', 'a b', "a$([char]0x200B)", '', "$script:JobName`n")) {
                { Get-AzureBackupJob -Context $script:Context -VaultId $script:RsVault -JobId $bad } | Should -Throw
            }
            $script:Az.Calls.Count | Should -Be 0
        }

        It 'normalizes a Backup vault job from the jobs path and its operation category' {
            [void](Set-AzRestRoutes -State $script:Az -Route @(@{ Method = 'GET'; Pattern = "/jobs/$script:JobName`$"; Body = (New-RestJob -DataProtection -Operation 'Restore' -Status 'CompletedWithWarnings' -End '2026-11-06T09:00:00.0000000Z') }))
            $job = Get-AzureBackupJob -Context $script:Context -VaultId $script:DpVault -JobId $script:JobName
            $job.id | Should -BeExactly "$script:DpVault/jobs/$script:JobName"
            $job.status | Should -BeExactly 'CompletedWithWarnings'
            $job.operation | Should -BeExactly 'Restore'
            $script:Az.Calls[0].ApiVersion | Should -BeExactly (Get-AzureBackupApiVersion -Family 'DataProtection')
        }

        It 'reads the error code of a failed job as a token, never the message' {
            $errors = @(@{ errorCode = 400239; errorString = 'a long message with a name rsv-test-01'; errorTitle = 'title' })
            [void](Set-AzRestRoutes -State $script:Az -Route @(@{ Method = 'GET'; Pattern = "/backupJobs/$script:JobName`$"; Body = (New-RestJob -Status 'Failed' -ErrorDetails $errors) }))
            $job = Get-AzureBackupJob -Context $script:Context -VaultId $script:RsVault -JobId $script:JobName
            $job.errorCode | Should -BeExactly '400239'
            (ConvertTo-Json -InputObject $job -Depth 4) | Should -Not -Match 'long message'
        }

        It 'reads <Name> as the error code <Expected>' -ForEach @(
            @{ Name = 'a Backup vault code'; Details = @(@{ code = 'UserErrorSomething' }); Expected = 'UserErrorSomething' }
            @{ Name = 'a code with a space'; Details = @(@{ errorCode = 'a b' }); Expected = '' }
            @{ Name = 'a code with a zero-width space'; Details = @(@{ errorCode = ('A' + [string][char]0x200B) }); Expected = '' }
            @{ Name = 'an empty list'; Details = @(); Expected = '' }
            @{ Name = 'a code that is too long'; Details = @(@{ errorCode = ('A' * 65) }); Expected = '' }
        ) {
            [void](Set-AzRestRoutes -State $script:Az -Route @(@{ Method = 'GET'; Pattern = "/backupJobs/$script:JobName`$"; Body = (New-RestJob -Status 'Failed' -ErrorDetails $Details) }))
            $job = Get-AzureBackupJob -Context $script:Context -VaultId $script:RsVault -JobId $script:JobName
            if ($Expected.Length -gt 0) { $job.errorCode | Should -BeExactly $Expected } else { $job.errorCode | Should -BeNullOrEmpty }
        }

        It 'reads a time that is not a UTC date as no time at all' {
            [void](Set-AzRestRoutes -State $script:Az -Route @(@{ Method = 'GET'; Pattern = "/backupJobs/$script:JobName`$"; Body = (New-RestJob -Start 'not a date' -End '2026-11-06T09:00:00') }))
            $job = Get-AzureBackupJob -Context $script:Context -VaultId $script:RsVault -JobId $script:JobName
            $job.startTime | Should -BeNullOrEmpty
            $job.endTime | Should -BeNullOrEmpty
        }

        It 'refuses a vault id that is neither kind of vault' {
            { Get-AzureBackupJob -Context $script:Context -VaultId "/subscriptions/$script:Sub/resourceGroups/rg/providers/Microsoft.Compute/virtualMachines/vm" -JobId $script:JobName } | Should -Throw
            { Get-AzureBackupJob -Context $script:Context -VaultId "$script:RsVault/backupJobs" } | Should -Throw
        }

        It 'refuses the id of <Name> as an ArgumentException and before any call, to read a job and to list jobs' -ForEach @(
            @{ Name = 'a Recovery Services vault with a segment after it'; Vault = 'rs'; Suffix = '/backupJobs' }
            @{ Name = 'a Recovery Services vault with a trailing slash'; Vault = 'rs'; Suffix = '/' }
            @{ Name = 'a Recovery Services vault with a line feed after it'; Vault = 'rs'; Suffix = "`n" }
            @{ Name = 'a Backup vault with a segment after it'; Vault = 'dp'; Suffix = '/jobs' }
            @{ Name = 'a Backup vault with a trailing slash'; Vault = 'dp'; Suffix = '/' }
            @{ Name = 'a Backup vault with a line feed after it'; Vault = 'dp'; Suffix = "`n" }
        ) {
            $vault = $(if ($Vault -ceq 'rs') { $script:RsVault } else { $script:DpVault }) + $Suffix
            foreach ($variant in @('read one', 'list')) {
                $failure = $null
                if ($variant -ceq 'read one') { $failure = Get-Failure { Get-AzureBackupJob -Context $script:Context -VaultId $vault -JobId $script:JobName } }
                else { $failure = Get-Failure { Get-AzureBackupJob -Context $script:Context -VaultId $vault } }
                $failure | Should -Not -BeNullOrEmpty -Because "the call to $variant was not refused"
                $failure.Exception | Should -BeOfType ([System.ArgumentException]) -Because "the call to $variant"
            }
            $script:Az.Calls.Count | Should -Be 0
        }

        It 'accepts a job name of 128 characters, by its name and by its full id, and refuses one of 129 before any call' {
            $longest = 'a' * 128
            [void](Set-AzRestRoutes -State $script:Az -Route @(@{ Method = 'GET'; Pattern = "/backupJobs/$longest`$"; Body = (New-RestJob -Name $longest) }))
            (Get-AzureBackupJob -Context $script:Context -VaultId $script:RsVault -JobId $longest).name | Should -BeExactly $longest
            (Get-AzureBackupJob -Context $script:Context -VaultId $script:RsVault -JobId "$script:RsJobsPath/$longest").name | Should -BeExactly $longest
            $script:Az.Calls.Count | Should -Be 2
            foreach ($tooLong in @(('a' * 129), "$script:RsJobsPath/$('a' * 129)")) {
                $failure = Get-Failure { Get-AzureBackupJob -Context $script:Context -VaultId $script:RsVault -JobId $tooLong }
                $failure.Exception | Should -BeOfType ([System.ArgumentException])
            }
            $script:Az.Calls.Count | Should -Be 2
        }

        It 'reads the operation of a Backup vault job as <Name>' -ForEach @(
            @{ Name = 'its operationCategory when the job has no operation'; Operation = $null; Category = 'Restore'; Expected = 'Restore' }
            @{ Name = 'its operationCategory when its operation is not a text'; Operation = 5; Category = 'Restore'; Expected = 'Restore' }
            @{ Name = 'its operation when the job has both'; Operation = 'Backup'; Category = 'Restore'; Expected = 'Backup' }
            @{ Name = 'nothing when the job has neither'; Operation = $null; Category = $null; Expected = $null }
        ) {
            $job = New-RestJob -DataProtection -Operation 'x'
            $job.properties.Remove('operation')
            $job.properties.Remove('operationCategory')
            if ($null -ne $Operation) { $job.properties['operation'] = $Operation }
            if ($null -ne $Category) { $job.properties['operationCategory'] = $Category }
            [void](Set-AzRestRoutes -State $script:Az -Route @(@{ Method = 'GET'; Pattern = "/jobs/$script:JobName`$"; Body = $job }))
            $found = Get-AzureBackupJob -Context $script:Context -VaultId $script:DpVault -JobId $script:JobName
            if ($null -eq $Expected) { $found.operation | Should -BeNullOrEmpty } else { $found.operation | Should -BeExactly $Expected }
        }
    }

    Context 'Get-AzureBackupJob finds a job by listing' {
        BeforeEach {
            $script:Page = @(
                (New-RestJob -Name 'job-old-restore' -Operation 'Restore' -Start '2026-11-06T07:00:00.0000000Z' -Status 'Completed'),
                (New-RestJob -Name 'job-new-backup' -Operation 'Backup' -Start '2026-11-06T08:30:00.0000000Z' -Status 'Completed'),
                (New-RestJob -Name 'job-new-restore' -Operation 'Restore' -Start '2026-11-06T08:10:00.0000000Z'),
                (New-RestJob -Name 'job-newest-restore' -Operation 'Restore' -Start '2026-11-06T08:20:00.0000000Z')
            )
            [void](Set-AzRestRoutes -State $script:Az -Route @(@{ Method = 'GET'; Pattern = '/backupJobs$'; Body = @{ value = $script:Page } }))
        }

        It 'lists the jobs that started at or after a time, of an operation, newest first' {
            $since = [datetime]::new(2026, 11, 6, 8, 0, 0, [System.DateTimeKind]::Utc)
            $jobs = @(Get-AzureBackupJob -Context $script:Context -VaultId $script:RsVault -Since $since -Operation 'Restore')
            @($jobs | ForEach-Object { $_.name }) | Should -Be @('job-newest-restore', 'job-new-restore')
            $script:Az.Calls.Count | Should -Be 1
            $script:Az.Calls[0].Method | Should -BeExactly 'GET'
        }

        It 'counts a job that started exactly at the time, and not one a tick before' {
            $exact = [datetime]::new(2026, 11, 6, 8, 10, 0, [System.DateTimeKind]::Utc)
            @(Get-AzureBackupJob -Context $script:Context -VaultId $script:RsVault -Since $exact -Operation 'Restore').Count | Should -Be 2
            @(Get-AzureBackupJob -Context $script:Context -VaultId $script:RsVault -Since $exact.AddTicks(1) -Operation 'Restore').Count | Should -Be 1
        }

        It 'lists every job of every operation when it is given neither a time nor an operation' {
            @(Get-AzureBackupJob -Context $script:Context -VaultId $script:RsVault).Count | Should -Be 4
        }

        It 'compares the operation exactly, in its letter case' {
            @(Get-AzureBackupJob -Context $script:Context -VaultId $script:RsVault -Operation 'restore').Count | Should -Be 0
        }

        It 'takes a time of any kind, a local one included, as the instant it is' {
            $local = [datetime]::new(2026, 11, 6, 8, 15, 0, [System.DateTimeKind]::Utc).ToLocalTime()
            @(Get-AzureBackupJob -Context $script:Context -VaultId $script:RsVault -Since $local -Operation 'Restore').Count | Should -Be 1
            { Get-AzureBackupJob -Context $script:Context -VaultId $script:RsVault -Since ([datetime]::new(2026, 11, 6, 8, 0, 0, [System.DateTimeKind]::Unspecified)) } | Should -Throw
        }

        It 'follows the next link, with its skip token as a parameter and never as a url' {
            $second = @((New-RestJob -Name 'job-page-two' -Operation 'Restore' -Start '2026-11-06T08:40:00.0000000Z'))
            $next = "https://management.azure.com$script:RsJobsPath`?api-version=2026-10-01&`$skipToken=abc%2Bdef"
            [void](Set-AzRestRoutes -State $script:Az -Route @(
                    @{ Method = 'GET'; Pattern = '/backupJobs$'; RequireParameter = '$skipToken'; Body = @{ value = $second } }
                    @{ Method = 'GET'; Pattern = '/backupJobs$'; Body = @{ value = $script:Page[0..1]; nextLink = $next } }
                ))
            $jobs = @(Get-AzureBackupJob -Context $script:Context -VaultId $script:RsVault -Operation 'Restore')
            @($jobs | ForEach-Object { $_.name }) | Should -Be @('job-page-two', 'job-old-restore')
            $script:Az.Calls.Count | Should -Be 2
            $script:Az.Calls[1].UriParameter['$skipToken'] | Should -BeExactly 'abc+def' -Because 'the token is given decoded; az encodes it again'
            $script:Az.Calls[1].Url | Should -Not -Match 'skipToken'
            $script:Az.Calls[1].Url | Should -Not -Match '&'
        }

        It 'refuses to follow a next link that leads anywhere else, or that holds no token, or never ends' -ForEach @(
            @{ Name = 'another path'; Link = 'https://management.azure.com{vault}/backupProtectedItems?api-version=2026-10-01&$skipToken=a' }
            @{ Name = 'another host'; Link = 'https://evil.example{jobs}?api-version=2026-10-01&$skipToken=a' }
            @{ Name = 'no token'; Link = 'https://management.azure.com{jobs}?api-version=2026-10-01' }
            @{ Name = 'a text that is no link'; Link = 'not a link' }
            @{ Name = 'a pair with no name'; Link = 'https://management.azure.com{jobs}?api-version=2026-10-01&=x' }
            @{ Name = 'a pair with no equal sign'; Link = 'https://management.azure.com{jobs}?api-version=2026-10-01&$skipToken' }
            @{ Name = 'a parameter that is given twice'; Link = 'https://management.azure.com{jobs}?api-version=2026-10-01&$skipToken=a&$skipToken=b' }
            @{ Name = 'a host with a zero-width space after the host name'; Link = ('https://management.azure.com' + [string][char]0x200B + '{jobs}?api-version=2026-10-01&$skipToken=a') }
            @{ Name = 'a host with a soft hyphen inside the host name'; Link = ('https://manage' + [string][char]0xAD + 'ment.azure.com{jobs}?api-version=2026-10-01&$skipToken=a') }
            @{ Name = 'a path with a zero-width space in it'; Link = ('https://management.azure.com{jobs}' + [string][char]0x200B + '?api-version=2026-10-01&$skipToken=a') }
        ) {
            $link = $Link.Replace('{vault}', $script:RsVault).Replace('{jobs}', $script:RsJobsPath)
            [void](Set-AzRestRoutes -State $script:Az -Route @(@{ Method = 'GET'; Pattern = '/backupJobs$'; Body = @{ value = $script:Page; nextLink = $link } }))
            $failure = Get-Failure { Get-AzureBackupJob -Context $script:Context -VaultId $script:RsVault }
            $failure.FullyQualifiedErrorId | Should -BeExactly 'AzureBackupListIncomplete'
            $failure.CategoryInfo.Category | Should -BeExactly 'InvalidResult'
            $script:Az.Calls.Count | Should -Be 1
        }

        It 'does not take an operation that only looks like the one asked for: <Name>' -ForEach @(
            @{ Name = 'a zero-width space after it'; Operation = ('Restore' + [string][char]0x200B) }
            @{ Name = 'a soft hyphen inside it'; Operation = ('Res' + [string][char]0xAD + 'tore') }
        ) {
            $page = @((New-RestJob -Name 'look-alike' -Operation $Operation -Start '2026-11-06T08:10:00.0000000Z'), (New-RestJob -Name 'exact' -Operation 'Restore' -Start '2026-11-06T08:11:00.0000000Z'))
            [void](Set-AzRestRoutes -State $script:Az -Route @(@{ Method = 'GET'; Pattern = '/backupJobs$'; Body = @{ value = $page } }))
            @(Get-AzureBackupJob -Context $script:Context -VaultId $script:RsVault -Operation 'Restore' | ForEach-Object { $_.name }) | Should -Be @('exact')
        }

        It 'ends the list, and it is no error, when the next link is <Name>' -ForEach @(
            @{ Name = 'null'; Link = $null }
            @{ Name = 'an empty text'; Link = '' }
        ) {
            [void](Set-AzRestRoutes -State $script:Az -Route @(@{ Method = 'GET'; Pattern = '/backupJobs$'; Body = @{ value = $script:Page; nextLink = $Link } }))
            @(Get-AzureBackupJob -Context $script:Context -VaultId $script:RsVault).Count | Should -Be 4
            $script:Az.Calls.Count | Should -Be 1
        }

        It 'stops after 20 pages and says that the list is incomplete' {
            $loop = "https://management.azure.com$script:RsJobsPath`?api-version=2026-10-01&`$skipToken=again"
            [void](Set-AzRestRoutes -State $script:Az -Route @(@{ Method = 'GET'; Pattern = '/backupJobs$'; Body = @{ value = @(); nextLink = $loop } }))
            $failure = Get-Failure { Get-AzureBackupJob -Context $script:Context -VaultId $script:RsVault }
            $failure.FullyQualifiedErrorId | Should -BeExactly 'AzureBackupListIncomplete'
            $script:Az.Calls.Count | Should -Be 20
        }

        It 'sends no call but reads' {
            [void](Get-AzureBackupJob -Context $script:Context -VaultId $script:RsVault -Operation 'Restore')
            @($script:Az.Calls | Where-Object { $_.Method -cne 'GET' }).Count | Should -Be 0
        }
    }

    Context 'Wait-AzureBackupJob' {
        BeforeEach {
            $script:Clock = New-FakeClock
            $clock = $script:Clock
            # A wait that does not stop must fail its test and not hang the suite: the clock that the code is given throws after 200 sleeps or 400 readings.
            $script:Sleep = { param($Seconds) if ($clock.Sleeps.Count -ge 200) { throw 'the wait did not stop: 200 sleeps' }; $clock.Sleeps.Add([double]$Seconds); $clock.Now = $clock.Now.AddSeconds([double]$Seconds) }.GetNewClosure()
            $script:NowScript = { if ($clock.Reads -ge 400) { throw 'the wait did not stop: 400 readings of the clock' }; $clock.Reads++; $clock.Now }.GetNewClosure()
        }

        It 'returns at once when the job is already <Status>, without waiting' -ForEach @(
            @{ Status = 'Completed' }, @{ Status = 'CompletedWithWarnings' }, @{ Status = 'Failed' }, @{ Status = 'Cancelled' }
        ) {
            [void](Set-AzRestRoutes -State $script:Az -Route @(@{ Method = 'GET'; Pattern = "/backupJobs/$script:JobName`$"; Body = (New-RestJob -Status $Status -End '2026-11-06T09:00:00.0000000Z') }))
            $job = Wait-AzureBackupJob -Context $script:Context -VaultId $script:RsVault -JobId $script:JobName -SleepScript $script:Sleep -NowScript $script:NowScript
            $job.status | Should -BeExactly $Status
            $job.timedOut | Should -BeFalse
            $script:Clock.Sleeps.Count | Should -Be 0
            $script:Az.Calls.Count | Should -Be 1
        }

        It 'returns the id, status, times and error code of a failed job' {
            $errors = @(@{ errorCode = 400239 })
            [void](Set-AzRestRoutes -State $script:Az -Route @(@{ Method = 'GET'; Pattern = "/backupJobs/$script:JobName`$"; Body = (New-RestJob -Status 'Failed' -ErrorDetails $errors -End '2026-11-06T09:00:00.0000000Z') }))
            $job = Wait-AzureBackupJob -Context $script:Context -VaultId $script:RsVault -JobId $script:JobName -SleepScript $script:Sleep -NowScript $script:NowScript
            $job.errorCode | Should -BeExactly '400239'
            $job.id | Should -BeExactly "$script:RsJobsPath/$script:JobName"
            $job.endTime | Should -Not -BeNullOrEmpty
        }

        It 'polls with back-off until the job completes: 5, 10 and 20 seconds' {
            [void](Set-AzRestRoutes -State $script:Az -Route @(@{ Method = 'GET'; Pattern = "/backupJobs/$script:JobName`$"; Sequence = (New-JobSequence -InProgress 3) }))
            $job = Wait-AzureBackupJob -Context $script:Context -VaultId $script:RsVault -JobId $script:JobName -SleepScript $script:Sleep -NowScript $script:NowScript
            $job.status | Should -BeExactly 'Completed'
            @($script:Clock.Sleeps) | Should -Be @(5.0, 10.0, 20.0)
            $script:Az.Calls.Count | Should -Be 4
        }

        It 'caps the back-off at the largest interval' {
            [void](Set-AzRestRoutes -State $script:Az -Route @(@{ Method = 'GET'; Pattern = "/backupJobs/$script:JobName`$"; Sequence = (New-JobSequence -InProgress 5) }))
            [void](Wait-AzureBackupJob -Context $script:Context -VaultId $script:RsVault -JobId $script:JobName -PollIntervalSeconds 10 -MaxIntervalSeconds 30 -SleepScript $script:Sleep -NowScript $script:NowScript)
            @($script:Clock.Sleeps) | Should -Be @(10.0, 20.0, 30.0, 30.0, 30.0)
        }

        It 'counts fractions of a second: 0.25, 0.5 and 0.5, not whole seconds' {
            [void](Set-AzRestRoutes -State $script:Az -Route @(@{ Method = 'GET'; Pattern = "/backupJobs/$script:JobName`$"; Sequence = (New-JobSequence -InProgress 3) }))
            [void](Wait-AzureBackupJob -Context $script:Context -VaultId $script:RsVault -JobId $script:JobName -PollIntervalSeconds 0.25 -MaxIntervalSeconds 0.5 -SleepScript $script:Sleep -NowScript $script:NowScript)
            @($script:Clock.Sleeps) | Should -Be @(0.25, 0.5, 0.5)
        }

        It 'never waits past the deadline: the last wait is what is left, and the result says that it timed out' {
            [void](Set-AzRestRoutes -State $script:Az -Route @(@{ Method = 'GET'; Pattern = "/backupJobs/$script:JobName`$"; Body = (New-RestJob -Status 'InProgress') }))
            $job = Wait-AzureBackupJob -Context $script:Context -VaultId $script:RsVault -JobId $script:JobName -TimeoutMinutes 1 -SleepScript $script:Sleep -NowScript $script:NowScript
            $job.timedOut | Should -BeTrue
            $job.status | Should -BeExactly 'InProgress'
            @($script:Clock.Sleeps) | Should -Be @(5.0, 10.0, 20.0, 25.0)
            ($script:Clock.Sleeps | Measure-Object -Sum).Sum | Should -Be 60
            $script:Clock.Now | Should -Be ([datetime]::new(2026, 11, 6, 8, 1, 0, [System.DateTimeKind]::Utc))
        }

        It 'waits a fraction of a second when only a fraction is left' {
            [void](Set-AzRestRoutes -State $script:Az -Route @(@{ Method = 'GET'; Pattern = "/backupJobs/$script:JobName`$"; Body = (New-RestJob -Status 'InProgress') }))
            $job = Wait-AzureBackupJob -Context $script:Context -VaultId $script:RsVault -JobId $script:JobName -TimeoutMinutes 0.01 -SleepScript $script:Sleep -NowScript $script:NowScript
            $job.timedOut | Should -BeTrue
            $script:Clock.Sleeps.Count | Should -Be 1
            $script:Clock.Sleeps[0] | Should -BeGreaterThan 0.59
            $script:Clock.Sleeps[0] | Should -BeLessThan 0.61
        }

        It 'reads once and stops when the time allowed is zero' {
            [void](Set-AzRestRoutes -State $script:Az -Route @(@{ Method = 'GET'; Pattern = "/backupJobs/$script:JobName`$"; Body = (New-RestJob -Status 'InProgress') }))
            $job = Wait-AzureBackupJob -Context $script:Context -VaultId $script:RsVault -JobId $script:JobName -TimeoutMinutes 0 -SleepScript $script:Sleep -NowScript $script:NowScript
            $job.timedOut | Should -BeTrue
            $script:Clock.Sleeps.Count | Should -Be 0
            $script:Az.Calls.Count | Should -Be 1
        }

        It 'stops at once, timed out and with no sleep, when the clock reads exactly the deadline after the first read' {
            [void](Set-AzRestRoutes -State $script:Az -Route @(@{ Method = 'GET'; Pattern = "/backupJobs/$script:JobName`$"; Body = (New-RestJob -Status 'InProgress') }))
            $start = $script:Clock.Now
            $reads = [pscustomobject]@{ Count = 0 }
            $now = { $reads.Count++; if ($reads.Count -ge 400) { throw 'the wait did not stop: 400 readings of the clock' }; if ($reads.Count -eq 1) { $start } else { $start.AddSeconds(60) } }.GetNewClosure()
            $job = Wait-AzureBackupJob -Context $script:Context -VaultId $script:RsVault -JobId $script:JobName -TimeoutMinutes 1 -SleepScript $script:Sleep -NowScript $now
            $job.timedOut | Should -BeTrue
            $job.status | Should -BeExactly 'InProgress'
            $script:Az.Calls.Count | Should -Be 1
            $script:Clock.Sleeps.Count | Should -Be 0
            $reads.Count | Should -Be 2
        }

        It 'waits with its defaults for six hours: 5, 10, 20, 40 and then 60 seconds, 363 waits in all, the last of 45 seconds' {
            [void](Set-AzRestRoutes -State $script:Az -Route @(@{ Method = 'GET'; Pattern = "/backupJobs/$script:JobName`$"; Body = (New-RestJob -Status 'InProgress') }))
            $clock = $script:Clock
            $sleep = { param($Seconds) if ($clock.Sleeps.Count -ge 400) { throw 'the wait did not stop: 400 sleeps' }; $clock.Sleeps.Add([double]$Seconds); $clock.Now = $clock.Now.AddSeconds([double]$Seconds) }.GetNewClosure()
            $now = { if ($clock.Reads -ge 1000) { throw 'the wait did not stop: 1000 readings of the clock' }; $clock.Reads++; $clock.Now }.GetNewClosure()
            $job = Wait-AzureBackupJob -Context $script:Context -VaultId $script:RsVault -JobId $script:JobName -SleepScript $sleep -NowScript $now
            $job.timedOut | Should -BeTrue
            @($clock.Sleeps)[0..5] | Should -Be @(5.0, 10.0, 20.0, 40.0, 60.0, 60.0)
            $clock.Sleeps.Count | Should -Be 363
            $clock.Sleeps[362] | Should -Be 45
            ($clock.Sleeps | Measure-Object -Sum).Sum | Should -Be 21600
            $script:Az.Calls.Count | Should -Be 364
        }

        It 'does not fail for a deadline years away, and keeps waiting in the same steps' {
            [void](Set-AzRestRoutes -State $script:Az -Route @(@{ Method = 'GET'; Pattern = "/backupJobs/$script:JobName`$"; Sequence = (New-JobSequence -InProgress 3) }))
            $job = Wait-AzureBackupJob -Context $script:Context -VaultId $script:RsVault -JobId $script:JobName -TimeoutMinutes 52560000 -SleepScript $script:Sleep -NowScript $script:NowScript
            $job.status | Should -BeExactly 'Completed'
            @($script:Clock.Sleeps) | Should -Be @(5.0, 10.0, 20.0)
            $job = Wait-AzureBackupJob -Context $script:Context -VaultId $script:RsVault -JobId $script:JobName -TimeoutMinutes 5000000000 -SleepScript $script:Sleep -NowScript $script:NowScript
            $job.status | Should -BeExactly 'Completed'
        }

        It 'keeps polling for a status that it does not know, whatever its letter case' -ForEach @(
            @{ Status = 'completed' }, @{ Status = 'COMPLETED' }, @{ Status = 'Failed ' }, @{ Status = ('Completed' + [string][char]0x200B) }, @{ Status = 'Cancelling' }, @{ Status = 'Anything' }
        ) {
            [void](Set-AzRestRoutes -State $script:Az -Route @(@{ Method = 'GET'; Pattern = "/backupJobs/$script:JobName`$"; Body = (New-RestJob -Status $Status) }))
            $job = Wait-AzureBackupJob -Context $script:Context -VaultId $script:RsVault -JobId $script:JobName -TimeoutMinutes 1 -SleepScript $script:Sleep -NowScript $script:NowScript
            $job.timedOut | Should -BeTrue
            $job.status | Should -BeExactly $Status
        }

        It 'never sends anything but reads, also at the deadline: it does not cancel a job' {
            [void](Set-AzRestRoutes -State $script:Az -Route @(@{ Method = 'GET'; Pattern = "/backupJobs/$script:JobName`$"; Body = (New-RestJob -Status 'InProgress') }))
            [void](Wait-AzureBackupJob -Context $script:Context -VaultId $script:RsVault -JobId $script:JobName -TimeoutMinutes 1 -SleepScript $script:Sleep -NowScript $script:NowScript)
            @($script:Az.Calls | Where-Object { $_.Method -cne 'GET' }).Count | Should -Be 0
            @($script:Az.Calls | Where-Object { $_.Path -match 'cancel' }).Count | Should -Be 0
            @((Get-AzureBackupCallLog).Entries | Where-Object { $_.action -cne 'read' }).Count | Should -Be 0
        }

        It 'lets a failed read through: a 404 as it is, and a throttle as the typed error' {
            [void](Set-AzRestRoutes -State $script:Az -Route @(@{ Method = 'GET'; Pattern = "/backupJobs/$script:JobName`$"; Fail = @{ Status = 404; Code = 'ResourceNotFound' } }))
            (Get-Failure { Wait-AzureBackupJob -Context $script:Context -VaultId $script:RsVault -JobId $script:JobName -SleepScript $script:Sleep -NowScript $script:NowScript }).FullyQualifiedErrorId | Should -BeExactly 'ScanAzRestFailed'
            [void](Set-AzRestRoutes -State $script:Az -Route @(@{ Method = 'GET'; Pattern = "/backupJobs/$script:JobName`$"; Fail = @{ Status = 429; Code = 'TooManyRequests' } }))
            (Get-Failure { Wait-AzureBackupJob -Context $script:Context -VaultId $script:RsVault -JobId $script:JobName -SleepScript $script:Sleep -NowScript $script:NowScript }).FullyQualifiedErrorId | Should -BeExactly 'AzureBackupThrottled'
            $script:Clock.Sleeps.Count | Should -Be 0
        }

        It 'waits out <Name> of a poll when it is asked to: the sleeps of a job in progress, then the job' -ForEach @(
            @{ Name = 'a throttle'; Fail = @{ Status = 429; Code = 'TooManyRequests' } }
            @{ Name = 'an operation in progress'; Fail = @{ Status = 409; Code = 'UserErrorBackupOperationInProgress' } }
        ) {
            [void](Set-AzRestRoutes -State $script:Az -Route @(@{ Method = 'GET'; Pattern = "/backupJobs/$script:JobName`$"; Body = (New-RestJob -Status 'Completed' -End '2026-11-06T09:00:00.0000000Z') }))
            [void](Set-AzRestRoutes -State $script:Az -Route @(@{ Method = 'GET'; Pattern = "/backupJobs/$script:JobName`$"; Fail = $Fail }))
            $az = $script:Az
            $clock = $script:Clock
            $sleep = { param($Seconds) $clock.Sleeps.Add([double]$Seconds); $clock.Now = $clock.Now.AddSeconds([double]$Seconds); if ($clock.Sleeps.Count -eq 2) { $az.Routes.RemoveAt(0) } }.GetNewClosure()
            $job = Wait-AzureBackupJob -Context $script:Context -VaultId $script:RsVault -JobId $script:JobName -WaitOutThrottle -SleepScript $sleep -NowScript $script:NowScript
            $job.status | Should -BeExactly 'Completed'
            $job.timedOut | Should -BeFalse
            @($clock.Sleeps) | Should -Be @(5.0, 10.0)
            $script:Az.Calls.Count | Should -Be 3
        }

        It 'ends a wait whose reads are throttled to its deadline as timed out, with no job to show, and not with the typed throttle' {
            [void](Set-AzRestRoutes -State $script:Az -Route @(@{ Method = 'GET'; Pattern = "/backupJobs/$script:JobName`$"; Fail = @{ Status = 429; Code = 'TooManyRequests' } }))
            $job = Wait-AzureBackupJob -Context $script:Context -VaultId $script:RsVault -JobId $script:JobName -TimeoutMinutes 1 -WaitOutThrottle -SleepScript $script:Sleep -NowScript $script:NowScript
            $job.timedOut | Should -BeTrue
            $job.status | Should -BeNullOrEmpty
            $job.startTime | Should -BeNullOrEmpty
            $job.endTime | Should -BeNullOrEmpty
            @($script:Clock.Sleeps) | Should -Be @(5.0, 10.0, 20.0, 25.0)
            $script:Az.Calls.Count | Should -Be 5
        }

        It 'keeps the last job that it read when a throttle then lasts to the deadline' {
            [void](Set-AzRestRoutes -State $script:Az -Route @(@{ Method = 'GET'; Pattern = "/backupJobs/$script:JobName`$"; Body = (New-RestJob -Status 'InProgress') }))
            $az = $script:Az
            $clock = $script:Clock
            $throttle = New-AzRestRoute -Entry @{ Method = 'GET'; Pattern = "/backupJobs/$script:JobName`$"; Fail = @{ Status = 429; Code = 'TooManyRequests' } }
            $sleep = { param($Seconds) $clock.Sleeps.Add([double]$Seconds); $clock.Now = $clock.Now.AddSeconds([double]$Seconds); if ($clock.Sleeps.Count -eq 1) { $az.Routes.Insert(0, $throttle) } }.GetNewClosure()
            $job = Wait-AzureBackupJob -Context $script:Context -VaultId $script:RsVault -JobId $script:JobName -TimeoutMinutes 1 -WaitOutThrottle -SleepScript $sleep -NowScript $script:NowScript
            $job.timedOut | Should -BeTrue
            $job.status | Should -BeExactly 'InProgress'
            @($clock.Sleeps) | Should -Be @(5.0, 10.0, 20.0, 25.0)
        }

        It 'waits out a throttle and nothing else: a 404 and a 500 still end the wait as they are, with no sleep' -ForEach @(
            @{ Fail = @{ Status = 404; Code = 'ResourceNotFound' } }
            @{ Fail = @{ Status = 500; Code = 'InternalServerError' } }
        ) {
            [void](Set-AzRestRoutes -State $script:Az -Route @(@{ Method = 'GET'; Pattern = "/backupJobs/$script:JobName`$"; Fail = $Fail }))
            (Get-Failure { Wait-AzureBackupJob -Context $script:Context -VaultId $script:RsVault -JobId $script:JobName -WaitOutThrottle -SleepScript $script:Sleep -NowScript $script:NowScript }).FullyQualifiedErrorId | Should -BeExactly 'ScanAzRestFailed'
            $script:Clock.Sleeps.Count | Should -Be 0
            $script:Az.Calls.Count | Should -Be 1
        }

        It 'refuses a time allowed, an interval or a largest interval that is negative, zero or not a number' -ForEach @(
            @{ Argument = @{ TimeoutMinutes = -1 } }
            @{ Argument = @{ PollIntervalSeconds = 0 } }
            @{ Argument = @{ PollIntervalSeconds = -1 } }
            @{ Argument = @{ MaxIntervalSeconds = 0 } }
            @{ Argument = @{ TimeoutMinutes = [double]::NaN } }
        ) {
            { Wait-AzureBackupJob -Context $script:Context -VaultId $script:RsVault -JobId $script:JobName -SleepScript $script:Sleep -NowScript $script:NowScript @Argument } | Should -Throw
            $script:Az.Calls.Count | Should -Be 0
        }

        It 'sleeps for real, in seconds, when it is given no clock of its own' {
            [void](Set-AzRestRoutes -State $script:Az -Route @(@{ Method = 'GET'; Pattern = "/backupJobs/$script:JobName`$"; Sequence = (New-JobSequence -InProgress 1) }))
            $watch = [System.Diagnostics.Stopwatch]::StartNew()
            $job = Wait-AzureBackupJob -Context $script:Context -VaultId $script:RsVault -JobId $script:JobName -PollIntervalSeconds 0.3 -MaxIntervalSeconds 0.3 -TimeoutMinutes 0.5
            $watch.Stop()
            $job.status | Should -BeExactly 'Completed'
            $watch.Elapsed.TotalSeconds | Should -BeGreaterThan 0.25
            $watch.Elapsed.TotalSeconds | Should -BeLessThan 10
        }
    }
}

Describe 'Get-AzureBackupRestoredDisk' {

    BeforeAll {
        $script:TwinBase = "/subscriptions/$script:Sub/resourceGroups/rg-forge-dt-test/providers"
        $script:DisksPath = "$script:TwinBase/Microsoft.Compute/disks"
        $script:RestoreJob = '11111111-aaaa-bbbb-cccc-0000000000aa'
        $script:RequestedAt = [datetime]::new(2026, 11, 6, 8, 0, 0, [System.DateTimeKind]::Utc)
        $script:RunId = [string]$script:Context.RunId

        function New-RestDisk {
            [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
            param([string]$Name, [object]$Created = '2026-11-06T08:05:00.0000000Z', [object]$Tags = $null, [string]$ManagedBy = '')
            $properties = [ordered]@{ diskSizeGB = 30 }
            if ($null -ne $Created) { $properties['timeCreated'] = $Created }
            $disk = [ordered]@{ id = "$script:DisksPath/$Name"; name = $Name; location = 'westus'; properties = $properties }
            if ($ManagedBy.Length -gt 0) { $disk['managedBy'] = $ManagedBy }
            if ($null -ne $Tags) { $disk['tags'] = $Tags }
            $disk
        }

        function New-RestoreJobBody {
            [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
            param([string[]]$DiskId = @(), [string]$Shape = 'bag')
            $info = [ordered]@{ progressPercentage = 100.0 }
            switch ($Shape) {
                'bag' { $bag = [ordered]@{ 'Job Type' = 'Recover disks'; 'Target Resource Group' = 'rg-forge-dt-test' }; for ($i = 0; $i -lt $DiskId.Count; $i++) { $bag["Restored Disk $i"] = $DiskId[$i] }; $info['propertyBag'] = $bag }
                'list' { $info['restoredDisks'] = @($DiskId) }
                'nested' { $info['tasksList'] = @(@{ taskId = 'Restore'; details = @{ outputs = @(@{ disks = @($DiskId) }) } }) }
            }
            [ordered]@{ id = "$script:RsVault/backupJobs/$script:RestoreJob"; name = $script:RestoreJob; properties = [ordered]@{ status = 'Completed'; operation = 'Restore'; startTime = '2026-11-06T08:00:01.0000000Z'; extendedInfo = $info } }
        }

        function Set-DiskRoutes {
            [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
            [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseSingularNouns', '')]
            param([object[]]$Disk, [object]$Job = $null)
            $routes = @(@{ Method = 'GET'; Pattern = '/providers/Microsoft\.Compute/disks$'; Body = @{ value = @($Disk) } })
            if ($null -ne $Job) { $routes += @{ Method = 'GET'; Pattern = "/backupJobs/$script:RestoreJob`$"; Body = $Job } }
            [void](Set-AzRestRoutes -State $script:Az -Route $routes)
        }
    }

    BeforeEach {
        Clear-AzureBackupCallLog
        $script:Az = New-AzRestState
        [void](Set-AzRestRoutes -State $script:Az -Route @(@{ Method = '*'; Pattern = '.*'; Fail = @{ Status = 404; Code = 'ResourceNotFound' } }))
    }

    It 'returns a disk that the job lists and that was created after the request, though it carries no tag' -ForEach @(@{ Shape = 'bag' }, @{ Shape = 'list' }, @{ Shape = 'nested' }) {
        $disk = New-RestDisk -Name 'restored-os'
        Set-DiskRoutes -Disk @($disk) -Job (New-RestoreJobBody -DiskId @($disk.id) -Shape $Shape)
        $found = @(Get-AzureBackupRestoredDisk -Context $script:Context -VaultId $script:RsVault -JobId $script:RestoreJob -RequestedAt $script:RequestedAt)
        $found.Count | Should -Be 1
        $found[0].id | Should -BeExactly $disk.id
        $found[0].name | Should -BeExactly 'restored-os'
        $found[0].listedByJob | Should -BeTrue
        $found[0].taggedWithRun | Should -BeFalse
        $found[0].createdAt.Kind | Should -Be ([System.DateTimeKind]::Utc)
    }

    It 'returns a disk that carries the tag of this run, though the job lists nothing' {
        Set-DiskRoutes -Disk @((New-RestDisk -Name 'tagged-data' -Tags @{ drillId = $script:RunId })) -Job (New-RestoreJobBody)
        $found = @(Get-AzureBackupRestoredDisk -Context $script:Context -VaultId $script:RsVault -JobId $script:RestoreJob -RequestedAt $script:RequestedAt)
        $found.Count | Should -Be 1
        $found[0].taggedWithRun | Should -BeTrue
        $found[0].listedByJob | Should -BeFalse
    }

    It 'says that a disk is both listed and tagged when it is' {
        $disk = New-RestDisk -Name 'both' -Tags @{ drillId = $script:RunId }
        Set-DiskRoutes -Disk @($disk) -Job (New-RestoreJobBody -DiskId @($disk.id))
        $found = @(Get-AzureBackupRestoredDisk -Context $script:Context -VaultId $script:RsVault -JobId $script:RestoreJob -RequestedAt $script:RequestedAt)
        ($found[0].listedByJob -and $found[0].taggedWithRun) | Should -BeTrue
    }

    It 'returns nothing for <Name>' -ForEach @(
        @{ Name = 'a disk created a second before the request, though the job lists it'; Created = '2026-11-06T07:59:59.0000000Z'; Tags = @{ drillId = 'x' }; Listed = $true; Tag = '' }
        @{ Name = 'a disk created a tick before the request, though the job lists it'; Created = '2026-11-06T07:59:59.9999999Z'; Tags = $null; Listed = $true; Tag = '' }
        @{ Name = 'a disk created a tick before the request, though it carries the tag'; Created = '2026-11-06T07:59:59.9999999Z'; Tags = 'run'; Listed = $false; Tag = '' }
        @{ Name = 'a disk of another run'; Created = '2026-11-06T08:05:00.0000000Z'; Tags = @{ drillId = 'dr-20261105-ffffffff' }; Listed = $false; Tag = '' }
        @{ Name = 'a disk with no tag that the job does not list'; Created = '2026-11-06T08:05:00.0000000Z'; Tags = $null; Listed = $false; Tag = '' }
        @{ Name = 'a disk whose tag name is DRILLID and whose value is the run id'; Created = '2026-11-06T08:05:00.0000000Z'; Tags = @{ DRILLID = 'dr-20261105-0a1b2c3d' }; Listed = $false; Tag = '' }
        @{ Name = 'a disk whose tag name is DrillId and whose value is the run id'; Created = '2026-11-06T08:05:00.0000000Z'; Tags = @{ DrillId = 'dr-20261105-0a1b2c3d' }; Listed = $false; Tag = '' }
        @{ Name = 'a disk whose tag name has a zero-width space after it and whose value is the run id'; Created = '2026-11-06T08:05:00.0000000Z'; Tags = @{ ('drillId' + [string][char]0x200B) = 'dr-20261105-0a1b2c3d' }; Listed = $false; Tag = '' }
        @{ Name = 'a disk whose tag name has a soft hyphen inside it and whose value is the run id'; Created = '2026-11-06T08:05:00.0000000Z'; Tags = @{ ('drill' + [string][char]0xAD + 'Id') = 'dr-20261105-0a1b2c3d' }; Listed = $false; Tag = '' }
        @{ Name = 'a disk whose tag value has the run id in another letter case'; Created = '2026-11-06T08:05:00.0000000Z'; Tags = @{ drillId = 'DR-20261105-0A1B2C3D' }; Listed = $false; Tag = '' }
        @{ Name = 'a disk whose tag value holds a zero-width space'; Created = '2026-11-06T08:05:00.0000000Z'; Tags = @{ drillId = ('dr-20261105-0a1b2c3d' + [string][char]0x200B) }; Listed = $false; Tag = '' }
        @{ Name = 'a disk whose tag value is a list that holds the run id'; Created = '2026-11-06T08:05:00.0000000Z'; Tags = @{ drillId = @('dr-20261105-0a1b2c3d') }; Listed = $false; Tag = '' }
        @{ Name = 'a tagged disk with no creation time'; Created = $null; Tags = 'run'; Listed = $false; Tag = '' }
        @{ Name = 'a listed disk whose creation time has no zone'; Created = '2026-11-06T08:05:00'; Tags = $null; Listed = $true; Tag = '' }
        @{ Name = 'a listed disk whose creation time is not a time'; Created = 'recently'; Tags = $null; Listed = $true; Tag = '' }
        @{ Name = 'a listed disk whose creation time has eight fractional digits'; Created = '2026-11-06T08:05:00.12345678Z'; Tags = $null; Listed = $true; Tag = '' }
    ) {
        $tags = $Tags
        if ($tags -is [string] -and $tags -ceq 'run') { $tags = @{ drillId = $script:RunId } }
        $disk = New-RestDisk -Name 'candidate' -Created $Created -Tags $tags
        $listed = @()
        if ($Listed) { $listed = @($disk.id) }
        Set-DiskRoutes -Disk @($disk) -Job (New-RestoreJobBody -DiskId $listed)
        @(Get-AzureBackupRestoredDisk -Context $script:Context -VaultId $script:RsVault -JobId $script:RestoreJob -RequestedAt $script:RequestedAt).Count | Should -Be 0
    }

    It 'returns a disk created exactly when the request was made' {
        $disk = New-RestDisk -Name 'exact' -Created '2026-11-06T08:00:00.0000000Z'
        Set-DiskRoutes -Disk @($disk) -Job (New-RestoreJobBody -DiskId @($disk.id))
        @(Get-AzureBackupRestoredDisk -Context $script:Context -VaultId $script:RsVault -JobId $script:RestoreJob -RequestedAt $script:RequestedAt).Count | Should -Be 1
    }

    It 'returns nothing when the job lists no disk and none carries the tag' {
        Set-DiskRoutes -Disk @((New-RestDisk -Name 'a'), (New-RestDisk -Name 'b')) -Job (New-RestoreJobBody)
        @(Get-AzureBackupRestoredDisk -Context $script:Context -VaultId $script:RsVault -JobId $script:RestoreJob -RequestedAt $script:RequestedAt).Count | Should -Be 0
    }

    It 'gives each disk its managedBy, or no value for a disk that no VM holds' {
        $free = New-RestDisk -Name 'free'
        $held = New-RestDisk -Name 'held' -ManagedBy "$script:TwinBase/Microsoft.Compute/virtualMachines/vm-restored-1"
        Set-DiskRoutes -Disk @($free, $held) -Job (New-RestoreJobBody -DiskId @($free.id, $held.id))
        $found = @(Get-AzureBackupRestoredDisk -Context $script:Context -VaultId $script:RsVault -JobId $script:RestoreJob -RequestedAt $script:RequestedAt)
        $found.Count | Should -Be 2
        ($found | Where-Object { $_.name -ceq 'free' }).managedBy | Should -BeNullOrEmpty
        ($found | Where-Object { $_.name -ceq 'held' }).managedBy | Should -BeExactly "$script:TwinBase/Microsoft.Compute/virtualMachines/vm-restored-1"
        @($found | ForEach-Object { (@($_.PSObject.Properties.Name) -join ',') } | Select-Object -Unique) | Should -Be @('id,name,createdAt,managedBy,listedByJob,taggedWithRun')
    }

    It 'gives managedBy as no value at all, and not as an empty text, when the service sent <Name>' -ForEach @(
        @{ Name = 'an empty text'; Value = '' }
        @{ Name = 'null'; Value = $null }
        @{ Name = 'a number'; Value = 5 }
        @{ Name = 'a list'; Value = @('x') }
    ) {
        $disk = New-RestDisk -Name 'free-disk' -Tags @{ drillId = $script:RunId }
        $disk['managedBy'] = $Value
        Set-DiskRoutes -Disk @($disk)
        $found = @(Get-AzureBackupRestoredDisk -Context $script:Context -RequestedAt $script:RequestedAt)
        $found.Count | Should -Be 1
        ($null -eq $found[0].managedBy) | Should -BeTrue
    }

    It 'refuses <Name>, as an ArgumentException that asks for both, before any call' -ForEach @(
        @{ Name = 'a vault without a job'; Given = 'vault' }
        @{ Name = 'a job without a vault'; Given = 'job' }
    ) {
        $argument = @{}
        if ($Given -ceq 'vault') { $argument['VaultId'] = $script:RsVault } else { $argument['JobId'] = $script:RestoreJob }
        $failure = Get-Failure { Get-AzureBackupRestoredDisk -Context $script:Context -RequestedAt $script:RequestedAt @argument }
        $failure | Should -Not -BeNullOrEmpty
        $failure.Exception | Should -BeOfType ([System.ArgumentException])
        $failure.Exception.ParamName | Should -BeExactly 'JobId'
        $failure.Exception.Message | Should -Match 'together'
        $script:Az.Calls.Count | Should -Be 0
    }

    Context 'a tag bag that is a dictionary and not an object' {
        It 'reads the tag <Name> as tagged: <Tagged>' -ForEach @(
            @{ Name = 'drillId with the run id'; Tags = @{ drillId = 'dr-20261105-0a1b2c3d' }; Tagged = $true }
            @{ Name = 'DrillId with the run id'; Tags = @{ DrillId = 'dr-20261105-0a1b2c3d' }; Tagged = $false }
            @{ Name = 'DRILLID with the run id'; Tags = @{ DRILLID = 'dr-20261105-0a1b2c3d' }; Tagged = $false }
            @{ Name = 'drillId with a zero-width space after it and the run id'; Tags = @{ ('drillId' + [string][char]0x200B) = 'dr-20261105-0a1b2c3d' }; Tagged = $false }
            @{ Name = 'drillId with a soft hyphen inside it and the run id'; Tags = @{ ('drill' + [string][char]0xAD + 'Id') = 'dr-20261105-0a1b2c3d' }; Tagged = $false }
            @{ Name = 'drillId with the run id in capitals'; Tags = @{ drillId = 'DR-20261105-0A1B2C3D' }; Tagged = $false }
            @{ Name = 'drillId with the id of another run'; Tags = @{ drillId = 'dr-20261105-ffffffff' }; Tagged = $false }
            @{ Name = 'drillId with a list that holds the run id'; Tags = @{ drillId = @('dr-20261105-0a1b2c3d') }; Tagged = $false }
        ) {
            $page = @{ value = @(@{ id = "$script:DisksPath/dictionary-disk"; name = 'dictionary-disk'; properties = @{ timeCreated = '2026-11-06T08:05:00.0000000Z' }; tags = $Tags }) }
            Mock Invoke-ScanAzRest -ModuleName AzureBackupRest -MockWith ({ $page }.GetNewClosure())
            $found = @(Get-AzureBackupRestoredDisk -Context $script:Context -RequestedAt $script:RequestedAt)
            if ($Tagged) {
                $found.Count | Should -Be 1
                $found[0].taggedWithRun | Should -BeTrue
            }
            else { $found.Count | Should -Be 0 }
        }
    }

    It 'lists as a disk of the job only a text that is the whole id of a disk: <Name>' -ForEach @(
        @{ Name = 'the id itself'; Suffix = ''; Count = 1 }
        @{ Name = 'a text that continues the id with a segment'; Suffix = '/extra'; Count = 0 }
        @{ Name = 'a text that continues the id with a query'; Suffix = '?x=1'; Count = 0 }
        @{ Name = 'a text that continues the id with a line feed'; Suffix = "`n"; Count = 0 }
    ) {
        $id = "$script:DisksPath/restored-os"
        $job = New-RestoreJobBody -DiskId @("$id$Suffix")
        $listed = & (Get-Module AzureBackupRest) { param($Job) Get-RestListedDiskId -Job $Job } $job
        $listed.Count | Should -Be $Count
        if ($Count -gt 0) { $listed.Contains($id) | Should -BeTrue }
    }

    It 'matches the ids that the job lists without regard to letter case, and ignores a listed id that the group does not hold' {
        $disk = New-RestDisk -Name 'Restored-OS'
        $elsewhere = "/subscriptions/$script:Sub/resourceGroups/rg-forge-cell-src/providers/Microsoft.Compute/disks/source-os"
        Set-DiskRoutes -Disk @($disk) -Job (New-RestoreJobBody -DiskId @($disk.id.ToUpperInvariant(), $elsewhere))
        $found = @(Get-AzureBackupRestoredDisk -Context $script:Context -VaultId $script:RsVault -JobId $script:RestoreJob -RequestedAt $script:RequestedAt)
        $found.Count | Should -Be 1
        $found[0].id | Should -BeExactly $disk.id
    }

    It 'reads every page of the disks of the group' {
        $one = New-RestDisk -Name 'page-one-disk' -Tags @{ drillId = $script:RunId }
        $two = New-RestDisk -Name 'page-two-disk' -Tags @{ drillId = $script:RunId }
        $next = "https://management.azure.com$script:DisksPath`?api-version=2026-03-02&`$skiptoken=t1"
        [void](Set-AzRestRoutes -State $script:Az -Route @(
                @{ Method = 'GET'; Pattern = '/providers/Microsoft\.Compute/disks$'; RequireParameter = '$skiptoken'; Body = @{ value = @($two) } }
                @{ Method = 'GET'; Pattern = '/providers/Microsoft\.Compute/disks$'; Body = @{ value = @($one); nextLink = $next } }
                @{ Method = 'GET'; Pattern = "/backupJobs/$script:RestoreJob`$"; Body = (New-RestoreJobBody) }
            ))
        $found = @(Get-AzureBackupRestoredDisk -Context $script:Context -VaultId $script:RsVault -JobId $script:RestoreJob -RequestedAt $script:RequestedAt)
        @($found | ForEach-Object { $_.name } | Sort-Object) | Should -Be @('page-one-disk', 'page-two-disk')
    }

    It 'finds the tagged disks without a job when it is given none, and never reads a job then' {
        Set-DiskRoutes -Disk @((New-RestDisk -Name 'tagged-one' -Tags @{ drillId = $script:RunId }), (New-RestDisk -Name 'plain'))
        $found = @(Get-AzureBackupRestoredDisk -Context $script:Context -RequestedAt $script:RequestedAt)
        @($found | ForEach-Object { $_.name }) | Should -Be @('tagged-one')
        @($script:Az.Calls | Where-Object { $_.Path -match 'backupJobs' }).Count | Should -Be 0
    }

    It 'only reads, and only in the twin group and the vault' {
        $disk = New-RestDisk -Name 'restored-os'
        Set-DiskRoutes -Disk @($disk) -Job (New-RestoreJobBody -DiskId @($disk.id))
        [void](Get-AzureBackupRestoredDisk -Context $script:Context -VaultId $script:RsVault -JobId $script:RestoreJob -RequestedAt $script:RequestedAt)
        @($script:Az.Calls | Where-Object { $_.Method -cne 'GET' }).Count | Should -Be 0
        @($script:Az.Calls | ForEach-Object { $_.Path }) | ForEach-Object { $_ | Should -Match '^/subscriptions/[^/]+/resourceGroups/(rg-forge-dt-test|rg-vault)/' }
    }

    It 'refuses a request time of unspecified kind, which could be read an hour off, and takes a local one as the instant it is' {
        Set-DiskRoutes -Disk @((New-RestDisk -Name 'tagged-one' -Tags @{ drillId = $script:RunId }))
        { Get-AzureBackupRestoredDisk -Context $script:Context -RequestedAt ([datetime]::new(2026, 11, 6, 8, 0, 0, [System.DateTimeKind]::Unspecified)) } | Should -Throw
        @(Get-AzureBackupRestoredDisk -Context $script:Context -RequestedAt $script:RequestedAt.ToLocalTime()).Count | Should -Be 1
    }

    It 'passes a failed read through: a missing group is not an empty answer' {
        $failure = Get-Failure { Get-AzureBackupRestoredDisk -Context $script:Context -RequestedAt $script:RequestedAt }
        $failure.FullyQualifiedErrorId | Should -BeExactly 'ScanAzRestFailed'
    }
}

Describe 'New-RestoreResourceName' {

    It 'gives <Kind> the name <Expected>, from the run id and the index' -ForEach @(
        @{ Kind = 'General'; Expected = 'rst-0007-dr202611050a1b2c3d' }
        @{ Kind = 'WindowsComputer'; Expected = 'rst-0007-1b2c3d' }
        @{ Kind = 'StorageAccount'; Expected = 'rst0007r202611050a1b2c3d' }
    ) {
        New-RestoreResourceName -RunId 'dr-20261105-0a1b2c3d' -Index 7 -Kind $Kind | Should -BeExactly $Expected
    }

    It 'takes General as the kind when it is not given one, and rst as the prefix' {
        New-RestoreResourceName -RunId 'dr-20261105-0a1b2c3d' -Index 0 | Should -BeExactly 'rst-0000-dr202611050a1b2c3d'
    }

    It 'is deterministic: the same inputs give the same name, and another run or another index another one' {
        $one = New-RestoreResourceName -RunId 'dr-20261105-0a1b2c3d' -Index 3 -Kind WindowsComputer
        New-RestoreResourceName -RunId 'dr-20261105-0a1b2c3d' -Index 3 -Kind WindowsComputer | Should -BeExactly $one
        New-RestoreResourceName -RunId 'dr-20261105-0a1b2c3e' -Index 3 -Kind WindowsComputer | Should -Not -BeExactly $one
        New-RestoreResourceName -RunId 'dr-20261105-0a1b2c3d' -Index 4 -Kind WindowsComputer | Should -Not -BeExactly $one
    }

    It 'uses the prefix that it is given' {
        New-RestoreResourceName -RunId 'dr-1' -Index 1 -Prefix 'warm' | Should -BeExactly 'warm-0001-dr1'
        New-RestoreResourceName -RunId 'dr-1' -Index 1 -Prefix 'warm' -Kind StorageAccount | Should -BeExactly 'warm0001dr1'
    }

    It 'fits exactly 15 characters for a Windows computer: a run id longer than the room is cut from the front' {
        $name = New-RestoreResourceName -RunId 'dr-20261105-0a1b2c3d' -Index 1 -Kind WindowsComputer
        $name.Length | Should -Be 15
        $name | Should -BeExactly 'rst-0001-1b2c3d'
        (New-RestoreResourceName -RunId 'dr-20261105-0a1b2c3d' -Index 1 -Prefix 'abcde' -Kind WindowsComputer).Length | Should -Be 15
    }

    It 'refuses a prefix that leaves a Windows computer less than four characters of the run id' {
        { New-RestoreResourceName -RunId 'dr-20261105-0a1b2c3d' -Index 1 -Prefix 'abcdef' -Kind WindowsComputer } | Should -Throw
    }

    It 'fits exactly 63 characters for a general name, and never more' {
        $long = 'a' * 40
        $name = New-RestoreResourceName -RunId $long -Index 9999 -Prefix ('p' * 20) -Kind General
        $name.Length | Should -Be 63
        $name | Should -BeExactly (('p' * 20) + '-9999-' + ('a' * 37))
        (New-RestoreResourceName -RunId $long -Index 1 -Prefix ('p' * 19) -Kind General).Length | Should -Be 63
        (New-RestoreResourceName -RunId $long -Index 1 -Prefix 'p' -Kind General).Length | Should -Be 47
    }

    It 'fits exactly 24 characters for a storage account, and refuses a prefix that leaves less than four characters of the run id' {
        (New-RestoreResourceName -RunId ('a' * 40) -Index 1 -Prefix ('p' * 16) -Kind StorageAccount).Length | Should -Be 24
        (New-RestoreResourceName -RunId ('a' * 40) -Index 1 -Kind StorageAccount).Length | Should -Be 24
        { New-RestoreResourceName -RunId ('a' * 40) -Index 1 -Prefix ('p' * 17) -Kind StorageAccount } | Should -Throw
    }

    It 'gives a storage account 3 to 24 lower-case letters and digits, for every index and a run id with dashes' {
        foreach ($index in @(0, 1, 9, 10, 99, 100, 999, 1000, 9999)) {
            New-RestoreResourceName -RunId 'dr-20261105-0a1b2c3d' -Index $index -Kind StorageAccount | Should -MatchExactly '^[a-z0-9]{3,24}$'
        }
        New-RestoreResourceName -RunId 'a-b' -Index 1 -Prefix 'r' -Kind StorageAccount | Should -MatchExactly '^[a-z0-9]{3,24}$'
    }

    It 'gives a general name that starts with a letter, has no dash at its end and is a valid host name' {
        foreach ($runId in @('dr-1', 'a', '0-0', 'dr-20261105-0a1b2c3d', ('a-' * 19) + 'a')) {
            foreach ($kind in @('General', 'WindowsComputer')) {
                $name = New-RestoreResourceName -RunId $runId -Index 12 -Kind $kind
                $name | Should -MatchExactly '^[a-z][a-z0-9-]*[a-z0-9]$'
                $name | Should -Not -Match '^[0-9]+$'
            }
        }
    }

    It 'is unique inside a batch: 1,000 indices of one run give 1,000 names, each at most 15 characters for Windows' {
        $names = @(0..999 | ForEach-Object { New-RestoreResourceName -RunId 'dr-20261105-0a1b2c3d' -Index $_ -Kind WindowsComputer })
        $names.Count | Should -Be 1000
        @($names | Select-Object -Unique).Count | Should -Be 1000
        @($names | Where-Object { $_.Length -gt 15 }).Count | Should -Be 0
        $general = @(0..999 | ForEach-Object { New-RestoreResourceName -RunId ('a' * 40) -Index $_ -Prefix ('p' * 20) })
        @($general | Select-Object -Unique).Count | Should -Be 1000
        @($general | Where-Object { $_.Length -gt 63 }).Count | Should -Be 0
    }

    It 'keeps the part that tells the names of a batch apart in the first 30 characters' {
        $a = New-RestoreResourceName -RunId ('a' * 40) -Index 1 -Prefix ('p' * 20)
        $b = New-RestoreResourceName -RunId ('a' * 40) -Index 2 -Prefix ('p' * 20)
        $a.Substring(0, 30) | Should -Not -BeExactly $b.Substring(0, 30)
    }

    It 'refuses <Name>' -ForEach @(
        @{ Name = 'an index below zero'; Argument = @{ RunId = 'dr-1'; Index = -1 } }
        @{ Name = 'an index of 10000'; Argument = @{ RunId = 'dr-1'; Index = 10000 } }
        @{ Name = 'a run id in capitals'; Argument = @{ RunId = 'DR-1'; Index = 1 } }
        @{ Name = 'a run id that starts with a dash'; Argument = @{ RunId = '-dr'; Index = 1 } }
        @{ Name = 'a run id with a trailing line feed'; Argument = @{ RunId = "dr-1`n"; Index = 1 } }
        @{ Name = 'a run id of 41 characters'; Argument = @{ RunId = ('a' * 41); Index = 1 } }
        @{ Name = 'an empty run id'; Argument = @{ RunId = ''; Index = 1 } }
        @{ Name = 'a run id with an underscore'; Argument = @{ RunId = 'dr_1'; Index = 1 } }
        @{ Name = 'a run id with a zero-width space'; Argument = @{ RunId = ('dr-1' + [string][char]0x200B); Index = 1 } }
        @{ Name = 'a prefix in capitals'; Argument = @{ RunId = 'dr-1'; Index = 1; Prefix = 'Rst' } }
        @{ Name = 'a prefix that starts with a digit'; Argument = @{ RunId = 'dr-1'; Index = 1; Prefix = '1rst' } }
        @{ Name = 'a prefix with a dash'; Argument = @{ RunId = 'dr-1'; Index = 1; Prefix = 'r-st' } }
        @{ Name = 'a prefix of 21 characters'; Argument = @{ RunId = 'dr-1'; Index = 1; Prefix = ('p' * 21) } }
        @{ Name = 'an empty prefix'; Argument = @{ RunId = 'dr-1'; Index = 1; Prefix = '' } }
        @{ Name = 'a prefix with a trailing line feed'; Argument = @{ RunId = 'dr-1'; Index = 1; Prefix = "rst`n" } }
        @{ Name = 'a kind that does not exist'; Argument = @{ RunId = 'dr-1'; Index = 1; Kind = 'Linux' } }
    ) {
        { New-RestoreResourceName @Argument } | Should -Throw
    }
}

Describe 'Get-RestPagedItem, the bounded pager of both doors' {

    BeforeAll {
        $script:PagedPath = "$script:RsItem/recoveryPoints"
        $script:PagedLink = "https://management.azure.com$script:PagedPath`?api-version=2026-10-01&`$skipToken=abc"
    }

    BeforeEach {
        Clear-AzureBackupCallLog
        $script:Az = New-AzRestState
        [void](Set-AzRestRoutes -State $script:Az -Route @(@{ Method = '*'; Pattern = '.*'; Fail = @{ Status = 404; Code = 'ResourceNotFound' } }))
    }

    It 'returns the items of one page in a member named Item, and nothing else' {
        [void](Set-AzRestRoutes -State $script:Az -Route @(@{ Method = 'GET'; Pattern = '/recoveryPoints$'; Body = @{ value = @(@{ name = 'a' }, @{ name = 'b' }, @{ name = 'c' }) } }))
        $paged = Get-RestPagedItem -Context $script:Context -Door 'Backup' -Path $script:PagedPath
        (@($paged.PSObject.Properties.Name) -join ',') | Should -BeExactly 'Item'
        @($paged.Item | ForEach-Object { $_.name }) | Should -Be @('a', 'b', 'c')
        $script:Az.Calls.Count | Should -Be 1
        $script:Az.Calls[0].UriParameter.Count | Should -Be 0 -Because 'with no -UriParameter the first page is asked for with the api-version alone'
    }

    It 'gives an empty Item when the answer holds no list' {
        [void](Set-AzRestRoutes -State $script:Az -Route @(@{ Method = 'GET'; Pattern = '/recoveryPoints$'; Body = @{} }))
        @((Get-RestPagedItem -Context $script:Context -Door 'Backup' -Path $script:PagedPath).Item).Count | Should -Be 0
    }

    It 'follows a next link of the same path with its token as a parameter, and keeps the items of every page in order' {
        [void](Set-AzRestRoutes -State $script:Az -Route @(
                @{ Method = 'GET'; Pattern = '/recoveryPoints$'; RequireParameter = '$skipToken'; Body = @{ value = @(@{ name = 'c' }, @{ name = 'd' }) } }
                @{ Method = 'GET'; Pattern = '/recoveryPoints$'; Body = @{ value = @(@{ name = 'a' }, @{ name = 'b' }); nextLink = $script:PagedLink } }
            ))
        $paged = Get-RestPagedItem -Context $script:Context -Door 'Backup' -Path $script:PagedPath
        @($paged.Item | ForEach-Object { $_.name }) | Should -Be @('a', 'b', 'c', 'd')
        $script:Az.Calls.Count | Should -Be 2
        $script:Az.Calls[1].UriParameter['$skipToken'] | Should -BeExactly 'abc'
        $script:Az.Calls[1].Url | Should -Not -Match 'skipToken'
    }

    It 'sends the first parameter table on the first page only, and then what each next link carries' {
        $path = "/subscriptions/$script:Sub/providers/Microsoft.Compute/skus"
        $link = "https://management.azure.com$path`?api-version=2026-04-01&`$skiptoken=zzz"
        [void](Set-AzRestRoutes -State $script:Az -Route @(
                @{ Method = 'GET'; Pattern = '/skus$'; RequireParameter = '$skiptoken'; Body = @{ value = @(@{ name = 'two' }) } }
                @{ Method = 'GET'; Pattern = '/skus$'; Body = @{ value = @(@{ name = 'one' }); nextLink = $link } }
            ))
        $paged = Get-RestPagedItem -Context $script:Context -Door 'Twin' -Path $path -UriParameter @{ '$filter' = "location eq 'westus'" }
        @($paged.Item | ForEach-Object { $_.name }) | Should -Be @('one', 'two')
        $script:Az.Calls[0].UriParameter['$filter'] | Should -BeExactly "location eq 'westus'"
        $script:Az.Calls[1].UriParameter.ContainsKey('$filter') | Should -BeFalse -Because 'the next link says what the next page needs'
        $script:Az.Calls[1].UriParameter['$skiptoken'] | Should -BeExactly 'zzz'
    }

    It 'stops after 20 pages by default and says that the list is incomplete (the limit of the module)' {
        [void](Set-AzRestRoutes -State $script:Az -Route @(@{ Method = 'GET'; Pattern = '/recoveryPoints$'; Body = @{ value = @(); nextLink = $script:PagedLink } }))
        $failure = Get-Failure { Get-RestPagedItem -Context $script:Context -Door 'Backup' -Path $script:PagedPath }
        $failure.FullyQualifiedErrorId | Should -BeExactly 'AzureBackupListIncomplete'
        $script:Az.Calls.Count | Should -Be 20
    }

    It 'stops after <Limit> pages when -MaxPage says so' -ForEach @(
        @{ Limit = 1 }
        @{ Limit = 5 }
        @{ Limit = 19 }
        @{ Limit = 20 }
    ) {
        [void](Set-AzRestRoutes -State $script:Az -Route @(@{ Method = 'GET'; Pattern = '/recoveryPoints$'; Body = @{ value = @(); nextLink = $script:PagedLink } }))
        $failure = Get-Failure { Get-RestPagedItem -Context $script:Context -Door 'Backup' -Path $script:PagedPath -MaxPage $Limit }
        $failure.FullyQualifiedErrorId | Should -BeExactly 'AzureBackupListIncomplete'
        $script:Az.Calls.Count | Should -Be $Limit
    }

    It 'returns a list that ends on its last allowed page' {
        $sequence = @(1..5 | ForEach-Object { if ($_ -lt 5) { @{ value = @(@{ name = "p$_" }); nextLink = $script:PagedLink } } else { @{ value = @(@{ name = "p$_" }) } } })
        [void](Set-AzRestRoutes -State $script:Az -Route @(@{ Method = 'GET'; Pattern = '/recoveryPoints$'; Sequence = $sequence }))
        $paged = Get-RestPagedItem -Context $script:Context -Door 'Backup' -Path $script:PagedPath -MaxPage 5
        @($paged.Item).Count | Should -Be 5
        $script:Az.Calls.Count | Should -Be 5
    }

    It 'refuses a page limit of <Limit> before any call: it is from 1 to 20 and the module limit is never raised' -ForEach @(
        @{ Limit = 0 }
        @{ Limit = -1 }
        @{ Limit = 21 }
        @{ Limit = 500 }
    ) {
        $failure = Get-Failure { Get-RestPagedItem -Context $script:Context -Door 'Backup' -Path $script:PagedPath -MaxPage $Limit }
        $failure.Exception | Should -BeOfType ([System.ArgumentOutOfRangeException])
        $script:Az.Calls.Count | Should -Be 0
    }

    It 'refuses a next link that leads to <Name>, with the typed error, after the page that carried it' -ForEach @(
        @{ Name = 'another path'; Link = 'https://management.azure.com{other}?api-version=2026-10-01&$skipToken=a' }
        @{ Name = 'another host'; Link = 'https://evil.example{path}?api-version=2026-10-01&$skipToken=a' }
        @{ Name = 'no token'; Link = 'https://management.azure.com{path}?api-version=2026-10-01' }
        @{ Name = 'a text that is no link'; Link = 'not a link' }
        @{ Name = 'a parameter that is given twice'; Link = 'https://management.azure.com{path}?api-version=2026-10-01&$skipToken=a&$skipToken=b' }
        @{ Name = 'a host with a zero-width space after it'; Link = ('https://management.azure.com' + [string][char]0x200B + '{path}?api-version=2026-10-01&$skipToken=a') }
    ) {
        $link = $Link.Replace('{path}', $script:PagedPath).Replace('{other}', "$script:RsVault/backupProtectedItems")
        [void](Set-AzRestRoutes -State $script:Az -Route @(@{ Method = 'GET'; Pattern = '/recoveryPoints$'; Body = @{ value = @(@{ name = 'a' }); nextLink = $link } }))
        $failure = Get-Failure { Get-RestPagedItem -Context $script:Context -Door 'Backup' -Path $script:PagedPath }
        $failure.FullyQualifiedErrorId | Should -BeExactly 'AzureBackupListIncomplete'
        $script:Az.Calls.Count | Should -Be 1
    }

    It 'throws an error record whose exception is an InvalidOperationException, so that a caller that catches that type still works' {
        [void](Set-AzRestRoutes -State $script:Az -Route @(@{ Method = 'GET'; Pattern = '/recoveryPoints$'; Body = @{ value = @(); nextLink = 'not a link' } }))
        $failure = Get-Failure { Get-RestPagedItem -Context $script:Context -Door 'Backup' -Path $script:PagedPath }
        $failure.Exception | Should -BeOfType ([System.InvalidOperationException])
        $failure.CategoryInfo.Category | Should -BeExactly 'InvalidResult'
    }

    It 'reads through the door that was named: a Recovery Services path through the twin door is refused before az starts' {
        $failure = Get-Failure { Get-RestPagedItem -Context $script:Context -Door 'Twin' -Path $script:PagedPath }
        $failure.FullyQualifiedErrorId | Should -BeExactly 'TwinWriteRefused'
        $script:Az.Calls.Count | Should -Be 0
    }

    It 'sends reads only' {
        [void](Set-AzRestRoutes -State $script:Az -Route @(@{ Method = 'GET'; Pattern = '/recoveryPoints$'; Body = @{ value = @(@{ name = 'a' }) } }))
        [void](Get-RestPagedItem -Context $script:Context -Door 'Backup' -Path $script:PagedPath)
        @($script:Az.Calls | Where-Object { $_.Method -cne 'GET' }).Count | Should -Be 0
    }
}

Describe 'Get-BackupVaultNetworkReason, the network checks of a Backup vault from its own answer' {

    BeforeDiscovery {
        $approved = @(@{ properties = @{ privateLinkServiceConnectionState = @{ status = 'Approved' } } })
        $pending = @(@{ properties = @{ privateLinkServiceConnectionState = @{ status = 'Pending' } } })
        $table = @(
            @{ Name = 'no vault at all (a vault that was not found)'; Vault = $null; Endpoint = 'vault-not-found'; Dns = 'vault-not-found' }
            @{ Name = 'a vault that holds no properties'; Vault = @{ id = 'x' }; Endpoint = $null; Dns = $null }
            @{ Name = 'a vault whose properties name no network setting (a real Backup vault documents none)'; Vault = @{ properties = @{ provisioningState = 'Succeeded' } }; Endpoint = $null; Dns = $null }
            @{ Name = 'public network access Enabled'; Vault = @{ properties = @{ publicNetworkAccess = 'Enabled' } }; Endpoint = $null; Dns = $null }
            @{ Name = 'public network access Disabled and no private endpoint'; Vault = @{ properties = @{ publicNetworkAccess = 'Disabled' } }; Endpoint = 'no-private-endpoint'; Dns = $null }
            @{ Name = 'public network access Disabled and an empty list of endpoints'; Vault = @{ properties = @{ publicNetworkAccess = 'Disabled'; privateEndpointConnections = @() } }; Endpoint = 'no-private-endpoint'; Dns = $null }
            @{ Name = 'public network access Disabled and a list that holds a null'; Vault = @{ properties = @{ publicNetworkAccess = 'Disabled'; privateEndpointConnections = @($null) } }; Endpoint = 'no-private-endpoint'; Dns = $null }
            @{ Name = 'public network access Disabled and one pending private endpoint'; Vault = @{ properties = @{ publicNetworkAccess = 'Disabled'; privateEndpointConnections = $pending } }; Endpoint = 'private-endpoint-not-approved'; Dns = $null }
            @{ Name = 'public network access Disabled and one approved private endpoint (the zone cannot be judged from the vault answer)'; Vault = @{ properties = @{ publicNetworkAccess = 'Disabled'; privateEndpointConnections = $approved } }; Endpoint = $null; Dns = 'private-dns-not-evaluated' }
            @{ Name = 'public network access Disabled and a pending endpoint next to an approved one'; Vault = @{ properties = @{ publicNetworkAccess = 'Disabled'; privateEndpointConnections = @($pending[0], $approved[0]) } }; Endpoint = $null; Dns = 'private-dns-not-evaluated' }
            @{ Name = 'an endpoint whose status is Approved in lower case (a status is read as the service spells it)'; Vault = @{ properties = @{ publicNetworkAccess = 'Disabled'; privateEndpointConnections = @(@{ properties = @{ privateLinkServiceConnectionState = @{ status = 'approved' } } }) } }; Endpoint = 'private-endpoint-not-approved'; Dns = $null }
            @{ Name = 'an endpoint with no connection state'; Vault = @{ properties = @{ publicNetworkAccess = 'Disabled'; privateEndpointConnections = @(@{ properties = @{} }) } }; Endpoint = 'private-endpoint-not-approved'; Dns = $null }
        )
        # The spelling of the two words is pinned ordinally: a word that is not exactly Enabled or Disabled is unknown, never healthy.
        $unreadable = [ordered]@{
            'enabled in lower case'                        = 'enabled'
            'ENABLED in capitals'                          = 'ENABLED'
            'Enabled with a trailing space'                = 'Enabled '
            'Enabled with a leading space'                 = ' Enabled'
            'Enabled with a zero-width space after it'     = ('Enabled' + [string][char]0x200B)
            'Enabled with a zero-width space inside it'    = ('Ena' + [string][char]0x200B + 'bled')
            'Enabled with a soft hyphen inside it'         = ('Ena' + [string][char]0xAD + 'bled')
            'disabled in lower case'                       = 'disabled'
            'DISABLED in capitals'                         = 'DISABLED'
            'Disabled with a trailing space'               = 'Disabled '
            'Disabled with a zero-width space inside it'   = ('Disa' + [string][char]0x200B + 'bled')
            'a word of the family of Enabled'              = 'SecuredByPerimeter'
            'an empty text'                                = ''
            'a number'                                     = 1
            'a boolean'                                    = $true
            'a list that holds Enabled'                    = @('Enabled')
            'an object that holds Enabled'                 = @{ value = 'Enabled' }
        }
        foreach ($name in $unreadable.Keys) {
            $table += @{ Name = "public network access given as $name"; Vault = @{ properties = @{ publicNetworkAccess = $unreadable[$name] } }; Endpoint = 'vault-network-unreadable'; Dns = 'vault-network-unreadable' }
        }
        $script:NetworkCase = @(foreach ($row in $table) {
                @{ Name = $row.Name; Vault = $row.Vault; Id = 'private-endpoint'; Expect = $row.Endpoint }
                @{ Name = $row.Name; Vault = $row.Vault; Id = 'private-dns'; Expect = $row.Dns }
            })
    }

    It 'answers <Expect> for the check <Id> of <Name>' -ForEach $script:NetworkCase {
        $answer = Get-BackupVaultNetworkReason -Vault $Vault -Id $Id
        $answer | Should -BeExactly $Expect
    }

    It 'reads a vault as an object read from JSON exactly as it reads one as a table: <Id>' -ForEach @(
        @{ Id = 'private-endpoint'; Expect = $null }
        @{ Id = 'private-dns'; Expect = 'private-dns-not-evaluated' }
    ) {
        $vault = ConvertFrom-Json -InputObject '{"properties":{"publicNetworkAccess":"Disabled","privateEndpointConnections":[{"properties":{"privateLinkServiceConnectionState":{"status":"Approved"}}}]}}'
        Get-BackupVaultNetworkReason -Vault $vault -Id $Id | Should -BeExactly $Expect
    }

    It 'pins the spelling Enabled ordinally: a vault that says enabled is no vault that passes' {
        Get-BackupVaultNetworkReason -Vault @{ properties = @{ publicNetworkAccess = 'Enabled' } } -Id 'private-endpoint' | Should -BeNullOrEmpty
        Get-BackupVaultNetworkReason -Vault @{ properties = @{ publicNetworkAccess = 'enabled' } } -Id 'private-endpoint' | Should -BeExactly 'vault-network-unreadable'
        Get-BackupVaultNetworkReason -Vault @{ properties = @{ publicNetworkAccess = 'ENABLED' } } -Id 'private-dns' | Should -BeExactly 'vault-network-unreadable'
    }

    It 'knows two checks only, spelled as the stage-module framework spells them: <Id> is refused' -ForEach @(
        @{ Id = 'role' }
        @{ Id = 'Private-Endpoint' }
        @{ Id = 'private-dns ' }
        @{ Id = '' }
    ) {
        $failure = Get-Failure { Get-BackupVaultNetworkReason -Vault @{ properties = @{ publicNetworkAccess = 'Enabled' } } -Id $Id }
        $failure.FullyQualifiedErrorId | Should -BeLike 'ParameterArgumentValidationError*'
    }

    It 'changes nothing it is given and makes no call' {
        $vault = @{ properties = @{ publicNetworkAccess = 'Disabled'; privateEndpointConnections = @(@{ properties = @{ privateLinkServiceConnectionState = @{ status = 'Approved' } } }) } }
        $before = ConvertTo-Json -InputObject $vault -Depth 8 -Compress
        $script:Az = New-AzRestState
        [void](Get-BackupVaultNetworkReason -Vault $vault -Id 'private-dns')
        (ConvertTo-Json -InputObject $vault -Depth 8 -Compress) | Should -BeExactly $before
        $script:Az.Calls.Count | Should -Be 0
    }
}

Describe 'Get-BackupRoleDefinition, the one judge of the custom role of a vault identity' {

    BeforeDiscovery {
        # What the read of the role definitions of one name can answer and what the judge says about it. A row names a case that BeforeAll builds (a row cannot carry a script block that uses a
        # function of this file). The four words are the contract of the three providers: custom-role-missing, custom-role-ambiguous, role-definition-privileged and role-definition-invalid.
        $script:JudgeCase = @(
            @{ Name = 'no answer at all (the read of the group answered that it is not there)'; Case = 'answer-null'; Reason = 'custom-role-missing' }
            @{ Name = 'an answer with no role definition'; Case = 'value-empty'; Reason = 'custom-role-missing' }
            @{ Name = 'an answer with no value member'; Case = 'value-absent'; Reason = 'custom-role-missing' }
            @{ Name = 'an answer that is a text'; Case = 'answer-text'; Reason = 'custom-role-missing' }
            @{ Name = 'only a role definition of another name'; Case = 'other-name'; Reason = 'custom-role-missing' }
            @{ Name = 'a role definition whose name differs in letter case (the name is compared ordinally)'; Case = 'name-case'; Reason = 'custom-role-missing' }
            @{ Name = 'a role definition of the name that has no id'; Case = 'no-id'; Reason = 'custom-role-missing' }
            @{ Name = 'a role definition of the name whose id is a number'; Case = 'id-number'; Reason = 'custom-role-missing' }
            @{ Name = 'two role definitions of that name'; Case = 'two'; Reason = 'custom-role-ambiguous' }
            @{ Name = 'a custom role with the action *'; Case = 'star'; Reason = 'role-definition-privileged' }
            @{ Name = 'a custom role with a star for one provider'; Case = 'provider-star'; Reason = 'role-definition-privileged' }
            @{ Name = 'a custom role with the star read of Microsoft.Authorization'; Case = 'auth-star-read'; Reason = 'role-definition-privileged' }
            @{ Name = 'a custom role that writes a lock'; Case = 'lock-write'; Reason = 'role-definition-privileged' }
            @{ Name = 'a custom role that deletes a lock'; Case = 'lock-delete'; Reason = 'role-definition-privileged' }
            @{ Name = 'a custom role that writes role assignments'; Case = 'assignment-write'; Reason = 'role-definition-privileged' }
            @{ Name = 'a custom role with elevateAccess'; Case = 'elevate'; Reason = 'role-definition-privileged' }
            @{ Name = 'a custom role with an Authorization write in capitals'; Case = 'auth-capitals'; Reason = 'role-definition-privileged' }
            @{ Name = 'a custom role whose second block of permissions holds a privileged action'; Case = 'second-block'; Reason = 'role-definition-privileged' }
            @{ Name = 'a custom role with a star in its data actions'; Case = 'data-star'; Reason = 'role-definition-privileged' }
            @{ Name = 'a custom role with a star for one provider in its data actions'; Case = 'data-provider-star'; Reason = 'role-definition-privileged' }
            @{ Name = 'a custom role whose second block of permissions holds a star in its data actions'; Case = 'second-block-data-star'; Reason = 'role-definition-privileged' }
            @{ Name = 'a custom role with a star and an entry that is no operation of a provider'; Case = 'star-and-garbage'; Reason = 'role-definition-privileged' }
            @{ Name = 'a custom role with a data action that is a number'; Case = 'data-number'; Reason = 'role-definition-privileged' }
            @{ Name = 'a custom role with a data action that is null'; Case = 'data-null'; Reason = 'role-definition-privileged' }
            @{ Name = 'a custom role with a data action that is an empty text'; Case = 'data-empty'; Reason = 'role-definition-privileged' }
            @{ Name = 'a custom role with a data action that is an object'; Case = 'data-object'; Reason = 'role-definition-privileged' }
            @{ Name = 'a custom role whose second block holds a data action that is a number'; Case = 'second-block-data-number'; Reason = 'role-definition-privileged' }
            @{ Name = 'a star together with a block of permissions that is a text (privileged wins over invalid)'; Case = 'star-and-block-text'; Reason = 'role-definition-privileged' }
            @{ Name = 'a data action that is a number together with no action (privileged wins over invalid)'; Case = 'data-number-no-actions'; Reason = 'role-definition-privileged' }
            @{ Name = 'a custom role with no action'; Case = 'no-actions'; Reason = 'role-definition-invalid' }
            @{ Name = 'a custom role with no permissions'; Case = 'no-permissions'; Reason = 'role-definition-invalid' }
            @{ Name = 'a custom role with an action that is a number'; Case = 'action-number'; Reason = 'role-definition-invalid' }
            @{ Name = 'a custom role with an action that is null'; Case = 'action-null'; Reason = 'role-definition-invalid' }
            @{ Name = 'a custom role with an action that is an empty text'; Case = 'action-empty'; Reason = 'role-definition-invalid' }
            @{ Name = 'a custom role with an action that is no operation of a provider'; Case = 'action-format'; Reason = 'role-definition-invalid' }
            @{ Name = 'a custom role with an action that has a space at its end'; Case = 'action-space'; Reason = 'role-definition-invalid' }
            @{ Name = 'a custom role of another subscription'; Case = 'id-other-subscription'; Reason = 'role-definition-invalid' }
            @{ Name = 'a custom role of a management group'; Case = 'id-management-group'; Reason = 'role-definition-invalid' }
            @{ Name = 'a custom role whose id is a bare GUID'; Case = 'id-bare-guid'; Reason = 'role-definition-invalid' }
            @{ Name = 'a custom role whose id does not end in a GUID'; Case = 'id-no-guid'; Reason = 'role-definition-invalid' }
            @{ Name = 'a block of permissions that is a text'; Case = 'block-text'; Reason = 'role-definition-invalid' }
            @{ Name = 'a block of permissions that is a number'; Case = 'block-number'; Reason = 'role-definition-invalid' }
            @{ Name = 'a block of permissions that is null'; Case = 'block-null'; Reason = 'role-definition-invalid' }
            @{ Name = 'a block of permissions that is a list'; Case = 'block-list'; Reason = 'role-definition-invalid' }
            @{ Name = 'a block that is a text next to a good block (the good block does not rescue it)'; Case = 'block-text-next-to-good'; Reason = 'role-definition-invalid' }
            @{ Name = 'permissions that are a text and not a list of blocks'; Case = 'permissions-text'; Reason = 'role-definition-invalid' }
        )
        # Definitions that may be granted: the judge returns the id and every action exactly as read, in the order read, none left out and none added.
        $script:JudgeAccept = @(
            @{ Name = 'the plain role'; Case = 'ok-plain'; Id = 'role'; Actions = @('Microsoft.Compute/disks/read', 'Microsoft.Compute/disks/write') }
            @{ Name = 'actions in two blocks of permissions'; Case = 'ok-two-blocks'; Id = 'role'; Actions = @('Microsoft.Compute/disks/read', 'Microsoft.Compute/disks/write', 'Microsoft.Network/networkInterfaces/read') }
            @{ Name = 'an action that is listed twice'; Case = 'ok-duplicate'; Id = 'role'; Actions = @('Microsoft.Compute/disks/read', 'Microsoft.Compute/disks/read', 'Microsoft.Compute/disks/write') }
            @{ Name = 'actions in another order than sorted'; Case = 'ok-order'; Id = 'role'; Actions = @('Microsoft.Compute/disks/write', 'Microsoft.Compute/disks/read') }
            @{ Name = 'an explicit read of Microsoft.Authorization among the actions'; Case = 'ok-auth-read'; Id = 'role'; Actions = @('Microsoft.Compute/disks/read', 'Microsoft.Compute/disks/write', 'Microsoft.Authorization/roleDefinitions/read') }
            @{ Name = 'data actions that hold no star (the actions alone are handed over)'; Case = 'ok-data'; Id = 'role'; Actions = @('Microsoft.Compute/disks/read', 'Microsoft.Compute/disks/write') }
            @{ Name = 'an id written in capitals (an id is matched ignoring letter case and returned as read)'; Case = 'ok-id-capitals'; Id = 'capitals'; Actions = @('Microsoft.Compute/disks/read', 'Microsoft.Compute/disks/write') }
            @{ Name = 'a definition of another name next to the right one (the other is not taken)'; Case = 'ok-other-next'; Id = 'role'; Actions = @('Microsoft.Compute/disks/read', 'Microsoft.Compute/disks/write') }
            @{ Name = 'a definition of the name that has no id next to the right one (it does not count: not two)'; Case = 'ok-no-id-next'; Id = 'role'; Actions = @('Microsoft.Compute/disks/read', 'Microsoft.Compute/disks/write') }
            @{ Name = 'members that the judge does not read (a description, notActions, a type)'; Case = 'ok-extra-members'; Id = 'role'; Actions = @('Microsoft.Compute/disks/read', 'Microsoft.Compute/disks/write') }
            @{ Name = 'an answer that was read from JSON'; Case = 'ok-json'; Id = 'role'; Actions = @('Microsoft.Compute/disks/read', 'Microsoft.Compute/disks/write') }
        )
    }

    BeforeAll {
        $script:RoleName = 'Forge Backup Example Restore Target'
        $script:RoleId = "/subscriptions/$script:Sub/providers/Microsoft.Authorization/roleDefinitions/33333333-3333-3333-3333-333333333333"
        $script:OtherRoleId = "/subscriptions/$script:Sub/providers/Microsoft.Authorization/roleDefinitions/44444444-4444-4444-4444-444444444444"
        $script:RoleBase = @('Microsoft.Compute/disks/read', 'Microsoft.Compute/disks/write')

        function New-RolePermission {
            [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'A helper of a test: it builds a table in memory and changes no state.')]
            param([AllowEmptyCollection()][object[]]$Action = @(), [AllowEmptyCollection()][object[]]$DataAction = @())
            @{ actions = @($Action); dataActions = @($DataAction); notActions = @(); notDataActions = @() }
        }

        function New-RoleItem {
            [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'A helper of a test: it builds a table in memory and changes no state.')]
            param([AllowEmptyCollection()][object[]]$Permission = @(), [string]$Id = '', [string]$Name = '')
            $definitionId = $(if ($Id.Length -gt 0) { $Id } else { $script:RoleId })
            $roleName = $(if ($Name.Length -gt 0) { $Name } else { $script:RoleName })
            @{ id = $definitionId; name = ($definitionId.Split('/'))[-1]; type = 'Microsoft.Authorization/roleDefinitions'; properties = @{ roleName = $roleName; type = 'CustomRole'; permissions = @($Permission) } }
        }

        # The answer of the read for one case; each case changes one thing of the plain role.
        function Get-RoleAnswer {
            param([Parameter(Mandatory)][string]$Case)
            $base = $script:RoleBase
            $plain = New-RolePermission -Action $base
            switch -CaseSensitive ($Case) {
                'answer-null' { $null }
                'value-empty' { @{ value = @() } }
                'value-absent' { @{ nextLink = $null } }
                'answer-text' { 'a text' }
                'other-name' { @{ value = @(New-RoleItem -Name 'Forge Backup Other Restore Target' -Permission @($plain)) } }
                'name-case' { @{ value = @(New-RoleItem -Name $script:RoleName.ToLowerInvariant() -Permission @($plain)) } }
                'no-id' { $item = New-RoleItem -Permission @($plain); [void]$item.Remove('id'); @{ value = @($item) } }
                'id-number' { $item = New-RoleItem -Permission @($plain); $item['id'] = 5; @{ value = @($item) } }
                'two' { @{ value = @((New-RoleItem -Permission @($plain)), (New-RoleItem -Id $script:OtherRoleId -Permission @($plain))) } }
                'star' { @{ value = @(New-RoleItem -Permission @(New-RolePermission -Action @('*'))) } }
                'provider-star' { @{ value = @(New-RoleItem -Permission @(New-RolePermission -Action ($base + 'Microsoft.Compute/*'))) } }
                'auth-star-read' { @{ value = @(New-RoleItem -Permission @(New-RolePermission -Action ($base + 'Microsoft.Authorization/*/read'))) } }
                'lock-write' { @{ value = @(New-RoleItem -Permission @(New-RolePermission -Action ($base + 'Microsoft.Authorization/locks/write'))) } }
                'lock-delete' { @{ value = @(New-RoleItem -Permission @(New-RolePermission -Action ($base + 'Microsoft.Authorization/locks/delete'))) } }
                'assignment-write' { @{ value = @(New-RoleItem -Permission @(New-RolePermission -Action ($base + 'Microsoft.Authorization/roleAssignments/write'))) } }
                'elevate' { @{ value = @(New-RoleItem -Permission @(New-RolePermission -Action ($base + 'Microsoft.Authorization/elevateAccess/action'))) } }
                'auth-capitals' { @{ value = @(New-RoleItem -Permission @(New-RolePermission -Action ($base + 'MICROSOFT.AUTHORIZATION/locks/write'))) } }
                'second-block' { @{ value = @(New-RoleItem -Permission @($plain, (New-RolePermission -Action @('Microsoft.Authorization/locks/write')))) } }
                'data-star' { @{ value = @(New-RoleItem -Permission @(New-RolePermission -Action $base -DataAction @('*'))) } }
                'data-provider-star' { @{ value = @(New-RoleItem -Permission @(New-RolePermission -Action $base -DataAction @('Microsoft.Storage/storageAccounts/blobServices/containers/blobs/*'))) } }
                'second-block-data-star' { @{ value = @(New-RoleItem -Permission @($plain, (New-RolePermission -Action @() -DataAction @('*')))) } }
                'star-and-garbage' { @{ value = @(New-RoleItem -Permission @(New-RolePermission -Action ($base + '*' + 'disks/read'))) } }
                'data-number' { @{ value = @(New-RoleItem -Permission @(New-RolePermission -Action $base -DataAction @(5))) } }
                'data-null' { @{ value = @(New-RoleItem -Permission @(New-RolePermission -Action $base -DataAction @($null))) } }
                'data-empty' { @{ value = @(New-RoleItem -Permission @(New-RolePermission -Action $base -DataAction @(''))) } }
                'data-object' { @{ value = @(New-RoleItem -Permission @(New-RolePermission -Action $base -DataAction @(@{ name = 'x' }))) } }
                'second-block-data-number' { @{ value = @(New-RoleItem -Permission @($plain, (New-RolePermission -Action @() -DataAction @(5)))) } }
                'star-and-block-text' { @{ value = @(New-RoleItem -Permission @((New-RolePermission -Action @('*')), 'a text')) } }
                'data-number-no-actions' { @{ value = @(New-RoleItem -Permission @(New-RolePermission -Action @() -DataAction @(5))) } }
                'no-actions' { @{ value = @(New-RoleItem -Permission @(New-RolePermission -Action @())) } }
                'no-permissions' { @{ value = @(New-RoleItem -Permission @()) } }
                'action-number' { @{ value = @(New-RoleItem -Permission @(New-RolePermission -Action ($base + 5))) } }
                'action-null' { @{ value = @(New-RoleItem -Permission @(New-RolePermission -Action ($base + $null))) } }
                'action-empty' { @{ value = @(New-RoleItem -Permission @(New-RolePermission -Action ($base + ''))) } }
                'action-format' { @{ value = @(New-RoleItem -Permission @(New-RolePermission -Action ($base + 'disks/read'))) } }
                'action-space' { @{ value = @(New-RoleItem -Permission @(New-RolePermission -Action ($base + 'Microsoft.Compute/disks/read '))) } }
                'id-other-subscription' { @{ value = @(New-RoleItem -Id '/subscriptions/00000000-0000-0000-0000-000000000002/providers/Microsoft.Authorization/roleDefinitions/33333333-3333-3333-3333-333333333333' -Permission @($plain)) } }
                'id-management-group' { @{ value = @(New-RoleItem -Id '/providers/Microsoft.Management/managementGroups/mg-forge/providers/Microsoft.Authorization/roleDefinitions/33333333-3333-3333-3333-333333333333' -Permission @($plain)) } }
                'id-bare-guid' { @{ value = @(New-RoleItem -Id '33333333-3333-3333-3333-333333333333' -Permission @($plain)) } }
                'id-no-guid' { @{ value = @(New-RoleItem -Id "/subscriptions/$script:Sub/providers/Microsoft.Authorization/roleDefinitions/not-a-guid" -Permission @($plain)) } }
                'block-text' { @{ value = @(New-RoleItem -Permission @('a text')) } }
                'block-number' { @{ value = @(New-RoleItem -Permission @(5)) } }
                'block-null' { @{ value = @(New-RoleItem -Permission @($null)) } }
                'block-list' { @{ value = @(New-RoleItem -Permission @(, @($plain))) } }
                'block-text-next-to-good' { @{ value = @(New-RoleItem -Permission @($plain, 'a text')) } }
                'permissions-text' { $item = New-RoleItem -Permission @($plain); $item['properties']['permissions'] = 'a text'; @{ value = @($item) } }
                'ok-plain' { @{ value = @(New-RoleItem -Permission @($plain)) } }
                'ok-two-blocks' { @{ value = @(New-RoleItem -Permission @($plain, (New-RolePermission -Action @('Microsoft.Network/networkInterfaces/read')))) } }
                'ok-duplicate' { @{ value = @(New-RoleItem -Permission @(New-RolePermission -Action @('Microsoft.Compute/disks/read', 'Microsoft.Compute/disks/read', 'Microsoft.Compute/disks/write'))) } }
                'ok-order' { @{ value = @(New-RoleItem -Permission @(New-RolePermission -Action @('Microsoft.Compute/disks/write', 'Microsoft.Compute/disks/read'))) } }
                'ok-auth-read' { @{ value = @(New-RoleItem -Permission @(New-RolePermission -Action ($base + 'Microsoft.Authorization/roleDefinitions/read'))) } }
                'ok-data' { @{ value = @(New-RoleItem -Permission @(New-RolePermission -Action $base -DataAction @('Microsoft.Storage/storageAccounts/blobServices/containers/blobs/read'))) } }
                'ok-id-capitals' { @{ value = @(New-RoleItem -Id $script:RoleId.ToUpperInvariant() -Permission @($plain)) } }
                'ok-other-next' { @{ value = @((New-RoleItem -Name 'Forge Backup Other Restore Target' -Id $script:OtherRoleId -Permission @($plain)), (New-RoleItem -Permission @($plain))) } }
                'ok-no-id-next' { $stray = New-RoleItem -Id $script:OtherRoleId -Permission @($plain); [void]$stray.Remove('id'); @{ value = @($stray, (New-RoleItem -Permission @($plain))) } }
                'ok-extra-members' {
                    $item = New-RoleItem -Permission @($plain)
                    $item['properties']['description'] = 'a description'
                    $item['properties']['permissions'][0]['notActions'] = @('Microsoft.Compute/disks/delete')
                    @{ value = @($item); nextLink = $null }
                }
                'ok-json' { ConvertFrom-Json -InputObject ('{"value":[{"id":"' + $script:RoleId + '","properties":{"roleName":"' + $script:RoleName + '","permissions":[{"actions":["Microsoft.Compute/disks/read","Microsoft.Compute/disks/write"],"dataActions":[]}]}}]}') }
                default { throw "The role case $Case is not known." }
            }
        }
    }

    It 'judges <Name>: the reason is <Reason>, no id is handed over and no action either' -ForEach $script:JudgeCase {
        $judged = Get-BackupRoleDefinition -Answer (Get-RoleAnswer -Case $Case) -RoleName $script:RoleName -SubscriptionId $script:Sub
        $judged.Reason | Should -BeExactly $Reason
        $judged.Id | Should -BeNullOrEmpty
        @($judged.Actions).Count | Should -Be 0
    }

    It 'lets <Name> through: no reason, the id and the actions exactly as they were read' -ForEach $script:JudgeAccept {
        $judged = Get-BackupRoleDefinition -Answer (Get-RoleAnswer -Case $Case) -RoleName $script:RoleName -SubscriptionId $script:Sub
        $judged.Reason | Should -BeNullOrEmpty
        $judged.Id | Should -BeExactly $(if ($Id -ceq 'capitals') { $script:RoleId.ToUpperInvariant() } else { $script:RoleId })
        $judged.Actions | Should -BeOfType ([string])
        ($judged.Actions -join '|') | Should -BeExactly ($Actions -join '|')
    }

    It 'judges a definition that was read from JSON as it judges one that was built as a table, for a star, a data action that is a number and a block that is a text' -ForEach @(
        @{ Json = '"actions":["*"],"dataActions":[]'; Reason = 'role-definition-privileged' }
        @{ Json = '"actions":["Microsoft.Compute/disks/read"],"dataActions":[5]'; Reason = 'role-definition-privileged' }
        @{ Json = '"actions":["Microsoft.Compute/disks/read"],"dataActions":[null]'; Reason = 'role-definition-privileged' }
        @{ Json = '"actions":[],"dataActions":[]'; Reason = 'role-definition-invalid' }
    ) {
        $text = '{"value":[{"id":"' + $script:RoleId + '","properties":{"roleName":"' + $script:RoleName + '","permissions":[{' + $Json + '}]}}]}'
        (Get-BackupRoleDefinition -Answer (ConvertFrom-Json -InputObject $text) -RoleName $script:RoleName -SubscriptionId $script:Sub).Reason | Should -BeExactly $Reason
        $blockText = '{"value":[{"id":"' + $script:RoleId + '","properties":{"roleName":"' + $script:RoleName + '","permissions":["a text"]}}]}'
        (Get-BackupRoleDefinition -Answer (ConvertFrom-Json -InputObject $blockText) -RoleName $script:RoleName -SubscriptionId $script:Sub).Reason | Should -BeExactly 'role-definition-invalid'
    }

    It 'takes the subscription of the twin as the only one whose role definitions count, and the name as given' {
        $answer = Get-RoleAnswer -Case 'ok-plain'
        (Get-BackupRoleDefinition -Answer $answer -RoleName $script:RoleName -SubscriptionId $script:OtherSub).Reason | Should -BeExactly 'role-definition-invalid'
        (Get-BackupRoleDefinition -Answer $answer -RoleName 'Forge Backup Other Restore Target' -SubscriptionId $script:Sub).Reason | Should -BeExactly 'custom-role-missing'
    }

    It 'answers exactly Id, Actions and Reason, and the actions are a list of text even when there is one' {
        $judged = Get-BackupRoleDefinition -Answer @{ value = @(New-RoleItem -Permission @(New-RolePermission -Action @('Microsoft.Compute/disks/read'))) } -RoleName $script:RoleName -SubscriptionId $script:Sub
        @($judged.PSObject.Properties.Name) | Should -Be @('Id', 'Actions', 'Reason')
        , $judged.Actions | Should -BeOfType ([string[]])
        $judged.Actions.Count | Should -Be 1
    }

    It 'changes nothing it is given and makes no call' {
        $answer = Get-RoleAnswer -Case 'ok-two-blocks'
        $before = ConvertTo-Json -InputObject $answer -Depth 12 -Compress
        $script:Az = New-AzRestState
        [void](Get-BackupRoleDefinition -Answer $answer -RoleName $script:RoleName -SubscriptionId $script:Sub)
        (ConvertTo-Json -InputObject $answer -Depth 12 -Compress) | Should -BeExactly $before
        $script:Az.Calls.Count | Should -Be 0
    }

    It 'refuses a missing name or subscription and an empty one before it judges anything' -ForEach @(
        @{ Name = 'an empty role name'; Arguments = @{ Answer = $null; RoleName = ''; SubscriptionId = '00000000-0000-0000-0000-000000000003' } }
        @{ Name = 'an empty subscription'; Arguments = @{ Answer = $null; RoleName = 'Forge Backup Example Restore Target'; SubscriptionId = '' } }
    ) {
        $arguments = $Arguments
        $failure = Get-Failure { Get-BackupRoleDefinition @arguments }
        $failure.FullyQualifiedErrorId | Should -BeLike 'ParameterArgumentValidationError*'
    }
}

Describe 'the restore lease: one record of a restore request for a run, a provider and a key' {

    BeforeAll {
        $script:LeaseKey = "/subscriptions/$script:Sub/resourceGroups/rg-forge-dt-test/providers/Microsoft.Compute/virtualMachines/rst-0000-0a1b2c3d"
        $script:LeaseAt = [datetime]::new(2026, 11, 14, 8, 1, 2, [System.DateTimeKind]::Utc).AddTicks(1234567)
        $script:LeaseJob = '11111111-aaaa-bbbb-cccc-000000000001'
        $script:LeaseRun = 'dr-20261105-0a1b2c3d'

        # A context whose artifacts folder is a new folder of $TestDrive that does not exist yet.
        function New-LeaseContext {
            [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
            param([string]$RunId = $script:LeaseRun)
            New-RestoreTestContext -RunId $RunId -ArtifactsDir (Join-Path $TestDrive ('lease-' + [guid]::NewGuid().ToString('N')))
        }

        function Get-LeaseFile {
            param([Parameter(Mandatory)][pscustomobject]$Context)
            , @(Get-ChildItem -LiteralPath $Context.ArtifactsDir -File -Force -ErrorAction SilentlyContinue)
        }

        function Get-LeaseHash {
            param([Parameter(Mandatory)][string]$Key)
            [System.Convert]::ToHexString([System.Security.Cryptography.SHA256]::HashData([System.Text.Encoding]::UTF8.GetBytes($Key.ToLowerInvariant()))).Substring(0, 12).ToLowerInvariant()
        }

        # The text of the one lease file of a context, as the ordered members of its JSON.
        function Read-LeaseMember {
            param([Parameter(Mandatory)][pscustomobject]$Context)
            $file = @(Get-LeaseFile -Context $Context)
            $document = [System.Text.Json.JsonDocument]::Parse([System.IO.File]::ReadAllText($file[0].FullName))
            try {
                $member = [ordered]@{}
                foreach ($property in $document.RootElement.EnumerateObject()) {
                    $kind = $property.Value.ValueKind
                    $member[$property.Name] = $(if ($kind -eq [System.Text.Json.JsonValueKind]::Null) { $null } elseif ($kind -eq [System.Text.Json.JsonValueKind]::Number) { $property.Value.GetInt64() } else { $property.Value.GetString() })
                }
                $member
            }
            finally { $document.Dispose() }
        }

        function New-FailureRecord {
            [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
            param([Parameter(Mandatory)][string]$Kind, [object]$Status)
            if ($Kind -ceq 'failed') { return [System.Management.Automation.ErrorRecord]::new([ScanAzRestFailed]::new(1, $Status, 'ServiceCode', [string[]]@(), 'az rest POST failed.'), 'ScanAzRestFailed', [System.Management.Automation.ErrorCategory]::InvalidOperation, $null) }
            if ($Kind -ceq 'throttled') { return [System.Management.Automation.ErrorRecord]::new([AzureBackupThrottled]::new('throttled', $Status, 'TooManyRequests', 'The service throttled the request.'), 'AzureBackupThrottled', [System.Management.Automation.ErrorCategory]::LimitsExceeded, $null) }
            if ($Kind -ceq 'write-refused') { return [System.Management.Automation.ErrorRecord]::new([AzureBackupWriteRefused]::new('post-action', 'refused'), 'AzureBackupWriteRefused', [System.Management.Automation.ErrorCategory]::PermissionDenied, $null) }
            if ($Kind -ceq 'az-refused') { return [System.Management.Automation.ErrorRecord]::new([ScanAzRestRefused]::new('The parameter -Uri cannot be passed to az safely.'), 'ScanAzRestRefused', [System.Management.Automation.ErrorCategory]::InvalidOperation, $null) }
            if ($Kind -ceq 'deadline') { return [System.Management.Automation.ErrorRecord]::new([ScanDeadlineExceeded]::new('The module deadline passed before the request was sent.'), 'ScanDeadlineExceeded', [System.Management.Automation.ErrorCategory]::InvalidOperation, $null) }
            [System.Management.Automation.ErrorRecord]::new([System.InvalidOperationException]::new('something else'), 'SomethingElse', [System.Management.Automation.ErrorCategory]::InvalidOperation, $null)
        }
    }

    AfterEach {
        Remove-Variable -Name LeaseMockState -Scope Global -ErrorAction SilentlyContinue
    }

    It 'answers nothing and writes nothing when the context has no artifacts folder or a folder that is not a full path (a call with no folder runs as it did before the lease)' -ForEach @(
        @{ Folder = '' }
        @{ Folder = '   ' }
        @{ Folder = 'relative-lease-folder' }
        @{ Folder = '.\relative-lease-folder' }
    ) {
        # A relative folder is resolved against the current directory: start in an empty folder of $TestDrive, so that a write that must not happen shows there and leaves nothing in the repository.
        $start = Join-Path $TestDrive ('start-' + [guid]::NewGuid().ToString('N'))
        [void](New-Item -ItemType Directory -Path $start)
        Push-Location -LiteralPath $start
        try {
            $context = New-LeaseContext
            Add-Member -InputObject $context -NotePropertyName 'ArtifactsDir' -NotePropertyValue $Folder -Force
            Set-RestoreLease -Context $context -Provider 'azure-backup-vm' -Key $script:LeaseKey -State 'requested' -RequestedAt $script:LeaseAt | Should -BeNullOrEmpty
            Get-RestoreLease -Context $context -Provider 'azure-backup-vm' -Key $script:LeaseKey | Should -BeNullOrEmpty
            @(Get-ChildItem -LiteralPath $start -Force).Count | Should -Be 0
        }
        finally { Pop-Location }
    }

    It 'answers nothing when no lease was written, and does not create the folder by asking' {
        $context = New-LeaseContext
        Get-RestoreLease -Context $context -Provider 'azure-backup-vm' -Key $script:LeaseKey | Should -BeNullOrEmpty
        Test-Path -LiteralPath $context.ArtifactsDir | Should -BeFalse
    }

    It 'writes the record of a request as one file of the artifacts folder: its name, its eight members in order, ASCII, and no temporary file left' {
        $context = New-LeaseContext
        $lease = Set-RestoreLease -Context $context -Provider 'azure-backup-vm' -Key $script:LeaseKey -State 'requested' -RequestedAt $script:LeaseAt -VaultId $script:RsVault
        $lease | Should -Not -BeNullOrEmpty
        $file = @(Get-LeaseFile -Context $context)
        $file.Count | Should -Be 1
        $file[0].Name | Should -BeExactly "restore-lease-azure-backup-vm-$script:LeaseRun-$(Get-LeaseHash -Key $script:LeaseKey).json"
        $bytes = [System.IO.File]::ReadAllBytes($file[0].FullName)
        @($bytes | Where-Object { $_ -gt 127 }).Count | Should -Be 0
        $text = [System.Text.Encoding]::ASCII.GetString($bytes)
        $text.Contains("`r") | Should -BeFalse
        $text.EndsWith("`n") | Should -BeTrue
        $member = Read-LeaseMember -Context $context
        (@($member.Keys) -join ',') | Should -BeExactly 'schemaVersion,runId,provider,key,state,requestedAt,jobId,vaultId'
        $member['schemaVersion'] | Should -Be 1
        $member['runId'] | Should -BeExactly $script:LeaseRun
        $member['provider'] | Should -BeExactly 'azure-backup-vm'
        $member['key'] | Should -BeExactly $script:LeaseKey
        $member['state'] | Should -BeExactly 'requested'
        $member['requestedAt'] | Should -BeExactly '2026-11-14T08:01:02.1234567Z'
        $member['jobId'] | Should -BeNullOrEmpty
        $member['vaultId'] | Should -BeExactly $script:RsVault
    }

    It 'reads back what it wrote, as the record with its instant to the tick in UTC, and the same record is what the write answers' {
        $context = New-LeaseContext
        $written = Set-RestoreLease -Context $context -Provider 'azure-backup-vm' -Key $script:LeaseKey -State 'accepted' -RequestedAt $script:LeaseAt -JobId $script:LeaseJob -VaultId $script:RsVault
        $read = Get-RestoreLease -Context $context -Provider 'azure-backup-vm' -Key $script:LeaseKey
        foreach ($lease in @($written, $read)) {
            (@($lease.PSObject.Properties.Name) -join ',') | Should -BeExactly 'SchemaVersion,RunId,Provider,Key,State,RequestedAt,JobId,VaultId'
            $lease.SchemaVersion | Should -Be 1
            $lease.RunId | Should -BeExactly $script:LeaseRun
            $lease.Provider | Should -BeExactly 'azure-backup-vm'
            $lease.Key | Should -BeExactly $script:LeaseKey
            $lease.State | Should -BeExactly 'accepted'
            $lease.RequestedAt.Kind | Should -Be ([System.DateTimeKind]::Utc)
            $lease.RequestedAt.Ticks | Should -Be $script:LeaseAt.Ticks
            $lease.JobId | Should -BeExactly $script:LeaseJob
            $lease.VaultId | Should -BeExactly $script:RsVault
        }
    }

    It 'takes a local instant for the UTC instant that it is, and refuses an instant of unspecified kind before it writes' {
        $context = New-LeaseContext
        $local = $script:LeaseAt.ToLocalTime()
        (Set-RestoreLease -Context $context -Provider 'azure-backup-vm' -Key $script:LeaseKey -State 'requested' -RequestedAt $local).RequestedAt.Ticks | Should -Be $script:LeaseAt.Ticks
        $unspecified = [datetime]::SpecifyKind($script:LeaseAt, [System.DateTimeKind]::Unspecified)
        (Get-Failure { Set-RestoreLease -Context (New-LeaseContext) -Provider 'azure-backup-vm' -Key $script:LeaseKey -State 'requested' -RequestedAt $unspecified }).Exception | Should -BeOfType ([System.ArgumentException])
    }

    It 'keeps the job id and the vault id that the record holds when a later write names neither, and never replaces a job id by nothing' {
        $context = New-LeaseContext
        [void](Set-RestoreLease -Context $context -Provider 'azure-backup-vm' -Key $script:LeaseKey -State 'requested' -RequestedAt $script:LeaseAt -VaultId $script:RsVault)
        [void](Set-RestoreLease -Context $context -Provider 'azure-backup-vm' -Key $script:LeaseKey -State 'accepted' -RequestedAt $script:LeaseAt -JobId $script:LeaseJob)
        $accepted = Get-RestoreLease -Context $context -Provider 'azure-backup-vm' -Key $script:LeaseKey
        $accepted.JobId | Should -BeExactly $script:LeaseJob
        $accepted.VaultId | Should -BeExactly $script:RsVault
        [void](Set-RestoreLease -Context $context -Provider 'azure-backup-vm' -Key $script:LeaseKey -State 'completed' -RequestedAt $script:LeaseAt)
        $completed = Get-RestoreLease -Context $context -Provider 'azure-backup-vm' -Key $script:LeaseKey
        $completed.State | Should -BeExactly 'completed'
        $completed.JobId | Should -BeExactly $script:LeaseJob
        $completed.VaultId | Should -BeExactly $script:RsVault
        (Get-LeaseFile -Context $context).Count | Should -Be 1
    }

    It 'tells the runs, the providers and the keys apart, and takes a key that differs in letter case only for the same key' {
        $context = New-LeaseContext
        [void](Set-RestoreLease -Context $context -Provider 'azure-backup-vm' -Key $script:LeaseKey -State 'requested' -RequestedAt $script:LeaseAt)
        Get-RestoreLease -Context $context -Provider 'azure-backup-blob' -Key $script:LeaseKey | Should -BeNullOrEmpty
        Get-RestoreLease -Context $context -Provider 'azure-backup-vm' -Key ($script:LeaseKey + '2') | Should -BeNullOrEmpty
        $other = New-RestoreTestContext -RunId 'dr-20261105-ffffffff' -ArtifactsDir $context.ArtifactsDir
        Get-RestoreLease -Context $other -Provider 'azure-backup-vm' -Key $script:LeaseKey | Should -BeNullOrEmpty
        (Get-RestoreLease -Context $context -Provider 'azure-backup-vm' -Key $script:LeaseKey.ToUpperInvariant()).State | Should -BeExactly 'requested'
        [void](Set-RestoreLease -Context $context -Provider 'azure-backup-blob' -Key $script:LeaseKey -State 'accepted' -RequestedAt $script:LeaseAt -JobId $script:LeaseJob)
        [void](Set-RestoreLease -Context $other -Provider 'azure-backup-vm' -Key $script:LeaseKey -State 'completed' -RequestedAt $script:LeaseAt)
        (Get-LeaseFile -Context $context).Count | Should -Be 3
        (Get-RestoreLease -Context $context -Provider 'azure-backup-vm' -Key $script:LeaseKey).State | Should -BeExactly 'requested'
        (Get-RestoreLease -Context $context -Provider 'azure-backup-blob' -Key $script:LeaseKey).State | Should -BeExactly 'accepted'
        (Get-RestoreLease -Context $other -Provider 'azure-backup-vm' -Key $script:LeaseKey).State | Should -BeExactly 'completed'
    }

    It 'skips a lease file that is not a sound lease of its own name (<Name>) as no lease, never as an error, and the next write replaces it' -ForEach @(
        @{ Name = 'an empty file'; Edit = $null; Text = '' }
        @{ Name = 'text that is not JSON'; Edit = $null; Text = 'not json' }
        @{ Name = 'an array'; Edit = $null; Text = '[]' }
        @{ Name = 'a member is missing'; Edit = { param($d) $d.Remove('jobId') } }
        @{ Name = 'a ninth member'; Edit = { param($d) $d['extra'] = 1 } }
        @{ Name = 'schemaVersion 2'; Edit = { param($d) $d['schemaVersion'] = 2 } }
        @{ Name = 'schemaVersion as text'; Edit = { param($d) $d['schemaVersion'] = '1' } }
        @{ Name = 'a state that is not one of the four'; Edit = { param($d) $d['state'] = 'done' } }
        @{ Name = 'a state in capitals'; Edit = { param($d) $d['state'] = 'Accepted' } }
        @{ Name = 'an instant with no fraction'; Edit = { param($d) $d['requestedAt'] = '2026-11-14T08:01:02Z' } }
        @{ Name = 'an instant with an offset'; Edit = { param($d) $d['requestedAt'] = '2026-11-14T09:01:02.1234567+01:00' } }
        @{ Name = 'an instant that is a number'; Edit = { param($d) $d['requestedAt'] = 5 } }
        @{ Name = 'a job id with a space'; Edit = { param($d) $d['jobId'] = 'a b' } }
        @{ Name = 'a job id that is a number'; Edit = { param($d) $d['jobId'] = 5 } }
        @{ Name = 'a vault id that is no vault'; Edit = { param($d) $d['vaultId'] = '/subscriptions/x' } }
        @{ Name = 'the run id of another run'; Edit = { param($d) $d['runId'] = 'dr-20261105-ffffffff' } }
        @{ Name = 'another provider'; Edit = { param($d) $d['provider'] = 'azure-backup-blob' } }
        @{ Name = 'another key'; Edit = { param($d) $d['key'] = $d['key'] + 'x' } }
    ) {
        $context = New-LeaseContext
        [void](Set-RestoreLease -Context $context -Provider 'azure-backup-vm' -Key $script:LeaseKey -State 'accepted' -RequestedAt $script:LeaseAt -JobId $script:LeaseJob -VaultId $script:RsVault)
        $path = (Get-LeaseFile -Context $context)[0].FullName
        if ($null -ne $Edit) {
            $member = Read-LeaseMember -Context $context
            & $Edit $member
            $Text = (ConvertTo-Json -InputObject $member -Depth 3)
        }
        [System.IO.File]::WriteAllText($path, $Text)
        $caught = $null
        $lease = 'unset'
        try { $lease = Get-RestoreLease -Context $context -Provider 'azure-backup-vm' -Key $script:LeaseKey } catch { $caught = $_ }
        $caught | Should -BeNullOrEmpty -Because "$caught"
        $lease | Should -BeNullOrEmpty
        [void](Set-RestoreLease -Context $context -Provider 'azure-backup-vm' -Key $script:LeaseKey -State 'requested' -RequestedAt $script:LeaseAt)
        (Get-RestoreLease -Context $context -Provider 'azure-backup-vm' -Key $script:LeaseKey).State | Should -BeExactly 'requested'
    }

    It 'skips a file with a member twice' {
        $context = New-LeaseContext
        [void](Set-RestoreLease -Context $context -Provider 'azure-backup-vm' -Key $script:LeaseKey -State 'requested' -RequestedAt $script:LeaseAt)
        $path = (Get-LeaseFile -Context $context)[0].FullName
        $text = [System.IO.File]::ReadAllText($path)
        [System.IO.File]::WriteAllText($path, $text.Replace('"state": "requested",', '"state": "requested", "state": "completed",'))
        Get-RestoreLease -Context $context -Provider 'azure-backup-vm' -Key $script:LeaseKey | Should -BeNullOrEmpty
    }

    It 'writes nothing under -WhatIf and answers the lease that it would write' {
        $context = New-LeaseContext
        $lease = Set-RestoreLease -Context $context -Provider 'azure-backup-vm' -Key $script:LeaseKey -State 'requested' -RequestedAt $script:LeaseAt -WhatIf
        $lease.State | Should -BeExactly 'requested'
        Test-Path -LiteralPath $context.ArtifactsDir | Should -BeFalse
        Get-RestoreLease -Context $context -Provider 'azure-backup-vm' -Key $script:LeaseKey | Should -BeNullOrEmpty
    }

    It 'refuses <Name> with an ArgumentException before it writes anything, and a read of the same names too: <ReadsToo>' -ForEach @(
        @{ Name = 'a provider that is not a provider id'; Provider = 'Azure Backup'; Key = 'k'; State = 'requested'; Job = $null; Vault = $null; Run = 'dr-20261105-0a1b2c3d'; ReadsToo = $true }
        @{ Name = 'an empty provider'; Provider = ''; Key = 'k'; State = 'requested'; Job = $null; Vault = $null; Run = 'dr-20261105-0a1b2c3d'; ReadsToo = $true }
        @{ Name = 'an empty key'; Provider = 'azure-backup-vm'; Key = ''; State = 'requested'; Job = $null; Vault = $null; Run = 'dr-20261105-0a1b2c3d'; ReadsToo = $true }
        @{ Name = 'a key with a character that is not ASCII'; Provider = 'azure-backup-vm'; Key = "/subscriptions/vm-$([char]0x00E9)"; State = 'requested'; Job = $null; Vault = $null; Run = 'dr-20261105-0a1b2c3d'; ReadsToo = $true }
        @{ Name = 'a key with a line break'; Provider = 'azure-backup-vm'; Key = "/subscriptions/a`nb"; State = 'requested'; Job = $null; Vault = $null; Run = 'dr-20261105-0a1b2c3d'; ReadsToo = $true }
        @{ Name = 'a key that is too long'; Provider = 'azure-backup-vm'; Key = ('/a' * 600); State = 'requested'; Job = $null; Vault = $null; Run = 'dr-20261105-0a1b2c3d'; ReadsToo = $true }
        @{ Name = 'a context whose run id is not a run id'; Provider = 'azure-backup-vm'; Key = 'k'; State = 'requested'; Job = $null; Vault = $null; Run = 'Run One'; ReadsToo = $true }
        @{ Name = 'a state that is not one of the four'; Provider = 'azure-backup-vm'; Key = 'k'; State = 'done'; Job = $null; Vault = $null; Run = 'dr-20261105-0a1b2c3d'; ReadsToo = $false }
        @{ Name = 'a job id that is not a job name'; Provider = 'azure-backup-vm'; Key = 'k'; State = 'accepted'; Job = 'a/b'; Vault = $null; Run = 'dr-20261105-0a1b2c3d'; ReadsToo = $false }
        @{ Name = 'a vault id that is not a vault'; Provider = 'azure-backup-vm'; Key = 'k'; State = 'requested'; Job = $null; Vault = '/subscriptions/x'; Run = 'dr-20261105-0a1b2c3d'; ReadsToo = $false }
    ) {
        $context = New-LeaseContext
        if ($Run -cne 'dr-20261105-0a1b2c3d') { Add-Member -InputObject $context -NotePropertyName 'RunId' -NotePropertyValue $Run -Force }
        $argument = @{ Context = $context; Provider = $Provider; Key = $Key; State = $State; RequestedAt = $script:LeaseAt }
        if ($null -ne $Job) { $argument['JobId'] = $Job }
        if ($null -ne $Vault) { $argument['VaultId'] = $Vault }
        (Get-Failure { Set-RestoreLease @argument }).Exception | Should -BeOfType ([System.ArgumentException])
        Test-Path -LiteralPath $context.ArtifactsDir | Should -BeFalse
        if ($ReadsToo) { (Get-Failure { Get-RestoreLease -Context $context -Provider $Provider -Key $Key }).Exception | Should -BeOfType ([System.ArgumentException]) }
    }

    It 'moves the whole temporary file into place, tries a refused move again (3 tries in all, after 0.2 and then 0.4 seconds) and goes on' {
        $global:LeaseMockState = @{ Moves = 0; Sleeps = [System.Collections.Generic.List[double]]::new(); Source = $null; Destination = $null }
        Mock Move-RestoreLeaseFile -ModuleName AzureBackupRest -MockWith {
            $global:LeaseMockState.Moves++
            $global:LeaseMockState.Source = $Source
            $global:LeaseMockState.Destination = $Destination
            if ($global:LeaseMockState.Moves -le 2) { throw [System.IO.IOException]::new('the file is held by a scanner') }
            [System.IO.File]::Move($Source, $Destination, $true)
        }
        Mock Start-Sleep -ModuleName AzureBackupRest -MockWith { $global:LeaseMockState.Sleeps.Add([double]$Seconds) }
        $context = New-LeaseContext
        $lease = Set-RestoreLease -Context $context -Provider 'azure-backup-vm' -Key $script:LeaseKey -State 'requested' -RequestedAt $script:LeaseAt
        $lease.State | Should -BeExactly 'requested'
        $global:LeaseMockState.Moves | Should -Be 3
        ($global:LeaseMockState.Sleeps -join ',') | Should -BeExactly '0.2,0.4'
        $file = Get-LeaseFile -Context $context
        $file.Count | Should -Be 1
        $global:LeaseMockState.Destination | Should -BeExactly $file[0].FullName
        $global:LeaseMockState.Source | Should -BeExactly ($file[0].FullName + '.tmp')
        (Get-RestoreLease -Context $context -Provider 'azure-backup-vm' -Key $script:LeaseKey).State | Should -BeExactly 'requested'
    }

    It 'tries a refused write of the temporary file again, and lets the third refusal go up as it is' -ForEach @(
        @{ Fault = 'io' }
        @{ Fault = 'access' }
    ) {
        $global:LeaseMockState = @{ Writes = 0; Sleeps = [System.Collections.Generic.List[double]]::new(); Fault = $Fault }
        Mock Write-RestoreLeaseFile -ModuleName AzureBackupRest -MockWith {
            $global:LeaseMockState.Writes++
            if ($global:LeaseMockState.Fault -ceq 'io') { throw [System.IO.IOException]::new('the folder is held') }
            throw [System.UnauthorizedAccessException]::new('access is denied')
        }
        Mock Start-Sleep -ModuleName AzureBackupRest -MockWith { $global:LeaseMockState.Sleeps.Add([double]$Seconds) }
        $context = New-LeaseContext
        $caught = Get-Failure { Set-RestoreLease -Context $context -Provider 'azure-backup-vm' -Key $script:LeaseKey -State 'requested' -RequestedAt $script:LeaseAt }
        $expected = $(if ($Fault -ceq 'io') { [System.IO.IOException] } else { [System.UnauthorizedAccessException] })
        $caught.Exception | Should -BeOfType $expected
        $global:LeaseMockState.Writes | Should -Be 3
        ($global:LeaseMockState.Sleeps -join ',') | Should -BeExactly '0.2,0.4'
        (Get-LeaseFile -Context $context).Count | Should -Be 0
    }

    It 'does not try again for an error that is neither an IOException nor an UnauthorizedAccessException' {
        $global:LeaseMockState = @{ Writes = 0; Sleeps = [System.Collections.Generic.List[double]]::new() }
        Mock Write-RestoreLeaseFile -ModuleName AzureBackupRest -MockWith { $global:LeaseMockState.Writes++; throw [System.InvalidOperationException]::new('another error') }
        Mock Start-Sleep -ModuleName AzureBackupRest -MockWith { $global:LeaseMockState.Sleeps.Add([double]$Seconds) }
        $caught = Get-Failure { Set-RestoreLease -Context (New-LeaseContext) -Provider 'azure-backup-vm' -Key $script:LeaseKey -State 'requested' -RequestedAt $script:LeaseAt }
        $caught.Exception | Should -BeOfType ([System.InvalidOperationException])
        $global:LeaseMockState.Writes | Should -Be 1
        $global:LeaseMockState.Sleeps.Count | Should -Be 0
    }

    It 'judges that a failure proves the restore request was not accepted: <Name> is <Expected>' -ForEach @(
        @{ Name = 'a 400 of the service'; Kind = 'failed'; Status = 400; Expected = $true }
        @{ Name = 'a 401 of the service'; Kind = 'failed'; Status = 401; Expected = $true }
        @{ Name = 'a 403 of the service'; Kind = 'failed'; Status = 403; Expected = $true }
        @{ Name = 'a 404 of the service'; Kind = 'failed'; Status = 404; Expected = $true }
        @{ Name = 'a 409 of the service'; Kind = 'failed'; Status = 409; Expected = $true }
        @{ Name = 'a 499'; Kind = 'failed'; Status = 499; Expected = $true }
        @{ Name = 'a 408, a timeout that may have been after the service took the request'; Kind = 'failed'; Status = 408; Expected = $false }
        @{ Name = 'a 399'; Kind = 'failed'; Status = 399; Expected = $false }
        @{ Name = 'a 500'; Kind = 'failed'; Status = 500; Expected = $false }
        @{ Name = 'a 503'; Kind = 'failed'; Status = 503; Expected = $false }
        @{ Name = 'a 504'; Kind = 'failed'; Status = 504; Expected = $false }
        @{ Name = 'a failure with no status'; Kind = 'failed'; Status = $null; Expected = $false }
        @{ Name = 'a failure with the status 0'; Kind = 'failed'; Status = 0; Expected = $false }
        @{ Name = 'a failure with a status that is text'; Kind = 'failed'; Status = '404'; Expected = $false }
        @{ Name = 'the throttle (429)'; Kind = 'throttled'; Status = 429; Expected = $true }
        @{ Name = 'an operation in progress (409)'; Kind = 'throttled'; Status = 409; Expected = $true }
        @{ Name = 'a throttle with no status'; Kind = 'throttled'; Status = $null; Expected = $false }
        @{ Name = 'a throttle with a 500'; Kind = 'throttled'; Status = 500; Expected = $false }
        @{ Name = 'a refusal of the door before az starts'; Kind = 'write-refused'; Status = $null; Expected = $true }
        @{ Name = 'a refusal of the wrapper before az starts'; Kind = 'az-refused'; Status = $null; Expected = $true }
        @{ Name = 'the deadline that passed before the request was sent'; Kind = 'deadline'; Status = $null; Expected = $true }
        @{ Name = 'any other error'; Kind = 'other'; Status = $null; Expected = $false }
    ) {
        Test-RestoreRequestRefused -ErrorRecord (New-FailureRecord -Kind $Kind -Status $Status) | Should -Be $Expected
    }
}

Describe 'Invoke-AcceptedRestoreRead: a read that follows an accepted restore request waits a throttle out in place' {

    BeforeAll {
        $script:ThrottleError = [System.Management.Automation.ErrorRecord]::new([AzureBackupThrottled]::new('throttled', 429, 'TooManyRequests', 'The service throttled the request; try again later.'), 'AzureBackupThrottled', [System.Management.Automation.ErrorCategory]::LimitsExceeded, $null)
    }

    BeforeEach {
        $script:Clock = [pscustomobject]@{ Now = [datetime]::new(2026, 11, 6, 8, 0, 0, [System.DateTimeKind]::Utc); Sleeps = [System.Collections.Generic.List[double]]::new(); Reads = 0 }
        $clock = $script:Clock
        # A wait that does not stop must fail its test and not hang the suite: the clock that the code is given throws after 400 sleeps or 1000 readings.
        $script:Sleep = { param($Seconds) if ($clock.Sleeps.Count -ge 400) { throw 'the wait did not stop: 400 sleeps' }; $clock.Sleeps.Add([double]$Seconds); $clock.Now = $clock.Now.AddSeconds([double]$Seconds) }.GetNewClosure()
        $script:NowScript = { if ($clock.Reads -ge 1000) { throw 'the wait did not stop: 1000 readings of the clock' }; $clock.Reads++; $clock.Now }.GetNewClosure()
        $script:ReadContext = New-RestoreTestContext
        Add-Member -InputObject $script:ReadContext -NotePropertyName 'DeadlineUtc' -NotePropertyValue $clock.Now.AddMinutes(10) -Force
        $script:Az = New-AzRestState
        [void](Set-AzRestRoutes -State $script:Az -Route @(@{ Method = '*'; Pattern = '.*'; Fail = @{ Status = 404; Code = 'ResourceNotFound' } }))
    }

    It 'runs the block once and answers what it answered when nothing is throttled: <Name>' -ForEach @(
        @{ Name = 'one object'; Body = { 'one' }; Expected = @('one') }
        @{ Name = 'three objects'; Body = { 'a'; 'b'; 'c' }; Expected = @('a', 'b', 'c') }
        @{ Name = 'nothing'; Body = { }; Expected = @() }
    ) {
        $answer = @(Invoke-AcceptedRestoreRead -Context $script:ReadContext -ScriptBlock $Body -SleepScript $script:Sleep -NowScript $script:NowScript)
        $answer.Count | Should -Be $Expected.Count
        if ($Expected.Count -gt 0) { ($answer -join ',') | Should -BeExactly ($Expected -join ',') }
        $script:Clock.Sleeps.Count | Should -Be 0
    }

    It 'waits a throttle out in the steps 5, 10, 20, 40 and then 60 seconds, runs the block again each time and answers the run that succeeds' {
        $state = [pscustomobject]@{ Calls = 0 }
        $throttle = $script:ThrottleError
        $block = { $state.Calls++; if ($state.Calls -le 6) { throw $throttle }; 'done' }.GetNewClosure()
        Invoke-AcceptedRestoreRead -Context $script:ReadContext -ScriptBlock $block -SleepScript $script:Sleep -NowScript $script:NowScript | Should -BeExactly 'done'
        $state.Calls | Should -Be 7
        @($script:Clock.Sleeps) | Should -Be @(5.0, 10.0, 20.0, 40.0, 60.0, 60.0)
    }

    It 'takes the steps that it is given: 1, 2, 4 and then 4 seconds' {
        $state = [pscustomobject]@{ Calls = 0 }
        $throttle = $script:ThrottleError
        $block = { $state.Calls++; if ($state.Calls -le 4) { throw $throttle }; 'done' }.GetNewClosure()
        [void](Invoke-AcceptedRestoreRead -Context $script:ReadContext -ScriptBlock $block -InitialWaitSeconds 1 -MaxWaitSeconds 4 -SleepScript $script:Sleep -NowScript $script:NowScript)
        @($script:Clock.Sleeps) | Should -Be @(1.0, 2.0, 4.0, 4.0)
    }

    It 'answers only the run that succeeded: what a throttled run emitted before it failed is dropped' {
        $state = [pscustomobject]@{ Calls = 0 }
        $throttle = $script:ThrottleError
        $block = { $state.Calls++; 'first'; if ($state.Calls -eq 1) { throw $throttle }; 'second' }.GetNewClosure()
        $answer = @(Invoke-AcceptedRestoreRead -Context $script:ReadContext -ScriptBlock $block -SleepScript $script:Sleep -NowScript $script:NowScript)
        ($answer -join ',') | Should -BeExactly 'first,second'
        $state.Calls | Should -Be 2
    }

    It 'never waits past the deadline of the context: the last wait is what is left, and the call ends with the typed deadline error that the providers turn into timeout' {
        Add-Member -InputObject $script:ReadContext -NotePropertyName 'DeadlineUtc' -NotePropertyValue $script:Clock.Now.AddSeconds(100) -Force
        $state = [pscustomobject]@{ Calls = 0 }
        $throttle = $script:ThrottleError
        $block = { $state.Calls++; throw $throttle }.GetNewClosure()
        $caught = Get-Failure { Invoke-AcceptedRestoreRead -Context $script:ReadContext -ScriptBlock $block -SleepScript $script:Sleep -NowScript $script:NowScript }
        $caught.FullyQualifiedErrorId | Should -BeExactly 'ScanDeadlineExceeded'
        $caught.Exception | Should -BeOfType ([ScanDeadlineExceeded])
        @($script:Clock.Sleeps) | Should -Be @(5.0, 10.0, 20.0, 40.0, 25.0)
        $state.Calls | Should -Be 6
        $script:Clock.Now | Should -Be ([datetime]::new(2026, 11, 6, 8, 1, 40, [System.DateTimeKind]::Utc))
    }

    It 'ends at once with the deadline error, with no sleep, when the deadline has passed' {
        Add-Member -InputObject $script:ReadContext -NotePropertyName 'DeadlineUtc' -NotePropertyValue $script:Clock.Now.AddSeconds(-1) -Force
        $state = [pscustomobject]@{ Calls = 0 }
        $throttle = $script:ThrottleError
        $block = { $state.Calls++; throw $throttle }.GetNewClosure()
        (Get-Failure { Invoke-AcceptedRestoreRead -Context $script:ReadContext -ScriptBlock $block -SleepScript $script:Sleep -NowScript $script:NowScript }).FullyQualifiedErrorId | Should -BeExactly 'ScanDeadlineExceeded'
        $state.Calls | Should -Be 1
        $script:Clock.Sleeps.Count | Should -Be 0
    }

    It 'gives a context that has no deadline 15 minutes of waiting, and then ends with the deadline error' {
        $bare = New-RestoreTestContext
        $state = [pscustomobject]@{ Calls = 0 }
        $throttle = $script:ThrottleError
        $block = { $state.Calls++; throw $throttle }.GetNewClosure()
        (Get-Failure { Invoke-AcceptedRestoreRead -Context $bare -ScriptBlock $block -SleepScript $script:Sleep -NowScript $script:NowScript }).FullyQualifiedErrorId | Should -BeExactly 'ScanDeadlineExceeded'
        ($script:Clock.Sleeps | Measure-Object -Sum).Sum | Should -Be 900
    }

    It 'passes <Name> through at once, with no sleep and one run of the block' -ForEach @(
        @{ Name = 'a failure of the service (404)'; Kind = 'failed'; Status = 404 }
        @{ Name = 'a failure of the service (500)'; Kind = 'failed'; Status = 500 }
        @{ Name = 'the deadline error'; Kind = 'deadline'; Status = $null }
        @{ Name = 'a refusal of the door'; Kind = 'refused'; Status = $null }
        @{ Name = 'an error of another kind'; Kind = 'other'; Status = $null }
    ) {
        $record = switch ($Kind) {
            'failed' { [System.Management.Automation.ErrorRecord]::new([ScanAzRestFailed]::new(1, $Status, 'ServiceCode', [string[]]@(), 'az rest GET failed.'), 'ScanAzRestFailed', [System.Management.Automation.ErrorCategory]::InvalidOperation, $null) }
            'deadline' { [System.Management.Automation.ErrorRecord]::new([ScanDeadlineExceeded]::new('The module deadline passed before the request was sent.'), 'ScanDeadlineExceeded', [System.Management.Automation.ErrorCategory]::InvalidOperation, $null) }
            'refused' { [System.Management.Automation.ErrorRecord]::new([AzureBackupWriteRefused]::new('method', 'refused'), 'AzureBackupWriteRefused', [System.Management.Automation.ErrorCategory]::PermissionDenied, $null) }
            default { [System.Management.Automation.ErrorRecord]::new([System.InvalidOperationException]::new('something else'), 'SomethingElse', [System.Management.Automation.ErrorCategory]::InvalidOperation, $null) }
        }
        $state = [pscustomobject]@{ Calls = 0 }
        $block = { $state.Calls++; throw $record }.GetNewClosure()
        (Get-Failure { Invoke-AcceptedRestoreRead -Context $script:ReadContext -ScriptBlock $block -SleepScript $script:Sleep -NowScript $script:NowScript }).FullyQualifiedErrorId | Should -BeExactly $record.FullyQualifiedErrorId
        $state.Calls | Should -Be 1
        $script:Clock.Sleeps.Count | Should -Be 0
    }

    It 'waits out the throttle that the Backup door raises for a real read: the job list is read again after the wait, and the typed throttle never leaves' {
        $jobs = "$script:RsVault/backupJobs"
        [void](Set-AzRestRoutes -State $script:Az -Route @(@{ Method = 'GET'; Pattern = "$([regex]::Escape($jobs))`$"; Body = @{ value = @() } }))
        [void](Set-AzRestRoutes -State $script:Az -Route @(@{ Method = 'GET'; Pattern = "$([regex]::Escape($jobs))`$"; Fail = @{ Status = 429; Code = 'TooManyRequests' } }))
        $az = $script:Az
        $clock = $script:Clock
        $sleep = { param($Seconds) $clock.Sleeps.Add([double]$Seconds); $clock.Now = $clock.Now.AddSeconds([double]$Seconds); if ($clock.Sleeps.Count -eq 2) { $az.Routes.RemoveAt(0) } }.GetNewClosure()
        $context = New-RestoreTestContext
        Add-Member -InputObject $context -NotePropertyName 'DeadlineUtc' -NotePropertyValue ([datetime]::UtcNow.AddHours(1)) -Force
        $vault = $script:RsVault
        $since = $clock.Now
        $block = { Get-AzureBackupJob -Context $context -VaultId $vault -Since $since -Operation 'Restore' }.GetNewClosure()
        $answer = @(Invoke-AcceptedRestoreRead -Context $context -ScriptBlock $block -SleepScript $sleep -NowScript $script:NowScript)
        $answer.Count | Should -Be 0
        @($clock.Sleeps) | Should -Be @(5.0, 10.0)
        $script:Az.Calls.Count | Should -Be 3
        @($script:Az.Calls | Where-Object { $_.Method -cne 'GET' }).Count | Should -Be 0
    }

    It 'refuses a step that is not a positive finite number before it runs the block' -ForEach @(
        @{ Argument = @{ InitialWaitSeconds = 0 } }
        @{ Argument = @{ InitialWaitSeconds = -1 } }
        @{ Argument = @{ MaxWaitSeconds = 0 } }
        @{ Argument = @{ MaxWaitSeconds = [double]::NaN } }
        @{ Argument = @{ InitialWaitSeconds = [double]::PositiveInfinity } }
    ) {
        $state = [pscustomobject]@{ Calls = 0 }
        $block = { $state.Calls++ }.GetNewClosure()
        { Invoke-AcceptedRestoreRead -Context $script:ReadContext -ScriptBlock $block -SleepScript $script:Sleep -NowScript $script:NowScript @Argument } | Should -Throw
        $state.Calls | Should -Be 0
    }

    It 'sleeps for real, in seconds, when it is given no clock of its own' {
        $state = [pscustomobject]@{ Calls = 0 }
        $throttle = $script:ThrottleError
        $block = { $state.Calls++; if ($state.Calls -le 1) { throw $throttle }; 'done' }.GetNewClosure()
        $watch = [System.Diagnostics.Stopwatch]::StartNew()
        Invoke-AcceptedRestoreRead -Context (New-RestoreTestContext) -ScriptBlock $block -InitialWaitSeconds 0.3 -MaxWaitSeconds 0.3 | Should -BeExactly 'done'
        $watch.Stop()
        $watch.Elapsed.TotalSeconds | Should -BeGreaterThan 0.25
        $watch.Elapsed.TotalSeconds | Should -BeLessThan 10
    }
}

Describe 'the api-version constants and the surface of the module' {

    BeforeAll {
        $script:ModuleText = [System.IO.File]::ReadAllText($script:ModulePath)
        $script:ModuleLines = [System.IO.File]::ReadAllLines($script:ModulePath)
        $tokens = $null
        $errors = $null
        $script:ModuleAst = [System.Management.Automation.Language.Parser]::ParseFile($script:ModulePath, [ref]$tokens, [ref]$errors)
        $script:ParseErrors = @($errors)

        # The names of the functions that call a command, each once, in order.
        function Get-CallerName {
            param([Parameter(Mandatory)][string]$Callee)
            $found = [System.Collections.Generic.List[string]]::new()
            foreach ($node in $script:ModuleAst.FindAll({ param($candidate) $candidate -is [System.Management.Automation.Language.CommandAst] }, $true)) {
                if ($node.GetCommandName() -cne $Callee) { continue }
                $parent = $node.Parent
                while ($null -ne $parent -and $parent -isnot [System.Management.Automation.Language.FunctionDefinitionAst]) { $parent = $parent.Parent }
                $found.Add($parent.Name)
            }
            @($found | Sort-Object -Unique)
        }
    }

    It 'gives <Family> the api-version <Version>' -ForEach @(
        @{ Family = 'RecoveryServicesBackup'; Version = '2026-10-01' }
        @{ Family = 'RecoveryServicesVault'; Version = '2026-07-01' }
        @{ Family = 'DataProtection'; Version = '2026-07-01' }
        @{ Family = 'Compute'; Version = '2026-04-01' }
        @{ Family = 'Disk'; Version = '2026-03-02' }
        @{ Family = 'Network'; Version = '2025-09-01' }
        @{ Family = 'Storage'; Version = '2026-04-01' }
        @{ Family = 'Authorization'; Version = '2022-04-01' }
        @{ Family = 'Resources'; Version = '2021-04-01' }
    ) {
        Get-AzureBackupApiVersion -Family $Family | Should -BeExactly $Version
    }

    It 'refuses a family that it does not have' {
        { Get-AzureBackupApiVersion -Family 'Everything' } | Should -Throw
    }

    It 'holds each api-version as one named constant and writes the date of one nowhere else' {
        $constants = @($script:ModuleLines | Where-Object { $_ -cmatch "^\`$script:\w+ApiVersion = '\d{4}-\d{2}-\d{2}'$" })
        $constants.Count | Should -Be 9
        @($constants | ForEach-Object { ($_ -split ' ')[0] } | Select-Object -Unique).Count | Should -Be 9
        $others = @($script:ModuleLines | Where-Object { $_ -cmatch '\d{4}-\d{2}-\d{2}' -and $constants -cnotcontains $_ })
        $others.Count | Should -Be 0 -Because ('a date is written outside the constants: ' + ($others -join ' | '))
    }

    It 'is ASCII and parses without error' {
        $script:ParseErrors.Count | Should -Be 0
        [regex]::IsMatch($script:ModuleText, '[^\x00-\x7F]') | Should -BeFalse
    }

    It 'sets strict mode, imports what it calls plainly and by a path built from its own folder, and never forces an import' {
        $script:ModuleText | Should -Match 'Set-StrictMode -Version Latest'
        $script:ModuleText | Should -Match "Import-Module \(Join-Path \`$PSScriptRoot 'ScanEngine\.Common\.psm1'\)"
        $script:ModuleText | Should -Match "Import-Module \(Join-Path \`$PSScriptRoot 'DrPipeline\.Common\.psm1'\)"
        $script:ModuleText | Should -Not -Match 'Import-Module[^\r\n]*-Force'
        $script:ModuleText | Should -Not -Match 'Import-Module[^\r\n]*-Global'
    }

    It 'exports exactly the functions that the restore providers call' {
        (@((Get-Module AzureBackupRest).ExportedFunctions.Keys) | Sort-Object) | Should -Be @(
            'Clear-AzureBackupCallLog', 'ConvertTo-RestoreRecoveryPoint', 'Get-AzureBackupApiVersion', 'Get-AzureBackupCallLog', 'Get-AzureBackupJob',
            'Get-AzureBackupRestoredDisk', 'Get-BackupRoleDefinition', 'Get-BackupVaultNetworkReason', 'Get-RestoreLease', 'Get-RestPagedItem', 'Invoke-AcceptedRestoreRead', 'Invoke-AzureBackupRest', 'Invoke-TwinResourceRest', 'New-RestoreResourceName',
            'Set-RestoreLease', 'Test-AzureBackupRequest', 'Test-RestoreRequestRefused', 'Test-TwinResourceRequest', 'Wait-AzureBackupJob')
    }

    It 'holds no Write-Host, no empty catch block and no call that reaches the network without the one wrapper' {
        @($script:ModuleAst.FindAll({ param($node) $node -is [System.Management.Automation.Language.CommandAst] -and $node.GetCommandName() -ceq 'Write-Host' }, $true)).Count | Should -Be 0
        @($script:ModuleAst.FindAll({ param($node) $node -is [System.Management.Automation.Language.CatchClauseAst] -and $node.Body.Statements.Count -eq 0 }, $true)).Count | Should -Be 0
        foreach ($forbidden in @('Invoke-RestMethod', 'Invoke-WebRequest', 'Start-Process', 'Invoke-Expression')) {
            @($script:ModuleAst.FindAll({ param($node) $node -is [System.Management.Automation.Language.CommandAst] -and $node.GetCommandName() -ceq $forbidden }, $true)).Count | Should -Be 0
        }
        @($script:ModuleAst.FindAll({ param($node) $node -is [System.Management.Automation.Language.CommandAst] -and $node.GetCommandName() -ceq 'az' }, $true)).Count | Should -Be 0 -Because 'az is reached only through Invoke-ScanAzRest'
    }

    It 'calls Invoke-ScanAzRest from one internal function, and that function from the two doors and from nowhere else' {
        Get-CallerName -Callee 'Invoke-ScanAzRest' | Should -Be @('Invoke-RestDoor')
        Get-CallerName -Callee 'Invoke-RestDoor' | Should -Be @('Invoke-AzureBackupRest', 'Invoke-TwinResourceRest')
    }

    It 'names no removal: the word is not in the module, in a comment or in code' {
        $script:ModuleText | Should -Not -Match '(?i)delete'
    }
}
