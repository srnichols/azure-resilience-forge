<#
.SYNOPSIS
    The measured recovery clocks of a drill: T0, RTO-data, RTO-app and RPO with their source, confidence and bound, and the
    comparison of the clocks with the targets of the manifest.

.DESCRIPTION
    A pure library: it reads stage-module results and manifest targets that the caller hands over, calls nothing outside this file (but the one JSON file that
    Get-RecoveryTargets -Path reads) and returns one object that validates against
    src/scripts/dr-pipeline/schema/measured-recovery-metrics.schema.json. It exports exactly four functions.

    Get-MeasuredRecovery turns the measurements of the results into the clocks and compares them with the targets.
    ConvertTo-RecoveryDuration is the one parser of a target: the ISO 8601 form PnDTnHnMnS and the short form (15m, 1h, 4h, 1d, 30s).
    Get-RecoveryTargets reads the targets of a manifest: the rows {workload, rto, rpo, policies[]} of spec.backupPolicies[].
    ConvertTo-MeasuredTelemetry builds the telemetry object of one metric (the column MeasuredRto or MeasuredRpo) from the measured-recovery object: the drill row and the comparison rows, copied and never recomputed.

    A value that is not known is null and never 0, an estimate never yields met and an absent value is never met. The errors are terminating
    ErrorRecords whose FullyQualifiedErrorId is the name (InvalidTarget, InvalidResult, InvalidEstimate, ManifestFormat, TelemetryTooLarge); a message names a member and a row index and
    never a value that can carry an identity.
#>

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

# ---- the constants block: the one place that holds the names, the limits and the patterns of this library ----

$script:Invariant = [System.Globalization.CultureInfo]::InvariantCulture

# Target durations: both patterns are matched with -cmatch, anchored with \A and \z and written with [0-9], and only then converted.
$script:ShortDurationPattern = '\A[1-9][0-9]*[smhd]\z'
$script:IsoDurationPattern = '\AP(?=[0-9T])(?:[0-9]+D)?(?:T(?=[0-9])(?:[0-9]+H)?(?:[0-9]+M)?(?:[0-9]+S)?)?\z'
$script:ShortDurationUnitSeconds = @{ s = 1L; m = 60L; h = 3600L; d = 86400L }
$script:MaxTargetSeconds = 31622400L
$script:SafeValuePattern = '\A[A-Za-z0-9.+-]{1,32}\z'

# The eight measurement names that the clocks read and the unit that each must carry. The canonical registry of the stage-module framework is the source of both; a test compares this block with it.
$script:ClockUnit = [System.Collections.Generic.Dictionary[string, string]]::new([System.StringComparer]::Ordinal)
$script:ClockUnit.Add('restore.requested', 'utc')
$script:ClockUnit.Add('restore.job.started', 'utc')
$script:ClockUnit.Add('restore.job.completed', 'utc')
$script:ClockUnit.Add('restore.data.ready', 'utc')
$script:ClockUnit.Add('restore.recoverypoint.created', 'utc')
$script:ClockUnit.Add('restore.recoverypoint.age', 's')
$script:ClockUnit.Add('replication.rpo', 's')
$script:ClockUnit.Add('app.ready', 'utc')

# Source precedence and confidence: platform is rank 1, a Forge timer and an in-guest probe are rank 2 and equal, an estimate is rank 3.
$script:SourceRank = [System.Collections.Generic.Dictionary[string, int]]::new([System.StringComparer]::Ordinal)
$script:SourceRank.Add('platform', 1)
$script:SourceRank.Add('in-guest', 2)
$script:SourceRank.Add('forge-timer', 2)
$script:SourceRank.Add('estimate', 3)
$script:SourceConfidence = [System.Collections.Generic.Dictionary[string, string]]::new([System.StringComparer]::Ordinal)
$script:SourceConfidence.Add('platform', 'high')
$script:SourceConfidence.Add('in-guest', 'medium')
$script:SourceConfidence.Add('forge-timer', 'medium')
$script:SourceConfidence.Add('estimate', 'low')
# The sources that a stage-result measurement can carry. An estimate is never one of them: it enters through the estimates input only.
$script:MeasurementSource = [System.Collections.Generic.HashSet[string]]::new([string[]]@('platform', 'in-guest', 'forge-timer'), [System.StringComparer]::Ordinal)
$script:EstimateClock = [System.Collections.Generic.HashSet[string]]::new([string[]]@('rtoData', 'rtoApp', 'rpo'), [System.StringComparer]::Ordinal)

# The verdict table of the clock rules, first match wins. Against: no-value, no-target, above (the value is over the target) or within (at or under it). A * matches anything.
# A Reason of clock is the reason of the clock itself (not-measured or clock-order).
$script:VerdictTable = @(
    @{ Against = 'no-value'; Bound = '*'; Confidence = '*'; Verdict = 'unknown'; Reason = 'clock' }
    @{ Against = 'no-target'; Bound = '*'; Confidence = '*'; Verdict = 'unknown'; Reason = 'no-target' }
    @{ Against = 'above'; Bound = '*'; Confidence = '*'; Verdict = 'missed'; Reason = $null }
    @{ Against = 'within'; Bound = 'lower-bound'; Confidence = '*'; Verdict = 'unknown'; Reason = 'lower-bound' }
    @{ Against = 'within'; Bound = 'exact'; Confidence = 'low'; Verdict = 'unknown'; Reason = 'estimate' }
    @{ Against = 'within'; Bound = 'exact'; Confidence = 'high'; Verdict = 'met'; Reason = $null }
    @{ Against = 'within'; Bound = 'exact'; Confidence = 'medium'; Verdict = 'met'; Reason = $null }
)

# Inputs: an instant of a utc measurement is read by this pattern and then by an exact parse, and a workload label is refused when it holds a GUID.
$script:InstantPattern = [regex]::new('\A(?<head>[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2})(?:\.(?<fraction>[0-9]{1,7}))?Z\z', [System.Text.RegularExpressions.RegexOptions]::CultureInvariant)
$script:GuidShape = [regex]::new('[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12}', [System.Text.RegularExpressions.RegexOptions]::CultureInvariant)
$script:MaxLabelLength = 128
$script:DrillLabel = 'drill'

# ---- errors ----

function Get-RecoveryErrorRecord {
    # A terminating error: an ErrorRecord whose FullyQualifiedErrorId is the name, with no properties of its own.
    [CmdletBinding()]
    [OutputType([System.Management.Automation.ErrorRecord])]
    param(
        [Parameter(Mandatory)][ValidateSet('InvalidTarget', 'InvalidResult', 'InvalidEstimate', 'ManifestFormat', 'TelemetryTooLarge', IgnoreCase = $false)][string]$ErrorId,
        [Parameter(Mandatory)][string]$Message
    )

    [System.Management.Automation.ErrorRecord]::new([System.InvalidOperationException]::new($Message), $ErrorId, [System.Management.Automation.ErrorCategory]::InvalidData, $null)
}

function Get-SafeValueHint {
    # " (value: x)" when the value is at most 32 characters of letters, digits and . + -; an empty text for every other value, so that no text
    # of the caller's data (a name, an id, an invisible character) reaches a message.
    [CmdletBinding()]
    [OutputType([string])]
    param([AllowNull()][object]$Value)

    if ($Value -is [string] -and $Value -cmatch $script:SafeValuePattern) { return " (value: $Value)" }
    ''
}

# ---- target durations ----

function ConvertTo-DurationSpan {
    # The TimeSpan of a target text, or $null when the text is none. The patterns decide first; a conversion that throws, a zero span and a span above
    # 366 days are refused too.
    [CmdletBinding()]
    [OutputType([System.Nullable[timespan]])]
    param([AllowNull()][object]$Value)

    if ($Value -isnot [string]) { return $null }
    if ($Value -cmatch $script:ShortDurationPattern) {
        $count = 0L
        if (-not [long]::TryParse($Value.Substring(0, $Value.Length - 1), [System.Globalization.NumberStyles]::None, $script:Invariant, [ref]$count)) { return $null }
        # Every unit is at least one second, so a count above the limit is above it whatever the unit is (and the product below cannot overflow).
        if ($count -gt $script:MaxTargetSeconds) { return $null }
        $span = [timespan]::FromSeconds($count * $script:ShortDurationUnitSeconds[[string]$Value[$Value.Length - 1]])
    }
    elseif ($Value -cmatch $script:IsoDurationPattern) {
        try { $span = [System.Xml.XmlConvert]::ToTimeSpan($Value) }
        catch { return $null }
    }
    else { return $null }
    if ($span.TotalSeconds -le 0 -or $span.TotalSeconds -gt $script:MaxTargetSeconds) { return $null }
    $span
}

