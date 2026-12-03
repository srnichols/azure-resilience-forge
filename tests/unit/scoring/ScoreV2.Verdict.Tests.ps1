#Requires -Version 7.4

# ScoreV2: the verdict, the gate rules, the recommended modules, the corroboration, the self-reported scores and the list of reasons.
# Every test builds its own small input from the builders of ScoreV2TestSupport.ps1 and states the numbers and the reasons that the score definition gives for it.

BeforeDiscovery {
    $script:IncompleteRow = @(
        @{ State = 'partial'; Fraction = 0.5 }
        @{ State = 'skipped'; Fraction = 0.0 }
        @{ State = 'unavailable'; Fraction = 0.0 }
    )
    # A gate-mode module with a finding of this severity: the severities high and critical block the gate and the three others do not.
    $script:SeverityRow = @(
        @{ Severity = 'critical'; Blocks = $true }
        @{ Severity = 'high'; Blocks = $true }
        @{ Severity = 'medium'; Blocks = $false }
        @{ Severity = 'low'; Blocks = $false }
        @{ Severity = 'info'; Blocks = $false }
    )
    $script:CorroborationRow = @(
        @{ Id = 'advisor-signal' }
        @{ Id = 'secure-score-signal' }
        @{ Id = 'wara-benchmark' }
    )
    # How many reasons a drill produces and how many the list keeps: the limit is 25, and the 26th and later are counted in one last entry.
    $script:LimitRow = @(
        @{ Count = 24; Kept = 24; Dropped = 0 }
        @{ Count = 25; Kept = 25; Dropped = 0 }
        @{ Count = 26; Kept = 25; Dropped = 1 }
        @{ Count = 40; Kept = 25; Dropped = 15 }
    )
}

BeforeAll {
    . (Join-Path $PSScriptRoot 'ScoreV2TestSupport.ps1')
    $script:Import = Import-ScoreV2Module

    function Get-ReasonText {
        param([Parameter(Mandatory)]$Result)
        @($Result.reasons) -join ','
    }

    function Get-ManyPartialResult {
        # The four modules and Count more modules of the stage scan, each partial at half coverage: every one of them gives one incomplete reason and the overall stays above 70.
        param([Parameter(Mandatory)][int]$Count)
        $more = @(1..$Count | ForEach-Object { New-ScoreModule -Stage 'scan' -Id ('scan-{0:d2}' -f $_) -State 'partial' -Fraction 0.5 })
        Add-ScoreModuleResult -Result (New-ScoreFourModuleResult) -Add $more
    }
}

AfterAll { Remove-ScoreV2Module -State $script:Import }

