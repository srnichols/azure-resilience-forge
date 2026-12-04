#Requires -Version 7.4

<#
.SYNOPSIS
    The pure core of the recoverability inventory: which protected items exist, which of them were drilled, and when.

.DESCRIPTION
    Everything here works on data that the caller has already read. Nothing in this module calls Azure, az, a REST cmdlet or an output
    cmdlet, and the only file it reads is the drill-history file that the caller names. The stage-module script
    (stage-modules/protect/recoverability-inventory.ps1) does the reading and builds the stage-module result from what this module returns.

        ConvertTo-InventoryItem -Row <object>
            A Resource Graph row of recoveryservicesresources as an item, or nothing when the row is no item. Only a Recovery Services
            protected item and a Backup vault instance are items (the type is compared whole): a unified item, the item of a deleted vault and
            every other type are not. protected is true only for the exact text ProtectionConfigured.

        ConvertTo-DrillHistoryRecord -Row <object>
            A workspace row of BCDRValidationResult_CL as a drill-history record, or nothing when it cannot be one. The record carries no
            restored member: the table has no protected-item, recovery-point or source-resource column.

        Read-DrillHistoryFile -Path <string> [-MaxRecords <int>] [-MaxBytes <int>]
            The records of Options.drillHistoryPath and a fixed failure code (not-found, too-large, not-json, not-array, too-many-records,
            invalid-record, unreadable) that never holds the path or a record. Every record is validated against drill-history.schema.json
            and its date is read as a real UTC instant; one bad record refuses the file.

        Join-DrillHistory -Item <object[]> -History <object[]> [-Unreadable <int>] [-AllowNameMatch]
            Per item the last drill (latest completedAt; at a tie the more severe outcome) and the counts of records. An entry is matched on
            the highest-priority key that it carries and on no other: protectedItemId, else a recoveryPointId under the item id (a segment
            boundary), else sourceResourceId (narrowed by the entry's vaultId; the name only with -AllowNameMatch). A key that matches no item
            matches nothing: an unmatched drill is never turned into an assurance.

        Get-FailingBackupItem -Item <object[]> -Job <object[]>
            The ids of the items that have a failed Backup job (Recovery Services backupjobs rows of the Resource Graph window). A job is a failed Backup job only in the
            documented spellings, status Failed and operation Backup, compared exactly.

        Measure-UnknownBackupJob -Job <object[]>
            The number of job rows that the Resource Graph query selected (it matches the status and the operation without regard to case) in a spelling that is not the
            documented one: an unknown word, which the script turns into partial(engine-error). Such a row is never read as a failed backup and never ignored.

        Get-FirstInventoryReason -Reason <string[]>
            The first reason of the order of the group (timeout, rbac, engine-error, customer-config, vault-limit, then drill-history-unattributed), compared exactly.

        Get-InventoryInterval [-Schedule <string>] [-MaxDrillAgeDays <object>]
            The target interval in days: the manifest schedule (weekly 7, monthly 31, quarterly 92) when it is one of them, else the option
            (1 to 3650), else 92.

        Get-RecoverabilityInventory -Item <object[]> -History <object[]> -Setting <hashtable>
            The counts, the coverage and the per-item issues (unprotected, backup-failing, never-drilled, overdue, last-drill-failed).

        Limit-InventoryFinding -Finding <object[]> -Maximum <1 to 1000>
            The first Maximum findings in a fixed order (severity, then id, then resourceRef, ordinal) and the number that did not fit.

    The words of the service are compared ordinally and exactly: the protection state ProtectionConfigured, the job words Failed and Backup, the
    outcomes pass, partial, fail and error, and the reasons. A flag is read as a boolean (-is [bool]), never with -eq $true. Resource ids and resource types are identifiers
    that Azure Resource Manager compares without regard to case, so they are compared with OrdinalIgnoreCase; the schedule of the manifest is the customer's own word and is too.
    The module is ASCII and holds no GUID literal.
#>

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$script:RsvItemType = 'microsoft.recoveryservices/vaults/backupfabrics/protectioncontainers/protecteditems'
$script:BackupInstanceType = 'microsoft.dataprotection/backupvaults/backupinstances'
$script:BackupJobType = 'microsoft.recoveryservices/vaults/backupjobs'
$script:RsvKind = 'recovery-services'
$script:BackupVaultKind = 'backup-vault'
$script:FabricMarker = '/backupFabrics/'
$script:InstanceMarker = '/backupInstances/'
$script:JobMarker = '/backupJobs/'
$script:ProtectedState = 'ProtectionConfigured'
$script:FailedJobStatus = 'Failed'
$script:BackupOperation = 'Backup'
# Least to most severe: the position is the rank that breaks a tie between two records of one instant.
$script:OutcomeOrder = [string[]]@('pass', 'partial', 'fail', 'error')
$script:FailingOutcome = [string[]]@('fail', 'error')
$script:SeverityOrder = [string[]]@('critical', 'high', 'medium', 'low', 'info')
$script:ReasonOrder = [string[]]@('timeout', 'rbac', 'engine-error', 'customer-config', 'vault-limit', 'drill-history-unattributed')
$script:HistoryReadReason = [string[]]@('timeout', 'rbac', 'customer-config')
$script:ItemReadReason = [string[]]@('timeout', 'rbac', 'engine-error', 'customer-config', 'vault-limit')
$script:DefaultIntervalDays = 92
$script:MinIntervalDays = 1
$script:MaxIntervalDays = 3650
$script:ScheduleDays = [System.Collections.Generic.Dictionary[string, int]]::new([System.StringComparer]::OrdinalIgnoreCase)
$script:ScheduleDays['weekly'] = 7
$script:ScheduleDays['monthly'] = 31
$script:ScheduleDays['quarterly'] = 92
$script:InstantFormat = [string[]](@("yyyy-MM-dd'T'HH:mm:ssK") + @(1..7 | ForEach-Object { "yyyy-MM-dd'T'HH:mm:ss." + ('f' * $_) + 'K' }))
$script:ScheduleTokenPattern = '\A[a-z][a-z0-9-]{0,31}\z'
$script:SchemaPath = Join-Path $PSScriptRoot '..' 'schema' 'drill-history.schema.json'
$script:HistorySchemaText = $null
$script:DefaultMaxRecords = 5000
$script:DefaultMaxBytes = 8388608

function Get-InventoryMember {
    [CmdletBinding()]
    param(
        [AllowNull()][object]$InputObject,
        [Parameter(Mandatory)][string]$Name
    )

    if ($null -eq $InputObject) { return $null }
    if ($InputObject -is [System.Collections.IDictionary]) {
        if ($InputObject.Contains($Name)) { return $InputObject[$Name] }
        return $null
    }
    $property = $InputObject.PSObject.Properties[$Name]
    if ($null -eq $property) { return $null }
    $property.Value
}

function Get-TextMember {
    [CmdletBinding()]
    param(
        [AllowNull()][object]$InputObject,
        [Parameter(Mandatory)][string]$Name,
        [switch]$NonBlank
    )

    $value = Get-InventoryMember -InputObject $InputObject -Name $Name
    if ($value -isnot [string]) { return $null }
    if ($NonBlank -and [string]::IsNullOrWhiteSpace($value)) { return $null }
    $value
}

function ConvertTo-InventoryInstant {
    [CmdletBinding()]
    param([AllowNull()][object]$Value)

    if ($Value -is [datetime]) {
        # ConvertFrom-Json hands a Z text over as a local datetime; a datetime of unspecified kind is a Log Analytics time, which is UTC.
        if ($Value.Kind -eq [System.DateTimeKind]::Utc) { return $Value }
        if ($Value.Kind -eq [System.DateTimeKind]::Local) { return $Value.ToUniversalTime() }
        return [datetime]::SpecifyKind($Value, [System.DateTimeKind]::Utc)
    }
    if ($Value -is [datetimeoffset]) { return $Value.UtcDateTime }
    if ($Value -isnot [string]) { return $null }
    $parsed = [datetimeoffset]::MinValue
    $styles = [System.Globalization.DateTimeStyles]::AssumeUniversal
    if ([datetimeoffset]::TryParseExact($Value, $script:InstantFormat, [System.Globalization.CultureInfo]::InvariantCulture, $styles, [ref]$parsed)) { return $parsed.UtcDateTime }
    $null
}

function Format-InventoryInstant {
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][datetime]$Instant)

    $Instant.ToString("yyyy-MM-dd'T'HH:mm:ss'Z'", [System.Globalization.CultureInfo]::InvariantCulture)
}

