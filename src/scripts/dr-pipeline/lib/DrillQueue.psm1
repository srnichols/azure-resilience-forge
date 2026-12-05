#Requires -Version 7.4

<#
.SYNOPSIS
    The drill queue of the drill lifecycle: which of the waiting drill windows may start now, how many drills are running, and how much compute quota is left.

.DESCRIPTION
    Get-DrillAdmission is pure: it takes the waiting windows, the count of the drills that are running, the limits and the time, and says for each window whether it is admitted, held (and why)
    or expired. It reads no clock, no Azure and no file, and it writes nothing, so the queue keeps no state: every tick of the dispatcher (Invoke-DrillScheduler.ps1) rebuilds the waiting set
    from the schedules and the requests, reads the running drills with Get-ActiveDrills and asks again.

    The rules: the waiting windows are ordered by the start of the window (for an approved request the time of the decision), then by customer id, schedule id and run id,
    each compared ordinally. A window older than the start window (120 minutes by default: exactly 120 is admitted, one second more expires, as in Invoke-DrillTrigger) is expired, takes no slot and is
    not counted. A request that needs approval and has not got it is never admitted: it is held with the state word as its reason (awaiting-approval or rejected), takes no slot, never expires and
    is not part of the line. The rest are served in rounds: the customers in the order of their oldest waiting window, each offered its oldest remaining window. A window is held with the reason
    customer-limit when the customer has reached its limit (the drills that run for it plus the windows admitted in this call), else with global-limit when all customers together have reached
    theirs, else with quota when the quota rule says that the region of the window has too few vCPUs left, else it is admitted. The customer limit is tested first. The position of a held window
    is its place, from 1, among the held windows in the order above (admitted, expired and unapproved windows have position 0). The wait is the whole minutes from the start of the window to now,
    floored, never below 0.

    Get-ActiveDrills reads what is running: the marker groups of the runs in state running that are not stale (Resource Graph), united by run id with the starts of the tick, against the
    running executions of the runner job; the global count is the larger of the two. Get-ComputeUsage and Get-DrillQuotaHeadroom read and read out the regional vCPU quota that
    Get-DrillAdmission needs when the job is given -RequiredVcpus. Every Azure call takes the -Context of New-DrillCallContext and an api-version of Get-DrillApiVersion, and is a read.

    The module imports DrillLifecycle.Common, DrillSchedule (Get-DrillJobIdPart), ScanEngine.Common and ScanQuery plainly (no -Force).

    Typed errors: an argument that cannot be used is an ArgumentException that names the member and never repeats its value; a read that cannot be completed is a DrillQueueError with a Reason
    (active-unreadable, usage-unreadable).
#>

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

Import-Module (Join-Path $PSScriptRoot 'DrillLifecycle.Common.psm1')
Import-Module (Join-Path $PSScriptRoot 'DrillSchedule.psm1')
Import-Module (Join-Path $PSScriptRoot 'ScanEngine.Common.psm1')
Import-Module (Join-Path $PSScriptRoot 'ScanQuery.psm1')

if (-not ('DrillQueueError' -as [type])) {
    Add-Type -TypeDefinition @'
public class DrillQueueError : System.Exception {
    public string Reason { get; private set; }
    public DrillQueueError(string reason, string message) : base(message) { Reason = reason; }
}
'@
}

# ---- constants ----
$script:Invariant = [System.Globalization.CultureInfo]::InvariantCulture
$script:InstantFormat = 'yyyy-MM-dd\THH:mm:ss\Z'
$script:IdPattern = '^[A-Za-z0-9][A-Za-z0-9._-]{0,79}\z'
$script:RunIdPattern = '^dr-[0-9]{8}-[0-9a-f]{8}\z'
$script:RegionPattern = '^[a-z][a-z0-9]{1,29}\z'
$script:GuidPattern = '^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}\z'
$script:DefaultPerCustomerLimit = 1
$script:DefaultGlobalLimit = 2
$script:DefaultStartWindowMinutes = 120
$script:LimitName = [string[]]@('perCustomerMaxConcurrentDrills', 'globalMaxConcurrentDrills', 'startWindowMinutes')
$script:ApprovalState = [string[]]@('not-required', 'awaiting-approval', 'approved', 'rejected')
$script:LimitMaximum = [int]::MaxValue
# The coordination tags of a marker group that this module reads. They are the names that DrillSchedule.psm1 writes (a test reads that file and compares).
$script:RunStateKey = 'forge-run-state'
$script:ClaimedUtcKey = 'forge-claimed-utc'
$script:CustomerIdKey = 'forge-customer-id'
$script:RunningWord = 'running'
# The statuses of a job execution that count as running (Learn lists seven and does not say which are terminal).
$script:ExecutionActiveStatus = [string[]]@('Running', 'Processing')
$script:TotalCoresName = 'cores'
$script:UsageUnit = 'Count'
# The one Resource Graph read of the marker groups: constant text, no value of a caller in it. The groups that the drills create are named after their run id.
$script:SampleRunId = 'dr-00000000-00000000'
$script:SampleGroup = Get-DrillTwinGroupName -RunId $script:SampleRunId
$script:MarkerGroupPrefix = $script:SampleGroup.Substring(0, $script:SampleGroup.Length - $script:SampleRunId.Length) + 'dr-'
$script:MarkerQuery = "resourcecontainers | where type =~ 'microsoft.resources/subscriptions/resourcegroups' | where name startswith '$($script:MarkerGroupPrefix)' | project name, tags"
# The members that an admission.held event carries beyond the ones that lifecycle-event.schema.json names for the type (reason, runId and requestId), in the order that the event writer
# gives them (ordinal). One list: a test keeps it equal to what the event carries.
$script:HeldEventMember = [string[]]@('customerId', 'position', 'scheduleId', 'waitMinutes', 'windowStartUtc')

