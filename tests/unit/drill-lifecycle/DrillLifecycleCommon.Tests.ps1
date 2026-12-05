#Requires -Version 7.4

# The unit tests of the shared library of the drill lifecycle group, DrillLifecycle.Common.psm1, and of the event fixtures that the lifecycle event is judged against.
#
# What this file pins:
#   - Get-DrillRunId (the window start is the text yyyy-MM-ddTHH:mm:ssZ, UTC, invariant culture, whole seconds; any other form is refused), and that the id it gives passes New-DrillRunId
#     and Assert-OrchestratedRunId.
#   - Get-DrillTwinGroupName, Get-DrillTwinGroupPrefix, Get-ProtectedResourceGroups and Test-ResourceGroupProtected (ordinal compares; a name that
#     cannot be classified is protected). The names, the prefixes and the protected list are pinned against the values written in this file; the script that deletes twin groups is not in this repository yet.
#   - Get-DrillApiVersion (the one place an api-version is spelled) and New-DrillCallContext.
#   - ConvertTo-TagInstantText (the one reader of an instant that a tag or a query row carries: the text yyyy-MM-ddTHH:mm:ssZ, or the DateTime of kind Utc that
#     ConvertFrom-Json makes of it; every other form gives $null and nothing throws), with a list of the forms, the culture, the clock and the writer of the tag.
#   - New-LifecycleEvent and Write-LifecycleEvent against src/scripts/dr-pipeline/schema/lifecycle-event.schema.json, validated here with Test-Json on
#     its own, so that the schema is judged by something other than the module that loads it.
#   - The event fixtures under tests/drill-lifecycle/fixtures/events: a valid one is the line that New-LifecycleEvent writes for the inputs named here, and a refused one is a valid one with one change.
#
# Hygiene: one process runs every file of tests/unit (CI), so this file records which of the libraries it touches were loaded before it, imports its own
# plainly (never -Force) and removes only what it loaded. A secret-shaped literal is never written here: tokens are built from fragments at run time.

BeforeDiscovery {
    # The event fixtures (tests/drill-lifecycle/fixtures/events). A valid one is the line that New-LifecycleEvent writes for the inputs named here; a refused
    # one is a valid one with exactly one text replaced (From to To), so that the one change is the only possible cause of the refusal. A Field that is a
    # word stands for a field table that the file builds at run time.
    $script:ValidEventFixture = @(
        @{ File = 'schedule.tick.json'; Type = 'schedule.tick'; Severity = 'info'; Field = @{ scheduleCount = 2; windowCount = 1; startedCount = 1 } }
        @{ File = 'drill.started.dispatcher.json'; Type = 'drill.started'; Severity = 'info'; Field = 'started' }
        @{ File = 'drill.started.runner.json'; Type = 'drill.started'; Severity = 'info'; Field = 'started-runner' }
        @{ File = 'drill.heartbeat.json'; Type = 'drill.heartbeat'; Severity = 'info'; Field = 'heartbeat' }
        @{ File = 'drill.skipped.json'; Type = 'drill.skipped'; Severity = 'warning'; Field = @{ reason = 'duplicate-trigger'; scheduleId = 'weekly-validation'; windowStartUtc = '2026-10-25T02:00:00Z' } }
        @{ File = 'drill.completed.json'; Type = 'drill.completed'; Severity = 'info'; Field = @{ runId = 'dr-20261025-62a956fd'; scheduleId = 'weekly-validation'; overall = 'pass'; score = 87.5; durationSeconds = 1234 } }
        @{ File = 'drill.regressed.json'; Type = 'drill.regressed'; Severity = 'warning'; Field = @{ runId = 'dr-20261025-62a956fd'; scheduleId = 'weekly-validation'; current = 71; baseline = 88; drop = 17; points = 10 } }
        @{ File = 'drill.cost.json'; Type = 'drill.cost'; Severity = 'info'; Field = @{ runId = 'dr-20261025-62a956fd'; scheduleId = 'weekly-validation'; state = 'measured'; amount = 12.34; currency = 'USD'; tagCoverage = @{ tagged = 4; untagged = 0 } } }
        @{ File = 'admission.held.json'; Type = 'admission.held'; Severity = 'info'; Field = @{ reason = 'customer-limit'; runId = 'dr-20261025-62a956fd'; waitMinutes = 12; position = 2 } }
        @{ File = 'sweep.completed.json'; Type = 'sweep.completed'; Severity = 'info'; Field = @{ candidates = 3; deleted = 2; leftovers = 1; mode = 'report' } }
        @{ File = 'sweep.leftover.json'; Type = 'sweep.leftover'; Severity = 'high'; Field = @{ reason = 'child-conflict'; runId = 'dr-20261025-62a956fd'; kind = 'resource-group' } }
        @{ File = 'sweep.refused.json'; Type = 'sweep.refused'; Severity = 'high'; Field = @{ reason = 'max-deletions'; planned = 30; cap = 25 } }
    )
    $thirteenScopes = '"protectedScopes":[' + ((1..13 | ForEach-Object { '"rg-forge-hub-{0:00}"' -f $_ }) -join ',') + ']'
    $script:RefusedEventFixture = @(
        @{ File = 'run-id-upper-case.json'; Base = 'drill.started.runner.json'; From = '"runId":"dr-20261025-62a956fd"'; To = '"runId":"DR-20261025-62A956FD"' }
        @{ File = 'run-id-final-line-feed.json'; Base = 'drill.started.runner.json'; From = '"runId":"dr-20261025-62a956fd"'; To = '"runId":"dr-20261025-62a956fd\n"' }
        @{ File = 'twin-group-other.json'; Base = 'drill.started.runner.json'; From = '"twinResourceGroup":"rg-forge-dt-dr-20261025-62a956fd"'; To = '"twinResourceGroup":"rg-forge-dt-other"' }
        @{ File = 'extra-property.json'; Base = 'drill.started.runner.json'; From = '"origin":"runner"'; To = '"origin":"runner","notifyOnFailure":"x"' }
        @{ File = 'scopes-13.json'; Base = 'drill.started.runner.json'; From = '"protectedScopes":["rg-forge-hub-prod-eastus"]'; To = $thirteenScopes }
        @{ File = 'unknown-type.json'; Base = 'drill.started.runner.json'; From = '"type":"drill.started"'; To = '"type":"drill.exploded"' }
        @{ File = 'unknown-severity.json'; Base = 'drill.started.runner.json'; From = '"severity":"info"'; To = '"severity":"critical"' }
        @{ File = 'window-local-time.json'; Base = 'drill.started.runner.json'; From = '"windowStartUtc":"2026-10-25T02:00:00Z"'; To = '"windowStartUtc":"2026-10-25T02:00:00"' }
        @{ File = 'window-round-trip.json'; Base = 'drill.started.runner.json'; From = '"windowStartUtc":"2026-10-25T02:00:00Z"'; To = '"windowStartUtc":"2026-10-25T02:00:00.0000000Z"' }
        @{ File = 'dispatcher-with-claimed.json'; Base = 'drill.started.dispatcher.json'; From = '"origin":"dispatcher"'; To = '"origin":"dispatcher","claimedUtc":"2026-10-25T02:00:07Z"' }
        @{ File = 'runner-without-execution.json'; Base = 'drill.started.runner.json'; From = ',"executionName":"example-runner-execution"'; To = '' }
        @{ File = 'heartbeat-extra.json'; Base = 'drill.heartbeat.json'; From = '"runId":"dr-20261025-62a956fd"'; To = '"runId":"dr-20261025-62a956fd","note":"x"' }
        @{ File = 'schema-constant.json'; Base = 'drill.started.runner.json'; From = '"schema":"forge.lifecycle/1"'; To = '"schema":"forge.lifecycle/2"' }
        @{ File = 'severity-missing.json'; Base = 'drill.heartbeat.json'; From = '"severity":"info",'; To = '' }
        @{ File = 'completed-bad-overall.json'; Base = 'drill.completed.json'; From = '"overall":"pass"'; To = '"overall":"green"' }
        @{ File = 'extension-two-deep.json'; Base = 'sweep.completed.json'; From = '"mode":"report"'; To = '"mode":{"a":{"b":1}}' }
        @{ File = 'member-name-upper-case.json'; Base = 'sweep.refused.json'; From = '"cap":25'; To = '"Cap":25' }
    )
}

BeforeAll {
    $script:RepoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..' '..' '..')).Path
    $script:ModulePath = Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'lib' 'DrillLifecycle.Common.psm1'
    $script:SchemaPath = Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'schema' 'lifecycle-event.schema.json'
    $script:LibDir = Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'lib'
    # The child processes use the host that runs the tests: pwsh is not on the PATH of every machine (so a child process starts it by its full path).
    $script:PwshPath = (Get-Process -Id $PID).Path

    # The modules that this file may load: the ones that were there before it are never removed.
    $script:OwnModuleName = @('DrillLifecycle.Common', 'DrPipeline.Common', 'ForgeRunTag')
    $script:ModulesBefore = @(Get-Module -All | Where-Object { $_.Name -in $script:OwnModuleName } | ForEach-Object { $_.Name })

    Import-Module $script:ModulePath
    Import-Module (Join-Path $script:LibDir 'DrPipeline.Common.psm1')
    Import-Module (Join-Path $script:LibDir 'ForgeRunTag.psm1')
    . (Join-Path $script:RepoRoot 'tests' 'drill-lifecycle' '_common.ps1')

    $script:SchemaText = [System.IO.File]::ReadAllText($script:SchemaPath)

    function Get-Refusal {
        param([Parameter(Mandatory)][scriptblock]$Script)
        try { $null = & $Script }
        catch {
            $reason = ''
            if ($null -ne $_.Exception.PSObject.Properties['Reason']) { $reason = [string]$_.Exception.Reason }
            return [pscustomobject]@{ Refused = $true; Id = $_.FullyQualifiedErrorId; Reason = $reason; Message = $_.Exception.Message }
        }
        [pscustomobject]@{ Refused = $false; Id = ''; Reason = ''; Message = '' }
    }

    # The culture of a name; with a calendar name (UmAlQuraCalendar), a copy of it that counts by that calendar, or $null on a machine that does not list that calendar for that culture.
    # What a culture counts by is platform data (NLS on Windows, ICU and CLDR on Linux): ar-SA counts by Um Al Qura on Windows and in Ubuntu 24.04 but by the Gregorian calendar in the newer
    # CLDR of ubuntu-26.04, so a row that needs a calendar sets it on its own copy of the culture instead of trusting the default of the machine.
    function Get-TestCulture {
        param([Parameter(Mandatory)][string]$Name, [string]$Calendar = '')
        if ($Calendar -ceq '') { return [System.Globalization.CultureInfo]::GetCultureInfo($Name) }
        $copy = [System.Globalization.CultureInfo]::new($Name, $false)
        $listed = @($copy.OptionalCalendars | Where-Object { $_.GetType().Name -ceq $Calendar })
        if ($listed.Count -eq 0) { return $null }
        $copy.DateTimeFormat.Calendar = $listed[0]
        $copy
    }

    function Invoke-WithCulture {
        param([Parameter(Mandatory)][string]$Name, [Parameter(Mandatory)][scriptblock]$Script, [string]$Calendar = '')
        $culture = Get-TestCulture -Name $Name -Calendar $Calendar
        if ($null -eq $culture) { throw "This machine lists no $Calendar for $Name." }
        $thread = [System.Threading.Thread]::CurrentThread
        $before = $thread.CurrentCulture
        try {
            $thread.CurrentCulture = $culture
            & $Script
        }
        finally { $thread.CurrentCulture = $before }
    }

    function Test-EventAgainstSchema {
        param([Parameter(Mandatory)][string]$Json)
        [bool](Test-Json -Json $Json -Schema $script:SchemaText -ErrorAction SilentlyContinue)
    }

    function New-StartedField {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'A helper of a test: it builds a value in memory.')]
        param([ValidateSet('dispatcher', 'runner')][string]$Origin = 'dispatcher')
        $field = [ordered]@{
            runId              = 'dr-20261025-62a956fd'
            scheduleId         = 'weekly-validation'
            origin             = $Origin
            windowStartUtc     = '2026-10-25T02:00:00Z'
            sourceCellRg       = 'rg-forge-cell-example'
            twinSubscriptionId = '00000000-0000-0000-0000-000000000000'
            twinResourceGroup  = 'rg-forge-dt-dr-20261025-62a956fd'
            protectedScopes    = @('rg-forge-hub-prod-eastus')
        }
        if ($Origin -ceq 'runner') {
            $field['claimedUtc'] = '2026-10-25T02:00:07Z'
            $field['executionName'] = 'example-runner-execution'
        }
        $field
    }

    function New-HeartbeatField {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'A helper of a test: it builds a value in memory.')]
        param()
        [ordered]@{
            runId        = 'dr-20261025-62a956fd'
            claimedUtc   = '2026-10-25T02:00:07Z'
            heartbeatUtc = '2026-10-25T02:10:07Z'
            expiresUtc   = '2026-10-25T03:10:07Z'
        }
    }

    function Get-EventFixturePath {
        param([Parameter(Mandatory)][ValidateSet('valid', 'refused')][string]$Folder, [Parameter(Mandatory)][ValidatePattern('^[A-Za-z0-9][A-Za-z0-9.-]*\z')][string]$File)
        Join-Path $script:RepoRoot 'tests' 'drill-lifecycle' 'fixtures' 'events' $Folder $File
    }

    # The one line of an event fixture, without its line break; a file that is not exactly one line throws.
    function Get-EventFixtureLine {
        param([Parameter(Mandatory)][ValidateSet('valid', 'refused')][string]$Folder, [Parameter(Mandatory)][string]$File)
        $text = [System.IO.File]::ReadAllText((Get-EventFixturePath -Folder $Folder -File $File))
        if ($text -cnotmatch '\A[^\r\n]+(?:\r?\n)?\z') { throw "The event fixture is not exactly one line: $Folder/$File" }
        $text.TrimEnd("`r", "`n")
    }
}