function Test-DrillHistorySchema {
    [CmdletBinding()]
    [OutputType([bool])]
    param([Parameter(Mandatory)][string]$Json)

    if ($null -eq $script:HistorySchemaText) {
        $text = [System.IO.File]::ReadAllText($script:SchemaPath)
        # Test-Json answers True when it cannot parse the schema and the error is silenced: the empty object must be refused before the schema is trusted.
        if (Test-Json -Json '{}' -Schema $text -ErrorAction SilentlyContinue) { throw [System.InvalidOperationException]::new('The drill-history schema could not be loaded.') }
        $script:HistorySchemaText = $text
    }
    [bool](Test-Json -Json $Json -Schema $script:HistorySchemaText -ErrorAction SilentlyContinue)
}

function ConvertTo-InventoryItem {
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([Parameter(Mandatory)][AllowNull()][object]$Row)

    # Nothing is returned for a row that is no item (not a null): a pipeline over the rows then collects only the items.
    if ($null -eq $Row) { return }
    $type = Get-TextMember -InputObject $Row -Name 'type'
    $id = Get-TextMember -InputObject $Row -Name 'id' -NonBlank
    if ($null -eq $type -or $null -eq $id) { return }
    $properties = Get-InventoryMember -InputObject $Row -Name 'properties'

    if ([string]::Equals($type, $script:RsvItemType, [System.StringComparison]::OrdinalIgnoreCase)) {
        $kind = $script:RsvKind
        $marker = $script:FabricMarker
        $source = Get-TextMember -InputObject $properties -Name 'sourceResourceId' -NonBlank
    }
    elseif ([string]::Equals($type, $script:BackupInstanceType, [System.StringComparison]::OrdinalIgnoreCase)) {
        $kind = $script:BackupVaultKind
        $marker = $script:InstanceMarker
        $source = Get-TextMember -InputObject (Get-InventoryMember -InputObject $properties -Name 'dataSourceInfo') -Name 'resourceID' -NonBlank
    }
    else { return }

    $state = Get-TextMember -InputObject $properties -Name 'currentProtectionState'
    $markerAt = $id.IndexOf($marker, [System.StringComparison]::OrdinalIgnoreCase)
    [pscustomobject]@{
        id               = $id
        kind             = $kind
        state            = $state
        protected        = [string]::Equals($state, $script:ProtectedState, [System.StringComparison]::Ordinal)
        sourceResourceId = $source
        friendlyName     = Get-TextMember -InputObject $properties -Name 'friendlyName' -NonBlank
        vaultId          = $(if ($markerAt -gt 0) { $id.Substring(0, $markerAt) } else { $null })
    }
}

