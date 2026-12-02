#Requires -Version 7.4
#Requires -Modules Pester

# The scan catalog, one JSON descriptor per scan module under src/manifests/catalog/scan-engines. What it guards: the 16 descriptors of the
# catalogue exist, validate against the descriptor schema, carry the class, group, priority, weight and CELL-type defaults of the catalogue, keep
# remediation at none and name no role that the identity policy forbids; the six mock descriptors of the test fixtures validate; and the CELL-type
# matrix of src/manifests/catalog/README.md is exactly what Get-ScanCatalogMatrix prints, so the README cannot drift from the descriptors. Nothing is
# written outside $TestDrive.

BeforeDiscovery {
    $script:CellTypes = @('validation-twin', 'recovery-twin-ephemeral', 'recovery-twin-persistent', 'forensic', 'analytics')

    # The scan specification catalogue (priority, group, class, applies-to, verdict source) and the weights of the scan-scoring contract.
    $script:ExpectedModules = @(
        @{ Id = 'defender-storage-scan'; Priority = 'P1'; Group = 'core-security'; Class = 'malware'; AppliesTo = 'files'; Verdict = 'cloud-side'; Weight = 3 }
        @{ Id = 'defender-posture'; Priority = 'P1'; Group = 'core-security'; Class = 'posture'; AppliesTo = 'environment'; Verdict = 'control-plane'; Weight = 2 }
        @{ Id = 'backup-threat-verdict'; Priority = 'P1'; Group = 'core-security'; Class = 'malware'; AppliesTo = 'vm-disk'; Verdict = 'source-side'; Weight = 1 }
        @{ Id = 'defender-ti'; Priority = 'P1'; Group = 'core-security'; Class = 'threat-intel'; AppliesTo = 'files'; Verdict = 'cloud-side'; Weight = 1 }
        @{ Id = 'defender-sensitive-data'; Priority = 'P2'; Group = 'data-governance'; Class = 'classification'; AppliesTo = 'files'; Verdict = 'cloud-side'; Weight = 1 }
        @{ Id = 'sql-classification'; Priority = 'P2'; Group = 'data-governance'; Class = 'classification'; AppliesTo = 'database'; Verdict = 'control-plane'; Weight = 1 }
        @{ Id = 'purview'; Priority = 'P2'; Group = 'data-governance'; Class = 'classification'; AppliesTo = 'files'; Verdict = 'cloud-side'; Weight = 1 }
        @{ Id = 'defender-sql'; Priority = 'P2'; Group = 'data-governance'; Class = 'vulnerability'; AppliesTo = 'database'; Verdict = 'cloud-side'; Weight = 1 }
        @{ Id = 'egress-observability'; Priority = 'P2'; Group = 'environment-assurance'; Class = 'egress'; AppliesTo = 'environment'; Verdict = 'cloud-side'; Weight = 1 }
        @{ Id = 'isolation-proof'; Priority = 'P2'; Group = 'environment-assurance'; Class = 'isolation'; AppliesTo = 'environment'; Verdict = 'control-plane'; Weight = 1 }
        @{ Id = 'mdti-premium'; Priority = 'P2'; Group = 'environment-assurance'; Class = 'threat-intel'; AppliesTo = 'files,environment'; Verdict = 'cloud-side'; Weight = 1 }
        @{ Id = 'defender-agentless-vm'; Priority = 'P3'; Group = 'advanced-security'; Class = 'vulnerability'; AppliesTo = 'vm-disk'; Verdict = 'cloud-side'; Weight = 1 }
        @{ Id = 'guest-av-scan'; Priority = 'P3'; Group = 'advanced-security'; Class = 'malware'; AppliesTo = 'vm-disk'; Verdict = 'in-guest'; Weight = 1 }
        @{ Id = 'security-copilot'; Priority = 'P3'; Group = 'advanced-security'; Class = 'ai-triage'; AppliesTo = 'environment'; Verdict = 'control-plane'; Weight = 0 }
        @{ Id = 'defender-containers'; Priority = 'P3'; Group = 'advanced-security'; Class = 'vulnerability'; AppliesTo = 'container'; Verdict = 'cloud-side'; Weight = 1 }
        @{ Id = 'ai-content-guard'; Priority = 'P3'; Group = 'advanced-security'; Class = 'ai-safety'; AppliesTo = 'ai-content'; Verdict = 'cloud-side'; Weight = 1 }
    )

    # The state of each module in each CELL type, in the order of $script:CellTypes.
    # off = not enabled; advisory = enabled, advisory; gate = enabled, gate; gate+required = enabled, gate and required.
    $script:ExpectedDefaults = @(
        @{ Id = 'defender-storage-scan'; States = @('gate', 'gate+required', 'gate+required', 'gate+required', 'gate') }
        @{ Id = 'defender-posture'; States = @('advisory', 'advisory', 'advisory', 'advisory', 'advisory') }
        @{ Id = 'backup-threat-verdict'; States = @('off', 'off', 'off', 'off', 'off') }
        @{ Id = 'defender-ti'; States = @('advisory', 'advisory', 'advisory', 'advisory', 'off') }
        @{ Id = 'defender-sensitive-data'; States = @('off', 'off', 'off', 'off', 'off') }
        @{ Id = 'sql-classification'; States = @('off', 'off', 'off', 'off', 'off') }
        @{ Id = 'purview'; States = @('off', 'off', 'off', 'advisory', 'advisory') }
        @{ Id = 'defender-sql'; States = @('off', 'off', 'off', 'off', 'off') }
        @{ Id = 'egress-observability'; States = @('off', 'off', 'off', 'off', 'off') }
        @{ Id = 'isolation-proof'; States = @('off', 'off', 'off', 'off', 'off') }
        @{ Id = 'mdti-premium'; States = @('off', 'off', 'off', 'off', 'off') }
        @{ Id = 'defender-agentless-vm'; States = @('off', 'off', 'off', 'off', 'off') }
        @{ Id = 'guest-av-scan'; States = @('off', 'off', 'off', 'off', 'off') }
        @{ Id = 'security-copilot'; States = @('off', 'off', 'off', 'off', 'off') }
        @{ Id = 'defender-containers'; States = @('off', 'off', 'off', 'off', 'off') }
        @{ Id = 'ai-content-guard'; States = @('off', 'off', 'off', 'off', 'off') }
    )
    $script:DefaultCases = @(foreach ($row in $script:ExpectedDefaults) {
            for ($index = 0; $index -lt $script:CellTypes.Count; $index++) {
                @{ Id = $row.Id; CellType = $script:CellTypes[$index]; State = $row.States[$index] }
            }
        })

    # The six test descriptors of the catalogue: the folder that holds each and the scenario it names.
    $script:MockCases = @(
        @{ Scenario = 'complete'; Folder = 'mock-catalog' }
        @{ Scenario = 'partial'; Folder = 'mock-catalog' }
        @{ Scenario = 'high-finding'; Folder = 'mock-catalog' }
        @{ Scenario = 'unavailable'; Folder = 'mock-catalog' }
        @{ Scenario = 'throws'; Folder = 'mock-faults' }
        @{ Scenario = 'slow'; Folder = 'mock-faults' }
    )
}

