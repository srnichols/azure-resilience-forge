#Requires -Version 7.4

<#
.SYNOPSIS
    The contract of the continuous-validation lane of the drill lifecycle: the signal, the drill request that a signal may ask for, and what reads them.

.DESCRIPTION
    A signal (schema/continuous-signal.schema.json) is ids, counts and times, written by a monitor that is not part of this repository. A drill request
    (schema/drill-request.schema.json) asks for one drill of one customer and cell; a signal can only ask for a drill that a person approves. This module validates, converts and reads
    those two documents. It builds no monitor, detects nothing, writes nothing, reads no clock and calls no Azure API: every function takes its time from the caller.

    ConvertTo-DrillRequest turns signals of one customer and cell into one request of origin signal that awaits approval. The request id is req- and the first 16 hex digits of the SHA-256
    of the sorted signal ids joined by commas, a bar, the customer id, a bar and the cell id, so the same signals give the same request on every call.

    Get-DrillRequestsDue reads the request text of the dispatcher (the JSON of FORGE_REQUESTS: one request or a list) element by element, each judged on its own raw text, and gives { Window[], Skipped[] }:
    the windows of the requests that may start (approved or needing no approval, started and not older than two start windows), in the order of the requests, and the skips that the dispatcher
    writes as drill.skipped events (invalid-drill-request, no-schedule-target, blackout). A request that awaits approval or was rejected, one that has not started and one that is older than two
    start windows are never windows and never events. The request id plays the schedule id of the window; the run id is the one of Get-DrillRunId for it.

    Get-LatestSignal reads one file or the .json files of one folder (not its subfolders) and gives the latest valid signal of each customer, cell and kind: { Signal[], Total, Valid, Invalid }.
    Get-SignalKindName gives the four kinds that the signal schema lists.

    Judging a document: the raw text must pass Test-Json against the committed schema, no object in it may name a member twice (a validator and a reader would disagree about the value), every time must
    be a real calendar instant (the schema checks the shape only) and a count must be written as an integer (the schema also lets 2.0 and 1e2 through; the reader refuses them). The module proves at
    import that each schema refuses {} and accepts a minimal document, so a schema that Test-Json cannot read stops the import.

    Typed errors: a value that cannot be used is a ContinuousSignalError with a Reason (no-signal, too-many-signals, signal-invalid, mixed-target, duplicate-signal, requested-utc, request-invalid,
    source-missing, source-too-large, schema-unreadable, schema-unusable) or an ArgumentException that names the member; neither repeats a value of the input.
#>

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

Import-Module (Join-Path $PSScriptRoot 'DrillLifecycle.Common.psm1')
Import-Module (Join-Path $PSScriptRoot 'DrillSchedule.psm1')

if (-not ('ContinuousSignalError' -as [type])) {
    Add-Type -TypeDefinition @'
public class ContinuousSignalError : System.Exception {
    public string Reason { get; private set; }
    public ContinuousSignalError(string reason, string message) : base(message) { Reason = reason; }
}
'@
}

# ---- constants ----
$script:Invariant = [System.Globalization.CultureInfo]::InvariantCulture
$script:InstantFormat = 'yyyy-MM-dd\THH:mm:ss\Z'
$script:SchemaDirectory = Join-Path (Split-Path -Parent $PSScriptRoot) 'schema'
$script:SignalSchemaFile = 'continuous-signal.schema.json'
$script:RequestSchemaFile = 'drill-request.schema.json'
$script:RequestIdPrefix = 'req-'
$script:RequestIdDigits = 16
$script:MaxSignalsPerRequest = 50
$script:MaxRequestElements = 1000
$script:MaxRequestBytes = 1048576
$script:MaxSignalFileBytes = 65536
$script:MaxSignalFiles = 10000
# A request window is listed for this many start windows more than the one in which the queue still admits it, so that the queue writes window-expired for it once before it is dropped
# (the default of -ExtraStartWindows; the dispatcher passes 0 when no queue is configured, because nothing there would say window-expired).
$script:ExtraStartWindows = 1
$script:ApprovalWaiting = [string[]]@('awaiting-approval', 'rejected')

