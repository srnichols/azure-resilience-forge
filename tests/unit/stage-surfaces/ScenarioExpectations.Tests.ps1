#Requires -Version 7.4
#Requires -Modules Pester

BeforeAll {
    $script:RepoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..' '..' '..')).Path
    $script:RealCatalogRoot = Join-Path $script:RepoRoot 'src' 'manifests' 'catalog'
    $script:FixtureRoot = Join-Path $script:RepoRoot 'tests' 'stage-surfaces' 'fixtures'
    $script:ExpectedRoot = Join-Path $script:FixtureRoot 'expected'
    $script:Exporter = Join-Path $script:RepoRoot 'tests' 'stage-surfaces' 'Export-ScenarioExpectations.ps1'
    $script:PlanScript = Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'Get-ScenarioPlan.ps1'
    $script:ScenarioModulePath = Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'lib' 'ScenarioTemplate.psm1'
    Import-Module -Name $script:ScenarioModulePath -Force -ErrorAction Stop
}

AfterAll {
    Remove-Module -Name ScenarioTemplate -ErrorAction SilentlyContinue
}

Describe 'scenario expectation goldens' {
    It 'contains 50 scenario and 80 profile goldens' {
        @(Get-ChildItem -LiteralPath $script:ExpectedRoot -File -Filter 'scenario.*.json').Count | Should -Be 50
        @(Get-ChildItem -LiteralPath $script:ExpectedRoot -File -Filter 'profile.*.json').Count | Should -Be 80
    }

    It 're-exports byte-identical scenario and profile goldens into TestDrive' {
        $output = Join-Path $TestDrive 'expected'
        & $script:Exporter -OutputRoot $output
        $expectedFiles = @(Get-ChildItem -LiteralPath $script:ExpectedRoot -File -Filter '*.json' | Sort-Object Name)
        $actualFiles = @(Get-ChildItem -LiteralPath $output -File -Filter '*.json' | Sort-Object Name)
        ($actualFiles | ForEach-Object Name) | Should -Be ($expectedFiles | ForEach-Object Name)
        foreach ($expected in $expectedFiles) {
            $actual = Join-Path $output $expected.Name
            ([System.IO.File]::ReadAllText($actual) -replace "`r`n", "`n") | Should -BeExactly ([System.IO.File]::ReadAllText($expected.FullName) -replace "`r`n", "`n")
        }
    }

    It 'makes Get-ScenarioPlan JSON equal to Resolve-Scenario' {
        $scenarioRoot = Join-Path $script:RealCatalogRoot 'scenarios'
        $scenario = [System.IO.File]::ReadAllText((Join-Path $scenarioRoot 'scheduled-validation-drill.json')) | ConvertFrom-Json -Depth 100
        $manifestPath = Join-Path $script:FixtureRoot 'manifests' 'empty.json'
        $manifest = [System.IO.File]::ReadAllText($manifestPath) | ConvertFrom-Json -Depth 100
        $moduleResult = Resolve-Scenario -Scenario $scenario -Manifest $manifest -CellType validation-twin
        $printed = @(& $script:PlanScript -Scenario scheduled-validation-drill -CellType validation-twin -ManifestPath $manifestPath -Format Json)
        (($printed -join "`n") | ConvertFrom-Json -Depth 100 | ConvertTo-Json -Depth 100 -Compress) | Should -BeExactly ($moduleResult | ConvertTo-Json -Depth 100 -Compress)
    }

    It 'prints applicability and every complete diff row in table mode' {
        $scenarioRoot = Join-Path $script:RealCatalogRoot 'scenarios'
        $scenario = [System.IO.File]::ReadAllText((Join-Path $scenarioRoot 'scheduled-validation-drill.json')) | ConvertFrom-Json -Depth 100
        $manifestPath = Join-Path $script:FixtureRoot 'manifests' 'empty.json'
        $manifest = [System.IO.File]::ReadAllText($manifestPath) | ConvertFrom-Json -Depth 100
        $expected = Resolve-Scenario -Scenario $scenario -Manifest $manifest -CellType validation-twin
        $table = (& $script:PlanScript -Scenario scheduled-validation-drill -CellType validation-twin -ManifestPath $manifestPath -Format Table | Out-String -Width 4096) -replace "`r`n", "`n"

        $table | Should -Match '(?m)^Applicable: True$'
        $table | Should -Match '(?m)^Diff:$'
        $table | Should -Match '(?m)^\s*stage\s+module\s+change\s+before\s+after\s+reason\s*$'
        $diffRows = [regex]::Matches($table, '(?m)^\s*(?:protect|deploy|restore|integrity|scan|functional|score|respond)\s+\S+\s+(?:added|changed|disabled|unchanged|conflict|not-applied)\s+')
        $diffRows.Count | Should -Be @($expected.diff).Count
    }

    It 'normalizes malformed and null plan manifests to ScenarioInvalid' {
        foreach ($case in @(
                @{ Name = 'malformed'; Text = '{' }
                @{ Name = 'null'; Text = 'null' }
            )) {
            $path = Join-Path $TestDrive "$($case.Name)-manifest.json"
            [System.IO.File]::WriteAllText($path, $case.Text)
            $failure = $null
            try { & $script:PlanScript -CellType validation-twin -ManifestPath $path -Format Json }
            catch { $failure = $_ }

            $failure | Should -Not -BeNullOrEmpty -Because $case.Name
            $failure.FullyQualifiedErrorId | Should -BeExactly 'ScenarioInvalid' -Because $case.Name
            $failure.Exception.GetType().Name | Should -BeExactly 'ScenarioInvalid' -Because $case.Name
        }
    }

    It 'defaults Get-ScenarioPlan to the manifest spec.scenario.id' {
        $scenarioPath = Join-Path $script:FixtureRoot 'manifests' 'with-scenario.json'
        $printed = @(& $script:PlanScript -CellType validation-twin -ManifestPath $scenarioPath -Format Json)
        $document = ($printed -join "`n") | ConvertFrom-Json -Depth 100
        $document.scenario.id | Should -BeExactly 'scheduled-validation-drill'
    }
}
