#Requires -Version 7.4

<#
.SYNOPSIS
    The rolling trend of the measured drills: what the telemetry rows of one CELL say about the last drills, and the run of the module score-trend.

.DESCRIPTION
    Get-ScoreTrend is pure over the rows that Invoke-ScanLogQuery returns for BCDRValidationResult_CL: objects keyed by column name, whose dynamic columns (MeasuredRto, MeasuredRpo) are objects
    or JSON text and whose TimeGenerated is a [datetime] that ConvertFrom-Json made of the text (of the kind Utc, Local or Unspecified; an Unspecified one is read as UTC), a [datetimeoffset]
    or ISO 8601 text. It reads no file, clock or host and changes nothing it is given. Invoke-ScoreTrend, below it, is the run of the module: it validates the options and the context, reads the
    rows once through Invoke-ScanLogQuery (the module owns no Azure code), gives them to Get-ScoreTrend and builds the one stage-module result; Get-TrendNow is the one reading of the clock.

    A series is a (workload, metric) pair; the metric is rto, rpo or confidence. A row whose measured object has a byWorkload list gives one point to each workload of the list; one without it gives
    one point to the workload drill, and so does the confidence of every row. Only the latest ScoreVersion is trended: the version of the newest row by TimeGenerated. The rows of every other version
    are counted under otherVersions and never blended in. The points of a series are sorted by time and the last Window are used; count includes a point with an unknown verdict, which has no value
    (even when the object holds a lower bound or an estimate) and takes no part in latest or in the median of the earlier points. direction is insufficient-history below MinDrills points (and when
    no earlier point has a value), else worsening when latest is above the median of the earlier points by more than TolerancePercent of that median, improving when it is below by more, and
    otherwise stable. For confidence a higher number is better, so the comparison flips. The arithmetic is decimal and a median of 0 never divides: a zero median with a positive latest is
    worsening (improving for confidence), and a zero latest is stable. The series come out ordered by workload and then by metric, both ordinal, so the output is the same for every order of the rows.

    A row with no usable time or version is counted under ignoredRows; a measured object or a number that cannot be read is counted under unreadable and gives no point. A message names no value.
#>

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

# Plain imports, never forced: a test that mocks Invoke-ScanLogQuery in the scope of this module keeps its mock, and a library that is loaded already stays the loaded one.
Import-Module (Join-Path $PSScriptRoot 'ScanEngine.Common.psm1')
Import-Module (Join-Path $PSScriptRoot 'ScanQuery.psm1')
Import-Module (Join-Path $PSScriptRoot 'StageModule.Common.psm1')

$script:Invariant = [System.Globalization.CultureInfo]::InvariantCulture
$script:TrendMaxJsonLength = 16384
$script:TrendMaxSeconds = 1e12
$script:TrendMaxWorkloads = 50
$script:TrendMaxLabelLength = 128
$script:TrendVerdictWord = [string[]]@('met', 'missed', 'unknown')
$script:TrendMetricWord = [string[]]@('rto', 'rpo')
$script:TrendConfidenceMetric = 'confidence'
$script:TrendDrillLabel = 'drill'

# The run of the module score-trend: the identity of its results, the options (names, defaults, ranges), the CELL id rule, the query (the table, the columns that the trend reads, the row limit) and the findings.
$script:RunModuleId = 'score-trend'
$script:RunModuleVersion = '1.0.0'
$script:RunStage = 'score'
$script:RunClass = 'metrics-collector'
$script:RunMaturity = 'ga'
$script:RunScopeUnit = 'series'
$script:RunReasonCustomerConfig = 'customer-config'
$script:RunReasonInputFormat = 'input-format'
$script:RunReasonTimeout = 'timeout'
$script:RunReasonRole = 'role'
$script:RunReasonEngineError = 'engine-error'
$script:RunOptionName = [string[]]@('lookbackDays', 'window', 'minDrills', 'tolerancePercent', 'timeoutMinutes')
$script:RunDefaultLookbackDays = 90
$script:RunDefaultWindow = 10
$script:RunDefaultMinDrills = 3
$script:RunDefaultTolerancePercent = 10
$script:RunLookbackRange = [int[]]@(1, 365)
$script:RunWindowRange = [int[]]@(2, 100)
$script:RunMinDrillsRange = [int[]]@(2, 100)
$script:RunToleranceRange = [double[]]@(0, 100)
$script:RunTimeoutRange = [int[]]@(1, 240)
$script:RunCellIdPattern = '\A[A-Za-z0-9][A-Za-z0-9._-]{0,127}\z'
$script:RunLabelPattern = '\A[A-Za-z0-9][A-Za-z0-9._ -]{0,63}\z'
$script:RunTable = 'BCDRValidationResult_CL'
$script:RunColumn = [string[]]@('TimeGenerated', 'ValidationId', 'ScoreVersion', 'ConfidenceScore', 'MeasuredRto', 'MeasuredRpo')
$script:RunRowLimit = 1000
$script:RunForbiddenStatus = 403
$script:RunRoleName = 'Log Analytics Reader'
$script:RunFindingCategory = 'recovery'
$script:RunFindingCategoryConfiguration = 'configuration'
$script:RunFindingNoRow = 'score-trend-no-telemetry'
$script:RunFindingNoSeries = 'score-trend-no-series'
$script:RunFindingWorsening = 'score-trend-worsening'
$script:RunFindingWorseningRemediation = 'Compare the latest drill with the earlier ones and find out what changed.'
$script:RunFindingShort = 'score-trend-insufficient-history'
$script:RunFindingRoleMissing = 'score-trend-role-missing'

