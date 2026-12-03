#Requires -Version 7.4
#Requires -Modules Pester

BeforeDiscovery {
    $script:CatalogId = @(
        'dora'
        'fedramp'
        'hipaa'
        'iso-22301'
        'iso-27001'
        'nis2'
        'pci-dss'
        'soc2'
    )
}

BeforeAll {
    $script:CatalogId = @('dora', 'fedramp', 'hipaa', 'iso-22301', 'iso-27001', 'nis2', 'pci-dss', 'soc2')
    $script:RepoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..' '..' '..')).Path
    $script:LibPath = Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'lib' 'ComplianceMapping.psm1'
    $script:CatalogDir = Join-Path $script:RepoRoot 'src' 'manifests' 'catalog' 'compliance'
    $script:SchemaPath = Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'schema' 'compliance-catalog.schema.json'
    $script:FixturePath = Join-Path $script:RepoRoot 'tests' 'evidence' 'fixtures' 'api' 'compliance' 'policy-initiatives.json'
    $script:OutcomePath = Join-Path $script:RepoRoot 'tests' 'evidence' 'fixtures' 'api' 'outcome.json'
    $script:EntryPath = Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'stage-modules' 'score' 'compliance-mapper.ps1'
    $script:DescriptorPath = Join-Path $script:RepoRoot 'src' 'manifests' 'catalog' 'stage-modules' 'score' 'compliance-mapper.json'
    $script:StageResultPath = Join-Path $script:RepoRoot 'tests' 'unit' 'stage-framework' 'StageModuleContract.Tests.ps1'
    $script:Utf8 = [System.Text.UTF8Encoding]::new($false)
    $script:ModulesBefore = @(Get-Module -All | ForEach-Object { $_.Name })
    . (Join-Path $PSScriptRoot 'EvidenceBundle.Support.ps1')
    Import-Module (Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'lib' 'StageModule.Common.psm1')
    Import-Module $script:LibPath

    function Get-JsonObject {
        param([Parameter(Mandatory)][string]$Path)
        Get-Content -LiteralPath $Path -Raw | ConvertFrom-Json
    }

    function Get-CatalogEntry {
        param([Parameter(Mandatory)][string]$Id)
        Get-JsonObject -Path (Join-Path $script:CatalogDir ($Id + '.json'))
    }

    function New-Run {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
        param(
            [string[]]$EvidenceFramework = @('SOC 2'),
            [string[]]$ComplianceFramework = @('pci dss v4')
        )
        [pscustomobject]@{
            Manifest = [pscustomobject]@{
                spec = [pscustomobject]@{
                    evidence   = [pscustomobject]@{ frameworks = [string[]]$EvidenceFramework }
                    compliance = [pscustomobject]@{ frameworks = [string[]]$ComplianceFramework }
                }
            }
        }
    }

    Mock -ModuleName ComplianceMapping az { throw 'az must not be called by compliance mapping' }
}

AfterAll {
    Remove-ModuleLoadedSince -Before $script:ModulesBefore -RepoRoot $script:RepoRoot
}

