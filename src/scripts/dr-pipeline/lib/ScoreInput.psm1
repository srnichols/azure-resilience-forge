#Requires -Version 7.4

<#
.SYNOPSIS
    The inputs of ScoreV2 that Stage 6 derives from the artifacts of a run, the profile and the descriptors.

.DESCRIPTION
    A pure library: it reads what the caller hands over, calls nothing outside this file (no file, no Azure, no clock, no random number) and exports exactly one function.

    Get-ScoreV2Input turns the parsed records of a run (the stage of each from its file name), the result of the score-stage pool call, the resolved rows of every scored stage and the
    descriptors of the catalog into the four members that Get-ScoreV2 takes besides the measurements and the targets: StageResults, Recommended, Weights and Gates. Every result is sorted
    by the rules of the score definition, so the same facts give the same output whatever the order of the input.

    A reading of Stage 6 that is a known limit: Stage 6 does not know the scan profile that Stage 4 was given, so the rows of the stage scan are the defaults of the descriptors for the
    CELL type. A scan module that Stage 4 ran appears as a result in its record, and one that was switched off there appears as a skipped result, so nothing is listed twice and nothing
    raises a score.

    The only error is InvalidScoreInput, a terminating ErrorRecord whose FullyQualifiedErrorId is the name: it names the parameter and the 1-based index of the item and
    never a value or an id.
#>

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

# ---- the constants block: the words of the score definition that this library reads ----

# The eight stages in the order of the score definition. The first six are the stages that a record of a run can belong to; score is the stage of the pool call.
$script:StageOrder = [string[]]@('protect', 'deploy', 'restore', 'integrity', 'scan', 'functional', 'score', 'respond')
$script:StageIndex = [System.Collections.Generic.Dictionary[string, int]]::new([System.StringComparer]::Ordinal)
for ($position = 0; $position -lt $script:StageOrder.Count; $position++) { $script:StageIndex.Add($script:StageOrder[$position], $position) }
$script:ScoredStage = [System.Collections.Generic.HashSet[string]]::new([string[]]@('protect', 'deploy', 'restore', 'integrity', 'scan', 'functional'), [System.StringComparer]::Ordinal)
$script:ScanStage = 'scan'
$script:PoolStage = 'score'
$script:CellType = [System.Collections.Generic.HashSet[string]]::new([string[]]@('validation-twin', 'recovery-twin-ephemeral', 'recovery-twin-persistent', 'forensic', 'analytics'), [System.StringComparer]::Ordinal)
# The class of the providers of a restore: alternatives, of which the chosen one has a result, so none is ever recommended as a module that did not run.
$script:ProviderClass = 'restore-provider'
# The one word of a gate outcome that passes (the driver and Get-StageGateOutcome read it the same way: nothing is passed by default).
$script:GatePassed = 'passed'
$script:DefaultWeight = 1.0

# ---- errors and members ----

function Get-ScoreInputFailure {
    # A terminating error: an ErrorRecord whose FullyQualifiedErrorId is the name, with no properties of its own.
    [CmdletBinding()]
    [OutputType([System.Management.Automation.ErrorRecord])]
    param([Parameter(Mandatory)][string]$Message)

    [System.Management.Automation.ErrorRecord]::new([System.InvalidOperationException]::new($Message), 'InvalidScoreInput', [System.Management.Automation.ErrorCategory]::InvalidData, $null)
}

function Test-InputRecord {
    # A record: a dictionary or a custom object (what ConvertFrom-Json makes). A string, a number, a list and any other object are none.
    [CmdletBinding()]
    [OutputType([bool])]
    param([AllowNull()][object]$Value)

    if ($null -eq $Value) { return $false }
    if ($Value -is [System.Collections.IDictionary]) { return $true }
    $Value.PSObject.BaseObject -is [System.Management.Automation.PSCustomObject]
}

function Test-InputList {
    [CmdletBinding()]
    [OutputType([bool])]
    param([AllowNull()][object]$Value)

    $Value -is [System.Collections.IList]
}

function Test-InputMember {
    # Whether the record has a member of exactly this name (a null value counts).
    [CmdletBinding()]
    [OutputType([bool])]
    param([Parameter(Mandatory)][object]$Record, [Parameter(Mandatory)][string]$Name)

    if ($Record -is [System.Collections.IDictionary]) {
        foreach ($key in $Record.Keys) {
            if ($key -is [string] -and [string]::Equals($key, $Name, [System.StringComparison]::Ordinal)) { return $true }
        }
        return $false
    }
    foreach ($property in $Record.PSObject.Properties) {
        if ([string]::Equals($property.Name, $Name, [System.StringComparison]::Ordinal)) { return $true }
    }
    $false
}

