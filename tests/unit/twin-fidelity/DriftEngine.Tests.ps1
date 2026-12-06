#Requires -Version 7.4
#Requires -Modules Pester

# The drift engine: the TwinDriftResult schema, the module surface, the severity function, the result check, the finding, the culture, the plan reader and the fixtures under
# tests/twin-fidelity/fixtures/drift.
#
# The schema is the contract that TwinStage.psm1 reads. It is tested from outside: the member table below is written here a second time on purpose (from the design of the engine, not from the schema file), so a member that the schema loses or gains is found; every defect of every document is one change to a valid fixture (a JsonNode edit, so
# that no date or number is converted on the way); a verdict is the boolean of Test-Json (a violation of "not" has no message on any version). A schema test that fails only under
# load and passes alone is the machine (JsonSchema.Net has a 5 second regular expression timeout); run it alone before you change anything.
#
# The expected numbers of the golden cases are computed by hand, never by the engine under test.
#
# The tests of the engine are four files, because no file of the repository may pass 3,000 lines, and all four dot-source DriftEngineTestSupport.ps1, which holds the setup that they share (the paths,
# the modules, the stand-in for az, the helpers that read a fixture and edit a document, and the fakes of the Resource Graph door). This file holds the schema, the module surface, the severity
# function, the result check, the finding, the culture and the plan reader. DriftEngine.Controls.Tests.ps1 (not in this repository yet) holds ConvertTo-ControlSet and Get-TwinDriftScore, DriftEngine.Door.Tests.ps1 holds the first
# Contexts of the Describe of the Resource Graph door (the queries, the retry, the options, the groups and the run against the faked door) and DriftEngine.Stage.Tests.ps1 holds the rest of it
# (the poll for the twin, the topology source, the preflight, the entrypoint of the stage module, its gate and its descriptor).

[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'New-* here build test data and change no state')]
param()

