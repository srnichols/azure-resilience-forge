#Requires -Version 7.4
#Requires -Modules Pester

# the contract schemas of the scan engine foundation (the scan-result contract, the scan-profile contract, the scan-descriptor contract, the stage-4-result contract and the
# restored ref of the scan-module-context contract) and the fixtures that pin them. What it guards: every schema parses and Test-Json really reads it
# (Test-Json accepts everything when it cannot parse a schema), every valid-* fixture passes, every invalid-* fixture
# fails and breaks exactly the one rule its name gives (the repaired copy is valid), the cross-field rules JSON Schema
# cannot express hold (inspected equals total for a complete result, started before completed), the two copies of the
# scan-result shape agree, and the mock plug-in contract still accepts a restore result that carries restored refs.
# Fixtures are read, never written: nothing leaves the test tree.

BeforeDiscovery {
    $repoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..' '..' '..')).Path
    $fixtureRoot = Join-Path $repoRoot 'tests' 'scan' 'fixtures'

    $script:SchemaCases = @(
        @{ Contract = 'the scan-result contract scan engine result'; Schema = 'src/scripts/dr-pipeline/schema/scan-engine-result.schema.json'; Folder = 'engine-results' }
        @{ Contract = 'the scan-profile contract scan module entry'; Schema = 'src/manifests/schema/scan-module-entry.schema.json'; Folder = 'module-entries' }
        @{ Contract = 'the scan-descriptor contract scan engine descriptor'; Schema = 'src/manifests/schema/scan-engine-descriptor.schema.json'; Folder = 'descriptors' }
        @{ Contract = 'the stage-4-result contract stage 4 result v2'; Schema = 'src/scripts/dr-pipeline/schema/stage-4-result.v2.schema.json'; Folder = 'stage4' }
        @{ Contract = 'restored ref'; Schema = 'src/scripts/dr-pipeline/schema/restored-ref.schema.json'; Folder = 'restored-refs' }
    )

    # One case per fixture. A fixture folder that is missing makes discovery fail, which is the right failure.
    $script:FixtureCases = @(foreach ($case in $script:SchemaCases) {
            foreach ($file in @(Get-ChildItem -LiteralPath (Join-Path $fixtureRoot $case.Folder) -Filter '*.json' -File)) {
                $startsValid = $file.Name.StartsWith('valid-', [System.StringComparison]::Ordinal)
                $startsInvalid = $file.Name.StartsWith('invalid-', [System.StringComparison]::Ordinal)
                @{
                    Contract      = $case.Contract
                    Schema        = $case.Schema
                    Folder        = $case.Folder
                    Name          = $file.Name
                    Path          = $file.FullName
                    ShouldBeValid = $startsValid
                    IsNamedRight  = ($startsValid -or $startsInvalid)
                }
            }
        })

    # Valid scan-result fixtures, for the cross-field rules.
    $script:ValidResultCases = @($script:FixtureCases | Where-Object { $_.Folder -eq 'engine-results' -and $_.ShouldBeValid })

    $script:CoverageStates = @('complete', 'partial', 'skipped', 'unavailable', 'not-applicable')
    $script:StateCases = @($script:CoverageStates | ForEach-Object { @{ State = $_ } })

    # What it takes to make each named invalid fixture valid again: one change, the rule its name gives.
    $script:RepairCases = @(
        @{ Fixture = 'engine-results/invalid-missing-reason.json'; Schema = 'src/scripts/dr-pipeline/schema/scan-engine-result.schema.json'
            Repair = { param($doc) $doc.coverage | Add-Member -NotePropertyName reason -NotePropertyValue 'defender-plan' } }
        @{ Fixture = 'engine-results/invalid-complete-with-fraction-below-one.json'; Schema = 'src/scripts/dr-pipeline/schema/scan-engine-result.schema.json'
            Repair = { param($doc) $doc.coverage.fraction = 1; $doc.coverage.scope.inspected = 12; $doc.coverage.scope.skipped = 0 } }
        @{ Fixture = 'engine-results/invalid-bad-severity.json'; Schema = 'src/scripts/dr-pipeline/schema/scan-engine-result.schema.json'
            Repair = { param($doc) $doc.findings[0].severity = 'high' } }
        @{ Fixture = 'engine-results/invalid-unknown-top-level-key.json'; Schema = 'src/scripts/dr-pipeline/schema/scan-engine-result.schema.json'
            Repair = { param($doc) $doc.PSObject.Properties.Remove('debug') } }
        @{ Fixture = 'engine-results/invalid-partial-without-scope.json'; Schema = 'src/scripts/dr-pipeline/schema/scan-engine-result.schema.json'
            Repair = { param($doc) $doc.coverage | Add-Member -NotePropertyName scope -NotePropertyValue ([pscustomobject]@{ unit = 'blobs'; total = 40; inspected = 30; skipped = 2; timedOut = 6; failed = 2 }) } }
        @{ Fixture = 'engine-results/invalid-advisory-category-not-info.json'; Schema = 'src/scripts/dr-pipeline/schema/scan-engine-result.schema.json'
            Repair = { param($doc) $doc.findings[0].severity = 'info' } }
        @{ Fixture = 'module-entries/invalid-required-with-advisory.json'; Schema = 'src/manifests/schema/scan-module-entry.schema.json'
            Repair = { param($doc) $doc.mode = 'gate' } }
        @{ Fixture = 'module-entries/invalid-unknown-key.json'; Schema = 'src/manifests/schema/scan-module-entry.schema.json'
            Repair = { param($doc) $doc.PSObject.Properties.Remove('colour') } }
        @{ Fixture = 'module-entries/invalid-missing-enabled.json'; Schema = 'src/manifests/schema/scan-module-entry.schema.json'
            Repair = { param($doc) $doc | Add-Member -NotePropertyName enabled -NotePropertyValue $true } }
        @{ Fixture = 'descriptors/invalid-missing-defaults-for-celltype.json'; Schema = 'src/manifests/schema/scan-engine-descriptor.schema.json'
            Repair = { param($doc) $doc.defaults.byCellType | Add-Member -NotePropertyName analytics -NotePropertyValue ([pscustomobject]@{ enabled = $true; mode = 'advisory'; required = $false }) } }
        @{ Fixture = 'descriptors/invalid-remediation-not-none.json'; Schema = 'src/manifests/schema/scan-engine-descriptor.schema.json'
            Repair = { param($doc) $doc.options.defaults.remediation = 'none' } }
        @{ Fixture = 'descriptors/invalid-ai-triage-with-gate.json'; Schema = 'src/manifests/schema/scan-engine-descriptor.schema.json'
            Repair = { param($doc) $doc.defaults.byCellType.'validation-twin'.mode = 'advisory' } }
        @{ Fixture = 'descriptors/invalid-classification-with-gate.json'; Schema = 'src/manifests/schema/scan-engine-descriptor.schema.json'
            Repair = { param($doc) $doc.defaults.byCellType.'validation-twin'.mode = 'advisory'; $doc.defaults.byCellType.'validation-twin'.required = $false } }
        @{ Fixture = 'restored-refs/invalid-kind.json'; Schema = 'src/scripts/dr-pipeline/schema/restored-ref.schema.json'
            Repair = { param($doc) $doc.kind = 'blob-container' } }
        @{ Fixture = 'restored-refs/invalid-missing-shape.json'; Schema = 'src/scripts/dr-pipeline/schema/restored-ref.schema.json'
            Repair = { param($doc) $doc | Add-Member -NotePropertyName shape -NotePropertyValue 'files' } }
    )
}

