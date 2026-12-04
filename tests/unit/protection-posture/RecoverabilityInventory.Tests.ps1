#Requires -Version 7.4
#Requires -Modules Pester

# the recoverability inventory joined with the drill history.
# What it guards, in the order of the file:
#   1. drill-history.schema.json: its $id is the raw.githubusercontent.com form of its own path; it accepts the five valid
#      records and refuses each of the invalid ones for the one defect that the fixture has (a fixture differs from minimal.json in exactly the member
#      that the row names); it refuses a signed-token shape and an unbroken key-shaped run, built here at run time from fragments that are not secret-shaped
#      alone (a secret-shaped literal in a commit fails the secret scan even if a later commit removes it).
#   2. RecoverabilityInventory.psm1, one block per function: the join table (each key priority, no history, unattributable history, name match
#      off by default, ties, ordinal compares under tr-TR and with invisible characters), the converters of a Resource Graph row and of a workspace row
#      (every date kind), the reader of the history file (a real date, the caps, a fixed failure code), the target interval, the failed backup jobs, the
#      counts, coverage reasons and findings of the inventory, and the cap on findings.
#   3. recoverability-inventory.json: the descriptor against the stage-module framework schema, its closed options schema and the names of the two measurements.
#   4. recoverability-inventory.ps1, run in this process against a fake az and doubles of the four posture functions: every coverage state and reason,
#      the scope and the measurements (only when complete), the findings (category recovery, a resource id and no name), the artifact under ArtifactsDir
#      only, -WhatIf, -Preflight, overrides, the query texts, read-only calls and the propagation of an unmapped history error.
# The fixtures are under tests/protection-posture/fixtures/inventory. Everything under history/ and manifest/ is SYNTHETIC: built from the documented
# shapes.
# Pester keeps one BeforeAll and one AfterAll per block (the last one wins): the setup that the functions share lives in the outer Describe, and every inner
# Describe has at most one of its own. One Pester process runs the whole unit tree (CI): every function, module or variable that this file defines is removed
# again in AfterAll.

BeforeDiscovery {
    # An expected list, so that a missing fixture fails a test and a new one that is not listed fails the folder test.
    $script:ValidRecordFixture = @(
        @{ FixtureFile = 'minimal.json' }
        @{ FixtureFile = 'full.json' }
        @{ FixtureFile = 'restored-empty.json' }
        @{ FixtureFile = 'restored-no-item-key.json' }
        @{ FixtureFile = 'workspace-row.json' }
    )
    # Each invalid fixture differs from minimal.json in exactly DifferingMember (added, removed or changed), so that one defect decides the refusal.
    $script:InvalidRecordFixture = @(
        @{ FixtureFile = 'no-runid.json'; DifferingMember = 'runId' }
        @{ FixtureFile = 'no-completedat.json'; DifferingMember = 'completedAt' }
        @{ FixtureFile = 'no-outcome.json'; DifferingMember = 'outcome' }
        @{ FixtureFile = 'no-cellid.json'; DifferingMember = 'cellId' }
        @{ FixtureFile = 'outcome-unknown.json'; DifferingMember = 'outcome' }
        @{ FixtureFile = 'outcome-capitalised.json'; DifferingMember = 'outcome' }
        @{ FixtureFile = 'completedat-offset.json'; DifferingMember = 'completedAt' }
        @{ FixtureFile = 'completedat-no-zone.json'; DifferingMember = 'completedAt' }
        @{ FixtureFile = 'completedat-dot-no-digits.json'; DifferingMember = 'completedAt' }
        @{ FixtureFile = 'completedat-eight-digits.json'; DifferingMember = 'completedAt' }
        @{ FixtureFile = 'extra-member.json'; DifferingMember = 'note' }
        @{ FixtureFile = 'runid-empty.json'; DifferingMember = 'runId' }
        @{ FixtureFile = 'runid-leading-dash.json'; DifferingMember = 'runId' }
        @{ FixtureFile = 'runid-trailing-newline.json'; DifferingMember = 'runId' }
        @{ FixtureFile = 'runid-key-shaped-run.json'; DifferingMember = 'runId' }
        @{ FixtureFile = 'schedule-uppercase.json'; DifferingMember = 'scheduleTarget' }
        @{ FixtureFile = 'restored-not-array.json'; DifferingMember = 'restored' }
        @{ FixtureFile = 'restored-entry-extra.json'; DifferingMember = 'restored' }
        @{ FixtureFile = 'restored-item-not-a-path.json'; DifferingMember = 'restored' }
        @{ FixtureFile = 'restored-item-with-query.json'; DifferingMember = 'restored' }
        @{ FixtureFile = 'restored-item-null.json'; DifferingMember = 'restored' }
    )
}

BeforeAll {
    $script:RepoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..' '..' '..')).Path
    $script:FixtureRoot = Join-Path $script:RepoRoot 'tests' 'protection-posture' 'fixtures' 'inventory'
    $script:SchemaRelative = 'src/scripts/dr-pipeline/schema/drill-history.schema.json'
    $script:SchemaPath = Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'schema' 'drill-history.schema.json'
    $script:SchemaText = [System.IO.File]::ReadAllText($script:SchemaPath)

    # The verdict of Test-Json and nothing else: a schema that cannot be parsed answers True with the error silenced, so the tests below also feed it {}.
    function Test-HistoryRecord {
        param([Parameter(Mandatory)][string]$Json)
        $verdict = Test-Json -Json $Json -Schema $script:SchemaText -ErrorAction SilentlyContinue
        [bool]$verdict
    }

    function Get-FixtureText {
        param([Parameter(Mandatory)][string]$Kind, [Parameter(Mandatory)][string]$Name)
        [System.IO.File]::ReadAllText((Join-Path $script:FixtureRoot 'schema' $Kind $Name))
    }

    # The top-level members of a JSON object as name -> raw JSON text (System.Text.Json: no date is parsed, so the text stays the text).
    function Get-RawMember {
        param([Parameter(Mandatory)][string]$Json)
        $members = @{}
        $document = [System.Text.Json.JsonDocument]::Parse($Json)
        try {
            foreach ($property in $document.RootElement.EnumerateObject()) { $members[$property.Name] = $property.Value.GetRawText() }
        }
        finally { $document.Dispose() }
        $members
    }

    # The text of a record with one top-level member replaced (or added) by raw JSON text.
    function Get-RecordWithMember {
        param([Parameter(Mandatory)][string]$Name, [Parameter(Mandatory)][string]$RawValue)
        $base = Get-RawMember -Json (Get-FixtureText -Kind 'valid' -Name 'minimal.json')
        $base[$Name] = $RawValue
        '{' + ((@($base.Keys | Sort-Object) | ForEach-Object { '"' + $_ + '":' + $base[$_] }) -join ',') + '}'
    }
}

Describe 'drill-history.schema.json' {

    It 'declares $id as the raw.githubusercontent.com form of its own path, 2020-12 as its dialect and a closed object' {
        $parsed = $script:SchemaText | ConvertFrom-Json
        $parsed.'$id' | Should -BeExactly ('https://raw.githubusercontent.com/srnichols/azure-resilience-forge/main/' + $script:SchemaRelative)
        $parsed.'$schema' | Should -BeExactly 'https://json-schema.org/draft/2020-12/schema'
        $parsed.type | Should -BeExactly 'object'
        $parsed.additionalProperties | Should -BeFalse
        @($parsed.required) -join ',' | Should -BeExactly 'runId,completedAt,outcome,cellId'
        @($parsed.properties.PSObject.Properties.Name) -join ',' | Should -BeExactly 'runId,completedAt,outcome,cellId,scheduleTarget,restored'
        @($parsed.'$defs'.restoredEntry.properties.PSObject.Properties.Name) -join ',' | Should -BeExactly 'protectedItemId,sourceResourceId,recoveryPointId,vaultId'
        @($parsed.properties.outcome.enum) -join ',' | Should -BeExactly 'pass,partial,fail,error'
    }

    It 'refuses an empty object, so that a schema that could not be parsed (Test-Json then answers True) cannot stand in for it' {
        Test-HistoryRecord -Json '{}' | Should -BeFalse
    }

    It 'has exactly the fixtures that this file lists, valid and invalid (a fixture that is missing or not listed fails here)' {
        $validOnDisk = @(Get-ChildItem -LiteralPath (Join-Path $script:FixtureRoot 'schema' 'valid') -Filter '*.json' -File | ForEach-Object { $_.Name } | Sort-Object)
        $invalidOnDisk = @(Get-ChildItem -LiteralPath (Join-Path $script:FixtureRoot 'schema' 'invalid') -Filter '*.json' -File | ForEach-Object { $_.Name } | Sort-Object)
        $validOnDisk -join ',' | Should -BeExactly 'full.json,minimal.json,restored-empty.json,restored-no-item-key.json,workspace-row.json'
        $expectedInvalid = @('array-of-records.json', 'completedat-dot-no-digits.json', 'completedat-eight-digits.json', 'completedat-no-zone.json', 'completedat-offset.json', 'empty-object.json', 'extra-member.json', 'no-cellid.json', 'no-completedat.json', 'no-outcome.json', 'no-runid.json', 'outcome-capitalised.json', 'outcome-unknown.json', 'restored-entry-extra.json', 'restored-item-not-a-path.json', 'restored-item-null.json', 'restored-item-with-query.json', 'restored-not-array.json', 'runid-empty.json', 'runid-key-shaped-run.json', 'runid-leading-dash.json', 'runid-trailing-newline.json', 'schedule-uppercase.json')
        $invalidOnDisk -join ',' | Should -BeExactly ($expectedInvalid -join ',')
    }

    It 'accepts the valid record <FixtureFile>' -ForEach $script:ValidRecordFixture {
        Test-HistoryRecord -Json (Get-FixtureText -Kind 'valid' -Name $FixtureFile) | Should -BeTrue
    }

    It 'refuses the invalid record <FixtureFile>, which differs from minimal.json in <DifferingMember> and nothing else' -ForEach $script:InvalidRecordFixture {
        $text = Get-FixtureText -Kind 'invalid' -Name $FixtureFile
        $minimal = Get-RawMember -Json (Get-FixtureText -Kind 'valid' -Name 'minimal.json')
        $own = Get-RawMember -Json $text
        $differing = @(@($own.Keys) + @($minimal.Keys) | Sort-Object -Unique | Where-Object {
                -not ($own.ContainsKey($_) -and $minimal.ContainsKey($_) -and [string]::Equals($own[$_], $minimal[$_], [System.StringComparison]::Ordinal))
            })
        ($differing -join ',') | Should -BeExactly $DifferingMember -Because 'one defect per fixture, so that a second rule cannot refuse it for the first one'
        Test-HistoryRecord -Json $text | Should -BeFalse
    }

    It 'refuses a record that is a list and a record that is empty (the two fixtures that have no minimal form)' {
        Test-HistoryRecord -Json (Get-FixtureText -Kind 'invalid' -Name 'array-of-records.json') | Should -BeFalse
        Test-HistoryRecord -Json (Get-FixtureText -Kind 'invalid' -Name 'empty-object.json') | Should -BeFalse
        # The record inside the list is valid on its own: the list is the one defect.
        $inner = (Get-FixtureText -Kind 'invalid' -Name 'array-of-records.json').Trim().TrimStart('[').TrimEnd(']')
        Test-HistoryRecord -Json $inner | Should -BeTrue
    }

    It 'accepts the boundary of each pattern: a one-character run id, the longest run id, seven fractional digits, one fractional digit and the longest schedule target' {
        Test-HistoryRecord -Json (Get-RecordWithMember -Name 'runId' -RawValue '"a"') | Should -BeTrue
        $longestId = 'a' + ('b-' * 63) + 'b'
        $longestId.Length | Should -Be 128
        Test-HistoryRecord -Json (Get-RecordWithMember -Name 'runId' -RawValue ('"' + $longestId + '"')) | Should -BeTrue
        Test-HistoryRecord -Json (Get-RecordWithMember -Name 'runId' -RawValue ('"' + $longestId + '-"')) | Should -BeFalse -Because 'a run id of 129 characters is one past the bound'
        Test-HistoryRecord -Json (Get-RecordWithMember -Name 'completedAt' -RawValue '"2026-11-01T10:00:00.1234567Z"') | Should -BeTrue
        Test-HistoryRecord -Json (Get-RecordWithMember -Name 'completedAt' -RawValue '"2026-11-01T10:00:00.1Z"') | Should -BeTrue
        Test-HistoryRecord -Json (Get-RecordWithMember -Name 'scheduleTarget' -RawValue ('"a' + ('b' * 31) + '"')) | Should -BeTrue
        Test-HistoryRecord -Json (Get-RecordWithMember -Name 'scheduleTarget' -RawValue ('"a' + ('b' * 32) + '"')) | Should -BeFalse
        Test-HistoryRecord -Json (Get-RecordWithMember -Name 'runId' -RawValue ('"' + ('a' * 39) + '"')) | Should -BeTrue -Because 'a run of 39 letters is one short of the key shape'
        Test-HistoryRecord -Json (Get-RecordWithMember -Name 'runId' -RawValue ('"' + ('a' * 40) + '"')) | Should -BeFalse -Because 'a run of 40 letters and digits is the key shape'
        Test-HistoryRecord -Json (Get-RecordWithMember -Name 'runId' -RawValue ('"' + ('a' * 20) + '-' + ('a' * 39) + '"')) | Should -BeTrue -Because 'a hyphen breaks the run'
    }

    It 'refuses the shape of a signed token and of a key in an identifier, and the shape of a signed token in a resource id (built here from fragments)' {
        # Each fragment is harmless alone; the joined text has the shape that the schema refuses.
        $signed = @('eyJhbGciOiJIUzI1NiJ9', 'eyJzdWIiOiIxMjM0NTY3ODkwIn0', 'c2lnbmF0dXJl') -join '.'
        Test-HistoryRecord -Json (Get-RecordWithMember -Name 'runId' -RawValue ('"' + $signed + '"')) | Should -BeFalse
        Test-HistoryRecord -Json (Get-RecordWithMember -Name 'cellId' -RawValue ('"' + $signed + '"')) | Should -BeFalse
        $subscription = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-example/providers/Microsoft.Compute/virtualMachines/'
        $restored = '[{"sourceResourceId":"' + $subscription + 'vm-a"}]'
        Test-HistoryRecord -Json (Get-RecordWithMember -Name 'restored' -RawValue $restored) | Should -BeTrue
        $tailed = '[{"sourceResourceId":"' + $subscription + $signed + '"}]'
        Test-HistoryRecord -Json (Get-RecordWithMember -Name 'restored' -RawValue $tailed) | Should -BeFalse
        # A control of the same length with hyphens and no token shape passes, so the refusals above are the shape and not the length.
        $plain = 'dr-' + (('abcdefgh-') * 6) + 'z'
        Test-HistoryRecord -Json (Get-RecordWithMember -Name 'runId' -RawValue ('"' + $plain + '"')) | Should -BeTrue
    }

    It 'refuses a resource id that carries a query string, a signature marker or an address, and accepts the ids of the observed shape (a path with semicolons and parentheses)' {
        $subscription = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-example'
        foreach ($tail in @('/providers/Microsoft.Compute/virtualMachines/vm-a?x=1', '/providers/Microsoft.Compute/virtualMachines/vm-a&x=1', '/providers/Microsoft.Compute/virtualMachines/vm=a', '/providers/Microsoft.Compute/virtualMachines/vm%41', '/providers/Microsoft.Compute/virtualMachines/vm a', '/providers/Microsoft.Compute/virtualMachines/vm@a')) {
            Test-HistoryRecord -Json (Get-RecordWithMember -Name 'restored' -RawValue ('[{"protectedItemId":"' + $subscription + $tail + '"}]')) | Should -BeFalse -Because $tail
        }
        Test-HistoryRecord -Json (Get-RecordWithMember -Name 'restored' -RawValue ('[{"protectedItemId":"' + $subscription + '/providers/Microsoft.RecoveryServices/vaults/rsv-a/backupFabrics/Azure/protectionContainers/IaasVMContainer;iaasvmcontainerv2;rg-example;vm-a(1)/protectedItems/VM;x"}]')) | Should -BeTrue
        Test-HistoryRecord -Json (Get-RecordWithMember -Name 'restored' -RawValue '[{"protectedItemId":"/subscriptions/not-a-guid/resourceGroups/rg-example"}]') | Should -BeFalse
        Test-HistoryRecord -Json (Get-RecordWithMember -Name 'restored' -RawValue '[{"protectedItemId":"/subscriptions/00000000-0000-0000-0000-000000000000"}]') | Should -BeFalse -Because 'a bare subscription id names no item'
    }
}

# ---- 2. the pure functions of RecoverabilityInventory.psm1 (no Azure, no file but the history file) ----

BeforeDiscovery {
    # The join table, as data: every key priority, no history, unattributable history, mixed history, ties and the name match that is off by default.
    # Items and records are named by label; BeforeAll (below) holds what each label stands for. Expect* hold one entry per item label: <last drill day>|<outcome>, or none.
    $script:JoinCase = @(
        @{ Case = 'the key priority: protectedItemId (item1), a recoveryPointId under item2, then sourceResourceId (item1 again): the latest record of an item wins'
            Item = @('item1', 'item2', 'item3', 'item4'); Record = @('dr-1', 'dr-2', 'dr-3'); NameMatch = $false
            Expect = @{ item1 = '2026-10-12|pass'; item2 = '2026-10-10|fail'; item3 = 'none'; item4 = 'none' }; Attributable = 3; Unattributable = 0; LastDrill = '2026-10-12' }
        @{ Case = 'no history at all: no item has a drill and nothing is unattributable'
            Item = @('item1', 'item2', 'item3', 'item4'); Record = @(); NameMatch = $false
            Expect = @{ item1 = 'none'; item2 = 'none'; item3 = 'none'; item4 = 'none' }; Attributable = 0; Unattributable = 0; LastDrill = 'none' }
        @{ Case = 'a record with restored: [] is attributable and restores nothing (outcome partial)'
            Item = @('item1', 'item2', 'item3', 'item4'); Record = @('dr-4'); NameMatch = $false
            Expect = @{ item1 = 'none'; item2 = 'none'; item3 = 'none'; item4 = 'none' }; Attributable = 1; Unattributable = 0; LastDrill = '2026-10-15' }
        @{ Case = 'a record with no restored member is unattributable, and its time still counts for the latest drill'
            Item = @('item1', 'item2', 'item3', 'item4'); Record = @('dr-5'); NameMatch = $false
            Expect = @{ item1 = 'none'; item2 = 'none'; item3 = 'none'; item4 = 'none' }; Attributable = 0; Unattributable = 1; LastDrill = '2026-10-16' }
        @{ Case = 'a record whose only restored entry has a vaultId and no item key is unattributable'
            Item = @('item1', 'item2', 'item3', 'item4'); Record = @('dr-6'); NameMatch = $false
            Expect = @{ item1 = 'none'; item2 = 'none'; item3 = 'none'; item4 = 'none' }; Attributable = 0; Unattributable = 1; LastDrill = '2026-10-17' }
        @{ Case = 'attributable records and an unattributable one together: the items that match keep their last drill'
            Item = @('item1', 'item2', 'item3', 'item4'); Record = @('dr-1', 'dr-2', 'dr-3', 'dr-5'); NameMatch = $false
            Expect = @{ item1 = '2026-10-12|pass'; item2 = '2026-10-10|fail'; item3 = 'none'; item4 = 'none' }; Attributable = 3; Unattributable = 1; LastDrill = '2026-10-16' }
        @{ Case = 'the key priority is not an OR: an entry that names item1 and the source of item2 matches item1 only'
            Item = @('item1', 'item2'); Record = @('dr-7'); NameMatch = $false
            Expect = @{ item1 = '2026-10-18|pass'; item2 = 'none' }; Attributable = 1; Unattributable = 0; LastDrill = '2026-10-18' }
        @{ Case = 'the key priority: a recoveryPointId under item2 beats the sourceResourceId of item3 in the same entry'
            Item = @('item2', 'item3'); Record = @('dr-8'); NameMatch = $false
            Expect = @{ item2 = '2026-10-19|pass'; item3 = 'none' }; Attributable = 1; Unattributable = 0; LastDrill = '2026-10-19' }
        @{ Case = 'two items protect one source in two vaults: sourceResourceId alone matches both'
            Item = @('itemS1', 'itemS2'); Record = @('dr-10'); NameMatch = $false
            Expect = @{ itemS1 = '2026-10-21|pass'; itemS2 = '2026-10-21|pass' }; Attributable = 1; Unattributable = 0; LastDrill = '2026-10-21' }
        @{ Case = 'two items protect one source in two vaults: a vaultId narrows the sourceResourceId match to that vault'
            Item = @('itemS1', 'itemS2'); Record = @('dr-9'); NameMatch = $false
            Expect = @{ itemS1 = '2026-10-20|pass'; itemS2 = 'none' }; Attributable = 1; Unattributable = 0; LastDrill = '2026-10-20' }
        @{ Case = 'a recoveryPointId that begins with the characters of an item id but not at a segment boundary matches no item'
            Item = @('itemA', 'itemAB'); Record = @('dr-12'); NameMatch = $false
            Expect = @{ itemA = 'none'; itemAB = '2026-10-23|pass' }; Attributable = 1; Unattributable = 0; LastDrill = '2026-10-23' }
        @{ Case = 'the name match is off by default: the same VM name in another subscription is no match'
            Item = @('item3'); Record = @('dr-11'); NameMatch = $false
            Expect = @{ item3 = 'none' }; Attributable = 1; Unattributable = 0; LastDrill = '2026-10-22' }
        @{ Case = 'the name match is on: the last segment of the sourceResourceId is compared with the friendly name of the item'
            Item = @('item3'); Record = @('dr-11'); NameMatch = $true
            Expect = @{ item3 = '2026-10-22|pass' }; Attributable = 1; Unattributable = 0; LastDrill = '2026-10-22' }
        @{ Case = 'a record with a date that does not exist is unattributable and is not the latest drill'
            Item = @('item1'); Record = @('dr-13', 'dr-1'); NameMatch = $false
            Expect = @{ item1 = '2026-10-01|pass' }; Attributable = 1; Unattributable = 1; LastDrill = '2026-10-01' }
        @{ Case = 'two records of one item at the same instant: the more severe outcome is the last drill (fail beats pass)'
            Item = @('item3'); Record = @('dr-14a', 'dr-14b'); NameMatch = $false
            Expect = @{ item3 = '2026-10-24|fail' }; Attributable = 2; Unattributable = 0; LastDrill = '2026-10-24' }
        @{ Case = 'two records of one item at the same instant: error beats fail'
            Item = @('item3'); Record = @('dr-14b', 'dr-14c'); NameMatch = $false
            Expect = @{ item3 = '2026-10-24|error' }; Attributable = 2; Unattributable = 0; LastDrill = '2026-10-24' }
        @{ Case = 'the latest record decides even when an older one failed: a fail on the 10th and a pass on the 12th give pass'
            Item = @('item2'); Record = @('dr-2', 'dr-15'); NameMatch = $false
            Expect = @{ item2 = '2026-10-12|pass' }; Attributable = 2; Unattributable = 0; LastDrill = '2026-10-12' }
        @{ Case = 'an outcome that is none of the four is unattributable (a record that cannot be read is never a drill)'
            Item = @('item1'); Record = @('dr-16'); NameMatch = $false
            Expect = @{ item1 = 'none' }; Attributable = 0; Unattributable = 1; LastDrill = 'none' }
        @{ Case = 'the key priority has no fall-through: an entry whose protectedItemId names no item is not matched by its sourceResourceId (never a false assurance)'
            Item = @('item1'); Record = @('dr-20'); NameMatch = $false
            Expect = @{ item1 = 'none' }; Attributable = 1; Unattributable = 0; LastDrill = '2026-10-27' }
    )
}