function Get-TrendErrorRecord {
    # A terminating error: an ErrorRecord whose FullyQualifiedErrorId is the name, with no properties of its own.
    [CmdletBinding()]
    [OutputType([System.Management.Automation.ErrorRecord])]
    param([Parameter(Mandatory)][ValidateSet('InvalidRows', IgnoreCase = $false)][string]$ErrorId, [Parameter(Mandatory)][string]$Message)

    [System.Management.Automation.ErrorRecord]::new([System.InvalidOperationException]::new($Message), $ErrorId, [System.Management.Automation.ErrorCategory]::InvalidData, $null)
}

function Get-TrendMember {
    # The value of a member of a dictionary or a custom object, or $null when it is absent (a null and an absent member read alike). A list stays a list: assign the result, never wrap it in @().
    [CmdletBinding()]
    param([AllowNull()][object]$InputObject, [Parameter(Mandatory)][string]$Name)

    if ($null -eq $InputObject) { return $null }
    if ($InputObject -is [System.Collections.IDictionary]) {
        foreach ($pair in $InputObject.GetEnumerator()) {
            if ($pair.Key -is [string] -and [string]::Equals($pair.Key, $Name, [System.StringComparison]::Ordinal)) { return , $pair.Value }
        }
        return $null
    }
    $property = $InputObject.PSObject.Properties[$Name]
    if ($null -eq $property) { return $null }
    , $property.Value
}

function Test-TrendRecord {
    # A record: a dictionary or a custom object. A string, a number and a list are none.
    [CmdletBinding()]
    [OutputType([bool])]
    param([AllowNull()][object]$Value)

    if ($null -eq $Value -or $Value -is [string]) { return $false }
    if ($Value -is [System.Collections.IDictionary]) { return $true }
    $Value.PSObject.BaseObject -is [System.Management.Automation.PSCustomObject]
}

function ConvertTo-TrendInstant {
    # The instant of a TimeGenerated as a [datetimeoffset] in UTC, or $null when the value is none. A [datetime] of the kind Local is converted, one of the kind Unspecified is UTC (the
    # workspace is), a text is ISO 8601 and read as UTC when it names no zone, and every other type is none.
    [CmdletBinding()]
    param([AllowNull()][object]$Value)

    if ($Value -is [datetimeoffset]) { return $Value.ToUniversalTime() }
    if ($Value -is [datetime]) {
        if ($Value.Kind -eq [System.DateTimeKind]::Local) { return [datetimeoffset]::new($Value.ToUniversalTime()) }
        return [datetimeoffset]::new([datetime]::SpecifyKind($Value, [System.DateTimeKind]::Utc))
    }
    if ($Value -isnot [string] -or $Value.Length -eq 0 -or $Value.Length -gt 40) { return $null }
    $parsed = [datetimeoffset]::MinValue
    $styles = [System.Globalization.DateTimeStyles]::AssumeUniversal -bor [System.Globalization.DateTimeStyles]::AdjustToUniversal
    if ([datetimeoffset]::TryParse($Value, $script:Invariant, $styles, [ref]$parsed)) { return $parsed }
    $null
}

function ConvertTo-TrendSecond {
    # A number of seconds as a [decimal] from 0 up (Value) and whether it could be read (Read): null reads as null, and a text, a boolean, a negative, a non-finite number or a number above 1e12 cannot.
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([AllowNull()][object]$Value)

    if ($null -eq $Value) { return [pscustomobject]@{ Value = $null; Read = $true } }
    $isNumber = $Value -is [int] -or $Value -is [long] -or $Value -is [double] -or $Value -is [decimal] -or $Value -is [single] -or $Value -is [int16] -or $Value -is [uint16] -or $Value -is [uint32] -or $Value -is [byte] -or $Value -is [sbyte]
    if (-not $isNumber) { return [pscustomobject]@{ Value = $null; Read = $false } }
    $seconds = [double]$Value
    if ([double]::IsNaN($seconds) -or [double]::IsInfinity($seconds) -or $seconds -lt 0 -or $seconds -gt $script:TrendMaxSeconds) { return [pscustomobject]@{ Value = $null; Read = $false } }
    [pscustomobject]@{ Value = [decimal]$seconds; Read = $true }
}

function Test-TrendLabel {
    # A workload label is the operator's own word: text of 1 to 128 characters with no slash, no control character and no GUID in it, never a resource name or an id.
    [CmdletBinding()]
    [OutputType([bool])]
    param([AllowNull()][object]$Value)

    if ($Value -isnot [string] -or $Value.Length -eq 0 -or $Value.Length -gt $script:TrendMaxLabelLength -or $Value.Contains('/')) { return $false }
    foreach ($character in $Value.ToCharArray()) { if ([char]::IsControl($character)) { return $false } }
    if ($Value -cmatch '[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12}') { return $false }
    $guid = [guid]::Empty
    -not [guid]::TryParse($Value, [ref]$guid)
}