BeforeAll {
    $script:RepoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..' '..' '..')).Path
    $script:CatalogDir = Join-Path $script:RepoRoot 'src' 'manifests' 'catalog' 'scan-engines'
    $script:EngineDir = Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'scan-engines'
    $script:ReadmePath = Join-Path $script:RepoRoot 'src' 'manifests' 'catalog' 'README.md'
    $script:ProfilesDir = Join-Path $script:RepoRoot 'tests' 'scan' 'fixtures' 'profiles'
    $script:ModulePath = Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'lib' 'ScanProfile.psm1'
    $script:DescriptorSchema = Get-Content -LiteralPath (Join-Path $script:RepoRoot 'src' 'manifests' 'schema' 'scan-engine-descriptor.schema.json') -Raw
    $script:ZeroGuid = '00000000-0000-0000-0000-000000000000'
    $script:BeginMarker = '<!-- scan-catalog-matrix:begin -->'
    $script:EndMarker = '<!-- scan-catalog-matrix:end -->'
    # A BeforeDiscovery variable is not visible while the tests run, so the run phase keeps its own copy.
    $script:CellTypes = @('validation-twin', 'recovery-twin-ephemeral', 'recovery-twin-persistent', 'forensic', 'analytics')
    Import-Module $script:ModulePath -Force

    function Sort-Ordinal {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseApprovedVerbs', '')]
        param([Parameter(Mandatory)][AllowEmptyCollection()][string[]]$Value)
        $copy = [string[]]@($Value)
        [Array]::Sort($copy, [System.StringComparer]::Ordinal)
        $copy
    }

    function Get-CatalogId {
        Sort-Ordinal -Value @(Get-ChildItem -LiteralPath $script:CatalogDir -Filter '*.json' -File | ForEach-Object { $_.BaseName })
    }

    function Get-DescriptorText {
        param([Parameter(Mandatory)][string]$Id)
        Get-Content -LiteralPath (Join-Path $script:CatalogDir "$Id.json") -Raw
    }

    function Get-Descriptor {
        param([Parameter(Mandatory)][string]$Id)
        Get-DescriptorText -Id $Id | ConvertFrom-Json -Depth 50
    }

    function Get-DefaultState {
        param(
            [Parameter(Mandatory)]$Descriptor,
            [Parameter(Mandatory)][string]$CellType
        )
        $default = $Descriptor.defaults.byCellType.$CellType
        if (-not $default.enabled) { return 'off' }
        if ([string]::Equals([string]$default.mode, 'gate', [System.StringComparison]::Ordinal)) {
            if ($default.required) { return 'gate+required' }
            return 'gate'
        }
        'advisory'
    }

    function Test-DescriptorJson {
        param([Parameter(Mandatory)][string]$Json)
        $isValid = $Json | Test-Json -Schema $script:DescriptorSchema -ErrorAction SilentlyContinue -ErrorVariable problems
        [pscustomobject]@{ IsValid = [bool]$isValid; Messages = @($problems | ForEach-Object { $_.Exception.Message }) }
    }

    function Read-MatrixBlock {
        $text = (Get-Content -LiteralPath $script:ReadmePath -Raw) -replace "`r`n", "`n"
        $start = $text.IndexOf($script:BeginMarker, [System.StringComparison]::Ordinal)
        $end = $text.IndexOf($script:EndMarker, [System.StringComparison]::Ordinal)
        if ($start -lt 0 -or $end -lt 0 -or $end -lt $start) { throw 'The README has no matrix block between its two marker comments.' }
        $text.Substring($start + $script:BeginMarker.Length, $end - $start - $script:BeginMarker.Length).Trim("`n")
    }
}

