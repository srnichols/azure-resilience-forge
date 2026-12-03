#Requires -Version 7.4
#Requires -Modules Pester

<#
.SYNOPSIS
    The module target-comparison: what it says about the rows of a measured-recovery object, what it refuses and what it never does.

.DESCRIPTION
    The module reads Context.Extension.Measured (the object that Get-MeasuredRecovery built) and nothing else. A missed row gives one finding of severity high and category recovery, an unknown
    row one of severity info and category recovery, a met row none; the ids are target-missed-<n> and target-unknown-<n> after the 1-based position of the row; the coverage is complete over the
    rows; there is no measurement. A value that is absent or not a measured-recovery object is unavailable(input-format) and the module never throws. The surface of the script and its descriptor
    are in ScoreV2Module.Descriptors.Tests.ps1.
#>

BeforeDiscovery {
    $script:AmountCase = @(
        @{ Value = 90; Target = 60; ValueText = '1.5'; TargetText = '1' }
        @{ Value = 100; Target = 59; ValueText = '1.67'; TargetText = '0.98' }
        @{ Value = 3; Target = 1; ValueText = '0.05'; TargetText = '0.02' }
        @{ Value = 0.1; Target = 0; ValueText = '0'; TargetText = '0' }
        @{ Value = 7200; Target = 3600; ValueText = '120'; TargetText = '60' }
        @{ Value = 3690; Target = 3600; ValueText = '61.5'; TargetText = '60' }
    )
    $script:ReasonCase = @(
        @{ Reason = 'not-measured' }
        @{ Reason = 'clock-order' }
        @{ Reason = 'lower-bound' }
        @{ Reason = 'estimate' }
    )
    $script:MetricCase = @(
        @{ Metric = 'rto' }
        @{ Metric = 'rpo' }
    )
    $script:ShapeCase = @(
        @{ Shape = 'objects' }
        @{ Shape = 'hashtables' }
        @{ Shape = 'ordered dictionaries' }
        @{ Shape = 'what ConvertFrom-Json gives' }
    )
    $script:BadMeasuredCase = @(
        @{ Case = 'null'; Measured = $null }
        @{ Case = 'a text'; Measured = 'measured' }
        @{ Case = 'a number'; Measured = 5 }
        @{ Case = 'a list'; Measured = @(1, 2) }
        @{ Case = 'an empty object'; Measured = [pscustomobject]@{} }
        @{ Case = 'an object whose comparison is null'; Measured = [pscustomobject]@{ comparison = $null } }
        @{ Case = 'an object whose comparison is a text'; Measured = [pscustomobject]@{ comparison = 'rows' } }
        @{ Case = 'an object whose comparison is one object and no list'; Measured = [pscustomobject]@{ comparison = [pscustomobject]@{ workload = 'w' } } }
        @{ Case = 'a dictionary whose comparison is a number'; Measured = @{ comparison = 3 } }
    )
    $script:BadContextCase = @(
        @{ Case = 'a context with no Extension member'; Context = [pscustomobject]@{ ArtifactsDir = 'x' } }
        @{ Case = 'an Extension that is null'; Context = [pscustomobject]@{ Extension = $null } }
        @{ Case = 'an Extension that is a text'; Context = [pscustomobject]@{ Extension = 'extension' } }
        @{ Case = 'an Extension with no Measured member'; Context = [pscustomobject]@{ Extension = [pscustomobject]@{ StageResults = @() } } }
    )
    $script:BadRowCase = @(
        @{ Case = 'a row that is a text'; Row = 'row' }
        @{ Case = 'a row that is null'; Row = $null }
        @{ Case = 'a row with no workload'; Row = @{ metric = 'rto'; verdict = 'met' } }
        @{ Case = 'a row with an empty workload'; Row = @{ workload = ''; metric = 'rto'; verdict = 'met' } }
        @{ Case = 'a row whose workload is a number'; Row = @{ workload = 5; metric = 'rto'; verdict = 'met' } }
        @{ Case = 'a row with no metric'; Row = @{ workload = 'w'; verdict = 'met' } }
        @{ Case = 'a metric in capitals'; Row = @{ workload = 'w'; metric = 'RTO'; verdict = 'met' } }
        @{ Case = 'a metric that is neither rto nor rpo'; Row = @{ workload = 'w'; metric = 'rtt'; verdict = 'met' } }
        @{ Case = 'a row with no verdict'; Row = @{ workload = 'w'; metric = 'rto' } }
        @{ Case = 'a verdict in capitals'; Row = @{ workload = 'w'; metric = 'rto'; verdict = 'MISSED' } }
        @{ Case = 'a verdict that is none of the three'; Row = @{ workload = 'w'; metric = 'rto'; verdict = 'maybe' } }
        @{ Case = 'a missed row with no valueSeconds'; Row = @{ workload = 'w'; metric = 'rto'; verdict = 'missed'; targetSeconds = 5; source = 'platform'; confidence = 'high' } }
        @{ Case = 'a missed row with a null valueSeconds'; Row = @{ workload = 'w'; metric = 'rto'; verdict = 'missed'; valueSeconds = $null; targetSeconds = 5; source = 'platform'; confidence = 'high' } }
        @{ Case = 'a missed row with a negative valueSeconds'; Row = @{ workload = 'w'; metric = 'rto'; verdict = 'missed'; valueSeconds = -1; targetSeconds = 5; source = 'platform'; confidence = 'high' } }
        @{ Case = 'a missed row whose valueSeconds is the text 10'; Row = @{ workload = 'w'; metric = 'rto'; verdict = 'missed'; valueSeconds = '10'; targetSeconds = 5; source = 'platform'; confidence = 'high' } }
        @{ Case = 'a missed row whose valueSeconds is NaN'; Row = @{ workload = 'w'; metric = 'rto'; verdict = 'missed'; valueSeconds = [double]::NaN; targetSeconds = 5; source = 'platform'; confidence = 'high' } }
        @{ Case = 'a missed row whose valueSeconds is infinite'; Row = @{ workload = 'w'; metric = 'rto'; verdict = 'missed'; valueSeconds = [double]::PositiveInfinity; targetSeconds = 5; source = 'platform'; confidence = 'high' } }
        @{ Case = 'a missed row whose valueSeconds is a Boolean'; Row = @{ workload = 'w'; metric = 'rto'; verdict = 'missed'; valueSeconds = $true; targetSeconds = 5; source = 'platform'; confidence = 'high' } }
        @{ Case = 'a missed row with no targetSeconds'; Row = @{ workload = 'w'; metric = 'rto'; verdict = 'missed'; valueSeconds = 10; source = 'platform'; confidence = 'high' } }
        @{ Case = 'a missed row with a negative targetSeconds'; Row = @{ workload = 'w'; metric = 'rto'; verdict = 'missed'; valueSeconds = 10; targetSeconds = -5; source = 'platform'; confidence = 'high' } }
        @{ Case = 'a missed row with no source'; Row = @{ workload = 'w'; metric = 'rto'; verdict = 'missed'; valueSeconds = 10; targetSeconds = 5; confidence = 'high' } }
        @{ Case = 'a missed row whose confidence is a number'; Row = @{ workload = 'w'; metric = 'rto'; verdict = 'missed'; valueSeconds = 10; targetSeconds = 5; source = 'platform'; confidence = 5 } }
        @{ Case = 'an unknown row with no reason'; Row = @{ workload = 'w'; metric = 'rto'; verdict = 'unknown' } }
        @{ Case = 'an unknown row with an empty reason'; Row = @{ workload = 'w'; metric = 'rto'; verdict = 'unknown'; reason = '' } }
        @{ Case = 'an unknown row whose reason is a number'; Row = @{ workload = 'w'; metric = 'rto'; verdict = 'unknown'; reason = 5 } }
    )
}