BeforeAll {
    $script:RepoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..' '..' '..')).Path
    $script:FixtureRoot = Join-Path $script:RepoRoot 'tests' 'scan' 'fixtures'
    $script:IdPrefix = 'https://raw.githubusercontent.com/srnichols/azure-resilience-forge/main/'
    $script:ZeroGuid = '00000000-0000-0000-0000-000000000000'
    $script:ResultSchemaPath = 'src/scripts/dr-pipeline/schema/scan-engine-result.schema.json'
    $script:EntrySchemaPath = 'src/manifests/schema/scan-module-entry.schema.json'
    $script:DescriptorSchemaPath = 'src/manifests/schema/scan-engine-descriptor.schema.json'
    $script:Stage4SchemaPath = 'src/scripts/dr-pipeline/schema/stage-4-result.v2.schema.json'
    $script:RefSchemaPath = 'src/scripts/dr-pipeline/schema/restored-ref.schema.json'
    $script:SchemaTextCache = @{}

    function Get-RepoText {
        param([Parameter(Mandatory)][string]$Relative)
        Get-Content -LiteralPath (Join-Path $script:RepoRoot $Relative) -Raw
    }

    function Get-FixtureText {
        param([Parameter(Mandatory)][string]$Relative)
        Get-Content -LiteralPath (Join-Path $script:FixtureRoot $Relative) -Raw
    }

    function Get-SchemaText {
        param([Parameter(Mandatory)][string]$Relative)
        if (-not $script:SchemaTextCache.ContainsKey($Relative)) {
            $script:SchemaTextCache[$Relative] = Get-RepoText -Relative $Relative
        }
        $script:SchemaTextCache[$Relative]
    }

    # Test-Json takes the schema as text. A path, or text it cannot parse, makes it say True for every instance.
    function Get-SchemaVerdict {
        param(
            [Parameter(Mandatory)][string]$Json,
            [Parameter(Mandatory)][string]$SchemaText
        )
        $isValid = $Json | Test-Json -Schema $SchemaText -ErrorAction SilentlyContinue -ErrorVariable problems
        [pscustomobject]@{
            IsValid  = [bool]$isValid
            Messages = @($problems | ForEach-Object { $_.Exception.Message })
        }
    }

    # Parses a fixture, lets the mutation change the object, and writes it back out as JSON text.
    function Get-MutatedJson {
        param(
            [Parameter(Mandatory)][string]$Json,
            [Parameter(Mandatory)][scriptblock]$Mutation
        )
        $document = $Json | ConvertFrom-Json -Depth 50
        & $Mutation $document
        $document | ConvertTo-Json -Depth 50
    }

    # Keys sorted ordinally, so two copies of a schema compare equal whatever order their keys were written in.
    function ConvertTo-CanonicalJson {
        param([Parameter(Mandatory)][AllowNull()]$Value)
        if ($null -eq $Value) { return 'null' }
        if ($Value -is [System.Collections.IDictionary]) {
            $propertyNames = [string[]]@($Value.Keys)
            [Array]::Sort($propertyNames, [System.StringComparer]::Ordinal)
            $parts = foreach ($key in $propertyNames) { (ConvertTo-Json -InputObject $key -Compress) + ':' + (ConvertTo-CanonicalJson -Value $Value[$key]) }
            return '{' + ($parts -join ',') + '}'
        }
        if ($Value -is [System.Collections.IEnumerable] -and $Value -isnot [string]) {
            $items = foreach ($item in $Value) { ConvertTo-CanonicalJson -Value $item }
            return '[' + (@($items) -join ',') + ']'
        }
        ConvertTo-Json -InputObject $Value -Compress
    }

    # The text of a string property, read without ConvertFrom-Json, which turns an ISO date into a DateTime.
    function Get-JsonTextValue {
        param(
            [Parameter(Mandatory)][string]$Json,
            [Parameter(Mandatory)][string]$Name
        )
        $document = [System.Text.Json.JsonDocument]::Parse($Json)
        try { $document.RootElement.GetProperty($Name).GetString() }
        finally { $document.Dispose() }
    }

    # The two rules of the scan-result contract that compare two properties, which JSON Schema cannot do.
    function Test-InspectedEqualsTotal {
        param([Parameter(Mandatory)]$Document)
        if (-not [string]::Equals([string]$Document.coverage.state, 'complete', [System.StringComparison]::Ordinal)) { return $true }
        [long]$Document.coverage.scope.inspected -eq [long]$Document.coverage.scope.total
    }

    function Test-StartNoLaterThanCompletion {
        param([Parameter(Mandatory)][string]$Json)
        $culture = [System.Globalization.CultureInfo]::InvariantCulture
        $started = [DateTimeOffset]::Parse((Get-JsonTextValue -Json $Json -Name 'startedAt'), $culture)
        $completed = [DateTimeOffset]::Parse((Get-JsonTextValue -Json $Json -Name 'completedAt'), $culture)
        $started -le $completed
    }
}