AfterAll {
    Remove-Module ScanProfile -Force -ErrorAction SilentlyContinue
}

Describe 'Scan catalog: the descriptors' {

    It 'holds exactly the 16 descriptors of the scan specification catalogue, one file each' {
        $files = @(Get-CatalogId)
        $expected = @('ai-content-guard', 'backup-threat-verdict', 'defender-agentless-vm', 'defender-containers', 'defender-posture', 'defender-sensitive-data', 'defender-sql', 'defender-storage-scan', 'defender-ti', 'egress-observability', 'guest-av-scan', 'isolation-proof', 'mdti-premium', 'purview', 'security-copilot', 'sql-classification')
        $files | Should -HaveCount 16
        ($files -join '|') | Should -BeExactly ($expected -join '|')
    }

    It '<Id>: validates against the scan-descriptor schema' -ForEach $script:ExpectedModules {
        $verdict = Test-DescriptorJson -Json (Get-DescriptorText -Id $Id)
        $verdict.IsValid | Should -BeTrue -Because ($verdict.Messages -join '; ')
    }

    It '<Id>: has an id equal to its file name' -ForEach $script:ExpectedModules {
        [string]::Equals([string](Get-Descriptor -Id $Id).id, $Id, [System.StringComparison]::Ordinal) | Should -BeTrue
    }

    It '<Id>: has the priority, group, class, applies-to, verdict source and weight of the catalogue' -ForEach $script:ExpectedModules {
        $descriptor = Get-Descriptor -Id $Id
        $descriptor.priority | Should -BeExactly $Priority
        $descriptor.group | Should -BeExactly $Group
        $descriptor.class | Should -BeExactly $Class
        (@($descriptor.appliesTo) -join ',') | Should -BeExactly $AppliesTo
        $descriptor.verdictSource | Should -BeExactly $Verdict
        $descriptor.weight | Should -Be $Weight
    }

    # A planned module names no implementation; a module of any other status names a script that exists in scan-engines. The first group that
    # implements a module changed this pin, so that no later group has to edit the test again.
    It '<Id>: names an implementation exactly when it is no longer planned' -ForEach $script:ExpectedModules {
        $descriptor = Get-Descriptor -Id $Id
        $names = @($descriptor.PSObject.Properties.Name)
        if ([string]::Equals([string]$descriptor.status, 'planned', [System.StringComparison]::Ordinal)) {
            $names | Should -Not -Contain 'implementation'
        }
        else {
            $names | Should -Contain 'implementation'
            $implementedBy = [string]$descriptor.implementation.script
            [regex]::IsMatch($implementedBy, '\A[a-z0-9][a-z0-9-]*\.ps1\z', [System.Text.RegularExpressions.RegexOptions]::CultureInvariant) | Should -BeTrue -Because "the script of '$Id' is a plain file name"
            if (-not (Test-Path -LiteralPath $script:EngineDir -PathType Container)) {
                Set-ItResult -Skipped -Because "the scan module scripts of the core-security group are not part of this repository yet, so '$implementedBy' cannot be looked for"
                return
            }
            Test-Path -LiteralPath (Join-Path $script:EngineDir $implementedBy) -PathType Leaf | Should -BeTrue -Because "the descriptor of '$Id' names '$implementedBy', which must exist in scan-engines"
        }
    }

    It '<Id>: covers all five CELL types in defaults.byCellType' -ForEach $script:ExpectedModules {
        $names = @(Sort-Ordinal -Value @((Get-Descriptor -Id $Id).defaults.byCellType.PSObject.Properties.Name))
        ($names -join '|') | Should -BeExactly ((Sort-Ordinal -Value $script:CellTypes) -join '|')
    }

    It '<Id>: keeps options.defaults.remediation at none' -ForEach $script:ExpectedModules {
        $defaults = (Get-Descriptor -Id $Id).options.defaults
        $defaults.PSObject.Properties.Name | Should -Contain 'remediation'
        $defaults.remediation | Should -BeExactly 'none'
    }

    It '<Id> is <State> in <CellType>' -ForEach $script:DefaultCases {
        Get-DefaultState -Descriptor (Get-Descriptor -Id $Id) -CellType $CellType | Should -BeExactly $State
    }

    It 'never makes a classification or ai-triage module a gate or required, in any CELL type' {
        $checked = 0
        $offenders = foreach ($id in @(Get-CatalogId)) {
            $descriptor = Get-Descriptor -Id $id
            if ($descriptor.class -in @('classification', 'ai-triage')) {
                foreach ($cellType in $script:CellTypes) {
                    $checked++
                    $default = $descriptor.defaults.byCellType.$cellType
                    if ($default.mode -ne 'advisory' -or $default.required) { "$id/$cellType" }
                }
            }
        }
        $checked | Should -BeGreaterThan 0 -Because 'a loop over nothing would pass'
        @($offenders) | Should -HaveCount 0
    }

    It 'takes security-copilot out of the score and keeps it advisory in every CELL type' {
        $descriptor = Get-Descriptor -Id 'security-copilot'
        $descriptor.weight | Should -Be 0
        foreach ($cellType in $script:CellTypes) {
            $descriptor.defaults.byCellType.$cellType.mode | Should -BeExactly 'advisory'
            $descriptor.defaults.byCellType.$cellType.required | Should -BeFalse
        }
    }

    It 'gives defender-ti the defaults of the catalogue: off for analytics, on and advisory for the other four' {
        $descriptor = Get-Descriptor -Id 'defender-ti'
        $descriptor.defaults.byCellType.analytics.enabled | Should -BeFalse
        foreach ($cellType in @('validation-twin', 'recovery-twin-ephemeral', 'recovery-twin-persistent', 'forensic')) {
            $descriptor.defaults.byCellType.$cellType.enabled | Should -BeTrue
            $descriptor.defaults.byCellType.$cellType.mode | Should -BeExactly 'advisory'
        }
    }

    It 'requires defender-storage-scan only in the recovery twins and the forensic twin' {
        $descriptor = Get-Descriptor -Id 'defender-storage-scan'
        $required = @($script:CellTypes | Where-Object { $descriptor.defaults.byCellType.$_.required })
        ($required -join '|') | Should -BeExactly 'recovery-twin-ephemeral|recovery-twin-persistent|forensic'
    }

    It 'keeps backup-threat-verdict off in every CELL type until its feature is generally available' {
        $descriptor = Get-Descriptor -Id 'backup-threat-verdict'
        foreach ($cellType in $script:CellTypes) { $descriptor.defaults.byCellType.$cellType.enabled | Should -BeFalse }
    }

    It 'declares a cost cap (maxScanGb) for the module that bills per GB scanned' {
        $descriptor = Get-Descriptor -Id 'defender-storage-scan'
        $descriptor.billing.unit | Should -BeExactly 'GB scanned'
        $descriptor.options.defaults.PSObject.Properties.Name | Should -Contain 'maxScanGb'
        $descriptor.options.schema.properties.PSObject.Properties.Name | Should -Contain 'maxScanGb'
    }

    It '<Id>: has prerequisite ids that are unique reason tokens and none of the orchestrator reasons' -ForEach $script:ExpectedModules {
        $ids = @((Get-Descriptor -Id $Id).prerequisites | ForEach-Object { [string]$_.id })
        @($ids | Select-Object -Unique) | Should -HaveCount $ids.Count
        foreach ($prerequisite in $ids) {
            $prerequisite | Should -MatchExactly '^[a-z0-9][a-z0-9-]{0,63}\z'
            @('engine-error', 'timeout', 'not-implemented', 'no-restored-refs') | Should -Not -Contain $prerequisite
        }
    }

    It '<Id>: names no role that the identity policy forbids' -ForEach $script:ExpectedModules {
        $names = @((Get-Descriptor -Id $Id).identityRoles | ForEach-Object { [string]$_.name })
        foreach ($forbidden in @('Owner', 'User Access Administrator', 'Contributor', 'Role Based Access Control Administrator')) {
            $names | Should -Not -Contain $forbidden
        }
    }

    It '<Id>: refers to documentation surface ids S01 to S14 only' -ForEach $script:ExpectedModules {
        foreach ($surface in @((Get-Descriptor -Id $Id).docs)) {
            $number = [int]($surface.Substring(1))
            $number | Should -BeGreaterOrEqual 1
            $number | Should -BeLessOrEqual 14
        }
    }

    It '<Id>: carries no subscription or tenant id but the all-zero one' -ForEach $script:ExpectedModules {
        $text = Get-DescriptorText -Id $Id
        $guids = @([regex]::Matches($text, '[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}') |
                ForEach-Object { $_.Value } | Where-Object { -not [string]::Equals($_, $script:ZeroGuid, [System.StringComparison]::Ordinal) })
        $guids | Should -HaveCount 0
    }
}