function New-SignalError {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
    [CmdletBinding()]
    [OutputType([ContinuousSignalError])]
    param([Parameter(Mandatory)][string]$Reason, [Parameter(Mandatory)][string]$Message)

    [ContinuousSignalError]::new($Reason, $Message)
}

# ---- reading what the callers give: ordinal member names, no strict-mode throw ----

function Get-EntryMember {
    # The value of the member Name of a dictionary or an object (ordinal name), or $null when there is none.
    [CmdletBinding()]
    param([AllowNull()][object]$Object, [Parameter(Mandatory)][string]$Name)

    if ($Object -is [System.Collections.IDictionary]) {
        foreach ($key in @($Object.Keys)) {
            if ($key -is [string] -and [string]::Equals($key, $Name, [System.StringComparison]::Ordinal)) { return , $Object[$key] }
        }
    }
    elseif ($null -ne $Object -and $Object -isnot [string] -and $Object -isnot [System.ValueType]) {
        foreach ($property in $Object.PSObject.Properties) {
            if ([string]::Equals($property.Name, $Name, [System.StringComparison]::Ordinal)) { return , $property.Value }
        }
    }
    , $null
}

function ConvertTo-WholeMinute {
    # An int from a number that holds a whole count (120 and 120.0 are both 120), or $null.
    [CmdletBinding()]
    param([AllowNull()][object]$Value)

    if ($Value -is [int]) { return $Value }
    if ($Value -is [long] -and $Value -ge [int]::MinValue -and $Value -le [int]::MaxValue) { return [int]$Value }
    if ($Value -is [double] -and [double]::IsFinite($Value) -and [System.Math]::Floor($Value) -eq $Value -and $Value -ge [int]::MinValue -and $Value -le [int]::MaxValue) { return [int]$Value }
    $null
}

function ConvertTo-WholeSecond {
    # A DateTime of kind Utc with the fraction of a second dropped; Local and Unspecified are refused (the name of the parameter says UTC).
    [CmdletBinding()]
    [OutputType([datetime])]
    param([Parameter(Mandatory)][datetime]$Value)

    if ($Value.Kind -ne [System.DateTimeKind]::Utc) {
        throw [System.ArgumentException]::new('The value must be a DateTime of kind Utc: a local or unspecified one could be read hours off.', 'NowUtc')
    }
    [datetime]::new($Value.Ticks - ($Value.Ticks % [System.TimeSpan]::TicksPerSecond), [System.DateTimeKind]::Utc)
}

function ConvertFrom-StrictInstant {
    # The strict text yyyy-MM-ddTHH:mm:ssZ as a DateTime of kind Utc. The caller has checked it with Test-InstantText.
    [CmdletBinding()]
    [OutputType([datetime])]
    param([Parameter(Mandatory)][string]$Text)

    [datetime]::ParseExact($Text, $script:InstantFormat, $script:Invariant, [System.Globalization.DateTimeStyles]::AssumeUniversal -bor [System.Globalization.DateTimeStyles]::AdjustToUniversal)
}

function Test-InstantText {
    # Whether the value is the strict instant text of a calendar date that exists: the schema checks the shape of a time and this checks the calendar.
    [CmdletBinding()]
    [OutputType([bool])]
    param([AllowNull()][object]$Value)

    ($Value -is [string]) -and ($null -ne (ConvertTo-TagInstantText -Value $Value))
}

# ---- judging a JSON document ----

function Test-JsonText {
    [CmdletBinding()]
    [OutputType([bool])]
    param([AllowNull()][AllowEmptyString()][string]$Json, [Parameter(Mandatory)][string]$Schema)

    if ([string]::IsNullOrWhiteSpace($Json)) { return $false }
    try { return ((Test-Json -Json $Json -Schema $Schema -ErrorAction SilentlyContinue) -eq $true) }
    catch { return $false } # a text that Test-Json cannot judge is a text that is not valid
}

