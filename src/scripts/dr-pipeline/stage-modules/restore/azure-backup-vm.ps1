#Requires -Version 7.4

# Restore provider azure-backup-vm: restores one protected Azure VM from a recovery point of its Recovery Services vault into the sealed twin.
# The Backup service restores the disks (RestoreDisks), and this script then creates the NIC (no public IP) and the VM (createOption Attach) in the twin group.
# Nothing is ever restored over the source (no OriginalLocation, no replace), and nothing is written toward the vault except the one restore request.
#
# The order of a call: the checks of the pre-flight (reads only), then inside the role scope (the vault's system identity, when it restores) one try whose finally
# calls Invoke-RestoreCleanup: the refs vm, network-interface and the staging storage-account, the staging account, requestedAt (one reading of the clock), the
# scope-level ref restored-disk-set, the one restore request, the jobId into that ref, the job, the disks and their tags, the NIC, the VM. Every ref is recorded
# before the call that creates its resource. A complete restore removes only the staging account and hands the vm, network-interface and restored-disk-set refs
# over in cleanupRefs; any other end removes what this call created. A restore job that is still running is never cancelled.
#
# The lease: a file of the artifacts folder of the run (AzureBackupRest: Get-RestoreLease, Set-RestoreLease) for the planned machine of the call, written just
# before the request (requested), when the job is known (accepted) and when the restore is complete (completed). A call that finds it sends no second request: requested (the job is looked for;
# one is adopted, none or more than one ends the call as engine-error with nothing written), accepted (the call goes on from the job) and completed (the machine is there with the tag of the
# run: nothing is sent or written, and the job and the disks are read and the refs handed over). It is abandoned when the service refused the request (a status of 400 to 499 other than 408, or
# a refusal before anything was sent) or when the job is over and the finally removed everything that the call recorded. A context with no artifacts folder has no lease: the call runs as it
# did before. A warm-shell restore leaves the lease accepted (its machine is the shell), so a repeat resumes at the job and the swap refuses the disks that the shell holds. A call
# removes in its finally only what it created: what existed when it began (the machine, the interface, the disk set of an earlier call) is handed over and never removed by a call that fails.
# After the request every read of the Backup door waits a throttle out in place, and a call that is interrupted before it knows the job names it in its finally.
#
# It returns exactly one object, the restore-provider-result result; -Preflight returns {checks[]} and writes nothing. Its options: sourceVmId, vaultId,
# vmCreation, stagingProfile, restoreIdentity, diskEncryptionSetId, subnetId, recoveryPoint (id, or the choice of a point by selection, tierPreference and at), timeoutMinutes,
# propagationBudgetSeconds, index (the position of the VM in a batch, 0 to 499, which makes the names of the VM, its NIC and the staging account), sourceVmIds (a list of 1 to 100 ids:
# two or more are a batch, whose VMs run this script one each in waves, with one staging account and one role grant of the batch), warmShell ({mode off, prefer or require; vmId;
# stopBeforeSwap}), scheduler (Threads or InProcess: how the waves of a batch run) and sharedScope (private: the signal of a batch to its items); Get-VmOption reads each of them
# once with a literal key.
#
# The role of the vault's system identity (identity-based restore) is the CUSTOM role Forge Backup VM Restore Target, which is defined with explicit actions. It is read by its name through the twin
# door and judged whole by the one judge of AzureBackupRest, Get-BackupRoleDefinition, which VM, Disk and Blob share: a definition that is missing, is defined twice, holds a star in its actions or in its data actions or an action of
# Microsoft.Authorization that is not a read, or that the role helper cannot read, is unavailable(role) with custom-role-missing, custom-role-ambiguous, role-definition-privileged or role-definition-invalid.
# It is read again right before the first write, and the helper is handed exactly what was read ({Id, Actions}) and only when no reason is set: the helper judges the actions that it is told and cannot see
# the data actions, so this script is the one guard against them.
param([Parameter(Mandatory)][pscustomobject]$Context, [hashtable]$Options = @{}, [switch]$Preflight)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$libDir = Join-Path $PSScriptRoot '..' '..' 'lib'
Import-Module (Join-Path $libDir 'ScanEngine.Common.psm1') -ErrorAction Stop
Import-Module (Join-Path $libDir 'ForgeRunTag.psm1') -ErrorAction Stop
Import-Module (Join-Path $libDir 'RestoreProvider.psm1') -ErrorAction Stop
Import-Module (Join-Path $libDir 'RestorePreflight.psm1') -ErrorAction Stop
Import-Module (Join-Path $libDir 'RestoreRole.psm1') -ErrorAction Stop
Import-Module (Join-Path $libDir 'AzureBackupRest.psm1') -ErrorAction Stop
Import-Module (Join-Path $libDir 'AzureBackupRecoveryPoint.psm1') -ErrorAction Stop
Import-Module (Join-Path $libDir 'RestoreWarmShell.psm1') -ErrorAction Stop
Import-Module (Join-Path $libDir 'RestoreWaves.psm1') -ErrorAction Stop

$script:ProviderId = 'azure-backup-vm'
$script:ProviderVersion = '1.0.0'
$script:ProviderKind = 'native'
$script:RecoverySource = 'azure-backup'
$script:StagingRole = 'restore-staging'
$script:VmRoleName = 'Forge Backup VM Restore Target'
$script:GuidShape = '[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12}'
$script:Invariant = [System.Text.RegularExpressions.RegexOptions]::CultureInvariant
$script:MaxSkuPages = 5
# The time that the finally of an interrupted call has to name the restore job again, and the word of a skipped ref that was not there.
$script:ResolveBudgetSeconds = 120
$script:NotThereReason = '\Anot.found\z'
$script:TargetRefusalToken = @{ 'csr-constraint' = 'subscription-unknown'; 'target-group' = 'target-group-unknown'; 'region' = 'region-unknown'; 'target-vnet' = 'target-vnet-unknown' }

# The ids, severities and categories of the findings of this provider, in one place.
$script:FindingSpec = @{
    'completed-with-warnings'    = @{ Severity = 'medium'; Category = 'recovery' }
    'trigger-response-lost'      = @{ Severity = 'medium'; Category = 'recovery' }
    'restore-job-ambiguous'      = @{ Severity = 'medium'; Category = 'recovery' }
    'cleanup-failed'             = @{ Severity = 'high'; Category = 'recovery' }
    'backup-job-running'         = @{ Severity = 'info'; Category = 'recovery' }
    'disk-lun-order-assumed'     = @{ Severity = 'info'; Category = 'recovery' }
    'restore-item-failed'        = @{ Severity = 'medium'; Category = 'recovery' }
    'restore-batch-report'       = @{ Severity = 'info'; Category = 'recovery' }
}
# The path of this script, which a batch hands to its items (each item runs this script for one VM), and the block of one item of a batch. The block is called by Invoke-RestoreWaves (with
# the item and its information; it takes the item only), and under the Threads scheduler it is made again from its text, so it holds nothing of this script: it knows $Item and nothing
# else (a test reads its syntax tree for that).
$script:ProviderScript = $PSCommandPath
$script:BatchItemBlock = {
    param($Item)

    $copy = $Item.Context.PSObject.Copy()
    $restore = $Item.Context.Restore.PSObject.Copy()
    $restore.CleanupRefs = [System.Collections.Generic.List[object]]::new()
    $restore.RecoveryPoint = $null
    $copy.Restore = $restore
    [void]$Item.Attempts.Add($copy)
    $options = @{}
    foreach ($key in $Item.Options.Keys) { $options[$key] = $Item.Options[$key] }
    $options['index'] = $Item.Index
    $result = & $Item.ScriptPath -Context $copy -Options $options
    $Item.Result = $result
    # the waves take an item that returns for done, so an item that did not restore its VM (a failure, or a pre-flight that was unavailable and so has no point) ends in an error that they record
    $point = $(if ($result -is [pscustomobject]) { $result.PSObject.Properties['recoveryPoint'] } else { $null })
    if ($result -isnot [pscustomobject] -or $null -ne $result.PSObject.Properties['failure'] -or $null -eq $point -or $null -eq $point.Value) { throw [System.InvalidOperationException]::new('The item did not restore its virtual machine.') }
    $result
}

function Get-VmMember {
    param([AllowNull()][object]$InputObject, [Parameter(Mandatory)][string]$Name)

    if ($null -eq $InputObject) { return $null }
    if ($InputObject -is [System.Collections.IDictionary]) {
        if ($InputObject.Contains($Name)) { return , $InputObject[$Name] }
        return $null
    }
    $property = $InputObject.PSObject.Properties[$Name]
    if ($null -eq $property) { return $null }
    , $property.Value
}

function Get-VmPath {
    param([AllowNull()][object]$InputObject, [Parameter(Mandatory)][string[]]$Name)

    $node = $InputObject
    foreach ($part in $Name) {
        $node = Get-VmMember -InputObject $node -Name $part
        if ($null -eq $node) { return $null }
    }
    , $node
}

function Get-VmList {
    # The items of the list at a path, one by one and never null (an empty list or an absent member emits nothing). A dictionary or an object is one item, not a list of its members.
    param([AllowNull()][object]$InputObject, [Parameter(Mandatory)][string[]]$Name)

    $node = Get-VmPath -InputObject $InputObject -Name $Name
    if ($null -eq $node) { return }
    if ($node -is [string] -or $node -is [System.Collections.IDictionary] -or $node -is [pscustomobject] -or $node -isnot [System.Collections.IEnumerable]) {
        $node
        return
    }
    foreach ($item in $node) { if ($null -ne $item) { $item } }
}

function Format-VmInstant {
    param([Parameter(Mandatory)][datetime]$Value)

    $Value.ToUniversalTime().ToString('o', [System.Globalization.CultureInfo]::InvariantCulture)
}

function Test-VmChoice {
    param([AllowNull()][object]$Value, [Parameter(Mandatory)][string[]]$Allowed)

    if ($Value -isnot [string]) { return $false }
    foreach ($word in $Allowed) { if ([string]::Equals($word, $Value, [System.StringComparison]::Ordinal)) { return $true } }
    $false
}

function Test-VmNotFound {
    param([Parameter(Mandatory)][System.Management.Automation.ErrorRecord]$ErrorRecord)

    $exception = $ErrorRecord.Exception
    $exception -is [ScanAzRestFailed] -and [string]::Equals([string]$exception.StatusCode, '404', [System.StringComparison]::Ordinal)
}

