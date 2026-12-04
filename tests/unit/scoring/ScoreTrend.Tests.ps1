#Requires -Version 7.4
#Requires -Modules Pester

<#
.SYNOPSIS
    Get-ScoreTrend: the rolling trend per workload and metric, pure over the rows that Invoke-ScanLogQuery returns.

.DESCRIPTION
    Only the latest ScoreVersion is trended and the others are counted under otherVersions, never blended; fewer than MinDrills points never gives a direction; count includes an unknown point,
    which has no value and takes no part in latest or in the median of the earlier points (even when the object holds a number); direction is worsening, improving or stable by the median of
    the earlier points and the tolerance (a strict comparison, in decimal), and for the confidence a higher number is better; a median of 0 never divides; the window keeps the last Window
    points; the output is ordered by workload and then by metric and is the same for every order of the rows; dynamic columns come as objects or as JSON text and TimeGenerated as a
    [datetime] of any kind, a [datetimeoffset] or text. The module that reads the workspace is in ScoreTrend.Module.Tests.ps1 and ScoreTrend.Result.Tests.ps1.
#>

BeforeDiscovery {
    $script:Boundary = @(
        @{ Case = 'the latest is just below the upper margin'; Latest = 109; Metric = 'rto'; Direction = 'stable' }
        @{ Case = 'the latest is exactly at the upper margin (a strict comparison)'; Latest = 110; Metric = 'rto'; Direction = 'stable' }
        @{ Case = 'the latest is just above the upper margin'; Latest = 111; Metric = 'rto'; Direction = 'worsening' }
        @{ Case = 'the latest is just above the lower margin'; Latest = 91; Metric = 'rto'; Direction = 'stable' }
        @{ Case = 'the latest is exactly at the lower margin (a strict comparison)'; Latest = 90; Metric = 'rto'; Direction = 'stable' }
        @{ Case = 'the latest is just below the lower margin'; Latest = 89; Metric = 'rto'; Direction = 'improving' }
        @{ Case = 'a rpo above the margin is worsening'; Latest = 111; Metric = 'rpo'; Direction = 'worsening' }
        @{ Case = 'a rpo below the margin is improving'; Latest = 89; Metric = 'rpo'; Direction = 'improving' }
    )
    $script:ConfidenceBoundary = @(
        @{ Case = 'a confidence at the lower margin is stable'; Latest = 90; Direction = 'stable' }
        @{ Case = 'a confidence just below the lower margin is worsening (higher is better)'; Latest = 89; Direction = 'worsening' }
        @{ Case = 'a confidence at the upper margin is stable'; Latest = 110; Direction = 'stable' }
        @{ Case = 'a confidence above the upper margin is improving'; Latest = 111; Direction = 'improving' }
    )
    $script:Form = @(
        @{ Form = 'objects'; Json = $false }
        @{ Form = 'JSON text'; Json = $true }
    )
    $script:Kind = @(
        @{ Kind = 'Utc' }
        @{ Kind = 'Local' }
        @{ Kind = 'Unspecified' }
        @{ Kind = 'DateTimeOffset' }
        @{ Kind = 'text with Z' }
        @{ Kind = 'text with no zone' }
    )
    $script:BadRow = @(
        @{ Case = 'a row that is a text'; Row = 'row' }
        @{ Case = 'a row that is null'; Row = $null }
        @{ Case = 'a row with no TimeGenerated'; Row = [pscustomobject]@{ ScoreVersion = '2.0' } }
        @{ Case = 'a row whose TimeGenerated is a number'; Row = [pscustomobject]@{ TimeGenerated = 5; ScoreVersion = '2.0' } }
        @{ Case = 'a row whose TimeGenerated is a text that is no date'; Row = [pscustomobject]@{ TimeGenerated = 'yesterday'; ScoreVersion = '2.0' } }
        @{ Case = 'a row with no ScoreVersion'; Row = [pscustomobject]@{ TimeGenerated = '2026-10-01T02:00:00Z' } }
        @{ Case = 'a row with an empty ScoreVersion'; Row = [pscustomobject]@{ TimeGenerated = '2026-10-01T02:00:00Z'; ScoreVersion = '' } }
        @{ Case = 'a row whose ScoreVersion is a number'; Row = [pscustomobject]@{ TimeGenerated = '2026-10-01T02:00:00Z'; ScoreVersion = 2.0 } }
    )
    $script:UnreadableMeasured = @(
        @{ Case = 'JSON text that is not JSON'; Value = '{not json' }
        @{ Case = 'JSON text that is a number'; Value = '5' }
        @{ Case = 'JSON text that is a list'; Value = '[1,2]' }
        @{ Case = 'an empty text'; Value = '' }
        @{ Case = 'a number'; Value = 7 }
        @{ Case = 'a list'; Value = @(1, 2) }
        @{ Case = 'JSON text of more than 16384 characters'; Value = ('{"x":"' + ('p' * 17000) + '"}') }
        @{ Case = 'an object with a verdict outside the three'; Value = [pscustomobject]@{ verdict = 'maybe'; valueSeconds = 5 } }
        @{ Case = 'an object with a verdict in capitals'; Value = [pscustomobject]@{ verdict = 'MET'; valueSeconds = 5 } }
        @{ Case = 'an object with a value that is a text'; Value = [pscustomobject]@{ verdict = 'met'; valueSeconds = '5' } }
        @{ Case = 'an object with a negative value'; Value = [pscustomobject]@{ verdict = 'met'; valueSeconds = -1 } }
        @{ Case = 'an object with a value above 1e12'; Value = [pscustomobject]@{ verdict = 'met'; valueSeconds = 2e12 } }
        @{ Case = 'an object with a value that is not finite'; Value = [pscustomobject]@{ verdict = 'met'; valueSeconds = [double]::NaN } }
        @{ Case = 'an object with a boolean value'; Value = [pscustomobject]@{ verdict = 'met'; valueSeconds = $true } }
    )
    $script:BadLabel = @(
        @{ Case = 'a label with a slash'; Label = 'a/b' }
        @{ Case = 'a label that is a GUID'; Label = '3f2504e0-4f89-11d3-9a0c-0305e82c3301' }
        @{ Case = 'a label that holds a GUID'; Label = 'db-3f2504e0-4f89-11d3-9a0c-0305e82c3301' }
        @{ Case = 'a label of 129 characters'; Label = ('w' * 129) }
        @{ Case = 'a label with a line feed'; Label = "a`nb" }
        @{ Case = 'an empty label'; Label = '' }
        @{ Case = 'a label that is a number'; Label = 7 }
    )
}

