#Requires -Version 7.4

# ScoreV2: the properties of the score definition over 200 generated inputs each. The inputs come from a table of building blocks and a seeded
# System.Random (the seed of the program, 20261020), so a failure repeats; no property reads a clock or Get-Random. The generator knows the rules of the stage-descriptor contract (a required module is in
# gate mode), and about four in ten inputs are clean on purpose, so that the property of pass has passes to look at, and a clean input gets one defect in about two of three cases.

BeforeAll {
    . (Join-Path $PSScriptRoot 'ScoreV2TestSupport.ps1')
    $script:Import = Import-ScoreV2Module
    $script:Seed = 20261020
    $script:InputCount = 200
    $script:DimensionStage = @('restore', 'integrity', 'protect', 'deploy', 'functional', 'scan')
    $script:StageName = @('protect', 'deploy', 'restore', 'integrity', 'scan', 'functional', 'score', 'respond')
    $script:ReasonWord = @('not-measured', 'no-target', 'estimate', 'lower-bound', 'clock-order', 'invalid-target')
    $script:Forced = @('restore-provider', 'protection-posture', 'functional-probes', 'malware-scan')
    $script:GenModule = @(
        @{ Stage = 'restore'; Id = 'restore-provider' }
        @{ Stage = 'integrity'; Id = 'integrity-check' }
        @{ Stage = 'protect'; Id = 'protection-posture' }
        @{ Stage = 'deploy'; Id = 'twin-builder' }
        @{ Stage = 'functional'; Id = 'functional-probes' }
        @{ Stage = 'scan'; Id = 'malware-scan' }
        @{ Stage = 'scan'; Id = 'posture-scan' }
        @{ Stage = 'scan'; Id = 'threat-scan' }
        @{ Stage = 'respond'; Id = 'incident-notify' }
        @{ Stage = 'score'; Id = 'rto-collector' }
    )
    $script:StageDimension = @{ restore = 'dataHealth'; integrity = 'dataHealth'; protect = 'infraHealth'; deploy = 'infraHealth'; functional = 'recoveryHealth'; scan = 'securityHealth' }
    $script:DimensionName = @('dataHealth', 'infraHealth', 'recoveryHealth', 'securityHealth')

    # ---- the building blocks of the generator ----

    function Get-GenChoice {
        param([Parameter(Mandatory)][System.Random]$Random, [Parameter(Mandatory)][object[]]$Item)
        $Item[$Random.Next($Item.Count)]
    }

    function Test-GenChance {
        param([Parameter(Mandatory)][System.Random]$Random, [Parameter(Mandatory)][double]$Probability)
        $Random.NextDouble() -lt $Probability
    }

    function New-GenModule {
        # One module result: a mode, a required flag that the mode allows, a coverage and up to two findings. A clean module is complete (rarely not-applicable) and has no finding above low.
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
        param([Parameter(Mandatory)][System.Random]$Random, [Parameter(Mandatory)][hashtable]$Spec, [Parameter(Mandatory)][bool]$Clean)
        $mode = 'advisory'
        if (Test-GenChance -Random $Random -Probability 0.5) { $mode = 'gate' }
        $required = $false
        if ($mode -ceq 'gate') { $required = Test-GenChance -Random $Random -Probability 0.5 }
        $state = 'complete'
        $fraction = 1.0
        if ($Clean) {
            if (Test-GenChance -Random $Random -Probability 0.08) { $state = 'not-applicable'; $fraction = 0.0 }
        }
        else {
            $draw = $Random.NextDouble()
            if ($draw -ge 0.55 -and $draw -lt 0.70) { $state = 'partial'; $fraction = Get-GenChoice -Random $Random -Item @(0.0, 0.1, 0.25, 0.5, 0.75, 0.9, 1.0, [math]::Round($Random.NextDouble(), 4)) }
            elseif ($draw -ge 0.70 -and $draw -lt 0.80) { $state = 'skipped'; $fraction = 0.0 }
            elseif ($draw -ge 0.80 -and $draw -lt 0.90) { $state = 'unavailable'; $fraction = 0.0 }
            elseif ($draw -ge 0.90) { $state = 'not-applicable'; $fraction = 0.0 }
        }
        $pool = @('critical', 'high', 'medium', 'medium', 'low', 'low', 'info')
        if ($Clean) { $pool = @('low', 'info', 'info') }
        $number = Get-GenChoice -Random $Random -Item @(0, 0, 0, 1, 1, 2)
        $finding = [System.Collections.Generic.List[object]]::new()
        for ($position = 0; $position -lt $number; $position++) { $finding.Add(@{ id = "f-$position"; severity = (Get-GenChoice -Random $Random -Item $pool) }) }
        @{ stage = $Spec.Stage; module = @{ id = $Spec.Id }; mode = $mode; required = $required; coverage = @{ state = $state; fraction = $fraction }; findings = $finding.ToArray() }
    }

    function Add-GenDefect {
        # One defect in a clean input: an incomplete, skipped or unavailable module, a recommended module that did not run, an empty dimension, a gate-mode finding, a required module that
        # is not complete, an unknown or a missed target, or a failed stage gate.
        param([Parameter(Mandatory)][System.Random]$Random, [Parameter(Mandatory)][hashtable]$Argument)
        $ran = @($Argument.StageResults | Where-Object { $_.stage -cin $script:DimensionStage -and $_.coverage.state -ceq 'complete' })
        if ($ran.Count -eq 0) { return }
        $item = Get-GenChoice -Random $Random -Item $ran
        switch ($Random.Next(10)) {
            0 { $item.coverage = @{ state = 'partial'; fraction = 0.5 } }
            1 { $item.coverage = @{ state = 'skipped'; fraction = 0.0 } }
            2 { $item.coverage = @{ state = 'unavailable'; fraction = 0.0 } }
            3 {
                $have = @($Argument.StageResults | ForEach-Object { $_.module.id })
                $missing = @($script:GenModule | Where-Object { $_.Stage -cin $script:DimensionStage -and $_.Id -cnotin $have })
                if ($missing.Count -gt 0) {
                    $spec = Get-GenChoice -Random $Random -Item $missing
                    $Argument.Recommended = @($Argument.Recommended) + @(@{ stage = $spec.Stage; module = $spec.Id; weight = 1 })
                }
            }
            4 { $Argument.StageResults = @($Argument.StageResults | Where-Object { $_.stage -cne 'scan' }) }
            5 { $item.mode = 'gate'; $item.findings = @(@{ id = 'f-defect'; severity = 'high' }) }
            6 { $item.mode = 'gate'; $item.required = $true; $item.coverage = @{ state = 'skipped'; fraction = 0.0 } }
            7 { $Argument.Targets = @($Argument.Targets) + @(@{ workload = 'zzz'; rto = '30m' }) }
            8 {
                $row = @{ workload = 'zzz'; metric = 'rto'; verdict = 'missed' }
                $Argument.Targets = @($Argument.Targets) + @(@{ workload = 'zzz'; rto = '30m' })
                if ($null -eq $Argument.Measurements) { $Argument.Measurements = @{ comparison = @($row) } }
                else { $Argument.Measurements = @{ comparison = @(@($Argument.Measurements.comparison) + @($row)) } }
            }
            9 { $Argument.Gates = @($script:StageName[$Random.Next(8)]) }
        }
    }

    function New-GenInput {
        # The six arguments of Get-ScoreV2 for one input.
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
        param([Parameter(Mandatory)][System.Random]$Random)
        $clean = Test-GenChance -Random $Random -Probability 0.4
        $stageResult = [System.Collections.Generic.List[object]]::new()
        $recommended = [System.Collections.Generic.List[object]]::new()
        $weight = [ordered]@{}
        foreach ($spec in $script:GenModule) {
            $present = Test-GenChance -Random $Random -Probability 0.8
            if ($clean -and $spec.Id -cin $script:Forced) { $present = $true }
            if ($present) { $stageResult.Add((New-GenModule -Random $Random -Spec $spec -Clean $clean)) }
            elseif (-not $clean -and (Test-GenChance -Random $Random -Probability 0.5)) {
                $row = @{ stage = $spec.Stage; module = $spec.Id }
                if (Test-GenChance -Random $Random -Probability 0.5) { $row['weight'] = Get-GenChoice -Random $Random -Item @(0, 0.5, 1, 2, 3) }
                $recommended.Add($row)
            }
            if (Test-GenChance -Random $Random -Probability 0.4) {
                $pool = @(0, 0.5, 1, 2, 3, 4)
                if ($clean -and $spec.Id -cin $script:Forced) { $pool = @(0.5, 1, 2, 3, 4) }
                $weight[$spec.Id] = Get-GenChoice -Random $Random -Item $pool
            }
        }
        $target = [System.Collections.Generic.List[object]]::new()
        $pair = [System.Collections.Generic.List[object]]::new()
        foreach ($name in @('drill', 'web', 'api')) {
            if (-not (Test-GenChance -Random $Random -Probability 0.45)) { continue }
            $row = @{}
            if (-not ($name -ceq 'drill' -and (Test-GenChance -Random $Random -Probability 0.4))) { $row['workload'] = $name }
            foreach ($metric in @('rpo', 'rto')) {
                if (Test-GenChance -Random $Random -Probability 0.7) { $row[$metric] = '30m'; $pair.Add(@{ Workload = $name; Metric = $metric }) }
                elseif (Test-GenChance -Random $Random -Probability 0.3) { $row[$metric] = $null }
            }
            $target.Add($row)
        }
        $comparison = [System.Collections.Generic.List[object]]::new()
        foreach ($item in $pair) {
            if (-not $clean -and (Test-GenChance -Random $Random -Probability 0.15)) { continue }
            $verdict = 'met'
            if (-not $clean) { $verdict = Get-GenChoice -Random $Random -Item @('met', 'met', 'missed', 'unknown') }
            $row = @{ workload = $item.Workload; metric = $item.Metric; verdict = $verdict }
            if ($verdict -ceq 'unknown') { $row['reason'] = Get-GenChoice -Random $Random -Item $script:ReasonWord }
            $comparison.Add($row)
        }
        if (Test-GenChance -Random $Random -Probability 0.3) { $comparison.Add(@{ workload = 'db'; metric = 'rto'; verdict = 'missed' }) }
        $measurement = $null
        if ($clean -or -not (Test-GenChance -Random $Random -Probability 0.1)) { $measurement = @{ comparison = $comparison.ToArray() } }
        $gate = [System.Collections.Generic.List[string]]::new()
        if (-not $clean) { foreach ($name in $script:StageName) { if (Test-GenChance -Random $Random -Probability 0.04) { $gate.Add($name) } } }
        $argument = @{ StageResults = $stageResult.ToArray(); Measurements = $measurement; Targets = $target.ToArray(); Recommended = $recommended.ToArray(); Weights = $weight; Gates = $gate.ToArray() }
        if ($clean -and (Test-GenChance -Random $Random -Probability 0.65)) { Add-GenDefect -Random $Random -Argument $argument }
        $argument
    }

    function Copy-GenArgument {
        param([Parameter(Mandatory)][hashtable]$Argument)
        ConvertTo-ScoreShape -Value $Argument -Shape hashtable
    }

    function Get-GenVerdict {
        # The verdict of every (workload, metric) that a target row names with a value: the row of the comparison, or unknown when none names it.
        param([Parameter(Mandatory)][hashtable]$Argument)
        $known = @{}
        if ($null -ne $Argument.Measurements) { foreach ($row in $Argument.Measurements.comparison) { $known["$($row.workload)/$($row.metric)"] = $row.verdict } }
        $verdict = [System.Collections.Generic.List[string]]::new()
        foreach ($target in $Argument.Targets) {
            $workload = 'drill'
            if ($target.ContainsKey('workload') -and $null -ne $target['workload'] -and $target['workload'].Length -gt 0) { $workload = $target['workload'] }
            foreach ($metric in @('rpo', 'rto')) {
                if (-not ($target.ContainsKey($metric) -and $null -ne $target[$metric])) { continue }
                if ($known.ContainsKey("$workload/$metric")) { $verdict.Add($known["$workload/$metric"]) } else { $verdict.Add('unknown') }
            }
        }
        , $verdict.ToArray()
    }

    function Get-GenPassViolation {
        # What stands against the verdict pass in an input, read from the input and from the number of the result and not from the reasons: a module in D that is not complete, a recommended
        # module that did not run, a dimension with an empty D, a required gate-mode module that is not complete, a gate-mode high or critical finding, a target that is not met, a failed
        # stage gate and an overall below 70.
        param([Parameter(Mandatory)][hashtable]$Argument, [Parameter(Mandatory)]$Result)
        $violation = [System.Collections.Generic.List[string]]::new()
        $members = @{ dataHealth = 0; infraHealth = 0; recoveryHealth = 0; securityHealth = 0 }
        foreach ($item in $Argument.StageResults) {
            if ($item.stage -ceq 'score') { continue }
            $id = $item.module.id
            $state = $item.coverage.state
            $weight = 1.0
            if ($Argument.Weights.Contains($id)) { $weight = [double]$Argument.Weights[$id] }
            if ($script:StageDimension.ContainsKey($item.stage) -and $state -cne 'not-applicable' -and $weight -gt 0) {
                $members[$script:StageDimension[$item.stage]]++
                if ($state -cne 'complete') { $violation.Add("incomplete $id") }
            }
            if ($item.mode -ceq 'gate') {
                if ($item.required -and $state -cin @('partial', 'skipped', 'unavailable')) { $violation.Add("required-incomplete $id") }
                if (@($item.findings | Where-Object { $_.severity -ceq 'high' -or $_.severity -ceq 'critical' }).Count -gt 0) { $violation.Add("gate-finding $id") }
            }
        }
        foreach ($row in $Argument.Recommended) {
            if (-not $script:StageDimension.ContainsKey($row.stage)) { continue }
            $weight = 1.0
            if ($row.ContainsKey('weight')) { $weight = [double]$row.weight } elseif ($Argument.Weights.Contains($row.module)) { $weight = [double]$Argument.Weights[$row.module] }
            if ($weight -gt 0) { $members[$script:StageDimension[$row.stage]]++; $violation.Add("recommended-not-run $($row.module)") }
        }
        foreach ($verdict in (Get-GenVerdict -Argument $Argument)) {
            $members['recoveryHealth']++
            if ($verdict -cne 'met') { $violation.Add("target $verdict") }
        }
        foreach ($name in $script:DimensionName) { if ($members[$name] -eq 0) { $violation.Add("empty $name") } }
        if (@($Argument.Gates).Count -gt 0) { $violation.Add('stage gate') }
        if ($Result.overall -lt 70) { $violation.Add('below 70') }
        , $violation.ToArray()
    }

    function Get-GenDimension {
        param([Parameter(Mandatory)]$Result)
        @{ dataHealth = $Result.dataHealth; infraHealth = $Result.infraHealth; recoveryHealth = $Result.recoveryHealth; securityHealth = $Result.securityHealth }
    }

    function ConvertTo-GenText {
        param([Parameter(Mandatory)]$Value)
        ConvertTo-Json -InputObject $Value -Depth 30 -Compress
    }

    # The inputs and their results, once for every property: the same inputs serve the six properties and each property builds its own variant of an input.
    $script:Random = [System.Random]::new($script:Seed)
    $script:Case = [System.Collections.Generic.List[object]]::new()
    for ($position = 1; $position -le $script:InputCount; $position++) {
        $argument = New-GenInput -Random $script:Random
        $script:Case.Add(@{ Index = $position; Argument = $argument; Base = (Get-ScoreV2 @argument) })
    }
}

