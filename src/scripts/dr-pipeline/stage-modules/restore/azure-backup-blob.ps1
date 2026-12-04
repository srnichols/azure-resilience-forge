#Requires -Version 7.4

# azure-backup-blob: the restore provider of the azure-backup-restore group for Blob backups of Azure Backup (a Backup vault of Data Protection). Everything here rests on
# documentation: no Backup vault and no Blob backup instance were available to read, so no call of this script has been seen against the service.
#
# An OPERATIONAL Blob backup is continuous, lives in the source storage account and restores only in place, over that account, which would write to the
# source: the provider reads findRestorableTimeRanges, answers unavailable(in-place-only) with the range in one finding, creates nothing and
# sends no restore request. A VAULTED backup restores only to a different storage account: the provider creates a run-scoped target account (never the
# source account) and restores the chosen containers into it. The generic framework stops a call at an unavailable pre-flight check and keeps no finding
# of it, so an operational backup passes the pre-flight (nothing is created, nothing applies) and the real run returns the unavailable check with the range.
#
# The recovery point comes from Context.Restore.RecoveryPoint or Options.recoveryPoint.id; when none is handed over the provider lists the points of the instance and takes the
# newest vault copy that options.recoveryPoint (selection, tierPreference, at) and the portable preference of the manifest allow, and the eligibility is asked for every
# vaulted point; a point that is read as VaultStore decides that the backup is vaulted. The instance of the backup carries no member that tells an operational backup from a vaulted one
# (the stage-module specification, Verified API Surfaces).
#
# The vaulted restore, in order: the role is read by name; the ref of the target account is recorded BEFORE the PUT that creates it; the account is waited for (az rest does not wait for a
# long-running PUT); inside the role of the system-assigned identity of the vault on that account (Invoke-WithRestoreRole, which revokes it in finally) the restore is validated, as the probe
# that waits for the role to take effect, then requested exactly once; and the job is waited for. What this call created is removed by the executor in the finally of this script, with the refs
# of this call only; a restore that completed hands the account over in cleanupRefs. NOT SEEN against the service: the member names of the restore request, that the validate request answers at
# once, where the answer of the request carries the job id, the operation word of a restore job of a Backup vault, and the name of the action that reads its jobs.
#
# The role of the vault identity on the target account is a CUSTOM role, named in $roleName, that is defined with explicit actions: its actions are the pairs of the kind target of Get-ActionTable. It is read by name
# and handed to the role helper EXACTLY as read (its id and every action of every block of permissions, in the order read), never as a subset: the helper judges the list that it is told, so a list
# that left an action out would hide that action from it. The definition is judged by the one judge of AzureBackupRest, Get-BackupRoleDefinition, with the four words that VM and Disk say too: a role that is not defined is unavailable(role) with the reason custom-role-missing (defined twice: custom-role-ambiguous; no action or a shape that is none:
# role-definition-invalid); a definition that holds a star or an action of Microsoft.Authorization that is not a read is unavailable(role) with the reason role-definition-privileged, and the helper
# is not called with it: a role that the helper refuses is never granted.
# unverified: whether the Backup service needs the lock actions (Microsoft.Authorization/locks/write and locks/delete, which the built-in role Storage Account Backup Contributor holds) to restore
# into an account that this run created. It is not known (no restore of Blob was seen); a live restore will show it.
#
# The restore lease: the restore request is sent at most once for a run and a target account. Just before the request the call writes a lease in the artifacts folder of the run
# (requested); it becomes accepted when the job is named and completed when the restore completes; a refusal of the service that proves it did not take the request, and a failed call that left nothing, make it
# abandoned. A later call of the same run (a retry of the item, a second process) reads the lease first: a lease that is only requested has its job looked for, an accepted one is resumed at its job, a completed one
# whose account is still there is read and handed over, and none of them sends the request, makes the account or grants the role again. What an earlier call made is never removed by a call that fails: it is handed
# over in cleanupRefs. After the request every read of the Backup vault waits a throttle out in place instead of leaving the call. A limit: a context with no artifacts folder, or a new artifacts folder for
# the same run, has no lease and sends the request again (the Backup vault refuses a target account that exists).
param([Parameter(Mandatory)][pscustomobject]$Context, [hashtable]$Options = @{}, [switch]$Preflight)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$libDir = Join-Path $PSScriptRoot '..' '..' 'lib'
Import-Module (Join-Path $libDir 'ScanEngine.Common.psm1') -ErrorAction Stop
Import-Module (Join-Path $libDir 'AzureBackupRest.psm1') -ErrorAction Stop
Import-Module (Join-Path $libDir 'AzureBackupRecoveryPoint.psm1') -ErrorAction Stop
Import-Module (Join-Path $libDir 'ForgeRunTag.psm1') -ErrorAction Stop
Import-Module (Join-Path $libDir 'RestoreProvider.psm1') -ErrorAction Stop
Import-Module (Join-Path $libDir 'RestorePreflight.psm1') -ErrorAction Stop
Import-Module (Join-Path $libDir 'RestoreRole.psm1') -ErrorAction Stop

$providerId = 'azure-backup-blob'
$providerVersion = '1.0.0'
$roleName = 'Forge Backup Blob Restore Target'
$maxContainers = 100
$maxPrefixes = 5
$maxPrefixLength = 1024
$maxInstancePages = 10
$operationalWindowDays = 364
$defaultTimeoutMinutes = 360
$maxTimeoutMinutes = 10080
$defaultBudgetSeconds = 900
$defaultTtlMinutes = 480
$accountPollSeconds = 5
$accountWaitSeconds = 600
$accountResourceType = 'Microsoft.Storage/storageAccounts'
$guidPattern = '[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12}'
$namePattern = '[A-Za-z0-9._-]+'
$ignoreCase = [System.Text.RegularExpressions.RegexOptions]::IgnoreCase -bor [System.Text.RegularExpressions.RegexOptions]::CultureInvariant
$invariant = [System.Text.RegularExpressions.RegexOptions]::CultureInvariant
# What the wiring (the target, the selection and the eligibility) added to the result: its findings come before those of the provider. The checks of a refusal
# that the provider has no check for (region, target-group, csr-constraint) are appended only when they are unavailable, so the fixed list of a vaulted backup stays.
$wiringFinding = [System.Collections.Generic.List[object]]::new()
$targetRefusalToken = @{ 'csr-constraint' = 'subscription-unknown'; 'target-group' = 'target-group-unknown'; 'region' = 'region-unknown' }

# ---- small readers ----