Describe 'Scan catalog: the loader' {

    It 'loads the 16 descriptors in ordinal id order' {
        $loaded = @(Get-ScanCatalog -Path $script:CatalogDir)
        $loaded | Should -HaveCount 16
        $ids = @($loaded | ForEach-Object { [string]$_.id })
        ($ids -join '|') | Should -BeExactly ((Sort-Ordinal -Value $ids) -join '|')
    }

    It 'loads the same catalog when no path is given (the default is the catalog folder)' {
        @(Get-ScanCatalog).Count | Should -Be 16
    }
}

Describe 'Scan catalog: the mock descriptors of the test fixtures' {

    It 'mock-<Scenario> in <Folder> validates, names the mock script and carries scenario and engineId' -ForEach $script:MockCases {
        $path = Join-Path $script:ProfilesDir $Folder "mock-$Scenario.json"
        $path | Should -Exist
        $text = Get-Content -LiteralPath $path -Raw
        $verdict = Test-DescriptorJson -Json $text
        $verdict.IsValid | Should -BeTrue -Because ($verdict.Messages -join '; ')
        $descriptor = $text | ConvertFrom-Json -Depth 50
        $descriptor.id | Should -BeExactly "mock-$Scenario"
        $descriptor.implementation.script | Should -BeExactly 'Invoke-MockScanEngine.ps1'
        $descriptor.options.defaults.scenario | Should -BeExactly $Scenario
        $descriptor.options.defaults.engineId | Should -BeExactly "mock-$Scenario"
        (Sort-Ordinal -Value @($descriptor.options.defaults.PSObject.Properties.Name)) -join '|' | Should -BeExactly 'engineId|scenario'
    }

    It 'mock-<Scenario>: has an options schema that accepts its own defaults and refuses another scenario' -ForEach $script:MockCases {
        $descriptor = Get-Content -LiteralPath (Join-Path $script:ProfilesDir $Folder "mock-$Scenario.json") -Raw | ConvertFrom-Json -Depth 50
        $schemaText = $descriptor.options.schema | ConvertTo-Json -Depth 20 -Compress
        ($descriptor.options.defaults | ConvertTo-Json -Depth 20 -Compress) | Test-Json -Schema $schemaText -ErrorAction SilentlyContinue | Should -BeTrue
        '{"scenario":"explode"}' | Test-Json -Schema $schemaText -ErrorAction SilentlyContinue | Should -BeFalse
        '{"unknown":1}' | Test-Json -Schema $schemaText -ErrorAction SilentlyContinue | Should -BeFalse
    }

    It 'keeps the folder with the engines that return a result apart from the folder with the faults' {
        $results = Sort-Ordinal -Value @(Get-ChildItem -LiteralPath (Join-Path $script:ProfilesDir 'mock-catalog') -Filter '*.json' -File | ForEach-Object { $_.BaseName })
        $faults = Sort-Ordinal -Value @(Get-ChildItem -LiteralPath (Join-Path $script:ProfilesDir 'mock-faults') -Filter '*.json' -File | ForEach-Object { $_.BaseName })
        ($results -join '|') | Should -BeExactly 'mock-complete|mock-high-finding|mock-partial|mock-unavailable'
        ($faults -join '|') | Should -BeExactly 'mock-slow|mock-throws'
    }
}

