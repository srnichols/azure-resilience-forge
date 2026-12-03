#Requires -Version 7.4

<#
.SYNOPSIS
    ScoreV2, the evidence-derived score of a drill (the recovery-score group, the score-v2-result contract, definition 2.0): four dimensions from the findings, the coverage and the measured verdicts of every stage.

.DESCRIPTION
    A pure library: it reads what the caller hands over (stage results, the measured-recovery object, the target rows, the recommended modules, the weights and the
    failed stage gates), calls nothing outside this file and the two helpers of ScanEngine.Common (Get-DerivedEngineScore and Get-CoverageFactor, which are reused and never
    copied), reads no file, no clock and no randomness, and returns one object that validates against src/scripts/dr-pipeline/schema/score-v2-result.schema.json. It exports
    exactly one function, Get-ScoreV2.

    No stage supplies its own dimension score: a scores object in any item is ignored and listed. A recommended module that did not run, a module that ran without full
    coverage and a target whose verdict is unknown never raise a score. A missed target caps recoveryHealth at 0.5 and makes the drill fail.

    Every collection is sorted with ordinal comparisons (stage order, then module id; then workload, then metric) and every sum accumulates in that order in [double], so a
    port in another language reproduces the same doubles. The dimension values are rounded to 4 decimals after the cap and the overall is computed from the rounded values in
    the order data, infra, recovery, security with the expression of Get-ConfidenceScore (ConfidenceScore.psm1: the loop that adds value x weight, then Round(sum x 100, 1)),
    midpoint to even.

    The one error is InvalidScoreInput, a terminating ErrorRecord whose FullyQualifiedErrorId is the name. Its message names the member and the 1-based index of the item and never
    a value or an id.
#>

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

# The two reused helpers live in a sibling module. It is imported here only when they are not visible already (a caller or a test has loaded the repository copy), so that a copy of
# this file that runs from another folder (the mutant runner) finds them through the caller, and a copy that has no sibling and no caller fails here and names the missing file.
if ($null -eq (Get-Command -Name 'Get-DerivedEngineScore' -ErrorAction Ignore) -or $null -eq (Get-Command -Name 'Get-CoverageFactor' -ErrorAction Ignore)) {
    Import-Module -Name (Join-Path $PSScriptRoot 'ScanEngine.Common.psm1') -ErrorAction Stop
}

# ---- the constants block: the one place that holds the words, the numbers and the grammar of the definition ----
# tests/scoring/fixtures/score/definition.json holds the same values and a test compares the two.

$script:ScoreVersion = '2.0'

# The eight stages in the order that every collection is sorted in, and the dimension that each of six of them belongs to. Score and respond are outside every dimension.
$script:StageOrder = [string[]]@('protect', 'deploy', 'restore', 'integrity', 'scan', 'functional', 'score', 'respond')
$script:StageIndex = [System.Collections.Generic.Dictionary[string, int]]::new([System.StringComparer]::Ordinal)
for ($position = 0; $position -lt $script:StageOrder.Length; $position++) { $script:StageIndex.Add($script:StageOrder[$position], $position) }
$script:ScoreStage = 'score'
$script:ScanStage = 'scan'
$script:Dimension = [pscustomobject]@{ Data = 'dataHealth'; Infra = 'infraHealth'; Recovery = 'recoveryHealth'; Security = 'securityHealth' }
$script:DimensionOrder = [string[]]@($script:Dimension.Data, $script:Dimension.Infra, $script:Dimension.Recovery, $script:Dimension.Security)
$script:DimensionWeight = [System.Collections.Generic.Dictionary[string, double]]::new([System.StringComparer]::Ordinal)
$script:DimensionWeight.Add($script:Dimension.Data, 0.30)
$script:DimensionWeight.Add($script:Dimension.Infra, 0.20)
$script:DimensionWeight.Add($script:Dimension.Recovery, 0.30)
$script:DimensionWeight.Add($script:Dimension.Security, 0.20)
$script:StageDimension = [System.Collections.Generic.Dictionary[string, string]]::new([System.StringComparer]::Ordinal)
$script:StageDimension.Add('restore', $script:Dimension.Data)
$script:StageDimension.Add('integrity', $script:Dimension.Data)
$script:StageDimension.Add('protect', $script:Dimension.Infra)
$script:StageDimension.Add('deploy', $script:Dimension.Infra)
$script:StageDimension.Add('functional', $script:Dimension.Recovery)
$script:StageDimension.Add('scan', $script:Dimension.Security)
$script:RecoveryCap = 0.5

# Severities, coverage states, modes, verdicts, metrics and the kinds of component.
$script:Severity = [pscustomobject]@{ Critical = 'critical'; High = 'high'; Medium = 'medium'; Low = 'low'; Info = 'info' }
$script:SeverityOrder = [string[]]@($script:Severity.Critical, $script:Severity.High, $script:Severity.Medium, $script:Severity.Low, $script:Severity.Info)
$script:BlockingSeverity = [System.Collections.Generic.HashSet[string]]::new([string[]]@($script:Severity.Critical, $script:Severity.High), [System.StringComparer]::Ordinal)
$script:State = [pscustomobject]@{ Complete = 'complete'; Partial = 'partial'; Skipped = 'skipped'; Unavailable = 'unavailable'; NotApplicable = 'not-applicable' }
$script:IncompleteState = [System.Collections.Generic.HashSet[string]]::new([string[]]@($script:State.Partial, $script:State.Skipped, $script:State.Unavailable), [System.StringComparer]::Ordinal)
$script:Mode = [pscustomobject]@{ Gate = 'gate'; Advisory = 'advisory' }
$script:ModeSet = [System.Collections.Generic.HashSet[string]]::new([string[]]@($script:Mode.Gate, $script:Mode.Advisory), [System.StringComparer]::Ordinal)
$script:Verdict = [pscustomobject]@{ Met = 'met'; Missed = 'missed'; Unknown = 'unknown' }
$script:VerdictSet = [System.Collections.Generic.HashSet[string]]::new([string[]]@($script:Verdict.Met, $script:Verdict.Missed, $script:Verdict.Unknown), [System.StringComparer]::Ordinal)
$script:Metric = [pscustomobject]@{ Rpo = 'rpo'; Rto = 'rto' }
$script:MetricSet = [System.Collections.Generic.HashSet[string]]::new([string[]]@($script:Metric.Rpo, $script:Metric.Rto), [System.StringComparer]::Ordinal)
$script:NotMeasured = 'not-measured'
$script:ComparisonReason = [System.Collections.Generic.HashSet[string]]::new([string[]]@($script:NotMeasured, 'no-target', 'estimate', 'lower-bound', 'clock-order', 'invalid-target'), [System.StringComparer]::Ordinal)
$script:ComponentKind = [pscustomobject]@{ Module = 'module'; Recommended = 'recommended'; Target = 'target' }