function ConvertTo-DrillHistoryRecord {
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([Parameter(Mandatory)][AllowNull()][object]$Row)

    # Nothing is returned for a row that cannot be a record (not a null): a pipeline over the rows then collects only the records.
    if ($null -eq $Row) { return }
    $instant = ConvertTo-InventoryInstant -Value (Get-InventoryMember -InputObject $Row -Name 'TimeGenerated')
    if ($null -eq $instant) { return }
    $record = [ordered]@{
        runId       = Get-TextMember -InputObject $Row -Name 'ValidationId'
        completedAt = $instant.ToString('o', [System.Globalization.CultureInfo]::InvariantCulture)
        outcome     = Get-TextMember -InputObject $Row -Name 'OverallResult'
        cellId      = Get-TextMember -InputObject $Row -Name 'CellId'
    }
    # The schedule only describes the drill: a value that is not a token is left out and the row is kept.
    $schedule = Get-TextMember -InputObject $Row -Name 'ValidationSchedule'
    if ($null -ne $schedule -and $schedule -cmatch $script:ScheduleTokenPattern) { $record['scheduleTarget'] = $schedule }
    $converted = [pscustomobject]$record
    if (-not (Test-DrillHistorySchema -Json ($converted | ConvertTo-Json -Compress))) { return }
    $converted
}

function Read-DrillHistoryFile {
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][ValidateNotNullOrEmpty()][string]$Path,
        [ValidateRange(1, 100000)][int]$MaxRecords = $script:DefaultMaxRecords,
        [ValidateRange(1, 104857600)][int]$MaxBytes = $script:DefaultMaxBytes
    )

    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { return [pscustomobject]@{ records = [object[]]@(); error = 'not-found' } }
    try {
        $fullPath = (Resolve-Path -LiteralPath $Path).ProviderPath
        if ([System.IO.FileInfo]::new($fullPath).Length -gt $MaxBytes) { return [pscustomobject]@{ records = [object[]]@(); error = 'too-large' } }
        $text = [System.IO.File]::ReadAllText($fullPath, [System.Text.UTF8Encoding]::new($false, $true))
    }
    catch [System.Text.DecoderFallbackException] { return [pscustomobject]@{ records = [object[]]@(); error = 'not-json' } }
    catch { return [pscustomobject]@{ records = [object[]]@(); error = 'unreadable' } }

    $document = $null
    try {
        try { $document = [System.Text.Json.JsonDocument]::Parse($text) }
        catch [System.Text.Json.JsonException] { return [pscustomobject]@{ records = [object[]]@(); error = 'not-json' } }
        $root = $document.RootElement
        if ($root.ValueKind -ne [System.Text.Json.JsonValueKind]::Array) { return [pscustomobject]@{ records = [object[]]@(); error = 'not-array' } }
        if ($root.GetArrayLength() -gt $MaxRecords) { return [pscustomobject]@{ records = [object[]]@(); error = 'too-many-records' } }

        $records = [System.Collections.Generic.List[object]]::new()
        foreach ($element in $root.EnumerateArray()) {
            $record = ConvertFrom-DrillHistoryElement -Element $element
            if ($null -eq $record) { return [pscustomobject]@{ records = [object[]]@(); error = 'invalid-record' } }
            $records.Add($record)
        }
        [pscustomobject]@{ records = $records.ToArray(); error = $null }
    }
    finally {
        if ($null -ne $document) { $document.Dispose() }
    }
}