Describe 'Scan contract schemas' -ForEach $script:SchemaCases {

    It '<Contract>: the schema file exists, parses and names its draft' {
        $document = Get-SchemaText -Relative $Schema | ConvertFrom-Json -Depth 50 -ErrorAction Stop
        $document.'$schema' | Should -Be 'https://json-schema.org/draft/2020-12/schema'
        $document.type | Should -Be 'object'
    }

    It '<Contract>: $id is the raw repository form of its own path' {
        $document = Get-SchemaText -Relative $Schema | ConvertFrom-Json -Depth 50
        [string]::Equals([string]$document.'$id', ($script:IdPrefix + $Schema), [System.StringComparison]::Ordinal) |
            Should -BeTrue -Because "the plan reads the `$id of a new schema as $($script:IdPrefix)<repo-relative path>"
    }

    It '<Contract>: Test-Json reads the schema (an unreadable one would accept anything)' {
        $verdict = Get-SchemaVerdict -Json '[]' -SchemaText (Get-SchemaText -Relative $Schema)
        $verdict.Messages | Should -Not -Contain 'Cannot parse the JSON schema.'
        $verdict.IsValid | Should -BeFalse -Because 'every contract is an object, so an array must be refused'
    }

    It '<Contract>: is closed at the top level' {
        $document = Get-SchemaText -Relative $Schema | ConvertFrom-Json -Depth 50
        $document.PSObject.Properties.Name | Should -Contain 'additionalProperties' -Because 'a schema that leaves unknown keys open is not a closed contract'
        $document.additionalProperties | Should -BeOfType [bool]
        $document.additionalProperties | Should -BeFalse
    }

    It '<Contract>: has fixtures to test' {
        @(Get-ChildItem -LiteralPath (Join-Path $script:FixtureRoot $Folder) -Filter '*.json' -File).Count | Should -BeGreaterThan 0
    }
}