# A target component has the weight 1; its coverage and its score follow its verdict. One row per verdict: coverage, then score.
$script:TargetWeight = 1.0
$script:VerdictFactor = [System.Collections.Generic.Dictionary[string, double[]]]::new([System.StringComparer]::Ordinal)
$script:VerdictFactor.Add($script:Verdict.Met, [double[]]@(1.0, 1.0))
$script:VerdictFactor.Add($script:Verdict.Missed, [double[]]@(1.0, 0.0))
$script:VerdictFactor.Add($script:Verdict.Unknown, [double[]]@(0.0, 0.0))

# The verdict of the drill, the pass threshold of the legacy meaning, the grades from the best down, the rounding and the limit of the reason list.
$script:Overall = [pscustomobject]@{ Pass = 'pass'; Partial = 'partial'; Fail = 'fail' }
$script:PassThreshold = 70.0
$script:Grade = @(
    [pscustomobject]@{ Name = 'Excellent'; From = 85.0 }
    [pscustomobject]@{ Name = 'Good'; From = 70.0 }
    [pscustomobject]@{ Name = 'Fair'; From = 50.0 }
    [pscustomobject]@{ Name = 'Poor'; From = 0.0 }
)
$script:DimensionDecimals = 4
$script:OverallDecimals = 1
$script:Rounding = [System.MidpointRounding]::ToEven
$script:ReasonLimit = 25

# The grammar of the reason codes: a template is parsed from the right, so a colon inside a workload label is no ambiguity.
$script:ReasonTemplate = [pscustomobject]@{
    Ignored            = 'ignored:self-reported-scores:<stage>'
    Incomplete         = 'incomplete:<module>'
    RecommendedNotRun  = 'recommended-not-run:<module>'
    RequiredIncomplete = 'required-incomplete:<module>'
    GateFinding        = 'gate-finding:<module>'
    StageGateFailed    = 'stage-gate-failed:<stage>'
    EmptyDimension     = 'empty-dimension:<dimension>'
    TargetMissed       = 'target-missed:<workload>:<metric>'
    TargetUnknown      = 'target-unknown:<workload>:<metric>:<reason>'
    BelowThreshold     = 'below-threshold'
}
$script:TruncatedTemplate = 'reasons-truncated:<count>'

# The modules whose stage score results are corroboration (by id: the class metrics-collector is shared with the collectors), the module id grammar of the stage-result contract and the label rules.
$script:CorroborationModule = [System.Collections.Generic.HashSet[string]]::new([string[]]@('wara-benchmark', 'advisor-signal', 'secure-score-signal'), [System.StringComparer]::Ordinal)
$script:ModuleIdPattern = '\A[a-z0-9][a-z0-9-]{0,63}\z'
$script:DrillLabel = 'drill'
$script:MaxLabelLength = 128

# The order of the components of a dimension (stage order, then module id; a target component has the index after the last stage), of the targets (workload, then metric) and of
# the corroboration results (module id).
$script:CompareComponent = [System.Comparison[object]] {
    param($left, $right)
    $order = $left.StageIndex - $right.StageIndex
    if ($order -ne 0) { return $order }
    [string]::CompareOrdinal($left.Id, $right.Id)
}
$script:CompareTarget = [System.Comparison[object]] {
    param($left, $right)
    $order = [string]::CompareOrdinal($left.Workload, $right.Workload)
    if ($order -ne 0) { return $order }
    [string]::CompareOrdinal($left.Metric, $right.Metric)
}
$script:CompareById = [System.Comparison[object]] {
    param($left, $right)
    [string]::CompareOrdinal($left.Id, $right.Id)
}

# ---- errors ----

function Get-ScoreInputError {
    # A terminating error: an ErrorRecord whose FullyQualifiedErrorId is the name, with no properties of its own.
    [CmdletBinding()]
    [OutputType([System.Management.Automation.ErrorRecord])]
    param([Parameter(Mandatory)][string]$Message)

    [System.Management.Automation.ErrorRecord]::new([System.InvalidOperationException]::new($Message), 'InvalidScoreInput', [System.Management.Automation.ErrorCategory]::InvalidData, $null)
}

# ---- reading the inputs: a record is a dictionary or a custom object, and a member is found by its exact name ----

function Test-ScoreRecord {
    [CmdletBinding()]
    [OutputType([bool])]
    param([AllowNull()][object]$Value)

    if ($null -eq $Value) { return $false }
    if ($Value -is [System.Collections.IDictionary]) { return $true }
    $Value.PSObject.BaseObject -is [System.Management.Automation.PSCustomObject]
}

function Test-ScoreList {
    [CmdletBinding()]
    [OutputType([bool])]
    param([AllowNull()][object]$Value)

    $Value -is [System.Collections.IList]
}

