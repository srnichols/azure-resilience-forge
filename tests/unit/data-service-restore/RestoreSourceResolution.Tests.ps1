#Requires -Version 7.4
#Requires -Modules Pester

# Resolve-RestorePlan over the real restore descriptors of the catalog, for the six data-service restore providers. The resolver skips a restore row as not-applicable unless its descriptor has
# a prerequisite with the id backup-provider whose values hold the backup source of the manifest (spec.source.backupProvider). Each of the six serves one source: azure-sql-restore azure-sql,
# cosmos-restore azure-cosmos-db, postgres-flex-restore azure-postgresql, mysql-flex-restore azure-mysql, sql-vm-restore and aks-backup-restore azure-backup. What this file proves, with the real
# descriptors (Get-StageModuleCatalog) and the real default profile of each CELL type (Resolve-StageProfile):
#   - a manifest that names the provider and carries its source gets it, and every other row is skipped (not-requested, or disabled when the profile has the row off);
#   - the same manifest with another source gets chosen null and the provider is not-applicable (the provider that is named never falls through to another);
#   - for the four sources that only one provider serves, a manifest that names none gets the matching provider;
#   - azure-backup with no provider named chooses azure-backup-vm in each CELL type that has it on and azure-backup-blob when every row is on, because the two Azure Backup providers of the
#     data-service group (tier P2 and P3) sort after the four Azure Backup providers (tier P1); and five example manifests give the plans that their titles say;
#   - a source that no descriptor lists skips every row, and the source is read exactly.
# Nothing here reaches Azure or the network.

BeforeDiscovery {
    $cellType = @('validation-twin', 'recovery-twin-ephemeral', 'recovery-twin-persistent', 'forensic', 'analytics')
    $script:ProviderCase = @(
        @{ Id = 'azure-sql-restore'; Source = 'azure-sql'; Other = 'azure-backup'; Unique = $true }
        @{ Id = 'cosmos-restore'; Source = 'azure-cosmos-db'; Other = 'azure-backup'; Unique = $true }
        @{ Id = 'postgres-flex-restore'; Source = 'azure-postgresql'; Other = 'azure-backup'; Unique = $true }
        @{ Id = 'mysql-flex-restore'; Source = 'azure-mysql'; Other = 'azure-backup'; Unique = $true }
        @{ Id = 'sql-vm-restore'; Source = 'azure-backup'; Other = 'azure-sql'; Unique = $false }
        @{ Id = 'aks-backup-restore'; Source = 'azure-backup'; Other = 'azure-sql'; Unique = $false }
    )
    # Every provider in every CELL type: Cell is part of the row, so the generated test can read it when it runs.
    $script:ProviderCellCase = @(foreach ($provider in $script:ProviderCase) {
            foreach ($cell in $cellType) {
                $row = $provider.Clone()
                $row['Cell'] = $cell
                $row
            }
        })
    $script:UniqueCellCase = @($script:ProviderCellCase | Where-Object { $_['Unique'] })
    # azure-backup with no provider named, under the default profile of each CELL type: what is chosen ('' is no provider).
    $script:DefaultCellCase = @(
        @{ Cell = 'validation-twin'; Chosen = 'azure-backup-vm' }
        @{ Cell = 'recovery-twin-ephemeral'; Chosen = 'azure-backup-vm' }
        @{ Cell = 'recovery-twin-persistent'; Chosen = 'azure-backup-vm' }
        @{ Cell = 'forensic'; Chosen = 'azure-backup-vm' }
        @{ Cell = 'analytics'; Chosen = '' }
    )
    # The four data-service providers that are on by default in these CELL types, as their descriptors say; mysql-flex-restore and aks-backup-restore are off in every one.
    $script:OnByDefaultCase = @(
        @{ Id = 'azure-sql-restore'; On = @('validation-twin', 'recovery-twin-ephemeral', 'forensic') }
        @{ Id = 'cosmos-restore'; On = @('validation-twin', 'recovery-twin-ephemeral', 'forensic') }
        @{ Id = 'postgres-flex-restore'; On = @('validation-twin', 'recovery-twin-ephemeral', 'forensic') }
        @{ Id = 'sql-vm-restore'; On = @('validation-twin', 'recovery-twin-ephemeral', 'forensic') }
        @{ Id = 'mysql-flex-restore'; On = @() }
        @{ Id = 'aks-backup-restore'; On = @() }
    )
}

