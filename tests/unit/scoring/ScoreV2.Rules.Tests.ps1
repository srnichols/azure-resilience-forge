#Requires -Version 7.4

# ScoreV2: the dimensions and the set D, the cap, the target components and the grade.
# Every test builds its own small input from the builders of ScoreV2TestSupport.ps1 and states the numbers that the score definition gives for it.

BeforeDiscovery {
    # The eight stages and what each one adds to the four dimensions: only the stages with a dimension give a component, and score and respond give none.
    $script:StageRow = @(
        @{ Stage = 'restore'; Id = 'restore-provider'; Dimension = 'dataHealth' }
        @{ Stage = 'integrity'; Id = 'integrity-check'; Dimension = 'dataHealth' }
        @{ Stage = 'protect'; Id = 'protection-posture'; Dimension = 'infraHealth' }
        @{ Stage = 'deploy'; Id = 'twin-builder'; Dimension = 'infraHealth' }
        @{ Stage = 'functional'; Id = 'functional-probes'; Dimension = 'recoveryHealth' }
        @{ Stage = 'scan'; Id = 'malware-scan'; Dimension = 'securityHealth' }
        @{ Stage = 'score'; Id = 'rto-collector'; Dimension = '' }
        @{ Stage = 'respond'; Id = 'incident-notify'; Dimension = '' }
    )
    $script:SeverityRow = @(
        @{ Severity = 'critical'; Score = 0 }
        @{ Severity = 'high'; Score = 0.25 }
        @{ Severity = 'medium'; Score = 0.6 }
        @{ Severity = 'low'; Score = 0.85 }
        @{ Severity = 'info'; Score = 1 }
    )
    $script:StateRow = @(
        @{ State = 'complete'; Fraction = 1.0; Coverage = 1.0; Included = $true }
        @{ State = 'partial'; Fraction = 0.25; Coverage = 0.25; Included = $true }
        @{ State = 'partial'; Fraction = 1.5; Coverage = 1.0; Included = $true }
        @{ State = 'partial'; Fraction = -0.5; Coverage = 0.0; Included = $true }
        @{ State = 'skipped'; Fraction = 0.9; Coverage = 0.0; Included = $true }
        @{ State = 'unavailable'; Fraction = 0.9; Coverage = 0.0; Included = $true }
        @{ State = 'not-applicable'; Fraction = 0.9; Coverage = 0.0; Included = $false }
    )
    # What one dimension costs when its only module has a critical finding (score 0) and the other three dimensions are exactly 1: its weight x 100 points.
    $script:WeightRow = @(
        @{ Dimension = 'dataHealth'; Argument = 'Data'; Weight = '0.3'; Overall = 70.0 }
        @{ Dimension = 'infraHealth'; Argument = 'Infra'; Weight = '0.2'; Overall = 80.0 }
        @{ Dimension = 'recoveryHealth'; Argument = 'Recovery'; Weight = '0.3'; Overall = 70.0 }
        @{ Dimension = 'securityHealth'; Argument = 'Security'; Weight = '0.2'; Overall = 80.0 }
    )
    # The grade at each edge of the score definition and the pass flag: what the four modules need to give the overall of the row is in the Arguments.
    $script:GradeRow = @(
        @{ Overall = 100.0; Grade = 'Excellent'; Pass = $true; Recovery = @{}; Security = @{}; Data = @{} }
        @{ Overall = 85.0; Grade = 'Excellent'; Pass = $true; Recovery = @{}; Security = @{ Severity = 'high' }; Data = @{} }
        @{ Overall = 84.0; Grade = 'Good'; Pass = $true; Recovery = @{}; Security = @{ State = 'partial'; Fraction = 0.2 }; Data = @{} }
        @{ Overall = 70.0; Grade = 'Good'; Pass = $true; Recovery = @{ Severity = 'critical' }; Security = @{}; Data = @{} }
        @{ Overall = 69.8; Grade = 'Fair'; Pass = $false; Recovery = @{ Severity = 'critical' }; Security = @{ State = 'partial'; Fraction = 0.99 }; Data = @{} }
        @{ Overall = 50.0; Grade = 'Fair'; Pass = $false; Recovery = @{ Severity = 'critical' }; Security = @{ Severity = 'critical' }; Data = @{} }
        @{ Overall = 49.7; Grade = 'Poor'; Pass = $false; Recovery = @{ Severity = 'critical' }; Security = @{ Severity = 'critical' }; Data = @{ State = 'partial'; Fraction = 0.99 } }
        @{ Overall = 20.0; Grade = 'Poor'; Pass = $false; Recovery = @{ Severity = 'critical' }; Security = @{ Severity = 'critical' }; Data = @{ Severity = 'critical' } }
    )
}