function ConvertTo-RecoveryDuration {
    <#
    .SYNOPSIS
        Reads a target duration: ISO 8601 (PnDTnHnMnS) or the short form (15m, 1h, 4h, 1d, 30s), as a TimeSpan.

    .DESCRIPTION
        PT15M and 15m give the same value. Years, months, weeks, zero, negative values, fractions, a unit in the wrong letter case, a leading zero
        in the short form and any other text are InvalidTarget, and so is a span above 366 days (31,622,400 seconds). The value has to be a string.
    #>
    [CmdletBinding()]
    [OutputType([timespan])]
    param([Parameter(Mandatory)][AllowNull()][AllowEmptyString()][object]$Value)

    $span = ConvertTo-DurationSpan -Value $Value
    if ($null -eq $span) {
        throw (Get-RecoveryErrorRecord -ErrorId 'InvalidTarget' -Message "The target duration at member 'Value' is not a valid ISO 8601 or short duration.$(Get-SafeValueHint -Value $Value)")
    }
    $span
}

# ---- reading the inputs ----

function Test-RecoveryList {
    # A list: an array or a list object. A string, a dictionary and an object are none.
    [CmdletBinding()]
    [OutputType([bool])]
    param([AllowNull()][object]$Value)

    $Value -is [System.Collections.IList]
}

function Test-RecoveryRecord {
    # A record: a dictionary or a custom object (what ConvertFrom-Json makes). A string, a number, a list and any other object are none.
    [CmdletBinding()]
    [OutputType([bool])]
    param([AllowNull()][object]$Value)

    if ($null -eq $Value) { return $false }
    if ($Value -is [System.Collections.IDictionary]) { return $true }
    $Value.PSObject.BaseObject -is [System.Management.Automation.PSCustomObject]
}

function Get-RecoveryMember {
    # The member of a record, or $null when it is absent (a null and an absent member read alike). A list value stays a list.
    [CmdletBinding()]
    param([Parameter(Mandatory)][object]$Record, [Parameter(Mandatory)][string]$Name)

    if ($Record -is [System.Collections.IDictionary]) {
        $dictionary = [System.Collections.IDictionary]$Record
        if ($dictionary.Contains($Name)) { return , $dictionary[$Name] }
        return $null
    }
    $property = $Record.PSObject.Properties[$Name]
    if ($null -eq $property) { return $null }
    , $property.Value
}

function ConvertTo-UtcInstant {
    # The instant of a utc value as a [datetimeoffset] in UTC, or $null when the value is none: the stage-result contract text (the zone letter Z, at most seven fractional digits),
    # a [datetimeoffset], and a [datetime] of the kind Utc (as it is) or Local (converted). An Unspecified kind, an offset in the text and every other type are none.
    [CmdletBinding()]
    param([AllowNull()][object]$Value)

    if ($Value -is [datetimeoffset]) { return $Value.ToUniversalTime() }
    if ($Value -is [datetime]) {
        if ($Value.Kind -eq [System.DateTimeKind]::Utc) { return [datetimeoffset]::new($Value) }
        if ($Value.Kind -eq [System.DateTimeKind]::Local) { return [datetimeoffset]::new($Value.ToUniversalTime()) }
        return $null
    }
    if ($Value -isnot [string]) { return $null }
    $match = $script:InstantPattern.Match($Value)
    if (-not $match.Success) { return $null }
    $normalized = $match.Groups['head'].Value + '.' + $match.Groups['fraction'].Value.PadRight(7, '0') + 'Z'
    $parsed = [datetimeoffset]::MinValue
    if ([datetimeoffset]::TryParseExact($normalized, "yyyy-MM-dd'T'HH:mm:ss.fffffffK", $script:Invariant, [System.Globalization.DateTimeStyles]::None, [ref]$parsed)) { return $parsed }
    $null
}

function ConvertTo-FiniteNumber {
    # A number of seconds as a [double], or $null when the value is no finite number: a string, a boolean, null and every other type are none.
    [CmdletBinding()]
    param([AllowNull()][object]$Value)

    $isNumber = $Value -is [int] -or $Value -is [long] -or $Value -is [double] -or $Value -is [decimal] -or $Value -is [single] -or $Value -is [uint32] -or $Value -is [uint64] -or
    $Value -is [int16] -or $Value -is [uint16] -or $Value -is [byte] -or $Value -is [sbyte] -or $Value -is [System.Numerics.BigInteger]
    if (-not $isNumber) { return $null }
    $seconds = [double]$Value
    if ([double]::IsNaN($seconds) -or [double]::IsInfinity($seconds)) { return $null }
    if ($seconds -eq 0) { return 0.0 }
    $seconds
}

function ConvertTo-WorkloadLabel {
    # The label of a workload: the word drill for an absent or empty one, the label itself when it is allowed, and $null when it is not: no text, or a slash in it, or a
    # GUID in it, or more than 128 characters. A label is the operator's own word and never a resource name.
    [CmdletBinding()]
    param([AllowNull()][object]$Value)

    if ($null -eq $Value) { return $script:DrillLabel }
    if ($Value -isnot [string]) { return $null }
    if ($Value.Length -eq 0) { return $script:DrillLabel }
    if ($Value.Length -gt $script:MaxLabelLength -or $Value.Contains('/')) { return $null }
    if ($script:GuidShape.IsMatch($Value)) { return $null }
    $guid = [guid]::Empty
    if ([guid]::TryParse($Value, [ref]$guid)) { return $null }
    $Value
}

function Read-ResultList {
    # The clock measurements of a list of results. A name that is not one of the eight clocks is ignored; a clock name has to carry a unit, a value
    # and a source that fit it, and its result has to name its module. -Prefix names the place in a message ('' for Results, 'Workload row 2, ' inside a workload).
    [CmdletBinding()]
    param([AllowNull()][object]$Value, [Parameter(Mandatory)][AllowEmptyString()][string]$Prefix, [Parameter(Mandatory)][string]$ListName)

    if (-not (Test-RecoveryList -Value $Value)) {
        throw (Get-RecoveryErrorRecord -ErrorId 'InvalidResult' -Message "${Prefix}Member '$ListName' is not a list of results.")
    }
    $records = [System.Collections.Generic.List[object]]::new()
    $resultIndex = 0
    foreach ($result in $Value) {
        $resultIndex++
        $place = "${Prefix}Result $resultIndex"
        if (-not (Test-RecoveryRecord -Value $result)) { throw (Get-RecoveryErrorRecord -ErrorId 'InvalidResult' -Message "$place is not an object.") }
        $measurements = Get-RecoveryMember -Record $result -Name 'measurements'
        $parsed = [System.Collections.Generic.List[object]]::new()
        if ($null -ne $measurements) {
            if (-not (Test-RecoveryList -Value $measurements)) { throw (Get-RecoveryErrorRecord -ErrorId 'InvalidResult' -Message "${place}: member 'measurements' is not a list.") }
            $measurementIndex = 0
            foreach ($measurement in $measurements) {
                $measurementIndex++
                if (-not (Test-RecoveryRecord -Value $measurement)) { throw (Get-RecoveryErrorRecord -ErrorId 'InvalidResult' -Message "${place}, measurement $measurementIndex is not an object.") }
                $name = Get-RecoveryMember -Record $measurement -Name 'name'
                if ($name -isnot [string] -or -not $script:ClockUnit.ContainsKey($name)) { continue }
                $where = "${place}, measurement $measurementIndex ($name)"
                $module = Get-RecoveryMember -Record $result -Name 'module'
                $moduleId = if (Test-RecoveryRecord -Value $module) { Get-RecoveryMember -Record $module -Name 'id' } else { $null }
                if ($moduleId -isnot [string] -or $moduleId.Length -eq 0) { throw (Get-RecoveryErrorRecord -ErrorId 'InvalidResult' -Message "${where}: member 'module.id' is missing or is not a text.") }
                $unit = Get-RecoveryMember -Record $measurement -Name 'unit'
                if ($unit -isnot [string] -or -not [string]::Equals($unit, $script:ClockUnit[$name], [System.StringComparison]::Ordinal)) {
                    throw (Get-RecoveryErrorRecord -ErrorId 'InvalidResult' -Message "${where}: member 'unit' is not the unit of this name.")
                }
                $source = Get-RecoveryMember -Record $measurement -Name 'source'
                if ($source -isnot [string] -or -not $script:MeasurementSource.Contains($source)) {
                    throw (Get-RecoveryErrorRecord -ErrorId 'InvalidResult' -Message "${where}: member 'source' is not platform, forge-timer or in-guest.")
                }
                $entry = @{ Name = $name; ModuleId = $moduleId; Source = $source; Rank = $script:SourceRank[$source]; Kind = $unit; Instant = $null; Seconds = 0.0 }
                $raw = Get-RecoveryMember -Record $measurement -Name 'value'
                if ([string]::Equals($unit, 'utc', [System.StringComparison]::Ordinal)) {
                    $instant = ConvertTo-UtcInstant -Value $raw
                    if ($null -eq $instant) { throw (Get-RecoveryErrorRecord -ErrorId 'InvalidResult' -Message "${where}: member 'value' is not a UTC instant.") }
                    $entry['Instant'] = $instant
                }
                else {
                    $seconds = ConvertTo-FiniteNumber -Value $raw
                    if ($null -eq $seconds) { throw (Get-RecoveryErrorRecord -ErrorId 'InvalidResult' -Message "${where}: member 'value' is not a finite number of seconds.") }
                    $entry['Seconds'] = $seconds
                }
                $parsed.Add($entry)
            }
        }
        $records.Add(@{ Measurement = $parsed.ToArray() })
    }
    , $records.ToArray()
}