function Get-DrillQueueEventMember {
    <#
    .SYNOPSIS
        The names of the members that an admission.held event carries beyond reason, runId and requestId: one list.

    .DESCRIPTION
        position is left out of the event of a window that the queue admitted and an admission check then held (it left the line).
    #>
    [CmdletBinding()]
    [OutputType([string[]])]
    param()

    [string[]]$script:HeldEventMember
}

function New-AdmissionHeldField {
    <#
    .SYNOPSIS
        The fields of an admission.held event for a window that the queue holds (with its place in the line) or that a check held after the queue had admitted it (without one).

    .DESCRIPTION
        The members are runId, scheduleId, windowStartUtc, reason, customerId and waitMinutes, then position when -Position is given and requestId when the window is the window of a request.
        What it carries beyond the members that lifecycle-event.schema.json names for the event (reason, runId and requestId) is the list of Get-DrillQueueEventMember: a test keeps the two equal.
        -Window needs a run id, a schedule id, a customer id and a window start (an ArgumentException that names the member and never repeats its value).
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
    [CmdletBinding()]
    [OutputType([System.Collections.Specialized.OrderedDictionary])]
    param(
        [Parameter(Mandatory)][AllowNull()][object]$Window,
        [Parameter(Mandatory)][ValidatePattern('^[a-z][a-z0-9-]{0,63}\z')][string]$Reason,
        [Parameter(Mandatory)][ValidateRange(0, 2147483647)][int]$WaitMinutes,
        [ValidateRange(1, 2147483647)][int]$Position
    )

    $invalid = { param([string]$Member) throw [System.ArgumentException]::new("The window has no valid member $Member.", 'Window') }
    $runId = Get-QueueMember -Object $Window -Name 'runId'
    if ($runId -isnot [string] -or $runId -cnotmatch $script:RunIdPattern) { & $invalid 'runId' }
    $scheduleId = Get-QueueMember -Object $Window -Name 'scheduleId'
    if ($scheduleId -isnot [string] -or $scheduleId -cnotmatch $script:IdPattern) { & $invalid 'scheduleId' }
    $customerId = Get-QueueMember -Object $Window -Name 'customerId'
    if ($customerId -isnot [string] -or $customerId -cnotmatch $script:IdPattern) { & $invalid 'customerId' }
    $startText = ConvertTo-TagInstantText -Value (Get-QueueMember -Object $Window -Name 'windowStartUtc')
    if ($null -eq $startText) { & $invalid 'windowStartUtc' }
    $field = [ordered]@{ runId = $runId; scheduleId = $scheduleId; windowStartUtc = $startText; reason = $Reason; customerId = $customerId; waitMinutes = $WaitMinutes }
    if ($PSBoundParameters.ContainsKey('Position')) { $field['position'] = $Position }
    $requestId = Get-QueueMember -Object $Window -Name 'requestId'
    if ($requestId -is [string] -and $requestId -cmatch $script:IdPattern) { $field['requestId'] = $requestId }
    $field
}

# ---- reading what the callers give: ordinal member names, no strict-mode throw ----

function Get-QueueMember {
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

function ConvertTo-WholeCount {
    # A whole number from an integer type, or $null: a boolean, a text, a number with a fraction and a decimal are not counts here.
    [CmdletBinding()]
    param([AllowNull()][object]$Value)

    if ($null -eq $Value -or $Value -is [bool] -or $Value -is [string] -or $Value -is [char]) { return $null }
    if ($Value -is [int] -or $Value -is [long] -or $Value -is [int16] -or $Value -is [byte] -or $Value -is [sbyte] -or $Value -is [uint16] -or $Value -is [uint32]) { return [long]$Value }
    if ($Value -is [uint64] -and $Value -le [long]::MaxValue) { return [long]$Value }
    $null
}

function ConvertTo-QueueInstant {
    # An instant as a DateTime of kind Utc, or $null when the value is not one that ConvertTo-TagInstantText reads (the strict text, or a DateTime of kind Utc with whole seconds).
    [CmdletBinding()]
    param([AllowNull()][object]$Value)

    $text = ConvertTo-TagInstantText -Value $Value
    if ($null -eq $text) { return $null }
    [datetime]::ParseExact($text, $script:InstantFormat, $script:Invariant, ([System.Globalization.DateTimeStyles]::AssumeUniversal -bor [System.Globalization.DateTimeStyles]::AdjustToUniversal))
}

function Get-LimitValue {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][System.Collections.IDictionary]$Limits,
        [Parameter(Mandatory)][string]$Name,
        [Parameter(Mandatory)][int]$Default,
        [Parameter(Mandatory)][int]$Minimum,
        [Parameter(Mandatory)][int]$Maximum
    )

    if (-not (Get-QueueMember -Object $Limits -Name $Name -HasMember)) { return $Default }
    $count = ConvertTo-WholeCount -Value (Get-QueueMember -Object $Limits -Name $Name)
    if ($null -eq $count -or $count -lt $Minimum -or $count -gt $Maximum) {
        throw [System.ArgumentException]::new("The limit $Name must be a whole number from $Minimum to $Maximum.", 'Limits')
    }
    [int]$count
}