BeforeAll {
    . (Join-Path $PSScriptRoot 'ScoreV2TestSupport.ps1')
    $script:Import = Import-ScoreV2Module
}

AfterAll { Remove-ScoreV2Module -State $script:Import }

Describe 'the stages and the dimensions of the score definition.' {
    It 'gives a module of the stage <Stage> to the dimension <Dimension> and to no other, and a stage with no dimension to none' -ForEach $script:StageRow {
        $result = Invoke-ScoreV2 -Result @((New-ScoreModule -Stage $Stage -Id $Id))
        foreach ($name in @('dataHealth', 'infraHealth', 'recoveryHealth', 'securityHealth')) {
            $ids = @(Get-ScoreComponentIdOf -Result $result -Dimension $name)
            if ($name -ceq $Dimension) {
                ($ids -join ',') | Should -BeExactly $Id
                $result.$name | Should -Be 1
            }
            else {
                $ids.Count | Should -Be 0 -Because "the dimension $name has no component of the stage $Stage"
                $result.$name | Should -Be 0
            }
        }
        if ($Dimension.Length -eq 0) { @($result.reasons | Where-Object { $_ -like 'empty-dimension:*' }).Count | Should -Be 4 }
        else { @($result.reasons | Where-Object { $_ -like 'empty-dimension:*' }).Count | Should -Be 3 }
    }

    It 'lists the four dimensions with the weights 0.30, 0.20, 0.30 and 0.20 in the order data, infra, recovery, security' {
        $result = Invoke-ScoreV2
        ($result.dimensions | ForEach-Object { $_.name }) -join ',' | Should -BeExactly 'dataHealth,infraHealth,recoveryHealth,securityHealth'
        ($result.dimensions | ForEach-Object { ([double]$_.weight).ToString([cultureinfo]::InvariantCulture) }) -join ',' | Should -BeExactly '0.3,0.2,0.3,0.2'
    }

    It 'weights the dimension <Dimension> with <Weight>: a critical finding in its only module costs exactly the weight x 100 points, so the overall is <Overall>' -ForEach $script:WeightRow {
        $argument = @{ $Argument = @{ Severity = 'critical' } }
        $result = Invoke-ScoreV2 -Result (New-ScoreFourModuleResult @argument)
        $result.$Dimension | Should -Be 0
        $result.overall | Should -Be $Overall
    }
}