# One element of the history array as a record, or nothing when the schema refuses it or its date is not a real instant. The text of the
# date stays as it was written: the elements are read with System.Text.Json, which parses no date.
function ConvertFrom-DrillHistoryElement {
    [CmdletBinding()]
    param([Parameter(Mandatory)][System.Text.Json.JsonElement]$Element)

    if (-not (Test-DrillHistorySchema -Json $Element.GetRawText())) { return $null }
    $record = [ordered]@{}
    foreach ($name in @('runId', 'completedAt', 'outcome', 'cellId', 'scheduleTarget')) {
        $value = [System.Text.Json.JsonElement]::new()
        if ($Element.TryGetProperty($name, [ref]$value)) { $record[$name] = $value.GetString() }
    }
    if ($null -eq (ConvertTo-InventoryInstant -Value $record['completedAt'])) { return $null }
    $restoredElement = [System.Text.Json.JsonElement]::new()
    if ($Element.TryGetProperty('restored', [ref]$restoredElement)) {
        $entries = [System.Collections.Generic.List[object]]::new()
        foreach ($entryElement in $restoredElement.EnumerateArray()) {
            $entry = [ordered]@{}
            foreach ($member in $entryElement.EnumerateObject()) { $entry[$member.Name] = $member.Value.GetString() }
            $entries.Add([pscustomobject]$entry)
        }
        $record['restored'] = $entries.ToArray()
    }
    [pscustomobject]$record
}

function Get-RestoredEntry {
    [CmdletBinding()]
    param([AllowNull()][object]$Record)

    # restored is read inline: a function that returns an empty array returns nothing, and an empty restored (nothing was restored) is not an absent one.
    $value = $null
    if ($Record -is [System.Collections.IDictionary]) { if ($Record.Contains('restored')) { $value = $Record['restored'] } }
    elseif ($null -ne $Record) {
        $property = $Record.PSObject.Properties['restored']
        if ($null -ne $property) { $value = $property.Value }
    }
    $present = $null -ne $value
    $entries = [System.Collections.Generic.List[object]]::new()
    if ($present) { foreach ($candidate in @($value)) { $entries.Add($candidate) } }
    [pscustomobject]@{ Present = $present; Entry = $entries.ToArray() }
}

function ConvertTo-JoinRecord {
    [CmdletBinding()]
    param([AllowNull()][object]$Record)

    $instant = ConvertTo-InventoryInstant -Value (Get-InventoryMember -InputObject $Record -Name 'completedAt')
    $outcome = Get-InventoryMember -InputObject $Record -Name 'outcome'
    $rank = if ($outcome -is [string]) { [array]::IndexOf($script:OutcomeOrder, $outcome) } else { -1 }
    $readable = ($null -ne $instant) -and ($rank -ge 0)
    $restored = Get-RestoredEntry -Record $Record
    $entries = [System.Collections.Generic.List[object]]::new()
    $keyed = $false
    foreach ($candidate in $restored.Entry) {
        $entry = [pscustomobject]@{
            ProtectedItemId  = Get-TextMember -InputObject $candidate -Name 'protectedItemId' -NonBlank
            RecoveryPointId  = Get-TextMember -InputObject $candidate -Name 'recoveryPointId' -NonBlank
            SourceResourceId = Get-TextMember -InputObject $candidate -Name 'sourceResourceId' -NonBlank
            VaultId          = Get-TextMember -InputObject $candidate -Name 'vaultId' -NonBlank
        }
        if ($null -ne $entry.ProtectedItemId -or $null -ne $entry.RecoveryPointId -or $null -ne $entry.SourceResourceId) { $keyed = $true }
        $entries.Add($entry)
    }
    # Restored present and empty, or with one entry that carries a key; a record that cannot be read is never a drill.
    $attributable = $readable -and $restored.Present -and (($entries.Count -eq 0) -or $keyed)
    [pscustomobject]@{ Instant = $instant; Rank = $rank; Readable = $readable; Attributable = $attributable; Entry = $entries.ToArray() }
}

function Add-JoinIndex {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][System.Collections.Generic.Dictionary[string, System.Collections.Generic.List[int]]]$Table,
        [AllowNull()][string]$Key,
        [Parameter(Mandatory)][int]$Index
    )

    if ([string]::IsNullOrWhiteSpace($Key)) { return }
    if (-not $Table.ContainsKey($Key)) { $Table[$Key] = [System.Collections.Generic.List[int]]::new() }
    $Table[$Key].Add($Index)
}

