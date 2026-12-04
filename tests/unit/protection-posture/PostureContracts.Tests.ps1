#Requires -Version 7.4
#Requires -Modules Pester

# the three contracts of the protection posture reader (the report, the module artifact and the baseline). What it guards:
#   protection-posture.schema.json, posture-module-artifact.schema.json and posture-baseline.schema.json are closed JSON Schemas 2020-12
#   with the $id that the schema convention fixes, none of them accepts an empty object, every $ref has its definition and every definition is
#   used; every valid case of tests/protection-posture/fixtures/reader/schema is accepted and every invalid one refused (a missing gate, a decision outside
#   pass, warn and block, an unknown fact value, an extra top-level key, a scope that is not the scope object, an upper-case subscription id, a
#   baseline check outside the registry, and the rest of the case files), null counts are valid, and a text that has the shape of a
#   signed token, a SAS signature or a storage key is refused wherever the schemas hold free text (built here at run time: no file holds one);
#   the definitions that the report and the artifact share are the same text, and so are the stage-result contract definitions that they copy; and the committed
#   baseline holds the 23 checks of the check registry at the default severities, each remediation names the feature, links its Learn page and
#   offers no command that changes a setting.
# Nothing here calls Azure, writes a file or loads a module.

BeforeDiscovery {
    . (Join-Path $PSScriptRoot '..' '..' 'protection-posture' 'fixtures' 'reader' 'ReaderTestSupport.ps1')
    $discoveryRoot = (Resolve-Path (Join-Path $PSScriptRoot '..' '..' '..')).Path

    $script:SchemaFileRow = @(
        @{ Kind = 'report'; Relative = 'src/scripts/dr-pipeline/schema/protection-posture.schema.json' }
        @{ Kind = 'artifact'; Relative = 'src/scripts/dr-pipeline/schema/posture-module-artifact.schema.json' }
        @{ Kind = 'baseline'; Relative = 'src/manifests/schema/posture-baseline.schema.json' }
    )

    $script:ValidCaseRow = [System.Collections.Generic.List[hashtable]]::new()
    $script:InvalidCaseRow = [System.Collections.Generic.List[hashtable]]::new()
    foreach ($kind in 'report', 'artifact', 'baseline') {
        $caseFile = Get-Content -LiteralPath (Join-Path $discoveryRoot 'tests' 'protection-posture' 'fixtures' 'reader' 'schema' "$kind.cases.json") -Raw | ConvertFrom-Json
        foreach ($case in @($caseFile.valid)) { $script:ValidCaseRow.Add(@{ Kind = $kind; Name = [string]$case.name }) }
        foreach ($case in @($caseFile.invalid)) { $script:InvalidCaseRow.Add(@{ Kind = $kind; Name = [string]$case.name }) }
    }

    $learn = 'See https://learn.microsoft.com/en-us/azure/backup/backup-overview '
    $script:SecretRow = [System.Collections.Generic.List[hashtable]]::new()
    foreach ($shape in 'jwt', 'sas', 'key') {
        $script:SecretRow.Add(@{ Shape = $shape; Document = 'report'; Where = 'a finding title'; Path = @('findings', 0, 'title'); Prefix = '' })
        $script:SecretRow.Add(@{ Shape = $shape; Document = 'report'; Where = 'a finding remediation'; Path = @('findings', 0, 'remediation'); Prefix = '' })
        $script:SecretRow.Add(@{ Shape = $shape; Document = 'report'; Where = 'a finding evidence reference'; Path = @('findings', 0, 'evidenceRef'); Prefix = '' })
        $script:SecretRow.Add(@{ Shape = $shape; Document = 'artifact'; Where = 'a finding title'; Path = @('findings', 0, 'title'); Prefix = '' })
        $script:SecretRow.Add(@{ Shape = $shape; Document = 'artifact'; Where = 'an override reason'; Path = @('overrides', 0, 'reason'); Prefix = '' })
        $script:SecretRow.Add(@{ Shape = $shape; Document = 'artifact'; Where = 'an override approver'; Path = @('overrides', 0, 'approvedBy'); Prefix = '' })
        $script:SecretRow.Add(@{ Shape = $shape; Document = 'baseline'; Where = 'the description'; Path = @('description'); Prefix = '' })
        $script:SecretRow.Add(@{ Shape = $shape; Document = 'baseline'; Where = 'a check title'; Path = @('checks', 'vault-immutability.state', 'title'); Prefix = '' })
        $script:SecretRow.Add(@{ Shape = $shape; Document = 'baseline'; Where = 'a check remediation'; Path = @('checks', 'vault-immutability.state', 'remediation'); Prefix = $learn })
    }

    # The check registry, written out here on its own: the oracle that the baseline file, the baseline schema and,
    # in ProtectionPosture.Tests.ps1, the constants block of the module are all compared with. Variant: the severity of a variant of the check.
    $script:RegistryRow = @(
        @{ Id = 'vault-immutability.state'; Severity = 'high'; Variant = @{ Disabled = 'high'; Unlocked = 'medium' } }
        @{ Id = 'vault-immutability.duration'; Severity = 'medium'; Variant = @{ 'not-evaluated' = 'info' } }
        @{ Id = 'vault-resource-guard.association'; Severity = 'high'; Variant = @{} }
        @{ Id = 'vault-resource-guard.isolation'; Severity = 'medium'; Variant = @{ 'same-subscription' = 'medium'; unknown = 'info' } }
        @{ Id = 'vault-soft-delete.state'; Severity = 'high'; Variant = @{ Off = 'high'; On = 'low' } }
        @{ Id = 'vault-soft-delete.retention'; Severity = 'low'; Variant = @{} }
        @{ Id = 'vault-network.restore-path'; Severity = 'high'; Variant = @{ 'non-vm-item' = 'high'; 'vm-items-only' = 'low' } }
        @{ Id = 'vault-network.public-access'; Severity = 'low'; Variant = @{} }
        @{ Id = 'vault-cmk.key-choice'; Severity = 'medium'; Variant = @{} }
        @{ Id = 'vault-cmk.key-vault-protection'; Severity = 'high'; Variant = @{} }
        @{ Id = 'restore-readiness.cross-region'; Severity = 'high'; Variant = @{} }
        @{ Id = 'restore-readiness.cross-subscription'; Severity = 'high'; Variant = @{} }
        @{ Id = 'restore-readiness.zonal'; Severity = 'medium'; Variant = @{} }
        @{ Id = 'restore-readiness.vault-tier'; Severity = 'high'; Variant = @{} }
        @{ Id = 'air-gap-pattern.vault-isolation'; Severity = 'medium'; Variant = @{} }
        @{ Id = 'air-gap-pattern.guard-isolation'; Severity = 'medium'; Variant = @{} }
        @{ Id = 'air-gap-pattern.drill-isolation'; Severity = 'low'; Variant = @{} }
        @{ Id = 'air-gap-pattern.evidence-immutability'; Severity = 'medium'; Variant = @{} }
        @{ Id = 'recoverability-inventory.unprotected'; Severity = 'medium'; Variant = @{} }
        @{ Id = 'recoverability-inventory.backup-failing'; Severity = 'medium'; Variant = @{} }
        @{ Id = 'recoverability-inventory.never-drilled'; Severity = 'medium'; Variant = @{} }
        @{ Id = 'recoverability-inventory.last-drill-failed'; Severity = 'medium'; Variant = @{} }
        @{ Id = 'recoverability-inventory.overdue'; Severity = 'low'; Variant = @{} }
    )

    $script:SharedDefinitionRow = @(
        'timestamp', 'token', 'safeText', 'armId', 'severity', 'category', 'finding', 'vaultType', 'immutability', 'resourceGuard', 'softDelete', 'cmk',
        'privateEndpoint', 'items'
    ) | ForEach-Object { @{ Name = $_ } }

    $script:C201DefinitionRow = @(
        @{ Document = 'report'; Name = 'severity' }
        @{ Document = 'report'; Name = 'category' }
        @{ Document = 'artifact'; Name = 'severity' }
        @{ Document = 'artifact'; Name = 'category' }
        @{ Document = 'artifact'; Name = 'coverage' }
        @{ Document = 'artifact'; Name = 'scope' }
    )
}

