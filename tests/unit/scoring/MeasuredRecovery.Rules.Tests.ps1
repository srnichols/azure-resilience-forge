#Requires -Version 7.4

# Get-MeasuredRecovery, the clocks: where each clock starts and ends, the fallbacks and their bounds,
# which measurement wins, the source and the confidence of a derived value, the estimates, and the verdict table. Instants are seconds after 2026-10-22T10:00:00Z.

BeforeDiscovery {
    # Which of the measurements are present (at the fixed offsets of the It) and what one clock must then say. Offsets: requested 0, job started 60, data ready 600,
    # job completed 900, app ready 1200, recovery point created -300. Every measurement here is a platform measurement, so a derived value is platform and high.
    $script:ClockCase = @(
        @{ Title = 'RTO-data from requested and data ready'; Have = @('restore.requested', 'restore.data.ready'); Clock = 'rtoData'; Value = 600; Bound = 'exact' }
        @{ Title = 'RTO-data ends at the job end when data ready is missing'; Have = @('restore.requested', 'restore.job.completed'); Clock = 'rtoData'; Value = 900; Bound = 'lower-bound' }
        @{ Title = 'RTO-data starts at the job start when requested is missing'; Have = @('restore.job.started', 'restore.data.ready'); Clock = 'rtoData'; Value = 540; Bound = 'lower-bound' }
        @{ Title = 'RTO-data from the job start to the job end'; Have = @('restore.job.started', 'restore.job.completed'); Clock = 'rtoData'; Value = 840; Bound = 'lower-bound' }
        @{ Title = 'RTO-data prefers requested and data ready to the job times'; Have = @('restore.requested', 'restore.data.ready', 'restore.job.started', 'restore.job.completed'); Clock = 'rtoData'; Value = 600; Bound = 'exact' }
        @{ Title = 'RTO-data takes the job end and requested when only data ready is missing'; Have = @('restore.requested', 'restore.job.started', 'restore.job.completed'); Clock = 'rtoData'; Value = 900; Bound = 'lower-bound' }
        @{ Title = 'RTO-data is not measured by a start alone'; Have = @('restore.requested'); Clock = 'rtoData'; Value = 'none'; Bound = 'none' }
        @{ Title = 'RTO-data is not measured by an end alone'; Have = @('restore.data.ready'); Clock = 'rtoData'; Value = 'none'; Bound = 'none' }
        @{ Title = 'RTO-data is not measured by a job end alone'; Have = @('restore.job.completed'); Clock = 'rtoData'; Value = 'none'; Bound = 'none' }
        @{ Title = 'RTO-data is not measured by a job start alone'; Have = @('restore.job.started'); Clock = 'rtoData'; Value = 'none'; Bound = 'none' }
        @{ Title = 'RTO-app from requested and app ready'; Have = @('restore.requested', 'app.ready'); Clock = 'rtoApp'; Value = 1200; Bound = 'exact' }
        @{ Title = 'RTO-app starts at the job start when requested is missing'; Have = @('restore.job.started', 'app.ready'); Clock = 'rtoApp'; Value = 1140; Bound = 'lower-bound' }
        @{ Title = 'RTO-app prefers requested to the job start'; Have = @('restore.requested', 'restore.job.started', 'app.ready'); Clock = 'rtoApp'; Value = 1200; Bound = 'exact' }
        @{ Title = 'RTO-app has no end but app ready: the job end does not stand in for it'; Have = @('restore.requested', 'restore.job.completed', 'restore.data.ready'); Clock = 'rtoApp'; Value = 'none'; Bound = 'none' }
        @{ Title = 'RTO-app is not measured by app ready alone'; Have = @('app.ready'); Clock = 'rtoApp'; Value = 'none'; Bound = 'none' }
        @{ Title = 'RTO-app is not measured by a job end and app ready, which have no start'; Have = @('restore.job.completed', 'app.ready'); Clock = 'rtoApp'; Value = 'none'; Bound = 'none' }
        @{ Title = 'RPO from requested minus the recovery point creation'; Have = @('restore.requested', 'restore.recoverypoint.created'); Clock = 'rpo'; Value = 300; Bound = 'exact' }
        @{ Title = 'RPO from the job start stays exact, because the value can only be too large'; Have = @('restore.job.started', 'restore.recoverypoint.created'); Clock = 'rpo'; Value = 360; Bound = 'exact' }
        @{ Title = 'RPO prefers requested to the job start'; Have = @('restore.requested', 'restore.job.started', 'restore.recoverypoint.created'); Clock = 'rpo'; Value = 300; Bound = 'exact' }
        @{ Title = 'RPO is not measured by the creation time alone'; Have = @('restore.recoverypoint.created'); Clock = 'rpo'; Value = 'none'; Bound = 'none' }
        @{ Title = 'RPO is not measured by requested alone'; Have = @('restore.requested'); Clock = 'rpo'; Value = 'none'; Bound = 'none' }
        @{ Title = 'RPO is the age that the platform reports, before the pair'; Have = @('restore.recoverypoint.age', 'restore.requested', 'restore.recoverypoint.created'); Clock = 'rpo'; Value = 123; Bound = 'exact' }
        @{ Title = 'RPO is the age alone'; Have = @('restore.recoverypoint.age'); Clock = 'rpo'; Value = 123; Bound = 'exact' }
        @{ Title = 'RPO is the pair, before the replication RPO'; Have = @('replication.rpo', 'restore.requested', 'restore.recoverypoint.created'); Clock = 'rpo'; Value = 300; Bound = 'exact' }
        @{ Title = 'RPO is the replication RPO alone'; Have = @('replication.rpo'); Clock = 'rpo'; Value = 77; Bound = 'exact' }
        @{ Title = 'RPO is the age, before the replication RPO'; Have = @('replication.rpo', 'restore.recoverypoint.age'); Clock = 'rpo'; Value = 123; Bound = 'exact' }
    )

    # Two sources for the two ends of RTO-data (requested at 0, data ready at 600) and the source that the span must take: the weaker one. Platform is rank 1, in-guest and
    # forge-timer are rank 2 and equal, and a tie of rank is broken by the name that sorts first in the ordinal order (a default of this implementation).
    $script:SourceCase = @(
        @{ Start = 'platform'; End = 'platform'; Source = 'platform'; Confidence = 'high' }
        @{ Start = 'forge-timer'; End = 'platform'; Source = 'forge-timer'; Confidence = 'medium' }
        @{ Start = 'platform'; End = 'forge-timer'; Source = 'forge-timer'; Confidence = 'medium' }
        @{ Start = 'in-guest'; End = 'platform'; Source = 'in-guest'; Confidence = 'medium' }
        @{ Start = 'platform'; End = 'in-guest'; Source = 'in-guest'; Confidence = 'medium' }
        @{ Start = 'forge-timer'; End = 'forge-timer'; Source = 'forge-timer'; Confidence = 'medium' }
        @{ Start = 'in-guest'; End = 'in-guest'; Source = 'in-guest'; Confidence = 'medium' }
        @{ Start = 'forge-timer'; End = 'in-guest'; Source = 'forge-timer'; Confidence = 'medium' }
        @{ Start = 'in-guest'; End = 'forge-timer'; Source = 'forge-timer'; Confidence = 'medium' }
    )

    # The verdict table of the clock rules, one scenario for each bound and confidence and the three values around a target of 1800 seconds (one tick below, at, one tick above).
    # Scenarios: exact-high (platform start and end), exact-medium (Forge timers), lower-bound-high (platform job times), lower-bound-medium (Forge timer job times),
    # estimate (an estimate row: exact and low).
    $script:VerdictCase = @(
        @{ Scenario = 'exact-high'; Value = 1799.9999999; Verdict = 'met'; Reason = '' }
        @{ Scenario = 'exact-high'; Value = 1800; Verdict = 'met'; Reason = '' }
        @{ Scenario = 'exact-high'; Value = 1800.0000001; Verdict = 'missed'; Reason = '' }
        @{ Scenario = 'exact-medium'; Value = 1799.9999999; Verdict = 'met'; Reason = '' }
        @{ Scenario = 'exact-medium'; Value = 1800; Verdict = 'met'; Reason = '' }
        @{ Scenario = 'exact-medium'; Value = 1800.0000001; Verdict = 'missed'; Reason = '' }
        @{ Scenario = 'lower-bound-high'; Value = 1799.9999999; Verdict = 'unknown'; Reason = 'lower-bound' }
        @{ Scenario = 'lower-bound-high'; Value = 1800; Verdict = 'unknown'; Reason = 'lower-bound' }
        @{ Scenario = 'lower-bound-high'; Value = 1800.0000001; Verdict = 'missed'; Reason = '' }
        @{ Scenario = 'lower-bound-medium'; Value = 1800; Verdict = 'unknown'; Reason = 'lower-bound' }
        @{ Scenario = 'lower-bound-medium'; Value = 1801; Verdict = 'missed'; Reason = '' }
        @{ Scenario = 'estimate'; Value = 1799.9999999; Verdict = 'unknown'; Reason = 'estimate' }
        @{ Scenario = 'estimate'; Value = 1800; Verdict = 'unknown'; Reason = 'estimate' }
        @{ Scenario = 'estimate'; Value = 0; Verdict = 'unknown'; Reason = 'estimate' }
        @{ Scenario = 'estimate'; Value = 1800.0000001; Verdict = 'missed'; Reason = '' }
        @{ Scenario = 'estimate'; Value = 90000; Verdict = 'missed'; Reason = '' }
        @{ Scenario = 'exact-high'; Value = 0; Verdict = 'met'; Reason = '' }
    )
}