function Read-TrendMeasured {
    # The measured object of a column as a record, or $null: the value is an object already, or JSON text of at most 16 KB that holds an object.
    [CmdletBinding()]
    param([AllowNull()][object]$Value)

    if ($Value -is [string]) {
        if ($Value.Length -eq 0 -or $Value.Length -gt $script:TrendMaxJsonLength) { return $null }
        try { $Value = ConvertFrom-Json -InputObject $Value -Depth 10 -ErrorAction Stop } catch { return $null }
    }
    if (Test-TrendRecord -Value $Value) { return , $Value }
    $null
}

function ConvertTo-TrendPoint {
    # One point of a series from an entry (the measured object itself, or one item of its byWorkload list): {Workload, Metric, Value, Verdict}, or $null when the entry cannot be read. An unknown
    # verdict has no value, whatever number the entry holds (a lower bound and an estimate are no measurement).
    [CmdletBinding()]
    param([AllowNull()][object]$Entry, [AllowNull()][object]$Label, [Parameter(Mandatory)][string]$Metric)

    if (-not (Test-TrendRecord -Value $Entry) -or -not (Test-TrendLabel -Value $Label)) { return $null }
    $verdict = Get-TrendMember -InputObject $Entry -Name 'verdict'
    if ($verdict -isnot [string] -or $script:TrendVerdictWord -cnotcontains $verdict) { return $null }
    $seconds = ConvertTo-TrendSecond -Value (Get-TrendMember -InputObject $Entry -Name 'valueSeconds')
    if (-not $seconds.Read) { return $null }
    $value = $(if ([string]::Equals($verdict, 'unknown', [System.StringComparison]::Ordinal)) { $null } else { $seconds.Value })
    [pscustomobject]@{ Workload = [string]$Label; Metric = $Metric; Value = $value; Verdict = $verdict }
}

function Get-TrendRowPoint {
    # The points that one row gives to the metric rto or rpo, and how many of its objects or items could not be read: {Point[], Unreadable}.
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([Parameter(Mandatory)][object]$Row, [Parameter(Mandatory)][ValidateSet('rto', 'rpo', IgnoreCase = $false)][string]$Metric)

    $points = [System.Collections.Generic.List[object]]::new()
    $unreadable = 0
    $column = $(if ($Metric -ceq 'rto') { 'MeasuredRto' } else { 'MeasuredRpo' })
    $raw = Get-TrendMember -InputObject $Row -Name $column
    if ($null -ne $raw) {
        $measured = Read-TrendMeasured -Value $raw
        if ($null -eq $measured) { $unreadable++ }
        else {
            $listed = Get-TrendMember -InputObject $measured -Name 'byWorkload'
            if ($listed -is [System.Collections.IList] -and $listed.Count -gt 0) {
                foreach ($entry in @($listed | Select-Object -First $script:TrendMaxWorkloads)) {
                    $point = ConvertTo-TrendPoint -Entry $entry -Label (Get-TrendMember -InputObject $entry -Name 'workload') -Metric $Metric
                    if ($null -eq $point) { $unreadable++ } else { $points.Add($point) }
                }
            }
            else {
                $point = ConvertTo-TrendPoint -Entry $measured -Label $script:TrendDrillLabel -Metric $Metric
                if ($null -eq $point) { $unreadable++ } else { $points.Add($point) }
            }
        }
    }
    [pscustomobject]@{ Point = $points.ToArray(); Unreadable = $unreadable }
}

function Select-TrendPoint {
    # The last Window points of a series, sorted by time and then by key, value and verdict, so that the order of the input never matters.
    [CmdletBinding()]
    param([Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Point, [Parameter(Mandatory)][int]$Window)

    $list = [System.Collections.Generic.List[object]]::new()
    foreach ($item in $Point) { $list.Add($item) }
    $list.Sort([System.Comparison[object]] {
            param($left, $right)
            $byTime = $left.Time.CompareTo($right.Time)
            if ($byTime -ne 0) { return $byTime }
            $byKey = [string]::CompareOrdinal($left.Key, $right.Key)
            if ($byKey -ne 0) { return $byKey }
            if ($null -eq $left.Value -and $null -ne $right.Value) { return -1 }
            if ($null -ne $left.Value -and $null -eq $right.Value) { return 1 }
            if ($null -ne $left.Value -and $left.Value -ne $right.Value) { return $(if ($left.Value -lt $right.Value) { -1 } else { 1 }) }
            [string]::CompareOrdinal([string]$left.Verdict, [string]$right.Verdict)
        })
    $skip = [math]::Max(0, $list.Count - $Window)
    $list.GetRange($skip, $list.Count - $skip).ToArray()
}

function Get-TrendMedian {
    # The median of decimal numbers (the mean of the two middle ones for an even count), or $null for none.
    [CmdletBinding()]
    param([Parameter(Mandatory)][AllowEmptyCollection()][decimal[]]$Value)

    if ($Value.Count -eq 0) { return $null }
    $sorted = [decimal[]]$Value.Clone()
    [array]::Sort($sorted)
    $middle = [int][math]::Floor($sorted.Count / 2)
    if ($sorted.Count % 2 -eq 1) { return $sorted[$middle] }
    ($sorted[$middle - 1] + $sorted[$middle]) / 2
}

function Get-TrendDirection {
    # insufficient-history, worsening, improving or stable, with the decimal arithmetic of the contract. HigherIsWorse is false for the confidence.
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)][int]$Count,
        [Parameter(Mandatory)][int]$MinDrills,
        [AllowNull()][object]$Latest,
        [AllowNull()][object]$Median,
        [Parameter(Mandatory)][decimal]$TolerancePercent,
        [Parameter(Mandatory)][bool]$HigherIsWorse
    )

    if ($Count -lt $MinDrills -or $null -eq $Latest -or $null -eq $Median) { return 'insufficient-history' }
    $margin = ([decimal]$Median * $TolerancePercent) / 100
    $above = [decimal]$Latest - [decimal]$Median
    if ($above -gt $margin) { return $(if ($HigherIsWorse) { 'worsening' } else { 'improving' }) }
    if (-$above -gt $margin) { return $(if ($HigherIsWorse) { 'improving' } else { 'worsening' }) }
    'stable'
}

