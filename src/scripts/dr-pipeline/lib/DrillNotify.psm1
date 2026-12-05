#Requires -Version 7.4

<#
.SYNOPSIS
    The drill notifications of the drill-lifecycle group: the regression of a drill against its earlier drills, the wiring check of the action group and the five alert
    rules, the read of both listings and the writer of the drill.regressed event.

.DESCRIPTION
    Get-DrillRegression is pure. It compares the score and the overall result of the current drill with the median of the last five completed drills of the same
    schedule and answers one of four states: regressed, stable, insufficient-history (fewer than three earlier drills: never an alert) or unknown (the current drill
    has no readable score, or no readable overall result, and its verdict did not fall from pass). A fall of at least -Points (default 10) in score, or a baseline
    verdict of pass that the current verdict falls below, is regressed. The verdicts are ordinal: pass is above partial, partial above fail, fail above error. The
    median of an even count is the lower of the two middle values (a choice that the tests pin). An earlier drill counts only when it has a
    readable overall result, a numeric score from 0 to 100 and a completion time that ConvertTo-TagInstantText reads; the current drill itself (the same run id) and
    the drills of another schedule never count. Scores are compared as decimals, so a drop of exactly -Points is never lost to floating point. Get-DrillRegressionBound
    reads the bound that a job was given (the environment variable FORGE_REGRESSION_POINTS, default 10, a whole number from 1 to 100) for the caller to pass as -Points.

    Write-DrillRegression writes the result of a regressed drill as one drill.regressed lifecycle event through Write-LifecycleEvent (severity warning), with ids and
    numbers only; nothing is written for any other state. The extension members it writes are the one list Get-DrillRegressionEventMember returns.

    Test-NotificationWiring is pure. It is fed the action group listing and the scheduled query rule listing of a subscription (the items of the value list of the REST
    list answers, or the answers themselves) and checks the notification path of the five Forge alert rules: every rule is deployed, enabled and lists an action group
    that the listing shows; no action group of those rules holds an itsmReceivers entry (the legacy connector), a webhook receiver that does not use Microsoft Entra
    authentication (useAadAuth not true), or no receiver at all (a warning: no one will be told). Logic App and secure webhook receivers are fine. Every problem is a
    check with an id, an outcome (fail or warn), the problem and the fix; no name of a receiver or of an action group, no address and no URI is ever written into
    a check, so no output of the check can leak one.

    Get-NotificationListing reads the two listings of a subscription (Reader) through Invoke-ScanAzRest at the api-versions of Get-DrillApiVersion.

    Reasons and states carry no resource name beyond the five rule names. The module is ASCII.
#>

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

Import-Module (Join-Path $PSScriptRoot 'DrillLifecycle.Common.psm1')
Import-Module (Join-Path $PSScriptRoot 'ScanEngine.Common.psm1')

# ---- constants ----

# The five alert rules that notifications.bicep creates, in their order.
$script:RuleName = @('forge-drill-failed', 'forge-drill-regressed', 'forge-sweep-leftover', 'forge-schedule-skipped', 'forge-scheduler-silent')

$script:RegressionDefaultPoints = 10
$script:RegressionPointsVariable = 'FORGE_REGRESSION_POINTS'
$script:RegressionPointsMinimum = 1
$script:RegressionPointsMaximum = 100
$script:RegressionMinimumHistory = 3
$script:RegressionWindow = 5
$script:ScoreMinimum = [decimal]0
$script:ScoreMaximum = [decimal]100
$script:GuidPattern = '^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}\z'

# The verdicts of a drill as an ordinal: a higher number is a better verdict.
$script:VerdictRank = [System.Collections.Generic.Dictionary[string, int]]::new([System.StringComparer]::Ordinal)
$script:VerdictRank['pass'] = 3
$script:VerdictRank['partial'] = 2
$script:VerdictRank['fail'] = 1
$script:VerdictRank['error'] = 0
$script:PassRank = 3

# The extension members of the drill.regressed event that this module writes (the event schema requires runId only; scheduleId is optional).
$script:RegressionEventMember = @('baseline', 'current', 'drop', 'points', 'baselineOverall', 'overall', 'basis')