BeforeAll {
    . (Join-Path $PSScriptRoot 'MeasuredRecoveryTestSupport.ps1')
    $script:Import = Import-MeasuredModule
}

AfterAll {
    Remove-MeasuredModule -State $script:Import
}

Describe 'the clocks: where each one starts and ends, and the bound of its value' {
    It '<Title>' -ForEach $script:ClockCase {
        $measurements = @($Have | ForEach-Object { Get-FixedMeasurement -Name $_ })
        $output = Invoke-Recovery -Result @((New-MeasuredResult -Measurement $measurements))
        $clock = $output['clocks'][$Clock]
        if ($Value -is [string]) {
            $clock['valueSeconds'] | Should -BeNullOrEmpty
            $clock.Contains('valueSeconds') | Should -BeTrue
            $clock['source'] | Should -BeExactly 'none'
            $clock['confidence'] | Should -BeExactly 'none'
            $clock['bound'] | Should -BeExactly 'none'
            $clock['reason'] | Should -BeExactly 'not-measured'
            $clock.Contains('startedAt') | Should -BeFalse
            $clock.Contains('endedAt') | Should -BeFalse
        }
        else {
            $clock['valueSeconds'] | Should -Be $Value
            $clock['source'] | Should -BeExactly 'platform'
            $clock['confidence'] | Should -BeExactly 'high'
            $clock['bound'] | Should -BeExactly $Bound
            $clock.Contains('reason') | Should -BeFalse
        }
    }

    It 'writes T0 as requested, else the job start, else null, in the one form of the schema' {
        $both = @((Get-FixedMeasurement -Name 'restore.requested'), (Get-FixedMeasurement -Name 'restore.job.started'))
        (Invoke-Recovery -Result @((New-MeasuredResult -Measurement $both)))['t0'] | Should -BeExactly '2026-10-22T10:00:00Z'
        (Invoke-Recovery -Result @((New-MeasuredResult -Measurement @((Get-FixedMeasurement -Name 'restore.job.started')))))['t0'] | Should -BeExactly '2026-10-22T10:01:00Z'
        (Invoke-Recovery -Result @((New-MeasuredResult -Measurement @((Get-FixedMeasurement -Name 'restore.data.ready')))))['t0'] | Should -BeNullOrEmpty
        (Invoke-Recovery)['t0'] | Should -BeNullOrEmpty
        (Invoke-Recovery).Contains('t0') | Should -BeTrue
    }

    It 'writes the two instants of a clock and keeps a fraction of seven digits without a trailing zero' {
        $measurements = @(
            (Get-InstantMeasurement -Name 'restore.requested' -At 0.5)
            (Get-InstantMeasurement -Name 'restore.data.ready' -At 601.1234567)
        )
        $clock = (Invoke-Recovery -Result @((New-MeasuredResult -Measurement $measurements)))['clocks']['rtoData']
        $clock['startedAt'] | Should -BeExactly '2026-10-22T10:00:00.5Z'
        $clock['endedAt'] | Should -BeExactly '2026-10-22T10:10:01.1234567Z'
        $clock['valueSeconds'] | Should -Be 600.6234567
    }

    It 'never turns an absent value into 0: a clock with no measurement has a null value and every other member says none' {
        $output = Invoke-Recovery -Result @((New-MeasuredResult -Measurement @()))
        foreach ($name in @('rtoData', 'rtoApp', 'rpo')) {
            $output['clocks'][$name]['valueSeconds'] | Should -BeNullOrEmpty
            $output['clocks'][$name].Contains('valueSeconds') | Should -BeTrue
            $output['clocks'][$name]['reason'] | Should -BeExactly 'not-measured'
        }
    }

    It 'reports an inverted pair as clock-order with the two instants kept, and never as 0 or negative' {
        $measurements = @((Get-InstantMeasurement -Name 'restore.requested' -At 100), (Get-InstantMeasurement -Name 'restore.data.ready' -At 40))
        $clock = (Invoke-Recovery -Result @((New-MeasuredResult -Measurement $measurements)))['clocks']['rtoData']
        $clock['valueSeconds'] | Should -BeNullOrEmpty
        $clock['reason'] | Should -BeExactly 'clock-order'
        $clock['startedAt'] | Should -BeExactly '2026-10-22T10:01:40Z'
        $clock['endedAt'] | Should -BeExactly '2026-10-22T10:00:40Z'
        $clock['source'] | Should -BeExactly 'none'
        $clock['confidence'] | Should -BeExactly 'none'
        $clock['bound'] | Should -BeExactly 'none'
    }

    It 'keeps a span of zero seconds: the end at the start is a measurement and not an absent value' {
        $measurements = @((Get-InstantMeasurement -Name 'restore.requested' -At 100), (Get-InstantMeasurement -Name 'restore.data.ready' -At 100))
        $clock = (Invoke-Recovery -Result @((New-MeasuredResult -Measurement $measurements)))['clocks']['rtoData']
        $clock['valueSeconds'] | Should -Be 0
        $clock.Contains('reason') | Should -BeFalse
        $clock['source'] | Should -BeExactly 'platform'
    }

    It 'keeps an age of zero seconds and a replication RPO of zero seconds as values: zero is a measurement and not clock-order' {
        foreach ($name in @('restore.recoverypoint.age', 'replication.rpo')) {
            $clock = (Invoke-Recovery -Result @((New-MeasuredResult -Measurement @((Get-DurationMeasurement -Name $name -Seconds 0)))))['clocks']['rpo']
            $clock['valueSeconds'] | Should -Be 0 -Because $name
            $clock.Contains('reason') | Should -BeFalse -Because $name
            $clock['source'] | Should -BeExactly 'platform' -Because $name
            $clock['bound'] | Should -BeExactly 'exact' -Because $name
        }
    }

    It 'reports a negative age as clock-order without the instants, and a negative replication RPO the same way, and does not fall through to the next definition' {
        $age = (Invoke-Recovery -Result @((New-MeasuredResult -Measurement @((Get-DurationMeasurement -Name 'restore.recoverypoint.age' -Seconds -5), (Get-FixedMeasurement -Name 'restore.requested'), (Get-FixedMeasurement -Name 'restore.recoverypoint.created')))))['clocks']['rpo']
        $age['valueSeconds'] | Should -BeNullOrEmpty
        $age['reason'] | Should -BeExactly 'clock-order'
        $age.Contains('startedAt') | Should -BeFalse
        $replication = (Invoke-Recovery -Result @((New-MeasuredResult -Measurement @((Get-DurationMeasurement -Name 'replication.rpo' -Seconds -1)))))['clocks']['rpo']
        $replication['valueSeconds'] | Should -BeNullOrEmpty
        $replication['reason'] | Should -BeExactly 'clock-order'
    }

    It 'reports a recovery point created after T0 as clock-order and keeps the creation time as the start' {
        $measurements = @((Get-InstantMeasurement -Name 'restore.requested' -At 0), (Get-InstantMeasurement -Name 'restore.recoverypoint.created' -At 50))
        $clock = (Invoke-Recovery -Result @((New-MeasuredResult -Measurement $measurements)))['clocks']['rpo']
        $clock['reason'] | Should -BeExactly 'clock-order'
        $clock['startedAt'] | Should -BeExactly '2026-10-22T10:00:50Z'
        $clock['endedAt'] | Should -BeExactly '2026-10-22T10:00:00Z'
    }

    It 'writes the pair of the RPO as creation time to T0, and none for the age or the replication RPO' {
        $pair = (Invoke-Recovery -Result @((New-MeasuredResult -Measurement @((Get-FixedMeasurement -Name 'restore.requested'), (Get-FixedMeasurement -Name 'restore.recoverypoint.created')))))['clocks']['rpo']
        $pair['startedAt'] | Should -BeExactly '2026-10-22T09:55:00Z'
        $pair['endedAt'] | Should -BeExactly '2026-10-22T10:00:00Z'
        $age = (Invoke-Recovery -Result @((New-MeasuredResult -Measurement @((Get-FixedMeasurement -Name 'restore.recoverypoint.age')))))['clocks']['rpo']
        $age.Contains('startedAt') | Should -BeFalse
        $age.Contains('endedAt') | Should -BeFalse
    }
}