Describe 'Scan catalog: the README matrix' {

    It 'has both marker comments exactly once' {
        $text = (Get-Content -LiteralPath $script:ReadmePath -Raw)
        ([regex]::Matches($text, [regex]::Escape($script:BeginMarker))).Count | Should -Be 1
        ([regex]::Matches($text, [regex]::Escape($script:EndMarker))).Count | Should -Be 1
    }

    It 'is exactly what Get-ScanCatalogMatrix prints for the catalog (never edited by hand)' {
        $generated = (Get-ScanCatalogMatrix -Path $script:CatalogDir) -replace "`r`n", "`n"
        Read-MatrixBlock | Should -BeExactly $generated.Trim("`n")
    }

    It 'prints one row per module with the CELL types in the header' {
        $lines = @((Get-ScanCatalogMatrix -Path $script:CatalogDir) -split "`r?`n" | Where-Object { $_ })
        $lines | Should -HaveCount 18
        foreach ($cellType in $script:CellTypes) { $lines[0] | Should -Match ([regex]::Escape($cellType)) }
    }

    It 'is refused when a hand edit leaves the block different from the generator (control: the check can fail)' {
        $generated = (Get-ScanCatalogMatrix -Path $script:CatalogDir) -replace "`r`n", "`n"
        $edited = $generated.Replace('| planned |', '| available |')
        $edited | Should -Not -BeExactly $generated.Trim("`n")
        Read-MatrixBlock | Should -Not -BeExactly $edited.Trim("`n")
    }

    It 'documents how to add a module and mentions the catalog folder and the resolver' {
        $text = Get-Content -LiteralPath $script:ReadmePath -Raw
        $text | Should -Match 'catalog/scan-engines'
        $text | Should -Match 'Resolve-ScanProfile'
        $text | Should -Match 'Get-ScanCatalogMatrix'
    }
}