BeforeAll {
    . (Join-Path $PSScriptRoot 'TelemetryTrendTestSupport.ps1')
    $script:Root = Get-TelemetryRepoRoot
    $script:ModulePath = Join-Path $script:Root 'src' 'scripts' 'dr-pipeline' 'lib' 'ScoreTrend.psm1'
    $script:Import = Import-TelemetryTrendModule
    $script:ModuleText = [System.IO.File]::ReadAllText($script:ModulePath)

    # Rows for one workload and one metric: the values of the points in time order, the first row on day 0.
    function New-Series {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
        param([Parameter(Mandatory)][AllowNull()][object[]]$Value, [string]$Metric = 'rto', [string]$Version = '2.0', [string]$Workload = 'web', [int]$FirstDay = 0)
        $day = $FirstDay
        foreach ($v in $Value) {
            $entry = @(@{ w = $Workload; v = $v })
            if ($Metric -ceq 'rto') { New-TelemetryTrendRow -Version $Version -Day $day -Rto $entry } else { New-TelemetryTrendRow -Version $Version -Day $day -Rpo $entry }
            $day++
        }
    }

    function Get-One {
        param([Parameter(Mandatory)][object]$Trend, [string]$Workload = 'web', [string]$Metric = 'rto')
        $found = @($Trend.series | Where-Object { $_.workload -ceq $Workload -and $_.metric -ceq $Metric })
        if ($found.Count -ne 1) { throw "expected one series for '$Workload' and '$Metric', found $($found.Count)" }
        $found[0]
    }
}

AfterAll {
    Remove-TelemetryTrendModule -State $script:Import
}

Describe 'Get-ScoreTrend: the golden history' {

    It 'gives the worked result for the history of the fixture: the latest version only, four ordered series, the other version counted' {
        $rows = (Get-Content -LiteralPath (Join-Path $script:Root 'tests/scoring/fixtures/trend/history.json') -Raw -Encoding utf8 | ConvertFrom-Json -Depth 20).rows
        $expected = Get-Content -LiteralPath (Join-Path $script:Root 'tests/scoring/fixtures/trend/history.expected.json') -Raw -Encoding utf8 | ConvertFrom-Json -Depth 20
        $trend = Get-ScoreTrend -Rows $rows
        $trend.scoreVersion | Should -BeExactly $expected.scoreVersion
        foreach ($name in 'window', 'minDrills', 'tolerancePercent', 'rowCount', 'ignoredRows', 'unreadable') { [decimal]$trend.$name | Should -Be ([decimal]$expected.$name) -Because $name }
        (@($trend.otherVersions | ForEach-Object { '{0}:{1}' -f $_.version, $_.count }) -join ',') | Should -BeExactly (@($expected.otherVersions | ForEach-Object { '{0}:{1}' -f $_.version, $_.count }) -join ',')
        @($trend.series).Count | Should -Be @($expected.series).Count
        for ($i = 0; $i -lt @($expected.series).Count; $i++) {
            $want = $expected.series[$i]
            $got = $trend.series[$i]
            foreach ($name in 'workload', 'metric', 'direction') { $got.$name | Should -BeExactly $want.$name -Because "series $i $name" }
            foreach ($name in 'count', 'latest', 'median', 'earlier', 'missedCount', 'unknownCount') { [decimal]$got.$name | Should -Be ([decimal]$want.$name) -Because "series $i $name" }
        }
    }

    It 'gives the same result for the rows in any order' {
        $rows = @((Get-Content -LiteralPath (Join-Path $script:Root 'tests/scoring/fixtures/trend/history.json') -Raw -Encoding utf8 | ConvertFrom-Json -Depth 20).rows)
        $first = ConvertTo-Json -InputObject (Get-ScoreTrend -Rows $rows) -Depth 10 -Compress
        foreach ($order in @(@(8, 7, 6, 5, 4, 3, 2, 1, 0), @(4, 0, 8, 2, 6, 1, 7, 3, 5), @(5, 3, 1, 8, 0, 7, 2, 6, 4))) {
            (ConvertTo-Json -InputObject (Get-ScoreTrend -Rows @($order | ForEach-Object { $rows[$_] })) -Depth 10 -Compress) | Should -BeExactly $first
        }
    }

    It 'gives the same result twice and does not change the rows' {
        $rows = @((Get-Content -LiteralPath (Join-Path $script:Root 'tests/scoring/fixtures/trend/history.json') -Raw -Encoding utf8 | ConvertFrom-Json -Depth 20).rows)
        $before = ConvertTo-Json -InputObject $rows -Depth 20 -Compress
        $one = ConvertTo-Json -InputObject (Get-ScoreTrend -Rows $rows) -Depth 10 -Compress
        $two = ConvertTo-Json -InputObject (Get-ScoreTrend -Rows $rows) -Depth 10 -Compress
        $two | Should -BeExactly $one
        (ConvertTo-Json -InputObject $rows -Depth 20 -Compress) | Should -BeExactly $before
    }
}

