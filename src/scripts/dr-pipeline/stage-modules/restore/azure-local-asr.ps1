#Requires -Version 7.4

<#
.SYNOPSIS
    The optional restore provider azure-local-asr: starts an Azure Site Recovery test failover of replicated Azure Local virtual machines into the twin's isolated
    network, polls the job to its hand-over and returns a restore-provider-result result.

.DESCRIPTION
    The module is opt-in (enabled false in every CELL type, maturity preview, never required): the documentation of Azure Local general availability conflicts (one Learn page
    says generally available, another says preview), the provider type of an Azure Local item is unknown and no live run is recorded. It follows asr-test-failover: the same primitives, the same
    pre-flight with the target-group check for the recovery group of the item, the same order of calls and the same cleanup refs (the kind asr-test-failover, which its cleanup handler serves).

    It targets items of the kind azure-local only. The client maps no instance type to that kind while the provider type is unknown, so every Azure Local item reads as the kind
    other and the module answers unavailable(provider-type-unconfirmed) with no write. unverified: the success path is reached only through a client that knows the kind, and it is tested with the
    two client functions that stand for it (the kind of an item and the start) mocked at this boundary.

    The script is called twice by Invoke-RestoreProvider: -Preflight first (it answers {checks[{id, state, reason}]} and writes nothing), then for the run. Every Site Recovery call goes through
    AsrReplication.psm1, the one client of the group; this script holds no Site Recovery path, no delete and no cleanup of its own.

    Order of the work of one call: the pre-flight checks, then for each item: the lease of an earlier call of this run (a named one rebuilds the result with no POST, an unnamed
    one is start-unconfirmed), Add-RestoreCleanupRef BEFORE the start, the lease with no job name, the start (it returns the job NAME that the item confirmed, never a header value), the lease with the
    name, Set-RestoreCleanupProof (the job name) before the first poll, the poll, the tags of the machine. A completed call keeps its refs: Stages 3 to 5 validate the machine and the end-of-drill
    cleanup of the driver removes it. A call that did not complete cleans up in its own finally with ONE Invoke-RestoreCleanup over every ref of the call and the explicit budget of
    Get-AsrCleanupBudgetSeconds.

    The pre-flight check id is the reason of unavailable(<id>): options, dr-unsupported (sourceCloud aws or gcp, no Azure call), artifacts-dir (no folder for the lease), rbac (the vault read is
    refused), item-limit, provider-type-unconfirmed, replication-state, recovery-point, stale-test-failover, target-group, network-isolation, and the core ids target-vnet, region and role of
    Test-RestorePreflight. quota is not evaluated: neither the item nor the client names the size of the test machine.
#>
param([Parameter(Mandatory)][pscustomobject]$Context, [hashtable]$Options = @{}, [switch]$Preflight)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$libDir = Join-Path $PSScriptRoot '..' '..' 'lib'
foreach ($module in @('ScanEngine.Common', 'ForgeRunTag', 'DrPipeline.Common', 'ScanQuery', 'RestoreProvider', 'RestorePreflight', 'AsrReplication')) {
    Import-Module -Name (Join-Path $libDir "$module.psm1") -ErrorAction Stop
}

$providerId = 'azure-local-asr'
$providerVersion = '1.0.0'
$providerKind = 'native'
$cleanupKind = 'asr-test-failover'
$recoveryPointSource = 'azure-site-recovery'
$azureLocalKind = 'azure-local'
$handOverDescription = 'WaitingForStopTestFailover'
$cleanupOperation = 'TestFailoverCleanup'
$ordinal = [System.StringComparison]::Ordinal
$ignoreCase = [System.StringComparison]::OrdinalIgnoreCase

# What the recorded manifest of the live reads says (learn.azureLocalGa and learn.azureLocalProviderType): a test holds these words equal to the manifest where the recording exists, so that a change of the manifest cannot pass unseen.
$manifestEvidence = @{ azureLocalGa = 'ga'; azureLocalProviderType = 'unknown' }

$optionName = @('vaultId', 'itemNames', 'networkId', 'recoveryPointOption', 'recoveryPointAt', 'sourceCloud', 'timeoutMinutes', 'pollSeconds', 'holdMinutes', 'maxItems')
$pointOptionName = @('latest-processed', 'latest', 'latest-app-consistent', 'custom')
$sourceCloudName = @('azure', 'on-premises', 'aws', 'gcp')
$unsupportedCloud = @('aws', 'gcp')
$optionBound = @{ timeoutMinutes = @(1, 240, 60); pollSeconds = @(5, 300, 30); holdMinutes = @(1, 480, 120); maxItems = @(1, 6, 5) }
# unverified: the actions that the account needs on the twin network to create the test machine in it (the Learn page names the permission and no action).
$twinNetworkAction = @('Microsoft.Network/virtualNetworks/read', 'Microsoft.Network/virtualNetworks/subnets/join/action')

function Get-MaturityNote {
    # What the pre-flight says about this module: what the recorded manifest of the live reads says about Azure Local general availability, that the provider type is unconfirmed and that no live run is recorded.
    $ga = switch ($manifestEvidence.azureLocalGa) {
        'ga' { 'one Learn page says that Site Recovery for Azure Local is generally available and another says that it is in preview' }
        'preview' { 'Learn says that Site Recovery for Azure Local is in preview' }
        default { 'no Learn page states the general availability of Site Recovery for Azure Local' }
    }
    $type = $(if ([string]::Equals($manifestEvidence.azureLocalProviderType, 'unknown', $ordinal)) { 'the provider type of an Azure Local item is unconfirmed' } else { 'the provider type of an Azure Local item is ' + $manifestEvidence.azureLocalProviderType })
    'Azure Local general availability: ' + $ga + '; ' + $type + '; no live run is recorded, so the module stays in preview and opt-in.'
}

# ---- small readers ----