AfterAll { Remove-ScoreV2Module -State $script:Import }

Describe 'the generator.' {
    It 'gives the same 200 inputs for the same seed, and covers every verdict and every kind of defect often enough for the properties to mean something' {
        $again = [System.Random]::new($script:Seed)
        $first = New-GenInput -Random $again
        (ConvertTo-GenText -Value $first) | Should -BeExactly (ConvertTo-GenText -Value $script:Case[0].Argument)
        $script:Case.Count | Should -Be 200
        foreach ($word in @('pass', 'partial', 'fail')) { @($script:Case | Where-Object { $_.Base.overallResult -ceq $word }).Count | Should -BeGreaterOrEqual 15 -Because "the verdict $word" }
        $missed = @($script:Case | Where-Object { (Get-GenVerdict -Argument $_.Argument) -ccontains 'missed' }).Count
        $unknown = @($script:Case | Where-Object { (Get-GenVerdict -Argument $_.Argument) -ccontains 'unknown' }).Count
        $missed | Should -BeGreaterOrEqual 15
        $unknown | Should -BeGreaterOrEqual 15
        @($script:Case | Where-Object { @($_.Base.caps).Count -gt 0 -and $_.Base.caps[0].applied }).Count | Should -BeGreaterOrEqual 5 -Because 'some inputs are capped'
        @($script:Case | Where-Object { $_.Argument.Recommended.Count -gt 0 }).Count | Should -BeGreaterOrEqual 15
        @($script:Case | Where-Object { $_.Argument.Gates.Count -gt 0 }).Count | Should -BeGreaterOrEqual 5
    }

    It 'gives a result that validates against score-v2-result.schema.json and never says error, for every input' {
        $schema = Get-ScoreV2SchemaText
        $failed = [System.Collections.Generic.List[string]]::new()
        foreach ($case in $script:Case) {
            if ($case.Base.overallResult -cnotin @('pass', 'partial', 'fail')) { $failed.Add("input $($case.Index): the verdict $($case.Base.overallResult)") }
            if (-not (Test-ScoreDocument -Json (ConvertTo-GenText -Value $case.Base) -SchemaText $schema)) { $failed.Add("input $($case.Index): the schema refuses the result") }
        }
        $failed.Count | Should -Be 0 -Because (($failed | Select-Object -First 5) -join '; ')
    }
}