$script:ReceiversSuffix = 'Receivers'
$script:ItsmReceivers = 'itsmReceivers'
$script:WebhookReceivers = 'webhookReceivers'

# ---- shared readers ----

function Get-NotifyMember {
    # The member Name of a dictionary or an object, compared ordinally; $null when there is none (StrictMode throws on an absent property). A list comes back whole.
    [CmdletBinding()]
    param([AllowNull()][object]$InputObject, [Parameter(Mandatory)][string]$Name)

    if ($null -eq $InputObject -or $InputObject -is [string] -or $InputObject -is [System.ValueType]) { return $null }
    if ($InputObject -is [System.Collections.IDictionary]) {
        foreach ($key in $InputObject.Keys) {
            if ($key -is [string] -and [string]::Equals($key, $Name, [System.StringComparison]::Ordinal)) { return , $InputObject[$key] }
        }
        return $null
    }
    foreach ($property in $InputObject.PSObject.Properties) {
        if ([string]::Equals($property.Name, $Name, [System.StringComparison]::Ordinal)) { return , $property.Value }
    }
    $null
}

function Get-NotifyMemberName {
    # The member names of a dictionary or an object, as strings.
    [CmdletBinding()]
    param([AllowNull()][object]$InputObject)

    if ($null -eq $InputObject -or $InputObject -is [string] -or $InputObject -is [System.ValueType]) { return , [string[]]@() }
    if ($InputObject -is [System.Collections.IDictionary]) { return , [string[]]@($InputObject.Keys | Where-Object { $_ -is [string] }) }
    , [string[]]@($InputObject.PSObject.Properties | ForEach-Object { $_.Name })
}

function Get-NotifyList {
    # The items of a value that should be a list: none for $null, the items of a list, one item for a single object or a string.
    [CmdletBinding()]
    param([AllowNull()][object]$Value)

    if ($null -eq $Value) { return , [object[]]@() }
    if ($Value -is [string] -or $Value -is [System.Collections.IDictionary] -or $Value -is [System.Management.Automation.PSCustomObject] -or $Value -isnot [System.Collections.IEnumerable]) {
        return , [object[]]@($Value)
    }
    $items = [System.Collections.Generic.List[object]]::new()
    foreach ($item in $Value) { $items.Add($item) }
    , $items.ToArray()
}

function Expand-NotifyListing {
    # The items of a listing: an item that is a list answer (it has a value list and no properties) is replaced by the items of its value list.
    [CmdletBinding()]
    param([AllowNull()][object]$Value)

    $items = [System.Collections.Generic.List[object]]::new()
    $entries = Get-NotifyList -Value $Value
    foreach ($entry in $entries) {
        if ($null -eq $entry) { continue }
        $inner = Get-NotifyMember -InputObject $entry -Name 'value'
        $isAnswer = $null -ne $inner -and $inner -is [System.Collections.IEnumerable] -and $inner -isnot [string] -and $inner -isnot [System.Collections.IDictionary] -and
        $inner -isnot [System.Management.Automation.PSCustomObject] -and $null -eq (Get-NotifyMember -InputObject $entry -Name 'properties')
        if ($isAnswer) {
            foreach ($item in $inner) { if ($null -ne $item) { $items.Add($item) } }
        }
        else { $items.Add($entry) }
    }
    , $items.ToArray()
}

function ConvertTo-ScoreNumber {
    # A score as a decimal from 0 to 100, or $null: only a number type counts (not a string, a boolean or a character), it must be finite and in range.
    [CmdletBinding()]
    param([AllowNull()][object]$Value)

    if ($null -eq $Value -or $Value -is [bool] -or $Value -is [char] -or $Value -isnot [System.ValueType]) { return $null }
    if ($Value -isnot [decimal] -and -not $Value.GetType().IsPrimitive) { return $null }
    if ($Value -is [double] -or $Value -is [single]) {
        if (-not [double]::IsFinite([double]$Value)) { return $null }
        if ([double]$Value -lt 0.0 -or [double]$Value -gt 100.0) { return $null }
    }
    $number = [decimal]$Value
    if ($number -lt $script:ScoreMinimum -or $number -gt $script:ScoreMaximum) { return $null }
    $number
}