BeforeAll {
    . (Join-Path $PSScriptRoot 'Stage6ScoreV2TestSupport.ps1')
    . (Join-Path $PSScriptRoot 'MeasuredRecoveryTestSupport.ps1')
    $script:Import = Import-Stage6ModuleLibrary
    $script:ModuleId = 'target-comparison'

    function Get-TargetResult {
        # The one result of the module for a context that carries the rows in the measured-recovery object (and the other five values of the extension, valid, unless -Override changes them).
        param([AllowEmptyCollection()][object[]]$Row = @(), [hashtable]$Override = @{}, [hashtable]$Option = @{}, [hashtable]$Extra = @{})

        $extension = Get-Stage6ModuleExtension -ComparisonRow $Row -Override $Override
        $context = New-Stage6ModuleContext -Extension $extension -ArtifactsDir $script:Directory
        $found = @(Invoke-Stage6Module -Id $script:ModuleId -Context $context -Option $Option -Extra $Extra)
        $found | Should -HaveCount 1
        $found[0]
    }
    function Get-TargetInShape {
        # The rows in another shape of record: objects, hashtables, ordered dictionaries, or what ConvertFrom-Json gives for their text. The list is handed back as the one value it is.
        param([Parameter(Mandatory)][object[]]$Row, [Parameter(Mandatory)][string]$Shape)

        $text = ConvertTo-Json -InputObject $Row -Depth 10 -Compress
        switch ($Shape) {
            'objects' { , $Row }
            'hashtables' {
                $parsed = ConvertFrom-Json -InputObject $text -AsHashtable -NoEnumerate
                , $parsed
            }
            'ordered dictionaries' {
                $list = [System.Collections.Generic.List[object]]::new()
                foreach ($item in $Row) {
                    $ordered = [ordered]@{}
                    foreach ($property in $item.PSObject.Properties) { $ordered[$property.Name] = $property.Value }
                    $list.Add($ordered)
                }
                , $list.ToArray()
            }
            default {
                $parsed = ConvertFrom-Json -InputObject $text -NoEnumerate
                , $parsed
            }
        }
    }
}

