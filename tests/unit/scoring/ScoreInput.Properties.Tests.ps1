#Requires -Version 7.4
#Requires -Modules Pester

<#
.SYNOPSIS
    Get-ScoreV2Input: the properties that hold for every input (seed 20261020).

.DESCRIPTION
    Inputs are generated from a seeded System.Random (the seed of the program, 20261020), so that a failure repeats; no property reads a clock or Get-Random. Four properties:
    the output does not depend on the order of the input (every list and every dictionary is shuffled), the builder changes nothing in its input, the invariants of Recommended, Weights and
    Gates hold for every output, and, through the real Get-ScoreV2, listing one more module in Recommended never raises a dimension or the overall (the property of the plan). Each
    comparison has a control that proves that it can fail.
#>

BeforeAll {
    . (Join-Path $PSScriptRoot 'ScoreInputTestSupport.ps1')
    . (Join-Path $PSScriptRoot 'ScoreV2TestSupport.ps1')
    $script:Import = Import-ScoreInputModule
    $script:EngineImport = Import-ScoreV2Module
    $script:Seed = 20261020
    $script:Iterations = 60

    $script:ScoredStage = @('protect', 'deploy', 'restore', 'integrity', 'scan', 'functional')
    $script:StageIndex = @{ protect = 0; deploy = 1; restore = 2; integrity = 3; scan = 4; functional = 5; score = 6 }

    function Get-Pick {
        param([Parameter(Mandatory)][System.Random]$Random, [Parameter(Mandatory)][object[]]$Item)
        $Item[$Random.Next($Item.Count)]
    }
    function Get-RandomWorld {
        # A made-up run: the descriptors, the records, the profile rows, the pool and the CELL type, with unique module ids and results that the engine accepts.
        param([Parameter(Mandatory)][System.Random]$Random)
        $cellType = Get-Pick -Random $Random -Item $script:ScoreInputCellTypes
        $catalog = [System.Collections.Generic.List[object]]::new()
        $row = [System.Collections.Generic.List[object]]::new()
        $record = [System.Collections.Generic.List[object]]::new()
        $descriptorCount = 5 + $Random.Next(6)
        $moduleStage = @{}
        for ($number = 0; $number -lt $descriptorCount; $number++) {
            $stage = Get-Pick -Random $Random -Item $script:ScoredStage
            $id = "m$number-$stage"
            $weight = Get-Pick -Random $Random -Item @(0, 1, 1, 2, 3, 0.5)
            $class = Get-Pick -Random $Random -Item @('metrics-collector', 'restore-provider', 'posture', 'malware')
            $recommendedFor = if ($Random.Next(2) -eq 0) { @($cellType) } else { @() }
            $catalog.Add((Get-ScoreInputDescriptor -Id $id -Stage $stage -Class $class -Weight $weight -RecommendedFor $recommendedFor))
            $moduleStage[$id] = $stage
            $row.Add((Get-ScoreInputRow -Id $id -Stage $stage -Enabled ($Random.Next(2) -eq 0) -Weight $weight -Class $class))
        }
        $ids = [string[]]@($moduleStage.Keys)
        [array]::Sort($ids, [System.StringComparer]::Ordinal)
        foreach ($stage in $script:ScoredStage) {
            if ($Random.Next(4) -eq 0) { continue }
            $results = [System.Collections.Generic.List[object]]::new()
            foreach ($id in $ids) {
                if ($moduleStage[$id] -cne $stage -or $Random.Next(3) -eq 0) { continue }
                $state = Get-Pick -Random $Random -Item @('complete', 'complete', 'partial', 'skipped', 'unavailable')
                $choice = Get-Pick -Random $Random -Item @('none', 'none', 'info', 'low', 'medium', 'high')
                $severity = [string[]]@(if ($choice -cne 'none') { $choice })
                $results.Add((New-ScoreModule -Stage $stage -Id $id -State $state -Fraction ($Random.Next(1, 10) / 10.0) -Severity $severity))
            }
            $gateChoice = Get-Pick -Random $Random -Item @('none', 'passed', 'passed', 'failed')
            $entry = if ($gateChoice -ceq 'none') { Get-ScoreInputRecordEntry -Stage $stage -ModuleResult @($results) } else { Get-ScoreInputRecordEntry -Stage $stage -ModuleResult @($results) -GateOutcome $gateChoice }
            $record.Add($entry)
        }
        $pool = $null
        if ($Random.Next(2) -eq 0) { $pool = Get-ScoreInputPool -Result @((New-ScoreModule -Stage 'score' -Id 'rto-collector'), (New-ScoreModule -Stage 'score' -Id 'rpo-collector')) -GateOutcome (Get-Pick -Random $Random -Item @('passed', 'failed')) }
        [pscustomobject]@{ Record = $record.ToArray(); Pool = $pool; Row = $row.ToArray(); Catalog = $catalog.ToArray(); CellType = $cellType; Stage = $moduleStage }
    }
    function Invoke-Builder {
        param([Parameter(Mandatory)][pscustomobject]$World)
        Get-ScoreV2Input -Records $World.Record -PoolResult $World.Pool -Profile $World.Row -Catalog $World.Catalog -CellType $World.CellType
    }
    function Test-ScoreRise {
        # Whether any dimension or the overall of the second result is higher than the first.
        param([Parameter(Mandatory)]$First, [Parameter(Mandatory)]$Second)
        foreach ($name in 'dataHealth', 'infraHealth', 'recoveryHealth', 'securityHealth', 'overall') { if ($Second.$name -gt $First.$name) { return $true } }
        $false
    }
}

