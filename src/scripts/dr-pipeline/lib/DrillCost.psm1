#Requires -Version 7.4

<#
.SYNOPSIS
    The per-drill cost line, the month-to-date spend of a schedule and the budget gate of the drill-lifecycle group.

.DESCRIPTION
    One library for five pieces: the cost reader (Get-DrillCost, Get-DrillCostLine), the tag coverage check
    (Test-DrillTagCoverage), the estimate and its variance (Get-DrillEstimate, Get-DrillCostVariance), the schedule spend and the budget gate
    (Get-ScheduleSpendMonthToDate, Test-DrillBudget) and the stage-result contract mapping (ConvertTo-DrillCostResult), plus the reconcile pass that the daily job runs
    (Invoke-DrillCostReconcilePass). Every Azure call goes through the pinned wrappers of the scan foundation (Invoke-ScanAzRest, Invoke-ScanAzGraph,
    Invoke-ScanLogQuery) with the call context of New-DrillCallContext, and every api-version is read from Get-DrillApiVersion. The module writes no tag, sends no
    request other than the Cost Management query (a read through POST) and writes nothing but the lifecycle events that the caller asks for.

    The cost line (src/scripts/dr-pipeline/schema/drill-cost-line.schema.json) has three states. Before the end of the drill plus LagHours (default 72, the
    pay-as-you-go ceiling) it is pending, with the time of the next check. After that the query decides: rows give measured (final, never downgraded), no rows
    give unavailable(no-usage-found), HTTP 429 is retried three times and then gives unavailable(cost-throttled), 401 and 403 give unavailable(role) and any
    other failure gives unavailable(engine-error). A pending or unavailable line carries no amount, and the currency of a measured line is the one the service
    returned: USD is never assumed, and an amount in another currency is never relabelled or converted.

    The query: one POST at subscription scope of the type ActualCost (one constant, $script:CostQueryType; the page of Learn for the Query operation lists it as a type, and a live read is what confirms it),
    a custom time period from the first drill day to the day after the last drill
    day (the whole of both days, 00:00:00Z to 23:59:59Z), PreTaxCost summed and grouped by MeterCategory, filtered by the resource-group dimension equal to
    the twin group. There is no tag branch: whether a tag grouping is accepted is unknown, so the group name is the one
    filter that the module uses. The name of the dimension is one constant ($script:CostGroupDimension); unverified: whether Cost Management accepts it as
    a filter (the samples of the Learn page for the Query operation name the dimension ResourceGroup).

    What the module does not know: which meter category holds the bandwidth charges. It is a parameter with no default (never a name from memory); without
    it a measured line has no bandwidth subtotal and so no variance.

    Typed errors: ArgumentException for an argument that is not valid (a name of a parameter, never the value). A failure of an Azure call is never thrown: it
    becomes an unavailable line.
#>

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

# A plain import, no -Force: a test that mocks a command in the scope of a sibling keeps its mock.
Import-Module (Join-Path $PSScriptRoot 'DrillLifecycle.Common.psm1')
Import-Module (Join-Path $PSScriptRoot 'ScanEngine.Common.psm1')
Import-Module (Join-Path $PSScriptRoot 'ScanQuery.psm1')
Import-Module (Join-Path $PSScriptRoot 'StageModule.Common.psm1')

# ---- constants ----

# The words of the Cost Management query. The first two are unverified as a filter (see the module help). The type is ActualCost, which the page
# of Learn lists as a type; a live read is what confirms it.
$script:CostGroupDimension = 'ResourceGroupName'
$script:CostMeterGrouping = 'MeterCategory'
$script:CostQueryType = 'ActualCost'

$script:DefaultLagHours = 72
$script:ThrottleRetryLimit = 3
$script:DefaultRetryDelaySeconds = 15
$script:DefaultPaceSeconds = 15
$script:MaxCostPages = 5
$script:RecheckHours = 24
$script:MaxRunsPerTick = 20
$script:LookbackDays = 30
$script:ExtraQueryDays = 1
$script:QueryHost = 'https://management.azure.com'
$script:ConsoleLogTable = 'ContainerAppConsoleLogs_CL'

$script:UsdCurrency = 'USD'
$script:PendingReason = 'cost-pending'
$script:UnavailableReason = @('no-usage-found', 'cost-throttled', 'role', 'engine-error')
# The states of a run without a measured line whose cost is still to come: a read that failed is not a free drill, so the projection of the budget gate counts an unavailable run
# like a pending one. The spend stays what is measured: no amount and no guess.
$script:CostToComeState = @('pending', 'unavailable')
$script:BudgetDecision = @('allow', 'warn', 'block')

# The members of a drill.cost event beyond runId and state (one list of the extension members that this producer writes). A test keeps
# it equal to the member names of drill-cost-line.schema.json. scheduleId is a member of the event schema itself and is written only when the line has one.
$script:CostEventMember = @('scheduleId', 'amount', 'bandwidthAmount', 'currency', 'reason', 'queryWindow', 'lagHours', 'nextCheckUtc', 'tagCoverage', 'estimate', 'variance')

$script:GroupNamePattern = '^[A-Za-z0-9_().-]{1,90}\z'
$script:ScheduleIdPattern = '^[A-Za-z0-9][A-Za-z0-9._-]{0,79}\z'
$script:CategoryPattern = '^[\x20-\x7E]{1,100}\z'

# ---- small helpers ----

function Get-DrillMember {
    # A member of a dictionary or an object, or $null when it is not there (a missing property of an object throws under strict mode). An array comes back whole.
    [CmdletBinding()]
    param(
        [AllowNull()][object]$InputObject,
        [Parameter(Mandatory)][string]$Name
    )

    if ($null -eq $InputObject) { return $null }
    if ($InputObject -is [System.Collections.IDictionary]) {
        if ($InputObject.Contains($Name)) { return , $InputObject[$Name] }
        return $null
    }
    $property = $InputObject.PSObject.Properties[$Name]
    if ($null -eq $property) { return $null }
    , $property.Value
}

function ConvertTo-DrillUtc {
    # A [datetime] of kind Utc, or a local one converted; one of unspecified kind is refused because it could be read hours off.
    [CmdletBinding()]
    [OutputType([datetime])]
    param(
        [Parameter(Mandatory)][datetime]$Value,
        [Parameter(Mandatory)][string]$Name
    )

    switch ($Value.Kind) {
        ([System.DateTimeKind]::Utc) { return $Value }
        ([System.DateTimeKind]::Local) { return $Value.ToUniversalTime() }
        default { throw [System.ArgumentException]::new('The time must be UTC or local; one of unspecified kind could be read hours off.', $Name) }
    }
}

function ConvertTo-DrillWholeSecond {
    # The same instant without its fraction of a second, kind Utc.
    [CmdletBinding()]
    [OutputType([datetime])]
    param([Parameter(Mandatory)][datetime]$Value)

    [datetime]::new($Value.Ticks - ($Value.Ticks % [System.TimeSpan]::TicksPerSecond), [System.DateTimeKind]::Utc)
}

function Assert-DrillGroupName {
    [CmdletBinding()]
    param([AllowNull()][AllowEmptyString()][string]$TwinRg)

    if ($TwinRg -cnotmatch $script:GroupNamePattern) {
        throw [System.ArgumentException]::new('The twin group name must be 1 to 90 characters of letters, digits and _ ( ) . - .', 'TwinRg')
    }
}

function Assert-DrillRunId {
    # The one rule of the run id is Get-DrillTwinGroupName's: it throws DrillRunIdInvalid for anything else.
    [CmdletBinding()]
    param([AllowNull()][AllowEmptyString()][string]$RunId)

    [void](Get-DrillTwinGroupName -RunId $RunId)
}

function ConvertTo-DrillMoney {
    # A cost cell as a [decimal], or $null for anything that is not a finite number (a text, a boolean, $null, an object).
    [CmdletBinding()]
    param([AllowNull()][object]$Value)

    if ($null -eq $Value) { return $null }
    if ($Value -is [decimal]) { return $Value }
    if ($Value -is [double] -or $Value -is [single]) {
        if (-not [double]::IsFinite([double]$Value)) { return $null }
        try { return [decimal][double]$Value }
        catch { return $null }
    }
    if ($Value -is [int] -or $Value -is [long] -or $Value -is [int16] -or $Value -is [byte] -or $Value -is [uint16] -or $Value -is [uint32] -or $Value -is [uint64] -or $Value -is [sbyte]) {
        try { return [decimal]$Value }
        catch { return $null }
    }
    $null
}

function Wait-DrillCostPause {
    # The one wait of the module (the 429 retry delay and the pace of the reconcile job). A seam: the tests replace it.
    [CmdletBinding()]
    param([Parameter(Mandatory)][int]$Seconds)

    if ($Seconds -gt 0) { Start-Sleep -Seconds $Seconds }
}

function Get-DrillCostDefault {
    <#
    .SYNOPSIS
        The constants of the cost line, for the callers and the tests that must agree with them: the lag, the 429 retry limit and delay, the pace of the reconcile
        job, the cap of runs per tick, the re-check interval, the dimension name and the member names of a drill.cost event.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param()

    [pscustomobject][ordered]@{
        LagHours            = $script:DefaultLagHours
        ThrottleRetryLimit  = $script:ThrottleRetryLimit
        RetryDelaySeconds   = $script:DefaultRetryDelaySeconds
        PaceSeconds         = $script:DefaultPaceSeconds
        MaxRunsPerTick      = $script:MaxRunsPerTick
        RecheckHours        = $script:RecheckHours
        MaxCostPages        = $script:MaxCostPages
        LookbackDays        = $script:LookbackDays
        GroupDimension      = $script:CostGroupDimension
        QueryType           = $script:CostQueryType
        EventMember         = [string[]]$script:CostEventMember
    }
}

function Get-DrillCostEventMember {
    <#
    .SYNOPSIS
        The names of the members that a drill.cost event carries beyond runId and state: one list, equal to the member names of the cost line.
    #>
    [CmdletBinding()]
    [OutputType([string[]])]
    param()

    [string[]]$script:CostEventMember
}

# ---- the query ----

