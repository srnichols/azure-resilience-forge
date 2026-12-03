#Requires -Modules @{ ModuleName = 'Pester'; ModuleVersion = '5.5.0' }

<#
.SYNOPSIS
    scripts/Invoke-UnitTestSuite.ps1: one process, one Invoke-Pester call for each top-level folder, the order of one call, the counts of all the calls, the deal of the chunks to the shards, and exit 1 for any failure.
.DESCRIPTION
    A single call over the whole of tests/unit keeps the results and the script scope of every container until it ends, so its memory grows with the number of tests. The script calls Pester once for each
    top-level folder and keeps the one process, so that what an earlier folder leaves behind is still seen by a later one. The CI workflow runs the suite in shards: each shard is one process that runs the
    chunks it was dealt, in the order of the suite, and every chunk runs in exactly one shard. Each case runs the script in a child pwsh over a small tree of its own in TestDrive.

    The workflow is read as text, because the CI job installs only Pester and PSScriptAnalyzer and no YAML parser: the checks pin the few lines of ci-powershell.yml that the shards and the required check depend on.
#>

BeforeAll {
    $script:Script = (Resolve-Path (Join-Path $PSScriptRoot '..' '..' '..' 'scripts' 'Invoke-UnitTestSuite.ps1')).Path
    $script:RepoRoot = Split-Path -Parent (Split-Path -Parent $script:Script)
    $script:Pwsh = (Get-Process -Id $PID).Path
    $script:WorkflowText = Get-Content -LiteralPath (Join-Path $script:RepoRoot '.github' 'workflows' 'ci-powershell.yml') -Raw
    $script:RealUnit = Join-Path $script:RepoRoot 'tests' 'unit'
    $script:RealWeights = Join-Path $script:RepoRoot 'scripts' 'Invoke-UnitTestSuite.weights.json'

    function New-SuiteTree {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'The helper writes a small tree into the TestDrive of the test.')]
        param([Parameter(Mandatory)][string]$Root, [Parameter(Mandatory)][hashtable]$File)
        foreach ($relative in $File.Keys) {
            $full = Join-Path $Root $relative
            [void](New-Item -ItemType Directory -Path (Split-Path -Parent $full) -Force)
            Set-Content -LiteralPath $full -Value $File[$relative] -Encoding utf8
        }
    }

    function New-WeightFile {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'The helper writes a small file into the TestDrive of the test.')]
        param([Parameter(Mandatory)][string]$Path, [Parameter(Mandatory)][int]$Default, [hashtable]$Chunk = @{})
        Set-Content -LiteralPath $Path -Value (@{ default = $Default; chunks = $Chunk } | ConvertTo-Json) -Encoding utf8
        $Path
    }

    function Invoke-SuiteScript {
        param([Parameter(Mandatory)][string]$Root, [string[]]$Extra = @())
        $results = Join-Path $Root 'results'
        $output = & $script:Pwsh -NoProfile -File $script:Script -Path (Join-Path $Root 'unit') -ResultDirectory $results -Verbosity None @Extra 2>&1
        [pscustomobject]@{ ExitCode = $LASTEXITCODE; Text = @($output | ForEach-Object { [string]$_ }); Results = $results }
    }

    # The chunks that one shard lists, in the order of the suite, with the line that says how many there are and how long they are planned to take.
    function Get-ShardPlan {
        param([Parameter(Mandatory)][string]$Path, [Parameter(Mandatory)][int]$Count, [Parameter(Mandatory)][int]$Index, [Parameter(Mandatory)][string]$WeightFile)
        $output = & $script:Pwsh -NoProfile -File $script:Script -Path $Path -ShardCount $Count -ShardIndex $Index -WeightFile $WeightFile -ListOnly 2>&1
        $text = @($output | ForEach-Object { [string]$_ })
        $header = @($text | Where-Object { $_ -match '^Shard ' })[0]
        [pscustomobject]@{
            ExitCode = $LASTEXITCODE
            Text     = $text
            Header   = $header
            Planned  = if ($header -match 'planned (?<seconds>\d+) s$') { [int]$Matches['seconds'] } else { -1 }
            Chunk    = @($text | Where-Object { $_ -match '^  \S+ \(\d+ s\)$' } | ForEach-Object { ($_.Trim() -split ' ')[0] })
        }
    }

    # The jobs of the workflow as job id -> the text of its block, read without a YAML parser: a job is a key with two spaces of indentation under jobs:.
    function Get-WorkflowJob {
        param([Parameter(Mandatory)][string]$Text)
        $blocks = [ordered]@{}
        $current = $null
        $inJobs = $false
        foreach ($line in ($Text -split '\r?\n')) {
            if ($line -match '^jobs:\s*$') { $inJobs = $true; continue }
            if (-not $inJobs) { continue }
            if ($line -match '^\S') { break }
            if ($line -match '^  (?<id>[A-Za-z0-9_-]+):\s*$') { $current = $Matches['id']; $blocks[$current] = [System.Collections.Generic.List[string]]::new(); continue }
            if ($null -ne $current) { $blocks[$current].Add($line) }
        }
        $jobs = [ordered]@{}
        foreach ($id in $blocks.Keys) { $jobs[$id] = $blocks[$id] -join "`n" }
        $jobs
    }

    $script:Pass = "Describe 'x' { It 'passes' { `$true | Should -BeTrue } }"
}