AfterAll {
    Remove-Stage6ModuleLibrary -State $script:Import
}

Describe 'target-comparison: the findings of the rows of the comparison' {

    BeforeEach {
        $script:Directory = Join-Path $TestDrive ('art-' + [guid]::NewGuid().ToString('N'))
    }

    It 'gives for a missed <Metric> row one finding of severity high and category recovery that names the workload, the measured value and the target in minutes, the source and the confidence' -ForEach $script:MetricCase {
        $row = New-Stage6ComparisonRow -Workload 'payments' -Metric $Metric -Verdict missed -ValueSeconds 5400 -TargetSeconds 3600 -Source 'platform' -Confidence 'medium'
        $result = Get-TargetResult -Row @($row)
        $result.findings | Should -HaveCount 1
        $result.findings[0].id | Should -BeExactly 'target-missed-1'
        $result.findings[0].severity | Should -BeExactly 'high'
        $result.findings[0].category | Should -BeExactly 'recovery'
        $result.findings[0].title | Should -BeExactly "Target missed for workload 'payments' ($Metric): measured 90 min, target 60 min (source platform, confidence medium)"
        (@($result.findings[0].PSObject.Properties.Name) -join '|') | Should -BeExactly 'id|severity|category|title'
    }

    It 'writes the minutes with at most two decimals: <Value> s measured and <Target> s of target read <ValueText> and <TargetText> min' -ForEach $script:AmountCase {
        $result = Get-TargetResult -Row @(New-Stage6ComparisonRow -Verdict missed -ValueSeconds $Value -TargetSeconds $Target)
        $result.findings[0].title | Should -BeExactly "Target missed for workload 'drill' (rto): measured $ValueText min, target $TargetText min (source platform, confidence high)"
    }

    It 'writes the minutes with a point under a culture that writes a comma' {
        $before = [System.Globalization.CultureInfo]::CurrentCulture
        try {
            [System.Globalization.CultureInfo]::CurrentCulture = [System.Globalization.CultureInfo]::GetCultureInfo('de-DE')
            (1.5).ToString() | Should -BeExactly '1,5' -Because 'the culture of the test run must write a comma, or the test proves nothing'
            $result = Get-TargetResult -Row @(New-Stage6ComparisonRow -Verdict missed -ValueSeconds 90 -TargetSeconds 60)
        }
        finally { [System.Globalization.CultureInfo]::CurrentCulture = $before }
        $result.findings[0].title | Should -BeExactly "Target missed for workload 'drill' (rto): measured 1.5 min, target 1 min (source platform, confidence high)"
    }

    It 'gives for an unknown row with the reason <Reason> one finding of severity info and category recovery that names the reason' -ForEach $script:ReasonCase {
        $result = Get-TargetResult -Row @(New-Stage6ComparisonRow -Workload 'checkout' -Metric rpo -Verdict unknown -Reason $Reason)
        $result.findings | Should -HaveCount 1
        $result.findings[0].id | Should -BeExactly 'target-unknown-1'
        $result.findings[0].severity | Should -BeExactly 'info'
        $result.findings[0].category | Should -BeExactly 'recovery'
        $result.findings[0].title | Should -BeExactly "Target not decided for workload 'checkout' (rpo): $Reason"
    }

    It 'gives no finding for a met row, and counts it in the scope' {
        $result = Get-TargetResult -Row @(New-Stage6ComparisonRow -Verdict met)
        $result.findings | Should -HaveCount 0
        $result.coverage.state | Should -BeExactly 'complete'
        $result.coverage.scope.total | Should -Be 1
        $result.coverage.scope.inspected | Should -Be 1
    }

    It 'numbers each finding after the 1-based position of its row in the comparison, the rows that are met included, and keeps the order of the rows' {
        $row = @(
            (New-Stage6ComparisonRow -Workload 'a' -Verdict met)
            (New-Stage6ComparisonRow -Workload 'payments' -Verdict missed -ValueSeconds 5400 -TargetSeconds 3600)
            (New-Stage6ComparisonRow -Workload 'checkout' -Metric rpo -Verdict unknown)
            (New-Stage6ComparisonRow -Workload 'payments' -Metric rpo -Verdict missed -ValueSeconds 600 -TargetSeconds 300)
        )
        $result = Get-TargetResult -Row $row
        @($result.findings | ForEach-Object { $_.id }) | Should -Be @('target-missed-2', 'target-unknown-3', 'target-missed-4')
        @($result.findings | ForEach-Object { $_.severity }) | Should -Be @('high', 'info', 'high')
        $result.coverage.scope.total | Should -Be 4
    }

    It 'is complete over the rows, with the scope unit target, and for no row at all with a scope of nothing and no finding' {
        $row = @((New-Stage6ComparisonRow -Verdict met), (New-Stage6ComparisonRow -Metric rpo -Verdict met))
        $result = Get-TargetResult -Row $row
        $result.coverage.state | Should -BeExactly 'complete'
        $result.coverage.fraction | Should -Be 1
        $result.coverage.scope.unit | Should -BeExactly 'target'
        $result.coverage.scope.total | Should -Be 2
        $result.coverage.scope.inspected | Should -Be 2
        $result.coverage.scope.skipped | Should -Be 0
        $result.coverage.scope.timedOut | Should -Be 0
        $result.coverage.scope.failed | Should -Be 0
        $none = Get-TargetResult -Row @()
        $none.coverage.state | Should -BeExactly 'complete'
        $none.coverage.scope.total | Should -Be 0
        $none.findings | Should -HaveCount 0
    }

    It 'is one native stage-module result of the stage score for the module, advisory and not required, valid and with no registry warning, with no measurement, no evidence, no cost and no scores' {
        $result = Get-TargetResult -Row @((New-Stage6ComparisonRow -Verdict missed -ValueSeconds 5400 -TargetSeconds 3600), (New-Stage6ComparisonRow -Metric rpo -Verdict unknown))
        $result.schemaVersion | Should -BeExactly '2.0'
        $result.stage | Should -BeExactly 'score'
        $result.module.id | Should -BeExactly 'target-comparison'
        $result.module.version | Should -BeExactly '1.0.0'
        $result.module.class | Should -BeExactly 'score-engine'
        $result.module.maturity | Should -BeExactly 'ga'
        $result.mode | Should -BeExactly 'advisory'
        $result.required | Should -BeFalse
        @($result.measurements) | Should -HaveCount 0
        foreach ($name in @('evidence', 'cost', 'scores')) { @($result.PSObject.Properties.Name) | Should -Not -Contain $name }
        $check = Test-StageModuleResult -Result $result
        $check.Valid | Should -BeTrue
        @($check.Warnings) | Should -HaveCount 0
    }

    It 'gives the same findings for rows that are <Shape>' -ForEach $script:ShapeCase {
        $row = @(
            (New-Stage6ComparisonRow -Verdict met)
            (New-Stage6ComparisonRow -Workload 'payments' -Verdict missed -ValueSeconds 5400 -TargetSeconds 3600)
            (New-Stage6ComparisonRow -Workload 'checkout' -Metric rpo -Verdict unknown -Reason 'lower-bound')
        )
        $reference = ConvertTo-Json -InputObject (Get-TargetResult -Row $row).findings -Depth 6 -Compress
        $shaped = Get-TargetInShape -Row $row -Shape $Shape
        $result = Get-TargetResult -Row $shaped
        $result.coverage.state | Should -BeExactly 'complete'
        (ConvertTo-Json -InputObject $result.findings -Depth 6 -Compress) | Should -BeExactly $reference
        @($result.findings) | Should -HaveCount 2
    }

    It 'reads the rows of the real measured-recovery object of Get-MeasuredRecovery: a finding for each missed row and each unknown row, from the same positions' {
        $measurement = @(
            (Get-FixedMeasurement -Name 'restore.requested')
            (Get-FixedMeasurement -Name 'restore.data.ready')
            (Get-FixedMeasurement -Name 'app.ready')
        )
        $measured = Get-MeasuredRecovery -Results @((New-MeasuredResult -Measurement $measurement)) -Targets @(@{ workload = 'drill'; rto = '10m'; rpo = '1m' }, @{ workload = 'payments'; rto = '3h' })
        $context = New-Stage6ModuleContext -Extension (Get-Stage6ModuleExtension -Override @{ Measured = $measured }) -ArtifactsDir $script:Directory
        $result = @(Invoke-Stage6Module -Id 'target-comparison' -Context $context)[0]
        $verdict = @($measured.comparison | ForEach-Object { $_.verdict })
        foreach ($word in @('met', 'missed', 'unknown')) { ($verdict -ccontains $word) | Should -BeTrue -Because "the case must hold a $word row" }
        $expected = @(for ($index = 0; $index -lt $verdict.Count; $index++) {
                if ($verdict[$index] -ceq 'missed') { 'target-missed-{0}' -f ($index + 1) }
                elseif ($verdict[$index] -ceq 'unknown') { 'target-unknown-{0}' -f ($index + 1) }
            })
        @($result.findings | ForEach-Object { $_.id }) | Should -Be $expected
        $result.coverage.scope.total | Should -Be $measured.comparison.Count
        $drillRto = @($measured.comparison | Where-Object { $_.workload -ceq 'drill' -and $_.metric -ceq 'rto' })[0]
        $drillRto.verdict | Should -BeExactly 'missed'
        $title = @($result.findings | Where-Object { $_.title -like "*workload 'drill' (rto)*" })[0].title
        $title | Should -BeExactly "Target missed for workload 'drill' (rto): measured 20 min, target 10 min (source $($drillRto.source), confidence $($drillRto.confidence))"
        $unknown = @($result.findings | Where-Object { $_.severity -ceq 'info' })[0]
        $unknown.title | Should -BeExactly "Target not decided for workload 'drill' (rpo): not-measured"
    }

    It 'leaves a workload label that the result check refuses out of the titles and keeps the finding' {
        $label = 'x sig=' + ('A' * 24)
        $result = Get-TargetResult -Row @(New-Stage6ComparisonRow -Workload $label -Verdict missed -ValueSeconds 5400 -TargetSeconds 3600)
        $result.coverage.state | Should -BeExactly 'complete'
        $result.findings | Should -HaveCount 1
        $result.findings[0].id | Should -BeExactly 'target-missed-1'
        $result.findings[0].title | Should -BeExactly 'Target missed for row 1 (rto): measured 90 min, target 60 min (source platform, confidence high)'
        (ConvertTo-Json -InputObject $result -Depth 8 -Compress) | Should -Not -BeLike "*$label*"
        (Test-StageModuleResult -Result $result).Valid | Should -BeTrue
    }

    It 'is unavailable(engine-error) with no text of the input for a row whose own words the result check refuses' {
        $reason = 'x sig=' + ('B' * 24)
        $result = Get-TargetResult -Row @(New-Stage6ComparisonRow -Verdict unknown -Reason $reason)
        $result.coverage.state | Should -BeExactly 'unavailable'
        $result.coverage.reason | Should -BeExactly 'engine-error'
        $result.findings | Should -HaveCount 0
        (ConvertTo-Json -InputObject $result -Depth 8 -Compress) | Should -Not -BeLike "*$reason*"
        (Test-StageModuleResult -Result $result).Valid | Should -BeTrue
    }
}