function Get-DrillCostWindow {
    <#
    .SYNOPSIS
        The time period of the cost query: the whole day of the start of the drill to the whole day after the end of the drill, as UTC text.

    .DESCRIPTION
        fromUtc is 00:00:00Z of the UTC day of -DrillStartUtc and toUtc is 23:59:59Z of the day that follows the UTC day of -DrillEndUtc (the drill dates
        plus one day; Cost Management data is daily, and the extra day catches usage that is booked after the drill). The format is the text yyyy-MM-ddTHH:mm:ssZ. unverified: whether the service reads to as inclusive. A time of kind Unspecified, or a start after the end,
        is refused with ArgumentException.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][datetime]$DrillStartUtc,
        [Parameter(Mandatory)][datetime]$DrillEndUtc
    )

    $start = ConvertTo-DrillUtc -Value $DrillStartUtc -Name 'DrillStartUtc'
    $end = ConvertTo-DrillUtc -Value $DrillEndUtc -Name 'DrillEndUtc'
    if ($start -gt $end) { throw [System.ArgumentException]::new('The start of the drill must not be after its end.', 'DrillStartUtc') }
    try {
        $from = [datetime]::new($start.Year, $start.Month, $start.Day, 0, 0, 0, [System.DateTimeKind]::Utc)
        $last = [datetime]::new($end.Year, $end.Month, $end.Day, 23, 59, 59, [System.DateTimeKind]::Utc).AddDays($script:ExtraQueryDays)
    }
    catch [System.ArgumentOutOfRangeException] {
        throw [System.ArgumentException]::new('The drill dates are outside the range that the query can cover.', 'DrillEndUtc')
    }
    [pscustomobject][ordered]@{
        fromUtc = ConvertTo-TagInstantText -Value $from
        toUtc   = ConvertTo-TagInstantText -Value $last
    }
}

function New-DrillCostQueryBody {
    <#
    .SYNOPSIS
        The body of the cost query: PreTaxCost summed over the window, grouped by MeterCategory, filtered by the resource-group dimension equal to the twin group.
        No tag branch.
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
    [CmdletBinding()]
    [OutputType([System.Collections.Specialized.OrderedDictionary])]
    param(
        [Parameter(Mandatory)][string]$TwinRg,
        [Parameter(Mandatory)][pscustomobject]$Window
    )

    Assert-DrillGroupName -TwinRg $TwinRg
    [ordered]@{
        type      = $script:CostQueryType
        timeframe = 'Custom'
        timePeriod = [ordered]@{ from = [string](Get-DrillMember -InputObject $Window -Name 'fromUtc'); to = [string](Get-DrillMember -InputObject $Window -Name 'toUtc') }
        dataset   = [ordered]@{
            granularity = 'None'
            aggregation = [ordered]@{ totalCost = [ordered]@{ name = 'PreTaxCost'; function = 'Sum' } }
            grouping    = @([ordered]@{ type = 'Dimension'; name = $script:CostMeterGrouping })
            filter      = [ordered]@{ dimensions = [ordered]@{ name = $script:CostGroupDimension; operator = 'In'; values = @($TwinRg) } }
        }
    }
}

function Get-DrillRestStatus {
    # The HTTP status of a failed wrapper call, or $null when the error is not a ScanAzRestFailed or carries none.
    [CmdletBinding()]
    param([Parameter(Mandatory)][System.Management.Automation.ErrorRecord]$ErrorRecord)

    $exception = $ErrorRecord.Exception
    if ($null -eq $exception -or -not [string]::Equals($exception.GetType().Name, 'ScanAzRestFailed', [System.StringComparison]::Ordinal)) { return $null }
    $code = 0
    if ([int]::TryParse([string]$exception.StatusCode, [System.Globalization.NumberStyles]::Integer, [System.Globalization.CultureInfo]::InvariantCulture, [ref]$code)) { return $code }
    $null
}

function Read-DrillCostPage {
    # One page of an answer: { Valid; Row (Amount, Category, Currency); HasCategory; NextLink }. A page that does not have the shape of Learn's QueryResult is not valid,
    # and a cell that is not a number, or is below zero, makes it not valid: an amount is read or it is not there.
    [CmdletBinding()]
    param([AllowNull()][object]$Response)

    $invalid = [pscustomobject][ordered]@{ Valid = $false; Row = @(); HasCategory = $false; NextLink = $null }
    if ($null -eq $Response) { return [pscustomobject][ordered]@{ Valid = $true; Row = @(); HasCategory = $true; NextLink = $null } }
    $properties = Get-DrillMember -InputObject $Response -Name 'properties'
    if ($null -eq $properties) { return $invalid }
    # Plain assignments, never @(Get-DrillMember ...): the helper hands an array back whole, and @() would wrap it a second time.
    $columns = Get-DrillMember -InputObject $properties -Name 'columns'
    $rowValue = Get-DrillMember -InputObject $properties -Name 'rows'
    if ($null -eq $columns -or $null -eq $rowValue) { return $invalid }
    $columns = @($columns)
    if ($columns.Count -eq 0 -or $null -eq $columns[0]) { return $invalid }

    $costIndex = -1
    $currencyIndex = -1
    $categoryIndex = -1
    for ($index = 0; $index -lt $columns.Count; $index++) {
        $name = [string](Get-DrillMember -InputObject $columns[$index] -Name 'name')
        if ($costIndex -lt 0 -and [string]::Equals($name, 'PreTaxCost', [System.StringComparison]::OrdinalIgnoreCase)) { $costIndex = $index }
        elseif ($currencyIndex -lt 0 -and [string]::Equals($name, 'Currency', [System.StringComparison]::OrdinalIgnoreCase)) { $currencyIndex = $index }
        elseif ($categoryIndex -lt 0 -and [string]::Equals($name, $script:CostMeterGrouping, [System.StringComparison]::OrdinalIgnoreCase)) { $categoryIndex = $index }
    }
    if ($costIndex -lt 0 -or $currencyIndex -lt 0) { return $invalid }

    $rows = [System.Collections.Generic.List[object]]::new()
    foreach ($cells in @($rowValue)) {
        $cellList = @($cells)
        if ($cells -is [string] -or $cellList.Count -le [Math]::Max($costIndex, $currencyIndex) -or ($categoryIndex -ge 0 -and $cellList.Count -le $categoryIndex)) { return $invalid }
        $amount = ConvertTo-DrillMoney -Value $cellList[$costIndex]
        $currency = $cellList[$currencyIndex]
        if ($null -eq $amount -or $amount -lt 0 -or $currency -isnot [string] -or $currency -cnotmatch '^[A-Za-z0-9]{1,16}\z') { return $invalid }
        $category = $null
        if ($categoryIndex -ge 0 -and $cellList[$categoryIndex] -is [string]) { $category = [string]$cellList[$categoryIndex] }
        $rows.Add([pscustomobject][ordered]@{ Amount = $amount; Category = $category; Currency = $currency })
    }
    $link = Get-DrillMember -InputObject $properties -Name 'nextLink'
    $nextLink = $null
    if ($link -is [string] -and $link.Length -gt 0) { $nextLink = $link }
    elseif ($null -ne $link -and $link -isnot [string]) { return $invalid }
    [pscustomobject][ordered]@{ Valid = $true; Row = $rows.ToArray(); HasCategory = ($categoryIndex -ge 0); NextLink = $nextLink }
}

function Get-DrillCostNextRequest {
    # What the follow-up call of a nextLink needs: the path and the query parameters other than api-version. The link is followed only when it points at the
    # Azure Resource Manager host and at the path of the request that produced it; anything else is not followed.
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Link,
        [Parameter(Mandatory)][string]$Path
    )

    $uri = $null
    if (-not [System.Uri]::TryCreate($Link, [System.UriKind]::Absolute, [ref]$uri)) { return $null }
    $expected = [System.Uri]::new($script:QueryHost)
    if ($uri.Scheme -cne 'https' -or -not [string]::Equals($uri.Host, $expected.Host, [System.StringComparison]::OrdinalIgnoreCase) -or $uri.Port -ne 443 -or $uri.UserInfo.Length -gt 0) { return $null }
    if (-not [string]::Equals($uri.AbsolutePath, $Path, [System.StringComparison]::OrdinalIgnoreCase)) { return $null }
    $parameters = [ordered]@{}
    foreach ($pair in ($uri.Query.TrimStart('?') -split '&')) {
        if ($pair.Length -eq 0) { continue }
        $parts = $pair -split '=', 2
        $name = [System.Uri]::UnescapeDataString($parts[0])
        $value = if ($parts.Count -gt 1) { [System.Uri]::UnescapeDataString($parts[1]) } else { '' }
        if ([string]::Equals($name, 'api-version', [System.StringComparison]::OrdinalIgnoreCase)) { continue }
        $parameters[$name] = $value
    }
    , $parameters
}