function Get-AdmissionLimit {
    [CmdletBinding()]
    param([Parameter(Mandatory)][System.Collections.IDictionary]$Limits)

    foreach ($key in @($Limits.Keys)) {
        if ($key -isnot [string] -or $key -cnotin $script:LimitName) {
            throw [System.ArgumentException]::new('The limits hold a member that is not one of perCustomerMaxConcurrentDrills, globalMaxConcurrentDrills and startWindowMinutes.', 'Limits')
        }
    }
    [pscustomobject]@{
        PerCustomer = Get-LimitValue -Limits $Limits -Name 'perCustomerMaxConcurrentDrills' -Default $script:DefaultPerCustomerLimit -Minimum 1 -Maximum $script:LimitMaximum
        Global      = Get-LimitValue -Limits $Limits -Name 'globalMaxConcurrentDrills' -Default $script:DefaultGlobalLimit -Minimum 1 -Maximum $script:LimitMaximum
        StartWindow = Get-LimitValue -Limits $Limits -Name 'startWindowMinutes' -Default $script:DefaultStartWindowMinutes -Minimum 1 -Maximum 1440
    }
}

function Get-ActiveCount {
    # The running drills as the admission rule reads them: { Global, Customer }, the customer counts in an ordinal dictionary. Anything else than whole counts of at least 0 is refused.
    [CmdletBinding()]
    param([Parameter(Mandatory)][object]$Active)

    $globalCount = ConvertTo-WholeCount -Value (Get-QueueMember -Object $Active -Name 'Global')
    if ($null -eq $globalCount -or $globalCount -lt 0) { throw [System.ArgumentException]::new('The active counts need a member Global that is a whole number of at least 0.', 'Active') }
    $customer = [System.Collections.Generic.Dictionary[string, long]]::new([System.StringComparer]::Ordinal)
    $map = Get-QueueMember -Object $Active -Name 'Customer'
    if ($null -ne $map) {
        if ($map -isnot [System.Collections.IDictionary]) { throw [System.ArgumentException]::new('The member Customer of the active counts must be a dictionary of customer ids and counts.', 'Active') }
        foreach ($key in @($map.Keys)) {
            $count = ConvertTo-WholeCount -Value $map[$key]
            if ($key -isnot [string] -or $null -eq $count -or $count -lt 0) { throw [System.ArgumentException]::new('The member Customer of the active counts holds a count that is not a whole number of at least 0.', 'Active') }
            $customer[$key] = $count
        }
    }
    [pscustomobject]@{ Global = $globalCount; Customer = $customer }
}

function ConvertTo-HeadroomTable {
    # The vCPUs that are left in each region as a dictionary of region and a whole number of at least 0 or $null (unknown); the caller's table is copied, never changed.
    [CmdletBinding()]
    param([AllowNull()][System.Collections.IDictionary]$QuotaHeadroom)

    $table = [System.Collections.Generic.Dictionary[string, object]]::new([System.StringComparer]::Ordinal)
    if ($null -eq $QuotaHeadroom) { return , $table }
    foreach ($key in @($QuotaHeadroom.Keys)) {
        if ($key -isnot [string]) { throw [System.ArgumentException]::new('The names of the quota headroom must be regions.', 'QuotaHeadroom') }
        $value = $QuotaHeadroom[$key]
        if ($null -eq $value) { $table[$key] = $null; continue }
        $count = ConvertTo-WholeCount -Value $value
        if ($null -eq $count -or $count -lt 0) { throw [System.ArgumentException]::new('The quota headroom holds a value that is neither null nor a whole number of at least 0.', 'QuotaHeadroom') }
        $table[$key] = $count
    }
    , $table
}