function Read-Member {
    # A member of a dictionary or of an object by name, or $null when it has none.
    param([AllowNull()][object]$InputObject, [Parameter(Mandatory)][string]$Name)
    if ($null -eq $InputObject -or $InputObject -is [string]) { return $null }
    if ($InputObject -is [System.Collections.IDictionary]) { if ($InputObject.Contains($Name)) { return $InputObject[$Name] }; return $null }
    $property = $InputObject.PSObject.Properties[$Name]
    if ($null -eq $property) { return $null }
    $property.Value
}

function Test-Segment {
    param([AllowNull()][object]$Value)
    $Value -is [string] -and [regex]::IsMatch($Value, '\A(?!\.{1,2}\z)[A-Za-z0-9._-]{1,90}\z', [System.Text.RegularExpressions.RegexOptions]::CultureInvariant)
}

function Test-GuidText {
    param([AllowNull()][object]$Value)
    $Value -is [string] -and [regex]::IsMatch($Value, '\A[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12}\z', [System.Text.RegularExpressions.RegexOptions]::CultureInvariant)
}

function ConvertFrom-ArmId {
    # A resource group id (five parts) or a resource id of one provider, one type and one name (nine parts) as {Subscription, Group, Provider, Type, Name}, or $null.
    param([AllowNull()][object]$Id)
    if ($Id -isnot [string] -or $Id.Length -eq 0 -or $Id.Length -gt 1024) { return $null }
    $part = $Id.Split('/')
    if ($part.Count -ne 5 -and $part.Count -ne 9) { return $null }
    if ($part[0].Length -ne 0 -or -not [string]::Equals($part[1], 'subscriptions', $ignoreCase) -or -not (Test-GuidText $part[2]) -or -not [string]::Equals($part[3], 'resourceGroups', $ignoreCase) -or -not (Test-Segment $part[4])) { return $null }
    $parsed = @{ Subscription = $part[2]; Group = $part[4]; Provider = ''; Type = ''; Name = '' }
    if ($part.Count -eq 9) {
        if (-not [string]::Equals($part[5], 'providers', $ignoreCase) -or -not (Test-Segment $part[6]) -or -not (Test-Segment $part[7]) -or -not (Test-Segment $part[8])) { return $null }
        $parsed.Provider = $part[6]; $parsed.Type = $part[7]; $parsed.Name = $part[8]
    }
    [pscustomobject]$parsed
}

function Test-ResourceKind {
    param([AllowNull()][object]$Parsed, [Parameter(Mandatory)][string]$Provider, [Parameter(Mandatory)][string]$Type)
    $null -ne $Parsed -and [string]::Equals($Parsed.Provider, $Provider, $ignoreCase) -and [string]::Equals($Parsed.Type, $Type, $ignoreCase)
}

function ConvertTo-RegionKey {
    # A region for comparison: lower case, no white space ('East US' and 'eastus' are one region).
    param([AllowNull()][object]$Region)
    if ($Region -isnot [string]) { return '' }
    ([regex]::Replace($Region, '\s', '')).ToLowerInvariant()
}

function ConvertTo-UtcInstant {
    # A recoveryPointAt as a UTC [datetime], or $null: a date of the kind Utc or Local, or a text that ends in Z or an offset (a time with no zone is never read).
    param([AllowNull()][object]$Value)
    if ($Value -is [datetime]) {
        if ($Value.Kind -eq [System.DateTimeKind]::Unspecified) { return $null }
        return $Value.ToUniversalTime()
    }
    if ($Value -isnot [string] -or -not [regex]::IsMatch($Value, '(?:Z|[+-][0-9]{2}:[0-9]{2})\z', [System.Text.RegularExpressions.RegexOptions]::CultureInvariant)) { return $null }
    $parsed = [datetimeoffset]::MinValue
    if ([datetimeoffset]::TryParse($Value, [cultureinfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::None, [ref]$parsed)) { return $parsed.UtcDateTime }
    $null
}

function ConvertTo-IsoUtc {
    param([Parameter(Mandatory)][datetime]$Value)
    $Value.ToUniversalTime().ToString("yyyy-MM-dd'T'HH:mm:ss'Z'", [cultureinfo]::InvariantCulture)
}

function New-Check {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'It builds an object in memory.')]
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Id, [Parameter(Mandatory)][ValidateSet('pass', 'unavailable')][string]$State, [AllowNull()][string]$Reason = $null)
    [pscustomobject][ordered]@{ id = $Id; state = $State; reason = $Reason }
}

# ---- the options: the problems are named by option and never carry a value ----