Describe 'the verdict overallResult.' {
    It 'says pass, with no reason, when every module is complete, no target is missed or unknown, no gate failed and the overall is at least 70' {
        $result = Invoke-ScoreV2
        $result.overall | Should -Be 100
        $result.overallResult | Should -BeExactly 'pass'
        @($result.reasons).Count | Should -Be 0
    }

    It 'says partial with the reason incomplete for a module that is <State>, although the number is far above 70' -ForEach $script:IncompleteRow {
        $result = Invoke-ScoreV2 -Result (New-ScoreFourModuleResult -Security @{ State = $State; Fraction = $Fraction })
        $result.overallResult | Should -BeExactly 'partial'
        Get-ReasonText -Result $result | Should -BeExactly 'incomplete:malware-scan'
        $result.pass | Should -BeTrue
    }

    It 'says partial with the reason recommended-not-run for a recommended module that did not run: the overall is 90.0' {
        $result = Invoke-ScoreV2 -Result (New-ScoreFourModuleResult) -Recommended @(@{ stage = 'deploy'; module = 'twin-builder' })
        $result.overallResult | Should -BeExactly 'partial'
        Get-ReasonText -Result $result | Should -BeExactly 'recommended-not-run:twin-builder'
        $result.infraHealth | Should -Be 0.5 -Because '(1 x 1 x 1 + 1 x 0 x 0) / 2'
        $result.overall | Should -Be 90
    }

    It 'says partial with the reason empty-dimension for a dimension that has no module in D: the overall is 80.0' {
        $result = Invoke-ScoreV2 -Result (New-ScoreFourModuleResult -Security @{ State = 'not-applicable' })
        $result.overallResult | Should -BeExactly 'partial'
        Get-ReasonText -Result $result | Should -BeExactly 'empty-dimension:securityHealth'
        $result.securityHealth | Should -Be 0
        $result.overall | Should -Be 80
    }

    It 'says partial with the reason target-unknown for a target that has no measurement: the overall is 85.0' {
        $result = Invoke-ScoreV2 -Result (New-ScoreFourModuleResult) -Target @(@{ workload = 'web'; rto = '30m' })
        $result.overallResult | Should -BeExactly 'partial'
        Get-ReasonText -Result $result | Should -BeExactly 'target-unknown:web:rto:not-measured'
        $result.recoveryHealth | Should -Be 0.5
        $result.overall | Should -Be 85
    }

    It 'says fail with the reason below-threshold when the overall is below 70, and with no other reason' {
        $result = Invoke-ScoreV2 -Result (New-ScoreFourModuleResult -Recovery @{ Severity = 'critical' } -Security @{ Severity = 'critical' })
        $result.overall | Should -Be 50
        $result.overallResult | Should -BeExactly 'fail'
        Get-ReasonText -Result $result | Should -BeExactly 'below-threshold'
        $result.pass | Should -BeFalse
    }

    It 'says fail with the reason target-missed for a missed target, whatever the number: pass stays true at 85.0' {
        $measurement = New-ScoreMeasurement -Row @((New-ScoreComparisonRow -Workload 'web' -Metric 'rto' -Verdict 'missed'))
        $result = Invoke-ScoreV2 -Result (New-ScoreFourModuleResult) -Target @(@{ workload = 'web'; rto = '30m' }) -Measurement $measurement
        $result.overall | Should -Be 85
        $result.pass | Should -BeTrue
        $result.overallResult | Should -BeExactly 'fail'
        Get-ReasonText -Result $result | Should -BeExactly 'target-missed:web:rto'
    }

    It 'says fail with the reason gate-finding for a gate-mode module with a high finding: the overall is 85.0' {
        $result = Invoke-ScoreV2 -Result (New-ScoreFourModuleResult -Security @{ Mode = 'gate'; Severity = 'high' })
        $result.overall | Should -Be 85
        $result.overallResult | Should -BeExactly 'fail'
        Get-ReasonText -Result $result | Should -BeExactly 'gate-finding:malware-scan'
    }

    It 'says fail with the reasons incomplete and required-incomplete for a required gate-mode module that was skipped: the overall is 80.0' {
        $result = Invoke-ScoreV2 -Result (New-ScoreFourModuleResult -Security @{ Mode = 'gate'; Required = $true; State = 'skipped'; Fraction = 0.0 })
        $result.overall | Should -Be 80
        $result.overallResult | Should -BeExactly 'fail'
        Get-ReasonText -Result $result | Should -BeExactly 'incomplete:malware-scan,required-incomplete:malware-scan'
    }

    It 'says fail with the reason stage-gate-failed for a stage whose gate failed, with the numbers of a drill that is perfect' {
        $result = Invoke-ScoreV2 -Gates @('protect')
        $result.overall | Should -Be 100
        $result.pass | Should -BeTrue
        $result.overallResult | Should -BeExactly 'fail'
        Get-ReasonText -Result $result | Should -BeExactly 'stage-gate-failed:protect'
    }

    It 'says fail and not partial when a failure and an incomplete module come together, and lists both reasons' {
        $result = Invoke-ScoreV2 -Result (New-ScoreFourModuleResult -Security @{ Mode = 'gate'; Severity = 'high'; State = 'partial'; Fraction = 0.5 })
        $result.overall | Should -Be 82.5
        $result.overallResult | Should -BeExactly 'fail'
        Get-ReasonText -Result $result | Should -BeExactly 'gate-finding:malware-scan,incomplete:malware-scan'
    }

    It 'does not let the reason ignored change the verdict: a perfect drill with a scores object is pass and lists the reason' {
        $std = Get-ScoreStandardResult
        $std[0]['scores'] = @{ dataHealth = 0.1 }
        $result = Invoke-ScoreV2 -Result $std
        $result.overallResult | Should -BeExactly 'pass'
        Get-ReasonText -Result $result | Should -BeExactly 'ignored:self-reported-scores:restore'
    }
}

