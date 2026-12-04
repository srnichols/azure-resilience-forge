#Requires -Version 7.4

# RestoreWaves.psm1: bulk restore in waves with back-off.
#
#   Invoke-RestoreWaves   runs a list of items, one restore each, in waves; retries an item that the Backup door reported as throttled after a back-off;
#                         keeps every item apart from the others; stops starting items at a deadline; and writes a bounded report.
#
# How a batch runs. The items are cut into waves of -WaveSize, in the order they were given, and a wave starts only when the one before it is over. A wave runs in
# rounds: a round runs the items that still have to be tried in groups of -MaxParallel; the items that were throttled wait one back-off for the whole round and
# are tried again in the next one, until they are done or have used their -MaxAttempts. Microsoft publishes no restore limit, so every default is Forge's own:
# 5 items to a wave, 5 at a time, 5 attempts, and 30, 60, 120, 240 and 480 seconds of back-off (the wait after attempt n is the n-th value; when the schedule is
# shorter than the attempts its last value repeats). Retry-After is not readable (Invoke-ScanAzRest returns the body only), so a wait is the fixed interval.
#
# What counts as a throttle. Only an error whose FullyQualifiedErrorId is exactly AzureBackupThrottled (HTTP 429, or the in-progress codes of the vault)
# is waited out and tried again; its Reason is recorded (throttled when it holds none). The message of an error is never read. Every other error ends its item
# as failed with the reason engine-error, and the others go on. An error whose id is AzureBackupWriteRefused or TwinWriteRefused is a defect of the caller, not
# a failure of one item: it is never swallowed, the batch stops and the error reaches the caller unchanged.
#
# Time. T0 is the start of the batch for every item, so an item of a later wave carries the time it waited in the queue; the report says so. The deadline is the
# earlier of -DeadlineUtc and Context.DeadlineUtc: an item that has not been started when it comes is unavailable(timeout), a wait that would end at or after
# it is not waited, and an item that is running is left alone: nothing here cancels a job, and nothing here calls Azure at all (the items do, through the doors).
#
# How the items run. The default scheduler, InProcess, runs the attempts of a group one after the other on the caller's thread, so that a test sees the mocks and
# the injected clock; an item that blocks until its job ends therefore runs alone. The scheduler Threads runs the attempts of a group in parallel in a pool of
# runspaces: the block is re-created from its text in each, so it must not use a variable or a function of the caller, and imports what it needs itself.
#
# The report restore-waves.json goes to Context.ArtifactsDir: the settings, the counts, one row per item (index, id, batch name, wave, state, reason, attempts,
# the seconds it queued and the seconds until it was done, both from T0) and one row per wait. It holds no body, url, token, error message or result.

Set-StrictMode -Version Latest

Import-Module (Join-Path $PSScriptRoot 'AzureBackupRest.psm1')

$script:Invariant = [System.Text.RegularExpressions.RegexOptions]::CultureInvariant
$script:ThrottledErrorId = 'AzureBackupThrottled'
$script:RefusalErrorId = [System.Collections.Generic.HashSet[string]]::new([string[]]@('AzureBackupWriteRefused', 'TwinWriteRefused'), [System.StringComparer]::Ordinal)
$script:MaxItems = 500
$script:MaxItemIdLength = 512
$script:ReportFile = 'restore-waves.json'
$script:TimeBasis = 'T0 is the start of the batch for every item, so an item of a later wave includes the time that it waited in the queue.'

# The body of one attempt in a worker runspace of the Threads scheduler: it knows nothing of this module.
$script:WorkerScript = @'
param($Text, $Item, $Info)
$ErrorActionPreference = 'Stop'
try {
    $block = [scriptblock]::Create($Text)
    $output = @(& $block $Item $Info)
    [pscustomobject]@{ Ok = $true; Output = $output; Record = $null }
}
catch {
    [pscustomobject]@{ Ok = $false; Output = @(); Record = $_ }
}
'@

# ---- small readers ----

