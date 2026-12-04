#Requires -Version 7.4
#Requires -Modules Pester

# src/scripts/dr-pipeline/lib/AzureBackupRecoveryPoint.psm1, the pure functions that choose a recovery point, say whether a restore
# target is allowed and resolve the target subscription and tier (Select-AzureBackupRecoveryPoint, Test-AzureBackupRestoreEligibility,
# Get-AzureBackupRestoreTarget).
# What it guards: the newest valid point, never after the bound (the bound is not-after, to the tick), an exact id wins, snapshot-first reads the
# snapshot tier and falls back to the vault tier with the finding snapshot-retention-expired, snapshot-only and vault-only give unavailable(retention)
# when no point fits, vault-only takes only a point whose snapshot is gone while vaultTierForcedRestore is unknown, an archive copy, a Deleted entry and
# a word that nobody documented are never a tier, a tie resolves the same way in every order, and a consistency that is not documented stays unknown.
# Every test makes zero REST calls: a fake az stands behind ScanEngine.Common, the door call log is empty, and the module names no door.
# The synthetic points (tests/azure-backup-restore/fixtures/selection/points.json) are what no read could show (no protected item was available to read) and
# are labelled synthetic; the recorded IaaS VM points are read by path, when they exist, and are labelled so. Every test writes only under $TestDrive.

BeforeDiscovery {
    $selectionDocument = Get-Content -LiteralPath (Join-Path $PSScriptRoot '..' '..' 'azure-backup-restore' 'fixtures' 'selection' 'selection-cases.json') -Raw | ConvertFrom-Json
    $script:SelectionRow = @($selectionDocument.cases | ForEach-Object { @{ Name = $_.name; Case = $_ } })
    $eligibilityDocument = Get-Content -LiteralPath (Join-Path $PSScriptRoot '..' '..' 'azure-backup-restore' 'fixtures' 'selection' 'eligibility-cases.json') -Raw | ConvertFrom-Json
    $script:EligibilityRow = @($eligibilityDocument.cases | ForEach-Object { @{ Name = $_.name; Case = $_ } })
}