Describe 'P1: nothing that a module does not do ever raises a dimension or the overall.' {
    It 'never raises a dimension or the overall when a module that ran moves to the recommended modules that did not run' {
        $failed = [System.Collections.Generic.List[string]]::new()
        $applied = 0
        $draw = [System.Random]::new($script:Seed + 1)
        foreach ($case in $script:Case) {
            $copy = Copy-GenArgument -Argument $case.Argument
            $candidate = @($copy.StageResults | Where-Object { $_.stage -cin $script:DimensionStage })
            if ($candidate.Count -eq 0) { continue }
            $item = Get-GenChoice -Random $draw -Item $candidate
            $weight = 1.0
            if ($copy.Weights.Contains($item.module.id)) { $weight = [double]$copy.Weights[$item.module.id] }
            $copy.StageResults = @($copy.StageResults | Where-Object { $_.module.id -cne $item.module.id })
            $copy.Recommended = @($copy.Recommended) + @(@{ stage = $item.stage; module = $item.module.id; weight = $weight })
            $after = Get-ScoreV2 @copy
            $applied++
            foreach ($name in $script:DimensionName) { if ($after.$name -gt $case.Base.$name) { $failed.Add("input $($case.Index): $name rose from $($case.Base.$name) to $($after.$name)") } }
            if ($after.overall -gt $case.Base.overall) { $failed.Add("input $($case.Index): the overall rose from $($case.Base.overall) to $($after.overall)") }
        }
        $applied | Should -BeGreaterOrEqual 190
        $failed.Count | Should -Be 0 -Because (($failed | Select-Object -First 5) -join '; ')
    }

    It 'never raises a dimension or the overall when the coverage of a module goes down: to skipped, or to a smaller fraction' {
        $failed = [System.Collections.Generic.List[string]]::new()
        $applied = 0
        $draw = [System.Random]::new($script:Seed + 2)
        foreach ($case in $script:Case) {
            $copy = Copy-GenArgument -Argument $case.Argument
            $candidate = @($copy.StageResults | Where-Object { $_.stage -cin $script:DimensionStage -and $_.coverage.state -cnotin @('skipped', 'unavailable') })
            if ($candidate.Count -eq 0) { continue }
            $item = Get-GenChoice -Random $draw -Item $candidate
            if ($item.coverage.state -ceq 'complete' -and (Test-GenChance -Random $draw -Probability 0.5)) { $item.coverage = @{ state = 'partial'; fraction = [math]::Round($draw.NextDouble() * 0.99, 4) } }
            elseif ($item.coverage.state -ceq 'partial' -and (Test-GenChance -Random $draw -Probability 0.5)) { $item.coverage = @{ state = 'partial'; fraction = [math]::Round([double]$item.coverage.fraction * $draw.NextDouble(), 4) } }
            else { $item.coverage = @{ state = 'skipped'; fraction = 0.0 } }
            $after = Get-ScoreV2 @copy
            $applied++
            foreach ($name in $script:DimensionName) { if ($after.$name -gt $case.Base.$name) { $failed.Add("input $($case.Index): $name rose from $($case.Base.$name) to $($after.$name)") } }
            if ($after.overall -gt $case.Base.overall) { $failed.Add("input $($case.Index): the overall rose from $($case.Base.overall) to $($after.overall)") }
        }
        $applied | Should -BeGreaterOrEqual 190
        $failed.Count | Should -Be 0 -Because (($failed | Select-Object -First 5) -join '; ')
    }
}

