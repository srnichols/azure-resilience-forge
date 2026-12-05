#Requires -Version 7.4

<#
.SYNOPSIS
    The leftover guard of the Site Recovery replication providers: finds the test failovers that wait for their cleanup,
    says to which run each one belongs and by what proof, hands the owned ones whose hold has ended to the shared cleanup executor, and offers a pure cost guard.

.DESCRIPTION
    Get-AsrTestFailoverLeftover  the replicated items of a vault whose test failover waits for its cleanup, each with a verdict on whose it is: owned (by a run
                           lease, or by the run tags of the test machine) or foreign, and, for an owned one, a ready cleanup ref.
    Invoke-AsrOrphanReconcile  hands the owned leftovers whose hold has ended to the shared cleanup executor (Invoke-RestoreCleanup), one call for each run with the explicit
                           budget of the group, and lists the ones that it holds back and the foreign ones; -WhatIf makes the executor list what it would remove.
    Assert-AsrNoLeftover   raises Asr.LeftoverFound (the ordinals of the run's owned leftovers and of the resources of the run that remain in its recovery groups) when anything
                           of a run is left; a foreign leftover is information only.
    Test-AsrCostGuard      pure arithmetic: whether a hold of N minutes for M machines fits the limits, and its upper bound in USD. It calls nothing and fetches no price.

    This file is a module of the replication group and holds no descriptor and no handler: the cleanup of an owned leftover is the work of the cleanup handler behind Invoke-RestoreCleanup.

    Attribution is proven, never presumed. A leftover is owned only when a lease under Context.ArtifactsDir names the item and the job that the item shows as pending (Basis
    lease; a lease that names no job, which an unconfirmed start leaves behind, attributes nothing), or when the test machine of the item carries the run tags of a run (Basis
    tags); a missing machine, a job that differs from the lease's, two runs that claim one job, evidence of two runs that disagree, and no evidence at all are foreign, and a
    foreign test failover is never given a cleanup ref. No tag name is typed here: the tags of the resources of the recovery group are read as they are, a candidate run id is
    a tag value that has the shape of a run id and is accepted only when Test-ForgeRunTag proves the whole set for it, and the expiry is the one value of that set that has the
    shape of the expiry that Get-ForgeRunTag writes.

    Reads: the vault list through Get-AsrReplicatedItem, the leases through Get-AsrLease, and one Resource Graph query for each recovery group through Invoke-ScanAzGraph. The
    module has no write verb, never calls a cleanup starter of the client and holds no Site Recovery path.

    Lists come out of a function item by item, so a list of one item is the item and an empty list is nothing: wrap a call that must be a list in @(...). The module is ASCII and
    holds no GUID literal. A log line (Write-Verbose) carries an ordinal and a short hash, never the name of a machine, an item, a group, a job or a run.
#>

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

# Plain imports, no -Force: a test that mocks Invoke-ScanAzRest in the scope of the client or of the Resource Graph wrapper keeps its mock, and no module that another module
# holds is replaced.
Import-Module (Join-Path $PSScriptRoot 'AsrReplication.psm1')
Import-Module (Join-Path $PSScriptRoot 'ForgeRunTag.psm1')
Import-Module (Join-Path $PSScriptRoot 'RestoreProvider.psm1')
Import-Module (Join-Path $PSScriptRoot 'ScanQuery.psm1')

# The members of -Limits, and nothing else: a name that is not here is a typo, and a limit that is silently not tested is no guard.
$script:LimitName = @('MaxHoldMinutes', 'MaxItems', 'BudgetUsd')

# The words of Reason of Test-AsrCostGuard, in the order in which the limits are tested.
$script:ReasonItemLimit = 'item-limit'
$script:ReasonHoldLimit = 'hold-limit'
$script:ReasonBudget = 'budget'

# The words of reason of the held and foreign entries of Invoke-AsrOrphanReconcile, and the four lists of the answer of the executor, in the order of its result.
$script:ReasonHold = 'hold'
$script:ReasonForeign = 'foreign'
$script:ExecutorListName = @('removed', 'failed', 'skipped', 'wouldRemove')

# The kind of the cleanup ref (the item whose test failover must be cleaned up) and the words of an attribution.
$script:CleanupRefKind = 'asr-test-failover'
$script:AttributionOwned = 'owned'
$script:AttributionForeign = 'foreign'
$script:BasisLease = 'lease'
$script:BasisTags = 'tags'

# The shapes that the guard checks before it builds anything from a value. A run id is the rule of Get-ForgeRunTag and of the client (tests hold the three equal); a group name is
# ASCII letters, digits, dot, underscore and hyphen and never only dots, so that it can stand inside the quotes of a Kusto text; the expiry is the format that Get-ForgeRunTag writes.
$script:RunIdPattern = '\A[a-z0-9][a-z0-9-]{0,39}\z'
$script:GuidPattern = '\A[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12}\z'
$script:GroupNamePattern = '\A(?!\.{1,2}\z)[A-Za-z0-9._-]{1,90}\z'
$script:MachineNamePattern = '\A[A-Za-z0-9][A-Za-z0-9._-]{0,63}\z'
$script:ExpiryFormat = 'yyyy-MM-dd\THH:mm:ss\Z'
$script:ExpiryPattern = '\A[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z\z'
$script:MachineIdInfix = '/providers/Microsoft.Compute/virtualMachines/'
$script:GroupQueryFormat = "resources | where resourceGroup =~ '{0}' | project id, name, type, tags"

function ConvertTo-GuardAmount {
    # A number that the caller gave, as a [decimal]: never a text that looks like a number, never negative, never not-a-number or infinite, and a whole number where -Whole says so.
    # The refusal is an ArgumentException that names the parameter and never the value.
    [CmdletBinding()]
    [OutputType([decimal])]
    param([AllowNull()][object]$Value, [Parameter(Mandatory)][string]$Name, [Parameter(Mandatory)][string]$ParameterName, [switch]$Whole)

    $isNumber = $Value -is [byte] -or $Value -is [sbyte] -or $Value -is [int16] -or $Value -is [uint16] -or $Value -is [int32] -or $Value -is [uint32] -or $Value -is [int64] -or $Value -is [uint64] -or $Value -is [single] -or $Value -is [double] -or $Value -is [decimal]
    if (-not $isNumber) { throw [System.ArgumentException]::new("The value of $Name is not a number.", $ParameterName) }
    if (($Value -is [double] -or $Value -is [single]) -and ([double]::IsNaN([double]$Value) -or [double]::IsInfinity([double]$Value))) { throw [System.ArgumentException]::new("The value of $Name is not a finite number.", $ParameterName) }
    $amount = [decimal]0
    try { $amount = [decimal]$Value }
    catch { throw [System.ArgumentException]::new("The value of $Name is too large.", $ParameterName) }
    if ($amount -lt [decimal]0) { throw [System.ArgumentException]::new("The value of $Name is negative.", $ParameterName) }
    if ($Whole -and $amount -ne [math]::Floor($amount)) { throw [System.ArgumentException]::new("The value of $Name is not a whole number.", $ParameterName) }
    $amount
}

function Test-AsrCostGuard {
    <#
    .SYNOPSIS
        Whether a hold of -HoldMinutes minutes for -VmCount machines fits the limits, and the most it can cost: {Allowed, Reason, UpperBoundUsd}.

    .DESCRIPTION
        Pure arithmetic. It reads nothing, calls nothing and never fetches a price: the caller passes -UsdPerHour (the live driver reads it from the Azure Retail Prices
        API on the operator machine). The limits are tested in this order and the first one that is exceeded is the Reason: item-limit (-VmCount is more than
        Limits.MaxItems), hold-limit (-HoldMinutes is more than Limits.MaxHoldMinutes) and budget (UpperBoundUsd is more than Limits.BudgetUsd, tested only when both
        Limits.BudgetUsd and -UsdPerHour are given). A value that equals its limit is allowed. A limit that is absent, or $null, is not tested. When nothing is exceeded
        Allowed is true and Reason is $null.

        UpperBoundUsd is (HoldMinutes / 60) x VmCount x UsdPerHour when -UsdPerHour is given and $null when it is not; it is worked out in decimal arithmetic, so a figure that
        sits exactly on the budget is not pushed over it by the rounding of a binary fraction, and it is returned as a [double], also when the answer is a refusal.

        A negative number, a number that is not finite, a value that is not a number (a text that looks like one included), a fraction for -VmCount or MaxItems and a name
        in -Limits that is not MaxHoldMinutes, MaxItems or BudgetUsd are an ArgumentException that names the parameter and never the value.

    .PARAMETER HoldMinutes
        How long the machines are held, in minutes (not negative).

    .PARAMETER VmCount
        How many machines are held (a whole number, not negative).

    .PARAMETER Limits
        A hashtable (or any dictionary) with MaxHoldMinutes (the holdMinutes bound, 480 for the live run), MaxItems (the maxItems bound, 6) and BudgetUsd; each is optional.

    .PARAMETER UsdPerHour
        The price of one machine for one hour, in USD (not negative); absent or $null when the caller has none.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][AllowNull()][object]$HoldMinutes,
        [Parameter(Mandatory)][AllowNull()][object]$VmCount,
        [Parameter(Mandatory)][AllowNull()][AllowEmptyCollection()][object]$Limits,
        [AllowNull()][object]$UsdPerHour
    )

    $hold = ConvertTo-GuardAmount -Value $HoldMinutes -Name 'HoldMinutes' -ParameterName 'HoldMinutes'
    $count = ConvertTo-GuardAmount -Value $VmCount -Name 'VmCount' -ParameterName 'VmCount' -Whole
    if ($Limits -isnot [System.Collections.IDictionary]) { throw [System.ArgumentException]::new('Limits is not a dictionary.', 'Limits') }
    $limit = @{}
    foreach ($key in @($Limits.Keys)) {
        $known = $null
        foreach ($name in $script:LimitName) { if ($key -is [string] -and [string]::Equals($key, $name, [System.StringComparison]::OrdinalIgnoreCase)) { $known = $name } }
        if ($null -eq $known) { throw [System.ArgumentException]::new('Limits holds a name that is not MaxHoldMinutes, MaxItems or BudgetUsd.', 'Limits') }
        if ($limit.ContainsKey($known)) { throw [System.ArgumentException]::new('Limits holds the same name twice.', 'Limits') }
        $limit[$known] = $Limits[$key]
    }
    $maxHold = $null
    $maxItems = $null
    $budget = $null
    if ($null -ne $limit['MaxHoldMinutes']) { $maxHold = ConvertTo-GuardAmount -Value $limit['MaxHoldMinutes'] -Name 'MaxHoldMinutes' -ParameterName 'Limits' }
    if ($null -ne $limit['MaxItems']) { $maxItems = ConvertTo-GuardAmount -Value $limit['MaxItems'] -Name 'MaxItems' -ParameterName 'Limits' -Whole }
    if ($null -ne $limit['BudgetUsd']) { $budget = ConvertTo-GuardAmount -Value $limit['BudgetUsd'] -Name 'BudgetUsd' -ParameterName 'Limits' }
    $rate = $null
    if ($null -ne $UsdPerHour) { $rate = ConvertTo-GuardAmount -Value $UsdPerHour -Name 'UsdPerHour' -ParameterName 'UsdPerHour' }

    $upper = $null
    if ($null -ne $rate) {
        try { $upper = ($hold * $count * $rate) / [decimal]60 }
        catch { throw [System.ArgumentException]::new('The inputs give a cost that is too large to work out.', 'UsdPerHour') }
    }
    $reason = $null
    if ($null -ne $maxItems -and $count -gt $maxItems) { $reason = $script:ReasonItemLimit }
    elseif ($null -ne $maxHold -and $hold -gt $maxHold) { $reason = $script:ReasonHoldLimit }
    elseif ($null -ne $budget -and $null -ne $upper -and $upper -gt $budget) { $reason = $script:ReasonBudget }
    [pscustomobject][ordered]@{
        Allowed       = [bool]($null -eq $reason)
        Reason        = $reason
        UpperBoundUsd = $(if ($null -ne $upper) { [double]$upper } else { $null })
    }
}

