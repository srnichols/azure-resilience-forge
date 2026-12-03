#Requires -Version 7.4

<#
.SYNOPSIS
    Pure-function module for computing the DR Confidence Score.

.DESCRIPTION
    Computes an overall DR Confidence Score (0-100) from four health dimensions:
    dataHealth, infraHealth, recoveryHealth, securityHealth — each scored 0.0 to 1.0.

    Weights (default):
      dataHealth     = 0.30   (data is the primary recovery asset)
      infraHealth    = 0.20   (infrastructure supports recovery)
      recoveryHealth = 0.30   (recovery process effectiveness)
      securityHealth = 0.20   (security posture of recovered environment)

    This module is deterministic and makes no external calls.
#>

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

function Get-ConfidenceScore {
    <#
    .SYNOPSIS
        Computes a weighted DR Confidence Score from four health dimensions.

    .DESCRIPTION
        Accepts a hashtable or PSCustomObject with four dimension scores (0.0-1.0)
        and returns an object with per-dimension scores and a weighted overall score
        on a 0-100 scale.

        Fail-closed: any missing or out-of-range dimension throws a terminating error.

    .PARAMETER Dimensions
        A hashtable or PSCustomObject containing keys:
        dataHealth, infraHealth, recoveryHealth, securityHealth (each 0.0-1.0).

    .PARAMETER Weights
        Optional hashtable of custom weights. Must sum to 1.0. Defaults to
        { dataHealth=0.30; infraHealth=0.20; recoveryHealth=0.30; securityHealth=0.20 }.

    .OUTPUTS
        PSCustomObject with properties:
        - dataHealth (double, 0.0-1.0)
        - infraHealth (double, 0.0-1.0)
        - recoveryHealth (double, 0.0-1.0)
        - securityHealth (double, 0.0-1.0)
        - overall (double, 0-100)
        - grade (string: Excellent/Good/Fair/Poor)
        - pass (bool: overall >= 70)

    .EXAMPLE
        $score = Get-ConfidenceScore -Dimensions @{ dataHealth=0.95; infraHealth=0.90; recoveryHealth=0.88; securityHealth=0.85 }
        # $score.overall = 89.9, $score.grade = 'Excellent', $score.pass = $true
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [ValidateNotNull()]
        $Dimensions,

        [Parameter()]
        [hashtable]$Weights = @{
            dataHealth     = 0.30
            infraHealth    = 0.20
            recoveryHealth = 0.30
            securityHealth = 0.20
        }
    )

    $requiredKeys = @('dataHealth', 'infraHealth', 'recoveryHealth', 'securityHealth')

    # ── Validate weights sum to 1.0 ──────────────────────────────────────
    $weightSum = 0.0
    foreach ($key in $requiredKeys) {
        if (-not $Weights.ContainsKey($key)) {
            throw "Missing weight for dimension '$key'."
        }
        $weightSum += [double]$Weights[$key]
    }
    if ([math]::Abs($weightSum - 1.0) -gt 0.001) {
        throw "Weights must sum to 1.0 but sum to $weightSum."
    }

    # ── Extract and validate dimension values ────────────────────────────
    $values = @{}
    foreach ($key in $requiredKeys) {
        $val = $null

        if ($Dimensions -is [hashtable]) {
            if (-not $Dimensions.ContainsKey($key)) {
                throw "Missing dimension '$key' — all four dimensions are required (fail-closed)."
            }
            $val = $Dimensions[$key]
        }
        elseif ($Dimensions -is [PSCustomObject]) {
            $prop = $Dimensions.PSObject.Properties[$key]
            if ($null -eq $prop) {
                throw "Missing dimension '$key' — all four dimensions are required (fail-closed)."
            }
            $val = $prop.Value
        }
        else {
            throw "Dimensions must be a hashtable or PSCustomObject, got: $($Dimensions.GetType().Name)"
        }

        if ($null -eq $val) {
            throw "Dimension '$key' is null — all four dimensions must have a value (fail-closed)."
        }

        $dblVal = [double]$val
        if ($dblVal -lt 0.0 -or $dblVal -gt 1.0) {
            throw "Dimension '$key' value $dblVal is out of range [0.0, 1.0]."
        }

        $values[$key] = $dblVal
    }

    # ── Compute weighted overall score (0-100) ───────────────────────────
    $overall = 0.0
    foreach ($key in $requiredKeys) {
        $overall += $values[$key] * [double]$Weights[$key]
    }
    $overall = [math]::Round($overall * 100, 1)

    # ── Determine grade ──────────────────────────────────────────────────
    $grade = switch ($true) {
        ($overall -ge 85) { 'Excellent'; break }
        ($overall -ge 70) { 'Good'; break }
        ($overall -ge 50) { 'Fair'; break }
        default           { 'Poor' }
    }

    [PSCustomObject]@{
        dataHealth     = $values['dataHealth']
        infraHealth    = $values['infraHealth']
        recoveryHealth = $values['recoveryHealth']
        securityHealth = $values['securityHealth']
        overall        = $overall
        grade          = $grade
        pass           = ($overall -ge 70)
    }
}