BeforeAll {
    . (Join-Path $PSScriptRoot '..' '..' 'data-service-restore' '_common.ps1')
    $script:RepoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..' '..' '..')).Path
    $script:Lib = Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'lib'
    $script:CatalogRoot = Join-Path $script:RepoRoot 'src' 'manifests' 'catalog'
    $script:ModuleState = Get-DataRestoreModuleState
    $script:NoAzure = Enter-OfflineEnvironment
    $script:ExitCodeBefore = Get-DataRestoreExitCodeState
    foreach ($name in @('ScanEngine.Common', 'StageProfile', 'RestoreProvider')) { Import-Module (Join-Path $script:Lib "$name.psm1") -ErrorAction Stop }

    # The restore descriptors of the catalog as the catalog loader gives them (validated against the descriptor schema), and the fifteen that exist today by id.
    $script:Descriptor = @(Get-StageModuleCatalog -CatalogRoot $script:CatalogRoot -Stage 'restore')
    $script:KnownId = [string[]]@(
        'aks-backup-restore', 'asr-test-failover', 'azure-backup-blob', 'azure-backup-disk', 'azure-backup-files', 'azure-backup-vm', 'azure-local-asr', 'azure-sql-restore',
        'cosmos-restore', 'mabs-restore', 'mars-restore', 'migrate-test-migration', 'mysql-flex-restore', 'postgres-flex-restore', 'sql-vm-restore'
    )
    $script:KnownDescriptor = @($script:Descriptor | Where-Object { $script:KnownId -ccontains [string]$_.id })
    $script:RowCache = @{}

    # A manifest as the resolver reads it. -Enable names modules that spec.modules switches on (the profile resolver reads that section).
    function Get-SourceManifest {
        [CmdletBinding()]
        param([Parameter(Mandatory)][string]$Source, [string]$Named = '', [string[]]$Enable = @())

        $spec = [ordered]@{ source = [pscustomobject]@{ backupProvider = $Source } }
        if ($Named.Length -gt 0) { $spec['restore'] = [pscustomobject]@{ provider = $Named } }
        if ($Enable.Count -gt 0) {
            $modules = [ordered]@{}
            foreach ($id in $Enable) { $modules[$id] = [pscustomobject]@{ enabled = $true } }
            $spec['modules'] = [pscustomobject]$modules
        }
        [pscustomobject]@{ spec = [pscustomobject]$spec }
    }

    # The restore rows of the profile of a CELL type, from Resolve-StageProfile over the real catalog (the rows that Resolve-RestorePlan is given). The rows do not depend on the
    # source or on the provider that the manifest names, only on spec.modules, so they are made once for each CELL type and set of enabled modules.
    function Get-ProfileRow {
        [CmdletBinding()]
        param([Parameter(Mandatory)][pscustomobject]$Manifest, [Parameter(Mandatory)][string]$Cell, [string[]]$Enable = @())

        $key = '{0}|{1}' -f $Cell, ($Enable -join ',')
        if (-not $script:RowCache.ContainsKey($key)) {
            $script:RowCache[$key] = @(Resolve-StageProfile -Manifest $Manifest -CellType $Cell -Stage 'restore' -CatalogRoot $script:CatalogRoot -WarningAction SilentlyContinue)
        }
        $script:RowCache[$key]
    }

    # Every row of the fifteen on, whatever the profile of a CELL type says.
    function Get-AllOnRow {
        [CmdletBinding()]
        param([string[]]$Id = $script:KnownId)

        @($script:KnownDescriptor | Where-Object { $Id -ccontains [string]$_.id } | ForEach-Object {
                [pscustomobject]@{ id = [string]$_.id; stage = 'restore'; enabled = $true; mode = 'advisory'; required = $false; options = @{}; source = 'default'; reason = $null }
            })
    }

    # The plan of a manifest under the default profile of a CELL type (and the rows that it was made from).
    function Get-CellPlan {
        [CmdletBinding()]
        param([Parameter(Mandatory)][string]$Cell, [Parameter(Mandatory)][string]$Source, [string]$Named = '', [string[]]$Enable = @())

        $manifest = Get-SourceManifest -Source $Source -Named $Named -Enable $Enable
        $row = @(Get-ProfileRow -Manifest $manifest -Cell $Cell -Enable $Enable)
        [pscustomobject]@{ Row = $row; Plan = (Resolve-RestorePlan -Manifest $manifest -Profile $row -Descriptor $script:Descriptor) }
    }

    # The plan of a manifest over the fifteen descriptors with every row on.
    function Get-AllOnPlan {
        [CmdletBinding()]
        param([Parameter(Mandatory)][string]$Source, [string]$Named = '', [string[]]$Without = @())

        $id = @($script:KnownId | Where-Object { $Without -cnotcontains $_ })
        Resolve-RestorePlan -Manifest (Get-SourceManifest -Source $Source -Named $Named) -Profile (Get-AllOnRow -Id $id) -Descriptor $script:KnownDescriptor
    }

    # The skipped rows of a plan as 'reason=id,id;reason=id', reasons and ids in ordinal order, so that two plans are compared as text.
    function Get-SkipSummary {
        [CmdletBinding()]
        [OutputType([string])]
        param([Parameter(Mandatory)][pscustomobject]$Plan)

        $group = [System.Collections.Generic.Dictionary[string, System.Collections.Generic.List[string]]]::new([System.StringComparer]::Ordinal)
        foreach ($entry in @($Plan.skipped)) {
            if (-not $group.ContainsKey([string]$entry.reason)) { $group[[string]$entry.reason] = [System.Collections.Generic.List[string]]::new() }
            $group[[string]$entry.reason].Add([string]$entry.id)
        }
        $reason = [string[]]@($group.Keys)
        [System.Array]::Sort($reason, [System.StringComparer]::Ordinal)
        $part = foreach ($name in $reason) {
            $idList = [string[]]$group[$name].ToArray()
            [System.Array]::Sort($idList, [System.StringComparer]::Ordinal)
            '{0}={1}' -f $name, ($idList -join ',')
        }
        $part -join ';'
    }

    # The ids of the fifteen without the given ones, as the sorted text that Get-SkipSummary writes.
    function Get-OtherIdText {
        [CmdletBinding()]
        [OutputType([string])]
        param([Parameter(Mandatory)][AllowEmptyCollection()][string[]]$Except)

        $idList = [string[]]@($script:KnownId | Where-Object { $Except -cnotcontains $_ })
        [System.Array]::Sort($idList, [System.StringComparer]::Ordinal)
        $idList -join ','
    }

    # A plan's chosen provider as text: '' when none is chosen.
    function Get-ChosenText {
        [CmdletBinding()]
        [OutputType([string])]
        param([Parameter(Mandatory)][pscustomobject]$Plan)

        if ($null -eq $Plan.chosen) { return '' }
        [string]$Plan.chosen
    }

    # An exact compare: Should -BeExactly is culture-sensitive and lets a zero-width space or a soft hyphen through.
    function Test-SameText {
        [CmdletBinding()]
        [OutputType([bool])]
        param([AllowNull()][string]$Actual, [AllowNull()][string]$Expected)

        [string]::Equals($Actual, $Expected, [System.StringComparison]::Ordinal)
    }
}

