#Requires -Version 7.4

# AzureBackupRecoveryPoint.psm1: the choice of an Azure Backup recovery point and the rules of where it may be restored.
#
#   Select-AzureBackupRecoveryPoint     the point to restore from a list of normalized points: the newest valid one, never after the bound, an exact id wins,
#                                       and a preference of the tier (snapshot-first, snapshot-only, vault-only) that decides which copy of the point is read.
#   Test-AzureBackupRestoreEligibility  whether a point of a tier may be restored into a target: subscription, tenant and region rules, all documented
#                                       (Cross Subscription Restore and Cross Region Restore), and a retention rule; a fact that is not given is unknown, and an
#                                       unknown fact never lets a restore through.
#   Get-AzureBackupRestoreTarget        the isolated-subscription pattern: where the twin sits, and the tier that a restore into it may read.
#
# Every function is pure. They take plain objects (a dictionary and an object read the same, an absent member reads as absent and never throws), they change
# nothing they are given, they read no clock (the callers pass the time), and they reach nothing: the module imports no module, names no door toward Azure and
# no az, so a vault, a policy or a redundancy setting is never even read here, let alone changed. The file is ASCII.

Set-StrictMode -Version Latest

# What a vault read shows (the property paths vaultCsrPropertyPath and vaultCrrPropertyPath) and the redundancy member of the same read, kept here and
# nowhere else.
$script:VaultCsrPropertyPath = 'properties.restoreSettings.crossSubscriptionRestoreSettings.crossSubscriptionRestoreState'
$script:VaultCrrPropertyPath = 'properties.redundancySettings.crossRegionRestore'
$script:VaultRedundancyPropertyPath = 'properties.redundancySettings.standardTierStorageRedundancy'

# Whether a restore can be forced to read the vault tier of a point that still has its snapshot. It is documented only and
# not observed, so it is an assumption (false) until a live restore shows it: while it is false, vault-only chooses only a point whose snapshot is gone, so that a drill
# that asks for the vault tier never tests the snapshot tier without saying so.
$script:VaultTierForcedRestore = $false

$script:PreferenceWord = [string[]]@('snapshot-first', 'snapshot-only', 'vault-only')
$script:ConsistencyWord = [string[]]@('application', 'file-system', 'crash', 'unknown')
$script:DefaultSource = 'azure-backup'
$script:Invariant = [System.Text.RegularExpressions.RegexOptions]::CultureInvariant
$script:InstantPattern = '\A[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}(?:\.[0-9]{1,7})?(?:Z|[+-][0-9]{2}:[0-9]{2})?\z'
$script:InstantFormat = [string[]]@('yyyy-MM-ddTHH:mm:ss', 'yyyy-MM-ddTHH:mm:ss.FFFFFFF', 'yyyy-MM-ddTHH:mm:ssK', 'yyyy-MM-ddTHH:mm:ss.FFFFFFFK')

# The words of a tier entry of the two families of recovery point (the Recovery Services words are the manifest's tierEnum; the Data Protection words and the
# state COMMITTED are documented and not yet observed). The family of a point decides which row reads it; a point of another family is not read.
$script:TierRule = [System.Collections.Generic.Dictionary[string, hashtable]]::new([System.StringComparer]::Ordinal)
$script:TierRule['RecoveryServices'] = @{ Valid = 'Valid'; Snapshot = 'InstantRP'; Vault = 'HardenedRP'; Archive = 'ArchivedRP' }
$script:TierRule['DataProtection'] = @{ Valid = 'COMMITTED'; Snapshot = 'OperationalStore'; Vault = 'VaultStore'; Archive = 'ArchiveStore' }

# The findings of the module: id, severity and category, one block. A finding carries text only: the numbers are in the title.
$script:FindingRule = [System.Collections.Generic.Dictionary[string, hashtable]]::new([System.StringComparer]::Ordinal)
$script:FindingRule['snapshot-retention-expired'] = @{ Severity = 'info'; Category = 'recovery' }
$script:FindingRule['recovery-point-unavailable'] = @{ Severity = 'medium'; Category = 'recovery' }
$script:FindingRule['retention-no-usable-copy'] = @{ Severity = 'medium'; Category = 'recovery' }
$script:FindingRule['retention-tier-gone'] = @{ Severity = 'medium'; Category = 'recovery' }
$script:FindingRule['cross-tenant'] = @{ Severity = 'medium'; Category = 'recovery' }
$script:FindingRule['tenant-unverified'] = @{ Severity = 'info'; Category = 'configuration' }
$script:FindingRule['subscription-unknown'] = @{ Severity = 'medium'; Category = 'recovery' }
$script:FindingRule['csr-snapshot-tier'] = @{ Severity = 'medium'; Category = 'recovery' }
$script:FindingRule['csr-tier-unknown'] = @{ Severity = 'medium'; Category = 'recovery' }
$script:FindingRule['csr-vault-disabled'] = @{ Severity = 'medium'; Category = 'configuration' }
$script:FindingRule['csr-vault-permanently-disabled'] = @{ Severity = 'medium'; Category = 'configuration' }
$script:FindingRule['csr-vault-state-unknown'] = @{ Severity = 'medium'; Category = 'configuration' }
$script:FindingRule['csr-ade'] = @{ Severity = 'medium'; Category = 'recovery' }
$script:FindingRule['csr-cmk'] = @{ Severity = 'medium'; Category = 'recovery' }
$script:FindingRule['csr-unmanaged-disk'] = @{ Severity = 'medium'; Category = 'recovery' }
$script:FindingRule['csr-fact-unknown'] = @{ Severity = 'medium'; Category = 'recovery' }
$script:FindingRule['region-unknown'] = @{ Severity = 'medium'; Category = 'recovery' }
$script:FindingRule['region-mismatch'] = @{ Severity = 'medium'; Category = 'recovery' }
$script:FindingRule['cross-region-restore'] = @{ Severity = 'info'; Category = 'recovery' }
$script:FindingRule['tier-changed'] = @{ Severity = 'info'; Category = 'recovery' }
$script:FindingRule['subnet-unresolved'] = @{ Severity = 'info'; Category = 'configuration' }