Describe 'the set D and the sums of a dimension.' {
    It 'computes sum(weight x coverage x score) / sum(weight) over D with the weights of -Weights: (3 x 1 x 0.6 + 2 x 0.5 x 1 + 1 x 0 x 1) / 6' {
        $result = Invoke-ScoreV2 -Result @(
            (New-ScoreModule -Stage 'scan' -Id 'malware-scan' -Severity 'medium')
            (New-ScoreModule -Stage 'scan' -Id 'posture-scan' -State 'partial' -Fraction 0.5)
            (New-ScoreModule -Stage 'scan' -Id 'threat-scan' -State 'skipped')
        ) -Weights @{ 'malware-scan' = 3; 'posture-scan' = 2 }
        $result.securityHealth | Should -Be 0.4667 -Because '(1.8 + 1 + 0) / 6 = 0.46667'
        (Get-ScoreComponentOf -Result $result -Dimension 'securityHealth' -Id 'threat-scan').weight | Should -Be 1 -Because 'the default weight is 1'
        (Get-ScoreComponentOf -Result $result -Dimension 'securityHealth' -Id 'malware-scan').weight | Should -Be 3
    }

    It 'gives a module its coverage factor from its state: <State> with the fraction <Fraction> gives <Coverage>, and it is in D only when it is not not-applicable' -ForEach $script:StateRow {
        $result = Invoke-ScoreV2 -Result @((New-ScoreModule -Stage 'scan' -Id 'malware-scan' -State $State -Fraction $Fraction))
        $component = Get-ScoreComponentOf -Result $result -Dimension 'securityHealth' -Id 'malware-scan'
        $component.coverage | Should -Be $Coverage
        $component.score | Should -Be 1
        $component.included | Should -Be $Included
        $result.securityHealth | Should -Be $(if ($Included) { $Coverage } else { 0 })
    }

    It 'gives a module the score of its worst finding: <Severity> gives <Score>, and the minimum over several findings' -ForEach $script:SeverityRow {
        $component = Get-ScoreComponentOf -Result (Invoke-ScoreV2 -Result @((New-ScoreModule -Stage 'scan' -Id 'malware-scan' -Severity $Severity))) -Dimension 'securityHealth' -Id 'malware-scan'
        $component.score | Should -Be $Score
        $mixed = Get-ScoreComponentOf -Result (Invoke-ScoreV2 -Result @((New-ScoreModule -Stage 'scan' -Id 'malware-scan' -Severity @('info', $Severity, 'info')))) -Dimension 'securityHealth' -Id 'malware-scan'
        $mixed.score | Should -Be $Score
    }

    It 'gives a module that has no finding the score 1' {
        (Get-ScoreComponentOf -Result (Invoke-ScoreV2) -Dimension 'securityHealth' -Id 'malware-scan').score | Should -Be 1
    }

    It 'gives the severity table of definition.json and not a table of its own: Get-DerivedEngineScore says the same for each severity' {
        $table = (Read-ScoreDefinition)['severityScore']
        @($table.Keys).Count | Should -Be 5
        foreach ($severity in @($table.Keys)) {
            (Get-DerivedEngineScore -Finding @(@{ severity = $severity })) | Should -Be $table[$severity] -Because "the severity $severity"
        }
    }

    It 'keeps a module that is not-applicable out of D: it is listed with included false and enters no sum' {
        $result = Invoke-ScoreV2 -Result @(
            (New-ScoreModule -Stage 'scan' -Id 'malware-scan')
            (New-ScoreModule -Stage 'scan' -Id 'posture-scan' -State 'not-applicable' -Severity 'critical')
        ) -Weights @{ 'malware-scan' = 3; 'posture-scan' = 2 }
        $result.securityHealth | Should -Be 1
        (Get-ScoreComponentOf -Result $result -Dimension 'securityHealth' -Id 'posture-scan').included | Should -BeFalse
        (Get-ScoreComponentOf -Result $result -Dimension 'securityHealth' -Id 'posture-scan').weight | Should -Be 2
        $result.reasons | Should -Not -Contain 'incomplete:posture-scan'
    }

    It 'keeps a module of the weight 0 out of D: listed with its real coverage and score and included false, and it adds nothing to either sum' {
        $result = Invoke-ScoreV2 -Result @(
            (New-ScoreModule -Stage 'scan' -Id 'malware-scan' -Severity 'high')
            (New-ScoreModule -Stage 'scan' -Id 'posture-scan' -State 'partial' -Fraction 0.5)
        ) -Weights @{ 'malware-scan' = 1; 'posture-scan' = 0 }
        $result.securityHealth | Should -Be 0.25
        $component = Get-ScoreComponentOf -Result $result -Dimension 'securityHealth' -Id 'posture-scan'
        $component.included | Should -BeFalse
        $component.weight | Should -Be 0
        $component.coverage | Should -Be 0.5
        $component.score | Should -Be 1
        $result.reasons | Should -Not -Contain 'incomplete:posture-scan'
    }

    It 'gives an empty D the value 0 and the reason empty-dimension, and the verdict partial when nothing else is wrong' {
        $result = Invoke-ScoreV2 -Result @(
            (New-ScoreModule -Stage 'restore' -Id 'restore-provider')
            (New-ScoreModule -Stage 'protect' -Id 'protection-posture')
            (New-ScoreModule -Stage 'functional' -Id 'functional-probes')
            (New-ScoreModule -Stage 'scan' -Id 'malware-scan' -State 'not-applicable')
        )
        $result.securityHealth | Should -Be 0
        $result.reasons | Should -Contain 'empty-dimension:securityHealth'
        @($result.reasons | Where-Object { $_ -like 'empty-dimension:*' }).Count | Should -Be 1
        $result.overall | Should -Be 80
        $result.overallResult | Should -BeExactly 'partial'
    }

    It 'sorts the components of a dimension by stage order and then by module id, ordinally, whatever the order of the input' {
        $result = Invoke-ScoreV2 -Result @(
            (New-ScoreModule -Stage 'integrity' -Id 'm-integrity')
            (New-ScoreModule -Stage 'restore' -Id 'z-restore')
            (New-ScoreModule -Stage 'integrity' -Id 'a-integrity')
            (New-ScoreModule -Stage 'restore' -Id 'b-restore')
        )
        (Get-ScoreComponentIdOf -Result $result -Dimension 'dataHealth') -join ',' | Should -BeExactly 'b-restore,z-restore,a-integrity,m-integrity'
        $infra = Invoke-ScoreV2 -Result @((New-ScoreModule -Stage 'deploy' -Id 'a-deploy'), (New-ScoreModule -Stage 'protect' -Id 'z-protect'))
        (Get-ScoreComponentIdOf -Result $infra -Dimension 'infraHealth') -join ',' | Should -BeExactly 'z-protect,a-deploy'
    }

    It 'sorts module ids ordinally and not by a culture: under lt-LT the id y-scan sorts before j-scan, and the components and the reasons keep j-scan first' {
        $before = [System.Threading.Thread]::CurrentThread.CurrentCulture
        try {
            [System.Threading.Thread]::CurrentThread.CurrentCulture = [cultureinfo]::GetCultureInfo('lt-LT')
            # The premise: this machine has the culture, which sorts y before j (a runner without ICU fails here instead of passing for nothing).
            [string]::Compare('y-scan', 'j-scan', [cultureinfo]::GetCultureInfo('lt-LT'), [System.Globalization.CompareOptions]::None) | Should -BeLessThan 0
            $result = Invoke-ScoreV2 -Result @((New-ScoreModule -Stage 'scan' -Id 'y-scan' -State 'partial' -Fraction 0.5), (New-ScoreModule -Stage 'scan' -Id 'j-scan' -State 'partial' -Fraction 0.5))
        }
        finally { [System.Threading.Thread]::CurrentThread.CurrentCulture = $before }
        (Get-ScoreComponentIdOf -Result $result -Dimension 'securityHealth') -join ',' | Should -BeExactly 'j-scan,y-scan'
        ($result.reasons | Where-Object { $_ -like 'incomplete:*' }) -join ',' | Should -BeExactly 'incomplete:j-scan,incomplete:y-scan'
    }

    It 'adds the four terms of the overall in the order data, infra, recovery, security: the values 0, 0.0625, 0.25 and 0.375 give 16.2 here and 16.3 in the reverse order' {
        $result = Invoke-ScoreV2 -Result @(
            (New-ScoreModule -Stage 'restore' -Id 'restore-provider' -Severity 'critical')
            (New-ScoreModule -Stage 'protect' -Id 'protection-posture' -State 'partial' -Fraction 0.0625)
            (New-ScoreModule -Stage 'functional' -Id 'functional-probes' -Severity 'high')
            (New-ScoreModule -Stage 'scan' -Id 'malware-scan' -State 'partial' -Fraction 0.375)
        )
        $result.dataHealth | Should -Be 0
        $result.infraHealth | Should -Be 0.0625
        $result.recoveryHealth | Should -Be 0.25
        $result.securityHealth | Should -Be 0.375
        $reverse = 0.0
        foreach ($pair in @(@(0.375, 0.20), @(0.25, 0.30), @(0.0625, 0.20), @(0.0, 0.30))) { $reverse += $pair[0] * $pair[1] }
        [math]::Round($reverse * 100, 1, [System.MidpointRounding]::ToEven) | Should -Be 16.3 -Because 'the premise: the reverse order rounds the other way'
        $result.overall | Should -Be 16.2
    }

    It 'equals the overall of Get-ConfidenceScore for the four dimension values of the result, for the order-sensitive values too' {
        $result = Invoke-ScoreV2 -Result @(
            (New-ScoreModule -Stage 'restore' -Id 'restore-provider' -Severity 'critical')
            (New-ScoreModule -Stage 'protect' -Id 'protection-posture' -State 'partial' -Fraction 0.0625)
            (New-ScoreModule -Stage 'functional' -Id 'functional-probes' -Severity 'high')
            (New-ScoreModule -Stage 'scan' -Id 'malware-scan' -State 'partial' -Fraction 0.375)
        )
        $before = @(Get-Module -All -Name 'ConfidenceScore' | ForEach-Object { $_.Path })
        Import-Module -Name (Join-Path (Get-ScoreRepoRoot) 'src' 'scripts' 'dr-pipeline' 'lib' 'ConfidenceScore.psm1') -ErrorAction Stop
        try {
            $legacy = Get-ConfidenceScore -Dimensions @{ dataHealth = $result.dataHealth; infraHealth = $result.infraHealth; recoveryHealth = $result.recoveryHealth; securityHealth = $result.securityHealth }
            $result.overall | Should -Be $legacy.overall
            $result.grade | Should -BeExactly $legacy.grade
            $result.pass | Should -Be $legacy.pass
        }
        finally { if ($before.Count -eq 0) { Remove-Module -Name 'ConfidenceScore' -Force -ErrorAction SilentlyContinue } }
    }
}