AfterAll {
    Remove-ScoreV2Module -State $script:EngineImport
    Remove-ScoreInputModule -State $script:Import
}

Describe 'the generator and the comparisons can fail' {
    It 'is repeatable: the same seed gives the same world' {
        $first = ConvertTo-ScoreInputText -Value (Get-RandomWorld -Random ([System.Random]::new($script:Seed)))
        $second = ConvertTo-ScoreInputText -Value (Get-RandomWorld -Random ([System.Random]::new($script:Seed)))
        $second | Should -BeExactly $first
        (ConvertTo-ScoreInputText -Value (Get-RandomWorld -Random ([System.Random]::new($script:Seed + 1)))) | Should -Not -BeExactly $first
    }

    It 'makes worlds that the engine accepts and that are not all alike' {
        $random = [System.Random]::new($script:Seed)
        $states = [System.Collections.Generic.HashSet[string]]::new()
        foreach ($count in 1..$script:Iterations) {
            $built = Invoke-Builder -World (Get-RandomWorld -Random $random)
            [void](Get-ScoreV2 -StageResults $built.StageResults -Measurements $null -Targets @() -Recommended $built.Recommended -Weights $built.Weights -Gates $built.Gates)
            [void]$states.Add(('{0}|{1}|{2}' -f $built.StageResults.Count, $built.Recommended.Count, @($built.Gates).Count))
        }
        $states.Count | Should -BeGreaterThan 10
    }

    It 'finds a rise: a module that is added as a complete result with score 1 raises a dimension that was low, and the comparison says so' {
        $low = Invoke-ScoreV2 -Result @((New-ScoreModule -Stage 'scan' -Id 'low-scan' -Severity @('high')))
        $high = Invoke-ScoreV2 -Result @((New-ScoreModule -Stage 'scan' -Id 'low-scan' -Severity @('high')), (New-ScoreModule -Stage 'scan' -Id 'good-scan'))
        Test-ScoreRise -First $low -Second $high | Should -BeTrue
        Test-ScoreRise -First $high -Second $low | Should -BeFalse
        Test-ScoreRise -First $low -Second $low | Should -BeFalse
    }
}