# -- the scan-scoring contract: the coverage-aware security score and the verdict of a drill ----------------------------------------
# Both functions are pure: their input is data (rows that describe the scan modules of a drill), never a file. A row is a
# hashtable or an object; the members are named in the help of each function. Every input is checked and a row that is
# not understood throws: an unknown input is never read as a harmless one.

$script:CoverageStates = [System.Collections.Generic.HashSet[string]]::new([string[]]@('complete', 'partial', 'skipped', 'unavailable', 'not-applicable'), [System.StringComparer]::Ordinal)
$script:ModuleModes = [System.Collections.Generic.HashSet[string]]::new([string[]]@('gate', 'advisory'), [System.StringComparer]::Ordinal)
$script:PassThreshold = 70.0

function Get-ScoreRowMember {
    # The value of a member of a row, and whether the row has the member at all.
    [CmdletBinding()]
    param(
        [AllowNull()] $Row,
        [Parameter(Mandatory)] [string]$Name
    )

    if ($Row -is [System.Collections.IDictionary]) {
        if ($Row.Contains($Name)) { return [PSCustomObject]@{ Present = $true; Value = $Row[$Name] } }
        return [PSCustomObject]@{ Present = $false; Value = $null }
    }
    $property = $Row.PSObject.Properties[$Name]
    if ($null -eq $property) { return [PSCustomObject]@{ Present = $false; Value = $null } }
    [PSCustomObject]@{ Present = $true; Value = $property.Value }
}

function ConvertTo-ScoreNumber {
    # A finite number within a range. A string, a boolean and a null are not numbers: nothing is converted by guessing.
    [CmdletBinding()]
    [OutputType([double])]
    param(
        [AllowNull()] $Value,
        [Parameter(Mandatory)] [string]$Description,
        [Parameter(Mandatory)] [double]$Minimum,
        [Parameter(Mandatory)] [double]$Maximum
    )

    $isNumber = ($Value -is [double]) -or ($Value -is [int]) -or ($Value -is [long]) -or ($Value -is [decimal]) -or ($Value -is [single]) -or ($Value -is [int16]) -or ($Value -is [byte])
    if (-not $isNumber) { throw "$Description is not a number." }
    $number = [double]$Value
    if ([double]::IsNaN($number) -or [double]::IsInfinity($number)) { throw "$Description is not a finite number." }
    if ($number -lt $Minimum -or $number -gt $Maximum) { throw "$Description is outside the range $Minimum to $Maximum." }
    $number
}