# The documented states of the Cross Subscription Restore property, the one value of the redundancy and of the Cross Region Restore flag that allow it, and
# which facts of the source a vault-tier restore into another subscription needs, by the kind of the point: ADE (the point's isEncrypted), a CMK-encrypted disk
# and an unmanaged disk (Options.isCmkEncrypted and Options.hasUnmanagedDisk; the normalized point carries no flag for them). A point of a kind that is not
# in the table is judged as a VM, the strictest.
$script:CsrEnabledState = 'Enabled'
$script:CsrDisabledState = 'Disabled'
$script:CsrPermanentState = 'PermanentlyDisabled'
$script:GeoRedundancy = 'GeoRedundant'
$script:CrrEnabledState = 'Enabled'
$script:CsrFactByKind = [System.Collections.Generic.Dictionary[string, string[]]]::new([System.StringComparer]::Ordinal)
$script:CsrFactByKind['vm'] = [string[]]@('ade', 'cmk', 'unmanaged')
$script:CsrFactByKind['datasource'] = [string[]]@('cmk')
$script:CsrFactByKind['files'] = [string[]]@()
$script:RecoveryServicesNamespace = '/providers/Microsoft.RecoveryServices/'
$script:DataProtectionNamespace = '/providers/Microsoft.DataProtection/'
$script:CsrFactRule = [System.Collections.Generic.Dictionary[string, hashtable]]::new([System.StringComparer]::Ordinal)
$script:CsrFactRule['ade'] = @{ Source = 'Point'; Member = 'isEncrypted'; Input = 'point.isEncrypted'; Finding = 'csr-ade'; Title = 'The protected VM is encrypted with Azure Disk Encryption, and Cross Subscription Restore does not support it.' }
$script:CsrFactRule['cmk'] = @{ Source = 'Options'; Member = 'isCmkEncrypted'; Input = 'options.isCmkEncrypted'; Finding = 'csr-cmk'; Title = 'A disk is encrypted with a customer-managed key, and Cross Subscription Restore does not support it.' }
$script:CsrFactRule['unmanaged'] = @{ Source = 'Options'; Member = 'hasUnmanagedDisk'; Input = 'options.hasUnmanagedDisk'; Finding = 'csr-unmanaged-disk'; Title = 'The recovery point holds an unmanaged disk (a legacy VM), and Cross Subscription Restore does not support it.' }

# ---- small readers ----

function Get-InputMember {
    <#
    .SYNOPSIS
        One member of an object or a dictionary, or $null when it is not there; never an error, whatever the shape of the input. A list is returned whole.
    #>
    [CmdletBinding()]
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

function ConvertTo-InstantUtc {
    <#
    .SYNOPSIS
        An instant as a UTC [datetime], or $null when the value names none. A [datetime] of unspecified kind and a text with no zone are UTC; a text
        counts only in the form yyyy-MM-ddTHH:mm:ss with at most seven fractional digits and optionally Z or an offset.
    #>
    [CmdletBinding()]
    param([AllowNull()][object]$Value)

    if ($Value -is [datetime]) {
        if ($Value.Kind -eq [System.DateTimeKind]::Local) { return $Value.ToUniversalTime() }
        return [datetime]::SpecifyKind($Value, [System.DateTimeKind]::Utc)
    }
    if ($Value -is [datetimeoffset]) { return $Value.UtcDateTime }
    if ($Value -isnot [string]) { return $null }
    if (-not [regex]::IsMatch($Value, $script:InstantPattern, $script:Invariant)) { return $null }
    $parsed = [datetime]::MinValue
    $styles = [System.Globalization.DateTimeStyles]::AssumeUniversal -bor [System.Globalization.DateTimeStyles]::AdjustToUniversal
    if (-not [datetime]::TryParseExact($Value, $script:InstantFormat, [cultureinfo]::InvariantCulture, $styles, [ref]$parsed)) { return $null }
    $parsed
}

function New-RestoreFinding {
    <#
    .SYNOPSIS
        A finding of the closed shape of the restore-provider-result contract (id, severity, category, title, and optionally resourceRef and remediation); the severity and the category come from
        the table of the module, and an id that the table does not hold is a defect of the module.
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'It builds an object in memory.')]
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][string]$Id,
        [Parameter(Mandatory)][string]$Title,
        [string]$ResourceRef = '',
        [string]$Remediation = ''
    )

    $rule = $null
    if (-not $script:FindingRule.TryGetValue($Id, [ref]$rule)) { throw [System.InvalidOperationException]::new('A finding id that the table of the module does not hold was asked for.') }
    $finding = [ordered]@{ id = $Id; severity = $rule.Severity; category = $rule.Category; title = $Title }
    if ($ResourceRef.Length -gt 0) { $finding['resourceRef'] = $ResourceRef }
    if ($Remediation.Length -gt 0) { $finding['remediation'] = $Remediation }
    [pscustomobject]$finding
}

# ---- the choice of a point ----

function Get-PointCopy {
    <#
    .SYNOPSIS
        Which copies of a normalized point are Valid: {Known, Present, SnapshotType, VaultType, HasSnapshot, HasVault}. Known is false when the family of the point is
        not one of the two that the module reads; Present is false when the point has no tiers member at all. Only the word Valid (COMMITTED for a Backup vault) is
        Valid, an archive entry is never a copy that is chosen, and the words are compared ordinally.
    #>
    [CmdletBinding()]
    param([AllowNull()][object]$Point)

    $family = Get-InputMember -InputObject $Point -Name 'family'
    $rule = $null
    $known = ($family -is [string] -and $script:TierRule.TryGetValue($family, [ref]$rule))
    $entries = Get-InputMember -InputObject $Point -Name 'tiers'
    $present = ($null -ne $entries)
    if ($present -and $entries -isnot [System.Collections.IList] -and ($entries -is [pscustomobject] -or $entries -is [System.Collections.IDictionary])) { $entries = @($entries) }
    $snapshotType = $null
    $vaultType = $null
    if ($known -and $entries -is [System.Collections.IList]) {
        foreach ($entry in $entries) {
            $type = Get-InputMember -InputObject $entry -Name 'type'
            $status = Get-InputMember -InputObject $entry -Name 'status'
            if ($type -isnot [string] -or $status -isnot [string]) { continue }
            if (-not [string]::Equals($status, $rule.Valid, [System.StringComparison]::Ordinal)) { continue }
            if ([string]::Equals($type, $rule.Snapshot, [System.StringComparison]::Ordinal)) { $snapshotType = $rule.Snapshot }
            if ([string]::Equals($type, $rule.Vault, [System.StringComparison]::Ordinal)) { $vaultType = $rule.Vault }
        }
    }
    [pscustomobject]@{
        Known        = $known
        Present      = $present
        SnapshotType = $snapshotType
        VaultType    = $vaultType
        HasSnapshot  = ($null -ne $snapshotType)
        HasVault     = ($null -ne $vaultType)
    }
}