AfterAll {
    # Remove only what this file loaded; never a module that another file had loaded before it.
    foreach ($name in $script:OwnModuleName) {
        if ($name -cin $script:ModulesBefore) { continue }
        Get-Module -Name $name -ErrorAction SilentlyContinue | ForEach-Object { Remove-Module -ModuleInfo $_ -ErrorAction SilentlyContinue }
    }
}

Describe 'Get-DrillRunId' {
    It 'gives dr-20261025-62a956fd for weekly-validation at 2026-10-25T02:00:00Z' {
        $window = [datetime]::new(2026, 10, 25, 2, 0, 0, [System.DateTimeKind]::Utc)
        Get-DrillRunId -ScheduleId 'weekly-validation' -WindowStartUtc $window | Should -BeExactly 'dr-20261025-62a956fd'
    }

    It 'gives the same id for the window written as text yyyy-MM-ddTHH:mm:ssZ' {
        Get-DrillRunId -ScheduleId 'weekly-validation' -WindowStartUtc '2026-10-25T02:00:00Z' | Should -BeExactly 'dr-20261025-62a956fd'
    }

    It 'is deterministic' {
        $window = [datetime]::new(2026, 10, 25, 2, 0, 0, [System.DateTimeKind]::Utc)
        $first = Get-DrillRunId -ScheduleId 'weekly-validation' -WindowStartUtc $window
        $second = Get-DrillRunId -ScheduleId 'weekly-validation' -WindowStartUtc $window
        $second | Should -BeExactly $first
    }

    It 'differs for the next second, the next day and another schedule' {
        $base = Get-DrillRunId -ScheduleId 'weekly-validation' -WindowStartUtc '2026-10-25T02:00:00Z'
        (Get-DrillRunId -ScheduleId 'weekly-validation' -WindowStartUtc '2026-10-25T02:00:01Z') | Should -Not -BeExactly $base
        (Get-DrillRunId -ScheduleId 'weekly-validation' -WindowStartUtc '2026-10-26T02:00:00Z') | Should -Not -BeExactly $base
        (Get-DrillRunId -ScheduleId 'weekly-validation2' -WindowStartUtc '2026-10-25T02:00:00Z') | Should -Not -BeExactly $base
    }

    It 'takes the day of the id from the UTC window start and not from the local day' {
        # 03:00 UTC on the 26th is the evening of the 25th in Pacific time.
        (Get-DrillRunId -ScheduleId 'weekly-validation' -WindowStartUtc '2026-10-26T03:00:00Z') | Should -Match '^dr-20261026-'
    }

    It 'takes the day of the id from the UTC window start in a process whose zone is behind UTC, whatever the zone of this machine (TZ reaches a child process on Linux)' {
        $saved = [System.Environment]::GetEnvironmentVariable('TZ')
        try {
            [System.Environment]::SetEnvironmentVariable('TZ', 'America/Los_Angeles')
            $output = @(& $script:PwshPath -NoProfile -Command "Import-Module '$($script:ModulePath)'; Get-DrillRunId -ScheduleId 'weekly-validation' -WindowStartUtc '2026-10-26T03:00:00Z'")
        }
        finally {
            if ($null -eq $saved) { [System.Environment]::SetEnvironmentVariable('TZ', [NullString]::Value) }
            else { [System.Environment]::SetEnvironmentVariable('TZ', $saved) }
        }
        [System.Environment]::GetEnvironmentVariables().Contains('TZ') | Should -Be ($null -ne $saved) -Because 'TZ is given back as it was: removed when it was not set, never left empty (a defined, empty TZ is the zone UTC for every process that this one starts later)'
        $output | Should -HaveCount 1
        $output[0] | Should -Match '^dr-20261026-'
    }

    It 'has the shape dr, eight digits, eight lower-case hex digits, 20 characters, and nothing after it' {
        $id = Get-DrillRunId -ScheduleId 'weekly-validation' -WindowStartUtc '2026-10-25T02:00:00Z'
        ($id -cmatch '^dr-[0-9]{8}-[0-9a-f]{8}\z') | Should -BeTrue
        $id.Length | Should -Be 20
    }

    It 'passes New-DrillRunId and Assert-OrchestratedRunId' {
        $id = Get-DrillRunId -ScheduleId 'weekly-validation' -WindowStartUtc '2026-10-25T02:00:00Z'
        New-DrillRunId -RunId $id | Should -BeExactly $id
        Assert-OrchestratedRunId -RunId $id | Should -BeExactly $id
    }

    It 'does not depend on the culture of the thread: th-TH writes the year 2569 with the current culture' {
        (Invoke-WithCulture -Name 'th-TH' -Script { [datetime]::new(2026, 10, 25).ToString('yyyyMMdd') }) | Should -Be '25691025' -Because 'this machine must apply a culture for the test to mean anything'
        $id = Invoke-WithCulture -Name 'th-TH' -Script { Get-DrillRunId -ScheduleId 'weekly-validation' -WindowStartUtc '2026-10-25T02:00:00Z' }
        $id | Should -BeExactly 'dr-20261025-62a956fd'
    }

    Context 'a window start that is not UTC text of the one form is refused' {
        It 'refuses the DateTime of kind <Kind> with the reason window-not-utc' -ForEach @(
            @{ Kind = 'Local' }
            @{ Kind = 'Unspecified' }
        ) {
            $value = [datetime]::SpecifyKind([datetime]::new(2026, 10, 25, 2, 0, 0), [System.DateTimeKind]$Kind)
            $refusal = Get-Refusal { Get-DrillRunId -ScheduleId 'weekly-validation' -WindowStartUtc $value }
            $refusal.Refused | Should -BeTrue
            $refusal.Id | Should -BeExactly 'DrillRunIdInvalid'
            $refusal.Reason | Should -BeExactly 'window-not-utc'
        }

        It 'refuses a UTC DateTime with a fraction of a second (whole seconds only)' {
            $value = [datetime]::new(2026, 10, 25, 2, 0, 0, [System.DateTimeKind]::Utc).AddTicks(1)
            $refusal = Get-Refusal { Get-DrillRunId -ScheduleId 'weekly-validation' -WindowStartUtc $value }
            $refusal.Id | Should -BeExactly 'DrillRunIdInvalid'
            $refusal.Reason | Should -BeExactly 'window-not-whole-seconds'
        }

        It 'refuses the text <Text> with the reason window-text' -ForEach @(
            @{ Text = '2026-10-25T02:00:00' }
            @{ Text = '2026-10-25T02:00:00+00:00' }
            @{ Text = '2026-10-25T02:00:00.0000000Z' }
            @{ Text = '2026-10-25T02:00:00.5Z' }
            @{ Text = '2026-10-25t02:00:00Z' }
            @{ Text = '2026-10-25T02:00:00z' }
            @{ Text = '2026-10-25 02:00:00Z' }
            @{ Text = '2026-10-25' }
            @{ Text = '2026-02-30T02:00:00Z' }
            @{ Text = '2026-10-25T24:00:00Z' }
            @{ Text = '2026-10-25T02:60:00Z' }
            @{ Text = '' }
            @{ Text = '   ' }
        ) {
            $refusal = Get-Refusal { Get-DrillRunId -ScheduleId 'weekly-validation' -WindowStartUtc $Text }
            $refusal.Id | Should -BeExactly 'DrillRunIdInvalid'
            $refusal.Reason | Should -BeExactly 'window-text'
        }

        It 'refuses a text with a line feed, a leading space, a zero-width space or non-ASCII digits around the valid form' {
            $valid = '2026-10-25T02:00:00Z'
            $arabicDigits = $valid -replace '2026', ([string][char]0x0662 + [char]0x0660 + [char]0x0662 + [char]0x0666)
            foreach ($text in @(($valid + "`n"), (' ' + $valid), ($valid + [char]0x200B), ('2026-10-25T02:00:0' + [char]0x200B + '0Z'), $arabicDigits)) {
                $refusal = Get-Refusal { Get-DrillRunId -ScheduleId 'weekly-validation' -WindowStartUtc $text }
                $refusal.Id | Should -BeExactly 'DrillRunIdInvalid'
                $refusal.Reason | Should -BeExactly 'window-text'
            }
        }

        It 'refuses $null and a value of another type with the reason window-type' {
            (Get-Refusal { Get-DrillRunId -ScheduleId 'weekly-validation' -WindowStartUtc $null }).Reason | Should -BeExactly 'window-type'
            (Get-Refusal { Get-DrillRunId -ScheduleId 'weekly-validation' -WindowStartUtc ([int]5) }).Reason | Should -BeExactly 'window-type'
            (Get-Refusal { Get-DrillRunId -ScheduleId 'weekly-validation' -WindowStartUtc ([datetimeoffset]::new(2026, 10, 25, 2, 0, 0, [timespan]::Zero)) }).Reason | Should -BeExactly 'window-type'
        }
    }

    Context 'the schedule id is an id of at most 80 characters' {
        It 'accepts <Name>' -ForEach @(
            @{ Name = 'one character'; Schedule = 'a' }
            @{ Name = 'digits first'; Schedule = '1abc' }
            @{ Name = 'dots, underscores and hyphens inside'; Schedule = 'Weekly.Validation_1-b' }
            @{ Name = '80 characters'; Schedule = ('a' * 80) }
        ) {
            $runId = Get-DrillRunId -ScheduleId $Schedule -WindowStartUtc '2026-10-25T02:00:00Z'
            ($runId -cmatch '^dr-[0-9]{8}-[0-9a-f]{8}\z') | Should -BeTrue
        }

        It 'refuses <Name> with the reason schedule-id' -ForEach @(
            @{ Name = 'an empty id'; Schedule = '' }
            @{ Name = 'white space only'; Schedule = '  ' }
            @{ Name = 'a bar inside'; Schedule = 'a|b' }
            @{ Name = 'a space inside'; Schedule = 'a b' }
            @{ Name = 'a slash inside'; Schedule = 'a/b' }
            @{ Name = '81 characters'; Schedule = ('a' * 81) }
            @{ Name = 'a hyphen first'; Schedule = '-abc' }
            @{ Name = 'a dot first'; Schedule = '.abc' }
            @{ Name = 'a line feed after the id'; Schedule = "abc`n" }
            @{ Name = 'a zero-width space inside'; Schedule = ('ab' + [char]0x200B + 'c') }
            @{ Name = 'the Kelvin sign in place of a K'; Schedule = ('weekly-' + [char]0x212A) }
            @{ Name = 'a soft hyphen inside'; Schedule = ('ab' + [char]0x00AD + 'c') }
        ) {
            $refusal = Get-Refusal { Get-DrillRunId -ScheduleId $Schedule -WindowStartUtc '2026-10-25T02:00:00Z' }
            $refusal.Id | Should -BeExactly 'DrillRunIdInvalid'
            $refusal.Reason | Should -BeExactly 'schedule-id'
        }

        It 'refuses $null as the schedule id' {
            (Get-Refusal { Get-DrillRunId -ScheduleId $null -WindowStartUtc '2026-10-25T02:00:00Z' }).Reason | Should -BeExactly 'schedule-id'
        }

        It 'never repeats the refused value in its message' {
            $refusal = Get-Refusal { Get-DrillRunId -ScheduleId ('secret-' + [char]0x200B + 'x y') -WindowStartUtc '2026-10-25T02:00:00Z' }
            $refusal.Message | Should -Not -Match 'secret'
        }
    }
}

Describe 'Get-DrillTwinGroupName and Get-DrillTwinGroupPrefix' {
    It 'is rg-forge-dt- followed by the run id' {
        Get-DrillTwinGroupName -RunId 'dr-20261025-62a956fd' | Should -BeExactly 'rg-forge-dt-dr-20261025-62a956fd'
    }

    It 'gives a name of 1 to 90 characters from letters, digits, underscore, parentheses, period and hyphen' {
        $name = Get-DrillTwinGroupName -RunId 'dr-20261025-62a956fd'
        ($name -cmatch '^[A-Za-z0-9_().-]{1,90}\z') | Should -BeTrue
    }

    It 'refuses the run id <Name> with the reason run-id' -ForEach @(
        @{ Name = 'in upper case'; RunId = 'DR-20261025-62A956FD' }
        @{ Name = 'with a final line feed'; RunId = "dr-20261025-62a956fd`n" }
        @{ Name = 'with Arabic-Indic digits'; RunId = ('dr-' + ([string][char]0x0662 * 8) + '-62a956fd') }
        @{ Name = 'with 7 hex digits'; RunId = 'dr-20261025-62a956f' }
        @{ Name = 'with 9 hex digits'; RunId = 'dr-20261025-62a956fd0' }
        @{ Name = 'with a hex digit in upper case'; RunId = 'dr-20261025-62A956fd' }
        @{ Name = 'with a zero-width space'; RunId = ('dr-20261025-62a956f' + [char]0x200B + 'd') }
        @{ Name = 'that is empty'; RunId = '' }
        @{ Name = 'of the legacy form'; RunId = 'drill-1' }
    ) {
        $refusal = Get-Refusal { Get-DrillTwinGroupName -RunId $RunId }
        $refusal.Id | Should -BeExactly 'DrillRunIdInvalid'
        $refusal.Reason | Should -BeExactly 'run-id'
    }

    It 'lists the two twin prefixes, rg-forge-vtwin- first and rg-forge-dt- second, and the dt prefix is the one of the name' {
        $prefix = @(Get-DrillTwinGroupPrefix)
        $prefix | Should -HaveCount 2
        $prefix[0] | Should -BeExactly 'rg-forge-vtwin-'
        $prefix[1] | Should -BeExactly 'rg-forge-dt-'
        (Get-DrillTwinGroupName -RunId 'dr-20261025-62a956fd').StartsWith($prefix[1], [System.StringComparison]::Ordinal) | Should -BeTrue
    }
}