function Test-ScoreMember {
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

function Get-ScoreMember {
    # The value of the member of exactly this name, or $null when it is absent or null. A list value stays a list.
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

function ConvertTo-ScoreWeight {
    # A weight as a double: a number type with a finite value of 0 or more. Text, a boolean, a negative number, NaN and an infinity are none ($null).
    [CmdletBinding()]
    [OutputType([System.Nullable[double]])]
    param([AllowNull()][object]$Value)

    $isNumber = ($Value -is [double]) -or ($Value -is [int]) -or ($Value -is [long]) -or ($Value -is [decimal]) -or ($Value -is [single]) -or ($Value -is [int16]) -or ($Value -is [byte])
    if (-not $isNumber) { return $null }
    $number = [double]$Value
    if ([double]::IsNaN($number) -or [double]::IsInfinity($number) -or $number -lt 0.0) { return $null }
    $number
}

function Test-ScoreLabel {
    # A workload label as text: at most 128 characters and no slash (the label of a drill-level row is drill).
    [CmdletBinding()]
    [OutputType([bool])]
    param([AllowNull()][object]$Value)

    $Value -is [string] -and $Value.Length -gt 0 -and $Value.Length -le $script:MaxLabelLength -and -not $Value.Contains('/')
}

function Read-ScoreWeightMap {
    # The weights by module id: a dictionary or an object of finite numbers of 0 or more. Null and absent are an empty map.
    [CmdletBinding()]
    [OutputType([System.Collections.Generic.Dictionary[string, double]])]
    param([AllowNull()][object]$Value)

    $map = [System.Collections.Generic.Dictionary[string, double]]::new([System.StringComparer]::Ordinal)
    if ($null -eq $Value) { return $map }
    if (-not (Test-ScoreRecord -Value $Value)) { throw (Get-ScoreInputError -Message 'Weights is not a dictionary or an object.') }
    $entry = [System.Collections.Generic.List[object]]::new()
    if ($Value -is [System.Collections.IDictionary]) {
        foreach ($key in $Value.Keys) { $entry.Add([pscustomobject]@{ Key = $key; Value = $Value[$key] }) }
    }
    else {
        foreach ($property in $Value.PSObject.Properties) { $entry.Add([pscustomobject]@{ Key = $property.Name; Value = $property.Value }) }
    }
    foreach ($pair in $entry) {
        $weight = ConvertTo-ScoreWeight -Value $pair.Value
        if ($pair.Key -isnot [string] -or $null -eq $weight) { throw (Get-ScoreInputError -Message 'Weights holds a key that is not text or a weight that is not a finite number of 0 or more.') }
        $map[$pair.Key] = $weight
    }
    $map
}

function Get-ScoreItemStage {
    # The stage of a stage result: its member stage, which has to be one of the eight; a scan result (an engine id and no module) has none and counts as stage scan.
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][object]$Item, [Parameter(Mandatory)][string]$Where)

    if (Test-ScoreMember -Record $Item -Name 'stage') {
        $stage = Get-ScoreMember -Record $Item -Name 'stage'
        if ($stage -isnot [string] -or -not $script:StageIndex.ContainsKey($stage)) { throw (Get-ScoreInputError -Message "$Where : the member 'stage' is not one of the eight stages.") }
        return $stage
    }
    if ((Test-ScoreMember -Record $Item -Name 'engine') -and -not (Test-ScoreMember -Record $Item -Name 'module')) { return $script:ScanStage }
    throw (Get-ScoreInputError -Message "$Where : has no member 'stage'.")
}

function Get-ScoreModuleId {
    # The id of the module of a result: module.id, or engine.id for a scan result. $null when the item has none that is text.
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][object]$Item)

    foreach ($holderName in @('module', 'engine')) {
        if (-not (Test-ScoreMember -Record $Item -Name $holderName)) { continue }
        $holder = Get-ScoreMember -Record $Item -Name $holderName
        if (-not (Test-ScoreRecord -Value $holder)) { return $null }
        $id = Get-ScoreMember -Record $holder -Name 'id'
        if ($id -is [string]) { return $id }
        return $null
    }
    $null
}

function Test-ScoreModuleData {
    # Whether an item carries module data (a module or an engine, a coverage or findings); an item that does not is a legacy item.
    [CmdletBinding()]
    [OutputType([bool])]
    param([Parameter(Mandatory)][object]$Item)

    foreach ($name in @('module', 'engine', 'coverage', 'findings')) {
        if (Test-ScoreMember -Record $Item -Name $name) { return $true }
    }
    $false
}