function Get-PointRecord {
    <#
    .SYNOPSIS
        What the selection reads of one normalized point: its id, its instant, its family and which of its copies are Valid; $null when the point cannot be read
        (not an object, no id, no instant, a family that the module does not know). Only the word Valid (COMMITTED for a Backup vault) is Valid, compared ordinally.
    #>
    [CmdletBinding()]
    param([AllowNull()][object]$Point)

    if ($Point -isnot [pscustomobject] -and $Point -isnot [System.Collections.IDictionary]) { return $null }
    $recoveryPoint = Get-InputMember -InputObject $Point -Name 'recoveryPoint'
    $id = Get-InputMember -InputObject $recoveryPoint -Name 'id'
    if ($id -isnot [string] -or $id.Length -eq 0) { return $null }
    $time = ConvertTo-InstantUtc -Value (Get-InputMember -InputObject $Point -Name 'createdAtUtc')
    if ($null -eq $time) { $time = ConvertTo-InstantUtc -Value (Get-InputMember -InputObject $recoveryPoint -Name 'createdAt') }
    if ($null -eq $time) { return $null }
    $copy = Get-PointCopy -Point $Point
    if (-not $copy.Known) { return $null }
    [pscustomobject]@{
        Point         = $Point
        RecoveryPoint = $recoveryPoint
        Id            = $id
        TimeUtc       = $time
        SnapshotType  = $copy.SnapshotType
        VaultType     = $copy.VaultType
        HasSnapshot   = $copy.HasSnapshot
        HasVault      = $copy.HasVault
    }
}

function Find-BestPointRecord {
    <#
    .SYNOPSIS
        The record that wins: the newest instant, and when two are of the same instant the smaller id (compared ordinally, ignoring letter case, because an
        Azure resource id is case-insensitive). The rule is a total order, so the answer does not depend on the order of the list.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Record)

    $best = $null
    foreach ($record in $Record) {
        if ($null -eq $best) { $best = $record; continue }
        $order = [datetime]::Compare($record.TimeUtc, $best.TimeUtc)
        if ($order -gt 0 -or ($order -eq 0 -and [string]::Compare($record.Id, $best.Id, [System.StringComparison]::OrdinalIgnoreCase) -lt 0)) { $best = $record }
    }
    $best
}

function Copy-PointWithRecoveryPoint {
    <#
    .SYNOPSIS
        A copy of a normalized point (every member as it is) whose recoveryPoint member is the given one; the point that was given is not touched.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([Parameter(Mandatory)][object]$Point, [Parameter(Mandatory)][object]$RecoveryPoint)

    $member = [ordered]@{}
    if ($Point -is [System.Collections.IDictionary]) { foreach ($key in $Point.Keys) { $member[[string]$key] = $Point[$key] } }
    else { foreach ($property in $Point.PSObject.Properties) { $member[$property.Name] = $property.Value } }
    $member['recoveryPoint'] = $RecoveryPoint
    [pscustomobject]$member
}