function Get-DrillCost {
    <#
    .SYNOPSIS
        Reads the cost of one drill from Cost Management: one subscription-scope query, its follow-up pages and, on a 429, three retries.

    .DESCRIPTION
        Returns { Outcome, Reason, Amount, BandwidthAmount, Currency, RowCount, Window, Attempts }. Outcome is measured (rows came back: Amount is their sum, Currency
        the one currency of the rows, BandwidthAmount the part in -BandwidthMeterCategory, $null when none is given) or unavailable (Reason is no-usage-found for
        an answer with no rows, cost-throttled after the retries of a 429, role for a 401 or 403 and engine-error for anything else: a failure of the wrapper, an
        answer that does not have the shape of QueryResult, a cell that is not a number or is below zero, rows in more than one currency, a missing Currency column,
        a next link that does not point at the same path of the Azure Resource Manager host, or more than MaxCostPages pages). USD is never assumed: the Currency
        column is the only source of the currency. The wrapper does not return headers, so the retry delay is -RetryDelaySeconds (default 15) and no header is read. A pause that the caller wants between two queries is the caller's.

        The call uses -Context for its deadline and its subscription (Context.SubscriptionId must be a GUID).
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][pscustomobject]$Context,
        [Parameter(Mandatory)][string]$RunId,
        [Parameter(Mandatory)][string]$TwinRg,
        [Parameter(Mandatory)][datetime]$DrillStartUtc,
        [Parameter(Mandatory)][datetime]$DrillEndUtc,
        [string]$BandwidthMeterCategory,
        [ValidateRange(0, 3600)][int]$RetryDelaySeconds = 15
    )

    Assert-DrillRunId -RunId $RunId
    Assert-DrillGroupName -TwinRg $TwinRg
    if ($PSBoundParameters.ContainsKey('BandwidthMeterCategory') -and $BandwidthMeterCategory -cnotmatch $script:CategoryPattern) {
        throw [System.ArgumentException]::new('The bandwidth meter category must be 1 to 100 printable ASCII characters.', 'BandwidthMeterCategory')
    }
    $subscription = [string](Get-DrillMember -InputObject $Context -Name 'SubscriptionId')
    if ($subscription -cnotmatch '^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}\z') {
        throw [System.ArgumentException]::new('The context needs the subscription id that the query is scoped to.', 'Context')
    }
    $window = Get-DrillCostWindow -DrillStartUtc $DrillStartUtc -DrillEndUtc $DrillEndUtc
    $body = New-DrillCostQueryBody -TwinRg $TwinRg -Window $window
    $path = "/subscriptions/$subscription/providers/Microsoft.CostManagement/query"
    $uri = "${path}?api-version=$(Get-DrillApiVersion -Name costQuery)"

    $fail = {
        param([string]$Reason, [int]$Attempts)
        [pscustomobject][ordered]@{ Outcome = 'unavailable'; Reason = $Reason; Amount = $null; BandwidthAmount = $null; Currency = $null; RowCount = 0; Window = $window; Attempts = $Attempts }
    }
    $rows = [System.Collections.Generic.List[object]]::new()
    $hasCategory = $true
    $attempts = 0
    $retries = 0
    $uriParameter = $null
    $pages = 0
    $done = $false
    while (-not $done) {
        $response = $null
        $sent = $false
        while (-not $sent) {
            $attempts++
            try {
                if ($null -eq $uriParameter) { $response = Invoke-ScanAzRest -Context $Context -Method POST -Uri $uri -Body $body }
                else { $response = Invoke-ScanAzRest -Context $Context -Method POST -Uri $uri -Body $body -UriParameter $uriParameter }
                $sent = $true
            }
            catch {
                $status = Get-DrillRestStatus -ErrorRecord $_
                if ($status -eq 429) {
                    if ($retries -ge $script:ThrottleRetryLimit) { return (& $fail 'cost-throttled' $attempts) }
                    $retries++
                    Wait-DrillCostPause -Seconds $RetryDelaySeconds
                    continue
                }
                if ($status -eq 401 -or $status -eq 403) { return (& $fail 'role' $attempts) }
                return (& $fail 'engine-error' $attempts)
            }
        }
        $pages++
        $page = Read-DrillCostPage -Response $response
        if (-not $page.Valid) { return (& $fail 'engine-error' $attempts) }
        foreach ($row in $page.Row) { $rows.Add($row) }
        if (-not $page.HasCategory) { $hasCategory = $false }
        if ($null -eq $page.NextLink) { $done = $true; continue }
        if ($pages -ge $script:MaxCostPages) { return (& $fail 'engine-error' $attempts) }
        $next = Get-DrillCostNextRequest -Link $page.NextLink -Path $path
        if ($null -eq $next) { return (& $fail 'engine-error' $attempts) }
        $uriParameter = @{}
        foreach ($name in $next.Keys) { $uriParameter[$name] = $next[$name] }
    }

    if ($rows.Count -eq 0) { return (& $fail 'no-usage-found' $attempts) }
    $currencies = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
    $total = [decimal]0
    foreach ($row in $rows) { [void]$currencies.Add($row.Currency); $total += $row.Amount }
    if ($currencies.Count -ne 1) { return (& $fail 'engine-error' $attempts) }
    $bandwidth = $null
    if ($PSBoundParameters.ContainsKey('BandwidthMeterCategory') -and $BandwidthMeterCategory.Length -gt 0) {
        if (-not $hasCategory) { return (& $fail 'engine-error' $attempts) }
        $bandwidth = [decimal]0
        foreach ($row in $rows) {
            if ($null -ne $row.Category -and [string]::Equals($row.Category, $BandwidthMeterCategory, [System.StringComparison]::OrdinalIgnoreCase)) { $bandwidth += $row.Amount }
        }
    }
    [pscustomobject][ordered]@{
        Outcome         = 'measured'
        Reason          = $null
        Amount          = $total
        BandwidthAmount = $bandwidth
        Currency        = @($currencies)[0]
        RowCount        = $rows.Count
        Window          = $window
        Attempts        = $attempts
    }
}

# ---- the estimate and its variance (this group writes no estimator) ----

function Get-DrillEstimate {
    <#
    .SYNOPSIS
        The estimate that the egress cost model recorded for a drill: { usd, line }, or $null.

    .DESCRIPTION
        Reads stage-0-protect-result.json in -ArtifactsDir (the file that the driver writes whenever a protect module ran) and takes the entry of
        moduleResults[] whose module.id is exactly egress-cost-model: usd is its cost.estimatedUsd and line the title of its first finding of severity info (the
        report line). It returns $null for no file, a file that is not JSON or not a result of this run (when -RunId is given), no such module, and a cost.estimatedUsd
        that is missing, null, not a number or below zero (the estimator's unavailable(rate-missing)). It calls no estimator, holds no rate and invents nothing.
        The entry of another module is never read, whatever it holds.

        unverified: the exact member that carries the report line in the real result of the egress cost model (this function reads the title of the info finding).
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][AllowEmptyString()][string]$ArtifactsDir,
        [string]$RunId
    )

    if ([string]::IsNullOrEmpty($ArtifactsDir)) { return $null }
    $path = Join-Path $ArtifactsDir 'stage-0-protect-result.json'
    if (-not (Test-Path -LiteralPath $path -PathType Leaf)) { return $null }
    $document = $null
    try {
        $text = [System.IO.File]::ReadAllText($path, [System.Text.UTF8Encoding]::new($false, $true))
        $document = [System.Text.Json.JsonDocument]::Parse($text)
    }
    catch { return $null }
    try {
        $root = $document.RootElement
        if ($root.ValueKind -ne [System.Text.Json.JsonValueKind]::Object) { return $null }
        $element = [System.Text.Json.JsonElement]::new()
        if ($PSBoundParameters.ContainsKey('RunId')) {
            if (-not $root.TryGetProperty('runId', [ref]$element) -or $element.ValueKind -ne [System.Text.Json.JsonValueKind]::String -or -not [string]::Equals($element.GetString(), $RunId, [System.StringComparison]::Ordinal)) { return $null }
        }
        if (-not $root.TryGetProperty('moduleResults', [ref]$element) -or $element.ValueKind -ne [System.Text.Json.JsonValueKind]::Array) { return $null }
        foreach ($entry in $element.EnumerateArray()) {
            if ($entry.ValueKind -ne [System.Text.Json.JsonValueKind]::Object) { continue }
            $moduleElement = [System.Text.Json.JsonElement]::new()
            $idElement = [System.Text.Json.JsonElement]::new()
            if (-not $entry.TryGetProperty('module', [ref]$moduleElement) -or $moduleElement.ValueKind -ne [System.Text.Json.JsonValueKind]::Object) { continue }
            if (-not $moduleElement.TryGetProperty('id', [ref]$idElement) -or $idElement.ValueKind -ne [System.Text.Json.JsonValueKind]::String) { continue }
            if (-not [string]::Equals($idElement.GetString(), 'egress-cost-model', [System.StringComparison]::Ordinal)) { continue }

            $costElement = [System.Text.Json.JsonElement]::new()
            $usdElement = [System.Text.Json.JsonElement]::new()
            if (-not $entry.TryGetProperty('cost', [ref]$costElement) -or $costElement.ValueKind -ne [System.Text.Json.JsonValueKind]::Object) { return $null }
            if (-not $costElement.TryGetProperty('estimatedUsd', [ref]$usdElement) -or $usdElement.ValueKind -ne [System.Text.Json.JsonValueKind]::Number) { return $null }
            $usd = [decimal]0
            if (-not $usdElement.TryGetDecimal([ref]$usd) -or $usd -lt 0) { return $null }

            $line = $null
            $findingList = [System.Text.Json.JsonElement]::new()
            if ($entry.TryGetProperty('findings', [ref]$findingList) -and $findingList.ValueKind -eq [System.Text.Json.JsonValueKind]::Array) {
                foreach ($finding in $findingList.EnumerateArray()) {
                    $severity = [System.Text.Json.JsonElement]::new()
                    $title = [System.Text.Json.JsonElement]::new()
                    if ($finding.ValueKind -eq [System.Text.Json.JsonValueKind]::Object -and
                        $finding.TryGetProperty('severity', [ref]$severity) -and $severity.ValueKind -eq [System.Text.Json.JsonValueKind]::String -and
                        [string]::Equals($severity.GetString(), 'info', [System.StringComparison]::Ordinal) -and
                        $finding.TryGetProperty('title', [ref]$title) -and $title.ValueKind -eq [System.Text.Json.JsonValueKind]::String -and $title.GetString().Length -gt 0) {
                        $line = $title.GetString()
                        break
                    }
                }
            }
            return [pscustomobject][ordered]@{ usd = $usd; line = $line }
        }
        $null
    }
    finally { $document.Dispose() }
}

function Get-DrillCostVariance {
    <#
    .SYNOPSIS
        The variance of the measured bandwidth charge against the estimate: { usd, percent }, or $null.

    .DESCRIPTION
        usd is the measured charge minus the estimate (positive: the drill cost more than predicted) and percent is that difference over the estimate times 100,
        rounded to two decimals away from zero, or $null when the estimate is zero (no division). The result is $null unless both values are known and in USD: a missing
        value is never read as 0, and a -Currency that is anything but exactly USD (letter case included) gives $null, so an amount in another currency is never compared.
        A negative value is not an amount and gives $null.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [AllowNull()][Nullable[decimal]]$EstimateUsd,
        [AllowNull()][Nullable[decimal]]$MeasuredBandwidthUsd,
        [AllowNull()][string]$Currency
    )

    if ($PSBoundParameters.ContainsKey('Currency') -and -not [string]::Equals($Currency, $script:UsdCurrency, [System.StringComparison]::Ordinal)) { return $null }
    if ($null -eq $EstimateUsd -or $null -eq $MeasuredBandwidthUsd -or $EstimateUsd -lt 0 -or $MeasuredBandwidthUsd -lt 0) { return $null }
    $difference = [decimal]$MeasuredBandwidthUsd - [decimal]$EstimateUsd
    $percent = $null
    if ([decimal]$EstimateUsd -ne 0) { $percent = [math]::Round($difference / [decimal]$EstimateUsd * 100, 2, [System.MidpointRounding]::AwayFromZero) }
    [pscustomobject][ordered]@{ usd = $difference; percent = $percent }
}

# ---- the budget gate ----