function ConvertTo-ScoreRow {
    # One row, checked and typed. -Purpose Health needs the members of the security score, Verdict those of the drill verdict.
    [CmdletBinding()]
    [OutputType([PSCustomObject])]
    param(
        [AllowNull()] $Row,
        [Parameter(Mandatory)] [int]$Index,
        [Parameter(Mandatory)] [ValidateSet('Health', 'Verdict')] [string]$Purpose
    )

    $where = "Module row $Index"
    if ($null -eq $Row -or $Row -is [string] -or $Row -is [ValueType]) { throw "$where is not an object or a hashtable." }

    $idMember = Get-ScoreRowMember -Row $Row -Name 'Id'
    $id = ''
    if ($idMember.Present) {
        if ($idMember.Value -isnot [string] -or $idMember.Value.Length -eq 0) { throw "$where has an Id that is not a non-empty string." }
        $id = $idMember.Value
    }

    $weightMember = Get-ScoreRowMember -Row $Row -Name 'Weight'
    if (-not $weightMember.Present) { throw "$where has no Weight." }
    $weight = ConvertTo-ScoreNumber -Value $weightMember.Value -Description "$where Weight" -Minimum 0.0 -Maximum ([double]::MaxValue)

    $flags = @{}
    foreach ($name in @('Recommended', 'Enabled')) {
        $member = Get-ScoreRowMember -Row $Row -Name $name
        if (-not $member.Present) { throw "$where has no $name." }
        if ($member.Value -isnot [bool]) { throw "$where $name is not a boolean." }
        $flags[$name] = $member.Value
    }

    $stateMember = Get-ScoreRowMember -Row $Row -Name 'State'
    if (-not $stateMember.Present) { throw "$where has no State." }
    if ($stateMember.Value -isnot [string] -or -not $script:CoverageStates.Contains($stateMember.Value)) {
        throw "$where State is not one of complete, partial, skipped, unavailable or not-applicable."
    }
    $state = $stateMember.Value

    $fraction = 0.0
    $fractionMember = Get-ScoreRowMember -Row $Row -Name 'Fraction'
    if ($fractionMember.Present -and $null -ne $fractionMember.Value) {
        $fraction = ConvertTo-ScoreNumber -Value $fractionMember.Value -Description "$where Fraction" -Minimum 0.0 -Maximum 1.0
    }
    elseif ($state -ceq 'partial' -and $Purpose -eq 'Health') {
        throw "$where is partial and has no Fraction."
    }

    $score = 0.0
    $scoreMember = Get-ScoreRowMember -Row $Row -Name 'Score'
    $canContribute = $flags['Enabled'] -and ($state -ceq 'complete' -or $state -ceq 'partial') -and $weight -gt 0
    if ($scoreMember.Present -and $null -ne $scoreMember.Value) {
        $score = ConvertTo-ScoreNumber -Value $scoreMember.Value -Description "$where Score" -Minimum 0.0 -Maximum 1.0
    }
    elseif ($canContribute -and $Purpose -eq 'Health') {
        throw "$where can contribute to the score and has no Score."
    }

    $mode = ''
    $required = $false
    $blocking = $false
    if ($Purpose -eq 'Verdict') {
        $modeMember = Get-ScoreRowMember -Row $Row -Name 'Mode'
        if ($modeMember.Value -isnot [string] -or -not $script:ModuleModes.Contains($modeMember.Value)) {
            throw "$where Mode is not gate or advisory."
        }
        $mode = $modeMember.Value
        foreach ($name in @('Required', 'BlockingFinding')) {
            $member = Get-ScoreRowMember -Row $Row -Name $name
            if (-not $member.Present) { throw "$where has no $name." }
            if ($member.Value -isnot [bool]) { throw "$where $name is not a boolean." }
            if ($name -ceq 'Required') { $required = $member.Value } else { $blocking = $member.Value }
        }
    }

    [PSCustomObject]@{
        Id              = $id
        Weight          = $weight
        Recommended     = $flags['Recommended']
        Enabled         = $flags['Enabled']
        State           = $state
        Fraction        = $fraction
        Score           = $score
        Mode            = $mode
        Required        = $required
        BlockingFinding = $blocking
    }
}

function ConvertTo-ScoreRowSet {
    # Every row, checked and typed, and no two rows with the same Id. The array is returned inside a one-element array, so
    # that the pipeline does not unroll it: the caller assigns the result without an array operator.
    [CmdletBinding()]
    [OutputType([object[]])]
    param(
        [AllowNull()] [AllowEmptyCollection()] [object[]]$Module,
        [Parameter(Mandatory)] [ValidateSet('Health', 'Verdict')] [string]$Purpose
    )

    $rows = [System.Collections.Generic.List[object]]::new()
    $seen = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
    $index = 0
    foreach ($item in @($Module)) {
        $row = ConvertTo-ScoreRow -Row $item -Index $index -Purpose $Purpose
        if ($row.Id.Length -gt 0 -and -not $seen.Add($row.Id)) { throw "Module row $index repeats the Id of an earlier row." }
        $rows.Add($row)
        $index++
    }
    , $rows.ToArray()
}

function Test-ScoreSetMember {
    # Whether a row is in D of the scan-scoring contract: recommended or enabled, not not-applicable, and with a weight above 0.
    [CmdletBinding()]
    [OutputType([bool])]
    param([Parameter(Mandatory)] $Row)

    ($Row.Recommended -or $Row.Enabled) -and -not ($Row.State -ceq 'not-applicable') -and $Row.Weight -gt 0
}

function Get-ScoreCoverageFactor {
    # The coverage factor c of a row in D: 1 for complete, its fraction for partial, 0 for skipped, unavailable and a
    # recommended module that is switched off.
    [CmdletBinding()]
    [OutputType([double])]
    param([Parameter(Mandatory)] $Row)

    if (-not $Row.Enabled) { return 0.0 }
    switch ($Row.State) {
        'complete' { return 1.0 }
        'partial' { return [double]$Row.Fraction }
        default { return 0.0 }
    }
}