function Get-Field {
    # One member of a dictionary or an object, or $null; an array comes back whole (assign the call, never wrap it in @()).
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

function Get-FieldItem {
    # The items of a list member one by one (wrap the call in @() for a list): one value is a list of one and no value is an empty list.
    param([AllowNull()][object]$InputObject, [Parameter(Mandatory)][string]$Name)
    $value = Get-Field -InputObject $InputObject -Name $Name
    if ($null -eq $value) { return }
    $value
}

function ConvertTo-UtcInstant {
    # An instant as a UTC [datetime], or $null. A date with no zone is UTC, never the time of this machine.
    param([AllowNull()][object]$Value)
    if ($Value -is [datetime]) {
        if ($Value.Kind -eq [System.DateTimeKind]::Utc) { return $Value }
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

function Format-Instant {
    # An instant as UTC text with whole seconds; $null for no instant.
    param([AllowNull()][object]$Value)
    if ($null -eq $Value) { return $null }
    ([datetime]$Value).ToUniversalTime().ToString("yyyy-MM-dd'T'HH:mm:ss'Z'", [System.Globalization.CultureInfo]::InvariantCulture)
}

function Test-Text {
    # A text with something in it.
    param([AllowNull()][object]$Value)
    $Value -is [string] -and $Value.Trim().Length -gt 0
}

# ---- the options, read with literal keys ----

function Get-OptionList {
    # {Problem, Item}: a bare text is a list of one, a list is its items, anything else is a problem; every item is a text.
    param([AllowNull()][object]$Value, [Parameter(Mandatory)][string]$Reason)
    if ($null -eq $Value) { return [pscustomobject]@{ Problem = $null; Item = [string[]]@() } }
    if ($Value -is [string]) { return [pscustomobject]@{ Problem = $null; Item = [string[]]@($Value) } }
    if ($Value -is [System.Collections.IDictionary] -or $Value -isnot [System.Collections.IEnumerable]) { return [pscustomobject]@{ Problem = $Reason; Item = [string[]]@() } }
    $item = [System.Collections.Generic.List[string]]::new()
    foreach ($entry in $Value) {
        if ($entry -isnot [string]) { return [pscustomobject]@{ Problem = $Reason; Item = [string[]]@() } }
        $item.Add($entry)
    }
    [pscustomobject]@{ Problem = $null; Item = [string[]]$item.ToArray() }
}

function Get-RecoveryPointOptionId {
    # The id of the point that the caller handed over: the option recoveryPoint (its id) first, then Context.Restore.RecoveryPoint.id.
    param([AllowNull()][object]$Option)
    $id = Get-Field -InputObject $Option -Name 'id'
    if (Test-Text -Value $id) { return [string]$id }
    $fromContext = Get-Field -InputObject (Get-Field -InputObject $Context -Name 'Restore') -Name 'RecoveryPoint'
    $id = Get-Field -InputObject $fromContext -Name 'id'
    if (Test-Text -Value $id) { return [string]$id }
    $null
}

function Get-BlobOptionSet {
    # The options (the table that the call reads from $Options, name by name) as {Problem, VaultId, SourceId, Container, Prefix, Profile, PointId, TimeoutMinutes,
    # BudgetSeconds}; Problem is the reason of the first option that is refused (customer-config), and nothing is read from Azure before the options are whole.
    param([Parameter(Mandatory)][hashtable]$Value)
    $set = [ordered]@{ Problem = $null; VaultId = $null; SourceId = $null; Container = [string[]]@(); Prefix = [string[]]@(); Profile = 'closed'; PointId = $null; TimeoutMinutes = $defaultTimeoutMinutes; BudgetSeconds = $defaultBudgetSeconds; Index = 0; Selection = $null; TierPreference = $null; At = $null }
    $vault = $Value['vaultId']
    if ($null -eq $vault -or ($vault -is [string] -and $vault.Length -eq 0)) { $set.Problem = 'vault-id-missing'; return [pscustomobject]$set }
    if ($vault -isnot [string] -or -not [regex]::IsMatch($vault, "\A/subscriptions/$guidPattern/resourceGroups/$namePattern/providers/Microsoft\.DataProtection/backupVaults/$namePattern\z", $ignoreCase)) { $set.Problem = 'vault-id-invalid'; return [pscustomobject]$set }
    $source = $Value['sourceStorageAccountId']
    if ($null -eq $source -or ($source -is [string] -and $source.Length -eq 0)) { $set.Problem = 'source-account-id-missing'; return [pscustomobject]$set }
    if ($source -isnot [string] -or -not [regex]::IsMatch($source, "\A/subscriptions/$guidPattern/resourceGroups/$namePattern/providers/Microsoft\.Storage/storageAccounts/[A-Za-z0-9]+\z", $ignoreCase)) { $set.Problem = 'source-account-id-invalid'; return [pscustomobject]$set }
    $set.VaultId = $vault
    $set.SourceId = $source

    # the position of the backup in a batch (0 to 499): it is the index of the name of the run-scoped target account
    $index = $Value['index']
    if ($null -ne $index) {
        if (($index -isnot [int] -and $index -isnot [long]) -or $index -lt 0 -or $index -gt 499) { $set.Problem = 'index-invalid'; return [pscustomobject]$set }
        $set.Index = [int]$index
    }
    $containers = Get-OptionList -Value $Value['containers'] -Reason 'containers-invalid'
    if ($null -ne $containers.Problem) { $set.Problem = $containers.Problem; return [pscustomobject]$set }
    foreach ($name in $containers.Item) {
        if (-not [regex]::IsMatch($name, '\A[a-z0-9](?:[a-z0-9]|-(?!-)){1,61}[a-z0-9]\z', $invariant)) { $set.Problem = 'container-name-invalid'; return [pscustomobject]$set }
    }
    if ($containers.Item.Count -gt $maxContainers) { $set.Problem = 'containers-limit'; return [pscustomobject]$set }
    $set.Container = $containers.Item

    $prefixes = Get-OptionList -Value $Value['prefixes'] -Reason 'prefixes-invalid'
    if ($null -ne $prefixes.Problem) { $set.Problem = $prefixes.Problem; return [pscustomobject]$set }
    foreach ($text in $prefixes.Item) {
        if ($text.Length -eq 0 -or $text.Length -gt $maxPrefixLength -or [regex]::IsMatch($text, '[\x00-\x1F\x7F]', $invariant)) { $set.Problem = 'prefix-invalid'; return [pscustomobject]$set }
    }
    if ($prefixes.Item.Count -gt $maxPrefixes) { $set.Problem = 'prefixes-limit'; return [pscustomobject]$set }
    $set.Prefix = $prefixes.Item

    $word = $Value['stagingProfile']
    if ($null -ne $word) {
        if ($word -isnot [string] -or -not ([string]::Equals($word, 'closed', [System.StringComparison]::Ordinal) -or [string]::Equals($word, 'shared-key', [System.StringComparison]::Ordinal))) { $set.Problem = 'staging-profile-invalid'; return [pscustomobject]$set }
        $set.Profile = $word
    }

    $timeout = $Value['timeoutMinutes']
    if ($null -ne $timeout) {
        if (($timeout -isnot [int] -and $timeout -isnot [long] -and $timeout -isnot [double]) -or $timeout -le 0 -or $timeout -gt $maxTimeoutMinutes) { $set.Problem = 'timeout-invalid'; return [pscustomobject]$set }
        $set.TimeoutMinutes = [double]$timeout
    }
    $budget = $Value['propagationBudgetSeconds']
    if ($null -ne $budget) {
        if (($budget -isnot [int] -and $budget -isnot [long]) -or $budget -lt 1 -or $budget -gt 3600) { $set.Problem = 'budget-invalid'; return [pscustomobject]$set }
        $set.BudgetSeconds = [int]$budget
    }
    $pointOption = $Value['recoveryPoint']
    # an empty text, or white space only, for the id is a named point that is not a point: it is refused and never taken for an absent one that falls through to the context
    $named = Get-Field -InputObject $pointOption -Name 'id'
    if ($named -is [string] -and -not (Test-Text -Value $named)) { $set.Problem = 'recovery-point-not-of-vault'; return [pscustomobject]$set }
    $set.PointId = Get-RecoveryPointOptionId -Option $pointOption
    # the choice of a point, in the words of spec.restore.recoveryPoint; Get-BlobPointChoice checks them and reads the manifest for a member that is not given here
    $set.Selection = Get-Field -InputObject $Value['recoveryPoint'] -Name 'selection'
    $set.TierPreference = Get-Field -InputObject $Value['recoveryPoint'] -Name 'tierPreference'
    $set.At = Get-Field -InputObject $Value['recoveryPoint'] -Name 'at'
    [pscustomobject]$set
}

# ---- the backup instance, the recovery point and the operational range ----

function ConvertFrom-NextLink {
    # The query parameters of a next link without the api-version, or $null when the link is not the same path with a token.
    param([AllowNull()][object]$Link, [Parameter(Mandatory)][string]$Path)
    $prefix = "https://management.azure.com${Path}?"
    if ($Link -isnot [string] -or -not $Link.StartsWith($prefix, [System.StringComparison]::OrdinalIgnoreCase)) { return $null }
    $parameter = @{}
    foreach ($pair in $Link.Substring($prefix.Length).Split('&')) {
        $at = $pair.IndexOf('=', [System.StringComparison]::Ordinal)
        if ($at -lt 1) { return $null }
        $name = [System.Uri]::UnescapeDataString($pair.Substring(0, $at))
        if ([string]::Equals($name, 'api-version', [System.StringComparison]::OrdinalIgnoreCase)) { continue }
        if ($parameter.ContainsKey($name)) { return $null }
        $parameter[$name] = [System.Uri]::UnescapeDataString($pair.Substring($at + 1))
    }
    if ($parameter.Count -eq 0) { return $null }
    $parameter
}

function Find-BlobInstanceId {
    # The ids of the instances of the vault whose data source is the source account (letter case ignored), reading at most $maxInstancePages pages of the list; the
    # module pages no list, so this is a bounded loop of its own. {Problem, Id}.
    param([Parameter(Mandatory)][string]$VaultId, [Parameter(Mandatory)][string]$SourceId)
    $path = "$VaultId/backupInstances"
    $found = [System.Collections.Generic.List[string]]::new()
    $parameter = $null
    for ($page = 1; $page -le $maxInstancePages; $page++) {
        $argument = @{ Context = $Context; Method = 'GET'; Path = $path }
        if ($null -ne $parameter) { $argument['UriParameter'] = $parameter }
        $answer = Invoke-AzureBackupRest @argument
        foreach ($item in @(Get-FieldItem -InputObject $answer -Name 'value')) {
            $data = Get-Field -InputObject (Get-Field -InputObject $item -Name 'properties') -Name 'dataSourceInfo'
            $resource = Get-Field -InputObject $data -Name 'resourceID'
            $id = Get-Field -InputObject $item -Name 'id'
            if ($resource -is [string] -and $id -is [string] -and [string]::Equals($resource, $SourceId, [System.StringComparison]::OrdinalIgnoreCase)) { $found.Add($id) }
        }
        $link = Get-Field -InputObject $answer -Name 'nextLink'
        if ($null -eq $link -or ($link -is [string] -and $link.Length -eq 0)) {
            if ($found.Count -eq 0) { return [pscustomobject]@{ Problem = 'backup-instance-not-found'; Id = $null } }
            if ($found.Count -gt 1) { return [pscustomobject]@{ Problem = 'backup-instance-ambiguous'; Id = $null } }
            return [pscustomobject]@{ Problem = $null; Id = $found[0] }
        }
        $parameter = ConvertFrom-NextLink -Link $link -Path $path
        if ($null -eq $parameter) { break }
    }
    [pscustomobject]@{ Problem = 'backup-instance-list-incomplete'; Id = $null }
}

function Resolve-BlobInstance {
    # The instance that holds the backup of the source account: from the handed recovery point (its id starts with the id of the instance, which is read and must name the
    # source account) or, with none, from the list of the vault. {Problem, Id}.
    param([Parameter(Mandatory)]$Set)
    if (-not (Test-Text -Value $Set.PointId)) { return (Find-BlobInstanceId -VaultId $Set.VaultId -SourceId $Set.SourceId) }
    $shape = [regex]::Match($Set.PointId, "\A(?<instance>$([regex]::Escape($Set.VaultId))/backupInstances/[A-Za-z0-9._;-]+)/recoveryPoints/[A-Za-z0-9._;-]+\z", $ignoreCase)
    if (-not $shape.Success) { return [pscustomobject]@{ Problem = 'recovery-point-not-in-vault'; Id = $null } }
    $instanceId = $shape.Groups['instance'].Value
    $instance = Invoke-AzureBackupRest -Context $Context -Method 'GET' -Path $instanceId
    $resource = Get-Field -InputObject (Get-Field -InputObject (Get-Field -InputObject $instance -Name 'properties') -Name 'dataSourceInfo') -Name 'resourceID'
    if ($resource -isnot [string] -or -not [string]::Equals($resource, $Set.SourceId, [System.StringComparison]::OrdinalIgnoreCase)) { return [pscustomobject]@{ Problem = 'backup-instance-source-mismatch'; Id = $null } }
    [pscustomobject]@{ Problem = $null; Id = $instanceId }
}

function Get-VaultedPoint {
    # The handed recovery point as ConvertTo-RestoreRecoveryPoint reads it, when it is a vaulted one (VaultStore, the tier vault); $null for no point, a point that is
    # gone (404), a point that the normalizer drops, and a point that is not vaulted.
    param([Parameter(Mandatory)]$Set)
    if (-not (Test-Text -Value $Set.PointId)) { return $null }
    try { $answer = Invoke-AzureBackupRest -Context $Context -Method 'GET' -Path $Set.PointId }
    catch {
        if ($_.Exception -is [ScanAzRestFailed] -and $_.Exception.StatusCode -eq 404) { return $null }
        throw
    }
    $point = @(ConvertTo-RestoreRecoveryPoint -Point $answer)
    if ($point.Count -ne 1) { return $null }
    $native = Get-Field -InputObject $point[0].recoveryPoint -Name 'tierNative'
    if ([string]::Equals([string]$point[0].recoveryPoint.tier, 'vault', [System.StringComparison]::Ordinal) -and [string]::Equals([string]$native, 'VaultStore', [System.StringComparison]::Ordinal)) { return $point[0] }
    $null
}

function Get-OperationalRange {
    # The restorable time ranges of the operational store of the instance: {Count, Start, End} of the usable ranges (an end that is not before its start), Count 0 for none.
    param([Parameter(Mandatory)][string]$InstanceId)
    $end = [datetime]::UtcNow
    $body = @{ sourceDataStoreType = 'OperationalStore'; startTime = $end.AddDays(-$operationalWindowDays).ToString('o', [cultureinfo]::InvariantCulture); endTime = $end.ToString('o', [cultureinfo]::InvariantCulture) }
    $answer = Invoke-AzureBackupRest -Context $Context -Method 'POST' -Path "$InstanceId/findRestorableTimeRanges" -Body $body
    $first = $null
    $last = $null
    $count = 0
    foreach ($range in @(Get-FieldItem -InputObject (Get-Field -InputObject $answer -Name 'properties') -Name 'restorableTimeRanges')) {
        $from = ConvertTo-UtcInstant -Value (Get-Field -InputObject $range -Name 'startTime')
        $to = ConvertTo-UtcInstant -Value (Get-Field -InputObject $range -Name 'endTime')
        if ($null -eq $from -or $null -eq $to -or $to -lt $from) { continue }
        $count++
        if ($null -eq $first -or $from -lt $first) { $first = $from }
        if ($null -eq $last -or $to -gt $last) { $last = $to }
    }
    [pscustomobject]@{ Count = $count; Start = $first; End = $last }
}

function Get-BlobPointChoice {
    # The choice of the point: the members of options.recoveryPoint first, and for a member that they do not give the portable preference of the manifest
    # (spec.restore.recoveryPoint, read only). The tier word is checked and then not used: a vaulted backup has only vault points, so the selection always reads the vault tier.
    # Returns {Reason, UseAt, At}; Reason is $null unless a word or an instant is not valid.
    param([Parameter(Mandatory)]$Set)
    $selection = $Set.Selection
    $tier = $Set.TierPreference
    $at = $Set.At
    $manifest = Get-Field -InputObject (Get-Field -InputObject (Get-Field -InputObject (Get-Field -InputObject $Context -Name 'Manifest') -Name 'spec') -Name 'restore') -Name 'recoveryPoint'
    if ($null -ne $manifest) {
        if ($null -eq $selection) { $selection = Get-Field -InputObject $manifest -Name 'selection' }
        if ($null -eq $tier) { $tier = Get-Field -InputObject $manifest -Name 'tierPreference' }
        if ($null -eq $at) { $at = Get-Field -InputObject $manifest -Name 'at' }
    }
    if ($at -is [datetime]) { $at = $at.ToUniversalTime().ToString('o', [cultureinfo]::InvariantCulture) }
    $instant = [datetimeoffset]::MinValue
    $atValid = $null -eq $at -or ($at -is [string] -and [regex]::IsMatch($at, '\A\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(\.\d{1,7})?(Z|[+-]\d{2}:\d{2})\z', $invariant) -and [datetimeoffset]::TryParse($at, [cultureinfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::None, [ref]$instant))
    $reason = $null
    if ($null -ne $selection -and ($selection -isnot [string] -or @('latest', 'at') -cnotcontains $selection)) { $reason = 'recovery-point-preference-invalid' }
    elseif ($null -ne $tier -and ($tier -isnot [string] -or @('snapshot', 'vault', 'any') -cnotcontains $tier)) { $reason = 'recovery-point-preference-invalid' }
    elseif (-not $atValid) { $reason = 'recovery-point-at-invalid' }
    elseif ($selection -ceq 'at' -and $null -eq $at) { $reason = 'recovery-point-at-invalid' }
    elseif ($selection -ceq 'latest' -and $null -ne $at) { $reason = 'recovery-point-preference-invalid' }
    [pscustomobject]@{ Reason = $reason; UseAt = ($null -ne $at); At = $at }
}

function Get-BlobPointList {
    # The recovery points of the instance, page after page through the shared pager and normalized: the same shape in each provider. {Problem, Point}: Problem is
    # $null for a complete list (an empty list is complete), backup-instance-not-found when the vault has no such instance and recovery-point-list-incomplete when the pager could not finish.
    param([Parameter(Mandatory)][string]$InstanceId)
    try { $page = Get-RestPagedItem -Context $Context -Door 'Backup' -Path ($InstanceId + '/recoveryPoints') }
    catch {
        if ($_.FullyQualifiedErrorId -ceq 'AzureBackupListIncomplete') { return [pscustomobject]@{ Problem = 'recovery-point-list-incomplete'; Point = @() } }
        if ($_.Exception -is [ScanAzRestFailed] -and $_.Exception.StatusCode -eq 404) { return [pscustomobject]@{ Problem = 'backup-instance-not-found'; Point = @() } }
        throw
    }
    [pscustomobject]@{ Problem = $null; Point = @(ConvertTo-RestoreRecoveryPoint -Point @($page.Item) | Where-Object { $_.kind -ceq 'datasource' }) }
}

function Get-BlobEligibilityFact {
    # The facts that Test-AzureBackupRestoreEligibility needs for a restore into another subscription, and only then: the tenant of the vault (its own answer), the tenant of the subscription
    # of the twin (one read; unverified: that the service answers tenantId there) and whether the source account is encrypted with a key of the customer (its key source, one read). A fact that
    # cannot be read is left out, which is unknown, and unknown fails closed. pairedRegion and the other booleans are never given.
    param([Parameter(Mandatory)]$Set, [Parameter(Mandatory)]$Vault, [Parameter(Mandatory)][object]$Target)
    $fact = @{}
    if ($Target.isolated -ne $true) { return $fact }
    $unreadable = { param($Record) $Record.Exception -is [ScanAzRestFailed] -and @(403, 404) -contains [int]$Record.Exception.StatusCode }
    $sourceTenant = Get-Field -InputObject (Get-Field -InputObject $Vault.Body -Name 'identity') -Name 'tenantId'
    if ($sourceTenant -is [string] -and [regex]::IsMatch($sourceTenant, "\A$guidPattern\z", $invariant)) { $fact['sourceTenantId'] = $sourceTenant }
    $subscription = $null
    try { $subscription = Invoke-TwinResourceRest -Context $Context -Method 'GET' -Path ('/subscriptions/' + [string]$Target.subscriptionId) }
    catch { if (-not (& $unreadable $_)) { throw } }
    $targetTenant = Get-Field -InputObject $subscription -Name 'tenantId'
    if ($targetTenant -is [string] -and [regex]::IsMatch($targetTenant, "\A$guidPattern\z", $invariant)) { $fact['targetTenantId'] = $targetTenant }
    $account = $null
    try { $account = Invoke-TwinResourceRest -Context $Context -Method 'GET' -Path $Set.SourceId }
    catch { if (-not (& $unreadable $_)) { throw } }
    if ($null -ne $account) {
        $keySource = Get-Field -InputObject (Get-Field -InputObject (Get-Field -InputObject $account -Name 'properties') -Name 'encryption') -Name 'keySource'
        $fact['isCmkEncrypted'] = $keySource -is [string] -and [string]::Equals($keySource, 'Microsoft.Keyvault', [System.StringComparison]::OrdinalIgnoreCase)
    }
    $fact
}

function Get-BlobRefusal {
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

function Add-BlobRefusal {
    # The checks of a vaulted backup with the refusals of the wiring: a check that passed and is refused becomes unavailable, and a refused check that the list does not hold is appended
    # (in the order retention, region, target-group, csr-constraint). A check that is unavailable already keeps its own reason.
    param([Parameter(Mandatory)][object[]]$Check, [Parameter(Mandatory)][hashtable]$Refusal)
    $list = [System.Collections.Generic.List[object]]::new()
    foreach ($entry in $Check) {
        $id = [string]$entry.id
        if ([string]::Equals([string]$entry.state, 'pass', [System.StringComparison]::Ordinal) -and $Refusal.ContainsKey($id)) { $list.Add((New-Check -Id $id -Reason $Refusal[$id])) }
        else { $list.Add($entry) }
    }
    foreach ($id in @('retention', 'region', 'target-group', 'csr-constraint')) {
        if ($Refusal.ContainsKey($id) -and @($list | Where-Object { [string]::Equals([string]$_.id, $id, [System.StringComparison]::Ordinal) }).Count -eq 0) { $list.Add((New-Check -Id $id -Reason $Refusal[$id])) }
    }
    , $list.ToArray()
}

function Get-BlobPlan {
    # What the backup is: {Problem, Kind, InstanceId, Point, Range, Vault, Refusal}. Kind is vaulted (a handed or a chosen point read as VaultStore), operational (no vaulted point and a
    # non-empty operational range) or none (neither: nothing inside retention). Problem is a customer-config reason. The vault is read for a vaulted backup only. The order of the wiring
    # the choice, the instance, the target (always the vault tier), the point (a handed id as built; otherwise the points of the instance are listed and the newest vault copy
    # that the choice allows is taken), then the eligibility, which is asked for every vaulted point. Refusal is what the target and the eligibility refuse, by check id.
    param([Parameter(Mandatory)]$Set)
    $wiringFinding.Clear()
    $none = { param($Reason) [pscustomobject]@{ Problem = $Reason; Kind = $null; InstanceId = $null; Point = $null; Range = $null; Vault = $null; Refusal = @{} } }
    $choice = Get-BlobPointChoice -Set $Set
    if ($null -ne $choice.Reason) { return (& $none $choice.Reason) }
    $instance = Resolve-BlobInstance -Set $Set
    if ($null -ne $instance.Problem) { return (& $none $instance.Problem) }
    $target = Get-AzureBackupRestoreTarget -Context $Context -Item @{ id = $instance.Id } -Options @{ recoveryPoint = @{ tierPreference = 'vault-only' } }
    $selection = $null
    if (-not (Test-Text -Value $Set.PointId) -and $target.available) {
        $list = Get-BlobPointList -InstanceId $instance.Id
        if ($null -ne $list.Problem) { return (& $none $list.Problem) }
        $argument = @{ Points = [object[]]@($list.Point); Preference = 'vault-only'; Now = [datetime]::UtcNow }
        if ($choice.UseAt) { $argument['At'] = $choice.At }
        $selection = Select-AzureBackupRecoveryPoint @argument
        if ($selection.available) { $Set.PointId = [string]$selection.recoveryPoint.id }
    }
    $point = Get-VaultedPoint -Set $Set
    if ($null -ne $point) {
        if ($null -ne $selection) { $point = $point.PSObject.Copy(); $point.recoveryPoint = $selection.recoveryPoint }
        $vault = Get-BlobVault -VaultId $Set.VaultId
        # the target account is created in the region of the vault, so that is the region that the eligibility asks about
        $eligibilityTarget = $target.PSObject.Copy()
        if ($null -ne $vault.Location) { $eligibilityTarget.region = $vault.Location }
        $verdict = Test-AzureBackupRestoreEligibility -Point $point -Vault $vault.Body -Item @{ id = $instance.Id } -Target $eligibilityTarget -Options (Get-BlobEligibilityFact -Set $Set -Vault $vault -Target $target)
        foreach ($source in @($target, $selection, $verdict)) {
            if ($null -eq $source) { continue }
            foreach ($finding in @($source.findings)) { if ([string]$finding.id -cne 'subnet-unresolved') { $wiringFinding.Add($finding) } }
        }
        return [pscustomobject]@{ Problem = $null; Kind = 'vaulted'; InstanceId = $instance.Id; Point = $point; Range = $null; Vault = $vault; Refusal = (Get-BlobRefusal -Target $target -Verdict $verdict) }
    }
    $range = Get-OperationalRange -InstanceId $instance.Id
    $kind = $(if ($range.Count -gt 0) { 'operational' } else { 'none' })
    [pscustomobject]@{ Problem = $null; Kind = $kind; InstanceId = $instance.Id; Point = $null; Range = $range; Vault = $null; Refusal = @{} }
}

function Get-BlobVault {
    # {Location, PrincipalId, HasSystemIdentity}: the vault as the Backup door reads it. A system-assigned identity is the word SystemAssigned in identity.type (a whole
    # word, compared ordinally) with a principal id that is a GUID; Forge never enables one.
    param([Parameter(Mandatory)][string]$VaultId)
    $vault = Invoke-AzureBackupRest -Context $Context -Method 'GET' -Path $VaultId
    $identity = Get-Field -InputObject $vault -Name 'identity'
    $type = Get-Field -InputObject $identity -Name 'type'
    $principal = Get-Field -InputObject $identity -Name 'principalId'
    $system = $false
    if ($type -is [string]) {
        foreach ($word in $type.Split(',')) { if ([string]::Equals($word.Trim(), 'SystemAssigned', [System.StringComparison]::Ordinal)) { $system = $true } }
    }
    $usable = $principal -is [string] -and [regex]::IsMatch($principal, "\A$guidPattern\z", $invariant)
    $location = Get-Field -InputObject $vault -Name 'location'
    [pscustomobject]@{ Location = $(if (Test-Text -Value $location) { [string]$location } else { $null }); PrincipalId = $(if ($usable) { [string]$principal } else { $null }); HasSystemIdentity = ($system -and $usable); Body = $vault }
}

# ---- the Azure actions of this provider ----

function Get-ActionTable {
    # THE one table of the Azure actions of this provider, as pairs of a kind of scope and an action: vault (the customer's Backup vault: the customer grants the role, Forge only verifies
    # it), twin (the twin group, where Forge acts) and target (the target account: what the custom role named in $roleName must hold, see below). The pre-flight role check, the descriptor
    # identityRoles and its action-map rows are written from this table. Documented only: no Backup vault was available to read, so no action name was seen against a Blob backup.
    # The name of the jobs read is the one that the provider operations of Microsoft.DataProtection list (backupJobs/read; the name jobs/read does not exist).
    @(
        @{ Scope = 'vault'; Action = 'Microsoft.DataProtection/backupVaults/read' }
        @{ Scope = 'vault'; Action = 'Microsoft.DataProtection/backupVaults/backupInstances/read' }
        @{ Scope = 'vault'; Action = 'Microsoft.DataProtection/backupVaults/backupInstances/recoveryPoints/read' }
        @{ Scope = 'vault'; Action = 'Microsoft.DataProtection/backupVaults/backupInstances/findRestorableTimeRanges/action' }
        @{ Scope = 'vault'; Action = 'Microsoft.DataProtection/backupVaults/backupInstances/validateRestore/action' }
        @{ Scope = 'vault'; Action = 'Microsoft.DataProtection/backupVaults/backupInstances/restore/action' }
        @{ Scope = 'vault'; Action = 'Microsoft.DataProtection/backupVaults/backupJobs/read' }
        @{ Scope = 'twin'; Action = 'Microsoft.Storage/storageAccounts/write' }
        @{ Scope = 'twin'; Action = 'Microsoft.Storage/storageAccounts/read' }
        @{ Scope = 'twin'; Action = 'Microsoft.Storage/storageAccounts/delete' }
        @{ Scope = 'twin'; Action = 'Microsoft.Authorization/roleDefinitions/read' }
        @{ Scope = 'twin'; Action = 'Microsoft.Authorization/roleAssignments/write' }
        @{ Scope = 'twin'; Action = 'Microsoft.Authorization/roleAssignments/delete' }
        # target: the 15 actions that the custom role must hold, which the role helper grants to the system-assigned identity of the vault at the target account and revokes in finally. They are not
        # Forge's own actions (the pre-flight requirement reads the kinds vault and twin only). They are the 18 actions of the built-in role Storage Account Backup Contributor as its definition lists them,
        # without Microsoft.Authorization/*/read (a star), Microsoft.Authorization/locks/write and Microsoft.Authorization/locks/delete: the helper refuses a role that holds a star or a non-read
        # action of Microsoft.Authorization, and a role that it refuses is never granted. Explicit, no star, no write of Microsoft.Authorization. unverified: whether the Backup service needs the
        # lock actions for a restore into an account that this run created (a live restore will show it).
        @{ Scope = 'target'; Action = 'Microsoft.Authorization/locks/read' }
        @{ Scope = 'target'; Action = 'Microsoft.Features/features/read' }
        @{ Scope = 'target'; Action = 'Microsoft.Features/providers/features/read' }
        @{ Scope = 'target'; Action = 'Microsoft.Resources/subscriptions/resourceGroups/read' }
        @{ Scope = 'target'; Action = 'Microsoft.Storage/operations/read' }
        @{ Scope = 'target'; Action = 'Microsoft.Storage/storageAccounts/objectReplicationPolicies/delete' }
        @{ Scope = 'target'; Action = 'Microsoft.Storage/storageAccounts/objectReplicationPolicies/read' }
        @{ Scope = 'target'; Action = 'Microsoft.Storage/storageAccounts/objectReplicationPolicies/write' }
        @{ Scope = 'target'; Action = 'Microsoft.Storage/storageAccounts/objectReplicationPolicies/restorePointMarkers/write' }
        @{ Scope = 'target'; Action = 'Microsoft.Storage/storageAccounts/blobServices/containers/read' }
        @{ Scope = 'target'; Action = 'Microsoft.Storage/storageAccounts/blobServices/containers/write' }
        @{ Scope = 'target'; Action = 'Microsoft.Storage/storageAccounts/blobServices/read' }
        @{ Scope = 'target'; Action = 'Microsoft.Storage/storageAccounts/blobServices/write' }
        @{ Scope = 'target'; Action = 'Microsoft.Storage/storageAccounts/read' }
        @{ Scope = 'target'; Action = 'Microsoft.Storage/storageAccounts/restoreBlobRanges/action' }
    )
}

function Get-TwinGroupId {
    '/subscriptions/{0}/resourceGroups/{1}' -f $Context.Twin.SubscriptionId, $Context.Twin.ResourceGroup
}

function Get-RoleRequirement {
    # The requirements of the role check of the stage-module framework: the actions of Forge's own at each of the two kinds of scope vault and twin, at the scope itself (a list of two, returned whole). The actions of the kind
    # target are the custom role's, never Forge's, so they are not asked of the caller.
    param([Parameter(Mandatory)][string]$VaultId, [Parameter(Mandatory)][string]$TwinGroupId)
    $table = @(Get-ActionTable)
    , @(
        @{ Scope = $VaultId; Action = [string[]]@($table | Where-Object { $_.Scope -ceq 'vault' } | ForEach-Object { $_.Action }) }
        @{ Scope = $TwinGroupId; Action = [string[]]@($table | Where-Object { $_.Scope -ceq 'twin' } | ForEach-Object { $_.Action }) }
    )
}

function Get-BlobRoleDefinition {
    # The custom role of the vault identity on the target account, read BY NAME through the twin door (the id of a role is never taken from a file) and judged by the one judge of
    # AzureBackupRest, Get-BackupRoleDefinition, with the four words of Disk: {Id, Actions, Reason}. Actions is the list of the actions of the definition EXACTLY as it
    # was read: every entry of every block of permissions, in the order read, none added and none left out. The role helper judges the list that it is told, so a list that left an action out would hide
    # that action from it while the assignment still grants it: no subset of the actions is ever built, here or elsewhere. Reason is $null when the role may be granted; a definition that the judge
    # refuses is refused as a whole, never filtered, and the helper is not called with it.
    param([Parameter(Mandatory)][string]$TwinGroupId)
    $answer = Invoke-TwinResourceRest -Context $Context -Method 'GET' -Path "$TwinGroupId/providers/Microsoft.Authorization/roleDefinitions" -UriParameter @{ '$filter' = "roleName eq '$roleName'" }
    Get-BackupRoleDefinition -Answer $answer -RoleName $roleName -SubscriptionId ([string]$Context.Twin.SubscriptionId)
}

# ---- the pre-flight and the result ----

function New-Check {
    # A pre-flight check; a reason that is $null or empty is a pass. The reason is an [object] because a $null that is bound to a [string] parameter becomes ''.
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'It builds an object in memory.')]
    param([Parameter(Mandatory)][string]$Id, [AllowNull()][AllowEmptyString()][object]$Reason = $null)
    $pass = $null -eq $Reason -or ($Reason -is [string] -and $Reason.Length -eq 0)
    [pscustomobject]@{ id = $Id; state = $(if ($pass) { 'pass' } else { 'unavailable' }); reason = $(if ($pass) { $null } else { [string]$Reason }) }
}

function Get-VaultedCheck {
    # The checks of a vaulted backup, in their fixed order: vault-identity (the system-assigned identity of the vault, which is the principal of the role grant), role,
    # private-endpoint and private-dns (the core checks of the stage-module framework; role is also unavailable when the role of the vault identity cannot be read by its name), and retention
    # (a vaulted recovery point exists: this plan is only made for one that was read).
    param([Parameter(Mandatory)]$Plan, [Parameter(Mandatory)]$Set)
    $twinGroup = Get-TwinGroupId
    $requirement = Get-RoleRequirement -VaultId $Set.VaultId -TwinGroupId $twinGroup
    $entry = @(
        @{ Id = 'role'; Requirement = $requirement }
        @{ Id = 'private-endpoint'; VaultId = $Set.VaultId; Workload = 'blob' }
        @{ Id = 'private-dns'; VaultId = $Set.VaultId }
    )
    $core = Test-RestorePreflight -Context $Context -Checks $entry
    $answerOf = @{}
    foreach ($answer in @($core.checks)) { $answerOf[[string]$answer.id] = $answer }
    $result = [System.Collections.Generic.List[object]]::new()
    $result.Add($(if ($Plan.Vault.HasSystemIdentity) { New-Check -Id 'vault-identity' } else { New-Check -Id 'vault-identity' -Reason 'system-identity-missing' }))
    foreach ($id in @('role', 'private-endpoint', 'private-dns')) {
        $reason = 'check-missing'
        if ($answerOf.ContainsKey($id)) {
            $given = $answerOf[$id]
            if ([string]::Equals([string]$given.state, 'pass', [System.StringComparison]::Ordinal)) { $reason = $null }
            elseif (Test-Text -Value $given.reason) { $reason = [string]$given.reason }
            else { $reason = 'unspecified' }
        }
        if ($id -ceq 'role' -and $null -eq $reason) {
            $definition = Get-BlobRoleDefinition -TwinGroupId $twinGroup
            if ($null -ne $definition.Reason) { $reason = $definition.Reason }
        }
        # The stage-module framework reads only a Recovery Services vault here, so the network of a Backup vault is read from the vault answer by the one reader of AzureBackupRest,
        # the same one that Disk uses; the vault of a vaulted plan was read, so it is never handed over as missing.
        if ([string]::Equals([string]$reason, 'vault-id-invalid', [System.StringComparison]::Ordinal) -and ($id -ceq 'private-endpoint' -or $id -ceq 'private-dns')) {
            $reason = Get-BackupVaultNetworkReason -Vault $Plan.Vault.Body -Id $id
        }
        $result.Add((New-Check -Id $id -Reason $reason))
    }
    $result.Add((New-Check -Id 'retention'))
    , $result.ToArray()
}

function Get-BlobCheck {
    # The checks of the pre-flight for a plan: none for an operational backup (nothing is created), retention for no point and no range, the vaulted checks otherwise.
    param([Parameter(Mandatory)]$Plan, [Parameter(Mandatory)]$Set)
    if ([string]::Equals([string]$Plan.Kind, 'none', [System.StringComparison]::Ordinal)) { return , @(New-Check -Id 'retention' -Reason 'no-recovery-point') }
    if ([string]::Equals([string]$Plan.Kind, 'vaulted', [System.StringComparison]::Ordinal)) { return , (Add-BlobRefusal -Check (Get-VaultedCheck -Plan $Plan -Set $Set) -Refusal $Plan.Refusal) }
    , @()
}

function New-BlobResult {
    # The restore-provider-result result: the members of Part replace the defaults of a call that restored nothing (no point, no timing, no ref).
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'It builds an object in memory.')]
    param([Parameter(Mandatory)][hashtable]$Part)
    $result = [ordered]@{
        provider       = [pscustomobject]@{ id = $providerId; version = $providerVersion; kind = 'native' }
        recoveryPoint  = $null
        requestedAt    = $null
        jobStartedAt   = $null
        jobCompletedAt = $null
        dataReadyAt    = $null
        restoredRefs   = @()
        cleanupRefs    = @()
        findings       = @()
        preflight      = [pscustomobject]@{ checks = @() }
        cost           = [pscustomobject]@{}
    }
    foreach ($key in $Part.Keys) { $result[$key] = $Part[$key] }
    $result['findings'] = @($wiringFinding) + @($result['findings'])
    [pscustomobject]$result
}

function New-OperationalResult {
    # An operational backup: the unavailable check in-place-only and the range in one info finding; nothing was created and no restore request was sent.
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'It builds an object in memory.')]
    param([Parameter(Mandatory)]$Plan)
    $range = $Plan.Range
    $title = 'Operational Blob backup: {0} restorable range(s) from {1} to {2}; an operational restore writes in place over the source account, so none was sent' -f $range.Count, (Format-Instant -Value $range.Start), (Format-Instant -Value $range.End)
    $finding = [pscustomobject][ordered]@{ id = 'blob-operational-range'; severity = 'info'; category = 'recovery'; title = $title; resourceRef = $Plan.InstanceId }
    New-BlobResult -Part @{ findings = @($finding); preflight = [pscustomobject]@{ checks = @((New-Check -Id 'in-place-only' -Reason 'in-place-only')) } }
}