function Get-ScoreTrend {
    <#
    .SYNOPSIS
        The rolling trend of the drills of one CELL, per workload and metric, for the latest score version only.

    .DESCRIPTION
        See the help of the module. -Rows are the rows of BCDRValidationResult_CL (objects or dictionaries; TimeGenerated, ScoreVersion, ConfidenceScore, MeasuredRto, MeasuredRpo).
        The result is {scoreVersion, window, minDrills, tolerancePercent, rowCount, otherVersions[{version, count}], ignoredRows, unreadable,
        series[{workload, metric, count, latest, median, earlier, missedCount, unknownCount, direction}]}. median is the median of the earlier points that have a value and earlier is how
        many they are; latest and median are null where there is no such point.

    .PARAMETER Rows
        The rows; null or an empty list gives a result with no series. Anything but a list is the typed error InvalidRows.

    .PARAMETER Window
        How many of the latest points of a series are used (default 10).

    .PARAMETER MinDrills
        The fewest points that a series needs to give a direction (default 3).

    .PARAMETER TolerancePercent
        The share of the median that the latest value may differ by before the trend moves (default 10).
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][AllowNull()][AllowEmptyCollection()][object]$Rows,
        [ValidateRange(1, 1000)][int]$Window = 10,
        [ValidateRange(1, 1000)][int]$MinDrills = 3,
        [ValidateRange(0, 1000)][double]$TolerancePercent = 10
    )

    if ($null -ne $Rows -and $Rows -isnot [System.Collections.IList]) { throw (Get-TrendErrorRecord -ErrorId 'InvalidRows' -Message 'Rows must be a list of rows.') }
    $tolerance = [decimal]$TolerancePercent
    $rowList = $(if ($null -eq $Rows) { @() } else { $Rows })

    $usable = [System.Collections.Generic.List[object]]::new()
    $ignored = 0
    foreach ($row in $rowList) {
        $isRecord = Test-TrendRecord -Value $row
        $time = $(if ($isRecord) { ConvertTo-TrendInstant -Value (Get-TrendMember -InputObject $row -Name 'TimeGenerated') } else { $null })
        $version = $(if ($isRecord) { Get-TrendMember -InputObject $row -Name 'ScoreVersion' } else { $null })
        if ($null -eq $time -or $version -isnot [string] -or $version.Length -eq 0) { $ignored++; continue }
        $key = Get-TrendMember -InputObject $row -Name 'ValidationId'
        $usable.Add([pscustomobject]@{ Row = $row; Time = $time; Version = $version; Key = $(if ($key -is [string]) { $key } else { '' }) })
    }

    $latestVersion = $null
    $latestTime = $null
    foreach ($item in $usable) {
        $newer = $null -eq $latestTime -or $item.Time -gt $latestTime -or ($item.Time -eq $latestTime -and [string]::CompareOrdinal($item.Version, $latestVersion) -gt 0)
        if ($newer) { $latestTime = $item.Time; $latestVersion = $item.Version }
    }

    $versionCount = [System.Collections.Generic.Dictionary[string, int]]::new([System.StringComparer]::Ordinal)
    foreach ($item in $usable) {
        if ([string]::Equals($item.Version, $latestVersion, [System.StringComparison]::Ordinal)) { continue }
        $versionCount[$item.Version] = $(if ($versionCount.ContainsKey($item.Version)) { $versionCount[$item.Version] + 1 } else { 1 })
    }
    $versionName = [string[]]@($versionCount.Keys)
    [array]::Sort($versionName, [System.StringComparer]::Ordinal)
    $other = [object[]]@($versionName | ForEach-Object { [pscustomobject][ordered]@{ version = $_; count = $versionCount[$_] } })

    $series = [System.Collections.Generic.Dictionary[string, object]]::new([System.StringComparer]::Ordinal)
    $unreadable = 0
    $rowCount = 0
    foreach ($item in $usable) {
        if (-not [string]::Equals($item.Version, $latestVersion, [System.StringComparison]::Ordinal)) { continue }
        $rowCount++
        $found = [System.Collections.Generic.List[object]]::new()
        foreach ($metric in $script:TrendMetricWord) {
            $read = Get-TrendRowPoint -Row $item.Row -Metric $metric
            $unreadable += $read.Unreadable
            foreach ($point in $read.Point) { $found.Add($point) }
        }
        $score = ConvertTo-TrendSecond -Value (Get-TrendMember -InputObject $item.Row -Name 'ConfidenceScore')
        if ($score.Read) { $found.Add([pscustomobject]@{ Workload = $script:TrendDrillLabel; Metric = $script:TrendConfidenceMetric; Value = $score.Value; Verdict = $null }) }
        else { $unreadable++ }
        foreach ($point in $found) {
            $name = $point.Workload + [string][char]0 + $point.Metric
            if (-not $series.ContainsKey($name)) { $series[$name] = [pscustomobject]@{ Workload = $point.Workload; Metric = $point.Metric; Point = [System.Collections.Generic.List[object]]::new() } }
            $series[$name].Point.Add([pscustomobject]@{ Time = $item.Time; Key = $item.Key; Value = $point.Value; Verdict = $point.Verdict })
        }
    }

    # The keys hold the workload, a character 0 and the metric, so the ordinal order of the keys is the ordinal order of the workloads and then of the metrics.
    $seriesKey = [string[]]@($series.Keys)
    [array]::Sort($seriesKey, [System.StringComparer]::Ordinal)
    $result = [System.Collections.Generic.List[object]]::new()
    foreach ($name in $seriesKey) {
        $entry = $series[$name]
        $points = @(Select-TrendPoint -Point $entry.Point.ToArray() -Window $Window)
        $valued = @($points | Where-Object { $null -ne $_.Value })
        $latest = $null
        $earlierValue = [decimal[]]@()
        if ($valued.Count -gt 0) {
            $latest = $valued[$valued.Count - 1].Value
            $earlierValue = [decimal[]]@($valued | Select-Object -First ($valued.Count - 1) | ForEach-Object { $_.Value })
        }
        $median = Get-TrendMedian -Value $earlierValue
        $higherIsWorse = -not [string]::Equals($entry.Metric, $script:TrendConfidenceMetric, [System.StringComparison]::Ordinal)
        $result.Add([pscustomobject][ordered]@{
                workload     = $entry.Workload
                metric       = $entry.Metric
                count        = $points.Count
                latest       = $latest
                median       = $median
                earlier      = $earlierValue.Count
                missedCount  = @($points | Where-Object { $_.Verdict -ceq 'missed' }).Count
                unknownCount = @($points | Where-Object { $null -eq $_.Value }).Count
                direction    = Get-TrendDirection -Count $points.Count -MinDrills $MinDrills -Latest $latest -Median $median -TolerancePercent $tolerance -HigherIsWorse $higherIsWorse
            })
    }

    [pscustomobject][ordered]@{
        scoreVersion     = $latestVersion
        window           = $Window
        minDrills        = $MinDrills
        tolerancePercent = $tolerance
        rowCount         = $rowCount
        otherVersions    = $other
        ignoredRows      = $ignored
        unreadable       = $unreadable
        series           = [object[]]$result.ToArray()
    }
}

