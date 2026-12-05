#Requires -Version 7.4

<#
.SYNOPSIS
    The optional restore provider migrate-test-migration: starts an Azure Migrate test migration of a migrated virtual machine into the twin's isolated network,
    polls the job to its end and returns a restore-provider-result result. It is a pre-migration rehearsal and not a disaster-recovery capability.

.DESCRIPTION
    The module is opt-in (enabled false in every CELL type, maturity preview, never required) and the one Azure Migrate test migration that the stage-module specification keeps in scope: the migration path
    for virtual machines of other clouds, run once before a migration and never as a recurring drill. It has no trend and no replication RPO: a migration item reports none.

    The script is called twice by Invoke-RestoreProvider: -Preflight first (it answers {checks[{id, state, reason}]} and writes nothing), then for the run. Every Site Recovery call goes through
    AsrReplication.psm1, the one client of the group; this script holds no Site Recovery path, no delete, no complete-migration or migrate call and no cleanup of its own.

    Order of the work of one call: the pre-flight checks, then for each item: Add-RestoreCleanupRef BEFORE the start, the start (it returns the job NAME that the item confirmed, never a
    header value), Set-RestoreCleanupProof (the job name) before the first poll, the poll, the tags of the machine. A test-migration item gets no lease: a context that already holds the ref
    of an item never starts a second test migration for it. A completed call keeps its refs: the end-of-drill cleanup of the driver removes the test migration. A call that did not complete cleans
    up in its own finally with ONE Invoke-RestoreCleanup over every ref of the call and the explicit budget of Get-AsrCleanupBudgetSeconds.

    Only the documented agentless shape is supported while the REST object of the migration path is unconfirmed (recorded manifest of the live reads: migrateTestMigrationObject): an item of the kind vmware-cbt. The sourceCloud
    on-premises reads the migration items of the vault; aws and gcp are agent-based sources and answer unavailable(migration-path-unconfirmed) with no call; azure answers unavailable(not-applicable).

    The pre-flight check id is the reason of unavailable(<id>): options, not-applicable, migration-path-unconfirmed, rbac, item-limit, migration-path, recovery-point, stale-test-migration, target-group,
    network-isolation, and the core ids target-vnet, region and role of Test-RestorePreflight. quota is not evaluated: neither the item nor the client names the size of the test machine.

    unverified: the summary of a migration item that the client returns holds neither the target resource group nor the target region of the item. The script reads them from the members
    TargetResourceGroupId and TargetRegion of the summary and fails closed (target-group, group-unreadable) while the client lacks them. The name of the test machine is the one that the job record names
    (TestVmName); a machine that no read can name is never guessed.
#>
param([Parameter(Mandatory)][pscustomobject]$Context, [hashtable]$Options = @{}, [switch]$Preflight)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$libDir = Join-Path $PSScriptRoot '..' '..' 'lib'
foreach ($module in @('ScanEngine.Common', 'ForgeRunTag', 'DrPipeline.Common', 'ScanQuery', 'RestoreProvider', 'RestorePreflight', 'AsrReplication')) {
    Import-Module -Name (Join-Path $libDir "$module.psm1") -ErrorAction Stop
}

$providerId = 'migrate-test-migration'
$providerVersion = '1.0.0'
$providerKind = 'native'
$cleanupKind = 'asr-test-migration'
$recoveryPointSource = 'azure-migrate'
$migrationKind = 'vmware-cbt'
$testOperation = 'TestMigrate'
$ordinal = [System.StringComparison]::Ordinal
$ignoreCase = [System.StringComparison]::OrdinalIgnoreCase

# What the recorded manifest of the live reads says (learn.migrateTestMigrationObject): a test holds this word equal to the manifest where the recording exists, so that a change of the manifest cannot pass unseen.
$manifestEvidence = @{ migrateTestMigrationObject = 'unconfirmed' }