function ConvertTo-AdmissionItem {
    # One waiting window as the rule reads it: its run id, schedule id, customer id and region, the instant that its wait starts from (the window start, or the decision time of an
    # approved request) and whether an approval holds it. A member that is missing or malformed is an ArgumentException that names the member.
    [CmdletBinding()]
    param([Parameter(Mandatory)][AllowNull()][object]$Window)

    $invalid = { param([string]$Member) throw [System.ArgumentException]::new("The waiting window has no valid member $Member.", 'Waiting') }
    $runId = Get-QueueMember -Object $Window -Name 'runId'
    if ($runId -isnot [string] -or $runId -cnotmatch $script:RunIdPattern) { & $invalid 'runId' }
    $scheduleId = Get-QueueMember -Object $Window -Name 'scheduleId'
    if ($scheduleId -isnot [string] -or $scheduleId -cnotmatch $script:IdPattern) { & $invalid 'scheduleId' }
    $customerId = Get-QueueMember -Object $Window -Name 'customerId'
    if ($customerId -isnot [string] -or $customerId -cnotmatch $script:IdPattern) { & $invalid 'customerId' }
    $startText = ConvertTo-TagInstantText -Value (Get-QueueMember -Object $Window -Name 'windowStartUtc')
    if ($null -eq $startText) { & $invalid 'windowStartUtc' }
    $effective = ConvertTo-QueueInstant -Value $startText
    $region = Get-QueueMember -Object $Window -Name 'region'
    $regionText = $null
    if ($region -is [string] -and $region -cmatch $script:RegionPattern) { $regionText = $region }

    $hold = $null
    $approval = Get-QueueMember -Object $Window -Name 'approval'
    if ($null -ne $approval) {
        if ($approval -isnot [System.Collections.IDictionary] -and $approval -isnot [System.Management.Automation.PSCustomObject]) { & $invalid 'approval' }
        $required = Get-QueueMember -Object $approval -Name 'required'
        $state = Get-QueueMember -Object $approval -Name 'state'
        $decidedMember = Get-QueueMember -Object $approval -Name 'decidedUtc'
        if ($required -isnot [bool] -or $state -isnot [string] -or $state -cnotin $script:ApprovalState) { & $invalid 'approval' }
        $decided = $null
        if ($null -ne $decidedMember) {
            $decided = ConvertTo-QueueInstant -Value $decidedMember
            if ($null -eq $decided) { & $invalid 'approval' }
        }
        $approved = [string]::Equals($state, 'approved', [System.StringComparison]::Ordinal)
        if ([string]::Equals($state, 'rejected', [System.StringComparison]::Ordinal)) { $hold = 'rejected' }
        elseif ($required -and -not $approved) { $hold = 'awaiting-approval' }
        elseif ($approved -and $null -ne $decided) { $effective = $decided }
    }
    [pscustomobject]@{ RunId = $runId; ScheduleId = $scheduleId; CustomerId = $customerId; WindowText = $startText; Region = $regionText; Effective = $effective; Hold = $hold }
}