AfterAll {
    Restore-DataRestoreExitCodeState -State $script:ExitCodeBefore
    Exit-OfflineEnvironment -State $script:NoAzure
    Remove-DataRestoreModuleSince -State $script:ModuleState
}

Describe 'what the test stands on: the real descriptors and the default profile of each CELL type' {

    It 'has the fifteen restore descriptors that exist today, and gives one row for each in every CELL type' {
        foreach ($id in $script:KnownId) { @($script:Descriptor | Where-Object { [string]$_.id -ceq $id }).Count | Should -Be 1 -Because $id }
        foreach ($cell in @('validation-twin', 'recovery-twin-ephemeral', 'recovery-twin-persistent', 'forensic', 'analytics')) {
            $row = @(Get-ProfileRow -Manifest (Get-SourceManifest -Source 'azure-backup') -Cell $cell)
            $row.Count | Should -BeGreaterOrEqual 15 -Because $cell
            foreach ($id in $script:KnownId) { @($row | Where-Object { [string]$_.id -ceq $id }).Count | Should -Be 1 -Because "$id in $cell" }
        }
    }

    It 'has <Id> on by default in exactly the CELL types that this file lists for it, and off in every other (so that no test below passes because a row is off everywhere)' -ForEach $script:OnByDefaultCase {
        foreach ($cell in @('validation-twin', 'recovery-twin-ephemeral', 'recovery-twin-persistent', 'forensic', 'analytics')) {
            $row = @(@(Get-ProfileRow -Manifest (Get-SourceManifest -Source 'azure-backup') -Cell $cell) | Where-Object { [string]$_.id -ceq $Id })
            $row.Count | Should -Be 1
            [bool]$row[0].enabled | Should -Be ($On -ccontains $cell) -Because "$Id in $cell"
        }
    }

    It 'gives the six providers the tiers that put them after the four Azure Backup providers: P2 for four of them, P3 for mysql-flex-restore and aks-backup-restore, and P1 to the four Azure Backup providers' {
        $tier = @{}
        foreach ($descriptor in $script:Descriptor) { $tier[[string]$descriptor.id] = [string]$descriptor.tier }
        foreach ($id in @('azure-sql-restore', 'cosmos-restore', 'postgres-flex-restore', 'sql-vm-restore')) { $tier[$id] | Should -BeExactly 'P2' -Because $id }
        foreach ($id in @('mysql-flex-restore', 'aks-backup-restore')) { $tier[$id] | Should -BeExactly 'P3' -Because $id }
        foreach ($id in @('azure-backup-blob', 'azure-backup-disk', 'azure-backup-files', 'azure-backup-vm')) { $tier[$id] | Should -BeExactly 'P1' -Because $id }
    }
}