function Test-DrillBudget {
    <#
    .SYNOPSIS
        Whether the next drill of a schedule may start: { decision, reason }, decision allow, warn or block.

    .DESCRIPTION
        Pure. The order is: (1) no -BudgetUsd allows (no-budget); (2) a measured spend at or above the budget blocks
        (measured-at-budget) and wins over an unknown input; (3) an unknown spend warns (spend-unknown); (4) an unknown expected cost warns (expected-unknown);
        (5) the spend plus -PendingRuns times the expected cost plus one more drill above the budget blocks (projected-over-budget), otherwise allow
        (within-budget). -Mode warn turns every block into a warn and keeps the reason. $null means unknown for -MeasuredUsd and -ExpectedUsd and means
        no budget for -BudgetUsd; an unknown input is never a silent pass and never a silent block. Money is decimal, so a sum that equals the budget allows and one
        cent more blocks. A budget at or below zero, a negative amount or a count below zero is refused with ArgumentException, and a -Mode that is not exactly
        block or warn too.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [AllowNull()][Nullable[decimal]]$MeasuredUsd,
        [ValidateRange(0, 2147483647)][int]$PendingRuns = 0,
        [AllowNull()][Nullable[decimal]]$ExpectedUsd,
        [AllowNull()][Nullable[decimal]]$BudgetUsd,
        [string]$Mode = 'block'
    )

    if (-not ([string]::Equals($Mode, 'block', [System.StringComparison]::Ordinal) -or [string]::Equals($Mode, 'warn', [System.StringComparison]::Ordinal))) {
        throw [System.ArgumentException]::new('The mode must be exactly block or warn.', 'Mode')
    }
    if ($null -ne $BudgetUsd -and $BudgetUsd -le 0) { throw [System.ArgumentException]::new('A budget must be above 0 or absent.', 'BudgetUsd') }
    if ($null -ne $MeasuredUsd -and $MeasuredUsd -lt 0) { throw [System.ArgumentException]::new('The measured spend cannot be below 0.', 'MeasuredUsd') }
    if ($null -ne $ExpectedUsd -and $ExpectedUsd -lt 0) { throw [System.ArgumentException]::new('The expected cost cannot be below 0.', 'ExpectedUsd') }

    $decision = 'allow'
    $reason = 'no-budget'
    if ($null -ne $BudgetUsd) {
        if ($null -ne $MeasuredUsd -and [decimal]$MeasuredUsd -ge [decimal]$BudgetUsd) { $decision = 'block'; $reason = 'measured-at-budget' }
        elseif ($null -eq $MeasuredUsd) { $decision = 'warn'; $reason = 'spend-unknown' }
        elseif ($null -eq $ExpectedUsd) { $decision = 'warn'; $reason = 'expected-unknown' }
        elseif ([decimal]$MeasuredUsd + $PendingRuns * [decimal]$ExpectedUsd + [decimal]$ExpectedUsd -gt [decimal]$BudgetUsd) { $decision = 'block'; $reason = 'projected-over-budget' }
        else { $decision = 'allow'; $reason = 'within-budget' }
    }
    if ($decision -ceq 'block' -and $Mode -ceq 'warn') { $decision = 'warn' }
    [pscustomobject][ordered]@{ decision = $decision; reason = $reason }
}

# ---- the cost line ----

function ConvertTo-DrillEstimate {
    # The estimate of a line, as { usd, line } with a decimal, or $null when it is not a usable estimate: never invented, never repaired.
    [CmdletBinding()]
    param([AllowNull()][object]$Estimate)

    if ($null -eq $Estimate) { return $null }
    $usd = ConvertTo-DrillMoney -Value (Get-DrillMember -InputObject $Estimate -Name 'usd')
    if ($null -eq $usd -or $usd -lt 0) { return $null }
    $line = Get-DrillMember -InputObject $Estimate -Name 'line'
    [pscustomobject][ordered]@{ usd = $usd; line = $(if ($line -is [string] -and $line.Length -gt 0) { $line } else { $null }) }
}

function ConvertTo-DrillTagCoverage {
    # The tag coverage of a line, as { tagged, untagged } with whole numbers, or $null.
    [CmdletBinding()]
    param([AllowNull()][object]$TagCoverage)

    if ($null -eq $TagCoverage) { return $null }
    $tagged = Get-DrillMember -InputObject $TagCoverage -Name 'tagged'
    $untagged = Get-DrillMember -InputObject $TagCoverage -Name 'untagged'
    foreach ($value in @($tagged, $untagged)) {
        if ($null -eq $value -or $value -is [bool] -or $value -isnot [ValueType] -or -not ($value -is [int] -or $value -is [long] -or $value -is [int16] -or $value -is [byte]) -or $value -lt 0) { return $null }
    }
    [pscustomobject][ordered]@{ tagged = [long]$tagged; untagged = [long]$untagged }
}

function Get-DrillCostLine {
    <#
    .SYNOPSIS
        The cost line of one drill at one moment: pending, measured or unavailable.

    .DESCRIPTION
        A previous line that is measured is returned unchanged and nothing is read: a measured line is final and never downgraded. Before the end of the drill plus
        -LagHours (default 72) the state is pending, with nextCheckUtc at that boundary, and nothing is read. From the boundary on (exactly at it too) the cost is read
        with Get-DrillCost: rows give measured (with variance when the estimate and the bandwidth subtotal are known, both in USD), and every failure gives
        unavailable with the reason of Get-DrillCost and nextCheckUtc 24 hours after -NowUtc, so that the next reconcile retries. A pending or unavailable line carries no
        amount, no bandwidth subtotal and no currency.

        -TagCoverage ({tagged, untagged}, from Test-DrillTagCoverage) and -Estimate ({usd, line}, from Get-DrillEstimate) are passed through: the line holds them as
        given when they are valid and holds none otherwise. -ScheduleId is the schedule of the run, or nothing. The clock is -NowUtc (default: now), so that a test
        sets it.

        The output is a custom object with the members of drill-cost-line.schema.json in its order: runId, scheduleId, state, amount, bandwidthAmount, currency,
        reason, queryWindow, lagHours, nextCheckUtc, tagCoverage and, only when known, estimate and variance.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][pscustomobject]$Context,
        [Parameter(Mandatory)][string]$RunId,
        [AllowNull()][AllowEmptyString()][string]$ScheduleId,
        [Parameter(Mandatory)][string]$TwinRg,
        [Parameter(Mandatory)][datetime]$DrillStartUtc,
        [Parameter(Mandatory)][datetime]$DrillEndUtc,
        [datetime]$NowUtc = [datetime]::UtcNow,
        [ValidateRange(1, 720)][int]$LagHours = 72,
        [string]$BandwidthMeterCategory,
        [AllowNull()][object]$PreviousLine,
        [AllowNull()][object]$TagCoverage,
        [AllowNull()][object]$Estimate,
        [ValidateRange(0, 3600)][int]$RetryDelaySeconds = 15
    )

    Assert-DrillRunId -RunId $RunId
    Assert-DrillGroupName -TwinRg $TwinRg
    if (-not [string]::IsNullOrEmpty($ScheduleId) -and $ScheduleId -cnotmatch $script:ScheduleIdPattern) {
        throw [System.ArgumentException]::new('The schedule id must be 1 to 80 characters of letters, digits, dots, underscores and hyphens, starting with a letter or a digit.', 'ScheduleId')
    }
    if ($null -ne $PreviousLine -and [string]::Equals([string](Get-DrillMember -InputObject $PreviousLine -Name 'state'), 'measured', [System.StringComparison]::Ordinal)) { return $PreviousLine }

    $start = ConvertTo-DrillUtc -Value $DrillStartUtc -Name 'DrillStartUtc'
    $end = ConvertTo-DrillUtc -Value $DrillEndUtc -Name 'DrillEndUtc'
    $now = ConvertTo-DrillWholeSecond -Value (ConvertTo-DrillUtc -Value $NowUtc -Name 'NowUtc')
    $window = Get-DrillCostWindow -DrillStartUtc $start -DrillEndUtc $end
    $boundary = (ConvertTo-DrillWholeSecond -Value $end).AddHours($LagHours)
    $coverage = ConvertTo-DrillTagCoverage -TagCoverage $TagCoverage
    $known = ConvertTo-DrillEstimate -Estimate $Estimate

    $state = 'pending'
    $reason = $script:PendingReason
    $amount = $null
    $bandwidth = $null
    $currency = $null
    $next = ConvertTo-TagInstantText -Value $boundary
    if ($now -ge $boundary) {
        $splat = @{ Context = $Context; RunId = $RunId; TwinRg = $TwinRg; DrillStartUtc = $start; DrillEndUtc = $end; RetryDelaySeconds = $RetryDelaySeconds }
        if ($PSBoundParameters.ContainsKey('BandwidthMeterCategory')) { $splat['BandwidthMeterCategory'] = $BandwidthMeterCategory }
        $cost = Get-DrillCost @splat
        if ($cost.Outcome -ceq 'measured') {
            $state = 'measured'
            $reason = $null
            $amount = $cost.Amount
            $bandwidth = $cost.BandwidthAmount
            $currency = $cost.Currency
            $next = $null
        }
        else {
            $state = 'unavailable'
            $reason = $cost.Reason
            $next = ConvertTo-TagInstantText -Value $now.AddHours($script:RecheckHours)
        }
    }

    $line = [ordered]@{
        runId           = $RunId
        scheduleId      = $(if ([string]::IsNullOrEmpty($ScheduleId)) { $null } else { $ScheduleId })
        state           = $state
        amount          = $amount
        bandwidthAmount = $bandwidth
        currency        = $currency
        reason          = $reason
        queryWindow     = $window
        lagHours        = $LagHours
        nextCheckUtc    = $next
        tagCoverage     = $coverage
    }
    if ($null -ne $known) { $line['estimate'] = $known }
    if ($state -ceq 'measured' -and $null -ne $known -and $null -ne $bandwidth) {
        $variance = Get-DrillCostVariance -EstimateUsd $known.usd -MeasuredBandwidthUsd $bandwidth -Currency $currency
        if ($null -ne $variance) { $line['variance'] = $variance }
    }
    [pscustomobject]$line
}

# ---- the tag coverage (a gap is a finding and never a silent pass) ----

function Test-DrillWrapperFailure {
    # Whether an error is a failure of one of the scan foundation wrappers (a refused call, a failed call, a passed deadline) and not a mistake of the caller.
    [CmdletBinding()]
    [OutputType([bool])]
    param([Parameter(Mandatory)][System.Management.Automation.ErrorRecord]$ErrorRecord)

    $name = $ErrorRecord.Exception.GetType().Name
    $name -ceq 'ScanAzRestFailed' -or $name -ceq 'ScanDeadlineExceeded' -or $name -ceq 'ScanAzRestRefused'
}