function Get-JoinTarget {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][object]$Entry,
        [Parameter(Mandatory)][System.Collections.Generic.Dictionary[string, System.Collections.Generic.List[int]]]$ById,
        [Parameter(Mandatory)][System.Collections.Generic.Dictionary[string, System.Collections.Generic.List[int]]]$BySource,
        [Parameter(Mandatory)][System.Collections.Generic.Dictionary[string, System.Collections.Generic.List[int]]]$ByName,
        [Parameter(Mandatory)][AllowEmptyCollection()][object[]]$ItemList,
        [switch]$AllowNameMatch
    )

    $found = [System.Collections.Generic.List[int]]::new()
    $hits = $null
    if ($null -ne $Entry.ProtectedItemId) {
        if ($ById.TryGetValue($Entry.ProtectedItemId, [ref]$hits)) { $found.AddRange($hits) }
    }
    elseif ($null -ne $Entry.RecoveryPointId) {
        # A recovery point is under an item when the item id is a prefix that ends at a segment boundary (the next character is a slash).
        $text = $Entry.RecoveryPointId
        for ($slash = $text.IndexOf([char]'/'); $slash -ge 0; $slash = $text.IndexOf([char]'/', $slash + 1)) {
            if ($ById.TryGetValue($text.Substring(0, $slash), [ref]$hits)) { $found.AddRange($hits) }
        }
    }
    elseif ($null -ne $Entry.SourceResourceId) {
        $candidates = [System.Collections.Generic.List[int]]::new()
        if ($BySource.TryGetValue($Entry.SourceResourceId, [ref]$hits)) { $candidates.AddRange($hits) }
        if ($candidates.Count -eq 0 -and $AllowNameMatch) {
            $name = $Entry.SourceResourceId.Substring($Entry.SourceResourceId.LastIndexOf([char]'/') + 1)
            if ($name.Length -gt 0 -and $ByName.TryGetValue($name, [ref]$hits)) { $candidates.AddRange($hits) }
        }
        foreach ($index in $candidates) {
            $vault = Get-TextMember -InputObject $ItemList[$index] -Name 'vaultId' -NonBlank
            if ($null -eq $Entry.VaultId -or ($null -ne $vault -and [string]::Equals($vault, $Entry.VaultId, [System.StringComparison]::OrdinalIgnoreCase))) { $found.Add($index) }
        }
    }
    , [int[]]$found.ToArray()
}

function Merge-JoinBest {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][int]$Index,
        [Parameter(Mandatory)][datetime]$Instant,
        [Parameter(Mandatory)][int]$Rank,
        [Parameter(Mandatory)][datetime[]]$BestInstant,
        [Parameter(Mandatory)][int[]]$BestRank
    )

    # The latest instant wins; at one instant the more severe outcome wins.
    if ($BestRank[$Index] -lt 0 -or $Instant -gt $BestInstant[$Index] -or ($Instant -eq $BestInstant[$Index] -and $Rank -gt $BestRank[$Index])) {
        $BestInstant[$Index] = $Instant
        $BestRank[$Index] = $Rank
    }
}

function Join-DrillHistory {
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Item,
        [Parameter(Mandatory)][AllowEmptyCollection()][object[]]$History,
        [ValidateRange(0, 1000000)][int]$Unreadable = 0,
        [switch]$AllowNameMatch
    )

    $comparer = [System.StringComparer]::OrdinalIgnoreCase
    $byId = [System.Collections.Generic.Dictionary[string, System.Collections.Generic.List[int]]]::new($comparer)
    $bySource = [System.Collections.Generic.Dictionary[string, System.Collections.Generic.List[int]]]::new($comparer)
    $byName = [System.Collections.Generic.Dictionary[string, System.Collections.Generic.List[int]]]::new($comparer)
    $itemList = [object[]]@($Item)
    for ($index = 0; $index -lt $itemList.Count; $index++) {
        Add-JoinIndex -Table $byId -Key (Get-TextMember -InputObject $itemList[$index] -Name 'id' -NonBlank) -Index $index
        Add-JoinIndex -Table $bySource -Key (Get-TextMember -InputObject $itemList[$index] -Name 'sourceResourceId' -NonBlank) -Index $index
        if ($AllowNameMatch) { Add-JoinIndex -Table $byName -Key (Get-TextMember -InputObject $itemList[$index] -Name 'friendlyName' -NonBlank) -Index $index }
    }

    $bestInstant = [datetime[]]::new($itemList.Count)
    $bestRank = [int[]]::new($itemList.Count)
    for ($index = 0; $index -lt $itemList.Count; $index++) { $bestRank[$index] = -1 }

    $attributable = 0
    $latest = $null
    foreach ($candidate in $History) {
        $record = ConvertTo-JoinRecord -Record $candidate
        if ($record.Readable -and ($null -eq $latest -or $record.Instant -gt $latest)) { $latest = $record.Instant }
        if (-not $record.Attributable) { continue }
        $attributable++
        foreach ($entry in $record.Entry) {
            foreach ($target in (Get-JoinTarget -Entry $entry -ById $byId -BySource $bySource -ByName $byName -ItemList $itemList -AllowNameMatch:$AllowNameMatch)) {
                Merge-JoinBest -Index $target -Instant $record.Instant -Rank $record.Rank -BestInstant $bestInstant -BestRank $bestRank
            }
        }
    }

    $rows = [System.Collections.Generic.List[object]]::new()
    for ($index = 0; $index -lt $itemList.Count; $index++) {
        $drilled = $bestRank[$index] -ge 0
        $flag = Get-InventoryMember -InputObject $itemList[$index] -Name 'protected'
        $rows.Add([pscustomobject]@{
                id               = Get-TextMember -InputObject $itemList[$index] -Name 'id'
                protected        = ($flag -is [bool]) -and $flag
                lastDrillAt      = $(if ($drilled) { Format-InventoryInstant -Instant $bestInstant[$index] } else { $null })
                lastDrillOutcome = $(if ($drilled) { $script:OutcomeOrder[$bestRank[$index]] } else { $null })
            })
    }
    $records = $History.Count + $Unreadable
    [pscustomobject]@{
        rows           = $rows.ToArray()
        records        = $records
        attributable   = $attributable
        unattributable = $records - $attributable
        unattributed   = ($records - $attributable) -gt 0
        lastDrillAt    = $(if ($null -ne $latest) { Format-InventoryInstant -Instant $latest } else { $null })
    }
}