$optionName = @('vaultId', 'itemNames', 'networkId', 'recoveryPointOption', 'recoveryPointAt', 'sourceCloud', 'timeoutMinutes', 'pollSeconds', 'holdMinutes', 'maxItems')
$pointOptionName = @('latest', 'latest-app-consistent', 'custom')
$sourceCloudName = @('azure', 'on-premises', 'aws', 'gcp')
$agentBasedCloud = @('aws', 'gcp')
$optionBound = @{ timeoutMinutes = @(1, 240, 60); pollSeconds = @(5, 300, 30); holdMinutes = @(1, 480, 120); maxItems = @(1, 6, 5) }
# unverified: the actions that the account needs on the twin network to create the test machine in it (the Learn page names the permission and no action).
$twinNetworkAction = @('Microsoft.Network/virtualNetworks/read', 'Microsoft.Network/virtualNetworks/subnets/join/action')

function Get-PathNote {
    # What the pre-flight says about this module: the migration path and not a disaster-recovery capability, a rehearsal and no drill, what the recorded manifest of the live reads says about the REST object and
    # that no live run is recorded.
    $object = $(if ([string]::Equals($manifestEvidence.migrateTestMigrationObject, 'unconfirmed', $ordinal)) { 'the REST object of the migration path is unconfirmed, so only the documented agentless VMwareCbt shape is supported' } else { 'the REST object of the migration path is ' + $manifestEvidence.migrateTestMigrationObject })
    'This is the Azure Migrate migration path, not a disaster-recovery capability: a one-off pre-migration rehearsal and never a recurring drill, with no trend. ' + $object + '; no live run is recorded.'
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

function Get-GroupOfId {
    # The resource group of any resource id (a machine that Azure Migrate discovered has a child resource id of eleven parts), or an empty text.
    param([AllowNull()][object]$Id)
    if ($Id -isnot [string]) { return '' }
    $match = [regex]::Match($Id, '\A/subscriptions/[^/]+/resourceGroups/(?<group>(?!\.{1,2}/)[A-Za-z0-9._-]{1,90})/', [System.Text.RegularExpressions.RegexOptions]::CultureInvariant -bor [System.Text.RegularExpressions.RegexOptions]::IgnoreCase)
    if ($match.Success) { return $match.Groups['group'].Value }
    ''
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
    $resolved = @{ VaultId = $null; ItemNames = $null; NetworkId = $null; PointOption = 'latest'; PointAt = $null; SourceCloud = 'on-premises' }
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
        if ($given -isnot [string] -or $pointOptionName -cnotcontains $given) { $problem.Add('recoveryPointOption must be latest, latest-app-consistent or custom') } else { $resolved.PointOption = $given }
    }
    if ($resolved.PointOption -ceq 'custom') {
        $at = $(if ($Option.ContainsKey('recoveryPointAt')) { ConvertTo-UtcInstant $Option['recoveryPointAt'] } else { $null })
        if ($null -eq $at) { $problem.Add('recoveryPointAt is required for custom and must be a time with a zone') } else { $resolved.PointAt = $at }
    }

    if ($Option.ContainsKey('sourceCloud')) {
        $cloud = $Option['sourceCloud']
        if ($cloud -isnot [string] -or $sourceCloudName -cnotcontains $cloud) { $problem.Add('sourceCloud must be on-premises, aws, gcp or azure') } else { $resolved.SourceCloud = $cloud }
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

function ConvertTo-PendingItem {
    # Test-AsrPendingJob reads a summary through TestFailoverState, which a migration summary does not have, and so would read every migration item as nothing pending: it is given the item in the
    # form of the service instead (allowedOperations and a current job whose id is the job name that the summary holds; a bare name is read as a name).
    param([Parameter(Mandatory)][pscustomobject]$Summary)
    [pscustomobject]@{
        properties = [pscustomobject]@{
            allowedOperations = @($Summary.AllowedOperations)
            testMigrateState  = [string]$Summary.TestMigrateState
            currentJob        = [pscustomobject]@{ jobName = [string]$Summary.CurrentScenarioName; jobId = [string]$Summary.CurrentJobName }
        }
    }
}

function Get-OwnRef {
    # The cleanup ref of this run for an item, recorded by this call or by an earlier one, or $null.
    param([Parameter(Mandatory)][string]$ItemId)
    foreach ($ref in @(Read-Member (Read-Member $Context 'Restore') 'CleanupRefs')) {
        if ([string]::Equals([string](Read-Member $ref 'kind'), $cleanupKind, $ordinal) -and [string]::Equals([string](Read-Member $ref 'resourceId'), $ItemId, $ignoreCase)) { return $ref }
    }
    $null
}

function Test-StaleTestMigration {
    # A pending test migration that this run did not start: no ref of this run names its job. An unnamed ref is a start that was never confirmed: the body of the run answers it
    # (start-unconfirmed) and never adopts what is pending.
    param([Parameter(Mandatory)][pscustomobject]$Item)
    if (-not (Test-TestMigrationPending -Item $Item)) { return $false }
    $pending = Test-AsrPendingJob -Item (ConvertTo-PendingItem -Summary $Item) -JobId '' -Kind migration
    $own = Get-OwnRef -ItemId $Item.Id
    if ($null -eq $own) { return $true }
    $recorded = [string](Read-Member $own 'jobId')
    if ([string]::IsNullOrEmpty($recorded)) { return $false }
    -not [string]::Equals($recorded, $pending.CurrentJobName, $ignoreCase)
}

function Test-TestMigrationPending {
    # Whether the item lists the cleanup of a test migration and names a job: a pending test migration lists nothing else but its cleanup, so such an item is the business of
    # stale-test-migration and is not also refused by migration-path.
    param([Parameter(Mandatory)][pscustomobject]$Item)
    [bool](Test-AsrPendingJob -Item (ConvertTo-PendingItem -Summary $Item) -JobId '' -Kind migration).Pending
}

function Select-MigrationPoint {
    # The point that the option names for one item, as {Ok, Reason, Point, List}; a read that fails is not a point. unverified: the order in which the service lists the points, so the list is
    # put in order by time, newest first, before the option picks from it (latest is the first, latest-app-consistent the first of the type ApplicationConsistent, custom the newest at or before the time).
    param([Parameter(Mandatory)][pscustomobject]$Item, [Parameter(Mandatory)][pscustomobject]$Option)
    try {
        $points = @(Get-AsrMigrationRecoveryPoint -Context $Context -ItemId $Item.Id)
        $ordered = @($points | Sort-Object -Property @{ Expression = { if ($null -eq $_.TimeUtc) { [datetime]::MinValue } else { $_.TimeUtc } }; Descending = $true })
        $arguments = @{ RecoveryPoint = $ordered; Option = $(if ($Option.PointOption -ceq 'latest') { 'latest-processed' } else { $Option.PointOption }) }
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
    # The target group of a migration item, where the platform creates the test machine: it lies in the subscription of the item, no protected group is it (the one definition:
    # Get-RestoreProtectedGroup, the group of the discovered source machine added), it exists and its location is the target region of the item. The summary of the client does not hold the
    # group and the region yet: while it lacks them the check fails closed. Returns {Ok, Reason, Group}.
    param([Parameter(Mandatory)][pscustomobject]$Item)

    $parsed = ConvertFrom-ArmId (Read-Member $Item 'TargetResourceGroupId')
    if ($null -eq $parsed -or $parsed.Provider.Length -gt 0) { return [pscustomobject]@{ Ok = $false; Reason = 'group-unreadable: the migration item names no target group'; Group = '' } }
    $group = $parsed.Group
    $itemParts = ([string]$Item.Id).Split('/')
    $itemSubscription = $(if ($itemParts.Count -gt 2) { $itemParts[2] } else { '' })
    $fail = { param($Rule) [pscustomobject]@{ Ok = $false; Reason = ('{0}: target group {1}' -f $Rule, $group); Group = $group } }
    if (-not [string]::Equals($parsed.Subscription, $itemSubscription, $ignoreCase)) { return (& $fail 'other-subscription') }
    $sourceCell = Read-Member $Context 'SourceCellRg'
    if ($sourceCell -isnot [string] -or [string]::IsNullOrWhiteSpace($sourceCell)) { return (& $fail 'source-group-unknown') }
    $sourceGroup = Get-GroupOfId ([string]$Item.VmwareMachineId)
    # The function returns one array object: a cast keeps it flat, where @() would wrap it once more.
    [string[]]$protected = Get-RestoreProtectedGroup -Context $Context -ProtectedResourceGroup @($(if ($sourceGroup.Length -gt 0) { $sourceGroup }))
    for ($index = 0; $index -lt $protected.Count; $index++) {
        try { Assert-NotSourceCellRg -TwinRg $group -SourceCellRg $protected[$index] }
        catch { return (& $fail $(if ($index -eq 0) { 'source-group' } else { 'protected-group' })) }
    }
    $query = "resourcecontainers | where type =~ 'microsoft.resources/subscriptions/resourcegroups' | where name =~ '$group' | project name, location"
    try { $rows = @((Invoke-ScanAzGraph -Context $Context -Query $query -SubscriptionId $parsed.Subscription).Rows) }
    catch [ScanAzRestFailed], [ScanAzRestRefused], [ScanDeadlineExceeded] { return (& $fail 'group-read-failed') }
    if ($rows.Count -eq 0) { return (& $fail 'group-not-found') }
    $targetRegion = ConvertTo-RegionKey (Read-Member $Item 'TargetRegion')
    if ($targetRegion.Length -eq 0) { return (& $fail 'region-unreadable') }
    if ((ConvertTo-RegionKey (Read-Member $rows[0] 'location')) -cne $targetRegion) { return (& $fail 'other-region') }
    [pscustomobject]@{ Ok = $true; Reason = ('target group {0}' -f $group); Group = $group }
}

function Test-NetworkIsolation {
    # The network of the test machine: a network of the twin group, in the target region of the item. unverified: the production target network of the item is not readable, so no rule
    # compares the network with it. The region of the twin network is the region of the twin when the network is the one of the twin, and one Resource Graph read of its location otherwise.
    # Returns the reason, or $null.
    param([Parameter(Mandatory)][pscustomobject]$Item, [AllowNull()][string]$NetworkId)

    $network = ConvertFrom-ArmId $NetworkId
    if (-not (Test-ResourceKind -Parsed $network -Provider 'Microsoft.Network' -Type 'virtualNetworks')) { return 'network-unknown' }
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
    $targetRegion = ConvertTo-RegionKey (Read-Member $Item 'TargetRegion')
    if ($key.Length -eq 0 -or $targetRegion.Length -eq 0 -or $key -cne $targetRegion) { return 'region-mismatch' }
    $null
}

function Get-Preflight {
    # Every check of the pre-flight in the order of the descriptor, and what the run needs: the items in scope and the point that the option picks for each. It reads and writes nothing else.
    # A check that cannot be made because an earlier one failed for good is left out.
    param([Parameter(Mandatory)][pscustomobject]$Option)

    $check = [System.Collections.Generic.List[object]]::new()
    $answer = { param($Candidate, $Point) [pscustomobject]@{ Check = [object[]]$check.ToArray(); Candidate = @($Candidate); Point = $Point } }
    $note = Get-PathNote
    if ($Option.SourceCloud -ceq 'azure') { $check.Add((New-Check 'not-applicable' 'unavailable' 'source-cloud-azure: the Azure-to-Azure rehearsal is the job of asr-test-failover')); return (& $answer @() @{}) }
    if ($agentBasedCloud -ccontains $Option.SourceCloud) { $check.Add((New-Check 'migration-path-unconfirmed' 'unavailable' ('agent-based-path: ' + $note))); return (& $answer @() @{}) }

    try { $all = @(Get-AsrMigrationItem -Context $Context -VaultId $Option.VaultId) }
    catch {
        $id = Get-ErrorId $_
        if ($id -ceq 'Asr.Forbidden') { $check.Add((New-Check 'rbac' 'unavailable' 'vault-read-refused')); return (& $answer @() @{}) }
        if ($id -clike 'Asr.*') { $check.Add((New-Check 'migration-path' 'unavailable' ('vault-read-failed: ' + $note))); return (& $answer @() @{}) }
        throw
    }
    $scope = $all
    if ($null -ne $Option.ItemNames) {
        $scope = @($all | Where-Object { $name = $_.Name; @($Option.ItemNames | Where-Object { [string]::Equals($_, $name, $ignoreCase) }).Count -gt 0 })
        $missing = @($Option.ItemNames | Where-Object { $name = $_; @($scope | Where-Object { [string]::Equals($_.Name, $name, $ignoreCase) }).Count -eq 0 })
        if ($missing.Count -gt 0) { $check.Add((New-Check 'migration-path' 'unavailable' ('item-not-found: ' + $note))); return (& $answer @() @{}) }
    }
    $candidate = @($scope | Where-Object { $_.Kind -ceq $migrationKind })
    $others = @($scope | Where-Object { $_.Kind -cne $migrationKind })
    if ($null -ne $Option.ItemNames) {
        if ($others.Count -gt 0) { $check.Add((New-Check 'migration-path-unconfirmed' 'unavailable' ('item-not-vmware-cbt: ' + $note))); return (& $answer @() @{}) }
    }
    elseif ($candidate.Count -eq 0) {
        if ($others.Count -gt 0) { $check.Add((New-Check 'migration-path-unconfirmed' 'unavailable' ('item-not-vmware-cbt: ' + $note))) } else { $check.Add((New-Check 'migration-path' 'unavailable' ('no-matching-item: ' + $note))) }
        return (& $answer @() @{})
    }
    if ($candidate.Count -gt $Option.MaxItems) { $check.Add((New-Check 'item-limit' 'unavailable' 'more-items-than-maxItems')); return (& $answer @() @{}) }

    $notAllowed = @($candidate | Where-Object { -not (Test-TestMigrationPending -Item $_) -and @(@($_.AllowedOperations) | Where-Object { [string]::Equals($_, $testOperation, $ignoreCase) }).Count -eq 0 })
    $check.Add((New-Check 'migration-path' $(if ($notAllowed.Count -eq 0) { 'pass' } else { 'unavailable' }) $(if ($notAllowed.Count -eq 0) { $note } else { 'test-migrate-not-allowed: ' + $note })))

    $point = @{}
    $pointReason = $null
    foreach ($item in $candidate) {
        $picked = Select-MigrationPoint -Item $item -Option $Option
        if ($picked.Ok) { $point[$item.Id] = $picked } elseif ($null -eq $pointReason) { $pointReason = $picked.Reason }
    }
    $check.Add((New-Check 'recovery-point' $(if ($null -eq $pointReason) { 'pass' } else { 'unavailable' }) $pointReason))

    $stale = @($candidate | Where-Object { Test-StaleTestMigration -Item $_ })
    $check.Add((New-Check 'stale-test-migration' $(if ($stale.Count -eq 0) { 'pass' } else { 'unavailable' }) $(if ($stale.Count -eq 0) { $null } else { 'a-test-migration-that-this-run-did-not-start-is-pending' })))

    $groupFailure = $null
    $groups = [System.Collections.Generic.List[string]]::new()
    $seenGroup = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    foreach ($item in $candidate) {
        $key = [string](Read-Member $item 'TargetResourceGroupId') + '|' + [string]$item.VmwareMachineId
        if (-not $seenGroup.Add($key)) { continue }
        $result = Test-TargetGroup -Item $item
        if (-not $result.Ok -and $null -eq $groupFailure) { $groupFailure = $result.Reason }
        if ($result.Ok -and -not $groups.Contains($result.Group)) { $groups.Add($result.Group) }
    }
    $check.Add((New-Check 'target-group' $(if ($null -eq $groupFailure) { 'pass' } else { 'unavailable' }) $(if ($null -eq $groupFailure) { 'target group ' + ($groups -join ', ') } else { $groupFailure })))

    $networkFailure = $null
    foreach ($item in $candidate) {
        $reason = Test-NetworkIsolation -Item $item -NetworkId $Option.NetworkId
        if ($null -ne $reason) { $networkFailure = $reason; break }
    }
    $check.Add((New-Check 'network-isolation' $(if ($null -eq $networkFailure) { 'pass' } else { 'unavailable' }) $networkFailure))

    $entry = [System.Collections.Generic.List[object]]::new()
    $entry.Add('target-vnet')
    foreach ($region in @($candidate | ForEach-Object { [string](Read-Member $_ 'TargetRegion') } | Where-Object { -not [string]::IsNullOrEmpty($_) } | Sort-Object -Unique)) { $entry.Add(@{ Id = 'region'; SourceRegion = $region }) }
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

function Get-UnconfirmedDetail {
    param([Parameter(Mandatory)][string]$Label)
    ('The start request of {0} got no answer that settles whether it was accepted, so no job was adopted and nothing is cleaned automatically. If the migration item shows a pending test migration, run "Clean up test migration" on it (portal: Azure Migrate, the migrated machine, Clean up test migration); until then the next run flags it as stale-test-migration.' -f $Label)
}

function Get-StartFailure {
    # The failure of a start call that ended in a typed error of the client, or $null for any other error (a bug, which goes on up).
    param([Parameter(Mandatory)][System.Management.Automation.ErrorRecord]$ErrorRecord, [Parameter(Mandatory)][string]$Label)
    $id = Get-ErrorId $ErrorRecord
    if ($id -ceq 'Asr.NoResponse' -or $id -ceq 'Asr.JobUnconfirmed') { return (Build-Failure 'start-unconfirmed' (Get-UnconfirmedDetail $Label)) }
    if ($id -clike 'Asr.*') { return (Build-Failure 'start-failed' ('The test migration of {0} was not started: {1}.' -f $Label, $id)) }
    $null
}

function Invoke-ItemStart {
    # The start of one item: the ref BEFORE the call, the start (the job name that the item confirmed), the proof BEFORE the first poll. A test-migration item gets no lease, so a
    # context that already holds the ref of the item is the earlier call of this run: a ref that names its job and a job that is still pending rebuild the step with no POST, a ref that names none
    # is start-unconfirmed, and no case sends a second POST.
    param(
        [Parameter(Mandatory)][pscustomobject]$Item,
        [Parameter(Mandatory)][object]$Picked,
        [Parameter(Mandatory)][string]$Label,
        [Parameter(Mandatory)][AllowEmptyCollection()][System.Collections.Generic.List[object]]$Own
    )

    $step = [pscustomobject]@{ Failure = $null; JobName = $null; Ref = $null; RequestedAt = $null; ExpiresUtc = $null }
    $ref = Get-OwnRef -ItemId $Item.Id
    $earlier = $null -ne $ref
    if (-not $earlier) { $ref = Add-RestoreCleanupRef -Context $Context -Kind $cleanupKind -ResourceId $Item.Id }
    $Own.Add($ref)
    $step.Ref = $ref
    $requestedAt = Get-AsrNow
    $expires = $requestedAt.AddMinutes($option.HoldMinutes)
    $step.RequestedAt = $requestedAt
    $step.ExpiresUtc = $expires
    if ($earlier) {
        $recorded = [string](Read-Member $ref 'jobId')
        if ([string]::IsNullOrEmpty($recorded)) { $step.Failure = Build-Failure 'start-unconfirmed' (Get-UnconfirmedDetail $Label); return $step }
        if (-not (Test-AsrPendingJob -Item (ConvertTo-PendingItem -Summary $Item) -JobId $recorded -Kind migration).JobMatches) {
            $step.Failure = Build-Failure 'start-failed' ('The test migration that an earlier call of this run started for {0} is no longer pending, so no second one is started in this run.' -f $Label)
            return $step
        }
        $step.JobName = $recorded
        return $step
    }

    $pointId = [string]$Picked.Point.Id
    $jobName = $null
    try { $jobName = Start-AsrTestMigrate -Context $Context -ItemId $Item.Id -NetworkId $option.NetworkId -RecoveryPointId $pointId -Kind $Item.Kind }
    catch {
        $step.Failure = Get-StartFailure -ErrorRecord $_ -Label $Label
        if ($null -eq $step.Failure) { throw }
        return $step
    }
    if ([string]::IsNullOrEmpty([string]$jobName)) { $step.Failure = Build-Failure 'start-unconfirmed' (Get-UnconfirmedDetail $Label); return $step }
    $null = Set-RestoreCleanupProof -Context $Context -Kind $cleanupKind -ResourceId $Item.Id -Proof @{ jobId = [string]$jobName }
    $step.JobName = [string]$jobName
    $step
}

function Wait-ItemJob {
    # The wait of one job up to its end (the job succeeded), as {Failure, Job}. Every wait of a call shares one bound. unverified: a test migration job that waits suspended is not a
    # hand-over (that is the test failover of a replicated item), so any state but Succeeded is a failure that names the state.
    param([Parameter(Mandatory)][pscustomobject]$Entry, [Parameter(Mandatory)][datetime]$Bound)

    $outcome = [pscustomobject]@{ Failure = $null; Job = $null }
    $arguments = @{ Context = $Context; JobId = $Entry.Step.JobName; VaultId = $option.VaultId; TimeoutMinutes = $option.TimeoutMinutes; PollSeconds = $option.PollSeconds; DeadlineUtc = $Bound }
    try { $job = Wait-AsrJob @arguments }
    catch {
        $id = Get-ErrorId $_
        if ($id -ceq 'Asr.JobTimeout') {
            $outcome.Failure = Build-Failure 'timeout' ('The test migration job of {0} did not end within {1} minutes or before the deadline of the run.' -f $Entry.Label, $option.TimeoutMinutes)
            return $outcome
        }
        if ($id -clike 'Asr.*') { $outcome.Failure = Build-Failure 'job-failed' ('The test migration job of {0} did not succeed: {1}.' -f $Entry.Label, $id); return $outcome }
        throw
    }
    $state = [string]$job.State
    if (-not [string]::Equals($state, 'Succeeded', $ignoreCase)) {
        $outcome.Failure = Build-Failure 'job-failed' ('The test migration job of {0} stopped in the state {1}, not in Succeeded.' -f $Entry.Label, (Get-ShownState $state))
        return $outcome
    }
    $outcome.Job = $job
    $outcome
}

function Get-ResultPoint {
    # The recovery point of the result for one item: the point that the option picked. The consistency comes from the type of that point and is unknown for any other word. $null when the time is
    # not known.
    param([Parameter(Mandatory)][object]$Picked)
    $id = [string]$Picked.Point.Id
    $time = $Picked.Point.TimeUtc
    if ($id.Length -eq 0 -or $null -eq $time) { return $null }
    $type = [string]$Picked.Point.Type
    $consistency = $(if ([string]::Equals($type, 'ApplicationConsistent', $ignoreCase)) { 'application' } elseif ([string]::Equals($type, 'CrashConsistent', $ignoreCase)) { 'crash' } else { 'unknown' })
    [pscustomobject][ordered]@{ id = $id; createdAt = (ConvertTo-IsoUtc $time); tier = 'replica'; consistency = $consistency; source = $recoveryPointSource }
}

function Build-RehearsalFinding {
    # The label of the result (the restore-provider-result contract has no label member): this is a pre-migration rehearsal.
    [pscustomobject][ordered]@{
        id          = 'pre-migration-rehearsal'
        severity    = 'info'
        category    = 'advisory'
        title       = 'This result is a pre-migration rehearsal (an Azure Migrate test migration): never a recurring drill, with no trend, and not a disaster-recovery capability'
        remediation = (Get-PathNote)
    }
}

function Build-MachineFinding {
    [pscustomobject][ordered]@{
        id          = 'machine-unnamed'
        severity    = 'medium'
        category    = 'configuration'
        title       = 'The job record names no test machine, or the migration item names no target group, so no machine was handed over for this item'
        remediation = 'No machine ref was returned, so Stages 3 to 5 have nothing to inspect for this item; the cleanup ref of the item still removes the test migration. Check the migrated machine in Azure Migrate.'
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
        remediation = 'The drill-lifecycle group sweeper backstop finds resources by tag, so it does not cover this machine until the cleanup runs; the cleanup ref of the run still removes it at the end of the drill. Check that the cleanup finished, or run "Clean up test migration" on the machine in Azure Migrate, and tag the machine by hand if it must stay longer.'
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
    $group = ConvertFrom-ArmId (Read-Member $Entry.Item 'TargetResourceGroupId')
    if (-not (Test-Segment $name) -or $null -eq $group -or $group.Provider.Length -gt 0) { $Finding.Add((Build-MachineFinding)); return }
    $machine = '/subscriptions/{0}/resourceGroups/{1}/providers/Microsoft.Compute/virtualMachines/{2}' -f $group.Subscription, $group.Group, $name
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
            $entry.Point = Get-ResultPoint -Picked $plan.Point[$entry.Item.Id]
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
    $finding.Insert(0, (Build-RehearsalFinding))
    $result['findings'] = $finding.ToArray()
}
[pscustomobject]$result