function ConvertTo-DrillCount {
    # A count as a [long]: a whole number of 0 or more, from an integer type or a double that is whole; $null for anything else.
    [CmdletBinding()]
    param([AllowNull()][object]$Value)

    if ($Value -is [int] -or $Value -is [long] -or $Value -is [int16] -or $Value -is [byte]) {
        if ([long]$Value -ge 0) { return [long]$Value }
        return $null
    }
    if ($Value -is [double] -and [double]::IsFinite($Value) -and $Value -ge 0 -and $Value -lt 9007199254740992 -and [math]::Floor($Value) -eq $Value) { return [long]$Value }
    $null
}

function Test-DrillTagCoverage {
    <#
    .SYNOPSIS
        Counts the resources of a drill group that carry the run id as the tag drillId and those that do not: { tagged, untagged, reason }, or $null when it cannot be read.

    .DESCRIPTION
        One Resource Graph query over the resources of the group (a resource tag, never the tag of the group itself: Cost Management reads a tag only when it sits on the
        resource). A resource whose drillId is not exactly the run id counts as untagged. reason is tag-missing when any resource is untagged and $null
        otherwise. A read that fails (a refused call, a passed deadline, a truncated answer, an answer that is not one row of two counts) gives $null and never a count:
        an unknown coverage is not a clean one. The function reads and mutates nothing; the group name and the run id are checked before they are put into the query.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][pscustomobject]$Context,
        [Parameter(Mandatory)][string]$RunId,
        [Parameter(Mandatory)][string]$TwinRg
    )

    Assert-DrillRunId -RunId $RunId
    Assert-DrillGroupName -TwinRg $TwinRg
    $query = "resources | where resourceGroup =~ '$TwinRg' | summarize total = count(), tagged = countif(tostring(tags['drillId']) == '$RunId')"
    try { $answer = Invoke-ScanAzGraph -Context $Context -Query $query }
    catch {
        if (Test-DrillWrapperFailure -ErrorRecord $_) { return $null }
        throw
    }
    if ($answer.Truncated) { return $null }
    $rows = @($answer.Rows)
    if ($rows.Count -ne 1) { return $null }
    $total = ConvertTo-DrillCount -Value (Get-DrillMember -InputObject $rows[0] -Name 'total')
    $tagged = ConvertTo-DrillCount -Value (Get-DrillMember -InputObject $rows[0] -Name 'tagged')
    if ($null -eq $total -or $null -eq $tagged -or $tagged -gt $total) { return $null }
    $untagged = $total - $tagged
    [pscustomobject][ordered]@{ tagged = $tagged; untagged = $untagged; reason = $(if ($untagged -gt 0) { 'tag-missing' } else { $null }) }
}

# ---- the events that the jobs write and the reconcile job and the budget gate read back ----

$script:EventSchemaPath = Join-Path $PSScriptRoot '..' 'schema' 'lifecycle-event.schema.json'
$script:EventSchemaText = $null
$script:EventSchemaReady = $false

function Get-DrillEventSchemaText {
    [CmdletBinding()]
    [OutputType([string])]
    param()

    if ($null -eq $script:EventSchemaText) {
        if (-not (Test-Path -LiteralPath $script:EventSchemaPath -PathType Leaf)) { throw [System.IO.FileNotFoundException]::new('The lifecycle event schema is missing.', $script:EventSchemaPath) }
        $script:EventSchemaText = [System.IO.File]::ReadAllText($script:EventSchemaPath)
    }
    $script:EventSchemaText
}

function Assert-DrillEventSchemaUsable {
    # Test-Json answers True for every document when its schema cannot be parsed and the error is silenced, so the schema must refuse an empty object first.
    [CmdletBinding()]
    param()

    if ($script:EventSchemaReady) { return }
    if ((Test-Json -Json '{}' -Schema (Get-DrillEventSchemaText) -ErrorAction SilentlyContinue) -ne $false) {
        throw [System.InvalidOperationException]::new('The lifecycle event schema cannot judge a document: it did not refuse an empty object.')
    }
    $script:EventSchemaReady = $true
}

function Get-DrillJsonProperty {
    # A member of a JSON object, or $null when it is absent or null. The element is returned as it is.
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][System.Text.Json.JsonElement]$Element,
        [Parameter(Mandatory)][string]$Name
    )

    $found = [System.Text.Json.JsonElement]::new()
    if (-not $Element.TryGetProperty($Name, [ref]$found)) { return $null }
    if ($found.ValueKind -eq [System.Text.Json.JsonValueKind]::Null) { return $null }
    $found
}

function Get-DrillJsonText {
    [CmdletBinding()]
    param([Parameter(Mandatory)][System.Text.Json.JsonElement]$Element, [Parameter(Mandatory)][string]$Name)

    $member = Get-DrillJsonProperty -Element $Element -Name $Name
    if ($null -eq $member) { return $null }
    if ($member.ValueKind -ne [System.Text.Json.JsonValueKind]::String) { throw [System.FormatException]::new("The member $Name is not a text.") }
    $member.GetString()
}

function Get-DrillJsonNumber {
    [CmdletBinding()]
    param([Parameter(Mandatory)][System.Text.Json.JsonElement]$Element, [Parameter(Mandatory)][string]$Name)

    $member = Get-DrillJsonProperty -Element $Element -Name $Name
    if ($null -eq $member) { return $null }
    $number = [decimal]0
    if ($member.ValueKind -ne [System.Text.Json.JsonValueKind]::Number -or -not $member.TryGetDecimal([ref]$number)) { throw [System.FormatException]::new("The member $Name is not a number.") }
    $number
}

function Get-DrillJsonObject {
    [CmdletBinding()]
    param([Parameter(Mandatory)][System.Text.Json.JsonElement]$Element, [Parameter(Mandatory)][string]$Name)

    $member = Get-DrillJsonProperty -Element $Element -Name $Name
    if ($null -eq $member) { return $null }
    if ($member.ValueKind -ne [System.Text.Json.JsonValueKind]::Object) { throw [System.FormatException]::new("The member $Name is not an object.") }
    $member
}

function Get-DrillJsonCount {
    [CmdletBinding()]
    param([Parameter(Mandatory)][System.Text.Json.JsonElement]$Element, [Parameter(Mandatory)][string]$Name)

    $number = Get-DrillJsonNumber -Element $Element -Name $Name
    if ($null -eq $number) { return $null }
    $count = ConvertTo-DrillCount -Value ([double]$number)
    if ($null -eq $count) { throw [System.FormatException]::new("The member $Name is not a count.") }
    $count
}

function ConvertFrom-DrillCostElement {
    # A drill.cost event as a cost line (the members of drill-cost-line.schema.json). A member of the wrong kind, a time that is not a real instant and a missing query
    # window throw FormatException; the caller then treats the event as one that it cannot read.
    [CmdletBinding()]
    param([Parameter(Mandatory)][System.Text.Json.JsonElement]$Root)

    $runId = Get-DrillJsonText -Element $Root -Name 'runId'
    $state = Get-DrillJsonText -Element $Root -Name 'state'
    $window = Get-DrillJsonObject -Element $Root -Name 'queryWindow'
    if ($null -eq $runId -or $null -eq $state -or $null -eq $window) { throw [System.FormatException]::new('A cost event needs a run id, a state and a query window.') }
    $from = ConvertTo-TagInstantText -Value (Get-DrillJsonText -Element $window -Name 'fromUtc')
    $to = ConvertTo-TagInstantText -Value (Get-DrillJsonText -Element $window -Name 'toUtc')
    if ($null -eq $from -or $null -eq $to) { throw [System.FormatException]::new('The query window of a cost event is not a pair of instants.') }
    $next = Get-DrillJsonText -Element $Root -Name 'nextCheckUtc'
    if ($null -ne $next) {
        $next = ConvertTo-TagInstantText -Value $next
        if ($null -eq $next) { throw [System.FormatException]::new('The time of the next check is not an instant.') }
    }
    $lag = Get-DrillJsonCount -Element $Root -Name 'lagHours'
    $coverage = $null
    $coverageElement = Get-DrillJsonObject -Element $Root -Name 'tagCoverage'
    if ($null -ne $coverageElement) {
        $coverage = [pscustomobject][ordered]@{ tagged = (Get-DrillJsonCount -Element $coverageElement -Name 'tagged'); untagged = (Get-DrillJsonCount -Element $coverageElement -Name 'untagged') }
        if ($null -eq $coverage.tagged -or $null -eq $coverage.untagged) { throw [System.FormatException]::new('The tag coverage of a cost event is not a pair of counts.') }
    }
    $line = [ordered]@{
        runId           = $runId
        scheduleId      = (Get-DrillJsonText -Element $Root -Name 'scheduleId')
        state           = $state
        amount          = (Get-DrillJsonNumber -Element $Root -Name 'amount')
        bandwidthAmount = (Get-DrillJsonNumber -Element $Root -Name 'bandwidthAmount')
        currency        = (Get-DrillJsonText -Element $Root -Name 'currency')
        reason          = (Get-DrillJsonText -Element $Root -Name 'reason')
        queryWindow     = [pscustomobject][ordered]@{ fromUtc = $from; toUtc = $to }
        lagHours        = $(if ($null -eq $lag) { $null } else { [int]$lag })
        nextCheckUtc    = $next
        tagCoverage     = $coverage
    }
    $estimateElement = Get-DrillJsonObject -Element $Root -Name 'estimate'
    if ($null -ne $estimateElement) {
        $usd = Get-DrillJsonNumber -Element $estimateElement -Name 'usd'
        if ($null -eq $usd) { throw [System.FormatException]::new('The estimate of a cost event has no amount.') }
        $line['estimate'] = [pscustomobject][ordered]@{ usd = $usd; line = (Get-DrillJsonText -Element $estimateElement -Name 'line') }
    }
    $varianceElement = Get-DrillJsonObject -Element $Root -Name 'variance'
    if ($null -ne $varianceElement) {
        $usd = Get-DrillJsonNumber -Element $varianceElement -Name 'usd'
        if ($null -eq $usd) { throw [System.FormatException]::new('The variance of a cost event has no amount.') }
        $line['variance'] = [pscustomobject][ordered]@{ usd = $usd; percent = (Get-DrillJsonNumber -Element $varianceElement -Name 'percent') }
    }
    [pscustomobject]$line
}