BeforeAll {
    . (Join-Path $PSScriptRoot '..' '..' 'protection-posture' 'fixtures' 'reader' 'ReaderTestSupport.ps1')
    $script:RepoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..' '..' '..')).Path
    $script:SchemaPath = @{
        report   = 'src/scripts/dr-pipeline/schema/protection-posture.schema.json'
        artifact = 'src/scripts/dr-pipeline/schema/posture-module-artifact.schema.json'
        baseline = 'src/manifests/schema/posture-baseline.schema.json'
    }
    $script:SchemaText = @{}
    $script:Schema = @{}
    $script:CaseSet = @{}
    foreach ($kind in 'report', 'artifact', 'baseline') {
        $script:SchemaText[$kind] = Read-ReaderText -Path (Join-Path $script:RepoRoot ($script:SchemaPath[$kind] -replace '/', [System.IO.Path]::DirectorySeparatorChar))
        $script:Schema[$kind] = $script:SchemaText[$kind] | ConvertFrom-Json
        $script:CaseSet[$kind] = Get-ReaderCaseSet -RepoRoot $script:RepoRoot -CasePath (Join-Path $script:RepoRoot 'tests' 'protection-posture' 'fixtures' 'reader' 'schema' "$kind.cases.json")
    }
    $script:ArtifactWithOverride = @($script:CaseSet['artifact'].Valid | Where-Object { $_.Name -ceq 'an applied override' })[0].Json
    $script:BaselinePath = Join-Path $script:RepoRoot 'src' 'manifests' 'catalog' 'posture-baselines' 'forge-protection-baseline.json'
    $script:BaselineText = Read-ReaderText -Path $script:BaselinePath
    $script:Baseline = $script:BaselineText | ConvertFrom-Json
    $script:C201 = (Read-ReaderText -Path (Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'schema' 'stage-module-result.schema.json')) | ConvertFrom-Json

    function Get-SchemaRefName {
        param([AllowNull()][object]$Node)
        if ($null -eq $Node -or $Node -is [string] -or $Node -is [System.ValueType]) { return }
        if ($Node -is [System.Array]) { foreach ($item in $Node) { Get-SchemaRefName -Node $item }; return }
        foreach ($property in $Node.PSObject.Properties) {
            if ($property.Name -ceq '$ref' -and $property.Value -is [string]) { $property.Value }
            else { Get-SchemaRefName -Node $property.Value }
        }
    }

    function Get-DefinitionObject {
        param([Parameter(Mandatory)][object]$Schema, [Parameter(Mandatory)][string]$Name)
        $property = $Schema.'$defs'.PSObject.Properties[$Name]
        if ($null -eq $property) { return $null }
        $property.Value
    }
}