Describe 'Get-ProtectedResourceGroups and Test-ResourceGroupProtected' {
    It 'lists the eight entries of the protected list: one exact name and seven prefixes' {
        $list = @(Get-ProtectedResourceGroups)
        $list | Should -HaveCount 8
        $list | Should -Contain 'rg-forge-dev-001'
        $list | Should -Contain 'rg-forge-cell-*'
        $list | Should -Contain 'rg-forge-hub-*'
        $list | Should -Contain 'rg-forge-platform-*'
        $list | Should -Contain 'rg-forge-connectivity-*'
        $list | Should -Contain 'rg-forge-identity-*'
        $list | Should -Contain 'rg-forge-management-*'
        $list | Should -Contain 'rg-forge-security-*'
    }

    It 'adds the names of -Additional once, without regard to letter case' {
        $list = @(Get-ProtectedResourceGroups -Additional @('rg-prod-core', 'RG-PROD-CORE', 'rg-keep-*'))
        $list | Should -HaveCount 10
        $list | Should -Contain 'rg-prod-core'
        $list | Should -Contain 'rg-keep-*'
        (@($list | Where-Object { [string]::Equals($_, 'rg-prod-core', [System.StringComparison]::OrdinalIgnoreCase) })) | Should -HaveCount 1
    }

    It 'refuses the additional entry <Name>' -ForEach @(
        @{ Name = 'that is empty'; Entry = '' }
        @{ Name = 'with a wildcard in the middle'; Entry = 'rg-*-x' }
        @{ Name = 'with two stars'; Entry = 'rg-x**' }
        @{ Name = 'with a question mark'; Entry = 'rg-x?' }
        @{ Name = 'with a slash'; Entry = 'rg/x' }
        @{ Name = 'with a space'; Entry = 'rg x' }
        @{ Name = 'that is a bare star'; Entry = '*' }
        @{ Name = 'of 91 characters'; Entry = ('a' * 91) }
        @{ Name = 'with a zero-width space'; Entry = ('rg-' + [char]0x200B + 'x') }
    ) {
        $refusal = Get-Refusal { Get-ProtectedResourceGroups -Additional @($Entry) }
        $refusal.Id | Should -BeExactly 'DrillLifecycleInvalid'
        $refusal.Reason | Should -BeExactly 'protected-name'
    }

    It 'accepts an additional entry of 90 characters and one of 90 characters with a star' {
        (@(Get-ProtectedResourceGroups -Additional @(('a' * 90)))) | Should -HaveCount 9
        (@(Get-ProtectedResourceGroups -Additional @((('a' * 90) + '*')))) | Should -HaveCount 9
    }

    It 'protects the exact name <Name> in any letter case' -ForEach @(
        @{ Name = 'rg-forge-dev-001' }
        @{ Name = 'RG-FORGE-DEV-001' }
        @{ Name = 'rg-forge-Dev-001' }
    ) {
        Test-ResourceGroupProtected -Name $Name | Should -BeTrue
    }

    It 'does not protect a longer name that merely starts with an exact entry' {
        Test-ResourceGroupProtected -Name 'rg-forge-dev-001-extra' | Should -BeFalse
    }

    It 'protects a name under the prefix <Prefix>, the prefix alone included, in any letter case' -ForEach @(
        @{ Prefix = 'rg-forge-cell-' }
        @{ Prefix = 'rg-forge-hub-' }
        @{ Prefix = 'rg-forge-platform-' }
        @{ Prefix = 'rg-forge-connectivity-' }
        @{ Prefix = 'rg-forge-identity-' }
        @{ Prefix = 'rg-forge-management-' }
        @{ Prefix = 'rg-forge-security-' }
    ) {
        Test-ResourceGroupProtected -Name ($Prefix + 'prod-eastus') | Should -BeTrue
        Test-ResourceGroupProtected -Name ($Prefix.ToUpperInvariant() + 'PROD') | Should -BeTrue
        Test-ResourceGroupProtected -Name $Prefix | Should -BeTrue
    }

    It 'does not protect the twin groups, a legacy name or another group' {
        Test-ResourceGroupProtected -Name 'rg-forge-dt-dr-20261025-62a956fd' | Should -BeFalse
        Test-ResourceGroupProtected -Name 'rg-forge-vtwin-example' | Should -BeFalse
        Test-ResourceGroupProtected -Name 'rg-other' | Should -BeFalse
        Test-ResourceGroupProtected -Name 'rg-forge-cell' | Should -BeFalse
    }

    It 'protects what -Additional names, exact or by prefix, and nothing else' {
        Test-ResourceGroupProtected -Name 'RG-PROD-CORE' -Additional @('rg-prod-core') | Should -BeTrue
        Test-ResourceGroupProtected -Name 'rg-keep-one' -Additional @('rg-keep-*') | Should -BeTrue
        Test-ResourceGroupProtected -Name 'rg-prod-core2' -Additional @('rg-prod-core') | Should -BeFalse
        Test-ResourceGroupProtected -Name 'rg-prod-core' | Should -BeFalse
    }

    It 'compares in letter case without the culture: the capital I is not folded to a dotless i in Turkish' {
        (Invoke-WithCulture -Name 'tr-TR' -Script { 'RG-FORGE-IDENTITY-PROD'.StartsWith('rg-forge-identity-', [System.StringComparison]::CurrentCultureIgnoreCase) }) | Should -BeFalse -Because 'under tr-TR a current-culture compare must fail for this test to tell the two apart'
        (Invoke-WithCulture -Name 'tr-TR' -Script { Test-ResourceGroupProtected -Name 'RG-FORGE-IDENTITY-PROD' }) | Should -BeTrue
    }

    It 'treats a name that cannot be classified as protected (fail closed): <Name>' -ForEach @(
        @{ Name = 'a zero-width space inside the prefix'; Value = ('rg-forge' + [char]0x200B + '-vtwin-x') }
        @{ Name = 'a soft hyphen'; Value = ('rg-forge-dt-' + [char]0x00AD + 'x') }
        @{ Name = 'a trailing space'; Value = 'rg-forge-dt-x ' }
        @{ Name = 'a final line feed'; Value = "rg-forge-dt-x`n" }
        @{ Name = 'a wildcard'; Value = 'rg-forge-dt-*' }
        @{ Name = 'a slash'; Value = 'rg-forge-dt-x/y' }
        @{ Name = '91 characters'; Value = ('a' * 91) }
        @{ Name = 'an empty name'; Value = '' }
        @{ Name = 'white space only'; Value = '   ' }
    ) {
        Test-ResourceGroupProtected -Name $Value | Should -BeTrue
    }

    It 'treats $null as protected' {
        Test-ResourceGroupProtected -Name $null | Should -BeTrue
    }

    It 'accepts a name of 90 characters as a name (not protected)' {
        Test-ResourceGroupProtected -Name ('a' * 90) | Should -BeFalse
    }
}

Describe 'Get-DrillApiVersion' {
    It 'gives <Expected> for <Name>' -ForEach @(
        @{ Name = 'jobs'; Expected = '2026-07-01' }
        @{ Name = 'computeUsages'; Expected = '2026-04-01' }
        @{ Name = 'costQuery'; Expected = '2026-06-01' }
        @{ Name = 'costQueryPrevious'; Expected = '2025-03-01' }
        @{ Name = 'budgets'; Expected = '2026-06-01' }
        @{ Name = 'actionGroups'; Expected = '2021-09-01' }
        @{ Name = 'scheduledQueryRules'; Expected = '2021-08-01' }
        @{ Name = 'tags'; Expected = '2021-04-01' }
        @{ Name = 'resourceList'; Expected = '2021-04-01' }
        @{ Name = 'recoveryServicesItems'; Expected = '2026-10-01' }
        @{ Name = 'dataProtectionInstances'; Expected = '2026-07-01' }
        @{ Name = 'providerOperations'; Expected = '2022-04-01' }
        @{ Name = 'deploymentStacks'; Expected = '2025-07-01' }
        @{ Name = 'providers'; Expected = '2021-04-01' }
        @{ Name = 'roleDefinitions'; Expected = '2022-04-01' }
        @{ Name = 'roleAssignments'; Expected = '2022-04-01' }
        @{ Name = 'workspaceRead'; Expected = '2026-03-01' }
        @{ Name = 'resourceGroups'; Expected = '2021-04-01' }
    ) {
        Get-DrillApiVersion -Name $Name | Should -BeExactly $Expected
    }

    It 'refuses a name that is not in the table, in any other letter case, or with an invisible character' {
        foreach ($name in @('nothing', 'Jobs', 'JOBS', ('jobs' + [char]0x200B), '', 'jobs ')) {
            $refusal = Get-Refusal { Get-DrillApiVersion -Name $name }
            $refusal.Id | Should -BeExactly 'DrillApiVersionUnknown'
        }
    }

    It 'holds only values of the form yyyy-MM-dd or yyyy-MM-dd-preview' {
        foreach ($name in @(Get-DrillApiVersionName)) {
            (Get-DrillApiVersion -Name $name) | Should -MatchExactly '^[0-9]{4}-[0-9]{2}-[0-9]{2}(-preview)?$'
        }
    }

    It 'lists the names it knows, each once, and each resolves' {
        $names = @(Get-DrillApiVersionName)
        $names.Count | Should -BeGreaterOrEqual 16
        @($names | Select-Object -Unique).Count | Should -Be $names.Count
    }

    # The help says that the names come in the order of the table, and the table is the order in which the entries were added.
    It 'lists the 18 names in the order of the table, not sorted' {
        $expected = @('jobs', 'computeUsages', 'costQuery', 'costQueryPrevious', 'budgets', 'actionGroups', 'scheduledQueryRules', 'tags', 'resourceList', 'recoveryServicesItems', 'dataProtectionInstances', 'providerOperations', 'deploymentStacks', 'providers', 'roleDefinitions', 'roleAssignments', 'workspaceRead', 'resourceGroups')
        @(Get-DrillApiVersionName) | Should -Be $expected
        $expected.Count | Should -Be 18
        ($expected -join ',') | Should -Not -BeExactly (($expected | Sort-Object) -join ',')
    }

    It 'gives the workspace read the api-version that the helper ScanQuery uses for its own read of a workspace' {
        $helper = [System.IO.File]::ReadAllText((Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'lib' 'ScanQuery.psm1'))
        $helperVersion = [regex]::Match($helper, '\$script:WorkspaceApiVersion\s*=\s*''(?<v>[^'']+)''').Groups['v'].Value
        $helperVersion | Should -Not -BeNullOrEmpty
        Get-DrillApiVersion -Name 'workspaceRead' | Should -BeExactly $helperVersion
    }
}