Describe 'the order of the input never decides (seed 20261020)' {
    It 'gives the same output for an input in another order: every list and every dictionary shuffled' {
        $random = [System.Random]::new($script:Seed)
        $shuffle = [System.Random]::new($script:Seed + 11)
        foreach ($count in 1..$script:Iterations) {
            $world = Get-RandomWorld -Random $random
            $expected = ConvertTo-ScoreInputText -Value (Invoke-Builder -World $world) -Sorted
            $shuffledRecord = ConvertTo-ScoreShuffledCopy -Value $world.Record -Random $shuffle
            $shuffledPool = ConvertTo-ScoreShuffledCopy -Value $world.Pool -Random $shuffle
            $shuffledRow = ConvertTo-ScoreShuffledCopy -Value $world.Row -Random $shuffle
            $shuffledCatalog = ConvertTo-ScoreShuffledCopy -Value $world.Catalog -Random $shuffle
            $other = [pscustomobject]@{ Record = $shuffledRecord; Pool = $shuffledPool; Row = $shuffledRow; Catalog = $shuffledCatalog; CellType = $world.CellType }
            (ConvertTo-ScoreInputText -Value (Invoke-Builder -World $other) -Sorted) | Should -BeExactly $expected -Because "world $count"
        }
    }

    It 'changes nothing in its input' {
        $random = [System.Random]::new($script:Seed + 2)
        foreach ($count in 1..$script:Iterations) {
            $world = Get-RandomWorld -Random $random
            $before = ConvertTo-ScoreInputText -Value @($world.Record, $world.Pool, $world.Row, $world.Catalog)
            [void](Invoke-Builder -World $world)
            (ConvertTo-ScoreInputText -Value @($world.Record, $world.Pool, $world.Row, $world.Catalog)) | Should -BeExactly $before -Because "world $count"
        }
    }
}

Describe 'the invariants of the four members hold for every input (seed 20261020)' {
    It 'keeps Recommended disjoint from the results, unique, sorted, above weight 0, never a provider and inside R or E' {
        $random = [System.Random]::new($script:Seed + 3)
        foreach ($count in 1..$script:Iterations) {
            $world = Get-RandomWorld -Random $random
            $built = Invoke-Builder -World $world
            $ran = @($built.StageResults | ForEach-Object { if ($_ -is [System.Collections.IDictionary] -and $_.Contains('module')) { $_['module']['id'] } })
            $listed = @($built.Recommended | ForEach-Object { $_.module })
            @($listed | Where-Object { $_ -cin $ran }).Count | Should -Be 0 -Because "world $count lists a module that ran"
            @($listed | Select-Object -Unique).Count | Should -Be $listed.Count
            foreach ($entry in $built.Recommended) {
                $entry.weight | Should -BeGreaterThan 0
                $descriptor = @($world.Catalog | Where-Object { $_['id'] -ceq $entry.module })[0]
                $descriptor['class'] | Should -Not -BeExactly 'restore-provider'
                $entry.stage | Should -BeExactly $world.Stage[$entry.module]
                $recommended = [bool]$descriptor['defaults']['byCellType'][$world.CellType]['enabled']
                $enabled = [bool]@($world.Row | Where-Object { $_['id'] -ceq $entry.module })[0]['enabled']
                ($recommended -or $enabled) | Should -BeTrue -Because "$($entry.module) is in neither R nor E"
            }
            $keys = @($built.Recommended | ForEach-Object { '{0:D2}/{1}' -f $script:StageIndex[$_.stage], $_.module })
            $sorted = [string[]]@($keys)
            [array]::Sort($sorted, [System.StringComparer]::Ordinal)
            ($keys -join '|') | Should -BeExactly ($sorted -join '|')
        }
    }

    It 'lists in Recommended every module of R or E that did not run, has a weight and is no provider (nothing is left out)' {
        $random = [System.Random]::new($script:Seed + 4)
        foreach ($count in 1..$script:Iterations) {
            $world = Get-RandomWorld -Random $random
            $built = Invoke-Builder -World $world
            $ran = @($built.StageResults | ForEach-Object { if ($_ -is [System.Collections.IDictionary] -and $_.Contains('module')) { $_['module']['id'] } })
            $expected = foreach ($descriptor in $world.Catalog) {
                $id = $descriptor['id']
                if ($id -cin $ran -or $descriptor['class'] -ceq 'restore-provider' -or [double]$descriptor['weight'] -le 0) { continue }
                $recommended = [bool]$descriptor['defaults']['byCellType'][$world.CellType]['enabled']
                $enabled = [bool]@($world.Row | Where-Object { $_['id'] -ceq $id })[0]['enabled']
                if ($recommended -or $enabled) { $id }
            }
            @($built.Recommended | ForEach-Object { $_.module } | Sort-Object) | Should -Be @($expected | Sort-Object) -Because "world $count"
        }
    }

    It 'gives Weights the id of every descriptor in the ordinal order, and Gates sorted and distinct, from the stages that failed' {
        $random = [System.Random]::new($script:Seed + 5)
        foreach ($count in 1..$script:Iterations) {
            $world = Get-RandomWorld -Random $random
            $built = Invoke-Builder -World $world
            $ids = [string[]]@($world.Catalog | ForEach-Object { $_['id'] })
            [array]::Sort($ids, [System.StringComparer]::Ordinal)
            ($built.Weights.Keys -join ',') | Should -BeExactly ($ids -join ',')
            foreach ($descriptor in $world.Catalog) { $built.Weights[$descriptor['id']] | Should -Be ([double]$descriptor['weight']) }
            $failed = @($world.Record | Where-Object { $_.Record.Contains('data') -and $_.Record['data']['gate']['outcome'] -cne 'passed' } | ForEach-Object { $_.Stage })
            if ($null -ne $world.Pool -and $world.Pool['gate']['outcome'] -cne 'passed') { $failed += 'score' }
            $expected = [string[]]@($failed | Select-Object -Unique)
            [array]::Sort($expected, [System.StringComparer]::Ordinal)
            ($built.Gates -join ',') | Should -BeExactly ($expected -join ',')
        }
    }
}