Describe 'The schema files of the posture reader' {
    Context 'the <Kind> schema' -ForEach $script:SchemaFileRow {
        It 'is a closed object schema of JSON Schema 2020-12 with the $id of the schema convention' {
            $schema = $script:Schema[$Kind]
            $schema.'$schema' | Should -BeExactly 'https://json-schema.org/draft/2020-12/schema'
            $schema.'$id' | Should -BeExactly ('https://raw.githubusercontent.com/srnichols/azure-resilience-forge/main/' + $Relative)
            $schema.type | Should -BeExactly 'object'
            $schema.additionalProperties | Should -BeFalse
            $script:SchemaText[$Kind] | Should -Not -Match 'forge\.(azure|microsoft)\.com'
        }

        It 'refuses an empty object, so a pass is not vacuous' {
            Test-ReaderSchema -Json '{}' -SchemaText $script:SchemaText[$Kind] | Should -BeFalse
        }

        It 'has a definition for every $ref and uses every definition it has' {
            $names = @(Get-SchemaRefName -Node $script:Schema[$Kind])
            $names.Count | Should -BeGreaterThan 0
            $defined = @($script:Schema[$Kind].'$defs'.PSObject.Properties.Name)
            $used = @($names | ForEach-Object { $_ -replace '^#/\$defs/', '' } | Sort-Object -Unique)
            @($names | Where-Object { $_ -cnotmatch '^#/\$defs/[A-Za-z0-9]+$' }) | Should -BeNullOrEmpty
            @($used | Where-Object { $_ -cnotin $defined }) | Should -BeNullOrEmpty
            @($defined | Where-Object { $_ -cnotin $used }) | Should -BeNullOrEmpty
        }

        It 'holds only ASCII text, so that every reader decodes it the same way' {
            $script:SchemaText[$Kind] | Should -Not -Match '[^\x00-\x7F]'
        }
    }
}