Describe 'ConvertTo-TagInstantText' {
    BeforeAll {
        # The clock reads that a body can make, found in its syntax tree: the commands Get-Date and Start-Sleep and the members Now, UtcNow and Today of any type.
        function Get-ClockRead {
            param([Parameter(Mandatory)][string]$Text)
            $parseErrors = $null
            $tree = [System.Management.Automation.Language.Parser]::ParseInput($Text, [ref]$null, [ref]$parseErrors)
            if (@($parseErrors).Count -gt 0) { throw 'The text does not parse and cannot be scanned.' }
            $found = [System.Collections.Generic.List[string]]::new()
            foreach ($command in @($tree.FindAll({ param($n) $n -is [System.Management.Automation.Language.CommandAst] }, $true))) {
                $commandName = $command.GetCommandName()
                if ($commandName -in @('Get-Date', 'Start-Sleep')) { $found.Add($commandName) }
            }
            foreach ($member in @($tree.FindAll({ param($n) $n -is [System.Management.Automation.Language.MemberExpressionAst] }, $true))) {
                if ($member.Member -is [System.Management.Automation.Language.StringConstantExpressionAst] -and $member.Member.Value -in @('Now', 'UtcNow', 'Today')) { $found.Add($member.Member.Value) }
            }
            $found.ToArray()
        }
    }

    Context 'what it is' {
        It 'is a function that the module exports and that is declared to give a string' {
            $command = Get-Command -Name 'ConvertTo-TagInstantText' -Module 'DrillLifecycle.Common' -ErrorAction Stop
            $command.CommandType | Should -Be 'Function'
            @($command.OutputType.Type) | Should -Contain ([string])
        }

        It 'has the one parameter -Value, which is mandatory and takes $null, the empty text and an empty collection without a binding error' {
            $command = Get-Command -Name 'ConvertTo-TagInstantText' -Module 'DrillLifecycle.Common' -ErrorAction Stop
            $own = @($command.Parameters.Keys | Where-Object { $_ -cnotin [System.Management.Automation.Cmdlet]::CommonParameters })
            $own | Should -Be @('Value')
            @($command.Parameters['Value'].Attributes | Where-Object { $_ -is [System.Management.Automation.ParameterAttribute] })[0].Mandatory | Should -BeTrue
            { ConvertTo-TagInstantText -Value $null } | Should -Not -Throw
            { ConvertTo-TagInstantText -Value '' } | Should -Not -Throw
            { ConvertTo-TagInstantText -Value @() } | Should -Not -Throw
        }

        It 'says in its help why a DateTime has to be read: the wrappers return ConvertFrom-Json output' {
            $help = Get-Help -Name 'ConvertTo-TagInstantText' -Full | Out-String
            foreach ($word in @('ConvertFrom-Json', 'Invoke-ScanAzRest', 'Invoke-ScanAzGraph', 'Invoke-ScanLogQuery')) {
                $help | Should -Match ([regex]::Escape($word))
            }
        }
    }

    Context 'a text of the one form yyyy-MM-ddTHH:mm:ssZ that is a real instant' {
        It 'gives back <Name> as the same text' -ForEach @(
            @{ Name = 'an ordinary instant'; Text = '2026-11-10T09:00:00Z' }
            @{ Name = 'midnight on New Year'; Text = '2026-01-01T00:00:00Z' }
            @{ Name = 'the leap day'; Text = '2024-02-29T23:59:59Z' }
            @{ Name = 'the last second of a year'; Text = '2026-12-31T23:59:59Z' }
            @{ Name = 'the first instant of the calendar'; Text = '0001-01-01T00:00:00Z' }
            @{ Name = 'the last instant of the calendar'; Text = '9999-12-31T23:59:59Z' }
        ) {
            $result = ConvertTo-TagInstantText -Value $Text
            $result | Should -BeOfType [string]
            $result | Should -BeExactly $Text
        }
    }

    Context 'a DateTime: only one of kind Utc and whole seconds is an instant (ConvertFrom-Json makes one of a text that ends in Z)' {
        It 'gives the text of <Name>' -ForEach @(
            @{ Name = 'an ordinary instant'; Parts = @(2026, 11, 10, 9, 0, 0); Expected = '2026-11-10T09:00:00Z' }
            @{ Name = 'an hour after noon (24-hour clock)'; Parts = @(2026, 11, 10, 23, 59, 59); Expected = '2026-11-10T23:59:59Z' }
            @{ Name = 'the leap day'; Parts = @(2024, 2, 29, 12, 30, 45); Expected = '2024-02-29T12:30:45Z' }
            @{ Name = 'the first instant of the calendar'; Parts = @(1, 1, 1, 0, 0, 0); Expected = '0001-01-01T00:00:00Z' }
            @{ Name = 'the last second of the calendar'; Parts = @(9999, 12, 31, 23, 59, 59); Expected = '9999-12-31T23:59:59Z' }
        ) {
            $value = [datetime]::new($Parts[0], $Parts[1], $Parts[2], $Parts[3], $Parts[4], $Parts[5], [System.DateTimeKind]::Utc)
            $result = ConvertTo-TagInstantText -Value $value
            $result | Should -BeOfType [string]
            $result | Should -BeExactly $Expected
            ConvertTo-TagInstantText -Value $result | Should -BeExactly $Expected
        }

        It 'gives the same text for what ConvertFrom-Json makes of the text (on pwsh 7.4 and later a DateTime of kind Utc) as for the text itself' {
            $read = ConvertFrom-Json -InputObject '{"expires":"2026-11-10T09:00:00Z"}'
            ConvertTo-TagInstantText -Value $read.expires | Should -BeExactly '2026-11-10T09:00:00Z'
        }

        It 'gives $null for a DateTime of kind Utc that has a fraction of a second (<Name>): the text had one and ConvertFrom-Json kept it' -ForEach @(
            @{ Name = 'one tick'; Ticks = 1L }
            @{ Name = 'half a second'; Ticks = 5000000L }
            @{ Name = 'all but one tick of a second'; Ticks = 9999999L }
        ) {
            $value = [datetime]::new(2026, 11, 10, 9, 0, 0, [System.DateTimeKind]::Utc).AddTicks($Ticks)
            ConvertTo-TagInstantText -Value $value | Should -BeNull
        }

        It 'gives $null for a DateTime of kind <Name>: it is never converted, because the zone it was read in is not known' -ForEach @(
            @{ Name = 'Local'; Kind = 'Local'; ToLocal = $false }
            @{ Name = 'Unspecified'; Kind = 'Unspecified'; ToLocal = $false }
            @{ Name = 'Local, made from the Utc one with ToLocalTime()'; Kind = 'Utc'; ToLocal = $true }
        ) {
            $utc = [datetime]::new(2026, 11, 10, 9, 0, 0, [System.DateTimeKind]::Utc)
            $value = if ($ToLocal) { $utc.ToLocalTime() } else { [datetime]::SpecifyKind($utc, [System.DateTimeKind]$Kind) }
            ConvertTo-TagInstantText -Value $value | Should -BeNull
        }

        It 'gives $null for a DateTimeOffset (<Name>)' -ForEach @(
            @{ Name = 'an offset of zero'; Hours = 0 }
            @{ Name = 'an offset of one hour'; Hours = 1 }
        ) {
            $value = [datetimeoffset]::new(2026, 11, 10, 9, 0, 0, [timespan]::FromHours($Hours))
            ConvertTo-TagInstantText -Value $value | Should -BeNull
        }

        It 'gives $null for what ConvertFrom-Json makes of <Name>: a reader that takes any DateTime would let it pass' -ForEach @(
            @{ Name = 'an offset of zero'; Text = '2026-11-10T09:00:00+00:00' }
            @{ Name = 'an offset of minus eight hours (read as local time)'; Text = '2026-11-10T01:00:00-08:00' }
            @{ Name = 'a text without a zone'; Text = '2026-11-10T09:00:00' }
            @{ Name = 'a fraction of a second'; Text = '2026-11-10T09:00:00.5Z' }
        ) {
            $read = ConvertFrom-Json -InputObject ('{"expires":"' + $Text + '"}')
            ConvertTo-TagInstantText -Value $read.expires | Should -BeNull
        }
    }

    Context 'a text that is not the one form' {
        It 'gives $null for <Name>' -ForEach @(
            @{ Name = 'an offset of zero'; Text = '2026-11-10T09:00:00+00:00' }
            @{ Name = 'an offset of minus eight hours'; Text = '2026-11-10T01:00:00-08:00' }
            @{ Name = 'an offset without a colon'; Text = '2026-11-10T09:00:00+0000' }
            @{ Name = 'a text without a zone'; Text = '2026-11-10T09:00:00' }
            @{ Name = 'a fraction of a second'; Text = '2026-11-10T09:00:00.5Z' }
            @{ Name = 'a fraction of zero seconds'; Text = '2026-11-10T09:00:00.0000000Z' }
            @{ Name = 'a lower-case t'; Text = '2026-11-10t09:00:00Z' }
            @{ Name = 'a lower-case z'; Text = '2026-11-10T09:00:00z' }
            @{ Name = 'a space in place of the T'; Text = '2026-11-10 09:00:00Z' }
            @{ Name = 'a date without a time'; Text = '2026-11-10' }
            @{ Name = 'a time without seconds'; Text = '2026-11-10T09:00Z' }
            @{ Name = 'a month of one digit'; Text = '2026-1-10T09:00:00Z' }
            @{ Name = 'the basic form without separators'; Text = '20261110T090000Z' }
            @{ Name = 'an HTTP date'; Text = 'Tue, 10 Nov 2026 09:00:00 GMT' }
            @{ Name = 'a date in the order of the United States'; Text = '11/10/2026 09:00:00' }
            @{ Name = 'two instants side by side'; Text = '2026-11-10T09:00:00Z2026-11-10T09:00:00Z' }
            @{ Name = 'the letter Z alone'; Text = 'Z' }
            @{ Name = 'a word'; Text = 'never' }
            @{ Name = 'the empty text'; Text = '' }
            @{ Name = 'blanks only'; Text = '   ' }
        ) {
            ConvertTo-TagInstantText -Value $Text | Should -BeNull
        }

        It 'gives $null for <Name>, which has the form but is not a real instant' -ForEach @(
            @{ Name = 'the 30th of February'; Text = '2026-02-30T00:00:00Z' }
            @{ Name = 'the 29th of February of a year that is not a leap year'; Text = '2026-02-29T00:00:00Z' }
            @{ Name = 'the 31st of April'; Text = '2026-04-31T00:00:00Z' }
            @{ Name = 'month 13'; Text = '2026-13-01T00:00:00Z' }
            @{ Name = 'month 0'; Text = '2026-00-10T00:00:00Z' }
            @{ Name = 'day 0'; Text = '2026-11-00T00:00:00Z' }
            @{ Name = 'hour 24'; Text = '2026-11-10T24:00:00Z' }
            @{ Name = 'minute 60'; Text = '2026-11-10T09:60:00Z' }
            @{ Name = 'second 60'; Text = '2026-11-10T23:59:60Z' }
            @{ Name = 'year 0'; Text = '0000-01-01T00:00:00Z' }
        ) {
            ConvertTo-TagInstantText -Value $Text | Should -BeNull
        }

        It 'gives $null for the valid text with <Name>' -ForEach @(
            @{ Name = 'a line feed after it'; Text = "2026-11-10T09:00:00Z`n" }
            @{ Name = 'a carriage return and a line feed after it'; Text = "2026-11-10T09:00:00Z`r`n" }
            @{ Name = 'a space after it'; Text = '2026-11-10T09:00:00Z ' }
            @{ Name = 'a space before it'; Text = ' 2026-11-10T09:00:00Z' }
            @{ Name = 'a tab before it'; Text = "`t2026-11-10T09:00:00Z" }
            @{ Name = 'a zero-width space after it'; Text = ('2026-11-10T09:00:00Z' + [char]0x200B) }
            @{ Name = 'a zero-width space inside it'; Text = ('2026-11-10T09:00:0' + [char]0x200B + '0Z') }
            @{ Name = 'a byte order mark before it'; Text = ([string][char]0xFEFF + '2026-11-10T09:00:00Z') }
            @{ Name = 'a null character after it'; Text = ('2026-11-10T09:00:00Z' + [char]0) }
            @{ Name = 'Arabic-Indic digits in place of the year'; Text = ('2026-11-10T09:00:00Z' -replace '2026', ([string][char]0x0662 + [char]0x0660 + [char]0x0662 + [char]0x0666)) }
            @{ Name = 'a full-width digit in place of the 9'; Text = ('2026-11-10T09:00:00Z'.Replace('9', [string][char]0xFF19)) }
        ) {
            ConvertTo-TagInstantText -Value $Text | Should -BeNull
        }
    }

    Context 'a value that is neither a text nor a DateTime' {
        It 'gives $null for $null' {
            ConvertTo-TagInstantText -Value $null | Should -BeNull
        }

        It 'gives $null for <Name>' -ForEach @(
            @{ Name = 'an integer'; Value = 5 }
            @{ Name = 'the seconds since 1970 as a number'; Value = 1762765200L }
            @{ Name = 'a double'; Value = 1.5 }
            @{ Name = 'a decimal'; Value = [decimal]1 }
            @{ Name = 'a big integer'; Value = [bigint]1 }
            @{ Name = 'a character'; Value = [char]'Z' }
            @{ Name = 'true'; Value = $true }
            @{ Name = 'false'; Value = $false }
            @{ Name = 'a hashtable'; Value = @{ expires = '2026-11-10T09:00:00Z' } }
            @{ Name = 'an empty hashtable'; Value = @{} }
            @{ Name = 'a custom object that holds the valid text'; Value = [pscustomobject]@{ expires = '2026-11-10T09:00:00Z' } }
            @{ Name = 'an array that holds the valid text'; Value = @('2026-11-10T09:00:00Z') }
            @{ Name = 'an empty array'; Value = @() }
            @{ Name = 'a guid'; Value = [guid]::Empty }
            @{ Name = 'a time span'; Value = [timespan]::FromHours(1) }
            @{ Name = 'a uri that holds the valid text'; Value = [uri]'https://example.invalid/2026-11-10T09:00:00Z' }
            @{ Name = 'a script block'; Value = { '2026-11-10T09:00:00Z' } }
            @{ Name = 'DBNull'; Value = [System.DBNull]::Value }
            @{ Name = 'a type'; Value = [string] }
        ) {
            ConvertTo-TagInstantText -Value $Value | Should -BeNull
        }

        It 'does not turn an object into text to read it: <Name>' -ForEach @(
            @{ Name = 'a string builder that holds the valid text'; Kind = 'builder' }
            @{ Name = 'an object whose ToString() gives the valid text'; Kind = 'script method' }
        ) {
            if ($Kind -ceq 'builder') { $object = [System.Text.StringBuilder]::new('2026-11-10T09:00:00Z') }
            else {
                $object = [pscustomobject]@{ a = 1 }
                $object | Add-Member -MemberType ScriptMethod -Name 'ToString' -Value { '2026-11-10T09:00:00Z' } -Force
            }
            ConvertTo-TagInstantText -Value $object | Should -BeNull
        }
    }

    Context 'it says one thing for each call and never throws' {
        It 'gives exactly one object for each call, $null included (a loop that collects the answers keeps them in step with its inputs)' {
            $values = [System.Collections.Generic.List[object]]::new()
            foreach ($value in @('2026-11-10T09:00:00Z', 'not a date', '', $null, 5, @{ a = 1 }, @(), [datetime]::new(2026, 11, 10, 9, 0, 0, [System.DateTimeKind]::Utc), [datetime]::new(2026, 11, 10, 9, 0, 0, [System.DateTimeKind]::Local))) { $values.Add($value) }
            $counts = foreach ($value in $values) { @(ConvertTo-TagInstantText -Value $value).Count }
            @($counts).Count | Should -Be $values.Count
            @($counts | Where-Object { $_ -ne 1 }).Count | Should -Be 0
        }

        It 'does not throw for a value of any kind, a ToString() that throws and a text of a million characters included' {
            $hostile = [pscustomobject]@{ a = 1 }
            $hostile | Add-Member -MemberType ScriptMethod -Name 'ToString' -Value { throw 'ToString() must not be called' } -Force
            $values = [System.Collections.Generic.List[object]]::new()
            foreach ($value in @($hostile, @{ a = 1 }, { 1 }, [double]::NaN, [datetime]::MinValue, [datetime]::MaxValue, [datetime]::SpecifyKind([datetime]::MaxValue, [System.DateTimeKind]::Utc), [char]0, ('2026-11-10T09:00:00Z' + ('0' * 1000000)), [System.Management.Automation.ErrorRecord]::new([System.Exception]::new('x'), 'id', [System.Management.Automation.ErrorCategory]::NotSpecified, $null))) { $values.Add($value) }
            foreach ($value in $values) { { ConvertTo-TagInstantText -Value $value } | Should -Not -Throw }
        }

        It 'gives $null, and does not throw, when the reader that it relies on fails with an exception that it does not know: an invalid operation' {
            Mock -ModuleName 'DrillLifecycle.Common' -CommandName 'ConvertTo-WindowInstant' -MockWith { throw [System.InvalidOperationException]::new('the reader failed') }
            { ConvertTo-TagInstantText -Value '2026-11-10T09:00:00Z' } | Should -Not -Throw
            ConvertTo-TagInstantText -Value '2026-11-10T09:00:00Z' | Should -BeNull
        }

        It 'gives $null, and does not throw, when the reader that it relies on fails with an exception that it does not know: a null reference' {
            Mock -ModuleName 'DrillLifecycle.Common' -CommandName 'ConvertTo-WindowInstant' -MockWith { throw [System.NullReferenceException]::new('the reader failed') }
            { ConvertTo-TagInstantText -Value ([datetime]::new(2026, 11, 10, 9, 0, 0, [System.DateTimeKind]::Utc)) } | Should -Not -Throw
            ConvertTo-TagInstantText -Value ([datetime]::new(2026, 11, 10, 9, 0, 0, [System.DateTimeKind]::Utc)) | Should -BeNull
        }
    }

    Context 'the culture of the thread changes nothing' {
        It 'gives the same answers under <Label>' -ForEach @(
            @{ Culture = 'tr-TR'; Calendar = ''; Label = 'tr-TR'; Probe = { 'I'.ToLower() }; Applied = [string][char]0x0131 }
            @{ Culture = 'th-TH'; Calendar = ''; Label = 'th-TH'; Probe = { [datetime]::new(2026, 11, 10).ToString('yyyy') }; Applied = '2569' }
            @{ Culture = 'ar-SA'; Calendar = 'UmAlQuraCalendar'; Label = 'ar-SA, counted by the UmAlQuraCalendar'; Probe = { [datetime]::new(2026, 11, 10).ToString('yyyy') }; Applied = '1448' }
            @{ Culture = 'fi-FI'; Calendar = ''; Label = 'fi-FI'; Probe = { [datetime]::new(2026, 11, 10, 9, 0, 0).ToString('HH:mm') }; Applied = '09.00' }
        ) {
            if ($Calendar -cne '' -and $null -eq (Get-TestCulture -Name $Culture -Calendar $Calendar)) { Set-ItResult -Skipped -Because "this machine lists no $Calendar for $Culture; the th-TH row proves the same rule here"; return }
            (Invoke-WithCulture -Name $Culture -Calendar $Calendar -Script $Probe) | Should -BeExactly $Applied -Because 'this machine must apply the culture for the test to mean anything'
            $answers = Invoke-WithCulture -Name $Culture -Calendar $Calendar -Script {
                $utc = [datetime]::new(2026, 11, 10, 9, 0, 0, [System.DateTimeKind]::Utc)
                $local = [datetime]::SpecifyKind($utc, [System.DateTimeKind]::Local)
                $list = [System.Collections.Generic.List[string]]::new()
                foreach ($value in @('2026-11-10T09:00:00Z', '2024-02-29T23:59:59Z', $utc, '2026-02-30T00:00:00Z', '2026-11-10t09:00:00z', $local)) {
                    $answer = ConvertTo-TagInstantText -Value $value
                    $list.Add($(if ($null -eq $answer) { '<null>' } else { $answer }))
                }
                $list -join '|'
            }
            $answers | Should -BeExactly '2026-11-10T09:00:00Z|2024-02-29T23:59:59Z|2026-11-10T09:00:00Z|<null>|<null>|<null>'
        }
    }

    Context 'it reads no clock' {
        It 'the scan of a body finds <Name>' -ForEach @(
            @{ Name = '[datetime]::UtcNow'; Body = '[datetime]::UtcNow' }
            @{ Name = '[System.DateTime]::Now'; Body = '[System.DateTime]::Now' }
            @{ Name = '[datetimeoffset]::UtcNow'; Body = '[datetimeoffset]::UtcNow' }
            @{ Name = '[datetime]::Today'; Body = '[datetime]::Today' }
            @{ Name = 'Get-Date'; Body = '(Get-Date).Ticks' }
            @{ Name = 'Start-Sleep'; Body = 'Start-Sleep -Milliseconds 1' }
        ) {
            @(Get-ClockRead -Text $Body).Count | Should -BeGreaterThan 0
        }

        It 'neither ConvertTo-TagInstantText nor the reader that it relies on contains a clock read' {
            $parseErrors = $null
            $tree = [System.Management.Automation.Language.Parser]::ParseFile($script:ModulePath, [ref]$null, [ref]$parseErrors)
            @($parseErrors).Count | Should -Be 0
            foreach ($functionName in @('ConvertTo-TagInstantText', 'ConvertTo-WindowInstant')) {
                $function = $tree.Find({ param($node) $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and [string]::Equals($node.Name, $functionName, [System.StringComparison]::Ordinal) }, $true)
                $function | Should -Not -BeNull -Because "$functionName must be in the module"
                @(Get-ClockRead -Text $function.Extent.Text) | Should -BeNullOrEmpty -Because "$functionName must read no clock"
            }
        }
    }

    Context 'the writer of the expiry' {
        It 'reads the expiry that Get-ForgeRunTag writes, straight and after the trip through JSON that a wrapper makes' {
            $now = [datetime]::new(2026, 11, 10, 9, 0, 0, [System.DateTimeKind]::Utc)
            $written = Get-ForgeRunTag -RunId 'dr-20261110-0a1b2c3d' -TtlMinutes 90 -Now $now
            ConvertTo-TagInstantText -Value $written['forge-expires-utc'] | Should -BeExactly '2026-11-10T10:30:00Z'
            $viaJson = ConvertFrom-Json -InputObject (ConvertTo-Json -InputObject $written -Compress)
            ConvertTo-TagInstantText -Value $viaJson.'forge-expires-utc' | Should -BeExactly '2026-11-10T10:30:00Z'
        }
    }
}

