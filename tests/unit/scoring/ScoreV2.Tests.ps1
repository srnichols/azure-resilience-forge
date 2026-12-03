#Requires -Version 7.4

# ScoreV2: the contract of the result schema, the definition, the sixteen cases and what Get-ScoreV2 gives for each of them.
# The schema, definition.json and the case files are read without the engine; the cases then go through Get-ScoreV2 (the repository copy, or the copy that FORGE_SCOREV2_MODULE names).

BeforeDiscovery {
    $script:CaseRow = @(
        's01-all-complete-pass', 's02-partial-coverage', 's03-recommended-not-run', 's04-missed-rto-cap', 's05-unknown-rpo', 's06-gate-high-finding', 's07-rounding-midpoint-even'
        's08-scan-only', 's09-required-incomplete', 's10-corroboration-no-effect', 's11-self-reported-ignored', 's12-empty-dimension', 's13-not-applicable-and-weight-zero'
        's14-severity-table', 's15-missed-and-unknown', 's16-stage-gate-failed'
    ) | ForEach-Object { @{ Case = $_ } }
    $script:GoldenRow = @($script:CaseRow | Select-Object -First 7)
    $script:GeneratedRow = @($script:CaseRow | Select-Object -Skip 7)

    # A planted defect: the title, the members to set (dotted paths, a number indexes a list) and the members to remove. The base is the expected file of s04 with one corroboration entry.
    $script:Planted = @(
        @{ Title = 'an extra member of the result'; Set = @{ 'score' = 1 }; Remove = @() }
        @{ Title = 'an extra member of a dimension'; Set = @{ 'dimensions.0.extra' = 1 }; Remove = @() }
        @{ Title = 'an extra member of a component'; Set = @{ 'dimensions.0.components.0.extra' = 1 }; Remove = @() }
        @{ Title = 'an extra member of a cap'; Set = @{ 'caps.0.extra' = 1 }; Remove = @() }
        @{ Title = 'an extra member of a corroboration entry'; Set = @{ 'corroboration.0.extra' = 1 }; Remove = @() }
        @{ Title = 'an extra member of the finding counts'; Set = @{ 'corroboration.0.findingCounts.extra' = 1 }; Remove = @() }
        @{ Title = 'a missing scoreVersion'; Set = @{}; Remove = @('scoreVersion') }
        @{ Title = 'a missing overall'; Set = @{}; Remove = @('overall') }
        @{ Title = 'a missing grade'; Set = @{}; Remove = @('grade') }
        @{ Title = 'a missing pass'; Set = @{}; Remove = @('pass') }
        @{ Title = 'a missing overallResult'; Set = @{}; Remove = @('overallResult') }
        @{ Title = 'a missing dataHealth'; Set = @{}; Remove = @('dataHealth') }
        @{ Title = 'a missing securityHealth'; Set = @{}; Remove = @('securityHealth') }
        @{ Title = 'a missing dimensions list'; Set = @{}; Remove = @('dimensions') }
        @{ Title = 'a missing caps list'; Set = @{}; Remove = @('caps') }
        @{ Title = 'a missing reasons list'; Set = @{}; Remove = @('reasons') }
        @{ Title = 'a missing corroboration list'; Set = @{}; Remove = @('corroboration') }
        @{ Title = 'a missing component weight'; Set = @{}; Remove = @('dimensions.0.components.0.weight') }
        @{ Title = 'a missing component included'; Set = @{}; Remove = @('dimensions.0.components.0.included') }
        @{ Title = 'a missing dimension capped'; Set = @{}; Remove = @('dimensions.0.capped') }
        @{ Title = 'a missing cap applied'; Set = @{}; Remove = @('caps.0.applied') }
        @{ Title = 'a missing finding count'; Set = @{}; Remove = @('corroboration.0.findingCounts.info') }
        @{ Title = 'a version that is not 2.0'; Set = @{ 'scoreVersion' = '1.0' }; Remove = @() }
        @{ Title = 'a grade that is none of the four'; Set = @{ 'grade' = 'Great' }; Remove = @() }
        @{ Title = 'a grade in lower case'; Set = @{ 'grade' = 'good' }; Remove = @() }
        @{ Title = 'a verdict that is none of the four'; Set = @{ 'overallResult' = 'ok' }; Remove = @() }
        @{ Title = 'a pass that is text'; Set = @{ 'pass' = 'true' }; Remove = @() }
        @{ Title = 'an overall that is text'; Set = @{ 'overall' = '79.0' }; Remove = @() }
        @{ Title = 'an overall above 100'; Set = @{ 'overall' = 100.1 }; Remove = @() }
        @{ Title = 'an overall below 0'; Set = @{ 'overall' = -0.1 }; Remove = @() }
        @{ Title = 'a dimension value above 1'; Set = @{ 'dataHealth' = 1.0001 }; Remove = @() }
        @{ Title = 'a dimension value below 0'; Set = @{ 'recoveryHealth' = -0.0001 }; Remove = @() }
        @{ Title = 'a dimension name that is none of the four'; Set = @{ 'dimensions.0.name' = 'otherHealth' }; Remove = @() }
        @{ Title = 'a dimension weight above 1'; Set = @{ 'dimensions.0.weight' = 1.5 }; Remove = @() }
        @{ Title = 'a dimension that is capped as text'; Set = @{ 'dimensions.2.capped' = 'true' }; Remove = @() }
        @{ Title = 'a component kind that is none of the three'; Set = @{ 'dimensions.0.components.0.kind' = 'sub' }; Remove = @() }
        @{ Title = 'a component stage that has no dimension'; Set = @{ 'dimensions.0.components.0.stage' = 'respond' }; Remove = @() }
        @{ Title = 'a component stage that is none of the eight'; Set = @{ 'dimensions.0.components.0.stage' = 'rollback' }; Remove = @() }
        @{ Title = 'a component without a stage that is not a target'; Set = @{}; Remove = @('dimensions.0.components.0.stage') }
        @{ Title = 'a target component with a stage'; Set = @{ 'dimensions.2.components.1.stage' = 'functional' }; Remove = @() }
        @{ Title = 'a component weight below 0'; Set = @{ 'dimensions.0.components.0.weight' = -1 }; Remove = @() }
        @{ Title = 'a component coverage above 1'; Set = @{ 'dimensions.0.components.0.coverage' = 1.5 }; Remove = @() }
        @{ Title = 'a component score below 0'; Set = @{ 'dimensions.0.components.0.score' = -0.5 }; Remove = @() }
        @{ Title = 'a component id that is empty'; Set = @{ 'dimensions.0.components.0.id' = '' }; Remove = @() }
        @{ Title = 'a component included as a number'; Set = @{ 'dimensions.0.components.0.included' = 1 }; Remove = @() }
        @{ Title = 'a cap other than 0.5'; Set = @{ 'caps.0.cap' = 0.6 }; Remove = @() }
        @{ Title = 'a cap of 0.4'; Set = @{ 'caps.0.cap' = 0.4 }; Remove = @() }
        @{ Title = 'a cap on another dimension'; Set = @{ 'caps.0.dimension' = 'dataHealth' }; Remove = @() }
        @{ Title = 'a cap that is applied as text'; Set = @{ 'caps.0.applied' = 'yes' }; Remove = @() }
        @{ Title = 'two cap entries'; Set = @{ 'caps' = @([ordered]@{ dimension = 'recoveryHealth'; cap = 0.5; applied = $true }, [ordered]@{ dimension = 'recoveryHealth'; cap = 0.5; applied = $true }) }; Remove = @() }
        @{ Title = 'three dimensions'; Set = @{ 'dimensions' = @() }; Remove = @() }
        @{ Title = 'a reason that is no code'; Set = @{ 'reasons' = @('bogus') }; Remove = @() }
        @{ Title = 'a reason code without its module'; Set = @{ 'reasons' = @('incomplete:') }; Remove = @() }
        @{ Title = 'a module id in capitals in a reason'; Set = @{ 'reasons' = @('incomplete:Malware-Scan') }; Remove = @() }
        @{ Title = 'a module id with an underscore in a reason'; Set = @{ 'reasons' = @('gate-finding:malware_scan') }; Remove = @() }
        @{ Title = 'a module id that is 65 characters in a reason'; Set = @{ 'reasons' = @('incomplete:a' + ('b' * 64)) }; Remove = @() }
        @{ Title = 'a reason code with a line feed at its end'; Set = @{ 'reasons' = @("below-threshold`n") }; Remove = @() }
        @{ Title = 'a target-missed reason without its metric'; Set = @{ 'reasons' = @('target-missed:web') }; Remove = @() }
        @{ Title = 'a target-missed reason with another metric'; Set = @{ 'reasons' = @('target-missed:web:rtt') }; Remove = @() }
        @{ Title = 'a target-unknown reason without its reason word'; Set = @{ 'reasons' = @('target-unknown:web:rto') }; Remove = @() }
        @{ Title = 'a target-unknown reason with a reason word that is none'; Set = @{ 'reasons' = @('target-unknown:web:rto:maybe') }; Remove = @() }
        @{ Title = 'a workload label with a slash in a reason'; Set = @{ 'reasons' = @('target-missed:a/b:rto') }; Remove = @() }
        @{ Title = 'a workload label of 129 characters in a reason'; Set = @{ 'reasons' = @('target-missed:' + ('w' * 129) + ':rto') }; Remove = @() }
        @{ Title = 'a stage-gate-failed reason with a stage that is none'; Set = @{ 'reasons' = @('stage-gate-failed:rollback') }; Remove = @() }
        @{ Title = 'an empty-dimension reason with a dimension that is none'; Set = @{ 'reasons' = @('empty-dimension:otherHealth') }; Remove = @() }
        @{ Title = 'an ignored reason without its stage'; Set = @{ 'reasons' = @('ignored:self-reported-scores:') }; Remove = @() }
        @{ Title = 'a truncation entry with a count of 0'; Set = @{ 'reasons' = @('reasons-truncated:0') }; Remove = @() }
        @{ Title = 'a truncation entry with a leading zero'; Set = @{ 'reasons' = @('reasons-truncated:07') }; Remove = @() }
        @{ Title = 'a truncation entry that is not a number'; Set = @{ 'reasons' = @('reasons-truncated:many') }; Remove = @() }
        @{ Title = 'a reason that is a number'; Set = @{ 'reasons' = @(5) }; Remove = @() }
        @{ Title = '27 reasons'; Set = @{ 'reasons' = @(1..27 | ForEach-Object { 'incomplete:module-' + $_ }) }; Remove = @() }
        @{ Title = 'a corroboration entry with a module id in capitals'; Set = @{ 'corroboration.0.module' = 'Wara-Benchmark' }; Remove = @() }
        @{ Title = 'a corroboration coverage that is none of the five'; Set = @{ 'corroboration.0.coverage' = 'done' }; Remove = @() }
        @{ Title = 'a finding count that is negative'; Set = @{ 'corroboration.0.findingCounts.high' = -1 }; Remove = @() }
        @{ Title = 'a finding count that is not a whole number'; Set = @{ 'corroboration.0.findingCounts.high' = 1.5 }; Remove = @() }
    )
}