function ConvertTo-WaveUtc {
    <#
    .SYNOPSIS
        An instant as a UTC [datetime]. A date of unspecified kind is refused: it could be read an hour off.
    #>
    [CmdletBinding()]
    [OutputType([datetime])]
    param([AllowNull()][object]$Value, [Parameter(Mandatory)][string]$Name)

    if ($Value -isnot [datetime]) { throw [System.ArgumentException]::new('A time is a date and time.', $Name) }
    if ($Value.Kind -eq [System.DateTimeKind]::Unspecified) { throw [System.ArgumentException]::new('A time of unspecified kind could be read an hour off; give a UTC or a local time.', $Name) }
    $Value.ToUniversalTime()
}

function Get-WaveNow {
    <#
    .SYNOPSIS
        The current UTC time from the clock that was given.
    #>
    [CmdletBinding()]
    [OutputType([datetime])]
    param([Parameter(Mandatory)][scriptblock]$Clock)

    ConvertTo-WaveUtc -Value (& $Clock) -Name 'NowScript'
}

function Get-WaveItemId {
    <#
    .SYNOPSIS
        The id of an item: the item when it is a text, or the Id member of an object or a dictionary; 1 to 512 characters and no control character.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([AllowNull()][object]$Item)

    $id = $null
    if ($Item -is [string]) { $id = $Item }
    elseif ($Item -is [System.Collections.IDictionary]) { if ($Item.Contains('Id')) { $id = $Item['Id'] } }
    elseif ($null -ne $Item) {
        $property = $Item.PSObject.Properties['Id']
        if ($null -ne $property) { $id = $property.Value }
    }
    if ($id -isnot [string] -or [string]::IsNullOrWhiteSpace($id) -or $id.Length -gt $script:MaxItemIdLength -or [regex]::IsMatch($id, '[\x00-\x1F\x7F]', $script:Invariant)) {
        throw [System.ArgumentException]::new('An item is a text, or an object with an Id that is a text of 1 to 512 characters with no control character.', 'Items')
    }
    $id
}

function Test-WaveToken {
    <#
    .SYNOPSIS
        Whether a value is a reason token: lower-case letters, digits and hyphens, from one to 64 characters.
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param([AllowNull()][object]$Value)

    $Value -is [string] -and [regex]::IsMatch($Value, '\A[a-z0-9][a-z0-9-]{0,63}\z', $script:Invariant)
}

function Get-WaveErrorKind {
    <#
    .SYNOPSIS
        What an error of an item means to the batch, from its FullyQualifiedErrorId and never from its message: throttled (with the Reason of the error, or
        throttled), refused (a door refused a write) or error. For an error the batch keeps the name of the type of the exception, cut to a token: the id of
        a thrown exception object is its message, so the id is never kept.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([Parameter(Mandatory)][System.Management.Automation.ErrorRecord]$Record)

    $id = [string]$Record.FullyQualifiedErrorId
    if ([string]::Equals($id, $script:ThrottledErrorId, [System.StringComparison]::Ordinal)) {
        $reason = 'throttled'
        $property = $Record.Exception.PSObject.Properties['Reason']
        if ($null -ne $property -and (Test-WaveToken -Value $property.Value)) { $reason = [string]$property.Value }
        return [pscustomobject]@{ Kind = 'throttled'; Reason = $reason; ErrorType = $script:ThrottledErrorId }
    }
    if ($script:RefusalErrorId.Contains($id)) { return [pscustomobject]@{ Kind = 'refused'; Reason = 'refused'; ErrorType = $id } }
    $token = [regex]::Replace($Record.Exception.GetType().Name, '[^A-Za-z0-9._-]', '-', $script:Invariant)
    if ($token.Length -eq 0) { $token = 'unknown' }
    if ($token.Length -gt 64) { $token = $token.Substring(0, 64) }
    [pscustomobject]@{ Kind = 'error'; Reason = 'engine-error'; ErrorType = $token }
}

function Get-WaveBackoff {
    <#
    .SYNOPSIS
        The seconds to wait after the given attempt (1 for the first): the n-th value of the schedule, and the last value for every attempt past its end.
    #>
    [CmdletBinding()]
    [OutputType([double])]
    param([Parameter(Mandatory)][double[]]$Schedule, [Parameter(Mandatory)][int]$Attempt)

    [double]$Schedule[[Math]::Min($Attempt - 1, $Schedule.Count - 1)]
}

function Get-WaveResult {
    <#
    .SYNOPSIS
        What an item wrote to the pipeline: nothing is $null, one object is that object, several are the array.
    #>
    [CmdletBinding()]
    param([AllowEmptyCollection()][Parameter(Mandatory)][object[]]$Output)

    if ($Output.Count -eq 0) { return $null }
    if ($Output.Count -eq 1) { return , $Output[0] }
    , $Output
}