Describe 'Scan contract fixtures' {

    It '<Contract>: <Name> is named valid- or invalid-' -ForEach $script:FixtureCases {
        $IsNamedRight | Should -BeTrue
    }

    It '<Contract>: <Name> is JSON' -ForEach $script:FixtureCases {
        { Get-Content -LiteralPath $Path -Raw | ConvertFrom-Json -Depth 50 -ErrorAction Stop } | Should -Not -Throw
    }

    It '<Contract>: <Name> gets the verdict its name promises' -ForEach $script:FixtureCases {
        $verdict = Get-SchemaVerdict -Json (Get-Content -LiteralPath $Path -Raw) -SchemaText (Get-SchemaText -Relative $Schema)
        $verdict.IsValid | Should -Be $ShouldBeValid -Because ($verdict.Messages -join '; ')
    }

    It '<Contract>: <Name> carries no subscription or tenant id but the all-zero one' -ForEach $script:FixtureCases {
        $guids = @([regex]::Matches((Get-Content -LiteralPath $Path -Raw), '[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}') |
                ForEach-Object { $_.Value } | Where-Object { -not [string]::Equals($_, $script:ZeroGuid, [System.StringComparison]::Ordinal) })
        $guids | Should -HaveCount 0
    }

    It 'the invalid fixture <Fixture> breaks one rule: with it repaired the fixture is valid' -ForEach $script:RepairCases {
        $schemaText = Get-SchemaText -Relative $Schema
        $json = Get-FixtureText -Relative $Fixture
        (Get-SchemaVerdict -Json $json -SchemaText $schemaText).IsValid | Should -BeFalse -Because 'the fixture is invalid before the repair'
        $verdict = Get-SchemaVerdict -Json (Get-MutatedJson -Json $json -Mutation $Repair) -SchemaText $schemaText
        $verdict.IsValid | Should -BeTrue -Because ($verdict.Messages -join '; ')
    }
}

Describe 'scan result: what the schema alone cannot say' {

    It 'has a valid fixture for the <State> coverage state' -ForEach $script:StateCases {
        $found = @(Get-ChildItem -LiteralPath (Join-Path $script:FixtureRoot 'engine-results') -Filter 'valid-*.json' -File | Where-Object {
                $document = Get-Content -LiteralPath $_.FullName -Raw | ConvertFrom-Json -Depth 50
                [string]::Equals([string]$document.coverage.state, $State, [System.StringComparison]::Ordinal)
            })
        $found.Count | Should -BeGreaterThan 0
    }

    It '<Name> has inspected equal to total when it is complete' -ForEach $script:ValidResultCases {
        Test-InspectedEqualsTotal -Document (Get-Content -LiteralPath $Path -Raw | ConvertFrom-Json -Depth 50) | Should -BeTrue
    }

    It '<Name> starts no later than it completes' -ForEach $script:ValidResultCases {
        Test-StartNoLaterThanCompletion -Json (Get-Content -LiteralPath $Path -Raw) | Should -BeTrue
    }

    It 'a complete result with inspected below total is schema-valid, so only the Pester rule can refuse it (control: the rule can fail)' {
        $json = Get-MutatedJson -Json (Get-FixtureText -Relative 'engine-results/valid-complete-clean.json') -Mutation { param($doc) $doc.coverage.scope.inspected = 11 }
        (Get-SchemaVerdict -Json $json -SchemaText (Get-SchemaText -Relative $script:ResultSchemaPath)).IsValid | Should -BeTrue
        Test-InspectedEqualsTotal -Document ($json | ConvertFrom-Json -Depth 50) | Should -BeFalse
    }

    It 'a result that completes before it starts is schema-valid, so only the Pester rule can refuse it (control: the rule can fail)' {
        $json = Get-MutatedJson -Json (Get-FixtureText -Relative 'engine-results/valid-complete-clean.json') -Mutation { param($doc) $doc.completedAt = '2026-10-26T09:00:00Z' }
        (Get-SchemaVerdict -Json $json -SchemaText (Get-SchemaText -Relative $script:ResultSchemaPath)).IsValid | Should -BeTrue
        Test-StartNoLaterThanCompletion -Json $json | Should -BeFalse
    }

    It 'refuses <Name>' -ForEach @(
        @{ Name = 'a severity above critical'; Mutation = { param($doc) $doc.findings[0].severity = 'severe' } }
        @{ Name = 'a category outside the list'; Mutation = { param($doc) $doc.findings[0].category = 'virus' } }
        @{ Name = 'a confidence above one'; Mutation = { param($doc) $doc.findings[0].confidence = 1.5 } }
        @{ Name = 'a finding without a title'; Mutation = { param($doc) $doc.findings[0].PSObject.Properties.Remove('title') } }
        @{ Name = 'an unknown key in a finding'; Mutation = { param($doc) $doc.findings[0] | Add-Member -NotePropertyName rawContent -NotePropertyValue 'x' } }
        @{ Name = 'a schema version other than 1.0'; Mutation = { param($doc) $doc.schemaVersion = '2.0' } }
        @{ Name = 'a mode other than gate or advisory'; Mutation = { param($doc) $doc.mode = 'block' } }
        @{ Name = 'an unknown coverage state'; Mutation = { param($doc) $doc.coverage.state = 'done' } }
        @{ Name = 'a fraction above one'; Mutation = { param($doc) $doc.coverage.fraction = 1.5 } }
        @{ Name = 'a scope without a count'; Mutation = { param($doc) $doc.coverage.scope.PSObject.Properties.Remove('timedOut') } }
        @{ Name = 'a negative count in the scope'; Mutation = { param($doc) $doc.coverage.scope.failed = -1 } }
        @{ Name = 'a negative duration'; Mutation = { param($doc) $doc.durationMs = -1 } }
        @{ Name = 'a security score above one'; Mutation = { param($doc) $doc.scores.securityScore = 2 } }
        @{ Name = 'an engine without a version'; Mutation = { param($doc) $doc.engine.PSObject.Properties.Remove('version') } }
        @{ Name = 'an engine id that is not kebab-case'; Mutation = { param($doc) $doc.engine.id = 'Example_Posture' } }
        @{ Name = 'an engine id with a trailing line break'; Mutation = { param($doc) $doc.engine.id = "example-posture`n" } }
        @{ Name = 'an engine id with a zero-width space'; Mutation = { param($doc) $doc.engine.id = 'example-posture' + [char]0x200B } }
        @{ Name = 'a start time that is not an ISO 8601 timestamp'; Mutation = { param($doc) $doc.startedAt = 'yesterday' } }
        @{ Name = 'a completion time with a trailing line break'; Mutation = { param($doc) $doc.completedAt = "2026-10-26T10:00:07Z`n" } }
        @{ Name = 'a result without findings (the array is always there)'; Mutation = { param($doc) $doc.PSObject.Properties.Remove('findings') } }
    ) {
        $json = Get-MutatedJson -Json (Get-FixtureText -Relative 'engine-results/valid-complete-high-finding.json') -Mutation {
            param($doc)
            # A control that the base document is valid: the same document with a security score added.
            $doc | Add-Member -NotePropertyName scores -NotePropertyValue ([pscustomobject]@{ securityScore = 0.25 })
        }
        $schemaText = Get-SchemaText -Relative $script:ResultSchemaPath
        (Get-SchemaVerdict -Json $json -SchemaText $schemaText).IsValid | Should -BeTrue -Because 'the base document is valid'
        $verdict = Get-SchemaVerdict -Json (Get-MutatedJson -Json $json -Mutation $Mutation) -SchemaText $schemaText
        $verdict.IsValid | Should -BeFalse -Because $Name
    }
}