Describe 'Get-ScoreTrend: the score version' {

    It 'trends the latest version only and never blends two versions' {
        $rows = @((New-Series -Value 1000, 1000, 1000, 1000, 1000 -Version '1.0') + (New-Series -Value 100, 100, 100 -Version '2.0' -FirstDay 10))
        $trend = Get-ScoreTrend -Rows $rows
        $trend.scoreVersion | Should -BeExactly '2.0'
        $trend.rowCount | Should -Be 3
        $one = Get-One -Trend $trend
        $one.count | Should -Be 3
        $one.latest | Should -Be 100
        $one.median | Should -Be 100
        $one.direction | Should -BeExactly 'stable'
        @($trend.otherVersions).Count | Should -Be 1
        $trend.otherVersions[0].version | Should -BeExactly '1.0'
        $trend.otherVersions[0].count | Should -Be 5
    }

    It 'takes the version of the newest row, not the highest number and not the most rows' {
        $rows = @((New-Series -Value 5, 5, 5, 5 -Version '2.0') + (New-Series -Value 9 -Version '1.5' -FirstDay 20))
        $trend = Get-ScoreTrend -Rows $rows
        $trend.scoreVersion | Should -BeExactly '1.5'
        $trend.rowCount | Should -Be 1
        $trend.otherVersions[0].count | Should -Be 4
        (Get-One -Trend $trend).direction | Should -BeExactly 'insufficient-history'
    }

    It 'lists several other versions in ordinal order with their counts' {
        $rows = @((New-Series -Value 1, 1 -Version '3.0') + (New-Series -Value 1 -Version '1.0' -FirstDay 5) + (New-Series -Value 1, 1, 1 -Version '10.0' -FirstDay 6) + (New-Series -Value 1 -Version '2.0' -FirstDay 30))
        $trend = Get-ScoreTrend -Rows $rows
        $trend.scoreVersion | Should -BeExactly '2.0'
        (@($trend.otherVersions | ForEach-Object { '{0}:{1}' -f $_.version, $_.count }) -join ',') | Should -BeExactly '1.0:1,10.0:3,3.0:2'
    }

    It 'compares the versions as text: 2.0 and 2.00 are two versions' {
        $rows = @((New-Series -Value 1, 1 -Version '2.0') + (New-Series -Value 1 -Version '2.00' -FirstDay 9))
        $trend = Get-ScoreTrend -Rows $rows
        $trend.scoreVersion | Should -BeExactly '2.00'
        $trend.otherVersions[0].count | Should -Be 2
    }

    It 'breaks a tie of the newest time by the larger version in ordinal order' {
        $a = New-TelemetryTrendRow -Version '2.0' -Day 3 -Rto @(@{ w = 'web'; v = 1 })
        $b = New-TelemetryTrendRow -Version '2.1' -Day 3 -Rto @(@{ w = 'web'; v = 1 })
        (Get-ScoreTrend -Rows @($a, $b)).scoreVersion | Should -BeExactly '2.1'
        (Get-ScoreTrend -Rows @($b, $a)).scoreVersion | Should -BeExactly '2.1'
    }

    It 'gives an empty result for null and for an empty list' -ForEach @(@{ Case = 'null' }, @{ Case = 'an empty list' }) {
        $trend = if ($Case -ceq 'null') { Get-ScoreTrend -Rows $null } else { Get-ScoreTrend -Rows @() }
        $trend.scoreVersion | Should -BeNullOrEmpty
        $trend.rowCount | Should -Be 0
        @($trend.series).Count | Should -Be 0
        @($trend.otherVersions).Count | Should -Be 0
    }

    It 'refuses rows that are not a list with InvalidRows' -ForEach @(@{ Rows = 'rows' }, @{ Rows = 5 }, @{ Rows = [pscustomobject]@{ a = 1 } }, @{ Rows = @{ a = 1 } }) {
        { Get-ScoreTrend -Rows $Rows } | Should -Throw -ErrorId 'InvalidRows'
    }

    It 'counts a row that cannot be used under ignoredRows and trends the others: <Case>' -ForEach $script:BadRow {
        $good = @(New-Series -Value 10, 10, 10)
        $trend = Get-ScoreTrend -Rows (@($good) + @($Row))
        $trend.ignoredRows | Should -Be 1
        $trend.rowCount | Should -Be 3
        (Get-One -Trend $trend).count | Should -Be 3
    }
}