function Get-ScoreModuleFact {
    # What the engine reads of one module result: the gate members when asked, the coverage factor and the score through the two reused helpers (the ScanResultInvalid of either is
    # caught here, in this one place, and thrown as InvalidScoreInput), the state word, whether a gate-blocking finding is present and the finding counts.
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][object]$Item,
        [Parameter(Mandatory)][string]$Stage,
        [Parameter(Mandatory)][string]$Id,
        [Parameter(Mandatory)][string]$Where,
        [Parameter(Mandatory)][bool]$ReadGate
    )

    $mode = ''
    $required = $false
    if ($ReadGate) {
        $mode = Get-ScoreMember -Record $Item -Name 'mode'
        if ($mode -isnot [string] -or -not $script:ModeSet.Contains($mode)) { throw (Get-ScoreInputError -Message "$Where : the member 'mode' is not gate or advisory.") }
        $required = Get-ScoreMember -Record $Item -Name 'required'
        if ($required -isnot [bool]) { throw (Get-ScoreInputError -Message "$Where : the member 'required' is not a Boolean.") }
        if ($required -and [string]::Equals($mode, $script:Mode.Advisory, [System.StringComparison]::Ordinal)) { throw (Get-ScoreInputError -Message "$Where : the member 'required' is true for a module in advisory mode.") }
    }
    $coverage = Get-ScoreMember -Record $Item -Name 'coverage'
    if (-not (Test-ScoreRecord -Value $coverage)) { throw (Get-ScoreInputError -Message "$Where : the member 'coverage' is not an object.") }
    $state = Get-ScoreMember -Record $coverage -Name 'state'
    $findings = Get-ScoreMember -Record $Item -Name 'findings'
    # The helpers read a copy that holds only the members that they use: no shape of record reaches them, and a member is found by its exact name (a generic dictionary has no Contains).
    $coverageCopy = @{ state = $state; fraction = (Get-ScoreMember -Record $coverage -Name 'fraction') }
    $findingCopy = [System.Collections.Generic.List[object]]::new()
    foreach ($finding in @($findings)) {
        if ($null -ne $finding) { $findingCopy.Add(@{ severity = (Get-ScoreMember -Record $finding -Name 'severity') }) }
    }
    $member = 'coverage'
    try {
        $factor = Get-CoverageFactor -Coverage $coverageCopy
        $member = 'findings'
        $score = Get-DerivedEngineScore -Finding $findingCopy.ToArray()
    }
    catch {
        if (-not [string]::Equals($_.FullyQualifiedErrorId, 'ScanResultInvalid', [System.StringComparison]::Ordinal)) { throw }
        throw (Get-ScoreInputError -Message "$Where : the member '$member' is not valid (a coverage state or a fraction, or a finding severity, that the scan-result contract does not name).")
    }
    if ([double]::IsNaN($factor) -or $state -isnot [string]) { throw (Get-ScoreInputError -Message "$Where : the member 'coverage' has no usable state or fraction.") }

    $blocking = $false
    $count = [ordered]@{}
    foreach ($severity in $script:SeverityOrder) { $count[$severity] = 0 }
    foreach ($finding in $findingCopy) {
        $severity = $finding['severity']
        if ($severity -isnot [string] -or -not $count.Contains($severity)) { throw (Get-ScoreInputError -Message "$Where : the member 'findings' holds an item with no usable severity.") }
        $count[$severity]++
        if ($script:BlockingSeverity.Contains($severity)) { $blocking = $true }
    }
    [pscustomobject]@{ Id = $Id; Stage = $Stage; Mode = $mode; Required = $required; State = $state; Coverage = [double]$factor; Score = [double]$score; Blocking = $blocking; Count = $count; Weight = 1.0 }
}

function Read-ScoreStageResult {
    # The stage results: every item is read for its stage and its scores member; an item with module data is read as a module (the stages with a dimension and respond), or, for
    # stage score, as corroboration when its module id is one of the corroboration modules and not at all otherwise; an item without module data is a legacy item and gives no module.
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [AllowNull()][object]$Value,
        [Parameter(Mandatory)][AllowEmptyCollection()][System.Collections.Generic.Dictionary[string, double]]$WeightMap
    )

    if (-not (Test-ScoreList -Value $Value)) { throw (Get-ScoreInputError -Message 'StageResults is not a list.') }
    $module = [System.Collections.Generic.List[object]]::new()
    $corroboration = [System.Collections.Generic.List[object]]::new()
    $ignored = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
    $seen = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
    $index = 0
    foreach ($item in $Value) {
        $index++
        $where = "StageResults item $index"
        if (-not (Test-ScoreRecord -Value $item)) { throw (Get-ScoreInputError -Message "$where is not an object or a dictionary.") }
        $stage = Get-ScoreItemStage -Item $item -Where $where
        $hasScores = Test-ScoreMember -Record $item -Name 'scores'
        if ($hasScores) { [void]$ignored.Add($stage) }
        if (-not (Test-ScoreModuleData -Item $item)) {
            if (-not $hasScores) { throw (Get-ScoreInputError -Message "$where : has neither module data nor a scores member.") }
            continue
        }
        $id = Get-ScoreModuleId -Item $item
        $isScoreStage = [string]::Equals($stage, $script:ScoreStage, [System.StringComparison]::Ordinal)
        $isCorroboration = $isScoreStage -and $null -ne $id -and $script:CorroborationModule.Contains($id)
        if ($isScoreStage -and -not $isCorroboration) { continue }
        if ($null -eq $id -or $id -cnotmatch $script:ModuleIdPattern) { throw (Get-ScoreInputError -Message "$where : the member 'module.id' is not a module id.") }
        if (-not $seen.Add($id)) { throw (Get-ScoreInputError -Message "$where : repeats the module id of an earlier item.") }
        $fact = Get-ScoreModuleFact -Item $item -Stage $stage -Id $id -Where $where -ReadGate (-not $isCorroboration)
        if ($WeightMap.ContainsKey($id)) { $fact.Weight = $WeightMap[$id] }
        if ($isCorroboration) { $corroboration.Add($fact) } else { $module.Add($fact) }
    }
    [pscustomobject]@{ Module = $module; Corroboration = $corroboration; Ignored = $ignored; Seen = $seen }
}

