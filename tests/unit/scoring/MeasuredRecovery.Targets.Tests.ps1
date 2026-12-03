#Requires -Version 7.4

# Get-MeasuredRecovery, the targets and the workloads: which rows exist, the strictest target per metric,
# the worst case per metric, the results that a workload reads, the shape of the whole object and the properties that must hold for any input (seed 20261020).

BeforeAll {
    . (Join-Path $PSScriptRoot 'MeasuredRecoveryTestSupport.ps1')
    $script:Import = Import-MeasuredModule
    $script:SchemaText = Get-MeasuredSchemaText

    # A result whose RTO-data (start at 0) is the given number of seconds, exact and high: the value of a workload.
    function Get-DataResult {
        param([double]$Seconds, [string]$ModuleId = 'restore-provider')
        New-MeasuredResult -ModuleId $ModuleId -Measurement @((Get-InstantMeasurement -Name 'restore.requested' -At 0), (Get-InstantMeasurement -Name 'restore.data.ready' -At $Seconds))
    }
}

AfterAll {
    Remove-MeasuredModule -State $script:Import
}

Describe 'the targets' {
    It 'keeps the strictest target per metric when a workload appears in several rows' {
        $targets = @(@{ workload = 'web'; rto = '1h'; rpo = '4h' }, @{ workload = 'web'; rto = '30m'; rpo = 'PT2H' }, @{ workload = 'web'; rto = '2h'; rpo = '3h' })
        $output = Invoke-Recovery -Target $targets
        (Get-Row -Output $output -Workload 'web' -Metric 'rto')[0]['targetSeconds'] | Should -Be 1800
        (Get-Row -Output $output -Workload 'web' -Metric 'rpo')[0]['targetSeconds'] | Should -Be 7200
        @($output['comparison']).Count | Should -Be 2
    }

    It 'lets a null in one row leave the target of another row alone, for each metric' {
        $output = Invoke-Recovery -Target @(@{ workload = 'web'; rto = $null; rpo = '1h' }, @{ workload = 'web'; rto = '30m'; rpo = $null })
        (Get-Row -Output $output -Workload 'web' -Metric 'rto')[0]['targetSeconds'] | Should -Be 1800
        (Get-Row -Output $output -Workload 'web' -Metric 'rpo')[0]['targetSeconds'] | Should -Be 3600
    }

    It 'reads an absent workload, an empty one and the word drill as one workload, the drill as a whole' {
        $output = Invoke-Recovery -Target @(@{ rto = '2h' }, @{ workload = ''; rto = '1h' }, @{ workload = 'drill'; rto = '90m'; rpo = '1h' })
        @($output['comparison']).Count | Should -Be 2
        (Get-Row -Output $output -Workload 'drill' -Metric 'rto')[0]['targetSeconds'] | Should -Be 3600
        (Get-Row -Output $output -Workload 'drill' -Metric 'rpo')[0]['targetSeconds'] | Should -Be 3600
    }

    It 'makes no row for a metric whose target is null or absent, and none at all for a row with no target' {
        $output = Invoke-Recovery -Target @(@{ workload = 'a-none' }, @{ workload = 'b-nulls'; rto = $null; rpo = $null }, @{ workload = 'c-rto'; rto = '1h' }, @{ workload = 'd-rpo'; rpo = '1h' })
        (@($output['comparison'] | ForEach-Object { $_['workload'] + '/' + $_['metric'] }) -join ',') | Should -BeExactly 'c-rto/rto,d-rpo/rpo'
    }

    It 'reads both forms of a target, and dictionaries and objects alike' {
        $objects = @([pscustomobject]@{ workload = 'web'; rto = 'PT15M'; rpo = '15m' }, [pscustomobject]@{ workload = 'db'; rto = '1d'; rpo = 'P1D' })
        $output = Invoke-Recovery -Target $objects
        (Get-Row -Output $output -Workload 'web' -Metric 'rto')[0]['targetSeconds'] | Should -Be 900
        (Get-Row -Output $output -Workload 'web' -Metric 'rpo')[0]['targetSeconds'] | Should -Be 900
        (Get-Row -Output $output -Workload 'db' -Metric 'rto')[0]['targetSeconds'] | Should -Be 86400
        (Get-Row -Output $output -Workload 'db' -Metric 'rpo')[0]['targetSeconds'] | Should -Be 86400
    }

    It 'sorts the rows by workload and then by metric in the ordinal order: a capital sorts before a small letter' {
        $targets = @('web', 'db', 'drill', 'Z-app', 'a-first', 'Db') | ForEach-Object { @{ workload = $_; rto = '1h'; rpo = '1h' } }
        $rows = @((Invoke-Recovery -Target $targets)['comparison'] | ForEach-Object { $_['workload'] + '/' + $_['metric'] })
        ($rows -join ',') | Should -BeExactly 'Db/rpo,Db/rto,Z-app/rpo,Z-app/rto,a-first/rpo,a-first/rto,db/rpo,db/rto,drill/rpo,drill/rto,web/rpo,web/rto'
    }

    It 'treats two labels that differ only in letter case as two workloads' {
        $output = Invoke-Recovery -Target @(@{ workload = 'web'; rto = '1h' }, @{ workload = 'Web'; rto = '30m' })
        (Get-Row -Output $output -Workload 'web' -Metric 'rto')[0]['targetSeconds'] | Should -Be 3600
        (Get-Row -Output $output -Workload 'Web' -Metric 'rto')[0]['targetSeconds'] | Should -Be 1800
    }

    It 'accepts a label of 128 characters, spaces, capitals and a non-ASCII letter' {
        $labels = @(('w' * 128), 'Web Tier 1', 'Caf' + [string][char]0x00E9)
        foreach ($label in $labels) {
            $output = Invoke-Recovery -Target @(@{ workload = $label; rto = '1h' })
            (Get-Row -Output $output -Workload $label -Metric 'rto')[0]['targetSeconds'] | Should -Be 3600
        }
    }
}