Describe 'scan-descriptor descriptor: rules beyond the named fixtures' {

    It 'refuses <Name>' -ForEach @(
        @{ Name = 'an ai-triage module with a weight above zero'; Fixture = 'valid-ai-triage-advisory.json'; Mutation = { param($doc) $doc.weight = 1 } }
        @{ Name = 'a module that is required without being a gate'; Fixture = 'valid-example-posture.json'; Mutation = { param($doc) $doc.defaults.byCellType.forensic.required = $true } }
        @{ Name = 'a script name with a directory part'; Fixture = 'valid-malware-gate-required.json'; Mutation = { param($doc) $doc.implementation.script = 'scan-engines/Invoke-ExampleMalware.ps1' } }
        @{ Name = 'a script name that is not a PowerShell script'; Fixture = 'valid-malware-gate-required.json'; Mutation = { param($doc) $doc.implementation.script = 'Invoke-ExampleMalware.sh' } }
        @{ Name = 'a custom role without actions'; Fixture = 'valid-malware-gate-required.json'; Mutation = { param($doc) $doc.identityRoles[1].PSObject.Properties.Remove('actions') } }
        @{ Name = 'a built-in role that lists actions'; Fixture = 'valid-malware-gate-required.json'; Mutation = { param($doc) $doc.identityRoles[0] | Add-Member -NotePropertyName actions -NotePropertyValue @('Microsoft.Resources/subscriptions/read') } }
        @{ Name = 'a role scope that is not in the list'; Fixture = 'valid-example-posture.json'; Mutation = { param($doc) $doc.identityRoles[0].scope = 'subscription' } }
        @{ Name = 'an unknown priority'; Fixture = 'valid-example-posture.json'; Mutation = { param($doc) $doc.priority = 'P9' } }
        @{ Name = 'a group that has no plan'; Fixture = 'valid-example-posture.json'; Mutation = { param($doc) $doc.group = 'the scan results' } }
        @{ Name = 'an unknown prerequisite kind'; Fixture = 'valid-example-posture.json'; Mutation = { param($doc) $doc.prerequisites[0].kind = 'magic' } }
        @{ Name = 'a billing model outside the list'; Fixture = 'valid-example-posture.json'; Mutation = { param($doc) $doc.billing.model = 'free' } }
        @{ Name = 'an egress entry that is a URL'; Fixture = 'valid-malware-gate-required.json'; Mutation = { param($doc) $doc.egress = @('https://scanner.example.com/api') } }
        @{ Name = 'a descriptor id that is not kebab-case'; Fixture = 'valid-example-posture.json'; Mutation = { param($doc) $doc.id = 'Example_Posture' } }
        @{ Name = 'a descriptor id with a trailing line break'; Fixture = 'valid-example-posture.json'; Mutation = { param($doc) $doc.id = "example-posture`n" } }
        @{ Name = 'a prerequisite id that is not a reason token'; Fixture = 'valid-example-posture.json'; Mutation = { param($doc) $doc.prerequisites[0].id = 'Defender Plan' } }
        @{ Name = 'a docs surface id that is not S followed by two digits'; Fixture = 'valid-example-posture.json'; Mutation = { param($doc) $doc.docs = @('surface-5') } }
        @{ Name = 'a status outside the list'; Fixture = 'valid-example-posture.json'; Mutation = { param($doc) $doc.status = 'done' } }
        @{ Name = 'an applies-to value outside the list'; Fixture = 'valid-example-posture.json'; Mutation = { param($doc) $doc.appliesTo = @('everything') } }
        @{ Name = 'a module that applies to nothing'; Fixture = 'valid-example-posture.json'; Mutation = { param($doc) $doc.appliesTo = @() } }
        @{ Name = 'an options block without a schema'; Fixture = 'valid-example-posture.json'; Mutation = { param($doc) $doc.options.PSObject.Properties.Remove('schema') } }
        @{ Name = 'an options schema that is not an object schema'; Fixture = 'valid-example-posture.json'; Mutation = { param($doc) $doc.options.schema.type = 'string' } }
        @{ Name = 'an unknown top-level key'; Fixture = 'valid-example-posture.json'; Mutation = { param($doc) $doc | Add-Member -NotePropertyName owner -NotePropertyValue 'someone' } }
        @{ Name = 'a descriptor without its retires list'; Fixture = 'valid-example-posture.json'; Mutation = { param($doc) $doc.PSObject.Properties.Remove('retires') } }
    ) {
        $schemaText = Get-SchemaText -Relative $script:DescriptorSchemaPath
        $json = Get-FixtureText -Relative "descriptors/$Fixture"
        (Get-SchemaVerdict -Json $json -SchemaText $schemaText).IsValid | Should -BeTrue -Because 'the base fixture is valid'
        $verdict = Get-SchemaVerdict -Json (Get-MutatedJson -Json $json -Mutation $Mutation) -SchemaText $schemaText
        $verdict.IsValid | Should -BeFalse -Because $Name
    }

    It 'accepts <Name> (control: a rule that only refuses would pass this too)' -ForEach @(
        @{ Name = 'an ai-triage module that is advisory in every CELL type'; Fixture = 'valid-ai-triage-advisory.json' }
        @{ Name = 'a malware module that is a required gate in a recovery twin'; Fixture = 'valid-malware-gate-required.json' }
    ) {
        $document = Get-FixtureText -Relative "descriptors/$Fixture" | ConvertFrom-Json -Depth 50
        $document.defaults.byCellType.PSObject.Properties.Name | Should -HaveCount 5
        (Get-SchemaVerdict -Json (Get-FixtureText -Relative "descriptors/$Fixture") -SchemaText (Get-SchemaText -Relative $script:DescriptorSchemaPath)).IsValid | Should -BeTrue
    }
}