function ConvertTo-VerdictRank {
    # The rank of a verdict word (pass, partial, fail, error: exactly, in lower case), or $null.
    [CmdletBinding()]
    param([AllowNull()][object]$Value)

    $rank = 0
    if ($Value -is [string] -and $script:VerdictRank.TryGetValue($Value, [ref]$rank)) { return $rank }
    $null
}

function Get-LowerMedian {
    # The median of a list of decimals; an even count gives the lower of the two middle values.
    [CmdletBinding()]
    [OutputType([decimal])]
    param([Parameter(Mandatory)][decimal[]]$Value)

    $sorted = [decimal[]]$Value.Clone()
    [System.Array]::Sort($sorted)
    $sorted[($sorted.Length - 1) -shr 1]
}

# ---- the regression ----

function Get-DrillRegressionEventMember {
    <#
    .SYNOPSIS
        The extension members that Write-DrillRegression puts on a drill.regressed event, in the order it writes them.
    #>
    [CmdletBinding()]
    [OutputType([string[]])]
    param()

    [string[]]$script:RegressionEventMember
}

function Get-DrillRegressionBound {
    <#
    .SYNOPSIS
        The regression bound in points that a job was given: the job parameter regressionPoints of the lifecycle template, which reaches the job as FORGE_REGRESSION_POINTS.

    .DESCRIPTION
        -Value defaults to the environment variable. A value that is not set, empty or blank gives the default of 10. Otherwise the value must be a whole number from 1 to
        100 written with ASCII digits only (no sign, no space, no decimal point): anything else stops with ArgumentOutOfRangeException, and its message never holds
        the value. Pass the answer to Get-DrillRegression -Points; the bound of that parameter is the same 1 to 100.
    #>
    [CmdletBinding()]
    [OutputType([int])]
    param([AllowNull()][AllowEmptyString()][string]$Value = [System.Environment]::GetEnvironmentVariable($script:RegressionPointsVariable))

    if ([string]::IsNullOrWhiteSpace($Value)) { return $script:RegressionDefaultPoints }
    $points = 0
    $parsed = [int]::TryParse($Value, [System.Globalization.NumberStyles]::None, [System.Globalization.CultureInfo]::InvariantCulture, [ref]$points)
    if (-not $parsed -or $points -lt $script:RegressionPointsMinimum -or $points -gt $script:RegressionPointsMaximum) {
        throw [System.ArgumentOutOfRangeException]::new('Value', "$($script:RegressionPointsVariable) must be a whole number from $($script:RegressionPointsMinimum) to $($script:RegressionPointsMaximum), written with digits only.")
    }
    $points
}