Describe 'P2: pass means that nothing stands against it.' {
    It 'says pass only when every module in D is complete, every required module is complete, no gate-mode module has a high or critical finding, every targeted verdict is met, no gate failed, no dimension is empty and the overall is at least 70' {
        $failed = [System.Collections.Generic.List[string]]::new()
        $passes = 0
        foreach ($case in $script:Case) {
            if ($case.Base.overallResult -cne 'pass') { continue }
            $passes++
            $violation = Get-GenPassViolation -Argument $case.Argument -Result $case.Base
            if ($violation.Count -gt 0) { $failed.Add("input $($case.Index): $($violation -join ', ')") }
        }
        $passes | Should -BeGreaterOrEqual 15 -Because 'the generator makes clean inputs on purpose'
        $failed.Count | Should -Be 0 -Because (($failed | Select-Object -First 5) -join '; ')
    }

    It 'says pass for every input that has no defect: all in D complete, no finding that gates, every target met, no failed gate, no empty dimension and an overall of at least 70' {
        $mistaken = [System.Collections.Generic.List[string]]::new()
        $clean = 0
        foreach ($case in $script:Case) {
            $violation = Get-GenPassViolation -Argument $case.Argument -Result $case.Base
            if ($violation.Count -gt 0) { continue }
            $clean++
            if ($case.Base.overallResult -cne 'pass') { $mistaken.Add("input $($case.Index): $($case.Base.overallResult) with no defect, reasons $($case.Base.reasons -join ', ')") }
        }
        $clean | Should -BeGreaterOrEqual 15
        $mistaken.Count | Should -Be 0 -Because (($mistaken | Select-Object -First 5) -join '; ')
    }
}