function ConvertFrom-DrillEventText {
    # One line of Log_s as an event: { Type, EventUtc, EventTime, RunId, ScheduleId } and, for drill.completed, { Overall, DurationSeconds } and, for drill.cost, { Line }.
    # The text is judged by the event schema first, as text (Test-Json), and then read with System.Text.Json, so that no timestamp is turned into a date on the way.
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Text,
        [Parameter(Mandatory)][string]$EventUtc,
        [Parameter(Mandatory)][datetime]$EventTime
    )

    Assert-DrillEventSchemaUsable
    if ((Test-Json -Json $Text -Schema (Get-DrillEventSchemaText) -ErrorAction SilentlyContinue) -ne $true) { return $null }
    $document = $null
    try { $document = [System.Text.Json.JsonDocument]::Parse($Text) }
    catch [System.Text.Json.JsonException] { return $null }
    try {
        $root = $document.RootElement
        $type = Get-DrillJsonText -Element $root -Name 'type'
        $entry = [ordered]@{ Type = $type; EventUtc = $EventUtc; EventTime = $EventTime; RunId = (Get-DrillJsonText -Element $root -Name 'runId'); ScheduleId = (Get-DrillJsonText -Element $root -Name 'scheduleId') }
        if ([string]::Equals($type, 'drill.completed', [System.StringComparison]::Ordinal)) {
            $entry['Overall'] = Get-DrillJsonText -Element $root -Name 'overall'
            $entry['DurationSeconds'] = Get-DrillJsonNumber -Element $root -Name 'durationSeconds'
        }
        elseif ([string]::Equals($type, 'drill.cost', [System.StringComparison]::Ordinal)) {
            $entry['Line'] = ConvertFrom-DrillCostElement -Root $root
        }
        [pscustomobject]$entry
    }
    catch [System.FormatException] { $null }
    finally { $document.Dispose() }
}

function Read-DrillLogEvent {
    <#
    .SYNOPSIS
        The lifecycle events of the rows of a Log Analytics answer: { Event[], Invalid }.

    .DESCRIPTION
        A row has Log_s (the line that a job wrote) and EventUtc (the time of the log row, binned to the second). An event is read only when its row time is a real instant
        (ConvertTo-TagInstantText: a DateTime of kind Utc and whole seconds, or the text of that form; anything else is refused), the line passes
        lifecycle-event.schema.json as text, and its members are of the kinds that the cost line has; every other row is counted in Invalid and never repaired. The members are
        read with System.Text.Json, so a timestamp inside a line is the text that was written. An event of the type drill.completed has Overall and DurationSeconds, one of
        the type drill.cost has Line, and any other type has the envelope members only.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Row)

    $events = [System.Collections.Generic.List[object]]::new()
    $invalid = 0
    foreach ($logRow in $Row) {
        $text = Get-DrillMember -InputObject $logRow -Name 'Log_s'
        $time = Get-DrillMember -InputObject $logRow -Name 'EventUtc'
        $timeText = ConvertTo-TagInstantText -Value $time
        if ($text -isnot [string] -or $text.Length -eq 0 -or $null -eq $timeText) { $invalid++; continue }
        $entry = ConvertFrom-DrillEventText -Text $text -EventUtc $timeText -EventTime (ConvertTo-DrillWholeSecond -Value (ConvertTo-DrillUtc -Value ([datetime]$time) -Name 'EventUtc'))
        if ($null -eq $entry) { $invalid++; continue }
        $events.Add($entry)
    }
    [pscustomobject][ordered]@{ Event = $events.ToArray(); Invalid = $invalid }
}

function Get-DrillEventQuery {
    <#
    .SYNOPSIS
        The KQL that selects lifecycle events from ContainerAppConsoleLogs_CL by the schema marker, the event type and, for a cost event, the schedule.

    .DESCRIPTION
        No job filter: the console table has no job column that anything has read yet, and no seam for one. Each type must be an
        event type of the schema and a schedule id must be one that a lifecycle event can carry, so that nothing else reaches the text. The row time is binned to the second,
        which is the form that ConvertTo-TagInstantText reads. The reads of a job that picks a line are strict anyway: the query is a filter and not a judge.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)][string[]]$Type,
        [string]$ScheduleId
    )

    $known = @(Get-LifecycleEventType)
    foreach ($name in $Type) {
        if ($name -cnotin $known) { throw [System.ArgumentException]::new('Each type must be an event type of the lifecycle schema.', 'Type') }
    }
    if ($PSBoundParameters.ContainsKey('ScheduleId') -and $ScheduleId -cnotmatch $script:ScheduleIdPattern) {
        throw [System.ArgumentException]::new('The schedule id must be 1 to 80 characters of letters, digits, dots, underscores and hyphens, starting with a letter or a digit.', 'ScheduleId')
    }
    $quote = "'"
    $member = '"'
    $typeTest = (@($Type | ForEach-Object { 'Log_s contains ' + $quote + $member + 'type' + $member + ':' + $member + $_ + $member + $quote }) -join ' or ')
    $lines = [System.Collections.Generic.List[string]]::new()
    $lines.Add($script:ConsoleLogTable)
    $lines.Add('| where Log_s startswith ' + $quote + (Get-LifecycleEventMarker) + $quote)
    $lines.Add('| where ' + $typeTest)
    if ($PSBoundParameters.ContainsKey('ScheduleId')) { $lines.Add('| where Log_s contains ' + $quote + $member + 'scheduleId' + $member + ':' + $member + $ScheduleId + $member + $quote) }
    $lines.Add('| project EventUtc = bin(TimeGenerated, 1s), Log_s')
    $lines.Add('| order by EventUtc asc')
    $lines -join "`n"
}

# ---- the schedule spend ----

function Get-DrillMedian {
    # The median of up to three decimals: the middle value of three, the mean of two, the one value of one; $null for none.
    [CmdletBinding()]
    param([Parameter(Mandatory)][AllowEmptyCollection()][decimal[]]$Value)

    $sorted = @($Value | Sort-Object)
    if ($sorted.Count -eq 0) { return $null }
    if ($sorted.Count -eq 1) { return $sorted[0] }
    if ($sorted.Count -eq 2) { return ($sorted[0] + $sorted[1]) / 2 }
    $sorted[1]
}

function Get-ScheduleSpendSummary {
    <#
    .SYNOPSIS
        What the cost events of one schedule say about one calendar month: { spendUsd, spendReason, measuredRuns, pendingRuns, expectedUsd }.

    .DESCRIPTION
        Pure. -CostEvent are events of the type drill.cost of ONE schedule (each { EventUtc, Line }, as Read-DrillLogEvent gives them), in any order. A run is the events that
        share a run id. A run belongs to the month of the first day of its query window, which is the day of the start of the drill, so a drill that ends in the next month is
        still the month of its start. spendUsd is the sum of the amounts of the runs of the month whose line is measured, once for each run (a run that was measured twice counts
        once); it is 0 when none is measured, and $null (unknown) with spendReason currency-not-usd when a measured line of the month is in another currency (never converted) or
        unreadable when a measured line has no amount or no currency. pendingRuns counts the runs of the month that have no measured line and whose latest line is pending or
        unavailable: a run whose last read failed is a drill whose cost is still to come, and a gate that read a failed read as a free drill would pass what it must not. spendUsd is unchanged by it: an unavailable run has no amount and is given no guess. expectedUsd is the median of the amounts of the last three
        measured runs of the schedule (the latest first days of
        their query windows, in every month; one or two runs give the median of what there is, none give $null), or $null when one of those is not in USD or has no amount.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][AllowEmptyCollection()][object[]]$CostEvent,
        [Parameter(Mandatory)][datetime]$MonthStartUtc
    )

    $month = ConvertTo-DrillUtc -Value $MonthStartUtc -Name 'MonthStartUtc'
    $monthKey = $month.ToString('yyyy-MM', [System.Globalization.CultureInfo]::InvariantCulture)
    $byRun = [System.Collections.Generic.Dictionary[string, System.Collections.Generic.List[object]]]::new([System.StringComparer]::Ordinal)
    foreach ($entry in $CostEvent) {
        $line = Get-DrillMember -InputObject $entry -Name 'Line'
        $runId = [string](Get-DrillMember -InputObject $line -Name 'runId')
        if ($runId.Length -eq 0) { continue }
        if (-not $byRun.ContainsKey($runId)) { $byRun[$runId] = [System.Collections.Generic.List[object]]::new() }
        $byRun[$runId].Add($entry)
    }

    $monthMeasured = [System.Collections.Generic.List[object]]::new()
    $allMeasured = [System.Collections.Generic.List[object]]::new()
    $pending = 0
    foreach ($runId in $byRun.Keys) {
        $sorted = @($byRun[$runId] | Sort-Object -Property EventUtc -Stable)
        $measured = $null
        foreach ($entry in $sorted) { if ($null -eq $measured -and [string]::Equals([string]$entry.Line.state, 'measured', [System.StringComparison]::Ordinal)) { $measured = $entry } }
        $basis = if ($null -ne $measured) { $measured } else { $sorted[$sorted.Count - 1] }
        $from = [string](Get-DrillMember -InputObject (Get-DrillMember -InputObject $basis.Line -Name 'queryWindow') -Name 'fromUtc')
        $inMonth = $from.StartsWith($monthKey, [System.StringComparison]::Ordinal)
        if ($null -ne $measured) {
            $record = [pscustomobject][ordered]@{ RunId = $runId; From = $from; Amount = (ConvertTo-DrillMoney -Value $measured.Line.amount); Currency = $measured.Line.currency }
            $allMeasured.Add($record)
            if ($inMonth) { $monthMeasured.Add($record) }
        }
        elseif ($inMonth -and [string]$basis.Line.state -cin $script:CostToComeState) { $pending++ }
    }

    $spend = [decimal]0
    $spendReason = $null
    foreach ($record in $monthMeasured) {
        if ($null -eq $record.Amount -or $record.Currency -isnot [string] -or $record.Currency.Length -eq 0) { $spendReason = 'unreadable'; break }
        if (-not [string]::Equals($record.Currency, $script:UsdCurrency, [System.StringComparison]::Ordinal)) { $spendReason = 'currency-not-usd' }
        else { $spend += $record.Amount }
    }

    # The last three measured runs of the schedule: the latest first days of their windows, a tie by the run id (descending).
    $latest = @($allMeasured | Sort-Object -Property @{ Expression = { $_.From }; Descending = $true }, @{ Expression = { $_.RunId }; Descending = $true } | Select-Object -First 3)
    $expected = $null
    $usable = $latest.Count -gt 0
    foreach ($record in $latest) { if ($null -eq $record.Amount -or $record.Currency -isnot [string] -or -not [string]::Equals($record.Currency, $script:UsdCurrency, [System.StringComparison]::Ordinal)) { $usable = $false } }
    if ($usable) { $expected = Get-DrillMedian -Value ([decimal[]]@($latest | ForEach-Object { $_.Amount })) }

    [pscustomobject][ordered]@{
        spendUsd     = $(if ($null -eq $spendReason) { $spend } else { $null })
        spendReason  = $spendReason
        measuredRuns = $monthMeasured.Count
        pendingRuns  = $pending
        expectedUsd  = $expected
    }
}

