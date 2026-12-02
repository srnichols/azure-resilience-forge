#Requires -Version 7.4
#Requires -Modules Pester

BeforeDiscovery {
    $script:SchemaRefusal = @(
        @{ Name = 'an unknown top-level key'; Json = '{"id":"valid-sample","title":"Valid sample","purpose":"Purpose","appliesTo":["validation-twin"],"stages":{},"defaults":{},"docs":[],"unknown":true}' }
        @{ Name = 'required true without gate mode'; Json = '{"id":"valid-sample","title":"Valid sample","purpose":"Purpose","appliesTo":["validation-twin"],"stages":{"protect":{"modules":{"vault-immutability":{"enabled":true,"mode":"advisory","required":true}}}},"defaults":{},"docs":[]}' }
        @{ Name = 'an unknown stage'; Json = '{"id":"valid-sample","title":"Valid sample","purpose":"Purpose","appliesTo":["validation-twin"],"stages":{"unknown":{"modules":{}}},"defaults":{},"docs":[]}' }
        @{ Name = 'a bad scenario id'; Json = '{"id":"Bad Id","title":"Valid sample","purpose":"Purpose","appliesTo":["validation-twin"],"stages":{},"defaults":{},"docs":[]}' }
        @{ Name = 'an unknown defaults key'; Json = '{"id":"valid-sample","title":"Valid sample","purpose":"Purpose","appliesTo":["validation-twin"],"stages":{},"defaults":{"owner":"x"},"docs":[]}' }
        @{ Name = 'an unknown CELL type'; Json = '{"id":"valid-sample","title":"Valid sample","purpose":"Purpose","appliesTo":["edge"],"stages":{},"defaults":{},"docs":[]}' }
        @{ Name = 'a non-https docs link'; Json = '{"id":"valid-sample","title":"Valid sample","purpose":"Purpose","appliesTo":["validation-twin"],"stages":{},"defaults":{},"docs":["http://example.test/doc"]}' }
    )
    $script:SchemaCorpus = @(@{ RefusalCount = $script:SchemaRefusal.Count })
}

BeforeAll {
    $script:RepoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..' '..' '..')).Path
    $script:RealCatalogRoot = Join-Path $script:RepoRoot 'src' 'manifests' 'catalog'
    $script:SchemaPath = Join-Path $script:RepoRoot 'src' 'manifests' 'schema' 'scenario-template.schema.json'
    $script:ModulePath = Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'lib' 'ScenarioTemplate.psm1'
    $script:FixtureRoot = Join-Path $script:RepoRoot 'tests' 'stage-surfaces' 'fixtures'
    $script:CatalogRoot = Join-Path $script:FixtureRoot 'catalog'
    $script:ManifestRoot = Join-Path $script:FixtureRoot 'manifests'
    $script:SchemaText = [System.IO.File]::ReadAllText($script:SchemaPath)
    Import-Module -Name $script:ModulePath -Force -ErrorAction Stop

    function Read-ScenarioJson {
        param([Parameter(Mandatory)][string]$Json)
        ConvertFrom-Json -InputObject $Json -Depth 100 -ErrorAction Stop
    }

    function New-ScenarioDocument {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
        param(
            [hashtable]$Stages = @{},
            [string[]]$AppliesTo = @('validation-twin'),
            [hashtable]$Defaults = @{},
            [string]$Id = 'valid-sample'
        )

        [pscustomobject][ordered]@{
            id = $Id
            title = 'Valid sample'
            purpose = 'Exercises the scenario contract.'
            appliesTo = $AppliesTo
            stages = $Stages
            defaults = $Defaults
            docs = @('https://example.test/scenario')
        }
    }

    function Get-ScenarioError {
        param([Parameter(Mandatory)][scriptblock]$Script)
        try { & $Script; return $null } catch { return $_ }
    }

    function Read-ManifestFixture {
        param([Parameter(Mandatory)][string]$Name)
        [System.IO.File]::ReadAllText((Join-Path $script:ManifestRoot "$Name.json")) | ConvertFrom-Json -Depth 100
    }

    function New-ScenarioFixtureCatalog {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
        [CmdletBinding()]
        param([Parameter(Mandatory)][string]$Name)

        $destination = Join-Path $TestDrive $Name
        $null = New-Item -ItemType Directory -Path $destination -Force
        Copy-Item -Path (Join-Path $script:CatalogRoot '*') -Destination $destination -Recurse -Force
        $destination
    }
}