Describe 'The report schema and the member that names the counted modules' {
    It 'requires the seven members of the report and lists modulesCounted as an optional property: the report of an earlier writer stays valid' {
        @($script:Schema['report'].required) | Should -BeExactly @('scope', 'checkedAt', 'baseline', 'vaults', 'items', 'findings', 'gate')
        @($script:Schema['report'].properties.PSObject.Properties.Name) | Should -BeExactly @('scope', 'checkedAt', 'baseline', 'vaults', 'items', 'findings', 'gate', 'modulesCounted')
        $script:Schema['report'].additionalProperties | Should -BeFalse
    }

    It 'describes modulesCounted as a list of unique tokens, with the token definition that the module ids of the stage-result contract use' {
        $member = $script:Schema['report'].properties.modulesCounted
        $member.type | Should -BeExactly 'array'
        $member.uniqueItems | Should -BeTrue
        $member.items.'$ref' | Should -BeExactly '#/$defs/token'
        $member.description | Should -Match 'module'
        $script:Schema['report'].'$defs'.token.pattern | Should -BeExactly $script:C201.'$defs'.token.pattern -Because 'a counted module is named by its the stage-result contract module id'
    }

    It 'names every member of the report in its description, so that the text that says what the report holds stays true' {
        foreach ($name in @($script:Schema['report'].properties.PSObject.Properties.Name)) { $script:Schema['report'].description | Should -Match ([regex]::Escape($name)) }
    }
}

Describe 'The cases of fixtures/reader/schema' {
    It 'the <Kind> case <Name> is accepted' -ForEach $script:ValidCaseRow {
        $set = $script:CaseSet[$Kind]
        $case = @($set.Valid | Where-Object { $_.Name -ceq $Name })
        $case.Count | Should -Be 1
        Test-ReaderSchema -Json $case[0].Json -SchemaText $set.Schema | Should -BeTrue
    }

    It 'the <Kind> case <Name> is refused' -ForEach $script:InvalidCaseRow {
        $set = $script:CaseSet[$Kind]
        $case = @($set.Invalid | Where-Object { $_.Name -ceq $Name })
        $case.Count | Should -Be 1
        Test-ReaderSchema -Json $case[0].Json -SchemaText $set.Schema | Should -BeFalse
    }

    It 'the base document of each case file is valid, and no case is listed twice' -ForEach @(@{ Kind = 'report' }, @{ Kind = 'artifact' }, @{ Kind = 'baseline' }) {
        $set = $script:CaseSet[$Kind]
        Test-ReaderSchema -Json $set.Base -SchemaText $set.Schema | Should -BeTrue
        $names = @($set.Valid | ForEach-Object { $_.Name }) + @($set.Invalid | ForEach-Object { $_.Name })
        @($names | Sort-Object -Unique).Count | Should -Be $names.Count
        $set.Valid.Count | Should -BeGreaterThan 3
        $set.Invalid.Count | Should -BeGreaterThan 10
    }

    It 'Get-ReaderCaseProblem finds nothing in the three case files' {
        foreach ($kind in 'report', 'artifact', 'baseline') {
            $problem = @(Get-ReaderCaseProblem -RepoRoot $script:RepoRoot -CasePath (Join-Path $script:RepoRoot 'tests' 'protection-posture' 'fixtures' 'reader' 'schema' "$kind.cases.json"))
            $problem | Should -BeNullOrEmpty
        }
    }

    It 'every invalid case differs from the valid document by its operations: it is refused for that change alone' {
        foreach ($kind in 'report', 'artifact', 'baseline') {
            $set = $script:CaseSet[$kind]
            foreach ($case in $set.Invalid) { $case.Json | Should -Not -BeExactly ([System.Text.Json.Nodes.JsonNode]::Parse($set.Base).ToJsonString()) }
        }
    }
}