function Get-FailingBackupItem {
    [CmdletBinding()]
    [OutputType([string[]])]
    param(
        [Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Item,
        [Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Job
    )

    # A failed Backup job names its item by the friendly name inside its vault; the Resource Graph row of a job carries nothing else to join on.
    $separator = [string][char]0
    $failed = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    foreach ($row in $Job) {
        if ((Get-BackupJobWord -Row $row) -cne 'failed') { continue }
        $id = Get-TextMember -InputObject $row -Name 'id' -NonBlank
        $name = Get-TextMember -InputObject (Get-InventoryMember -InputObject $row -Name 'properties') -Name 'entityFriendlyName' -NonBlank
        $markerAt = if ($null -ne $id) { $id.IndexOf($script:JobMarker, [System.StringComparison]::OrdinalIgnoreCase) } else { -1 }
        if ($markerAt -le 0 -or $null -eq $name) { continue }
        [void]$failed.Add($id.Substring(0, $markerAt) + $separator + $name)
    }

    $ids = [System.Collections.Generic.List[string]]::new()
    foreach ($candidate in $Item) {
        $vault = Get-TextMember -InputObject $candidate -Name 'vaultId' -NonBlank
        $name = Get-TextMember -InputObject $candidate -Name 'friendlyName' -NonBlank
        $id = Get-TextMember -InputObject $candidate -Name 'id' -NonBlank
        if ($null -ne $vault -and $null -ne $name -and $null -ne $id -and $failed.Contains($vault + $separator + $name)) { $ids.Add($id) }
    }
    , [string[]]$ids.ToArray()
}

# How a Resource Graph row reads as a Backup job: failed (the documented spellings, status Failed and operation Backup), unknown (the query selected the row in another
# letter case, a spelling that this module does not know) or none (any other row, which the query would not have selected).
function Get-BackupJobWord {
    [CmdletBinding()]
    [OutputType([string])]
    param([AllowNull()][object]$Row)

    $type = Get-TextMember -InputObject $Row -Name 'type'
    if ($null -eq $type -or -not [string]::Equals($type, $script:BackupJobType, [System.StringComparison]::OrdinalIgnoreCase)) { return 'none' }
    $properties = Get-InventoryMember -InputObject $Row -Name 'properties'
    $status = Get-TextMember -InputObject $properties -Name 'status'
    $operation = Get-TextMember -InputObject $properties -Name 'operation'
    $selected = [string]::Equals($status, $script:FailedJobStatus, [System.StringComparison]::OrdinalIgnoreCase) -and [string]::Equals($operation, $script:BackupOperation, [System.StringComparison]::OrdinalIgnoreCase)
    if (-not $selected) { return 'none' }
    $exact = [string]::Equals($status, $script:FailedJobStatus, [System.StringComparison]::Ordinal) -and [string]::Equals($operation, $script:BackupOperation, [System.StringComparison]::Ordinal)
    if ($exact) { return 'failed' }
    'unknown'
}

function Measure-UnknownBackupJob {
    [CmdletBinding()]
    [OutputType([int])]
    param([Parameter(Mandatory)][AllowEmptyCollection()][AllowNull()][object[]]$Job)

    $count = 0
    foreach ($row in $Job) { if ((Get-BackupJobWord -Row $row) -ceq 'unknown') { $count++ } }
    $count
}

function Get-FirstInventoryReason {
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][AllowEmptyCollection()][AllowEmptyString()][string[]]$Reason)

    # A word that is not in the order is no reason here: each caller reads its own source and turns a word that it does not know into engine-error before it asks.
    # No reason is a real null, not "nothing": a variable assigned from a command that emits nothing casts to a null text, and a variable assigned a null casts to an empty one.
    foreach ($candidate in $script:ReasonOrder) {
        if ($Reason -ccontains $candidate) { return $candidate }
    }
    return $null
}