Describe 'the source and the confidence of a value' {
    It 'gives a span from <Start> to <End> the weaker source <Source> and the confidence <Confidence>' -ForEach $script:SourceCase {
        $measurements = @(
            (Get-InstantMeasurement -Name 'restore.requested' -At 0 -Source $Start)
            (Get-InstantMeasurement -Name 'restore.data.ready' -At 600 -Source $End)
        )
        $clock = (Invoke-Recovery -Result @((New-MeasuredResult -Measurement $measurements)))['clocks']['rtoData']
        $clock['source'] | Should -BeExactly $Source
        $clock['confidence'] | Should -BeExactly $Confidence
    }

    It 'takes the source and the confidence of the age as it is given (platform, in-guest, forge-timer)' {
        foreach ($pair in @(@('platform', 'high'), @('in-guest', 'medium'), @('forge-timer', 'medium'))) {
            $clock = (Invoke-Recovery -Result @((New-MeasuredResult -Measurement @((Get-DurationMeasurement -Name 'restore.recoverypoint.age' -Seconds 10 -Source $pair[0])))))['clocks']['rpo']
            $clock['source'] | Should -BeExactly $pair[0]
            $clock['confidence'] | Should -BeExactly $pair[1]
        }
    }

    It 'lets the platform win over a Forge timer and over an in-guest probe, whatever the module id and the value' {
        foreach ($other in @('forge-timer', 'in-guest')) {
            $results = @(
                (New-MeasuredResult -ModuleId 'a-first' -Measurement @((Get-InstantMeasurement -Name 'restore.requested' -At 0 -Source $other), (Get-InstantMeasurement -Name 'restore.data.ready' -At 100 -Source $other)))
                (New-MeasuredResult -ModuleId 'z-last' -Measurement @((Get-InstantMeasurement -Name 'restore.requested' -At 10 -Source 'platform'), (Get-InstantMeasurement -Name 'restore.data.ready' -At 710 -Source 'platform')))
            )
            $clock = (Invoke-Recovery -Result $results)['clocks']['rtoData']
            $clock['valueSeconds'] | Should -Be 700
            $clock['source'] | Should -BeExactly 'platform'
        }
    }

    It 'breaks a tie of rank on the module id in the ordinal order: Z-mod sorts before a-mod, although a culture would sort it after' {
        $results = @(
            (New-MeasuredResult -ModuleId 'a-mod' -Measurement @((Get-InstantMeasurement -Name 'restore.requested' -At 0), (Get-InstantMeasurement -Name 'restore.data.ready' -At 100)))
            (New-MeasuredResult -ModuleId 'Z-mod' -Measurement @((Get-InstantMeasurement -Name 'restore.requested' -At 0), (Get-InstantMeasurement -Name 'restore.data.ready' -At 500)))
        )
        (Invoke-Recovery -Result $results)['clocks']['rtoData']['valueSeconds'] | Should -Be 500
    }

    It 'breaks a tie of rank and module id on the smaller value, for an instant and for a number' {
        $instants = @(
            (New-MeasuredResult -ModuleId 'same' -Measurement @((Get-InstantMeasurement -Name 'restore.requested' -At 0), (Get-InstantMeasurement -Name 'restore.data.ready' -At 900), (Get-InstantMeasurement -Name 'restore.data.ready' -At 500)))
            (New-MeasuredResult -ModuleId 'same' -Measurement @((Get-InstantMeasurement -Name 'restore.data.ready' -At 700)))
        )
        (Invoke-Recovery -Result $instants)['clocks']['rtoData']['valueSeconds'] | Should -Be 500
        $numbers = @(
            (New-MeasuredResult -ModuleId 'same' -Measurement @((Get-DurationMeasurement -Name 'restore.recoverypoint.age' -Seconds 90), (Get-DurationMeasurement -Name 'restore.recoverypoint.age' -Seconds 30)))
            (New-MeasuredResult -ModuleId 'same' -Measurement @((Get-DurationMeasurement -Name 'restore.recoverypoint.age' -Seconds 60)))
        )
        (Invoke-Recovery -Result $numbers)['clocks']['rpo']['valueSeconds'] | Should -Be 30
    }

    It 'breaks a tie of rank, module id and value on the source name: forge-timer before in-guest' {
        $results = @(
            (New-MeasuredResult -ModuleId 'same' -Measurement @((Get-DurationMeasurement -Name 'restore.recoverypoint.age' -Seconds 30 -Source 'in-guest')))
            (New-MeasuredResult -ModuleId 'same' -Measurement @((Get-DurationMeasurement -Name 'restore.recoverypoint.age' -Seconds 30 -Source 'forge-timer')))
        )
        (Invoke-Recovery -Result $results)['clocks']['rpo']['source'] | Should -BeExactly 'forge-timer'
        (Invoke-Recovery -Result @($results[1], $results[0]))['clocks']['rpo']['source'] | Should -BeExactly 'forge-timer'
    }

    It 'chooses the same measurement in every order of three results that report one name' {
        $a = New-MeasuredResult -ModuleId 'm-b' -Measurement @((Get-InstantMeasurement -Name 'restore.requested' -At 5 -Source 'forge-timer'), (Get-InstantMeasurement -Name 'restore.data.ready' -At 50 -Source 'forge-timer'))
        $b = New-MeasuredResult -ModuleId 'm-a' -Measurement @((Get-InstantMeasurement -Name 'restore.requested' -At 6 -Source 'platform'), (Get-InstantMeasurement -Name 'restore.data.ready' -At 70 -Source 'platform'))
        $c = New-MeasuredResult -ModuleId 'm-c' -Measurement @((Get-InstantMeasurement -Name 'restore.requested' -At 7 -Source 'platform'), (Get-InstantMeasurement -Name 'restore.data.ready' -At 40 -Source 'platform'))
        $texts = foreach ($order in @(@($a, $b, $c), @($a, $c, $b), @($b, $a, $c), @($b, $c, $a), @($c, $a, $b), @($c, $b, $a))) { ConvertTo-Json -InputObject (Invoke-Recovery -Result $order) -Depth 30 -Compress }
        @($texts | Select-Object -Unique).Count | Should -Be 1
        (Invoke-Recovery -Result @($a, $b, $c))['clocks']['rtoData']['valueSeconds'] | Should -Be 64
    }

    It 'reads the source of a measurement as given: the age is platform when its producer says platform, whatever it was built from' {
        $clock = (Invoke-Recovery -Result @((New-MeasuredResult -Measurement @((Get-DurationMeasurement -Name 'restore.recoverypoint.age' -Seconds 12.345 -Source 'platform')))))['clocks']['rpo']
        $clock['source'] | Should -BeExactly 'platform'
        $clock['valueSeconds'] | Should -Be 12.345
    }

    It 'ignores every name that is not one of the eight clocks, even with a value that would be refused for a clock' {
        $odd = @(
            (New-MeasuredMeasurement -Name 'restore.job.duration' -Value 'not a number' -Unit 'furlongs' -Source 'robot')
            (New-MeasuredMeasurement -Name 'Restore.Requested' -Value 'not an instant' -Unit 'utc')
            (New-MeasuredMeasurement -Name ('restore.requested' + [string][char]0x200B) -Value 'not an instant' -Unit 'utc')
            (New-MeasuredMeasurement -Name 'blueprint.rto' -Value 5)
        )
        $output = Invoke-Recovery -Result @((New-MeasuredResult -Measurement (@($odd) + @((Get-FixedMeasurement -Name 'restore.requested'), (Get-FixedMeasurement -Name 'restore.data.ready')))))
        $output['clocks']['rtoData']['valueSeconds'] | Should -Be 600
    }
}

