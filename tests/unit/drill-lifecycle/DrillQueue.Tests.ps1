#Requires -Version 7.4

# The drill queue, DrillQueue.psm1, the queue of the dispatcher Invoke-DrillScheduler.ps1, and the drill-queue stage module with its descriptor.
#
# What this file pins:
#   - Get-DrillAdmission (pure, no clock): FIFO by window start with a total order for ties, the per-customer and the global limit (each at its limit minus one, at it and above it), customers
#     served in rounds so that three windows of one customer never starve the single window of another, the start window (120 minutes admitted, one second more expires), the wait in whole
#     minutes, the position among the held windows, the approval rule (a request that needs approval and has not got it is never admitted, takes no slot and never expires), the
#     compute quota (off at 0 vCPUs, on with a headroom for each region) and the arguments it refuses;
#   - (later Describes) the active set, the compute usage and the headroom, the queue of the dispatcher (off unless a limit is configured), the adapter and the descriptor.
#
# Every window and every scenario here is synthetic (tests/drill-lifecycle/fixtures/queue): no value comes from a real run. One process runs every file of tests/unit (CI), so this file records the
# libraries that were loaded before it, imports its own plainly (never -Force) and removes only what it loaded.

BeforeDiscovery {
    $script:CustomerBoundary = @(
        @{ Count = 0; Decision = 'admit'; Reason = 'none' }
        @{ Count = 1; Decision = 'admit'; Reason = 'none' }
        @{ Count = 2; Decision = 'hold'; Reason = 'customer-limit' }
        @{ Count = 3; Decision = 'hold'; Reason = 'customer-limit' }
    )
    $script:GlobalBoundary = @(
        @{ Count = 1; Decision = 'admit'; Reason = 'none' }
        @{ Count = 2; Decision = 'admit'; Reason = 'none' }
        @{ Count = 3; Decision = 'hold'; Reason = 'global-limit' }
        @{ Count = 4; Decision = 'hold'; Reason = 'global-limit' }
    )
    $script:ExpiryBoundary = @(
        @{ Seconds = 7199; Decision = 'admit'; Why = '119 minutes and 59 seconds' }
        @{ Seconds = 7200; Decision = 'admit'; Why = 'exactly 120 minutes' }
        @{ Seconds = 7201; Decision = 'expire'; Why = '120 minutes and 1 second' }
        @{ Seconds = 7260; Decision = 'expire'; Why = '121 minutes' }
    )
    $script:WaitRow = @(
        @{ Seconds = -30; Minutes = 0; Why = 'a start 30 seconds ahead of the tick (never below 0)' }
        @{ Seconds = 0; Minutes = 0; Why = 'a start at the tick' }
        @{ Seconds = 59; Minutes = 0; Why = '59 seconds' }
        @{ Seconds = 60; Minutes = 1; Why = '60 seconds' }
        @{ Seconds = 119; Minutes = 1; Why = '119 seconds (floored, not rounded)' }
        @{ Seconds = 120; Minutes = 2; Why = '120 seconds' }
        @{ Seconds = 3599; Minutes = 59; Why = '59 minutes and 59 seconds' }
    )
    $script:LimitRefusal = @(
        @{ Case = 'a per-customer limit of 0'; Limits = @{ perCustomerMaxConcurrentDrills = 0 }; Names = 'perCustomerMaxConcurrentDrills' }
        @{ Case = 'a negative per-customer limit'; Limits = @{ perCustomerMaxConcurrentDrills = -1 }; Names = 'perCustomerMaxConcurrentDrills' }
        @{ Case = 'a global limit of 0'; Limits = @{ globalMaxConcurrentDrills = 0 }; Names = 'globalMaxConcurrentDrills' }
        @{ Case = 'a start window of 0'; Limits = @{ startWindowMinutes = 0 }; Names = 'startWindowMinutes' }
        @{ Case = 'a start window of 1441'; Limits = @{ startWindowMinutes = 1441 }; Names = 'startWindowMinutes' }
        @{ Case = 'a per-customer limit that is text'; Limits = @{ perCustomerMaxConcurrentDrills = '2' }; Names = 'perCustomerMaxConcurrentDrills' }
        @{ Case = 'a global limit that is a number with a fraction'; Limits = @{ globalMaxConcurrentDrills = 2.5 }; Names = 'globalMaxConcurrentDrills' }
        @{ Case = 'a start window that is a boolean'; Limits = @{ startWindowMinutes = $true }; Names = 'startWindowMinutes' }
        @{ Case = 'a member that the function does not know (a misspelled limit)'; Limits = @{ perCustomerMaxConcurrentDrill = 2 }; Names = 'perCustomerMaxConcurrentDrill' }
        @{ Case = 'a member in another letter case'; Limits = @{ PerCustomerMaxConcurrentDrills = 2 }; Names = 'PerCustomerMaxConcurrentDrills' }
    )
    $script:ApprovalOutcome = @(
        @{ Required = $true; State = 'approved'; Decision = 'admit'; Reason = 'none'; Why = 'a request that needs approval and has it' }
        @{ Required = $true; State = 'awaiting-approval'; Decision = 'hold'; Reason = 'awaiting-approval'; Why = 'a request that needs approval and has not got it' }
        @{ Required = $true; State = 'rejected'; Decision = 'hold'; Reason = 'rejected'; Why = 'a request that a person rejected' }
        @{ Required = $true; State = 'not-required'; Decision = 'hold'; Reason = 'awaiting-approval'; Why = 'a contradictory request: it needs approval and says it does not (never admitted: fail closed)' }
        @{ Required = $false; State = 'not-required'; Decision = 'admit'; Reason = 'none'; Why = 'a request that needs no approval follows the normal rules' }
        @{ Required = $false; State = 'approved'; Decision = 'admit'; Reason = 'none'; Why = 'a contradictory request that needs no approval and says it is approved' }
        @{ Required = $false; State = 'awaiting-approval'; Decision = 'admit'; Reason = 'none'; Why = 'a contradictory request that needs no approval and says it waits: it needs none, so the normal rules apply' }
        @{ Required = $false; State = 'rejected'; Decision = 'hold'; Reason = 'rejected'; Why = 'a contradictory request that needs no approval and says it was rejected (a refusal by a person always holds)' }
    )
    $script:QuotaRefusedHeadroom = @(
        @{ Case = 'one vCPU short of the requirement'; Headroom = 3 }
        @{ Case = 'no headroom at all'; Headroom = 0 }
    )
    $script:ItemRefusal = @(
        @{ Case = 'no run id'; Remove = 'runId'; Name = 'runId' }
        @{ Case = 'no schedule id'; Remove = 'scheduleId'; Name = 'scheduleId' }
        @{ Case = 'no customer id'; Remove = 'customerId'; Name = 'customerId' }
        @{ Case = 'no window start'; Remove = 'windowStartUtc'; Name = 'windowStartUtc' }
        @{ Case = 'a run id that is not a drill run id'; Set = @{ runId = 'canary-run-id' }; Name = 'runId' }
        @{ Case = 'a customer id with a space'; Set = @{ customerId = 'canary customer' }; Name = 'customerId' }
        @{ Case = 'a schedule id that starts with a dash'; Set = @{ scheduleId = '-canary' }; Name = 'scheduleId' }
        @{ Case = 'a window start that is not an instant'; Set = @{ windowStartUtc = 'canary-yesterday' }; Name = 'windowStartUtc' }
        @{ Case = 'a window start with an offset'; Set = @{ windowStartUtc = '2026-10-26T03:30:00+00:00' }; Name = 'windowStartUtc' }
        @{ Case = 'a window start of kind Local'; Set = @{ windowStartUtc = [datetime]::new(2026, 10, 26, 3, 30, 0, [System.DateTimeKind]::Local) }; Name = 'windowStartUtc' }
        @{ Case = 'an approval that is not an object'; Set = @{ approval = 'canary-approval' }; Name = 'approval' }
        @{ Case = 'an approval whose required flag is text'; Set = @{ approval = @{ required = 'true'; state = 'approved'; approver = 'approver-example'; decidedUtc = '2026-10-26T03:30:00Z' } }; Name = 'approval' }
        @{ Case = 'an approval without a state'; Set = @{ approval = @{ required = $true; approver = 'approver-example'; decidedUtc = '2026-10-26T03:30:00Z' } }; Name = 'approval' }
        @{ Case = 'an approval with a decision time that is not an instant'; Set = @{ approval = @{ required = $true; state = 'approved'; approver = 'approver-example'; decidedUtc = 'canary-later' } }; Name = 'approval' }
    )
}