Describe 'P3: a module of the score 1 and the coverage 1 never lowers its dimension.' {
    It 'never lowers a dimension or the overall when a complete module with no finding is added, whatever its weight' {
        $failed = [System.Collections.Generic.List[string]]::new()
        $draw = [System.Random]::new($script:Seed + 3)
        foreach ($case in $script:Case) {
            $copy = Copy-GenArgument -Argument $case.Argument
            $stage = Get-GenChoice -Random $draw -Item $script:DimensionStage
            $id = "extra-$($case.Index)"
            $copy.StageResults = @($copy.StageResults) + @(@{ stage = $stage; module = @{ id = $id }; mode = 'advisory'; required = $false; coverage = @{ state = 'complete'; fraction = 1 }; findings = @() })
            $weight = Get-GenChoice -Random $draw -Item @(0, 0.5, 1, 2, 3, 100)
            if ($weight -ne 1) { $copy.Weights[$id] = $weight }
            $after = Get-ScoreV2 @copy
            foreach ($name in $script:DimensionName) { if ($after.$name -lt $case.Base.$name) { $failed.Add("input $($case.Index): $name fell from $($case.Base.$name) to $($after.$name) with the weight $weight in $stage") } }
            if ($after.overall -lt $case.Base.overall) { $failed.Add("input $($case.Index): the overall fell from $($case.Base.overall) to $($after.overall)") }
        }
        $failed.Count | Should -Be 0 -Because (($failed | Select-Object -First 5) -join '; ')
    }
}

