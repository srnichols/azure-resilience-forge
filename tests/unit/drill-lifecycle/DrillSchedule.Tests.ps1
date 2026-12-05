#Requires -Version 7.4

# The pure part of the scheduler, DrillSchedule.psm1, and its adapter and descriptor.
#
# What this file pins:
#   - the cron grammar of the manifest-extension contract and its evaluation: Test-CronMatch and Get-CronOccurrence, the day-of-month or day-of-week rule, 0 and 7 as Sunday,
#     the leap day, both ends of a range of instants, the shape of the returned list (empty, one, two) and the refusal of a local or unspecified time;
#   - Test-BlackoutWindow (an item is an object with start and end, start inclusive and end exclusive);
#   - Test-DrillScheduleSpec and ConvertTo-DrillScheduleEntry: every closed reason (unsupported-schedule-key, ambiguous-cadence, unsupported-frequency, invalid-ttl,
#     blackout-unsupported, interval-too-short, invalid-manifest), the bounds of ttlMinutes and budgetUsd, the older spec.validation.schedule that never starts a drill, the projection of the
#     manifest into an entry (never defaulted) and the addresses of notifyOnFailure that never travel;
#   - Export-DrillSchedules and ConvertFrom-DrillScheduleExport (the text that FORGE_SCHEDULES carries, read back and judged again);
#   - Get-OpenWindows (the bounds [now - startWindow, now] one second either side, the blackout, the run id vector, the shape of the list);
#   - Test-DrillDriverReady with fixture stage scripts.
#
# Every manifest here is synthetic (tests/drill-lifecycle/fixtures/schedule): no value comes from a real run. A manifest read from JSON holds the instants of a blackout window as DateTime
# values (ConvertFrom-Json), and a manifest built from text holds them as strings: the tests use both. One process runs every file of tests/unit (CI), so this file records the
# libraries that were loaded before it, imports its own plainly (never -Force) and removes only what it loaded.

BeforeDiscovery {
    $script:GrammarOk = @(
        @{ Expression = '* * * * *' }
        @{ Expression = '*/15 * * * *' }
        @{ Expression = '0 2 * * 0' }
        @{ Expression = '0 2 * * 7' }
        @{ Expression = '5,10 1-3 * * *' }
        @{ Expression = '0-30/10 * * * *' }
        @{ Expression = '0 0 1,15 1-12/3 1-5' }
        @{ Expression = '00 02 01 01 00' }
        @{ Expression = '59 23 31 12 7' }
    )
    # Each row breaks one rule; Field is the word that the message must name.
    $script:GrammarRefused = @(
        @{ Name = 'a name in the day of week (MON)'; Expression = '0 2 * * MON'; Field = 'day-of-week' }
        @{ Name = 'a name in the month (JAN)'; Expression = '0 2 1 JAN *'; Field = 'month' }
        @{ Name = 'a lower-case name in the month'; Expression = '0 2 1 jan *'; Field = 'month' }
        @{ Name = 'a minute range written backwards'; Expression = '30-10 * * * *'; Field = 'minute' }
        @{ Name = 'an hour range written backwards'; Expression = '0 23-1 * * *'; Field = 'hour' }
        @{ Name = 'a day-of-month range written backwards'; Expression = '0 0 20-10 * *'; Field = 'day-of-month' }
        @{ Name = 'a month range written backwards'; Expression = '0 0 1 12-1 *'; Field = 'month' }
        @{ Name = 'a day-of-week range written backwards'; Expression = '0 0 * * 5-1'; Field = 'day-of-week' }
        @{ Name = 'a day-of-week range from 7 to 0'; Expression = '0 0 * * 7-0'; Field = 'day-of-week' }
        @{ Name = 'minute 60'; Expression = '60 * * * *'; Field = 'minute' }
        @{ Name = 'hour 24'; Expression = '0 24 * * *'; Field = 'hour' }
        @{ Name = 'day of month 0'; Expression = '0 0 0 * *'; Field = 'day-of-month' }
        @{ Name = 'day of month 32'; Expression = '0 0 32 * *'; Field = 'day-of-month' }
        @{ Name = 'month 0'; Expression = '0 0 1 0 *'; Field = 'month' }
        @{ Name = 'month 13'; Expression = '0 0 1 13 *'; Field = 'month' }
        @{ Name = 'day of week 8'; Expression = '0 0 * * 8'; Field = 'day-of-week' }
        @{ Name = 'a step of 0'; Expression = '*/0 * * * *'; Field = 'minute' }
        @{ Name = 'a step after a single number'; Expression = '5/10 * * * *'; Field = 'minute' }
        @{ Name = 'a three-digit step'; Expression = '*/100 * * * *'; Field = 'minute' }
        @{ Name = 'an empty item in a list'; Expression = '1,,2 * * * *'; Field = 'minute' }
        @{ Name = 'a question mark'; Expression = '0 0 ? * *'; Field = 'day-of-month' }
        @{ Name = 'a negative number'; Expression = '-1 * * * *'; Field = 'minute' }
    )
    $script:ShapeRefused = @(
        @{ Name = 'four fields'; Expression = '0 2 * *' }
        @{ Name = 'six fields'; Expression = '0 0 2 * * *' }
        @{ Name = 'two spaces between fields'; Expression = '0  2 * * *' }
        @{ Name = 'a trailing space'; Expression = '0 2 * * * ' }
        @{ Name = 'a leading space'; Expression = ' 0 2 * * *' }
        @{ Name = 'a tab between fields'; Expression = "0`t2 * * *" }
        @{ Name = 'the empty text'; Expression = '' }
    )
    $script:Instant = @(
        @{ Name = 'a local time'; Kind = 'Local' }
        @{ Name = 'a time of unspecified kind'; Kind = 'Unspecified' }
    )
    # The expressions of the interval rule. Valid: one minute value (every gap is a whole number of hours). Refused: two or more minute values (a gap of at most 59).
    $script:IntervalOk = @(
        @{ Cron = '0 * * * *'; Why = 'every hour: a gap of exactly 60 minutes' }
        @{ Cron = '0 */2 * * *'; Why = 'every second hour' }
        @{ Cron = '30 23,0 * * *'; Why = 'two firings 60 minutes apart across midnight' }
        @{ Cron = '45 6 * * 1-5'; Why = 'once a day on weekdays' }
    )
    $script:IntervalRefused = @(
        @{ Cron = '* * * * *'; Why = 'every minute' }
        @{ Cron = '*/5 * * * *'; Why = 'every five minutes' }
        @{ Cron = '0,30 * * * *'; Why = 'twice an hour' }
        @{ Cron = '0,59 */2 * * *'; Why = 'a gap of 59 minutes and then 61' }
        @{ Cron = '0-1 3 * * *'; Why = 'two minutes in a row' }
    )
    # Each row edits the valid manifest (Op set or remove, at the dotted Path) and says what ConvertTo-DrillScheduleEntry must answer.
    $script:SkipRow = @(
        @{ Name = 'an unknown key'; Op = 'set'; Path = 'spec.schedule.timezone'; Value = 'UTC'; Reason = 'unsupported-schedule-key'; Key = 'timezone' }
        @{ Name = 'an extension key (x-)'; Op = 'set'; Path = 'spec.schedule.x-note'; Value = 'text'; Reason = 'unsupported-schedule-key'; Key = 'x-note' }
        @{ Name = 'a key that differs by letter case (Cron)'; Op = 'set'; Path = 'spec.schedule.Cron'; Value = '0 2 * * 1'; Reason = 'unsupported-schedule-key'; Key = 'Cron' }
        @{ Name = 'frequency and cron together'; Op = 'set'; Path = 'spec.schedule.frequency'; Value = 'weekly'; Reason = 'ambiguous-cadence'; Key = '' }
        @{ Name = 'a frequency with no fixed cron (daily)'; Op = 'frequencyOnly'; Path = 'spec.schedule.frequency'; Value = 'daily'; Reason = 'unsupported-frequency'; Key = '' }
        @{ Name = 'a frequency in capital letters'; Op = 'frequencyOnly'; Path = 'spec.schedule.frequency'; Value = 'Weekly'; Reason = 'unsupported-frequency'; Key = '' }
        @{ Name = 'a frequency that is a number'; Op = 'frequencyOnly'; Path = 'spec.schedule.frequency'; Value = 7; Reason = 'unsupported-frequency'; Key = '' }
        @{ Name = 'no cadence at all'; Op = 'remove'; Path = 'spec.schedule.cron'; Value = ''; Reason = 'invalid-manifest'; Key = '' }
        @{ Name = 'a cron range written backwards'; Op = 'set'; Path = 'spec.schedule.cron'; Value = '0 23-1 * * *'; Reason = 'invalid-manifest'; Key = '' }
        @{ Name = 'a cron with a name'; Op = 'set'; Path = 'spec.schedule.cron'; Value = '0 2 * * MON'; Reason = 'invalid-manifest'; Key = '' }
        @{ Name = 'a cron of six fields'; Op = 'set'; Path = 'spec.schedule.cron'; Value = '0 0 2 * * *'; Reason = 'invalid-manifest'; Key = '' }
        @{ Name = 'a cron that is a number'; Op = 'set'; Path = 'spec.schedule.cron'; Value = 5; Reason = 'invalid-manifest'; Key = '' }
        @{ Name = 'a cron that fires every minute'; Op = 'set'; Path = 'spec.schedule.cron'; Value = '* * * * *'; Reason = 'interval-too-short'; Key = '' }
        @{ Name = 'a cron that fires twice an hour'; Op = 'set'; Path = 'spec.schedule.cron'; Value = '0,30 * * * *'; Reason = 'interval-too-short'; Key = '' }
        @{ Name = 'ttlMinutes 29'; Op = 'set'; Path = 'spec.schedule.ttlMinutes'; Value = 29; Reason = 'invalid-ttl'; Key = '' }
        @{ Name = 'ttlMinutes 1441'; Op = 'set'; Path = 'spec.schedule.ttlMinutes'; Value = 1441; Reason = 'invalid-ttl'; Key = '' }
        @{ Name = 'ttlMinutes 0'; Op = 'set'; Path = 'spec.schedule.ttlMinutes'; Value = 0; Reason = 'invalid-ttl'; Key = '' }
        @{ Name = 'ttlMinutes with a fraction'; Op = 'set'; Path = 'spec.schedule.ttlMinutes'; Value = 90.5; Reason = 'invalid-ttl'; Key = '' }
        @{ Name = 'ttlMinutes as text'; Op = 'set'; Path = 'spec.schedule.ttlMinutes'; Value = '120'; Reason = 'invalid-ttl'; Key = '' }
        @{ Name = 'ttlMinutes as a boolean'; Op = 'set'; Path = 'spec.schedule.ttlMinutes'; Value = $true; Reason = 'invalid-ttl'; Key = '' }
        @{ Name = 'budgetUsd 0'; Op = 'set'; Path = 'spec.schedule.budgetUsd'; Value = 0; Reason = 'invalid-manifest'; Key = '' }
        @{ Name = 'a negative budgetUsd'; Op = 'set'; Path = 'spec.schedule.budgetUsd'; Value = -5; Reason = 'invalid-manifest'; Key = '' }
        @{ Name = 'budgetUsd as text'; Op = 'set'; Path = 'spec.schedule.budgetUsd'; Value = '100'; Reason = 'invalid-manifest'; Key = '' }
        @{ Name = 'budgetUsd as a boolean'; Op = 'set'; Path = 'spec.schedule.budgetUsd'; Value = $true; Reason = 'invalid-manifest'; Key = '' }
        @{ Name = 'a blackout item with an extension key'; Op = 'set'; Path = 'spec.schedule.blackoutWindows'; Value = 'extensionItem'; Reason = 'blackout-unsupported'; Key = '' }
        @{ Name = 'a blackout item that ends before it starts'; Op = 'set'; Path = 'spec.schedule.blackoutWindows'; Value = 'backwardsItem'; Reason = 'blackout-unsupported'; Key = '' }
        @{ Name = 'blackoutWindows that is a text'; Op = 'set'; Path = 'spec.schedule.blackoutWindows'; Value = 'not a list'; Reason = 'blackout-unsupported'; Key = '' }
        @{ Name = 'a region that is missing'; Op = 'remove'; Path = 'spec.cell.region'; Value = ''; Reason = 'invalid-manifest'; Key = 'spec.cell.region' }
        @{ Name = 'a region with a capital letter'; Op = 'set'; Path = 'spec.cell.region'; Value = 'WestUS'; Reason = 'invalid-manifest'; Key = 'spec.cell.region' }
        @{ Name = 'a source group that is missing'; Op = 'remove'; Path = 'spec.source.production'; Value = ''; Reason = 'invalid-manifest'; Key = 'spec.source.production' }
        @{ Name = 'a source group with a space'; Op = 'set'; Path = 'spec.source.production'; Value = 'rg with space'; Reason = 'invalid-manifest'; Key = 'spec.source.production' }
        @{ Name = 'a customer that is missing'; Op = 'remove'; Path = 'metadata.customer'; Value = ''; Reason = 'invalid-manifest'; Key = 'metadata.customer' }
        @{ Name = 'a customer with a slash'; Op = 'set'; Path = 'metadata.customer'; Value = 'a/b'; Reason = 'invalid-manifest'; Key = 'metadata.customer' }
        @{ Name = 'a name that is missing'; Op = 'remove'; Path = 'metadata.name'; Value = ''; Reason = 'invalid-manifest'; Key = 'metadata.name' }
        @{ Name = 'a name of 81 characters'; Op = 'set'; Path = 'metadata.name'; Value = ('a' * 81); Reason = 'invalid-manifest'; Key = 'metadata.name' }
        @{ Name = 'another section that is invalid (spec.restore)'; Op = 'set'; Path = 'spec.restore'; Value = 'not an object'; Reason = 'invalid-manifest'; Key = '' }
    )
    $script:BlackoutOk = @(
        @{ Name = 'text instants with Z'; Start = '2026-12-24T00:00:00Z'; End = '2026-12-27T00:00:00Z' }
        @{ Name = 'text instants with an offset'; Start = '2026-12-24T00:00:00+02:00'; End = '2026-12-27T00:00:00-07:00' }
        @{ Name = 'text instants with a fraction of a second'; Start = '2026-12-24T00:00:00.5Z'; End = '2026-12-24T00:00:01.25Z' }
    )
    $script:BlackoutRefused = @(
        @{ Name = 'an instant with no zone'; Start = '2026-12-24T00:00:00'; End = '2026-12-27T00:00:00Z' }
        @{ Name = 'a lower-case z'; Start = '2026-12-24T00:00:00z'; End = '2026-12-27T00:00:00Z' }
        @{ Name = 'a date that does not exist'; Start = '2026-02-30T00:00:00Z'; End = '2026-12-27T00:00:00Z' }
        @{ Name = 'the hour 24'; Start = '2026-12-24T24:00:00Z'; End = '2026-12-27T00:00:00Z' }
        @{ Name = 'white space around an instant'; Start = ' 2026-12-24T00:00:00Z'; End = '2026-12-27T00:00:00Z' }
        @{ Name = 'an end equal to the start'; Start = '2026-12-24T00:00:00Z'; End = '2026-12-24T00:00:00Z' }
        @{ Name = 'an end before the start'; Start = '2026-12-27T00:00:00Z'; End = '2026-12-24T00:00:00Z' }
        @{ Name = 'an end one second before the start'; Start = '2026-12-24T00:00:01Z'; End = '2026-12-24T00:00:00Z' }
        @{ Name = 'an instant that is a number'; Start = 5; End = '2026-12-27T00:00:00Z' }
        @{ Name = 'an instant that is a boolean'; Start = $true; End = '2026-12-27T00:00:00Z' }
    )
    $script:BoundaryRow = @(
        @{ Name = 'the very start'; Offset = 0; Inside = $true }
        @{ Name = 'one second after the start'; Offset = 1; Inside = $true }
        @{ Name = 'one second before the start'; Offset = -1; Inside = $false }
        @{ Name = 'one second before the end'; Offset = 86399; Inside = $true }
        @{ Name = 'the very end'; Offset = 86400; Inside = $false }
        @{ Name = 'one second after the end'; Offset = 86401; Inside = $false }
    )
    $script:StageName = @('stage-2-restore.ps1', 'stage-3-integrity.ps1', 'stage-4-security-scan.ps1', 'stage-5-functional.ps1')
}