# ---- the vaulted restore ----

function Get-TargetAccount {
    # The run-scoped target account of a vaulted restore, in the twin group: {Name, Id}. The name comes from the run id and the index of the backup in its batch (one account for
    # each run and index) and never from an option that names an account.
    param([Parameter(Mandatory)]$Set)
    $name = New-RestoreResourceName -RunId ([string](Get-Field -InputObject $Context -Name 'RunId')) -Index $Set.Index -Prefix 'blb' -Kind StorageAccount
    [pscustomobject]@{ Name = $name; Id = ('{0}/providers/{1}/{2}' -f (Get-TwinGroupId), $accountResourceType, $name) }
}

function Get-RunTtl {
    # The time to live of the run in minutes, from the extension of the context (the pipeline always sets it); the default of the pipeline when there is no usable one.
    $value = Get-Field -InputObject (Get-Field -InputObject $Context -Name 'Extension') -Name 'TtlMinutes'
    if (($value -is [int] -or $value -is [long]) -and $value -ge 1 -and $value -le 20160) { return [int]$value }
    $defaultTtlMinutes
}

function Get-BlobDeadline {
    # The earlier of the deadline of the context and now plus the time that the option timeoutMinutes allows.
    param([Parameter(Mandatory)]$Set)
    $own = [datetime]::UtcNow.AddMinutes($Set.TimeoutMinutes)
    $fromContext = ConvertTo-UtcInstant -Value (Get-Field -InputObject $Context -Name 'DeadlineUtc')
    if ($null -ne $fromContext -and $fromContext -lt $own) { return $fromContext }
    $own
}