# ---- small readers and checks ----

function Get-GuardField {
    # One member of a dictionary or of an object, read by name without regard to letter case, or $null: a Resource Graph row or an answer of the executor is never read with a dot, so that
    # a member that is missing is no strict-mode error and a hand-made stand-in with fewer members cannot stop a run.
    [CmdletBinding()]
    param([AllowNull()][object]$InputObject, [Parameter(Mandatory)][string]$Name)

    if ($null -eq $InputObject -or $InputObject -is [string]) { return $null }
    if ($InputObject -is [System.Collections.IDictionary]) {
        foreach ($key in $InputObject.Keys) {
            if ($key -is [string] -and [string]::Equals($key, $Name, [System.StringComparison]::OrdinalIgnoreCase)) { return $InputObject[$key] }
        }
        return $null
    }
    foreach ($property in $InputObject.PSObject.Properties) {
        if ([string]::Equals($property.Name, $Name, [System.StringComparison]::OrdinalIgnoreCase)) { return $property.Value }
    }
    $null
}

function Get-GuardEntry {
    # The entries of a list member as an array that is handed back whole (the comma), with the null entries left out: a member that is missing, null or one entry
    # is a list too. The caller reads it with foreach and never wraps the call in @().
    [CmdletBinding()]
    [OutputType([object[]])]
    param([AllowNull()][object]$InputObject, [Parameter(Mandatory)][string]$Name)

    $list = [System.Collections.Generic.List[object]]::new()
    $value = Get-GuardField -InputObject $InputObject -Name $Name
    if ($null -ne $value) { foreach ($entry in $value) { if ($null -ne $entry) { $list.Add($entry) } } }
    , $list.ToArray()
}