# Pester keeps one BeforeAll and one AfterAll per block (the last one wins): the setup that every test of the functions shares lives in this
# Describe, and the BeforeAll at the top of the file serves the schema tests and the paths. The Describes inside are not indented, to keep the diff small.
Describe 'the functions of RecoverabilityInventory.psm1' {

BeforeAll {
    $script:Sub = '/subscriptions/00000000-0000-0000-0000-000000000000'
    $script:OtherSub = '/subscriptions/00000000-0000-0000-0000-000000000003'

    # The module under test is imported plainly (no -Force); AfterAll removes it when this file loaded it.
    $script:ModuleName = 'RecoverabilityInventory'
    $script:ModulePath = Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'lib' 'RecoverabilityInventory.psm1'
    $script:LoadedBefore = @(Get-Module -All -Name $script:ModuleName | ForEach-Object { $_.Path })
    Import-Module -Name $script:ModulePath

    function Get-VaultResourceId {
        param([string]$Name = 'rsv-a', [string]$Group = 'rg-example')
        "$script:Sub/resourceGroups/$Group/providers/Microsoft.RecoveryServices/vaults/$Name"
    }
    function Get-ItemResourceId {
        param([string]$Vm = 'vm-a', [string]$Vault = 'rsv-a', [string]$Group = 'rg-example')
        (Get-VaultResourceId -Name $Vault -Group $Group) + "/backupFabrics/Azure/protectionContainers/IaasVMContainer;iaasvmcontainerv2;$Group;$Vm/protectedItems/VM;iaasvmcontainerv2;$Group;$Vm"
    }
    function Get-SourceResourceId {
        param([string]$Vm = 'vm-a', [string]$Group = 'rg-example', [string]$Prefix = $script:Sub)
        "$Prefix/resourceGroups/$Group/providers/Microsoft.Compute/virtualMachines/$Vm"
    }
    function Get-BackupVaultResourceId {
        param([string]$Name = 'bv-a', [string]$Group = 'rg-example')
        "$script:Sub/resourceGroups/$Group/providers/Microsoft.DataProtection/backupVaults/$Name"
    }
    function Get-BackupInstanceId {
        param([Parameter(Mandatory)][string]$Name, [string]$Vault = 'bv-a', [string]$Group = 'rg-example')
        (Get-BackupVaultResourceId -Name $Vault -Group $Group) + "/backupInstances/$Name"
    }

    # A normalized item, as ConvertTo-InventoryItem returns it.
    function Get-TestItem {
        param([Parameter(Mandatory)][string]$Id, [string]$State = 'ProtectionConfigured', [string]$Source = '', [string]$FriendlyName = '', [string]$VaultId = '', [string]$Kind = 'recovery-services')
        [pscustomobject]@{ id = $Id; kind = $Kind; state = $State; protected = [string]::Equals($State, 'ProtectionConfigured', [System.StringComparison]::Ordinal); sourceResourceId = $(if ($Source.Length -gt 0) { $Source } else { $null }); friendlyName = $(if ($FriendlyName.Length -gt 0) { $FriendlyName } else { $null }); vaultId = $(if ($VaultId.Length -gt 0) { $VaultId } else { $null }) }
    }
    function Get-TestRecord {
        param([Parameter(Mandatory)][string]$RunId, [Parameter(Mandatory)][string]$CompletedAt, [string]$Outcome = 'pass', [object[]]$Restored, [switch]$NoRestored)
        $record = [ordered]@{ runId = $RunId; completedAt = $CompletedAt; outcome = $Outcome; cellId = 'cell-example-dt-westus-001' }
        if (-not $NoRestored) { $record['restored'] = [object[]]@($Restored) }
        [pscustomobject]$record
    }
    $script:ItemLabel = @{
        item1  = Get-TestItem -Id (Get-ItemResourceId -Vm 'vm-a') -Source (Get-SourceResourceId -Vm 'vm-a') -FriendlyName 'vm-a' -VaultId (Get-VaultResourceId)
        item2  = Get-TestItem -Id (Get-ItemResourceId -Vm 'vm-b') -Source (Get-SourceResourceId -Vm 'vm-b') -FriendlyName 'vm-b' -VaultId (Get-VaultResourceId)
        item3  = Get-TestItem -Id (Get-ItemResourceId -Vm 'vm-c') -Source (Get-SourceResourceId -Vm 'vm-c') -FriendlyName 'vm-c' -VaultId (Get-VaultResourceId)
        item4  = Get-TestItem -Id (Get-ItemResourceId -Vm 'vm-d') -State 'ProtectionStopped' -Source (Get-SourceResourceId -Vm 'vm-d') -FriendlyName 'vm-d' -VaultId (Get-VaultResourceId)
        itemS1 = Get-TestItem -Id (Get-ItemResourceId -Vm 'vm-s' -Vault 'rsv-a') -Source (Get-SourceResourceId -Vm 'vm-s') -FriendlyName 'vm-s' -VaultId (Get-VaultResourceId -Name 'rsv-a')
        itemS2 = Get-TestItem -Id (Get-ItemResourceId -Vm 'vm-s' -Vault 'rsv-b') -Source (Get-SourceResourceId -Vm 'vm-s') -FriendlyName 'vm-s' -VaultId (Get-VaultResourceId -Name 'rsv-b')
        itemA  = Get-TestItem -Id (Get-BackupInstanceId -Name 'vm-q') -Kind 'backup-vault' -Source (Get-SourceResourceId -Vm 'vm-q') -FriendlyName 'vm-q' -VaultId (Get-BackupVaultResourceId)
        itemAB = Get-TestItem -Id (Get-BackupInstanceId -Name 'vm-q2') -Kind 'backup-vault' -Source (Get-SourceResourceId -Vm 'vm-q2') -FriendlyName 'vm-q2' -VaultId (Get-BackupVaultResourceId)
    }
    $script:RecordLabel = @{
        'dr-1'   = Get-TestRecord -RunId 'dr-1' -CompletedAt '2026-10-01T10:00:00Z' -Outcome 'pass' -Restored @(@{ protectedItemId = (Get-ItemResourceId -Vm 'vm-a') })
        'dr-2'   = Get-TestRecord -RunId 'dr-2' -CompletedAt '2026-10-10T10:00:00Z' -Outcome 'fail' -Restored @(@{ recoveryPointId = (Get-ItemResourceId -Vm 'vm-b') + '/recoveryPoints/1111111111' })
        'dr-3'   = Get-TestRecord -RunId 'dr-3' -CompletedAt '2026-10-12T10:00:00Z' -Outcome 'pass' -Restored @(@{ sourceResourceId = (Get-SourceResourceId -Vm 'vm-a') })
        'dr-4'   = Get-TestRecord -RunId 'dr-4' -CompletedAt '2026-10-15T10:00:00Z' -Outcome 'partial' -Restored @()
        'dr-5'   = Get-TestRecord -RunId 'dr-5' -CompletedAt '2026-10-16T10:00:00Z' -Outcome 'pass' -NoRestored
        'dr-6'   = Get-TestRecord -RunId 'dr-6' -CompletedAt '2026-10-17T10:00:00Z' -Outcome 'error' -Restored @(@{ vaultId = (Get-VaultResourceId) })
        'dr-7'   = Get-TestRecord -RunId 'dr-7' -CompletedAt '2026-10-18T10:00:00Z' -Outcome 'pass' -Restored @(@{ protectedItemId = (Get-ItemResourceId -Vm 'vm-a'); sourceResourceId = (Get-SourceResourceId -Vm 'vm-b') })
        'dr-8'   = Get-TestRecord -RunId 'dr-8' -CompletedAt '2026-10-19T10:00:00Z' -Outcome 'pass' -Restored @(@{ recoveryPointId = (Get-ItemResourceId -Vm 'vm-b') + '/recoveryPoints/2222222222'; sourceResourceId = (Get-SourceResourceId -Vm 'vm-c') })
        'dr-9'   = Get-TestRecord -RunId 'dr-9' -CompletedAt '2026-10-20T10:00:00Z' -Outcome 'pass' -Restored @(@{ sourceResourceId = (Get-SourceResourceId -Vm 'vm-s'); vaultId = (Get-VaultResourceId -Name 'rsv-a') })
        'dr-10'  = Get-TestRecord -RunId 'dr-10' -CompletedAt '2026-10-21T10:00:00Z' -Outcome 'pass' -Restored @(@{ sourceResourceId = (Get-SourceResourceId -Vm 'vm-s') })
        'dr-11'  = Get-TestRecord -RunId 'dr-11' -CompletedAt '2026-10-22T10:00:00Z' -Outcome 'pass' -Restored @(@{ sourceResourceId = (Get-SourceResourceId -Vm 'vm-c' -Prefix $script:OtherSub) })
        'dr-12'  = Get-TestRecord -RunId 'dr-12' -CompletedAt '2026-10-23T10:00:00Z' -Outcome 'pass' -Restored @(@{ recoveryPointId = (Get-BackupInstanceId -Name 'vm-q2') + '/recoveryPoints/3333333333' })
        'dr-13'  = Get-TestRecord -RunId 'dr-13' -CompletedAt '2026-02-30T00:00:00Z' -Outcome 'pass' -Restored @(@{ protectedItemId = (Get-ItemResourceId -Vm 'vm-a') })
        'dr-14a' = Get-TestRecord -RunId 'dr-14a' -CompletedAt '2026-10-24T10:00:00Z' -Outcome 'pass' -Restored @(@{ protectedItemId = (Get-ItemResourceId -Vm 'vm-c') })
        'dr-14b' = Get-TestRecord -RunId 'dr-14b' -CompletedAt '2026-10-24T10:00:00.0000000Z' -Outcome 'fail' -Restored @(@{ protectedItemId = (Get-ItemResourceId -Vm 'vm-c') })
        'dr-14c' = Get-TestRecord -RunId 'dr-14c' -CompletedAt '2026-10-24T10:00:00Z' -Outcome 'error' -Restored @(@{ protectedItemId = (Get-ItemResourceId -Vm 'vm-c') })
        'dr-15'  = Get-TestRecord -RunId 'dr-15' -CompletedAt '2026-10-12T09:00:00Z' -Outcome 'pass' -Restored @(@{ protectedItemId = (Get-ItemResourceId -Vm 'vm-b') })
        'dr-16'  = Get-TestRecord -RunId 'dr-16' -CompletedAt '2026-10-25T10:00:00Z' -Outcome 'success' -Restored @(@{ protectedItemId = (Get-ItemResourceId -Vm 'vm-a') })
        'dr-17'  = Get-TestRecord -RunId 'dr-17' -CompletedAt '2026-10-26T09:00:00Z' -Outcome 'pass' -Restored @(@{ protectedItemId = (Get-ItemResourceId -Vm 'vm-d') })
        'dr-18'  = Get-TestRecord -RunId 'dr-18' -CompletedAt '2026-10-20T10:00:00Z' -Outcome 'partial' -Restored @(@{ protectedItemId = (Get-ItemResourceId -Vm 'vm-a') })
        'dr-19'  = Get-TestRecord -RunId 'dr-19' -CompletedAt '2026-10-21T10:00:00Z' -Outcome 'error' -Restored @(@{ protectedItemId = (Get-ItemResourceId -Vm 'vm-c') })
        'dr-20'  = Get-TestRecord -RunId 'dr-20' -CompletedAt '2026-10-27T10:00:00Z' -Outcome 'pass' -Restored @(@{ protectedItemId = (Get-ItemResourceId -Vm 'vm-gone'); sourceResourceId = (Get-SourceResourceId -Vm 'vm-a') })
    }
    # The day and the outcome of a joined row, in the form of the Expect tables.
    function Format-JoinedRow {
        param([Parameter(Mandatory)][object]$Row)
        if ($null -eq $Row.lastDrillAt) { return 'none' }
        $Row.lastDrillAt.Substring(0, 10) + '|' + $Row.lastDrillOutcome
    }
}

AfterAll {
    # Removes the module only when this file loaded it (another file of the one Pester process may hold it).
    if ($script:LoadedBefore.Count -eq 0) { Get-Module -All -Name $script:ModuleName | Remove-Module -Force -ErrorAction SilentlyContinue }
}

Describe 'Join-DrillHistory: the join table' {

    It '<Case>' -ForEach $script:JoinCase {
        $items = @($Item | ForEach-Object { $script:ItemLabel[$_] })
        $history = @($Record | ForEach-Object { $script:RecordLabel[$_] })
        $joined = Join-DrillHistory -Item $items -History $history -AllowNameMatch:$NameMatch
        @($joined.rows).Count | Should -Be $Item.Count
        for ($index = 0; $index -lt $Item.Count; $index++) {
            $row = @($joined.rows)[$index]
            $row.id | Should -BeExactly $script:ItemLabel[$Item[$index]].id
            Format-JoinedRow -Row $row | Should -BeExactly $Expect[$Item[$index]] -Because $Item[$index]
        }
        $joined.records | Should -Be $history.Count
        $joined.attributable | Should -Be $Attributable
        $joined.unattributable | Should -Be $Unattributable
        $joined.unattributed | Should -Be ($Unattributable -gt 0)
        if ($LastDrill -ceq 'none') { $joined.lastDrillAt | Should -BeNullOrEmpty } else { $joined.lastDrillAt.Substring(0, 10) | Should -BeExactly $LastDrill }
    }
}

Describe 'Join-DrillHistory: the comparisons are ordinal, an unreadable row is counted and every date kind is read' {

    It 'matches an id that differs only by letter case under the <CultureName> culture, whichever key carries it (an Azure Resource Manager id is case-insensitive)' -ForEach @(@{ CultureName = 'invariant' }, @{ CultureName = 'tr-TR' }) {
        $culture = if ($CultureName -ceq 'invariant') { [cultureinfo]::InvariantCulture } else { [cultureinfo]::GetCultureInfo($CultureName) }
        $original = [System.Threading.Thread]::CurrentThread.CurrentCulture
        try {
            [System.Threading.Thread]::CurrentThread.CurrentCulture = $culture
            # Proof that the culture is the one this case claims: only tr-TR lower-cases I to the dotless i.
            [string]::Equals('I'.ToLower(), [string][char]0x131, [System.StringComparison]::Ordinal) | Should -Be ($CultureName -ceq 'tr-TR')
            $item = $script:ItemLabel['item1']
            $byItem = Get-TestRecord -RunId 'dr-up-1' -CompletedAt '2026-10-26T10:00:00Z' -Restored @(@{ protectedItemId = $item.id.ToUpperInvariant() })
            $byPoint = Get-TestRecord -RunId 'dr-up-2' -CompletedAt '2026-10-27T10:00:00Z' -Restored @(@{ recoveryPointId = ($item.id + '/recoveryPoints/1').ToUpperInvariant() })
            $bySource = Get-TestRecord -RunId 'dr-up-3' -CompletedAt '2026-10-28T10:00:00Z' -Restored @(@{ sourceResourceId = $item.sourceResourceId.ToUpperInvariant(); vaultId = $item.vaultId.ToUpperInvariant() })
            Format-JoinedRow -Row @((Join-DrillHistory -Item @($item) -History @($byItem)).rows)[0] | Should -BeExactly '2026-10-26|pass'
            Format-JoinedRow -Row @((Join-DrillHistory -Item @($item) -History @($byPoint)).rows)[0] | Should -BeExactly '2026-10-27|pass'
            Format-JoinedRow -Row @((Join-DrillHistory -Item @($item) -History @($bySource)).rows)[0] | Should -BeExactly '2026-10-28|pass'
        }
        finally { [System.Threading.Thread]::CurrentThread.CurrentCulture = $original }
    }

    It 'does not match a <Key> with <Variant> added: only an ordinal compare tells it from the id' -ForEach @(
        @{ Key = 'protectedItemId'; Variant = 'a zero-width space at the end'; Char = [string][char]0x200B; Inside = $false }
        @{ Key = 'protectedItemId'; Variant = 'a soft hyphen inside'; Char = [string][char]0xAD; Inside = $true }
        @{ Key = 'recoveryPointId'; Variant = 'a zero-width space at the end of the item id'; Char = [string][char]0x200B; Inside = $false }
        @{ Key = 'recoveryPointId'; Variant = 'a soft hyphen inside the item id'; Char = [string][char]0xAD; Inside = $true }
        @{ Key = 'sourceResourceId'; Variant = 'a zero-width space at the end'; Char = [string][char]0x200B; Inside = $false }
        @{ Key = 'sourceResourceId'; Variant = 'a soft hyphen inside'; Char = [string][char]0xAD; Inside = $true }
    ) {
        $item = $script:ItemLabel['item1']
        $base = if ($Key -ceq 'sourceResourceId') { $item.sourceResourceId } else { $item.id }
        $text = if ($Inside) { $base.Insert($base.Length - 3, $Char) } else { $base + $Char }
        if ($Key -ceq 'recoveryPointId') { $text += '/recoveryPoints/1' }
        $record = Get-TestRecord -RunId 'dr-invisible' -CompletedAt '2026-10-26T10:00:00Z' -Restored @(@{ $Key = $text })
        $joined = Join-DrillHistory -Item @($item) -History @($record)
        Format-JoinedRow -Row @($joined.rows)[0] | Should -BeExactly 'none'
        $joined.attributable | Should -Be 1
    }

    It 'counts the rows that could not be read as unattributable records: they have no date to count as a drill' {
        $joined = Join-DrillHistory -Item @($script:ItemLabel['item1']) -History @() -Unreadable 2
        $joined.records | Should -Be 2
        $joined.attributable | Should -Be 0
        $joined.unattributable | Should -Be 2
        $joined.unattributed | Should -BeTrue
        $joined.lastDrillAt | Should -BeNullOrEmpty
    }

    It 'adds the unreadable rows to the records that were read' {
        $joined = Join-DrillHistory -Item @($script:ItemLabel['item1']) -History @($script:RecordLabel['dr-1']) -Unreadable 1
        $joined.records | Should -Be 2
        $joined.attributable | Should -Be 1
        $joined.unattributable | Should -Be 1
        $joined.unattributed | Should -BeTrue
        Format-JoinedRow -Row @($joined.rows)[0] | Should -BeExactly '2026-10-01|pass'
    }

    It 'reads the protected flag of an item only as a real boolean: <Case>' -ForEach @(
        @{ Case = 'true'; Value = $true; Expect = $true }
        @{ Case = 'false'; Value = $false; Expect = $false }
        @{ Case = 'the text true (a text is no flag)'; Value = 'true'; Expect = $false }
        @{ Case = 'the text True'; Value = 'True'; Expect = $false }
        @{ Case = 'the number 1'; Value = 1; Expect = $false }
        @{ Case = 'the text yes'; Value = 'yes'; Expect = $false }
        @{ Case = 'null'; Value = $null; Expect = $false }
    ) {
        $item = Get-TestItem -Id (Get-ItemResourceId -Vm 'vm-a') -Source (Get-SourceResourceId -Vm 'vm-a') -FriendlyName 'vm-a' -VaultId (Get-VaultResourceId)
        $item.protected = $Value
        $row = @((Join-DrillHistory -Item @($item) -History @()).rows)[0]
        $row.protected | Should -BeOfType [bool]
        $row.protected | Should -Be $Expect
        # The inventory then counts the item as protected for a real true only, and raises unprotected for any other value.
        $inventory = Get-RecoverabilityInventory -Item @($item) -History @() -Setting @{ nowUtc = [datetime]::UtcNow; intervalDays = 31 }
        $inventory.items.protected | Should -Be ([int]$Expect)
        (@($inventory.issues | ForEach-Object { $_.kind }) -contains 'unprotected') | Should -Be (-not $Expect)
    }

    It 'reads an item with no protected member as not protected, without an error under strict mode' {
        $item = Get-TestItem -Id (Get-ItemResourceId -Vm 'vm-a') | Select-Object -Property * -ExcludeProperty protected
        $row = @((Join-DrillHistory -Item @($item) -History @()).rows)[0]
        $row.protected | Should -BeFalse
    }

    It 'reads an outcome only in its documented spelling: <Case> is no drill, the record is unattributable and nothing reads as a pass' -ForEach @(
        @{ Case = 'PASS'; Outcome = 'PASS' }
        @{ Case = 'Pass'; Outcome = 'Pass' }
        @{ Case = 'FAIL'; Outcome = 'FAIL' }
        @{ Case = 'Fail'; Outcome = 'Fail' }
        @{ Case = 'ERROR'; Outcome = 'ERROR' }
        @{ Case = 'Partial'; Outcome = 'Partial' }
        @{ Case = 'pass with a trailing space'; Outcome = 'pass ' }
        @{ Case = 'pass with a zero-width space'; Outcome = ('pass' + [string][char]0x200B) }
        @{ Case = 'an empty outcome'; Outcome = '' }
    ) {
        $item = $script:ItemLabel['item1']
        $record = Get-TestRecord -RunId 'dr-outcome' -CompletedAt '2026-10-26T10:00:00Z' -Outcome $Outcome -Restored @(@{ protectedItemId = $item.id })
        $joined = Join-DrillHistory -Item @($item) -History @($record)
        Format-JoinedRow -Row @($joined.rows)[0] | Should -BeExactly 'none'
        $joined.attributable | Should -Be 0
        $joined.unattributable | Should -Be 1
        $joined.lastDrillAt | Should -BeNullOrEmpty
    }

    It 'does not match on the name when -AllowNameMatch is not given at all: the switch is off by default' {
        $joined = Join-DrillHistory -Item @($script:ItemLabel['item3']) -History @($script:RecordLabel['dr-11'])
        Format-JoinedRow -Row @($joined.rows)[0] | Should -BeExactly 'none'
        $joined.attributable | Should -Be 1
    }

    It 'reads completedAt as a <Kind>, the same instant in every case' -ForEach @(
        @{ Kind = 'string in UTC'; Value = '2026-10-26T10:00:00Z' }
        @{ Kind = 'string with an offset'; Value = '2026-10-26T12:00:00+02:00' }
        @{ Kind = 'string with seven fractional digits'; Value = '2026-10-26T10:00:00.0000000Z' }
        @{ Kind = 'datetime of kind Utc'; Value = [datetime]::new(2026, 10, 26, 10, 0, 0, [System.DateTimeKind]::Utc) }
        @{ Kind = 'datetime of kind Local (what ConvertFrom-Json returns for a Z text)'; Value = [datetime]::new(2026, 10, 26, 10, 0, 0, [System.DateTimeKind]::Utc).ToLocalTime() }
        @{ Kind = 'datetime of kind Unspecified (taken as UTC)'; Value = [datetime]::new(2026, 10, 26, 10, 0, 0) }
        @{ Kind = 'datetimeoffset'; Value = [datetimeoffset]::new(2026, 10, 26, 12, 0, 0, [timespan]::FromHours(2)) }
    ) {
        $item = $script:ItemLabel['item1']
        $record = Get-TestRecord -RunId 'dr-kind' -CompletedAt '2026-10-26T10:00:00Z' -Restored @(@{ protectedItemId = $item.id })
        $record.completedAt = $Value
        $row = @((Join-DrillHistory -Item @($item) -History @($record)).rows)[0]
        $row.lastDrillAt | Should -BeExactly '2026-10-26T10:00:00Z'
    }
}

BeforeDiscovery {
    $rsvType = 'Microsoft.RecoveryServices/vaults/backupFabrics/protectionContainers/protectedItems'
    $bvType = 'Microsoft.DataProtection/backupVaults/backupInstances'
    $zeroWidth = [string][char]0x200B
    # One row per case: Flavor says which id and which members the row carries, Expect is kind|state|protected of the item, or none when the row is no item.
    $script:ItemRowCase = @(
        @{ Case = 'a Recovery Services protected item that is ProtectionConfigured is a protected item'; Flavor = 'rsv'; RowType = $rsvType; State = 'ProtectionConfigured'; Expect = 'recovery-services|ProtectionConfigured|True' }
        @{ Case = 'the same type in the lower case that Resource Graph returns'; Flavor = 'rsv'; RowType = $rsvType.ToLowerInvariant(); State = 'ProtectionConfigured'; Expect = 'recovery-services|ProtectionConfigured|True' }
        @{ Case = 'the same type in the upper case'; Flavor = 'rsv'; RowType = $rsvType.ToUpperInvariant(); State = 'ProtectionConfigured'; Expect = 'recovery-services|ProtectionConfigured|True' }
        @{ Case = 'a Backup vault instance that is ProtectionConfigured is a protected item of kind backup-vault'; Flavor = 'bv'; RowType = $bvType; State = 'ProtectionConfigured'; Expect = 'backup-vault|ProtectionConfigured|True' }
        @{ Case = 'a Backup vault instance with the type in the lower case'; Flavor = 'bv'; RowType = $bvType.ToLowerInvariant(); State = 'ProtectionConfigured'; Expect = 'backup-vault|ProtectionConfigured|True' }
        @{ Case = 'ProtectionStopped is an item that is not protected'; Flavor = 'rsv'; RowType = $rsvType; State = 'ProtectionStopped'; Expect = 'recovery-services|ProtectionStopped|False' }
        @{ Case = 'SoftDeleted is not protected'; Flavor = 'rsv'; RowType = $rsvType; State = 'SoftDeleted'; Expect = 'recovery-services|SoftDeleted|False' }
        @{ Case = 'ProtectionError is not protected'; Flavor = 'rsv'; RowType = $rsvType; State = 'ProtectionError'; Expect = 'recovery-services|ProtectionError|False' }
        @{ Case = 'protectionconfigured in the lower case is not protected (the compare is exact)'; Flavor = 'rsv'; RowType = $rsvType; State = 'protectionconfigured'; Expect = 'recovery-services|protectionconfigured|False' }
        @{ Case = 'PROTECTIONCONFIGURED in the upper case is not protected'; Flavor = 'rsv'; RowType = $rsvType; State = 'PROTECTIONCONFIGURED'; Expect = 'recovery-services|PROTECTIONCONFIGURED|False' }
        @{ Case = 'ProtectionConfigured with a zero-width space is not protected'; Flavor = 'rsv'; RowType = $rsvType; State = ('ProtectionConfigured' + $zeroWidth); Expect = ('recovery-services|ProtectionConfigured' + $zeroWidth + '|False') }
        @{ Case = 'ProtectionConfigured with a trailing space is not protected'; Flavor = 'rsv'; RowType = $rsvType; State = 'ProtectionConfigured '; Expect = 'recovery-services|ProtectionConfigured |False' }
        @{ Case = 'a Recovery Services item with no currentProtectionState is not protected'; Flavor = 'rsv'; RowType = $rsvType; State = '<absent>'; Expect = 'recovery-services||False' }
        @{ Case = 'a Backup vault instance that is ProtectionStopped is not protected'; Flavor = 'bv'; RowType = $bvType; State = 'ProtectionStopped'; Expect = 'backup-vault|ProtectionStopped|False' }
        @{ Case = 'a Backup vault instance with no currentProtectionState is not protected'; Flavor = 'bv'; RowType = $bvType; State = '<absent>'; Expect = 'backup-vault||False' }
        @{ Case = 'a unified protected item (azurebusinesscontinuityresources) is no item of this inventory'; Flavor = 'rsv'; RowType = 'microsoft.azurebusinesscontinuity/unifiedprotecteditems'; State = 'ProtectionConfigured'; Expect = 'none' }
        @{ Case = 'a deleted unified protected item is no item'; Flavor = 'rsv'; RowType = 'microsoft.azurebusinesscontinuity/deletedunifiedprotecteditems'; State = 'ProtectionConfigured'; Expect = 'none' }
        @{ Case = 'a classic item of a deleted vault is no item'; Flavor = 'rsv'; RowType = 'microsoft.recoveryservices/locations/deletedvaults/backupfabrics/protectioncontainers/protecteditems'; State = 'ProtectionConfigured'; Expect = 'none' }
        @{ Case = 'a child of an item (a recovery point) is no item: the type is compared whole'; Flavor = 'rsv'; RowType = ($rsvType + '/recoveryPoints'); State = 'ProtectionConfigured'; Expect = 'none' }
        @{ Case = 'a Recovery Services vault is no item'; Flavor = 'rsv'; RowType = 'Microsoft.RecoveryServices/vaults'; State = 'ProtectionConfigured'; Expect = 'none' }
        @{ Case = 'a Backup vault is no item'; Flavor = 'bv'; RowType = 'Microsoft.DataProtection/backupVaults'; State = 'ProtectionConfigured'; Expect = 'none' }
        @{ Case = 'a type with a trailing space is no item'; Flavor = 'rsv'; RowType = ($rsvType + ' '); State = 'ProtectionConfigured'; Expect = 'none' }
        @{ Case = 'an empty type is no item'; Flavor = 'rsv'; RowType = ''; State = 'ProtectionConfigured'; Expect = 'none' }
    )
}

Describe 'ConvertTo-InventoryItem: which Resource Graph rows are items, and which are protected' {

    BeforeAll {
        $script:RsvItemType = 'Microsoft.RecoveryServices/vaults/backupFabrics/protectionContainers/protectedItems'
        $script:BvItemType = 'Microsoft.DataProtection/backupVaults/backupInstances'
        function Get-ItemRow {
            param([string]$Type, [string]$Id, [object]$Property)
            [pscustomobject]@{ id = $Id; name = 'name'; type = $Type; location = 'westus3'; properties = $Property }
        }
        function Format-InventoryItem {
            param([object]$Item)
            if ($null -eq $Item) { return 'none' }
            '{0}|{1}|{2}' -f $Item.kind, $Item.state, $Item.protected
        }
    }

    It '<Case>' -ForEach $script:ItemRowCase {
        $id = if ($Flavor -ceq 'bv') { Get-BackupInstanceId -Name 'vm-a' } else { Get-ItemResourceId -Vm 'vm-a' }
        $properties = [ordered]@{ friendlyName = 'vm-a' }
        if ($State -cne '<absent>') { $properties['currentProtectionState'] = $State }
        $row = Get-ItemRow -Type $RowType -Id $id -Property ([pscustomobject]$properties)
        Format-InventoryItem -Item (ConvertTo-InventoryItem -Row $row) | Should -BeExactly $Expect
    }

    It 'reads the source from properties.sourceResourceId, the name and the vault of a Recovery Services item, and ignores a decoy member of the other kind' {
        $properties = [pscustomobject]@{ currentProtectionState = 'ProtectionConfigured'; sourceResourceId = (Get-SourceResourceId -Vm 'vm-a'); friendlyName = 'vm-a'; dataSourceInfo = [pscustomobject]@{ resourceID = (Get-SourceResourceId -Vm 'decoy') } }
        $item = ConvertTo-InventoryItem -Row (Get-ItemRow -Type $script:RsvItemType -Id (Get-ItemResourceId -Vm 'vm-a') -Property $properties)
        $item.id | Should -BeExactly (Get-ItemResourceId -Vm 'vm-a')
        $item.sourceResourceId | Should -BeExactly (Get-SourceResourceId -Vm 'vm-a')
        $item.friendlyName | Should -BeExactly 'vm-a'
        $item.vaultId | Should -BeExactly (Get-VaultResourceId)
    }

    It 'reads the source from properties.dataSourceInfo.resourceID of a Backup vault instance and ignores a decoy member of the other kind' {
        $properties = [pscustomobject]@{ currentProtectionState = 'ProtectionConfigured'; friendlyName = 'vm-a'; sourceResourceId = (Get-SourceResourceId -Vm 'decoy'); dataSourceInfo = [pscustomobject]@{ resourceID = (Get-SourceResourceId -Vm 'vm-a') } }
        $item = ConvertTo-InventoryItem -Row (Get-ItemRow -Type $script:BvItemType -Id (Get-BackupInstanceId -Name 'vm-a') -Property $properties)
        $item.sourceResourceId | Should -BeExactly (Get-SourceResourceId -Vm 'vm-a')
        $item.vaultId | Should -BeExactly (Get-BackupVaultResourceId)
        $item.kind | Should -BeExactly 'backup-vault'
    }

    It 'gives null members when the properties lack them, without an error under strict mode' {
        $item = ConvertTo-InventoryItem -Row (Get-ItemRow -Type $script:RsvItemType -Id (Get-ItemResourceId -Vm 'vm-a') -Property ([pscustomobject]@{}))
        $item.state | Should -BeNullOrEmpty
        $item.protected | Should -BeFalse
        $item.sourceResourceId | Should -BeNullOrEmpty
        $item.friendlyName | Should -BeNullOrEmpty
    }

    It 'accepts a row with no properties member at all' {
        $row = [pscustomobject]@{ id = (Get-ItemResourceId -Vm 'vm-a'); type = $script:RsvItemType }
        $item = ConvertTo-InventoryItem -Row $row
        $item.protected | Should -BeFalse
        $item.id | Should -BeExactly (Get-ItemResourceId -Vm 'vm-a')
    }

    It 'accepts a row that is a hashtable' {
        $row = @{ id = (Get-ItemResourceId -Vm 'vm-a'); type = $script:RsvItemType; properties = @{ currentProtectionState = 'ProtectionConfigured'; sourceResourceId = (Get-SourceResourceId -Vm 'vm-a') } }
        $item = ConvertTo-InventoryItem -Row $row
        Format-InventoryItem -Item $item | Should -BeExactly 'recovery-services|ProtectionConfigured|True'
        $item.sourceResourceId | Should -BeExactly (Get-SourceResourceId -Vm 'vm-a')
    }

    It 'returns nothing for <Case>' -ForEach @(
        @{ Case = 'a null row'; Row = $null }
        @{ Case = 'a row with no id'; Row = ([pscustomobject]@{ type = 'Microsoft.DataProtection/backupVaults/backupInstances'; properties = [pscustomobject]@{} }) }
        @{ Case = 'a row with a blank id'; Row = ([pscustomobject]@{ id = '  '; type = 'Microsoft.DataProtection/backupVaults/backupInstances'; properties = [pscustomobject]@{} }) }
        @{ Case = 'a row with no type'; Row = ([pscustomobject]@{ id = '/subscriptions/00000000-0000-0000-0000-000000000000/x'; properties = [pscustomobject]@{} }) }
    ) {
        ConvertTo-InventoryItem -Row $Row | Should -BeNullOrEmpty
    }

    It 'derives the vault from the id in any letter case, and has no vault when the id has no fabric or instance segment' {
        $upper = (Get-ItemResourceId -Vm 'vm-a').Replace('/backupFabrics/', '/BACKUPFABRICS/')
        (ConvertTo-InventoryItem -Row (Get-ItemRow -Type $script:RsvItemType -Id $upper -Property ([pscustomobject]@{}))).vaultId | Should -BeExactly (Get-VaultResourceId)
        $noSegment = (Get-VaultResourceId) + '/somethingElse/x'
        (ConvertTo-InventoryItem -Row (Get-ItemRow -Type $script:RsvItemType -Id $noSegment -Property ([pscustomobject]@{}))).vaultId | Should -BeNullOrEmpty
    }

    It 'turns a Resource Graph answer of five rows that are unified or of a deleted vault into no item' {
        $rows = @(([System.IO.File]::ReadAllText((Join-Path $script:RepoRoot 'tests' 'protection-posture' 'fixtures' 'reader' 'vault-api' 'items.json')) | ConvertFrom-Json).data)
        $rows.Count | Should -Be 5
        @($rows | ForEach-Object { ConvertTo-InventoryItem -Row $_ }).Count | Should -Be 0
    }
}

BeforeDiscovery {
    $viaOffset = [datetimeoffset]::new(2026, 11, 5, 14, 0, 0, [timespan]::FromHours(2))
    $longId = 'a' * 40
    # One row per case: Time is the TimeGenerated of the workspace row (a string, a datetime of any kind or a datetimeoffset), Expect is completedAt|outcome|scheduleTarget, or none.
    $script:HistoryRowCase = @(
        @{ Case = 'a string in UTC'; Time = '2026-11-05T12:00:00Z'; Id = 'val-1'; Cell = 'cell-a'; Result = 'pass'; Schedule = 'monthly'; Expect = '2026-11-05T12:00:00.0000000Z|pass|monthly' }
        @{ Case = 'a string with fractional seconds'; Time = '2026-11-05T12:00:00.1234567Z'; Id = 'val-1'; Cell = 'cell-a'; Result = 'pass'; Schedule = 'monthly'; Expect = '2026-11-05T12:00:00.1234567Z|pass|monthly' }
        @{ Case = 'a string with an offset is read as the same instant in UTC'; Time = '2026-11-05T14:00:00+02:00'; Id = 'val-1'; Cell = 'cell-a'; Result = 'pass'; Schedule = 'monthly'; Expect = '2026-11-05T12:00:00.0000000Z|pass|monthly' }
        @{ Case = 'a string without a zone is read as UTC'; Time = '2026-11-05T12:00:00'; Id = 'val-1'; Cell = 'cell-a'; Result = 'pass'; Schedule = 'monthly'; Expect = '2026-11-05T12:00:00.0000000Z|pass|monthly' }
        @{ Case = 'a datetime of kind Utc'; Time = [datetime]::new(2026, 11, 5, 12, 0, 0, [System.DateTimeKind]::Utc); Id = 'val-1'; Cell = 'cell-a'; Result = 'pass'; Schedule = 'monthly'; Expect = '2026-11-05T12:00:00.0000000Z|pass|monthly' }
        @{ Case = 'a datetime of kind Local (what ConvertFrom-Json returns for a Z text)'; Time = [datetime]::new(2026, 11, 5, 12, 0, 0, [System.DateTimeKind]::Utc).ToLocalTime(); Id = 'val-1'; Cell = 'cell-a'; Result = 'pass'; Schedule = 'monthly'; Expect = '2026-11-05T12:00:00.0000000Z|pass|monthly' }
        @{ Case = 'a datetime of kind Unspecified is taken as UTC'; Time = [datetime]::new(2026, 11, 5, 12, 0, 0); Id = 'val-1'; Cell = 'cell-a'; Result = 'pass'; Schedule = 'monthly'; Expect = '2026-11-05T12:00:00.0000000Z|pass|monthly' }
        @{ Case = 'a datetimeoffset'; Time = $viaOffset; Id = 'val-1'; Cell = 'cell-a'; Result = 'pass'; Schedule = 'monthly'; Expect = '2026-11-05T12:00:00.0000000Z|pass|monthly' }
        @{ Case = 'an outcome of partial'; Time = '2026-11-05T12:00:00Z'; Id = 'val-1'; Cell = 'cell-a'; Result = 'partial'; Schedule = 'weekly'; Expect = '2026-11-05T12:00:00.0000000Z|partial|weekly' }
        @{ Case = 'an outcome of fail'; Time = '2026-11-05T12:00:00Z'; Id = 'val-1'; Cell = 'cell-a'; Result = 'fail'; Schedule = 'weekly'; Expect = '2026-11-05T12:00:00.0000000Z|fail|weekly' }
        @{ Case = 'an outcome of error'; Time = '2026-11-05T12:00:00Z'; Id = 'val-1'; Cell = 'cell-a'; Result = 'error'; Schedule = 'weekly'; Expect = '2026-11-05T12:00:00.0000000Z|error|weekly' }
        @{ Case = 'no schedule: the record has no scheduleTarget'; Time = '2026-11-05T12:00:00Z'; Id = 'val-1'; Cell = 'cell-a'; Result = 'pass'; Schedule = ''; Expect = '2026-11-05T12:00:00.0000000Z|pass|' }
        @{ Case = 'a schedule that is not a token is left out and the row is kept'; Time = '2026-11-05T12:00:00Z'; Id = 'val-1'; Cell = 'cell-a'; Result = 'pass'; Schedule = 'Monthly!'; Expect = '2026-11-05T12:00:00.0000000Z|pass|' }
        @{ Case = 'a date that does not exist (2026-02-30)'; Time = '2026-02-30T00:00:00Z'; Id = 'val-1'; Cell = 'cell-a'; Result = 'pass'; Schedule = 'monthly'; Expect = 'none' }
        @{ Case = 'a date with no time'; Time = '2026-11-05'; Id = 'val-1'; Cell = 'cell-a'; Result = 'pass'; Schedule = 'monthly'; Expect = 'none' }
        @{ Case = 'a time that is blank'; Time = ''; Id = 'val-1'; Cell = 'cell-a'; Result = 'pass'; Schedule = 'monthly'; Expect = 'none' }
        @{ Case = 'a time that is not a date'; Time = 'yesterday'; Id = 'val-1'; Cell = 'cell-a'; Result = 'pass'; Schedule = 'monthly'; Expect = 'none' }
        @{ Case = 'a time that is a number'; Time = 20261105; Id = 'val-1'; Cell = 'cell-a'; Result = 'pass'; Schedule = 'monthly'; Expect = 'none' }
        @{ Case = 'a result in another case (Pass)'; Time = '2026-11-05T12:00:00Z'; Id = 'val-1'; Cell = 'cell-a'; Result = 'Pass'; Schedule = 'monthly'; Expect = 'none' }
        @{ Case = 'a result that is none of the four (success)'; Time = '2026-11-05T12:00:00Z'; Id = 'val-1'; Cell = 'cell-a'; Result = 'success'; Schedule = 'monthly'; Expect = 'none' }
        @{ Case = 'a blank validation id'; Time = '2026-11-05T12:00:00Z'; Id = ''; Cell = 'cell-a'; Result = 'pass'; Schedule = 'monthly'; Expect = 'none' }
        @{ Case = 'a validation id with a space'; Time = '2026-11-05T12:00:00Z'; Id = 'val 1'; Cell = 'cell-a'; Result = 'pass'; Schedule = 'monthly'; Expect = 'none' }
        @{ Case = 'a validation id that is a 40-character run (the schema reads it as a key)'; Time = '2026-11-05T12:00:00Z'; Id = $longId; Cell = 'cell-a'; Result = 'pass'; Schedule = 'monthly'; Expect = 'none' }
        @{ Case = 'a blank cell id'; Time = '2026-11-05T12:00:00Z'; Id = 'val-1'; Cell = ''; Result = 'pass'; Schedule = 'monthly'; Expect = 'none' }
    )
}

Describe 'ConvertTo-DrillHistoryRecord: a workspace row of BCDRValidationResult_CL becomes a record, or is refused' {

    BeforeAll {
        function Get-WorkspaceRow {
            param([object]$Time, [string]$Id, [string]$Cell, [string]$Result, [string]$Schedule)
            [pscustomobject]@{ TimeGenerated = $Time; ValidationId = $Id; CellId = $Cell; OverallResult = $Result; ValidationSchedule = $Schedule; Extra = 'ignored' }
        }
        function Format-HistoryRecord {
            param([object]$Record)
            if ($null -eq $Record) { return 'none' }
            $target = @($Record.PSObject.Properties | Where-Object { $_.Name -ceq 'scheduleTarget' } | ForEach-Object { $_.Value })
            '{0}|{1}|{2}' -f $Record.completedAt, $Record.outcome, $(if ($target.Count -gt 0) { $target[0] } else { '' })
        }
    }

    It '<Case>' -ForEach $script:HistoryRowCase {
        Format-HistoryRecord -Record (ConvertTo-DrillHistoryRecord -Row (Get-WorkspaceRow -Time $Time -Id $Id -Cell $Cell -Result $Result -Schedule $Schedule)) | Should -BeExactly $Expect
    }

    It 'returns a record that the schema accepts, with the run, the cell and no restored member (a workspace row carries no item key)' {
        $record = ConvertTo-DrillHistoryRecord -Row (Get-WorkspaceRow -Time '2026-11-05T12:00:00Z' -Id 'val-20261105-120000-abc' -Cell 'cell-example-dt-westus-001' -Result 'pass' -Schedule 'monthly')
        $record.runId | Should -BeExactly 'val-20261105-120000-abc'
        $record.cellId | Should -BeExactly 'cell-example-dt-westus-001'
        @($record.PSObject.Properties.Name) -join ',' | Should -BeExactly 'runId,completedAt,outcome,cellId,scheduleTarget'
        Test-HistoryRecord -Json ($record | ConvertTo-Json -Compress) | Should -BeTrue
    }

    It 'returns nothing for a null row' {
        ConvertTo-DrillHistoryRecord -Row $null | Should -BeNullOrEmpty
    }

    It 'emits nothing, not a null, for a row that is no record, so that a pipeline over the rows collects the records only' {
        $rows = @((Get-WorkspaceRow -Time '2026-11-05T12:00:00Z' -Id 'val-1' -Cell 'cell-a' -Result 'pass' -Schedule 'weekly'), (Get-WorkspaceRow -Time 'yesterday' -Id 'val-2' -Cell 'cell-a' -Result 'pass' -Schedule 'weekly'), (Get-WorkspaceRow -Time '2026-11-06T12:00:00Z' -Id 'val-3' -Cell 'cell-a' -Result 'nope' -Schedule 'weekly'))
        @($rows | ForEach-Object { ConvertTo-DrillHistoryRecord -Row $_ }).Count | Should -Be 1
    }

    It 'reads a row that lacks a member without an error under strict mode' {
        ConvertTo-DrillHistoryRecord -Row ([pscustomobject]@{ TimeGenerated = '2026-11-05T12:00:00Z' }) | Should -BeNullOrEmpty
    }
}

BeforeDiscovery {
    $script:HistoryFileCase = @(
        @{ Case = 'a valid array of three records'; File = 'valid-array.json'; Failure = ''; Count = 3 }
        @{ Case = 'an empty array reads as no record'; File = 'empty-array.json'; Failure = ''; Count = 0 }
        @{ Case = 'a single record that is not inside an array'; File = 'not-array.json'; Failure = 'not-array'; Count = 0 }
        @{ Case = 'one record with an outcome that is none of the four makes the whole file refused'; File = 'one-invalid-record.json'; Failure = 'invalid-record'; Count = 0 }
        @{ Case = 'a record with a date that does not exist (2026-02-30), which the schema pattern alone lets through'; File = 'impossible-date.json'; Failure = 'invalid-record'; Count = 0 }
        @{ Case = 'a text that is not JSON'; File = 'not-json.txt'; Failure = 'not-json'; Count = 0 }
    )
}

Describe 'Read-DrillHistoryFile: the Options.drillHistoryPath file, validated per record against the schema' {

    BeforeAll {
        function Get-GeneratedHistoryFile {
            param([Parameter(Mandatory)][string]$Name, [Parameter(Mandatory)][AllowEmptyCollection()][byte[]]$Byte)
            $path = Join-Path $TestDrive $Name
            [System.IO.File]::WriteAllBytes($path, $Byte)
            $path
        }
        function Get-TextByte {
            param([Parameter(Mandatory)][AllowEmptyString()][string]$Text)
            , [byte[]][System.Text.Encoding]::UTF8.GetBytes($Text)
        }
        $script:ValidArrayPath = Join-Path $script:FixtureRoot 'history' 'valid-array.json'
        $script:OneRecordText = '{"runId":"val-1","completedAt":"2026-11-01T10:00:00Z","outcome":"pass","cellId":"cell-a","restored":[]}'
    }

    It '<Case>' -ForEach $script:HistoryFileCase {
        $read = Read-DrillHistoryFile -Path (Join-Path $script:FixtureRoot 'history' $File)
        [string]$read.error | Should -BeExactly $Failure
        @($read.records).Count | Should -Be $Count
    }

    It 'returns the text of every date as it was written, and restored as it was written (present, empty or absent)' {
        $records = @((Read-DrillHistoryFile -Path $script:ValidArrayPath).records)
        $records.Count | Should -Be 3
        $records[0].runId | Should -BeExactly 'val-20261101-100000-aaa'
        $records[0].completedAt | Should -BeOfType [string]
        $records[0].completedAt | Should -BeExactly '2026-11-01T10:00:00Z'
        $records[1].completedAt | Should -BeExactly '2026-11-08T10:00:00.1234567Z'
        $records[0].outcome | Should -BeExactly 'pass'
        $records[0].scheduleTarget | Should -BeExactly 'monthly'
        @($records[0].restored).Count | Should -Be 1
        $records[0].restored[0].protectedItemId | Should -BeExactly (Get-ItemResourceId -Vm 'vm-a' -Vault 'rsv-a')
        @($records[1].PSObject.Properties.Name) -contains 'restored' | Should -BeTrue
        @($records[1].restored).Count | Should -Be 0
        @($records[2].PSObject.Properties.Name) -contains 'restored' | Should -BeFalse
    }

    It 'hands records to the join as they are: the first drills vm-a, the second restores nothing and the third has no restored member' {
        $joined = Join-DrillHistory -Item @($script:ItemLabel['item1']) -History @((Read-DrillHistoryFile -Path $script:ValidArrayPath).records)
        Format-JoinedRow -Row @($joined.rows)[0] | Should -BeExactly '2026-11-01|pass'
        $joined.attributable | Should -Be 2
        $joined.unattributable | Should -Be 1
        $joined.lastDrillAt.Substring(0, 10) | Should -BeExactly '2026-11-15'
    }

    It 'says not-found for a path that does not exist and for a directory' {
        (Read-DrillHistoryFile -Path (Join-Path $TestDrive 'nothing-here.json')).error | Should -BeExactly 'not-found'
        (Read-DrillHistoryFile -Path $TestDrive).error | Should -BeExactly 'not-found'
    }

    It 'reads a path whose name holds wildcard characters as that file and no other' {
        $path = Get-GeneratedHistoryFile -Name 'history[1].json' -Byte (Get-TextByte -Text '[]')
        $other = Get-GeneratedHistoryFile -Name 'history1.json' -Byte (Get-TextByte -Text 'not json')
        $read = Read-DrillHistoryFile -Path $path
        [string]$read.error | Should -BeExactly ''
        @($read.records).Count | Should -Be 0
        (Read-DrillHistoryFile -Path $other).error | Should -BeExactly 'not-json'
    }

    It 'says not-json for <Case>' -ForEach @(
        @{ Case = 'an empty file'; Text = '' }
        @{ Case = 'a file of white space'; Text = "  `r`n " }
        @{ Case = 'JSON nested deeper than the parser allows'; Text = ('[' * 200) + (']' * 200) }
        @{ Case = 'a trailing comma'; Text = '[{"runId":"val-1","completedAt":"2026-11-01T10:00:00Z","outcome":"pass","cellId":"cell-a",}]' }
        @{ Case = 'a comment'; Text = '[ /* c */ ]' }
    ) {
        $path = Get-GeneratedHistoryFile -Name ('case-' + [guid]::NewGuid().ToString('N') + '.json') -Byte (Get-TextByte -Text $Text)
        (Read-DrillHistoryFile -Path $path).error | Should -BeExactly 'not-json'
    }

    It 'says not-json for bytes that are not UTF-8' {
        $path = Get-GeneratedHistoryFile -Name 'latin1.json' -Byte ([byte[]](0x5B, 0xC3, 0x28, 0x5D))
        (Read-DrillHistoryFile -Path $path).error | Should -BeExactly 'not-json'
    }

    It 'reads a file that starts with a byte order mark' {
        $bytes = [byte[]](0xEF, 0xBB, 0xBF) + [byte[]][System.Text.Encoding]::UTF8.GetBytes('[' + $script:OneRecordText + ']')
        $read = Read-DrillHistoryFile -Path (Get-GeneratedHistoryFile -Name 'bom.json' -Byte $bytes)
        [string]$read.error | Should -BeExactly ''
        @($read.records).Count | Should -Be 1
    }

    It 'refuses a file with a record that has a member the schema does not know' {
        $text = '[{"runId":"val-1","completedAt":"2026-11-01T10:00:00Z","outcome":"pass","cellId":"cell-a","extra":"x"}]'
        (Read-DrillHistoryFile -Path (Get-GeneratedHistoryFile -Name 'extra.json' -Byte (Get-TextByte -Text $text))).error | Should -BeExactly 'invalid-record'
    }

    It 'stops at -MaxRecords: <Records> records with a limit of <Limit> is <Failure>' -ForEach @(
        @{ Records = 3; Limit = 2; Failure = 'too-many-records' }
        @{ Records = 3; Limit = 3; Failure = '' }
        @{ Records = 3; Limit = 4; Failure = '' }
    ) {
        $text = '[' + ((1..$Records | ForEach-Object { $script:OneRecordText }) -join ',') + ']'
        $path = Get-GeneratedHistoryFile -Name ('cap-' + $Records + '-' + $Limit + '.json') -Byte (Get-TextByte -Text $text)
        $read = Read-DrillHistoryFile -Path $path -MaxRecords $Limit
        [string]$read.error | Should -BeExactly $Failure
        @($read.records).Count | Should -Be $(if ($Failure.Length -gt 0) { 0 } else { $Records })
    }

    It 'stops at -MaxBytes: a file of <Delta> bytes over the limit is <Failure>' -ForEach @(
        @{ Delta = 1; Failure = 'too-large' }
        @{ Delta = 0; Failure = '' }
        @{ Delta = -1; Failure = '' }
    ) {
        $bytes = Get-TextByte -Text ('[' + $script:OneRecordText + ']')
        $path = Get-GeneratedHistoryFile -Name ('size-' + $Delta + '.json') -Byte $bytes
        $read = Read-DrillHistoryFile -Path $path -MaxBytes ($bytes.Length - $Delta)
        [string]$read.error | Should -BeExactly $Failure
    }

    It 'has a default limit of 5000 records and of 8 MiB, and refuses a limit outside its range' {
        $command = Get-Command -Name Read-DrillHistoryFile
        $command.Parameters['MaxRecords'].Attributes.Where({ $_ -is [System.Management.Automation.ValidateRangeAttribute] })[0].MaxRange | Should -Be 100000
        { Read-DrillHistoryFile -Path $script:ValidArrayPath -MaxRecords 0 } | Should -Throw -ExceptionType ([System.Management.Automation.ParameterBindingException])
        { Read-DrillHistoryFile -Path $script:ValidArrayPath -MaxBytes 0 } | Should -Throw -ExceptionType ([System.Management.Automation.ParameterBindingException])
        $many = '[' + ((1..5001 | ForEach-Object { $script:OneRecordText }) -join ',') + ']'
        (Read-DrillHistoryFile -Path (Get-GeneratedHistoryFile -Name 'default-cap.json' -Byte (Get-TextByte -Text $many))).error | Should -BeExactly 'too-many-records'
        $bigName = Get-GeneratedHistoryFile -Name 'default-size.json' -Byte (Get-TextByte -Text ('[' + $script:OneRecordText + ']' + (' ' * (8MB))))
        (Read-DrillHistoryFile -Path $bigName).error | Should -BeExactly 'too-large'
    }

    It 'never puts the path, a record or an exception text into the failure it reports' {
        $secretName = 'val-SECRETRUN-1'
        $text = '[{"runId":"' + $secretName + '","completedAt":"2026-11-01T10:00:00Z","outcome":"nope","cellId":"cell-a"}]'
        $path = Get-GeneratedHistoryFile -Name 'private-name.json' -Byte (Get-TextByte -Text $text)
        $read = Read-DrillHistoryFile -Path $path
        $read.error | Should -BeExactly 'invalid-record'
        ($read | ConvertTo-Json -Depth 5) | Should -Not -Match 'SECRETRUN|private-name'
    }
}

BeforeDiscovery {
    $script:IntervalCase = @(
        @{ Case = 'weekly is 7 days'; Schedule = 'weekly'; MaxAge = 92; Expect = 7 }
        @{ Case = 'monthly is 31 days'; Schedule = 'monthly'; MaxAge = 92; Expect = 31 }
        @{ Case = 'quarterly is 92 days'; Schedule = 'quarterly'; MaxAge = 200; Expect = 92 }
        @{ Case = 'the manifest schedule wins over the option (weekly, option 200)'; Schedule = 'weekly'; MaxAge = 200; Expect = 7 }
        @{ Case = 'a schedule in another letter case is still the schedule (Weekly)'; Schedule = 'Weekly'; MaxAge = 200; Expect = 7 }
        @{ Case = 'no schedule: the option'; Schedule = ''; MaxAge = 45; Expect = 45 }
        @{ Case = 'a schedule that is none of the three (daily): the option'; Schedule = 'daily'; MaxAge = 45; Expect = 45 }
        @{ Case = 'a schedule with a zero-width space is none of the three: the option'; Schedule = ('weekly' + [string][char]0x200B); MaxAge = 45; Expect = 45 }
        @{ Case = 'the smallest option, 1 day'; Schedule = ''; MaxAge = 1; Expect = 1 }
        @{ Case = 'the largest option, 3650 days'; Schedule = ''; MaxAge = 3650; Expect = 3650 }
        @{ Case = 'an option of 3651 is out of range: 92'; Schedule = ''; MaxAge = 3651; Expect = 92 }
        @{ Case = 'an option of 0 is out of range: 92'; Schedule = ''; MaxAge = 0; Expect = 92 }
        @{ Case = 'a negative option: 92'; Schedule = ''; MaxAge = -5; Expect = 92 }
        @{ Case = 'no option: 92'; Schedule = ''; MaxAge = $null; Expect = 92 }
        @{ Case = 'an option that is text: 92'; Schedule = ''; MaxAge = 'abc'; Expect = 92 }
        @{ Case = 'an option that is not a whole number: 92'; Schedule = ''; MaxAge = 45.5; Expect = 92 }
        @{ Case = 'an option that is a long integer is read'; Schedule = ''; MaxAge = [long]45; Expect = 45 }
    )
}

BeforeDiscovery {
    $script:ReasonOrderList = @('timeout', 'rbac', 'engine-error', 'customer-config', 'vault-limit', 'drill-history-unattributed')
    $script:ReasonPair = @(for ($first = 0; $first -lt $script:ReasonOrderList.Count; $first++) { for ($second = $first + 1; $second -lt $script:ReasonOrderList.Count; $second++) { @{ First = $script:ReasonOrderList[$first]; Second = $script:ReasonOrderList[$second] } } })
    $script:ReasonSingle = @($script:ReasonOrderList | ForEach-Object { @{ Reason = $_ } })
}

Describe 'Get-FirstInventoryReason: one order of reasons for the group: timeout, rbac, engine-error, customer-config, vault-limit, then drill-history-unattributed' {

    It 'gives <First> when it comes with <Second>, whichever way the list is ordered' -ForEach $script:ReasonPair {
        Get-FirstInventoryReason -Reason @($First, $Second) | Should -BeExactly $First
        Get-FirstInventoryReason -Reason @($Second, $First) | Should -BeExactly $First
    }

    It 'gives the one reason of a list of one: <Reason>' -ForEach $script:ReasonSingle {
        Get-FirstInventoryReason -Reason @($Reason) | Should -BeExactly $Reason
    }

    It 'gives the first by the order, not by the position, when every reason is in the list in the opposite order' {
        $reverse = @('drill-history-unattributed', 'vault-limit', 'customer-config', 'engine-error', 'rbac', 'timeout')
        Get-FirstInventoryReason -Reason $reverse | Should -BeExactly 'timeout'
        Get-FirstInventoryReason -Reason @($reverse[0..4]) | Should -BeExactly 'rbac'
        Get-FirstInventoryReason -Reason @($reverse[0..3]) | Should -BeExactly 'engine-error'
    }

    It 'gives nothing for an empty list, and a repeated reason is the same reason' {
        Get-FirstInventoryReason -Reason @() | Should -BeNullOrEmpty
        Get-FirstInventoryReason -Reason @('rbac', 'rbac') | Should -BeExactly 'rbac'
    }

    It 'does not know a word that is no reason, or a reason in another letter case: <Word>' -ForEach @(
        @{ Word = 'region' }
        @{ Word = 'RBAC' }
        @{ Word = 'Timeout' }
        @{ Word = 'engine_error' }
        @{ Word = 'rbac ' }
        @{ Word = '' }
    ) {
        Get-FirstInventoryReason -Reason @($Word) | Should -BeNullOrEmpty
        Get-FirstInventoryReason -Reason @($Word, 'vault-limit') | Should -BeExactly 'vault-limit'
    }
}

Describe 'Get-InventoryInterval: the target interval of the drill, in days' {

    It '<Case>' -ForEach $script:IntervalCase {
        Get-InventoryInterval -Schedule $Schedule -MaxDrillAgeDays $MaxAge | Should -Be $Expect
    }

    It 'answers 92 when nothing is given at all' {
        Get-InventoryInterval | Should -Be 92
    }
}

BeforeDiscovery {
    $script:FailingCase = @(
        @{ Case = 'a failed Backup job of vm-a in its vault marks item1'; Job = @(@{}); Expect = 'item1' }
        @{ Case = 'no job at all'; Job = @(); Expect = '' }
        @{ Case = 'a completed job marks nothing'; Job = @(@{ Status = 'Completed' }); Expect = '' }
        @{ Case = 'a job that completed with warnings marks nothing'; Job = @(@{ Status = 'CompletedWithWarnings' }); Expect = '' }
        @{ Case = 'a cancelled job marks nothing'; Job = @(@{ Status = 'Cancelled' }); Expect = '' }
        @{ Case = 'a job in progress marks nothing'; Job = @(@{ Status = 'InProgress' }); Expect = '' }
        @{ Case = 'the status in another letter case (failed) is not the documented spelling Failed: it marks nothing (it is counted as unknown, see below)'; Job = @(@{ Status = 'failed' }); Expect = '' }
        @{ Case = 'the status FAILED in the upper case marks nothing either'; Job = @(@{ Status = 'FAILED' }); Expect = '' }
        @{ Case = 'a failed Restore job is no failing backup'; Job = @(@{ Operation = 'Restore' }); Expect = '' }
        @{ Case = 'a failed ConfigureBackup job is no failing backup'; Job = @(@{ Operation = 'ConfigureBackup' }); Expect = '' }
        @{ Case = 'the operation in another letter case (backup) is not the documented spelling Backup: it marks nothing (it is counted as unknown, see below)'; Job = @(@{ Operation = 'backup' }); Expect = '' }
        @{ Case = 'the operation BACKUP in the upper case marks nothing either'; Job = @(@{ Operation = 'BACKUP' }); Expect = '' }
        @{ Case = 'the friendly name in another letter case is the same VM'; Job = @(@{ Name = 'VM-A' }); Expect = 'item1' }
        @{ Case = 'a failed job of another vault with the same name marks nothing (the vault must match)'; Job = @(@{ Vault = 'rsv-b' }); Expect = '' }
        @{ Case = 'two failed jobs of two items mark both, in the order of the items'; Job = @(@{ Name = 'vm-b' }, @{ Name = 'vm-a' }); Expect = 'item1,item2' }
        @{ Case = 'two failed jobs of one item mark it once'; Job = @(@{ Guid = '00000000-0000-0000-0000-000000000003' }, @{ Guid = '22222222-2222-2222-2222-222222222222' }); Expect = 'item1' }
        @{ Case = 'one source protected in two vaults: the failed job of the first vault marks that item only'; Job = @(@{ Name = 'vm-s'; Vault = 'rsv-a' }); Expect = 'itemS1' }
        @{ Case = 'a job with no entity name marks nothing'; Job = @(@{ Name = '' }); Expect = '' }
        @{ Case = 'a row that is no backup job (another type) marks nothing'; Job = @(@{ RowType = 'microsoft.recoveryservices/vaults/backupfabrics/protectioncontainers/protecteditems' }); Expect = '' }
        @{ Case = 'the job type in the camel case of Azure Resource Manager is the same type (a type is an identifier that is compared without regard to case)'; Job = @(@{ RowType = 'Microsoft.RecoveryServices/vaults/backupJobs' }); Expect = 'item1' }
    )
    # A job row is a failed Backup job only in the documented spellings, Failed and Backup. The Resource Graph query selects the status and the operation without regard to
    # case (=~), so a row in another letter case reaches the module: it is a spelling that the module does not know. Such a row is counted, never read as a failed backup
    # (that would make an unknown word a finding by guess) and never ignored (that would make it healthy): the script ends the read as partial(engine-error).
    $script:UnknownJobCase = @(
        @{ Case = 'the documented spellings (Failed and Backup) are a failed backup and are not unknown'; Job = @(@{}); Unknown = 0 }
        @{ Case = 'no job at all'; Job = @(); Unknown = 0 }
        @{ Case = 'the status failed in the lower case'; Job = @(@{ Status = 'failed' }); Unknown = 1 }
        @{ Case = 'the status FAILED in the upper case'; Job = @(@{ Status = 'FAILED' }); Unknown = 1 }
        @{ Case = 'the operation backup in the lower case'; Job = @(@{ Operation = 'backup' }); Unknown = 1 }
        @{ Case = 'the operation BACKUP in the upper case'; Job = @(@{ Operation = 'BACKUP' }); Unknown = 1 }
        @{ Case = 'both words in another letter case: the row counts once'; Job = @(@{ Status = 'failed'; Operation = 'backup' }); Unknown = 1 }
        @{ Case = 'a job with a variant status and no entity name is unknown as well: the word is not understood, whatever the item'; Job = @(@{ Status = 'failed'; Name = '' }); Unknown = 1 }
        @{ Case = 'two variant jobs and one exact job count two'; Job = @(@{ Status = 'failed' }, @{ Operation = 'backup'; Guid = '22222222-2222-2222-2222-222222222222' }, @{ Guid = '33333333-3333-3333-3333-333333333333' }); Unknown = 2 }
        @{ Case = 'a completed job is a documented word that is no failure'; Job = @(@{ Status = 'Completed' }); Unknown = 0 }
        @{ Case = 'a COMPLETED job is not selected by the query either'; Job = @(@{ Status = 'COMPLETED' }); Unknown = 0 }
        @{ Case = 'a failed Restore job is not a backup job'; Job = @(@{ Operation = 'Restore' }); Unknown = 0 }
        @{ Case = 'a FAILED job of another operation is not selected by the query: not unknown'; Job = @(@{ Status = 'FAILED'; Operation = 'Restore' }); Unknown = 0 }
        @{ Case = 'a status with a trailing space is not Failed in any letter case: the query never selects it'; Job = @(@{ Status = 'Failed ' }); Unknown = 0 }
        @{ Case = 'a status with a zero-width space is not Failed in any letter case'; Job = @(@{ Status = ('Failed' + [string][char]0x200B) }); Unknown = 0 }
        @{ Case = 'a row of another type with variant words is no job'; Job = @(@{ Status = 'failed'; Operation = 'backup'; RowType = 'microsoft.recoveryservices/vaults/backupfabrics/protectioncontainers/protecteditems' }); Unknown = 0 }
        @{ Case = 'a row of the job type in the camel case, with a variant status, is unknown as well'; Job = @(@{ Status = 'failed'; RowType = 'Microsoft.RecoveryServices/vaults/backupJobs' }); Unknown = 1 }
    )
}

Describe 'Get-FailingBackupItem: items with a failed backup job in the Resource Graph window' {

    BeforeAll {
        function Get-JobRow {
            param([string]$Vault = 'rsv-a', [string]$Name = 'vm-a', [string]$Status = 'Failed', [string]$Operation = 'Backup', [string]$Guid = '00000000-0000-0000-0000-000000000003', [string]$RowType = 'microsoft.recoveryservices/vaults/backupjobs')
            $properties = [ordered]@{ status = $Status; operation = $Operation; backupManagementType = 'AzureIaasVM' }
            if ($Name.Length -gt 0) { $properties['entityFriendlyName'] = $Name }
            [pscustomobject]@{ id = (Get-VaultResourceId -Name $Vault) + "/backupJobs/$Guid"; name = $Guid; type = $RowType; location = 'westus3'; properties = [pscustomobject]$properties }
        }
        $script:IdToLabel = @{}
        foreach ($label in $script:ItemLabel.Keys) { $script:IdToLabel[$script:ItemLabel[$label].id] = $label }
    }

    It '<Case>' -ForEach $script:FailingCase {
        $items = @('item1', 'item2', 'item3', 'item4', 'itemS1', 'itemS2' | ForEach-Object { $script:ItemLabel[$_] })
        $jobs = @($Job | ForEach-Object {
                $spec = $_
                $arguments = @{}
                foreach ($key in $spec.Keys) { $arguments[$key] = $spec[$key] }
                Get-JobRow @arguments
            })
        $found = @(Get-FailingBackupItem -Item $items -Job $jobs)
        (@($found | ForEach-Object { $script:IdToLabel[$_] }) -join ',') | Should -BeExactly $Expect
    }

    It 'counts the failed jobs whose spelling it does not know, and none for a documented word: <Case>' -ForEach $script:UnknownJobCase {
        $jobs = @($Job | ForEach-Object {
                $spec = $_
                $arguments = @{}
                foreach ($key in $spec.Keys) { $arguments[$key] = $spec[$key] }
                Get-JobRow @arguments
            })
        $count = Measure-UnknownBackupJob -Job $jobs
        $count | Should -BeOfType [int]
        $count | Should -Be $Unknown
    }

    It 'counts a variant row that has no id, and reads a row with no status, no operation or no properties, or a null row, without an error under strict mode' {
        $type = 'microsoft.recoveryservices/vaults/backupjobs'
        $id = (Get-VaultResourceId) + '/backupJobs/00000000-0000-0000-0000-000000000003'
        $rows = @(
            $null
            [pscustomobject]@{ id = $id; type = $type; properties = [pscustomobject]@{ entityFriendlyName = 'vm-a' } }
            [pscustomobject]@{ id = $id; type = $type; properties = [pscustomobject]@{ status = 'failed' } }
            [pscustomobject]@{ id = $id; type = $type; properties = [pscustomobject]@{ operation = 'backup' } }
            [pscustomobject]@{ id = $id; type = $type }
            [pscustomobject]@{ type = $type; properties = [pscustomobject]@{ status = 'failed'; operation = 'backup' } }
            @{ id = $id; type = $type; properties = @{ status = 'FAILED'; operation = 'BACKUP' } }
        )
        Measure-UnknownBackupJob -Job $rows | Should -Be 2
        $found = Get-FailingBackupItem -Item @($script:ItemLabel['item1']) -Job @($rows | Where-Object { $null -ne $_ })
        @($found).Count | Should -Be 0
    }

    It 'returns an empty list, not nothing, when no item fails and reads an item with no name without an error' {
        $bare = [pscustomobject]@{ id = (Get-ItemResourceId -Vm 'vm-z'); kind = 'recovery-services'; state = 'ProtectionConfigured'; protected = $true; sourceResourceId = $null; friendlyName = $null; vaultId = (Get-VaultResourceId) }
        $found = Get-FailingBackupItem -Item @($bare) -Job @(Get-JobRow -Name 'vm-z')
        ($null -ne $found) | Should -BeTrue -Because 'an empty list is returned as a list and not as nothing'
        @($found).Count | Should -Be 0
    }
}

BeforeDiscovery {
    # Items item1..item3 are protected, item4 is ProtectionStopped. Records: see RecordLabel. Now is 2026-10-27, the interval 31 days unless a row says otherwise.
    # Expect: Counts is total/protected/neverDrilled with - for null, Issues is <item>:<kind> in the order of the items and, per item, the fixed order of the kinds.
    $script:InventoryCase = @(
        @{ Case = 'complete: a drilled item, a failed drill, a never-drilled item and an unprotected one'; Item = @('item1', 'item2', 'item3', 'item4'); Record = @('dr-1', 'dr-2', 'dr-3'); Extra = @{}
            State = 'complete'; Reason = ''; Counts = '4/3/1'; LastDrill = '2026-10-12'; Issues = 'item2:last-drill-failed,item3:never-drilled,item4:unprotected' }
        @{ Case = 'zero records from a readable source: complete, and every protected item is never-drilled'; Item = @('item1', 'item2', 'item3', 'item4'); Record = @(); Extra = @{}
            State = 'complete'; Reason = ''; Counts = '4/3/3'; LastDrill = 'none'; Issues = 'item1:never-drilled,item2:never-drilled,item3:never-drilled,item4:unprotected' }
        @{ Case = 'one unattributable record: partial(drill-history-unattributed), no never-drilled, both counts null'; Item = @('item1', 'item2', 'item3', 'item4'); Record = @('dr-5'); Extra = @{}
            State = 'partial'; Reason = 'drill-history-unattributed'; Counts = '4/-/-'; LastDrill = '2026-10-16'; Issues = 'item4:unprotected' }
        @{ Case = 'attributable and unattributable records together: the matched items keep their findings, nothing is never-drilled'; Item = @('item1', 'item2', 'item3', 'item4'); Record = @('dr-2', 'dr-5'); Extra = @{}
            State = 'partial'; Reason = 'drill-history-unattributed'; Counts = '4/-/-'; LastDrill = '2026-10-16'; Issues = 'item2:last-drill-failed,item4:unprotected' }
        @{ Case = 'a record whose only restored entry has no item key is unattributable too'; Item = @('item1', 'item2'); Record = @('dr-6'); Extra = @{}
            State = 'partial'; Reason = 'drill-history-unattributed'; Counts = '2/-/-'; LastDrill = '2026-10-17'; Issues = '' }
        @{ Case = 'a record with restored: [] is attributable: complete, every protected item is never-drilled'; Item = @('item1', 'item4'); Record = @('dr-4'); Extra = @{}
            State = 'complete'; Reason = ''; Counts = '2/1/1'; LastDrill = '2026-10-15'; Issues = 'item1:never-drilled,item4:unprotected' }
        @{ Case = 'rows that could not be read count as unattributable records'; Item = @('item1'); Record = @(); Extra = @{ unreadable = 2 }
            State = 'partial'; Reason = 'drill-history-unattributed'; Counts = '1/-/-'; LastDrill = 'none'; Issues = '' }
        @{ Case = 'history that was denied (rbac): partial(rbac), no drill finding, no count'; Item = @('item1', 'item2', 'item3', 'item4'); Record = @(); Extra = @{ historyState = 'unreadable'; historyReason = 'rbac' }
            State = 'partial'; Reason = 'rbac'; Counts = '4/-/-'; LastDrill = 'none'; Issues = 'item4:unprotected' }
        @{ Case = 'history that timed out: partial(timeout)'; Item = @('item1', 'item2'); Record = @(); Extra = @{ historyState = 'unreadable'; historyReason = 'timeout' }
            State = 'partial'; Reason = 'timeout'; Counts = '2/-/-'; LastDrill = 'none'; Issues = '' }
        @{ Case = 'no history source configured (customer-config): partial(customer-config)'; Item = @('item1', 'item2'); Record = @(); Extra = @{ historyState = 'unreadable'; historyReason = 'customer-config' }
            State = 'partial'; Reason = 'customer-config'; Counts = '2/-/-'; LastDrill = 'none'; Issues = '' }
        @{ Case = 'precedence: timeout of the item read beats rbac of the history'; Item = @('item1', 'item2'); Record = @(); Extra = @{ itemReadReason = 'timeout'; historyState = 'unreadable'; historyReason = 'rbac' }
            State = 'partial'; Reason = 'timeout'; Counts = '2/-/-'; LastDrill = 'none'; Issues = '' }
        @{ Case = 'precedence: rbac of the item read beats customer-config of the history'; Item = @('item1', 'item2'); Record = @(); Extra = @{ itemReadReason = 'rbac'; historyState = 'unreadable'; historyReason = 'customer-config' }
            State = 'partial'; Reason = 'rbac'; Counts = '2/-/-'; LastDrill = 'none'; Issues = '' }
        @{ Case = 'precedence: customer-config of the history beats vault-limit of the item read'; Item = @('item1', 'item2'); Record = @(); Extra = @{ itemReadReason = 'vault-limit'; historyState = 'unreadable'; historyReason = 'customer-config' }
            State = 'partial'; Reason = 'customer-config'; Counts = '2/-/-'; LastDrill = 'none'; Issues = '' }
        @{ Case = 'precedence: rbac of the history beats vault-limit of the item read'; Item = @('item1', 'item2'); Record = @(); Extra = @{ itemReadReason = 'vault-limit'; historyState = 'unreadable'; historyReason = 'rbac' }
            State = 'partial'; Reason = 'rbac'; Counts = '2/-/-'; LastDrill = 'none'; Issues = '' }
        @{ Case = 'precedence: vault-limit beats drill-history-unattributed'; Item = @('item1', 'item2'); Record = @('dr-5'); Extra = @{ itemReadReason = 'vault-limit' }
            State = 'partial'; Reason = 'vault-limit'; Counts = '2/-/-'; LastDrill = '2026-10-16'; Issues = '' }
        @{ Case = 'an item read that stopped at a limit is partial(vault-limit); the findings of the items that were read stand'; Item = @('item1', 'item2', 'item3', 'item4'); Record = @('dr-1', 'dr-2', 'dr-3'); Extra = @{ itemReadReason = 'vault-limit' }
            State = 'partial'; Reason = 'vault-limit'; Counts = '4/-/-'; LastDrill = '2026-10-12'; Issues = 'item2:last-drill-failed,item3:never-drilled,item4:unprotected' }
        @{ Case = 'an item read that timed out is partial(timeout)'; Item = @('item1', 'item2'); Record = @('dr-1'); Extra = @{ itemReadReason = 'timeout' }
            State = 'partial'; Reason = 'timeout'; Counts = '2/-/-'; LastDrill = '2026-10-01'; Issues = 'item2:never-drilled' }
        @{ Case = 'no item at all with a readable history is complete with zero counts'; Item = @(); Record = @(); Extra = @{}
            State = 'complete'; Reason = ''; Counts = '0/0/0'; LastDrill = 'none'; Issues = '' }
        @{ Case = 'no item at all with an unattributable record is partial(drill-history-unattributed)'; Item = @(); Record = @('dr-5'); Extra = @{}
            State = 'partial'; Reason = 'drill-history-unattributed'; Counts = '0/-/-'; LastDrill = '2026-10-16'; Issues = '' }
        @{ Case = 'only an unprotected item: complete, in neither count'; Item = @('item4'); Record = @(); Extra = @{}
            State = 'complete'; Reason = ''; Counts = '1/0/0'; LastDrill = 'none'; Issues = 'item4:unprotected' }
        @{ Case = 'an unprotected item with a drill: its drill is kept, it is never-drilled for nobody and in neither count'; Item = @('item4'); Record = @('dr-17'); Extra = @{}
            State = 'complete'; Reason = ''; Counts = '1/0/0'; LastDrill = '2026-10-26'; Issues = 'item4:unprotected' }
        @{ Case = 'a partial drill is a drill and raises no finding'; Item = @('item1'); Record = @('dr-18'); Extra = @{}
            State = 'complete'; Reason = ''; Counts = '1/1/0'; LastDrill = '2026-10-20'; Issues = '' }
        @{ Case = 'an error drill raises last-drill-failed'; Item = @('item3'); Record = @('dr-19'); Extra = @{}
            State = 'complete'; Reason = ''; Counts = '1/1/0'; LastDrill = '2026-10-21'; Issues = 'item3:last-drill-failed' }
        @{ Case = 'overdue is raised before last-drill-failed on one item (interval 7 days)'; Item = @('item2'); Record = @('dr-2'); Extra = @{ intervalDays = 7 }
            State = 'complete'; Reason = ''; Counts = '1/1/0'; LastDrill = '2026-10-10'; Issues = 'item2:overdue,item2:last-drill-failed' }
        @{ Case = 'a passing drill that is older than the interval is overdue and nothing else (interval 7 days)'; Item = @('item1'); Record = @('dr-3'); Extra = @{ intervalDays = 7 }
            State = 'complete'; Reason = ''; Counts = '1/1/0'; LastDrill = '2026-10-12'; Issues = 'item1:overdue' }
        @{ Case = 'a stopped item that also has a failing backup: unprotected first, then backup-failing'; Item = @('item4'); Record = @(); Extra = @{ failing = @('item4') }
            State = 'complete'; Reason = ''; Counts = '1/0/0'; LastDrill = 'none'; Issues = 'item4:unprotected,item4:backup-failing' }
        @{ Case = 'a failing backup is raised before never-drilled'; Item = @('item1', 'item2'); Record = @('dr-1'); Extra = @{ failing = @('item2') }
            State = 'complete'; Reason = ''; Counts = '2/2/1'; LastDrill = '2026-10-01'; Issues = 'item2:backup-failing,item2:never-drilled' }
        @{ Case = 'the name match is a setting of the join: with it a source in another subscription drills item3'; Item = @('item3'); Record = @('dr-11'); Extra = @{ allowNameMatch = $true }
            State = 'complete'; Reason = ''; Counts = '1/1/0'; LastDrill = '2026-10-22'; Issues = '' }
        @{ Case = 'without the name match the same record drills nothing: item3 is never-drilled'; Item = @('item3'); Record = @('dr-11'); Extra = @{}
            State = 'complete'; Reason = ''; Counts = '1/1/1'; LastDrill = '2026-10-22'; Issues = 'item3:never-drilled' }
        @{ Case = 'allowNameMatch set to false explicitly is the same as not set: the same record drills nothing'; Item = @('item3'); Record = @('dr-11'); Extra = @{ allowNameMatch = $false }
            State = 'complete'; Reason = ''; Counts = '1/1/1'; LastDrill = '2026-10-22'; Issues = 'item3:never-drilled' }
        @{ Case = 'an item read that was understood only in part (engine-error): partial(engine-error); the findings of the items that were read stand'; Item = @('item1', 'item2', 'item3', 'item4'); Record = @('dr-1', 'dr-2', 'dr-3'); Extra = @{ itemReadReason = 'engine-error' }
            State = 'partial'; Reason = 'engine-error'; Counts = '4/-/-'; LastDrill = '2026-10-12'; Issues = 'item2:last-drill-failed,item3:never-drilled,item4:unprotected' }
        @{ Case = 'precedence: timeout of the history beats engine-error of the item read'; Item = @('item1', 'item2'); Record = @(); Extra = @{ itemReadReason = 'engine-error'; historyState = 'unreadable'; historyReason = 'timeout' }
            State = 'partial'; Reason = 'timeout'; Counts = '2/-/-'; LastDrill = 'none'; Issues = '' }
        @{ Case = 'precedence: rbac of the history beats engine-error of the item read'; Item = @('item1', 'item2'); Record = @(); Extra = @{ itemReadReason = 'engine-error'; historyState = 'unreadable'; historyReason = 'rbac' }
            State = 'partial'; Reason = 'rbac'; Counts = '2/-/-'; LastDrill = 'none'; Issues = '' }
        @{ Case = 'precedence: engine-error of the item read beats customer-config of the history'; Item = @('item1', 'item2'); Record = @(); Extra = @{ itemReadReason = 'engine-error'; historyState = 'unreadable'; historyReason = 'customer-config' }
            State = 'partial'; Reason = 'engine-error'; Counts = '2/-/-'; LastDrill = 'none'; Issues = '' }
        @{ Case = 'precedence: engine-error of the item read beats drill-history-unattributed'; Item = @('item1', 'item2'); Record = @('dr-5'); Extra = @{ itemReadReason = 'engine-error' }
            State = 'partial'; Reason = 'engine-error'; Counts = '2/-/-'; LastDrill = '2026-10-16'; Issues = '' }
    )
}

Describe 'Get-RecoverabilityInventory: counts, coverage and findings of the inventory' {

    BeforeAll {
        $script:Now = [datetime]::new(2026, 10, 27, 0, 0, 0, [System.DateTimeKind]::Utc)
        function Get-InventorySetting {
            param([hashtable]$Extra = @{})
            $setting = @{ nowUtc = $script:Now; intervalDays = 31 }
            foreach ($key in $Extra.Keys) {
                if ($key -ceq 'failing') { $setting['failingItemId'] = @($Extra[$key] | ForEach-Object { $script:ItemLabel[$_].id }) } else { $setting[$key] = $Extra[$key] }
            }
            $setting
        }
        $script:IdToLabel = @{}
        foreach ($label in $script:ItemLabel.Keys) { $script:IdToLabel[$script:ItemLabel[$label].id] = $label }
        function Format-IssueList {
            param([object[]]$Issue)
            (@($Issue | ForEach-Object { '{0}:{1}' -f $script:IdToLabel[$_.itemId], $_.kind }) -join ',')
        }
        function Format-CountList {
            param([object]$Counts)
            $text = { param($value) if ($null -eq $value) { '-' } else { [string]$value } }
            '{0}/{1}/{2}' -f (& $text $Counts.total), (& $text $Counts.protected), (& $text $Counts.neverDrilled)
        }
    }

    It '<Case>' -ForEach $script:InventoryCase {
        $items = @($Item | ForEach-Object { $script:ItemLabel[$_] })
        $history = @($Record | ForEach-Object { $script:RecordLabel[$_] })
        $result = Get-RecoverabilityInventory -Item $items -History $history -Setting (Get-InventorySetting -Extra $Extra)
        $result.coverage.state | Should -BeExactly $State
        [string]$result.coverage.reason | Should -BeExactly $Reason
        Format-CountList -Counts $result.items | Should -BeExactly $Counts
        if ($LastDrill -ceq 'none') { $result.items.lastDrillAt | Should -BeNullOrEmpty } else { $result.items.lastDrillAt.Substring(0, 10) | Should -BeExactly $LastDrill }
        Format-IssueList -Issue $result.issues | Should -BeExactly $Issues
        @($result.rows).Count | Should -Be $Item.Count
        if ($null -ne $result.items.protected) {
            $result.items.neverDrilled | Should -BeLessOrEqual $result.items.protected
            $result.items.protected | Should -BeLessOrEqual $result.items.total
        }
    }

    It 'returns integers for the counts when they are known and null, not zero, when they are not' {
        $items = @($script:ItemLabel['item1'], $script:ItemLabel['item4'])
        $known = Get-RecoverabilityInventory -Item $items -History @() -Setting (Get-InventorySetting)
        $known.items.protected | Should -BeOfType [int]
        $known.items.neverDrilled | Should -BeOfType [int]
        $unknown = Get-RecoverabilityInventory -Item $items -History @($script:RecordLabel['dr-5']) -Setting (Get-InventorySetting)
        $unknown.items.protected | Should -BeNullOrEmpty
        $unknown.items.neverDrilled | Should -BeNullOrEmpty
        $unknown.items.total | Should -Be 2
    }

    It 'describes the history it used' {
        $items = @($script:ItemLabel['item1'])
        $history = @($script:RecordLabel['dr-1'], $script:RecordLabel['dr-5'])
        $result = Get-RecoverabilityInventory -Item $items -History $history -Setting (Get-InventorySetting -Extra @{ unreadable = 1 })
        $result.history.state | Should -BeExactly 'read'
        $result.history.records | Should -Be 3
        $result.history.attributable | Should -Be 1
        $result.history.unattributable | Should -Be 2
        $unread = Get-RecoverabilityInventory -Item $items -History @() -Setting (Get-InventorySetting -Extra @{ historyState = 'unreadable'; historyReason = 'rbac' })
        $unread.history.state | Should -BeExactly 'unreadable'
        $unread.history.reason | Should -BeExactly 'rbac'
    }

    It 'is overdue strictly after the interval: <Case>' -ForEach @(
        @{ Case = 'exactly 31 days ago'; Interval = 31; AgeSeconds = 0; Overdue = $false }
        @{ Case = '31 days and one second ago'; Interval = 31; AgeSeconds = 1; Overdue = $true }
        @{ Case = '31 days less one second ago'; Interval = 31; AgeSeconds = -1; Overdue = $false }
        @{ Case = '40 days ago against 92 days'; Interval = 92; AgeSeconds = -(92 - 40) * 86400; Overdue = $false }
        @{ Case = '40 days ago against 7 days'; Interval = 7; AgeSeconds = (40 - 7) * 86400; Overdue = $true }
    ) {
        $item = $script:ItemLabel['item1']
        $completed = $script:Now.AddDays(-$Interval).AddSeconds(-$AgeSeconds)
        $record = Get-TestRecord -RunId 'dr-edge' -CompletedAt $completed.ToString('yyyy-MM-ddTHH:mm:ss.fffffffZ', [cultureinfo]::InvariantCulture) -Restored @(@{ protectedItemId = $item.id })
        $result = Get-RecoverabilityInventory -Item @($item) -History @($record) -Setting (Get-InventorySetting -Extra @{ intervalDays = $Interval })
        (@($result.issues | ForEach-Object { $_.kind }) -contains 'overdue') | Should -Be $Overdue
    }

    It 'does not call a drill in the future overdue' {
        $item = $script:ItemLabel['item1']
        $record = Get-TestRecord -RunId 'dr-future' -CompletedAt '2027-01-01T00:00:00Z' -Restored @(@{ protectedItemId = $item.id })
        $result = Get-RecoverabilityInventory -Item @($item) -History @($record) -Setting (Get-InventorySetting)
        @($result.issues).Count | Should -Be 0
    }

    It 'refuses a setting that cannot be right: <Case>' -ForEach @(
        @{ Case = 'a history state that is neither read nor unreadable'; Extra = @{ historyState = 'sideways' } }
        @{ Case = 'unreadable history with no reason'; Extra = @{ historyState = 'unreadable' } }
        @{ Case = 'unreadable history with a reason that is not one of the three'; Extra = @{ historyState = 'unreadable'; historyReason = 'engine-error' } }
        @{ Case = 'an item read reason that is not allowed (no-vaults-found)'; Extra = @{ itemReadReason = 'no-vaults-found' } }
        @{ Case = 'drill-history-unattributed, which the module derives itself, as an item read reason'; Extra = @{ itemReadReason = 'drill-history-unattributed' } }
        @{ Case = 'an item read reason in another letter case (RBAC)'; Extra = @{ itemReadReason = 'RBAC' } }
        @{ Case = 'an item read reason in another letter case (Engine-error)'; Extra = @{ itemReadReason = 'Engine-error' } }
        @{ Case = 'an allowNameMatch that is the text true (a text is no flag)'; Extra = @{ allowNameMatch = 'true' } }
        @{ Case = 'an allowNameMatch that is the text True'; Extra = @{ allowNameMatch = 'True' } }
        @{ Case = 'an allowNameMatch that is the number 1'; Extra = @{ allowNameMatch = 1 } }
        @{ Case = 'an allowNameMatch that is null'; Extra = @{ allowNameMatch = $null } }
        @{ Case = 'an interval of 0 days'; Extra = @{ intervalDays = 0 } }
        @{ Case = 'an interval of 3651 days'; Extra = @{ intervalDays = 3651 } }
        @{ Case = 'an interval that is text'; Extra = @{ intervalDays = '31' } }
        @{ Case = 'a count of unreadable rows below zero'; Extra = @{ unreadable = -1 } }
        @{ Case = 'a check time that is not a date'; Extra = @{ nowUtc = 'yesterday' } }
    ) {
        { Get-RecoverabilityInventory -Item @($script:ItemLabel['item1']) -History @() -Setting (Get-InventorySetting -Extra $Extra) } | Should -Throw -ExceptionType ([System.ArgumentException])
    }
}

Describe 'Limit-InventoryFinding: the findings stop at the maximum, in an order that does not depend on the input' {

    BeforeAll {
        function Get-TestFinding {
            param([string]$Id, [string]$Severity = 'medium', [string]$Reference = '/subscriptions/00000000-0000-0000-0000-000000000000/x')
            [pscustomobject]@{ id = $Id; severity = $Severity; category = 'recovery'; title = 'finding'; resourceRef = $Reference }
        }
    }

    It 'with <Count> findings and a maximum of <Maximum> it keeps the first ones and counts <Overflow> over' -ForEach @(
        @{ Count = 2; Maximum = 3; Overflow = 0 }
        @{ Count = 3; Maximum = 3; Overflow = 0 }
        @{ Count = 4; Maximum = 3; Overflow = 1 }
        @{ Count = 10; Maximum = 3; Overflow = 7 }
        @{ Count = 0; Maximum = 3; Overflow = 0 }
        @{ Count = 2; Maximum = 1; Overflow = 1 }
    ) {
        $findings = @(for ($number = 1; $number -le $Count; $number++) { Get-TestFinding -Id ('f{0:d2}' -f $number) })
        $limited = Limit-InventoryFinding -Finding $findings -Maximum $Maximum
        @($limited.kept).Count | Should -Be ([math]::Min($Count, $Maximum))
        $limited.overflow | Should -Be $Overflow
        $limited.overflow | Should -BeOfType [int]
    }

    It 'orders by severity, then id, then resource reference, whichever way the input comes' {
        $unordered = @(
            Get-TestFinding -Id 'b' -Severity 'low'
            Get-TestFinding -Id 'a' -Severity 'info'
            Get-TestFinding -Id 'c' -Severity 'critical'
            Get-TestFinding -Id 'b' -Severity 'medium' -Reference '/x/2'
            Get-TestFinding -Id 'b' -Severity 'medium' -Reference '/x/1'
            Get-TestFinding -Id 'a' -Severity 'medium' -Reference '/x/9'
            Get-TestFinding -Id 'z' -Severity 'high'
            Get-TestFinding -Id 'a' -Severity 'something-else'
        )
        $expected = 'c|critical|/subscriptions/00000000-0000-0000-0000-000000000000/x', 'z|high|/subscriptions/00000000-0000-0000-0000-000000000000/x', 'a|medium|/x/9', 'b|medium|/x/1', 'b|medium|/x/2', 'b|low|/subscriptions/00000000-0000-0000-0000-000000000000/x', 'a|info|/subscriptions/00000000-0000-0000-0000-000000000000/x', 'a|something-else|/subscriptions/00000000-0000-0000-0000-000000000000/x'
        $forward = (Limit-InventoryFinding -Finding $unordered -Maximum 50).kept
        $reverse = (Limit-InventoryFinding -Finding @($unordered[($unordered.Count - 1)..0]) -Maximum 50).kept
        (@($forward | ForEach-Object { '{0}|{1}|{2}' -f $_.id, $_.severity, $_.resourceRef }) -join ';') | Should -BeExactly ($expected -join ';')
        (@($reverse | ForEach-Object { '{0}|{1}|{2}' -f $_.id, $_.severity, $_.resourceRef }) -join ';') | Should -BeExactly ($expected -join ';')
    }

    It 'sorts ids and references by ordinal value: an upper-case letter comes before a lower-case one' {
        $mixed = @((Get-TestFinding -Id 'b'), (Get-TestFinding -Id 'B'), (Get-TestFinding -Id 'a'), (Get-TestFinding -Id 'A'))
        (@((Limit-InventoryFinding -Finding $mixed -Maximum 10).kept | ForEach-Object { $_.id }) -join ',') | Should -BeExactly 'A,B,a,b'
        $refs = @((Get-TestFinding -Id 'x' -Reference '/r/b'), (Get-TestFinding -Id 'x' -Reference '/r/B'))
        (@((Limit-InventoryFinding -Finding $refs -Maximum 10).kept | ForEach-Object { $_.resourceRef }) -join ',') | Should -BeExactly '/r/B,/r/b'
    }

    It 'keeps the most severe findings when it cuts, and returns the finding objects themselves' {
        $high = Get-TestFinding -Id 'h' -Severity 'high'
        $findings = @((Get-TestFinding -Id 'a' -Severity 'low'), (Get-TestFinding -Id 'b' -Severity 'info'), $high, (Get-TestFinding -Id 'c' -Severity 'medium'))
        $limited = Limit-InventoryFinding -Finding $findings -Maximum 2
        $limited.kept[0] | Should -BeExactly $high
        @($limited.kept | ForEach-Object { $_.id }) -join ',' | Should -BeExactly 'h,c'
    }

    It 'accepts the maximum of 1 and of 1000 and refuses 0 and 1001' {
        $one = @(Get-TestFinding -Id 'a')
        { Limit-InventoryFinding -Finding $one -Maximum 1 } | Should -Not -Throw
        { Limit-InventoryFinding -Finding $one -Maximum 1000 } | Should -Not -Throw
        { Limit-InventoryFinding -Finding $one -Maximum 0 } | Should -Throw -ExceptionType ([System.Management.Automation.ParameterBindingException])
        { Limit-InventoryFinding -Finding $one -Maximum 1001 } | Should -Throw -ExceptionType ([System.Management.Automation.ParameterBindingException])
    }
}

BeforeDiscovery {
    $script:DescriptorOptionCase = @(
        @{ Case = 'the defaults of the descriptor'; Json = '{"maxDrillAgeDays":92,"allowNameMatch":false,"maxFindings":50}'; Valid = $true }
        @{ Case = 'every option at once'; Json = '{"drillHistoryPath":"C:\\drills\\history.json","maxDrillAgeDays":31,"allowNameMatch":true,"maxFindings":10,"overrides":[]}'; Valid = $true }
        @{ Case = 'an option that the schema does not know'; Json = '{"timeoutMinutes":15}'; Valid = $false }
        @{ Case = 'maxFindings of 0'; Json = '{"maxFindings":0}'; Valid = $false }
        @{ Case = 'maxFindings of 1001'; Json = '{"maxFindings":1001}'; Valid = $false }
        @{ Case = 'maxFindings of 1000'; Json = '{"maxFindings":1000}'; Valid = $true }
        @{ Case = 'maxDrillAgeDays of 0'; Json = '{"maxDrillAgeDays":0}'; Valid = $false }
        @{ Case = 'maxDrillAgeDays of 3651'; Json = '{"maxDrillAgeDays":3651}'; Valid = $false }
        @{ Case = 'maxDrillAgeDays that is text'; Json = '{"maxDrillAgeDays":"92"}'; Valid = $false }
        @{ Case = 'allowNameMatch that is text'; Json = '{"allowNameMatch":"yes"}'; Valid = $false }
        @{ Case = 'an empty drillHistoryPath'; Json = '{"drillHistoryPath":""}'; Valid = $false }
        @{ Case = 'one complete override'; Json = '{"overrides":[{"checkId":"recoverability-inventory.unprotected","vaultId":"*","reason":"accepted","approvedBy":"owner","approvedAtUtc":"2026-11-01T00:00:00Z","expiresUtc":"2026-12-01T00:00:00Z"}]}'; Valid = $true }
        @{ Case = 'an override with no approver'; Json = '{"overrides":[{"checkId":"recoverability-inventory.unprotected","vaultId":"*","reason":"accepted","approvedAtUtc":"2026-11-01T00:00:00Z","expiresUtc":"2026-12-01T00:00:00Z"}]}'; Valid = $false }
        @{ Case = 'an override with a time that is not UTC'; Json = '{"overrides":[{"checkId":"recoverability-inventory.unprotected","vaultId":"*","reason":"accepted","approvedBy":"owner","approvedAtUtc":"2026-11-01T00:00:00+02:00","expiresUtc":"2026-12-01T00:00:00Z"}]}'; Valid = $false }
        @{ Case = 'an override with a member of its own'; Json = '{"overrides":[{"checkId":"recoverability-inventory.unprotected","vaultId":"*","reason":"accepted","approvedBy":"owner","approvedAtUtc":"2026-11-01T00:00:00Z","expiresUtc":"2026-12-01T00:00:00Z","note":"x"}]}'; Valid = $false }
    )
}

Describe 'recoverability-inventory.json: the descriptor of the stage-descriptor contract' {

    BeforeAll {
        $script:DescriptorPath = Join-Path $script:RepoRoot 'src' 'manifests' 'catalog' 'stage-modules' 'protect' 'recoverability-inventory.json'
        $script:DescriptorText = [System.IO.File]::ReadAllText($script:DescriptorPath)
        $script:DescriptorSchemaText = [System.IO.File]::ReadAllText((Join-Path $script:RepoRoot 'src' 'manifests' 'schema' 'stage-module-descriptor.schema.json'))
        $script:Descriptor = $script:DescriptorText | ConvertFrom-Json
        $script:OptionSchemaText = ($script:Descriptor.options.schema | ConvertTo-Json -Depth 12)
    }

    It 'validates against the descriptor schema of the stage-module framework, which refuses an empty object (so that a schema that could not be parsed cannot stand in for it)' {
        [bool](Test-Json -Json '{}' -Schema $script:DescriptorSchemaText -ErrorAction SilentlyContinue) | Should -BeFalse
        [bool](Test-Json -Json $script:DescriptorText -Schema $script:DescriptorSchemaText -ErrorAction SilentlyContinue) | Should -BeTrue
    }

    It 'carries the values of the descriptor: P1, protect, protection-posture, ga, in-development, weight 0, native, NATIVE, advisory in the five CELL types' {
        $script:Descriptor.id | Should -BeExactly 'recoverability-inventory'
        $script:Descriptor.tier | Should -BeExactly 'P1'
        $script:Descriptor.group | Should -BeExactly 'protection-posture'
        $script:Descriptor.stage | Should -BeExactly 'protect'
        $script:Descriptor.class | Should -BeExactly 'protection-posture'
        $script:Descriptor.maturity | Should -BeExactly 'ga'
        $script:Descriptor.status | Should -BeExactly 'in-development'
        $script:Descriptor.weight | Should -Be 0
        $script:Descriptor.native | Should -BeTrue
        @($script:Descriptor.parity) -join ',' | Should -BeExactly 'NATIVE'
        @($script:Descriptor.docs) -join ',' | Should -BeExactly 'S05,S06'
        $script:Descriptor.billing.model | Should -BeExactly 'none'
        @($script:Descriptor.egress).Count | Should -Be 0
        @($script:Descriptor.retires).Count | Should -Be 0
        $types = @($script:Descriptor.defaults.byCellType.PSObject.Properties.Name)
        ($types | Sort-Object) -join ',' | Should -BeExactly 'analytics,forensic,recovery-twin-ephemeral,recovery-twin-persistent,validation-twin'
        foreach ($type in $types) {
            $row = $script:Descriptor.defaults.byCellType.$type
            $row.enabled | Should -BeTrue -Because $type
            $row.mode | Should -BeExactly 'advisory' -Because $type
            $row.required | Should -BeFalse -Because $type
        }
    }

    It 'names its script, and the script is there' {
        $script:Descriptor.implementation.script | Should -BeExactly 'recoverability-inventory.ps1'
        Test-Path -LiteralPath (Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'stage-modules' 'protect' $script:Descriptor.implementation.script) -PathType Leaf | Should -BeTrue
    }

    It 'asks for three built-in read roles and no custom role, so that no write or delete action is declared' {
        $roles = @($script:Descriptor.identityRoles | ForEach-Object { '{0}|{1}|{2}' -f $_.kind, $_.name, $_.scope })
        $roles -join ';' | Should -BeExactly 'builtin|Backup Reader|vault;builtin|Reader|subscription;builtin|Log Analytics Reader|workspace'
        @($script:Descriptor.identityRoles | Where-Object { $null -ne $_.PSObject.Properties['actions'] }).Count | Should -Be 0
    }

    It 'has one prerequisite, baseline-invalid, which is the reason of unavailable when the baseline cannot be read' {
        @($script:Descriptor.prerequisites).Count | Should -Be 1
        $script:Descriptor.prerequisites[0].id | Should -BeExactly 'baseline-invalid'
        $script:Descriptor.prerequisites[0].kind | Should -BeExactly 'customer-config'
    }

    It 'lists the coverage reasons that the script can return, each a token, and not its prerequisite' {
        $expected = 'no-vaults-found,provider-not-azure-backup,vault-limit,drill-history-unattributed,rbac,customer-config,timeout,engine-error'
        @($script:Descriptor.reasons) -join ',' | Should -BeExactly $expected
        foreach ($reason in @($script:Descriptor.reasons)) { $reason | Should -MatchExactly '\A[a-z0-9][a-z0-9-]{0,63}\z' }
        @($script:Descriptor.reasons) -contains 'baseline-invalid' | Should -BeFalse
    }

    It 'has an options schema that is closed and takes the five options of the descriptor' {
        $schema = $script:Descriptor.options.schema
        $schema.type | Should -BeExactly 'object'
        $schema.additionalProperties | Should -BeFalse
        (@($schema.properties.PSObject.Properties.Name) | Sort-Object) -join ',' | Should -BeExactly 'allowNameMatch,drillHistoryPath,maxDrillAgeDays,maxFindings,overrides'
        $schema.properties.overrides.maxItems | Should -Be 50
        $schema.properties.overrides.items.additionalProperties | Should -BeFalse
        (@($schema.properties.overrides.items.required) | Sort-Object) -join ',' | Should -BeExactly 'approvedAtUtc,approvedBy,checkId,expiresUtc,reason,vaultId'
        $script:Descriptor.options.defaults.maxDrillAgeDays | Should -Be 92
        $script:Descriptor.options.defaults.allowNameMatch | Should -BeFalse
        $script:Descriptor.options.defaults.maxFindings | Should -Be 50
    }

    It 'has an options schema that says <Case>' -ForEach $script:DescriptorOptionCase {
        [bool](Test-Json -Json $Json -Schema $script:OptionSchemaText -ErrorAction SilentlyContinue) | Should -Be $Valid
    }

    It 'has no member for the emitted measurements: the schema has none and verdictSource is a closed enum; the two names are pinned against the canonical registry instead' {
        $script:Descriptor.verdictSource | Should -BeExactly 'control-plane'
        $registry = [System.IO.File]::ReadAllText((Join-Path $script:RepoRoot 'src' 'manifests' 'catalog' 'stage-modules' 'canonical-registry.json')) | ConvertFrom-Json
        $names = @($registry.measurements | ForEach-Object { '{0}|{1}' -f $_.name, $_.unit })
        $names -contains 'posture.items.protected|count' | Should -BeTrue
        $names -contains 'posture.items.neverdrilled|count' | Should -BeTrue
        $scriptText = [System.IO.File]::ReadAllText((Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'stage-modules' 'protect' 'recoverability-inventory.ps1'))
        $scriptText | Should -Match "\`$script:MeasurementProtected = 'posture\.items\.protected'"
        $scriptText | Should -Match "\`$script:MeasurementNeverDrilled = 'posture\.items\.neverdrilled'"
    }
}

BeforeDiscovery {
    $drilledAndFailed = @(@{ Age = 5; Outcome = 'pass'; Restored = @(@{ Item = 'item1' }) }, @{ Age = 6; Outcome = 'fail'; Restored = @(@{ Item = 'item2' }) })
    $weeklyHistory = @(@{ Age = 10; Outcome = 'pass'; Restored = @(@{ Item = 'item1' }) }, @{ Age = 3; Outcome = 'pass'; Restored = @(@{ Item = 'item2' }) }, @{ Age = 3; Outcome = 'pass'; Restored = @(@{ Item = 'item3' }) })
    $otherSourceHistory = @(@{ Age = 5; Outcome = 'pass'; Restored = @(@{ Source = 'vm-c'; Other = $true }) })
    $standing = 'item1:never-drilled,item2:never-drilled,item3:never-drilled,item4:unprotected'
    # Items item1 to item3 are protected and item4 is stopped. A finding list is in the order of the result: severity, then check id, then reference.
    $script:ScriptCase = @(
        @{ Case = 'a history file: one drilled item, one failed drill, one never-drilled item and one that is not protected'; Setup = @{ History = $drilledAndFailed }
            State = 'complete'; Reason = ''; Scope = '4/4/0'; Measure = '3/1'; Finding = 'item2:last-drill-failed,item3:never-drilled,item4:unprotected' }
        @{ Case = 'the same with azure-backup named as the provider'; Setup = @{ History = $drilledAndFailed; Provider = 'azure-backup' }
            State = 'complete'; Reason = ''; Scope = '4/4/0'; Measure = '3/1'; Finding = 'item2:last-drill-failed,item3:never-drilled,item4:unprotected' }
        @{ Case = 'a vault id in another letter case still puts the items in scope'; Setup = @{ History = $drilledAndFailed; VaultCase = 'upper' }
            State = 'complete'; Reason = ''; Scope = '4/4/0'; Measure = '3/1'; Finding = 'item2:last-drill-failed,item3:never-drilled,item4:unprotected' }
        @{ Case = 'an item in a vault that is not in scope is left out'; Setup = @{ History = $drilledAndFailed; Item = @('item1', 'item2', 'item3', 'item4', 'itemS2') }
            State = 'complete'; Reason = ''; Scope = '4/4/0'; Measure = '3/1'; Finding = 'item2:last-drill-failed,item3:never-drilled,item4:unprotected' }
        @{ Case = 'no history source at all: partial(customer-config), no measurement, no drill finding'; Setup = @{}
            State = 'partial'; Reason = 'customer-config'; Scope = '4/4/0'; Measure = 'none'; Finding = 'item4:unprotected' }
        @{ Case = 'a history file that is not there: partial(customer-config)'; Setup = @{ HistoryFile = 'missing' }
            State = 'partial'; Reason = 'customer-config'; Scope = '4/4/0'; Measure = 'none'; Finding = 'item4:unprotected' }
        @{ Case = 'a history file with a date that does not exist: partial(customer-config)'; Setup = @{ HistoryFile = 'invalid' }
            State = 'partial'; Reason = 'customer-config'; Scope = '4/4/0'; Measure = 'none'; Finding = 'item4:unprotected' }
        @{ Case = 'workspace rows that carry no item key: partial(drill-history-unattributed), nothing is never-drilled'; Setup = @{ Workspace = $true; LogMode = 'rows'; LogRow = @(@{ Age = 3; Result = 'pass' }, @{ Age = 9; Result = 'fail' }) }
            State = 'partial'; Reason = 'drill-history-unattributed'; Scope = '4/4/0'; Measure = 'none'; Finding = 'item4:unprotected' }
        @{ Case = 'a workspace row that cannot be read is an unattributable record'; Setup = @{ Workspace = $true; LogMode = 'rows'; LogRow = @(@{ Age = 3; Result = 'nope' }) }
            State = 'partial'; Reason = 'drill-history-unattributed'; Scope = '4/4/0'; Measure = 'none'; Finding = 'item4:unprotected' }
        @{ Case = 'a workspace with zero rows is a readable source with no drill: complete, every protected item is never-drilled'; Setup = @{ Workspace = $true; LogMode = 'rows'; LogRow = @() }
            State = 'complete'; Reason = ''; Scope = '4/4/0'; Measure = '3/3'; Finding = $standing }
        @{ Case = 'a workspace without the history table: partial(customer-config)'; Setup = @{ Workspace = $true; LogMode = 'missing' }
            State = 'partial'; Reason = 'customer-config'; Scope = '4/4/0'; Measure = 'none'; Finding = 'item4:unprotected' }
        @{ Case = 'a workspace read that is denied: partial(rbac)'; Setup = @{ Workspace = $true; LogMode = 'denied' }
            State = 'partial'; Reason = 'rbac'; Scope = '4/4/0'; Measure = 'none'; Finding = 'item4:unprotected' }
        @{ Case = 'a denied read of the items: unavailable(rbac), no scope and no finding'; Setup = @{ GraphMode = 'denied' }
            State = 'unavailable'; Reason = 'rbac'; Scope = 'none'; Measure = 'none'; Finding = '' }
        @{ Case = 'a failed read of the items: unavailable(engine-error)'; Setup = @{ GraphMode = 'boom' }
            State = 'unavailable'; Reason = 'engine-error'; Scope = 'none'; Measure = 'none'; Finding = '' }
        @{ Case = 'a read of the items that stopped at a limit: partial(vault-limit), the findings of what was read stand'; Setup = @{ History = $drilledAndFailed; GraphTruncated = $true }
            State = 'partial'; Reason = 'vault-limit'; Scope = '4/4/0'; Measure = 'none'; Finding = 'item2:last-drill-failed,item3:never-drilled,item4:unprotected' }
        @{ Case = 'a read of the items in two pages reads both pages'; Setup = @{ History = $drilledAndFailed; GraphPageSize = 2 }
            State = 'complete'; Reason = ''; Scope = '4/4/0'; Measure = '3/1'; Finding = 'item2:last-drill-failed,item3:never-drilled,item4:unprotected' }
        @{ Case = 'another backup provider: not-applicable(provider-not-azure-backup)'; Setup = @{ Provider = 'partner:litware-backup' }
            State = 'not-applicable'; Reason = 'provider-not-azure-backup'; Scope = 'none'; Measure = 'none'; Finding = '' }
        @{ Case = 'azure-site-recovery is another provider too'; Setup = @{ Provider = 'azure-site-recovery' }
            State = 'not-applicable'; Reason = 'provider-not-azure-backup'; Scope = 'none'; Measure = 'none'; Finding = '' }
        @{ Case = 'a baseline that cannot be read: unavailable(baseline-invalid)'; Setup = @{ BaselineFails = $true }
            State = 'unavailable'; Reason = 'baseline-invalid'; Scope = 'none'; Measure = 'none'; Finding = '' }
        @{ Case = 'facts that are unavailable for another reason keep it: unavailable(rbac)'; Setup = @{ FactsState = 'unavailable'; FactsReason = 'rbac' }
            State = 'unavailable'; Reason = 'rbac'; Scope = 'none'; Measure = 'none'; Finding = '' }
        @{ Case = 'facts whose coverage state is not-applicable (a state that Get-VaultFacts never writes) are an unknown state: unavailable(engine-error), the reason that they carry is not used'; Setup = @{ FactsState = 'not-applicable'; FactsReason = 'engine-error' }
            State = 'unavailable'; Reason = 'engine-error'; Scope = 'none'; Measure = 'none'; Finding = '' }
        @{ Case = 'facts whose coverage state is not-applicable with a reason of a result of this module are an unknown state as well'; Setup = @{ FactsState = 'not-applicable'; FactsReason = 'provider-not-azure-backup' }
            State = 'unavailable'; Reason = 'engine-error'; Scope = 'none'; Measure = 'none'; Finding = '' }
        @{ Case = 'no vault found by the facts: unavailable(no-vaults-found)'; Setup = @{ FactsState = 'unavailable'; FactsReason = 'no-vaults-found' }
            State = 'unavailable'; Reason = 'no-vaults-found'; Scope = 'none'; Measure = 'none'; Finding = '' }
        @{ Case = 'facts that say complete and list no vault: unavailable(no-vaults-found)'; Setup = @{ Vault = @() }
            State = 'unavailable'; Reason = 'no-vaults-found'; Scope = 'none'; Measure = 'none'; Finding = '' }
        @{ Case = 'a vault scope that was cut (partial vault-limit): partial(vault-limit)'; Setup = @{ History = $drilledAndFailed; FactsState = 'partial'; FactsReason = 'vault-limit' }
            State = 'partial'; Reason = 'vault-limit'; Scope = '4/4/0'; Measure = 'none'; Finding = 'item2:last-drill-failed,item3:never-drilled,item4:unprotected' }
        @{ Case = 'a vault scope that was partial for rbac: partial(rbac)'; Setup = @{ History = $drilledAndFailed; FactsState = 'partial'; FactsReason = 'rbac' }
            State = 'partial'; Reason = 'rbac'; Scope = '4/4/0'; Measure = 'none'; Finding = 'item2:last-drill-failed,item3:never-drilled,item4:unprotected' }
        @{ Case = 'a vault scope that was partial for a reason that Get-VaultFacts does not write (region): partial(engine-error), never a limit'; Setup = @{ History = $drilledAndFailed; FactsState = 'partial'; FactsReason = 'region' }
            State = 'partial'; Reason = 'engine-error'; Scope = '4/4/0'; Measure = 'none'; Finding = 'item2:last-drill-failed,item3:never-drilled,item4:unprotected' }
        @{ Case = 'a failed Backup job of vm-a adds backup-failing for item1'; Setup = @{ History = $drilledAndFailed; Job = @(@{ Vault = 'rsv-a'; Name = 'vm-a' }) }
            State = 'complete'; Reason = ''; Scope = '4/4/0'; Measure = '3/1'; Finding = 'item1:backup-failing,item2:last-drill-failed,item3:never-drilled,item4:unprotected' }
        @{ Case = 'maxFindings of 2 keeps the two most severe and counts the third in skipped; the measurements are not limited'; Setup = @{ History = $drilledAndFailed; Option = @{ maxFindings = 2 } }
            State = 'complete'; Reason = ''; Scope = '4/4/1'; Measure = '3/1'; Finding = 'item2:last-drill-failed,item3:never-drilled' }
        @{ Case = 'the weekly schedule of the manifest makes a drill of 10 days ago overdue, and a low finding comes after a medium one'; Setup = @{ History = $weeklyHistory; Schedule = 'weekly' }
            State = 'complete'; Reason = ''; Scope = '4/4/0'; Measure = '3/0'; Finding = 'item4:unprotected,item1:overdue' }
        @{ Case = 'maxDrillAgeDays of 5 does the same when the manifest has no schedule'; Setup = @{ History = $weeklyHistory; Option = @{ maxDrillAgeDays = 5 } }
            State = 'complete'; Reason = ''; Scope = '4/4/0'; Measure = '3/0'; Finding = 'item4:unprotected,item1:overdue' }
        @{ Case = 'the monthly schedule of the manifest wins over maxDrillAgeDays of 5'; Setup = @{ History = $weeklyHistory; Schedule = 'monthly'; Option = @{ maxDrillAgeDays = 5 } }
            State = 'complete'; Reason = ''; Scope = '4/4/0'; Measure = '3/0'; Finding = 'item4:unprotected' }
        @{ Case = 'allowNameMatch: a drill that names the VM in another subscription is the drill of item3'; Setup = @{ History = $otherSourceHistory; Option = @{ allowNameMatch = $true } }
            State = 'complete'; Reason = ''; Scope = '4/4/0'; Measure = '3/2'; Finding = 'item1:never-drilled,item2:never-drilled,item4:unprotected' }
        @{ Case = 'without allowNameMatch the same record drills nothing'; Setup = @{ History = $otherSourceHistory }
            State = 'complete'; Reason = ''; Scope = '4/4/0'; Measure = '3/3'; Finding = $standing }
        @{ Case = 'no item at all with a readable history: complete with zero counts and no finding'; Setup = @{ History = $drilledAndFailed; Item = @() }
            State = 'complete'; Reason = ''; Scope = '0/0/0'; Measure = '0/0'; Finding = '' }
        # The provider: backupProvider, else the deprecated backupPartner read as partner:<id> (the other posture modules read it so); anything but exactly azure-backup is another provider.
        @{ Case = 'the deprecated backupPartner alone names another backup partner: not-applicable(provider-not-azure-backup)'; Setup = @{ Partner = 'litware-backup' }
            State = 'not-applicable'; Reason = 'provider-not-azure-backup'; Scope = 'none'; Measure = 'none'; Finding = '' }
        @{ Case = 'azure-backup with a backupPartner member beside it: backupProvider decides and the module runs'; Setup = @{ History = $drilledAndFailed; Provider = 'azure-backup'; Partner = 'litware-backup' }
            State = 'complete'; Reason = ''; Scope = '4/4/0'; Measure = '3/1'; Finding = 'item2:last-drill-failed,item3:never-drilled,item4:unprotected' }
        @{ Case = 'a provider in another letter case (Azure-Backup) is another provider'; Setup = @{ Provider = 'Azure-Backup' }
            State = 'not-applicable'; Reason = 'provider-not-azure-backup'; Scope = 'none'; Measure = 'none'; Finding = '' }
        @{ Case = 'a provider that is only a space is not azure-backup'; Setup = @{ Provider = ' ' }
            State = 'not-applicable'; Reason = 'provider-not-azure-backup'; Scope = 'none'; Measure = 'none'; Finding = '' }
        @{ Case = 'an empty backupProvider names no provider: the module runs'; Setup = @{ History = $drilledAndFailed; Provider = '' }
            State = 'complete'; Reason = ''; Scope = '4/4/0'; Measure = '3/1'; Finding = 'item2:last-drill-failed,item3:never-drilled,item4:unprotected' }
        @{ Case = 'an empty backupProvider with a backupPartner: the partner names the provider'; Setup = @{ Provider = ''; Partner = 'litware-backup' }
            State = 'not-applicable'; Reason = 'provider-not-azure-backup'; Scope = 'none'; Measure = 'none'; Finding = '' }
        @{ Case = 'an empty backupPartner names no partner: the module runs'; Setup = @{ History = $drilledAndFailed; Partner = '' }
            State = 'complete'; Reason = ''; Scope = '4/4/0'; Measure = '3/1'; Finding = 'item2:last-drill-failed,item3:never-drilled,item4:unprotected' }
        @{ Case = 'a backupProvider that is not text names no provider, and the backupPartner then does'; Setup = @{ Provider = 5; Partner = 'litware-backup' }
            State = 'not-applicable'; Reason = 'provider-not-azure-backup'; Scope = 'none'; Measure = 'none'; Finding = '' }
        @{ Case = 'a backupPartner that is not text names no partner: the module runs'; Setup = @{ History = $drilledAndFailed; Partner = 5 }
            State = 'complete'; Reason = ''; Scope = '4/4/0'; Measure = '3/1'; Finding = 'item2:last-drill-failed,item3:never-drilled,item4:unprotected' }
        @{ Case = 'a backupProvider that is not text names no provider: the module runs'; Setup = @{ History = $drilledAndFailed; Provider = 5 }
            State = 'complete'; Reason = ''; Scope = '4/4/0'; Measure = '3/1'; Finding = 'item2:last-drill-failed,item3:never-drilled,item4:unprotected' }
        @{ Case = 'a partner whose id is azure-backup is still a partner (partner:azure-backup), not Azure Backup'; Setup = @{ Partner = 'azure-backup' }
            State = 'not-applicable'; Reason = 'provider-not-azure-backup'; Scope = 'none'; Measure = 'none'; Finding = '' }
        # A flag is read as a boolean: a text or a number that reads as true in PowerShell is no flag, and the name match stays off (the safe direction: it never drills an item).
        foreach ($value in @('true', 'True', 'TRUE', 1, 'yes', 'on')) {
            @{ Case = "allowNameMatch given as the $($value.GetType().Name) '$value' is no boolean: the name match stays off and the same record drills nothing"; Setup = @{ History = $otherSourceHistory; Option = @{ allowNameMatch = $value } }
                State = 'complete'; Reason = ''; Scope = '4/4/0'; Measure = '3/3'; Finding = $standing }
        }
        @{ Case = 'allowNameMatch false: the same record drills nothing'; Setup = @{ History = $otherSourceHistory; Option = @{ allowNameMatch = $false } }
            State = 'complete'; Reason = ''; Scope = '4/4/0'; Measure = '3/3'; Finding = $standing }
        # The job words: the query selects Failed and Backup without regard to case, and only the documented spellings are read; a row in another letter case is a word that this module does not know.
        @{ Case = 'a failed Backup job whose status is written failed is an unknown word: partial(engine-error) and no backup-failing finding'; Setup = @{ History = $drilledAndFailed; Job = @(@{ Vault = 'rsv-a'; Name = 'vm-a'; Status = 'failed' }) }
            State = 'partial'; Reason = 'engine-error'; Scope = '4/4/0'; Measure = 'none'; Finding = 'item2:last-drill-failed,item3:never-drilled,item4:unprotected' }
        @{ Case = 'a job whose status is written FAILED is an unknown word as well'; Setup = @{ History = $drilledAndFailed; Job = @(@{ Vault = 'rsv-a'; Name = 'vm-a'; Status = 'FAILED' }) }
            State = 'partial'; Reason = 'engine-error'; Scope = '4/4/0'; Measure = 'none'; Finding = 'item2:last-drill-failed,item3:never-drilled,item4:unprotected' }
        @{ Case = 'a job whose operation is written backup is an unknown word'; Setup = @{ History = $drilledAndFailed; Job = @(@{ Vault = 'rsv-a'; Name = 'vm-a'; Operation = 'backup' }) }
            State = 'partial'; Reason = 'engine-error'; Scope = '4/4/0'; Measure = 'none'; Finding = 'item2:last-drill-failed,item3:never-drilled,item4:unprotected' }
        @{ Case = 'a job whose operation is written BACKUP is an unknown word'; Setup = @{ History = $drilledAndFailed; Job = @(@{ Vault = 'rsv-a'; Name = 'vm-a'; Operation = 'BACKUP' }) }
            State = 'partial'; Reason = 'engine-error'; Scope = '4/4/0'; Measure = 'none'; Finding = 'item2:last-drill-failed,item3:never-drilled,item4:unprotected' }
        @{ Case = 'a completed job is no failure and no unknown word: the result stays complete'; Setup = @{ History = $drilledAndFailed; Job = @(@{ Vault = 'rsv-a'; Name = 'vm-a'; Status = 'Completed' }) }
            State = 'complete'; Reason = ''; Scope = '4/4/0'; Measure = '3/1'; Finding = 'item2:last-drill-failed,item3:never-drilled,item4:unprotected' }
        # One order of reasons: timeout, rbac, engine-error, customer-config, vault-limit. The vault scope, the end of the read and an unknown word each give a reason; the first of them is the result's.
        @{ Case = 'a vault scope partial for rbac and an item read that stopped at a limit: rbac comes before vault-limit'; Setup = @{ History = $drilledAndFailed; FactsState = 'partial'; FactsReason = 'rbac'; GraphTruncated = $true }
            State = 'partial'; Reason = 'rbac'; Scope = '4/4/0'; Measure = 'none'; Finding = 'item2:last-drill-failed,item3:never-drilled,item4:unprotected' }
        @{ Case = 'a vault scope partial for timeout and an item read that stopped at a limit: timeout comes before vault-limit'; Setup = @{ History = $drilledAndFailed; FactsState = 'partial'; FactsReason = 'timeout'; GraphTruncated = $true }
            State = 'partial'; Reason = 'timeout'; Scope = '4/4/0'; Measure = 'none'; Finding = 'item2:last-drill-failed,item3:never-drilled,item4:unprotected' }
        @{ Case = 'a vault scope partial for engine-error and an item read that stopped at a limit: engine-error comes before vault-limit'; Setup = @{ History = $drilledAndFailed; FactsState = 'partial'; FactsReason = 'engine-error'; GraphTruncated = $true }
            State = 'partial'; Reason = 'engine-error'; Scope = '4/4/0'; Measure = 'none'; Finding = 'item2:last-drill-failed,item3:never-drilled,item4:unprotected' }
        @{ Case = 'a vault scope cut at the vault limit and an item read that stopped at a limit: vault-limit'; Setup = @{ History = $drilledAndFailed; FactsState = 'partial'; FactsReason = 'vault-limit'; GraphTruncated = $true }
            State = 'partial'; Reason = 'vault-limit'; Scope = '4/4/0'; Measure = 'none'; Finding = 'item2:last-drill-failed,item3:never-drilled,item4:unprotected' }
        @{ Case = 'an unknown job word and an item read that stopped at a limit: engine-error comes before vault-limit'; Setup = @{ History = $drilledAndFailed; GraphTruncated = $true; Job = @(@{ Vault = 'rsv-a'; Name = 'vm-a'; Status = 'failed' }) }
            State = 'partial'; Reason = 'engine-error'; Scope = '4/4/0'; Measure = 'none'; Finding = 'item2:last-drill-failed,item3:never-drilled,item4:unprotected' }
        @{ Case = 'an unknown job word and a vault scope partial for rbac: rbac comes before engine-error'; Setup = @{ History = $drilledAndFailed; FactsState = 'partial'; FactsReason = 'rbac'; Job = @(@{ Vault = 'rsv-a'; Name = 'vm-a'; Status = 'failed' }) }
            State = 'partial'; Reason = 'rbac'; Scope = '4/4/0'; Measure = 'none'; Finding = 'item2:last-drill-failed,item3:never-drilled,item4:unprotected' }
        @{ Case = 'an unknown job word and a vault scope cut at the vault limit: engine-error comes before vault-limit'; Setup = @{ History = $drilledAndFailed; FactsState = 'partial'; FactsReason = 'vault-limit'; Job = @(@{ Vault = 'rsv-a'; Name = 'vm-a'; Status = 'failed' }) }
            State = 'partial'; Reason = 'engine-error'; Scope = '4/4/0'; Measure = 'none'; Finding = 'item2:last-drill-failed,item3:never-drilled,item4:unprotected' }
        @{ Case = 'the deadline had passed when the items were read: partial(timeout), and nothing was read'; Setup = @{ History = $drilledAndFailed; DeadlinePast = $true }
            State = 'partial'; Reason = 'timeout'; Scope = '0/0/0'; Measure = 'none'; Finding = '' }
        @{ Case = 'the deadline had passed and the vault scope was partial for rbac: timeout comes before rbac'; Setup = @{ History = $drilledAndFailed; DeadlinePast = $true; FactsState = 'partial'; FactsReason = 'rbac' }
            State = 'partial'; Reason = 'timeout'; Scope = '0/0/0'; Measure = 'none'; Finding = '' }
    )
}

BeforeDiscovery {
    # What Get-VaultFacts writes in the coverage of its answer (VaultFacts.psm1): the state complete, partial or unavailable, and a reason for the two that are not complete. A partial one is
    # timeout, rbac, engine-error or vault-limit; an unavailable one is rbac, timeout, engine-error or no-vaults-found. Any other state, and any other reason (another letter case, an empty
    # text, a missing member, a word of the other state included), is Unknown: an unknown state means that the vault scope was not read (unavailable(engine-error)), an unknown
    # reason is an error of the read and not a limit (engine-error).
    $partialWord = @('timeout', 'rbac', 'engine-error', 'vault-limit')
    $unavailableWord = @('rbac', 'timeout', 'engine-error', 'no-vaults-found')
    $script:FactsCoverageCase = @(
        foreach ($word in $partialWord) { @{ Case = "a partial coverage with the reason $word keeps it"; Coverage = @{ state = 'partial'; reason = $word }; State = 'partial'; Reason = $word } }
        foreach ($word in $unavailableWord) { @{ Case = "an unavailable coverage with the reason $word keeps it"; Coverage = @{ state = 'unavailable'; reason = $word }; State = 'unavailable'; Reason = $word } }
        foreach ($coverageState in @('partial', 'unavailable')) {
            $known = if ($coverageState -ceq 'partial') { $partialWord } else { $unavailableWord }
            foreach ($word in $known) {
                foreach ($written in @($word.ToUpperInvariant(), ($word.Substring(0, 1).ToUpperInvariant() + $word.Substring(1)))) {
                    @{ Case = "a $coverageState coverage with the reason written '$written' is not the reason $word : engine-error"; Coverage = @{ state = $coverageState; reason = $written }; State = $coverageState; Reason = 'engine-error' }
                }
            }
            @{ Case = "a $coverageState coverage with a reason that Get-VaultFacts does not write (region) is engine-error"; Coverage = @{ state = $coverageState; reason = 'region' }; State = $coverageState; Reason = 'engine-error' }
            @{ Case = "a $coverageState coverage with the reason customer-config, which Get-VaultFacts never writes, is engine-error"; Coverage = @{ state = $coverageState; reason = 'customer-config' }; State = $coverageState; Reason = 'engine-error' }
            @{ Case = "a $coverageState coverage with an empty reason is engine-error"; Coverage = @{ state = $coverageState; reason = '' }; State = $coverageState; Reason = 'engine-error' }
            @{ Case = "a $coverageState coverage with no reason member is engine-error"; Coverage = @{ state = $coverageState }; State = $coverageState; Reason = 'engine-error' }
            @{ Case = "a $coverageState coverage whose reason is a number is engine-error"; Coverage = @{ state = $coverageState; reason = 5 }; State = $coverageState; Reason = 'engine-error' }
        }
        @{ Case = 'a partial coverage with the reason of an unavailable one (no-vaults-found) is engine-error'; Coverage = @{ state = 'partial'; reason = 'no-vaults-found' }; State = 'partial'; Reason = 'engine-error' }
        @{ Case = 'an unavailable coverage with the reason of a partial one (vault-limit) is engine-error'; Coverage = @{ state = 'unavailable'; reason = 'vault-limit' }; State = 'unavailable'; Reason = 'engine-error' }
        foreach ($stateWord in @('COMPLETE', 'Complete', 'PARTIAL', 'Partial', 'UNAVAILABLE', 'Unavailable', 'bogus', 'not-applicable', 'skipped', '')) {
            @{ Case = "a coverage state written '$stateWord' is none of the three that Get-VaultFacts writes: unavailable(engine-error), the reason that it carries is not used"; Coverage = @{ state = $stateWord; reason = 'rbac' }; State = 'unavailable'; Reason = 'engine-error' }
        }
        @{ Case = 'a coverage with no state member is unknown: unavailable(engine-error)'; Coverage = @{ reason = 'rbac' }; State = 'unavailable'; Reason = 'engine-error' }
        @{ Case = 'a coverage whose state is a number is unknown: unavailable(engine-error)'; Coverage = @{ state = 1; reason = 'rbac' }; State = 'unavailable'; Reason = 'engine-error' }
        @{ Case = 'a coverage state that is no text but reads as complete when it is written out (a StringBuilder) is unknown: unavailable(engine-error)'; Coverage = @{ state = [System.Text.StringBuilder]::new('complete') }; State = 'unavailable'; Reason = 'engine-error' }
        @{ Case = 'a partial coverage whose reason is no text but reads as rbac when it is written out is engine-error'; Coverage = @{ state = 'partial'; reason = [System.Text.StringBuilder]::new('rbac') }; State = 'partial'; Reason = 'engine-error' }
        @{ Case = 'facts with no coverage member at all are unknown: unavailable(engine-error)'; Coverage = 'omit'; State = 'unavailable'; Reason = 'engine-error' }
        @{ Case = 'a complete coverage that carries a reason: the reason is not used and the result is complete'; Coverage = @{ state = 'complete'; reason = 'rbac' }; State = 'complete'; Reason = '' }
    )
}

Describe 'recoverability-inventory.ps1: the entrypoint around the library, run against a fake az and test doubles' {

    BeforeAll {
        $script:ScriptPath = Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'stage-modules' 'protect' 'recoverability-inventory.ps1'
        $script:LibRoot = Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'lib'
        $script:ModulesBefore = @(Get-Module -All | ForEach-Object { $_.Name })
        Import-Module (Join-Path $script:LibRoot 'StageModule.Common.psm1')
        $script:GraphRsvType = 'microsoft.recoveryservices/vaults/backupfabrics/protectioncontainers/protecteditems'
        $script:GraphJobType = 'microsoft.recoveryservices/vaults/backupjobs'
        $script:CheckPrefix = 'recoverability-inventory.'
        # The title of a finding is the title of its check in the shipped baseline (PIF-3): the expected texts are read from that file, so that no copy of them can go stale here.
        $script:BaselinePath = Join-Path $script:RepoRoot 'src' 'manifests' 'catalog' 'posture-baselines' 'forge-protection-baseline.json'
        $script:BaselineTree = [System.IO.File]::ReadAllText($script:BaselinePath) | ConvertFrom-Json
        $script:IssueTitle = @{}
        foreach ($kind in @('unprotected', 'backup-failing', 'never-drilled', 'overdue', 'last-drill-failed')) { $script:IssueTitle[$kind] = [string]$script:BaselineTree.checks.PSObject.Properties[($script:CheckPrefix + $kind)].Value.title }
        $script:RefToLabel = @{}
        foreach ($label in $script:ItemLabel.Keys) { $script:RefToLabel[$script:ItemLabel[$label].id] = $label }

        # The doubles are global functions, as the stubs of tests/protection-posture/_common.ps1 are, and are given back in AfterAll: a function of the same name that existed before is put back.
        $script:DoubleName = @('az', 'Get-VaultFacts', 'Read-PostureBaseline', 'New-PostureFinding', 'Resolve-PostureOverride')
        $script:SavedFunction = @{}
        foreach ($name in $script:DoubleName) {
            $existing = @(Get-Command -Name $name -CommandType Function -ErrorAction SilentlyContinue) | Select-Object -First 1
            if ($null -ne $existing) { $script:SavedFunction[$name] = $existing.ScriptBlock }
        }
        $double = @{}
        $double['az'] = @'
$arguments = @($args | ForEach-Object { "$_" })
$call = [pscustomobject]@{ Method = ''; Url = ''; Resource = ''; Body = '' }
for ($index = 0; $index -lt $arguments.Count; $index++) {
    if ($arguments[$index] -ceq '--method') { $call.Method = $arguments[$index + 1] }
    elseif ($arguments[$index] -ceq '--url') { $call.Url = $arguments[$index + 1] }
    elseif ($arguments[$index] -ceq '--resource') { $call.Resource = $arguments[$index + 1] }
    elseif ($arguments[$index] -ceq '--body') { $call.Body = [System.IO.File]::ReadAllText($arguments[$index + 1].Substring(1)) }
}
$global:RiTest.Call.Add($call)
$answer = & $global:RiTest.Az $call
$global:LASTEXITCODE = [int]$answer.Exit
$answer.Text
'@
        $double['Get-VaultFacts'] = @'
[CmdletBinding()]
param([Parameter(Mandatory)][pscustomobject]$Context, [hashtable]$Options = @{})
$global:RiTest.FactsCall++
$cfg = $global:RiTest
$answer = [ordered]@{ vaults = @($cfg.Vault | ForEach-Object { [pscustomobject]@{ id = $_; name = 'vault'; type = 'Microsoft.RecoveryServices/vaults'; location = 'westus3'; subscriptionId = ''; facts = [pscustomobject]@{}; readErrors = @() } }) }
if ($cfg.FactsCoverage -is [pscustomobject]) { $answer['coverage'] = $cfg.FactsCoverage }
elseif ($cfg.FactsCoverage -cne 'omit') { $answer['coverage'] = [pscustomobject]@{ state = $cfg.FactsState; reason = $cfg.FactsReason } }
[pscustomobject]$answer
'@
        $double['Read-PostureBaseline'] = @'
[CmdletBinding()]
param([Parameter(Mandatory)][string]$Path)
$global:RiTest.BaselineCall++
if ($global:RiTest.BaselineFails) { throw 'the baseline is not valid' }
# What the real reader returns for the shipped baseline: id, version and the checks by id with severity, title and remediation (read here without the validation).
$tree = [System.IO.File]::ReadAllText($Path) | ConvertFrom-Json
$checks = [ordered]@{}
if (-not $global:RiTest.BaselineNoChecks) { foreach ($property in $tree.checks.PSObject.Properties) { $checks[$property.Name] = [pscustomobject]@{ severity = [string]$property.Value.severity; title = [string]$property.Value.title; remediation = [string]$property.Value.remediation } } }
[pscustomobject]@{ id = [string]$tree.id; version = [string]$tree.version; checks = $checks }
'@
        $double['New-PostureFinding'] = @'
[CmdletBinding()]
param([Parameter(Mandatory)][string]$Check, [Parameter(Mandatory)][pscustomobject]$Vault, [Parameter(Mandatory)][pscustomobject]$Baseline, [switch]$Preview, [string]$Detail)
$global:RiTest.FindingCall.Add([pscustomobject]@{ Check = $Check; VaultId = $Vault.id; VaultName = $Vault.name; Detail = $PSBoundParameters.ContainsKey('Detail'); Preview = $Preview.IsPresent })
$severity = if ($Check -ceq 'recoverability-inventory.overdue') { 'low' } else { 'medium' }
$built = [ordered]@{ id = $Check; severity = $severity; category = 'posture'; title = ('named ' + $Vault.name); remediation = 'Read the Azure Backup documentation.' }
if ($global:RiTest.HostileFinding) { $built['title'] = 'SECRETNAME is not protected'; $built['vaultName'] = 'SECRETNAME' }
[pscustomobject]$built
'@
        $double['Resolve-PostureOverride'] = @'
[CmdletBinding()]
param([Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Findings, [Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Overrides, [datetime]$NowUtc)
$global:RiTest.OverrideCall.Add([pscustomobject]@{ Findings = @($Findings).Count; Overrides = @($Overrides).Count })
$applied = [System.Collections.Generic.List[object]]::new()
$out = foreach ($finding in $Findings) {
    $match = @($Overrides | Where-Object { $_.checkId -ceq $finding.id -and $_.vaultId -ceq '*' })
    if ($match.Count -gt 0) {
        $applied.Add($match[0])
        $copy = [ordered]@{}
        foreach ($property in $finding.PSObject.Properties) { $copy[$property.Name] = $property.Value }
        $copy['severity'] = 'info'
        [pscustomobject]$copy
    }
    else { $finding }
}
[pscustomobject]@{ findings = @($out); applied = $applied.ToArray(); rejected = @() }
'@
        foreach ($name in $script:DoubleName) { Set-Item -LiteralPath "Function:\global:$name" -Value ([scriptblock]::Create($double[$name])) }
        $script:DoubleSource = $double

        function Get-GraphRow {
            param([Parameter(Mandatory)][string]$Label)
            $item = $script:ItemLabel[$Label]
            $properties = [ordered]@{ friendlyName = $item.friendlyName; currentProtectionState = $item.state }
            if ($null -ne $item.sourceResourceId) { $properties['sourceResourceId'] = $item.sourceResourceId }
            [ordered]@{ id = $item.id; name = 'name'; type = $script:GraphRsvType; location = 'westus3'; properties = $properties }
        }
        function Get-JobGraphRow {
            param([string]$Vault = 'rsv-a', [string]$Name = 'vm-a', [string]$Status = 'Failed', [string]$Operation = 'Backup')
            [ordered]@{ id = (Get-VaultResourceId -Name $Vault) + '/backupJobs/33333333-3333-3333-3333-333333333333'; name = '33333333-3333-3333-3333-333333333333'; type = $script:GraphJobType; location = 'westus3'; properties = [ordered]@{ entityFriendlyName = $Name; status = $Status; operation = $Operation } }
        }
        function Get-HistoryFileText {
            param([Parameter(Mandatory)][object[]]$Spec, [Parameter(Mandatory)][datetime]$Now)
            $records = foreach ($entry in $Spec) {
                $restored = foreach ($target in @($entry.Restored)) {
                    if ($null -ne $target.PSObject.Properties['Item'] -or ($target -is [hashtable] -and $target.ContainsKey('Item'))) { @{ protectedItemId = $script:ItemLabel[$target.Item].id } }
                    else { @{ sourceResourceId = (Get-SourceResourceId -Vm $target.Source -Prefix $(if ($target.ContainsKey('Other') -and $target.Other) { $script:OtherSub } else { $script:Sub })) } }
                }
                [ordered]@{ runId = ('val-' + [guid]::NewGuid().ToString('N').Substring(0, 12)); completedAt = $Now.AddDays(-$entry.Age).ToString("yyyy-MM-dd'T'HH:mm:ss'Z'", [cultureinfo]::InvariantCulture); outcome = $entry.Outcome; cellId = 'cell-example-dt-westus-001'; restored = @($restored) }
            }
            ConvertTo-Json -InputObject @($records) -Depth 8
        }
        $script:WorkspaceId = $script:Sub + '/resourceGroups/rg-example/providers/Microsoft.OperationalInsights/workspaces/ws-example'

        # The answers to the Resource Graph queries that the REAL Get-VaultFacts sends: the fixtures of reader/vault-api, bound to the vault rsv-a of these tests.
        function Get-RealFixtureText {
            param([Parameter(Mandatory)][string]$Name)
            $text = [System.IO.File]::ReadAllText((Join-Path $script:RepoRoot 'tests' 'protection-posture' 'fixtures' 'reader' 'vault-api' $Name))
            $text.Replace('<guid-1>', '00000000-0000-0000-0000-000000000000').Replace('<name-1>', 'rg-example').Replace('<name-2>', 'rsv-a')
        }
        function Get-RealVaultAnswer {
            param([int]$Count = 1, [switch]$None)
            $first = (Get-RealFixtureText -Name 'vaults.json' | ConvertFrom-Json -Depth 30).data[0]
            $rows = [System.Collections.Generic.List[object]]::new()
            if (-not $None) {
                $rows.Add($first)
                for ($number = 1; $number -lt $Count; $number++) {
                    $copy = $first | ConvertTo-Json -Depth 30 | ConvertFrom-Json -Depth 30
                    $name = 'rsv-v{0:d2}' -f $number
                    $copy.id = $copy.id.Replace('/vaults/rsv-a', "/vaults/$name")
                    $copy.name = $name
                    $rows.Add($copy)
                }
            }
            ConvertTo-Json -InputObject ([ordered]@{ count = $rows.Count; data = $rows.ToArray(); facets = @(); resultTruncated = 'false'; totalRecords = $rows.Count }) -Depth 30 -Compress
        }
        function Get-RealPolicyAnswer { Get-RealFixtureText -Name 'policies.json' }

        function Invoke-InventoryScenario {
            param([hashtable]$Setup = @{}, [switch]$Preflight, [switch]$DryRun)
            $now = [datetime]::UtcNow
            $cfg = @{
                Item = @('item1', 'item2', 'item3', 'item4'); Job = @(); ExtraRow = @(); Vault = @(Get-VaultResourceId); VaultCase = ''
                FactsState = 'complete'; FactsReason = ''; FactsCoverage = $null; BaselineFails = $false; BaselineNoChecks = $false; HostileFinding = $false
                RealFacts = $false; RealVaultCount = 1; RealNoVault = $false; ProxyMode = 'ok'
                GraphMode = 'ok'; GraphTruncated = $false; GraphPageSize = 0; DeadlinePast = $false
                LogMode = 'none'; LogRow = @(); History = $null; HistoryFile = ''; Workspace = $false
                Provider = ''; Partner = ''; Schedule = ''; Option = @{}; Artifacts = $true; Overrides = $null
            }
            foreach ($key in $Setup.Keys) { $cfg[$key] = $Setup[$key] }
            if ($cfg.VaultCase -ceq 'upper') { $cfg.Vault = @($cfg.Vault | ForEach-Object { $_.ToUpperInvariant() }) }

            $rows = @($cfg.Item | ForEach-Object { Get-GraphRow -Label $_ }) + @($cfg.Job | ForEach-Object { Get-JobGraphRow -Vault $_.Vault -Name $_.Name -Status $(if ($_.ContainsKey('Status')) { $_.Status } else { 'Failed' }) -Operation $(if ($_.ContainsKey('Operation')) { $_.Operation } else { 'Backup' }) }) + @($cfg.ExtraRow)
            $pages = [System.Collections.Generic.List[object]]::new()
            if ($cfg.GraphPageSize -gt 0) { for ($start = 0; $start -lt $rows.Count; $start += $cfg.GraphPageSize) { $pages.Add(@($rows[$start..([Math]::Min($start + $cfg.GraphPageSize, $rows.Count) - 1)])) } }
            else { $pages.Add($rows) }
            $logColumns = @('TimeGenerated', 'ValidationId', 'CellId', 'OverallResult', 'ValidationSchedule')
            $logRows = @($cfg.LogRow | ForEach-Object { , @($now.AddDays(-$_.Age).ToString("yyyy-MM-dd'T'HH:mm:ss'Z'", [cultureinfo]::InvariantCulture), ('val-' + [guid]::NewGuid().ToString('N').Substring(0, 12)), 'cell-example-dt-westus-001', $_.Result, 'monthly') })

            $handler = {
                param($call)
                $state = Get-Variable -Name RiTest -Scope Global -ValueOnly
                if ($call.Url -like '*/providers/Microsoft.ResourceGraph/resources*') {
                    if ($state.GraphMode -ceq 'denied') { return @{ Exit = 1; Text = 'ERROR: 403 Forbidden({"error":{"code":"AuthorizationFailed"}})' } }
                    if ($state.GraphMode -ceq 'boom') { return @{ Exit = 1; Text = 'ERROR: 500 Internal Server Error({"error":{"code":"InternalServerError"}})' } }
                    $body = $call.Body | ConvertFrom-Json
                    if ($state.RealFacts) {
                        if ([string]$body.query -cmatch '^\s*resources\b') { return @{ Exit = 0; Text = $state.RealVaultAnswer } }
                        if ([string]$body.query -cmatch 'backuppolicies') { return @{ Exit = 0; Text = $state.RealPolicyAnswer } }
                    }
                    $skipMember = $body.options.PSObject.Properties['$skipToken']
                    $page = if ($null -ne $skipMember) { [int]$skipMember.Value } else { 0 }
                    $data = @($state.GraphPage[$page])
                    $answer = [ordered]@{ count = $data.Count; data = $data; facets = @(); resultTruncated = $(if ($state.GraphTruncated) { 'true' } else { 'false' }); totalRecords = $data.Count }
                    if ($page + 1 -lt $state.GraphPage.Count) { $answer['$skipToken'] = [string]($page + 1) }
                    return @{ Exit = 0; Text = (ConvertTo-Json -InputObject $answer -Depth 12 -Compress) }
                }
                if ($state.RealFacts -and $call.Method -ceq 'get' -and $call.Url -like '*backupResourceGuardProxies*') {
                    if ($state.ProxyMode -ceq 'denied') { return @{ Exit = 1; Text = 'ERROR: 403 Forbidden({"error":{"code":"AuthorizationFailed"}})' } }
                    return @{ Exit = 0; Text = '{"value":[]}' }
                }
                if ($call.Method -ceq 'get' -and $call.Url -like '*/providers/Microsoft.OperationalInsights/workspaces/*') {
                    return @{ Exit = 0; Text = '{"properties":{"customerId":"22222222-2222-2222-2222-222222222222"}}' }
                }
                if ($call.Url -like 'https://api.loganalytics.io/v1/workspaces/*/query') {
                    switch ($state.LogMode) {
                        'denied' { return @{ Exit = 1; Text = 'ERROR: 403 Forbidden({"error":{"code":"InsufficientAccessError"}})' } }
                        'boom' { return @{ Exit = 1; Text = 'ERROR: 500 Internal Server Error({"error":{"code":"InternalServerError"}})' } }
                        'missing' { return @{ Exit = 1; Text = 'ERROR: 400 Bad Request({"error":{"code":"BadArgumentError","innererror":{"code":"SEM0100"}}})' } }
                    }
                    $table = [ordered]@{ name = 'PrimaryResult'; columns = @($state.LogColumn | ForEach-Object { [ordered]@{ name = $_; type = 'string' } }); rows = @($state.LogRowValue) }
                    $answer = [ordered]@{ tables = @($table) }
                    if ($state.LogMode -ceq 'partial') { $answer['error'] = [ordered]@{ code = 'PartialError' } }
                    return @{ Exit = 0; Text = (ConvertTo-Json -InputObject $answer -Depth 12 -Compress) }
                }
                @{ Exit = 1; Text = 'ERROR: 404 Not Found' }
            }
            Set-Variable -Name RiTest -Scope Global -Value @{
                Call = [System.Collections.Generic.List[object]]::new(); FindingCall = [System.Collections.Generic.List[object]]::new(); OverrideCall = [System.Collections.Generic.List[object]]::new()
                FactsCall = 0; BaselineCall = 0; Az = $handler; GraphPage = $pages.ToArray(); LogColumn = $logColumns; LogRowValue = $logRows
                Vault = $cfg.Vault; FactsState = $cfg.FactsState; FactsReason = $cfg.FactsReason; FactsCoverage = $cfg.FactsCoverage; BaselineFails = $cfg.BaselineFails; BaselineNoChecks = $cfg.BaselineNoChecks; HostileFinding = $cfg.HostileFinding
                RealFacts = $cfg.RealFacts; ProxyMode = $cfg.ProxyMode; RealVaultAnswer = $(if ($cfg.RealFacts) { Get-RealVaultAnswer -Count $cfg.RealVaultCount -None:$cfg.RealNoVault } else { '' }); RealPolicyAnswer = $(if ($cfg.RealFacts) { Get-RealPolicyAnswer } else { '' })
                GraphMode = $cfg.GraphMode; GraphTruncated = $cfg.GraphTruncated; LogMode = $cfg.LogMode
            }

            $artifactsDir = Join-Path $TestDrive ('artifacts-' + [guid]::NewGuid().ToString('N'))
            $context = [ordered]@{ RunId = ('run-' + [guid]::NewGuid().ToString('N').Substring(0, 12)); Stage = 'protect'; SubscriptionId = '00000000-0000-0000-0000-000000000000'; DeadlineUtc = $(if ($cfg.DeadlinePast) { $now.AddMinutes(-1) } else { $now.AddMinutes(10) }) }
            if ($cfg.Artifacts) { $context['ArtifactsDir'] = $artifactsDir }
            if ($cfg.Workspace) { $context['WorkspaceResourceId'] = $script:WorkspaceId }
            $source = @{}
            if ($Setup.ContainsKey('Provider')) { $source['backupProvider'] = $cfg.Provider }
            if ($Setup.ContainsKey('Partner')) { $source['backupPartner'] = $cfg.Partner }
            $validation = @{}
            if ($cfg.Schedule.Length -gt 0) { $validation['schedule'] = $cfg.Schedule }
            $context['Manifest'] = @{ spec = @{ source = $source; validation = $validation } }
            $options = @{}
            foreach ($key in $cfg.Option.Keys) { $options[$key] = $cfg.Option[$key] }
            if ($null -ne $cfg.Overrides) { $options['overrides'] = $cfg.Overrides }
            if ($cfg.HistoryFile -ceq 'missing') { $options['drillHistoryPath'] = Join-Path $TestDrive 'no-such-history.json' }
            elseif ($cfg.HistoryFile -ceq 'invalid') { $options['drillHistoryPath'] = Join-Path $script:FixtureRoot 'history' 'impossible-date.json' }
            elseif ($null -ne $cfg.History) {
                $path = Join-Path $TestDrive ('history-' + [guid]::NewGuid().ToString('N') + '.json')
                [System.IO.File]::WriteAllText($path, (Get-HistoryFileText -Spec @($cfg.History) -Now $now))
                $options['drillHistoryPath'] = $path
            }

            $caught = $null
            $output = @()
            try {
                $arguments = @{ Context = [pscustomobject]$context; Options = $options }
                if ($Preflight) { $arguments['Preflight'] = $true }
                if ($DryRun) { $arguments['WhatIf'] = $true }
                $output = @(& $script:ScriptPath @arguments)
            }
            catch { $caught = $_ }
            $recorded = Get-Variable -Name RiTest -Scope Global -ValueOnly
            [pscustomobject]@{ Output = $output; Error = $caught; Call = $recorded.Call.ToArray(); State = $recorded; ArtifactsDir = $artifactsDir }
        }
        function Format-ScriptFinding {
            param([object[]]$Finding)
            (@($Finding | ForEach-Object { '{0}:{1}' -f $script:RefToLabel[$_.resourceRef], $_.id.Substring($script:CheckPrefix.Length) }) -join ',')
        }
        function Format-ScriptScope {
            param([object]$Result)
            if ($null -eq $Result.coverage.PSObject.Properties['scope']) { return 'none' }
            '{0}/{1}/{2}' -f $Result.coverage.scope.total, $Result.coverage.scope.inspected, $Result.coverage.scope.skipped
        }
        function Format-ScriptMeasure {
            param([object]$Result)
            $measure = @($Result.measurements)
            if ($measure.Count -eq 0) { return 'none' }
            '{0}/{1}' -f ($measure | Where-Object { $_.name -ceq 'posture.items.protected' }).value, ($measure | Where-Object { $_.name -ceq 'posture.items.neverdrilled' }).value
        }
        # A member that a result leaves out when it has no value (the reason of a complete coverage), read so that strict mode does not stop on it.
        function Get-OptionalText {
            param([object]$InputObject, [string]$Name)
            $property = $InputObject.PSObject.Properties[$Name]
            if ($null -eq $property) { return '' }
            [string]$property.Value
        }
    }

    AfterAll {
        foreach ($name in $script:DoubleName) {
            Remove-Item -LiteralPath "Function:\$name" -Force -ErrorAction SilentlyContinue
            if ($script:SavedFunction.ContainsKey($name)) { Set-Item -LiteralPath "Function:\global:$name" -Value $script:SavedFunction[$name] }
        }
        Remove-Variable -Name RiTest -Scope Global -ErrorAction SilentlyContinue
        # Removes only the repository modules that this block loaded. A module that another file holds (ScanEngine.Common with the ScanJson inside it) stays, read-only while the others go: Remove-Module also removes the modules that the removed one imported.
        $root = [System.IO.Path]::GetFullPath($script:RepoRoot)
        $loadedModules = @(Get-Module -All | Where-Object { $_.Path -and $_.Path.StartsWith($root, [System.StringComparison]::OrdinalIgnoreCase) })
        $addedNames = @($loadedModules | Where-Object { $_.Name -notin $script:ModulesBefore } | ForEach-Object { $_.Name } | Sort-Object -Unique)
        $shielded = @($loadedModules | Where-Object { $_.Name -in $script:ModulesBefore -and $_.AccessMode -eq [System.Management.Automation.ModuleAccessMode]::ReadWrite })
        foreach ($module in $shielded) { $module.AccessMode = [System.Management.Automation.ModuleAccessMode]::ReadOnly }
        try { if ($addedNames.Count -gt 0) { Remove-Module -Name $addedNames -ErrorAction SilentlyContinue } }
        finally { foreach ($module in $shielded) { $module.AccessMode = [System.Management.Automation.ModuleAccessMode]::ReadWrite } }
    }

    It '<Case>' -ForEach $script:ScriptCase {
        $run = Invoke-InventoryScenario -Setup $Setup
        $run.Error | Should -BeNullOrEmpty
        @($run.Output).Count | Should -Be 1
        $result = $run.Output[0]
        (Test-StageModuleResult -Result $result).Valid | Should -BeTrue
        $result.stage | Should -BeExactly 'protect'
        $result.module.id | Should -BeExactly 'recoverability-inventory'
        $result.module.class | Should -BeExactly 'protection-posture'
        $result.coverage.state | Should -BeExactly $State
        Get-OptionalText -InputObject $result.coverage -Name 'reason' | Should -BeExactly $Reason
        Format-ScriptScope -Result $result | Should -BeExactly $Scope
        Format-ScriptMeasure -Result $result | Should -BeExactly $Measure
        Format-ScriptFinding -Finding $result.findings | Should -BeExactly $Finding
        foreach ($call in $run.Call) { $call.Method | Should -BeIn @('get', 'post') }
        foreach ($each in @($result.findings)) {
            @($each.PSObject.Properties.Name) -join ',' | Should -BeExactly 'id,severity,category,title,resourceRef,remediation'
            $each.category | Should -BeExactly 'recovery'
            $each.title | Should -BeExactly $script:IssueTitle[$each.id.Substring($script:CheckPrefix.Length)]
        }
        foreach ($entry in @($result.measurements)) {
            $entry.unit | Should -BeExactly 'count'
            $entry.source | Should -BeExactly 'platform'
            (($entry.value -is [int]) -or ($entry.value -is [long])) | Should -BeTrue
        }
    }

    It '<Case>' -ForEach $script:FactsCoverageCase {
        $coverage = if ($Coverage -is [hashtable]) { [pscustomobject]$Coverage } else { $Coverage }
        $history = @(@{ Age = 5; Outcome = 'pass'; Restored = @(@{ Item = 'item1' }) }, @{ Age = 6; Outcome = 'fail'; Restored = @(@{ Item = 'item2' }) })
        $run = Invoke-InventoryScenario -Setup @{ History = $history; FactsCoverage = $coverage }
        $run.Error | Should -BeNullOrEmpty
        @($run.Output).Count | Should -Be 1
        $result = $run.Output[0]
        (Test-StageModuleResult -Result $result).Valid | Should -BeTrue
        $result.coverage.state | Should -BeExactly $State
        Get-OptionalText -InputObject $result.coverage -Name 'reason' | Should -BeExactly $Reason
        $standingFinding = 'item2:last-drill-failed,item3:never-drilled,item4:unprotected'
        if ($State -ceq 'unavailable') {
            Format-ScriptScope -Result $result | Should -BeExactly 'none'
            Format-ScriptMeasure -Result $result | Should -BeExactly 'none'
            @($result.findings).Count | Should -Be 0
        }
        else {
            Format-ScriptScope -Result $result | Should -BeExactly '4/4/0'
            Format-ScriptMeasure -Result $result | Should -BeExactly $(if ($State -ceq 'complete') { '3/1' } else { 'none' })
            Format-ScriptFinding -Finding $result.findings | Should -BeExactly $standingFinding
        }
        # A vault scope that is unavailable or not understood is decided before any item is read: no Resource Graph query of the items is sent.
        @($run.Call | Where-Object { $_.Url -like '*/providers/Microsoft.ResourceGraph/resources*' }).Count | Should -Be $(if ($State -ceq 'unavailable') { 0 } else { 1 })
    }

    It 'refuses to guess a title: a baseline with no entry for the check ends the run with an error (the orchestrator records engine-error), and returns no result' {
        $run = Invoke-InventoryScenario -Setup @{ BaselineNoChecks = $true }
        $run.Error | Should -Not -BeNullOrEmpty
        $run.Error.Exception | Should -BeOfType ([System.InvalidOperationException])
        $run.Error.Exception.Message | Should -Match 'baseline has no title'
        @($run.Output).Count | Should -Be 0
    }

    It 'makes no Azure call and reads nothing else for <Case>' -ForEach @(
        @{ Case = 'a lone backupPartner'; Setup = @{ Partner = 'litware-backup' }; Facts = 0; Baseline = 0 }
        @{ Case = 'another provider'; Setup = @{ Provider = 'mars' }; Facts = 0; Baseline = 0 }
        @{ Case = 'a baseline that cannot be read'; Setup = @{ BaselineFails = $true }; Facts = 0; Baseline = 1 }
        @{ Case = 'facts that find no vault'; Setup = @{ FactsState = 'unavailable'; FactsReason = 'no-vaults-found' }; Facts = 1; Baseline = 1 }
    ) {
        $run = Invoke-InventoryScenario -Setup $Setup
        $run.Call.Count | Should -Be 0
        $run.State.FactsCall | Should -Be $Facts
        $run.State.BaselineCall | Should -Be $Baseline
        Test-Path -LiteralPath $run.ArtifactsDir | Should -BeFalse
    }

    It 'lets an error of the history read that is none of the four propagate: <Case>' -ForEach @(
        @{ Case = 'a failed workspace query (HTTP 500)'; Mode = 'boom'; Type = 'ScanAzRestFailed' }
        @{ Case = 'a workspace answer that is partial'; Mode = 'partial'; Type = 'InvalidOperationException' }
    ) {
        $run = Invoke-InventoryScenario -Setup @{ Workspace = $true; LogMode = $Mode }
        $run.Error | Should -Not -BeNullOrEmpty
        $run.Error.Exception.GetType().Name | Should -BeExactly $Type
        @($run.Output).Count | Should -Be 0
    }

    It 'reads the items with one Resource Graph query that pages (no take, no limit) over the three types, and the history with one query of a year' {
        $run = Invoke-InventoryScenario -Setup @{ Workspace = $true; LogMode = 'rows'; LogRow = @() }
        $graph = @($run.Call | Where-Object { $_.Url -like '*/providers/Microsoft.ResourceGraph/resources*' })
        $graph.Count | Should -Be 1
        $graph[0].Method | Should -BeExactly 'post'
        $query = ($graph[0].Body | ConvertFrom-Json).query
        $query | Should -Match '\Arecoveryservicesresources '
        foreach ($type in @('microsoft.recoveryservices/vaults/backupfabrics/protectioncontainers/protecteditems', 'microsoft.dataprotection/backupvaults/backupinstances', 'microsoft.recoveryservices/vaults/backupjobs')) { $query | Should -Match ([regex]::Escape($type)) }
        $query | Should -Match '\| order by id asc\z'
        $query | Should -Not -Match '\b(take|limit)\b'
        $log = @($run.Call | Where-Object { $_.Url -like 'https://api.loganalytics.io/v1/workspaces/*/query' })
        $log.Count | Should -Be 1
        $logBody = $log[0].Body | ConvertFrom-Json
        $logBody.query | Should -Match '\ABCDRValidationResult_CL \|'
        $logBody.timespan | Should -BeExactly 'P365D'
    }

    It 'writes the artifact under ArtifactsDir only, with the findings and the counts, and points at it from the result' {
        $run = Invoke-InventoryScenario -Setup @{ History = @(@{ Age = 5; Outcome = 'pass'; Restored = @(@{ Item = 'item1' }) }, @{ Age = 6; Outcome = 'fail'; Restored = @(@{ Item = 'item2' }) }) }
        $path = Join-Path $run.ArtifactsDir 'posture' 'recoverability-inventory.json'
        Test-Path -LiteralPath $path -PathType Leaf | Should -BeTrue
        @(Get-ChildItem -LiteralPath $run.ArtifactsDir -Recurse -File).Count | Should -Be 1
        $run.Output[0].evidence.artifactPath | Should -BeExactly $path
        $artifact = [System.IO.File]::ReadAllText($path) | ConvertFrom-Json
        @($artifact.PSObject.Properties.Name) -join ',' | Should -BeExactly 'moduleId,checkedAt,vaults,findings,overrides,coverage,items'
        $artifact.moduleId | Should -BeExactly 'recoverability-inventory'
        @($artifact.vaults).Count | Should -Be 0
        @($artifact.findings).Count | Should -Be 3
        @($artifact.overrides).Count | Should -Be 0
        $artifact.coverage.state | Should -BeExactly 'complete'
        $artifact.items.total | Should -Be 4
        $artifact.items.protected | Should -Be 3
        $artifact.items.neverDrilled | Should -Be 1
        $text = [System.IO.File]::ReadAllText($path)
        $text | Should -Match '"lastDrillAt":\s*"[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z"'
        $text | Should -Match '"checkedAt":\s*"[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z"'
    }

    It 'has the counts of the artifact null, not zero, when the inventory is partial' {
        $run = Invoke-InventoryScenario -Setup @{}
        $artifact = [System.IO.File]::ReadAllText((Join-Path $run.ArtifactsDir 'posture' 'recoverability-inventory.json')) | ConvertFrom-Json
        $artifact.items.total | Should -Be 4
        $artifact.items.protected | Should -BeNullOrEmpty
        $artifact.items.neverDrilled | Should -BeNullOrEmpty
        $artifact.items.lastDrillAt | Should -BeNullOrEmpty
    }

    It 'writes nothing under -WhatIf, and nothing when the context has no ArtifactsDir, and still returns a valid result' {
        $whatIf = Invoke-InventoryScenario -Setup @{} -DryRun
        Test-Path -LiteralPath $whatIf.ArtifactsDir | Should -BeFalse
        (Test-StageModuleResult -Result $whatIf.Output[0]).Valid | Should -BeTrue
        $whatIf.Output[0].PSObject.Properties['evidence'] | Should -BeNullOrEmpty
        $none = Invoke-InventoryScenario -Setup @{ Artifacts = $false }
        (Test-StageModuleResult -Result $none.Output[0]).Valid | Should -BeTrue
        $none.Output[0].PSObject.Properties['evidence'] | Should -BeNullOrEmpty
    }

    It 'passes the findings and the overrides to Resolve-PostureOverride when Options.overrides is given, and not otherwise' {
        $override = @{ checkId = 'recoverability-inventory.unprotected'; vaultId = '*'; reason = 'accepted'; approvedBy = 'owner'; approvedAtUtc = '2026-11-01T00:00:00Z'; expiresUtc = '2026-12-01T00:00:00Z' }
        $with = Invoke-InventoryScenario -Setup @{ Overrides = @($override) }
        $with.State.OverrideCall.Count | Should -Be 1
        $with.State.OverrideCall[0].Findings | Should -Be 1
        $with.State.OverrideCall[0].Overrides | Should -Be 1
        $lowered = @($with.Output[0].findings | Where-Object { $_.id -ceq 'recoverability-inventory.unprotected' })
        $lowered[0].severity | Should -BeExactly 'info'
        $artifact = [System.IO.File]::ReadAllText((Join-Path $with.ArtifactsDir 'posture' 'recoverability-inventory.json')) | ConvertFrom-Json
        @($artifact.overrides).Count | Should -Be 1
        $without = Invoke-InventoryScenario -Setup @{}
        $without.State.OverrideCall.Count | Should -Be 0
    }

    It 'builds each finding through New-PostureFinding with the item id for a stand-in vault, and keeps a name out of it even when the builder puts one in' {
        $run = Invoke-InventoryScenario -Setup @{ HostileFinding = $true }
        $run.State.FindingCall.Count | Should -Be 1
        $run.State.FindingCall[0].Check | Should -BeExactly 'recoverability-inventory.unprotected'
        $run.State.FindingCall[0].VaultId | Should -BeExactly $script:ItemLabel['item4'].id
        $run.State.FindingCall[0].VaultName | Should -BeExactly 'protected-item'
        $run.State.FindingCall[0].Detail | Should -BeFalse -Because 'the real builder cuts a detail at 80 characters and puts it in the title; the module gives it none'
        $run.State.FindingCall[0].Preview | Should -BeFalse
        $finding = @($run.Output[0].findings)[0]
        $finding.resourceRef | Should -BeExactly $script:ItemLabel['item4'].id
        $finding.category | Should -BeExactly 'recovery'
        ($run.Output[0] | ConvertTo-Json -Depth 10) | Should -Not -Match 'SECRETNAME'
        @($finding.PSObject.Properties.Name) -join ',' | Should -BeExactly 'id,severity,category,title,resourceRef,remediation'
    }

    It 'returns the one row of its prerequisite for -Preflight, with no Azure call, no posture read of the facts and no file' {
        $run = Invoke-InventoryScenario -Setup @{} -Preflight
        $run.Error | Should -BeNullOrEmpty
        @($run.Output).Count | Should -Be 1
        $run.Output[0].id | Should -BeExactly 'baseline-invalid'
        $run.Output[0].ok | Should -BeTrue
        $run.Output[0].kind | Should -BeExactly 'customer-config'
        $run.Call.Count | Should -Be 0
        $run.State.FactsCall | Should -Be 0
        Test-Path -LiteralPath $run.ArtifactsDir | Should -BeFalse
    }

    It 'says the baseline is not ok, with a remediation, and does not throw, when it cannot be read' {
        $run = Invoke-InventoryScenario -Setup @{ BaselineFails = $true } -Preflight
        $run.Error | Should -BeNullOrEmpty
        $run.Output[0].ok | Should -BeFalse
        $run.Output[0].remediation | Should -Not -BeNullOrEmpty
        $run.Call.Count | Should -Be 0
    }

    # What the doubles above cannot show: the same script against the REAL libraries (the other posture modules do the same in their tests). The four doubles are taken out and the real modules are
    # imported, so that the script finds real functions by name, as it does in production; az stays a function and answers the queries of the real Get-VaultFacts from the fixtures of
    # reader/vault-api. One test for each difference that a double hid.
    Context 'the script against the real libraries: Get-VaultFacts, Read-PostureBaseline, New-PostureFinding and Resolve-PostureOverride' {

        BeforeAll {
            $script:PostureName = @('Get-VaultFacts', 'Read-PostureBaseline', 'New-PostureFinding', 'Resolve-PostureOverride')
            foreach ($name in $script:PostureName) { Remove-Item -LiteralPath "Function:\$name" -Force -ErrorAction SilentlyContinue }
            Import-Module (Join-Path $script:LibRoot 'VaultFacts.psm1') -Global
            Import-Module (Join-Path $script:LibRoot 'ProtectionPosture.psm1') -Global
            $script:ArtifactSchemaText = [System.IO.File]::ReadAllText((Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'schema' 'posture-module-artifact.schema.json'))

            # The verdict of the real artifact schema on a text, as Test-PostureJson of ProtectionPosture.psm1 gives it (Test-Json -Schema). A refusal is checked a second time, because the pattern
            # engine of Test-Json can give up on a machine under load.
            function Test-RealArtifact {
                param([Parameter(Mandatory)][AllowEmptyString()][string]$Text)
                $problem = $null
                $valid = $false
                foreach ($attempt in 1..2) {
                    $problem = $null
                    $valid = [bool](Test-Json -Json $Text -Schema $script:ArtifactSchemaText -ErrorVariable problem -ErrorAction SilentlyContinue)
                    if ($valid) { break }
                }
                [pscustomobject]@{ Valid = $valid; Message = (@($problem | ForEach-Object { $_.Exception.Message }) -join ' | ') }
            }
            function Get-RealArtifactText {
                param([Parameter(Mandatory)][object]$Run)
                [System.IO.File]::ReadAllText((Join-Path $Run.ArtifactsDir 'posture' 'recoverability-inventory.json'))
            }
            $script:RealHistory = @(@{ Age = 5; Outcome = 'pass'; Restored = @(@{ Item = 'item1' }) }, @{ Age = 6; Outcome = 'fail'; Restored = @(@{ Item = 'item2' }) })
            $script:RealStanding = 'item2:last-drill-failed,item3:never-drilled,item4:unprotected'
        }

        AfterAll {
            # The modules that the block loaded are left to the AfterAll of the block above, which removes only the repository modules that this block loaded, with the shield for the ones that another file holds:
            # a Remove-Module of ProtectionPosture or VaultFacts here, without that shield, took ScanJson out of ScanEngine.Common (the module-leak check of this file found it).
            foreach ($name in $script:PostureName) { Set-Item -LiteralPath "Function:\global:$name" -Value ([scriptblock]::Create($script:DoubleSource[$name])) }
        }

        It 'takes the four functions from the real libraries (the doubles are out)' {
            foreach ($name in $script:PostureName) {
                $command = Get-Command -Name $name -CommandType Function
                $command.Source | Should -BeIn @('VaultFacts', 'ProtectionPosture')
            }
        }

        It 'finds the shipped baseline valid through the real reader: the preflight row is ok, with no call to Azure' {
            $run = Invoke-InventoryScenario -Setup @{ RealFacts = $true } -Preflight
            $run.Error | Should -BeNullOrEmpty
            @($run.Output).Count | Should -Be 1
            $run.Output[0].id | Should -BeExactly 'baseline-invalid'
            $run.Output[0].ok | Should -BeTrue
            $run.Call.Count | Should -Be 0
        }

        It 'builds every finding as the real New-PostureFinding does for the same check, with the title of the shipped baseline and no detail: all five kinds, member for member' {
            $history = @(@{ Age = 40; Outcome = 'pass'; Restored = @(@{ Item = 'item1' }) }, @{ Age = 3; Outcome = 'fail'; Restored = @(@{ Item = 'item2' }) })
            $run = Invoke-InventoryScenario -Setup @{ RealFacts = $true; History = $history; Schedule = 'monthly'; Job = @(@{ Vault = 'rsv-a'; Name = 'vm-a' }) }
            $run.Error | Should -BeNullOrEmpty
            @($run.Output).Count | Should -Be 1
            $result = $run.Output[0]
            (Test-StageModuleResult -Result $result).Valid | Should -BeTrue
            $result.coverage.state | Should -BeExactly 'complete'
            Format-ScriptFinding -Finding $result.findings | Should -BeExactly 'item1:backup-failing,item2:last-drill-failed,item3:never-drilled,item4:unprotected,item1:overdue'
            @($result.module.sources) -join ',' | Should -BeExactly 'forge-protection-baseline@1.0.0'
            $baseline = Read-PostureBaseline -Path $script:BaselinePath
            foreach ($finding in @($result.findings)) {
                $standIn = [pscustomobject]@{ id = $finding.resourceRef; name = 'protected-item'; type = 'Microsoft.RecoveryServices/vaults/backupFabrics/protectionContainers/protectedItems'; location = ''; subscriptionId = ''; facts = [pscustomobject]@{}; readErrors = @() }
                $real = New-PostureFinding -Check $finding.id -Vault $standIn -Baseline $baseline
                (@($finding.PSObject.Properties.Name) -join ',') | Should -BeExactly (@($real.PSObject.Properties.Name) -join ',') -Because $finding.id
                foreach ($member in @($real.PSObject.Properties.Name)) { [string]$finding.$member | Should -BeExactly ([string]$real.$member) -Because "member $member of $($finding.id)" }
                $finding.title | Should -Not -Match '\(' -Because 'the title holds no detail in brackets: the module gives the builder none, and the real one cuts a detail at 80 characters'
            }
            (Test-RealArtifact -Text (Get-RealArtifactText -Run $run)).Valid | Should -BeTrue
        }

        It 'puts the items of the vault that the real Get-VaultFacts returns in scope, leaves an item of another vault out, and sends the queries of the real library and one query of the items' {
            $run = Invoke-InventoryScenario -Setup @{ RealFacts = $true; History = $script:RealHistory; Item = @('item1', 'item2', 'item3', 'item4', 'itemS2') }
            $run.Error | Should -BeNullOrEmpty
            $result = $run.Output[0]
            $result.coverage.state | Should -BeExactly 'complete'
            Format-ScriptScope -Result $result | Should -BeExactly '4/4/0'
            Format-ScriptMeasure -Result $result | Should -BeExactly '3/1'
            Format-ScriptFinding -Finding $result.findings | Should -BeExactly $script:RealStanding
            @($run.Call | Where-Object { $_.Method -ceq 'post' -and $_.Url -like '*/providers/Microsoft.ResourceGraph/resources*' }).Count | Should -Be 3
            @($run.Call | Where-Object { $_.Method -ceq 'get' -and $_.Url -like '*backupResourceGuardProxies*' }).Count | Should -Be 1
            foreach ($call in $run.Call) { $call.Method | Should -BeIn @('get', 'post') }
            (Test-RealArtifact -Text (Get-RealArtifactText -Run $run)).Valid | Should -BeTrue
        }

        It 'reads the coverage that the real Get-VaultFacts writes: <Case>' -ForEach @(
            @{ Case = 'a denied Resource Guard proxy list on the vault is partial(rbac)'; Setup = @{ ProxyMode = 'denied' }; State = 'partial'; Reason = 'rbac'; Scope = '4/4/0'; Measure = 'none' }
            @{ Case = '26 vaults in the subscription, 25 read, is partial(vault-limit)'; Setup = @{ RealVaultCount = 26 }; State = 'partial'; Reason = 'vault-limit'; Scope = '4/4/0'; Measure = 'none' }
            @{ Case = 'a denied Resource Graph query of the vaults is unavailable(rbac)'; Setup = @{ GraphMode = 'denied' }; State = 'unavailable'; Reason = 'rbac'; Scope = 'none'; Measure = 'none' }
            @{ Case = 'a failed Resource Graph query of the vaults is unavailable(engine-error)'; Setup = @{ GraphMode = 'boom' }; State = 'unavailable'; Reason = 'engine-error'; Scope = 'none'; Measure = 'none' }
            @{ Case = 'no vault in the subscription is unavailable(no-vaults-found)'; Setup = @{ RealNoVault = $true }; State = 'unavailable'; Reason = 'no-vaults-found'; Scope = 'none'; Measure = 'none' }
        ) {
            $merged = @{ RealFacts = $true; History = $script:RealHistory }
            foreach ($key in $Setup.Keys) { $merged[$key] = $Setup[$key] }
            $run = Invoke-InventoryScenario -Setup $merged
            $run.Error | Should -BeNullOrEmpty
            $result = $run.Output[0]
            (Test-StageModuleResult -Result $result).Valid | Should -BeTrue
            $result.coverage.state | Should -BeExactly $State
            Get-OptionalText -InputObject $result.coverage -Name 'reason' | Should -BeExactly $Reason
            Format-ScriptScope -Result $result | Should -BeExactly $Scope
            Format-ScriptMeasure -Result $result | Should -BeExactly $Measure
            if ($State -ceq 'partial') {
                Format-ScriptFinding -Finding $result.findings | Should -BeExactly $script:RealStanding
                (Test-RealArtifact -Text (Get-RealArtifactText -Run $run)).Valid | Should -BeTrue
            }
        }

        It 'lowers a finding with an override that the real Resolve-PostureOverride applies, records it in the artifact (the real schema accepts it), and adds an override-invalid finding for one that it rejects' {
            $stamp = { param([int]$Days) [datetime]::UtcNow.AddDays($Days).ToString("yyyy-MM-dd'T'HH:mm:ss'Z'", [cultureinfo]::InvariantCulture) }
            $good = @{ checkId = 'recoverability-inventory.unprotected'; vaultId = '*'; reason = 'accepted until the item is retired'; approvedBy = 'owner'; approvedAtUtc = (& $stamp -1); expiresUtc = (& $stamp 30) }
            $applied = Invoke-InventoryScenario -Setup @{ RealFacts = $true; History = $script:RealHistory; Overrides = @($good) }
            $applied.Error | Should -BeNullOrEmpty
            $lowered = @($applied.Output[0].findings | Where-Object { $_.id -ceq 'recoverability-inventory.unprotected' })
            $lowered.Count | Should -Be 1
            $lowered[0].severity | Should -BeExactly 'info'
            $artifact = Get-RealArtifactText -Run $applied
            ($artifact | ConvertFrom-Json).overrides[0].lowered | Should -Be 1
            (Test-RealArtifact -Text $artifact).Valid | Should -BeTrue

            $expired = @{ checkId = 'recoverability-inventory.unprotected'; vaultId = '*'; reason = 'accepted'; approvedBy = 'owner'; approvedAtUtc = (& $stamp -40); expiresUtc = (& $stamp -10) }
            $rejected = Invoke-InventoryScenario -Setup @{ RealFacts = $true; History = $script:RealHistory; Overrides = @($expired) }
            $rejected.Error | Should -BeNullOrEmpty
            (Test-StageModuleResult -Result $rejected.Output[0]).Valid | Should -BeTrue
            @($rejected.Output[0].findings | Where-Object { $_.id -ceq 'override-invalid' }).Count | Should -Be 1
            @($rejected.Output[0].findings | Where-Object { $_.id -ceq 'recoverability-inventory.unprotected' })[0].severity | Should -BeExactly 'medium'
            (Test-RealArtifact -Text (Get-RealArtifactText -Run $rejected)).Valid | Should -BeTrue
        }

        It 'keeps the whole id of an item as the resource reference where the real builder drops it (more than 512 characters), and the artifact stays valid' {
            $id = (Get-VaultResourceId) + '/backupFabrics/Azure/protectionContainers/IaasVMContainer;iaasvmcontainerv2;rg-long;vm-long/protectedItems/VM;iaasvmcontainerv2;rg-long;vm-long-' + ('x' * 600)
            $id.Length | Should -BeGreaterThan 512
            $row = [ordered]@{ id = $id; name = 'name'; type = $script:GraphRsvType; location = 'westus3'; properties = [ordered]@{ friendlyName = 'vm-long'; currentProtectionState = 'ProtectionStopped' } }
            $run = Invoke-InventoryScenario -Setup @{ RealFacts = $true; Item = @(); ExtraRow = @($row) }
            $run.Error | Should -BeNullOrEmpty
            $finding = @($run.Output[0].findings)
            $finding.Count | Should -Be 1
            $finding[0].resourceRef | Should -BeExactly $id
            $standIn = [pscustomobject]@{ id = $id; name = 'protected-item'; type = ''; location = ''; subscriptionId = ''; facts = [pscustomobject]@{}; readErrors = @() }
            $real = New-PostureFinding -Check 'recoverability-inventory.unprotected' -Vault $standIn -Baseline (Read-PostureBaseline -Path $script:BaselinePath)
            $real.PSObject.Properties['resourceRef'] | Should -BeNullOrEmpty -Because 'the real builder drops a reference of more than 512 characters, and a finding without one cannot be told from another'
            (Test-StageModuleResult -Result $run.Output[0]).Valid | Should -BeTrue
            (Test-RealArtifact -Text (Get-RealArtifactText -Run $run)).Valid | Should -BeTrue
        }

        It 'refuses an artifact that is not the real one, so that the checks above can fail: no members, an unknown member, no coverage fraction' {
            (Test-RealArtifact -Text '{}').Valid | Should -BeFalse
            $run = Invoke-InventoryScenario -Setup @{ RealFacts = $true; History = $script:RealHistory }
            $text = Get-RealArtifactText -Run $run
            (Test-RealArtifact -Text $text).Valid | Should -BeTrue
            $tree = $text | ConvertFrom-Json
            $tree | Add-Member -NotePropertyName note -NotePropertyValue 'x'
            (Test-RealArtifact -Text ($tree | ConvertTo-Json -Depth 10)).Valid | Should -BeFalse
            $tree = $text | ConvertFrom-Json
            $tree.coverage.PSObject.Properties.Remove('fraction')
            (Test-RealArtifact -Text ($tree | ConvertTo-Json -Depth 10)).Valid | Should -BeFalse
        }
    }
}

}