BeforeDiscovery {
    $repoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..' '..' '..')).Path
    $fixtureDir = Join-Path $repoRoot 'tests' 'twin-fidelity' 'fixtures' 'drift'

    # What the schema says of each object, written from the design of the engine, not from the schema file. The path is where such an object sits in results/full-weighted-warn.json,
    # whose fifth category (rbac) is compared and has a change.
    $script:ObjectTable = @(
        @{ Def = 'root'; Path = @(); Required = @('schemaVersion', 'runId', 'profile', 'thresholds', 'state', 'score', 'severity', 'categories', 'allowances', 'sides', 'readAt') }
        @{ Def = 'thresholds'; Path = @('thresholds'); Required = @('warnPercent', 'criticalPercent', 'basis') }
        @{ Def = 'score'; Path = @('score'); Required = @('ratioPercent', 'weightedPercent', 'lowerBound') }
        @{ Def = 'category'; Path = @('categories', 4); Required = @('id', 'state', 'reason', 'controls', 'weight', 'changes') }
        @{ Def = 'controls'; Path = @('categories', 4, 'controls'); Required = @('total', 'changed') }
        @{ Def = 'change'; Path = @('categories', 4, 'changes', 0); Required = @('controlId', 'kind', 'field') }
        @{ Def = 'allowance'; Path = @('allowances', 0); Required = @('kind', 'ref', 'reason') }
        @{ Def = 'sides'; Path = @('sides'); Required = @('source', 'twin') }
    )
    $script:ObjectCase = @($script:ObjectTable | ForEach-Object { @{ Def = $_.Def; Path = $_.Path } })
    $script:RequiredCase = @(foreach ($tableRow in $script:ObjectTable) { foreach ($member in $tableRow.Required) { @{ Def = $tableRow.Def; Path = $tableRow.Path; Member = $member } } })

    # The member names that a secret can have, in three spellings each: whole, upper case and inside a longer name. Every object is closed, so each is refused, with a value or without.
    $word = @('password', 'secret', 'token', 'connectionstring', 'accountkey', 'sastoken')
    $secretName = @(foreach ($item in $word) {
            $item
            $item.ToUpperInvariant()
            'my' + $item.Substring(0, 1).ToUpperInvariant() + $item.Substring(1) + 'Value'
        })
    $script:SecretCase = @(foreach ($object in $script:ObjectTable) { foreach ($name in $secretName) { @{ Def = $object.Def; Path = $object.Path; Name = $name } } })

    $script:ValidFile = @(Get-ChildItem -LiteralPath (Join-Path $fixtureDir 'results') -Filter '*.json' -File | Sort-Object -Property Name | ForEach-Object { @{ Name = $_.Name; Path = $_.FullName } })
    $script:InvalidFile = @(Get-ChildItem -LiteralPath (Join-Path $fixtureDir 'invalid') -Filter '*.json' -File | Sort-Object -Property Name | ForEach-Object { @{ Name = $_.Name; Path = $_.FullName } })

    # One change to results/full-weighted-warn.json (scored, warn): the member (a path), the JSON text that it gets, and whether the schema accepts the result. The percentages of the
    # base are 14.2857 and 31.8182. A null is the text null: the data holds no $null.
    $script:EditCase = @(
        @{ Name = 'a runId in upper case'; Path = @('runId'); Json = '"Drift-001"'; Valid = $false }
        @{ Name = 'a runId with a trailing line feed (the anchor is (?![\s\S]), not $)'; Path = @('runId'); Json = '"drift-001\n"'; Valid = $false }
        @{ Name = 'a runId of 41 characters'; Path = @('runId'); Json = ('"a' + ('b' * 40) + '"'); Valid = $false }
        @{ Name = 'a runId of 40 characters'; Path = @('runId'); Json = ('"a' + ('b' * 39) + '"'); Valid = $true }
        @{ Name = 'a runId that starts with a hyphen'; Path = @('runId'); Json = '"-drift"'; Valid = $false }
        @{ Name = 'a runId with an underscore'; Path = @('runId'); Json = '"drift_001"'; Valid = $false }
        @{ Name = 'a profile of neither name'; Path = @('profile'); Json = '"partial"'; Valid = $false }
        @{ Name = 'schemaVersion 2'; Path = @('schemaVersion'); Json = '2'; Valid = $false }
        @{ Name = 'schemaVersion as text'; Path = @('schemaVersion'); Json = '"1"'; Valid = $false }
        @{ Name = 'a state of no name'; Path = @('state'); Json = '"done"'; Valid = $false }
        @{ Name = 'scored with a null score'; Path = @('score'); Json = 'null'; Valid = $false }
        @{ Name = 'scored with the severity unknown'; Path = @('severity'); Json = '"unknown"'; Valid = $false }
        @{ Name = 'a severity of no name'; Path = @('severity'); Json = '"high"'; Valid = $false }
        @{ Name = 'unknown with a score (the state alone changed)'; Path = @('state'); Json = '"unknown"'; Valid = $false }
        @{ Name = 'skipped with a score (the state alone changed)'; Path = @('state'); Json = '"skipped"'; Valid = $false }
        @{ Name = 'ratioPercent below 0'; Path = @('score', 'ratioPercent'); Json = '-0.0001'; Valid = $false }
        @{ Name = 'ratioPercent above 100'; Path = @('score', 'ratioPercent'); Json = '100.0001'; Valid = $false }
        @{ Name = 'ratioPercent 100'; Path = @('score', 'ratioPercent'); Json = '100'; Valid = $true }
        @{ Name = 'ratioPercent 0'; Path = @('score', 'ratioPercent'); Json = '0'; Valid = $true }
        @{ Name = 'weightedPercent above 100'; Path = @('score', 'weightedPercent'); Json = '100.5'; Valid = $false }
        @{ Name = 'weightedPercent below 0'; Path = @('score', 'weightedPercent'); Json = '-1'; Valid = $false }
        @{ Name = 'lowerBound as text'; Path = @('score', 'lowerBound'); Json = '"false"'; Valid = $false }
        @{ Name = 'warnPercent above 100'; Path = @('thresholds', 'warnPercent'); Json = '100.5'; Valid = $false }
        @{ Name = 'criticalPercent below 0'; Path = @('thresholds', 'criticalPercent'); Json = '-1'; Valid = $false }
        @{ Name = 'a basis of neither name'; Path = @('thresholds', 'basis'); Json = '"mean"'; Valid = $false }
        @{ Name = 'a readAt with no Z'; Path = @('readAt'); Json = '"2026-11-11T10:00:00"'; Valid = $false }
        @{ Name = 'a readAt with an offset'; Path = @('readAt'); Json = '"2026-11-11T10:00:00+00:00"'; Valid = $false }
        @{ Name = 'a readAt with fractional seconds'; Path = @('readAt'); Json = '"2026-11-11T10:00:00.5Z"'; Valid = $false }
        @{ Name = 'a readAt that is a date'; Path = @('readAt'); Json = '"2026-11-11"'; Valid = $false }
        @{ Name = 'a readAt in lower case'; Path = @('readAt'); Json = '"2026-11-11t10:00:00z"'; Valid = $false }
        @{ Name = 'a readAt with a trailing line feed'; Path = @('readAt'); Json = '"2026-11-11T10:00:00Z\n"'; Valid = $false }
        @{ Name = 'a compared category with a reason'; Path = @('categories', 4, 'reason'); Json = '"by-design"'; Valid = $false }
        @{ Name = 'a compared category with no controls'; Path = @('categories', 4, 'controls', 'total'); Json = '0'; Valid = $false }
        @{ Name = 'a not-applicable category with controls'; Path = @('categories', 1, 'controls', 'total'); Json = '1'; Valid = $false }
        @{ Name = 'a not-applicable category with a changed count'; Path = @('categories', 1, 'controls', 'changed'); Json = '1'; Valid = $false }
        @{ Name = 'a not-applicable category with a change'; Path = @('categories', 1, 'changes'); Json = '[{"controlId":"networking/subnet/subnet-1","kind":"missing","field":null}]'; Valid = $false }
        @{ Name = 'a not-applicable category with no reason'; Path = @('categories', 1, 'reason'); Json = 'null'; Valid = $false }
        @{ Name = 'a not-applicable category with the reason unreadable'; Path = @('categories', 1, 'reason'); Json = '"unreadable"'; Valid = $false }
        @{ Name = 'a not-applicable category with the reason twin-absent'; Path = @('categories', 1, 'reason'); Json = '"twin-absent"'; Valid = $false }
        @{ Name = 'a not-applicable category with the reason source-absent'; Path = @('categories', 1, 'reason'); Json = '"source-absent"'; Valid = $true }
        @{ Name = 'a not-applicable category with the reason not-selected'; Path = @('categories', 1, 'reason'); Json = '"not-selected"'; Valid = $true }
        @{ Name = 'an unknown category with the reason by-design'; Path = @('categories', 1); Json = '{"id":"sku-size","state":"unknown","reason":"by-design","controls":{"total":0,"changed":0},"weight":15,"changes":[]}'; Valid = $false }
        @{ Name = 'an unknown category with the reason no-controls'; Path = @('categories', 1); Json = '{"id":"sku-size","state":"unknown","reason":"no-controls","controls":{"total":0,"changed":0},"weight":15,"changes":[]}'; Valid = $false }
        @{ Name = 'an unknown category with no reason'; Path = @('categories', 1); Json = '{"id":"sku-size","state":"unknown","reason":null,"controls":{"total":0,"changed":0},"weight":15,"changes":[]}'; Valid = $false }
        @{ Name = 'an unknown category with the reason source-not-in-topology'; Path = @('categories', 1); Json = '{"id":"sku-size","state":"unknown","reason":"source-not-in-topology","controls":{"total":0,"changed":0},"weight":15,"changes":[]}'; Valid = $true }
        @{ Name = 'an unknown category with the reason max-items'; Path = @('categories', 1); Json = '{"id":"sku-size","state":"unknown","reason":"max-items","controls":{"total":0,"changed":0},"weight":15,"changes":[]}'; Valid = $true }
        @{ Name = 'an unknown category with the reason not-converged'; Path = @('categories', 1); Json = '{"id":"sku-size","state":"unknown","reason":"not-converged","controls":{"total":0,"changed":0},"weight":15,"changes":[]}'; Valid = $true }
        @{ Name = 'a category state of no name'; Path = @('categories', 1, 'state'); Json = '"skipped"'; Valid = $false }
        @{ Name = 'a negative weight'; Path = @('categories', 1, 'weight'); Json = '-1'; Valid = $false }
        @{ Name = 'a weight of 0'; Path = @('categories', 1, 'weight'); Json = '0'; Valid = $true }
        @{ Name = 'a weight as text'; Path = @('categories', 1, 'weight'); Json = '"15"'; Valid = $false }
        @{ Name = 'a change of the kind orphaned'; Path = @('categories', 4, 'changes', 0, 'kind'); Json = '"orphaned"'; Valid = $false }
        @{ Name = 'a change of the kind restored-later'; Path = @('categories', 4, 'changes', 0, 'kind'); Json = '"restored-later"'; Valid = $false }
        @{ Name = 'a change of the kind orphan with no field'; Path = @('categories', 4, 'changes', 0, 'kind'); Json = '"orphan"'; Valid = $true }
        @{ Name = 'a missing change with a field'; Path = @('categories', 4, 'changes', 0, 'field'); Json = '"access"'; Valid = $false }
        @{ Name = 'a changed change with no field'; Path = @('categories', 4, 'changes', 0); Json = '{"controlId":"rbac/roleAssignment/a","kind":"changed","field":null}'; Valid = $false }
        @{ Name = 'a changed change with a field'; Path = @('categories', 4, 'changes', 0); Json = '{"controlId":"rbac/roleAssignment/a","kind":"changed","field":"access"}'; Valid = $true }
        @{ Name = 'a changed change with an empty field'; Path = @('categories', 4, 'changes', 0); Json = '{"controlId":"rbac/roleAssignment/a","kind":"changed","field":""}'; Valid = $false }
        @{ Name = 'a controlId that is empty'; Path = @('categories', 4, 'changes', 0, 'controlId'); Json = '""'; Valid = $false }
        @{ Name = 'a controlId with a tab'; Path = @('categories', 4, 'changes', 0, 'controlId'); Json = '"rbac/roleAssignment/a\tb"'; Valid = $false }
        @{ Name = 'a controlId with a line feed at its end'; Path = @('categories', 4, 'changes', 0, 'controlId'); Json = '"rbac/roleAssignment/a\n"'; Valid = $false }
        @{ Name = 'a controlId with a character beyond ASCII'; Path = @('categories', 4, 'changes', 0, 'controlId'); Json = '"rbac/roleAssignment/\u00e9"'; Valid = $false }
        @{ Name = 'a controlId of 513 characters'; Path = @('categories', 4, 'changes', 0, 'controlId'); Json = ('"' + ('a' * 513) + '"'); Valid = $false }
        @{ Name = 'a controlId of 512 characters'; Path = @('categories', 4, 'changes', 0, 'controlId'); Json = ('"' + ('a' * 512) + '"'); Valid = $true }
        @{ Name = 'an allowance kind of 65 characters'; Path = @('allowances', 0, 'kind'); Json = ('"' + ('a' * 65) + '"'); Valid = $false }
        @{ Name = 'an allowance kind of 64 characters'; Path = @('allowances', 0, 'kind'); Json = ('"' + ('a' * 64) + '"'); Valid = $true }
        @{ Name = 'an allowance reason of 257 characters'; Path = @('allowances', 0, 'reason'); Json = ('"' + ('a' * 257) + '"'); Valid = $false }
        @{ Name = 'an allowance reason of 256 characters'; Path = @('allowances', 0, 'reason'); Json = ('"' + ('a' * 256) + '"'); Valid = $true }
        @{ Name = 'an allowance with an empty ref'; Path = @('allowances', 0, 'ref'); Json = '""'; Valid = $false }
        @{ Name = 'an allowance with a ref beyond ASCII'; Path = @('allowances', 0, 'ref'); Json = '"subnet-\u00e9"'; Valid = $false }
        @{ Name = 'a source side of no name'; Path = @('sides', 'source'); Json = '"missing"'; Valid = $false }
        @{ Name = 'a twin side that is unreadable'; Path = @('sides', 'twin'); Json = '"unreadable"'; Valid = $true }
        @{ Name = 'seven categories'; Path = @('categories', 6); Json = '{"id":"networking","state":"not-applicable","reason":"no-controls","controls":{"total":0,"changed":0},"weight":1,"changes":[]}'; Valid = $false }
        @{ Name = 'a first category that is sku-size (the order is fixed)'; Path = @('categories', 0, 'id'); Json = '"sku-size"'; Valid = $false }
        @{ Name = 'a sixth category that is rbac (the order is fixed)'; Path = @('categories', 5, 'id'); Json = '"rbac"'; Valid = $false }
        @{ Name = 'a category of no name'; Path = @('categories', 3, 'id'); Json = '"cost"'; Valid = $false }
    )

    # The data of several tests below holds the literal $null, and the guard of tests/unit/meta reads a $null in -ForEach data as a variable that only run-phase blocks assign (the tests assign
    # $null = ... to drop an output). This discovery-time assignment is what tells it that $null is not a BeforeAll variable.
    $null = $script:ObjectTable.Count
}