function Get-WaveOffset {
    <#
    .SYNOPSIS
        The seconds from T0 to an instant, to the millisecond, or $null when there is no instant.
    #>
    [CmdletBinding()]
    param([AllowNull()][object]$At, [Parameter(Mandatory)][datetime]$T0)

    if ($null -eq $At) { return $null }
    [math]::Round([double](([datetime]$At) - $T0).TotalSeconds, 3, [System.MidpointRounding]::AwayFromZero)
}

function Format-WaveUtc {
    <#
    .SYNOPSIS
        An instant as UTC text with seven fractional digits and the letter Z, or $null.
    #>
    [CmdletBinding()]
    param([AllowNull()][object]$At)

    if ($null -eq $At) { return $null }
    ([datetime]$At).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ss.fffffff', [cultureinfo]::InvariantCulture) + 'Z'
}

# ---- the rows of a batch ----

function New-WaveRow {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'It builds an object in memory.')]
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([int]$Index, [object]$Item, [string]$ItemId, [string]$Name, [int]$Wave)

    [pscustomobject]@{
        Index      = $Index
        Item       = $Item
        ItemId     = $ItemId
        Name       = $Name
        Wave       = $Wave
        State      = 'pending'
        Reason     = $null
        Detail     = $null
        Attempts   = 0
        LastReason = $null
        StartedAt  = $null
        FinishedAt = $null
        Result     = $null
    }
}

function Close-WaveRow {
    <#
    .SYNOPSIS
        Ends a row: completed, failed or unavailable, with its reason and a fixed detail, at an instant.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][pscustomobject]$Row,
        [Parameter(Mandatory)][string]$State,
        [string]$Reason,
        [string]$Detail,
        [Parameter(Mandatory)][datetime]$At
    )

    $Row.State = $State
    if ($PSBoundParameters.ContainsKey('Reason')) { $Row.Reason = $Reason }
    if ($PSBoundParameters.ContainsKey('Detail')) { $Row.Detail = $Detail }
    $Row.FinishedAt = $At
}

function Close-WaveTimeout {
    <#
    .SYNOPSIS
        Ends rows that the deadline reached before they could be tried: unavailable(timeout).
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][pscustomobject]$Batch, [Parameter(Mandatory)][object[]]$Row, [Parameter(Mandatory)][string]$Detail)

    $at = Get-WaveNow -Clock $Batch.Clock
    foreach ($one in $Row) {
        if ($one.State -cne 'pending') { continue }
        Close-WaveRow -Row $one -State 'unavailable' -Reason 'timeout' -Detail $Detail -At $at
    }
}

# ---- running the attempts of a group ----

function Invoke-WaveAttemptInProcess {
    <#
    .SYNOPSIS
        Runs the attempts of a group one after the other on this thread, each timed by the clock that was given. It stops after an attempt that a door refused:
        the attempts that follow are never started.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][object[]]$Entry,
        [Parameter(Mandatory)][scriptblock]$InvokeItem,
        [Parameter(Mandatory)][scriptblock]$Clock,
        [Parameter(Mandatory)][datetime]$Deadline
    )

    $ErrorActionPreference = 'Stop'
    foreach ($one in $Entry) {
        if ((Get-WaveNow -Clock $Clock) -ge $Deadline) { break }
        $started = Get-WaveNow -Clock $Clock
        $ok = $true
        $record = $null
        $output = @()
        # 2>&1: a block that is bound to another session state does not see this scope's ErrorActionPreference, so an error that it only writes is read from the stream.
        try {
            $stream = @(& $InvokeItem $one.Item $one.Info 2>&1)
            $written = @($stream | Where-Object { $_ -is [System.Management.Automation.ErrorRecord] })
            if ($written.Count -gt 0) {
                $ok = $false
                $record = $written[0]
            }
            else { $output = $stream }
        }
        catch {
            $ok = $false
            $record = $_
        }
        $finished = Get-WaveNow -Clock $Clock
        [pscustomobject]@{ Index = $one.Index; Ok = $ok; Output = $output; Record = $record; StartedAt = $started; FinishedAt = $finished }
        if (-not $ok -and $script:RefusalErrorId.Contains([string]$record.FullyQualifiedErrorId)) { break }
    }
}