Describe 'P4: the same input in any order gives the same result.' {
    It 'gives the same result when every array and the key order of every record are shuffled' {
        $failed = [System.Collections.Generic.List[string]]::new()
        $draw = [System.Random]::new($script:Seed + 4)
        foreach ($case in $script:Case) {
            $shuffled = ConvertTo-ScoreShuffledCopy -Value $case.Argument -Random $draw
            $after = Get-ScoreV2 @shuffled
            if ((ConvertTo-GenText -Value $after) -cne (ConvertTo-GenText -Value $case.Base)) { $failed.Add("input $($case.Index)") }
        }
        $failed.Count | Should -Be 0 -Because (($failed | Select-Object -First 5) -join '; ')
    }
}

Describe 'P5: a corroboration module changes no number and no verdict.' {
    It 'changes nothing but the corroboration list when corroboration modules of any state, mode and finding are added, with other modules of the stage score that are not read' {
        $failed = [System.Collections.Generic.List[string]]::new()
        $draw = [System.Random]::new($script:Seed + 5)
        $listed = 0
        foreach ($case in $script:Case) {
            $copy = Copy-GenArgument -Argument $case.Argument
            $expected = [System.Collections.Generic.List[object]]::new()
            foreach ($id in @('advisor-signal', 'secure-score-signal', 'wara-benchmark')) {
                if (-not (Test-GenChance -Random $draw -Probability 0.6)) { continue }
                $item = New-GenModule -Random $draw -Spec @{ Stage = 'score'; Id = $id } -Clean $false
                $copy.StageResults = @($copy.StageResults) + @($item)
                $count = [ordered]@{ critical = 0; high = 0; medium = 0; low = 0; info = 0 }
                foreach ($finding in $item.findings) { $count[$finding.severity]++ }
                $expected.Add([ordered]@{ module = $id; coverage = $item.coverage.state; findingCounts = $count })
            }
            foreach ($id in @('rpo-collector', 'metrics-collector', 'wara-collector')) {
                if (Test-GenChance -Random $draw -Probability 0.5) { $copy.StageResults = @($copy.StageResults) + @(New-GenModule -Random $draw -Spec @{ Stage = 'score'; Id = $id } -Clean $false) }
            }
            $listed += $expected.Count
            $after = ConvertTo-ScoreTree -InputObject (Get-ScoreV2 @copy)
            $before = ConvertTo-ScoreTree -InputObject $case.Base
            $actualList = $after['corroboration']
            [void]$after.Remove('corroboration')
            [void]$before.Remove('corroboration')
            foreach ($line in @(Compare-ScoreTree -Expected $before -Actual $after)) { $failed.Add("input $($case.Index): $line") }
            foreach ($line in @(Compare-ScoreTree -Expected (ConvertTo-ScoreTree -InputObject $expected.ToArray()) -Actual $actualList)) { $failed.Add("input $($case.Index) corroboration: $line") }
        }
        $listed | Should -BeGreaterThan 100
        $failed.Count | Should -Be 0 -Because (($failed | Select-Object -First 5) -join '; ')
    }
}