BeforeAll {
    . (Join-Path $PSScriptRoot 'DriftEngineTestSupport.ps1')
}

AfterAll {
    Restore-DriftEngineTestEnvironment
}

Describe 'twin-drift-result.schema.json: the identity and the closure of the schema' {
    It 'declares $id as the raw URL of its own repository path and the draft 2020-12' {
        $schema = ConvertFrom-Json -InputObject $script:SchemaText -Depth 40
        $schema.'$id' | Should -BeExactly 'https://raw.githubusercontent.com/srnichols/azure-resilience-forge/main/src/scripts/dr-pipeline/schema/twin-drift-result.schema.json'
        $schema.'$schema' | Should -BeExactly 'https://json-schema.org/draft/2020-12/schema'
    }

    It 'is closed at the root: the members of the table above, and nothing else' {
        $schema = ConvertFrom-Json -InputObject $script:SchemaText -Depth 40
        $schema.additionalProperties | Should -BeFalse
        @($schema.required | Sort-Object) | Should -Be @('allowances', 'categories', 'profile', 'readAt', 'runId', 'schemaVersion', 'score', 'severity', 'sides', 'state', 'thresholds')
        @($schema.properties.PSObject.Properties.Name | Sort-Object) | Should -Be @('allowances', 'categories', 'profile', 'readAt', 'runId', 'schemaVersion', 'score', 'severity', 'sides', 'state', 'thresholds')
    }

    It 'the base document of the edits is valid, and so is every committed result (<Name>)' -ForEach $script:ValidFile {
        Get-Verdict -Json ([System.IO.File]::ReadAllText($Path)) | Should -BeTrue
        (Test-TwinDriftResult -Path $Path).Valid | Should -BeTrue
    }

    It 'refuses the committed invalid result <Name>' -ForEach $script:InvalidFile {
        Get-Verdict -Json ([System.IO.File]::ReadAllText($Path)) | Should -BeFalse
        (Test-TwinDriftResult -Path $Path).Valid | Should -BeFalse
    }

    It 'refuses an unknown member in the <Def> object, and accepts the document with the member taken out again' -ForEach $script:ObjectCase {
        $base = Get-Fixture -Relative 'results/full-weighted-warn.json'
        $changed = Edit-Document -Text $base -Path ($Path + @('unknownMember')) -Json '1'
        Get-Verdict -Json $changed | Should -BeFalse
        Get-Verdict -Json (Edit-Document -Text $changed -Path ($Path + @('unknownMember')) -Remove) | Should -BeTrue
    }

    It 'refuses a missing <Member> in the <Def> object' -ForEach $script:RequiredCase {
        $base = Get-Fixture -Relative 'results/full-weighted-warn.json'
        Get-Verdict -Json (Edit-Document -Text $base -Path ($Path + @($Member)) -Remove) | Should -BeFalse
    }

    It 'refuses the secret-shaped member <Name> in the <Def> object, with a value and with an empty value' -ForEach $script:SecretCase {
        $base = Get-Fixture -Relative 'results/full-weighted-warn.json'
        Get-Verdict -Json (Edit-Document -Text $base -Path ($Path + @($Name)) -Json '"x"') | Should -BeFalse
        Get-Verdict -Json (Edit-Document -Text $base -Path ($Path + @($Name)) -Json '""') | Should -BeFalse
    }

    It 'has no rule left to refuse an unknown member once additionalProperties is taken out (the closure is the keyword, not a side effect)' {
        $base = Get-Fixture -Relative 'results/full-weighted-warn.json'
        $open = Get-OpenSchemaText
        Get-Verdict -Json (Edit-Document -Text $base -Path @('unknownMember') -Json '1') -SchemaText $open | Should -BeTrue
    }

    It 'gives a verdict on an edit of the base document: <Name>' -ForEach $script:EditCase {
        $base = Get-Fixture -Relative 'results/full-weighted-warn.json'
        Get-Verdict -Json (Edit-Document -Text $base -Path $Path -Json $Json) | Should -Be $Valid
    }

    It 'refuses more than 10000 allowances and accepts 10000' {
        $base = Get-Fixture -Relative 'results/full-weighted-warn.json'
        $item = '{"kind":"subnet","ref":"subnet-1","reason":"platform-subnet"}'
        $many = '[' + ((1..10000 | ForEach-Object { $item }) -join ',') + ']'
        Get-Verdict -Json (Edit-Document -Text $base -Path @('allowances') -Json $many) | Should -BeTrue
        $tooMany = '[' + ((1..10001 | ForEach-Object { $item }) -join ',') + ']'
        Get-Verdict -Json (Edit-Document -Text $base -Path @('allowances') -Json $tooMany) | Should -BeFalse
    }

    It 'refuses a skipped result that has a score, an unknown result that has a severity, and accepts them without' {
        $skipped = Get-Fixture -Relative 'results/twin-absent-e2.json'
        $unknown = Get-Fixture -Relative 'results/unknown-unreadable.json'
        $score = '{"ratioPercent":0,"weightedPercent":0,"lowerBound":false}'
        Get-Verdict -Json $skipped | Should -BeTrue
        Get-Verdict -Json (Edit-Document -Text $skipped -Path @('score') -Json $score) | Should -BeFalse
        Get-Verdict -Json (Edit-Document -Text $skipped -Path @('severity') -Json '"ok"') | Should -BeFalse
        Get-Verdict -Json $unknown | Should -BeTrue
        Get-Verdict -Json (Edit-Document -Text $unknown -Path @('score') -Json $score) | Should -BeFalse
        Get-Verdict -Json (Edit-Document -Text $unknown -Path @('severity') -Json '"warn"') | Should -BeFalse
    }

    It 'accepts a scored result with the severity critical and a score of 100 (case E1 of the drift specification), and refuses it with the severity unknown' {
        $e1 = Get-Fixture -Relative 'results/source-absent-e1.json'
        Get-Verdict -Json $e1 | Should -BeTrue
        Get-Verdict -Json (Edit-Document -Text $e1 -Path @('severity') -Json '"unknown"') | Should -BeFalse
    }
}