Describe 'the verdicts of the table of the clock rules' {
    It 'says <Verdict> <Reason> for the scenario <Scenario> at <Value> seconds against a target of 1800 seconds' -ForEach $script:VerdictCase {
        $arguments = @{ Target = @(@{ workload = 'drill'; rto = '30m' }) }
        switch ($Scenario) {
            'exact-high' { $arguments['Result'] = @((New-MeasuredResult -Measurement @((Get-InstantMeasurement -Name 'restore.requested' -At 0), (Get-InstantMeasurement -Name 'restore.data.ready' -At $Value)))) }
            'exact-medium' { $arguments['Result'] = @((New-MeasuredResult -Measurement @((Get-InstantMeasurement -Name 'restore.requested' -At 0 -Source 'forge-timer'), (Get-InstantMeasurement -Name 'restore.data.ready' -At $Value -Source 'forge-timer')))) }
            'lower-bound-high' { $arguments['Result'] = @((New-MeasuredResult -Measurement @((Get-InstantMeasurement -Name 'restore.job.started' -At 0), (Get-InstantMeasurement -Name 'restore.job.completed' -At $Value)))) }
            'lower-bound-medium' { $arguments['Result'] = @((New-MeasuredResult -Measurement @((Get-InstantMeasurement -Name 'restore.job.started' -At 0 -Source 'forge-timer'), (Get-InstantMeasurement -Name 'restore.job.completed' -At $Value -Source 'forge-timer')))) }
            default { $arguments['Estimate'] = @(@{ clock = 'rtoData'; valueSeconds = $Value }) }
        }
        $row = (Get-Row -Output (Invoke-Recovery @arguments) -Workload 'drill' -Metric 'rto')[0]
        $row['verdict'] | Should -BeExactly $Verdict
        if ($Reason.Length -gt 0) { $row['reason'] | Should -BeExactly $Reason } else { $row.Contains('reason') | Should -BeFalse }
        $row['targetSeconds'] | Should -Be 1800
        $row['basis'] | Should -BeExactly 'rto-data'
    }

    It 'says unknown(not-measured) for an absent value, with the null value and the source, confidence and bound none, and never met' {
        $row = (Get-Row -Output (Invoke-Recovery -Target @(@{ workload = 'drill'; rto = '30m'; rpo = '1h' })) -Workload 'drill' -Metric 'rto')[0]
        $row['verdict'] | Should -BeExactly 'unknown'
        $row['reason'] | Should -BeExactly 'not-measured'
        $row.Contains('valueSeconds') | Should -BeTrue
        $row['valueSeconds'] | Should -BeNullOrEmpty
        $row['source'] | Should -BeExactly 'none'
        $row['confidence'] | Should -BeExactly 'none'
        $row['bound'] | Should -BeExactly 'none'
    }

    It 'says unknown(clock-order) for an inverted pair, and the reason of the clock is the reason of the row' {
        $measurements = @((Get-InstantMeasurement -Name 'restore.requested' -At 100), (Get-InstantMeasurement -Name 'app.ready' -At 40))
        $row = (Get-Row -Output (Invoke-Recovery -Result @((New-MeasuredResult -Measurement $measurements)) -Target @(@{ workload = 'drill'; rto = '30m' })) -Workload 'drill' -Metric 'rto')[0]
        $row['verdict'] | Should -BeExactly 'unknown'
        $row['reason'] | Should -BeExactly 'clock-order'
        $row['basis'] | Should -BeExactly 'rto-app'
    }

    It 'says missed for a measured value over the target even when an estimate is under it, and keeps the measured source' {
        $measurements = @((Get-InstantMeasurement -Name 'restore.requested' -At 0 -Source 'forge-timer'), (Get-InstantMeasurement -Name 'restore.data.ready' -At 2000 -Source 'forge-timer'))
        $row = (Get-Row -Output (Invoke-Recovery -Result @((New-MeasuredResult -Measurement $measurements)) -Target @(@{ workload = 'drill'; rto = '30m' }) -Estimate @(@{ clock = 'rtoData'; valueSeconds = 10 })) -Workload 'drill' -Metric 'rto')[0]
        $row['verdict'] | Should -BeExactly 'missed'
        $row['valueSeconds'] | Should -Be 2000
        $row['source'] | Should -BeExactly 'forge-timer'
    }
}

