#Requires -Version 7.4

# Restore provider azure-backup-disk: restores a managed-disk recovery point of a Backup vault (Data Protection) to a NEW disk in the twin group.
# Azure Backup stays the data plane: Forge conducts, measures and cleans up. Every shape in this file rests on documentation only (Learn, read 2026-11-09): no Backup vault was available to read, so nothing here has been seen to work against Azure and no document may say that a disk restore was
# validated live.
#
# The call, in order: the pre-flight reads (never a write); the vault's system-assigned identity gets a role on the twin group through Invoke-WithRestoreRole (the helper
# revokes it in finally; its probe is the validate-restore call, so the helper waits for the role to propagate); the validate restore passes; the ref of the disk is
# recorded BEFORE the one restore request (FailIfExists, OperationalStore, a new disk id in the twin group); the restore job is found by listing (the answer of a 202 is
# empty) and polled to its end, never cancelled; the disk, which the service creates without tags, is tagged by writing the disk itself through the twin door. A call that
# does not complete removes, through Invoke-RestoreCleanup in finally, everything it created; a complete restore hands the ref of the disk over (cleanupRefs) for the
# end-of-drill cleanup of the driver, and the handler of the kind disk fails closed until the disk carries the tag of the run.
#
# Two rules of this provider. A call that ends after the restore request and before the tag write leaves a disk that no handler may remove, so the finally attributes it to the
# run first: when the disk of the chosen name is there, was created at or after the instant that the call recorded before the request, is held by no machine and carries no tag of another run, it is tagged
# with the same whole map of the run, and the executor then removes it; any other state writes nothing. A refusal that proves that the service did not take the request attributes nothing. (Second) After the
# request, a throttle of a read of the Backup vault (the list of the jobs, the read of each candidate, the poll) is waited out in place and never leaves the call, so that a retry of the item does not
# send the request again; the request itself and the validate-restore are not wrapped.
#
# The role is the CUSTOM role Forge Backup Disk Restore Target, which is defined with explicit actions. The built-in Disk Restore Operator is never used: it holds the
# star Microsoft.Authorization/*/read, which Invoke-WithRestoreRole refuses, and a built-in role that the helper refuses is never granted by Forge. The custom role
# is read by its name through the twin door and handed to the helper exactly as it was read, with its id and all its actions, never filtered or trimmed: the
# helper judges the list that it is given and the assignment grants the definition that was read, so the two must be the same. The definition is judged by the one judge of
# AzureBackupRest, Get-BackupRoleDefinition (one rule and one set of four words for VM, Disk and Blob): a role that is missing is unavailable(role) with the reason
# custom-role-missing; one that holds a star or an action of Microsoft.Authorization that is not a read is unavailable(role) with the reason role-definition-privileged, and the
# helper is not called.
#
# Options read (each with a literal key): vaultId (a Backup vault, required), sourceDiskId (required), targetDiskName (default New-RestoreResourceName of the run id and index),
# index (the position of the disk in a batch, 0 to 499, default 0: it is the index of that default name), recoveryPoint (the whole object: id, or the choice of a point by selection,
# tierPreference and at, which Get-DiskPointChoice reads together with the manifest), timeoutMinutes (default 360), propagationBudgetSeconds (default 900).
# The recovery point comes from Context.Restore.RecoveryPoint or from Options.recoveryPoint.id; when none is named the provider finds the instance of the source
# disk in the vault, lists its points and chooses one (Select-AzureBackupRecoveryPoint), and the eligibility (Test-AzureBackupRestoreEligibility) is asked for every point.
[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSReviewUnusedParameter', 'Options', Justification = 'The options are read inside the functions of this script, which the analyzer does not follow.')]
param([Parameter(Mandatory)][pscustomobject]$Context, [hashtable]$Options = @{}, [switch]$Preflight)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$libDir = Join-Path $PSScriptRoot '..' '..' 'lib'
Import-Module (Join-Path $libDir 'ScanEngine.Common.psm1') -ErrorAction Stop
Import-Module (Join-Path $libDir 'ForgeRunTag.psm1') -ErrorAction Stop
Import-Module (Join-Path $libDir 'AzureBackupRest.psm1') -ErrorAction Stop
Import-Module (Join-Path $libDir 'AzureBackupRecoveryPoint.psm1') -ErrorAction Stop
Import-Module (Join-Path $libDir 'RestorePreflight.psm1') -ErrorAction Stop
Import-Module (Join-Path $libDir 'RestoreRole.psm1') -ErrorAction Stop

# ---- constants: one block, so that a descriptor, a test and the report read the same words ----
$providerId = 'azure-backup-disk'
$providerKind = 'native'
$providerVersion = '1.0.0'
$roleName = 'Forge Backup Disk Restore Target'
$guidShape = '[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12}'
$datasourceType = 'Microsoft.Compute/disks'
$restoreOption = 'FailIfExists'
$storeByTier = @{ snapshot = 'OperationalStore' }
$defaultTimeoutMinutes = 360
$defaultPropagationBudgetSeconds = 900
$jobPollSeconds = 5.0
$jobPollMaxSeconds = 60.0
$jobFindAttempts = 12
$jobFindWaitSeconds = 5
$jobCandidateLimit = 25
# The time that the finally of a call that did not complete has to read a disk and write its tags: the deadline of the call may have passed.
$attributionBudgetSeconds = 120
# unverified: what a refused validate-restore or restore answers; a status that is not listed is an engine error, and a 202 that fails later cannot be read (the wrapper returns the body only)
$refusalReason = @{ 401 = 'role'; 403 = 'role'; 404 = 'target-group' }
# The findings of this provider: id, severity and category.
$warningFinding = @{ id = 'restore-completed-with-warnings'; severity = 'medium'; category = 'recovery' }
# The Azure actions of the role pre-flight, one pair of a scope kind and an action each: vault (the Backup vault), source (the source disk) and twin (the twin group).
$roleRequirement = @(
    @{ Kind = 'vault'; Action = @('Microsoft.DataProtection/backupVaults/read', 'Microsoft.DataProtection/backupVaults/backupInstances/read', 'Microsoft.DataProtection/backupVaults/backupInstances/recoveryPoints/read', 'Microsoft.DataProtection/backupVaults/backupInstances/validateRestore/action', 'Microsoft.DataProtection/backupVaults/backupInstances/restore/action', 'Microsoft.DataProtection/backupVaults/backupJobs/read') }
    @{ Kind = 'source'; Action = @('Microsoft.Compute/disks/read') }
    @{ Kind = 'twin'; Action = @('Microsoft.Authorization/roleAssignments/write', 'Microsoft.Authorization/roleAssignments/delete', 'Microsoft.Compute/disks/read', 'Microsoft.Compute/disks/write') }
)
# The order in which the checks are reported: the first one that is unavailable names the reason of the result.
$checkOrder = @('customer-config', 'retention', 'vault-identity', 'region', 'target-group', 'key-access', 'role', 'private-endpoint', 'private-dns')
# What the wiring (the target, the selection and the eligibility) added to the result: its findings come before those of the provider. The check
# csr-constraint is not in the order above: it is appended only when it is unavailable, so the fixed list stays.
$wiringFinding = [System.Collections.Generic.List[object]]::new()
$targetRefusalToken = @{ 'csr-constraint' = 'subscription-unknown'; 'target-group' = 'target-group-unknown'; 'region' = 'region-unknown' }

# ---- small readers ----
function Get-DiskMember {
    param([AllowNull()][object]$InputObject, [Parameter(Mandatory)][string]$Name)
    if ($null -eq $InputObject) { return $null }
    if ($InputObject -is [System.Collections.IDictionary]) {
        if ($InputObject.Contains($Name)) { return , $InputObject[$Name] }
        return $null
    }
    $member = $InputObject.PSObject.Properties[$Name]
    if ($null -eq $member) { return $null }
    , $member.Value
}

function Get-DiskList {
    # The items of a member that is a list: they come out one by one, so that @(Get-DiskList ...) is a flat array, and an absent member gives none.
    param([AllowNull()][object]$InputObject, [Parameter(Mandatory)][string]$Name)
    $value = Get-DiskMember -InputObject $InputObject -Name $Name
    if ($null -ne $value) { $value }
}

function ConvertTo-IsoUtc {
    param([AllowNull()][object]$Value)
    if ($null -eq $Value) { return $null }
    ([datetime]$Value).ToUniversalTime().ToString("yyyy-MM-dd'T'HH:mm:ss.fff'Z'", [System.Globalization.CultureInfo]::InvariantCulture)
}

function ConvertTo-DiskUtcInstant {
    # An instant of an answer as a UTC [datetime], or $null: an answer that was read into a date, an offset or a text; a text with no zone is UTC, as Azure writes it.
    param([AllowNull()][object]$Value)
    if ($Value -is [datetime]) {
        if ($Value.Kind -eq [System.DateTimeKind]::Local) { return $Value.ToUniversalTime() }
        return [datetime]::SpecifyKind($Value, [System.DateTimeKind]::Utc)
    }
    if ($Value -is [datetimeoffset]) { return $Value.UtcDateTime }
    if ($Value -isnot [string]) { return $null }
    $parsed = [datetimeoffset]::MinValue
    $style = [System.Globalization.DateTimeStyles]::AssumeUniversal -bor [System.Globalization.DateTimeStyles]::AdjustToUniversal
    if (-not [datetimeoffset]::TryParse($Value, [cultureinfo]::InvariantCulture, $style, [ref]$parsed)) { return $null }
    $parsed.UtcDateTime
}

function Get-DiskRunTag {
    # The whole map of the tags of the run, which the restored disk carries from the moment it is tagged.
    Get-ForgeRunTag -RunId ([string]$Context.RunId) -TtlMinutes ([int]$Context.Extension.TtlMinutes)
}

function Get-DiskIdPart {
    # The parts of /subscriptions/<guid>/resourceGroups/<group>/providers/<namespace>/<type>/<name>, or $null; letter case is ignored, as Azure does.
    param([AllowNull()][object]$Id, [Parameter(Mandatory)][string]$Type)
    if ($Id -isnot [string]) { return $null }
    $pattern = '\A/subscriptions/(?<subscription>' + $guidShape + ')/resourceGroups/(?<group>[A-Za-z0-9._-]{1,90})/providers/' + [regex]::Escape($Type) + '/(?<name>[A-Za-z0-9._-]{1,80})\z'
    $match = [regex]::Match($Id, $pattern, [System.Text.RegularExpressions.RegexOptions]::IgnoreCase -bor [System.Text.RegularExpressions.RegexOptions]::CultureInvariant)
    if (-not $match.Success) { return $null }
    [pscustomobject]@{ Subscription = $match.Groups['subscription'].Value; Group = $match.Groups['group'].Value; Name = $match.Groups['name'].Value }
}

function Get-DiskRead {
    # A read that answers {Found, Body}: a 404 is Found false, every other failure (a throttle included) passes through.
    param([Parameter(Mandatory)][ValidateSet('Backup', 'Twin', IgnoreCase = $false)][string]$Door, [Parameter(Mandatory)][string]$Path, [hashtable]$UriParameter)
    try {
        $arguments = @{ Context = $Context; Method = 'GET'; Path = $Path }
        if ($null -ne $UriParameter) { $arguments['UriParameter'] = $UriParameter }
        $body = $(if ($Door -ceq 'Backup') { Invoke-AzureBackupRest @arguments } else { Invoke-TwinResourceRest @arguments })
        [pscustomobject]@{ Found = $true; Body = $body }
    }
    catch {
        if ($_.FullyQualifiedErrorId -ceq 'ScanAzRestFailed' -and $_.Exception.StatusCode -eq 404) { return [pscustomobject]@{ Found = $false; Body = $null } }
        throw
    }
}

function Get-DiskRoleDefinition {
    # The custom role of the vault identity, read by its name through the twin door and judged by the one judge of AzureBackupRest, Get-BackupRoleDefinition (the same rule and the same four words
    # for VM, Disk and Blob): {Id, Actions, Reason}; Reason is $null when the role may be granted. A group that is not there (404) is a role that is not defined. The role is kept exactly as read:
    # the helper validates the list that it is told and the assignment grants the definition that was read.
    param([Parameter(Mandatory)][string]$GroupId, [Parameter(Mandatory)][string]$SubscriptionId)
    $read = Get-DiskRead -Door Twin -Path "$GroupId/providers/Microsoft.Authorization/roleDefinitions" -UriParameter @{ '$filter' = "roleName eq '$roleName'" }
    Get-BackupRoleDefinition -Answer $read.Body -RoleName $roleName -SubscriptionId $SubscriptionId
}

# ---- the options ----
function Get-DiskOption {
    # The options as {Problem, ...}: Problem is a token that names the option that is wrong (the reason of a customer-config check), or $null.
    $result = [ordered]@{ Problem = $null; VaultId = $Options['vaultId']; SourceDiskId = $Options['sourceDiskId']; TargetDiskName = $null; PointId = $null; TimeoutMinutes = $defaultTimeoutMinutes; BudgetSeconds = $defaultPropagationBudgetSeconds; Index = 0; Selection = $null; TierPreference = $null; At = $null }
    $name = $Options['targetDiskName']
    $point = $Options['recoveryPoint']
    $timeout = $Options['timeoutMinutes']
    $budget = $Options['propagationBudgetSeconds']
    $index = $Options['index']
    # an absent vault is $null or an empty text, and its word is vault-id-missing in all four providers; an id that is there and is no Backup vault keeps vault-id-invalid
    if ($null -eq $result['VaultId'] -or ($result['VaultId'] -is [string] -and $result['VaultId'].Length -eq 0)) { $result['Problem'] = 'vault-id-missing'; return [pscustomobject]$result }
    if ($null -eq (Get-DiskIdPart -Id $result['VaultId'] -Type 'Microsoft.DataProtection/backupVaults')) { $result['Problem'] = 'vault-id-invalid'; return [pscustomobject]$result }
    if ($null -eq (Get-DiskIdPart -Id $result['SourceDiskId'] -Type 'Microsoft.Compute/disks')) { $result['Problem'] = 'source-disk-id-invalid'; return [pscustomobject]$result }
    # the position of the disk in a batch (0 to 499): it is the index of the default name of the target disk
    if ($null -ne $index) {
        if (($index -isnot [int] -and $index -isnot [long]) -or $index -lt 0 -or $index -gt 499) { $result['Problem'] = 'index-invalid'; return [pscustomobject]$result }
        $result['Index'] = [int]$index
    }
    if ($null -eq $name) { $name = New-RestoreResourceName -RunId ([string]$Context.RunId) -Index $result['Index'] -Prefix 'rst' }
    if ($name -isnot [string] -or -not [regex]::IsMatch($name, '\A[A-Za-z0-9](?:[A-Za-z0-9._-]{0,78}[A-Za-z0-9_])?\z', [System.Text.RegularExpressions.RegexOptions]::CultureInvariant)) { $result['Problem'] = 'target-disk-name-invalid'; return [pscustomobject]$result }
    $result['TargetDiskName'] = $name
    if ($null -ne $timeout) {
        if (($timeout -isnot [int] -and $timeout -isnot [long]) -or $timeout -lt 1 -or $timeout -gt 1440) { $result['Problem'] = 'timeout-minutes-invalid'; return [pscustomobject]$result }
        $result['TimeoutMinutes'] = [int]$timeout
    }
    if ($null -ne $budget) {
        if (($budget -isnot [int] -and $budget -isnot [long]) -or $budget -lt 1 -or $budget -gt 3600) { $result['Problem'] = 'propagation-budget-invalid'; return [pscustomobject]$result }
        $result['BudgetSeconds'] = [int]$budget
    }
    $pointId = $(if ($null -ne $point) { Get-DiskMember -InputObject $point -Name 'id' } else { $null })
    $given = Get-DiskMember -InputObject (Get-DiskMember -InputObject $Context -Name 'Restore') -Name 'RecoveryPoint'
    if ($null -eq $pointId -and $null -ne $given) { $pointId = Get-DiskMember -InputObject $given -Name 'id' }
    $result['PointId'] = $pointId
    # the choice of a point, in the words of spec.restore.recoveryPoint; Get-DiskPointChoice checks them and reads the manifest for a member that is not given here
    $result['Selection'] = Get-DiskMember -InputObject $point -Name 'selection'
    $result['TierPreference'] = Get-DiskMember -InputObject $point -Name 'tierPreference'
    $result['At'] = Get-DiskMember -InputObject $point -Name 'at'
    [pscustomobject]$result
}

# ---- the wiring: the choice of the point, the target and the eligibility ----
function Get-DiskPointChoice {
    # The choice of the point: the members of options.recoveryPoint first, and for a member that they do not give the portable preference of the manifest
    # (spec.restore.recoveryPoint, read only), in the words of Get-AzureBackupRestoreTarget: a tierPreference of vault is vault-only, any other or none is
    # snapshot-first. Returns {Reason, TargetOption, UseAt, At}; Reason is $null unless a word or an instant is not valid.
    param([Parameter(Mandatory)][pscustomobject]$Option)
    $selection = $Option.Selection
    $tier = $Option.TierPreference
    $at = $Option.At
    $manifest = Get-DiskMember -InputObject (Get-DiskMember -InputObject (Get-DiskMember -InputObject (Get-DiskMember -InputObject $Context -Name 'Manifest') -Name 'spec') -Name 'restore') -Name 'recoveryPoint'
    if ($null -ne $manifest) {
        if ($null -eq $selection) { $selection = Get-DiskMember -InputObject $manifest -Name 'selection' }
        if ($null -eq $tier) { $tier = Get-DiskMember -InputObject $manifest -Name 'tierPreference' }
        if ($null -eq $at) { $at = Get-DiskMember -InputObject $manifest -Name 'at' }
    }
    if ($at -is [datetime]) { $at = $at.ToUniversalTime().ToString('o', [System.Globalization.CultureInfo]::InvariantCulture) }
    $instant = [datetimeoffset]::MinValue
    $atValid = $null -eq $at -or ($at -is [string] -and [regex]::IsMatch($at, '\A\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(\.\d{1,7})?(Z|[+-]\d{2}:\d{2})\z', [System.Text.RegularExpressions.RegexOptions]::CultureInvariant) -and [datetimeoffset]::TryParse($at, [System.Globalization.CultureInfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::None, [ref]$instant))
    $reason = $null
    if ($null -ne $selection -and ($selection -isnot [string] -or @('latest', 'at') -cnotcontains $selection)) { $reason = 'recovery-point-preference-invalid' }
    elseif ($null -ne $tier -and ($tier -isnot [string] -or @('snapshot', 'vault', 'any') -cnotcontains $tier)) { $reason = 'recovery-point-preference-invalid' }
    elseif (-not $atValid) { $reason = 'recovery-point-at-invalid' }
    elseif ($selection -ceq 'at' -and $null -eq $at) { $reason = 'recovery-point-at-invalid' }
    elseif ($selection -ceq 'latest' -and $null -ne $at) { $reason = 'recovery-point-preference-invalid' }
    [pscustomobject]@{ Reason = $reason; TargetOption = @{ recoveryPoint = @{ tierPreference = $(if ($tier -ceq 'vault') { 'vault-only' } else { 'snapshot-first' }) } }; UseAt = ($null -ne $at); At = $at }
}

function Find-DiskInstance {
    # The Backup instance of the source disk in the vault, by listing the instances (at most 20 pages) and matching dataSourceInfo.resourceID. Returns {Reason, InstanceId}.
    param([Parameter(Mandatory)][pscustomobject]$Option)
    try { $page = Get-RestPagedItem -Context $Context -Door 'Backup' -Path ($Option.VaultId + '/backupInstances') }
    catch {
        if ($_.FullyQualifiedErrorId -ceq 'AzureBackupListIncomplete') { return [pscustomobject]@{ Reason = 'protected-item-list-incomplete'; InstanceId = $null } }
        if ($_.FullyQualifiedErrorId -ceq 'ScanAzRestFailed' -and $_.Exception.StatusCode -eq 404) { return [pscustomobject]@{ Reason = 'protected-item-not-found'; InstanceId = $null } }
        throw
    }
    foreach ($instance in @($page.Item)) {
        $source = Get-DiskMember -InputObject (Get-DiskMember -InputObject (Get-DiskMember -InputObject $instance -Name 'properties') -Name 'dataSourceInfo') -Name 'resourceID'
        $id = Get-DiskMember -InputObject $instance -Name 'id'
        if ($source -is [string] -and $id -is [string] -and [string]::Equals($source, $Option.SourceDiskId, [System.StringComparison]::OrdinalIgnoreCase)) { return [pscustomobject]@{ Reason = $null; InstanceId = $id } }
    }
    [pscustomobject]@{ Reason = 'protected-item-not-found'; InstanceId = $null }
}

function Get-DiskPointList {
    # The recovery points of the instance, page after page through the shared pager and normalized: the same shape in each provider. Returns {Reason, Point}:
    # Reason is $null for a complete list (an empty list is complete), protected-item-not-found when the vault has no such instance and recovery-point-list-incomplete when the
    # pager could not finish.
    param([Parameter(Mandatory)][string]$InstanceId)
    try { $page = Get-RestPagedItem -Context $Context -Door 'Backup' -Path ($InstanceId + '/recoveryPoints') }
    catch {
        if ($_.FullyQualifiedErrorId -ceq 'AzureBackupListIncomplete') { return [pscustomobject]@{ Reason = 'recovery-point-list-incomplete'; Point = @() } }
        if ($_.FullyQualifiedErrorId -ceq 'ScanAzRestFailed' -and $_.Exception.StatusCode -eq 404) { return [pscustomobject]@{ Reason = 'protected-item-not-found'; Point = @() } }
        throw
    }
    [pscustomobject]@{ Reason = $null; Point = @(ConvertTo-RestoreRecoveryPoint -Point @($page.Item) | Where-Object { $_.kind -ceq 'datasource' }) }
}

function Get-DiskEligibilityFact {
    # The facts that Test-AzureBackupRestoreEligibility needs: whether the source disk is encrypted with a key of the customer (from the read of the disk that the pre-flight
    # makes anyway), and, only for a restore into another subscription, the tenant of the vault (its own answer) and of the subscription of the twin (one read; unverified: that
    # the service answers tenantId there). A fact that cannot be read is left out, which is unknown, and unknown fails closed. pairedRegion and the other booleans are never given.
    param([AllowNull()][object]$Vault, [Parameter(Mandatory)][object]$Target, [Parameter(Mandatory)][pscustomobject]$SourceDisk)
    $fact = @{}
    if ($SourceDisk.Found) {
        $encryption = Get-DiskMember -InputObject (Get-DiskMember -InputObject $SourceDisk.Body -Name 'properties') -Name 'encryption'
        $type = Get-DiskMember -InputObject $encryption -Name 'type'
        $fact['isCmkEncrypted'] = ($type -is [string] -and $type.Contains('CustomerKey')) -or $null -ne (Get-DiskMember -InputObject $encryption -Name 'diskEncryptionSetId')
    }
    if ($Target.isolated -ne $true) { return $fact }
    $sourceTenant = Get-DiskMember -InputObject (Get-DiskMember -InputObject $Vault -Name 'identity') -Name 'tenantId'
    if ($sourceTenant -is [string] -and [regex]::IsMatch($sourceTenant, '\A' + $guidShape + '\z')) { $fact['sourceTenantId'] = $sourceTenant }
    $subscription = $null
    try { $subscription = Invoke-TwinResourceRest -Context $Context -Method 'GET' -Path ('/subscriptions/' + [string]$Target.subscriptionId) }
    catch { if ($_.FullyQualifiedErrorId -cne 'ScanAzRestFailed' -or @(403, 404) -notcontains [int]$_.Exception.StatusCode) { throw } }
    $targetTenant = Get-DiskMember -InputObject $subscription -Name 'tenantId'
    if ($targetTenant -is [string] -and [regex]::IsMatch($targetTenant, '\A' + $guidShape + '\z')) { $fact['targetTenantId'] = $targetTenant }
    $fact
}

function Get-DiskRefusal {
    # What the target and the eligibility refuse, by the id of the check that says it, each with its reason token (only what is refused). The token of an eligibility refusal is the
    # id of its first refusing (medium) finding: the findings come in the order of the rules, and the id tells which rule. This provider makes no network, so the target needs
    # none and a missing one refuses nothing.
    param([AllowNull()][object]$Target, [AllowNull()][object]$Verdict)
    $refusal = @{}
    if ($null -ne $Target -and $Target.available -ne $true -and [string]$Target.reason -cne 'target-vnet') {
        $word = [string]$Target.reason
        $first = @($Target.findings | Where-Object { $_.severity -ceq 'medium' } | Select-Object -First 1)
        $refusal[$word] = $(if ($first.Count -gt 0) { [string]$first[0].id } else { $targetRefusalToken[$word] })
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

function Get-DiskWiringFinding {
    # The findings of the target, the selection and the eligibility, in that order. subnet-unresolved is left out: this provider makes no network.
    param([AllowNull()][object]$Target, [AllowNull()][object]$Selection, [AllowNull()][object]$Verdict)
    foreach ($source in @($Target, $Selection, $Verdict)) {
        if ($null -eq $source) { continue }
        foreach ($finding in @($source.findings)) { if ([string]$finding.id -cne 'subnet-unresolved') { $finding } }
    }
}

# ---- the plan: every read of the pre-flight and the checks that follow from them ----
function ConvertTo-DiskCheck {
    param([Parameter(Mandatory)][string]$Id, [AllowNull()][object]$Reason)
    $pass = $null -eq $Reason -or ($Reason -is [string] -and $Reason.Length -eq 0)
    [pscustomobject]@{ id = $Id; state = $(if ($pass) { 'pass' } else { 'unavailable' }); reason = $(if ($pass) { $null } else { [string]$Reason }) }
}

function Resolve-DiskPlan {
    $reason = [ordered]@{}
    foreach ($id in $checkOrder) { $reason[$id] = $null }
    $setReason = { param($Id, $Text) if ($null -eq $reason[$Id]) { $reason[$Id] = $Text } }
    $plan = [ordered]@{ Option = $null; Checks = @(); Ready = $false; Vault = $null; PrincipalId = $null; Point = $null; InstanceId = $null; PointName = $null; Store = $null; RoleId = $null; RoleAction = @() }
    $option = Get-DiskOption
    $plan['Option'] = $option
    if ($null -ne $option.Problem) {
        & $setReason 'customer-config' $option.Problem
        $plan['Checks'] = @(ConvertTo-DiskCheck -Id 'customer-config' -Reason $reason['customer-config'])
        return [pscustomobject]$plan
    }
    $twinSubscription = [string]$Context.Twin.SubscriptionId
    $twinGroupId = '/subscriptions/{0}/resourceGroups/{1}' -f $twinSubscription, $Context.Twin.ResourceGroup

    # the point that nobody named is chosen from the points of the instance: the instance first, then the target (it says which tier may be read), then the list
    # and the selection; the point that was named is read below as it was built
    $choice = Get-DiskPointChoice -Option $option
    if ($null -ne $choice.Reason) { & $setReason 'customer-config' $choice.Reason }
    $target = $null
    $selection = $null
    $normalized = $null
    if ($null -eq $option.PointId -and $null -eq $choice.Reason) {
        $found = Find-DiskInstance -Option $option
        if ($null -ne $found.Reason) { & $setReason 'retention' $found.Reason }
        else {
            $target = Get-AzureBackupRestoreTarget -Context $Context -Item @{ id = $found.InstanceId } -Options $choice.TargetOption
            if ($target.available) {
                $list = Get-DiskPointList -InstanceId $found.InstanceId
                if ($null -ne $list.Reason) { & $setReason 'retention' $list.Reason }
                else {
                    $argument = @{ Points = [object[]]@($list.Point); Preference = [string]$target.effectivePreference; Now = [datetime]::UtcNow }
                    if ($choice.UseAt) { $argument['At'] = $choice.At }
                    $selection = Select-AzureBackupRecoveryPoint @argument
                    if ($selection.available) { $option.PointId = [string]$selection.recoveryPoint.id }
                }
            }
        }
    }

    # the recovery point: from the context or from the options, and it has to belong to the vault
    $pointMatch = $null
    if ($option.PointId -is [string]) {
        $pointMatch = [regex]::Match($option.PointId, '\A(?<instance>/subscriptions/[^/]+/resourceGroups/[^/]+/providers/Microsoft\.DataProtection/backupVaults/(?<vault>[^/]+)/backupInstances/[A-Za-z0-9._-]+)/recoveryPoints/(?<name>[A-Za-z0-9._-]+)\z', [System.Text.RegularExpressions.RegexOptions]::IgnoreCase -bor [System.Text.RegularExpressions.RegexOptions]::CultureInvariant)
    }
    if ($null -eq $option.PointId) { & $setReason 'retention' 'no-recovery-point' }
    elseif ($null -eq $pointMatch -or -not $pointMatch.Success -or -not $option.PointId.StartsWith($option.VaultId + '/backupInstances/', [System.StringComparison]::OrdinalIgnoreCase)) { & $setReason 'customer-config' 'recovery-point-not-of-vault' }
    else {
        $plan['InstanceId'] = $pointMatch.Groups['instance'].Value
        $plan['PointName'] = $pointMatch.Groups['name'].Value
    }
    if ($null -eq $target -and $null -ne $plan['InstanceId'] -and $null -eq $choice.Reason) { $target = Get-AzureBackupRestoreTarget -Context $Context -Item @{ id = $plan['InstanceId'] } -Options $choice.TargetOption }

    $vaultRead = Get-DiskRead -Door Backup -Path $option.VaultId
    if (-not $vaultRead.Found) { & $setReason 'customer-config' 'vault-not-found' }
    else {
        $plan['Vault'] = $vaultRead.Body
        $identity = Get-DiskMember -InputObject $vaultRead.Body -Name 'identity'
        $identityType = Get-DiskMember -InputObject $identity -Name 'type'
        $principal = Get-DiskMember -InputObject $identity -Name 'principalId'
        $hasSystem = $identityType -is [string] -and [regex]::IsMatch($identityType, '\bSystemAssigned\b', [System.Text.RegularExpressions.RegexOptions]::CultureInvariant)
        if ($hasSystem -and $principal -is [string] -and [regex]::IsMatch($principal, '\A' + $guidShape + '\z', [System.Text.RegularExpressions.RegexOptions]::CultureInvariant)) { $plan['PrincipalId'] = $principal }
        else { & $setReason 'vault-identity' 'no-system-identity' }
    }

    if ($null -ne $plan['InstanceId']) {
        $instance = Get-DiskRead -Door Backup -Path $plan['InstanceId']
        if (-not $instance.Found) { & $setReason 'customer-config' 'instance-not-found' }
        else {
            $source = Get-DiskMember -InputObject (Get-DiskMember -InputObject (Get-DiskMember -InputObject $instance.Body -Name 'properties') -Name 'dataSourceInfo') -Name 'resourceID'
            if ($source -isnot [string] -or -not [string]::Equals($source, $option.SourceDiskId, [System.StringComparison]::OrdinalIgnoreCase)) { & $setReason 'customer-config' 'instance-not-of-source-disk' }
        }
        $given = Get-DiskMember -InputObject (Get-DiskMember -InputObject $Context -Name 'Restore') -Name 'RecoveryPoint'
        $givenId = $(if ($null -ne $given) { Get-DiskMember -InputObject $given -Name 'id' } else { $null })
        if ($givenId -is [string] -and $givenId.Equals([string]$option.PointId, [System.StringComparison]::OrdinalIgnoreCase)) { $plan['Point'] = $given; $normalized = $given }
        else {
            $pointRead = Get-DiskRead -Door Backup -Path $option.PointId
            $converted = @()
            if ($pointRead.Found) { $converted = @(ConvertTo-RestoreRecoveryPoint -Point $pointRead.Body) }
            if ($converted.Count -eq 1) {
                $normalized = $converted[0]
                if ($null -ne $selection) { $normalized = $normalized.PSObject.Copy(); $normalized.recoveryPoint = $selection.recoveryPoint }
                $plan['Point'] = $normalized.recoveryPoint
            }
            else { & $setReason 'retention' 'recovery-point-not-restorable' }
        }
        if ($null -ne $plan['Point']) {
            $tier = Get-DiskMember -InputObject $plan['Point'] -Name 'tier'
            if ($tier -is [string] -and $storeByTier.ContainsKey($tier)) { $plan['Store'] = $storeByTier[$tier] }
            else { & $setReason 'retention' 'tier-not-supported' }
        }
    }

    $disk = Get-DiskRead -Door Twin -Path $option.SourceDiskId
    $region = $null
    $proof = $false
    if (-not $disk.Found) { & $setReason 'region' 'source-disk-not-found'; & $setReason 'key-access' 'source-disk-not-found' }
    else {
        $region = Get-DiskMember -InputObject $disk.Body -Name 'location'
        $encryption = Get-DiskMember -InputObject (Get-DiskMember -InputObject $disk.Body -Name 'properties') -Name 'encryption'
        $encryptionType = Get-DiskMember -InputObject $encryption -Name 'type'
        $proof = $encryptionType -is [string] -and [string]::Equals($encryptionType, 'EncryptionAtRestWithPlatformKey', [System.StringComparison]::Ordinal) -and $null -eq (Get-DiskMember -InputObject $encryption -Name 'diskEncryptionSetId')
    }

    $role = Get-DiskRoleDefinition -GroupId $twinGroupId -SubscriptionId $twinSubscription
    if ($null -ne $role.Reason) { & $setReason 'role' $role.Reason }
    else {
        $plan['RoleId'] = $role.Id
        $plan['RoleAction'] = $role.Actions
    }

    $scope = @{ vault = $option.VaultId; source = $option.SourceDiskId; twin = $twinGroupId }
    $requirement = @($roleRequirement | ForEach-Object { @{ Scope = $scope[$_.Kind]; Action = $_.Action } })
    $entries = [System.Collections.Generic.List[object]]::new()
    if ($disk.Found) {
        $entries.Add(@{ Id = 'region'; SourceRegion = $region })
        $entries.Add(@{ Id = 'key-access'; Proof = $proof })
    }
    $entries.Add(@{ Id = 'target-group'; VaultId = $option.VaultId })
    $entries.Add(@{ Id = 'role'; Requirement = $requirement })
    $entries.Add(@{ Id = 'private-endpoint'; VaultId = $option.VaultId; Workload = 'disk' })
    $entries.Add(@{ Id = 'private-dns'; VaultId = $option.VaultId })
    foreach ($check in @((Test-RestorePreflight -Context $Context -Checks $entries.ToArray()).checks)) {
        $text = $(if ($check.state -ceq 'pass') { $null } else { [string]$check.reason })
        if ($text -ceq 'vault-id-invalid' -and $check.id -cin @('private-endpoint', 'private-dns')) {
            # The stage-module framework reads only a Recovery Services vault here, so the network of a Backup vault is read from the vault answer by the one reader of AzureBackupRest.
            $text = Get-BackupVaultNetworkReason -Vault $(if ($vaultRead.Found) { $vaultRead.Body } else { $null }) -Id $check.id
        }
        & $setReason $check.id $text
    }

    $verdict = $null
    if ($null -ne $normalized -and $null -ne $target -and $vaultRead.Found) {
        $verdict = Test-AzureBackupRestoreEligibility -Point $normalized -Vault $vaultRead.Body -Item @{ id = $plan['InstanceId'] } -Target $target -Options (Get-DiskEligibilityFact -Vault $vaultRead.Body -Target $target -SourceDisk $disk)
    }
    $refusal = Get-DiskRefusal -Target $target -Verdict $verdict
    foreach ($id in @('retention', 'region', 'target-group')) { if ($refusal.ContainsKey($id)) { & $setReason $id $refusal[$id] } }
    $wiringFinding.Clear()
    foreach ($finding in @(Get-DiskWiringFinding -Target $target -Selection $selection -Verdict $verdict)) { $wiringFinding.Add($finding) }

    $plan['Checks'] = @($checkOrder | ForEach-Object { ConvertTo-DiskCheck -Id $_ -Reason $reason[$_] })
    if ($refusal.ContainsKey('csr-constraint')) { $plan['Checks'] = @($plan['Checks']) + @(ConvertTo-DiskCheck -Id 'csr-constraint' -Reason $refusal['csr-constraint']) }
    $plan['Ready'] = @($plan['Checks'] | Where-Object { $_.state -ceq 'unavailable' }).Count -eq 0
    [pscustomobject]$plan
}

# ---- the restore ----
function Get-DiskResult {
    # The restore-provider-result result. The timings are objects and not strings, so that a missing one stays $null.
    param(
        [Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Check,
        [AllowNull()][object]$Point,
        [AllowNull()][object]$RequestedAt,
        [AllowNull()][object]$JobStartedAt,
        [AllowNull()][object]$JobCompletedAt,
        [AllowNull()][object]$DataReadyAt,
        [AllowEmptyCollection()][object[]]$RestoredRef = @(),
        [AllowEmptyCollection()][object[]]$CleanupRef = @(),
        [AllowEmptyCollection()][object[]]$Finding = @(),
        [AllowNull()][object]$Failure
    )
    $result = [ordered]@{
        provider       = [pscustomobject]@{ id = $providerId; version = $providerVersion; kind = $providerKind }
        recoveryPoint  = $Point
        requestedAt    = $RequestedAt
        jobStartedAt   = $JobStartedAt
        jobCompletedAt = $JobCompletedAt
        dataReadyAt    = $DataReadyAt
        restoredRefs   = @($RestoredRef)
        cleanupRefs    = @($CleanupRef)
    }
    if ($null -ne $Failure) { $result['failure'] = $Failure }
    $allFinding = @($wiringFinding) + @($Finding)
    if ($allFinding.Count -gt 0) { $result['findings'] = $allFinding }
    $result['preflight'] = [pscustomobject]@{ checks = @($Check) }
    $result['cost'] = [pscustomobject]@{}
    [pscustomobject]$result
}

function Get-DiskFailure {
    param([Parameter(Mandatory)][string]$Reason, [Parameter(Mandatory)][string]$Detail)
    [pscustomobject]@{ reason = $Reason; detail = $(if ($Detail.Length -gt 200) { $Detail.Substring(0, 200) } else { $Detail }) }
}

function Get-DiskRefusalReason {
    # The reason that a refusal of the service stands for: 401 and 403 are the role, 404 the target group, any other status an engine error.
    param([AllowNull()][object]$Status)
    if ($Status -is [int] -and $refusalReason.ContainsKey($Status)) { return $refusalReason[$Status] }
    'engine-error'
}

function Get-DiskRestoreBody {
    # unverified: the member names are those of Learn's how-to for managed disks (the quote of 2026-11-09 only names the source disk id and the policy's snapshot group).
    param([Parameter(Mandatory)][pscustomobject]$Plan, [Parameter(Mandatory)][string]$TargetId)
    $region = [string]$Context.Twin.Region
    [ordered]@{
        objectType          = 'AzureBackupRecoveryPointBasedRestoreRequest'
        sourceDataStoreType = $Plan.Store
        restoreTargetInfo   = [ordered]@{
            objectType     = 'RestoreTargetInfo'
            recoveryOption = $restoreOption
            restoreLocation = $region
            datasourceInfo = [ordered]@{
                objectType       = 'Datasource'
                resourceID       = $TargetId
                resourceName     = $Plan.Option.TargetDiskName
                resourceType     = $datasourceType
                resourceLocation = $region
                datasourceType   = $datasourceType
            }
        }
        recoveryPointId     = $Plan.PointName
    }
}

function Find-DiskRestoreJob {
    # The restore job of this instance that started at or after the request: the list is read by Get-AzureBackupJob (a body only, so no header names the job) and each
    # candidate is read once more, because the normalized job holds no instance id. A bounded loop of its own; two candidates are not adopted. Every read here follows
    # the restore request, so a throttle of it is waited out in place and never leaves the call.
    param([Parameter(Mandatory)][pscustomobject]$Plan, [Parameter(Mandatory)][datetime]$RequestedAt, [Parameter(Mandatory)][datetime]$Deadline)
    $vault = $Plan.Option.VaultId
    $since = $RequestedAt
    for ($attempt = 1; $attempt -le $jobFindAttempts; $attempt++) {
        $own = [System.Collections.Generic.List[object]]::new()
        foreach ($candidate in @(Invoke-AcceptedRestoreRead -Context $Context -ScriptBlock { Get-AzureBackupJob -Context $Context -VaultId $vault -Since $since | Select-Object -First $jobCandidateLimit })) {
            if ($candidate.name -isnot [string]) { continue }
            $jobPath = "$vault/jobs/$($candidate.name)"
            $read = @(Invoke-AcceptedRestoreRead -Context $Context -ScriptBlock { Invoke-AzureBackupRest -Context $Context -Method 'GET' -Path $jobPath })
            $properties = Get-DiskMember -InputObject $(if ($read.Count -gt 0) { $read[0] } else { $null }) -Name 'properties'
            $instance = Get-DiskMember -InputObject $properties -Name 'backupInstanceId'
            $category = Get-DiskMember -InputObject $properties -Name 'operationCategory'
            if ($instance -is [string] -and [string]::Equals($instance, $Plan.InstanceId, [System.StringComparison]::OrdinalIgnoreCase) -and $category -is [string] -and [string]::Equals($category, 'Restore', [System.StringComparison]::Ordinal)) { $own.Add($candidate) }
        }
        if ($own.Count -eq 1) { return [pscustomobject]@{ Job = $own[0]; Ambiguous = $false } }
        if ($own.Count -gt 1) { return [pscustomobject]@{ Job = $null; Ambiguous = $true } }
        if ([datetime]::UtcNow.AddSeconds($jobFindWaitSeconds) -ge $Deadline) { break }
        Start-Sleep -Seconds $jobFindWaitSeconds
    }
    [pscustomobject]@{ Job = $null; Ambiguous = $false }
}

function Invoke-DiskAttribution {
    # A call that ends before its disk is tagged leaves a disk that the Backup service made and that no handler may remove: the handler of the kind proves a disk by the tag of the run only. When everything says that this call made the disk, the whole map of the run is written to it, as it is when the restore completes, so that the executor can remove it: the disk of
    # the name that the call chose is there, its properties.timeCreated is at or after the instant that the call recorded before the restore request, no machine holds it, and it carries no tag of another
    # run. Any condition that fails writes nothing (the executor then runs as it did before). The reads and the write use a copy of the context with a fresh deadline, as the executor does for a cleanup,
    # because the deadline of the call may have passed; whatever fails here is recorded in State and never stops the cleanup that follows.
    # unverified: the clock of the service against the clock of this machine; a service that is behind by more than the time between the instant recorded and the creation of the disk is read as "older than the request".
    param([Parameter(Mandatory)][string]$TargetId, [Parameter(Mandatory)][datetime]$SentAt, [Parameter(Mandatory)][hashtable]$State)
    try {
        $fresh = Get-ScanCleanupContext -Context $Context -BudgetSeconds $attributionBudgetSeconds
        $read = $null
        try { $read = Invoke-TwinResourceRest -Context $fresh -Method 'GET' -Path $TargetId }
        catch {
            if ($_.FullyQualifiedErrorId -ceq 'ScanAzRestFailed' -and $_.Exception.StatusCode -eq 404) { return }
            throw
        }
        $made = ConvertTo-DiskUtcInstant -Value (Get-DiskMember -InputObject (Get-DiskMember -InputObject $read -Name 'properties') -Name 'timeCreated')
        if ($null -eq $made -or $made -lt $SentAt.ToUniversalTime()) { return }
        $holder = Get-DiskMember -InputObject $read -Name 'managedBy'
        if ($null -ne $holder -and ($holder -isnot [string] -or $holder.Length -gt 0)) { return }
        $mark = Get-DiskMember -InputObject (Get-DiskMember -InputObject $read -Name 'tags') -Name 'drillId'
        if ($null -ne $mark) { return }
        [void](Invoke-TwinResourceRest -Context $fresh -Method 'PATCH' -Path $TargetId -Body @{ tags = (Get-DiskRunTag) })
    }
    catch { $State['AttributionFailure'] = $_.Exception.GetType().Name }
}

function Invoke-DiskRestore {
    # The whole call after a pre-flight that passed. It returns the restore-provider-result result and sets State.Completed only when the restore is complete and the disk is tagged.
    param([Parameter(Mandatory)][pscustomobject]$Plan, [Parameter(Mandatory)][datetime]$Deadline, [Parameter(Mandatory)][hashtable]$State)
    $option = $Plan.Option
    $twinGroupId = '/subscriptions/{0}/resourceGroups/{1}' -f $Context.Twin.SubscriptionId, $Context.Twin.ResourceGroup
    $targetId = "$twinGroupId/providers/Microsoft.Compute/disks/$($option.TargetDiskName)"
    $point = $Plan.Point
    $pointId = [string](Get-DiskMember -InputObject $point -Name 'id')
    $refer = { [pscustomobject]@{ kind = 'disk'; shape = 'vm-disk'; resourceId = $targetId; restorePointId = $pointId; sourceVaultId = $option.VaultId } }

    # a second call of the same run: the disk of the run is there, tagged and unattached, so it is adopted and nothing is created twice
    $existing = Get-DiskRead -Door Twin -Path $targetId
    if ($existing.Found) {
        $tags = Get-DiskMember -InputObject $existing.Body -Name 'tags'
        $tagged = $null -ne $tags -and $null -ne $tags.PSObject.Properties['drillId'] -and $tags.PSObject.Properties['drillId'].Value -is [string] -and [string]::Equals($tags.PSObject.Properties['drillId'].Value, [string]$Context.RunId, [System.StringComparison]::Ordinal)
        $holder = Get-DiskMember -InputObject $existing.Body -Name 'managedBy'
        if (-not $tagged -or ($null -ne $holder -and ($holder -isnot [string] -or $holder.Length -gt 0))) {
            return (Get-DiskResult -Check $Plan.Checks -Point $null -RequestedAt $null -JobStartedAt $null -JobCompletedAt $null -DataReadyAt $null -Failure (Get-DiskFailure -Reason 'customer-config' -Detail 'a disk of that name is in the twin group and is not a disk of this run'))
        }
        $State['Ref'] = Add-RestoreCleanupRef -Context $Context -Kind 'disk' -ResourceId $targetId
        $State['Completed'] = $true
        return (Get-DiskResult -Check $Plan.Checks -Point $point -RequestedAt $null -JobStartedAt $null -JobCompletedAt $null -DataReadyAt $null -RestoredRef @(& $refer) -CleanupRef @($State['Ref']))
    }

    $restoreBody = Get-DiskRestoreBody -Plan $Plan -TargetId $targetId
    $validateBody = [ordered]@{ objectType = 'ValidateRestoreRequestObject'; restoreRequestObject = $restoreBody }
    # The role of the vault's identity takes up to 15 minutes to work, and the helper asks this probe until it passes: a validate-restore that the service refuses
    # with 401 or 403 is "not yet". The helper reads a probe that throws as "not yet" too, which would swallow a throttle or the deadline, so any other refusal stops the
    # wait: the status is kept in State.ValidateReason, any other error in State.ProbeError, and the script block that the helper runs next ends the call with it.
    $probe = {
        $State['ValidateAttempts'] = 1 + $State['ValidateAttempts']
        try { [void](Invoke-AzureBackupRest -Context $Context -Method 'POST' -Path "$($Plan.InstanceId)/validateRestore" -Body $validateBody) }
        catch {
            $failed = $_
            if ($failed.FullyQualifiedErrorId -ceq 'ScanAzRestFailed') {
                $status = $failed.Exception.StatusCode
                $word = Get-DiskRefusalReason -Status $status
                if ($word -ceq 'role') { return $false }
                $State['ValidateReason'] = $word
                $State['ValidateStatus'] = $status
            }
            else { $State['ProbeError'] = $failed }
            return $true
        }
        $true
    }
    # the role exactly as the pre-flight read it, the same id and every one of its actions: the helper judges what it is told, the assignment grants what was read
    $roleDefinition = @{ Id = $Plan.RoleId; Actions = $Plan.RoleAction }
    $State['Point'] = $point
    $work = {
        if ($null -ne $State['ProbeError']) { throw $State['ProbeError'] }
        if ($null -ne $State['ValidateReason']) {
            $State['Result'] = Get-DiskResult -Check $Plan.Checks -Point $null -RequestedAt $null -JobStartedAt $null -JobCompletedAt $null -DataReadyAt $null -Failure (Get-DiskFailure -Reason $State['ValidateReason'] -Detail "validate-restore was refused with the status $($State['ValidateStatus'])")
            return
        }
        # a result that fails after the ref was recorded: the point and the request (both null until the service accepted the request) and, once a job is known, its start (and its end when it completed)
        $partial = {
            param($Reason, $Detail, $Job)
            $accepted = $null -ne $State['Requested']
            $started = $(if ($null -ne $Job) { ConvertTo-IsoUtc -Value $Job.startTime } else { $null })
            $finished = $(if ($null -ne $Job -and $Job.status -cin @('Completed', 'CompletedWithWarnings')) { ConvertTo-IsoUtc -Value $Job.endTime } else { $null })
            Get-DiskResult -Check $Plan.Checks -Point $(if ($accepted) { $point } else { $null }) -RequestedAt $State['Requested'] -JobStartedAt $started -JobCompletedAt $finished -DataReadyAt $null -CleanupRef @($State['Ref']) -Failure (Get-DiskFailure -Reason $Reason -Detail $Detail)
        }
        # the ref is recorded BEFORE the request, so that a request that times out after it made the disk is still removed
        $State['Ref'] = Add-RestoreCleanupRef -Context $Context -Kind 'disk' -ResourceId $targetId
        $requested = [datetime]::UtcNow
        # the instant is kept for the finally: a disk that the service made after it is the call's to attribute to the run when the call ends before it tags the disk
        $State['Sent'] = $requested
        try { [void](Invoke-AzureBackupRest -Context $Context -Method 'POST' -Path "$($Plan.InstanceId)/restore" -Body $restoreBody) }
        catch {
            # a refusal that proves that the service did not take the request leaves nothing to attribute; a failure that proves nothing (no status, a 5xx) may have followed a disk that was made
            if (Test-RestoreRequestRefused -ErrorRecord $_) { $State['Sent'] = $null }
            if ($_.FullyQualifiedErrorId -cne 'ScanAzRestFailed') { throw }
            $State['Result'] = & $partial (Get-DiskRefusalReason -Status $_.Exception.StatusCode) "the restore request was refused with the status $($_.Exception.StatusCode)" $null
            return
        }
        $State['Requested'] = ConvertTo-IsoUtc -Value $requested
        $found = Find-DiskRestoreJob -Plan $Plan -RequestedAt $requested -Deadline $Deadline
        if ($found.Ambiguous) { $State['Result'] = & $partial 'engine-error' 'two restore jobs of the instance started after the request, so none was adopted' $null; return }
        if ($null -eq $found.Job) { $State['Result'] = & $partial 'timeout' 'no restore job of the instance was listed before the deadline' $null; return }
        $minutes = [math]::Max(0.0, ($Deadline - [datetime]::UtcNow).TotalMinutes)
        $job = Wait-AzureBackupJob -Context $Context -VaultId $option.VaultId -JobId $found.Job.name -TimeoutMinutes $minutes -PollIntervalSeconds $jobPollSeconds -MaxIntervalSeconds $jobPollMaxSeconds -WaitOutThrottle
        if ($job.timedOut) { $State['Result'] = & $partial 'timeout' "the restore job $($found.Job.name) did not end before the deadline" $job; return }
        $status = [string]$job.status
        $isDone = [string]::Equals($status, 'Completed', [System.StringComparison]::Ordinal) -or [string]::Equals($status, 'CompletedWithWarnings', [System.StringComparison]::Ordinal)
        if (-not $isDone) {
            $code = $(if ($null -ne $job.errorCode) { " with the code $($job.errorCode)" } else { '' })
            $State['Result'] = & $partial 'engine-error' "the restore job $($found.Job.name) ended $status$code" $job
            return
        }
        if (-not (Get-DiskRead -Door Twin -Path $targetId).Found) { $State['Result'] = & $partial 'engine-error' "the restore job $($found.Job.name) ended $status and the disk is not in the twin group" $job; return }
        # the service creates the disk without tags, so the disk is tagged by writing the disk itself (the whole map of Get-ForgeRunTag); until it is tagged the handler of the kind will not remove it
        $tag = Get-DiskRunTag
        try { [void](Invoke-TwinResourceRest -Context $Context -Method 'PATCH' -Path $targetId -Body @{ tags = $tag }) }
        catch {
            if ($_.FullyQualifiedErrorId -cne 'ScanAzRestFailed') { throw }
            $State['Result'] = & $partial 'engine-error' "the restored disk could not be tagged (status $($_.Exception.StatusCode))" $job
            return
        }
        $finding = @()
        if ([string]::Equals($status, 'CompletedWithWarnings', [System.StringComparison]::Ordinal)) {
            $finding = @([pscustomobject]@{ id = $warningFinding.id; severity = $warningFinding.severity; category = $warningFinding.category; title = "The restore job $($found.Job.name) ended CompletedWithWarnings."; resourceRef = $targetId })
        }
        $ended = ConvertTo-IsoUtc -Value $job.endTime
        $State['Completed'] = $true
        $State['Result'] = Get-DiskResult -Check $Plan.Checks -Point $point -RequestedAt $State['Requested'] -JobStartedAt (ConvertTo-IsoUtc -Value $job.startTime) -JobCompletedAt $ended -DataReadyAt $ended -RestoredRef @(& $refer) -CleanupRef @($State['Ref']) -Finding $finding
    }
    $grant = Invoke-WithRestoreRole -PrincipalId $Plan.PrincipalId -Scope $twinGroupId -RoleDefinition $roleDefinition -PropagationBudgetSeconds $option.BudgetSeconds -Probe $probe -DeadlineUtc $Deadline -Context $Context -ScriptBlock $work
    if ($grant.State -cne 'completed') {
        return (Get-DiskResult -Check $Plan.Checks -Point $null -RequestedAt $null -JobStartedAt $null -JobCompletedAt $null -DataReadyAt $null -Failure (Get-DiskFailure -Reason ([string]$grant.Reason) -Detail ([string]$grant.Detail)))
    }
    $State['Result']
}

# ---- the entrypoint ----
if ($Preflight) { return [pscustomobject]@{ checks = (Resolve-DiskPlan).Checks } }

$firstOwnRef = @($Context.Restore.CleanupRefs).Count
$state = @{ Completed = $false; Checks = @(); Point = $null; Requested = $null; Ref = $null; Result = $null; ValidateAttempts = 0; ValidateReason = $null; ValidateStatus = $null; ProbeError = $null; Sent = $null; AttributionFailure = $null }
$callResult = $null
try {
    $plan = Resolve-DiskPlan
    $state['Checks'] = $plan.Checks
    if ($plan.Ready) {
        # The effective deadline is the earlier of the context's and now plus timeoutMinutes; a running job is never cancelled.
        $deadline = [datetime]::UtcNow.AddMinutes($plan.Option.TimeoutMinutes)
        $contextDeadline = Get-DiskMember -InputObject $Context -Name 'DeadlineUtc'
        if ($null -ne $contextDeadline -and ([datetime]$contextDeadline).ToUniversalTime() -lt $deadline) { $deadline = ([datetime]$contextDeadline).ToUniversalTime() }
        $callResult = Invoke-DiskRestore -Plan $plan -Deadline $deadline -State $state
    }
    else { $callResult = Get-DiskResult -Check $plan.Checks -Point $null -RequestedAt $null -JobStartedAt $null -JobCompletedAt $null -DataReadyAt $null }
}
catch {
    # the deadline passed inside a call: the only error that this provider turns into a result (a throttle, a refusal of a door and every other error are not caught)
    if ($_.FullyQualifiedErrorId -cne 'ScanDeadlineExceeded') { throw }
    $accepted = $null -ne $state['Requested']
    $callResult = Get-DiskResult -Check $state['Checks'] -Point $(if ($accepted) { $state['Point'] } else { $null }) -RequestedAt $state['Requested'] -JobStartedAt $null -JobCompletedAt $null -DataReadyAt $null -CleanupRef @($state['Ref'] | Where-Object { $null -ne $_ }) -Failure (Get-DiskFailure -Reason 'timeout' -Detail 'the deadline of the call passed')
}
finally {
    # A call that did not complete removes what it created (the refs that are new since the call began); a complete restore hands its disk over to the cleanup of the driver. A disk that the service made
    # after the request and that the call did not tag is attributed to the run first, so that the executor can prove it.
    if (-not $state['Completed']) {
        if ($null -ne $state['Sent'] -and $null -ne $state['Ref']) { Invoke-DiskAttribution -TargetId ([string]$state['Ref'].resourceId) -SentAt $state['Sent'] -State $state }
        $created = @(@($Context.Restore.CleanupRefs) | Select-Object -Skip $firstOwnRef)
        if ($created.Count -gt 0) { [void](Invoke-RestoreCleanup -CleanupRefs $created -Context $Context) }
    }
}
$callResult
