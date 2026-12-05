#Requires -Version 7.4

<#
.SYNOPSIS
    The scheduler of the drill lifecycle: reading spec.schedule, the cron windows, the idempotent trigger, and the claim, the heartbeat and
    the end of a scheduled run on the marker group.

.DESCRIPTION
    The pure part reads a CELL manifest into a schedule entry (ConvertTo-DrillScheduleEntry, Test-DrillScheduleSpec, Export-DrillSchedules,
    ConvertFrom-DrillScheduleExport), evaluates a five-field UTC cron (Test-CronMatch, Get-CronOccurrence), a blackout window (Test-BlackoutWindow) and the windows that
    are open now (Get-OpenWindows), and decides whether a real drill can run at all (Test-DrillDriverReady). Nothing of it calls Azure.

    The trigger protocol is one run id per window, Get-DrillRunId, and one marker group per run id, rg-forge-dt-<RunId>:
    the dispatcher starts the runner job only when Test-WindowStarted finds no marker (Invoke-DrillTrigger, Start-DrillRunnerExecution), and the runner claims the window
    by creating that group with its tags (Enter-DrillRun), renews its expiry while the drill runs (Send-DrillHeartbeat) and ends the claim (Exit-DrillRun). Every Azure call goes
    through Invoke-ScanAzRest with the -Context of New-DrillCallContext and an api-version of Get-DrillApiVersion. The run tags come from Get-ForgeRunTag with -Role drill-marker
    and the claim time as -Now, are passed on complete, and are never written by hand here. The coordination tags (forge-claimed-by, forge-claimed-utc,
    forge-heartbeat-utc, forge-window-start, forge-customer-id and forge-run-state) travel in a second map. A tag is written with the Tags API operation Merge and never
    Replace (the rule is documented by Learn, Tags - Update At Scope, and not yet measured live: a Merge adds a tag that is new by name and updates the value of an existing
    name, and the page names no removal of a tag that the body does not name).

    An instant that a tag or a query row carries is read with ConvertTo-TagInstantText only (a text of the form yyyy-MM-ddTHH:mm:ssZ, or the DateTime of kind Utc that
    ConvertFrom-Json makes of it); every other value is refused, never guessed. The cron grammar is that of the manifest-extension contract: five numeric fields with *, ranges, lists and steps, day of
    week 0 to 7 (0 and 7 are Sunday), no names, and a range written backwards is refused. When both the day of month and the day of week are restricted a day
    matches if either field matches, as cron does; a field that starts with * counts as not restricted.

    Typed errors (an ErrorRecord with the id DrillScheduleInvalid whose exception has a Reason; the message never repeats a refused value): run-id-mismatch, window-in-future,
    job-id, runner-not-manual, runner-has-secret, runner-template, target-invalid, protected-scope, arguments.
#>

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

Import-Module (Join-Path $PSScriptRoot 'DrillLifecycle.Common.psm1')
Import-Module (Join-Path $PSScriptRoot 'ScanEngine.Common.psm1')
Import-Module (Join-Path $PSScriptRoot 'ForgeRunTag.psm1')
Import-Module (Join-Path $PSScriptRoot 'ManifestExtension.psm1')
Import-Module (Join-Path $PSScriptRoot 'DrPipeline.Common.psm1')

if (-not ('DrillScheduleError' -as [type])) {
    Add-Type -TypeDefinition @'
public class DrillScheduleError : System.Exception {
    public string Reason { get; private set; }
    public DrillScheduleError(string reason, string message) : base(message) { Reason = reason; }
}
'@
}

# ---- constants ----
$script:Invariant = [System.Globalization.CultureInfo]::InvariantCulture
$script:InstantFormat = 'yyyy-MM-dd\THH:mm:ss\Z'
$script:IdPattern = '^[A-Za-z0-9][A-Za-z0-9._-]{0,79}\z'
$script:RegionPattern = '^[a-z][a-z0-9]{1,29}\z'
$script:GroupPattern = '^[A-Za-z0-9_().-]{1,90}\z'
$script:RunIdPattern = '^dr-[0-9]{8}-[0-9a-f]{8}\z'
$script:ExecutionPattern = '^[A-Za-z0-9][A-Za-z0-9._-]{0,79}\z'
$script:ReasonPattern = '^[a-z][a-z0-9-]{0,63}\z'
$script:JobIdRegex = [regex]::new('^/subscriptions/(?<sub>[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12})/resourceGroups/(?<group>[A-Za-z0-9_().-]{1,90})/providers/Microsoft\.App/jobs/(?<job>[A-Za-z0-9][A-Za-z0-9._()-]{0,63})\z',
    ([System.Text.RegularExpressions.RegexOptions]::IgnoreCase -bor [System.Text.RegularExpressions.RegexOptions]::CultureInvariant))
$script:ScheduleKey = [string[]]@('frequency', 'cron', 'blackoutWindows', 'budgetUsd', 'ttlMinutes')
# frequency to the fixed UTC cron that Container Apps jobs evaluate (the words of the validation schedule of the manifest extension).
$script:FrequencyCron = [System.Collections.Generic.Dictionary[string, string]]::new([System.StringComparer]::Ordinal)
$script:FrequencyCron['weekly'] = '0 2 * * 0'
$script:FrequencyCron['monthly'] = '0 2 1 * *'
$script:FrequencyCron['quarterly'] = '0 2 1 1,4,7,10 *'
$script:CronSpec = @(
    @{ Name = 'minute'; Minimum = 0; Maximum = 59 }
    @{ Name = 'hour'; Minimum = 0; Maximum = 23 }
    @{ Name = 'day-of-month'; Minimum = 1; Maximum = 31 }
    @{ Name = 'month'; Minimum = 1; Maximum = 12 }
    @{ Name = 'day-of-week'; Minimum = 0; Maximum = 7 }
)
$script:MinimumIntervalMinutes = 60
$script:MaximumCronSpanDays = 3660
$script:MaximumCronOccurrences = 20000
$script:MarkerGraceMinutes = 30
$script:RenewalMinutes = 30
$script:RunnerOverrideName = [string[]]@('FORGE_RUN_ID', 'FORGE_SCHEDULE_ID', 'FORGE_WINDOW_START_UTC', 'FORGE_TARGET_JSON')
# The coordination tags of the marker group. They are not run tags: the run tags come from Get-ForgeRunTag and travel in a map of their own.
$script:ClaimedByKey = 'forge-claimed-by'
$script:ClaimedUtcKey = 'forge-claimed-utc'
$script:HeartbeatUtcKey = 'forge-heartbeat-utc'
$script:WindowStartKey = 'forge-window-start'
$script:CustomerIdKey = 'forge-customer-id'
$script:RunStateKey = 'forge-run-state'
$script:ExpiresKey = 'forge-expires-utc'
$script:RunTagRoleWord = 'drill-marker'

function New-DrillScheduleError {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
    [CmdletBinding()]
    [OutputType([System.Management.Automation.ErrorRecord])]
    param([Parameter(Mandatory)][string]$Reason, [Parameter(Mandatory)][string]$Message)

    $exception = [DrillScheduleError]::new($Reason, $Message)
    [System.Management.Automation.ErrorRecord]::new($exception, 'DrillScheduleInvalid', [System.Management.Automation.ErrorCategory]::InvalidArgument, $null)
}

# ---- reading a parsed manifest: ordinal member names, no strict-mode throw ----

function Get-DrillMember {
    # The value of the member Name of a dictionary or an object (ordinal name), or $null when there is none. HasMember tells an absent member from a null one.
    [CmdletBinding()]
    param([AllowNull()][object]$Object, [Parameter(Mandatory)][string]$Name, [switch]$HasMember)

    $found = $false
    $value = $null
    if ($Object -is [System.Collections.IDictionary]) {
        foreach ($key in @($Object.Keys)) {
            if ($key -is [string] -and [string]::Equals($key, $Name, [System.StringComparison]::Ordinal)) { $found = $true; $value = $Object[$key]; break }
        }
    }
    elseif ($null -ne $Object -and $Object -isnot [string] -and $Object -isnot [System.ValueType]) {
        foreach ($property in $Object.PSObject.Properties) {
            if ([string]::Equals($property.Name, $Name, [System.StringComparison]::Ordinal)) { $found = $true; $value = $property.Value; break }
        }
    }
    if ($HasMember) { return $found }
    , $value
}

function Get-DrillMemberName {
    [CmdletBinding()]
    [OutputType([string[]])]
    param([AllowNull()][object]$Object)

    if ($Object -is [System.Collections.IDictionary]) { return , [string[]]@($Object.Keys | Where-Object { $_ -is [string] } | ForEach-Object { [string]$_ }) }
    if ($null -ne $Object -and $Object -isnot [string] -and $Object -isnot [System.ValueType]) { return , [string[]]@($Object.PSObject.Properties | ForEach-Object { $_.Name }) }
    , [string[]]@()
}

function Test-DrillObject {
    [CmdletBinding()]
    [OutputType([bool])]
    param([AllowNull()][object]$Value)

    ($Value -is [System.Collections.IDictionary]) -or ($null -ne $Value -and $Value -is [System.Management.Automation.PSCustomObject] -and $Value -isnot [System.Collections.IEnumerable])
}

function ConvertTo-WholeSecondUtc {
    # A DateTime of kind Utc with the fraction of a second dropped. Local and Unspecified are refused: the name of every -NowUtc says UTC.
    [CmdletBinding()]
    [OutputType([datetime])]
    param([Parameter(Mandatory)][datetime]$Value, [string]$ParameterName = 'NowUtc')

    if ($Value.Kind -ne [System.DateTimeKind]::Utc) {
        throw [System.ArgumentException]::new("The value must be a DateTime of kind Utc: a local or unspecified one could be read hours off.", $ParameterName)
    }
    [datetime]::new($Value.Ticks - ($Value.Ticks % [System.TimeSpan]::TicksPerSecond), [System.DateTimeKind]::Utc)
}

function ConvertTo-InstantText {
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][datetime]$Value)

    $Value.ToString($script:InstantFormat, $script:Invariant)
}

function ConvertFrom-InstantText {
    # The strict window text as a DateTime of kind Utc: the one reader of such a text is ConvertTo-TagInstantText, which gives the text back or $null.
    [CmdletBinding()]
    [OutputType([datetime])]
    param([AllowNull()][object]$Value)

    $text = ConvertTo-TagInstantText -Value $Value
    if ($null -eq $text) { return $null }
    [datetime]::ParseExact($text, $script:InstantFormat, $script:Invariant, [System.Globalization.DateTimeStyles]::AssumeUniversal -bor [System.Globalization.DateTimeStyles]::AdjustToUniversal)
}

# ---- the cron grammar of the manifest-extension contract ----

function New-CronFieldError {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
    [CmdletBinding()]
    [OutputType([System.ArgumentException])]
    param([Parameter(Mandatory)][string]$Field, [Parameter(Mandatory)][string]$Detail)

    [System.ArgumentException]::new("The $Field field of the cron expression is not valid: $Detail", 'Expression')
}

function ConvertFrom-CronField {
    # One field as the flags of its values (index = value) and whether it starts with a star.
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Text, [Parameter(Mandatory)][hashtable]$Spec)

    $name = [string]$Spec.Name
    $minimum = [int]$Spec.Minimum
    $maximum = [int]$Spec.Maximum
    if ($Text.Length -eq 0) { throw (New-CronFieldError -Field $name -Detail 'it is empty.') }
    if ($Text -cmatch '[A-Za-z]') { throw (New-CronFieldError -Field $name -Detail 'names such as MON or JAN are not accepted: use numbers.') }
    $flag = [bool[]]::new($maximum + 1)
    foreach ($item in $Text.Split(',')) {
        $match = [regex]::Match($item, '^(?:(?<star>\*)|(?<from>[0-9]{1,2})(?:-(?<to>[0-9]{1,2}))?)(?:/(?<step>[0-9]{1,2}))?\z', [System.Text.RegularExpressions.RegexOptions]::CultureInvariant)
        if (-not $match.Success) { throw (New-CronFieldError -Field $name -Detail 'an item is not *, a number, a range or a step (numbers, *, ranges, lists and steps only).') }
        $step = 1
        if ($match.Groups['step'].Success) {
            $step = [int]::Parse($match.Groups['step'].Value, $script:Invariant)
            if ($step -lt 1) { throw (New-CronFieldError -Field $name -Detail 'a step is 1 or more.') }
            if (-not $match.Groups['star'].Success -and -not $match.Groups['to'].Success) { throw (New-CronFieldError -Field $name -Detail 'a step follows * or a range.') }
        }
        if ($match.Groups['star'].Success) { $low = $minimum; $high = $maximum }
        else {
            $low = [int]::Parse($match.Groups['from'].Value, $script:Invariant)
            $high = if ($match.Groups['to'].Success) { [int]::Parse($match.Groups['to'].Value, $script:Invariant) } else { $low }
            if ($low -lt $minimum -or $low -gt $maximum -or $high -lt $minimum -or $high -gt $maximum) { throw (New-CronFieldError -Field $name -Detail "a value is outside $minimum to $maximum.") }
            if ($low -gt $high) { throw (New-CronFieldError -Field $name -Detail 'a range is written backwards.') }
        }
        for ($value = $low; $value -le $high; $value += $step) { $flag[$value] = $true }
    }
    if ($maximum -eq 7) { if ($flag[7]) { $flag[0] = $true }; $flag[7] = $false }
    [pscustomobject]@{ Flag = $flag; Star = $Text.StartsWith('*', [System.StringComparison]::Ordinal) }
}