function Test-TrendWhole {
    # True when a value is a number (of a number type: a text that looks like one is not) that is whole and inside the range, both ends included.
    [CmdletBinding()]
    [OutputType([bool])]
    param([AllowNull()][object]$Value, [Parameter(Mandatory)][int[]]$Range)

    $number = ConvertTo-ScanDouble -Value $Value
    $null -ne $number -and $number -ge $Range[0] -and $number -le $Range[1] -and $number -eq [math]::Floor($number)
}

function Get-TrendOption {
    # The options of the module, each read with a literal key: lookbackDays (a whole number of 1 to 365; default 90), window (2 to 100; default 10), minDrills (2 to 100 and not above window; default 3),
    # tolerancePercent (a number of 0 to 100; default 10) and timeoutMinutes (1 to 240; checked and not used: the orchestrator turns it into the deadline). A key that is not one of the five (compared
    # ordinally), a value of another type and a value outside its range cannot be used. Problem is the name of the first option that cannot be, 'unknown' for a key that is not known (a name that the
    # caller made up is never repeated), or $null.
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([Parameter(Mandatory)][hashtable]$Option)

    $problem = $null
    foreach ($key in $Option.Keys) {
        if ($key -isnot [string] -or $script:RunOptionName -cnotcontains $key) { $problem = 'unknown'; break }
    }
    $lookback = $script:RunDefaultLookbackDays
    $window = $script:RunDefaultWindow
    $minDrills = $script:RunDefaultMinDrills
    $tolerance = [double]$script:RunDefaultTolerancePercent
    if ($null -eq $problem -and $Option.ContainsKey('lookbackDays')) {
        if (Test-TrendWhole -Value $Option['lookbackDays'] -Range $script:RunLookbackRange) { $lookback = [int](ConvertTo-ScanDouble -Value $Option['lookbackDays']) } else { $problem = 'lookbackDays' }
    }
    if ($null -eq $problem -and $Option.ContainsKey('window')) {
        if (Test-TrendWhole -Value $Option['window'] -Range $script:RunWindowRange) { $window = [int](ConvertTo-ScanDouble -Value $Option['window']) } else { $problem = 'window' }
    }
    if ($null -eq $problem -and $Option.ContainsKey('minDrills')) {
        if (Test-TrendWhole -Value $Option['minDrills'] -Range $script:RunMinDrillsRange) { $minDrills = [int](ConvertTo-ScanDouble -Value $Option['minDrills']) } else { $problem = 'minDrills' }
    }
    if ($null -eq $problem -and $minDrills -gt $window) { $problem = 'minDrills' }
    if ($null -eq $problem -and $Option.ContainsKey('tolerancePercent')) {
        $number = ConvertTo-ScanDouble -Value $Option['tolerancePercent']
        if ($null -ne $number -and $number -ge $script:RunToleranceRange[0] -and $number -le $script:RunToleranceRange[1]) { $tolerance = $number } else { $problem = 'tolerancePercent' }
    }
    if ($null -eq $problem -and $Option.ContainsKey('timeoutMinutes') -and -not (Test-TrendWhole -Value $Option['timeoutMinutes'] -Range $script:RunTimeoutRange)) { $problem = 'timeoutMinutes' }
    [pscustomobject][ordered]@{ Problem = $problem; LookbackDays = $lookback; Window = $window; MinDrills = $minDrills; TolerancePercent = $tolerance }
}