Describe 'the worst case per metric across the rows' {
    It 'takes the missed row with the largest overrun in seconds, not in percent' {
        $workloads = @(@{ workload = 'a-small'; results = @((Get-DataResult -Seconds 200)) }, @{ workload = 'b-large'; results = @((Get-DataResult -Seconds 4000)) })
        $targets = @(@{ workload = 'a-small'; rto = '100s' }, @{ workload = 'b-large'; rto = '3000s' })
        $output = Invoke-Recovery -Target $targets -Workload $workloads
        $output['drill']['rto']['workload'] | Should -BeExactly 'b-large'
        $output['drill']['rto']['verdict'] | Should -BeExactly 'missed'
    }

    It 'breaks a tie of the overrun on the workload order' {
        $workloads = @(@{ workload = 'web'; results = @((Get-DataResult -Seconds 700)) }, @{ workload = 'api'; results = @((Get-DataResult -Seconds 700)) })
        $output = Invoke-Recovery -Target @(@{ workload = 'web'; rto = '600s' }, @{ workload = 'api'; rto = '600s' }) -Workload $workloads
        $output['drill']['rto']['workload'] | Should -BeExactly 'api'
    }

    It 'prefers a missed row to an unknown row and an unknown row to a met row' {
        $workloads = @(@{ workload = 'a-met'; results = @((Get-DataResult -Seconds 10)) }, @{ workload = 'c-missed'; results = @((Get-DataResult -Seconds 5000)) })
        $targets = @(@{ workload = 'a-met'; rto = '1h' }, @{ workload = 'b-unknown'; rto = '1h' }, @{ workload = 'c-missed'; rto = '1h' })
        (Invoke-Recovery -Target $targets -Workload $workloads)['drill']['rto']['workload'] | Should -BeExactly 'c-missed'
        (Invoke-Recovery -Target $targets[0..1] -Workload $workloads)['drill']['rto']['workload'] | Should -BeExactly 'b-unknown'
        (Invoke-Recovery -Target $targets[0..0] -Workload $workloads)['drill']['rto']['workload'] | Should -BeExactly 'a-met'
    }

    It 'takes the first unknown row in the workload order' {
        $output = Invoke-Recovery -Target @(@{ workload = 'z-last'; rto = '1h' }, @{ workload = 'm-middle'; rto = '1h' }, @{ workload = 'a-first'; rto = '1h' })
        $output['drill']['rto']['workload'] | Should -BeExactly 'a-first'
        $output['drill']['rto']['verdict'] | Should -BeExactly 'unknown'
    }

    It 'takes the met row with the least margin in seconds, not in percent, and breaks a tie on the workload order' {
        $workloads = @(@{ workload = 'a-narrow'; results = @((Get-DataResult -Seconds 50)) }, @{ workload = 'b-wide'; results = @((Get-DataResult -Seconds 3000)) }, @{ workload = 'c-wide'; results = @((Get-DataResult -Seconds 3000)) })
        $targets = @(@{ workload = 'a-narrow'; rto = '100s' }, @{ workload = 'b-wide'; rto = '3100s' }, @{ workload = 'c-wide'; rto = '3100s' })
        (Invoke-Recovery -Target $targets -Workload $workloads)['drill']['rto']['workload'] | Should -BeExactly 'a-narrow'
        (Invoke-Recovery -Target $targets[1..2] -Workload $workloads)['drill']['rto']['workload'] | Should -BeExactly 'b-wide'
    }

    It 'chooses each metric on its own rows' {
        $workloads = @(@{ workload = 'web'; results = @((Get-DataResult -Seconds 5000)) })
        $targets = @(@{ workload = 'web'; rto = '1h' }, @{ workload = 'db'; rpo = '1h' })
        $output = Invoke-Recovery -Target $targets -Workload $workloads
        $output['drill']['rto']['workload'] | Should -BeExactly 'web'
        $output['drill']['rto']['verdict'] | Should -BeExactly 'missed'
        $output['drill']['rpo']['workload'] | Should -BeExactly 'db'
        $output['drill']['rpo']['verdict'] | Should -BeExactly 'unknown'
    }

    It 'says unknown(no-target) for the drill, with a null target and the clock as it is, when the metric has no row and the clock has a value' {
        $output = Invoke-Recovery -Result @((Get-DataResult -Seconds 600)) -Target @(@{ workload = 'web'; rpo = '1h' })
        $row = $output['drill']['rto']
        $row['workload'] | Should -BeExactly 'drill'
        $row['metric'] | Should -BeExactly 'rto'
        $row['basis'] | Should -BeExactly 'rto-data'
        $row['targetSeconds'] | Should -BeNullOrEmpty
        $row.Contains('targetSeconds') | Should -BeTrue
        $row['valueSeconds'] | Should -Be 600
        $row['verdict'] | Should -BeExactly 'unknown'
        $row['reason'] | Should -BeExactly 'no-target'
        $row['source'] | Should -BeExactly 'platform'
        $row['confidence'] | Should -BeExactly 'high'
        $row['bound'] | Should -BeExactly 'exact'
    }

    It 'prefers RTO-app to RTO-data in the no-target row, and takes the estimate when that is all the drill has' {
        $both = New-MeasuredResult -Measurement @((Get-FixedMeasurement -Name 'restore.requested'), (Get-FixedMeasurement -Name 'restore.data.ready'), (Get-FixedMeasurement -Name 'app.ready'))
        (Invoke-Recovery -Result @($both))['drill']['rto']['basis'] | Should -BeExactly 'rto-app'
        $estimated = Invoke-Recovery -Estimate @(@{ clock = 'rtoData'; valueSeconds = 5 }, @{ clock = 'rpo'; valueSeconds = 6 })
        $estimated['drill']['rto']['basis'] | Should -BeExactly 'rto-data'
        $estimated['drill']['rto']['source'] | Should -BeExactly 'estimate'
        $estimated['drill']['rpo']['basis'] | Should -BeExactly 'rpo'
        $estimated['drill']['rpo']['valueSeconds'] | Should -Be 6
    }

    It 'is null when the metric has neither a row nor a value' {
        $output = Invoke-Recovery
        $output.Contains('drill') | Should -BeTrue
        $output['drill'].Contains('rto') | Should -BeTrue
        $output['drill']['rto'] | Should -BeNullOrEmpty
        $output['drill']['rpo'] | Should -BeNullOrEmpty
    }
}