function Invoke-WaveAttemptParallel {
    <#
    .SYNOPSIS
        Runs the attempts of a group at the same time in a pool of runspaces, at most -MaxParallel at once, and waits for all of them. The group is timed as a
        whole: every attempt of it starts when the group started and is done when the group is.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][object[]]$Entry,
        [Parameter(Mandatory)][scriptblock]$InvokeItem,
        [Parameter(Mandatory)][scriptblock]$Clock,
        [Parameter(Mandatory)][int]$MaxParallel
    )

    $started = Get-WaveNow -Clock $Clock
    $text = $InvokeItem.ToString()
    $pool = [System.Management.Automation.Runspaces.RunspaceFactory]::CreateRunspacePool(1, [Math]::Max(1, [Math]::Min($MaxParallel, $Entry.Count)))
    $running = [System.Collections.Generic.List[object]]::new()
    $answer = [System.Collections.Generic.List[object]]::new()
    try {
        $pool.Open()
        foreach ($one in $Entry) {
            $shell = [powershell]::Create()
            $shell.RunspacePool = $pool
            [void]$shell.AddScript($script:WorkerScript).AddArgument($text).AddArgument($one.Item).AddArgument($one.Info)
            $running.Add([pscustomobject]@{ Index = $one.Index; Shell = $shell; Handle = $shell.BeginInvoke() })
        }
        foreach ($job in $running) {
            $result = @($job.Shell.EndInvoke($job.Handle))
            if ($result.Count -ne 1) { throw [System.InvalidOperationException]::new('A worker of the Threads scheduler returned no answer.') }
            $answer.Add([pscustomobject]@{ Index = $job.Index; Result = $result[0] })
        }
    }
    finally {
        foreach ($job in $running) { $job.Shell.Dispose() }
        $pool.Dispose()
    }
    $finished = Get-WaveNow -Clock $Clock
    foreach ($one in $answer) {
        [pscustomobject]@{ Index = $one.Index; Ok = [bool]$one.Result.Ok; Output = @($one.Result.Output); Record = $one.Result.Record; StartedAt = $started; FinishedAt = $finished }
    }
}

function Invoke-WaveRound {
    <#
    .SYNOPSIS
        One round of a wave: tries each pending row once, in groups of -MaxParallel, and records what happened. The rows to try again are left in Batch.Retry.
        A door's refusal ends the round and is thrown again unchanged after the rows have been recorded.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][pscustomobject]$Batch,
        [Parameter(Mandatory)][object[]]$Pending,
        [Parameter(Mandatory)][int]$Attempt
    )

    $Batch.Retry.Clear()
    for ($offset = 0; $offset -lt $Pending.Count; $offset += $Batch.MaxParallel) {
        if ((Get-WaveNow -Clock $Batch.Clock) -ge $Batch.Deadline) {
            Close-WaveTimeout -Batch $Batch -Row @($Pending[$offset..($Pending.Count - 1)]) -Detail 'The deadline came before the item could be tried.'
            return
        }
        $last = [Math]::Min($offset + $Batch.MaxParallel, $Pending.Count) - 1
        $entry = @(foreach ($row in @($Pending[$offset..$last])) {
                [pscustomobject]@{
                    Index = $row.Index
                    Item  = $row.Item
                    Info  = [pscustomobject][ordered]@{ ItemId = $row.ItemId; Index = $row.Index; Name = $row.Name; Wave = $row.Wave; Attempt = $Attempt; T0Utc = $Batch.T0 }
                }
            })
        $outcome = @(if ($Batch.Scheduler -ceq 'Threads') { Invoke-WaveAttemptParallel -Entry $entry -InvokeItem $Batch.InvokeItem -Clock $Batch.Clock -MaxParallel $Batch.MaxParallel }
            else { Invoke-WaveAttemptInProcess -Entry $entry -InvokeItem $Batch.InvokeItem -Clock $Batch.Clock -Deadline $Batch.Deadline })
        $refusal = $null
        foreach ($one in $outcome) {
            $row = $Batch.Rows[$one.Index]
            $row.Attempts = $Attempt
            if ($null -eq $row.StartedAt) { $row.StartedAt = $one.StartedAt }
            if ($one.Ok) {
                $row.Result = Get-WaveResult -Output @($one.Output)
                Close-WaveRow -Row $row -State 'completed' -At $one.FinishedAt
                continue
            }
            $kind = Get-WaveErrorKind -Record $one.Record
            if ($kind.Kind -ceq 'refused') {
                Close-WaveRow -Row $row -State 'failed' -Reason 'refused' -Detail ('A door refused the request: ' + $kind.ErrorType + '.') -At $one.FinishedAt
                if ($null -eq $refusal) { $refusal = $one.Record }
            }
            elseif ($kind.Kind -ceq 'throttled') {
                $row.LastReason = $kind.Reason
                if ($Attempt -lt $Batch.MaxAttempts) { $Batch.Retry.Add($row) }
                else { Close-WaveRow -Row $row -State 'failed' -Reason $kind.Reason -Detail 'The attempts were used up.' -At $one.FinishedAt }
            }
            else { Close-WaveRow -Row $row -State 'failed' -Reason $kind.Reason -Detail ('The item failed with the error ' + $kind.ErrorType + '.') -At $one.FinishedAt }
        }
        if ($null -ne $refusal) { throw $refusal }
        $answered = [System.Collections.Generic.HashSet[int]]::new()
        foreach ($one in $outcome) { [void]$answered.Add([int]$one.Index) }
        $unanswered = @($Pending[$offset..$last] | Where-Object { -not $answered.Contains([int]$_.Index) })
        if ($unanswered.Count -gt 0) { Close-WaveTimeout -Batch $Batch -Row $unanswered -Detail 'The deadline came before the item could be tried.' }
    }
}