Describe 'a manifest that names the provider and carries its source (the default profile of each CELL type)' {

    It '<Id> in <Cell>: chosen when its row is on, and every other row skipped; chosen null and the provider disabled when the profile has it off' -ForEach $script:ProviderCellCase {
        $case = Get-CellPlan -Cell $Cell -Source $Source -Named $Id
        $own = @($case.Row | Where-Object { [string]$_.id -ceq $Id })
        $own.Count | Should -Be 1
        if ([bool]$own[0].enabled) {
            Get-ChosenText -Plan $case.Plan | Should -BeExactly $Id
            $case.Plan.chosenKind | Should -BeExactly 'native'
            @($case.Plan.skipped).Count | Should -Be ($case.Row.Count - 1)
            @($case.Plan.skipped | Where-Object { [string]$_.id -ceq $Id }).Count | Should -Be 0
            @($case.Plan.skipped | ForEach-Object { $_.reason } | Sort-Object -Unique -CaseSensitive) | Should -Be @('disabled', 'not-requested')
        }
        else {
            Get-ChosenText -Plan $case.Plan | Should -BeExactly ''
            $mine = @($case.Plan.skipped | Where-Object { [string]$_.id -ceq $Id })
            $mine.Count | Should -Be 1
            $mine[0].reason | Should -BeExactly 'disabled'
        }
        @($case.Plan.warnings).Count | Should -Be 0
    }

    It '<Id> in <Cell>: with the row switched on by the manifest (spec.modules) the provider is chosen, whatever the default of the CELL type says' -ForEach $script:ProviderCellCase {
        $case = Get-CellPlan -Cell $Cell -Source $Source -Named $Id -Enable @($Id)
        @($case.Row | Where-Object { [string]$_.id -ceq $Id })[0].enabled | Should -BeTrue
        Get-ChosenText -Plan $case.Plan | Should -BeExactly $Id
        $case.Plan.chosenKind | Should -BeExactly 'native'
        @($case.Plan.skipped | Where-Object { [string]$_.id -ceq $Id }).Count | Should -Be 0
    }

    It '<Id> in <Cell>: with the source <Other> instead the provider is not-applicable and nothing is chosen, so the named provider never falls through to another' -ForEach $script:ProviderCellCase {
        $case = Get-CellPlan -Cell $Cell -Source $Other -Named $Id -Enable @($Id)
        Get-ChosenText -Plan $case.Plan | Should -BeExactly ''
        $mine = @($case.Plan.skipped | Where-Object { [string]$_.id -ceq $Id })
        $mine.Count | Should -Be 1
        $mine[0].reason | Should -BeExactly 'not-applicable'
        @($case.Plan.skipped | Where-Object { [string]$_.id -cne $Id -and [string]$_.reason -cne 'not-requested' -and [string]$_.reason -cne 'disabled' }).Count | Should -Be 0
    }
}