Describe 'compliance catalog schema and bounded evidence' {
    It 'declares the pinned raw GitHub schema id for JSON Schema 2020-12' {
        $schema = Get-JsonObject -Path $script:SchemaPath
        $schema.'$schema' | Should -BeExactly 'https://json-schema.org/draft/2020-12/schema'
        $schema.'$id' | Should -BeExactly 'https://raw.githubusercontent.com/srnichols/azure-resilience-forge/main/src/scripts/dr-pipeline/schema/compliance-catalog.schema.json'
    }

    It 'ships exactly the eight planned framework files and validates every file' {
        $actual = @(Get-ChildItem -LiteralPath $script:CatalogDir -Filter '*.json' | ForEach-Object { $_.BaseName } | Sort-Object)
        ($actual -join ',') | Should -BeExactly (($script:CatalogId | Sort-Object) -join ',')
        foreach ($path in Get-ChildItem -LiteralPath $script:CatalogDir -Filter '*.json') {
            (Test-Json -Json ([System.IO.File]::ReadAllText($path.FullName)) -SchemaFile $script:SchemaPath -ErrorAction SilentlyContinue) | Should -BeTrue
        }
    }

    It 'keeps every control identifier inside the recorded Policy fixture' {
        if (-not (Test-Path -LiteralPath $script:FixturePath -PathType Leaf)) {
            Set-ItResult -Skipped -Because 'the recorded list of Azure Policy initiatives is not part of this repository'
            return
        }
        $fixture = [System.IO.File]::ReadAllText($script:FixturePath)
        foreach ($id in $script:CatalogId) {
            $entry = Get-CatalogEntry -Id $id
            foreach ($control in @($entry.controls)) {
                $fixture.Contains(('"' + [string]$control.id + '"')) | Should -BeTrue
            }
        }
    }

    It 'refuses a reviewed control that has no reviewer and review date' {
        $entry = Get-CatalogEntry -Id 'nis2'
        $entry.controls[0].reviewStatus = 'reviewed'
        $entry.controls[0].PSObject.Properties.Remove('reviewedBy')
        $entry.controls[0].PSObject.Properties.Remove('reviewedOn')
        $json = $entry | ConvertTo-Json -Depth 20
        (Test-Json -Json $json -SchemaFile $script:SchemaPath -ErrorAction SilentlyContinue) | Should -BeFalse
    }

    It 'ships no retention hints by default' {
        foreach ($id in $script:CatalogId) {
            @( (Get-CatalogEntry -Id $id).retentionHints ).Count | Should -Be 0
        }
    }

    It 'ships no redaction placeholder as a source identifier and refuses one in the schema and in the reader' {
        foreach ($id in $script:CatalogId) {
            foreach ($source in @((Get-CatalogEntry -Id $id).sources)) { [string]$source.standardId | Should -Not -Match '[<>]' }
        }
        $entry = Get-CatalogEntry -Id 'nis2'
        $entry.sources[0].standardId = '<guid-1>'
        (Test-Json -Json ($entry | ConvertTo-Json -Depth 20) -SchemaFile $script:SchemaPath -ErrorAction SilentlyContinue) | Should -BeFalse
        { Resolve-ComplianceMapping -Frameworks @('NIS2') -Catalog @($entry) -Run (New-Run) } | Should -Throw '*redaction placeholder*'
    }
}

Describe 'Resolve-ComplianceMapping' {
    It 'matches framework ids and aliases case-insensitively and de-duplicates the two manifest lists' {
        $run = New-Run -EvidenceFramework @('SOC 2', 'ISO 27001:2022', 'HIPAA') -ComplianceFramework @('SOC2', 'PCI DSS v4', 'hipaa')
        $resolution = Resolve-ComplianceMapping -Frameworks @('SOC 2', 'ISO 27001:2022', 'HIPAA', 'SOC2', 'PCI DSS v4', 'hipaa') -Catalog $script:CatalogDir -Run $run
        ($resolution.mappings | ForEach-Object { $_.id }) -join ',' | Should -BeExactly 'soc2,iso-27001,hipaa,pci-dss'
        $resolution.coverage.state | Should -BeExactly 'complete'
        $resolution.coverage.fraction | Should -Be 1
        @($resolution.findings).Count | Should -Be 0
    }

    It 'resolves frameworks from both manifest locations when -Frameworks is omitted' {
        $resolution = Resolve-ComplianceMapping -Catalog $script:CatalogDir -Run (New-Run -EvidenceFramework @('NIS2') -ComplianceFramework @('DORA'))
        ($resolution.mappings | ForEach-Object { $_.id }) -join ',' | Should -BeExactly 'nis2,dora'
    }

    It 'returns no mapping and an info compliance finding for an unknown framework' {
        $resolution = Resolve-ComplianceMapping -Frameworks @('HIPAA', 'not-catalogued') -Catalog $script:CatalogDir -Run (New-Run)
        @($resolution.mappings).Count | Should -Be 1
        @($resolution.findings).Count | Should -Be 1
        $resolution.findings[0].severity | Should -BeExactly 'info'
        $resolution.findings[0].category | Should -BeExactly 'compliance'
        $resolution.coverage.state | Should -BeExactly 'partial'
        $resolution.coverage.fraction | Should -Be 0.5
    }

    It 'projects exactly the mapping hand-off shape and omits catalog-only members' {
        $mapping = (Resolve-ComplianceMapping -Frameworks @('NIS2') -Catalog $script:CatalogDir -Run (New-Run)).mappings[0]
        ($mapping.PSObject.Properties.Name -join ',') | Should -BeExactly 'id,label,microsoftSource,sources,controls,evidenceCategories,note'
        foreach ($control in @($mapping.controls)) {
            ($control.PSObject.Properties.Name -join ',') | Should -BeExactly 'id,source,title,evidence,reviewStatus'
            $control.PSObject.Properties.Name | Should -Not -Contain 'selection'
            $control.PSObject.Properties.Name | Should -Not -Contain 'reviewedBy'
            $control.PSObject.Properties.Name | Should -Not -Contain 'reviewedOn'
        }
    }

    It 'uses Policy for the five observed initiatives and includes Purview as portal-only' {
        foreach ($id in @('nis2', 'iso-27001', 'soc2', 'pci-dss', 'hipaa')) {
            $mapping = (Resolve-ComplianceMapping -Frameworks @($id) -Catalog $script:CatalogDir -Run (New-Run)).mappings[0]
            $mapping.microsoftSource | Should -BeTrue
            @($mapping.sources | Where-Object { $_.kind -eq 'azure-policy' }).Count | Should -Be 1
            @($mapping.sources | Where-Object { $_.kind -eq 'purview-portal-only' }).Count | Should -Be 1
            @($mapping.controls | Where-Object { $_.source -eq 'defender' }).Count | Should -Be 0
        }
    }

    It 'uses none and manual evidence for unobserved frameworks rather than invented identifiers' {
        foreach ($id in @('dora', 'iso-22301', 'fedramp')) {
            $mapping = (Resolve-ComplianceMapping -Frameworks @($id) -Catalog $script:CatalogDir -Run (New-Run)).mappings[0]
            $mapping.microsoftSource | Should -BeFalse
            @($mapping.controls).Count | Should -Be 0
            @($mapping.sources | Where-Object { $_.kind -eq 'none' }).Count | Should -Be 1
            @($mapping.evidenceCategories) | Should -Contain 'manual'
            $mapping.note | Should -BeExactly 'No Microsoft control identifiers; mapped to Forge evidence categories only'
        }
    }

    It 'carries a neutral note and no spike wording or placeholder into a mapping that reaches a customer' {
        foreach ($id in @('nis2', 'iso-27001', 'soc2', 'pci-dss', 'hipaa')) {
            $mapping = (Resolve-ComplianceMapping -Frameworks @($id) -Catalog $script:CatalogDir -Run (New-Run)).mappings[0]
            $mapping.note | Should -Not -Match 'bounded|fixture|response|spike'
            $mapping.note | Should -Match 'Forge compliance catalog'
            foreach ($source in @($mapping.sources)) { [string]$source.standardId | Should -Not -Match '[<>]' }
        }
    }

    It 'never calls Azure' {
        $null = Resolve-ComplianceMapping -Frameworks @('NIS2', 'DORA') -Catalog $script:CatalogDir -Run (New-Run)
        Should -Invoke -ModuleName ComplianceMapping az -Times 0 -Exactly
    }
}