function Test-DuplicateName {
    # Whether an object inside the element names a member twice (ordinal): System.Text.Json keeps both, so Test-Json and the reader could judge different values.
    [CmdletBinding()]
    [OutputType([bool])]
    param([Parameter(Mandatory)][System.Text.Json.JsonElement]$Element)

    if ($Element.ValueKind -eq [System.Text.Json.JsonValueKind]::Object) {
        $seen = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
        foreach ($property in $Element.EnumerateObject()) {
            if (-not $seen.Add($property.Name)) { return $true }
            if (Test-DuplicateName -Element $property.Value) { return $true }
        }
    }
    elseif ($Element.ValueKind -eq [System.Text.Json.JsonValueKind]::Array) {
        foreach ($item in $Element.EnumerateArray()) { if (Test-DuplicateName -Element $item) { return $true } }
    }
    $false
}

function Get-JsonText {
    # The text of the member Name of an object element, or $null when it is JSON null.
    [CmdletBinding()]
    param([Parameter(Mandatory)][System.Text.Json.JsonElement]$Element, [Parameter(Mandatory)][string]$Name)

    $value = $Element.GetProperty($Name)
    if ($value.ValueKind -eq [System.Text.Json.JsonValueKind]::Null) { return $null }
    $value.GetString()
}

function Read-SchemaText {
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][string]$Name)

    try { [System.IO.File]::ReadAllText((Join-Path $script:SchemaDirectory $Name), [System.Text.UTF8Encoding]::new($false, $true)) }
    catch { throw (New-SignalError -Reason 'schema-unreadable' -Message "The schema file $Name cannot be read.") }
}

function Assert-SchemaUsable {
    # A schema that Test-Json cannot read would call every document valid or every document not valid, so each one is proved on {} (refused) and on a minimal document (accepted).
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Schema, [Parameter(Mandatory)][string]$Probe, [Parameter(Mandatory)][string]$Name)

    if ((Test-JsonText -Json '{}' -Schema $Schema) -or -not (Test-JsonText -Json $Probe -Schema $Schema)) {
        throw (New-SignalError -Reason 'schema-unusable' -Message "The schema $Name must refuse an empty object and accept a minimal document, and it does not.")
    }
}

# ---- signals ----

function Get-SignalFact {
    # The signal id, customer id and cell id of a signal that passes the signal schema (an object as ConvertFrom-Json gives it, or a hashtable), else $null.
    [CmdletBinding()]
    param([AllowNull()][object]$Signal)

    if ($null -eq $Signal) { return $null }
    try { $json = ConvertTo-Json -InputObject $Signal -Compress -Depth 4 -WarningAction SilentlyContinue }
    catch { return $null } # a value that cannot be written as JSON is not a signal
    if (-not (Test-JsonText -Json $json -Schema $script:SignalSchemaText)) { return $null }
    $document = [System.Text.Json.JsonDocument]::Parse($json)
    try {
        $root = $document.RootElement
        if (-not (Test-InstantText -Value $root.GetProperty('observedUtc').GetString())) { return $null }
        [pscustomobject][ordered]@{
            SignalId   = $root.GetProperty('signalId').GetString()
            CustomerId = $root.GetProperty('customerId').GetString()
            CellId     = $root.GetProperty('cellId').GetString()
        }
    }
    finally { $document.Dispose() }
}