function Get-DrillAdmission {
    <#
    .SYNOPSIS
        For each waiting drill window: admit, hold (with the reason) or expire. Pure: no clock, no Azure, no file.

    .DESCRIPTION
        -Waiting is the list of windows (the objects of Get-OpenWindows and Get-DrillRequestsDue: scheduleId, customerId, windowStartUtc, runId and region; a request window has an
        approval member { required, state, decidedUtc }). -Active holds the running drills: { Global, Customer } as Get-ActiveDrills returns them, or a hashtable of the same shape.
        -Limits is a dictionary with perCustomerMaxConcurrentDrills (default 1), globalMaxConcurrentDrills (default 2) and startWindowMinutes (1 to 1440, default 120); a member that is
        missing takes its default and a member that is not one of the three, or is not a whole number in its range, is an ArgumentException. -NowUtc is a DateTime of kind Utc, floored to the
        whole second; the function never reads a clock. -RequiredVcpus (0 to 100000, default 0) switches the quota rule on when it is above 0, and -QuotaHeadroom is a dictionary of region and
        the vCPUs that are left there (a whole number of at least 0, or $null for unknown): a window is held for the quota when the headroom of its own region is unknown or smaller than the
        requirement, and each window that is admitted takes the requirement off that region's headroom in this call (the table of the caller is not changed).

        The result is one decision for each waiting window, in the order of the line (the start of the window, then customer id, schedule id and run id, ordinal), each
        { runId, scheduleId, customerId, windowStartUtc, decision, reason, waitMinutes, position } with the decision admit (reason $null), hold (customer-limit, global-limit, quota,
        awaiting-approval or rejected) or expire (reason expire). The rules are in the module help. A run id that is listed twice is an ArgumentException: it would take two slots for one run.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject[]])]
    param(
        [Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Waiting,
        [Parameter(Mandatory)][object]$Active,
        [Parameter(Mandatory)][System.Collections.IDictionary]$Limits,
        [Parameter(Mandatory)][datetime]$NowUtc,
        [ValidateRange(0, 100000)][int]$RequiredVcpus = 0,
        [AllowNull()][System.Collections.IDictionary]$QuotaHeadroom
    )

    if ($NowUtc.Kind -ne [System.DateTimeKind]::Utc) { throw [System.ArgumentException]::new('NowUtc must be a DateTime of kind Utc.', 'NowUtc') }
    $now = [datetime]::new($NowUtc.Ticks - ($NowUtc.Ticks % [System.TimeSpan]::TicksPerSecond), [System.DateTimeKind]::Utc)
    $limit = Get-AdmissionLimit -Limits $Limits
    $running = Get-ActiveCount -Active $Active
    $headroom = ConvertTo-HeadroomTable -QuotaHeadroom $QuotaHeadroom
    $quotaOn = $RequiredVcpus -gt 0

    $line = [System.Collections.Generic.List[object]]::new()
    $seen = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
    foreach ($window in @($Waiting)) {
        $entry = ConvertTo-AdmissionItem -Window $window
        if (-not $seen.Add([string]$entry.RunId)) { throw [System.ArgumentException]::new('The waiting windows hold one runId twice.', 'Waiting') }
        $line.Add($entry)
    }
    $line.Sort([System.Comparison[object]] {
            param($left, $right)
            $byStart = $left.Effective.Ticks.CompareTo($right.Effective.Ticks)
            if ($byStart -ne 0) { return $byStart }
            $byCustomer = [string]::CompareOrdinal([string]$left.CustomerId, [string]$right.CustomerId)
            if ($byCustomer -ne 0) { return $byCustomer }
            $bySchedule = [string]::CompareOrdinal([string]$left.ScheduleId, [string]$right.ScheduleId)
            if ($bySchedule -ne 0) { return $bySchedule }
            [string]::CompareOrdinal([string]$left.RunId, [string]$right.RunId)
        })

    $verdict = [System.Collections.Generic.Dictionary[string, object]]::new([System.StringComparer]::Ordinal)
    $wait = [System.Collections.Generic.Dictionary[string, int]]::new([System.StringComparer]::Ordinal)
    $queue = [System.Collections.Generic.Dictionary[string, System.Collections.Generic.Queue[object]]]::new([System.StringComparer]::Ordinal)
    $customerOrder = [System.Collections.Generic.List[string]]::new()
    $pending = 0
    $startWindowSeconds = [long]$limit.StartWindow * 60
    foreach ($entry in $line) {
        $seconds = [long](($now.Ticks - $entry.Effective.Ticks) / [System.TimeSpan]::TicksPerSecond)
        $wait[[string]$entry.RunId] = $(if ($seconds -le 0) { 0 } else { [int][System.Math]::Floor($seconds / 60.0) })
        if ($null -ne $entry.Hold) { $verdict[[string]$entry.RunId] = [pscustomobject]@{ Decision = 'hold'; Reason = [string]$entry.Hold; InLine = $false }; continue }
        if ($seconds -gt $startWindowSeconds) { $verdict[[string]$entry.RunId] = [pscustomobject]@{ Decision = 'expire'; Reason = 'expire'; InLine = $false }; continue }
        if (-not $queue.ContainsKey([string]$entry.CustomerId)) {
            $queue[[string]$entry.CustomerId] = [System.Collections.Generic.Queue[object]]::new()
            $customerOrder.Add([string]$entry.CustomerId)
        }
        $queue[[string]$entry.CustomerId].Enqueue($entry)
        $pending++
    }

    $admittedFor = [System.Collections.Generic.Dictionary[string, long]]::new([System.StringComparer]::Ordinal)
    $admittedTotal = 0L
    while ($pending -gt 0) {
        foreach ($customer in $customerOrder) {
            if ($queue[$customer].Count -eq 0) { continue }
            $entry = $queue[$customer].Dequeue()
            $pending--
            $activeForCustomer = 0L
            if ($running.Customer.ContainsKey($customer)) { $activeForCustomer = $running.Customer[$customer] }
            $admittedNow = 0L
            if ($admittedFor.ContainsKey($customer)) { $admittedNow = $admittedFor[$customer] }
            $reason = $null
            if (($activeForCustomer + $admittedNow) -ge $limit.PerCustomer) { $reason = 'customer-limit' }
            elseif (($running.Global + $admittedTotal) -ge $limit.Global) { $reason = 'global-limit' }
            elseif ($quotaOn) {
                $regionLeft = $null
                if ($null -ne $entry.Region -and $headroom.ContainsKey([string]$entry.Region)) { $regionLeft = $headroom[[string]$entry.Region] }
                if ($null -eq $regionLeft -or $regionLeft -lt $RequiredVcpus) { $reason = 'quota' }
            }
            if ($null -ne $reason) { $verdict[[string]$entry.RunId] = [pscustomobject]@{ Decision = 'hold'; Reason = $reason; InLine = $true }; continue }
            $verdict[[string]$entry.RunId] = [pscustomobject]@{ Decision = 'admit'; Reason = $null; InLine = $false }
            $admittedFor[$customer] = $admittedNow + 1
            $admittedTotal++
            if ($quotaOn) { $headroom[[string]$entry.Region] = [long]$headroom[[string]$entry.Region] - $RequiredVcpus }
        }
    }

    $position = 0
    $output = [System.Collections.Generic.List[object]]::new()
    foreach ($entry in $line) {
        $decided = $verdict[[string]$entry.RunId]
        $place = 0
        if ($decided.InLine) { $position++; $place = $position }
        $output.Add([pscustomobject][ordered]@{
                runId          = [string]$entry.RunId
                scheduleId     = [string]$entry.ScheduleId
                customerId     = [string]$entry.CustomerId
                windowStartUtc = [string]$entry.WindowText
                decision       = [string]$decided.Decision
                reason         = $decided.Reason
                waitMinutes    = $wait[[string]$entry.RunId]
                position       = $place
            })
    }
    $output.ToArray()
}