AfterAll {
    Remove-Module -Name ScenarioTemplate -ErrorAction SilentlyContinue
}

Describe 'Scenario template schema' {
    It 'pins the repository-owned schema id' {
        $schema = $script:SchemaText | ConvertFrom-Json -Depth 100
        $schema.'$id' | Should -BeExactly 'https://raw.githubusercontent.com/srnichols/azure-resilience-forge/main/src/manifests/schema/scenario-template.schema.json'
    }

    It 'accepts a closed, bounded scenario document' {
        $json = '{"id":"valid-sample","title":"Valid sample","purpose":"Purpose","appliesTo":["validation-twin"],"stages":{"protect":{"modules":{"vault-immutability":{"enabled":true,"mode":"advisory"}}}},"defaults":{"schedule":{"frequency":"weekly"},"restore":{"recoveryPoint":{"tierPreference":"snapshot"}}},"docs":["https://example.test/scenario"]}'
        Test-Json -Json $json -Schema $script:SchemaText | Should -BeTrue
    }

    It 'keeps duplicate module ids visible to a direct validator call' {
        $json = '{"id":"valid-sample","title":"Valid sample","purpose":"Purpose","appliesTo":["validation-twin"],"stages":{"protect":{"modules":{"vault-immutability":{"enabled":true},"vault-immutability":{"enabled":false}}}},"defaults":{},"docs":[]}'
        $check = Test-ScenarioTemplate -Scenario $json -CatalogRoot $script:CatalogRoot
        $check.Valid | Should -BeFalse
        @($check.Errors | Where-Object { $_ -like '*repeats a module id*protect/vault-immutability*' }) | Should -HaveCount 1
    }

    It 'refuses <Name>' -ForEach $script:SchemaRefusal {
        Test-Json -Json $Json -Schema $script:SchemaText -ErrorAction SilentlyContinue | Should -BeFalse
    }

    It 'discovers the complete schema-refusal corpus' -ForEach $script:SchemaCorpus {
        $RefusalCount | Should -BeGreaterOrEqual 7
    }

    It 'bounds each stage at 30 modules' {
        $modules = [ordered]@{}
        1..31 | ForEach-Object { $modules[("module-{0:d2}" -f $_)] = @{ enabled = $true } }
        $scenario = New-ScenarioDocument -Stages @{ protect = @{ modules = $modules } }
        $check = Test-ScenarioTemplate -Scenario $scenario
        $check.Valid | Should -BeFalse
        @($check.Errors | Where-Object { $_ -like '*more than 30*' }) | Should -HaveCount 1
    }

    It 'bounds the whole scenario at 60 modules even when every stage is below 31' {
        $stages = @{}
        foreach ($stage in @('protect', 'integrity', 'functional')) {
            $modules = [ordered]@{}
            1..21 | ForEach-Object { $modules[("{0}-{1:d2}" -f $stage, $_)] = @{ enabled = $true } }
            $stages[$stage] = @{ modules = $modules }
        }
        $scenario = New-ScenarioDocument -Stages $stages
        $check = Test-ScenarioTemplate -Scenario $scenario
        $check.Valid | Should -BeFalse
        @($check.Errors | Where-Object { $_ -like '*more than 60*' }) | Should -HaveCount 1
    }
}