function ConvertFrom-SignalText {
    # The signal that a text holds, as a plain object with the members of the schema in its order, or $null when the text is not a valid signal.
    [CmdletBinding()]
    param([AllowNull()][AllowEmptyString()][string]$Text)

    if (-not (Test-JsonText -Json $Text -Schema $script:SignalSchemaText)) { return $null }
    try { $document = [System.Text.Json.JsonDocument]::Parse($Text) }
    catch { return $null }
    try {
        $root = $document.RootElement
        if (Test-DuplicateName -Element $root) { return $null }
        $observed = $root.GetProperty('observedUtc').GetString()
        if (-not (Test-InstantText -Value $observed)) { return $null }
        $count = [ordered]@{}
        foreach ($property in $root.GetProperty('counts').EnumerateObject()) { $count[$property.Name] = $property.Value.GetInt64() }
        [pscustomobject][ordered]@{
            schema      = $root.GetProperty('schema').GetString()
            signalId    = $root.GetProperty('signalId').GetString()
            kind        = $root.GetProperty('kind').GetString()
            severity    = $root.GetProperty('severity').GetString()
            customerId  = $root.GetProperty('customerId').GetString()
            cellId      = $root.GetProperty('cellId').GetString()
            observedUtc = $observed
            counts      = $count
            evidenceRef = Get-JsonText -Element $root -Name 'evidenceRef'
        }
    }
    catch { return $null } # a count that the schema lets through but that is not an integer text (2.0, 1e2) makes the document not valid
    finally { $document.Dispose() }
}

function Get-SignalKindName {
    <#
    .SYNOPSIS
        The kinds of signal that the committed signal schema lists (freshness, drift, compliance, risk), in the order of the schema.
    #>
    [CmdletBinding()]
    [OutputType([string[]])]
    param()

    [string[]]$script:SignalKind
}

function ConvertTo-DrillRequest {
    <#
    .SYNOPSIS
        One drill request of origin signal, awaiting approval, from the signals of one customer and cell.

    .DESCRIPTION
        -Signal is 1 to 50 signals as ConvertFrom-Json reads them. Every signal must pass the signal schema (signal-invalid), all must name the same customer and cell (mixed-target) and no signal id may
        repeat (duplicate-signal). -RequestedUtc is the time of the request (the strict text, or a DateTime of kind Utc with whole seconds; requested-utc): the function reads no clock. The request needs
        approval and has none (required true, state awaiting-approval, no approver, no decision), and it is checked against the committed request schema before it is returned.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][AllowNull()][AllowEmptyCollection()][object[]]$Signal,
        [Parameter(Mandatory)][AllowNull()][object]$RequestedUtc
    )

    $requested = ConvertTo-TagInstantText -Value $RequestedUtc
    if ($null -eq $requested) { throw (New-SignalError -Reason 'requested-utc' -Message 'The request time must be the text yyyy-MM-ddTHH:mm:ssZ or a DateTime of kind Utc with whole seconds.') }
    $list = @($Signal)
    if ($list.Count -eq 0) { throw (New-SignalError -Reason 'no-signal' -Message 'A request needs at least one signal.') }
    if ($list.Count -gt $script:MaxSignalsPerRequest) { throw (New-SignalError -Reason 'too-many-signals' -Message "A request holds at most $($script:MaxSignalsPerRequest) signals.") }
    $fact = [System.Collections.Generic.List[object]]::new()
    foreach ($item in $list) {
        $read = Get-SignalFact -Signal $item
        if ($null -eq $read) { throw (New-SignalError -Reason 'signal-invalid' -Message 'A signal does not pass the signal schema.') }
        $fact.Add($read)
    }
    $first = $fact[0]
    foreach ($read in $fact) {
        if (-not ([string]::Equals($read.CustomerId, $first.CustomerId, [System.StringComparison]::Ordinal) -and [string]::Equals($read.CellId, $first.CellId, [System.StringComparison]::Ordinal))) {
            throw (New-SignalError -Reason 'mixed-target' -Message 'The signals of one request must all name the same customer and cell.')
        }
    }
    $seen = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
    foreach ($read in $fact) {
        if (-not $seen.Add($read.SignalId)) { throw (New-SignalError -Reason 'duplicate-signal' -Message 'A signal id repeats in the signals of one request.') }
    }
    $signalId = [string[]]@($fact | ForEach-Object { $_.SignalId })
    [System.Array]::Sort($signalId, [System.StringComparer]::Ordinal)
    $identity = ($signalId -join ',') + '|' + $first.CustomerId + '|' + $first.CellId
    $hash = [System.Security.Cryptography.SHA256]::HashData([System.Text.Encoding]::UTF8.GetBytes($identity))
    $request = [pscustomobject][ordered]@{
        schema       = 'forge.drill-request/1'
        requestId    = $script:RequestIdPrefix + [System.Convert]::ToHexString($hash).ToLowerInvariant().Substring(0, $script:RequestIdDigits)
        origin       = 'signal'
        signalIds    = $signalId
        customerId   = $first.CustomerId
        cellId       = $first.CellId
        requestedUtc = $requested
        approval     = [pscustomobject][ordered]@{ required = $true; state = 'awaiting-approval'; approver = $null; decidedUtc = $null }
    }
    if (-not (Test-JsonText -Json (ConvertTo-Json -InputObject $request -Compress -Depth 5) -Schema $script:RequestSchemaText)) {
        throw (New-SignalError -Reason 'request-invalid' -Message 'The request that was built does not pass the request schema.')
    }
    $request
}