function ConvertFrom-CronExpression {
    # The parsed expression: the sorted values of the minute and hour fields, and the flags of the others. ArgumentException (naming the field) when it is not valid.
    [CmdletBinding()]
    param([AllowNull()][string]$Expression)

    if ([string]::IsNullOrEmpty($Expression)) { throw [System.ArgumentException]::new('The cron expression is empty: it has five fields (minute hour day-of-month month day-of-week).', 'Expression') }
    $part = $Expression.Split(' ')
    if ($part.Count -ne 5 -or @($part | Where-Object { $_.Length -eq 0 }).Count -gt 0) {
        throw [System.ArgumentException]::new('The cron expression must have exactly five fields separated by single spaces (minute hour day-of-month month day-of-week).', 'Expression')
    }
    $field = for ($index = 0; $index -lt 5; $index++) { ConvertFrom-CronField -Text $part[$index] -Spec $script:CronSpec[$index] }
    $minuteFlag = $field[0].Flag
    $hourFlag = $field[1].Flag
    [pscustomobject]@{
        Minute     = [int[]]@(0..59 | Where-Object { $minuteFlag[$_] })
        Hour       = [int[]]@(0..23 | Where-Object { $hourFlag[$_] })
        DayOfMonth = $field[2].Flag
        Month      = $field[3].Flag
        DayOfWeek  = $field[4].Flag
        DomStar    = $field[2].Star
        DowStar    = $field[4].Star
    }
}

function Test-CronDay {
    [CmdletBinding()]
    [OutputType([bool])]
    param([Parameter(Mandatory)][object]$Parsed, [Parameter(Mandatory)][datetime]$Day)

    if (-not $Parsed.Month[$Day.Month]) { return $false }
    $domMatch = [bool]$Parsed.DayOfMonth[$Day.Day]
    $dowMatch = [bool]$Parsed.DayOfWeek[[int]$Day.DayOfWeek]
    if ($Parsed.DomStar -or $Parsed.DowStar) { return ($domMatch -and $dowMatch) }
    $domMatch -or $dowMatch
}

function Test-CronMatch {
    <#
    .SYNOPSIS
        Whether a five-field UTC cron expression fires in the minute of an instant (the seconds are ignored).

    .DESCRIPTION
        -Instant is a DateTime of kind Utc. An expression that is not valid raises an ArgumentException that names the field (numbers, *, ranges, lists and
        steps, day of week 0 to 7 with 0 and 7 both Sunday, no names, no range written backwards).
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param([Parameter(Mandatory)][AllowNull()][AllowEmptyString()][string]$Expression, [Parameter(Mandatory)][datetime]$Instant)

    $parsed = ConvertFrom-CronExpression -Expression $Expression
    if ($Instant.Kind -ne [System.DateTimeKind]::Utc) { throw [System.ArgumentException]::new('The instant must be a DateTime of kind Utc.', 'Instant') }
    if (-not (Test-CronDay -Parsed $parsed -Day $Instant)) { return $false }
    ($parsed.Hour -contains $Instant.Hour) -and ($parsed.Minute -contains $Instant.Minute)
}

function Get-CronOccurrence {
    <#
    .SYNOPSIS
        The instants at which a cron expression fires between two instants, both ends included, oldest first (an empty list when there is none).

    .DESCRIPTION
        -FromUtc and -ToUtc are DateTimes of kind Utc, -FromUtc not after -ToUtc, at most 3,660 days apart; more than 20,000 occurrences is refused. Every result is a
        DateTime of kind Utc on a whole minute. The list is returned whole (a list of one stays a list, an empty one stays empty).
    #>
    [CmdletBinding()]
    [OutputType([datetime[]])]
    param(
        [Parameter(Mandatory)][AllowNull()][AllowEmptyString()][string]$Expression,
        [Parameter(Mandatory)][datetime]$FromUtc,
        [Parameter(Mandatory)][datetime]$ToUtc
    )

    $parsed = ConvertFrom-CronExpression -Expression $Expression
    if ($FromUtc.Kind -ne [System.DateTimeKind]::Utc) { throw [System.ArgumentException]::new('The start must be a DateTime of kind Utc.', 'FromUtc') }
    if ($ToUtc.Kind -ne [System.DateTimeKind]::Utc) { throw [System.ArgumentException]::new('The end must be a DateTime of kind Utc.', 'ToUtc') }
    if ($FromUtc -gt $ToUtc) { throw [System.ArgumentException]::new('The start is after the end.', 'FromUtc') }
    if (($ToUtc - $FromUtc).TotalDays -gt $script:MaximumCronSpanDays) { throw [System.ArgumentException]::new("The range is longer than $($script:MaximumCronSpanDays) days.", 'ToUtc') }
    $result = [System.Collections.Generic.List[datetime]]::new()
    $day = $FromUtc.Date
    while ($day -le $ToUtc) {
        if (Test-CronDay -Parsed $parsed -Day $day) {
            foreach ($hour in $parsed.Hour) {
                foreach ($minute in $parsed.Minute) {
                    $instant = $day.AddHours($hour).AddMinutes($minute)
                    if ($instant -ge $FromUtc -and $instant -le $ToUtc) {
                        if ($result.Count -ge $script:MaximumCronOccurrences) { throw [System.ArgumentException]::new("The expression fires more than $($script:MaximumCronOccurrences) times in the range.", 'Expression') }
                        $result.Add($instant)
                    }
                }
            }
        }
        $day = $day.AddDays(1)
    }
    , $result.ToArray()
}

function Get-CronMinimumInterval {
    # The shortest gap in minutes between two firings of an expression inside a day. A gap across midnight is never the shortest: with one minute value every gap is a whole number of
    # hours, and with two or more the gap between two of them inside one hour is at most 59.
    [CmdletBinding()]
    [OutputType([int])]
    param([Parameter(Mandatory)][string]$Expression)

    $parsed = ConvertFrom-CronExpression -Expression $Expression
    $daily = [System.Collections.Generic.List[int]]::new()
    foreach ($hour in $parsed.Hour) { foreach ($minute in $parsed.Minute) { $daily.Add(($hour * 60) + $minute) } }
    $daily.Sort()
    $shortest = [int]::MaxValue
    for ($index = 1; $index -lt $daily.Count; $index++) { $shortest = [System.Math]::Min($shortest, ($daily[$index] - $daily[$index - 1])) }
    $shortest
}

# ---- blackout windows ----

function ConvertTo-BlackoutInstant {
    # An instant with a zone as a DateTimeOffset, or $null: a text with Z or an offset, a DateTime of kind Utc or Local, a DateTimeOffset. Kind Unspecified names no zone.
    [CmdletBinding()]
    param([AllowNull()][object]$Value)

    if ($Value -is [System.DateTimeOffset]) { return $Value }
    if ($Value -is [datetime]) {
        if ($Value.Kind -eq [System.DateTimeKind]::Unspecified) { return $null }
        try { return [System.DateTimeOffset]::new($Value) } catch [System.ArgumentOutOfRangeException] { return $null }
    }
    if ($Value -isnot [string]) { return $null }
    $pattern = '^[0-9]{4}-(0[1-9]|1[0-2])-(0[1-9]|[12][0-9]|3[01])T([01][0-9]|2[0-3]):[0-5][0-9]:[0-5][0-9](\.[0-9]{1,7})?(Z|[+-]([01][0-9]|2[0-3]):[0-5][0-9])\z'
    if (-not [regex]::IsMatch($Value, $pattern, [System.Text.RegularExpressions.RegexOptions]::CultureInvariant)) { return $null }
    $parsed = [System.DateTimeOffset]::MinValue
    $formats = [string[]]@("yyyy-MM-dd'T'HH:mm:ssK", "yyyy-MM-dd'T'HH:mm:ss.FFFFFFFK")
    if ([System.DateTimeOffset]::TryParseExact($Value, $formats, $script:Invariant, [System.Globalization.DateTimeStyles]::None, [ref]$parsed)) { return $parsed }
    $null
}

function Test-BlackoutWindow {
    <#
    .SYNOPSIS
        Whether a blackout window item can be evaluated, or (with -Instant) whether the instant lies inside it.

    .DESCRIPTION
        The item shape is an object with start and end (instants with a zone) and an optional reason, and no other
        member, with start before end. Without -Instant the result is $true when the item can be evaluated. With -Instant (a DateTime of kind Utc) it is $true when
        start <= instant < end, so a drill may start at the very end of a blackout; an item that cannot be evaluated is an ArgumentException there.
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param([AllowNull()][object]$Window, [datetime]$Instant)

    $evaluable = $false
    $start = $null
    $end = $null
    if (Test-DrillObject -Value $Window) {
        $name = Get-DrillMemberName -Object $Window
        $unknown = @($name | Where-Object { $_ -cnotin @('start', 'end', 'reason') })
        $start = ConvertTo-BlackoutInstant -Value (Get-DrillMember -Object $Window -Name 'start')
        $end = ConvertTo-BlackoutInstant -Value (Get-DrillMember -Object $Window -Name 'end')
        $reason = Get-DrillMember -Object $Window -Name 'reason'
        $reasonOk = (-not (Get-DrillMember -Object $Window -Name 'reason' -HasMember)) -or ($reason -is [string] -and $reason.Length -le 256)
        $evaluable = ($unknown.Count -eq 0) -and ($null -ne $start) -and ($null -ne $end) -and ($start.UtcTicks -lt $end.UtcTicks) -and $reasonOk
    }
    if (-not $PSBoundParameters.ContainsKey('Instant')) { return $evaluable }
    if (-not $evaluable) { throw [System.ArgumentException]::new('The blackout window cannot be evaluated.', 'Window') }
    if ($Instant.Kind -ne [System.DateTimeKind]::Utc) { throw [System.ArgumentException]::new('The instant must be a DateTime of kind Utc.', 'Instant') }
    ($Instant.Ticks -ge $start.UtcTicks) -and ($Instant.Ticks -lt $end.UtcTicks)
}

# ---- spec.schedule ----

function ConvertTo-WholeNumber {
    # An integer from a JSON or YAML number (480 and 480.0 are both 480), or $null when the value is not a whole number.
    [CmdletBinding()]
    param([AllowNull()][object]$Value)

    if ($null -eq $Value -or $Value -is [bool] -or $Value -is [string] -or $Value -is [char]) { return $null }
    if ($Value -is [System.Numerics.BigInteger] -or $Value -is [int] -or $Value -is [long] -or $Value -is [short] -or $Value -is [byte] -or $Value -is [uint16] -or $Value -is [uint32] -or $Value -is [uint64] -or $Value -is [sbyte]) {
        $whole = [System.Numerics.BigInteger]$Value
        if ($whole -ge [int]::MinValue -and $whole -le [int]::MaxValue) { return [int]$whole }
        return $null
    }
    if ($Value -is [double] -or $Value -is [single] -or $Value -is [decimal]) {
        $number = [double]$Value
        if ([double]::IsFinite($number) -and [System.Math]::Floor($number) -eq $number -and $number -ge [int]::MinValue -and $number -le [int]::MaxValue) { return [int]$number }
    }
    $null
}

function Test-PositiveNumber {
    [CmdletBinding()]
    [OutputType([bool])]
    param([AllowNull()][object]$Value)

    if ($null -eq $Value -or $Value -is [bool] -or $Value -is [string] -or $Value -is [char]) { return $false }
    if ($Value -is [System.Numerics.BigInteger]) { return $Value.Sign -gt 0 }
    if (-not ($Value -is [System.ValueType] -and $Value.GetType().IsPrimitive) -and $Value -isnot [decimal]) { return $false }
    $number = [double]$Value
    [double]::IsFinite($number) -and $number -gt 0
}