function Get-OptionProblem {
    # The resolved options and the list of what is wrong with them.
    param([Parameter(Mandatory)][hashtable]$Option)

    $problem = [System.Collections.Generic.List[string]]::new()
    foreach ($key in $Option.Keys) { if ($key -isnot [string] -or $optionName -cnotcontains $key) { $problem.Add('an option that the provider does not have') } }
    $resolved = @{ VaultId = $null; ItemNames = $null; NetworkId = $null; PointOption = 'latest-processed'; PointAt = $null; SourceCloud = 'on-premises' }
    foreach ($name in $optionBound.Keys) { $resolved[$name] = $optionBound[$name][2] }

    $vault = $(if ($Option.ContainsKey('vaultId')) { $Option['vaultId'] } else { $null })
    if (-not (Test-ResourceKind -Parsed (ConvertFrom-ArmId $vault) -Provider 'Microsoft.RecoveryServices' -Type 'vaults')) { $problem.Add('vaultId is required and must be the id of a Recovery Services vault') } else { $resolved.VaultId = $vault }

    if ($Option.ContainsKey('itemNames')) {
        $names = $Option['itemNames']
        $valid = $names -is [System.Collections.IList] -and $names -isnot [string] -and @($names).Count -gt 0
        if ($valid) { foreach ($name in $names) { if ($name -isnot [string] -or -not [regex]::IsMatch($name, '\A[A-Za-z0-9][A-Za-z0-9._;-]{0,259}\z', [System.Text.RegularExpressions.RegexOptions]::CultureInvariant)) { $valid = $false } } }
        if ($valid) { $resolved.ItemNames = [string[]]@($names) } else { $problem.Add('itemNames must be a list of item names') }
    }

    $twinVnet = Read-Member (Read-Member $Context 'Twin') 'VnetId'
    if ($Option.ContainsKey('networkId')) {
        if (-not (Test-ResourceKind -Parsed (ConvertFrom-ArmId $Option['networkId']) -Provider 'Microsoft.Network' -Type 'virtualNetworks')) { $problem.Add('networkId must be the id of a virtual network') } else { $resolved.NetworkId = $Option['networkId'] }
    }
    elseif ($twinVnet -is [string] -and $twinVnet.Length -gt 0) { $resolved.NetworkId = $twinVnet }

    if ($Option.ContainsKey('recoveryPointOption')) {
        $given = $Option['recoveryPointOption']
        if ($given -isnot [string] -or $pointOptionName -cnotcontains $given) { $problem.Add('recoveryPointOption must be latest-processed, latest, latest-app-consistent or custom') } else { $resolved.PointOption = $given }
    }
    if ($resolved.PointOption -ceq 'custom') {
        $at = $(if ($Option.ContainsKey('recoveryPointAt')) { ConvertTo-UtcInstant $Option['recoveryPointAt'] } else { $null })
        if ($null -eq $at) { $problem.Add('recoveryPointAt is required for custom and must be a time with a zone') } else { $resolved.PointAt = $at }
    }

    if ($Option.ContainsKey('sourceCloud')) {
        $cloud = $Option['sourceCloud']
        if ($cloud -isnot [string] -or $sourceCloudName -cnotcontains $cloud) { $problem.Add('sourceCloud must be azure, on-premises, aws or gcp') } else { $resolved.SourceCloud = $cloud }
    }
    foreach ($name in $optionBound.Keys) {
        if (-not $Option.ContainsKey($name)) { continue }
        $number = $Option[$name]
        $isWhole = $number -is [int] -or $number -is [long]
        if ($isWhole -and $number -ge $optionBound[$name][0] -and $number -le $optionBound[$name][1]) { $resolved[$name] = [int]$number } else { $problem.Add("$name must be a whole number from $($optionBound[$name][0]) to $($optionBound[$name][1])") }
    }
    [pscustomobject]@{ Value = $resolved; Problem = [string[]]$problem.ToArray() }
}

# ---- the pre-flight ----

function Get-ErrorId {
    param([Parameter(Mandatory)][System.Management.Automation.ErrorRecord]$ErrorRecord)
    $ErrorRecord.FullyQualifiedErrorId
}

function Test-ListsCleanup {
    param([Parameter(Mandatory)][pscustomobject]$Item)
    @($Item.AllowedOperations | Where-Object { [string]::Equals($_, $cleanupOperation, $ignoreCase) }).Count -gt 0
}

function Get-OwnLease {
    # The lease that an earlier call of this run wrote for the item, or $null (the folder may hold none).
    param([Parameter(Mandatory)][string]$ItemId)
    $found = @(Get-AsrLease -Context $Context -RunId ([string]$Context.RunId) -ItemId $ItemId)
    if ($found.Count -eq 0) { return $null }
    $found[0]
}

function Test-StaleTestFailover {
    # A pending test failover that this run did not start: no lease of this run names it. An unnamed lease is a start that was never confirmed: the body of the run answers it
    # (start-unconfirmed) and never adopts what is pending.
    param([Parameter(Mandatory)][pscustomobject]$Item)
    if (-not (Test-ListsCleanup -Item $Item)) { return $false }
    $lease = Get-OwnLease -ItemId $Item.Id
    if ($null -eq $lease) { return $true }
    if ([string]::IsNullOrEmpty([string]$lease.JobName)) { return $false }
    -not [string]::Equals([string]$lease.JobName, $Item.CurrentJobName, $ignoreCase)
}

function Select-RecoveryPoint {
    # The point that the option names for one item, as {Ok, Reason, Point}; a read that fails is not a point.
    param([Parameter(Mandatory)][pscustomobject]$Item, [Parameter(Mandatory)][pscustomobject]$Option)
    try {
        $points = @(Get-AsrRecoveryPoint -Context $Context -ItemId $Item.Id)
        $arguments = @{ RecoveryPoint = $points; Option = $Option.PointOption }
        if ($Option.PointOption -ceq 'custom') { $arguments['At'] = $Option.PointAt }
        [pscustomobject]@{ Ok = $true; Reason = $null; Point = (Select-AsrRecoveryPoint @arguments); List = $points }
    }
    catch {
        $id = Get-ErrorId $_
        if ($id -ceq 'Asr.NoRecoveryPoint') { return [pscustomobject]@{ Ok = $false; Reason = 'no-recovery-point'; Point = $null; List = @() } }
        if ($id -clike 'Asr.*') { return [pscustomobject]@{ Ok = $false; Reason = 'read-failed'; Point = $null; List = @() } }
        throw
    }
}