function Read-TargetList {
    # The targets as seconds per workload and metric: rows {workload, rto, rpo}, the strictest target per metric when a workload appears in several rows.
    [CmdletBinding()]
    param([AllowNull()][object]$Value)

    if (-not (Test-RecoveryList -Value $Value)) { throw (Get-RecoveryErrorRecord -ErrorId 'InvalidTarget' -Message "Member 'Targets' is not a list of rows.") }
    $byWorkload = [System.Collections.Generic.Dictionary[string, hashtable]]::new([System.StringComparer]::Ordinal)
    $index = 0
    foreach ($row in $Value) {
        $index++
        if (-not (Test-RecoveryRecord -Value $row)) { throw (Get-RecoveryErrorRecord -ErrorId 'InvalidTarget' -Message "Target row $index is not an object.") }
        $label = ConvertTo-WorkloadLabel -Value (Get-RecoveryMember -Record $row -Name 'workload')
        if ($null -eq $label) { throw (Get-RecoveryErrorRecord -ErrorId 'InvalidTarget' -Message "Target row ${index}: member 'workload' is not an allowed workload label.") }
        foreach ($metric in @('rto', 'rpo')) {
            $text = Get-RecoveryMember -Record $row -Name $metric
            if ($null -eq $text) { continue }
            if ($text -isnot [string]) { throw (Get-RecoveryErrorRecord -ErrorId 'InvalidTarget' -Message "Target row ${index}: member '$metric' must be a text or null.") }
            $span = ConvertTo-DurationSpan -Value $text
            if ($null -eq $span) {
                throw (Get-RecoveryErrorRecord -ErrorId 'InvalidTarget' -Message "Target row ${index}: member '$metric' is not a valid duration.$(Get-SafeValueHint -Value $text)")
            }
            if (-not $byWorkload.ContainsKey($label)) { $byWorkload[$label] = @{ rto = $null; rpo = $null } }
            $current = $byWorkload[$label][$metric]
            if ($null -eq $current -or $span.TotalSeconds -lt $current) { $byWorkload[$label][$metric] = $span.TotalSeconds }
        }
    }
    $byWorkload
}

function Read-EstimateList {
    # The estimates as seconds per workload and clock: rows {clock, valueSeconds, workload?}. A clock appears once per workload.
    [CmdletBinding()]
    param([AllowNull()][object]$Value)

    $byWorkload = [System.Collections.Generic.Dictionary[string, hashtable]]::new([System.StringComparer]::Ordinal)
    if ($null -eq $Value) { return $byWorkload }
    if (-not (Test-RecoveryList -Value $Value)) { throw (Get-RecoveryErrorRecord -ErrorId 'InvalidEstimate' -Message "Member 'Estimates' is not a list of rows.") }
    $index = 0
    foreach ($row in $Value) {
        $index++
        if (-not (Test-RecoveryRecord -Value $row)) { throw (Get-RecoveryErrorRecord -ErrorId 'InvalidEstimate' -Message "Estimate row $index is not an object.") }
        $clock = Get-RecoveryMember -Record $row -Name 'clock'
        if ($clock -isnot [string] -or -not $script:EstimateClock.Contains($clock)) {
            throw (Get-RecoveryErrorRecord -ErrorId 'InvalidEstimate' -Message "Estimate row ${index}: member 'clock' is not rtoData, rtoApp or rpo.")
        }
        $seconds = ConvertTo-FiniteNumber -Value (Get-RecoveryMember -Record $row -Name 'valueSeconds')
        if ($null -eq $seconds -or $seconds -lt 0) {
            throw (Get-RecoveryErrorRecord -ErrorId 'InvalidEstimate' -Message "Estimate row ${index}: member 'valueSeconds' is not a finite number of seconds, zero or more.")
        }
        $label = ConvertTo-WorkloadLabel -Value (Get-RecoveryMember -Record $row -Name 'workload')
        if ($null -eq $label) { throw (Get-RecoveryErrorRecord -ErrorId 'InvalidEstimate' -Message "Estimate row ${index}: member 'workload' is not an allowed workload label.") }
        if (-not $byWorkload.ContainsKey($label)) { $byWorkload[$label] = @{} }
        if ($byWorkload[$label].ContainsKey($clock)) {
            throw (Get-RecoveryErrorRecord -ErrorId 'InvalidEstimate' -Message "Estimate row ${index}: member 'clock' repeats a clock for the same workload.")
        }
        $byWorkload[$label][$clock] = $seconds
    }
    $byWorkload
}

function Read-WorkloadList {
    # The results that are attributed to a workload: rows {workload, results[]}. A workload name appears once.
    [CmdletBinding()]
    param([AllowNull()][object]$Value)

    $byLabel = [System.Collections.Generic.Dictionary[string, object]]::new([System.StringComparer]::Ordinal)
    if ($null -eq $Value) { return $byLabel }
    if (-not (Test-RecoveryList -Value $Value)) { throw (Get-RecoveryErrorRecord -ErrorId 'InvalidResult' -Message "Member 'Workloads' is not a list of rows.") }
    $index = 0
    foreach ($row in $Value) {
        $index++
        if (-not (Test-RecoveryRecord -Value $row)) { throw (Get-RecoveryErrorRecord -ErrorId 'InvalidResult' -Message "Workload row $index is not an object.") }
        $label = ConvertTo-WorkloadLabel -Value (Get-RecoveryMember -Record $row -Name 'workload')
        if ($null -eq $label) { throw (Get-RecoveryErrorRecord -ErrorId 'InvalidResult' -Message "Workload row ${index}: member 'workload' is not an allowed workload label.") }
        if ($byLabel.ContainsKey($label)) { throw (Get-RecoveryErrorRecord -ErrorId 'InvalidResult' -Message "Workload row ${index}: member 'workload' repeats a workload.") }
        $results = Get-RecoveryMember -Record $row -Name 'results'
        $byLabel[$label] = if ($null -eq $results) { , @() } else { Read-ResultList -Value $results -Prefix "Workload row ${index}, " -ListName 'results' }
    }
    $byLabel
}

# ---- the clocks ----

function Compare-ClockMeasurement {
    # The order of two measurements of one name: the better rank first, then the module id in the ordinal order, then the smaller value, then the source name.
    [CmdletBinding()]
    [OutputType([int])]
    param([Parameter(Mandatory)][hashtable]$Left, [Parameter(Mandatory)][hashtable]$Right)

    $byRank = ([int]$Left['Rank']).CompareTo([int]$Right['Rank'])
    if ($byRank -ne 0) { return $byRank }
    $byModule = [string]::CompareOrdinal([string]$Left['ModuleId'], [string]$Right['ModuleId'])
    if ($byModule -ne 0) { return [math]::Sign($byModule) }
    $byValue = if ([string]::Equals([string]$Left['Kind'], 'utc', [System.StringComparison]::Ordinal)) { ([datetimeoffset]$Left['Instant']).UtcTicks.CompareTo(([datetimeoffset]$Right['Instant']).UtcTicks) }
    else { ([double]$Left['Seconds']).CompareTo([double]$Right['Seconds']) }
    if ($byValue -ne 0) { return $byValue }
    [math]::Sign([string]::CompareOrdinal([string]$Left['Source'], [string]$Right['Source']))
}