function Get-ShownKey {
    # A member name that is safe to put in a result: control characters become ?, cut at 64 characters.
    [CmdletBinding()]
    [OutputType([string])]
    param([AllowNull()][AllowEmptyString()][string]$Name)

    if ($null -eq $Name) { return '' }
    $shown = [regex]::Replace($Name, '[\p{C}\p{Zl}\p{Zp}]', '?', [System.Text.RegularExpressions.RegexOptions]::CultureInvariant)
    if ($shown.Length -gt 64) { $shown = $shown.Substring(0, 64) }
    $shown
}

function New-SpecResult {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
    [CmdletBinding()]
    param([string]$Reason, [string]$Key, [string]$Cron, [int]$TtlMinutes = 480, [AllowNull()][object]$BudgetUsd, [object[]]$BlackoutWindow = @())

    $failed = -not [string]::IsNullOrEmpty($Reason)
    [pscustomobject][ordered]@{
        Valid          = -not $failed
        Reason         = if ($failed) { $Reason } else { $null }
        Key            = if ([string]::IsNullOrEmpty($Key)) { $null } else { $Key }
        Cron           = if ($failed) { $null } else { $Cron }
        TtlMinutes     = if ($failed) { $null } else { $TtlMinutes }
        BudgetUsd      = if ($failed) { $null } else { $BudgetUsd }
        BlackoutWindow = @(if (-not $failed) { $BlackoutWindow })
    }
}

function Test-DrillScheduleSpec {
    <#
    .SYNOPSIS
        Judges the spec.schedule object of a manifest as the scheduler reads it and returns { Valid, Reason, Key, Cron, TtlMinutes, BudgetUsd, BlackoutWindow }.

    .DESCRIPTION
        It fails closed, and the first rule that fails gives the one reason, from the closed list: unsupported-schedule-key (any key but frequency, cron, blackoutWindows,
        budgetUsd and ttlMinutes, named in Key), ambiguous-cadence (both frequency and cron), unsupported-frequency (a value with no fixed cron), invalid-ttl (not a whole number from
        30 to 1440; absent means 480), blackout-unsupported (an item Test-BlackoutWindow cannot evaluate), interval-too-short (a cron that fires more often than once an hour,
        so that a backlog can never start a burst of drills) and invalid-manifest (no cadence, an invalid cron, a budgetUsd that is not a number above 0, or an object that is
        not an object). A valid result carries the cron (a frequency is mapped to its fixed UTC cron), the time to live, the budget (or $null) and the blackout items with
        their instants written in UTC.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([AllowNull()][object]$Schedule)

    if (-not (Test-DrillObject -Value $Schedule)) { return New-SpecResult -Reason 'invalid-manifest' }
    $memberName = Get-DrillMemberName -Object $Schedule
    foreach ($name in ($memberName | Sort-Object -CaseSensitive)) {
        if ($name -cnotin $script:ScheduleKey) { return New-SpecResult -Reason 'unsupported-schedule-key' -Key (Get-ShownKey -Name $name) }
    }
    $hasFrequency = Get-DrillMember -Object $Schedule -Name 'frequency' -HasMember
    $hasCron = Get-DrillMember -Object $Schedule -Name 'cron' -HasMember
    if ($hasFrequency -and $hasCron) { return New-SpecResult -Reason 'ambiguous-cadence' }
    if (-not $hasFrequency -and -not $hasCron) { return New-SpecResult -Reason 'invalid-manifest' }
    if ($hasFrequency) {
        $word = Get-DrillMember -Object $Schedule -Name 'frequency'
        if ($word -isnot [string] -or -not $script:FrequencyCron.ContainsKey($word)) { return New-SpecResult -Reason 'unsupported-frequency' }
        $cron = [string]$script:FrequencyCron[$word]
    }
    else {
        $cron = Get-DrillMember -Object $Schedule -Name 'cron'
        if ($cron -isnot [string]) { return New-SpecResult -Reason 'invalid-manifest' }
        try { $null = ConvertFrom-CronExpression -Expression $cron }
        catch [System.ArgumentException] { return New-SpecResult -Reason 'invalid-manifest' }
    }
    $ttl = 480
    if (Get-DrillMember -Object $Schedule -Name 'ttlMinutes' -HasMember) {
        $whole = ConvertTo-WholeNumber -Value (Get-DrillMember -Object $Schedule -Name 'ttlMinutes')
        if ($null -eq $whole -or $whole -lt 30 -or $whole -gt 1440) { return New-SpecResult -Reason 'invalid-ttl' }
        $ttl = $whole
    }
    $budget = $null
    if (Get-DrillMember -Object $Schedule -Name 'budgetUsd' -HasMember) {
        $given = Get-DrillMember -Object $Schedule -Name 'budgetUsd'
        if (-not (Test-PositiveNumber -Value $given)) { return New-SpecResult -Reason 'invalid-manifest' }
        $budget = [double]$given
    }
    $blackout = [System.Collections.Generic.List[object]]::new()
    if (Get-DrillMember -Object $Schedule -Name 'blackoutWindows' -HasMember) {
        $list = Get-DrillMember -Object $Schedule -Name 'blackoutWindows'
        if ($list -is [string] -or $list -is [System.Collections.IDictionary] -or $list -isnot [System.Collections.IEnumerable]) { return New-SpecResult -Reason 'blackout-unsupported' }
        foreach ($item in $list) {
            if (-not (Test-BlackoutWindow -Window $item)) { return New-SpecResult -Reason 'blackout-unsupported' }
            $entry = [ordered]@{
                start = (ConvertTo-BlackoutInstant -Value (Get-DrillMember -Object $item -Name 'start')).UtcDateTime.ToString("yyyy-MM-dd'T'HH:mm:ss.FFFFFFF'Z'", $script:Invariant)
                end   = (ConvertTo-BlackoutInstant -Value (Get-DrillMember -Object $item -Name 'end')).UtcDateTime.ToString("yyyy-MM-dd'T'HH:mm:ss.FFFFFFF'Z'", $script:Invariant)
            }
            if (Get-DrillMember -Object $item -Name 'reason' -HasMember) { $entry['reason'] = [string](Get-DrillMember -Object $item -Name 'reason') }
            $blackout.Add([pscustomobject]$entry)
        }
    }
    if ((Get-CronMinimumInterval -Expression $cron) -lt $script:MinimumIntervalMinutes) { return New-SpecResult -Reason 'interval-too-short' }
    New-SpecResult -Cron $cron -TtlMinutes $ttl -BudgetUsd $budget -BlackoutWindow $blackout.ToArray()
}

function New-EntryResult {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
    [CmdletBinding()]
    param([Parameter(Mandatory)][ValidateSet('scheduled', 'skipped', 'none')][string]$Status, [AllowNull()][object]$Entry, [string]$Reason, [string]$Key, [string]$ScheduleId)

    [pscustomobject][ordered]@{
        Status     = $Status
        Entry      = $Entry
        Reason     = if ([string]::IsNullOrEmpty($Reason)) { $null } else { $Reason }
        Key        = if ([string]::IsNullOrEmpty($Key)) { $null } else { $Key }
        ScheduleId = if ([string]::IsNullOrEmpty($ScheduleId)) { $null } else { $ScheduleId }
    }
}

function ConvertTo-DrillScheduleEntry {
    <#
    .SYNOPSIS
        Reads one parsed CELL manifest into a schedule entry, or says why it is skipped, or that it has no schedule.

    .DESCRIPTION
        Returns { Status, Entry, Reason, Key, ScheduleId }. Status is none when spec.schedule is absent (the older spec.validation.schedule, which every manifest carries,
        never starts a drill by itself), skipped with a Reason of the closed list of Test-DrillScheduleSpec (invalid-manifest included, with Key naming the member that is
        missing or malformed) or scheduled with an Entry.

        Test-ManifestExtension runs first. Its errors outside spec.schedule skip the manifest as invalid-manifest. An error inside spec.schedule is classified by
        Test-DrillScheduleSpec, which knows the closed reasons (the validator calls an unknown key, a ttlMinutes out of range or both cadences an error, and the customer is
        told the precise reason); an error inside spec.schedule that Test-DrillScheduleSpec does not classify is invalid-manifest, so no rule of the validator is lost.

        The projection is scheduleId and cellId from metadata.name, customerId from metadata.customer, region from spec.cell.region and sourceCellRg from spec.source.production:
        a value that is missing or malformed skips the manifest, and none is ever defaulted. The entry holds no other member of the manifest (notifyOnFailure and its addresses
        never travel).
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([Parameter(Mandatory)][AllowNull()][object]$Manifest)

    $metadata = Get-DrillMember -Object $Manifest -Name 'metadata'
    $spec = Get-DrillMember -Object $Manifest -Name 'spec'
    $name = Get-DrillMember -Object $metadata -Name 'name'
    $scheduleId = if ($name -is [string] -and $name -cmatch $script:IdPattern) { $name } else { $null }
    if (-not (Test-DrillObject -Value $spec) -or -not (Get-DrillMember -Object $spec -Name 'schedule' -HasMember)) {
        return New-EntryResult -Status none -ScheduleId $scheduleId
    }
    $validation = Test-ManifestExtension -Manifest $Manifest
    $outside = @($validation.errors | Where-Object { -not $_.StartsWith('spec.schedule', [System.StringComparison]::Ordinal) })
    if ($outside.Count -gt 0) { return New-EntryResult -Status skipped -Reason 'invalid-manifest' -ScheduleId $scheduleId }
    $judged = Test-DrillScheduleSpec -Schedule (Get-DrillMember -Object $spec -Name 'schedule')
    if (-not $judged.Valid) { return New-EntryResult -Status skipped -Reason $judged.Reason -Key $judged.Key -ScheduleId $scheduleId }
    if (-not $validation.valid) { return New-EntryResult -Status skipped -Reason 'invalid-manifest' -ScheduleId $scheduleId }

    $customer = Get-DrillMember -Object $metadata -Name 'customer'
    $region = Get-DrillMember -Object (Get-DrillMember -Object $spec -Name 'cell') -Name 'region'
    $source = Get-DrillMember -Object (Get-DrillMember -Object $spec -Name 'source') -Name 'production'
    if ($null -eq $scheduleId) { return New-EntryResult -Status skipped -Reason 'invalid-manifest' -Key 'metadata.name' }
    if ($customer -isnot [string] -or $customer -cnotmatch $script:IdPattern) { return New-EntryResult -Status skipped -Reason 'invalid-manifest' -Key 'metadata.customer' -ScheduleId $scheduleId }
    if ($region -isnot [string] -or $region -cnotmatch $script:RegionPattern) { return New-EntryResult -Status skipped -Reason 'invalid-manifest' -Key 'spec.cell.region' -ScheduleId $scheduleId }
    if ($source -isnot [string] -or $source -cnotmatch $script:GroupPattern) { return New-EntryResult -Status skipped -Reason 'invalid-manifest' -Key 'spec.source.production' -ScheduleId $scheduleId }
    $entry = [pscustomobject][ordered]@{
        scheduleId      = $scheduleId
        customerId      = $customer
        cellId          = $scheduleId
        region          = $region
        sourceCellRg    = $source
        cron            = $judged.Cron
        ttlMinutes      = $judged.TtlMinutes
        budgetUsd       = $judged.BudgetUsd
        blackoutWindows = @($judged.BlackoutWindow)
    }
    New-EntryResult -Status scheduled -Entry $entry -ScheduleId $scheduleId
}

function Export-DrillSchedules {
    <#
    .SYNOPSIS
        Projects CELL manifests into { schedules[], skipped[] } for the dispatcher job: one entry for each manifest that has a valid spec.schedule, and one { scheduleId, reason, key }
        for each manifest that has one that is not (the dispatcher reports it as drill.skipped on every tick, so that the customer hears of it).

    .DESCRIPTION
        An entry holds scheduleId, customerId, cellId, region, sourceCellRg, cron, ttlMinutes, budgetUsd (null when absent) and blackoutWindows, and nothing else: the addresses of
        notifyOnFailure are never copied. Two manifests with one metadata.name give one entry and one skipped (invalid-manifest, key metadata.name), because the run id of a window
        is derived from the schedule id. -AsJson returns the compressed JSON text that FORGE_SCHEDULES carries.
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseSingularNouns', '', Justification = 'The name is part of the interface of the module, and it exports a set of schedules.')]
    [CmdletBinding()]
    param([Parameter(Mandatory)][AllowEmptyCollection()][AllowNull()][object[]]$Manifest, [switch]$AsJson)

    $schedule = [System.Collections.Generic.List[object]]::new()
    $skipped = [System.Collections.Generic.List[object]]::new()
    $seen = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
    foreach ($item in @($Manifest)) {
        $result = ConvertTo-DrillScheduleEntry -Manifest $item
        if ($result.Status -ceq 'none') { continue }
        if ($result.Status -ceq 'skipped') {
            $skipped.Add([pscustomobject][ordered]@{ scheduleId = $result.ScheduleId; reason = $result.Reason; key = $result.Key })
            continue
        }
        if (-not $seen.Add([string]$result.Entry.scheduleId)) {
            $skipped.Add([pscustomobject][ordered]@{ scheduleId = $result.ScheduleId; reason = 'invalid-manifest'; key = 'metadata.name' })
            continue
        }
        $schedule.Add($result.Entry)
    }
    $export = [pscustomobject][ordered]@{ schedules = $schedule.ToArray(); skipped = $skipped.ToArray() }
    if ($AsJson) { return (ConvertTo-Json -InputObject $export -Compress -Depth 8) }
    $export
}

