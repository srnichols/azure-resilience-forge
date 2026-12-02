#Requires -Version 7.4
#Requires -Modules Pester

BeforeDiscovery {
    $script:ExpectedScenarioId = @(
        'ransomware-response'
        'compliance-audit-drill'
        'scheduled-validation-drill'
        'regional-outage-rehearsal'
        'confidential-workload-recovery'
    )
    $script:ScenarioCase = @($script:ExpectedScenarioId | ForEach-Object { @{ ScenarioId = $_ } })
    $script:SeedCatalogCase = @(@{ ExpectedIds = $script:ExpectedScenarioId; ExpectedCount = $script:ExpectedScenarioId.Count })
}

BeforeAll {
    $script:RepoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..' '..' '..')).Path
    $script:RealCatalogRoot = Join-Path $script:RepoRoot 'src' 'manifests' 'catalog'
    $script:ScenarioRoot = Join-Path $script:RealCatalogRoot 'scenarios'
    $script:ManifestSchemaPath = Join-Path $script:RepoRoot 'src' 'manifests' 'schema' 'manifest-extension.schema.json'
    $script:StageModulePath = Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'lib' 'StageProfile.psm1'
    $script:ScenarioModulePath = Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'lib' 'ScenarioTemplate.psm1'
    Import-Module -Name $script:StageModulePath -Force -ErrorAction Stop
    Import-Module -Name $script:ScenarioModulePath -Force -ErrorAction Stop
    $script:LiveDescriptor = @{}
    foreach ($descriptor in @(Get-StageModuleCatalog -CatalogRoot $script:RealCatalogRoot)) {
        $script:LiveDescriptor[[string]$descriptor.id] = $descriptor
    }
    # The planned modules are the ones of the fixture catalog; the live catalog may not hold them yet.
    $script:FixtureCatalogRoot = Join-Path $script:RepoRoot 'tests' 'stage-surfaces' 'fixtures' 'catalog'
    $script:PlannedModuleId = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
    foreach ($descriptor in @(Get-StageModuleCatalog -CatalogRoot $script:FixtureCatalogRoot)) {
        $null = $script:PlannedModuleId.Add([string]$descriptor.id)
    }
    # Modules of groups that this repository does not publish yet. A seed may name them: the resolver reports a catalog id that is missing without an error.
    foreach ($plannedElsewhere in @('auditor-report', 'chaos-probe', 'compliance-mapper', 'connection-monitor', 'last-known-clean', 'ledger-anchor', 'report-signer', 'topology-check')) {
        $null = $script:PlannedModuleId.Add($plannedElsewhere)
    }
}

AfterAll {
    Remove-Module -Name ScenarioTemplate -ErrorAction SilentlyContinue
    Remove-Module -Name StageProfile -ErrorAction SilentlyContinue
}

Describe 'the five scenario seeds' {
    It 'discovers exactly the five named seeds' -ForEach $script:SeedCatalogCase {
        $ExpectedCount | Should -Be 5
        $found = @(Get-ChildItem -LiteralPath $script:ScenarioRoot -File -Filter '*.json' | Sort-Object Name | ForEach-Object { [System.IO.Path]::GetFileNameWithoutExtension($_.Name) })
        $found | Should -Be @($ExpectedIds | Sort-Object)
    }

    It '<ScenarioId> validates and stays below 60 entries' -ForEach $script:ScenarioCase {
        $scenario = Get-ScenarioTemplate -CatalogRoot $script:RealCatalogRoot -Id $ScenarioId
        $check = Test-ScenarioTemplate -Scenario $scenario -CatalogRoot $script:RealCatalogRoot
        $check.Valid | Should -BeTrue -Because (@($check.Errors) -join '; ')
        $scenario.id | Should -BeExactly $ScenarioId
        $count = 0
        foreach ($stage in @($scenario.stages.PSObject.Properties)) {
            $count += @($stage.Value.modules.PSObject.Properties).Count
        }
        $count | Should -BeLessOrEqual 60
    }

    It 'names only a live catalog id or a planned module of the fixture catalog' {
        foreach ($scenarioFile in @(Get-ChildItem -LiteralPath $script:ScenarioRoot -File -Filter '*.json')) {
            $scenario = [System.IO.File]::ReadAllText($scenarioFile.FullName) | ConvertFrom-Json -Depth 100
            foreach ($stage in @($scenario.stages.PSObject.Properties)) {
                foreach ($module in @($stage.Value.modules.PSObject.Properties)) {
                    $known = $script:LiveDescriptor.ContainsKey($module.Name) -or $script:PlannedModuleId.Contains($module.Name)
                    $known | Should -BeTrue -Because "$($scenario.id) names $($module.Name), which is neither live nor a planned module of the fixture catalog"
                    if ($script:LiveDescriptor.ContainsKey($module.Name)) {
                        $script:LiveDescriptor[$module.Name].stage | Should -BeExactly $stage.Name -Because "$($module.Name) belongs to its descriptor stage"
                    }
                }
            }
        }
    }

    It 'uses only defaults enums accepted by the manifest-extension contract' {
        if (-not (Test-Path -LiteralPath $script:ManifestSchemaPath -PathType Leaf)) {
            Set-ItResult -Skipped -Because 'the manifest-extension schema is not part of this repository yet'
            return
        }
        $schema = [System.IO.File]::ReadAllText($script:ManifestSchemaPath) | ConvertFrom-Json -Depth 100
        $frequency = [string[]]@($schema.'$defs'.schedule.properties.frequency.enum)
        $tier = [string[]]@($schema.'$defs'.recoveryPoint.properties.tierPreference.enum)
        foreach ($scenarioFile in @(Get-ChildItem -LiteralPath $script:ScenarioRoot -File -Filter '*.json')) {
            $scenario = [System.IO.File]::ReadAllText($scenarioFile.FullName) | ConvertFrom-Json -Depth 100
            $schedule = $scenario.defaults.PSObject.Properties['schedule']
            if ($null -ne $schedule) { $frequency | Should -Contain $schedule.Value.frequency }
            $restore = $scenario.defaults.PSObject.Properties['restore']
            if ($null -ne $restore) { $tier | Should -Contain $restore.Value.recoveryPoint.tierPreference }
        }
    }

    It 'requires no preview module and enables no customer-opt-in module' {
        foreach ($scenarioFile in @(Get-ChildItem -LiteralPath $script:ScenarioRoot -File -Filter '*.json')) {
            $scenario = [System.IO.File]::ReadAllText($scenarioFile.FullName) | ConvertFrom-Json -Depth 100
            foreach ($stage in @($scenario.stages.PSObject.Properties)) {
                foreach ($module in @($stage.Value.modules.PSObject.Properties)) {
                    $entry = $module.Value
                    if ($script:LiveDescriptor.ContainsKey($module.Name)) {
                        $descriptor = $script:LiveDescriptor[$module.Name]
                        $requiredProperty = $entry.PSObject.Properties['required']
                        $isRequired = $null -ne $requiredProperty -and $requiredProperty.Value -eq $true
                        ([string]$descriptor.maturity -ceq 'preview' -and $isRequired) | Should -BeFalse
                        $licence = $descriptor.PSObject.Properties['licence']
                        if ($null -ne $licence -and [string]$licence.Value.class -ceq 'customer-opt-in') {
                            $entry.enabled | Should -BeFalse -Because 'a seed may not opt in to a customer-licence module'
                        }
                    }
                }
            }
        }
    }
}