function Get-DrillRegression {
    <#
    .SYNOPSIS
        Whether the current drill is worse than the median of the last five completed drills of its schedule. Pure.

    .DESCRIPTION
        -History is a list of earlier drills, each with runId, scheduleId, overall, score and completedUtc (the members of a drill.completed event and the time of its line).
        -Current is the drill that has just completed (runId, scheduleId, overall, score). -Points is the fall in score, from 1 to 100, that counts as a regression
        (default 10). The answer has the members State (regressed, stable, insufficient-history or unknown), Reason, RunId, ScheduleId, Baseline (the median score),
        Current (the score), Drop (Baseline minus Current), Points, BaselineOverall (the median verdict), Overall (the current verdict) and HistoryCount (the earlier
        drills that counted). A member that cannot be known is $null.

        Which earlier drills count: those of the same schedule (when the current drill names one, an item with another schedule or none does not count), not the
        current run itself, with a verdict word, a numeric score from 0 to 100 and a completion time that ConvertTo-TagInstantText reads. They are ordered by their
        completion time, newest first (a tie by run id, ordinally), and the first five are the baseline. Fewer than three is insufficient-history, never an alert.

        The baseline verdict is the lower median of the verdict ranks of the same five. Regressed means: Baseline minus Current is at least Points (basis score), or the
        baseline verdict is pass and the current verdict is worse (basis verdict), or both (basis both). A current drill with no readable verdict is unknown. A
        current drill with no numeric score is unknown, unless its verdict fell from a baseline of pass: that is regressed with the basis verdict.

        Reasons: score-drop, verdict-drop, score-and-verdict-drop (regressed); within-bound (stable); fewer-than-three (insufficient-history); current-missing, overall-missing,
        score-missing (unknown).
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][AllowNull()][AllowEmptyCollection()][object[]]$History,
        [Parameter(Mandatory)][AllowNull()][object]$Current,
        [ValidateRange(1, 100)][int]$Points = $script:RegressionDefaultPoints
    )

    $answer = [ordered]@{
        State           = 'unknown'
        Reason          = $null
        RunId           = $null
        ScheduleId      = $null
        Baseline        = $null
        Current         = $null
        Drop            = $null
        Points          = $Points
        BaselineOverall = $null
        Overall         = $null
        HistoryCount    = 0
    }
    $finish = { param([string]$State, [string]$Reason) $answer['State'] = $State; $answer['Reason'] = $Reason; [pscustomobject]$answer }

    $currentRunId = Get-NotifyMember -InputObject $Current -Name 'runId'
    $currentSchedule = Get-NotifyMember -InputObject $Current -Name 'scheduleId'
    if ($currentRunId -is [string]) { $answer['RunId'] = $currentRunId }
    if ($currentSchedule -is [string] -and $currentSchedule.Length -gt 0) { $answer['ScheduleId'] = $currentSchedule }
    $currentRank = ConvertTo-VerdictRank -Value (Get-NotifyMember -InputObject $Current -Name 'overall')
    $currentScore = ConvertTo-ScoreNumber -Value (Get-NotifyMember -InputObject $Current -Name 'score')
    if ($null -ne $currentRank) { $answer['Overall'] = [string](Get-NotifyMember -InputObject $Current -Name 'overall') }
    if ($null -ne $currentScore) { $answer['Current'] = [double]$currentScore }

    $usable = [System.Collections.Generic.List[object]]::new()
    foreach ($item in @($History)) {
        if ($null -eq $item) { continue }
        $itemSchedule = Get-NotifyMember -InputObject $item -Name 'scheduleId'
        if ($null -ne $answer['ScheduleId'] -and ($itemSchedule -isnot [string] -or -not [string]::Equals($itemSchedule, $answer['ScheduleId'], [System.StringComparison]::Ordinal))) { continue }
        $itemRunId = Get-NotifyMember -InputObject $item -Name 'runId'
        if ($itemRunId -is [string] -and $null -ne $answer['RunId'] -and [string]::Equals($itemRunId, $answer['RunId'], [System.StringComparison]::Ordinal)) { continue }
        $rank = ConvertTo-VerdictRank -Value (Get-NotifyMember -InputObject $item -Name 'overall')
        $score = ConvertTo-ScoreNumber -Value (Get-NotifyMember -InputObject $item -Name 'score')
        $completed = ConvertTo-TagInstantText -Value (Get-NotifyMember -InputObject $item -Name 'completedUtc')
        if ($null -eq $rank -or $null -eq $score -or $null -eq $completed) { continue }
        $usable.Add([pscustomobject]@{ Rank = $rank; Score = $score; Completed = $completed; RunId = $(if ($itemRunId -is [string]) { $itemRunId } else { '' }) })
    }
    $answer['HistoryCount'] = $usable.Count

    if ($null -eq $Current -or $Current -is [string] -or $Current -is [System.ValueType]) { return (& $finish 'unknown' 'current-missing') }
    if ($usable.Count -lt $script:RegressionMinimumHistory) { return (& $finish 'insufficient-history' 'fewer-than-three') }
    if ($null -eq $currentRank) { return (& $finish 'unknown' 'overall-missing') }

    # Newest first; an equal time is told apart by the run id, ordinally, so that the order never depends on the order of the input.
    $usable.Sort([System.Comparison[object]] {
            param($left, $right)
            $byTime = [string]::CompareOrdinal($right.Completed, $left.Completed)
            if ($byTime -ne 0) { return $byTime }
            [string]::CompareOrdinal($right.RunId, $left.RunId)
        })
    $take = [System.Math]::Min($script:RegressionWindow, $usable.Count)
    $scores = [decimal[]]::new($take)
    $ranks = [decimal[]]::new($take)
    for ($index = 0; $index -lt $take; $index++) {
        $scores[$index] = $usable[$index].Score
        $ranks[$index] = [decimal]$usable[$index].Rank
    }
    $baseline = Get-LowerMedian -Value $scores
    $baselineRank = [int](Get-LowerMedian -Value $ranks)
    $answer['Baseline'] = [double]$baseline
    foreach ($word in $script:VerdictRank.Keys) { if ($script:VerdictRank[$word] -eq $baselineRank) { $answer['BaselineOverall'] = $word } }

    $verdictDrop = ($baselineRank -eq $script:PassRank) -and ($currentRank -lt $baselineRank)
    if ($null -eq $currentScore) {
        if ($verdictDrop) { return (& $finish 'regressed' 'verdict-drop') }
        return (& $finish 'unknown' 'score-missing')
    }
    $drop = $baseline - $currentScore
    $answer['Drop'] = [double]$drop
    $scoreDrop = $drop -ge [decimal]$Points
    if ($scoreDrop -and $verdictDrop) { return (& $finish 'regressed' 'score-and-verdict-drop') }
    if ($scoreDrop) { return (& $finish 'regressed' 'score-drop') }
    if ($verdictDrop) { return (& $finish 'regressed' 'verdict-drop') }
    & $finish 'stable' 'within-bound'
}