function Test-DrillScheduleEntry {
    # An exported entry as the dispatcher reads it back from FORGE_SCHEDULES: every member again, never trusted because it came from our own export.
    [CmdletBinding()]
    [OutputType([bool])]
    param([AllowNull()][object]$Entry)

    if (-not (Test-DrillObject -Value $Entry)) { return $false }
    foreach ($member in @('scheduleId', 'customerId', 'cellId')) {
        $value = Get-DrillMember -Object $Entry -Name $member
        if ($value -isnot [string] -or $value -cnotmatch $script:IdPattern) { return $false }
    }
    $region = Get-DrillMember -Object $Entry -Name 'region'
    $source = Get-DrillMember -Object $Entry -Name 'sourceCellRg'
    $cron = Get-DrillMember -Object $Entry -Name 'cron'
    if ($region -isnot [string] -or $region -cnotmatch $script:RegionPattern) { return $false }
    if ($source -isnot [string] -or $source -cnotmatch $script:GroupPattern) { return $false }
    if ($cron -isnot [string]) { return $false }
    try { if ((Get-CronMinimumInterval -Expression $cron) -lt $script:MinimumIntervalMinutes) { return $false } }
    catch [System.ArgumentException] { return $false }
    $ttl = ConvertTo-WholeNumber -Value (Get-DrillMember -Object $Entry -Name 'ttlMinutes')
    if ($null -eq $ttl -or $ttl -lt 30 -or $ttl -gt 1440) { return $false }
    $budget = Get-DrillMember -Object $Entry -Name 'budgetUsd'
    if ($null -ne $budget -and -not (Test-PositiveNumber -Value $budget)) { return $false }
    $blackout = Get-DrillMember -Object $Entry -Name 'blackoutWindows'
    if ($null -ne $blackout) {
        if ($blackout -is [string] -or $blackout -is [System.Collections.IDictionary] -or $blackout -isnot [System.Collections.IEnumerable]) { return $false }
        foreach ($item in $blackout) { if (-not (Test-BlackoutWindow -Window $item)) { return $false } }
    }
    $true
}

function ConvertFrom-DrillScheduleExport {
    <#
    .SYNOPSIS
        Reads the JSON text of FORGE_SCHEDULES ({ schedules[], skipped[] }) into { Schedule[], Skipped[] }; an entry that is not valid is skipped as invalid-manifest.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][AllowNull()][AllowEmptyString()][string]$Json)

    $schedule = [System.Collections.Generic.List[object]]::new()
    $skipped = [System.Collections.Generic.List[object]]::new()
    if ([string]::IsNullOrWhiteSpace($Json)) { return [pscustomobject][ordered]@{ Schedule = @(); Skipped = @() } }
    try { $document = ConvertFrom-Json -InputObject $Json }
    catch { throw [System.ArgumentException]::new('The schedules text is not JSON.', 'Json') }
    if (-not (Test-DrillObject -Value $document)) { throw [System.ArgumentException]::new('The schedules text must be an object with a schedules list.', 'Json') }
    $seen = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
    $scheduleValue = Get-DrillMember -Object $document -Name 'schedules'
    foreach ($entry in @($scheduleValue)) {
        if ($null -eq $entry) { continue }
        if (-not (Test-DrillScheduleEntry -Entry $entry)) {
            $id = Get-DrillMember -Object $entry -Name 'scheduleId'
            $skipped.Add([pscustomobject][ordered]@{ scheduleId = $(if ($id -is [string] -and $id -cmatch $script:IdPattern) { $id } else { $null }); reason = 'invalid-manifest'; key = $null })
            continue
        }
        if (-not $seen.Add([string](Get-DrillMember -Object $entry -Name 'scheduleId'))) {
            $skipped.Add([pscustomobject][ordered]@{ scheduleId = [string](Get-DrillMember -Object $entry -Name 'scheduleId'); reason = 'invalid-manifest'; key = 'scheduleId' })
            continue
        }
        $schedule.Add($entry)
    }
    $skippedValue = Get-DrillMember -Object $document -Name 'skipped'
    foreach ($item in @($skippedValue)) {
        if ($null -eq $item) { continue }
        $reason = Get-DrillMember -Object $item -Name 'reason'
        $id = Get-DrillMember -Object $item -Name 'scheduleId'
        $key = Get-DrillMember -Object $item -Name 'key'
        $skipped.Add([pscustomobject][ordered]@{
                scheduleId = $(if ($id -is [string] -and $id -cmatch $script:IdPattern) { $id } else { $null })
                reason     = $(if ($reason -is [string] -and $reason -cmatch $script:ReasonPattern) { $reason } else { 'invalid-manifest' })
                key        = $(if ($key -is [string]) { Get-ShownKey -Name $key } else { $null })
            })
    }
    [pscustomobject][ordered]@{ Schedule = $schedule.ToArray(); Skipped = $skipped.ToArray() }
}

# ---- the windows that are open now ----

function Get-OpenWindows {
    <#
    .SYNOPSIS
        The windows of the schedules that are open at -NowUtc: the cron occurrences in [now - StartWindowMinutes, now], both ends included, outside every blackout window.

    .DESCRIPTION
        -Schedule is one entry or a list of entries as Export-DrillSchedules writes them. Each window is { scheduleId, customerId, cellId, windowStartUtc (the strict text
        yyyy-MM-ddTHH:mm:ssZ), runId (Get-DrillRunId of the schedule id and that text), ttlMinutes, budgetUsd, region, sourceCellRg, origin }, with origin schedule. A request of a signal is
        a window whose scheduleId is the request id. The list is returned whole, oldest first inside each schedule.
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseSingularNouns', '', Justification = 'The name is part of the interface of the module, and it lists the windows that are open.')]
    [CmdletBinding()]
    [OutputType([pscustomobject[]])]
    param(
        [Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Schedule,
        [Parameter(Mandatory)][datetime]$NowUtc,
        [ValidateRange(1, 1440)][int]$StartWindowMinutes = 120
    )

    $now = ConvertTo-WholeSecondUtc -Value $NowUtc
    $from = $now.AddMinutes(-$StartWindowMinutes)
    $window = [System.Collections.Generic.List[object]]::new()
    foreach ($entry in @($Schedule)) {
        $blackoutValue = Get-DrillMember -Object $entry -Name 'blackoutWindows'
        $blackout = @($blackoutValue | Where-Object { $null -ne $_ })
        foreach ($instant in (Get-CronOccurrence -Expression ([string](Get-DrillMember -Object $entry -Name 'cron')) -FromUtc $from -ToUtc $now)) {
            $held = $false
            foreach ($item in $blackout) { if (Test-BlackoutWindow -Window $item -Instant $instant) { $held = $true; break } }
            if ($held) { continue }
            $text = ConvertTo-InstantText -Value $instant
            $scheduleId = [string](Get-DrillMember -Object $entry -Name 'scheduleId')
            $window.Add([pscustomobject][ordered]@{
                    scheduleId     = $scheduleId
                    customerId     = [string](Get-DrillMember -Object $entry -Name 'customerId')
                    cellId         = [string](Get-DrillMember -Object $entry -Name 'cellId')
                    windowStartUtc = $text
                    runId          = Get-DrillRunId -ScheduleId $scheduleId -WindowStartUtc $text
                    ttlMinutes     = ConvertTo-WholeNumber -Value (Get-DrillMember -Object $entry -Name 'ttlMinutes')
                    budgetUsd      = Get-DrillMember -Object $entry -Name 'budgetUsd'
                    region         = [string](Get-DrillMember -Object $entry -Name 'region')
                    sourceCellRg   = [string](Get-DrillMember -Object $entry -Name 'sourceCellRg')
                    origin         = 'schedule'
                })
        }
    }
    , $window.ToArray()
}

# ---- can a real drill run at all ----

function Get-ScriptDeclaredParameter {
    # The parameters that the param block of a script declares, read from its syntax tree. $null when the script is missing or does not parse.
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Path)

    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { return $null }
    $errors = $null
    $tree = [System.Management.Automation.Language.Parser]::ParseFile($Path, [ref]$null, [ref]$errors)
    if (@($errors).Count -gt 0) { return $null }
    if ($null -eq $tree.ParamBlock) { return , [string[]]@() }
    , [string[]]@($tree.ParamBlock.Parameters | ForEach-Object { $_.Name.VariablePath.UserPath })
}

function Test-DrillDriverReady {
    <#
    .SYNOPSIS
        Whether a scheduled real drill can run: true only when the drill is orchestrated and Stages 2 to 5 take the cell type.

    .DESCRIPTION
        For the default drill script Invoke-DrDrill.ps1 the result is true only when a stage profile or -RestoreMode provider was supplied and the param block (syntax tree) of each of
        stage-2-restore.ps1, stage-3-integrity.ps1, stage-4-security-scan.ps1 and stage-5-functional.ps1 under -ScriptRoot declares CellType; a script that is missing or does not
        parse is false. A custom -DrillScript (a stand-in) is not checked. The guard proves that Stages 2 to 5 are orchestrated, not that they pass.
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [Parameter(Mandatory)][string]$ScriptRoot,
        [Parameter(Mandatory)][string]$DrillScript,
        [AllowNull()][AllowEmptyString()][string]$StageProfilePath,
        [AllowNull()][AllowEmptyString()][string]$RestoreMode
    )

    if (-not [string]::Equals($DrillScript, 'Invoke-DrDrill.ps1', [System.StringComparison]::OrdinalIgnoreCase)) { return $true }
    $orchestrated = (-not [string]::IsNullOrEmpty($StageProfilePath)) -or [string]::Equals($RestoreMode, 'provider', [System.StringComparison]::Ordinal)
    if (-not $orchestrated) { return $false }
    foreach ($stage in @('stage-2-restore.ps1', 'stage-3-integrity.ps1', 'stage-4-security-scan.ps1', 'stage-5-functional.ps1')) {
        $declared = Get-ScriptDeclaredParameter -Path (Join-Path $ScriptRoot $stage)
        if ($null -eq $declared) { return $false }
        if (@($declared | Where-Object { [string]::Equals($_, 'CellType', [System.StringComparison]::OrdinalIgnoreCase) }).Count -eq 0) { return $false }
    }
    $true
}

# ---- the Azure surface of the trigger protocol ----

function Test-ScanNotFound {
    [CmdletBinding()]
    [OutputType([bool])]
    param([Parameter(Mandatory)][System.Management.Automation.ErrorRecord]$ErrorRecord)

    ($ErrorRecord.Exception -is [ScanAzRestFailed]) -and ($ErrorRecord.Exception.StatusCode -is [int]) -and ($ErrorRecord.Exception.StatusCode -eq 404)
}

function ConvertTo-TagDictionary {
    # The tags of an answer as a dictionary with the case-insensitive names that ARM keeps (the values stay as the wrapper gave them: a text that ends in Z may be a DateTime).
    [CmdletBinding()]
    param([AllowNull()][object]$Tags)

    $dictionary = [System.Collections.Generic.Dictionary[string, object]]::new([System.StringComparer]::OrdinalIgnoreCase)
    if ($Tags -is [System.Collections.IDictionary]) { foreach ($key in @($Tags.Keys)) { $dictionary[[string]$key] = $Tags[$key] } }
    elseif ($null -ne $Tags -and $Tags -is [System.Management.Automation.PSCustomObject]) { foreach ($property in $Tags.PSObject.Properties) { $dictionary[$property.Name] = $property.Value } }
    , $dictionary
}

function Get-TagText {
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][System.Collections.Generic.Dictionary[string, object]]$Tag, [Parameter(Mandatory)][string]$Name)

    $value = $null
    if (-not $Tag.TryGetValue($Name, [ref]$value) -or $null -eq $value) { return $null }
    if ($value -is [string]) { return $value }
    $null
}