function Select-AzureBackupRecoveryPoint {
    <#
    .SYNOPSIS
        Chooses the recovery point to restore from, and the tier to read it from, among normalized points (ConvertTo-RestoreRecoveryPoint).

    .DESCRIPTION
        A point is a candidate when it can be read, is not after the bound, and has a Valid snapshot copy (InstantRP, OperationalStore) or a Valid vault copy
        (HardenedRP, VaultStore); an archive copy, a Deleted or Rehydrated entry and a word that nobody documented are never a copy that is chosen. The bound is
        the earlier of At and Now (not after: a point created at the bound is a candidate); with neither there is no bound. An exact RecoveryPointId wins over the
        bound and over every other point, and the preference still decides which copy of that point is read.

        snapshot-first (the default) reads the newest point that has a snapshot, and when no candidate has one it reads the newest vault copy and says so
        with the finding snapshot-retention-expired (the measured RTO is then that of the vault tier). snapshot-only reads the newest point that has a snapshot
        and is unavailable(retention) when there is none. vault-only reads the newest vault copy; while a restore cannot be forced to the vault tier for a point that
        still has its snapshot (VaultTierForcedRestore, not known until a live restore shows it) it reads only a point whose snapshot is gone, and is unavailable(retention) when
        there is none. The newest is the newest instant, and two of the same instant resolve to the smaller id, in whatever order the list comes.

        The result's tier is the tier that was selected, which is not always the default tier of the point; tierNative is the service's word of the copy
        that was read. The consistency is the point's own when it is one of the four words of the contract and unknown otherwise: it is never guessed.

    .PARAMETER Points
        Normalized points. An item that is not an object or a dictionary, or has no id, no instant or a family that is not known, is not read.

    .PARAMETER Preference
        snapshot-first (default), snapshot-only or vault-only, compared ordinally and case-sensitively; any other value is an ArgumentException.

    .PARAMETER At
        The latest instant that the point may have: a [datetime], a [datetimeoffset] or text (yyyy-MM-ddTHH:mm:ss, up to seven fractional digits, Z or an offset;
        a value with no zone is UTC). Anything else is an ArgumentException.

    .PARAMETER RecoveryPointId
        The full resource id of the point (compared ignoring letter case). $null means no id; anything else that is not a text with a character is an ArgumentException.

    .PARAMETER Now
        The instant of the caller's clock, in the forms of At. The function reads no clock itself.

    .OUTPUTS
        available, reason (retention when nothing is available, else $null), preference, fellBack, candidateCount (the points that were candidates), tier and
        tierNative (the copy that was selected), recoveryPoint (the recoveryPoint of the restore-provider-result contract with that tier), point (a copy of the normalized point whose
        recoveryPoint is that one, so that the next function reads the tier that was selected) and findings (restore-provider-result findings; a list, empty when there is none).
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][AllowNull()][AllowEmptyCollection()][object[]]$Points,
        [AllowNull()][object]$Preference = 'snapshot-first',
        [AllowNull()][object]$At = $null,
        [AllowNull()][object]$RecoveryPointId = $null,
        [AllowNull()][object]$Now = $null
    )

    $preferenceWord = $null
    foreach ($word in $script:PreferenceWord) {
        if ($Preference -is [string] -and [string]::Equals($word, $Preference, [System.StringComparison]::Ordinal)) { $preferenceWord = $word }
    }
    if ($null -eq $preferenceWord) { throw [System.ArgumentException]::new('The preference is one of snapshot-first, snapshot-only and vault-only.', 'Preference') }

    $bound = $null
    foreach ($pair in @(@('At', $At), @('Now', $Now))) {
        if ($null -eq $pair[1]) { continue }
        $instant = ConvertTo-InstantUtc -Value $pair[1]
        if ($null -eq $instant) { throw [System.ArgumentException]::new("$($pair[0]) is an instant: a date and time with seconds, and Z or an offset.", $pair[0]) }
        if ($null -eq $bound -or [datetime]::Compare($instant, $bound) -lt 0) { $bound = $instant }
    }
    $exactId = $null
    if ($null -ne $RecoveryPointId) {
        if ($RecoveryPointId -isnot [string] -or $RecoveryPointId.Trim().Length -eq 0) { throw [System.ArgumentException]::new('RecoveryPointId is the full resource id of the point, or $null.', 'RecoveryPointId') }
        $exactId = $RecoveryPointId
    }

    $readable = [System.Collections.Generic.List[object]]::new()
    foreach ($point in @($Points)) {
        $record = Get-PointRecord -Point $point
        if ($null -ne $record) { $readable.Add($record) }
    }
    $window = [System.Collections.Generic.List[object]]::new()
    foreach ($record in $readable) {
        if ($null -ne $exactId) { if ([string]::Equals($record.Id, $exactId, [System.StringComparison]::OrdinalIgnoreCase)) { $window.Add($record) } }
        elseif ($null -eq $bound -or [datetime]::Compare($record.TimeUtc, $bound) -le 0) { $window.Add($record) }
    }
    $candidate = @($window | Where-Object { $_.HasSnapshot -or $_.HasVault })

    $chosen = $null
    $tier = $null
    $native = $null
    $fellBack = $false
    $cause = $null
    if ($readable.Count -eq 0) { $cause = 'none that can be read was given' }
    elseif ($window.Count -eq 0) { $cause = $(if ($null -ne $exactId) { 'the requested one is not among those given' } else { 'none is at or before the requested time' }) }
    elseif ($candidate.Count -eq 0) {
        $cause = $(if ($null -ne $exactId) { 'the requested one has no valid snapshot or vault copy' } else { "none of the $($window.Count.ToString([cultureinfo]::InvariantCulture)) point(s) in the requested window has a valid snapshot or vault copy" })
    }
    else {
        $count = $candidate.Count.ToString([cultureinfo]::InvariantCulture)
        $withSnapshot = @($candidate | Where-Object { $_.HasSnapshot })
        $withVault = @($candidate | Where-Object { $_.HasVault })
        if ([string]::Equals($preferenceWord, 'vault-only', [System.StringComparison]::Ordinal)) {
            $pool = @($withVault | Where-Object { $script:VaultTierForcedRestore -or -not $_.HasSnapshot })
            $chosen = Find-BestPointRecord -Record $pool
            if ($null -ne $chosen) { $tier = 'vault'; $native = $chosen.VaultType }
            elseif ($withVault.Count -eq 0) { $cause = "none of the $count candidate point(s) has a valid vault copy" }
            else { $cause = 'every vault copy belongs to a point that still has its snapshot, and a restore cannot be forced to the vault tier' }
        }
        else {
            $chosen = Find-BestPointRecord -Record $withSnapshot
            if ($null -ne $chosen) { $tier = 'snapshot'; $native = $chosen.SnapshotType }
            elseif ([string]::Equals($preferenceWord, 'snapshot-first', [System.StringComparison]::Ordinal)) {
                $chosen = Find-BestPointRecord -Record $withVault
                $tier = 'vault'
                $native = $chosen.VaultType
                $fellBack = $true
            }
            else { $cause = "none of the $count candidate point(s) has a valid snapshot copy" }
        }
    }

    $findings = [System.Collections.Generic.List[object]]::new()
    $recoveryPoint = $null
    $point = $null
    if ($null -ne $chosen) {
        $consistency = Get-InputMember -InputObject $chosen.RecoveryPoint -Name 'consistency'
        $consistencyWord = 'unknown'
        foreach ($word in $script:ConsistencyWord) { if ($consistency -is [string] -and [string]::Equals($word, $consistency, [System.StringComparison]::Ordinal)) { $consistencyWord = $word } }
        $source = Get-InputMember -InputObject $chosen.RecoveryPoint -Name 'source'
        if ($source -isnot [string] -or $source.Length -eq 0) { $source = $script:DefaultSource }
        $createdAt = $chosen.TimeUtc.ToString('o', [cultureinfo]::InvariantCulture)
        $recoveryPoint = [pscustomobject][ordered]@{ id = $chosen.Id; createdAt = $createdAt; tier = $tier; tierNative = $native; consistency = $consistencyWord; source = $source }
        $point = Copy-PointWithRecoveryPoint -Point $chosen.Point -RecoveryPoint $recoveryPoint
        if ($fellBack) {
            $title = "No recovery point of the snapshot tier is left among the $($candidate.Count.ToString([cultureinfo]::InvariantCulture)) candidate point(s), so the restore reads the vault tier ($native) of the point created at $createdAt; a vault-tier restore takes longer than a snapshot restore, so the measured RTO is that of the vault tier."
            $findings.Add((New-RestoreFinding -Id 'snapshot-retention-expired' -Title $title -ResourceRef $chosen.Id))
        }
    }
    else {
        $findings.Add((New-RestoreFinding -Id 'recovery-point-unavailable' -Title "No recovery point can be restored under the preference ${preferenceWord}: $cause."))
    }

    [pscustomobject][ordered]@{
        available      = ($null -ne $chosen)
        reason         = $(if ($null -ne $chosen) { $null } else { 'retention' })
        preference     = $preferenceWord
        fellBack       = $fellBack
        candidateCount = $candidate.Count
        tier           = $tier
        tierNative     = $native
        recoveryPoint  = $recoveryPoint
        point          = $point
        findings       = $findings.ToArray()
    }
}

function Get-InputPath {
    <#
    .SYNOPSIS
        The member at a dotted path (properties.restoreSettings...) of an object or a dictionary, or $null when any step of the path is not there.
    #>
    [CmdletBinding()]
    param([AllowNull()][object]$InputObject, [Parameter(Mandatory)][string]$Path)

    $current = $InputObject
    foreach ($segment in $Path.Split('.')) {
        $current = Get-InputMember -InputObject $current -Name $segment
        if ($null -eq $current) { return $null }
    }
    , $current
}

function Get-InputText {
    <#
    .SYNOPSIS
        A member that is a text with at least one character, or $null.
    #>
    [CmdletBinding()]
    param([AllowNull()][object]$InputObject, [Parameter(Mandatory)][string]$Name)

    $value = Get-InputMember -InputObject $InputObject -Name $Name
    if ($value -is [string] -and $value.Length -gt 0) { return $value }
    $null
}