Describe 'rounding.' {
    It 'rounds a dimension to 4 decimals with the midpoint to the even digit: the exact value 1/32 = 0.03125 gives 0.0312, not 0.0313' {
        $result = Invoke-ScoreV2 -Result @((New-ScoreModule -Stage 'restore' -Id 'restore-provider' -State 'partial' -Fraction 0.03125))
        $result.dataHealth | Should -Be 0.0312
        [math]::Round(0.03125, 4, [System.MidpointRounding]::AwayFromZero) | Should -Be 0.0313 -Because 'the premise'
    }

    It 'rounds a dimension to 4 decimals and not to 3 or 5: 2/3 gives 0.6667' {
        $result = Invoke-ScoreV2 -Result @((New-ScoreModule -Stage 'restore' -Id 'restore-provider'), (New-ScoreModule -Stage 'restore' -Id 'restore-copy'), (New-ScoreModule -Stage 'restore' -Id 'restore-extra' -State 'skipped'))
        $result.dataHealth | Should -Be 0.6667
        $result.dataHealth | Should -Not -Be 0.667
        $result.dataHealth | Should -Not -Be 0.66667
    }

    It 'rounds the overall to one decimal with the midpoint to even: 81.25 gives 81.2' {
        $result = Invoke-ScoreV2 -Result @((New-ScoreModule -Stage 'restore' -Id 'restore-provider' -State 'partial' -Fraction 0.375), (New-ScoreModule -Stage 'protect' -Id 'protection-posture'), (New-ScoreModule -Stage 'functional' -Id 'functional-probes'), (New-ScoreModule -Stage 'scan' -Id 'malware-scan'))
        $result.overall | Should -Be 81.2
        $result.overall | Should -Not -Be 81.25
    }

    It 'computes the overall from the dimension values that are rounded to 4 decimals and not from the unrounded ones: the data fraction 0.01501 gives 0.015 and the overall 70.4, not 70.5' {
        $unrounded = (0.3 * 0.01501 + 0.2 + 0.3 + 0.2) * 100
        [math]::Round($unrounded, 1, [System.MidpointRounding]::ToEven) | Should -Be 70.5 -Because 'the premise: the unrounded value goes the other way'
        $result = Invoke-ScoreV2 -Result (New-ScoreFourModuleResult -Data @{ State = 'partial'; Fraction = 0.01501 })
        $result.dataHealth | Should -Be 0.015
        $result.overall | Should -Be 70.4
    }
}