# ---- requests ----

function Read-DrillRequest {
    # One element of the request text, judged on its own raw text: the request as a plain object when it is valid, else $null.
    [CmdletBinding()]
    param([Parameter(Mandatory)][System.Text.Json.JsonElement]$Element)

    if ($Element.ValueKind -ne [System.Text.Json.JsonValueKind]::Object) { return $null }
    if (-not (Test-JsonText -Json $Element.GetRawText() -Schema $script:RequestSchemaText)) { return $null }
    if (Test-DuplicateName -Element $Element) { return $null }
    $approval = $Element.GetProperty('approval')
    $requestedUtc = $Element.GetProperty('requestedUtc').GetString()
    $decidedUtc = Get-JsonText -Element $approval -Name 'decidedUtc'
    if (-not (Test-InstantText -Value $requestedUtc)) { return $null }
    if ($null -ne $decidedUtc -and -not (Test-InstantText -Value $decidedUtc)) { return $null }
    [pscustomobject][ordered]@{
        requestId    = $Element.GetProperty('requestId').GetString()
        origin       = $Element.GetProperty('origin').GetString()
        customerId   = $Element.GetProperty('customerId').GetString()
        cellId       = $Element.GetProperty('cellId').GetString()
        requestedUtc = $requestedUtc
        approval     = [pscustomobject][ordered]@{
            required   = $approval.GetProperty('required').GetBoolean()
            state      = $approval.GetProperty('state').GetString()
            approver   = Get-JsonText -Element $approval -Name 'approver'
            decidedUtc = $decidedUtc
        }
    }
}

function New-RequestSkip {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Reason, [string]$ScheduleId, [string]$RunId, [string]$WindowStartUtc)

    [pscustomobject][ordered]@{
        scheduleId     = $(if ([string]::IsNullOrEmpty($ScheduleId)) { $null } else { $ScheduleId })
        reason         = $Reason
        runId          = $(if ([string]::IsNullOrEmpty($RunId)) { $null } else { $RunId })
        windowStartUtc = $(if ([string]::IsNullOrEmpty($WindowStartUtc)) { $null } else { $WindowStartUtc })
    }
}