function Read-ScoreRecommended {
    # The recommended modules that did not run: rows {stage, module, weight}. A row for a module that also has a result, and a module named twice, are refused.
    [CmdletBinding()]
    [OutputType([System.Collections.Generic.List[object]])]
    param(
        [AllowNull()][object]$Value,
        [Parameter(Mandatory)][AllowEmptyCollection()][System.Collections.Generic.Dictionary[string, double]]$WeightMap,
        [Parameter(Mandatory)][AllowEmptyCollection()][System.Collections.Generic.HashSet[string]]$Seen
    )

    $row = [System.Collections.Generic.List[object]]::new()
    if ($null -eq $Value) { return , $row }
    if (-not (Test-ScoreList -Value $Value)) { throw (Get-ScoreInputError -Message 'Recommended is not a list.') }
    $named = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
    $index = 0
    foreach ($item in $Value) {
        $index++
        $where = "Recommended item $index"
        if (-not (Test-ScoreRecord -Value $item)) { throw (Get-ScoreInputError -Message "$where is not an object or a dictionary.") }
        $stage = Get-ScoreMember -Record $item -Name 'stage'
        if ($stage -isnot [string] -or -not $script:StageIndex.ContainsKey($stage)) { throw (Get-ScoreInputError -Message "$where : the member 'stage' is not one of the eight stages.") }
        $id = Get-ScoreMember -Record $item -Name 'module'
        if ($id -isnot [string] -or $id -cnotmatch $script:ModuleIdPattern) { throw (Get-ScoreInputError -Message "$where : the member 'module' is not a module id.") }
        if ($Seen.Contains($id)) { throw (Get-ScoreInputError -Message "$where : names a module that also has a result.") }
        if (-not $named.Add($id)) { throw (Get-ScoreInputError -Message "$where : repeats the module of an earlier item.") }
        $weight = 1.0
        if ($WeightMap.ContainsKey($id)) { $weight = $WeightMap[$id] }
        if (Test-ScoreMember -Record $item -Name 'weight') {
            $given = ConvertTo-ScoreWeight -Value (Get-ScoreMember -Record $item -Name 'weight')
            if ($null -eq $given) { throw (Get-ScoreInputError -Message "$where : the member 'weight' is not a finite number of 0 or more.") }
            $weight = [double]$given
        }
        $row.Add([pscustomobject]@{ Stage = $stage; Id = $id; Weight = $weight })
    }
    , $row
}

function Read-ScoreTarget {
    # The target rows: one pair (workload, metric) for each metric of a row whose value is not null, sorted by workload and then metric. An absent, null or empty workload is drill.
    [CmdletBinding()]
    [OutputType([System.Collections.Generic.List[object]])]
    param([AllowNull()][object]$Value)

    if (-not (Test-ScoreList -Value $Value)) { throw (Get-ScoreInputError -Message 'Targets is not a list.') }
    $pair = [System.Collections.Generic.List[object]]::new()
    $seen = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
    $index = 0
    foreach ($row in $Value) {
        $index++
        $where = "Targets item $index"
        if (-not (Test-ScoreRecord -Value $row)) { throw (Get-ScoreInputError -Message "$where is not an object or a dictionary.") }
        $label = Get-ScoreMember -Record $row -Name 'workload'
        if ($null -eq $label -or ($label -is [string] -and $label.Length -eq 0)) { $label = $script:DrillLabel }
        elseif (-not (Test-ScoreLabel -Value $label)) { throw (Get-ScoreInputError -Message "$where : the member 'workload' is not a label (text of at most 128 characters without a slash).") }
        foreach ($metric in @($script:Metric.Rpo, $script:Metric.Rto)) {
            if ($null -eq (Get-ScoreMember -Record $row -Name $metric)) { continue }
            if (-not $seen.Add("$label/$metric")) { throw (Get-ScoreInputError -Message "$where : repeats a workload and metric pair of an earlier item.") }
            $pair.Add([pscustomobject]@{ Workload = $label; Metric = $metric })
        }
    }
    $pair.Sort($script:CompareTarget)
    , $pair
}

function Read-ScoreComparison {
    # The comparison rows of the measured-recovery object by workload and metric (ordinal): the verdict and, for unknown, the reason, both as written. Null is an empty map.
    [CmdletBinding()]
    [OutputType([System.Collections.Generic.Dictionary[string, object]])]
    param([AllowNull()][object]$Measurements)

    $map = [System.Collections.Generic.Dictionary[string, object]]::new([System.StringComparer]::Ordinal)
    if ($null -eq $Measurements) { return $map }
    if (-not (Test-ScoreRecord -Value $Measurements)) { throw (Get-ScoreInputError -Message 'Measurements is not an object or a dictionary.') }
    $rows = Get-ScoreMember -Record $Measurements -Name 'comparison'
    if (-not (Test-ScoreList -Value $rows)) { throw (Get-ScoreInputError -Message "Measurements : the member 'comparison' is not a list.") }
    $index = 0
    foreach ($row in $rows) {
        $index++
        $where = "Measurements comparison item $index"
        if (-not (Test-ScoreRecord -Value $row)) { throw (Get-ScoreInputError -Message "$where is not an object or a dictionary.") }
        $workload = Get-ScoreMember -Record $row -Name 'workload'
        $metric = Get-ScoreMember -Record $row -Name 'metric'
        $verdict = Get-ScoreMember -Record $row -Name 'verdict'
        $reason = Get-ScoreMember -Record $row -Name 'reason'
        if (-not (Test-ScoreLabel -Value $workload)) { throw (Get-ScoreInputError -Message "$where : the member 'workload' is not a label.") }
        if ($metric -isnot [string] -or -not $script:MetricSet.Contains($metric)) { throw (Get-ScoreInputError -Message "$where : the member 'metric' is not rto or rpo.") }
        if ($verdict -isnot [string] -or -not $script:VerdictSet.Contains($verdict)) { throw (Get-ScoreInputError -Message "$where : the member 'verdict' is not met, missed or unknown.") }
        if ([string]::Equals($verdict, $script:Verdict.Unknown, [System.StringComparison]::Ordinal) -and ($reason -isnot [string] -or -not $script:ComparisonReason.Contains($reason))) {
            throw (Get-ScoreInputError -Message "$where : the member 'reason' of an unknown row is not one of the reasons of the measured-recovery contract.")
        }
        if (-not $map.TryAdd("$workload/$metric", [pscustomobject]@{ Verdict = $verdict; Reason = $reason })) { throw (Get-ScoreInputError -Message "$where : repeats the workload and metric of an earlier item.") }
    }
    $map
}

function Read-ScoreGate {
    # The stages whose gate reported failure: a list of stage names; a repeat collapses and an unknown name is refused.
    [CmdletBinding()]
    [OutputType([System.Collections.Generic.HashSet[string]])]
    param([AllowNull()][object]$Value)

    $set = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
    if ($null -eq $Value) { return , $set }
    if (-not (Test-ScoreList -Value $Value)) { throw (Get-ScoreInputError -Message 'Gates is not a list.') }
    $index = 0
    foreach ($name in $Value) {
        $index++
        if ($name -isnot [string] -or -not $script:StageIndex.ContainsKey($name)) { throw (Get-ScoreInputError -Message "Gates item $index : is not one of the eight stage names.") }
        [void]$set.Add($name)
    }
    , $set
}