function Test-TrendCellId {
    # The CELL id is a text of 1 to 128 ASCII letters, digits, dots, underscores and hyphens that starts with a letter or a digit. It is compared as the case-sensitive pattern, to its very end, so
    # that no quote, pipe, space, line feed, zero-width character or accented letter can be part of it: the id becomes a quoted literal of the query.
    [CmdletBinding()]
    [OutputType([bool])]
    param([AllowNull()][object]$Value)

    $Value -is [string] -and $Value -cmatch $script:RunCellIdPattern
}

function Get-TrendPlan {
    # What the options and the context allow, in this order: an option that cannot be used (unavailable(customer-config)), a CELL id that is there and has the wrong shape (unavailable(input-format): the
    # refusal comes before any query and whatever else is missing), no workspace in Context.WorkspaceResourceId (unavailable(customer-config)), no CELL id in the context (unavailable(customer-config)).
    # Problem is a word for the first failure or $null; Message and Remediation never repeat a value of the options or of the context. The stage context has no CellId member of its own today: a caller
    # that knows the CELL adds it.
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([AllowNull()][object]$Context, [Parameter(Mandatory)][pscustomobject]$Parsed)

    $cell = Get-TrendMember -InputObject $Context -Name 'CellId'
    $workspace = Get-TrendMember -InputObject $Context -Name 'WorkspaceResourceId'
    $problem = $null
    $reason = $null
    $message = 'The options can be used, and the context names a Log Analytics workspace and a CELL.'
    $remediation = $null
    if ($null -ne $Parsed.Problem) {
        $problem = 'options'
        $reason = $script:RunReasonCustomerConfig
        $message = $(if ([string]::Equals($Parsed.Problem, 'unknown', [System.StringComparison]::Ordinal)) { 'The options hold a key that this module does not have.' } else { "The option $($Parsed.Problem) cannot be used." })
        $remediation = 'Give the option a value inside the range that the descriptor declares, or remove it.'
    }
    elseif ($null -ne $cell -and -not (Test-TrendCellId -Value $cell)) {
        $problem = 'cell-format'
        $reason = $script:RunReasonInputFormat
        $message = 'The CELL id of the context has the wrong shape.'
        $remediation = 'Give the context the id of the CELL: 1 to 128 letters, digits, dots, underscores and hyphens, starting with a letter or a digit.'
    }
    elseif ($workspace -isnot [string] -or [string]::IsNullOrWhiteSpace($workspace)) {
        $problem = 'workspace'
        $reason = $script:RunReasonCustomerConfig
        $message = 'The context names no Log Analytics workspace.'
        $remediation = "Give the stage context the resource id of the Log Analytics workspace that holds the table $script:RunTable."
    }
    elseif ($null -eq $cell) {
        $problem = 'cell'
        $reason = $script:RunReasonCustomerConfig
        $message = 'The context names no CELL.'
        $remediation = 'Give the stage context the id of the CELL whose drills the trend reads.'
    }
    [pscustomobject][ordered]@{ Problem = $problem; Reason = $reason; CellId = $(if ($null -eq $problem) { [string]$cell } else { $null }); Message = $message; Remediation = $remediation }
}

function Get-TrendPreflight {
    # The one prerequisite row of the module: the options can be used and the context names a workspace and a CELL. It names an option, never a value, and a run that only asks for the row makes no call and
    # writes nothing.
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([Parameter(Mandatory)][pscustomobject]$Plan)

    $ok = $null -eq $Plan.Problem
    $row = [ordered]@{
        id      = $script:RunReasonCustomerConfig
        ok      = $ok
        kind    = $script:RunReasonCustomerConfig
        message = $Plan.Message
    }
    if (-not $ok) { $row['remediation'] = $Plan.Remediation }
    [pscustomobject]$row
}

function Get-TrendQuery {
    # The KQL text of the one query, built from validated values only: the table, the lookback as a whole number of days, the CELL id (the pattern lets no character through that could close the quoted literal)
    # and the constants. The exact text is unverified: no live read of the table exists yet, and the columns are the ones that the sender writes.
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][string]$CellId, [Parameter(Mandatory)][ValidateRange(1, 365)][int]$LookbackDays)

    if (-not (Test-TrendCellId -Value $CellId)) { throw [System.ArgumentException]::new('The CELL id has the wrong shape.', 'CellId') }
    $clause = @(
        $script:RunTable
        ('where TimeGenerated > ago({0}d)' -f $LookbackDays.ToString($script:Invariant))
        ('where CellId == "{0}"' -f $CellId)
        'where isnotempty(ScoreVersion)'
        ('project ' + ($script:RunColumn -join ', '))
        'order by TimeGenerated desc'
        ('take {0}' -f $script:RunRowLimit.ToString($script:Invariant))
    )
    $clause -join ' | '
}

function Get-TrendNow {
    # The one reading of the clock of this library: a test replaces it, so that nothing else reads a clock.
    [CmdletBinding()]
    [OutputType([datetime])]
    param()

    [datetime]::UtcNow
}