function Test-VmInstant {
    # Whether a text is an instant with a zone (Z or an offset) and with seconds, in the forms that Select-AzureBackupRecoveryPoint reads.
    param([AllowNull()][object]$Value)

    if ($Value -isnot [string] -or -not [regex]::IsMatch($Value, '\A\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(\.\d{1,7})?(Z|[+-]\d{2}:\d{2})\z', $script:Invariant)) { return $false }
    $parsed = [datetimeoffset]::MinValue
    [datetimeoffset]::TryParse($Value, [cultureinfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::None, [ref]$parsed)
}

function Get-VmOption {
    # The options, each read once with a literal key and checked; a value that is not one of the words, a replace or an original location never gets further.
    param([Parameter(Mandatory)][hashtable]$Options)

    $fail = { param($Name, $Rule) throw [System.ArgumentException]::new("The option '$Name' is not valid: $Rule.", 'Options') }
    $sourceVmId = $Options['sourceVmId']
    $vaultId = $Options['vaultId']
    $vmCreation = $Options['vmCreation']
    $stagingProfile = $Options['stagingProfile']
    $restoreIdentity = $Options['restoreIdentity']
    $diskEncryptionSetId = $Options['diskEncryptionSetId']
    $subnetId = $Options['subnetId']
    $recoveryPoint = $Options['recoveryPoint']
    $timeoutMinutes = $Options['timeoutMinutes']
    $propagationBudgetSeconds = $Options['propagationBudgetSeconds']
    $index = $Options['index']
    $sourceVmIds = $Options['sourceVmIds']
    $warmShell = $Options['warmShell']
    $scheduler = $Options['scheduler']
    $sharedScope = $Options['sharedScope']

    $vmPattern = "\A/subscriptions/$script:GuidShape/resourceGroups/[A-Za-z0-9._-]{1,90}/providers/Microsoft\.Compute/virtualMachines/[A-Za-z0-9._-]{1,64}\z"
    $vaultPattern = "\A/subscriptions/$script:GuidShape/resourceGroups/[A-Za-z0-9._-]{1,90}/providers/Microsoft\.RecoveryServices/vaults/[A-Za-z0-9-]{2,50}\z"
    $desPattern = "\A/subscriptions/$script:GuidShape/resourceGroups/[A-Za-z0-9._-]{1,90}/providers/Microsoft\.Compute/diskEncryptionSets/[A-Za-z0-9._-]{1,80}\z"
    $subnetPattern = "\A/subscriptions/$script:GuidShape/resourceGroups/[A-Za-z0-9._-]{1,90}/providers/Microsoft\.Network/virtualNetworks/[A-Za-z0-9._-]{1,64}/subnets/[A-Za-z0-9._-]{1,80}\z"
    $ignoreCase = $script:Invariant -bor [System.Text.RegularExpressions.RegexOptions]::IgnoreCase
    # sourceVmIds: a list of 1 to 100 ids; one id is the single flow as built, two or more are a batch whose VMs are the items
    $vmIds = @()
    if ($null -ne $sourceVmIds) {
        if ($null -ne $sourceVmId) { & $fail 'sourceVmIds' 'it is not given together with sourceVmId' }
        if ($sourceVmIds -is [string] -or $sourceVmIds -is [System.Collections.IDictionary] -or $sourceVmIds -isnot [System.Collections.IEnumerable]) { & $fail 'sourceVmIds' 'it is a list of 1 to 100 ids of virtual machines' }
        $vmIds = @($sourceVmIds)
        if ($vmIds.Count -lt 1 -or $vmIds.Count -gt 100) { & $fail 'sourceVmIds' 'it is a list of 1 to 100 ids of virtual machines' }
        $seenVm = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
        foreach ($entry in $vmIds) {
            if ($entry -isnot [string] -or -not [regex]::IsMatch($entry, $vmPattern, $ignoreCase)) { & $fail 'sourceVmIds' 'each item is the id of a virtual machine' }
            if (-not $seenVm.Add($entry)) { & $fail 'sourceVmIds' 'no id is given twice' }
        }
        if ($vmIds.Count -eq 1) { $sourceVmId = $vmIds[0] }
    }
    $isBatch = $vmIds.Count -gt 1
    if (-not $isBatch -and ($sourceVmId -isnot [string] -or -not [regex]::IsMatch($sourceVmId, $vmPattern, $ignoreCase))) { & $fail 'sourceVmId' 'it is required and is the id of a virtual machine' }
    # an absent vault is $null or an empty text, and its word is the rule text vault-id-missing in all four providers; an id that is there and is no Recovery Services vault keeps its text
    if ($null -eq $vaultId -or ($vaultId -is [string] -and $vaultId.Length -eq 0)) { & $fail 'vaultId' 'vault-id-missing' }
    if ($vaultId -isnot [string] -or -not [regex]::IsMatch($vaultId, $vaultPattern, $ignoreCase)) { & $fail 'vaultId' 'it is required and is the id of a Recovery Services vault' }
    if ($null -eq $vmCreation) { $vmCreation = 'attach' }
    if (-not (Test-VmChoice -Value $vmCreation -Allowed @('attach', 'backup-service'))) { & $fail 'vmCreation' 'it is attach or backup-service' }
    if ($null -eq $stagingProfile) { $stagingProfile = 'closed' }
    if (-not (Test-VmChoice -Value $stagingProfile -Allowed @('closed', 'shared-key'))) { & $fail 'stagingProfile' 'it is closed or shared-key' }
    if ($null -eq $restoreIdentity) { $restoreIdentity = 'auto' }
    if (-not (Test-VmChoice -Value $restoreIdentity -Allowed @('auto', 'caller', 'vault-system-identity'))) { & $fail 'restoreIdentity' 'it is auto, caller or vault-system-identity' }
    if ($null -ne $diskEncryptionSetId -and ($diskEncryptionSetId -isnot [string] -or -not [regex]::IsMatch($diskEncryptionSetId, $desPattern, $ignoreCase))) { & $fail 'diskEncryptionSetId' 'it is the id of a disk encryption set' }
    if ($null -ne $subnetId) {
        $twinNetwork = [string](Get-VmPath -InputObject $script:Context -Name @('Twin', 'VnetId'))
        $inNetwork = $subnetId -is [string] -and $twinNetwork.Length -gt 0 -and $subnetId.StartsWith($twinNetwork + '/subnets/', [System.StringComparison]::OrdinalIgnoreCase)
        if ($subnetId -isnot [string] -or -not [regex]::IsMatch($subnetId, $subnetPattern, $ignoreCase) -or -not $inNetwork) { & $fail 'subnetId' 'it is a subnet of the virtual network of the twin' }
    }
    $pointId = $null
    $choiceSelection = $null
    $choiceTier = $null
    $choiceAt = $null
    if ($null -ne $recoveryPoint) {
        if ($recoveryPoint -isnot [System.Collections.IDictionary] -and $recoveryPoint -isnot [pscustomobject]) { & $fail 'recoveryPoint' 'it is an object' }
        $given = Get-VmMember -InputObject $recoveryPoint -Name 'id'
        # an empty text is a named point that is not a point: the rule text is the word that the other providers give it; an id that is not a text keeps its own text
        if ($given -is [string] -and $given.Length -eq 0) { & $fail 'recoveryPoint' 'recovery-point-not-of-vault' }
        if ($null -ne $given -and $given -isnot [string]) { & $fail 'recoveryPoint' 'its id is text' }
        $pointId = $given
        # the choice of a point, in the words of spec.restore.recoveryPoint; a member that is not given here is read from the manifest, see Get-VmPointChoice
        $choiceSelection = Get-VmMember -InputObject $recoveryPoint -Name 'selection'
        $choiceTier = Get-VmMember -InputObject $recoveryPoint -Name 'tierPreference'
        $choiceAt = Get-VmMember -InputObject $recoveryPoint -Name 'at'
        if ($null -ne $choiceSelection -and -not (Test-VmChoice -Value $choiceSelection -Allowed @('latest', 'at'))) { & $fail 'recoveryPoint' 'its selection is latest or at' }
        if ($null -ne $choiceTier -and -not (Test-VmChoice -Value $choiceTier -Allowed @('snapshot', 'vault', 'any'))) { & $fail 'recoveryPoint' 'its tierPreference is snapshot, vault or any' }
        if ($null -ne $choiceAt -and ($choiceAt -isnot [string] -or -not (Test-VmInstant -Value $choiceAt))) { & $fail 'recoveryPoint' 'its at is an instant with a zone' }
    }
    if ($null -eq $timeoutMinutes) { $timeoutMinutes = 360 }
    if (($timeoutMinutes -isnot [int] -and $timeoutMinutes -isnot [long]) -or $timeoutMinutes -lt 1 -or $timeoutMinutes -gt 1440) { & $fail 'timeoutMinutes' 'it is a whole number from 1 to 1440' }
    if ($null -eq $propagationBudgetSeconds) { $propagationBudgetSeconds = 900 }
    if (($propagationBudgetSeconds -isnot [int] -and $propagationBudgetSeconds -isnot [long]) -or $propagationBudgetSeconds -lt 1 -or $propagationBudgetSeconds -gt 3600) { & $fail 'propagationBudgetSeconds' 'it is a whole number from 1 to 3600' }
    $indexGiven = $index
    if ($null -eq $index) { $index = 0 }
    if (($index -isnot [int] -and $index -isnot [long]) -or $index -lt 0 -or $index -gt 499) { & $fail 'index' 'it is a whole number from 0 to 499' }
    if ($isBatch) {
        # the index of a VM of a batch is its place in sourceVmIds, each VM chooses its own point, and the warm shell is for one VM
        if ($null -ne $indexGiven) { & $fail 'index' 'it is not given for a batch: the index of each VM is its place in sourceVmIds' }
        if ($null -ne $warmShell) { & $fail 'warmShell' 'it is not given for a batch' }
        $contextPoint = Get-VmPath -InputObject $script:Context -Name @('Restore', 'RecoveryPoint', 'id')
        if ($null -ne $pointId -or ($contextPoint -is [string] -and $contextPoint.Length -gt 0)) { & $fail 'recoveryPoint' 'no point is named for a batch: each VM chooses its own by selection, tierPreference and at' }
    }
    # the warm shell: an object {mode, vmId, stopBeforeSwap}; a bare word or another member is refused
    $warmMode = 'off'
    $warmVmId = $null
    $warmStop = $true
    if ($null -ne $warmShell) {
        if ($warmShell -isnot [System.Collections.IDictionary] -and $warmShell -isnot [pscustomobject]) { & $fail 'warmShell' 'it is an object {mode, vmId, stopBeforeSwap}' }
        $warmName = $(if ($warmShell -is [System.Collections.IDictionary]) { @($warmShell.Keys) } else { @($warmShell.PSObject.Properties.Name) })
        foreach ($member in $warmName) { if (@('mode', 'vmId', 'stopBeforeSwap') -cnotcontains [string]$member) { & $fail 'warmShell' 'it holds mode, vmId and stopBeforeSwap only' } }
        $modeValue = Get-VmMember -InputObject $warmShell -Name 'mode'
        if ($null -ne $modeValue) {
            if (-not (Test-VmChoice -Value $modeValue -Allowed @('off', 'prefer', 'require'))) { & $fail 'warmShell' 'its mode is off, prefer or require' }
            $warmMode = $modeValue
        }
        $shellValue = Get-VmMember -InputObject $warmShell -Name 'vmId'
        if ($null -ne $shellValue) {
            if ($shellValue -isnot [string] -or -not [regex]::IsMatch($shellValue, $vmPattern, $ignoreCase)) { & $fail 'warmShell' 'its vmId is the id of a virtual machine' }
            $warmVmId = $shellValue
        }
        $stopValue = Get-VmMember -InputObject $warmShell -Name 'stopBeforeSwap'
        if ($null -ne $stopValue) {
            if ($stopValue -isnot [bool]) { & $fail 'warmShell' 'its stopBeforeSwap is true or false' }
            $warmStop = $stopValue
        }
        if ($warmMode -cne 'off' -and $vmCreation -ceq 'backup-service') { & $fail 'warmShell' 'it works with vmCreation attach: the Backup service makes the VM of backup-service' }
    }
    if ($null -eq $scheduler) { $scheduler = 'Threads' }
    if (-not (Test-VmChoice -Value $scheduler -Allowed @('Threads', 'InProcess'))) { & $fail 'scheduler' 'it is Threads or InProcess' }
    # sharedScope is the private signal of a batch to its items: the staging storage account and the role belong to the batch
    if ($null -eq $sharedScope) { $sharedScope = $false }
    if ($sharedScope -isnot [bool]) { & $fail 'sharedScope' 'it is true or false' }
    [pscustomobject]@{
        SourceVmId               = $sourceVmId
        SourceVmIds              = [string[]]$vmIds
        IsBatch                  = $isBatch
        VaultId                  = $vaultId
        VmCreation               = $vmCreation
        StagingProfile           = $stagingProfile
        RestoreIdentity          = $restoreIdentity
        DiskEncryptionSetId      = $diskEncryptionSetId
        SubnetId                 = $subnetId
        RecoveryPointId          = $pointId
        Selection                = $choiceSelection
        TierPreference           = $choiceTier
        At                       = $choiceAt
        TimeoutMinutes           = [int]$timeoutMinutes
        PropagationBudgetSeconds = [int]$propagationBudgetSeconds
        Index                    = [int]$index
        WarmMode                 = $warmMode
        WarmVmId                 = $warmVmId
        WarmStop                 = $warmStop
        Scheduler                = $scheduler
        SharedScope              = $sharedScope
    }
}

function Get-VmRoleRequirement {
    # The one table of the Azure actions that this provider needs, by the kind of scope. The role pre-flight reads it, and the descriptor identityRoles and the rows of the
    # action map are written from it. vault and source belong to the customer (Forge only verifies them), twin is the twin group. The network
    # actions are a documented reading (Microsoft.Network was not read), the others are actions of the built-in roles. warmShell holds the two writes of
    # Invoke-WarmShellSwap beyond virtualMachines/write (deallocate and start): the role check adds them to the twin kind only when options.warmShell.mode is not off. unverified:
    # documented only, the swap was not run against a service.
    [ordered]@{
        vault         = [string[]]@(
            'Microsoft.RecoveryServices/Vaults/backupFabrics/protectionContainers/protectedItems/recoveryPoints/restore/action'
            'Microsoft.RecoveryServices/Vaults/backupFabrics/protectionContainers/protectedItems/recoveryPoints/read'
            'Microsoft.RecoveryServices/Vaults/backupJobs/read'
            'Microsoft.RecoveryServices/Vaults/read'
        )
        source        = [string[]]@(
            'Microsoft.Compute/virtualMachines/read'
            'Microsoft.Compute/skus/read'
            'Microsoft.Compute/locations/usages/read'
            'Microsoft.Resources/subscriptions/read'
        )
        twin          = [string[]]@(
            'Microsoft.Resources/subscriptions/resourceGroups/read'
            'Microsoft.Resources/tags/read'
            'Microsoft.Compute/disks/read'
            'Microsoft.Compute/disks/write'
            'Microsoft.Compute/disks/delete'
            'Microsoft.Compute/virtualMachines/read'
            'Microsoft.Compute/virtualMachines/write'
            'Microsoft.Compute/virtualMachines/delete'
            'Microsoft.Network/networkInterfaces/read'
            'Microsoft.Network/networkInterfaces/write'
            'Microsoft.Network/networkInterfaces/delete'
            'Microsoft.Network/virtualNetworks/read'
            'Microsoft.Network/virtualNetworks/subnets/join/action'
            'Microsoft.Storage/storageAccounts/read'
            'Microsoft.Storage/storageAccounts/write'
            'Microsoft.Storage/storageAccounts/delete'
            'Microsoft.Authorization/roleDefinitions/read'
        )
        twinVaultRole = [string[]]@(
            'Microsoft.Authorization/roleAssignments/read'
            'Microsoft.Authorization/roleAssignments/write'
            'Microsoft.Authorization/roleAssignments/delete'
        )
        warmShell     = [string[]]@(
            'Microsoft.Compute/virtualMachines/deallocate/action'
            'Microsoft.Compute/virtualMachines/start/action'
        )
        identityRole  = [string[]]@(
            'Microsoft.Resources/subscriptions/resourceGroups/read'
            'Microsoft.Compute/disks/read'
            'Microsoft.Compute/disks/write'
            'Microsoft.Compute/disks/beginGetAccess/action'
            'Microsoft.Compute/disks/endGetAccess/action'
            'Microsoft.Storage/storageAccounts/read'
            'Microsoft.Storage/storageAccounts/blobServices/read'
            'Microsoft.Storage/storageAccounts/blobServices/containers/read'
            'Microsoft.Storage/storageAccounts/blobServices/containers/write'
        )
    }
}

function Get-VmGroupId {
    '/subscriptions/{0}/resourceGroups/{1}' -f $script:Context.Twin.SubscriptionId, $script:Context.Twin.ResourceGroup
}

function Get-VmPlan {
    # The ids of what this call creates, from the run id and the index of the VM in its batch (0 for a single VM): the same inputs give the same ids, so a second call finds
    # what the first made. The staging account has an index of its own: a VM of a batch uses the one account of the batch, which is the account of index 0.
    param([Parameter(Mandatory)][string]$OsType, [Parameter(Mandatory)][int]$Index, [Parameter(Mandatory)][int]$StagingIndex)

    $runId = [string]$script:Context.RunId
    $kind = $(if ([string]::Equals($OsType, 'Windows', [System.StringComparison]::Ordinal)) { 'WindowsComputer' } else { 'General' })
    $group = Get-VmGroupId
    $vmName = New-RestoreResourceName -RunId $runId -Index $Index -Prefix 'vm' -Kind $kind
    $nicName = New-RestoreResourceName -RunId $runId -Index $Index -Prefix 'nic'
    $stagingName = New-RestoreResourceName -RunId $runId -Index $StagingIndex -Prefix 'stg' -Kind 'StorageAccount'
    [pscustomobject]@{
        GroupId   = $group
        VmId      = "$group/providers/Microsoft.Compute/virtualMachines/$vmName"
        NicId     = "$group/providers/Microsoft.Network/networkInterfaces/$nicName"
        StagingId = "$group/providers/Microsoft.Storage/storageAccounts/$stagingName"
    }
}

function Get-VmItemPath {
    # The id of the protected item of the VM in its vault, derived by the shape that a real read shows (a derivation, not a read): the container and the item both name
    # the resource group and the VM.
    param([Parameter(Mandatory)][pscustomobject]$Option)

    $parts = $Option.SourceVmId.Split('/')
    $name = 'iaasvmcontainerv2;{0};{1}' -f $parts[4], $parts[$parts.Count - 1]
    '{0}/backupFabrics/Azure/protectionContainers/IaasVMContainer;{1}/protectedItems/VM;{1}' -f $Option.VaultId, $name
}

function Get-VmPointChoice {
    # The choice of the point: the members of options.recoveryPoint first, and for a member that they do not give the portable preference of the manifest
    # (spec.restore.recoveryPoint, read only), in the words of Get-AzureBackupRestoreTarget: a tierPreference of vault is vault-only, any other or none is
    # snapshot-first. Returns {Reason, TargetOption, UseAt, At}; Reason is $null unless a word or an instant is not valid.
    param([Parameter(Mandatory)][pscustomobject]$Option)

    $selection = $Option.Selection
    $tier = $Option.TierPreference
    $at = $Option.At
    $manifest = Get-VmPath -InputObject $script:Context -Name @('Manifest', 'spec', 'restore', 'recoveryPoint')
    if ($null -ne $manifest) {
        if ($null -eq $selection) { $selection = Get-VmMember -InputObject $manifest -Name 'selection' }
        if ($null -eq $tier) { $tier = Get-VmMember -InputObject $manifest -Name 'tierPreference' }
        if ($null -eq $at) { $at = Get-VmMember -InputObject $manifest -Name 'at' }
    }
    if ($at -is [datetime]) { $at = Format-VmInstant -Value $at }
    $reason = $null
    if ($null -ne $selection -and -not (Test-VmChoice -Value $selection -Allowed @('latest', 'at'))) { $reason = 'recovery-point-preference-invalid' }
    elseif ($null -ne $tier -and -not (Test-VmChoice -Value $tier -Allowed @('snapshot', 'vault', 'any'))) { $reason = 'recovery-point-preference-invalid' }
    elseif ($null -ne $at -and -not (Test-VmInstant -Value $at)) { $reason = 'recovery-point-at-invalid' }
    elseif ($selection -ceq 'at' -and $null -eq $at) { $reason = 'recovery-point-at-invalid' }
    elseif ($selection -ceq 'latest' -and $null -ne $at) { $reason = 'recovery-point-preference-invalid' }
    $targetOption = @{ recoveryPoint = @{ tierPreference = $(if ($tier -ceq 'vault') { 'vault-only' } else { 'snapshot-first' }) } }
    if (-not [string]::IsNullOrEmpty($Option.SubnetId)) { $targetOption['subnetId'] = $Option.SubnetId }
    [pscustomobject]@{ Reason = $reason; TargetOption = $targetOption; UseAt = ($null -ne $at); At = $at }
}

function Get-VmPointList {
    # The recovery points of the protected item, page after page through the shared pager and normalized: the same shape in each provider. Returns
    # {Reason, Point}: Reason is $null for a complete list (an empty list is complete), protected-item-not-found when the vault has no such item and
    # recovery-point-list-incomplete when the pager could not finish.
    param([Parameter(Mandatory)][string]$ItemId)

    try { $page = Get-RestPagedItem -Context $script:Context -Door 'Backup' -Path ($ItemId + '/recoveryPoints') }
    catch {
        if (Test-VmNotFound -ErrorRecord $_) { return [pscustomobject]@{ Reason = 'protected-item-not-found'; Point = @() } }
        if ([string]::Equals($_.FullyQualifiedErrorId, 'AzureBackupListIncomplete', [System.StringComparison]::Ordinal)) { return [pscustomobject]@{ Reason = 'recovery-point-list-incomplete'; Point = @() } }
        throw
    }
    [pscustomobject]@{ Reason = $null; Point = @(ConvertTo-RestoreRecoveryPoint -Point @($page.Item) | Where-Object { $_.kind -ceq 'vm' }) }
}

function Get-VmPoint {
    # Reads the recovery point and normalizes it. Returns {Reason, Raw, Point}: Reason is $null when the point is usable, a token otherwise. A -ChosenId (the point that the
    # selection chose) is read like a given one.
    param([Parameter(Mandatory)][pscustomobject]$Option, [string]$ChosenId)

    $pointId = $(if ([string]::IsNullOrEmpty($ChosenId)) { $Option.RecoveryPointId } else { $ChosenId })
    if ($null -eq $pointId) {
        $fromContext = Get-VmPath -InputObject $script:Context -Name @('Restore', 'RecoveryPoint', 'id')
        if ($fromContext -is [string] -and $fromContext.Length -gt 0) { $pointId = $fromContext }
    }
    if ($null -eq $pointId) { return [pscustomobject]@{ Reason = 'recovery-point-missing'; Raw = $null; Point = $null; Id = $null } }
    $itemPattern = '\A' + [regex]::Escape($Option.VaultId) + '/backupFabrics/[A-Za-z0-9._;-]+/protectionContainers/[A-Za-z0-9._;-]+/protectedItems/(?<item>[A-Za-z0-9._;-]+)/recoveryPoints/[A-Za-z0-9._-]+\z'
    $match = [regex]::Match($pointId, $itemPattern, $script:Invariant -bor [System.Text.RegularExpressions.RegexOptions]::IgnoreCase)
    if (-not $match.Success) { return [pscustomobject]@{ Reason = 'recovery-point-invalid'; Raw = $null; Point = $null; Id = $pointId } }
    $vmParts = $Option.SourceVmId.Split('/')
    $segments = $match.Groups['item'].Value.Split(';')
    $sameVm = $segments.Count -ge 2 -and [string]::Equals($segments[$segments.Count - 1], $vmParts[$vmParts.Count - 1], [System.StringComparison]::OrdinalIgnoreCase) -and [string]::Equals($segments[$segments.Count - 2], $vmParts[4], [System.StringComparison]::OrdinalIgnoreCase)
    if (-not $sameVm) { return [pscustomobject]@{ Reason = 'recovery-point-of-another-vm'; Raw = $null; Point = $null; Id = $pointId } }
    try { $raw = Invoke-AzureBackupRest -Context $script:Context -Method 'GET' -Path $pointId }
    catch {
        if (Test-VmNotFound -ErrorRecord $_) { return [pscustomobject]@{ Reason = 'recovery-point-not-found'; Raw = $null; Point = $null; Id = $pointId } }
        throw
    }
    $kept = @(ConvertTo-RestoreRecoveryPoint -Point $raw)
    if ($kept.Count -ne 1 -or $kept[0].kind -cne 'vm' -or -not [string]::Equals([string]$kept[0].recoveryPoint.id, $pointId, [System.StringComparison]::OrdinalIgnoreCase)) {
        return [pscustomobject]@{ Reason = 'recovery-point-unusable'; Raw = $raw; Point = $null; Id = $pointId }
    }
    [pscustomobject]@{ Reason = $null; Raw = $raw; Point = $kept[0]; Id = $pointId }
}

function Get-VmChosenPoint {
    # The point of the call. A given id is read as it is; otherwise the points of the item are listed and Select-AzureBackupRecoveryPoint chooses one with the
    # preference of the target (the clock is this call's own), and the chosen one is read like a given id with the tier that the selection chose laid over it.
    # Returns {Reason, Raw, Point, Id, Selection}.
    param([Parameter(Mandatory)][pscustomobject]$Option, [Parameter(Mandatory)][pscustomobject]$Choice, [AllowNull()][object]$Target, [Parameter(Mandatory)][string]$ItemId)

    $answer = { param($Read, $Selection) [pscustomobject]@{ Reason = $Read.Reason; Raw = $Read.Raw; Point = $Read.Point; Id = $Read.Id; Selection = $Selection } }
    $none = { param($Reason) [pscustomobject]@{ Reason = $Reason; Raw = $null; Point = $null; Id = $null } }
    if ($null -ne $Choice.Reason) { return (& $answer (& $none $Choice.Reason) $null) }
    $read = Get-VmPoint -Option $Option
    if ($read.Reason -cne 'recovery-point-missing' -or $null -eq $Target -or $Target.available -ne $true) { return (& $answer $read $null) }
    $list = Get-VmPointList -ItemId $ItemId
    if ($null -ne $list.Reason) { return (& $answer (& $none $list.Reason) $null) }
    $argument = @{ Points = [object[]]@($list.Point); Preference = [string]$Target.effectivePreference; Now = [datetime]::UtcNow }
    if ($Choice.UseAt) { $argument['At'] = $Choice.At }
    $selection = Select-AzureBackupRecoveryPoint @argument
    if (-not $selection.available) { return (& $answer (& $none 'no-recovery-point') $selection) }
    $chosen = Get-VmPoint -Option $Option -ChosenId ([string]$selection.recoveryPoint.id)
    if ($null -ne $chosen.Point) {
        $point = $chosen.Point.PSObject.Copy()
        $point.recoveryPoint = $selection.recoveryPoint
        $chosen = [pscustomobject]@{ Reason = $null; Raw = $chosen.Raw; Point = $point; Id = $chosen.Id }
    }
    & $answer $chosen $selection
}

function Test-VmUnreadable {
    # Whether a read was refused or found nothing (403 or 404): the fact behind it stays unknown, which fails closed. Any other failure is not swallowed.
    param([Parameter(Mandatory)][System.Management.Automation.ErrorRecord]$ErrorRecord)

    $exception = $ErrorRecord.Exception
    $exception -is [ScanAzRestFailed] -and ([string]$exception.StatusCode -ceq '403' -or [string]$exception.StatusCode -ceq '404')
}

function Get-VmEligibilityFact {
    # The facts that Test-AzureBackupRestoreEligibility needs for a restore into another subscription, and only then: the tenant of the vault (its own answer), the tenant of the
    # subscription of the twin (one read of the subscription; unverified: that the service answers tenantId there) and what the source VM says of its disks. A fact that cannot
    # be read is left out, which is unknown, and unknown fails closed. pairedRegion and the other booleans are never given.
    param([Parameter(Mandatory)][pscustomobject]$Option, [AllowNull()][object]$Vault, [Parameter(Mandatory)][object]$Target)

    $fact = @{}
    if ($Target.isolated -ne $true) { return $fact }
    $guid = "\A$script:GuidShape\z"
    $sourceTenant = Get-VmPath -InputObject $Vault -Name @('identity', 'tenantId')
    if ($sourceTenant -is [string] -and [regex]::IsMatch($sourceTenant, $guid, $script:Invariant)) { $fact['sourceTenantId'] = $sourceTenant }
    $subscription = $null
    try { $subscription = Invoke-TwinResourceRest -Context $script:Context -Method 'GET' -Path ('/subscriptions/' + [string]$Target.subscriptionId) }
    catch { if (-not (Test-VmUnreadable -ErrorRecord $_)) { throw } }
    $targetTenant = Get-VmMember -InputObject $subscription -Name 'tenantId'
    if ($targetTenant -is [string] -and [regex]::IsMatch($targetTenant, $guid, $script:Invariant)) { $fact['targetTenantId'] = $targetTenant }
    $machine = $null
    try { $machine = Invoke-TwinResourceRest -Context $script:Context -Method 'GET' -Path $Option.SourceVmId }
    catch { if (-not (Test-VmUnreadable -ErrorRecord $_)) { throw } }
    if ($null -ne $machine) {
        $disk = @(Get-VmList -InputObject $machine -Name @('properties', 'storageProfile', 'dataDisks')) + @(Get-VmList -InputObject $machine -Name @('properties', 'storageProfile', 'osDisk'))
        $fact['isCmkEncrypted'] = @($disk | Where-Object { $key = Get-VmPath -InputObject $_ -Name @('managedDisk', 'diskEncryptionSet', 'id'); $key -is [string] -and $key.Length -gt 0 }).Count -gt 0
        $fact['hasUnmanagedDisk'] = @($disk | Where-Object { $null -ne (Get-VmMember -InputObject $_ -Name 'vhd') }).Count -gt 0
    }
    $fact
}

function Get-VmRefusal {
    # What the target and the eligibility refuse, by the id of the check that says it, each with its reason token (only what is refused). The token of an eligibility refusal
    # is the id of its first refusing (medium) finding: the findings come in the order of the rules, and the id tells which rule.
    param([AllowNull()][object]$Target, [AllowNull()][object]$Verdict)

    $refusal = @{}
    if ($null -ne $Target -and $Target.available -ne $true) {
        $word = [string]$Target.reason
        $first = @($Target.findings | Where-Object { $_.severity -ceq 'medium' } | Select-Object -First 1)
        $refusal[$word] = $(if ($first.Count -gt 0) { [string]$first[0].id } else { $script:TargetRefusalToken[$word] })
    }
    if ($null -ne $Verdict -and $Verdict.eligible -ne $true) {
        foreach ($finding in @($Verdict.findings)) {
            if ($finding.severity -cne 'medium') { continue }
            $id = [string]$finding.id
            $check = $(if ($id.StartsWith('retention-', [System.StringComparison]::Ordinal)) { 'retention' } elseif ($id.StartsWith('region-', [System.StringComparison]::Ordinal)) { 'region' } else { 'csr-constraint' })
            if (-not $refusal.ContainsKey($check)) { $refusal[$check] = $id }
        }
    }
    $refusal
}

function Add-VmRefusal {
    # A refusal turns a check that passed into an unavailable one; a check that is unavailable already keeps its own reason.
    param([Parameter(Mandatory)][pscustomobject]$Check, [Parameter(Mandatory)][hashtable]$Refusal)

    if ($Check.state -ceq 'unavailable' -or -not $Refusal.ContainsKey($Check.id)) { return $Check }
    ConvertTo-VmCheck -Id $Check.id -Reason $Refusal[$Check.id]
}

function Get-VmWiringFinding {
    # The findings of the target, the selection and the eligibility, in that order. subnet-unresolved is left out: this provider resolves the subnet by its own read.
    param([AllowNull()][object]$Target, [AllowNull()][object]$Selection, [AllowNull()][object]$Verdict)

    foreach ($source in @($Target, $Selection, $Verdict)) {
        if ($null -eq $source) { continue }
        foreach ($finding in @($source.findings)) { if ([string]$finding.id -cne 'subnet-unresolved') { $finding } }
    }
}

function ConvertTo-VmCheck {
    param([Parameter(Mandatory)][string]$Id, [AllowNull()][string]$Reason)

    [pscustomobject]@{ id = $Id; state = $(if ([string]::IsNullOrEmpty($Reason)) { 'pass' } else { 'unavailable' }); reason = $(if ([string]::IsNullOrEmpty($Reason)) { $null } else { $Reason }) }
}

function Get-VmCoreCheck {
    # One core check of the stage-module framework through Test-RestorePreflight, which reads and never writes.
    param([Parameter(Mandatory)][hashtable]$Entry)

    $answer = Test-RestorePreflight -Context $script:Context -Checks @($Entry)
    @($answer.checks)[0]
}

function Get-VmSku {
    # The capabilities of the size that the point names, from the SKU list of the twin region: at most five pages, never more.
    param([Parameter(Mandatory)][string]$VmSize)

    $subscription = [string]$script:Context.Twin.SubscriptionId
    $region = [string]$script:Context.Twin.Region
    $path = "/subscriptions/$subscription/providers/Microsoft.Compute/skus"
    $parameter = @{ '$filter' = "location eq '$region'" }
    for ($page = 1; $page -le $script:MaxSkuPages; $page++) {
        $answer = Invoke-TwinResourceRest -Context $script:Context -Method 'GET' -Path $path -UriParameter $parameter
        foreach ($entry in (Get-VmList -InputObject $answer -Name @('value'))) {
            $name = Get-VmMember -InputObject $entry -Name 'name'
            $type = Get-VmMember -InputObject $entry -Name 'resourceType'
            if ($name -isnot [string] -or $type -isnot [string] -or -not [string]::Equals($name, $VmSize, [System.StringComparison]::Ordinal) -or -not [string]::Equals($type, 'virtualMachines', [System.StringComparison]::Ordinal)) { continue }
            $vcpu = $null
            foreach ($capability in (Get-VmList -InputObject $entry -Name @('capabilities'))) {
                if ([string]::Equals([string](Get-VmMember -InputObject $capability -Name 'name'), 'vCPUs', [System.StringComparison]::Ordinal)) {
                    $parsed = 0
                    if ([int]::TryParse([string](Get-VmMember -InputObject $capability -Name 'value'), [System.Globalization.NumberStyles]::None, [System.Globalization.CultureInfo]::InvariantCulture, [ref]$parsed) -and $parsed -ge 1) { $vcpu = $parsed }
                }
            }
            $family = Get-VmMember -InputObject $entry -Name 'family'
            $restricted = @(Get-VmList -InputObject $entry -Name @('restrictions')).Count -gt 0
            return [pscustomobject]@{ Vcpu = $vcpu; Family = $(if ($family -is [string]) { $family } else { $null }); Restricted = $restricted }
        }
        $link = Get-VmMember -InputObject $answer -Name 'nextLink'
        if ($link -isnot [string] -or $link.Length -eq 0) { return $null }
        $query = $link.Substring($link.IndexOf('?', [System.StringComparison]::Ordinal) + 1)
        $parameter = @{}
        foreach ($pair in $query.Split('&')) {
            $at = $pair.IndexOf('=', [System.StringComparison]::Ordinal)
            if ($at -lt 1) { return $null }
            $key = [System.Uri]::UnescapeDataString($pair.Substring(0, $at))
            if ([string]::Equals($key, 'api-version', [System.StringComparison]::OrdinalIgnoreCase)) { continue }
            $parameter[$key] = [System.Uri]::UnescapeDataString($pair.Substring($at + 1))
        }
        if ($parameter.Count -eq 0) { return $null }
    }
    $null
}

function Get-VmSubnet {
    # The compute subnet of the twin: the given one, or the only subnet of the twin network whose name ends in -compute. Returns {Id, Reason}.
    param([AllowNull()][string]$SubnetId)

    if (-not [string]::IsNullOrEmpty($SubnetId)) { return [pscustomobject]@{ Id = $SubnetId; Reason = $null } }
    $vnetId = [string]$script:Context.Twin.VnetId
    if ($vnetId.Length -eq 0) { return [pscustomobject]@{ Id = $null; Reason = 'subnet-unresolved' } }
    $network = Invoke-TwinResourceRest -Context $script:Context -Method 'GET' -Path $vnetId
    $found = [System.Collections.Generic.List[string]]::new()
    foreach ($subnet in (Get-VmList -InputObject $network -Name @('properties', 'subnets'))) {
        $name = Get-VmMember -InputObject $subnet -Name 'name'
        $id = Get-VmMember -InputObject $subnet -Name 'id'
        if ($name -is [string] -and $id -is [string] -and $name.EndsWith('-compute', [System.StringComparison]::OrdinalIgnoreCase)) { $found.Add($id) }
    }
    if ($found.Count -eq 1) { return [pscustomobject]@{ Id = $found[0]; Reason = $null } }
    [pscustomobject]@{ Id = $null; Reason = $(if ($found.Count -eq 0) { 'subnet-unresolved' } else { 'subnet-ambiguous' }) }
}

function Get-VmRoleDefinition {
    # The custom role of the vault identity, read by its name through the twin door and judged by the one judge of AzureBackupRest, Get-BackupRoleDefinition (the same rule and the same four
    # words for VM, Disk and Blob): {Id, Actions, Reason}; Reason is $null when the role may be granted. The role is kept exactly as read: the helper judges the list that it is told while the
    # assignment grants the definition that was read, so a list that left something out would hide it from the helper.
    $scope = Get-VmGroupId
    $answer = Invoke-TwinResourceRest -Context $script:Context -Method 'GET' -Path "$scope/providers/Microsoft.Authorization/roleDefinitions" -UriParameter @{ '$filter' = "roleName eq '$script:VmRoleName'" }
    Get-BackupRoleDefinition -Answer $answer -RoleName $script:VmRoleName -SubscriptionId ([string]$script:Context.Twin.SubscriptionId)
}

function Get-VmCheckWithRole {
    # The checks of the pre-flight with the role check answered again: the role was read once more right before the first write and it is not the role that the pre-flight saw.
    param([Parameter(Mandatory)][object[]]$Check, [Parameter(Mandatory)][string]$Reason)

    $list = [System.Collections.Generic.List[object]]::new()
    foreach ($entry in $Check) {
        if ([string]::Equals([string]$entry.id, 'role', [System.StringComparison]::Ordinal)) { $list.Add((ConvertTo-VmCheck -Id 'role' -Reason $Reason)) }
        else { $list.Add($entry) }
    }
    $list.ToArray()
}

function Get-VmPreflight {
    # The checks of the pre-flight, in a fixed order, from reads only. Returns {Checks, Point, Vault, Subnet, Identity, Sku}. It keeps no role definition: the role is read again right before the first write.
    param([Parameter(Mandatory)][pscustomobject]$Option)

    $checks = [System.Collections.Generic.List[object]]::new()
    $requirement = Get-VmRoleRequirement
    $choice = Get-VmPointChoice -Option $Option
    $itemId = Get-VmItemPath -Option $Option
    $target = $null
    if ($null -eq $choice.Reason) { $target = Get-AzureBackupRestoreTarget -Context $script:Context -Item @{ id = $itemId } -Options $choice.TargetOption }
    $pointRead = Get-VmChosenPoint -Option $Option -Choice $choice -Target $target -ItemId $itemId
    $point = $pointRead.Point

    $vault = Invoke-AzureBackupRest -Context $script:Context -Method 'GET' -Path $Option.VaultId
    $verdict = $null
    if ($null -ne $point -and $null -ne $target) {
        $verdict = Test-AzureBackupRestoreEligibility -Point $point -Vault $vault -Item @{ id = $itemId } -Target $target -Options (Get-VmEligibilityFact -Option $Option -Vault $vault -Target $target)
    }
    $refusal = Get-VmRefusal -Target $target -Verdict $verdict
    $retentionReason = $pointRead.Reason
    if ($null -eq $retentionReason -and $refusal.ContainsKey('retention')) { $retentionReason = $refusal['retention'] }
    $checks.Add((ConvertTo-VmCheck -Id 'retention' -Reason $retentionReason))
    $principal = Get-VmPath -InputObject $vault -Name @('identity', 'principalId')
    $identityType = Get-VmPath -InputObject $vault -Name @('identity', 'type')
    $hasVaultIdentity = $principal -is [string] -and [regex]::IsMatch($principal, "\A$script:GuidShape\z", $script:Invariant) -and $identityType -is [string] -and $identityType.IndexOf('SystemAssigned', [System.StringComparison]::Ordinal) -ge 0
    $needsVaultIdentity = [string]::Equals($Option.RestoreIdentity, 'vault-system-identity', [System.StringComparison]::Ordinal) -or ([string]::Equals($Option.RestoreIdentity, 'auto', [System.StringComparison]::Ordinal) -and [string]::Equals($Option.StagingProfile, 'closed', [System.StringComparison]::Ordinal))
    $useVaultIdentity = $hasVaultIdentity -and ([string]::Equals($Option.RestoreIdentity, 'vault-system-identity', [System.StringComparison]::Ordinal) -or [string]::Equals($Option.RestoreIdentity, 'auto', [System.StringComparison]::Ordinal))
    $identity = [pscustomobject]@{ Use = $useVaultIdentity; PrincipalId = $(if ($hasVaultIdentity) { [string]$principal } else { $null }) }

    $roleReason = $null
    $group = Get-VmGroupId
    $twinAction = [string[]]$requirement['twin']
    if ($useVaultIdentity) { $twinAction = [string[]]($twinAction + $requirement['twinVaultRole']) }
    if ($Option.WarmMode -cne 'off') { $twinAction = [string[]]($twinAction + $requirement['warmShell']) }
    $requirementList = @(
        @{ Scope = $Option.VaultId; Action = [string[]]$requirement['vault'] }
        @{ Scope = $Option.SourceVmId; Action = [string[]]$requirement['source'] }
        @{ Scope = $group; Action = $twinAction }
    )
    $roleCheck = Get-VmCoreCheck -Entry @{ Id = 'role'; Requirement = $requirementList }
    $roleReason = $roleCheck.reason
    if ($null -eq $roleReason -and $useVaultIdentity) { $roleReason = (Get-VmRoleDefinition).Reason }
    $checks.Add((ConvertTo-VmCheck -Id 'role' -Reason $roleReason))

    $sku = $null
    $quotaReason = $null
    if ($null -eq $point -or [string]::IsNullOrEmpty([string]$point.vmSize)) { $quotaReason = 'vm-size-unknown' }
    else {
        $sku = Get-VmSku -VmSize ([string]$point.vmSize)
        if ($null -eq $sku -or $null -eq $sku.Vcpu) { $quotaReason = 'sku-unknown' }
        elseif ($sku.Restricted) { $quotaReason = 'sku-restricted' }
    }
    if ($null -eq $quotaReason) {
        $quotaEntry = @{ Id = 'quota'; Vcpu = [int]$sku.Vcpu }
        if (-not [string]::IsNullOrEmpty($sku.Family)) { $quotaEntry['Family'] = $sku.Family }
        $quotaReason = (Get-VmCoreCheck -Entry $quotaEntry).reason
    }
    $checks.Add((ConvertTo-VmCheck -Id 'quota' -Reason $quotaReason))

    $vaultRegion = Get-VmMember -InputObject $vault -Name 'location'
    $regionEntry = @{ Id = 'region'; VaultId = $Option.VaultId }
    if ($vaultRegion -is [string] -and $vaultRegion.Length -gt 0) { $regionEntry['SourceRegion'] = $vaultRegion }
    $checks.Add((Add-VmRefusal -Check (Get-VmCoreCheck -Entry $regionEntry) -Refusal $refusal))
    $checks.Add((Add-VmRefusal -Check (Get-VmCoreCheck -Entry @{ Id = 'target-group'; VaultId = $Option.VaultId }) -Refusal $refusal))
    $vnetCheck = Get-VmCoreCheck -Entry @{ Id = 'target-vnet' }
    $subnet = [pscustomobject]@{ Id = $null; Reason = $null }
    $vnetReason = $vnetCheck.reason
    if ($null -eq $vnetReason) {
        $subnet = Get-VmSubnet -SubnetId $Option.SubnetId
        $vnetReason = $subnet.Reason
    }
    $checks.Add((Add-VmRefusal -Check (ConvertTo-VmCheck -Id 'target-vnet' -Reason $vnetReason) -Refusal $refusal))

    $keyProof = $null -ne $point -and $point.isEncrypted -is [bool] -and (-not $point.isEncrypted -or -not [string]::IsNullOrEmpty($Option.DiskEncryptionSetId))
    $checks.Add((Get-VmCoreCheck -Entry @{ Id = 'key-access'; Proof = [bool]$keyProof }))

    $identityReason = $null
    if ($needsVaultIdentity -and -not $hasVaultIdentity) { $identityReason = 'no-system-identity' }
    $checks.Add((ConvertTo-VmCheck -Id 'vault-identity' -Reason $identityReason))
    $stagingReason = $null
    if ([string]::Equals($Option.StagingProfile, 'closed', [System.StringComparison]::Ordinal) -and [string]::Equals($Option.RestoreIdentity, 'caller', [System.StringComparison]::Ordinal)) { $stagingReason = 'closed-needs-vault-identity' }
    elseif ([string]::IsNullOrEmpty([string]$script:Context.Twin.Region)) { $stagingReason = 'twin-region-unknown' }
    $checks.Add((ConvertTo-VmCheck -Id 'staging-storage' -Reason $stagingReason))
    if ($refusal.ContainsKey('csr-constraint')) { $checks.Add((ConvertTo-VmCheck -Id 'csr-constraint' -Reason $refusal['csr-constraint'])) }

    [pscustomobject]@{ Checks = $checks.ToArray(); Point = $point; PointId = $pointRead.Id; Raw = $pointRead.Raw; Vault = $vault; Subnet = $subnet; Identity = $identity; Sku = $sku; Finding = @(Get-VmWiringFinding -Target $target -Selection $pointRead.Selection -Verdict $verdict) }
}

function Get-VmStagingBody {
    # The staging storage account of one profile. closed: the firewall denies everything but the trusted Microsoft services and shared-key access is off (identity-based
    # restore). shared-key: the account answers a key. Always Standard_LRS, never zone redundant (the Learn pages disagree), TLS 1.2 and no public blobs.
    param([Parameter(Mandatory)][string]$StagingProfile, [Parameter(Mandatory)][hashtable]$Tag)

    $closed = [string]::Equals($StagingProfile, 'closed', [System.StringComparison]::Ordinal)
    $property = [ordered]@{
        allowSharedKeyAccess     = (-not $closed)
        allowBlobPublicAccess    = $false
        supportsHttpsTrafficOnly = $true
        minimumTlsVersion        = 'TLS1_2'
        networkAcls              = [ordered]@{ defaultAction = $(if ($closed) { 'Deny' } else { 'Allow' }); bypass = 'AzureServices' }
    }
    [ordered]@{ location = [string]$script:Context.Twin.Region; sku = @{ name = 'Standard_LRS' }; kind = 'StorageV2'; tags = $Tag; properties = $property }
}

function Add-VmFinding {
    param([Parameter(Mandatory)][hashtable]$Run, [Parameter(Mandatory)][string]$Id, [Parameter(Mandatory)][string]$Title, [string]$ResourceRef)

    $spec = $script:FindingSpec[$Id]
    $finding = [ordered]@{ id = $Id; severity = $spec.Severity; category = $spec.Category; title = $Title }
    if (-not [string]::IsNullOrEmpty($ResourceRef)) { $finding['resourceRef'] = $ResourceRef }
    $Run.Findings.Add([pscustomobject]$finding)
}

function Get-VmRef {
    # The ref of a kind and an id that this run recorded already, or $null: a second call with the same run id finds the refs of the first.
    param([Parameter(Mandatory)][string]$Kind, [Parameter(Mandatory)][string]$ResourceId)

    foreach ($candidate in @($script:Context.Restore.CleanupRefs)) {
        $candidateKind = Get-VmMember -InputObject $candidate -Name 'kind'
        $candidateId = Get-VmMember -InputObject $candidate -Name 'resourceId'
        if ($candidateKind -is [string] -and $candidateId -is [string] -and [string]::Equals($candidateKind, $Kind, [System.StringComparison]::Ordinal) -and [string]::Equals($candidateId, $ResourceId, [System.StringComparison]::OrdinalIgnoreCase)) { return $candidate }
    }
    $null
}

function Use-VmRef {
    # Records the ref of a resource that is about to be created, once: the ref of an earlier call of the same run is the same ref.
    param([Parameter(Mandatory)][string]$Kind, [Parameter(Mandatory)][string]$ResourceId, [hashtable]$Proof)

    $existing = Get-VmRef -Kind $Kind -ResourceId $ResourceId
    if ($null -ne $existing) { return $existing }
    if ($null -ne $Proof) { return (Add-RestoreCleanupRef -Context $script:Context -Kind $Kind -ResourceId $ResourceId -Proof $Proof) }
    Add-RestoreCleanupRef -Context $script:Context -Kind $Kind -ResourceId $ResourceId
}

function Get-VmRefList {
    # The refs of this call that the context holds, in the order of their removal: vm, network-interface (none in backup-service mode), the staging storage-account (none for
    # a VM of a batch, whose staging account belongs to the batch) and the restored-disk-set. A ref that was removed stays in the context (only Add-RestoreCleanupRef changes
    # the list), so this is also the list of what the call recorded.
    param([Parameter(Mandatory)][pscustomobject]$Plan, [Parameter(Mandatory)][bool]$BackupService, [bool]$SharedScope = $false)

    $wanted = [System.Collections.Generic.List[object]]::new()
    $wanted.Add(@('vm', $Plan.VmId))
    if (-not $BackupService) { $wanted.Add(@('network-interface', $Plan.NicId)) }
    if (-not $SharedScope) { $wanted.Add(@('storage-account', $Plan.StagingId)) }
    $wanted.Add(@('restored-disk-set', $Plan.GroupId))
    foreach ($pair in $wanted) {
        $ref = Get-VmRef -Kind $pair[0] -ResourceId $pair[1]
        if ($null -ne $ref) { $ref }
    }
}

function New-VmStaging {
    # The staging storage account of a run: tagged with the run and with the role restore-staging, created and waited for. Returns the answer of Wait-VmResource.
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
    param([Parameter(Mandatory)][pscustomobject]$Option, [Parameter(Mandatory)][string]$StagingId, [Parameter(Mandatory)][datetime]$Deadline)

    $stagingTag = Get-ForgeRunTag -RunId $script:Context.RunId -TtlMinutes $script:Context.Extension.TtlMinutes -Role $script:StagingRole
    [void](Invoke-TwinResourceRest -Context $script:Context -Method 'PUT' -Path $StagingId -Body (Get-VmStagingBody -StagingProfile $Option.StagingProfile -Tag $stagingTag))
    Wait-VmResource -Id $StagingId -Deadline $Deadline
}

function Test-VmSharedStaging {
    # Whether the staging account of the batch is there and carries the tag of this run (a VM of a batch never makes it, and a VM that is run alone with the signal of a batch finds none).
    param([Parameter(Mandatory)][string]$StagingId)

    try { $account = Invoke-TwinResourceRest -Context $script:Context -Method 'GET' -Path $StagingId }
    catch {
        if (Test-VmNotFound -ErrorRecord $_) { return $false }
        throw
    }
    $drill = Get-VmPath -InputObject $account -Name @('tags', 'drillId')
    $drill -is [string] -and [string]::Equals($drill, [string]$script:Context.RunId, [System.StringComparison]::Ordinal)
}

function Wait-VmResource {
    # Reads a resource until its provisioning state is Succeeded. Returns {State, Resource, At}: State is Succeeded, Failed or TimedOut; a 404 right after the write is not yet.
    param([Parameter(Mandatory)][string]$Id, [Parameter(Mandatory)][datetime]$Deadline)

    $wait = 1
    while ($true) {
        $resource = $null
        try { $resource = Invoke-TwinResourceRest -Context $script:Context -Method 'GET' -Path $Id }
        catch { if (-not (Test-VmNotFound -ErrorRecord $_)) { throw } }
        if ($null -ne $resource) {
            $state = [string](Get-VmPath -InputObject $resource -Name @('properties', 'provisioningState'))
            if ([string]::Equals($state, 'Succeeded', [System.StringComparison]::Ordinal)) { return [pscustomobject]@{ State = 'Succeeded'; Resource = $resource; At = [datetime]::UtcNow } }
            if ([string]::Equals($state, 'Failed', [System.StringComparison]::Ordinal) -or [string]::Equals($state, 'Canceled', [System.StringComparison]::Ordinal)) { return [pscustomobject]@{ State = 'Failed'; Resource = $resource; At = [datetime]::UtcNow } }
        }
        if ([datetime]::UtcNow -ge $Deadline) { return [pscustomobject]@{ State = 'TimedOut'; Resource = $resource; At = [datetime]::UtcNow } }
        Start-Sleep -Seconds $wait
        $wait = [math]::Min($wait * 2, 15)
    }
}

function Set-VmFailure {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
    param([Parameter(Mandatory)][hashtable]$Run, [Parameter(Mandatory)][string]$Reason, [Parameter(Mandatory)][string]$Detail)

    if ($null -eq $Run.Failure) { $Run.Failure = [pscustomobject]@{ reason = $Reason; detail = $Detail } }
}

function Find-VmRestoreJob {
    # The job that the restore request started, when the answer of the request does not name it: the restore jobs of the vault that started at or after requestedAt and
    # that name this VM (a job that names no machine, or another one, is not adopted: only a positive match counts). Exactly one is adopted; none or more than one leaves the
    # ref without a jobId. Returns {JobId, Count, Status}: Status is the status that the one adopted job had when it was read, or $null. Every read follows a request that was sent,
    # so a throttle is waited out in place and never leaves the call. The context is the call's unless a cleanup gives one with a fresh deadline.
    param([Parameter(Mandatory)][pscustomobject]$Option, [Parameter(Mandatory)][datetime]$RequestedAt, [pscustomobject]$Context = $script:Context)

    $vaultId = $Option.VaultId
    $since = $RequestedAt
    $candidate = @(Invoke-AcceptedRestoreRead -Context $Context -ScriptBlock { Get-AzureBackupJob -Context $Context -VaultId $vaultId -Since $since -Operation 'Restore' })
    if ($candidate.Count -gt 5) { return [pscustomobject]@{ JobId = $null; Count = $candidate.Count; Status = $null } }
    $vmName = ($Option.SourceVmId.Split('/'))[-1]
    $mine = [System.Collections.Generic.List[string]]::new()
    $status = $null
    foreach ($job in $candidate) {
        $jobPath = $vaultId + '/backupJobs/' + $job.name
        $read = @(Invoke-AcceptedRestoreRead -Context $Context -ScriptBlock { Invoke-AzureBackupRest -Context $Context -Method 'GET' -Path $jobPath })
        $raw = $(if ($read.Count -gt 0) { $read[0] } else { $null })
        $entity = Get-VmPath -InputObject $raw -Name @('properties', 'entityFriendlyName')
        if ($entity -is [string] -and [string]::Equals($entity, $vmName, [System.StringComparison]::OrdinalIgnoreCase)) {
            $mine.Add([string]$job.name)
            $status = Get-VmPath -InputObject $raw -Name @('properties', 'status')
        }
    }
    [pscustomobject]@{ JobId = $(if ($mine.Count -eq 1) { $mine[0] } else { $null }); Count = $mine.Count; Status = $(if ($mine.Count -eq 1 -and $status -is [string]) { $status } else { $null }) }
}

function Save-VmLease {
    # Writes the lease of this restore for the planned machine of the call: the state, the instant of the request, the vault and, when it is known, the job. The
    # lease is a file of the artifacts folder of the run; when the context has none nothing is written and the call runs as it did before the lease.
    param([Parameter(Mandatory)][pscustomobject]$Plan, [Parameter(Mandatory)][string]$State, [Parameter(Mandatory)][datetime]$RequestedAt, [Parameter(Mandatory)][pscustomobject]$Option, [string]$JobId)

    $argument = @{ Context = $script:Context; Provider = $script:ProviderId; Key = $Plan.VmId; State = $State; RequestedAt = $RequestedAt; VaultId = $Option.VaultId }
    if (-not [string]::IsNullOrEmpty($JobId)) { $argument['JobId'] = $JobId }
    [void](Set-RestoreLease @argument)
}

function Test-VmResource {
    # Whether a resource of the twin group exists now: one read through the twin door, and a 404 is "no". Any other failure goes up, so that a call never takes for its own what it could not read.
    param([Parameter(Mandatory)][string]$Id)

    try { [void](Invoke-TwinResourceRest -Context $script:Context -Method 'GET' -Path $Id) }
    catch {
        if (Test-VmNotFound -ErrorRecord $_) { return $false }
        throw
    }
    $true
}

function Test-VmJobOver {
    # Whether a status of a restore job is one that a job never leaves.
    param([AllowNull()][object]$Status)

    $Status -is [string] -and @('Completed', 'CompletedWithWarnings', 'Failed', 'Cancelled') -ccontains $Status
}

function Get-VmLeaseDecision {
    # What the lease of this restore says that a call does: first (no lease, an abandoned one, one of another vault, or a completed one whose machine is gone or
    # carries no tag of the run: the request is sent), unknown (requested: a request of this run was sent and its job is not known, so the job is looked for and no request is sent),
    # resume (accepted: the job is known, and the call goes on from it with no request) or adopt (completed, and the machine is there with the tag of the run: nothing is sent or written,
    # and the refs and the restored resources are read and handed over). Reads the lease and, for a completed one, the machine. Returns {Mode, Lease}.
    param([Parameter(Mandatory)][pscustomobject]$Option, [Parameter(Mandatory)][pscustomobject]$Plan)

    $first = [pscustomobject]@{ Mode = 'first'; Lease = $null }
    $lease = Get-RestoreLease -Context $script:Context -Provider $script:ProviderId -Key $Plan.VmId
    if ($null -eq $lease -or [string]::Equals($lease.State, 'abandoned', [System.StringComparison]::Ordinal)) { return $first }
    if ($null -ne $lease.VaultId -and -not [string]::Equals($lease.VaultId, $Option.VaultId, [System.StringComparison]::OrdinalIgnoreCase)) { return $first }
    if ([string]::Equals($lease.State, 'requested', [System.StringComparison]::Ordinal)) { return [pscustomobject]@{ Mode = 'unknown'; Lease = $lease } }
    if ([string]::Equals($lease.State, 'accepted', [System.StringComparison]::Ordinal)) {
        if ($null -eq $lease.JobId) { return [pscustomobject]@{ Mode = 'unknown'; Lease = $lease } }
        return [pscustomobject]@{ Mode = 'resume'; Lease = $lease }
    }
    try { $machine = Invoke-TwinResourceRest -Context $script:Context -Method 'GET' -Path $Plan.VmId }
    catch {
        if (Test-VmNotFound -ErrorRecord $_) { return $first }
        throw
    }
    $drill = Get-VmPath -InputObject $machine -Name @('tags', 'drillId')
    if ($drill -is [string] -and [string]::Equals($drill, [string]$script:Context.RunId, [System.StringComparison]::Ordinal)) { return [pscustomobject]@{ Mode = 'adopt'; Lease = $lease } }
    $first
}

function Add-VmJobUnknownFinding {
    # The finding for a restore job that could not be named after the request: more than one (restore-job-ambiguous) or none (trigger-response-lost). The disks that the service named stay in
    # the twin group until the TTL removes them.
    param([Parameter(Mandatory)][hashtable]$Run, [Parameter(Mandatory)][int]$Count)

    $tail = " the disks that the Backup service named stay in the twin group $($script:Context.Twin.ResourceGroup) until its TTL of $($script:Context.Extension.TtlMinutes) minutes removes them."
    if ($Count -gt 1) { Add-VmFinding -Run $Run -Id 'restore-job-ambiguous' -Title ('More than one restore job of the vault started after the restore request, so none was adopted;' + $tail) }
    else { Add-VmFinding -Run $Run -Id 'trigger-response-lost' -Title ('The restore request was sent but no restore job could be identified;' + $tail) }
}

function Resolve-VmMissingJob {
    # The finally of a call that was interrupted after the restore request and before it knew the job (the deadline, a read that failed): the job is looked for as the call looks for it, with a
    # context that has a fresh deadline (the deadline of the call may have passed), and when exactly one restore job of the vault names this VM after the request it is written into the proof of the
    # disk set, so that the executor removes the disks that the job made. None, or more than one, proves nothing and removes nothing on a guess. Whatever fails
    # here is recorded and never stops the cleanup: without a proof the disks stay for the TTL.
    param([Parameter(Mandatory)][pscustomobject]$Option, [Parameter(Mandatory)][pscustomobject]$Plan, [Parameter(Mandatory)][hashtable]$Run)

    $diskSet = Get-VmRef -Kind 'restored-disk-set' -ResourceId $Plan.GroupId
    if ($null -eq $diskSet -or $null -eq $Run.RequestedAt) { return }
    $recorded = Get-VmMember -InputObject $diskSet -Name 'jobId'
    if ($recorded -is [string] -and $recorded.Length -gt 0) { return }
    try {
        $cleanup = Get-ScanCleanupContext -Context $script:Context -BudgetSeconds $script:ResolveBudgetSeconds
        $found = Find-VmRestoreJob -Option $Option -RequestedAt $Run.RequestedAt -Context $cleanup
        $Run.JobResolved = $true
        if ($null -eq $found.JobId) {
            Add-VmJobUnknownFinding -Run $Run -Count $found.Count
            return
        }
        [void](Set-RestoreCleanupProof -Context $script:Context -Kind 'restored-disk-set' -ResourceId $Plan.GroupId -Proof @{ jobId = $found.JobId })
        $Run.JobId = $found.JobId
        $Run.JobTerminal = Test-VmJobOver -Status $found.Status
        Save-VmLease -Plan $Plan -State 'accepted' -RequestedAt $Run.RequestedAt -Option $Option -JobId $found.JobId
    }
    catch { $Run.ResolveFailure = $_.Exception.GetType().Name }
}

function Test-VmNothingLeft {
    # Whether the cleanup of a call left nothing that the call recorded: no removal failed, and every ref that was skipped was not there.
    param([AllowNull()][object]$Cleanup)

    if ($null -eq $Cleanup) { return $true }
    if (@($Cleanup.failed).Count -gt 0) { return $false }
    foreach ($entry in @($Cleanup.skipped)) { if ([string]$entry.reason -cnotmatch $script:NotThereReason) { return $false } }
    $true
}

function Get-VmRunningBackup {
    # Whether a backup job of this VM runs in the vault right now (edge case 6): one read of the first page of the in-progress backup jobs. It never blocks the restore.
    param([Parameter(Mandatory)][pscustomobject]$Option)

    $vmName = ($Option.SourceVmId.Split('/'))[-1]
    try { $answer = Invoke-AzureBackupRest -Context $script:Context -Method 'GET' -Path ($Option.VaultId + '/backupJobs') -UriParameter @{ '$filter' = "operation eq 'Backup' and status eq 'InProgress'" } }
    catch {
        if ($_.Exception -is [ScanAzRestFailed]) { return $false }
        throw
    }
    foreach ($job in (Get-VmList -InputObject $answer -Name @('value'))) {
        $entity = Get-VmPath -InputObject $job -Name @('properties', 'entityFriendlyName')
        $operation = Get-VmPath -InputObject $job -Name @('properties', 'operation')
        $status = Get-VmPath -InputObject $job -Name @('properties', 'status')
        $isRunningBackup = $operation -is [string] -and $status -is [string] -and [string]::Equals($operation, 'Backup', [System.StringComparison]::Ordinal) -and [string]::Equals($status, 'InProgress', [System.StringComparison]::Ordinal)
        if ($isRunningBackup -and $entity -is [string] -and [string]::Equals($entity, $vmName, [System.StringComparison]::OrdinalIgnoreCase)) { return $true }
    }
    $false
}

function Get-VmDiskPlan {
    # The restored disks, read one by one: the OS disk is the one with an osType and the others are data disks. A data disk takes the LUN that the restore configuration of
    # the point gives its original disk (documented as includedDiskList[].lun and .name, not observed: the original name is contained in the restored name, the
    # longest name first), and every data disk takes the place of its name in the ascending ordinal order when the point does not name them all.
    # Returns {Os, Data[], LunAssumed}, or $null when there is no single OS disk.
    param([Parameter(Mandatory)][object[]]$Disk, [AllowNull()][object]$Raw)

    $os = $null
    $data = [System.Collections.Generic.List[object]]::new()
    foreach ($item in $Disk) {
        $read = Invoke-TwinResourceRest -Context $script:Context -Method 'GET' -Path ([string]$item.id)
        $osType = Get-VmPath -InputObject $read -Name @('properties', 'osType')
        $entry = [pscustomobject]@{ Id = [string]$item.id; Name = [string]$item.name; OsType = $(if ($osType -is [string]) { $osType } else { $null }); Lun = -1 }
        if ($null -eq $entry.OsType) { $data.Add($entry) }
        elseif ($null -eq $os) { $os = $entry }
        else { return $null }
    }
    if ($null -eq $os) { return $null }
    $data.Sort([System.Comparison[object]]{ param($left, $right) [string]::CompareOrdinal($left.Name, $right.Name) })
    $configured = [System.Collections.Generic.List[object]]::new()
    foreach ($item in (Get-VmList -InputObject $Raw -Name @('properties', 'recoveryPointDiskConfiguration', 'includedDiskList'))) {
        $name = Get-VmMember -InputObject $item -Name 'name'
        $lun = Get-VmMember -InputObject $item -Name 'lun'
        if ($name -is [string] -and $name.Length -gt 0 -and ($lun -is [int] -or $lun -is [long]) -and $lun -ge 0 -and $lun -le 63) { $configured.Add([pscustomobject]@{ Name = $name; Lun = [int]$lun }) }
    }
    $configured.Sort([System.Comparison[object]]{ param($left, $right) $right.Name.Length.CompareTo($left.Name.Length) })
    $used = [System.Collections.Generic.HashSet[int]]::new()
    $matched = 0
    foreach ($entry in $data) {
        foreach ($item in $configured) {
            if ($entry.Name.IndexOf($item.Name, [System.StringComparison]::OrdinalIgnoreCase) -ge 0 -and $used.Add($item.Lun)) {
                $entry.Lun = $item.Lun
                $matched++
                break
            }
        }
    }
    $assumed = $matched -ne $data.Count
    if ($assumed) {
        $next = 0
        foreach ($entry in $data) {
            $entry.Lun = $next
            $next++
        }
    }
    [pscustomobject]@{ Os = $os; Data = $data.ToArray(); LunAssumed = ($assumed -and $data.Count -gt 0) }
}

function Get-VmSwapDisk {
    # The restored disks as the warm-shell swap takes them: the OS disk by id, and every data disk by id and the LUN that the disk plan gave it (the LUN of the restore configuration of the
    # point, or the place of its name when the point names none), so that the swap attaches the data disks where the attach path would. Without a LUN the module numbers the disks by the
    # ordinal order of their names, which puts datadisk_10 before datadisk_2. The OS disk comes first and the data disks follow in the order of the plan.
    param([Parameter(Mandatory)][pscustomobject]$DiskPlan)

    $list = [System.Collections.Generic.List[object]]::new()
    $list.Add([pscustomobject]@{ id = [string]$DiskPlan.Os.Id })
    foreach ($entry in @($DiskPlan.Data)) { $list.Add([pscustomobject]@{ id = [string]$entry.Id; lun = [int]$entry.Lun }) }
    $list.ToArray()
}

function Invoke-VmWarmShell {
    # The warm shell, after the restore and before the NIC and the VM are made: Find-WarmShell takes the restored OS disk, and a compatible shell gets Invoke-WarmShellSwap
    # instead of the NIC and the VM. Returns $true when the call is over here (the swap completed: DataReadyAt is the swap's and the shell is the VM of the result; or a failure was set:
    # require with no compatible shell, or a swap that failed, which put the original disks back) and $false when the attach path goes on (the mode off, or prefer with no shell).
    param([Parameter(Mandatory)][pscustomobject]$Option, [Parameter(Mandatory)][hashtable]$Run, [Parameter(Mandatory)][object[]]$Disk, [Parameter(Mandatory)][string]$OsDiskId)

    if ([string]::Equals($Option.WarmMode, 'off', [System.StringComparison]::Ordinal)) { return $false }
    $argument = @{ Context = $script:Context; RestoredDisk = $OsDiskId; Mode = $Option.WarmMode }
    if ($null -ne $Option.WarmVmId) { $argument['VmId'] = $Option.WarmVmId }
    $found = Find-WarmShell @argument
    foreach ($finding in @($found.Findings)) { $Run.Findings.Add($finding) }
    if ([string]::Equals([string]$found.State, 'unavailable', [System.StringComparison]::Ordinal)) {
        Set-VmFailure -Run $Run -Reason 'shell-incompatible' -Detail ([string]$found.Detail)
        return $true
    }
    if (-not [string]::Equals([string]$found.State, 'found', [System.StringComparison]::Ordinal)) { return $false }
    $swap = Invoke-WarmShellSwap -Context $script:Context -Shell $found.Shell -RestoredDisk @($Disk) -StopBeforeSwap $Option.WarmStop
    foreach ($finding in @($swap.Findings)) { $Run.Findings.Add($finding) }
    foreach ($measurement in @($swap.Measurements)) { $Run.Measurement.Add($measurement) }
    if (-not [string]::Equals([string]$swap.State, 'completed', [System.StringComparison]::Ordinal)) {
        Set-VmFailure -Run $Run -Reason ([string]$swap.Reason) -Detail ([string]$swap.Detail)
        return $true
    }
    $Run.DataReadyAt = $swap.DataReadyAt
    $Run.Shell = $found.Shell
    $Run.Complete = $true
    $true
}

function Invoke-VmRestoreBody {
    # The restore itself, inside the role scope. It fills $Run and returns nothing: the result is built from $Run afterwards, whatever ended the call.
    param(
        [Parameter(Mandatory)][pscustomobject]$Option,
        [Parameter(Mandatory)][pscustomobject]$Pre,
        [Parameter(Mandatory)][pscustomobject]$Plan,
        [Parameter(Mandatory)][hashtable]$Run
    )

    $backupService = [string]::Equals($Option.VmCreation, 'backup-service', [System.StringComparison]::Ordinal)
    $point = $Pre.Point
    $ttl = $script:Context.Extension.TtlMinutes
    $mode = [string]$Run.Decision.Mode
    try {
        $runTag = Get-ForgeRunTag -RunId $script:Context.RunId -TtlMinutes $ttl
        # What exists already is the earlier call's: it is handed over and never removed by a call that fails. The reads come before the refs are recorded.
        if (Test-VmResource -Id $Plan.VmId) { [void]$Run.Adopted.Add($Plan.VmId) }
        if (-not $backupService -and (Test-VmResource -Id $Plan.NicId)) { [void]$Run.Adopted.Add($Plan.NicId) }
        [void](Use-VmRef -Kind 'vm' -ResourceId $Plan.VmId)
        if (-not $backupService) { [void](Use-VmRef -Kind 'network-interface' -ResourceId $Plan.NicId) }

        $existing = Get-VmRef -Kind 'restored-disk-set' -ResourceId $Plan.GroupId
        if ($mode -ceq 'adopt') {
            # the restore is complete (the lease and the machine say so): nothing is sent or written, and what the first call made is read and handed over
            $lease = $Run.Decision.Lease
            $Run.RequestedAt = $lease.RequestedAt
            [void]$Run.Adopted.Add($Plan.GroupId)
            if ($null -eq $existing) {
                $adoptedProof = @{ requestedAt = (Format-VmInstant -Value $lease.RequestedAt); vaultId = $Option.VaultId }
                if ($null -ne $lease.JobId) { $adoptedProof['jobId'] = $lease.JobId }
                [void](Add-RestoreCleanupRef -Context $script:Context -Kind 'restored-disk-set' -ResourceId $Plan.GroupId -Proof $adoptedProof)
            }
            Complete-VmAdoptedRestore -Option $Option -Run $Run
            return
        }
        $jobId = $null
        $resume = $false
        if ($null -ne $existing) {
            $recordedJob = Get-VmMember -InputObject $existing -Name 'jobId'
            $recordedAt = Get-VmMember -InputObject $existing -Name 'requestedAt'
            $parsed = [datetime]::MinValue
            if ($recordedJob -is [string] -and $recordedJob.Length -gt 0 -and $recordedAt -is [string] -and [datetime]::TryParseExact($recordedAt, 'o', [System.Globalization.CultureInfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::RoundtripKind, [ref]$parsed)) {
                $jobId = $recordedJob
                $Run.RequestedAt = $parsed.ToUniversalTime()
                $resume = $true
            }
        }
        if (-not $resume -and $mode -cne 'first') {
            # an earlier call of this run sent the request (the lease): the disk set is its, so it is recorded here and never removed by this call
            $lease = $Run.Decision.Lease
            $Run.RequestedAt = $lease.RequestedAt
            [void]$Run.Adopted.Add($Plan.GroupId)
            $leaseProof = @{ requestedAt = (Format-VmInstant -Value $lease.RequestedAt); vaultId = $Option.VaultId }
            if ($null -ne $lease.JobId) { $leaseProof['jobId'] = $lease.JobId }
            if ($null -eq $existing) { [void](Add-RestoreCleanupRef -Context $script:Context -Kind 'restored-disk-set' -ResourceId $Plan.GroupId -Proof $leaseProof) }
            else { [void](Set-RestoreCleanupProof -Context $script:Context -Kind 'restored-disk-set' -ResourceId $Plan.GroupId -Proof $leaseProof) }
            if ($mode -ceq 'resume') { $jobId = [string]$lease.JobId }
            else {
                $found = Find-VmRestoreJob -Option $Option -RequestedAt $lease.RequestedAt
                if ($null -eq $found.JobId) {
                    Add-VmJobUnknownFinding -Run $Run -Count $found.Count
                    Set-VmFailure -Run $Run -Reason 'engine-error' -Detail 'A restore request of this run was sent earlier and its job could not be identified, so no request was sent again.'
                    return
                }
                $jobId = $found.JobId
                [void](Set-RestoreCleanupProof -Context $script:Context -Kind 'restored-disk-set' -ResourceId $Plan.GroupId -Proof @{ jobId = $jobId })
                Save-VmLease -Plan $Plan -State 'accepted' -RequestedAt $lease.RequestedAt -Option $Option -JobId $jobId
            }
            $resume = $true
        }
        elseif ($resume) { [void]$Run.Adopted.Add($Plan.GroupId) }

        if (-not $resume) {
            if ($Option.SharedScope) {
                # a VM of a batch finds the staging account that the batch made, tagged with the run, and never makes, records or removes one
                if (-not (Test-VmSharedStaging -StagingId $Plan.StagingId)) {
                    Set-VmFailure -Run $Run -Reason 'staging-storage' -Detail 'The staging storage account of the batch is not there or does not carry the tag of the run.'
                    return
                }
            }
            else {
                [void](Use-VmRef -Kind 'storage-account' -ResourceId $Plan.StagingId)
                $staging = New-VmStaging -Option $Option -StagingId $Plan.StagingId -Deadline $Run.Deadline
                if ($staging.State -cne 'Succeeded') {
                    Set-VmFailure -Run $Run -Reason $(if ($staging.State -ceq 'TimedOut') { 'timeout' } else { 'staging-storage' }) -Detail 'The staging storage account did not become ready.'
                    return
                }
            }
            if (Get-VmRunningBackup -Option $Option) {
                Add-VmFinding -Run $Run -Id 'backup-job-running' -Title ('A backup job of the source VM was running when the restore was requested; the restore used the recovery point ' + ($Pre.PointId.Split('/'))[-1] + '.') -ResourceRef $Option.SourceVmId
            }
            $requestedAt = [datetime]::UtcNow
            $Run.RequestedAt = $requestedAt
            $proofAt = Format-VmInstant -Value $requestedAt
            $diskSet = Get-VmRef -Kind 'restored-disk-set' -ResourceId $Plan.GroupId
            if ($null -eq $diskSet) { [void](Add-RestoreCleanupRef -Context $script:Context -Kind 'restored-disk-set' -ResourceId $Plan.GroupId -Proof @{ requestedAt = $proofAt; vaultId = $Option.VaultId }) }
            else { [void](Set-RestoreCleanupProof -Context $script:Context -Kind 'restored-disk-set' -ResourceId $Plan.GroupId -Proof @{ requestedAt = $proofAt; vaultId = $Option.VaultId }) }

            $body = New-VmRestoreBody -Option $Option -Pre $Pre -Plan $Plan -BackupService $backupService
            # The lease is written just before the request, so that a call that is repeated for this run finds it. A refusal that proves the service did not
            # take the request frees the lease for a new one; any other failure leaves it requested, and the next call looks for the job.
            Save-VmLease -Plan $Plan -State 'requested' -RequestedAt $requestedAt -Option $Option
            $Run.LeaseOwned = $true
            $Run.Requested = $true
            try { $answer = Invoke-AzureBackupRest -Context $script:Context -Method 'POST' -Path ($Pre.PointId + '/restore') -Body $body }
            catch {
                $failure = $_
                if (Test-RestoreRequestRefused -ErrorRecord $failure) {
                    $Run.Requested = $false
                    # a lease that cannot be written never replaces the refusal: it stays requested, and the next call looks for the job
                    try { Save-VmLease -Plan $Plan -State 'abandoned' -RequestedAt $requestedAt -Option $Option }
                    catch { $Run.LeaseFailure = $_.Exception.GetType().Name }
                }
                throw $failure
            }
            $jobId = Get-VmMember -InputObject $answer -Name 'jobId'
            if ($jobId -isnot [string] -or $jobId.Length -eq 0) { $jobId = Get-VmPath -InputObject $answer -Name @('properties', 'jobId') }
            if ($jobId -isnot [string] -or $jobId.Length -eq 0) {
                $found = Find-VmRestoreJob -Option $Option -RequestedAt $requestedAt
                $Run.JobResolved = $true
                $jobId = $found.JobId
                if ($null -eq $jobId) {
                    Add-VmJobUnknownFinding -Run $Run -Count $found.Count
                    Set-VmFailure -Run $Run -Reason 'engine-error' -Detail 'The restore job could not be identified.'
                    return
                }
            }
            $Run.JobResolved = $true
            [void](Set-RestoreCleanupProof -Context $script:Context -Kind 'restored-disk-set' -ResourceId $Plan.GroupId -Proof @{ jobId = $jobId })
            Save-VmLease -Plan $Plan -State 'accepted' -RequestedAt $requestedAt -Option $Option -JobId $jobId
        }
        $Run.JobId = $jobId

        $minutes = [math]::Max([double]0.0, [double](($Run.Deadline - [datetime]::UtcNow).TotalMinutes))
        $job = Wait-AzureBackupJob -Context $script:Context -VaultId $Option.VaultId -JobId $jobId -TimeoutMinutes $minutes -WaitOutThrottle
        $Run.JobStartedAt = $job.startTime
        $Run.JobCompletedAt = $job.endTime
        if ($job.timedOut) {
            Set-VmFailure -Run $Run -Reason 'timeout' -Detail 'The restore job was still running at the deadline and was not cancelled.'
            return
        }
        $Run.JobTerminal = Test-VmJobOver -Status $job.status
        if ([string]::Equals([string]$job.status, 'Failed', [System.StringComparison]::Ordinal) -or [string]::Equals([string]$job.status, 'Cancelled', [System.StringComparison]::Ordinal)) {
            $code = $(if ([string]::IsNullOrEmpty([string]$job.errorCode)) { '' } else { " with the error code $($job.errorCode)" })
            Set-VmFailure -Run $Run -Reason 'engine-error' -Detail "The restore job ended $($job.status)$code."
            return
        }
        if ([string]::Equals([string]$job.status, 'CompletedWithWarnings', [System.StringComparison]::Ordinal)) {
            Add-VmFinding -Run $Run -Id 'completed-with-warnings' -Title 'The restore job completed with warnings.' -ResourceRef $Plan.GroupId
        }

        $disk = @(Get-VmRestoredDisk -Option $Option -JobId $jobId -RequestedAt $Run.RequestedAt)
        if ($disk.Count -eq 0) {
            Set-VmFailure -Run $Run -Reason 'engine-error' -Detail 'The restore job produced no disk in the twin group.'
            return
        }
        foreach ($item in $disk) { [void](Invoke-TwinResourceRest -Context $script:Context -Method 'PATCH' -Path ([string]$item.id) -Body @{ tags = $runTag }) }
        $Run.Disk = $disk

        if ($backupService) {
            $vm = Wait-VmResource -Id $Plan.VmId -Deadline $Run.Deadline
            if ($vm.State -cne 'Succeeded') {
                Set-VmFailure -Run $Run -Reason $(if ($vm.State -ceq 'TimedOut') { 'timeout' } else { 'engine-error' }) -Detail 'The virtual machine of the Backup service did not become ready.'
                return
            }
            [void](Invoke-TwinResourceRest -Context $script:Context -Method 'PATCH' -Path $Plan.VmId -Body @{ tags = $runTag })
            foreach ($nic in (Get-VmList -InputObject $vm.Resource -Name @('properties', 'networkProfile', 'networkInterfaces'))) {
                $nicId = Get-VmMember -InputObject $nic -Name 'id'
                if ($nicId -is [string]) { [void](Invoke-TwinResourceRest -Context $script:Context -Method 'PATCH' -Path $nicId -Body @{ tags = $runTag }) }
            }
            $Run.DataReadyAt = $vm.At
            $Run.Complete = $true
            Save-VmLease -Plan $Plan -State 'completed' -RequestedAt $Run.RequestedAt -Option $Option
            return
        }

        $diskPlan = Get-VmDiskPlan -Disk $disk -Raw $Pre.Raw
        if ($null -eq $diskPlan) {
            Set-VmFailure -Run $Run -Reason 'engine-error' -Detail 'The restore produced no single OS disk.'
            return
        }
        if ($diskPlan.LunAssumed) { Add-VmFinding -Run $Run -Id 'disk-lun-order-assumed' -Title 'The restore configuration did not name the LUN of every data disk, so the data disks were attached in the order of their names.' -ResourceRef $Plan.VmId }
        if (Invoke-VmWarmShell -Option $Option -Run $Run -Disk @(Get-VmSwapDisk -DiskPlan $diskPlan) -OsDiskId ([string]$diskPlan.Os.Id)) { return }
        $nicBody = [ordered]@{
            location   = [string]$script:Context.Twin.Region
            tags       = $runTag
            properties = [ordered]@{ ipConfigurations = @([ordered]@{ name = 'ipconfig1'; properties = [ordered]@{ subnet = [ordered]@{ id = [string]$Pre.Subnet.Id }; privateIPAllocationMethod = 'Dynamic' } }) }
        }
        [void](Invoke-TwinResourceRest -Context $script:Context -Method 'PUT' -Path $Plan.NicId -Body $nicBody)
        $nicState = Wait-VmResource -Id $Plan.NicId -Deadline $Run.Deadline
        if ($nicState.State -cne 'Succeeded') {
            Set-VmFailure -Run $Run -Reason $(if ($nicState.State -ceq 'TimedOut') { 'timeout' } else { 'engine-error' }) -Detail 'The network interface did not become ready.'
            return
        }
        $dataDisk = @($diskPlan.Data | ForEach-Object { [ordered]@{ lun = [int]$_.Lun; name = $_.Name; createOption = 'Attach'; caching = 'None'; managedDisk = [ordered]@{ id = $_.Id } } })
        $storageProfile = [ordered]@{
            osDisk    = [ordered]@{ osType = $diskPlan.Os.OsType; name = $diskPlan.Os.Name; createOption = 'Attach'; caching = 'ReadWrite'; managedDisk = [ordered]@{ id = $diskPlan.Os.Id } }
            dataDisks = $dataDisk
        }
        $vmBody = [ordered]@{
            location   = [string]$script:Context.Twin.Region
            tags       = $runTag
            properties = [ordered]@{
                hardwareProfile = [ordered]@{ vmSize = [string]$point.vmSize }
                storageProfile  = $storageProfile
                networkProfile  = [ordered]@{ networkInterfaces = @([ordered]@{ id = $Plan.NicId; properties = [ordered]@{ primary = $true } }) }
            }
        }
        if (@($point.zones).Count -eq 1) { $vmBody['zones'] = @([string]@($point.zones)[0]) }
        [void](Invoke-TwinResourceRest -Context $script:Context -Method 'PUT' -Path $Plan.VmId -Body $vmBody)
        $vm = Wait-VmResource -Id $Plan.VmId -Deadline $Run.Deadline
        if ($vm.State -cne 'Succeeded') {
            Set-VmFailure -Run $Run -Reason $(if ($vm.State -ceq 'TimedOut') { 'timeout' } else { 'engine-error' }) -Detail 'The virtual machine did not become ready.'
            return
        }
        $Run.DataReadyAt = $vm.At
        $Run.Complete = $true
        Save-VmLease -Plan $Plan -State 'completed' -RequestedAt $Run.RequestedAt -Option $Option
    }
    finally {
        # A call that was interrupted after the request and before it knew the job names the job as it did, with a fresh deadline, so that the executor can remove what the job made.
        if (-not $Run.Complete -and $Run.Requested -and -not $Run.JobResolved) { Resolve-VmMissingJob -Option $Option -Plan $Plan -Run $Run }
        # A call removes what it created and nothing that was there when it began: the refs that it adopted are handed over and never removed by a call that fails.
        $held = @(Get-VmRefList -Plan $Plan -BackupService $backupService -SharedScope $Option.SharedScope)
        $own = @($held | Where-Object { -not $Run.Adopted.Contains([string]$_.resourceId) })
        $remove = @($(if ($Run.Complete) { $own | Where-Object { [string]::Equals([string]$_.kind, 'storage-account', [System.StringComparison]::Ordinal) } } else { $own }))
        if ($remove.Count -gt 0) { $Run.Cleanup = Invoke-RestoreCleanup -CleanupRefs $remove -Context $script:Context }
        # The lease of a call that began it and did not complete: when its job is over and the cleanup left nothing, nothing of the request is left and a retry may send it again. A job that is
        # still running, one that was never named and a cleanup that left something keep the lease, so that the next call finds the job and never sends the request twice.
        if (-not $Run.Complete -and $Run.LeaseOwned -and $Run.JobTerminal -and (Test-VmNothingLeft -Cleanup $Run.Cleanup)) {
            try { Save-VmLease -Plan $Plan -State 'abandoned' -RequestedAt $Run.RequestedAt -Option $Option }
            catch { $Run.LeaseFailure = $_.Exception.GetType().Name }
        }
    }
}

function Get-VmRestoredDisk {
    # The disks that the restore job made, read after the request was sent: a throttle of the read of the job is waited out in place.
    param([Parameter(Mandatory)][pscustomobject]$Option, [Parameter(Mandatory)][AllowEmptyString()][string]$JobId, [Parameter(Mandatory)][datetime]$RequestedAt)

    $context = $script:Context
    $vaultId = $Option.VaultId
    $requested = $RequestedAt
    $job = $JobId
    if ([string]::IsNullOrEmpty($JobId)) { return (Invoke-AcceptedRestoreRead -Context $context -ScriptBlock { Get-AzureBackupRestoredDisk -Context $context -RequestedAt $requested }) }
    Invoke-AcceptedRestoreRead -Context $context -ScriptBlock { Get-AzureBackupRestoredDisk -Context $context -VaultId $vaultId -JobId $job -RequestedAt $requested }
}

function Complete-VmAdoptedRestore {
    # A call whose lease says that the restore is complete and whose machine is there: nothing is sent and nothing is written. The job is read for its times and the disks that it made for the
    # result, and the refs that the context holds are the ones that the first call handed over. What the call cannot know stays null: the
    # moment the data was ready.
    param([Parameter(Mandatory)][pscustomobject]$Option, [Parameter(Mandatory)][hashtable]$Run)

    $lease = $Run.Decision.Lease
    $Run.JobId = $lease.JobId
    if ($null -ne $lease.JobId) {
        $context = $script:Context
        $vaultId = $Option.VaultId
        $leaseJob = [string]$lease.JobId
        $read = @(Invoke-AcceptedRestoreRead -Context $context -ScriptBlock { Get-AzureBackupJob -Context $context -VaultId $vaultId -JobId $leaseJob })
        if ($read.Count -gt 0) {
            $Run.JobStartedAt = $read[0].startTime
            $Run.JobCompletedAt = $read[0].endTime
        }
    }
    $disk = @(Get-VmRestoredDisk -Option $Option -JobId ([string]$lease.JobId) -RequestedAt $lease.RequestedAt)
    if ($disk.Count -eq 0) {
        Set-VmFailure -Run $Run -Reason 'engine-error' -Detail 'The restore job produced no disk in the twin group.'
        return
    }
    $Run.Disk = $disk
    $Run.Complete = $true
}

function New-VmRestoreBody {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
    param([Parameter(Mandatory)][pscustomobject]$Option, [Parameter(Mandatory)][pscustomobject]$Pre, [Parameter(Mandatory)][pscustomobject]$Plan, [Parameter(Mandatory)][bool]$BackupService)

    $point = $Pre.Point
    $properties = [ordered]@{
        objectType                  = 'IaasVMRestoreRequest'
        recoveryPointId             = ($Pre.PointId.Split('/'))[-1]
        recoveryType                = $(if ($BackupService) { 'AlternateLocation' } else { 'RestoreDisks' })
        sourceResourceId            = $Option.SourceVmId
        storageAccountId            = $Plan.StagingId
        targetResourceGroupId       = $Plan.GroupId
        region                      = [string]$script:Context.Twin.Region
        createNewCloudService       = $false
        originalStorageAccountOption = $false
        restoreWithManagedDisks     = $true
        encryptionDetails           = [ordered]@{ encryptionEnabled = $false }
    }
    if ($BackupService) {
        $properties['targetVirtualMachineId'] = $Plan.VmId
        $properties['virtualNetworkId'] = [string]$script:Context.Twin.VnetId
        $properties['subnetId'] = [string]$Pre.Subnet.Id
    }
    if (-not [string]::IsNullOrEmpty($Option.DiskEncryptionSetId)) { $properties['diskEncryptionSetId'] = $Option.DiskEncryptionSetId }
    if (@($point.zones).Count -gt 0) { $properties['zones'] = [string[]]@($point.zones) }
    if ($Pre.Identity.Use) {
        $properties['identityInfo'] = [ordered]@{ isSystemAssignedIdentity = $true }
        $properties['identityBasedRestoreDetails'] = [ordered]@{ targetStorageAccountId = $Plan.StagingId }
    }
    [ordered]@{ properties = $properties }
}

function New-VmResult {
    # The restore-provider-result result from what the call did: the point and the timings (null when a check was unavailable), the refs, the failure and the findings.
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
    param([Parameter(Mandatory)][hashtable]$Run, [Parameter(Mandatory)][pscustomobject]$Option, [AllowNull()][object]$Pre, [AllowNull()][pscustomobject]$Plan, [Parameter(Mandatory)][object[]]$Check)

    $unavailable = @($Check | Where-Object { $_.state -ceq 'unavailable' }).Count -gt 0
    $recoveryPoint = $null
    if (-not $unavailable -and $null -ne $Pre -and $null -ne $Pre.Point) {
        $source = $Pre.Point.recoveryPoint
        $selected = [ordered]@{ id = [string]$source.id; createdAt = [string]$source.createdAt; tier = [string]$source.tier }
        if ($null -ne $source.PSObject.Properties['tierNative']) { $selected['tierNative'] = [string]$source.tierNative }
        $selected['consistency'] = [string]$source.consistency
        $selected['source'] = $script:RecoverySource
        $recoveryPoint = [pscustomobject]$selected
    }
    $time = { param($Value) if ($null -eq $Value) { $null } else { Format-VmInstant -Value $Value } }
    $restored = [System.Collections.Generic.List[object]]::new()
    if ($Run.Complete -and $null -ne $recoveryPoint -and $null -ne $Plan) {
        $restored.Add([pscustomobject][ordered]@{ kind = 'vm'; shape = 'vm-disk'; resourceId = $(if ($null -ne $Run.Shell) { [string]$Run.Shell.Id } else { $Plan.VmId }); restorePointId = $recoveryPoint.id; sourceVaultId = $Option.VaultId })
        foreach ($disk in @($Run.Disk)) { $restored.Add([pscustomobject][ordered]@{ kind = 'disk'; shape = 'vm-disk'; resourceId = [string]$disk.id; restorePointId = $recoveryPoint.id; sourceVaultId = $Option.VaultId }) }
    }
    $failedKey = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
    if ($null -ne $Run.Cleanup) {
        foreach ($entry in @($Run.Cleanup.failed)) {
            [void]$failedKey.Add(('{0}|{1}' -f $entry.kind, ([string]$entry.resourceId).ToUpperInvariant()))
            $title = "The cleanup of the $($entry.kind) failed ($($entry.reason)), so its ref stays for the end of the drill."
            Add-VmFinding -Run $Run -Id 'cleanup-failed' -Title $title -ResourceRef ([string]$entry.resourceId)
        }
    }
    $handedOver = [System.Collections.Generic.List[object]]::new()
    if ($null -ne $Plan) {
        $backupService = [string]::Equals($Option.VmCreation, 'backup-service', [System.StringComparison]::Ordinal)
        foreach ($ref in @(Get-VmRefList -Plan $Plan -BackupService $backupService -SharedScope $Option.SharedScope)) {
            $isStaging = [string]::Equals([string]$ref.kind, 'storage-account', [System.StringComparison]::Ordinal)
            # the VM and the NIC of a warm-shell restore were planned and recorded but never made: the shell is the VM, and it is never a cleanup ref
            if ($null -ne $Run.Shell -and ([string]::Equals([string]$ref.kind, 'vm', [System.StringComparison]::Ordinal) -or [string]::Equals([string]$ref.kind, 'network-interface', [System.StringComparison]::Ordinal))) { continue }
            $failedToRemove = $failedKey.Contains(('{0}|{1}' -f $ref.kind, ([string]$ref.resourceId).ToUpperInvariant()))
            # what the call adopted (it was there when the call began) is handed over whatever the end, as it is never removed by a call that fails
            $wasAdopted = $Run.ContainsKey('Adopted') -and $Run['Adopted'].Contains([string]$ref.resourceId)
            if ($failedToRemove -or $wasAdopted -or ($Run.Complete -and -not $isStaging)) { $handedOver.Add($ref) }
        }
    }
    $result = [ordered]@{
        provider       = [pscustomobject][ordered]@{ id = $script:ProviderId; version = $script:ProviderVersion; kind = $script:ProviderKind }
        recoveryPoint  = $recoveryPoint
        requestedAt    = $(if ($unavailable) { $null } else { & $time $Run.RequestedAt })
        jobStartedAt   = $(if ($unavailable) { $null } else { & $time $Run.JobStartedAt })
        jobCompletedAt = $(if ($unavailable) { $null } else { & $time $Run.JobCompletedAt })
        dataReadyAt    = $(if ($unavailable) { $null } else { & $time $Run.DataReadyAt })
        restoredRefs   = $restored.ToArray()
        cleanupRefs    = $handedOver.ToArray()
    }
    if ($null -ne $Run.Failure) { $result['failure'] = $Run.Failure }
    if ($Run.Findings.Count -gt 0) { $result['findings'] = $Run.Findings.ToArray() }
    if ($Run.Measurement.Count -gt 0) { $result['measurements'] = $Run.Measurement.ToArray() }
    $result['preflight'] = [pscustomobject]@{ checks = @($Check) }
    $result['cost'] = [pscustomobject]@{}
    [pscustomobject]$result
}

function Get-VmBatchItemOption {
    # The options of one VM of a batch, made from the options of the batch that were checked: the id and the index (its place in sourceVmIds) of the VM, and the private signal that the
    # staging account and the role belong to the batch. Nothing here reads the table of the caller.
    param([Parameter(Mandatory)][pscustomobject]$Option, [Parameter(Mandatory)][string]$VmId, [Parameter(Mandatory)][int]$Index)

    $item = @{
        sourceVmId = $VmId; vaultId = $Option.VaultId; vmCreation = $Option.VmCreation; stagingProfile = $Option.StagingProfile; restoreIdentity = $Option.RestoreIdentity
        timeoutMinutes = $Option.TimeoutMinutes; propagationBudgetSeconds = $Option.PropagationBudgetSeconds; index = $Index; sharedScope = $true
    }
    if (-not [string]::IsNullOrEmpty($Option.DiskEncryptionSetId)) { $item['diskEncryptionSetId'] = $Option.DiskEncryptionSetId }
    if (-not [string]::IsNullOrEmpty($Option.SubnetId)) { $item['subnetId'] = $Option.SubnetId }
    $choice = @{}
    if ($null -ne $Option.Selection) { $choice['selection'] = $Option.Selection }
    if ($null -ne $Option.TierPreference) { $choice['tierPreference'] = $Option.TierPreference }
    if ($null -ne $Option.At) { $choice['at'] = $Option.At }
    if ($choice.Count -gt 0) { $item['recoveryPoint'] = $choice }
    $item
}

function Get-VmBatchPreflight {
    # The pre-flight of every VM of the batch, one after the other, merged: a check is unavailable if it is unavailable for any VM, with the reason of the first. Reads only.
    # Returns {Checks, Pre}: the merged checks in the order of their first appearance, and the pre-flight of each VM.
    param([Parameter(Mandatory)][pscustomobject]$Option)

    $merged = [ordered]@{}
    $pre = [System.Collections.Generic.List[object]]::new()
    for ($position = 0; $position -lt $Option.SourceVmIds.Count; $position++) {
        $itemOption = Get-VmOption -Options (Get-VmBatchItemOption -Option $Option -VmId $Option.SourceVmIds[$position] -Index $position)
        $one = Get-VmPreflight -Option $itemOption
        $pre.Add($one)
        foreach ($check in $one.Checks) {
            if (-not $merged.Contains($check.id)) { $merged[$check.id] = $check }
            elseif ($merged[$check.id].state -ceq 'pass' -and $check.state -ceq 'unavailable') { $merged[$check.id] = $check }
        }
    }
    [pscustomobject]@{ Checks = @($merged.Values); Pre = $pre.ToArray() }
}

function Test-VmBatchItemOk {
    # Whether an item of the waves restored its VM: its block returned (the waves record an item that did not as failed), and the result that it kept has no failure and a recovery point
    # (a pre-flight that was unavailable has none).
    param([Parameter(Mandatory)][object]$Row)

    if ([string]$Row.State -cne 'completed') { return $false }
    $result = $Row.Item.Result
    if ($result -isnot [pscustomobject] -or $null -ne $result.PSObject.Properties['failure'] -or $null -eq $result.PSObject.Properties['recoveryPoint'] -or $null -eq $result.recoveryPoint) { return $false }
    @($result.preflight.checks | Where-Object { $_.state -ceq 'unavailable' }).Count -eq 0
}

function Get-VmBatchItemReason {
    # The reason that an item did not restore its VM: the failure of its result, else the check that was unavailable, else the reason of the waves, else engine-error.
    param([Parameter(Mandatory)][object]$Row)

    $result = $Row.Item.Result
    if ($result -is [pscustomobject]) {
        if ($null -ne $result.PSObject.Properties['failure']) { return [string]$result.failure.reason }
        $check = @($result.preflight.checks | Where-Object { $_.state -ceq 'unavailable' })
        if ($check.Count -gt 0) { return [string]$check[0].reason }
    }
    if (-not [string]::IsNullOrEmpty([string]$Row.Reason)) { return [string]$Row.Reason }
    'engine-error'
}

function New-VmBatchResult {
    # The restore-provider-result result of a batch: the point of the oldest VM that completed, the start of the batch, the earliest job start and the latest job end and data-ready time of the
    # VMs that completed, the refs of every item in the order of the items, one finding for each item that did not complete (its place and its reason, never its id) and one that names the
    # report of the waves. It is a failure only when no item completed. A batch that was refused or stopped before its waves has a failure and no waves.
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
    param([Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Check, [AllowNull()][object]$Waves, [AllowNull()][object]$Failure, [AllowNull()][object]$Cleanup)

    $bag = @{ Findings = [System.Collections.Generic.List[object]]::new() }
    $restored = [System.Collections.Generic.List[object]]::new()
    $handedOver = [System.Collections.Generic.List[object]]::new()
    $reason = [System.Collections.Generic.List[string]]::new()
    $point = $null
    $pointAt = $null
    $started = $null
    $ended = $null
    $ready = $null
    $okCount = 0
    $requested = $null
    $parse = { param($Value) [datetime]::Parse([string]$Value, [System.Globalization.CultureInfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::RoundtripKind).ToUniversalTime() }
    if ($null -ne $Waves) {
        $requested = ([datetime]$Waves.T0Utc).ToUniversalTime()
        foreach ($row in @($Waves.Items)) {
            if (Test-VmBatchItemOk -Row $row) {
                $okCount++
                $result = $row.Item.Result
                $created = & $parse $result.recoveryPoint.createdAt
                if ($null -eq $pointAt -or $created -lt $pointAt) { $pointAt = $created; $point = $result.recoveryPoint }
                foreach ($pair in @(@('jobStartedAt', 'start'), @('jobCompletedAt', 'end'), @('dataReadyAt', 'ready'))) {
                    $text = $result.($pair[0])
                    if ($null -eq $text) { continue }
                    $value = & $parse $text
                    if ($pair[1] -ceq 'start' -and ($null -eq $started -or $value -lt $started)) { $started = $value }
                    if ($pair[1] -ceq 'end' -and ($null -eq $ended -or $value -gt $ended)) { $ended = $value }
                    if ($pair[1] -ceq 'ready' -and ($null -eq $ready -or $value -gt $ready)) { $ready = $value }
                }
            }
            else {
                $why = Get-VmBatchItemReason -Row $row
                $reason.Add($why)
                Add-VmFinding -Run $bag -Id 'restore-item-failed' -Title "Item $($row.Index) of the batch did not restore its virtual machine ($why)."
            }
            if ($row.Item.Result -is [pscustomobject]) {
                foreach ($ref in @($row.Item.Result.restoredRefs)) { $restored.Add($ref) }
                foreach ($ref in @($row.Item.Result.cleanupRefs)) { $handedOver.Add($ref) }
            }
        }
        Add-VmFinding -Run $bag -Id 'restore-batch-report' -Title "The waves of the batch are recorded in $($Waves.ReportPath)."
    }
    if ($null -ne $Cleanup) {
        foreach ($entry in @($Cleanup.failed)) {
            Add-VmFinding -Run $bag -Id 'cleanup-failed' -Title "The cleanup of the $($entry.kind) failed ($($entry.reason)), so its ref stays for the end of the drill." -ResourceRef ([string]$entry.resourceId)
            $handedOver.Add([pscustomobject]@{ kind = [string]$entry.kind; resourceId = [string]$entry.resourceId })
        }
    }
    $failure = $Failure
    if ($null -ne $Waves -and $okCount -eq 0 -and $null -eq $failure) {
        $shared = @($reason | Select-Object -Unique)
        $failure = [pscustomobject]@{ reason = $(if ($shared.Count -eq 1) { $shared[0] } else { 'engine-error' }); detail = 'No virtual machine of the batch was restored.' }
    }
    $format = { param($Value) if ($null -eq $Value) { $null } else { Format-VmInstant -Value $Value } }
    $result = [ordered]@{
        provider       = [pscustomobject][ordered]@{ id = $script:ProviderId; version = $script:ProviderVersion; kind = $script:ProviderKind }
        recoveryPoint  = $(if ($okCount -gt 0) { $point } else { $null })
        requestedAt    = & $format $requested
        jobStartedAt   = & $format $started
        jobCompletedAt = & $format $ended
        dataReadyAt    = & $format $ready
        restoredRefs   = $restored.ToArray()
        cleanupRefs    = $handedOver.ToArray()
    }
    if ($null -ne $failure) { $result['failure'] = $failure }
    if ($bag.Findings.Count -gt 0) { $result['findings'] = $bag.Findings.ToArray() }
    $result['preflight'] = [pscustomobject]@{ checks = @($Check) }
    $result['cost'] = [pscustomobject]@{}
    [pscustomobject]$result
}

function Invoke-VmBatchWave {
    # The waves of the batch, with the batch that the call holds in $script:Batch (the block that the role helper runs reaches no local variable of the call).
    $batch = $script:Batch
    $batch.Waves = Invoke-RestoreWaves -Context $script:Context -Items $batch.Item -InvokeItem $script:BatchItemBlock -Scheduler $batch.Option.Scheduler -DeadlineUtc $batch.Deadline
}

function Invoke-VmBatch {
    # A batch (sourceVmIds of two or more ids): the pre-flight of every VM, merged and reads only; then, for the real call, the staging account is made once and the role
    # of the vault identity is granted once, around waves in which each VM runs this script on a context of its own (so that the disk-set ref of one VM is never taken for the ref of
    # another); the VMs share the staging account and never make, grant or remove it. On a normal end (a VM completed) only the staging account is removed and the refs of the VMs are
    # handed over; on any other end every ref of every attempt that the attempt made is removed here, directly, and what an attempt adopted (it was there when the attempt began: the VM tells the batch on
    # the restore state of its context, AdoptedResourceIds) is never removed by a batch that restores no VM. The role definition is read once more right before the first write, as the single flow does, and
    # the helper is handed what was read; a VM of the batch never reads or grants it.
    param([Parameter(Mandatory)][pscustomobject]$Option, [switch]$Preflight)

    $merged = Get-VmBatchPreflight -Option $Option
    if ($Preflight) { return [pscustomobject]@{ checks = @($merged.Checks) } }
    if (@($merged.Checks | Where-Object { $_.state -ceq 'unavailable' }).Count -gt 0) { return (New-VmBatchResult -Check $merged.Checks -Waves $null -Failure $null -Cleanup $null) }
    $group = Get-VmGroupId
    if ($null -ne (Get-VmRef -Kind 'restored-disk-set' -ResourceId $group)) {
        $refusal = [pscustomobject]@{ reason = 'customer-config'; detail = 'The context already holds the restored-disk-set ref of a batch, and a batch is run again, never resumed.' }
        return (New-VmBatchResult -Check $merged.Checks -Waves $null -Failure $refusal -Cleanup $null)
    }
    $deadline = [datetime]::UtcNow.AddMinutes($Option.TimeoutMinutes)
    $contextDeadline = Get-VmMember -InputObject $script:Context -Name 'DeadlineUtc'
    if ($contextDeadline -is [datetime] -and $contextDeadline.ToUniversalTime() -lt $deadline) { $deadline = $contextDeadline.ToUniversalTime() }
    $stagingId = (Get-VmPlan -OsType 'Linux' -Index 0 -StagingIndex 0).StagingId
    $first = $merged.Pre[0]
    $role = $null
    if ($first.Identity.Use) {
        $role = Get-VmRoleDefinition
        if ($null -ne $role.Reason) { return (New-VmBatchResult -Check (Get-VmCheckWithRole -Check $merged.Checks -Reason $role.Reason) -Waves $null -Failure $null -Cleanup $null) }
    }
    $item = [System.Collections.Generic.List[object]]::new()
    for ($position = 0; $position -lt $Option.SourceVmIds.Count; $position++) {
        $item.Add([pscustomobject]@{
                Id         = ('item-{0:D4}' -f $position)
                Index      = $position
                ScriptPath = $script:ProviderScript
                Context    = $script:Context
                Options    = (Get-VmBatchItemOption -Option $Option -VmId $Option.SourceVmIds[$position] -Index $position)
                Attempts   = [System.Collections.Generic.List[object]]::new()
                Result     = $null
            })
    }
    $script:Batch = @{ Item = $item.ToArray(); Option = $Option; Deadline = $deadline; Waves = $null }
    $stagingRef = $null
    $failure = $null
    $cleanup = $null
    $normal = $false
    try {
        $stagingRef = Use-VmRef -Kind 'storage-account' -ResourceId $stagingId
        $staging = New-VmStaging -Option $Option -StagingId $stagingId -Deadline $deadline
        if ($staging.State -cne 'Succeeded') {
            $failure = [pscustomobject]@{ reason = $(if ($staging.State -ceq 'TimedOut') { 'timeout' } else { 'staging-storage' }); detail = 'The staging storage account of the batch did not become ready.' }
        }
        else {
            if ($first.Identity.Use) {
                $granted = Invoke-WithRestoreRole -PrincipalId $first.Identity.PrincipalId -Scope $group -RoleDefinition ([pscustomobject]@{ Id = $role.Id; Actions = $role.Actions }) -PropagationBudgetSeconds $Option.PropagationBudgetSeconds -Context $script:Context -ScriptBlock { Invoke-VmBatchWave }
                if ($granted.State -cne 'completed') { $failure = [pscustomobject]@{ reason = [string]$granted.Reason; detail = ('The role of the vault identity was not ready: ' + [string]$granted.Detail + '.') } }
            }
            else { Invoke-VmBatchWave }
        }
        $normal = $null -ne $script:Batch.Waves -and @($script:Batch.Waves.Items | Where-Object { Test-VmBatchItemOk -Row $_ }).Count -gt 0
    }
    catch {
        if ($_.Exception -isnot [ScanDeadlineExceeded]) { throw }
        $failure = [pscustomobject]@{ reason = 'timeout'; detail = 'The deadline passed during the call.' }
    }
    finally {
        $held = [System.Collections.Generic.List[object]]::new()
        if (-not $normal) {
            foreach ($one in $script:Batch.Item) {
                foreach ($attempt in $one.Attempts) {
                    # what an attempt adopted was there when it began and is the earlier call's: a batch that restores no VM never removes it, and the VM has handed it over in its result
                    $adopted = Get-VmMember -InputObject $attempt.Restore -Name 'AdoptedResourceIds'
                    foreach ($ref in @($attempt.Restore.CleanupRefs)) {
                        if ($adopted -is [System.Collections.Generic.HashSet[string]] -and $adopted.Contains([string]$ref.resourceId)) { continue }
                        $held.Add($ref)
                    }
                }
            }
        }
        if ($null -ne $stagingRef) { $held.Add($stagingRef) }
        if ($held.Count -gt 0) { $cleanup = Invoke-RestoreCleanup -CleanupRefs $held.ToArray() -Context $script:Context }
    }
    New-VmBatchResult -Check $merged.Checks -Waves $script:Batch.Waves -Failure $failure -Cleanup $cleanup
}

$option = Get-VmOption -Options $Options
if ($option.IsBatch) { return (Invoke-VmBatch -Option $option -Preflight:$Preflight) }
$pre = Get-VmPreflight -Option $option
if ($Preflight) { return [pscustomobject]@{ checks = @($pre.Checks) } }

$run = @{
    Complete = $false; Failure = $null; Cleanup = $null; Findings = [System.Collections.Generic.List[object]]::new(); Disk = @()
    RequestedAt = $null; JobId = $null; JobStartedAt = $null; JobCompletedAt = $null; DataReadyAt = $null
    Shell = $null; Measurement = [System.Collections.Generic.List[object]]::new()
    Deadline = [datetime]::UtcNow.AddMinutes($option.TimeoutMinutes)
    Decision = $null; Adopted = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    LeaseOwned = $false; Requested = $false; JobResolved = $false; JobTerminal = $false; ResolveFailure = $null; LeaseFailure = $null
}
$contextDeadline = Get-VmMember -InputObject $Context -Name 'DeadlineUtc'
# A VM of a batch tells the batch what it adopted, on the restore state of its own context, where the finally of the batch reads it: a batch that ends with no VM restored removes the refs of its
# attempts and never what an earlier call of the run made. A call that is run alone has no batch to tell and leaves its context as it is.
if ($option.SharedScope -and $null -ne $Context.Restore) { Add-Member -InputObject $Context.Restore -NotePropertyName 'AdoptedResourceIds' -NotePropertyValue $run.Adopted -Force }
if ($contextDeadline -is [datetime] -and $contextDeadline.ToUniversalTime() -lt $run.Deadline) { $run.Deadline = $contextDeadline.ToUniversalTime() }
foreach ($wiringFinding in @($pre.Finding)) { $run.Findings.Add($wiringFinding) }

if (@($pre.Checks | Where-Object { $_.state -ceq 'unavailable' }).Count -gt 0) {
    return (New-VmResult -Run $run -Option $option -Pre $pre -Plan $null -Check $pre.Checks)
}

# The role is read again right before the first write (the assignment of the role is the first one): the helper is handed what is read now, and a definition that the pre-flight accepted and that is
# not acceptable any more ends the call as unavailable(role) with nothing created and the helper not asked. A VM of a batch (the shared scope) neither reads nor grants it: the batch does, once.
$role = $null
if ($pre.Identity.Use -and -not $option.SharedScope) {
    $role = Get-VmRoleDefinition
    if ($null -ne $role.Reason) {
        return (New-VmResult -Run $run -Option $option -Pre $pre -Plan $null -Check (Get-VmCheckWithRole -Check $pre.Checks -Reason $role.Reason))
    }
}

$plan = Get-VmPlan -OsType ([string]$pre.Point.osType) -Index $option.Index -StagingIndex $(if ($option.SharedScope) { 0 } else { $option.Index })
try {
    # What the lease says: a restore that the lease says is complete, and whose machine is there, needs no role and sends nothing.
    $run.Decision = Get-VmLeaseDecision -Option $option -Plan $plan
    if ($pre.Identity.Use -and -not $option.SharedScope -and $run.Decision.Mode -cne 'adopt') {
        $granted = Invoke-WithRestoreRole -PrincipalId $pre.Identity.PrincipalId -Scope $plan.GroupId -RoleDefinition ([pscustomobject]@{ Id = $role.Id; Actions = $role.Actions }) -PropagationBudgetSeconds $option.PropagationBudgetSeconds -Context $Context -ScriptBlock { Invoke-VmRestoreBody -Option $option -Pre $pre -Plan $plan -Run $run }
        if ($granted.State -cne 'completed') { Set-VmFailure -Run $run -Reason ([string]$granted.Reason) -Detail ('The role of the vault identity was not ready: ' + [string]$granted.Detail + '.') }
    }
    else { [void](Invoke-VmRestoreBody -Option $option -Pre $pre -Plan $plan -Run $run) }
}
catch {
    if ($_.Exception -isnot [ScanDeadlineExceeded]) { throw }
    Set-VmFailure -Run $run -Reason 'timeout' -Detail 'The deadline passed during the call.'
}
New-VmResult -Run $run -Option $option -Pre $pre -Plan $plan -Check $pre.Checks