BeforeAll {
    Set-StrictMode -Version Latest
    $script:Root = (Resolve-Path (Join-Path $PSScriptRoot '..' '..' '..')).Path
    $script:LibRoot = Join-Path $script:Root 'src' 'scripts' 'dr-pipeline' 'lib'
    $script:FixtureRoot = Join-Path $script:Root 'tests' 'drill-lifecycle' 'fixtures' 'schedule'
    $script:LibName = @('DrillSchedule', 'DrillLifecycle.Common', 'ScanEngine.Common', 'ScanJson', 'ForgeRunTag', 'ManifestExtension', 'DrPipeline.Common', 'StageModule.Common')
    $script:Loaded = @(Get-Module -All | Where-Object { $_.Name -in $script:LibName } | ForEach-Object { [pscustomobject]@{ Name = $_.Name; Path = $_.Path } })
    Import-Module (Join-Path $script:LibRoot 'DrillSchedule.psm1')
    $script:Utc = [System.DateTimeKind]::Utc
    $script:StageRun = @('stage-2-restore.ps1', 'stage-3-integrity.ps1', 'stage-4-security-scan.ps1', 'stage-5-functional.ps1')

    function Get-Manifest {
        param([string]$Name = 'valid-cron')
        ConvertFrom-Json -InputObject ([System.IO.File]::ReadAllText((Join-Path $script:FixtureRoot ($Name + '.json'))))
    }
    function Set-ManifestPath {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
        [CmdletBinding()]
        param([Parameter(Mandatory)]$Manifest, [Parameter(Mandatory)][string]$Path, [string]$Op, $Value)
        $part = $Path.Split('.')
        $node = $Manifest
        for ($index = 0; $index -lt $part.Count - 1; $index++) { $node = $node.PSObject.Properties[$part[$index]].Value }
        $leaf = $part[-1]
        if ($Op -ceq 'remove') { $node.PSObject.Properties.Remove($leaf); return }
        if ($Op -ceq 'frequencyOnly') { $node.PSObject.Properties.Remove('cron') }
        if ($null -ne $node.PSObject.Properties[$leaf]) { $node.PSObject.Properties.Remove($leaf) }
        Add-Member -InputObject $node -NotePropertyName $leaf -NotePropertyValue $Value
    }
    function Get-At {
        param([int]$Year, [int]$Month, [int]$Day, [int]$Hour = 0, [int]$Minute = 0, [int]$Second = 0)
        [datetime]::new($Year, $Month, $Day, $Hour, $Minute, $Second, $script:Utc)
    }
    function Get-Failure {
        param([scriptblock]$Script)
        try { & $Script; $null } catch { $_ }
    }
}

AfterAll {
    foreach ($name in @('DrillSchedule', 'ManifestExtension', 'DrPipeline.Common', 'ForgeRunTag', 'ScanEngine.Common', 'ScanJson', 'DrillLifecycle.Common', 'StageModule.Common')) {
        if ($name -notin @($script:Loaded | ForEach-Object { $_.Name })) { Remove-Module -Name $name -Force -ErrorAction SilentlyContinue }
    }
    foreach ($was in $script:Loaded) { if (-not (Get-Module -Name $was.Name)) { Import-Module $was.Path } }
}