function Get-DrillQuotaHeadroom {
    <#
    .SYNOPSIS
        The vCPUs that are left in a region, from its list of compute usages: { Headroom, Enough }. Pure.

    .DESCRIPTION
        -Usage is the list of entries of Get-ComputeUsage ({ currentValue, limit, name { value }, unit }). The headroom is the limit minus the current value of the one entry whose name is exactly
        cores (the total regional vCPUs; the compare is ordinal) and whose unit is exactly Count, never below 0; it is $null (unknown) when there is no such entry, when there are two, or when
        one of its two numbers is not a whole number of at least 0. unverified: that the total regional vCPUs, and not a family quota, is the limit that binds a drill. Enough is $true
        when -RequiredVcpus is 0 (the rule is off) or when the headroom is known and at least the requirement, and $false otherwise: an unknown headroom is never enough.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [AllowNull()][AllowEmptyCollection()][object[]]$Usage,
        [ValidateRange(0, 100000)][int]$RequiredVcpus = 0
    )

    $match = [System.Collections.Generic.List[object]]::new()
    foreach ($entry in @($Usage)) {
        if ($null -eq $entry) { continue }
        $name = Get-QueueMember -Object (Get-QueueMember -Object $entry -Name 'name') -Name 'value'
        $unit = Get-QueueMember -Object $entry -Name 'unit'
        if ($name -is [string] -and [string]::Equals($name, $script:TotalCoresName, [System.StringComparison]::Ordinal) -and $unit -is [string] -and [string]::Equals($unit, $script:UsageUnit, [System.StringComparison]::Ordinal)) { $match.Add($entry) }
    }
    $headroom = $null
    if ($match.Count -eq 1) {
        $current = ConvertTo-WholeCount -Value (Get-QueueMember -Object $match[0] -Name 'currentValue')
        $limitValue = ConvertTo-WholeCount -Value (Get-QueueMember -Object $match[0] -Name 'limit')
        if ($null -ne $current -and $null -ne $limitValue -and $current -ge 0 -and $limitValue -ge 0) { $headroom = [long][System.Math]::Max(0L, $limitValue - $current) }
    }
    [pscustomobject][ordered]@{ Headroom = $headroom; Enough = (($RequiredVcpus -le 0) -or ($null -ne $headroom -and $headroom -ge $RequiredVcpus)) }
}

function Get-ComputeUsage {
    <#
    .SYNOPSIS
        The compute usages of a region (one GET): the entries of the answer as a plain list.

    .DESCRIPTION
        GET /subscriptions/{id}/providers/Microsoft.Compute/locations/{region}/usages with the api-version of Get-DrillApiVersion -Name computeUsages (Reader at the subscription is
        expected to cover it: unverified). A read that fails, an empty answer and an answer without a value member are a DrillQueueError with the reason usage-unreadable; the region and the
        subscription id are checked before any call (a region is one word of lower-case letters and digits, so it cannot change the path). unverified: that the answer is one page.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][pscustomobject]$Context,
        [Parameter(Mandatory)][string]$SubscriptionId,
        [Parameter(Mandatory)][string]$Region
    )

    if ($SubscriptionId -cnotmatch $script:GuidPattern) { throw [System.ArgumentException]::new('SubscriptionId must be a GUID.', 'SubscriptionId') }
    if ($Region -cnotmatch $script:RegionPattern) { throw [System.ArgumentException]::new('Region must be one word of lower-case letters and digits.', 'Region') }
    $unreadable = { throw [DrillQueueError]::new('usage-unreadable', 'The compute usages of the region could not be read.') }
    $answer = $null
    try { $answer = Invoke-ScanAzRest -Context $Context -Uri ('/subscriptions/{0}/providers/Microsoft.Compute/locations/{1}/usages?api-version={2}' -f $SubscriptionId, $Region, (Get-DrillApiVersion -Name computeUsages)) }
    catch { & $unreadable }
    if ($null -eq $answer -or -not (Get-QueueMember -Object $answer -Name 'value' -HasMember)) { & $unreadable }
    $entries = Get-QueueMember -Object $answer -Name 'value'
    foreach ($entry in $entries) { $entry }
}

