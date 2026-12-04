#Requires -Version 7.4

# The corroboration proof of the optional signals: the three REAL modules run over the fake of the wrapper (two pages of Advisor, the secure score, a benchmark file), their REAL results
# go to the REAL engine (Get-ScoreV2) with the input of a case, with and without them, with one of them in gate mode with a high finding, and every member of the result except corroboration has to be the
# same: the numbers, the grade, the verdict, the dimensions, the caps and the reasons. corroboration[] lists the three, by module id, with the coverage word and the finding counts of the real results. A
# control shows that the comparison can fail: a module of the stage restore with the same finding does change the result.

BeforeAll {
    . (Join-Path $PSScriptRoot 'ScoreSignalsTestSupport.ps1')
    . (Join-Path $PSScriptRoot 'ScoreV2TestSupport.ps1')
    $script:Import = Import-SignalModule -Orchestrator
    $script:ScoreImport = Import-ScoreV2Module
    $script:AdvisorRoute = '/providers/Microsoft\.Advisor/recommendations$'
    $script:ScoreRoute = '/providers/Microsoft\.Security/secureScores$'

    function Get-SignalRealResult {
        # The real results of the three modules over the fake: Advisor reads two pages, the secure score one, the benchmark module the file of the fixture.
        [CmdletBinding()]
        [OutputType([pscustomobject])]
        param([Parameter(Mandatory)][hashtable]$Fake, [Parameter(Mandatory)][string]$Folder)

        Add-SignalRoute -Fake $Fake -Path $script:AdvisorRoute -Parameter @{ '$filter' = 'HighAvailability' } -Json (Get-SignalFixtureText -Name 'advisor-page1.json')
        Add-SignalRoute -Fake $Fake -Path $script:AdvisorRoute -Parameter @{ '$skiptoken' = '^res-90$' } -Json (Get-SignalFixtureText -Name 'advisor-page2.json')
        Add-SignalRoute -Fake $Fake -Path $script:ScoreRoute -Json (Get-SignalFixtureText -Name 'securescore-list.json')
        $context = New-SignalContext -ArtifactsDir (Join-Path $Folder 'artifacts')
        $file = New-SignalBenchmarkFile -Folder $Folder
        [pscustomobject]@{
            Advisor     = Invoke-AdvisorSignal -Context $context -Options @{}
            SecureScore = Invoke-SecureScoreSignal -Context $context -Options @{}
            Wara        = Invoke-WaraBenchmark -Context $context -Options @{ resultPath = $file }
        }
    }

    function Invoke-SignalEngine {
        # Get-ScoreV2 over the input of a case, with more stage results at the end of the list.
        [CmdletBinding()]
        [OutputType([pscustomobject])]
        param([Parameter(Mandatory)][string]$Case, [AllowEmptyCollection()][object[]]$Add = @())

        $argument = Get-ScoreV2Argument -Case (Read-ScoreFixture -Name $Case -Kind input -As json)
        $argument['StageResults'] = [object[]](@($argument['StageResults']) + @($Add))
        Get-ScoreV2 @argument
    }

    function Get-SignalEngineText {
        # The result of the engine as JSON text without the member that is allowed to differ.
        [CmdletBinding()]
        [OutputType([string])]
        param([Parameter(Mandatory)][pscustomobject]$Result)

        ConvertTo-Json -InputObject ($Result | Select-Object -ExcludeProperty corroboration) -Depth 30
    }

    function Copy-SignalResult {
        # A deep copy of a result as a tree that a test can change (a result that was read back from its file has this shape).
        [CmdletBinding()]
        param([Parameter(Mandatory)][pscustomobject]$Result)

        ConvertFrom-Json -InputObject (ConvertTo-Json -InputObject $Result -Depth 30) -Depth 30
    }
}

AfterAll {
    Remove-ScoreV2Module -State $script:ScoreImport
    Remove-SignalModule -State $script:Import
}