function Write-DrillRegression {
    <#
    .SYNOPSIS
        Writes the drill.regressed event of a regressed drill (through Write-LifecycleEvent) and nothing for any other state.

    .DESCRIPTION
        -Regression is the answer of Get-DrillRegression. The event carries runId and scheduleId (when known) and the members of Get-DrillRegressionEventMember that are
        known: baseline and current (the scores), drop, points, baselineOverall and overall (verdict words) and basis (score, verdict or both). Ids, numbers and short words
        only. A run id that the event schema refuses stops the write with LifecycleEventInvalid. -Sink is passed to Write-LifecycleEvent (tests capture the line there).
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][AllowNull()][object]$Regression,
        [scriptblock]$Sink
    )

    $state = Get-NotifyMember -InputObject $Regression -Name 'State'
    if ($state -isnot [string] -or -not [string]::Equals($state, 'regressed', [System.StringComparison]::Ordinal)) { return }
    $reason = [string](Get-NotifyMember -InputObject $Regression -Name 'Reason')
    $basis = switch -CaseSensitive ($reason) {
        'score-drop' { 'score' }
        'verdict-drop' { 'verdict' }
        'score-and-verdict-drop' { 'both' }
        default { $null }
    }
    $field = [ordered]@{}
    $runId = Get-NotifyMember -InputObject $Regression -Name 'RunId'
    $scheduleId = Get-NotifyMember -InputObject $Regression -Name 'ScheduleId'
    if ($null -ne $runId) { $field['runId'] = $runId }
    if ($null -ne $scheduleId) { $field['scheduleId'] = $scheduleId }
    $known = @{
        baseline        = (Get-NotifyMember -InputObject $Regression -Name 'Baseline')
        current         = (Get-NotifyMember -InputObject $Regression -Name 'Current')
        drop            = (Get-NotifyMember -InputObject $Regression -Name 'Drop')
        points          = (Get-NotifyMember -InputObject $Regression -Name 'Points')
        baselineOverall = (Get-NotifyMember -InputObject $Regression -Name 'BaselineOverall')
        overall         = (Get-NotifyMember -InputObject $Regression -Name 'Overall')
        basis           = $basis
    }
    foreach ($name in $script:RegressionEventMember) {
        if ($null -ne $known[$name]) { $field[$name] = $known[$name] }
    }
    $arguments = @{ Type = 'drill.regressed'; Severity = 'warning'; Field = $field }
    if ($PSBoundParameters.ContainsKey('Sink')) { $arguments['Sink'] = $Sink }
    Write-LifecycleEvent @arguments
}

# ---- the wiring check ----

function Get-NotificationRuleName {
    <#
    .SYNOPSIS
        The names of the five Forge alert rules, in their order.
    #>
    [CmdletBinding()]
    [OutputType([string[]])]
    param()

    [string[]]$script:RuleName
}