Describe 'the gate rules of Get-StageGateOutcome in the verdict.' {
    It 'says gate-finding for a gate-mode module with a <Severity> finding only when the severity is high or critical: <Blocks>' -ForEach $script:SeverityRow {
        $result = Invoke-ScoreV2 -Result (New-ScoreFourModuleResult -Security @{ Mode = 'gate'; Severity = $Severity })
        @($result.reasons | Where-Object { $_ -ceq 'gate-finding:malware-scan' }).Count | Should -Be $(if ($Blocks) { 1 } else { 0 })
        $result.overallResult | Should -BeExactly $(if ($Blocks) { 'fail' } else { 'pass' })
    }

    It 'never blocks for a module in advisory mode, whatever its finding: the critical finding only lowers the score' {
        $result = Invoke-ScoreV2 -Result (New-ScoreFourModuleResult -Security @{ Mode = 'advisory'; Severity = 'critical' })
        @($result.reasons).Count | Should -Be 0
        $result.overallResult | Should -BeExactly 'pass'
        $result.securityHealth | Should -Be 0
    }

    It 'says required-incomplete for a gate-mode module that is required and <State>, and not for one that is not required' -ForEach $script:IncompleteRow {
        $required = Invoke-ScoreV2 -Result (New-ScoreFourModuleResult -Security @{ Mode = 'gate'; Required = $true; State = $State; Fraction = $Fraction })
        $required.reasons | Should -Contain 'required-incomplete:malware-scan'
        $required.overallResult | Should -BeExactly 'fail'
        $optional = Invoke-ScoreV2 -Result (New-ScoreFourModuleResult -Security @{ Mode = 'gate'; Required = $false; State = $State; Fraction = $Fraction })
        @($optional.reasons | Where-Object { $_ -like 'required-incomplete:*' }).Count | Should -Be 0
        $optional.overallResult | Should -BeExactly 'partial'
    }

    It 'does not block a required gate-mode module that is complete, nor one that is not-applicable' {
        $complete = Invoke-ScoreV2 -Result (New-ScoreFourModuleResult -Security @{ Mode = 'gate'; Required = $true })
        @($complete.reasons).Count | Should -Be 0
        $notApplicable = Invoke-ScoreV2 -Result (New-ScoreFourModuleResult -Security @{ Mode = 'gate'; Required = $true; State = 'not-applicable' })
        Get-ReasonText -Result $notApplicable | Should -BeExactly 'empty-dimension:securityHealth'
    }

    It 'reads the weight as no part of the gate: a module of the weight 0 with a critical finding still blocks, and so does a not-applicable one with a high finding' {
        $zero = Invoke-ScoreV2 -Result (New-ScoreFourModuleResult -Security @{ Mode = 'gate'; Severity = 'critical' }) -Weights @{ 'malware-scan' = 0 }
        Get-ReasonText -Result $zero | Should -BeExactly 'empty-dimension:securityHealth,gate-finding:malware-scan'
        $notApplicable = Invoke-ScoreV2 -Result (New-ScoreFourModuleResult -Security @{ Mode = 'gate'; State = 'not-applicable'; Severity = 'high' })
        Get-ReasonText -Result $notApplicable | Should -BeExactly 'empty-dimension:securityHealth,gate-finding:malware-scan'
    }

    It 'reads a module of the stage respond for the gate and gives it no dimension: it can fail the drill and changes no number' {
        $base = Invoke-ScoreV2
        $respond = New-ScoreModule -Stage 'respond' -Id 'incident-notify' -Mode 'gate' -Required $true -State 'unavailable' -Fraction 0.0
        $result = Invoke-ScoreV2 -Result (Add-ScoreModuleResult -Result (Get-ScoreStandardResult) -Add @($respond))
        $result.overall | Should -Be $base.overall
        $result.overallResult | Should -BeExactly 'fail'
        Get-ReasonText -Result $result | Should -BeExactly 'required-incomplete:incident-notify'
    }

    It 'does not read a module of the stage score that is no corroboration module: no reason, no number and no input error, even for a coverage that the scan-result contract does not know' {
        $base = Invoke-ScoreV2
        $collector = New-ScoreModule -Stage 'score' -Id 'rto-collector' -Mode 'gate' -Required $true -State 'unavailable' -Fraction 0.0 -Severity 'critical'
        $broken = @{ stage = 'score'; module = @{ id = 'metrics-collector' }; mode = 'nonsense'; required = 'yes'; coverage = @{ state = 'bogus' }; findings = 'nothing' }
        $result = Invoke-ScoreV2 -Result (Add-ScoreModuleResult -Result (Get-ScoreStandardResult) -Add @($collector, $broken))
        $result.overall | Should -Be $base.overall
        $result.overallResult | Should -BeExactly 'pass'
        @($result.reasons).Count | Should -Be 0
        @($result.corroboration).Count | Should -Be 0
    }

    It 'lists one stage-gate-failed reason for each stage that the caller names, once, sorted' {
        $result = Invoke-ScoreV2 -Gates @('scan', 'deploy', 'scan', 'respond')
        Get-ReasonText -Result $result | Should -BeExactly 'stage-gate-failed:deploy,stage-gate-failed:respond,stage-gate-failed:scan'
    }
}