function Get-DrillGroup {
    # The resource group of a name: { Name, Location, Tag } or $null when it is not there. Any other failure is thrown.
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][pscustomobject]$Context,
        [Parameter(Mandatory)][string]$SubscriptionId,
        [Parameter(Mandatory)][string]$Name
    )

    $uri = "/subscriptions/$SubscriptionId/resourcegroups/${Name}?api-version=$(Get-DrillApiVersion -Name resourceGroups)"
    try { $answer = Invoke-ScanAzRest -Context $Context -Uri $uri }
    catch {
        if (Test-ScanNotFound -ErrorRecord $_) { return $null }
        throw
    }
    if ($null -eq $answer) { return $null }
    [pscustomobject]@{
        Name     = $Name
        Location = [string](Get-DrillMember -Object $answer -Name 'location')
        Tag      = ConvertTo-TagDictionary -Tags (Get-DrillMember -Object $answer -Name 'tags')
    }
}

function Test-WindowStarted {
    <#
    .SYNOPSIS
        Whether the marker group of a run exists (a GET of rg-forge-dt-<RunId>): $true when it does, $false when ARM says 404. Any other failure is thrown, so that no caller reads
        "unknown" as "not started".
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [Parameter(Mandatory)][pscustomobject]$Context,
        [Parameter(Mandatory)][string]$SubscriptionId,
        [Parameter(Mandatory)][string]$RunId
    )

    $group = Get-DrillGroup -Context $Context -SubscriptionId $SubscriptionId -Name (Get-DrillTwinGroupName -RunId $RunId)
    $null -ne $group
}

function Assert-DrillWindow {
    # The members of a window that the protocol reads, and a run id that is the one Get-DrillRunId gives for the schedule id and the window text.
    [CmdletBinding()]
    param([Parameter(Mandatory)][AllowNull()][object]$Window)

    foreach ($member in @('scheduleId', 'customerId', 'windowStartUtc', 'runId', 'region', 'sourceCellRg')) {
        if ((Get-DrillMember -Object $Window -Name $member) -isnot [string]) { throw [System.ArgumentException]::new("The window has no text member $member.", 'Window') }
    }
    if ($null -eq (ConvertTo-WholeNumber -Value (Get-DrillMember -Object $Window -Name 'ttlMinutes'))) { throw [System.ArgumentException]::new('The window has no whole number ttlMinutes.', 'Window') }
    $expected = Get-DrillRunId -ScheduleId ([string]$Window.scheduleId) -WindowStartUtc ([string]$Window.windowStartUtc)
    if (-not [string]::Equals($expected, [string]$Window.runId, [System.StringComparison]::Ordinal)) {
        throw (New-DrillScheduleError -Reason 'run-id-mismatch' -Message 'The run id of the window is not the run id of its schedule id and window start.')
    }
}

function Get-DrillJobIdPart {
    # The subscription id, the group and the name of a Container Apps job resource id: { SubscriptionId, Group, Job }. Anything else is refused (DrillScheduleInvalid, Reason job-id).
    [CmdletBinding()]
    param([AllowNull()][AllowEmptyString()][string]$RunnerJobId)

    $match = $script:JobIdRegex.Match([string]$RunnerJobId)
    if (-not $match.Success) { throw (New-DrillScheduleError -Reason 'job-id' -Message 'The runner job id must be the Azure resource id of a Container Apps job.') }
    [pscustomobject]@{ SubscriptionId = $match.Groups['sub'].Value; Group = $match.Groups['group'].Value; Job = $match.Groups['job'].Value }
}

function ConvertTo-DrillTargetJson {
    # FORGE_TARGET_JSON: the launch fields of a window, and no address, secret or other member of the manifest.
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][object]$Window)

    $target = [ordered]@{
        customerId   = [string]$Window.customerId
        cellId       = [string]$Window.cellId
        region       = [string]$Window.region
        sourceCellRg = [string]$Window.sourceCellRg
        ttlMinutes   = ConvertTo-WholeNumber -Value $Window.ttlMinutes
    }
    $budget = Get-DrillMember -Object $Window -Name 'budgetUsd'
    if ($null -ne $budget) { $target['budgetUsd'] = [double]$budget }
    ConvertTo-Json -InputObject $target -Compress
}

function ConvertFrom-DrillTarget {
    <#
    .SYNOPSIS
        Reads FORGE_TARGET_JSON into { customerId, cellId, region, sourceCellRg, ttlMinutes, budgetUsd } and refuses anything else (DrillScheduleInvalid, Reason target-invalid).
    #>
    [CmdletBinding()]
    param([AllowNull()][AllowEmptyString()][string]$Json)

    $fail = { throw (New-DrillScheduleError -Reason 'target-invalid' -Message 'The launch target is missing or malformed.') }
    if ([string]::IsNullOrWhiteSpace($Json)) { & $fail }
    try { $document = ConvertFrom-Json -InputObject $Json } catch { & $fail }
    if (-not (Test-DrillObject -Value $document)) { & $fail }
    $memberName = Get-DrillMemberName -Object $document
    foreach ($name in $memberName) { if ($name -cnotin @('customerId', 'cellId', 'region', 'sourceCellRg', 'ttlMinutes', 'budgetUsd')) { & $fail } }
    foreach ($member in @('customerId', 'cellId')) { $value = Get-DrillMember -Object $document -Name $member; if ($value -isnot [string] -or $value -cnotmatch $script:IdPattern) { & $fail } }
    $region = Get-DrillMember -Object $document -Name 'region'
    $source = Get-DrillMember -Object $document -Name 'sourceCellRg'
    if ($region -isnot [string] -or $region -cnotmatch $script:RegionPattern) { & $fail }
    if ($source -isnot [string] -or $source -cnotmatch $script:GroupPattern) { & $fail }
    $ttl = ConvertTo-WholeNumber -Value (Get-DrillMember -Object $document -Name 'ttlMinutes')
    if ($null -eq $ttl -or $ttl -lt 30 -or $ttl -gt 1440) { & $fail }
    $budget = Get-DrillMember -Object $document -Name 'budgetUsd'
    if ($null -ne $budget -and -not (Test-PositiveNumber -Value $budget)) { & $fail }
    [pscustomobject][ordered]@{
        customerId   = [string](Get-DrillMember -Object $document -Name 'customerId')
        cellId       = [string](Get-DrillMember -Object $document -Name 'cellId')
        region       = $region
        sourceCellRg = $source
        ttlMinutes   = $ttl
        budgetUsd    = $(if ($null -eq $budget) { $null } else { [double]$budget })
    }
}

function Start-DrillRunnerExecution {
    <#
    .SYNOPSIS
        Starts one execution of the runner job for a window and returns { Started, ExecutionName }. It is never retried.

    .DESCRIPTION
        Reads the runner job (it must be a Manual job whose container env holds no secretRef), then posts .../start with the template that names the container and its env: the
        job's own variables, with FORGE_RUN_ID, FORGE_SCHEDULE_ID, FORGE_WINDOW_START_UTC and FORGE_TARGET_JSON set to the window's values. The body holds no image, no command and no args:
        the dispatcher holds Microsoft.App/jobs/start/action and is highly trusted, and this code never uses that to override more than the four values. The answer of the start is
        not known (Learn: 200 with the execution, or 202 with no body): the execution name is its name, else the last segment of its id, else empty, and the start is reported either way.
        -WhatIf starts nothing.
    #>
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [Parameter(Mandatory)][pscustomobject]$Context,
        [Parameter(Mandatory)][string]$RunnerJobId,
        [Parameter(Mandatory)][object]$Window
    )

    $null = Get-DrillJobIdPart -RunnerJobId $RunnerJobId
    Assert-DrillWindow -Window $Window
    $jobUri = "${RunnerJobId}?api-version=$(Get-DrillApiVersion -Name jobs)"
    $job = Invoke-ScanAzRest -Context $Context -Uri $jobUri
    $trigger = Get-DrillMember -Object (Get-DrillMember -Object (Get-DrillMember -Object $job -Name 'properties') -Name 'configuration') -Name 'triggerType'
    if ($trigger -isnot [string] -or -not [string]::Equals($trigger, 'Manual', [System.StringComparison]::Ordinal)) {
        throw (New-DrillScheduleError -Reason 'runner-not-manual' -Message 'The runner job is not a Manual job, so it is not started.')
    }
    $containerValue = Get-DrillMember -Object (Get-DrillMember -Object (Get-DrillMember -Object $job -Name 'properties') -Name 'template') -Name 'containers'
    $containers = @($containerValue | Where-Object { $null -ne $_ })
    $containerName = if ($containers.Count -gt 0) { Get-DrillMember -Object $containers[0] -Name 'name' } else { $null }
    if ($containerName -isnot [string] -or $containerName.Length -eq 0) { throw (New-DrillScheduleError -Reason 'runner-template' -Message 'The runner job has no named container.') }
    $override = [ordered]@{
        FORGE_RUN_ID           = [string]$Window.runId
        FORGE_SCHEDULE_ID      = [string]$Window.scheduleId
        FORGE_WINDOW_START_UTC = [string]$Window.windowStartUtc
        FORGE_TARGET_JSON      = ConvertTo-DrillTargetJson -Window $Window
    }
    $variables = [System.Collections.Generic.List[object]]::new()
    $envValue = Get-DrillMember -Object $containers[0] -Name 'env'
    foreach ($item in @($envValue | Where-Object { $null -ne $_ })) {
        if (Get-DrillMember -Object $item -Name 'secretRef' -HasMember) { throw (New-DrillScheduleError -Reason 'runner-has-secret' -Message 'The runner job holds a secret reference: it must hold none.') }
        $variable = Get-DrillMember -Object $item -Name 'name'
        if ($variable -isnot [string] -or $override.Contains($variable)) { continue }
        $variables.Add([ordered]@{ name = $variable; value = [string](Get-DrillMember -Object $item -Name 'value') })
    }
    foreach ($name in $override.Keys) { $variables.Add([ordered]@{ name = $name; value = [string]$override[$name] }) }
    $body = [ordered]@{ template = [ordered]@{ containers = @([ordered]@{ name = $containerName; env = $variables.ToArray() }) } }
    if (-not $PSCmdlet.ShouldProcess($RunnerJobId, 'Start one execution of the runner job')) { return [pscustomobject][ordered]@{ Started = $false; ExecutionName = '' } }
    $answer = Invoke-ScanAzRest -Context $Context -Uri "$RunnerJobId/start?api-version=$(Get-DrillApiVersion -Name jobs)" -Method POST -Body $body
    $name = Get-DrillMember -Object $answer -Name 'name'
    if ($name -isnot [string] -or $name.Length -eq 0) {
        $id = Get-DrillMember -Object $answer -Name 'id'
        $name = if ($id -is [string] -and $id.Length -gt 0) { $id.TrimEnd('/').Split('/')[-1] } else { '' }
    }
    [pscustomobject][ordered]@{ Started = $true; ExecutionName = $(if ($name -cmatch $script:ExecutionPattern) { $name } else { '' }) }
}

function New-TriggerResult {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
    [CmdletBinding()]
    param([Parameter(Mandatory)][ValidateSet('started', 'skipped', 'held')][string]$Decision, [string]$Reason, [string]$RunId, [string]$ExecutionName)

    [pscustomobject][ordered]@{ decision = $Decision; reason = $(if ([string]::IsNullOrEmpty($Reason)) { $null } else { $Reason }); runId = $RunId; executionName = $ExecutionName }
}