Describe 'the cap of recoveryHealth.' {
    BeforeAll {
        function Get-CappedResult {
            # The four modules with the functional module at the given coverage fraction and weight, and one target of the workload web with the given metric and verdict (weight 1).
            param([double]$Fraction = 1.0, [string]$Metric = 'rto', [double]$Weight = 1.0, [string]$Verdict = 'missed')
            $row = New-ScoreComparisonRow -Workload 'web' -Metric $Metric -Verdict $Verdict
            Invoke-ScoreV2 -Result (New-ScoreFourModuleResult -Recovery @{ State = 'partial'; Fraction = $Fraction }) `
                -Target @(@{ workload = 'web'; $Metric = '30m' }) -Measurement (New-ScoreMeasurement -Row @($row)) -Weights @{ 'functional-probes' = $Weight }
        }
    }

    It 'caps a missed RTO at 0.5 when the uncapped value is above it: (1 + 0) / 2 is 0.5 exactly, (3 + 0) / 4 is 0.75 and is capped to 0.5' {
        $result = Get-CappedResult -Weight 3
        $result.recoveryHealth | Should -Be 0.5
        @($result.caps).Count | Should -Be 1
        $result.caps[0].dimension | Should -BeExactly 'recoveryHealth'
        $result.caps[0].cap | Should -Be 0.5
        $result.caps[0].applied | Should -BeTrue
        ($result.dimensions | Where-Object { $_.name -ceq 'recoveryHealth' }).capped | Should -BeTrue
    }

    It 'caps a missed RPO at 0.5 as well, and an RTO and an RPO that are both missed give one cap entry' {
        $result = Get-CappedResult -Metric 'rpo' -Weight 3
        $result.recoveryHealth | Should -Be 0.5
        $result.caps[0].applied | Should -BeTrue
        $both = Invoke-ScoreV2 -Result (New-ScoreFourModuleResult) -Weights @{ 'functional-probes' = 5 } -Target @(@{ workload = 'web'; rto = '30m'; rpo = '1h' }) `
            -Measurement (New-ScoreMeasurement -Row @((New-ScoreComparisonRow -Workload 'web' -Metric 'rpo' -Verdict 'missed'), (New-ScoreComparisonRow -Workload 'web' -Metric 'rto' -Verdict 'missed')))
        @($both.caps).Count | Should -Be 1
        $both.recoveryHealth | Should -Be 0.5
    }

    It 'says applied false when the uncapped value is exactly 0.5: the cap entry is there, the dimension is not capped and the comparison is strictly greater' {
        $result = Get-CappedResult
        $result.recoveryHealth | Should -Be 0.5
        @($result.caps).Count | Should -Be 1
        $result.caps[0].applied | Should -BeFalse
        ($result.dimensions | Where-Object { $_.name -ceq 'recoveryHealth' }).capped | Should -BeFalse
    }

    It 'compares the unrounded value with the cap: 0.50004 is above 0.5, so the cap is applied although 0.50004 rounds to 0.5' {
        # functional-probes weight 3 with the fraction 0.66672, and one missed target of weight 1: (3 x 0.66672) / 4 = 0.50004.
        $result = Get-CappedResult -Fraction 0.66672 -Weight 3
        $result.recoveryHealth | Should -Be 0.5
        $result.caps[0].applied | Should -BeTrue
        ($result.dimensions | Where-Object { $_.name -ceq 'recoveryHealth' }).capped | Should -BeTrue
    }

    It 'keeps a value below the cap and says applied false: (0.4 x 3) / 4 = 0.3' {
        $result = Get-CappedResult -Fraction 0.4 -Weight 3
        $result.recoveryHealth | Should -Be 0.3
        $result.caps[0].applied | Should -BeFalse
    }

    It 'writes no cap entry when no verdict is missed, even when recoveryHealth is 0 or an unknown verdict is there, and never applies the cap to another dimension' {
        $unknown = Get-CappedResult -Verdict 'unknown' -Weight 3
        @($unknown.caps).Count | Should -Be 0
        $unknown.recoveryHealth | Should -Be 0.75
        $met = Get-CappedResult -Verdict 'met' -Weight 3
        @($met.caps).Count | Should -Be 0
        $met.recoveryHealth | Should -Be 1
        $zero = Invoke-ScoreV2 -Result @((New-ScoreModule -Stage 'functional' -Id 'functional-probes' -Severity 'critical'))
        @($zero.caps).Count | Should -Be 0
        $missed = Invoke-ScoreV2 -Weights @{ 'functional-probes' = 3 } -Target @(@{ workload = 'web'; rto = '30m' }) -Measurement (New-ScoreMeasurement -Row @((New-ScoreComparisonRow -Workload 'web' -Metric 'rto' -Verdict 'missed')))
        foreach ($name in @('dataHealth', 'infraHealth', 'securityHealth')) { $missed.$name | Should -Be 1 -Because "the cap does not touch $name" }
        @($missed.dimensions | Where-Object { $_.capped }).Count | Should -Be 1
    }

    It 'caps after the dimension is computed and before it is rounded: the capped value is 0.5 and the overall counts 0.5' {
        $result = Get-CappedResult -Weight 9
        $result.recoveryHealth | Should -Be 0.5
        $result.overall | Should -Be 85 -Because '0.3 + 0.2 + 0.3 x 0.5 + 0.2 = 0.85'
    }
}

Describe 'the target components.' {
    It 'gives a met target the coverage 1 and the score 1, a missed one the coverage 1 and the score 0 and an unknown one the coverage 0 and the score 0, weight 1 and included true' {
        $measurement = New-ScoreMeasurement -Row @(
            (New-ScoreComparisonRow -Workload 'a' -Metric 'rto' -Verdict 'met')
            (New-ScoreComparisonRow -Workload 'b' -Metric 'rto' -Verdict 'missed')
            (New-ScoreComparisonRow -Workload 'c' -Metric 'rto' -Verdict 'unknown' -Reason 'estimate')
        )
        $result = Invoke-ScoreV2 -Target @(@{ workload = 'a'; rto = '1m' }, @{ workload = 'b'; rto = '1m' }, @{ workload = 'c'; rto = '1m' }) -Measurement $measurement
        $expected = @{ 'a:rto' = @(1, 1); 'b:rto' = @(1, 0); 'c:rto' = @(0, 0) }
        foreach ($id in $expected.Keys) {
            $component = Get-ScoreComponentOf -Result $result -Dimension 'recoveryHealth' -Id $id
            $component.kind | Should -BeExactly 'target'
            $component.weight | Should -Be 1
            $component.coverage | Should -Be $expected[$id][0]
            $component.score | Should -Be $expected[$id][1]
            $component.included | Should -BeTrue
            $component.PSObject.Properties['stage'] | Should -BeNullOrEmpty
        }
        $result.recoveryHealth | Should -Be 0.5 -Because '(1 + 1 + 0 + 0) / 4 = 0.5'
    }

    It 'makes every target unknown(not-measured) when -Measurements is null, never met and never missed' {
        $result = Invoke-ScoreV2 -Target @(@{ workload = 'web'; rto = '30m'; rpo = '1h' })
        @($result.caps).Count | Should -Be 0
        $result.reasons | Should -Contain 'target-unknown:web:rpo:not-measured'
        $result.reasons | Should -Contain 'target-unknown:web:rto:not-measured'
        $result.overallResult | Should -BeExactly 'partial'
        (Get-ScoreComponentOf -Result $result -Dimension 'recoveryHealth' -Id 'web:rto').coverage | Should -Be 0
    }

    It 'makes a target unknown(not-measured) when the comparison has no row for it, and takes the reason of an unknown row as it is written' {
        $measurement = New-ScoreMeasurement -Row @((New-ScoreComparisonRow -Workload 'web' -Metric 'rto' -Verdict 'unknown' -Reason 'lower-bound'))
        $result = Invoke-ScoreV2 -Target @(@{ workload = 'web'; rto = '30m'; rpo = '1h' }) -Measurement $measurement
        $result.reasons | Should -Contain 'target-unknown:web:rto:lower-bound'
        $result.reasons | Should -Contain 'target-unknown:web:rpo:not-measured'
    }

    It 'takes the reason <Reason> of an unknown row into the code of the reason' -ForEach @(
        @{ Reason = 'not-measured' }, @{ Reason = 'no-target' }, @{ Reason = 'estimate' }, @{ Reason = 'lower-bound' }, @{ Reason = 'clock-order' }, @{ Reason = 'invalid-target' }
    ) {
        $measurement = New-ScoreMeasurement -Row @((New-ScoreComparisonRow -Workload 'web' -Metric 'rpo' -Verdict 'unknown' -Reason $Reason))
        (Invoke-ScoreV2 -Target @(@{ workload = 'web'; rpo = '1h' }) -Measurement $measurement).reasons | Should -Contain "target-unknown:web:rpo:$Reason"
    }

    It 'matches the comparison rows by workload and metric, ordinally and with the letter case: a row for Web does not serve web and a row for the metric rto does not serve rpo' {
        $measurement = New-ScoreMeasurement -Row @((New-ScoreComparisonRow -Workload 'Web' -Metric 'rto' -Verdict 'met'), (New-ScoreComparisonRow -Workload 'web' -Metric 'rto' -Verdict 'missed'))
        $result = Invoke-ScoreV2 -Target @(@{ workload = 'web'; rto = '30m'; rpo = '1h' }, @{ workload = 'Web'; rto = '30m' }) -Measurement $measurement
        (Get-ScoreComponentOf -Result $result -Dimension 'recoveryHealth' -Id 'web:rto').score | Should -Be 0
        (Get-ScoreComponentOf -Result $result -Dimension 'recoveryHealth' -Id 'Web:rto').score | Should -Be 1
        (Get-ScoreComponentOf -Result $result -Dimension 'recoveryHealth' -Id 'web:rpo').coverage | Should -Be 0 -Because 'only rto rows exist'
        $result.reasons | Should -Contain 'target-unknown:web:rpo:not-measured'
        $result.reasons | Should -Contain 'target-missed:web:rto'
        @($result.reasons | Where-Object { $_ -ceq 'target-missed:Web:rto' }).Count | Should -Be 0 -Because 'the row of Web is met, and Should -Contain would compare without the letter case'
    }

    It 'reads an absent, a null and an empty workload as drill, and matches the drill row of the comparison' {
        foreach ($row in @(@{ rto = '30m' }, @{ workload = $null; rto = '30m' }, @{ workload = ''; rto = '30m' })) {
            $measurement = New-ScoreMeasurement -Row @((New-ScoreComparisonRow -Workload 'drill' -Metric 'rto' -Verdict 'missed'))
            $result = Invoke-ScoreV2 -Target @($row) -Measurement $measurement
            (Get-ScoreComponentOf -Result $result -Dimension 'recoveryHealth' -Id 'drill:rto').score | Should -Be 0
            $result.reasons | Should -Contain 'target-missed:drill:rto'
        }
    }

    It 'makes a component for each metric of a row whose value is not null, and none for a null one or a row with two null values' {
        $result = Invoke-ScoreV2 -Target @(@{ workload = 'a'; rto = '1m'; rpo = $null }, @{ workload = 'b'; rpo = '1m' }, @{ workload = 'c'; rto = $null; rpo = $null }, @{ workload = 'd' })
        (Get-ScoreComponentIdOf -Result $result -Dimension 'recoveryHealth') -join ',' | Should -BeExactly 'functional-probes,a:rto,b:rpo' -Because 'the standard drill has functional-probes'
    }

    It 'sorts the target components by workload and then by metric, ordinally: Web before api, a-b after a, rpo before rto' {
        $result = Invoke-ScoreV2 -Target @(@{ workload = 'api'; rto = '1m'; rpo = '1m' }, @{ workload = 'Web'; rto = '1m' }, @{ workload = 'a'; rto = '1m' }, @{ workload = 'a-b'; rpo = '1m' })
        (Get-ScoreComponentIdOf -Result $result -Dimension 'recoveryHealth') -join ',' | Should -BeExactly 'functional-probes,Web:rto,a:rto,a-b:rpo,api:rpo,api:rto'
        ($result.reasons | Where-Object { $_ -like 'target-unknown:*' }) -join ',' | Should -BeExactly 'target-unknown:Web:rto:not-measured,target-unknown:a-b:rpo:not-measured,target-unknown:a:rto:not-measured,target-unknown:api:rpo:not-measured,target-unknown:api:rto:not-measured' -Because 'the reasons sort over the whole code'
    }

    It 'keeps a colon in a workload label unambiguous: the code is parsed from the right' {
        $measurement = New-ScoreMeasurement -Row @((New-ScoreComparisonRow -Workload 'a:rto' -Metric 'rto' -Verdict 'missed'))
        $result = Invoke-ScoreV2 -Target @(@{ workload = 'a:rto'; rto = '1m' }) -Measurement $measurement
        $result.reasons | Should -Contain 'target-missed:a:rto:rto'
        (Get-ScoreComponentOf -Result $result -Dimension 'recoveryHealth' -Id 'a:rto:rto').score | Should -Be 0
    }

    It 'does not read the target text: any non-null value makes a component, and extra members of a row (policies) are allowed' {
        $result = Invoke-ScoreV2 -Target @(@{ workload = 'a'; rto = 'not a duration'; policies = @(@{ name = 'x' }) }, @{ workload = 'b'; rpo = 7 })
        (Get-ScoreComponentIdOf -Result $result -Dimension 'recoveryHealth') -join ',' | Should -BeExactly 'functional-probes,a:rto,b:rpo'
    }
}

Describe 'the grade, the pass flag and the thresholds.' {
    It 'gives the grade <Grade> and the pass flag <Pass> from the number alone: the overall <Overall>' -ForEach $script:GradeRow {
        $result = Invoke-ScoreV2 -Result (New-ScoreFourModuleResult -Data $Data -Recovery $Recovery -Security $Security)
        $result.overall | Should -Be $Overall
        $result.grade | Should -BeExactly $Grade
        $result.pass | Should -Be $Pass
    }

    It 'says the verdict pass at exactly 70.0 and the verdict fail with the reason below-threshold below it' {
        $exact = Invoke-ScoreV2 -Result (New-ScoreFourModuleResult -Recovery @{ Severity = 'critical' })
        $exact.overall | Should -Be 70
        $exact.pass | Should -BeTrue
        $exact.overallResult | Should -BeExactly 'pass'
        $exact.reasons | Should -Not -Contain 'below-threshold'
        $below = Invoke-ScoreV2 -Result (New-ScoreFourModuleResult -Recovery @{ Severity = 'critical' } -Security @{ State = 'partial'; Fraction = 0.99 })
        $below.overall | Should -Be 69.8
        $below.pass | Should -BeFalse
        $below.overallResult | Should -BeExactly 'fail'
        $below.reasons | Should -Contain 'below-threshold'
    }

    It 'keeps pass as the legacy meaning (the overall is at least 70) while overallResult carries the verdict: a missed target gives pass true and overallResult fail' {
        $result = Invoke-ScoreV2 -Target @(@{ workload = 'web'; rto = '30m' }) -Measurement (New-ScoreMeasurement -Row @((New-ScoreComparisonRow -Workload 'web' -Metric 'rto' -Verdict 'missed')))
        $result.pass | Should -BeTrue
        $result.overallResult | Should -BeExactly 'fail'
    }
}