function Test-SameWord {
    <#
    .SYNOPSIS
        Whether a value is a text equal to the word, ordinally and case-sensitively: the words of a state, a tier or a redundancy are API words, never culture text.
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param([AllowNull()][object]$Value, [Parameter(Mandatory)][string]$Word)

    ($Value -is [string] -and [string]::Equals($Value, $Word, [System.StringComparison]::Ordinal))
}

function Get-IdSubscription {
    <#
    .SYNOPSIS
        The subscription of an Azure resource id (the segment after /subscriptions/), or $null when the value is not such an id.
    #>
    [CmdletBinding()]
    param([AllowNull()][object]$Id)

    if ($Id -isnot [string]) { return $null }
    $match = [regex]::Match($Id, '\A/subscriptions/(?<subscription>[^/]+)(?:/|\z)', ($script:Invariant -bor [System.Text.RegularExpressions.RegexOptions]::IgnoreCase))
    if (-not $match.Success) { return $null }
    $match.Groups['subscription'].Value
}

function Test-SameRegion {
    <#
    .SYNOPSIS
        Whether two region names are the same region: the spaces of a display name (West US) are not part of the name, the letter case is not, and nothing else is.
        The compare is ordinal, because a region name that carries an invisible character is not the region.
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param([AllowNull()][object]$Left, [AllowNull()][object]$Right)

    if ($Left -isnot [string] -or $Right -isnot [string]) { return $false }
    $first = $Left.Replace(' ', '')
    $second = $Right.Replace(' ', '')
    if ($first.Length -eq 0 -or $second.Length -eq 0) { return $false }
    [string]::Equals($first, $second, [System.StringComparison]::OrdinalIgnoreCase)
}

function Add-EligibilityFinding {
    <#
    .SYNOPSIS
        Adds a finding to the state of an evaluation; a finding that carries a reason is one that refuses the restore, and the reasons keep the order of the findings.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][hashtable]$State, [Parameter(Mandatory)][string]$Id, [Parameter(Mandatory)][string]$Title, [string]$Reason = '')

    $State.Finding.Add((New-RestoreFinding -Id $Id -Title $Title))
    if ($Reason.Length -gt 0) { $State.Reason.Add($Reason) }
}

function Add-MissingInput {
    <#
    .SYNOPSIS
        Names an input that the evaluation needed and did not get, once.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][hashtable]$State, [Parameter(Mandatory)][string]$Name)

    if (-not $State.Missing.Contains($Name)) { $State.Missing.Add($Name) }
}