function Invoke-DrillTrigger {
    <#
    .SYNOPSIS
        Starts the runner for one window unless the window is expired, held by an admission check, or already started, and returns { decision, reason, runId, executionName }.

    .DESCRIPTION
        decision is started, skipped (reason window-expired, duplicate-trigger, claim-failed or what-if) or held (the reason of the check that blocked). The order is the window
        (expired when it began more than -StartWindowMinutes ago: 120 minutes is admitted and 121 is not), the marker group (Test-WindowStarted: present means duplicate-trigger,
        and a read that fails means claim-failed, never "not started"), the admission checks and then the start (a start that fails is claim-failed and is never retried).
        -AdmissionCheck is a list of script blocks, each called with the window and returning { id, decision, reason } with the decision admit or block; any answer but admit, a
        check that throws and a check that returns nothing hold the window. The list is empty by default. -WhatIf starts nothing and answers skipped with the reason what-if.
    #>
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [Parameter(Mandatory)][pscustomobject]$Context,
        [Parameter(Mandatory)][object]$Window,
        [Parameter(Mandatory)][string]$RunnerJobId,
        [Parameter(Mandatory)][datetime]$NowUtc,
        [ValidateRange(1, 1440)][int]$StartWindowMinutes = 120,
        [scriptblock[]]$AdmissionCheck = @()
    )

    Assert-DrillWindow -Window $Window
    $job = Get-DrillJobIdPart -RunnerJobId $RunnerJobId
    $now = ConvertTo-WholeSecondUtc -Value $NowUtc
    $start = ConvertFrom-InstantText -Value $Window.windowStartUtc
    $runId = [string]$Window.runId
    if ($start -gt $now) { throw (New-DrillScheduleError -Reason 'window-in-future' -Message 'The window has not started yet.') }
    if (($now - $start).TotalSeconds -gt ($StartWindowMinutes * 60)) { return New-TriggerResult -Decision skipped -Reason 'window-expired' -RunId $runId }
    try { $started = Test-WindowStarted -Context $Context -SubscriptionId $job.SubscriptionId -RunId $runId }
    catch { return New-TriggerResult -Decision skipped -Reason 'claim-failed' -RunId $runId }
    if ($started) { return New-TriggerResult -Decision skipped -Reason 'duplicate-trigger' -RunId $runId }
    foreach ($check in @($AdmissionCheck | Where-Object { $null -ne $_ })) {
        $verdict = $null
        try { $verdict = & $check $Window }
        catch { $verdict = $null } # a check that throws holds the window: the window is never started on a failed check
        $decision = if ($null -ne $verdict) { Get-DrillMember -Object $verdict -Name 'decision' } else { $null }
        if ($decision -is [string] -and [string]::Equals($decision, 'admit', [System.StringComparison]::Ordinal)) { continue }
        $reason = if ($null -ne $verdict) { Get-DrillMember -Object $verdict -Name 'reason' } else { $null }
        return New-TriggerResult -Decision held -Reason $(if ($reason -is [string] -and $reason -cmatch $script:ReasonPattern) { $reason } else { 'admission-blocked' }) -RunId $runId
    }
    if (-not $PSCmdlet.ShouldProcess($RunnerJobId, 'Start the runner for the window')) { return New-TriggerResult -Decision skipped -Reason 'what-if' -RunId $runId }
    try { $execution = Start-DrillRunnerExecution -Context $Context -RunnerJobId $RunnerJobId -Window $Window -Confirm:$false }
    catch { return New-TriggerResult -Decision skipped -Reason 'claim-failed' -RunId $runId }
    New-TriggerResult -Decision started -RunId $runId -ExecutionName $execution.ExecutionName
}

# ---- the run context event ----

function Get-DrillProtectedScope {
    # The names of the protectedScopes of a drill.started record: the source group, then each additional protected name that the default reject list does not already cover. At most 12.
    [CmdletBinding()]
    [OutputType([string[]])]
    param([Parameter(Mandatory)][string]$SourceCellRg, [AllowNull()][string[]]$ProtectedResourceGroup = @())

    $scope = [System.Collections.Generic.List[string]]::new()
    $scope.Add($SourceCellRg)
    $default = @(Get-ProtectedResourceGroups)
    foreach ($name in @($ProtectedResourceGroup | Where-Object { -not [string]::IsNullOrEmpty($_) })) {
        $null = Get-ProtectedResourceGroups -Additional @($name)
        $covered = $false
        if ($name.EndsWith('*', [System.StringComparison]::Ordinal)) { $covered = @($default | Where-Object { [string]::Equals($_, $name, [System.StringComparison]::OrdinalIgnoreCase) }).Count -gt 0 }
        else { $covered = Test-ResourceGroupProtected -Name $name }
        if ($covered) { continue }
        if (@($scope | Where-Object { [string]::Equals($_, $name, [System.StringComparison]::OrdinalIgnoreCase) }).Count -gt 0) { continue }
        $scope.Add($name)
    }
    if ($scope.Count -gt 12) { throw (New-DrillScheduleError -Reason 'protected-scope' -Message 'A drill.started record names at most 12 protected scopes: the source group and 11 more.') }
    , $scope.ToArray()
}

function New-DrillRunContext {
    <#
    .SYNOPSIS
        The fields of a drill.started record for a window: the run context that the sweeper rebuilds its cleanup context from. Write it with Write-LifecycleEvent -Type drill.started -Field.

    .DESCRIPTION
        runId, scheduleId, origin (dispatcher or runner), windowStartUtc, sourceCellRg, twinSubscriptionId, twinResourceGroup (Get-DrillTwinGroupName), protectedScopes (the source group
        and the additional protected groups beyond the reject list, at most 12) and, for the runner only, claimedUtc and executionName. The schema is closed, so a dispatcher record
        never carries the last two.
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
    [CmdletBinding()]
    [OutputType([System.Collections.Specialized.OrderedDictionary])]
    param(
        [Parameter(Mandatory)][ValidateSet('dispatcher', 'runner', IgnoreCase = $false)][string]$Origin,
        [Parameter(Mandatory)][object]$Window,
        [Parameter(Mandatory)][string]$SubscriptionId,
        [AllowNull()][string[]]$ProtectedResourceGroup = @(),
        [string]$ClaimedUtc,
        [string]$ExecutionName
    )

    $runId = [string](Get-DrillMember -Object $Window -Name 'runId')
    $context = [ordered]@{
        runId              = $runId
        scheduleId         = [string](Get-DrillMember -Object $Window -Name 'scheduleId')
        origin             = $Origin
        windowStartUtc     = [string](Get-DrillMember -Object $Window -Name 'windowStartUtc')
        sourceCellRg       = [string](Get-DrillMember -Object $Window -Name 'sourceCellRg')
        twinSubscriptionId = $SubscriptionId
        twinResourceGroup  = Get-DrillTwinGroupName -RunId $runId
        protectedScopes    = Get-DrillProtectedScope -SourceCellRg ([string](Get-DrillMember -Object $Window -Name 'sourceCellRg')) -ProtectedResourceGroup $ProtectedResourceGroup
    }
    if ([string]::Equals($Origin, 'runner', [System.StringComparison]::Ordinal)) {
        $context['claimedUtc'] = $ClaimedUtc
        $context['executionName'] = $ExecutionName
    }
    $context
}

# ---- the marker group: the claim, the heartbeat and the end ----

function Invoke-DrillTagMerge {
    # The one tag write of this group: the Tags API with the operation Merge (documented, not measured: it adds and updates names and never removes one). Never Replace.
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [Parameter(Mandatory)][pscustomobject]$Context,
        [Parameter(Mandatory)][string]$SubscriptionId,
        [Parameter(Mandatory)][string]$ResourceGroup,
        [Parameter(Mandatory)][System.Collections.IDictionary]$Tag
    )

    if (-not $PSCmdlet.ShouldProcess($ResourceGroup, 'Merge tags onto the marker group')) { return }
    $uri = "/subscriptions/$SubscriptionId/resourceGroups/$ResourceGroup/providers/Microsoft.Resources/tags/default?api-version=$(Get-DrillApiVersion -Name tags)"
    $body = [ordered]@{ operation = 'Merge'; properties = [ordered]@{ tags = $Tag } }
    [void](Invoke-ScanAzRest -Context $Context -Uri $uri -Method PATCH -Body $body)
}

function New-DrillClaimTag {
    # The run tags of the marker group (Get-ForgeRunTag with -Role drill-marker and the claim time as -Now, passed on complete) and the coordination tags, in two maps,
    # and the two together as one table for a write. TtlMinutes counts from the claim to the expiry.
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$RunId,
        [Parameter(Mandatory)][int]$TtlMinutes,
        [Parameter(Mandatory)][datetime]$Claim,
        [Parameter(Mandatory)][string]$ExecutionName,
        [Parameter(Mandatory)][string]$WindowStartUtc,
        [Parameter(Mandatory)][string]$CustomerId,
        [Parameter(Mandatory)][string]$HeartbeatUtc,
        [string]$State = 'running'
    )

    $run = Get-ForgeRunTag -RunId $RunId -TtlMinutes $TtlMinutes -Now $Claim -Role $script:RunTagRoleWord
    $coordination = [ordered]@{}
    $coordination[$script:ClaimedByKey] = $ExecutionName
    $coordination[$script:ClaimedUtcKey] = ConvertTo-InstantText -Value $Claim
    $coordination[$script:HeartbeatUtcKey] = $HeartbeatUtc
    $coordination[$script:WindowStartKey] = $WindowStartUtc
    $coordination[$script:CustomerIdKey] = $CustomerId
    $coordination[$script:RunStateKey] = $State
    $all = [ordered]@{}
    foreach ($key in $run.Keys) { $all[$key] = $run[$key] }
    foreach ($key in $coordination.Keys) { $all[$key] = $coordination[$key] }
    [pscustomobject]@{ Run = $run; Coordination = $coordination; All = $all }
}

function New-DrillClaimResult {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Outcome, [string]$Reason, [string]$RunId, [string]$MarkerGroup, [string]$ExecutionName, [string]$ClaimedUtc, [string]$ExpiresUtc,
        [string]$WindowStartUtc, [string]$CustomerId, [string]$SourceCellRg, [int]$TtlMinutes = 0)

    [pscustomobject][ordered]@{
        Outcome        = $Outcome
        Reason         = $(if ([string]::IsNullOrEmpty($Reason)) { $null } else { $Reason })
        RunId          = $RunId
        MarkerGroup    = $MarkerGroup
        ExecutionName  = $ExecutionName
        ClaimedUtc     = $ClaimedUtc
        ExpiresUtc     = $ExpiresUtc
        WindowStartUtc = $WindowStartUtc
        CustomerId     = $CustomerId
        SourceCellRg   = $SourceCellRg
        TtlMinutes     = $TtlMinutes
    }
}