Describe 'compliance wording and retention hints' {
    It 'accepts an evidence-only sentence and rejects every affirmative wording pattern' -ForEach @(
        @{ Text = 'The mapping is evidence-only and unreviewed.'; Reject = $false }
        @{ Text = 'The workload is compliant.'; Reject = $true }
        @{ Text = 'The assessment is certified.'; Reject = $true }
        @{ Text = 'This achieves compliance.'; Reject = $true }
        @{ Text = 'This meets the requirements.'; Reject = $true }
        @{ Text = 'The evidence satisfies the framework.'; Reject = $true }
    ) {
        if ($Reject) { { Test-ComplianceWording -InputObject $Text } | Should -Throw '*Compliance wording rejected*' }
        else { Test-ComplianceWording -InputObject $Text | Should -BeTrue }
    }

    It 'rejects a banned phrase nested in an emitted object' {
        { Test-ComplianceWording -InputObject @{ note = 'A workload is compliant.' } } | Should -Throw '*Compliance wording rejected*'
    }

    It 'returns null when every retention hint list is empty' {
        Get-ComplianceRetentionHint -Catalog $script:CatalogDir -Frameworks @('NIS2', 'SOC 2', 'HIPAA') | Should -BeNullOrEmpty
    }

    It 'returns the largest reviewed hint of the frameworks that the manifest asks for and nothing of any other framework' {
        $nis2 = Get-CatalogEntry -Id 'nis2'
        $nis2.retentionHints = @([pscustomobject]@{ days = 30; source = 'first'; reviewStatus = 'reviewed' })
        $soc2 = Get-CatalogEntry -Id 'soc2'
        $soc2.retentionHints = @([pscustomobject]@{ days = 999; source = 'not-reviewed'; reviewStatus = 'unreviewed' }, [pscustomobject]@{ days = 365; source = 'second'; reviewStatus = 'reviewed' })
        $hipaa = Get-CatalogEntry -Id 'hipaa'
        $hipaa.retentionHints = @([pscustomobject]@{ days = 2200; source = 'not-asked-for'; reviewStatus = 'reviewed' })
        $catalog = @($nis2, $soc2, $hipaa)

        $hint = Get-ComplianceRetentionHint -Catalog $catalog -Frameworks @('NIS2', 'soc2')
        $hint.days | Should -Be 365
        $hint.source | Should -BeExactly 'second'
        $fromRun = Get-ComplianceRetentionHint -Catalog $catalog -Run (New-Run -EvidenceFramework @('NIS2') -ComplianceFramework @())
        $fromRun.days | Should -Be 30
        Get-ComplianceRetentionHint -Catalog $catalog -Frameworks @('not-catalogued') | Should -BeNullOrEmpty
    }
}