Describe 'Get-ScoreTrend: fewer than MinDrills points never give a direction' {

    It 'gives insufficient-history for <Count> points with the default of 3' -ForEach @(@{ Count = 1 }, @{ Count = 2 }) {
        $trend = Get-ScoreTrend -Rows @(New-Series -Value @(1..$Count | ForEach-Object { 100 * $_ }))
        (Get-One -Trend $trend).direction | Should -BeExactly 'insufficient-history'
    }

    It 'gives a direction from 3 points: the boundary of the default' {
        $trend = Get-ScoreTrend -Rows @(New-Series -Value 100, 100, 200)
        (Get-One -Trend $trend).direction | Should -BeExactly 'worsening'
    }

    It 'follows MinDrills: 3 points with MinDrills 4 give insufficient-history, 4 points give a direction' {
        (Get-One -Trend (Get-ScoreTrend -Rows @(New-Series -Value 100, 100, 200) -MinDrills 4)).direction | Should -BeExactly 'insufficient-history'
        (Get-One -Trend (Get-ScoreTrend -Rows @(New-Series -Value 100, 100, 100, 200) -MinDrills 4)).direction | Should -BeExactly 'worsening'
    }

    It 'counts a point that has no value as a drill for MinDrills, and still needs an earlier value to compare' {
        $trend = Get-ScoreTrend -Rows @(New-Series -Value $null, $null, 100)
        $one = Get-One -Trend $trend
        $one.count | Should -Be 3
        $one.latest | Should -Be 100
        $null -eq $one.median | Should -BeTrue
        $one.earlier | Should -Be 0
        $one.direction | Should -BeExactly 'insufficient-history'
    }

    It 'gives insufficient-history, no latest and no median when no point has a value' {
        $one = Get-One -Trend (Get-ScoreTrend -Rows @(New-Series -Value $null, $null, $null, $null))
        $one.count | Should -Be 4
        $one.unknownCount | Should -Be 4
        $null -eq $one.latest | Should -BeTrue
        $null -eq $one.median | Should -BeTrue
        $one.direction | Should -BeExactly 'insufficient-history'
    }
}

Describe 'Get-ScoreTrend: the direction' {

    It 'is <Direction> when <Case>, with the median 100 and the tolerance 10' -ForEach $script:Boundary {
        $trend = Get-ScoreTrend -Rows @(New-Series -Value 100, 100, 100, $Latest -Metric $Metric)
        (Get-One -Trend $trend -Metric $Metric).direction | Should -BeExactly $Direction
    }

    It 'is <Direction> for <Case>, with the median 100 and the tolerance 10' -ForEach $script:ConfidenceBoundary {
        $rows = @(foreach ($i in 0..3) { New-TelemetryTrendRow -Day $i -Confidence $(if ($i -lt 3) { 100 } else { $Latest }) })
        (Get-One -Trend (Get-ScoreTrend -Rows $rows) -Workload 'drill' -Metric 'confidence').direction | Should -BeExactly $Direction
    }

    It 'follows TolerancePercent: the latest 130 against the median 100 is stable at 30, worsening at 29.9 and stable at 31' -ForEach @(@{ Tolerance = 30; Direction = 'stable' }, @{ Tolerance = 29.9; Direction = 'worsening' }, @{ Tolerance = 31; Direction = 'stable' }) {
        (Get-One -Trend (Get-ScoreTrend -Rows @(New-Series -Value 100, 100, 100, 130) -TolerancePercent $Tolerance)).direction | Should -BeExactly $Direction
    }

    It 'compares with the decimal arithmetic: a margin of 0.33 is exact, where doubles are not' {
        (Get-One -Trend (Get-ScoreTrend -Rows @(New-Series -Value 3.3, 3.3, 3.3, 3.63))).direction | Should -BeExactly 'stable'
        (Get-One -Trend (Get-ScoreTrend -Rows @(New-Series -Value 3.3, 3.3, 3.3, 3.631))).direction | Should -BeExactly 'worsening'
    }

    It 'takes the median of an even number of earlier points as the mean of the two middle ones' {
        $one = Get-One -Trend (Get-ScoreTrend -Rows @(New-Series -Value 100, 200, 150, 50, 999))
        $one.earlier | Should -Be 4
        $one.median | Should -Be 125
        $one = Get-One -Trend (Get-ScoreTrend -Rows @(New-Series -Value 100, 200, 999))
        $one.median | Should -Be 150
    }

    It 'takes the median of an odd number of earlier points as the middle one, in whatever order they came' {
        $one = Get-One -Trend (Get-ScoreTrend -Rows @(New-Series -Value 900, 100, 500, 5000))
        $one.median | Should -Be 500
        $one.latest | Should -Be 5000
    }

    It 'never divides by a median of 0: a positive latest is worsening for a rto and a zero latest is stable' {
        (Get-One -Trend (Get-ScoreTrend -Rows @(New-Series -Value 0, 0, 0, 5))).direction | Should -BeExactly 'worsening'
        (Get-One -Trend (Get-ScoreTrend -Rows @(New-Series -Value 0, 0, 0, 0))).direction | Should -BeExactly 'stable'
        (Get-One -Trend (Get-ScoreTrend -Rows @(New-Series -Value 0, 0, 0, 5) -TolerancePercent 0)).direction | Should -BeExactly 'worsening'
    }

    It 'treats a median of 0 for the confidence the other way round: a positive latest is improving' {
        $rows = @(foreach ($i in 0..3) { New-TelemetryTrendRow -Day $i -Confidence $(if ($i -lt 3) { 0 } else { 5 }) })
        (Get-One -Trend (Get-ScoreTrend -Rows $rows) -Workload 'drill' -Metric 'confidence').direction | Should -BeExactly 'improving'
    }

    It 'takes a zero latest against a positive median as improving for a rto and as worsening for the confidence' {
        (Get-One -Trend (Get-ScoreTrend -Rows @(New-Series -Value 100, 100, 100, 0))).direction | Should -BeExactly 'improving'
        $rows = @(foreach ($i in 0..3) { New-TelemetryTrendRow -Day $i -Confidence $(if ($i -lt 3) { 80 } else { 0 }) })
        (Get-One -Trend (Get-ScoreTrend -Rows $rows) -Workload 'drill' -Metric 'confidence').direction | Should -BeExactly 'worsening'
    }

    It 'is stable for a series that does not move, and uses the earlier points, not the latest one, for the median' {
        $one = Get-One -Trend (Get-ScoreTrend -Rows @(New-Series -Value 100, 100, 100, 100))
        $one.median | Should -Be 100
        $one.direction | Should -BeExactly 'stable'
    }
}