Describe 'a manifest that names no provider and carries a source that one provider serves' {

    It '<Id> in <Cell>: the manifest with <Source> gets it when its row is on by default, and nothing when the row is off' -ForEach $script:UniqueCellCase {
        $case = Get-CellPlan -Cell $Cell -Source $Source
        $own = @($case.Row | Where-Object { [string]$_.id -ceq $Id })
        if ([bool]$own[0].enabled) { Get-ChosenText -Plan $case.Plan | Should -BeExactly $Id }
        else {
            Get-ChosenText -Plan $case.Plan | Should -BeExactly ''
            @($case.Plan.skipped | Where-Object { [string]$_.id -ceq $Id })[0].reason | Should -BeExactly 'disabled'
        }
    }

    It '<Id> in <Cell>: the manifest with <Source> that switches the row on gets it, and the 14 other rows are skipped as not-applicable or disabled' -ForEach $script:UniqueCellCase {
        $case = Get-CellPlan -Cell $Cell -Source $Source -Enable @($Id)
        Get-ChosenText -Plan $case.Plan | Should -BeExactly $Id
        $case.Plan.chosenKind | Should -BeExactly 'native'
        @($case.Plan.skipped | Where-Object { [string]$_.reason -cne 'not-applicable' -and [string]$_.reason -cne 'disabled' }).Count | Should -Be 0
    }

    It '<Id>: with every row on and the source <Source>, it is chosen and the other 14 rows are not-applicable' -ForEach @($script:ProviderCase | Where-Object { $_['Unique'] }) {
        $plan = Get-AllOnPlan -Source $Source
        Get-ChosenText -Plan $plan | Should -BeExactly $Id
        Test-SameText -Actual (Get-SkipSummary -Plan $plan) -Expected ('not-applicable=' + (Get-OtherIdText -Except @($Id))) | Should -BeTrue -Because (Get-SkipSummary -Plan $plan)
    }

    It '<Id>: with every row on and the source <Other> it is not chosen, and it is not-applicable' -ForEach $script:ProviderCase {
        $plan = Get-AllOnPlan -Source $Other
        $mine = @($plan.skipped | Where-Object { [string]$_.id -ceq $Id })
        $mine.Count | Should -Be 1
        $mine[0].reason | Should -BeExactly 'not-applicable'
        Get-ChosenText -Plan $plan | Should -Not -BeExactly $Id
    }
}