Describe 'target-comparison: what it refuses and what it never does' {

    BeforeEach {
        $script:Directory = Join-Path $TestDrive ('art-' + [guid]::NewGuid().ToString('N'))
    }

    It 'answers unavailable(input-format), with no finding and one registry warning, when Measured is <Case>, and does not throw' -ForEach $script:BadMeasuredCase {
        $extension = Get-Stage6ModuleExtension -Override @{ Measured = $Measured }
        $context = New-Stage6ModuleContext -Extension $extension -ArtifactsDir $script:Directory
        { $script:Answer = @(Invoke-Stage6Module -Id $script:ModuleId -Context $context) } | Should -Not -Throw
        $script:Answer | Should -HaveCount 1
        $result = $script:Answer[0]
        $result.coverage.state | Should -BeExactly 'unavailable'
        $result.coverage.reason | Should -BeExactly 'input-format'
        $result.findings | Should -HaveCount 0
        $check = Test-StageModuleResult -Result $result
        $check.Valid | Should -BeTrue
        @($check.Warnings) | Should -HaveCount 1
        $check.Warnings[0] | Should -BeExactly "coverage/reason: the unavailable reason 'input-format' is not in the canonical registry"
    }

    It 'answers unavailable(input-format) for <Case>, and does not throw' -ForEach $script:BadContextCase {
        { $script:Answer = @(Invoke-Stage6Module -Id $script:ModuleId -Context $Context) } | Should -Not -Throw
        $script:Answer | Should -HaveCount 1
        $script:Answer[0].coverage.state | Should -BeExactly 'unavailable'
        $script:Answer[0].coverage.reason | Should -BeExactly 'input-format'
    }

    It 'answers unavailable(input-format) for the context of the pool call, whose six values are null' {
        $context = New-Stage6ModuleContext -ArtifactsDir $script:Directory
        @($context.Extension.PSObject.Properties.Name) | Should -Contain 'Measured'
        $context.Extension.Measured | Should -BeNullOrEmpty
        $result = @(Invoke-Stage6Module -Id $script:ModuleId -Context $context)
        $result | Should -HaveCount 1
        $result[0].coverage.reason | Should -BeExactly 'input-format'
    }

    It 'answers unavailable(input-format) for <Case>, with no finding, even when the other rows are good' -ForEach $script:BadRowCase {
        $good = New-Stage6ComparisonRow -Verdict missed -ValueSeconds 5400 -TargetSeconds 3600
        $result = Get-TargetResult -Row @($good, $Row)
        $result.coverage.state | Should -BeExactly 'unavailable'
        $result.coverage.reason | Should -BeExactly 'input-format'
        $result.findings | Should -HaveCount 0
        (Test-StageModuleResult -Result $result).Valid | Should -BeTrue
    }

    It 'reads Measured and nothing else of the extension: the other five values may be null, wrong or absent' {
        $result = Get-TargetResult -Row @(New-Stage6ComparisonRow -Verdict missed -ValueSeconds 5400 -TargetSeconds 3600) -Override @{ StageResults = $null; Recommended = 'x'; Weights = 5; Gates = $null; Targets = $null }
        $result.coverage.state | Should -BeExactly 'complete'
        $result.findings | Should -HaveCount 1
    }

    It 'answers unavailable(customer-config), with no finding, for any option, and says nothing for -Preflight' {
        $row = @(New-Stage6ComparisonRow -Verdict missed -ValueSeconds 5400 -TargetSeconds 3600)
        $result = Get-TargetResult -Row $row -Option @{ anything = 1 }
        $result.coverage.state | Should -BeExactly 'unavailable'
        $result.coverage.reason | Should -BeExactly 'customer-config'
        $result.findings | Should -HaveCount 0
        $check = Test-StageModuleResult -Result $result
        $check.Valid | Should -BeTrue
        @($check.Warnings) | Should -HaveCount 0
        $context = New-Stage6ModuleContext -Extension (Get-Stage6ModuleExtension -ComparisonRow $row) -ArtifactsDir $script:Directory
        @(Invoke-Stage6Module -Id $script:ModuleId -Context $context -Extra @{ Preflight = $true }) | Should -HaveCount 0
        @(Invoke-Stage6Module -Id $script:ModuleId -Context $context -Option @{ anything = 1 } -Extra @{ Preflight = $true }) | Should -HaveCount 0
    }

    It 'changes neither its input nor any file: the extension is the same after the run, nothing is written and the artifacts folder is not created' {
        $row = @((New-Stage6ComparisonRow -Verdict missed -ValueSeconds 5400 -TargetSeconds 3600), (New-Stage6ComparisonRow -Metric rpo -Verdict unknown))
        $extension = Get-Stage6ModuleExtension -ComparisonRow $row
        $context = New-Stage6ModuleContext -Extension $extension -ArtifactsDir $script:Directory
        $before = ConvertTo-Json -InputObject $context -Depth 12 -Compress
        $files = Get-Stage6FileState -Folder $TestDrive
        $null = Invoke-Stage6Module -Id $script:ModuleId -Context $context
        (ConvertTo-Json -InputObject $context -Depth 12 -Compress) | Should -BeExactly $before
        Get-Stage6FileState -Folder $TestDrive | Should -Be $files
        Test-Path -LiteralPath $script:Directory | Should -BeFalse
    }

    It 'gives the same findings and the same coverage with -WhatIf as without it (-WhatIf is not looked at)' {
        $row = @((New-Stage6ComparisonRow -Verdict missed -ValueSeconds 5400 -TargetSeconds 3600), (New-Stage6ComparisonRow -Metric rpo -Verdict unknown))
        $plain = Get-TargetResult -Row $row
        $whatIf = Get-TargetResult -Row $row -Extra @{ WhatIf = $true }
        (ConvertTo-Json -InputObject $whatIf.findings -Depth 6 -Compress) | Should -BeExactly (ConvertTo-Json -InputObject $plain.findings -Depth 6 -Compress)
        (ConvertTo-Json -InputObject $whatIf.coverage -Depth 6 -Compress) | Should -BeExactly (ConvertTo-Json -InputObject $plain.coverage -Depth 6 -Compress)
    }
}