BeforeAll {
    . (Join-Path $PSScriptRoot '..' '..' 'azure-backup-restore' '_common.ps1')
    $script:RepoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..' '..' '..')).Path
    $script:FixtureRoot = Join-Path $script:RepoRoot 'tests' 'azure-backup-restore' 'fixtures' 'selection'
    $script:ModulePath = Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'lib' 'AzureBackupRecoveryPoint.psm1'
    $script:RestModulePath = Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'lib' 'AzureBackupRest.psm1'
    # What this file may remove at the end: only what it loaded itself. CI runs every file of tests/unit in one process.
    $script:ModuleNamesBefore = @(Get-Module -All | ForEach-Object { $_.Name })
    $script:NoAzure = Enter-NoAzureGuard -Root $TestDrive
    $script:ExitCodeBefore = Get-TestExitCodeState

    # The normalizer reads the synthetic REST shapes into the points that a provider will hand to the module; the module itself imports nothing.
    Import-Module $script:RestModulePath -ErrorAction Stop
    Import-Module $script:ModulePath -ErrorAction Stop
    Disable-LiveAzureCalls -ModuleName @('AzureBackupRecoveryPoint')
    $script:Az = New-AzRestState
    [void](Set-AzRestRoutes -State $script:Az -Route @{ Method = '*'; Pattern = '^/never-called\z'; Json = '{}' })
    Clear-AzureBackupCallLog

    $script:Document = Get-Content -LiteralPath (Join-Path $script:FixtureRoot 'points.json') -Raw | ConvertFrom-Json
    $script:Point = [System.Collections.Generic.Dictionary[string, object]]::new([System.StringComparer]::Ordinal)
    $script:PointName = [System.Collections.Generic.Dictionary[string, string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    foreach ($property in $script:Document.points.PSObject.Properties) {
        $entry = $property.Value
        if ($entry.kind -ceq 'rest') {
            $converted = @(ConvertTo-RestoreRecoveryPoint -Point $entry.rest)
            if ($converted.Count -ne 1) { throw "The synthetic point $($property.Name) is not read by ConvertTo-RestoreRecoveryPoint." }
            $point = $converted[0]
        }
        else {
            $point = $entry.normalized
            # ConvertFrom-Json turned the text into a date; the normalizer writes the text, so the fixture gets it back.
            $point.recoveryPoint.createdAt = ([datetime]$point.recoveryPoint.createdAt).ToUniversalTime().ToString('o', [cultureinfo]::InvariantCulture)
        }
        $script:Point[$property.Name] = $point
        $script:PointName[$point.recoveryPoint.id] = $property.Name
    }

    $script:C203Schema = Get-Content -LiteralPath (Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'schema' 'restore-provider-result.schema.json') -Raw | ConvertFrom-Json
    $script:FindingSchema = ConvertTo-Json -InputObject ([ordered]@{ '$schema' = 'https://json-schema.org/draft/2020-12/schema'; '$defs' = $script:C203Schema.'$defs'; '$ref' = '#/$defs/finding' }) -Depth 30
    $script:RecoveryPointSchema = ConvertTo-Json -InputObject ([ordered]@{ '$schema' = 'https://json-schema.org/draft/2020-12/schema'; '$defs' = $script:C203Schema.'$defs'; '$ref' = '#/$defs/recoveryPoint' }) -Depth 30

    # A call of the fake az, of a door, or a violation of the fake is a REST call; a test of this file makes none.
    function Assert-NoRestCall {
        if ($script:Az.Calls.Count -ne 0) { throw "az was called $($script:Az.Calls.Count) time(s) in a test that must make no REST call." }
        if ($script:Az.Violations.Count -ne 0) { throw "the fake az saw $($script:Az.Violations.Count) call(s) that no route answers in a test that must make no REST call." }
        $callLog = Get-AzureBackupCallLog
        if (@($callLog.Entries).Count -ne 0 -or $callLog.Dropped -ne 0) { throw 'the door call log is not empty in a test that must make no REST call.' }
    }

    # A variable of the module, read and set from outside: the two constants of the module that a test has to flip or to pin.
    function Get-ModuleValue {
        param([Parameter(Mandatory)][string]$Name)
        & (Get-Module -Name AzureBackupRecoveryPoint) { param($VariableName) Get-Variable -Name $VariableName -Scope Script -ValueOnly } $Name
    }

    function Set-ModuleValue {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
        param([Parameter(Mandatory)][string]$Name, [Parameter(Mandatory)][AllowNull()][object]$Value)
        & (Get-Module -Name AzureBackupRecoveryPoint) { param($VariableName, $NewValue) Set-Variable -Name $VariableName -Scope Script -Value $NewValue } $Name $Value
    }

    function Test-JsonSchema {
        param([Parameter(Mandatory)][object]$Value, [Parameter(Mandatory)][string]$Schema)
        $json = ConvertTo-Json -InputObject $Value -Depth 10 -Compress
        $messages = $null
        $valid = $json | Test-Json -Schema $Schema -ErrorAction SilentlyContinue -ErrorVariable messages
        [pscustomobject]@{ Valid = [bool]$valid; Message = (@($messages | ForEach-Object { $_.Exception.Message }) -join '; ') }
    }

    # What a selection says, as plain values: the point by its name in the fixture, so that a snapshot names no id.
    function Get-SelectionSnapshot {
        param([Parameter(Mandatory)][object]$Result)
        $name = $null
        $consistency = $null
        if ($null -ne $Result.recoveryPoint) {
            $name = $script:PointName[$Result.recoveryPoint.id]
            $consistency = $Result.recoveryPoint.consistency
        }
        $findings = [System.Collections.Generic.List[object]]::new()
        foreach ($finding in @($Result.findings)) { $findings.Add([ordered]@{ id = $finding.id; severity = $finding.severity; category = $finding.category; title = $finding.title }) }
        [ordered]@{
            available      = $Result.available
            reason         = $Result.reason
            point          = $name
            tier           = $Result.tier
            tierNative     = $Result.tierNative
            consistency    = $consistency
            fellBack       = $Result.fellBack
            candidateCount = $Result.candidateCount
            findings       = $findings.ToArray()
        }
    }

    function Assert-SnapshotEqual {
        param([Parameter(Mandatory)][object]$Actual, [Parameter(Mandatory)][object]$Expected)
        $actualJson = ConvertTo-Json -InputObject $Actual -Depth 8 -Compress
        $expectedJson = ConvertTo-Json -InputObject $Expected -Depth 8 -Compress
        $equal = [System.Text.Json.Nodes.JsonNode]::DeepEquals([System.Text.Json.Nodes.JsonNode]::Parse($actualJson), [System.Text.Json.Nodes.JsonNode]::Parse($expectedJson))
        if (-not $equal) { throw "The result differs from the expected snapshot.`n  expected: $expectedJson`n  actual:   $actualJson" }
    }

    # The points of a case in the order given, reversed, or rotated by one, so that no rule may depend on the order of the list.
    function ConvertTo-DictionaryPoint {
        param([Parameter(Mandatory)][object]$Point)
        ConvertFrom-Json -InputObject (ConvertTo-Json -InputObject $Point -Depth 8) -AsHashtable
    }

    function Invoke-SelectCase {
        param([Parameter(Mandatory)][object]$Case, [ValidateSet('given', 'reversed', 'rotated')][string]$Order = 'given', [switch]$AsDictionary)
        $names = [System.Collections.Generic.List[string]]::new()
        foreach ($name in @($Case.points)) { $names.Add([string]$name) }
        if ($Order -ceq 'reversed') { $names.Reverse() }
        if ($Order -ceq 'rotated' -and $names.Count -gt 1) { $first = $names[0]; $names.RemoveAt(0); $names.Add($first) }
        $points = @($names | ForEach-Object { if ($AsDictionary) { ConvertTo-DictionaryPoint -Point $script:Point[$_] } else { $script:Point[$_] } })
        $arguments = @{ Points = $points; Preference = $Case.preference }
        if ($null -ne $Case.PSObject.Properties['at']) { $arguments['At'] = $Case.at }
        if ($null -ne $Case.PSObject.Properties['now']) { $arguments['Now'] = $Case.now }
        if ($null -ne $Case.PSObject.Properties['recoveryPointId']) { $arguments['RecoveryPointId'] = $script:Point[$Case.recoveryPointId].recoveryPoint.id }
        Select-AzureBackupRecoveryPoint @arguments
    }

    $script:EligibilityDocument = Get-Content -LiteralPath (Join-Path $script:FixtureRoot 'eligibility-cases.json') -Raw | ConvertFrom-Json

    # The five inputs of an eligibility case, as objects (the way ConvertFrom-Json makes them) or as dictionaries.
    function New-EligibilityInput {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
        param([Parameter(Mandatory)][object]$Case, [switch]$AsDictionary)
        $document = $script:EligibilityDocument
        $point = ConvertTo-DictionaryPoint -Point $script:Point[$Case.point]
        if ($null -ne $Case.PSObject.Properties['tier']) {
            $point['recoveryPoint']['tier'] = $Case.tier
            if ($Case.tier -ceq 'snapshot') { $point['recoveryPoint']['tierNative'] = 'InstantRP' }
            elseif ($Case.tier -ceq 'vault') { $point['recoveryPoint']['tierNative'] = 'HardenedRP' }
            else { [void]$point['recoveryPoint'].Remove('tierNative') }
        }
        if ($null -ne $Case.PSObject.Properties['isEncrypted']) {
            if ($Case.isEncrypted -is [bool]) { $point['isEncrypted'] = $Case.isEncrypted }
            else { [void]$point.Remove('isEncrypted') }
        }
        $options = [ordered]@{}
        foreach ($property in $document.options.base.PSObject.Properties) { $options[$property.Name] = $property.Value }
        if ($null -ne $Case.PSObject.Properties['options']) { foreach ($property in $Case.options.PSObject.Properties) { $options[$property.Name] = $property.Value } }
        $bundle = [ordered]@{
            Point   = $point
            Vault   = $document.vaults.PSObject.Properties[$Case.vault].Value
            Item    = [pscustomobject]@{ id = $script:Point[$Case.point].itemId }
            Target  = $document.targets.PSObject.Properties[$Case.target].Value
            Options = $options
        }
        if ($AsDictionary) {
            return [ordered]@{
                Point   = $point
                Vault   = (ConvertFrom-Json -InputObject (ConvertTo-Json -InputObject $bundle.Vault -Depth 8) -AsHashtable)
                Item    = @{ id = $bundle.Item.id }
                Target  = (ConvertFrom-Json -InputObject (ConvertTo-Json -InputObject $bundle.Target -Depth 8) -AsHashtable)
                Options = $options
            }
        }
        $bundle.Point = ConvertFrom-Json -InputObject (ConvertTo-Json -InputObject $point -Depth 8)
        $bundle.Options = [pscustomobject]$options
        $bundle
    }

    function Get-EligibilitySnapshot {
        param([Parameter(Mandatory)][object]$Result)
        $findings = [System.Collections.Generic.List[object]]::new()
        foreach ($finding in @($Result.findings)) { $findings.Add([ordered]@{ id = $finding.id; severity = $finding.severity; category = $finding.category; title = $finding.title }) }
        $region = $null
        if ($null -ne $Result.crossRegionRestore) { $region = [ordered]@{ applies = $Result.crossRegionRestore.applies; unmet = @($Result.crossRegionRestore.unmet) } }
        [ordered]@{
            eligible           = $Result.eligible
            reason             = $Result.reason
            tier               = $Result.tier
            crossSubscription  = $Result.crossSubscription
            crossRegion        = $Result.crossRegion
            crossRegionRestore = $region
            missingInput       = @($Result.missingInput)
            findings           = $findings.ToArray()
        }
    }

    # A normalized point of one Recovery Services item, built the way ConvertTo-RestoreRecoveryPoint writes it, for the shapes that the fixture does not hold.
    function New-NormalizedPoint {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
        param(
            [string]$Suffix = '1',
            [string]$Time = '2026-11-08T08:00:00.0000000Z',
            [object[]]$Tier = @(@{ type = 'InstantRP'; status = 'Valid' }),
            [string]$Family = 'RecoveryServices',
            [string]$Consistency = 'crash',
            [switch]$AsDictionary
        )
        $vault = '/subscriptions/<guid-1>/resourceGroups/<name-1>/providers/Microsoft.RecoveryServices/vaults/<name-2>'
        $item = "$vault/backupFabrics/Azure/protectionContainers/c1/protectedItems/i1"
        $point = [ordered]@{
            recoveryPoint = [ordered]@{ id = "$item/recoveryPoints/$Suffix"; createdAt = $Time; tier = 'snapshot'; tierNative = 'InstantRP'; consistency = $Consistency; source = 'azure-backup' }
            createdAtUtc  = $Time
            vaultId       = $vault
            itemId        = $item
            family        = $Family
            kind          = 'vm'
            tiers         = @($Tier)
        }
        $json = ConvertTo-Json -InputObject $point -Depth 8
        if ($AsDictionary) { return ConvertFrom-Json -InputObject $json -AsHashtable }
        $made = ConvertFrom-Json -InputObject $json
        $made.recoveryPoint.createdAt = $Time
        $made
    }
}

AfterAll {
    Restore-TestExitCodeState -State $script:ExitCodeBefore
    Exit-NoAzureGuard -Saved $script:NoAzure
    Remove-TestModuleSince -Before $script:ModuleNamesBefore -RepoRoot $script:RepoRoot
}

Describe 'Select-AzureBackupRecoveryPoint, the matrix of cases' {

    AfterEach { Assert-NoRestCall }

    It 'gives the expected snapshot: <Name>' -ForEach $script:SelectionRow {
        $result = Invoke-SelectCase -Case $Case
        Assert-SnapshotEqual -Actual (Get-SelectionSnapshot -Result $result) -Expected $Case.expected
    }

    It 'gives the same result when the points come in the reverse order: <Name>' -ForEach $script:SelectionRow {
        $result = Invoke-SelectCase -Case $Case -Order 'reversed'
        Assert-SnapshotEqual -Actual (Get-SelectionSnapshot -Result $result) -Expected $Case.expected
    }

    It 'gives the same result when the points are rotated by one: <Name>' -ForEach $script:SelectionRow {
        $result = Invoke-SelectCase -Case $Case -Order 'rotated'
        Assert-SnapshotEqual -Actual (Get-SelectionSnapshot -Result $result) -Expected $Case.expected
    }
}

Describe 'Select-AzureBackupRecoveryPoint, what it returns' {

    AfterEach { Assert-NoRestCall }

    It 'returns exactly one object with the members that the callers read, in this order' {
        $result = @(Select-AzureBackupRecoveryPoint -Points @($script:Point['p09']))
        $result.Count | Should -Be 1
        @($result[0].PSObject.Properties.Name) | Should -Be @('available', 'reason', 'preference', 'fellBack', 'candidateCount', 'tier', 'tierNative', 'recoveryPoint', 'point', 'findings')
        $result[0].available | Should -BeOfType ([bool])
        $result[0].fellBack | Should -BeOfType ([bool])
        $result[0].candidateCount | Should -BeOfType ([int])
    }

    It 'returns the recoveryPoint of the contract the restore-provider-result contract with the tier that was selected, and no other member' {
        $result = Select-AzureBackupRecoveryPoint -Points @($script:Point['p09'])
        @($result.recoveryPoint.PSObject.Properties.Name) | Should -Be @('id', 'createdAt', 'tier', 'tierNative', 'consistency', 'source')
        $result.recoveryPoint.id | Should -BeExactly $script:Point['p09'].recoveryPoint.id
        $result.recoveryPoint.createdAt | Should -BeExactly '2026-11-09T08:00:00.0000000Z'
        $result.recoveryPoint.tier | Should -BeExactly 'snapshot'
        $result.recoveryPoint.tierNative | Should -BeExactly 'InstantRP'
        $result.recoveryPoint.consistency | Should -BeExactly 'application'
        $result.recoveryPoint.source | Should -BeExactly 'azure-backup'
    }

    It 'reports the tier that it selected, which is not the default tier of the point when the vault copy of a point that still has a snapshot is read' {
        Set-ModuleValue -Name 'VaultTierForcedRestore' -Value $true
        try { $result = Select-AzureBackupRecoveryPoint -Points @($script:Point['p09']) -Preference 'vault-only' }
        finally { Set-ModuleValue -Name 'VaultTierForcedRestore' -Value $false }
        $result.available | Should -BeTrue
        $result.tier | Should -BeExactly 'vault'
        $result.tierNative | Should -BeExactly 'HardenedRP'
        $result.recoveryPoint.tier | Should -BeExactly 'vault'
        $result.point.recoveryPoint.tier | Should -BeExactly 'vault'
        $script:Point['p09'].recoveryPoint.tier | Should -BeExactly 'snapshot'
    }

    It 'returns the point with the selected tier and every other member unchanged, and leaves the point it was given as it was' {
        $before = ConvertTo-Json -InputObject $script:Point['p07'] -Depth 8 -Compress
        $result = Select-AzureBackupRecoveryPoint -Points @($script:Point['p07'])
        (ConvertTo-Json -InputObject $script:Point['p07'] -Depth 8 -Compress) | Should -BeExactly $before
        $result.point.recoveryPoint.tier | Should -BeExactly 'vault'
        $result.point.recoveryPoint.tierNative | Should -BeExactly 'HardenedRP'
        $result.point.vaultId | Should -BeExactly $script:Point['p07'].vaultId
        $result.point.itemId | Should -BeExactly $script:Point['p07'].itemId
        $result.point.family | Should -BeExactly 'RecoveryServices'
        $result.point.kind | Should -BeExactly 'vm'
        @($result.point.tiers).Count | Should -Be 2
        [object]::ReferenceEquals($result.point, $script:Point['p07']) | Should -BeFalse
    }

    It 'returns no recoveryPoint and no point when nothing is available, and a closed restore-provider-result finding' {
        $result = Select-AzureBackupRecoveryPoint -Points @($script:Point['x-archive'])
        $result.available | Should -BeFalse
        $result.reason | Should -BeExactly 'retention'
        $result.recoveryPoint | Should -BeNullOrEmpty
        $result.point | Should -BeNullOrEmpty
        $result.tier | Should -BeNullOrEmpty
        $result.tierNative | Should -BeNullOrEmpty
        @($result.findings).Count | Should -Be 1
    }

    It 'has a recoveryPoint that the schema of the restore-provider-result contract accepts, for every available case of the matrix' -ForEach $script:SelectionRow {
        $result = Invoke-SelectCase -Case $Case
        if ($result.available) {
            $check = Test-JsonSchema -Value $result.recoveryPoint -Schema $script:RecoveryPointSchema
            $check.Valid | Should -BeTrue -Because $check.Message
        }
        else { $result.recoveryPoint | Should -BeNullOrEmpty }
    }

    It 'has findings that the closed finding of the restore-provider-result contract accepts, for every case of the matrix' -ForEach $script:SelectionRow {
        $result = Invoke-SelectCase -Case $Case
        foreach ($finding in @($result.findings)) {
            $check = Test-JsonSchema -Value $finding -Schema $script:FindingSchema
            $check.Valid | Should -BeTrue -Because $check.Message
            @($finding.PSObject.Properties.Name) | Should -Contain 'title'
        }
    }
}

Describe 'Select-AzureBackupRecoveryPoint, the preference' {

    AfterEach { Assert-NoRestCall }

    It 'is snapshot-first when none is given: it reads the snapshot of the newest point, and falls back to the vault tier when none is left' {
        $first = Select-AzureBackupRecoveryPoint -Points @($script:Point['p07'], $script:Point['p10'])
        $first.preference | Should -BeExactly 'snapshot-first'
        $script:PointName[$first.recoveryPoint.id] | Should -BeExactly 'p10'
        $first.tier | Should -BeExactly 'snapshot'
        $second = Select-AzureBackupRecoveryPoint -Points @($script:Point['p07'])
        $second.available | Should -BeTrue
        $second.fellBack | Should -BeTrue
        $second.tier | Should -BeExactly 'vault'
    }

    It 'accepts <Word> and reports it' -ForEach @(
        @{ Word = 'snapshot-first' }
        @{ Word = 'snapshot-only' }
        @{ Word = 'vault-only' }
    ) {
        (Select-AzureBackupRecoveryPoint -Points @($script:Point['p10']) -Preference $Word).preference | Should -BeExactly $Word
    }

    It 'refuses the preference <Name> with an ArgumentException that names the parameter' -ForEach @(
        @{ Name = 'in capitals'; Word = 'VAULT-ONLY' }
        @{ Name = 'with a capital'; Word = 'Snapshot-first' }
        @{ Name = 'with a space after it'; Word = 'snapshot-first ' }
        @{ Name = 'with a zero-width space after it'; Word = ('snapshot-only' + [string][char]0x200B) }
        @{ Name = 'with a soft hyphen inside it'; Word = ('snapshot-fi' + [string][char]0xAD + 'rst') }
        @{ Name = 'with a zero-width space in front of it'; Word = ([string][char]0x200B + 'vault-only') }
        @{ Name = 'that is the word of the manifest, snapshot'; Word = 'snapshot' }
        @{ Name = 'that is the word of the manifest, vault'; Word = 'vault' }
        @{ Name = 'that is the word of the manifest, any'; Word = 'any' }
        @{ Name = 'that is empty'; Word = '' }
        @{ Name = 'that is a number'; Word = 3 }
        @{ Name = 'that is a list of the right word'; Word = @('vault-only') }
    ) {
        $failure = $null
        try { [void](Select-AzureBackupRecoveryPoint -Points @($script:Point['p10']) -Preference $Word) }
        catch { $failure = $_.Exception }
        $failure | Should -BeOfType ([System.ArgumentException])
        $failure.ParamName | Should -BeExactly 'Preference'
    }

    It 'refuses a preference that is $null' {
        $failure = $null
        try { [void](Select-AzureBackupRecoveryPoint -Points @($script:Point['p10']) -Preference $null) }
        catch { $failure = $_.Exception }
        $failure | Should -BeOfType ([System.ArgumentException])
        $failure.ParamName | Should -BeExactly 'Preference'
    }

    It 'reads vault-only as the vault copy of a point whose snapshot is gone while a forced vault-tier restore is unknown, and as any vault copy when it is known' {
        $points = @($script:Point['p10'], $script:Point['p09'], $script:Point['p08'])
        (Select-AzureBackupRecoveryPoint -Points $points -Preference 'vault-only').available | Should -BeFalse
        Set-ModuleValue -Name 'VaultTierForcedRestore' -Value $true
        try { $forced = Select-AzureBackupRecoveryPoint -Points $points -Preference 'vault-only' }
        finally { Set-ModuleValue -Name 'VaultTierForcedRestore' -Value $false }
        $forced.available | Should -BeTrue
        $script:PointName[$forced.recoveryPoint.id] | Should -BeExactly 'p09'
        $forced.tier | Should -BeExactly 'vault'
        $forced.tierNative | Should -BeExactly 'HardenedRP'
        $forced.fellBack | Should -BeFalse
        $forced.findings.Count | Should -Be 0
    }

    It 'keeps snapshot-first and snapshot-only as they are when a forced vault-tier restore is known' {
        Set-ModuleValue -Name 'VaultTierForcedRestore' -Value $true
        try {
            $first = Select-AzureBackupRecoveryPoint -Points @($script:Point['p10'], $script:Point['p09'])
            $only = Select-AzureBackupRecoveryPoint -Points @($script:Point['p09'], $script:Point['p07']) -Preference 'snapshot-only'
        }
        finally { Set-ModuleValue -Name 'VaultTierForcedRestore' -Value $false }
        $script:PointName[$first.recoveryPoint.id] | Should -BeExactly 'p10'
        $first.tier | Should -BeExactly 'snapshot'
        $script:PointName[$only.recoveryPoint.id] | Should -BeExactly 'p09'
        $only.tier | Should -BeExactly 'snapshot'
    }
}

Describe 'Select-AzureBackupRecoveryPoint, the bound and the exact id' {

    AfterEach { Assert-NoRestCall }

    It 'reads At given as <Name>' -ForEach @(
        @{ Name = 'a [datetime] of kind Utc'; Value = [datetime]::new(2026, 11, 9, 8, 0, 0, [System.DateTimeKind]::Utc) }
        @{ Name = 'a [datetime] of kind Local that is the same instant'; Value = [datetime]::new(2026, 11, 9, 8, 0, 0, [System.DateTimeKind]::Utc).ToLocalTime() }
        @{ Name = 'a [datetime] of unspecified kind, which is UTC'; Value = [datetime]::new(2026, 11, 9, 8, 0, 0, [System.DateTimeKind]::Unspecified) }
        @{ Name = 'a [datetimeoffset] with an offset'; Value = [datetimeoffset]::new(2026, 11, 9, 13, 45, 0, [timespan]::FromMinutes(345)) }
        @{ Name = 'text with Z'; Value = '2026-11-09T08:00:00Z' }
        @{ Name = 'text with seven fractional digits and Z'; Value = '2026-11-09T08:00:00.0000000Z' }
        @{ Name = 'text with an offset'; Value = '2026-11-09T13:45:00+05:45' }
        @{ Name = 'text with a negative offset'; Value = '2026-11-09T01:00:00-07:00' }
        @{ Name = 'text with no zone, which is UTC'; Value = '2026-11-09T08:00:00' }
    ) {
        $result = Select-AzureBackupRecoveryPoint -Points @($script:Point['p10'], $script:Point['p09'], $script:Point['p08']) -At $Value
        $script:PointName[$result.recoveryPoint.id] | Should -BeExactly 'p09'
        $result.candidateCount | Should -Be 2
    }

    It 'reads Now given as <Name>, the same way as At' -ForEach @(
        @{ Name = 'a [datetime] of kind Local'; Value = [datetime]::new(2026, 11, 9, 8, 0, 0, [System.DateTimeKind]::Utc).ToLocalTime() }
        @{ Name = 'a [datetimeoffset]'; Value = [datetimeoffset]::new(2026, 11, 9, 8, 0, 0, [timespan]::Zero) }
        @{ Name = 'text with an offset'; Value = '2026-11-09T13:45:00+05:45' }
        @{ Name = 'text with no zone'; Value = '2026-11-09T08:00:00' }
    ) {
        $result = Select-AzureBackupRecoveryPoint -Points @($script:Point['p10'], $script:Point['p09'], $script:Point['p08']) -Now $Value
        $script:PointName[$result.recoveryPoint.id] | Should -BeExactly 'p09'
    }

    It 'reads a [datetime] of unspecified kind as UTC and not as the time of this machine, whichever side of UTC the machine is on: a bound an hour before a point leaves it out, and a bound at the point keeps it' {
        $points = @($script:Point['p10'], $script:Point['p09'], $script:Point['p08'])
        $before = Select-AzureBackupRecoveryPoint -Points $points -At ([datetime]::new(2026, 11, 9, 7, 0, 0, [System.DateTimeKind]::Unspecified))
        $script:PointName[$before.recoveryPoint.id] | Should -BeExactly 'p08'
        $at = Select-AzureBackupRecoveryPoint -Points $points -Now ([datetime]::new(2026, 11, 9, 8, 0, 0, [System.DateTimeKind]::Unspecified))
        $script:PointName[$at.recoveryPoint.id] | Should -BeExactly 'p09'
        $text = Select-AzureBackupRecoveryPoint -Points $points -At '2026-11-09T07:00:00'
        $script:PointName[$text.recoveryPoint.id] | Should -BeExactly 'p08'
    }

    It 'refuses <Parameter> given as <Name> with an ArgumentException that names the parameter' -ForEach @(
        @{ Parameter = 'At'; Name = 'text that is no date'; Value = 'yesterday' }
        @{ Parameter = 'At'; Name = 'a date with no time'; Value = '2026-11-09' }
        @{ Parameter = 'At'; Name = 'a time with no seconds'; Value = '2026-11-09T08:00Z' }
        @{ Parameter = 'At'; Name = 'eight fractional digits'; Value = '2026-11-09T08:00:00.12345678Z' }
        @{ Parameter = 'At'; Name = 'a space for the T'; Value = '2026-11-09 08:00:00Z' }
        @{ Parameter = 'At'; Name = 'a lower-case t'; Value = '2026-11-09t08:00:00Z' }
        @{ Parameter = 'At'; Name = 'text with a line feed at the end'; Value = ("2026-11-09T08:00:00Z" + "`n") }
        @{ Parameter = 'At'; Name = 'digits of another script'; Value = (([string][char]0x0662) + '026-11-09T08:00:00Z') }
        @{ Parameter = 'At'; Name = 'a number'; Value = 20261109 }
        @{ Parameter = 'At'; Name = 'an empty text'; Value = '' }
        @{ Parameter = 'Now'; Name = 'text that is no date'; Value = 'now' }
        @{ Parameter = 'Now'; Name = 'a date with no time'; Value = '2026-11-09' }
        @{ Parameter = 'Now'; Name = 'a number'; Value = 1 }
    ) {
        $failure = $null
        $arguments = @{ Points = @($script:Point['p10']) }
        $arguments[$Parameter] = $Value
        try { [void](Select-AzureBackupRecoveryPoint @arguments) }
        catch { $failure = $_.Exception }
        $failure | Should -BeOfType ([System.ArgumentException])
        $failure.ParamName | Should -BeExactly $Parameter
    }

    It 'ignores a bound that is $null, and takes the newest point' {
        $result = Select-AzureBackupRecoveryPoint -Points @($script:Point['p10'], $script:Point['p09']) -At $null -Now $null
        $script:PointName[$result.recoveryPoint.id] | Should -BeExactly 'p10'
    }

    It 'finds an exact id whatever its letter case, and not an id that has an invisible character in it' {
        $id = $script:Point['p08'].recoveryPoint.id
        $points = @($script:Point['p10'], $script:Point['p09'], $script:Point['p08'])
        $upper = Select-AzureBackupRecoveryPoint -Points $points -RecoveryPointId $id.ToUpperInvariant()
        $script:PointName[$upper.recoveryPoint.id] | Should -BeExactly 'p08'
        $lower = Select-AzureBackupRecoveryPoint -Points $points -RecoveryPointId $id.ToLowerInvariant()
        $script:PointName[$lower.recoveryPoint.id] | Should -BeExactly 'p08'
        $hidden = Select-AzureBackupRecoveryPoint -Points $points -RecoveryPointId ($id.Substring(0, $id.Length - 1) + [string][char]0x200B + $id.Substring($id.Length - 1))
        $hidden.available | Should -BeFalse
        $hidden.reason | Should -BeExactly 'retention'
        $short = Select-AzureBackupRecoveryPoint -Points $points -RecoveryPointId '9100000000000008'
        $short.available | Should -BeFalse
    }

    It 'does not take a point whose id only starts like the one that was asked for' {
        $id = $script:Point['p08'].recoveryPoint.id
        $result = Select-AzureBackupRecoveryPoint -Points @($script:Point['p08']) -RecoveryPointId ($id + '0')
        $result.available | Should -BeFalse
        $result = Select-AzureBackupRecoveryPoint -Points @($script:Point['p08']) -RecoveryPointId ($id.Substring(0, $id.Length - 1))
        $result.available | Should -BeFalse
    }

    It 'refuses a RecoveryPointId that is <Name> with an ArgumentException that names the parameter' -ForEach @(
        @{ Name = 'an empty text'; Value = '' }
        @{ Name = 'blank'; Value = '   ' }
        @{ Name = 'a number'; Value = 42 }
        @{ Name = 'a list'; Value = @('a') }
    ) {
        $failure = $null
        try { [void](Select-AzureBackupRecoveryPoint -Points @($script:Point['p10']) -RecoveryPointId $Value) }
        catch { $failure = $_.Exception }
        $failure | Should -BeOfType ([System.ArgumentException])
        $failure.ParamName | Should -BeExactly 'RecoveryPointId'
    }

    It 'takes no exact id when it is $null' {
        $result = Select-AzureBackupRecoveryPoint -Points @($script:Point['p10'], $script:Point['p09']) -RecoveryPointId $null
        $script:PointName[$result.recoveryPoint.id] | Should -BeExactly 'p10'
    }

    It 'breaks a tie by the id, ignoring letter case and not by the order of the ids in a table: a2 before B1' {
        $first = New-NormalizedPoint -Suffix 'B1' -Time '2026-11-08T08:00:00.0000000Z'
        $second = New-NormalizedPoint -Suffix 'a2' -Time '2026-11-08T08:00:00.0000000Z'
        foreach ($order in @(@($first, $second), @($second, $first))) {
            $result = Select-AzureBackupRecoveryPoint -Points $order
            $result.recoveryPoint.id | Should -BeLike '*/recoveryPoints/a2'
        }
    }

    It 'breaks a tie by the id under a culture that sorts the id differently from the ordinal order (cs-CZ: ch comes after h)' {
        $first = New-NormalizedPoint -Suffix 'ch' -Time '2026-11-08T08:00:00.0000000Z'
        $second = New-NormalizedPoint -Suffix 'h' -Time '2026-11-08T08:00:00.0000000Z'
        $before = [cultureinfo]::CurrentCulture
        try {
            [cultureinfo]::CurrentCulture = [cultureinfo]::GetCultureInfo('cs-CZ')
            $result = Select-AzureBackupRecoveryPoint -Points @($second, $first)
        }
        finally { [cultureinfo]::CurrentCulture = $before }
        $result.recoveryPoint.id | Should -BeLike '*/recoveryPoints/ch'
    }

    It 'chooses by the instant and not by the text of the time: a point whose text has no fraction is not newer for that' {
        $first = New-NormalizedPoint -Suffix '1' -Time '2026-11-08T08:00:00.5000000Z'
        $second = New-NormalizedPoint -Suffix '2' -Time '2026-11-08T08:00:00Z'
        (Select-AzureBackupRecoveryPoint -Points @($second, $first)).recoveryPoint.id | Should -BeLike '*/recoveryPoints/1'
        (Select-AzureBackupRecoveryPoint -Points @($first, $second)).recoveryPoint.id | Should -BeLike '*/recoveryPoints/1'
    }
}

Describe 'Select-AzureBackupRecoveryPoint, the shapes of its inputs' {

    AfterEach { Assert-NoRestCall }

    It 'reads dictionaries as it reads objects: <Name>' -ForEach $script:SelectionRow {
        $result = Invoke-SelectCase -Case $Case -AsDictionary
        Assert-SnapshotEqual -Actual (Get-SelectionSnapshot -Result $result) -Expected $Case.expected
    }

    It 'returns the same result for a list of one point, of two and of a point that is not in a list' {
        $one = Select-AzureBackupRecoveryPoint -Points @($script:Point['p09'])
        $two = Select-AzureBackupRecoveryPoint -Points @($script:Point['p09'], $script:Point['p08'])
        $bare = Select-AzureBackupRecoveryPoint -Points $script:Point['p09']
        foreach ($result in @($one, $two, $bare)) { $script:PointName[$result.recoveryPoint.id] | Should -BeExactly 'p09' }
        $one.candidateCount | Should -Be 1
        $two.candidateCount | Should -Be 2
        $bare.candidateCount | Should -Be 1
    }

    It 'says that nothing was given for $null, an empty list and a list of $null, and for items that are no points' {
        foreach ($points in @(@(), @($null), @($null, $null), @('text', 12, $true), (, @($script:Point['p09'], $script:Point['p08'])))) {
            $result = Select-AzureBackupRecoveryPoint -Points $points
            $result.available | Should -BeFalse
            $result.reason | Should -BeExactly 'retention'
            $result.candidateCount | Should -Be 0
            $result.findings[0].title | Should -BeExactly 'No recovery point can be restored under the preference snapshot-first: none that can be read was given.'
        }
        $absent = Select-AzureBackupRecoveryPoint -Points $null
        $absent.available | Should -BeFalse
        $absent.findings[0].title | Should -BeExactly 'No recovery point can be restored under the preference snapshot-first: none that can be read was given.'
    }

    It 'skips what it cannot read and still takes the point that it can: <Name>' -ForEach @(
        @{ Name = 'a point without recoveryPoint'; Drop = 'recoveryPoint' }
        @{ Name = 'a point without family'; Drop = 'family' }
        @{ Name = 'a point without any instant'; Drop = 'both-times' }
    ) {
        $bad = ConvertTo-DictionaryPoint -Point $script:Point['p10']
        if ($Drop -ceq 'both-times') { [void]$bad.Remove('createdAtUtc'); $bad['recoveryPoint'].Remove('createdAt') }
        else { [void]$bad.Remove($Drop) }
        $result = Select-AzureBackupRecoveryPoint -Points @($bad, $script:Point['p09'])
        $script:PointName[$result.recoveryPoint.id] | Should -BeExactly 'p09'
        $result.candidateCount | Should -Be 1
    }

    It 'skips a point whose id is not a text, or is empty' {
        foreach ($id in @(5, '', $true)) {
            $bad = ConvertTo-DictionaryPoint -Point $script:Point['p10']
            $bad['recoveryPoint']['id'] = $id
            $result = Select-AzureBackupRecoveryPoint -Points @($bad, $script:Point['p09'])
            $script:PointName[$result.recoveryPoint.id] | Should -BeExactly 'p09'
        }
    }

    It 'reads the instant of the point from <Name>' -ForEach @(
        @{ Name = 'createdAtUtc given as text with Z'; Time = '2026-11-08T08:00:00.0000000Z'; Source = 'createdAtUtc' }
        @{ Name = 'createdAtUtc given as text with an offset'; Time = '2026-11-08T13:45:00+05:45'; Source = 'createdAtUtc' }
        @{ Name = 'createdAtUtc given as text with no zone, which is UTC'; Time = '2026-11-08T08:00:00'; Source = 'createdAtUtc' }
        @{ Name = 'createdAtUtc given as a [datetime] of unspecified kind, which is UTC and not the time of this machine'; Time = [datetime]::new(2026, 11, 8, 8, 0, 0, [System.DateTimeKind]::Unspecified); Source = 'createdAtUtc' }
        @{ Name = 'createdAtUtc given as a [datetime] of kind Local that is the same instant'; Time = [datetime]::new(2026, 11, 8, 8, 0, 0, [System.DateTimeKind]::Utc).ToLocalTime(); Source = 'createdAtUtc' }
        @{ Name = 'createdAt of the recoveryPoint when createdAtUtc is not there'; Time = '2026-11-08T08:00:00.0000000Z'; Source = 'createdAt' }
    ) {
        $point = ConvertTo-DictionaryPoint -Point (New-NormalizedPoint -Suffix 'x1' -Time '2026-11-08T08:00:00.0000000Z')
        if ($Source -ceq 'createdAtUtc') {
            # createdAt names another instant, so that only createdAtUtc can give the result.
            $point['createdAtUtc'] = $Time
            $point['recoveryPoint']['createdAt'] = '2026-01-01T00:00:00Z'
        }
        else { [void]$point.Remove('createdAtUtc'); $point['recoveryPoint']['createdAt'] = $Time }
        $result = Select-AzureBackupRecoveryPoint -Points @($point)
        $result.available | Should -BeTrue
        $result.recoveryPoint.createdAt | Should -BeExactly '2026-11-08T08:00:00.0000000Z'
    }

    It 'reads the tiers as a list, as one entry that is not in a list, and with entries that are dictionaries or objects' {
        $listed = New-NormalizedPoint -Suffix 'l1' -Tier @(@{ type = 'InstantRP'; status = 'Valid' })
        $single = New-NormalizedPoint -Suffix 's1' -Tier @(@{ type = 'InstantRP'; status = 'Valid' })
        $single.tiers = $single.tiers[0]
        $table = New-NormalizedPoint -Suffix 't1' -Tier @(@{ type = 'InstantRP'; status = 'Valid' })
        $table.tiers = @(@{ type = 'InstantRP'; status = 'Valid' })
        $bareTable = New-NormalizedPoint -Suffix 'b1' -Tier @(@{ type = 'InstantRP'; status = 'Valid' })
        $bareTable.tiers = @{ type = 'InstantRP'; status = 'Valid' }
        foreach ($point in @($listed, $single, $table, $bareTable)) {
            $result = Select-AzureBackupRecoveryPoint -Points @($point) -Preference 'snapshot-only'
            $result.available | Should -BeTrue
            $result.tier | Should -BeExactly 'snapshot'
        }
    }

    It 'does not take a point for a candidate when its tiers are <Name>' -ForEach @(
        @{ Name = 'absent'; Mutate = { param($p) $p.PSObject.Properties.Remove('tiers') } }
        @{ Name = 'a text'; Mutate = { param($p) $p.tiers = 'InstantRP' } }
        @{ Name = 'a number'; Mutate = { param($p) $p.tiers = 5 } }
        @{ Name = 'a list of texts'; Mutate = { param($p) $p.tiers = @('InstantRP', 'Valid') } }
        @{ Name = 'entries without a status'; Mutate = { param($p) $p.tiers = @([pscustomobject]@{ type = 'InstantRP' }) } }
        @{ Name = 'entries without a type'; Mutate = { param($p) $p.tiers = @([pscustomobject]@{ status = 'Valid' }) } }
        @{ Name = 'entries whose status is not a text'; Mutate = { param($p) $p.tiers = @([pscustomobject]@{ type = 'InstantRP'; status = $true }) } }
        @{ Name = 'entries whose type is not a text'; Mutate = { param($p) $p.tiers = @([pscustomobject]@{ type = 7; status = 'Valid' }) } }
    ) {
        $point = New-NormalizedPoint -Suffix 'm1'
        & $Mutate $point
        $result = Select-AzureBackupRecoveryPoint -Points @($point)
        $result.available | Should -BeFalse
        $result.candidateCount | Should -Be 0
    }

    It 'does not read a point of the family <Family>' -ForEach @(
        @{ Family = 'recoveryservices' }
        @{ Family = 'RecoveryServices ' }
        @{ Family = 'SiteRecovery' }
        @{ Family = '' }
    ) {
        $point = New-NormalizedPoint -Suffix 'f1' -Family $Family
        $result = Select-AzureBackupRecoveryPoint -Points @($point, $script:Point['p09'])
        $script:PointName[$result.recoveryPoint.id] | Should -BeExactly 'p09'
        $result.candidateCount | Should -Be 1
        # Alone, it is a point that cannot be read, and the finding says so and not that it has no copy.
        $alone = Select-AzureBackupRecoveryPoint -Points @($point)
        $alone.available | Should -BeFalse
        $alone.findings[0].title | Should -BeExactly 'No recovery point can be restored under the preference snapshot-first: none that can be read was given.'
    }

    It 'reads the words of the family of the point and no others: <Name>' -ForEach @(
        @{ Name = 'a Recovery Services point whose entries use the Data Protection words'; Family = 'RecoveryServices'; Tier = @(@{ type = 'OperationalStore'; status = 'COMMITTED' }) }
        @{ Name = 'a Recovery Services point whose status is the Data Protection state'; Family = 'RecoveryServices'; Tier = @(@{ type = 'InstantRP'; status = 'COMMITTED' }) }
        @{ Name = 'a Data Protection point whose entries use the Recovery Services words'; Family = 'DataProtection'; Tier = @(@{ type = 'InstantRP'; status = 'Valid' }) }
        @{ Name = 'a Data Protection point whose state is the Recovery Services status'; Family = 'DataProtection'; Tier = @(@{ type = 'OperationalStore'; status = 'Valid' }) }
        @{ Name = 'a Data Protection point whose state is not in capitals'; Family = 'DataProtection'; Tier = @(@{ type = 'OperationalStore'; status = 'Committed' }) }
    ) {
        $point = New-NormalizedPoint -Suffix 'w1' -Family $Family -Tier $Tier
        (Select-AzureBackupRecoveryPoint -Points @($point)).available | Should -BeFalse
    }

    It 'does not take <Name> for the word of a tier or of a status' -ForEach @(
        @{ Name = 'a status with a zero-width space after Valid'; Tier = @(@{ type = 'InstantRP'; status = ('Valid' + [string][char]0x200B) }) }
        @{ Name = 'a status with a soft hyphen inside Valid'; Tier = @(@{ type = 'InstantRP'; status = ('Va' + [string][char]0xAD + 'lid') }) }
        @{ Name = 'a status in lower case'; Tier = @(@{ type = 'InstantRP'; status = 'valid' }) }
        @{ Name = 'a status that is Deleted'; Tier = @(@{ type = 'InstantRP'; status = 'Deleted' }) }
        @{ Name = 'a status that is Rehydrated'; Tier = @(@{ type = 'InstantRP'; status = 'Rehydrated' }) }
        @{ Name = 'a type with a zero-width space after InstantRP'; Tier = @(@{ type = ('InstantRP' + [string][char]0x200B); status = 'Valid' }) }
        @{ Name = 'a type with a soft hyphen inside HardenedRP'; Tier = @(@{ type = ('Harde' + [string][char]0xAD + 'nedRP'); status = 'Valid' }) }
        @{ Name = 'a type in lower case'; Tier = @(@{ type = 'instantrp'; status = 'Valid' }) }
        @{ Name = 'a type that is the archive tier'; Tier = @(@{ type = 'ArchivedRP'; status = 'Valid' }) }
        @{ Name = 'a type that is a word nobody documented'; Tier = @(@{ type = 'ColdRP'; status = 'Valid' }) }
    ) {
        $point = New-NormalizedPoint -Suffix 'c1' -Tier $Tier
        $result = Select-AzureBackupRecoveryPoint -Points @($point)
        $result.available | Should -BeFalse
        $result.candidateCount | Should -Be 0
    }

    It 'reads the copies of a point whatever the order of its entries' {
        $forward = New-NormalizedPoint -Suffix 'o1' -Tier @(@{ type = 'InstantRP'; status = 'Valid' }, @{ type = 'HardenedRP'; status = 'Valid' })
        $backward = New-NormalizedPoint -Suffix 'o1' -Tier @(@{ type = 'HardenedRP'; status = 'Valid' }, @{ type = 'InstantRP'; status = 'Valid' })
        foreach ($point in @($forward, $backward)) {
            (Select-AzureBackupRecoveryPoint -Points @($point) -Preference 'snapshot-only').tierNative | Should -BeExactly 'InstantRP'
            Set-ModuleValue -Name 'VaultTierForcedRestore' -Value $true
            try { (Select-AzureBackupRecoveryPoint -Points @($point) -Preference 'vault-only').tierNative | Should -BeExactly 'HardenedRP' }
            finally { Set-ModuleValue -Name 'VaultTierForcedRestore' -Value $false }
        }
    }

    It 'changes nothing it was given' {
        $points = @($script:Point['p10'], $script:Point['p07'], $script:Point['x-archive'])
        $before = ConvertTo-Json -InputObject $points -Depth 8 -Compress
        foreach ($preference in @('snapshot-first', 'snapshot-only', 'vault-only')) { [void](Select-AzureBackupRecoveryPoint -Points $points -Preference $preference -At '2026-11-09T00:00:00Z') }
        (ConvertTo-Json -InputObject $points -Depth 8 -Compress) | Should -BeExactly $before
    }

    It 'keeps every member of a point that is a dictionary, in its own copy' {
        $table = ConvertTo-DictionaryPoint -Point $script:Point['p09']
        $result = Select-AzureBackupRecoveryPoint -Points @($table)
        $result.point | Should -BeOfType ([pscustomobject])
        $result.point.vaultId | Should -BeExactly $table['vaultId']
        $result.point.recoveryPoint.tier | Should -BeExactly 'snapshot'
        $table['recoveryPoint'] | Should -BeOfType ([System.Collections.IDictionary])
        [object]::ReferenceEquals($result.point, $table) | Should -BeFalse
    }
}

Describe 'Select-AzureBackupRecoveryPoint, the consistency and the source of the point' {

    AfterEach { Assert-NoRestCall }

    It 'passes the word <Word> of the contract through' -ForEach @(
        @{ Word = 'application' }
        @{ Word = 'file-system' }
        @{ Word = 'crash' }
        @{ Word = 'unknown' }
    ) {
        $point = New-NormalizedPoint -Suffix 'k1' -Consistency $Word
        (Select-AzureBackupRecoveryPoint -Points @($point)).recoveryPoint.consistency | Should -BeExactly $Word
    }

    It 'never guesses a consistency: <Name> is unknown' -ForEach @(
        @{ Name = 'the Azure word AppConsistent'; Word = 'AppConsistent' }
        @{ Name = 'the Azure word CrashConsistent'; Word = 'CrashConsistent' }
        @{ Name = 'a word of the contract in capitals'; Word = 'Crash' }
        @{ Name = 'a word of the contract with a zero-width space'; Word = ('crash' + [string][char]0x200B) }
        @{ Name = 'a word with a soft hyphen inside'; Word = ('appli' + [string][char]0xAD + 'cation') }
        @{ Name = 'a word that nobody documented'; Word = 'SomethingNew' }
        @{ Name = 'an empty text'; Word = '' }
    ) {
        $point = New-NormalizedPoint -Suffix 'k2' -Consistency $Word
        (Select-AzureBackupRecoveryPoint -Points @($point)).recoveryPoint.consistency | Should -BeExactly 'unknown'
    }

    It 'says unknown when the point has no consistency at all, and a consistency that is not a text' {
        $absent = ConvertTo-DictionaryPoint -Point (New-NormalizedPoint -Suffix 'k3')
        [void]$absent['recoveryPoint'].Remove('consistency')
        (Select-AzureBackupRecoveryPoint -Points @($absent)).recoveryPoint.consistency | Should -BeExactly 'unknown'
        $number = ConvertTo-DictionaryPoint -Point (New-NormalizedPoint -Suffix 'k4')
        $number['recoveryPoint']['consistency'] = 5
        (Select-AzureBackupRecoveryPoint -Points @($number)).recoveryPoint.consistency | Should -BeExactly 'unknown'
    }

    It 'carries every documented Azure word of the manifest through the normalizer to its contract word, and an undocumented word as unknown' {
$expected = @{ AppConsistent = 'application'; FileSystemConsistent = 'file-system'; CrashConsistent = 'crash' }
        foreach ($word in @($expected.Keys) + @('InventedConsistent')) {
            $rest = ConvertFrom-Json -InputObject (ConvertTo-Json -InputObject $script:Document.points.p09.rest -Depth 8)
            $rest.properties.recoveryPointType = $word
            $normalized = @(ConvertTo-RestoreRecoveryPoint -Point $rest)
            $result = Select-AzureBackupRecoveryPoint -Points $normalized
            $want = $(if ($expected.ContainsKey($word)) { $expected[$word] } else { 'unknown' })
            $result.recoveryPoint.consistency | Should -BeExactly $want
        }
    }

    It 'keeps the source of the point, and says azure-backup when the point has none' {
        $named = New-NormalizedPoint -Suffix 'z1'
        $named.recoveryPoint.source = 'azure-backup'
        (Select-AzureBackupRecoveryPoint -Points @($named)).recoveryPoint.source | Should -BeExactly 'azure-backup'
        $other = New-NormalizedPoint -Suffix 'z2'
        $other.recoveryPoint.source = 'another-source'
        (Select-AzureBackupRecoveryPoint -Points @($other)).recoveryPoint.source | Should -BeExactly 'another-source'
        $none = ConvertTo-DictionaryPoint -Point (New-NormalizedPoint -Suffix 'z3')
        [void]$none['recoveryPoint'].Remove('source')
        (Select-AzureBackupRecoveryPoint -Points @($none)).recoveryPoint.source | Should -BeExactly 'azure-backup'
        $empty = ConvertTo-DictionaryPoint -Point (New-NormalizedPoint -Suffix 'z4')
        $empty['recoveryPoint']['source'] = ''
        (Select-AzureBackupRecoveryPoint -Points @($empty)).recoveryPoint.source | Should -BeExactly 'azure-backup'
    }

    It 'writes the instant of the point as UTC text with seven digits, from a point that gave it as a [datetime]' {
        $point = ConvertTo-DictionaryPoint -Point (New-NormalizedPoint -Suffix 'z5')
        [void]$point.Remove('createdAtUtc')
        $point['recoveryPoint']['createdAt'] = [datetime]::new(2026, 11, 8, 8, 0, 0, 123, [System.DateTimeKind]::Utc)
        (Select-AzureBackupRecoveryPoint -Points @($point)).recoveryPoint.createdAt | Should -BeExactly '2026-11-08T08:00:00.1230000Z'
    }
}

Describe 'the synthetic points and the observed points that the selection reads' {

    AfterEach { Assert-NoRestCall }

    It 'reads the synthetic point <Name> through the normalizer as the tier and the consistency that the fixture expects' -ForEach @(
        @{ Name = 'p10' }, @{ Name = 'p09' }, @{ Name = 'p08' }, @{ Name = 'p07' }, @{ Name = 'p06' }, @{ Name = 'p05' }
        @{ Name = 't1' }, @{ Name = 't2' }, @{ Name = 'v1' }, @{ Name = 'v2' }, @{ Name = 'd3' }, @{ Name = 'd2' }, @{ Name = 'd1' }
    ) {
        $expect = $script:Document.points.$Name.expect
        $point = $script:Point[$Name]
        $point.recoveryPoint.tier | Should -BeExactly $expect.tier
        $point.recoveryPoint.tierNative | Should -BeExactly $expect.tierNative
        $point.recoveryPoint.consistency | Should -BeExactly $expect.consistency
    }

    It 'is labelled synthetic, and says that nothing in it was observed' {
        $script:Document.label | Should -BeExactly 'synthetic'
        $script:Document.note | Should -Match 'not observed|Nothing here is counted as observed'
    }

    It 'chooses among the five IaaS VM points of a recorded read' {
        $path = Join-Path $script:RepoRoot 'tests' 'stage-framework' 'fixtures' 'spike' 'recovery-points' 'recovery-points.json'
        if (Skip-WhenNoRecording -Path $path) { return }
        $observed = Get-Content -LiteralPath $path -Raw | ConvertFrom-Json
        $points = @($observed.value | ForEach-Object { ConvertTo-RestoreRecoveryPoint -Point $_ })
        $points.Count | Should -Be 5
        $latest = Select-AzureBackupRecoveryPoint -Points $points
        $latest.recoveryPoint.id | Should -BeLike '*/recoveryPoints/1103801683491530'
        $latest.tier | Should -BeExactly 'snapshot'
        $latest.tierNative | Should -BeExactly 'InstantRP'
        $latest.recoveryPoint.consistency | Should -BeExactly 'crash'
        $latest.candidateCount | Should -Be 5
        $vaultOnly = Select-AzureBackupRecoveryPoint -Points $points -Preference 'vault-only'
        $vaultOnly.recoveryPoint.id | Should -BeLike '*/recoveryPoints/1092577765290440'
        $vaultOnly.tier | Should -BeExactly 'vault'
        $vaultOnly.tierNative | Should -BeExactly 'HardenedRP'
        $old = Select-AzureBackupRecoveryPoint -Points $points -At '2026-10-31T23:59:59Z'
        $old.recoveryPoint.id | Should -BeLike '*/recoveryPoints/1092577765290440'
        $old.fellBack | Should -BeTrue
        $old.candidateCount | Should -Be 2
        $old.findings[0].id | Should -BeExactly 'snapshot-retention-expired'
        (Select-AzureBackupRecoveryPoint -Points $points -Preference 'snapshot-only' -At '2026-10-31T23:59:59Z').available | Should -BeFalse
    }

    It 'reads the file-system consistent point of a recorded read' {
        $path = Join-Path $script:RepoRoot 'tests' 'core-security' 'fixtures' 'api' 'backup-threat-verdict' 'recovery-point.json'
        if (Skip-WhenNoRecording -Path $path) { return }
        $observed = Get-Content -LiteralPath $path -Raw | ConvertFrom-Json
        $result = Select-AzureBackupRecoveryPoint -Points @(ConvertTo-RestoreRecoveryPoint -Point $observed)
        $result.available | Should -BeTrue
        $result.recoveryPoint.consistency | Should -BeExactly 'file-system'
        $result.tier | Should -BeExactly 'snapshot'
    }
}

Describe 'the facts that the module pins to the recorded manifest' {

    AfterEach { Assert-NoRestCall }

    It 'holds the Cross Subscription Restore property path of the recorded manifest' {
        if (Skip-WhenNoRecording -Path (Join-Path $script:RepoRoot 'tests' 'azure-backup-restore' 'fixtures' 'api' 'outcome.json')) { return }
        $outcome = Get-SpikeOutcome
        (Get-ModuleValue -Name 'VaultCsrPropertyPath') | Should -BeExactly $outcome.vaultCsrPropertyPath
        $outcome.observed | Should -Contain 'vaultCsrPropertyPath'
    }

    It 'holds the Cross Region Restore property path of the recorded manifest' {
        if (Skip-WhenNoRecording -Path (Join-Path $script:RepoRoot 'tests' 'azure-backup-restore' 'fixtures' 'api' 'outcome.json')) { return }
        $outcome = Get-SpikeOutcome
        (Get-ModuleValue -Name 'VaultCrrPropertyPath') | Should -BeExactly $outcome.vaultCrrPropertyPath
        $outcome.observed | Should -Contain 'vaultCrrPropertyPath'
    }

    It 'reads vaultTierForcedRestore as the manifest has it, false and documented only, so that observing it forces a decision' {
        if (Skip-WhenNoRecording -Path (Join-Path $script:RepoRoot 'tests' 'azure-backup-restore' 'fixtures' 'api' 'outcome.json')) { return }
        $outcome = Get-SpikeOutcome
        $outcome.vaultTierForcedRestore | Should -BeOfType ([bool])
        $outcome.vaultTierForcedRestore | Should -BeFalse
        $outcome.documentedOnly | Should -Contain 'vaultTierForcedRestore'
        $outcome.observed | Should -Not -Contain 'vaultTierForcedRestore'
        $value = Get-ModuleValue -Name 'VaultTierForcedRestore'
        $value | Should -BeOfType ([bool])
        $value | Should -BeFalse
    }

    It 'reads the three tier words of the manifest for a Recovery Services point, snapshot, vault and archive, and no other' {
        if (Skip-WhenNoRecording -Path (Join-Path $script:RepoRoot 'tests' 'azure-backup-restore' 'fixtures' 'api' 'outcome.json')) { return }
        $outcome = Get-SpikeOutcome
        $rule = (Get-ModuleValue -Name 'TierRule')['RecoveryServices']
        (@($outcome.tierEnum) -join '|') | Should -BeExactly (@($rule.Snapshot, $rule.Vault, $rule.Archive) -join '|')
        $rule.Valid | Should -BeExactly 'Valid'
        $rule.Keys.Count | Should -Be 4
    }

    It 'reads the Data Protection words and the state COMMITTED as documented and not observed' {
        $rule = (Get-ModuleValue -Name 'TierRule')['DataProtection']
        $rule.Snapshot | Should -BeExactly 'OperationalStore'
        $rule.Vault | Should -BeExactly 'VaultStore'
        $rule.Archive | Should -BeExactly 'ArchiveStore'
        $rule.Valid | Should -BeExactly 'COMMITTED'
        (Get-ModuleValue -Name 'TierRule').Count | Should -Be 2
    }

    It 'holds the preference words and the consistency words of the contract, each once' {
        $preference = Get-ModuleValue -Name 'PreferenceWord'
        $consistency = Get-ModuleValue -Name 'ConsistencyWord'
        ($preference -join '|') | Should -BeExactly 'snapshot-first|snapshot-only|vault-only'
        ($consistency -join '|') | Should -BeExactly 'application|file-system|crash|unknown'
    }
}

Describe 'Test-AzureBackupRestoreEligibility, the matrix of cases' {

    AfterEach { Assert-NoRestCall }

    It 'gives the expected snapshot: <Name>' -ForEach $script:EligibilityRow {
        $bundle = New-EligibilityInput -Case $Case
        $result = Test-AzureBackupRestoreEligibility @bundle
        Assert-SnapshotEqual -Actual (Get-EligibilitySnapshot -Result $result) -Expected $Case.expected
    }

    It 'gives the same snapshot from dictionaries: <Name>' -ForEach $script:EligibilityRow {
        $bundle = New-EligibilityInput -Case $Case -AsDictionary
        $result = Test-AzureBackupRestoreEligibility @bundle
        Assert-SnapshotEqual -Actual (Get-EligibilitySnapshot -Result $result) -Expected $Case.expected
    }
}

Describe 'Test-AzureBackupRestoreEligibility, what it returns' {

    AfterEach { Assert-NoRestCall }

    It 'returns exactly one object with the members that the callers read, in this order' {
        $bundle = New-EligibilityInput -Case $script:EligibilityDocument.cases[0]
        $result = @(Test-AzureBackupRestoreEligibility @bundle)
        $result.Count | Should -Be 1
        (@($result[0].PSObject.Properties.Name) -join '|') | Should -BeExactly 'eligible|reason|tier|crossSubscription|crossRegion|crossRegionRestore|missingInput|findings'
        $result[0].eligible | Should -BeOfType ([bool])
    }

    It 'has findings that the closed finding of the restore-provider-result contract accepts, with the severity and the category of the table of the module: <Name>' -ForEach $script:EligibilityRow {
        $bundle = New-EligibilityInput -Case $Case
        $result = Test-AzureBackupRestoreEligibility @bundle
        $rule = Get-ModuleValue -Name 'FindingRule'
        foreach ($finding in @($result.findings)) {
            $check = Test-JsonSchema -Value $finding -Schema $script:FindingSchema
            $check.Valid | Should -BeTrue -Because $check.Message
            $rule.ContainsKey($finding.id) | Should -BeTrue
            $finding.severity | Should -BeExactly $rule[$finding.id].Severity
            $finding.category | Should -BeExactly $rule[$finding.id].Category
        }
    }

    It 'refuses with one of the three reasons of the registry and with at least one finding, and an eligible result has no reason: <Name>' -ForEach $script:EligibilityRow {
        $bundle = New-EligibilityInput -Case $Case
        $result = Test-AzureBackupRestoreEligibility @bundle
        if ($result.eligible) { $result.reason | Should -BeNullOrEmpty }
        else {
            @('retention', 'csr-constraint', 'region') | Should -Contain $result.reason
            @($result.findings).Count | Should -BeGreaterThan 0
        }
    }

    It 'changes nothing it was given' {
        foreach ($case in @($script:EligibilityDocument.cases | Select-Object -First 12)) {
            $bundle = New-EligibilityInput -Case $case
            $before = ConvertTo-Json -InputObject $bundle -Depth 10 -Compress
            [void](Test-AzureBackupRestoreEligibility @bundle)
            (ConvertTo-Json -InputObject $bundle -Depth 10 -Compress) | Should -BeExactly $before
        }
    }

    It 'reads the tier <Word> of a recovery point as <Tier>' -ForEach @(
        @{ Word = 'snapshot'; Tier = 'snapshot' }
        @{ Word = 'vault'; Tier = 'vault' }
        @{ Word = 'unknown'; Tier = 'unknown' }
        @{ Word = 'unavailable'; Tier = 'unavailable' }
        @{ Word = 'pitr'; Tier = 'unknown' }
        @{ Word = 'Snapshot'; Tier = 'unknown' }
        @{ Word = ('snapshot' + [string][char]0x200B); Tier = 'unknown' }
        @{ Word = ('va' + [string][char]0xAD + 'ult'); Tier = 'unknown' }
        @{ Word = ''; Tier = 'unknown' }
        @{ Word = 7; Tier = 'unknown' }
    ) {
        $bundle = New-EligibilityInput -Case $script:EligibilityDocument.cases[0] -AsDictionary
        $bundle.Point['recoveryPoint']['tier'] = $Word
        $bundle.Point['tiers'] = @(@{ type = 'InstantRP'; status = 'Valid' }, @{ type = 'HardenedRP'; status = 'Valid' })
        (Test-AzureBackupRestoreEligibility @bundle).tier | Should -BeExactly $Tier
    }
}

Describe 'Test-AzureBackupRestoreEligibility, the inputs' {

    BeforeAll {
        function Get-CaseByPrefix {
            param([Parameter(Mandatory)][string]$Prefix)
            @($script:EligibilityDocument.cases | Where-Object { $_.name.StartsWith("$Prefix ", [System.StringComparison]::Ordinal) })[0]
        }

        # The inputs of a case as dictionaries, changed by a script block that receives them, and the result.
        function Invoke-EligibilityChanged {
            param([Parameter(Mandatory)][string]$Prefix, [Parameter(Mandatory)][scriptblock]$Change)
            $bundle = New-EligibilityInput -Case (Get-CaseByPrefix -Prefix $Prefix) -AsDictionary
            & $Change $bundle
            Test-AzureBackupRestoreEligibility @bundle
        }

        function Get-FindingId {
            param([Parameter(Mandatory)][object]$Result)
            (@($Result.findings | ForEach-Object { $_.id }) -join ',')
        }
    }

    AfterEach { Assert-NoRestCall }

    It 'does not throw and refuses with the reason of the rule when the input <Name> is $null' -ForEach @(
        @{ Name = 'Point'; Case = 'E01'; Reason = 'retention'; Findings = 'retention-no-usable-copy' }
        @{ Name = 'Vault'; Case = 'E01'; Reason = 'region'; Findings = 'region-unknown' }
        @{ Name = 'Target'; Case = 'E01'; Reason = 'csr-constraint'; Findings = 'subscription-unknown,region-unknown' }
    ) {
        $result = Invoke-EligibilityChanged -Prefix $Case -Change { param($bundle) $bundle[$Name] = $null }
        $result.eligible | Should -BeFalse
        $result.reason | Should -BeExactly $Reason
        Get-FindingId -Result $result | Should -BeExactly $Findings
    }

    It 'takes the subscription of the item from the itemId of the point when the item has none, and refuses when neither has one' {
        $fallback = Invoke-EligibilityChanged -Prefix 'E01' -Change { param($bundle) $bundle['Item'] = $null }
        $fallback.eligible | Should -BeTrue
        $none = Invoke-EligibilityChanged -Prefix 'E01' -Change { param($bundle) $bundle['Item'] = @{ id = '' }; [void]$bundle['Point'].Remove('itemId') }
        $none.eligible | Should -BeFalse
        $none.reason | Should -BeExactly 'csr-constraint'
        Get-FindingId -Result $none | Should -BeExactly 'subscription-unknown'
        $none.findings[0].title | Should -BeExactly 'The input item.id was not given, so the subscription rule cannot be checked.'
        @($none.missingInput) | Should -Contain 'item.id'
    }

    It 'needs no options for a restore in one subscription and one region: it is eligible, and says nothing of the tenants' {
        $result = Invoke-EligibilityChanged -Prefix 'E01' -Change { param($bundle) $bundle['Options'] = $null }
        $result.eligible | Should -BeTrue
        @($result.findings).Count | Should -Be 0
        @($result.missingInput).Count | Should -Be 0
        $bundle = New-EligibilityInput -Case (Get-CaseByPrefix -Prefix 'E01') -AsDictionary
        (Test-AzureBackupRestoreEligibility -Point $bundle.Point -Vault $bundle.Vault -Item $bundle.Item -Target $bundle.Target).eligible | Should -BeTrue
    }

    It 'reads a bare recoveryPoint of the restore-provider-result contract as the point: its tier counts, and the retention rule is not checked because it lists no copies' {
        $bare = Invoke-EligibilityChanged -Prefix 'E04' -Change { param($bundle) $bundle['Point'] = $bundle['Point']['recoveryPoint'] }
        $bare.tier | Should -BeExactly 'vault'
        $bare.eligible | Should -BeFalse -Because 'a bare recoveryPoint has no isEncrypted fact, so the ADE rule is unknown'
        Get-FindingId -Result $bare | Should -BeExactly 'csr-fact-unknown'
        $bareSnapshot = Invoke-EligibilityChanged -Prefix 'E01' -Change { param($bundle) $bundle['Point'] = $bundle['Point']['recoveryPoint'] }
        $bareSnapshot.eligible | Should -BeTrue
    }

    It 'refuses a point whose list of copies is empty, because it has no copy, and does not check a point that has no list at all' {
        $empty = Invoke-EligibilityChanged -Prefix 'E01' -Change { param($bundle) $bundle['Point']['tiers'] = @() }
        $empty.eligible | Should -BeFalse
        $empty.reason | Should -BeExactly 'retention'
        Get-FindingId -Result $empty | Should -BeExactly 'retention-no-usable-copy'
        $absent = Invoke-EligibilityChanged -Prefix 'E01' -Change { param($bundle) [void]$bundle['Point'].Remove('tiers') }
        $absent.eligible | Should -BeTrue
        $absent.findings.Count | Should -Be 0
        # The same, from objects and not from dictionaries: an empty list is a member that is there.
        $object = New-EligibilityInput -Case (Get-CaseByPrefix -Prefix 'E01')
        $object['Point'].tiers = @()
        $fromObject = Test-AzureBackupRestoreEligibility @object
        $fromObject.reason | Should -BeExactly 'retention'
        Get-FindingId -Result $fromObject | Should -BeExactly 'retention-no-usable-copy'
    }

    It 'reads the subscription ignoring letter case, and not an id that has an invisible character in it' {
        $upper = Invoke-EligibilityChanged -Prefix 'E01' -Change { param($bundle) $bundle['Target']['subscriptionId'] = $bundle['Target']['subscriptionId'].ToUpperInvariant() }
        $upper.crossSubscription | Should -BeFalse
        $hidden = Invoke-EligibilityChanged -Prefix 'E01' -Change { param($bundle) $bundle['Target']['subscriptionId'] = $bundle['Target']['subscriptionId'] + [string][char]0x200B }
        $hidden.crossSubscription | Should -BeTrue
        $hidden.reason | Should -BeExactly 'csr-constraint'
        Get-FindingId -Result $hidden | Should -BeExactly 'csr-snapshot-tier' -Because 'both tenants are given and equal, so only the snapshot rule refuses'
    }

    It 'does not read a subscription from an id that is not a resource id: <Name>' -ForEach @(
        @{ Name = 'text that is no id'; Id = 'not-an-id' }
        @{ Name = 'an id without a subscription'; Id = '/providers/Microsoft.RecoveryServices/vaults/x' }
        @{ Name = 'an id that does not start with the subscription'; Id = 'x/subscriptions/<guid-1>/resourceGroups/g' }
        @{ Name = 'a subscription with nothing after it and no name'; Id = '/subscriptions/' }
    ) {
        $result = Invoke-EligibilityChanged -Prefix 'E01' -Change { param($bundle) $bundle['Item'] = @{ id = $Id }; [void]$bundle['Point'].Remove('itemId') }
        $result.eligible | Should -BeFalse
        @($result.missingInput) | Should -Contain 'item.id'
    }

    It 'reads the id of a subscription with nothing after it' {
        $result = Invoke-EligibilityChanged -Prefix 'E01' -Change { param($bundle) $bundle['Item'] = @{ id = '/subscriptions/<guid-1>' } }
        $result.eligible | Should -BeTrue
    }

    It 'reads the region <Name> as the region of the vault' -ForEach @(
        @{ Name = 'in capitals'; Region = 'WESTUS' }
        @{ Name = 'as a display name'; Region = 'West US' }
        @{ Name = 'with every letter apart'; Region = 'w e s t u s' }
        @{ Name = 'with a space around it'; Region = ' westus ' }
    ) {
        $result = Invoke-EligibilityChanged -Prefix 'E01' -Change { param($bundle) $bundle['Target']['region'] = $Region }
        $result.crossRegion | Should -BeFalse
        $result.eligible | Should -BeTrue
    }

    It 'does not read the region <Name> as the region of the vault' -ForEach @(
        @{ Name = 'with a zero-width space in it'; Region = ('west' + [string][char]0x200B + 'us') }
        @{ Name = 'with a soft hyphen in it'; Region = ('west' + [string][char]0xAD + 'us') }
        @{ Name = 'that is another region that starts the same'; Region = 'westus2' }
        @{ Name = 'that is a region with a longer name'; Region = 'westus3' }
        @{ Name = 'that is only spaces'; Region = '   ' }
    ) {
        $result = Invoke-EligibilityChanged -Prefix 'E01' -Change { param($bundle) $bundle['Target']['region'] = $Region }
        $result.crossRegion | Should -BeTrue
        $result.reason | Should -BeExactly 'region'
    }

    It 'does not read two regions that are only spaces as one region: a name that says nothing is no region' {
        $result = Invoke-EligibilityChanged -Prefix 'E01' -Change { param($bundle) $bundle['Vault']['location'] = ' '; $bundle['Target']['region'] = '   ' }
        $result.crossRegion | Should -BeTrue
        $result.reason | Should -BeExactly 'region'
    }

    It 'compares the tenants ignoring letter case, and not a tenant that has an invisible character in it' {
        $upper = Invoke-EligibilityChanged -Prefix 'E17' -Change { param($bundle) $bundle['Options']['targetTenantId'] = '<GUID-8>' }
        $upper.eligible | Should -BeTrue
        $hidden = Invoke-EligibilityChanged -Prefix 'E17' -Change { param($bundle) $bundle['Options']['targetTenantId'] = '<guid-8>' + [string][char]0x200B }
        $hidden.eligible | Should -BeFalse
        Get-FindingId -Result $hidden | Should -BeExactly 'cross-tenant'
    }

    It 'compares the paired region as it compares a region: a display name is the region, an invisible character is not' {
        $display = Invoke-EligibilityChanged -Prefix 'E22' -Change { param($bundle) $bundle['Options']['pairedRegion'] = 'EAST US' }
        $display.eligible | Should -BeTrue
        $hidden = Invoke-EligibilityChanged -Prefix 'E22' -Change { param($bundle) $bundle['Options']['pairedRegion'] = 'east' + [string][char]0x200B + 'us' }
        $hidden.eligible | Should -BeFalse
        $hidden.crossRegionRestore.unmet | Should -Contain 'paired-region'
    }

    It 'reads the state <Name> of Cross Subscription Restore as unknown, and refuses with csr-vault-state-unknown' -ForEach @(
        @{ Name = 'Enabled with a zero-width space'; State = ('Enabled' + [string][char]0x200B) }
        @{ Name = 'Enabled with a soft hyphen inside'; State = ('Enab' + [string][char]0xAD + 'led') }
        @{ Name = 'ENABLED'; State = 'ENABLED' }
        @{ Name = 'enabled'; State = 'enabled' }
        @{ Name = 'a boolean'; State = $true }
        @{ Name = 'a number'; State = 5 }
        @{ Name = 'an empty text'; State = '' }
        @{ Name = 'Disabled with a zero-width space'; State = ('Disabled' + [string][char]0x200B) }
        @{ Name = 'PermanentlyDisabled in lower case'; State = 'permanentlydisabled' }
    ) {
        $result = Invoke-EligibilityChanged -Prefix 'E04' -Change { param($bundle) $bundle['Vault']['properties']['restoreSettings']['crossSubscriptionRestoreSettings']['crossSubscriptionRestoreState'] = $State }
        $result.eligible | Should -BeFalse
        Get-FindingId -Result $result | Should -BeExactly 'csr-vault-state-unknown'
        $result.reason | Should -BeExactly 'csr-constraint'
    }

    It 'reads the redundancy <Name> as not geo-redundant' -ForEach @(
        @{ Name = 'GeoRedundant with a zero-width space'; Value = ('GeoRedundant' + [string][char]0x200B) }
        @{ Name = 'georedundant in lower case'; Value = 'georedundant' }
        @{ Name = 'ZoneRedundant'; Value = 'ZoneRedundant' }
        @{ Name = 'LocallyRedundant'; Value = 'LocallyRedundant' }
        @{ Name = 'a boolean'; Value = $true }
    ) {
        $result = Invoke-EligibilityChanged -Prefix 'E22' -Change { param($bundle) $bundle['Vault']['properties']['redundancySettings']['standardTierStorageRedundancy'] = $Value }
        $result.eligible | Should -BeFalse
        @($result.crossRegionRestore.unmet) | Should -Contain 'geo-redundancy'
    }

    It 'reads the Cross Region Restore flag <Name> as not enabled' -ForEach @(
        @{ Name = 'Enabled with a zero-width space'; Value = ('Enabled' + [string][char]0x200B) }
        @{ Name = 'enabled in lower case'; Value = 'enabled' }
        @{ Name = 'a boolean'; Value = $true }
        @{ Name = 'Disabled'; Value = 'Disabled' }
    ) {
        $result = Invoke-EligibilityChanged -Prefix 'E22' -Change { param($bundle) $bundle['Vault']['properties']['redundancySettings']['crossRegionRestore'] = $Value }
        $result.eligible | Should -BeFalse
        @($result.crossRegionRestore.unmet) | Should -Contain 'crr-enabled'
    }

    It 'reads the fact <Fact> given as <Name> as unknown, and refuses with csr-fact-unknown' -ForEach @(
        @{ Fact = 'isCmkEncrypted'; Name = 'the text false'; Value = 'false' }
        @{ Fact = 'isCmkEncrypted'; Name = 'the text true'; Value = 'true' }
        @{ Fact = 'isCmkEncrypted'; Name = 'the number 0'; Value = 0 }
        @{ Fact = 'isCmkEncrypted'; Name = 'the number 1'; Value = 1 }
        @{ Fact = 'hasUnmanagedDisk'; Name = 'the text false'; Value = 'false' }
        @{ Fact = 'hasUnmanagedDisk'; Name = 'the number 0'; Value = 0 }
    ) {
        $result = Invoke-EligibilityChanged -Prefix 'E04' -Change { param($bundle) $bundle['Options'][$Fact] = $Value }
        $result.eligible | Should -BeFalse
        Get-FindingId -Result $result | Should -BeExactly 'csr-fact-unknown'
        @($result.missingInput) | Should -Contain "options.$Fact"
    }

    It 'reads the ADE fact given as text, and refuses with csr-fact-unknown' {
        $result = Invoke-EligibilityChanged -Prefix 'E04' -Change { param($bundle) $bundle['Point']['isEncrypted'] = 'false' }
        $result.eligible | Should -BeFalse
        Get-FindingId -Result $result | Should -BeExactly 'csr-fact-unknown'
        @($result.missingInput) | Should -Contain 'point.isEncrypted'
    }

    It 'reads the fact <Fact> given as <Name> as unknown for Cross Region Restore, and does not apply it' -ForEach @(
        @{ Fact = 'identityBasedRestore'; Name = 'the text false'; Value = 'false'; Unmet = 'no-identity-restore' }
        @{ Fact = 'identityBasedRestore'; Name = 'the number 0'; Value = 0; Unmet = 'no-identity-restore' }
        @{ Fact = 'hasUltraDisk'; Name = 'the text false'; Value = 'false'; Unmet = 'no-ultra-disk' }
        @{ Fact = 'hasUltraDisk'; Name = 'the number 0'; Value = 0; Unmet = 'no-ultra-disk' }
    ) {
        $result = Invoke-EligibilityChanged -Prefix 'E22' -Change { param($bundle) $bundle['Options'][$Fact] = $Value }
        $result.eligible | Should -BeFalse
        @($result.crossRegionRestore.unmet) | Should -Contain $Unmet
        @($result.missingInput) | Should -Contain "options.$Fact"
    }

    It 'asks the facts that the kind of the point needs and no others: <Name>' -ForEach @(
        @{ Name = 'a Files point needs none of them'; Kind = 'files'; Expect = '' }
        @{ Name = 'a managed-disk point needs the CMK fact only'; Kind = 'datasource'; Expect = 'csr-fact-unknown' }
        @{ Name = 'a VM point needs the three'; Kind = 'vm'; Expect = 'csr-fact-unknown,csr-fact-unknown,csr-fact-unknown' }
        @{ Name = 'a point of a kind that nobody knows is judged as a VM'; Kind = 'tape'; Expect = 'csr-fact-unknown,csr-fact-unknown,csr-fact-unknown' }
        @{ Name = 'a point with a kind in capitals is judged as a VM'; Kind = 'Files'; Expect = 'csr-fact-unknown,csr-fact-unknown,csr-fact-unknown' }
    ) {
        $result = Invoke-EligibilityChanged -Prefix 'E04' -Change {
            param($bundle)
            $bundle['Point']['kind'] = $Kind
            [void]$bundle['Point'].Remove('isEncrypted')
            $bundle['Options']['isCmkEncrypted'] = $null
            $bundle['Options']['hasUnmanagedDisk'] = $null
        }
        Get-FindingId -Result $result | Should -BeExactly $Expect
        $result.eligible | Should -Be ($Expect -eq '')
    }

    It 'lists the unknown facts in the order ADE, CMK, unmanaged, and names each input' {
        $result = Invoke-EligibilityChanged -Prefix 'E04' -Change {
            param($bundle)
            [void]$bundle['Point'].Remove('isEncrypted')
            $bundle['Options']['isCmkEncrypted'] = $null
            $bundle['Options']['hasUnmanagedDisk'] = $null
        }
        (@($result.missingInput) -join ',') | Should -BeExactly 'point.isEncrypted,options.isCmkEncrypted,options.hasUnmanagedDisk'
        @($result.findings | ForEach-Object { $_.title }) | Should -Be @(
            'The fact point.isEncrypted was not given as true or false, so a vault-tier restore into another subscription is not allowed.'
            'The fact options.isCmkEncrypted was not given as true or false, so a vault-tier restore into another subscription is not allowed.'
            'The fact options.hasUnmanagedDisk was not given as true or false, so a vault-tier restore into another subscription is not allowed.')
    }

    It 'applies the fact <Fact> of a <Kind> point when it is true' -ForEach @(
        @{ Kind = 'datasource'; Fact = 'cmk'; Id = 'csr-cmk' }
        @{ Kind = 'datasource'; Fact = 'ade'; Id = '' }
        @{ Kind = 'datasource'; Fact = 'unmanaged'; Id = '' }
        @{ Kind = 'files'; Fact = 'cmk'; Id = '' }
        @{ Kind = 'files'; Fact = 'ade'; Id = '' }
        @{ Kind = 'files'; Fact = 'unmanaged'; Id = '' }
        @{ Kind = 'vm'; Fact = 'cmk'; Id = 'csr-cmk' }
        @{ Kind = 'vm'; Fact = 'ade'; Id = 'csr-ade' }
        @{ Kind = 'vm'; Fact = 'unmanaged'; Id = 'csr-unmanaged-disk' }
    ) {
        $result = Invoke-EligibilityChanged -Prefix 'E04' -Change {
            param($bundle)
            $bundle['Point']['kind'] = $Kind
            if ($Fact -ceq 'ade') { $bundle['Point']['isEncrypted'] = $true }
            if ($Fact -ceq 'cmk') { $bundle['Options']['isCmkEncrypted'] = $true }
            if ($Fact -ceq 'unmanaged') { $bundle['Options']['hasUnmanagedDisk'] = $true }
        }
        Get-FindingId -Result $result | Should -BeExactly $Id
    }

    It 'takes the subscription of the vault from the vaultId of the point when the vault has no id, and then asks for Cross Subscription Restore' {
        $document = $script:EligibilityDocument
        $other = ConvertFrom-Json -InputObject (ConvertTo-Json -InputObject $document.vaults.'vault-in-3' -Depth 8) -AsHashtable
        $withPoint = Invoke-EligibilityChanged -Prefix 'E15' -Change { param($bundle) [void]$bundle['Vault'].Remove('id'); $bundle['Point']['vaultId'] = $other['id'] }
        $withPoint.eligible | Should -BeTrue
        $none = Invoke-EligibilityChanged -Prefix 'E15' -Change { param($bundle) [void]$bundle['Vault'].Remove('id'); [void]$bundle['Point'].Remove('vaultId') }
        $none.eligible | Should -BeFalse
        Get-FindingId -Result $none | Should -BeExactly 'csr-vault-disabled'
    }

    It 'does not ask for Cross Subscription Restore when the target is the subscription of the vault, whatever the state of the vault says' -ForEach @(
        @{ State = 'Disabled' }, @{ State = 'PermanentlyDisabled' }, @{ State = 'unknown-word' }
    ) {
        $result = Invoke-EligibilityChanged -Prefix 'E15' -Change { param($bundle) $bundle['Vault']['properties']['restoreSettings']['crossSubscriptionRestoreSettings']['crossSubscriptionRestoreState'] = $State }
        $result.eligible | Should -BeTrue
    }

    It 'does not hold a snapshot restore into the subscription of the vault as allowed: a snapshot restore works only in the subscription of the item' {
        $result = Invoke-EligibilityChanged -Prefix 'E15' -Change { param($bundle) $bundle['Point']['recoveryPoint']['tier'] = 'snapshot'; $bundle['Point']['tiers'] = @(@{ type = 'InstantRP'; status = 'Valid' }) }
        $result.eligible | Should -BeFalse
        Get-FindingId -Result $result | Should -BeExactly 'csr-snapshot-tier'
    }

    It 'does not ask for the tenant, the facts or the state of a restore inside the subscription of the item' {
        $result = Invoke-EligibilityChanged -Prefix 'E02' -Change {
            param($bundle)
            $bundle['Options'] = @{}
            [void]$bundle['Vault']['properties'].Remove('restoreSettings')
            [void]$bundle['Point'].Remove('isEncrypted')
        }
        $result.eligible | Should -BeTrue
        @($result.findings).Count | Should -Be 0
        @($result.missingInput).Count | Should -Be 0
    }

    It 'does not look at the redundancy, the flag or the paired region when the region is the region of the vault' {
        $result = Invoke-EligibilityChanged -Prefix 'E02' -Change {
            param($bundle)
            $bundle['Options'] = @{}
            [void]$bundle['Vault']['properties'].Remove('redundancySettings')
        }
        $result.eligible | Should -BeTrue
        $result.crossRegionRestore | Should -BeNullOrEmpty
        @($result.missingInput).Count | Should -Be 0
    }

    It 'names both unknown regions, the vault first' {
        $result = Invoke-EligibilityChanged -Prefix 'E01' -Change { param($bundle) [void]$bundle['Vault'].Remove('location'); [void]$bundle['Target'].Remove('region') }
        Get-FindingId -Result $result | Should -BeExactly 'region-unknown,region-unknown'
        (@($result.missingInput) -join ',') | Should -BeExactly 'vault.location,target.region'
        $result.crossRegion | Should -BeNullOrEmpty
    }

    It 'names both unknown subscriptions, the item first' {
        $result = Invoke-EligibilityChanged -Prefix 'E01' -Change { param($bundle) [void]$bundle['Target'].Remove('subscriptionId'); $bundle['Item'] = @{}; [void]$bundle['Point'].Remove('itemId') }
        Get-FindingId -Result $result | Should -BeExactly 'subscription-unknown,subscription-unknown'
        (@($result.missingInput) -join ',') | Should -BeExactly 'item.id,target.subscriptionId'
        $result.crossSubscription | Should -BeNullOrEmpty
    }

    It 'checks the tenants even when it cannot tell whether the subscriptions differ' {
        $result = Invoke-EligibilityChanged -Prefix 'E17' -Change { param($bundle) [void]$bundle['Target'].Remove('subscriptionId') }
        Get-FindingId -Result $result | Should -BeExactly 'subscription-unknown,cross-tenant'
        $noItem = Invoke-EligibilityChanged -Prefix 'E17' -Change { param($bundle) $bundle['Item'] = @{}; [void]$bundle['Point'].Remove('itemId') }
        Get-FindingId -Result $noItem | Should -BeExactly 'subscription-unknown,cross-tenant'
    }

    It 'says that the tenants were not checked when neither is given across subscriptions, and names both' {
        $result = Invoke-EligibilityChanged -Prefix 'E19' -Change { param($bundle) $bundle['Options']['sourceTenantId'] = $null }
        (@($result.missingInput) -join ',') | Should -BeExactly 'options.sourceTenantId,options.targetTenantId'
        Get-FindingId -Result $result | Should -BeExactly 'tenant-unverified'
        $result.eligible | Should -BeTrue
    }

    It 'says nothing of the tenants when <Name> inside one subscription: the tenants of one subscription are the same' -ForEach @(
        @{ Name = 'the source tenant is absent'; SourceTenant = $null; TargetTenant = '<guid-8>' }
        @{ Name = 'the target tenant is absent'; SourceTenant = '<guid-8>'; TargetTenant = $null }
        @{ Name = 'both tenants are absent'; SourceTenant = $null; TargetTenant = $null }
    ) {
        $result = Invoke-EligibilityChanged -Prefix 'E02' -Change { param($bundle) $bundle['Options']['sourceTenantId'] = $SourceTenant; $bundle['Options']['targetTenantId'] = $TargetTenant }
        $result.crossSubscription | Should -BeFalse
        $result.eligible | Should -BeTrue
        @($result.findings).Count | Should -Be 0
        @($result.missingInput).Count | Should -Be 0
    }

    It 'tells the subscription of the item from the subscription of the target ignoring letter case when it decides whether the tenants matter, and not an id that has an invisible character in it' {
        $upper = Invoke-EligibilityChanged -Prefix 'E02' -Change {
            param($bundle)
            $bundle['Target']['subscriptionId'] = $bundle['Target']['subscriptionId'].ToUpperInvariant()
            $bundle['Options']['sourceTenantId'] = $null
            $bundle['Options']['targetTenantId'] = $null
        }
        $upper.crossSubscription | Should -BeFalse
        @($upper.findings).Count | Should -Be 0
        @($upper.missingInput).Count | Should -Be 0
        $hidden = Invoke-EligibilityChanged -Prefix 'E02' -Change {
            param($bundle)
            $bundle['Target']['subscriptionId'] = $bundle['Target']['subscriptionId'] + [string][char]0x200B
            $bundle['Options']['sourceTenantId'] = $null
            $bundle['Options']['targetTenantId'] = $null
        }
        $hidden.crossSubscription | Should -BeTrue
        $hidden.eligible | Should -BeTrue
        Get-FindingId -Result $hidden | Should -BeExactly 'tenant-unverified'
        (@($hidden.missingInput) -join ',') | Should -BeExactly 'options.sourceTenantId,options.targetTenantId'
    }

    It 'says that the tenant rule was not checked when the subscription of the item is not known, as it says it when the one of the target is not known, from dictionaries and from objects' {
        $dictionary = Invoke-EligibilityChanged -Prefix 'E01' -Change {
            param($bundle)
            $bundle['Item'] = @{}
            [void]$bundle['Point'].Remove('itemId')
            $bundle['Options'] = @{}
        }
        Get-FindingId -Result $dictionary | Should -BeExactly 'subscription-unknown,tenant-unverified'
        (@($dictionary.missingInput) -join ',') | Should -BeExactly 'item.id,options.sourceTenantId,options.targetTenantId'
        $dictionary.crossSubscription | Should -BeNullOrEmpty
        $object = New-EligibilityInput -Case (Get-CaseByPrefix -Prefix 'E01')
        $object['Item'] = [pscustomobject]@{}
        $object['Point'].PSObject.Properties.Remove('itemId')
        $object['Options'] = [pscustomobject]@{}
        $fromObject = Test-AzureBackupRestoreEligibility @object
        Get-FindingId -Result $fromObject | Should -BeExactly 'subscription-unknown,tenant-unverified'
        (@($fromObject.missingInput) -join ',') | Should -BeExactly 'item.id,options.sourceTenantId,options.targetTenantId'
        $fromObject.crossSubscription | Should -BeNullOrEmpty
    }

    It 'treats a tenant that is not a text as not given' {
        $result = Invoke-EligibilityChanged -Prefix 'E19' -Change { param($bundle) $bundle['Options']['sourceTenantId'] = 5; $bundle['Options']['targetTenantId'] = '' }
        Get-FindingId -Result $result | Should -BeExactly 'tenant-unverified'
    }
}

Describe 'the recorded vault, read by the paths of the manifest' {

    AfterEach { Assert-NoRestCall }

    It 'shows the Cross Subscription Restore state, the Cross Region Restore flag and the redundancy at the paths that the module reads' {
        if (Skip-WhenNoRecording -Path (Join-Path $script:RepoRoot 'tests' 'azure-backup-restore' 'fixtures' 'api' 'azure-backup-vm' 'vault.json')) { return }
        $vault = Import-AzureBackupFixture -Module 'azure-backup-vm' -Name 'vault'
        if (Skip-WhenNoRecording -Path (Join-Path $script:RepoRoot 'tests' 'azure-backup-restore' 'fixtures' 'api' 'outcome.json')) { return }
        $outcome = Get-SpikeOutcome
        $walk = { param($Object, $Path) foreach ($segment in $Path.Split('.')) { $Object = $Object.$segment }; $Object }
        (& $walk $vault $outcome.vaultCsrPropertyPath) | Should -BeExactly 'Enabled'
        (& $walk $vault $outcome.vaultCrrPropertyPath) | Should -BeExactly 'Disabled'
        (& $walk $vault (Get-ModuleValue -Name 'VaultRedundancyPropertyPath')) | Should -BeExactly 'GeoRedundant'
        (Get-ModuleValue -Name 'VaultRedundancyPropertyPath') | Should -BeExactly 'properties.redundancySettings.standardTierStorageRedundancy'
    }

    It 'lets a vault-tier restore into another subscription through, because the recorded vault reads Enabled, and refuses another region, because it reads Disabled' {
        if (Skip-WhenNoRecording -Path (Join-Path $script:RepoRoot 'tests' 'azure-backup-restore' 'fixtures' 'api' 'azure-backup-vm' 'vault.json')) { return }
        $vault = Import-AzureBackupFixture -Module 'azure-backup-vm' -Name 'vault'
        $options = @{ sourceTenantId = '<guid-8>'; targetTenantId = '<guid-8>'; pairedRegion = 'eastus'; isCmkEncrypted = $false; hasUnmanagedDisk = $false; hasUltraDisk = $false; identityBasedRestore = $false }
        $point = $script:Document.points.p07.rest
        $normalized = @(ConvertTo-RestoreRecoveryPoint -Point $point)[0]
        $selected = (Select-AzureBackupRecoveryPoint -Points @($normalized)).point
        $item = @{ id = $normalized.itemId }
        $crossSubscription = Test-AzureBackupRestoreEligibility -Point $selected -Vault $vault -Item $item -Options $options -Target @{ subscriptionId = '<guid-2>'; region = $vault.location }
        $crossSubscription.eligible | Should -BeTrue
        $crossRegion = Test-AzureBackupRestoreEligibility -Point $selected -Vault $vault -Item $item -Options $options -Target @{ subscriptionId = '<guid-1>'; region = 'eastus' }
        $crossRegion.eligible | Should -BeFalse
        $crossRegion.reason | Should -BeExactly 'region'
        (@($crossRegion.crossRegionRestore.unmet) -join ',') | Should -BeExactly 'crr-enabled'
    }
}

Describe 'Get-AzureBackupRestoreTarget, the isolated-subscription pattern' {

    BeforeAll {
        $script:RsItemId = '/subscriptions/<guid-1>/resourceGroups/<name-1>/providers/Microsoft.RecoveryServices/vaults/<name-2>/backupFabrics/Azure/protectionContainers/c1/protectedItems/i1'
        $script:DpItemId = '/subscriptions/<guid-1>/resourceGroups/<name-1>/providers/Microsoft.DataProtection/backupVaults/<name-4>/backupInstances/<name-5>'
        $script:TierChangedTitle = 'The restore target is not in the subscription of the protected item, and a snapshot-tier restore works only there, so the restore reads the vault tier (HardenedRP) instead of the snapshot tier; it takes longer, and the measured RTO is that of the vault tier.'
        $script:SnapshotSubscriptionTitle = 'A snapshot-tier restore works only in the subscription of the protected item, and the restore target is in another subscription.'
        $script:SubnetTitle = 'The restore target has no subnet: options.subnetId was not given, so the provider has to resolve the compute subnet of the twin by its own read.'

        function New-TwinContext {
            [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
            param([string]$Subscription = '<guid-1>', [string]$ResourceGroup = '<name-8>', [string]$Region = 'westus', [string]$VnetId = '/subscriptions/<guid-1>/resourceGroups/<name-8>/providers/Microsoft.Network/virtualNetworks/<name-9>')
            [pscustomobject]@{ Twin = [pscustomobject]@{ SubscriptionId = $Subscription; ResourceGroup = $ResourceGroup; Region = $Region; VnetId = $VnetId } }
        }

        function Get-FindingId {
            param([Parameter(Mandatory)][object]$Result)
            (@($Result.findings | ForEach-Object { $_.id }) -join ',')
        }
    }

    AfterEach { Assert-NoRestCall }

    It 'gives the target and the tier of the case: <Name>' -ForEach @(
        @{ Name = 'a twin in the subscription of the item reads the snapshot tier with snapshot-first'; Subscription = '<guid-1>'; Preference = 'snapshot-first'; Item = 'rs'; Isolated = $false; Available = $true; Reason = ''; Tier = 'snapshot'; Native = 'InstantRP'; Effective = 'snapshot-first'; Findings = '' }
        @{ Name = 'a twin in the subscription of the item reads the snapshot tier with snapshot-only'; Subscription = '<guid-1>'; Preference = 'snapshot-only'; Item = 'rs'; Isolated = $false; Available = $true; Reason = ''; Tier = 'snapshot'; Native = 'InstantRP'; Effective = 'snapshot-only'; Findings = '' }
        @{ Name = 'a twin in the subscription of the item reads the vault tier with vault-only'; Subscription = '<guid-1>'; Preference = 'vault-only'; Item = 'rs'; Isolated = $false; Available = $true; Reason = ''; Tier = 'vault'; Native = 'HardenedRP'; Effective = 'vault-only'; Findings = '' }
        @{ Name = 'a twin in another subscription turns snapshot-first into a vault-tier restore and says tier-changed'; Subscription = '<guid-2>'; Preference = 'snapshot-first'; Item = 'rs'; Isolated = $true; Available = $true; Reason = ''; Tier = 'vault'; Native = 'HardenedRP'; Effective = 'vault-only'; Findings = 'tier-changed' }
        @{ Name = 'a twin in another subscription cannot restore from the snapshot tier with snapshot-only: csr-constraint'; Subscription = '<guid-2>'; Preference = 'snapshot-only'; Item = 'rs'; Isolated = $true; Available = $false; Reason = 'csr-constraint'; Tier = ''; Native = ''; Effective = ''; Findings = 'csr-snapshot-tier' }
        @{ Name = 'a twin in another subscription reads the vault tier with vault-only and says nothing of a change'; Subscription = '<guid-2>'; Preference = 'vault-only'; Item = 'rs'; Isolated = $true; Available = $true; Reason = ''; Tier = 'vault'; Native = 'HardenedRP'; Effective = 'vault-only'; Findings = '' }
        @{ Name = 'a Backup vault instance has its own words: the operational store in the subscription of the item'; Subscription = '<guid-1>'; Preference = 'snapshot-first'; Item = 'dp'; Isolated = $false; Available = $true; Reason = ''; Tier = 'snapshot'; Native = 'OperationalStore'; Effective = 'snapshot-first'; Findings = '' }
        @{ Name = 'a Backup vault instance has its own words: the vault store in another subscription'; Subscription = '<guid-2>'; Preference = 'snapshot-first'; Item = 'dp'; Isolated = $true; Available = $true; Reason = ''; Tier = 'vault'; Native = 'VaultStore'; Effective = 'vault-only'; Findings = 'tier-changed' }
        @{ Name = 'an item of a namespace that is not known has no native word'; Subscription = '<guid-1>'; Preference = 'snapshot-first'; Item = 'other'; Isolated = $false; Available = $true; Reason = ''; Tier = 'snapshot'; Native = ''; Effective = 'snapshot-first'; Findings = '' }
    ) {
        $itemId = @{ rs = $script:RsItemId; dp = $script:DpItemId; other = '/subscriptions/<guid-1>/resourceGroups/<name-1>/providers/Microsoft.Compute/virtualMachines/vm1' }[$Item]
        $context = New-TwinContext -Subscription $Subscription
        $options = @{ subnetId = '/subscriptions/<guid-1>/resourceGroups/<name-8>/providers/Microsoft.Network/virtualNetworks/<name-9>/subnets/<name-10>'; recoveryPoint = @{ tierPreference = $Preference } }
        $result = Get-AzureBackupRestoreTarget -Context $context -Item @{ id = $itemId } -Options $options
        $result.resolved | Should -BeTrue
        $result.isolated | Should -Be $Isolated
        $result.snapshotAllowed | Should -Be (-not $Isolated)
        $result.available | Should -Be $Available
        if ($Reason -ceq '') { $result.reason | Should -BeNullOrEmpty } else { $result.reason | Should -BeExactly $Reason }
        if ($Tier -ceq '') { $result.tier | Should -BeNullOrEmpty } else { $result.tier | Should -BeExactly $Tier }
        if ($Native -ceq '') { $result.tierNative | Should -BeNullOrEmpty } else { $result.tierNative | Should -BeExactly $Native }
        if ($Effective -ceq '') { $result.effectivePreference | Should -BeNullOrEmpty } else { $result.effectivePreference | Should -BeExactly $Effective }
        $result.preference | Should -BeExactly $Preference
        Get-FindingId -Result $result | Should -BeExactly $Findings
        @($result.missingInput).Count | Should -Be 0
    }

    It 'says the finding of the case in its fixed words: the longer time is said plainly' {
        $result = Get-AzureBackupRestoreTarget -Context (New-TwinContext -Subscription '<guid-2>') -Item @{ id = $script:RsItemId } -Options @{ subnetId = 's' }
        $result.findings[0].title | Should -BeExactly $script:TierChangedTitle
        $result.findings[0].severity | Should -BeExactly 'info'
        $result.findings[0].category | Should -BeExactly 'recovery'
        $snapshotOnly = Get-AzureBackupRestoreTarget -Context (New-TwinContext -Subscription '<guid-2>') -Item @{ id = $script:RsItemId } -Options @{ subnetId = 's'; recoveryPoint = @{ tierPreference = 'snapshot-only' } }
        $snapshotOnly.findings[0].title | Should -BeExactly $script:SnapshotSubscriptionTitle
        $snapshotOnly.findings[0].severity | Should -BeExactly 'medium'
    }

    It 'says tier-changed without a native word for an item of a namespace that is not known' {
        $item = @{ id = '/subscriptions/<guid-1>/resourceGroups/<name-1>/providers/Microsoft.Compute/virtualMachines/vm1' }
        $result = Get-AzureBackupRestoreTarget -Context (New-TwinContext -Subscription '<guid-2>') -Item $item -Options @{ subnetId = 's' }
        $result.tier | Should -BeExactly 'vault'
        $result.tierNative | Should -BeNullOrEmpty
        $result.findings[0].title | Should -BeExactly 'The restore target is not in the subscription of the protected item, and a snapshot-tier restore works only there, so the restore reads the vault tier instead of the snapshot tier; it takes longer, and the measured RTO is that of the vault tier.'
    }

    It 'returns the five members of the target as the context gives them, and the subnet of the options' {
        $subnet = '/subscriptions/<guid-1>/resourceGroups/<name-8>/providers/Microsoft.Network/virtualNetworks/<name-9>/subnets/<name-10>'
        $context = New-TwinContext -Subscription '<guid-2>' -ResourceGroup '<name-11>' -Region 'westus3' -VnetId '/subscriptions/<guid-2>/resourceGroups/<name-11>/providers/Microsoft.Network/virtualNetworks/<name-12>'
        $result = Get-AzureBackupRestoreTarget -Context $context -Item @{ id = $script:RsItemId } -Options @{ subnetId = $subnet }
        $result.subscriptionId | Should -BeExactly '<guid-2>'
        $result.resourceGroup | Should -BeExactly '<name-11>'
        $result.region | Should -BeExactly 'westus3'
        $result.vnetId | Should -BeExactly '/subscriptions/<guid-2>/resourceGroups/<name-11>/providers/Microsoft.Network/virtualNetworks/<name-12>'
        $result.subnetId | Should -BeExactly $subnet
        $result.itemSubscriptionId | Should -BeExactly '<guid-1>'
        (Get-FindingId -Result $result) | Should -Not -Match 'subnet-unresolved'
    }

    It 'returns no subnet and says subnet-unresolved when the options give none, and when the subnet is not a text' -ForEach @(
        @{ Options = @{} }
        @{ Options = @{ subnetId = '' } }
        @{ Options = @{ subnetId = 5 } }
    ) {
        $result = Get-AzureBackupRestoreTarget -Context (New-TwinContext) -Item @{ id = $script:RsItemId } -Options $Options
        $result.subnetId | Should -BeNullOrEmpty
        Get-FindingId -Result $result | Should -BeExactly 'subnet-unresolved'
        $result.findings[0].title | Should -BeExactly $script:SubnetTitle
        $result.findings[0].severity | Should -BeExactly 'info'
        $result.findings[0].category | Should -BeExactly 'configuration'
        $result.available | Should -BeTrue
    }

    It 'puts tier-changed before subnet-unresolved' {
        $result = Get-AzureBackupRestoreTarget -Context (New-TwinContext -Subscription '<guid-2>') -Item @{ id = $script:RsItemId }
        Get-FindingId -Result $result | Should -BeExactly 'tier-changed,subnet-unresolved'
    }

    It 'takes the subscription of the item when the context gives none: the twin sits in the item''s subscription by default' {
        $context = New-TwinContext
        $context.Twin.SubscriptionId = $null
        $result = Get-AzureBackupRestoreTarget -Context $context -Item @{ id = $script:RsItemId } -Options @{ subnetId = 's' }
        $result.subscriptionId | Should -BeExactly '<guid-1>'
        $result.isolated | Should -BeFalse
        $result.tier | Should -BeExactly 'snapshot'
        $result.resolved | Should -BeTrue
    }

    It 'compares the subscriptions ignoring letter case, and not a subscription that has an invisible character in it' {
        $upper = Get-AzureBackupRestoreTarget -Context (New-TwinContext -Subscription '<GUID-1>') -Item @{ id = $script:RsItemId } -Options @{ subnetId = 's' }
        $upper.isolated | Should -BeFalse
        $hidden = Get-AzureBackupRestoreTarget -Context (New-TwinContext -Subscription ('<guid-1>' + [string][char]0x200B)) -Item @{ id = $script:RsItemId } -Options @{ subnetId = 's' }
        $hidden.isolated | Should -BeTrue
        $hidden.tier | Should -BeExactly 'vault'
    }

    It 'is not available and names the missing input with the registry word: <Name>' -ForEach @(
        @{ Name = 'an item without an id'; Item = @{}; Mutate = { param($c) [void]$c }; Missing = 'item.id'; Reason = 'csr-constraint' }
        @{ Name = 'a context without a resource group'; Item = $null; Mutate = { param($c) $c.Twin.ResourceGroup = $null }; Missing = 'context.Twin.ResourceGroup'; Reason = 'target-group' }
        @{ Name = 'a context without a region'; Item = $null; Mutate = { param($c) $c.Twin.Region = $null }; Missing = 'context.Twin.Region'; Reason = 'region' }
        @{ Name = 'a context without a virtual network'; Item = $null; Mutate = { param($c) $c.Twin.VnetId = $null }; Missing = 'context.Twin.VnetId'; Reason = 'target-vnet' }
        @{ Name = 'a context whose resource group is empty'; Item = $null; Mutate = { param($c) $c.Twin.ResourceGroup = '' }; Missing = 'context.Twin.ResourceGroup'; Reason = 'target-group' }
        @{ Name = 'a context whose region is a number'; Item = $null; Mutate = { param($c) $c.Twin.Region = 5 }; Missing = 'context.Twin.Region'; Reason = 'region' }
    ) {
        $context = New-TwinContext
        & $Mutate $context
        $itemInput = $(if ($null -eq $Item) { @{ id = $script:RsItemId } } else { $Item })
        $result = Get-AzureBackupRestoreTarget -Context $context -Item $itemInput -Options @{ subnetId = 's' }
        $result.resolved | Should -BeFalse
        $result.available | Should -BeFalse
        $result.reason | Should -BeExactly $Reason
        @($result.missingInput) | Should -Contain $Missing
        $result.tier | Should -BeNullOrEmpty
        $result.effectivePreference | Should -BeNullOrEmpty
        @($result.findings | Where-Object { $_.id -ceq 'tier-changed' }).Count | Should -Be 0
    }

    It 'names every missing input in order, and refuses with the reason of the first' {
        $result = Get-AzureBackupRestoreTarget -Context $null -Item $null -Options $null
        (@($result.missingInput) -join ',') | Should -BeExactly 'item.id,context.Twin.SubscriptionId,context.Twin.ResourceGroup,context.Twin.Region,context.Twin.VnetId'
        $result.reason | Should -BeExactly 'csr-constraint'
        $result.resolved | Should -BeFalse
        $result.isolated | Should -BeNullOrEmpty
        $result.snapshotAllowed | Should -BeFalse
        $noGroup = New-TwinContext
        $noGroup.Twin.ResourceGroup = $null
        $noGroup.Twin.Region = $null
        $second = Get-AzureBackupRestoreTarget -Context $noGroup -Item @{ id = $script:RsItemId } -Options $null
        (@($second.missingInput) -join ',') | Should -BeExactly 'context.Twin.ResourceGroup,context.Twin.Region'
        $second.reason | Should -BeExactly 'target-group'
    }

    It 'does not call a target available when it cannot tell whether the subscriptions differ' {
        $result = Get-AzureBackupRestoreTarget -Context (New-TwinContext) -Item @{ id = '' } -Options $null
        $result.available | Should -BeFalse
        $result.snapshotAllowed | Should -BeFalse
        $result.tier | Should -BeNullOrEmpty
    }

    It 'reads the tier preference <Name> as the default when the options give none' -ForEach @(
        @{ Name = 'absent'; Options = @{ subnetId = 's' } }
        @{ Name = 'an empty recoveryPoint'; Options = @{ subnetId = 's'; recoveryPoint = @{} } }
        @{ Name = '$null'; Options = @{ subnetId = 's'; recoveryPoint = @{ tierPreference = $null } } }
    ) {
        $result = Get-AzureBackupRestoreTarget -Context (New-TwinContext) -Item @{ id = $script:RsItemId } -Options $Options
        $result.preference | Should -BeExactly 'snapshot-first'
        $result.tier | Should -BeExactly 'snapshot'
    }

    It 'refuses the tier preference <Name> with an ArgumentException that names Options' -ForEach @(
        @{ Name = 'snapshot, the word of the manifest'; Word = 'snapshot' }
        @{ Name = 'vault, the word of the manifest'; Word = 'vault' }
        @{ Name = 'any, the word of the manifest'; Word = 'any' }
        @{ Name = 'in capitals'; Word = 'SNAPSHOT-FIRST' }
        @{ Name = 'with a zero-width space'; Word = ('vault-only' + [string][char]0x200B) }
        @{ Name = 'with a soft hyphen inside'; Word = ('snapshot-' + [string][char]0xAD + 'only') }
        @{ Name = 'a number'; Word = 3 }
        @{ Name = 'an empty text'; Word = '' }
    ) {
        $failure = $null
        try { [void](Get-AzureBackupRestoreTarget -Context (New-TwinContext) -Item @{ id = $script:RsItemId } -Options @{ recoveryPoint = @{ tierPreference = $Word } }) }
        catch { $failure = $_.Exception }
        $failure | Should -BeOfType ([System.ArgumentException])
        $failure.ParamName | Should -BeExactly 'Options'
    }

    It 'reads the context that New-StageContext builds, with its Twin member, and a dictionary of the same shape' {
        $context = New-RestoreTestContext
        $sub = $context.Twin.SubscriptionId
        $item = @{ id = "/subscriptions/$sub/resourceGroups/rg-src/providers/Microsoft.RecoveryServices/vaults/rsv-1/backupFabrics/Azure/protectionContainers/c1/protectedItems/i1" }
        $result = Get-AzureBackupRestoreTarget -Context $context -Item $item -Options @{ subnetId = 's' }
        $result.resolved | Should -BeTrue
        $result.subscriptionId | Should -BeExactly $sub
        $result.resourceGroup | Should -BeExactly $context.Twin.ResourceGroup
        $result.region | Should -BeExactly $context.Twin.Region
        $result.vnetId | Should -BeExactly $context.Twin.VnetId
        $result.isolated | Should -BeFalse
        $result.tier | Should -BeExactly 'snapshot'
        $table = @{ Twin = @{ SubscriptionId = '<guid-2>'; ResourceGroup = 'g'; Region = 'westus'; VnetId = 'v' } }
        (Get-AzureBackupRestoreTarget -Context $table -Item $item -Options @{ subnetId = 's' }).tier | Should -BeExactly 'vault'
    }

    It 'returns the members that the callers read, in this order, and changes nothing it was given' {
        $context = New-TwinContext -Subscription '<guid-2>'
        $item = @{ id = $script:RsItemId }
        $options = @{ subnetId = 's'; recoveryPoint = @{ tierPreference = 'snapshot-first' } }
        $before = ConvertTo-Json -InputObject @($context, $item, $options) -Depth 8 -Compress
        $result = @(Get-AzureBackupRestoreTarget -Context $context -Item $item -Options $options)
        $result.Count | Should -Be 1
        (@($result[0].PSObject.Properties.Name) -join '|') | Should -BeExactly 'resolved|available|reason|subscriptionId|resourceGroup|region|vnetId|subnetId|itemSubscriptionId|isolated|snapshotAllowed|preference|effectivePreference|tier|tierNative|missingInput|findings'
        (ConvertTo-Json -InputObject @($context, $item, $options) -Depth 8 -Compress) | Should -BeExactly $before
    }

    It 'has findings that the closed finding of the restore-provider-result contract accepts' -ForEach @(
        @{ Subscription = '<guid-2>'; Preference = 'snapshot-first' }
        @{ Subscription = '<guid-2>'; Preference = 'snapshot-only' }
        @{ Subscription = '<guid-1>'; Preference = 'snapshot-first' }
    ) {
        $result = Get-AzureBackupRestoreTarget -Context (New-TwinContext -Subscription $Subscription) -Item @{ id = $script:RsItemId } -Options @{ recoveryPoint = @{ tierPreference = $Preference } }
        @($result.findings).Count | Should -BeGreaterThan 0
        foreach ($finding in @($result.findings)) {
            $check = Test-JsonSchema -Value $finding -Schema $script:FindingSchema
            $check.Valid | Should -BeTrue -Because $check.Message
        }
    }

    It 'hands the effective preference to the selection: a restore into another subscription reads only a vault copy whose snapshot is gone' {
        $target = Get-AzureBackupRestoreTarget -Context (New-TwinContext -Subscription '<guid-2>') -Item @{ id = $script:RsItemId } -Options @{ subnetId = 's' }
        $selection = Select-AzureBackupRecoveryPoint -Points @($script:Point['p10'], $script:Point['p09'], $script:Point['p07']) -Preference $target.effectivePreference
        $script:PointName[$selection.recoveryPoint.id] | Should -BeExactly 'p07'
        $selection.tier | Should -BeExactly $target.tier
        $selection.tierNative | Should -BeExactly $target.tierNative
    }
}

Describe 'the findings of the module' {

    AfterEach { Assert-NoRestCall }

    It 'holds exactly the findings of the table, each with the severity and the category of this table, and no other' {
        $expected = [ordered]@{
            'snapshot-retention-expired'     = 'info|recovery'
            'tier-changed'                   = 'info|recovery'
            'recovery-point-unavailable'     = 'medium|recovery'
            'retention-no-usable-copy'       = 'medium|recovery'
            'retention-tier-gone'            = 'medium|recovery'
            'cross-tenant'                   = 'medium|recovery'
            'tenant-unverified'              = 'info|configuration'
            'subscription-unknown'           = 'medium|recovery'
            'csr-snapshot-tier'              = 'medium|recovery'
            'csr-tier-unknown'               = 'medium|recovery'
            'csr-vault-disabled'             = 'medium|configuration'
            'csr-vault-permanently-disabled' = 'medium|configuration'
            'csr-vault-state-unknown'        = 'medium|configuration'
            'csr-ade'                        = 'medium|recovery'
            'csr-cmk'                        = 'medium|recovery'
            'csr-unmanaged-disk'             = 'medium|recovery'
            'csr-fact-unknown'               = 'medium|recovery'
            'region-unknown'                 = 'medium|recovery'
            'region-mismatch'                = 'medium|recovery'
            'cross-region-restore'           = 'info|recovery'
            'subnet-unresolved'              = 'info|configuration'
        }
        $rule = Get-ModuleValue -Name 'FindingRule'
        $rule.Count | Should -Be $expected.Count
        foreach ($id in $expected.Keys) {
            $rule.ContainsKey($id) | Should -BeTrue -Because "the finding $id is in the table"
            ($rule[$id].Severity + '|' + $rule[$id].Category) | Should -BeExactly $expected[$id]
        }
    }

    It 'emits every finding of the table in some golden case or row of this file, and no finding that the table does not hold' {
        $seen = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
        foreach ($case in @(ConvertFrom-Json -InputObject (Get-Content -LiteralPath (Join-Path $script:FixtureRoot 'selection-cases.json') -Raw)).cases) { foreach ($finding in @($case.expected.findings)) { [void]$seen.Add($finding.id) } }
        foreach ($case in $script:EligibilityDocument.cases) { foreach ($finding in @($case.expected.findings)) { [void]$seen.Add($finding.id) } }
        foreach ($id in @('tier-changed', 'csr-snapshot-tier', 'subnet-unresolved')) { [void]$seen.Add($id) }
        $rule = Get-ModuleValue -Name 'FindingRule'
        foreach ($id in $seen) { $rule.ContainsKey($id) | Should -BeTrue -Because "$id is not in the table" }
        foreach ($id in $rule.Keys) { $seen.Contains($id) | Should -BeTrue -Because "the finding $id is in the table and no golden case emits it" }
    }

    It 'refuses to build a finding for an id that the table does not hold' {
        $failure = $null
        try { & (Get-Module -Name AzureBackupRecoveryPoint) { New-RestoreFinding -Id 'not-in-the-table' -Title 'x' } }
        catch { $failure = $_.Exception }
        $failure | Should -BeOfType ([System.InvalidOperationException])
    }

    It 'builds a finding with a resource reference and a remediation only when it is given one' {
        $plain = & (Get-Module -Name AzureBackupRecoveryPoint) { New-RestoreFinding -Id 'tier-changed' -Title 'x' }
        @($plain.PSObject.Properties.Name) -join '|' | Should -BeExactly 'id|severity|category|title'
        $full = & (Get-Module -Name AzureBackupRecoveryPoint) { New-RestoreFinding -Id 'tier-changed' -Title 'x' -ResourceRef 'ref' -Remediation 'fix' }
        @($full.PSObject.Properties.Name) -join '|' | Should -BeExactly 'id|severity|category|title|resourceRef|remediation'
    }
}

Describe 'the module: its surface, its purity and the proof that it reaches nothing' {

    BeforeAll {
        $script:ModuleText = [System.IO.File]::ReadAllText($script:ModulePath)

        # The commands of a text, by name (a module prefix is taken off), for the rules that say what the module does not call.
        function Get-CommandNameOf {
            param([Parameter(Mandatory)][string]$Text)
            $errors = $null
            $tree = [System.Management.Automation.Language.Parser]::ParseInput($Text, [ref]$null, [ref]$errors)
            if (@($errors).Count -gt 0) { throw 'The text does not parse.' }
            $names = [System.Collections.Generic.List[string]]::new()
            foreach ($node in $tree.FindAll({ param($candidate) $candidate -is [System.Management.Automation.Language.CommandAst] }, $true)) {
                $name = $node.GetCommandName()
                if ($null -ne $name) { $names.Add($name.Substring($name.LastIndexOf('\') + 1)) }
            }
            $names.ToArray()
        }

        # The commands that a text calls and does not define itself, in the ordinal order of their names.
        function Get-OutsideCommandName {
            param([Parameter(Mandatory)][string]$Text)
            $errors = $null
            $tree = [System.Management.Automation.Language.Parser]::ParseInput($Text, [ref]$null, [ref]$errors)
            if (@($errors).Count -gt 0) { throw 'The text does not parse.' }
            $own = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
            foreach ($node in $tree.FindAll({ param($candidate) $candidate -is [System.Management.Automation.Language.FunctionDefinitionAst] }, $true)) { [void]$own.Add($node.Name) }
            $outside = [System.Collections.Generic.SortedSet[string]]::new([System.StringComparer]::Ordinal)
            foreach ($name in @(Get-CommandNameOf -Text $Text)) { if (-not $own.Contains($name)) { [void]$outside.Add($name) } }
            @($outside)
        }

        # Calls of a method of a string that read the culture unless they are given a StringComparison, and the operators that compare with it.
        # [datetime]::Compare and [System.StringComparer]::Ordinal.Compare read no culture, and a method of a text that gets a StringComparison reads the one it is given.
        function Get-CultureCompareProblem {
            param([Parameter(Mandatory)][string]$Text)
            $errors = $null
            $tree = [System.Management.Automation.Language.Parser]::ParseInput($Text, [ref]$null, [ref]$errors)
            if (@($errors).Count -gt 0) { throw 'The text does not parse.' }
            $problems = [System.Collections.Generic.List[string]]::new()
            $method = @('Compare', 'CompareTo', 'IndexOf', 'LastIndexOf', 'StartsWith', 'EndsWith')
            foreach ($node in $tree.FindAll({ param($candidate) $candidate -is [System.Management.Automation.Language.InvokeMemberExpressionAst] }, $true)) {
                $name = $node.Member.Extent.Text
                if ($method -cnotcontains $name) { continue }
                $receiver = $node.Expression
                if ($node.Static -and $receiver -is [System.Management.Automation.Language.TypeExpressionAst] -and @('string', 'System.String') -notcontains $receiver.TypeName.Name) { continue }
                if ($receiver -is [System.Management.Automation.Language.MemberExpressionAst] -and $receiver.Expression -is [System.Management.Automation.Language.TypeExpressionAst] -and $receiver.Expression.TypeName.Name -like '*StringComparer') { continue }
                $comparison = @($node.Arguments | Where-Object { $_.Extent.Text -like '*StringComparison*' })
                if ($comparison.Count -eq 0) { $problems.Add("the call of $name at line $($node.Extent.StartLineNumber) has no StringComparison") }
            }
            $operator = @('Ceq', 'Ieq', 'Eq', 'Cne', 'Ine', 'Ne', 'Clike', 'Ilike', 'Like', 'Cnotlike', 'Inotlike', 'Notlike', 'Cmatch', 'Imatch', 'Match', 'Cnotmatch', 'Inotmatch', 'Notmatch', 'Contains', 'Ccontains', 'Icontains', 'In', 'Cin', 'Iin', 'Notcontains', 'Notin')
            foreach ($node in $tree.FindAll({ param($candidate) $candidate -is [System.Management.Automation.Language.BinaryExpressionAst] }, $true)) {
                if ($operator -notcontains $node.Operator.ToString()) { continue }
                foreach ($side in @($node.Left, $node.Right)) {
                    if ($side -is [System.Management.Automation.Language.StringConstantExpressionAst] -or $side -is [System.Management.Automation.Language.ExpandableStringExpressionAst]) {
                        $problems.Add("the operator $($node.Operator) at line $($node.Extent.StartLineNumber) compares with a text")
                    }
                }
            }
            foreach ($node in $tree.FindAll({ param($candidate) $candidate -is [System.Management.Automation.Language.SwitchStatementAst] }, $true)) {
                $problems.Add("a switch at line $($node.Extent.StartLineNumber) compares text by the culture")
            }
            $problems.ToArray()
        }
    }

    AfterEach { Assert-NoRestCall }

    It 'exports exactly the three functions of its contract, and no alias, variable or cmdlet' {
        $module = Get-Module -Name AzureBackupRecoveryPoint
        (@($module.ExportedFunctions.Keys | Sort-Object) -join '|') | Should -BeExactly 'Get-AzureBackupRestoreTarget|Select-AzureBackupRecoveryPoint|Test-AzureBackupRestoreEligibility'
        $module.ExportedAliases.Count | Should -Be 0
        $module.ExportedVariables.Count | Should -Be 0
        $module.ExportedCmdlets.Count | Should -Be 0
    }

    It 'has the parameters of its contract: <Function>' -ForEach @(
        @{ Function = 'Select-AzureBackupRecoveryPoint'; Parameter = 'Points|Preference|At|RecoveryPointId|Now' }
        @{ Function = 'Test-AzureBackupRestoreEligibility'; Parameter = 'Point|Vault|Item|Target|Options' }
        @{ Function = 'Get-AzureBackupRestoreTarget'; Parameter = 'Context|Item|Options' }
    ) {
        $command = Get-Command -Name $Function -Module AzureBackupRecoveryPoint
        $common = [System.Management.Automation.PSCmdlet]::CommonParameters
        (@($command.Parameters.Keys | Where-Object { $common -notcontains $_ }) -join '|') | Should -BeExactly $Parameter
    }

    It 'imports no module, requires none and uses no using statement' {
        $module = Get-Module -Name AzureBackupRecoveryPoint
        @($module.RequiredModules).Count | Should -Be 0
        @($module.NestedModules).Count | Should -Be 0
        $names = @(Get-CommandNameOf -Text $script:ModuleText)
        $names | Should -Not -Contain 'Import-Module'
        $script:ModuleText | Should -Not -Match '(?m)^\s*using\s+(module|assembly|namespace)'
        $script:ModuleText | Should -Not -Match '#Requires -Modules'
    }

    It 'calls its own functions and three commands of the engine of PowerShell (Export-ModuleMember, Set-StrictMode, Where-Object), and nothing else' {
        $outside = @(Get-OutsideCommandName -Text $script:ModuleText)
        ($outside -join '|') | Should -BeExactly 'Export-ModuleMember|Set-StrictMode|Where-Object'
    }

    It 'names no door, no az and no way to reach a network, a process, a file, the clock or the environment' {
        $forbidden = @(
            'Invoke-AzureBackupRest', 'Invoke-TwinResourceRest', 'Invoke-ScanAzRest', 'az', 'Invoke-RestMethod', 'Invoke-WebRequest', 'Start-Process', 'Invoke-Expression', 'Invoke-Command', 'Get-AzAccessToken',
            'Get-Date', 'Start-Sleep', 'Get-Random', 'Get-Content', 'Set-Content', 'Add-Content', 'Out-File', 'New-Item', 'Remove-Item', 'Copy-Item', 'Test-Path', 'Get-ChildItem', 'Get-Item',
            'Write-Host', 'Write-Output', 'Write-Verbose', 'Write-Warning', 'Write-Error', 'Write-Debug', 'Write-Information', 'Out-Host', 'Out-String', 'Tee-Object', 'Export-Clixml', 'Export-Csv', 'ConvertTo-Json', 'ConvertFrom-Json'
        )
        $names = @(Get-CommandNameOf -Text $script:ModuleText)
        foreach ($name in $forbidden) { $names | Should -Not -Contain $name -Because "the module must not call $name" }
        foreach ($token in @('ScanEngine', 'DrPipeline', 'management.azure.com', 'api-version', 'UtcNow', '[Environment]', '$env:', 'NewGuid', '[System.IO.File]', '[System.Net')) {
            $script:ModuleText.Contains($token, [System.StringComparison]::OrdinalIgnoreCase) | Should -BeFalse -Because "the module text holds $token"
        }
        # The module of the doors is AzureBackupRest; Restore, in the names of the functions of this module, is not it.
        $script:ModuleText | Should -Not -Match '(?i)\bAzureBackupRest\b' -Because 'the module of the doors is not named by this one'
        $script:ModuleText | Should -Not -Match '\[(datetime|datetimeoffset|System\.DateTime|System\.DateTimeOffset)\]::(Now|UtcNow|Today)'
    }

    It 'can tell a module that reaches out from one that does not: the rule finds a planted door, az, a clock read and an import' {
        $planted = @'
function Invoke-Planted {
    Import-Module AzureBackupRest.psm1
    Invoke-AzureBackupRest -Method GET -Path /x
    & az rest --url x
    Get-Date
}
'@
        $names = @(Get-CommandNameOf -Text $planted)
        foreach ($name in @('Import-Module', 'Invoke-AzureBackupRest', 'az', 'Get-Date')) { $names | Should -Contain $name }
        @(Get-CommandNameOf -Text 'function Get-Clean { param($x) $x.Length }').Count | Should -Be 0
        (@(Get-OutsideCommandName -Text $planted) -join '|') | Should -BeExactly 'Get-Date|Import-Module|Invoke-AzureBackupRest|az'
        'function Test-AzureBackupRestoreEligibility { }' | Should -Not -Match '(?i)\bAzureBackupRest\b'
        'Import-Module AzureBackupRest.psm1' | Should -Match '(?i)\bAzureBackupRest\b'
        'Invoke-AzureBackupRest -Path /x' | Should -Match '(?i)\bAzureBackupRest\b'
    }

    It 'holds no GUID, no api-version, no non-ASCII character and no hand-written forge-role key (the gates of the group)' {
        $script:ModuleText | Should -Not -Match '[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12}'
        $script:ModuleText | Should -Not -Match '[^\x00-\x7F]'
        $script:ModuleText | Should -Not -Match 'forge-role'
        $script:ModuleText | Should -Match '\A#Requires -Version 7\.4'
        $script:ModuleText | Should -Match '(?m)^Set-StrictMode -Version Latest'
    }

    It 'compares every word, id and name by an ordinal rule: no culture operator on a text, no culture overload of a string method, no switch' {
        $problem = @(Get-CultureCompareProblem -Text $script:ModuleText)
        $problem.Count | Should -Be 0 -Because ($problem -join '; ')
    }

    It 'can tell a culture compare from an ordinal one: the rule finds a planted -eq on a text, a Compare, a StartsWith and a switch, and passes the ordinal forms' {
        $bad = @'
function Test-Planted {
    param($a, $b)
    if ($a -eq 'x') { }
    [string]::Compare($a, $b)
    $a.StartsWith($b)
    switch ($a) { 'q' { } }
}
'@
        @(Get-CultureCompareProblem -Text $bad).Count | Should -Be 4
        $good = @'
function Test-Good {
    param($a, $b)
    [string]::Compare($a, $b, [System.StringComparison]::Ordinal)
    $a.StartsWith($b, [System.StringComparison]::OrdinalIgnoreCase)
    [datetime]::Compare($a, $b)
    [System.StringComparer]::OrdinalIgnoreCase.Compare($a, $b)
    $null -eq $a
}
'@
        @(Get-CultureCompareProblem -Text $good).Count | Should -Be 0
    }

    It 'is pure: the same inputs give the same result twice, and the module reads no clock, so the result does not depend on when it runs' {
        $points = @($script:Point['p10'], $script:Point['p09'], $script:Point['p07'])
        $first = ConvertTo-Json -InputObject (Select-AzureBackupRecoveryPoint -Points $points -At '2026-11-09T09:00:00Z') -Depth 8 -Compress
        Start-Sleep -Milliseconds 50
        $second = ConvertTo-Json -InputObject (Select-AzureBackupRecoveryPoint -Points $points -At '2026-11-09T09:00:00Z') -Depth 8 -Compress
        $second | Should -BeExactly $first
    }

    It 'proves that the check for a REST call can fail: a call that az receives and a door call are each seen' {
        # ScanEngine.Common is loaded by AzureBackupRest, not by this file, so it is found among all the loaded modules.
        $engine = @(Get-Module -Name ScanEngine.Common -All)[0]
        $engine | Should -Not -BeNullOrEmpty
        & $engine { az rest --method get --url 'https://management.azure.com/never?api-version=2020-01-01' } | Out-Null
        { Assert-NoRestCall } | Should -Throw
        $script:Az.Calls.Clear()
        $script:Az.Violations.Clear()
        Assert-NoRestCall
        & (Get-Module -Name AzureBackupRest) { Add-AzureBackupCallLogEntry -Method 'GET' -Family 'RecoveryServices' -Action 'read' }
        { Assert-NoRestCall } | Should -Throw
        Clear-AzureBackupCallLog
        Assert-NoRestCall
    }
}