Describe 'the workloads' {
    It 'reads a workload with results from those results alone, and a workload without from the drill-level results' {
        $drill = Get-DataResult -Seconds 300
        $workloads = @(@{ workload = 'listed'; results = @((Get-DataResult -Seconds 900)) }, @{ workload = 'empty'; results = @() })
        $targets = @('listed', 'empty', 'unlisted') | ForEach-Object { @{ workload = $_; rto = '1h' } }
        $output = Invoke-Recovery -Result @($drill) -Target $targets -Workload $workloads
        (Get-Row -Output $output -Workload 'listed' -Metric 'rto')[0]['valueSeconds'] | Should -Be 900
        (Get-Row -Output $output -Workload 'empty' -Metric 'rto')[0]['valueSeconds'] | Should -Be 300
        (Get-Row -Output $output -Workload 'unlisted' -Metric 'rto')[0]['valueSeconds'] | Should -Be 300
    }

    It 'does not mix the drill-level results into a workload that has results of its own' {
        $workload = @(@{ workload = 'web'; results = @((New-MeasuredResult -Measurement @((Get-FixedMeasurement -Name 'restore.requested')))) })
        $drill = New-MeasuredResult -Measurement @((Get-FixedMeasurement -Name 'restore.data.ready'))
        $output = Invoke-Recovery -Result @($drill) -Target @(@{ workload = 'web'; rto = '1h' }) -Workload $workload
        (Get-Row -Output $output -Workload 'web' -Metric 'rto')[0]['verdict'] | Should -BeExactly 'unknown'
        (Get-Row -Output $output -Workload 'web' -Metric 'rto')[0]['reason'] | Should -BeExactly 'not-measured'
    }

    It 'takes the top-level clocks and T0 from the drill-level results alone' {
        $output = Invoke-Recovery -Result @((Get-DataResult -Seconds 300)) -Workload @(@{ workload = 'web'; results = @((Get-DataResult -Seconds 900)) })
        $output['clocks']['rtoData']['valueSeconds'] | Should -Be 300
        $output = Invoke-Recovery -Workload @(@{ workload = 'web'; results = @((Get-DataResult -Seconds 900)) })
        $output['clocks']['rtoData']['valueSeconds'] | Should -BeNullOrEmpty
        $output['t0'] | Should -BeNullOrEmpty
    }

    It 'lets a workload named drill, or with no name, take its own results for the rows of the drill' {
        $drill = Get-DataResult -Seconds 300
        foreach ($name in @('drill', '')) {
            $output = Invoke-Recovery -Result @($drill) -Target @(@{ workload = 'drill'; rto = '1h' }) -Workload @(@{ workload = $name; results = @((Get-DataResult -Seconds 900)) })
            (Get-Row -Output $output -Workload 'drill' -Metric 'rto')[0]['valueSeconds'] | Should -Be 900
            $output['clocks']['rtoData']['valueSeconds'] | Should -Be 300
        }
    }

    It 'gives the same rows in any order of the workloads and of the targets' {
        $workloads = @(@{ workload = 'a'; results = @((Get-DataResult -Seconds 100)) }, @{ workload = 'b'; results = @((Get-DataResult -Seconds 200)) })
        $targets = @(@{ workload = 'a'; rto = '1h' }, @{ workload = 'b'; rto = '1m' }, @{ workload = 'a'; rto = '10m' })
        $first = ConvertTo-Json -InputObject (Invoke-Recovery -Target $targets -Workload $workloads) -Depth 30 -Compress
        $second = ConvertTo-Json -InputObject (Invoke-Recovery -Target @($targets[2], $targets[1], $targets[0]) -Workload @($workloads[1], $workloads[0])) -Depth 30 -Compress
        $second | Should -BeExactly $first
    }

    It 'uses the estimate of the workload and the results of the workload together' {
        $workloads = @(@{ workload = 'web'; results = @((New-MeasuredResult -Measurement @((Get-FixedMeasurement -Name 'restore.requested')))) })
        $estimates = @(@{ clock = 'rtoData'; valueSeconds = 77; workload = 'web' })
        $output = Invoke-Recovery -Target @(@{ workload = 'web'; rto = '1h' }) -Workload $workloads -Estimate $estimates
        $row = (Get-Row -Output $output -Workload 'web' -Metric 'rto')[0]
        $row['valueSeconds'] | Should -Be 77
        $row['source'] | Should -BeExactly 'estimate'
    }
}

