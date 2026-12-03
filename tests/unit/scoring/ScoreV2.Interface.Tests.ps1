#Requires -Version 7.4

# ScoreV2: what the engine shares with the other libraries: the measured-recovery objects, the scan-only equivalence with Get-CoverageAwareSecurityHealth on the scan foundation scoring
# fixture, and a property over generated scan-only inputs. Every input is a fixture of the measured-recovery tests, a fixture of the scan foundation or made up.

BeforeDiscovery {
    $script:MeasuredRow = @('all-measured', 'estimates', 'lower-bound-missed', 'negative-span', 'no-results', 'no-targets', 'platform-fallbacks', 'precedence', 'rpo-sources', 'workloads') | ForEach-Object { @{ Name = $_ } }
    # The two cases of the scan foundation fixture that the equivalence leaves out, by name: each has a contributing row whose Score (0.5 and 0.8) is no value of the severity table, so no finding
    # gives it. The other 23 are the rows of the test.
    $script:ExcludedName = @('enabled-but-not-recommended-module-counts', 'partial-fraction-times-score')
    $scoring = Get-Content -LiteralPath (Join-Path $PSScriptRoot '..' '..' 'scan' 'fixtures' 'scoring' 'scoring-cases.json') -Raw | ConvertFrom-Json
    $script:ScoringRow = @($scoring.cases | ForEach-Object { $_.name } | Where-Object { $_ -cnotin $script:ExcludedName } | ForEach-Object { @{ Name = $_ } })
    $script:ExcludedRow = @($script:ExcludedName | ForEach-Object { @{ Name = $_ } })
}