function Get-DrillRequestsDue {
    <#
    .SYNOPSIS
        The windows of the requests that may start now, and the skips to write, from the request text of the dispatcher.

    .DESCRIPTION
        -Request is the JSON text of FORGE_REQUESTS: one request or a list (blank means none). A text that is not JSON, whose root is neither a list nor an object, that is larger than 1 MiB or whose list
        holds more than 1000 elements is an ArgumentException: the dispatcher stops before it writes an event. Every element is then judged alone. An element that is not valid (the schema, a member named
        twice, a time that does not exist, an id that repeats an earlier request or names a schedule, an approval that the schema refuses) is skipped as invalid-drill-request and names nothing of its own.
        A valid request that awaits approval or was rejected is never a window and never an event. The rest are judged at -NowUtc: one that starts after it is not due, one that started more than two
        start windows ago is dropped (older than one start window it is still listed, and the queue expires it). The target is the one schedule entry with the same customer id and cell id
        (no-schedule-target when there are none or several), and the blackout windows of that entry are judged at the start of the window (blackout). -ExtraStartWindows (0 or 1, default 1) is the number
        of start windows more than the first for which a window is still listed. A window has the members of Get-OpenWindows, then
        requestId, approval and targetScheduleId; its schedule id is the request id, its start the time of the decision (else of the request) and its origin the one of the request.
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseSingularNouns', '', Justification = 'The name is part of the interface of the module, and it lists the requests that are due.')]
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][AllowNull()][AllowEmptyString()][string]$Request,
        [Parameter(Mandatory)][AllowNull()][AllowEmptyCollection()][object[]]$Schedule,
        [Parameter(Mandatory)][datetime]$NowUtc,
        [ValidateRange(1, 1440)][int]$StartWindowMinutes = 120,
        [ValidateRange(0, 1)][int]$ExtraStartWindows = $script:ExtraStartWindows
    )

    $now = ConvertTo-WholeSecond -Value $NowUtc
    $window = [System.Collections.Generic.List[object]]::new()
    $skipped = [System.Collections.Generic.List[object]]::new()
    if (-not [string]::IsNullOrWhiteSpace($Request)) {
        if ([System.Text.Encoding]::UTF8.GetByteCount($Request) -gt $script:MaxRequestBytes) { throw [System.ArgumentException]::new('The request text is larger than 1 MiB.', 'Request') }
        try { $document = [System.Text.Json.JsonDocument]::Parse($Request) }
        catch { throw [System.ArgumentException]::new('The request text is not JSON.', 'Request') }
        try {
            $root = $document.RootElement
            $element = [System.Collections.Generic.List[System.Text.Json.JsonElement]]::new()
            if ($root.ValueKind -eq [System.Text.Json.JsonValueKind]::Array) {
                if ($root.GetArrayLength() -gt $script:MaxRequestElements) { throw [System.ArgumentException]::new('The request list holds more than 1000 elements.', 'Request') }
                foreach ($item in $root.EnumerateArray()) { $element.Add($item) }
            }
            elseif ($root.ValueKind -eq [System.Text.Json.JsonValueKind]::Object) { $element.Add($root) }
            else { throw [System.ArgumentException]::new('The request text must be a request or a list of requests.', 'Request') }

            $entry = @($Schedule | Where-Object { $null -ne $_ })
            $scheduleName = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
            foreach ($candidate in $entry) { [void]$scheduleName.Add([string](Get-EntryMember -Object $candidate -Name 'scheduleId')) }
            $seenRequest = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
            $oldestSeconds = [double]($StartWindowMinutes * 60 * (1 + $ExtraStartWindows))
            foreach ($item in $element) {
                $read = Read-DrillRequest -Element $item
                if ($null -eq $read -or $scheduleName.Contains($read.requestId) -or -not $seenRequest.Add($read.requestId)) {
                    $skipped.Add((New-RequestSkip -Reason 'invalid-drill-request'))
                    continue
                }
                if ($read.approval.state -cin $script:ApprovalWaiting) { continue }
                $startText = if ($null -ne $read.approval.decidedUtc) { $read.approval.decidedUtc } else { $read.requestedUtc }
                $start = ConvertFrom-StrictInstant -Text $startText
                $age = ($now - $start).TotalSeconds
                if ($age -lt 0 -or $age -gt $oldestSeconds) { continue }
                $runId = Get-DrillRunId -ScheduleId $read.requestId -WindowStartUtc $startText
                $target = @($entry | Where-Object {
                        [string]::Equals([string](Get-EntryMember -Object $_ -Name 'customerId'), $read.customerId, [System.StringComparison]::Ordinal) -and
                        [string]::Equals([string](Get-EntryMember -Object $_ -Name 'cellId'), $read.cellId, [System.StringComparison]::Ordinal)
                    })
                $ttl = if ($target.Count -eq 1) { ConvertTo-WholeMinute -Value (Get-EntryMember -Object $target[0] -Name 'ttlMinutes') } else { $null }
                if ($null -eq $ttl) {
                    $skipped.Add((New-RequestSkip -Reason 'no-schedule-target' -ScheduleId $read.requestId -RunId $runId -WindowStartUtc $startText))
                    continue
                }
                $blackoutValue = Get-EntryMember -Object $target[0] -Name 'blackoutWindows'
                $held = $false
                foreach ($blackout in @($blackoutValue | Where-Object { $null -ne $_ })) {
                    try { if (Test-BlackoutWindow -Window $blackout -Instant $start) { $held = $true; break } }
                    catch { $held = $true; break } # a blackout window that cannot be evaluated holds the window, as Get-OpenWindows would refuse the schedule
                }
                if ($held) {
                    $skipped.Add((New-RequestSkip -Reason 'blackout' -ScheduleId $read.requestId -RunId $runId -WindowStartUtc $startText))
                    continue
                }
                $window.Add([pscustomobject][ordered]@{
                        scheduleId       = $read.requestId
                        customerId       = $read.customerId
                        cellId           = $read.cellId
                        windowStartUtc   = $startText
                        runId            = $runId
                        ttlMinutes       = $ttl
                        budgetUsd        = Get-EntryMember -Object $target[0] -Name 'budgetUsd'
                        region           = [string](Get-EntryMember -Object $target[0] -Name 'region')
                        sourceCellRg     = [string](Get-EntryMember -Object $target[0] -Name 'sourceCellRg')
                        origin           = $read.origin
                        requestId        = $read.requestId
                        approval         = $read.approval
                        targetScheduleId = [string](Get-EntryMember -Object $target[0] -Name 'scheduleId')
                    })
            }
        }
        finally { $document.Dispose() }
    }
    [pscustomobject][ordered]@{ Window = $window.ToArray(); Skipped = $skipped.ToArray() }
}