function Get-RegionQuotaHeadroom {
    <#
    .SYNOPSIS
        The headroom of each region of a list, as the table that Get-DrillAdmission takes: a dictionary of region and a whole number of vCPUs, or $null where the usages could not be read.

    .DESCRIPTION
        Each distinct region (ordinal) is read once, in the order given, with Get-ComputeUsage and read out with Get-DrillQuotaHeadroom. A region whose usages cannot be read, or whose list has no
        usable cores entry, is $null in the table: unknown, and the queue holds its windows for the quota.
    #>
    [CmdletBinding()]
    [OutputType([System.Collections.Specialized.OrderedDictionary])]
    param(
        [Parameter(Mandatory)][pscustomobject]$Context,
        [Parameter(Mandatory)][string]$SubscriptionId,
        [Parameter(Mandatory)][AllowEmptyCollection()][string[]]$Region
    )

    $table = [System.Collections.Specialized.OrderedDictionary]::new([System.StringComparer]::Ordinal)
    foreach ($name in $Region) {
        if ($table.Contains($name)) { continue }
        $headroom = $null
        try { $headroom = (Get-DrillQuotaHeadroom -Usage @(Get-ComputeUsage -Context $Context -SubscriptionId $SubscriptionId -Region $name)).Headroom }
        catch { $headroom = $null }
        $table[$name] = $headroom
    }
    , $table
}

function ConvertTo-QueueTagMap {
    # The tags of a Resource Graph row as a dictionary whose names ignore letter case (Azure does); the values stay as the wrapper gave them (a text that ends in Z may be a DateTime).
    [CmdletBinding()]
    param([AllowNull()][object]$Tag)

    $map = [System.Collections.Generic.Dictionary[string, object]]::new([System.StringComparer]::OrdinalIgnoreCase)
    if ($Tag -is [System.Collections.IDictionary]) { foreach ($key in @($Tag.Keys)) { $map[[string]$key] = $Tag[$key] } }
    elseif ($Tag -is [System.Management.Automation.PSCustomObject]) { foreach ($property in $Tag.PSObject.Properties) { $map[[string]$property.Name] = $property.Value } }
    , $map
}

function Test-OrdinalIn {
    [CmdletBinding()]
    [OutputType([bool])]
    param([AllowNull()][object]$Value, [Parameter(Mandatory)][string[]]$List)

    if ($Value -isnot [string]) { return $false }
    foreach ($item in $List) { if ([string]::Equals($Value, $item, [System.StringComparison]::Ordinal)) { return $true } }
    $false
}