function New-AccountBody {
    # The body of the PUT of the target account: the region of the vault, no public blob access, TLS 1.2, https only, the network closed to all but trusted services, and shared keys only for
    # the profile shared-key (the mapping). The tags are the whole map of Get-ForgeRunTag.
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'It builds an object in memory.')]
    param([Parameter(Mandatory)]$Vault, [Parameter(Mandatory)]$Set, [Parameter(Mandatory)][hashtable]$Tag)
    [ordered]@{
        location   = $Vault.Location
        kind       = 'StorageV2'
        sku        = [ordered]@{ name = 'Standard_LRS' }
        tags       = $Tag
        properties = [ordered]@{
            allowSharedKeyAccess     = [string]::Equals($Set.Profile, 'shared-key', [System.StringComparison]::Ordinal)
            allowBlobPublicAccess    = $false
            supportsHttpsTrafficOnly = $true
            minimumTlsVersion        = 'TLS1_2'
            networkAcls              = [ordered]@{ defaultAction = 'Deny'; bypass = 'AzureServices' }
        }
    }
}

function Get-PointName {
    # The name of a recovery point: the last segment of its id (the request names the point, not its path).
    param([Parameter(Mandatory)][string]$PointId)
    $match = [regex]::Match($PointId, '/recoveryPoints/(?<name>[^/]+)\z', $ignoreCase)
    $(if ($match.Success) { $match.Groups['name'].Value } else { $null })
}