Describe 'the cron grammar of the manifest-extension contract' {
    It 'accepts <Expression>' -ForEach $script:GrammarOk {
        { [void](Test-CronMatch -Expression $Expression -Instant (Get-At 2026 11 10)) } | Should -Not -Throw
    }
    It 'refuses <Name> and names the field <Field>' -ForEach $script:GrammarRefused {
        $failure = Get-Failure { Test-CronMatch -Expression $Expression -Instant (Get-At 2026 11 10) }
        $failure | Should -Not -BeNullOrEmpty
        $failure.Exception | Should -BeOfType ([System.ArgumentException])
        $failure.Exception.Message | Should -Match ([regex]::Escape($Field))
        $failure.Exception.Message | Should -Not -Match ([regex]::Escape($Expression)) -Because 'the message never repeats the expression'
    }
    It 'refuses <Name> with an ArgumentException' -ForEach $script:ShapeRefused {
        $failure = Get-Failure { Get-CronOccurrence -Expression $Expression -FromUtc (Get-At 2026 11 10) -ToUtc (Get-At 2026 11 11) }
        $failure | Should -Not -BeNullOrEmpty
        $failure.Exception | Should -BeOfType ([System.ArgumentException])
    }
    It 'refuses a $null expression' {
        (Get-Failure { Test-CronMatch -Expression $null -Instant (Get-At 2026 11 10) }).Exception | Should -BeOfType ([System.ArgumentException])
    }
}

Describe 'Test-CronMatch and Get-CronOccurrence' {
    It 'fires a weekly cron on Sunday at 02:00 and on no other minute of that day' {
        Test-CronMatch -Expression '0 2 * * 0' -Instant (Get-At 2026 10 25 2 0) | Should -BeTrue
        Test-CronMatch -Expression '0 2 * * 0' -Instant (Get-At 2026 10 25 2 1) | Should -BeFalse
        Test-CronMatch -Expression '0 2 * * 0' -Instant (Get-At 2026 10 25 3 0) | Should -BeFalse
        Test-CronMatch -Expression '0 2 * * 0' -Instant (Get-At 2026 10 26 2 0) | Should -BeFalse -Because 'Monday'
    }
    It 'reads day of week 7 as Sunday, like 0' {
        Test-CronMatch -Expression '0 2 * * 7' -Instant (Get-At 2026 10 25 2 0) | Should -BeTrue
        Test-CronMatch -Expression '0 2 * * 7' -Instant (Get-At 2026 10 26 2 0) | Should -BeFalse
        $zero = Get-CronOccurrence -Expression '0 2 * * 0' -FromUtc (Get-At 2026 10 1) -ToUtc (Get-At 2026 12 31)
        $seven = Get-CronOccurrence -Expression '0 2 * * 7' -FromUtc (Get-At 2026 10 1) -ToUtc (Get-At 2026 12 31)
        ($seven | ForEach-Object { $_.Ticks }) | Should -Be ($zero | ForEach-Object { $_.Ticks })
        $zero.Count | Should -Be 13
    }
    It 'reads a range that ends at 7 as including Sunday, and a list of 0 and 7 as one Sunday' {
        $range = Get-CronOccurrence -Expression '0 0 * * 5-7' -FromUtc (Get-At 2026 11 9) -ToUtc (Get-At 2026 11 15 23 59)
        @($range | ForEach-Object { [int]$_.DayOfWeek }) | Should -Be @(5, 6, 0)
        (Get-CronOccurrence -Expression '0 0 * * 0,7' -FromUtc (Get-At 2026 11 9) -ToUtc (Get-At 2026 11 15 23 59)).Count | Should -Be 1
    }
    It 'fires on a day of the month OR a day of the week when both are restricted (the 15th, or a Monday)' {
        $days = Get-CronOccurrence -Expression '0 0 15 * 1' -FromUtc (Get-At 2026 11 1) -ToUtc (Get-At 2026 11 30 23 59)
        @($days | ForEach-Object { $_.Day }) | Should -Be @(2, 9, 15, 16, 23, 30)
    }
    It 'fires on a day of the week alone when the day of the month is *' {
        $days = Get-CronOccurrence -Expression '0 0 * * 1' -FromUtc (Get-At 2026 11 1) -ToUtc (Get-At 2026 11 30 23 59)
        @($days | ForEach-Object { $_.Day }) | Should -Be @(2, 9, 16, 23, 30)
    }
    It 'fires on a day of the month alone when the day of the week is *' {
        $days = Get-CronOccurrence -Expression '0 0 15 * *' -FromUtc (Get-At 2026 11 1) -ToUtc (Get-At 2026 12 31 23 59)
        @($days | ForEach-Object { $_.ToString('MM-dd', [cultureinfo]::InvariantCulture) }) | Should -Be @('11-15', '12-15')
    }
    It 'counts a field that starts with * as not restricted (the days must then match both: odd days that are Mondays)' {
        $days = Get-CronOccurrence -Expression '0 0 */2 * 1' -FromUtc (Get-At 2026 11 1) -ToUtc (Get-At 2026 11 30 23 59)
        @($days | ForEach-Object { $_.Day }) | Should -Be @(9, 23)
    }
    It 'fires on the leap day only in a leap year' {
        (Get-CronOccurrence -Expression '0 0 29 2 *' -FromUtc (Get-At 2028 2 28) -ToUtc (Get-At 2028 3 1)).Count | Should -Be 1
        (Get-CronOccurrence -Expression '0 0 29 2 *' -FromUtc (Get-At 2027 2 28) -ToUtc (Get-At 2027 3 1)).Count | Should -Be 0
        (Get-CronOccurrence -Expression '0 0 29 2 *' -FromUtc (Get-At 2028 2 28) -ToUtc (Get-At 2028 3 1))[0] | Should -Be (Get-At 2028 2 29)
    }
    It 'fires on the 31st only in a month that has one' {
        $days = Get-CronOccurrence -Expression '0 0 31 * *' -FromUtc (Get-At 2026 10 1) -ToUtc (Get-At 2026 12 31 23 59)
        @($days | ForEach-Object { $_.ToString('MM-dd', [cultureinfo]::InvariantCulture) }) | Should -Be @('10-31', '12-31')
    }
    It 'reads steps and ranges in the minute field' {
        $steps = Get-CronOccurrence -Expression '*/15 3 * * *' -FromUtc (Get-At 2026 11 10 3 0) -ToUtc (Get-At 2026 11 10 3 59)
        @($steps | ForEach-Object { $_.Minute }) | Should -Be @(0, 15, 30, 45)
        $ranged = Get-CronOccurrence -Expression '0-30/10 3 * * *' -FromUtc (Get-At 2026 11 10 3 0) -ToUtc (Get-At 2026 11 10 3 59)
        @($ranged | ForEach-Object { $_.Minute }) | Should -Be @(0, 10, 20, 30)
        $list = Get-CronOccurrence -Expression '5,10 1-2 * * *' -FromUtc (Get-At 2026 11 10) -ToUtc (Get-At 2026 11 10 23 59)
        @($list | ForEach-Object { '{0}:{1}' -f $_.Hour, $_.Minute }) | Should -Be @('1:5', '1:10', '2:5', '2:10')
    }
    It 'reads a step in the day of week over 0 to 7: */2 is Sunday, Tuesday, Thursday and Saturday' {
        $days = Get-CronOccurrence -Expression '0 0 * * */2' -FromUtc (Get-At 2026 11 8) -ToUtc (Get-At 2026 11 14 23 59)
        @($days | ForEach-Object { [int]$_.DayOfWeek }) | Should -Be @(0, 2, 4, 6)
    }
    It 'includes both ends of the range and nothing a second outside it' {
        $at = Get-At 2026 11 10 3 30
        (Get-CronOccurrence -Expression '30 3 * * *' -FromUtc $at -ToUtc $at).Count | Should -Be 1
        (Get-CronOccurrence -Expression '30 3 * * *' -FromUtc $at.AddSeconds(1) -ToUtc $at.AddHours(1)).Count | Should -Be 0
        (Get-CronOccurrence -Expression '30 3 * * *' -FromUtc $at.AddHours(-1) -ToUtc $at.AddSeconds(-1)).Count | Should -Be 0
        (Get-CronOccurrence -Expression '30 3 * * *' -FromUtc $at.AddHours(-1) -ToUtc $at).Count | Should -Be 1
    }
    It 'returns DateTime values of kind Utc on a whole minute' {
        $found = Get-CronOccurrence -Expression '*/20 * * * *' -FromUtc (Get-At 2026 11 10 3 5 30) -ToUtc (Get-At 2026 11 10 4 5)
        $found.Count | Should -Be 3
        foreach ($item in $found) {
            $item.Kind | Should -Be ([System.DateTimeKind]::Utc)
            $item.Second | Should -Be 0
            $item.Ticks % [System.TimeSpan]::TicksPerMinute | Should -Be 0
        }
    }
    It 'returns a list whole: empty stays an empty array, one stays an array, two and more stay in order' {
        $none = Get-CronOccurrence -Expression '0 0 1 1 *' -FromUtc (Get-At 2026 11 10) -ToUtc (Get-At 2026 11 11)
        ($null -eq $none) | Should -BeFalse
        ($none -is [array]) | Should -BeTrue
        $none.Count | Should -Be 0
        $one = Get-CronOccurrence -Expression '0 0 * * *' -FromUtc (Get-At 2026 11 10) -ToUtc (Get-At 2026 11 10 23 59)
        ($one -is [array]) | Should -BeTrue
        $one.Count | Should -Be 1
        $two = Get-CronOccurrence -Expression '0 0 * * *' -FromUtc (Get-At 2026 11 10) -ToUtc (Get-At 2026 11 11 23 59)
        $two.Count | Should -Be 2
        $two[0] | Should -BeLessThan $two[1]
    }
    It 'refuses a <Name> as an instant or as either end of the range' -ForEach $script:Instant {
        $bad = [datetime]::SpecifyKind((Get-At 2026 11 10), [System.DateTimeKind]::$Kind)
        (Get-Failure { Test-CronMatch -Expression '* * * * *' -Instant $bad }).Exception | Should -BeOfType ([System.ArgumentException])
        (Get-Failure { Get-CronOccurrence -Expression '* * * * *' -FromUtc $bad -ToUtc (Get-At 2026 11 11) }).Exception.ParamName | Should -Be 'FromUtc'
        (Get-Failure { Get-CronOccurrence -Expression '* * * * *' -FromUtc (Get-At 2026 11 10) -ToUtc $bad }).Exception.ParamName | Should -Be 'ToUtc'
    }
    It 'refuses a start after the end, a range of more than 3,660 days and more than 20,000 occurrences' {
        (Get-Failure { Get-CronOccurrence -Expression '0 0 * * *' -FromUtc (Get-At 2026 11 11) -ToUtc (Get-At 2026 11 10) }).Exception | Should -BeOfType ([System.ArgumentException])
        (Get-Failure { Get-CronOccurrence -Expression '0 0 * * *' -FromUtc (Get-At 2026 1 1) -ToUtc (Get-At 2036 1 10) }).Exception | Should -BeOfType ([System.ArgumentException])
        (Get-CronOccurrence -Expression '0 0 1 1 *' -FromUtc (Get-At 2026 1 1) -ToUtc (Get-At 2036 1 1)).Count | Should -Be 11
        (Get-Failure { Get-CronOccurrence -Expression '* * * * *' -FromUtc (Get-At 2026 1 1) -ToUtc (Get-At 2026 1 20) }).Exception | Should -BeOfType ([System.ArgumentException])
    }
}