function Test-AzureBackupRestoreEligibility {
    <#
    .SYNOPSIS
        Whether a recovery point, read from a tier, may be restored into a target: the retention, tenant, subscription (Cross Subscription Restore) and region
        (Cross Region Restore) rules that Azure Backup documents, and nothing else.

    .DESCRIPTION
        The rules, in the order that the findings are written, and the reason that each refuses with:
        retention: a point that holds no Valid snapshot or vault copy (an archive copy only, or every copy Deleted), or no Valid copy in the tier that the restore reads,
        is unavailable(retention). Tenant: two tenant ids that are both given and differ refuse (csr-constraint, there is no cross-tenant restore); when
        one is not given the restore is not refused, and when the subscription of the item and the subscription of the target differ or one of them is not known
        the finding tenant-unverified (info) says that the rule was not checked and the missing ids are named in missingInput (inside one known
        subscription both tenants are the same, so an absent id says nothing). Subscription: a
        snapshot-tier restore works only in the subscription of the protected item, so any other target is csr-constraint; a vault-tier restore works in the
        subscription of the item and in the subscription of the vault, and in another one only when the Cross Subscription Restore state of the vault is Enabled
        (Disabled and PermanentlyDisabled are named, the finding says that the vault owner changes it and Forge never does) and the source is not ADE-encrypted,
        has no CMK-encrypted disk and no unmanaged disk. Region: a target in another region than the vault is the region reason unless Cross Region Restore
        applies: a GeoRedundant vault whose Cross Region Restore flag is Enabled, a vault-tier point, the paired region of the vault's region, no identity-based
        restore and no Ultra Disk (the documentation contradicts itself on Ultra Disks, so they count as unsupported).

        A fact that is not given is unknown, and an unknown fact never lets a restore through where the rule needs it: it refuses with the reason of the rule and
        a finding that names the input, and the name is also in missingInput. The reason of the result is the reason of the first refusing finding.

    .PARAMETER Point
        A normalized point, or the selection's point (Select-AzureBackupRecoveryPoint): recoveryPoint.tier is the tier that the restore reads, tiers lists the copies
        (type and status), kind is vm, datasource or files, isEncrypted is the ADE fact, itemId and vaultId are resource ids. A bare the restore-provider-result contract recoveryPoint is read too:
        its tier is read, and the retention rule is not checked because it lists no copies.

    .PARAMETER Vault
        The vault as the vault read returns it: location, id, and the members at the two property paths that the module reads (the Cross Subscription Restore
        state and the Cross Region Restore flag) and at properties.redundancySettings.standardTierStorageRedundancy.

    .PARAMETER Item
        The protected item or backup instance: id (a resource id of the subscription of the item). The itemId of the point is used when it has no id.

    .PARAMETER Target
        The restore target (Get-AzureBackupRestoreTarget): subscriptionId and region.

    .PARAMETER Options
        sourceTenantId and targetTenantId (the tenants of the item and of the target), pairedRegion (the paired region of the vault's region, never looked up here),
        isCmkEncrypted, hasUnmanagedDisk, hasUltraDisk and identityBasedRestore (each true or false; anything else is unknown). $null is an empty set.

    .OUTPUTS
        eligible, reason (retention, csr-constraint or region; $null when eligible), tier, crossSubscription and crossRegion (true, false, or $null when a subscription
        or a region is not known), crossRegionRestore ({applies, unmet} when the region differs, else $null), missingInput and findings (restore-provider-result findings, in the order of
        the rules).
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][AllowNull()][object]$Point,
        [Parameter(Mandatory)][AllowNull()][object]$Vault,
        [Parameter(Mandatory)][AllowNull()][object]$Item,
        [Parameter(Mandatory)][AllowNull()][object]$Target,
        [AllowNull()][object]$Options = $null
    )

    $state = @{ Finding = [System.Collections.Generic.List[object]]::new(); Reason = [System.Collections.Generic.List[string]]::new(); Missing = [System.Collections.Generic.List[string]]::new() }

    $recoveryPoint = Get-InputMember -InputObject $Point -Name 'recoveryPoint'
    if ($null -eq $recoveryPoint) { $recoveryPoint = $Point }
    $tierWord = Get-InputMember -InputObject $recoveryPoint -Name 'tier'
    $tier = 'unknown'
    foreach ($word in @('snapshot', 'vault', 'unavailable')) { if (Test-SameWord -Value $tierWord -Word $word) { $tier = $word } }
    $isSnapshot = [string]::Equals($tier, 'snapshot', [System.StringComparison]::Ordinal)
    $isVault = [string]::Equals($tier, 'vault', [System.StringComparison]::Ordinal)

    # retention
    $copy = Get-PointCopy -Point $Point
    if ($Point -isnot [pscustomobject] -and $Point -isnot [System.Collections.IDictionary]) {
        Add-MissingInput -State $state -Name 'point'
        Add-EligibilityFinding -State $state -Id 'retention-no-usable-copy' -Reason 'retention' -Title 'The recovery point has no valid snapshot or vault copy (an archive copy only, or every copy deleted), so it cannot be restored.'
    }
    elseif ($copy.Present) {
        if (-not $copy.HasSnapshot -and -not $copy.HasVault) {
            Add-EligibilityFinding -State $state -Id 'retention-no-usable-copy' -Reason 'retention' -Title 'The recovery point has no valid snapshot or vault copy (an archive copy only, or every copy deleted), so it cannot be restored.'
        }
        elseif ($isSnapshot -and -not $copy.HasSnapshot) {
            Add-EligibilityFinding -State $state -Id 'retention-tier-gone' -Reason 'retention' -Title 'The recovery point has no valid copy in the snapshot tier that the restore asked for, so it cannot be restored from that tier.'
        }
        elseif ($isVault -and -not $copy.HasVault) {
            Add-EligibilityFinding -State $state -Id 'retention-tier-gone' -Reason 'retention' -Title 'The recovery point has no valid copy in the vault tier that the restore asked for, so it cannot be restored from that tier.'
        }
    }

    # subscriptions
    $itemId = Get-InputText -InputObject $Item -Name 'id'
    if ($null -eq $itemId) { $itemId = Get-InputText -InputObject $Point -Name 'itemId' }
    $itemSubscription = Get-IdSubscription -Id $itemId
    $targetSubscription = Get-InputText -InputObject $Target -Name 'subscriptionId'
    if ($null -eq $itemSubscription) {
        Add-MissingInput -State $state -Name 'item.id'
        Add-EligibilityFinding -State $state -Id 'subscription-unknown' -Reason 'csr-constraint' -Title 'The input item.id was not given, so the subscription rule cannot be checked.'
    }
    if ($null -eq $targetSubscription) {
        Add-MissingInput -State $state -Name 'target.subscriptionId'
        Add-EligibilityFinding -State $state -Id 'subscription-unknown' -Reason 'csr-constraint' -Title 'The input target.subscriptionId was not given, so the subscription rule cannot be checked.'
    }
    $crossSubscription = $null
    if ($null -ne $itemSubscription -and $null -ne $targetSubscription) {
        $crossSubscription = -not [string]::Equals($itemSubscription, $targetSubscription, [System.StringComparison]::OrdinalIgnoreCase)
    }

    # tenants
    $sourceTenant = Get-InputText -InputObject $Options -Name 'sourceTenantId'
    $targetTenant = Get-InputText -InputObject $Options -Name 'targetTenantId'
    if ($null -ne $sourceTenant -and $null -ne $targetTenant) {
        if (-not [string]::Equals($sourceTenant, $targetTenant, [System.StringComparison]::OrdinalIgnoreCase)) {
            Add-EligibilityFinding -State $state -Id 'cross-tenant' -Reason 'csr-constraint' -Title 'The restore target is in another tenant than the protected item, and Azure Backup has no cross-tenant restore.'
        }
    }
    elseif ($crossSubscription -ne $false) {
        # inside one known subscription both tenants are the same, so an absent id says nothing
        if ($null -eq $sourceTenant) { Add-MissingInput -State $state -Name 'options.sourceTenantId' }
        if ($null -eq $targetTenant) { Add-MissingInput -State $state -Name 'options.targetTenantId' }
        Add-EligibilityFinding -State $state -Id 'tenant-unverified' -Title 'The tenant of the protected item or of the restore target was not given, so the same-tenant rule was not checked.'
    }

    # Cross Subscription Restore
    if ($crossSubscription -eq $true) {
        if ($isSnapshot) {
            Add-EligibilityFinding -State $state -Id 'csr-snapshot-tier' -Reason 'csr-constraint' -Title 'A snapshot-tier restore works only in the subscription of the protected item, and the restore target is in another subscription.'
        }
        elseif ($isVault) {
            $vaultId = Get-InputText -InputObject $Vault -Name 'id'
            if ($null -eq $vaultId) { $vaultId = Get-InputText -InputObject $Point -Name 'vaultId' }
            $vaultSubscription = Get-IdSubscription -Id $vaultId
            $inVaultSubscription = ($null -ne $vaultSubscription -and [string]::Equals($vaultSubscription, $targetSubscription, [System.StringComparison]::OrdinalIgnoreCase))
            if (-not $inVaultSubscription) {
                $csrState = Get-InputPath -InputObject $Vault -Path $script:VaultCsrPropertyPath
                if (-not (Test-SameWord -Value $csrState -Word $script:CsrEnabledState)) {
                    if (Test-SameWord -Value $csrState -Word $script:CsrDisabledState) {
                        Add-EligibilityFinding -State $state -Id 'csr-vault-disabled' -Reason 'csr-constraint' -Title 'Cross Subscription Restore is Disabled on the vault, so a vault-tier restore into another subscription is not allowed; the vault owner can enable it, and Forge never changes a vault setting.'
                    }
                    elseif (Test-SameWord -Value $csrState -Word $script:CsrPermanentState) {
                        Add-EligibilityFinding -State $state -Id 'csr-vault-permanently-disabled' -Reason 'csr-constraint' -Title 'Cross Subscription Restore is PermanentlyDisabled on the vault, which cannot be undone, so a vault-tier restore into another subscription is not possible with this vault; Forge never changes a vault setting.'
                    }
                    else {
                        if ($null -eq $csrState) { Add-MissingInput -State $state -Name ('vault.' + $script:VaultCsrPropertyPath) }
                        Add-EligibilityFinding -State $state -Id 'csr-vault-state-unknown' -Reason 'csr-constraint' -Title 'The Cross Subscription Restore state of the vault is not given or is not one of Enabled, Disabled and PermanentlyDisabled, so a vault-tier restore into another subscription is not allowed.'
                    }
                }
                $kind = Get-InputMember -InputObject $Point -Name 'kind'
                $factList = $script:CsrFactByKind['vm']
                $listed = $null
                if ($kind -is [string] -and $script:CsrFactByKind.TryGetValue($kind, [ref]$listed)) { $factList = $listed }
                foreach ($fact in $factList) {
                    $rule = $script:CsrFactRule[$fact]
                    $value = $(if ([string]::Equals($rule.Source, 'Point', [System.StringComparison]::Ordinal)) { Get-InputMember -InputObject $Point -Name $rule.Member } else { Get-InputMember -InputObject $Options -Name $rule.Member })
                    if ($value -isnot [bool]) {
                        Add-MissingInput -State $state -Name $rule.Input
                        Add-EligibilityFinding -State $state -Id 'csr-fact-unknown' -Reason 'csr-constraint' -Title "The fact $($rule.Input) was not given as true or false, so a vault-tier restore into another subscription is not allowed."
                    }
                    elseif ($value) { Add-EligibilityFinding -State $state -Id $rule.Finding -Reason 'csr-constraint' -Title $rule.Title }
                }
            }
        }
        else {
            Add-EligibilityFinding -State $state -Id 'csr-tier-unknown' -Reason 'csr-constraint' -Title 'The tier of the recovery point is not snapshot or vault, so the rules of a restore into another subscription cannot be checked.'
        }
    }

    # Cross Region Restore
    $vaultRegion = Get-InputText -InputObject $Vault -Name 'location'
    $targetRegion = Get-InputText -InputObject $Target -Name 'region'
    if ($null -eq $vaultRegion) {
        Add-MissingInput -State $state -Name 'vault.location'
        Add-EligibilityFinding -State $state -Id 'region-unknown' -Reason 'region' -Title 'The input vault.location was not given, so the region rule cannot be checked.'
    }
    if ($null -eq $targetRegion) {
        Add-MissingInput -State $state -Name 'target.region'
        Add-EligibilityFinding -State $state -Id 'region-unknown' -Reason 'region' -Title 'The input target.region was not given, so the region rule cannot be checked.'
    }
    $crossRegion = $null
    $crossRegionRestore = $null
    if ($null -ne $vaultRegion -and $null -ne $targetRegion) {
        $crossRegion = -not (Test-SameRegion -Left $vaultRegion -Right $targetRegion)
        if ($crossRegion) {
            $unmet = [System.Collections.Generic.List[string]]::new()
            $redundancy = Get-InputPath -InputObject $Vault -Path $script:VaultRedundancyPropertyPath
            if ($null -eq $redundancy) { Add-MissingInput -State $state -Name ('vault.' + $script:VaultRedundancyPropertyPath) }
            if (-not (Test-SameWord -Value $redundancy -Word $script:GeoRedundancy)) { $unmet.Add('geo-redundancy') }
            $flag = Get-InputPath -InputObject $Vault -Path $script:VaultCrrPropertyPath
            if ($null -eq $flag) { Add-MissingInput -State $state -Name ('vault.' + $script:VaultCrrPropertyPath) }
            if (-not (Test-SameWord -Value $flag -Word $script:CrrEnabledState)) { $unmet.Add('crr-enabled') }
            if (-not $isVault) { $unmet.Add('vault-tier') }
            $paired = Get-InputText -InputObject $Options -Name 'pairedRegion'
            if ($null -eq $paired) { Add-MissingInput -State $state -Name 'options.pairedRegion' }
            if (-not (Test-SameRegion -Left $paired -Right $targetRegion)) { $unmet.Add('paired-region') }
            $identity = Get-InputMember -InputObject $Options -Name 'identityBasedRestore'
            if ($identity -isnot [bool]) { Add-MissingInput -State $state -Name 'options.identityBasedRestore' }
            if ($identity -isnot [bool] -or $identity) { $unmet.Add('no-identity-restore') }
            $ultra = Get-InputMember -InputObject $Options -Name 'hasUltraDisk'
            if ($ultra -isnot [bool]) { Add-MissingInput -State $state -Name 'options.hasUltraDisk' }
            if ($ultra -isnot [bool] -or $ultra) { $unmet.Add('no-ultra-disk') }
            $crossRegionRestore = [pscustomobject][ordered]@{ applies = ($unmet.Count -eq 0); unmet = $unmet.ToArray() }
            if ($unmet.Count -eq 0) {
                Add-EligibilityFinding -State $state -Id 'cross-region-restore' -Title 'The restore uses Cross Region Restore: the point is read from the secondary region, items can take up to 48 hours to appear there, and the restore job cannot be cancelled.'
            }
            else {
                Add-EligibilityFinding -State $state -Id 'region-mismatch' -Reason 'region' -Title "The restore target is in another region than the vault, and Cross Region Restore does not apply: $($unmet -join ', ')."
            }
        }
    }

    [pscustomobject][ordered]@{
        eligible           = ($state.Reason.Count -eq 0)
        reason             = $(if ($state.Reason.Count -eq 0) { $null } else { $state.Reason[0] })
        tier               = $tier
        crossSubscription  = $crossSubscription
        crossRegion        = $crossRegion
        crossRegionRestore = $crossRegionRestore
        missingInput       = $state.Missing.ToArray()
        findings           = $state.Finding.ToArray()
    }
}