Describe 'Scenario template catalog checks' {
    It 'reports a missing catalog id without treating it as an error' {
        $scenario = New-ScenarioDocument -Stages @{ protect = @{ modules = @{ 'missing-module' = @{ enabled = $true } } } }
        $check = Test-ScenarioTemplate -Scenario $scenario -CatalogRoot $script:CatalogRoot
        $check.Valid | Should -BeTrue
        @($check.Errors) | Should -HaveCount 0
        @($check.NotInCatalog) | Should -Be @('missing-module')
    }

    It 'refuses a scenario entry under the wrong descriptor stage' {
        $scenario = New-ScenarioDocument -Stages @{ integrity = @{ modules = @{ 'vault-immutability' = @{ enabled = $true } } } }
        $check = Test-ScenarioTemplate -Scenario $scenario -CatalogRoot $script:CatalogRoot
        $check.Valid | Should -BeFalse
        @($check.Errors | Where-Object { $_ -like "*vault-immutability*protect*integrity*" }) | Should -HaveCount 1
    }

    It 'refuses a required preview module' {
        $scenario = New-ScenarioDocument -Stages @{ protect = @{ modules = @{ 'asr-replication-health' = @{ enabled = $true; mode = 'gate'; required = $true } } } }
        $check = Test-ScenarioTemplate -Scenario $scenario -CatalogRoot $script:CatalogRoot
        $check.Valid | Should -BeFalse
        @($check.Errors | Where-Object { $_ -like '*preview module*required*' }) | Should -HaveCount 1
    }
}