Describe 'Get-ScoreTrend: the window' {

    It 'uses the last 10 points by default: 11 points give a count of 10 and drop the oldest' {
        $one = Get-One -Trend (Get-ScoreTrend -Rows @(New-Series -Value (@(5000) + @(1..10 | ForEach-Object { 100 }))))
        $one.count | Should -Be 10
        $one.earlier | Should -Be 9
        $one.median | Should -Be 100
        $one.direction | Should -BeExactly 'stable'
    }

    It 'keeps the oldest point in when exactly Window points exist, and not one more' -ForEach @(@{ Window = 4 }, @{ Window = 10 }) {
        $values = @(5000) + @(2..$Window | ForEach-Object { 100 })
        $one = Get-One -Trend (Get-ScoreTrend -Rows @(New-Series -Value $values) -Window $Window)
        $one.count | Should -Be $Window
        $one.median | Should -Be 100
        $one.earlier | Should -Be ($Window - 1)
        $more = Get-One -Trend (Get-ScoreTrend -Rows @(New-Series -Value (@(5000) + $values)) -Window $Window)
        $more.count | Should -Be $Window
        $more.median | Should -Be 100
    }

    It 'takes the window of the points of one series, not of all the rows' {
        $rows = @(foreach ($i in 0..5) { New-TelemetryTrendRow -Day $i -Rto @(@{ w = 'web'; v = 100 }) -Rpo @(@{ w = 'db'; v = $(if ($i -lt 3) { $null } else { 100 }) }) })
        $trend = Get-ScoreTrend -Rows $rows -Window 4
        (Get-One -Trend $trend -Workload 'web' -Metric 'rto').count | Should -Be 4
        (Get-One -Trend $trend -Workload 'db' -Metric 'rpo').count | Should -Be 4
        (Get-One -Trend $trend -Workload 'db' -Metric 'rpo').unknownCount | Should -Be 1
    }

    It 'counts the missed points and the points without a value inside the window only' {
        $rows = @(foreach ($i in 0..5) { New-TelemetryTrendRow -Day $i -Rto @(@{ w = 'web'; v = $(if ($i -eq 0) { 9 } elseif ($i -eq 4) { $null } else { 100 }); verdict = $(if ($i -eq 0 -or $i -eq 5) { 'missed' } elseif ($i -eq 4) { 'unknown' } else { 'met' }) }) })
        $one = Get-One -Trend (Get-ScoreTrend -Rows $rows -Window 5)
        $one.count | Should -Be 5
        $one.missedCount | Should -Be 1
        $one.unknownCount | Should -Be 1
    }
}

Describe 'Get-ScoreTrend: a point without a value' {

    It 'counts an unknown point, skips it for latest and for the median of the earlier points' {
        $one = Get-One -Trend (Get-ScoreTrend -Rows @(New-Series -Value 100, 100, 100, 150, $null))
        $one.count | Should -Be 5
        $one.unknownCount | Should -Be 1
        $one.latest | Should -Be 150
        $one.median | Should -Be 100
        $one.earlier | Should -Be 3
        $one.direction | Should -BeExactly 'worsening'
    }

    It 'gives an unknown point no value even when the object holds a number (a lower bound or an estimate)' {
        $rows = @(foreach ($i in 0..3) { New-TelemetryTrendRow -Day $i -Rto @(@{ w = 'web'; v = $(if ($i -eq 3) { 99999 } else { 100 }); verdict = $(if ($i -eq 3) { 'unknown' } else { 'met' }) }) })
        $one = Get-One -Trend (Get-ScoreTrend -Rows $rows)
        $one.latest | Should -Be 100
        $one.unknownCount | Should -Be 1
        $one.direction | Should -BeExactly 'stable'
    }

    It 'gives no point to a row whose column is null, and counts nothing unreadable' {
        $rows = @((New-Series -Value 100, 100, 100) + @(New-TelemetryTrendRow -Day 9))
        $trend = Get-ScoreTrend -Rows $rows
        (Get-One -Trend $trend).count | Should -Be 3
        $trend.unreadable | Should -Be 0
        $trend.rowCount | Should -Be 4
    }

    It 'counts a confidence that is null as a point without a value' {
        $rows = @(foreach ($i in 0..3) { New-TelemetryTrendRow -Day $i -Confidence $(if ($i -eq 2) { $null } else { 90 }) })
        $one = Get-One -Trend (Get-ScoreTrend -Rows $rows) -Workload 'drill' -Metric 'confidence'
        $one.count | Should -Be 4
        $one.unknownCount | Should -Be 1
    }
}