Describe 'DriftEngine.psm1: the module surface' {
    It 'exports exactly the nine functions of the module and no variable' {
        @($script:Module.ExportedFunctions.Keys | Sort-Object) | Should -Be @('ConvertTo-ControlSet', 'Get-DriftSeverity', 'Get-TwinDriftScore', 'Invoke-DriftEngine', 'Invoke-DriftReadWithBackoff', 'New-DriftFinding', 'Read-DriftPlan', 'Read-DriftSide', 'Test-TwinDriftResult')
        @($script:Module.ExportedVariables.Keys) | Should -HaveCount 0
        @($script:Module.ExportedAliases.Keys) | Should -HaveCount 0
    }

    It 'reads the property paths of the recorded manifest: the constants equal subnetPath, peeringPath and ipConfigPath' {
        $outcomePath = Join-Path $script:RepoRoot 'tests' 'twin-fidelity' 'fixtures' 'api' 'outcome.json'
        if (-not (Test-Path -LiteralPath $outcomePath -PathType Leaf)) {
            Set-ItResult -Skipped -Because 'the recorded manifest of the live read is not part of this repository'
            return
        }
        $manifest = ConvertFrom-Json -InputObject ([System.IO.File]::ReadAllText($outcomePath)) -Depth 30
        (& $script:Module { $script:SubnetPath }) | Should -BeExactly $manifest.subnetPath
        (& $script:Module { $script:PeeringPath }) | Should -BeExactly $manifest.peeringPath
        (& $script:Module { $script:IpConfigPath }) | Should -BeExactly $manifest.ipConfigPath
    }
}

Describe 'Get-DriftSeverity: the thresholds are exceeded and never reached, and the rounded value is judged' {
    It 'gives <Expected> for <Percent> at warn <Warn> and critical <Critical>' -ForEach @(
        @{ Percent = 0.0; Warn = 20.0; Critical = 50.0; Expected = 'ok' }
        @{ Percent = 19.9999; Warn = 20.0; Critical = 50.0; Expected = 'ok' }
        @{ Percent = 20.0; Warn = 20.0; Critical = 50.0; Expected = 'ok' }
        @{ Percent = 20.00004; Warn = 20.0; Critical = 50.0; Expected = 'ok' }
        @{ Percent = 20.00006; Warn = 20.0; Critical = 50.0; Expected = 'warn' }
        @{ Percent = 20.01; Warn = 20.0; Critical = 50.0; Expected = 'warn' }
        @{ Percent = 49.9999; Warn = 20.0; Critical = 50.0; Expected = 'warn' }
        @{ Percent = 50.0; Warn = 20.0; Critical = 50.0; Expected = 'warn' }
        @{ Percent = 50.00004; Warn = 20.0; Critical = 50.0; Expected = 'warn' }
        @{ Percent = 50.00006; Warn = 20.0; Critical = 50.0; Expected = 'critical' }
        @{ Percent = 50.01; Warn = 20.0; Critical = 50.0; Expected = 'critical' }
        @{ Percent = 100.0; Warn = 20.0; Critical = 50.0; Expected = 'critical' }
        @{ Percent = 10.0; Warn = 10.0; Critical = 30.0; Expected = 'ok' }
        @{ Percent = 10.01; Warn = 10.0; Critical = 30.0; Expected = 'warn' }
        @{ Percent = 30.0; Warn = 10.0; Critical = 30.0; Expected = 'warn' }
        @{ Percent = 30.01; Warn = 10.0; Critical = 30.0; Expected = 'critical' }
        @{ Percent = 0.0; Warn = 0.0; Critical = 100.0; Expected = 'ok' }
        @{ Percent = 0.0001; Warn = 0.0; Critical = 100.0; Expected = 'warn' }
        @{ Percent = 100.0; Warn = 0.0; Critical = 100.0; Expected = 'warn' }
        @{ Percent = 1.0; Warn = 0.0; Critical = 1.0; Expected = 'warn' }
        @{ Percent = 1.01; Warn = 0.0; Critical = 1.0; Expected = 'critical' }
    ) {
        Get-DriftSeverity -Percent $Percent -WarnPercent $Warn -CriticalPercent $Critical | Should -BeExactly $Expected
    }

    It 'uses 20 and 50 when no threshold is given: <Percent> is <Expected>' -ForEach @(
        @{ Percent = 20.0; Expected = 'ok' }
        @{ Percent = 20.01; Expected = 'warn' }
        @{ Percent = 50.0; Expected = 'warn' }
        @{ Percent = 50.01; Expected = 'critical' }
    ) {
        Get-DriftSeverity -Percent $Percent | Should -BeExactly $Expected
    }

    It 'gives unknown for no percentage, and unknown is not ok' {
        Get-DriftSeverity -Percent $null | Should -BeExactly 'unknown'
        Get-DriftSeverity -Percent $null -WarnPercent 1 -CriticalPercent 2 | Should -BeExactly 'unknown'
    }
}