Describe 'Invoke-UnitTestSuite.ps1' {

    It 'calls Pester once for each folder and file at the top, by name, and skips a folder with no test file' {
        $root = Join-Path $TestDrive 'order'
        New-SuiteTree -Root $root -File @{
            'unit/b/B.Tests.ps1'      = $script:Pass
            'unit/a/A.Tests.ps1'      = $script:Pass
            'unit/a/sub/A2.Tests.ps1' = $script:Pass
            'unit/C.Tests.ps1'        = $script:Pass
            'unit/empty/readme.txt'   = 'no test here'
        }
        $run = Invoke-SuiteScript -Root $root
        $run.ExitCode | Should -Be 0
        @($run.Text | Where-Object { $_ -match '^(?!Pester:)(\S+): Passed=' } | ForEach-Object { ($_ -split ':')[0] }) | Should -Be @('a', 'b', 'C.Tests.ps1')
        @(Get-ChildItem -LiteralPath $run.Results -Filter '*.xml' | Sort-Object Name | ForEach-Object { $_.Name }) | Should -Be @('001-a.xml', '002-b.xml', '003-C.xml')
        $run.Text | Should -Contain 'Pester: Passed=4 Failed=0 FailedBlocks=0 FailedContainers=0 Skipped=0 Result=Passed'
    }

    It 'keeps one process: what a folder leaves in the environment is seen by the next folder' {
        $root = Join-Path $TestDrive 'process'
        New-SuiteTree -Root $root -File @{
            'unit/a/A.Tests.ps1' = "Describe 'sets' { It 'leaves a value' { `$env:INVOKE_UNIT_TEST_SUITE_PROBE = 'left by a'; `$true | Should -BeTrue } }"
            'unit/b/B.Tests.ps1' = "Describe 'reads' { It 'sees it' { `$env:INVOKE_UNIT_TEST_SUITE_PROBE | Should -Be 'left by a' } }"
        }
        $run = Invoke-SuiteScript -Root $root
        $run.ExitCode | Should -Be 0
        $run.Text | Should -Contain 'Pester: Passed=2 Failed=0 FailedBlocks=0 FailedContainers=0 Skipped=0 Result=Passed'
    }

    It 'adds up the counts of all the calls, runs the folders after a failed one, names it, and exits 1' {
        $root = Join-Path $TestDrive 'failed'
        New-SuiteTree -Root $root -File @{
            'unit/a/A.Tests.ps1' = $script:Pass
            'unit/b/B.Tests.ps1' = "Describe 'x' {`n  It 'fails' { `$true | Should -BeFalse }`n  It 'passes' { `$true | Should -BeTrue }`n}"
            'unit/c/C.Tests.ps1' = $script:Pass
        }
        $run = Invoke-SuiteScript -Root $root
        $run.ExitCode | Should -Be 1
        $run.Text | Should -Contain 'Pester: Passed=3 Failed=1 FailedBlocks=0 FailedContainers=0 Skipped=0 Result=Failed'
        $run.Text | Should -Contain 'Failed in: b'
        @($run.Text | Where-Object { $_ -match '^c: Passed=1 ' }).Count | Should -Be 1
    }

    It 'exits 1 for an AfterAll that throws, which fails a block and leaves the count of failed tests at 0' {
        $root = Join-Path $TestDrive 'block'
        New-SuiteTree -Root $root -File @{
            'unit/d/D.Tests.ps1' = "Describe 'x' {`n  It 'passes' { `$true | Should -BeTrue }`n  AfterAll { throw 'the cleanup failed' }`n}"
        }
        $run = Invoke-SuiteScript -Root $root
        $run.ExitCode | Should -Be 1
        $run.Text | Should -Contain 'Pester: Passed=1 Failed=0 FailedBlocks=1 FailedContainers=0 Skipped=0 Result=Failed'
        $run.Text | Should -Contain 'Failed in: d'
    }

    It 'runs only the chunks that -Include names, in the same order' {
        $root = Join-Path $TestDrive 'include'
        New-SuiteTree -Root $root -File @{
            'unit/a/A.Tests.ps1'  = $script:Pass
            'unit/b1/B.Tests.ps1' = $script:Pass
            'unit/b2/B.Tests.ps1' = $script:Pass
            'unit/c/C.Tests.ps1'  = $script:Pass
        }
        $run = Invoke-SuiteScript -Root $root -Extra @('-Include', 'c,b*')
        $run.ExitCode | Should -Be 0
        @($run.Text | Where-Object { $_ -match '^(?!Pester:)(\S+): Passed=' } | ForEach-Object { ($_ -split ':')[0] }) | Should -Be @('b1', 'b2', 'c')
        $run.Text | Should -Contain 'Pester: Passed=3 Failed=0 FailedBlocks=0 FailedContainers=0 Skipped=0 Result=Passed'
    }

    It 'writes the result format that it is asked for: <Format>' -ForEach @(
        @{ Format = 'JUnitXml'; Start = '<testsuites' }
        @{ Format = 'NUnitXml'; Start = '<test-results' }
    ) {
        $root = Join-Path $TestDrive "format-$Format"
        New-SuiteTree -Root $root -File @{ 'unit/a/A.Tests.ps1' = $script:Pass }
        $run = Invoke-SuiteScript -Root $root -Extra @('-ResultFormat', $Format)
        $run.ExitCode | Should -Be 0
        (Get-Content -LiteralPath (Join-Path $run.Results '001-a.xml') -Raw) | Should -Match ([regex]::Escape($Start))
    }

    It 'exits 0 and says so when the folder is missing or holds no test file: <Case>' -ForEach @(
        @{ Case = 'missing'; Match = 'No .* directory: skipping' }
        @{ Case = 'no test file'; Match = 'No test file under .*: skipping' }
    ) {
        $root = Join-Path $TestDrive "none-$Case"
        if ($Case -ceq 'no test file') { New-SuiteTree -Root $root -File @{ 'unit/a/readme.txt' = 'nothing' } }
        else { [void](New-Item -ItemType Directory -Path $root -Force) }
        $run = Invoke-SuiteScript -Root $root
        $run.ExitCode | Should -Be 0
        @($run.Text | Where-Object { $_ -match $Match }).Count | Should -Be 1
    }

    It 'uses the Pester that the caller loaded when a newer one is on the module path' {
        $root = Join-Path $TestDrive 'loaded'
        New-SuiteTree -Root $root -File @{ 'unit/a/A.Tests.ps1' = $script:Pass }
        New-SuiteTree -Root (Join-Path $TestDrive 'modules') -File @{
            'Pester/99.0.0/Pester.psd1' = "@{ RootModule = 'Pester.psm1'; ModuleVersion = '99.0.0'; GUID = '00000000-0000-0000-0000-000000000001' }"
            'Pester/99.0.0/Pester.psm1' = "throw 'the newer Pester was imported'"
        }
        $loaded = Join-Path (Get-Module -Name Pester | Select-Object -First 1).ModuleBase 'Pester.psd1'
        $command = "`$env:PSModulePath = '$(Join-Path $TestDrive 'modules')' + [IO.Path]::PathSeparator + `$env:PSModulePath; Import-Module '$loaded'; & '$script:Script' -Path '$(Join-Path $root 'unit')' -ResultDirectory '$(Join-Path $root 'results')' -Verbosity None"
        $output = & $script:Pwsh -NoProfile -Command $command 2>&1
        $LASTEXITCODE | Should -Be 0 -Because (($output | ForEach-Object { [string]$_ }) -join ' | ')
        @($output | ForEach-Object { [string]$_ }) | Should -Contain 'Pester: Passed=1 Failed=0 FailedBlocks=0 FailedContainers=0 Skipped=0 Result=Passed'
    }

    # The workflow runs the suite in shards: each shard is one process that runs the chunks it was dealt, in the order of the suite. A chunk goes to the shard with the least
    # planned time so far, heaviest chunk first, so that the shards finish together. Every run of the script makes the same deal from the same tree.
    Context 'sharding' {

        It 'deals every chunk to exactly one shard' {
            $root = Join-Path $TestDrive 'deal'
            $names = 'a', 'b', 'c', 'd', 'e', 'f', 'g'
            $files = @{}
            foreach ($name in $names) { $files["unit/$name/$name.Tests.ps1"] = $script:Pass }
            New-SuiteTree -Root $root -File $files
            $weights = New-WeightFile -Path (Join-Path $TestDrive 'deal.json') -Default 10
            $dealt = foreach ($index in 1..3) { (Get-ShardPlan -Path (Join-Path $root 'unit') -Count 3 -Index $index -WeightFile $weights).Chunk }
            @($dealt | Sort-Object) | Should -Be $names
        }

        It 'balances the shards by weight, heaviest chunk first, and keeps the order of the suite inside a shard' {
            $root = Join-Path $TestDrive 'balance'
            $files = @{}
            foreach ($name in 'a', 'b', 'c', 'd') { $files["unit/$name/$name.Tests.ps1"] = $script:Pass }
            New-SuiteTree -Root $root -File $files
            $weights = New-WeightFile -Path (Join-Path $TestDrive 'balance.json') -Default 10 -Chunk @{ a = 90; b = 30; c = 30; d = 30 }
            $first = Get-ShardPlan -Path (Join-Path $root 'unit') -Count 2 -Index 1 -WeightFile $weights
            $second = Get-ShardPlan -Path (Join-Path $root 'unit') -Count 2 -Index 2 -WeightFile $weights
            $first.Chunk | Should -Be @('a')
            $second.Chunk | Should -Be @('b', 'c', 'd')
            $first.Header | Should -Be 'Shard 1 of 2: 1 of 4 chunks, planned 90 s'
            $second.Header | Should -Be 'Shard 2 of 2: 3 of 4 chunks, planned 90 s'
        }

        It 'counts a chunk that has no weight as the default weight, gives a tie to the lower shard and ignores the weight of a folder that is not there' {
            $root = Join-Path $TestDrive 'default'
            $files = @{}
            foreach ($name in 'a', 'b', 'c') { $files["unit/$name/$name.Tests.ps1"] = $script:Pass }
            New-SuiteTree -Root $root -File $files
            $weights = New-WeightFile -Path (Join-Path $TestDrive 'default.json') -Default 100 -Chunk @{ a = 100; later = 9999 }
            (Get-ShardPlan -Path (Join-Path $root 'unit') -Count 2 -Index 1 -WeightFile $weights).Chunk | Should -Be @('a', 'c')
            (Get-ShardPlan -Path (Join-Path $root 'unit') -Count 2 -Index 2 -WeightFile $weights).Chunk | Should -Be @('b')
        }

        It 'says that a shard has no chunk when there are more shards than chunks, runs nothing and exits 0' {
            $root = Join-Path $TestDrive 'more'
            New-SuiteTree -Root $root -File @{ 'unit/a/A.Tests.ps1' = $script:Pass; 'unit/b/B.Tests.ps1' = $script:Pass }
            $weights = New-WeightFile -Path (Join-Path $TestDrive 'more.json') -Default 10
            $run = Invoke-SuiteScript -Root $root -Extra @('-ShardCount', 4, '-ShardIndex', 4, '-WeightFile', $weights)
            $run.ExitCode | Should -Be 0
            $run.Text | Should -Contain 'No chunk for shard 4 of 4: skipping'
            Test-Path -LiteralPath $run.Results | Should -BeFalse
        }

        It 'refuses a shard index above the shard count' {
            $root = Join-Path $TestDrive 'index'
            New-SuiteTree -Root $root -File @{ 'unit/a/A.Tests.ps1' = $script:Pass }
            $weights = New-WeightFile -Path (Join-Path $TestDrive 'index.json') -Default 10
            $run = Invoke-SuiteScript -Root $root -Extra @('-ShardCount', 2, '-ShardIndex', 3, '-WeightFile', $weights)
            $run.ExitCode | Should -Not -Be 0
            ($run.Text -join "`n") | Should -Match 'ShardIndex 3 is above ShardCount 2'
        }

        It 'runs the chunks of its shard and only those' {
            $root = Join-Path $TestDrive 'run'
            New-SuiteTree -Root $root -File @{
                'unit/a/A.Tests.ps1' = $script:Pass
                'unit/b/B.Tests.ps1' = $script:Pass
                'unit/c/C.Tests.ps1' = $script:Pass
            }
            $weights = New-WeightFile -Path (Join-Path $TestDrive 'run.json') -Default 10 -Chunk @{ a = 50; b = 20; c = 20 }
            $run = Invoke-SuiteScript -Root $root -Extra @('-ShardCount', 2, '-ShardIndex', 2, '-WeightFile', $weights)
            $run.ExitCode | Should -Be 0
            @($run.Text | Where-Object { $_ -match '^(?!Pester:)(\S+): Passed=' } | ForEach-Object { ($_ -split ':')[0] }) | Should -Be @('b', 'c')
            $run.Text | Should -Contain 'Pester: Passed=2 Failed=0 FailedBlocks=0 FailedContainers=0 Skipped=0 Result=Passed'
        }

        It 'deals every chunk of the real tests/unit to exactly one of the shards of ci-powershell.yml, with the weights of the repository' {
            $count = @([regex]::Matches([regex]::Match($script:WorkflowText, '(?m)^\s+shard:\s*\[(?<list>[^\]]*)\]').Groups['list'].Value, '\d+')).Count
            $count | Should -BeGreaterThan 1 -Because 'ci-powershell.yml gives the shards as a list in the matrix'
            $all = (Get-ShardPlan -Path $script:RealUnit -Count 1 -Index 1 -WeightFile $script:RealWeights).Chunk
            $all.Count | Should -BeGreaterThan 3
            $dealt = foreach ($index in 1..$count) { (Get-ShardPlan -Path $script:RealUnit -Count $count -Index $index -WeightFile $script:RealWeights).Chunk }
            @($dealt | Sort-Object) | Should -Be @($all | Sort-Object)
        }

        It 'keeps a weight file with a positive default and a positive weight for each chunk that it names' {
            $weights = Get-Content -LiteralPath $script:RealWeights -Raw | ConvertFrom-Json -AsHashtable
            $weights['default'] | Should -BeGreaterThan 0
            @($weights['chunks'].GetEnumerator() | Where-Object { $_.Value -isnot [ValueType] -or $_.Value -le 0 }) | Should -HaveCount 0
        }
    }

    Context 'ci-powershell.yml' {

        It 'runs the suite through the script and never calls Invoke-Pester itself: one call over the whole of tests/unit keeps the results of every container in memory' {
            $script:WorkflowText | Should -Match 'scripts/Invoke-UnitTestSuite\.ps1 -Path tests/unit'
            $script:WorkflowText | Should -Not -Match '(?m)^\s*(\$\w+\s*=\s*)?Invoke-Pester\b'
        }

        It 'has the analyzer, the shards and the gate as three jobs, and no other job' {
            @((Get-WorkflowJob -Text $script:WorkflowText).Keys) | Should -Be @('analyze', 'pester', 'gate')
        }

        It 'reports the required check under its own name, which only the last job has, after the analyzer and every shard, even if one of them fails' {
            $jobs = Get-WorkflowJob -Text $script:WorkflowText
            $names = @($jobs.Keys | Where-Object { $jobs[$_] -match '(?m)^    name:\s*PSScriptAnalyzer and Pester\s*$' })
            $names | Should -Be @('gate') -Because 'the main ruleset requires the check PSScriptAnalyzer and Pester, and a second job with that name would be a second, different check'
            $jobs['gate'] | Should -Match '(?m)^    needs:\s*\[analyze, pester\]\s*$'
            $jobs['gate'] | Should -Match '(?m)^    if:\s*always\(\)\s*$' -Because 'a skipped or cancelled shard has to turn the gate red and not leave it unreported'
            $jobs['gate'] | Should -Match 'needs\.analyze\.result' -Because 'the gate fails unless the analyzer succeeded'
            $jobs['gate'] | Should -Match 'needs\.pester\.result' -Because 'the gate fails unless every shard succeeded'
        }

        It 'asks the script for every shard of the matrix, none twice, and lets the shards that did not fail finish' {
            $job = (Get-WorkflowJob -Text $script:WorkflowText)['pester']
            $list = [regex]::Match($job, '(?m)^\s+shard:\s*\[(?<list>[^\]]*)\]').Groups['list'].Value
            @([regex]::Matches($list, '\d+') | ForEach-Object { [int]$_.Value }) | Should -Be @(1..@([regex]::Matches($list, '\d+')).Count)
            $job | Should -Match '(?m)^\s+fail-fast:\s*false\s*$' -Because 'one failed shard must not hide what the others found'
            $job | Should -Match ([regex]::Escape('-ShardCount ${{ strategy.job-total }}')) -Because 'the number of shards is the length of the matrix list, in one place'
            $job | Should -Match ([regex]::Escape('-ShardIndex ${{ matrix.shard }}'))
        }

        It 'keeps the pull_request trigger without a paths filter: a required check that a filter skips never reports' {
            $on = [regex]::Match($script:WorkflowText, '(?ms)^on:\s*\n(?<body>.*?)^(?=\S)').Groups['body'].Value
            $lines = @($on -split '\r?\n' | Where-Object { $_.Trim() -and -not $_.TrimStart().StartsWith('#') })
            $at = [array]::FindIndex($lines, [Predicate[string]] { param($line) $line -match '^  pull_request:\s*$' })
            $at | Should -BeGreaterOrEqual 0 -Because 'the workflow runs for a pull request'
            $lines[$at + 1] | Should -Match '^  \S' -Because 'the next line is the next trigger, so pull_request has no paths or branches filter under it'
        }

        # The planned time of the heaviest shard, from the weights of the repository, plus 3 minutes to set a shard up, is what a shard is expected to take; the analyzer and the gate are measured
        # in a minute or two. A limit under twice the expected time cancels a healthy job, which a reader takes for a failure; no limit leaves the 360-minute default for a hung job.
        It 'sets timeout-minutes on every job to at least twice its expected time and under three hours' {
            $count = @([regex]::Matches([regex]::Match($script:WorkflowText, '(?m)^\s+shard:\s*\[(?<list>[^\]]*)\]').Groups['list'].Value, '\d+')).Count
            $heaviest = ((1..$count | ForEach-Object { (Get-ShardPlan -Path $script:RealUnit -Count $count -Index $_ -WeightFile $script:RealWeights).Planned }) | Measure-Object -Maximum).Maximum
            $expected = @{ analyze = 5; pester = [math]::Ceiling($heaviest / 60) + 3; gate = 1 }
            $jobs = Get-WorkflowJob -Text $script:WorkflowText
            $problems = @(foreach ($id in $jobs.Keys) {
                    $minutes = [regex]::Match($jobs[$id], '(?m)^    timeout-minutes:\s*(?<m>\d+)\s*$').Groups['m']
                    if (-not $expected.ContainsKey($id)) { "$id has no expected time in this test" }
                    elseif (-not $minutes.Success) { "$id sets no timeout-minutes" }
                    elseif ([int]$minutes.Value -lt 2 * $expected[$id] -or [int]$minutes.Value -gt 180) { "$id ($($minutes.Value) minutes, expected $($expected[$id]))" }
                })
            $problems | Should -HaveCount 0 -Because "the limit of a job is at least twice its expected time and under three hours: $($problems -join ', ')"
        }
    }
}