function Get-InputMember {
    # The value of the member of exactly this name, or $null when it is absent. A list value stays a list, so call this without @().
    [CmdletBinding()]
    param([Parameter(Mandatory)][object]$Record, [Parameter(Mandatory)][string]$Name)

    if ($Record -is [System.Collections.IDictionary]) {
        foreach ($key in $Record.Keys) {
            if ($key -is [string] -and [string]::Equals($key, $Name, [System.StringComparison]::Ordinal)) { return , $Record[$key] }
        }
        return $null
    }
    foreach ($property in $Record.PSObject.Properties) {
        if ([string]::Equals($property.Name, $Name, [System.StringComparison]::Ordinal)) { return , $property.Value }
    }
    $null
}

function ConvertTo-InputWeight {
    # The weight of a descriptor as the loader reads it (Get-StageWeight): a finite number of a number type is itself, anything else is 1. A negative number comes back as it is; the caller that reads a
    # descriptor refuses it, and a row that carries one is never listed.
    [CmdletBinding()]
    [OutputType([double])]
    param([AllowNull()][object]$Value)

    $isNumber = ($Value -is [double]) -or ($Value -is [int]) -or ($Value -is [long]) -or ($Value -is [decimal]) -or ($Value -is [single]) -or ($Value -is [int16]) -or ($Value -is [byte])
    if (-not $isNumber) { return $script:DefaultWeight }
    $number = [double]$Value
    if ([double]::IsNaN($number) -or [double]::IsInfinity($number)) { return $script:DefaultWeight }
    $number
}

function Get-InputStageIndex {
    # The place of a stage name in the order of the score definition; a name that is none sorts after every stage.
    [CmdletBinding()]
    [OutputType([int])]
    param([AllowNull()][object]$Stage)

    if ($Stage -is [string] -and $script:StageIndex.ContainsKey($Stage)) { return $script:StageIndex[$Stage] }
    $script:StageOrder.Count
}

function Get-InputItemId {
    # The id of a module result: module.id, or engine.id for a scan result. An empty text for an item that has none that is a text (a legacy item).
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][object]$Item)

    foreach ($holderName in @('module', 'engine')) {
        if (-not (Test-InputMember -Record $Item -Name $holderName)) { continue }
        $holder = Get-InputMember -Record $Item -Name $holderName
        if (-not (Test-InputRecord -Value $holder)) { return '' }
        $id = Get-InputMember -Record $holder -Name 'id'
        if ($id -is [string]) { return $id }
        return ''
    }
    ''
}

function Get-InputItemStage {
    # The stage of an item: its member stage when that is a text, else scan for a scan result (an engine and no stage).
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][object]$Item)

    if (Test-InputMember -Record $Item -Name 'stage') {
        $stage = Get-InputMember -Record $Item -Name 'stage'
        if ($stage -is [string]) { return $stage }
        return ''
    }
    if (Test-InputMember -Record $Item -Name 'engine') { return $script:ScanStage }
    ''
}

function Test-InputGateNotPassed {
    # Whether the gate of a record (data.gate) or of a pool result (gate) says that the stage failed: the outcome is there and is not exactly the text passed. An absent gate or an
    # absent outcome says nothing; a gate that is there and is no object cannot be read, so it does not pass (nothing is passed by default).
    [CmdletBinding()]
    [OutputType([bool])]
    param([Parameter(Mandatory)][object]$Holder, [bool]$UnderData)

    $container = $Holder
    if ($UnderData) {
        if (-not (Test-InputMember -Record $Holder -Name 'data')) { return $false }
        $container = Get-InputMember -Record $Holder -Name 'data'
        if (-not (Test-InputRecord -Value $container)) { return $false }
    }
    if (-not (Test-InputMember -Record $container -Name 'gate')) { return $false }
    $gate = Get-InputMember -Record $container -Name 'gate'
    if (-not (Test-InputRecord -Value $gate)) { return $true }
    if (-not (Test-InputMember -Record $gate -Name 'outcome')) { return $false }
    $outcome = Get-InputMember -Record $gate -Name 'outcome'
    -not ($outcome -is [string] -and [string]::Equals($outcome, $script:GatePassed, [System.StringComparison]::Ordinal))
}