Describe 'the stage-4-result contract stage 4 result v2' {

    BeforeAll {
        $script:Stage4Schema = Get-SchemaText -Relative $script:Stage4SchemaPath
        $script:Stage4Json = Get-FixtureText -Relative 'stage4/valid-complete.json'
    }

    It 'refuses <Name>' -ForEach @(
        @{ Name = 'a result without its coverage block'; Mutation = { param($doc) $doc.PSObject.Properties.Remove('coverage') } }
        @{ Name = 'a coverage block without the required list'; Mutation = { param($doc) $doc.coverage.PSObject.Properties.Remove('requiredIncomplete') } }
        @{ Name = 'a coverage id that is not a module id'; Mutation = { param($doc) $doc.coverage.incomplete = @('Not A Module') } }
        @{ Name = 'a schema version other than 2.0'; Mutation = { param($doc) $doc.schemaVersion = '1.0' } }
        @{ Name = 'a result of no run (no runId)'; Mutation = { param($doc) $doc.PSObject.Properties.Remove('runId') } }
        @{ Name = 'a result without an evidence label'; Mutation = { param($doc) $doc.PSObject.Properties.Remove('evidence') } }
        @{ Name = 'an unknown evidence label'; Mutation = { param($doc) $doc.evidence = 'simulated' } }
        @{ Name = 'another stage name'; Mutation = { param($doc) $doc.stage = 'integrity' } }
        @{ Name = 'a status outside the plug-in enum'; Mutation = { param($doc) $doc.status = 'ok' } }
        @{ Name = 'a finding of unknown severity in data.findings'; Mutation = { param($doc) $doc.data.findings[0].severity = 'LOW' } }
        @{ Name = 'a data block without its counts'; Mutation = { param($doc) $doc.data.PSObject.Properties.Remove('checksRun') } }
        @{ Name = 'an engine result that breaks the scan-result rules (a complete one at fraction 0.5)'; Mutation = { param($doc) $doc.engines[0].coverage.fraction = 0.5 } }
        @{ Name = 'an engine result that is not a scan result at all'; Mutation = { param($doc) $doc.engines[1] = [pscustomobject]@{ id = 'example-posture' } } }
        @{ Name = 'an unknown CELL type in the profile'; Mutation = { param($doc) $doc.profile.cellType = 'sandbox' } }
        @{ Name = 'a profile entry without its mode'; Mutation = { param($doc) $doc.profile.entries[0].PSObject.Properties.Remove('mode') } }
        @{ Name = 'a score block with an unknown dimension'; Mutation = { param($doc) $doc.scores | Add-Member -NotePropertyName luck -NotePropertyValue 1 } }
        @{ Name = 'a score block without securityHealth'; Mutation = { param($doc) $doc.scores.PSObject.Properties.Remove('securityHealth'); $doc.scores | Add-Member -NotePropertyName dataHealth -NotePropertyValue 0.94 } }
        @{ Name = 'a security health above one'; Mutation = { param($doc) $doc.scores.securityHealth = 1.2 } }
        @{ Name = 'an unknown top-level key'; Mutation = { param($doc) $doc | Add-Member -NotePropertyName debug -NotePropertyValue $true } }
    ) {
        (Get-SchemaVerdict -Json $script:Stage4Json -SchemaText $script:Stage4Schema).IsValid | Should -BeTrue -Because 'the base fixture is valid'
        $verdict = Get-SchemaVerdict -Json (Get-MutatedJson -Json $script:Stage4Json -Mutation $Mutation) -SchemaText $script:Stage4Schema
        $verdict.IsValid | Should -BeFalse -Because $Name
    }

    It 'accepts the four dimensions beside securityHealth (a v1 reader needs them)' {
        $json = Get-MutatedJson -Json $script:Stage4Json -Mutation {
            param($doc)
            $doc.scores | Add-Member -NotePropertyName dataHealth -NotePropertyValue 0.9
            $doc.scores | Add-Member -NotePropertyName infraHealth -NotePropertyValue 0.9
            $doc.scores | Add-Member -NotePropertyName recoveryHealth -NotePropertyValue 0.9
        }
        (Get-SchemaVerdict -Json $json -SchemaText $script:Stage4Schema).IsValid | Should -BeTrue
    }

    It 'accepts a result with no engines and an empty coverage (an empty profile ran nothing)' {
        $json = Get-MutatedJson -Json $script:Stage4Json -Mutation {
            param($doc)
            $doc.engines = @()
            $doc.profile.entries = @()
            $doc.data.findings = @()
            $doc.coverage = [pscustomobject]@{ fraction = 0; recommended = @(); incomplete = @(); requiredIncomplete = @() }
        }
        (Get-SchemaVerdict -Json $json -SchemaText $script:Stage4Schema).IsValid | Should -BeTrue
    }

    It 'restates the scan-result shape in $defs, and the restated copy equals the scan-result schema' {
        $result = Get-SchemaText -Relative $script:ResultSchemaPath | ConvertFrom-Json -AsHashtable -Depth 50
        $stage4 = $script:Stage4Schema | ConvertFrom-Json -AsHashtable -Depth 50

        $rootCopy = @{}
        foreach ($key in $result.Keys) {
            if ($key -in @('$schema', '$id', '$defs')) { continue }
            $rootCopy[$key] = $result[$key]
        }
        $stage4['$defs'].ContainsKey('scanEngineResult') | Should -BeTrue -Because 'engines[] needs the scan-result contract root as a definition'
        (ConvertTo-CanonicalJson -Value $stage4['$defs']['scanEngineResult']) | Should -BeExactly (ConvertTo-CanonicalJson -Value $rootCopy)

        $result['$defs'].Keys.Count | Should -BeGreaterThan 0
        foreach ($name in $result['$defs'].Keys) {
            $stage4['$defs'].ContainsKey($name) | Should -BeTrue -Because "the scan-result contract definition '$name' must be restated"
            (ConvertTo-CanonicalJson -Value $stage4['$defs'][$name]) | Should -BeExactly (ConvertTo-CanonicalJson -Value $result['$defs'][$name]) -Because "the copy of '$name' drifted"
        }
    }
}