function Select-ClockMeasurement {
    # The best measurement of one name among the results of a scope, or $null.
    [CmdletBinding()]
    param([Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Record, [Parameter(Mandatory)][string]$Name)

    $best = $null
    foreach ($result in $Record) {
        foreach ($measurement in $result['Measurement']) {
            if (-not [string]::Equals([string]$measurement['Name'], $Name, [System.StringComparison]::Ordinal)) { continue }
            if ($null -eq $best -or (Compare-ClockMeasurement -Left $measurement -Right $best) -lt 0) { $best = $measurement }
        }
    }
    $best
}

function Get-WeakerSource {
    # The weaker of two sources: the worse rank; between two sources of one rank the name that sorts first in the ordinal order (a default of this implementation).
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][string]$Left, [Parameter(Mandatory)][string]$Right)

    if ($script:SourceRank[$Left] -gt $script:SourceRank[$Right]) { return $Left }
    if ($script:SourceRank[$Right] -gt $script:SourceRank[$Left]) { return $Right }
    if ([string]::CompareOrdinal($Left, $Right) -le 0) { return $Left }
    $Right
}

function Get-EmptyClock {
    # A clock with no value: null, the source, confidence and bound none, and the reason. An inverted pair keeps its two instants and counts as a measurement.
    [CmdletBinding()]
    param([ValidateSet('not-measured', 'clock-order', IgnoreCase = $false)][string]$Reason = 'not-measured', [AllowNull()][object]$Start = $null, [AllowNull()][object]$End = $null)

    @{
        Value = $null; Start = $Start; End = $End; Source = 'none'; Confidence = 'none'; Bound = 'none'
        Reason = $Reason; Measured = [string]::Equals($Reason, 'clock-order', [System.StringComparison]::Ordinal)
    }
}

function Get-SpanClock {
    # The clock from a start measurement to an end measurement: the value, the weaker of the two sources and its confidence, and the bound.
    [CmdletBinding()]
    param([Parameter(Mandatory)][hashtable]$Start, [Parameter(Mandatory)][hashtable]$End, [Parameter(Mandatory)][bool]$LowerBound)

    $startInstant = [datetimeoffset]$Start['Instant']
    $endInstant = [datetimeoffset]$End['Instant']
    $span = $endInstant - $startInstant
    if ($span.Ticks -lt 0) { return Get-EmptyClock -Reason 'clock-order' -Start $startInstant -End $endInstant }
    $source = Get-WeakerSource -Left ([string]$Start['Source']) -Right ([string]$End['Source'])
    @{
        Value = [math]::Round($span.TotalSeconds, 7); Start = $startInstant; End = $endInstant; Source = $source; Confidence = $script:SourceConfidence[$source]
        Bound = $(if ($LowerBound) { 'lower-bound' } else { 'exact' }); Reason = $null; Measured = $true
    }
}

function Get-DurationClock {
    # The clock that a measurement in seconds gives (the age of the recovery point, the replication RPO): its value, source and confidence as given, bound exact.
    [CmdletBinding()]
    param([Parameter(Mandatory)][hashtable]$Measurement)

    $seconds = [double]$Measurement['Seconds']
    if ($seconds -lt 0) { return Get-EmptyClock -Reason 'clock-order' }
    @{
        Value = $seconds; Start = $null; End = $null; Source = $Measurement['Source']; Confidence = $script:SourceConfidence[[string]$Measurement['Source']]
        Bound = 'exact'; Reason = $null; Measured = $true
    }
}

function Get-EstimateClock {
    [CmdletBinding()]
    param([Parameter(Mandatory)][double]$Seconds)

    @{
        Value = $Seconds; Start = $null; End = $null; Source = 'estimate'; Confidence = $script:SourceConfidence['estimate']
        Bound = 'exact'; Reason = $null; Measured = $false
    }
}

function Get-ClockSet {
    # The three clocks of one scope from its results and its estimates (clock name to seconds). T0 is restore.requested, else restore.job.started; RTO-data ends at
    # restore.data.ready, else restore.job.completed; RTO-app ends at app.ready; the RPO is the age, else T0 minus the creation time, else the replication RPO. A fallback
    # start or end makes an RTO a lower bound; the RPO stays exact. A clock with no measurement takes its estimate.
    [CmdletBinding()]
    param([Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Record, [Parameter(Mandatory)][hashtable]$Estimate)

    $pick = @{}
    foreach ($name in $script:ClockUnit.Keys) { $pick[$name] = Select-ClockMeasurement -Record $Record -Name $name }
    $start = $pick['restore.requested']
    $startFallback = $false
    if ($null -eq $start -and $null -ne $pick['restore.job.started']) { $start = $pick['restore.job.started']; $startFallback = $true }
    $end = $pick['restore.data.ready']
    $endFallback = $false
    if ($null -eq $end -and $null -ne $pick['restore.job.completed']) { $end = $pick['restore.job.completed']; $endFallback = $true }

    $rtoData = Get-EmptyClock
    if ($null -ne $start -and $null -ne $end) { $rtoData = Get-SpanClock -Start $start -End $end -LowerBound ($startFallback -or $endFallback) }
    $rtoApp = Get-EmptyClock
    if ($null -ne $start -and $null -ne $pick['app.ready']) { $rtoApp = Get-SpanClock -Start $start -End $pick['app.ready'] -LowerBound $startFallback }
    $rpo = Get-EmptyClock
    if ($null -ne $pick['restore.recoverypoint.age']) { $rpo = Get-DurationClock -Measurement $pick['restore.recoverypoint.age'] }
    elseif ($null -ne $start -and $null -ne $pick['restore.recoverypoint.created']) { $rpo = Get-SpanClock -Start $pick['restore.recoverypoint.created'] -End $start -LowerBound $false }
    elseif ($null -ne $pick['replication.rpo']) { $rpo = Get-DurationClock -Measurement $pick['replication.rpo'] }

    $clocks = @{ RtoData = $rtoData; RtoApp = $rtoApp; Rpo = $rpo }
    foreach ($pair in @(@('RtoData', 'rtoData'), @('RtoApp', 'rtoApp'), @('Rpo', 'rpo'))) {
        if (-not $clocks[$pair[0]]['Measured'] -and $Estimate.ContainsKey($pair[1])) { $clocks[$pair[0]] = Get-EstimateClock -Seconds ([double]$Estimate[$pair[1]]) }
    }
    $clocks['Start'] = if ($null -ne $start) { [datetimeoffset]$start['Instant'] } else { $null }
    $clocks
}

function Get-ScopeEstimate {
    # The estimate of each clock for one workload: the row that names the workload, else the drill-level row.
    [CmdletBinding()]
    param([Parameter(Mandatory)][System.Collections.Generic.Dictionary[string, hashtable]]$Map, [Parameter(Mandatory)][string]$Label)

    $scope = @{}
    foreach ($clock in @('rtoData', 'rtoApp', 'rpo')) {
        if ($Map.ContainsKey($Label) -and $Map[$Label].ContainsKey($clock)) { $scope[$clock] = $Map[$Label][$clock] }
        elseif ($Map.ContainsKey($script:DrillLabel) -and $Map[$script:DrillLabel].ContainsKey($clock)) { $scope[$clock] = $Map[$script:DrillLabel][$clock] }
    }
    $scope
}

# ---- the comparison (the clock rules verdicts, the target rules basis) ----

function Get-MetricClock {
    # The clock that a metric is compared with. rpo: the RPO clock. rto: RTO-app when it has a measured value, else RTO-data when it has one, and only when neither has,
    # an estimate (RTO-app first, then RTO-data); with no value at all the basis is rto-app and its reason is the reason of that clock.
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Metric, [Parameter(Mandatory)][hashtable]$ClockSet)

    if ([string]::Equals($Metric, 'rpo', [System.StringComparison]::Ordinal)) { return @{ Basis = 'rpo'; Clock = $ClockSet['Rpo'] } }
    $app = $ClockSet['RtoApp']
    $data = $ClockSet['RtoData']
    if ($app['Measured'] -and $null -ne $app['Value']) { return @{ Basis = 'rto-app'; Clock = $app } }
    if ($data['Measured'] -and $null -ne $data['Value']) { return @{ Basis = 'rto-data'; Clock = $data } }
    if ($null -ne $app['Value']) { return @{ Basis = 'rto-app'; Clock = $app } }
    if ($null -ne $data['Value']) { return @{ Basis = 'rto-data'; Clock = $data } }
    @{ Basis = 'rto-app'; Clock = $app }
}