function Test-GuardRunId {
    [CmdletBinding()]
    [OutputType([bool])]
    param([AllowNull()][object]$Value)

    $Value -is [string] -and [regex]::IsMatch($Value, $script:RunIdPattern, [System.Text.RegularExpressions.RegexOptions]::CultureInvariant)
}

function Get-GuardLogToken {
    # The first eight hex characters of the SHA-256 of a text, lower-cased: what a log line shows of an id, so that it can be told apart and never read.
    [CmdletBinding()]
    [OutputType([string])]
    param([AllowNull()][AllowEmptyString()][string]$Text)

    $hash = [System.Security.Cryptography.SHA256]::HashData([System.Text.Encoding]::UTF8.GetBytes(([string]$Text).ToLowerInvariant()))
    [System.Convert]::ToHexString($hash).Substring(0, 8).ToLowerInvariant()
}

function Get-GuardRecoveryGroup {
    # The subscription and the name of a recovery resource group id, which is exactly /subscriptions/<id>/resourceGroups/<name>, as {SubscriptionId, Name, Id}; $null for anything else.
    # The words of the path are compared ordinally without regard to letter case (the service spells them either way) and the name has the token class of the Kusto text.
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([AllowNull()][object]$GroupId)

    if ($GroupId -isnot [string]) { return $null }
    $part = $GroupId.Split('/')
    if ($part.Length -ne 5 -or $part[0].Length -ne 0) { return $null }
    if (-not [string]::Equals($part[1], 'subscriptions', [System.StringComparison]::OrdinalIgnoreCase) -or -not [string]::Equals($part[3], 'resourceGroups', [System.StringComparison]::OrdinalIgnoreCase)) { return $null }
    if (-not [regex]::IsMatch($part[2], $script:GuidPattern, [System.Text.RegularExpressions.RegexOptions]::CultureInvariant)) { return $null }
    if (-not [regex]::IsMatch($part[4], $script:GroupNamePattern, [System.Text.RegularExpressions.RegexOptions]::CultureInvariant)) { return $null }
    [pscustomobject][ordered]@{ SubscriptionId = $part[2]; Name = $part[4]; Id = ('/subscriptions/{0}/resourceGroups/{1}' -f $part[2], $part[4]) }
}

# ---- the tags of a resource: the proof of a run, without a tag name ----

function ConvertTo-GuardTagMap {
    # The tags of a resource as a map of text to text, with the names compared ordinally (two names that differ only by letter case stay two, and Test-ForgeRunTag then refuses the set).
    # Invoke-ScanAzRest parses the answer with ConvertFrom-Json, which turns a value that looks like a date (the expiry tag is one) into a [datetime]: a UTC date with no fraction of a second
    # is written back as yyyy-MM-ddTHH:mm:ssZ, any other date as a text that is not that shape, and a value that is neither a text nor a date as an empty text, which proves nothing.
    [CmdletBinding()]
    [OutputType([System.Collections.Generic.Dictionary[string, string]])]
    param([AllowNull()][object]$Tag)

    $map = [System.Collections.Generic.Dictionary[string, string]]::new([System.StringComparer]::Ordinal)
    if ($null -eq $Tag -or $Tag -is [string]) { return $map }
    $pair = [System.Collections.Generic.List[object]]::new()
    if ($Tag -is [System.Collections.IDictionary]) { foreach ($key in $Tag.Keys) { $pair.Add([pscustomobject]@{ Name = [string]$key; Value = $Tag[$key] }) } }
    else { foreach ($property in $Tag.PSObject.Properties) { $pair.Add([pscustomobject]@{ Name = $property.Name; Value = $property.Value }) } }
    foreach ($entry in $pair) {
        $value = $entry.Value
        $text = ''
        if ($value -is [string]) { $text = $value }
        elseif ($value -is [datetime]) {
            $whole = ($value.Ticks % [System.TimeSpan]::TicksPerSecond) -eq 0
            $text = $(if ($value.Kind -eq [System.DateTimeKind]::Utc -and $whole) { $value.ToString("yyyy-MM-dd'T'HH:mm:ss'Z'", [cultureinfo]::InvariantCulture) } else { $value.ToString('o', [cultureinfo]::InvariantCulture) })
        }
        $map[$entry.Name] = $text
    }
    $map
}