Describe 'The operations of the case files' {
    It 'an operation that leads nowhere is an error, so that a case cannot pass for a path it did not change' {
        $case = New-ReaderSetCase -Path @('gate', 'nothing', 'here') -Value 'x'
        { Get-ReaderMutatedJson -BaseJson $script:CaseSet['report'].Base -Case $case } | Should -Throw
    }

    It 'a remove of a member that is not there is an error' {
        $case = [System.Text.Json.Nodes.JsonNode]::Parse('{"ops":[{"op":"remove","path":["gate","nothing"]}]}')
        { Get-ReaderMutatedJson -BaseJson $script:CaseSet['report'].Base -Case $case } | Should -Throw
    }

    It 'a verb other than set and remove is an error' {
        $case = [System.Text.Json.Nodes.JsonNode]::Parse('{"ops":[{"op":"merge","path":["gate"],"value":{}}]}')
        { Get-ReaderMutatedJson -BaseJson $script:CaseSet['report'].Base -Case $case } | Should -Throw
    }

    It 'set puts a JSON null and a list position, and remove takes a list item away' {
        $case = [System.Text.Json.Nodes.JsonNode]::Parse('{"ops":[{"op":"set","path":["items","protected"],"value":null},{"op":"set","path":["gate","reasons",0],"value":"x:y"},{"op":"remove","path":["vaults",0]}]}')
        $changed = Get-ReaderMutatedJson -BaseJson $script:CaseSet['report'].Base -Case $case | ConvertFrom-Json
        $changed.items.protected | Should -BeNullOrEmpty
        $changed.gate.reasons[0] | Should -BeExactly 'x:y'
        @($changed.vaults).Count | Should -Be 0
    }
}

Describe 'A text with the shape of a secret' {
    It 'is refused as <Shape> in <Where> of the <Document> document' -ForEach $script:SecretRow {
        $base = switch ($Document) {
            'report' { $script:CaseSet['report'].Base }
            'artifact' { $script:ArtifactWithOverride }
            default { $script:BaselineText }
        }
        $secret = $Prefix + (New-ReaderSecretShape -Kind $Shape)
        $planted = Get-ReaderMutatedJson -BaseJson $base -Case (New-ReaderSetCase -Path $Path -Value $secret)
        Test-ReaderSchema -Json $base -SchemaText $script:SchemaText[$Document] | Should -BeTrue
        Test-ReaderSchema -Json $planted -SchemaText $script:SchemaText[$Document] | Should -BeFalse
    }

    It 'is built at run time and holds the markers that the schemas look for' {
        New-ReaderSecretShape -Kind jwt | Should -Match '^eyJ[a-z]+\.eyJ[b-z]+\.[a-z]+$'
        New-ReaderSecretShape -Kind sas | Should -Match '[?&]sig=A{20}$'
        New-ReaderSecretShape -Kind key | Should -Match '^AccountKey=k{24}==$'
    }
}

Describe 'The definitions that the schemas copy' {
    It 'the report and the artifact hold the same text for the definition <Name>' -ForEach $script:SharedDefinitionRow {
        $report = Get-DefinitionObject -Schema $script:Schema['report'] -Name $Name
        $artifact = Get-DefinitionObject -Schema $script:Schema['artifact'] -Name $Name
        $report | Should -Not -BeNullOrEmpty
        $artifact | Should -Not -BeNullOrEmpty
        Get-ReaderCanonicalJson -Value $artifact | Should -BeExactly (Get-ReaderCanonicalJson -Value $report)
    }

    It 'the definition <Name> of the <Document> schema is the text of the stage-result contract' -ForEach $script:C201DefinitionRow {
        $mine = Get-DefinitionObject -Schema $script:Schema[$Document] -Name $Name
        $theirs = Get-DefinitionObject -Schema $script:C201 -Name $Name
        $mine | Should -Not -BeNullOrEmpty
        $theirs | Should -Not -BeNullOrEmpty
        Get-ReaderCanonicalJson -Value $mine | Should -BeExactly (Get-ReaderCanonicalJson -Value $theirs)
    }

    It 'the stage-result category list of the posture schemas holds the two categories that the modules use' {
        $category = @((Get-DefinitionObject -Schema $script:Schema['report'] -Name 'category').enum)
        $category | Should -Contain 'posture'
        $category | Should -Contain 'recovery'
    }
}