function Get-ScheduleSpendMonthToDate {
    <#
    .SYNOPSIS
        The month-to-date spend of one schedule and what the budget gate needs besides it: { spendUsd, spendReason, measuredRuns, pendingRuns, expectedUsd }.

    .DESCRIPTION
        Reads the drill.cost events of the schedule from the console logs through Invoke-ScanLogQuery (the marker, the type and the schedule id, no job column, no Cost Management
        query), from the first day of the month of -MonthStartUtc or 90 days back, whichever is earlier (the expected cost needs the last three measured runs, which may be in an
        earlier month), and keeps only the events whose own schedule id is the one asked for (the filter of the query is not trusted: one schedule's spend never holds another's).
        The summary is Get-ScheduleSpendSummary's. Anything that makes the spend unknown gives spendUsd $null with a spendReason, so that Test-DrillBudget warns and never passes
        or blocks in silence: a read that failed (read-failed), a table that is not there (table-missing), a partial answer (partial-read) and a line that cannot be read
        (unreadable-event). A mistake of the caller (an argument) is thrown. Feed spendUsd, pendingRuns and expectedUsd to Test-DrillBudget as -MeasuredUsd, -PendingRuns and -ExpectedUsd.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][pscustomobject]$Context,
        [Parameter(Mandatory)][string]$ScheduleId,
        [Parameter(Mandatory)][datetime]$MonthStartUtc,
        [datetime]$NowUtc = [datetime]::UtcNow
    )

    if ($ScheduleId -cnotmatch $script:ScheduleIdPattern) {
        throw [System.ArgumentException]::new('The schedule id must be 1 to 80 characters of letters, digits, dots, underscores and hyphens, starting with a letter or a digit.', 'ScheduleId')
    }
    $month = ConvertTo-DrillUtc -Value $MonthStartUtc -Name 'MonthStartUtc'
    $now = ConvertTo-DrillWholeSecond -Value (ConvertTo-DrillUtc -Value $NowUtc -Name 'NowUtc')
    $first = [datetime]::new($month.Year, $month.Month, 1, 0, 0, 0, [System.DateTimeKind]::Utc)
    $horizon = $now.AddDays(-90)
    $since = if ($first -lt $horizon) { $first } else { $horizon }
    $timespan = (ConvertTo-TagInstantText -Value $since) + '/' + (ConvertTo-TagInstantText -Value $now)
    $unknown = {
        param([string]$Reason)
        [pscustomobject][ordered]@{ spendUsd = $null; spendReason = $Reason; measuredRuns = 0; pendingRuns = 0; expectedUsd = $null }
    }
    try { $answer = Invoke-ScanLogQuery -Context $Context -Query (Get-DrillEventQuery -Type 'drill.cost' -ScheduleId $ScheduleId) -Timespan $timespan -TableName $script:ConsoleLogTable }
    catch {
        if ($_.FullyQualifiedErrorId -ceq 'TableNotFound') { return (& $unknown 'table-missing') }
        if (Test-DrillWrapperFailure -ErrorRecord $_) { return (& $unknown 'read-failed') }
        throw
    }
    if ($answer.Partial) { return (& $unknown 'partial-read') }
    $read = Read-DrillLogEvent -Row @($answer.Rows)
    if ($read.Invalid -gt 0) { return (& $unknown 'unreadable-event') }
    $own = @($read.Event | Where-Object {
            [string]::Equals($_.Type, 'drill.cost', [System.StringComparison]::Ordinal) -and
            [string]::Equals([string]$_.Line.scheduleId, $ScheduleId, [System.StringComparison]::Ordinal)
        })
    Get-ScheduleSpendSummary -CostEvent $own -MonthStartUtc $month
}

# ---- the drill.cost event ----

function ConvertTo-DrillCostEventField {
    <#
    .SYNOPSIS
        The members of the drill.cost event that carries a cost line: runId, scheduleId (only when the line has one), state and the members of Get-DrillCostEventMember.
    #>
    [CmdletBinding()]
    [OutputType([System.Collections.Specialized.OrderedDictionary])]
    param([Parameter(Mandatory)][object]$Line)

    $field = [ordered]@{}
    $field['runId'] = [string](Get-DrillMember -InputObject $Line -Name 'runId')
    $schedule = Get-DrillMember -InputObject $Line -Name 'scheduleId'
    if ($schedule -is [string] -and $schedule.Length -gt 0) { $field['scheduleId'] = $schedule }
    $field['state'] = [string](Get-DrillMember -InputObject $Line -Name 'state')
    foreach ($name in $script:CostEventMember) {
        if ([string]::Equals($name, 'scheduleId', [System.StringComparison]::Ordinal)) { continue }
        $value = Get-DrillMember -InputObject $Line -Name $name
        if ($null -eq $value -and ($name -ceq 'estimate' -or $name -ceq 'variance')) { continue }
        $field[$name] = $value
    }
    $field
}

function Write-DrillCostEvent {
    <#
    .SYNOPSIS
        Writes one drill.cost event for a cost line to standard output (or to -Sink, which a test sets): one line, under 2,048 bytes, info for a pending or measured line and
        warning for an unavailable one.

    .DESCRIPTION
        The line is built and checked by New-LifecycleEvent (the event schema, the size limit, the redaction of anything shaped like a token); an invalid event writes nothing.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][object]$Line,
        [scriptblock]$Sink
    )

    $severity = if ([string]::Equals([string](Get-DrillMember -InputObject $Line -Name 'state'), 'unavailable', [System.StringComparison]::Ordinal)) { 'warning' } else { 'info' }
    $field = ConvertTo-DrillCostEventField -Line $Line
    if ($PSBoundParameters.ContainsKey('Sink')) { Write-LifecycleEvent -Type 'drill.cost' -Severity $severity -Field $field -Sink $Sink }
    else { Write-LifecycleEvent -Type 'drill.cost' -Severity $severity -Field $field }
}

# ---- the reconcile pass ----