Describe 'the shape of the object' {
    It 'has exactly the members of the measured-recovery contract in the order of the schema, no run id and a null for what is not known' {
        $output = Invoke-Recovery
        (@($output.Keys) -join ',') | Should -BeExactly 'schemaVersion,t0,clocks,comparison,drill'
        $output['schemaVersion'] | Should -BeExactly '1.0'
        (@($output['clocks'].Keys) -join ',') | Should -BeExactly 'rtoData,rtoApp,rpo'
        (@($output['clocks']['rtoData'].Keys) -join ',') | Should -BeExactly 'valueSeconds,source,confidence,bound,reason'
        ($output['comparison'] -is [System.Array]) | Should -BeTrue
        @($output['comparison']).Count | Should -Be 0
    }

    It 'writes the members of a row in the order of the schema, with the reason only on an unknown row' {
        $targets = @(@{ workload = 'a-met'; rto = '1h' }, @{ workload = 'b-unknown'; rto = '1h' }, @{ workload = 'c-missed'; rto = '1h' })
        $workloads = @(@{ workload = 'a-met'; results = @((Get-DataResult -Seconds 10)) }, @{ workload = 'c-missed'; results = @((Get-DataResult -Seconds 5000)) })
        $output = Invoke-Recovery -Target $targets -Workload $workloads
        (@((Get-Row -Output $output -Workload 'a-met' -Metric 'rto')[0].Keys) -join ',') | Should -BeExactly 'workload,metric,basis,targetSeconds,valueSeconds,verdict,source,confidence,bound'
        (@((Get-Row -Output $output -Workload 'b-unknown' -Metric 'rto')[0].Keys) -join ',') | Should -BeExactly 'workload,metric,basis,targetSeconds,valueSeconds,verdict,reason,source,confidence,bound'
        (@((Get-Row -Output $output -Workload 'c-missed' -Metric 'rto')[0].Keys) -join ',') | Should -BeExactly 'workload,metric,basis,targetSeconds,valueSeconds,verdict,source,confidence,bound'
    }

    It 'validates against the schema in every scenario of this file and carries a reason exactly on an unknown row' {
        $scenarios = @(
            (Invoke-Recovery)
            (Invoke-Recovery -Result @((Get-DataResult -Seconds 600)) -Target @(@{ workload = 'web'; rto = '1h'; rpo = '1h' }))
            (Invoke-Recovery -Target @(@{ workload = 'web'; rto = '1h'; rpo = '1h' }) -Estimate @(@{ clock = 'rtoApp'; valueSeconds = 1 }, @{ clock = 'rpo'; valueSeconds = 99999 }))
            (Invoke-Recovery -Result @((New-MeasuredResult -Measurement @((Get-InstantMeasurement -Name 'restore.requested' -At 100), (Get-InstantMeasurement -Name 'app.ready' -At 5)))) -Target @(@{ workload = 'web'; rto = '1h' }))
            (Invoke-Recovery -Result @((New-MeasuredResult -Measurement @((Get-FixedMeasurement -Name 'restore.job.started'), (Get-FixedMeasurement -Name 'restore.job.completed')))) -Target @(@{ workload = 'web'; rto = '1h' }))
            (Invoke-Recovery -Result @((Get-DataResult -Seconds 600)))
        )
        foreach ($scenario in $scenarios) {
            Test-MeasuredDocument -Json (ConvertTo-Json -InputObject $scenario -Depth 30 -Compress) -SchemaText $script:SchemaText | Should -BeTrue
            $rows = @($scenario['comparison']) + @($scenario['drill']['rto'], $scenario['drill']['rpo'] | Where-Object { $null -ne $_ })
            foreach ($row in $rows) {
                ($row['verdict'] -ceq 'unknown') | Should -Be ($row.Contains('reason'))
            }
        }
    }

    It 'holds no module id, no job name and no other text of the input: only numbers, enum words, instants and the labels of the targets' {
        $result = New-MeasuredResult -ModuleId 'CANARY-MODULE-ID' -Measurement @((Get-FixedMeasurement -Name 'restore.requested'), (Get-FixedMeasurement -Name 'restore.data.ready'), (New-MeasuredMeasurement -Name 'restore.job.duration' -Value 5 -Unit 's'))
        $result['module']['version'] = 'CANARY-VERSION'
        $result['extra'] = 'CANARY-EXTRA'
        $json = ConvertTo-Json -InputObject (Get-MeasuredRecovery -Results @($result) -Targets @(@{ workload = 'web'; rto = '1h' })) -Depth 30 -Compress
        $json | Should -Not -Match 'CANARY'
    }
}