Describe 'the estimates' {
    It 'takes an estimate for a clock with no measurement: source estimate, confidence low, bound exact, no instants and no reason' {
        $output = Invoke-Recovery -Estimate @(@{ clock = 'rtoData'; valueSeconds = 11 }, @{ clock = 'rtoApp'; valueSeconds = 22 }, @{ clock = 'rpo'; valueSeconds = 33 })
        foreach ($pair in @(@('rtoData', 11), @('rtoApp', 22), @('rpo', 33))) {
            $clock = $output['clocks'][$pair[0]]
            $clock['valueSeconds'] | Should -Be $pair[1]
            $clock['source'] | Should -BeExactly 'estimate'
            $clock['confidence'] | Should -BeExactly 'low'
            $clock['bound'] | Should -BeExactly 'exact'
            $clock.Contains('reason') | Should -BeFalse
            $clock.Contains('startedAt') | Should -BeFalse
        }
        $output['t0'] | Should -BeNullOrEmpty
    }

    It 'invents nothing without estimates: no value, and no clock or row carries the source estimate' {
        $output = Invoke-Recovery -Result @((New-MeasuredResult -Measurement @((Get-FixedMeasurement -Name 'restore.requested')))) -Target @(@{ workload = 'drill'; rto = '1h'; rpo = '1h' })
        (ConvertTo-Json -InputObject $output -Depth 30 -Compress) | Should -Not -Match '"estimate"'
    }

    It 'ignores an estimate for a clock that has any measurement, an inverted pair included' {
        $measured = Invoke-Recovery -Result @((New-MeasuredResult -Measurement @((Get-FixedMeasurement -Name 'restore.requested'), (Get-FixedMeasurement -Name 'restore.data.ready')))) -Estimate @(@{ clock = 'rtoData'; valueSeconds = 5 })
        $measured['clocks']['rtoData']['valueSeconds'] | Should -Be 600
        $inverted = Invoke-Recovery -Result @((New-MeasuredResult -Measurement @((Get-InstantMeasurement -Name 'restore.requested' -At 100), (Get-InstantMeasurement -Name 'restore.data.ready' -At 40)))) -Estimate @(@{ clock = 'rtoData'; valueSeconds = 5 })
        $inverted['clocks']['rtoData']['valueSeconds'] | Should -BeNullOrEmpty
        $inverted['clocks']['rtoData']['reason'] | Should -BeExactly 'clock-order'
        $age = Invoke-Recovery -Result @((New-MeasuredResult -Measurement @((Get-DurationMeasurement -Name 'restore.recoverypoint.age' -Seconds -3)))) -Estimate @(@{ clock = 'rpo'; valueSeconds = 5 })
        $age['clocks']['rpo']['reason'] | Should -BeExactly 'clock-order'
    }

    It 'still takes an estimate when the clock has only a start, which is not a measurement' {
        $output = Invoke-Recovery -Result @((New-MeasuredResult -Measurement @((Get-FixedMeasurement -Name 'restore.requested')))) -Estimate @(@{ clock = 'rtoData'; valueSeconds = 5 }, @{ clock = 'rtoApp'; valueSeconds = 6 }, @{ clock = 'rpo'; valueSeconds = 7 })
        $output['clocks']['rtoData']['source'] | Should -BeExactly 'estimate'
        $output['clocks']['rtoApp']['valueSeconds'] | Should -Be 6
        $output['clocks']['rpo']['valueSeconds'] | Should -Be 7
    }

    It 'takes the row of the workload before the drill-level row, and the drill-level row for a workload with no row of its own' {
        $estimates = @(@{ clock = 'rpo'; valueSeconds = 100 }, @{ clock = 'rpo'; valueSeconds = 200; workload = 'web' }, @{ clock = 'rpo'; valueSeconds = 300; workload = 'db' })
        $targets = @(@{ workload = 'web'; rpo = '1h' }, @{ workload = 'api'; rpo = '1h' }, @{ workload = 'drill'; rpo = '1h' })
        $output = Invoke-Recovery -Target $targets -Estimate $estimates
        (Get-Row -Output $output -Workload 'web' -Metric 'rpo')[0]['valueSeconds'] | Should -Be 200
        (Get-Row -Output $output -Workload 'api' -Metric 'rpo')[0]['valueSeconds'] | Should -Be 100
        (Get-Row -Output $output -Workload 'drill' -Metric 'rpo')[0]['valueSeconds'] | Should -Be 100
        $output['clocks']['rpo']['valueSeconds'] | Should -Be 100
    }

    It 'compares a metric with an estimate only when neither RTO clock has a measured value, RTO-app first and then RTO-data' {
        $target = @(@{ workload = 'drill'; rto = '1h' })
        $both = Invoke-Recovery -Target $target -Estimate @(@{ clock = 'rtoApp'; valueSeconds = 100 }, @{ clock = 'rtoData'; valueSeconds = 200 })
        $row = (Get-Row -Output $both -Workload 'drill' -Metric 'rto')[0]
        $row['basis'] | Should -BeExactly 'rto-app'
        $row['valueSeconds'] | Should -Be 100
        $dataOnly = Invoke-Recovery -Target $target -Estimate @(@{ clock = 'rtoData'; valueSeconds = 200 })
        $row = (Get-Row -Output $dataOnly -Workload 'drill' -Metric 'rto')[0]
        $row['basis'] | Should -BeExactly 'rto-data'
        $row['valueSeconds'] | Should -Be 200
        $measuredData = Invoke-Recovery -Target $target -Estimate @(@{ clock = 'rtoApp'; valueSeconds = 100 }) -Result @((New-MeasuredResult -Measurement @((Get-FixedMeasurement -Name 'restore.requested'), (Get-FixedMeasurement -Name 'restore.data.ready'))))
        $row = (Get-Row -Output $measuredData -Workload 'drill' -Metric 'rto')[0]
        $row['basis'] | Should -BeExactly 'rto-data'
        $row['valueSeconds'] | Should -Be 600
        $row['source'] | Should -BeExactly 'platform'
        $row['verdict'] | Should -BeExactly 'met'
    }

    It 'compares RTO-app when it is measured, and RTO-data only when RTO-app has no value' {
        $target = @(@{ workload = 'drill'; rto = '1h' })
        $result = @((New-MeasuredResult -Measurement @((Get-FixedMeasurement -Name 'restore.requested'), (Get-FixedMeasurement -Name 'restore.data.ready'), (Get-FixedMeasurement -Name 'app.ready'))))
        $row = (Get-Row -Output (Invoke-Recovery -Target $target -Result $result) -Workload 'drill' -Metric 'rto')[0]
        $row['basis'] | Should -BeExactly 'rto-app'
        $row['valueSeconds'] | Should -Be 1200
    }

    It 'uses rto-app as the basis, with the reason of that clock, when neither RTO clock has a value' {
        $row = (Get-Row -Output (Invoke-Recovery -Target @(@{ workload = 'drill'; rto = '1h' })) -Workload 'drill' -Metric 'rto')[0]
        $row['basis'] | Should -BeExactly 'rto-app'
        $row['reason'] | Should -BeExactly 'not-measured'
    }

    It 'keeps an estimate of zero seconds as a value and not as an absent one' {
        $output = Invoke-Recovery -Target @(@{ workload = 'drill'; rpo = '1h' }) -Estimate @(@{ clock = 'rpo'; valueSeconds = 0 })
        $output['clocks']['rpo']['valueSeconds'] | Should -Be 0
        $output['clocks']['rpo']['source'] | Should -BeExactly 'estimate'
    }
}
