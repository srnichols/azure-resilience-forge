#Requires -Version 7.4

# The cost line, DrillCost.psm1, and its schema, src/scripts/dr-pipeline/schema/drill-cost-line.schema.json.
#
# What this file pins:
#   - the schema of the line: its $id, the three states and what each may carry (a pending or unavailable line never carries an amount), the
#     member list that the drill.cost event uses, and one refused variant for each rule;
#   - the query: the window (the drill days plus one day), the body (the resource-group dimension only, no tag branch), the answer (read by column name, summed
#     in decimal, one currency taken from the answer and never assumed), the bandwidth subtotal (a category that is a parameter with no default), the next link,
#     and the retries (HTTP 429 three times, then cost-throttled; 401 and 403 are role; anything else is engine-error);
#   - the state machine at the lag boundary (the minute before, the moment, the minute after), the rule that a measured line is final, and the variance;
#   - the estimate that Get-DrillEstimate reads from stage-0-protect-result.json and the three fixtures that pin it.
# Every answer of Cost Management here is a mock (the fixtures under tests/drill-lifecycle/fixtures/cost/answers are synthetic, or documented where Learn prints the
# sample) and every amount in them is invented: no cost decision has been measured, so nothing here claims that a query, a lag or a meter
# category was observed. What is not known is named in the test: unverified.
#
# Hygiene: one process runs every file of tests/unit (CI), so this file records which of the modules it touches were loaded before it, imports its own plainly
# (never -Force), removes only what it loaded, and the mocks keep their state in one global variable that AfterAll removes.

[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSAvoidGlobalVars', '', Justification = 'A mock runs in the scope of the module under test, where $script: is the module''s, so its state lives in one global that AfterAll removes.')]
param()

BeforeDiscovery {
    # One refused variant of a valid line for each rule of the schema: a text in the valid fixture is replaced by another (From to To), so that the change is the only
    # possible cause of the refusal. A fixture name stands for a file of tests/drill-lifecycle/fixtures/cost/lines.
    $script:RefusedLine = @(
        @{ Name = 'a pending line with an amount'; File = 'synthetic-line-pending.json'; From = '"amount": null'; To = '"amount": 1' }
        @{ Name = 'a pending line with a bandwidth amount'; File = 'synthetic-line-pending.json'; From = '"bandwidthAmount": null'; To = '"bandwidthAmount": 0.5' }
        @{ Name = 'a pending line with a currency'; File = 'synthetic-line-pending.json'; From = '"currency": null'; To = '"currency": "USD"' }
        @{ Name = 'a pending line without a reason'; File = 'synthetic-line-pending.json'; From = '"reason": "cost-pending"'; To = '"reason": null' }
        @{ Name = 'a pending line with another reason'; File = 'synthetic-line-pending.json'; From = '"reason": "cost-pending"'; To = '"reason": "no-usage-found"' }
        @{ Name = 'a pending line without the time of the next check'; File = 'synthetic-line-pending.json'; From = '"nextCheckUtc": "2026-10-28T10:00:00Z"'; To = '"nextCheckUtc": null' }
        @{ Name = 'a pending line with a variance'; File = 'synthetic-line-pending.json'; From = '"estimate": { "usd": 3.2, "line": "Estimated egress for this drill: 3.20 USD (synthetic example line)" }'; To = '"estimate": { "usd": 1, "line": null }, "variance": { "usd": 0, "percent": 0 }' }
        @{ Name = 'a measured line without an amount'; File = 'synthetic-line-measured.json'; From = '"amount": 3.9845'; To = '"amount": null' }
        @{ Name = 'a measured line without a currency'; File = 'synthetic-line-measured.json'; From = '"currency": "USD"'; To = '"currency": null' }
        @{ Name = 'a measured line with a reason'; File = 'synthetic-line-measured.json'; From = '"reason": null'; To = '"reason": "cost-pending"' }
        @{ Name = 'a measured line with a time of the next check'; File = 'synthetic-line-measured.json'; From = '"nextCheckUtc": null'; To = '"nextCheckUtc": "2026-10-28T10:00:00Z"' }
        @{ Name = 'a measured line with a negative amount'; File = 'synthetic-line-measured.json'; From = '"amount": 3.9845'; To = '"amount": -1' }
        @{ Name = 'a variance without an estimate'; File = 'synthetic-line-measured.json'; From = '"estimate": { "usd": 1, "line": "Estimated egress for this drill: 1.00 USD (synthetic example line)" },'; To = '' }
        @{ Name = 'an estimate without its line member'; File = 'synthetic-line-measured.json'; From = '"estimate": { "usd": 1, "line": "Estimated egress for this drill: 1.00 USD (synthetic example line)" }'; To = '"estimate": { "usd": 1 }' }
        @{ Name = 'an estimate below zero'; File = 'synthetic-line-measured.json'; From = '"estimate": { "usd": 1,'; To = '"estimate": { "usd": -1,' }
        @{ Name = 'a variance with a member that is not defined'; File = 'synthetic-line-measured.json'; From = '"variance": { "usd": 0.2345, "percent": 23.45 }'; To = '"variance": { "usd": 0.2345, "percent": 23.45, "bound": 1 }' }
        @{ Name = 'an unavailable line with an amount'; File = 'synthetic-line-unavailable.json'; From = '"amount": null'; To = '"amount": 2' }
        @{ Name = 'an unavailable line with a currency'; File = 'synthetic-line-unavailable.json'; From = '"currency": null'; To = '"currency": "USD"' }
        @{ Name = 'an unavailable line with the reason of a pending line'; File = 'synthetic-line-unavailable.json'; From = '"reason": "cost-throttled"'; To = '"reason": "cost-pending"' }
        @{ Name = 'an unavailable line with a reason that is not listed'; File = 'synthetic-line-unavailable.json'; From = '"reason": "cost-throttled"'; To = '"reason": "unknown-reason"' }
        @{ Name = 'an unavailable line without the time of the next check'; File = 'synthetic-line-unavailable.json'; From = '"nextCheckUtc": "2026-10-29T10:05:00Z"'; To = '"nextCheckUtc": null' }
        @{ Name = 'a state that is not one of the three'; File = 'synthetic-line-measured.json'; From = '"state": "measured"'; To = '"state": "done"' }
        @{ Name = 'a member that the schema does not define'; File = 'synthetic-line-measured.json'; From = '"lagHours": 72,'; To = '"lagHours": 72, "tag": "x",' }
        @{ Name = 'a line without its tag coverage member'; File = 'synthetic-line-measured.json'; From = '"tagCoverage": { "tagged": 12, "untagged": 0 },'; To = '' }
        @{ Name = 'a run id with a final line feed'; File = 'synthetic-line-measured.json'; From = '"runId": "dr-20261025-62a956fd"'; To = '"runId": "dr-20261025-62a956fd\n"' }
        @{ Name = 'a run id in upper case'; File = 'synthetic-line-measured.json'; From = '"runId": "dr-20261025-62a956fd"'; To = '"runId": "DR-20261025-62A956FD"' }
        @{ Name = 'a schedule id that starts with a hyphen'; File = 'synthetic-line-measured.json'; From = '"scheduleId": "weekly-validation"'; To = '"scheduleId": "-weekly"' }
        @{ Name = 'a lag of zero hours'; File = 'synthetic-line-measured.json'; From = '"lagHours": 72'; To = '"lagHours": 0' }
        @{ Name = 'a lag above 720 hours'; File = 'synthetic-line-measured.json'; From = '"lagHours": 72'; To = '"lagHours": 721' }
        @{ Name = 'a lag that is not a whole number'; File = 'synthetic-line-measured.json'; From = '"lagHours": 72'; To = '"lagHours": 72.5' }
        @{ Name = 'a time of the next check with an offset'; File = 'synthetic-line-pending.json'; From = '"nextCheckUtc": "2026-10-28T10:00:00Z"'; To = '"nextCheckUtc": "2026-10-28T10:00:00+00:00"' }
        @{ Name = 'a time of the next check with a fraction of a second'; File = 'synthetic-line-pending.json'; From = '"nextCheckUtc": "2026-10-28T10:00:00Z"'; To = '"nextCheckUtc": "2026-10-28T10:00:00.5Z"' }
        @{ Name = 'a query window without its end'; File = 'synthetic-line-measured.json'; From = '"queryWindow": { "fromUtc": "2026-10-25T00:00:00Z", "toUtc": "2026-10-26T23:59:59Z" }'; To = '"queryWindow": { "fromUtc": "2026-10-25T00:00:00Z" }' }
        @{ Name = 'a tag coverage with a negative count'; File = 'synthetic-line-measured.json'; From = '"tagged": 12'; To = '"tagged": -1' }
        @{ Name = 'a currency that is not a code'; File = 'synthetic-line-measured.json'; From = '"currency": "USD"'; To = '"currency": "U S D"' }
    )
    $script:ValidLine = @('synthetic-line-pending.json', 'synthetic-line-measured.json', 'synthetic-line-measured-non-usd.json', 'synthetic-line-unavailable.json')
    $script:WindowCase = @(
        @{ Name = 'a drill inside one day'; Start = '2026-10-25T02:00:00Z'; End = '2026-10-25T10:00:00Z'; From = '2026-10-25T00:00:00Z'; To = '2026-10-26T23:59:59Z' }
        @{ Name = 'a drill that crosses midnight'; Start = '2026-10-25T23:30:00Z'; End = '2026-10-26T00:30:00Z'; From = '2026-10-25T00:00:00Z'; To = '2026-10-27T23:59:59Z' }
        @{ Name = 'a drill that starts and ends at midnight'; Start = '2026-10-25T00:00:00Z'; End = '2026-10-25T00:00:00Z'; From = '2026-10-25T00:00:00Z'; To = '2026-10-26T23:59:59Z' }
        @{ Name = 'a drill that ends in the last second of its day'; Start = '2026-10-25T02:00:00Z'; End = '2026-10-25T23:59:59Z'; From = '2026-10-25T00:00:00Z'; To = '2026-10-26T23:59:59Z' }
        @{ Name = 'the end of a month'; Start = '2026-10-31T20:00:00Z'; End = '2026-10-31T22:00:00Z'; From = '2026-10-31T00:00:00Z'; To = '2026-11-01T23:59:59Z' }
        @{ Name = 'the end of a year'; Start = '2026-12-31T08:00:00Z'; End = '2026-12-31T09:00:00Z'; From = '2026-12-31T00:00:00Z'; To = '2027-01-01T23:59:59Z' }
        @{ Name = 'the end of February in a common year'; Start = '2027-02-28T08:00:00Z'; End = '2027-02-28T09:00:00Z'; From = '2027-02-28T00:00:00Z'; To = '2027-03-01T23:59:59Z' }
        @{ Name = 'the end of February in a leap year'; Start = '2028-02-28T08:00:00Z'; End = '2028-02-28T09:00:00Z'; From = '2028-02-28T00:00:00Z'; To = '2028-02-29T23:59:59Z' }
        @{ Name = 'a drill of three days'; Start = '2026-10-25T08:00:00Z'; End = '2026-10-27T09:00:00Z'; From = '2026-10-25T00:00:00Z'; To = '2026-10-28T23:59:59Z' }
    )
    # The REST failures of the wrapper: the status that it read from az and the reason that the line gets.
    $script:FailureCase = @(
        @{ Name = '401'; Status = 401; Reason = 'role' }
        @{ Name = '403'; Status = 403; Reason = 'role' }
        @{ Name = '400'; Status = 400; Reason = 'engine-error' }
        @{ Name = '404'; Status = 404; Reason = 'engine-error' }
        @{ Name = '408'; Status = 408; Reason = 'engine-error' }
        @{ Name = '500'; Status = 500; Reason = 'engine-error' }
        @{ Name = '503'; Status = 503; Reason = 'engine-error' }
        @{ Name = '402'; Status = 402; Reason = 'engine-error' }
        @{ Name = '428'; Status = 428; Reason = 'engine-error' }
        @{ Name = '430'; Status = 430; Reason = 'engine-error' }
    )
    # An answer that is not what Learn's QueryResult is: each is one change to the measured answer (From to To), and each is engine-error, never a guess.
    $script:BadAnswer = @(
        @{ Name = 'an answer without properties'; From = '"properties": {'; To = '"other": {' }
        @{ Name = 'an answer without a PreTaxCost column'; From = '"name": "PreTaxCost"'; To = '"name": "Cost"' }
        @{ Name = 'an answer without a Currency column'; From = '"name": "Currency"'; To = '"name": "Money"' }
        @{ Name = 'an answer without rows'; From = '"rows": ['; To = '"others": [' }
        @{ Name = 'an answer whose rows are null'; From = '"rows": ['; To = '"rows": null, "others": [' }
        @{ Name = 'a cost cell that is a text'; From = '[ 1.2345, "Example Transfer", "USD" ]'; To = '[ "1.2345", "Example Transfer", "USD" ]' }
        @{ Name = 'a cost cell that is null'; From = '[ 1.2345, "Example Transfer", "USD" ]'; To = '[ null, "Example Transfer", "USD" ]' }
        @{ Name = 'a cost cell that is a boolean'; From = '[ 1.2345, "Example Transfer", "USD" ]'; To = '[ true, "Example Transfer", "USD" ]' }
        @{ Name = 'a cost cell below zero'; From = '[ 1.2345, "Example Transfer", "USD" ]'; To = '[ -0.01, "Example Transfer", "USD" ]' }
        @{ Name = 'a row with too few cells'; From = '[ 0.5, "Example Storage", "USD" ]'; To = '[ 0.5, "Example Storage" ]' }
        @{ Name = 'a row that is not a list'; From = '[ 0.5, "Example Storage", "USD" ]'; To = '0.5' }
        @{ Name = 'a currency cell that is null'; From = '[ 0.5, "Example Storage", "USD" ]'; To = '[ 0.5, "Example Storage", null ]' }
        @{ Name = 'a currency cell that is a number'; From = '[ 0.5, "Example Storage", "USD" ]'; To = '[ 0.5, "Example Storage", 1 ]' }
        @{ Name = 'a currency cell that is not a code'; From = '[ 0.5, "Example Storage", "USD" ]'; To = '[ 0.5, "Example Storage", "US D" ]' }
        @{ Name = 'two currencies in one answer'; From = '[ 0.5, "Example Storage", "USD" ]'; To = '[ 0.5, "Example Storage", "EUR" ]' }
        @{ Name = 'a next link that is a number'; From = '"nextLink": null'; To = '"nextLink": 5' }
    )
}

BeforeAll {
    $script:RepoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..' '..' '..')).Path
    $script:LibDir = Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'lib'
    $script:ModulePath = Join-Path $script:LibDir 'DrillCost.psm1'
    $script:SchemaPath = Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'schema' 'drill-cost-line.schema.json'
    $script:StageResultSchemaPath = Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'schema' 'stage-result.v2.schema.json'
    $script:FixtureDir = Join-Path $script:RepoRoot 'tests' 'drill-lifecycle' 'fixtures' 'cost'

    # The modules that this file may load: the ones that were there before it are never removed.
    $script:OwnModuleName = @('DrillCost', 'DrillLifecycle.Common', 'ScanEngine.Common', 'ScanQuery', 'StageModule.Common', 'ScanJson')
    $script:ModulesBefore = @(Get-Module -All | Where-Object { $_.Name -in $script:OwnModuleName } | ForEach-Object { $_.Name })

    Import-Module (Join-Path $script:LibDir 'DrillLifecycle.Common.psm1')
    Import-Module (Join-Path $script:LibDir 'ScanEngine.Common.psm1')
    Import-Module (Join-Path $script:LibDir 'StageModule.Common.psm1')
    Import-Module $script:ModulePath

    $script:SubscriptionId = '00000000-0000-0000-0000-000000000000'
    $script:RunId = 'dr-20261025-62a956fd'
    $script:TwinRg = 'rg-forge-dt-dr-20261025-62a956fd'
    $script:SchemaText = [System.IO.File]::ReadAllText($script:SchemaPath)
    $script:Category = 'Example Transfer'
    # The drill of the vector run id: 02:00 to 10:00 UTC on 2026-10-25, so the boundary of the default lag of 72 hours is 2026-10-28T10:00:00Z.
    $script:DrillStart = [datetime]::new(2026, 10, 25, 2, 0, 0, [System.DateTimeKind]::Utc)
    $script:DrillEnd = [datetime]::new(2026, 10, 25, 10, 0, 0, [System.DateTimeKind]::Utc)
    $script:Boundary = [datetime]::new(2026, 10, 28, 10, 0, 0, [System.DateTimeKind]::Utc)

    # The state that the mocks keep, in one global that AfterAll removes (a mock runs in the scope of the module under test, where $script: is the module's).
    $global:DrillCostTest = @{
        Calls   = [System.Collections.Generic.List[object]]::new()
        Replies = [System.Collections.Generic.Queue[object]]::new()
        Waits   = [System.Collections.Generic.List[int]]::new()
    }

    function New-CostContext {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'It builds an object in memory and changes no state.')]
        param()
        [pscustomobject]@{ DeadlineUtc = [datetime]::UtcNow.AddMinutes(30); SubscriptionId = $script:SubscriptionId; WorkspaceResourceId = '' }
    }

    function Read-CostFixtureText {
        param([Parameter(Mandatory)][string]$Relative)
        [System.IO.File]::ReadAllText((Join-Path $script:FixtureDir $Relative))
    }

    function ConvertTo-InstantTextTree {
        # ConvertFrom-Json turns a text such as 2026-10-28T10:00:00Z into a DateTime. A line holds the texts that the module writes, so each DateTime goes back to its text.
        param([AllowNull()][object]$Value)
        if ($Value -is [datetime]) { return (ConvertTo-TagInstantText -Value $Value) }
        if ($Value -is [pscustomobject]) {
            foreach ($property in @($Value.PSObject.Properties)) { $property.Value = ConvertTo-InstantTextTree -Value $property.Value }
        }
        $Value
    }

    function Read-CostFixture {
        param([Parameter(Mandatory)][string]$Relative)
        $parsed = ConvertFrom-Json -InputObject (Read-CostFixtureText -Relative $Relative)
        if ($Relative -match '^lines[\\/]') { return (ConvertTo-InstantTextTree -Value $parsed) }
        $parsed
    }

    function New-RestFailure {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'It builds an object in memory and changes no state.')]
        param([Parameter(Mandatory)][AllowNull()][object]$Status)
        [System.Management.Automation.ErrorRecord]::new([ScanAzRestFailed]::new(1, $Status, [string]$Status, [string[]]@(), 'az rest POST failed.'), 'ScanAzRestFailed', [System.Management.Automation.ErrorCategory]::InvalidOperation, $null)
    }

    function Set-CostReply {
        # The answers of the mocked wrapper, in order: an object is returned and an error record is thrown. The recorded calls and waits start empty.
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'It sets a variable of the test and changes no system state.')]
        param([AllowEmptyCollection()][object[]]$Reply = @())
        $global:DrillCostTest.Calls.Clear()
        $global:DrillCostTest.Waits.Clear()
        $global:DrillCostTest.Replies = [System.Collections.Generic.Queue[object]]::new()
        foreach ($item in $Reply) { $global:DrillCostTest.Replies.Enqueue($item) }
    }

    function Get-Refusal {
        param([Parameter(Mandatory)][scriptblock]$Script)
        try { [void](& $Script) }
        catch { return $_ }
        $null
    }

    function Get-LineProblem {
        # The line as the text that a drill.cost event is made of, judged by the schema with Test-Json.
        param([Parameter(Mandatory)][object]$Line)
        $text = ConvertTo-Json -InputObject $Line -Depth 8 -Compress
        [pscustomobject]@{ Valid = ([bool](Test-Json -Json $text -Schema $script:SchemaText -ErrorAction SilentlyContinue)); Text = $text }
    }

    function Get-DrillCostLineFor {
        # One line at -Now with the defaults of the vector drill; a hashtable of more arguments overrides them.
        param([Parameter(Mandatory)][datetime]$Now, [hashtable]$Extra = @{})
        $arguments = @{ Context = (New-CostContext); RunId = $script:RunId; ScheduleId = 'weekly-validation'; TwinRg = $script:TwinRg; DrillStartUtc = $script:DrillStart; DrillEndUtc = $script:DrillEnd; NowUtc = $Now; RetryDelaySeconds = 0 }
        foreach ($key in $Extra.Keys) { $arguments[$key] = $Extra[$key] }
        Get-DrillCostLine @arguments
    }
}

AfterAll {
    Remove-Variable -Name DrillCostTest -Scope Global -ErrorAction SilentlyContinue
    # Remove only what this file loaded; never a module that another file had loaded before it.
    foreach ($name in @('DrillCost', 'StageModule.Common', 'ScanQuery', 'ScanEngine.Common', 'DrillLifecycle.Common')) {
        if ($name -cin $script:ModulesBefore) { continue }
        Get-Module -Name $name -ErrorAction SilentlyContinue | ForEach-Object { Remove-Module -ModuleInfo $_ -ErrorAction SilentlyContinue }
    }
    # Removing a module that nests a shared one (StageModule.Common nests ScanJson) takes the shared module out of the table too, and the module that still holds it keeps a copy that nobody can see:
    # put back what was there before.
    if ('ScanJson' -cin $script:ModulesBefore -and $null -eq (Get-Module -Name 'ScanJson' -All -ErrorAction SilentlyContinue)) { Import-Module (Join-Path $script:LibDir 'ScanJson.psm1') }
}