Describe 'Test-TwinDriftResult: the schema and the arithmetic of a result' {
    It 'takes the result as an object, as JSON text and as a file, and gives the same verdict' {
        $text = Get-Fixture -Relative 'results/full-weighted-warn.json'
        $object = ConvertFrom-Json -InputObject $text -Depth 40
        (Test-TwinDriftResult -Result $object).Valid | Should -BeTrue
        (Test-TwinDriftResult -Json $text).Valid | Should -BeTrue
        (Test-TwinDriftResult -Path (Join-Path $script:DriftDir 'results' 'full-weighted-warn.json')).Valid | Should -BeTrue
        @((Test-TwinDriftResult -Json $text).Errors) | Should -HaveCount 0
    }

    It 'says Valid false and never throws for garbage: <Name>' -ForEach @(
        @{ Name = 'an empty text'; Text = '' }
        @{ Name = 'white space'; Text = '   ' }
        @{ Name = 'an open brace'; Text = '{' }
        @{ Name = 'a list'; Text = '[]' }
        @{ Name = 'a null'; Text = 'null' }
        @{ Name = 'a number'; Text = '42' }
        @{ Name = 'a string'; Text = '"text"' }
        @{ Name = 'an empty object'; Text = '{}' }
    ) {
        $verdict = Test-TwinDriftResult -Json $Text
        $verdict.Valid | Should -BeFalse
        @($verdict.Errors).Count | Should -BeGreaterThan 0
    }

    It 'says Valid false for a result that is not an object: <Name>' -ForEach @(
        @{ Name = 'a text'; Text = 'text' }
        @{ Name = 'a number'; Text = '42' }
    ) {
        (Test-TwinDriftResult -Result $Text).Valid | Should -BeFalse
        (Test-TwinDriftResult -Result $null).Valid | Should -BeFalse
    }

    It 'says Valid false for a file that does not exist, and the message holds no path' {
        $verdict = Test-TwinDriftResult -Path (Join-Path $TestDrive 'no-such-result.json')
        $verdict.Valid | Should -BeFalse
        ($verdict.Errors -join ' ') | Should -Not -Match 'no-such-result'
    }

    It 'never repeats a member name or a value of the document in its messages (the secret-shaped fixture)' {
        $verdict = Test-TwinDriftResult -Path (Join-Path $script:DriftDir 'invalid' 'secret-shaped-member.json')
        $verdict.Valid | Should -BeFalse
        ($verdict.Errors -join ' ') | Should -Not -Match 'clientSecret'
    }

    It 'refuses a category whose list of changes is not as long as controls.changed' {
        $base = Get-Fixture -Relative 'results/full-weighted-warn.json'
        $text = Edit-Document -Text $base -Path @('categories', 4, 'controls', 'changed') -Json '2'
        Get-Verdict -Json $text | Should -BeTrue
        (Test-TwinDriftResult -Json $text).Valid | Should -BeFalse
        $text = Edit-Document -Text $base -Path @('categories', 4, 'controls', 'changed') -Json '0'
        (Test-TwinDriftResult -Json $text).Valid | Should -BeFalse
    }

    It 'refuses a category that has more changed controls than controls' {
        $base = Get-Fixture -Relative 'results/full-weighted-warn.json'
        $three = '[{"controlId":"rbac/roleAssignment/a","kind":"missing","field":null},{"controlId":"rbac/roleAssignment/b","kind":"missing","field":null},{"controlId":"rbac/roleAssignment/c","kind":"orphan","field":null}]'
        $text = Edit-Document -Text (Edit-Document -Text $base -Path @('categories', 4, 'changes') -Json $three) -Path @('categories', 4, 'controls', 'changed') -Json '3'
        Get-Verdict -Json $text | Should -BeTrue
        (Test-TwinDriftResult -Json $text).Valid | Should -BeFalse
        $text = Edit-Document -Text $text -Path @('categories', 4, 'controls', 'total') -Json '3'
        (Test-TwinDriftResult -Json $text).Valid | Should -BeTrue
    }

    It 'refuses a readAt that the pattern accepts and the calendar does not: <Stamp> is <Valid>' -ForEach @(
        @{ Stamp = '2026-02-30T00:00:00Z'; Valid = $false }
        @{ Stamp = '2026-13-01T00:00:00Z'; Valid = $false }
        @{ Stamp = '2026-11-11T24:00:00Z'; Valid = $false }
        @{ Stamp = '2026-11-11T10:60:00Z'; Valid = $false }
        @{ Stamp = '2027-02-29T10:00:00Z'; Valid = $false }
        @{ Stamp = '2028-02-29T10:00:00Z'; Valid = $true }
        @{ Stamp = '2026-11-11T23:59:59Z'; Valid = $true }
    ) {
        $text = Edit-Document -Text (Get-Fixture -Relative 'results/full-weighted-warn.json') -Path @('readAt') -Json ('"' + $Stamp + '"')
        (Test-TwinDriftResult -Json $text).Valid | Should -Be $Valid
    }

    It 'raises DriftSchemaInvalid when the schema file is missing, when it accepts an empty object and when it cannot be parsed: <Name>' -ForEach @(
        @{ Name = 'missing'; Body = '' }
        @{ Name = 'an empty schema'; Body = '{}' }
        @{ Name = 'an unparsable schema'; Body = '{' }
        @{ Name = 'a schema that only types'; Body = '{"type":"object"}' }
    ) {
        $path = Join-Path $TestDrive ('schema-' + [guid]::NewGuid().ToString('N') + '.json')
        if ($Body.Length -gt 0) { [System.IO.File]::WriteAllText($path, $Body) }
        $failure = InModuleScope DriftEngine -Parameters @{ SchemaFile = $path } {
            $savedPath = $script:SchemaPath
            $savedText = $script:SchemaText
            $script:SchemaPath = $SchemaFile
            $script:SchemaText = $null
            try { $null = Get-DriftSchemaText; $null } catch { $_.FullyQualifiedErrorId } finally { $script:SchemaPath = $savedPath; $script:SchemaText = $savedText }
        }
        $failure | Should -BeExactly 'DriftSchemaInvalid'
    }
}

Describe 'New-DriftFinding: the one finding of a warn or critical result' {
    BeforeAll {
        function Get-Golden {
            param([Parameter(Mandatory)][string]$Name)
            ConvertFrom-Json -InputObject (Get-Fixture -Relative "results/$Name") -Depth 40
        }
    }

    It 'gives no finding for a severity of <Severity>' -ForEach @(
        @{ Severity = 'ok' }, @{ Severity = 'unknown' }, @{ Severity = 'WARN' }, @{ Severity = '' }
    ) {
        $drift = Get-Golden -Name 'full-weighted-warn.json'
        $drift.severity = $Severity
        New-DriftFinding -Drift $drift | Should -BeNullOrEmpty
    }

    It 'gives the finding of a warn: severity medium, category configuration, the id twin-drift, a fixed remediation and a confidence of 0.8, and no resource name' {
        $finding = New-DriftFinding -Drift (Get-Golden -Name 'full-weighted-warn.json')
        $finding.PSObject.Properties.Name | Should -Be @('id', 'severity', 'category', 'title', 'remediation', 'confidence')
        $finding.id | Should -BeExactly 'twin-drift'
        $finding.severity | Should -BeExactly 'medium'
        $finding.category | Should -BeExactly 'configuration'
        $finding.confidence | Should -Be 0.8
        $finding.remediation | Should -BeExactly 'Review the changes in the drift artifact, then align the twin with the source or declare the difference in the twin plan.'
        $finding.title | Should -BeExactly 'Twin drift is warn on the weighted basis at 31.8182%: networking 0/10, rbac 1/2, policies 1/2'
        $finding.title | Should -Not -Match 'res-|guid|vm-1|rg-1|rg-2'
    }

    It 'gives the finding of a critical result: severity critical' {
        $drift = Get-Golden -Name 'full-weighted-warn.json'
        $drift.severity = 'critical'
        (New-DriftFinding -Drift $drift).severity | Should -BeExactly 'critical'
        (New-DriftFinding -Drift $drift).title | Should -MatchExactly '^Twin drift is critical on the weighted basis at 31\.8182%'
    }

    It 'names the percentage of the basis of the result, trimmed of trailing zeros: <Basis> <Ratio> <Weighted> is <Text>' -ForEach @(
        @{ Basis = 'ratio'; Ratio = 20.5; Weighted = 70.0; Text = '20.5' }
        @{ Basis = 'weighted'; Ratio = 20.5; Weighted = 70.0; Text = '70' }
        @{ Basis = 'ratio'; Ratio = 33.3333; Weighted = 1.0; Text = '33.3333' }
        @{ Basis = 'ratio'; Ratio = 100.0; Weighted = 1.0; Text = '100' }
    ) {
        $drift = Get-Golden -Name 'full-weighted-warn.json'
        $drift.severity = 'warn'
        $drift.thresholds.basis = $Basis
        $drift.score.ratioPercent = $Ratio
        $drift.score.weightedPercent = $Weighted
        (New-DriftFinding -Drift $drift).title | Should -MatchExactly ('^Twin drift is warn on the {0} basis at {1}%: ' -f $Basis, [regex]::Escape($Text))
    }

    It 'writes the percentage with a period whatever the culture of the machine' {
        $saved = [System.Globalization.CultureInfo]::CurrentCulture
        try {
            [System.Globalization.CultureInfo]::CurrentCulture = [System.Globalization.CultureInfo]::GetCultureInfo('de-DE')
            (New-DriftFinding -Drift (Get-Golden -Name 'full-weighted-warn.json')).title | Should -MatchExactly 'at 31\.8182%'
        }
        finally { [System.Globalization.CultureInfo]::CurrentCulture = $saved }
    }

    It 'names the counts of the compared categories only, in the order of the categories' {
        $finding = New-DriftFinding -Drift (Get-Golden -Name 'full-weighted-warn.json')
        $finding.title | Should -Not -Match 'sku-size|encryption|tags'
        $finding.title.IndexOf('networking') | Should -BeLessThan $finding.title.IndexOf('rbac')
        $finding.title.IndexOf('rbac') | Should -BeLessThan $finding.title.IndexOf('policies')
    }

    It 'says that the source group was not found for E1, and names no count' {
        $finding = New-DriftFinding -Drift (Get-Golden -Name 'source-absent-e1.json')
        $finding.severity | Should -BeExactly 'critical'
        $finding.title | Should -BeExactly 'Twin drift is critical on the ratio basis at 100%: the source resource group was not found'
    }
}