function Get-CoverageAwareSecurityHealth {
    <#
    .SYNOPSIS
        The coverage-aware securityHealth of a drill: the sum of weight x coverage x score over D, divided
        by the sum of the weights.

    .DESCRIPTION
        D is the set of rows that are recommended or enabled, are not not-applicable and have a weight above 0. For each
        row in D: the weight w; the coverage factor c, which is 1 for complete, the Fraction for partial and 0 for skipped,
        unavailable and for a row that is recommended but not enabled; and the score s. securityHealth is the sum of
        w x c x s over D divided by the sum of w over D, so a module that is switched off, or that covered little, lowers
        the value and never raises it. A module with a weight of 0 (such as the advisory-only AI summary, or the adapted
        partner-scan) is outside D. When D is empty the value is 0: an empty scan is never read as a clean one.

        Fail-closed: a row that is not understood throws; so does a row that can contribute and has no Score.

    .PARAMETER Module
        The rows. Each is a hashtable or an object with the members
          Id           optional, a non-empty string; no two rows may share one
          Weight       a number of 0 or more
          Recommended  true when the module is on by default for the CELL type
          Enabled      true when the profile has it on
          State        complete, partial, skipped, unavailable or not-applicable
          Fraction     a number from 0 to 1; required for State partial
          Score        a number from 0 to 1 (the score of the module: its securityScore, or the one its findings give);
                       required for a row that can contribute (Enabled, State complete or partial, Weight above 0)
        An empty list is allowed and gives 0.

    .OUTPUTS
        A double from 0 to 1.

    .EXAMPLE
        Get-CoverageAwareSecurityHealth -Module @(
            @{ Id = 'a'; Weight = 3; Recommended = $true; Enabled = $true; State = 'complete'; Fraction = 1; Score = 1.0 }
            @{ Id = 'b'; Weight = 2; Recommended = $true; Enabled = $true; State = 'complete'; Fraction = 1; Score = 0.6 }
            @{ Id = 'c'; Weight = 1; Recommended = $true; Enabled = $false; State = 'skipped'; Fraction = 0; Score = 1.0 })
        # (3 x 1 x 1 + 2 x 1 x 0.6 + 1 x 0 x 1) / 6 = 0.7
    #>
    [CmdletBinding()]
    [OutputType([double])]
    param(
        [Parameter(Mandatory)]
        [AllowEmptyCollection()]
        [object[]]$Module
    )

    $rows = ConvertTo-ScoreRowSet -Module $Module -Purpose Health
    $total = 0.0
    $weighted = 0.0
    foreach ($row in $rows) {
        if (-not (Test-ScoreSetMember -Row $row)) { continue }
        $total += $row.Weight
        $weighted += $row.Weight * (Get-ScoreCoverageFactor -Row $row) * $row.Score
    }
    if ([double]::IsInfinity($total)) { throw 'The weights are too large to add up.' }
    if ($total -le 0) { return 0.0 }
    $weighted / $total
}

function Get-DrillRowFact {
    # What the verdict needs to know of a drill, counted over the rows of its modules.
    [CmdletBinding()]
    [OutputType([PSCustomObject])]
    param(
        [Parameter(Mandatory)]
        [AllowEmptyCollection()]
        [object[]]$Module
    )

    $rows = ConvertTo-ScoreRowSet -Module $Module -Purpose Verdict
    $gateFinding = 0
    $requiredIncomplete = 0
    $inSet = 0
    $incomplete = 0
    foreach ($row in $rows) {
        # A module that nobody recommended and nobody switched on is not part of the drill: nothing of it runs.
        if (-not ($row.Recommended -or $row.Enabled)) { continue }
        $isGate = $row.Mode -ceq 'gate'
        if ($isGate -and $row.BlockingFinding) { $gateFinding++ }
        if ($row.State -ceq 'not-applicable') { continue }
        $unfinished = $row.State -cne 'complete'
        # In the drill and not enabled: a recommended module that was switched off.
        $switchedOff = -not $row.Enabled
        if ($isGate -and $row.Required -and ($unfinished -or $switchedOff)) { $requiredIncomplete++ }
        if (Test-ScoreSetMember -Row $row) {
            $inSet++
            if ($unfinished -or $switchedOff) { $incomplete++ }
        }
    }
    [PSCustomObject]@{
        GateFinding        = $gateFinding
        RequiredIncomplete = $requiredIncomplete
        FullCoverage       = ($inSet -gt 0 -and $incomplete -eq 0)
    }
}