function Test-TargetGroup {
    # The recovery group of an item: it lies in the subscription of the item, no protected group is it (the one definition: Get-RestoreProtectedGroup, the group of the
    # source machine of the item added, the vault not), it exists and its location is the recovery region of the item. Returns {Ok, Reason, Group}.
    param([Parameter(Mandatory)][pscustomobject]$Item)

    $parsed = ConvertFrom-ArmId $Item.RecoveryResourceGroupId
    if ($null -eq $parsed -or $parsed.Provider.Length -gt 0) { return [pscustomobject]@{ Ok = $false; Reason = 'group-unreadable: the item names no recovery group'; Group = '' } }
    $group = $parsed.Group
    $itemParts = ([string]$Item.Id).Split('/')
    $itemSubscription = $(if ($itemParts.Count -gt 2) { $itemParts[2] } else { '' })
    $fail = { param($Rule) [pscustomobject]@{ Ok = $false; Reason = ('{0}: recovery group {1}' -f $Rule, $group); Group = $group } }
    if (-not [string]::Equals($parsed.Subscription, $itemSubscription, $ignoreCase)) { return (& $fail 'other-subscription') }
    $sourceCell = Read-Member $Context 'SourceCellRg'
    if ($sourceCell -isnot [string] -or [string]::IsNullOrWhiteSpace($sourceCell)) { return (& $fail 'source-group-unknown') }
    # The function returns one array object: a cast keeps it flat, where @() would wrap it once more.
    [string[]]$protected = Get-RestoreProtectedGroup -Context $Context -ProtectedResourceGroup @($(if ($Item.SourceResourceGroup.Length -gt 0) { $Item.SourceResourceGroup }))
    for ($index = 0; $index -lt $protected.Count; $index++) {
        try { Assert-NotSourceCellRg -TwinRg $group -SourceCellRg $protected[$index] }
        catch { return (& $fail $(if ($index -eq 0) { 'source-group' } else { 'protected-group' })) }
    }
    $query = "resourcecontainers | where type =~ 'microsoft.resources/subscriptions/resourcegroups' | where name =~ '$group' | project name, location"
    try { $rows = @((Invoke-ScanAzGraph -Context $Context -Query $query -SubscriptionId $parsed.Subscription).Rows) }
    catch [ScanAzRestFailed], [ScanAzRestRefused], [ScanDeadlineExceeded] { return (& $fail 'group-read-failed') }
    if ($rows.Count -eq 0) { return (& $fail 'group-not-found') }
    if ((ConvertTo-RegionKey (Read-Member $rows[0] 'location')) -cne (ConvertTo-RegionKey $Item.RecoveryRegion) -or [string]::IsNullOrEmpty($Item.RecoveryRegion)) { return (& $fail 'other-region') }
    [pscustomobject]@{ Ok = $true; Reason = ('recovery group {0}' -f $group); Group = $group }
}

function Test-NetworkIsolation {
    # The network of the test machine: a network of the twin group, never the recovery network of the item, in the recovery region of the item. The region of the twin
    # network is the region of the twin when the network is the one of the twin, and one Resource Graph read of its location otherwise. Returns the reason, or $null.
    param([Parameter(Mandatory)][pscustomobject]$Item, [AllowNull()][string]$NetworkId)

    $network = ConvertFrom-ArmId $NetworkId
    if (-not (Test-ResourceKind -Parsed $network -Provider 'Microsoft.Network' -Type 'virtualNetworks')) { return 'network-unknown' }
    if ([string]::Equals($NetworkId, $Item.RecoveryNetworkId, $ignoreCase)) { return 'is-recovery-network' }
    $twin = Read-Member $Context 'Twin'
    $twinSubscription = Read-Member $twin 'SubscriptionId'
    $twinGroup = Read-Member $twin 'ResourceGroup'
    if (-not [string]::Equals($network.Subscription, [string]$twinSubscription, $ignoreCase) -or -not [string]::Equals($network.Group, [string]$twinGroup, $ignoreCase)) { return 'outside-twin-group' }
    $region = $null
    if ([string]::Equals($NetworkId, [string](Read-Member $twin 'VnetId'), $ignoreCase)) { $region = Read-Member $twin 'Region' }
    else {
        $query = "resources | where type =~ 'microsoft.network/virtualnetworks' | where id =~ '$NetworkId' | project id, location"
        try { $rows = @((Invoke-ScanAzGraph -Context $Context -Query $query -SubscriptionId $network.Subscription).Rows) }
        catch [ScanAzRestFailed], [ScanAzRestRefused], [ScanDeadlineExceeded] { return 'network-read-failed' }
        if ($rows.Count -eq 0) { return 'network-not-found' }
        $region = Read-Member $rows[0] 'location'
    }
    $key = ConvertTo-RegionKey $region
    if ($key.Length -eq 0 -or $key -cne (ConvertTo-RegionKey $Item.RecoveryRegion)) { return 'region-mismatch' }
    $null
}