function Get-ItemFamily {
    <#
    .SYNOPSIS
        The family of a protected item or backup instance from its resource id: RecoveryServices for a vault of Microsoft.RecoveryServices, DataProtection for a
        Backup vault of Microsoft.DataProtection, $null for anything else. It decides which words the tiers of that family use.
    #>
    [CmdletBinding()]
    param([AllowNull()][object]$Id)

    if ($Id -isnot [string]) { return $null }
    if ($Id.IndexOf($script:RecoveryServicesNamespace, [System.StringComparison]::OrdinalIgnoreCase) -ge 0) { return 'RecoveryServices' }
    if ($Id.IndexOf($script:DataProtectionNamespace, [System.StringComparison]::OrdinalIgnoreCase) -ge 0) { return 'DataProtection' }
    $null
}

function Get-AzureBackupRestoreTarget {
    <#
    .SYNOPSIS
        The isolated-subscription pattern: where the restore lands, and the tier that a restore into it may read.

    .DESCRIPTION
        The twin may sit in the subscription of the protected item (the default: Context.Twin.SubscriptionId, or the item's own subscription when the context
        gives none) or in a separate recovery subscription. A snapshot-tier restore works only in the subscription of the item, so the tier that the target allows
        is the snapshot tier only there. With snapshot-first (the preference of Options.recoveryPoint.tierPreference, default snapshot-first) a target in another
        subscription becomes a vault-tier restore, the finding tier-changed says plainly that it takes longer and that the measured RTO is that of the vault tier,
        and effectivePreference is vault-only, the preference to hand to Select-AzureBackupRecoveryPoint. With snapshot-only a target in another subscription is
        unavailable(csr-constraint). With vault-only the tier is the vault tier everywhere. A tier is reported with the service's own word for the family of the item.

        An input that is not given is unknown and the target is not available: the reason is the registry word of the missing input (csr-constraint for the item id,
        target-group, region, target-vnet), and missingInput names it. The subnet is Options.subnetId when it is given; otherwise it is $null and the finding
        subnet-unresolved says that the provider resolves the compute subnet by its own read.

    .PARAMETER Context
        A StageContext (New-StageContext): Twin.SubscriptionId, Twin.ResourceGroup, Twin.Region and Twin.VnetId.

    .PARAMETER Item
        The protected item or backup instance: id.

    .PARAMETER Options
        subnetId, and recoveryPoint.tierPreference (snapshot-first, snapshot-only or vault-only, ordinal and case-sensitive; any other value, a text that is not
        one of them included, is an ArgumentException that names Options). $null is an empty set.

    .OUTPUTS
        resolved, available, reason, subscriptionId, resourceGroup, region, vnetId, subnetId, itemSubscriptionId, isolated (true when the target is in another
        subscription than the item, $null when that is not known), snapshotAllowed, preference, effectivePreference, tier, tierNative, missingInput and findings.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][AllowNull()][object]$Context,
        [Parameter(Mandatory)][AllowNull()][object]$Item,
        [AllowNull()][object]$Options = $null
    )

    $preferenceWord = 'snapshot-first'
    $requested = Get-InputPath -InputObject $Options -Path 'recoveryPoint.tierPreference'
    if ($null -ne $requested) {
        $preferenceWord = $null
        foreach ($word in $script:PreferenceWord) { if (Test-SameWord -Value $requested -Word $word) { $preferenceWord = $word } }
        if ($null -eq $preferenceWord) { throw [System.ArgumentException]::new('The tier preference of the options is one of snapshot-first, snapshot-only and vault-only.', 'Options') }
    }

    $twin = Get-InputMember -InputObject $Context -Name 'Twin'
    $resourceGroup = Get-InputText -InputObject $twin -Name 'ResourceGroup'
    $region = Get-InputText -InputObject $twin -Name 'Region'
    $vnetId = Get-InputText -InputObject $twin -Name 'VnetId'
    $subnetId = Get-InputText -InputObject $Options -Name 'subnetId'
    $itemId = Get-InputText -InputObject $Item -Name 'id'
    $itemSubscription = Get-IdSubscription -Id $itemId
    $subscriptionId = Get-InputText -InputObject $twin -Name 'SubscriptionId'
    if ($null -eq $subscriptionId) { $subscriptionId = $itemSubscription }

    $missing = [System.Collections.Generic.List[string]]::new()
    $missingReason = [System.Collections.Generic.List[string]]::new()
    if ($null -eq $itemSubscription) { $missing.Add('item.id'); $missingReason.Add('csr-constraint') }
    if ($null -eq $subscriptionId) { $missing.Add('context.Twin.SubscriptionId'); $missingReason.Add('csr-constraint') }
    if ($null -eq $resourceGroup) { $missing.Add('context.Twin.ResourceGroup'); $missingReason.Add('target-group') }
    if ($null -eq $region) { $missing.Add('context.Twin.Region'); $missingReason.Add('region') }
    if ($null -eq $vnetId) { $missing.Add('context.Twin.VnetId'); $missingReason.Add('target-vnet') }

    $isolated = $null
    if ($null -ne $itemSubscription -and $null -ne $subscriptionId) { $isolated = -not [string]::Equals($itemSubscription, $subscriptionId, [System.StringComparison]::OrdinalIgnoreCase) }
    $snapshotAllowed = ($isolated -eq $false)

    $family = Get-ItemFamily -Id $itemId
    $snapshotNative = $null
    $vaultNative = $null
    if ($null -ne $family) { $snapshotNative = $script:TierRule[$family].Snapshot; $vaultNative = $script:TierRule[$family].Vault }

    $findings = [System.Collections.Generic.List[object]]::new()
    $tier = $null
    $native = $null
    $effective = $null
    $available = $false
    $reason = $null
    if ($missing.Count -gt 0) { $reason = $missingReason[0] }
    else {
        $available = $true
        $isSnapshotOnly = [string]::Equals($preferenceWord, 'snapshot-only', [System.StringComparison]::Ordinal)
        $isVaultOnly = [string]::Equals($preferenceWord, 'vault-only', [System.StringComparison]::Ordinal)
        if ($isVaultOnly) { $tier = 'vault'; $native = $vaultNative; $effective = 'vault-only' }
        elseif ($snapshotAllowed) { $tier = 'snapshot'; $native = $snapshotNative; $effective = $preferenceWord }
        elseif ($isSnapshotOnly) {
            $available = $false
            $reason = 'csr-constraint'
            $findings.Add((New-RestoreFinding -Id 'csr-snapshot-tier' -Title 'A snapshot-tier restore works only in the subscription of the protected item, and the restore target is in another subscription.'))
        }
        else {
            $tier = 'vault'
            $native = $vaultNative
            $effective = 'vault-only'
            $nativeText = $(if ($null -ne $native) { " ($native)" } else { '' })
            $findings.Add((New-RestoreFinding -Id 'tier-changed' -Title "The restore target is not in the subscription of the protected item, and a snapshot-tier restore works only there, so the restore reads the vault tier$nativeText instead of the snapshot tier; it takes longer, and the measured RTO is that of the vault tier."))
        }
    }
    if ($null -eq $subnetId) {
        $findings.Add((New-RestoreFinding -Id 'subnet-unresolved' -Title 'The restore target has no subnet: options.subnetId was not given, so the provider has to resolve the compute subnet of the twin by its own read.'))
    }

    [pscustomobject][ordered]@{
        resolved            = ($missing.Count -eq 0)
        available           = $available
        reason              = $reason
        subscriptionId      = $subscriptionId
        resourceGroup       = $resourceGroup
        region              = $region
        vnetId              = $vnetId
        subnetId            = $subnetId
        itemSubscriptionId  = $itemSubscription
        isolated            = $isolated
        snapshotAllowed     = $snapshotAllowed
        preference          = $preferenceWord
        effectivePreference = $effective
        tier                = $tier
        tierNative          = $native
        missingInput        = $missing.ToArray()
        findings            = $findings.ToArray()
    }
}

Export-ModuleMember -Function Select-AzureBackupRecoveryPoint, Test-AzureBackupRestoreEligibility, Get-AzureBackupRestoreTarget