Describe 'the default resolution for azure-backup is the Azure Backup providers first, and a provider that the manifest names is chosen for its own source' {

    It 'azure-backup with no provider named chooses <Chosen> under the default profile of <Cell> (an empty text is no provider)' -ForEach $script:DefaultCellCase {
        $case = Get-CellPlan -Cell $Cell -Source 'azure-backup'
        Get-ChosenText -Plan $case.Plan | Should -BeExactly $Chosen
    }

    It 'azure-backup with no provider named chooses azure-backup-blob when every restore row is on: the lowest id of the four Azure Backup providers of tier P1' {
        $plan = Get-AllOnPlan -Source 'azure-backup'
        Get-ChosenText -Plan $plan | Should -BeExactly 'azure-backup-blob'
        $plan.chosenKind | Should -BeExactly 'native'
    }

    It 'makes sql-vm-restore and aks-backup-restore applicable to azure-backup, and ranks them after the four Azure Backup providers (lower-precedence, not not-applicable)' {
        $plan = Get-AllOnPlan -Source 'azure-backup'
        $line = @($plan.skipped | ForEach-Object { '{0}:{1}' -f $_.id, $_.reason })
        $line | Should -Contain 'sql-vm-restore:lower-precedence'
        $line | Should -Contain 'aks-backup-restore:lower-precedence'
        foreach ($id in @('azure-sql-restore', 'cosmos-restore', 'postgres-flex-restore', 'mysql-flex-restore')) { $line | Should -Contain "${id}:not-applicable" }
    }

    It 'chooses sql-vm-restore for azure-backup when it is the first of the Azure Backup providers that is on (tier P2 before tier P3, and every P1 row off)' {
        $plan = Get-AllOnPlan -Source 'azure-backup' -Without @('azure-backup-blob', 'azure-backup-disk', 'azure-backup-files', 'azure-backup-vm')
        Get-ChosenText -Plan $plan | Should -BeExactly 'sql-vm-restore'
        Get-ChosenText -Plan (Get-AllOnPlan -Source 'azure-backup' -Without @('azure-backup-blob', 'azure-backup-disk', 'azure-backup-files', 'azure-backup-vm', 'sql-vm-restore')) | Should -BeExactly 'aks-backup-restore'
    }

    It 'chooses sql-vm-restore for a manifest that names it, and aks-backup-restore for one that names it, even though azure-backup-blob would win without the name' {
        Get-ChosenText -Plan (Get-AllOnPlan -Source 'azure-backup' -Named 'sql-vm-restore') | Should -BeExactly 'sql-vm-restore'
        Get-ChosenText -Plan (Get-AllOnPlan -Source 'azure-backup' -Named 'aks-backup-restore') | Should -BeExactly 'aks-backup-restore'
    }

    It 'chooses an Azure Backup provider that the manifest names: azure-backup-vm, azure-backup-disk, azure-backup-files and azure-backup-blob are chosen when named' -ForEach @(
        @{ Id = 'azure-backup-vm' }, @{ Id = 'azure-backup-disk' }, @{ Id = 'azure-backup-files' }, @{ Id = 'azure-backup-blob' }
    ) {
        Get-ChosenText -Plan (Get-AllOnPlan -Source 'azure-backup' -Named $Id) | Should -BeExactly $Id
    }

    It 'chooses the provider of another source when the manifest names it: mars-restore for mars, mabs-restore for mabs, and the three Site Recovery providers for azure-site-recovery' -ForEach @(
        @{ Id = 'mars-restore'; Source = 'mars' }, @{ Id = 'mabs-restore'; Source = 'mabs' }, @{ Id = 'asr-test-failover'; Source = 'azure-site-recovery' }
        @{ Id = 'azure-local-asr'; Source = 'azure-site-recovery' }, @{ Id = 'migrate-test-migration'; Source = 'azure-site-recovery' }
    ) {
        Get-ChosenText -Plan (Get-AllOnPlan -Source $Source -Named $Id) | Should -BeExactly $Id
    }
}