Describe 'The posture baseline file' {
    It 'is the forge-protection-baseline at version 1.0.0, valid for its schema' {
        $script:Baseline.id | Should -BeExactly 'forge-protection-baseline'
        $script:Baseline.version | Should -BeExactly '1.0.0'
        Test-ReaderSchema -Json $script:BaselineText -SchemaText $script:SchemaText['baseline'] | Should -BeTrue
    }

    It 'pins the two settings that checks compare against' {
        $script:Baseline.settings.minimumSoftDeleteRetentionDays | Should -Be 14
        $script:Baseline.settings.requireCustomerManagedKey | Should -BeFalse
    }

    It 'holds exactly the 23 checks of the registry, and the baseline schema requires the same 23' -ForEach @(@{ Id = @($script:RegistryRow | ForEach-Object { $_.Id }) }) {
        $expected = (@($Id | Sort-Object)) -join '|'
        @($Id).Count | Should -Be 23
        (@($script:Baseline.checks.PSObject.Properties.Name | Sort-Object) -join '|') | Should -BeExactly $expected
        (@($script:Schema['baseline'].properties.checks.required | Sort-Object) -join '|') | Should -BeExactly $expected
        (@($script:Schema['baseline'].properties.checks.properties.PSObject.Properties.Name | Sort-Object) -join '|') | Should -BeExactly $expected
    }

    It 'the check <Id> has the severity <Severity> and the variants of the registry' -ForEach $script:RegistryRow {
        $entry = $script:Baseline.checks.PSObject.Properties[$Id].Value
        $entry.severity | Should -BeExactly $Severity
        $variantProperty = $entry.PSObject.Properties['severityByDetail']
        if ($Variant.Count -eq 0) { $variantProperty | Should -BeNullOrEmpty }
        else {
            $variantProperty | Should -Not -BeNullOrEmpty
            (@($variantProperty.Value.PSObject.Properties.Name | Sort-Object) -join '|') | Should -BeExactly ((@($Variant.Keys | Sort-Object)) -join '|')
            foreach ($key in $Variant.Keys) { $variantProperty.Value.$key | Should -BeExactly $Variant[$key] }
        }
    }

    It 'the remediation of <Id> names the feature, links its Learn page and ends with the link' -ForEach $script:RegistryRow {
        $text = $script:Baseline.checks.PSObject.Properties[$Id].Value.remediation
        $text | Should -MatchExactly '^[A-Z][^\r\n]+\bSee [^\r\n:]+: https://learn\.microsoft\.com/en-us/[a-z0-9/_.-]+$'
        $text.Length | Should -BeLessThan 700
    }

    It 'the remediation of <Id> offers no command that changes a setting' -ForEach $script:RegistryRow {
        $text = $script:Baseline.checks.PSObject.Properties[$Id].Value.remediation
        $text | Should -Not -Match '(?i)\baz\s+[a-z]'
        $text | Should -Not -Match '(?i)\b(Set|New|Update|Remove|Enable|Disable|Register|Unregister|Invoke|Start|Stop|Add|Grant|Revoke|Lock)-[A-Za-z]+'
        $text | Should -Not -Match '(?i)\b(terraform|bicep|deployment)\b'
        $text | Should -Not -Match '(--[a-z]|`|\$\(|\bhttps?://(?!learn\.microsoft\.com/))'
    }

    It 'every title is a sentence of its own' {
        $titles = @($script:Baseline.checks.PSObject.Properties | ForEach-Object { $_.Value.title })
        @($titles | Sort-Object -Unique).Count | Should -Be 23
        @($titles | Where-Object { $_ -cnotmatch '^[A-Z][^\r\n]{10,150}$' }) | Should -BeNullOrEmpty
    }

    It 'holds only ASCII text' {
        $script:BaselineText | Should -Not -Match '[^\x00-\x7F]'
    }
}