Describe 'Test-BlackoutWindow' {
    It 'evaluates <Name>' -ForEach $script:BlackoutOk {
        Test-BlackoutWindow -Window @{ start = $Start; end = $End } | Should -BeTrue
        Test-BlackoutWindow -Window ([pscustomobject]@{ start = $Start; end = $End; reason = 'freeze' }) | Should -BeTrue
    }
    It 'cannot evaluate <Name>' -ForEach $script:BlackoutRefused {
        Test-BlackoutWindow -Window @{ start = $Start; end = $End } | Should -BeFalse
    }
    It 'cannot evaluate an item that is not an object, lacks a member, has another member or has a reason that is not text' {
        Test-BlackoutWindow -Window 'text' | Should -BeFalse
        Test-BlackoutWindow -Window 5 | Should -BeFalse
        Test-BlackoutWindow -Window @('2026-12-24T00:00:00Z', '2026-12-25T00:00:00Z') | Should -BeFalse
        Test-BlackoutWindow -Window $null | Should -BeFalse
        Test-BlackoutWindow -Window @{ start = '2026-12-24T00:00:00Z' } | Should -BeFalse
        Test-BlackoutWindow -Window @{ end = '2026-12-24T00:00:00Z' } | Should -BeFalse
        Test-BlackoutWindow -Window @{ start = '2026-12-24T00:00:00Z'; end = '2026-12-25T00:00:00Z'; note = 'x' } | Should -BeFalse
        Test-BlackoutWindow -Window @{ start = '2026-12-24T00:00:00Z'; end = '2026-12-25T00:00:00Z'; 'x-note' = 'x' } | Should -BeFalse
        Test-BlackoutWindow -Window @{ start = '2026-12-24T00:00:00Z'; end = '2026-12-25T00:00:00Z'; reason = 5 } | Should -BeFalse
        Test-BlackoutWindow -Window @{ start = '2026-12-24T00:00:00Z'; end = '2026-12-25T00:00:00Z'; reason = ('a' * 257) } | Should -BeFalse
        Test-BlackoutWindow -Window @{ start = '2026-12-24T00:00:00Z'; end = '2026-12-25T00:00:00Z'; reason = ('a' * 256) } | Should -BeTrue
        Test-BlackoutWindow -Window @{ Start = '2026-12-24T00:00:00Z'; End = '2026-12-25T00:00:00Z' } | Should -BeFalse -Because 'member names are compared exactly'
    }
    It 'reads a DateTime of kind Utc or Local and a DateTimeOffset as an instant with a zone, and refuses one of unspecified kind' {
        $start = Get-At 2026 12 24
        Test-BlackoutWindow -Window @{ start = $start; end = $start.AddDays(1) } | Should -BeTrue
        Test-BlackoutWindow -Window @{ start = $start.ToLocalTime(); end = $start.AddDays(1).ToLocalTime() } | Should -BeTrue
        Test-BlackoutWindow -Window @{ start = [datetimeoffset]$start; end = [datetimeoffset]$start.AddDays(1) } | Should -BeTrue
        $unspecified = [datetime]::SpecifyKind($start, [System.DateTimeKind]::Unspecified)
        Test-BlackoutWindow -Window @{ start = $unspecified; end = $start.AddDays(1) } | Should -BeFalse
    }
    It 'says whether an instant is inside: <Name> (start included, end excluded)' -ForEach $script:BoundaryRow {
        $window = @{ start = '2026-12-24T00:00:00Z'; end = '2026-12-25T00:00:00Z' }
        Test-BlackoutWindow -Window $window -Instant (Get-At 2026 12 24).AddSeconds($Offset) | Should -Be $Inside
    }
    It 'compares an offset instant by the moment it names' {
        $window = @{ start = '2026-12-24T02:00:00+02:00'; end = '2026-12-25T02:00:00+02:00' }
        Test-BlackoutWindow -Window $window -Instant (Get-At 2026 12 24) | Should -BeTrue
        Test-BlackoutWindow -Window $window -Instant (Get-At 2026 12 23 23 59 59) | Should -BeFalse
    }
    It 'raises an ArgumentException for an item it cannot evaluate when an instant is given, and for an instant that is not UTC' {
        (Get-Failure { Test-BlackoutWindow -Window @{ start = 'x'; end = 'y' } -Instant (Get-At 2026 12 24) }).Exception | Should -BeOfType ([System.ArgumentException])
        $local = [datetime]::SpecifyKind((Get-At 2026 12 24), [System.DateTimeKind]::Local)
        (Get-Failure { Test-BlackoutWindow -Window @{ start = '2026-12-24T00:00:00Z'; end = '2026-12-25T00:00:00Z' } -Instant $local }).Exception | Should -BeOfType ([System.ArgumentException])
    }
}

Describe 'Test-DrillScheduleSpec' {
    It 'is valid for a cron and returns the normalized spec' {
        $result = Test-DrillScheduleSpec -Schedule ([pscustomobject]@{ cron = '30 3 * * 1-5'; ttlMinutes = 120; budgetUsd = 250.5 })
        $result.Valid | Should -BeTrue
        $result.Reason | Should -BeNullOrEmpty
        $result.Cron | Should -BeExactly '30 3 * * 1-5'
        $result.TtlMinutes | Should -Be 120
        $result.BudgetUsd | Should -Be 250.5
        @($result.BlackoutWindow).Count | Should -Be 0
    }
    It 'maps the frequency <Word> to its fixed UTC cron' -ForEach @(
        @{ Word = 'weekly'; Cron = '0 2 * * 0' }
        @{ Word = 'monthly'; Cron = '0 2 1 * *' }
        @{ Word = 'quarterly'; Cron = '0 2 1 1,4,7,10 *' }
    ) {
        $result = Test-DrillScheduleSpec -Schedule ([pscustomobject]@{ frequency = $Word })
        $result.Valid | Should -BeTrue
        $result.Cron | Should -BeExactly $Cron
    }
    It 'defaults ttlMinutes to 480 and the budget to null' {
        $result = Test-DrillScheduleSpec -Schedule ([pscustomobject]@{ frequency = 'weekly' })
        $result.TtlMinutes | Should -Be 480
        ($null -eq $result.BudgetUsd) | Should -BeTrue
    }
    It 'accepts the bounds of ttlMinutes: <Ttl>' -ForEach @(@{ Ttl = 30 }, @{ Ttl = 31 }, @{ Ttl = 480 }, @{ Ttl = 1439 }, @{ Ttl = 1440 }, @{ Ttl = 480.0 }, @{ Ttl = [long]60 }) {
        $result = Test-DrillScheduleSpec -Schedule ([pscustomobject]@{ frequency = 'weekly'; ttlMinutes = $Ttl })
        $result.Valid | Should -BeTrue
        $result.TtlMinutes | Should -Be ([int]$Ttl)
    }
    It 'accepts a small positive budget and refuses zero' {
        (Test-DrillScheduleSpec -Schedule ([pscustomobject]@{ frequency = 'weekly'; budgetUsd = 0.01 })).Valid | Should -BeTrue
        (Test-DrillScheduleSpec -Schedule ([pscustomobject]@{ frequency = 'weekly'; budgetUsd = 0 })).Valid | Should -BeFalse
        (Test-DrillScheduleSpec -Schedule ([pscustomobject]@{ frequency = 'weekly'; budgetUsd = [double]::NaN })).Valid | Should -BeFalse
        (Test-DrillScheduleSpec -Schedule ([pscustomobject]@{ frequency = 'weekly'; budgetUsd = [double]::PositiveInfinity })).Valid | Should -BeFalse
    }
    It 'accepts the cron <Cron> (<Why>)' -ForEach $script:IntervalOk {
        $result = Test-DrillScheduleSpec -Schedule ([pscustomobject]@{ cron = $Cron })
        $result.Valid | Should -BeTrue
    }
    It 'refuses the cron <Cron> (<Why>) as interval-too-short' -ForEach $script:IntervalRefused {
        $result = Test-DrillScheduleSpec -Schedule ([pscustomobject]@{ cron = $Cron })
        $result.Valid | Should -BeFalse
        $result.Reason | Should -BeExactly 'interval-too-short'
    }
    It 'refuses anything that is not an object' -ForEach @(@{ Kind = 'a text' }, @{ Kind = 'a number' }, @{ Kind = 'a list' }, @{ Kind = 'null' }) {
        $value = switch ($Kind) { 'a text' { 'weekly' } 'a number' { 5 } 'a list' { @('weekly') } default { $null } }
        $result = Test-DrillScheduleSpec -Schedule $value
        $result.Valid | Should -BeFalse
        $result.Reason | Should -BeExactly 'invalid-manifest'
    }
    It 'names an unknown key in Key, with a control character shown as ? and the name cut at 64 characters' {
        $odd = "x-a`nb"
        $result = Test-DrillScheduleSpec -Schedule @{ frequency = 'weekly'; $odd = 1 }
        $result.Reason | Should -BeExactly 'unsupported-schedule-key'
        $result.Key | Should -BeExactly 'x-a?b'
        $long = Test-DrillScheduleSpec -Schedule @{ frequency = 'weekly'; ('k' * 80) = 1 }
        $long.Key.Length | Should -Be 64
    }
    It 'returns the keys in a stable order: the first unknown key in ordinal order is the one named' {
        $result = Test-DrillScheduleSpec -Schedule @{ frequency = 'weekly'; zebra = 1; apple = 2 }
        $result.Key | Should -BeExactly 'apple'
    }
}