Describe 'the corroboration proof: the real results of the three modules and the real engine' {

    BeforeEach {
        $script:Fake = New-SignalFake
        $script:Folder = Join-Path $TestDrive ('proof-' + [guid]::NewGuid().ToString('N'))
        [void][System.IO.Directory]::CreateDirectory($script:Folder)
        Mock Invoke-ScanAzRest -ModuleName ScoreSignals -MockWith { Set-StrictMode -Off; Invoke-SignalFakeRest -Fake $script:Fake -Context $Context -Uri $Uri -Method $Method -Body $Body -UriParameter $UriParameter -Headers $Headers -Resource $Resource }
        Mock Get-SignalNow -ModuleName ScoreSignals -MockWith { [datetimeoffset]::new(2026, 11, 12, 6, 0, 0, [timespan]::Zero) }
        $script:Real = Get-SignalRealResult -Fake $script:Fake -Folder $script:Folder
    }

    It 'gets three real results that the engine can read: valid under the stage-result contract, the stage score, the three ids of corroborationModules' {
        $definition = ConvertFrom-Json -InputObject ([System.IO.File]::ReadAllText((Join-Path (Get-SignalRepoRoot) 'tests' 'scoring' 'fixtures' 'score' 'definition.json'))) -Depth 20
        $all = @($script:Real.Advisor, $script:Real.SecureScore, $script:Real.Wara)
        foreach ($result in $all) {
            (Test-StageModuleResult -Result $result).Valid | Should -BeTrue
            $result.stage | Should -BeExactly 'score'
            $result.module.id | Should -BeIn @($definition.corroborationModules)
        }
        @($all | ForEach-Object { $_.module.id } | Sort-Object) | Should -Be @($definition.corroborationModules | Sort-Object)
        $script:Fake.Calls.Count | Should -Be 3 -Because 'two pages of Advisor and one of the secure scores'
    }

    It 'gives the same result without them and with them, except corroboration, for <Case>' -ForEach @(
        @{ Case = 's01-all-complete-pass' }
        @{ Case = 's02-partial-coverage' }
        @{ Case = 's04-missed-rto-cap' }
        @{ Case = 's06-gate-high-finding' }
    ) {
        $without = Invoke-SignalEngine -Case $Case
        $with = Invoke-SignalEngine -Case $Case -Add @($script:Real.Advisor, $script:Real.SecureScore, $script:Real.Wara)
        Get-SignalEngineText -Result $with | Should -BeExactly (Get-SignalEngineText -Result $without)
        $with.overall | Should -Be $without.overall
        $with.overallResult | Should -BeExactly $without.overallResult
        $with.grade | Should -BeExactly $without.grade
        $with.pass | Should -Be $without.pass
        @($without.corroboration) | Should -HaveCount 0
        @($with.corroboration) | Should -HaveCount 3
    }

    It 'lists the three by module id, in the order of the ids, with the coverage word and the finding counts of the real results' {
        $with = Invoke-SignalEngine -Case 's01-all-complete-pass' -Add @($script:Real.Wara, $script:Real.Advisor, $script:Real.SecureScore)
        @($with.corroboration | ForEach-Object { $_.module }) | Should -Be @('advisor-signal', 'secure-score-signal', 'wara-benchmark')
        @($with.corroboration | ForEach-Object { $_.coverage }) | Should -Be @('complete', 'complete', 'partial')
        $count = @{}
        foreach ($entry in $with.corroboration) { $count[$entry.module] = $entry.findingCounts }
        foreach ($name in 'advisor-signal', 'secure-score-signal', 'wara-benchmark') {
            @($count[$name].PSObject.Properties.Name) | Should -Be @('critical', 'high', 'medium', 'low', 'info')
            $count[$name].critical | Should -Be 0
            $count[$name].high | Should -Be 0
        }
        @($count['advisor-signal'].medium, $count['advisor-signal'].low, $count['advisor-signal'].info) | Should -Be @(2, 2, 1)
        @($count['secure-score-signal'].medium, $count['secure-score-signal'].low, $count['secure-score-signal'].info) | Should -Be @(0, 0, 1)
        @($count['wara-benchmark'].medium, $count['wara-benchmark'].low, $count['wara-benchmark'].info) | Should -Be @(1, 1, 1)
    }

    It 'gives the same output for every order of the three results' {
        $first = Invoke-SignalEngine -Case 's02-partial-coverage' -Add @($script:Real.Advisor, $script:Real.SecureScore, $script:Real.Wara)
        $second = Invoke-SignalEngine -Case 's02-partial-coverage' -Add @($script:Real.Wara, $script:Real.SecureScore, $script:Real.Advisor)
        ConvertTo-Json -InputObject $second -Depth 30 | Should -BeExactly (ConvertTo-Json -InputObject $first -Depth 30)
    }

    It 'gives the same result when the results have been written to their files and read back, as the orchestrator hands them over' {
        $direct = Invoke-SignalEngine -Case 's01-all-complete-pass' -Add @($script:Real.Advisor, $script:Real.SecureScore, $script:Real.Wara)
        $back = @((Copy-SignalResult -Result $script:Real.Advisor), (Copy-SignalResult -Result $script:Real.SecureScore), (Copy-SignalResult -Result $script:Real.Wara))
        $viaFile = Invoke-SignalEngine -Case 's01-all-complete-pass' -Add $back
        ConvertTo-Json -InputObject $viaFile -Depth 30 | Should -BeExactly (ConvertTo-Json -InputObject $direct -Depth 30)
    }

    It 'is not moved by a result of one of them in gate mode, required, with a <Severity> finding (a thing that no shipped descriptor allows): <Case>' -ForEach @(
        @{ Case = 's01-all-complete-pass'; Severity = 'high' }
        @{ Case = 's01-all-complete-pass'; Severity = 'critical' }
        @{ Case = 's02-partial-coverage'; Severity = 'high' }
        @{ Case = 's04-missed-rto-cap'; Severity = 'critical' }
    ) {
        $without = Invoke-SignalEngine -Case $Case
        foreach ($name in 'Advisor', 'SecureScore', 'Wara') {
            $gated = Copy-SignalResult -Result $script:Real.$name
            $gated.mode = 'gate'
            $gated.required = $true
            $gated.findings = @($gated.findings) + @([pscustomobject]@{ id = 'x-1'; severity = $Severity; category = 'availability'; title = 'A finding that is above medium' })
            $others = @(@('Advisor', 'SecureScore', 'Wara') | Where-Object { $_ -cne $name } | ForEach-Object { $script:Real.$_ })
            $with = Invoke-SignalEngine -Case $Case -Add (@($gated) + $others)
            Get-SignalEngineText -Result $with | Should -BeExactly (Get-SignalEngineText -Result $without) -Because "the module $name in gate mode"
            $found = @($with.corroboration | Where-Object { $_.module -ceq $script:Real.$name.module.id })
            $found | Should -HaveCount 1
            $found[0].findingCounts.$Severity | Should -Be 1
        }
    }

    It 'is not moved by results that say unavailable, with a reason: the three in the states that the failures give' {
        $without = Invoke-SignalEngine -Case 's01-all-complete-pass'
        $script:Fake = New-SignalFake
        Add-SignalRoute -Fake $script:Fake -Path $script:AdvisorRoute -Status 403
        Add-SignalRoute -Fake $script:Fake -Path $script:ScoreRoute -Status 500
        $context = New-SignalContext -ArtifactsDir (Join-Path $script:Folder 'artifacts')
        $failed = @(
            (Invoke-AdvisorSignal -Context $context -Options @{})
            (Invoke-SecureScoreSignal -Context $context -Options @{})
            (Invoke-WaraBenchmark -Context $context -Options @{})
        )
        @($failed | ForEach-Object { $_.coverage.state } | Sort-Object -Unique) | Should -Be @('unavailable')
        $with = Invoke-SignalEngine -Case 's01-all-complete-pass' -Add $failed
        Get-SignalEngineText -Result $with | Should -BeExactly (Get-SignalEngineText -Result $without)
        @($with.corroboration | ForEach-Object { $_.coverage }) | Should -Be @('unavailable', 'unavailable', 'unavailable')
        @($with.corroboration | ForEach-Object { $_.findingCounts.info }) | Should -Be @(1, 0, 0)
    }

    It 'lists no stage-score result of another module id as corroboration, whatever else it says' {
        $other = Copy-SignalResult -Result $script:Real.SecureScore
        $other.module.id = 'rto-collector'
        $with = Invoke-SignalEngine -Case 's01-all-complete-pass' -Add @($script:Real.Advisor, $other)
        @($with.corroboration | ForEach-Object { $_.module }) | Should -Be @('advisor-signal')
    }

    It 'can fail: a module of the stage restore with a finding above medium does change the result, so that the comparison above is not one that cannot differ' {
        $without = Invoke-SignalEngine -Case 's01-all-complete-pass'
        $mover = Copy-SignalResult -Result $script:Real.Advisor
        $mover.stage = 'restore'
        $mover.module.id = 'restore-provider-two'
        $mover.mode = 'gate'
        $mover.required = $true
        $mover.findings = @([pscustomobject]@{ id = 'x-1'; severity = 'critical'; category = 'availability'; title = 'A finding that is above medium' })
        $with = Invoke-SignalEngine -Case 's01-all-complete-pass' -Add @($mover)
        Get-SignalEngineText -Result $with | Should -Not -BeExactly (Get-SignalEngineText -Result $without)
    }

    It 'can fail: the text of the comparison differs when the input differs' {
        $one = Invoke-SignalEngine -Case 's01-all-complete-pass'
        $two = Invoke-SignalEngine -Case 's04-missed-rto-cap'
        Get-SignalEngineText -Result $two | Should -Not -BeExactly (Get-SignalEngineText -Result $one)
    }
}
