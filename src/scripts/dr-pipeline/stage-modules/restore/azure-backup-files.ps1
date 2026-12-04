#Requires -Version 7.4

# Restore provider azure-backup-files: restores an Azure Files recovery point of a Recovery Services vault into a NEW folder, named from the run id, of a
# NEW file share of a run-scoped storage account in the twin group. Azure Backup stays the data plane: Forge conducts, measures and cleans up. Every shape in this file
# rests on documentation only (Learn, read 2026-11-09): no Azure Files item was available to read, so nothing here has been seen to work against Azure and no
# document may say that a Files restore was validated live.
#
# The call, in order: the pre-flight reads (never a write); the ref of the run-scoped target account is recorded BEFORE the account is created (kind storage-account, handled by the cleanup handlers of the stage-module framework); the account is created in the VAULT's region with the whole run tag and the staging profile, and a share in it; the one restore request (AlternateLocation, the
# whole share or the items, the conflict option Skip and never Overwrite, a folder named from the run id) is sent; the job is found by listing and polled to its end, never
# cancelled. The call assigns no role: the operator's own rights are the role pre-flight. A call that does not complete removes, through Invoke-RestoreCleanup in
# finally, everything it created; a complete restore hands the ref of the account over (cleanupRefs) for the end-of-drill cleanup of the driver.
#
# Two rules of this provider. An account that the run made earlier (the call finds it, tagged with the run) is recorded and handed over as before, but a call that fails never
# removes it: only what the call created is removed. The restore request of a second call is sent again on purpose (the conflict option is Skip, so it is harmless to files that are there) and the
# provider has no lease. (Second) After the request, a throttle of a read of the Recovery Services vault (the list of the jobs, the read of each candidate, the poll) is waited out in place and never
# leaves the call, so that a retry of the item does not send the request again; the request itself is not wrapped.
#
# Options read (each with a literal key): sourceStorageAccountId (required), shareName (required: the share to restore, which is also the name of the new share), items
# (optional, at most 99 objects {path, type} with type File or Directory: an item-level restore, snapshot tier only), stagingProfile (closed by default, or shared-key),
# index (the position of the share in a batch, 0 to 499, default 0: it is the index of the name of the target account), vaultId (a Recovery Services vault, required only when no point
# is named: the provider finds the protected item of the share in it, lists its points and chooses one; an empty text is no vault at all, as in the other three providers; it declares no propagationBudgetSeconds, it assigns no role),
# recoveryPoint (the whole object: id, or the choice of a point by selection, tierPreference and at, which Get-FilesPointChoice reads together with the manifest) and timeoutMinutes
# (default 360). The recovery point comes from Context.Restore.RecoveryPoint or from Options.recoveryPoint.id; the vault is the one that its id names.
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

# ---- constants: one block, so that a descriptor, a test and the report read the same words ----
$providerId = 'azure-backup-files'
$providerKind = 'native'
$providerVersion = '1.0.0'
$defaultTimeoutMinutes = 360
$maxItems = 99
$maxRestoresPerDay = 20
# The conflict option of the restore request: Skip, in one place, and never Overwrite.
$conflictOption = 'Skip'
# The two readings of targetDetails.targetResourceId: the how-to pages say the target storage account (used here), the REST reference says the target file share.
# The member name holds the share name in both. unverified: Learn words it both ways and no restore of Azure Files has been seen to work.
$targetResourceReading = 'storage-account'
$shareQuotaGiB = 5120
$accountPrefix = 'rsf'
$accountPollSeconds = 5
$jobPollSeconds = 5.0
$jobPollMaxSeconds = 60.0
$jobFindAttempts = 12
$jobFindWaitSeconds = 5
$jobCandidateLimit = 25
# A snapshot-tier point can be restored whole or by item; a vault-tier point only whole; any other tier word (IASnapshotRP maps to unknown) fails closed.
$wholeShareTier = @('snapshot', 'vault')
$itemTier = 'snapshot'
# unverified: what a refused restore request answers; any other status is an engine error
$refusalReason = @{ 401 = 'role'; 403 = 'role' }
# The findings of this provider: id, severity and category.
$warningFinding = @{ id = 'restore-completed-with-warnings'; severity = 'medium'; category = 'recovery' }
# The staging profile (the one shape, pinned here by a test): what the run-scoped target account is created with.
$stagingProfileProperty = @{
    'closed'     = @{ allowSharedKeyAccess = $false; defaultAction = 'Deny'; bypass = 'AzureServices'; publicNetworkAccess = 'Enabled' }
    'shared-key' = @{ allowSharedKeyAccess = $true; defaultAction = 'Deny'; bypass = 'AzureServices'; publicNetworkAccess = 'Enabled' }
}
# The Azure actions of the role pre-flight, one pair of a scope kind and an action each: vault (the Recovery Services vault), source (the source storage account) and twin
# (the twin group, where the target account and its share are made). They are the actions that the calls below need from the operator.
$roleRequirement = @(
    @{ Kind = 'vault'; Action = @('Microsoft.RecoveryServices/Vaults/read', 'Microsoft.RecoveryServices/Vaults/backupJobs/read', 'Microsoft.RecoveryServices/Vaults/backupProtectedItems/read', 'Microsoft.RecoveryServices/Vaults/backupFabrics/protectionContainers/protectedItems/read', 'Microsoft.RecoveryServices/Vaults/backupFabrics/protectionContainers/protectedItems/recoveryPoints/read', 'Microsoft.RecoveryServices/Vaults/backupFabrics/protectionContainers/protectedItems/recoveryPoints/restore/action') }
    @{ Kind = 'source'; Action = @('Microsoft.Storage/storageAccounts/read') }
    @{ Kind = 'twin'; Action = @('Microsoft.Storage/storageAccounts/read', 'Microsoft.Storage/storageAccounts/write', 'Microsoft.Storage/storageAccounts/fileServices/shares/read', 'Microsoft.Storage/storageAccounts/fileServices/shares/write') }
)
# The order in which the checks are reported: the first one that is unavailable names the reason of the result.
$checkOrder = @('customer-config', 'retention', 'region', 'target-group', 'role', 'quota', 'private-endpoint', 'private-dns')
# What a check says when the vault is not known, so that the checks that need it cannot pass.
$dependsOnVault = @('region', 'role', 'quota', 'private-endpoint', 'private-dns')
# What the wiring (the target, the selection and the eligibility) added to the result: its findings come before those of the provider. The check
# csr-constraint is not in the order above: it is appended only when it is unavailable, so the fixed list stays.
$wiringFinding = [System.Collections.Generic.List[object]]::new()
$targetRefusalToken = @{ 'csr-constraint' = 'subscription-unknown'; 'target-group' = 'target-group-unknown'; 'region' = 'region-unknown' }