Describe 'ConvertTo-DrillScheduleEntry' {
    It 'reads the valid cron manifest into the entry that the job needs (a manifest read from JSON, whose blackout instants are DateTime values)' {
        $result = ConvertTo-DrillScheduleEntry -Manifest (Get-Manifest 'valid-cron')
        $result.Status | Should -BeExactly 'scheduled'
        $result.Reason | Should -BeNullOrEmpty
        $entry = $result.Entry
        ($entry.PSObject.Properties.Name -join ',') | Should -BeExactly 'scheduleId,customerId,cellId,region,sourceCellRg,cron,ttlMinutes,budgetUsd,blackoutWindows'
        $entry.scheduleId | Should -BeExactly 'weekly-validation'
        $entry.cellId | Should -BeExactly 'weekly-validation'
        $entry.customerId | Should -BeExactly 'contoso-demo'
        $entry.region | Should -BeExactly 'westus'
        $entry.sourceCellRg | Should -BeExactly 'rg-forge-demo-source'
        $entry.cron | Should -BeExactly '30 3 * * 1-5'
        $entry.ttlMinutes | Should -Be 120
        $entry.budgetUsd | Should -Be 250.5
        @($entry.blackoutWindows).Count | Should -Be 1
        $entry.blackoutWindows[0].start | Should -BeExactly '2026-12-24T00:00:00Z'
        $entry.blackoutWindows[0].end | Should -BeExactly '2026-12-27T00:00:00Z'
        $entry.blackoutWindows[0].reason | Should -BeExactly 'year-end freeze'
    }
    It 'reads the same manifest built from text (blackout instants as strings) into the same entry' {
        $text = @{ metadata = @{ name = 'weekly-validation'; customer = 'contoso-demo' }
            spec = @{ cell = @{ region = 'westus' }; source = @{ production = 'rg-forge-demo-source'; backupProvider = 'azure-backup' }
                schedule = @{ cron = '30 3 * * 1-5'; ttlMinutes = 120; budgetUsd = 250.5; blackoutWindows = @(@{ start = '2026-12-24T00:00:00Z'; end = '2026-12-27T00:00:00Z'; reason = 'year-end freeze' }) } } }
        $fromText = ConvertTo-DrillScheduleEntry -Manifest $text
        $fromJson = ConvertTo-DrillScheduleEntry -Manifest (Get-Manifest 'valid-cron')
        $fromText.Status | Should -BeExactly 'scheduled'
        (ConvertTo-Json -InputObject $fromText.Entry -Compress -Depth 6) | Should -BeExactly (ConvertTo-Json -InputObject $fromJson.Entry -Compress -Depth 6)
    }
    It 'maps a frequency to its cron, defaults the time to live and the budget, and keeps blackoutWindows a list' {
        $result = ConvertTo-DrillScheduleEntry -Manifest (Get-Manifest 'valid-frequency')
        $result.Status | Should -BeExactly 'scheduled'
        $result.Entry.cron | Should -BeExactly '0 2 1 * *'
        $result.Entry.ttlMinutes | Should -Be 480
        ($null -eq $result.Entry.budgetUsd) | Should -BeTrue
        ($result.Entry.blackoutWindows -is [array]) | Should -BeTrue
        @($result.Entry.blackoutWindows).Count | Should -Be 0
    }
    It 'gives none for a manifest whose only schedule is the older spec.validation.schedule: it never starts a drill by itself' {
        $result = ConvertTo-DrillScheduleEntry -Manifest (Get-Manifest 'legacy-schedule-only')
        $result.Status | Should -BeExactly 'none'
        ($null -eq $result.Entry) | Should -BeTrue
        $result.ScheduleId | Should -BeExactly 'legacy-schedule-only'
    }
    It 'gives none for a manifest with no spec, no metadata or no schedule, and for what is not a manifest' -ForEach @(@{ Kind = 'empty object' }, @{ Kind = 'text' }, @{ Kind = 'null' }, @{ Kind = 'no spec' }) {
        $value = switch ($Kind) { 'empty object' { [pscustomobject]@{} } 'text' { 'manifest' } 'no spec' { [pscustomobject]@{ metadata = [pscustomobject]@{ name = 'x' } } } default { $null } }
        (ConvertTo-DrillScheduleEntry -Manifest $value).Status | Should -BeExactly 'none'
    }
    It 'skips for <Name> with the reason <Reason>' -ForEach $script:SkipRow {
        $manifest = Get-Manifest 'valid-cron'
        $edit = $Value
        if ($edit -ceq 'extensionItem') { $edit = @([pscustomobject]@{ start = '2026-12-24T00:00:00Z'; end = '2026-12-27T00:00:00Z'; 'x-note' = 'y' }) }
        if ($edit -ceq 'backwardsItem') { $edit = @([pscustomobject]@{ start = '2026-12-27T00:00:00Z'; end = '2026-12-24T00:00:00Z' }) }
        Set-ManifestPath -Manifest $manifest -Path $Path -Op $Op -Value $edit
        if ($Reason -ceq 'ambiguous-cadence') { ($manifest.spec.schedule.PSObject.Properties.Name -contains 'cron') | Should -BeTrue -Because 'the edit must leave both cadences in place' }
        $result = ConvertTo-DrillScheduleEntry -Manifest $manifest
        $result.Status | Should -BeExactly 'skipped'
        $result.Reason | Should -BeExactly $Reason
        $result.Entry | Should -BeNullOrEmpty
        if ($Key -ne '') { $result.Key | Should -BeExactly $Key } else { ($null -eq $result.Key) | Should -BeTrue }
    }
    It 'keeps the schedule id of a skipped manifest when its name is readable' {
        $manifest = Get-Manifest 'valid-cron'
        Set-ManifestPath -Manifest $manifest -Path 'spec.schedule.ttlMinutes' -Op 'set' -Value 5
        (ConvertTo-DrillScheduleEntry -Manifest $manifest).ScheduleId | Should -BeExactly 'weekly-validation'
    }
    It 'skips as invalid-manifest, and not with the reason of the schedule, a manifest that has an error outside spec.schedule as well as an invalid schedule' {
        $manifest = Get-Manifest 'valid-cron'
        Set-ManifestPath -Manifest $manifest -Path 'spec.schedule.timezone' -Op 'set' -Value 'UTC'
        Set-ManifestPath -Manifest $manifest -Path 'spec.restore' -Op 'set' -Value 'not an object'
        (Test-DrillScheduleSpec -Schedule $manifest.spec.schedule).Reason | Should -BeExactly 'unsupported-schedule-key' -Because 'the schedule alone would be skipped with its own reason'
        $result = ConvertTo-DrillScheduleEntry -Manifest $manifest
        $result.Status | Should -BeExactly 'skipped'
        $result.Reason | Should -BeExactly 'invalid-manifest'
        ($null -eq $result.Key) | Should -BeTrue
    }
    It 'skips as invalid-manifest an error inside spec.schedule that the scheduler would accept itself (a blackout reason that is <Name>): no rule of the validator is lost' -ForEach @(
        @{ Name = 'text with a space at the start'; Text = ' freeze' }
        @{ Name = 'text with a space at the end'; Text = 'freeze ' }
        @{ Name = 'text with a control character'; Text = "freeze`tthaw" }
        @{ Name = 'the empty text'; Text = '' }
    ) {
        $manifest = Get-Manifest 'valid-cron'
        $manifest.spec.schedule.blackoutWindows[0].reason = $Text
        (Test-DrillScheduleSpec -Schedule $manifest.spec.schedule).Valid | Should -BeTrue -Because 'only the validator of the stage-module framework refuses this reason'
        $result = ConvertTo-DrillScheduleEntry -Manifest $manifest
        $result.Status | Should -BeExactly 'skipped'
        $result.Reason | Should -BeExactly 'invalid-manifest'
        $result.Entry | Should -BeNullOrEmpty
    }
    It 'never copies the addresses of notifyOnFailure into the entry (a canary built at run time)' {
        $canary = ('no.one', 'example.invalid') -join '@'
        $manifest = Get-Manifest 'valid-cron'
        $manifest.spec.validation.notifyOnFailure = @($canary)
        $result = ConvertTo-DrillScheduleEntry -Manifest $manifest
        $result.Status | Should -BeExactly 'scheduled'
        $json = ConvertTo-Json -InputObject $result -Compress -Depth 8
        $json | Should -Not -Match ([regex]::Escape($canary))
        $json | Should -Not -Match 'notifyOnFailure'
    }
    It 'defaults nothing: a missing projection member skips the manifest and names the member' -ForEach @(
        @{ Path = 'metadata.customer'; Key = 'metadata.customer' }
        @{ Path = 'spec.cell.region'; Key = 'spec.cell.region' }
        @{ Path = 'spec.source.production'; Key = 'spec.source.production' }
    ) {
        $manifest = Get-Manifest 'valid-cron'
        Set-ManifestPath -Manifest $manifest -Path $Path -Op 'remove'
        $result = ConvertTo-DrillScheduleEntry -Manifest $manifest
        $result.Status | Should -BeExactly 'skipped'
        $result.Reason | Should -BeExactly 'invalid-manifest'
        $result.Key | Should -BeExactly $Key
    }
    It 'does not change the manifest it reads' {
        $manifest = Get-Manifest 'valid-cron'
        $before = ConvertTo-Json -InputObject $manifest -Compress -Depth 8
        [void](ConvertTo-DrillScheduleEntry -Manifest $manifest)
        (ConvertTo-Json -InputObject $manifest -Compress -Depth 8) | Should -BeExactly $before
    }
}