function Invoke-DrillCostReconcilePass {
    <#
    .SYNOPSIS
        One tick of the daily cost job: reads the drill.completed and drill.cost events of the last 30 days, reads the cost again for the runs that are due, and emits one drill.cost
        event for each of them. It returns what it did.

    .DESCRIPTION
        A run is due when its drill.completed event is in the window, none of its cost events is measured (a measured run is final and skipped), the end of the drill plus
        -LagHours has passed, and, when its latest cost event is an unavailable one (a read that failed; a pending line is only the note that nothing was read yet), that event
        is at least 24 hours old and not earlier than its own nextCheckUtc. At most -MaxRun (20, the cap per tick)
        due runs are read, the oldest first, one at a time (one query in flight) with a pause of -PaceSeconds (default 15; 0 in tests) between two
        cost queries; the rest wait for the next tick. The end of a drill is the time of its drill.completed row and its start that time minus durationSeconds. The twin group is the
        one that Get-DrillTwinGroupName gives for the run id (the marker group of a scheduled drill). Each line is built by Get-DrillCostLine with the previous line, the tag coverage
        and the estimate of the run's FIRST cost event passed through (the estimate is copied from it) and is given to -Emit (default: Write-DrillCostEvent). The pass
        writes no tag and reads nothing but the logs and Cost Management. A run that fails is counted in Failed and never stops the others; a table that is not there is an empty read.

        The result has Runs, Measured (skipped: final), NotDue, NoCompleted, Due, Queried, Emitted, Deferred (due, past the cap), Failed, Invalid (rows that could not be read),
        Partial (the log answer was partial), TableMissing and Line (the lines that were built, in order).
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][pscustomobject]$Context,
        [datetime]$NowUtc = [datetime]::UtcNow,
        [ValidateRange(1, 720)][int]$LagHours = 72,
        [string]$BandwidthMeterCategory,
        [ValidateRange(0, 600)][int]$PaceSeconds = 15,
        [ValidateRange(1, 20)][int]$MaxRun = 20,
        [ValidateRange(0, 3600)][int]$RetryDelaySeconds = 15,
        [scriptblock]$Emit
    )

    $now = ConvertTo-DrillWholeSecond -Value (ConvertTo-DrillUtc -Value $NowUtc -Name 'NowUtc')
    $nowText = ConvertTo-TagInstantText -Value $now
    $summary = [ordered]@{ Runs = 0; Measured = 0; NotDue = 0; NoCompleted = 0; Due = 0; Queried = 0; Emitted = 0; Deferred = 0; Failed = 0; Invalid = 0; Partial = $false; TableMissing = $false; Line = @() }
    $lines = [System.Collections.Generic.List[object]]::new()

    try { $answer = Invoke-ScanLogQuery -Context $Context -Query (Get-DrillEventQuery -Type 'drill.completed', 'drill.cost') -Timespan ('P' + $script:LookbackDays + 'D') -TableName $script:ConsoleLogTable }
    catch {
        if ($_.FullyQualifiedErrorId -ceq 'TableNotFound') { $summary['TableMissing'] = $true; return [pscustomobject]$summary }
        throw
    }
    $summary['Partial'] = [bool]$answer.Partial
    $read = Read-DrillLogEvent -Row @($answer.Rows)
    $summary['Invalid'] = $read.Invalid

    $completed = [System.Collections.Generic.Dictionary[string, object]]::new([System.StringComparer]::Ordinal)
    $costs = [System.Collections.Generic.Dictionary[string, System.Collections.Generic.List[object]]]::new([System.StringComparer]::Ordinal)
    foreach ($entry in $read.Event) {
        if ([string]::Equals($entry.Type, 'drill.completed', [System.StringComparison]::Ordinal)) {
            if (-not $completed.ContainsKey($entry.RunId) -or $entry.EventTime -ge $completed[$entry.RunId].EventTime) { $completed[$entry.RunId] = $entry }
        }
        elseif ([string]::Equals($entry.Type, 'drill.cost', [System.StringComparison]::Ordinal)) {
            if (-not $costs.ContainsKey($entry.RunId)) { $costs[$entry.RunId] = [System.Collections.Generic.List[object]]::new() }
            $costs[$entry.RunId].Add($entry)
        }
    }

    $due = [System.Collections.Generic.List[object]]::new()
    $runIds = [System.Collections.Generic.SortedSet[string]]::new([System.StringComparer]::Ordinal)
    foreach ($key in $completed.Keys) { [void]$runIds.Add($key) }
    foreach ($key in $costs.Keys) { [void]$runIds.Add($key) }
    foreach ($runId in $runIds) {
        $summary['Runs']++
        if (-not $completed.ContainsKey($runId)) { $summary['NoCompleted']++; continue }
        $history = @(if ($costs.ContainsKey($runId)) { $costs[$runId] | Sort-Object -Property EventUtc -Stable })
        if (@($history | Where-Object { [string]::Equals([string]$_.Line.state, 'measured', [System.StringComparison]::Ordinal) }).Count -gt 0) { $summary['Measured']++; continue }
        $finished = $completed[$runId]
        $end = $finished.EventTime
        if ($now -lt $end.AddHours($LagHours)) { $summary['NotDue']++; continue }
        if ($history.Count -gt 0) {
            # Only a read that failed makes the run wait: a pending line is the driver's note that nothing was read yet (its time is the boundary of the lag that the driver had).
            $latest = $history[$history.Count - 1]
            if ([string]::Equals([string]$latest.Line.state, 'unavailable', [System.StringComparison]::Ordinal)) {
                $next = $latest.Line.nextCheckUtc
                if (($null -ne $next -and [string]::CompareOrdinal($nowText, [string]$next) -lt 0) -or ($now - $latest.EventTime) -lt [System.TimeSpan]::FromHours($script:RecheckHours)) { $summary['NotDue']++; continue }
            }
        }
        $due.Add([pscustomobject]@{ RunId = $runId; End = $end; Completed = $finished; History = $history })
    }
    $summary['Due'] = $due.Count
    $ordered = @($due | Sort-Object -Property @{ Expression = { $_.End } }, @{ Expression = { $_.RunId } })
    $selected = @($ordered | Select-Object -First $MaxRun)
    $summary['Deferred'] = $ordered.Count - $selected.Count

    $queried = $false
    foreach ($run in $selected) {
        $first = if ($run.History.Count -gt 0) { $run.History[0] } else { $null }
        $previous = if ($run.History.Count -gt 0) { $run.History[$run.History.Count - 1].Line } else { $null }
        $schedule = $run.Completed.ScheduleId
        if ([string]::IsNullOrEmpty($schedule) -and $null -ne $first) { $schedule = $first.Line.scheduleId }
        try {
            $start = $run.End.AddSeconds(-[double]$run.Completed.DurationSeconds)
            $arguments = @{
                Context           = $Context
                RunId             = $run.RunId
                ScheduleId        = $schedule
                TwinRg            = Get-DrillTwinGroupName -RunId $run.RunId
                DrillStartUtc     = $start
                DrillEndUtc       = $run.End
                NowUtc            = $now
                LagHours          = $LagHours
                RetryDelaySeconds = $RetryDelaySeconds
                PreviousLine      = $previous
                TagCoverage       = $(if ($null -ne $first) { $first.Line.tagCoverage } else { $null })
                Estimate          = $(if ($null -ne $first -and $first.Line.PSObject.Properties['estimate']) { $first.Line.estimate } else { $null })
            }
            if ($PSBoundParameters.ContainsKey('BandwidthMeterCategory') -and -not [string]::IsNullOrEmpty($BandwidthMeterCategory)) { $arguments['BandwidthMeterCategory'] = $BandwidthMeterCategory }
            if ($queried -and $PaceSeconds -gt 0) { Wait-DrillCostPause -Seconds $PaceSeconds }
            $queried = $true
            $summary['Queried']++
            $line = Get-DrillCostLine @arguments
            $lines.Add($line)
            if ($PSBoundParameters.ContainsKey('Emit')) { & $Emit $line } else { Write-DrillCostEvent -Line $line }
            $summary['Emitted']++
        }
        catch {
            $summary['Failed']++
        }
    }
    $summary['Line'] = $lines.ToArray()
    [pscustomobject]$summary
}

# ---- the stage-module result ----

function ConvertTo-DrillCostResult {
    <#
    .SYNOPSIS
        The stage-module result of one cost line: what the module drill-cost returns.

    .DESCRIPTION
        A measured line in USD gives cost.measuredUsd equal to its amount. A measured line in any other currency gives no measuredUsd (an amount is never relabelled or converted; it
        stays in the line), coverage partial with the reason currency-not-usd. A pending line is partial with the reason cost-pending (no run inspected yet) and an unavailable line is
        unavailable with its reason (no-usage-found, cost-throttled, role or engine-error); neither carries a measuredUsd. cost.estimatedUsd is the estimate of the line when it has one;
        meteredUnits and unit are never set. A line with untagged resources adds one finding (id drill-cost-tag-gap, category configuration, severity medium, the counts and nothing else), and a measured USD
        line with such a gap is partial with the reason tag-missing (a pending or unavailable line keeps its own reason and shows the gap in the finding), so a gap is never a silent pass. A line whose tag coverage is not known (none, or one that cannot be read) adds one finding with the id tag-coverage-unknown, category configuration and severity low,
        which names no resource and no run: it is no reason and never tag-missing, it changes no state, and the line keeps tagCoverage $null, so that nobody reads no finding as covered. The findings of the coverage are built in the one block at the end of the function. Every result is built by New-StageModuleResult, so it passes
        Test-StageModuleResult; the reasons no-usage-found and cost-throttled are the drill-lifecycle group's own and each draws
        exactly one registry warning there. The scope of a run is { unit run, total 1 }; the scope of a tag gap counts resources.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][object]$Line,
        [datetime]$StartedAt = [datetime]::UtcNow,
        [datetime]$CompletedAt = [datetime]::UtcNow
    )

    $state = [string](Get-DrillMember -InputObject $Line -Name 'state')
    if ($state -cnotin @('pending', 'measured', 'unavailable')) { throw [System.ArgumentException]::new('The state of the line must be pending, measured or unavailable.', 'Line') }
    $coverage = ConvertTo-DrillTagCoverage -TagCoverage (Get-DrillMember -InputObject $Line -Name 'tagCoverage')
    $estimate = ConvertTo-DrillEstimate -Estimate (Get-DrillMember -InputObject $Line -Name 'estimate')
    $gap = $null -ne $coverage -and $coverage.untagged -gt 0
    $run = @{ unit = 'run'; total = 1; inspected = 1; skipped = 0; timedOut = 0; failed = 0 }
    $arguments = @{ Stage = 'score'; ModuleId = 'drill-cost'; ModuleClass = 'cost-reporter'; Maturity = 'ga'; ModuleVersion = '1.0.0'; StartedAt = $StartedAt; CompletedAt = $CompletedAt }

    if ($state -ceq 'pending') {
        $arguments['CoverageState'] = 'partial'
        $arguments['Reason'] = $script:PendingReason
        $arguments['Scope'] = @{ unit = 'run'; total = 1; inspected = 0; skipped = 0; timedOut = 0; failed = 0 }
    }
    elseif ($state -ceq 'unavailable') {
        $reason = [string](Get-DrillMember -InputObject $Line -Name 'reason')
        if ($reason -cnotin $script:UnavailableReason) { throw [System.ArgumentException]::new('An unavailable line needs one of the reasons of the cost reader.', 'Line') }
        $arguments['CoverageState'] = 'unavailable'
        $arguments['Reason'] = $reason
    }
    else {
        $amount = ConvertTo-DrillMoney -Value (Get-DrillMember -InputObject $Line -Name 'amount')
        $currency = Get-DrillMember -InputObject $Line -Name 'currency'
        if ($null -eq $amount -or $amount -lt 0 -or $currency -isnot [string] -or $currency.Length -eq 0) { throw [System.ArgumentException]::new('A measured line needs an amount and a currency.', 'Line') }
        if (-not [string]::Equals($currency, $script:UsdCurrency, [System.StringComparison]::Ordinal)) {
            $arguments['CoverageState'] = 'partial'
            $arguments['Reason'] = 'currency-not-usd'
            $arguments['Scope'] = $run
        }
        else {
            $arguments['MeasuredUsd'] = [double]$amount
            if ($gap) {
                $arguments['CoverageState'] = 'partial'
                $arguments['Reason'] = 'tag-missing'
                $arguments['Scope'] = @{ unit = 'resource'; total = ($coverage.tagged + $coverage.untagged); inspected = $coverage.tagged; skipped = 0; timedOut = 0; failed = 0 }
            }
            else {
                $arguments['CoverageState'] = 'complete'
                $arguments['Scope'] = $run
            }
        }
    }
    if ($null -ne $estimate) { $arguments['EstimatedUsd'] = [double]$estimate.usd }
    # The findings of the tag coverage, in this one place: a gap names the counts, a coverage that is not known names nothing (no resource, no run), and a known clean one has none.
    if ($null -eq $coverage) {
        $arguments['Finding'] = @(@{ id = 'tag-coverage-unknown'; severity = 'low'; category = 'configuration'; title = 'Run-id tag coverage of the drill group could not be read' })
    }
    elseif ($gap) {
        $arguments['Finding'] = @(@{ id = 'drill-cost-tag-gap'; severity = 'medium'; category = 'configuration'; title = ('Run-id tag missing on ' + $coverage.untagged + ' of ' + ($coverage.tagged + $coverage.untagged) + ' resources in the drill group') })
    }
    New-StageModuleResult @arguments
}

Export-ModuleMember -Function Get-DrillCostDefault, Get-DrillCostEventMember, Get-DrillCostWindow, New-DrillCostQueryBody, Get-DrillCost, Get-DrillEstimate,
    Get-DrillCostVariance, Test-DrillBudget, Get-DrillCostLine, Test-DrillTagCoverage, Get-DrillEventQuery, Read-DrillLogEvent, Get-ScheduleSpendSummary,
    Get-ScheduleSpendMonthToDate, ConvertTo-DrillCostEventField, Write-DrillCostEvent, Invoke-DrillCostReconcilePass, ConvertTo-DrillCostResult