function Get-Verdict {
    # The verdict of a value against a target by the table of the clock rules: first match wins.
    [CmdletBinding()]
    param(
        [AllowNull()][object]$Value, [AllowNull()][object]$Target, [Parameter(Mandatory)][string]$Bound,
        [Parameter(Mandatory)][string]$Confidence, [AllowNull()][string]$ClockReason
    )

    $against = if ($null -eq $Value) { 'no-value' } elseif ($null -eq $Target) { 'no-target' } elseif ([double]$Value -gt [double]$Target) { 'above' } else { 'within' }
    foreach ($row in $script:VerdictTable) {
        if (-not [string]::Equals($row['Against'], $against, [System.StringComparison]::Ordinal)) { continue }
        if (-not [string]::Equals($row['Bound'], '*', [System.StringComparison]::Ordinal) -and -not [string]::Equals($row['Bound'], $Bound, [System.StringComparison]::Ordinal)) { continue }
        if (-not [string]::Equals($row['Confidence'], '*', [System.StringComparison]::Ordinal) -and -not [string]::Equals($row['Confidence'], $Confidence, [System.StringComparison]::Ordinal)) { continue }
        $reason = $row['Reason']
        if ($null -ne $reason -and [string]::Equals($reason, 'clock', [System.StringComparison]::Ordinal)) { $reason = $ClockReason }
        return @{ Verdict = $row['Verdict']; Reason = $reason }
    }
    throw [System.InvalidOperationException]::new('The verdict table has no row for this case.')
}

function Get-ComparisonRow {
    # One comparison row as a dictionary (the numbers stay numbers until the object is built).
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Workload, [Parameter(Mandatory)][string]$Metric, [AllowNull()][object]$Target, [Parameter(Mandatory)][hashtable]$ClockSet)

    $selected = Get-MetricClock -Metric $Metric -ClockSet $ClockSet
    $clock = $selected['Clock']
    $verdict = Get-Verdict -Value $clock['Value'] -Target $Target -Bound ([string]$clock['Bound']) -Confidence ([string]$clock['Confidence']) -ClockReason $clock['Reason']
    @{
        Workload = $Workload; Metric = $Metric; Basis = $selected['Basis']; Target = $Target; Value = $clock['Value']; Verdict = $verdict['Verdict']; Reason = $verdict['Reason']
        Source = $clock['Source']; Confidence = $clock['Confidence']; Bound = $clock['Bound']
    }
}

function Select-WorstRow {
    # The worst case of a metric across its rows, which arrive in workload order: the missed row with the largest overrun (value minus target, in seconds), else the first
    # unknown row, else the met row with the least margin (target minus value). A tie goes to the earlier workload.
    [CmdletBinding()]
    param([Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Candidate)

    $worst = $null
    foreach ($row in $Candidate) {
        if (-not [string]::Equals([string]$row['Verdict'], 'missed', [System.StringComparison]::Ordinal)) { continue }
        if ($null -eq $worst -or ([double]$row['Value'] - [double]$row['Target']) -gt ([double]$worst['Value'] - [double]$worst['Target'])) { $worst = $row }
    }
    if ($null -ne $worst) { return $worst }
    foreach ($row in $Candidate) { if ([string]::Equals([string]$row['Verdict'], 'unknown', [System.StringComparison]::Ordinal)) { return $row } }
    foreach ($row in $Candidate) {
        if ($null -eq $worst -or ([double]$row['Target'] - [double]$row['Value']) -lt ([double]$worst['Target'] - [double]$worst['Value'])) { $worst = $row }
    }
    $worst
}

# ---- the output ----

function Format-OutputInstant {
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][datetimeoffset]$Value)

    $Value.UtcDateTime.ToString("yyyy-MM-dd'T'HH:mm:ss.FFFFFFF'Z'", $script:Invariant)
}

function ConvertTo-ClockObject {
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([Parameter(Mandatory)][hashtable]$Clock)

    $members = [ordered]@{ valueSeconds = $Clock['Value'] }
    if ($null -ne $Clock['Start']) { $members['startedAt'] = Format-OutputInstant -Value ([datetimeoffset]$Clock['Start']) }
    if ($null -ne $Clock['End']) { $members['endedAt'] = Format-OutputInstant -Value ([datetimeoffset]$Clock['End']) }
    $members['source'] = $Clock['Source']
    $members['confidence'] = $Clock['Confidence']
    $members['bound'] = $Clock['Bound']
    if ($null -ne $Clock['Reason']) { $members['reason'] = $Clock['Reason'] }
    [pscustomobject]$members
}

function ConvertTo-RowObject {
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([Parameter(Mandatory)][hashtable]$Row)

    $members = [ordered]@{
        workload = $Row['Workload']; metric = $Row['Metric']; basis = $Row['Basis']; targetSeconds = $Row['Target']; valueSeconds = $Row['Value']; verdict = $Row['Verdict']
    }
    if ($null -ne $Row['Reason']) { $members['reason'] = $Row['Reason'] }
    $members['source'] = $Row['Source']
    $members['confidence'] = $Row['Confidence']
    $members['bound'] = $Row['Bound']
    [pscustomobject]$members
}

function Get-MeasuredRecovery {
    <#
    .SYNOPSIS
        The measured recovery clocks of a drill and their comparison with the targets.

    .DESCRIPTION
        -Results is a list of stage-module results (dictionaries or objects). -Targets is a list of rows {workload, rto, rpo}; a workload that is absent or empty is the drill as a
        whole. -Estimates is a list of rows {clock, valueSeconds, workload?} with the clock rtoData, rtoApp or rpo; an estimate is used only for a clock that has no measurement
        and never yields met. -Workloads is a list of rows {workload, results[]}: a workload with results takes its clocks from those results alone, any other workload from -Results.

        Invalid input is a terminating error: InvalidResult, InvalidTarget or InvalidEstimate.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][AllowEmptyCollection()][object]$Results,
        [Parameter(Mandatory)][AllowEmptyCollection()][object]$Targets,
        [object]$Estimates,
        [object]$Workloads
    )

    $drillRecord = Read-ResultList -Value $Results -Prefix '' -ListName 'Results'
    $targetMap = Read-TargetList -Value $Targets
    $estimateMap = Read-EstimateList -Value $Estimates
    $workloadMap = Read-WorkloadList -Value $Workloads

    $drillClocks = Get-ClockSet -Record $drillRecord -Estimate (Get-ScopeEstimate -Map $estimateMap -Label $script:DrillLabel)
    $labels = [string[]]@($targetMap.Keys)
    [array]::Sort($labels, [System.StringComparer]::Ordinal)
    $rows = [System.Collections.Generic.List[object]]::new()
    foreach ($label in $labels) {
        $record = $drillRecord
        if ($workloadMap.ContainsKey($label) -and @($workloadMap[$label]).Count -gt 0) { $record = $workloadMap[$label] }
        $clocks = Get-ClockSet -Record $record -Estimate (Get-ScopeEstimate -Map $estimateMap -Label $label)
        foreach ($metric in @('rpo', 'rto')) {
            $target = $targetMap[$label][$metric]
            if ($null -eq $target) { continue }
            $rows.Add((Get-ComparisonRow -Workload $label -Metric $metric -Target $target -ClockSet $clocks))
        }
    }

    $worst = @{}
    foreach ($metric in @('rto', 'rpo')) {
        $metricRows = @($rows | Where-Object { [string]::Equals([string]$_['Metric'], $metric, [System.StringComparison]::Ordinal) })
        if ($metricRows.Count -gt 0) { $worst[$metric] = ConvertTo-RowObject -Row (Select-WorstRow -Candidate $metricRows) }
        else {
            $worst[$metric] = $null
            $noTarget = Get-ComparisonRow -Workload $script:DrillLabel -Metric $metric -Target $null -ClockSet $drillClocks
            if ($null -ne $noTarget['Value']) { $worst[$metric] = ConvertTo-RowObject -Row $noTarget }
        }
    }

    [pscustomobject][ordered]@{
        schemaVersion = '1.0'
        t0            = $(if ($null -ne $drillClocks['Start']) { Format-OutputInstant -Value ([datetimeoffset]$drillClocks['Start']) } else { $null })
        clocks        = [pscustomobject][ordered]@{
            rtoData = ConvertTo-ClockObject -Clock $drillClocks['RtoData']
            rtoApp  = ConvertTo-ClockObject -Clock $drillClocks['RtoApp']
            rpo     = ConvertTo-ClockObject -Clock $drillClocks['Rpo']
        }
        comparison    = [object[]]@($rows | ForEach-Object { ConvertTo-RowObject -Row $_ })
        drill         = [pscustomobject][ordered]@{ rto = $worst['rto']; rpo = $worst['rpo'] }
    }
}

# ---- the targets of a manifest ----