# ---- reading the four inputs ----

function Read-InputRecord {
    # The items of every record, the gates that failed and the module ids that were given, in the order of the input; a record that has no module data gives a legacy item.
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([AllowNull()][object]$Value)

    if (-not (Test-InputList -Value $Value)) { throw (Get-ScoreInputFailure -Message 'Records is not a list.') }
    $item = [System.Collections.Generic.List[object]]::new()
    $gate = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
    $seenStage = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
    $idOwner = [System.Collections.Generic.Dictionary[string, int]]::new([System.StringComparer]::Ordinal)
    $index = 0
    foreach ($entry in $Value) {
        $index++
        $where = "Records item $index"
        if (-not (Test-InputRecord -Value $entry)) { throw (Get-ScoreInputFailure -Message "$where is not an object or a dictionary.") }
        $stage = Get-InputMember -Record $entry -Name 'Stage'
        if ($stage -isnot [string] -or -not $script:ScoredStage.Contains($stage)) { throw (Get-ScoreInputFailure -Message "$where : the member 'Stage' is not one of the stages protect, deploy, restore, integrity, scan and functional.") }
        if (-not $seenStage.Add($stage)) { throw (Get-ScoreInputFailure -Message "$where : repeats the stage of an earlier item.") }
        $record = Get-InputMember -Record $entry -Name 'Record'
        if (-not (Test-InputRecord -Value $record)) { throw (Get-ScoreInputFailure -Message "$where : the member 'Record' is not an object or a dictionary.") }

        $gaveItems = $false
        foreach ($listName in @('moduleResults', 'engines')) {
            if (-not (Test-InputMember -Record $record -Name $listName)) { continue }
            $list = Get-InputMember -Record $record -Name $listName
            if (-not (Test-InputList -Value $list)) { throw (Get-ScoreInputFailure -Message "$where : the member '$listName' of the record is not a list.") }
            $gaveItems = $true
            $position = 0
            foreach ($result in $list) {
                $position++
                if (-not (Test-InputRecord -Value $result)) { throw (Get-ScoreInputFailure -Message "$where : $listName item $position is not an object or a dictionary.") }
                $id = Get-InputItemId -Item $result
                if ($id.Length -gt 0) {
                    if ($idOwner.ContainsKey($id)) { throw (Get-ScoreInputFailure -Message "$where : $listName item $position gives the module id of Records item $($idOwner[$id]).") }
                    $idOwner.Add($id, $index)
                }
                $item.Add([pscustomobject]@{ Item = $result; Record = $index; Position = $position; Stage = (Get-InputItemStage -Item $result); Id = $id })
            }
        }
        if (-not $gaveItems -and (Test-InputMember -Record $record -Name 'scores')) {
            $scores = Get-InputMember -Record $record -Name 'scores'
            if ($null -ne $scores) {
                $legacy = [pscustomobject][ordered]@{ stage = $stage; scores = $scores }
                $item.Add([pscustomobject]@{ Item = $legacy; Record = $index; Position = 0; Stage = $stage; Id = '' })
            }
        }
        if (Test-InputGateNotPassed -Holder $record -UnderData $true) { [void]$gate.Add($stage) }
    }
    [pscustomobject]@{ Item = $item; Gate = $gate }
}

function Read-InputPool {
    # The results and the gate of the pool call; $null is no pool call.
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([AllowNull()][object]$Value)

    $item = [System.Collections.Generic.List[object]]::new()
    if ($null -eq $Value) { return [pscustomobject]@{ Item = $item; GateFailed = $false } }
    if (-not (Test-InputRecord -Value $Value)) { throw (Get-ScoreInputFailure -Message 'PoolResult is not an object or a dictionary.') }
    if (-not (Test-InputMember -Record $Value -Name 'results')) { throw (Get-ScoreInputFailure -Message "PoolResult has no member 'results'.") }
    $results = Get-InputMember -Record $Value -Name 'results'
    if (-not (Test-InputList -Value $results)) { throw (Get-ScoreInputFailure -Message "PoolResult : the member 'results' is not a list.") }
    $position = 0
    foreach ($result in $results) {
        $position++
        if (-not (Test-InputRecord -Value $result)) { throw (Get-ScoreInputFailure -Message "PoolResult : results item $position is not an object or a dictionary.") }
        $item.Add([pscustomobject]@{ Item = $result; Record = 0; Position = $position; Stage = (Get-InputItemStage -Item $result); Id = (Get-InputItemId -Item $result) })
    }
    [pscustomobject]@{ Item = $item; GateFailed = (Test-InputGateNotPassed -Holder $Value -UnderData $false) }
}