Describe 'P6: a missed verdict is never pass and always caps recoveryHealth, and an unknown one is never pass.' {
    It 'says fail and caps recoveryHealth at 0.5 when a targeted verdict is missed, writes a cap entry only then, and never says pass when one is unknown' {
        $failed = [System.Collections.Generic.List[string]]::new()
        $missedCount = 0
        $unknownCount = 0
        foreach ($case in $script:Case) {
            $verdict = Get-GenVerdict -Argument $case.Argument
            $result = $case.Base
            if ($verdict -ccontains 'missed') {
                $missedCount++
                if ($result.overallResult -cne 'fail') { $failed.Add("input $($case.Index): missed and $($result.overallResult)") }
                if ($result.recoveryHealth -gt 0.5) { $failed.Add("input $($case.Index): missed and recoveryHealth $($result.recoveryHealth)") }
                if (@($result.caps).Count -ne 1) { $failed.Add("input $($case.Index): missed and $(@($result.caps).Count) cap entries") }
                elseif ($result.caps[0].applied -and $result.recoveryHealth -ne 0.5) { $failed.Add("input $($case.Index): applied and recoveryHealth $($result.recoveryHealth)") }
            }
            elseif (@($result.caps).Count -ne 0) { $failed.Add("input $($case.Index): a cap entry with no missed verdict") }
            if ($verdict -ccontains 'unknown') {
                $unknownCount++
                if ($result.overallResult -ceq 'pass') { $failed.Add("input $($case.Index): unknown and pass") }
            }
        }
        $missedCount | Should -BeGreaterOrEqual 15
        $unknownCount | Should -BeGreaterOrEqual 15
        $failed.Count | Should -Be 0 -Because (($failed | Select-Object -First 5) -join '; ')
    }

    It 'counts only the verdicts that a target asks for: a missed row that no target names changes nothing' {
        $base = Invoke-ScoreV2 -Target @(@{ workload = 'web'; rto = '30m' }) -Measurement (New-ScoreMeasurement -Row @((New-ScoreComparisonRow -Workload 'web' -Metric 'rto' -Verdict 'met')))
        $extra = Invoke-ScoreV2 -Target @(@{ workload = 'web'; rto = '30m' }) -Measurement (New-ScoreMeasurement -Row @((New-ScoreComparisonRow -Workload 'db' -Metric 'rto' -Verdict 'missed'), (New-ScoreComparisonRow -Workload 'web' -Metric 'rto' -Verdict 'met')))
        (ConvertTo-GenText -Value $extra) | Should -BeExactly (ConvertTo-GenText -Value $base)
        @($extra.caps).Count | Should -Be 0
        $extra.overallResult | Should -BeExactly 'pass'
    }
}