Describe 'the recommended modules that did not run.' {
    It 'makes a component of the kind recommended with the coverage 0, the score 0, the weight 1 and included true, and the dimension counts it' {
        $result = Invoke-ScoreV2 -Result (New-ScoreFourModuleResult) -Recommended @(@{ stage = 'restore'; module = 'integrity-check' })
        $component = Get-ScoreComponentOf -Result $result -Dimension 'dataHealth' -Id 'integrity-check'
        $component.kind | Should -BeExactly 'recommended'
        $component.stage | Should -BeExactly 'restore'
        $component.weight | Should -Be 1
        $component.coverage | Should -Be 0
        $component.score | Should -Be 0
        $component.included | Should -BeTrue
        $result.dataHealth | Should -Be 0.5
    }

    It 'takes the weight from -Weights and, when the row has one, from the row: 4 gives infra 0.2, and the row weight 2 beats the 4' {
        $viaMap = Invoke-ScoreV2 -Result (New-ScoreFourModuleResult) -Recommended @(@{ stage = 'deploy'; module = 'twin-builder' }) -Weights @{ 'twin-builder' = 4 }
        (Get-ScoreComponentOf -Result $viaMap -Dimension 'infraHealth' -Id 'twin-builder').weight | Should -Be 4
        $viaMap.infraHealth | Should -Be 0.2 -Because '(1 x 1 x 1 + 4 x 0 x 0) / 5'
        $viaRow = Invoke-ScoreV2 -Result (New-ScoreFourModuleResult) -Recommended @(@{ stage = 'deploy'; module = 'twin-builder'; weight = 2 }) -Weights @{ 'twin-builder' = 4 }
        (Get-ScoreComponentOf -Result $viaRow -Dimension 'infraHealth' -Id 'twin-builder').weight | Should -Be 2
        $viaRow.infraHealth | Should -Be 0.3333
    }

    It 'keeps a recommended module of the weight 0 out of D: listed with included false, no reason and no effect' {
        $base = Invoke-ScoreV2 -Result (New-ScoreFourModuleResult)
        $result = Invoke-ScoreV2 -Result (New-ScoreFourModuleResult) -Recommended @(@{ stage = 'deploy'; module = 'twin-builder'; weight = 0 })
        (Get-ScoreComponentOf -Result $result -Dimension 'infraHealth' -Id 'twin-builder').included | Should -BeFalse
        $result.overall | Should -Be $base.overall
        @($result.reasons).Count | Should -Be 0
        $result.overallResult | Should -BeExactly 'pass'
    }

    It 'gives a recommended module of the stage score or respond no component and no reason, because those stages have no dimension' {
        $base = Invoke-ScoreV2
        $result = Invoke-ScoreV2 -Recommended @(@{ stage = 'score'; module = 'rto-collector' }, @{ stage = 'respond'; module = 'incident-notify' })
        $result.overall | Should -Be $base.overall
        @($result.reasons).Count | Should -Be 0
        foreach ($dimension in $result.dimensions) { @($dimension.components | Where-Object { $_.kind -ceq 'recommended' }).Count | Should -Be 0 }
    }

    It 'sorts a recommended component among the modules by stage order and then by module id' {
        $result = Invoke-ScoreV2 -Result (New-ScoreFourModuleResult) -Recommended @(@{ stage = 'integrity'; module = 'a-integrity' }, @{ stage = 'restore'; module = 'z-restore' }, @{ stage = 'restore'; module = 'a-restore' })
        (Get-ScoreComponentIdOf -Result $result -Dimension 'dataHealth') -join ',' | Should -BeExactly 'a-restore,restore-provider,z-restore,a-integrity'
        Get-ReasonText -Result $result | Should -BeExactly 'recommended-not-run:a-integrity,recommended-not-run:a-restore,recommended-not-run:z-restore'
    }

    It 'never raises the overall: a module that ran complete and is moved to the recommended list that did not run gives a lower number' {
        $ran = Invoke-ScoreV2
        $standard = Get-ScoreStandardResult
        $without = [System.Collections.Generic.List[object]]::new()
        foreach ($module in $standard) { if ($module.module.id -cne 'twin-builder') { $without.Add($module) } }
        $moved = Invoke-ScoreV2 -Result $without.ToArray() -Recommended @(@{ stage = 'deploy'; module = 'twin-builder' })
        $moved.infraHealth | Should -BeLessThan $ran.infraHealth
        $moved.overall | Should -BeLessThan $ran.overall
    }
}