Describe 'Resolve scenario precedence and safety' {
    BeforeAll {
        $script:ResolutionScenario = New-ScenarioDocument -Id 'resolution-probe' -Stages ([ordered]@{
            protect = [ordered]@{
                modules = [ordered]@{
                    'vault-immutability' = [ordered]@{ enabled = $true; mode = 'advisory' }
                    'restore-readiness' = [ordered]@{ enabled = $false }
                }
            }
            integrity = [ordered]@{ modules = [ordered]@{ 'filesystem-check' = [ordered]@{ enabled = $true; mode = 'advisory' } } }
            score = [ordered]@{
                modules = [ordered]@{
                    'rpo-collector' = [ordered]@{ enabled = $true; mode = 'gate'; required = $true }
                    'rto-collector' = [ordered]@{ enabled = $true; mode = 'advisory'; required = $false }
                }
            }
            respond = [ordered]@{ modules = [ordered]@{ 'missing-module' = [ordered]@{ enabled = $true } } }
        })
    }

    It 'treats every member of appliesTo as an applicable CELL type' {
        $scenario = New-ScenarioDocument -AppliesTo @('validation-twin', 'forensic') -Stages @{ protect = @{ modules = @{ 'vault-immutability' = @{ enabled = $true } } } }
        foreach ($cellType in @('validation-twin', 'forensic')) {
            $result = Resolve-Scenario -Scenario $scenario -Manifest (Read-ManifestFixture -Name 'empty') -CellType $cellType -CatalogRoot $script:CatalogRoot
            $result.applicable | Should -BeTrue -Because $cellType
            @($result.diff | Where-Object { $_.reason -ceq 'cell-type-not-applicable' }) | Should -HaveCount 0
        }
    }

    It 'produces every diff value, with manifest entries winning' {
        $manifest = Read-ManifestFixture -Name 'conflicting'
        $result = Resolve-Scenario -Scenario $script:ResolutionScenario -Manifest $manifest -CellType validation-twin -CatalogRoot $script:CatalogRoot
        $byId = @{}
        foreach ($row in @($result.diff)) { $byId[$row.module] = $row }
        $byId['vault-immutability'].change | Should -BeExactly 'added'
        $byId['restore-readiness'].change | Should -BeExactly 'disabled'
        $byId['rpo-collector'].change | Should -BeExactly 'changed'
        $byId['rto-collector'].change | Should -BeExactly 'unchanged'
        $byId['filesystem-check'].change | Should -BeExactly 'conflict'
        $byId['filesystem-check'].after.enabled | Should -BeFalse
        $byId['missing-module'].change | Should -BeExactly 'not-applied'
        $byId['missing-module'].reason | Should -BeExactly 'not-in-catalog'
    }

    It 'never enables a customer-opt-in module without an explicit manifest entry' {
        $scenario = New-ScenarioDocument -Stages @{ score = @{ modules = @{ 'evidence-export' = @{ enabled = $true; mode = 'advisory' } } } }
        $result = Resolve-Scenario -Scenario $scenario -Manifest (Read-ManifestFixture -Name 'empty') -CellType validation-twin -CatalogRoot $script:CatalogRoot
        $row = @($result.diff)[0]
        $row.change | Should -BeExactly 'not-applied'
        $row.reason | Should -BeExactly 'licence-opt-in-required'
        @($result.plan.rows | Where-Object { $_.id -ceq 'evidence-export' -and $_.willRun }).Count | Should -Be 0
    }

    It 'keeps licence-blocked plan rows skipped when the descriptor is enabled by default' {
        $catalogRoot = New-ScenarioFixtureCatalog -Name 'default-enabled-opt-in'
        $descriptorPath = Join-Path $catalogRoot 'stage-modules' 'score' 'evidence-export.json'
        $descriptor = [System.IO.File]::ReadAllText($descriptorPath) | ConvertFrom-Json -Depth 100
        $descriptor.defaults.byCellType.'validation-twin'.enabled = $true
        [System.IO.File]::WriteAllText($descriptorPath, ($descriptor | ConvertTo-Json -Depth 100))
        $scenario = New-ScenarioDocument -Stages @{ score = @{ modules = @{ 'evidence-export' = @{ enabled = $true; mode = 'advisory' } } } }

        $result = Resolve-Scenario -Scenario $scenario -Manifest (Read-ManifestFixture -Name 'empty') -CellType validation-twin -CatalogRoot $catalogRoot
        $planRow = @($result.plan.rows | Where-Object { $_.id -ceq 'evidence-export' })
        $planRow | Should -HaveCount 1
        $planRow[0].willRun | Should -BeFalse
        $planRow[0].skipReason | Should -BeExactly 'licence-opt-in-required'
    }

    It 'honours an explicit opt-in of a customer-opt-in module' {
        $scenario = New-ScenarioDocument -Stages @{ score = @{ modules = @{ 'evidence-export' = @{ enabled = $true; mode = 'advisory' } } } }
        $result = Resolve-Scenario -Scenario $scenario -Manifest (Read-ManifestFixture -Name 'explicit-entries') -CellType validation-twin -CatalogRoot $script:CatalogRoot
        $row = @($result.diff)[0]
        $row.change | Should -BeExactly 'unchanged'
        $row.reason | Should -BeNullOrEmpty
    }

    It 'does not apply a module whose descriptor is not available' {
        $scenario = New-ScenarioDocument -Stages @{ protect = @{ modules = @{ 'asr-replication-health' = @{ enabled = $true } } } }
        $row = @(Resolve-Scenario -Scenario $scenario -Manifest (Read-ManifestFixture -Name 'empty') -CellType validation-twin -CatalogRoot $script:CatalogRoot).diff[0]
        $row.change | Should -BeExactly 'not-applied'
        $row.reason | Should -BeExactly 'not-available:in-development'
    }

    It 'does not apply a module whose pre-flight result failed' {
        $scenario = New-ScenarioDocument -Stages @{ integrity = @{ modules = @{ 'recovery-consistency' = @{ enabled = $true } } } }
        $preflight = [System.IO.File]::ReadAllText((Join-Path $script:FixtureRoot 'preflight' 'blocked.json')) | ConvertFrom-Json -Depth 20
        $result = Resolve-Scenario -Scenario $scenario -Manifest (Read-ManifestFixture -Name 'empty') -CellType validation-twin -CatalogRoot $script:CatalogRoot -PreflightResults $preflight
        @($result.diff)[0].change | Should -BeExactly 'not-applied'
        @($result.diff)[0].reason | Should -BeExactly 'prerequisite-unmet'
        @($result.plan.rows | Where-Object { $_.id -ceq 'recovery-consistency' -and $_.willRun }).Count | Should -Be 0
    }

    It 'keeps a module enabled while an unverified prerequisite is reported as a warning' {
        $scenario = New-ScenarioDocument -Stages @{ integrity = @{ modules = @{ 'recovery-consistency' = @{ enabled = $true } } } }
        $result = Resolve-Scenario -Scenario $scenario -Manifest (Read-ManifestFixture -Name 'empty') -CellType validation-twin -CatalogRoot $script:CatalogRoot
        @($result.diff)[0].change | Should -BeExactly 'added'
        @($result.plan.rows | Where-Object { $_.id -ceq 'recovery-consistency' -and $_.willRun }).Count | Should -Be 1
        @($result.plan.summary.unverifiedPrerequisites) | Should -BeGreaterThan 0
        @($result.warnings | Where-Object { $_ -like '*recovery-consistency*unverified*' }).Count | Should -BeGreaterThan 0
    }

    It 'marks every row not applied when the scenario does not apply to the CELL type' {
        $scenario = New-ScenarioDocument -AppliesTo @('forensic') -Stages @{ protect = @{ modules = @{ 'vault-immutability' = @{ enabled = $true } } } }
        $result = Resolve-Scenario -Scenario $scenario -Manifest (Read-ManifestFixture -Name 'empty') -CellType validation-twin -CatalogRoot $script:CatalogRoot
        $result.applicable | Should -BeFalse
        @($result.diff | Where-Object { $_.reason -cne 'cell-type-not-applicable' }) | Should -HaveCount 0
    }

    It 'throws a typed error for an unknown CELL type' {
        $failure = Get-ScenarioError { Resolve-Scenario -Scenario $script:ResolutionScenario -Manifest (Read-ManifestFixture -Name 'empty') -CellType edge -CatalogRoot $script:CatalogRoot }
        $failure.FullyQualifiedErrorId | Should -BeExactly 'CellTypeUnknown'
        $failure.Exception.GetType().Name | Should -BeExactly 'CellTypeUnknown'
    }

    It 'normalizes parser and null-input failures to ScenarioInvalid' {
        $manifest = Read-ManifestFixture -Name 'empty'
        $cases = @(
            @{ Name = 'malformed scenario JSON'; Scenario = '{"id":'; Manifest = $manifest }
            @{ Name = 'null scenario'; Scenario = $null; Manifest = $manifest }
            @{ Name = 'null manifest'; Scenario = $script:ResolutionScenario; Manifest = $null }
        )
        foreach ($case in $cases) {
            $failure = Get-ScenarioError { Resolve-Scenario -Scenario $case.Scenario -Manifest $case.Manifest -CellType validation-twin -CatalogRoot $script:CatalogRoot }
            $failure.FullyQualifiedErrorId | Should -BeExactly 'ScenarioInvalid' -Because $case.Name
            $failure.Exception.GetType().Name | Should -BeExactly 'ScenarioInvalid' -Because $case.Name
        }
    }

    It 'throws a typed error for a preview module required by a scenario' {
        $scenario = New-ScenarioDocument -Stages @{ protect = @{ modules = @{ 'asr-replication-health' = @{ enabled = $true; mode = 'gate'; required = $true } } } }
        $failure = Get-ScenarioError { Resolve-Scenario -Scenario $scenario -Manifest (Read-ManifestFixture -Name 'empty') -CellType validation-twin -CatalogRoot $script:CatalogRoot }
        $failure.FullyQualifiedErrorId | Should -BeExactly 'ScenarioInvalid'
        $failure.Exception.GetType().Name | Should -BeExactly 'ScenarioInvalid'
    }
}