Describe 'the scan-profile contract entry: mode and required' {

    BeforeAll {
        $script:EntrySchema = Get-SchemaText -Relative $script:EntrySchemaPath
    }

    It 'refuses <Name>' -ForEach @(
        @{ Name = 'a mode outside gate and advisory'; Json = '{"enabled": true, "mode": "block"}' }
        @{ Name = 'an enabled that is not a boolean'; Json = '{"enabled": "yes"}' }
        @{ Name = 'options that are not an object'; Json = '{"enabled": true, "options": 5}' }
        @{ Name = 'a required that is not a boolean'; Json = '{"enabled": true, "required": "yes", "mode": "gate"}' }
        @{ Name = 'an entry that is not an object'; Json = '[true]' }
    ) {
        (Get-SchemaVerdict -Json $Json -SchemaText $script:EntrySchema).IsValid | Should -BeFalse -Because $Name
    }

    It 'accepts <Name>' -ForEach @(
        @{ Name = 'required without a mode, which the resolver judges against the descriptor default'; Json = '{"enabled": true, "required": true}' }
        @{ Name = 'a disabled entry that carries a conflicting mode and required, which is ignored'; Json = '{"enabled": false, "mode": "advisory", "required": true}' }
        @{ Name = 'options of any shape, which the descriptor options schema judges'; Json = '{"enabled": true, "options": {"maxScanGb": 5, "anything": [1, 2]}}' }
    ) {
        (Get-SchemaVerdict -Json $Json -SchemaText $script:EntrySchema).IsValid | Should -BeTrue -Because $Name
    }
}