Describe 'compliance-mapper stage module' {
    It 'writes the mapping hand-off and returns one valid complete result' {
        $artifacts = Join-Path $TestDrive 'artifacts'
        $context = [pscustomobject]@{
            RunId       = 'drill-test-0001'
            CellType    = 'validation-twin'
            ArtifactsDir = $artifacts
            Manifest    = (New-Run).Manifest
        }
        $result = Invoke-ComplianceMapper -Context $context
        (Test-StageModuleResult -Result $result).Valid | Should -BeTrue
        $result.stage | Should -BeExactly 'score'
        $result.module.id | Should -BeExactly 'compliance-mapper'
        $result.module.class | Should -BeExactly 'evidence-exporter'
        $result.required | Should -BeFalse
        $result.coverage.state | Should -BeExactly 'complete'
        $result.evidence.artifactPath | Should -BeExactly 'evidence/work/compliance-mapping.json'
        Test-Path -LiteralPath (Join-Path $artifacts 'evidence' 'work' 'compliance-mapping.json') | Should -BeTrue
        Should -Invoke -ModuleName ComplianceMapping az -Times 0 -Exactly
    }

    It 'returns partial coverage and no hand-off mapping for an unknown framework' {
        $context = [pscustomobject]@{
            RunId = 'drill-test-0002'
            CellType = 'validation-twin'
            ArtifactsDir = (Join-Path $TestDrive 'partial')
            Manifest = (New-Run -EvidenceFramework @('HIPAA') -ComplianceFramework @('unknown-framework')).Manifest
        }
        $result = Invoke-ComplianceMapper -Context $context
        $result.coverage.state | Should -BeExactly 'partial'
        @($result.findings | Where-Object { $_.category -eq 'compliance' }).Count | Should -Be 1
    }

    It 'writes nothing under Preflight or WhatIf and returns the documented states' {
        $artifacts = Join-Path $TestDrive 'guarded'
        $context = [pscustomobject]@{ RunId = 'drill-test-0003'; ArtifactsDir = $artifacts; Manifest = (New-Run).Manifest }
        $row = Invoke-ComplianceMapper -Context $context -Preflight
        $row.id | Should -BeExactly 'customer-config'
        $row.ok | Should -BeTrue
        Test-Path -LiteralPath $artifacts | Should -BeFalse
        $result = Invoke-ComplianceMapper -Context $context -WhatIf
        $result.coverage.state | Should -BeExactly 'not-applicable'
        $result.coverage.reason | Should -BeExactly 'whatif'
        Test-Path -LiteralPath $artifacts | Should -BeFalse
    }

    It 'has a thin entrypoint with the stage-module parameter contract and a valid opt-in descriptor' {
        Test-Path -LiteralPath $script:EntryPath -PathType Leaf | Should -BeTrue
        $descriptor = Get-JsonObject -Path $script:DescriptorPath
        $descriptor.id | Should -BeExactly 'compliance-mapper'
        $descriptor.stage | Should -BeExactly 'score'
        $descriptor.class | Should -BeExactly 'evidence-exporter'
        $descriptor.maturity | Should -BeExactly 'ga'
        $descriptor.PSObject.Properties.Name | Should -Not -Contain 'required'
        foreach ($default in $descriptor.defaults.byCellType.PSObject.Properties.Value) {
            $default.enabled | Should -BeFalse
            $default.required | Should -BeFalse
            $default.mode | Should -BeExactly 'advisory'
        }
        (Test-Json -Json ([System.IO.File]::ReadAllText($script:DescriptorPath)) -SchemaFile (Join-Path $script:RepoRoot 'src' 'manifests' 'schema' 'stage-module-descriptor.schema.json') -ErrorAction SilentlyContinue) | Should -BeTrue
    }
}