# ---- the computation ----

function Format-ScoreReason {
    # A reason code from its template: each <name> placeholder, from the left, takes the next value. A value is never searched for placeholders.
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][string]$Template, [Parameter(Mandatory)][string[]]$Value)

    $builder = [System.Text.StringBuilder]::new()
    $position = 0
    $next = 0
    while ($true) {
        $open = $Template.IndexOf('<', $position, [System.StringComparison]::Ordinal)
        if ($open -lt 0) { [void]$builder.Append($Template.Substring($position)); break }
        $close = $Template.IndexOf('>', $open, [System.StringComparison]::Ordinal)
        [void]$builder.Append($Template.Substring($position, $open - $position)).Append($Value[$next])
        $next++
        $position = $close + 1
    }
    $builder.ToString()
}

function Get-ScoreComponentSet {
    # The components of every dimension: the modules that ran and the recommended modules that did not, by stage order and module id, then the target components by workload and
    # metric. A module is in D (included) unless it is not-applicable or its weight is 0; a recommended module that did not run is in D unless its weight is 0 and has coverage 0 and
    # score 0. The verdict of a target comes from the comparison row, and a missing row is unknown (not-measured). The reasons of the targets go into the lists of -Reason.
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][pscustomobject]$StageRead,
        [Parameter(Mandatory)][AllowEmptyCollection()][System.Collections.Generic.List[object]]$RecommendedRow,
        [Parameter(Mandatory)][AllowEmptyCollection()][System.Collections.Generic.List[object]]$TargetPair,
        [Parameter(Mandatory)][AllowEmptyCollection()][System.Collections.Generic.Dictionary[string, object]]$Comparison,
        [Parameter(Mandatory)][pscustomobject]$Reason
    )

    $component = [System.Collections.Generic.Dictionary[string, System.Collections.Generic.List[object]]]::new([System.StringComparer]::Ordinal)
    foreach ($name in $script:DimensionOrder) { $component.Add($name, [System.Collections.Generic.List[object]]::new()) }
    foreach ($fact in $StageRead.Module) {
        if (-not $script:StageDimension.ContainsKey($fact.Stage)) { continue }
        $included = (-not [string]::Equals($fact.State, $script:State.NotApplicable, [System.StringComparison]::Ordinal)) -and ($fact.Weight -gt 0.0)
        $component[$script:StageDimension[$fact.Stage]].Add([pscustomobject]@{
                Kind = $script:ComponentKind.Module; Id = $fact.Id; Stage = $fact.Stage; StageIndex = $script:StageIndex[$fact.Stage]
                Weight = $fact.Weight; Coverage = $fact.Coverage; Score = $fact.Score; Included = $included; State = $fact.State
            })
    }
    foreach ($row in $RecommendedRow) {
        if (-not $script:StageDimension.ContainsKey($row.Stage)) { continue }
        $included = $row.Weight -gt 0.0
        $component[$script:StageDimension[$row.Stage]].Add([pscustomobject]@{
                Kind = $script:ComponentKind.Recommended; Id = $row.Id; Stage = $row.Stage; StageIndex = $script:StageIndex[$row.Stage]
                Weight = $row.Weight; Coverage = 0.0; Score = 0.0; Included = $included; State = ''
            })
    }
    foreach ($name in $script:DimensionOrder) { $component[$name].Sort($script:CompareComponent) }

    $anyMissed = $false
    foreach ($pair in $TargetPair) {
        $key = "$($pair.Workload)/$($pair.Metric)"
        $verdict = $script:Verdict.Unknown
        $unknownReason = $script:NotMeasured
        if ($Comparison.ContainsKey($key)) {
            $verdict = $Comparison[$key].Verdict
            if ([string]::Equals($verdict, $script:Verdict.Unknown, [System.StringComparison]::Ordinal)) { $unknownReason = $Comparison[$key].Reason }
        }
        $factor = $script:VerdictFactor[$verdict]
        $component[$script:Dimension.Recovery].Add([pscustomobject]@{
                Kind = $script:ComponentKind.Target; Id = "$($pair.Workload):$($pair.Metric)"; Stage = $null; StageIndex = $script:StageOrder.Length
                Weight = $script:TargetWeight; Coverage = $factor[0]; Score = $factor[1]; Included = $true; State = ''
            })
        if ([string]::Equals($verdict, $script:Verdict.Missed, [System.StringComparison]::Ordinal)) {
            $anyMissed = $true
            $Reason.Fail.Add((Format-ScoreReason -Template $script:ReasonTemplate.TargetMissed -Value @($pair.Workload, $pair.Metric)))
        }
        elseif ([string]::Equals($verdict, $script:Verdict.Unknown, [System.StringComparison]::Ordinal)) {
            $Reason.Partial.Add((Format-ScoreReason -Template $script:ReasonTemplate.TargetUnknown -Value @($pair.Workload, $pair.Metric, $unknownReason)))
        }
    }
    [pscustomobject]@{ Component = $component; AnyMissed = $anyMissed }
}

function Get-ScoreDimensionSum {
    # The sums of one dimension over the components in D, in the order of the list: the sum of weight x coverage x score, the sum of the weights and how many components are in D.
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([Parameter(Mandatory)][AllowEmptyCollection()][System.Collections.Generic.List[object]]$Component)

    $numerator = 0.0
    $denominator = 0.0
    $count = 0
    foreach ($item in $Component) {
        if (-not $item.Included) { continue }
        $count++
        $denominator += $item.Weight
        $numerator += $item.Weight * $item.Coverage * $item.Score
    }
    [pscustomobject]@{ Numerator = $numerator; Denominator = $denominator; Count = $count }
}