Describe 'The documents under another culture: the engine writes the same result whatever the culture of the machine' {
    BeforeAll {
        function New-Row {
            param([string]$Type, [string]$Name, [hashtable]$Property = @{}, [string]$Group = 'rg-1')
            [pscustomobject]@{ id = "/subscriptions/<subscription-id>/resourceGroups/$Group/providers/$Type/$Name"; name = $Name; type = $Type.ToLowerInvariant(); location = 'westus'; resourceGroup = $Group; properties = [pscustomobject]$Property }
        }
    }

    It 'scores the same under <Culture>: names with an I, a decimal separator and a sort order do not move' -ForEach @(
        @{ Culture = 'tr-TR' }, @{ Culture = 'de-DE' }, @{ Culture = 'sv-SE' }, @{ Culture = 'invariant' }
    ) {
        $saved = [System.Globalization.CultureInfo]::CurrentCulture
        try {
            if ($Culture -ceq 'invariant') { [System.Globalization.CultureInfo]::CurrentCulture = [System.Globalization.CultureInfo]::InvariantCulture }
            else { [System.Globalization.CultureInfo]::CurrentCulture = [System.Globalization.CultureInfo]::GetCultureInfo($Culture) }
            $rules = @(1..3 | ForEach-Object { [pscustomobject]@{ name = "RULE-I-$_"; properties = [pscustomobject]@{ priority = 100; direction = 'INBOUND'; access = 'Allow'; protocol = 'Tcp'; sourcePortRange = '*'; destinationPortRange = '22'; sourceAddressPrefix = '*'; destinationAddressPrefix = '*' } } })
            $changed = @(1..3 | ForEach-Object { [pscustomobject]@{ name = "rule-i-$_"; properties = [pscustomobject]@{ priority = 100; direction = 'inbound'; access = $(if ($_ -eq 2) { 'Deny' } else { 'allow' }); protocol = 'TCP'; sourcePortRange = '*'; destinationPortRange = '22'; sourceAddressPrefix = '*'; destinationAddressPrefix = '*' } } })
            $source = ConvertTo-ControlSet -Row @((New-Row -Type 'Microsoft.Network/networkSecurityGroups' -Name 'NSG-I' -Property @{ securityRules = $rules })) -Group 'rg-1'
            $twin = ConvertTo-ControlSet -Row @((New-Row -Type 'Microsoft.Network/networkSecurityGroups' -Name 'nsg-i' -Property @{ securityRules = $changed } -Group 'rg-2')) -Group 'rg-2'
            $plan = [pscustomobject]@{ GroupName = 'rg-2'; Allowance = @(); ExpectedName = @() }
            $score = Get-TwinDriftScore -Source $source -Twin $twin -Plan $plan
            $score.Score.ratioPercent | Should -Be 33.3333
            @($score.Category[0].changes | ForEach-Object { '{0}|{1}|{2}' -f $_.controlId, $_.kind, $_.field }) | Should -Be @('networking/securityRule/RULE-I-2|changed|access')
            (ConvertTo-ScanJson -InputObject $score.Score -Depth 5) | Should -Match '"ratioPercent": 33\.3333'
        }
        finally { [System.Globalization.CultureInfo]::CurrentCulture = $saved }
    }

    It 'gives the same controls under <Culture> as under the invariant culture, and no letter that only a culture makes: a capital I in a type, a name, a role, a policy and a link' -ForEach @(
        @{ Culture = 'tr-TR' }, @{ Culture = 'de-DE' }, @{ Culture = 'sv-SE' }
    ) {
        $resourceJson = @'
[
 {"id":"/subscriptions/<subscription-id>/resourceGroups/rg-1/providers/Microsoft.Network/virtualNetworks/VNET-I","name":"VNET-I","type":"Microsoft.Network/virtualNetworks","properties":{"addressSpace":{"addressPrefixes":["192.0.2.0/24"]},"subnets":[{"name":"SUBNET-I","properties":{"addressPrefixes":["192.0.2.0/26"],"networkSecurityGroup":{"id":"/subscriptions/<subscription-id>/resourceGroups/rg-1/providers/Microsoft.Network/networkSecurityGroups/NSG-I"}}}]}},
 {"id":"/subscriptions/<subscription-id>/resourceGroups/rg-1/providers/Microsoft.Network/networkSecurityGroups/NSG-I","name":"NSG-I","type":"Microsoft.Network/networkSecurityGroups","properties":{"securityRules":[{"name":"RULE-I","properties":{"priority":100,"direction":"INBOUND","access":"ALLOW","protocol":"TCP","sourcePortRange":"*","destinationPortRange":"22","sourceAddressPrefix":"*","destinationAddressPrefix":"*"}}]}},
 {"id":"/subscriptions/<subscription-id>/resourceGroups/rg-1/providers/Microsoft.Network/routeTables/RT-I","name":"RT-I","type":"Microsoft.Network/routeTables","properties":{"routes":[{"name":"ROUTE-I","properties":{"addressPrefix":"192.0.2.0/24","nextHopType":"VIRTUALAPPLIANCE","nextHopIpAddress":"192.0.2.4"}}]}},
 {"id":"/subscriptions/<subscription-id>/resourceGroups/rg-1/providers/Microsoft.Network/privateDnsZones/ZONE-I.example","name":"ZONE-I.example","type":"Microsoft.Network/privateDnsZones","properties":{}},
 {"id":"/subscriptions/<subscription-id>/resourceGroups/rg-1/providers/Microsoft.Network/privateDnsZones/ZONE-I.example/virtualNetworkLinks/LINK-I","name":"LINK-I","type":"Microsoft.Network/privateDnsZones/virtualNetworkLinks","properties":{"virtualNetwork":{"id":"/subscriptions/<subscription-id>/resourceGroups/rg-1/providers/Microsoft.Network/virtualNetworks/VNET-I"}}},
 {"id":"/subscriptions/<subscription-id>/resourceGroups/rg-1/providers/Microsoft.Network/networkInterfaces/NIC-I","name":"NIC-I","type":"Microsoft.Network/networkInterfaces","properties":{"ipConfigurations":[{"name":"ipconfig-1","properties":{"subnet":{"id":"/subscriptions/<subscription-id>/resourceGroups/rg-1/providers/Microsoft.Network/virtualNetworks/VNET-I/subnets/SUBNET-I"}}}]}},
 {"id":"/subscriptions/<subscription-id>/resourceGroups/rg-1/providers/Microsoft.Compute/virtualMachines/VM-I","name":"VM-I","type":"Microsoft.Compute/virtualMachines","properties":{"hardwareProfile":{"vmSize":"STANDARD_D4S_V5"},"securityProfile":{"securityType":"TRUSTEDLAUNCH"}}},
 {"id":"/subscriptions/<subscription-id>/resourceGroups/rg-1/providers/Microsoft.Compute/disks/DISK-I","name":"DISK-I","type":"Microsoft.Compute/disks","sku":{"name":"PREMIUM_LRS"},"properties":{}},
 {"id":"/subscriptions/<subscription-id>/resourceGroups/rg-1/providers/Microsoft.ManagedIdentity/userAssignedIdentities/ID-I","name":"ID-I","type":"Microsoft.ManagedIdentity/userAssignedIdentities","properties":{}},
 {"id":"/subscriptions/<subscription-id>/resourceGroups/rg-1/providers/Microsoft.Insights/components/INSIGHTS-I","name":"INSIGHTS-I","type":"Microsoft.Insights/components","properties":{}}
]
'@
        $roleJson = '[{"id":"/x/res-1","name":"res-1","type":"microsoft.authorization/roleassignments","properties":{"roleDefinitionId":"/subscriptions/<subscription-id>/providers/Microsoft.Authorization/roleDefinitions/ROLE-I","principalId":"PRINCIPAL-I","principalType":"SERVICEPRINCIPAL-I","scope":"/subscriptions/<subscription-id>/resourceGroups/rg-1/providers/Microsoft.Compute/virtualMachines/VM-I"}}]'
        $policyJson = '[{"id":"/x/res-2","name":"res-2","type":"microsoft.policyinsights/policystates","properties":{"policyAssignmentName":"ASSIGNMENT-I","policyDefinitionName":"DEFINITION-I","complianceState":"NONCOMPLIANT"}}]'
        function Get-ControlText {
            param([Parameter(Mandatory)][string]$Json, [Parameter(Mandatory)][string]$Table)
            $set = ConvertTo-ControlSet -Row @(ConvertFrom-Json -InputObject $Json -Depth 20) -Group 'rg-1' -Table $Table
            $line = [System.Collections.Generic.List[string]]::new()
            foreach ($control in $set.Control) {
                $pair = foreach ($member in $control.Field.Keys) { $member + '=' + $control.Field[$member] }
                $line.Add(('{0}|{1}|{2}|{3}|{4}|{5}|{6}' -f $control.Category, $control.Kind, $control.Key, $control.Name, $control.Ref, $control.Parent, ($pair -join ';')))
            }
            foreach ($entry in $set.Resource) { $line.Add(('resource|{0}|{1}|{2}' -f $entry.Key, $entry.Type, $entry.Name)) }
            $line -join "`n"
        }
        $saved = [System.Globalization.CultureInfo]::CurrentCulture
        try {
            [System.Globalization.CultureInfo]::CurrentCulture = [System.Globalization.CultureInfo]::InvariantCulture
            $reference = @{ resources = (Get-ControlText -Json $resourceJson -Table 'resources'); authorizationresources = (Get-ControlText -Json $roleJson -Table 'authorizationresources'); policyresources = (Get-ControlText -Json $policyJson -Table 'policyresources') }
            [System.Globalization.CultureInfo]::CurrentCulture = [System.Globalization.CultureInfo]::GetCultureInfo($Culture)
            $other = @{ resources = (Get-ControlText -Json $resourceJson -Table 'resources'); authorizationresources = (Get-ControlText -Json $roleJson -Table 'authorizationresources'); policyresources = (Get-ControlText -Json $policyJson -Table 'policyresources') }
        }
        finally { [System.Globalization.CultureInfo]::CurrentCulture = $saved }
        foreach ($table in @('resources', 'authorizationresources', 'policyresources')) {
            $reference[$table] | Should -Not -BeNullOrEmpty
            [regex]::IsMatch($reference[$table], '[^\x00-\x7F]') | Should -BeFalse
            $other[$table] | Should -BeExactly $reference[$table] -Because $table
        }
        $reference['resources'] | Should -Match 'networking\|networkInterface\|nic-i\|NIC-I'
        $reference['authorizationresources'] | Should -Match 'role-i\|principal-i\|serviceprincipal-i\|/providers/microsoft.compute/virtualmachines/vm-i'
        $reference['policyresources'] | Should -Match 'assignment-i\|definition-i'
    }
}