function Enter-DrillRun {
    <#
    .SYNOPSIS
        The runner claims a window: it creates the marker group with its tags, waits, reads the group again and proceeds only when the claim is its own.

    .DESCRIPTION
        Returns { Outcome, Reason, RunId, MarkerGroup, ExecutionName, ClaimedUtc, ExpiresUtc, WindowStartUtc, CustomerId, SourceCellRg, TtlMinutes }. Outcome is claimed, resumed (the same
        execution name found its own claim: a platform retry), duplicate-trigger (another execution holds the window, or the run already ended), unavailable (Reason claim-failed: an Azure call
        failed or the claim time cannot be read; nothing is started) or what-if.

        Assert-NotSourceCellRg runs before any write. The expiry is the actual claim time plus ttlMinutes plus 30 minutes, never counted from the window start, so a window
        admitted late is not born expired. The claim time is read once (-NowUtc, a DateTime of kind Utc) and is the one -Now of the group's whole life. A resume reads the claim time back
        from forge-claimed-utc with ConvertTo-TagInstantText, and a value that is not an instant refuses the resume. Two racing claimants both write and both read again after
        -SettleSeconds: the group holds the last write, so exactly one of them finds its own claim.
    #>
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [Parameter(Mandatory)][pscustomobject]$Context,
        [Parameter(Mandatory)][string]$SubscriptionId,
        [Parameter(Mandatory)][object]$Window,
        [Parameter(Mandatory)][string]$ExecutionName,
        [datetime]$NowUtc,
        [ValidateRange(0, 300)][int]$SettleSeconds = 5
    )

    Assert-DrillWindow -Window $Window
    if ($ExecutionName -cnotmatch $script:ExecutionPattern) { throw [System.ArgumentException]::new('The execution name is 1 to 80 characters of letters, digits, dots, underscores and hyphens.', 'ExecutionName') }
    $runId = [string]$Window.runId
    $marker = Get-DrillTwinGroupName -RunId $runId
    Assert-NotSourceCellRg -TwinRg $marker -SourceCellRg ([string]$Window.sourceCellRg)
    $claim = if ($PSBoundParameters.ContainsKey('NowUtc')) { ConvertTo-WholeSecondUtc -Value $NowUtc } else { ConvertTo-WholeSecondUtc -Value ([datetime]::UtcNow) }
    $ttl = ConvertTo-WholeNumber -Value $Window.ttlMinutes
    $windowStart = [string]$Window.windowStartUtc
    $fail = { param([string]$Outcome, [string]$Reason) New-DrillClaimResult -Outcome $Outcome -Reason $Reason -RunId $runId -MarkerGroup $marker -ExecutionName $ExecutionName -WindowStartUtc $windowStart -CustomerId ([string]$Window.customerId) -SourceCellRg ([string]$Window.sourceCellRg) -TtlMinutes $ttl }

    try { $existing = Get-DrillGroup -Context $Context -SubscriptionId $SubscriptionId -Name $marker }
    catch { return (& $fail 'unavailable' 'claim-failed') }
    if ($null -ne $existing) {
        $by = Get-TagText -Tag $existing.Tag -Name $script:ClaimedByKey
        if ($null -eq $by -or -not [string]::Equals($by, $ExecutionName, [System.StringComparison]::Ordinal)) { return (& $fail 'duplicate-trigger' 'duplicate-trigger') }
        $state = Get-TagText -Tag $existing.Tag -Name $script:RunStateKey
        if (-not [string]::Equals($state, 'running', [System.StringComparison]::Ordinal)) { return (& $fail 'duplicate-trigger' 'duplicate-trigger') }
        $claimedText = $null
        $claimedValue = $null
        if ($existing.Tag.TryGetValue($script:ClaimedUtcKey, [ref]$claimedValue)) { $claimedText = ConvertTo-TagInstantText -Value $claimedValue }
        if ($null -eq $claimedText) { return (& $fail 'unavailable' 'claim-failed') }
        $expiresValue = $null
        $expiresText = $null
        if ($existing.Tag.TryGetValue($script:ExpiresKey, [ref]$expiresValue)) { $expiresText = ConvertTo-TagInstantText -Value $expiresValue }
        if ($null -eq $expiresText) { $expiresText = ConvertTo-InstantText -Value ((ConvertFrom-InstantText -Value $claimedText).AddMinutes($ttl + $script:MarkerGraceMinutes)) }
        $resumed = & $fail 'resumed' $null
        $resumed.ClaimedUtc = $claimedText
        $resumed.ExpiresUtc = $expiresText
        return $resumed
    }

    $tag = New-DrillClaimTag -RunId $runId -TtlMinutes ($ttl + $script:MarkerGraceMinutes) -Claim $claim -ExecutionName $ExecutionName -WindowStartUtc $windowStart `
        -CustomerId ([string]$Window.customerId) -HeartbeatUtc (ConvertTo-InstantText -Value $claim)
    if (-not $PSCmdlet.ShouldProcess($marker, 'Claim the window by creating the marker group')) { return (& $fail 'what-if' $null) }
    try {
        $body = [ordered]@{ location = [string]$Window.region; tags = $tag.All }
        [void](Invoke-ScanAzRest -Context $Context -Uri "/subscriptions/$SubscriptionId/resourcegroups/${marker}?api-version=$(Get-DrillApiVersion -Name resourceGroups)" -Method PUT -Body $body)
        if ($SettleSeconds -gt 0) { Start-Sleep -Seconds $SettleSeconds }
        $again = Get-DrillGroup -Context $Context -SubscriptionId $SubscriptionId -Name $marker
    }
    catch { return (& $fail 'unavailable' 'claim-failed') }
    $holder = if ($null -ne $again) { Get-TagText -Tag $again.Tag -Name $script:ClaimedByKey } else { $null }
    if ($null -eq $holder -or -not [string]::Equals($holder, $ExecutionName, [System.StringComparison]::Ordinal)) { return (& $fail 'duplicate-trigger' 'duplicate-trigger') }
    $claimed = & $fail 'claimed' $null
    $claimed.ClaimedUtc = ConvertTo-InstantText -Value $claim
    $claimed.ExpiresUtc = [string]$tag.Run[$script:ExpiresKey]
    $claimed
}

function Get-ClaimDecision {
    # The forge-claimed-by tag of the group decides. This execution: proceed. Another value: refuse. Absent (a template PUT may have replaced the tags): when the group has no
    # drillId tag or this run's, re-merge the whole claim; another run's drillId refuses.
    [CmdletBinding()]
    param([Parameter(Mandatory)][System.Collections.Generic.Dictionary[string, object]]$Tag, [Parameter(Mandatory)][string]$ExecutionName, [Parameter(Mandatory)][string]$RunId)

    $by = Get-TagText -Tag $Tag -Name $script:ClaimedByKey
    if (-not [string]::IsNullOrEmpty($by)) {
        if ([string]::Equals($by, $ExecutionName, [System.StringComparison]::Ordinal)) { return 'proceed' }
        return 'refuse-other'
    }
    $drill = Get-TagText -Tag $Tag -Name 'drillId'
    if ([string]::IsNullOrEmpty($drill) -or [string]::Equals($drill, $RunId, [System.StringComparison]::Ordinal)) { return 'remerge' }
    'refuse-run'
}

function Get-ClaimTagState {
    # What a heartbeat or the end reads from the group: the decision, the run state, the claim time and the current expiry (each $null when it cannot be read as an instant).
    [CmdletBinding()]
    param([Parameter(Mandatory)][pscustomobject]$Group, [Parameter(Mandatory)][object]$Claim)

    $claimedValue = $null
    $expiresValue = $null
    $claimedText = $null
    $expiresText = $null
    if ($Group.Tag.TryGetValue($script:ClaimedUtcKey, [ref]$claimedValue)) { $claimedText = ConvertTo-TagInstantText -Value $claimedValue }
    if ($Group.Tag.TryGetValue($script:ExpiresKey, [ref]$expiresValue)) { $expiresText = ConvertTo-TagInstantText -Value $expiresValue }
    [pscustomobject]@{
        Decision   = Get-ClaimDecision -Tag $Group.Tag -ExecutionName ([string]$Claim.ExecutionName) -RunId ([string]$Claim.RunId)
        State      = Get-TagText -Tag $Group.Tag -Name $script:RunStateKey
        ClaimedUtc = $claimedText
        ClaimedSet = $Group.Tag.ContainsKey($script:ClaimedUtcKey)
        ExpiresUtc = $expiresText
    }
}

function Send-DrillHeartbeat {
    <#
    .SYNOPSIS
        Renews the expiry of the marker group while the drill runs and writes forge-heartbeat-utc: { Outcome, Reason, HeartbeatUtc, ExpiresUtc }.

    .DESCRIPTION
        Outcome is renewed, refused (Reason claimed-by-another, another-run, claim-time-unreadable or marker-missing), not-running (forge-run-state is not running, so no heartbeat runs after
        Exit-DrillRun), unavailable (an Azure call failed) or what-if. The group's forge-claimed-by is read first: this execution proceeds, another value refuses, and an
        absent one with no drillId (or this run's) re-merges the whole claim in the same single Merge call, so that a template that replaced the tags does not make every later heartbeat
        refuse.

        The new expiry is the later of the current one and now + 30 minutes, never past forge-claimed-utc + MaxRunMinutes, and an expiry that is already later is not shortened. It is
        written only through Get-ForgeRunTag with -TtlMinutes the whole minutes from the claim to the new expiry (rounded up), the claim time as -Now and -Role drill-marker, passed
        on complete. The claim time is read back from forge-claimed-utc with ConvertTo-TagInstantText (a value that is not an instant refuses the heartbeat); only when the tag is
        absent is the claim time of -Claim used. -Claim is the object that Enter-DrillRun returned; its ExpiresUtc is updated in place. A drill.heartbeat event goes to -EventSink.
    #>
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [Parameter(Mandatory)][pscustomobject]$Context,
        [Parameter(Mandatory)][string]$SubscriptionId,
        [Parameter(Mandatory)][pscustomobject]$Claim,
        [datetime]$NowUtc,
        [ValidateRange(60, 10080)][int]$MaxRunMinutes = 300,
        [scriptblock]$EventSink
    )

    $now = if ($PSBoundParameters.ContainsKey('NowUtc')) { ConvertTo-WholeSecondUtc -Value $NowUtc } else { ConvertTo-WholeSecondUtc -Value ([datetime]::UtcNow) }
    $marker = [string]$Claim.MarkerGroup
    Assert-NotSourceCellRg -TwinRg $marker -SourceCellRg ([string]$Claim.SourceCellRg)
    $result = { param([string]$Outcome, [string]$Reason, [string]$Expires) [pscustomobject][ordered]@{ Outcome = $Outcome; Reason = $(if ([string]::IsNullOrEmpty($Reason)) { $null } else { $Reason }); HeartbeatUtc = (ConvertTo-InstantText -Value $now); ExpiresUtc = $Expires } }
    try { $group = Get-DrillGroup -Context $Context -SubscriptionId $SubscriptionId -Name $marker }
    catch { return (& $result 'unavailable' 'read-failed' ([string]$Claim.ExpiresUtc)) }
    if ($null -eq $group) { return (& $result 'refused' 'marker-missing' ([string]$Claim.ExpiresUtc)) }
    $read = Get-ClaimTagState -Group $group -Claim $Claim
    switch ($read.Decision) {
        'refuse-other' { return (& $result 'refused' 'claimed-by-another' ([string]$Claim.ExpiresUtc)) }
        'refuse-run' { return (& $result 'refused' 'another-run' ([string]$Claim.ExpiresUtc)) }
    }
    $remerge = [string]::Equals($read.Decision, 'remerge', [System.StringComparison]::Ordinal)
    if (-not $remerge -and -not [string]::Equals($read.State, 'running', [System.StringComparison]::Ordinal)) { return (& $result 'not-running' 'not-running' ([string]$Claim.ExpiresUtc)) }
    $claimedText = if ($read.ClaimedSet) { $read.ClaimedUtc } else { [string]$Claim.ClaimedUtc }
    if ($null -eq $claimedText) { return (& $result 'refused' 'claim-time-unreadable' ([string]$Claim.ExpiresUtc)) }
    $claimedAt = ConvertFrom-InstantText -Value $claimedText
    if ($null -eq $claimedAt) { return (& $result 'refused' 'claim-time-unreadable' ([string]$Claim.ExpiresUtc)) }
    $current = if ($remerge -or $null -eq $read.ExpiresUtc) { ConvertFrom-InstantText -Value ([string]$Claim.ExpiresUtc) } else { ConvertFrom-InstantText -Value $read.ExpiresUtc }
    $ceiling = $claimedAt.AddMinutes($MaxRunMinutes)
    $wanted = $now.AddMinutes($script:RenewalMinutes)
    if ($wanted -gt $ceiling) { $wanted = $ceiling }
    $renewed = if ($null -ne $current -and $current -gt $wanted) { $current } else { $wanted }
    $ttl = [int][System.Math]::Ceiling(($renewed - $claimedAt).TotalMinutes)
    if ($ttl -lt 1) { $ttl = 1 }
    $heartbeat = ConvertTo-InstantText -Value $now
    $tag = New-DrillClaimTag -RunId ([string]$Claim.RunId) -TtlMinutes $ttl -Claim $claimedAt -ExecutionName ([string]$Claim.ExecutionName) -WindowStartUtc ([string]$Claim.WindowStartUtc) `
        -CustomerId ([string]$Claim.CustomerId) -HeartbeatUtc $heartbeat
    $write = if ($remerge) { $tag.All } else {
        $partial = [ordered]@{}
        foreach ($key in $tag.Run.Keys) { $partial[$key] = $tag.Run[$key] }
        $partial[$script:HeartbeatUtcKey] = $heartbeat
        $partial
    }
    if (-not $PSCmdlet.ShouldProcess($marker, 'Renew the expiry of the marker group')) { return (& $result 'what-if' $null ([string]$Claim.ExpiresUtc)) }
    try { Invoke-DrillTagMerge -Context $Context -SubscriptionId $SubscriptionId -ResourceGroup $marker -Tag $write -Confirm:$false }
    catch { return (& $result 'unavailable' 'merge-failed' ([string]$Claim.ExpiresUtc)) }
    $expires = [string]$tag.Run[$script:ExpiresKey]
    $Claim.ExpiresUtc = $expires
    Write-LifecycleEvent -Type 'drill.heartbeat' -Field ([ordered]@{ runId = [string]$Claim.RunId; claimedUtc = $claimedText; heartbeatUtc = $heartbeat; expiresUtc = $expires }) -Sink $EventSink
    & $result 'renewed' $null $expires
}