Describe 'Get-ScoreTrend: workloads, metrics and their order' {

    It 'gives the workload drill to a point whose object has no byWorkload list, and to the confidence' {
        $rows = @(foreach ($i in 0..3) { New-TelemetryTrendRow -Day $i -Rto @(@{ w = 'ignored'; v = 100 }) -DrillLevel })
        $trend = Get-ScoreTrend -Rows $rows
        (@($trend.series | ForEach-Object { '{0}/{1}' -f $_.workload, $_.metric }) -join ',') | Should -BeExactly 'drill/confidence,drill/rto'
    }

    It 'gives one series to each workload of byWorkload and none to the drill-level numbers' {
        $rows = @(foreach ($i in 0..3) { New-TelemetryTrendRow -Day $i -Rto @(@{ w = 'web'; v = 100 }, @{ w = 'db'; v = 200 }) })
        $trend = Get-ScoreTrend -Rows $rows
        (@($trend.series | ForEach-Object { '{0}/{1}' -f $_.workload, $_.metric }) -join ',') | Should -BeExactly 'db/rto,drill/confidence,web/rto'
    }

    It 'orders the series by workload and then by metric, both ordinal: a capital before a small letter, confidence before rpo before rto' {
        $rows = @(foreach ($i in 0..3) { New-TelemetryTrendRow -Day $i -Rto @(@{ w = 'a'; v = 1 }, @{ w = 'B'; v = 1 }, @{ w = 'web'; v = 1 }) -Rpo @(@{ w = 'a'; v = 1 }, @{ w = 'web'; v = 1 }) })
        $trend = Get-ScoreTrend -Rows $rows
        (@($trend.series | ForEach-Object { '{0}/{1}' -f $_.workload, $_.metric }) -join ',') | Should -BeExactly 'B/rto,a/rpo,a/rto,drill/confidence,web/rpo,web/rto'
    }

    It 'sorts a workload that is the start of another before it: a before ab' {
        $rows = @(foreach ($i in 0..3) { New-TelemetryTrendRow -Day $i -Rto @(@{ w = 'ab'; v = 1 }, @{ w = 'a'; v = 1 }) })
        $trend = Get-ScoreTrend -Rows $rows
        (@($trend.series | ForEach-Object { $_.workload } | Select-Object -Unique) -join ',') | Should -BeExactly 'a,ab,drill'
    }

    It 'counts a label that cannot be used (<Case>) under unreadable and gives it no series' -ForEach $script:BadLabel {
        $rows = @(foreach ($i in 0..3) { New-TelemetryTrendRow -Day $i -Rto @(@{ w = 'web'; v = 100 }, @{ w = $Label; v = 100 }) })
        $trend = Get-ScoreTrend -Rows $rows
        $trend.unreadable | Should -Be 4
        (@($trend.series | ForEach-Object { $_.workload }) -join ',') | Should -BeExactly 'drill,web'
        (ConvertTo-Json -InputObject $trend -Depth 10) | Should -Not -Match '3f2504e0|a/b'
    }

    It 'reads at most 50 workloads of a list' {
        $rows = @(foreach ($i in 0..3) { New-TelemetryTrendRow -Day $i -Rto @(1..60 | ForEach-Object { @{ w = ('w{0:000}' -f $_); v = 10 } }) })
        $trend = Get-ScoreTrend -Rows $rows
        @($trend.series | Where-Object { $_.metric -ceq 'rto' }).Count | Should -Be 50
    }

    It 'keeps a workload that only some rows name: its points are its own' {
        $rows = @(
            (New-TelemetryTrendRow -Day 0 -Rto @(@{ w = 'web'; v = 100 }))
            (New-TelemetryTrendRow -Day 1 -Rto @(@{ w = 'web'; v = 100 }, @{ w = 'db'; v = 50 }))
            (New-TelemetryTrendRow -Day 2 -Rto @(@{ w = 'web'; v = 100 }, @{ w = 'db'; v = 50 }))
            (New-TelemetryTrendRow -Day 3 -Rto @(@{ w = 'web'; v = 100 }, @{ w = 'db'; v = 50 }))
        )
        $trend = Get-ScoreTrend -Rows $rows
        (Get-One -Trend $trend -Workload 'web').count | Should -Be 4
        (Get-One -Trend $trend -Workload 'db').count | Should -Be 3
    }
}