function Get-InventoryInterval {
    [CmdletBinding()]
    [OutputType([int])]
    param(
        [string]$Schedule = '',
        [AllowNull()][object]$MaxDrillAgeDays = $null
    )

    $days = 0
    if (-not [string]::IsNullOrEmpty($Schedule) -and $script:ScheduleDays.TryGetValue($Schedule, [ref]$days)) { return $days }
    if ($MaxDrillAgeDays -is [int] -or $MaxDrillAgeDays -is [long]) {
        $option = [long]$MaxDrillAgeDays
        if ($option -ge $script:MinIntervalDays -and $option -le $script:MaxIntervalDays) { return [int]$option }
    }
    $script:DefaultIntervalDays
}

function Get-InventoryIssue {
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][string]$Kind,
        [Parameter(Mandatory)][string]$ItemId
    )

    [pscustomobject]@{ kind = $Kind; itemId = $ItemId }
}

function Get-InventorySettingValue {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][hashtable]$Setting,
        [Parameter(Mandatory)][string]$Name,
        [AllowNull()][object]$Default
    )

    if ($Setting.ContainsKey($Name)) { return $Setting[$Name] }
    $Default
}

function Get-RecoverabilityInventory {
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Item,
        [Parameter(Mandatory)][AllowEmptyCollection()][object[]]$History,
        [Parameter(Mandatory)][hashtable]$Setting
    )

    $nowUtc = ConvertTo-InventoryInstant -Value (Get-InventorySettingValue -Setting $Setting -Name 'nowUtc' -Default ([datetime]::UtcNow))
    $intervalDays = Get-InventorySettingValue -Setting $Setting -Name 'intervalDays' -Default $script:DefaultIntervalDays
    $historyState = [string](Get-InventorySettingValue -Setting $Setting -Name 'historyState' -Default 'read')
    $historyReason = [string](Get-InventorySettingValue -Setting $Setting -Name 'historyReason' -Default '')
    $itemReadReason = [string](Get-InventorySettingValue -Setting $Setting -Name 'itemReadReason' -Default '')
    $unreadable = Get-InventorySettingValue -Setting $Setting -Name 'unreadable' -Default 0
    $allowNameMatch = Get-InventorySettingValue -Setting $Setting -Name 'allowNameMatch' -Default $false
    if ($null -eq $nowUtc) { throw [System.ArgumentException]::new('nowUtc is not a date.', 'Setting') }
    if ($intervalDays -isnot [int] -or $intervalDays -lt $script:MinIntervalDays -or $intervalDays -gt $script:MaxIntervalDays) { throw [System.ArgumentException]::new('intervalDays is not a whole number of days from 1 to 3650.', 'Setting') }
    if ($unreadable -isnot [int] -or $unreadable -lt 0) { throw [System.ArgumentException]::new('unreadable is not a count.', 'Setting') }
    if ($allowNameMatch -isnot [bool]) { throw [System.ArgumentException]::new('allowNameMatch is not a boolean.', 'Setting') }
    if ($historyState -cne 'read' -and $historyState -cne 'unreadable') { throw [System.ArgumentException]::new('historyState is neither read nor unreadable.', 'Setting') }
    if ($historyState -ceq 'unreadable' -and $script:HistoryReadReason -cnotcontains $historyReason) { throw [System.ArgumentException]::new('Unreadable history needs a reason: rbac, timeout or customer-config.', 'Setting') }
    if ($itemReadReason.Length -gt 0 -and $script:ItemReadReason -cnotcontains $itemReadReason) { throw [System.ArgumentException]::new('itemReadReason is not one of timeout, rbac, engine-error, customer-config or vault-limit.', 'Setting') }

    $failing = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    foreach ($failingId in @(Get-InventorySettingValue -Setting $Setting -Name 'failingItemId' -Default @())) { if ($failingId -is [string]) { [void]$failing.Add($failingId) } }

    $historyRead = $historyState -ceq 'read'
    $joined = if ($historyRead) { Join-DrillHistory -Item $Item -History $History -Unreadable $unreadable -AllowNameMatch:$allowNameMatch } else { Join-DrillHistory -Item $Item -History @() }

    $reasons = [System.Collections.Generic.List[string]]::new()
    if ($itemReadReason.Length -gt 0) { $reasons.Add($itemReadReason) }
    if (-not $historyRead) { $reasons.Add($historyReason) }
    elseif ($joined.unattributed) { $reasons.Add('drill-history-unattributed') }
    $reason = Get-FirstInventoryReason -Reason $reasons.ToArray()

    $interval = [timespan]::FromDays($intervalDays)
    $issues = [System.Collections.Generic.List[object]]::new()
    $protectedCount = 0
    $neverDrilledCount = 0
    foreach ($row in $joined.rows) {
        if (-not $row.protected) { $issues.Add((Get-InventoryIssue -Kind 'unprotected' -ItemId $row.id)) }
        if ($failing.Contains($row.id)) { $issues.Add((Get-InventoryIssue -Kind 'backup-failing' -ItemId $row.id)) }
        if (-not $row.protected) { continue }
        $protectedCount++
        if (-not $historyRead) { continue }
        if ($null -eq $row.lastDrillAt) {
            # No drill is a finding only when every record was attributable: an unattributed record may be the drill of this very item.
            if (-not $joined.unattributed) { $issues.Add((Get-InventoryIssue -Kind 'never-drilled' -ItemId $row.id)); $neverDrilledCount++ }
            continue
        }
        if (($nowUtc - (ConvertTo-InventoryInstant -Value $row.lastDrillAt)) -gt $interval) { $issues.Add((Get-InventoryIssue -Kind 'overdue' -ItemId $row.id)) }
        if ($script:FailingOutcome -ccontains $row.lastDrillOutcome) { $issues.Add((Get-InventoryIssue -Kind 'last-drill-failed' -ItemId $row.id)) }
    }

    $complete = $null -eq $reason
    [pscustomobject]@{
        coverage = [pscustomobject]@{ state = $(if ($complete) { 'complete' } else { 'partial' }); reason = $reason }
        items    = [pscustomobject]@{
            total        = [int]$joined.rows.Count
            protected    = $(if ($complete) { $protectedCount } else { $null })
            neverDrilled = $(if ($complete) { $neverDrilledCount } else { $null })
            lastDrillAt  = $(if ($historyRead) { $joined.lastDrillAt } else { $null })
        }
        rows     = $joined.rows
        issues   = $issues.ToArray()
        history  = [pscustomobject]@{
            state          = $historyState
            reason         = $(if ($historyRead) { $null } else { $historyReason })
            records        = $(if ($historyRead) { $joined.records } else { 0 })
            attributable   = $(if ($historyRead) { $joined.attributable } else { 0 })
            unattributable = $(if ($historyRead) { $joined.unattributable } else { 0 })
        }
    }
}