function ConvertTo-GuardExpiry {
    # A text of the shape that Get-ForgeRunTag writes for the expiry (yyyy-MM-ddTHH:mm:ssZ, ASCII digits, nothing after the Z) as a UTC [datetime]; $null for anything else.
    [CmdletBinding()]
    [OutputType([System.Nullable[datetime]])]
    param([AllowNull()][object]$Text)

    if ($Text -isnot [string] -or -not [regex]::IsMatch($Text, $script:ExpiryPattern, [System.Text.RegularExpressions.RegexOptions]::CultureInvariant)) { return $null }
    $parsed = [datetime]::MinValue
    $style = [System.Globalization.DateTimeStyles]::AssumeUniversal -bor [System.Globalization.DateTimeStyles]::AdjustToUniversal
    if ([datetime]::TryParseExact($Text, $script:ExpiryFormat, [cultureinfo]::InvariantCulture, $style, [ref]$parsed)) { return $parsed }
    $null
}

function Get-GuardTagRun {
    # The run that a tag set proves and the end of its hold, as {RunId, ExpiresUtc}, or $null when the set proves no run. A candidate is a tag value that has the shape of a run id, and
    # it counts only when Test-ForgeRunTag proves the whole set for it. The expiry is the one distinct value of the set that has the shape of the expiry; with none or with two or more
    # the end of the hold is not known and is $null.
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([Parameter(Mandatory)][AllowEmptyCollection()][System.Collections.Generic.Dictionary[string, string]]$Tag)

    $seen = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
    foreach ($candidate in $Tag.Values) {
        if (-not (Test-GuardRunId -Value $candidate) -or -not $seen.Add($candidate)) { continue }
        if (-not (Test-ForgeRunTag -RunTag $Tag -RunId $candidate)) { continue }
        $instant = [System.Collections.Generic.HashSet[datetime]]::new()
        foreach ($value in $Tag.Values) {
            $parsed = ConvertTo-GuardExpiry -Text $value
            if ($null -ne $parsed) { $null = $instant.Add($parsed) }
        }
        $end = $null
        if ($instant.Count -eq 1) { foreach ($only in $instant) { $end = $only } }
        return [pscustomobject][ordered]@{ RunId = $candidate; ExpiresUtc = $end }
    }
    $null
}

function Get-GuardGroupRow {
    # The resources of one recovery group with their tags, from one Resource Graph query whose only variable is the validated name of the group, scoped to the subscription of the group.
    # A call reads each group once: the cache is the caller's. Returns {Row, Truncated}, a row being {Id, Tag}; a failure of the read passes through unchanged.
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][pscustomobject]$Context,
        [Parameter(Mandatory)][pscustomobject]$Group,
        [Parameter(Mandatory)][hashtable]$Cache
    )

    $key = $Group.SubscriptionId.ToLowerInvariant() + '/' + $Group.Name.ToLowerInvariant()
    if ($Cache.ContainsKey($key)) { return $Cache[$key] }
    $answer = Invoke-ScanAzGraph -Context $Context -Query ($script:GroupQueryFormat -f $Group.Name) -SubscriptionId $Group.SubscriptionId
    $row = [System.Collections.Generic.List[object]]::new()
    foreach ($entry in (Get-GuardEntry -InputObject $answer -Name 'Rows')) {
        $id = Get-GuardField -InputObject $entry -Name 'id'
        if ($id -isnot [string] -or $id.Length -eq 0) { continue }
        $row.Add([pscustomobject][ordered]@{ Id = $id; Tag = (ConvertTo-GuardTagMap -Tag (Get-GuardField -InputObject $entry -Name 'tags')) })
    }
    $record = [pscustomobject][ordered]@{ Row = $row.ToArray(); Truncated = [bool](Get-GuardField -InputObject $answer -Name 'Truncated') }
    $Cache[$key] = $record
    $record
}

# ---- the cleanup ref and the leftovers ----

function New-GuardRunContext {
    # A copy of the context that carries a run id, with a Restore member of its own that holds an empty CleanupRefs list of its own. The executor runs handlers on a copy of the context and
    # Add-RestoreCleanupRef appends to the list that it finds, so a copy that shared the list of the caller would leak the refs into it; the caller's context is never changed.
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'It builds an object in memory.')]
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([Parameter(Mandatory)][pscustomobject]$Context, [Parameter(Mandatory)][string]$RunId)

    $copy = $Context.PSObject.Copy()
    Add-Member -InputObject $copy -NotePropertyName 'RunId' -NotePropertyValue $RunId -Force
    $member = [ordered]@{}
    $restore = Get-GuardField -InputObject $Context -Name 'Restore'
    if ($restore -is [System.Collections.IDictionary]) { foreach ($key in $restore.Keys) { $member[[string]$key] = $restore[$key] } }
    elseif ($null -ne $restore) { foreach ($property in $restore.PSObject.Properties) { $member[$property.Name] = $property.Value } }
    $member['CleanupRefs'] = [System.Collections.Generic.List[object]]::new()
    Add-Member -InputObject $copy -NotePropertyName 'Restore' -NotePropertyValue ([pscustomobject]$member) -Force
    $copy
}