Describe 'Resolve scenario result contract' {
    It 'is stable, stage filters, and carries the plan row and cost shape' {
        $manifest = Read-ManifestFixture -Name 'empty'
        $scenario = Get-ScenarioTemplate -CatalogRoot $script:RealCatalogRoot -Id 'scheduled-validation-drill'
        $first = Resolve-Scenario -Scenario $scenario -Manifest $manifest -CellType validation-twin -CatalogRoot $script:CatalogRoot
        $second = Resolve-Scenario -Scenario $scenario -Manifest $manifest -CellType validation-twin -CatalogRoot $script:CatalogRoot
        ($first | ConvertTo-Json -Depth 100 -Compress) | Should -BeExactly ($second | ConvertTo-Json -Depth 100 -Compress)
        ($first.PSObject.Properties.Name -join '|') | Should -BeExactly 'schemaVersion|scenario|cellType|applicable|diff|plan|suggestions|warnings'
        ($first.plan.PSObject.Properties.Name -join '|') | Should -BeExactly 'rows|summary'
        ($first.plan.summary.PSObject.Properties.Name -join '|') | Should -BeExactly 'run|skipped|unverifiedPrerequisites|notApplied|byBillingModel'
        @($first.plan.summary.byBillingModel.PSObject.Properties.Name) | Should -Contain 'episodic'
        @($first.plan.summary.byBillingModel.PSObject.Properties.Name) | Should -Contain 'standing'
        @($first.plan.summary.byBillingModel.PSObject.Properties.Name) | Should -Contain 'none'
        $stageNames = @('protect', 'deploy', 'restore', 'integrity', 'scan', 'functional', 'score', 'respond')
        $pairs = @($first.plan.rows | ForEach-Object { '{0:d}-{1}' -f ([array]::IndexOf($stageNames, $_.stage)), $_.id })
        $pairs | Should -Be (@($first.plan.rows | Sort-Object @{ Expression = { [array]::IndexOf($stageNames, $_.stage) } }, id | ForEach-Object { '{0:d}-{1}' -f ([array]::IndexOf($stageNames, $_.stage)), $_.id }))
        foreach ($row in @($first.plan.rows)) {
            ($row.PSObject.Properties.Name -join '|') | Should -BeExactly 'stage|id|willRun|skipReason|mode|required|maturity|tier|native|prerequisites|estimatedCost'
        }
        $filtered = Resolve-Scenario -Scenario $scenario -Manifest $manifest -CellType validation-twin -CatalogRoot $script:CatalogRoot -Stage score
        @($filtered.diff | Where-Object { $_.stage -cne 'score' }) | Should -HaveCount 0
        @($filtered.plan.rows | Where-Object { $_.stage -cne 'score' }) | Should -HaveCount 0
    }

    It 'orders warnings with ordinal string comparison' {
        $catalogRoot = New-ScenarioFixtureCatalog -Name 'ordinal-warnings'
        $templatePath = Join-Path $catalogRoot 'stage-modules' 'protect' 'restore-readiness.json'
        $template = [System.IO.File]::ReadAllText($templatePath) | ConvertFrom-Json -Depth 100
        foreach ($id in @('a', 'a-a')) {
            $descriptor = $template | ConvertTo-Json -Depth 100 | ConvertFrom-Json -Depth 100
            $descriptor.id = $id
            $descriptor.displayName = $id
            $path = Join-Path $catalogRoot 'stage-modules' 'protect' "$id.json"
            [System.IO.File]::WriteAllText($path, ($descriptor | ConvertTo-Json -Depth 100))
        }
        $scenario = New-ScenarioDocument -Stages ([ordered]@{
                protect = [ordered]@{
                    modules = [ordered]@{
                        'a' = [ordered]@{ enabled = $true; mode = 'advisory' }
                        'a-a' = [ordered]@{ enabled = $true; mode = 'advisory' }
                    }
                }
            })
        $currentCulture = [System.Threading.Thread]::CurrentThread.CurrentCulture
        $result = $null
        try {
            [System.Threading.Thread]::CurrentThread.CurrentCulture = [System.Globalization.CultureInfo]::GetCultureInfo('en-US')
            $result = Resolve-Scenario -Scenario $scenario -Manifest (Read-ManifestFixture -Name 'empty') -CellType validation-twin -CatalogRoot $catalogRoot
        }
        finally {
            [System.Threading.Thread]::CurrentThread.CurrentCulture = $currentCulture
        }

        $relevant = @($result.warnings | Where-Object { $_ -like "Module 'a' prerequisite*" -or $_ -like "Module 'a-a' prerequisite*" })
        $relevant | Should -Be @(
            "Module 'a' prerequisite 'restore-reader' is unverified; the drill-time pre-flight decides."
            "Module 'a-a' prerequisite 'restore-reader' is unverified; the drill-time pre-flight decides."
        )
    }
}