Describe 'Export-DrillSchedules and ConvertFrom-DrillScheduleExport' {
    It 'projects the manifests into schedules and skipped, and carries customerId and cellId' {
        $bad = Get-Manifest 'valid-cron'
        $bad.metadata.name = 'broken-one'
        $bad.spec.schedule.ttlMinutes = 5
        $export = Export-DrillSchedules -Manifest @((Get-Manifest 'valid-cron'), (Get-Manifest 'valid-frequency'), (Get-Manifest 'legacy-schedule-only'), $bad)
        @($export.schedules).Count | Should -Be 2
        @($export.schedules | ForEach-Object { $_.scheduleId }) | Should -Be @('weekly-validation', 'monthly-recovery')
        @($export.schedules | ForEach-Object { $_.customerId }) | Should -Be @('contoso-demo', 'fabrikam-demo')
        @($export.schedules | ForEach-Object { $_.cellId }) | Should -Be @('weekly-validation', 'monthly-recovery')
        @($export.skipped).Count | Should -Be 1
        $export.skipped[0].scheduleId | Should -BeExactly 'broken-one'
        $export.skipped[0].reason | Should -BeExactly 'invalid-ttl'
    }
    It 'returns lists for none, one and two manifests' {
        $none = Export-DrillSchedules -Manifest @()
        ($none.schedules -is [array]) | Should -BeTrue
        @($none.schedules).Count | Should -Be 0
        ($none.skipped -is [array]) | Should -BeTrue
        $one = Export-DrillSchedules -Manifest (Get-Manifest 'valid-cron')
        ($one.schedules -is [array]) | Should -BeTrue
        @($one.schedules).Count | Should -Be 1
        (Export-DrillSchedules -Manifest @((Get-Manifest 'valid-cron'), (Get-Manifest 'valid-frequency'))).schedules.Count | Should -Be 2
    }
    It 'skips a second manifest with the same name (the run id of a window comes from the schedule id)' {
        $twin = Get-Manifest 'valid-frequency'
        $twin.metadata.name = 'weekly-validation'
        $export = Export-DrillSchedules -Manifest @((Get-Manifest 'valid-cron'), $twin)
        @($export.schedules).Count | Should -Be 1
        $export.skipped[0].reason | Should -BeExactly 'invalid-manifest'
        $export.skipped[0].key | Should -BeExactly 'metadata.name'
    }
    It 'writes the text of FORGE_SCHEDULES with -AsJson and reads it back to the same entries' {
        $json = Export-DrillSchedules -Manifest @((Get-Manifest 'valid-cron'), (Get-Manifest 'valid-frequency')) -AsJson
        $json | Should -BeOfType ([string])
        $read = ConvertFrom-DrillScheduleExport -Json $json
        @($read.Schedule).Count | Should -Be 2
        @($read.Skipped).Count | Should -Be 0
        $read.Schedule[0].customerId | Should -BeExactly 'contoso-demo'
        $read.Schedule[1].cron | Should -BeExactly '0 2 1 * *'
        (Get-OpenWindows -Schedule $read.Schedule -NowUtc (Get-At 2026 11 11 4 0) -StartWindowMinutes 120).Count | Should -Be 1
    }
    It 'carries the skipped manifests through the text, so that the dispatcher can report them' {
        $bad = Get-Manifest 'valid-cron'
        $bad.spec.schedule.cron = '* * * * *'
        $read = ConvertFrom-DrillScheduleExport -Json (Export-DrillSchedules -Manifest $bad -AsJson)
        @($read.Schedule).Count | Should -Be 0
        $read.Skipped[0].scheduleId | Should -BeExactly 'weekly-validation'
        $read.Skipped[0].reason | Should -BeExactly 'interval-too-short'
    }
    It 'judges every entry again when it reads the text: <Name> is skipped as invalid-manifest' -ForEach @(
        @{ Name = 'a cron that fires every minute'; Path = 'cron'; Value = '* * * * *' }
        @{ Name = 'a cron with a name'; Path = 'cron'; Value = '0 2 * * MON' }
        @{ Name = 'a region with a capital letter'; Path = 'region'; Value = 'WestUS' }
        @{ Name = 'a source group with a space'; Path = 'sourceCellRg'; Value = 'rg x' }
        @{ Name = 'a ttl of 29'; Path = 'ttlMinutes'; Value = 29 }
        @{ Name = 'a budget of 0'; Path = 'budgetUsd'; Value = 0 }
        @{ Name = 'a schedule id with a slash'; Path = 'scheduleId'; Value = 'a/b' }
        @{ Name = 'a customer id that is a number'; Path = 'customerId'; Value = 7 }
        @{ Name = 'a blackout window that is a text'; Path = 'blackoutWindows'; Value = 'x' }
    ) {
        $document = ConvertFrom-Json -InputObject (Export-DrillSchedules -Manifest (Get-Manifest 'valid-cron') -AsJson)
        $document.schedules[0].$Path = $Value
        $read = ConvertFrom-DrillScheduleExport -Json (ConvertTo-Json -InputObject $document -Compress -Depth 8)
        @($read.Schedule).Count | Should -Be 0
        @($read.Skipped).Count | Should -Be 1
        $read.Skipped[0].reason | Should -BeExactly 'invalid-manifest'
    }
    It 'reads an empty text as nothing and refuses text that is not JSON or not an object' {
        @((ConvertFrom-DrillScheduleExport -Json '').Schedule).Count | Should -Be 0
        @((ConvertFrom-DrillScheduleExport -Json $null).Schedule).Count | Should -Be 0
        (Get-Failure { ConvertFrom-DrillScheduleExport -Json 'not json' }).Exception | Should -BeOfType ([System.ArgumentException])
        (Get-Failure { ConvertFrom-DrillScheduleExport -Json '[1,2]' }).Exception | Should -BeOfType ([System.ArgumentException])
    }
    It 'skips a second entry with one schedule id when it reads the text' {
        $one = ConvertFrom-Json -InputObject (Export-DrillSchedules -Manifest (Get-Manifest 'valid-cron') -AsJson)
        $one.schedules = @($one.schedules[0], $one.schedules[0])
        $read = ConvertFrom-DrillScheduleExport -Json (ConvertTo-Json -InputObject $one -Compress -Depth 8)
        @($read.Schedule).Count | Should -Be 1
        $read.Skipped[0].key | Should -BeExactly 'scheduleId'
    }
}