Describe 'Get-ScoreTrend: the forms of the rows' {

    It 'reads the measured objects as <Form>' -ForEach $script:Form {
        $rows = @(foreach ($i in 0..3) { if ($Json) { New-TelemetryTrendRow -Day $i -Rto @(@{ w = 'web'; v = 100 + $i }) -AsJson } else { New-TelemetryTrendRow -Day $i -Rto @(@{ w = 'web'; v = 100 + $i }) } })
        $one = Get-One -Trend (Get-ScoreTrend -Rows $rows)
        $one.count | Should -Be 4
        $one.latest | Should -Be 103
        $one.median | Should -Be 101
    }

    It 'reads rows that are dictionaries and objects that ConvertFrom-Json made' {
        $object = New-TelemetryTrendRow -Day 0 -Rto @(@{ w = 'web'; v = 100 })
        $json = ConvertTo-Json -InputObject (@($object, (New-TelemetryTrendRow -Day 1 -Rto @(@{ w = 'web'; v = 100 })), (New-TelemetryTrendRow -Day 2 -Rto @(@{ w = 'web'; v = 100 })))) -Depth 10
        $asHashtable = ConvertFrom-Json -InputObject $json -Depth 20 -AsHashtable
        $asObject = ConvertFrom-Json -InputObject $json -Depth 20
        (Get-One -Trend (Get-ScoreTrend -Rows $asHashtable)).count | Should -Be 3
        (Get-One -Trend (Get-ScoreTrend -Rows $asObject)).count | Should -Be 3
    }

    It 'reads TimeGenerated as <Kind> and orders the rows by the instant' -ForEach $script:Kind {
        $make = {
            param([int]$Day, [object]$Value)
            $row = New-TelemetryTrendRow -Day $Day -Rto @(@{ w = 'web'; v = $Value })
            $utc = $row.TimeGenerated
            $row.TimeGenerated = switch ($Kind) {
                'Utc' { $utc }
                'Local' { $utc.ToLocalTime() }
                'Unspecified' { [datetime]::SpecifyKind($utc, [System.DateTimeKind]::Unspecified) }
                'DateTimeOffset' { [datetimeoffset]::new($utc) }
                'text with Z' { $utc.ToString("yyyy-MM-dd'T'HH:mm:ss'Z'", [cultureinfo]::InvariantCulture) }
                'text with no zone' { $utc.ToString("yyyy-MM-dd'T'HH:mm:ss", [cultureinfo]::InvariantCulture) }
            }
            $row
        }
        $rows = @((& $make 3 500), (& $make 0 100), (& $make 2 100), (& $make 1 100))
        $one = Get-One -Trend (Get-ScoreTrend -Rows $rows)
        $one.latest | Should -Be 500
        $one.median | Should -Be 100
        $one.direction | Should -BeExactly 'worsening'
    }

    It 'orders two rows of one instant by their key, so that the order of the input never matters' {
        $a = New-TelemetryTrendRow -Day 3 -Rto @(@{ w = 'web'; v = 100 })
        $b = New-TelemetryTrendRow -Day 3 -Rto @(@{ w = 'web'; v = 900 })
        $a.ValidationId = 'val-a'
        $b.ValidationId = 'val-b'
        $rows = @((New-Series -Value 100, 100, 100) + @($a, $b))
        $first = (Get-One -Trend (Get-ScoreTrend -Rows $rows)).latest
        $second = (Get-One -Trend (Get-ScoreTrend -Rows @($rows[0..2] + @($b, $a)))).latest
        $first | Should -Be 900
        $second | Should -Be $first
    }

    It 'counts a measured object that cannot be read (<Case>) under unreadable and gives it no point' -ForEach $script:UnreadableMeasured {
        $rows = @((New-Series -Value 100, 100, 100) + @((New-TelemetryTrendRow -Day 9)))
        $rows[3].MeasuredRto = $Value
        $trend = Get-ScoreTrend -Rows $rows
        $trend.unreadable | Should -Be 1
        (Get-One -Trend $trend).count | Should -Be 3
    }

    It 'counts a confidence that cannot be read under unreadable' -ForEach @(@{ Case = 'a text'; Value = '90' }, @{ Case = 'a negative number'; Value = -5 }, @{ Case = 'a boolean'; Value = $true }) {
        $rows = @(foreach ($i in 0..3) { New-TelemetryTrendRow -Day $i -Confidence $(if ($i -eq 2) { $Value } else { 90 }) })
        $trend = Get-ScoreTrend -Rows $rows
        $trend.unreadable | Should -Be 1
        (Get-One -Trend $trend -Workload 'drill' -Metric 'confidence').count | Should -Be 3
    }
}