Describe 'Restored refs in a restore result' {

    BeforeAll {
        $script:StageTwoJson = Get-FixtureText -Relative 'stage-2-with-restored-refs.json'
        $mockPluginSchemaPath = Join-Path $script:RepoRoot 'tests/drill-pipeline/mock-plugin/contract.schema.json'
        $script:MockPluginSchema = if (Test-Path -LiteralPath $mockPluginSchemaPath -PathType Leaf) { Get-RepoText -Relative 'tests/drill-pipeline/mock-plugin/contract.schema.json' } else { $null }
    }

    It 'validates against the unmodified mock plug-in contract (data allows extra properties)' {
        if ($null -eq $script:MockPluginSchema) {
            Set-ItResult -Skipped -Because 'the mock plug-in contract is not part of this repository yet'
            return
        }
        $verdict = Get-SchemaVerdict -Json $script:StageTwoJson -SchemaText $script:MockPluginSchema
        $verdict.IsValid | Should -BeTrue -Because ($verdict.Messages -join '; ')
    }

    It 'is refused by that contract once a score leaves its range (control: the check can fail)' {
        if ($null -eq $script:MockPluginSchema) {
            Set-ItResult -Skipped -Because 'the mock plug-in contract is not part of this repository yet'
            return
        }
        $json = Get-MutatedJson -Json $script:StageTwoJson -Mutation { param($doc) $doc.scores.dataHealth = 2 }
        (Get-SchemaVerdict -Json $json -SchemaText $script:MockPluginSchema).IsValid | Should -BeFalse
    }

    It 'carries restored refs that all validate against the restored-ref schema' {
        $document = $script:StageTwoJson | ConvertFrom-Json -Depth 50
        $refs = @($document.data.restoredRefs)
        $refs.Count | Should -BeGreaterThan 0
        $refSchema = Get-SchemaText -Relative $script:RefSchemaPath
        foreach ($ref in $refs) {
            $verdict = Get-SchemaVerdict -Json ($ref | ConvertTo-Json -Depth 10) -SchemaText $refSchema
            $verdict.IsValid | Should -BeTrue -Because ($verdict.Messages -join '; ')
        }
    }

    It 'refuses <Name>' -ForEach @(
        @{ Name = 'a shape outside the applies-to values'; Mutation = { param($doc) $doc.shape = 'everything' } }
        @{ Name = 'an unknown key'; Mutation = { param($doc) $doc | Add-Member -NotePropertyName bucket -NotePropertyValue 'x' } }
        @{ Name = 'a missing resource id'; Mutation = { param($doc) $doc.PSObject.Properties.Remove('resourceId') } }
        @{ Name = 'an empty resource id'; Mutation = { param($doc) $doc.resourceId = '' } }
    ) {
        $json = Get-FixtureText -Relative 'restored-refs/valid-blob-container.json'
        $verdict = Get-SchemaVerdict -Json (Get-MutatedJson -Json $json -Mutation $Mutation) -SchemaText (Get-SchemaText -Relative $script:RefSchemaPath)
        $verdict.IsValid | Should -BeFalse -Because $Name
    }
}