function Get-DrillCoverageFact {
    # The same facts from the coverage summary of a stage 4 result v2. The summary holds no weights and no findings. Full
    # coverage is a fraction of 1 with nothing listed incomplete; an empty D has a fraction of 0, so it is never full.
    [CmdletBinding()]
    [OutputType([PSCustomObject])]
    param([Parameter(Mandatory)] $Coverage)

    $fraction = Get-ScoreRowMember -Row $Coverage -Name 'fraction'
    if (-not $fraction.Present) { throw 'Coverage has no fraction.' }
    $fractionValue = ConvertTo-ScoreNumber -Value $fraction.Value -Description 'Coverage fraction' -Minimum 0.0 -Maximum 1.0
    $count = @{}
    foreach ($name in @('incomplete', 'requiredIncomplete')) {
        $member = Get-ScoreRowMember -Row $Coverage -Name $name
        if ($member.Value -isnot [System.Array]) { throw "Coverage $name is not a list." }
        foreach ($entry in $member.Value) {
            if ($entry -isnot [string] -or $entry.Length -eq 0) { throw "Coverage $name holds an item that is not a module id." }
        }
        $count[$name] = $member.Value.Count
    }
    [PSCustomObject]@{
        GateFinding        = 0
        RequiredIncomplete = $count['requiredIncomplete']
        FullCoverage       = ($fractionValue -ge 1.0 -and $count['incomplete'] -eq 0)
    }
}

function Get-DrillOverallResult {
    <#
    .SYNOPSIS
        The verdict of a drill: error, fail, partial or pass.

    .DESCRIPTION
        In this precedence:
          error    the orchestrator itself failed
          fail     any stage failed; the score is below 70; a gate module reports a high or critical finding; or a required
                   gate module is partial, skipped or unavailable, or is recommended and switched off (whatever its weight;
                   a required module that is not-applicable never blocks)
          partial  nothing failed, but a module in D (see Get-CoverageAwareSecurityHealth) is not complete, a recommended
                   module that is switched off included; or D is empty, because a drill that scanned nothing is never a pass
          pass     otherwise: D is not empty and every module in D is complete
        An advisory module never makes a drill fail, in any state. The verdict says nothing about the evidence behind the
        score (mock, plugin or live); a caller that has the evidence reads it besides the verdict.

        Give the rows of the modules (-Module), which hold everything the verdict needs, or the coverage summary that a stage 4
        result v2 carries (-Coverage), which holds no weights and no findings. The summary gives the same verdict as the rows
        of the same drill, except for the findings of gate modules: pass -StageFailed when the stage gate failed (what
        Get-ScanGateOutcome reports over the results of the modules).

    .PARAMETER Module
        Rows as for Get-CoverageAwareSecurityHealth (Weight, Recommended, Enabled, State, and Fraction and Score where they
        apply), and in addition
          Mode             gate or advisory
          Required         true when a module that is not complete fails the drill (only a gate module can)
          BlockingFinding  true when the module reports a high or critical finding

    .PARAMETER Coverage
        The coverage object of a stage 4 result v2, as a hashtable or an object: fraction (a number from 0 to 1), incomplete
        (the ids of the modules in D that are not complete) and requiredIncomplete (the ids of the required modules that
        block, whatever their weight).

    .PARAMETER OverallScore
        The overall DR Confidence Score, from 0 to 100.

    .PARAMETER StageFailed
        Some stage of the drill failed.

    .PARAMETER OrchestratorError
        The orchestrator itself failed.

    .OUTPUTS
        One of the strings error, fail, partial and pass.

    .EXAMPLE
        Get-DrillOverallResult -Coverage $stage4Result.coverage -OverallScore 91.2
    #>
    [CmdletBinding(DefaultParameterSetName = 'Module')]
    [OutputType([string])]
    param(
        [Parameter(Mandatory, ParameterSetName = 'Module')]
        [AllowEmptyCollection()]
        [object[]]$Module,

        [Parameter(Mandatory, ParameterSetName = 'Coverage')]
        $Coverage,

        [Parameter(Mandatory)]
        [ValidateRange(0.0, 100.0)]
        [double]$OverallScore,

        [switch]$StageFailed,

        [switch]$OrchestratorError
    )

    if ($PSCmdlet.ParameterSetName -eq 'Module') { $fact = Get-DrillRowFact -Module $Module }
    else { $fact = Get-DrillCoverageFact -Coverage $Coverage }

    if ($OrchestratorError) { return 'error' }
    if ($StageFailed -or $OverallScore -lt $script:PassThreshold -or $fact.GateFinding -gt 0 -or $fact.RequiredIncomplete -gt 0) { return 'fail' }
    if (-not $fact.FullCoverage) { return 'partial' }
    'pass'
}

Export-ModuleMember -Function @('Get-ConfidenceScore', 'Get-CoverageAwareSecurityHealth', 'Get-DrillOverallResult')