function Invoke-OneWave {
    <#
    .SYNOPSIS
        Runs one wave until every row of it is done: round after round, with one back-off between a round and the next for the rows that were throttled.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][pscustomobject]$Batch, [Parameter(Mandatory)][object[]]$Row)

    $pending = @($Row)
    $attempt = 0
    while ($pending.Count -gt 0) {
        $attempt++
        Invoke-WaveRound -Batch $Batch -Pending $pending -Attempt $attempt
        $pending = $Batch.Retry.ToArray()
        if ($pending.Count -eq 0) { return }
        $wait = Get-WaveBackoff -Schedule $Batch.Backoff -Attempt $attempt
        if ((Get-WaveNow -Clock $Batch.Clock).AddSeconds($wait) -ge $Batch.Deadline) {
            Close-WaveTimeout -Batch $Batch -Row $pending -Detail 'The deadline would come before the next attempt.'
            return
        }
        foreach ($row in $pending) {
            $Batch.Waits.Add([pscustomobject][ordered]@{ itemId = $row.ItemId; attempt = $attempt; reason = $row.LastReason; waitSeconds = $wait })
        }
        & $Batch.Sleep $wait
    }
}

# ---- the report ----

function New-WaveReport {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'It builds an object in memory.')]
    [CmdletBinding()]
    [OutputType([System.Collections.Specialized.OrderedDictionary])]
    param([Parameter(Mandatory)][pscustomobject]$Batch, [Parameter(Mandatory)][string]$State, [Parameter(Mandatory)][datetime]$CompletedAt)

    $rows = @($Batch.Rows)
    $item = @(foreach ($row in $rows) {
            [ordered]@{
                index          = $row.Index
                itemId         = $row.ItemId
                name           = $row.Name
                wave           = $row.Wave
                state          = $row.State
                reason         = $row.Reason
                detail         = $row.Detail
                attempts       = $row.Attempts
                queueSeconds   = Get-WaveOffset -At $row.StartedAt -T0 $Batch.T0
                elapsedSeconds = Get-WaveOffset -At $row.FinishedAt -T0 $Batch.T0
            }
        })
    $deadlineText = $null
    if ($Batch.Deadline -lt [datetime]::SpecifyKind([datetime]::MaxValue, [System.DateTimeKind]::Utc)) { $deadlineText = Format-WaveUtc -At $Batch.Deadline }
    [ordered]@{
        version   = 1
        state     = $State
        t0Utc     = Format-WaveUtc -At $Batch.T0
        endedUtc  = Format-WaveUtc -At $CompletedAt
        deadline  = $deadlineText
        timeBasis = $script:TimeBasis
        settings  = [ordered]@{
            waveSize       = $Batch.WaveSize
            maxParallel    = $Batch.MaxParallel
            maxAttempts    = $Batch.MaxAttempts
            backoffSeconds = @($Batch.Backoff)
            scheduler      = $Batch.Scheduler
        }
        counts    = [ordered]@{
            items       = $rows.Count
            completed   = @($rows | Where-Object { $_.State -ceq 'completed' }).Count
            failed      = @($rows | Where-Object { $_.State -ceq 'failed' }).Count
            unavailable = @($rows | Where-Object { $_.State -ceq 'unavailable' }).Count
            waits       = $Batch.Waits.Count
        }
        items     = $item
        waits     = @($Batch.Waits.ToArray())
    }
}