Describe 'five example manifests (every restore row on) and the plan that each gets' {

    It '(a) azure-backup with no provider: azure-backup-blob is chosen, the other five Azure Backup providers are lower-precedence and the nine providers of other sources are not-applicable' {
        $plan = Get-AllOnPlan -Source 'azure-backup'
        Get-ChosenText -Plan $plan | Should -BeExactly 'azure-backup-blob'
        Test-SameText -Actual (Get-SkipSummary -Plan $plan) -Expected ('lower-precedence=aks-backup-restore,azure-backup-disk,azure-backup-files,azure-backup-vm,sql-vm-restore;not-applicable=asr-test-failover,azure-local-asr,azure-sql-restore,cosmos-restore,mabs-restore,mars-restore,migrate-test-migration,mysql-flex-restore,postgres-flex-restore') | Should -BeTrue -Because (Get-SkipSummary -Plan $plan)
        @($plan.warnings).Count | Should -Be 0
    }

    It '(b) azure-backup naming sql-vm-restore: sql-vm-restore, every other row not-requested' {
        $plan = Get-AllOnPlan -Source 'azure-backup' -Named 'sql-vm-restore'
        Get-ChosenText -Plan $plan | Should -BeExactly 'sql-vm-restore'
        Test-SameText -Actual (Get-SkipSummary -Plan $plan) -Expected ('not-requested=' + (Get-OtherIdText -Except @('sql-vm-restore'))) | Should -BeTrue -Because (Get-SkipSummary -Plan $plan)
    }

    It '(c) azure-backup naming azure-sql-restore: nothing chosen, azure-sql-restore not-applicable, every other row not-requested' {
        $plan = Get-AllOnPlan -Source 'azure-backup' -Named 'azure-sql-restore'
        Get-ChosenText -Plan $plan | Should -BeExactly ''
        $plan.chosenKind | Should -BeNullOrEmpty
        Test-SameText -Actual (Get-SkipSummary -Plan $plan) -Expected ('not-applicable=azure-sql-restore;not-requested=' + (Get-OtherIdText -Except @('azure-sql-restore'))) | Should -BeTrue -Because (Get-SkipSummary -Plan $plan)
    }

    It '(d) azure-sql with no provider: azure-sql-restore, every other row not-applicable' {
        $plan = Get-AllOnPlan -Source 'azure-sql'
        Get-ChosenText -Plan $plan | Should -BeExactly 'azure-sql-restore'
        Test-SameText -Actual (Get-SkipSummary -Plan $plan) -Expected ('not-applicable=' + (Get-OtherIdText -Except @('azure-sql-restore'))) | Should -BeTrue -Because (Get-SkipSummary -Plan $plan)
    }

    It '(e) azure-sql naming azure-sql-restore: azure-sql-restore, every other row not-requested' {
        $plan = Get-AllOnPlan -Source 'azure-sql' -Named 'azure-sql-restore'
        Get-ChosenText -Plan $plan | Should -BeExactly 'azure-sql-restore'
        Test-SameText -Actual (Get-SkipSummary -Plan $plan) -Expected ('not-requested=' + (Get-OtherIdText -Except @('azure-sql-restore'))) | Should -BeTrue -Because (Get-SkipSummary -Plan $plan)
    }
}

Describe 'a source that no descriptor lists is skipped, and the source is read exactly' {

    It 'skips every row as not-applicable for the source <Text>, and chooses nothing' -ForEach @(
        @{ Text = 'azure-sql-database' }, @{ Text = 'Azure-SQL' }, @{ Text = 'AZURE-COSMOS-DB' }, @{ Text = 'azure-sql ' }, @{ Text = ('azure-mysql' + [char]0x200B) }, @{ Text = ('azure-post' + [char]0x00AD + 'gresql') }, @{ Text = 'azure-cosmos' }
    ) {
        $plan = Get-AllOnPlan -Source $Text
        Get-ChosenText -Plan $plan | Should -BeExactly ''
        Test-SameText -Actual (Get-SkipSummary -Plan $plan) -Expected ('not-applicable=' + (Get-OtherIdText -Except @())) | Should -BeTrue -Because (Get-SkipSummary -Plan $plan)
    }
}