Describe 'the corroboration modules.' {
    It 'lists the module <Id> of the stage score with its coverage state and the five finding counts, and changes no number, no component and no reason' -ForEach $script:CorroborationRow {
        $base = Invoke-ScoreV2
        $signal = New-ScoreModule -Stage 'score' -Id $Id -State 'partial' -Fraction 0.5 -Severity @('critical', 'critical', 'low', 'info')
        $result = Invoke-ScoreV2 -Result (Add-ScoreModuleResult -Result (Get-ScoreStandardResult) -Add @($signal))
        @($result.corroboration).Count | Should -Be 1
        $entry = $result.corroboration[0]
        $entry.module | Should -BeExactly $Id
        $entry.coverage | Should -BeExactly 'partial'
        ($entry.findingCounts.PSObject.Properties | ForEach-Object { "$($_.Name)=$($_.Value)" }) -join ',' | Should -BeExactly 'critical=2,high=0,medium=0,low=1,info=1'
        foreach ($name in @('overall', 'grade', 'pass', 'overallResult', 'dataHealth', 'infraHealth', 'recoveryHealth', 'securityHealth')) { $result.$name | Should -Be $base.$name -Because $name }
        Get-ReasonText -Result $result | Should -BeExactly (Get-ReasonText -Result $base)
        (ConvertTo-Json -InputObject $result.dimensions -Depth 8 -Compress) | Should -BeExactly (ConvertTo-Json -InputObject $base.dimensions -Depth 8 -Compress)
    }

    It 'lists the corroboration modules sorted by module id, ordinally, whatever the order of the input' {
        $signal = @(
            (New-ScoreModule -Stage 'score' -Id 'wara-benchmark')
            (New-ScoreModule -Stage 'score' -Id 'advisor-signal')
            (New-ScoreModule -Stage 'score' -Id 'secure-score-signal')
        )
        $result = Invoke-ScoreV2 -Result (Add-ScoreModuleResult -Result (Get-ScoreStandardResult) -Add $signal)
        ($result.corroboration | ForEach-Object { $_.module }) -join ',' | Should -BeExactly 'advisor-signal,secure-score-signal,wara-benchmark'
    }

    It 'never fails the drill and never gates: a gate-mode required corroboration module that is unavailable with a critical finding changes nothing' {
        $base = Invoke-ScoreV2
        $signal = New-ScoreModule -Stage 'score' -Id 'advisor-signal' -Mode 'gate' -Required $true -State 'unavailable' -Fraction 0.0 -Severity 'critical'
        $result = Invoke-ScoreV2 -Result (Add-ScoreModuleResult -Result (Get-ScoreStandardResult) -Add @($signal))
        $result.overall | Should -Be $base.overall
        $result.overallResult | Should -BeExactly 'pass'
        @($result.reasons).Count | Should -Be 0
        $result.corroboration[0].coverage | Should -BeExactly 'unavailable'
    }

    It 'needs no mode and no required flag of a corroboration module, and reads the id and not the class: a collector with another id is not listed' {
        $bare = @{ stage = 'score'; module = @{ id = 'wara-benchmark' }; coverage = @{ state = 'complete'; fraction = 1 }; findings = @() }
        $other = New-ScoreModule -Stage 'score' -Id 'metrics-collector'
        $result = Invoke-ScoreV2 -Result (Add-ScoreModuleResult -Result (Get-ScoreStandardResult) -Add @($bare, $other))
        ($result.corroboration | ForEach-Object { $_.module }) -join ',' | Should -BeExactly 'wara-benchmark'
    }

    It 'reads the id in the stage score only: the same id in the stage scan is a module of securityHealth, scored and not listed' {
        $signal = New-ScoreModule -Stage 'scan' -Id 'advisor-signal' -State 'partial' -Fraction 0.5
        $result = Invoke-ScoreV2 -Result (Add-ScoreModuleResult -Result (Get-ScoreStandardResult) -Add @($signal))
        @($result.corroboration).Count | Should -Be 0
        (Get-ScoreComponentOf -Result $result -Dimension 'securityHealth' -Id 'advisor-signal').coverage | Should -Be 0.5
        $result.reasons | Should -Contain 'incomplete:advisor-signal'
    }
}