Describe 'listing one more module in Recommended never raises a dimension or the overall (seed 20261020)' {
    It 'holds through the real Get-ScoreV2, for a module of any scored stage and any weight above 0' {
        $random = [System.Random]::new($script:Seed + 6)
        $raised = 0
        foreach ($count in 1..$script:Iterations) {
            $world = Get-RandomWorld -Random $random
            $built = Invoke-Builder -World $world
            $extra = [pscustomobject][ordered]@{ stage = (Get-Pick -Random $random -Item $script:ScoredStage); module = "extra-$count"; weight = (Get-Pick -Random $random -Item @(0.5, 1, 2, 3)) }
            $first = Get-ScoreV2 -StageResults $built.StageResults -Measurements $null -Targets @() -Recommended $built.Recommended -Weights $built.Weights -Gates $built.Gates
            $second = Get-ScoreV2 -StageResults $built.StageResults -Measurements $null -Targets @() -Recommended (@($built.Recommended) + @($extra)) -Weights $built.Weights -Gates $built.Gates
            if (Test-ScoreRise -First $first -Second $second) { $raised++ }
        }
        $raised | Should -Be 0
    }

    It 'holds for two more modules, and for the same module listed in the stage of each dimension' {
        $random = [System.Random]::new($script:Seed + 7)
        foreach ($count in 1..$script:Iterations) {
            $built = Invoke-Builder -World (Get-RandomWorld -Random $random)
            $first = Get-ScoreV2 -StageResults $built.StageResults -Measurements $null -Targets @() -Recommended $built.Recommended -Weights $built.Weights -Gates $built.Gates
            $more = @($built.Recommended)
            foreach ($stage in $script:ScoredStage) { $more += [pscustomobject][ordered]@{ stage = $stage; module = "more-$stage-$count"; weight = 1 } }
            $second = Get-ScoreV2 -StageResults $built.StageResults -Measurements $null -Targets @() -Recommended $more -Weights $built.Weights -Gates $built.Gates
            Test-ScoreRise -First $first -Second $second | Should -BeFalse -Because "world $count"
        }
    }

    It 'never lowers the overall result from fail to pass or partial by listing one more module' {
        $rank = @{ fail = 0; partial = 1; pass = 2 }
        $random = [System.Random]::new($script:Seed + 8)
        foreach ($count in 1..$script:Iterations) {
            $built = Invoke-Builder -World (Get-RandomWorld -Random $random)
            $extra = [pscustomobject][ordered]@{ stage = (Get-Pick -Random $random -Item $script:ScoredStage); module = "extra-$count"; weight = 1 }
            $first = Get-ScoreV2 -StageResults $built.StageResults -Measurements $null -Targets @() -Recommended $built.Recommended -Weights $built.Weights -Gates $built.Gates
            $second = Get-ScoreV2 -StageResults $built.StageResults -Measurements $null -Targets @() -Recommended (@($built.Recommended) + @($extra)) -Weights $built.Weights -Gates $built.Gates
            $rank[$second.overallResult] | Should -BeLessOrEqual $rank[$first.overallResult] -Because "world $count"
        }
    }
}