Describe 'Get-OpenWindows' {
    BeforeAll {
        $script:Weekly = ConvertFrom-Json -InputObject '{"scheduleId":"weekly-validation","customerId":"contoso-demo","cellId":"weekly-validation","region":"westus","sourceCellRg":"rg-src","cron":"0 2 * * 0","ttlMinutes":480,"budgetUsd":null,"blackoutWindows":[]}'
    }
    It 'returns the window with the run id of the vector weekly-validation at 2026-10-25T02:00:00Z and every member that the queue builds on' {
        $window = Get-OpenWindows -Schedule @($script:Weekly) -NowUtc (Get-At 2026 10 25 2 30) -StartWindowMinutes 120
        $window.Count | Should -Be 1
        ($window[0].PSObject.Properties.Name -join ',') | Should -BeExactly 'scheduleId,customerId,cellId,windowStartUtc,runId,ttlMinutes,budgetUsd,region,sourceCellRg,origin'
        $window[0].runId | Should -BeExactly 'dr-20261025-62a956fd'
        $window[0].windowStartUtc | Should -BeExactly '2026-10-25T02:00:00Z'
        $window[0].scheduleId | Should -BeExactly 'weekly-validation'
        $window[0].customerId | Should -BeExactly 'contoso-demo'
        $window[0].cellId | Should -BeExactly 'weekly-validation'
        $window[0].ttlMinutes | Should -Be 480
        ($null -eq $window[0].budgetUsd) | Should -BeTrue
        $window[0].region | Should -BeExactly 'westus'
        $window[0].sourceCellRg | Should -BeExactly 'rg-src'
        $window[0].origin | Should -BeExactly 'schedule'
    }
    It 'admits a window 120 minutes after its start and not one at 121 minutes (the late window)' {
        (Get-OpenWindows -Schedule @($script:Weekly) -NowUtc (Get-At 2026 10 25 4 0) -StartWindowMinutes 120).Count | Should -Be 1
        (Get-OpenWindows -Schedule @($script:Weekly) -NowUtc (Get-At 2026 10 25 4 1) -StartWindowMinutes 120).Count | Should -Be 0
    }
    It 'holds the bounds to the second: now - startWindow is open, a second older is not; now is open, a second before the start is not' {
        (Get-OpenWindows -Schedule @($script:Weekly) -NowUtc (Get-At 2026 10 25 4 0 0) -StartWindowMinutes 120).Count | Should -Be 1
        (Get-OpenWindows -Schedule @($script:Weekly) -NowUtc (Get-At 2026 10 25 4 0 1) -StartWindowMinutes 120).Count | Should -Be 0
        (Get-OpenWindows -Schedule @($script:Weekly) -NowUtc (Get-At 2026 10 25 2 0 0) -StartWindowMinutes 120).Count | Should -Be 1
        (Get-OpenWindows -Schedule @($script:Weekly) -NowUtc (Get-At 2026 10 25 1 59 59) -StartWindowMinutes 120).Count | Should -Be 0
    }
    It 'reads a now with a fraction of a second as its whole second' {
        $now = (Get-At 2026 10 25 4 0 0).AddMilliseconds(900)
        (Get-OpenWindows -Schedule @($script:Weekly) -NowUtc $now -StartWindowMinutes 120).Count | Should -Be 1
    }
    It 'uses -StartWindowMinutes: 30 minutes is shorter than the 90 minutes since the start' {
        (Get-OpenWindows -Schedule @($script:Weekly) -NowUtc (Get-At 2026 10 25 3 30) -StartWindowMinutes 30).Count | Should -Be 0
        (Get-OpenWindows -Schedule @($script:Weekly) -NowUtc (Get-At 2026 10 25 3 30) -StartWindowMinutes 90).Count | Should -Be 1
    }
    It 'defaults -StartWindowMinutes to 120' {
        (Get-OpenWindows -Schedule @($script:Weekly) -NowUtc (Get-At 2026 10 25 4 0)).Count | Should -Be 1
        (Get-OpenWindows -Schedule @($script:Weekly) -NowUtc (Get-At 2026 10 25 4 1)).Count | Should -Be 0
    }
    It 'refuses -StartWindowMinutes 0 and 1441' {
        (Get-Failure { Get-OpenWindows -Schedule @($script:Weekly) -NowUtc (Get-At 2026 10 25 4 0) -StartWindowMinutes 0 }) | Should -Not -BeNullOrEmpty
        (Get-Failure { Get-OpenWindows -Schedule @($script:Weekly) -NowUtc (Get-At 2026 10 25 4 0) -StartWindowMinutes 1441 }) | Should -Not -BeNullOrEmpty
        (Get-OpenWindows -Schedule @($script:Weekly) -NowUtc (Get-At 2026 10 25 4 0) -StartWindowMinutes 1440).Count | Should -Be 1
    }
    It 'refuses a now that is local or of unspecified kind' -ForEach $script:Instant {
        $bad = [datetime]::SpecifyKind((Get-At 2026 10 25 4 0), [System.DateTimeKind]::$Kind)
        (Get-Failure { Get-OpenWindows -Schedule @($script:Weekly) -NowUtc $bad }).Exception | Should -BeOfType ([System.ArgumentException])
    }
    It 'leaves out a window inside a blackout window, and lists one at the very end of it' {
        $held = ConvertFrom-Json -InputObject '{"scheduleId":"held","customerId":"c","cellId":"held","region":"westus","sourceCellRg":"rg-src","cron":"0 2 * * *","ttlMinutes":480,"budgetUsd":null,"blackoutWindows":[{"start":"2026-12-24T00:00:00Z","end":"2026-12-25T02:00:00Z"}]}'
        (Get-OpenWindows -Schedule @($held) -NowUtc (Get-At 2026 12 24 2 30) -StartWindowMinutes 120).Count | Should -Be 0
        (Get-OpenWindows -Schedule @($held) -NowUtc (Get-At 2026 12 25 2 30) -StartWindowMinutes 120).Count | Should -Be 1 -Because 'the blackout ends at the very minute of the window'
        (Get-OpenWindows -Schedule @($held) -NowUtc (Get-At 2026 12 23 2 30) -StartWindowMinutes 120).Count | Should -Be 1
    }
    It 'lists a window that starts at the first second of a blackout as held' {
        $held = ConvertFrom-Json -InputObject '{"scheduleId":"held","customerId":"c","cellId":"held","region":"westus","sourceCellRg":"rg-src","cron":"0 2 * * *","ttlMinutes":480,"budgetUsd":null,"blackoutWindows":[{"start":"2026-12-24T02:00:00Z","end":"2026-12-24T02:00:01Z"}]}'
        (Get-OpenWindows -Schedule @($held) -NowUtc (Get-At 2026 12 24 2 30) -StartWindowMinutes 120).Count | Should -Be 0
    }
    It 'returns a list whole: none, one, two and a list from two schedules, oldest first inside each schedule' {
        $none = Get-OpenWindows -Schedule @() -NowUtc (Get-At 2026 10 25 4 0)
        ($null -eq $none) | Should -BeFalse
        ($none -is [array]) | Should -BeTrue
        $none.Count | Should -Be 0
        $hourly = ConvertFrom-Json -InputObject '{"scheduleId":"hourly","customerId":"c","cellId":"hourly","region":"westus","sourceCellRg":"rg-src","cron":"15 * * * *","ttlMinutes":60,"budgetUsd":12.5,"blackoutWindows":[]}'
        $one = Get-OpenWindows -Schedule @($script:Weekly) -NowUtc (Get-At 2026 10 25 2 30)
        ($one -is [array]) | Should -BeTrue
        $one.Count | Should -Be 1
        $many = Get-OpenWindows -Schedule @($script:Weekly, $hourly) -NowUtc (Get-At 2026 10 25 3 20) -StartWindowMinutes 125
        @($many | ForEach-Object { $_.scheduleId }) | Should -Be @('weekly-validation', 'hourly', 'hourly', 'hourly')
        @($many | Where-Object { $_.scheduleId -ceq 'hourly' } | ForEach-Object { $_.windowStartUtc }) | Should -Be @('2026-10-25T01:15:00Z', '2026-10-25T02:15:00Z', '2026-10-25T03:15:00Z')
        $many[3].budgetUsd | Should -Be 12.5
        ($many | ForEach-Object { $_.runId } | Select-Object -Unique).Count | Should -Be 4
    }
    It 'accepts a single schedule that is not wrapped in a list' {
        (Get-OpenWindows -Schedule $script:Weekly -NowUtc (Get-At 2026 10 25 2 30)).Count | Should -Be 1
    }
}

Describe 'Test-DrillDriverReady, with fixture stage scripts' {
    BeforeEach {
        $script:Stages = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        [void](New-Item -ItemType Directory -Path $script:Stages)
        $script:Write = {
            param([string]$Name, [string]$Text)
            [System.IO.File]::WriteAllText((Join-Path $script:Stages $Name), $Text, [System.Text.UTF8Encoding]::new($false))
        }
        foreach ($name in $script:StageRun) { & $script:Write $name "param([string]`$SubscriptionId, [string]`$CellType)`n" }
    }
    It 'is true for the real driver name when a stage profile is given and every stage declares CellType' {
        Test-DrillDriverReady -ScriptRoot $script:Stages -DrillScript 'Invoke-DrDrill.ps1' -StageProfilePath 'profile.json' -RestoreMode '' | Should -BeTrue
    }
    It 'is true when -RestoreMode is provider, and false for legacy, any other word or none' {
        Test-DrillDriverReady -ScriptRoot $script:Stages -DrillScript 'Invoke-DrDrill.ps1' -StageProfilePath '' -RestoreMode 'provider' | Should -BeTrue
        Test-DrillDriverReady -ScriptRoot $script:Stages -DrillScript 'Invoke-DrDrill.ps1' -StageProfilePath '' -RestoreMode 'legacy' | Should -BeFalse
        Test-DrillDriverReady -ScriptRoot $script:Stages -DrillScript 'Invoke-DrDrill.ps1' -StageProfilePath '' -RestoreMode 'Provider' | Should -BeFalse
        Test-DrillDriverReady -ScriptRoot $script:Stages -DrillScript 'Invoke-DrDrill.ps1' -StageProfilePath '' -RestoreMode '' | Should -BeFalse
        Test-DrillDriverReady -ScriptRoot $script:Stages -DrillScript 'Invoke-DrDrill.ps1' -StageProfilePath $null -RestoreMode $null | Should -BeFalse
    }
    It 'is false when <Stage> does not declare CellType' -ForEach @(
        @{ Stage = 'stage-2-restore.ps1' }, @{ Stage = 'stage-3-integrity.ps1' }, @{ Stage = 'stage-4-security-scan.ps1' }, @{ Stage = 'stage-5-functional.ps1' }
    ) {
        & $script:Write $Stage "param([string]`$SubscriptionId)`n"
        Test-DrillDriverReady -ScriptRoot $script:Stages -DrillScript 'Invoke-DrDrill.ps1' -StageProfilePath 'profile.json' -RestoreMode '' | Should -BeFalse
    }
    It 'is false when <Stage> is missing or does not parse' -ForEach @(
        @{ Stage = 'stage-2-restore.ps1' }, @{ Stage = 'stage-3-integrity.ps1' }, @{ Stage = 'stage-4-security-scan.ps1' }, @{ Stage = 'stage-5-functional.ps1' }
    ) {
        & $script:Write $Stage "param([string]`$CellType`n"
        Test-DrillDriverReady -ScriptRoot $script:Stages -DrillScript 'Invoke-DrDrill.ps1' -StageProfilePath 'profile.json' -RestoreMode '' | Should -BeFalse
        Remove-Item -LiteralPath (Join-Path $script:Stages $Stage)
        Test-DrillDriverReady -ScriptRoot $script:Stages -DrillScript 'Invoke-DrDrill.ps1' -StageProfilePath 'profile.json' -RestoreMode '' | Should -BeFalse
    }
    It 'reads the param block of the script and nothing else: a function parameter, a variable and a comment are not declarations' {
        & $script:Write 'stage-3-integrity.ps1' "param([string]`$SubscriptionId)`nfunction Inner { param([string]`$CellType) }`n`$CellType = 'x'`n# param(`$CellType)`n"
        Test-DrillDriverReady -ScriptRoot $script:Stages -DrillScript 'Invoke-DrDrill.ps1' -StageProfilePath 'profile.json' -RestoreMode '' | Should -BeFalse
    }
    It 'is false for a stage that has no param block, and reads a parameter name in any letter case' {
        & $script:Write 'stage-5-functional.ps1' "Write-Output 'no param block'`n"
        Test-DrillDriverReady -ScriptRoot $script:Stages -DrillScript 'Invoke-DrDrill.ps1' -StageProfilePath 'profile.json' -RestoreMode '' | Should -BeFalse
        & $script:Write 'stage-5-functional.ps1' "param([string]`$celltype)`n"
        Test-DrillDriverReady -ScriptRoot $script:Stages -DrillScript 'Invoke-DrDrill.ps1' -StageProfilePath 'profile.json' -RestoreMode '' | Should -BeTrue
    }
    It 'does not check a custom drill script, whatever the stage scripts say' {
        foreach ($name in $script:StageRun) { & $script:Write $name "param([string]`$SubscriptionId)`n" }
        Test-DrillDriverReady -ScriptRoot $script:Stages -DrillScript 'Invoke-StandIn.ps1' -StageProfilePath '' -RestoreMode '' | Should -BeTrue
    }
    It 'checks the real driver name in any letter case, so that a differently spelled name cannot skip the guard' {
        foreach ($name in $script:StageRun) { & $script:Write $name "param([string]`$SubscriptionId)`n" }
        Test-DrillDriverReady -ScriptRoot $script:Stages -DrillScript 'invoke-drdrill.ps1' -StageProfilePath 'profile.json' -RestoreMode '' | Should -BeFalse
    }
}