function Format-TrendNumber {
    # A number of a finding: decimal digits, no group separator, at most three decimals, whatever the culture.
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][decimal]$Value)

    $Value.ToString('0.###', $script:Invariant)
}

function Get-TrendSubject {
    # What a finding calls the series: the drill as a whole, the workload by its label when the label is plain ASCII text of at most 64 characters that holds no token shape, else the number of the series
    # (a label is the operator's own word, never an Azure name, and a result may not carry a signed-token shape).
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][string]$Workload, [Parameter(Mandatory)][int]$Position)

    if ([string]::Equals($Workload, $script:TrendDrillLabel, [System.StringComparison]::Ordinal)) { return 'the drill' }
    if ($Workload -cmatch $script:RunLabelPattern -and -not $Workload.Contains('eyJ')) { return "the workload $Workload" }
    "the workload of series $Position"
}

function Get-TrendFinding {
    # The findings of a complete run, pure over the trend and the number of rows that the query gave: no row at all is one info finding; rows without any series are one info finding; otherwise one low
    # finding for each worsening series (workload, metric, latest, median and the number of earlier points; never a resource name), in the order of the series, and one info finding that counts the
    # series that have too few points. Never the category advisory.
    [CmdletBinding()]
    [OutputType([object[]])]
    param([Parameter(Mandatory)][pscustomobject]$Trend, [Parameter(Mandatory)][int]$RowTotal)

    $finding = [System.Collections.Generic.List[object]]::new()
    $series = @($Trend.series)
    if ($RowTotal -eq 0) {
        $finding.Add(@{ id = $script:RunFindingNoRow; severity = 'info'; category = $script:RunFindingCategory; title = 'No telemetry row with a score version exists yet for this CELL, so there is no trend to report.' })
        return , $finding.ToArray()
    }
    if ($series.Count -eq 0) {
        $finding.Add(@{ id = $script:RunFindingNoSeries; severity = 'info'; category = $script:RunFindingCategory; title = 'No telemetry row holds a measured value or a confidence score that a trend can use yet.' })
        return , $finding.ToArray()
    }
    $position = 0
    foreach ($entry in $series) {
        $position++
        if (-not [string]::Equals($entry.direction, 'worsening', [System.StringComparison]::Ordinal)) { continue }
        $isConfidence = [string]::Equals($entry.metric, $script:TrendConfidenceMetric, [System.StringComparison]::Ordinal)
        $name = $(if ($isConfidence) { 'confidence score' } else { 'measured ' + $entry.metric.ToUpperInvariant() })
        $unit = $(if ($isConfidence) { '' } else { ' seconds' })
        $subject = Get-TrendSubject -Workload $entry.workload -Position $position
        $title = 'The {0} of {1} is worsening: the latest value is {2}{3} and the median of the earlier drills is {4}{3} ({5} earlier drills with a value).' -f $name, $subject, (Format-TrendNumber -Value $entry.latest), $unit, (Format-TrendNumber -Value $entry.median), $entry.earlier
        $finding.Add(@{ id = $script:RunFindingWorsening; severity = 'low'; category = $script:RunFindingCategory; title = $title; remediation = $script:RunFindingWorseningRemediation })
    }
    $short = @($series | Where-Object { [string]::Equals($_.direction, 'insufficient-history', [System.StringComparison]::Ordinal) }).Count
    if ($short -gt 0) {
        $finding.Add(@{ id = $script:RunFindingShort; severity = 'info'; category = $script:RunFindingCategory; title = "Too few drills for a trend (fewer than $($Trend.minDrills) with a value): $short of $($series.Count) series." })
    }
    , $finding.ToArray()
}

function Get-TrendFailure {
    # How a failed read ends when it is a result and not an exception: timeout (the deadline), missing-table (the typed TableNotFound), role (HTTP 403) or customer-config (the door refused the workspace id
    # of the context). $null for every other failure, which goes up.
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][System.Management.Automation.ErrorRecord]$ErrorRecord)

    $exception = $ErrorRecord.Exception
    if ($exception -is [ScanDeadlineExceeded]) { return 'timeout' }
    if ([string]::Equals($ErrorRecord.FullyQualifiedErrorId, 'TableNotFound', [System.StringComparison]::Ordinal)) { return 'missing-table' }
    if ($exception -is [ScanAzRestFailed] -and $exception.StatusCode -eq $script:RunForbiddenStatus) { return 'role' }
    if ($exception -is [System.ArgumentException] -and [string]::Equals($exception.ParamName, 'Context', [System.StringComparison]::Ordinal)) { return 'customer-config' }
    $null
}

function New-TrendResult {
    # The one result of a run, checked by New-StageModuleResult. A complete result has the scope of the series, all of them inspected; every other state has a reason and no scope. The module writes no
    # file, so there is no evidence, and it names no source, because it knows no version of what it read. The completion time is never before the start.
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][datetime]$Started,
        [Parameter(Mandatory)][ValidateSet('complete', 'unavailable', IgnoreCase = $false)][string]$State,
        [string]$Reason,
        [object[]]$Finding = @(),
        [int]$SeriesCount = 0
    )

    $completed = Get-TrendNow
    if ($completed -lt $Started) { $completed = $Started }
    $argument = @{
        Stage         = $script:RunStage
        ModuleId      = $script:RunModuleId
        ModuleVersion = $script:RunModuleVersion
        ModuleClass   = $script:RunClass
        Maturity      = $script:RunMaturity
        StartedAt     = $Started
        CompletedAt   = $completed
        CoverageState = $State
        Finding       = $Finding
    }
    if (-not [string]::IsNullOrEmpty($Reason)) { $argument['Reason'] = $Reason }
    if ([string]::Equals($State, 'complete', [System.StringComparison]::Ordinal)) {
        $argument['Scope'] = @{ unit = $script:RunScopeUnit; total = $SeriesCount; inspected = $SeriesCount; skipped = 0; timedOut = 0; failed = 0 }
    }
    New-StageModuleResult @argument
}