Describe 'the self-reported scores.' {
    It 'never reads a scores object and lists the reason ignored once for each stage that has one, however many items of that stage have it' {
        $plain = Invoke-ScoreV2
        $std = Get-ScoreStandardResult
        foreach ($item in $std) {
            if ($item.stage -ceq 'scan' -or $item.stage -ceq 'restore') { $item['scores'] = @{ dataHealth = 0.0; infraHealth = 0.0; recoveryHealth = 0.0; securityHealth = 0.0 } }
        }
        $result = Invoke-ScoreV2 -Result $std
        foreach ($name in @('overall', 'grade', 'dataHealth', 'infraHealth', 'recoveryHealth', 'securityHealth')) { $result.$name | Should -Be $plain.$name -Because $name }
        Get-ReasonText -Result $result | Should -BeExactly 'ignored:self-reported-scores:restore,ignored:self-reported-scores:scan'
        $result.overallResult | Should -BeExactly 'pass'
    }

    It 'gives a legacy item (a stage and a scores object, no module data) no module: the only item of its dimension leaves an empty D' {
        $legacy = @{ stage = 'restore'; status = 'success'; scores = @{ dataHealth = 0.99 } }
        $result = Invoke-ScoreV2 -Result @($legacy, (New-ScoreModule -Stage 'protect' -Id 'protection-posture'), (New-ScoreModule -Stage 'functional' -Id 'functional-probes'), (New-ScoreModule -Stage 'scan' -Id 'malware-scan'))
        $result.dataHealth | Should -Be 0
        @(Get-ScoreComponentIdOf -Result $result -Dimension 'dataHealth').Count | Should -Be 0
        Get-ReasonText -Result $result | Should -BeExactly 'empty-dimension:dataHealth,ignored:self-reported-scores:restore'
    }

    It 'still scores a module that carries a scores object, from its coverage and findings' {
        $module = New-ScoreModule -Stage 'scan' -Id 'malware-scan' -Severity 'high'
        $module['scores'] = @{ securityHealth = 1.0 }
        $result = Invoke-ScoreV2 -Result (Add-ScoreModuleResult -Result @((New-ScoreModule -Stage 'restore' -Id 'restore-provider')) -Add @($module))
        $result.securityHealth | Should -Be 0.25
        $result.reasons | Should -Contain 'ignored:self-reported-scores:scan'
    }

    It 'counts a scan result (an engine id and no stage) as a module of the stage scan' {
        $c001 = @{ schemaVersion = '1.0'; engine = @{ id = 'threat-scan' }; mode = 'gate'; required = $false; coverage = @{ state = 'complete'; fraction = 1 }; findings = @(New-ScoreFinding -Severity 'medium') }
        $result = Invoke-ScoreV2 -Result @($c001)
        $component = Get-ScoreComponentOf -Result $result -Dimension 'securityHealth' -Id 'threat-scan'
        $component.stage | Should -BeExactly 'scan'
        $component.score | Should -Be 0.6
        $result.securityHealth | Should -Be 0.6
    }

    It 'reads the scores object of a stage score item as ignored too, and lists the stage score' {
        $item = @{ stage = 'score'; status = 'success'; scores = @{ overall = 100 } }
        $result = Invoke-ScoreV2 -Result (Add-ScoreModuleResult -Result (Get-ScoreStandardResult) -Add @($item))
        $result.reasons | Should -Contain 'ignored:self-reported-scores:score'
        $result.overall | Should -Be 100
    }
}