function Get-ScoreDimensionValue {
    # The value of each dimension: sum(w x c x s) / sum(w) over D (an empty D is 0 and a reason), the cap of recoveryHealth when any verdict is missed, then the rounding to 4 decimals.
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][AllowEmptyCollection()][System.Collections.Generic.Dictionary[string, System.Collections.Generic.List[object]]]$Component,
        [Parameter(Mandatory)][bool]$AnyMissed,
        [Parameter(Mandatory)][pscustomobject]$Reason
    )

    $value = [System.Collections.Generic.Dictionary[string, double]]::new([System.StringComparer]::Ordinal)
    $capped = [System.Collections.Generic.Dictionary[string, bool]]::new([System.StringComparer]::Ordinal)
    foreach ($name in $script:DimensionOrder) {
        $sum = Get-ScoreDimensionSum -Component $Component[$name]
        $uncapped = 0.0
        if ($sum.Count -eq 0) { $Reason.Partial.Add((Format-ScoreReason -Template $script:ReasonTemplate.EmptyDimension -Value $name)) }
        elseif ([double]::IsInfinity($sum.Denominator) -or [double]::IsInfinity($sum.Numerator)) { throw (Get-ScoreInputError -Message 'Weights are too large to add up.') }
        else { $uncapped = $sum.Numerator / $sum.Denominator }
        $capApplied = $AnyMissed -and [string]::Equals($name, $script:Dimension.Recovery, [System.StringComparison]::Ordinal) -and ($uncapped -gt $script:RecoveryCap)
        $final = if ($capApplied) { $script:RecoveryCap } else { $uncapped }
        $value[$name] = [math]::Round($final, $script:DimensionDecimals, $script:Rounding)
        $capped[$name] = $capApplied
    }
    [pscustomobject]@{ Value = $value; Capped = $capped }
}

function Get-ScoreOverall {
    # The expression of Get-ConfidenceScore over the four rounded dimension values, in the order data, infra, recovery, security.
    [CmdletBinding()]
    [OutputType([double])]
    param([Parameter(Mandatory)][System.Collections.Generic.Dictionary[string, double]]$Value)

    $overall = 0.0
    foreach ($name in $script:DimensionOrder) { $overall += $Value[$name] * $script:DimensionWeight[$name] }
    [math]::Round($overall * 100, $script:OverallDecimals, $script:Rounding)
}

function Add-ScoreGateReason {
    # The gate rules of Get-StageGateOutcome over the results of every stage but score: a gate-mode module with a high or critical finding, and a gate-mode required module that is
    # partial, skipped or unavailable. A not-applicable module and an advisory module never block, and the weight is irrelevant. A failed stage gate of the caller fails the drill too.
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][pscustomobject]$StageRead,
        [Parameter(Mandatory)][AllowEmptyCollection()][System.Collections.Generic.HashSet[string]]$GateStage,
        [Parameter(Mandatory)][pscustomobject]$Reason
    )

    foreach ($fact in $StageRead.Module) {
        if (-not [string]::Equals($fact.Mode, $script:Mode.Gate, [System.StringComparison]::Ordinal)) { continue }
        if ($fact.Blocking) { $Reason.Fail.Add((Format-ScoreReason -Template $script:ReasonTemplate.GateFinding -Value $fact.Id)) }
        if ($fact.Required -and $script:IncompleteState.Contains($fact.State)) { $Reason.Fail.Add((Format-ScoreReason -Template $script:ReasonTemplate.RequiredIncomplete -Value $fact.Id)) }
    }
    foreach ($stage in $GateStage) { $Reason.Fail.Add((Format-ScoreReason -Template $script:ReasonTemplate.StageGateFailed -Value $stage)) }
}

function Add-ScoreComponentReason {
    # A module in D that ran without full coverage is incomplete, and a recommended module that did not run is recommended-not-run.
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][AllowEmptyCollection()][System.Collections.Generic.Dictionary[string, System.Collections.Generic.List[object]]]$Component,
        [Parameter(Mandatory)][pscustomobject]$Reason
    )

    foreach ($name in $script:DimensionOrder) {
        foreach ($item in $Component[$name]) {
            if (-not $item.Included) { continue }
            if ([string]::Equals($item.Kind, $script:ComponentKind.Recommended, [System.StringComparison]::Ordinal)) {
                $Reason.Partial.Add((Format-ScoreReason -Template $script:ReasonTemplate.RecommendedNotRun -Value $item.Id))
            }
            elseif ([string]::Equals($item.Kind, $script:ComponentKind.Module, [System.StringComparison]::Ordinal) -and -not [string]::Equals($item.State, $script:State.Complete, [System.StringComparison]::Ordinal)) {
                $Reason.Partial.Add((Format-ScoreReason -Template $script:ReasonTemplate.Incomplete -Value $item.Id))
            }
        }
    }
}

function Get-ScoreReasonList {
    # The reasons: distinct, sorted ordinally over the whole code, the first 25 and, when more were produced, one entry that counts the rest.
    [CmdletBinding()]
    [OutputType([string[]])]
    param([Parameter(Mandatory)][pscustomobject]$Reason)

    $distinct = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
    foreach ($list in @($Reason.Fail, $Reason.Partial, $Reason.Other)) { foreach ($code in $list) { [void]$distinct.Add($code) } }
    $text = [string[]]@($distinct)
    [array]::Sort($text, [System.StringComparer]::Ordinal)
    $output = [System.Collections.Generic.List[string]]::new()
    for ($position = 0; $position -lt $text.Length -and $position -lt $script:ReasonLimit; $position++) { $output.Add($text[$position]) }
    if ($text.Length -gt $script:ReasonLimit) { $output.Add((Format-ScoreReason -Template $script:TruncatedTemplate -Value ([string]($text.Length - $script:ReasonLimit)))) }
    , $output.ToArray()
}