function Invoke-ScoreTrend {
    <#
    .SYNOPSIS
        The whole run of the module score-trend: the rolling trend of the measured drills of one CELL.

    .DESCRIPTION
        Returns one stage-module result for the stage score. It reads once, through Invoke-ScanLogQuery (the one door to Log Analytics, which goes through Invoke-ScanAzRest), the rows of BCDRValidationResult_CL
        of the CELL that carry a ScoreVersion, and gives them to Get-ScoreTrend. The result is complete with the scope unit series; a row of no kind is one info finding that says that no telemetry row
        exists yet, and a series whose latest drill is worse than the median of the earlier ones by more than the tolerance is one low finding of the category recovery. It only reads, changes nothing
        in Azure, writes no file and prints nothing. -WhatIf is not looked at: the module only reads.

        The order of what can stop it before any query: an option that cannot be used (unavailable(customer-config)), a CELL id in Context.CellId that has the wrong shape (unavailable(input-format)), no
        workspace in Context.WorkspaceResourceId or no CELL id (unavailable(customer-config)), a deadline that has passed (unavailable(timeout)). After the query: TableNotFound is
        unavailable(customer-config), a 403 is unavailable(role) with one info finding that names the built-in role Log Analytics Reader, the deadline is unavailable(timeout), a partial answer is
        unavailable(engine-error), and any other failure goes up. -Preflight returns the one prerequisite row and makes no call.

    .PARAMETER Context
        The stage context of the score stage (WorkspaceResourceId, DeadlineUtc and the CellId that the caller adds: New-StageContext has no such member).

    .PARAMETER Options
        lookbackDays (1 to 365, default 90), window (2 to 100, default 10), minDrills (2 to 100, not above window, default 3), tolerancePercent (0 to 100, default 10) and timeoutMinutes (checked only).

    .PARAMETER Preflight
        Returns the prerequisite row and does nothing else.

    .EXAMPLE
        Invoke-ScoreTrend -Context $context -Options @{ lookbackDays = 30 }
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][pscustomobject]$Context,
        [hashtable]$Options = @{},
        [switch]$Preflight
    )

    $parsed = Get-TrendOption -Option $Options
    $plan = Get-TrendPlan -Context $Context -Parsed $parsed
    if ($Preflight) { return Get-TrendPreflight -Plan $plan }
    $started = Get-TrendNow
    if ($null -ne $plan.Reason) { return New-TrendResult -Started $started -State 'unavailable' -Reason $plan.Reason }
    $deadline = Get-TrendMember -InputObject $Context -Name 'DeadlineUtc'
    if ($deadline -is [datetime] -and $started -ge $deadline.ToUniversalTime()) { return New-TrendResult -Started $started -State 'unavailable' -Reason $script:RunReasonTimeout }

    $query = Get-TrendQuery -CellId $plan.CellId -LookbackDays $parsed.LookbackDays
    $timespan = 'P{0}D' -f $parsed.LookbackDays.ToString($script:Invariant)
    try {
        $answer = Invoke-ScanLogQuery -Context $Context -Query $query -Timespan $timespan -TableName $script:RunTable
    }
    catch {
        $failure = Get-TrendFailure -ErrorRecord $_
        if ($null -eq $failure) { throw }
        $reason = $(switch ($failure) { 'timeout' { $script:RunReasonTimeout } 'role' { $script:RunReasonRole } default { $script:RunReasonCustomerConfig } })
        $finding = @()
        if ([string]::Equals($failure, 'role', [System.StringComparison]::Ordinal)) {
            $finding = @(@{
                    id          = $script:RunFindingRoleMissing
                    severity    = 'info'
                    category    = $script:RunFindingCategoryConfiguration
                    title       = "The built-in role $script:RunRoleName is missing at the scope of the workspace."
                    remediation = 'Assign the built-in role at the scope of the workspace.'
                })
        }
        return New-TrendResult -Started $started -State 'unavailable' -Reason $reason -Finding $finding
    }
    if ((Get-TrendMember -InputObject $answer -Name 'Partial') -eq $true) { return New-TrendResult -Started $started -State 'unavailable' -Reason $script:RunReasonEngineError }

    $rows = Get-TrendMember -InputObject $answer -Name 'Rows'
    if ($null -eq $rows) { $rows = [object[]]@() }
    $trend = Get-ScoreTrend -Rows $rows -Window $parsed.Window -MinDrills $parsed.MinDrills -TolerancePercent $parsed.TolerancePercent
    $finding = Get-TrendFinding -Trend $trend -RowTotal @($rows).Count
    New-TrendResult -Started $started -State 'complete' -Finding $finding -SeriesCount @($trend.series).Count
}

Export-ModuleMember -Function Get-ScoreTrend, Invoke-ScoreTrend