function Get-Preflight {
    # Every check of the pre-flight in the order of the descriptor, and what the run needs: the items in scope and the point that the option picks for each. It reads and writes
    # nothing else. A check that cannot be made because an earlier one failed for good is left out.
    param([Parameter(Mandatory)][pscustomobject]$Option)

    $check = [System.Collections.Generic.List[object]]::new()
    $answer = { param($Candidate, $Point) [pscustomobject]@{ Check = [object[]]$check.ToArray(); Candidate = @($Candidate); Point = $Point } }
    $note = Get-MaturityNote
    if ($unsupportedCloud -ccontains $Option.SourceCloud) { $check.Add((New-Check 'dr-unsupported' 'unavailable' 'source-cloud')); return (& $answer @() @{}) }
    $folder = Read-Member $Context 'ArtifactsDir'
    if ($folder -isnot [string] -or [string]::IsNullOrWhiteSpace($folder)) { $check.Add((New-Check 'artifacts-dir' 'unavailable' 'no-artifacts-folder')); return (& $answer @() @{}) }

    try { $all = @(Get-AsrReplicatedItem -Context $Context -VaultId $Option.VaultId | ForEach-Object { ConvertTo-AsrItemSummary -Item $_ }) }
    catch {
        $id = Get-ErrorId $_
        if ($id -ceq 'Asr.Forbidden') { $check.Add((New-Check 'rbac' 'unavailable' 'vault-read-refused')); return (& $answer @() @{}) }
        if ($id -clike 'Asr.*') { $check.Add((New-Check 'replication-state' 'unavailable' 'vault-read-failed')); return (& $answer @() @{}) }
        throw
    }
    $scope = $all
    if ($null -ne $Option.ItemNames) {
        $scope = @($all | Where-Object { $name = $_.Name; @($Option.ItemNames | Where-Object { [string]::Equals($_, $name, $ignoreCase) }).Count -gt 0 })
        $missing = @($Option.ItemNames | Where-Object { $name = $_; @($scope | Where-Object { [string]::Equals($_.Name, $name, $ignoreCase) }).Count -eq 0 })
        if ($missing.Count -gt 0) { $check.Add((New-Check 'replication-state' 'unavailable' 'item-not-found')); return (& $answer @() @{}) }
    }
    $candidate = @($scope | Where-Object { $_.Kind -ceq $azureLocalKind })
    $unconfirmed = @($scope | Where-Object { $_.Kind -ceq 'other' })
    if ($null -ne $Option.ItemNames) {
        if ($candidate.Count -ne $scope.Count) {
            if ($unconfirmed.Count -gt 0) { $check.Add((New-Check 'provider-type-unconfirmed' 'unavailable' ('item-kind-unconfirmed: ' + $note))) } else { $check.Add((New-Check 'replication-state' 'unavailable' 'kind-not-selected')) }
            return (& $answer @() @{})
        }
    }
    elseif ($candidate.Count -eq 0) {
        if ($unconfirmed.Count -gt 0) { $check.Add((New-Check 'provider-type-unconfirmed' 'unavailable' ('item-kind-unconfirmed: ' + $note))) } else { $check.Add((New-Check 'replication-state' 'unavailable' 'no-matching-item')) }
        return (& $answer @() @{})
    }
    if ($candidate.Count -gt $Option.MaxItems) { $check.Add((New-Check 'item-limit' 'unavailable' 'more-items-than-maxItems')); return (& $answer @() @{}) }

    $state = $null
    foreach ($item in $candidate) {
        if ($item.ProtectionState -cne 'Protected') { $state = 'not-protected'; break }
        if ([string]::IsNullOrEmpty($item.ReplicationHealth)) { $state = 'health-unknown'; break }
        if ($item.ReplicationHealth -ceq 'Critical') { $state = 'critical-health'; break }
    }
    $check.Add((New-Check 'replication-state' $(if ($null -eq $state) { 'pass' } else { 'unavailable' }) $(if ($null -eq $state) { $note } else { $state })))

    $point = @{}
    $pointReason = $null
    foreach ($item in $candidate) {
        $picked = Select-RecoveryPoint -Item $item -Option $Option
        if ($picked.Ok) { $point[$item.Id] = $picked } elseif ($null -eq $pointReason) { $pointReason = $picked.Reason }
    }
    $check.Add((New-Check 'recovery-point' $(if ($null -eq $pointReason) { 'pass' } else { 'unavailable' }) $pointReason))

    $stale = @($candidate | Where-Object { Test-StaleTestFailover -Item $_ })
    $check.Add((New-Check 'stale-test-failover' $(if ($stale.Count -eq 0) { 'pass' } else { 'unavailable' }) $(if ($stale.Count -eq 0) { $null } else { 'a-test-failover-that-this-run-did-not-start-is-pending' })))

    $groupFailure = $null
    $groups = [System.Collections.Generic.List[string]]::new()
    $seenGroup = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    foreach ($item in $candidate) {
        $key = [string]$item.RecoveryResourceGroupId + '|' + $item.SourceResourceGroup
        if (-not $seenGroup.Add($key)) { continue }
        $result = Test-TargetGroup -Item $item
        if (-not $result.Ok -and $null -eq $groupFailure) { $groupFailure = $result.Reason }
        if ($result.Ok -and -not $groups.Contains($result.Group)) { $groups.Add($result.Group) }
    }
    $check.Add((New-Check 'target-group' $(if ($null -eq $groupFailure) { 'pass' } else { 'unavailable' }) $(if ($null -eq $groupFailure) { 'recovery group ' + ($groups -join ', ') } else { $groupFailure })))

    $networkFailure = $null
    foreach ($item in $candidate) {
        $reason = Test-NetworkIsolation -Item $item -NetworkId $Option.NetworkId
        if ($null -ne $reason) { $networkFailure = $reason; break }
    }
    $check.Add((New-Check 'network-isolation' $(if ($null -eq $networkFailure) { 'pass' } else { 'unavailable' }) $networkFailure))

    $entry = [System.Collections.Generic.List[object]]::new()
    $entry.Add('target-vnet')
    foreach ($region in @($candidate | ForEach-Object { $_.RecoveryRegion } | Where-Object { -not [string]::IsNullOrEmpty($_) } | Sort-Object -Unique)) { $entry.Add(@{ Id = 'region'; SourceRegion = $region }) }
    if (-not [string]::IsNullOrEmpty($Option.NetworkId)) { $entry.Add(@{ Id = 'role'; Scope = $Option.NetworkId; Action = $twinNetworkAction }) }
    foreach ($core in @((Test-RestorePreflight -Context $Context -Checks $entry.ToArray()).checks)) { $check.Add((New-Check ([string]$core.id) ([string]$core.state) $core.reason)) }
    & $answer $candidate $point
}

# ---- the run ----

function Build-Failure {
    param([Parameter(Mandatory)][string]$Reason, [Parameter(Mandatory)][string]$Detail)
    [pscustomobject][ordered]@{ reason = $Reason; detail = $Detail }
}

function Get-ItemLabel {
    # An item is named by its place among the items of the call and never by its name.
    param([Parameter(Mandatory)][int]$Index, [Parameter(Mandatory)][int]$Count)
    'item {0} of {1}' -f ($Index + 1), $Count
}

function Get-ShownState {
    # A job state as a failure may name it: a word of up to 40 letters and digits that starts with a letter, otherwise a question mark.
    param([AllowNull()][string]$State)
    if ([regex]::IsMatch([string]$State, '\A[A-Za-z][A-Za-z0-9]{0,39}\z', [System.Text.RegularExpressions.RegexOptions]::CultureInvariant)) { return $State }
    '?'
}

