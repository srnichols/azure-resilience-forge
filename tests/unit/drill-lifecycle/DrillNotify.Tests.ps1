#Requires -Version 7.4

# The drill notifications, DrillNotify.psm1 (the regression of a drill, the wiring check of the action group and the five alert rules,
# the read of both listings and the drill.regressed event), the fixtures under
# tests/drill-lifecycle/fixtures/notify, the drill-notify adapter and its descriptor. The five alert queries and the Bicep template of the notifications are not part of this repository yet, so their tests are not either.
#
# What this file pins:
#   - Get-DrillRegression: the median of the last five completed drills of the same schedule (the lower middle of an even count), a fall of
#     at least -Points (default 10) or a verdict of pass that falls, fewer than three earlier drills is insufficient-history, a missing score is unknown; the
#     boundary at N points and at one point less, in decimals; only drills of the schedule, not the current run, with a readable verdict, score and time count.
#   - Write-DrillRegression: one drill.regressed line for a regressed drill, validated by the event schema, ids and numbers only, nothing for any other state.
#   - Test-NotificationWiring: FAIL for an itsmReceivers entry, for a webhook without useAadAuth and for a rule without an action group; WARN for no receiver; PASS
#     for Logic App and secure webhook receivers; every message names the fix; no address, name or URI of a receiver or an action group is ever in an output.
#   - Get-NotificationListing: the two GET calls, at the api-versions of Get-DrillApiVersion.
#   - The drill-notify adapter and descriptor.
#
# Every receiver, rule and listing here is documented (Learn) or synthetic: no receiver kind and no rule was ever observed. The test names say which.
#
# Hygiene: one process runs every file of tests/unit (CI), so this file records the modules that were loaded before it, imports its own plainly (never -Force)
# and removes only what it loaded. az is never reached: it is mocked in the scope of ScanEngine.Common, where the wrapper calls it. An address, a URI and a secret
# are never written here: the canaries are built from fragments at run time.

BeforeDiscovery {
    $script:BoundaryRow = @(
        @{ Points = 10; Baseline = 90 }
        @{ Points = 1; Baseline = 90 }
        @{ Points = 25; Baseline = 90 }
        @{ Points = 100; Baseline = 100 }
        @{ Points = 7; Baseline = 50 }
        @{ Points = 15; Baseline = 15 }
    )
    # Scores of the history, newest first, and the median that the last five of them give. An even count gives the lower of the two middle values.
    $script:MedianRow = @(
        @{ Case = 'five scores'; Score = @(90, 88, 92, 85, 87.5); Expected = 88 }
        @{ Case = 'four scores (an even count: the lower middle one)'; Score = @(90, 80, 70, 60); Expected = 70 }
        @{ Case = 'three scores'; Score = @(50, 60, 70); Expected = 60 }
        @{ Case = 'seven scores: only the newest five count'; Score = @(60, 90, 90, 90, 90, 100, 100); Expected = 90 }
        @{ Case = 'six scores: the oldest one is outside the five'; Score = @(90, 90, 90, 90, 90, 10); Expected = 90 }
        @{ Case = 'eleven scores: the newest one is low, six older ones are high'; Score = @(60, 90, 90, 90, 90, 100, 100, 100, 100, 100, 100); Expected = 90 }
        @{ Case = 'five equal scores'; Score = @(73, 73, 73, 73, 73); Expected = 73 }
        @{ Case = 'fractions'; Score = @(80.5, 70.25, 99.75); Expected = 80.5 }
        @{ Case = 'the extremes 0 and 100'; Score = @(0, 100, 100, 0, 50); Expected = 50 }
    )
    $script:ShortCount = @(
        @{ Count = 0 }
        @{ Count = 1 }
        @{ Count = 2 }
    )
    $script:EnoughCount = @(
        @{ Count = 3 }
        @{ Count = 4 }
        @{ Count = 5 }
    )
    # A score of the current drill that is no score: absent, null, text, a boolean, not a number, out of range.
    $script:NoScoreRow = @(
        @{ Case = 'absent'; Has = $false; Value = 0 }
        @{ Case = 'null'; Has = $true; Value = '<null>' }
        @{ Case = 'a number written as text'; Has = $true; Value = '80' }
        @{ Case = 'a boolean'; Has = $true; Value = $true }
        @{ Case = 'not a number'; Has = $true; Value = [double]::NaN }
        @{ Case = 'positive infinity'; Has = $true; Value = [double]::PositiveInfinity }
        @{ Case = 'above 100'; Has = $true; Value = 100.5 }
        @{ Case = 'below 0'; Has = $true; Value = -0.5 }
        @{ Case = 'a list'; Has = $true; Value = @(80, 81) }
    )
    $script:BadVerdictRow = @(
        @{ Case = 'upper case'; Word = 'PASS' }
        @{ Case = 'a capital first letter'; Word = 'Pass' }
        @{ Case = 'a trailing space'; Word = 'pass ' }
        @{ Case = 'a zero width space inside'; Word = ('pa' + [string][char]0x200B + 'ss') }
        @{ Case = 'a longer word'; Word = 'passed' }
        @{ Case = 'the empty text'; Word = '' }
        @{ Case = 'the old boolean word'; Word = 'true' }
    )
}