BeforeAll {
    $script:RepoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..' '..' '..')).Path
    $script:LibDir = Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'lib'
    $script:ModulePath = Join-Path $script:LibDir 'DrillQueue.psm1'
    $script:CommonModulePath = Join-Path $script:LibDir 'DrillLifecycle.Common.psm1'
    $script:FixtureDir = Join-Path $script:RepoRoot 'tests' 'drill-lifecycle' 'fixtures' 'queue'

    $script:ModulesBefore = @(Get-Module -All | ForEach-Object { $_.Name + '|' + $_.Path })
    Import-Module $script:CommonModulePath
    Import-Module $script:ModulePath
    $script:Utc = [System.DateTimeKind]::Utc
    $script:Now = [datetime]::new(2026, 10, 26, 4, 0, 0, $script:Utc)
    $script:Sub = '00000000-0000-0000-0000-000000000000'
    $script:Workspace = "/subscriptions/$($script:Sub)/resourceGroups/rg-x/providers/Microsoft.OperationalInsights/workspaces/log-forge-test"
    $script:JobId = "/subscriptions/$($script:Sub)/resourceGroups/rg-forge-lc/providers/Microsoft.App/jobs/ca-forge-lc-runner-dev-westus"
    $script:ApiJobs = Get-DrillApiVersion -Name jobs

    function New-FailureRecord {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
        [CmdletBinding()]
        param([int]$Status, [string]$Code = 'Failure')
        $exception = [ScanAzRestFailed]::new(1, $Status, $Code, [string[]]@(), "az rest failed: status $Status.")
        [System.Management.Automation.ErrorRecord]::new($exception, 'ScanAzRestFailed', [System.Management.Automation.ErrorCategory]::InvalidOperation, $null)
    }
    function New-QueueContext {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
        [CmdletBinding()]
        param()
        New-DrillCallContext -DeadlineUtc ([datetime]::UtcNow.AddHours(1)) -SubscriptionId $script:Sub -WorkspaceResourceId $script:Workspace
    }
    function Get-SeedRunId {
        param([Parameter(Mandatory)][string]$Seed)
        Get-DrillRunId -ScheduleId $Seed -WindowStartUtc '2026-10-26T03:00:00Z'
    }
    # A row of the marker query as the wrapper hands it over: the answer is ConvertFrom-Json of text, so a tag that ends in Z arrives as a DateTime of kind Utc.
    function New-MarkerRow {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
        [CmdletBinding()]
        param(
            [Parameter(Mandatory)][string]$Seed,
            [string]$State = 'running',
            [double]$ClaimAgeSeconds = 600,
            [string]$Customer = 'contoso-demo',
            [string]$ClaimForm = 'json',
            [string[]]$Without = @(),
            [string]$StateKey = 'forge-run-state',
            [string]$RunId
        )
        $claimed = $script:Now.AddSeconds(-$ClaimAgeSeconds).ToString('yyyy-MM-dd\THH:mm:ss\Z', [System.Globalization.CultureInfo]::InvariantCulture)
        $tags = [ordered]@{}
        $tags[$StateKey] = $State
        $tags['forge-claimed-by'] = 'exec-a'
        $tags['forge-claimed-utc'] = $claimed
        $tags['forge-heartbeat-utc'] = $claimed
        $tags['forge-window-start'] = $claimed
        $tags['forge-customer-id'] = $Customer
        foreach ($name in $Without) { $tags.Remove($name) }
        $groupName = 'rg-forge-dt-' + $(if ($RunId) { $RunId } else { Get-SeedRunId -Seed $Seed })
        switch ($ClaimForm) {
            'json' { return (ConvertFrom-Json -InputObject (ConvertTo-Json -InputObject ([ordered]@{ name = $groupName; tags = $tags }) -Compress -Depth 4)) }
            'garbage' { $tags['forge-claimed-utc'] = 'yesterday' }
            'offset' { $tags['forge-claimed-utc'] = '2026-10-26T03:00:00+00:00' }
            'fraction' { $tags['forge-claimed-utc'] = '2026-10-26T03:00:00.5Z' }
            'number' { $tags['forge-claimed-utc'] = 12345 }
            'local' { $tags['forge-claimed-utc'] = [datetime]::new(2026, 10, 26, 3, 0, 0, [System.DateTimeKind]::Utc).ToLocalTime() }
            'missing' { [void]$tags.Remove('forge-claimed-utc') }
        }
        [pscustomobject]@{ name = $groupName; tags = [pscustomobject]$tags }
    }
    function New-ExecutionList {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
        [CmdletBinding()]
        param([string[]]$Status = @(), [switch]$NextLink)
        $items = [System.Collections.Generic.List[object]]::new()
        for ($index = 0; $index -lt $Status.Count; $index++) {
            $items.Add([ordered]@{ name = "exec-$index"; properties = [ordered]@{ status = $Status[$index]; startTime = '2026-10-26T03:10:00+00:00'; endTime = $null } })
        }
        $body = [ordered]@{ value = $items.ToArray() }
        if ($NextLink) { $body['nextLink'] = 'https://example.invalid/page-two' }
        ConvertFrom-Json -InputObject (ConvertTo-Json -InputObject $body -Compress -Depth 6)
    }
    function Get-InstantText {
        param([Parameter(Mandatory)][datetime]$Value)
        $Value.ToString('yyyy-MM-dd\THH:mm:ss\Z', [System.Globalization.CultureInfo]::InvariantCulture)
    }

    # A waiting window as Get-OpenWindows or Get-DrillRequestsDue builds it: it began AgeSeconds before the tick.
    function New-Waiting {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
        [CmdletBinding()]
        param(
            [Parameter(Mandatory)][string]$Schedule,
            [string]$Customer = 'contoso-demo',
            [double]$AgeSeconds = 1800,
            [string]$Region = 'westus',
            [object]$Approval,
            [string]$RunId
        )
        $start = Get-InstantText -Value $script:Now.AddSeconds(-$AgeSeconds)
        $window = [ordered]@{
            scheduleId = $Schedule; customerId = $Customer; cellId = $Schedule; windowStartUtc = $start
            runId = $(if ($RunId) { $RunId } else { Get-DrillRunId -ScheduleId $Schedule -WindowStartUtc $start })
            ttlMinutes = 120; budgetUsd = $null; region = $Region; sourceCellRg = 'rg-forge-demo-source'; origin = 'schedule'
        }
        if ($PSBoundParameters.ContainsKey('Approval')) { $window['approval'] = $Approval; $window['requestId'] = $Schedule }
        [pscustomobject]$window
    }

    function Invoke-Admission {
        [CmdletBinding()]
        param(
            [Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Waiting,
            [hashtable]$Limits = @{},
            [object]$Active,
            [datetime]$Now,
            [int]$RequiredVcpus,
            [hashtable]$QuotaHeadroom
        )
        $arguments = @{
            Waiting = $Waiting
            Limits  = $Limits
            Active  = $(if ($PSBoundParameters.ContainsKey('Active')) { $Active } else { @{ Global = 0; Customer = @{} } })
            NowUtc  = $(if ($PSBoundParameters.ContainsKey('Now')) { $Now } else { $script:Now })
        }
        if ($PSBoundParameters.ContainsKey('RequiredVcpus')) { $arguments['RequiredVcpus'] = $RequiredVcpus }
        if ($PSBoundParameters.ContainsKey('QuotaHeadroom')) { $arguments['QuotaHeadroom'] = $QuotaHeadroom }
        @(Get-DrillAdmission @arguments)
    }

    function Get-Verdict {
        param([Parameter(Mandatory)][object[]]$Result, [Parameter(Mandatory)][string]$Schedule)
        $found = @($Result | Where-Object { $_.scheduleId -ceq $Schedule })
        if ($found.Count -ne 1) { throw "expected one decision for $Schedule and found $($found.Count)" }
        $found[0]
    }

    function Get-Refusal {
        param([Parameter(Mandatory)][scriptblock]$Script)
        try { $null = & $Script }
        catch {
            $reason = ''
            if ($null -ne $_.Exception.PSObject.Properties['Reason']) { $reason = [string]$_.Exception.Reason }
            return [pscustomobject]@{ Refused = $true; Id = $_.FullyQualifiedErrorId; Reason = $reason; Message = $_.Exception.Message; Exception = $_.Exception }
        }
        [pscustomobject]@{ Refused = $false; Id = ''; Reason = ''; Message = ''; Exception = $null }
    }

    # A scenario file of tests/drill-lifecycle/fixtures/queue as the waiting windows, the limits, the active counts and the expected decisions that it describes.
    function Read-Scenario {
        param([Parameter(Mandatory)][string]$Name, [switch]$TextStarts)
        $scenario = ConvertFrom-Json -InputObject ([System.IO.File]::ReadAllText((Join-Path $script:FixtureDir ($Name + '.json'))))
        $waiting = foreach ($item in @($scenario.waiting)) {
            $start = ConvertTo-TagInstantText -Value $item.windowStartUtc
            $row = [ordered]@{
                scheduleId = [string]$item.scheduleId; customerId = [string]$item.customerId; cellId = [string]$item.scheduleId
                windowStartUtc = $(if ($TextStarts) { $start } else { $item.windowStartUtc })
                runId = (Get-DrillRunId -ScheduleId ([string]$item.scheduleId) -WindowStartUtc $start); region = [string]$item.region
            }
            if ($null -ne $item.PSObject.Properties['approval']) {
                $row['approval'] = [ordered]@{ required = $item.approval.required; state = $item.approval.state; approver = $item.approval.approver; decidedUtc = $(if ($TextStarts) { ConvertTo-TagInstantText -Value $item.approval.decidedUtc } else { $item.approval.decidedUtc }) }
            }
            [pscustomobject]$row
        }
        $customer = @{}
        foreach ($property in $scenario.active.customer.PSObject.Properties) { $customer[$property.Name] = [int]$property.Value }
        [pscustomobject]@{
            Name     = [string]$scenario.name
            Now      = [datetime]$scenario.nowUtc
            Limits   = @{ perCustomerMaxConcurrentDrills = [int]$scenario.limits.perCustomerMaxConcurrentDrills; globalMaxConcurrentDrills = [int]$scenario.limits.globalMaxConcurrentDrills; startWindowMinutes = [int]$scenario.limits.startWindowMinutes }
            Active   = @{ Global = [int]$scenario.active.global; Customer = $customer }
            Waiting  = @($waiting)
            Expected = @($scenario.expected)
        }
    }
}

AfterAll {
    $script:ModulesAfter = @(Get-Module -All | ForEach-Object { $_.Name + '|' + $_.Path })
    foreach ($entry in @($script:ModulesAfter | Where-Object { $_ -notin $script:ModulesBefore })) {
        Remove-Module -Name $entry.Split('|')[0] -Force -ErrorAction SilentlyContinue
    }
    foreach ($entry in $script:ModulesBefore) {
        $name = $entry.Split('|')[0]
        $path = $entry.Substring($name.Length + 1)
        if (-not (Get-Module -Name $name) -and $path.Length -gt 0) { Import-Module $path }
    }
}

Describe 'Get-DrillAdmission: the queue rules as a pure function' {
    Context 'the limits and their defaults' {
        It 'defaults to one drill for a customer, two for the subscription and a start window of 120 minutes: of three customers the third waits, and the second window of a customer waits' {
            $result = Invoke-Admission -Waiting @((New-Waiting -Schedule 'a1' -Customer 'cust-a' -AgeSeconds 3000), (New-Waiting -Schedule 'b1' -Customer 'cust-b' -AgeSeconds 2000), (New-Waiting -Schedule 'c1' -Customer 'cust-c' -AgeSeconds 1000))
            (Get-Verdict -Result $result -Schedule 'a1').decision | Should -BeExactly 'admit'
            (Get-Verdict -Result $result -Schedule 'b1').decision | Should -BeExactly 'admit'
            (Get-Verdict -Result $result -Schedule 'c1').reason | Should -BeExactly 'global-limit'
            $same = Invoke-Admission -Waiting @((New-Waiting -Schedule 'a1' -Customer 'cust-a' -AgeSeconds 3000), (New-Waiting -Schedule 'a2' -Customer 'cust-a' -AgeSeconds 2000))
            (Get-Verdict -Result $same -Schedule 'a1').decision | Should -BeExactly 'admit'
            (Get-Verdict -Result $same -Schedule 'a2').reason | Should -BeExactly 'customer-limit'
        }
        It 'takes a missing limit member from its default, one at a time: a global limit of 5 leaves the customer limit at 1, a customer limit of 5 leaves the global limit at 2' {
            $waiting = @((New-Waiting -Schedule 'a1' -Customer 'cust-a' -AgeSeconds 3000), (New-Waiting -Schedule 'a2' -Customer 'cust-a' -AgeSeconds 2000), (New-Waiting -Schedule 'b1' -Customer 'cust-b' -AgeSeconds 1000))
            $globalOnly = Invoke-Admission -Waiting $waiting -Limits @{ globalMaxConcurrentDrills = 5 }
            (Get-Verdict -Result $globalOnly -Schedule 'a2').reason | Should -BeExactly 'customer-limit'
            (Get-Verdict -Result $globalOnly -Schedule 'b1').decision | Should -BeExactly 'admit'
            $customerOnly = Invoke-Admission -Waiting $waiting -Limits @{ perCustomerMaxConcurrentDrills = 5 }
            (Get-Verdict -Result $customerOnly -Schedule 'a1').decision | Should -BeExactly 'admit'
            (Get-Verdict -Result $customerOnly -Schedule 'b1').decision | Should -BeExactly 'admit'
            (Get-Verdict -Result $customerOnly -Schedule 'a2').reason | Should -BeExactly 'global-limit' -Because 'the rotation admits a1 and b1 first and the global default is 2'
        }
        It 'holds a window at the per-customer limit: with a limit of 2 and <Count> active for the customer the decision is <Decision> (limit minus one, equal, plus one)' -ForEach $script:CustomerBoundary {
            $result = Invoke-Admission -Waiting @(New-Waiting -Schedule 'w1' -Customer 'cust-a') -Limits @{ perCustomerMaxConcurrentDrills = 2; globalMaxConcurrentDrills = 100 } -Active @{ Global = $Count; Customer = @{ 'cust-a' = $Count } }
            $result[0].decision | Should -BeExactly $Decision
            if ($Reason -ceq 'none') { $result[0].reason | Should -BeNullOrEmpty } else { $result[0].reason | Should -BeExactly $Reason }
        }
        It 'holds a window at the global limit: with a limit of 3 and <Count> active in all the decision is <Decision> (limit minus one, equal, plus one)' -ForEach $script:GlobalBoundary {
            $result = Invoke-Admission -Waiting @(New-Waiting -Schedule 'w1' -Customer 'cust-a') -Limits @{ perCustomerMaxConcurrentDrills = 100; globalMaxConcurrentDrills = 3 } -Active @{ Global = $Count; Customer = @{} }
            $result[0].decision | Should -BeExactly $Decision
            if ($Reason -ceq 'none') { $result[0].reason | Should -BeNullOrEmpty } else { $result[0].reason | Should -BeExactly $Reason }
        }
        It 'counts what it admits in the same call against the customer limit and against the global limit' {
            $sameCustomer = Invoke-Admission -Waiting @((New-Waiting -Schedule 'w1' -AgeSeconds 3000), (New-Waiting -Schedule 'w2' -AgeSeconds 2000), (New-Waiting -Schedule 'w3' -AgeSeconds 1000)) -Limits @{ perCustomerMaxConcurrentDrills = 2; globalMaxConcurrentDrills = 100 }
            @($sameCustomer | ForEach-Object { $_.decision }) | Should -Be @('admit', 'admit', 'hold')
            $sameCustomer[2].reason | Should -BeExactly 'customer-limit'
            $threeCustomers = Invoke-Admission -Waiting @((New-Waiting -Schedule 'w1' -Customer 'cust-a' -AgeSeconds 3000), (New-Waiting -Schedule 'w2' -Customer 'cust-b' -AgeSeconds 2000), (New-Waiting -Schedule 'w3' -Customer 'cust-c' -AgeSeconds 1000)) -Limits @{ perCustomerMaxConcurrentDrills = 100; globalMaxConcurrentDrills = 2 }
            @($threeCustomers | ForEach-Object { $_.decision }) | Should -Be @('admit', 'admit', 'hold')
            $threeCustomers[2].reason | Should -BeExactly 'global-limit'
        }
        It 'counts the drills of other customers against the global limit and never against the limit of a customer' {
            $result = Invoke-Admission -Waiting @(New-Waiting -Schedule 'w1' -Customer 'cust-a') -Limits @{ perCustomerMaxConcurrentDrills = 1; globalMaxConcurrentDrills = 5 } -Active @{ Global = 4; Customer = @{ 'cust-b' = 2; 'cust-c' = 2 } }
            $result[0].decision | Should -BeExactly 'admit'
            (Invoke-Admission -Waiting @(New-Waiting -Schedule 'w1' -Customer 'cust-a') -Limits @{ perCustomerMaxConcurrentDrills = 1; globalMaxConcurrentDrills = 4 } -Active @{ Global = 4; Customer = @{ 'cust-b' = 2; 'cust-c' = 2 } })[0].reason | Should -BeExactly 'global-limit'
        }
        It 'reads the customer of the active counts by its exact spelling (an id in another letter case is another customer)' {
            $result = Invoke-Admission -Waiting @(New-Waiting -Schedule 'w1' -Customer 'Cust-A') -Limits @{ perCustomerMaxConcurrentDrills = 1; globalMaxConcurrentDrills = 5 } -Active ([pscustomobject]@{ Global = 1; Customer = [System.Collections.Generic.Dictionary[string, int]]::new([System.StringComparer]::Ordinal) })
            $result[0].decision | Should -BeExactly 'admit'
            $busy = [System.Collections.Generic.Dictionary[string, int]]::new([System.StringComparer]::Ordinal)
            $busy['cust-a'] = 1
            (Invoke-Admission -Waiting @(New-Waiting -Schedule 'w1' -Customer 'Cust-A') -Limits @{ perCustomerMaxConcurrentDrills = 1; globalMaxConcurrentDrills = 5 } -Active ([pscustomobject]@{ Global = 1; Customer = $busy }))[0].decision | Should -BeExactly 'admit'
            $busy['Cust-A'] = 1
            (Invoke-Admission -Waiting @(New-Waiting -Schedule 'w1' -Customer 'Cust-A') -Limits @{ perCustomerMaxConcurrentDrills = 1; globalMaxConcurrentDrills = 5 } -Active ([pscustomobject]@{ Global = 2; Customer = $busy }))[0].reason | Should -BeExactly 'customer-limit'
        }
        It 'refuses <Case> with an ArgumentException that names the member and never repeats the value' -ForEach $script:LimitRefusal {
            $refusal = Get-Refusal { Invoke-Admission -Waiting @(New-Waiting -Schedule 'w1') -Limits $Limits }
            $refusal.Refused | Should -BeTrue
            $refusal.Exception | Should -BeOfType ([System.ArgumentException])
            $refusal.Message | Should -Match $Names
        }
        It 'accepts the largest start window, 1440 minutes, and the smallest, 1, and a whole number of any integer type' {
            (Invoke-Admission -Waiting @(New-Waiting -Schedule 'w1' -AgeSeconds 86400) -Limits @{ startWindowMinutes = 1440 })[0].decision | Should -BeExactly 'admit'
            (Invoke-Admission -Waiting @(New-Waiting -Schedule 'w1' -AgeSeconds 61) -Limits @{ startWindowMinutes = 1 })[0].decision | Should -BeExactly 'expire'
            (Invoke-Admission -Waiting @(New-Waiting -Schedule 'w1' -AgeSeconds 60) -Limits @{ startWindowMinutes = 1 })[0].decision | Should -BeExactly 'admit'
            (Invoke-Admission -Waiting @((New-Waiting -Schedule 'w1' -Customer 'cust-a'), (New-Waiting -Schedule 'w2' -Customer 'cust-b')) -Limits @{ perCustomerMaxConcurrentDrills = [long]1; globalMaxConcurrentDrills = [int16]1 })[1].reason | Should -BeExactly 'global-limit'
        }
    }

    Context 'the start window: 120 minutes is admitted, one second more expires (the boundary of Invoke-DrillTrigger)' {
        It 'gives <Decision> for a window that began <Why> ago' -ForEach $script:ExpiryBoundary {
            $result = Invoke-Admission -Waiting @(New-Waiting -Schedule 'w1' -AgeSeconds $Seconds)
            $result[0].decision | Should -BeExactly $Decision
        }
        It 'expires at the start window of the limits, not at a fixed 120: 30 minutes admits at 1800 seconds and expires at 1801' {
            (Invoke-Admission -Waiting @(New-Waiting -Schedule 'w1' -AgeSeconds 1800) -Limits @{ startWindowMinutes = 30 })[0].decision | Should -BeExactly 'admit'
            (Invoke-Admission -Waiting @(New-Waiting -Schedule 'w1' -AgeSeconds 1801) -Limits @{ startWindowMinutes = 30 })[0].decision | Should -BeExactly 'expire'
        }
        It 'gives an expired window the reason expire, no position, and takes no slot and is not counted: a younger window of the same customer is admitted at a limit of 1' {
            $result = Invoke-Admission -Waiting @((New-Waiting -Schedule 'old' -AgeSeconds 9000), (New-Waiting -Schedule 'young' -AgeSeconds 600)) -Limits @{ perCustomerMaxConcurrentDrills = 1; globalMaxConcurrentDrills = 1 }
            $old = Get-Verdict -Result $result -Schedule 'old'
            ($old.decision, $old.reason, $old.position) -join ',' | Should -BeExactly 'expire,expire,0'
            (Get-Verdict -Result $result -Schedule 'young').decision | Should -BeExactly 'admit'
        }
        It 'floors the time of the tick to the whole second, as Invoke-DrillTrigger does: 999 milliseconds after the tick change nothing' {
            $window = New-Waiting -Schedule 'w1' -AgeSeconds 7200
            (Invoke-Admission -Waiting @($window) -Now $script:Now.AddMilliseconds(999))[0].decision | Should -BeExactly 'admit'
            (Invoke-Admission -Waiting @($window) -Now $script:Now.AddSeconds(1))[0].decision | Should -BeExactly 'expire'
        }
    }

    Context 'the order, the tie-break and the rotation between customers' {
        It 'serves the oldest window first (FIFO): of four windows at a global limit of 2 the two oldest are admitted, whatever the order of the input, and the output lists the oldest first' {
            $window = @{
                a = New-Waiting -Schedule 'wa' -Customer 'cust-a' -AgeSeconds 3000
                b = New-Waiting -Schedule 'wb' -Customer 'cust-b' -AgeSeconds 2400
                c = New-Waiting -Schedule 'wc' -Customer 'cust-c' -AgeSeconds 1800
                d = New-Waiting -Schedule 'wd' -Customer 'cust-d' -AgeSeconds 1200
            }
            $result = Invoke-Admission -Waiting @($window.d, $window.b, $window.c, $window.a)
            @($result | ForEach-Object { $_.scheduleId }) | Should -Be @('wa', 'wb', 'wc', 'wd')
            @($result | ForEach-Object { $_.decision }) | Should -Be @('admit', 'admit', 'hold', 'hold')
            @($result | ForEach-Object { $_.position }) | Should -Be @(0, 0, 1, 2)
        }
        It 'breaks a tie of the window start by the customer id, ordinally: B-corp comes before a-corp (a culture-sensitive sort would put a-corp first)' {
            $result = Invoke-Admission -Waiting @((New-Waiting -Schedule 'wa' -Customer 'a-corp' -AgeSeconds 600), (New-Waiting -Schedule 'wb' -Customer 'B-corp' -AgeSeconds 600)) -Limits @{ globalMaxConcurrentDrills = 1 }
            @($result | ForEach-Object { $_.customerId }) | Should -Be @('B-corp', 'a-corp')
            $result[0].decision | Should -BeExactly 'admit'
            $result[1].reason | Should -BeExactly 'global-limit'
        }
        It 'breaks a tie of start and customer by the schedule id, ordinally, and then by the run id' {
            $result = Invoke-Admission -Waiting @((New-Waiting -Schedule 'sch-b' -AgeSeconds 600), (New-Waiting -Schedule 'sch-a' -AgeSeconds 600)) -Limits @{ perCustomerMaxConcurrentDrills = 1 }
            @($result | ForEach-Object { $_.scheduleId }) | Should -Be @('sch-a', 'sch-b')
            $result[0].decision | Should -BeExactly 'admit'
            $byRun = Invoke-Admission -Waiting @((New-Waiting -Schedule 'same' -AgeSeconds 600 -RunId 'dr-20261026-00000002'), (New-Waiting -Schedule 'same' -AgeSeconds 600 -RunId 'dr-20261026-00000001')) -Limits @{ perCustomerMaxConcurrentDrills = 1 }
            @($byRun | ForEach-Object { $_.runId }) | Should -Be @('dr-20261026-00000001', 'dr-20261026-00000002')
        }
        It 'gives one output for every order of the input: rotations, the reverse and four seeded shuffles of six windows' {
            $base = @(
                (New-Waiting -Schedule 'p1' -Customer 'cust-a' -AgeSeconds 5000)
                (New-Waiting -Schedule 'p2' -Customer 'cust-a' -AgeSeconds 4000)
                (New-Waiting -Schedule 'p3' -Customer 'cust-b' -AgeSeconds 4000)
                (New-Waiting -Schedule 'p4' -Customer 'cust-c' -AgeSeconds 3000)
                (New-Waiting -Schedule 'p5' -Customer 'cust-b' -AgeSeconds 2000)
                (New-Waiting -Schedule 'p6' -Customer 'cust-c' -AgeSeconds 9000)
            )
            $expected = ConvertTo-Json -InputObject (Invoke-Admission -Waiting $base -Limits @{ globalMaxConcurrentDrills = 3 }) -Compress -Depth 4
            $orders = [System.Collections.Generic.List[object]]::new()
            for ($shift = 1; $shift -lt 6; $shift++) { $orders.Add(@($base[$shift..5] + $base[0..($shift - 1)])) }
            $orders.Add(@($base[5..0]))
            foreach ($seed in 1..4) {
                $random = [System.Random]::new($seed)
                $orders.Add(@($base | Sort-Object { $random.Next() }))
            }
            foreach ($order in $orders) {
                ConvertTo-Json -InputObject (Invoke-Admission -Waiting $order -Limits @{ globalMaxConcurrentDrills = 3 }) -Compress -Depth 4 | Should -BeExactly $expected
            }
        }
        It 'never starves another customer: three windows of one customer and one of another, a limit of two for a customer and two in all, admit one of each (only the rotation protects the single window)' {
            $result = Invoke-Admission -Waiting @((New-Waiting -Schedule 'a1' -Customer 'cust-a' -AgeSeconds 5400), (New-Waiting -Schedule 'a2' -Customer 'cust-a' -AgeSeconds 4800), (New-Waiting -Schedule 'a3' -Customer 'cust-a' -AgeSeconds 4200), (New-Waiting -Schedule 'b1' -Customer 'cust-b' -AgeSeconds 600)) -Limits @{ perCustomerMaxConcurrentDrills = 2; globalMaxConcurrentDrills = 2 }
            (Get-Verdict -Result $result -Schedule 'a1').decision | Should -BeExactly 'admit'
            (Get-Verdict -Result $result -Schedule 'b1').decision | Should -BeExactly 'admit'
            (Get-Verdict -Result $result -Schedule 'a2').reason | Should -BeExactly 'global-limit'
            (Get-Verdict -Result $result -Schedule 'a3').reason | Should -BeExactly 'global-limit'
        }
        It 'serves the customers in the order of their oldest window and not by name: z-corp has the oldest window and is admitted at a global limit of 1' {
            $result = Invoke-Admission -Waiting @((New-Waiting -Schedule 'wa' -Customer 'a-corp' -AgeSeconds 600), (New-Waiting -Schedule 'wz' -Customer 'z-corp' -AgeSeconds 3000)) -Limits @{ globalMaxConcurrentDrills = 1 }
            (Get-Verdict -Result $result -Schedule 'wz').decision | Should -BeExactly 'admit'
            (Get-Verdict -Result $result -Schedule 'wa').reason | Should -BeExactly 'global-limit'
        }
        It 'offers each customer its oldest remaining window in each round: limits of 3 and 4 admit the first two windows of each of two customers and no third' {
            $result = Invoke-Admission -Waiting @(
                (New-Waiting -Schedule 'a1' -Customer 'cust-a' -AgeSeconds 7000), (New-Waiting -Schedule 'a2' -Customer 'cust-a' -AgeSeconds 6900), (New-Waiting -Schedule 'a3' -Customer 'cust-a' -AgeSeconds 6800), (New-Waiting -Schedule 'a4' -Customer 'cust-a' -AgeSeconds 6700)
                (New-Waiting -Schedule 'b1' -Customer 'cust-b' -AgeSeconds 600), (New-Waiting -Schedule 'b2' -Customer 'cust-b' -AgeSeconds 500)
            ) -Limits @{ perCustomerMaxConcurrentDrills = 3; globalMaxConcurrentDrills = 4 }
            @($result | Where-Object { $_.decision -ceq 'admit' } | ForEach-Object { $_.scheduleId } | Sort-Object) | Should -Be @('a1', 'a2', 'b1', 'b2')
            @($result | Where-Object { $_.decision -ceq 'hold' } | ForEach-Object { $_.reason }) | Should -Be @('global-limit', 'global-limit')
        }
        It 'holds the later windows of a customer that is at its limit while the other customers are still served' {
            $result = Invoke-Admission -Waiting @((New-Waiting -Schedule 'a1' -Customer 'cust-a' -AgeSeconds 5000), (New-Waiting -Schedule 'a2' -Customer 'cust-a' -AgeSeconds 4000), (New-Waiting -Schedule 'a3' -Customer 'cust-a' -AgeSeconds 3000), (New-Waiting -Schedule 'b1' -Customer 'cust-b' -AgeSeconds 100)) -Limits @{ perCustomerMaxConcurrentDrills = 1; globalMaxConcurrentDrills = 10 }
            @($result | ForEach-Object { $_.decision + ':' + ($_.reason ?? '-') }) | Should -Be @('admit:-', 'hold:customer-limit', 'hold:customer-limit', 'admit:-')
        }
        It 'tests the customer limit before the global limit: a customer at its own limit hears customer-limit even when the subscription is full too' {
            $result = Invoke-Admission -Waiting @((New-Waiting -Schedule 'a1' -Customer 'cust-a' -AgeSeconds 5000), (New-Waiting -Schedule 'a2' -Customer 'cust-a' -AgeSeconds 4000), (New-Waiting -Schedule 'b1' -Customer 'cust-b' -AgeSeconds 3000)) -Limits @{ perCustomerMaxConcurrentDrills = 1; globalMaxConcurrentDrills = 1 }
            (Get-Verdict -Result $result -Schedule 'a2').reason | Should -BeExactly 'customer-limit'
            (Get-Verdict -Result $result -Schedule 'b1').reason | Should -BeExactly 'global-limit'
        }
    }

    Context 'the wait in whole minutes and the position in the line' {
        It 'reports a wait of <Minutes> minutes for <Why> (whole minutes, floored, never below 0)' -ForEach $script:WaitRow {
            $result = Invoke-Admission -Waiting @(New-Waiting -Schedule 'w1' -AgeSeconds $Seconds)
            $result[0].waitMinutes | Should -Be $Minutes
            $result[0].waitMinutes | Should -BeOfType ([int])
        }
        It 'numbers the held windows from 1 in the order of the line (the oldest window first), and gives admitted, expired and unapproved windows the position 0' {
            $result = Invoke-Admission -Waiting @(
                (New-Waiting -Schedule 'exp' -Customer 'cust-e' -AgeSeconds 7800)
                (New-Waiting -Schedule 'req' -Customer 'cust-r' -AgeSeconds 6000 -Approval ([ordered]@{ required = $true; state = 'awaiting-approval'; approver = $null; decidedUtc = $null }))
                (New-Waiting -Schedule 'w1' -Customer 'cust-a' -AgeSeconds 3000)
                (New-Waiting -Schedule 'w2' -Customer 'cust-b' -AgeSeconds 2400)
                (New-Waiting -Schedule 'w3' -Customer 'cust-c' -AgeSeconds 1800)
            ) -Limits @{ globalMaxConcurrentDrills = 1 }
            @($result | ForEach-Object { $_.scheduleId + '=' + $_.position }) | Should -Be @('exp=0', 'req=0', 'w1=0', 'w2=1', 'w3=2')
        }
        It 'numbers the held windows in the order of the line and not in the order in which the rotation served them: the single window of a second customer is third in line' {
            $result = Invoke-Admission -Waiting @((New-Waiting -Schedule 'a1' -Customer 'cust-a' -AgeSeconds 5400), (New-Waiting -Schedule 'a2' -Customer 'cust-a' -AgeSeconds 4800), (New-Waiting -Schedule 'a3' -Customer 'cust-a' -AgeSeconds 4200), (New-Waiting -Schedule 'b1' -Customer 'cust-b' -AgeSeconds 600)) -Limits @{ perCustomerMaxConcurrentDrills = 1; globalMaxConcurrentDrills = 1 }
            @($result | ForEach-Object { $_.scheduleId + '=' + $_.position }) | Should -Be @('a1=0', 'a2=1', 'a3=2', 'b1=3')
        }
        It 'gives each decision the members runId, scheduleId, customerId, windowStartUtc, decision, reason, waitMinutes and position, in that order, and nothing else' {
            $result = Invoke-Admission -Waiting @(New-Waiting -Schedule 'w1' -Approval ([ordered]@{ required = $false; state = 'not-required'; approver = $null; decidedUtc = $null }))
            @($result[0].PSObject.Properties.Name) | Should -Be @('runId', 'scheduleId', 'customerId', 'windowStartUtc', 'decision', 'reason', 'waitMinutes', 'position')
            $result[0].windowStartUtc | Should -BeExactly (Get-InstantText -Value $script:Now.AddSeconds(-1800))
            $result[0].position | Should -BeOfType ([int])
            $result[0].runId | Should -BeExactly (Get-DrillRunId -ScheduleId 'w1' -WindowStartUtc (Get-InstantText -Value $script:Now.AddSeconds(-1800)))
        }
        It 'returns no decision for no window, the item itself for one window and two items for two, never a nested list: the list comes back plain, with no leading comma' {
            $arguments = @{ Active = @{ Global = 0 }; Limits = @{}; NowUtc = $script:Now }
            $none = Get-DrillAdmission -Waiting @() @arguments
            @($none).Count | Should -Be 0
            ($null -eq $none) | Should -BeTrue
            $one = Get-DrillAdmission -Waiting @(New-Waiting -Schedule 'w1') @arguments
            $one.GetType().FullName | Should -BeExactly 'System.Management.Automation.PSCustomObject'
            $two = Get-DrillAdmission -Waiting @((New-Waiting -Schedule 'w1' -Customer 'cust-a'), (New-Waiting -Schedule 'w2' -Customer 'cust-b')) @arguments
            $two.Count | Should -Be 2
            $two[0].GetType().FullName | Should -BeExactly 'System.Management.Automation.PSCustomObject'
            @(Invoke-Admission -Waiting @()).Count | Should -Be 0
            @(Invoke-Admission -Waiting @(New-Waiting -Schedule 'w1')).Count | Should -Be 1
        }
    }

    Context 'approval: a request that needs approval and has not got it is never admitted' {
        It 'decides <Why>: required <Required>, state <State> gives <Decision>' -ForEach $script:ApprovalOutcome {
            $approval = [ordered]@{ required = $Required; state = $State; approver = $(if ($State -in @('approved', 'rejected')) { 'approver-example' } else { $null }); decidedUtc = $(if ($State -in @('approved', 'rejected')) { '2026-10-26T03:30:00Z' } else { $null }) }
            $result = Invoke-Admission -Waiting @(New-Waiting -Schedule 'req' -Approval $approval)
            $result[0].decision | Should -BeExactly $Decision
            if ($Reason -ceq 'none') { $result[0].reason | Should -BeNullOrEmpty } else { $result[0].reason | Should -BeExactly $Reason }
        }
        It 'gives an unapproved request no slot: at a global limit of 1 the normal window behind it is admitted' {
            $result = Invoke-Admission -Waiting @((New-Waiting -Schedule 'req' -Customer 'cust-a' -AgeSeconds 3000 -Approval ([ordered]@{ required = $true; state = 'awaiting-approval'; approver = $null; decidedUtc = $null })), (New-Waiting -Schedule 'w1' -Customer 'cust-b' -AgeSeconds 600)) -Limits @{ globalMaxConcurrentDrills = 1; perCustomerMaxConcurrentDrills = 1 }
            (Get-Verdict -Result $result -Schedule 'w1').decision | Should -BeExactly 'admit'
            (Get-Verdict -Result $result -Schedule 'req').position | Should -Be 0
        }
        It 'gives an unapproved request of the same customer no slot of the customer either: the customer limit of 1 still admits that customer''s normal window' {
            $result = Invoke-Admission -Waiting @((New-Waiting -Schedule 'req' -Customer 'cust-a' -AgeSeconds 3000 -Approval ([ordered]@{ required = $true; state = 'awaiting-approval'; approver = $null; decidedUtc = $null })), (New-Waiting -Schedule 'w1' -Customer 'cust-a' -AgeSeconds 600)) -Limits @{ perCustomerMaxConcurrentDrills = 1; globalMaxConcurrentDrills = 5 }
            (Get-Verdict -Result $result -Schedule 'w1').decision | Should -BeExactly 'admit'
        }
        It 'never expires an unapproved request, however old it is: awaiting-approval and rejected stay holds after ten days' -ForEach @(@{ State = 'awaiting-approval' }, @{ State = 'rejected' }) {
            $approval = [ordered]@{ required = $true; state = $State; approver = $(if ($State -ceq 'rejected') { 'approver-example' } else { $null }); decidedUtc = $(if ($State -ceq 'rejected') { '2026-10-16T03:30:00Z' } else { $null }) }
            $result = Invoke-Admission -Waiting @(New-Waiting -Schedule 'req' -AgeSeconds (10 * 86400) -Approval $approval)
            ($result[0].decision, $result[0].reason) -join ',' | Should -BeExactly "hold,$State"
        }
        It 'starts the wait of an approved request at the decision time and not at the request time: requested five hours ago and decided ten minutes ago waits ten minutes and is admitted' {
            $approval = [ordered]@{ required = $true; state = 'approved'; approver = 'approver-example'; decidedUtc = (Get-InstantText -Value $script:Now.AddMinutes(-10)) }
            $result = Invoke-Admission -Waiting @(New-Waiting -Schedule 'req' -AgeSeconds (5 * 3600) -Approval $approval)
            ($result[0].decision, $result[0].waitMinutes) -join ',' | Should -BeExactly 'admit,10'
        }
        It 'expires an approved request that was decided longer ago than the start window, and judges the decision time and not the request time' {
            $approval = [ordered]@{ required = $true; state = 'approved'; approver = 'approver-example'; decidedUtc = (Get-InstantText -Value $script:Now.AddMinutes(-130)) }
            (Invoke-Admission -Waiting @(New-Waiting -Schedule 'req' -AgeSeconds 600 -Approval $approval))[0].decision | Should -BeExactly 'expire'
            $atEdge = [ordered]@{ required = $true; state = 'approved'; approver = 'approver-example'; decidedUtc = (Get-InstantText -Value $script:Now.AddMinutes(-120)) }
            (Invoke-Admission -Waiting @(New-Waiting -Schedule 'req' -AgeSeconds 600 -Approval $atEdge))[0].decision | Should -BeExactly 'admit'
        }
        It 'reads the decision time as a DateTime of kind Utc too (ConvertFrom-Json gives one), and falls back to the window start for an approved request that has none' {
            $decided = [datetime]::new(2026, 10, 26, 3, 50, 0, $script:Utc)
            $approval = [ordered]@{ required = $true; state = 'approved'; approver = 'approver-example'; decidedUtc = $decided }
            (Invoke-Admission -Waiting @(New-Waiting -Schedule 'req' -AgeSeconds 7000 -Approval $approval))[0].waitMinutes | Should -Be 10
            $without = [ordered]@{ required = $true; state = 'approved'; approver = 'approver-example'; decidedUtc = $null }
            (Invoke-Admission -Waiting @(New-Waiting -Schedule 'req' -AgeSeconds 1800 -Approval $without))[0].waitMinutes | Should -Be 30
        }
        It 'treats a request that needs no approval like any window: it is admitted and it expires with the start window' {
            $notRequired = [ordered]@{ required = $false; state = 'not-required'; approver = $null; decidedUtc = $null }
            (Invoke-Admission -Waiting @(New-Waiting -Schedule 'req' -AgeSeconds 600 -Approval $notRequired))[0].decision | Should -BeExactly 'admit'
            (Invoke-Admission -Waiting @(New-Waiting -Schedule 'req' -AgeSeconds 8000 -Approval $notRequired))[0].decision | Should -BeExactly 'expire'
        }
        It 'does not let the request member of a window change the shape of the decision: no requestId and no approval in the result' {
            $result = Invoke-Admission -Waiting @(New-Waiting -Schedule 'req' -Approval ([ordered]@{ required = $false; state = 'not-required'; approver = $null; decidedUtc = $null }))
            @($result[0].PSObject.Properties.Name) | Should -Not -Contain 'requestId'
            @($result[0].PSObject.Properties.Name) | Should -Not -Contain 'approval'
        }
    }

    Context 'the compute quota: off at 0 vCPUs, on with a headroom for the region of each window' {
        It 'is off without -RequiredVcpus and at 0, whatever the headroom says: no quota hold, with an empty table, a table of zero and no table at all' {
            $waiting = @(New-Waiting -Schedule 'w1')
            (Invoke-Admission -Waiting $waiting)[0].decision | Should -BeExactly 'admit'
            (Invoke-Admission -Waiting $waiting -RequiredVcpus 0 -QuotaHeadroom @{ westus = 0 })[0].decision | Should -BeExactly 'admit'
            (Invoke-Admission -Waiting $waiting -QuotaHeadroom @{})[0].decision | Should -BeExactly 'admit'
        }
        It 'admits a window whose headroom equals the requirement and holds it with the reason quota one vCPU short' {
            (Invoke-Admission -Waiting @(New-Waiting -Schedule 'w1') -RequiredVcpus 4 -QuotaHeadroom @{ westus = 4 })[0].decision | Should -BeExactly 'admit'
            $short = Invoke-Admission -Waiting @(New-Waiting -Schedule 'w1') -RequiredVcpus 4 -QuotaHeadroom @{ westus = 3 }
            ($short[0].decision, $short[0].reason, $short[0].position) -join ',' | Should -BeExactly 'hold,quota,1'
        }
        It 'holds a window for the reason quota when the headroom is <Case>' -ForEach $script:QuotaRefusedHeadroom {
            (Invoke-Admission -Waiting @(New-Waiting -Schedule 'w1') -RequiredVcpus 4 -QuotaHeadroom @{ westus = $Headroom })[0].reason | Should -BeExactly 'quota'
        }
        It 'holds a window whose headroom is unknown: a null value, a region that is not in the table, an empty table and no table at all (a capacity that cannot be shown is none)' {
            $waiting = @(New-Waiting -Schedule 'w1')
            (Invoke-Admission -Waiting $waiting -RequiredVcpus 4 -QuotaHeadroom @{ westus = $null })[0].reason | Should -BeExactly 'quota'
            (Invoke-Admission -Waiting $waiting -RequiredVcpus 4 -QuotaHeadroom @{ eastus = 100 })[0].reason | Should -BeExactly 'quota'
            (Invoke-Admission -Waiting $waiting -RequiredVcpus 4 -QuotaHeadroom @{})[0].reason | Should -BeExactly 'quota'
            (Invoke-Admission -Waiting $waiting -RequiredVcpus 4)[0].reason | Should -BeExactly 'quota'
        }
        It 'takes the vCPUs of each admitted window off the headroom of its region: a headroom of 8 and a requirement of 4 admit two windows and hold the third' {
            $result = Invoke-Admission -Waiting @((New-Waiting -Schedule 'w1' -Customer 'cust-a' -AgeSeconds 3000), (New-Waiting -Schedule 'w2' -Customer 'cust-b' -AgeSeconds 2000), (New-Waiting -Schedule 'w3' -Customer 'cust-c' -AgeSeconds 1000)) -Limits @{ globalMaxConcurrentDrills = 10 } -RequiredVcpus 4 -QuotaHeadroom @{ westus = 8 }
            @($result | ForEach-Object { $_.decision + ':' + ($_.reason ?? '-') }) | Should -Be @('admit:-', 'admit:-', 'hold:quota')
        }
        It 'keeps one headroom for each region of the windows: the region of the window decides, and a second window of the first region is held while another region is served' {
            $result = Invoke-Admission -Waiting @((New-Waiting -Schedule 'w1' -Customer 'cust-a' -AgeSeconds 3000 -Region 'westus'), (New-Waiting -Schedule 'w2' -Customer 'cust-b' -AgeSeconds 2000 -Region 'westus'), (New-Waiting -Schedule 'w3' -Customer 'cust-c' -AgeSeconds 1000 -Region 'eastus')) -Limits @{ globalMaxConcurrentDrills = 10 } -RequiredVcpus 4 -QuotaHeadroom @{ westus = 4; eastus = 4 }
            @($result | ForEach-Object { $_.decision + ':' + ($_.reason ?? '-') }) | Should -Be @('admit:-', 'hold:quota', 'admit:-')
        }
        It 'gives a window held for the quota no slot: at a global limit of 1 the window behind it, in another region, is admitted' {
            $result = Invoke-Admission -Waiting @((New-Waiting -Schedule 'w1' -Customer 'cust-a' -AgeSeconds 3000 -Region 'westus'), (New-Waiting -Schedule 'w2' -Customer 'cust-b' -AgeSeconds 2000 -Region 'eastus')) -Limits @{ globalMaxConcurrentDrills = 1 } -RequiredVcpus 4 -QuotaHeadroom @{ westus = 0; eastus = 4 }
            (Get-Verdict -Result $result -Schedule 'w1').reason | Should -BeExactly 'quota'
            (Get-Verdict -Result $result -Schedule 'w2').decision | Should -BeExactly 'admit'
        }
        It 'tests the customer limit and the global limit before the quota: the reason of a window that fails two checks is the first one' {
            $limited = Invoke-Admission -Waiting @((New-Waiting -Schedule 'w1' -AgeSeconds 3000), (New-Waiting -Schedule 'w2' -AgeSeconds 2000)) -Limits @{ perCustomerMaxConcurrentDrills = 1; globalMaxConcurrentDrills = 10 } -RequiredVcpus 4 -QuotaHeadroom @{ westus = 4 }
            (Get-Verdict -Result $limited -Schedule 'w2').reason | Should -BeExactly 'customer-limit'
            $full = Invoke-Admission -Waiting @((New-Waiting -Schedule 'w1' -Customer 'cust-a' -AgeSeconds 3000), (New-Waiting -Schedule 'w2' -Customer 'cust-b' -AgeSeconds 2000)) -Limits @{ globalMaxConcurrentDrills = 1 } -RequiredVcpus 4 -QuotaHeadroom @{ westus = 4 }
            (Get-Verdict -Result $full -Schedule 'w2').reason | Should -BeExactly 'global-limit'
        }
        It 'does not change the table of the caller: the headroom that was passed in is the headroom that comes back' {
            $table = @{ westus = 8; eastus = 4 }
            [void](Invoke-Admission -Waiting @((New-Waiting -Schedule 'w1' -Customer 'cust-a'), (New-Waiting -Schedule 'w2' -Customer 'cust-b')) -RequiredVcpus 4 -QuotaHeadroom $table)
            ($table['westus'], $table['eastus']) -join ',' | Should -BeExactly '8,4'
        }
        It 'refuses a headroom that is not a whole number of at least 0 or null, a requirement above 100000 and a negative requirement' {
            foreach ($bad in @(-1, 2.5, 'four', $true)) {
                (Get-Refusal { Invoke-Admission -Waiting @(New-Waiting -Schedule 'w1') -RequiredVcpus 4 -QuotaHeadroom @{ westus = $bad } }).Exception | Should -BeOfType ([System.ArgumentException])
            }
            (Get-Refusal { Invoke-Admission -Waiting @(New-Waiting -Schedule 'w1') -RequiredVcpus 100001 }).Refused | Should -BeTrue
            (Get-Refusal { Invoke-Admission -Waiting @(New-Waiting -Schedule 'w1') -RequiredVcpus -1 }).Refused | Should -BeTrue
        }
    }

    Context 'the arguments, the time and the purity' {
        It 'refuses a time of kind Local and a time of kind Unspecified, and accepts a time of kind Utc' {
            foreach ($kind in @([System.DateTimeKind]::Local, [System.DateTimeKind]::Unspecified)) {
                $refusal = Get-Refusal { Invoke-Admission -Waiting @(New-Waiting -Schedule 'w1') -Now ([datetime]::new(2026, 10, 26, 4, 0, 0, $kind)) }
                $refusal.Exception | Should -BeOfType ([System.ArgumentException])
                $refusal.Message | Should -Match 'NowUtc'
            }
            (Invoke-Admission -Waiting @(New-Waiting -Schedule 'w1') -Now $script:Now)[0].decision | Should -BeExactly 'admit'
        }
        It 'refuses a waiting window with <Case> with an ArgumentException that names <Name> and never repeats the value' -ForEach $script:ItemRefusal {
            $window = New-Waiting -Schedule 'w1'
            $removeName = Get-Variable -Name Remove -ValueOnly -ErrorAction SilentlyContinue
            if ($removeName -is [string]) {
                $copy = [ordered]@{}
                foreach ($property in $window.PSObject.Properties) { if ($property.Name -cne $removeName) { $copy[$property.Name] = $property.Value } }
                $window = [pscustomobject]$copy
            }
            $setting = Get-Variable -Name Set -ValueOnly -ErrorAction SilentlyContinue
            if ($setting -is [System.Collections.IDictionary]) { foreach ($key in $setting.Keys) { Add-Member -InputObject $window -NotePropertyName $key -NotePropertyValue $setting[$key] -Force } }
            $refusal = Get-Refusal { Invoke-Admission -Waiting @($window) }
            $refusal.Refused | Should -BeTrue
            $refusal.Exception | Should -BeOfType ([System.ArgumentException])
            $refusal.Message | Should -Match $Name
            $refusal.Message | Should -Not -Match 'canary'
        }
        It 'refuses two windows with one run id: a repeated run id would take two slots for one run' {
            $one = New-Waiting -Schedule 'w1'
            $refusal = Get-Refusal { Invoke-Admission -Waiting @($one, $one) }
            $refusal.Exception | Should -BeOfType ([System.ArgumentException])
            $refusal.Message | Should -Match 'runId'
        }
        It 'refuses active counts that are not whole numbers of at least 0, and an active object that has no global count' {
            foreach ($bad in @(@{ Global = -1; Customer = @{} }, @{ Global = 1.5; Customer = @{} }, @{ Global = 'one'; Customer = @{} }, @{ Customer = @{} }, @{ Global = 1; Customer = @{ 'cust-a' = -1 } }, @{ Global = 1; Customer = @{ 'cust-a' = 'x' } })) {
                (Get-Refusal { Invoke-Admission -Waiting @(New-Waiting -Schedule 'w1') -Active $bad }).Exception | Should -BeOfType ([System.ArgumentException])
            }
        }
        It 'accepts active counts as a hashtable, as an object and with no customer member' {
            (Invoke-Admission -Waiting @(New-Waiting -Schedule 'w1') -Active @{ Global = 0 })[0].decision | Should -BeExactly 'admit'
            (Invoke-Admission -Waiting @(New-Waiting -Schedule 'w1') -Active ([pscustomobject]@{ Global = 0; Customer = @{} }))[0].decision | Should -BeExactly 'admit'
        }
        It 'gives the same answer on every call and does not change what it is given: the windows, the limits and the active counts are the same afterwards' {
            $waiting = @((New-Waiting -Schedule 'w1' -Customer 'cust-a' -AgeSeconds 3000), (New-Waiting -Schedule 'w2' -Customer 'cust-a' -AgeSeconds 2000))
            $limits = @{ perCustomerMaxConcurrentDrills = 1; globalMaxConcurrentDrills = 2 }
            $active = @{ Global = 1; Customer = @{ 'cust-b' = 1 } }
            $before = ConvertTo-Json -InputObject @($waiting, $limits, $active) -Compress -Depth 6
            $first = ConvertTo-Json -InputObject (Invoke-Admission -Waiting $waiting -Limits $limits -Active $active) -Compress -Depth 4
            Start-Sleep -Milliseconds 1100
            $second = ConvertTo-Json -InputObject (Invoke-Admission -Waiting $waiting -Limits $limits -Active $active) -Compress -Depth 4
            $second | Should -BeExactly $first
            ConvertTo-Json -InputObject @($waiting, $limits, $active) -Compress -Depth 6 | Should -BeExactly $before
        }
        It 'judges every window against the time that it is given and never against the clock: the same window is admitted at the tick and expired five years later' {
            (Invoke-Admission -Waiting @(New-Waiting -Schedule 'w1' -AgeSeconds 7200) -Now $script:Now)[0].decision | Should -BeExactly 'admit'
            (Invoke-Admission -Waiting @(New-Waiting -Schedule 'w1' -AgeSeconds 7200) -Now $script:Now.AddYears(5))[0].decision | Should -BeExactly 'expire'
        }
    }

    Context 'the scenarios of tests/drill-lifecycle/fixtures/queue, each run with the window starts as DateTime values (what ConvertFrom-Json gives) and as text' {
        It 'gives the decisions, the reasons, the waits and the positions of <File> in both forms of the start' -ForEach @(
            @{ File = 'scenario-two-customers-over-global-limit' }
            @{ File = 'scenario-fairness-three-and-one' }
            @{ File = 'scenario-expiry-boundary' }
            @{ File = 'scenario-approval' }
        ) {
            foreach ($asText in @($false, $true)) {
                $loaded = Read-Scenario -Name $File -TextStarts:$asText
                $result = @(Get-DrillAdmission -Waiting $loaded.Waiting -Active $loaded.Active -Limits $loaded.Limits -NowUtc $loaded.Now)
                $result.Count | Should -Be $loaded.Expected.Count
                for ($index = 0; $index -lt $result.Count; $index++) {
                    $want = $loaded.Expected[$index]
                    $result[$index].scheduleId | Should -BeExactly $want.scheduleId
                    $result[$index].decision | Should -BeExactly $want.decision
                    if ($null -eq $want.reason) { $result[$index].reason | Should -BeNullOrEmpty } else { $result[$index].reason | Should -BeExactly $want.reason }
                    $result[$index].waitMinutes | Should -Be $want.waitMinutes -Because "$($want.scheduleId) wait"
                    $result[$index].position | Should -Be $want.position -Because "$($want.scheduleId) position"
                }
            }
        }
    }
}

BeforeDiscovery {
    $script:NotRunningState = @(
        @{ Case = 'completed'; State = 'completed' }
        @{ Case = 'failed'; State = 'failed' }
        @{ Case = 'Running with a capital letter'; State = 'Running' }
        @{ Case = 'RUNNING in capitals'; State = 'RUNNING' }
        @{ Case = 'running with a trailing space'; State = 'running ' }
        @{ Case = 'an empty state'; State = '' }
    )
    $script:ClaimAge = @(
        @{ Seconds = 17939; Counted = $true; Why = '299 minutes 59 seconds old: still running' }
        @{ Seconds = 18000; Counted = $false; Why = '300 minutes old: stale' }
        @{ Seconds = 18001; Counted = $false; Why = '300 minutes 1 second old: stale' }
        @{ Seconds = 0; Counted = $true; Why = 'claimed at the tick' }
        @{ Seconds = -600; Counted = $true; Why = 'claimed ten minutes ahead of the tick (clock skew)' }
        @{ Seconds = 86400; Counted = $false; Why = 'a day old' }
    )
    $script:UnreadableClaim = @(
        @{ Case = 'no claim tag'; Form = 'missing' }
        @{ Case = 'a claim that is not an instant'; Form = 'garbage' }
        @{ Case = 'a claim with an offset (text)'; Form = 'offset' }
        @{ Case = 'a claim with a fraction of a second'; Form = 'fraction' }
        @{ Case = 'a claim that arrives as a DateTime of kind Local'; Form = 'local' }
        @{ Case = 'a claim that is a number'; Form = 'number' }
    )
    $script:ExecutionStatus = @(
        @{ Status = 'Running'; Counted = 1 }
        @{ Status = 'Processing'; Counted = 1 }
        @{ Status = 'Succeeded'; Counted = 0 }
        @{ Status = 'Failed'; Counted = 0 }
        @{ Status = 'Stopped'; Counted = 0 }
        @{ Status = 'Degraded'; Counted = 0 }
        @{ Status = 'Unknown'; Counted = 0 }
        @{ Status = 'running'; Counted = 0 }
        @{ Status = 'RUNNING'; Counted = 0 }
        @{ Status = 'processing'; Counted = 0 }
        @{ Status = 'Running '; Counted = 0 }
        @{ Status = ''; Counted = 0 }
    )
    $script:LargerOfSources = @(
        @{ Markers = 1; Executions = 3; Expected = 3 }
        @{ Markers = 3; Executions = 1; Expected = 3 }
        @{ Markers = 2; Executions = 2; Expected = 2 }
        @{ Markers = 0; Executions = 0; Expected = 0 }
        @{ Markers = 0; Executions = 2; Expected = 2 }
        @{ Markers = 2; Executions = 0; Expected = 2 }
    )
    $script:ExecutionFailure = @(
        @{ Case = 'a 403'; Status = 403 }
        @{ Case = 'a 429'; Status = 429 }
        @{ Case = 'a 500'; Status = 500 }
    )
    $script:BadStartRun = @(
        @{ Case = 'a run id that is not a drill run id'; RunId = 'canary-run' }
        @{ Case = 'a run id in capital letters'; RunId = 'DR-20261026-0A1B2C3D' }
        @{ Case = 'no run id'; RunId = '' }
    )
    $script:HeadroomCase = @(
        @{ Case = 'a limit of 100 and 4 used'; Limit = 100; Used = 4; Expected = 96 }
        @{ Case = 'a limit that is used up'; Limit = 100; Used = 100; Expected = 0 }
        @{ Case = 'a limit that is exceeded (the service can show it): the headroom is 0, never negative'; Limit = 100; Used = 120; Expected = 0 }
        @{ Case = 'a limit of 0'; Limit = 0; Used = 0; Expected = 0 }
    )
    $script:UnknownHeadroom = @(
        @{ Case = 'an entry whose name is Cores in another letter case'; Name = 'Cores'; Unit = 'Count' }
        @{ Case = 'an entry of the family quota and not the total (standardDSv5Family)'; Name = 'standardDSv5Family'; Unit = 'Count' }
        @{ Case = 'an entry named cores whose unit is not Count'; Name = 'cores'; Unit = 'Percent' }
        @{ Case = 'an entry named cores whose unit is in another letter case'; Name = 'cores'; Unit = 'count' }
    )
}

Describe 'Get-ActiveDrills: the marker groups that run and are not stale, the runner executions and the starts of the tick' {
    BeforeAll {
        # What the mocks answer, kept in a global variable: the mock body runs in the scope of the module and does not see the variables of this file.
        function New-FakeWorld {
            [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
            [CmdletBinding()]
            param()
            $world = [pscustomobject]@{
                GraphCall      = [System.Collections.Generic.List[object]]::new()
                RestCall       = [System.Collections.Generic.List[object]]::new()
                GraphRows      = @()
                GraphTruncated = $false
                GraphHasRows   = $true
                GraphFail      = 0
                Executions     = $null
                ExecutionsFail = 0
                Usage          = @{}
                UsageFail      = @{}
            }
            Set-Variable -Name DrillS6QueueFake -Scope Global -Value $world
            $world
        }
        function Invoke-Active {
            [CmdletBinding()]
            param([datetime]$Now, [object[]]$Start, [int]$MaxRunMinutes, [string]$RunnerJobId = $script:JobId)
            $arguments = @{ Context = (New-QueueContext); SubscriptionId = $script:Sub; RunnerJobId = $RunnerJobId; NowUtc = $(if ($PSBoundParameters.ContainsKey('Now')) { $Now } else { $script:Now }) }
            if ($PSBoundParameters.ContainsKey('Start')) { $arguments['Start'] = $Start }
            if ($PSBoundParameters.ContainsKey('MaxRunMinutes')) { $arguments['MaxRunMinutes'] = $MaxRunMinutes }
            Get-ActiveDrills @arguments
        }

        Mock Invoke-ScanAzGraph -ModuleName DrillQueue -MockWith {
            $world = Get-Variable -Name DrillS6QueueFake -Scope Global -ValueOnly
            $subscription = Get-Variable -Name SubscriptionId -ValueOnly -ErrorAction SilentlyContinue
            $world.GraphCall.Add([pscustomobject]@{ Query = $Query; SubscriptionId = $subscription; Context = $Context })
            if ($world.GraphFail -gt 0) {
                $exception = [ScanAzRestFailed]::new(1, $world.GraphFail, 'Failure', [string[]]@(), "az rest failed: status $($world.GraphFail).")
                throw [System.Management.Automation.ErrorRecord]::new($exception, 'ScanAzRestFailed', [System.Management.Automation.ErrorCategory]::InvalidOperation, $null)
            }
            if (-not $world.GraphHasRows) { return [pscustomobject]@{ Truncated = $false } }
            [pscustomobject]@{ Rows = @($world.GraphRows); Truncated = $world.GraphTruncated }
        }
        Mock Invoke-ScanAzRest -ModuleName DrillQueue -MockWith {
            $world = Get-Variable -Name DrillS6QueueFake -Scope Global -ValueOnly
            $method = Get-Variable -Name Method -ValueOnly -ErrorAction SilentlyContinue
            if ($method -isnot [string]) { $method = 'GET' }
            $body = Get-Variable -Name Body -ValueOnly -ErrorAction SilentlyContinue
            $world.RestCall.Add([pscustomobject]@{ Method = $method; Uri = $Uri; Context = $Context; HasBody = ($null -ne $body) })
            $path = ($Uri -split '\?')[0]
            if ($path -match '/providers/Microsoft\.App/jobs/[^/]+/executions$') {
                if ($world.ExecutionsFail -gt 0) {
                    $exception = [ScanAzRestFailed]::new(1, $world.ExecutionsFail, 'Failure', [string[]]@(), "az rest failed: status $($world.ExecutionsFail).")
                    throw [System.Management.Automation.ErrorRecord]::new($exception, 'ScanAzRestFailed', [System.Management.Automation.ErrorCategory]::InvalidOperation, $null)
                }
                return $world.Executions
            }
            if ($path -match '/providers/Microsoft\.Compute/locations/(?<region>[^/]+)/usages$') {
                $region = $Matches['region']
                if ($world.UsageFail.ContainsKey($region)) {
                    $exception = [ScanAzRestFailed]::new(1, [int]$world.UsageFail[$region], 'Failure', [string[]]@(), "az rest failed: status $($world.UsageFail[$region]).")
                    throw [System.Management.Automation.ErrorRecord]::new($exception, 'ScanAzRestFailed', [System.Management.Automation.ErrorCategory]::InvalidOperation, $null)
                }
                return $world.Usage[$region]
            }
            throw "the fake has no answer for $method $path"
        }
    }
    BeforeEach {
        $script:World = New-FakeWorld
    }
    AfterAll {
        Remove-Variable -Name DrillS6QueueFake -Scope Global -ErrorAction SilentlyContinue
    }

    Context 'the marker groups (Resource Graph)' {
        It 'reads the marker groups with one query that is constant text (resourcecontainers, the prefix of the run groups, name and tags), scoped to the subscription, with the call context and no value of the caller in it' {
            $script:World.GraphRows = @(New-MarkerRow -Seed 'a1')
            [void](Invoke-Active)
            [void](Invoke-Active -RunnerJobId ($script:JobId -replace 'runner', 'other'))
            $script:World.GraphCall.Count | Should -Be 2
            $script:World.GraphCall[0].Query | Should -BeExactly $script:World.GraphCall[1].Query
            $query = $script:World.GraphCall[0].Query
            $query | Should -Match '^resourcecontainers \| where type =~ ''microsoft\.resources/subscriptions/resourcegroups'' \| where name startswith ''rg-forge-dt-dr-'' \| project name, tags$'
            $query | Should -Not -Match ([regex]::Escape($script:Sub))
            $query | Should -Not -Match 'ca-forge-lc'
            $script:World.GraphCall[0].SubscriptionId | Should -BeExactly $script:Sub
            $script:World.GraphCall[0].Context.WorkspaceResourceId | Should -BeExactly $script:Workspace
        }
        It 'counts a marker that is running and fresh as one drill of its customer, and returns the members Global, Customer, Marker, Execution, ExecutionState and Stale' {
            $script:World.GraphRows = @(New-MarkerRow -Seed 'a1' -Customer 'cust-a')
            $script:World.Executions = New-ExecutionList
            $active = Invoke-Active
            @($active.PSObject.Properties.Name) | Should -Be @('Global', 'Customer', 'Marker', 'Execution', 'ExecutionState', 'Stale')
            ($active.Global, $active.Marker, $active.Execution, $active.Stale) -join ',' | Should -BeExactly '1,1,0,0'
            $active.Customer['cust-a'] | Should -Be 1
            $active.Customer.Count | Should -Be 1
            $active.ExecutionState | Should -BeExactly 'read'
        }
        It 'does not count a marker whose state is <Case>: only the exact word running is a running drill (the compare is ordinal)' -ForEach $script:NotRunningState {
            $script:World.GraphRows = @(New-MarkerRow -Seed 'a1' -State $State)
            $script:World.Executions = New-ExecutionList
            $active = Invoke-Active
            ($active.Marker, $active.Global, $active.Stale) -join ',' | Should -BeExactly '0,0,0'
            $active.Customer.Count | Should -Be 0
        }
        It 'does not count a group that has no state tag at all, a row with no tags and a row that is null' {
            $script:World.GraphRows = @((New-MarkerRow -Seed 'a1' -Without @('forge-run-state')), [pscustomobject]@{ name = 'rg-forge-dt-dr-20261026-00000001' }, $null)
            $script:World.Executions = New-ExecutionList
            (Invoke-Active).Marker | Should -Be 0
        }
        It 'reads the names of the tags without regard to letter case (Azure does) and the value of the state exactly' {
            $script:World.GraphRows = @(New-MarkerRow -Seed 'a1' -StateKey 'Forge-Run-State')
            $script:World.Executions = New-ExecutionList
            (Invoke-Active).Marker | Should -Be 1
        }
        It 'judges a claim that is <Why> as <Counted>: a marker is stale when its claim plus the 300 minutes of the default has passed (299:59 active, 300:00 stale)' -ForEach $script:ClaimAge {
            $script:World.GraphRows = @(New-MarkerRow -Seed 'a1' -ClaimAgeSeconds $Seconds)
            $script:World.Executions = New-ExecutionList
            $active = Invoke-Active
            $active.Marker | Should -Be $(if ($Counted) { 1 } else { 0 })
            $active.Stale | Should -Be $(if ($Counted) { 0 } else { 1 })
        }
        It 'uses the -MaxRunMinutes that it is given for the stale bound: with 60 minutes a claim 59:59 old is active and one 60:00 old is stale' {
            $script:World.GraphRows = @((New-MarkerRow -Seed 'a1' -ClaimAgeSeconds 3599), (New-MarkerRow -Seed 'a2' -ClaimAgeSeconds 3600))
            $script:World.Executions = New-ExecutionList
            $active = Invoke-Active -MaxRunMinutes 60
            ($active.Marker, $active.Stale) -join ',' | Should -BeExactly '1,1'
            $default = Invoke-Active
            ($default.Marker, $default.Stale) -join ',' | Should -BeExactly '2,0' -Because 'with the default of 300 minutes both are fresh'
        }
        It 'counts a marker whose claim cannot be read as running, whatever the claim is (<Case>): a dead run that cannot be told from a running one is never ignored' -ForEach $script:UnreadableClaim {
            $script:World.GraphRows = @(New-MarkerRow -Seed 'a1' -ClaimForm $Form -ClaimAgeSeconds 999999)
            $script:World.Executions = New-ExecutionList
            $active = Invoke-Active
            ($active.Marker, $active.Stale) -join ',' | Should -BeExactly '1,0'
        }
        It 'reads a claim that arrives as a DateTime of kind Utc (what ConvertFrom-Json gives) and one that arrives as the strict text, to the same answer' {
            $fromJson = New-MarkerRow -Seed 'a1' -ClaimAgeSeconds 18000
            $fromJson.tags.'forge-claimed-utc' | Should -BeOfType ([datetime])
            $asText = New-MarkerRow -Seed 'a2' -ClaimAgeSeconds 18000
            $asText.tags.'forge-claimed-utc' = $script:Now.AddSeconds(-18000).ToString('yyyy-MM-dd\THH:mm:ss\Z', [System.Globalization.CultureInfo]::InvariantCulture)
            $asText.tags.'forge-claimed-utc' | Should -BeOfType ([string])
            $script:World.GraphRows = @($fromJson, $asText)
            $script:World.Executions = New-ExecutionList
            $active = Invoke-Active
            ($active.Marker, $active.Stale) -join ',' | Should -BeExactly '0,2'
        }
        It 'counts a marker for its customer by the customer tag, and a marker without a usable customer tag for the global number only (no tag, a tag with a space)' {
            $script:World.GraphRows = @((New-MarkerRow -Seed 'a1' -Customer 'cust-a'), (New-MarkerRow -Seed 'a2' -Customer 'cust-a'), (New-MarkerRow -Seed 'b1' -Customer 'cust-b'), (New-MarkerRow -Seed 'n1' -Without @('forge-customer-id')), (New-MarkerRow -Seed 'n2' -Customer 'not valid'))
            $script:World.Executions = New-ExecutionList
            $active = Invoke-Active
            ($active.Marker, $active.Global) -join ',' | Should -BeExactly '5,5'
            ($active.Customer['cust-a'], $active.Customer['cust-b'], $active.Customer.Count) -join ',' | Should -BeExactly '2,1,2'
        }
        It 'keeps the customer ids apart by their exact spelling (a customer in another letter case is another customer)' {
            $script:World.GraphRows = @((New-MarkerRow -Seed 'a1' -Customer 'Cust-A'), (New-MarkerRow -Seed 'a2' -Customer 'cust-a'))
            $script:World.Executions = New-ExecutionList
            $active = Invoke-Active
            ($active.Customer['Cust-A'], $active.Customer['cust-a'], $active.Customer.Count) -join ',' | Should -BeExactly '1,1,2'
        }
        It 'reads the synthetic rows of fixtures/queue/markers-synthetic.json: three running drills, one stale, one customer each for two customers' {
            $fixture = ConvertFrom-Json -InputObject ([System.IO.File]::ReadAllText((Join-Path $script:FixtureDir 'markers-synthetic.json')))
            $script:World.GraphRows = @($fixture.rows)
            $script:World.Executions = New-ExecutionList
            $active = Invoke-Active -Now ([datetime]$fixture.nowUtc)
            ($active.Marker, $active.Stale) -join ',' | Should -BeExactly "$($fixture.expected.marker),$($fixture.expected.stale)"
            $active.Customer['contoso-demo'] | Should -Be $fixture.expected.customer.'contoso-demo'
            $active.Customer['fabrikam-demo'] | Should -Be $fixture.expected.customer.'fabrikam-demo'
        }
    }

    Context 'the starts of the tick are united with the markers by run id' {
        It 'counts a start that has no marker yet (the marker group lags behind a start), for the customer of the window' {
            $script:World.GraphRows = @()
            $script:World.Executions = New-ExecutionList
            $active = Invoke-Active -Start @([pscustomobject]@{ runId = (Get-SeedRunId -Seed 's1'); customerId = 'cust-a' })
            ($active.Marker, $active.Global) -join ',' | Should -BeExactly '1,1'
            $active.Customer['cust-a'] | Should -Be 1
        }
        It 'counts a drill once when it is both a start and a marker (the union is by run id, not a sum)' {
            $script:World.GraphRows = @(New-MarkerRow -Seed 's1' -Customer 'cust-a')
            $script:World.Executions = New-ExecutionList
            $active = Invoke-Active -Start @([pscustomobject]@{ runId = (Get-SeedRunId -Seed 's1'); customerId = 'cust-a' })
            ($active.Marker, $active.Global) -join ',' | Should -BeExactly '1,1'
            $active.Customer['cust-a'] | Should -Be 1
        }
        It 'counts a start and a different marker as two, and a marker that has no customer takes the customer of the start with the same run id' {
            $script:World.GraphRows = @((New-MarkerRow -Seed 's1' -Without @('forge-customer-id')), (New-MarkerRow -Seed 'm1' -Customer 'cust-b'))
            $script:World.Executions = New-ExecutionList
            $active = Invoke-Active -Start @([pscustomobject]@{ runId = (Get-SeedRunId -Seed 's1'); customerId = 'cust-a' })
            ($active.Marker, $active.Global) -join ',' | Should -BeExactly '2,2'
            ($active.Customer['cust-a'], $active.Customer['cust-b']) -join ',' | Should -BeExactly '1,1'
        }
        It 'unites by the name of the group without regard to letter case, and counts two different starts twice' {
            $upper = New-MarkerRow -Seed 's1' -Customer 'cust-a'
            $upper.name = $upper.name.ToUpperInvariant()
            $script:World.GraphRows = @($upper)
            $script:World.Executions = New-ExecutionList
            $active = Invoke-Active -Start @([pscustomobject]@{ runId = (Get-SeedRunId -Seed 's1'); customerId = 'cust-a' }, [pscustomobject]@{ runId = (Get-SeedRunId -Seed 's2'); customerId = 'cust-a' })
            ($active.Marker, $active.Customer['cust-a']) -join ',' | Should -BeExactly '2,2'
        }
        It 'refuses a start with <Case> before it reads anything' -ForEach $script:BadStartRun {
            $refusal = Get-Refusal { Invoke-Active -Start @([pscustomobject]@{ runId = $RunId; customerId = 'cust-a' }) }
            $refusal.Exception | Should -BeOfType ([System.ArgumentException])
            $refusal.Message | Should -Not -Match 'canary'
            $script:World.GraphCall.Count | Should -Be 0
            $script:World.RestCall.Count | Should -Be 0
        }
    }

    Context 'the runner executions (the job list of the Container Apps API)' {
        It 'reads one page of the executions of the runner job with a GET, the api-version of the table and the call context' {
            $script:World.Executions = New-ExecutionList -Status @('Running')
            [void](Invoke-Active)
            $script:World.RestCall.Count | Should -Be 1
            $script:World.RestCall[0].Method | Should -BeExactly 'GET'
            $script:World.RestCall[0].HasBody | Should -BeFalse
            $script:World.RestCall[0].Uri | Should -BeExactly "$($script:JobId)/executions?api-version=$($script:ApiJobs)"
            $script:World.RestCall[0].Context.SubscriptionId | Should -BeExactly $script:Sub
        }
        It 'counts an execution whose status is <Status> as <Counted>: only Running and Processing are running, compared ordinally' -ForEach $script:ExecutionStatus {
            $script:World.Executions = New-ExecutionList -Status @($Status)
            $active = Invoke-Active
            $active.Execution | Should -Be $Counted
        }
        It 'counts the executions of the documented list, fixtures/queue/executions-documented.json (seven statuses): two are running' {
            $script:World.Executions = ConvertFrom-Json -InputObject ([System.IO.File]::ReadAllText((Join-Path $script:FixtureDir 'executions-documented.json')))
            $active = Invoke-Active
            ($active.Execution, $active.ExecutionState, $active.Global) -join ',' | Should -BeExactly '2,read,2'
        }
        It 'does not count an execution that has no status, a status that is not a text and an item that is not an object' {
            $script:World.Executions = ConvertFrom-Json -InputObject '{"value":[{"name":"a","properties":{}},{"name":"b"},{"name":"c","properties":{"status":7}},null,5,{"name":"d","properties":{"status":"Running"}}]}'
            $active = Invoke-Active
            ($active.Execution, $active.ExecutionState) -join ',' | Should -BeExactly '1,read'
        }
        It 'takes the larger of the two sources as the global count: <Markers> markers and <Executions> executions give <Expected>' -ForEach $script:LargerOfSources {
            $script:World.GraphRows = @(for ($index = 0; $index -lt $Markers; $index++) { New-MarkerRow -Seed "m$index" -Customer 'cust-a' })
            $script:World.Executions = New-ExecutionList -Status @(for ($index = 0; $index -lt $Executions; $index++) { 'Running' })
            $active = Invoke-Active
            $active.Global | Should -Be $Expected
            $active.Marker | Should -Be $Markers
            $active.Execution | Should -Be $Executions
            $active.Customer.Count | Should -Be $(if ($Markers -gt 0) { 1 } else { 0 })
        }
        It 'never takes the executions as a customer count: they carry no customer, so a customer limit rests on the markers alone' {
            $script:World.GraphRows = @()
            $script:World.Executions = New-ExecutionList -Status @('Running', 'Running')
            $active = Invoke-Active
            $active.Global | Should -Be 2
            $active.Customer.Count | Should -Be 0
        }
        It 'marks the list partial when it holds a nextLink, counts the first page and does not follow the link' {
            $script:World.Executions = New-ExecutionList -Status @('Running', 'Running') -NextLink
            $active = Invoke-Active
            ($active.Execution, $active.ExecutionState, $active.Global) -join ',' | Should -BeExactly '2,partial,2'
            $script:World.RestCall.Count | Should -Be 1
        }
        It 'counts 0 for the executions and names it unreadable when the read fails with <Case>, and still answers from the markers' -ForEach $script:ExecutionFailure {
            $script:World.GraphRows = @(New-MarkerRow -Seed 'a1' -Customer 'cust-a')
            $script:World.ExecutionsFail = $Status
            $active = Invoke-Active
            ($active.Execution, $active.ExecutionState, $active.Global, $active.Marker) -join ',' | Should -BeExactly '0,unreadable,1,1'
        }
        It 'counts 0 and names the list unreadable when the answer is empty or has no value member, and reads a value of null as an empty list' {
            $script:World.GraphRows = @()
            $script:World.Executions = $null
            (Invoke-Active).ExecutionState | Should -BeExactly 'unreadable'
            $script:World.Executions = ConvertFrom-Json -InputObject '{"nextLink":null}'
            (Invoke-Active).ExecutionState | Should -BeExactly 'unreadable'
            $script:World.Executions = ConvertFrom-Json -InputObject '{"value":[]}'
            $empty = Invoke-Active
            ($empty.ExecutionState, $empty.Execution) -join ',' | Should -BeExactly 'read,0'
        }
    }

    Context 'an active set that cannot be read is never read as an empty one (fail closed)' {
        It 'throws a DrillQueueError with the reason active-unreadable when the marker query fails, and reads no executions' -ForEach @(@{ Status = 403 }, @{ Status = 429 }, @{ Status = 500 }) {
            $script:World.GraphFail = $Status
            $refusal = Get-Refusal { Invoke-Active }
            $refusal.Refused | Should -BeTrue
            $refusal.Exception | Should -BeOfType ([DrillQueueError])
            $refusal.Reason | Should -BeExactly 'active-unreadable'
            $refusal.Message | Should -Not -Match $script:Sub
            $script:World.RestCall.Count | Should -Be 0
        }
        It 'throws active-unreadable when the marker answer is truncated: a count that may be short is no count' {
            $script:World.GraphRows = @(New-MarkerRow -Seed 'a1')
            $script:World.GraphTruncated = $true
            (Get-Refusal { Invoke-Active }).Reason | Should -BeExactly 'active-unreadable'
            $script:World.RestCall.Count | Should -Be 0
        }
        It 'throws active-unreadable when the marker answer has no Rows member' {
            $script:World.GraphHasRows = $false
            (Get-Refusal { Invoke-Active }).Reason | Should -BeExactly 'active-unreadable'
        }
        It 'refuses a time of kind Local, a stale bound outside 60 to 10080 minutes and a runner job id that is not a job, each before any call' {
            (Get-Refusal { Invoke-Active -Now ([datetime]::new(2026, 10, 26, 4, 0, 0, [System.DateTimeKind]::Local)) }).Exception | Should -BeOfType ([System.ArgumentException])
            (Get-Refusal { Invoke-Active -MaxRunMinutes 59 }).Refused | Should -BeTrue
            (Get-Refusal { Invoke-Active -MaxRunMinutes 10081 }).Refused | Should -BeTrue
            (Get-Refusal { Invoke-Active -RunnerJobId '/subscriptions/x' }).Reason | Should -BeExactly 'job-id'
            $script:World.GraphCall.Count | Should -Be 0
            $script:World.RestCall.Count | Should -Be 0
        }
        It 'accepts the smallest and the largest stale bound, 60 and 10080 minutes' {
            $script:World.Executions = New-ExecutionList
            { [void](Invoke-Active -MaxRunMinutes 60) } | Should -Not -Throw
            { [void](Invoke-Active -MaxRunMinutes 10080) } | Should -Not -Throw
        }
    }

    Context 'the rule is the one of the sweeper, and the tag names are the ones that DrillSchedule.psm1 writes' {
        It 'uses the tag names that DrillSchedule.psm1 writes for the claim: forge-run-state, forge-claimed-utc and forge-customer-id (read from its source, so that a rename there shows here)' {
            $source = [System.IO.File]::ReadAllText((Join-Path $script:LibDir 'DrillSchedule.psm1'))
            $source | Should -Match '\$script:RunStateKey = ''forge-run-state'''
            $source | Should -Match '\$script:ClaimedUtcKey = ''forge-claimed-utc'''
            $source | Should -Match '\$script:CustomerIdKey = ''forge-customer-id'''
            $mine = [System.IO.File]::ReadAllText($script:ModulePath)
            $mine | Should -Match '\$script:RunStateKey = ''forge-run-state'''
            $mine | Should -Match '\$script:ClaimedUtcKey = ''forge-claimed-utc'''
            $mine | Should -Match '\$script:CustomerIdKey = ''forge-customer-id'''
        }
    }
}

Describe 'Get-ComputeUsage and Get-DrillQuotaHeadroom: the regional vCPU quota that the queue reads when the job is given -RequiredVcpus' {
    BeforeAll {
        $script:UsageSub = '00000000-0000-0000-0000-000000000000'
        $script:ApiUsages = Get-DrillApiVersion -Name computeUsages
        $script:QuotaFixture = Join-Path $script:RepoRoot 'tests' 'drill-lifecycle' 'fixtures' 'quota' 'compute-usages.json'
        function New-UsageEntry {
            [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
            [CmdletBinding()]
            param([string]$Name = 'cores', [object]$Current = 4, [object]$Limit = 100, [string]$Unit = 'Count')
            [pscustomobject]@{ currentValue = $Current; limit = $Limit; name = [pscustomobject]@{ localizedValue = "Synthetic $Name"; value = $Name }; unit = $Unit }
        }
        function New-UsageContext {
            [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
            [CmdletBinding()]
            param()
            New-DrillCallContext -DeadlineUtc ([datetime]::UtcNow.AddHours(1)) -SubscriptionId $script:UsageSub
        }
        function New-UsageWorld {
            [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
            [CmdletBinding()]
            param()
            $world = [pscustomobject]@{
                GraphCall = [System.Collections.Generic.List[object]]::new(); RestCall = [System.Collections.Generic.List[object]]::new()
                GraphRows = @(); GraphTruncated = $false; GraphHasRows = $true; GraphFail = 0; Executions = $null; ExecutionsFail = 0; Usage = @{}; UsageFail = @{}
            }
            Set-Variable -Name DrillS6QueueFake -Scope Global -Value $world
            $world
        }
        Mock Invoke-ScanAzRest -ModuleName DrillQueue -MockWith {
            $world = Get-Variable -Name DrillS6QueueFake -Scope Global -ValueOnly
            $method = Get-Variable -Name Method -ValueOnly -ErrorAction SilentlyContinue
            if ($method -isnot [string]) { $method = 'GET' }
            $world.RestCall.Add([pscustomobject]@{ Method = $method; Uri = $Uri; Context = $Context })
            $path = ($Uri -split '\?')[0]
            if ($path -match '/providers/Microsoft\.Compute/locations/(?<region>[^/]+)/usages$') {
                $region = $Matches['region']
                if ($world.UsageFail.ContainsKey($region)) {
                    $exception = [ScanAzRestFailed]::new(1, [int]$world.UsageFail[$region], 'Failure', [string[]]@(), "az rest failed: status $($world.UsageFail[$region]).")
                    throw [System.Management.Automation.ErrorRecord]::new($exception, 'ScanAzRestFailed', [System.Management.Automation.ErrorCategory]::InvalidOperation, $null)
                }
                return $world.Usage[$region]
            }
            throw "the fake has no answer for $method $path"
        }
    }
    BeforeEach {
        $script:UsageWorld = New-UsageWorld
    }
    AfterAll {
        Remove-Variable -Name DrillS6QueueFake -Scope Global -ErrorAction SilentlyContinue
    }

    Context 'Get-ComputeUsage: one read of the usages of a region' {
        It 'reads the usages of the region with one GET (the api-version of the table, the call context, no body) and returns the entries as a plain list' {
            $script:UsageWorld.Usage['westus'] = ConvertFrom-Json -InputObject ([System.IO.File]::ReadAllText($script:QuotaFixture))
            $entry = @(Get-ComputeUsage -Context (New-UsageContext) -SubscriptionId $script:UsageSub -Region 'westus')
            $entry.Count | Should -Be 3
            $script:UsageWorld.RestCall.Count | Should -Be 1
            $script:UsageWorld.RestCall[0].Method | Should -BeExactly 'GET'
            $script:UsageWorld.RestCall[0].Uri | Should -BeExactly "/subscriptions/$($script:UsageSub)/providers/Microsoft.Compute/locations/westus/usages?api-version=$($script:ApiUsages)"
            $script:UsageWorld.RestCall[0].Context.SubscriptionId | Should -BeExactly $script:UsageSub
            $direct = Get-ComputeUsage -Context (New-UsageContext) -SubscriptionId $script:UsageSub -Region 'westus'
            $direct.Count | Should -Be 3
            $direct[0].name.value | Should -BeExactly 'standardDSv5Family'
        }
        It 'returns one entry as the entry itself and an empty list as nothing, never a nested list' {
            $script:UsageWorld.Usage['westus'] = ConvertFrom-Json -InputObject '{"value":[{"currentValue":1,"limit":2,"name":{"value":"cores"},"unit":"Count"}]}'
            $one = Get-ComputeUsage -Context (New-UsageContext) -SubscriptionId $script:UsageSub -Region 'westus'
            $one.name.value | Should -BeExactly 'cores'
            $script:UsageWorld.Usage['westus'] = ConvertFrom-Json -InputObject '{"value":[]}'
            @(Get-ComputeUsage -Context (New-UsageContext) -SubscriptionId $script:UsageSub -Region 'westus').Count | Should -Be 0
        }
        It 'throws a DrillQueueError with the reason usage-unreadable when the read fails (<Status>), when there is no answer and when the answer has no value member' -ForEach @(@{ Status = 403 }, @{ Status = 429 }, @{ Status = 500 }) {
            $script:UsageWorld.UsageFail['westus'] = $Status
            $refusal = Get-Refusal { Get-ComputeUsage -Context (New-UsageContext) -SubscriptionId $script:UsageSub -Region 'westus' }
            $refusal.Exception | Should -BeOfType ([DrillQueueError])
            $refusal.Reason | Should -BeExactly 'usage-unreadable'
            $script:UsageWorld.UsageFail.Clear()
            $script:UsageWorld.Usage['westus'] = $null
            (Get-Refusal { Get-ComputeUsage -Context (New-UsageContext) -SubscriptionId $script:UsageSub -Region 'westus' }).Reason | Should -BeExactly 'usage-unreadable'
            $script:UsageWorld.Usage['westus'] = ConvertFrom-Json -InputObject '{"nextLink":null}'
            (Get-Refusal { Get-ComputeUsage -Context (New-UsageContext) -SubscriptionId $script:UsageSub -Region 'westus' }).Reason | Should -BeExactly 'usage-unreadable'
        }
        It 'refuses a region that could change the path (<Case>) and a subscription id that is not a GUID, before it calls anything' -ForEach @(
            @{ Case = 'a path segment'; Region = 'westus/../x' }
            @{ Case = 'capital letters'; Region = 'WestUS' }
            @{ Case = 'a space'; Region = 'west us' }
            @{ Case = 'the empty text'; Region = '' }
            @{ Case = 'a query'; Region = 'westus?x=1' }
        ) {
            $refusal = Get-Refusal { Get-ComputeUsage -Context (New-UsageContext) -SubscriptionId $script:UsageSub -Region $Region }
            $refusal.Refused | Should -BeTrue
            $script:UsageWorld.RestCall.Count | Should -Be 0
            (Get-Refusal { Get-ComputeUsage -Context (New-UsageContext) -SubscriptionId 'not-a-guid' -Region 'westus' }).Exception | Should -BeOfType ([System.ArgumentException])
        }
    }

    Context 'Get-DrillQuotaHeadroom: the total regional vCPUs that are left' {
        It 'takes the entry cores whose unit is Count and gives limit minus current: <Case>' -ForEach $script:HeadroomCase {
            $result = Get-DrillQuotaHeadroom -Usage @((New-UsageEntry -Name 'standardDSv5Family' -Current 1 -Limit 5), (New-UsageEntry -Name 'cores' -Current $Used -Limit $Limit))
            $result.Headroom | Should -Be $Expected
            $result.Headroom | Should -BeOfType ([long])
        }
        It 'takes the cores entry and not the first entry or the family quota, in whatever order the list comes' {
            $family = New-UsageEntry -Name 'standardDSv5Family' -Current 90 -Limit 100
            $cores = New-UsageEntry -Name 'cores' -Current 10 -Limit 100
            (Get-DrillQuotaHeadroom -Usage @($family, $cores)).Headroom | Should -Be 90
            (Get-DrillQuotaHeadroom -Usage @($cores, $family)).Headroom | Should -Be 90
        }
        It 'says that the headroom is unknown for <Case>, for an empty list and for no list' -ForEach $script:UnknownHeadroom {
            $result = Get-DrillQuotaHeadroom -Usage @(New-UsageEntry -Name $Name -Unit $Unit) -RequiredVcpus 1
            $result.Headroom | Should -BeNullOrEmpty
            $result.Enough | Should -BeFalse
            (Get-DrillQuotaHeadroom -Usage @() -RequiredVcpus 1).Headroom | Should -BeNullOrEmpty
            (Get-DrillQuotaHeadroom -Usage $null -RequiredVcpus 1).Headroom | Should -BeNullOrEmpty
        }
        It 'says that the headroom is unknown when the cores entry is ambiguous (two entries) or has a count that is not a whole number (text, a fraction, a boolean, a missing member)' {
            (Get-DrillQuotaHeadroom -Usage @((New-UsageEntry -Current 1 -Limit 10), (New-UsageEntry -Current 2 -Limit 10))).Headroom | Should -BeNullOrEmpty
            foreach ($bad in @('4', 4.5, $true)) {
                (Get-DrillQuotaHeadroom -Usage @(New-UsageEntry -Current $bad -Limit 100)).Headroom | Should -BeNullOrEmpty
                (Get-DrillQuotaHeadroom -Usage @(New-UsageEntry -Current 4 -Limit $bad)).Headroom | Should -BeNullOrEmpty
            }
            (Get-DrillQuotaHeadroom -Usage @([pscustomobject]@{ name = [pscustomobject]@{ value = 'cores' }; unit = 'Count' })).Headroom | Should -BeNullOrEmpty
            (Get-DrillQuotaHeadroom -Usage @([pscustomobject]@{ currentValue = 1; limit = 5; unit = 'Count' })).Headroom | Should -BeNullOrEmpty
        }
        It 'says Enough when the headroom equals the requirement and not one vCPU less, and always at a requirement of 0 (the quota rule is off)' {
            $usage = @(New-UsageEntry -Current 96 -Limit 100)
            (Get-DrillQuotaHeadroom -Usage $usage -RequiredVcpus 4).Enough | Should -BeTrue
            (Get-DrillQuotaHeadroom -Usage $usage -RequiredVcpus 5).Enough | Should -BeFalse
            (Get-DrillQuotaHeadroom -Usage @() -RequiredVcpus 0).Enough | Should -BeTrue
            (Get-DrillQuotaHeadroom -Usage @()).Enough | Should -BeTrue
        }
        It 'refuses a requirement outside 0 to 100000' {
            (Get-Refusal { Get-DrillQuotaHeadroom -Usage @() -RequiredVcpus -1 }).Refused | Should -BeTrue
            (Get-Refusal { Get-DrillQuotaHeadroom -Usage @() -RequiredVcpus 100001 }).Refused | Should -BeTrue
        }
        It 'uses the headroom of the region of the window and not the region of the fixture: the table that the queue is given names the region that the window names' {
            $usage = (ConvertFrom-Json -InputObject ([System.IO.File]::ReadAllText($script:QuotaFixture))).value
            $table = @{ eastus = (Get-DrillQuotaHeadroom -Usage $usage).Headroom }
            $window = New-Waiting -Schedule 'w1' -Region 'eastus'
            (Invoke-Admission -Waiting @($window) -RequiredVcpus 96 -QuotaHeadroom $table)[0].decision | Should -BeExactly 'admit'
            (Invoke-Admission -Waiting @($window) -RequiredVcpus 97 -QuotaHeadroom $table)[0].reason | Should -BeExactly 'quota'
            (Invoke-Admission -Waiting @((New-Waiting -Schedule 'w1' -Region 'westus')) -RequiredVcpus 4 -QuotaHeadroom $table)[0].reason | Should -BeExactly 'quota'
        }
    }

    Context 'Get-RegionQuotaHeadroom: the table that the dispatcher gives to Get-DrillAdmission' {
        It 'reads each region once, in the order given, and answers the headroom of the regions that it could read and null for the ones that it could not' {
            $script:UsageWorld.Usage['westus'] = ConvertFrom-Json -InputObject ([System.IO.File]::ReadAllText($script:QuotaFixture))
            $script:UsageWorld.UsageFail['eastus'] = 403
            $table = Get-RegionQuotaHeadroom -Context (New-UsageContext) -SubscriptionId $script:UsageSub -Region @('westus', 'eastus', 'westus')
            $table['westus'] | Should -Be 96
            $table.Contains('eastus') | Should -BeTrue
            $table['eastus'] | Should -BeNullOrEmpty
            @($table.Keys) | Should -Be @('westus', 'eastus')
            $script:UsageWorld.RestCall.Count | Should -Be 2
        }
        It 'makes a table that Get-DrillAdmission takes as it is: a region that could not be read holds its windows for the quota' {
            $script:UsageWorld.Usage['westus'] = ConvertFrom-Json -InputObject ([System.IO.File]::ReadAllText($script:QuotaFixture))
            $script:UsageWorld.UsageFail['eastus'] = 500
            $table = Get-RegionQuotaHeadroom -Context (New-UsageContext) -SubscriptionId $script:UsageSub -Region @('westus', 'eastus')
            $result = Invoke-Admission -Waiting @((New-Waiting -Schedule 'w1' -Customer 'cust-a' -Region 'westus'), (New-Waiting -Schedule 'w2' -Customer 'cust-b' -Region 'eastus')) -RequiredVcpus 4 -QuotaHeadroom $table
            (Get-Verdict -Result $result -Schedule 'w1').decision | Should -BeExactly 'admit'
            (Get-Verdict -Result $result -Schedule 'w2').reason | Should -BeExactly 'quota'
        }
        It 'reads nothing for no region' {
            $table = Get-RegionQuotaHeadroom -Context (New-UsageContext) -SubscriptionId $script:UsageSub -Region @()
            $table.Count | Should -Be 0
            $script:UsageWorld.RestCall.Count | Should -Be 0
        }
    }
}

Describe 'DrillQueue.psm1 keeps no state: it writes no file, store or database, reads no clock, generates no random value and reads no environment variable' {
    BeforeAll {
        $tokens = $null
        $errors = $null
        $script:Tree = [System.Management.Automation.Language.Parser]::ParseFile($script:ModulePath, [ref]$tokens, [ref]$errors)
        $script:ParseErrors = @($errors)
    }
    It 'parses' {
        $script:ParseErrors.Count | Should -Be 0
    }
    It 'names no command that writes, deletes or copies a file or a store, none that calls the web, and Invoke-ScanAzRest only for a GET with no body' {
        $forbidden = @('Set-Content', 'Add-Content', 'Out-File', 'New-Item', 'Remove-Item', 'Copy-Item', 'Move-Item', 'Rename-Item', 'Set-Item', 'Export-Csv', 'Export-Clixml', 'Invoke-RestMethod', 'Invoke-WebRequest', 'Invoke-Expression', 'Start-Process', 'az', 'Write-Host', 'Set-Variable', 'New-Variable', 'Set-Alias')
        $found = @($script:Tree.FindAll({ param($node) $node -is [System.Management.Automation.Language.CommandAst] -and $node.GetCommandName() -in $forbidden }, $true))
        $found.Count | Should -Be 0 -Because (($found | ForEach-Object { $_.GetCommandName() }) -join ', ')
        foreach ($call in @($script:Tree.FindAll({ param($node) $node -is [System.Management.Automation.Language.CommandAst] -and $node.GetCommandName() -ceq 'Invoke-ScanAzRest' }, $true))) {
            $names = @($call.CommandElements | Where-Object { $_ -is [System.Management.Automation.Language.CommandParameterAst] } | ForEach-Object { $_.ParameterName })
            $names | Should -Not -Contain 'Method'
            $names | Should -Not -Contain 'Body'
            $names | Should -Not -Contain 'Headers'
        }
    }
    It 'writes with no .NET file method (File, Directory and StreamWriter writes) and reads no clock, no random value, no new GUID and no environment variable' {
        $members = @($script:Tree.FindAll({ param($node) $node -is [System.Management.Automation.Language.InvokeMemberExpressionAst] -or $node -is [System.Management.Automation.Language.MemberExpressionAst] }, $true))
        $bad = [System.Collections.Generic.List[string]]::new()
        foreach ($member in $members) {
            $target = $member.Expression.Extent.Text
            $name = $member.Member.Extent.Text
            if ($target -match '^\[(System\.)?IO\.(File|Directory|StreamWriter)\]$' -and $name -match '^(Write|Append|Create|Delete|Copy|Move|Open)') { $bad.Add("$target::$name") }
            if ($target -match '^\[(System\.)?DateTime(Offset)?\]$' -and $name -in @('Now', 'UtcNow', 'Today')) { $bad.Add("$target::$name") }
            if ($target -match '^\[(System\.)?Guid\]$' -and $name -ceq 'NewGuid') { $bad.Add("$target::$name") }
            if ($target -match '^\[(System\.)?Environment\]$' -and $name -match 'Environment|TickCount') { $bad.Add("$target::$name") }
            if ($target -match '^\[(System\.)?Random\]$') { $bad.Add("$target::$name") }
        }
        $commands = @($script:Tree.FindAll({ param($node) $node -is [System.Management.Automation.Language.CommandAst] -and $node.GetCommandName() -in @('Get-Date', 'Get-Random', 'New-Guid', 'Get-Content', 'Get-Item') }, $true))
        foreach ($command in $commands) { $bad.Add($command.GetCommandName()) }
        $environmentVariable = @($script:Tree.FindAll({ param($node) $node -is [System.Management.Automation.Language.VariableExpressionAst] -and $node.VariablePath.IsDriveQualified -and $node.VariablePath.DriveName -ceq 'env' }, $true))
        foreach ($variable in $environmentVariable) { $bad.Add($variable.Extent.Text) }
        $bad.Count | Should -Be 0 -Because ($bad -join ', ')
    }
    It 'exports no name of a monitor, an EWMA, a freshness or a drift check (nothing is built twice)' {
        $exported = @((Get-Module -Name DrillQueue).ExportedCommands.Keys)
        $exported.Count | Should -BeGreaterOrEqual 6
        foreach ($name in $exported) { $name | Should -Not -Match 'Monitor|Ewma|Freshness|Drift|Detect' }
    }
    It 'exports exactly the names that the queue needs and its helpers, none that the other lifecycle modules export' {
        $exported = @((Get-Module -Name DrillQueue).ExportedCommands.Keys | Sort-Object)
        $exported | Should -Be @('Get-ActiveDrills', 'Get-ComputeUsage', 'Get-DrillAdmission', 'Get-DrillQueueEventMember', 'Get-DrillQuotaHeadroom', 'Get-RegionQuotaHeadroom', 'New-AdmissionHeldField')
    }
}

Describe 'New-AdmissionHeldField and Get-DrillQueueEventMember: the fields of an admission.held event, and the one list of what it carries beyond the schema' {
    It 'lists the extension members in the order of the event writer (ordinal): customerId, position, scheduleId, waitMinutes, windowStartUtc' {
        @(Get-DrillQueueEventMember) | Should -Be @('customerId', 'position', 'scheduleId', 'waitMinutes', 'windowStartUtc')
    }
    It 'gives the fields of a held window: the run, schedule and customer ids, the start text, the reason, the wait and the position, with the wait and the position as whole numbers' {
        $field = New-AdmissionHeldField -Window (New-Waiting -Schedule 'a1' -Customer 'cust-a' -AgeSeconds 1800) -Reason 'global-limit' -WaitMinutes 30 -Position 2
        @($field.Keys | Sort-Object) | Should -Be @('customerId', 'position', 'reason', 'runId', 'scheduleId', 'waitMinutes', 'windowStartUtc')
        ($field['runId'], $field['scheduleId'], $field['customerId'], $field['windowStartUtc'], $field['reason']) -join ',' | Should -BeExactly ((Get-DrillRunId -ScheduleId 'a1' -WindowStartUtc '2026-10-26T03:30:00Z') + ',a1,cust-a,2026-10-26T03:30:00Z,global-limit')
        $field['waitMinutes'] | Should -BeOfType ([int])
        $field['position'] | Should -BeOfType ([int])
        ($field['waitMinutes'], $field['position']) -join ',' | Should -BeExactly '30,2'
    }
    It 'leaves out the position when none is given (a window that the queue admitted and a check then held left the line), and adds requestId for a request window' {
        $field = New-AdmissionHeldField -Window (New-Waiting -Schedule 'req-test-0001' -Customer 'cust-a' -Approval @{ required = $false; state = 'not-required'; approver = $null; decidedUtc = $null }) -Reason 'budget' -WaitMinutes 0
        @($field.Keys | Sort-Object) | Should -Be @('customerId', 'reason', 'requestId', 'runId', 'scheduleId', 'waitMinutes', 'windowStartUtc')
        $field['requestId'] | Should -BeExactly 'req-test-0001'
        @((New-AdmissionHeldField -Window (New-Waiting -Schedule 'a1') -Reason 'budget' -WaitMinutes 0).Keys) | Should -Not -Contain 'requestId'
    }
    It 'carries nothing beyond reason, runId and requestId (the members of the schema) but the members of Get-DrillQueueEventMember' {
        $field = New-AdmissionHeldField -Window (New-Waiting -Schedule 'req-test-0001' -Approval @{ required = $false; state = 'not-required'; approver = $null; decidedUtc = $null }) -Reason 'quota' -WaitMinutes 3 -Position 1
        $extra = @($field.Keys | Where-Object { $_ -cnotin @('reason', 'runId', 'requestId') } | Sort-Object)
        $extra | Should -Be @(Get-DrillQueueEventMember)
    }
    It 'refuses a wait below 0, a position below 1, a window that has no run id and no reason, with an error of its own (not a missing command), and never repeats a value' {
        $refusal = @(
            (Get-Refusal { New-AdmissionHeldField -Window (New-Waiting -Schedule 'a1') -Reason 'quota' -WaitMinutes -1 })
            (Get-Refusal { New-AdmissionHeldField -Window (New-Waiting -Schedule 'a1') -Reason 'quota' -WaitMinutes 1 -Position 0 })
            (Get-Refusal { New-AdmissionHeldField -Window ([pscustomobject]@{ scheduleId = 'canary-id' }) -Reason 'quota' -WaitMinutes 1 })
            (Get-Refusal { New-AdmissionHeldField -Window (New-Waiting -Schedule 'a1') -Reason '' -WaitMinutes 1 })
        )
        foreach ($item in $refusal) {
            $item.Refused | Should -BeTrue
            $item.Exception | Should -Not -BeOfType ([System.Management.Automation.CommandNotFoundException])
            $item.Message | Should -Not -Match 'canary'
        }
    }
}

Describe 'Invoke-DrillScheduler.ps1: the queue of the dispatcher' {
    BeforeAll {
        $script:DispatcherPath = Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'Invoke-DrillScheduler.ps1'
        $script:DispatchTemp = Join-Path ([System.IO.Path]::GetTempPath()) ('drill-s6-dispatch-' + [guid]::NewGuid().ToString('N'))
        [void](New-Item -ItemType Directory -Path $script:DispatchTemp -Force)
        $script:SettingVariable = @('FORGE_SCHEDULES', 'FORGE_RUNNER_JOB_ID', 'FORGE_START_WINDOW_MINUTES', 'FORGE_WORKSPACE_RESOURCE_ID', 'FORGE_PROTECTED_RGS', 'FORGE_GLOBAL_MAX_CONCURRENT_DRILLS', 'FORGE_PER_CUSTOMER_MAX_CONCURRENT_DRILLS', 'FORGE_REQUIRED_VCPUS', 'FORGE_MAX_RUN_MINUTES', 'FORGE_REQUESTS')
        $script:RunnerJobJson = ConvertTo-Json -Compress -Depth 8 -InputObject ([ordered]@{
                name = 'ca-forge-lc-runner-dev-westus'
                properties = [ordered]@{ configuration = [ordered]@{ triggerType = 'Manual' }; template = [ordered]@{ containers = @([ordered]@{ name = 'runner'; env = @([ordered]@{ name = 'FORGE_HEARTBEAT_MINUTES'; value = '10' }) }) } }
            })

        # What the mocks answer, kept in a global variable: a mock body runs in the scope of the module and does not see the variables of this file (an unbound parameter is read with Get-Variable
        # and its type checked, because it would otherwise be read from the scope chain: a -ForEach key of a test must never be named Method or Body).
        $script:ScheduleRestMock = {
            $world = Get-Variable -Name DrillS6DispatchWorld -Scope Global -ValueOnly
            $method = Get-Variable -Name Method -ValueOnly -ErrorAction SilentlyContinue
            if ($method -isnot [string]) { $method = 'GET' }
            $body = Get-Variable -Name Body -ValueOnly -ErrorAction SilentlyContinue
            $world.ScheduleCall.Add([pscustomobject]@{ Method = $method; Uri = $Uri })
            $path = ($Uri -split '\?')[0]
            if ($method -ceq 'GET' -and $path -match '^/subscriptions/[^/]+/resourcegroups/(?<name>[^/]+)$') {
                if ($world.MarkerFail -gt 0) {
                    $exception = [ScanAzRestFailed]::new(1, $world.MarkerFail, 'Failure', [string[]]@(), "az rest failed: status $($world.MarkerFail).")
                    throw [System.Management.Automation.ErrorRecord]::new($exception, 'ScanAzRestFailed', [System.Management.Automation.ErrorCategory]::InvalidOperation, $null)
                }
                $name = $Matches['name']
                if ($world.Marker.Contains($name)) { return [pscustomobject]@{ name = $name; location = 'westus'; tags = [pscustomobject]@{} } }
                $exception = [ScanAzRestFailed]::new(1, 404, 'ResourceGroupNotFound', [string[]]@(), 'az rest failed: status 404.')
                throw [System.Management.Automation.ErrorRecord]::new($exception, 'ScanAzRestFailed', [System.Management.Automation.ErrorCategory]::InvalidOperation, $null)
            }
            if ($method -ceq 'POST' -and $path -like '*/providers/Microsoft.App/jobs/*/start') {
                $posted = [ordered]@{ RunId = $null; ScheduleId = $null; Target = $null }
                if ($body -is [System.Collections.IDictionary]) {
                    foreach ($item in $body['template']['containers'][0]['env']) {
                        if ($item['name'] -ceq 'FORGE_RUN_ID') { $posted['RunId'] = $item['value'] }
                        if ($item['name'] -ceq 'FORGE_SCHEDULE_ID') { $posted['ScheduleId'] = $item['value'] }
                        if ($item['name'] -ceq 'FORGE_TARGET_JSON') { $posted['Target'] = $item['value'] }
                    }
                }
                $world.Post.Add([pscustomobject]$posted)
                return (ConvertFrom-Json -InputObject '{"name":"exec-1"}')
            }
            if ($method -ceq 'GET' -and $path -like '*/providers/Microsoft.App/jobs/*') { return (ConvertFrom-Json -InputObject $world.RunnerJobJson) }
            throw "the fake has no answer for $method $path"
        }
        $script:GraphMock = {
            $world = Get-Variable -Name DrillS6DispatchWorld -Scope Global -ValueOnly
            $subscription = Get-Variable -Name SubscriptionId -ValueOnly -ErrorAction SilentlyContinue
            $world.GraphCall.Add([pscustomobject]@{ Query = $Query; SubscriptionId = $subscription })
            if ($world.GraphFail -gt 0) {
                $exception = [ScanAzRestFailed]::new(1, $world.GraphFail, 'Failure', [string[]]@(), "az rest failed: status $($world.GraphFail).")
                throw [System.Management.Automation.ErrorRecord]::new($exception, 'ScanAzRestFailed', [System.Management.Automation.ErrorCategory]::InvalidOperation, $null)
            }
            if (-not $world.GraphHasRows) { return [pscustomobject]@{ Truncated = $false } }
            [pscustomobject]@{ Rows = @($world.GraphRows); Truncated = $world.GraphTruncated }
        }
        $script:QueueRestMock = {
            $world = Get-Variable -Name DrillS6DispatchWorld -Scope Global -ValueOnly
            $world.RestCall.Add([pscustomobject]@{ Uri = $Uri })
            $path = ($Uri -split '\?')[0]
            if ($path -match '/providers/Microsoft\.App/jobs/[^/]+/executions$') { return $world.Executions }
            if ($path -match '/providers/Microsoft\.Compute/locations/(?<region>[^/]+)/usages$') {
                $region = $Matches['region']
                if ($world.UsageFail.ContainsKey($region)) {
                    $exception = [ScanAzRestFailed]::new(1, [int]$world.UsageFail[$region], 'Failure', [string[]]@(), "az rest failed: status $($world.UsageFail[$region]).")
                    throw [System.Management.Automation.ErrorRecord]::new($exception, 'ScanAzRestFailed', [System.Management.Automation.ErrorCategory]::InvalidOperation, $null)
                }
                return $world.Usage[$region]
            }
            throw "the fake has no answer for $path"
        }
        $script:ForbiddenGraphMock = {
            $world = Get-Variable -Name DrillS6DispatchWorld -Scope Global -ValueOnly
            $world.GraphCall.Add([pscustomobject]@{ Query = $Query; SubscriptionId = $null })
            throw 'the queue is off: nothing may read the marker groups'
        }
        $script:ForbiddenRestMock = {
            $world = Get-Variable -Name DrillS6DispatchWorld -Scope Global -ValueOnly
            $world.RestCall.Add([pscustomobject]@{ Uri = $Uri })
            throw 'the queue is off: nothing may read the executions or the usages'
        }

        function New-DispatchWorld {
            [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
            [CmdletBinding()]
            param()
            $world = [pscustomobject]@{
                RunnerJobJson  = $script:RunnerJobJson
                Marker         = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
                MarkerFail     = 0
                ScheduleCall   = [System.Collections.Generic.List[object]]::new()
                Post           = [System.Collections.Generic.List[object]]::new()
                GraphCall      = [System.Collections.Generic.List[object]]::new()
                RestCall       = [System.Collections.Generic.List[object]]::new()
                GraphRows      = @()
                GraphTruncated = $false
                GraphHasRows   = $true
                GraphFail      = 0
                Executions     = (New-ExecutionList)
                Usage          = @{}
                UsageFail      = @{}
            }
            Set-Variable -Name DrillS6DispatchWorld -Scope Global -Value $world
            $world
        }
        # The text of FORGE_SCHEDULES for a table of entries (Id, Customer, Cron, optional Region and Blackout), as Export-DrillSchedules writes the entries.
        function New-ScheduleText {
            [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
            [CmdletBinding()]
            param([Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Entry)
            $list = foreach ($item in $Entry) {
                $blackoutList = @()
                if ($item.ContainsKey('Blackout')) { $blackoutList = @($item.Blackout) }
                [ordered]@{
                    scheduleId = $item.Id; customerId = $item.Customer; cellId = $item.Id; region = $(if ($item.ContainsKey('Region')) { $item.Region } else { 'westus' })
                    sourceCellRg = 'rg-forge-demo-source'; cron = $item.Cron; ttlMinutes = 120; budgetUsd = $null; blackoutWindows = $blackoutList
                }
            }
            ConvertTo-Json -InputObject ([ordered]@{ schedules = @($list); skipped = @() }) -Compress -Depth 8
        }
        function New-RequestText {
            [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
            [CmdletBinding()]
            param(
                [string]$Id = 'req-test-0001', [string]$Customer = 'cust-a', [string]$Cell = 'a1', [string]$RequestedUtc = '2026-10-26T03:30:00Z', [string]$Origin = 'manual',
                [string]$State = 'not-required', [bool]$Required = $false, [string]$DecidedUtc, [string[]]$SignalId = @()
            )
            $approval = [ordered]@{ required = $Required; state = $State; approver = $(if ($DecidedUtc) { 'approver-example' } else { $null }); decidedUtc = $(if ($DecidedUtc) { $DecidedUtc } else { $null }) }
            ConvertTo-Json -Compress -Depth 4 -InputObject ([ordered]@{ schema = 'forge.drill-request/1'; requestId = $Id; origin = $Origin; signalIds = $SignalId; customerId = $Customer; cellId = $Cell; requestedUtc = $RequestedUtc; approval = $approval })
        }
        # Runs the script in this process: the exit code is read from $LASTEXITCODE, the events come through -EventSink, and the variables that the script reads are set for the run only
        # (every one of them is cleared first, so that nothing of the machine leaks in).
        function Invoke-Dispatcher {
            [CmdletBinding()]
            param([object[]]$Entry = @(), [string]$SchedulesText, [hashtable]$Param = @{}, [hashtable]$Setting = @{}, [string[]]$Without = @())
            $lines = [System.Collections.Generic.List[string]]::new()
            $arguments = @{ RunnerJobId = $script:JobId; NowUtc = $script:Now; AdmissionCheck = @(); EventSink = { param($line) $lines.Add($line) }.GetNewClosure() }
            foreach ($key in $Param.Keys) { $arguments[$key] = $Param[$key] }
            foreach ($key in $Without) { $arguments.Remove($key) }
            $values = @{}
            foreach ($key in $script:SettingVariable) { $values[$key] = $null }
            $values['FORGE_SCHEDULES'] = $(if ($PSBoundParameters.ContainsKey('SchedulesText')) { $SchedulesText } else { New-ScheduleText -Entry $Entry })
            foreach ($key in $Setting.Keys) { $values[$key] = $Setting[$key] }
            $saved = @{}
            foreach ($key in $values.Keys) { $saved[$key] = [System.Environment]::GetEnvironmentVariable($key); [System.Environment]::SetEnvironmentVariable($key, $values[$key]) }
            try {
                Set-Variable -Name LASTEXITCODE -Scope Global -Value -1
                & $script:DispatcherPath @arguments
                $exit = $LASTEXITCODE
            }
            finally { foreach ($key in $saved.Keys) { if ($null -eq $saved[$key]) { [System.Environment]::SetEnvironmentVariable($key, [NullString]::Value) } else { [System.Environment]::SetEnvironmentVariable($key, $saved[$key]) } } }
            [pscustomobject]@{ Exit = $exit; Line = @($lines); Event = @($lines | ForEach-Object { ConvertFrom-Json -InputObject $_ }) }
        }
        function Get-EventOf {
            param([Parameter(Mandatory)]$Run, [Parameter(Mandatory)][string]$Type)
            @($Run.Event | Where-Object { $_.type -ceq $Type })
        }
        function Get-EventTypeList {
            param([Parameter(Mandatory)]$Run)
            @($Run.Event | ForEach-Object { $_.type })
        }
        function Get-TickCount {
            param([Parameter(Mandatory)]$Run)
            $tick = @(Get-EventOf -Run $Run -Type 'schedule.tick')[0]
            ($tick.schedules, $tick.windows, $tick.started, $tick.skipped, $tick.held) -join ','
        }
        function Get-WindowRun {
            param([Parameter(Mandatory)][string]$Schedule, [string]$Start = '2026-10-26T03:30:00Z')
            Get-DrillRunId -ScheduleId $Schedule -WindowStartUtc $Start
        }
        $script:Daily0330 = '30 3 * * *'
        $script:ThreeCustomer = @(
            @{ Id = 'a1'; Customer = 'cust-a'; Cron = $script:Daily0330 }
            @{ Id = 'b1'; Customer = 'cust-b'; Cron = $script:Daily0330 }
            @{ Id = 'c1'; Customer = 'cust-c'; Cron = $script:Daily0330 }
        )
    }
    AfterAll {
        Remove-Variable -Name DrillS6DispatchWorld -Scope Global -ErrorAction SilentlyContinue
        Remove-Item -LiteralPath $script:DispatchTemp -Recurse -Force -ErrorAction SilentlyContinue
    }

    Describe 'with no limit and no request the two new modules are never imported' {
        BeforeAll {
            $script:LoadedBefore = @(Get-Module -Name DrillQueue, ContinuousSignals | ForEach-Object { $_.Name })
            Remove-Module -Name DrillQueue, ContinuousSignals -Force -ErrorAction SilentlyContinue
            # Removing a module removes the modules that it imported, so the two that the dispatcher and the mock need are loaded again.
            Import-Module (Join-Path $script:LibDir 'DrillLifecycle.Common.psm1')
            Import-Module (Join-Path $script:LibDir 'DrillSchedule.psm1')
            Mock Invoke-ScanAzRest -ModuleName DrillSchedule -MockWith $script:ScheduleRestMock
        }
        AfterAll {
            Remove-Module -Name DrillQueue, ContinuousSignals -Force -ErrorAction SilentlyContinue
            Import-Module (Join-Path $script:LibDir 'DrillQueue.psm1')
        }
        BeforeEach { $script:World = New-DispatchWorld }
        It 'leaves DrillQueue and ContinuousSignals unloaded after a run that starts a drill, a run that holds nothing back and a run of a blank limit and a blank request text' {
            @(Get-Module -Name DrillQueue, ContinuousSignals).Count | Should -Be 0 -Because 'the test removed them first'
            $run = Invoke-Dispatcher -Entry $script:ThreeCustomer
            $run.Exit | Should -Be 0
            Get-EventTypeList -Run $run | Should -Be @('drill.started', 'drill.started', 'drill.started', 'schedule.tick')
            $blank = Invoke-Dispatcher -Entry $script:ThreeCustomer -Setting @{ FORGE_GLOBAL_MAX_CONCURRENT_DRILLS = ' '; FORGE_PER_CUSTOMER_MAX_CONCURRENT_DRILLS = "`t"; FORGE_REQUESTS = '   ' }
            $blank.Exit | Should -Be 0
            @(Get-Module -Name DrillQueue, ContinuousSignals).Count | Should -Be 0
        }
    }

    Describe 'the queue is off unless a limit is configured: the dispatcher reads nothing of the queue' {
        BeforeAll {
            Import-Module (Join-Path $script:LibDir 'DrillQueue.psm1')
            Mock Invoke-ScanAzRest -ModuleName DrillSchedule -MockWith $script:ScheduleRestMock
            Mock Invoke-ScanAzGraph -ModuleName DrillQueue -MockWith $script:ForbiddenGraphMock
            Mock Invoke-ScanAzRest -ModuleName DrillQueue -MockWith $script:ForbiddenRestMock
        }
        BeforeEach { $script:World = New-DispatchWorld }
        It 'starts every open window, writes drill.started and then schedule.tick, and makes no Graph query, no executions read and no usages read (the mocks of DrillQueue record and throw)' {
            $run = Invoke-Dispatcher -Entry $script:ThreeCustomer
            $run.Exit | Should -Be 0
            Get-EventTypeList -Run $run | Should -Be @('drill.started', 'drill.started', 'drill.started', 'schedule.tick')
            $script:World.Post.Count | Should -Be 3
            $script:World.GraphCall.Count | Should -Be 0
            $script:World.RestCall.Count | Should -Be 0
            Get-TickCount -Run $run | Should -BeExactly '3,3,3,0,0'
        }
        It 'gives schedule.tick exactly its seven members (schedules, windows, started, skipped, held, tickMinutes, nowUtc) beside the three of every event' {
            $run = Invoke-Dispatcher -Entry $script:ThreeCustomer
            $names = [string[]]@(@(Get-EventOf -Run $run -Type 'schedule.tick')[0].PSObject.Properties.Name)
            [System.Array]::Sort($names, [System.StringComparer]::Ordinal)
            $names -join ',' | Should -BeExactly 'held,nowUtc,schedules,schema,severity,skipped,started,tickMinutes,type,windows'
        }
        It 'writes the events of a dispatcher without a queue for a held window, a skipped window and a failed marker read exactly as before: no new member on any of them' {
            $held = Invoke-Dispatcher -Entry @($script:ThreeCustomer[0]) -Param @{ AdmissionCheck = @({ [pscustomobject]@{ id = 'b'; decision = 'block'; reason = 'customer-limit' } }) }
            Get-EventTypeList -Run $held | Should -Be @('admission.held', 'schedule.tick')
            @($held.Event[0].PSObject.Properties.Name | Sort-Object) | Should -Be @('reason', 'runId', 'scheduleId', 'schema', 'severity', 'type', 'windowStartUtc')
            $script:World.MarkerFail = 500
            $failed = Invoke-Dispatcher -Entry @($script:ThreeCustomer[0])
            $failed.Event[0].reason | Should -BeExactly 'claim-failed'
            @($failed.Event[0].PSObject.Properties.Name | Sort-Object) | Should -Be @('reason', 'runId', 'scheduleId', 'schema', 'severity', 'type', 'windowStartUtc')
        }
        It 'imports DrillQueue and ContinuousSignals only inside an if statement, so that the queue-off path imports nothing new' {
            $tokens = $null
            $errors = $null
            $tree = [System.Management.Automation.Language.Parser]::ParseFile($script:DispatcherPath, [ref]$tokens, [ref]$errors)
            @($errors).Count | Should -Be 0
            $named = @($tree.FindAll({ param($node) $node -is [System.Management.Automation.Language.StringConstantExpressionAst] -and $node.Value -match 'DrillQueue|ContinuousSignals' }, $true))
            $named.Count | Should -BeGreaterOrEqual 2 -Because 'a scan that finds no import would pass for any script'
            foreach ($node in $named) {
                $ancestor = $node.Parent
                $inside = $false
                while ($null -ne $ancestor) {
                    if ($ancestor -is [System.Management.Automation.Language.IfStatementAst]) { $inside = $true; break }
                    $ancestor = $ancestor.Parent
                }
                $inside | Should -BeTrue -Because $node.Extent.Text
            }
        }
        It 'starts an approved request at once, as it starts a schedule window, when no limit is configured: the request id is its schedule id, and the target is the one of the schedule entry' {
            $text = '[' + (New-RequestText -Id 'req-test-0001' -RequestedUtc '2026-10-26T03:30:00Z') + ']'
            $run = Invoke-Dispatcher -Entry @(@{ Id = 'a1'; Customer = 'cust-a'; Cron = '0 1 * * *' }) -Setting @{ FORGE_REQUESTS = $text }
            $run.Exit | Should -Be 0
            Get-EventTypeList -Run $run | Should -Be @('drill.started', 'schedule.tick')
            $run.Event[0].scheduleId | Should -BeExactly 'req-test-0001'
            $run.Event[0].runId | Should -BeExactly (Get-WindowRun -Schedule 'req-test-0001')
            $script:World.Post.Count | Should -Be 1
            $script:World.Post[0].RunId | Should -BeExactly (Get-WindowRun -Schedule 'req-test-0001')
            $script:World.Post[0].ScheduleId | Should -BeExactly 'req-test-0001'
            $target = ConvertFrom-Json -InputObject $script:World.Post[0].Target
            ($target.customerId, $target.cellId, $target.region, $target.ttlMinutes) -join ',' | Should -BeExactly 'cust-a,a1,westus,120'
            Get-TickCount -Run $run | Should -BeExactly '1,1,1,0,0'
            $script:World.GraphCall.Count | Should -Be 0
        }
        It 'drops a request window that is past its start window without a word when no limit is configured (nothing there says window-expired), and a request that awaits approval is no window at all' {
            $late = New-RequestText -Id 'req-test-0002' -Origin 'signal' -State 'approved' -Required $true -DecidedUtc '2026-10-26T01:50:00Z' -SignalId @('sig-1')
            $waiting = New-RequestText -Id 'req-test-0003' -Origin 'signal' -State 'awaiting-approval' -Required $true -SignalId @('sig-1')
            $run = Invoke-Dispatcher -Entry @(@{ Id = 'a1'; Customer = 'cust-a'; Cron = '0 1 * * *' }) -Setting @{ FORGE_REQUESTS = ('[' + $late + ',' + $waiting + ']') }
            Get-EventTypeList -Run $run | Should -Be @('schedule.tick')
            Get-TickCount -Run $run | Should -BeExactly '1,0,0,0,0'
            $script:World.Post.Count | Should -Be 0
        }
        It 'writes a skip for a request that is not valid, has no target or lies in a blackout, ahead of the window events, and counts it in skipped (queue off)' {
            $blackout = @(@{ start = '2026-10-26T03:00:00Z'; end = '2026-10-26T03:45:00Z'; reason = 'freeze' })
            $text = '[5,' + (New-RequestText -Id 'req-test-0004' -Customer 'nobody' -Cell 'nowhere') + ',' + (New-RequestText -Id 'req-test-0005' -Customer 'cust-b' -Cell 'b1' -RequestedUtc '2026-10-26T03:30:00Z') + ']'
            $run = Invoke-Dispatcher -Entry @(@{ Id = 'a1'; Customer = 'cust-a'; Cron = '0 1 * * *' }, @{ Id = 'b1'; Customer = 'cust-b'; Cron = '0 1 * * *'; Blackout = $blackout }) -Setting @{ FORGE_REQUESTS = $text }
            Get-EventTypeList -Run $run | Should -Be @('drill.skipped', 'drill.skipped', 'drill.skipped', 'schedule.tick')
            @($run.Event[0..2] | ForEach-Object { $_.reason }) | Should -Be @('invalid-drill-request', 'no-schedule-target', 'blackout')
            @($run.Event[0..2] | ForEach-Object { $_.severity }) | Should -Be @('warning', 'warning', 'warning')
            $run.Event[0].PSObject.Properties.Name | Should -Not -Contain 'scheduleId'
            $run.Event[1].scheduleId | Should -BeExactly 'req-test-0004'
            $run.Event[1].runId | Should -BeExactly (Get-WindowRun -Schedule 'req-test-0004')
            $run.Event[2].scheduleId | Should -BeExactly 'req-test-0005'
            Get-TickCount -Run $run | Should -BeExactly '2,0,0,3,0'
            $script:World.Post.Count | Should -Be 0
        }
        It 'ends the run with exit 1, no event and no tick for <Case>: nothing that cannot be read is guessed' -ForEach @(
            @{ Case = 'a global limit of 0'; Setting = @{ FORGE_GLOBAL_MAX_CONCURRENT_DRILLS = '0' }; Param = @{} }
            @{ Case = 'a global limit of 1001'; Setting = @{ FORGE_GLOBAL_MAX_CONCURRENT_DRILLS = '1001' }; Param = @{} }
            @{ Case = 'a global limit that is text'; Setting = @{ FORGE_GLOBAL_MAX_CONCURRENT_DRILLS = 'abc' }; Param = @{} }
            @{ Case = 'a global limit with a minus sign'; Setting = @{ FORGE_GLOBAL_MAX_CONCURRENT_DRILLS = '-1' }; Param = @{} }
            @{ Case = 'a global limit with a fraction'; Setting = @{ FORGE_GLOBAL_MAX_CONCURRENT_DRILLS = '2.5' }; Param = @{} }
            @{ Case = 'a per-customer limit of 0'; Setting = @{ FORGE_PER_CUSTOMER_MAX_CONCURRENT_DRILLS = '0' }; Param = @{} }
            @{ Case = 'a per-customer limit of 1001'; Setting = @{ FORGE_PER_CUSTOMER_MAX_CONCURRENT_DRILLS = '1001' }; Param = @{} }
            @{ Case = 'a required vCPU count of -1'; Setting = @{ FORGE_REQUIRED_VCPUS = '-1' }; Param = @{} }
            @{ Case = 'a required vCPU count of 100001'; Setting = @{ FORGE_REQUIRED_VCPUS = '100001' }; Param = @{} }
            @{ Case = 'a required vCPU count that is text'; Setting = @{ FORGE_REQUIRED_VCPUS = 'many' }; Param = @{} }
            @{ Case = 'a maximum run of 59 minutes'; Setting = @{ FORGE_MAX_RUN_MINUTES = '59' }; Param = @{} }
            @{ Case = 'a maximum run of 10081 minutes'; Setting = @{ FORGE_MAX_RUN_MINUTES = '10081' }; Param = @{} }
            @{ Case = 'a maximum run that is text'; Setting = @{ FORGE_MAX_RUN_MINUTES = 'long' }; Param = @{} }
            @{ Case = 'a global limit with a plus sign (digits only, as the start window is read)'; Setting = @{ FORGE_GLOBAL_MAX_CONCURRENT_DRILLS = '+5' }; Param = @{} }
            @{ Case = 'a per-customer limit with a plus sign'; Setting = @{ FORGE_PER_CUSTOMER_MAX_CONCURRENT_DRILLS = '+1' }; Param = @{} }
            @{ Case = 'a required vCPU count with a plus sign'; Setting = @{ FORGE_REQUIRED_VCPUS = '+4' }; Param = @{} }
            @{ Case = 'a maximum run with a plus sign'; Setting = @{ FORGE_MAX_RUN_MINUTES = '+300' }; Param = @{} }
            @{ Case = 'a request text that is not JSON'; Setting = @{ FORGE_REQUESTS = 'not json' }; Param = @{} }
            @{ Case = 'a request text that is a number'; Setting = @{ FORGE_REQUESTS = '5' }; Param = @{} }
            @{ Case = 'a request list of more than 1000 elements'; Setting = @{ FORGE_REQUESTS = ('[' + ((1..1001 | ForEach-Object { '0' }) -join ',') + ']') }; Param = @{} }
            @{ Case = 'a request file that is not there'; Setting = @{}; Param = @{ RequestsPath = 'nowhere-14c6.json' } }
        ) {
            $run = Invoke-Dispatcher -Entry $script:ThreeCustomer -Setting $Setting -Param $Param
            $run.Exit | Should -Be 1
            $run.Line.Count | Should -Be 0
            $script:World.Post.Count | Should -Be 0
        }
        It 'reads a request file with -RequestsPath, and the file wins over FORGE_REQUESTS; a parameter wins over its variable, so a variable that is not valid is never read' {
            $path = Join-Path $script:DispatchTemp 'requests.json'
            [System.IO.File]::WriteAllText($path, ('[' + (New-RequestText -Id 'req-test-0006') + ']'))
            $run = Invoke-Dispatcher -Entry @(@{ Id = 'a1'; Customer = 'cust-a'; Cron = '0 1 * * *' }) -Param @{ RequestsPath = $path } -Setting @{ FORGE_REQUESTS = 'not json' }
            $run.Exit | Should -Be 0
            $run.Event[0].scheduleId | Should -BeExactly 'req-test-0006'
            $win = Invoke-Dispatcher -Entry $script:ThreeCustomer -Param @{ GlobalMaxConcurrentDrills = 5; PerCustomerMaxConcurrentDrills = 5; RequiredVcpus = 0; MaxRunMinutes = 300 } -Setting @{ FORGE_GLOBAL_MAX_CONCURRENT_DRILLS = 'x'; FORGE_PER_CUSTOMER_MAX_CONCURRENT_DRILLS = 'x'; FORGE_REQUIRED_VCPUS = 'x'; FORGE_MAX_RUN_MINUTES = 'x' }
            $win.Exit | Should -Be 0
        }
        It 'does not reach the module function that makes a temporary file with the -WhatIf of a script, so the Graph read of the dispatcher needs no shield (measured on pwsh 7.6.10: only a global -WhatIf does)' {
            [void](New-Module -Name WhatIfProbe -ScriptBlock {
                    function Test-TemporaryFileMade {
                        $file = New-TemporaryFile
                        $path = $null
                        if ($null -ne $file -and $null -ne $file.PSObject.Properties['FullName']) { $path = $file.FullName }
                        $made = (-not [string]::IsNullOrEmpty($path)) -and (Test-Path -LiteralPath $path)
                        if ($made) { Remove-Item -LiteralPath $path -Force -ErrorAction SilentlyContinue }
                        $made
                    }
                })
            try {
                $caller = { [CmdletBinding(SupportsShouldProcess)] param() Test-TemporaryFileMade }
                (& $caller -WhatIf) | Should -BeTrue
            }
            finally { Remove-Module -Name WhatIfProbe -Force -ErrorAction SilentlyContinue }
        }
    }

    Describe 'with a limit configured the queue is on: the windows wait, are admitted or are held' {
        BeforeAll {
            Import-Module (Join-Path $script:LibDir 'DrillQueue.psm1')
            Mock Invoke-ScanAzRest -ModuleName DrillSchedule -MockWith $script:ScheduleRestMock
            Mock Invoke-ScanAzGraph -ModuleName DrillQueue -MockWith $script:GraphMock
            Mock Invoke-ScanAzRest -ModuleName DrillQueue -MockWith $script:QueueRestMock
        }
        BeforeEach { $script:World = New-DispatchWorld }

        Context 'the four ways to switch it on, and the defaults of the limit that is not configured' {
            It 'is switched on by <Case>: the active set is read once and the windows are admitted' -ForEach @(
                @{ Case = '-GlobalMaxConcurrentDrills alone'; Param = @{ GlobalMaxConcurrentDrills = 5 }; Setting = @{} }
                @{ Case = '-PerCustomerMaxConcurrentDrills alone'; Param = @{ PerCustomerMaxConcurrentDrills = 5 }; Setting = @{} }
                @{ Case = 'FORGE_GLOBAL_MAX_CONCURRENT_DRILLS alone'; Param = @{}; Setting = @{ FORGE_GLOBAL_MAX_CONCURRENT_DRILLS = '5' } }
                @{ Case = 'FORGE_PER_CUSTOMER_MAX_CONCURRENT_DRILLS alone'; Param = @{}; Setting = @{ FORGE_PER_CUSTOMER_MAX_CONCURRENT_DRILLS = '5' } }
            ) {
                $run = Invoke-Dispatcher -Entry @($script:ThreeCustomer[0]) -Param $Param -Setting $Setting
                $run.Exit | Should -Be 0
                $script:World.GraphCall.Count | Should -Be 1
                @($script:World.RestCall | Where-Object { $_.Uri -like '*/executions?*' }).Count | Should -Be 1
                Get-EventTypeList -Run $run | Should -Be @('drill.started', 'schedule.tick')
            }
            It 'takes 1 for the limit per customer when only the global limit is given, and 2 for the global limit when only the limit per customer is given' {
                $same = Invoke-Dispatcher -Entry @(@{ Id = 'a1'; Customer = 'cust-a'; Cron = $script:Daily0330 }, @{ Id = 'a2'; Customer = 'cust-a'; Cron = '15 3 * * *' }) -Param @{ GlobalMaxConcurrentDrills = 5 }
                Get-EventTypeList -Run $same | Should -Be @('admission.held', 'drill.started', 'schedule.tick')
                (Get-EventOf -Run $same -Type 'admission.held')[0].reason | Should -BeExactly 'customer-limit'
                $script:World = New-DispatchWorld
                $three = Invoke-Dispatcher -Entry $script:ThreeCustomer -Param @{ PerCustomerMaxConcurrentDrills = 5 }
                Get-EventTypeList -Run $three | Should -Be @('admission.held', 'drill.started', 'drill.started', 'schedule.tick')
                (Get-EventOf -Run $three -Type 'admission.held')[0].reason | Should -BeExactly 'global-limit'
            }
            It 'lets a parameter win over its variable, and reads a variable that is not blank as the limit' {
                $run = Invoke-Dispatcher -Entry $script:ThreeCustomer -Param @{ GlobalMaxConcurrentDrills = 1; PerCustomerMaxConcurrentDrills = 1 } -Setting @{ FORGE_GLOBAL_MAX_CONCURRENT_DRILLS = '5' }
                Get-TickCount -Run $run | Should -BeExactly '3,3,1,0,2'
                $script:World = New-DispatchWorld
                $variable = Invoke-Dispatcher -Entry $script:ThreeCustomer -Setting @{ FORGE_GLOBAL_MAX_CONCURRENT_DRILLS = ' 1 '; FORGE_PER_CUSTOMER_MAX_CONCURRENT_DRILLS = '1' }
                Get-TickCount -Run $variable | Should -BeExactly '3,3,1,0,2'
            }
            It 'ends a queue-on run with exit 1 and no event for a bad FORGE_MAX_RUN_MINUTES, FORGE_REQUIRED_VCPUS or request text as well' -ForEach @(
                @{ Setting = @{ FORGE_MAX_RUN_MINUTES = '59' } }
                @{ Setting = @{ FORGE_REQUIRED_VCPUS = 'x' } }
                @{ Setting = @{ FORGE_REQUESTS = '{' } }
            ) {
                $values = @{ FORGE_GLOBAL_MAX_CONCURRENT_DRILLS = '2' }
                foreach ($key in $Setting.Keys) { $values[$key] = $Setting[$key] }
                $run = Invoke-Dispatcher -Entry $script:ThreeCustomer -Setting $values
                $run.Exit | Should -Be 1
                $run.Line.Count | Should -Be 0
                $script:World.Post.Count | Should -Be 0
            }
        }

        Context 'admission: the order, the limits, the rotation between customers and the events of the windows that wait' {
            It 'admits the oldest windows up to the global limit and holds the rest with the reason global-limit, the wait in minutes and the place in the line' {
                $run = Invoke-Dispatcher -Entry $script:ThreeCustomer -Param @{ GlobalMaxConcurrentDrills = 2; PerCustomerMaxConcurrentDrills = 1 }
                $run.Exit | Should -Be 0
                Get-EventTypeList -Run $run | Should -Be @('admission.held', 'drill.started', 'drill.started', 'schedule.tick')
                $held = $run.Event[0]
                ($held.reason, $held.scheduleId, $held.customerId, $held.waitMinutes, $held.position, $held.severity) -join ',' | Should -BeExactly 'global-limit,c1,cust-c,30,1,warning'
                $held.runId | Should -BeExactly (Get-WindowRun -Schedule 'c1')
                @($script:World.Post | ForEach-Object { $_.ScheduleId }) | Should -Be @('a1', 'b1')
                Get-TickCount -Run $run | Should -BeExactly '3,3,2,0,1'
                $script:World.GraphCall.Count | Should -Be 1
            }
            It 'holds a second window of one customer with the reason customer-limit, and starts the older one first' {
                $run = Invoke-Dispatcher -Entry @(@{ Id = 'a1'; Customer = 'cust-a'; Cron = $script:Daily0330 }, @{ Id = 'a2'; Customer = 'cust-a'; Cron = '15 3 * * *' }) -Param @{ GlobalMaxConcurrentDrills = 5; PerCustomerMaxConcurrentDrills = 1 }
                Get-EventTypeList -Run $run | Should -Be @('admission.held', 'drill.started', 'schedule.tick')
                ($run.Event[0].reason, $run.Event[0].scheduleId, $run.Event[0].waitMinutes, $run.Event[0].position) -join ',' | Should -BeExactly 'customer-limit,a1,30,1'
                @($script:World.Post | ForEach-Object { $_.ScheduleId }) | Should -Be @('a2')
            }
            It 'serves the customers in rounds, so that three windows of one customer never starve the one window of another (limit 2 per customer, 2 in all)' {
                $entry = @(
                    @{ Id = 'a1'; Customer = 'cust-a'; Cron = $script:Daily0330 }, @{ Id = 'a2'; Customer = 'cust-a'; Cron = '15 3 * * *' }, @{ Id = 'a3'; Customer = 'cust-a'; Cron = '0 3 * * *' }
                    @{ Id = 'b1'; Customer = 'cust-b'; Cron = $script:Daily0330 }
                )
                $run = Invoke-Dispatcher -Entry $entry -Param @{ GlobalMaxConcurrentDrills = 2; PerCustomerMaxConcurrentDrills = 2 }
                Get-EventTypeList -Run $run | Should -Be @('admission.held', 'admission.held', 'drill.started', 'drill.started', 'schedule.tick')
                @(Get-EventOf -Run $run -Type 'admission.held' | ForEach-Object { $_.scheduleId + ':' + $_.position + ':' + $_.waitMinutes + ':' + $_.reason }) | Should -Be @('a2:1:45:global-limit', 'a1:2:30:global-limit')
                @($script:World.Post | ForEach-Object { $_.ScheduleId }) | Should -Be @('a3', 'b1')
                Get-TickCount -Run $run | Should -BeExactly '4,4,2,0,2'
            }
            It 'counts the drills that run (a marker group in state running) against both limits, and a marker of another customer only against the global one' {
                $script:World.GraphRows = @(New-MarkerRow -Seed 'running-a' -Customer 'cust-a')
                $run = Invoke-Dispatcher -Entry @($script:ThreeCustomer[0], $script:ThreeCustomer[1]) -Param @{ GlobalMaxConcurrentDrills = 2; PerCustomerMaxConcurrentDrills = 1 }
                Get-EventTypeList -Run $run | Should -Be @('admission.held', 'drill.started', 'schedule.tick')
                ($run.Event[0].scheduleId, $run.Event[0].reason) -join ',' | Should -BeExactly 'a1,customer-limit'
                @($script:World.Post | ForEach-Object { $_.ScheduleId }) | Should -Be @('b1')
                $script:World = New-DispatchWorld
                $script:World.GraphRows = @((New-MarkerRow -Seed 'running-a' -Customer 'cust-a'), (New-MarkerRow -Seed 'running-z' -Customer 'cust-z'))
                $full = Invoke-Dispatcher -Entry @($script:ThreeCustomer[1]) -Param @{ GlobalMaxConcurrentDrills = 2; PerCustomerMaxConcurrentDrills = 1 }
                Get-EventTypeList -Run $full | Should -Be @('admission.held', 'schedule.tick')
                $full.Event[0].reason | Should -BeExactly 'global-limit'
                $script:World.Post.Count | Should -Be 0
            }
            It 'counts the running executions of the runner job: the larger of the two counts is the global one' {
                $script:World.Executions = New-ExecutionList -Status @('Running', 'Processing', 'Succeeded')
                $run = Invoke-Dispatcher -Entry @($script:ThreeCustomer[0]) -Param @{ GlobalMaxConcurrentDrills = 2; PerCustomerMaxConcurrentDrills = 1 }
                Get-EventTypeList -Run $run | Should -Be @('admission.held', 'schedule.tick')
                $run.Event[0].reason | Should -BeExactly 'global-limit'
            }
            It 'passes -MaxRunMinutes to the active set: a marker claimed 200 minutes ago runs by default (300) and is stale with 60' {
                $script:World.GraphRows = @(New-MarkerRow -Seed 'old' -Customer 'cust-a' -ClaimAgeSeconds 12000)
                $limits = @{ GlobalMaxConcurrentDrills = 5; PerCustomerMaxConcurrentDrills = 1 }
                Get-EventTypeList -Run (Invoke-Dispatcher -Entry @($script:ThreeCustomer[0]) -Param $limits) | Should -Be @('admission.held', 'schedule.tick')
                $script:World.Post.Count | Should -Be 0
                $stale = Invoke-Dispatcher -Entry @($script:ThreeCustomer[0]) -Param ($limits + @{ MaxRunMinutes = 60 })
                Get-EventTypeList -Run $stale | Should -Be @('drill.started', 'schedule.tick')
                $script:World = New-DispatchWorld
                $script:World.GraphRows = @(New-MarkerRow -Seed 'old' -Customer 'cust-a' -ClaimAgeSeconds 12000)
                (Invoke-Dispatcher -Entry @($script:ThreeCustomer[0]) -Param $limits -Setting @{ FORGE_MAX_RUN_MINUTES = '60' }).Event[0].type | Should -BeExactly 'drill.started'
            }
            It 'writes the schedule.tick last, with its seven members, when the queue holds every window' {
                $script:World.GraphRows = @(New-MarkerRow -Seed 'running-a' -Customer 'cust-a')
                $run = Invoke-Dispatcher -Entry @($script:ThreeCustomer[0], $script:ThreeCustomer[1]) -Param @{ GlobalMaxConcurrentDrills = 1; PerCustomerMaxConcurrentDrills = 1 }
                Get-EventTypeList -Run $run | Should -Be @('admission.held', 'admission.held', 'schedule.tick')
                Get-TickCount -Run $run | Should -BeExactly '2,2,0,0,2'
                $names = [string[]]@($run.Event[-1].PSObject.Properties.Name)
                [System.Array]::Sort($names, [System.StringComparer]::Ordinal)
                $names -join ',' | Should -BeExactly 'held,nowUtc,schedules,schema,severity,skipped,started,tickMinutes,type,windows'
                $script:World.Post.Count | Should -Be 0
            }
            It 'makes no read at all when no window is waiting (no schedule, a schedule with no open window, or only windows that are skipped)' {
                $none = Invoke-Dispatcher -Entry @() -Param @{ GlobalMaxConcurrentDrills = 2 }
                Get-EventTypeList -Run $none | Should -Be @('schedule.tick')
                $closed = Invoke-Dispatcher -Entry @(@{ Id = 'a1'; Customer = 'cust-a'; Cron = '0 1 * * *' }) -Param @{ GlobalMaxConcurrentDrills = 2 }
                Get-EventTypeList -Run $closed | Should -Be @('schedule.tick')
                $script:World.GraphCall.Count | Should -Be 0
                $script:World.RestCall.Count | Should -Be 0
                $script:World.ScheduleCall.Count | Should -Be 0
            }
        }

        Context 'a window that is already started never enters the queue, and an active set that cannot be read starts nothing' {
            It 'writes drill.skipped duplicate-trigger (information) for a window whose marker group is there and gives it no slot' {
                [void]$script:World.Marker.Add('rg-forge-dt-' + (Get-WindowRun -Schedule 'a1'))
                $run = Invoke-Dispatcher -Entry $script:ThreeCustomer -Param @{ GlobalMaxConcurrentDrills = 1; PerCustomerMaxConcurrentDrills = 1 }
                Get-EventTypeList -Run $run | Should -Be @('drill.skipped', 'admission.held', 'drill.started', 'schedule.tick')
                ($run.Event[0].reason, $run.Event[0].severity, $run.Event[0].scheduleId) -join ',' | Should -BeExactly 'duplicate-trigger,info,a1'
                @($script:World.Post | ForEach-Object { $_.ScheduleId }) | Should -Be @('b1')
                ($run.Event[1].scheduleId, $run.Event[1].reason, $run.Event[1].position) -join ',' | Should -BeExactly 'c1,global-limit,1'
                Get-TickCount -Run $run | Should -BeExactly '3,3,1,1,1'
            }
            It 'writes drill.skipped claim-failed (warning) for every window when the marker read fails, and then there is nothing to admit and no active-set read' {
                $script:World.MarkerFail = 500
                $run = Invoke-Dispatcher -Entry $script:ThreeCustomer -Param @{ GlobalMaxConcurrentDrills = 2 }
                $run.Exit | Should -Be 0
                @($run.Event | Where-Object { $_.type -ceq 'drill.skipped' } | ForEach-Object { $_.reason + ':' + $_.severity }) | Should -Be @('claim-failed:warning', 'claim-failed:warning', 'claim-failed:warning')
                $script:World.GraphCall.Count | Should -Be 0
                Get-TickCount -Run $run | Should -BeExactly '3,3,0,3,0'
            }
            It 'writes drill.skipped active-unreadable (warning) for every waiting window and starts none when <Case>, and still writes the tick, so the next tick tries again (fail closed)' -ForEach @(
                @{ Case = 'the Graph read fails'; Fault = 'fail' }
                @{ Case = 'the Graph answer is truncated'; Fault = 'truncated' }
                @{ Case = 'the Graph answer has no rows'; Fault = 'no-rows' }
            ) {
                switch ($Fault) {
                    'fail' { $script:World.GraphFail = 500 }
                    'truncated' { $script:World.GraphTruncated = $true }
                    default { $script:World.GraphHasRows = $false }
                }
                $run = Invoke-Dispatcher -Entry $script:ThreeCustomer -Param @{ GlobalMaxConcurrentDrills = 5; PerCustomerMaxConcurrentDrills = 5 }
                $run.Exit | Should -Be 0
                Get-EventTypeList -Run $run | Should -Be @('drill.skipped', 'drill.skipped', 'drill.skipped', 'schedule.tick')
                foreach ($skip in @($run.Event[0..2])) { ($skip.reason, $skip.severity) -join ',' | Should -BeExactly 'active-unreadable,warning' }
                $script:World.Post.Count | Should -Be 0
                Get-TickCount -Run $run | Should -BeExactly '3,3,0,3,0'
            }
            It 'counts a failed executions read as no executions and goes on (the markers are the answer then)' {
                $script:World.Executions = $null
                $run = Invoke-Dispatcher -Entry @($script:ThreeCustomer[0]) -Param @{ GlobalMaxConcurrentDrills = 2; PerCustomerMaxConcurrentDrills = 1 }
                Get-EventTypeList -Run $run | Should -Be @('drill.started', 'schedule.tick')
            }
        }

        Context 'a window that the queue admitted and a check then held keeps its slot for the tick' {
            It 'writes admission.held with the wait and the customer and without a position for the window that the check holds, and gives the slot no one else' {
                $check = { param($window) if ($window.scheduleId -ceq 'a1') { [pscustomobject]@{ id = 'gate'; decision = 'block'; reason = 'budget' } } else { [pscustomobject]@{ id = 'gate'; decision = 'admit' } } }
                $run = Invoke-Dispatcher -Entry $script:ThreeCustomer -Param @{ GlobalMaxConcurrentDrills = 2; PerCustomerMaxConcurrentDrills = 1; AdmissionCheck = @($check) }
                Get-EventTypeList -Run $run | Should -Be @('admission.held', 'admission.held', 'drill.started', 'schedule.tick')
                $queueHeld = $run.Event[0]
                ($queueHeld.scheduleId, $queueHeld.reason, $queueHeld.position) -join ',' | Should -BeExactly 'c1,global-limit,1'
                $gateHeld = $run.Event[1]
                ($gateHeld.scheduleId, $gateHeld.reason, $gateHeld.customerId, $gateHeld.waitMinutes) -join ',' | Should -BeExactly 'a1,budget,cust-a,30'
                @($gateHeld.PSObject.Properties.Name) | Should -Not -Contain 'position'
                @($script:World.Post | ForEach-Object { $_.ScheduleId }) | Should -Be @('b1')
                Get-TickCount -Run $run | Should -BeExactly '3,3,1,0,2'
            }
        }

        Context 'the compute quota is read only when the job is given -RequiredVcpus, once for each region' {
            It 'makes no usages read at 0 vCPUs (the default) and no quota hold' {
                $run = Invoke-Dispatcher -Entry $script:ThreeCustomer -Param @{ GlobalMaxConcurrentDrills = 5; PerCustomerMaxConcurrentDrills = 5 }
                Get-EventTypeList -Run $run | Should -Be @('drill.started', 'drill.started', 'drill.started', 'schedule.tick')
                @($script:World.RestCall | Where-Object { $_.Uri -like '*/usages?*' }).Count | Should -Be 0
            }
            It 'holds a window with the reason quota when the headroom of its region is short or unknown, takes the vCPUs of each admitted window off the headroom, and reads each region once' {
                $script:World.Usage['westus'] = ConvertFrom-Json -InputObject '{"value":[{"currentValue":96,"limit":100,"name":{"value":"cores","localizedValue":"Total Regional vCPUs"},"unit":"Count"}]}'
                $script:World.UsageFail['eastus'] = 500
                $entry = @(
                    @{ Id = 'a1'; Customer = 'cust-a'; Cron = $script:Daily0330; Region = 'westus' }, @{ Id = 'a2'; Customer = 'cust-a'; Cron = '15 3 * * *'; Region = 'westus' }
                    @{ Id = 'b1'; Customer = 'cust-b'; Cron = $script:Daily0330; Region = 'eastus' }
                )
                $run = Invoke-Dispatcher -Entry $entry -Param @{ GlobalMaxConcurrentDrills = 5; PerCustomerMaxConcurrentDrills = 5; RequiredVcpus = 4 }
                Get-EventTypeList -Run $run | Should -Be @('admission.held', 'admission.held', 'drill.started', 'schedule.tick')
                @(Get-EventOf -Run $run -Type 'admission.held' | ForEach-Object { $_.scheduleId + ':' + $_.reason + ':' + $_.position }) | Should -Be @('a1:quota:1', 'b1:quota:2')
                @($script:World.Post | ForEach-Object { $_.ScheduleId }) | Should -Be @('a2')
                $usage = @($script:World.RestCall | Where-Object { $_.Uri -like '*/usages?*' })
                $usage.Count | Should -Be 2
                @($usage | ForEach-Object { ($_.Uri -split '/')[-2] } | Sort-Object) | Should -Be @('eastus', 'westus')
            }
            It 'takes the requirement from FORGE_REQUIRED_VCPUS as well' {
                $script:World.Usage['westus'] = ConvertFrom-Json -InputObject '{"value":[{"currentValue":97,"limit":100,"name":{"value":"cores"},"unit":"Count"}]}'
                $run = Invoke-Dispatcher -Entry @($script:ThreeCustomer[0]) -Param @{ GlobalMaxConcurrentDrills = 5 } -Setting @{ FORGE_REQUIRED_VCPUS = '4' }
                Get-EventTypeList -Run $run | Should -Be @('admission.held', 'schedule.tick')
                $run.Event[0].reason | Should -BeExactly 'quota'
            }
        }

        Context '-WhatIf: the queue is read and decides as in a real run, and nothing is started' {
            It 'reads the active set, holds what a real run would hold, and writes drill.skipped what-if for the windows that it would start (the slot of a what-if window is taken)' {
                $run = Invoke-Dispatcher -Entry $script:ThreeCustomer -Param @{ GlobalMaxConcurrentDrills = 1; PerCustomerMaxConcurrentDrills = 1; WhatIf = $true }
                $run.Exit | Should -Be 0
                $script:World.GraphCall.Count | Should -Be 1
                Get-EventTypeList -Run $run | Should -Be @('admission.held', 'admission.held', 'drill.skipped', 'schedule.tick')
                $run.Event[2].reason | Should -BeExactly 'what-if'
                $script:World.Post.Count | Should -Be 0
                Get-TickCount -Run $run | Should -BeExactly '3,3,0,1,2'
            }
        }

        Context 'the real gates answer in their own words and only the word admit passes the seam: the mapping of the default admission set' {
            BeforeAll { Import-Module (Join-Path $script:LibDir 'DrillCost.psm1') }

            It 'holds a window for the raw answer of the real budget gate even when it says allow, and gives the reason that the gate gave: <Case>' -ForEach @(
                @{ Case = 'allow'; Budget = 100; Measured = 10; Expected = 5; Reason = 'within-budget' }
                @{ Case = 'warn'; Budget = 100; Measured = 'unknown'; Expected = 5; Reason = 'spend-unknown' }
                @{ Case = 'block'; Budget = 100; Measured = 100; Expected = 5; Reason = 'measured-at-budget' }
            ) {
                $spend = if ($Measured -is [string]) { $null } else { $Measured }
                $answer = Test-DrillBudget -BudgetUsd $Budget -MeasuredUsd $spend -ExpectedUsd $Expected
                $answer.decision | Should -BeExactly $Case
                $check = { $answer }.GetNewClosure()
                $run = Invoke-Dispatcher -Entry @($script:ThreeCustomer[0]) -Param @{ GlobalMaxConcurrentDrills = 2; PerCustomerMaxConcurrentDrills = 1; AdmissionCheck = @($check) }
                Get-EventTypeList -Run $run | Should -Be @('admission.held', 'schedule.tick')
                $run.Event[0].reason | Should -BeExactly $Reason
                $script:World.Post.Count | Should -Be 0
            }
            It 'holds a window for the raw answer of the orphan gate too: its members are Decision and Count, so the check has no decision and no reason (admission-blocked)' {
                $answer = [pscustomobject]@{ Decision = 'allow'; Count = 0 }
                $check = { $answer }.GetNewClosure()
                $run = Invoke-Dispatcher -Entry @($script:ThreeCustomer[0]) -Param @{ GlobalMaxConcurrentDrills = 2; PerCustomerMaxConcurrentDrills = 1; AdmissionCheck = @($check) }
                Get-EventTypeList -Run $run | Should -Be @('admission.held', 'schedule.tick')
                $run.Event[0].reason | Should -BeExactly 'admission-blocked'
            }
            It 'starts the window, or holds it with the reason budget, when the check maps the real answer as the default admission set does (allow and warn admit, block holds): <Case>' -ForEach @(
                @{ Case = 'no budget'; Budget = 'none'; Measured = 'unknown'; Expected = 'unknown'; Mode = 'block'; Decision = 'allow'; Held = 'no' }
                @{ Case = 'within the budget'; Budget = 100; Measured = 10; Expected = 5; Mode = 'block'; Decision = 'allow'; Held = 'no' }
                @{ Case = 'spend unknown'; Budget = 100; Measured = 'unknown'; Expected = 5; Mode = 'block'; Decision = 'warn'; Held = 'no' }
                @{ Case = 'expected cost unknown'; Budget = 100; Measured = 10; Expected = 'unknown'; Mode = 'block'; Decision = 'warn'; Held = 'no' }
                @{ Case = 'projected over the budget'; Budget = 100; Measured = 98; Expected = 5; Mode = 'block'; Decision = 'block'; Held = 'yes' }
                @{ Case = 'at the budget'; Budget = 100; Measured = 100; Expected = 5; Mode = 'block'; Decision = 'block'; Held = 'yes' }
                @{ Case = 'projected over the budget in warn mode'; Budget = 100; Measured = 98; Expected = 5; Mode = 'warn'; Decision = 'warn'; Held = 'no' }
            ) {
                $arguments = @{ Mode = $Mode }
                if ($Budget -isnot [string]) { $arguments['BudgetUsd'] = $Budget }
                if ($Measured -isnot [string]) { $arguments['MeasuredUsd'] = $Measured }
                if ($Expected -isnot [string]) { $arguments['ExpectedUsd'] = $Expected }
                $answer = Test-DrillBudget @arguments
                $answer.decision | Should -BeExactly $Decision
                $mapped = if ($answer.decision -ceq 'block') { [pscustomobject]@{ id = 'budget'; decision = 'block'; reason = 'budget' } } else { [pscustomobject]@{ id = 'budget'; decision = 'admit'; reason = $null } }
                $check = { $mapped }.GetNewClosure()
                $run = Invoke-Dispatcher -Entry @($script:ThreeCustomer[0]) -Param @{ GlobalMaxConcurrentDrills = 2; PerCustomerMaxConcurrentDrills = 1; AdmissionCheck = @($check) }
                if ($Held -ceq 'yes') {
                    Get-EventTypeList -Run $run | Should -Be @('admission.held', 'schedule.tick')
                    ($run.Event[0].reason, $run.Event[0].customerId, $run.Event[0].waitMinutes) -join ',' | Should -BeExactly 'budget,cust-a,30'
                    $script:World.Post.Count | Should -Be 0
                }
                else {
                    Get-EventTypeList -Run $run | Should -Be @('drill.started', 'schedule.tick')
                    $script:World.Post.Count | Should -Be 1
                }
            }
            It 'starts the window, or holds it with the reason orphans, when the check maps an answer shaped like the one of the orphan gate (Decision and Count) the same way: <Decision>' -ForEach @(
                @{ Decision = 'allow'; Count = 0; Held = 'no' }
                @{ Decision = 'warn'; Count = 2; Held = 'no' }
                @{ Decision = 'block'; Count = 2; Held = 'yes' }
            ) {
                $answer = [pscustomobject]@{ Decision = $Decision; Count = $Count }
                $mapped = if ($answer.Decision -ceq 'block') { [pscustomobject]@{ id = 'orphans'; decision = 'block'; reason = 'orphans' } } else { [pscustomobject]@{ id = 'orphans'; decision = 'admit'; reason = $null } }
                $check = { $mapped }.GetNewClosure()
                $run = Invoke-Dispatcher -Entry @($script:ThreeCustomer[0]) -Param @{ GlobalMaxConcurrentDrills = 2; PerCustomerMaxConcurrentDrills = 1; AdmissionCheck = @($check) }
                if ($Held -ceq 'yes') {
                    Get-EventTypeList -Run $run | Should -Be @('admission.held', 'schedule.tick')
                    ($run.Event[0].reason, $run.Event[0].customerId, $run.Event[0].waitMinutes) -join ',' | Should -BeExactly 'orphans,cust-a,30'
                    $script:World.Post.Count | Should -Be 0
                }
                else {
                    Get-EventTypeList -Run $run | Should -Be @('drill.started', 'schedule.tick')
                    $script:World.Post.Count | Should -Be 1
                }
            }
        }

        Context 'requests: a request window waits in the same line as a schedule window' {
            It 'holds a request window behind the schedule window of its customer, and names the request in the event: the members are those of Get-DrillQueueEventMember, and the line is short' {
                $text = '[' + (New-RequestText -Id 'req-test-0001' -Customer 'cust-a' -Cell 'a1' -RequestedUtc '2026-10-26T03:30:00Z') + ']'
                $run = Invoke-Dispatcher -Entry @($script:ThreeCustomer[0]) -Param @{ GlobalMaxConcurrentDrills = 5; PerCustomerMaxConcurrentDrills = 1 } -Setting @{ FORGE_REQUESTS = $text }
                Get-EventTypeList -Run $run | Should -Be @('admission.held', 'drill.started', 'schedule.tick')
                $held = $run.Event[0]
                ($held.scheduleId, $held.requestId, $held.reason, $held.customerId, $held.position) -join ',' | Should -BeExactly 'req-test-0001,req-test-0001,customer-limit,cust-a,1'
                $held.runId | Should -BeExactly (Get-WindowRun -Schedule 'req-test-0001')
                $extension = @($held.PSObject.Properties.Name | Where-Object { $_ -cnotin @('schema', 'type', 'severity', 'reason', 'runId', 'requestId') } | Sort-Object)
                $extension | Should -Be @(Get-DrillQueueEventMember)
                [System.Text.Encoding]::UTF8.GetByteCount($run.Line[0]) | Should -BeLessThan 2047
                $run.Event[1].scheduleId | Should -BeExactly 'a1'
                Get-TickCount -Run $run | Should -BeExactly '1,2,1,0,1'
            }
            It 'says window-expired once for a request window past its start window and inside the extra one, and gives it no slot' {
                $text = '[' + (New-RequestText -Id 'req-test-0002' -Origin 'signal' -State 'approved' -Required $true -DecidedUtc '2026-10-26T01:50:00Z' -SignalId @('sig-1')) + ']'
                $run = Invoke-Dispatcher -Entry @(@{ Id = 'a1'; Customer = 'cust-a'; Cron = '0 1 * * *' }) -Param @{ GlobalMaxConcurrentDrills = 1; PerCustomerMaxConcurrentDrills = 1 } -Setting @{ FORGE_REQUESTS = $text }
                Get-EventTypeList -Run $run | Should -Be @('drill.skipped', 'schedule.tick')
                ($run.Event[0].reason, $run.Event[0].severity, $run.Event[0].scheduleId) -join ',' | Should -BeExactly 'window-expired,warning,req-test-0002'
                $run.Event[0].runId | Should -BeExactly (Get-WindowRun -Schedule 'req-test-0002' -Start '2026-10-26T01:50:00Z')
                Get-TickCount -Run $run | Should -BeExactly '1,1,0,1,0'
                $script:World.Post.Count | Should -Be 0
                $late = '[' + (New-RequestText -Id 'req-test-0003' -Origin 'signal' -State 'approved' -Required $true -DecidedUtc '2026-10-25T20:00:00Z' -SignalId @('sig-1')) + ']'
                Get-EventTypeList -Run (Invoke-Dispatcher -Entry @(@{ Id = 'a1'; Customer = 'cust-a'; Cron = '0 1 * * *' }) -Param @{ GlobalMaxConcurrentDrills = 1 } -Setting @{ FORGE_REQUESTS = $late }) | Should -Be @('schedule.tick')
            }
            It 'never admits a request that awaits approval or was rejected, and writes nothing for it' {
                $text = '[' + (New-RequestText -Id 'req-test-0004' -Origin 'signal' -State 'awaiting-approval' -Required $true -SignalId @('sig-1')) + ',' + (New-RequestText -Id 'req-test-0005' -Origin 'signal' -State 'rejected' -Required $true -DecidedUtc '2026-10-26T03:40:00Z' -SignalId @('sig-1')) + ']'
                $run = Invoke-Dispatcher -Entry @(@{ Id = 'a1'; Customer = 'cust-a'; Cron = '0 1 * * *' }) -Param @{ GlobalMaxConcurrentDrills = 5 } -Setting @{ FORGE_REQUESTS = $text }
                Get-EventTypeList -Run $run | Should -Be @('schedule.tick')
                $script:World.Post.Count | Should -Be 0
                $script:World.GraphCall.Count | Should -Be 0
            }
            It 'starts an approved request of a signal with the schedule id of its request, in the order of its decision time, and writes drill.started for it' {
                $text = '[' + (New-RequestText -Id 'req-test-0006' -Origin 'signal' -State 'approved' -Required $true -DecidedUtc '2026-10-26T03:50:00Z' -SignalId @('sig-1')) + ']'
                $run = Invoke-Dispatcher -Entry @(@{ Id = 'a1'; Customer = 'cust-a'; Cron = '0 1 * * *' }) -Param @{ GlobalMaxConcurrentDrills = 5 } -Setting @{ FORGE_REQUESTS = $text }
                Get-EventTypeList -Run $run | Should -Be @('drill.started', 'schedule.tick')
                $run.Event[0].scheduleId | Should -BeExactly 'req-test-0006'
                $run.Line[0] | Should -Match '"windowStartUtc":"2026-10-26T03:50:00Z"'
                $script:World.Post[0].RunId | Should -BeExactly (Get-WindowRun -Schedule 'req-test-0006' -Start '2026-10-26T03:50:00Z')
            }
            It 'writes the skips of the intake (not valid, no target, blackout) ahead of the window events with the queue on, and counts them in skipped' {
                $blackout = @(@{ start = '2026-10-26T03:00:00Z'; end = '2026-10-26T03:45:00Z' })
                $text = '[{},' + (New-RequestText -Id 'req-test-0007' -Customer 'nobody' -Cell 'nowhere') + ',' + (New-RequestText -Id 'req-test-0008' -Customer 'cust-b' -Cell 'b1') + ']'
                $run = Invoke-Dispatcher -Entry @($script:ThreeCustomer[0], @{ Id = 'b1'; Customer = 'cust-b'; Cron = '0 1 * * *'; Blackout = $blackout }) -Param @{ GlobalMaxConcurrentDrills = 5 } -Setting @{ FORGE_REQUESTS = $text }
                Get-EventTypeList -Run $run | Should -Be @('drill.skipped', 'drill.skipped', 'drill.skipped', 'drill.started', 'schedule.tick')
                @($run.Event[0..2] | ForEach-Object { $_.reason }) | Should -Be @('invalid-drill-request', 'no-schedule-target', 'blackout')
                Get-TickCount -Run $run | Should -BeExactly '2,1,1,3,0'
            }
        }
    }
}

Describe 'the drill-queue stage module and its descriptor (the stage-result contract, the stage-descriptor contract)' {
    BeforeAll {
        $script:QueueAdapterPath = Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'stage-modules' 'protect' 'drill-queue.ps1'
        $script:QueueDescriptorPath = Join-Path $script:RepoRoot 'src' 'manifests' 'catalog' 'stage-modules' 'protect' 'drill-queue.json'
        $script:DescriptorSchemaPath = Join-Path $script:RepoRoot 'src' 'manifests' 'schema' 'stage-module-descriptor.schema.json'
        Import-Module (Join-Path $script:LibDir 'StageModule.Common.psm1')
        $script:QueueDescriptor = ConvertFrom-Json -InputObject ([System.IO.File]::ReadAllText($script:QueueDescriptorPath))
        $script:WeeklyRun = Get-DrillRunId -ScheduleId 'weekly-validation' -WindowStartUtc '2026-10-25T02:00:00Z'
        # Runs the adapter in this process with the identity variables of the test only (the three variables are cleared before and restored after) and returns every object that it wrote.
        function Invoke-QueueAdapter {
            [CmdletBinding()]
            param([hashtable]$EnvironmentValue = @{}, [string]$RunId = $script:WeeklyRun, [object]$DrillStart, [switch]$Preflight)
            $names = @('FORGE_RUN_ID', 'FORGE_SCHEDULE_ID', 'FORGE_WINDOW_START_UTC')
            $saved = @{}
            foreach ($key in $names) { $saved[$key] = [System.Environment]::GetEnvironmentVariable($key); [System.Environment]::SetEnvironmentVariable($key, [NullString]::Value) }
            foreach ($key in $EnvironmentValue.Keys) { [System.Environment]::SetEnvironmentVariable($key, $EnvironmentValue[$key]) }
            $context = [pscustomobject]@{ RunId = $RunId }
            if ($PSBoundParameters.ContainsKey('DrillStart')) { Add-Member -InputObject $context -NotePropertyName 'DrillWindow' -NotePropertyValue ([pscustomobject]@{ Start = $DrillStart }) }
            try { , @(& $script:QueueAdapterPath -Context $context -Options @{} -Preflight:$Preflight) }
            finally { foreach ($key in $names) { if ($null -eq $saved[$key]) { [System.Environment]::SetEnvironmentVariable($key, [NullString]::Value) } else { [System.Environment]::SetEnvironmentVariable($key, $saved[$key]) } } }
        }
        $script:WeeklyIdentity = @{ FORGE_RUN_ID = $script:WeeklyRun; FORGE_SCHEDULE_ID = 'weekly-validation'; FORGE_WINDOW_START_UTC = '2026-10-25T02:00:00Z' }
    }

    Context 'the descriptor' {
        It 'passes the descriptor schema of the stage-module framework, lies in the folder of its stage and is named after its id' {
            $json = [System.IO.File]::ReadAllText($script:QueueDescriptorPath)
            ($json | Test-Json -Schema ([System.IO.File]::ReadAllText($script:DescriptorSchemaPath)) -ErrorAction SilentlyContinue) | Should -BeTrue
            (Split-Path -Leaf (Split-Path -Parent $script:QueueDescriptorPath)) | Should -BeExactly $script:QueueDescriptor.stage
            [System.IO.Path]::GetFileNameWithoutExtension($script:QueueDescriptorPath) | Should -BeExactly $script:QueueDescriptor.id
        }
        It 'holds the values of the descriptor: protect, lifecycle-job, in-development, weight 0, no prerequisite, the reason manual-trigger, S04 S05 S06' {
            $d = $script:QueueDescriptor
            ($d.id, $d.tier, $d.group, $d.status, $d.stage, $d.class, $d.maturity, $d.verdictSource) -join ',' | Should -BeExactly 'drill-queue,P1,drill-lifecycle,in-development,protect,lifecycle-job,ga,control-plane'
            $d.native | Should -BeTrue
            $d.weight | Should -Be 0
            @($d.appliesTo) | Should -Be @('environment')
            @($d.docs) | Should -Be @('S04', 'S05', 'S06')
            @($d.reasons) | Should -Be @('manual-trigger')
            @($d.prerequisites).Count | Should -Be 0
            @($d.egress).Count | Should -Be 0
            @($d.retires).Count | Should -Be 0
            ($d.billing.model, $d.billing.unit) -join ',' | Should -BeExactly 'episodic,job execution'
            $d.implementation.script | Should -BeExactly 'drill-queue.ps1'
        }
        It 'is off, advisory and not required for <CellType>' -ForEach @(
            @{ CellType = 'validation-twin' }, @{ CellType = 'recovery-twin-ephemeral' }, @{ CellType = 'recovery-twin-persistent' }, @{ CellType = 'forensic' }, @{ CellType = 'analytics' }
        ) {
            $row = $script:QueueDescriptor.defaults.byCellType.$CellType
            ($row.enabled, $row.mode, $row.required) -join ',' | Should -BeExactly 'False,advisory,False'
        }
        It 'names the roles of its identity: the built-in Reader at the subscription and the built-in Log Analytics Reader at the workspace, and no action' {
            $role = @($script:QueueDescriptor.identityRoles)
            $role.Count | Should -Be 2
            ($role[0].kind, $role[0].name, $role[0].scope) -join ',' | Should -BeExactly 'builtin,Reader,subscription'
            ($role[1].kind, $role[1].name, $role[1].scope) -join ',' | Should -BeExactly 'builtin,Log Analytics Reader,workspace'
            foreach ($item in $role) { @($item.PSObject.Properties.Name) | Should -Not -Contain 'actions' }
        }
        It 'takes no option: the schema is closed and lists none, and the adapter indexes $Options nowhere and passes it to nobody' {
            $script:QueueDescriptor.options.schema.additionalProperties | Should -BeFalse
            @($script:QueueDescriptor.options.schema.properties.PSObject.Properties).Count | Should -Be 0
            $tokens = $null
            $errors = $null
            $tree = [System.Management.Automation.Language.Parser]::ParseFile($script:QueueAdapterPath, [ref]$tokens, [ref]$errors)
            @($errors).Count | Should -Be 0
            $uses = @($tree.FindAll({ param($node) $node -is [System.Management.Automation.Language.VariableExpressionAst] -and $node.VariablePath.UserPath -ceq 'Options' -and $node.Parent -isnot [System.Management.Automation.Language.ParameterAst] }, $true))
            $uses.Count | Should -Be 0 -Because 'the parameter is declared and never read'
        }
    }

    Context 'the adapter' {
        It 'returns not-applicable with the reason manual-trigger for a drill that no scheduler started, as one valid result' {
            $output = Invoke-QueueAdapter
            $output.Count | Should -Be 1
            $result = $output[0]
            ($result.stage, $result.module.id, $result.module.class, $result.module.maturity, $result.coverage.state, $result.coverage.reason) -join ',' | Should -BeExactly 'protect,drill-queue,lifecycle-job,ga,not-applicable,manual-trigger'
            (Test-StageModuleResult -Result $result).Valid | Should -BeTrue
        }
        It 'reports the wait of the drill: whole minutes from the start of the window to the start of the drill, with one inspected drill window and the pointers window and wait-minutes' {
            $output = Invoke-QueueAdapter -EnvironmentValue $script:WeeklyIdentity -DrillStart ([datetime]::new(2026, 10, 25, 2, 7, 30, [System.DateTimeKind]::Utc))
            $output.Count | Should -Be 1
            $result = $output[0]
            $result.coverage.state | Should -BeExactly 'complete'
            ($result.coverage.scope.unit, $result.coverage.scope.total, $result.coverage.scope.inspected, $result.coverage.scope.skipped, $result.coverage.scope.timedOut, $result.coverage.scope.failed) -join ',' | Should -BeExactly 'drill-window,1,1,0,0,0'
            $result.coverage.fraction | Should -Be 1
            @($result.evidence.queryIds) | Should -Be @('window:2026-10-25T02:00:00Z', 'wait-minutes:7')
            @($result.findings).Count | Should -Be 0
            @($result.measurements).Count | Should -Be 0
            (Test-StageModuleResult -Result $result).Valid | Should -BeTrue
        }
        It 'floors the wait and never reports it below 0: <Seconds> seconds is <Minutes> minutes' -ForEach @(
            @{ Seconds = -30; Minutes = 0 }, @{ Seconds = 0; Minutes = 0 }, @{ Seconds = 59; Minutes = 0 }, @{ Seconds = 60; Minutes = 1 }, @{ Seconds = 119; Minutes = 1 }, @{ Seconds = 120; Minutes = 2 }, @{ Seconds = 7199; Minutes = 119 }
        ) {
            $start = [datetime]::new(2026, 10, 25, 2, 0, 0, [System.DateTimeKind]::Utc).AddSeconds($Seconds)
            $output = Invoke-QueueAdapter -EnvironmentValue $script:WeeklyIdentity -DrillStart $start
            @($output[0].evidence.queryIds)[1] | Should -BeExactly "wait-minutes:$Minutes"
        }
        It 'takes the clock of the module for the start of the drill when the context has none, or one that is not a DateTime of kind Utc' -ForEach @(
            @{ Case = 'no DrillWindow member'; Pass = $false; Value = 'none' }
            @{ Case = 'a DateTime of kind Local'; Pass = $true; Value = ([datetime]::new(2026, 10, 25, 2, 7, 30, [System.DateTimeKind]::Local)) }
            @{ Case = 'a DateTime of kind Unspecified'; Pass = $true; Value = ([datetime]::new(2026, 10, 25, 2, 7, 30, [System.DateTimeKind]::Unspecified)) }
            @{ Case = 'a text'; Pass = $true; Value = '2026-10-25T02:07:30Z' }
        ) {
            $recent = [datetime]::UtcNow.AddMinutes(-10.5)
            $text = $recent.ToString('yyyy-MM-dd\THH:mm:ss\Z', [System.Globalization.CultureInfo]::InvariantCulture)
            $identity = @{ FORGE_RUN_ID = (Get-DrillRunId -ScheduleId 'weekly-validation' -WindowStartUtc $text); FORGE_SCHEDULE_ID = 'weekly-validation'; FORGE_WINDOW_START_UTC = $text }
            $output = if ($Pass) { Invoke-QueueAdapter -EnvironmentValue $identity -RunId $identity.FORGE_RUN_ID -DrillStart $Value } else { Invoke-QueueAdapter -EnvironmentValue $identity -RunId $identity.FORGE_RUN_ID }
            $output.Count | Should -Be 1
            $wait = [int](@($output[0].evidence.queryIds)[1] -replace '^wait-minutes:', '')
            $wait | Should -BeGreaterOrEqual 10 -Because $Case
            $wait | Should -BeLessOrEqual 12 -Because $Case
        }
        It 'treats <Case> as a manual drill: an identity that is not whole and consistent is never taken for the scheduler''s' -ForEach @(
            @{ Case = 'a run id that is not the run of the context'; Setting = @{ FORGE_RUN_ID = 'dr-20261025-00000000'; FORGE_SCHEDULE_ID = 'weekly-validation'; FORGE_WINDOW_START_UTC = '2026-10-25T02:00:00Z' }; Context = 'weekly' }
            @{ Case = 'a context of another run'; Setting = @{ FORGE_RUN_ID = 'weekly'; FORGE_SCHEDULE_ID = 'weekly-validation'; FORGE_WINDOW_START_UTC = '2026-10-25T02:00:00Z' }; Context = 'other' }
            @{ Case = 'a missing schedule id'; Setting = @{ FORGE_RUN_ID = 'weekly'; FORGE_WINDOW_START_UTC = '2026-10-25T02:00:00Z' }; Context = 'weekly' }
            @{ Case = 'a missing window start'; Setting = @{ FORGE_RUN_ID = 'weekly'; FORGE_SCHEDULE_ID = 'weekly-validation' }; Context = 'weekly' }
            @{ Case = 'a missing run id'; Setting = @{ FORGE_SCHEDULE_ID = 'weekly-validation'; FORGE_WINDOW_START_UTC = '2026-10-25T02:00:00Z' }; Context = 'weekly' }
            @{ Case = 'a window start with a fraction'; Setting = @{ FORGE_RUN_ID = 'weekly'; FORGE_SCHEDULE_ID = 'weekly-validation'; FORGE_WINDOW_START_UTC = '2026-10-25T02:00:00.0000000Z' }; Context = 'weekly' }
            @{ Case = 'a window start with an offset'; Setting = @{ FORGE_RUN_ID = 'weekly'; FORGE_SCHEDULE_ID = 'weekly-validation'; FORGE_WINDOW_START_UTC = '2026-10-25T02:00:00+00:00' }; Context = 'weekly' }
            @{ Case = 'a schedule id with a space'; Setting = @{ FORGE_RUN_ID = 'weekly'; FORGE_SCHEDULE_ID = 'weekly validation'; FORGE_WINDOW_START_UTC = '2026-10-25T02:00:00Z' }; Context = 'weekly' }
            @{ Case = 'a schedule id of another window'; Setting = @{ FORGE_RUN_ID = 'weekly'; FORGE_SCHEDULE_ID = 'monthly-recovery'; FORGE_WINDOW_START_UTC = '2026-10-25T02:00:00Z' }; Context = 'weekly' }
            @{ Case = 'a run id in capital letters'; Setting = @{ FORGE_RUN_ID = 'WEEKLY-UPPER'; FORGE_SCHEDULE_ID = 'weekly-validation'; FORGE_WINDOW_START_UTC = '2026-10-25T02:00:00Z' }; Context = 'weekly' }
            @{ Case = 'a window start that is a date that does not exist'; Setting = @{ FORGE_RUN_ID = 'weekly'; FORGE_SCHEDULE_ID = 'weekly-validation'; FORGE_WINDOW_START_UTC = '2026-02-30T02:00:00Z' }; Context = 'weekly' }
        ) {
            $environment = @{}
            foreach ($key in $Setting.Keys) { $environment[$key] = $Setting[$key] }
            if ($environment.ContainsKey('FORGE_RUN_ID') -and $environment['FORGE_RUN_ID'] -ceq 'weekly') { $environment['FORGE_RUN_ID'] = $script:WeeklyRun }
            if ($environment.ContainsKey('FORGE_RUN_ID') -and $environment['FORGE_RUN_ID'] -ceq 'WEEKLY-UPPER') { $environment['FORGE_RUN_ID'] = $script:WeeklyRun.ToUpperInvariant() }
            $contextRun = if ($Context -ceq 'other') { Get-DrillRunId -ScheduleId 'monthly-recovery' -WindowStartUtc '2026-11-01T02:00:00Z' } else { $script:WeeklyRun }
            $output = Invoke-QueueAdapter -EnvironmentValue $environment -RunId $contextRun
            $output.Count | Should -Be 1
            ($output[0].coverage.state, $output[0].coverage.reason) -join ',' | Should -BeExactly 'not-applicable,manual-trigger'
        }
        It 'returns nothing for -Preflight: it has no prerequisite' {
            (Invoke-QueueAdapter -Preflight -EnvironmentValue $script:WeeklyIdentity).Count | Should -Be 0
        }
        It 'only reads: it names no command that writes a file, a tag or a group, calls Azure or starts a process, and no queue module is imported by it' {
            $tokens = $null
            $errors = $null
            $tree = [System.Management.Automation.Language.Parser]::ParseFile($script:QueueAdapterPath, [ref]$tokens, [ref]$errors)
            @($errors).Count | Should -Be 0
            @($tree.FindAll({ param($node) $node -is [System.Management.Automation.Language.CommandAst] }, $true)).Count | Should -BeGreaterThan 5 -Because 'a scan of an empty file would find nothing'
            $writers = @('Set-Content', 'Add-Content', 'Out-File', 'New-Item', 'Remove-Item', 'Set-Item', 'Copy-Item', 'Move-Item', 'Invoke-ScanAzRest', 'Invoke-ScanAzGraph', 'Invoke-RestMethod', 'Invoke-WebRequest', 'az', 'Start-Process', 'Invoke-Expression', 'Write-Host')
            @($tree.FindAll({ param($node) $node -is [System.Management.Automation.Language.CommandAst] -and $node.GetCommandName() -in $writers }, $true)).Count | Should -Be 0
            @($tree.FindAll({ param($node) $node -is [System.Management.Automation.Language.StringConstantExpressionAst] -and $node.Value -match 'DrillQueue|ContinuousSignals' }, $true)).Count | Should -Be 0
        }
    }
}