# ---- signal files ----

function Read-SignalFile {
    # The signal of one file, or $null when the file is larger than 64 KiB, is not UTF-8 or is not a valid signal.
    [CmdletBinding()]
    param([Parameter(Mandatory)][System.IO.FileInfo]$File)

    if ($File.Length -gt $script:MaxSignalFileBytes) { return $null }
    try {
        $bytes = [System.IO.File]::ReadAllBytes($File.FullName)
        $skip = if ($bytes.Length -ge 3 -and $bytes[0] -eq 0xEF -and $bytes[1] -eq 0xBB -and $bytes[2] -eq 0xBF) { 3 } else { 0 }
        $text = [System.Text.UTF8Encoding]::new($false, $true).GetString($bytes, $skip, $bytes.Length - $skip)
    }
    catch { return $null } # a file that cannot be read or is not UTF-8 is a document that is not valid
    ConvertFrom-SignalText -Text $text
}

function Get-LatestSignal {
    <#
    .SYNOPSIS
        The latest valid signal of each customer, cell and kind that a file or a folder of .json files holds.

    .DESCRIPTION
        -Path is one file (any name) or a folder (its .json files, not its subfolders, at most 10000). A document that is larger than 64 KiB, is not strict UTF-8 or is not a valid signal is counted as
        Invalid and never named. The latest signal has the greatest observed time, a tie goes to the greater signal id (ordinal), so the file order decides nothing. The signals come back ordered by
        customer id, cell id and kind. A path that is blank or not there is source-missing, a folder of more than 10000 .json files is source-too-large (nothing is read).
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([Parameter(Mandatory)][AllowNull()][AllowEmptyString()][string]$Path)

    if ([string]::IsNullOrWhiteSpace($Path)) { throw (New-SignalError -Reason 'source-missing' -Message 'The signal source is not given.') }
    if (Test-Path -LiteralPath $Path -PathType Leaf) { $file = @(Get-Item -LiteralPath $Path) }
    elseif (Test-Path -LiteralPath $Path -PathType Container) {
        $file = @(Get-ChildItem -LiteralPath $Path -File | Where-Object { $_.Name.EndsWith('.json', [System.StringComparison]::OrdinalIgnoreCase) })
    }
    else { throw (New-SignalError -Reason 'source-missing' -Message 'The signal source is not there.') }
    if ($file.Count -gt $script:MaxSignalFiles) { throw (New-SignalError -Reason 'source-too-large' -Message "The signal folder holds more than $($script:MaxSignalFiles) documents.") }

    $latest = [System.Collections.Generic.Dictionary[string, object]]::new([System.StringComparer]::Ordinal)
    $valid = 0
    foreach ($item in $file) {
        $signal = Read-SignalFile -File $item
        if ($null -eq $signal) { continue }
        $valid++
        # NUL cannot occur in an id, and it sorts before every character that can, so the keys sort by customer, then cell, then kind.
        $key = $signal.customerId + [char]0 + $signal.cellId + [char]0 + $signal.kind
        $current = $null
        if ($latest.TryGetValue($key, [ref]$current)) {
            $order = [string]::CompareOrdinal($signal.observedUtc, $current.observedUtc)
            if ($order -lt 0 -or ($order -eq 0 -and [string]::CompareOrdinal($signal.signalId, $current.signalId) -le 0)) { continue }
        }
        $latest[$key] = $signal
    }
    $sortedKey = [string[]]@($latest.Keys)
    [System.Array]::Sort($sortedKey, [System.StringComparer]::Ordinal)
    [pscustomobject][ordered]@{ Signal = @($sortedKey | ForEach-Object { $latest[$_] }); Total = $file.Count; Valid = $valid; Invalid = ($file.Count - $valid) }
}