# ---- small readers ----
function Get-FilesMember {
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

function Get-FilesList {
    # The items of a member that is a list: they come out one by one, so that @(Get-FilesList ...) is a flat array, and an absent member gives none.
    param([AllowNull()][object]$InputObject, [Parameter(Mandatory)][string]$Name)
    $value = Get-FilesMember -InputObject $InputObject -Name $Name
    if ($null -ne $value) { $value }
}

function ConvertTo-IsoUtc {
    param([AllowNull()][object]$Value)
    if ($null -eq $Value) { return $null }
    ([datetime]$Value).ToUniversalTime().ToString("yyyy-MM-dd'T'HH:mm:ss.fff'Z'", [System.Globalization.CultureInfo]::InvariantCulture)
}

function Get-FilesIdPart {
    # The parts of /subscriptions/<guid>/resourceGroups/<group>/providers/<namespace>/<type>/<name>, or $null; letter case is ignored, as Azure does.
    param([AllowNull()][object]$Id, [Parameter(Mandatory)][string]$Type)
    if ($Id -isnot [string]) { return $null }
    $pattern = '\A/subscriptions/(?<subscription>[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12})/resourceGroups/(?<group>[A-Za-z0-9._-]{1,90})/providers/' + [regex]::Escape($Type) + '/(?<name>[A-Za-z0-9._-]{1,80})\z'
    $match = [regex]::Match($Id, $pattern, [System.Text.RegularExpressions.RegexOptions]::IgnoreCase -bor [System.Text.RegularExpressions.RegexOptions]::CultureInvariant)
    if (-not $match.Success) { return $null }
    [pscustomobject]@{ Subscription = $match.Groups['subscription'].Value; Group = $match.Groups['group'].Value; Name = $match.Groups['name'].Value }
}

function Get-FilesRead {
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

# ---- the options ----
function Get-FilesItem {
    # The items of the options as a list of {Path, Type}, or $null when one of them is not an object with a text path and the type File or Directory.
    param([AllowNull()][object]$Items)
    $list = [System.Collections.Generic.List[object]]::new()
    foreach ($entry in @($Items)) {
        $path = Get-FilesMember -InputObject $entry -Name 'path'
        $type = Get-FilesMember -InputObject $entry -Name 'type'
        if ($path -isnot [string] -or $path.Length -eq 0 -or $path.Length -gt 1024 -or [regex]::IsMatch($path, '[\x00-\x1F\x7F]')) { return $null }
        if ($type -isnot [string] -or ($type -cne 'File' -and $type -cne 'Directory')) { return $null }
        $list.Add([pscustomobject]@{ Path = $path; Type = $type })
    }
    , $list.ToArray()
}

function Get-FilesOption {
    # The options as {Problem, ...}: Problem is a token that names the option that is wrong (the reason of a customer-config check), or $null.
    $result = [ordered]@{ Problem = $null; SourceAccountId = $Options['sourceStorageAccountId']; ShareName = $Options['shareName']; Item = @(); StagingProfile = 'closed'; PointId = $null; TimeoutMinutes = $defaultTimeoutMinutes; Index = 0; VaultId = $Options['vaultId']; Selection = $null; TierPreference = $null; At = $null }
    $items = $Options['items']
    $stagingName = $Options['stagingProfile']
    $point = $Options['recoveryPoint']
    $timeout = $Options['timeoutMinutes']
    $index = $Options['index']
    if ($null -eq (Get-FilesIdPart -Id $result['SourceAccountId'] -Type 'Microsoft.Storage/storageAccounts')) { $result['Problem'] = 'source-account-id-invalid'; return [pscustomobject]$result }
    if ($result['ShareName'] -isnot [string] -or -not [regex]::IsMatch($result['ShareName'], '\A[a-z0-9](?:[a-z0-9]|-(?!-)){1,61}[a-z0-9]\z', [System.Text.RegularExpressions.RegexOptions]::CultureInvariant)) { $result['Problem'] = 'share-name-invalid'; return [pscustomobject]$result }
    # an absent vault is $null or an empty text, as in Disk, VM and Blob: an empty text is read as no vault at all, so it is no id to judge, it answers vault-id-missing when no point is named
    # below, and it gives way to the vault of a named point; a text of white space only is an id and is judged next
    if ($result['VaultId'] -is [string] -and $result['VaultId'].Length -eq 0) { $result['VaultId'] = $null }
    # the vault of a restore with no named point: optional, and when it is given it is the id of a Recovery Services vault
    if ($null -ne $result['VaultId'] -and $null -eq (Get-FilesIdPart -Id $result['VaultId'] -Type 'Microsoft.RecoveryServices/vaults')) { $result['Problem'] = 'vault-id-invalid'; return [pscustomobject]$result }
    # the position of the share in a batch (0 to 499): it is the index of the name of the run-scoped target account
    if ($null -ne $index) {
        if (($index -isnot [int] -and $index -isnot [long]) -or $index -lt 0 -or $index -gt 499) { $result['Problem'] = 'index-invalid'; return [pscustomobject]$result }
        $result['Index'] = [int]$index
    }
    if ($null -ne $items) {
        if ($items -is [string] -or $items -is [System.Collections.IDictionary]) { $result['Problem'] = 'items-invalid'; return [pscustomobject]$result }
        if (@($items).Count -gt $maxItems) { $result['Problem'] = 'items-too-many'; return [pscustomobject]$result }
        $parsed = Get-FilesItem -Items $items
        if ($null -eq $parsed) { $result['Problem'] = 'items-invalid'; return [pscustomobject]$result }
        $result['Item'] = @($parsed)
    }
    if ($null -ne $stagingName) {
        if ($stagingName -isnot [string] -or -not $stagingProfileProperty.ContainsKey($stagingName)) { $result['Problem'] = 'staging-profile-invalid'; return [pscustomobject]$result }
        $result['StagingProfile'] = $stagingName
    }
    if ($null -ne $timeout) {
        if (($timeout -isnot [int] -and $timeout -isnot [long]) -or $timeout -lt 1 -or $timeout -gt 1440) { $result['Problem'] = 'timeout-minutes-invalid'; return [pscustomobject]$result }
        $result['TimeoutMinutes'] = [int]$timeout
    }
    $pointId = $(if ($null -ne $point) { Get-FilesMember -InputObject $point -Name 'id' } else { $null })
    $given = Get-FilesMember -InputObject (Get-FilesMember -InputObject $Context -Name 'Restore') -Name 'RecoveryPoint'
    if ($null -eq $pointId -and $null -ne $given) { $pointId = Get-FilesMember -InputObject $given -Name 'id' }
    $result['PointId'] = $pointId
    # a point that nobody named is chosen from the points of the protected item, which is found in the vault: so the vault is needed then
    if ($null -eq $pointId -and $null -eq $result['VaultId']) { $result['Problem'] = 'vault-id-missing'; return [pscustomobject]$result }
    # the choice of a point, in the words of spec.restore.recoveryPoint; Get-FilesPointChoice checks them and reads the manifest for a member that is not given here
    $result['Selection'] = Get-FilesMember -InputObject $point -Name 'selection'
    $result['TierPreference'] = Get-FilesMember -InputObject $point -Name 'tierPreference'
    $result['At'] = Get-FilesMember -InputObject $point -Name 'at'
    [pscustomobject]$result
}

# ---- the wiring: the choice of the point, the target and the eligibility ----
function Get-FilesPointChoice {
    # The choice of the point: the members of options.recoveryPoint first, and for a member that they do not give the portable preference of the manifest
    # (spec.restore.recoveryPoint, read only), in the words of Get-AzureBackupRestoreTarget: a tierPreference of vault is vault-only, any other or none is
    # snapshot-first. Returns {Reason, TargetOption, UseAt, At}; Reason is $null unless a word or an instant is not valid.
    param([Parameter(Mandatory)][pscustomobject]$Option)
    $selection = $Option.Selection
    $tier = $Option.TierPreference
    $at = $Option.At
    $manifest = Get-FilesMember -InputObject (Get-FilesMember -InputObject (Get-FilesMember -InputObject (Get-FilesMember -InputObject $Context -Name 'Manifest') -Name 'spec') -Name 'restore') -Name 'recoveryPoint'
    if ($null -ne $manifest) {
        if ($null -eq $selection) { $selection = Get-FilesMember -InputObject $manifest -Name 'selection' }
        if ($null -eq $tier) { $tier = Get-FilesMember -InputObject $manifest -Name 'tierPreference' }
        if ($null -eq $at) { $at = Get-FilesMember -InputObject $manifest -Name 'at' }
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

function Find-FilesItem {
    # The protected item of the share in the vault, by listing the protected items of the Azure Storage workload (at most 20 pages) and matching the source account and the friendly
    # name of the share. The id of an item does not follow from the share name alone. Returns {Reason, ItemId}.
    param([Parameter(Mandatory)][pscustomobject]$Option)
    try { $page = Get-RestPagedItem -Context $Context -Door 'Backup' -Path ($Option.VaultId + '/backupProtectedItems') -UriParameter @{ '$filter' = "backupManagementType eq 'AzureStorage'" } }
    catch {
        if ($_.FullyQualifiedErrorId -ceq 'AzureBackupListIncomplete') { return [pscustomobject]@{ Reason = 'protected-item-list-incomplete'; ItemId = $null } }
        if ($_.FullyQualifiedErrorId -ceq 'ScanAzRestFailed' -and $_.Exception.StatusCode -eq 404) { return [pscustomobject]@{ Reason = 'protected-item-not-found'; ItemId = $null } }
        throw
    }
    foreach ($entry in @($page.Item)) {
        $properties = Get-FilesMember -InputObject $entry -Name 'properties'
        $source = Get-FilesMember -InputObject $properties -Name 'sourceResourceId'
        $share = Get-FilesMember -InputObject $properties -Name 'friendlyName'
        $id = Get-FilesMember -InputObject $entry -Name 'id'
        $ofAccount = $source -is [string] -and ($source.Equals($Option.SourceAccountId, [System.StringComparison]::OrdinalIgnoreCase) -or $source.StartsWith($Option.SourceAccountId + '/', [System.StringComparison]::OrdinalIgnoreCase))
        if ($id -is [string] -and $ofAccount -and $share -is [string] -and $share.Equals($Option.ShareName, [System.StringComparison]::OrdinalIgnoreCase)) { return [pscustomobject]@{ Reason = $null; ItemId = $id } }
    }
    [pscustomobject]@{ Reason = 'protected-item-not-found'; ItemId = $null }
}

function Get-FilesPointList {
    # The recovery points of the protected item, page after page through the shared pager and normalized: the same shape in each provider. Returns {Reason, Point}:
    # Reason is $null for a complete list (an empty list is complete), protected-item-not-found when the vault has no such item and recovery-point-list-incomplete when the pager
    # could not finish.
    param([Parameter(Mandatory)][string]$ItemId)
    try { $page = Get-RestPagedItem -Context $Context -Door 'Backup' -Path ($ItemId + '/recoveryPoints') }
    catch {
        if ($_.FullyQualifiedErrorId -ceq 'AzureBackupListIncomplete') { return [pscustomobject]@{ Reason = 'recovery-point-list-incomplete'; Point = @() } }
        if ($_.FullyQualifiedErrorId -ceq 'ScanAzRestFailed' -and $_.Exception.StatusCode -eq 404) { return [pscustomobject]@{ Reason = 'protected-item-not-found'; Point = @() } }
        throw
    }
    [pscustomobject]@{ Reason = $null; Point = @(ConvertTo-RestoreRecoveryPoint -Point @($page.Item) | Where-Object { $_.kind -ceq 'files' }) }
}

function Get-FilesEligibilityFact {
    # The facts that Test-AzureBackupRestoreEligibility needs, and only for a restore into another subscription: the tenant of the vault (its own answer) and of the subscription of
    # the twin (one read; unverified: that the service answers tenantId there). A share has no other fact (no disk). A fact that cannot be read is left out, which is unknown, and
    # unknown fails closed. pairedRegion and the other booleans are never given.
    param([AllowNull()][object]$Vault, [Parameter(Mandatory)][object]$Target)
    $fact = @{}
    if ($Target.isolated -ne $true) { return $fact }
    $guid = '\A[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12}\z'
    $sourceTenant = Get-FilesMember -InputObject (Get-FilesMember -InputObject $Vault -Name 'identity') -Name 'tenantId'
    if ($sourceTenant -is [string] -and [regex]::IsMatch($sourceTenant, $guid)) { $fact['sourceTenantId'] = $sourceTenant }
    $subscription = $null
    try { $subscription = Invoke-TwinResourceRest -Context $Context -Method 'GET' -Path ('/subscriptions/' + [string]$Target.subscriptionId) }
    catch { if ($_.FullyQualifiedErrorId -cne 'ScanAzRestFailed' -or @(403, 404) -notcontains [int]$_.Exception.StatusCode) { throw } }
    $targetTenant = Get-FilesMember -InputObject $subscription -Name 'tenantId'
    if ($targetTenant -is [string] -and [regex]::IsMatch($targetTenant, $guid)) { $fact['targetTenantId'] = $targetTenant }
    $fact
}

function Get-FilesRefusal {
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

function Get-FilesWiringFinding {
    # The findings of the target, the selection and the eligibility, in that order. subnet-unresolved is left out: this provider makes no network.
    param([AllowNull()][object]$Target, [AllowNull()][object]$Selection, [AllowNull()][object]$Verdict)
    foreach ($source in @($Target, $Selection, $Verdict)) {
        if ($null -eq $source) { continue }
        foreach ($finding in @($source.findings)) { if ([string]$finding.id -cne 'subnet-unresolved') { $finding } }
    }
}

# ---- the plan: every read of the pre-flight and the checks that follow from them ----
function ConvertTo-FilesCheck {
    param([Parameter(Mandatory)][string]$Id, [AllowNull()][object]$Reason)
    $pass = $null -eq $Reason -or ($Reason -is [string] -and $Reason.Length -eq 0)
    [pscustomobject]@{ id = $Id; state = $(if ($pass) { 'pass' } else { 'unavailable' }); reason = $(if ($pass) { $null } else { [string]$Reason }) }
}

function Resolve-FilesPlan {
    $reason = [ordered]@{}
    foreach ($id in $checkOrder) { $reason[$id] = $null }
    $setReason = { param($Id, $Text) if ($null -eq $reason[$Id]) { $reason[$Id] = $Text } }
    $plan = [ordered]@{ Option = $null; Checks = @(); Ready = $false; VaultId = $null; Region = $null; ItemId = $null; PointId = $null; PointName = $null; Point = $null; Tier = $null; ItemLevel = $false }
    $option = Get-FilesOption
    $plan['Option'] = $option
    if ($null -ne $option.Problem) {
        & $setReason 'customer-config' $option.Problem
        $plan['Checks'] = @(ConvertTo-FilesCheck -Id 'customer-config' -Reason $reason['customer-config'])
        return [pscustomobject]$plan
    }
    $itemLevel = @($option.Item).Count -gt 0
    $plan['ItemLevel'] = $itemLevel
    $twinSubscription = [string]$Context.Twin.SubscriptionId
    $twinGroupId = '/subscriptions/{0}/resourceGroups/{1}' -f $twinSubscription, $Context.Twin.ResourceGroup

    # the point that nobody named is chosen from the points of the protected item: the item first, then the target (it says which tier may be read), then the list and
    # the selection; the point that was named is read below as it was built
    $choice = Get-FilesPointChoice -Option $option
    if ($null -ne $choice.Reason) { & $setReason 'customer-config' $choice.Reason }
    $target = $null
    $selection = $null
    $normalized = $null
    $vault = $null
    if ($null -eq $option.PointId -and $null -eq $choice.Reason) {
        $found = Find-FilesItem -Option $option
        if ($null -ne $found.Reason) { & $setReason 'retention' $found.Reason }
        else {
            $target = Get-AzureBackupRestoreTarget -Context $Context -Item @{ id = $found.ItemId } -Options $choice.TargetOption
            if ($target.available) {
                $list = Get-FilesPointList -ItemId $found.ItemId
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

    # the recovery point: from the context or from the options; its id names the vault and the backup item
    $pointMatch = $null
    if ($option.PointId -is [string]) {
        $pointMatch = [regex]::Match($option.PointId, '\A(?<item>(?<vault>/subscriptions/[A-Za-z0-9-]+/resourceGroups/[A-Za-z0-9._-]+/providers/Microsoft\.RecoveryServices/vaults/[A-Za-z0-9._-]+)/backupFabrics/[A-Za-z0-9._;-]+/protectionContainers/[A-Za-z0-9._;-]+/protectedItems/[A-Za-z0-9._;-]+)/recoveryPoints/(?<name>[A-Za-z0-9._;-]+)\z', [System.Text.RegularExpressions.RegexOptions]::IgnoreCase -bor [System.Text.RegularExpressions.RegexOptions]::CultureInvariant)
    }
    if ($null -eq $option.PointId) { & $setReason 'retention' 'no-recovery-point' }
    # an empty text is a named point that is not a point, and its word is recovery-point-not-of-vault in all four providers; any other text that is no point keeps recovery-point-invalid
    elseif ($option.PointId -is [string] -and $option.PointId.Length -eq 0) { & $setReason 'customer-config' 'recovery-point-not-of-vault' }
    elseif ($null -eq $pointMatch -or -not $pointMatch.Success) { & $setReason 'customer-config' 'recovery-point-invalid' }
    elseif ($null -ne $option.VaultId -and -not $pointMatch.Groups['vault'].Value.Equals($option.VaultId, [System.StringComparison]::OrdinalIgnoreCase)) { & $setReason 'customer-config' 'recovery-point-not-of-vault' }
    else {
        $plan['PointId'] = $option.PointId
        $plan['VaultId'] = $pointMatch.Groups['vault'].Value
        $plan['ItemId'] = $pointMatch.Groups['item'].Value
        $plan['PointName'] = $pointMatch.Groups['name'].Value
    }
    if ($null -eq $target -and $null -ne $plan['ItemId'] -and $null -eq $choice.Reason) { $target = Get-AzureBackupRestoreTarget -Context $Context -Item @{ id = $plan['ItemId'] } -Options $choice.TargetOption }

    $source = Get-FilesRead -Door Twin -Path $option.SourceAccountId
    if (-not $source.Found) { & $setReason 'customer-config' 'source-account-not-found' }

    if ($null -eq $plan['VaultId']) { foreach ($id in $dependsOnVault) { & $setReason $id 'vault-unknown' } }
    else {
        $vault = Get-FilesRead -Door Backup -Path $plan['VaultId']
        if (-not $vault.Found) {
            & $setReason 'customer-config' 'vault-not-found'
            foreach ($id in $dependsOnVault) { & $setReason $id 'vault-not-found' }
        }
        else {
            # the target account is created in the region of the vault, so the check asks for a region that can be written, and not for the region of the twin
            $location = Get-FilesMember -InputObject $vault.Body -Name 'location'
            $region = $(if ($location -is [string]) { $location.ToLowerInvariant().Replace(' ', '') } else { $null })
            if ($null -ne $region -and [regex]::IsMatch($region, '\A[a-z0-9]{2,40}\z', [System.Text.RegularExpressions.RegexOptions]::CultureInvariant)) { $plan['Region'] = $region }
            else { & $setReason 'region' 'vault-region-unknown' }
        }

        $item = Get-FilesRead -Door Backup -Path $plan['ItemId']
        if (-not $item.Found) { & $setReason 'customer-config' 'item-not-found' }
        else {
            $itemSource = Get-FilesMember -InputObject (Get-FilesMember -InputObject $item.Body -Name 'properties') -Name 'sourceResourceId'
            $itemShare = Get-FilesMember -InputObject (Get-FilesMember -InputObject $item.Body -Name 'properties') -Name 'friendlyName'
            $isOfAccount = $itemSource -is [string] -and ($itemSource.Equals($option.SourceAccountId, [System.StringComparison]::OrdinalIgnoreCase) -or $itemSource.StartsWith($option.SourceAccountId + '/', [System.StringComparison]::OrdinalIgnoreCase))
            if (-not $isOfAccount) { & $setReason 'customer-config' 'item-not-of-source-account' }
            elseif ($itemShare -isnot [string] -or -not $itemShare.Equals($option.ShareName, [System.StringComparison]::OrdinalIgnoreCase)) { & $setReason 'customer-config' 'item-not-of-share' }
        }

        $given = Get-FilesMember -InputObject (Get-FilesMember -InputObject $Context -Name 'Restore') -Name 'RecoveryPoint'
        $givenId = $(if ($null -ne $given) { Get-FilesMember -InputObject $given -Name 'id' } else { $null })
        if ($givenId -is [string] -and $givenId.Equals([string]$option.PointId, [System.StringComparison]::OrdinalIgnoreCase)) { $plan['Point'] = $given; $normalized = $given }
        else {
            $pointRead = Get-FilesRead -Door Backup -Path $option.PointId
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
            $tier = Get-FilesMember -InputObject $plan['Point'] -Name 'tier'
            $plan['Tier'] = $tier
            if ($itemLevel -and ($tier -isnot [string] -or $tier -cne $itemTier)) { & $setReason 'customer-config' 'item-level-needs-snapshot-tier' }
            elseif (-not $itemLevel -and ($tier -isnot [string] -or $wholeShareTier -cnotcontains $tier)) { & $setReason 'retention' 'tier-not-supported' }
        }

        # the restores of the day (the job list of the vault from the start of the UTC day): the 20th is refused, because 20 is the limit
        try {
            $today = @(Get-AzureBackupJob -Context $Context -VaultId $plan['VaultId'] -Since ([datetime]::UtcNow.Date) -Operation 'Restore')
            if ($today.Count -ge $maxRestoresPerDay) { & $setReason 'quota' 'restores-per-day' }
        }
        catch {
            if ($_.FullyQualifiedErrorId -cne 'AzureBackupListIncomplete') { throw }
            & $setReason 'quota' 'job-list-unreadable'
        }
    }

    # a source account with shared-key access off cannot serve a vault-tier restore
    if ($source.Found -and $plan['Tier'] -ceq 'vault') {
        $sharedKey = Get-FilesMember -InputObject (Get-FilesMember -InputObject $source.Body -Name 'properties') -Name 'allowSharedKeyAccess'
        if ($sharedKey -is [bool] -and -not $sharedKey) { & $setReason 'customer-config' 'source-shared-key-off-for-vault-tier' }
    }

    $scope = @{ vault = $plan['VaultId']; source = $option.SourceAccountId; twin = $twinGroupId }
    $entries = [System.Collections.Generic.List[object]]::new()
    $entries.Add(@{ Id = 'target-group'; VaultId = $plan['VaultId'] })
    if ($null -ne $plan['VaultId']) {
        $entries.Add(@{ Id = 'role'; Requirement = @($roleRequirement | ForEach-Object { @{ Scope = $scope[$_.Kind]; Action = $_.Action } }) })
        $entries.Add(@{ Id = 'private-endpoint'; VaultId = $plan['VaultId']; Workload = 'files' })
        $entries.Add(@{ Id = 'private-dns'; VaultId = $plan['VaultId'] })
    }
    foreach ($check in @((Test-RestorePreflight -Context $Context -Checks $entries.ToArray()).checks)) {
        $text = $(if ($check.state -ceq 'pass') { $null } else { [string]$check.reason })
        & $setReason $check.id $text
    }

    $verdict = $null
    if ($null -ne $normalized -and $null -ne $target -and $null -ne $vault -and $vault.Found) {
        # the target account is created in the region of the vault, so that is the region that the eligibility asks about
        $eligibilityTarget = $target.PSObject.Copy()
        if ($null -ne $plan['Region']) { $eligibilityTarget.region = $plan['Region'] }
        $verdict = Test-AzureBackupRestoreEligibility -Point $normalized -Vault $vault.Body -Item @{ id = $plan['ItemId'] } -Target $eligibilityTarget -Options (Get-FilesEligibilityFact -Vault $vault.Body -Target $target)
    }
    $refusal = Get-FilesRefusal -Target $target -Verdict $verdict
    foreach ($id in @('retention', 'region', 'target-group')) { if ($refusal.ContainsKey($id)) { & $setReason $id $refusal[$id] } }
    $wiringFinding.Clear()
    foreach ($finding in @(Get-FilesWiringFinding -Target $target -Selection $selection -Verdict $verdict)) { $wiringFinding.Add($finding) }

    $plan['Checks'] = @($checkOrder | ForEach-Object { ConvertTo-FilesCheck -Id $_ -Reason $reason[$_] })
    if ($refusal.ContainsKey('csr-constraint')) { $plan['Checks'] = @($plan['Checks']) + @(ConvertTo-FilesCheck -Id 'csr-constraint' -Reason $refusal['csr-constraint']) }
    $plan['Ready'] = @($plan['Checks'] | Where-Object { $_.state -ceq 'unavailable' }).Count -eq 0
    [pscustomobject]$plan
}

# ---- the restore ----
function Get-FilesResult {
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

function Get-FilesFailure {
    param([Parameter(Mandatory)][string]$Reason, [Parameter(Mandatory)][string]$Detail)
    [pscustomobject]@{ reason = $Reason; detail = $(if ($Detail.Length -gt 200) { $Detail.Substring(0, 200) } else { $Detail }) }
}

function Get-FilesRefusalReason {
    # The reason that a refusal of the service stands for: 401 and 403 are the role, any other status an engine error.
    param([AllowNull()][object]$Status)
    if ($Status -is [int] -and $refusalReason.ContainsKey($Status)) { return $refusalReason[$Status] }
    'engine-error'
}

function Get-FilesAccountBody {
    param([Parameter(Mandatory)][pscustomobject]$Plan, [Parameter(Mandatory)][hashtable]$Tag)
    $profileProperty = $stagingProfileProperty[$Plan.Option.StagingProfile]
    [ordered]@{
        location   = $Plan.Region
        sku        = [ordered]@{ name = 'Standard_LRS' }
        kind       = 'StorageV2'
        tags       = $Tag
        properties = [ordered]@{
            minimumTlsVersion        = 'TLS1_2'
            supportsHttpsTrafficOnly = $true
            allowBlobPublicAccess    = $false
            allowSharedKeyAccess     = $profileProperty.allowSharedKeyAccess
            publicNetworkAccess      = $profileProperty.publicNetworkAccess
            networkAcls              = [ordered]@{ defaultAction = $profileProperty.defaultAction; bypass = $profileProperty.bypass }
        }
    }
}

function Get-FilesRestoreBody {
    # unverified: the member names are those of Learn's AzureFileShareRestoreRequest (the quote of 2026-11-09); the values of fileSpecType are File and Directory by the how-to pages.
    param([Parameter(Mandatory)][pscustomobject]$Plan, [Parameter(Mandatory)][string]$AccountId, [Parameter(Mandatory)][string]$ShareId, [Parameter(Mandatory)][string]$Folder)
    $option = $Plan.Option
    $spec = @(foreach ($item in @($option.Item)) { [ordered]@{ path = $item.Path; fileSpecType = $item.Type; targetFolderPath = $Folder } })
    if ($spec.Count -eq 0) { $spec = @([ordered]@{ targetFolderPath = $Folder }) }
    [ordered]@{
        properties = [ordered]@{
            objectType         = 'AzureFileShareRestoreRequest'
            recoveryType       = 'AlternateLocation'
            sourceResourceId   = $option.SourceAccountId
            copyOptions        = $conflictOption
            restoreRequestType = $(if ($Plan.ItemLevel) { 'ItemLevelRestore' } else { 'FullShareRestore' })
            restoreFileSpecs   = $spec
            targetDetails      = [ordered]@{ name = $option.ShareName; targetResourceId = $(if ($targetResourceReading -ceq 'storage-account') { $AccountId } else { $ShareId }) }
        }
    }
}

function Wait-FilesAccount {
    # Reads the account until its provisioning state is Succeeded (and then answers Succeeded), or Failed or Canceled, or the deadline is near (Timeout).
    param([Parameter(Mandatory)][string]$AccountId, [Parameter(Mandatory)][datetime]$Deadline)
    while ($true) {
        $read = Get-FilesRead -Door Twin -Path $AccountId
        $state = $(if ($read.Found) { Get-FilesMember -InputObject (Get-FilesMember -InputObject $read.Body -Name 'properties') -Name 'provisioningState' } else { $null })
        if ($state -is [string]) {
            if ($state -ceq 'Succeeded') { return 'Succeeded' }
            if ($state -ceq 'Failed' -or $state -ceq 'Canceled') { return 'Failed' }
        }
        if ([datetime]::UtcNow.AddSeconds($accountPollSeconds) -ge $Deadline) { return 'Timeout' }
        Start-Sleep -Seconds $accountPollSeconds
    }
}

function Find-FilesRestoreJob {
    # The restore job of the vault that started at or after the request: the list is read by Get-AzureBackupJob (a body only, so no header names the job). One candidate is the job;
    # with more, the one whose entity is the share (the member entityFriendlyName, unverified) is; anything else is not adopted. A bounded loop of its own. Every read here
    # follows the restore request, so a throttle of it is waited out in place and never leaves the call.
    param([Parameter(Mandatory)][pscustomobject]$Plan, [Parameter(Mandatory)][datetime]$RequestedAt, [Parameter(Mandatory)][datetime]$Deadline)
    $vault = $Plan.VaultId
    $since = $RequestedAt
    for ($attempt = 1; $attempt -le $jobFindAttempts; $attempt++) {
        $candidates = @(Invoke-AcceptedRestoreRead -Context $Context -ScriptBlock { Get-AzureBackupJob -Context $Context -VaultId $vault -Since $since -Operation 'Restore' | Select-Object -First $jobCandidateLimit })
        if ($candidates.Count -eq 1) { return [pscustomobject]@{ Job = $candidates[0]; Ambiguous = $false } }
        if ($candidates.Count -gt 1) {
            $own = [System.Collections.Generic.List[object]]::new()
            foreach ($candidate in $candidates) {
                if ($candidate.name -isnot [string]) { continue }
                $jobPath = "$vault/backupJobs/$($candidate.name)"
                $read = @(Invoke-AcceptedRestoreRead -Context $Context -ScriptBlock { Invoke-AzureBackupRest -Context $Context -Method 'GET' -Path $jobPath })
                $friendly = Get-FilesMember -InputObject (Get-FilesMember -InputObject $(if ($read.Count -gt 0) { $read[0] } else { $null }) -Name 'properties') -Name 'entityFriendlyName'
                if ($friendly -is [string] -and $friendly.Equals($Plan.Option.ShareName, [System.StringComparison]::OrdinalIgnoreCase)) { $own.Add($candidate) }
            }
            if ($own.Count -eq 1) { return [pscustomobject]@{ Job = $own[0]; Ambiguous = $false } }
            return [pscustomobject]@{ Job = $null; Ambiguous = $true }
        }
        if ([datetime]::UtcNow.AddSeconds($jobFindWaitSeconds) -ge $Deadline) { break }
        Start-Sleep -Seconds $jobFindWaitSeconds
    }
    [pscustomobject]@{ Job = $null; Ambiguous = $false }
}

function Invoke-FilesRestore {
    # The whole call after a pre-flight that passed. It returns the restore-provider-result result and sets State.Completed only when the restore is complete.
    param([Parameter(Mandatory)][pscustomobject]$Plan, [Parameter(Mandatory)][datetime]$Deadline, [Parameter(Mandatory)][hashtable]$State)
    $option = $Plan.Option
    $twinGroupId = '/subscriptions/{0}/resourceGroups/{1}' -f $Context.Twin.SubscriptionId, $Context.Twin.ResourceGroup
    $accountName = New-RestoreResourceName -RunId ([string]$Context.RunId) -Index $option.Index -Prefix $accountPrefix -Kind 'StorageAccount'
    $accountId = "$twinGroupId/providers/Microsoft.Storage/storageAccounts/$accountName"
    $shareId = "$accountId/fileServices/default/shares/$($option.ShareName)"
    $folder = [string]$Context.RunId
    $point = $Plan.Point
    $State['Point'] = $point
    $refer = { [pscustomobject]@{ kind = 'file-share'; shape = 'files'; resourceId = $accountId; container = $option.ShareName; prefix = $folder; restorePointId = $Plan.PointId; sourceVaultId = $Plan.VaultId } }
    # a result that fails after the ref was recorded: the point and the request (both null until the service accepted the request) and, once a job is known, its start (and its end when it completed)
    $partial = {
        param($Reason, $Detail, $Job)
        $accepted = $null -ne $State['Requested']
        $started = $(if ($null -ne $Job) { ConvertTo-IsoUtc -Value $Job.startTime } else { $null })
        $finished = $(if ($null -ne $Job -and $Job.status -cin @('Completed', 'CompletedWithWarnings')) { ConvertTo-IsoUtc -Value $Job.endTime } else { $null })
        Get-FilesResult -Check $Plan.Checks -Point $(if ($accepted) { $point } else { $null }) -RequestedAt $State['Requested'] -JobStartedAt $started -JobCompletedAt $finished -DataReadyAt $null -CleanupRef @($State['Ref']) -Failure (Get-FilesFailure -Reason $Reason -Detail $Detail)
    }

    # a second call of the same run: the account of the run is there and tagged, so it is used again and nothing is created twice; an account of that name that is not the run's is not touched
    $existing = Get-FilesRead -Door Twin -Path $accountId
    if ($existing.Found) {
        $tags = Get-FilesMember -InputObject $existing.Body -Name 'tags'
        $mark = Get-FilesMember -InputObject $tags -Name 'drillId'
        if ($mark -isnot [string] -or -not [string]::Equals($mark, [string]$Context.RunId, [System.StringComparison]::Ordinal)) {
            return (Get-FilesResult -Check $Plan.Checks -Point $null -RequestedAt $null -JobStartedAt $null -JobCompletedAt $null -DataReadyAt $null -Failure (Get-FilesFailure -Reason 'customer-config' -Detail 'a storage account of that name is in the twin group and is not an account of this run'))
        }
    }

    # the ref is recorded BEFORE the account is created, so that a request that times out after it made the account is still removed
    $State['Ref'] = Add-RestoreCleanupRef -Context $Context -Kind 'storage-account' -ResourceId $accountId
    # an account that the run made earlier is the earlier call's: it is handed over in cleanupRefs and never removed by a call that fails
    if ($existing.Found) { $State['Adopted'] = $State['Ref'] }
    if (-not $existing.Found) {
        $tag = Get-ForgeRunTag -RunId ([string]$Context.RunId) -TtlMinutes ([int]$Context.Extension.TtlMinutes)
        try { [void](Invoke-TwinResourceRest -Context $Context -Method 'PUT' -Path $accountId -Body (Get-FilesAccountBody -Plan $Plan -Tag $tag)) }
        catch {
            if ($_.FullyQualifiedErrorId -cne 'ScanAzRestFailed') { throw }
            return (& $partial 'staging-storage' "the target storage account was refused with the status $($_.Exception.StatusCode)" $null)
        }
    }
    $provisioned = Wait-FilesAccount -AccountId $accountId -Deadline $Deadline
    if ($provisioned -ceq 'Failed') { return (& $partial 'staging-storage' 'the target storage account did not reach the state Succeeded' $null) }
    if ($provisioned -ceq 'Timeout') { return (& $partial 'timeout' 'the target storage account was not ready before the deadline' $null) }
    if (-not (Get-FilesRead -Door Twin -Path $shareId).Found) {
        try { [void](Invoke-TwinResourceRest -Context $Context -Method 'PUT' -Path $shareId -Body @{ properties = @{ shareQuota = $shareQuotaGiB } }) }
        catch {
            if ($_.FullyQualifiedErrorId -cne 'ScanAzRestFailed') { throw }
            return (& $partial 'staging-storage' "the target file share was refused with the status $($_.Exception.StatusCode)" $null)
        }
    }

    $restoreBody = Get-FilesRestoreBody -Plan $Plan -AccountId $accountId -ShareId $shareId -Folder $folder
    $requested = [datetime]::UtcNow
    try { [void](Invoke-AzureBackupRest -Context $Context -Method 'POST' -Path "$($Plan.PointId)/restore" -Body $restoreBody) }
    catch {
        if ($_.FullyQualifiedErrorId -cne 'ScanAzRestFailed') { throw }
        return (& $partial (Get-FilesRefusalReason -Status $_.Exception.StatusCode) "the restore request was refused with the status $($_.Exception.StatusCode)" $null)
    }
    $State['Requested'] = ConvertTo-IsoUtc -Value $requested

    $found = Find-FilesRestoreJob -Plan $Plan -RequestedAt $requested -Deadline $Deadline
    if ($found.Ambiguous) { return (& $partial 'engine-error' 'more than one restore job of the vault started after the request, so none was adopted' $null) }
    if ($null -eq $found.Job) { return (& $partial 'timeout' 'no restore job of the vault was listed before the deadline' $null) }
    $minutes = [math]::Max(0.0, ($Deadline - [datetime]::UtcNow).TotalMinutes)
    $job = Wait-AzureBackupJob -Context $Context -VaultId $Plan.VaultId -JobId $found.Job.name -TimeoutMinutes $minutes -PollIntervalSeconds $jobPollSeconds -MaxIntervalSeconds $jobPollMaxSeconds -WaitOutThrottle
    if ($job.timedOut) { return (& $partial 'timeout' "the restore job $($found.Job.name) did not end before the deadline" $job) }
    $status = [string]$job.status
    if (-not ([string]::Equals($status, 'Completed', [System.StringComparison]::Ordinal) -or [string]::Equals($status, 'CompletedWithWarnings', [System.StringComparison]::Ordinal))) {
        $code = $(if ($null -ne $job.errorCode) { " with the code $($job.errorCode)" } else { '' })
        return (& $partial 'engine-error' "the restore job $($found.Job.name) ended $status$code" $job)
    }
    $finding = @()
    if ([string]::Equals($status, 'CompletedWithWarnings', [System.StringComparison]::Ordinal)) {
        $finding = @([pscustomobject]@{ id = $warningFinding.id; severity = $warningFinding.severity; category = $warningFinding.category; title = "The restore job $($found.Job.name) ended CompletedWithWarnings."; resourceRef = $accountId })
    }
    $ended = ConvertTo-IsoUtc -Value $job.endTime
    $State['Completed'] = $true
    Get-FilesResult -Check $Plan.Checks -Point $point -RequestedAt $State['Requested'] -JobStartedAt (ConvertTo-IsoUtc -Value $job.startTime) -JobCompletedAt $ended -DataReadyAt $ended -RestoredRef @(& $refer) -CleanupRef @($State['Ref']) -Finding $finding
}

# ---- the entrypoint ----
if ($Preflight) { return [pscustomobject]@{ checks = (Resolve-FilesPlan).Checks } }

$firstOwnRef = @($Context.Restore.CleanupRefs).Count
$state = @{ Completed = $false; Checks = @(); Point = $null; Requested = $null; Ref = $null; Adopted = $null }
$callResult = $null
try {
    $plan = Resolve-FilesPlan
    $state['Checks'] = $plan.Checks
    if ($plan.Ready) {
        # The effective deadline is the earlier of the context's and now plus timeoutMinutes; a running job is never cancelled.
        $deadline = [datetime]::UtcNow.AddMinutes($plan.Option.TimeoutMinutes)
        $contextDeadline = Get-FilesMember -InputObject $Context -Name 'DeadlineUtc'
        if ($null -ne $contextDeadline -and ([datetime]$contextDeadline).ToUniversalTime() -lt $deadline) { $deadline = ([datetime]$contextDeadline).ToUniversalTime() }
        $callResult = Invoke-FilesRestore -Plan $plan -Deadline $deadline -State $state
    }
    else { $callResult = Get-FilesResult -Check $plan.Checks -Point $null -RequestedAt $null -JobStartedAt $null -JobCompletedAt $null -DataReadyAt $null }
}
catch {
    # the deadline passed inside a call: the only error that this provider turns into a result (a throttle, a refusal of a door and every other error are not caught)
    if ($_.FullyQualifiedErrorId -cne 'ScanDeadlineExceeded') { throw }
    $accepted = $null -ne $state['Requested']
    $callResult = Get-FilesResult -Check $state['Checks'] -Point $(if ($accepted) { $state['Point'] } else { $null }) -RequestedAt $state['Requested'] -JobStartedAt $null -JobCompletedAt $null -DataReadyAt $null -CleanupRef @($state['Ref'] | Where-Object { $null -ne $_ }) -Failure (Get-FilesFailure -Reason 'timeout' -Detail 'the deadline of the call passed')
}
finally {
    # A call that did not complete removes what it created (the refs that are new since the call began, except the account that an earlier call of the run made); a complete restore hands its
    # account over to the cleanup of the driver.
    if (-not $state['Completed']) {
        $created = @(@($Context.Restore.CleanupRefs) | Select-Object -Skip $firstOwnRef | Where-Object { $null -eq $state['Adopted'] -or -not [object]::ReferenceEquals($_, $state['Adopted']) })
        if ($created.Count -gt 0) { [void](Invoke-RestoreCleanup -CleanupRefs $created -Context $Context) }
    }
}
$callResult