function Exit-DrillRun {
    <#
    .SYNOPSIS
        Ends the claim: sets forge-run-state to completed or failed and re-merges the run tags: { Outcome, Reason, State }.

    .DESCRIPTION
        Outcome is merged, refused (Reason claimed-by-another, another-run, claim-time-unreadable or marker-missing), unavailable or what-if. It reads forge-claimed-by first like the heartbeat. The tags it writes are the latest Get-ForgeRunTag map of the run (-Role drill-marker, the claim time as -Now, the expiry of the claim or of the last renewal)
        passed on complete through the Tags API operation Merge, so a twin deployment that replaced the group's tags cannot hide the group from the sweeper; the call is idempotent, and
        tags that are already there (the driver merges its own after Stage 1) leave the group unchanged. After it no heartbeat runs. The calls use Get-ScanCleanupContext
        with a 600 second budget, so the end runs after the deadline of the job.
    #>
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [Parameter(Mandatory)][pscustomobject]$Context,
        [Parameter(Mandatory)][string]$SubscriptionId,
        [Parameter(Mandatory)][pscustomobject]$Claim,
        [Parameter(Mandatory)][ValidateSet('completed', 'failed', IgnoreCase = $false)][string]$State,
        [datetime]$NowUtc
    )

    $now = if ($PSBoundParameters.ContainsKey('NowUtc')) { ConvertTo-WholeSecondUtc -Value $NowUtc } else { ConvertTo-WholeSecondUtc -Value ([datetime]::UtcNow) }
    $marker = [string]$Claim.MarkerGroup
    Assert-NotSourceCellRg -TwinRg $marker -SourceCellRg ([string]$Claim.SourceCellRg)
    $cleanup = Get-ScanCleanupContext -Context $Context -BudgetSeconds 600
    $result = { param([string]$Outcome, [string]$Reason) [pscustomobject][ordered]@{ Outcome = $Outcome; Reason = $(if ([string]::IsNullOrEmpty($Reason)) { $null } else { $Reason }); State = $State } }
    try { $group = Get-DrillGroup -Context $cleanup -SubscriptionId $SubscriptionId -Name $marker }
    catch { return (& $result 'unavailable' 'read-failed') }
    if ($null -eq $group) { return (& $result 'refused' 'marker-missing') }
    $read = Get-ClaimTagState -Group $group -Claim $Claim
    switch ($read.Decision) {
        'refuse-other' { return (& $result 'refused' 'claimed-by-another') }
        'refuse-run' { return (& $result 'refused' 'another-run') }
    }
    $remerge = [string]::Equals($read.Decision, 'remerge', [System.StringComparison]::Ordinal)
    $claimedText = if ($read.ClaimedSet) { $read.ClaimedUtc } else { [string]$Claim.ClaimedUtc }
    $claimedAt = if ($null -ne $claimedText) { ConvertFrom-InstantText -Value $claimedText } else { $null }
    if ($null -eq $claimedAt) { return (& $result 'refused' 'claim-time-unreadable') }
    $expires = ConvertFrom-InstantText -Value ([string]$Claim.ExpiresUtc)
    if ($null -eq $expires) { return (& $result 'refused' 'claim-time-unreadable') }
    $ttl = [int][System.Math]::Ceiling(($expires - $claimedAt).TotalMinutes)
    if ($ttl -lt 1) { $ttl = 1 }
    $tag = New-DrillClaimTag -RunId ([string]$Claim.RunId) -TtlMinutes $ttl -Claim $claimedAt -ExecutionName ([string]$Claim.ExecutionName) -WindowStartUtc ([string]$Claim.WindowStartUtc) `
        -CustomerId ([string]$Claim.CustomerId) -HeartbeatUtc (ConvertTo-InstantText -Value $now) -State $State
    $write = if ($remerge) { $tag.All } else {
        $partial = [ordered]@{}
        foreach ($key in $tag.Run.Keys) { $partial[$key] = $tag.Run[$key] }
        $partial[$script:RunStateKey] = $State
        $partial
    }
    if (-not $PSCmdlet.ShouldProcess($marker, "End the claim as $State")) { return (& $result 'what-if' $null) }
    try { Invoke-DrillTagMerge -Context $cleanup -SubscriptionId $SubscriptionId -ResourceGroup $marker -Tag $write -Confirm:$false }
    catch { return (& $result 'unavailable' 'merge-failed') }
    & $result 'merged' $null
}

# ---- the runner script's helpers: the child call and the wait ----

function New-DrillChildArgument {
    <#
    .SYNOPSIS
        The argument list of the child pwsh that runs the drill script: -NoProfile -NonInteractive -File <script> -SubscriptionId -Region -SourceCellRg -TwinRg <marker group> -RunId
        -TtlMinutes, then each optional parameter that the script declares (syntax tree) and has a value for, and last -Confirm:$false.

    .DESCRIPTION
        -ArtifactsDir and -WorkspaceResourceId, -StageProfilePath and -RestoreMode are added only when the value is not empty and the param block of the drill script declares
        the parameter: a script that does not declare one never receives it. The list ends with -Confirm:$false, because the drill script has ConfirmImpact High and a non-interactive run
        would stop at the prompt. -DrillScript is a plain file name inside -ScriptRoot: a path separator, a drive, a dot segment or an absolute path is refused.
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
    [CmdletBinding()]
    [OutputType([string[]])]
    param(
        [Parameter(Mandatory)][string]$ScriptRoot,
        [Parameter(Mandatory)][string]$DrillScript,
        [Parameter(Mandatory)][string]$SubscriptionId,
        [Parameter(Mandatory)][string]$Region,
        [Parameter(Mandatory)][string]$SourceCellRg,
        [Parameter(Mandatory)][string]$TwinRg,
        [Parameter(Mandatory)][string]$RunId,
        [Parameter(Mandatory)][int]$TtlMinutes,
        [string]$StageProfilePath,
        [string]$RestoreMode,
        [string]$ArtifactsDir,
        [string]$WorkspaceResourceId
    )

    if ($DrillScript -cnotmatch '^[A-Za-z0-9][A-Za-z0-9._-]*\.ps1\z' -or $DrillScript.Contains('..')) {
        throw (New-DrillScheduleError -Reason 'arguments' -Message 'The drill script must be a plain file name inside the script folder.')
    }
    $path = Join-Path $ScriptRoot $DrillScript
    $declared = Get-ScriptDeclaredParameter -Path $path
    if ($null -eq $declared) { throw (New-DrillScheduleError -Reason 'arguments' -Message 'The drill script is missing or does not parse.') }
    $has = { param([string]$Name) @($declared | Where-Object { [string]::Equals($_, $Name, [System.StringComparison]::OrdinalIgnoreCase) }).Count -gt 0 }
    $list = [System.Collections.Generic.List[string]]::new()
    $list.AddRange([string[]]@('-NoProfile', '-NonInteractive', '-File', $path, '-SubscriptionId', $SubscriptionId, '-Region', $Region, '-SourceCellRg', $SourceCellRg, '-TwinRg', $TwinRg, '-RunId', $RunId,
            '-TtlMinutes', $TtlMinutes.ToString($script:Invariant)))
    foreach ($optional in @(@('StageProfilePath', $StageProfilePath), @('RestoreMode', $RestoreMode), @('ArtifactsDir', $ArtifactsDir), @('WorkspaceResourceId', $WorkspaceResourceId))) {
        if (-not [string]::IsNullOrEmpty($optional[1]) -and (& $has $optional[0])) { $list.Add('-' + $optional[0]); $list.Add([string]$optional[1]) }
    }
    $list.Add('-Confirm:$false')
    , $list.ToArray()
}

function Get-DrillVerdict {
    <#
    .SYNOPSIS
        The verdict of a drill from the stage-6-result.json text: { Overall, Score }.

    .DESCRIPTION
        Overall is read from the key overallResult (member access ignores letter case) with the values pass, partial, fail and error, lower-cased; any other value is error. A file without that key
        maps the legacy boolean pass to pass or fail; no readable file is error. Score is the numeric overall of the file or $null.
    #>
    [CmdletBinding()]
    param([AllowNull()][AllowEmptyString()][string]$Json)

    $unreadable = [pscustomobject][ordered]@{ Overall = 'error'; Score = $null }
    if ([string]::IsNullOrWhiteSpace($Json)) { return $unreadable }
    try { $document = ConvertFrom-Json -InputObject $Json }
    catch { return $unreadable }
    if (-not (Test-DrillObject -Value $document)) { return $unreadable }
    $score = $null
    $overall = $document.PSObject.Properties | Where-Object { [string]::Equals($_.Name, 'overall', [System.StringComparison]::OrdinalIgnoreCase) } | Select-Object -First 1
    if ($null -ne $overall -and $null -ne $overall.Value -and $overall.Value -isnot [string] -and $overall.Value -isnot [bool] -and $overall.Value -is [System.ValueType] -and $overall.Value.GetType().IsPrimitive) {
        $number = [double]$overall.Value
        if ([double]::IsFinite($number)) { $score = $number }
    }
    $verdict = $document.PSObject.Properties | Where-Object { [string]::Equals($_.Name, 'overallResult', [System.StringComparison]::OrdinalIgnoreCase) } | Select-Object -First 1
    if ($null -ne $verdict) {
        $word = if ($verdict.Value -is [string]) { $verdict.Value.ToLowerInvariant() } else { '' }
        if ($word -cin @('pass', 'partial', 'fail', 'error')) { return [pscustomobject][ordered]@{ Overall = $word; Score = $score } }
        return [pscustomobject][ordered]@{ Overall = 'error'; Score = $score }
    }
    $legacy = $document.PSObject.Properties | Where-Object { [string]::Equals($_.Name, 'pass', [System.StringComparison]::OrdinalIgnoreCase) } | Select-Object -First 1
    if ($null -ne $legacy -and $legacy.Value -is [bool]) { return [pscustomobject][ordered]@{ Overall = $(if ($legacy.Value) { 'pass' } else { 'fail' }); Score = $score } }
    [pscustomobject][ordered]@{ Overall = 'error'; Score = $score }
}

function Wait-DrillProcess {
    <#
    .SYNOPSIS
        Waits for a process in slices and calls -Beat after every slice in which it was still running; stops the moment it has exited: { ExitCode, Beats }.

    .DESCRIPTION
        -Process is an object with WaitForExit(milliseconds) (true when it has exited) and ExitCode. -SliceSeconds is the length of a slice (FORGE_HEARTBEAT_MINUTES in the runner). A beat is
        never sent after the process has exited, and -Beat is called with no argument. A -Beat that throws stops nothing: the failure is counted in Failures and the wait goes on, so a heartbeat
        that cannot be sent never kills the drill.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][object]$Process,
        [Parameter(Mandatory)][ValidateRange(0.001, 86400)][double]$SliceSeconds,
        [Parameter(Mandatory)][scriptblock]$Beat
    )

    $beats = 0
    $failures = 0
    $milliseconds = [int][System.Math]::Max(1, [System.Math]::Round($SliceSeconds * 1000.0))
    while (-not $Process.WaitForExit($milliseconds)) {
        $beats++
        try { & $Beat }
        catch { $failures++ }
    }
    [pscustomobject][ordered]@{ ExitCode = [int]$Process.ExitCode; Beats = $beats; Failures = $failures }
}

function Get-DrillSetting {
    <#
    .SYNOPSIS
        A setting of a lifecycle job script: the parameter when it was given, else the environment variable when it is not blank, else the default.

    .DESCRIPTION
        -Given says whether the caller passed the parameter ($PSBoundParameters.ContainsKey). A value from the environment has its white space trimmed. The result is the value as it is
        (the caller converts and checks it): an array default that is empty comes back as nothing, so wrap the call in @() when a list is wanted.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][bool]$Given,
        [AllowNull()][object]$Value,
        [Parameter(Mandatory)][string]$Variable,
        [AllowNull()][object]$Default
    )

    if ($Given) { return $Value }
    $text = [System.Environment]::GetEnvironmentVariable($Variable)
    if (-not [string]::IsNullOrWhiteSpace($text)) { return $text.Trim() }
    $Default
}

function New-DrillRunWindow {
    <#
    .SYNOPSIS
        The window object of a runner, built from the start overrides of the dispatcher: { scheduleId, customerId, cellId, windowStartUtc, runId, ttlMinutes, budgetUsd, region,
        sourceCellRg, origin } with the origin schedule.

    .DESCRIPTION
        -TargetJson is FORGE_TARGET_JSON (ConvertFrom-DrillTarget refuses anything else). The run id must be the one Get-DrillRunId gives for the schedule id and the window text
        (DrillScheduleInvalid, Reason run-id-mismatch), so a runner that was started with a forged run id never reaches a group.
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][AllowNull()][AllowEmptyString()][string]$RunId,
        [Parameter(Mandatory)][AllowNull()][AllowEmptyString()][string]$ScheduleId,
        [Parameter(Mandatory)][AllowNull()][AllowEmptyString()][string]$WindowStartUtc,
        [Parameter(Mandatory)][AllowNull()][AllowEmptyString()][string]$TargetJson
    )

    $target = ConvertFrom-DrillTarget -Json $TargetJson
    $window = [pscustomobject][ordered]@{
        scheduleId     = $ScheduleId
        customerId     = $target.customerId
        cellId         = $target.cellId
        windowStartUtc = $WindowStartUtc
        runId          = $RunId
        ttlMinutes     = $target.ttlMinutes
        budgetUsd      = $target.budgetUsd
        region         = $target.region
        sourceCellRg   = $target.sourceCellRg
        origin         = 'schedule'
    }
    Assert-DrillWindow -Window $window
    $window
}

Export-ModuleMember -Function Test-DrillScheduleSpec, ConvertTo-DrillScheduleEntry, Export-DrillSchedules, ConvertFrom-DrillScheduleExport, Test-CronMatch, Get-CronOccurrence, Get-OpenWindows,
    Test-BlackoutWindow, Test-DrillDriverReady, Test-WindowStarted, Start-DrillRunnerExecution, Invoke-DrillTrigger, New-DrillRunContext, Enter-DrillRun, Send-DrillHeartbeat, Exit-DrillRun,
    ConvertFrom-DrillTarget, New-DrillChildArgument, Get-DrillVerdict, Wait-DrillProcess, Get-DrillJobIdPart, Get-DrillSetting, New-DrillRunWindow