Describe 'the list of reasons.' {
    It 'keeps <Kept> of <Count> reasons and counts <Dropped> in one last entry' -ForEach $script:LimitRow {
        $result = Invoke-ScoreV2 -Result (Get-ManyPartialResult -Count $Count)
        $result.overall | Should -BeGreaterThan 70
        $reasons = @($result.reasons)
        $reasons.Count | Should -Be ($Kept + $(if ($Dropped -gt 0) { 1 } else { 0 }))
        $codes = @(1..$Count | ForEach-Object { 'incomplete:scan-{0:d2}' -f $_ })
        for ($position = 0; $position -lt $Kept; $position++) { $reasons[$position] | Should -BeExactly $codes[$position] }
        if ($Dropped -gt 0) { $reasons[$Kept] | Should -BeExactly "reasons-truncated:$Dropped" }
    }

    It 'sorts over the whole code and puts the entry that counts the rest last, even when kept codes sort after it' {
        $targets = @(1..8 | ForEach-Object { @{ workload = "w$_"; rto = '1m' } })
        $result = Invoke-ScoreV2 -Result (Get-ManyPartialResult -Count 20) -Target $targets -Weights @{ 'functional-probes' = 100 }
        $result.overall | Should -BeGreaterThan 70
        $codes = @(@(1..20 | ForEach-Object { 'incomplete:scan-{0:d2}' -f $_ }) + @(1..8 | ForEach-Object { "target-unknown:w${_}:rto:not-measured" }))
        $reasons = @($result.reasons)
        $reasons.Count | Should -Be 26
        for ($position = 0; $position -lt 25; $position++) { $reasons[$position] | Should -BeExactly $codes[$position] }
        $reasons[25] | Should -BeExactly 'reasons-truncated:3'
        $reasons[24] | Should -BeExactly 'target-unknown:w5:rto:not-measured' -Because 'a kept code sorts after reasons-truncated and the entry still comes last'
    }

    It 'sorts the reasons of every kind ordinally as whole strings, whatever the order in which they were found' {
        $result = Invoke-ScoreV2 -Result (New-ScoreFourModuleResult -Security @{ Mode = 'gate'; Required = $true; State = 'skipped'; Fraction = 0.0; Severity = 'critical' }) `
            -Target @(@{ workload = 'web'; rto = '30m' }) -Recommended @(@{ stage = 'deploy'; module = 'twin-builder' }) -Gates @('scan')
        $reasons = @($result.reasons)
        $sorted = [string[]]$reasons.Clone()
        [array]::Sort($sorted, [System.StringComparer]::Ordinal)
        ($reasons -join ',') | Should -BeExactly ($sorted -join ',')
        $reasons.Count | Should -BeGreaterThan 5
    }
}