function Get-PolicyNameHint {
    # " (name: x)" when the name of a policy is at most 32 characters of letters, digits and . + -; an empty text for every other name, so that no name that the operator chose
    # (a name with a space, a GUID, a long text) reaches a message.
    [CmdletBinding()]
    [OutputType([string])]
    param([AllowNull()][object]$Name)

    if ($Name -is [string] -and $Name -cmatch $script:SafeValuePattern) { return " (name: $Name)" }
    ''
}

function Get-PolicyListedName {
    # What policies[] holds for a policy: its name when the name is a safe hint, else the 1-based index of the policy as text.
    [CmdletBinding()]
    [OutputType([string])]
    param([AllowNull()][object]$Name, [Parameter(Mandatory)][int]$Index)

    if ($Name -is [string] -and $Name -cmatch $script:SafeValuePattern) { return $Name }
    $Index.ToString($script:Invariant)
}

function Read-ManifestDocument {
    # The document of one JSON file, read with a .NET read. ManifestFormat for a YAML path (no runtime script parses YAML; the extension decides and the file is not read), a file that
    # cannot be read, text that is no JSON and a JSON value that is no object. A message never holds a path or a word of the file.
    [CmdletBinding()]
    [OutputType([object])]
    param([Parameter(Mandatory)][string]$Path, [Parameter(Mandatory)][string]$FullPath)

    $extension = [System.IO.Path]::GetExtension($Path)
    if ([string]::Equals($extension, '.yaml', [System.StringComparison]::OrdinalIgnoreCase) -or [string]::Equals($extension, '.yml', [System.StringComparison]::OrdinalIgnoreCase)) {
        throw (Get-RecoveryErrorRecord -ErrorId 'ManifestFormat' -Message 'The manifest file is a YAML file: no script of the pipeline reads YAML, so give the manifest as JSON.')
    }
    try { $text = [System.IO.File]::ReadAllText($FullPath, [System.Text.UTF8Encoding]::new($false, $true)) }
    catch { throw (Get-RecoveryErrorRecord -ErrorId 'ManifestFormat' -Message 'The manifest file cannot be read.') }
    if ([string]::IsNullOrWhiteSpace($text)) { throw (Get-RecoveryErrorRecord -ErrorId 'ManifestFormat' -Message 'The manifest file is not valid JSON.') }
    try { $document = ConvertFrom-Json -InputObject $text -NoEnumerate -ErrorAction Stop }
    catch { throw (Get-RecoveryErrorRecord -ErrorId 'ManifestFormat' -Message 'The manifest file is not valid JSON.') }
    if (-not (Test-RecoveryRecord -Value $document)) { throw (Get-RecoveryErrorRecord -ErrorId 'ManifestFormat' -Message 'The manifest file is not a JSON object.') }
    $document
}

function Get-ManifestPolicyList {
    # The backupPolicies list of a document, or $null when it holds none: spec.backupPolicies of a CellManifest, else the same of the manifest that the document holds under manifest.
    # The list is handed back as the one value it is, so call this without @().
    [CmdletBinding()]
    param([Parameter(Mandatory)][object]$Document)

    $spec = Get-RecoveryMember -Record $Document -Name 'spec'
    if (-not (Test-RecoveryRecord -Value $spec)) {
        $inner = Get-RecoveryMember -Record $Document -Name 'manifest'
        $spec = $null
        if (Test-RecoveryRecord -Value $inner) { $spec = Get-RecoveryMember -Record $inner -Name 'spec' }
    }
    if (-not (Test-RecoveryRecord -Value $spec)) { return $null }
    $policies = Get-RecoveryMember -Record $spec -Name 'backupPolicies'
    if ($null -eq $policies) { return $null }
    if (-not (Test-RecoveryList -Value $policies)) { throw (Get-RecoveryErrorRecord -ErrorId 'InvalidTarget' -Message "Member 'backupPolicies' is not a list.") }
    , $policies
}

function Get-PolicyWorkload {
    # The workloads that one policy applies to: each name of targets[], or the workload drill when targets is absent, null or empty. A name has to be a text that is not empty and that
    # Get-MeasuredRecovery would accept as a label; the message names the policy and the 1-based position of the item and never the item. The list is distinct, in the order of the document.
    [CmdletBinding()]
    [OutputType([string[]])]
    param([Parameter(Mandatory)][object]$Policy, [Parameter(Mandatory)][string]$Where)

    $targets = Get-RecoveryMember -Record $Policy -Name 'targets'
    if ($null -eq $targets) { return , [string[]]@($script:DrillLabel) }
    if (-not (Test-RecoveryList -Value $targets)) { throw (Get-RecoveryErrorRecord -ErrorId 'InvalidTarget' -Message "${Where}: member 'targets' is not a list.") }
    if ($targets.Count -eq 0) { return , [string[]]@($script:DrillLabel) }
    $labels = [System.Collections.Generic.List[string]]::new()
    $position = 0
    foreach ($item in $targets) {
        $position++
        $label = $null
        if ($item -is [string] -and $item.Length -gt 0) { $label = ConvertTo-WorkloadLabel -Value $item }
        if ($null -eq $label) { throw (Get-RecoveryErrorRecord -ErrorId 'InvalidTarget' -Message "${Where}: member 'targets' item $position is not an allowed workload label.") }
        if (-not $labels.Contains($label)) { $labels.Add($label) }
    }
    , $labels.ToArray()
}

function Get-RecoveryTargets {
    <#
    .SYNOPSIS
        The targets of a manifest as rows {workload, rto, rpo, policies[]}, for Get-MeasuredRecovery and for the ScoreV2 input.

    .DESCRIPTION
        -Manifest is a document as an object or a dictionary (null is none), -Path one JSON file; a path that ends in .yaml or .yml is ManifestFormat, because no script of the pipeline
        parses YAML. The function reads spec.backupPolicies[] of a CellManifest, or of a document that holds one under manifest. A policy applies to each name of its targets[], or
        to the workload drill when the list is empty; when a workload appears in several policies the strictest target of each metric wins, compared in seconds through
        ConvertTo-RecoveryDuration, and the row keeps the raw text of that policy (a tie goes to the policy that comes first in the document). A row exists for a workload when at
        least one of its metrics has a value, the other metric is null, and policies[] holds the name of each policy that gave the workload a value, sorted in the ordinal order, a
        name that is not a safe hint (more than 32 characters or any character but letters, digits and . + -) replaced by the 1-based index of the policy as text. The rows are
        ordered by workload in the ordinal order. A manifest with no backupPolicies, a bare module map and a null manifest give an empty array.

        Every InvalidTarget names the policy by its 1-based index and shows its name and a value only when each is a safe hint. ManifestFormat is a manifest that cannot be read as a JSON
        document: a YAML path, a file that cannot be read, text that is no JSON, a JSON value that is no object. The list is handed back as the one value it is, so call this function by plain
        assignment, never through @( ) or a pipe.

    .PARAMETER Manifest
        The manifest document: an object or a dictionary. Null gives an empty array.

    .PARAMETER Path
        A JSON file. A relative path is read against the current location.
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseSingularNouns', '', Justification = 'The name is fixed by the callers of the library')]
    [CmdletBinding(DefaultParameterSetName = 'Manifest')]
    [OutputType([object[]])]
    param(
        [Parameter(Mandatory, ParameterSetName = 'Manifest')][AllowNull()][object]$Manifest,
        [Parameter(Mandatory, ParameterSetName = 'Path')][ValidateNotNullOrEmpty()][string]$Path
    )

    $document = $Manifest
    if ([string]::Equals($PSCmdlet.ParameterSetName, 'Path', [System.StringComparison]::Ordinal)) {
        $document = Read-ManifestDocument -Path $Path -FullPath $PSCmdlet.GetUnresolvedProviderPathFromPSPath($Path)
    }
    elseif ($null -eq $document) { return , [object[]]@() }
    elseif (-not (Test-RecoveryRecord -Value $document)) { throw (Get-RecoveryErrorRecord -ErrorId 'ManifestFormat' -Message 'The manifest is not a JSON object.') }

    $policies = Get-ManifestPolicyList -Document $document
    if ($null -eq $policies) { return , [object[]]@() }

    $table = [System.Collections.Generic.Dictionary[string, hashtable]]::new([System.StringComparer]::Ordinal)
    $index = 0
    foreach ($policy in $policies) {
        $index++
        if (-not (Test-RecoveryRecord -Value $policy)) { throw (Get-RecoveryErrorRecord -ErrorId 'InvalidTarget' -Message "Backup policy $index is not an object.") }
        $name = Get-RecoveryMember -Record $policy -Name 'name'
        $where = "Backup policy $index$(Get-PolicyNameHint -Name $name)"
        $value = @{}
        foreach ($metric in @('rto', 'rpo')) {
            $text = Get-RecoveryMember -Record $policy -Name $metric
            if ($null -eq $text) { continue }
            if ($text -isnot [string]) { throw (Get-RecoveryErrorRecord -ErrorId 'InvalidTarget' -Message "${where}: member '$metric' must be a text or null.") }
            $span = ConvertTo-DurationSpan -Value $text
            if ($null -eq $span) { throw (Get-RecoveryErrorRecord -ErrorId 'InvalidTarget' -Message "${where}: member '$metric' is not a valid duration.$(Get-SafeValueHint -Value $text)") }
            $value[$metric] = @{ Text = $text; Seconds = $span.TotalSeconds }
        }
        $workload = Get-PolicyWorkload -Policy $policy -Where $where
        if ($value.Count -eq 0) { continue }
        $listed = Get-PolicyListedName -Name $name -Index $index
        foreach ($label in $workload) {
            if (-not $table.ContainsKey($label)) { $table[$label] = @{ rto = $null; rpo = $null; policies = [System.Collections.Generic.List[string]]::new() } }
            foreach ($metric in $value.Keys) {
                $current = $table[$label][$metric]
                if ($null -eq $current -or $value[$metric].Seconds -lt $current.Seconds) { $table[$label][$metric] = $value[$metric] }
            }
            $table[$label].policies.Add($listed)
        }
    }

    $labels = [string[]]@($table.Keys)
    [array]::Sort($labels, [System.StringComparer]::Ordinal)
    $rows = [System.Collections.Generic.List[object]]::new()
    foreach ($label in $labels) {
        $entry = $table[$label]
        $names = $entry.policies.ToArray()
        [array]::Sort($names, [System.StringComparer]::Ordinal)
        $rows.Add([pscustomobject][ordered]@{
                workload = $label
                rto      = $(if ($null -ne $entry.rto) { $entry.rto.Text } else { $null })
                rpo      = $(if ($null -ne $entry.rpo) { $entry.rpo.Text } else { $null })
                policies = [string[]]$names
            })
    }
    , $rows.ToArray()
}