Describe 'the overall is the formula of Get-ConfidenceScore over the four dimension values.' {
    BeforeAll {
        $script:LegacyBefore = @(Get-Module -All -Name 'ConfidenceScore' | ForEach-Object { $_.Path })
        Import-Module -Name (Join-Path (Get-ScoreRepoRoot) 'src' 'scripts' 'dr-pipeline' 'lib' 'ConfidenceScore.psm1') -ErrorAction Stop
    }

    AfterAll { if ($script:LegacyBefore.Count -eq 0) { Remove-Module -Name 'ConfidenceScore' -Force -ErrorAction SilentlyContinue } }

    It 'gives the overall, the grade and the pass flag that Get-ConfidenceScore gives for the four values of the result, for every input' {
        $failed = [System.Collections.Generic.List[string]]::new()
        foreach ($case in $script:Case) {
            $legacy = Get-ConfidenceScore -Dimensions (Get-GenDimension -Result $case.Base)
            if ($case.Base.overall -ne $legacy.overall) { $failed.Add("input $($case.Index): overall $($case.Base.overall) and $($legacy.overall)") }
            if ($case.Base.grade -cne $legacy.grade) { $failed.Add("input $($case.Index): grade $($case.Base.grade) and $($legacy.grade)") }
            if ($case.Base.pass -ne $legacy.pass) { $failed.Add("input $($case.Index): pass $($case.Base.pass) and $($legacy.pass)") }
        }
        $failed.Count | Should -Be 0 -Because (($failed | Select-Object -First 5) -join '; ')
    }

    It 'keeps pass as the legacy meaning: the overall is at least 70, whatever the verdict says' {
        $failed = @($script:Case | Where-Object { $_.Base.pass -ne ($_.Base.overall -ge 70) } | ForEach-Object { "input $($_.Index)" })
        $failed.Count | Should -Be 0
        @($script:Case | Where-Object { $_.Base.pass -and $_.Base.overallResult -cne 'pass' }).Count | Should -BeGreaterThan 10 -Because 'a drill can have the legacy pass and a verdict that is not pass'
    }
}

Describe 'the gate rules are the rules of Get-StageGateOutcome, said once.' {
    BeforeAll {
        # The orchestrator is loaded in a runspace of its own. Loaded in this session it would add its modules to the table, and removing it afterwards takes away the ScanJson that
        # ScanEngine.Common holds (a module that another module holds is orphaned: the leak the module-table check of the repository names).
        $script:GateShell = [powershell]::Create()
        [void]$script:GateShell.AddScript({ param($Path) Import-Module -Name $Path -ErrorAction Stop }).AddArgument((Join-Path (Get-ScoreRepoRoot) 'src' 'scripts' 'dr-pipeline' 'lib' 'StageOrchestrator.psm1'))
        [void]$script:GateShell.Invoke()
        if ($script:GateShell.HadErrors) { throw "The orchestrator did not load in its runspace: $(@($script:GateShell.Streams.Error)[0])" }
    }

    AfterAll { $script:GateShell.Dispose() }

    It 'gives the gate-finding and required-incomplete codes that Get-StageGateOutcome gives over the same results, the results of the stage score left out, for every input' {
        $failed = [System.Collections.Generic.List[string]]::new()
        $withGate = 0
        foreach ($case in $script:Case) {
            $ruled = @($case.Argument.StageResults | Where-Object { $_.stage -cne 'score' })
            $script:GateShell.Streams.ClearStreams()
            [void]$script:GateShell.Commands.Clear()
            [void]$script:GateShell.AddCommand('Get-StageGateOutcome').AddParameter('Result', $ruled)
            $outcome = @($script:GateShell.Invoke())
            if ($script:GateShell.HadErrors -or $outcome.Count -ne 1) { throw "Get-StageGateOutcome failed for input $($case.Index): $(@($script:GateShell.Streams.Error)[0])" }
            $expected = [string[]]@($outcome[0].reasons)
            [array]::Sort($expected, [System.StringComparer]::Ordinal)
            $actual = [string[]]@($case.Base.reasons | Where-Object { $_ -clike 'gate-finding:*' -or $_ -clike 'required-incomplete:*' })
            [array]::Sort($actual, [System.StringComparer]::Ordinal)
            if ($expected.Count -gt 0) { $withGate++ }
            if (($expected -join ',') -cne ($actual -join ',')) { $failed.Add("input $($case.Index): the gate says [$($expected -join ',')] and the score says [$($actual -join ',')]") }
        }
        $withGate | Should -BeGreaterOrEqual 40 -Because 'the generator gives the gate rules something to say'
        $failed.Count | Should -Be 0 -Because (($failed | Select-Object -First 3) -join '; ')
    }
}