Describe 'Get-ScoreTrend: the surface and the purity of the library' {

    It 'exports exactly Get-ScoreTrend and Invoke-ScoreTrend, and Get-ScoreTrend has the parameters Rows, Window, MinDrills and TolerancePercent' {
        $module = Get-Module -Name 'ScoreTrend'
        (@($module.ExportedCommands.Keys | Sort-Object) -join ',') | Should -BeExactly 'Get-ScoreTrend,Invoke-ScoreTrend'
        $own = @((Get-Command -Name 'Get-ScoreTrend').Parameters.Keys | Where-Object { $_ -cnotin [System.Management.Automation.Cmdlet]::CommonParameters })
        (@($own | Sort-Object) -join ',') | Should -BeExactly 'MinDrills,Rows,TolerancePercent,Window'
    }

    It 'uses the defaults 10, 3 and 10' {
        $trend = Get-ScoreTrend -Rows @()
        $trend.window | Should -Be 10
        $trend.minDrills | Should -Be 3
        $trend.tolerancePercent | Should -Be 10
    }

    It 'refuses a <Name> outside its range' -ForEach @(@{ Name = 'Window'; Value = 0 }, @{ Name = 'Window'; Value = 1001 }, @{ Name = 'MinDrills'; Value = 0 }, @{ Name = 'MinDrills'; Value = 1001 }, @{ Name = 'TolerancePercent'; Value = -1 }, @{ Name = 'TolerancePercent'; Value = 1001 }) {
        $arguments = @{ Rows = @(); $Name = $Value }
        { Get-ScoreTrend @arguments } | Should -Throw
    }

    It 'has no call that reaches Azure, the network, a process, the host or a file, anywhere in the library, and no call of the door, the clock or the result builder in the functions that compute the trend' {
        $tree = [System.Management.Automation.Language.Parser]::ParseInput($script:ModuleText, [ref]$null, [ref]$null)
        $function = @($tree.FindAll({ param($node) $node -is [System.Management.Automation.Language.FunctionDefinitionAst] }, $true))
        $run = @('Invoke-ScoreTrend', 'New-TrendResult', 'Get-TrendNow')
        $called = @($tree.FindAll({ param($node) $node -is [System.Management.Automation.Language.CommandAst] }, $true) | ForEach-Object { $_.GetCommandName() } | Where-Object { $null -ne $_ })
        foreach ($forbidden in @('az', 'Invoke-ScanAzRest', 'Invoke-RestMethod', 'Invoke-WebRequest', 'Start-Process', 'Write-Host', 'Get-Date', 'Get-Content', 'Set-Content', 'Out-File', 'Add-Content', 'Invoke-Expression', 'Get-AzAccessToken')) {
            @($called | Where-Object { [string]::Equals($_, $forbidden, [System.StringComparison]::OrdinalIgnoreCase) }).Count | Should -Be 0 -Because "no call to $forbidden"
        }
        foreach ($item in ($function | Where-Object { $_.Name -cnotin $run })) {
            $inside = @($item.FindAll({ param($node) $node -is [System.Management.Automation.Language.CommandAst] }, $true) | ForEach-Object { $_.GetCommandName() } | Where-Object { $null -ne $_ })
            foreach ($forbidden in @('Invoke-ScanLogQuery', 'Get-TrendNow', 'New-StageModuleResult', 'Test-StageModuleResult')) {
                @($inside | Where-Object { [string]::Equals($_, $forbidden, [System.StringComparison]::OrdinalIgnoreCase) }).Count | Should -Be 0 -Because "$($item.Name) is pure and calls no $forbidden"
            }
        }
    }

    It 'reads the clock in one function only, Get-TrendNow, and reaches the door from one place only: one call in Invoke-ScoreTrend' {
        $tree = [System.Management.Automation.Language.Parser]::ParseInput($script:ModuleText, [ref]$null, [ref]$null)
        $clock = @($tree.FindAll({ param($node) $node -is [System.Management.Automation.Language.MemberExpressionAst] -and $node.Static -and $node.Expression -is [System.Management.Automation.Language.TypeExpressionAst] -and $node.Expression.TypeName.Name -cmatch '^(System\.)?(datetime|DateTime|datetimeoffset|DateTimeOffset)$' -and $node.Member.Extent.Text -cmatch '^(UtcNow|Now|Today)$' }, $true))
        $clock | Should -HaveCount 1
        $owner = $clock[0].Parent
        while ($null -ne $owner -and $owner -isnot [System.Management.Automation.Language.FunctionDefinitionAst]) { $owner = $owner.Parent }
        $owner.Name | Should -BeExactly 'Get-TrendNow'
        $door = @($tree.FindAll({ param($node) $node -is [System.Management.Automation.Language.CommandAst] -and $node.GetCommandName() -ceq 'Invoke-ScanLogQuery' }, $true))
        $door | Should -HaveCount 1
        $caller = $door[0].Parent
        while ($null -ne $caller -and $caller -isnot [System.Management.Automation.Language.FunctionDefinitionAst]) { $caller = $caller.Parent }
        $caller.Name | Should -BeExactly 'Invoke-ScoreTrend'
    }

    It 'sets strict mode and gives every function CmdletBinding' {
        $tree = [System.Management.Automation.Language.Parser]::ParseInput($script:ModuleText, [ref]$null, [ref]$null)
        $script:ModuleText | Should -Match 'Set-StrictMode -Version Latest'
        $functions = @($tree.FindAll({ param($node) $node -is [System.Management.Automation.Language.FunctionDefinitionAst] }, $true))
        $functions.Count | Should -BeGreaterThan 5
        foreach ($function in $functions) { @($function.Body.ParamBlock.Attributes | ForEach-Object { $_.TypeName.Name }) | Should -Contain 'CmdletBinding' -Because $function.Name }
    }

    It 'is ASCII text' {
        @([char[]]$script:ModuleText | Where-Object { [int]$_ -gt 126 }).Count | Should -Be 0
    }

    It 'repeats no workload label that it refuses and no value of a row in its result' {
        $rows = @(foreach ($i in 0..3) { New-TelemetryTrendRow -Day $i -Rto @(@{ w = 'CANARY/WORKLOAD'; v = 100 }) })
        $rows[0].MeasuredRpo = 'CANARY-JSON-TEXT'
        (ConvertTo-Json -InputObject (Get-ScoreTrend -Rows $rows) -Depth 10) | Should -Not -Match 'CANARY'
    }
}