# ---- the telemetry objects of the columns MeasuredRto and MeasuredRpo ----

$script:TelemetryMaxBytes = 8192
$script:TelemetryMaxWorkloads = 50
$script:TelemetryRowMember = [string[]]@('workload', 'metric', 'basis', 'targetSeconds', 'valueSeconds', 'verdict', 'source', 'confidence', 'bound')
$script:TelemetryVerdict = [string[]]@('met', 'missed', 'unknown')
$script:TelemetryVerdictRank = [System.Collections.Generic.Dictionary[string, int]]::new([System.StringComparer]::Ordinal)
$script:TelemetryVerdictRank.Add('missed', 0)
$script:TelemetryVerdictRank.Add('unknown', 1)
$script:TelemetryVerdictRank.Add('met', 2)
$script:TelemetryRowSource = [string[]]@('platform', 'in-guest', 'forge-timer', 'estimate', 'none')
$script:TelemetryRowConfidence = [string[]]@('high', 'medium', 'low', 'none')
$script:TelemetryRowBound = [string[]]@('exact', 'lower-bound', 'none')
$script:TelemetryRowReason = [string[]]@('not-measured', 'no-target', 'estimate', 'lower-bound', 'clock-order', 'invalid-target')
$script:TelemetryRowBasis = @{ rto = [string[]]@('rto-app', 'rto-data'); rpo = [string[]]@('rpo') }

function Get-RecoveryMemberName {
    # The member names of a dictionary or a custom object. GetEnumerator, not .Keys: a dictionary that holds a key named Keys answers .Keys with that key's value.
    [CmdletBinding()]
    [OutputType([string[]])]
    param([Parameter(Mandatory)][object]$Record)

    $names = [System.Collections.Generic.List[string]]::new()
    if ($Record -is [System.Collections.IDictionary]) {
        foreach ($pair in $Record.GetEnumerator()) { $names.Add([string]$pair.Key) }
    }
    else {
        foreach ($property in $Record.PSObject.Properties) { $names.Add($property.Name) }
    }
    , $names.ToArray()
}

function Test-TelemetryWord {
    # True when the value is a string equal, ordinally, to one of the words (a culture compare lets an invisible character through).
    [CmdletBinding()]
    [OutputType([bool])]
    param([AllowNull()][object]$Value, [Parameter(Mandatory)][string[]]$Allowed)

    if ($Value -isnot [string]) { return $false }
    foreach ($word in $Allowed) { if ([string]::Equals($Value, $word, [System.StringComparison]::Ordinal)) { return $true } }
    $false
}

function Get-TelemetryRowProblem {
    # The first thing that is wrong with a comparison row of the metric, as a phrase that names a member and never a value, or $null when it is a row of the measured-recovery schema: the closed member
    # set, the words, the numbers of seconds from 0 up or null, the reason exactly when the verdict is unknown, and the pairs of the schema (no value and no source, no target and no-target).
    [CmdletBinding()]
    [OutputType([string])]
    param([AllowNull()][object]$Row, [Parameter(Mandatory)][string]$Metric)

    if (-not (Test-RecoveryRecord -Value $Row)) { return 'is not an object' }
    $names = Get-RecoveryMemberName -Record $Row
    foreach ($name in $script:TelemetryRowMember) { if ($names -cnotcontains $name) { return "has no member $name" } }
    foreach ($name in $names) { if ($name -cne 'reason' -and $script:TelemetryRowMember -cnotcontains $name) { return 'has a member that a comparison row does not have' } }
    $label = Get-RecoveryMember -Record $Row -Name 'workload'
    if ($label -isnot [string] -or $label.Length -eq 0 -or $null -eq (ConvertTo-WorkloadLabel -Value $label)) { return 'has a workload that is not a usable label' }
    if (-not (Test-TelemetryWord -Value (Get-RecoveryMember -Record $Row -Name 'metric') -Allowed @($Metric))) { return 'is not a row of the metric' }
    if (-not (Test-TelemetryWord -Value (Get-RecoveryMember -Record $Row -Name 'basis') -Allowed $script:TelemetryRowBasis[$Metric])) { return 'has a basis that does not belong to the metric' }
    $verdict = Get-RecoveryMember -Record $Row -Name 'verdict'
    if (-not (Test-TelemetryWord -Value $verdict -Allowed $script:TelemetryVerdict)) { return 'has a verdict that is not met, missed or unknown' }
    if (-not (Test-TelemetryWord -Value (Get-RecoveryMember -Record $Row -Name 'source') -Allowed $script:TelemetryRowSource)) { return 'has a source that is not one of the known sources' }
    if (-not (Test-TelemetryWord -Value (Get-RecoveryMember -Record $Row -Name 'confidence') -Allowed $script:TelemetryRowConfidence)) { return 'has a confidence that is not one of the known levels' }
    if (-not (Test-TelemetryWord -Value (Get-RecoveryMember -Record $Row -Name 'bound') -Allowed $script:TelemetryRowBound)) { return 'has a bound that is not exact, lower-bound or none' }
    foreach ($name in 'valueSeconds', 'targetSeconds') {
        $number = Get-RecoveryMember -Record $Row -Name $name
        if ($null -ne $number) {
            $seconds = ConvertTo-FiniteNumber -Value $number
            if ($null -eq $seconds -or $seconds -lt 0) { return "has $name that is neither a finite number of seconds from 0 up nor null" }
        }
    }
    $value = Get-RecoveryMember -Record $Row -Name 'valueSeconds'
    $target = Get-RecoveryMember -Record $Row -Name 'targetSeconds'
    $hasReason = $names -ccontains 'reason'
    $reason = $(if ($hasReason) { Get-RecoveryMember -Record $Row -Name 'reason' } else { $null })
    if ([string]::Equals($verdict, 'unknown', [System.StringComparison]::Ordinal)) {
        if (-not $hasReason -or -not (Test-TelemetryWord -Value $reason -Allowed $script:TelemetryRowReason)) { return 'needs a reason, one of the six words, when the verdict is unknown' }
    }
    elseif ($hasReason) { return 'has a reason although the verdict is not unknown' }
    elseif ($null -eq $value -or $null -eq $target) { return 'needs both numbers of seconds when the verdict is met or missed' }
    $source = Get-RecoveryMember -Record $Row -Name 'source'
    $confidence = Get-RecoveryMember -Record $Row -Name 'confidence'
    $bound = Get-RecoveryMember -Record $Row -Name 'bound'
    $none = @($source, $confidence, $bound | Where-Object { [string]::Equals($_, 'none', [System.StringComparison]::Ordinal) }).Count
    if ($null -eq $value -and $none -ne 3) { return 'has no value but a source, a confidence or a bound' }
    if ($null -ne $value -and $none -ne 0) { return 'has a value but no source, no confidence or no bound' }
    if ($null -eq $target -and (-not [string]::Equals($verdict, 'unknown', [System.StringComparison]::Ordinal) -or -not [string]::Equals($reason, 'no-target', [System.StringComparison]::Ordinal))) { return 'has no target but a verdict other than unknown with the reason no-target' }
    if ($null -ne $target -and $hasReason -and [string]::Equals($reason, 'no-target', [System.StringComparison]::Ordinal)) { return 'has the reason no-target although it has a target' }
    $null
}