BeforeAll {
    . (Join-Path $PSScriptRoot 'ScoreV2TestSupport.ps1')
    $script:Import = Import-ScoreV2Module
    $script:MeasuredFolder = Join-Path (Get-ScoreRepoRoot) 'tests' 'scoring' 'fixtures' 'measured'
    $script:ScoringPath = Join-Path (Get-ScoreRepoRoot) 'tests' 'scan' 'fixtures' 'scoring' 'scoring-cases.json'
    $script:SeverityTable = (Read-ScoreDefinition)['severityScore']
    $script:ExcludedName = @('enabled-but-not-recommended-module-counts', 'partial-fraction-times-score')

    function Merge-MeasuredTarget {
        # The target rows of a measured-recovery input as one row for each workload: a metric is the first value that a row gives, an absent or empty workload is drill. Get-MeasuredRecovery merges the policies of
        # a workload (the strictest target wins); the engine reads only whether a metric has a value, and refuses a workload and metric that two rows name.
        param([Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Row)
        $byWorkload = [ordered]@{}
        foreach ($item in $Row) {
            $label = 'drill'
            if ($item.Contains('workload') -and $null -ne $item['workload'] -and $item['workload'].Length -gt 0) { $label = $item['workload'] }
            if (-not $byWorkload.Contains($label)) { $byWorkload[$label] = @{ workload = $label; rto = $null; rpo = $null } }
            foreach ($metric in @('rto', 'rpo')) {
                if ($item.Contains($metric) -and $null -ne $item[$metric] -and $null -eq $byWorkload[$label][$metric]) { $byWorkload[$label][$metric] = $item[$metric] }
            }
        }
        , @($byWorkload.Values)
    }

    function Get-ScanOnlySeverity {
        # The severity word whose value in the severity table is the Score of a row, or $null when no word has it.
        param([Parameter(Mandatory)][double]$Score)
        foreach ($word in $script:SeverityTable.Keys) { if ([double]$script:SeverityTable[$word] -eq $Score) { return $word } }
        $null
    }

    function ConvertTo-ScanOnlyArgument {
        # The rows of a scoring case as the arguments of Get-ScoreV2: an enabled row is a scan module with the finding whose severity gives the Score (no finding for 1), the coverage of its
        # State and Fraction and its Mode and Required, a blocking finding adds a high finding; a row that is recommended and not enabled is a recommended module that did not run; a row that
        # is neither is left out; the weights go to -Weights.
        param([Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Module)
        $result = [System.Collections.Generic.List[object]]::new()
        $recommended = [System.Collections.Generic.List[object]]::new()
        $weight = [ordered]@{}
        $number = 0
        foreach ($row in $Module) {
            $number++
            $id = "row-$number"
            if ($row.Contains('Id')) { $id = $row['Id'] }
            if (-not $row['Enabled']) {
                if ($row['Recommended']) { $recommended.Add(@{ stage = 'scan'; module = $id }); $weight[$id] = [double]$row['Weight'] }
                continue
            }
            $weight[$id] = [double]$row['Weight']
            $finding = [System.Collections.Generic.List[object]]::new()
            $word = Get-ScanOnlySeverity -Score ([double]$row['Score'])
            if ($null -ne $word -and $word -cne 'info') { $finding.Add(@{ id = 'f-score'; severity = $word }) }
            if ($row['BlockingFinding']) { $finding.Add(@{ id = 'f-blocking'; severity = 'high' }) }
            $result.Add(@{ stage = 'scan'; module = @{ id = $id }; mode = $row['Mode']; required = [bool]$row['Required']; coverage = @{ state = $row['State']; fraction = [double]$row['Fraction'] }; findings = $finding.ToArray() })
        }
        @{ StageResults = $result.ToArray(); Measurements = $null; Targets = @(); Recommended = $recommended.ToArray(); Weights = $weight; Gates = @() }
    }

    function Test-ScanOnlyExcluded {
        # The exclusion rule: a row that can contribute (enabled, complete or partial, a weight above 0) has a Score that no severity word gives.
        param([Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Module)
        foreach ($row in $Module) {
            $contributes = $row['Enabled'] -and $row['State'] -cin @('complete', 'partial') -and [double]$row['Weight'] -gt 0
            if ($contributes -and $null -eq (Get-ScanOnlySeverity -Score ([double]$row['Score']))) { return $true }
        }
        $false
    }

    function Get-ScoringCase {
        $tree = Read-ScoreJsonText -Text ([System.IO.File]::ReadAllText($script:ScoringPath))
        $tree['cases']
    }
}

AfterAll { Remove-ScoreV2Module -State $script:Import }

Describe 'reads the measured-recovery objects' {
    It 'gives one target component for each row of the comparison of <Name>, with the coverage and the score of the verdict of the row, and a reason for a missed or unknown row' -ForEach $script:MeasuredRow {
        $source = Read-ScoreJsonText -Text ([System.IO.File]::ReadAllText((Join-Path $script:MeasuredFolder "$Name.input.json")))
        $measured = Read-ScoreJsonText -Text ([System.IO.File]::ReadAllText((Join-Path $script:MeasuredFolder "$Name.expected.json")))
        $result = Invoke-ScoreV2 -Target (Merge-MeasuredTarget -Row $source['targets']) -Measurement $measured
        $component = @($result.dimensions | Where-Object { $_.name -ceq 'recoveryHealth' } | ForEach-Object { $_.components } | Where-Object { $_.kind -ceq 'target' })
        $row = @($measured['comparison'])
        $component.Count | Should -Be $row.Count -Because 'one component for each row of the comparison and no other'
        $factor = @{ met = @(1, 1); missed = @(1, 0); unknown = @(0, 0) }
        $missed = 0
        $unknown = 0
        foreach ($item in $row) {
            $id = "$($item['workload']):$($item['metric'])"
            $found = @($component | Where-Object { $_.id -ceq $id })
            $found.Count | Should -Be 1 -Because "the target $id"
            $found[0].weight | Should -Be 1
            $found[0].included | Should -BeTrue
            $found[0].coverage | Should -Be $factor[$item['verdict']][0] -Because "the verdict of $id is $($item['verdict'])"
            $found[0].score | Should -Be $factor[$item['verdict']][1] -Because "the verdict of $id is $($item['verdict'])"
            if ($item['verdict'] -ceq 'missed') { $missed++; $result.reasons | Should -Contain "target-missed:$id" }
            if ($item['verdict'] -ceq 'unknown') { $unknown++; $result.reasons | Should -Contain "target-unknown:${id}:$($item['reason'])" }
        }
        @($result.caps).Count | Should -Be $(if ($missed -gt 0) { 1 } else { 0 })
        if ($missed -gt 0) { $result.overallResult | Should -BeExactly 'fail' }
        elseif ($unknown -gt 0) { $result.overallResult | Should -BeExactly 'partial' }
        else { $result.overallResult | Should -BeExactly 'pass' }
        Test-ScoreDocument -Json (ConvertTo-Json -InputObject $result -Depth 30 -Compress) -SchemaText (Get-ScoreV2SchemaText) | Should -BeTrue
    }

    It 'reads an absent, a null and an empty workload of a target row as drill, the label that Get-MeasuredRecovery gives the drill: the same result as the row with the workload drill' {
        $source = Read-ScoreJsonText -Text ([System.IO.File]::ReadAllText((Join-Path $script:MeasuredFolder 'all-measured.input.json')))
        $measured = Read-ScoreJsonText -Text ([System.IO.File]::ReadAllText((Join-Path $script:MeasuredFolder 'all-measured.expected.json')))
        $named = ConvertTo-Json -InputObject (Invoke-ScoreV2 -Target $source['targets'] -Measurement $measured) -Depth 30 -Compress
        foreach ($form in @('absent', 'null', 'empty')) {
            $row = [ordered]@{ rto = 'PT45M'; rpo = '1h' }
            if ($form -ceq 'null') { $row['workload'] = $null }
            if ($form -ceq 'empty') { $row['workload'] = '' }
            (ConvertTo-Json -InputObject (Invoke-ScoreV2 -Target @($row) -Measurement $measured) -Depth 30 -Compress) | Should -BeExactly $named -Because "a $form workload"
        }
    }

    It 'merges nothing for a workload that two rows name: the engine refuses what Get-MeasuredRecovery merges, so the caller merges first' {
        $source = Read-ScoreJsonText -Text ([System.IO.File]::ReadAllText((Join-Path $script:MeasuredFolder 'workloads.input.json')))
        @($source['targets'] | Where-Object { $_['workload'] -ceq 'web' }).Count | Should -Be 2 -Because 'the premise: the fixture names web twice'
        $failure = $null
        try { [void](Invoke-ScoreV2 -Target $source['targets']) } catch { $failure = $_ }
        $failure.FullyQualifiedErrorId | Should -BeExactly 'InvalidScoreInput'
        (Merge-MeasuredTarget -Row $source['targets']).Count | Should -Be 3
    }
}

Describe 'the scan-only equivalence with Get-CoverageAwareSecurityHealth on the scan foundation scoring fixture.' {
    BeforeAll {
        $script:HealthBefore = @(Get-Module -All -Name 'ConfidenceScore' | ForEach-Object { $_.Path })
        Import-Module -Name (Join-Path (Get-ScoreRepoRoot) 'src' 'scripts' 'dr-pipeline' 'lib' 'ConfidenceScore.psm1') -ErrorAction Stop
    }

    AfterAll { if ($script:HealthBefore.Count -eq 0) { Remove-Module -Name 'ConfidenceScore' -Force -ErrorAction SilentlyContinue } }

    It 'gives the securityHealth of the case <Name>, as the oracle gives it for the same rows, within the rounding to 4 decimals' -ForEach $script:ScoringRow {
        $case = @(Get-ScoringCase | Where-Object { $_['name'] -ceq $Name })
        $case.Count | Should -Be 1
        $module = @($case[0]['modules'])
        Test-ScanOnlyExcluded -Module $module | Should -BeFalse -Because 'the case is one of the 23 whose Score is a value of the severity table'
        $oracle = Get-CoverageAwareSecurityHealth -Module $module
        [math]::Abs($oracle - [double]$case[0]['securityHealth']) | Should -BeLessOrEqual 1e-9 -Because 'the premise: the fixture holds the value of the oracle'
        $argument = ConvertTo-ScanOnlyArgument -Module $module
        $result = Get-ScoreV2 @argument
        [math]::Abs($result.securityHealth - $oracle) | Should -BeLessOrEqual (0.00005 + 1e-9) -Because 'the engine rounds to 4 decimals and sums in its own order, the oracle does not round'
        foreach ($name in @('dataHealth', 'infraHealth', 'recoveryHealth')) { $result.$name | Should -Be 0 -Because 'only securityHealth has a set D' }
    }

    It 'leaves out exactly two cases of the fixture by name, and no other, because a contributing row of each has a Score that no finding gives' {
        $left = @(Get-ScoringCase | Where-Object { Test-ScanOnlyExcluded -Module @($_['modules']) } | ForEach-Object { $_['name'] })
        ($left | Sort-Object) -join ',' | Should -BeExactly (($script:ExcludedName | Sort-Object) -join ',')
        $all = @(Get-ScoringCase | ForEach-Object { $_['name'] })
        $all.Count | Should -Be 25
        $tested = @($all | Where-Object { $_ -cnotin $script:ExcludedName })
        $tested.Count | Should -Be 23 -Because 'every other case of the fixture is a row of the equivalence test'
        $scores = @(Get-ScoringCase | Where-Object { $_['name'] -cin $script:ExcludedName } | ForEach-Object { $_['modules'] } | ForEach-Object { [double]$_['Score'] })
        @($scores | Where-Object { $null -eq (Get-ScanOnlySeverity -Score $_) }) -join ',' | Should -BeExactly '0.5,0.8' -Because 'the two Scores that the severity table has no word for'
    }

    It 'has a rule that can fail: a case with only table values is not left out, and the same case with a Score that no word gives is' {
        $module = @(Get-ScoringCase | Where-Object { $_['name'] -ceq 'every-module-complete' } | ForEach-Object { $_['modules'] })
        Test-ScanOnlyExcluded -Module $module | Should -BeFalse
        $changed = @(Get-ScoringCase | Where-Object { $_['name'] -ceq 'every-module-complete' } | ForEach-Object { $_['modules'] })
        $changed[1]['Score'] = 0.7
        Test-ScanOnlyExcluded -Module $changed | Should -BeTrue
        $table = @(Get-ScoringCase | Where-Object { $_['name'] -ceq 'every-module-complete' } | ForEach-Object { $_['modules'] })
        $table[1]['Score'] = 0.85
        Test-ScanOnlyExcluded -Module $table | Should -BeFalse -Because '0.85 is the value of low'
    }

    It 'gives the securityHealth that the oracle gives for 200 generated scan-only inputs built from the severity table' {
        $draw = [System.Random]::new(20261030)
        $word = @($script:SeverityTable.Keys)
        $failed = [System.Collections.Generic.List[string]]::new()
        for ($position = 1; $position -le 200; $position++) {
            $count = 1 + $draw.Next(6)
            $module = [System.Collections.Generic.List[object]]::new()
            for ($number = 1; $number -le $count; $number++) {
                $state = @('complete', 'complete', 'complete', 'partial', 'skipped', 'unavailable', 'not-applicable')[$draw.Next(7)]
                $fraction = 0.0
                if ($state -ceq 'complete') { $fraction = 1.0 } elseif ($state -ceq 'partial') { $fraction = [math]::Round($draw.NextDouble(), 4) }
                $mode = 'advisory'
                if ($draw.Next(2) -eq 1) { $mode = 'gate' }
                $enabled = $draw.Next(5) -ne 0
                if (-not $enabled) { $state = 'skipped'; $fraction = 0.0 }
                $module.Add([ordered]@{
                        Id = "m-$number"; Weight = @(0, 0.5, 1, 2, 3)[$draw.Next(5)]; Recommended = ($draw.Next(4) -ne 0); Enabled = $enabled; State = $state; Fraction = $fraction
                        Score = [double]$script:SeverityTable[$word[$draw.Next($word.Count)]]; Mode = $mode; Required = ($mode -ceq 'gate' -and $draw.Next(2) -eq 1); BlockingFinding = $false
                    })
            }
            $oracle = Get-CoverageAwareSecurityHealth -Module $module.ToArray()
            $argument = ConvertTo-ScanOnlyArgument -Module $module.ToArray()
            $result = Get-ScoreV2 @argument
            if ([math]::Abs($result.securityHealth - $oracle) -gt (0.00005 + 1e-9)) { $failed.Add("input ${position}: the engine $($result.securityHealth) and the oracle $oracle") }
        }
        $failed.Count | Should -Be 0 -Because (($failed | Select-Object -First 5) -join '; ')
    }
}