Describe 'drill-cost-line.schema.json' {
    It 'declares $id as the raw GitHub address of its own path' {
        $relative = [System.IO.Path]::GetRelativePath($script:RepoRoot, $script:SchemaPath).Replace('\', '/')
        $relative | Should -BeExactly 'src/scripts/dr-pipeline/schema/drill-cost-line.schema.json'
        (ConvertFrom-Json -InputObject $script:SchemaText).'$id' | Should -BeExactly ('https://raw.githubusercontent.com/srnichols/azure-resilience-forge/main/' + $relative)
    }

    It 'can refuse a document: it refuses an empty object (Test-Json answers True for every document when a schema cannot be parsed)' {
        (Test-Json -Json '{}' -Schema $script:SchemaText -ErrorAction SilentlyContinue) | Should -BeFalse
    }

    It 'accepts the valid line <_>' -ForEach $script:ValidLine {
        $text = Read-CostFixtureText -Relative (Join-Path 'lines' $_)
        (Test-Json -Json $text -Schema $script:SchemaText -ErrorAction SilentlyContinue) | Should -BeTrue
    }

    It 'refuses <Name>' -ForEach $script:RefusedLine {
        $text = Read-CostFixtureText -Relative (Join-Path 'lines' $File)
        $text.Contains($From) | Should -BeTrue -Because 'the text to replace is in the valid fixture'
        $changed = $text.Replace($From, $To)
        $changed | Should -Not -BeExactly $text
        (Test-Json -Json $changed -Schema $script:SchemaText -ErrorAction SilentlyContinue) | Should -BeFalse
    }

    It 'has the members of the drill.cost event: runId, state and the one list of the extension members that the module writes' {
        $names = @((ConvertFrom-Json -InputObject $script:SchemaText).properties.PSObject.Properties.Name | Sort-Object)
        $expected = @(@('runId', 'state') + @(Get-DrillCostEventMember) | Sort-Object)
        ($names -join ',') | Should -BeExactly ($expected -join ',')
    }

    It 'requires every member of the line except estimate and variance' {
        $required = @((ConvertFrom-Json -InputObject $script:SchemaText).required | Sort-Object)
        $expected = @(@('runId', 'state') + @(Get-DrillCostEventMember) | Where-Object { $_ -cnotin @('estimate', 'variance') } | Sort-Object)
        ($required -join ',') | Should -BeExactly ($expected -join ',')
    }
}

Describe 'Get-DrillCostDefault and Get-DrillCostEventMember' {
    It 'says that the lag is 72 hours, a 429 is retried 3 times after 15 seconds, the reconcile job paces its queries by 15 seconds, reads at most 20 runs per tick, and reads a run again after 24 hours at the earliest' {
        $default = Get-DrillCostDefault
        $default.LagHours | Should -Be 72
        $default.ThrottleRetryLimit | Should -Be 3
        $default.RetryDelaySeconds | Should -Be 15
        $default.PaceSeconds | Should -Be 15
        $default.MaxRunsPerTick | Should -Be 20
        $default.RecheckHours | Should -Be 24
        $default.LookbackDays | Should -Be 30
        $default.MaxCostPages | Should -Be 5
    }

    It 'names the dimension of the resource group in one place (unverified: whether Cost Management accepts it as a filter; the samples of Learn name the dimension ResourceGroup)' {
        (Get-DrillCostDefault).GroupDimension | Should -BeExactly 'ResourceGroupName'
    }

    It 'names the type of the cost query in one place, ActualCost: the type that Learn lists (a live read confirms it)' {
        (Get-DrillCostDefault).QueryType | Should -BeExactly 'ActualCost'
        (Get-DrillCostDefault).QueryType | Should -Not -BeExactly 'Usage'
    }

    It 'lists the event members once, equal to the default list' {
        $members = @(Get-DrillCostEventMember)
        $members | Should -Be @('scheduleId', 'amount', 'bandwidthAmount', 'currency', 'reason', 'queryWindow', 'lagHours', 'nextCheckUtc', 'tagCoverage', 'estimate', 'variance')
        @((Get-DrillCostDefault).EventMember) | Should -Be $members
    }
}

Describe 'Get-DrillCostWindow' {
    It 'gives <From> to <To> for <Name>' -ForEach $script:WindowCase {
        $window = Get-DrillCostWindow -DrillStartUtc ([datetime]::Parse($Start, [System.Globalization.CultureInfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::AdjustToUniversal -bor [System.Globalization.DateTimeStyles]::AssumeUniversal)) -DrillEndUtc ([datetime]::Parse($End, [System.Globalization.CultureInfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::AdjustToUniversal -bor [System.Globalization.DateTimeStyles]::AssumeUniversal))
        $window.fromUtc | Should -BeExactly $From
        $window.toUtc | Should -BeExactly $To
    }

    It 'has the extra day: the window ends in the day after the end of the drill, not in the day of its end' {
        $window = Get-DrillCostWindow -DrillStartUtc $script:DrillStart -DrillEndUtc $script:DrillEnd
        $window.toUtc | Should -BeExactly '2026-10-26T23:59:59Z'
        $window.toUtc | Should -Not -BeExactly '2026-10-25T23:59:59Z'
    }

    It 'reads a local time as the instant that it is' {
        $window = Get-DrillCostWindow -DrillStartUtc $script:DrillStart.ToLocalTime() -DrillEndUtc $script:DrillEnd.ToLocalTime()
        $window.fromUtc | Should -BeExactly '2026-10-25T00:00:00Z'
        $window.toUtc | Should -BeExactly '2026-10-26T23:59:59Z'
    }

    It 'refuses a time of unspecified kind, which could be read hours off, and a start after the end, each as ArgumentException that names the parameter' {
        $unspecified = [datetime]::SpecifyKind($script:DrillStart, [System.DateTimeKind]::Unspecified)
        $one = Get-Refusal { Get-DrillCostWindow -DrillStartUtc $unspecified -DrillEndUtc $script:DrillEnd }
        $one.Exception | Should -BeOfType ([System.ArgumentException])
        $one.Exception.ParamName | Should -BeExactly 'DrillStartUtc'
        $two = Get-Refusal { Get-DrillCostWindow -DrillStartUtc $script:DrillStart -DrillEndUtc ([datetime]::SpecifyKind($script:DrillEnd, [System.DateTimeKind]::Unspecified)) }
        $two.Exception.ParamName | Should -BeExactly 'DrillEndUtc'
        $three = Get-Refusal { Get-DrillCostWindow -DrillStartUtc $script:DrillEnd -DrillEndUtc $script:DrillStart }
        $three.Exception | Should -BeOfType ([System.ArgumentException])
        $four = Get-Refusal { Get-DrillCostWindow -DrillStartUtc $script:DrillStart -DrillEndUtc ([datetime]::new(9999, 12, 31, 12, 0, 0, [System.DateTimeKind]::Utc)) }
        $four.Exception | Should -BeOfType ([System.ArgumentException])
    }

    It 'writes the same text under a culture that has another calendar and another digit set: <Label>' -ForEach @(
        @{ Culture = 'ar-SA'; Calendar = 'UmAlQuraCalendar'; Label = 'ar-SA, counted by the UmAlQuraCalendar'; Probe = { [datetime]::new(2026, 11, 10).ToString('yyyy') }; Applied = '1448' }
        @{ Culture = 'th-TH'; Calendar = ''; Label = 'th-TH'; Probe = { [datetime]::new(2026, 11, 10).ToString('yyyy') }; Applied = '2569' }
        @{ Culture = 'tr-TR'; Calendar = ''; Label = 'tr-TR'; Probe = { 'I'.ToLower() }; Applied = [string][char]0x0131 }
    ) {
        # What a culture counts by is platform data (ar-SA: Um Al Qura on Windows and in Ubuntu 24.04, the Gregorian calendar in the newer CLDR of ubuntu-26.04), so the row sets its calendar on its own copy.
        $culture = [System.Globalization.CultureInfo]::new($Culture, $false)
        if ($Calendar -cne '') {
            $listed = @($culture.OptionalCalendars | Where-Object { $_.GetType().Name -ceq $Calendar })
            if ($listed.Count -eq 0) { Set-ItResult -Skipped -Because "this machine lists no $Calendar for $Culture; the th-TH row proves the same rule here"; return }
            $culture.DateTimeFormat.Calendar = $listed[0]
        }
        $saved = [System.Threading.Thread]::CurrentThread.CurrentCulture
        try {
            [System.Threading.Thread]::CurrentThread.CurrentCulture = $culture
            (& $Probe) | Should -BeExactly $Applied -Because 'this machine must apply the culture for the test to mean anything'
            $window = Get-DrillCostWindow -DrillStartUtc $script:DrillStart -DrillEndUtc $script:DrillEnd
            $window.fromUtc | Should -BeExactly '2026-10-25T00:00:00Z'
            $window.toUtc | Should -BeExactly '2026-10-26T23:59:59Z'
        }
        finally { [System.Threading.Thread]::CurrentThread.CurrentCulture = $saved }
    }
}

Describe 'New-DrillCostQueryBody' {
    BeforeAll {
        $script:Body = New-DrillCostQueryBody -TwinRg $script:TwinRg -Window (Get-DrillCostWindow -DrillStartUtc $script:DrillStart -DrillEndUtc $script:DrillEnd)
    }

    It 'sums PreTaxCost over a custom period, grouped by MeterCategory, with the query type ActualCost' {
        $script:Body['type'] | Should -BeExactly 'ActualCost'
        $script:Body['timeframe'] | Should -BeExactly 'Custom'
        $script:Body['timePeriod']['from'] | Should -BeExactly '2026-10-25T00:00:00Z'
        $script:Body['timePeriod']['to'] | Should -BeExactly '2026-10-26T23:59:59Z'
        $dataset = $script:Body['dataset']
        $dataset['granularity'] | Should -BeExactly 'None'
        $dataset['aggregation']['totalCost']['name'] | Should -BeExactly 'PreTaxCost'
        $dataset['aggregation']['totalCost']['function'] | Should -BeExactly 'Sum'
        @($dataset['grouping']).Count | Should -Be 1
        $dataset['grouping'][0]['type'] | Should -BeExactly 'Dimension'
        $dataset['grouping'][0]['name'] | Should -BeExactly 'MeterCategory'
    }

    It 'filters by the resource-group dimension equal to the twin group and by nothing else (no tag branch: the tag grouping is unknown)' {
        $filter = $script:Body['dataset']['filter']
        @($filter.Keys) | Should -Be @('dimensions')
        $filter['dimensions']['name'] | Should -BeExactly 'ResourceGroupName'
        $filter['dimensions']['operator'] | Should -BeExactly 'In'
        @($filter['dimensions']['values']) | Should -Be @($script:TwinRg)
        $text = ConvertTo-Json -InputObject $script:Body -Depth 10 -Compress
        $text | Should -Not -Match '(?i)"tags?"'
        $text | Should -Not -Match '(?i)"or"|"and"'
        $text | Should -Not -Match 'drillId'
    }

    It 'keeps a one-item list a list in the JSON that the wrapper sends' {
        $text = ConvertTo-Json -InputObject $script:Body -Depth 10 -Compress
        $text | Should -Match '"grouping":\[\{'
        $text | Should -Match '"values":\[\"rg-forge-dt-dr-20261025-62a956fd\"\]'
    }

    It 'refuses a group name that is not a group name, so that nothing odd reaches the query: <Name>' -ForEach @(
        @{ Name = 'an empty name'; Value = '' }
        @{ Name = 'a name with a quote'; Value = "rg-x'y" }
        @{ Name = 'a name with a space'; Value = 'rg x' }
        @{ Name = 'a name of 91 characters'; Value = ('a' * 91) }
        @{ Name = 'a name with a line feed at its end'; Value = "rg-x`n" }
        @{ Name = 'a name with a slash'; Value = 'rg/x' }
    ) {
        $refusal = Get-Refusal { New-DrillCostQueryBody -TwinRg $Value -Window ([pscustomobject]@{ fromUtc = '2026-10-25T00:00:00Z'; toUtc = '2026-10-26T23:59:59Z' }) }
        $refusal | Should -Not -BeNullOrEmpty
        $refusal.Exception.Message | Should -Not -Match 'rg-x'
    }
}

Describe 'Get-DrillCost' {
    BeforeEach {
        Mock Invoke-ScanAzRest -ModuleName DrillCost {
            $global:DrillCostTest.Calls.Add([pscustomobject]@{ Method = $Method; Uri = $Uri; Body = $Body; UriParameter = (Get-Variable -Name UriParameter -ValueOnly -ErrorAction SilentlyContinue) })
            $reply = $global:DrillCostTest.Replies.Dequeue()
            if ($reply -is [System.Management.Automation.ErrorRecord]) { throw $reply }
            $reply
        }
        Mock Wait-DrillCostPause -ModuleName DrillCost { $global:DrillCostTest.Waits.Add($Seconds) }
    }

    Context 'one answer' {
        It 'sends one POST at subscription scope with the api-version of the table, the body of New-DrillCostQueryBody and no other parameter' {
            Set-CostReply -Reply @(Read-CostFixture -Relative 'answers/synthetic-query-measured.json')
            [void](Get-DrillCost -Context (New-CostContext) -RunId $script:RunId -TwinRg $script:TwinRg -DrillStartUtc $script:DrillStart -DrillEndUtc $script:DrillEnd)
            $global:DrillCostTest.Calls.Count | Should -Be 1
            $call = $global:DrillCostTest.Calls[0]
            $call.Method | Should -BeExactly 'POST'
            $call.Uri | Should -BeExactly "/subscriptions/$($script:SubscriptionId)/providers/Microsoft.CostManagement/query?api-version=$(Get-DrillApiVersion -Name costQuery)"
            $call.UriParameter | Should -BeNullOrEmpty
            (ConvertTo-Json -InputObject $call.Body -Depth 10 -Compress) | Should -BeExactly (ConvertTo-Json -InputObject (New-DrillCostQueryBody -TwinRg $script:TwinRg -Window (Get-DrillCostWindow -DrillStartUtc $script:DrillStart -DrillEndUtc $script:DrillEnd)) -Depth 10 -Compress)
        }

        It 'sums the rows in decimal and takes the currency from the answer' {
            Set-CostReply -Reply @(Read-CostFixture -Relative 'answers/synthetic-query-measured.json')
            $cost = Get-DrillCost -Context (New-CostContext) -RunId $script:RunId -TwinRg $script:TwinRg -DrillStartUtc $script:DrillStart -DrillEndUtc $script:DrillEnd
            $cost.Outcome | Should -BeExactly 'measured'
            $cost.Reason | Should -BeNullOrEmpty
            $cost.Amount | Should -BeOfType ([decimal])
            $cost.Amount | Should -Be 3.9845
            $cost.Currency | Should -BeExactly 'USD'
            $cost.RowCount | Should -Be 3
            $cost.Attempts | Should -Be 1
            $cost.Window.fromUtc | Should -BeExactly '2026-10-25T00:00:00Z'
        }

        It 'gives no bandwidth subtotal when no category is given: there is no default category and none is taken from memory' {
            Set-CostReply -Reply @(Read-CostFixture -Relative 'answers/synthetic-query-measured.json')
            $cost = Get-DrillCost -Context (New-CostContext) -RunId $script:RunId -TwinRg $script:TwinRg -DrillStartUtc $script:DrillStart -DrillEndUtc $script:DrillEnd
            $cost.BandwidthAmount | Should -BeNullOrEmpty
            $cost.Amount | Should -Be 3.9845
        }

        It 'gives the subtotal of the category that is given, and never mixes it with the total' {
            Set-CostReply -Reply @(Read-CostFixture -Relative 'answers/synthetic-query-measured.json')
            $cost = Get-DrillCost -Context (New-CostContext) -RunId $script:RunId -TwinRg $script:TwinRg -DrillStartUtc $script:DrillStart -DrillEndUtc $script:DrillEnd -BandwidthMeterCategory $script:Category
            $cost.BandwidthAmount | Should -Be 1.2345
            $cost.Amount | Should -Be 3.9845
            $cost.BandwidthAmount | Should -Not -Be $cost.Amount
        }

        It 'gives zero for a category that no row has (no bandwidth usage), and compares the category without regard to letter case' {
            Set-CostReply -Reply @(Read-CostFixture -Relative 'answers/synthetic-query-measured.json')
            (Get-DrillCost -Context (New-CostContext) -RunId $script:RunId -TwinRg $script:TwinRg -DrillStartUtc $script:DrillStart -DrillEndUtc $script:DrillEnd -BandwidthMeterCategory 'Nothing Like It').BandwidthAmount | Should -Be 0
            Set-CostReply -Reply @(Read-CostFixture -Relative 'answers/synthetic-query-measured.json')
            (Get-DrillCost -Context (New-CostContext) -RunId $script:RunId -TwinRg $script:TwinRg -DrillStartUtc $script:DrillStart -DrillEndUtc $script:DrillEnd -BandwidthMeterCategory 'example TRANSFER').BandwidthAmount | Should -Be 1.2345
        }

        It 'adds the rows of a category that repeats' {
            $answer = Read-CostFixture -Relative 'answers/synthetic-query-measured.json'
            $answer.properties.rows = @(@(1, 'Example Transfer', 'USD'), @(2, 'Example Transfer', 'USD'), @(4, 'Example Storage', 'USD'))
            Set-CostReply -Reply @($answer)
            $cost = Get-DrillCost -Context (New-CostContext) -RunId $script:RunId -TwinRg $script:TwinRg -DrillStartUtc $script:DrillStart -DrillEndUtc $script:DrillEnd -BandwidthMeterCategory $script:Category
            $cost.Amount | Should -Be 7
            $cost.BandwidthAmount | Should -Be 3
        }

        It 'reads a row that is the only row of the answer (a list of one list)' {
            $answer = Read-CostFixture -Relative 'answers/synthetic-query-measured.json'
            $answer.properties.rows = @(, @(5, 'Example Transfer', 'USD'))
            Set-CostReply -Reply @($answer)
            $cost = Get-DrillCost -Context (New-CostContext) -RunId $script:RunId -TwinRg $script:TwinRg -DrillStartUtc $script:DrillStart -DrillEndUtc $script:DrillEnd -BandwidthMeterCategory $script:Category
            $cost.Outcome | Should -BeExactly 'measured'
            $cost.Amount | Should -Be 5
            $cost.RowCount | Should -Be 1
        }

        It 'does not assume USD: the currency of the answer is the currency of the amount' {
            Set-CostReply -Reply @(Read-CostFixture -Relative 'answers/synthetic-query-eur.json')
            $cost = Get-DrillCost -Context (New-CostContext) -RunId $script:RunId -TwinRg $script:TwinRg -DrillStartUtc $script:DrillStart -DrillEndUtc $script:DrillEnd
            $cost.Outcome | Should -BeExactly 'measured'
            $cost.Currency | Should -BeExactly 'EUR'
            $cost.Amount | Should -Be 4.5
        }

        It 'finds the cost and the currency by the name of the column, wherever it stands (the sample of Learn: documented)' {
            Set-CostReply -Reply @(Read-CostFixture -Relative 'answers/documented-query-learn-sample.json')
            $cost = Get-DrillCost -Context (New-CostContext) -RunId $script:RunId -TwinRg $script:TwinRg -DrillStartUtc $script:DrillStart -DrillEndUtc $script:DrillEnd
            $cost.Outcome | Should -BeExactly 'measured'
            $cost.Amount | Should -Be 2.10333307059661
            $cost.Currency | Should -BeExactly 'USD'
        }

        It 'cannot give a bandwidth subtotal from an answer that has no MeterCategory column: that is engine-error and never a zero' {
            Set-CostReply -Reply @(Read-CostFixture -Relative 'answers/documented-query-learn-sample.json')
            $cost = Get-DrillCost -Context (New-CostContext) -RunId $script:RunId -TwinRg $script:TwinRg -DrillStartUtc $script:DrillStart -DrillEndUtc $script:DrillEnd -BandwidthMeterCategory $script:Category
            $cost.Outcome | Should -BeExactly 'unavailable'
            $cost.Reason | Should -BeExactly 'engine-error'
            $cost.Amount | Should -BeNullOrEmpty
        }

        It 'reads a cost of exactly zero as measured: rows are rows' {
            $answer = Read-CostFixture -Relative 'answers/synthetic-query-measured.json'
            $answer.properties.rows = @(, @(0, 'Example Storage', 'USD'))
            Set-CostReply -Reply @($answer)
            $cost = Get-DrillCost -Context (New-CostContext) -RunId $script:RunId -TwinRg $script:TwinRg -DrillStartUtc $script:DrillStart -DrillEndUtc $script:DrillEnd
            $cost.Outcome | Should -BeExactly 'measured'
            $cost.Amount | Should -Be 0
        }

        It 'gives no-usage-found for an answer with no rows, and never measured zero' {
            Set-CostReply -Reply @(Read-CostFixture -Relative 'answers/synthetic-query-empty.json')
            $cost = Get-DrillCost -Context (New-CostContext) -RunId $script:RunId -TwinRg $script:TwinRg -DrillStartUtc $script:DrillStart -DrillEndUtc $script:DrillEnd
            $cost.Outcome | Should -BeExactly 'unavailable'
            $cost.Reason | Should -BeExactly 'no-usage-found'
            $cost.Amount | Should -BeNullOrEmpty
            $cost.Currency | Should -BeNullOrEmpty
        }

        It 'gives no-usage-found for no content at all (the answer 204 that Learn lists: the wrapper returns nothing)' {
            Set-CostReply -Reply @($null)
            $cost = Get-DrillCost -Context (New-CostContext) -RunId $script:RunId -TwinRg $script:TwinRg -DrillStartUtc $script:DrillStart -DrillEndUtc $script:DrillEnd
            $cost.Reason | Should -BeExactly 'no-usage-found'
        }

        It 'refuses <Name> as engine-error: an answer is read or it is not there' -ForEach $script:BadAnswer {
            $text = Read-CostFixtureText -Relative 'answers/synthetic-query-measured.json'
            $text.Contains($From) | Should -BeTrue -Because 'the text to replace is in the fixture'
            Set-CostReply -Reply @(ConvertFrom-Json -InputObject $text.Replace($From, $To))
            $cost = Get-DrillCost -Context (New-CostContext) -RunId $script:RunId -TwinRg $script:TwinRg -DrillStartUtc $script:DrillStart -DrillEndUtc $script:DrillEnd
            $cost.Outcome | Should -BeExactly 'unavailable'
            $cost.Reason | Should -BeExactly 'engine-error'
            $cost.Amount | Should -BeNullOrEmpty
            $cost.Currency | Should -BeNullOrEmpty
        }
    }

    Context 'the retries of HTTP 429 (three, then cost-throttled; the wrapper reads no header, so the delay is a parameter)' {
        It 'retries once and then measures: two calls, one wait of the delay' {
            Set-CostReply -Reply @((New-RestFailure -Status 429), (Read-CostFixture -Relative 'answers/synthetic-query-measured.json'))
            $cost = Get-DrillCost -Context (New-CostContext) -RunId $script:RunId -TwinRg $script:TwinRg -DrillStartUtc $script:DrillStart -DrillEndUtc $script:DrillEnd -RetryDelaySeconds 7
            $cost.Outcome | Should -BeExactly 'measured'
            $global:DrillCostTest.Calls.Count | Should -Be 2
            @($global:DrillCostTest.Waits) | Should -Be @(7)
            $cost.Attempts | Should -Be 2
        }

        It 'retries three times and then measures: four calls and three waits' {
            Set-CostReply -Reply @((New-RestFailure -Status 429), (New-RestFailure -Status 429), (New-RestFailure -Status 429), (Read-CostFixture -Relative 'answers/synthetic-query-measured.json'))
            $cost = Get-DrillCost -Context (New-CostContext) -RunId $script:RunId -TwinRg $script:TwinRg -DrillStartUtc $script:DrillStart -DrillEndUtc $script:DrillEnd
            $cost.Outcome | Should -BeExactly 'measured'
            $global:DrillCostTest.Calls.Count | Should -Be 4
            $global:DrillCostTest.Waits.Count | Should -Be 3
        }

        It 'gives cost-throttled when the third retry is throttled too: four calls and three waits, and no fifth call' {
            Set-CostReply -Reply @((New-RestFailure -Status 429), (New-RestFailure -Status 429), (New-RestFailure -Status 429), (New-RestFailure -Status 429), (Read-CostFixture -Relative 'answers/synthetic-query-measured.json'))
            $cost = Get-DrillCost -Context (New-CostContext) -RunId $script:RunId -TwinRg $script:TwinRg -DrillStartUtc $script:DrillStart -DrillEndUtc $script:DrillEnd
            $cost.Outcome | Should -BeExactly 'unavailable'
            $cost.Reason | Should -BeExactly 'cost-throttled'
            $cost.Amount | Should -BeNullOrEmpty
            $global:DrillCostTest.Calls.Count | Should -Be 4
            $global:DrillCostTest.Waits.Count | Should -Be 3
        }

        It 'uses the default delay of 15 seconds when none is given, and no wait at all when the delay is 0 seconds' {
            Set-CostReply -Reply @((New-RestFailure -Status 429), (Read-CostFixture -Relative 'answers/synthetic-query-measured.json'))
            [void](Get-DrillCost -Context (New-CostContext) -RunId $script:RunId -TwinRg $script:TwinRg -DrillStartUtc $script:DrillStart -DrillEndUtc $script:DrillEnd)
            @($global:DrillCostTest.Waits) | Should -Be @(15)
        }

        It 'reads the status of the wrapper when it is the text 429 as well as the number' {
            Set-CostReply -Reply @((New-RestFailure -Status '429'), (Read-CostFixture -Relative 'answers/synthetic-query-measured.json'))
            (Get-DrillCost -Context (New-CostContext) -RunId $script:RunId -TwinRg $script:TwinRg -DrillStartUtc $script:DrillStart -DrillEndUtc $script:DrillEnd).Outcome | Should -BeExactly 'measured'
        }

        It 'reads no header: the wrapper hands back none, and the retry waits for the parameter whatever the failure says' {
            Set-CostReply -Reply @((New-RestFailure -Status 429), (New-RestFailure -Status 429), (Read-CostFixture -Relative 'answers/synthetic-query-measured.json'))
            [void](Get-DrillCost -Context (New-CostContext) -RunId $script:RunId -TwinRg $script:TwinRg -DrillStartUtc $script:DrillStart -DrillEndUtc $script:DrillEnd -RetryDelaySeconds 3)
            @($global:DrillCostTest.Waits) | Should -Be @(3, 3)
        }
    }

    Context 'the other failures' {
        It 'gives <Reason> for HTTP <Name>, after one call and no wait' -ForEach $script:FailureCase {
            Set-CostReply -Reply @((New-RestFailure -Status $Status), (Read-CostFixture -Relative 'answers/synthetic-query-measured.json'))
            $cost = Get-DrillCost -Context (New-CostContext) -RunId $script:RunId -TwinRg $script:TwinRg -DrillStartUtc $script:DrillStart -DrillEndUtc $script:DrillEnd
            $cost.Outcome | Should -BeExactly 'unavailable'
            $cost.Reason | Should -BeExactly $Reason
            $cost.Amount | Should -BeNullOrEmpty
            $global:DrillCostTest.Calls.Count | Should -Be 1
            $global:DrillCostTest.Waits.Count | Should -Be 0
        }

        It 'gives engine-error for a failure that has no status, one that is not the wrapper''s, and a passed deadline' {
            foreach ($failure in @(
                    (New-RestFailure -Status $null),
                    [System.Management.Automation.ErrorRecord]::new([System.InvalidOperationException]::new('something else'), 'Other', [System.Management.Automation.ErrorCategory]::InvalidOperation, $null),
                    [System.Management.Automation.ErrorRecord]::new([ScanDeadlineExceeded]::new('The module deadline passed before the request was sent.'), 'ScanDeadlineExceeded', [System.Management.Automation.ErrorCategory]::InvalidOperation, $null),
                    [System.Management.Automation.ErrorRecord]::new([ScanAzRestRefused]::new('The parameter -Uri cannot be passed to az safely.'), 'ScanAzRestRefused', [System.Management.Automation.ErrorCategory]::InvalidOperation, $null))) {
                Set-CostReply -Reply @($failure)
                $cost = Get-DrillCost -Context (New-CostContext) -RunId $script:RunId -TwinRg $script:TwinRg -DrillStartUtc $script:DrillStart -DrillEndUtc $script:DrillEnd
                $cost.Reason | Should -BeExactly 'engine-error'
                $global:DrillCostTest.Waits.Count | Should -Be 0
            }
        }

        It 'does not repeat what the service answered in its result: the reason is a token and nothing else of the failure is kept' {
            Set-CostReply -Reply @((New-RestFailure -Status 500))
            $cost = Get-DrillCost -Context (New-CostContext) -RunId $script:RunId -TwinRg $script:TwinRg -DrillStartUtc $script:DrillStart -DrillEndUtc $script:DrillEnd
            (ConvertTo-Json -InputObject $cost -Depth 5 -Compress) | Should -Not -Match 'az rest'
        }
    }

    Context 'the next link' {
        BeforeAll {
            # The link that Learn's QueryResult describes: the same path, the version that was asked for and a skip token (percent-encoded, as a service writes it).
            $script:NextLink = 'https://management.azure.com/subscriptions/' + $script:SubscriptionId + '/providers/Microsoft.CostManagement/query?api-version=' + (Get-DrillApiVersion -Name costQuery) + '&%24skiptoken=abc%3D%3D'
        }

        BeforeEach {
            $script:Page1 = Read-CostFixture -Relative 'answers/synthetic-query-measured.json'
            $script:Page1.properties.rows = @(, @(1.5, 'Example Transfer', 'USD'))
            $script:Page1.properties.nextLink = $script:NextLink
            $script:Page2 = Read-CostFixture -Relative 'answers/synthetic-query-measured.json'
            $script:Page2.properties.rows = @(@(2, 'Example Transfer', 'USD'), @(0.25, 'Example Storage', 'USD'))
        }

        It 'follows it with the same body, the same path and the skip token as a parameter, and adds the rows of the second page' {
            Set-CostReply -Reply @($script:Page1, $script:Page2)
            $cost = Get-DrillCost -Context (New-CostContext) -RunId $script:RunId -TwinRg $script:TwinRg -DrillStartUtc $script:DrillStart -DrillEndUtc $script:DrillEnd -BandwidthMeterCategory $script:Category
            $global:DrillCostTest.Calls.Count | Should -Be 2
            $cost.Amount | Should -Be 3.75
            $cost.BandwidthAmount | Should -Be 3.5
            $cost.RowCount | Should -Be 3
            $second = $global:DrillCostTest.Calls[1]
            $second.Method | Should -BeExactly 'POST'
            $second.Uri | Should -BeExactly $global:DrillCostTest.Calls[0].Uri
            $second.Uri | Should -Not -Match 'skiptoken'
            $second.UriParameter.Keys | Should -Contain '$skiptoken'
            $second.UriParameter['$skiptoken'] | Should -BeExactly 'abc=='
            (ConvertTo-Json -InputObject $second.Body -Depth 10 -Compress) | Should -BeExactly (ConvertTo-Json -InputObject $global:DrillCostTest.Calls[0].Body -Depth 10 -Compress)
        }

        It 'does not ignore the second page: its rows are in the total' {
            Set-CostReply -Reply @($script:Page1, $script:Page2)
            (Get-DrillCost -Context (New-CostContext) -RunId $script:RunId -TwinRg $script:TwinRg -DrillStartUtc $script:DrillStart -DrillEndUtc $script:DrillEnd).Amount | Should -Not -Be 1.5
        }

        It 'does not follow a link to another host, another path, another scheme or one that has a user name: engine-error' {
            foreach ($link in @(
                    'https://example.invalid/subscriptions/' + $script:SubscriptionId + '/providers/Microsoft.CostManagement/query?api-version=x&%24skiptoken=a',
                    'https://management.azure.com/subscriptions/' + $script:SubscriptionId + '/providers/Microsoft.CostManagement/other?api-version=x&%24skiptoken=a',
                    'http://management.azure.com/subscriptions/' + $script:SubscriptionId + '/providers/Microsoft.CostManagement/query?api-version=x&%24skiptoken=a',
                    ('https://user' + [string][char]64 + 'management.azure.com/subscriptions/') + $script:SubscriptionId + '/providers/Microsoft.CostManagement/query?api-version=x&%24skiptoken=a',
                    'https://management.azure.com:8443/subscriptions/' + $script:SubscriptionId + '/providers/Microsoft.CostManagement/query?api-version=x&%24skiptoken=a',
                    'not a url')) {
                $script:Page1.properties.nextLink = $link
                Set-CostReply -Reply @($script:Page1, $script:Page2)
                $cost = Get-DrillCost -Context (New-CostContext) -RunId $script:RunId -TwinRg $script:TwinRg -DrillStartUtc $script:DrillStart -DrillEndUtc $script:DrillEnd
                $cost.Reason | Should -BeExactly 'engine-error' -Because $link
                $global:DrillCostTest.Calls.Count | Should -Be 1 -Because $link
            }
        }

        It 'follows a link whose host is written in another letter case' {
            $script:Page1.properties.nextLink = $script:NextLink.Replace('management.azure.com', 'MANAGEMENT.Azure.com')
            Set-CostReply -Reply @($script:Page1, $script:Page2)
            (Get-DrillCost -Context (New-CostContext) -RunId $script:RunId -TwinRg $script:TwinRg -DrillStartUtc $script:DrillStart -DrillEndUtc $script:DrillEnd).Outcome | Should -BeExactly 'measured'
        }

        It 'reads at most five pages and then gives engine-error, never a partial amount' {
            $pages = @(1..6 | ForEach-Object { ConvertFrom-Json -InputObject (ConvertTo-Json -InputObject $script:Page1 -Depth 10) })
            Set-CostReply -Reply $pages
            $cost = Get-DrillCost -Context (New-CostContext) -RunId $script:RunId -TwinRg $script:TwinRg -DrillStartUtc $script:DrillStart -DrillEndUtc $script:DrillEnd
            $cost.Outcome | Should -BeExactly 'unavailable'
            $cost.Reason | Should -BeExactly 'engine-error'
            $cost.Amount | Should -BeNullOrEmpty
            $global:DrillCostTest.Calls.Count | Should -Be 5
        }

        It 'shares the three retries of HTTP 429 between the pages: a retry of the second page counts against the same limit' {
            Set-CostReply -Reply @((New-RestFailure -Status 429), (New-RestFailure -Status 429), $script:Page1, (New-RestFailure -Status 429), (New-RestFailure -Status 429), $script:Page2)
            $cost = Get-DrillCost -Context (New-CostContext) -RunId $script:RunId -TwinRg $script:TwinRg -DrillStartUtc $script:DrillStart -DrillEndUtc $script:DrillEnd
            $cost.Reason | Should -BeExactly 'cost-throttled'
            $global:DrillCostTest.Waits.Count | Should -Be 3
        }

        It 'follows a link that has no parameter but the version, with an empty parameter table' {
            $script:Page1.properties.nextLink = 'https://management.azure.com/subscriptions/' + $script:SubscriptionId + '/providers/Microsoft.CostManagement/query?api-version=' + (Get-DrillApiVersion -Name costQuery)
            Set-CostReply -Reply @($script:Page1, $script:Page2)
            $cost = Get-DrillCost -Context (New-CostContext) -RunId $script:RunId -TwinRg $script:TwinRg -DrillStartUtc $script:DrillStart -DrillEndUtc $script:DrillEnd
            $cost.Outcome | Should -BeExactly 'measured'
            $global:DrillCostTest.Calls.Count | Should -Be 2
        }
    }

    Context 'the arguments' {
        It 'refuses a run id that is not a drill run id, a group that is not a group name, a category that is not printable, and a context without a subscription, before any call' {
            Set-CostReply -Reply @()
            foreach ($attempt in @(
                    { Get-DrillCost -Context (New-CostContext) -RunId 'DR-20261025-62A956FD' -TwinRg $script:TwinRg -DrillStartUtc $script:DrillStart -DrillEndUtc $script:DrillEnd },
                    { Get-DrillCost -Context (New-CostContext) -RunId $script:RunId -TwinRg "rg-x'" -DrillStartUtc $script:DrillStart -DrillEndUtc $script:DrillEnd },
                    { Get-DrillCost -Context (New-CostContext) -RunId $script:RunId -TwinRg $script:TwinRg -DrillStartUtc $script:DrillStart -DrillEndUtc $script:DrillEnd -BandwidthMeterCategory "bad`ncategory" },
                    { Get-DrillCost -Context ([pscustomobject]@{ DeadlineUtc = [datetime]::UtcNow }) -RunId $script:RunId -TwinRg $script:TwinRg -DrillStartUtc $script:DrillStart -DrillEndUtc $script:DrillEnd },
                    { Get-DrillCost -Context ([pscustomobject]@{ SubscriptionId = 'not-a-guid' }) -RunId $script:RunId -TwinRg $script:TwinRg -DrillStartUtc $script:DrillStart -DrillEndUtc $script:DrillEnd })) {
                (Get-Refusal $attempt) | Should -Not -BeNullOrEmpty
            }
            $global:DrillCostTest.Calls.Count | Should -Be 0
        }
    }
}

Describe 'Get-DrillEstimate (this group writes no estimator; the estimate is read from the result that the driver writes)' {
    BeforeAll {
        function Copy-ProtectFixture {
            # The fixture, with the name of the file that the driver writes, in a folder of its own under $TestDrive.
            param([Parameter(Mandatory)][string]$Name, [string]$Text)
            $folder = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
            [void](New-Item -ItemType Directory -Path $folder)
            if (-not $PSBoundParameters.ContainsKey('Text')) { $Text = Read-CostFixtureText -Relative (Join-Path 'protect' $Name) }
            [System.IO.File]::WriteAllText((Join-Path $folder 'stage-0-protect-result.json'), $Text, [System.Text.UTF8Encoding]::new($false))
            $folder
        }
    }

    It 'is built on fixtures that are stage-result v2 envelopes: the two synthetic files validate against the schema of the driver''s record' {
        $schema = [System.IO.File]::ReadAllText($script:StageResultSchemaPath)
        foreach ($name in @('synthetic-stage-0-with-egress-cost-model.json', 'synthetic-stage-0-other-module.json')) {
            (Test-Json -Json (Read-CostFixtureText -Relative (Join-Path 'protect' $name)) -Schema $schema -ErrorAction SilentlyContinue) | Should -BeTrue -Because $name
        }
    }

    It 'returns the estimate and the line of the egress-cost-model entry (the field reads)' {
        $estimate = Get-DrillEstimate -ArtifactsDir (Copy-ProtectFixture -Name 'synthetic-stage-0-with-egress-cost-model.json')
        $estimate.usd | Should -BeOfType ([decimal])
        $estimate.usd | Should -Be 3.2
        $estimate.line | Should -BeExactly 'Estimated egress for this drill: 3.20 USD (synthetic example line)'
    }

    It 'returns nothing when the file holds another protect module only, whatever cost that module carries' {
        Get-DrillEstimate -ArtifactsDir (Copy-ProtectFixture -Name 'synthetic-stage-0-other-module.json') | Should -BeNullOrEmpty
    }

    It 'returns nothing when there is no file: no egress cost model wrote one, or no protect module ran' {
        $empty = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        [void](New-Item -ItemType Directory -Path $empty)
        Get-DrillEstimate -ArtifactsDir $empty | Should -BeNullOrEmpty
        Get-DrillEstimate -ArtifactsDir (Join-Path $empty 'missing') | Should -BeNullOrEmpty
        Get-DrillEstimate -ArtifactsDir '' | Should -BeNullOrEmpty
    }

    It 'returns nothing for an estimate that is not a usable number, and never invents one: <Name>' -ForEach @(
        @{ Name = 'null (the estimator''s unavailable rate-missing)'; From = '"estimatedUsd": 3.2'; To = '"estimatedUsd": null' }
        @{ Name = 'a text'; From = '"estimatedUsd": 3.2'; To = '"estimatedUsd": "3.2"' }
        @{ Name = 'a boolean'; From = '"estimatedUsd": 3.2'; To = '"estimatedUsd": true' }
        @{ Name = 'below zero'; From = '"estimatedUsd": 3.2'; To = '"estimatedUsd": -1' }
        @{ Name = 'an object'; From = '"estimatedUsd": 3.2'; To = '"estimatedUsd": { "usd": 3.2 }' }
        @{ Name = 'missing'; From = '"cost": { "estimatedUsd": 3.2 }'; To = '"cost": { }' }
        @{ Name = 'a cost that is not an object'; From = '"cost": { "estimatedUsd": 3.2 }'; To = '"cost": 3.2' }
        @{ Name = 'a cost that is absent'; From = '"cost": { "estimatedUsd": 3.2 }'; To = '"unrelated": 1' }
    ) {
        $text = Read-CostFixtureText -Relative 'protect/synthetic-stage-0-with-egress-cost-model.json'
        $text.Contains($From) | Should -BeTrue -Because 'the text to replace is in the fixture'
        Get-DrillEstimate -ArtifactsDir (Copy-ProtectFixture -Name 'x' -Text $text.Replace($From, $To)) | Should -BeNullOrEmpty
    }

    It 'returns nothing for a file that is not JSON, not UTF-8, not an object, or has no list of module results' {
        foreach ($text in @('', 'not json', '[]', '{}', '{"moduleResults": 5}', '{"moduleResults": {}}')) {
            Get-DrillEstimate -ArtifactsDir (Copy-ProtectFixture -Name 'x' -Text $text) | Should -BeNullOrEmpty -Because $text
        }
    }

    It 'returns the estimate with no line when no finding of severity info carries one' {
        $text = (Read-CostFixtureText -Relative 'protect/synthetic-stage-0-with-egress-cost-model.json').Replace('"severity": "info", "category": "advisory"', '"severity": "low", "category": "configuration"')
        $estimate = Get-DrillEstimate -ArtifactsDir (Copy-ProtectFixture -Name 'x' -Text $text)
        $estimate.usd | Should -Be 3.2
        $estimate.line | Should -BeNullOrEmpty
    }

    It 'takes the title of the first finding of severity info, and no other finding' {
        $text = (Read-CostFixtureText -Relative 'protect/synthetic-stage-0-with-egress-cost-model.json').Replace('"findings": [', '"findings": [ { "id": "other", "severity": "medium", "category": "configuration", "title": "Not the line" }, { "id": "empty", "severity": "info", "category": "advisory", "title": "" },')
        (Get-DrillEstimate -ArtifactsDir (Copy-ProtectFixture -Name 'x' -Text $text)).line | Should -BeExactly 'Estimated egress for this drill: 3.20 USD (synthetic example line)'
    }

    It 'reads the entry of the module by its id, wherever it stands in the list, and never the entry of another module' {
        $text = Read-CostFixtureText -Relative 'protect/synthetic-stage-0-with-egress-cost-model.json'
        $other = ConvertFrom-Json -InputObject (Read-CostFixtureText -Relative 'protect/synthetic-stage-0-other-module.json')
        $document = ConvertFrom-Json -InputObject $text
        $document.moduleResults = @($other.moduleResults[0], $document.moduleResults[0])
        $estimate = Get-DrillEstimate -ArtifactsDir (Copy-ProtectFixture -Name 'x' -Text (ConvertTo-Json -InputObject $document -Depth 12))
        $estimate.usd | Should -Be 3.2
    }

    It 'matches the module id exactly: another letter case, a prefix and a suffix are other modules' {
        foreach ($id in @('Egress-Cost-Model', 'egress-cost-model-2', 'x-egress-cost-model', 'egress-cost-mode', 'egress cost model')) {
            $text = (Read-CostFixtureText -Relative 'protect/synthetic-stage-0-with-egress-cost-model.json').Replace('"id": "egress-cost-model"', '"id": "' + $id + '"')
            Get-DrillEstimate -ArtifactsDir (Copy-ProtectFixture -Name 'x' -Text $text) | Should -BeNullOrEmpty -Because $id
        }
    }

    It 'reads only a file of the run that is asked for, when a run id is given (a folder that several drills share)' {
        $folder = Copy-ProtectFixture -Name 'synthetic-stage-0-with-egress-cost-model.json'
        (Get-DrillEstimate -ArtifactsDir $folder -RunId 'dr-20261025-62a956fd').usd | Should -Be 3.2
        Get-DrillEstimate -ArtifactsDir $folder -RunId 'dr-20261026-62a956fd' | Should -BeNullOrEmpty
        Get-DrillEstimate -ArtifactsDir $folder -RunId 'DR-20261025-62A956FD' | Should -BeNullOrEmpty
        Get-DrillEstimate -ArtifactsDir $folder -RunId '' | Should -BeNullOrEmpty
    }

    It 'reads an estimate that has an exponent or a long fraction as the decimal that it is' {
        foreach ($case in @(@{ Text = '1.5e1'; Value = 15 }, @{ Text = '0.0000001'; Value = 0.0000001 }, @{ Text = '0'; Value = 0 })) {
            $text = (Read-CostFixtureText -Relative 'protect/synthetic-stage-0-with-egress-cost-model.json').Replace('"estimatedUsd": 3.2', '"estimatedUsd": ' + $case.Text)
            (Get-DrillEstimate -ArtifactsDir (Copy-ProtectFixture -Name 'x' -Text $text)).usd | Should -Be $case.Value -Because $case.Text
        }
    }

    It 'calls no estimator and holds no rate: the module names neither Get-ConnectEgressEstimate nor Format-ConnectEgressLine' {
        $text = [System.IO.File]::ReadAllText($script:ModulePath)
        $text | Should -Not -Match 'Get-ConnectEgressEstimate'
        $text | Should -Not -Match 'Format-ConnectEgressLine'
    }
}

Describe 'Get-DrillCostVariance' {
    It 'is the measured bandwidth charge minus the estimate, and that difference over the estimate as a percent: <Name>' -ForEach @(
        @{ Name = 'a charge above the estimate'; Estimate = 1; Measured = 1.2345; Usd = 0.2345; Percent = 23.45 }
        @{ Name = 'a charge below the estimate'; Estimate = 4; Measured = 3; Usd = -1; Percent = -25 }
        @{ Name = 'a charge equal to the estimate'; Estimate = 2.5; Measured = 2.5; Usd = 0; Percent = 0 }
        @{ Name = 'a third, rounded to two decimals'; Estimate = 3; Measured = 4; Usd = 1; Percent = 33.33 }
        @{ Name = 'two thirds, rounded up'; Estimate = 3; Measured = 5; Usd = 2; Percent = 66.67 }
        @{ Name = 'a half that rounds away from zero and not to the even digit'; Estimate = 8; Measured = 8.01; Usd = 0.01; Percent = 0.13 }
        @{ Name = 'a negative half that rounds away from zero'; Estimate = 8; Measured = 7.99; Usd = -0.01; Percent = -0.13 }
        @{ Name = 'a measured charge of zero'; Estimate = 2; Measured = 0; Usd = -2; Percent = -100 }
    ) {
        $variance = Get-DrillCostVariance -EstimateUsd $Estimate -MeasuredBandwidthUsd $Measured
        $variance.usd | Should -Be $Usd
        $variance.percent | Should -Be $Percent
    }

    It 'has no percent when the estimate is zero (no division), and still has the difference' {
        $variance = Get-DrillCostVariance -EstimateUsd 0 -MeasuredBandwidthUsd 1.5
        $variance.usd | Should -Be 1.5
        $variance.percent | Should -BeNullOrEmpty
        $variance.PSObject.Properties.Name | Should -Contain 'percent'
    }

    It 'has no variance when the estimate is missing, and never reads a missing value as zero: <Name>' -ForEach @(
        @{ Name = 'no estimate'; Estimate = 'none'; Measured = '1' }
        @{ Name = 'no measured charge'; Estimate = '1'; Measured = 'none' }
        @{ Name = 'neither'; Estimate = 'none'; Measured = 'none' }
    ) {
        $estimateValue = if ($Estimate -ceq 'none') { $null } else { [decimal]$Estimate }
        $measuredValue = if ($Measured -ceq 'none') { $null } else { [decimal]$Measured }
        Get-DrillCostVariance -EstimateUsd $estimateValue -MeasuredBandwidthUsd $measuredValue | Should -BeNullOrEmpty
    }

    It 'has no variance for an amount that is not in USD, or for a currency that is not written exactly USD' {
        foreach ($currency in @('EUR', 'usd', 'Usd', ' USD', 'USD ', '', 'US')) {
            Get-DrillCostVariance -EstimateUsd 1 -MeasuredBandwidthUsd 2 -Currency $currency | Should -BeNullOrEmpty -Because "[$currency]"
        }
        Get-DrillCostVariance -EstimateUsd 1 -MeasuredBandwidthUsd 2 -Currency $null | Should -BeNullOrEmpty
        (Get-DrillCostVariance -EstimateUsd 1 -MeasuredBandwidthUsd 2 -Currency 'USD').usd | Should -Be 1
    }

    It 'has no variance for an amount below zero: it is not an amount' {
        Get-DrillCostVariance -EstimateUsd -1 -MeasuredBandwidthUsd 2 | Should -BeNullOrEmpty
        Get-DrillCostVariance -EstimateUsd 1 -MeasuredBandwidthUsd -2 | Should -BeNullOrEmpty
    }

    It 'is exact in decimal: 0.3 against 0.1 + 0.2 has no difference' {
        $variance = Get-DrillCostVariance -EstimateUsd ([decimal]0.3) -MeasuredBandwidthUsd ([decimal]0.1 + [decimal]0.2)
        $variance.usd | Should -Be 0
    }
}

Describe 'Get-DrillCostLine: the state machine' {
    BeforeEach {
        Mock Invoke-ScanAzRest -ModuleName DrillCost {
            $global:DrillCostTest.Calls.Add([pscustomobject]@{ Method = $Method; Uri = $Uri; Body = $Body; UriParameter = (Get-Variable -Name UriParameter -ValueOnly -ErrorAction SilentlyContinue) })
            $reply = $global:DrillCostTest.Replies.Dequeue()
            if ($reply -is [System.Management.Automation.ErrorRecord]) { throw $reply }
            $reply
        }
        Mock Wait-DrillCostPause -ModuleName DrillCost { $global:DrillCostTest.Waits.Add($Seconds) }
        Set-CostReply -Reply @(Read-CostFixture -Relative 'answers/synthetic-query-measured.json')
    }

    Context 'the lag boundary: the end of the drill plus 72 hours is 2026-10-28T10:00:00Z' {
        It 'is pending the minute before the boundary, with the boundary as the time of the next check, and reads nothing' {
            $line = Get-DrillCostLineFor -Now $script:Boundary.AddMinutes(-1)
            $line.state | Should -BeExactly 'pending'
            $line.nextCheckUtc | Should -BeExactly '2026-10-28T10:00:00Z'
            $line.reason | Should -BeExactly 'cost-pending'
            $global:DrillCostTest.Calls.Count | Should -Be 0
        }

        It 'is pending the second before the boundary' {
            (Get-DrillCostLineFor -Now $script:Boundary.AddSeconds(-1)).state | Should -BeExactly 'pending'
            $global:DrillCostTest.Calls.Count | Should -Be 0
        }

        It 'reads the cost at the boundary itself (before the end plus the lag the state is always pending; from it on the query decides)' {
            $line = Get-DrillCostLineFor -Now $script:Boundary
            $line.state | Should -BeExactly 'measured'
            $global:DrillCostTest.Calls.Count | Should -Be 1
        }

        It 'reads the cost the minute after the boundary' {
            $line = Get-DrillCostLineFor -Now $script:Boundary.AddMinutes(1)
            $line.state | Should -BeExactly 'measured'
            $global:DrillCostTest.Calls.Count | Should -Be 1
        }

        It 'is pending a day and a half before the boundary, and does not move the boundary by a fraction of a second' {
            (Get-DrillCostLineFor -Now $script:Boundary.AddHours(-36)).state | Should -BeExactly 'pending'
            (Get-DrillCostLineFor -Now $script:Boundary.AddTicks(-1)).state | Should -BeExactly 'pending'
            $global:DrillCostTest.Calls.Count | Should -Be 0
        }

        It 'uses 72 hours when no lag is given, and the lag that is given otherwise: 24 hours moves the boundary to 2026-10-26T10:00:00Z' {
            (Get-DrillCostLineFor -Now $script:Boundary.AddMinutes(-1)).lagHours | Should -Be 72
            $short = Get-DrillCostLineFor -Now ([datetime]::new(2026, 10, 26, 9, 59, 0, [System.DateTimeKind]::Utc)) -Extra @{ LagHours = 24 }
            $short.state | Should -BeExactly 'pending'
            $short.nextCheckUtc | Should -BeExactly '2026-10-26T10:00:00Z'
            $short.lagHours | Should -Be 24
            (Get-DrillCostLineFor -Now ([datetime]::new(2026, 10, 26, 10, 0, 0, [System.DateTimeKind]::Utc)) -Extra @{ LagHours = 24 }).state | Should -BeExactly 'measured'
        }

        It 'reads a local clock as the instant that it is, and refuses one of unspecified kind' {
            (Get-DrillCostLineFor -Now $script:Boundary.AddMinutes(-1).ToLocalTime()).state | Should -BeExactly 'pending'
            (Get-DrillCostLineFor -Now $script:Boundary.ToLocalTime()).state | Should -BeExactly 'measured'
            $refusal = Get-Refusal { Get-DrillCostLineFor -Now ([datetime]::SpecifyKind($script:Boundary, [System.DateTimeKind]::Unspecified)) }
            $refusal.Exception | Should -BeOfType ([System.ArgumentException])
        }

        It 'counts the lag from the end of the drill and not from its start' {
            $line = Get-DrillCostLineFor -Now $script:Boundary.AddMinutes(-1) -Extra @{ DrillStartUtc = $script:DrillStart.AddHours(-5) }
            $line.nextCheckUtc | Should -BeExactly '2026-10-28T10:00:00Z'
        }

        It 'refuses a lag outside 1 to 720 hours' {
            foreach ($lag in @(0, -1, 721)) { (Get-Refusal { Get-DrillCostLineFor -Now $script:Boundary -Extra @{ LagHours = $lag } }) | Should -Not -BeNullOrEmpty -Because "$lag" }
        }
    }

    Context 'a pending line' {
        It 'has the members of the schema in order and carries no amount, no bandwidth subtotal and no currency, whatever the answer would be' {
            $line = Get-DrillCostLineFor -Now $script:Boundary.AddMinutes(-1)
            @($line.PSObject.Properties.Name) | Should -Be @('runId', 'scheduleId', 'state', 'amount', 'bandwidthAmount', 'currency', 'reason', 'queryWindow', 'lagHours', 'nextCheckUtc', 'tagCoverage')
            $line.amount | Should -BeNullOrEmpty
            $line.bandwidthAmount | Should -BeNullOrEmpty
            $line.currency | Should -BeNullOrEmpty
            $line.runId | Should -BeExactly $script:RunId
            $line.scheduleId | Should -BeExactly 'weekly-validation'
            $line.queryWindow.fromUtc | Should -BeExactly '2026-10-25T00:00:00Z'
            $line.queryWindow.toUtc | Should -BeExactly '2026-10-26T23:59:59Z'
            (Get-LineProblem -Line $line).Valid | Should -BeTrue
        }

        It 'carries the estimate that it is given and never a variance' {
            $line = Get-DrillCostLineFor -Now $script:Boundary.AddMinutes(-1) -Extra @{ Estimate = [pscustomobject]@{ usd = 3.2; line = 'an example line' }; BandwidthMeterCategory = $script:Category }
            $line.estimate.usd | Should -Be 3.2
            $line.estimate.line | Should -BeExactly 'an example line'
            $line.PSObject.Properties.Name | Should -Not -Contain 'variance'
            (Get-LineProblem -Line $line).Valid | Should -BeTrue
        }
    }

    Context 'a measured line' {
        It 'carries the amount and the currency of the answer, no reason and no time of the next check, and is valid' {
            $line = Get-DrillCostLineFor -Now $script:Boundary.AddMinutes(1)
            $line.state | Should -BeExactly 'measured'
            $line.amount | Should -Be 3.9845
            $line.currency | Should -BeExactly 'USD'
            $line.reason | Should -BeNullOrEmpty
            $line.nextCheckUtc | Should -BeNullOrEmpty
            $line.bandwidthAmount | Should -BeNullOrEmpty
            (Get-LineProblem -Line $line).Valid | Should -BeTrue
        }

        It 'carries the bandwidth subtotal when a category is given' {
            $line = Get-DrillCostLineFor -Now $script:Boundary.AddMinutes(1) -Extra @{ BandwidthMeterCategory = $script:Category }
            $line.bandwidthAmount | Should -Be 1.2345
            $line.amount | Should -Be 3.9845
        }

        It 'keeps the amount in the currency that came back and never relabels it: an amount in EUR stays EUR' {
            Set-CostReply -Reply @(Read-CostFixture -Relative 'answers/synthetic-query-eur.json')
            $line = Get-DrillCostLineFor -Now $script:Boundary.AddMinutes(1) -Extra @{ BandwidthMeterCategory = $script:Category }
            $line.state | Should -BeExactly 'measured'
            $line.currency | Should -BeExactly 'EUR'
            $line.amount | Should -Be 4.5
            (Get-LineProblem -Line $line).Valid | Should -BeTrue
        }

        It 'is final: a previous line that is measured comes back unchanged, before the boundary and after it, and nothing is read' {
            $previous = Read-CostFixture -Relative 'lines/synthetic-line-measured.json'
            $before = Get-DrillCostLineFor -Now $script:Boundary.AddHours(-30) -Extra @{ PreviousLine = $previous }
            $before.state | Should -BeExactly 'measured'
            $before.amount | Should -Be 3.9845
            $after = Get-DrillCostLineFor -Now $script:Boundary.AddHours(30) -Extra @{ PreviousLine = $previous }
            $after.state | Should -BeExactly 'measured'
            $after.amount | Should -Be 3.9845
            $global:DrillCostTest.Calls.Count | Should -Be 0
        }

        It 'is not downgraded by a later read that is throttled, refused or empty: the measured previous line wins' {
            $previous = Read-CostFixture -Relative 'lines/synthetic-line-measured.json'
            foreach ($reply in @((New-RestFailure -Status 429), (New-RestFailure -Status 403), (Read-CostFixture -Relative 'answers/synthetic-query-empty.json'))) {
                Set-CostReply -Reply @($reply)
                (Get-DrillCostLineFor -Now $script:Boundary.AddDays(2) -Extra @{ PreviousLine = $previous }).state | Should -BeExactly 'measured'
            }
        }

        It 'does not take a previous line that is not measured as final: a pending or unavailable previous line is read again' {
            foreach ($name in @('synthetic-line-pending.json', 'synthetic-line-unavailable.json')) {
                Set-CostReply -Reply @(Read-CostFixture -Relative 'answers/synthetic-query-measured.json')
                $line = Get-DrillCostLineFor -Now $script:Boundary.AddDays(2) -Extra @{ PreviousLine = (Read-CostFixture -Relative (Join-Path 'lines' $name)) }
                $line.state | Should -BeExactly 'measured' -Because $name
            }
        }

        It 'carries the variance of the bandwidth subtotal against the estimate when both are known and in USD' {
            $line = Get-DrillCostLineFor -Now $script:Boundary.AddMinutes(1) -Extra @{ BandwidthMeterCategory = $script:Category; Estimate = [pscustomobject]@{ usd = 1; line = $null } }
            $line.variance.usd | Should -Be 0.2345
            $line.variance.percent | Should -Be 23.45
            $line.estimate.usd | Should -Be 1
            (Get-LineProblem -Line $line).Valid | Should -BeTrue
        }

        It 'has an estimate and no variance when there is no bandwidth subtotal (no category), and no estimate and no variance when there is no estimate' {
            $noCategory = Get-DrillCostLineFor -Now $script:Boundary.AddMinutes(1) -Extra @{ Estimate = [pscustomobject]@{ usd = 1; line = $null } }
            $noCategory.PSObject.Properties.Name | Should -Contain 'estimate'
            $noCategory.PSObject.Properties.Name | Should -Not -Contain 'variance'
            Set-CostReply -Reply @(Read-CostFixture -Relative 'answers/synthetic-query-measured.json')
            $noEstimate = Get-DrillCostLineFor -Now $script:Boundary.AddMinutes(1) -Extra @{ BandwidthMeterCategory = $script:Category }
            $noEstimate.PSObject.Properties.Name | Should -Not -Contain 'estimate'
            $noEstimate.PSObject.Properties.Name | Should -Not -Contain 'variance'
        }

        It 'has an estimate and no variance when the amount is not in USD' {
            Set-CostReply -Reply @(Read-CostFixture -Relative 'answers/synthetic-query-eur.json')
            $line = Get-DrillCostLineFor -Now $script:Boundary.AddMinutes(1) -Extra @{ BandwidthMeterCategory = $script:Category; Estimate = [pscustomobject]@{ usd = 1; line = $null } }
            $line.PSObject.Properties.Name | Should -Contain 'estimate'
            $line.PSObject.Properties.Name | Should -Not -Contain 'variance'
        }

        It 'has the variance without a percent when the estimate is zero' {
            $line = Get-DrillCostLineFor -Now $script:Boundary.AddMinutes(1) -Extra @{ BandwidthMeterCategory = $script:Category; Estimate = [pscustomobject]@{ usd = 0; line = $null } }
            $line.variance.usd | Should -Be 1.2345
            $line.variance.percent | Should -BeNullOrEmpty
            (Get-LineProblem -Line $line).Valid | Should -BeTrue
        }
    }

    Context 'an unavailable line' {
        It 'is <Reason> after <Name>, carries no amount, no currency and no estimate-free guess, tells the next reconcile to try again in 24 hours, and is valid' -ForEach @(
            @{ Name = 'an empty answer'; Kind = 'empty'; Reason = 'no-usage-found' }
            @{ Name = 'four answers of HTTP 429'; Kind = '429'; Reason = 'cost-throttled' }
            @{ Name = 'HTTP 403'; Kind = '403'; Reason = 'role' }
            @{ Name = 'HTTP 401'; Kind = '401'; Reason = 'role' }
            @{ Name = 'HTTP 500'; Kind = '500'; Reason = 'engine-error' }
        ) {
            $reply = switch ($Kind) {
                'empty' { @(Read-CostFixture -Relative 'answers/synthetic-query-empty.json') }
                '429' { @((New-RestFailure -Status 429), (New-RestFailure -Status 429), (New-RestFailure -Status 429), (New-RestFailure -Status 429)) }
                default { @((New-RestFailure -Status ([int]$Kind))) }
            }
            Set-CostReply -Reply $reply
            $line = Get-DrillCostLineFor -Now $script:Boundary.AddMinutes(5) -Extra @{ BandwidthMeterCategory = $script:Category; Estimate = [pscustomobject]@{ usd = 1; line = $null } }
            $line.state | Should -BeExactly 'unavailable'
            $line.reason | Should -BeExactly $Reason
            $line.amount | Should -BeNullOrEmpty
            $line.bandwidthAmount | Should -BeNullOrEmpty
            $line.currency | Should -BeNullOrEmpty
            $line.nextCheckUtc | Should -BeExactly '2026-10-29T10:05:00Z'
            $line.PSObject.Properties.Name | Should -Not -Contain 'variance'
            (Get-LineProblem -Line $line).Valid | Should -BeTrue
        }
    }

    Context 'what the line passes through' {
        It 'holds the tag coverage that it is given, and none when it is not a pair of counts: <Name>' -ForEach @(
            @{ Name = 'text counts'; Tagged = '3'; Untagged = '1' }
            @{ Name = 'a negative count'; Tagged = -1; Untagged = 1 }
            @{ Name = 'a fractional count'; Tagged = 1.5; Untagged = 1 }
            @{ Name = 'a boolean count'; Tagged = $true; Untagged = 1 }
        ) {
            $line = Get-DrillCostLineFor -Now $script:Boundary.AddMinutes(-1) -Extra @{ TagCoverage = [pscustomobject]@{ tagged = $Tagged; untagged = $Untagged } }
            $line.tagCoverage | Should -BeNullOrEmpty
            (Get-DrillCostLineFor -Now $script:Boundary.AddMinutes(-1) -Extra @{ TagCoverage = $null }).tagCoverage | Should -BeNullOrEmpty
        }

        It 'holds the tag coverage of a pair of counts, as whole numbers' {
            $line = Get-DrillCostLineFor -Now $script:Boundary.AddMinutes(-1) -Extra @{ TagCoverage = [pscustomobject]@{ tagged = 3; untagged = 1 } }
            $line.tagCoverage.tagged | Should -Be 3
            $line.tagCoverage.untagged | Should -Be 1
            (Get-LineProblem -Line $line).Valid | Should -BeTrue
            $dictionary = Get-DrillCostLineFor -Now $script:Boundary.AddMinutes(-1) -Extra @{ TagCoverage = @{ tagged = 0; untagged = 12 } }
            $dictionary.tagCoverage.untagged | Should -Be 12
        }

        It 'holds no estimate that is not a usable one: no usd, a usd below zero or a usd that is a text' {
            foreach ($estimate in @([pscustomobject]@{ line = 'x' }, [pscustomobject]@{ usd = -1; line = 'x' }, [pscustomobject]@{ usd = 'x'; line = 'x' }, [pscustomobject]@{ usd = $null; line = 'x' })) {
                (Get-DrillCostLineFor -Now $script:Boundary.AddMinutes(-1) -Extra @{ Estimate = $estimate }).PSObject.Properties.Name | Should -Not -Contain 'estimate'
            }
        }

        It 'has no schedule id when none is given: a drill that is not scheduled has none' {
            (Get-DrillCostLineFor -Now $script:Boundary.AddMinutes(-1) -Extra @{ ScheduleId = $null }).scheduleId | Should -BeNullOrEmpty
            (Get-DrillCostLineFor -Now $script:Boundary.AddMinutes(-1) -Extra @{ ScheduleId = '' }).scheduleId | Should -BeNullOrEmpty
        }

        It 'refuses a schedule id that the lifecycle events could not carry, and a run id that is not a drill run id' {
            foreach ($id in @('-x', 'a b', ('a' * 81), "a`n")) { (Get-Refusal { Get-DrillCostLineFor -Now $script:Boundary -Extra @{ ScheduleId = $id } }) | Should -Not -BeNullOrEmpty -Because $id }
            (Get-Refusal { Get-DrillCostLineFor -Now $script:Boundary -Extra @{ RunId = 'run-1' } }) | Should -Not -BeNullOrEmpty
        }
    }
}

Describe 'Test-DrillTagCoverage (Resource Graph counts the resources of the group with and without drillId)' {
    BeforeEach {
        Mock Invoke-ScanAzGraph -ModuleName DrillCost {
            $global:DrillCostTest.Calls.Add([pscustomobject]@{ Query = $Query; SubscriptionId = (Get-Variable -Name SubscriptionId -ValueOnly -ErrorAction SilentlyContinue); PageSize = (Get-Variable -Name PageSize -ValueOnly -ErrorAction SilentlyContinue) })
            $reply = $global:DrillCostTest.Replies.Dequeue()
            if ($reply -is [System.Management.Automation.ErrorRecord]) { throw $reply }
            $reply
        }
        Mock Invoke-ScanAzRest -ModuleName DrillCost { throw 'Cost Management must not be called by the tag check.' }
    }

    It 'counts the resources that carry the run id and those that do not, and says tag-missing for any resource without it' {
        Set-CostReply -Reply @([pscustomobject]@{ Rows = @([pscustomobject]@{ total = 12; tagged = 9 }); Truncated = $false })
        $coverage = Test-DrillTagCoverage -Context (New-CostContext) -RunId $script:RunId -TwinRg $script:TwinRg
        $coverage.tagged | Should -Be 9
        $coverage.untagged | Should -Be 3
        $coverage.reason | Should -BeExactly 'tag-missing'
        @($coverage.PSObject.Properties.Name) | Should -Be @('tagged', 'untagged', 'reason')
    }

    It 'has no reason when every resource carries the tag, and none for a group with no resource' {
        Set-CostReply -Reply @([pscustomobject]@{ Rows = @([pscustomobject]@{ total = 4; tagged = 4 }); Truncated = $false }, [pscustomobject]@{ Rows = @([pscustomobject]@{ total = 0; tagged = 0 }); Truncated = $false })
        $all = Test-DrillTagCoverage -Context (New-CostContext) -RunId $script:RunId -TwinRg $script:TwinRg
        $all.untagged | Should -Be 0
        $all.reason | Should -BeNullOrEmpty
        $none = Test-DrillTagCoverage -Context (New-CostContext) -RunId $script:RunId -TwinRg $script:TwinRg
        $none.tagged | Should -Be 0
        $none.untagged | Should -Be 0
        $none.reason | Should -BeNullOrEmpty
    }

    It 'reads the tag of the resources and not of the group, in the group and for the run id only, with one read and no mutation' {
        Set-CostReply -Reply @([pscustomobject]@{ Rows = @([pscustomobject]@{ total = 1; tagged = 1 }); Truncated = $false })
        [void](Test-DrillTagCoverage -Context (New-CostContext) -RunId $script:RunId -TwinRg $script:TwinRg)
        $global:DrillCostTest.Calls.Count | Should -Be 1
        $query = $global:DrillCostTest.Calls[0].Query
        $query | Should -Match '^resources \|'
        $query | Should -Not -Match 'resourcecontainers'
        $query | Should -Match "resourceGroup =~ 'rg-forge-dt-dr-20261025-62a956fd'"
        $query | Should -Match "tags\['drillId'\]\) == 'dr-20261025-62a956fd'"
        $query | Should -Match 'countif'
        $query | Should -Not -Match '(?i)\btake\b|\blimit\b|\btop\b'
    }

    It 'has no count when the read does not give one row of two whole counts: <Name>' -ForEach @(
        @{ Name = 'a refused call'; Kind = 'rest' }
        @{ Name = 'a passed deadline'; Kind = 'deadline' }
        @{ Name = 'a truncated answer'; Kind = 'truncated' }
        @{ Name = 'no row'; Kind = 'norow' }
        @{ Name = 'two rows'; Kind = 'tworows' }
        @{ Name = 'a count that is a text'; Kind = 'text' }
        @{ Name = 'a count below zero'; Kind = 'negative' }
        @{ Name = 'a count with a fraction'; Kind = 'fraction' }
        @{ Name = 'more tagged resources than resources'; Kind = 'more' }
        @{ Name = 'no count member'; Kind = 'nomember' }
    ) {
        $reply = switch ($Kind) {
            'rest' { [System.Management.Automation.ErrorRecord]::new([ScanAzRestFailed]::new(1, 403, '403', [string[]]@(), 'az rest POST failed.'), 'ScanAzRestFailed', [System.Management.Automation.ErrorCategory]::InvalidOperation, $null) }
            'deadline' { [System.Management.Automation.ErrorRecord]::new([ScanDeadlineExceeded]::new('The module deadline passed before the request was sent.'), 'ScanDeadlineExceeded', [System.Management.Automation.ErrorCategory]::InvalidOperation, $null) }
            'truncated' { [pscustomobject]@{ Rows = @([pscustomobject]@{ total = 12; tagged = 9 }); Truncated = $true } }
            'norow' { [pscustomobject]@{ Rows = @(); Truncated = $false } }
            'tworows' { [pscustomobject]@{ Rows = @([pscustomobject]@{ total = 12; tagged = 9 }, [pscustomobject]@{ total = 1; tagged = 1 }); Truncated = $false } }
            'text' { [pscustomobject]@{ Rows = @([pscustomobject]@{ total = '12'; tagged = 9 }); Truncated = $false } }
            'negative' { [pscustomobject]@{ Rows = @([pscustomobject]@{ total = 12; tagged = -1 }); Truncated = $false } }
            'fraction' { [pscustomobject]@{ Rows = @([pscustomobject]@{ total = 12.5; tagged = 9 }); Truncated = $false } }
            'more' { [pscustomobject]@{ Rows = @([pscustomobject]@{ total = 3; tagged = 4 }); Truncated = $false } }
            'nomember' { [pscustomobject]@{ Rows = @([pscustomobject]@{ total = 3 }); Truncated = $false } }
        }
        Set-CostReply -Reply @($reply)
        Test-DrillTagCoverage -Context (New-CostContext) -RunId $script:RunId -TwinRg $script:TwinRg | Should -BeNullOrEmpty
    }

    It 'reads a whole number that arrives as a double, as the integer that it is' {
        Set-CostReply -Reply @([pscustomobject]@{ Rows = @([pscustomobject]@{ total = [double]12; tagged = [double]9 }); Truncated = $false })
        (Test-DrillTagCoverage -Context (New-CostContext) -RunId $script:RunId -TwinRg $script:TwinRg).untagged | Should -Be 3
    }

    It 'throws a mistake of the caller and does not call it a read that failed: an exception that is not the wrapper''s, and an argument that is not valid' {
        Set-CostReply -Reply @([System.Management.Automation.ErrorRecord]::new([System.ArgumentException]::new('A Resource Graph query needs one subscription id.', 'SubscriptionId'), 'Mistake', [System.Management.Automation.ErrorCategory]::InvalidArgument, $null))
        (Get-Refusal { Test-DrillTagCoverage -Context (New-CostContext) -RunId $script:RunId -TwinRg $script:TwinRg }).Exception | Should -BeOfType ([System.ArgumentException])
        Set-CostReply -Reply @()
        (Get-Refusal { Test-DrillTagCoverage -Context (New-CostContext) -RunId 'run-1' -TwinRg $script:TwinRg }) | Should -Not -BeNullOrEmpty
        (Get-Refusal { Test-DrillTagCoverage -Context (New-CostContext) -RunId $script:RunId -TwinRg "rg-x' | take 1" }) | Should -Not -BeNullOrEmpty
        $global:DrillCostTest.Calls.Count | Should -Be 0
    }
}

Describe 'the drill.cost event: Write-DrillCostEvent, ConvertTo-DrillCostEventField and Read-DrillLogEvent' {
    BeforeAll {
        function Get-EventText {
            # The one line that Write-DrillCostEvent writes for a line.
            param([Parameter(Mandatory)][object]$Line)
            $captured = [System.Collections.Generic.List[string]]::new()
            $sink = { param($text) $captured.Add($text) }.GetNewClosure()
            Write-DrillCostEvent -Line $Line -Sink $sink
            $captured.Count | Should -Be 1
            $captured[0]
        }
        $script:EventSchemaText = [System.IO.File]::ReadAllText((Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'schema' 'lifecycle-event.schema.json'))
        function Read-OneEvent {
            param([Parameter(Mandatory)][string]$Text)
            $read = Read-DrillLogEvent -Row @([pscustomobject]@{ EventUtc = [datetime]::new(2026, 10, 29, 12, 0, 0, [System.DateTimeKind]::Utc); Log_s = $Text })
            $read.Invalid | Should -Be 0
            $read.Event.Count | Should -Be 1
            $read.Event[0]
        }
    }

    It 'writes one line for the line <_>: under 2,048 bytes, with the marker, the three envelope members first, and judged by the event schema' -ForEach $script:ValidLine {
        $line = Read-CostFixture -Relative (Join-Path 'lines' $_)
        $text = Get-EventText -Line $line
        [System.Text.Encoding]::UTF8.GetByteCount($text) | Should -BeLessThan 2048
        $text.StartsWith((Get-LifecycleEventMarker), [System.StringComparison]::Ordinal) | Should -BeTrue
        $text | Should -Not -Match '[\r\n]'
        (Test-Json -Json $text -Schema $script:EventSchemaText -ErrorAction SilentlyContinue) | Should -BeTrue
        $object = ConvertFrom-Json -InputObject $text
        @($object.PSObject.Properties.Name)[0..2] | Should -Be @('schema', 'type', 'severity')
        $object.type | Should -BeExactly 'drill.cost'
        $object.severity | Should -BeExactly $(if ($line.state -ceq 'unavailable') { 'warning' } else { 'info' })
        $object.runId | Should -BeExactly $line.runId
        $object.state | Should -BeExactly $line.state
        $allowed = @('schema', 'type', 'severity', 'runId', 'state') + @(Get-DrillCostEventMember)
        @($object.PSObject.Properties.Name | Where-Object { $_ -cnotin $allowed }) | Should -BeNullOrEmpty
    }

    It 'gives the line back as it was written: the writer and the reader agree on every member of <_>' -ForEach $script:ValidLine {
        $line = Read-CostFixture -Relative (Join-Path 'lines' $_)
        $entry = Read-OneEvent -Text (Get-EventText -Line $line)
        $entry.Type | Should -BeExactly 'drill.cost'
        $entry.RunId | Should -BeExactly $line.runId
        $read = $entry.Line
        $read.state | Should -BeExactly $line.state
        $read.scheduleId | Should -BeExactly $line.scheduleId
        $read.currency | Should -BeExactly $line.currency
        $read.reason | Should -BeExactly $line.reason
        $read.nextCheckUtc | Should -BeExactly $line.nextCheckUtc
        $read.queryWindow.fromUtc | Should -BeExactly $line.queryWindow.fromUtc
        $read.queryWindow.toUtc | Should -BeExactly $line.queryWindow.toUtc
        $read.lagHours | Should -Be $line.lagHours
        if ($null -eq $line.amount) { $read.amount | Should -BeNullOrEmpty } else { $read.amount | Should -Be ([decimal]$line.amount) }
        if ($null -eq $line.bandwidthAmount) { $read.bandwidthAmount | Should -BeNullOrEmpty } else { $read.bandwidthAmount | Should -Be ([decimal]$line.bandwidthAmount) }
        if ($null -eq $line.tagCoverage) { $read.tagCoverage | Should -BeNullOrEmpty } else { $read.tagCoverage.tagged | Should -Be $line.tagCoverage.tagged; $read.tagCoverage.untagged | Should -Be $line.tagCoverage.untagged }
        $hasEstimate = $null -ne $line.PSObject.Properties['estimate']
        ($null -ne $read.PSObject.Properties['estimate']) | Should -Be $hasEstimate
        if ($hasEstimate) { $read.estimate.usd | Should -Be ([decimal]$line.estimate.usd); $read.estimate.line | Should -BeExactly $line.estimate.line }
        $hasVariance = $null -ne $line.PSObject.Properties['variance']
        ($null -ne $read.PSObject.Properties['variance']) | Should -Be $hasVariance
        if ($hasVariance) { $read.variance.usd | Should -Be ([decimal]$line.variance.usd); $read.variance.percent | Should -Be ([decimal]$line.variance.percent) }
    }

    It 'writes no schedule id for a line that has none, and no estimate or variance for a line that has none, and writes the null members of the others' {
        $line = Read-CostFixture -Relative 'lines/synthetic-line-measured-non-usd.json'
        $object = ConvertFrom-Json -InputObject (Get-EventText -Line $line)
        $object.PSObject.Properties.Name | Should -Not -Contain 'scheduleId'
        $object.PSObject.Properties.Name | Should -Not -Contain 'estimate'
        $object.PSObject.Properties.Name | Should -Not -Contain 'variance'
        foreach ($name in @('amount', 'bandwidthAmount', 'currency', 'reason', 'queryWindow', 'lagHours', 'nextCheckUtc', 'tagCoverage')) { $object.PSObject.Properties.Name | Should -Contain $name }
    }

    It 'fits the largest line that the schema allows under 2,048 bytes, and cuts a long report line at 256 characters instead of refusing it' {
        $line = Read-CostFixture -Relative 'lines/synthetic-line-measured.json'
        $line.scheduleId = 'schedule-' + ('x' * 71)
        $line.estimate.line = 'e' * 400
        $line.amount = 79228162514264337593543950335
        $line.bandwidthAmount = 79228162514264337593543950335
        $text = Get-EventText -Line $line
        [System.Text.Encoding]::UTF8.GetByteCount($text) | Should -BeLessThan 2048
        (Read-OneEvent -Text $text).Line.estimate.line.Length | Should -Be 256
    }

    It 'redacts a report line that is shaped like a token, because the event goes through New-LifecycleEvent' {
        $line = Read-CostFixture -Relative 'lines/synthetic-line-measured.json'
        $canary = 'Bear' + 'er ' + ('Q' * 40)
        $line.estimate.line = 'before ' + $canary + ' after'
        $text = Get-EventText -Line $line
        $text.Contains('QQQQ') | Should -BeFalse
        $text.Contains('[redacted]') | Should -BeTrue
    }

    It 'writes nothing for a line that the event schema refuses: a run id that is not a run id' {
        $line = Read-CostFixture -Relative 'lines/synthetic-line-measured.json'
        $line.runId = 'run-1'
        $captured = [System.Collections.Generic.List[string]]::new()
        $sink = { param($text) $captured.Add($text) }.GetNewClosure()
        { Write-DrillCostEvent -Line $line -Sink $sink } | Should -Throw
        $captured.Count | Should -Be 0
    }

    It 'reads a row whose time is the text of an instant as well as a DateTime of kind Utc, and refuses every other time' {
        $text = Get-EventText -Line (Read-CostFixture -Relative 'lines/synthetic-line-measured.json')
        $good = @([datetime]::new(2026, 10, 29, 12, 0, 0, [System.DateTimeKind]::Utc), '2026-10-29T12:00:00Z', [datetime]::new(2026, 10, 29, 12, 0, 0, [System.DateTimeKind]::Utc).AddTicks(0))
        foreach ($time in $good) { (Read-DrillLogEvent -Row @([pscustomobject]@{ EventUtc = $time; Log_s = $text })).Event.Count | Should -Be 1 }
        $bad = @([datetime]::new(2026, 10, 29, 12, 0, 0, [System.DateTimeKind]::Utc).AddTicks(5), [datetime]::new(2026, 10, 29, 12, 0, 0, [System.DateTimeKind]::Local), [datetime]::new(2026, 10, 29, 12, 0, 0, [System.DateTimeKind]::Unspecified), [datetimeoffset]::new(2026, 10, 29, 12, 0, 0, [System.TimeSpan]::Zero), '2026-10-29T12:00:00+00:00', '2026-10-29 12:00:00Z', ' 2026-10-29T12:00:00Z', 5, $true)
        foreach ($time in $bad) {
            $read = Read-DrillLogEvent -Row @([pscustomobject]@{ EventUtc = $time; Log_s = $text })
            $read.Event.Count | Should -Be 0 -Because "[$time]"
            $read.Invalid | Should -Be 1
        }
    }

    It 'counts a row that holds no line, a line that is not JSON, a line that the schema refuses and a member of the wrong kind as invalid, and keeps the others' {
        $good = Get-EventText -Line (Read-CostFixture -Relative 'lines/synthetic-line-measured.json')
        $time = [datetime]::new(2026, 10, 29, 12, 0, 0, [System.DateTimeKind]::Utc)
        $rows = @(
            [pscustomobject]@{ EventUtc = $time; Log_s = $good }
            [pscustomobject]@{ EventUtc = $time; Log_s = '' }
            [pscustomobject]@{ EventUtc = $time; Log_s = $null }
            [pscustomobject]@{ EventUtc = $time; Log_s = 5 }
            [pscustomobject]@{ EventUtc = $time; Log_s = 'plain console text' }
            [pscustomobject]@{ EventUtc = $time; Log_s = $good.Replace('"state":"measured"', '"state":"done"') }
            [pscustomobject]@{ EventUtc = $time; Log_s = $good.Replace('"amount":3.9845', '"amount":"3.9845"') }
            [pscustomobject]@{ EventUtc = $time; Log_s = $good.Replace('"tagged":12', '"tagged":1.5') }
            [pscustomobject]@{ EventUtc = $time; Log_s = $good.Replace('"nextCheckUtc":null', '"nextCheckUtc":"2026-02-30T00:00:00Z"') }
            [pscustomobject]@{ Log_s = $good }
        )
        $read = Read-DrillLogEvent -Row $rows
        $read.Event.Count | Should -Be 1
        $read.Invalid | Should -Be 9
    }

    It 'reads no row at all as no event and no invalid row' {
        $read = Read-DrillLogEvent -Row @()
        $read.Event.Count | Should -Be 0
        $read.Invalid | Should -Be 0
    }

    It 'reads a drill.completed event with its verdict and its duration, and reads the other types by their envelope only' {
        $time = [datetime]::new(2026, 10, 25, 10, 0, 0, [System.DateTimeKind]::Utc)
        $completed = New-LifecycleEvent -Type 'drill.completed' -Severity 'info' -Field @{ runId = $script:RunId; scheduleId = 'weekly-validation'; overall = 'fail'; score = 41.5; durationSeconds = 28800 }
        $tick = New-LifecycleEvent -Type 'schedule.tick' -Severity 'info' -Field @{ scheduleCount = 2 }
        $read = Read-DrillLogEvent -Row @([pscustomobject]@{ EventUtc = $time; Log_s = $completed }, [pscustomobject]@{ EventUtc = $time; Log_s = $tick })
        $read.Invalid | Should -Be 0
        $read.Event[0].Type | Should -BeExactly 'drill.completed'
        $read.Event[0].Overall | Should -BeExactly 'fail'
        $read.Event[0].DurationSeconds | Should -Be 28800
        $read.Event[0].EventUtc | Should -BeExactly '2026-10-25T10:00:00Z'
        $read.Event[0].EventTime | Should -Be $time
        $read.Event[1].Type | Should -BeExactly 'schedule.tick'
        $read.Event[1].PSObject.Properties.Name | Should -Not -Contain 'Line'
    }
}

Describe 'Get-DrillEventQuery' {
    It 'selects by the marker and the type, for the console table, with no job filter' {
        $query = Get-DrillEventQuery -Type 'drill.completed', 'drill.cost'
        $query | Should -Match '^ContainerAppConsoleLogs_CL'
        $query | Should -Match 'startswith ''\{"schema":"forge\.lifecycle/1"'''
        $query | Should -Match 'contains ''"type":"drill\.completed"'' or Log_s contains ''"type":"drill\.cost"'''
        $query | Should -Match 'project EventUtc = bin\(TimeGenerated, 1s\), Log_s'
        $query | Should -Match 'order by EventUtc asc'
        $query | Should -Not -Match '(?i)job|scheduleId'
    }

    It 'refuses a type that is not a lifecycle event type and a schedule id that a lifecycle event cannot carry, so that nothing else reaches the text' {
        foreach ($type in @("drill.cost'", 'drill.cost" or 1==1', 'DRILL.COST', '', 'unknown.type')) { (Get-Refusal { Get-DrillEventQuery -Type $type }) | Should -Not -BeNullOrEmpty -Because "[$type]" }
        foreach ($id in @("a'b", 'a b', '', '-a', "a`n", ('a' * 81), 'a"b')) { (Get-Refusal { Get-DrillEventQuery -Type 'drill.cost' -ScheduleId $id }) | Should -Not -BeNullOrEmpty -Because "[$id]" }
    }

    It 'adds the schedule as a member test when one is given' {
        (Get-DrillEventQuery -Type 'drill.cost' -ScheduleId 'weekly-validation') | Should -Match 'contains ''"scheduleId":"weekly-validation"'''
    }
}

Describe 'Invoke-DrillCostReconcilePass' {
    BeforeAll {
        $script:Now = [datetime]::new(2026, 10, 29, 12, 0, 0, [System.DateTimeKind]::Utc)
        $script:Schedule = 'weekly'
        $script:LogContext = [pscustomobject]@{ DeadlineUtc = [datetime]::UtcNow.AddMinutes(30); SubscriptionId = $script:SubscriptionId; WorkspaceResourceId = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-example/providers/Microsoft.OperationalInsights/workspaces/law-example' }
        $global:DrillCostTest['Rows'] = @()
        $global:DrillCostTest['LogFailure'] = $null
        $global:DrillCostTest['Partial'] = $false
        $global:DrillCostTest['Lines'] = [System.Collections.Generic.List[object]]::new()

        function Get-RunIdOf {
            param([Parameter(Mandatory)][int]$Index)
            Get-DrillRunId -ScheduleId 'weekly' -WindowStartUtc ([datetime]::new(2026, 9, 1, 2, 0, 0, [System.DateTimeKind]::Utc).AddDays($Index))
        }

        function Get-CompletedRow {
            param([Parameter(Mandatory)][string]$Run, [Parameter(Mandatory)][datetime]$End, [string]$Schedule = 'weekly', [double]$Duration = 28800)
            [pscustomobject]@{ EventUtc = $End; Log_s = (New-LifecycleEvent -Type 'drill.completed' -Severity 'info' -Field @{ runId = $Run; scheduleId = $Schedule; overall = 'pass'; score = 90; durationSeconds = $Duration }) }
        }

        function Get-PendingLine {
            # The first line of a run as Get-DrillCostLine gives it at the end of the drill (nothing is read before the boundary).
            param([Parameter(Mandatory)][string]$Run, [Parameter(Mandatory)][datetime]$End, [string]$Schedule = 'weekly', [object]$Estimate = $null, [object]$Coverage = $null)
            Get-DrillCostLine -Context (New-CostContext) -RunId $Run -ScheduleId $Schedule -TwinRg ('rg-forge-dt-' + $Run) -DrillStartUtc $End.AddHours(-8) -DrillEndUtc $End -NowUtc $End -Estimate $Estimate -TagCoverage $Coverage
        }

        function Get-CostRowOf {
            param([Parameter(Mandatory)][object]$Line, [Parameter(Mandatory)][datetime]$Time)
            [pscustomobject]@{ EventUtc = $Time; Log_s = (New-LifecycleEvent -Type 'drill.cost' -Severity 'info' -Field (ConvertTo-DrillCostEventField -Line $Line)) }
        }

        function Use-Rows {
            [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseSingularNouns', '', Justification = 'It sets the rows that the mocked log query answers with, and the many calls of the tests read better with the plural.')]
            param([AllowEmptyCollection()][object[]]$Row = @(), [bool]$Partial = $false, [AllowNull()][object]$Failure = $null)
            $global:DrillCostTest['Rows'] = @($Row)
            $global:DrillCostTest['Partial'] = $Partial
            $global:DrillCostTest['LogFailure'] = $Failure
        }

        function Invoke-Pass {
            param([hashtable]$Extra = @{})
            $global:DrillCostTest.Lines.Clear()
            $arguments = @{ Context = $script:LogContext; NowUtc = $script:Now; PaceSeconds = 0; RetryDelaySeconds = 0; Emit = { param($line) $global:DrillCostTest.Lines.Add($line) } }
            foreach ($key in $Extra.Keys) { $arguments[$key] = $Extra[$key] }
            Invoke-DrillCostReconcilePass @arguments
        }

        # One run that is due: it ended on 2026-10-25 at 10:00, its first line is pending, with an estimate and a tag coverage.
        $script:End = [datetime]::new(2026, 10, 25, 10, 0, 0, [System.DateTimeKind]::Utc)
        $script:Run1 = Get-RunIdOf -Index 0
        $script:Estimate = [pscustomobject]@{ usd = 1; line = 'Estimated egress for this drill: 1.00 USD (synthetic example line)' }
        $script:Coverage = [pscustomobject]@{ tagged = 9; untagged = 3 }
        $script:BaseRows = @(
            (Get-CompletedRow -Run $script:Run1 -End $script:End)
            (Get-CostRowOf -Line (Get-PendingLine -Run $script:Run1 -End $script:End -Estimate $script:Estimate -Coverage $script:Coverage) -Time $script:End.AddSeconds(5))
        )
    }

    BeforeEach {
        Mock Invoke-ScanLogQuery -ModuleName DrillCost {
            $global:DrillCostTest.Calls.Add([pscustomobject]@{ Kind = 'log'; Query = $Query; Timespan = $Timespan; TableName = $TableName })
            if ($null -ne $global:DrillCostTest['LogFailure']) { throw $global:DrillCostTest['LogFailure'] }
            [pscustomobject]@{ Rows = $global:DrillCostTest['Rows']; Partial = $global:DrillCostTest['Partial'] }
        }
        Mock Invoke-ScanAzRest -ModuleName DrillCost {
            $global:DrillCostTest.Calls.Add([pscustomobject]@{ Kind = 'rest'; Method = $Method; Uri = $Uri; Body = $Body; UriParameter = (Get-Variable -Name UriParameter -ValueOnly -ErrorAction SilentlyContinue) })
            $reply = $global:DrillCostTest.Replies.Dequeue()
            if ($reply -is [System.Management.Automation.ErrorRecord]) { throw $reply }
            $reply
        }
        Mock Invoke-ScanAzGraph -ModuleName DrillCost { throw 'The reconcile pass must not call Resource Graph.' }
        Mock Wait-DrillCostPause -ModuleName DrillCost { $global:DrillCostTest.Waits.Add($Seconds) }
        Set-CostReply -Reply @(Read-CostFixture -Relative 'answers/synthetic-query-measured.json')
        Use-Rows -Row $script:BaseRows
    }

    Context 'a run that is due' {
        It 'reads the logs of the last 30 days for the completed and cost events, and the cost of the run once, in its own group and window' {
            $summary = Invoke-Pass
            $summary.Due | Should -Be 1
            $summary.Queried | Should -Be 1
            $summary.Emitted | Should -Be 1
            $log = @($global:DrillCostTest.Calls | Where-Object { $_.Kind -ceq 'log' })
            $log.Count | Should -Be 1
            $log[0].Timespan | Should -BeExactly 'P30D'
            $log[0].TableName | Should -BeExactly 'ContainerAppConsoleLogs_CL'
            $log[0].Query | Should -BeExactly (Get-DrillEventQuery -Type 'drill.completed', 'drill.cost')
            $rest = @($global:DrillCostTest.Calls | Where-Object { $_.Kind -ceq 'rest' })
            $rest.Count | Should -Be 1
            $rest[0].Method | Should -BeExactly 'POST'
            $rest[0].Body['dataset']['filter']['dimensions']['values'] | Should -Be @("rg-forge-dt-$($script:Run1)")
            $rest[0].Body['timePeriod']['from'] | Should -BeExactly '2026-10-25T00:00:00Z'
            $rest[0].Body['timePeriod']['to'] | Should -BeExactly '2026-10-26T23:59:59Z'
        }

        It 'emits the measured line with the run id, the schedule and the estimate and the tag coverage of the first cost event of the run, and a variance when a category is given' {
            [void](Invoke-Pass -Extra @{ BandwidthMeterCategory = $script:Category })
            $line = $global:DrillCostTest.Lines[0]
            $line.state | Should -BeExactly 'measured'
            $line.runId | Should -BeExactly $script:Run1
            $line.scheduleId | Should -BeExactly 'weekly'
            $line.amount | Should -Be 3.9845
            $line.bandwidthAmount | Should -Be 1.2345
            $line.currency | Should -BeExactly 'USD'
            $line.estimate.usd | Should -Be 1
            $line.estimate.line | Should -BeExactly 'Estimated egress for this drill: 1.00 USD (synthetic example line)'
            $line.tagCoverage.tagged | Should -Be 9
            $line.tagCoverage.untagged | Should -Be 3
            $line.variance.usd | Should -Be 0.2345
            $line.lagHours | Should -Be 72
            (Get-LineProblem -Line $line).Valid | Should -BeTrue
        }

        It 'copies the estimate of the FIRST cost event and not of a later one' {
            $later = Get-PendingLine -Run $script:Run1 -End $script:End -Estimate ([pscustomobject]@{ usd = 99; line = 'later' })
            Use-Rows -Row @($script:BaseRows + (Get-CostRowOf -Line $later -Time $script:Now.AddDays(-2)))
            [void](Invoke-Pass)
            $global:DrillCostTest.Lines[0].estimate.usd | Should -Be 1
        }

        It 'reads the cost of a run that has no cost event at all, once its boundary has passed (the first line was never written): no estimate, no coverage' {
            Use-Rows -Row @($script:BaseRows[0])
            $summary = Invoke-Pass
            $summary.Emitted | Should -Be 1
            $line = $global:DrillCostTest.Lines[0]
            $line.state | Should -BeExactly 'measured'
            $line.PSObject.Properties.Name | Should -Not -Contain 'estimate'
            $line.tagCoverage | Should -BeNullOrEmpty
        }

        It 'emits an unavailable line with the reason when the read fails, and tells the next pass to wait 24 hours' {
            Set-CostReply -Reply @((New-RestFailure -Status 403))
            $summary = Invoke-Pass
            $summary.Emitted | Should -Be 1
            $line = $global:DrillCostTest.Lines[0]
            $line.state | Should -BeExactly 'unavailable'
            $line.reason | Should -BeExactly 'role'
            $line.nextCheckUtc | Should -BeExactly '2026-10-30T12:00:00Z'
            $line.amount | Should -BeNullOrEmpty
        }

        It 'retries a 429 three times with the delay that it is given, and then emits cost-throttled' {
            Set-CostReply -Reply @((New-RestFailure -Status 429), (New-RestFailure -Status 429), (New-RestFailure -Status 429), (New-RestFailure -Status 429))
            [void](Invoke-Pass -Extra @{ RetryDelaySeconds = 4 })
            @($global:DrillCostTest.Waits) | Should -Be @(4, 4, 4)
            $global:DrillCostTest.Lines[0].reason | Should -BeExactly 'cost-throttled'
        }

        It 'writes no tag and sends nothing but the cost query: every call is a read of the logs or a POST of the cost query' {
            [void](Invoke-Pass)
            foreach ($call in $global:DrillCostTest.Calls) {
                if ($call.Kind -ceq 'rest') {
                    $call.Method | Should -BeExactly 'POST'
                    $call.Uri | Should -Match 'providers/Microsoft\.CostManagement/query\?api-version='
                }
                else { $call.Kind | Should -BeExactly 'log' }
            }
        }

        It 'gives each line to Write-DrillCostEvent when no -Emit is given' {
            Mock Write-DrillCostEvent -ModuleName DrillCost { $global:DrillCostTest.Lines.Add($Line) }
            $global:DrillCostTest.Lines.Clear()
            $summary = Invoke-DrillCostReconcilePass -Context $script:LogContext -NowUtc $script:Now -PaceSeconds 0 -RetryDelaySeconds 0
            $summary.Emitted | Should -Be 1
            Should -Invoke Write-DrillCostEvent -ModuleName DrillCost -Times 1 -Exactly
            $global:DrillCostTest.Lines[0].state | Should -BeExactly 'measured'
        }
    }

    Context 'a run that is skipped' {
        It 'skips a run that is measured, and does not read its cost again' {
            $measured = Read-CostFixture -Relative 'lines/synthetic-line-measured.json'
            $measured.runId = $script:Run1
            Use-Rows -Row @($script:BaseRows + (Get-CostRowOf -Line $measured -Time $script:Now.AddDays(-1)))
            $summary = Invoke-Pass
            $summary.Measured | Should -Be 1
            $summary.Queried | Should -Be 0
            $summary.Emitted | Should -Be 0
            @($global:DrillCostTest.Calls | Where-Object { $_.Kind -ceq 'rest' }).Count | Should -Be 0
        }

        It 'does not read the cost before the end of the drill plus the lag: the minute before is not due and the boundary is' {
            $summary = Invoke-Pass -Extra @{ NowUtc = [datetime]::new(2026, 10, 28, 9, 59, 0, [System.DateTimeKind]::Utc) }
            $summary.NotDue | Should -Be 1
            $summary.Queried | Should -Be 0
            $atBoundary = Invoke-Pass -Extra @{ NowUtc = [datetime]::new(2026, 10, 28, 10, 0, 0, [System.DateTimeKind]::Utc) }
            $atBoundary.Queried | Should -Be 1
        }

        It 'counts the lag from the job parameter: 24 hours is due a day after the end of the drill' {
            (Invoke-Pass -Extra @{ NowUtc = [datetime]::new(2026, 10, 26, 9, 59, 0, [System.DateTimeKind]::Utc); LagHours = 24 }).NotDue | Should -Be 1
            (Invoke-Pass -Extra @{ NowUtc = [datetime]::new(2026, 10, 26, 10, 0, 0, [System.DateTimeKind]::Utc); LagHours = 24 }).Queried | Should -Be 1
        }

        It 'reads a run again at most once in 24 hours: an unavailable line from 23 hours 59 minutes 59 seconds ago is not due, and one from 24 hours ago is' {
            $previous = Get-PendingLine -Run $script:Run1 -End $script:End
            $previous.state = 'unavailable'
            $previous.reason = 'cost-throttled'
            $previous.nextCheckUtc = '2026-10-29T11:00:00Z'
            Use-Rows -Row @($script:BaseRows[0], (Get-CostRowOf -Line $previous -Time $script:Now.AddHours(-24).AddSeconds(1)))
            $recent = Invoke-Pass
            $recent.NotDue | Should -Be 1
            $recent.Queried | Should -Be 0
            Use-Rows -Row @($script:BaseRows[0], (Get-CostRowOf -Line $previous -Time $script:Now.AddHours(-24)))
            (Invoke-Pass).Queried | Should -Be 1
        }

        It 'does not read a run before the time of the next check that its latest line names, even when the line is older than 24 hours' {
            $previous = Get-PendingLine -Run $script:Run1 -End $script:End
            $previous.state = 'unavailable'
            $previous.reason = 'engine-error'
            $previous.nextCheckUtc = '2026-10-29T12:00:01Z'
            Use-Rows -Row @($script:BaseRows[0], (Get-CostRowOf -Line $previous -Time $script:Now.AddDays(-2)))
            (Invoke-Pass).NotDue | Should -Be 1
            $previous.nextCheckUtc = '2026-10-29T12:00:00Z'
            Use-Rows -Row @($script:BaseRows[0], (Get-CostRowOf -Line $previous -Time $script:Now.AddDays(-2)))
            (Invoke-Pass).Queried | Should -Be 1
        }

        It 'skips a cost event whose run has no drill.completed event in the window, and reads the latest completed event of a run that has two' {
            $orphan = Get-PendingLine -Run (Get-RunIdOf -Index 3) -End $script:End
            Use-Rows -Row @((Get-CostRowOf -Line $orphan -Time $script:End.AddSeconds(5)))
            $summary = Invoke-Pass
            $summary.NoCompleted | Should -Be 1
            $summary.Queried | Should -Be 0
            Use-Rows -Row @($script:BaseRows[0], (Get-CompletedRow -Run $script:Run1 -End $script:End.AddDays(2)))
            $second = Invoke-Pass
            $second.NotDue | Should -Be 1
        }
    }

    Context 'the cap and the pace' {
        BeforeAll {
            # Twenty-five runs that are due, completed on consecutive days: the oldest is run 0.
            $script:ManyRows = @(foreach ($index in 0..24) { Get-CompletedRow -Run (Get-RunIdOf -Index $index) -End ([datetime]::new(2026, 10, 1, 10, 0, 0, [System.DateTimeKind]::Utc).AddDays($index)) })
        }

        It 'reads at most 20 runs in a tick, the oldest first, and leaves the rest for the next tick' {
            Use-Rows -Row $script:ManyRows
            Set-CostReply -Reply @(1..25 | ForEach-Object { Read-CostFixture -Relative 'answers/synthetic-query-measured.json' })
            $summary = Invoke-Pass -Extra @{ NowUtc = [datetime]::new(2026, 11, 30, 0, 0, 0, [System.DateTimeKind]::Utc) }
            $summary.Due | Should -Be 25
            $summary.Queried | Should -Be 20
            $summary.Emitted | Should -Be 20
            $summary.Deferred | Should -Be 5
            @($global:DrillCostTest.Calls | Where-Object { $_.Kind -ceq 'rest' }).Count | Should -Be 20
            $global:DrillCostTest.Lines[0].runId | Should -BeExactly (Get-RunIdOf -Index 0)
            $global:DrillCostTest.Lines[19].runId | Should -BeExactly (Get-RunIdOf -Index 19)
        }

        It 'reads fewer when it is told to: the cap is a parameter that cannot pass 20' {
            Use-Rows -Row $script:ManyRows
            Set-CostReply -Reply @(1..25 | ForEach-Object { Read-CostFixture -Relative 'answers/synthetic-query-measured.json' })
            (Invoke-Pass -Extra @{ NowUtc = [datetime]::new(2026, 11, 30, 0, 0, 0, [System.DateTimeKind]::Utc); MaxRun = 3 }).Emitted | Should -Be 3
            (Get-Refusal { Invoke-Pass -Extra @{ MaxRun = 21 } }) | Should -Not -BeNullOrEmpty
            (Get-Refusal { Invoke-Pass -Extra @{ MaxRun = 0 } }) | Should -Not -BeNullOrEmpty
        }

        It 'pauses between two cost queries and never before the first: three runs give two pauses of the pace, one run gives none' {
            Use-Rows -Row @($script:ManyRows[0], $script:ManyRows[1], $script:ManyRows[2])
            Set-CostReply -Reply @(1..3 | ForEach-Object { Read-CostFixture -Relative 'answers/synthetic-query-measured.json' })
            [void](Invoke-Pass -Extra @{ NowUtc = [datetime]::new(2026, 11, 30, 0, 0, 0, [System.DateTimeKind]::Utc); PaceSeconds = 15 })
            @($global:DrillCostTest.Waits) | Should -Be @(15, 15)
            Use-Rows -Row @($script:ManyRows[0])
            Set-CostReply -Reply @(Read-CostFixture -Relative 'answers/synthetic-query-measured.json')
            [void](Invoke-Pass -Extra @{ NowUtc = [datetime]::new(2026, 11, 30, 0, 0, 0, [System.DateTimeKind]::Utc); PaceSeconds = 15 })
            $global:DrillCostTest.Waits.Count | Should -Be 0
        }

        It 'does not pause when the pace is 0, and uses 15 seconds when none is given' {
            Use-Rows -Row @($script:ManyRows[0], $script:ManyRows[1])
            Set-CostReply -Reply @(1..2 | ForEach-Object { Read-CostFixture -Relative 'answers/synthetic-query-measured.json' })
            [void](Invoke-Pass -Extra @{ NowUtc = [datetime]::new(2026, 11, 30, 0, 0, 0, [System.DateTimeKind]::Utc); PaceSeconds = 0 })
            $global:DrillCostTest.Waits.Count | Should -Be 0
            Set-CostReply -Reply @(1..2 | ForEach-Object { Read-CostFixture -Relative 'answers/synthetic-query-measured.json' })
            $arguments = @{ Context = $script:LogContext; NowUtc = [datetime]::new(2026, 11, 30, 0, 0, 0, [System.DateTimeKind]::Utc); RetryDelaySeconds = 0; Emit = { param($line) $global:DrillCostTest.Lines.Add($line) } }
            [void](Invoke-DrillCostReconcilePass @arguments)
            @($global:DrillCostTest.Waits) | Should -Be @(15)
        }

        It 'has one query in flight: a run is read only after the line of the one before it was emitted' {
            Use-Rows -Row @($script:ManyRows[0], $script:ManyRows[1])
            Set-CostReply -Reply @(1..2 | ForEach-Object { Read-CostFixture -Relative 'answers/synthetic-query-measured.json' })
            $order = [System.Collections.Generic.List[string]]::new()
            $arguments = @{ Context = $script:LogContext; NowUtc = [datetime]::new(2026, 11, 30, 0, 0, 0, [System.DateTimeKind]::Utc); PaceSeconds = 0; RetryDelaySeconds = 0; Emit = { param($line) $order.Add('emit:' + $line.runId) }.GetNewClosure() }
            [void](Invoke-DrillCostReconcilePass @arguments)
            @($order).Count | Should -Be 2
            $global:DrillCostTest.Calls.Count | Should -Be 3
            @($global:DrillCostTest.Calls | ForEach-Object { $_.Kind }) | Should -Be @('log', 'rest', 'rest')
        }
    }

    Context 'the read of the logs' {
        It 'reads a table that is not there as no event: nothing to reconcile, no cost query' {
            Use-Rows -Failure ([System.Management.Automation.ErrorRecord]::new([System.InvalidOperationException]::new('The table is not in the workspace.'), 'TableNotFound', [System.Management.Automation.ErrorCategory]::ObjectNotFound, 'ContainerAppConsoleLogs_CL'))
            $summary = Invoke-Pass
            $summary.TableMissing | Should -BeTrue
            $summary.Runs | Should -Be 0
            @($global:DrillCostTest.Calls | Where-Object { $_.Kind -ceq 'rest' }).Count | Should -Be 0
        }

        It 'throws any other failure of the read, so that the job fails and says so' {
            Use-Rows -Failure ([System.Management.Automation.ErrorRecord]::new([ScanAzRestFailed]::new(1, 500, '500', [string[]]@(), 'az rest POST failed.'), 'ScanAzRestFailed', [System.Management.Automation.ErrorCategory]::InvalidOperation, $null))
            (Get-Refusal { Invoke-Pass }).FullyQualifiedErrorId | Should -BeExactly 'ScanAzRestFailed'
        }

        It 'reports a partial answer and the rows that it could not read, and goes on with the others' {
            Use-Rows -Row @($script:BaseRows + [pscustomobject]@{ EventUtc = $script:Now; Log_s = 'plain console text' }) -Partial $true
            $summary = Invoke-Pass
            $summary.Partial | Should -BeTrue
            $summary.Invalid | Should -Be 1
            $summary.Emitted | Should -Be 1
        }

        It 'counts a run whose emission fails as failed and goes on with the next one' {
            Use-Rows -Row @($script:ManyRows[0], $script:ManyRows[1], $script:ManyRows[2])
            Set-CostReply -Reply @(1..3 | ForEach-Object { Read-CostFixture -Relative 'answers/synthetic-query-measured.json' })
            $calls = [System.Collections.Generic.List[string]]::new()
            $emit = { param($line) $calls.Add($line.runId); if ($calls.Count -eq 2) { throw 'the sink failed' } }.GetNewClosure()
            $summary = Invoke-DrillCostReconcilePass -Context $script:LogContext -NowUtc ([datetime]::new(2026, 11, 30, 0, 0, 0, [System.DateTimeKind]::Utc)) -PaceSeconds 0 -RetryDelaySeconds 0 -Emit $emit
            $summary.Failed | Should -Be 1
            $summary.Emitted | Should -Be 2
            $calls.Count | Should -Be 3
        }

        It 'has the members of the summary' {
            @((Invoke-Pass).PSObject.Properties.Name) | Should -Be @('Runs', 'Measured', 'NotDue', 'NoCompleted', 'Due', 'Queried', 'Emitted', 'Deferred', 'Failed', 'Invalid', 'Partial', 'TableMissing', 'Line')
        }
    }
}

Describe 'ConvertTo-DrillCostResult: the stage-module result of a cost line' {
    BeforeAll {
        $script:Start = [datetime]::new(2026, 10, 25, 10, 0, 1, [System.DateTimeKind]::Utc)
        $script:End = [datetime]::new(2026, 10, 25, 10, 0, 3, [System.DateTimeKind]::Utc)

        function Get-CaseLine {
            param([Parameter(Mandatory)][string]$Name)
            Read-CostFixture -Relative (Join-Path 'lines' ('synthetic-line-' + $Name + '.json'))
        }
    }

    It 'gives cost.measuredUsd equal to the amount for a measured line in USD, complete, with a scope of one run, and the estimate beside it' {
        $line = Get-CaseLine -Name 'measured'
        $result = ConvertTo-DrillCostResult -Line $line -StartedAt $script:Start -CompletedAt $script:End
        $result.cost.measuredUsd | Should -Be 3.9845
        $result.cost.estimatedUsd | Should -Be 1
        $result.coverage.state | Should -BeExactly 'complete'
        $result.coverage.fraction | Should -Be 1
        $result.coverage.scope.unit | Should -BeExactly 'run'
        $result.coverage.scope.total | Should -Be 1
        $result.coverage.scope.inspected | Should -Be 1
        $result.coverage.PSObject.Properties.Name | Should -Not -Contain 'reason'
        $result.findings.Count | Should -Be 0
    }

    It 'gives no measuredUsd for a measured line in another currency, never relabelled: partial with currency-not-usd, and the amount stays in the line' {
        $line = Get-CaseLine -Name 'measured-non-usd'
        $result = ConvertTo-DrillCostResult -Line $line -StartedAt $script:Start -CompletedAt $script:End
        $result.PSObject.Properties.Name | Should -Not -Contain 'cost'
        $result.coverage.state | Should -BeExactly 'partial'
        $result.coverage.reason | Should -BeExactly 'currency-not-usd'
        $line.amount | Should -Be 4.5
        $line.currency | Should -BeExactly 'EUR'
        $withEstimate = ConvertTo-DrillCostResult -Line ([pscustomobject]@{ runId = $line.runId; state = 'measured'; amount = 4.5; currency = 'EUR'; estimate = [pscustomobject]@{ usd = 2; line = $null } }) -StartedAt $script:Start -CompletedAt $script:End
        $withEstimate.cost.estimatedUsd | Should -Be 2
        $withEstimate.cost.PSObject.Properties.Name | Should -Not -Contain 'measuredUsd'
    }

    It 'gives partial with cost-pending for a pending line, with no run inspected and no measuredUsd, and the estimate when there is one' {
        $result = ConvertTo-DrillCostResult -Line (Get-CaseLine -Name 'pending') -StartedAt $script:Start -CompletedAt $script:End
        $result.coverage.state | Should -BeExactly 'partial'
        $result.coverage.reason | Should -BeExactly 'cost-pending'
        $result.coverage.scope.inspected | Should -Be 0
        $result.coverage.fraction | Should -Be 0
        $result.cost.PSObject.Properties.Name | Should -Not -Contain 'measuredUsd'
        $result.cost.estimatedUsd | Should -Be 3.2
    }

    It 'gives unavailable with its reason for an unavailable line, and no measuredUsd: <Reason>' -ForEach @(
        @{ Reason = 'no-usage-found'; Warnings = 1 }
        @{ Reason = 'cost-throttled'; Warnings = 1 }
        @{ Reason = 'role'; Warnings = 0 }
        @{ Reason = 'engine-error'; Warnings = 0 }
    ) {
        $line = Get-CaseLine -Name 'unavailable'
        $line.reason = $Reason
        $result = ConvertTo-DrillCostResult -Line $line -StartedAt $script:Start -CompletedAt $script:End
        $result.coverage.state | Should -BeExactly 'unavailable'
        $result.coverage.reason | Should -BeExactly $Reason
        $result.PSObject.Properties.Name | Should -Not -Contain 'cost'
        $check = Test-StageModuleResult -Result $result
        $check.Valid | Should -BeTrue
        @($check.Warnings).Count | Should -Be $Warnings
        if ($Warnings -gt 0) { @($check.Warnings)[0] | Should -Match ([regex]::Escape($Reason)) }
    }

    It 'has no registry warning for a partial result, whatever its reason: only an unavailable reason is read against the registry' {
        foreach ($name in @('pending', 'measured', 'measured-non-usd')) {
            $check = Test-StageModuleResult -Result (ConvertTo-DrillCostResult -Line (Get-CaseLine -Name $name) -StartedAt $script:Start -CompletedAt $script:End)
            $check.Valid | Should -BeTrue -Because $name
            @($check.Warnings).Count | Should -Be 0 -Because $name
        }
    }

    It 'reports a tag gap as one finding with the counts and nothing else, and as partial with tag-missing when the line is a measured USD one' {
        $line = Get-CaseLine -Name 'measured'
        $line.tagCoverage = [pscustomobject]@{ tagged = 9; untagged = 3 }
        $result = ConvertTo-DrillCostResult -Line $line -StartedAt $script:Start -CompletedAt $script:End
        $result.findings.Count | Should -Be 1
        $result.findings[0].id | Should -BeExactly 'drill-cost-tag-gap'
        $result.findings[0].category | Should -BeExactly 'configuration'
        $result.findings[0].severity | Should -BeExactly 'medium'
        $result.findings[0].title | Should -BeExactly 'Run-id tag missing on 3 of 12 resources in the drill group'
        $result.findings[0].PSObject.Properties.Name | Should -Not -Contain 'resourceRef'
        $result.coverage.state | Should -BeExactly 'partial'
        $result.coverage.reason | Should -BeExactly 'tag-missing'
        $result.coverage.scope.unit | Should -BeExactly 'resource'
        $result.coverage.scope.total | Should -Be 12
        $result.coverage.scope.inspected | Should -Be 9
        $result.cost.measuredUsd | Should -Be 3.9845
        (Test-StageModuleResult -Result $result).Valid | Should -BeTrue
    }

    It 'keeps the reason of the state when there is a tag gap: a pending line stays cost-pending, an unavailable one keeps its reason, a non-USD one stays currency-not-usd, each with the finding' {
        foreach ($case in @(@{ Name = 'pending'; Reason = 'cost-pending' }, @{ Name = 'unavailable'; Reason = 'cost-throttled' }, @{ Name = 'measured-non-usd'; Reason = 'currency-not-usd' })) {
            $line = Get-CaseLine -Name $case.Name
            $line.tagCoverage = [pscustomobject]@{ tagged = 0; untagged = 12 }
            $result = ConvertTo-DrillCostResult -Line $line -StartedAt $script:Start -CompletedAt $script:End
            $result.coverage.reason | Should -BeExactly $case.Reason -Because $case.Name
            $result.findings.Count | Should -Be 1 -Because $case.Name
        }
    }

    It 'has no finding when every resource is tagged, whatever the state of the line: <Name>' -ForEach @(
        @{ Name = 'pending' }
        @{ Name = 'measured' }
        @{ Name = 'measured-non-usd' }
        @{ Name = 'unavailable' }
    ) {
        $line = Get-CaseLine -Name $Name
        $line.tagCoverage = [pscustomobject]@{ tagged = 12; untagged = 0 }
        (ConvertTo-DrillCostResult -Line $line -StartedAt $script:Start -CompletedAt $script:End).findings.Count | Should -Be 0
    }

    It 'reports a tag coverage that is not known as one low finding, tag-coverage-unknown, and nothing else, whatever the state of the line: <Name>' -ForEach @(
        @{ Name = 'pending' }
        @{ Name = 'measured' }
        @{ Name = 'measured-non-usd' }
        @{ Name = 'unavailable' }
    ) {
        $line = Get-CaseLine -Name $Name
        $line.tagCoverage = $null
        $result = ConvertTo-DrillCostResult -Line $line -StartedAt $script:Start -CompletedAt $script:End
        $result.findings.Count | Should -Be 1
        $result.findings[0].id | Should -BeExactly 'tag-coverage-unknown'
        $result.findings[0].severity | Should -BeExactly 'low'
        $result.findings[0].category | Should -BeExactly 'configuration'
        $result.findings[0].title | Should -BeExactly 'Run-id tag coverage of the drill group could not be read'
        @($result.findings[0].PSObject.Properties.Name) | Should -Be @('id', 'severity', 'category', 'title')
        (Test-StageModuleResult -Result $result).Valid | Should -BeTrue
    }

    It 'names no resource and no run in the finding of an unknown coverage: the title holds neither the run id nor the name of a group, and there is no resourceRef' {
        $line = Get-CaseLine -Name 'measured'
        $line.tagCoverage = $null
        $finding = (ConvertTo-DrillCostResult -Line $line -StartedAt $script:Start -CompletedAt $script:End).findings[0]
        $finding.title | Should -Not -Match ([regex]::Escape([string]$line.runId))
        $finding.title | Should -Not -Match '(?i)\brg-|/subscriptions/|[0-9a-f]{8}-[0-9a-f]{4}'
        $finding.PSObject.Properties.Name | Should -Not -Contain 'resourceRef'
        $finding.PSObject.Properties.Name | Should -Not -Contain 'evidenceRef'
    }

    It 'leaves the state, the reason, the scope and the cost of the result as they are when the coverage is not known: only the finding differs, and the reason is never tag-coverage-unknown or tag-missing: <Name>' -ForEach @(
        @{ Name = 'pending' }
        @{ Name = 'measured' }
        @{ Name = 'measured-non-usd' }
        @{ Name = 'unavailable' }
    ) {
        $clean = Get-CaseLine -Name $Name
        $clean.tagCoverage = [pscustomobject]@{ tagged = 12; untagged = 0 }
        $unknown = Get-CaseLine -Name $Name
        $unknown.tagCoverage = $null
        $withCoverage = ConvertTo-DrillCostResult -Line $clean -StartedAt $script:Start -CompletedAt $script:End
        $withoutCoverage = ConvertTo-DrillCostResult -Line $unknown -StartedAt $script:Start -CompletedAt $script:End
        $withoutCoverage.coverage.state | Should -BeExactly $withCoverage.coverage.state
        $rest = { param($result) ConvertTo-Json -InputObject ($result | Select-Object -Property * -ExcludeProperty findings) -Depth 12 -Compress }
        (& $rest $withoutCoverage) | Should -BeExactly (& $rest $withCoverage)
        if ($null -ne $withoutCoverage.coverage.PSObject.Properties['reason']) {
            $withoutCoverage.coverage.reason | Should -Not -BeIn @('tag-coverage-unknown', 'tag-missing')
        }
        @($withCoverage.findings).Count | Should -Be 0
        @($withoutCoverage.findings).Count | Should -Be 1
    }

    It 'reads a coverage that is not usable as not known, the same finding for each: no members, a count that is not a whole number, a negative count and a boolean' {
        $unusable = @(
            [pscustomobject]@{},
            [pscustomobject]@{ tagged = 12 },
            [pscustomobject]@{ untagged = 0 },
            [pscustomobject]@{ tagged = -1; untagged = 0 },
            [pscustomobject]@{ tagged = 12; untagged = -3 },
            [pscustomobject]@{ tagged = 12.5; untagged = 0 },
            [pscustomobject]@{ tagged = '12'; untagged = '0' },
            [pscustomobject]@{ tagged = $true; untagged = $false })
        foreach ($coverage in $unusable) {
            $line = Get-CaseLine -Name 'measured'
            $line.tagCoverage = $coverage
            $result = ConvertTo-DrillCostResult -Line $line -StartedAt $script:Start -CompletedAt $script:End
            $because = (ConvertTo-Json -InputObject $coverage -Compress)
            $result.coverage.state | Should -BeExactly 'complete' -Because $because
            @($result.findings).Count | Should -Be 1 -Because $because
            $result.findings[0].id | Should -BeExactly 'tag-coverage-unknown' -Because $because
        }
    }

    It 'never reports the unknown coverage together with a gap, and a gap never as unknown: the known gap gives the finding of the gap alone' {
        $line = Get-CaseLine -Name 'measured'
        $line.tagCoverage = [pscustomobject]@{ tagged = 0; untagged = 12 }
        $result = ConvertTo-DrillCostResult -Line $line -StartedAt $script:Start -CompletedAt $script:End
        @($result.findings).Count | Should -Be 1
        $result.findings[0].id | Should -BeExactly 'drill-cost-tag-gap'
        $result.findings[0].id | Should -Not -BeExactly 'tag-coverage-unknown'
    }

    It 'has the tag coverage not known in the result of a line without the member tagCoverage, as it has it for a line that holds null' {
        $line = Get-CaseLine -Name 'measured'
        $line.PSObject.Properties.Remove('tagCoverage')
        $result = ConvertTo-DrillCostResult -Line $line -StartedAt $script:Start -CompletedAt $script:End
        $result.coverage.state | Should -BeExactly 'complete'
        @($result.findings).Count | Should -Be 1
        $result.findings[0].id | Should -BeExactly 'tag-coverage-unknown'
    }

    It 'never sets meteredUnits or unit, and never a score: <_>' -ForEach $script:ValidLine {
        $result = ConvertTo-DrillCostResult -Line (Read-CostFixture -Relative (Join-Path 'lines' $_)) -StartedAt $script:Start -CompletedAt $script:End
        if ($null -ne $result.PSObject.Properties['cost']) {
            $result.cost.PSObject.Properties.Name | Should -Not -Contain 'meteredUnits'
            $result.cost.PSObject.Properties.Name | Should -Not -Contain 'unit'
        }
        $result.PSObject.Properties.Name | Should -Not -Contain 'scores'
        $result.stage | Should -BeExactly 'score'
        $result.module.id | Should -BeExactly 'drill-cost'
        $result.module.class | Should -BeExactly 'cost-reporter'
        $result.module.maturity | Should -BeExactly 'ga'
        (Test-StageModuleResult -Result $result).Valid | Should -BeTrue
    }

    It 'holds no estimate that is not usable, and writes a measuredUsd only for a USD line: the currency must be exactly USD' {
        foreach ($currency in @('usd', 'Usd', 'EURO', 'US')) {
            $line = [pscustomobject]@{ runId = $script:RunId; state = 'measured'; amount = 1; currency = $currency }
            (ConvertTo-DrillCostResult -Line $line -StartedAt $script:Start -CompletedAt $script:End).PSObject.Properties.Name | Should -Not -Contain 'cost' -Because $currency
        }
        $line = [pscustomobject]@{ runId = $script:RunId; state = 'pending'; estimate = [pscustomobject]@{ usd = -1; line = 'x' } }
        (ConvertTo-DrillCostResult -Line $line -StartedAt $script:Start -CompletedAt $script:End).PSObject.Properties.Name | Should -Not -Contain 'cost'
    }

    It 'refuses a line that has no state of the three, an unavailable line without a listed reason and a measured line without an amount or a currency' {
        foreach ($line in @(
                [pscustomobject]@{ state = 'done' },
                [pscustomobject]@{ state = 'unavailable'; reason = 'cost-pending' },
                [pscustomobject]@{ state = 'unavailable' },
                [pscustomobject]@{ state = 'measured'; currency = 'USD' },
                [pscustomobject]@{ state = 'measured'; amount = 1 },
                [pscustomobject]@{ state = 'measured'; amount = -1; currency = 'USD' },
                [pscustomobject]@{ state = 'measured'; amount = '1'; currency = 'USD' })) {
            (Get-Refusal { ConvertTo-DrillCostResult -Line $line -StartedAt $script:Start -CompletedAt $script:End }).Exception | Should -BeOfType ([System.ArgumentException])
        }
    }

    It 'matches the committed result of each case, member for member: <_>' -ForEach @('pending', 'measured', 'measured-usd-tag-gap', 'measured-coverage-unknown', 'measured-non-usd', 'unavailable-no-usage-found', 'unavailable-cost-throttled', 'unavailable-role', 'unavailable-engine-error') {
        $case = $_
        $line = switch ($case) {
            'pending' { Get-CaseLine -Name 'pending' }
            'measured' { Get-CaseLine -Name 'measured' }
            'measured-usd-tag-gap' { $copy = Get-CaseLine -Name 'measured'; $copy.tagCoverage = [pscustomobject]@{ tagged = 9; untagged = 3 }; $copy }
            'measured-coverage-unknown' { $copy = Get-CaseLine -Name 'measured'; $copy.tagCoverage = $null; $copy }
            'measured-non-usd' { Get-CaseLine -Name 'measured-non-usd' }
            'unavailable-no-usage-found' { $copy = Get-CaseLine -Name 'unavailable'; $copy.reason = 'no-usage-found'; $copy }
            'unavailable-cost-throttled' { Get-CaseLine -Name 'unavailable' }
            'unavailable-role' { $copy = Get-CaseLine -Name 'unavailable'; $copy.reason = 'role'; $copy }
            'unavailable-engine-error' { $copy = Get-CaseLine -Name 'unavailable'; $copy.reason = 'engine-error'; $copy }
        }
        $result = ConvertTo-DrillCostResult -Line $line -StartedAt $script:Start -CompletedAt $script:End
        $path = Join-Path 'results' ($case + '.json')
        # Both sides go through the same text and the same reader, so that a date or a number is written the same way on each.
        $actual = ConvertFrom-Json -InputObject (ConvertTo-Json -InputObject $result -Depth 12)
        $expected = ConvertFrom-Json -InputObject (Read-CostFixtureText -Relative $path)
        (ConvertTo-Json -InputObject $actual -Depth 12 -Compress) | Should -BeExactly (ConvertTo-Json -InputObject $expected -Depth 12 -Compress)
        (Test-StageModuleResult -Json (Read-CostFixtureText -Relative $path)).Valid | Should -BeTrue
    }
}

Describe 'Invoke-DrillCostReconcile.ps1: the daily job, run in a child process with a fake az' {
    BeforeDiscovery {
        # A setting that the job refuses before it calls anything: the parameters that are given (the three environment variables are always cleared first).
        $script:SettingCase = @(
            @{ Name = 'no subscription'; Parameter = @{ WorkspaceResourceId = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-example/providers/Microsoft.OperationalInsights/workspaces/law-example' } }
            @{ Name = 'no workspace'; Parameter = @{ SubscriptionId = '00000000-0000-0000-0000-000000000000' } }
            @{ Name = 'a subscription that is not a GUID'; Parameter = @{ SubscriptionId = 'not-a-guid'; WorkspaceResourceId = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-example/providers/Microsoft.OperationalInsights/workspaces/law-example' } }
            @{ Name = 'a workspace that is not the resource id of a workspace'; Parameter = @{ SubscriptionId = '00000000-0000-0000-0000-000000000000'; WorkspaceResourceId = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-example' } }
        )
        $script:RangeCase = @(
            @{ Name = 'more than 20 runs'; Parameter = @{ MaxRuns = 21 } }
            @{ Name = 'a lag of zero hours'; Parameter = @{ LagHours = 0 } }
            @{ Name = 'a pace below zero'; Parameter = @{ PaceSeconds = -1 } }
        )
    }

    BeforeAll {
        $script:JobScript = Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'Invoke-DrillCostReconcile.ps1'
        $script:WorkspaceId = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-example/providers/Microsoft.OperationalInsights/workspaces/law-example'
        $script:PwshPath = (Get-Process -Id $PID).Path
        $script:Marker = Get-LifecycleEventMarker
        $now = [datetime]::UtcNow
        $script:JobEnd = [datetime]::new($now.Year, $now.Month, $now.Day, $now.Hour, $now.Minute, $now.Second, [System.DateTimeKind]::Utc).AddDays(-5)
        $script:JobRun = Get-DrillRunId -ScheduleId 'weekly' -WindowStartUtc $script:JobEnd.AddHours(-8)

        # The child gets this text through -EncodedCommand. Its az is a function that knows three URLs and records every call; the job runs in it as a script.
        $script:Driver = @'
$ErrorActionPreference = 'Stop'
$global:AzCalls = [System.Collections.Generic.List[object]]::new()
function global:az {
    $words = @($args | ForEach-Object { [string]$_ })
    $url = ''; $method = ''; $body = ''
    for ($index = 0; $index -lt $words.Count - 1; $index++) {
        if ($words[$index] -ceq '--url') { $url = $words[$index + 1] }
        elseif ($words[$index] -ceq '--method') { $method = $words[$index + 1] }
        elseif ($words[$index] -ceq '--body') { $body = [System.IO.File]::ReadAllText($words[$index + 1].Substring(1)) }
    }
    $global:AzCalls.Add([pscustomobject]@{ Verb = $words[0]; Method = $method; Url = $url; Body = $body })
    $global:LASTEXITCODE = 0
    if ($words[0] -cne 'rest') { $global:LASTEXITCODE = 1; return 'ERROR: this fake answers az rest only.' }
    if ($url -like '*/providers/Microsoft.OperationalInsights/workspaces/*') { return '{"properties":{"customerId":"00000000-0000-0000-0000-000000000000"}}' }
    if ($url -like 'https://api.loganalytics.io/*') {
        if ($env:FORGE_TEST_LOG_FAIL -ceq '1') { $global:LASTEXITCODE = 1; return 'ERROR: the log query failed.' }
        return [System.IO.File]::ReadAllText($env:FORGE_TEST_LOG_FILE)
    }
    if ($url -like '*/providers/Microsoft.CostManagement/query*') { return [System.IO.File]::ReadAllText($env:FORGE_TEST_COST_FILE) }
    $global:LASTEXITCODE = 1
    return 'ERROR: the fake does not know this URL.'
}
$parameters = ConvertFrom-Json -InputObject $env:FORGE_TEST_PARAMS -AsHashtable
try { & $env:FORGE_TEST_SCRIPT @parameters; $code = $LASTEXITCODE }
catch { [Console]::Error.WriteLine('REFUSED: ' + $_.Exception.Message); $code = 1 }
'CALLS:' + (ConvertTo-Json -InputObject @($global:AzCalls) -Depth 5 -Compress)
exit $code
'@

        function Get-JobRow {
            param([Parameter(Mandatory)][string]$Type, [Parameter(Mandatory)][datetime]$Time, [Parameter(Mandatory)][System.Collections.IDictionary]$Field)
            [pscustomobject]@{ EventUtc = (ConvertTo-TagInstantText -Value $Time); Log_s = (New-LifecycleEvent -Type $Type -Severity 'info' -Field $Field) }
        }

        function Get-DueRow {
            # The completed event and the pending cost event (with an estimate of 1 USD and a tag coverage) of one run that ended five days ago.
            $line = Get-DrillCostLine -Context (New-CostContext) -RunId $script:JobRun -ScheduleId 'weekly' -TwinRg (Get-DrillTwinGroupName -RunId $script:JobRun) -DrillStartUtc $script:JobEnd.AddHours(-8) -DrillEndUtc $script:JobEnd -NowUtc $script:JobEnd `
                -Estimate ([pscustomobject]@{ usd = 1; line = 'Estimated egress for this drill: 1.00 USD (synthetic example line)' }) -TagCoverage ([pscustomobject]@{ tagged = 12; untagged = 0 })
            @(
                (Get-JobRow -Type 'drill.completed' -Time $script:JobEnd -Field @{ runId = $script:JobRun; scheduleId = 'weekly'; overall = 'pass'; score = 90; durationSeconds = 28800 })
                (Get-JobRow -Type 'drill.cost' -Time $script:JobEnd.AddSeconds(5) -Field (ConvertTo-DrillCostEventField -Line $line))
            )
        }

        # The variables that Invoke-JobScript clears for the child and gives back after the call.
        $script:JobEnvironmentName = @('FORGE_SUBSCRIPTION_ID', 'FORGE_WORKSPACE_RESOURCE_ID', 'FORGE_BANDWIDTH_METER_CATEGORY', 'FORGE_TEST_LOG_FILE', 'FORGE_TEST_COST_FILE', 'FORGE_TEST_LOG_FAIL', 'FORGE_TEST_PARAMS', 'FORGE_TEST_SCRIPT', 'AZURE_CONFIG_DIR')

        # A variable that was not set is removed, not set to an empty text: a plain $null reaches SetEnvironmentVariable as an empty string and leaves the variable defined (on Windows as on Linux),
        # and the Azure CLI of Linux stops on an AZURE_CONFIG_DIR that is defined and empty (os.makedirs('')), in every test that runs it after this file in the same process.
        function Restore-JobVariable {
            param([Parameter(Mandatory)][string]$Name, [AllowNull()][object]$Value)
            if ($null -eq $Value) { [System.Environment]::SetEnvironmentVariable($Name, [NullString]::Value) }
            else { [System.Environment]::SetEnvironmentVariable($Name, [string]$Value) }
        }

        function Invoke-JobScript {
            param(
                [hashtable]$Parameter = @{},
                [hashtable]$Environment = @{},
                [AllowEmptyCollection()][object[]]$LogRow = @(),
                [switch]$LogFail
            )
            $logFile = Join-Path $TestDrive 'log-answer.json'
            $costFile = Join-Path $TestDrive 'cost-answer.json'
            $rows = @($LogRow | ForEach-Object { , @($_.EventUtc, $_.Log_s) })
            $table = [ordered]@{ tables = @([ordered]@{ name = 'PrimaryResult'; columns = @(@{ name = 'EventUtc'; type = 'datetime' }, @{ name = 'Log_s'; type = 'string' }); rows = $rows }) }
            [System.IO.File]::WriteAllText($logFile, (ConvertTo-Json -InputObject $table -Depth 8))
            [System.IO.File]::WriteAllText($costFile, (Read-CostFixtureText -Relative 'answers/synthetic-query-measured.json'))
            $names = $script:JobEnvironmentName
            $saved = @{}
            foreach ($name in $names) { $saved[$name] = [System.Environment]::GetEnvironmentVariable($name) }
            try {
                foreach ($name in $names) { [System.Environment]::SetEnvironmentVariable($name, [NullString]::Value) }
                $values = @{ FORGE_TEST_LOG_FILE = $logFile; FORGE_TEST_COST_FILE = $costFile; FORGE_TEST_LOG_FAIL = $(if ($LogFail) { '1' } else { '0' }); FORGE_TEST_PARAMS = (ConvertTo-Json -InputObject $Parameter -Compress); FORGE_TEST_SCRIPT = $script:JobScript; AZURE_CONFIG_DIR = (Join-Path $TestDrive 'no-azure-config') }
                foreach ($name in $Environment.Keys) { $values[$name] = $Environment[$name] }
                foreach ($name in $values.Keys) { [System.Environment]::SetEnvironmentVariable($name, [string]$values[$name]) }
                $encoded = [Convert]::ToBase64String([System.Text.Encoding]::Unicode.GetBytes($script:Driver))
                $output = @(& $script:PwshPath -NoProfile -NonInteractive -EncodedCommand $encoded 2>&1)
                $exit = $LASTEXITCODE
            }
            finally {
                foreach ($name in $names) { Restore-JobVariable -Name $name -Value $saved[$name] }
            }
            $standard = @($output | Where-Object { $_ -isnot [System.Management.Automation.ErrorRecord] } | ForEach-Object { [string]$_ })
            $errors = @($output | Where-Object { $_ -is [System.Management.Automation.ErrorRecord] } | ForEach-Object { [string]$_ })
            $callLine = @($standard | Where-Object { $_.StartsWith('CALLS:', [System.StringComparison]::Ordinal) })
            $calls = @(if ($callLine.Count -eq 1) { ConvertFrom-Json -InputObject $callLine[0].Substring(6) })
            [pscustomobject]@{
                ExitCode = $exit
                Standard = $standard
                Error    = $errors
                Calls    = $calls
                Event    = @($standard | Where-Object { $_.StartsWith($script:Marker, [System.StringComparison]::Ordinal) } | ForEach-Object { ConvertFrom-Json -InputObject $_ })
                Text     = (($standard + $errors) -join "`n")
            }
        }
    }

    It 'reads the logs once and the cost of a due run once, writes one measured drill.cost event on standard output and exits 0' {
        $result = Invoke-JobScript -Parameter @{ SubscriptionId = $script:SubscriptionId; WorkspaceResourceId = $script:WorkspaceId } -LogRow (Get-DueRow)
        $result.ExitCode | Should -Be 0 -Because $result.Text
        $result.Event.Count | Should -Be 1
        $result.Event[0].type | Should -BeExactly 'drill.cost'
        $result.Event[0].runId | Should -BeExactly $script:JobRun
        $result.Event[0].scheduleId | Should -BeExactly 'weekly'
        $result.Event[0].state | Should -BeExactly 'measured'
        $result.Event[0].amount | Should -Be 3.9845
        $result.Event[0].currency | Should -BeExactly 'USD'
        $result.Event[0].estimate.usd | Should -Be 1
        $result.Event[0].tagCoverage.tagged | Should -Be 12
        $result.Event[0].PSObject.Properties.Name | Should -Not -Contain 'variance'
        $result.Text | Should -Match 'drill-cost-reconcile: runs 1, measured 0, not due 0, no completed event 0, due 1, queried 1, emitted 1, deferred 0, failed 0, unreadable rows 0, partial False, table missing False\.'
        $result.Calls.Count | Should -Be 3
        @($result.Calls | Where-Object { $_.Verb -cne 'rest' }).Count | Should -Be 0
        @($result.Calls | Where-Object { $_.Method -cnotin @('get', 'post') }).Count | Should -Be 0
        $cost = @($result.Calls | Where-Object { $_.Url -like '*Microsoft.CostManagement/query*' })
        $cost.Count | Should -Be 1
        $cost[0].Url | Should -BeExactly ('/subscriptions/' + $script:SubscriptionId + '/providers/Microsoft.CostManagement/query?api-version=' + (Get-DrillApiVersion -Name 'costQuery'))
        $cost[0].Method | Should -BeExactly 'post'
        $cost[0].Body | Should -Match ([regex]::Escape((Get-DrillTwinGroupName -RunId $script:JobRun)))
        @($result.Calls | Where-Object { $_.Url -like 'https://api.loganalytics.io/*' }).Count | Should -Be 1
        $result.Event[0].bandwidthAmount | Should -BeNullOrEmpty -Because 'no meter category was given and the category has no default'
        foreach ($line in $result.Standard) {
            ($line.StartsWith($script:Marker, [System.StringComparison]::Ordinal) -or $line.StartsWith('CALLS:', [System.StringComparison]::Ordinal) -or $line.StartsWith('drill-cost-reconcile: ', [System.StringComparison]::Ordinal)) | Should -BeTrue -Because $line
        }
    }

    It 'takes the subscription, the workspace and the meter category of the bandwidth from the environment, and writes the bandwidth and its variance' {
        $result = Invoke-JobScript -Environment @{ FORGE_SUBSCRIPTION_ID = $script:SubscriptionId; FORGE_WORKSPACE_RESOURCE_ID = $script:WorkspaceId; FORGE_BANDWIDTH_METER_CATEGORY = $script:Category } -LogRow (Get-DueRow)
        $result.ExitCode | Should -Be 0 -Because $result.Text
        $result.Event.Count | Should -Be 1
        $result.Event[0].bandwidthAmount | Should -Be 1.2345
        $result.Event[0].variance.usd | Should -Be 0.2345
        $result.Event[0].variance.percent | Should -Be 23.45
    }

    It 'reads but writes no event under -WhatIf, and says what it would have done' {
        $result = Invoke-JobScript -Parameter @{ SubscriptionId = $script:SubscriptionId; WorkspaceResourceId = $script:WorkspaceId; WhatIf = $true } -LogRow (Get-DueRow)
        $result.ExitCode | Should -Be 0 -Because $result.Text
        $result.Event.Count | Should -Be 0
        $result.Text | Should -Match 'What if'
        @($result.Calls | Where-Object { $_.Url -like '*Microsoft.CostManagement/query*' }).Count | Should -Be 1
    }

    It 'skips a run that is already measured: no cost query, no event, and the count says so' {
        $measured = Read-CostFixture -Relative 'lines/synthetic-line-measured.json'
        $measured.runId = $script:JobRun
        $rows = @((Get-DueRow) + (Get-JobRow -Type 'drill.cost' -Time $script:JobEnd.AddDays(-0.5) -Field (ConvertTo-DrillCostEventField -Line $measured)))
        $result = Invoke-JobScript -Parameter @{ SubscriptionId = $script:SubscriptionId; WorkspaceResourceId = $script:WorkspaceId } -LogRow $rows
        $result.ExitCode | Should -Be 0 -Because $result.Text
        $result.Event.Count | Should -Be 0
        @($result.Calls | Where-Object { $_.Url -like '*Microsoft.CostManagement/query*' }).Count | Should -Be 0
        $result.Text | Should -Match 'runs 1, measured 1, '
    }

    It 'refuses a setting that is missing or malformed with exit code 2, before any call: <Name>' -ForEach $script:SettingCase {
        $result = Invoke-JobScript -Parameter $Parameter -LogRow (Get-DueRow)
        $result.ExitCode | Should -Be 2 -Because $result.Text
        $result.Calls.Count | Should -Be 0
        $result.Event.Count | Should -Be 0
        $result.Error.Count | Should -BeGreaterThan 0
    }

    It 'refuses a parameter beyond its range, before any call: <Name>' -ForEach $script:RangeCase {
        $parameters = @{ SubscriptionId = $script:SubscriptionId; WorkspaceResourceId = $script:WorkspaceId }
        foreach ($key in $Parameter.Keys) { $parameters[$key] = $Parameter[$key] }
        $result = Invoke-JobScript -Parameter $parameters -LogRow (Get-DueRow)
        $result.ExitCode | Should -Be 1 -Because $result.Text
        $result.Text | Should -Match 'REFUSED'
        $result.Calls.Count | Should -Be 0
    }

    It 'exits 1 and writes no event when the read of the logs fails' {
        $result = Invoke-JobScript -Parameter @{ SubscriptionId = $script:SubscriptionId; WorkspaceResourceId = $script:WorkspaceId } -LogRow (Get-DueRow) -LogFail
        $result.ExitCode | Should -Be 1 -Because $result.Text
        $result.Event.Count | Should -Be 0
        @($result.Calls | Where-Object { $_.Url -like '*Microsoft.CostManagement/query*' }).Count | Should -Be 0
    }

    It 'gives the environment back as it found it: a variable that was not set is not set afterwards, not even to an empty text, and one that was set has its value again' {
        $kept = 'FORGE_SUBSCRIPTION_ID'
        $before = @{}
        foreach ($name in $script:JobEnvironmentName) { $before[$name] = [System.Environment]::GetEnvironmentVariable($name); [System.Environment]::SetEnvironmentVariable($name, [NullString]::Value) }
        try {
            [System.Environment]::SetEnvironmentVariable($kept, 'set-before-the-call')
            $result = Invoke-JobScript -Parameter @{ SubscriptionId = $script:SubscriptionId; WorkspaceResourceId = $script:WorkspaceId } -LogRow (Get-DueRow)
            $result.ExitCode | Should -Be 0 -Because $result.Text
            $defined = [System.Environment]::GetEnvironmentVariables()
            foreach ($name in $script:JobEnvironmentName) {
                if ($name -ceq $kept) {
                    $defined.Contains($name) | Should -BeTrue -Because "$name was set before the call"
                    [System.Environment]::GetEnvironmentVariable($name) | Should -BeExactly 'set-before-the-call'
                }
                else { $defined.Contains($name) | Should -BeFalse -Because "$name was not set before the call, so it is not set after it: an empty text is not that, and the Azure CLI of Linux stops on an empty AZURE_CONFIG_DIR" }
            }
        }
        finally { foreach ($name in $script:JobEnvironmentName) { Restore-JobVariable -Name $name -Value $before[$name] } }
    }

    It 'is ASCII, writes no tag, calls no az of its own and sends no verb but the wrapper''s GET and POST' {
        $text = [System.IO.File]::ReadAllText($script:JobScript)
        ([System.IO.File]::ReadAllBytes($script:JobScript) | Where-Object { $_ -gt 127 }) | Should -BeNullOrEmpty
        $text | Should -Not -Match '(?m)^\s*(&\s*)?az\s'
        $text | Should -Not -Match '-Method\s+(PUT|PATCH|DELETE)'
        $text | Should -Not -Match 'Microsoft\.Resources/tags'
        $text | Should -Not -Match 'Write-Host'
    }
}

Describe 'the stage module drill-cost: the adapter and its descriptor' {
    BeforeDiscovery {
        # Each case changes the usable context or options: the adapter says that it cannot read the drill, and calls nothing.
        $script:ConfigCase = @(
            @{ Name = 'no run id'; Change = { $args[0].RunId = '' } }
            @{ Name = 'no twin group'; Change = { $args[0].TwinRg = '' } }
            @{ Name = 'no drill window'; Change = { $args[0].DrillWindow = 'none' } }
            @{ Name = 'a window without its end'; Change = { $args[0].DrillWindow = [pscustomobject]@{ Start = [datetime]::UtcNow } } }
            @{ Name = 'a window that starts after it ends'; Change = { $args[0].DrillWindow = [pscustomobject]@{ Start = [datetime]::UtcNow; End = [datetime]::UtcNow.AddHours(-1) } } }
            @{ Name = 'a window of unspecified kind'; Change = { $args[0].DrillWindow = [pscustomobject]@{ Start = [datetime]::new(2026, 10, 25, 2, 0, 0); End = [datetime]::new(2026, 10, 25, 10, 0, 0) } } }
            @{ Name = 'a lag of zero hours'; Change = { $args[1]['lagHours'] = 0 } }
            @{ Name = 'a lag above 720 hours'; Change = { $args[1]['lagHours'] = 721 } }
            @{ Name = 'a lag that is a text'; Change = { $args[1]['lagHours'] = '72' } }
            @{ Name = 'an empty meter category'; Change = { $args[1]['bandwidthMeterCategory'] = '' } }
            @{ Name = 'a writeEvent that is a text'; Change = { $args[1]['writeEvent'] = 'yes' } }
            @{ Name = 'a run id that is not a run id'; Change = { $args[0].RunId = 'run-1' } }
        )
        $script:OptionCase = @(
            @{ Name = 'no option'; Json = '{}'; Valid = $true }
            @{ Name = 'a lag of 24 hours'; Json = '{"lagHours":24}'; Valid = $true }
            @{ Name = 'a meter category'; Json = '{"bandwidthMeterCategory":"Example Transfer"}'; Valid = $true }
            @{ Name = 'writeEvent false'; Json = '{"writeEvent":false}'; Valid = $true }
            @{ Name = 'a lag of zero'; Json = '{"lagHours":0}'; Valid = $false }
            @{ Name = 'a lag of 721'; Json = '{"lagHours":721}'; Valid = $false }
            @{ Name = 'a lag that is not whole'; Json = '{"lagHours":1.5}'; Valid = $false }
            @{ Name = 'an empty meter category'; Json = '{"bandwidthMeterCategory":""}'; Valid = $false }
            @{ Name = 'a writeEvent that is a text'; Json = '{"writeEvent":"yes"}'; Valid = $false }
            @{ Name = 'an option that is not defined'; Json = '{"remediation":"none"}'; Valid = $false }
        )
    }

    BeforeAll {
        $script:AdapterPath = Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'stage-modules' 'score' 'drill-cost.ps1'
        $script:DescriptorPath = Join-Path $script:RepoRoot 'src' 'manifests' 'catalog' 'stage-modules' 'score' 'drill-cost.json'
        $script:DescriptorSchemaPath = Join-Path $script:RepoRoot 'src' 'manifests' 'schema' 'stage-module-descriptor.schema.json'
        $script:DescriptorText = [System.IO.File]::ReadAllText($script:DescriptorPath)
        $script:Descriptor = ConvertFrom-Json -InputObject $script:DescriptorText
        $global:DrillCostTest['GraphReply'] = $null
        $global:DrillCostTest['Events'] = [System.Collections.Generic.List[object]]::new()

        $script:Artifacts = Join-Path $TestDrive 'artifacts'
        [void](New-Item -ItemType Directory -Path $script:Artifacts)
        [System.IO.File]::WriteAllText((Join-Path $script:Artifacts 'stage-0-protect-result.json'), (Read-CostFixtureText -Relative 'protect/synthetic-stage-0-with-egress-cost-model.json'))

        function New-AdapterContext {
            # A drill that ended -EndedHoursAgo hours ago and lasted eight hours, in the group and the run of the vector.
            [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'It builds an object in memory and changes no state.')]
            param([double]$EndedHoursAgo = 1)
            $now = [datetime]::UtcNow
            $end = [datetime]::new($now.Year, $now.Month, $now.Day, $now.Hour, $now.Minute, $now.Second, [System.DateTimeKind]::Utc).AddHours(-$EndedHoursAgo)
            [pscustomobject]@{
                RunId          = $script:RunId
                TwinRg         = $script:TwinRg
                SubscriptionId = $script:SubscriptionId
                DeadlineUtc    = $now.AddMinutes(30)
                ArtifactsDir   = $script:Artifacts
                DrillWindow    = [pscustomobject]@{ Start = $end.AddHours(-8); End = $end }
            }
        }

        function Set-GraphCount {
            [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'It sets a variable of the test and changes no system state.')]
            param([Parameter(Mandatory)][int]$Total, [Parameter(Mandatory)][int]$Tagged)
            $global:DrillCostTest['GraphReply'] = [pscustomobject]@{ Rows = @([pscustomobject]@{ total = $Total; tagged = $Tagged }); Truncated = $false }
        }

        function Invoke-Adapter {
            param([Parameter(Mandatory)][pscustomobject]$Ctx, [hashtable]$Opt = @{})
            @(& $script:AdapterPath -Context $Ctx -Options $Opt)
        }
    }

    BeforeEach {
        Mock Invoke-ScanAzGraph -ModuleName DrillCost {
            $global:DrillCostTest.Calls.Add([pscustomobject]@{ Kind = 'graph'; Query = $Query })
            $global:DrillCostTest['GraphReply']
        }
        Mock Invoke-ScanAzRest -ModuleName DrillCost {
            $global:DrillCostTest.Calls.Add([pscustomobject]@{ Kind = 'rest'; Method = $Method; Uri = $Uri; Body = $Body })
            $reply = $global:DrillCostTest.Replies.Dequeue()
            if ($reply -is [System.Management.Automation.ErrorRecord]) { throw $reply }
            $reply
        }
        Mock Invoke-ScanLogQuery -ModuleName DrillCost { throw 'The adapter must not read the logs.' }
        Mock Write-LifecycleEvent -ModuleName DrillCost { $global:DrillCostTest.Events.Add([pscustomobject]@{ Type = $Type; Severity = $Severity; Field = $Field }) }
        $global:DrillCostTest.Events.Clear()
        Set-CostReply -Reply @(Read-CostFixture -Relative 'answers/synthetic-query-measured.json')
        Set-GraphCount -Total 12 -Tagged 12
    }

    Context 'the descriptor' {
        It 'is valid against the descriptor schema, in the folder of its stage and named after its id' {
            (Test-Json -Json $script:DescriptorText -Schema ([System.IO.File]::ReadAllText($script:DescriptorSchemaPath)) -ErrorAction SilentlyContinue) | Should -BeTrue
            (Split-Path -Leaf (Split-Path -Parent $script:DescriptorPath)) | Should -BeExactly $script:Descriptor.stage
            [System.IO.Path]::GetFileNameWithoutExtension($script:DescriptorPath) | Should -BeExactly $script:Descriptor.id
        }

        It 'is the module drill-cost of class cost-reporter in stage score, group drill-lifecycle, weight 0 and no score' {
            $script:Descriptor.id | Should -BeExactly 'drill-cost'
            $script:Descriptor.displayName | Should -BeExactly 'Per-drill cost'
            $script:Descriptor.stage | Should -BeExactly 'score'
            $script:Descriptor.class | Should -BeExactly 'cost-reporter'
            $script:Descriptor.group | Should -BeExactly 'drill-lifecycle'
            $script:Descriptor.weight | Should -Be 0
            $script:Descriptor.native | Should -BeTrue
        }

        It 'names an adapter that is there, in the folder of its stage' {
            $script:Descriptor.implementation.script | Should -BeExactly 'drill-cost.ps1'
            $script:AdapterPath | Should -Exist
        }

        It 'switches the module off in every CELL type until it has been validated live, and never requires it' {
            foreach ($member in $script:Descriptor.defaults.byCellType.PSObject.Properties) {
                $member.Value.enabled | Should -BeFalse -Because $member.Name
                $member.Value.required | Should -BeFalse -Because $member.Name
                $member.Value.mode | Should -BeExactly 'advisory' -Because $member.Name
            }
            @($script:Descriptor.defaults.byCellType.PSObject.Properties).Count | Should -Be 5
        }

        It 'asks for the roles that the reads need, each at the scope that it is given at: Cost Management Reader and Reader on the subscription and Log Analytics Reader on the workspace' {
            $roles = @($script:Descriptor.identityRoles | ForEach-Object { $_.name + '@' + $_.scope })
            $roles | Should -Contain 'Cost Management Reader@subscription'
            $roles | Should -Contain 'Log Analytics Reader@workspace'
            $roles | Should -Contain 'Reader@subscription'
            @($script:Descriptor.identityRoles | Where-Object { $_.kind -cne 'builtin' }) | Should -BeNullOrEmpty
            @($script:Descriptor.identityRoles | Where-Object { $_.name -cmatch 'Owner|Contributor|Administrator' }) | Should -BeNullOrEmpty
        }

        It 'lists the reasons that the module returns beyond the canonical ones, among them the two of its own that a result carries as unavailable' {
            foreach ($reason in @('no-usage-found', 'cost-throttled', 'cost-pending', 'currency-not-usd', 'tag-missing')) { $script:Descriptor.reasons | Should -Contain $reason }
            $script:Descriptor.prerequisites.id | Should -Contain 'customer-config'
            $script:Descriptor.egress.Count | Should -Be 0
            $script:Descriptor.billing.model | Should -BeExactly 'none'
        }

        It 'validates the options of an entry: <Name>' -ForEach $script:OptionCase {
            $schemaText = ConvertTo-Json -InputObject $script:Descriptor.options.schema -Depth 8
            $verdict = [bool](Test-Json -Json $Json -Schema $schemaText -ErrorAction SilentlyContinue)
            $verdict | Should -Be $Valid
        }
    }

    Context 'the pre-flight' {
        It 'returns one row for the prerequisite customer-config and nothing else, ok for a usable context, and calls nothing' {
            $rows = @(& $script:AdapterPath -Context (New-AdapterContext) -Options @{} -Preflight)
            $rows.Count | Should -Be 1
            $rows[0].id | Should -BeExactly 'customer-config'
            $rows[0].ok | Should -BeTrue
            $rows[0].kind | Should -BeExactly 'customer-config'
            $rows[0].message | Should -Not -BeNullOrEmpty
            $global:DrillCostTest.Calls.Count | Should -Be 0
            $global:DrillCostTest.Events.Count | Should -Be 0
            $script:Descriptor.prerequisites.id | Should -Contain $rows[0].id
        }

        It 'says that the module cannot read the drill and never throws: <Name>' -ForEach $script:ConfigCase {
            $ctx = New-AdapterContext
            $opt = @{}
            & $Change $ctx $opt
            $rows = @(& $script:AdapterPath -Context $ctx -Options $opt -Preflight)
            $rows.Count | Should -Be 1
            $rows[0].id | Should -BeExactly 'customer-config'
            $rows[0].ok | Should -BeFalse -Because $Name
            $rows[0].message | Should -Not -BeNullOrEmpty
            $global:DrillCostTest.Calls.Count | Should -Be 0
        }
    }

    Context 'a drill inside its lag: the line is pending' {
        It 'returns one result that passes the check, partial with cost-pending, with the estimate, and reads only the tags of the group' {
            $result = Invoke-Adapter -Ctx (New-AdapterContext -EndedHoursAgo 1)
            $result.Count | Should -Be 1
            (Test-StageModuleResult -Result $result[0]).Valid | Should -BeTrue
            $result[0].module.id | Should -BeExactly 'drill-cost'
            $result[0].coverage.state | Should -BeExactly 'partial'
            $result[0].coverage.reason | Should -BeExactly 'cost-pending'
            $result[0].cost.estimatedUsd | Should -Be 3.2
            $result[0].cost.PSObject.Properties.Name | Should -Not -Contain 'measuredUsd'
            @($global:DrillCostTest.Calls | Where-Object { $_.Kind -ceq 'graph' }).Count | Should -Be 1
            @($global:DrillCostTest.Calls | Where-Object { $_.Kind -ceq 'rest' }).Count | Should -Be 0
        }

        It 'writes the line as one drill.cost event, with the estimate and the tag coverage that the reconcile job copies from it' {
            [void](Invoke-Adapter -Ctx (New-AdapterContext -EndedHoursAgo 1))
            $global:DrillCostTest.Events.Count | Should -Be 1
            $global:DrillCostTest.Events[0].Type | Should -BeExactly 'drill.cost'
            $global:DrillCostTest.Events[0].Severity | Should -BeExactly 'info'
            $global:DrillCostTest.Events[0].Field['runId'] | Should -BeExactly $script:RunId
            $global:DrillCostTest.Events[0].Field['state'] | Should -BeExactly 'pending'
            $global:DrillCostTest.Events[0].Field['estimate'].usd | Should -Be 3.2
            $global:DrillCostTest.Events[0].Field['tagCoverage'].tagged | Should -Be 12
        }

        It 'writes no event when the option writeEvent is false, and returns the same result' {
            $result = Invoke-Adapter -Ctx (New-AdapterContext -EndedHoursAgo 1) -Opt @{ writeEvent = $false }
            $global:DrillCostTest.Events.Count | Should -Be 0
            $result.Count | Should -Be 1
            $result[0].coverage.reason | Should -BeExactly 'cost-pending'
        }

        It 'reports a resource without the run-id tag as one finding and keeps the reason of the state' {
            Set-GraphCount -Total 12 -Tagged 9
            $result = Invoke-Adapter -Ctx (New-AdapterContext -EndedHoursAgo 1)
            $result[0].findings.Count | Should -Be 1
            $result[0].findings[0].title | Should -BeExactly 'Run-id tag missing on 3 of 12 resources in the drill group'
            $result[0].coverage.reason | Should -BeExactly 'cost-pending'
            $global:DrillCostTest.Events[0].Field['tagCoverage'].untagged | Should -Be 3
        }

        It 'reports a group that cannot be read as one low finding, tag-coverage-unknown: the coverage is not known, so it is not a clean one and not a gap, and the reason of the state stays' {
            $global:DrillCostTest['GraphReply'] = [pscustomobject]@{ Rows = @(); Truncated = $true }
            $result = Invoke-Adapter -Ctx (New-AdapterContext -EndedHoursAgo 1)
            $result[0].coverage.state | Should -BeExactly 'partial'
            $result[0].coverage.reason | Should -BeExactly 'cost-pending'
            $result[0].findings.Count | Should -Be 1
            $result[0].findings[0].id | Should -BeExactly 'tag-coverage-unknown'
            $result[0].findings[0].severity | Should -BeExactly 'low'
            $result[0].findings[0].title | Should -BeExactly 'Run-id tag coverage of the drill group could not be read'
            (Test-StageModuleResult -Result $result[0]).Valid | Should -BeTrue
            $global:DrillCostTest.Events[0].Field['tagCoverage'] | Should -BeNullOrEmpty
        }

        It 'has no finding when the group is read and every resource carries the tag' {
            $result = Invoke-Adapter -Ctx (New-AdapterContext -EndedHoursAgo 1)
            $result[0].findings.Count | Should -Be 0
            $global:DrillCostTest.Events[0].Field['tagCoverage'].untagged | Should -Be 0
        }
    }

    Context 'a drill after its lag: the line is read' {
        It 'returns a result with cost.measuredUsd equal to the amount, complete, and writes the measured event' {
            $result = Invoke-Adapter -Ctx (New-AdapterContext -EndedHoursAgo 120)
            $result.Count | Should -Be 1
            (Test-StageModuleResult -Result $result[0]).Valid | Should -BeTrue
            $result[0].coverage.state | Should -BeExactly 'complete'
            $result[0].cost.measuredUsd | Should -Be 3.9845
            $result[0].cost.estimatedUsd | Should -Be 3.2
            $global:DrillCostTest.Events[0].Field['state'] | Should -BeExactly 'measured'
            $global:DrillCostTest.Events[0].Field['amount'] | Should -Be 3.9845
            @($global:DrillCostTest.Calls | Where-Object { $_.Kind -ceq 'rest' }).Count | Should -Be 1
        }

        It 'reports a group that cannot be read as one low finding beside a measured cost, and the result stays complete: an unknown coverage changes no state' {
            $global:DrillCostTest['GraphReply'] = [pscustomobject]@{ Rows = @(); Truncated = $true }
            $result = Invoke-Adapter -Ctx (New-AdapterContext -EndedHoursAgo 120)
            $result.Count | Should -Be 1
            $result[0].coverage.state | Should -BeExactly 'complete'
            $result[0].coverage.PSObject.Properties.Name | Should -Not -Contain 'reason'
            $result[0].cost.measuredUsd | Should -Be 3.9845
            $result[0].findings.Count | Should -Be 1
            $result[0].findings[0].id | Should -BeExactly 'tag-coverage-unknown'
            $result[0].findings[0].severity | Should -BeExactly 'low'
            (Test-StageModuleResult -Result $result[0]).Valid | Should -BeTrue
            $global:DrillCostTest.Events[0].Field['state'] | Should -BeExactly 'measured'
            $global:DrillCostTest.Events[0].Field['tagCoverage'] | Should -BeNullOrEmpty
        }

        It 'passes the lag and the meter category of the options on: a lag of 24 hours reads a drill that ended 30 hours ago, and the bandwidth and its variance are written' {
            $result = Invoke-Adapter -Ctx (New-AdapterContext -EndedHoursAgo 30) -Opt @{ lagHours = 24; bandwidthMeterCategory = $script:Category }
            $result[0].coverage.state | Should -BeExactly 'complete'
            $global:DrillCostTest.Events[0].Field['lagHours'] | Should -Be 24
            $global:DrillCostTest.Events[0].Field['bandwidthAmount'] | Should -Be 1.2345
            $global:DrillCostTest.Events[0].Field['variance'].usd | Should -Be (1.2345d - 3.2d)
        }

        It 'reads nothing before the lag has passed, even for a lag that the option lowers to the limit: a drill that ended 23 hours ago with a lag of 24 hours is pending' {
            $result = Invoke-Adapter -Ctx (New-AdapterContext -EndedHoursAgo 23) -Opt @{ lagHours = 24 }
            $result[0].coverage.reason | Should -BeExactly 'cost-pending'
            @($global:DrillCostTest.Calls | Where-Object { $_.Kind -ceq 'rest' }).Count | Should -Be 0
        }

        It 'returns unavailable with the reason when the read fails, and a warning event: <Reason>' -ForEach @(
            @{ Status = 403; Reason = 'role' }
            @{ Status = 500; Reason = 'engine-error' }
        ) {
            Set-CostReply -Reply @((New-RestFailure -Status $Status))
            $result = Invoke-Adapter -Ctx (New-AdapterContext -EndedHoursAgo 120)
            $result.Count | Should -Be 1
            $result[0].coverage.state | Should -BeExactly 'unavailable'
            $result[0].coverage.reason | Should -BeExactly $Reason
            $global:DrillCostTest.Events[0].Severity | Should -BeExactly 'warning'
            (Test-StageModuleResult -Result $result[0]).Valid | Should -BeTrue
        }

        It 'returns the result when the event cannot be written, and says so as a warning' {
            Mock Write-LifecycleEvent -ModuleName DrillCost { throw 'the console is closed' }
            $result = Invoke-Adapter -Ctx (New-AdapterContext -EndedHoursAgo 120) 3>&1
            @($result | Where-Object { $_ -is [System.Management.Automation.WarningRecord] }).Count | Should -Be 1
            @($result | Where-Object { $_ -isnot [System.Management.Automation.WarningRecord] }).Count | Should -Be 1
        }
    }

    Context 'a configuration that the module cannot read' {
        It 'returns unavailable(customer-config), one result, and calls nothing: <Name>' -ForEach $script:ConfigCase {
            $ctx = New-AdapterContext
            $opt = @{}
            & $Change $ctx $opt
            $result = Invoke-Adapter -Ctx $ctx -Opt $opt
            $result.Count | Should -Be 1
            $result[0].coverage.state | Should -BeExactly 'unavailable'
            $result[0].coverage.reason | Should -BeExactly 'customer-config'
            (Test-StageModuleResult -Result $result[0]).Valid | Should -BeTrue
            $global:DrillCostTest.Calls.Count | Should -Be 0
            $global:DrillCostTest.Events.Count | Should -Be 0
        }
    }

    Context 'the script' {
        It 'is ASCII, parses, writes no tag, sends no verb of its own and holds no GUID' {
            $text = [System.IO.File]::ReadAllText($script:AdapterPath)
            ([System.IO.File]::ReadAllBytes($script:AdapterPath) | Where-Object { $_ -gt 127 }) | Should -BeNullOrEmpty
            $parseErrors = $null
            [void][System.Management.Automation.Language.Parser]::ParseFile($script:AdapterPath, [ref]$null, [ref]$parseErrors)
            @($parseErrors).Count | Should -Be 0
            $text | Should -Not -Match '-Method\s+(PUT|PATCH|DELETE|POST|GET)'
            $text | Should -Not -Match 'Invoke-ScanAz'
            $text | Should -Not -Match '(?m)^\s*(&\s*)?az\s'
            $text | Should -Not -Match 'Write-Host'
            $text | Should -Not -Match '[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}'
        }
    }
}

Describe 'the structure of DrillCost.psm1' {
    BeforeAll {
        $parseErrors = $null
        $script:Tree = [System.Management.Automation.Language.Parser]::ParseFile($script:ModulePath, [ref]$null, [ref]$parseErrors)
        $script:ParseErrors = @($parseErrors)
        $script:Command = @($script:Tree.FindAll({ param($node) $node -is [System.Management.Automation.Language.CommandAst] }, $true))
    }

    It 'parses' {
        $script:ParseErrors.Count | Should -Be 0
    }

    It 'names the resource-group dimension in one place: one string constant of that word, the constant of the module' {
        $strings = @($script:Tree.FindAll({ param($node) $node -is [System.Management.Automation.Language.StringConstantExpressionAst] }, $true) | Where-Object { $_.Value -cin @('ResourceGroupName', 'ResourceGroup') })
        $strings.Count | Should -Be 1
        $strings[0].Parent.Parent.Extent.Text | Should -Match '^\$script:CostGroupDimension\s*='
    }

    It 'sends nothing but POST with the wrapper of the Azure Resource Manager: every call of Invoke-ScanAzRest names -Method POST (the cost query is a read)' {
        $calls = @($script:Command | Where-Object { $_.GetCommandName() -ceq 'Invoke-ScanAzRest' })
        $calls.Count | Should -BeGreaterThan 0
        foreach ($call in $calls) {
            $elements = @($call.CommandElements | ForEach-Object { $_.Extent.Text })
            $position = [array]::IndexOf($elements, '-Method')
            $position | Should -BeGreaterOrEqual 0
            $elements[$position + 1] | Should -BeExactly 'POST'
        }
    }

    It 'writes no tag and calls no command that does: no tag cmdlet, no az, no PATCH or PUT or DELETE' {
        $names = @($script:Command | ForEach-Object { $_.GetCommandName() } | Where-Object { $null -ne $_ })
        @($names | Where-Object { $_ -match '^(Set|New|Add|Update|Remove|Merge|Write)-\w*Tags?$' }) | Should -BeNullOrEmpty
        $names | Should -Not -Contain 'az'
        $text = [System.IO.File]::ReadAllText($script:ModulePath)
        $text | Should -Not -Match '-Method\s+(PUT|PATCH|DELETE|GET)'
        $text | Should -Not -Match 'Microsoft\.Resources/tags'
    }

    It 'passes the common checks: no Write-Host, no empty catch, no hand-written run tag, no api-version literal' {
        . (Join-Path $script:RepoRoot 'tests' 'drill-lifecycle' '_common.ps1')
        { Assert-DrillCommonCheck -Path $script:ModulePath } | Should -Not -Throw
    }

    It 'holds no GUID literal, which no module under src/scripts/dr-pipeline may hold' {
        [System.IO.File]::ReadAllText($script:ModulePath) | Should -Not -Match '[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}'
    }

    It 'is ASCII, so that a console code page changes nothing' {
        ([System.IO.File]::ReadAllBytes($script:ModulePath) | Where-Object { $_ -gt 127 }) | Should -BeNullOrEmpty
    }
}