function New-GuardCleanupRef {
    # The cleanup ref of one owned leftover, in the one shape of the executor: Add-RestoreCleanupRef on a context copy that carries the attributed run id, with the pending job name as
    # the proof (jobId). The copy is thrown away; the ref is a new object.
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'It builds an object in memory.')]
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][pscustomobject]$Context,
        [Parameter(Mandatory)][string]$RunId,
        [Parameter(Mandatory)][string]$ItemId,
        [Parameter(Mandatory)][string]$JobName
    )

    $runContext = New-GuardRunContext -Context $Context -RunId $RunId
    Add-RestoreCleanupRef -Context $runContext -Kind $script:CleanupRefKind -ResourceId $ItemId -Proof @{ jobId = $JobName }
}

function New-GuardLeftover {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'It builds an object in memory.')]
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][AllowEmptyString()][string]$ItemId,
        [Parameter(Mandatory)][string]$JobName,
        [AllowNull()][object]$Basis,
        [AllowNull()][object]$RunId,
        [AllowNull()][object]$ExpiresUtc,
        [string[]]$ResourceId = @(),
        [AllowNull()][object]$CleanupRef
    )

    # Typed as objects, not as strings: a [string] parameter turns $null into an empty text, and a foreign leftover has no run.
    $owned = $null -ne $RunId
    [pscustomobject][ordered]@{
        ItemId      = $ItemId
        Attribution = $(if ($owned) { $script:AttributionOwned } else { $script:AttributionForeign })
        Basis       = $Basis
        RunId       = $RunId
        JobName     = $JobName
        ExpiresUtc  = $ExpiresUtc
        ResourceIds = [string[]]@($ResourceId)
        CleanupRef  = $CleanupRef
    }
}

function Get-GuardLeftover {
    # The verdict on one pending item: owned by the run that a lease or the tags of the test machine prove, or foreign. Nothing is presumed: an item whose id is not an id of the vault, a
    # lease that names no job or another job, two runs that claim one job, a lease and a machine that name different runs, a machine that cannot be named or found, and a machine whose
    # tags prove no run are all foreign.
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][pscustomobject]$Context,
        [Parameter(Mandatory)][string]$VaultId,
        [Parameter(Mandatory)][pscustomobject]$Summary,
        [Parameter(Mandatory)][string]$JobName,
        [Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Lease,
        [Parameter(Mandatory)][hashtable]$Cache
    )

    $itemId = [string]$Summary.Id
    $foreign = New-GuardLeftover -ItemId $itemId -JobName $JobName -Basis $null -RunId $null -ExpiresUtc $null -CleanupRef $null
    if ($itemId.Length -eq 0 -or -not $itemId.StartsWith($VaultId + '/', [System.StringComparison]::OrdinalIgnoreCase)) { return $foreign }

    $claim = [System.Collections.Generic.List[object]]::new()
    foreach ($entry in $Lease) {
        if ($null -eq $entry.JobName) { continue }
        if (-not [string]::Equals($entry.ItemId, $itemId, [System.StringComparison]::OrdinalIgnoreCase)) { continue }
        if (-not [string]::Equals($entry.JobName, $JobName, [System.StringComparison]::OrdinalIgnoreCase)) { continue }
        $claim.Add($entry)
    }
    $byLease = $null
    if ($claim.Count -gt 0) {
        $run = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
        foreach ($entry in $claim) { $null = $run.Add($entry.RunId) }
        if ($run.Count -ne 1) { return $foreign }
        $byLease = $claim[0]
    }

    $group = Get-GuardRecoveryGroup -GroupId $Summary.RecoveryResourceGroupId
    $groupRead = $null
    if ($null -ne $group) { $groupRead = Get-GuardGroupRow -Context $Context -Group $group -Cache $Cache }
    $byTags = $null
    $machineName = [string]$Summary.TestMachineName
    if ($null -ne $groupRead -and [regex]::IsMatch($machineName, $script:MachineNamePattern, [System.Text.RegularExpressions.RegexOptions]::CultureInvariant)) {
        $machineId = $group.Id + $script:MachineIdInfix + $machineName
        foreach ($row in $groupRead.Row) {
            if (-not [string]::Equals($row.Id, $machineId, [System.StringComparison]::OrdinalIgnoreCase)) { continue }
            $byTags = Get-GuardTagRun -Tag $row.Tag
            break
        }
    }

    $runId = $null
    $basis = $null
    $expires = $null
    if ($null -ne $byLease) {
        if ($null -ne $byTags -and -not [string]::Equals($byTags.RunId, $byLease.RunId, [System.StringComparison]::Ordinal)) { return $foreign }
        $runId = $byLease.RunId
        $basis = $script:BasisLease
        $expires = $byLease.ExpiresUtc
    }
    elseif ($null -ne $byTags) {
        $runId = $byTags.RunId
        $basis = $script:BasisTags
        $expires = $byTags.ExpiresUtc
    }
    else { return $foreign }

    $resourceId = [System.Collections.Generic.SortedSet[string]]::new([System.StringComparer]::Ordinal)
    if ($null -ne $groupRead) {
        foreach ($row in $groupRead.Row) { if (Test-ForgeRunTag -RunTag $row.Tag -RunId $runId) { $null = $resourceId.Add($row.Id) } }
    }
    $ref = New-GuardCleanupRef -Context $Context -RunId $runId -ItemId $itemId -JobName $JobName
    New-GuardLeftover -ItemId $itemId -JobName $JobName -Basis $basis -RunId $runId -ExpiresUtc $expires -ResourceId ([string[]]@($resourceId)) -CleanupRef $ref
}