Describe 'the properties that hold for every input (seed 20261020)' {
    It 'never turns a missed verdict into met when the value grows, for each bound and confidence' {
        $random = [System.Random]::new(20261020)
        for ($round = 0; $round -lt 60; $round++) {
            $target = $random.Next(60, 7200)
            $low = $random.Next(0, 9000)
            $high = $low + $random.Next(0, 5000)
            foreach ($scenario in @('exact-high', 'exact-medium', 'lower-bound-high', 'estimate')) {
                $verdict = foreach ($value in @($low, $high)) {
                    switch ($scenario) {
                        'exact-high' { $arguments = @{ Result = @((Get-DataResult -Seconds $value)) } }
                        'exact-medium' { $arguments = @{ Result = @((New-MeasuredResult -Measurement @((Get-InstantMeasurement -Name 'restore.requested' -At 0 -Source 'forge-timer'), (Get-InstantMeasurement -Name 'restore.data.ready' -At $value -Source 'forge-timer')))) } }
                        'lower-bound-high' { $arguments = @{ Result = @((New-MeasuredResult -Measurement @((Get-InstantMeasurement -Name 'restore.job.started' -At 0), (Get-InstantMeasurement -Name 'restore.job.completed' -At $value)))) } }
                        default { $arguments = @{ Estimate = @(@{ clock = 'rtoData'; valueSeconds = $value }) } }
                    }
                    (Get-Row -Output (Invoke-Recovery @arguments -Target @(@{ workload = 'drill'; rto = "${target}s" })) -Workload 'drill' -Metric 'rto')[0]['verdict']
                }
                if ($verdict[1] -ceq 'met') { $verdict[0] | Should -BeExactly 'met' -Because "scenario $scenario target $target low $low high $high" }
                if ($verdict[0] -ceq 'missed') { $verdict[1] | Should -BeExactly 'missed' -Because "scenario $scenario target $target low $low high $high" }
                if ($scenario -ceq 'estimate' -or $scenario -ceq 'lower-bound-high') { $verdict | Should -Not -Contain 'met' }
            }
        }
    }

    It 'gives unknown(not-measured), never met and never 0, when every measurement of a clock is removed' {
        $random = [System.Random]::new(20261020)
        $names = @{
            rtoData = @('restore.data.ready', 'restore.job.completed')
            rtoApp  = @('app.ready')
            rpo     = @('restore.recoverypoint.age', 'replication.rpo', 'restore.recoverypoint.created')
        }
        $all = @('restore.requested', 'restore.job.started', 'restore.job.completed', 'restore.data.ready', 'app.ready', 'restore.recoverypoint.created', 'restore.recoverypoint.age', 'replication.rpo')
        for ($round = 0; $round -lt 40; $round++) {
            $clock = @('rtoData', 'rtoApp', 'rpo')[$random.Next(0, 3)]
            $kept = @($all | Where-Object { $random.Next(0, 2) -eq 1 -and $_ -cnotin $names[$clock] })
            $measurements = @($kept | ForEach-Object { Get-FixedMeasurement -Name $_ })
            $output = Invoke-Recovery -Result @((New-MeasuredResult -Measurement $measurements)) -Target @(@{ workload = 'drill'; rto = '1h'; rpo = '1h' })
            $output['clocks'][$clock]['valueSeconds'] | Should -BeNullOrEmpty -Because "kept: $($kept -join ',')"
            $output['clocks'][$clock]['reason'] | Should -BeExactly 'not-measured'
            if ($clock -ceq 'rpo') {
                $row = (Get-Row -Output $output -Workload 'drill' -Metric 'rpo')[0]
                $row['verdict'] | Should -BeExactly 'unknown'
                $row['reason'] | Should -BeExactly 'not-measured'
                $row['valueSeconds'] | Should -BeNullOrEmpty
            }
        }
    }

    It 'gives the same output for every order of the results and of the measurements' {
        $random = [System.Random]::new(20261020)
        $sources = @('platform', 'forge-timer', 'in-guest')
        $names = @('restore.requested', 'restore.job.started', 'restore.job.completed', 'restore.data.ready', 'app.ready', 'restore.recoverypoint.created')
        for ($round = 0; $round -lt 30; $round++) {
            $results = foreach ($index in 0..2) {
                $measurements = @(foreach ($name in $names) {
                        if ($random.Next(0, 3) -ne 0) { Get-InstantMeasurement -Name $name -At $random.Next(-400, 1500) -Source $sources[$random.Next(0, 3)] }
                    })
                if ($random.Next(0, 2) -eq 1) { $measurements += Get-DurationMeasurement -Name 'restore.recoverypoint.age' -Seconds $random.Next(0, 4000) -Source $sources[$random.Next(0, 3)] }
                New-MeasuredResult -ModuleId ('mod-' + $random.Next(0, 3)) -Measurement @($measurements)
            }
            $targets = @(@{ workload = 'drill'; rto = '1h'; rpo = '2h' }, @{ workload = 'web'; rto = '20m' })
            $estimates = @(@{ clock = 'rtoApp'; valueSeconds = 500 }, @{ clock = 'rpo'; valueSeconds = 9000 })
            $expected = ConvertTo-Json -InputObject (Invoke-Recovery -Result @($results) -Target $targets -Estimate $estimates) -Depth 30 -Compress
            $shuffled = @($results | Sort-Object { $random.Next() })
            $shuffled = @($shuffled | ForEach-Object { $copy = [ordered]@{ stage = $_['stage']; module = $_['module']; measurements = [object[]]@($_['measurements'] | Sort-Object { $random.Next() }) }; $copy })
            $actual = ConvertTo-Json -InputObject (Invoke-Recovery -Result $shuffled -Target @($targets[1], $targets[0]) -Estimate @($estimates[1], $estimates[0])) -Depth 30 -Compress
            $actual | Should -BeExactly $expected
        }
    }
}