# ---- the schemas, proved before anything is judged ----

$script:SignalSchemaText = Read-SchemaText -Name $script:SignalSchemaFile
$script:RequestSchemaText = Read-SchemaText -Name $script:RequestSchemaFile
$script:SignalKind = [string[]]@((ConvertFrom-Json -InputObject $script:SignalSchemaText).properties.kind.enum)
Assert-SchemaUsable -Name $script:SignalSchemaFile -Schema $script:SignalSchemaText -Probe (ConvertTo-Json -Compress -Depth 4 -InputObject ([ordered]@{
            schema = 'forge.signal/1'; signalId = 'probe'; kind = 'risk'; severity = 'info'; customerId = 'probe'; cellId = 'probe'
            observedUtc = '2026-01-01T00:00:00Z'; counts = [ordered]@{ probe = 1 }; evidenceRef = $null
        }))
Assert-SchemaUsable -Name $script:RequestSchemaFile -Schema $script:RequestSchemaText -Probe (ConvertTo-Json -Compress -Depth 4 -InputObject ([ordered]@{
            schema = 'forge.drill-request/1'; requestId = 'probe'; origin = 'manual'; signalIds = @(); customerId = 'probe'; cellId = 'probe'
            requestedUtc = '2026-01-01T00:00:00Z'; approval = [ordered]@{ required = $false; state = 'not-required'; approver = $null; decidedUtc = $null }
        }))

Export-ModuleMember -Function ConvertTo-DrillRequest, Get-DrillRequestsDue, Get-LatestSignal, Get-SignalKindName