function Get-GuardLeftoverSet {
    # Everything that one pass over a vault finds: the item summaries, the leases, the verdict on each pending item and the cache of the group reads. The one place that lists the vault.
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([Parameter(Mandatory)][pscustomobject]$Context, [Parameter(Mandatory)][string]$VaultId)

    $summary = [System.Collections.Generic.List[object]]::new()
    foreach ($item in @(Get-AsrReplicatedItem -Context $Context -VaultId $VaultId)) {
        if ($null -ne $item) { $summary.Add((ConvertTo-AsrItemSummary -Item $item)) }
    }
    $lease = @(Get-AsrLease -Context $Context)
    $cache = @{}
    $leftover = [System.Collections.Generic.List[object]]::new()
    foreach ($entry in $summary) {
        $pending = Test-AsrPendingJob -Item $entry
        if (-not $pending.Pending) { continue }
        $found = Get-GuardLeftover -Context $Context -VaultId $VaultId -Summary $entry -JobName $pending.CurrentJobName -Lease $lease -Cache $cache
        $leftover.Add($found)
        Write-Verbose ('Leftover {0}: item {1} is {2}{3}.' -f $leftover.Count, (Get-GuardLogToken -Text $found.ItemId), $found.Attribution, $(if ($null -ne $found.Basis) { ' by ' + $found.Basis } else { '' }))
    }
    [pscustomobject][ordered]@{ Leftover = $leftover.ToArray(); Summary = $summary.ToArray(); Lease = $lease; Cache = $cache }
}

function Get-AsrTestFailoverLeftover {
    <#
    .SYNOPSIS
        The replicated items of a vault whose test failover waits for its cleanup, each as {ItemId, Attribution, Basis, RunId, JobName, ExpiresUtc, ResourceIds, CleanupRef}.

    .DESCRIPTION
        An item is a leftover when the client says that it waits for its cleanup (Test-AsrPendingJob: it lists the cleanup operation and names a current job). Attribution is owned or
        foreign and is proven, never presumed:

        owned, Basis lease: a lease under Context.ArtifactsDir (Get-AsrLease) names the item and the job that the item shows as pending, for exactly one run. A lease that names no job
        attributes nothing, nor does one that names another job. owned, Basis tags: the test machine of the item (the item's recovery group and TestMachineName, found by one Resource
        Graph read of the group) carries the run tags of a run. Anything else, including a lease and a machine that name two runs, is foreign: Basis, RunId and ExpiresUtc are $null,
        ResourceIds is empty and CleanupRef is $null, so another operator's test failover is never attributed to a run and never handed to the executor.

        RunId is the attributed run, JobName the name of the pending job as the item shows it, ExpiresUtc the end of the hold in UTC (the lease's expiresUtc, or the expiry of the tag
        set; $null when the tag set does not give exactly one) and ResourceIds the ids, in ordinal order, of the resources of the recovery group that carry the run tags of that run (the
        test machine, its network interfaces and its disks). CleanupRef is {kind asr-test-failover, resourceId the item, createdByRunId the attributed run, jobId the pending job name},
        built by Add-RestoreCleanupRef on a copy of the context that carries that run id: the context of the caller is not changed.

        Reads only: the list of the vault, the leases and one Resource Graph query for each recovery group (the group is checked before a query is built from it; a group that is not
        exactly /subscriptions/<id>/resourceGroups/<name> is never queried). A failure of a read passes through unchanged. Lists come out item by item: wrap the call in @(...).

    .PARAMETER Context
        The stage context: ArtifactsDir (where the leases are), and what the client and the Resource Graph wrapper read.

    .PARAMETER VaultId
        The id of the Recovery Services vault.

    .PARAMETER RunId
        Only the leftovers that are owned by this run (the case id in a live run). A value that is not a run id is an ArgumentException before any call.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][pscustomobject]$Context,
        [Parameter(Mandatory)][string]$VaultId,
        [string]$RunId
    )

    $narrow = $PSBoundParameters.ContainsKey('RunId')
    if ($narrow -and -not (Test-GuardRunId -Value $RunId)) { throw [System.ArgumentException]::new('The run id is not a run id.', 'RunId') }
    $set = Get-GuardLeftoverSet -Context $Context -VaultId $VaultId
    foreach ($found in $set.Leftover) {
        if ($narrow -and ($null -eq $found.RunId -or -not [string]::Equals($found.RunId, $RunId, [System.StringComparison]::Ordinal))) { continue }
        $found
    }
}

# ---- the hand-over to the cleanup executor ----

function New-GuardEntry {
    # One entry of the held and foreign lists, in the shape of the entries of the executor: {kind, resourceId, reason}.
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'It builds an object in memory.')]
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([Parameter(Mandatory)][string]$ResourceId, [Parameter(Mandatory)][string]$Reason)

    [pscustomobject][ordered]@{ kind = $script:CleanupRefKind; resourceId = $ResourceId; reason = $Reason }
}