Describe 'Read-DriftPlan: the one reader of the twin plan of the twin builder' {
    BeforeAll {
        $script:PlanText = Get-Fixture -Relative 'plan/twin-builder.plan.json'
        function Write-Plan {
            param([Parameter(Mandatory)][AllowEmptyString()][string]$Text)
            $path = Join-Path $TestDrive ('plan-' + [guid]::NewGuid().ToString('N') + '.json')
            [System.IO.File]::WriteAllText($path, $Text)
            $path
        }
        function Get-PlanError {
            param([Parameter(Mandatory)][string]$Path)
            try { $null = Read-DriftPlan -Path $Path; $null } catch { $_ }
        }
    }

    It 'reads the group and the twelve allowances of the fixture in the order omitted, substituted, added' {
        $plan = Read-DriftPlan -Path (Join-Path $script:DriftDir 'plan' 'twin-builder.plan.json')
        $plan.GroupName | Should -BeExactly 'rg-2'
        $line = @($plan.Allowance | ForEach-Object { '{0}|{1}|{2}|{3}|{4}|{5}' -f $_.Origin, $_.Kind, $_.Ref, $_.Reason, $_.From, $_.To })
        $line | Should -Be @(
            'omitted|subnet|GatewaySubnet|platform-subnet||'
            'omitted|peering|vnet-1|peering||'
            'omitted|privateEndpoint|pe-1|external-target||'
            'omitted|dnsZoneLink|zone-2|external-network||'
            'omitted|securityRule|rule-4|asg-reference||'
            'substituted|route|route-1|next-hop-not-allowed|Internet|None'
            'substituted|dnsServers|vnet-1|external-dns|custom|azure-provided'
            'substituted|securityType|vm-91|gen1-image|TrustedLaunch|Standard'
            'added|identity|id-91|twin-only||'
            'added|virtualMachine|vm-91|compute-shell||'
            'added|networkInterface|nic-91|compute-shell||'
            'added|disk|disk-91|compute-shell||'
        )
    }

    It 'reads what the plan builds, as the type and the name that the convergence poll waits for' {
        $plan = Read-DriftPlan -Path (Join-Path $script:DriftDir 'plan' 'twin-builder.plan.json')
        $pair = @($plan.ExpectedName | ForEach-Object { '{0}|{1}' -f $_.Type, $_.Name })
        $pair | Should -Be @(
            'microsoft.managedidentity/userassignedidentities|id-91'
            'microsoft.compute/virtualmachines|vm-91'
            'microsoft.network/networkinterfaces|nic-91'
            'microsoft.compute/disks|disk-91'
            'microsoft.network/virtualnetworks|vnet-1'
            'microsoft.network/networksecuritygroups|nsg-1'
            'microsoft.network/routetables|rt-1'
            'microsoft.network/privatednszones|zone-1'
            'microsoft.network/privatednszones|zone-2'
        )
    }

    It 'reads by property name only: members it does not read may be absent or of any shape' {
        $text = $script:PlanText
        foreach ($member in @('source', 'summary', 'schemaVersion', 'tags')) { $text = Edit-Document -Text $text -Path @($member) -Remove }
        foreach ($member in @('mode', 'region')) { $text = Edit-Document -Text $text -Path @('group', $member) -Remove }
        $text = Edit-Document -Text $text -Path @('network', 'vnets', 0, 'subnets') -Json '"not a list"'
        $text = Edit-Document -Text $text -Path @('network', 'securityGroups', 0, 'rules') -Json '5'
        $plan = Read-DriftPlan -Path (Write-Plan -Text $text)
        $plan.GroupName | Should -BeExactly 'rg-2'
        @($plan.Allowance) | Should -HaveCount 12
        @($plan.ExpectedName) | Should -HaveCount 9
    }

    It 'reads the group name from group.name and from nothing else' {
        $plan = Read-DriftPlan -Path (Write-Plan -Text (Edit-Document -Text $script:PlanText -Path @('group', 'name') -Json '"rg-9"'))
        $plan.GroupName | Should -BeExactly 'rg-9'
    }

    It 'lists an item of a kind it does not know, and the kind is kept as it was written' {
        $text = Edit-Document -Text $script:PlanText -Path @('omitted', 5) -Json '{"kind":"nonsenseKind","ref":"thing-1","reason":"a-reason"}'
        $plan = Read-DriftPlan -Path (Write-Plan -Text $text)
        @($plan.Allowance) | Should -HaveCount 13
        $unknown = @($plan.Allowance | Where-Object { $_.Kind -ceq 'nonsenseKind' })
        $unknown | Should -HaveCount 1
        $unknown[0].Origin | Should -BeExactly 'omitted'
        $unknown[0].Ref | Should -BeExactly 'thing-1'
        @($plan.ExpectedName) | Should -HaveCount 9
    }

    It 'does not wait for an added item of a kind it does not know' {
        $text = Edit-Document -Text $script:PlanText -Path @('added', 4) -Json '{"kind":"nonsenseKind","ref":"thing-1","reason":"a-reason"}'
        @((Read-DriftPlan -Path (Write-Plan -Text $text)).ExpectedName) | Should -HaveCount 9
    }

    It 'keeps a from and a to that are not text as no value' {
        $text = Edit-Document -Text $script:PlanText -Path @('substituted', 0) -Json '{"kind":"route","ref":"route-1","reason":"r","from":5,"to":{"a":1}}'
        $item = @((Read-DriftPlan -Path (Write-Plan -Text $text)).Allowance | Where-Object { $_.Origin -ceq 'substituted' })[0]
        $item.From | Should -BeNullOrEmpty
        $item.To | Should -BeNullOrEmpty
    }

    It 'raises DriftPlanMissing for a file that does not exist' {
        $failure = Get-PlanError -Path (Join-Path $TestDrive 'no-such-plan.json')
        $failure.FullyQualifiedErrorId | Should -BeExactly 'DriftPlanMissing'
    }

    It 'raises DriftPlanInvalid for a plan that is <Name>, and the message holds no value of the plan' -ForEach @(
        @{ Name = 'not JSON'; Text = 'this is not json' }
        @{ Name = 'an empty file'; Text = '' }
        @{ Name = 'a list'; Text = '[]' }
        @{ Name = 'a number'; Text = '42' }
        @{ Name = 'an object with no group'; Text = '{"omitted":[],"substituted":[],"added":[],"network":{"vnets":[],"securityGroups":[],"routeTables":[],"privateDnsZones":[]}}' }
        @{ Name = 'an object whose group has no name'; Text = '{"group":{},"omitted":[],"substituted":[],"added":[],"network":{"vnets":[],"securityGroups":[],"routeTables":[],"privateDnsZones":[]}}' }
        @{ Name = 'an object whose group name is a number'; Text = '{"group":{"name":5},"omitted":[],"substituted":[],"added":[],"network":{"vnets":[],"securityGroups":[],"routeTables":[],"privateDnsZones":[]}}' }
        @{ Name = 'an object whose group name is blank'; Text = '{"group":{"name":"  "},"omitted":[],"substituted":[],"added":[],"network":{"vnets":[],"securityGroups":[],"routeTables":[],"privateDnsZones":[]}}' }
    ) {
        $failure = Get-PlanError -Path (Write-Plan -Text $Text)
        $failure.FullyQualifiedErrorId | Should -BeExactly 'DriftPlanInvalid'
        $failure.Exception.Message | Should -Not -Match 'this is not json'
    }

    It 'raises DriftPlanInvalid when the list <List> is missing, is not a list or holds an item that is not an object' -ForEach @(
        @{ List = 'omitted'; Parent = @() }
        @{ List = 'substituted'; Parent = @() }
        @{ List = 'added'; Parent = @() }
        @{ List = 'vnets'; Parent = @('network') }
        @{ List = 'securityGroups'; Parent = @('network') }
        @{ List = 'routeTables'; Parent = @('network') }
        @{ List = 'privateDnsZones'; Parent = @('network') }
    ) {
        (Get-PlanError -Path (Write-Plan -Text (Edit-Document -Text $script:PlanText -Path (@($Parent) + @($List)) -Remove))).FullyQualifiedErrorId | Should -BeExactly 'DriftPlanInvalid'
        (Get-PlanError -Path (Write-Plan -Text (Edit-Document -Text $script:PlanText -Path (@($Parent) + @($List)) -Json '{"a":1}'))).FullyQualifiedErrorId | Should -BeExactly 'DriftPlanInvalid'
        (Get-PlanError -Path (Write-Plan -Text (Edit-Document -Text $script:PlanText -Path (@($Parent) + @($List)) -Json '"text"'))).FullyQualifiedErrorId | Should -BeExactly 'DriftPlanInvalid'
        (Get-PlanError -Path (Write-Plan -Text (Edit-Document -Text $script:PlanText -Path (@($Parent) + @($List, 0)) -Json '"an item that is no object"'))).FullyQualifiedErrorId | Should -BeExactly 'DriftPlanInvalid'
        (Get-PlanError -Path (Write-Plan -Text (Edit-Document -Text $script:PlanText -Path (@($Parent) + @($List)) -Json '[]'))) | Should -BeNullOrEmpty
    }

    It 'raises DriftPlanInvalid for an allowance whose <Member> is missing, blank or not text' -ForEach @(
        @{ Member = 'kind' }
        @{ Member = 'ref' }
        @{ Member = 'reason' }
    ) {
        $item = '{"kind":"route","ref":"route-1","reason":"r"}'
        foreach ($bad in @('null', '5', '""', '"   "', '[]')) {
            $changed = Edit-Document -Text $item -Path @($Member) -Json $bad
            $text = Edit-Document -Text $script:PlanText -Path @('substituted', 0) -Json $changed
            (Get-PlanError -Path (Write-Plan -Text $text)).FullyQualifiedErrorId | Should -BeExactly 'DriftPlanInvalid'
        }
        $text = Edit-Document -Text $script:PlanText -Path @('substituted', 0) -Json (Edit-Document -Text $item -Path @($Member) -Remove)
        (Get-PlanError -Path (Write-Plan -Text $text)).FullyQualifiedErrorId | Should -BeExactly 'DriftPlanInvalid'
    }

    It 'raises DriftPlanInvalid for a built item with no name: <List>' -ForEach @(
        @{ List = 'vnets'; Parent = @('network') }
        @{ List = 'securityGroups'; Parent = @('network') }
        @{ List = 'routeTables'; Parent = @('network') }
        @{ List = 'privateDnsZones'; Parent = @('network') }
    ) {
        (Get-PlanError -Path (Write-Plan -Text (Edit-Document -Text $script:PlanText -Path (@($Parent) + @($List, 0, 'name')) -Remove))).FullyQualifiedErrorId | Should -BeExactly 'DriftPlanInvalid'
        (Get-PlanError -Path (Write-Plan -Text (Edit-Document -Text $script:PlanText -Path (@($Parent) + @($List, 0, 'name')) -Json '7'))).FullyQualifiedErrorId | Should -BeExactly 'DriftPlanInvalid'
        (Get-PlanError -Path (Write-Plan -Text (Edit-Document -Text $script:PlanText -Path (@($Parent) + @($List, 0, 'name')) -Json '""'))).FullyQualifiedErrorId | Should -BeExactly 'DriftPlanInvalid'
    }

    It 'raises DriftPlanInvalid for a file over 4 MiB, and reads one just under it' {
        $filler = ' ' * (4MB + 16)
        $over = $script:PlanText.TrimEnd() + $filler
        (Get-PlanError -Path (Write-Plan -Text $over)).FullyQualifiedErrorId | Should -BeExactly 'DriftPlanInvalid'
        $under = $script:PlanText.TrimEnd() + (' ' * (4MB - $script:PlanText.Length - 16))
        (Get-PlanError -Path (Write-Plan -Text $under)) | Should -BeNullOrEmpty
    }

    It 'keeps a date-like text as text (no date conversion on the way)' {
        $text = Edit-Document -Text $script:PlanText -Path @('substituted', 0) -Json '{"kind":"route","ref":"2026-11-11T10:00:00Z","reason":"2026-01-02","from":"2026-11-11","to":"1e3"}'
        $item = @((Read-DriftPlan -Path (Write-Plan -Text $text)).Allowance | Where-Object { $_.Origin -ceq 'substituted' })[0]
        $item.Ref | Should -BeExactly '2026-11-11T10:00:00Z'
        $item.Reason | Should -BeExactly '2026-01-02'
        $item.From | Should -BeExactly '2026-11-11'
        $item.To | Should -BeExactly '1e3'
    }
}