function Get-OwnRef {
    # The cleanup ref of this run for an item, recorded by this call or by an earlier one, or $null.
    param([Parameter(Mandatory)][string]$ItemId)
    foreach ($ref in @(Read-Member (Read-Member $Context 'Restore') 'CleanupRefs')) {
        if ([string]::Equals([string](Read-Member $ref 'kind'), $cleanupKind, $ordinal) -and [string]::Equals([string](Read-Member $ref 'resourceId'), $ItemId, $ignoreCase)) { return $ref }
    }
    $null
}

function Get-UnconfirmedDetail {
    param([Parameter(Mandatory)][string]$Label)
    ('The start request of {0} got no answer that settles whether it was accepted, so no job was adopted and nothing is cleaned automatically. If the item shows "Cleanup test failover pending", run "Cleanup test failover" on it (portal: the vault, Replicated items, the item, Cleanup test failover); until then the next run flags it as stale-test-failover.' -f $Label)
}

function Get-StartFailure {
    # The failure of a start call that ended in a typed error of the client, or $null for any other error (a bug, which goes on up).
    param([Parameter(Mandatory)][System.Management.Automation.ErrorRecord]$ErrorRecord, [Parameter(Mandatory)][string]$Label)
    $id = Get-ErrorId $ErrorRecord
    if ($id -ceq 'Asr.NoResponse' -or $id -ceq 'Asr.JobUnconfirmed') { return (Build-Failure 'start-unconfirmed' (Get-UnconfirmedDetail $Label)) }
    if ($id -clike 'Asr.*') { return (Build-Failure 'start-failed' ('The test failover of {0} was not started: {1}.' -f $Label, $id)) }
    $null
}

function Invoke-ItemStart {
    # The start of one item: the ref BEFORE the call, the lease with no name, the start (the job name that the item confirmed), the proof BEFORE the first poll, the
    # lease with the name. A lease of an earlier call of this run that names its job is rebuilt with no POST and one that names none is start-unconfirmed: no case sends a second POST.
    param(
        [Parameter(Mandatory)][pscustomobject]$Item,
        [Parameter(Mandatory)][object]$Picked,
        [Parameter(Mandatory)][string]$Label,
        [Parameter(Mandatory)][AllowEmptyCollection()][System.Collections.Generic.List[object]]$Own
    )

    $step = [pscustomobject]@{ Failure = $null; JobName = $null; Ref = $null; RequestedAt = $null; ExpiresUtc = $null }
    $lease = Get-OwnLease -ItemId $Item.Id
    $ref = Get-OwnRef -ItemId $Item.Id
    if ($null -eq $ref) { $ref = Add-RestoreCleanupRef -Context $Context -Kind $cleanupKind -ResourceId $Item.Id }
    $Own.Add($ref)
    $step.Ref = $ref
    if ($null -ne $lease) {
        $step.RequestedAt = $lease.StartRequestedUtc
        $step.ExpiresUtc = $lease.ExpiresUtc
        if ([string]::IsNullOrEmpty($lease.JobName)) { $step.Failure = Build-Failure 'start-unconfirmed' (Get-UnconfirmedDetail $Label); return $step }
        if (-not (Test-AsrPendingJob -Item $Item -JobId $lease.JobName).JobMatches) {
            $step.Failure = Build-Failure 'start-failed' ('The test failover that an earlier call of this run started for {0} is no longer pending, so no second one is started in this run.' -f $Label)
            return $step
        }
        $step.JobName = $lease.JobName
        if ([string]::IsNullOrEmpty([string](Read-Member $ref 'jobId'))) { $null = Set-RestoreCleanupProof -Context $Context -Kind $cleanupKind -ResourceId $Item.Id -Proof @{ jobId = $step.JobName } }
        return $step
    }

    $requestedAt = Get-AsrNow
    $expires = $requestedAt.AddMinutes($option.HoldMinutes)
    $step.RequestedAt = $requestedAt
    $step.ExpiresUtc = $expires
    $null = Write-AsrLease -Context $Context -ItemId $Item.Id -StartRequestedUtc $requestedAt -ExpiresUtc $expires
    $pointId = $(if ([string]::IsNullOrEmpty([string]$Picked.Point.Id)) { $null } else { [string]$Picked.Point.Id })
    $jobName = $null
    try { $jobName = Start-AsrTestFailover -Context $Context -ItemId $Item.Id -NetworkId $option.NetworkId -RecoveryPointId $pointId -Kind $Item.Kind }
    catch {
        $step.Failure = Get-StartFailure -ErrorRecord $_ -Label $Label
        if ($null -eq $step.Failure) { throw }
        return $step
    }
    if ([string]::IsNullOrEmpty([string]$jobName)) { $step.Failure = Build-Failure 'start-unconfirmed' (Get-UnconfirmedDetail $Label); return $step }
    $null = Set-RestoreCleanupProof -Context $Context -Kind $cleanupKind -ResourceId $Item.Id -Proof @{ jobId = [string]$jobName }
    $null = Write-AsrLease -Context $Context -ItemId $Item.Id -StartRequestedUtc $requestedAt -ExpiresUtc $expires -JobName ([string]$jobName)
    $step.JobName = [string]$jobName
    $step
}

function Wait-ItemJob {
    # The wait of one job up to the hand-over (the job succeeded, or waits suspended for the stop of the test failover), as {Failure, Job}. Every wait of a call shares one bound.
    param([Parameter(Mandatory)][pscustomobject]$Entry, [Parameter(Mandatory)][datetime]$Bound)

    $outcome = [pscustomobject]@{ Failure = $null; Job = $null }
    $arguments = @{ Context = $Context; JobId = $Entry.Step.JobName; VaultId = $option.VaultId; TimeoutMinutes = $option.TimeoutMinutes; PollSeconds = $option.PollSeconds; DeadlineUtc = $Bound }
    try { $job = Wait-AsrJob @arguments }
    catch {
        $id = Get-ErrorId $_
        if ($id -ceq 'Asr.JobTimeout') {
            $outcome.Failure = Build-Failure 'timeout' ('The test failover job of {0} did not reach the hand-over within {1} minutes or before the deadline of the run.' -f $Entry.Label, $option.TimeoutMinutes)
            return $outcome
        }
        if ($id -clike 'Asr.*') { $outcome.Failure = Build-Failure 'job-failed' ('The test failover job of {0} did not succeed: {1}.' -f $Entry.Label, $id); return $outcome }
        throw
    }
    $state = [string]$job.State
    $waitsForStop = [string]::Equals($state, 'Suspended', $ignoreCase) -and [string]::Equals([string]$job.StateDescription, $handOverDescription, $ignoreCase)
    if (-not ([string]::Equals($state, 'Succeeded', $ignoreCase) -or $waitsForStop)) {
        $outcome.Failure = Build-Failure 'job-failed' ('The test failover job of {0} stopped in the state {1}, not at the hand-over.' -f $Entry.Label, (Get-ShownState $state))
        return $outcome
    }
    $outcome.Job = $job
    $outcome
}