function Invoke-AsrOrphanReconcile {
    <#
    .SYNOPSIS
        Hands the test failovers that wait for a cleanup, belong to a run and have passed the end of their hold to the shared cleanup executor, one call for each run:
        {removed, failed, skipped, wouldRemove, held, foreign}.

    .DESCRIPTION
        The leftovers of the vault come from the same pass as Get-AsrTestFailoverLeftover. A foreign leftover is listed in foreign and never handed over. An owned one whose
        end of the hold is later than -Now, or not known, is listed in held. An owned one whose hold has ended (ExpiresUtc is not later than -Now) is handed to
        Invoke-RestoreCleanup, with the leftovers of one run in one call, the runs in the ordinal order of the run ids, the refs in the order of the list of the vault, a context
        that is a copy of the caller's with the run id of those refs (the caller's context is never changed) and the explicit budget of Get-AsrCleanupBudgetSeconds for the number
        of refs of that call, so that the budget grows with the work and the default of the executor is never relied on. The refs carry the proof that the executor re-checks
        (the run id, and for the handler the pending job); the guard removes nothing itself, never calls a cleanup starter of the client and sends nothing to the service but
        the reads.

        removed, failed, skipped and wouldRemove are the lists of the executor, merged in the order of the calls, with the entries {kind, resourceId, reason} (a failed entry of
        the executor may carry more). A ref that failed stays pending and owned, so the next run of this function finds it again and hands it over again; once cleaned, an item
        is not pending and a second run changes nothing. A failing ref never stops the others, and a call whose refs all failed does not stop the next run. An exception of the
        executor (a context that cannot protect anything) is not caught.

        -WhatIf (and a global $WhatIfPreference, and a -Confirm that is answered no) is decided here, where the side effect is owned, and passed to the executor explicitly,
        because the preference of this function does not reach a function of another module: the executor then lists what it would remove in wouldRemove and removes nothing.
        Lists come out of the result as arrays, also when they hold none or one entry. A log line carries an ordinal and a short hash and never a name.

    .PARAMETER Context
        The stage context: ArtifactsDir (where the leases are), RunId, SourceCellRg and the subscription, which the executor needs.

    .PARAMETER VaultId
        The id of the Recovery Services vault.

    .PARAMETER Now
        The instant against which the end of a hold is read, a UTC or local date and time; a date of the kind Unspecified is an ArgumentException before any call. The clock of the
        client (Get-AsrNow) when it is not given.
    #>
    [CmdletBinding(SupportsShouldProcess)]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][pscustomobject]$Context,
        [Parameter(Mandatory)][string]$VaultId,
        [datetime]$Now
    )

    $instant = $null
    if ($PSBoundParameters.ContainsKey('Now')) {
        if ($Now.Kind -eq [System.DateTimeKind]::Unspecified) { throw [System.ArgumentException]::new('Now has no time zone: give a UTC or a local date and time.', 'Now') }
        $instant = $Now.ToUniversalTime()
    }
    else { $instant = (Get-AsrNow).ToUniversalTime() }

    $set = Get-GuardLeftoverSet -Context $Context -VaultId $VaultId
    $held = [System.Collections.Generic.List[object]]::new()
    $foreign = [System.Collections.Generic.List[object]]::new()
    $byRun = [System.Collections.Generic.SortedDictionary[string, System.Collections.Generic.List[object]]]::new([System.StringComparer]::Ordinal)
    foreach ($found in $set.Leftover) {
        if ([string]::Equals($found.Attribution, $script:AttributionForeign, [System.StringComparison]::Ordinal)) { $foreign.Add((New-GuardEntry -ResourceId $found.ItemId -Reason $script:ReasonForeign)) }
        elseif ($null -eq $found.ExpiresUtc -or $found.ExpiresUtc -gt $instant) { $held.Add((New-GuardEntry -ResourceId $found.ItemId -Reason $script:ReasonHold)) }
        else {
            if (-not $byRun.ContainsKey($found.RunId)) { $byRun[$found.RunId] = [System.Collections.Generic.List[object]]::new() }
            $byRun[$found.RunId].Add($found)
        }
    }

    $merged = [ordered]@{}
    foreach ($name in $script:ExecutorListName) { $merged[$name] = [System.Collections.Generic.List[object]]::new() }
    $ordinal = 0
    foreach ($runId in $byRun.Keys) {
        $ordinal++
        $refs = [object[]]@($byRun[$runId] | ForEach-Object { $_.CleanupRef })
        $runHash = Get-GuardLogToken -Text $runId
        $proceed = $PSCmdlet.ShouldProcess(('{0} leftover(s) of run {1}' -f $refs.Count, $runHash), 'Hand to the cleanup executor')
        Write-Verbose ('Run {0} ({1}): {2} leftover(s) handed to the cleanup executor{3}.' -f $ordinal, $runHash, $refs.Count, $(if ($proceed) { '' } else { ' as a preview' }))
        $answer = Invoke-RestoreCleanup -CleanupRefs $refs -Context (New-GuardRunContext -Context $Context -RunId $runId) -BudgetSeconds (Get-AsrCleanupBudgetSeconds -RefCount $refs.Count) -WhatIf:(-not $proceed)
        foreach ($name in $script:ExecutorListName) {
            foreach ($entry in (Get-GuardEntry -InputObject $answer -Name $name)) { $merged[$name].Add($entry) }
        }
    }
    [pscustomobject][ordered]@{
        removed     = $merged['removed'].ToArray()
        failed      = $merged['failed'].ToArray()
        skipped     = $merged['skipped'].ToArray()
        wouldRemove = $merged['wouldRemove'].ToArray()
        held        = $held.ToArray()
        foreign     = $foreign.ToArray()
    }
}

# ---- the assertion that nothing of a run is left ----

function Get-GuardRunIdTagName {
    # The names of the tags that carry the run id as their value, as the one writer of the run tags (Get-ForgeRunTag) writes them: the writer is asked, no name is typed here. It is asked twice with
    # a different hold, so that the tag of the hold, whose value is a number that a run id of digits can equal, is not taken for an id tag. The list is handed back whole (the comma): do not wrap the call in @().
    [CmdletBinding()]
    [OutputType([string[]])]
    param([Parameter(Mandatory)][string]$RunId)

    $short = Get-ForgeRunTag -RunId $RunId -TtlMinutes 1
    $long = Get-ForgeRunTag -RunId $RunId -TtlMinutes 2
    $name = [System.Collections.Generic.List[string]]::new()
    foreach ($pair in $short.GetEnumerator()) {
        $same = [string]::Equals([string]$pair.Value, $RunId, [System.StringComparison]::Ordinal)
        if ($same -and $long.ContainsKey($pair.Key) -and [string]::Equals([string]$long[$pair.Key], $RunId, [System.StringComparison]::Ordinal)) { $name.Add([string]$pair.Key) }
    }
    , $name.ToArray()
}