Describe 'Scan catalog: the README sentence on the defaults follows the descriptors' {

    BeforeAll {
        # The README names a CELL type in words ("the analytics CELL type", "the two recovery CELL types"). These words and the CELL types they stand for are the
        # only thing written down here: the priority of a module, the CELL types it is off in and its mode are read from its descriptor.
        $script:CellTypesOfWord = @{
            'validation twin' = @('validation-twin')
            'recovery twins'  = @('recovery-twin-ephemeral', 'recovery-twin-persistent')
            'forensic'        = @('forensic')
            'analytics'       = @('analytics')
        }
        $readme = (Get-Content -LiteralPath $script:ReadmePath -Raw) -replace '\s+', ' '
        $found = [regex]::Match($readme, 'The defaults: (?<body>.+?) ## Add a module')
        $found.Success | Should -BeTrue -Because 'the README has no paragraph that starts "The defaults:" before "## Add a module", so this test must change with it'
        $script:DefaultsParagraph = $found.Groups['body'].Value
    }

    It 'names as the P1 modules that are not on everywhere exactly the P1 modules that a descriptor turns off in some CELL type' {
        $clause = [regex]::Match($script:DefaultsParagraph, 'the P1 modules are on, except (?<exceptions>[^;]+);')
        $clause.Success | Should -BeTrue -Because 'the README no longer says "the P1 modules are on, except ...;", so this test must change with it'
        $named = @([regex]::Matches($clause.Groups['exceptions'].Value, '`(?<id>[a-z0-9-]+)`') | ForEach-Object { $_.Groups['id'].Value })
        $derived = @(Get-CatalogId | Where-Object {
                $descriptor = Get-Descriptor -Id $_
                $descriptor.priority -ceq 'P1' -and @($script:CellTypes | Where-Object { -not $descriptor.defaults.byCellType.$_.enabled }).Count -gt 0
            })
        $derived.Count | Should -BeGreaterThan 0 -Because 'a catalog with no such module would pass this for any README'
        ((Sort-Ordinal -Value $named) -join '|') | Should -BeExactly ((Sort-Ordinal -Value $derived) -join '|')
    }

    It 'says of defender-ti that it is a P1 module and off in the CELL types where its descriptor turns it off, and in no other' {
        $descriptor = Get-Descriptor -Id 'defender-ti'
        $descriptor.priority | Should -BeExactly 'P1' -Because 'the sentence puts defender-ti among the P1 modules'
        $off = @($script:CellTypes | Where-Object { -not $descriptor.defaults.byCellType.$_.enabled })
        $off.Count | Should -BeGreaterThan 0
        $clause = [regex]::Match($script:DefaultsParagraph, '`defender-ti`, which is also off in the (?<cells>[a-z ,]+?) CELL types?[;.]')
        $clause.Success | Should -BeTrue -Because 'the README no longer says "defender-ti, which is also off in the ... CELL type", so this test must change with it'
        $named = foreach ($word in @($clause.Groups['cells'].Value -split ', | and ' | Where-Object { $_ })) {
            $script:CellTypesOfWord.ContainsKey($word) | Should -BeTrue -Because "the README names a CELL type as '$word', and this test has no CELL type id for that word"
            $script:CellTypesOfWord[$word]
        }
        ((Sort-Ordinal -Value @($named)) -join '|') | Should -BeExactly ((Sort-Ordinal -Value $off) -join '|')
    }

    It 'says that defender-posture and defender-ti are advisory, and its descriptors make exactly those two advisory in every CELL type where they are on' {
        $clause = [regex]::Match($script:DefaultsParagraph, '`(?<first>[a-z0-9-]+)` and `(?<second>[a-z0-9-]+)` are advisory;')
        $clause.Success | Should -BeTrue -Because 'the README no longer says "`<id>` and `<id>` are advisory;", so this test must change with it'
        $named = @($clause.Groups['first'].Value, $clause.Groups['second'].Value)
        $derived = @(Get-CatalogId | Where-Object {
                $descriptor = Get-Descriptor -Id $_
                $on = @($script:CellTypes | Where-Object { $descriptor.defaults.byCellType.$_.enabled })
                $descriptor.priority -ceq 'P1' -and $on.Count -gt 0 -and @($on | Where-Object { (Get-DefaultState -Descriptor $descriptor -CellType $_) -cne 'advisory' }).Count -eq 0
            })
        $derived.Count | Should -BeGreaterThan 0
        ((Sort-Ordinal -Value $named) -join '|') | Should -BeExactly ((Sort-Ordinal -Value $derived) -join '|')
    }
}