function Get-ResultPoint {
    # The recovery point of the result for one item: the point that the option picked or, for the option latest (which names none), the point that the job record names. The
    # consistency comes from the record of the list that has that id and is unknown when none has. $null when the id or the time is not known.
    param([Parameter(Mandatory)][object]$Picked, [Parameter(Mandatory)][pscustomobject]$Job)
    $id = [string]$Picked.Point.Id
    $time = $Picked.Point.TimeUtc
    if ($id.Length -eq 0) { $id = [string]$Job.RecoveryPointId; $time = $Job.RecoveryPointTimeUtc }
    if ($id.Length -eq 0) { return $null }
    $type = ''
    $record = @($Picked.List | Where-Object { [string]::Equals([string]$_.Id, $id, $ignoreCase) })
    if ($record.Count -gt 0) { $type = [string]$record[0].Type; if ($null -eq $time) { $time = $record[0].TimeUtc } }
    if ($null -eq $time) { return $null }
    $consistency = $(if ([string]::Equals($type, 'ApplicationConsistent', $ignoreCase)) { 'application' } elseif ([string]::Equals($type, 'CrashConsistent', $ignoreCase)) { 'crash' } else { 'unknown' })
    [pscustomobject][ordered]@{ id = $id; createdAt = (ConvertTo-IsoUtc $time); tier = 'replica'; consistency = $consistency; source = $recoveryPointSource }
}

function Build-AdvisoryFinding {
    # The label of the result (the restore-provider-result contract has no maturity or label member): the module is a preview and its path is mock-verified.
    [pscustomobject][ordered]@{
        id          = 'azure-local-unconfirmed'
        severity    = 'info'
        category    = 'advisory'
        title       = 'This result comes from an optional preview module: Site Recovery for Azure Local is unconfirmed in Forge'
        remediation = (Get-MaturityNote)
    }
}

function Build-MachineFinding {
    [pscustomobject][ordered]@{
        id          = 'machine-unnamed'
        severity    = 'medium'
        category    = 'configuration'
        title       = 'The job record and the item name no test machine, so no machine was handed over for this item'
        remediation = 'No machine ref was returned, so Stages 3 to 5 have nothing to inspect for this item; the cleanup ref of the item still removes the test failover. Check the item in the vault.'
    }
}

function Build-TagFinding {
    param([Parameter(Mandatory)][string]$MachineId)
    [pscustomobject][ordered]@{
        id          = 'tag-failed'
        severity    = 'medium'
        category    = 'configuration'
        title       = 'The test machine carries no run and expiry tag'
        resourceRef = $MachineId
        remediation = 'The drill-lifecycle group sweeper backstop finds resources by tag, so it does not cover this machine until the cleanup runs; the cleanup ref of the run still removes it at the end of the drill. Check that the cleanup finished, or run "Cleanup test failover" on the item in the vault, and tag the machine by hand if it must stay longer.'
    }
}

function Complete-ItemHandOver {
    # The machine of one item that handed over: a restored ref and the run and expiry tags. A tag failure is a medium finding and never fatal.
    param(
        [Parameter(Mandatory)][pscustomobject]$Entry,
        [Parameter(Mandatory)][AllowEmptyCollection()][System.Collections.Generic.List[object]]$Restored,
        [Parameter(Mandatory)][AllowEmptyCollection()][System.Collections.Generic.List[object]]$Finding
    )

    $name = [string]$Entry.Job.TestVmName
    if ($name.Length -eq 0) { $name = [string]$Entry.Item.TestMachineName }
    if (-not (Test-Segment $name)) { $Finding.Add((Build-MachineFinding)); return }
    $machine = '{0}/providers/Microsoft.Compute/virtualMachines/{1}' -f $Entry.Item.RecoveryResourceGroupId, $name
    $ref = [ordered]@{ kind = 'vm'; shape = 'vm-disk'; resourceId = $machine }
    if ($null -ne $Entry.Point) { $ref['restorePointId'] = $Entry.Point.id }
    $Restored.Add([pscustomobject]$ref)
    try { $null = Set-AsrRunTags -Context $Context -ResourceId $machine -RunId ([string]$Context.RunId) -ExpiresUtc $Entry.Step.ExpiresUtc }
    catch { $Finding.Add((Build-TagFinding -MachineId $machine)) }
}

# ---- the call ----

$resolution = Get-OptionProblem -Option $Options
if ($resolution.Problem.Count -gt 0) {
    if ($Preflight) { return [pscustomobject]@{ checks = @((New-Check 'options' 'unavailable' 'invalid-option')) } }
    throw [System.ArgumentException]::new(('The options of the provider are not valid: ' + ($resolution.Problem -join '; ') + '.'), 'Options')
}
$option = [pscustomobject]$resolution.Value

$plan = Get-Preflight -Option $option
if ($Preflight) { return [pscustomobject]@{ checks = @($plan.Check) } }