function Test-GuardRunIdTag {
    # Whether a tag map names the run: one of the id tags has the run id as its value. A tag name is read without regard to letter case, as Azure reads it, and the value ordinally, so that
    # another letter case, a space or an invisible character is another run. A resource with only an id tag counts, although the set is not whole: a leak is looked for by the id.
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [Parameter(Mandatory)][AllowEmptyCollection()][System.Collections.Generic.Dictionary[string, string]]$Tag,
        [Parameter(Mandatory)][AllowEmptyCollection()][string[]]$IdTagName,
        [Parameter(Mandatory)][string]$RunId
    )

    foreach ($pair in $Tag.GetEnumerator()) {
        if (-not [string]::Equals($pair.Value, $RunId, [System.StringComparison]::Ordinal)) { continue }
        foreach ($name in $IdTagName) { if ([string]::Equals($pair.Key, $name, [System.StringComparison]::OrdinalIgnoreCase)) { return $true } }
    }
    $false
}

function Assert-AsrNoLeftover {
    <#
    .SYNOPSIS
        Raises Asr.LeftoverFound when anything of the run is left: a test failover of the run that still waits for its cleanup, or a resource of the run in a recovery group of the run.

    .DESCRIPTION
        The leftovers are those of Get-AsrTestFailoverLeftover that are owned by -RunId. The recovery groups that are read are the distinct recovery groups of the items that the run leases
        (the leases of the run under Context.ArtifactsDir, found in the list of the vault: an item that completed and was cleaned is still listed and still names its group) and of the
        pending items that are attributed to the run; with none, only the leftover check runs. A resource of those groups is the run's when one of its id tags has the run id as its
        value (the names of the id tags are asked of Get-ForgeRunTag, and none is typed here), so a resource that was left with only some of the run tags is found as well. The group of a
        foreign leftover is not read for the run, and a foreign leftover is information only: it is counted in a verbose line and never in the error.

        The error is the typed Asr.LeftoverFound of the client, whose Items are the ordinals leftover-1, leftover-2 and so on (in the order of the list of the vault) and resource-1, resource-2
        and so on (in the ordinal order of the resource ids, each resource once): never a name. When nothing is found but a read of a group was cut short (the Resource Graph truncated the
        answer), nothing can be said to be gone, and the error is Asr.NoResponse. A failure of a read passes through unchanged. Nothing is returned when nothing is left.

    .PARAMETER Context
        The stage context: ArtifactsDir (where the leases are), and what the client and the Resource Graph wrapper read.

    .PARAMETER VaultId
        The id of the Recovery Services vault.

    .PARAMETER RunId
        The run (the case id in a live run). A value that is not a run id is an ArgumentException before any call.
    #>
    [CmdletBinding()]
    [OutputType([void])]
    param(
        [Parameter(Mandatory)][pscustomobject]$Context,
        [Parameter(Mandatory)][string]$VaultId,
        [Parameter(Mandatory)][AllowEmptyString()][string]$RunId
    )

    if (-not (Test-GuardRunId -Value $RunId)) { throw [System.ArgumentException]::new('The run id is not a run id.', 'RunId') }
    $idTagName = Get-GuardRunIdTagName -RunId $RunId
    $set = Get-GuardLeftoverSet -Context $Context -VaultId $VaultId

    $owned = [System.Collections.Generic.List[object]]::new()
    $foreignCount = 0
    foreach ($found in $set.Leftover) {
        if ($null -eq $found.RunId) { $foreignCount++ }
        elseif ([string]::Equals($found.RunId, $RunId, [System.StringComparison]::Ordinal)) { $owned.Add($found) }
    }

    $summaryById = [System.Collections.Generic.Dictionary[string, object]]::new([System.StringComparer]::OrdinalIgnoreCase)
    foreach ($entry in $set.Summary) { $null = $summaryById.TryAdd([string]$entry.Id, $entry) }
    $itemId = [System.Collections.Generic.List[string]]::new()
    foreach ($lease in $set.Lease) { if ([string]::Equals($lease.RunId, $RunId, [System.StringComparison]::Ordinal)) { $itemId.Add([string]$lease.ItemId) } }
    foreach ($found in $owned) { $itemId.Add($found.ItemId) }
    $group = [System.Collections.Generic.SortedDictionary[string, object]]::new([System.StringComparer]::Ordinal)
    foreach ($id in $itemId) {
        if (-not $summaryById.ContainsKey($id)) { continue }
        $place = Get-GuardRecoveryGroup -GroupId $summaryById[$id].RecoveryResourceGroupId
        if ($null -ne $place) { $group[$place.Id.ToLowerInvariant()] = $place }
    }

    $resource = [System.Collections.Generic.SortedSet[string]]::new([System.StringComparer]::Ordinal)
    $truncated = $false
    foreach ($place in $group.Values) {
        $read = Get-GuardGroupRow -Context $Context -Group $place -Cache $set.Cache
        if ($read.Truncated) { $truncated = $true }
        foreach ($row in $read.Row) { if (Test-GuardRunIdTag -Tag $row.Tag -IdTagName $idTagName -RunId $RunId) { $null = $resource.Add($row.Id) } }
    }

    Write-Verbose ('Run ({0}): {1} leftover(s) and {2} resource(s) of the run found in {3} recovery group(s); {4} foreign leftover(s) not counted.' -f (Get-GuardLogToken -Text $RunId), $owned.Count, $resource.Count, $group.Count, $foreignCount)
    $item = [System.Collections.Generic.List[string]]::new()
    for ($number = 1; $number -le $owned.Count; $number++) { $item.Add('leftover-' + $number) }
    for ($number = 1; $number -le $resource.Count; $number++) { $item.Add('resource-' + $number) }
    if ($item.Count -gt 0) { throw (New-AsrError -ErrorId 'Asr.LeftoverFound' -Items ([string[]]$item.ToArray())) }
    if ($truncated) { throw (New-AsrError -ErrorId 'Asr.NoResponse') }
}

Export-ModuleMember -Function Assert-AsrNoLeftover, Get-AsrTestFailoverLeftover, Invoke-AsrOrphanReconcile, Test-AsrCostGuard