function New-BlobRestoreRequest {
    # The request that restores the chosen containers (and, when given, the prefixes) of a vaulted point into the target account, through the system-assigned identity of the vault. DOCUMENTED ONLY:
    # no call of it has been seen against the service, so the names of the members are those of the documentation (the discriminators, the datasource type and the criteria are not in any recorded answer).
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'It builds an object in memory.')]
    param([Parameter(Mandatory)]$Plan, [Parameter(Mandatory)]$Set, [Parameter(Mandatory)]$Target)
    $criteria = [System.Collections.Generic.List[object]]::new()
    foreach ($name in $Set.Container) {
        $item = [ordered]@{ objectType = 'ItemPathBasedRestoreCriteria'; itemPath = $name; isPathRelativeToBackupItem = $true }
        if ($Set.Prefix.Count -gt 0) { $item['subItemPathPrefix'] = [string[]]$Set.Prefix }
        $criteria.Add($item)
    }
    $location = $Plan.Vault.Location
    [ordered]@{
        objectType          = 'AzureBackupRecoveryPointBasedRestoreRequest'
        sourceDataStoreType = 'VaultStore'
        recoveryPointId     = (Get-PointName -PointId ([string]$Plan.Point.recoveryPoint.id))
        identityDetails     = [ordered]@{ useSystemAssignedIdentity = $true }
        restoreTargetInfo   = [ordered]@{
            objectType      = 'ItemLevelRestoreTargetInfo'
            recoveryOption  = 'FailIfExists'
            restoreLocation = $location
            datasourceInfo  = [ordered]@{ objectType = 'Datasource'; datasourceType = "$accountResourceType/blobServices"; resourceID = $Target.Id; resourceLocation = $location; resourceName = $Target.Name; resourceType = $accountResourceType; resourceUri = '' }
            restoreCriteria = $criteria.ToArray()
        }
    }
}