function ConvertTo-TelemetryNumber {
    # A number of seconds for the JSON of the column: a whole number is written without a fraction (a [long]), any other number as it is, and null stays null.
    [CmdletBinding()]
    param([AllowNull()][object]$Value)

    $seconds = ConvertTo-FiniteNumber -Value $Value
    if ($null -eq $seconds) { return $null }
    if ($seconds -eq [math]::Floor($seconds) -and [math]::Abs($seconds) -lt 1e15) { return [long]$seconds }
    $seconds
}

function ConvertTo-MeasuredTelemetry {
    <#
    .SYNOPSIS
        The telemetry object of one metric, for the column MeasuredRto or MeasuredRpo, built from the measured-recovery object.

    .DESCRIPTION
        -Measured is the object that Get-MeasuredRecovery returns (dictionaries or custom objects; what ConvertFrom-Json gives is one). The result is
        {basis, valueSeconds, targetSeconds, verdict, reason?, source, confidence, bound, byWorkload[{workload, valueSeconds, targetSeconds, verdict}]}: the row drill.rto or
        drill.rpo with its own words and numbers, and the comparison rows of the same metric. Nothing is recomputed: basis, reason, source, confidence and bound are copied as the row holds
        them, valueSeconds and targetSeconds are null (never 0) where the row has none, and reason is present exactly when the verdict is unknown. byWorkload holds at most 50 entries,
        the worst verdict first (missed, then unknown, then met) and then the workload by ordinal order, so the input order never matters. The object is measured as the UTF-8 byte count
        of its compact JSON: more than 8192 bytes is the typed error TelemetryTooLarge. A drill row that is null gives $null: nothing was measured for the metric.

        An object that is not a measured-recovery object (no drill, a row that is not a row of the schema, a comparison that is not a list) is the typed error InvalidResult. A message names a
        member and a 1-based index and never a value. The function is pure and the sender (Send-ValidationTelemetry) checks what it builds again.

    .PARAMETER Measured
        The measured-recovery object.

    .PARAMETER Metric
        rto or rpo, in lower case.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][AllowNull()][object]$Measured,
        [Parameter(Mandatory)][ValidateSet('rto', 'rpo', IgnoreCase = $false)][string]$Metric
    )

    if (-not (Test-RecoveryRecord -Value $Measured)) { throw (Get-RecoveryErrorRecord -ErrorId 'InvalidResult' -Message 'Measured must be the object that Get-MeasuredRecovery returns.') }
    $drill = Get-RecoveryMember -Record $Measured -Name 'drill'
    if (-not (Test-RecoveryRecord -Value $drill) -or (Get-RecoveryMemberName -Record $drill) -cnotcontains $Metric) {
        throw (Get-RecoveryErrorRecord -ErrorId 'InvalidResult' -Message "Measured.drill must be an object with the member $Metric.")
    }
    $row = Get-RecoveryMember -Record $drill -Name $Metric
    if ($null -eq $row) { return $null }
    $problem = Get-TelemetryRowProblem -Row $row -Metric $Metric
    if ($null -ne $problem) { throw (Get-RecoveryErrorRecord -ErrorId 'InvalidResult' -Message "Measured.drill.$Metric $problem.") }

    $comparison = Get-RecoveryMember -Record $Measured -Name 'comparison'
    $entries = [System.Collections.Generic.List[object]]::new()
    if ($null -ne $comparison) {
        if (-not (Test-RecoveryList -Value $comparison)) { throw (Get-RecoveryErrorRecord -ErrorId 'InvalidResult' -Message 'Measured.comparison must be a list.') }
        $index = 0
        foreach ($candidate in $comparison) {
            $index++
            $candidateMetric = $(if (Test-RecoveryRecord -Value $candidate) { Get-RecoveryMember -Record $candidate -Name 'metric' } else { $null })
            if (-not (Test-TelemetryWord -Value $candidateMetric -Allowed @('rto', 'rpo'))) { throw (Get-RecoveryErrorRecord -ErrorId 'InvalidResult' -Message "Measured.comparison[$index] is not a comparison row of the metric rto or rpo.") }
            $candidateProblem = Get-TelemetryRowProblem -Row $candidate -Metric $candidateMetric
            if ($null -ne $candidateProblem) { throw (Get-RecoveryErrorRecord -ErrorId 'InvalidResult' -Message "Measured.comparison[$index] $candidateProblem.") }
            if (-not [string]::Equals($candidateMetric, $Metric, [System.StringComparison]::Ordinal)) { continue }
            $entries.Add([pscustomobject]@{
                    Workload = [string](Get-RecoveryMember -Record $candidate -Name 'workload')
                    Value    = ConvertTo-TelemetryNumber -Value (Get-RecoveryMember -Record $candidate -Name 'valueSeconds')
                    Target   = ConvertTo-TelemetryNumber -Value (Get-RecoveryMember -Record $candidate -Name 'targetSeconds')
                    Verdict  = [string](Get-RecoveryMember -Record $candidate -Name 'verdict')
                })
        }
    }
    $entries.Sort([System.Comparison[object]] {
            param($left, $right)
            $byVerdict = $script:TelemetryVerdictRank[$left.Verdict] - $script:TelemetryVerdictRank[$right.Verdict]
            if ($byVerdict -ne 0) { return $byVerdict }
            $byLabel = [string]::CompareOrdinal($left.Workload, $right.Workload)
            if ($byLabel -ne 0) { return $byLabel }
            foreach ($member in 'Value', 'Target') {
                if ($null -eq $left.$member -and $null -ne $right.$member) { return -1 }
                if ($null -ne $left.$member -and $null -eq $right.$member) { return 1 }
                if ($null -ne $left.$member -and $left.$member -ne $right.$member) { return $(if ($left.$member -lt $right.$member) { -1 } else { 1 }) }
            }
            0
        })

    $valueSeconds = ConvertTo-TelemetryNumber -Value (Get-RecoveryMember -Record $row -Name 'valueSeconds')
    $targetSeconds = ConvertTo-TelemetryNumber -Value (Get-RecoveryMember -Record $row -Name 'targetSeconds')
    $members = [ordered]@{
        basis         = [string](Get-RecoveryMember -Record $row -Name 'basis')
        valueSeconds  = $valueSeconds
        targetSeconds = $targetSeconds
        verdict       = [string](Get-RecoveryMember -Record $row -Name 'verdict')
    }
    if ([string]::Equals($members['verdict'], 'unknown', [System.StringComparison]::Ordinal)) { $members['reason'] = [string](Get-RecoveryMember -Record $row -Name 'reason') }
    $members['source'] = [string](Get-RecoveryMember -Record $row -Name 'source')
    $members['confidence'] = [string](Get-RecoveryMember -Record $row -Name 'confidence')
    $members['bound'] = [string](Get-RecoveryMember -Record $row -Name 'bound')
    $members['byWorkload'] = [object[]]@($entries | Select-Object -First $script:TelemetryMaxWorkloads | ForEach-Object {
            [pscustomobject][ordered]@{ workload = $_.Workload; valueSeconds = $_.Value; targetSeconds = $_.Target; verdict = $_.Verdict }
        })
    $object = [pscustomobject]$members
    if ([System.Text.Encoding]::UTF8.GetByteCount((ConvertTo-Json -InputObject $object -Depth 10 -Compress)) -gt $script:TelemetryMaxBytes) {
        throw (Get-RecoveryErrorRecord -ErrorId 'TelemetryTooLarge' -Message "The telemetry object for $Metric is larger than $script:TelemetryMaxBytes bytes (the compact JSON in UTF-8): it needs fewer or shorter workload labels.")
    }
    $object
}

Export-ModuleMember -Function Get-MeasuredRecovery, Get-RecoveryTargets, ConvertTo-MeasuredTelemetry, ConvertTo-RecoveryDuration