function Read-InputCatalog {
    # The descriptors: each one a record with a text id, once. Returns the descriptors by id.
    [CmdletBinding()]
    [OutputType([System.Collections.Generic.Dictionary[string, object]])]
    param([AllowNull()][object]$Value)

    if (-not (Test-InputList -Value $Value)) { throw (Get-ScoreInputFailure -Message 'Catalog is not a list.') }
    $byId = [System.Collections.Generic.Dictionary[string, object]]::new([System.StringComparer]::Ordinal)
    $index = 0
    foreach ($descriptor in $Value) {
        $index++
        $where = "Catalog item $index"
        if (-not (Test-InputRecord -Value $descriptor)) { throw (Get-ScoreInputFailure -Message "$where is not an object or a dictionary.") }
        $id = Get-InputMember -Record $descriptor -Name 'id'
        if ($id -isnot [string] -or $id.Length -eq 0) { throw (Get-ScoreInputFailure -Message "$where : the member 'id' is not a text that is not empty.") }
        if ($byId.ContainsKey($id)) { throw (Get-ScoreInputFailure -Message "$where : repeats the id of an earlier descriptor.") }
        if (Test-InputMember -Record $descriptor -Name 'weight') {
            $weight = ConvertTo-InputWeight -Value (Get-InputMember -Record $descriptor -Name 'weight')
            if ($weight -lt 0.0) { throw (Get-ScoreInputFailure -Message "$where : the member 'weight' is below 0.") }
        }
        $byId.Add($id, $descriptor)
    }
    $byId
}

function Read-InputProfile {
    # The rows of the resolved profile: each one a record with a text id and a text stage. Returns the rows in the order of the input.
    [CmdletBinding()]
    [OutputType([System.Collections.Generic.List[object]])]
    param([AllowNull()][object]$Value)

    if (-not (Test-InputList -Value $Value)) { throw (Get-ScoreInputFailure -Message 'Profile is not a list.') }
    $row = [System.Collections.Generic.List[object]]::new()
    $index = 0
    foreach ($entry in $Value) {
        $index++
        $where = "Profile item $index"
        if (-not (Test-InputRecord -Value $entry)) { throw (Get-ScoreInputFailure -Message "$where is not an object or a dictionary.") }
        $id = Get-InputMember -Record $entry -Name 'id'
        if ($id -isnot [string] -or $id.Length -eq 0) { throw (Get-ScoreInputFailure -Message "$where : the member 'id' is not a text that is not empty.") }
        $stage = Get-InputMember -Record $entry -Name 'stage'
        if ($stage -isnot [string]) { throw (Get-ScoreInputFailure -Message "$where : the member 'stage' is not a text.") }
        $row.Add($entry)
    }
    , $row
}

function Test-InputDescriptorRecommended {
    # the scan-scoring contract, the set R: the default of the descriptor for the CELL type is enabled. Only the Boolean true counts.
    [CmdletBinding()]
    [OutputType([bool])]
    param([Parameter(Mandatory)][object]$Descriptor, [Parameter(Mandatory)][string]$CellType)

    $node = $Descriptor
    foreach ($name in @('defaults', 'byCellType', $CellType)) {
        if (-not (Test-InputRecord -Value $node) -or -not (Test-InputMember -Record $node -Name $name)) { return $false }
        $node = Get-InputMember -Record $node -Name $name
    }
    if (-not (Test-InputRecord -Value $node) -or -not (Test-InputMember -Record $node -Name 'enabled')) { return $false }
    $enabled = Get-InputMember -Record $node -Name 'enabled'
    ($enabled -is [bool]) -and $enabled
}

function Get-InputFlag {
    # A Boolean member that is exactly true.
    [CmdletBinding()]
    [OutputType([bool])]
    param([Parameter(Mandatory)][object]$Record, [Parameter(Mandatory)][string]$Name)

    if (-not (Test-InputMember -Record $Record -Name $Name)) { return $false }
    $value = Get-InputMember -Record $Record -Name $Name
    ($value -is [bool]) -and $value
}

# ---- the function ----