function Get-JobName {
    # The name of a job of the vault from a text that is its name or its full id; $null for anything else.
    param([AllowNull()][object]$Value, [Parameter(Mandatory)][string]$VaultId)
    if ($Value -isnot [string]) { return $null }
    $name = $Value
    if ($name.StartsWith('/', [System.StringComparison]::Ordinal)) {
        $prefix = "$VaultId/jobs/"
        if (-not $name.StartsWith($prefix, [System.StringComparison]::OrdinalIgnoreCase)) { return $null }
        $name = $name.Substring($prefix.Length)
    }
    if (-not [regex]::IsMatch($name, '\A[A-Za-z0-9][A-Za-z0-9._-]{0,127}\z', $invariant)) { return $null }
    $name
}

function Find-RestoreJobName {
    # The name of the restore job: the member jobId of the answer of the request (the answer is the body only, so the job of an answer with no body is not named) or, when there is none, the one job of
    # the operation Restore that the vault started at or after the request. No job, or two, is no answer ($null): the request was sent once and is never sent again.
    param([AllowNull()][object]$Answer, [Parameter(Mandatory)][string]$VaultId, [Parameter(Mandatory)][datetime]$Since)
    $name = Get-JobName -Value (Get-Field -InputObject $Answer -Name 'jobId') -VaultId $VaultId
    if ($null -eq $name) { $name = Get-JobName -Value (Get-Field -InputObject (Get-Field -InputObject $Answer -Name 'properties') -Name 'jobId') -VaultId $VaultId }
    if ($null -ne $name) { return $name }
    # The request was sent (or an earlier call sent it), so a throttle of this read is waited out in place and never leaves the call.
    $vault = $VaultId
    $from = $Since
    $job = @(Invoke-AcceptedRestoreRead -Context $Context -ScriptBlock { Get-AzureBackupJob -Context $Context -VaultId $vault -Since $from -Operation 'Restore' })
    if ($job.Count -ne 1) { return $null }
    Get-JobName -Value $job[0].name -VaultId $VaultId
}

function Get-AccountState {
    # The provisioningState of an answer about the target account, or $null.
    param([AllowNull()][object]$Answer)
    $state = Get-Field -InputObject (Get-Field -InputObject $Answer -Name 'properties') -Name 'provisioningState'
    if ($state -is [string]) { return $state }
    $null
}

function Wait-BlobAccount {
    # The PUT of a storage account is a long-running operation and az rest does not wait for it, so the account is read until it is provisioned: ready, failed (Failed or Canceled) or timeout (the account
    # was not ready within $accountWaitSeconds or before the deadline). The answer of the PUT is judged first, so an account that the PUT already reports as Succeeded costs no read.
    param([AllowNull()][object]$Answer, [Parameter(Mandatory)][string]$AccountId, [Parameter(Mandatory)][datetime]$DeadlineUtc)
    $limit = [datetime]::UtcNow.AddSeconds($accountWaitSeconds)
    if ($DeadlineUtc -lt $limit) { $limit = $DeadlineUtc }
    $state = Get-AccountState -Answer $Answer
    while ($true) {
        if ([string]::Equals($state, 'Succeeded', [System.StringComparison]::Ordinal)) { return 'ready' }
        if ([string]::Equals($state, 'Failed', [System.StringComparison]::Ordinal) -or [string]::Equals($state, 'Canceled', [System.StringComparison]::Ordinal)) { return 'failed' }
        if ([datetime]::UtcNow -ge $limit) { return 'timeout' }
        Start-Sleep -Seconds $accountPollSeconds
        $state = Get-AccountState -Answer (Invoke-TwinResourceRest -Context $Context -Method 'GET' -Path $AccountId)
    }
}

function Get-BlobAccountRead {
    # The target account as the twin door reads it, or $null when it is not there (a 404, or an answer with nothing in it). Any other failure goes up, so that a call never takes for its own what it
    # could not read.
    param([Parameter(Mandatory)][string]$AccountId)
    try { $answer = Invoke-TwinResourceRest -Context $Context -Method 'GET' -Path $AccountId }
    catch {
        if ($_.Exception -is [ScanAzRestFailed] -and [string]::Equals([string]$_.Exception.StatusCode, '404', [System.StringComparison]::Ordinal)) { return $null }
        throw
    }
    $answer
}

function Test-BlobRunAccount {
    # Whether an answer about the target account carries the tag of this run: an account that an earlier call of the run made.
    param([AllowNull()][object]$Account)
    $drill = Get-Field -InputObject (Get-Field -InputObject $Account -Name 'tags') -Name 'drillId'
    $drill -is [string] -and [string]::Equals($drill, [string](Get-Field -InputObject $Context -Name 'RunId'), [System.StringComparison]::Ordinal)
}

function Use-BlobRef {
    # Records the ref of the target account once: the ref that an earlier call of the same run recorded in this context is the same ref.
    param([Parameter(Mandatory)][string]$ResourceId)
    foreach ($candidate in @($Context.Restore.CleanupRefs)) {
        $candidateKind = Get-Field -InputObject $candidate -Name 'kind'
        $candidateId = Get-Field -InputObject $candidate -Name 'resourceId'
        if ($candidateKind -is [string] -and $candidateId -is [string] -and [string]::Equals($candidateKind, 'storage-account', [System.StringComparison]::Ordinal) -and [string]::Equals($candidateId, $ResourceId, [System.StringComparison]::OrdinalIgnoreCase)) { return $candidate }
    }
    Add-RestoreCleanupRef -Context $Context -Kind 'storage-account' -ResourceId $ResourceId
}

function Save-BlobLease {
    # Writes the lease of this restore for the target account of the call: the state, the instant of the request, the vault and, when it is known, the job. The lease is a file
    # of the artifacts folder of the run; when the context has none nothing is written and the call runs as it did before the lease.
    param([Parameter(Mandatory)]$Set, [Parameter(Mandatory)]$Target, [Parameter(Mandatory)][string]$State, [Parameter(Mandatory)][datetime]$RequestedAt, [string]$JobId)
    $argument = @{ Context = $Context; Provider = $providerId; Key = $Target.Id; State = $State; RequestedAt = $RequestedAt; VaultId = $Set.VaultId }
    if (-not [string]::IsNullOrEmpty($JobId)) { $argument['JobId'] = $JobId }
    [void](Set-RestoreLease @argument)
}

function Get-BlobLeaseDecision {
    # What the lease of this restore says that a call does: first (no lease, an abandoned one, one of another vault, or a completed one whose account is gone or carries
    # no tag of the run: the request is sent), unknown (a lease that is only requested, or that names no job: a request of this run was sent and its job is not known, so the job is looked for and no request is
    # sent), resume (accepted: the job is known, and the call goes on from it with no request) or adopt (completed, and the account is there with the tag of the run: nothing is sent or written, and the job
    # is read for its times). Reads the lease and, for a completed one, the account. Returns {Mode, Lease}.
    param([Parameter(Mandatory)]$Set, [Parameter(Mandatory)]$Target)
    $first = [pscustomobject]@{ Mode = 'first'; Lease = $null }
    $lease = Get-RestoreLease -Context $Context -Provider $providerId -Key $Target.Id
    if ($null -eq $lease -or [string]::Equals($lease.State, 'abandoned', [System.StringComparison]::Ordinal)) { return $first }
    if ($null -ne $lease.VaultId -and -not [string]::Equals($lease.VaultId, $Set.VaultId, [System.StringComparison]::OrdinalIgnoreCase)) { return $first }
    if ([string]::Equals($lease.State, 'requested', [System.StringComparison]::Ordinal) -or $null -eq $lease.JobId) { return [pscustomobject]@{ Mode = 'unknown'; Lease = $lease } }
    if ([string]::Equals($lease.State, 'accepted', [System.StringComparison]::Ordinal)) { return [pscustomobject]@{ Mode = 'resume'; Lease = $lease } }
    if (Test-BlobRunAccount -Account (Get-BlobAccountRead -AccountId $Target.Id)) { return [pscustomobject]@{ Mode = 'adopt'; Lease = $lease } }
    $first
}

function Test-BlobNothingLeft {
    # Whether the cleanup of a call left nothing that the call recorded: no removal failed, and every ref that was skipped was not there.
    param([AllowNull()][object]$Cleanup)
    if ($null -eq $Cleanup) { return $true }
    if (@(Get-FieldItem -InputObject $Cleanup -Name 'failed').Count -gt 0) { return $false }
    foreach ($entry in @(Get-FieldItem -InputObject $Cleanup -Name 'skipped')) {
        if (-not [regex]::IsMatch([string](Get-Field -InputObject $entry -Name 'reason'), '\Anot.found\z', $invariant)) { return $false }
    }
    $true
}

function Get-JobVerdict {
    # What the job that Wait-AzureBackupJob returned means: {State, Reason, Detail}. State is complete (Completed), warnings (CompletedWithWarnings) or failed. A job that is still running
    # when the time allowed ends is the failure timeout and is never cancelled; a job that ended Failed or Cancelled is the failure engine-error, named with its error code (a token) and never with
    # the text of its error.
    param([Parameter(Mandatory)]$Job)
    if ($Job.timedOut) { return [pscustomobject]@{ State = 'failed'; Reason = 'timeout'; Detail = 'The restore job was still running when the time allowed ended; it was not cancelled.' } }
    $status = [string]$Job.status
    if ([string]::Equals($status, 'Completed', [System.StringComparison]::Ordinal)) { return [pscustomobject]@{ State = 'complete'; Reason = $null; Detail = $null } }
    if ([string]::Equals($status, 'CompletedWithWarnings', [System.StringComparison]::Ordinal)) { return [pscustomobject]@{ State = 'warnings'; Reason = $null; Detail = $null } }
    $text = "The restore job of the vault ended $status"
    if (Test-Text -Value $Job.errorCode) { $text += ' with the error code ' + [string]$Job.errorCode }
    [pscustomobject]@{ State = 'failed'; Reason = 'engine-error'; Detail = "$text." }
}