BeforeAll {
    . (Join-Path $PSScriptRoot 'ScoreV2TestSupport.ps1')
    $script:Import = Import-ScoreV2Module
    $script:SchemaText = Get-ScoreV2SchemaText
    $script:Definition = Read-ScoreDefinition
    $script:RepoRoot = Get-ScoreRepoRoot
    # The expected file of s04 as JSON text without its derivation, with one corroboration entry: the document that the planted defects are made from.
    $script:BaseTree = Read-ScoreFixture -Name 's04-missed-rto-cap' -Kind expected
    [void]$script:BaseTree.Remove('derivation')
    $script:BaseTree['corroboration'] = @([ordered]@{ module = 'wara-benchmark'; coverage = 'complete'; findingCounts = [ordered]@{ critical = 0; high = 1; medium = 0; low = 0; info = 2 } })
}

AfterAll { Remove-ScoreV2Module -State $script:Import }

Describe 'score-v2-result.schema.json: the contract.' {
    It 'declares the identifier of its own path on raw.githubusercontent.com, built from the path of the file' {
        $path = Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'schema' 'score-v2-result.schema.json'
        $relative = [System.IO.Path]::GetRelativePath($script:RepoRoot, $path).Replace('\', '/')
        $relative | Should -BeExactly 'src/scripts/dr-pipeline/schema/score-v2-result.schema.json'
        $schema = Read-ScoreJsonText -Text $script:SchemaText
        $schema['$id'] | Should -BeExactly "https://raw.githubusercontent.com/srnichols/azure-resilience-forge/main/$relative"
        $schema['$schema'] | Should -BeExactly 'https://json-schema.org/draft/2020-12/schema'
    }

    It 'is read and not silently ignored: it refuses an empty object and a list' {
        Test-ScoreDocument -Json '{}' -SchemaText $script:SchemaText | Should -BeFalse
        Test-ScoreDocument -Json '[]' -SchemaText $script:SchemaText | Should -BeFalse
        Test-ScoreDocument -Json 'null' -SchemaText $script:SchemaText | Should -BeFalse
    }

    It 'accepts the base document of the planted defects, so that each refusal below is the planted defect' {
        Test-ScoreDocument -Json (ConvertTo-Json -InputObject $script:BaseTree -Depth 30 -Compress) -SchemaText $script:SchemaText | Should -BeTrue
    }

    It 'closes every object: each schema node of type object says additionalProperties false' {
        $open = [System.Collections.Generic.List[string]]::new()
        $walk = {
            param($Node, [string]$Path)
            if ($Node -is [System.Collections.IDictionary]) {
                $isObject = $Node.Contains('type') -and $Node['type'] -is [string] -and $Node['type'] -ceq 'object'
                if ($isObject -and (-not $Node.Contains('additionalProperties') -or $Node['additionalProperties'] -ne $false)) { $open.Add($Path) }
                foreach ($key in $Node.Keys) { & $walk $Node[$key] "$Path/$key" }
            }
            elseif ($Node -is [System.Array]) { for ($index = 0; $index -lt $Node.Length; $index++) { & $walk $Node[$index] "$Path/$index" } }
        }
        & $walk (Read-ScoreJsonText -Text $script:SchemaText) ''
        $open.Count | Should -Be 0 -Because "open objects: $($open -join ', ')"
    }

    It 'spells every character class out: no \d and no \s in a pattern, whose meaning differs between Test-Json and .NET' {
        $script:SchemaText | Should -Not -Match '\\\\[dsDS]'
    }

    It 'holds one pattern for each reason template of definition.json and one for the truncation entry, equal to the patterns built from the grammar' {
        $c204 = Read-ScoreJsonText -Text (Get-ScoreC204SchemaText)
        $built = @(Get-ScoreReasonPattern -Template @($script:Definition['reasonCodes']) -Stage @($script:Definition['stageOrder']) -Dimension @($script:Definition['dimensionWeights'].Keys) -Reason @($c204['$defs']['row']['properties']['reason']['enum']))
        $schema = Read-ScoreJsonText -Text $script:SchemaText
        $held = @($schema['properties']['reasons']['items']['anyOf'] | ForEach-Object { $_['pattern'] })
        $built.Count | Should -Be 11
        $held.Count | Should -Be $built.Count
        for ($index = 0; $index -lt $built.Count; $index++) { $held[$index] | Should -BeExactly $built[$index] -Because "reason pattern $($index + 1)" }
    }

    It 'allows at most 26 reasons: 25 codes and the truncation entry' {
        $schema = Read-ScoreJsonText -Text $script:SchemaText
        $schema['properties']['reasons']['maxItems'] | Should -Be ($script:Definition['reasonLimit'] + 1)
    }

    It 'names the eight stages of the stage order only where a stage may stand, and the six that have a dimension in a component' {
        $schema = Read-ScoreJsonText -Text $script:SchemaText
        $stages = @($schema['$defs']['component']['properties']['stage']['enum'])
        ($stages -join ',') | Should -BeExactly ((@($script:Definition['stageDimension'].Keys) | Where-Object { $_ -cin $script:Definition['stageOrder'] } | Sort-Object { [array]::IndexOf(@($script:Definition['stageOrder']), $_) }) -join ',')
        @($stages | Where-Object { $_ -cin $script:Definition['outsideEveryDimension'] }).Count | Should -Be 0
    }

    It 'keeps the four verdict words of the score-v2-result contract and the four grades' {
        $schema = Read-ScoreJsonText -Text $script:SchemaText
        ($schema['properties']['overallResult']['enum'] -join ',') | Should -BeExactly 'pass,partial,fail,error'
        ($schema['properties']['grade']['enum'] -join ',') | Should -BeExactly (@($script:Definition['grades'] | ForEach-Object { $_['name'] }) -join ',')
    }
}

Describe 'documents that the schema must refuse.' {
    It 'refuses <Title>' -ForEach $script:Planted {
        $document = Read-ScoreJsonText -Text (ConvertTo-Json -InputObject $script:BaseTree -Depth 30 -Compress)
        if ($Title -ceq 'three dimensions') { $document['dimensions'] = @($document['dimensions'][0], $document['dimensions'][1], $document['dimensions'][2]) }
        else { [void](Edit-ScoreTree -Tree $document -Set $Set -Remove $Remove) }
        Test-ScoreDocument -Json (ConvertTo-Json -InputObject $document -Depth 30 -Compress) -SchemaText $script:SchemaText | Should -BeFalse
    }

    It 'refuses a fifth dimension and accepts the four' {
        $document = Read-ScoreJsonText -Text (ConvertTo-Json -InputObject $script:BaseTree -Depth 30 -Compress)
        $document['dimensions'] = @($document['dimensions'][0], $document['dimensions'][1], $document['dimensions'][2], $document['dimensions'][3], $document['dimensions'][3])
        Test-ScoreDocument -Json (ConvertTo-Json -InputObject $document -Depth 30 -Compress) -SchemaText $script:SchemaText | Should -BeFalse
    }

    It 'accepts the 26 reasons that the limit allows and the truncation entry in the last place' {
        $document = Read-ScoreJsonText -Text (ConvertTo-Json -InputObject $script:BaseTree -Depth 30 -Compress)
        $document['reasons'] = @((1..25 | ForEach-Object { 'incomplete:module-{0:d2}' -f $_ }) + @('reasons-truncated:3'))
        Test-ScoreDocument -Json (ConvertTo-Json -InputObject $document -Depth 30 -Compress) -SchemaText $script:SchemaText | Should -BeTrue
    }

    It 'accepts a drill that has no cap, no reason and no corroboration, and a result of error' {
        $document = Read-ScoreJsonText -Text (ConvertTo-Json -InputObject $script:BaseTree -Depth 30 -Compress)
        [void](Edit-ScoreTree -Tree $document -Set @{ 'caps' = @(); 'reasons' = @(); 'corroboration' = @(); 'overallResult' = 'error' })
        Test-ScoreDocument -Json (ConvertTo-Json -InputObject $document -Depth 30 -Compress) -SchemaText $script:SchemaText | Should -BeTrue
    }
}

Describe 'definition.json: the constants of the score definition.' {
    It 'has exactly the fifteen keys of the definition' {
        ((@($script:Definition.Keys) | Sort-Object) -join ',') | Should -BeExactly ((@('version', 'dimensionWeights', 'stageDimension', 'outsideEveryDimension', 'stageOrder', 'severityScore', 'passThreshold', 'grades', 'recoveryCap', 'dimensionDecimals', 'overallDecimals', 'rounding', 'reasonLimit', 'reasonCodes', 'corroborationModules') | Sort-Object) -join ',')
    }

    It 'pins the version, the dimension weights, the stage map and the stage order of the score definition' {
        $script:Definition['version'] | Should -BeExactly '2.0'
        ((@($script:Definition['dimensionWeights'].Keys)) -join ',') | Should -BeExactly 'dataHealth,infraHealth,recoveryHealth,securityHealth'
        $script:Definition['dimensionWeights']['dataHealth'] | Should -Be 0.30
        $script:Definition['dimensionWeights']['infraHealth'] | Should -Be 0.20
        $script:Definition['dimensionWeights']['recoveryHealth'] | Should -Be 0.30
        $script:Definition['dimensionWeights']['securityHealth'] | Should -Be 0.20
        $script:Definition['stageDimension']['restore'] | Should -BeExactly 'dataHealth'
        $script:Definition['stageDimension']['integrity'] | Should -BeExactly 'dataHealth'
        $script:Definition['stageDimension']['protect'] | Should -BeExactly 'infraHealth'
        $script:Definition['stageDimension']['deploy'] | Should -BeExactly 'infraHealth'
        $script:Definition['stageDimension']['functional'] | Should -BeExactly 'recoveryHealth'
        $script:Definition['stageDimension']['scan'] | Should -BeExactly 'securityHealth'
        $script:Definition['stageDimension'].Count | Should -Be 6
        (@($script:Definition['outsideEveryDimension']) -join ',') | Should -BeExactly 'score,respond'
        (@($script:Definition['stageOrder']) -join ',') | Should -BeExactly 'protect,deploy,restore,integrity,scan,functional,score,respond'
    }

    It 'pins the severity table, the pass threshold, the grades, the cap, the decimals and the rounding of the score definition' {
        $table = $script:Definition['severityScore']
        ((@($table.Keys)) -join ',') | Should -BeExactly 'critical,high,medium,low,info'
        $table['critical'] | Should -Be 0
        $table['high'] | Should -Be 0.25
        $table['medium'] | Should -Be 0.6
        $table['low'] | Should -Be 0.85
        $table['info'] | Should -Be 1
        $script:Definition['passThreshold'] | Should -Be 70
        (@($script:Definition['grades'] | ForEach-Object { '{0}:{1}' -f $_['name'], $_['from'] }) -join ',') | Should -BeExactly 'Excellent:85,Good:70,Fair:50,Poor:0'
        $script:Definition['recoveryCap'] | Should -Be 0.5
        $script:Definition['dimensionDecimals'] | Should -Be 4
        $script:Definition['overallDecimals'] | Should -Be 1
        $script:Definition['rounding'] | Should -BeExactly 'ToEven'
        $script:Definition['reasonLimit'] | Should -Be 25
    }

    It 'lists the ten reason codes of the score definition in its order, and the three corroboration modules by id' {
        (@($script:Definition['reasonCodes']) -join '|') | Should -BeExactly 'ignored:self-reported-scores:<stage>|incomplete:<module>|recommended-not-run:<module>|required-incomplete:<module>|gate-finding:<module>|stage-gate-failed:<stage>|empty-dimension:<dimension>|target-missed:<workload>:<metric>|target-unknown:<workload>:<metric>:<reason>|below-threshold'
        (@($script:Definition['corroborationModules']) -join ',') | Should -BeExactly 'wara-benchmark,advisor-signal,secure-score-signal'
    }

    It 'agrees with the schemas of the stage-module framework: the stage order is the stage enum of the stage-result contract and the severity table has the severities of the scan-result contract' {
        $c201 = Read-ScoreJsonText -Text ([System.IO.File]::ReadAllText((Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'schema' 'stage-module-result.schema.json')))
        $find = {
            param($Node)
            if ($Node -is [System.Collections.IDictionary]) {
                if ($Node.Contains('stage') -and $Node['stage'] -is [System.Collections.IDictionary] -and $Node['stage'].Contains('enum')) { $script:FoundStage = @($Node['stage']['enum']) }
                foreach ($key in $Node.Keys) { & $find $Node[$key] }
            }
            elseif ($Node -is [System.Array]) { foreach ($item in $Node) { & $find $item } }
        }
        $script:FoundStage = $null
        & $find $c201
        (@($script:FoundStage) -join ',') | Should -BeExactly (@($script:Definition['stageOrder']) -join ',')
        (@($c201['$defs']['severity']['enum']) -join ',') | Should -BeExactly (@($script:Definition['severityScore'].Keys) -join ',')
    }
}

Describe 'the case files.' {
    It 'holds definition.json and the sixteen pairs, and no other JSON file' {
        $found = @(Get-ScoreCaseFile)
        ($found -join ',') | Should -BeExactly ((@('s01-all-complete-pass', 's02-partial-coverage', 's03-recommended-not-run', 's04-missed-rto-cap', 's05-unknown-rpo', 's06-gate-high-finding', 's07-rounding-midpoint-even', 's08-scan-only', 's09-required-incomplete', 's10-corroboration-no-effect', 's11-self-reported-ignored', 's12-empty-dimension', 's13-not-applicable-and-weight-zero', 's14-severity-table', 's15-missed-and-unknown', 's16-stage-gate-failed') | Sort-Object) -join ',')
        @(Get-ChildItem -LiteralPath (Get-ScoreFixtureFolder) -File).Count | Should -Be 33
    }

    It 'refuses a folder with a stray file, an input without its expected file and an expected file without its input, and accepts a complete pair' {
        $folder = Join-Path $TestDrive 'pairs'
        $null = New-Item -ItemType Directory -Path $folder
        [System.IO.File]::WriteAllText((Join-Path $folder 'a.input.json'), '{}')
        { Get-ScoreCaseFile -Folder $folder } | Should -Throw '*has an input and no expected file*'
        [System.IO.File]::WriteAllText((Join-Path $folder 'a.expected.json'), '{}')
        [System.IO.File]::WriteAllText((Join-Path $folder 'stray.txt'), 'x')
        { Get-ScoreCaseFile -Folder $folder } | Should -Throw '*no definition.json*'
        Remove-Item -LiteralPath (Join-Path $folder 'stray.txt')
        [System.IO.File]::WriteAllText((Join-Path $folder 'b.expected.json'), '{}')
        { Get-ScoreCaseFile -Folder $folder } | Should -Throw '*has no input*'
        Remove-Item -LiteralPath (Join-Path $folder 'b.expected.json')
        [System.IO.File]::WriteAllText((Join-Path $folder 'definition.json'), '{}')
        (@(Get-ScoreCaseFile -Folder $folder) -join ',') | Should -BeExactly 'a'
    }

    It 'gives the golden case <Case> a derivation in words, and its input the six members of an input' -ForEach $script:GoldenRow {
        $expected = Read-ScoreFixture -Name $Case -Kind expected
        $expected.Contains('derivation') | Should -BeTrue
        $expected['derivation'] -is [System.Array] | Should -BeTrue
        @($expected['derivation']).Count | Should -BeGreaterThan 2
        foreach ($line in @($expected['derivation'])) { $line | Should -BeOfType ([string]); $line.Length | Should -BeGreaterThan 20 }
    }

    It 'gives the generated case <Case> no derivation: its expected file is the engine output that the exporter wrote and a person read' -ForEach $script:GeneratedRow {
        (Read-ScoreFixture -Name $Case -Kind expected).Contains('derivation') | Should -BeFalse
    }

    It 'gives the input of <Case> the members stageResults, recommended, weights, gates, targets and measurements' -ForEach $script:CaseRow {
        $inputTree = Read-ScoreFixture -Name $Case -Kind input
        foreach ($member in @('stageResults', 'recommended', 'weights', 'gates', 'targets', 'measurements')) { $inputTree.Contains($member) | Should -BeTrue -Because "the member $member" }
        $inputTree['stageResults'] -is [System.Array] | Should -BeTrue
        $inputTree['recommended'] -is [System.Array] | Should -BeTrue
        $inputTree['gates'] -is [System.Array] | Should -BeTrue
        $inputTree['targets'] -is [System.Array] | Should -BeTrue
        $inputTree['weights'] -is [System.Collections.IDictionary] | Should -BeTrue
    }

    It 'validates every non-null measurements object of <Case> against the measured-recovery schema' -ForEach $script:CaseRow {
        $inputTree = Read-ScoreFixture -Name $Case -Kind input
        if ($null -eq $inputTree['measurements']) { return }
        Test-ScoreDocument -Json '{}' -SchemaText (Get-ScoreC204SchemaText) | Should -BeFalse
        Test-ScoreDocument -Json (ConvertTo-Json -InputObject $inputTree['measurements'] -Depth 30 -Compress) -SchemaText (Get-ScoreC204SchemaText) | Should -BeTrue
    }

    It 'validates the expected file of <Case>, without its derivation, against score-v2-result.schema.json' -ForEach $script:CaseRow {
        $text = [System.IO.File]::ReadAllText((Get-ScoreFixturePath -Name $Case -Kind expected))
        Test-ScoreDocument -Json (Remove-ScoreDerivation -Json $text) -SchemaText $script:SchemaText | Should -BeTrue
    }

    It 'removes the derivation and nothing else: a closed-schema violation still fails after the removal' {
        $text = [System.IO.File]::ReadAllText((Get-ScoreFixturePath -Name 's01-all-complete-pass' -Kind expected))
        Test-ScoreDocument -Json $text -SchemaText $script:SchemaText | Should -BeFalse -Because 'the schema is closed: the derivation is no member of the result'
        $stripped = Remove-ScoreDerivation -Json $text
        (Read-ScoreJsonText -Text $stripped).Contains('derivation') | Should -BeFalse
        $withExtra = Read-ScoreJsonText -Text $text
        $withExtra['colour'] = 'red'
        Test-ScoreDocument -Json (Remove-ScoreDerivation -Json (ConvertTo-Json -InputObject $withExtra -Depth 30 -Compress)) -SchemaText $script:SchemaText | Should -BeFalse
        $withNested = Read-ScoreJsonText -Text $text
        $withNested['dimensions'][0]['derivation'] = @('x')
        (Read-ScoreJsonText -Text (Remove-ScoreDerivation -Json (ConvertTo-Json -InputObject $withNested -Depth 30 -Compress)))['dimensions'][0].Contains('derivation') | Should -BeTrue
        Remove-ScoreDerivation -Json '{"a":1}' | Should -BeExactly '{"a":1}'
    }
}

Describe 'Get-ScoreV2 over the case <Case>.' -ForEach $script:CaseRow {
    It 'gives the expected file: every number to 1e-9 and the grade, the verdict, the caps, the reasons, the components and the corroboration exactly, from the input as text and as ConvertFrom-Json gives it' {
        $expectedText = [System.IO.File]::ReadAllText((Get-ScoreFixturePath -Name $Case -Kind expected))
        $expected = Read-ScoreJsonText -Text (Remove-ScoreDerivation -Json $expectedText)
        foreach ($form in @('text', 'json')) {
            $arguments = Get-ScoreV2Argument -Case (Read-ScoreFixture -Name $Case -Kind input -As $form)
            $result = Get-ScoreV2 @arguments
            $result | Should -Not -BeNullOrEmpty
            @(Compare-ScoreTree -Expected $expected -Actual (ConvertTo-ScoreTree -InputObject $result)) | Should -BeNullOrEmpty -Because "the form $form"
        }
    }

    It 'gives a result that validates against score-v2-result.schema.json and never says error' {
        $arguments = Get-ScoreV2Argument -Case (Read-ScoreFixture -Name $Case -Kind input)
        $result = Get-ScoreV2 @arguments
        Test-ScoreDocument -Json (ConvertTo-Json -InputObject $result -Depth 30 -Compress) -SchemaText $script:SchemaText | Should -BeTrue
        $result.overallResult | Should -BeIn @('pass', 'partial', 'fail')
        $result.scoreVersion | Should -BeExactly '2.0'
    }

    It 'gives the same output twice and writes nothing but the object' {
        $arguments = Get-ScoreV2Argument -Case (Read-ScoreFixture -Name $Case -Kind input)
        $first = ConvertTo-Json -InputObject (Get-ScoreV2 @arguments) -Depth 30 -Compress
        $everything = @(Get-ScoreV2 @arguments -Verbose 4>&1 5>&1 6>&1 3>&1 2>&1)
        $everything.Count | Should -Be 1
        (ConvertTo-Json -InputObject $everything[0] -Depth 30 -Compress) | Should -BeExactly $first
    }
}

Describe 'the golden cases and the midpoints.' {
    It 'gives 86.2 and not 86.3 for the overall of exactly 86.25, and the accumulation of the four terms in the engine order is the double that the case says' {
        $sum = 0.0
        foreach ($pair in @(@(0.875, 0.30), @(1.0, 0.20), @(1.0, 0.30), @(0.5, 0.20))) { $sum += $pair[0] * $pair[1] }
        $sum | Should -Be 0.8624999999999999
        ($sum * 100) | Should -Be 86.25
        [math]::Round(86.25, 1, [System.MidpointRounding]::AwayFromZero) | Should -Be 86.3 -Because 'the premise: away from zero would give 86.3'
        $arguments = Get-ScoreV2Argument -Case (Read-ScoreFixture -Name 's07-rounding-midpoint-even' -Kind input)
        (Get-ScoreV2 @arguments).overall | Should -Be 86.2
    }

    It 'gives 81.2 for the overall of exactly 81.25' {
        # data 0.375 (one restore module with the fraction 0.375), the other three dimensions 1: 0.3 x 0.375 + 0.2 + 0.3 + 0.2 = 0.8125, and times 100 it is exactly 81.25 in doubles.
        $result = Invoke-ScoreV2 -Result @(
            (New-ScoreModule -Stage 'restore' -Id 'restore-provider' -State 'partial' -Fraction 0.375)
            (New-ScoreModule -Stage 'protect' -Id 'protection-posture')
            (New-ScoreModule -Stage 'functional' -Id 'functional-probes')
            (New-ScoreModule -Stage 'scan' -Id 'malware-scan')
        )
        $result.dataHealth | Should -Be 0.375
        $result.infraHealth | Should -Be 1
        $result.overall | Should -Be 81.2
    }
}