function Get-ScoreV2Input {
    <#
    .SYNOPSIS
        StageResults, Recommended, Weights and Gates for Get-ScoreV2, from the records of a run, the pool result, the resolved profile and the descriptors.

    .DESCRIPTION
        -Records is a list of {Stage, Record}: the stage name (protect, deploy, restore, integrity, scan or functional; Stage 6 takes it from the file name of the record, so a legacy record
        needs none of its own) and the parsed record. -PoolResult is what Invoke-StageModules returned for the stage score, or null. -Profile is the flat list of the resolved rows of every
        scored stage (each row has id and stage; enabled, recommended, weight and class are read when they are there). -Catalog is the list of descriptors. -CellType is one of the five words.

        StageResults: the moduleResults[] of every record (the protect record included), the engines[] of a the scan specification result (counted as stage scan by the engine), the results of the pool,
        and, for a record that has a scores object and no module results and no engines, one legacy item {stage, scores} (the engine lists it as ignored and gives its dimension no module).
        The top-level scores of a record that has module results or engines is not turned into an item. Sorted by the stage order of the score definition and then by module id in the ordinal order.

        Weights: an ordered dictionary of every descriptor id to its weight (a finite number of a number type, else 1; 0 stays 0; a negative weight is InvalidScoreInput), sorted by id in the ordinal order.

        Recommended: {stage, module, weight} for each module of the stages protect, deploy, restore, integrity, scan and functional that the descriptors recommend for the CELL type (the
        default enabled: true) or that the profile enables, that has no result in StageResults (a module that ran in any state, an unavailable or skipped one included, is never listed),
        that is not of the class restore-provider (the providers are alternatives and the chosen one has a result) and that has a weight above 0. A module that the profile disables but the
        descriptors recommend IS listed, so that switching a module off never raises the score. Sorted like StageResults.

        Gates: the stages whose record says data.gate.outcome with a word that is not exactly passed, and score when the pool's gate says so; a record without a gate says nothing.
        Sorted and distinct, in the ordinal order.

        Known limit: Stage 6 does not know the scan profile that Stage 4 was given, so the scan rows are the descriptor defaults (see the description of the library).

        A list that is not a list, a record that is not one, a stage that is none of the six, a stage that appears twice, a module id that two records give and a CELL type that is none of
        the five are InvalidScoreInput; the message names the parameter and the index and never a value.
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSAvoidAssignmentToAutomaticVariable', '', Justification = 'The parameter name Profile is fixed by the stage-module specification; the function never reads the automatic variable')]
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][AllowNull()][AllowEmptyCollection()][object]$Records,
        [Parameter(Mandatory)][AllowNull()][object]$PoolResult,
        [Parameter(Mandatory)][AllowNull()][AllowEmptyCollection()][object]$Profile,
        [Parameter(Mandatory)][AllowNull()][AllowEmptyCollection()][object]$Catalog,
        [Parameter(Mandatory)][AllowNull()][AllowEmptyString()][object]$CellType
    )

    if ($CellType -isnot [string] -or -not $script:CellType.Contains($CellType)) { throw (Get-ScoreInputFailure -Message 'CellType is not one of the five CELL types.') }
    $recordRead = Read-InputRecord -Value $Records
    $poolRead = Read-InputPool -Value $PoolResult
    $rows = Read-InputProfile -Value $Profile
    $descriptor = Read-InputCatalog -Value $Catalog

    # StageResults, sorted by the stage order of the score definition, then the module id (ordinal), then the record and the place in it (so that the order of the input never decides).
    $all = [System.Collections.Generic.List[object]]::new()
    foreach ($entry in $recordRead.Item) { $all.Add($entry) }
    foreach ($entry in $poolRead.Item) { $all.Add($entry) }
    $all.Sort([System.Comparison[object]] {
            param($left, $right)
            $byStage = (Get-InputStageIndex -Stage $left.Stage).CompareTo((Get-InputStageIndex -Stage $right.Stage))
            if ($byStage -ne 0) { return $byStage }
            $byId = [string]::CompareOrdinal([string]$left.Id, [string]$right.Id)
            if ($byId -ne 0) { return [math]::Sign($byId) }
            $byRecord = ([int]$left.Record).CompareTo([int]$right.Record)
            if ($byRecord -ne 0) { return $byRecord }
            ([int]$left.Position).CompareTo([int]$right.Position)
        })
    $stageResult = [System.Collections.Generic.List[object]]::new()
    $ran = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
    foreach ($entry in $all) {
        $stageResult.Add($entry.Item)
        if ($entry.Id.Length -gt 0) { [void]$ran.Add($entry.Id) }
    }

    # Weights: every descriptor, by id.
    $ids = [string[]]@($descriptor.Keys)
    [array]::Sort($ids, [System.StringComparer]::Ordinal)
    $weights = [System.Collections.Specialized.OrderedDictionary]::new([System.StringComparer]::Ordinal)
    foreach ($id in $ids) {
        $weights[$id] = $script:DefaultWeight
        if (Test-InputMember -Record $descriptor[$id] -Name 'weight') { $weights[$id] = ConvertTo-InputWeight -Value (Get-InputMember -Record $descriptor[$id] -Name 'weight') }
    }

    # Recommended: the modules of the scored stages that are in R (the descriptors) or in E (the profile), minus the ones that have a result, the providers and the weight 0.
    $candidate = [System.Collections.Generic.Dictionary[string, pscustomobject]]::new([System.StringComparer]::Ordinal)
    foreach ($id in $ids) {
        $stage = Get-InputMember -Record $descriptor[$id] -Name 'stage'
        if ($stage -isnot [string] -or -not $script:ScoredStage.Contains($stage)) { continue }
        if (-not (Test-InputDescriptorRecommended -Descriptor $descriptor[$id] -CellType $CellType)) { continue }
        $class = Get-InputMember -Record $descriptor[$id] -Name 'class'
        $candidate[$id] = [pscustomobject]@{ Stage = $stage; Id = $id; Class = $(if ($class -is [string]) { $class } else { '' }); Weight = [double]$weights[$id] }
    }
    foreach ($row in $rows) {
        $stage = Get-InputMember -Record $row -Name 'stage'
        if (-not $script:ScoredStage.Contains($stage)) { continue }
        $id = Get-InputMember -Record $row -Name 'id'
        if (-not ((Get-InputFlag -Record $row -Name 'enabled') -or (Get-InputFlag -Record $row -Name 'recommended'))) { continue }
        if ($candidate.ContainsKey($id)) { continue }
        $class = Get-InputMember -Record $row -Name 'class'
        $weight = $script:DefaultWeight
        if ($weights.Contains($id)) { $weight = [double]$weights[$id] }
        elseif (Test-InputMember -Record $row -Name 'weight') { $weight = ConvertTo-InputWeight -Value (Get-InputMember -Record $row -Name 'weight') }
        $candidate[$id] = [pscustomobject]@{ Stage = $stage; Id = $id; Class = $(if ($class -is [string]) { $class } else { '' }); Weight = $weight }
    }
    $listed = [System.Collections.Generic.List[object]]::new()
    foreach ($entry in $candidate.Values) {
        if ($ran.Contains($entry.Id)) { continue }
        if ([string]::Equals($entry.Class, $script:ProviderClass, [System.StringComparison]::Ordinal)) { continue }
        if (-not ($entry.Weight -gt 0.0)) { continue }
        $listed.Add($entry)
    }
    $listed.Sort([System.Comparison[object]] {
            param($left, $right)
            $byStage = (Get-InputStageIndex -Stage $left.Stage).CompareTo((Get-InputStageIndex -Stage $right.Stage))
            if ($byStage -ne 0) { return $byStage }
            [math]::Sign([string]::CompareOrdinal([string]$left.Id, [string]$right.Id))
        })
    $recommended = [System.Collections.Generic.List[object]]::new()
    foreach ($entry in $listed) { $recommended.Add([pscustomobject][ordered]@{ stage = $entry.Stage; module = $entry.Id; weight = $entry.Weight }) }

    # Gates: the failed gates of the records and of the pool.
    $gates = [System.Collections.Generic.List[string]]::new()
    foreach ($stage in $recordRead.Gate) { $gates.Add($stage) }
    if ($poolRead.GateFailed) { $gates.Add($script:PoolStage) }
    $gateArray = $gates.ToArray()
    [array]::Sort($gateArray, [System.StringComparer]::Ordinal)

    [pscustomobject][ordered]@{
        StageResults = [object[]]$stageResult.ToArray()
        Recommended  = [object[]]$recommended.ToArray()
        Weights      = $weights
        Gates        = [string[]]$gateArray
    }
}

Export-ModuleMember -Function Get-ScoreV2Input