function Get-ReplacedCheck {
    # The checks with the check of one id replaced by an unavailable one that gives the reason (a list, returned whole).
    param([Parameter(Mandatory)][object[]]$Check, [Parameter(Mandatory)][string]$Id, [Parameter(Mandatory)][string]$Reason)
    $list = [System.Collections.Generic.List[object]]::new()
    foreach ($entry in $Check) {
        if ([string]::Equals([string]$entry.id, $Id, [System.StringComparison]::Ordinal)) { $list.Add((New-Check -Id $Id -Reason $Reason)) }
        else { $list.Add($entry) }
    }
    , $list.ToArray()
}

function New-FailureResult {
    # The restore-provider-result result of a call that ends in a failure: the reason and the detail, and what is known of the call (the point, the request, the job, the checks that passed).
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'It builds an object in memory.')]
    param([Parameter(Mandatory)]$Run, [Parameter(Mandatory)][string]$Reason, [Parameter(Mandatory)][string]$Detail)
    $part = @{
        failure        = [pscustomobject][ordered]@{ reason = $Reason; detail = $Detail }
        recoveryPoint  = $Run.Point
        requestedAt    = (Format-Instant -Value $Run.RequestedAt)
        jobStartedAt   = (Format-Instant -Value $Run.JobStartedAt)
        jobCompletedAt = (Format-Instant -Value $Run.JobCompletedAt)
    }
    if (@($Run.Check).Count -gt 0) { $part['preflight'] = [pscustomobject]@{ checks = @($Run.Check) } }
    New-BlobResult -Part $part
}

function Complete-BlobRestore {
    # The end of a vaulted restore, for a call that sent the request and for one that took over the job of an earlier call: what the job says, and the restore-provider-result result of a restore that completed (the account and
    # the containers) or the failure that it is. Run.Complete is set for a restore that completed; the account is Run.AccountRef.
    param([Parameter(Mandatory)]$Set, [Parameter(Mandatory)]$Target, [Parameter(Mandatory)]$Run, [Parameter(Mandatory)][object[]]$Check, [AllowNull()][object]$Job)
    if ($null -eq $Job) { return (New-FailureResult -Run $Run -Reason 'engine-error' -Detail 'The restore job could not be identified in the vault, so none was waited for; the request was sent once and is not sent again.') }
    $Run.JobStartedAt = $Job.startTime
    if (-not $Job.timedOut) { $Run.JobCompletedAt = $Job.endTime }
    $verdict = Get-JobVerdict -Job $Job
    if ([string]::Equals($verdict.State, 'failed', [System.StringComparison]::Ordinal)) { return (New-FailureResult -Run $Run -Reason $verdict.Reason -Detail $verdict.Detail) }

    $pointId = [string]$Run.Point.id
    $restored = [System.Collections.Generic.List[object]]::new()
    $restored.Add([pscustomobject][ordered]@{ kind = 'storage-account'; shape = 'files'; resourceId = $Target.Id; restorePointId = $pointId; sourceVaultId = $Set.VaultId })
    foreach ($name in $Set.Container) {
        $restored.Add([pscustomobject][ordered]@{ kind = 'blob-container'; shape = 'files'; resourceId = $Target.Id; container = $name; restorePointId = $pointId; sourceVaultId = $Set.VaultId })
    }
    $finding = @()
    if ([string]::Equals($verdict.State, 'warnings', [System.StringComparison]::Ordinal)) {
        $finding = @([pscustomobject][ordered]@{ id = 'blob-restore-warnings'; severity = 'medium'; category = 'recovery'; title = 'The restore job of the vault ended with warnings: part of the data may not have been restored'; resourceRef = $Target.Id })
    }
    $result = New-BlobResult -Part @{
        recoveryPoint  = $Run.Point
        requestedAt    = (Format-Instant -Value $Run.RequestedAt)
        jobStartedAt   = (Format-Instant -Value $Run.JobStartedAt)
        jobCompletedAt = (Format-Instant -Value $Run.JobCompletedAt)
        dataReadyAt    = (Format-Instant -Value $Run.JobCompletedAt)
        restoredRefs   = $restored.ToArray()
        cleanupRefs    = @($Run.AccountRef)
        findings       = $finding
        preflight      = [pscustomobject]@{ checks = $Check }
    }
    $Run.Complete = $true
    $result
}

function Resume-BlobRestore {
    # A call whose lease says that a request of this run was sent earlier: nothing is sent again, no account is made and no role is granted. The account
    # is the earlier call's, so it is recorded here, never removed by this call and handed over in cleanupRefs. For a restore that is complete the job is read for its times; for one that is not, the job is looked
    # for (a lease that is only requested) and waited for, and the lease becomes completed with the restore.
    param([Parameter(Mandatory)]$Set, [Parameter(Mandatory)]$Target, [Parameter(Mandatory)]$Run, [Parameter(Mandatory)][object[]]$Check, [Parameter(Mandatory)]$Decision, [Parameter(Mandatory)][datetime]$DeadlineUtc)
    $lease = $Decision.Lease
    $accountRef = Use-BlobRef -ResourceId $Target.Id
    $Run.AccountRef = $accountRef
    $Run.Adopted.Add($accountRef)
    $Run.RequestedAt = $lease.RequestedAt
    $jobName = $lease.JobId
    if ([string]::Equals($Decision.Mode, 'unknown', [System.StringComparison]::Ordinal)) {
        $jobName = Find-RestoreJobName -Answer $null -VaultId $Set.VaultId -Since $lease.RequestedAt
        if ($null -eq $jobName) { return (New-FailureResult -Run $Run -Reason 'engine-error' -Detail 'A restore request of this run was sent earlier and its job could not be identified in the vault, so no request was sent again.') }
        Save-BlobLease -Set $Set -Target $Target -State 'accepted' -RequestedAt $lease.RequestedAt -JobId $jobName
    }
    $left = [math]::Max(0.0, ($DeadlineUtc - [datetime]::UtcNow).TotalMinutes)
    $job = Wait-AzureBackupJob -Context $Context -VaultId $Set.VaultId -JobId $jobName -TimeoutMinutes $left -WaitOutThrottle
    $result = Complete-BlobRestore -Set $Set -Target $Target -Run $Run -Check $Check -Job $job
    if ($Run.Complete -and -not [string]::Equals($Decision.Mode, 'adopt', [System.StringComparison]::Ordinal)) { Save-BlobLease -Set $Set -Target $Target -State 'completed' -RequestedAt $lease.RequestedAt }
    $result
}