function ConvertTo-ScoreComponentOutput {
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([Parameter(Mandatory)][object]$Component)

    $output = [ordered]@{ kind = $Component.Kind; id = $Component.Id }
    if ($null -ne $Component.Stage) { $output['stage'] = $Component.Stage }
    $output['weight'] = $Component.Weight
    $output['coverage'] = $Component.Coverage
    $output['score'] = $Component.Score
    $output['included'] = $Component.Included
    [pscustomobject]$output
}

function Get-ScoreV2 {
    <#
    .SYNOPSIS
        The ScoreV2 result of a drill (the score-v2-result contract, definition 2.0): four dimensions, the overall, the grade, the verdict and the reasons.

    .DESCRIPTION
        -StageResults is a list of stage-module results (a scan result, with an engine id and no stage, counts as stage scan; an item with a stage and a scores member and no module data is a
        legacy item and gives its dimension no module). The scores member of any item is never read and is listed as ignored:self-reported-scores:<stage>. -Measurements is the measured-recovery
        object or $null; -Targets is a list of rows {workload, rto, rpo} of which only the null-ness of rto and rpo is read (an absent, null or empty workload is drill). -Recommended
        is a list of rows {stage, module, weight} for the recommended modules that did not run, -Weights a map of module id to weight (default 1) and -Gates a list of stage names whose
        gate reported failure.

        The result has scoreVersion, overall, grade, pass (the overall is at least 70), overallResult (pass, partial or fail; never error), the four dimension values, the dimensions with
        their components, caps, reasons and corroboration. Invalid input is InvalidScoreInput.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][AllowNull()][AllowEmptyCollection()][object]$StageResults,
        [Parameter(Mandatory)][AllowNull()][object]$Measurements,
        [Parameter(Mandatory)][AllowNull()][AllowEmptyCollection()][object]$Targets,
        [AllowNull()][AllowEmptyCollection()][object]$Recommended,
        [AllowNull()][object]$Weights,
        [AllowNull()][AllowEmptyCollection()][object]$Gates
    )

    $weightMap = Read-ScoreWeightMap -Value $Weights
    $stageRead = Read-ScoreStageResult -Value $StageResults -WeightMap $weightMap
    $recommendedRow = Read-ScoreRecommended -Value $Recommended -WeightMap $weightMap -Seen $stageRead.Seen
    $targetPair = Read-ScoreTarget -Value $Targets
    $comparison = Read-ScoreComparison -Measurements $Measurements
    $gateStage = Read-ScoreGate -Value $Gates

    $reason = [pscustomobject]@{ Fail = [System.Collections.Generic.List[string]]::new(); Partial = [System.Collections.Generic.List[string]]::new(); Other = [System.Collections.Generic.List[string]]::new() }
    foreach ($stage in $stageRead.Ignored) { $reason.Other.Add((Format-ScoreReason -Template $script:ReasonTemplate.Ignored -Value $stage)) }
    $set = Get-ScoreComponentSet -StageRead $stageRead -RecommendedRow $recommendedRow -TargetPair $targetPair -Comparison $comparison -Reason $reason
    $dimension = Get-ScoreDimensionValue -Component $set.Component -AnyMissed $set.AnyMissed -Reason $reason
    $overall = Get-ScoreOverall -Value $dimension.Value
    $grade = $null
    foreach ($step in $script:Grade) {
        if ($overall -ge $step.From) { $grade = $step.Name; break }
    }
    $pass = $overall -ge $script:PassThreshold
    if (-not $pass) { $reason.Fail.Add($script:ReasonTemplate.BelowThreshold) }
    Add-ScoreComponentReason -Component $set.Component -Reason $reason
    Add-ScoreGateReason -StageRead $stageRead -GateStage $gateStage -Reason $reason

    $overallResult = $script:Overall.Pass
    if ($reason.Fail.Count -gt 0) { $overallResult = $script:Overall.Fail }
    elseif ($reason.Partial.Count -gt 0) { $overallResult = $script:Overall.Partial }

    $dimensionOutput = [System.Collections.Generic.List[object]]::new()
    foreach ($name in $script:DimensionOrder) {
        $dimensionOutput.Add([pscustomobject][ordered]@{
                name       = $name
                weight     = $script:DimensionWeight[$name]
                value      = $dimension.Value[$name]
                capped     = $dimension.Capped[$name]
                components = [object[]]@($set.Component[$name] | ForEach-Object { ConvertTo-ScoreComponentOutput -Component $_ })
            })
    }
    $capOutput = [System.Collections.Generic.List[object]]::new()
    if ($set.AnyMissed) { $capOutput.Add([pscustomobject][ordered]@{ dimension = $script:Dimension.Recovery; cap = $script:RecoveryCap; applied = $dimension.Capped[$script:Dimension.Recovery] }) }
    $stageRead.Corroboration.Sort($script:CompareById)
    $corroborationOutput = [System.Collections.Generic.List[object]]::new()
    foreach ($fact in $stageRead.Corroboration) {
        $corroborationOutput.Add([pscustomobject][ordered]@{ module = $fact.Id; coverage = $fact.State; findingCounts = [pscustomobject]$fact.Count })
    }

    [pscustomobject][ordered]@{
        scoreVersion   = $script:ScoreVersion
        overall        = $overall
        grade          = $grade
        pass           = $pass
        overallResult  = $overallResult
        dataHealth     = $dimension.Value[$script:Dimension.Data]
        infraHealth    = $dimension.Value[$script:Dimension.Infra]
        recoveryHealth = $dimension.Value[$script:Dimension.Recovery]
        securityHealth = $dimension.Value[$script:Dimension.Security]
        dimensions     = $dimensionOutput.ToArray()
        caps           = $capOutput.ToArray()
        reasons        = Get-ScoreReasonList -Reason $reason
        corroboration  = $corroborationOutput.ToArray()
    }
}

Export-ModuleMember -Function Get-ScoreV2