function Limit-InventoryFinding {
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Finding,
        [Parameter(Mandatory)][ValidateRange(1, 1000)][int]$Maximum
    )

    $list = [System.Collections.Generic.List[object]]::new()
    foreach ($candidate in $Finding) { $list.Add($candidate) }
    $order = [System.Comparison[object]] {
        param($left, $right)
        $leftRank = [array]::IndexOf($script:SeverityOrder, [string](Get-TextMember -InputObject $left -Name 'severity'))
        $rightRank = [array]::IndexOf($script:SeverityOrder, [string](Get-TextMember -InputObject $right -Name 'severity'))
        if ($leftRank -lt 0) { $leftRank = $script:SeverityOrder.Count }
        if ($rightRank -lt 0) { $rightRank = $script:SeverityOrder.Count }
        $result = $leftRank - $rightRank
        if ($result -eq 0) { $result = [string]::CompareOrdinal([string](Get-TextMember -InputObject $left -Name 'id'), [string](Get-TextMember -InputObject $right -Name 'id')) }
        if ($result -eq 0) { $result = [string]::CompareOrdinal([string](Get-TextMember -InputObject $left -Name 'resourceRef'), [string](Get-TextMember -InputObject $right -Name 'resourceRef')) }
        [int]$result
    }
    $list.Sort($order)
    $kept = [Math]::Min($list.Count, $Maximum)
    [pscustomobject]@{ kept = [object[]]$list.GetRange(0, $kept).ToArray(); overflow = [int]($list.Count - $kept) }
}

Export-ModuleMember -Function @(
    'ConvertTo-InventoryItem'
    'ConvertTo-DrillHistoryRecord'
    'Read-DrillHistoryFile'
    'Join-DrillHistory'
    'Get-FailingBackupItem'
    'Measure-UnknownBackupJob'
    'Get-FirstInventoryReason'
    'Get-InventoryInterval'
    'Get-RecoverabilityInventory'
    'Limit-InventoryFinding'
)