function Write-WaveReport {
    <#
    .SYNOPSIS
        Writes the report as restore-waves.json in the folder that was given (made when it is not there) and returns the path of the file.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][string]$Directory, [Parameter(Mandatory)][System.Collections.IDictionary]$Report)

    $folder = [System.IO.Path]::GetFullPath($Directory)
    [void][System.IO.Directory]::CreateDirectory($folder)
    $path = [System.IO.Path]::Combine($folder, $script:ReportFile)
    [System.IO.File]::WriteAllText($path, (ConvertTo-Json -InputObject $Report -Depth 8), [System.Text.UTF8Encoding]::new($false))
    $path
}

function Get-WaveBatchState {
    <#
    .SYNOPSIS
        complete when every item completed (and for no item), failed when none did, partial otherwise.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Row)

    $done = @($Row | Where-Object { $_.State -ceq 'completed' }).Count
    if ($done -eq $Row.Count) { return 'complete' }
    if ($done -eq 0) { return 'failed' }
    'partial'
}

# ---- the entry point ----

function Invoke-RestoreWaves {
    <#
    .SYNOPSIS
        Runs a batch of restores in waves with back-off, bounded attempts and recorded waits, and writes restore-waves.json.

    .DESCRIPTION
        See the header of the module for the rules. The batch is refused, with nothing run and no file written, when a parameter is out of range, an item
        has no usable id or repeats another's, or two items would get the same resource name. Every item is called as & InvokeItem Item Info, with Info holding
        ItemId, Index, Name (a name from New-RestoreResourceName, unique inside the batch), Wave (from 1), Attempt (from 1) and T0Utc; what it writes to the
        pipeline is its result (nothing is $null, one object is that object, several are the array).

    .PARAMETER Context
        A stage context: RunId (the names are built from it), ArtifactsDir (a full path: the report goes there) and, when it has one, DeadlineUtc.

    .PARAMETER Items
        The items, at most 500: a text, or an object or a dictionary with an Id (the id of the item in the report and in every wait).

    .PARAMETER WaveSize
        Items to a wave, 1 to 100; 5 by default.

    .PARAMETER MaxParallel
        Items tried at the same time, 1 to 50; 5 by default.

    .PARAMETER BackoffSeconds
        The wait after the first attempt, the second and so on, each more than 0 and at most 3600; 30, 60, 120, 240 and 480 by default.

    .PARAMETER MaxAttempts
        Attempts for an item, the first included, 1 to 20; 5 by default.

    .PARAMETER DeadlineUtc
        No item is started, and no wait ends, at or after this instant; it is judged with the deadline of the context, the earlier one counts.

    .PARAMETER InvokeItem
        The script block of one item: param($Item, $Info).

    .PARAMETER Scheduler
        InProcess (the default) or Threads.

    .PARAMETER NamePrefix
        The prefix of the batch names, as New-RestoreResourceName takes it; rst by default.

    .PARAMETER SleepScript
        A script block that waits the number of seconds it is given (a double); Start-Sleep by default.

    .PARAMETER NowScript
        A script block that returns the current UTC time; the clock by default.

    .OUTPUTS
        State (complete, partial or failed), T0Utc, DeadlineUtc, Items (Index, ItemId, Item, Name, Wave, State, Reason, Detail, Attempts, StartedAtUtc,
        FinishedAtUtc, QueueSeconds, ElapsedSeconds, Result), Waits (itemId, attempt, reason, waitSeconds), Counts and ReportPath.
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseSingularNouns', '', Justification = 'The name is fixed by the contract.')]
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][pscustomobject]$Context,
        [Parameter(Mandatory)][AllowNull()][AllowEmptyCollection()][object[]]$Items,
        [int]$WaveSize = 5,
        [int]$MaxParallel = 5,
        [double[]]$BackoffSeconds = @(30, 60, 120, 240, 480),
        [int]$MaxAttempts = 5,
        [Nullable[datetime]]$DeadlineUtc = $null,
        [Parameter(Mandatory)][scriptblock]$InvokeItem,
        [ValidateSet('InProcess', 'Threads', IgnoreCase = $false)][string]$Scheduler = 'InProcess',
        [string]$NamePrefix = 'rst',
        [scriptblock]$SleepScript,
        [scriptblock]$NowScript
    )

    if ($WaveSize -lt 1 -or $WaveSize -gt 100) { throw [System.ArgumentOutOfRangeException]::new('WaveSize', 'A wave holds 1 to 100 items.') }
    if ($MaxParallel -lt 1 -or $MaxParallel -gt 50) { throw [System.ArgumentOutOfRangeException]::new('MaxParallel', 'The items tried at once are 1 to 50.') }
    if ($MaxAttempts -lt 1 -or $MaxAttempts -gt 20) { throw [System.ArgumentOutOfRangeException]::new('MaxAttempts', 'An item gets 1 to 20 attempts.') }
    if ($BackoffSeconds.Count -lt 1 -or $BackoffSeconds.Count -gt 50) { throw [System.ArgumentException]::new('The back-off schedule holds 1 to 50 values.', 'BackoffSeconds') }
    foreach ($seconds in $BackoffSeconds) {
        if ([double]::IsNaN($seconds) -or [double]::IsInfinity($seconds) -or $seconds -le 0 -or $seconds -gt 3600) { throw [System.ArgumentOutOfRangeException]::new('BackoffSeconds', 'Each wait is more than 0 and at most 3600 seconds.') }
    }
    if ($null -eq $Items) { throw [System.ArgumentException]::new('The items are a list, and it is not null.', 'Items') }
    if ($Items.Count -gt $script:MaxItems) { throw [System.ArgumentException]::new('A batch holds at most 500 items.', 'Items') }
    $artifactsDir = $null
    $contextProperty = $Context.PSObject.Properties['ArtifactsDir']
    if ($null -ne $contextProperty) { $artifactsDir = $contextProperty.Value }
    if ($artifactsDir -isnot [string] -or -not [System.IO.Path]::IsPathRooted($artifactsDir)) { throw [System.ArgumentException]::new('The context holds no ArtifactsDir that is a full path.', 'Context') }
    $runId = $null
    $contextProperty = $Context.PSObject.Properties['RunId']
    if ($null -ne $contextProperty) { $runId = $contextProperty.Value }
    if ($runId -isnot [string]) { throw [System.ArgumentException]::new('The context holds no run id.', 'Context') }

    $readClock = $NowScript
    if ($null -eq $readClock) { $readClock = { [datetime]::UtcNow } }
    $waitFor = $SleepScript
    if ($null -eq $waitFor) { $waitFor = { param([double]$Seconds) Start-Sleep -Milliseconds ([int][math]::Ceiling($Seconds * 1000.0)) } }
    $deadline = [datetime]::SpecifyKind([datetime]::MaxValue, [System.DateTimeKind]::Utc)
    if ($PSBoundParameters.ContainsKey('DeadlineUtc') -and $null -ne $DeadlineUtc) { $deadline = ConvertTo-WaveUtc -Value $DeadlineUtc -Name 'DeadlineUtc' }
    $contextProperty = $Context.PSObject.Properties['DeadlineUtc']
    if ($null -ne $contextProperty -and $null -ne $contextProperty.Value) {
        $fromContext = ConvertTo-WaveUtc -Value $contextProperty.Value -Name 'Context'
        if ($fromContext -lt $deadline) { $deadline = $fromContext }
    }

    $row = [System.Collections.Generic.List[object]]::new()
    $seenId = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    $seenName = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    for ($index = 0; $index -lt $Items.Count; $index++) {
        $id = Get-WaveItemId -Item $Items[$index]
        if (-not $seenId.Add($id)) { throw [System.ArgumentException]::new('Two items have the same id.', 'Items') }
        $name = New-RestoreResourceName -RunId $runId -Index $index -Prefix $NamePrefix
        if (-not $seenName.Add($name)) { throw [System.ArgumentException]::new('Two items would get the same resource name.', 'Items') }
        $row.Add((New-WaveRow -Index $index -Item $Items[$index] -ItemId $id -Name $name -Wave ([int][math]::Floor($index / $WaveSize) + 1)))
    }

    $t0 = Get-WaveNow -Clock $readClock
    $batch = [pscustomobject]@{
        Rows        = $row.ToArray()
        Retry       = [System.Collections.Generic.List[object]]::new()
        Waits       = [System.Collections.Generic.List[object]]::new()
        Clock       = $readClock
        Sleep       = $waitFor
        T0          = $t0
        Deadline    = $deadline
        WaveSize    = $WaveSize
        MaxParallel = $MaxParallel
        MaxAttempts = $MaxAttempts
        Backoff     = $BackoffSeconds
        InvokeItem  = $InvokeItem
        Scheduler   = $Scheduler
    }
    $finished = $false
    $reportPath = $null
    try {
        for ($first = 0; $first -lt $batch.Rows.Count; $first += $WaveSize) {
            $last = [Math]::Min($first + $WaveSize, $batch.Rows.Count) - 1
            if ((Get-WaveNow -Clock $readClock) -ge $deadline) {
                Close-WaveTimeout -Batch $batch -Row @($batch.Rows[$first..($batch.Rows.Count - 1)]) -Detail 'The deadline came before the wave could be started.'
                break
            }
            Invoke-OneWave -Batch $batch -Row @($batch.Rows[$first..$last])
        }
        $finished = $true
    }
    finally {
        if (-not $finished) { Close-WaveTimeoutAborted -Batch $batch }
        $endedAt = Get-WaveNow -Clock $readClock
        $state = $(if ($finished) { Get-WaveBatchState -Row @($batch.Rows) } else { 'aborted' })
        $reportPath = Write-WaveReport -Directory $artifactsDir -Report (New-WaveReport -Batch $batch -State $state -CompletedAt $endedAt)
    }

    $resultRow = @(foreach ($one in $batch.Rows) {
            [pscustomobject][ordered]@{
                Index          = $one.Index
                ItemId         = $one.ItemId
                Item           = $one.Item
                Name           = $one.Name
                Wave           = $one.Wave
                State          = $one.State
                Reason         = $one.Reason
                Detail         = $one.Detail
                Attempts       = $one.Attempts
                StartedAtUtc   = $one.StartedAt
                FinishedAtUtc  = $one.FinishedAt
                QueueSeconds   = Get-WaveOffset -At $one.StartedAt -T0 $t0
                ElapsedSeconds = Get-WaveOffset -At $one.FinishedAt -T0 $t0
                Result         = $one.Result
            }
        })
    [pscustomobject][ordered]@{
        State       = $state
        T0Utc       = $t0
        DeadlineUtc = $(if ($deadline -lt [datetime]::SpecifyKind([datetime]::MaxValue, [System.DateTimeKind]::Utc)) { $deadline } else { $null })
        Items       = $resultRow
        Waits       = @($batch.Waits.ToArray())
        Counts      = [pscustomobject][ordered]@{
            Items       = $resultRow.Count
            Completed   = @($resultRow | Where-Object { $_.State -ceq 'completed' }).Count
            Failed      = @($resultRow | Where-Object { $_.State -ceq 'failed' }).Count
            Unavailable = @($resultRow | Where-Object { $_.State -ceq 'unavailable' }).Count
            Waits       = $batch.Waits.Count
        }
        ReportPath  = $reportPath
    }
}

function Close-WaveTimeoutAborted {
    <#
    .SYNOPSIS
        When a batch stops on an error that is not an item's, ends the rows that were never tried as unavailable(aborted), so that the report holds no pending row.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][pscustomobject]$Batch)

    $at = Get-WaveNow -Clock $Batch.Clock
    foreach ($one in $Batch.Rows) {
        if ($one.State -cne 'pending') { continue }
        Close-WaveRow -Row $one -State 'unavailable' -Reason 'aborted' -Detail 'The batch stopped before the item was tried.' -At $at
    }
}

Export-ModuleMember -Function Invoke-RestoreWaves