function Get-ActiveDrills {
    <#
    .SYNOPSIS
        The drills that are running now: { Global, Customer, Marker, Execution, ExecutionState, Stale }.

    .DESCRIPTION
        Marker groups: one Resource Graph read (constant text, scoped to -SubscriptionId) of the groups that the drills create, rg-forge-dt-dr-*. A group is a running drill when the tag
        forge-run-state is exactly running (the names of tags ignore letter case, the value does not) and it is not stale: forge-claimed-utc plus -MaxRunMinutes (60 to 10080, default 300) has not
        passed, or the claim cannot be read (the rule of the sweeper, Get-SweepRunState: a run that cannot be told from a live one is never ignored; it is repeated here because that function is
        private and this module may not edit its file). A running marker counts for its customer when forge-customer-id is an id, and for the global count only otherwise. -Start is the windows that this
        tick has started: each is united with the markers by run id (the same drill is counted once), because a marker group lags behind a start.
        Executions: one page of the executions of the runner job (Jobs Executions - List, the api-version of the table) counted where properties.status is exactly Running or Processing (compared
        ordinally; which statuses are terminal is not stated by Learn). A nextLink makes the count a lower bound (ExecutionState partial) and is never followed; a read that fails, or an answer with no value
        list, counts 0 (ExecutionState unreadable) and does not stop the answer; the executions carry no customer, so they never count for one.
        Global is the larger of the markers and the executions (each lags differently); Customer is a dictionary of customer id and count (ordinal) from the markers and the starts.

        A marker read that fails, is truncated or answers no Rows is a DrillQueueError with the reason active-unreadable, and nothing else is read: the queue never reads "unknown" as "none".
        The runner job id and the arguments are checked before any call; the function reads no clock (the time is -NowUtc, a DateTime of kind Utc).
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseSingularNouns', '', Justification = 'The name is part of the interface of the module, and it reads the set of drills that are running.')]
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][pscustomobject]$Context,
        [Parameter(Mandatory)][string]$SubscriptionId,
        [Parameter(Mandatory)][string]$RunnerJobId,
        [Parameter(Mandatory)][datetime]$NowUtc,
        [AllowNull()][AllowEmptyCollection()][object[]]$Start = @(),
        [ValidateRange(60, 10080)][int]$MaxRunMinutes = 300
    )

    [void](Get-DrillJobIdPart -RunnerJobId $RunnerJobId)
    if ($NowUtc.Kind -ne [System.DateTimeKind]::Utc) { throw [System.ArgumentException]::new('NowUtc must be a DateTime of kind Utc.', 'NowUtc') }
    $now = [datetime]::new($NowUtc.Ticks - ($NowUtc.Ticks % [System.TimeSpan]::TicksPerSecond), [System.DateTimeKind]::Utc)
    $started = [System.Collections.Generic.List[object]]::new()
    foreach ($window in @($Start)) {
        if ($null -eq $window) { continue }
        $startRun = Get-QueueMember -Object $window -Name 'runId'
        if ($startRun -isnot [string] -or $startRun -cnotmatch $script:RunIdPattern) { throw [System.ArgumentException]::new('Each start needs a member runId that is a drill run id.', 'Start') }
        $startCustomer = Get-QueueMember -Object $window -Name 'customerId'
        $started.Add([pscustomobject]@{ Key = (Get-DrillTwinGroupName -RunId $startRun).ToLowerInvariant(); Customer = $(if ($startCustomer -is [string] -and $startCustomer -cmatch $script:IdPattern) { $startCustomer } else { $null }) })
    }

    $unreadable = { throw [DrillQueueError]::new('active-unreadable', 'The marker groups of the running drills could not be read completely, so no drill is admitted.') }
    $answer = $null
    try { $answer = Invoke-ScanAzGraph -Context $Context -Query $script:MarkerQuery -SubscriptionId $SubscriptionId }
    catch { & $unreadable }
    $truncated = Get-QueueMember -Object $answer -Name 'Truncated'
    if (-not (Get-QueueMember -Object $answer -Name 'Rows' -HasMember) -or $truncated -isnot [bool] -or $truncated) { & $unreadable }

    $running = [System.Collections.Generic.Dictionary[string, object]]::new([System.StringComparer]::Ordinal)
    $stale = 0
    $index = 0
    foreach ($row in @($answer.Rows)) {
        $index++
        if ($null -eq $row) { continue }
        $tag = ConvertTo-QueueTagMap -Tag (Get-QueueMember -Object $row -Name 'tags')
        $state = $null
        if (-not $tag.TryGetValue($script:RunStateKey, [ref]$state) -or $state -isnot [string] -or -not [string]::Equals($state, $script:RunningWord, [System.StringComparison]::Ordinal)) { continue }
        $claim = $null
        [void]$tag.TryGetValue($script:ClaimedUtcKey, [ref]$claim)
        $claimed = ConvertTo-QueueInstant -Value $claim
        if ($null -ne $claimed -and $claimed.AddMinutes($MaxRunMinutes) -le $now) { $stale++; continue }
        $customerTag = $null
        $customer = $null
        if ($tag.TryGetValue($script:CustomerIdKey, [ref]$customerTag) -and $customerTag -is [string] -and $customerTag -cmatch $script:IdPattern) { $customer = $customerTag }
        $groupName = Get-QueueMember -Object $row -Name 'name'
        $key = $(if ($groupName -is [string] -and $groupName.Length -gt 0) { $groupName.ToLowerInvariant() } else { "unnamed-$index" })
        if (-not $running.ContainsKey($key) -or $null -eq $running[$key]) { $running[$key] = $customer }
    }
    foreach ($entry in $started) {
        if (-not $running.ContainsKey($entry.Key) -or $null -eq $running[$entry.Key]) { $running[$entry.Key] = $entry.Customer }
    }
    $perCustomer = [System.Collections.Generic.Dictionary[string, long]]::new([System.StringComparer]::Ordinal)
    foreach ($pair in $running.GetEnumerator()) {
        if ($null -eq $pair.Value) { continue }
        $name = [string]$pair.Value
        $perCustomer[$name] = $(if ($perCustomer.ContainsKey($name)) { $perCustomer[$name] + 1 } else { 1L })
    }

    $executionCount = 0L
    $executionState = 'unreadable'
    try {
        $listed = Invoke-ScanAzRest -Context $Context -Uri ('{0}/executions?api-version={1}' -f $RunnerJobId, (Get-DrillApiVersion -Name jobs))
        if ($null -ne $listed -and (Get-QueueMember -Object $listed -Name 'value' -HasMember)) {
            $items = Get-QueueMember -Object $listed -Name 'value'
            foreach ($execution in $items) {
                $status = Get-QueueMember -Object (Get-QueueMember -Object $execution -Name 'properties') -Name 'status'
                if (Test-OrdinalIn -Value $status -List $script:ExecutionActiveStatus) { $executionCount++ }
            }
            $next = Get-QueueMember -Object $listed -Name 'nextLink'
            $executionState = $(if ($next -is [string] -and $next.Length -gt 0) { 'partial' } else { 'read' })
        }
    }
    catch {
        $executionCount = 0L
        $executionState = 'unreadable'
    }
    [pscustomobject][ordered]@{
        Global         = [long][System.Math]::Max([long]$running.Count, $executionCount)
        Customer       = $perCustomer
        Marker         = [long]$running.Count
        Execution      = $executionCount
        ExecutionState = $executionState
        Stale          = [long]$stale
    }
}

Export-ModuleMember -Function Get-DrillAdmission, Get-ActiveDrills, Get-ComputeUsage, Get-DrillQuotaHeadroom, Get-RegionQuotaHeadroom, Get-DrillQueueEventMember, New-AdmissionHeldField