BeforeAll {
    $script:RepoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..' '..' '..')).Path
    $script:LibDir = Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'lib'
    $script:ModulePath = Join-Path $script:LibDir 'DrillNotify.psm1'
    $script:CommonModulePath = Join-Path $script:LibDir 'DrillLifecycle.Common.psm1'
    $script:StageModulePath = Join-Path $script:LibDir 'StageModule.Common.psm1'
    $script:EventSchemaPath = Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'schema' 'lifecycle-event.schema.json'
    $script:FixtureDir = Join-Path $script:RepoRoot 'tests' 'drill-lifecycle' 'fixtures' 'notify'
    $script:AdapterPath = Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'stage-modules' 'score' 'drill-notify.ps1'
    $script:DescriptorPath = Join-Path $script:RepoRoot 'src' 'manifests' 'catalog' 'stage-modules' 'score' 'drill-notify.json'
    $script:DescriptorSchemaPath = Join-Path $script:RepoRoot 'src' 'manifests' 'schema' 'stage-module-descriptor.schema.json'
    $script:RegistryPath = Join-Path $script:RepoRoot 'src' 'manifests' 'catalog' 'stage-modules' 'canonical-registry.json'

    # Every module that is loaded now stays; the ones that this file brings in are removed in AfterAll.
    $script:ModulesBefore = @(Get-Module -All | ForEach-Object { $_.Name + '|' + $_.Path })
    . (Join-Path $script:RepoRoot 'tests' 'drill-lifecycle' '_common.ps1')
    Import-Module $script:CommonModulePath
    Import-Module $script:ModulePath
    Import-Module $script:StageModulePath
    $script:EventSchemaText = [System.IO.File]::ReadAllText($script:EventSchemaPath)

    # The mock of az below is the only thing that answers a call. A function stands in for az so that the mock exists on a machine without it.
    function az { }

    # The calls that reached the mock, and the answer of each route. Reset before each test that reads a listing.
    $script:AzState = @{
        Calls      = [System.Collections.Generic.List[object]]::new()
        Violations = [System.Collections.Generic.List[string]]::new()
        Reply      = @{}
    }
    $azState = $script:AzState
    Mock az -ModuleName ScanEngine.Common -MockWith ({
            $arguments = @($args | ForEach-Object { "$_" })
            $call = [pscustomobject]@{ Method = ''; Url = ''; Route = ''; Argument = $arguments }
            for ($index = 0; $index -lt $arguments.Count; $index++) {
                if ([string]::Equals($arguments[$index], '--method', [System.StringComparison]::Ordinal)) { $call.Method = $arguments[$index + 1].ToUpperInvariant() }
                if ([string]::Equals($arguments[$index], '--url', [System.StringComparison]::Ordinal)) { $call.Url = $arguments[$index + 1] }
            }
            if ($call.Url -cmatch '^/subscriptions/[0-9a-f-]+/providers/Microsoft\.Insights/actionGroups\?api-version=[0-9a-z.-]+$') { $call.Route = 'actionGroups' }
            elseif ($call.Url -cmatch '^/subscriptions/[0-9a-f-]+/providers/Microsoft\.Insights/scheduledQueryRules\?api-version=[0-9a-z.-]+$') { $call.Route = 'rules' }
            $azState.Calls.Add($call)
            if ($call.Method -cne 'GET' -or $call.Route.Length -eq 0 -or -not $azState.Reply.ContainsKey($call.Route)) {
                $azState.Violations.Add("a call that the module must never make: $($call.Method) $($call.Url)")
                $global:LASTEXITCODE = 1
                return 'ERROR: Not Found'
            }
            $reply = $azState.Reply[$call.Route]
            $global:LASTEXITCODE = $reply.ExitCode
            $reply.Output
        }.GetNewClosure())

    function Reset-AzState {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
        param()
        $script:AzState.Calls.Clear()
        $script:AzState.Violations.Clear()
        $script:AzState.Reply.Clear()
    }

    function Get-AzReply {
        param([AllowNull()][object]$Body = $null, [int]$ExitCode = 0, [string[]]$Text = @())
        $lines = if ($Text.Count -gt 0) { $Text } elseif ($null -eq $Body) { @() } else { @(ConvertTo-Json -InputObject $Body -Depth 30 -Compress) }
        @{ ExitCode = $ExitCode; Output = $lines }
    }

    function Get-AzFailure {
        param([string]$Phrase = 'Bad Request')
        Get-AzReply -ExitCode 1 -Text @(('ERROR: {0}({{"error":{{"code":"Example","message":"x"}}}})' -f $Phrase))
    }

    # Sets the two answers of the listing from objects (what ConvertFrom-Json gave of a fixture, or a variant of it).
    function Set-AzListing {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
        param([Parameter(Mandatory)][object]$ActionGroup, [Parameter(Mandatory)][object]$Rule)
        $script:AzState.Reply['actionGroups'] = Get-AzReply -Body $ActionGroup
        $script:AzState.Reply['rules'] = Get-AzReply -Body $Rule
    }

    $script:SubscriptionId = '00000000-0000-0000-0000-000000000000'
    function New-ModuleContext {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
        param([object]$Subscription = $script:SubscriptionId, [datetime]$Deadline = ([datetime]::UtcNow.AddMinutes(10)))
        [pscustomobject]@{ SubscriptionId = $Subscription; WorkspaceResourceId = ''; DeadlineUtc = $Deadline; Stage = 'score' }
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

    function Read-Fixture {
        param([Parameter(Mandatory)][string]$Name)
        ConvertFrom-Json -InputObject ([System.IO.File]::ReadAllText((Join-Path $script:FixtureDir $Name))) -Depth 30
    }

    # A deep copy of what ConvertFrom-Json gave, so that a test changes its own copy.
    function Copy-Deep {
        param([Parameter(Mandatory)][object]$Value)
        ConvertFrom-Json -InputObject (ConvertTo-Json -InputObject $Value -Depth 30 -Compress) -Depth 30
    }

    $script:BaseTime = [datetime]::new(2026, 10, 1, 2, 0, 0, [System.DateTimeKind]::Utc)
    function Get-TestRunId { param([int]$Index) 'dr-20261001-' + ('{0:x8}' -f $Index) }

    # One earlier drill; the time is the base time plus Day days, as the DateTime of kind Utc that ConvertFrom-Json makes of a time that ends in Z.
    function New-Drill {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
        param(
            [int]$Index,
            [object]$Score = 90,
            [string]$Overall = 'pass',
            [string]$Schedule = 'weekly-validation',
            [int]$Day = $Index,
            [object]$Completed
        )
        if ($null -eq $Completed) { $Completed = $script:BaseTime.AddDays($Day) }
        [pscustomobject]@{ runId = (Get-TestRunId -Index $Index); scheduleId = $Schedule; overall = $Overall; score = $Score; completedUtc = $Completed }
    }

    # A history from scores listed newest first: the first one is the newest drill.
    function New-History {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
        param([Parameter(Mandatory)][object[]]$Score, [string[]]$Overall = @(), [string]$Schedule = 'weekly-validation')
        $items = [System.Collections.Generic.List[object]]::new()
        for ($position = 0; $position -lt $Score.Count; $position++) {
            $word = if ($position -lt $Overall.Count) { $Overall[$position] } else { 'pass' }
            $items.Add((New-Drill -Index (100 - $position) -Day (100 - $position) -Score $Score[$position] -Overall $word -Schedule $Schedule))
        }
        , $items.ToArray()
    }

    function New-Current {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
        param([object]$Score = 90, [string]$Overall = 'pass', [string]$Schedule = 'weekly-validation', [string]$RunId = 'dr-20261201-ffffffff')
        [pscustomobject]@{ runId = $RunId; scheduleId = $Schedule; overall = $Overall; score = $Score }
    }

    function Invoke-WithCulture {
        param([Parameter(Mandatory)][string]$Name, [Parameter(Mandatory)][scriptblock]$Script)
        $thread = [System.Threading.Thread]::CurrentThread
        $before = $thread.CurrentCulture
        try {
            $thread.CurrentCulture = [System.Globalization.CultureInfo]::GetCultureInfo($Name)
            & $Script
        }
        finally { $thread.CurrentCulture = $before }
    }

    # Text that stands for an address and for a URI of a receiver. Built from pieces, so that no file of the repository holds one.
    $script:CanaryUser = ('on' + 'call')
    $script:CanaryHost = ('example' + '.' + 'invalid')
    $script:CanaryAddress = $script:CanaryUser + [string][char]64 + $script:CanaryHost
    $script:CanaryUriLead = ('https' + '://')
    $script:CanaryUri = $script:CanaryUriLead + ('hooks' + '.' + $script:CanaryHost) + '/' + ('hook' + 'id')
}

AfterAll {
    # Removes only the repository modules that this file loaded. A module that an earlier file loaded stays, read-only while the others go: Remove-Module also removes the modules that the removed one imported (ScanJson, which StageModule.Common and StageProfile import) unless they are shielded.
    $loadedModules = @(Get-Module -All | Where-Object { $_.Path -and $_.Path.StartsWith($script:RepoRoot, [System.StringComparison]::OrdinalIgnoreCase) })
    $addedNames = @($loadedModules | Where-Object { ($_.Name + '|' + $_.Path) -cnotin $script:ModulesBefore } | ForEach-Object { $_.Name } | Sort-Object -Unique)
    $shielded = @($loadedModules | Where-Object { ($_.Name + '|' + $_.Path) -cin $script:ModulesBefore -and $_.AccessMode -eq [System.Management.Automation.ModuleAccessMode]::ReadWrite })
    foreach ($module in $shielded) { $module.AccessMode = [System.Management.Automation.ModuleAccessMode]::ReadOnly }
    try { if ($addedNames.Count -gt 0) { Remove-Module -Name $addedNames -ErrorAction SilentlyContinue } }
    finally { foreach ($module in $shielded) { $module.AccessMode = [System.Management.Automation.ModuleAccessMode]::ReadWrite } }
}

Describe 'Get-DrillRegression: the median of the last five drills of the schedule, a fall of the points, a verdict that falls from pass' {
    It 'gives a result with every member that a caller reads, for any input, under strict mode' {
        $result = Get-DrillRegression -History @() -Current $null
        ($result.PSObject.Properties.Name -join ',') | Should -BeExactly 'State,Reason,RunId,ScheduleId,Baseline,Current,Drop,Points,BaselineOverall,Overall,HistoryCount'
        $result.State | Should -BeExactly 'unknown'
        $result.Reason | Should -BeExactly 'current-missing'
        $result.Points | Should -Be 10
        $result.HistoryCount | Should -Be 0
    }

    It 'returns exactly one object' {
        $answer = @(Get-DrillRegression -History (New-History -Score @(90, 90, 90)) -Current (New-Current -Score 90))
        $answer.Count | Should -Be 1
    }

    It 'is regressed when the score falls by exactly -Points and stable one point less (<Points> points on <Baseline>)' -ForEach $script:BoundaryRow {
        $history = New-History -Score @($Baseline, $Baseline, $Baseline, $Baseline, $Baseline)
        $atBound = Get-DrillRegression -History $history -Current (New-Current -Score ($Baseline - $Points)) -Points $Points
        $atBound.Baseline | Should -Be $Baseline
        $atBound.Drop | Should -Be $Points
        $atBound.State | Should -BeExactly 'regressed'
        $atBound.Reason | Should -BeExactly 'score-drop'
        if ($Points -gt 1) {
            $below = Get-DrillRegression -History $history -Current (New-Current -Score ($Baseline - $Points + 1)) -Points $Points
            $below.Drop | Should -Be ($Points - 1)
            $below.State | Should -BeExactly 'stable'
            $below.Reason | Should -BeExactly 'within-bound'
        }
        $beyond = Get-DrillRegression -History $history -Current (New-Current -Score ([System.Math]::Max(0, $Baseline - $Points - 1))) -Points $Points
        $beyond.State | Should -BeExactly 'regressed'
    }

    It 'defaults -Points to 10: a fall of 10 is regressed and a fall of 9 is stable' {
        $history = New-History -Score @(90, 90, 90, 90, 90)
        (Get-DrillRegression -History $history -Current (New-Current -Score 80)).State | Should -BeExactly 'regressed'
        (Get-DrillRegression -History $history -Current (New-Current -Score 81)).State | Should -BeExactly 'stable'
        (Get-DrillRegression -History $history -Current (New-Current -Score 80)).Points | Should -Be 10
    }

    It 'takes a larger -Points than 10 as the bound: a fall of 10 is stable at -Points 11' {
        $history = New-History -Score @(90, 90, 90, 90, 90)
        (Get-DrillRegression -History $history -Current (New-Current -Score 80) -Points 11).State | Should -BeExactly 'stable'
        (Get-DrillRegression -History $history -Current (New-Current -Score 79) -Points 11).State | Should -BeExactly 'regressed'
    }

    It 'compares scores as decimals: a fall of exactly 10 is regressed although the two doubles differ by less than 10' {
        ([double]64.1 - [double]54.1) | Should -BeLessThan 10
        $result = Get-DrillRegression -History (New-History -Score @(64.1, 64.1, 64.1)) -Current (New-Current -Score 54.1)
        $result.Drop | Should -Be 10
        $result.State | Should -BeExactly 'regressed'
    }

    It 'rejects -Points outside 1 to 100' -ForEach @(@{ Value = 0 }, @{ Value = 101 }, @{ Value = -1 }) {
        { Get-DrillRegression -History @() -Current $null -Points $Value } | Should -Throw
    }

    It 'accepts -Points 1 and 100' {
        { Get-DrillRegression -History @() -Current $null -Points 1 } | Should -Not -Throw
        { Get-DrillRegression -History @() -Current $null -Points 100 } | Should -Not -Throw
    }

    It 'takes the median of the last five by completion time, for <Case>' -ForEach $script:MedianRow {
        $result = Get-DrillRegression -History (New-History -Score $Score) -Current (New-Current -Score 50)
        $result.Baseline | Should -Be $Expected
        $result.HistoryCount | Should -Be $Score.Count
    }

    It 'gives the same answer whatever the order of the history' {
        $ordered = New-History -Score @(60, 90, 90, 90, 90, 100, 100)
        $reversed = [object[]]@($ordered[($ordered.Count - 1)..0])
        $shuffled = [object[]]@($ordered[3], $ordered[0], $ordered[6], $ordered[2], $ordered[5], $ordered[1], $ordered[4])
        foreach ($history in @($ordered, $reversed, $shuffled)) {
            $result = Get-DrillRegression -History $history -Current (New-Current -Score 79)
            $result.Baseline | Should -Be 90
            $result.State | Should -BeExactly 'regressed'
        }
    }

    It 'tells two drills of the same completion time apart by the run id, so that the five never depend on the input order' {
        $time = $script:BaseTime.AddDays(10)
        $same = @(
            (New-Drill -Index 1 -Score 10 -Completed $time)
            (New-Drill -Index 2 -Score 90 -Completed $time)
            (New-Drill -Index 3 -Score 90 -Completed $time)
            (New-Drill -Index 4 -Score 90 -Completed $time)
            (New-Drill -Index 5 -Score 90 -Completed $time)
            (New-Drill -Index 6 -Score 90 -Completed $time)
        )
        $one = Get-DrillRegression -History $same -Current (New-Current -Score 80)
        $two = Get-DrillRegression -History ([object[]]@($same[5..0])) -Current (New-Current -Score 80)
        $one.Baseline | Should -Be 90
        $two.Baseline | Should -Be 90
    }

    It 'takes the lower middle value of an even count of scores, and says so: 70 for 90, 80, 70 and 60' {
        $result = Get-DrillRegression -History (New-History -Score @(90, 80, 70, 60)) -Current (New-Current -Score 70)
        $result.Baseline | Should -Be 70
        $result.Drop | Should -Be 0
        $result.State | Should -BeExactly 'stable'
    }

    It 'is not the mean, the last drill or the median of all drills: the newest drill is 60, the five give 90, all eleven give 100' {
        $history = New-History -Score @(60, 90, 90, 90, 90, 100, 100, 100, 100, 100, 100)
        $result = Get-DrillRegression -History $history -Current (New-Current -Score 85)
        $result.Baseline | Should -Be 90
        $result.Drop | Should -Be 5
        $result.State | Should -BeExactly 'stable'
    }

    It 'is insufficient-history for <Count> earlier drill(s), whatever the current score, and never an alert' -ForEach $script:ShortCount {
        $history = if ($Count -eq 0) { @() } else { New-History -Score (@(90, 90, 90)[0..($Count - 1)]) }
        foreach ($score in @(0, 50, 100)) {
            $result = Get-DrillRegression -History $history -Current (New-Current -Score $score)
            $result.State | Should -BeExactly 'insufficient-history'
            $result.Reason | Should -BeExactly 'fewer-than-three'
            $result.HistoryCount | Should -Be $Count
            $result.Baseline | Should -BeNullOrEmpty
        }
    }

    It 'judges the drill from <Count> earlier drills on' -ForEach $script:EnoughCount {
        $history = New-History -Score (@(90, 90, 90, 90, 90)[0..($Count - 1)])
        $result = Get-DrillRegression -History $history -Current (New-Current -Score 50)
        $result.State | Should -BeExactly 'regressed'
        $result.Baseline | Should -Be 90
    }

    It 'is unknown, not regressed, when the current score is <Case>' -ForEach $script:NoScoreRow {
        $current = [pscustomobject]@{ runId = 'dr-20261201-ffffffff'; scheduleId = 'weekly-validation'; overall = 'pass' }
        if ($Has) {
            $score = if ($Value -is [string] -and $Value -ceq '<null>') { $null } else { $Value }
            Add-Member -InputObject $current -NotePropertyName 'score' -NotePropertyValue $score
        }
        ($current.PSObject.Properties.Name -contains 'score') | Should -Be $Has
        $result = Get-DrillRegression -History (New-History -Score @(90, 90, 90, 90, 90)) -Current $current
        $result.State | Should -BeExactly 'unknown'
        $result.Reason | Should -BeExactly 'score-missing'
        $result.Current | Should -BeNullOrEmpty
        $result.Drop | Should -BeNullOrEmpty
    }

    It 'is regressed with the basis verdict when the score is missing and the verdict falls from pass' {
        $current = [pscustomobject]@{ runId = 'dr-20261201-ffffffff'; scheduleId = 'weekly-validation'; overall = 'error'; score = $null }
        $result = Get-DrillRegression -History (New-History -Score @(90, 90, 90, 90, 90)) -Current $current
        $result.State | Should -BeExactly 'regressed'
        $result.Reason | Should -BeExactly 'verdict-drop'
        $result.Current | Should -BeNullOrEmpty
    }

    It 'is regressed when pass becomes <Word> at an unchanged score' -ForEach @(@{ Word = 'partial' }, @{ Word = 'fail' }, @{ Word = 'error' }) {
        $result = Get-DrillRegression -History (New-History -Score @(90, 90, 90, 90, 90)) -Current (New-Current -Score 90 -Overall $Word)
        $result.State | Should -BeExactly 'regressed'
        $result.Reason | Should -BeExactly 'verdict-drop'
        $result.Overall | Should -BeExactly $Word
        $result.BaselineOverall | Should -BeExactly 'pass'
        $result.Drop | Should -Be 0
    }

    It 'is regressed with both bases when the score falls and the verdict falls from pass' {
        $result = Get-DrillRegression -History (New-History -Score @(90, 90, 90, 90, 90)) -Current (New-Current -Score 70 -Overall 'fail')
        $result.State | Should -BeExactly 'regressed'
        $result.Reason | Should -BeExactly 'score-and-verdict-drop'
    }

    It 'is stable when pass stays pass at a better score' {
        $result = Get-DrillRegression -History (New-History -Score @(70, 70, 70, 70, 70)) -Current (New-Current -Score 95)
        $result.State | Should -BeExactly 'stable'
        $result.Drop | Should -Be -25
    }

    It 'does not count a verdict that was never pass: partial at the baseline and fail now is stable at an unchanged score' {
        $result = Get-DrillRegression -History (New-History -Score @(60, 60, 60, 60, 60) -Overall @('partial', 'partial', 'partial', 'partial', 'partial')) -Current (New-Current -Score 60 -Overall 'fail')
        $result.BaselineOverall | Should -BeExactly 'partial'
        $result.State | Should -BeExactly 'stable'
    }

    It 'orders the verdicts pass above partial above fail above error: the median of fail, partial, pass is partial' {
        $result = Get-DrillRegression -History (New-History -Score @(50, 50, 50) -Overall @('fail', 'partial', 'pass')) -Current (New-Current -Score 50 -Overall 'pass')
        $result.BaselineOverall | Should -BeExactly 'partial'
    }

    It 'takes the lower median of the verdicts: pass, pass, partial, partial give partial, and error, error, fail, fail give error' {
        (Get-DrillRegression -History (New-History -Score @(50, 50, 50, 50) -Overall @('pass', 'pass', 'partial', 'partial')) -Current (New-Current -Score 50)).BaselineOverall | Should -BeExactly 'partial'
        (Get-DrillRegression -History (New-History -Score @(50, 50, 50, 50) -Overall @('error', 'error', 'fail', 'fail')) -Current (New-Current -Score 50)).BaselineOverall | Should -BeExactly 'error'
    }

    It 'is unknown when the current verdict is <Case>' -ForEach $script:BadVerdictRow {
        $result = Get-DrillRegression -History (New-History -Score @(90, 90, 90)) -Current (New-Current -Score 50 -Overall $Word)
        $result.State | Should -BeExactly 'unknown'
        $result.Reason | Should -BeExactly 'overall-missing'
    }

    It 'does not count an earlier drill whose verdict is <Case>' -ForEach $script:BadVerdictRow {
        $history = [object[]]@((New-History -Score @(90, 90, 90)) + (New-Drill -Index 3 -Score 90 -Overall $Word -Day 50))
        (Get-DrillRegression -History $history -Current (New-Current -Score 90)).HistoryCount | Should -Be 3
    }

    It 'checks the verdict of the current drill before it looks at the score' {
        $current = [pscustomobject]@{ runId = 'dr-20261201-ffffffff'; scheduleId = 'weekly-validation' }
        $result = Get-DrillRegression -History (New-History -Score @(90, 90, 90)) -Current $current
        $result.State | Should -BeExactly 'unknown'
        $result.Reason | Should -BeExactly 'overall-missing'
    }

    It 'puts insufficient-history before a missing score: two earlier drills and no score' {
        $current = [pscustomobject]@{ runId = 'dr-20261201-ffffffff'; scheduleId = 'weekly-validation'; overall = 'pass' }
        $result = Get-DrillRegression -History (New-History -Score @(90, 90)) -Current $current
        $result.State | Should -BeExactly 'insufficient-history'
    }

    It 'counts only the drills of the schedule of the current drill' {
        $history = [object[]]@((New-History -Score @(90, 90)) + (New-Drill -Index 3 -Score 10 -Schedule 'nightly-smoke' -Day 3) + (New-Drill -Index 4 -Score 10 -Schedule 'nightly-smoke' -Day 4))
        $result = Get-DrillRegression -History $history -Current (New-Current -Score 90)
        $result.State | Should -BeExactly 'insufficient-history'
        $result.HistoryCount | Should -Be 2
    }

    It 'does not count a drill that names no schedule when the current drill names one' {
        $history = [object[]]@((New-History -Score @(90, 90)) + [pscustomobject]@{ runId = (Get-TestRunId 7); overall = 'pass'; score = 90; completedUtc = $script:BaseTime.AddDays(40) })
        (Get-DrillRegression -History $history -Current (New-Current -Score 90)).HistoryCount | Should -Be 2
    }

    It 'compares the schedule ordinally: another letter case is another schedule' {
        $history = New-History -Score @(90, 90, 90) -Schedule 'Weekly-Validation'
        (Get-DrillRegression -History $history -Current (New-Current -Score 90)).HistoryCount | Should -Be 0
    }

    It 'counts every drill when the current drill names no schedule' {
        $current = [pscustomobject]@{ runId = 'dr-20261201-ffffffff'; overall = 'pass'; score = 90 }
        $history = [object[]]@((New-History -Score @(90, 90)) + (New-Drill -Index 3 -Score 90 -Schedule 'nightly-smoke' -Day 3))
        (Get-DrillRegression -History $history -Current $current).HistoryCount | Should -Be 3
    }

    It 'does not count the current run itself, which may already be in the log' {
        $history = [object[]]@((New-History -Score @(90, 90)) + (New-Drill -Index 3 -Score 100 -Day 90))
        $self = New-Current -Score 90 -RunId (Get-TestRunId 3)
        $result = Get-DrillRegression -History $history -Current $self
        $result.HistoryCount | Should -Be 2
        $result.State | Should -BeExactly 'insufficient-history'
    }

    It 'does not count an earlier drill with no numeric score, an unreadable time or a score outside 0 to 100' {
        $good = New-History -Score @(90, 90, 90)
        $bad = @(
            (New-Drill -Index 11 -Score $null)
            (New-Drill -Index 12 -Score '90')
            (New-Drill -Index 13 -Score 101)
            (New-Drill -Index 14 -Score -1)
            (New-Drill -Index 15 -Completed '')
            (New-Drill -Index 16 -Completed '2026-10-20T02:00:00+00:00')
            (New-Drill -Index 17 -Completed '2026-10-20T02:00:00.5Z')
            (New-Drill -Index 18 -Completed ([datetime]::new(2026, 10, 20, 2, 0, 0, [System.DateTimeKind]::Local)))
            (New-Drill -Index 19 -Completed '2026-02-30T02:00:00Z')
            [pscustomobject]@{ runId = (Get-TestRunId 20); scheduleId = 'weekly-validation'; overall = 'pass'; completedUtc = $script:BaseTime.AddDays(60) }
            $null
        )
        $result = Get-DrillRegression -History ([object[]]($good + $bad)) -Current (New-Current -Score 90)
        $result.HistoryCount | Should -Be 3
    }

    It 'reads the completion time as the text yyyy-MM-ddTHH:mm:ssZ and as a DateTime of kind Utc' {
        $history = [object[]]@(
            (New-Drill -Index 1 -Score 90 -Completed '2026-10-01T02:00:00Z')
            (New-Drill -Index 2 -Score 90 -Completed $script:BaseTime.AddDays(1))
            (New-Drill -Index 3 -Score 90 -Completed '2026-10-03T02:00:00Z')
        )
        (Get-DrillRegression -History $history -Current (New-Current -Score 90)).HistoryCount | Should -Be 3
    }

    It 'orders by the completion time of a drill that arrived as text in the other form' {
        $history = [object[]]@(
            (New-Drill -Index 1 -Score 10 -Completed '2026-10-01T02:00:00Z')
            (New-Drill -Index 2 -Score 90 -Completed $script:BaseTime.AddDays(2))
            (New-Drill -Index 3 -Score 90 -Completed '2026-10-04T02:00:00Z')
            (New-Drill -Index 4 -Score 90 -Completed $script:BaseTime.AddDays(4))
            (New-Drill -Index 5 -Score 90 -Completed '2026-10-06T02:00:00Z')
            (New-Drill -Index 6 -Score 90 -Completed $script:BaseTime.AddDays(6))
        )
        (Get-DrillRegression -History $history -Current (New-Current -Score 80)).Baseline | Should -Be 90
    }

    It 'accepts a history that is null, empty, one drill, two drills and a list inside a list, and never throws' {
        (Get-DrillRegression -History $null -Current (New-Current)).State | Should -BeExactly 'insufficient-history'
        (Get-DrillRegression -History @() -Current (New-Current)).State | Should -BeExactly 'insufficient-history'
        (Get-DrillRegression -History (New-Drill -Index 1) -Current (New-Current)).HistoryCount | Should -Be 1
        (Get-DrillRegression -History @((New-Drill -Index 1), (New-Drill -Index 2)) -Current (New-Current)).HistoryCount | Should -Be 2
        $nested = [object[]]@(, @((New-Drill -Index 1), (New-Drill -Index 2), (New-Drill -Index 3)))
        (Get-DrillRegression -History $nested -Current (New-Current)).HistoryCount | Should -Be 0
    }

    It 'accepts a current drill that is a hashtable and a history of hashtables' {
        $history = [object[]]@(1..3 | ForEach-Object { @{ runId = (Get-TestRunId $_); scheduleId = 'weekly-validation'; overall = 'pass'; score = 90; completedUtc = $script:BaseTime.AddDays($_) } })
        $current = @{ runId = 'dr-20261201-ffffffff'; scheduleId = 'weekly-validation'; overall = 'pass'; score = 75 }
        $result = Get-DrillRegression -History $history -Current $current
        $result.State | Should -BeExactly 'regressed'
        $result.RunId | Should -BeExactly 'dr-20261201-ffffffff'
        $result.ScheduleId | Should -BeExactly 'weekly-validation'
    }

    It 'is unknown for a current drill that is no object: a text and a number' -ForEach @(@{ Value = 'text' }, @{ Value = 5 }) {
        $result = Get-DrillRegression -History (New-History -Score @(90, 90, 90)) -Current $Value
        $result.State | Should -BeExactly 'unknown'
        $result.Reason | Should -BeExactly 'current-missing'
    }

    It 'gives the same answer under tr-TR and en-US (no culture decides a verdict word or an order)' {
        $history = New-History -Score @(60, 90, 90, 90, 90, 100, 100)
        $first = Invoke-WithCulture -Name 'tr-TR' -Script { Get-DrillRegression -History $history -Current (New-Current -Score 79) } | ConvertTo-Json -Compress
        $second = Invoke-WithCulture -Name 'en-US' -Script { Get-DrillRegression -History $history -Current (New-Current -Score 79) } | ConvertTo-Json -Compress
        $first | Should -BeExactly $second
    }

    It 'does not change its inputs' {
        $history = New-History -Score @(90, 88, 92, 85, 87.5, 70)
        $before = ConvertTo-Json -InputObject $history -Depth 5 -Compress
        $current = New-Current -Score 50
        $currentBefore = ConvertTo-Json -InputObject $current -Depth 5 -Compress
        $null = Get-DrillRegression -History $history -Current $current
        (ConvertTo-Json -InputObject $history -Depth 5 -Compress) | Should -BeExactly $before
        (ConvertTo-Json -InputObject $current -Depth 5 -Compress) | Should -BeExactly $currentBefore
    }

    It 'reads the history of the committed fixture: seven drills of the schedule, one of another, the newest five give 88' {
        $fixture = Read-Fixture -Name 'drill-history.json'
        $fixture.history.Count | Should -Be 8
        $result = Get-DrillRegression -History $fixture.history -Current (New-Current -Score 78 -RunId 'dr-20261108-99999999')
        $result.HistoryCount | Should -Be 7
        $result.Baseline | Should -Be 88
        $result.State | Should -BeExactly 'regressed'
        (Get-DrillRegression -History $fixture.history -Current (New-Current -Score 78.25 -RunId 'dr-20261108-99999999')).State | Should -BeExactly 'stable'
    }
}

BeforeDiscovery {
    $script:BlankRow = @(@{ Text = '' }, @{ Text = ' ' }, @{ Text = "`t" })
    $script:AcceptedRow = @(@{ Text = '1'; Expected = 1 }, @{ Text = '10'; Expected = 10 }, @{ Text = '15'; Expected = 15 }, @{ Text = '99'; Expected = 99 }, @{ Text = '100'; Expected = 100 }, @{ Text = '007'; Expected = 7 })
    $script:RefusedRow = @(
        @{ Text = '0' }, @{ Text = '101' }, @{ Text = '-5' }, @{ Text = '+5' }, @{ Text = '1.5' }, @{ Text = 'ten' }, @{ Text = ' 7' }, @{ Text = '7 ' },
        @{ Text = '1e1' }, @{ Text = '1,0' }, @{ Text = '99999999999' }, @{ Text = ([string][char]0xFF11 + [char]0xFF10) }
    )
}

Describe 'Get-DrillRegressionBound: the job parameter regressionPoints as FORGE_REGRESSION_POINTS (the default is 10, a whole number from 1 to 100 otherwise)' {
    BeforeAll {
        $script:SavedPoints = [System.Environment]::GetEnvironmentVariable('FORGE_REGRESSION_POINTS')
        $script:RefusalMessage = $null
        try { $null = Get-DrillRegressionBound -Value 'x' } catch { $script:RefusalMessage = $_.Exception.Message }
    }
    BeforeEach { [System.Environment]::SetEnvironmentVariable('FORGE_REGRESSION_POINTS', [NullString]::Value) }
    AfterAll {
        if ($null -eq $script:SavedPoints) { [System.Environment]::SetEnvironmentVariable('FORGE_REGRESSION_POINTS', [NullString]::Value) }
        else { [System.Environment]::SetEnvironmentVariable('FORGE_REGRESSION_POINTS', $script:SavedPoints) }
        [System.Environment]::GetEnvironmentVariables().Contains('FORGE_REGRESSION_POINTS') | Should -Be ($null -ne $script:SavedPoints) -Because 'the variable is given back as it was: removed when it was not set, never left empty'
    }

    It 'is 10 when the variable is not set' {
        [System.Environment]::GetEnvironmentVariables().Contains('FORGE_REGRESSION_POINTS') | Should -BeFalse -Because 'not set is not set to an empty text: a plain $null reaches SetEnvironmentVariable as an empty string and leaves the variable defined'
        Get-DrillRegressionBound | Should -Be 10
        Get-DrillRegressionBound | Should -BeOfType ([int])
    }

    It 'is 10 for a value that is empty or blank (<Text>)' -ForEach $script:BlankRow {
        Get-DrillRegressionBound -Value $Text | Should -Be 10
    }

    It 'reads the variable FORGE_REGRESSION_POINTS when no value is given' {
        [System.Environment]::SetEnvironmentVariable('FORGE_REGRESSION_POINTS', '15')
        Get-DrillRegressionBound | Should -Be 15
        Get-DrillRegressionBound -Value '20' | Should -Be 20
    }

    It 'takes the whole number <Text> as <Expected>' -ForEach $script:AcceptedRow {
        Get-DrillRegressionBound -Value $Text | Should -Be $Expected
    }

    It 'refuses <Text> with an ArgumentOutOfRangeException whose message is the same for every value, so it never repeats one' -ForEach $script:RefusedRow {
        $failure = $null
        try { $null = Get-DrillRegressionBound -Value $Text } catch { $failure = $_.Exception }
        $failure | Should -BeOfType ([System.ArgumentOutOfRangeException])
        $failure.Message | Should -BeExactly $script:RefusalMessage
    }

    It 'says what is wrong when it refuses: the variable, the whole numbers from 1 to 100 and the digits' {
        $script:RefusalMessage | Should -BeLike 'FORGE_REGRESSION_POINTS must be a whole number from 1 to 100, written with digits only.*'
    }

    It 'refuses a bad variable the same way' {
        [System.Environment]::SetEnvironmentVariable('FORGE_REGRESSION_POINTS', '0')
        { Get-DrillRegressionBound } | Should -Throw -ExceptionType ([System.ArgumentOutOfRangeException])
    }

    It 'has the same bounds as Get-DrillRegression -Points: 1 and 100 pass both, 0 and 101 fail both' {
        foreach ($edge in 1, 100) {
            $points = Get-DrillRegressionBound -Value ([string]$edge)
            (Get-DrillRegression -History @() -Current $null -Points $points).Points | Should -Be $edge
        }
        foreach ($edge in 0, 101) {
            { Get-DrillRegressionBound -Value ([string]$edge) } | Should -Throw
            { Get-DrillRegression -History @() -Current $null -Points $edge } | Should -Throw
        }
    }

    It 'gives the default that Get-DrillRegression has when -Points is left out' {
        (Get-DrillRegression -History @() -Current $null).Points | Should -Be (Get-DrillRegressionBound)
    }
}

Describe 'Write-DrillRegression: the drill.regressed event' {
    BeforeEach {
        $script:Lines = [System.Collections.Generic.List[string]]::new()
        $script:Sink = { param($line) $script:Lines.Add($line) }
    }

    It 'writes one line for a regressed drill: the schema, the type, the severity, then the members, valid against the event schema' {
        $regression = Get-DrillRegression -History (New-History -Score @(88, 88, 88, 88, 88)) -Current (New-Current -Score 71 -RunId 'dr-20261025-62a956fd')
        $regression.State | Should -BeExactly 'regressed'
        $written = @(Write-DrillRegression -Regression $regression -Sink $script:Sink)
        $written.Count | Should -Be 0
        $script:Lines.Count | Should -Be 1
        $line = $script:Lines[0]
        $line | Should -Not -Match '[\r\n]'
        [System.Text.Encoding]::UTF8.GetByteCount($line) | Should -BeLessThan 2048
        $line | Should -BeLike ('{0}*' -f (Get-LifecycleEventMarker))
        (Test-Json -Json $line -Schema $script:EventSchemaText -ErrorAction SilentlyContinue) | Should -BeTrue
        $written = ConvertFrom-Json -InputObject $line
        ($written.PSObject.Properties.Name | Select-Object -First 3) -join ',' | Should -BeExactly 'schema,type,severity'
        $written.type | Should -BeExactly 'drill.regressed'
        $written.severity | Should -BeExactly 'warning'
        $written.runId | Should -BeExactly 'dr-20261025-62a956fd'
        $written.scheduleId | Should -BeExactly 'weekly-validation'
        $written.baseline | Should -Be 88
        $written.current | Should -Be 71
        $written.drop | Should -Be 17
        $written.points | Should -Be 10
        $written.baselineOverall | Should -BeExactly 'pass'
        $written.overall | Should -BeExactly 'pass'
        $written.basis | Should -BeExactly 'score'
    }

    It 'writes only members that Get-DrillRegressionEventMember lists, plus the run id and the schedule id' {
        $regression = Get-DrillRegression -History (New-History -Score @(88, 88, 88)) -Current (New-Current -Score 50 -Overall 'fail' -RunId 'dr-20261025-62a956fd')
        Write-DrillRegression -Regression $regression -Sink $script:Sink
        $written = ConvertFrom-Json -InputObject $script:Lines[0]
        $allowed = @('schema', 'type', 'severity', 'runId', 'scheduleId') + @(Get-DrillRegressionEventMember)
        @($written.PSObject.Properties.Name | Where-Object { $_ -cnotin $allowed }) | Should -BeNullOrEmpty
        $written.basis | Should -BeExactly 'both'
    }

    It 'pins the extension members in one list, each a valid member name that is not an envelope member' {
        $names = @(Get-DrillRegressionEventMember)
        $names -join ',' | Should -BeExactly 'baseline,current,drop,points,baselineOverall,overall,basis'
        foreach ($name in $names) {
            $name | Should -MatchExactly '^[a-z][A-Za-z0-9]{0,39}$'
            $name | Should -Not -BeIn @('schema', 'type', 'severity', 'runId', 'scheduleId')
        }
    }

    It 'writes the basis verdict without a current score and a drop when the score is missing' {
        $current = [pscustomobject]@{ runId = 'dr-20261025-62a956fd'; scheduleId = 'weekly-validation'; overall = 'error'; score = $null }
        $regression = Get-DrillRegression -History (New-History -Score @(90, 90, 90)) -Current $current
        Write-DrillRegression -Regression $regression -Sink $script:Sink
        $written = ConvertFrom-Json -InputObject $script:Lines[0]
        $written.basis | Should -BeExactly 'verdict'
        $written.PSObject.Properties.Name | Should -Not -Contain 'current'
        $written.PSObject.Properties.Name | Should -Not -Contain 'drop'
        $written.overall | Should -BeExactly 'error'
    }

    It 'writes nothing for <State>' -ForEach @(
        @{ State = 'stable' }
        @{ State = 'insufficient-history' }
        @{ State = 'unknown' }
    ) {
        $regression = switch ($State) {
            'stable' { Get-DrillRegression -History (New-History -Score @(90, 90, 90)) -Current (New-Current -Score 90) }
            'insufficient-history' { Get-DrillRegression -History @() -Current (New-Current -Score 10) }
            'unknown' { Get-DrillRegression -History (New-History -Score @(90, 90, 90)) -Current ([pscustomobject]@{ runId = 'dr-20261201-ffffffff'; overall = 'pass' }) }
        }
        $regression.State | Should -BeExactly $State
        $written = @(Write-DrillRegression -Regression $regression -Sink $script:Sink)
        $written.Count | Should -Be 0
        $script:Lines.Count | Should -Be 0
    }

    It 'writes nothing for a value that is no regression: null, a text, a word of another state' -ForEach @(@{ Value = 'regressed' }, @{ Value = 5 }) {
        Write-DrillRegression -Regression $Value -Sink $script:Sink
        Write-DrillRegression -Regression $null -Sink $script:Sink
        $script:Lines.Count | Should -Be 0
    }

    It 'refuses a regressed result whose run id the event schema refuses, and writes nothing' {
        $regression = Get-DrillRegression -History (New-History -Score @(90, 90, 90)) -Current (New-Current -Score 50 -RunId 'not-a-run-id')
        $regression.State | Should -BeExactly 'regressed'
        $refusal = Get-Refusal -Script { Write-DrillRegression -Regression $regression -Sink $script:Sink }
        $refusal.Refused | Should -BeTrue
        $refusal.Id | Should -Match 'LifecycleEventInvalid'
        $script:Lines.Count | Should -Be 0
    }

    It 'writes the case of a state word exactly: a result whose State is another letter case writes nothing' {
        $regression = Get-DrillRegression -History (New-History -Score @(90, 90, 90)) -Current (New-Current -Score 50)
        $regression.State = 'Regressed'
        Write-DrillRegression -Regression $regression -Sink $script:Sink
        $script:Lines.Count | Should -Be 0
    }
}

BeforeDiscovery {
    $script:RuleRow = @(
        @{ Name = 'forge-drill-failed' }
        @{ Name = 'forge-drill-regressed' }
        @{ Name = 'forge-sweep-leftover' }
        @{ Name = 'forge-schedule-skipped' }
        @{ Name = 'forge-scheduler-silent' }
    )
    # What useAadAuth holds when a webhook receiver is not a secure one: anything but the boolean true.
    $script:AadRow = @(
        @{ Case = 'absent'; Has = $false; Value = 0 }
        @{ Case = 'false'; Has = $true; Value = $false }
        @{ Case = 'null'; Has = $true; Value = '<null>' }
        @{ Case = 'the text true'; Has = $true; Value = 'true' }
        @{ Case = 'the number 1'; Has = $true; Value = 1 }
        @{ Case = 'the text True'; Has = $true; Value = 'True' }
        @{ Case = 'an empty text'; Has = $true; Value = '' }
    )
    # What a rule holds when it lists no action group.
    $script:NoGroupRow = @(
        @{ Case = 'no actions member'; Kind = 'no-actions' }
        @{ Case = 'no actionGroups member'; Kind = 'no-list' }
        @{ Case = 'a null actionGroups'; Kind = 'null-list' }
        @{ Case = 'an empty actionGroups list'; Kind = 'empty-list' }
        @{ Case = 'a list of empty texts'; Kind = 'empty-texts' }
        @{ Case = 'a list of things that are no id'; Kind = 'numbers' }
    )
    # The id of a check and a word that its fix must hold.
    $script:FixRow = @(
        @{ Id = 'rule-missing'; Word = 'notifications.bicep' }
        @{ Id = 'rule-disabled'; Word = 'Enable the alert rule' }
        @{ Id = 'rule-without-action-group'; Word = 'action group' }
        @{ Id = 'action-group-not-listed'; Word = 'Reader' }
        @{ Id = 'action-group-disabled'; Word = 'Enable the action group' }
        @{ Id = 'itsm-receiver'; Word = 'secure webhook' }
        @{ Id = 'webhook-without-aad'; Word = 'useAadAuth true' }
        @{ Id = 'no-receiver'; Word = 'Logic App receiver' }
    )
    $script:ItsmNameRow = @(
        @{ Name = 'itsmReceivers' }
        @{ Name = 'ItsmReceivers' }
        @{ Name = 'ITSMRECEIVERS' }
    )
}

Describe 'Test-NotificationWiring: the notification path of the five Forge alert rules (listings documented from Learn or synthetic; none was ever observed)' {
    BeforeAll {
        function Get-Good {
            [pscustomobject]@{ ActionGroup = (Copy-Deep -Value (Read-Fixture -Name 'action-groups-good.json').value); Rule = (Copy-Deep -Value (Read-Fixture -Name 'scheduled-query-rules-good.json').value) }
        }
        function Get-CheckId {
            param([Parameter(Mandatory)][object]$Result)
            $ids = [System.Collections.Generic.List[string]]::new()
            foreach ($check in $Result.Check) { $ids.Add($check.Id) }
            , $ids.ToArray()
        }
        function Get-GroupProperty {
            param([Parameter(Mandatory)][object]$Good)
            $Good.ActionGroup[0].properties
        }
        function Remove-Member {
            [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
            param([Parameter(Mandatory)][object]$Object, [Parameter(Mandatory)][string]$Name)
            $Object.PSObject.Properties.Remove($Name)
        }
    }

    It 'passes the committed good listing: five healthy rules, one action group, two receivers and no check' {
        $good = Get-Good
        $result = Test-NotificationWiring -ActionGroup $good.ActionGroup -Rule $good.Rule
        $result.Outcome | Should -BeExactly 'pass'
        @($result.Check).Count | Should -Be 0
        $result.ReceiverCount | Should -Be 2
        $result.ActionGroupCount | Should -Be 1
        $result.LegacyConnector | Should -BeFalse
        @($result.Rule).Count | Should -Be 5
        @($result.Rule | Where-Object { $_.Found -and $_.Healthy }).Count | Should -Be 5
        ($result.Rule | ForEach-Object { $_.Name }) -join ',' | Should -BeExactly ((Get-NotificationRuleName) -join ',')
    }

    It 'returns one object with the members that a caller reads' {
        $good = Get-Good
        $answer = @(Test-NotificationWiring -ActionGroup $good.ActionGroup -Rule $good.Rule)
        $answer.Count | Should -Be 1
        ($answer[0].PSObject.Properties.Name -join ',') | Should -BeExactly 'Outcome,Check,Rule,ReceiverCount,ActionGroupCount,LegacyConnector'
    }

    It 'passes a Logic App receiver alone (a Teams post), and a secure webhook receiver alone' {
        $good = Get-Good
        Remove-Member -Object (Get-GroupProperty -Good $good) -Name 'webhookReceivers'
        $logic = Test-NotificationWiring -ActionGroup $good.ActionGroup -Rule $good.Rule
        $logic.Outcome | Should -BeExactly 'pass'
        $logic.ReceiverCount | Should -Be 1

        $good = Get-Good
        Remove-Member -Object (Get-GroupProperty -Good $good) -Name 'logicAppReceivers'
        $secure = Test-NotificationWiring -ActionGroup $good.ActionGroup -Rule $good.Rule
        $secure.Outcome | Should -BeExactly 'pass'
        $secure.ReceiverCount | Should -Be 1
    }

    It 'fails the committed ITSM listing: the legacy connector is a failure, and only that one check is raised' {
        $groups = Read-Fixture -Name 'action-groups-itsm.json'
        $rules = Read-Fixture -Name 'scheduled-query-rules-good.json'
        $result = Test-NotificationWiring -ActionGroup $groups.value -Rule $rules.value
        $result.Outcome | Should -BeExactly 'fail'
        $result.LegacyConnector | Should -BeTrue
        $result.ReceiverCount | Should -Be 2
        (Get-CheckId -Result $result) -join ',' | Should -BeExactly 'itsm-receiver'
        $result.Check[0].Outcome | Should -BeExactly 'fail'
        $result.Check[0].Problem | Should -Match 'ITSM receiver, the legacy connector \(Microsoft is deprecating its support for ServiceNow\)'
        @($result.Check[0].Rule).Count | Should -Be 5
        @($result.Rule | Where-Object { $_.Healthy }).Count | Should -Be 0
    }

    It 'fails an ITSM receiver list that is written as <Name>' -ForEach $script:ItsmNameRow {
        $good = Get-Good
        $properties = Get-GroupProperty -Good $good
        Add-Member -InputObject $properties -NotePropertyName $Name -NotePropertyValue @([pscustomobject]@{ name = 'legacy' })
        $result = Test-NotificationWiring -ActionGroup $good.ActionGroup -Rule $good.Rule
        $result.Outcome | Should -BeExactly 'fail'
        (Get-CheckId -Result $result) | Should -Contain 'itsm-receiver'
    }

    It 'fails the committed webhook listing that has no Microsoft Entra authentication, with one check' {
        $groups = Read-Fixture -Name 'action-groups-webhook-without-aad.json'
        $rules = Read-Fixture -Name 'scheduled-query-rules-good.json'
        $result = Test-NotificationWiring -ActionGroup $groups.value -Rule $rules.value
        $result.Outcome | Should -BeExactly 'fail'
        (Get-CheckId -Result $result) -join ',' | Should -BeExactly 'webhook-without-aad'
        $result.ReceiverCount | Should -Be 1
        $result.LegacyConnector | Should -BeFalse
    }

    It 'fails a webhook receiver whose useAadAuth is <Case>' -ForEach $script:AadRow {
        $good = Get-Good
        $webhook = (Get-GroupProperty -Good $good).webhookReceivers[0]
        Remove-Member -Object $webhook -Name 'useAadAuth'
        if ($Has) {
            $value = if ($Value -is [string] -and $Value -ceq '<null>') { $null } else { $Value }
            Add-Member -InputObject $webhook -NotePropertyName 'useAadAuth' -NotePropertyValue $value
        }
        ($webhook.PSObject.Properties.Name -contains 'useAadAuth') | Should -Be $Has
        $result = Test-NotificationWiring -ActionGroup $good.ActionGroup -Rule $good.Rule
        $result.Outcome | Should -BeExactly 'fail'
        (Get-CheckId -Result $result) -join ',' | Should -BeExactly 'webhook-without-aad'
    }

    It 'raises one check for a group that has a secure and a plain webhook, and still fails' {
        $good = Get-Good
        $properties = Get-GroupProperty -Good $good
        $properties.webhookReceivers = @($properties.webhookReceivers[0], [pscustomobject]@{ name = 'plain'; useAadAuth = $false }, [pscustomobject]@{ name = 'plain2' })
        $result = Test-NotificationWiring -ActionGroup $good.ActionGroup -Rule $good.Rule
        $result.Outcome | Should -BeExactly 'fail'
        @($result.Check | Where-Object { $_.Id -ceq 'webhook-without-aad' }).Count | Should -Be 1
        $result.ReceiverCount | Should -Be 4
    }

    It 'warns when no receiver exists: the committed listing, no one will be told' {
        $groups = Read-Fixture -Name 'action-groups-no-receiver.json'
        $rules = Read-Fixture -Name 'scheduled-query-rules-good.json'
        $result = Test-NotificationWiring -ActionGroup $groups.value -Rule $rules.value
        $result.Outcome | Should -BeExactly 'warn'
        (Get-CheckId -Result $result) -join ',' | Should -BeExactly 'no-receiver'
        $result.ReceiverCount | Should -Be 0
        $result.Check[0].Outcome | Should -BeExactly 'warn'
        $result.Check[0].Problem | Should -Match 'no one will be told'
    }

    It 'counts a receiver list of any kind named like Receivers as a receiver, and an empty list as none' {
        $good = Get-Good
        $properties = Get-GroupProperty -Good $good
        Remove-Member -Object $properties -Name 'logicAppReceivers'
        Remove-Member -Object $properties -Name 'webhookReceivers'
        Add-Member -InputObject $properties -NotePropertyName 'eventHubReceivers' -NotePropertyValue @()
        Add-Member -InputObject $properties -NotePropertyName 'azureFunctionReceivers' -NotePropertyValue $null
        $empty = Test-NotificationWiring -ActionGroup $good.ActionGroup -Rule $good.Rule
        $empty.Outcome | Should -BeExactly 'warn'
        $empty.ReceiverCount | Should -Be 0
        $properties.eventHubReceivers = @([pscustomobject]@{ name = 'hub' })
        $one = Test-NotificationWiring -ActionGroup $good.ActionGroup -Rule $good.Rule
        $one.Outcome | Should -BeExactly 'pass'
        $one.ReceiverCount | Should -Be 1
    }

    It 'warns for an action group that has no properties at all' {
        $good = Get-Good
        Remove-Member -Object $good.ActionGroup[0] -Name 'properties'
        $result = Test-NotificationWiring -ActionGroup $good.ActionGroup -Rule $good.Rule
        $result.Outcome | Should -BeExactly 'warn'
        (Get-CheckId -Result $result) -join ',' | Should -BeExactly 'no-receiver'
    }

    It 'fails a rule that lists no action group (<Case>) and leaves the other four healthy' -ForEach $script:NoGroupRow {
        $good = Get-Good
        $rule = $good.Rule[2]
        $rule.name | Should -BeExactly 'forge-sweep-leftover'
        switch ($Kind) {
            'no-actions' { Remove-Member -Object $rule.properties -Name 'actions' }
            'no-list' { Remove-Member -Object $rule.properties.actions -Name 'actionGroups' }
            'null-list' { $rule.properties.actions.actionGroups = $null }
            'empty-list' { $rule.properties.actions.actionGroups = @() }
            'empty-texts' { $rule.properties.actions.actionGroups = @('', '') }
            'numbers' { $rule.properties.actions.actionGroups = @(1, 2) }
        }
        $result = Test-NotificationWiring -ActionGroup $good.ActionGroup -Rule $good.Rule
        $result.Outcome | Should -BeExactly 'fail'
        (Get-CheckId -Result $result) -join ',' | Should -BeExactly 'rule-without-action-group'
        $result.Check[0].Rule -join ',' | Should -BeExactly 'forge-sweep-leftover'
        $result.Check[0].Message | Should -Match 'forge-sweep-leftover'
        @($result.Rule | Where-Object { $_.Healthy }).Count | Should -Be 4
        @($result.Rule | Where-Object { -not $_.Healthy } | ForEach-Object { $_.Name }) -join ',' | Should -BeExactly 'forge-sweep-leftover'
    }

    It 'fails the committed listing with a rule that has no action group' {
        $groups = Read-Fixture -Name 'action-groups-good.json'
        $rules = Read-Fixture -Name 'scheduled-query-rules-no-action-group.json'
        $result = Test-NotificationWiring -ActionGroup $groups.value -Rule $rules.value
        $result.Outcome | Should -BeExactly 'fail'
        (Get-CheckId -Result $result) -join ',' | Should -BeExactly 'rule-without-action-group'
    }

    It 'fails for the rule <Name> that is not deployed, and for it only' -ForEach $script:RuleRow {
        $good = Get-Good
        $good.Rule = @($good.Rule | Where-Object { $_.name -cne $Name })
        $good.Rule.Count | Should -Be 4
        $result = Test-NotificationWiring -ActionGroup $good.ActionGroup -Rule $good.Rule
        $result.Outcome | Should -BeExactly 'fail'
        (Get-CheckId -Result $result) -join ',' | Should -BeExactly 'rule-missing'
        $result.Check[0].Rule -join ',' | Should -BeExactly $Name
        $row = @($result.Rule | Where-Object { $_.Name -ceq $Name })
        $row.Count | Should -Be 1
        $row[0].Found | Should -BeFalse
        $row[0].Healthy | Should -BeFalse
    }

    It 'fails five times and counts no receiver when nothing is deployed: an empty and a null rule listing' -ForEach @(@{ Kind = 'empty' }, @{ Kind = 'null' }) {
        $good = Get-Good
        $rules = if ($Kind -eq 'empty') { @() } else { $null }
        $result = Test-NotificationWiring -ActionGroup $good.ActionGroup -Rule $rules
        $result.Outcome | Should -BeExactly 'fail'
        @($result.Check | Where-Object { $_.Id -ceq 'rule-missing' }).Count | Should -Be 5
        $result.ReceiverCount | Should -Be 0
        $result.ActionGroupCount | Should -Be 0
    }

    It 'finds the rules and the action group without regard to letter case, as Azure compares names and ids' {
        $good = Get-Good
        foreach ($rule in $good.Rule) {
            $rule.name = $rule.name.ToUpperInvariant()
            $rule.properties.actions.actionGroups = @($rule.properties.actions.actionGroups | ForEach-Object { $_.ToUpperInvariant() })
        }
        $result = Test-NotificationWiring -ActionGroup $good.ActionGroup -Rule $good.Rule
        $result.Outcome | Should -BeExactly 'pass'
        $result.ReceiverCount | Should -Be 2
    }

    It 'does not look at an action group that no Forge rule lists, even one with an ITSM receiver' {
        $good = Get-Good
        $other = Copy-Deep -Value $good.ActionGroup[0]
        $other.id = $other.id + '-other'
        $other.name = 'ag-other'
        Add-Member -InputObject $other.properties -NotePropertyName 'itsmReceivers' -NotePropertyValue @([pscustomobject]@{ name = 'legacy' })
        $result = Test-NotificationWiring -ActionGroup @($good.ActionGroup[0], $other) -Rule $good.Rule
        $result.Outcome | Should -BeExactly 'pass'
        $result.LegacyConnector | Should -BeFalse
        $result.ActionGroupCount | Should -Be 1
    }

    It 'counts an action group that five rules list once' {
        $good = Get-Good
        (Test-NotificationWiring -ActionGroup $good.ActionGroup -Rule $good.Rule).ActionGroupCount | Should -Be 1
    }

    It 'warns for a disabled rule, a disabled action group and an action group that the listing does not show' {
        $good = Get-Good
        $good.Rule[0].properties.enabled = $false
        $disabledRule = Test-NotificationWiring -ActionGroup $good.ActionGroup -Rule $good.Rule
        $disabledRule.Outcome | Should -BeExactly 'warn'
        (Get-CheckId -Result $disabledRule) -join ',' | Should -BeExactly 'rule-disabled'
        $disabledRule.Check[0].Rule -join ',' | Should -BeExactly 'forge-drill-failed'
        @($disabledRule.Rule | Where-Object { $_.Healthy }).Count | Should -Be 4

        $good = Get-Good
        (Get-GroupProperty -Good $good).enabled = $false
        $disabledGroup = Test-NotificationWiring -ActionGroup $good.ActionGroup -Rule $good.Rule
        $disabledGroup.Outcome | Should -BeExactly 'warn'
        (Get-CheckId -Result $disabledGroup) -join ',' | Should -BeExactly 'action-group-disabled'
        @($disabledGroup.Rule | Where-Object { $_.Healthy }).Count | Should -Be 0

        $good = Get-Good
        $good.Rule[4].properties.actions.actionGroups = @($good.Rule[4].properties.actions.actionGroups[0] + '-gone')
        $unlisted = Test-NotificationWiring -ActionGroup $good.ActionGroup -Rule $good.Rule
        $unlisted.Outcome | Should -BeExactly 'warn'
        (Get-CheckId -Result $unlisted) -join ',' | Should -BeExactly 'action-group-not-listed'
        $unlisted.Check[0].Rule -join ',' | Should -BeExactly 'forge-scheduler-silent'
    }

    It 'does not call a rule disabled when the enabled flag is absent or is not a boolean' {
        $good = Get-Good
        Remove-Member -Object $good.Rule[0].properties -Name 'enabled'
        $good.Rule[1].properties.enabled = 'false'
        (Test-NotificationWiring -ActionGroup $good.ActionGroup -Rule $good.Rule).Outcome | Should -BeExactly 'pass'
    }

    It 'puts a failure above a warning in the outcome' {
        $good = Get-Good
        $good.Rule[0].properties.enabled = $false
        $good.Rule[2].properties.actions.actionGroups = @()
        $result = Test-NotificationWiring -ActionGroup $good.ActionGroup -Rule $good.Rule
        @($result.Check | Where-Object { $_.Outcome -ceq 'warn' }).Count | Should -BeGreaterThan 0
        $result.Outcome | Should -BeExactly 'fail'
    }

    It 'accepts the list answers themselves, the items, one item as a single object, and null' {
        $good = Get-Good
        $answers = Test-NotificationWiring -ActionGroup (Read-Fixture -Name 'action-groups-good.json') -Rule (Read-Fixture -Name 'scheduled-query-rules-good.json')
        $answers.Outcome | Should -BeExactly 'pass'
        $single = Test-NotificationWiring -ActionGroup $good.ActionGroup[0] -Rule $good.Rule
        $single.Outcome | Should -BeExactly 'pass'
        $none = Test-NotificationWiring -ActionGroup $null -Rule $null
        $none.Outcome | Should -BeExactly 'fail'
        @($none.Check).Count | Should -Be 5
        $two = Test-NotificationWiring -ActionGroup @() -Rule @()
        $two.ReceiverCount | Should -Be 0
    }

    It 'names the fix in the message of every kind of check: <Id>' -ForEach $script:FixRow {
        $good = Get-Good
        switch ($Id) {
            'rule-missing' { $good.Rule = @($good.Rule | Select-Object -Skip 1) }
            'rule-disabled' { $good.Rule[0].properties.enabled = $false }
            'rule-without-action-group' { $good.Rule[0].properties.actions.actionGroups = @() }
            'action-group-not-listed' { $good.Rule[0].properties.actions.actionGroups = @('/subscriptions/x/other') }
            'action-group-disabled' { (Get-GroupProperty -Good $good).enabled = $false }
            'itsm-receiver' { Add-Member -InputObject (Get-GroupProperty -Good $good) -NotePropertyName 'itsmReceivers' -NotePropertyValue @([pscustomobject]@{ name = 'legacy' }) }
            'webhook-without-aad' { (Get-GroupProperty -Good $good).webhookReceivers[0].useAadAuth = $false }
            'no-receiver' { $properties = Get-GroupProperty -Good $good; Remove-Member -Object $properties -Name 'logicAppReceivers'; Remove-Member -Object $properties -Name 'webhookReceivers' }
        }
        $result = Test-NotificationWiring -ActionGroup $good.ActionGroup -Rule $good.Rule
        $matching = @($result.Check | Where-Object { $_.Id -ceq $Id })
        $matching.Count | Should -BeGreaterThan 0
        foreach ($check in $matching) {
            $check.Message | Should -Match ' Fix: '
            $check.Message | Should -BeExactly ($check.Problem + ' Fix: ' + $check.Fix)
            $check.Fix | Should -Match ([regex]::Escape($Word))
            $check.Problem | Should -Not -BeNullOrEmpty
        }
    }

    It 'never holds a name, an address or a URI of a receiver or of an action group in any output' {
        $good = Get-Good
        $properties = Get-GroupProperty -Good $good
        $good.ActionGroup[0].name = $script:CanaryAddress
        Add-Member -InputObject $properties -NotePropertyName 'emailReceivers' -NotePropertyValue @([pscustomobject]@{ name = $script:CanaryAddress; emailAddress = $script:CanaryAddress; useCommonAlertSchema = $true })
        $properties.webhookReceivers = @([pscustomobject]@{ name = ($script:CanaryUser + '-hook'); serviceUri = $script:CanaryUri; useAadAuth = $false })
        $properties.logicAppReceivers[0].name = ($script:CanaryUser + '-teams')
        Add-Member -InputObject $properties.logicAppReceivers[0] -NotePropertyName 'callbackUrl' -NotePropertyValue $script:CanaryUri
        Add-Member -InputObject $properties -NotePropertyName 'itsmReceivers' -NotePropertyValue @([pscustomobject]@{ name = ($script:CanaryUser + '-itsm'); connectionId = $script:CanaryAddress })
        $good.Rule[0].properties.enabled = $false
        $result = Test-NotificationWiring -ActionGroup $good.ActionGroup -Rule $good.Rule
        @($result.Check).Count | Should -BeGreaterThan 2
        (Get-CheckId -Result $result) | Should -Contain 'webhook-without-aad'
        (Get-CheckId -Result $result) | Should -Contain 'itsm-receiver'
        $json = ConvertTo-Json -InputObject $result -Depth 8
        foreach ($needle in @($script:CanaryAddress, $script:CanaryUser, $script:CanaryHost, $script:CanaryUri, ('hooks' + '.' + $script:CanaryHost), [string][char]64)) {
            $json.IndexOf($needle, [System.StringComparison]::OrdinalIgnoreCase) | Should -BeLessThan 0 -Because "no output may hold '$needle'"
        }
        foreach ($check in $result.Check) {
            $check.Message | Should -Not -Match 'ag-|oncall|example'
        }
    }

    It 'names only the five rules: every rule name in a message is one of the five' {
        $good = Get-Good
        $good.Rule = @()
        $result = Test-NotificationWiring -ActionGroup $good.ActionGroup -Rule $good.Rule
        foreach ($check in $result.Check) {
            @([regex]::Matches($check.Message, 'forge-[a-z-]+') | ForEach-Object { $_.Value }) | ForEach-Object { $_ | Should -BeIn (Get-NotificationRuleName) }
        }
    }

    It 'does not change its inputs' {
        $good = Get-Good
        $before = ConvertTo-Json -InputObject $good -Depth 12 -Compress
        $null = Test-NotificationWiring -ActionGroup $good.ActionGroup -Rule $good.Rule
        (ConvertTo-Json -InputObject $good -Depth 12 -Compress) | Should -BeExactly $before
    }

    It 'gives the same answer under tr-TR and en-US' {
        $good = Get-Good
        $good.Rule[0].name = 'FORGE-DRILL-FAILED'
        $first = Invoke-WithCulture -Name 'tr-TR' -Script { Test-NotificationWiring -ActionGroup $good.ActionGroup -Rule $good.Rule } | ConvertTo-Json -Depth 8 -Compress
        $second = Invoke-WithCulture -Name 'en-US' -Script { Test-NotificationWiring -ActionGroup $good.ActionGroup -Rule $good.Rule } | ConvertTo-Json -Depth 8 -Compress
        $first | Should -BeExactly $second
    }
}

Describe 'Get-NotificationRuleName' {
    It 'lists the five rules, in order' {
        (Get-NotificationRuleName) -join ',' | Should -BeExactly 'forge-drill-failed,forge-drill-regressed,forge-sweep-leftover,forge-schedule-skipped,forge-scheduler-silent'
    }
}

Describe 'Get-NotificationListing: two GET calls at the api-versions of Get-DrillApiVersion' {
    BeforeEach {
        Reset-AzState
        Set-AzListing -ActionGroup (Read-Fixture -Name 'action-groups-good.json') -Rule (Read-Fixture -Name 'scheduled-query-rules-good.json')
        $script:CallContext = New-DrillCallContext -DeadlineUtc ([datetime]::UtcNow.AddMinutes(10)) -SubscriptionId $script:SubscriptionId
    }

    It 'reads the action groups and then the scheduled query rules of the subscription, once each, and nothing else' {
        $listing = Get-NotificationListing -CallContext $script:CallContext
        $script:AzState.Violations.Count | Should -Be 0
        $script:AzState.Calls.Count | Should -Be 2
        $script:AzState.Calls[0].Method | Should -BeExactly 'GET'
        $script:AzState.Calls[0].Url | Should -BeExactly ('/subscriptions/{0}/providers/Microsoft.Insights/actionGroups?api-version={1}' -f $script:SubscriptionId, (Get-DrillApiVersion -Name actionGroups))
        $script:AzState.Calls[1].Method | Should -BeExactly 'GET'
        $script:AzState.Calls[1].Url | Should -BeExactly ('/subscriptions/{0}/providers/Microsoft.Insights/scheduledQueryRules?api-version={1}' -f $script:SubscriptionId, (Get-DrillApiVersion -Name scheduledQueryRules))
        $listing.ActionGroup.Count | Should -Be 1
        $listing.Rule.Count | Should -Be 5
        $listing.Truncated | Should -BeFalse
    }

    It 'sends no body, no header and no uri parameter file, only rest --method get --url' {
        $null = Get-NotificationListing -CallContext $script:CallContext
        foreach ($call in $script:AzState.Calls) {
            $call.Argument | Should -Not -Contain '--body'
            $call.Argument | Should -Not -Contain '--headers'
            $call.Argument | Should -Not -Contain '--uri-parameters'
            $call.Argument[0] | Should -BeExactly 'rest'
        }
    }

    It 'hands the items to the wiring check as they are, and the check passes on them' {
        $listing = Get-NotificationListing -CallContext $script:CallContext
        (Test-NotificationWiring -ActionGroup $listing.ActionGroup -Rule $listing.Rule).Outcome | Should -BeExactly 'pass'
    }

    It 'says Truncated when an answer carries a next link, which the wrapper cannot follow' {
        $answer = Read-Fixture -Name 'action-groups-good.json'
        Add-Member -InputObject $answer -NotePropertyName 'nextLink' -NotePropertyValue '/next?page=2'
        Set-AzListing -ActionGroup $answer -Rule (Read-Fixture -Name 'scheduled-query-rules-good.json')
        (Get-NotificationListing -CallContext $script:CallContext).Truncated | Should -BeTrue
        Set-AzListing -ActionGroup (Read-Fixture -Name 'action-groups-good.json') -Rule ([pscustomobject]@{ value = @(); nextLink = '/more' })
        (Get-NotificationListing -CallContext $script:CallContext).Truncated | Should -BeTrue
    }

    It 'does not say Truncated for an empty next link' {
        $answer = Read-Fixture -Name 'action-groups-good.json'
        Add-Member -InputObject $answer -NotePropertyName 'nextLink' -NotePropertyValue ''
        Set-AzListing -ActionGroup $answer -Rule (Read-Fixture -Name 'scheduled-query-rules-good.json')
        (Get-NotificationListing -CallContext $script:CallContext).Truncated | Should -BeFalse
    }

    It 'returns an empty list for an empty value list, and a list of one for one item' {
        Set-AzListing -ActionGroup ([pscustomobject]@{ value = @() }) -Rule ([pscustomobject]@{ value = @([pscustomobject]@{ name = 'forge-drill-failed' }) })
        $listing = Get-NotificationListing -CallContext $script:CallContext
        $listing.ActionGroup.Count | Should -Be 0
        $listing.Rule.Count | Should -Be 1
        $listing.Rule[0].name | Should -BeExactly 'forge-drill-failed'
    }

    It 'fails for an answer with no value list: <Case>' -ForEach @(@{ Case = 'no value member'; Body = 'none' }, @{ Case = 'a text'; Body = 'text' }, @{ Case = 'an object'; Body = 'object' }) {
        $body = switch ($Body) {
            'none' { [pscustomobject]@{ other = 1 } }
            'text' { [pscustomobject]@{ value = 'x' } }
            'object' { [pscustomobject]@{ value = [pscustomobject]@{ a = 1 } } }
        }
        Set-AzListing -ActionGroup $body -Rule (Read-Fixture -Name 'scheduled-query-rules-good.json')
        $refusal = Get-Refusal -Script { Get-NotificationListing -CallContext $script:CallContext }
        $refusal.Refused | Should -BeTrue
        $refusal.Exception | Should -BeOfType ([System.InvalidOperationException])
    }

    It 'passes the failure of the service through with its status code: <Phrase> is <Status>' -ForEach @(
        @{ Phrase = 'Forbidden'; Status = 403 }, @{ Phrase = 'Unauthorized'; Status = 401 }, @{ Phrase = 'Not Found'; Status = 404 }, @{ Phrase = 'Too Many Requests'; Status = 429 }
    ) {
        $script:AzState.Reply['actionGroups'] = Get-AzFailure -Phrase $Phrase
        $refusal = Get-Refusal -Script { Get-NotificationListing -CallContext $script:CallContext }
        $refusal.Refused | Should -BeTrue
        $refusal.Exception.GetType().Name | Should -BeExactly 'ScanAzRestFailed'
        $refusal.Exception.StatusCode | Should -Be $Status
        $script:AzState.Calls.Count | Should -Be 1
    }

    It 'refuses a call context with no subscription id, before any call' -ForEach @(@{ Subscription = '' }, @{ Subscription = 'not-a-guid' }) {
        $context = [pscustomobject]@{ DeadlineUtc = ([datetime]::UtcNow.AddMinutes(5)); SubscriptionId = $Subscription }
        $refusal = Get-Refusal -Script { Get-NotificationListing -CallContext $context }
        $refusal.Refused | Should -BeTrue
        $refusal.Exception | Should -BeOfType ([System.ArgumentException])
        $script:AzState.Calls.Count | Should -Be 0
    }

    It 'stops at the deadline of the call context, before any call' {
        $late = New-DrillCallContext -DeadlineUtc ([datetime]::UtcNow.AddMinutes(-1)) -SubscriptionId $script:SubscriptionId
        $refusal = Get-Refusal -Script { Get-NotificationListing -CallContext $late }
        $refusal.Refused | Should -BeTrue
        $refusal.Exception.GetType().Name | Should -BeExactly 'ScanDeadlineExceeded'
        $script:AzState.Calls.Count | Should -Be 0
    }

    It 'builds its urls through Get-DrillApiVersion: no api-version literal in the module' {
        { Assert-NoApiVersionLiteral -Path $script:ModulePath -RepoRoot $script:RepoRoot } | Should -Not -Throw
        $text = [System.IO.File]::ReadAllText($script:ModulePath)
        $text | Should -Match 'Get-DrillApiVersion -Name actionGroups'
        $text | Should -Match 'Get-DrillApiVersion -Name scheduledQueryRules'
    }
}

BeforeDiscovery {
    $script:FixtureRow = @(
        @{ File = 'action-groups-good.json' }
        @{ File = 'action-groups-itsm.json' }
        @{ File = 'action-groups-webhook-without-aad.json' }
        @{ File = 'action-groups-no-receiver.json' }
        @{ File = 'scheduled-query-rules-good.json' }
        @{ File = 'scheduled-query-rules-no-action-group.json' }
        @{ File = 'drill-history.json' }
    )
}

Describe 'the fixtures under tests/drill-lifecycle/fixtures/notify (documented or synthetic, never observed)' {
    BeforeAll { $script:ActionGroupLocation = 'Global' }

    It '<File> is strict JSON, says that it is documented or synthetic, and holds no address, no URL and no leak' -ForEach $script:FixtureRow {
        $path = Join-Path $script:FixtureDir $File
        $text = [System.IO.File]::ReadAllText($path)
        { [System.Text.Json.JsonDocument]::Parse($text).Dispose() } | Should -Not -Throw
        $document = ConvertFrom-Json -InputObject $text -Depth 30
        $document._origin | Should -BeOfType ([string])
        $document._origin | Should -Match '^(documented|synthetic)'
        @(Get-EventFixtureLeak -Path $path).Count | Should -Be 0
        $text | Should -Not -Match '@'
        $text | Should -Not -Match '://'
        $text | Should -Not -Match '(?i)(secret|token|password|sig=)'
    }

    It 'every action group of the fixtures carries the one location word' {
        foreach ($file in @('action-groups-good.json', 'action-groups-itsm.json', 'action-groups-webhook-without-aad.json', 'action-groups-no-receiver.json')) {
            foreach ($group in (Read-Fixture -Name $file).value) { $group.location | Should -BeExactly $script:ActionGroupLocation }
        }
    }

    It 'no fixture writes a run tag key by hand (the pattern scan of the common checks)' {
        { Assert-NoHandWrittenRunTag -Path $script:FixtureDir -RepoRoot $script:RepoRoot } | Should -Not -Throw
    }

    It 'the leak check can refuse: another GUID, a host and a URL in a made-up fixture are found' {
        $folder = Join-Path $TestDrive 'leak'
        $null = New-Item -ItemType Directory -Path $folder -Force
        $guid = Join-Path $folder 'guid.json'
        [System.IO.File]::WriteAllText($guid, '{"id": "00000000-0000-0000-0000-000000000001"}')
        @(Get-EventFixtureLeak -Path $guid) | Should -Contain 'GUID'
        $url = Join-Path $folder 'url.json'
        [System.IO.File]::WriteAllText($url, ('{"u": "' + $script:CanaryUri + '"}'))
        @(Get-EventFixtureLeak -Path $url) | Should -Contain 'URL'
        $addr = Join-Path $folder 'addr.json'
        [System.IO.File]::WriteAllText($addr, ('{"a": "' + $script:CanaryAddress + '"}'))
        @(Get-EventFixtureLeak -Path $addr) | Should -Contain 'email address'
    }
}

Describe 'DrillNotify.psm1 and drill-notify.ps1: the pattern scans of the common checks' {
    It 'pass the forbidden patterns, the run tag rule and the api-version rule, and are ASCII' {
        { Assert-DrillCommonCheck -Path @($script:ModulePath, $script:AdapterPath) -RepoRoot $script:RepoRoot } | Should -Not -Throw
        foreach ($path in @($script:ModulePath, $script:AdapterPath)) { [System.IO.File]::ReadAllText($path) | Should -Not -Match '[^\x00-\x7F]' }
    }

    It 'the module imports its siblings plainly: no -Force and no -Global' {
        $text = [System.IO.File]::ReadAllText($script:ModulePath)
        $text | Should -Match 'Import-Module \(Join-Path \$PSScriptRoot ''DrillLifecycle\.Common\.psm1''\)'
        $text | Should -Not -Match 'Import-Module[^\r\n]*-(Force|Global)'
        [System.IO.File]::ReadAllText($script:AdapterPath) | Should -Not -Match 'Import-Module[^\r\n]*-(Force|Global)'
    }

    It 'exports exactly the seven functions that the runner, the dispatcher and the adapter call' {
        $exported = @((Get-Module -Name DrillNotify).ExportedFunctions.Keys | Sort-Object -CaseSensitive)
        $exported -join ',' | Should -BeExactly 'Get-DrillRegression,Get-DrillRegressionBound,Get-DrillRegressionEventMember,Get-NotificationListing,Get-NotificationRuleName,Test-NotificationWiring,Write-DrillRegression'
    }
}

BeforeDiscovery {
    # Each status that a failed list call can carry, and the reason that the adapter gives it (the failure of the first call, which lists the action groups).
    $script:FailureRow = @(
        @{ Phrase = 'Forbidden'; Reason = 'role' }
        @{ Phrase = 'Unauthorized'; Reason = 'role' }
        @{ Phrase = 'Not Found'; Reason = 'customer-config' }
        @{ Phrase = 'Too Many Requests'; Reason = 'engine-error' }
        @{ Phrase = 'Internal Server Error'; Reason = 'engine-error' }
        @{ Phrase = 'Bad Request'; Reason = 'engine-error' }
    )
    $script:CellType = @('validation-twin', 'recovery-twin-ephemeral', 'recovery-twin-persistent', 'forensic', 'analytics')
}

Describe 'the drill-notify adapter (read-only; the listings are documented from Learn or synthetic and no list answer was ever observed)' {
    BeforeAll {
        function Invoke-Adapter {
            param([Parameter(Mandatory)][object]$Context, [switch]$Preflight)
            if ($Preflight) { & $script:AdapterPath -Context $Context -Preflight } else { & $script:AdapterPath -Context $Context }
        }
        function Set-Good {
            [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
            param()
            Set-AzListing -ActionGroup (Read-Fixture -Name 'action-groups-good.json') -Rule (Read-Fixture -Name 'scheduled-query-rules-good.json')
        }
        function Assert-ValidResult {
            param([Parameter(Mandatory)][object]$Result)
            $check = Test-StageModuleResult -Result $Result
            $check.Errors | Should -BeNullOrEmpty
            $check.Valid | Should -BeTrue
            $Result.schemaVersion | Should -BeExactly '2.0'
            $Result.stage | Should -BeExactly 'score'
            $Result.module.id | Should -BeExactly 'drill-notify'
            $Result.module.class | Should -BeExactly 'lifecycle-job'
            $Result.module.maturity | Should -BeExactly 'ga'
            $Result.PSObject.Properties.Name | Should -Not -Contain 'scores'
            $Result.PSObject.Properties.Name | Should -Not -Contain 'cost'
        }
    }

    BeforeEach { Reset-AzState }

    It 'is a module entrypoint: the parameters are Context (mandatory), Options (a hashtable) and Preflight (a switch), and it parses' {
        $errors = $null
        $ast = [System.Management.Automation.Language.Parser]::ParseFile($script:AdapterPath, [ref]$null, [ref]$errors)
        @($errors).Count | Should -Be 0
        $parameters = @($ast.ParamBlock.Parameters)
        ($parameters | ForEach-Object { $_.Name.VariablePath.UserPath }) -join ',' | Should -BeExactly 'Context,Options,Preflight'
        $parameters[0].StaticType.Name | Should -BeExactly 'PSObject'
        $parameters[1].StaticType.Name | Should -BeExactly 'Hashtable'
        $parameters[2].StaticType.Name | Should -BeExactly 'SwitchParameter'
        @($parameters[0].Attributes | Where-Object { $_.TypeName.Name -ceq 'Parameter' }).Count | Should -Be 1
    }

    It 'reads no option: the variable Options appears only in the parameter block, so no key is read and the whole of it is passed nowhere' {
        $ast = [System.Management.Automation.Language.Parser]::ParseFile($script:AdapterPath, [ref]$null, [ref]$null)
        $uses = @($ast.FindAll({ param($node) $node -is [System.Management.Automation.Language.VariableExpressionAst] -and [string]::Equals($node.VariablePath.UserPath, 'Options', [System.StringComparison]::Ordinal) }, $true))
        $uses.Count | Should -Be 1
        $uses[0].Parent | Should -BeOfType ([System.Management.Automation.Language.ParameterAst])
    }

    It 'returns one complete result for the committed good listing, valid against the stage-result contract, with five rules inspected and no finding' {
        Set-Good
        $answer = @(Invoke-Adapter -Context (New-ModuleContext))
        $answer.Count | Should -Be 1
        $result = $answer[0]
        Assert-ValidResult -Result $result
        $result.coverage.state | Should -BeExactly 'complete'
        $result.coverage.fraction | Should -Be 1
        $result.coverage.scope.unit | Should -BeExactly 'alert-rules'
        $result.coverage.scope.total | Should -Be 5
        $result.coverage.scope.inspected | Should -Be 5
        $result.coverage.scope.skipped | Should -Be 0
        $result.coverage.scope.failed | Should -Be 0
        $result.coverage.scope.timedOut | Should -Be 0
        @($result.findings).Count | Should -Be 0
        @($result.measurements).Count | Should -Be 0
        $result.mode | Should -BeExactly 'advisory'
        $result.required | Should -BeFalse
        ($result.module.sources -join ' ') | Should -Match ('actionGroups api-version ' + [regex]::Escape((Get-DrillApiVersion -Name actionGroups)))
        ($result.module.sources -join ' ') | Should -Match ('scheduledQueryRules api-version ' + [regex]::Escape((Get-DrillApiVersion -Name scheduledQueryRules)))
    }

    It 'makes the two GET calls of the listing and nothing else' {
        Set-Good
        $null = Invoke-Adapter -Context (New-ModuleContext)
        $script:AzState.Violations.Count | Should -Be 0
        $script:AzState.Calls.Count | Should -Be 2
        $script:AzState.Calls | ForEach-Object { $_.Method | Should -BeExactly 'GET' }
        $script:AzState.Calls[0].Route | Should -BeExactly 'actionGroups'
        $script:AzState.Calls[1].Route | Should -BeExactly 'rules'
    }

    It 'is partial(customer-config) with a high finding for the ITSM legacy connector, and says how to fix it' {
        Set-AzListing -ActionGroup (Read-Fixture -Name 'action-groups-itsm.json') -Rule (Read-Fixture -Name 'scheduled-query-rules-good.json')
        $result = @(Invoke-Adapter -Context (New-ModuleContext))[0]
        Assert-ValidResult -Result $result
        $result.coverage.state | Should -BeExactly 'partial'
        $result.coverage.reason | Should -BeExactly 'customer-config'
        $result.coverage.scope.inspected | Should -Be 0
        $result.coverage.scope.failed | Should -Be 5
        @($result.findings).Count | Should -Be 1
        $result.findings[0].id | Should -BeExactly 'wiring-itsm-receiver-1'
        $result.findings[0].severity | Should -BeExactly 'high'
        $result.findings[0].category | Should -BeExactly 'configuration'
        $result.findings[0].remediation | Should -Match 'secure webhook'
    }

    It 'is partial(customer-config) for a webhook without Microsoft Entra authentication' {
        Set-AzListing -ActionGroup (Read-Fixture -Name 'action-groups-webhook-without-aad.json') -Rule (Read-Fixture -Name 'scheduled-query-rules-good.json')
        $result = @(Invoke-Adapter -Context (New-ModuleContext))[0]
        Assert-ValidResult -Result $result
        $result.coverage.state | Should -BeExactly 'partial'
        $result.coverage.reason | Should -BeExactly 'customer-config'
        $result.findings[0].id | Should -BeExactly 'wiring-webhook-without-aad-1'
    }

    It 'is partial(customer-config) when the wiring only warns and a receiver exists: a disabled action group' {
        $groups = Read-Fixture -Name 'action-groups-good.json'
        $groups.value[0].properties.enabled = $false
        Set-AzListing -ActionGroup $groups -Rule (Read-Fixture -Name 'scheduled-query-rules-good.json')
        $result = @(Invoke-Adapter -Context (New-ModuleContext))[0]
        Assert-ValidResult -Result $result
        $result.coverage.state | Should -BeExactly 'partial'
        $result.coverage.reason | Should -BeExactly 'customer-config'
        $result.findings[0].severity | Should -BeExactly 'medium'
    }

    It 'is partial(customer-config) for a rule without an action group, with four rules inspected' {
        Set-AzListing -ActionGroup (Read-Fixture -Name 'action-groups-good.json') -Rule (Read-Fixture -Name 'scheduled-query-rules-no-action-group.json')
        $result = @(Invoke-Adapter -Context (New-ModuleContext))[0]
        Assert-ValidResult -Result $result
        $result.coverage.state | Should -BeExactly 'partial'
        $result.coverage.reason | Should -BeExactly 'customer-config'
        $result.coverage.scope.inspected | Should -Be 4
        $result.coverage.scope.failed | Should -Be 1
        $result.coverage.fraction | Should -Be 0.8
        $result.findings[0].id | Should -BeExactly 'wiring-rule-without-action-group-1'
    }

    It 'is partial(customer-config) for a rule that is not deployed, counted as skipped' {
        $rules = Read-Fixture -Name 'scheduled-query-rules-good.json'
        $rules.value = @($rules.value | Select-Object -First 4)
        Set-AzListing -ActionGroup (Read-Fixture -Name 'action-groups-good.json') -Rule $rules
        $result = @(Invoke-Adapter -Context (New-ModuleContext))[0]
        Assert-ValidResult -Result $result
        $result.coverage.state | Should -BeExactly 'partial'
        $result.coverage.scope.skipped | Should -Be 1
        $result.coverage.scope.inspected | Should -Be 4
        $result.coverage.scope.failed | Should -Be 0
        $result.findings[0].id | Should -BeExactly 'wiring-rule-missing-1'
    }

    It 'is unavailable(customer-config) when no receiver exists, with the finding that says how to add one' {
        Set-AzListing -ActionGroup (Read-Fixture -Name 'action-groups-no-receiver.json') -Rule (Read-Fixture -Name 'scheduled-query-rules-good.json')
        $result = @(Invoke-Adapter -Context (New-ModuleContext))[0]
        Assert-ValidResult -Result $result
        $result.coverage.state | Should -BeExactly 'unavailable'
        $result.coverage.reason | Should -BeExactly 'customer-config'
        $result.PSObject.Properties.Name | Should -Contain 'findings'
        $result.findings[0].id | Should -BeExactly 'wiring-no-receiver-1'
        $result.findings[0].remediation | Should -Match 'Logic App'
    }

    It 'is unavailable(customer-config) when nothing is deployed: no rule and no action group' {
        Set-AzListing -ActionGroup ([pscustomobject]@{ value = @() }) -Rule ([pscustomobject]@{ value = @() })
        $result = @(Invoke-Adapter -Context (New-ModuleContext))[0]
        Assert-ValidResult -Result $result
        $result.coverage.state | Should -BeExactly 'unavailable'
        $result.coverage.reason | Should -BeExactly 'customer-config'
        @($result.findings | Where-Object { $_.id -like 'wiring-rule-missing-*' }).Count | Should -Be 5
    }

    It 'is partial(engine-error), never complete, when the wiring is fine and a listing was cut by a next link' {
        $groups = Read-Fixture -Name 'action-groups-good.json'
        Add-Member -InputObject $groups -NotePropertyName 'nextLink' -NotePropertyValue '/more'
        Set-AzListing -ActionGroup $groups -Rule (Read-Fixture -Name 'scheduled-query-rules-good.json')
        $result = @(Invoke-Adapter -Context (New-ModuleContext))[0]
        Assert-ValidResult -Result $result
        $result.coverage.state | Should -BeExactly 'partial'
        $result.coverage.reason | Should -BeExactly 'engine-error'
        $result.coverage.scope.inspected | Should -Be 5
    }

    It 'is unavailable(<Reason>) when the first list call answers <Phrase>, with no scope and no finding' -ForEach $script:FailureRow {
        Set-AzListing -ActionGroup (Read-Fixture -Name 'action-groups-good.json') -Rule (Read-Fixture -Name 'scheduled-query-rules-good.json')
        $script:AzState.Reply['actionGroups'] = Get-AzFailure -Phrase $Phrase
        $result = @(Invoke-Adapter -Context (New-ModuleContext))[0]
        Assert-ValidResult -Result $result
        $result.coverage.state | Should -BeExactly 'unavailable'
        $result.coverage.reason | Should -BeExactly $Reason
        $result.coverage.PSObject.Properties.Name | Should -Not -Contain 'scope'
        @($result.findings).Count | Should -Be 0
        $script:AzState.Calls.Count | Should -Be 1
    }

    It 'is unavailable(role) when the second list call is refused' {
        Set-Good
        $script:AzState.Reply['rules'] = Get-AzFailure -Phrase 'Forbidden'
        $result = @(Invoke-Adapter -Context (New-ModuleContext))[0]
        $result.coverage.state | Should -BeExactly 'unavailable'
        $result.coverage.reason | Should -BeExactly 'role'
        $script:AzState.Calls.Count | Should -Be 2
    }

    It 'is unavailable(engine-error) for an answer that has no value list, and for an answer that is not JSON' -ForEach @(@{ Kind = 'shape' }, @{ Kind = 'text' }) {
        Set-Good
        $script:AzState.Reply['actionGroups'] = if ($Kind -eq 'shape') { Get-AzReply -Body ([pscustomobject]@{ other = 1 }) } else { Get-AzReply -Text @('this is not json') }
        $result = @(Invoke-Adapter -Context (New-ModuleContext))[0]
        Assert-ValidResult -Result $result
        $result.coverage.state | Should -BeExactly 'unavailable'
        $result.coverage.reason | Should -BeExactly 'engine-error'
    }

    It 'is unavailable(timeout) when the deadline of the module has passed, and makes no call' {
        Set-Good
        $result = @(Invoke-Adapter -Context (New-ModuleContext -Deadline ([datetime]::UtcNow.AddMinutes(-1))))[0]
        Assert-ValidResult -Result $result
        $result.coverage.state | Should -BeExactly 'unavailable'
        $result.coverage.reason | Should -BeExactly 'timeout'
        $script:AzState.Calls.Count | Should -Be 0
    }

    It 'is unavailable(customer-config) when the context names no usable subscription, and makes no call: <Case>' -ForEach @(
        @{ Case = 'an empty id'; Subscription = '' }
        @{ Case = 'a text that is no id'; Subscription = 'not-a-guid' }
        @{ Case = 'a number'; Subscription = 5 }
    ) {
        Set-Good
        $result = @(Invoke-Adapter -Context (New-ModuleContext -Subscription $Subscription))[0]
        Assert-ValidResult -Result $result
        $result.coverage.state | Should -BeExactly 'unavailable'
        $result.coverage.reason | Should -BeExactly 'customer-config'
        $script:AzState.Calls.Count | Should -Be 0
    }

    It 'is unavailable(customer-config) for a context with no SubscriptionId member at all' {
        Set-Good
        $context = [pscustomobject]@{ DeadlineUtc = ([datetime]::UtcNow.AddMinutes(5)) }
        $result = @(Invoke-Adapter -Context $context)[0]
        $result.coverage.reason | Should -BeExactly 'customer-config'
        $script:AzState.Calls.Count | Should -Be 0
    }

    It 'reads the deadline of the module from the context, and gives itself 15 minutes when there is none' {
        Set-Good
        $context = [pscustomobject]@{ SubscriptionId = $script:SubscriptionId }
        (@(Invoke-Adapter -Context $context)[0]).coverage.state | Should -BeExactly 'complete'
        $context.PSObject.Properties.Name | Should -Not -Contain 'DeadlineUtc'
    }

    It 'never puts a name, an address or a URI of a receiver or of an action group into the result' {
        $groups = Read-Fixture -Name 'action-groups-good.json'
        $properties = $groups.value[0].properties
        $groups.value[0].name = $script:CanaryAddress
        Add-Member -InputObject $properties -NotePropertyName 'emailReceivers' -NotePropertyValue @([pscustomobject]@{ name = $script:CanaryAddress; emailAddress = $script:CanaryAddress })
        $properties.webhookReceivers = @([pscustomobject]@{ name = ($script:CanaryUser + '-hook'); serviceUri = $script:CanaryUri; useAadAuth = $false })
        Add-Member -InputObject $properties -NotePropertyName 'itsmReceivers' -NotePropertyValue @([pscustomobject]@{ name = ($script:CanaryUser + '-itsm'); connectionId = $script:CanaryAddress })
        Set-AzListing -ActionGroup $groups -Rule (Read-Fixture -Name 'scheduled-query-rules-good.json')
        $result = @(Invoke-Adapter -Context (New-ModuleContext))[0]
        @($result.findings).Count | Should -BeGreaterOrEqual 2
        $json = ConvertTo-Json -InputObject $result -Depth 10
        foreach ($needle in @($script:CanaryAddress, $script:CanaryUser, $script:CanaryHost, $script:CanaryUri, [string][char]64)) {
            $json.IndexOf($needle, [System.StringComparison]::OrdinalIgnoreCase) | Should -BeLessThan 0 -Because "no result may hold '$needle'"
        }
        $json | Should -Not -Match '://'
    }

    It 'gives the preflight rows one by one: customer-config and role are ok, after one GET call and nothing else' {
        Set-Good
        $rows = @(Invoke-Adapter -Context (New-ModuleContext) -Preflight)
        $rows.Count | Should -Be 2
        $rows[0].id | Should -BeExactly 'customer-config'
        $rows[0].ok | Should -BeTrue
        $rows[0].kind | Should -BeExactly 'customer-config'
        $rows[1].id | Should -BeExactly 'role'
        $rows[1].ok | Should -BeTrue
        $rows[1].kind | Should -BeExactly 'rbac'
        $script:AzState.Calls.Count | Should -Be 1
        $script:AzState.Calls[0].Route | Should -BeExactly 'actionGroups'
        $script:AzState.Violations.Count | Should -Be 0
    }

    It 'says role in the preflight when the list is refused, with the fix, and the other rows for the other failures' -ForEach @(
        @{ Phrase = 'Forbidden'; Id = 'role'; Kind = 'rbac' }
        @{ Phrase = 'Not Found'; Id = 'customer-config'; Kind = 'customer-config' }
        @{ Phrase = 'Too Many Requests'; Id = 'engine-error'; Kind = 'engine-error' }
    ) {
        Set-Good
        $script:AzState.Reply['actionGroups'] = Get-AzFailure -Phrase $Phrase
        $rows = @(Invoke-Adapter -Context (New-ModuleContext) -Preflight)
        $rows.Count | Should -Be 2
        $rows[1].id | Should -BeExactly $Id
        $rows[1].ok | Should -BeFalse
        $rows[1].kind | Should -BeExactly $Kind
        if ($Id -ceq 'role') { $rows[1].remediation | Should -Match 'Reader' }
    }

    It 'says timeout in the preflight when the deadline has passed, and customer-config for a context with no subscription, without a call' {
        Set-Good
        $late = @(Invoke-Adapter -Context (New-ModuleContext -Deadline ([datetime]::UtcNow.AddMinutes(-1))) -Preflight)
        $late[1].id | Should -BeExactly 'timeout'
        $late[1].ok | Should -BeFalse
        $script:AzState.Calls.Count | Should -Be 0
        $none = @(Invoke-Adapter -Context (New-ModuleContext -Subscription '') -Preflight)
        $none.Count | Should -Be 1
        $none[0].id | Should -BeExactly 'customer-config'
        $none[0].ok | Should -BeFalse
        $none[0].remediation | Should -Not -BeNullOrEmpty
        $script:AzState.Calls.Count | Should -Be 0
    }

    It 'never throws in the preflight, for an answer that is not JSON' {
        Set-Good
        $script:AzState.Reply['actionGroups'] = Get-AzReply -Text @('this is not json')
        $rows = @(Invoke-Adapter -Context (New-ModuleContext) -Preflight)
        $rows[1].id | Should -BeExactly 'engine-error'
        $rows[1].ok | Should -BeFalse
    }

    It 'runs as a script in a child pwsh with a fake az that records its arguments: two GET calls, one result, exit code 0' {
        $bin = Join-Path $TestDrive 'bin'
        $null = New-Item -ItemType Directory -Path $bin -Force
        $log = Join-Path $TestDrive 'az-calls.log'
        $fake = @'
$log = $env:FAKE_AZ_LOG
Add-Content -LiteralPath $log -Value ($args -join ' ')
$index = [array]::IndexOf($args, '--url')
$url = [string]$args[$index + 1]
if ($url -like '*actionGroups*') { Get-Content -LiteralPath $env:FAKE_AZ_GROUPS -Raw }
elseif ($url -like '*scheduledQueryRules*') { Get-Content -LiteralPath $env:FAKE_AZ_RULES -Raw }
else { exit 9 }
'@
        [System.IO.File]::WriteAllText((Join-Path $bin 'az.ps1'), $fake)
        $command = '$ErrorActionPreference = ''Stop''; $context = [pscustomobject]@{ SubscriptionId = ''' + $script:SubscriptionId + '''; DeadlineUtc = [datetime]::UtcNow.AddMinutes(5) }; $result = & ''' + $script:AdapterPath + ''' -Context $context; ($result | ConvertTo-Json -Depth 10 -Compress)'
        $saved = @{ PATH = $env:PATH; FAKE_AZ_LOG = $env:FAKE_AZ_LOG; FAKE_AZ_GROUPS = $env:FAKE_AZ_GROUPS; FAKE_AZ_RULES = $env:FAKE_AZ_RULES }
        $savedExit = $global:LASTEXITCODE
        try {
            $env:PATH = $bin + [System.IO.Path]::PathSeparator + $env:PATH
            $env:FAKE_AZ_LOG = $log
            $env:FAKE_AZ_GROUPS = Join-Path $script:FixtureDir 'action-groups-good.json'
            $env:FAKE_AZ_RULES = Join-Path $script:FixtureDir 'scheduled-query-rules-good.json'
            $output = @(& (Get-Process -Id $PID).Path -NoProfile -NonInteractive -Command $command 2>&1 | ForEach-Object { "$_" })
            $exit = $LASTEXITCODE
        }
        finally {
            foreach ($name in $saved.Keys) { if ($null -eq $saved[$name]) { Remove-Item -LiteralPath "Env:\$name" -ErrorAction SilentlyContinue } else { Set-Item -LiteralPath "Env:\$name" -Value $saved[$name] } }
            $global:LASTEXITCODE = $savedExit
        }
        $exit | Should -Be 0
        $json = @($output | Where-Object { $_.StartsWith('{', [System.StringComparison]::Ordinal) })
        $json.Count | Should -Be 1
        $result = ConvertFrom-Json -InputObject $json[0]
        $result.coverage.state | Should -BeExactly 'complete'
        $result.module.id | Should -BeExactly 'drill-notify'
        $calls = @(Get-Content -LiteralPath $log)
        $calls.Count | Should -Be 2
        foreach ($call in $calls) { $call | Should -Match '^rest --method get --url /subscriptions/[0-9a-f-]+/providers/Microsoft\.Insights/(actionGroups|scheduledQueryRules)\?api-version=[0-9a-z.-]+ --only-show-errors -o json$' }
    }
}

Describe 'the drill-notify descriptor (the stage-descriptor contract)' {
    BeforeAll {
        $script:DescriptorText = [System.IO.File]::ReadAllText($script:DescriptorPath)
        $script:Descriptor = ConvertFrom-Json -InputObject $script:DescriptorText -Depth 30
    }

    It 'validates against the descriptor schema, and the schema can refuse' {
        $schemaText = [System.IO.File]::ReadAllText($script:DescriptorSchemaPath)
        (Test-Json -Json '{}' -Schema $schemaText -ErrorAction SilentlyContinue) | Should -BeFalse
        (Test-Json -Json $script:DescriptorText -Schema $schemaText -ErrorAction SilentlyContinue) | Should -BeTrue
    }

    It 'has the id of its file, the stage of its folder, the class and the group drill-lifecycle, and is in development until it has run live' {
        $script:Descriptor.id | Should -BeExactly 'drill-notify'
        [System.IO.Path]::GetFileNameWithoutExtension($script:DescriptorPath) | Should -BeExactly 'drill-notify'
        (Split-Path -Leaf (Split-Path -Parent $script:DescriptorPath)) | Should -BeExactly 'score'
        $script:Descriptor.stage | Should -BeExactly 'score'
        $script:Descriptor.class | Should -BeExactly 'lifecycle-job'
        $script:Descriptor.group | Should -BeExactly 'drill-lifecycle'
        $script:Descriptor.tier | Should -BeExactly 'P1'
        $script:Descriptor.status | Should -BeExactly 'in-development'
        $script:Descriptor.maturity | Should -BeExactly 'ga'
        $script:Descriptor.native | Should -BeTrue
        $script:Descriptor.weight | Should -Be 0
        $script:Descriptor.verdictSource | Should -BeExactly 'control-plane'
        ($script:Descriptor.appliesTo -join ',') | Should -BeExactly 'environment'
        ($script:Descriptor.docs -join ',') | Should -BeExactly 'S04,S06,S12'
        @($script:Descriptor.retires).Count | Should -Be 0
        @($script:Descriptor.egress).Count | Should -Be 0
    }

    It 'is off and advisory in every CELL type: <CellType>' -ForEach @($script:CellType | ForEach-Object { @{ CellType = $_ } }) {
        $entry = $script:Descriptor.defaults.byCellType.$CellType
        $entry.enabled | Should -BeFalse
        $entry.mode | Should -BeExactly 'advisory'
        $entry.required | Should -BeFalse
    }

    It 'names the standing role the module needs: Reader at subscription scope, built in, read only' {
        @($script:Descriptor.identityRoles).Count | Should -Be 1
        $role = $script:Descriptor.identityRoles[0]
        $role.kind | Should -BeExactly 'builtin'
        $role.name | Should -BeExactly 'Reader'
        $role.scope | Should -BeExactly 'subscription'
        $role.PSObject.Properties.Name | Should -Not -Contain 'actions'
    }

    It 'bills as a standing cost per alert rule and names the implementation that exists' {
        $script:Descriptor.billing.model | Should -BeExactly 'standing'
        $script:Descriptor.billing.unit | Should -BeExactly 'alert rule'
        $script:Descriptor.implementation.script | Should -BeExactly 'drill-notify.ps1'
        (Join-Path (Split-Path -Parent $script:AdapterPath) $script:Descriptor.implementation.script) | Should -Exist
    }

    It 'lists the reasons the adapter returns, each a canonical unavailable reason, and the prerequisites are the two kinds that it can fail' {
        $registry = ConvertFrom-Json -InputObject ([System.IO.File]::ReadAllText($script:RegistryPath))
        $reasons = @($script:Descriptor.reasons)
        ($reasons | Sort-Object -CaseSensitive) -join ',' | Should -BeExactly 'customer-config,engine-error,role,timeout'
        foreach ($reason in $reasons) { $registry.unavailableReasons | Should -Contain $reason }
        @($script:Descriptor.prerequisites | ForEach-Object { $_.id + ':' + $_.kind }) -join ',' | Should -BeExactly 'customer-config:customer-config,role:rbac'
        $adapterText = [System.IO.File]::ReadAllText($script:AdapterPath)
        $returned = @([regex]::Matches($adapterText, '(?:-Reason|return) ''([a-z-]+)''') | ForEach-Object { $_.Groups[1].Value } | Select-Object -Unique)
        $returned.Count | Should -BeGreaterOrEqual 4
        foreach ($reason in $returned) { $reasons | Should -Contain $reason }
    }

    It 'declares exactly the options the module reads (none) and the one that the orchestrator reads, with its default' {
        $properties = @($script:Descriptor.options.schema.properties.PSObject.Properties.Name)
        $properties -join ',' | Should -BeExactly 'timeoutMinutes'
        $script:Descriptor.options.schema.additionalProperties | Should -BeFalse
        $script:Descriptor.options.defaults.timeoutMinutes | Should -Be 15
    }

    It 'holds no address, no URL and no secret' {
        $script:DescriptorText | Should -Not -Match '@'
        $script:DescriptorText | Should -Not -Match '://'
        @(Get-FixtureLeak -Text $script:DescriptorText).Count | Should -Be 0
    }

    It 'passes the real catalog reader and the stage plan reads it as off in every CELL type' {
        $catalogModule = Join-Path $script:LibDir 'StageProfile.psm1'
        Test-Path -LiteralPath $catalogModule | Should -BeTrue
        $root = Join-Path $script:RepoRoot 'src' 'manifests' 'catalog'
        $loaded = @(Get-Module -All | Where-Object { $_.Name -ceq 'StageProfile' })
        if ($loaded.Count -eq 0) { Import-Module $catalogModule }
        $entry = @(Get-StageModuleCatalog -CatalogRoot $root -Stage 'score' | Where-Object { $_.id -ceq 'drill-notify' })
        $entry.Count | Should -Be 1
        $entry[0].stage | Should -BeExactly 'score'
    }
}