Describe 'the drill-scheduler stage module and its descriptor (the stage-result contract, the stage-descriptor contract)' {
    BeforeAll {
        $script:AdapterPath = Join-Path $script:Root 'src' 'scripts' 'dr-pipeline' 'stage-modules' 'protect' 'drill-scheduler.ps1'
        $script:DescriptorPath = Join-Path $script:Root 'src' 'manifests' 'catalog' 'stage-modules' 'protect' 'drill-scheduler.json'
        $script:DescriptorSchemaPath = Join-Path $script:Root 'src' 'manifests' 'schema' 'stage-module-descriptor.schema.json'
        Import-Module (Join-Path $script:LibRoot 'DrillLifecycle.Common.psm1')
        Import-Module (Join-Path $script:LibRoot 'StageModule.Common.psm1')
        $script:Descriptor = ConvertFrom-Json -InputObject ([System.IO.File]::ReadAllText($script:DescriptorPath))
        $script:WeeklyRun = Get-DrillRunId -ScheduleId 'weekly-validation' -WindowStartUtc '2026-10-25T02:00:00Z'
        function Invoke-Adapter {
            # Runs the adapter in this process with the identity variables of the test only (the three variables are cleared before and restored after) and returns every object it wrote.
            [CmdletBinding()]
            param([hashtable]$EnvironmentValue = @{}, [string]$RunId = $script:WeeklyRun, [switch]$Preflight)
            $names = @('FORGE_RUN_ID', 'FORGE_SCHEDULE_ID', 'FORGE_WINDOW_START_UTC')
            $saved = @{}
            foreach ($key in $names) { $saved[$key] = [System.Environment]::GetEnvironmentVariable($key); [System.Environment]::SetEnvironmentVariable($key, [NullString]::Value) }
            foreach ($key in $EnvironmentValue.Keys) { [System.Environment]::SetEnvironmentVariable($key, $EnvironmentValue[$key]) }
            try { , @(& $script:AdapterPath -Context ([pscustomobject]@{ RunId = $RunId }) -Options @{} -Preflight:$Preflight) }
            finally { foreach ($key in $names) { if ($null -eq $saved[$key]) { [System.Environment]::SetEnvironmentVariable($key, [NullString]::Value) } else { [System.Environment]::SetEnvironmentVariable($key, $saved[$key]) } } }
        }
    }

    Context 'the descriptor' {
        It 'passes the descriptor schema of the stage-module framework, lies in the folder of its stage and is named after its id' {
            $json = [System.IO.File]::ReadAllText($script:DescriptorPath)
            $schema = [System.IO.File]::ReadAllText($script:DescriptorSchemaPath)
            ($json | Test-Json -Schema $schema -ErrorAction SilentlyContinue) | Should -BeTrue
            (Split-Path -Leaf (Split-Path -Parent $script:DescriptorPath)) | Should -BeExactly $script:Descriptor.stage
            [System.IO.Path]::GetFileNameWithoutExtension($script:DescriptorPath) | Should -BeExactly $script:Descriptor.id
        }
        It 'holds the values of the descriptor: protect, scheduler, in-development, weight 0, no prerequisite, the reason manual-trigger' {
            $d = $script:Descriptor
            ($d.id, $d.tier, $d.group, $d.status, $d.stage, $d.class, $d.maturity, $d.verdictSource) -join ',' | Should -BeExactly 'drill-scheduler,P1,drill-lifecycle,in-development,protect,scheduler,ga,control-plane'
            $d.native | Should -BeTrue
            $d.weight | Should -Be 0
            @($d.appliesTo) | Should -Be @('environment')
            @($d.docs) | Should -Be @('S01', 'S05', 'S06', 'S12')
            @($d.reasons) | Should -Be @('manual-trigger')
            @($d.prerequisites).Count | Should -Be 0
            @($d.egress).Count | Should -Be 0
            @($d.retires).Count | Should -Be 0
            $d.billing.model | Should -BeExactly 'episodic'
            $d.billing.unit | Should -BeExactly 'job execution'
            $d.implementation.script | Should -BeExactly 'drill-scheduler.ps1'
        }
        It 'is off, advisory and not required for <CellType>' -ForEach @(
            @{ CellType = 'validation-twin' }, @{ CellType = 'recovery-twin-ephemeral' }, @{ CellType = 'recovery-twin-persistent' }, @{ CellType = 'forensic' }, @{ CellType = 'analytics' }
        ) {
            $row = $script:Descriptor.defaults.byCellType.$CellType
            ($row.enabled, $row.mode, $row.required) -join ',' | Should -BeExactly 'False,advisory,False'
        }
        It 'names the roles of its identity: the built-in Reader and the custom Forge Drill Group Writer with its four actions, both at the subscription' {
            $role = @($script:Descriptor.identityRoles)
            $role.Count | Should -Be 2
            ($role[0].kind, $role[0].name, $role[0].scope) -join ',' | Should -BeExactly 'builtin,Reader,subscription'
            @($role[0].PSObject.Properties.Name) | Should -Not -Contain 'actions'
            ($role[1].kind, $role[1].name, $role[1].scope) -join ',' | Should -BeExactly 'custom,Forge Drill Group Writer,subscription'
            @($role[1].actions) | Should -Be @('Microsoft.Resources/subscriptions/resourceGroups/read', 'Microsoft.Resources/subscriptions/resourceGroups/write', 'Microsoft.Resources/tags/read', 'Microsoft.Resources/tags/write')
        }
        It 'takes no option: the schema is closed and lists none, and the adapter indexes $Options nowhere and passes it to nobody' {
            $script:Descriptor.options.schema.additionalProperties | Should -BeFalse
            @($script:Descriptor.options.schema.properties.PSObject.Properties).Count | Should -Be 0
            $tokens = $null
            $errors = $null
            $tree = [System.Management.Automation.Language.Parser]::ParseFile($script:AdapterPath, [ref]$tokens, [ref]$errors)
            @($errors).Count | Should -Be 0
            $uses = @($tree.FindAll({ param($node) $node -is [System.Management.Automation.Language.VariableExpressionAst] -and $node.VariablePath.UserPath -ceq 'Options' -and $node.Parent -isnot [System.Management.Automation.Language.ParameterAst] }, $true))
            $uses.Count | Should -Be 0 -Because 'the parameter is declared and never read'
        }
    }

    Context 'the adapter' {
        It 'returns not-applicable with the reason manual-trigger for a drill that no scheduler started, as one valid result' {
            $output = Invoke-Adapter
            $output.Count | Should -Be 1
            $result = $output[0]
            ($result.stage, $result.module.id, $result.module.class, $result.module.maturity, $result.coverage.state, $result.coverage.reason) -join ',' | Should -BeExactly 'protect,drill-scheduler,scheduler,ga,not-applicable,manual-trigger'
            (Test-StageModuleResult -Result $result).Valid | Should -BeTrue
        }
        It 'returns complete with one inspected drill window and pointers to the schedule, the run and the window when the environment carries the identity of the run' {
            $output = Invoke-Adapter -EnvironmentValue @{ FORGE_RUN_ID = $script:WeeklyRun; FORGE_SCHEDULE_ID = 'weekly-validation'; FORGE_WINDOW_START_UTC = '2026-10-25T02:00:00Z' }
            $output.Count | Should -Be 1
            $result = $output[0]
            $result.coverage.state | Should -BeExactly 'complete'
            ($result.coverage.scope.unit, $result.coverage.scope.total, $result.coverage.scope.inspected, $result.coverage.scope.skipped, $result.coverage.scope.timedOut, $result.coverage.scope.failed) -join ',' | Should -BeExactly 'drill-window,1,1,0,0,0'
            $result.coverage.fraction | Should -Be 1
            @($result.evidence.queryIds) | Should -Be @('schedule:weekly-validation', "run:$($script:WeeklyRun)", 'window:2026-10-25T02:00:00Z')
            @($result.findings).Count | Should -Be 0
            (Test-StageModuleResult -Result $result).Valid | Should -BeTrue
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
        ) {
            $environment = @{}
            foreach ($key in $Setting.Keys) { $environment[$key] = $Setting[$key] }
            if ($environment.ContainsKey('FORGE_RUN_ID') -and $environment['FORGE_RUN_ID'] -ceq 'weekly') { $environment['FORGE_RUN_ID'] = $script:WeeklyRun }
            if ($environment.ContainsKey('FORGE_RUN_ID') -and $environment['FORGE_RUN_ID'] -ceq 'WEEKLY-UPPER') { $environment['FORGE_RUN_ID'] = $script:WeeklyRun.ToUpperInvariant() }
            $contextRun = if ($Context -ceq 'other') { Get-DrillRunId -ScheduleId 'monthly-recovery' -WindowStartUtc '2026-11-01T02:00:00Z' } else { $script:WeeklyRun }
            $output = Invoke-Adapter -EnvironmentValue $environment -RunId $contextRun
            $output.Count | Should -Be 1
            ($output[0].coverage.state, $output[0].coverage.reason) -join ',' | Should -BeExactly 'not-applicable,manual-trigger'
        }
        It 'returns nothing for -Preflight: it has no prerequisite' {
            $output = Invoke-Adapter -Preflight -EnvironmentValue @{ FORGE_RUN_ID = $script:WeeklyRun; FORGE_SCHEDULE_ID = 'weekly-validation'; FORGE_WINDOW_START_UTC = '2026-10-25T02:00:00Z' }
            $output.Count | Should -Be 0
        }
        It 'only reads: it names no command that writes a file, a tag or a group, calls Azure or starts a process' {
            $tokens = $null
            $errors = $null
            $tree = [System.Management.Automation.Language.Parser]::ParseFile($script:AdapterPath, [ref]$tokens, [ref]$errors)
            $writers = @('Set-Content', 'Add-Content', 'Out-File', 'New-Item', 'Remove-Item', 'Set-Item', 'Copy-Item', 'Move-Item', 'Invoke-ScanAzRest', 'Invoke-RestMethod', 'Invoke-WebRequest', 'az', 'Start-Process', 'Invoke-Expression', 'Write-Host')
            @($tree.FindAll({ param($node) $node -is [System.Management.Automation.Language.CommandAst] -and $node.GetCommandName() -in $writers }, $true)).Count | Should -Be 0
        }
    }
}