function New-WiringCheck {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Id,
        [Parameter(Mandatory)][ValidateSet('fail', 'warn', IgnoreCase = $false)][string]$Outcome,
        [Parameter(Mandatory)][string]$Problem,
        [Parameter(Mandatory)][string]$Fix,
        [string[]]$Rule = @()
    )

    [pscustomobject][ordered]@{
        Id      = $Id
        Outcome = $Outcome
        Problem = $Problem
        Fix     = $Fix
        Message = $Problem + ' Fix: ' + $Fix
        Rule    = [string[]]@($Rule)
    }
}

function Test-NotificationWiring {
    <#
    .SYNOPSIS
        Whether the five Forge alert rules reach someone: the action groups and the scheduled query rules of a subscription, checked. Pure.

    .DESCRIPTION
        -ActionGroup and -Rule are the listings (the items of the value list of the REST list answers; an answer itself is accepted and its value list used).
        For each of the five rule names (compared without regard to letter case, as Azure compares names):
          fail  rule-missing                the rule is not in the listing
          warn  rule-disabled               properties.enabled is false
          fail  rule-without-action-group  properties.actions.actionGroups lists no action group
          warn  action-group-not-listed     a listed action group id is not in the action group listing (its receivers cannot be checked)
        and, for each action group that one of the rules lists (ids compared without regard to letter case):
          warn  action-group-disabled       properties.enabled is false
          fail  itsm-receiver               an itsmReceivers entry (the legacy connector)
          fail  webhook-without-aad         a webhooks receiver whose useAadAuth is not exactly true
          warn  no-receiver                 no receiver of any kind (a list named like ...Receivers is a receiver list), so no one will be told
        An action group that no Forge rule lists is not looked at. The answer has Outcome (fail when any check failed, else warn when any warned, else pass), Check (id,
        outcome, problem, fix, message and the rules it concerns), Rule (name, whether it was found and whether it is healthy, for each of the five), ReceiverCount (the
        receivers of the action groups that the rules list, each group counted once), ActionGroupCount and LegacyConnector.

        No check ever holds the name of an action group or of a receiver (a name can be an address), an address or a URI: a group is told by its place in the listing.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][AllowNull()][AllowEmptyCollection()][object[]]$ActionGroup,
        [Parameter(Mandatory)][AllowNull()][AllowEmptyCollection()][object[]]$Rule
    )

    $comparer = [System.StringComparer]::OrdinalIgnoreCase
    $groups = Expand-NotifyListing -Value $ActionGroup
    $rules = Expand-NotifyListing -Value $Rule

    $groupById = [System.Collections.Generic.Dictionary[string, object]]::new($comparer)
    foreach ($group in $groups) {
        $id = Get-NotifyMember -InputObject $group -Name 'id'
        if ($id -is [string] -and $id.Length -gt 0 -and -not $groupById.ContainsKey($id)) { $groupById[$id] = $group }
    }
    $ruleByName = [System.Collections.Generic.Dictionary[string, object]]::new($comparer)
    foreach ($candidate in $rules) {
        $name = Get-NotifyMember -InputObject $candidate -Name 'name'
        if ($name -is [string] -and -not $ruleByName.ContainsKey($name)) { $ruleByName[$name] = $candidate }
    }

    $checks = [System.Collections.Generic.List[object]]::new()
    $rows = [System.Collections.Generic.List[object]]::new()
    $referenced = [System.Collections.Specialized.OrderedDictionary]::new($comparer)
    foreach ($ruleName in $script:RuleName) {
        $found = $null
        if (-not $ruleByName.TryGetValue($ruleName, [ref]$found)) {
            $rows.Add([pscustomobject][ordered]@{ Name = $ruleName; Found = $false; Healthy = $false })
            $checks.Add((New-WiringCheck -Id 'rule-missing' -Outcome fail -Rule @($ruleName) `
                        -Problem "The alert rule $ruleName is not deployed, so its events notify no one." `
                        -Fix 'Deploy notifications.bicep, which creates the five Forge alert rules and their action group.'))
            continue
        }
        $rows.Add([pscustomobject][ordered]@{ Name = $ruleName; Found = $true; Healthy = $true })
        $properties = Get-NotifyMember -InputObject $found -Name 'properties'
        if ((Get-NotifyMember -InputObject $properties -Name 'enabled') -is [bool] -and -not (Get-NotifyMember -InputObject $properties -Name 'enabled')) {
            $checks.Add((New-WiringCheck -Id 'rule-disabled' -Outcome warn -Rule @($ruleName) `
                        -Problem "The alert rule $ruleName is disabled, so it never fires." `
                        -Fix 'Enable the alert rule (properties.enabled true), or redeploy notifications.bicep.'))
        }
        $actions = Get-NotifyMember -InputObject $properties -Name 'actions'
        $listedRaw = Get-NotifyList -Value (Get-NotifyMember -InputObject $actions -Name 'actionGroups')
        $listed = @($listedRaw | Where-Object { $_ -is [string] -and $_.Length -gt 0 })
        if ($listed.Count -eq 0) {
            $checks.Add((New-WiringCheck -Id 'rule-without-action-group' -Outcome fail -Rule @($ruleName) `
                        -Problem "The alert rule $ruleName lists no action group, so no one is told when it fires." `
                        -Fix 'Add the Forge action group to the actions of the rule (redeploy notifications.bicep).'))
            continue
        }
        foreach ($groupId in $listed) {
            if (-not $groupById.ContainsKey($groupId)) {
                $checks.Add((New-WiringCheck -Id 'action-group-not-listed' -Outcome warn -Rule @($ruleName) `
                            -Problem "The alert rule $ruleName lists an action group that the listing does not show, so its receivers cannot be checked." `
                            -Fix 'Check that the action group exists in this subscription and that the identity that reads it holds the Reader role, or redeploy notifications.bicep.'))
                continue
            }
            if (-not $referenced.Contains($groupId)) { $referenced[$groupId] = [System.Collections.Generic.List[string]]::new() }
            if (-not $referenced[$groupId].Contains($ruleName)) { $referenced[$groupId].Add($ruleName) }
        }
    }

    $receiverCount = 0
    $legacy = $false
    $position = 0
    foreach ($groupId in @($referenced.Keys)) {
        $position++
        $group = $groupById[$groupId]
        $concerns = $referenced[$groupId].ToArray()
        $label = "An action group of the Forge alert rules (number $position of the groups that they list)"
        $properties = Get-NotifyMember -InputObject $group -Name 'properties'
        if ((Get-NotifyMember -InputObject $properties -Name 'enabled') -is [bool] -and -not (Get-NotifyMember -InputObject $properties -Name 'enabled')) {
            $checks.Add((New-WiringCheck -Id 'action-group-disabled' -Outcome warn -Rule $concerns `
                        -Problem "$label is disabled, so none of its receivers is told." `
                        -Fix 'Enable the action group (properties.enabled true), or redeploy notifications.bicep.'))
        }
        $total = 0
        $itsm = 0
        $insecure = 0
        $memberNames = Get-NotifyMemberName -InputObject $properties
        foreach ($memberName in $memberNames) {
            if (-not $memberName.EndsWith($script:ReceiversSuffix, [System.StringComparison]::OrdinalIgnoreCase)) { continue }
            $itemsRaw = Get-NotifyList -Value (Get-NotifyMember -InputObject $properties -Name $memberName)
            $items = @($itemsRaw | Where-Object { $null -ne $_ })
            $total += $items.Count
            if ([string]::Equals($memberName, $script:ItsmReceivers, [System.StringComparison]::OrdinalIgnoreCase)) { $itsm += $items.Count }
            if ([string]::Equals($memberName, $script:WebhookReceivers, [System.StringComparison]::OrdinalIgnoreCase)) {
                foreach ($receiver in $items) {
                    $aad = Get-NotifyMember -InputObject $receiver -Name 'useAadAuth'
                    if ($aad -isnot [bool] -or -not $aad) { $insecure++ }
                }
            }
        }
        $receiverCount += $total
        if ($itsm -gt 0) {
            $legacy = $true
            $checks.Add((New-WiringCheck -Id 'itsm-receiver' -Outcome fail -Rule $concerns `
                        -Problem "$label has an ITSM receiver, the legacy connector (Microsoft is deprecating its support for ServiceNow)." `
                        -Fix 'Remove the ITSM receiver and add a secure webhook receiver (useAadAuth true, Microsoft Entra authentication) for the ticketing system.'))
        }
        if ($insecure -gt 0) {
            $checks.Add((New-WiringCheck -Id 'webhook-without-aad' -Outcome fail -Rule $concerns `
                        -Problem "$label has a webhook receiver that does not use Microsoft Entra authentication (useAadAuth is not true)." `
                        -Fix 'Replace it with a secure webhook receiver: set useAadAuth true with the application object id and identifier URI, or remove the receiver.'))
        }
        if ($total -eq 0) {
            $checks.Add((New-WiringCheck -Id 'no-receiver' -Outcome warn -Rule $concerns `
                        -Problem "$label has no receiver, so no one will be told." `
                        -Fix 'Add a Logic App receiver (for a Teams post) or a secure webhook receiver to the action group: the parameters logicAppReceivers and secureWebhookReceivers of notifications.bicep.'))
        }
    }

    foreach ($row in $rows) {
        if (-not $row.Found) { continue }
        foreach ($check in $checks) {
            foreach ($concerned in $check.Rule) {
                if ([string]::Equals($concerned, $row.Name, [System.StringComparison]::Ordinal)) { $row.Healthy = $false }
            }
        }
    }
    $outcome = 'pass'
    foreach ($check in $checks) {
        if ([string]::Equals($check.Outcome, 'fail', [System.StringComparison]::Ordinal)) { $outcome = 'fail'; break }
        $outcome = 'warn'
    }
    [pscustomobject][ordered]@{
        Outcome          = $outcome
        Check            = [object[]]$checks.ToArray()
        Rule             = [object[]]$rows.ToArray()
        ReceiverCount    = $receiverCount
        ActionGroupCount = $referenced.Count
        LegacyConnector  = $legacy
    }
}