function Invoke-VaultedRestore {
    # The vaulted restore, in this order: the role is read again (nothing is created on a check that is stale); the lease says whether an earlier call of this run sent the request (then it is not sent again and
    # the job of that request is taken over); the account that this call made is recorded, and then the account is created and waited for; and, inside the role of the vault identity on that account, the restore
    # is validated (the probe that waits for the role to take effect), requested exactly once, and its job is waited for. Returns the restore-provider-result result of a restore that ended (complete or failed) or of one that did
    # not begin; Run holds what the finally of the call needs.
    param([Parameter(Mandatory)]$Plan, [Parameter(Mandatory)]$Set, [Parameter(Mandatory)]$Target, [Parameter(Mandatory)]$Run, [Parameter(Mandatory)][object[]]$Check)
    $definition = Get-BlobRoleDefinition -TwinGroupId (Get-TwinGroupId)
    if ($null -ne $definition.Reason) {
        $replaced = Get-ReplacedCheck -Check $Check -Id 'role' -Reason $definition.Reason
        return (New-BlobResult -Part @{ preflight = [pscustomobject]@{ checks = $replaced } })
    }
    $deadline = Get-BlobDeadline -Set $Set
    $decision = Get-BlobLeaseDecision -Set $Set -Target $Target
    if (-not [string]::Equals($decision.Mode, 'first', [System.StringComparison]::Ordinal)) {
        return (Resume-BlobRestore -Set $Set -Target $Target -Run $Run -Check $Check -Decision $decision -DeadlineUtc $deadline)
    }
    # What exists already is the earlier call's: it is handed over and never removed by a call that fails. The read comes before the ref is recorded.
    $present = Get-BlobAccountRead -AccountId $Target.Id
    $accountRef = Use-BlobRef -ResourceId $Target.Id
    $Run.AccountRef = $accountRef
    if (Test-BlobRunAccount -Account $present) { $Run.Adopted.Add($accountRef) }
    else { $Run.Ref.Add($accountRef) }
    $tag = Get-ForgeRunTag -RunId ([string](Get-Field -InputObject $Context -Name 'RunId')) -TtlMinutes (Get-RunTtl)
    $created = Invoke-TwinResourceRest -Context $Context -Method 'PUT' -Path $Target.Id -Body (New-AccountBody -Vault $Plan.Vault -Set $Set -Tag $tag)
    $account = Wait-BlobAccount -Answer $created -AccountId $Target.Id -DeadlineUtc $deadline
    if ([string]::Equals($account, 'failed', [System.StringComparison]::Ordinal)) { return (New-FailureResult -Run $Run -Reason 'engine-error' -Detail 'The target storage account was not provisioned.') }
    if ([string]::Equals($account, 'timeout', [System.StringComparison]::Ordinal)) { return (New-FailureResult -Run $Run -Reason 'timeout' -Detail 'The target storage account was not provisioned in time.') }

    $request = New-BlobRestoreRequest -Plan $Plan -Set $Set -Target $Target
    $validation = @{ restoreRequestObject = $request }
    $instancePath = $Plan.InstanceId
    $probe = {
        try {
            $null = Invoke-AzureBackupRest -Context $Context -Method 'POST' -Path "$instancePath/validateRestore" -Body $validation
            $Run.ProbeError = $null
            $true
        }
        catch {
            $Run.ProbeError = $_
            $false
        }
    }
    $restore = {
        $at = [datetime]::UtcNow
        # The lease is written just before the request, so that a call that is repeated for this run finds it. A refusal that proves the service did not take the request frees
        # the lease for a new one; any other failure leaves it requested, and the next call looks for the job.
        Save-BlobLease -Set $Set -Target $Target -State 'requested' -RequestedAt $at
        $Run.LeaseOwned = $true
        try { $answer = Invoke-AzureBackupRest -Context $Context -Method 'POST' -Path "$instancePath/restore" -Body $request }
        catch {
            $failure = $_
            if (Test-RestoreRequestRefused -ErrorRecord $failure) {
                try { Save-BlobLease -Set $Set -Target $Target -State 'abandoned' -RequestedAt $at }
                catch { $Run.LeaseFailure = $_.Exception.GetType().Name }
            }
            throw $failure
        }
        $Run.RequestedAt = $at
        $name = Find-RestoreJobName -Answer $answer -VaultId $Set.VaultId -Since $at
        if ($null -eq $name) { return [pscustomobject]@{ Job = $null } }
        Save-BlobLease -Set $Set -Target $Target -State 'accepted' -RequestedAt $at -JobId $name
        $left = [math]::Max(0.0, ($deadline - [datetime]::UtcNow).TotalMinutes)
        $waited = Wait-AzureBackupJob -Context $Context -VaultId $Set.VaultId -JobId $name -TimeoutMinutes $left -WaitOutThrottle
        $Run.JobTerminal = -not $waited.timedOut
        [pscustomobject]@{ Job = $waited }
    }
    # The role exactly as it was read: its id and all its actions. The helper judges this list, so it is never a subset (Get-BlobRoleDefinition).
    $role = @{ Id = $definition.Id; Actions = $definition.Actions }
    $step = Invoke-WithRestoreRole -PrincipalId $Plan.Vault.PrincipalId -Scope $Target.Id -RoleDefinition $role -PropagationBudgetSeconds $Set.BudgetSeconds -Probe $probe -DeadlineUtc $deadline -Context $Context -ScriptBlock $restore
    if (-not [string]::Equals([string]$step.State, 'completed', [System.StringComparison]::Ordinal)) {
        if ([string]::Equals([string]$step.Reason, 'timeout', [System.StringComparison]::Ordinal)) { return (New-FailureResult -Run $Run -Reason 'timeout' -Detail 'The time allowed ended before the role of the vault identity took effect.') }
        # The role helper takes every error of the probe for "not yet": a throttle that ended the wait is the typed error that the engine maps, not a role that never came.
        if ($null -ne $Run.ProbeError -and $Run.ProbeError.Exception -is [AzureBackupThrottled]) { throw $Run.ProbeError }
        return (New-FailureResult -Run $Run -Reason 'role' -Detail 'The vault identity did not get its role on the target account in time.')
    }

    $job = Get-Field -InputObject $step.Value -Name 'Job'
    $result = Complete-BlobRestore -Set $Set -Target $Target -Run $Run -Check $Check -Job $job
    if ($Run.Complete) { Save-BlobLease -Set $Set -Target $Target -State 'completed' -RequestedAt $Run.RequestedAt }
    $result
}

# ---- the call ----

function Get-RefusedOutput {
    # The answer of a call that is refused for a reason of the options or of the backup: the check customer-config. Nothing was created.
    param([Parameter(Mandatory)][string]$Reason)
    $refused = @((New-Check -Id 'customer-config' -Reason $Reason))
    if ($Preflight) { return [pscustomobject]@{ checks = $refused } }
    New-BlobResult -Part @{ preflight = [pscustomobject]@{ checks = $refused } }
}

function Invoke-BlobCall {
    # What the backup is, the checks, and the answer: {checks} for a pre-flight; for a call the result of the restore (a vaulted backup), of in-place-only (an operational one) or of the check that is
    # unavailable.
    param([Parameter(Mandatory)]$Set, [Parameter(Mandatory)]$Target, [Parameter(Mandatory)]$Run)
    $plan = Get-BlobPlan -Set $Set
    if ($null -ne $plan.Problem) { return (Get-RefusedOutput -Reason $plan.Problem) }
    if ([string]::Equals([string]$plan.Kind, 'vaulted', [System.StringComparison]::Ordinal)) {
        if ($Set.Container.Count -eq 0) { return (Get-RefusedOutput -Reason 'containers-required') }
        $Run.Point = $plan.Point.recoveryPoint
    }
    $check = Get-BlobCheck -Plan $plan -Set $Set
    $Run.Check = $check
    if ($Preflight) { return [pscustomobject]@{ checks = $check } }
    if (@($check | Where-Object { [string]::Equals([string]$_.state, 'unavailable', [System.StringComparison]::Ordinal) }).Count -gt 0) {
        return (New-BlobResult -Part @{ preflight = [pscustomobject]@{ checks = $check } })
    }
    if ([string]::Equals([string]$plan.Kind, 'operational', [System.StringComparison]::Ordinal)) { return (New-OperationalResult -Plan $plan) }
    Invoke-VaultedRestore -Plan $plan -Set $Set -Target $Target -Run $Run -Check $check
}

function Get-CleanupLeft {
    # The refs that the executor neither removed nor found already gone (all of them when it did not answer): a list, returned whole. The name of the list is not Ref: a loop variable of that name
    # would be the same variable (names are not case sensitive) and would take the type of the parameter.
    param([Parameter(Mandatory)][object[]]$Created, [AllowNull()][object]$Outcome)
    $gone = [System.Collections.Generic.List[object]]::new()
    foreach ($bucket in @('removed', 'skipped')) {
        foreach ($entry in @(Get-FieldItem -InputObject $Outcome -Name $bucket)) { $gone.Add($entry) }
    }
    $left = [System.Collections.Generic.List[object]]::new()
    foreach ($ref in $Created) {
        $found = $false
        foreach ($entry in $gone) {
            if ($null -ne $entry -and [string]::Equals([string]$entry.kind, [string]$ref.kind, [System.StringComparison]::Ordinal) -and [string]::Equals([string]$entry.resourceId, [string]$ref.resourceId, [System.StringComparison]::OrdinalIgnoreCase)) { $found = $true; break }
        }
        if (-not $found) { $left.Add($ref) }
    }
    , $left.ToArray()
}

# The options are read here, once and by literal name (the names that the descriptor declares); no function of this file reads the table of the caller.
$optionValue = @{
    containers               = $Options['containers']
    index                    = $Options['index']
    prefixes                 = $Options['prefixes']
    propagationBudgetSeconds = $Options['propagationBudgetSeconds']
    recoveryPoint            = $Options['recoveryPoint']
    sourceStorageAccountId   = $Options['sourceStorageAccountId']
    stagingProfile           = $Options['stagingProfile']
    timeoutMinutes           = $Options['timeoutMinutes']
    vaultId                  = $Options['vaultId']
}
$set = Get-BlobOptionSet -Value $optionValue
if ($null -ne $set.Problem) { return (Get-RefusedOutput -Reason $set.Problem) }
$target = Get-TargetAccount -Set $set
if ([string]::Equals($target.Id, $set.SourceId, [System.StringComparison]::OrdinalIgnoreCase)) { return (Get-RefusedOutput -Reason 'target-is-source') }

# What this call created is removed here and nowhere else, whatever ends it: a failure, a deadline or an error that is let through (a throttle, a role that cannot be revoked). What an earlier call of the
# run made (the account that the call finds, or that the lease names) is Adopted: it is never removed by this call and is handed over in cleanupRefs.
$run = [pscustomobject]@{ Ref = [System.Collections.Generic.List[object]]::new(); Adopted = [System.Collections.Generic.List[object]]::new(); AccountRef = $null; Complete = $false; Point = $null; Check = @(); RequestedAt = $null; JobStartedAt = $null; JobCompletedAt = $null; ProbeError = $null; LeaseOwned = $false; JobTerminal = $false; LeaseFailure = $null }
$outcome = $null
$cleanup = $null
try {
    $outcome = Invoke-BlobCall -Set $set -Target $target -Run $run
}
catch {
    if ($_.Exception -isnot [ScanDeadlineExceeded]) { throw }
    if ($Preflight) { $outcome = [pscustomobject]@{ checks = @((New-Check -Id 'timeout' -Reason 'timeout')) } }
    else { $outcome = New-FailureResult -Run $run -Reason 'timeout' -Detail 'The time allowed for the call ended.' }
}
finally {
    if ($run.Ref.Count -gt 0 -and -not $run.Complete) { $cleanup = Invoke-RestoreCleanup -CleanupRefs $run.Ref.ToArray() -Context $Context -WhatIf:$false }
}
if (-not $run.Complete -and ($run.Ref.Count -gt 0 -or $run.Adopted.Count -gt 0)) {
    $left = @()
    if ($run.Ref.Count -gt 0) { $left = Get-CleanupLeft -Created $run.Ref.ToArray() -Outcome $cleanup }
    $outcome.cleanupRefs = @($left) + @($run.Adopted.ToArray())
    if ($left.Count -gt 0) {
        $outcome.findings = @($outcome.findings) + @([pscustomobject][ordered]@{ id = 'blob-target-account-left'; severity = 'high'; category = 'recovery'; title = 'The target storage account of the restore could not be removed; its cleanup ref stays with the result'; resourceRef = $target.Id })
    }
}
# The lease of a call that began it and did not complete: when its job is over and the cleanup left nothing, nothing of the request is left and a retry may send it again. A job that is still running, one that
# was never named and a cleanup that left something keep the lease, so that the next call finds the job and never sends the request twice.
if (-not $run.Complete -and $run.LeaseOwned -and $run.JobTerminal -and (Test-BlobNothingLeft -Cleanup $cleanup)) {
    try { Save-BlobLease -Set $set -Target $target -State 'abandoned' -RequestedAt $run.RequestedAt }
    catch { $run.LeaseFailure = $_.Exception.GetType().Name }
}
$outcome