$failedCheck = @($plan.Check | Where-Object { $_.state -ceq 'unavailable' })
if ($failedCheck.Count -gt 0) {
    return [pscustomobject][ordered]@{
        provider       = [pscustomobject]@{ id = $providerId; version = $providerVersion; kind = $providerKind }
        recoveryPoint  = $null
        requestedAt    = $null
        jobStartedAt   = $null
        jobCompletedAt = $null
        dataReadyAt    = $null
        restoredRefs   = @()
        cleanupRefs    = @()
        preflight      = [pscustomobject]@{ checks = @($plan.Check) }
        cost           = [pscustomobject]@{}
    }
}
$items = @($plan.Candidate)
$own = [System.Collections.Generic.List[object]]::new()
$steps = [System.Collections.Generic.List[object]]::new()
$started = [System.Collections.Generic.List[object]]::new()
$restored = [System.Collections.Generic.List[object]]::new()
$finding = [System.Collections.Generic.List[object]]::new()
$failure = $null
$completed = $false
$cleanup = $null
$cleanupError = $null
try {
    for ($index = 0; $index -lt $items.Count; $index++) {
        $label = Get-ItemLabel -Index $index -Count $items.Count
        $step = Invoke-ItemStart -Item $items[$index] -Picked $plan.Point[$items[$index].Id] -Label $label -Own $own
        $steps.Add($step)
        if ($null -ne $step.Failure) { $failure = $step.Failure; break }
        $started.Add([pscustomobject]@{ Item = $items[$index]; Label = $label; Step = $step; Job = $null; ReadyAt = $null; Point = $null })
    }
    if ($null -eq $failure) {
        $bound = (Get-AsrNow).AddMinutes($option.TimeoutMinutes)
        $contextDeadline = Read-Member $Context 'DeadlineUtc'
        if ($contextDeadline -is [datetime] -and $contextDeadline.ToUniversalTime() -lt $bound) { $bound = $contextDeadline.ToUniversalTime() }
        foreach ($entry in $started) {
            $waited = Wait-ItemJob -Entry $entry -Bound $bound
            if ($null -ne $waited.Failure) { $failure = $waited.Failure; break }
            $entry.Job = $waited.Job
            $entry.ReadyAt = Get-AsrNow
        }
    }
    if ($null -eq $failure) {
        foreach ($entry in $started) {
            $entry.Point = Get-ResultPoint -Picked $plan.Point[$entry.Item.Id] -Job $entry.Job
            Complete-ItemHandOver -Entry $entry -Restored $restored -Finding $finding
        }
        $completed = $true
    }
}
finally {
    # The only removal path of the script: the shared executor, once, over every ref of the call, with the budget that the client computes. It never throws out of finally.
    if (-not $completed -and $own.Count -gt 0) {
        try { $cleanup = Invoke-RestoreCleanup -CleanupRefs $own.ToArray() -Context $Context -BudgetSeconds (Get-AsrCleanupBudgetSeconds -RefCount $own.Count) }
        catch { $cleanupError = $_.Exception.GetType().Name }
    }
}

$requestedTimes = @($steps | ForEach-Object { $_.RequestedAt } | Where-Object { $null -ne $_ } | Sort-Object)
$result = [ordered]@{
    provider       = [pscustomobject]@{ id = $providerId; version = $providerVersion; kind = $providerKind }
    recoveryPoint  = $null
    requestedAt    = $(if ($requestedTimes.Count -gt 0) { ConvertTo-IsoUtc $requestedTimes[0] } else { $null })
    jobStartedAt   = $null
    jobCompletedAt = $null
    dataReadyAt    = $null
    restoredRefs   = @()
    cleanupRefs    = $own.ToArray()
    preflight      = [pscustomobject]@{ checks = @($plan.Check) }
    cost           = [pscustomobject]@{}
}
if ($null -ne $failure) {
    $detail = $failure.detail
    foreach ($entry in @($(if ($null -ne $cleanup) { $cleanup.failed }))) {
        $at = 0
        for ($index = 0; $index -lt $items.Count; $index++) { if ([string]::Equals($items[$index].Id, [string]$entry.resourceId, $ignoreCase)) { $at = $index } }
        $detail += (' The cleanup could not remove {0} ({1}); it stays owned by the run for the next cleanup.' -f (Get-ItemLabel -Index $at -Count $items.Count), $entry.reason)
    }
    if ($null -ne $cleanupError) { $detail += (' The cleanup call itself failed ({0}).' -f $cleanupError) }
    $result['failure'] = Build-Failure $failure.reason $detail
}
else {
    $points = @($started | ForEach-Object { $_.Point } | Where-Object { $null -ne $_ } | Sort-Object -Property createdAt)
    $starts = @($started | ForEach-Object { $_.Job.StartUtc } | Where-Object { $null -ne $_ } | Sort-Object)
    $ends = @($started | ForEach-Object { $_.Job.EndUtc })
    $ready = @($started | ForEach-Object { $_.ReadyAt } | Sort-Object)
    $result['recoveryPoint'] = $(if ($points.Count -gt 0) { $points[0] } else { $null })
    $result['jobStartedAt'] = $(if ($starts.Count -gt 0) { ConvertTo-IsoUtc $starts[0] } else { $null })
    $result['jobCompletedAt'] = $(if (@($ends | Where-Object { $null -eq $_ }).Count -eq 0 -and $ends.Count -gt 0) { ConvertTo-IsoUtc @($ends | Sort-Object)[-1] } else { $null })
    $result['dataReadyAt'] = ConvertTo-IsoUtc $ready[-1]
    $result['restoredRefs'] = $restored.ToArray()
    $result['cost'] = [pscustomobject]@{ unit = 'vm-hour'; meteredUnits = [math]::Round(($items.Count * $option.HoldMinutes) / 60.0, 4) }
    $rpo = Get-AsrRpoMeasurement -Item $items
    if ($null -ne $rpo) { $result['measurements'] = @($rpo) }
    $finding.Insert(0, (Build-AdvisoryFinding))
    $result['findings'] = $finding.ToArray()
}
[pscustomobject]$result