Describe 'New-DrillCallContext' {
    It 'has the three members DeadlineUtc, SubscriptionId and WorkspaceResourceId, and the empty text for the ones not given' {
        $deadline = [datetime]::new(2026, 10, 25, 3, 0, 0, [System.DateTimeKind]::Utc)
        $context = New-DrillCallContext -DeadlineUtc $deadline
        $context | Should -BeOfType [pscustomobject]
        @($context.PSObject.Properties.Name) | Should -Be @('DeadlineUtc', 'SubscriptionId', 'WorkspaceResourceId')
        $context.DeadlineUtc | Should -Be $deadline
        $context.DeadlineUtc.Kind | Should -Be ([System.DateTimeKind]::Utc)
        $context.SubscriptionId | Should -BeExactly ''
        $context.WorkspaceResourceId | Should -BeExactly ''
    }

    It 'carries the subscription and the workspace that it is given' {
        $workspace = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-example/providers/Microsoft.OperationalInsights/workspaces/log-example'
        $context = New-DrillCallContext -DeadlineUtc ([datetime]::UtcNow.AddMinutes(5)) -SubscriptionId '00000000-0000-0000-0000-000000000000' -WorkspaceResourceId $workspace
        $context.SubscriptionId | Should -BeExactly '00000000-0000-0000-0000-000000000000'
        $context.WorkspaceResourceId | Should -BeExactly $workspace
    }

    It 'converts a local deadline to UTC and refuses one of unspecified kind' {
        $local = [datetime]::SpecifyKind([datetime]::new(2026, 10, 25, 3, 0, 0, [System.DateTimeKind]::Utc), [System.DateTimeKind]::Utc).ToLocalTime()
        $context = New-DrillCallContext -DeadlineUtc $local
        $context.DeadlineUtc.Kind | Should -Be ([System.DateTimeKind]::Utc)
        $context.DeadlineUtc | Should -Be ([datetime]::new(2026, 10, 25, 3, 0, 0, [System.DateTimeKind]::Utc))
        $unspecified = [datetime]::SpecifyKind([datetime]::new(2026, 10, 25, 3, 0, 0), [System.DateTimeKind]::Unspecified)
        $refusal = Get-Refusal { New-DrillCallContext -DeadlineUtc $unspecified }
        $refusal.Id | Should -BeExactly 'DrillLifecycleInvalid'
        $refusal.Reason | Should -BeExactly 'deadline-kind'
    }

    It 'refuses the subscription id <Name> with the reason subscription-id' -ForEach @(
        @{ Name = 'that is not a GUID'; Value = 'sub-1' }
        @{ Name = 'with a final line feed'; Value = "00000000-0000-0000-0000-000000000000`n" }
        @{ Name = 'with a zero-width space'; Value = ('0000000' + [char]0x200B + '0-0000-0000-0000-000000000000') }
        @{ Name = 'of braces'; Value = '{00000000-0000-0000-0000-000000000000}' }
    ) {
        $refusal = Get-Refusal { New-DrillCallContext -DeadlineUtc ([datetime]::UtcNow.AddMinutes(1)) -SubscriptionId $Value }
        $refusal.Id | Should -BeExactly 'DrillLifecycleInvalid'
        $refusal.Reason | Should -BeExactly 'subscription-id'
    }

    It 'refuses the workspace id <Name> with the reason workspace-id' -ForEach @(
        @{ Name = 'that is a name only'; Value = 'log-example' }
        @{ Name = 'of another provider'; Value = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-example/providers/Microsoft.Storage/storageAccounts/stexample' }
        @{ Name = 'with a missing group'; Value = '/subscriptions/00000000-0000-0000-0000-000000000000/providers/Microsoft.OperationalInsights/workspaces/log-example' }
        @{ Name = 'with a segment after the name'; Value = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-example/providers/Microsoft.OperationalInsights/workspaces/log-example/tables/x' }
        @{ Name = 'with a final line feed'; Value = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-example/providers/Microsoft.OperationalInsights/workspaces/log-example`n" }
    ) {
        $refusal = Get-Refusal { New-DrillCallContext -DeadlineUtc ([datetime]::UtcNow.AddMinutes(1)) -WorkspaceResourceId $Value }
        $refusal.Id | Should -BeExactly 'DrillLifecycleInvalid'
        $refusal.Reason | Should -BeExactly 'workspace-id'
    }

    It 'accepts the workspace id in the letter case that Resource Graph prints, with the Turkish culture in force' {
        $lower = '/subscriptions/00000000-0000-0000-0000-000000000000/resourcegroups/rg-example/providers/microsoft.operationalinsights/workspaces/log-example'
        (Invoke-WithCulture -Name 'tr-TR' -Script { (New-DrillCallContext -DeadlineUtc ([datetime]::UtcNow.AddMinutes(1)) -WorkspaceResourceId $lower).WorkspaceResourceId }) | Should -BeExactly $lower
        $upper = $lower.ToUpperInvariant()
        (Invoke-WithCulture -Name 'tr-TR' -Script { (New-DrillCallContext -DeadlineUtc ([datetime]::UtcNow.AddMinutes(1)) -WorkspaceResourceId $upper).WorkspaceResourceId }) | Should -BeExactly $upper
    }

    # The bounds of the name of a workspace (4 to 63 characters), both sides of both edges.
    It 'takes a workspace name of <Length> characters: <Verdict>' -ForEach @(
        @{ Length = 3; Verdict = 'refused' }
        @{ Length = 4; Verdict = 'accepted' }
        @{ Length = 63; Verdict = 'accepted' }
        @{ Length = 64; Verdict = 'refused' }
    ) {
        $id = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-example/providers/Microsoft.OperationalInsights/workspaces/' + ('a' * $Length)
        $refusal = Get-Refusal { New-DrillCallContext -DeadlineUtc ([datetime]::UtcNow.AddMinutes(1)) -WorkspaceResourceId $id }
        if ($Verdict -ceq 'accepted') { $refusal.Refused | Should -BeFalse }
        else {
            $refusal.Refused | Should -BeTrue
            $refusal.Reason | Should -BeExactly 'workspace-id'
        }
    }
}

Describe 'New-LifecycleEvent' {
    Context 'the shape of every event' {
        It 'is one line of JSON that starts with the schema, the type and the severity, in that order' {
            $line = New-LifecycleEvent -Type 'drill.heartbeat' -Severity 'info' -Field (New-HeartbeatField)
            $line | Should -BeOfType [string]
            $line.Contains("`n") | Should -BeFalse
            $line.Contains("`r") | Should -BeFalse
            $line.StartsWith('{"schema":"forge.lifecycle/1","type":"drill.heartbeat","severity":"info",', [System.StringComparison]::Ordinal) | Should -BeTrue
            $line | Should -BeExactly '{"schema":"forge.lifecycle/1","type":"drill.heartbeat","severity":"info","runId":"dr-20261025-62a956fd","claimedUtc":"2026-10-25T02:00:07Z","heartbeatUtc":"2026-10-25T02:10:07Z","expiresUtc":"2026-10-25T03:10:07Z"}'
        }

        It 'uses the severity info when none is given' {
            $line = New-LifecycleEvent -Type 'schedule.tick'
            $line | Should -BeExactly '{"schema":"forge.lifecycle/1","type":"schedule.tick","severity":"info"}'
        }

        It 'writes the members of a context event in the order of the schema and an unordered table in ordinal order' {
            $field = @{ planned = 30; cap = 25; reason = 'max-deletions' }
            $line = New-LifecycleEvent -Type 'sweep.refused' -Severity 'high' -Field $field
            $line | Should -BeExactly '{"schema":"forge.lifecycle/1","type":"sweep.refused","severity":"high","reason":"max-deletions","cap":25,"planned":30}'
        }

        It 'gives the same line for the same input' {
            (New-LifecycleEvent -Type 'drill.heartbeat' -Field (New-HeartbeatField)) | Should -BeExactly (New-LifecycleEvent -Type 'drill.heartbeat' -Field (New-HeartbeatField))
        }
    }

    Context 'every one of the eleven types validates against the schema file, judged by Test-Json on its own' {
        It 'accepts <Type> with <Severity>' -ForEach @(
            @{ Type = 'schedule.tick'; Severity = 'info'; Field = @{ scheduleCount = 2; windowCount = 1; startedCount = 1 } }
            @{ Type = 'schedule.tick'; Severity = 'info'; Field = @{} }
            @{ Type = 'drill.started'; Severity = 'info'; Field = 'started' }
            @{ Type = 'drill.started'; Severity = 'info'; Field = 'started-runner' }
            @{ Type = 'drill.heartbeat'; Severity = 'info'; Field = 'heartbeat' }
            @{ Type = 'drill.skipped'; Severity = 'warning'; Field = @{ reason = 'duplicate-trigger'; scheduleId = 'weekly-validation'; windowStartUtc = '2026-10-25T02:00:00Z' } }
            @{ Type = 'drill.completed'; Severity = 'info'; Field = @{ runId = 'dr-20261025-62a956fd'; overall = 'pass'; score = 87.5; durationSeconds = 1234 } }
            @{ Type = 'drill.regressed'; Severity = 'warning'; Field = @{ runId = 'dr-20261025-62a956fd'; scheduleId = 'weekly-validation'; current = 71; baseline = 88; drop = 17; points = 10 } }
            @{ Type = 'drill.cost'; Severity = 'info'; Field = @{ runId = 'dr-20261025-62a956fd'; scheduleId = 'weekly-validation'; state = 'measured'; amount = 12.34; currency = 'USD'; tagCoverage = @{ tagged = 4; untagged = 0 } } }
            @{ Type = 'admission.held'; Severity = 'info'; Field = @{ reason = 'customer-limit'; runId = 'dr-20261025-62a956fd'; waitMinutes = 12; position = 2 } }
            @{ Type = 'sweep.completed'; Severity = 'info'; Field = @{ candidates = 3; deleted = 2; leftovers = 1; mode = 'report' } }
            @{ Type = 'sweep.leftover'; Severity = 'high'; Field = @{ reason = 'child-conflict'; runId = 'dr-20261025-62a956fd'; kind = 'resource-group' } }
            @{ Type = 'sweep.refused'; Severity = 'high'; Field = @{ reason = 'max-deletions'; planned = 30; cap = 25 } }
        ) {
            $payload = $Field
            if ($Field -is [string]) {
                if ($Field -ceq 'started') { $payload = New-StartedField -Origin 'dispatcher' }
                elseif ($Field -ceq 'started-runner') { $payload = New-StartedField -Origin 'runner' }
                else { $payload = New-HeartbeatField }
            }
            $line = New-LifecycleEvent -Type $Type -Severity $Severity -Field $payload
            (Test-EventAgainstSchema -Json $line) | Should -BeTrue
            $parsed = $line | ConvertFrom-Json
            $parsed.type | Should -BeExactly $Type
            $parsed.severity | Should -BeExactly $Severity
        }

        It 'accepts drill.completed with a null score when the run ended in error' {
            $line = New-LifecycleEvent -Type 'drill.completed' -Severity 'high' -Field @{ runId = 'dr-20261025-62a956fd'; overall = 'error'; score = $null; durationSeconds = 12 }
            (Test-EventAgainstSchema -Json $line) | Should -BeTrue
            $line | Should -Match '"score":null'
        }

        It 'knows exactly these eleven event types' {
            @(Get-LifecycleEventType) | Should -Be @('schedule.tick', 'drill.started', 'drill.heartbeat', 'drill.skipped', 'drill.completed', 'drill.regressed', 'drill.cost', 'admission.held', 'sweep.completed', 'sweep.leftover', 'sweep.refused')
        }

        It 'holds the marker that every line starts with' {
            Get-LifecycleEventMarker | Should -BeExactly '{"schema":"forge.lifecycle/1"'
        }
    }

    Context 'an unknown type, an unknown severity and reserved members are refused' {
        It 'refuses the type <Type> with the reason unknown-type' -ForEach @(
            @{ Type = 'drill.exploded' }
            @{ Type = 'Drill.Started' }
            @{ Type = 'DRILL.STARTED' }
            @{ Type = ('drill.started' + [char]0x200B) }
            @{ Type = 'drill.started ' }
            @{ Type = '' }
        ) {
            $refusal = Get-Refusal { New-LifecycleEvent -Type $Type }
            $refusal.Id | Should -BeExactly 'LifecycleEventInvalid'
            $refusal.Reason | Should -BeExactly 'unknown-type'
        }

        It 'refuses the severity <Severity> with the reason invalid-severity' -ForEach @(
            @{ Severity = 'critical' }
            @{ Severity = 'High' }
            @{ Severity = 'INFO' }
            @{ Severity = ('info' + [char]0x200B) }
            @{ Severity = '' }
        ) {
            $refusal = Get-Refusal { New-LifecycleEvent -Type 'schedule.tick' -Severity $Severity }
            $refusal.Id | Should -BeExactly 'LifecycleEventInvalid'
            $refusal.Reason | Should -BeExactly 'invalid-severity'
        }

        It 'refuses a field named <Name>, because the envelope owns it' -ForEach @(
            @{ Name = 'schema' }
            @{ Name = 'type' }
            @{ Name = 'severity' }
        ) {
            $refusal = Get-Refusal { New-LifecycleEvent -Type 'schedule.tick' -Field @{ $Name = 'x' } }
            $refusal.Id | Should -BeExactly 'LifecycleEventInvalid'
            $refusal.Reason | Should -BeExactly 'reserved-field'
        }

        It 'refuses a [datetime] value, which no schema pattern would read the same way twice' {
            $refusal = Get-Refusal { New-LifecycleEvent -Type 'drill.skipped' -Field @{ reason = 'x'; windowStartUtc = [datetime]::UtcNow } }
            $refusal.Id | Should -BeExactly 'LifecycleEventInvalid'
            $refusal.Reason | Should -BeExactly 'unsupported-value'
        }

        It 'refuses an object that is not JSON-like, and a key that is not a string' {
            (Get-Refusal { New-LifecycleEvent -Type 'schedule.tick' -Field @{ thing = [System.IO.FileInfo]::new('x') } }).Reason | Should -BeExactly 'unsupported-value'
            (Get-Refusal { New-LifecycleEvent -Type 'schedule.tick' -Field @{ 1 = 'x' } }).Reason | Should -BeExactly 'invalid-field-name'
        }

        It 'refuses a number that is not finite (<Name>), which JSON cannot carry' -ForEach @(
            @{ Name = 'not a number'; Value = [double]::NaN }
            @{ Name = 'positive infinity'; Value = [double]::PositiveInfinity }
            @{ Name = 'negative infinity'; Value = [double]::NegativeInfinity }
            @{ Name = 'a single that is not a number'; Value = [single]::NaN }
        ) {
            $refusal = Get-Refusal { New-LifecycleEvent -Type 'sweep.completed' -Field @{ candidates = $Value } }
            $refusal.Id | Should -BeExactly 'LifecycleEventInvalid'
            $refusal.Reason | Should -BeExactly 'unsupported-value'
        }

        It 'refuses a value nested more than four levels deep with its own reason, before the serializer can flatten it into text' {
            $deep = @{ level = 'x' }
            foreach ($level in 1..11) { $deep = @{ inner = $deep } }
            $refusal = Get-Refusal { New-LifecycleEvent -Type 'schedule.tick' -Field @{ thing = $deep } }
            $refusal.Id | Should -BeExactly 'LifecycleEventInvalid'
            $refusal.Reason | Should -BeExactly 'unsupported-value'
        }

        # The bound itself, from both sides. A leaf that sits four levels down passes the depth check (and the schema then refuses the nesting, with its own reason); one level more is refused by the depth check.
        It 'counts the depth bound from the value: a leaf 4 levels down is left to the schema, a leaf 5 levels down is refused as an unsupported value' -ForEach @(
            @{ Levels = 4; Reason = 'schema' }
            @{ Levels = 5; Reason = 'unsupported-value' }
        ) {
            $node = 'x'
            foreach ($level in 1..$Levels) { $node = @{ inner = $node } }
            $refusal = Get-Refusal { New-LifecycleEvent -Type 'schedule.tick' -Field @{ thing = $node } }
            $refusal.Refused | Should -BeTrue
            $refusal.Id | Should -BeExactly 'LifecycleEventInvalid'
            $refusal.Reason | Should -BeExactly $Reason
        }
    }

    Context 'the strings are bounded and redacted' {
        It 'keeps a string of 256 characters and cuts one of 257 and one of 300 to 256' {
            foreach ($length in @(256, 257, 300)) {
                $line = New-LifecycleEvent -Type 'drill.skipped' -Field @{ reason = 'note'; detail = ('x' * $length) }
                ($line | ConvertFrom-Json).detail.Length | Should -Be ([math]::Min($length, 256))
            }
        }

        It 'cuts the strings inside a nested object and a list too' {
            $line = New-LifecycleEvent -Type 'drill.skipped' -Field @{ reason = 'note'; tagCoverage = @{ note = ('y' * 300) }; items = @(('z' * 300), 'short') }
            $parsed = $line | ConvertFrom-Json
            $parsed.tagCoverage.note.Length | Should -Be 256
            $parsed.items[0].Length | Should -Be 256
            $parsed.items[1] | Should -BeExactly 'short'
        }

        It 'does not cut a surrogate pair in two' {
            $text = ('a' * 255) + [char]::ConvertFromUtf32(0x1F600)
            $line = New-LifecycleEvent -Type 'drill.skipped' -Field @{ reason = 'note'; detail = $text }
            $value = ($line | ConvertFrom-Json).detail
            $value.Length | Should -BeLessOrEqual 256
            ($value.Length -eq 255 -or $value.EndsWith([char]::ConvertFromUtf32(0x1F600), [System.StringComparison]::Ordinal)) | Should -BeTrue
            $value | Should -Not -Match '[\uD800-\uDBFF]$'
        }

        It 'replaces the token-shaped text <Name> with [redacted] and keeps the text around it' -ForEach @(
            @{ Name = 'a bearer token'; Build = { 'sent ' + ('Bear' + 'er ') + ('Ab1' * 10) + ' done' } }
            @{ Name = 'a JWT'; Build = { 'got ' + (@('eyJhbGciOiJIUzI1NiJ9', 'eyJzdWIiOiIxMjM0NTY3ODkwIn0', 'c2lnbmF0dXJl') -join '.') + ' end' } }
            @{ Name = 'a sig parameter'; Build = { 'url ?' + ('s' + 'ig') + '=' + ('Zx9' * 8) + ' end' } }
            @{ Name = 'a token parameter'; Build = { 'q ' + ('tok' + 'en') + '=abc123def456 end' } }
            @{ Name = 'a bearer token written in lower case'; Build = { 'sent ' + ('bear' + 'er ') + ('Ab1' * 10) + ' done' } }
            @{ Name = 'a SIG parameter in capitals'; Build = { 'url ?' + ('S' + 'IG') + '=' + ('Zx9' * 8) + ' end' } }
            @{ Name = 'a TOKEN parameter in capitals'; Build = { 'q ' + ('TOK' + 'EN') + '=abc123def456 end' } }
            @{ Name = 'a password parameter'; Build = { 'q ' + ('pass' + 'word') + '=abc123def456 end' } }
            @{ Name = 'a client secret parameter'; Build = { 'q ' + ('client_' + 'secret') + '=abc123def456 end' } }
            @{ Name = 'an account key parameter'; Build = { 'q ' + ('account' + 'key') + '=abc123def456 end' } }
            @{ Name = 'a plain key parameter'; Build = { 'q ' + ('k' + 'ey') + '=abc123def456 end' } }
        ) {
            $original = & $Build
            $line = New-LifecycleEvent -Type 'drill.skipped' -Field @{ reason = 'note'; detail = $original }
            $detail = ($line | ConvertFrom-Json).detail
            $detail | Should -Match '\[redacted\]'
            $detail | Should -Match '^(sent|got|url|q) '
            $detail | Should -Match ' (done|end)$'
            $line | Should -Not -Match 'Ab1Ab1Ab1'
            $line | Should -Not -Match 'eyJ'
            $line | Should -Not -Match 'Zx9Zx9'
            $line | Should -Not -Match 'abc123def456'
        }

        It 'replaces a value that is only a token by exactly [redacted]' {
            $jwt = @('eyJhbGciOiJIUzI1NiJ9', 'eyJzdWIiOiIxMjM0NTY3ODkwIn0', 'c2lnbmF0dXJl') -join '.'
            $line = New-LifecycleEvent -Type 'drill.skipped' -Field @{ reason = 'note'; detail = $jwt }
            ($line | ConvertFrom-Json).detail | Should -BeExactly '[redacted]'
        }

        It 'redacts before it cuts, so a token that straddles the bound does not leak its start' {
            $jwt = @('eyJhbGciOiJIUzI1NiJ9', 'eyJzdWIiOiIxMjM0NTY3ODkwIn0', 'c2lnbmF0dXJl') -join '.'
            $line = New-LifecycleEvent -Type 'drill.skipped' -Field @{ reason = 'note'; detail = (('p' * 240) + ' ' + $jwt) }
            $line | Should -Not -Match 'eyJ'
        }

        It 'leaves a plain id, a timestamp and a short word alone' {
            $line = New-LifecycleEvent -Type 'drill.skipped' -Field @{ reason = 'duplicate-trigger'; scheduleId = 'weekly-validation'; windowStartUtc = '2026-10-25T02:00:00Z'; note = 'keys and tokens are words, not values' }
            $line | Should -Match '"windowStartUtc":"2026-10-25T02:00:00Z"'
            $line | Should -Match '"scheduleId":"weekly-validation"'
            $line | Should -Match '"note":"keys and tokens are words, not values"'
        }
    }

    Context 'the size of a line stays under 2,048 bytes and is never cut to fit' {
        BeforeAll {
            # Seven members of 256 characters and one member of $Tail characters: the byte count moves by one for each character of the tail.
            function Get-PaddedLine {
                param([Parameter(Mandatory)][int]$Tail)
                $field = [ordered]@{ reason = 'padding' }
                foreach ($index in 0..6) { $field[('pad' + $index)] = ('x' * 256) }
                $field['tail'] = ('x' * $Tail)
                New-LifecycleEvent -Type 'drill.skipped' -Field $field
            }
        }

        It 'accepts a line of 2,047 bytes and refuses a line of 2,048 bytes with LifecycleEventTooLarge' {
            $longest = -1
            foreach ($tail in 0..256) {
                $accepted = $true
                try { $null = Get-PaddedLine -Tail $tail } catch { $accepted = $false }
                if ($accepted) { $longest = $tail } else { break }
            }
            $longest | Should -BeGreaterThan 0 -Because 'the line must start under the bound and cross it inside the tail'
            $longest | Should -BeLessThan 256
            [System.Text.Encoding]::UTF8.GetByteCount((Get-PaddedLine -Tail $longest)) | Should -Be 2047
            $refusal = Get-Refusal { Get-PaddedLine -Tail ($longest + 1) }
            $refusal.Id | Should -BeExactly 'LifecycleEventTooLarge'
            $refusal.Reason | Should -BeExactly 'too-large'
        }

        It 'counts bytes and not characters: a line of fewer than 2,048 characters but more bytes is refused' {
            $euro = [string][char]0x20AC
            $field = [ordered]@{ reason = 'padding' }
            foreach ($index in 0..4) { $field[('pad' + $index)] = ($euro * 200) }
            ($field.Values | Where-Object { $_ -is [string] } | Measure-Object -Property Length -Sum).Sum | Should -BeLessThan 2048
            $refusal = Get-Refusal { New-LifecycleEvent -Type 'drill.skipped' -Field $field }
            $refusal.Id | Should -BeExactly 'LifecycleEventTooLarge'
        }

        It 'refuses a drill.started context that is too large and does not cut its list of protected scopes to make it fit (the size is checked first)' {
            $field = New-StartedField -Origin 'runner'
            $field['protectedScopes'] = @(1..25 | ForEach-Object { 'rg-protected-' + ([string]$_) + ('p' * 74) })
            $refusal = Get-Refusal { New-LifecycleEvent -Type 'drill.started' -Field $field }
            $refusal.Id | Should -BeExactly 'LifecycleEventTooLarge'
            $refusal.Reason | Should -BeExactly 'too-large'
        }

        It 'fits the largest context that the schema allows: 12 scopes of 90 characters, a source group of 90 and a schedule id of 80' {
            $field = New-StartedField -Origin 'runner'
            $field['scheduleId'] = ('s' * 80)
            $field['sourceCellRg'] = ('g' * 90)
            $field['executionName'] = ('e' * 80)
            $field['protectedScopes'] = @(1..12 | ForEach-Object { ([string]$_).PadRight(90, 'p') })
            $line = New-LifecycleEvent -Type 'drill.started' -Field $field
            [System.Text.Encoding]::UTF8.GetByteCount($line) | Should -BeLessThan 2048
            (Test-EventAgainstSchema -Json $line) | Should -BeTrue
        }
    }

    Context 'drill.started, the run context that the sweeper rebuilds its cleanup from' {
        It 'refuses <Name> with the reason <Reason>' -ForEach @(
            @{ Name = 'a run id in upper case'; Change = { param($f) $f['runId'] = 'DR-20261025-62A956FD' }; Id = 'LifecycleEventInvalid'; Reason = 'schema' }
            @{ Name = 'a run id with 7 hex digits'; Change = { param($f) $f['runId'] = 'dr-20261025-62a956f' }; Id = 'LifecycleEventInvalid'; Reason = 'schema' }
            @{ Name = 'a twin group that is not rg-forge-dt- and the run id'; Change = { param($f) $f['twinResourceGroup'] = 'rg-forge-dt-other' }; Id = 'LifecycleEventInvalid'; Reason = 'schema' }
            @{ Name = 'the twin group of another run'; Change = { param($f) $f['twinResourceGroup'] = 'rg-forge-dt-dr-20261025-62a956fe' }; Id = 'LifecycleEventInvalid'; Reason = 'twin-group-mismatch' }
            @{ Name = 'an extra member'; Change = { param($f) $f['notifyOnFailure'] = 'x' }; Id = 'LifecycleEventInvalid'; Reason = 'schema' }
            @{ Name = 'a missing run id'; Change = { param($f) $f.Remove('runId') }; Id = 'LifecycleEventInvalid'; Reason = 'schema' }
            @{ Name = 'a missing twin subscription'; Change = { param($f) $f.Remove('twinSubscriptionId') }; Id = 'LifecycleEventInvalid'; Reason = 'schema' }
            @{ Name = 'a twin subscription that is not a GUID'; Change = { param($f) $f['twinSubscriptionId'] = 'sub-1' }; Id = 'LifecycleEventInvalid'; Reason = 'schema' }
            @{ Name = 'an origin that is neither dispatcher nor runner'; Change = { param($f) $f['origin'] = 'manual' }; Id = 'LifecycleEventInvalid'; Reason = 'schema' }
            @{ Name = 'a window start without the Z'; Change = { param($f) $f['windowStartUtc'] = '2026-10-25T02:00:00' }; Id = 'LifecycleEventInvalid'; Reason = 'schema' }
            @{ Name = 'a source group of 91 characters'; Change = { param($f) $f['sourceCellRg'] = ('a' * 91) }; Id = 'LifecycleEventInvalid'; Reason = 'schema' }
            @{ Name = 'a source group of 300 characters (a cut would still leave it too long)'; Change = { param($f) $f['sourceCellRg'] = ('a' * 300) }; Id = 'LifecycleEventInvalid'; Reason = 'schema' }
            @{ Name = 'a source group with a space'; Change = { param($f) $f['sourceCellRg'] = 'rg bad' }; Id = 'LifecycleEventInvalid'; Reason = 'schema' }
            @{ Name = '13 protected scopes'; Change = { param($f) $f['protectedScopes'] = @(1..13 | ForEach-Object { 'rg-p' + [string]$_ }) }; Id = 'LifecycleEventInvalid'; Reason = 'schema' }
            @{ Name = 'a protected scope of 91 characters'; Change = { param($f) $f['protectedScopes'] = @(('a' * 91)) }; Id = 'LifecycleEventInvalid'; Reason = 'schema' }
            @{ Name = 'protected scopes that are not a list'; Change = { param($f) $f['protectedScopes'] = 'rg-forge-hub-prod-eastus' }; Id = 'LifecycleEventInvalid'; Reason = 'schema' }
            @{ Name = 'an execution name on a dispatcher record'; Change = { param($f) $f['executionName'] = 'x' }; Id = 'LifecycleEventInvalid'; Reason = 'schema' }
            @{ Name = 'a claim time on a dispatcher record'; Change = { param($f) $f['claimedUtc'] = '2026-10-25T02:00:07Z' }; Id = 'LifecycleEventInvalid'; Reason = 'schema' }
        ) {
            $field = New-StartedField -Origin 'dispatcher'
            & $Change $field
            $refusal = Get-Refusal { New-LifecycleEvent -Type 'drill.started' -Field $field }
            $refusal.Refused | Should -BeTrue
            $refusal.Id | Should -BeExactly $Id
            $refusal.Reason | Should -BeExactly $Reason
        }

        It 'refuses a runner record without its claim time or its execution name' {
            $field = New-StartedField -Origin 'runner'
            $field.Remove('claimedUtc')
            (Get-Refusal { New-LifecycleEvent -Type 'drill.started' -Field $field }).Reason | Should -BeExactly 'schema'
            $field = New-StartedField -Origin 'runner'
            $field.Remove('executionName')
            (Get-Refusal { New-LifecycleEvent -Type 'drill.started' -Field $field }).Reason | Should -BeExactly 'schema'
        }

        It 'accepts 12 protected scopes of 90 characters (the bounds of the record) when the line fits, and a scope with a trailing star' {
            $field = New-StartedField -Origin 'dispatcher'
            $field['protectedScopes'] = @('rg-forge-cell-*', ('a' * 90))
            $line = New-LifecycleEvent -Type 'drill.started' -Field $field
            (Test-EventAgainstSchema -Json $line) | Should -BeTrue
            $twelve = @(1..12 | ForEach-Object { 'p' + [string]$_ })
            $field['protectedScopes'] = $twelve
            (Test-EventAgainstSchema -Json (New-LifecycleEvent -Type 'drill.started' -Field $field)) | Should -BeTrue
        }

        It 'never repeats a refused value in its message' {
            $field = New-StartedField -Origin 'dispatcher'
            $field['twinResourceGroup'] = 'rg-forge-dt-dr-20261025-62a956fe'
            (Get-Refusal { New-LifecycleEvent -Type 'drill.started' -Field $field }).Message | Should -Not -Match '62a956fe'
        }
    }

    Context 'drill.heartbeat' {
        It 'refuses <Name> with the reason schema' -ForEach @(
            @{ Name = 'a missing expiry'; Change = { param($f) $f.Remove('expiresUtc') } }
            @{ Name = 'an extra member'; Change = { param($f) $f['note'] = 'x' } }
            @{ Name = 'a heartbeat time with a fraction'; Change = { param($f) $f['heartbeatUtc'] = '2026-10-25T02:10:07.5Z' } }
            @{ Name = 'an expiry without the Z'; Change = { param($f) $f['expiresUtc'] = '2026-10-25T03:10:07' } }
            @{ Name = 'an expiry with a space in place of the T'; Change = { param($f) $f['expiresUtc'] = '2026-10-25 03:10:07Z' } }
            @{ Name = 'a month 13'; Change = { param($f) $f['claimedUtc'] = '2026-13-25T02:00:07Z' } }
            @{ Name = 'an hour 24'; Change = { param($f) $f['claimedUtc'] = '2026-10-25T24:00:07Z' } }
            @{ Name = 'a run id of the legacy form'; Change = { param($f) $f['runId'] = 'drill-1' } }
            @{ Name = 'a final line feed in the run id'; Change = { param($f) $f['runId'] = "dr-20261025-62a956fd`n" } }
        ) {
            $field = New-HeartbeatField
            & $Change $field
            $refusal = Get-Refusal { New-LifecycleEvent -Type 'drill.heartbeat' -Field $field }
            $refusal.Id | Should -BeExactly 'LifecycleEventInvalid'
            $refusal.Reason | Should -BeExactly 'schema'
        }
    }

    Context 'the other nine types keep to ids, counts, timestamps and short words' {
        It 'refuses <Name> with the reason schema' -ForEach @(
            @{ Name = 'a drill.completed without a verdict'; Type = 'drill.completed'; Field = @{ runId = 'dr-20261025-62a956fd'; score = 1; durationSeconds = 1 } }
            @{ Name = 'a drill.completed with a verdict that is not one of the four'; Type = 'drill.completed'; Field = @{ runId = 'dr-20261025-62a956fd'; overall = 'maybe'; score = 1; durationSeconds = 1 } }
            @{ Name = 'a drill.completed with a negative duration'; Type = 'drill.completed'; Field = @{ runId = 'dr-20261025-62a956fd'; overall = 'pass'; score = 1; durationSeconds = -1 } }
            @{ Name = 'a drill.completed without a score member'; Type = 'drill.completed'; Field = @{ runId = 'dr-20261025-62a956fd'; overall = 'pass'; durationSeconds = 1 } }
            @{ Name = 'a drill.skipped without a reason'; Type = 'drill.skipped'; Field = @{ scheduleId = 'weekly-validation' } }
            @{ Name = 'a reason in upper case'; Type = 'drill.skipped'; Field = @{ reason = 'Duplicate-Trigger' } }
            @{ Name = 'a drill.cost with a state that is not one of the three'; Type = 'drill.cost'; Field = @{ runId = 'dr-20261025-62a956fd'; state = 'weird' } }
            @{ Name = 'a drill.cost without a state'; Type = 'drill.cost'; Field = @{ runId = 'dr-20261025-62a956fd' } }
            @{ Name = 'a sweep.leftover without a reason'; Type = 'sweep.leftover'; Field = @{ runId = 'dr-20261025-62a956fd' } }
            @{ Name = 'an admission.held without a reason'; Type = 'admission.held'; Field = @{ waitMinutes = 3 } }
            @{ Name = 'a sweep.refused without a reason'; Type = 'sweep.refused'; Field = @{ cap = 25 } }
            @{ Name = 'a run id of the legacy form'; Type = 'drill.regressed'; Field = @{ runId = 'drill-1' } }
            @{ Name = 'a member name with a hyphen'; Type = 'schedule.tick'; Field = @{ 'some-key' = 1 } }
            @{ Name = 'a member name that starts with a capital'; Type = 'schedule.tick'; Field = @{ Count = 1 } }
            @{ Name = 'a member name of 41 characters'; Type = 'schedule.tick'; Field = @{ ('a' * 41) = 1 } }
            @{ Name = 'an object nested two levels deep'; Type = 'schedule.tick'; Field = @{ outer = @{ inner = @{ deep = 1 } } } }
            @{ Name = 'a list that holds an object'; Type = 'schedule.tick'; Field = @{ items = @(@{ a = 1 }) } }
            @{ Name = 'a list of 13 items'; Type = 'schedule.tick'; Field = @{ items = @(1..13) } }
            @{ Name = 'an object of 13 members'; Type = 'schedule.tick'; Field = @{ outer = @{ a = 1; b = 1; c = 1; d = 1; e = 1; f = 1; g = 1; h = 1; i = 1; j = 1; k = 1; l = 1; m = 1 } } }
            @{ Name = 'a run id with a final line feed'; Type = 'drill.cost'; Field = @{ runId = "dr-20261025-62a956fd`n"; state = 'pending' } }
            @{ Name = 'a schedule id that starts with a hyphen'; Type = 'drill.skipped'; Field = @{ reason = 'x'; scheduleId = '-abc' } }
            @{ Name = 'a window start that is not a UTC text'; Type = 'drill.skipped'; Field = @{ reason = 'x'; windowStartUtc = '2026-10-25T02:00:00+00:00' } }
        ) {
            $refusal = Get-Refusal { New-LifecycleEvent -Type $Type -Field $Field }
            $refusal.Refused | Should -BeTrue
            $refusal.Id | Should -BeExactly 'LifecycleEventInvalid'
            $refusal.Reason | Should -BeExactly 'schema'
        }

        It 'accepts a boolean, a null, a number, a list of three items and an object of three members' {
            $line = New-LifecycleEvent -Type 'sweep.completed' -Field @{ flag = $true; none = $null; ratio = 0.25; items = @('a', 'b', 'c'); counts = @{ x = 1; y = 2; z = 3 } }
            (Test-EventAgainstSchema -Json $line) | Should -BeTrue
        }

        # A limit that was tried from the refused side (13 items, 13 members, 41 characters) is tried from the accepted side too.
        It 'accepts <Name>' -ForEach @(
            @{ Name = 'a list of exactly 12 items'; Type = 'sweep.completed'; Field = @{ items = @(1..12) } }
            @{ Name = 'an object of exactly 12 members'; Type = 'sweep.completed'; Field = @{ counts = @{ a = 1; b = 1; c = 1; d = 1; e = 1; f = 1; g = 1; h = 1; i = 1; j = 1; k = 1; l = 1 } } }
            @{ Name = 'a reason of exactly 64 characters'; Type = 'drill.skipped'; Field = @{ reason = ('r' * 64) } }
            @{ Name = 'a window start in the last second of the day, the hour 23 and the minute 59'; Type = 'drill.skipped'; Field = @{ reason = 'x'; windowStartUtc = '2026-10-25T23:59:59Z' } }
            @{ Name = 'a window start at the minute 50'; Type = 'drill.skipped'; Field = @{ reason = 'x'; windowStartUtc = '2026-10-25T02:50:00Z' } }
            @{ Name = 'a member name of exactly 40 characters'; Type = 'schedule.tick'; Field = @{ ('a' * 40) = 1 } }
            @{ Name = 'the cost state unavailable'; Type = 'drill.cost'; Field = @{ runId = 'dr-20261025-62a956fd'; state = 'unavailable' } }
            @{ Name = 'the cost state measured'; Type = 'drill.cost'; Field = @{ runId = 'dr-20261025-62a956fd'; state = 'measured' } }
            @{ Name = 'the cost state pending'; Type = 'drill.cost'; Field = @{ runId = 'dr-20261025-62a956fd'; state = 'pending' } }
        ) {
            $line = New-LifecycleEvent -Type $Type -Field $Field
            (Test-EventAgainstSchema -Json $line) | Should -BeTrue
        }

        It 'refuses a reason of 65 characters, one more than the schema allows (the control of the 64 above)' {
            (Get-Refusal { New-LifecycleEvent -Type 'drill.skipped' -Field @{ reason = ('r' * 65) } }).Reason | Should -BeExactly 'schema'
        }
    }

    Context 'the schema file is the judge, and it is able to refuse' {
        It 'refuses a line that was not made by the module: <Name>' -ForEach @(
            @{ Name = 'an unknown type'; Json = '{"schema":"forge.lifecycle/1","type":"drill.exploded","severity":"info"}' }
            @{ Name = 'another schema marker'; Json = '{"schema":"forge.lifecycle/2","type":"schedule.tick","severity":"info"}' }
            @{ Name = 'a severity that is not one of the three'; Json = '{"schema":"forge.lifecycle/1","type":"schedule.tick","severity":"critical"}' }
            @{ Name = 'a missing severity'; Json = '{"schema":"forge.lifecycle/1","type":"schedule.tick"}' }
            @{ Name = 'an empty object'; Json = '{}' }
            @{ Name = 'a bad run id inside a heartbeat'; Json = '{"schema":"forge.lifecycle/1","type":"drill.heartbeat","severity":"info","runId":"DR-1","claimedUtc":"2026-10-25T02:00:07Z","heartbeatUtc":"2026-10-25T02:10:07Z","expiresUtc":"2026-10-25T03:10:07Z"}' }
        ) {
            (Test-EventAgainstSchema -Json $Json) | Should -BeFalse
        }

        It 'declares its draft and its $id, built from its own path' {
            $schema = Get-Content -LiteralPath $script:SchemaPath -Raw | ConvertFrom-Json
            $schema.'$schema' | Should -BeExactly 'https://json-schema.org/draft/2020-12/schema'
            $schema.'$id' | Should -BeExactly 'https://raw.githubusercontent.com/srnichols/azure-resilience-forge/main/src/scripts/dr-pipeline/schema/lifecycle-event.schema.json'
        }

        It 'lists the same event types as the module and the three severities: info, warning and high' {
            $schema = Get-Content -LiteralPath $script:SchemaPath -Raw | ConvertFrom-Json
            @($schema.properties.type.enum) | Should -Be @(Get-LifecycleEventType)
            @($schema.properties.severity.enum) | Should -Be @('info', 'warning', 'high')
            $schema.properties.schema.const | Should -BeExactly 'forge.lifecycle/1'
        }

        It 'fails closed with LifecycleSchemaUnusable when the schema text cannot be parsed, which Test-Json answers with True for every document' {
            $outcome = InModuleScope -ModuleName 'DrillLifecycle.Common' {
                $savedText = $script:SchemaText
                $savedReady = $script:SchemaReady
                try {
                    $script:SchemaText = 'this is not json'
                    $script:SchemaReady = $false
                    try { $null = New-LifecycleEvent -Type 'schedule.tick'; 'no error' } catch { $_.FullyQualifiedErrorId }
                }
                finally {
                    $script:SchemaText = $savedText
                    $script:SchemaReady = $savedReady
                }
            }
            $outcome | Should -BeExactly 'LifecycleSchemaUnusable'
            (New-LifecycleEvent -Type 'schedule.tick') | Should -BeExactly '{"schema":"forge.lifecycle/1","type":"schedule.tick","severity":"info"}'
        }
    }
}

Describe 'Write-LifecycleEvent' {
    BeforeEach {
        $script:Written = [System.Collections.Generic.List[string]]::new()
    }

    It 'writes exactly one line to the injected sink and nothing to the success stream' {
        $result = Write-LifecycleEvent -Type 'drill.heartbeat' -Severity 'info' -Field (New-HeartbeatField) -Sink { param($line) $script:Written.Add($line) }
        $null -eq $result | Should -BeTrue
        $script:Written | Should -HaveCount 1
        $script:Written[0] | Should -BeExactly (New-LifecycleEvent -Type 'drill.heartbeat' -Severity 'info' -Field (New-HeartbeatField))
    }

    It 'writes nothing to the success stream even when the sink returns a value' {
        $result = @(Write-LifecycleEvent -Type 'schedule.tick' -Severity 'info' -Sink { param($line) $script:Written.Add($line); 'a value that must not escape'; $true })
        $result | Should -HaveCount 0
        $script:Written | Should -HaveCount 1
    }

    # The severity of an event that is written without one is info, not high.
    It 'writes the severity info when none is given' {
        Write-LifecycleEvent -Type 'schedule.tick' -Sink { param($line) $script:Written.Add($line) }
        $script:Written | Should -HaveCount 1
        $script:Written[0] | Should -BeExactly '{"schema":"forge.lifecycle/1","type":"schedule.tick","severity":"info"}'
    }

    It 'calls the sink once per event, in order' {
        Write-LifecycleEvent -Type 'schedule.tick' -Sink { param($line) $script:Written.Add($line) }
        Write-LifecycleEvent -Type 'sweep.completed' -Field @{ candidates = 1 } -Sink { param($line) $script:Written.Add($line) }
        $script:Written | Should -HaveCount 2
        $script:Written[0] | Should -Match '"type":"schedule.tick"'
        $script:Written[1] | Should -Match '"type":"sweep.completed"'
    }

    It 'calls no sink and writes nothing when the event is invalid' {
        $refusal = Get-Refusal { Write-LifecycleEvent -Type 'drill.exploded' -Sink { param($line) $script:Written.Add($line) } }
        $refusal.Id | Should -BeExactly 'LifecycleEventInvalid'
        $script:Written | Should -HaveCount 0
    }

    It 'writes the line to standard output by default and nothing to the success stream (child process)' {
        $command = "Import-Module '$($script:ModulePath)'; `$result = Write-LifecycleEvent -Type 'schedule.tick' -Severity 'info'; 'success-stream-empty=' + (`$null -eq `$result)"
        $output = @(& $script:PwshPath -NoProfile -Command $command)
        $output | Should -HaveCount 2
        $output[0] | Should -BeExactly '{"schema":"forge.lifecycle/1","type":"schedule.tick","severity":"info"}'
        $output[1] | Should -BeExactly 'success-stream-empty=True'
    }
}

Describe 'the event fixtures under tests/drill-lifecycle/fixtures/events' {
    It 'holds exactly the valid fixtures of the table and no other file' -ForEach @(@{ Expected = @($script:ValidEventFixture | ForEach-Object { $_.File }) }) {
        $folder = Split-Path -Parent (Get-EventFixturePath -Folder 'valid' -File 'x.json')
        $actual = @(Get-ChildItem -LiteralPath $folder -Force | ForEach-Object { $_.Name })
        (@($actual | Sort-Object) -join '|') | Should -BeExactly (@($Expected | Sort-Object) -join '|')
    }

    It 'holds exactly the refused fixtures of the table and no other file' -ForEach @(@{ Expected = @($script:RefusedEventFixture | ForEach-Object { $_.File }) }) {
        $folder = Split-Path -Parent (Get-EventFixturePath -Folder 'refused' -File 'x.json')
        $actual = @(Get-ChildItem -LiteralPath $folder -Force | ForEach-Object { $_.Name })
        (@($actual | Sort-Object) -join '|') | Should -BeExactly (@($Expected | Sort-Object) -join '|')
    }

    It 'valid/<File> is one line under 2,048 bytes, is what New-LifecycleEvent writes for its inputs, and validates against the schema' -ForEach $script:ValidEventFixture {
        $line = Get-EventFixtureLine -Folder 'valid' -File $File
        [System.Text.Encoding]::UTF8.GetByteCount($line) | Should -BeLessThan 2048
        $payload = $Field
        if ($Field -is [string]) {
            if ($Field -ceq 'started') { $payload = New-StartedField -Origin 'dispatcher' }
            elseif ($Field -ceq 'started-runner') { $payload = New-StartedField -Origin 'runner' }
            else { $payload = New-HeartbeatField }
        }
        $written = New-LifecycleEvent -Type $Type -Severity $Severity -Field $payload
        $written | Should -BeExactly $line
        (Test-EventAgainstSchema -Json $line) | Should -BeTrue
    }

    It 'refused/<File> is valid/<Base> with one change, is JSON that parses, and the schema refuses it' -ForEach $script:RefusedEventFixture {
        $baseLine = Get-EventFixtureLine -Folder 'valid' -File $Base
        (Test-EventAgainstSchema -Json $baseLine) | Should -BeTrue -Because 'the base is valid, so that only the change can be the cause'
        $first = $baseLine.IndexOf($From, [System.StringComparison]::Ordinal)
        $first | Should -BeGreaterOrEqual 0 -Because 'the text that is replaced must be in the base'
        $baseLine.LastIndexOf($From, [System.StringComparison]::Ordinal) | Should -Be $first -Because 'the replaced text stands in one place only'
        $line = Get-EventFixtureLine -Folder 'refused' -File $File
        $line | Should -BeExactly $baseLine.Replace($From, $To)
        $line | Should -Not -BeExactly $baseLine
        { [System.Text.Json.JsonDocument]::Parse($line).Dispose() } | Should -Not -Throw -Because 'the schema, and not the parser, must be what refuses it'
        (Test-EventAgainstSchema -Json $line) | Should -BeFalse
    }

    It 'holds no value of the leak classes in <Folder>/<File>, the all-zero GUID of the samples apart' -ForEach @(
        @($script:ValidEventFixture | ForEach-Object { @{ Folder = 'valid'; File = $_.File } })
        @($script:RefusedEventFixture | ForEach-Object { @{ Folder = 'refused'; File = $_.File } })
    ) {
        @(Get-EventFixtureLeak -Path (Get-EventFixturePath -Folder $Folder -File $File)) | Should -HaveCount 0
    }
}