# ---- the listings ----

function Get-NotificationListing {
    <#
    .SYNOPSIS
        The action groups and the scheduled query rules of the subscription of a call context, read through Invoke-ScanAzRest (two GET calls, Reader).

    .DESCRIPTION
        -CallContext is the object of New-DrillCallContext (a deadline and a subscription id). The api-versions are Get-DrillApiVersion's. The answer has ActionGroup and
        Rule (the items of the value lists) and Truncated (true when an answer carries a nextLink: the wrapper cannot follow it, because it refuses the & of a link, so the
        listing is then not complete). An answer with no value list is a failure (InvalidOperationException). The errors of the wrapper (ScanAzRestFailed with the
        status code, ScanDeadlineExceeded) pass through unchanged.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([Parameter(Mandatory)][pscustomobject]$CallContext)

    $subscriptionId = Get-NotifyMember -InputObject $CallContext -Name 'SubscriptionId'
    if ($subscriptionId -isnot [string] -or $subscriptionId -cnotmatch $script:GuidPattern) {
        throw [System.ArgumentException]::new('The call context has no subscription id.', 'CallContext')
    }
    $read = {
        param([string]$Uri, [string]$What)
        $answer = Invoke-ScanAzRest -Context $CallContext -Uri $Uri
        $value = Get-NotifyMember -InputObject $answer -Name 'value'
        if ($null -eq $value -or $value -is [string] -or $value -isnot [System.Collections.IEnumerable]) {
            throw [System.InvalidOperationException]::new("The $What listing has no value list.")
        }
        $next = Get-NotifyMember -InputObject $answer -Name 'nextLink'
        $valueItems = Get-NotifyList -Value $value
        [pscustomobject]@{ Item = [object[]]@($valueItems | Where-Object { $null -ne $_ }); Truncated = ($next -is [string] -and $next.Length -gt 0) }
    }
    $groups = & $read "/subscriptions/$subscriptionId/providers/Microsoft.Insights/actionGroups?api-version=$(Get-DrillApiVersion -Name actionGroups)" 'action group'
    $rules = & $read "/subscriptions/$subscriptionId/providers/Microsoft.Insights/scheduledQueryRules?api-version=$(Get-DrillApiVersion -Name scheduledQueryRules)" 'scheduled query rule'
    [pscustomobject][ordered]@{
        ActionGroup = $groups.Item
        Rule        = $rules.Item
        Truncated   = [bool]($groups.Truncated -or $rules.Truncated)
    }
}

Export-ModuleMember -Function Get-DrillRegression, Get-DrillRegressionBound, Write-DrillRegression, Get-DrillRegressionEventMember, Test-NotificationWiring, Get-NotificationRuleName, Get-NotificationListing
