#Requires -Version 7.4
#Requires -Modules Pester

# the optional restore providers azure-local-asr (src/scripts/dr-pipeline/stage-modules/restore/azure-local-asr.ps1) and migrate-test-migration
# (.../migrate-test-migration.ps1), their descriptors, and the cleanup handler of the kind asr-test-migration (.../restore/cleanup/asr-test-migration.ps1).
# Both providers are opt-in and preview: they are off in every CELL type, never required, and their maturity lives in the descriptor only. azure-local-asr follows asr-test-failover
# and cleans through the handler of that kind; its success path cannot be reached through the real client (no instance type maps to the kind azure-local, and the start takes the
# kind a2a only), so it is tested with the two client functions that stand for the kind mocked at the boundary of the provider. migrate-test-migration starts an Azure Migrate test
# migration of an agentless VMware item, is a pre-migration rehearsal and never a drill, and cleans through the handler of its own kind.
# What it guards: the descriptors; the options and their bounds (an invalid one fails before any Azure call); the unconfirmed paths (no write); the pre-flight, which sends reads only,
# with the target-group rule for the group in which the platform creates the test machine (every rule a mutant); the success hand-over (no executor call, the refs in the order of the calls, the machine in the target group, no sourceVaultId, the labels and the maturity words); every incomplete path (one executor call in finally with the explicit
# budget, the original failure kept, a lost start never adopted); the two handler functions with the bounded wait and the not-finished outcome; the real cleanup executor over the
# refs of both providers; and the call set. Every test writes only under $TestDrive; every Azure call goes through a mocked Invoke-ScanAzRest; the clock is a fake one.

BeforeDiscovery {
    . (Join-Path $PSScriptRoot '..' '..' 'replication-restore' 'AsrTestSupport.ps1')
    # See AsrReplicationStart.Tests.ps1: this discard tells the discovery rule of tests/unit/meta that $null is no variable that only a run-phase block assigns.
    $null = $null

    $script:ModuleCase = @(
        @{ Id = 'azure-local-asr'; RoleReason = 'provisional'; RoleName = 'Forge Site Recovery Test Failover'; StartAction = '*/replicationProtectedItems/testFailover/action'; Prereq = 'replication-state,recovery-point,stale-test-failover,network-isolation,backup-provider'; Reason = 'options,artifacts-dir,rbac,item-limit,provider-type-unconfirmed,start-failed,start-unconfirmed,job-failed'; Point = 'latest-processed'; Cloud = 'on-premises' }
        @{ Id = 'migrate-test-migration'; RoleReason = 'migration actions are in the Contributor role only'; RoleName = 'Forge Site Recovery Test Migration'; StartAction = '*/replicationMigrationItems/testMigrate/action'; Prereq = 'migration-path,recovery-point,stale-test-migration,network-isolation,backup-provider'; Reason = 'options,rbac,item-limit,not-applicable,migration-path-unconfirmed,migration-path,stale-test-migration,network-isolation,start-failed,start-unconfirmed,job-failed'; Point = 'latest'; Cloud = 'on-premises' }
    )
    $script:BoundCase = @(
        @{ Option = 'timeoutMinutes'; Low = 1; High = 240; Below = 0; Above = 241 }
        @{ Option = 'pollSeconds'; Low = 5; High = 300; Below = 4; Above = 301 }
        @{ Option = 'holdMinutes'; Low = 1; High = 480; Below = 0; Above = 481 }
        @{ Option = 'maxItems'; Low = 1; High = 6; Below = 0; Above = 7 }
    )
    $script:CommonBadOption = @(
        @{ Name = 'no vaultId'; Change = { param($o) $o.Remove('vaultId') } }
        @{ Name = 'a vaultId that is not a vault id'; Change = { param($o) $o['vaultId'] = '/subscriptions/not-a-vault' } }
        @{ Name = 'a vaultId that is a list'; Change = { param($o) $o['vaultId'] = @($o['vaultId'], $o['vaultId']) } }
        @{ Name = 'a networkId that is not an id'; Change = { param($o) $o['networkId'] = 'vnet-twin' } }
        @{ Name = 'a recoveryPointOption of another letter case'; Change = { param($o) $o['recoveryPointOption'] = 'Latest' } }
        @{ Name = 'a recoveryPointOption that is not one of the words'; Change = { param($o) $o['recoveryPointOption'] = 'newest' } }
        @{ Name = 'custom with no recoveryPointAt'; Change = { param($o) $o['recoveryPointOption'] = 'custom' } }
        @{ Name = 'custom with a recoveryPointAt that is no date'; Change = { param($o) $o['recoveryPointOption'] = 'custom'; $o['recoveryPointAt'] = 'yesterday' } }
        @{ Name = 'custom with a recoveryPointAt that has no zone'; Change = { param($o) $o['recoveryPointOption'] = 'custom'; $o['recoveryPointAt'] = '2026-11-10T08:50:00' } }
        @{ Name = 'a sourceCloud that is not one of the four'; Change = { param($o) $o['sourceCloud'] = 'azure-stack' } }
        @{ Name = 'a sourceCloud of another letter case'; Change = { param($o) $o['sourceCloud'] = 'Azure' } }
        @{ Name = 'an itemNames that holds an empty name'; Change = { param($o) $o['itemNames'] = @('vm-app-01', '') } }
        @{ Name = 'an itemNames that holds a name with a slash'; Change = { param($o) $o['itemNames'] = @('vm/app') } }
        @{ Name = 'a timeoutMinutes that is a text'; Change = { param($o) $o['timeoutMinutes'] = '60' } }
        @{ Name = 'a pollSeconds that is a fraction'; Change = { param($o) $o['pollSeconds'] = 7.5 } }
        @{ Name = 'a maxItems that is a boolean'; Change = { param($o) $o['maxItems'] = $true } }
        @{ Name = 'a cleanup-mode option'; Change = { param($o) $o['cleanupMode'] = 'immediate' } }
        @{ Name = 'a sourceTypes option (the module has no such option)'; Change = { param($o) $o['sourceTypes'] = @('a2a') } }
        @{ Name = 'a twinRole option (the module has no such option)'; Change = { param($o) $o['twinRole'] = @{ principalId = '00000000-0000-0000-0000-000000000005'; roleDefinition = 'role-id' } } }
    )
    $script:LocalTargetGroupCase = @(
        @{ Name = 'the source CELL group'; Rule = 'source-group'; Group = 'rg-cell-test'; Subscription = ''; Graph = 'group' }
        @{ Name = 'a protected group (the group of the source machine of the item)'; Rule = 'protected-group'; Group = 'rg-src-test'; Subscription = ''; Graph = 'group' }
        @{ Name = 'a group that does not exist'; Rule = 'group-not-found'; Group = 'rg-dr-test'; Subscription = ''; Graph = 'groupMissing' }
        @{ Name = 'a group of another subscription'; Rule = 'other-subscription'; Group = 'rg-dr-test'; Subscription = '00000000-0000-0000-0000-000000000002'; Graph = 'group' }
        @{ Name = 'a group outside the recovery region'; Rule = 'other-region'; Group = 'rg-dr-test'; Subscription = ''; Graph = 'groupOtherRegion' }
    )
    $script:MigrationTargetGroupCase = @(
        @{ Name = 'the source CELL group'; Rule = 'source-group'; Group = 'rg-cell-test'; Subscription = ''; Region = 'eastus'; Graph = 'group' }
        @{ Name = 'a protected group (the group of the machine that Azure Migrate discovered)'; Rule = 'protected-group'; Group = 'rg-migrate-project'; Subscription = ''; Region = 'eastus'; Graph = 'group' }
        @{ Name = 'a group that does not exist'; Rule = 'group-not-found'; Group = 'rg-mig-target'; Subscription = ''; Region = 'eastus'; Graph = 'groupMissing' }
        @{ Name = 'a group of another subscription'; Rule = 'other-subscription'; Group = 'rg-mig-target'; Subscription = '00000000-0000-0000-0000-000000000002'; Region = 'eastus'; Graph = 'group' }
        @{ Name = 'a group outside the target region'; Rule = 'other-region'; Group = 'rg-mig-target'; Subscription = ''; Region = 'eastus'; Graph = 'groupOtherRegion' }
        @{ Name = 'an item that names no target region'; Rule = 'region-unreadable'; Group = 'rg-mig-target'; Subscription = ''; Region = ''; Graph = 'group' }
    )
    $script:LocalNetworkCase = @(
        @{ Name = 'the recovery network of the item'; Reason = 'is-recovery-network'; Net = 'recovery'; GraphName = 'network' }
        @{ Name = 'a network outside the resource group of the twin'; Reason = 'outside-twin-group'; Net = 'other-group'; GraphName = 'network' }
        @{ Name = 'a network of another subscription'; Reason = 'outside-twin-group'; Net = 'other-subscription'; GraphName = 'network' }
        @{ Name = 'no network at all: no networkId option and no network of the twin'; Reason = 'network-unknown'; Net = 'none'; GraphName = 'network' }
        @{ Name = 'the network of the twin when the twin lies in another region than the recovery region'; Reason = 'region-mismatch'; Net = 'twin-region'; GraphName = 'network' }
        @{ Name = 'a second twin network that the graph places in another region'; Reason = 'region-mismatch'; Net = 'second'; GraphName = 'networkOtherRegion' }
        @{ Name = 'a second twin network that the graph does not find'; Reason = 'network-not-found'; Net = 'second'; GraphName = 'networkMissing' }
        @{ Name = 'a second twin network whose read is refused'; Reason = 'network-read-failed'; Net = 'second'; GraphName = 'refused' }
    )
    $script:MigrationNetworkCase = @(
        @{ Name = 'a network outside the resource group of the twin'; Reason = 'outside-twin-group'; Net = 'other-group'; GraphName = 'network' }
        @{ Name = 'a network of another subscription'; Reason = 'outside-twin-group'; Net = 'other-subscription'; GraphName = 'network' }
        @{ Name = 'no network at all: no networkId option and no network of the twin'; Reason = 'network-unknown'; Net = 'none'; GraphName = 'network' }
        @{ Name = 'the network of the twin when the twin lies in another region than the target region'; Reason = 'region-mismatch'; Net = 'twin-region'; GraphName = 'network' }
        @{ Name = 'a second twin network that the graph places in another region'; Reason = 'region-mismatch'; Net = 'second'; GraphName = 'networkOtherRegion' }
        @{ Name = 'a second twin network that the graph does not find'; Reason = 'network-not-found'; Net = 'second'; GraphName = 'networkMissing' }
        @{ Name = 'a second twin network whose read is refused'; Reason = 'network-read-failed'; Net = 'second'; GraphName = 'refused' }
    )
    $script:LocalStateCase = @(
        @{ Name = 'a critical health'; Detail = @{ Health = 'Critical' } }
        @{ Name = 'an empty health'; Detail = @{ Health = '' } }
        @{ Name = 'a protection state that is not Protected'; Detail = @{ Protection = 'UnprotectedCandidate' } }
        @{ Name = 'an empty protection state'; Detail = @{ Protection = '' } }
    )
    $script:IncompleteCase = @(
        @{ Name = 'a start that the service refuses'; Case = 'start-refused'; Reason = 'start-failed' }
        @{ Name = 'a start that conflicts with a running job'; Case = 'start-conflict'; Reason = 'start-failed' }
        @{ Name = 'a start that gets no answer'; Case = 'start-lost'; Reason = 'start-unconfirmed' }
        @{ Name = 'a start that the item never shows'; Case = 'start-unseen'; Reason = 'start-unconfirmed' }
        @{ Name = 'a job that fails'; Case = 'job-failed'; Reason = 'job-failed' }
        @{ Name = 'a job that stops in the state Other'; Case = 'job-other'; Reason = 'job-failed' }
        @{ Name = 'a job that waits suspended for something other than the stop of the test failover'; Case = 'job-suspended-other'; Reason = 'job-failed' }
        @{ Name = 'a job that never reaches its end'; Case = 'job-never-ends'; Reason = 'timeout' }
    )
    $script:UnprovenCase = @(
        @{ Name = 'a ref of another run'; Mode = 'run'; Reason = 'run-id-mismatch' }
        @{ Name = 'a ref that carries no job id'; Mode = 'nojob'; Reason = 'no-job-id' }
        @{ Name = 'a ref whose job id is not a text'; Mode = 'numberjob'; Reason = 'no-job-id' }
        @{ Name = 'a ref that names another job than the pending one'; Mode = 'otherjob'; Reason = 'job-mismatch' }
    )
    $script:ReadFaultCase = @(
        @{ Name = 'a refused read'; Status = 403 }
        @{ Name = 'a server error'; Status = 500 }
        @{ Name = 'a read that gets no answer'; Status = $null }
        @{ Name = 'a read that is refused as a bad request'; Status = 400 }
    )
    $script:BoundWaitCase = @(
        @{ Name = 'ends exactly at the bound'; Delay = 420; Outcome = 'removed' }
        @{ Name = 'ends a second after the bound'; Delay = 421; Outcome = 'not-finished' }
    )
    $script:PointCase = @(
        @{ Option = 'latest'; At = $null; Sent = 'point-m3'; Consistency = 'crash'; Created = '2026-11-10T08:55:00Z' }
        @{ Option = 'latest-app-consistent'; At = $null; Sent = 'point-m2'; Consistency = 'application'; Created = '2026-11-10T08:40:00Z' }
        @{ Option = 'custom'; At = '2026-11-10T08:20:00Z'; Sent = 'point-m1'; Consistency = 'crash'; Created = '2026-11-10T08:10:00Z' }
    )
}

BeforeAll {
    $script:RepoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..' '..' '..')).Path
    $script:ModuleNamesBefore = @(Get-Module -All | ForEach-Object { $_.Name })
    . (Join-Path $PSScriptRoot '..' '..' 'replication-restore' '_common.ps1')
    . (Join-Path $PSScriptRoot '..' '..' 'replication-restore' 'AsrTestSupport.ps1')
    . (Join-Path $PSScriptRoot '..' '..' 'replication-restore' 'fixtures' 'modules' 'asr-test-failover' 'Support.ps1')
    . (Join-Path $PSScriptRoot '..' '..' 'replication-restore' 'fixtures' 'modules' 'optional' 'Support.ps1')
    . (Join-Path $PSScriptRoot '..' '..' 'stage-framework' 'fixtures' 'rbac' 'RbacTestSupport.ps1')
    $script:NoAzure = Enter-NoAzureGuard -Root $TestDrive
    $script:Lib = Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'lib'
    $script:RestoreRoot = Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'stage-modules' 'restore'
    $script:LocalPath = Join-Path $script:RestoreRoot 'azure-local-asr.ps1'
    $script:MigrationPath = Join-Path $script:RestoreRoot 'migrate-test-migration.ps1'
    $script:HandlerPath = Join-Path $script:RestoreRoot 'cleanup' 'asr-test-migration.ps1'
    $script:CatalogRoot = Join-Path $script:RepoRoot 'src' 'manifests' 'catalog' 'stage-modules'
    $script:FixtureRoot = Join-Path $script:RepoRoot 'tests' 'replication-restore' 'fixtures' 'modules' 'optional'
    foreach ($name in @('ScanEngine.Common', 'ForgeRunTag', 'ScanQuery', 'RestoreProvider', 'RestorePreflight', 'StageModule.Common', 'AsrReplication')) {
        Import-Module (Join-Path $script:Lib "$name.psm1") -ErrorAction Stop
    }
    . $script:HandlerPath
    $script:Vault = Get-AsrTestId -Kind 'vault'
    $script:ItemId = Get-AsrTestId -Kind 'item'
    $script:MigrationItemId = Get-AsrTestId -Kind 'migrationItem'
    $script:JobName = Get-AsrTestId -Kind 'job'
    $script:CleanupJob = '00000000-0000-0000-0000-000000000007'
    $script:Subscription = Get-AsrTestId -Kind 'subscription'
    $script:C203Schema = Get-Content -LiteralPath (Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'schema' 'restore-provider-result.schema.json') -Raw
    $script:DescriptorSchema = [System.IO.File]::ReadAllText((Join-Path $script:RepoRoot 'src' 'manifests' 'schema' 'stage-module-descriptor.schema.json'))
    $script:ManifestPath = Join-Path $script:RepoRoot 'tests' 'replication-restore' 'fixtures' 'api' 'outcome.json'
    $script:Manifest = $null
    if (Test-Path -LiteralPath $script:ManifestPath) { $script:Manifest = ConvertFrom-Json -InputObject ([System.IO.File]::ReadAllText($script:ManifestPath)) -AsHashtable -Depth 30 }
    $script:ProviderPathOf = @{ 'azure-local-asr' = $script:LocalPath; 'migrate-test-migration' = $script:MigrationPath }

    function Get-C203Problem {
        # What Test-Json finds wrong with a result against the restore-provider-result schema: nothing for a valid one.
        param([Parameter(Mandatory)][object]$Result)
        $json = ConvertTo-Json -InputObject $Result -Depth 30 -Compress
        $problem = $null
        $null = Test-Json -Json $json -Schema $script:C203Schema -ErrorVariable problem -ErrorAction SilentlyContinue
        @($problem | ForEach-Object { $_.Exception.Message })
    }

    function Get-Check {
        # The checks that the provider answered for -Preflight, by id.
        param([Parameter(Mandatory)][object]$Answer, [Parameter(Mandatory)][string]$Id)
        @($Answer.checks | Where-Object { $_.id -ceq $Id })
    }

    function Get-FirstUnavailable {
        param([Parameter(Mandatory)][object]$Answer)
        @($Answer.checks | Where-Object { $_.state -ceq 'unavailable' } | Select-Object -First 1)
    }

    function Get-WriteCall {
        # The calls of the world that are not reads and not the Resource Graph read.
        param([Parameter(Mandatory)][pscustomobject]$World)
        @($World.Calls | Where-Object { $_.Method -cne 'GET' -and $_.Path -notlike '*/providers/Microsoft.ResourceGraph/*' })
    }

    function Get-Thrown {
        # The ErrorRecord that a script block throws, or $null.
        param([Parameter(Mandatory)][scriptblock]$Script)
        try { $null = & $Script } catch { return $_ }
        $null
    }

    function Get-ExecutorDefault {
        # The default of -BudgetSeconds as the parameter block of Invoke-RestoreCleanup states it, read from the module and never copied.
        Get-AsrExecutorBudgetDefault
    }

    function Get-DescriptorOf {
        param([Parameter(Mandatory)][string]$Id)
        ConvertFrom-Json -InputObject ([System.IO.File]::ReadAllText((Join-Path $script:CatalogRoot 'restore' "$Id.json"))) -AsHashtable -Depth 40
    }

    function Get-EmittedReason {
        # The first literal argument of every New-Check and Build-Failure call of a provider script: the unavailable reasons that it emits.
        param([Parameter(Mandatory)][string]$Path)
        $tree = [System.Management.Automation.Language.Parser]::ParseFile($Path, [ref]$null, [ref]$null)
        $commands = @($tree.FindAll({ param($n) $n -is [System.Management.Automation.Language.CommandAst] }, $true))
        $emitted = [System.Collections.Generic.List[string]]::new()
        foreach ($name in @('New-Check', 'Build-Failure')) {
            foreach ($command in @($commands | Where-Object { $_.GetCommandName() -ceq $name })) {
                $first = @($command.CommandElements)[1]
                if ($first -is [System.Management.Automation.Language.StringConstantExpressionAst]) { $emitted.Add($first.Value) }
            }
        }
        [string[]]@($emitted | Sort-Object -Unique)
    }
}

AfterAll {
    Exit-NoAzureGuard -Saved $script:NoAzure
    Remove-ModuleLoadedSince -Before $script:ModuleNamesBefore -RepoRoot $script:RepoRoot
}

Describe 'the descriptor of <Id>' -ForEach $script:ModuleCase {
    It 'validates against the stage-descriptor schema and holds its members: a restore provider of the replication-restore group, tier P3, native, in development' {
        $text = [System.IO.File]::ReadAllText((Join-Path $script:CatalogRoot 'restore' "$Id.json"))
        $problem = $null
        $null = Test-Json -Json $text -Schema $script:DescriptorSchema -ErrorVariable problem -ErrorAction SilentlyContinue
        @($problem | ForEach-Object { $_.Exception.Message }) | Should -BeNullOrEmpty
        $descriptor = Get-DescriptorOf -Id $Id
        $descriptor.id | Should -BeExactly $Id
        $descriptor.stage | Should -BeExactly 'restore'
        $descriptor.class | Should -BeExactly 'restore-provider'
        $descriptor.tier | Should -BeExactly 'P3'
        $descriptor.group | Should -BeExactly 'replication-restore'
        $descriptor.native | Should -BeTrue
        $descriptor.status | Should -BeExactly 'in-development'
        $descriptor.implementation.script | Should -BeExactly "$Id.ps1"
        $descriptor.PSObject.Properties['replaces'] | Should -BeNullOrEmpty
        $descriptor.ContainsKey('replaces') | Should -BeFalse -Because 'no optional module names a capability that it replaces'
        Test-Path -LiteralPath $script:ProviderPathOf[$Id] | Should -BeTrue
    }

    It 'is a preview, and never ga: the schema refuses a preview module that is required, and a ga module is not what this module is' {
        $descriptor = Get-DescriptorOf -Id $Id
        $descriptor.maturity | Should -BeExactly 'preview'
        $text = [System.IO.File]::ReadAllText((Join-Path $script:CatalogRoot 'restore' "$Id.json"))
        $required = $text -replace '"validation-twin": \{ "enabled": false, "mode": "advisory", "required": false \}', '"validation-twin": { "enabled": false, "mode": "advisory", "required": true }'
        $required | Should -Not -BeExactly $text -Because 'the plant must have changed the text'
        [bool](Test-Json -Json $required -Schema $script:DescriptorSchema -ErrorAction SilentlyContinue) | Should -BeFalse -Because 'required: true is forbidden for a preview module'
    }

    It 'is off, advisory and not required in every CELL type: an optional module stays off whatever the matrix proposes for the main modules' {
        $cells = (Get-DescriptorOf -Id $Id).defaults.byCellType
        @($cells.Keys).Count | Should -Be 5
        foreach ($type in $cells.Keys) {
            $cells[$type].enabled | Should -BeFalse -Because $type
            $cells[$type].mode | Should -BeExactly 'advisory' -Because $type
            $cells[$type].required | Should -BeFalse -Because $type
        }
    }

    It 'names the roles at the scopes vault and source only, never Contributor or the Operator, a custom role at the vault that holds the start of the module and a built-in Reader at the source, and lists the prerequisites and reasons that it emits' {
        $descriptor = Get-DescriptorOf -Id $Id
        @($descriptor.identityRoles | ForEach-Object { $_.scope } | Sort-Object -Unique) | Should -Be @('source', 'vault')
        @($descriptor.identityRoles | ForEach-Object { $_.name }) | Should -Not -Contain 'Contributor'
        @($descriptor.identityRoles | ForEach-Object { $_.name }) | Should -Not -Contain 'Site Recovery Operator'
        $custom = @($descriptor.identityRoles | Where-Object { $_.kind -ceq 'custom' })
        $custom.Count | Should -Be 1
        $custom[0].name | Should -BeExactly $RoleName
        $custom[0].scope | Should -BeExactly 'vault'
        @($custom[0].actions | Where-Object { $_ -like $StartAction }).Count | Should -Be 1 -Because 'the role holds the start of the module'
        $builtin = @($descriptor.identityRoles | Where-Object { $_.kind -ceq 'builtin' })
        $builtin.Count | Should -Be 1
        $builtin[0].name | Should -BeExactly 'Reader'
        $builtin[0].scope | Should -BeExactly 'source'
        foreach ($role in @($descriptor.identityRoles)) { $role.reason | Should -Match 'provisional' }
        foreach ($role in @($descriptor.identityRoles)) { $role.reason | Should -Match $RoleReason }
        @($descriptor.prerequisites | ForEach-Object { $_.id }) | Should -Be @($Prereq -split ',')
        $provider = @($descriptor.prerequisites | Where-Object { $_.id -ceq 'backup-provider' })[0]
        $provider.kind | Should -BeExactly 'customer-config'
        @($provider.values) | Should -Be @('azure-site-recovery')
        @($descriptor.prerequisites | ForEach-Object { $_.id }) | Should -Not -Contain 'target-group' -Because 'target-group is a core id that the provider evaluates for the group of the machine'
        @($descriptor.reasons) | Should -Be @($Reason -split ',')
        @($descriptor.egress).Count | Should -Be 0
        @($descriptor.retires).Count | Should -Be 0
        $descriptor.billing.model | Should -BeExactly 'episodic'
        $descriptor.billing.unit | Should -BeExactly 'vm-hour'
        @($descriptor.docs) | Should -Be @('S04', 'S05')
    }

    It 'lists every unavailable reason that the script emits and no reason that it never emits' {
        $emitted = @(Get-EmittedReason -Path $script:ProviderPathOf[$Id])
        $emitted.Count | Should -BeGreaterThan 8
        $registry = ConvertFrom-Json -InputObject ([System.IO.File]::ReadAllText((Join-Path $script:CatalogRoot 'canonical-registry.json'))) -AsHashtable -Depth 40
        $descriptor = Get-DescriptorOf -Id $Id
        $known = @($registry.unavailableReasons) + @($descriptor.prerequisites | ForEach-Object { $_.id }) + @($descriptor.reasons)
        @($emitted | Where-Object { $known -cnotcontains $_ }) | Should -BeNullOrEmpty -Because 'every reason is canonical, a prerequisite or listed in the descriptor'
        @($descriptor.reasons | Where-Object { $emitted -cnotcontains $_ }) | Should -BeNullOrEmpty -Because 'a reason that the script never emits is not listed'
        @($registry.unavailableReasons) | Should -Not -Contain 'rbac' -Because 'rbac is not canonical, so the descriptor lists it'
    }

    It 'states the bounds and the defaults that the script enforces: the schema and the script accept and refuse the same options (<Option> <Value>)' -ForEach @(
        @{ Option = 'timeoutMinutes'; Value = 1; Good = $true }
        @{ Option = 'timeoutMinutes'; Value = 240; Good = $true }
        @{ Option = 'timeoutMinutes'; Value = 0; Good = $false }
        @{ Option = 'timeoutMinutes'; Value = 241; Good = $false }
        @{ Option = 'pollSeconds'; Value = 5; Good = $true }
        @{ Option = 'pollSeconds'; Value = 300; Good = $true }
        @{ Option = 'pollSeconds'; Value = 4; Good = $false }
        @{ Option = 'pollSeconds'; Value = 301; Good = $false }
        @{ Option = 'holdMinutes'; Value = 1; Good = $true }
        @{ Option = 'holdMinutes'; Value = 480; Good = $true }
        @{ Option = 'holdMinutes'; Value = 0; Good = $false }
        @{ Option = 'holdMinutes'; Value = 481; Good = $false }
        @{ Option = 'maxItems'; Value = 1; Good = $true }
        @{ Option = 'maxItems'; Value = 6; Good = $true }
        @{ Option = 'maxItems'; Value = 0; Good = $false }
        @{ Option = 'maxItems'; Value = 7; Good = $false }
        @{ Option = 'cleanupMode'; Value = 'immediate'; Good = $false }
        @{ Option = 'sourceTypes'; Value = @('a2a'); Good = $false }
        @{ Option = 'twinRole'; Value = @{ principalId = '00000000-0000-0000-0000-000000000005'; roleDefinition = 'role-id' }; Good = $false }
        @{ Option = 'sourceCloud'; Value = 'gcp'; Good = $true }
        @{ Option = 'sourceCloud'; Value = 'azure-stack'; Good = $false }
        @{ Option = 'recoveryPointOption'; Value = 'latest-app-consistent'; Good = $true }
        @{ Option = 'recoveryPointOption'; Value = 'custom'; Good = $false }
    ) {
        $descriptor = Get-DescriptorOf -Id $Id
        $options = @{ vaultId = $script:Vault }
        $options[$Option] = $Value
        $context = New-TfContext -ArtifactsDir (Join-Path $TestDrive 'descriptor-bounds')
        $schemaVerdict = [bool](Test-Json -Json (ConvertTo-Json -InputObject $options -Depth 10 -Compress) -Schema (ConvertTo-Json -InputObject $descriptor.options.schema -Depth 40) -ErrorAction SilentlyContinue)
        $scriptVerdict = @((& $script:ProviderPathOf[$Id] -Context $context -Options $options -Preflight).checks | Where-Object { $_.id -ceq 'options' }).Count -eq 0
        $schemaVerdict | Should -Be $Good -Because 'the schema of the descriptor'
        $scriptVerdict | Should -Be $Good -Because 'the script'
    }

    It 'carries its defaults and requires the vault only' {
        $descriptor = Get-DescriptorOf -Id $Id
        $defaults = $descriptor.options.defaults
        $defaults.recoveryPointOption | Should -BeExactly $Point
        $defaults.sourceCloud | Should -BeExactly $Cloud
        $defaults.timeoutMinutes | Should -Be 60
        $defaults.pollSeconds | Should -Be 30
        $defaults.holdMinutes | Should -Be 120
        $defaults.maxItems | Should -Be 5
        $descriptor.options.schema.required | Should -Be @('vaultId')
    }

    It 'holds the words of the recorded manifest that its pre-flight repeats: the evidence table of the script equals what the recorded manifest of the live reads says' {
        if (Skip-WhenNoRecording -Path $script:ManifestPath) { return }
        $tree = [System.Management.Automation.Language.Parser]::ParseFile($script:ProviderPathOf[$Id], [ref]$null, [ref]$null)
        $assignment = @($tree.FindAll({ param($n) $n -is [System.Management.Automation.Language.AssignmentStatementAst] -and $n.Left.Extent.Text -ceq '$manifestEvidence' }, $true))
        $assignment.Count | Should -Be 1
        $table = @($assignment[0].Right.FindAll({ param($n) $n -is [System.Management.Automation.Language.HashtableAst] }, $true))[0]
        $held = @{}
        foreach ($pair in $table.KeyValuePairs) { $held[$pair.Item1.Value] = $pair.Item2.Extent.Text.Trim("'") }
        $expected = $(if ($Id -ceq 'azure-local-asr') { @{ azureLocalGa = $script:Manifest.learn.azureLocalGa.value; azureLocalProviderType = $script:Manifest.learn.azureLocalProviderType.value } } else { @{ migrateTestMigrationObject = $script:Manifest.learn.migrateTestMigrationObject.value } })
        @($held.Keys | Sort-Object) | Should -Be @($expected.Keys | Sort-Object)
        foreach ($key in $expected.Keys) { $held[$key] | Should -BeExactly $expected[$key] -Because "the manifest says $key is $($expected[$key])" }
    }

    It 'is one row of the catalog README for the stage restore, with the maturity of the descriptor' {
        $readme = [System.IO.File]::ReadAllText((Join-Path $script:CatalogRoot 'README.md'))
        if ($readme -notmatch '(?m)^\| restore \|') {
            Set-ItResult -Skipped -Because 'the catalog README of this repository has no table of the stage modules'
            return
        }
        $readme | Should -Match ('(?m)^\| restore \| ' + [regex]::Escape($Id) + ' \| restore-provider \| preview \| replication-restore \|\r?$')
    }
}

Describe 'the maturity lives in the descriptor only' {
    It 'refuses a provider result that carries a maturity member, and converts a result that does not into a stage result with no maturity of its own (the stage-module framework copies none)' {
        $minimal = [pscustomobject]@{
            provider       = [pscustomobject]@{ id = 'azure-local-asr'; version = '1.0.0'; kind = 'native' }
            recoveryPoint  = $null
            requestedAt    = $null
            jobStartedAt   = $null
            jobCompletedAt = $null
            dataReadyAt    = $null
            restoredRefs   = @()
            cleanupRefs    = @()
            preflight      = [pscustomobject]@{ checks = @([pscustomobject]@{ id = 'provider-type-unconfirmed'; state = 'unavailable'; reason = 'item-kind-unconfirmed' }) }
            cost           = [pscustomobject]@{}
        }
        @(Get-C203Problem -Result $minimal) | Should -BeNullOrEmpty
        $converted = ConvertTo-RestoreModuleResult -Result $minimal -Mode 'advisory' -Required $false
        $converted.module.id | Should -BeExactly 'azure-local-asr'
        $converted.module.class | Should -BeExactly 'restore-provider'
        $converted.module.PSObject.Properties['maturity'] | Should -BeNullOrEmpty -Because 'the restore-provider-result contract has no maturity member, and the conversion of the stage-module framework copies none: the descriptor is the one place'
        $converted.coverage.state | Should -BeExactly 'unavailable'
        $converted.coverage.reason | Should -BeExactly 'provider-type-unconfirmed'
        $withMaturity = $minimal.PSObject.Copy()
        $withMaturity | Add-Member -NotePropertyName maturity -NotePropertyValue 'preview'
        @(Get-C203Problem -Result $withMaturity) | Should -Not -BeNullOrEmpty
        $thrown = Get-Thrown { ConvertTo-RestoreModuleResult -Result $withMaturity -Mode 'advisory' -Required $false }
        $thrown.FullyQualifiedErrorId | Should -BeExactly 'RestoreProviderResultInvalid'
        $thrown.Exception.Message | Should -Match 'restore-provider-result\.schema\.json'
    }

    It 'never lets a provider script set a maturity member of the result' {
        foreach ($path in @($script:LocalPath, $script:MigrationPath)) {
            $tree = [System.Management.Automation.Language.Parser]::ParseFile($path, [ref]$null, [ref]$null)
            $keys = @($tree.FindAll({ param($n) $n -is [System.Management.Automation.Language.HashtableAst] }, $true) | ForEach-Object { $_.KeyValuePairs } | ForEach-Object { $_.Item1.Extent.Text.Trim("'", '"') })
            $keys | Should -Not -Contain 'maturity' -Because (Split-Path -Leaf $path)
        }
    }
}

Describe 'the provider azure-local-asr' {
    BeforeAll {
        function Get-LocalOption {
            [OutputType([hashtable])]
            param()
            @{ vaultId = $script:Vault }
        }

        function Invoke-Local {
            param([hashtable]$Option)
            if ($null -eq $Option) { $Option = Get-LocalOption }
            & $script:LocalPath -Context $script:Context -Options $Option
        }

        function Set-LocalDetail {
            # Changes one member of the provider-specific details of the (first) item of a world.
            [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'A helper of a test.')]
            param([Parameter(Mandatory)][pscustomobject]$World, [Parameter(Mandatory)][string]$Name, [AllowNull()][object]$Value)
            $item = @($World.State.Items.Values)[0]
            $item.properties.providerSpecificDetails[$Name] = $Value
        }

        function Set-LocalJob {
            # Makes the job that the next start of the world gives (job, then job2) answer with one of the documented bodies of jobs.json of the test failover fixtures.
            [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'A helper of a test.')]
            param([Parameter(Mandatory)][pscustomobject]$World, [Parameter(Mandatory)][string]$Name, [string]$Job = 'job')
            $World.State.Jobs[(Get-AsrTestId -Kind $Job)] = $World.State.Jobs[$Name]
        }

        function Set-LocalIncomplete {
            # One of the ways in which a call does not complete, set up in a world.
            [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'A helper of a test.')]
            param([Parameter(Mandatory)][pscustomobject]$World, [Parameter(Mandatory)][string]$Case)
            switch ($Case) {
                'start-refused' { Add-TfFault -World $World -Method 'POST' -Pattern '/testFailover\z' -Status 403 }
                'start-conflict' { Add-TfFault -World $World -Method 'POST' -Pattern '/testFailover\z' -Status 409 }
                'start-lost' { Add-TfFault -World $World -Method 'POST' -Pattern '/testFailover\z' -Status $null }
                'start-unseen' { $World.State.OnStart = { param($W, $Call, $ItemId) $null = $Call; $W.State.Items[$ItemId] } }
                'job-failed' { Set-LocalJob -World $World -Name 'failed' }
                'job-other' { Set-LocalJob -World $World -Name 'other' }
                'job-suspended-other' {
                    $body = ConvertFrom-Json -InputObject (ConvertTo-Json -InputObject $World.State.Jobs['suspended'] -Depth 30) -AsHashtable -Depth 30
                    $body.properties.stateDescription = 'WaitingForSomethingElse'
                    $World.State.Jobs[(Get-AsrTestId -Kind 'job')] = $body
                }
                'job-never-ends' { Set-LocalJob -World $World -Name 'inProgress' }
                default { throw "unknown case $Case" }
            }
        }

        function Get-LocalStartCall {
            param([Parameter(Mandatory)][pscustomobject]$World)
            @($World.Calls | Where-Object { $_.Method -ceq 'POST' -and $_.Path -match '/testFailover\z' })
        }
    }

    BeforeEach {
        $script:Clock = New-AsrFakeClock -Start ([datetime]::new(2026, 11, 10, 9, 0, 0, [System.DateTimeKind]::Utc))
        $script:Context = New-TfContext -ArtifactsDir (Join-Path $TestDrive ('artifacts-' + [guid]::NewGuid().ToString('N')))
        $script:World = New-TfWorld -Clock $script:Clock -Context $script:Context
        # The one item of the world is the Azure Local item of this module (the instance type is a placeholder that no table of the client knows).
        $script:World.State.Items.Clear()
        $azure = Get-OmFixture -Name 'azure-local-item'
        $script:World.State.Items[[string]$azure.body.id] = $azure.body
        Install-TfWorld -World $script:World
        Install-TfClock -Clock $script:Clock
        $script:Seen = [System.Collections.Generic.List[string]]::new()
        Mock -CommandName Test-RestorePreflight -MockWith { throw 'Test-RestorePreflight was called with no mock for this case' }
        Mock -CommandName Test-RestorePreflight -MockWith {
            param($Context, $Checks)
            $null = $Context
            [pscustomobject]@{ checks = @($Checks | ForEach-Object { [pscustomobject]@{ id = $(if ($_ -is [string]) { $_ } else { [string]$_['Id'] }); state = 'pass'; reason = $null } }) }
        }
    }

    Context 'the parameters and the options' {
        It 'takes Context, Options and a switch Preflight, as every module script does' {
            $tree = [System.Management.Automation.Language.Parser]::ParseFile($script:LocalPath, [ref]$null, [ref]$null)
            $names = @($tree.ParamBlock.Parameters | ForEach-Object { $_.Name.VariablePath.UserPath })
            $names | Should -Be @('Context', 'Options', 'Preflight')
            @($tree.ParamBlock.Parameters | Where-Object { $_.Name.VariablePath.UserPath -ceq 'Preflight' })[0].StaticType | Should -Be ([switch])
        }

        It 'accepts the smallest set: only vaultId' {
            $answer = & $script:LocalPath -Context $script:Context -Options (Get-LocalOption) -Preflight
            @($answer.checks | Where-Object { $_.id -ceq 'options' }) | Should -BeNullOrEmpty
        }

        It 'refuses <Name> before any Azure call, with the check options in the pre-flight and an ArgumentException in the run' -ForEach $script:CommonBadOption {
            $options = Get-LocalOption
            & $Change $options
            $answer = & $script:LocalPath -Context $script:Context -Options $options -Preflight
            @($answer.checks).Count | Should -Be 1
            $answer.checks[0].id | Should -BeExactly 'options'
            $answer.checks[0].state | Should -BeExactly 'unavailable'
            $answer.checks[0].reason | Should -BeExactly 'invalid-option'
            { & $script:LocalPath -Context $script:Context -Options $options } | Should -Throw -ExceptionType ([System.ArgumentException])
            $script:World.Calls.Count | Should -Be 0 -Because 'no call is sent for an option that is wrong'
            Should -Invoke -CommandName Test-RestorePreflight -Times 0 -Exactly
        }

        It 'accepts <Option> at both of its bounds and refuses one beyond each' -ForEach $script:BoundCase {
            foreach ($value in @($Low, $High)) {
                $options = Get-LocalOption
                $options[$Option] = $value
                $answer = & $script:LocalPath -Context $script:Context -Options $options -Preflight
                @($answer.checks | Where-Object { $_.id -ceq 'options' }) | Should -BeNullOrEmpty -Because "$Option $value is inside its bounds"
            }
            foreach ($value in @($Below, $Above)) {
                $options = Get-LocalOption
                $options[$Option] = $value
                $answer = & $script:LocalPath -Context $script:Context -Options $options -Preflight
                @(Get-Check -Answer $answer -Id 'options').Count | Should -Be 1 -Because "$Option $value is outside its bounds"
            }
        }

        It 'accepts a long that fits (a JSON integer is an Int64) and refuses a number that is no integer' {
            $options = Get-LocalOption
            $options['timeoutMinutes'] = [long]60
            @((& $script:LocalPath -Context $script:Context -Options $options -Preflight).checks | Where-Object { $_.id -ceq 'options' }) | Should -BeNullOrEmpty
            $options['timeoutMinutes'] = 60.5
            (& $script:LocalPath -Context $script:Context -Options $options -Preflight).checks[0].id | Should -BeExactly 'options'
        }
    }

    Context 'while the provider type of an Azure Local item is unconfirmed (the real client: no shim)' {
        It 'is read by the real client as the kind other: no instance type that the client knows is azure-local, and the provider type is unknown' {
            if ($null -ne $script:Manifest) { $script:Manifest.learn.azureLocalProviderType.value | Should -BeExactly 'unknown' }
            foreach ($type in @('AzureLocalPlaceholder', 'A2A', 'InMageRcm', 'HyperVReplicaAzure', 'InMageAzureV2', 'VMwareCbt', 'AzStackHCI', 'AzureLocal', '')) {
                $item = ConvertFrom-Json -InputObject (ConvertTo-Json -InputObject @($script:World.State.Items.Values)[0] -Depth 30) -Depth 30
                $item.properties.providerSpecificDetails.instanceType = $type
                (ConvertTo-AsrItemSummary -Item $item).Kind | Should -Not -BeExactly 'azure-local' -Because "the type '$type' must not read as azure-local while the provider type is unknown"
            }
            (ConvertTo-AsrItemSummary -Item @($script:World.State.Items.Values)[0]).Kind | Should -BeExactly 'other'
        }

        It 'answers provider-type-unconfirmed first, with the words of the manifest about general availability, and sends reads only' {
            $answer = & $script:LocalPath -Context $script:Context -Options (Get-LocalOption) -Preflight
            $first = Get-FirstUnavailable -Answer $answer
            $first.id | Should -BeExactly 'provider-type-unconfirmed'
            $first.reason | Should -Match 'Azure Local general availability'
            $first.reason | Should -Match 'one Learn page says' -Because 'the manifest says ga (learn.azureLocalGa) where one Learn page says preview'
            $first.reason | Should -Match 'provider type of an Azure Local item is unconfirmed'
            $first.reason | Should -Match 'no live run is recorded'
            @($answer.checks).Count | Should -Be 1
            @(Get-WriteCall -World $script:World) | Should -BeNullOrEmpty
            @($script:World.Calls | Where-Object { $_.Path -like '*ResourceGraph*' }) | Should -BeNullOrEmpty
            @($script:Context.Restore.CleanupRefs) | Should -BeNullOrEmpty
        }

        It 'returns an unavailable result with no ref, no lease, no start and no executor call, and the result validates against the restore-provider-result contract' {
            Mock -CommandName Invoke-RestoreCleanup -MockWith { throw 'the executor must not be called' }
            $result = Invoke-Local
            ($result.preflight.checks | Where-Object { $_.state -ceq 'unavailable' } | Select-Object -First 1).id | Should -BeExactly 'provider-type-unconfirmed'
            $result.provider.id | Should -BeExactly 'azure-local-asr'
            $result.recoveryPoint | Should -BeNullOrEmpty
            @($result.cleanupRefs) | Should -BeNullOrEmpty
            @($result.restoredRefs) | Should -BeNullOrEmpty
            @(Get-C203Problem -Result $result) | Should -BeNullOrEmpty
            @(Get-WriteCall -World $script:World) | Should -BeNullOrEmpty
            @(Get-ChildItem -LiteralPath $script:Context.ArtifactsDir -Filter 'asr-lease-*.json' -ErrorAction SilentlyContinue) | Should -BeNullOrEmpty
            Should -Invoke -CommandName Invoke-RestoreCleanup -Times 0 -Exactly
        }

        It 'answers provider-type-unconfirmed for an item that itemNames names, and replication-state for an item of a kind that the client knows' {
            $options = Get-LocalOption
            $options['itemNames'] = @('VM-APP-01')
            (Get-FirstUnavailable -Answer (& $script:LocalPath -Context $script:Context -Options $options -Preflight)).id | Should -BeExactly 'provider-type-unconfirmed'
            Set-LocalDetail -World $script:World -Name 'instanceType' -Value 'A2A'
            $first = Get-FirstUnavailable -Answer (& $script:LocalPath -Context $script:Context -Options $options -Preflight)
            $first.id | Should -BeExactly 'replication-state'
            $first.reason | Should -BeExactly 'kind-not-selected'
            $missing = Get-LocalOption
            $missing['itemNames'] = @('vm-missing')
            (Get-FirstUnavailable -Answer (& $script:LocalPath -Context $script:Context -Options $missing -Preflight)).reason | Should -BeExactly 'item-not-found'
        }

        It 'answers replication-state, not provider-type-unconfirmed, when the vault holds no item that the client leaves unconfirmed' {
            Set-LocalDetail -World $script:World -Name 'instanceType' -Value 'A2A'
            $first = Get-FirstUnavailable -Answer (& $script:LocalPath -Context $script:Context -Options (Get-LocalOption) -Preflight)
            $first.id | Should -BeExactly 'replication-state'
            $first.reason | Should -BeExactly 'no-matching-item'
            $script:World.State.Items.Clear()
            (Get-FirstUnavailable -Answer (& $script:LocalPath -Context $script:Context -Options (Get-LocalOption) -Preflight)).reason | Should -BeExactly 'no-matching-item'
        }

        It 'gives the sourceCloud <Cloud> the check dr-unsupported and sends no call' -ForEach @(@{ Cloud = 'aws' }, @{ Cloud = 'gcp' }) {
            $options = Get-LocalOption
            $options['sourceCloud'] = $Cloud
            $answer = & $script:LocalPath -Context $script:Context -Options $options -Preflight
            $answer.checks[0].id | Should -BeExactly 'dr-unsupported'
            $answer.checks[0].state | Should -BeExactly 'unavailable'
            $answer.checks[0].reason | Should -BeExactly 'source-cloud'
            $script:World.Calls.Count | Should -Be 0
        }

        It 'answers rbac for a vault that refuses the read, and replication-state for a vault that is missing or does not answer' -ForEach @(
            @{ Status = 403; Id = 'rbac' }
            @{ Status = 401; Id = 'rbac' }
            @{ Status = 404; Id = 'replication-state' }
            @{ Status = $null; Id = 'replication-state' }
        ) {
            Add-TfFault -World $script:World -Method 'GET' -Pattern '/replicationProtectedItems\z' -Status $Status
            $answer = & $script:LocalPath -Context $script:Context -Options (Get-LocalOption) -Preflight
            @($answer.checks).Count | Should -Be 1
            $answer.checks[0].id | Should -BeExactly $Id
            $answer.checks[0].state | Should -BeExactly 'unavailable'
        }

        It 'answers artifacts-dir when the context has no folder for the lease, and sends no call' {
            $script:Context.ArtifactsDir = ''
            $answer = & $script:LocalPath -Context $script:Context -Options (Get-LocalOption) -Preflight
            (Get-FirstUnavailable -Answer $answer).id | Should -BeExactly 'artifacts-dir'
            $script:World.Calls.Count | Should -Be 0
        }
    }

    Context 'with the two client functions that stand for the kind azure-local (mocked at the boundary of the provider)' {
        BeforeEach {
            Install-AzureLocalShim -Seen $script:Seen
            Set-LocalJob -World $script:World -Name 'suspended'
            Mock -CommandName Invoke-RestoreCleanup -MockWith { [pscustomobject]@{ removed = @(); failed = @(); skipped = @(); wouldRemove = @() } }
        }

        It 'sends reads only, writes no ref and passes for a healthy item, in the order of the checks, and the first check says what the manifest says about general availability' {
            $answer = & $script:LocalPath -Context $script:Context -Options (Get-LocalOption) -Preflight
            @($answer.checks | ForEach-Object { $_.id }) | Should -Be @('replication-state', 'recovery-point', 'stale-test-failover', 'target-group', 'network-isolation', 'target-vnet', 'region', 'role')
            @($answer.checks | Where-Object { $_.state -cne 'pass' }) | Should -BeNullOrEmpty
            foreach ($check in @($answer.checks)) { @($check.PSObject.Properties.Name) | Should -Be @('id', 'state', 'reason') }
            $answer.checks[0].reason | Should -Match 'Azure Local general availability: one Learn page says'
            @(Get-WriteCall -World $script:World) | Should -BeNullOrEmpty
            @($script:Context.Restore.CleanupRefs) | Should -BeNullOrEmpty
        }

        It 'answers item-limit and writes nothing when more items match than maxItems allows' {
            $second = Add-TfItem -World $script:World -Name 'vm-app-02'
            $null = $second
            $options = Get-LocalOption
            $options['maxItems'] = 1
            $first = Get-FirstUnavailable -Answer (& $script:LocalPath -Context $script:Context -Options $options -Preflight)
            $first.id | Should -BeExactly 'item-limit'
            @(Get-WriteCall -World $script:World) | Should -BeNullOrEmpty
            $options['maxItems'] = 2
            @((& $script:LocalPath -Context $script:Context -Options $options -Preflight).checks | Where-Object { $_.state -ceq 'unavailable' }) | Should -BeNullOrEmpty
        }

        It 'refuses <Name> as replication-state' -ForEach $script:LocalStateCase {
            $item = @($script:World.State.Items.Values)[0]
            if ($Detail.ContainsKey('Health')) { $item.properties.replicationHealth = $Detail.Health }
            if ($Detail.ContainsKey('Protection')) { $item.properties.protectionState = $Detail.Protection }
            (Get-FirstUnavailable -Answer (& $script:LocalPath -Context $script:Context -Options (Get-LocalOption) -Preflight)).id | Should -BeExactly 'replication-state'
        }

        It 'answers recovery-point when no point fits the option' {
            $script:World.State.Points = @()
            (Get-FirstUnavailable -Answer (& $script:LocalPath -Context $script:Context -Options (Get-LocalOption) -Preflight)).id | Should -BeExactly 'recovery-point'
        }

        It 'answers stale-test-failover for a pending test failover that this run did not start, and does not when the lease of this run names its job' {
            Set-TfPending -World $script:World -ItemId $script:ItemId -JobName (Get-AsrTestId -Kind 'job2')
            (Get-FirstUnavailable -Answer (& $script:LocalPath -Context $script:Context -Options (Get-LocalOption) -Preflight)).id | Should -BeExactly 'stale-test-failover'
            @(Get-WriteCall -World $script:World) | Should -BeNullOrEmpty
            $now = $script:Clock.Now
            $null = Write-AsrLease -Context $script:Context -ItemId $script:ItemId -StartRequestedUtc $now -ExpiresUtc $now.AddMinutes(120) -JobName (Get-AsrTestId -Kind 'job2')
            @((& $script:LocalPath -Context $script:Context -Options (Get-LocalOption) -Preflight).checks | Where-Object { $_.state -ceq 'unavailable' }) | Should -BeNullOrEmpty
            $null = Write-AsrLease -Context $script:Context -ItemId $script:ItemId -StartRequestedUtc $now -ExpiresUtc $now.AddMinutes(120) -JobName (Get-AsrTestId -Kind 'job')
            (Get-FirstUnavailable -Answer (& $script:LocalPath -Context $script:Context -Options (Get-LocalOption) -Preflight)).id | Should -BeExactly 'stale-test-failover'
        }

        It 'passes target-group for the recovery group, names it in the reason and reads the group in the subscription of the item' {
            $answer = & $script:LocalPath -Context $script:Context -Options (Get-LocalOption) -Preflight
            $check = (Get-Check -Answer $answer -Id 'target-group')[0]
            $check.state | Should -BeExactly 'pass'
            $check.reason | Should -BeExactly 'recovery group rg-dr-test'
            $graph = @($script:World.Calls | Where-Object { $_.Path -like '*ResourceGraph*' -and ([string]$_.Body['query']) -match 'resourcegroups' })
            $graph.Count | Should -Be 1
            @($graph[0].Body['subscriptions']) | Should -Be @($script:Subscription)
            [string]$graph[0].Body['query'] | Should -Match "name =~ 'rg-dr-test'"
        }

        It 'answers unavailable(target-group) for <Name> and neither records a ref nor sends a write' -ForEach $script:LocalTargetGroupCase {
            $subscription = $(if ($Subscription.Length -gt 0) { $Subscription } else { $script:Subscription })
            Set-LocalDetail -World $script:World -Name 'recoveryAzureResourceGroupId' -Value "/subscriptions/$subscription/resourceGroups/$Group"
            $script:World.State.GraphGroup = $Graph
            $first = Get-FirstUnavailable -Answer (& $script:LocalPath -Context $script:Context -Options (Get-LocalOption) -Preflight)
            $first.id | Should -BeExactly 'target-group'
            $first.reason | Should -BeLike "$Rule*"
            $first.reason | Should -BeLike "*recovery group $Group*"
            $result = Invoke-Local
            ($result.preflight.checks | Where-Object { $_.state -ceq 'unavailable' } | Select-Object -First 1).id | Should -BeExactly 'target-group'
            @($result.cleanupRefs) | Should -BeNullOrEmpty
            @($script:Context.Restore.CleanupRefs) | Should -BeNullOrEmpty -Because 'Add-RestoreCleanupRef is never called for a group that is refused'
            @(Get-WriteCall -World $script:World) | Should -BeNullOrEmpty -Because 'the call set of a refused group holds reads only'
            Should -Invoke -CommandName Invoke-RestoreCleanup -Times 0 -Exactly
        }

        It 'answers unavailable(target-group) when the item names no recovery group, and when the group cannot be read' {
            Set-LocalDetail -World $script:World -Name 'recoveryAzureResourceGroupId' -Value $null
            (Get-FirstUnavailable -Answer (& $script:LocalPath -Context $script:Context -Options (Get-LocalOption) -Preflight)).id | Should -BeExactly 'target-group'
            Set-LocalDetail -World $script:World -Name 'recoveryAzureResourceGroupId' -Value ('/subscriptions/' + $script:Subscription + '/resourceGroups/rg-dr-test')
            $script:World.State.GraphGroup = $null
            $first = Get-FirstUnavailable -Answer (& $script:LocalPath -Context $script:Context -Options (Get-LocalOption) -Preflight)
            $first.id | Should -BeExactly 'target-group'
            $first.reason | Should -BeLike 'group-read-failed*'
        }

        It 'answers <Reason> for <Name>' -ForEach $script:LocalNetworkCase {
            $options = Get-LocalOption
            $twinGroup = '/subscriptions/' + $script:Subscription + '/resourceGroups/rg-twin-test/providers/Microsoft.Network/virtualNetworks/'
            switch ($Net) {
                'recovery' { $options['networkId'] = '/subscriptions/' + $script:Subscription + '/resourceGroups/rg-dr-test/providers/Microsoft.Network/virtualNetworks/vnet-dr-test' }
                'other-group' { $options['networkId'] = '/subscriptions/' + $script:Subscription + '/resourceGroups/rg-other/providers/Microsoft.Network/virtualNetworks/vnet-isolated-test' }
                'other-subscription' { $options['networkId'] = '/subscriptions/00000000-0000-0000-0000-000000000002/resourceGroups/rg-twin-test/providers/Microsoft.Network/virtualNetworks/vnet-isolated-test' }
                'none' { $script:Context.Twin.VnetId = $null }
                'twin-region' { $script:Context.Twin.Region = 'westeurope' }
                'second' { $options['networkId'] = $twinGroup + 'vnet-isolated-test'; $script:World.State.GraphNet = $(if ($GraphName -ceq 'refused') { $null } else { $GraphName }) }
            }
            $answer = & $script:LocalPath -Context $script:Context -Options $options -Preflight
            $check = (Get-Check -Answer $answer -Id 'network-isolation')[0]
            $check.state | Should -BeExactly 'unavailable'
            $check.reason | Should -BeExactly $Reason
            @(Get-WriteCall -World $script:World) | Should -BeNullOrEmpty
        }

        It 'accepts a second twin network that the graph places in the recovery region' {
            $options = Get-LocalOption
            $options['networkId'] = '/subscriptions/' + $script:Subscription + '/resourceGroups/rg-twin-test/providers/Microsoft.Network/virtualNetworks/vnet-isolated-test'
            (Get-Check -Answer (& $script:LocalPath -Context $script:Context -Options $options -Preflight) -Id 'network-isolation')[0].state | Should -BeExactly 'pass'
        }

        It 'returns a restore-provider-result result: the platform times, the point of the record, the machine in the recovery group, one ref of the kind asr-test-failover, the RPO, the cost and the advisory label' {
            $result = Invoke-Local
            @(Get-C203Problem -Result $result) | Should -BeNullOrEmpty
            $result.provider.id | Should -BeExactly 'azure-local-asr'
            $result.provider.kind | Should -BeExactly 'native'
            $result.recoveryPoint.tier | Should -BeExactly 'replica'
            $result.recoveryPoint.source | Should -BeExactly 'azure-site-recovery'
            $result.recoveryPoint.consistency | Should -BeExactly 'crash'
            $result.recoveryPoint.createdAt | Should -BeExactly '2026-11-10T08:55:00Z'
            $result.requestedAt | Should -BeExactly '2026-11-10T09:00:00Z'
            $result.jobStartedAt | Should -BeExactly '2026-11-10T09:00:20Z'
            $result.jobCompletedAt | Should -BeNullOrEmpty
            $result.dataReadyAt | Should -BeExactly '2026-11-10T09:00:00Z'
            @($result.restoredRefs).Count | Should -Be 1
            $machine = $result.restoredRefs[0]
            $machine.kind | Should -BeExactly 'vm'
            $machine.shape | Should -BeExactly 'vm-disk'
            $machine.resourceId | Should -BeExactly ('/subscriptions/' + $script:Subscription + '/resourceGroups/rg-dr-test/providers/Microsoft.Compute/virtualMachines/vm-app-01-test')
            @($machine.PSObject.Properties.Name) | Should -Not -Contain 'sourceVaultId' -Because 'the vault must not make the recovery group a protected group'
            @($result.cleanupRefs).Count | Should -Be 1
            @($result.cleanupRefs[0].PSObject.Properties.Name) | Should -Be @('kind', 'resourceId', 'createdByRunId', 'jobId')
            $result.cleanupRefs[0].kind | Should -BeExactly 'asr-test-failover' -Because 'the handler of asr-test-failover serves the kind, and this module adds none'
            $result.cleanupRefs[0].resourceId | Should -BeExactly $script:ItemId
            $result.cleanupRefs[0].createdByRunId | Should -BeExactly $script:Context.RunId
            $result.cleanupRefs[0].jobId | Should -BeExactly $script:JobName
            $result.cost.unit | Should -BeExactly 'vm-hour'
            $result.cost.meteredUnits | Should -Be 2
            @($result.measurements).Count | Should -Be 1
            $result.measurements[0].name | Should -BeExactly 'replication.rpo'
            $result.measurements[0].value | Should -Be 30
            $result.measurements[0].unit | Should -BeExactly 's'
            $result.measurements[0].source | Should -BeExactly 'platform'
            @($result.measurements | ForEach-Object { $_.name }) | Should -Not -Contain 'restore.requested'
            $result.PSObject.Properties['failure'] | Should -BeNullOrEmpty
            @($result.findings).Count | Should -Be 1
            $result.findings[0].id | Should -BeExactly 'azure-local-unconfirmed'
            $result.findings[0].severity | Should -BeExactly 'info'
            $result.findings[0].category | Should -BeExactly 'advisory'
            $result.findings[0].remediation | Should -Match 'one Learn page says'
            $result.findings[0].remediation | Should -Match 'no live run is recorded'
            $script:Seen | Should -Contain 'azure-local' -Because 'the start is asked for the kind of the item'
        }

        It 'does not call the cleanup executor and starts no cleanup on the success path: the driver removes the refs at the end of the drill' {
            $null = Invoke-Local
            Should -Invoke -CommandName Invoke-RestoreCleanup -Times 0 -Exactly
            @($script:World.Calls | Where-Object { $_.Path -like '*testFailoverCleanup*' }) | Should -BeNullOrEmpty
        }

        It 'records the ref before the start POST, the proof before the first poll, and the lease with no name before the POST and with the name before the first poll' {
            $null = Invoke-Local
            $post = @($script:World.Snapshots | Where-Object { $_.Method -ceq 'POST' })
            $post.Count | Should -Be 1
            @($post[0].Refs).Count | Should -Be 1
            $post[0].Refs[0].kind | Should -BeExactly 'asr-test-failover'
            @($post[0].Refs[0].PSObject.Properties.Name) | Should -Not -Contain 'jobId' -Because 'the job is not known before the start returns'
            @($post[0].Leases).Count | Should -Be 1
            (ConvertFrom-Json -InputObject $post[0].Leases[0]).jobName | Should -BeNullOrEmpty
            $firstRead = @($script:World.Snapshots | Where-Object { $_.Method -ceq 'GET' -and $_.Path -like '*/replicationJobs/*' })[0]
            $firstRead.Index | Should -BeGreaterThan $post[0].Index
            $firstRead.Refs[0].jobId | Should -BeExactly $script:JobName
            (ConvertFrom-Json -InputObject $firstRead.Leases[0]).jobName | Should -BeExactly $script:JobName
            @($script:Context.Restore.CleanupRefs).Count | Should -Be 1 -Because 'the provider never records a second ref for the item'
        }

        It 'sends no write but the start POST and the tags merge, and the tags carry the run and the end of the hold' {
            $null = Invoke-Local
            $writes = @(Get-WriteCall -World $script:World)
            $writes.Count | Should -Be 2
            $writes[0].Method | Should -BeExactly 'POST'
            $writes[0].Path | Should -BeLike '*/replicationProtectedItems/vm-app-01/testFailover'
            $writes[1].Method | Should -BeExactly 'PATCH'
            $writes[1].Path | Should -BeLike '*/resourceGroups/rg-dr-test/providers/Microsoft.Compute/virtualMachines/vm-app-01-test/providers/Microsoft.Resources/tags/default'
            $expected = Get-ForgeRunTag -RunId $script:Context.RunId -TtlMinutes 120 -Now $script:Clock.Start
            $writes[1].Body.operation | Should -BeExactly 'Merge'
            foreach ($key in $expected.Keys) { $writes[1].Body.properties.tags[$key] | Should -BeExactly $expected[$key] }
        }

        It 'returns the first result for a second call of the same run, with no second POST and no second ref' {
            $first = Invoke-Local
            $second = Invoke-Local
            @(Get-LocalStartCall -World $script:World).Count | Should -Be 1
            @($script:Context.Restore.CleanupRefs).Count | Should -Be 1
            (ConvertTo-Json -InputObject $second -Depth 20) | Should -BeExactly (ConvertTo-Json -InputObject $first -Depth 20)
        }

        It 'never fails the call for a tag merge that fails: the medium finding tag-failed carries the text about the drill-lifecycle group sweeper backstop, after the advisory label' {
            Add-TfFault -World $script:World -Method 'PATCH' -Pattern 'tags/default\z' -Status 403
            $result = Invoke-Local
            $result.PSObject.Properties['failure'] | Should -BeNullOrEmpty
            @($result.cleanupRefs).Count | Should -Be 1
            @($result.restoredRefs).Count | Should -Be 1
            @($result.findings | ForEach-Object { $_.id }) | Should -Be @('azure-local-unconfirmed', 'tag-failed')
            $found = $result.findings[1]
            $found.severity | Should -BeExactly 'medium'
            $found.category | Should -BeExactly 'configuration'
            $found.resourceRef | Should -BeExactly $result.restoredRefs[0].resourceId
            $found.remediation | Should -Match 'the drill-lifecycle group sweeper backstop'
            @(Get-C203Problem -Result $result) | Should -BeNullOrEmpty
            Should -Invoke -CommandName Invoke-RestoreCleanup -Times 0 -Exactly
        }

        It 'sends the start for the point that the option names, and hands over what the job record says' -ForEach @(
            @{ Option = 'latest-app-consistent'; Sent = 'point-0002' }
            @{ Option = 'latest'; Sent = $null }
        ) {
            $options = Get-LocalOption
            $options['recoveryPointOption'] = $Option
            $result = Invoke-Local -Option $options
            $result.PSObject.Properties['failure'] | Should -BeNullOrEmpty
            $posted = (Get-LocalStartCall -World $script:World)[0].Body.properties.providerSpecificDetails.recoveryPointId
            if ($null -eq $Sent) { $posted | Should -BeNullOrEmpty -Because 'the latest point is a JSON null' } else { $posted | Should -BeLike "*/recoveryPoints/$Sent" }
            @(Get-C203Problem -Result $result) | Should -BeNullOrEmpty
        }

        It 'sends only calls that are rows of the restore list of callset.json' {
            $null = Invoke-Local
            $file = ConvertFrom-Json -InputObject ([System.IO.File]::ReadAllText((Join-Path $script:FixtureRoot 'callset.json')))
            $file.schemaVersion | Should -Be 1
            $rows = @(Get-OmCallSetText -Row $file.restore)
            $recorded = @(Get-OmCallSetText -Call $script:World.Calls)
            $recorded.Count | Should -BeGreaterThan 5
            @($recorded | Where-Object { $rows -cnotcontains $_ }) | Should -BeNullOrEmpty -Because 'every call is a row of the call set'
        }

        It 'cleans up once in finally with the explicit budget, keeps the ref and answers <Reason> for <Name>' -ForEach $script:IncompleteCase {
            Set-LocalIncomplete -World $script:World -Case $Case
            $options = Get-LocalOption
            $options['timeoutMinutes'] = 1
            $result = Invoke-Local -Option $options
            $result.failure.reason | Should -BeExactly $Reason
            $result.failure.detail | Should -Not -BeNullOrEmpty
            $result.failure.detail | Should -Not -Match 'vm-app' -Because 'an item is named by its place, never by its name'
            @($result.cleanupRefs).Count | Should -Be 1
            $result.cleanupRefs[0].resourceId | Should -BeExactly $script:ItemId
            @($result.restoredRefs) | Should -BeNullOrEmpty
            $result.recoveryPoint | Should -BeNullOrEmpty
            @(Get-C203Problem -Result $result) | Should -BeNullOrEmpty
            $budget = Get-AsrCleanupBudgetSeconds -RefCount 1
            Should -Invoke -CommandName Invoke-RestoreCleanup -Times 1 -Exactly
            Should -Invoke -CommandName Invoke-RestoreCleanup -Times 1 -Exactly -ParameterFilter { @($CleanupRefs).Count -eq 1 -and $BudgetSeconds -eq $budget }
            @($script:World.Calls | Where-Object { $_.Path -like '*testFailoverCleanup*' }) | Should -BeNullOrEmpty -Because 'the script never starts a cleanup: the executor and its handler do'
        }

        It 'tells the operator how to clean up by hand when the start is unconfirmed, and keeps no jobId on the ref' {
            Set-LocalIncomplete -World $script:World -Case 'start-lost'
            $result = Invoke-Local
            $result.failure.reason | Should -BeExactly 'start-unconfirmed'
            $result.failure.detail | Should -Match 'item 1 of 1'
            $result.failure.detail | Should -Match 'Cleanup test failover pending'
            $result.failure.detail | Should -Match 'stale-test-failover'
            @($result.cleanupRefs[0].PSObject.Properties.Name) | Should -Not -Contain 'jobId'
        }

        It 'never adopts a test failover that another operator started between the pre-flight and the lost response (the collision mutant)' {
            $script:World.State.OnStart = { param($W, $Call, $ItemId) $null = $Call; Set-TfPending -World $W -ItemId $ItemId -JobName (Get-AsrTestId -Kind 'job2'); throw (New-AsrWrapperError -Status $null) }
            $result = Invoke-Local
            $result.failure.reason | Should -BeExactly 'start-unconfirmed'
            @($result.cleanupRefs[0].PSObject.Properties.Name) | Should -Not -Contain 'jobId' -Because 'the pending job of the other operator is never adopted'
            @($script:Context.Restore.CleanupRefs[0].PSObject.Properties.Name) | Should -Not -Contain 'jobId'
            @($script:World.Calls | Where-Object { $_.Path -like '*testFailoverCleanup*' }) | Should -BeNullOrEmpty
            $script:World.State.Items[$script:ItemId].properties.currentScenario.jobId | Should -BeLike ('*/replicationJobs/' + (Get-AsrTestId -Kind 'job2')) -Because 'the other job is still pending'
        }

        It 'answers start-unconfirmed for a second call whose lease names no job, and sends no POST' {
            $now = $script:Clock.Now
            $null = Write-AsrLease -Context $script:Context -ItemId $script:ItemId -StartRequestedUtc $now -ExpiresUtc $now.AddMinutes(120)
            $result = Invoke-Local
            $result.failure.reason | Should -BeExactly 'start-unconfirmed'
            @(Get-LocalStartCall -World $script:World).Count | Should -Be 0
            Should -Invoke -CommandName Invoke-RestoreCleanup -Times 1 -Exactly
        }

        It 'names a ref that the executor reported failed in failure.detail, by its place, and keeps the original reason and every ref' {
            Set-LocalIncomplete -World $script:World -Case 'job-failed'
            Mock -CommandName Invoke-RestoreCleanup -MockWith {
                [pscustomobject]@{ removed = @(); failed = @([pscustomobject]@{ kind = 'asr-test-failover'; resourceId = (Get-AsrTestId -Kind 'item'); reason = 'not-proven'; detail = 'job-mismatch' }); skipped = @(); wouldRemove = @() }
            }
            $result = Invoke-Local
            $result.failure.reason | Should -BeExactly 'job-failed'
            $result.failure.detail | Should -Match 'could not remove item 1 of 1 \(not-proven\)'
            $result.failure.detail | Should -Not -Match 'vm-app'
            @($result.cleanupRefs).Count | Should -Be 1
        }

        It 'never throws out of finally when the executor itself fails, and keeps the original reason' {
            Set-LocalIncomplete -World $script:World -Case 'job-failed'
            Mock -CommandName Invoke-RestoreCleanup -MockWith { throw [System.ArgumentException]::new('the context cannot protect anything') }
            $result = Invoke-Local
            $result.failure.reason | Should -BeExactly 'job-failed'
            $result.failure.detail | Should -Match 'The cleanup call itself failed'
            @($result.cleanupRefs).Count | Should -Be 1
        }

        It 'lets an error that is not of the client go on up, after the cleanup of finally has run, and the error is not masked' {
            Mock -CommandName Start-AsrTestFailover -MockWith { throw [System.InvalidOperationException]::new('a bug of the caller') }
            $thrown = $null
            try { $null = Invoke-Local } catch { $thrown = $_ }
            $thrown.Exception | Should -BeOfType ([System.InvalidOperationException])
            $thrown.Exception.Message | Should -BeExactly 'a bug of the caller'
            Should -Invoke -CommandName Invoke-RestoreCleanup -Times 1 -Exactly
        }

        It 'answers start-failed with the typed error when the client knows no start for the kind (the real start takes the kind a2a only)' {
            Mock -CommandName Start-AsrTestFailover -MockWith { throw (New-AsrError -ErrorId 'Asr.KindUnsupported') }
            $result = Invoke-Local
            $result.failure.reason | Should -BeExactly 'start-failed'
            $result.failure.detail | Should -Match 'Asr\.KindUnsupported'
            Should -Invoke -CommandName Invoke-RestoreCleanup -Times 1 -Exactly
        }
    }

    Context 'the real cleanup executor over the refs of the provider (the handler of the kind asr-test-failover serves them)' {
        BeforeEach {
            Install-AzureLocalShim -Seen $script:Seen
            Set-LocalJob -World $script:World -Name 'suspended'
        }

        It 'removes the refs of a success result, as the end-of-drill finally of the driver passes them, with the handler of asr-test-failover, and skips them in a second call' {
            $result = Invoke-Local
            $result.PSObject.Properties['failure'] | Should -BeNullOrEmpty
            $script:World.Phase = 'cleanup'
            Set-TfCleanupBehavior -World $script:World -Mode 'completes'
            $first = Invoke-RestoreCleanup -CleanupRefs @($result.cleanupRefs) -Context $script:Context
            @($first.removed).Count | Should -Be 1
            $first.removed[0].kind | Should -BeExactly 'asr-test-failover'
            $first.removed[0].reason | Should -BeExactly 'cleaned'
            @($first.failed) | Should -BeNullOrEmpty
            $second = Invoke-RestoreCleanup -CleanupRefs @($result.cleanupRefs) -Context $script:Context
            @($second.skipped).Count | Should -Be 1
            @($second.removed) | Should -BeNullOrEmpty
            @($script:World.Calls | Where-Object { $_.Phase -ceq 'cleanup' -and $_.Method -ceq 'POST' -and $_.Path -like '*testFailoverCleanup' }).Count | Should -Be 1
        }

        It 'cleans up in the finally of the provider for a call that did not complete, and the refs of that result are then skipped' {
            Set-LocalJob -World $script:World -Name 'failed'
            Set-TfCleanupBehavior -World $script:World -Mode 'completes'
            $result = Invoke-Local
            $result.failure.reason | Should -BeExactly 'job-failed'
            @($script:World.Calls | Where-Object { $_.Method -ceq 'POST' -and $_.Path -like '*testFailoverCleanup' }).Count | Should -Be 1 -Because 'the finally of the provider removed the test failover through the executor'
            $driver = Invoke-RestoreCleanup -CleanupRefs @($result.cleanupRefs) -Context $script:Context
            @($driver.skipped).Count | Should -Be 1
            @($driver.removed) | Should -BeNullOrEmpty
            @($driver.failed) | Should -BeNullOrEmpty
        }
    }

    Context 'the structure of the script' {
        BeforeAll {
            $script:LocalTree = [System.Management.Automation.Language.Parser]::ParseFile($script:LocalPath, [ref]$null, [ref]$null)
            $script:LocalCommands = @($script:LocalTree.FindAll({ param($n) $n -is [System.Management.Automation.Language.CommandAst] }, $true))
        }

        It 'calls the cleanup executor once, in the finally of a try, and no other cleanup, delete or wrapper call' {
            $executor = @($script:LocalCommands | Where-Object { $_.GetCommandName() -ceq 'Invoke-RestoreCleanup' })
            $executor.Count | Should -Be 1
            $inFinally = $false
            for ($node = $executor[0].Parent; $null -ne $node; $node = $node.Parent) {
                if ($node -is [System.Management.Automation.Language.TryStatementAst] -and $null -ne $node.Finally -and $node.Finally.Extent.StartOffset -le $executor[0].Extent.StartOffset -and $node.Finally.Extent.EndOffset -ge $executor[0].Extent.EndOffset) { $inFinally = $true }
            }
            $inFinally | Should -BeTrue
            $forbidden = @($script:LocalCommands | ForEach-Object { $_.GetCommandName() } | Where-Object { $_ -match '\A(Remove-|Invoke-CleanupDelete|Start-AsrTestFailoverCleanup|Start-AsrTestMigrate|Invoke-AsrOrphanReconcile|Clear-|Stop-|Invoke-RestMethod|Invoke-WebRequest|az\z)' })
            $forbidden | Should -BeNullOrEmpty
        }

        It 'passes the budget of the executor from Get-AsrCleanupBudgetSeconds and never as a literal' {
            $executor = @($script:LocalCommands | Where-Object { $_.GetCommandName() -ceq 'Invoke-RestoreCleanup' })[0]
            $elements = @($executor.CommandElements)
            $at = -1
            for ($i = 0; $i -lt $elements.Count; $i++) { if ($elements[$i] -is [System.Management.Automation.Language.CommandParameterAst] -and $elements[$i].ParameterName -ceq 'BudgetSeconds') { $at = $i } }
            $at | Should -BeGreaterThan 0
            $argument = $elements[$at + 1]
            $argument | Should -BeOfType ([System.Management.Automation.Language.ParenExpressionAst])
            @($argument.FindAll({ param($n) $n -is [System.Management.Automation.Language.CommandAst] -and $n.GetCommandName() -ceq 'Get-AsrCleanupBudgetSeconds' }, $true)).Count | Should -Be 1
            @($script:LocalTree.FindAll({ param($n) $n -is [System.Management.Automation.Language.ConstantExpressionAst] -and $n.Value -is [int] -and $n.Value -in @(600, 660, 1200, 3600) }, $true)) | Should -BeNullOrEmpty
        }

        It 'keeps Add-RestoreCleanupRef and Set-RestoreCleanupProof in the script, the ref before the start and the proof after it, and checks the groups before it reads the group' {
            $function = @($script:LocalTree.FindAll({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -ceq 'Invoke-ItemStart' }, $true))[0]
            $inside = @($function.FindAll({ param($n) $n -is [System.Management.Automation.Language.CommandAst] }, $true))
            $add = @($inside | Where-Object { $_.GetCommandName() -ceq 'Add-RestoreCleanupRef' })
            $start = @($inside | Where-Object { $_.GetCommandName() -ceq 'Start-AsrTestFailover' })
            $proof = @($inside | Where-Object { $_.GetCommandName() -ceq 'Set-RestoreCleanupProof' })
            $add.Count | Should -Be 1
            $start.Count | Should -Be 1
            $proof.Count | Should -BeGreaterThan 0
            $add[0].Extent.StartOffset | Should -BeLessThan $start[0].Extent.StartOffset
            $proof[-1].Extent.StartOffset | Should -BeGreaterThan $start[0].Extent.StartOffset
            $target = @($script:LocalTree.FindAll({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -ceq 'Test-TargetGroup' }, $true))[0]
            $targetCommands = @($target.FindAll({ param($n) $n -is [System.Management.Automation.Language.CommandAst] }, $true))
            @($targetCommands | Where-Object { $_.GetCommandName() -ceq 'Assert-NotSourceCellRg' })[0].Extent.StartOffset | Should -BeLessThan @($targetCommands | Where-Object { $_.GetCommandName() -ceq 'Invoke-ScanAzGraph' })[0].Extent.StartOffset
        }

        It 'holds no Site Recovery path, no write verb beyond the two calls, no complete-migration, commit, failover or reprotect call, no Write-Host and no empty catch' {
            $text = [System.IO.File]::ReadAllText($script:LocalPath)
            $text | Should -Not -Match 'replicationFabrics'
            $text | Should -Not -MatchExactly '\bDELETE\b'
            @($script:LocalCommands | Where-Object { $_.GetCommandName() -ceq 'Write-Host' }) | Should -BeNullOrEmpty
            $words = @($script:LocalTree.FindAll({ param($n) $n -is [System.Management.Automation.Language.StringConstantExpressionAst] }, $true) | ForEach-Object { $_.Value })
            @($words | Where-Object { $_ -match '(?i)\A/?(migrate|completeMigration|commit|plannedFailover|unplannedFailover|reprotect|switchProtection|failover)\z' }) | Should -BeNullOrEmpty
            @($script:LocalCommands | Where-Object { $_.GetCommandName() -match '(?i)-Asr(Complete|Commit|Reprotect|Failback|Switch|Planned|Unplanned)' -or $_.GetCommandName() -ceq 'Start-AsrMigrate' }) | Should -BeNullOrEmpty
            @($script:LocalTree.FindAll({ param($n) $n -is [System.Management.Automation.Language.CatchClauseAst] -and @($n.Body.Statements).Count -eq 0 }, $true)) | Should -BeNullOrEmpty
        }
    }
}

Describe 'the provider migrate-test-migration' {
    BeforeAll {
        function Get-MigrationOption {
            [OutputType([hashtable])]
            param()
            @{ vaultId = $script:Vault }
        }

        function Invoke-Migration {
            param([hashtable]$Option)
            if ($null -eq $Option) { $Option = Get-MigrationOption }
            & $script:MigrationPath -Context $script:Context -Options $Option
        }

        function Set-MigrationDetail {
            # Changes one member of the provider-specific details of the (first) migration item of a world.
            [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'A helper of a test.')]
            param([Parameter(Mandatory)][pscustomobject]$World, [Parameter(Mandatory)][string]$Name, [AllowNull()][object]$Value)
            $item = @($World.State.Items.Values)[0]
            $item.properties.providerSpecificDetails[$Name] = $Value
        }

        function Set-MigrationJob {
            # Makes the job that the next start of the world gives (job, then job2) answer with one of the documented bodies of migration-jobs.json.
            [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'A helper of a test.')]
            param([Parameter(Mandatory)][pscustomobject]$World, [Parameter(Mandatory)][string]$Name, [string]$Job = 'job')
            $World.State.Jobs[(Get-AsrTestId -Kind $Job)] = $World.State.Jobs[$Name]
        }

        function Set-MigrationTarget {
            # The target group and region that the shim adds to the summary of one item.
            [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'A helper of a test.')]
            param([Parameter(Mandatory)][pscustomobject]$World, [Parameter(Mandatory)][string]$ItemId, [AllowEmptyString()][string]$Group, [AllowEmptyString()][string]$Region)
            $World.State.Target[$ItemId.ToLowerInvariant()] = @{ Group = $Group; Region = $Region }
        }

        function Set-MigrationIncomplete {
            # One of the ways in which a call does not complete, set up in a world.
            [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'A helper of a test.')]
            param([Parameter(Mandatory)][pscustomobject]$World, [Parameter(Mandatory)][string]$Case)
            switch ($Case) {
                'start-refused' { Add-TfFault -World $World -Method 'POST' -Pattern '/testMigrate\z' -Status 403 }
                'start-conflict' { Add-TfFault -World $World -Method 'POST' -Pattern '/testMigrate\z' -Status 409 }
                'start-lost' { Add-TfFault -World $World -Method 'POST' -Pattern '/testMigrate\z' -Status $null }
                'start-unseen' { $World.State.OnStart = { param($W, $Call, $ItemId) $null = $Call; $W.State.Items[$ItemId] } }
                'job-failed' { Set-MigrationJob -World $World -Name 'failed' }
                'job-other' { Set-MigrationJob -World $World -Name 'other' }
                'job-suspended-other' { Set-MigrationJob -World $World -Name 'suspended' }
                'job-never-ends' { Set-MigrationJob -World $World -Name 'inProgress' }
                default { throw "unknown case $Case" }
            }
        }

        function Get-MigrationStartCall {
            param([Parameter(Mandatory)][pscustomobject]$World)
            @($World.Calls | Where-Object { $_.Method -ceq 'POST' -and $_.Path -match '/testMigrate\z' })
        }

        function Get-TwinNetwork {
            '/subscriptions/' + $script:Subscription + '/resourceGroups/rg-twin-test/providers/Microsoft.Network/virtualNetworks/vnet-isolated-test'
        }
    }

    BeforeEach {
        $script:Clock = New-AsrFakeClock -Start ([datetime]::new(2026, 11, 10, 9, 0, 0, [System.DateTimeKind]::Utc))
        $script:Context = New-TfContext -ArtifactsDir (Join-Path $TestDrive ('artifacts-' + [guid]::NewGuid().ToString('N')))
        $script:World = New-OmWorld -Clock $script:Clock -Context $script:Context
        Install-OmWorld -World $script:World
        Install-TfClock -Clock $script:Clock
        Mock -CommandName Test-RestorePreflight -MockWith { throw 'Test-RestorePreflight was called with no mock for this case' }
        Mock -CommandName Test-RestorePreflight -MockWith {
            param($Context, $Checks)
            $null = $Context
            [pscustomobject]@{ checks = @($Checks | ForEach-Object { [pscustomobject]@{ id = $(if ($_ -is [string]) { $_ } else { [string]$_['Id'] }); state = 'pass'; reason = $null } }) }
        }
    }

    Context 'the parameters and the options' {
        It 'takes Context, Options and a switch Preflight, as every module script does' {
            $tree = [System.Management.Automation.Language.Parser]::ParseFile($script:MigrationPath, [ref]$null, [ref]$null)
            $names = @($tree.ParamBlock.Parameters | ForEach-Object { $_.Name.VariablePath.UserPath })
            $names | Should -Be @('Context', 'Options', 'Preflight')
            @($tree.ParamBlock.Parameters | Where-Object { $_.Name.VariablePath.UserPath -ceq 'Preflight' })[0].StaticType | Should -Be ([switch])
        }

        It 'accepts the smallest set: only vaultId' {
            $answer = & $script:MigrationPath -Context $script:Context -Options (Get-MigrationOption) -Preflight
            @($answer.checks | Where-Object { $_.id -ceq 'options' }) | Should -BeNullOrEmpty
        }

        It 'refuses <Name> before any Azure call, with the check options in the pre-flight and an ArgumentException in the run' -ForEach (@($script:CommonBadOption) + @(@{ Name = 'a recoveryPointOption of the main provider (latest-processed): a test migration needs a point and has no processed one'; Change = { param($o) $o['recoveryPointOption'] = 'latest-processed' } })) {
            $options = Get-MigrationOption
            & $Change $options
            $answer = & $script:MigrationPath -Context $script:Context -Options $options -Preflight
            @($answer.checks).Count | Should -Be 1
            $answer.checks[0].id | Should -BeExactly 'options'
            $answer.checks[0].state | Should -BeExactly 'unavailable'
            $answer.checks[0].reason | Should -BeExactly 'invalid-option'
            { & $script:MigrationPath -Context $script:Context -Options $options } | Should -Throw -ExceptionType ([System.ArgumentException])
            $script:World.Calls.Count | Should -Be 0 -Because 'no call is sent for an option that is wrong'
            Should -Invoke -CommandName Test-RestorePreflight -Times 0 -Exactly
        }

        It 'accepts <Option> at both of its bounds and refuses one beyond each' -ForEach $script:BoundCase {
            foreach ($value in @($Low, $High)) {
                $options = Get-MigrationOption
                $options[$Option] = $value
                @((& $script:MigrationPath -Context $script:Context -Options $options -Preflight).checks | Where-Object { $_.id -ceq 'options' }) | Should -BeNullOrEmpty -Because "$Option $value is inside its bounds"
            }
            foreach ($value in @($Below, $Above)) {
                $options = Get-MigrationOption
                $options[$Option] = $value
                @(Get-Check -Answer (& $script:MigrationPath -Context $script:Context -Options $options -Preflight) -Id 'options').Count | Should -Be 1 -Because "$Option $value is outside its bounds"
            }
        }

        It 'reads the migration items of the vault by default: the default sourceCloud is on-premises' {
            $null = & $script:MigrationPath -Context $script:Context -Options (Get-MigrationOption) -Preflight
            @($script:World.Calls | Where-Object { $_.Path -like '*/replicationMigrationItems' }).Count | Should -Be 1
        }
    }

    Context 'the unconfirmed paths, the vault and the items (the real client: no shim)' {
        It 'answers not-applicable for the sourceCloud azure and sends no call: the Azure-to-Azure rehearsal is the job of the main provider' {
            $options = Get-MigrationOption
            $options['sourceCloud'] = 'azure'
            $answer = & $script:MigrationPath -Context $script:Context -Options $options -Preflight
            @($answer.checks).Count | Should -Be 1
            $answer.checks[0].id | Should -BeExactly 'not-applicable'
            $answer.checks[0].state | Should -BeExactly 'unavailable'
            $answer.checks[0].reason | Should -Match 'asr-test-failover'
            $script:World.Calls.Count | Should -Be 0
            $result = Invoke-Migration -Option $options
            @($result.cleanupRefs) | Should -BeNullOrEmpty
            @(Get-C203Problem -Result $result) | Should -BeNullOrEmpty
        }

        It 'answers migration-path-unconfirmed for the sourceCloud <Cloud> (an agent-based source) and sends no call, with the words about the migration path' -ForEach @(@{ Cloud = 'aws' }, @{ Cloud = 'gcp' }) {
            $options = Get-MigrationOption
            $options['sourceCloud'] = $Cloud
            $answer = & $script:MigrationPath -Context $script:Context -Options $options -Preflight
            $answer.checks[0].id | Should -BeExactly 'migration-path-unconfirmed'
            $answer.checks[0].state | Should -BeExactly 'unavailable'
            $answer.checks[0].reason | Should -Match 'agent-based-path'
            $answer.checks[0].reason | Should -Match 'migration path'
            $answer.checks[0].reason | Should -Match 'not a disaster-recovery capability'
            $answer.checks[0].reason | Should -Match 'unconfirmed'
            $script:World.Calls.Count | Should -Be 0
        }

        It 'answers rbac for a vault that refuses the read, and migration-path for a vault that is missing or does not answer' -ForEach @(
            @{ Status = 403; Id = 'rbac' }
            @{ Status = 401; Id = 'rbac' }
            @{ Status = 404; Id = 'migration-path' }
            @{ Status = $null; Id = 'migration-path' }
        ) {
            Add-TfFault -World $script:World -Method 'GET' -Pattern '/replicationMigrationItems\z' -Status $Status
            $answer = & $script:MigrationPath -Context $script:Context -Options (Get-MigrationOption) -Preflight
            @($answer.checks).Count | Should -Be 1
            $answer.checks[0].id | Should -BeExactly $Id
            $answer.checks[0].state | Should -BeExactly 'unavailable'
        }

        It 'answers migration-path when the vault holds no migration item' {
            $script:World.State.Items.Clear()
            $first = Get-FirstUnavailable -Answer (& $script:MigrationPath -Context $script:Context -Options (Get-MigrationOption) -Preflight)
            $first.id | Should -BeExactly 'migration-path'
            $first.reason | Should -BeLike 'no-matching-item*'
            @(Get-WriteCall -World $script:World) | Should -BeNullOrEmpty
        }

        It 'answers migration-path-unconfirmed for an item that is not of the documented agentless shape, with no write, and leaves such an item out when a VMwareCbt item is in the vault' {
            Set-MigrationDetail -World $script:World -Name 'instanceType' -Value 'InMageRcm'
            $first = Get-FirstUnavailable -Answer (& $script:MigrationPath -Context $script:Context -Options (Get-MigrationOption) -Preflight)
            $first.id | Should -BeExactly 'migration-path-unconfirmed'
            $first.reason | Should -BeLike 'item-not-vmware-cbt*'
            $result = Invoke-Migration
            @($result.cleanupRefs) | Should -BeNullOrEmpty
            @(Get-WriteCall -World $script:World) | Should -BeNullOrEmpty
            $options = Get-MigrationOption
            $options['itemNames'] = @('vm-mig-01')
            (Get-FirstUnavailable -Answer (& $script:MigrationPath -Context $script:Context -Options $options -Preflight)).id | Should -BeExactly 'migration-path-unconfirmed'
            Set-MigrationDetail -World $script:World -Name 'instanceType' -Value 'VMwareCbt'
            $second = Add-OmItem -World $script:World -Name 'vm-mig-02'
            $script:World.State.Items[$second].properties.providerSpecificDetails['instanceType'] = 'InMageRcm'
            $answer = & $script:MigrationPath -Context $script:Context -Options (Get-MigrationOption) -Preflight
            (Get-Check -Answer $answer -Id 'migration-path')[0].state | Should -BeExactly 'pass'
            @($answer.checks | Where-Object { $_.id -ceq 'migration-path-unconfirmed' }) | Should -BeNullOrEmpty
            $options['itemNames'] = @('vm-mig-01', 'vm-mig-02')
            (Get-FirstUnavailable -Answer (& $script:MigrationPath -Context $script:Context -Options $options -Preflight)).id | Should -BeExactly 'migration-path-unconfirmed' -Because 'a named item that is not of the shape is never skipped'
        }

        It 'answers migration-path for an item that itemNames names and the vault does not hold, and picks a name without regard to letter case' {
            $options = Get-MigrationOption
            $options['itemNames'] = @('vm-missing')
            $first = Get-FirstUnavailable -Answer (& $script:MigrationPath -Context $script:Context -Options $options -Preflight)
            $first.id | Should -BeExactly 'migration-path'
            $first.reason | Should -BeLike 'item-not-found*'
            $options['itemNames'] = @('VM-MIG-01')
            (Get-Check -Answer (& $script:MigrationPath -Context $script:Context -Options $options -Preflight) -Id 'migration-path')[0].state | Should -BeExactly 'pass'
        }

        It 'answers item-limit and writes nothing when more items match than maxItems allows' {
            $null = Add-OmItem -World $script:World -Name 'vm-mig-02'
            $options = Get-MigrationOption
            $options['maxItems'] = 1
            (Get-FirstUnavailable -Answer (& $script:MigrationPath -Context $script:Context -Options $options -Preflight)).id | Should -BeExactly 'item-limit'
            @(Get-WriteCall -World $script:World) | Should -BeNullOrEmpty
            $options['maxItems'] = 2
            (Get-Check -Answer (& $script:MigrationPath -Context $script:Context -Options $options -Preflight) -Id 'migration-path')[0].state | Should -BeExactly 'pass'
        }

        It 'answers migration-path with test-migrate-not-allowed for an item that does not list the test migration' {
            $item = @($script:World.State.Items.Values)[0]
            $item.properties.allowedOperations = @('Migrate', 'DisableMigration')
            $first = Get-FirstUnavailable -Answer (& $script:MigrationPath -Context $script:Context -Options (Get-MigrationOption) -Preflight)
            $first.id | Should -BeExactly 'migration-path'
            $first.reason | Should -BeLike 'test-migrate-not-allowed*'
        }

        It 'says in the reason of the check migration-path that this is the migration path and no disaster-recovery capability, a rehearsal, with the REST object unconfirmed and no live run' {
            $answer = & $script:MigrationPath -Context $script:Context -Options (Get-MigrationOption) -Preflight
            $check = (Get-Check -Answer $answer -Id 'migration-path')[0]
            $check.state | Should -BeExactly 'pass'
            $check.reason | Should -Match 'Azure Migrate migration path'
            $check.reason | Should -Match 'not a disaster-recovery capability'
            $check.reason | Should -Match 'pre-migration rehearsal'
            $check.reason | Should -Match 'never a recurring drill'
            $check.reason | Should -Match 'no trend'
            if ($null -ne $script:Manifest) { $script:Manifest.learn.migrateTestMigrationObject.value | Should -BeExactly 'unconfirmed' }
            $check.reason | Should -Match 'REST object of the migration path is unconfirmed'
            $check.reason | Should -Match 'no live run is recorded'
        }

        It 'fails closed at target-group with group-unreadable while the client reads no target group of a migration item, after the checks that it can make, and sends reads only' {
            $answer = & $script:MigrationPath -Context $script:Context -Options (Get-MigrationOption) -Preflight
            @($answer.checks | ForEach-Object { $_.id }) | Should -Be @('migration-path', 'recovery-point', 'stale-test-migration', 'target-group', 'network-isolation', 'target-vnet', 'role') -Because 'the checks that follow the refused one are still made, and no region check is made for a region that the client does not read'
            $first = Get-FirstUnavailable -Answer $answer
            $first.id | Should -BeExactly 'target-group'
            $first.reason | Should -BeLike 'group-unreadable*'
            $result = Invoke-Migration
            @($result.cleanupRefs) | Should -BeNullOrEmpty
            @(Get-WriteCall -World $script:World) | Should -BeNullOrEmpty
            @($script:Context.Restore.CleanupRefs) | Should -BeNullOrEmpty
            (Get-AsrMigrationItem -Context $script:Context -VaultId $script:Vault -ItemId $script:MigrationItemId).PSObject.Properties.Name | Should -Not -Contain 'TargetResourceGroupId' -Because 'this test pins what the client lacks today: when it reads the group, this test and the shim are the places to change'
        }
    }

    Context 'with the two members that the client does not read yet (the shim of Get-AsrMigrationItem)' {
        BeforeEach {
            Install-OmTargetShim -World $script:World
            Set-MigrationJob -World $script:World -Name 'succeeded'
            Mock -CommandName Invoke-RestoreCleanup -MockWith { [pscustomobject]@{ removed = @(); failed = @(); skipped = @(); wouldRemove = @() } }
        }

        It 'sends reads only, writes no ref and passes for a healthy item, in the order of the checks' {
            $answer = & $script:MigrationPath -Context $script:Context -Options (Get-MigrationOption) -Preflight
            @($answer.checks | ForEach-Object { $_.id }) | Should -Be @('migration-path', 'recovery-point', 'stale-test-migration', 'target-group', 'network-isolation', 'target-vnet', 'region', 'role')
            @($answer.checks | Where-Object { $_.state -cne 'pass' }) | Should -BeNullOrEmpty
            foreach ($check in @($answer.checks)) { @($check.PSObject.Properties.Name) | Should -Be @('id', 'state', 'reason') }
            @(Get-WriteCall -World $script:World) | Should -BeNullOrEmpty
            @($script:Context.Restore.CleanupRefs) | Should -BeNullOrEmpty
        }

        It 'answers recovery-point when the item has no migration recovery point' {
            $script:World.State.Points = @()
            $first = Get-FirstUnavailable -Answer (& $script:MigrationPath -Context $script:Context -Options (Get-MigrationOption) -Preflight)
            $first.id | Should -BeExactly 'recovery-point'
            $first.reason | Should -BeExactly 'no-recovery-point'
        }

        It 'answers recovery-point for an app-consistent point that does not exist, and for a custom time before the oldest point' {
            $script:World.State.Points = @($script:World.State.Points | Where-Object { $_.properties.recoveryPointType -ceq 'CrashConsistent' })
            $options = Get-MigrationOption
            $options['recoveryPointOption'] = 'latest-app-consistent'
            (Get-FirstUnavailable -Answer (& $script:MigrationPath -Context $script:Context -Options $options -Preflight)).id | Should -BeExactly 'recovery-point'
            $options['recoveryPointOption'] = 'custom'
            $options['recoveryPointAt'] = '2026-11-10T08:00:00Z'
            (Get-FirstUnavailable -Answer (& $script:MigrationPath -Context $script:Context -Options $options -Preflight)).id | Should -BeExactly 'recovery-point'
            $options['recoveryPointAt'] = '2026-11-10T08:30:00Z'
            @((& $script:MigrationPath -Context $script:Context -Options $options -Preflight).checks | Where-Object { $_.state -ceq 'unavailable' }) | Should -BeNullOrEmpty
        }

        It 'answers recovery-point with read-failed when the points cannot be read' {
            Add-TfFault -World $script:World -Method 'GET' -Pattern '/migrationRecoveryPoints\z' -Status 500
            $first = Get-FirstUnavailable -Answer (& $script:MigrationPath -Context $script:Context -Options (Get-MigrationOption) -Preflight)
            $first.id | Should -BeExactly 'recovery-point'
            $first.reason | Should -BeExactly 'read-failed'
        }

        It 'answers stale-test-migration for a pending test migration that this run did not start, and names no ref' {
            Set-OmPending -World $script:World -ItemId $script:MigrationItemId -JobName (Get-AsrTestId -Kind 'job2')
            $first = Get-FirstUnavailable -Answer (& $script:MigrationPath -Context $script:Context -Options (Get-MigrationOption) -Preflight)
            $first.id | Should -BeExactly 'stale-test-migration'
            @(Get-WriteCall -World $script:World) | Should -BeNullOrEmpty
            @($script:Context.Restore.CleanupRefs) | Should -BeNullOrEmpty
        }

        It 'does not call a pending test migration stale when a ref of this run names its job, nor when the ref of this run names none (the run answers start-unconfirmed), and does when the ref names another job' {
            Set-OmPending -World $script:World -ItemId $script:MigrationItemId -JobName $script:JobName
            $ref = Add-RestoreCleanupRef -Context $script:Context -Kind 'asr-test-migration' -ResourceId $script:MigrationItemId
            @((& $script:MigrationPath -Context $script:Context -Options (Get-MigrationOption) -Preflight).checks | Where-Object { $_.state -ceq 'unavailable' }) | Should -BeNullOrEmpty -Because 'a ref with no job is a start that was never confirmed'
            $null = Set-RestoreCleanupProof -Context $script:Context -Kind 'asr-test-migration' -ResourceId $script:MigrationItemId -Proof @{ jobId = $script:JobName }
            @((& $script:MigrationPath -Context $script:Context -Options (Get-MigrationOption) -Preflight).checks | Where-Object { $_.state -ceq 'unavailable' }) | Should -BeNullOrEmpty
            $script:Context.Restore.CleanupRefs[0].jobId = (Get-AsrTestId -Kind 'job2')
            (Get-FirstUnavailable -Answer (& $script:MigrationPath -Context $script:Context -Options (Get-MigrationOption) -Preflight)).id | Should -BeExactly 'stale-test-migration'
            $null = $ref
        }

        It 'passes target-group for the target group of the item, names it in the reason and reads the group in the subscription of the item' {
            $answer = & $script:MigrationPath -Context $script:Context -Options (Get-MigrationOption) -Preflight
            $check = (Get-Check -Answer $answer -Id 'target-group')[0]
            $check.state | Should -BeExactly 'pass'
            $check.reason | Should -BeExactly 'target group rg-mig-target'
            $graph = @($script:World.Calls | Where-Object { $_.Path -like '*ResourceGraph*' -and ([string]$_.Body['query']) -match 'resourcegroups' })
            $graph.Count | Should -Be 1
            @($graph[0].Body['subscriptions']) | Should -Be @($script:Subscription)
            [string]$graph[0].Body['query'] | Should -Match "name =~ 'rg-mig-target'"
        }

        It 'answers unavailable(target-group) for <Name> and neither records a ref nor sends a write' -ForEach $script:MigrationTargetGroupCase {
            $subscription = $(if ($Subscription.Length -gt 0) { $Subscription } else { $script:Subscription })
            Set-MigrationTarget -World $script:World -ItemId $script:MigrationItemId -Group "/subscriptions/$subscription/resourceGroups/$Group" -Region $Region
            $script:World.State.GraphGroup = $Graph
            $first = Get-FirstUnavailable -Answer (& $script:MigrationPath -Context $script:Context -Options (Get-MigrationOption) -Preflight)
            $first.id | Should -BeExactly 'target-group'
            $first.reason | Should -BeLike "$Rule*"
            $first.reason | Should -BeLike "*target group $Group*"
            $result = Invoke-Migration
            ($result.preflight.checks | Where-Object { $_.state -ceq 'unavailable' } | Select-Object -First 1).id | Should -BeExactly 'target-group'
            $result.recoveryPoint | Should -BeNullOrEmpty
            @($result.cleanupRefs) | Should -BeNullOrEmpty
            @($result.restoredRefs) | Should -BeNullOrEmpty
            @($script:Context.Restore.CleanupRefs) | Should -BeNullOrEmpty -Because 'Add-RestoreCleanupRef is never called for a group that is refused'
            @(Get-WriteCall -World $script:World) | Should -BeNullOrEmpty -Because 'the call set of a refused group holds reads only'
            Should -Invoke -CommandName Invoke-RestoreCleanup -Times 0 -Exactly
        }

        It 'answers unavailable(target-group) when the item names no target group, and when the group cannot be read' {
            Set-MigrationTarget -World $script:World -ItemId $script:MigrationItemId -Group '' -Region 'eastus'
            $first = Get-FirstUnavailable -Answer (& $script:MigrationPath -Context $script:Context -Options (Get-MigrationOption) -Preflight)
            $first.id | Should -BeExactly 'target-group'
            $first.reason | Should -BeLike 'group-unreadable*'
            Set-MigrationTarget -World $script:World -ItemId $script:MigrationItemId -Group ('/subscriptions/' + $script:Subscription + '/resourceGroups/rg-mig-target') -Region 'eastus'
            $script:World.State.GraphGroup = $null
            $second = Get-FirstUnavailable -Answer (& $script:MigrationPath -Context $script:Context -Options (Get-MigrationOption) -Preflight)
            $second.id | Should -BeExactly 'target-group'
            $second.reason | Should -BeLike 'group-read-failed*'
        }

        It 'answers <Reason> for <Name>' -ForEach $script:MigrationNetworkCase {
            $options = Get-MigrationOption
            switch ($Net) {
                'other-group' { $options['networkId'] = '/subscriptions/' + $script:Subscription + '/resourceGroups/rg-other/providers/Microsoft.Network/virtualNetworks/vnet-isolated-test' }
                'other-subscription' { $options['networkId'] = '/subscriptions/00000000-0000-0000-0000-000000000002/resourceGroups/rg-twin-test/providers/Microsoft.Network/virtualNetworks/vnet-isolated-test' }
                'none' { $script:Context.Twin.VnetId = $null }
                'twin-region' { $script:Context.Twin.Region = 'westeurope' }
                'second' { $options['networkId'] = Get-TwinNetwork; $script:World.State.GraphNet = $(if ($GraphName -ceq 'refused') { $null } else { $GraphName }) }
            }
            $check = (Get-Check -Answer (& $script:MigrationPath -Context $script:Context -Options $options -Preflight) -Id 'network-isolation')[0]
            $check.state | Should -BeExactly 'unavailable'
            $check.reason | Should -BeExactly $Reason
            @(Get-WriteCall -World $script:World) | Should -BeNullOrEmpty
        }

        It 'accepts a second twin network that the graph places in the target region, and the isolated network of the twin itself' {
            $options = Get-MigrationOption
            $options['networkId'] = Get-TwinNetwork
            (Get-Check -Answer (& $script:MigrationPath -Context $script:Context -Options $options -Preflight) -Id 'network-isolation')[0].state | Should -BeExactly 'pass'
            (Get-Check -Answer (& $script:MigrationPath -Context $script:Context -Options (Get-MigrationOption) -Preflight) -Id 'network-isolation')[0].state | Should -BeExactly 'pass'
        }

        It 'returns a restore-provider-result result: the platform times, the newest point whatever the order of the list, the machine in the target group, one ref of the kind asr-test-migration, no RPO and the label of a rehearsal' {
            $result = Invoke-Migration
            @(Get-C203Problem -Result $result) | Should -BeNullOrEmpty
            $result.provider.id | Should -BeExactly 'migrate-test-migration'
            $result.provider.kind | Should -BeExactly 'native'
            $result.recoveryPoint.tier | Should -BeExactly 'replica'
            $result.recoveryPoint.source | Should -BeExactly 'azure-migrate'
            $result.recoveryPoint.consistency | Should -BeExactly 'crash'
            $result.recoveryPoint.createdAt | Should -BeExactly '2026-11-10T08:55:00Z'
            $result.recoveryPoint.id | Should -BeLike '*/replicationMigrationItems/vm-mig-01/migrationRecoveryPoints/point-m3'
            $result.requestedAt | Should -BeExactly '2026-11-10T09:00:00Z'
            $result.jobStartedAt | Should -BeExactly '2026-11-10T09:00:20Z'
            $result.jobCompletedAt | Should -BeExactly '2026-11-10T09:07:50Z'
            $result.dataReadyAt | Should -BeExactly '2026-11-10T09:00:00Z' -Because 'the Forge timer: the instant at which the wait returned'
            @($result.restoredRefs).Count | Should -Be 1
            $machine = $result.restoredRefs[0]
            $machine.kind | Should -BeExactly 'vm'
            $machine.shape | Should -BeExactly 'vm-disk'
            $machine.resourceId | Should -BeExactly ('/subscriptions/' + $script:Subscription + '/resourceGroups/rg-mig-target/providers/Microsoft.Compute/virtualMachines/vm-mig-01-test')
            $machine.restorePointId | Should -BeExactly $result.recoveryPoint.id
            @($machine.PSObject.Properties.Name) | Should -Not -Contain 'sourceVaultId' -Because 'the vault must not make the target group a protected group'
            $named = (Get-Check -Answer $result.preflight -Id 'target-group')[0].reason -replace '\Atarget group ', ''
            $machine.resourceId | Should -BeLike "*/resourceGroups/$named/providers/Microsoft.Compute/*" -Because 'the machine lies in the group that the target-group check named'
            @($result.cleanupRefs).Count | Should -Be 1
            @($result.cleanupRefs[0].PSObject.Properties.Name) | Should -Be @('kind', 'resourceId', 'createdByRunId', 'jobId')
            $result.cleanupRefs[0].kind | Should -BeExactly 'asr-test-migration'
            $result.cleanupRefs[0].resourceId | Should -BeExactly $script:MigrationItemId
            $result.cleanupRefs[0].createdByRunId | Should -BeExactly $script:Context.RunId
            $result.cleanupRefs[0].jobId | Should -BeExactly $script:JobName
            $result.cost.unit | Should -BeExactly 'vm-hour'
            $result.cost.meteredUnits | Should -Be 2
            $result.PSObject.Properties['measurements'] | Should -BeNullOrEmpty -Because 'a migration item reports no RPO, and the provider never produces restore.requested'
            $result.PSObject.Properties['failure'] | Should -BeNullOrEmpty
            @($result.findings).Count | Should -Be 1
            $found = $result.findings[0]
            $found.id | Should -BeExactly 'pre-migration-rehearsal'
            $found.severity | Should -BeExactly 'info'
            $found.category | Should -BeExactly 'advisory'
            $found.title | Should -Match 'pre-migration rehearsal'
            $found.title | Should -Match 'never a recurring drill'
            $found.title | Should -Match 'not a disaster-recovery capability'
            $found.remediation | Should -Match 'REST object of the migration path is unconfirmed'
        }

        It 'picks the newest point by time and never by position: the list may come in either order' {
            $script:World.State.Points = @($script:World.State.Points | Sort-Object { $_.properties.recoveryPointTime } -Descending)
            $result = Invoke-Migration
            $result.recoveryPoint.id | Should -BeLike '*/point-m3'
            $result.PSObject.Properties['failure'] | Should -BeNullOrEmpty
        }

        It 'sends the start for the point that the option names: <Option>' -ForEach $script:PointCase {
            $options = Get-MigrationOption
            $options['recoveryPointOption'] = $Option
            if ($null -ne $At) { $options['recoveryPointAt'] = $At }
            $result = Invoke-Migration -Option $options
            $result.PSObject.Properties['failure'] | Should -BeNullOrEmpty
            $posted = (Get-MigrationStartCall -World $script:World)[0].Body.properties.providerSpecificDetails.recoveryPointId
            $posted | Should -BeLike "*/replicationMigrationItems/vm-mig-01/migrationRecoveryPoints/$Sent"
            $result.recoveryPoint.id | Should -BeLike "*/migrationRecoveryPoints/$Sent"
            $result.recoveryPoint.consistency | Should -BeExactly $Consistency
            $result.recoveryPoint.createdAt | Should -BeExactly $Created
            @(Get-C203Problem -Result $result) | Should -BeNullOrEmpty
        }

        It 'sends the agentless input: the VMwareCbt type, the full id of the point and the network of the twin' {
            $null = Invoke-Migration
            $post = @(Get-MigrationStartCall -World $script:World)
            $post.Count | Should -Be 1
            $post[0].Path | Should -BeLike '*/replicationMigrationItems/vm-mig-01/testMigrate'
            $details = $post[0].Body.properties.providerSpecificDetails
            $details.instanceType | Should -BeExactly 'VMwareCbt'
            $details.recoveryPointId | Should -BeLike ($script:MigrationItemId + '/migrationRecoveryPoints/*')
            $details.networkId | Should -BeExactly (Get-AsrTestId -Kind 'network')
        }

        It 'does not call the cleanup executor and starts no cleanup on the success path: the driver removes the refs at the end of the drill' {
            $null = Invoke-Migration
            Should -Invoke -CommandName Invoke-RestoreCleanup -Times 0 -Exactly
            @($script:World.Calls | Where-Object { $_.Path -like '*testMigrateCleanup*' }) | Should -BeNullOrEmpty
        }

        It 'records the ref before the start POST and the proof before the first poll, and writes no lease: a test-migration item gets none' {
            $null = Invoke-Migration
            $post = @($script:World.Snapshots | Where-Object { $_.Method -ceq 'POST' })
            $post.Count | Should -Be 1
            @($post[0].Refs).Count | Should -Be 1
            $post[0].Refs[0].kind | Should -BeExactly 'asr-test-migration'
            @($post[0].Refs[0].PSObject.Properties.Name) | Should -Not -Contain 'jobId' -Because 'the job is not known before the start returns'
            $firstRead = @($script:World.Snapshots | Where-Object { $_.Method -ceq 'GET' -and $_.Path -like '*/replicationJobs/*' })[0]
            $firstRead.Index | Should -BeGreaterThan $post[0].Index
            $firstRead.Refs[0].jobId | Should -BeExactly $script:JobName
            @($script:Context.Restore.CleanupRefs).Count | Should -Be 1 -Because 'the provider never records a second ref for the item'
            @($post[0].Leases) | Should -BeNullOrEmpty
            @($firstRead.Leases) | Should -BeNullOrEmpty
            @(Get-ChildItem -LiteralPath $script:Context.ArtifactsDir -Filter 'asr-lease-*.json' -ErrorAction SilentlyContinue) | Should -BeNullOrEmpty
        }

        It 'sends no write but the start POST and the tags merge, and the tags carry the run and the end of the hold' {
            $null = Invoke-Migration
            $writes = @(Get-WriteCall -World $script:World)
            $writes.Count | Should -Be 2
            $writes[0].Method | Should -BeExactly 'POST'
            $writes[1].Method | Should -BeExactly 'PATCH'
            $writes[1].Path | Should -BeLike '*/resourceGroups/rg-mig-target/providers/Microsoft.Compute/virtualMachines/vm-mig-01-test/providers/Microsoft.Resources/tags/default'
            $expected = Get-ForgeRunTag -RunId $script:Context.RunId -TtlMinutes 120 -Now $script:Clock.Start
            $writes[1].Body.operation | Should -BeExactly 'Merge'
            foreach ($key in $expected.Keys) { $writes[1].Body.properties.tags[$key] | Should -BeExactly $expected[$key] }
        }

        It 'sends only calls that are rows of the restore list of callset.json' {
            $null = Invoke-Migration
            $file = ConvertFrom-Json -InputObject ([System.IO.File]::ReadAllText((Join-Path $script:FixtureRoot 'callset.json')))
            $rows = @(Get-OmCallSetText -Row $file.restore)
            $recorded = @(Get-OmCallSetText -Call $script:World.Calls)
            $recorded.Count | Should -BeGreaterThan 5
            @($recorded | Where-Object { $rows -cnotcontains $_ }) | Should -BeNullOrEmpty -Because 'every call is a row of the call set'
        }

        It 'starts no second test migration for a second call of the same run (the ref of the context is the memory), and returns the same refs' {
            $first = Invoke-Migration
            $second = Invoke-Migration
            @(Get-MigrationStartCall -World $script:World).Count | Should -Be 1
            @($script:Context.Restore.CleanupRefs).Count | Should -Be 1
            $second.PSObject.Properties['failure'] | Should -BeNullOrEmpty
            @($second.cleanupRefs).Count | Should -Be 1
            $second.cleanupRefs[0].jobId | Should -BeExactly $first.cleanupRefs[0].jobId
            @(Get-C203Problem -Result $second) | Should -BeNullOrEmpty
        }

        It 'answers stale-test-migration for a second call with a context that holds no ref: there is no lease to rebuild from, and the pending test migration is not adopted' {
            $null = Invoke-Migration
            $fresh = New-TfContext -ArtifactsDir $script:Context.ArtifactsDir
            $script:World.State.Context = $fresh
            $again = & $script:MigrationPath -Context $fresh -Options (Get-MigrationOption)
            ($again.preflight.checks | Where-Object { $_.state -ceq 'unavailable' } | Select-Object -First 1).id | Should -BeExactly 'stale-test-migration'
            @(Get-MigrationStartCall -World $script:World).Count | Should -Be 1
            @($fresh.Restore.CleanupRefs) | Should -BeNullOrEmpty
        }

        It 'sends no second POST for a second call whose test migration was cleaned up in between, and answers start-failed' {
            $null = Invoke-Migration
            Set-OmCleaned -World $script:World -ItemId $script:MigrationItemId
            $result = Invoke-Migration
            $result.failure.reason | Should -BeExactly 'start-failed'
            @(Get-MigrationStartCall -World $script:World).Count | Should -Be 1
        }

        It 'never fails the call for a tag merge that fails: the medium finding tag-failed carries the text about the drill-lifecycle group sweeper backstop, after the label' {
            Add-TfFault -World $script:World -Method 'PATCH' -Pattern 'tags/default\z' -Status 403
            $result = Invoke-Migration
            $result.PSObject.Properties['failure'] | Should -BeNullOrEmpty
            @($result.cleanupRefs).Count | Should -Be 1
            @($result.restoredRefs).Count | Should -Be 1
            @($result.findings | ForEach-Object { $_.id }) | Should -Be @('pre-migration-rehearsal', 'tag-failed')
            $found = $result.findings[1]
            $found.severity | Should -BeExactly 'medium'
            $found.category | Should -BeExactly 'configuration'
            $found.resourceRef | Should -BeExactly $result.restoredRefs[0].resourceId
            $found.remediation | Should -Match 'the drill-lifecycle group sweeper backstop'
            @(Get-C203Problem -Result $result) | Should -BeNullOrEmpty
            Should -Invoke -CommandName Invoke-RestoreCleanup -Times 0 -Exactly
        }

        It 'returns no machine ref and the finding machine-unnamed when the job record names no test machine, and never guesses a name' {
            Set-MigrationJob -World $script:World -Name 'succeededUnnamed'
            $result = Invoke-Migration
            $result.PSObject.Properties['failure'] | Should -BeNullOrEmpty
            @($result.restoredRefs) | Should -BeNullOrEmpty
            @($result.cleanupRefs).Count | Should -Be 1
            @($result.findings | ForEach-Object { $_.id }) | Should -Be @('pre-migration-rehearsal', 'machine-unnamed')
            @(Get-WriteCall -World $script:World | Where-Object { $_.Method -ceq 'PATCH' }) | Should -BeNullOrEmpty
            @(Get-C203Problem -Result $result) | Should -BeNullOrEmpty
        }

        It 'starts every item with its own ref and proof, and hands over one machine for each' {
            $second = Add-OmItem -World $script:World -Name 'vm-mig-02'
            $body = ConvertFrom-Json -InputObject (ConvertTo-Json -InputObject $script:World.State.Jobs['succeeded'] -Depth 30) -AsHashtable -Depth 30
            $body.properties.customDetails.protectedItemDetails[0].testVmName = 'vm-mig-02-test'
            $script:World.State.Jobs[(Get-AsrTestId -Kind 'job2')] = $body
            $options = Get-MigrationOption
            $options['recoveryPointOption'] = 'latest-app-consistent'
            $result = Invoke-Migration -Option $options
            @(Get-C203Problem -Result $result) | Should -BeNullOrEmpty
            @($result.cleanupRefs).Count | Should -Be 2
            @($result.cleanupRefs | ForEach-Object { $_.jobId }) | Should -Be @($script:JobName, (Get-AsrTestId -Kind 'job2'))
            @($result.restoredRefs | ForEach-Object { $_.resourceId } | Sort-Object -Unique).Count | Should -Be 2
            @(Get-MigrationStartCall -World $script:World).Count | Should -Be 2
            $secondPost = @($script:World.Snapshots | Where-Object { $_.Method -ceq 'POST' })[1]
            @($secondPost.Refs).Count | Should -Be 2
            $secondPost.Refs[0].jobId | Should -BeExactly $script:JobName
            @($secondPost.Refs[1].PSObject.Properties.Name) | Should -Not -Contain 'jobId'
            $result.cost.meteredUnits | Should -Be 4
            Should -Invoke -CommandName Invoke-RestoreCleanup -Times 0 -Exactly
            $null = $second
        }

        It 'cleans up once in finally with the explicit budget, keeps the ref and answers <Reason> for <Name>' -ForEach $script:IncompleteCase {
            Set-MigrationIncomplete -World $script:World -Case $Case
            $options = Get-MigrationOption
            $options['timeoutMinutes'] = 1
            $result = Invoke-Migration -Option $options
            $result.failure.reason | Should -BeExactly $Reason
            $result.failure.detail | Should -Not -BeNullOrEmpty
            $result.failure.detail | Should -Not -Match 'vm-mig' -Because 'an item is named by its place, never by its name'
            @($result.cleanupRefs).Count | Should -Be 1
            $result.cleanupRefs[0].resourceId | Should -BeExactly $script:MigrationItemId
            @($result.restoredRefs) | Should -BeNullOrEmpty
            $result.recoveryPoint | Should -BeNullOrEmpty
            @(Get-C203Problem -Result $result) | Should -BeNullOrEmpty
            $budget = Get-AsrCleanupBudgetSeconds -RefCount 1
            Should -Invoke -CommandName Invoke-RestoreCleanup -Times 1 -Exactly
            Should -Invoke -CommandName Invoke-RestoreCleanup -Times 1 -Exactly -ParameterFilter { @($CleanupRefs).Count -eq 1 -and $BudgetSeconds -eq $budget }
            @($script:World.Calls | Where-Object { $_.Path -like '*testMigrateCleanup*' }) | Should -BeNullOrEmpty -Because 'the script never starts a cleanup: the executor and its handler do'
        }

        It 'treats a job that waits suspended as a failure that names the state: a test migration job has no hand-over in a suspended state' {
            Set-MigrationJob -World $script:World -Name 'suspended'
            $result = Invoke-Migration
            $result.failure.reason | Should -BeExactly 'job-failed'
            $result.failure.detail | Should -Match 'state Suspended'
            Should -Invoke -CommandName Invoke-RestoreCleanup -Times 1 -Exactly
        }

        It 'tells the operator how to clean up by hand when the start is unconfirmed, and keeps no jobId on the ref' {
            Set-MigrationIncomplete -World $script:World -Case 'start-lost'
            $result = Invoke-Migration
            $result.failure.reason | Should -BeExactly 'start-unconfirmed'
            $result.failure.detail | Should -Match 'item 1 of 1'
            $result.failure.detail | Should -Match 'Clean up test migration'
            $result.failure.detail | Should -Match 'stale-test-migration'
            @($result.cleanupRefs[0].PSObject.Properties.Name) | Should -Not -Contain 'jobId'
        }

        It 'never adopts a test migration that another operator started between the pre-flight and the lost response (the collision mutant)' {
            $script:World.State.OnStart = { param($W, $Call, $ItemId) $null = $Call; Set-OmPending -World $W -ItemId $ItemId -JobName (Get-AsrTestId -Kind 'job2'); throw (New-AsrWrapperError -Status $null) }
            $result = Invoke-Migration
            $result.failure.reason | Should -BeExactly 'start-unconfirmed'
            @($result.cleanupRefs[0].PSObject.Properties.Name) | Should -Not -Contain 'jobId' -Because 'the pending job of the other operator is never adopted'
            @($script:Context.Restore.CleanupRefs[0].PSObject.Properties.Name) | Should -Not -Contain 'jobId'
            @($script:World.Calls | Where-Object { $_.Path -like '*testMigrateCleanup*' }) | Should -BeNullOrEmpty
            $script:World.State.Items[$script:MigrationItemId].properties.currentJob.jobId | Should -BeLike ('*/replicationJobs/' + (Get-AsrTestId -Kind 'job2')) -Because 'the other job is still pending'
        }

        It 'answers start-unconfirmed for a second call whose ref names no job, and sends no POST' {
            $null = Add-RestoreCleanupRef -Context $script:Context -Kind 'asr-test-migration' -ResourceId $script:MigrationItemId
            $result = Invoke-Migration
            $result.failure.reason | Should -BeExactly 'start-unconfirmed'
            @(Get-MigrationStartCall -World $script:World).Count | Should -Be 0
            Should -Invoke -CommandName Invoke-RestoreCleanup -Times 1 -Exactly
        }

        It 'cleans up the refs of every item that was started when a later item cannot be started, with the budget for the refs of the call' {
            $null = Add-OmItem -World $script:World -Name 'vm-mig-02'
            $script:World.State.OnStart = {
                param($W, $Call, $ItemId)
                $null = $Call
                if ($ItemId -like '*/vm-mig-02') { throw (New-AsrWrapperError -Status 403 -Code 'AuthorizationFailed') }
                Set-OmPending -World $W -ItemId $ItemId -JobName (Get-AsrTestId -Kind 'job')
                $W.State.Items[$ItemId]
            }
            $result = Invoke-Migration
            $result.failure.reason | Should -BeExactly 'start-failed'
            $result.failure.detail | Should -Match 'item 2 of 2'
            @($result.cleanupRefs).Count | Should -Be 2
            $budget = Get-AsrCleanupBudgetSeconds -RefCount 2
            Should -Invoke -CommandName Invoke-RestoreCleanup -Times 1 -Exactly -ParameterFilter { @($CleanupRefs).Count -eq 2 -and $BudgetSeconds -eq $budget }
        }

        It 'passes the deadline of the context to the wait: a deadline that passes is the reason timeout' {
            $script:Context.DeadlineUtc = $script:Clock.Now.AddMinutes(2)
            Set-MigrationIncomplete -World $script:World -Case 'job-never-ends'
            $result = Invoke-Migration
            $result.failure.reason | Should -BeExactly 'timeout'
            ($script:Clock.Now - $script:Clock.Start).TotalMinutes | Should -BeLessOrEqual 2.5
        }

        It 'names a ref that the executor reported failed in failure.detail, by its place, and keeps the original reason and every ref' {
            Set-MigrationIncomplete -World $script:World -Case 'job-failed'
            Mock -CommandName Invoke-RestoreCleanup -MockWith {
                [pscustomobject]@{ removed = @(); failed = @([pscustomobject]@{ kind = 'asr-test-migration'; resourceId = (Get-AsrTestId -Kind 'migrationItem'); reason = 'not-proven'; detail = 'job-mismatch' }); skipped = @(); wouldRemove = @() }
            }
            $result = Invoke-Migration
            $result.failure.reason | Should -BeExactly 'job-failed'
            $result.failure.detail | Should -Match 'could not remove item 1 of 1 \(not-proven\)'
            $result.failure.detail | Should -Not -Match 'vm-mig'
            @($result.cleanupRefs).Count | Should -Be 1
        }

        It 'never throws out of finally when the executor itself fails, and keeps the original reason' {
            Set-MigrationIncomplete -World $script:World -Case 'job-failed'
            Mock -CommandName Invoke-RestoreCleanup -MockWith { throw [System.ArgumentException]::new('the context cannot protect anything') }
            $result = Invoke-Migration
            $result.failure.reason | Should -BeExactly 'job-failed'
            $result.failure.detail | Should -Match 'The cleanup call itself failed'
            @($result.cleanupRefs).Count | Should -Be 1
        }

        It 'lets an error that is not of the client go on up, after the cleanup of finally has run, and the error is not masked' {
            Mock -CommandName Start-AsrTestMigrate -MockWith { throw [System.InvalidOperationException]::new('a bug of the caller') }
            $thrown = $null
            try { $null = Invoke-Migration } catch { $thrown = $_ }
            $thrown.Exception | Should -BeOfType ([System.InvalidOperationException])
            $thrown.Exception.Message | Should -BeExactly 'a bug of the caller'
            Should -Invoke -CommandName Invoke-RestoreCleanup -Times 1 -Exactly
        }
    }

    Context 'the structure of the script' {
        BeforeAll {
            $script:MigrationTree = [System.Management.Automation.Language.Parser]::ParseFile($script:MigrationPath, [ref]$null, [ref]$null)
            $script:MigrationCommands = @($script:MigrationTree.FindAll({ param($n) $n -is [System.Management.Automation.Language.CommandAst] }, $true))
        }

        It 'calls the cleanup executor once, in the finally of a try, and no other cleanup, delete, lease or wrapper call' {
            $executor = @($script:MigrationCommands | Where-Object { $_.GetCommandName() -ceq 'Invoke-RestoreCleanup' })
            $executor.Count | Should -Be 1
            $inFinally = $false
            for ($node = $executor[0].Parent; $null -ne $node; $node = $node.Parent) {
                if ($node -is [System.Management.Automation.Language.TryStatementAst] -and $null -ne $node.Finally -and $node.Finally.Extent.StartOffset -le $executor[0].Extent.StartOffset -and $node.Finally.Extent.EndOffset -ge $executor[0].Extent.EndOffset) { $inFinally = $true }
            }
            $inFinally | Should -BeTrue
            $forbidden = @($script:MigrationCommands | ForEach-Object { $_.GetCommandName() } | Where-Object { $_ -match '\A(Remove-|Invoke-CleanupDelete|Start-AsrTestFailover|Start-AsrTestMigrateCleanup|Write-AsrLease|Get-AsrLease|Invoke-AsrOrphanReconcile|Clear-|Stop-|Invoke-RestMethod|Invoke-WebRequest|az\z)' })
            $forbidden | Should -BeNullOrEmpty -Because 'a test-migration item gets no lease, and the script starts no cleanup and no test failover'
        }

        It 'passes the budget of the executor from Get-AsrCleanupBudgetSeconds and never as a literal' {
            $executor = @($script:MigrationCommands | Where-Object { $_.GetCommandName() -ceq 'Invoke-RestoreCleanup' })[0]
            $elements = @($executor.CommandElements)
            $at = -1
            for ($i = 0; $i -lt $elements.Count; $i++) { if ($elements[$i] -is [System.Management.Automation.Language.CommandParameterAst] -and $elements[$i].ParameterName -ceq 'BudgetSeconds') { $at = $i } }
            $at | Should -BeGreaterThan 0
            $argument = $elements[$at + 1]
            $argument | Should -BeOfType ([System.Management.Automation.Language.ParenExpressionAst])
            @($argument.FindAll({ param($n) $n -is [System.Management.Automation.Language.CommandAst] -and $n.GetCommandName() -ceq 'Get-AsrCleanupBudgetSeconds' }, $true)).Count | Should -Be 1
            @($script:MigrationTree.FindAll({ param($n) $n -is [System.Management.Automation.Language.ConstantExpressionAst] -and $n.Value -is [int] -and $n.Value -in @(600, 660, 1200, 3600) }, $true)) | Should -BeNullOrEmpty
        }

        It 'keeps Add-RestoreCleanupRef and Set-RestoreCleanupProof in the script, the ref before the start and the proof after it, and checks the groups before it reads the group' {
            $function = @($script:MigrationTree.FindAll({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -ceq 'Invoke-ItemStart' }, $true))[0]
            $inside = @($function.FindAll({ param($n) $n -is [System.Management.Automation.Language.CommandAst] }, $true))
            $add = @($inside | Where-Object { $_.GetCommandName() -ceq 'Add-RestoreCleanupRef' })
            $start = @($inside | Where-Object { $_.GetCommandName() -ceq 'Start-AsrTestMigrate' })
            $proof = @($inside | Where-Object { $_.GetCommandName() -ceq 'Set-RestoreCleanupProof' })
            $add.Count | Should -Be 1
            $start.Count | Should -Be 1
            $proof.Count | Should -Be 1
            $add[0].Extent.StartOffset | Should -BeLessThan $start[0].Extent.StartOffset
            $proof[0].Extent.StartOffset | Should -BeGreaterThan $start[0].Extent.StartOffset
            $target = @($script:MigrationTree.FindAll({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -ceq 'Test-TargetGroup' }, $true))[0]
            $targetCommands = @($target.FindAll({ param($n) $n -is [System.Management.Automation.Language.CommandAst] }, $true))
            @($targetCommands | Where-Object { $_.GetCommandName() -ceq 'Assert-NotSourceCellRg' })[0].Extent.StartOffset | Should -BeLessThan @($targetCommands | Where-Object { $_.GetCommandName() -ceq 'Invoke-ScanAzGraph' })[0].Extent.StartOffset
            $call = @($script:MigrationCommands | Where-Object { $_.GetCommandName() -ceq 'Invoke-ItemStart' })
            $preflight = @($script:MigrationCommands | Where-Object { $_.GetCommandName() -ceq 'Get-Preflight' })
            $preflight[-1].Extent.StartOffset | Should -BeLessThan $call[0].Extent.StartOffset -Because 'nothing is started before the pre-flight has been made'
        }

        It 'holds no Site Recovery path, no delete verb, no complete-migration, migrate, commit, failover or reprotect call, no header read, no Write-Host and no empty catch' {
            $text = [System.IO.File]::ReadAllText($script:MigrationPath)
            $text | Should -Not -Match 'replicationFabrics'
            $text | Should -Not -MatchExactly '\bDELETE\b'
            $text | Should -Not -Match 'Azure-AsyncOperation|Retry-After|\.Headers\b|ResponseHeader'
            @($script:MigrationCommands | Where-Object { $_.GetCommandName() -ceq 'Write-Host' }) | Should -BeNullOrEmpty
            $words = @($script:MigrationTree.FindAll({ param($n) $n -is [System.Management.Automation.Language.StringConstantExpressionAst] }, $true) | ForEach-Object { $_.Value })
            @($words | Where-Object { $_ -match '(?i)\A/?(migrate|completeMigration|commit|plannedFailover|unplannedFailover|reprotect|switchProtection|failover)\z' }) | Should -BeNullOrEmpty
            @($script:MigrationCommands | Where-Object { $_.GetCommandName() -match '(?i)-Asr(Complete|Commit|Reprotect|Failback|Switch|Planned|Unplanned)' -or $_.GetCommandName() -ceq 'Start-AsrMigrate' }) | Should -BeNullOrEmpty
            @($script:MigrationTree.FindAll({ param($n) $n -is [System.Management.Automation.Language.CatchClauseAst] -and @($n.Body.Statements).Count -eq 0 }, $true)) | Should -BeNullOrEmpty
        }
    }
}

Describe 'the handler of the kind asr-test-migration' {
    BeforeAll {
        function New-HandlerRef {
            # The cleanup ref that the provider records for the item: kind, resource id, run id and the job name that started the test migration.
            [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'It builds an object in memory.')]
            param([string]$Mode = 'normal')
            $ref = [pscustomobject][ordered]@{ kind = 'asr-test-migration'; resourceId = $script:MigrationItemId; createdByRunId = $script:Context.RunId; jobId = $script:JobName }
            switch ($Mode) {
                'run' { $ref.createdByRunId = 'dr-20261110-ffffffff' }
                'nojob' { $ref.PSObject.Properties.Remove('jobId') }
                'numberjob' { $ref.jobId = 42 }
                'otherjob' { $ref.jobId = Get-AsrTestId -Kind 'job2' }
            }
            $ref
        }

        function Set-JobBody {
            [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'A helper of a test.')]
            param([Parameter(Mandatory)][pscustomobject]$World, [Parameter(Mandatory)][string]$Name, [string]$Job = 'job')
            $World.State.Jobs[(Get-AsrTestId -Kind $Job)] = $World.State.Jobs[$Name]
        }
    }

    BeforeEach {
        $script:Clock = New-AsrFakeClock -Start ([datetime]::new(2026, 11, 10, 10, 0, 0, [System.DateTimeKind]::Utc))
        $script:Context = New-TfContext -ArtifactsDir (Join-Path $TestDrive ('artifacts-' + [guid]::NewGuid().ToString('N')))
        $script:World = New-OmWorld -Clock $script:Clock -Context $script:Context
        $script:World.Phase = 'cleanup'
        Install-OmWorld -World $script:World
        Install-TfClock -Clock $script:Clock
        Set-JobBody -World $script:World -Name 'succeeded'
        Set-OmPending -World $script:World -ItemId $script:MigrationItemId -JobName $script:JobName
        $script:Ref = New-HandlerRef
        $script:Context.Restore.CleanupRefs = @($script:Ref)
    }

    Context 'the file' {
        BeforeAll {
            $script:HandlerTree = [System.Management.Automation.Language.Parser]::ParseFile($script:HandlerPath, [ref]$null, [ref]$null)
        }

        It 'holds function definitions only, defines both functions of the kind with the parameters Ref and Context, and no statement runs when it is loaded' {
            $script:HandlerTree.ParamBlock | Should -BeNullOrEmpty
            @($script:HandlerTree.EndBlock.Statements | Where-Object { $_ -isnot [System.Management.Automation.Language.FunctionDefinitionAst] }) | Should -BeNullOrEmpty
            foreach ($name in @('Test-AsrTestMigrationProvenance', 'Remove-AsrTestMigrationResource')) {
                $function = @($script:HandlerTree.EndBlock.Statements | Where-Object { $_.Name -ceq $name })
                $function.Count | Should -Be 1
                $names = @($function[0].Body.ParamBlock.Parameters | ForEach-Object { $_.Name.VariablePath.UserPath })
                @($names | Where-Object { $_ -ceq 'Ref' }).Count | Should -Be 1
                @($names | Where-Object { $_ -ceq 'Context' }).Count | Should -Be 1
                $imports = @($function[0].FindAll({ param($n) $n -is [System.Management.Automation.Language.CommandAst] -and $n.GetCommandName() -ceq 'Import-Module' }, $true))
                $imports.Count | Should -BeGreaterThan 0 -Because "$name imports AsrReplication.psm1 in its body"
                $imports[0].Extent.Text | Should -Match "'AsrReplication\.psm1'"
            }
        }

        It 'holds no Site Recovery path, no delete verb or direct delete, no tag read, no migrate, complete-migration or failover call and no Write-Host' {
            $text = [System.IO.File]::ReadAllText($script:HandlerPath)
            $text | Should -Not -Match 'replicationFabrics'
            $text | Should -Not -MatchExactly '\bDELETE\b'
            $text | Should -Not -Match 'Remove-Az|Invoke-CleanupDelete|Invoke-RestMethod|Invoke-WebRequest'
            $text | Should -Not -Match 'Microsoft\.Resources/tags'
            $commands = @($script:HandlerTree.FindAll({ param($n) $n -is [System.Management.Automation.Language.CommandAst] }, $true) | ForEach-Object { $_.GetCommandName() })
            $commands | Should -Not -Contain 'Write-Host'
            @($commands | Where-Object { $_ -match '\ARemove-' }) | Should -BeNullOrEmpty
            @($commands | Where-Object { $_ -match '\AStart-' } | Sort-Object -Unique) | Should -Be @('Start-AsrSleep', 'Start-AsrTestMigrateCleanup') -Because 'the one start of the file is the cleanup action'
            @($commands | Where-Object { $_ -match '(?i)-Asr(Complete|Commit|Reprotect|Failback|Switch|Planned|Unplanned)' -or $_ -ceq 'Start-AsrMigrate' -or $_ -ceq 'Start-AsrTestMigrate' }) | Should -BeNullOrEmpty
            @($script:HandlerTree.FindAll({ param($n) $n -is [System.Management.Automation.Language.CatchClauseAst] -and @($n.Body.Statements).Count -eq 0 }, $true)) | Should -BeNullOrEmpty -Because 'no empty catch'
        }
    }

    Context 'Test-AsrTestMigrationProvenance' {
        It 'proves the pending test migration whose job the ref names, without regard to letter case, and returns exists, proven and reason only' {
            $answer = Test-AsrTestMigrationProvenance -Ref $script:Ref -Context $script:Context
            $answer.exists | Should -BeTrue
            $answer.proven | Should -BeTrue
            $answer.reason | Should -BeNullOrEmpty
            @($answer.PSObject.Properties.Name) | Should -Be @('exists', 'proven', 'reason')
            $script:Ref.jobId = $script:JobName.ToUpperInvariant()
            (Test-AsrTestMigrationProvenance -Ref $script:Ref -Context $script:Context).proven | Should -BeTrue
        }

        It 'answers exists false with no-pending-test-migration when the item shows none, and when the item is gone' {
            Set-OmCleaned -World $script:World -ItemId $script:MigrationItemId
            $answer = Test-AsrTestMigrationProvenance -Ref $script:Ref -Context $script:Context
            $answer.exists | Should -BeFalse
            $answer.reason | Should -BeExactly 'no-pending-test-migration'
            Add-TfFault -World $script:World -Method 'GET' -Pattern '/replicationMigrationItems/vm-mig-01\z' -Status 404
            $gone = Test-AsrTestMigrationProvenance -Ref $script:Ref -Context $script:Context
            $gone.exists | Should -BeFalse
            $gone.reason | Should -BeExactly 'no-pending-test-migration'
        }

        It 'answers exists true, proven false and <Reason> for <Name>' -ForEach $script:UnprovenCase {
            $ref = New-HandlerRef -Mode $Mode
            $answer = Test-AsrTestMigrationProvenance -Ref $ref -Context $script:Context
            $answer.exists | Should -BeTrue
            $answer.proven | Should -BeFalse
            $answer.reason | Should -BeExactly $Reason
        }

        It 'answers exists false for a ref that has no job id when nothing is pending, as the executor skips it' {
            Set-OmCleaned -World $script:World -ItemId $script:MigrationItemId
            $answer = Test-AsrTestMigrationProvenance -Ref (New-HandlerRef -Mode 'nojob') -Context $script:Context
            $answer.exists | Should -BeFalse
        }

        It 'answers read-failed, never throws and never sets operatorManaged for <Name>' -ForEach $script:ReadFaultCase {
            Add-TfFault -World $script:World -Method 'GET' -Pattern '/replicationMigrationItems/vm-mig-01\z' -Status $Status
            $thrown = Get-Thrown { Test-AsrTestMigrationProvenance -Ref $script:Ref -Context $script:Context }
            $thrown | Should -BeNullOrEmpty
            $answer = Test-AsrTestMigrationProvenance -Ref $script:Ref -Context $script:Context
            $answer.exists | Should -BeTrue
            $answer.proven | Should -BeFalse
            $answer.reason | Should -BeExactly 'read-failed'
            @($answer.PSObject.Properties.Name) | Should -Not -Contain 'operatorManaged'
        }

        It 'reads the item once with a GET, reads no tag and sends no write' {
            $null = Test-AsrTestMigrationProvenance -Ref $script:Ref -Context $script:Context
            $script:World.Calls.Count | Should -Be 1
            $script:World.Calls[0].Method | Should -BeExactly 'GET'
            $script:World.Calls[0].Path | Should -BeLike '*/replicationMigrationItems/vm-mig-01'
        }

        It 'finds nothing pending on the quoted idle item, which lists TestMigrateCleanup and names its current job None with no job id' {
            Set-OmCleaned -World $script:World -ItemId $script:MigrationItemId
            $properties = $script:World.State.Items[$script:MigrationItemId].properties
            @($properties.allowedOperations) | Should -Contain 'TestMigrateCleanup'
            $properties.currentJob.jobName | Should -BeExactly 'None'
            $properties.currentJob.ContainsKey('jobId') | Should -BeFalse
            $answer = Test-AsrTestMigrationProvenance -Ref $script:Ref -Context $script:Context
            $answer.exists | Should -BeFalse
            $answer.proven | Should -BeFalse
            (Remove-AsrTestMigrationResource -Ref $script:Ref -Context $script:Context).state | Should -BeExactly 'skipped'
            @(Get-WriteCall -World $script:World) | Should -BeNullOrEmpty
        }

        It 'never proves, and never cleans, an item whose current job is the word None as a job name, whether the client reads the word as a job or as no job' {
            Set-OmPending -World $script:World -ItemId $script:MigrationItemId -JobName 'None'
            (Test-AsrTestMigrationProvenance -Ref $script:Ref -Context $script:Context).proven | Should -BeFalse
            $null = Get-Thrown { Remove-AsrTestMigrationResource -Ref $script:Ref -Context $script:Context }
            @(Get-WriteCall -World $script:World) | Should -BeNullOrEmpty
        }
    }

    Context 'Remove-AsrTestMigrationResource' {
        It 'starts the cleanup of a proven pending test migration once, waits for its job, re-reads the item and returns removed' {
            Set-OmCleanupBehavior -World $script:World -Mode 'completes'
            $answer = Remove-AsrTestMigrationResource -Ref $script:Ref -Context $script:Context
            $answer.state | Should -BeExactly 'removed'
            $answer.reason | Should -BeExactly 'cleaned'
            $writes = @(Get-WriteCall -World $script:World)
            $writes.Count | Should -Be 1
            $writes[0].Method | Should -BeExactly 'POST'
            $writes[0].Path | Should -BeLike '*/replicationMigrationItems/vm-mig-01/testMigrateCleanup'
            $writes[0].Body.properties.comments | Should -BeExactly ('forge drill ' + $script:Context.RunId)
            @($script:World.Calls | ForEach-Object { $_.Method } | Sort-Object -Unique) | Should -Be @('GET', 'POST') -Because 'the call set is reads and the one cleanup POST'
            $script:World.State.Items[$script:MigrationItemId].properties.testMigrateState | Should -BeExactly 'None'
        }

        It 'returns skipped with no write when nothing is pending, and exists false is what the proof says' {
            Set-OmCleaned -World $script:World -ItemId $script:MigrationItemId
            $answer = Remove-AsrTestMigrationResource -Ref $script:Ref -Context $script:Context
            $answer.state | Should -BeExactly 'skipped'
            $answer.reason | Should -BeExactly 'no-pending-test-migration'
            @(Get-WriteCall -World $script:World) | Should -BeNullOrEmpty
        }

        It 'throws Asr.ProvenanceUnproven for <Name>, and starts no cleanup' -ForEach $script:UnprovenCase {
            $thrown = Get-Thrown { Remove-AsrTestMigrationResource -Ref (New-HandlerRef -Mode $Mode) -Context $script:Context }
            $thrown.FullyQualifiedErrorId | Should -BeExactly 'Asr.ProvenanceUnproven'
            @(Get-WriteCall -World $script:World) | Should -BeNullOrEmpty
        }

        It 'does nothing under -WhatIf: reads only, and returns skipped with the reason what-if' {
            $answer = Remove-AsrTestMigrationResource -Ref $script:Ref -Context $script:Context -WhatIf
            $answer.state | Should -BeExactly 'skipped'
            $answer.reason | Should -BeExactly 'what-if'
            @(Get-WriteCall -World $script:World) | Should -BeNullOrEmpty
        }

        It 'retries a 409 while a job runs with a back-off inside the one deadline, then removes' {
            Set-OmCleanupBehavior -World $script:World -Mode 'completes'
            Add-TfFault -World $script:World -Method 'POST' -Pattern '/testMigrateCleanup\z' -Status 409 -Times 2
            $answer = Remove-AsrTestMigrationResource -Ref $script:Ref -Context $script:Context
            $answer.state | Should -BeExactly 'removed'
            @($script:World.Calls | Where-Object { $_.Method -ceq 'POST' }).Count | Should -Be 3 -Because 'two refused attempts and the one that the service takes'
            @($script:Clock.Sleeps | Select-Object -First 2) | Should -Be @(10, 20)
        }

        It 'throws Asr.CleanupNotFinished for a 409 that never ends, at the bound, and sends no write that the service takes' {
            Set-OmCleanupBehavior -World $script:World -Mode 'completes'
            Add-TfFault -World $script:World -Method 'POST' -Pattern '/testMigrateCleanup\z' -Status 409
            $start = $script:Clock.Now
            $thrown = Get-Thrown { Remove-AsrTestMigrationResource -Ref $script:Ref -Context $script:Context }
            $thrown.FullyQualifiedErrorId | Should -BeExactly 'Asr.CleanupNotFinished'
            ($script:Clock.Now - $start).TotalSeconds | Should -BeLessOrEqual ($AsrCleanupWaitSeconds + 10)
            ($script:Clock.Now - $start).TotalSeconds | Should -BeGreaterOrEqual $AsrCleanupWaitSeconds
        }

        It 'throws Asr.JobUnconfirmed when the job of the cleanup cannot be confirmed, and the item stays pending with no second POST' {
            $script:World.State.OnCleanup = { param($W, $Call, $ItemId) $null = $Call; $W.State.Items[$ItemId] }
            $thrown = Get-Thrown { Remove-AsrTestMigrationResource -Ref $script:Ref -Context $script:Context }
            $thrown.FullyQualifiedErrorId | Should -BeExactly 'Asr.JobUnconfirmed'
            @($script:World.Calls | Where-Object { $_.Method -ceq 'POST' }).Count | Should -Be 1
            (Test-AsrTestMigrationProvenance -Ref $script:Ref -Context $script:Context).proven | Should -BeTrue
        }

        It 'throws Asr.CleanupNotApplied when the service accepts the cleanup and ignores it' {
            Set-OmCleanupBehavior -World $script:World -Mode 'ignored'
            $thrown = Get-Thrown { Remove-AsrTestMigrationResource -Ref $script:Ref -Context $script:Context }
            $thrown.FullyQualifiedErrorId | Should -BeExactly 'Asr.CleanupNotApplied'
        }

        It 'reads an item whose test migration state is None as cleaned even while it still names a job and lists the cleanup' {
            Set-OmCleanupBehavior -World $script:World -Mode 'completes'
            $jobs = (Get-OmFixture -Name 'migration-jobs').jobs
            $script:World.State.Jobs[$script:CleanupJob] = ({
                    param($W, $Name)
                    $null = $Name
                    $W.State.Items[(@($W.State.Items.Keys)[0])].properties.testMigrateState = 'None'
                    $jobs.cleanupSucceeded
                }.GetNewClosure())
            (Remove-AsrTestMigrationResource -Ref $script:Ref -Context $script:Context).state | Should -BeExactly 'removed'
            $properties = $script:World.State.Items[$script:MigrationItemId].properties
            @($properties.allowedOperations) | Should -Contain 'TestMigrateCleanup'
            $properties.currentJob.jobName | Should -BeExactly 'TestMigrateCleanup'
        }

        It 'lets the error of a cleanup job that fails go up as Asr.JobFailed' {
            Set-OmCleanupBehavior -World $script:World -Mode 'fails'
            $thrown = Get-Thrown { Remove-AsrTestMigrationResource -Ref $script:Ref -Context $script:Context }
            $thrown.FullyQualifiedErrorId | Should -BeExactly 'Asr.JobFailed'
        }

        It 'is not stopped by a deadline of the drill that has passed: the deadline is its own' {
            $script:Context.DeadlineUtc = $script:Clock.Now.AddMinutes(-30)
            Set-OmCleanupBehavior -World $script:World -Mode 'completes'
            (Remove-AsrTestMigrationResource -Ref $script:Ref -Context $script:Context).state | Should -BeExactly 'removed'
        }

        It 'gives the cleanup call a context whose deadline is its own, one bound after its start, and never the deadline of the drill' {
            $script:Context.DeadlineUtc = $script:Clock.Now.AddMinutes(-30)
            Set-OmCleanupBehavior -World $script:World -Mode 'completes'
            $seen = [System.Collections.Generic.List[object]]::new()
            $real = Get-Command -Module AsrReplication -Name Start-AsrTestMigrateCleanup
            Mock -CommandName Start-AsrTestMigrateCleanup -MockWith { throw 'Start-AsrTestMigrateCleanup was called with no mock for this case' }
            Mock -CommandName Start-AsrTestMigrateCleanup -MockWith ({ param($Context, $ItemId, $RunId) $seen.Add($Context.DeadlineUtc); & $real -Context $Context -ItemId $ItemId -RunId $RunId }.GetNewClosure())
            (Remove-AsrTestMigrationResource -Ref $script:Ref -Context $script:Context).state | Should -BeExactly 'removed'
            $seen.Count | Should -Be 1
            $seen[0] | Should -Be $script:Clock.Start.AddSeconds($AsrCleanupWaitSeconds)
            $script:Context.DeadlineUtc | Should -Be $script:Clock.Start.AddMinutes(-30) -Because 'the context of the caller is never changed'
        }

        It 'waits for a test migration job that is still in flight, and cleans up after it has ended' {
            $reads = @{ Count = 0 }
            $inProgress = $script:World.State.Jobs['inProgress']
            $succeeded = $script:World.State.Jobs['succeeded']
            $script:World.State.Jobs[$script:JobName] = ({ param($W, $Name) $null = $W, $Name; $reads.Count++; if ($reads.Count -le 2) { $inProgress } else { $succeeded } }.GetNewClosure())
            Set-OmCleanupBehavior -World $script:World -Mode 'completes'
            (Remove-AsrTestMigrationResource -Ref $script:Ref -Context $script:Context).state | Should -BeExactly 'removed'
            @($script:Clock.Sleeps | Select-Object -First 2) | Should -Be @(10, 10) -Because 'the job is polled every ten seconds'
        }

        It 'cleans up a test migration whose job failed: the cleanup does not need the job to have succeeded' {
            Set-JobBody -World $script:World -Name 'failed'
            Set-OmCleanupBehavior -World $script:World -Mode 'completes'
            (Remove-AsrTestMigrationResource -Ref $script:Ref -Context $script:Context).state | Should -BeExactly 'removed'
        }
    }

    Context 'the bounded wait and the not-finished outcome' {
        It 'throws Asr.CleanupNotFinished for a test migration job that never ends, at the bound plus at most one poll, with the item by its place and no machine name' {
            Set-JobBody -World $script:World -Name 'inProgress'
            $start = $script:Clock.Now
            $thrown = Get-Thrown { Remove-AsrTestMigrationResource -Ref $script:Ref -Context $script:Context }
            $thrown.FullyQualifiedErrorId | Should -BeExactly 'Asr.CleanupNotFinished'
            $elapsed = ($script:Clock.Now - $start).TotalSeconds
            $elapsed | Should -BeGreaterOrEqual $AsrCleanupWaitSeconds
            $elapsed | Should -BeLessOrEqual ($AsrCleanupWaitSeconds + 10)
            $thrown.Exception.SecondsWaited | Should -BeGreaterOrEqual $AsrCleanupWaitSeconds
            @($thrown.Exception.Items) | Should -Be @('item 1')
            $thrown.Exception.JobName | Should -BeNullOrEmpty -Because 'no cleanup job was confirmed'
            ($thrown.Exception.Message + ($thrown.Exception.Items -join ' ')) | Should -Not -Match 'vm-mig'
        }

        It 'throws Asr.CleanupNotFinished for a cleanup job that never ends and names the cleanup job and the seconds waited' {
            Set-OmCleanupBehavior -World $script:World -Mode 'never-ends'
            $start = $script:Clock.Now
            $thrown = Get-Thrown { Remove-AsrTestMigrationResource -Ref $script:Ref -Context $script:Context }
            $thrown.FullyQualifiedErrorId | Should -BeExactly 'Asr.CleanupNotFinished'
            $elapsed = ($script:Clock.Now - $start).TotalSeconds
            $elapsed | Should -BeGreaterOrEqual $AsrCleanupWaitSeconds
            $elapsed | Should -BeLessOrEqual ($AsrCleanupWaitSeconds + 10)
            $thrown.Exception.JobName | Should -BeExactly $script:CleanupJob
            $thrown.Exception.SecondsWaited | Should -BeGreaterOrEqual $AsrCleanupWaitSeconds
        }

        It 'ends its wait earlier than the deadline of an executor that starts at the same time with the default budget' {
            $default = Get-ExecutorDefault
            ($AsrCleanupWaitSeconds + $AsrCleanupMarginSeconds) | Should -BeLessOrEqual $default
            Set-JobBody -World $script:World -Name 'inProgress'
            $start = $script:Clock.Now
            $null = Get-Thrown { Remove-AsrTestMigrationResource -Ref $script:Ref -Context $script:Context }
            ($script:Clock.Now - $start).TotalSeconds | Should -BeLessThan $default
            (Get-AsrCleanupBudgetSeconds -RefCount 1) | Should -BeGreaterThan $default -Because 'the explicit budget of the finally call is larger than the bound of the handler'
        }

        It 'gives <Outcome> for a cleanup job that <Name>' -ForEach $script:BoundWaitCase {
            Set-OmCleanupBehavior -World $script:World -Mode 'never-ends'
            $endAt = $script:Clock.Now.AddSeconds($Delay)
            $jobs = (Get-OmFixture -Name 'migration-jobs').jobs
            $setCleaned = ${function:Set-OmCleaned}
            $script:World.State.Jobs[$script:CleanupJob] = ({
                    param($W, $Name)
                    $null = $Name
                    if ($W.State.Clock.Now -lt $endAt) { return $jobs.cleanupInProgress }
                    & $setCleaned $W (@($W.State.Items.Keys)[0])
                    $jobs.cleanupSucceeded
                }.GetNewClosure())
            $thrown = Get-Thrown { Remove-AsrTestMigrationResource -Ref $script:Ref -Context $script:Context }
            if ($Outcome -ceq 'removed') { $thrown | Should -BeNullOrEmpty } else { $thrown.FullyQualifiedErrorId | Should -BeExactly 'Asr.CleanupNotFinished' }
        }

        It 'keeps the pending test migration for a job that never ends: no second POST, no delete, the same job on the item, still proven, and a later attempt finishes it' {
            Set-JobBody -World $script:World -Name 'inProgress'
            $thrown = Get-Thrown { Remove-AsrTestMigrationResource -Ref $script:Ref -Context $script:Context }
            $thrown.FullyQualifiedErrorId | Should -BeExactly 'Asr.CleanupNotFinished'
            @(Get-WriteCall -World $script:World) | Should -BeNullOrEmpty -Because 'the cleanup was never started, so no second one can be'
            $script:World.State.Items[$script:MigrationItemId].properties.currentJob.jobId | Should -BeLike "*/replicationJobs/$($script:JobName)"
            @($script:World.State.Items[$script:MigrationItemId].properties.allowedOperations) | Should -Contain 'TestMigrateCleanup'
            (Test-AsrTestMigrationProvenance -Ref $script:Ref -Context $script:Context).proven | Should -BeTrue
            Set-JobBody -World $script:World -Name 'succeeded'
            Set-OmCleanupBehavior -World $script:World -Mode 'completes'
            (Remove-AsrTestMigrationResource -Ref $script:Ref -Context $script:Context).state | Should -BeExactly 'removed'
        }

        It 'starts no second cleanup for a cleanup job that never ends, and leaves the item pending; the item then names the cleanup job, so the proof of the ref no longer matches it' {
            Set-OmCleanupBehavior -World $script:World -Mode 'never-ends'
            $thrown = Get-Thrown { Remove-AsrTestMigrationResource -Ref $script:Ref -Context $script:Context }
            $thrown.FullyQualifiedErrorId | Should -BeExactly 'Asr.CleanupNotFinished'
            @(Get-WriteCall -World $script:World).Count | Should -Be 1 -Because 'exactly one cleanup POST and no delete'
            @($script:World.State.Items[$script:MigrationItemId].properties.allowedOperations) | Should -Contain 'TestMigrateCleanup'
            $answer = Test-AsrTestMigrationProvenance -Ref $script:Ref -Context $script:Context
            $answer.exists | Should -BeTrue
            $answer.reason | Should -BeExactly 'job-mismatch' -Because 'the current job of the item is the cleanup job, not the test migration job of the ref: a later attempt is the reconciler''s'
        }
    }

    Context 'the call set of the handler' {
        It 'holds the item read, the cleanup POST and the job read, as callset.json says' {
            Set-OmCleanupBehavior -World $script:World -Mode 'completes'
            $null = Remove-AsrTestMigrationResource -Ref $script:Ref -Context $script:Context
            $file = ConvertFrom-Json -InputObject ([System.IO.File]::ReadAllText((Join-Path $script:FixtureRoot 'callset.json')))
            $file.schemaVersion | Should -Be 1
            @(Get-OmCallSetText -Call $script:World.Calls) | Should -Be @(Get-OmCallSetText -Row $file.cleanup)
        }
    }
}

Describe 'the real cleanup executor over the refs of migrate-test-migration (the handler of the kind asr-test-migration serves them)' {
    BeforeEach {
        $script:Clock = New-AsrFakeClock -Start ([datetime]::new(2026, 11, 10, 9, 0, 0, [System.DateTimeKind]::Utc))
        $script:Context = New-TfContext -ArtifactsDir (Join-Path $TestDrive ('artifacts-' + [guid]::NewGuid().ToString('N')))
        $script:World = New-OmWorld -Clock $script:Clock -Context $script:Context
        Install-OmWorld -World $script:World
        Install-OmTargetShim -World $script:World
        Install-TfClock -Clock $script:Clock
        $script:World.State.Jobs[(Get-AsrTestId -Kind 'job')] = $script:World.State.Jobs['succeeded']
        Mock -CommandName Test-RestorePreflight -MockWith { throw 'Test-RestorePreflight was called with no mock for this case' }
        Mock -CommandName Test-RestorePreflight -MockWith {
            param($Context, $Checks)
            $null = $Context
            [pscustomobject]@{ checks = @($Checks | ForEach-Object { [pscustomobject]@{ id = $(if ($_ -is [string]) { $_ } else { [string]$_['Id'] }); state = 'pass'; reason = $null } }) }
        }
    }

    It 'removes the refs of a success result, as the end-of-drill finally of the driver passes them, and skips them in a second call' {
        $result = & $script:MigrationPath -Context $script:Context -Options @{ vaultId = $script:Vault }
        $result.PSObject.Properties['failure'] | Should -BeNullOrEmpty
        @($result.cleanupRefs).Count | Should -Be 1
        $script:World.Phase = 'cleanup'
        Set-OmCleanupBehavior -World $script:World -Mode 'completes'
        $first = Invoke-RestoreCleanup -CleanupRefs @($result.cleanupRefs) -Context $script:Context
        @($first.removed).Count | Should -Be 1
        $first.removed[0].kind | Should -BeExactly 'asr-test-migration'
        $first.removed[0].resourceId | Should -BeExactly $script:MigrationItemId
        $first.removed[0].reason | Should -BeExactly 'cleaned'
        @($first.failed) | Should -BeNullOrEmpty
        @($first.skipped) | Should -BeNullOrEmpty
        $second = Invoke-RestoreCleanup -CleanupRefs @($result.cleanupRefs) -Context $script:Context
        @($second.skipped).Count | Should -Be 1
        $second.skipped[0].reason | Should -BeExactly 'no-pending-test-migration'
        @($second.removed) | Should -BeNullOrEmpty
        @($script:World.Calls | Where-Object { $_.Phase -ceq 'cleanup' -and $_.Method -ceq 'POST' -and $_.Path -like '*testMigrateCleanup' }).Count | Should -Be 1 -Because 'the second call starts nothing'
    }

    It 'skips every ref of a result that carries a failure, which the finally of the provider has already cleaned up' {
        $script:World.State.Jobs[(Get-AsrTestId -Kind 'job')] = $script:World.State.Jobs['failed']
        Set-OmCleanupBehavior -World $script:World -Mode 'completes'
        $result = & $script:MigrationPath -Context $script:Context -Options @{ vaultId = $script:Vault }
        $result.failure.reason | Should -BeExactly 'job-failed'
        @($result.cleanupRefs).Count | Should -Be 1
        $posts = @($script:World.Calls | Where-Object { $_.Method -ceq 'POST' -and $_.Path -like '*testMigrateCleanup' }).Count
        $posts | Should -Be 1 -Because 'the finally of the provider removed the test migration through the executor'
        $driver = Invoke-RestoreCleanup -CleanupRefs @($result.cleanupRefs) -Context $script:Context
        @($driver.skipped).Count | Should -Be 1
        @($driver.removed) | Should -BeNullOrEmpty
        @($driver.failed) | Should -BeNullOrEmpty
        @($script:World.Calls | Where-Object { $_.Method -ceq 'POST' -and $_.Path -like '*testMigrateCleanup' }).Count | Should -Be $posts
    }

    It 'fails, and cleans nothing, for a ref whose job id differs from the pending job' {
        $null = & $script:MigrationPath -Context $script:Context -Options @{ vaultId = $script:Vault }
        $script:World.Phase = 'cleanup'
        Set-OmCleanupBehavior -World $script:World -Mode 'completes'
        $ref = [pscustomobject][ordered]@{ kind = 'asr-test-migration'; resourceId = $script:MigrationItemId; createdByRunId = $script:Context.RunId; jobId = (Get-AsrTestId -Kind 'job2') }
        $answer = Invoke-RestoreCleanup -CleanupRefs @($ref) -Context $script:Context
        @($answer.failed).Count | Should -Be 1
        $answer.failed[0].reason | Should -BeExactly 'not-proven'
        $answer.failed[0].detail | Should -BeExactly 'job-mismatch'
        @($answer.removed) | Should -BeNullOrEmpty
        @($script:World.Calls | Where-Object { $_.Phase -ceq 'cleanup' -and $_.Method -ceq 'POST' }) | Should -BeNullOrEmpty
        @($script:World.State.Items[$script:MigrationItemId].properties.allowedOperations) | Should -Contain 'TestMigrateCleanup'
        $script:World.State.Items[$script:MigrationItemId].properties.testMigrateState | Should -BeExactly 'TestMigrationSucceeded' -Because 'the test migration of the run is still pending'
    }

    It 'reports failed, never removed or skipped, for a cleanup job that outlives the bound, keeps the ref, and removes once a later attempt can' {
        $result = & $script:MigrationPath -Context $script:Context -Options @{ vaultId = $script:Vault }
        $script:World.Phase = 'cleanup'
        Set-OmCleanupBehavior -World $script:World -Mode 'never-ends'
        $refs = @($result.cleanupRefs)
        $first = Invoke-RestoreCleanup -CleanupRefs $refs -Context $script:Context
        @($first.failed).Count | Should -Be 1
        $first.failed[0].reason | Should -BeExactly 'handler-error'
        @($first.removed) | Should -BeNullOrEmpty
        @($first.skipped) | Should -BeNullOrEmpty
        @($refs).Count | Should -Be 1 -Because 'the ref stays in the list that the driver keeps'
        # The stuck cleanup job ends without clearing the item, which lists the pending test migration of the run again: the next attempt can finish it.
        Set-OmPending -World $script:World -ItemId $script:MigrationItemId -JobName $script:JobName
        Set-OmCleanupBehavior -World $script:World -Mode 'completes'
        $later = Invoke-RestoreCleanup -CleanupRefs $refs -Context $script:Context
        @($later.removed).Count | Should -Be 1
        @($later.failed) | Should -BeNullOrEmpty
    }

    It 'never cleans a test migration that another operator started, for the refs of a start that was never confirmed' {
        $script:World.State.OnStart = { param($W, $Call, $ItemId) $null = $Call; Set-OmPending -World $W -ItemId $ItemId -JobName (Get-AsrTestId -Kind 'job2'); throw (New-AsrWrapperError -Status $null) }
        Set-OmCleanupBehavior -World $script:World -Mode 'completes'
        $result = & $script:MigrationPath -Context $script:Context -Options @{ vaultId = $script:Vault }
        $result.failure.reason | Should -BeExactly 'start-unconfirmed'
        @($script:World.Calls | Where-Object { $_.Method -ceq 'POST' -and $_.Path -like '*testMigrateCleanup' }) | Should -BeNullOrEmpty -Because 'the ref has no job id, so the proof is never made and the other test migration stays'
        $script:World.State.Items[$script:MigrationItemId].properties.currentJob.jobId | Should -BeLike ('*/replicationJobs/' + (Get-AsrTestId -Kind 'job2'))
        $driver = Invoke-RestoreCleanup -CleanupRefs @($result.cleanupRefs) -Context $script:Context
        @($driver.failed).Count | Should -Be 1
        $driver.failed[0].reason | Should -BeExactly 'not-proven'
        $driver.failed[0].detail | Should -BeExactly 'no-job-id'
        @($script:World.Calls | Where-Object { $_.Method -ceq 'POST' -and $_.Path -like '*testMigrateCleanup' }) | Should -BeNullOrEmpty
    }
}

Describe 'the call sets of the two providers' {
    BeforeEach {
        $script:Clock = New-AsrFakeClock -Start ([datetime]::new(2026, 11, 10, 9, 0, 0, [System.DateTimeKind]::Utc))
        Mock -CommandName Test-RestorePreflight -MockWith { throw 'Test-RestorePreflight was called with no mock for this case' }
        Mock -CommandName Test-RestorePreflight -MockWith {
            param($Context, $Checks)
            $null = $Context
            [pscustomobject]@{ checks = @($Checks | ForEach-Object { [pscustomobject]@{ id = $(if ($_ -is [string]) { $_ } else { [string]$_['Id'] }); state = 'pass'; reason = $null } }) }
        }
        Mock -CommandName Invoke-RestoreCleanup -MockWith { throw 'the executor must not be called by a success path' }
    }

    It 'sends, over the success paths of both providers together, exactly the rows of the restore list of callset.json' {
        $localContext = New-TfContext -ArtifactsDir (Join-Path $TestDrive ('artifacts-' + [guid]::NewGuid().ToString('N')))
        $localWorld = New-TfWorld -Clock $script:Clock -Context $localContext
        $localWorld.State.Items.Clear()
        $azure = Get-OmFixture -Name 'azure-local-item'
        $localWorld.State.Items[[string]$azure.body.id] = $azure.body
        $localWorld.State.Jobs[(Get-AsrTestId -Kind 'job')] = $localWorld.State.Jobs['suspended']
        Install-TfWorld -World $localWorld
        Install-TfClock -Clock $script:Clock
        $seen = [System.Collections.Generic.List[string]]::new()
        Install-AzureLocalShim -Seen $seen
        $localResult = & $script:LocalPath -Context $localContext -Options @{ vaultId = $script:Vault }
        $localResult.PSObject.Properties['failure'] | Should -BeNullOrEmpty
        @($localResult.restoredRefs).Count | Should -Be 1

        $migrationContext = New-TfContext -ArtifactsDir (Join-Path $TestDrive ('artifacts-' + [guid]::NewGuid().ToString('N')))
        $migrationWorld = New-OmWorld -Clock $script:Clock -Context $migrationContext
        $migrationWorld.State.Jobs[(Get-AsrTestId -Kind 'job')] = $migrationWorld.State.Jobs['succeeded']
        Install-OmWorld -World $migrationWorld
        Install-OmTargetShim -World $migrationWorld
        $migrationResult = & $script:MigrationPath -Context $migrationContext -Options @{ vaultId = $script:Vault }
        $migrationResult.PSObject.Properties['failure'] | Should -BeNullOrEmpty
        @($migrationResult.restoredRefs).Count | Should -Be 1

        $file = ConvertFrom-Json -InputObject ([System.IO.File]::ReadAllText((Join-Path $script:FixtureRoot 'callset.json')))
        $file.schemaVersion | Should -Be 1
        $recorded = @(Get-OmCallSetText -Call (@($localWorld.Calls) + @($migrationWorld.Calls)))
        $recorded | Should -Be @(Get-OmCallSetText -Row $file.restore)
        @(Get-OmCallSetText -Call $migrationWorld.Calls | Where-Object { $_ -like '* /subscriptions/*replicationProtectedItems*' }) | Should -BeNullOrEmpty -Because 'the migration provider reads migration items only'
        @(Get-OmCallSetText -Call $localWorld.Calls | Where-Object { $_ -like '*replicationMigrationItems*' -or $_ -like '*testMigrate*' }) | Should -BeNullOrEmpty -Because 'the Azure Local provider reads protected items only'
    }

    It 'holds distinct rows in both lists of callset.json, ordered by pathPattern and then method, with no api-version and no query' {
        $file = ConvertFrom-Json -InputObject ([System.IO.File]::ReadAllText((Join-Path $script:FixtureRoot 'callset.json')))
        foreach ($name in @('restore', 'cleanup')) {
            $rows = @($file.$name)
            $keys = @($rows | ForEach-Object { $_.pathPattern + [char]0 + $_.method })
            @($keys | Select-Object -Unique).Count | Should -Be $rows.Count -Because "the rows of $name are distinct"
            $sorted = [string[]]@($keys)
            [System.Array]::Sort($sorted, [System.StringComparer]::Ordinal)
            @($keys) | Should -Be @($sorted) -Because "the rows of $name are in the order that the call sets keep"
            @($rows | Where-Object { $_.pathPattern -match 'api-version|\?' }) | Should -BeNullOrEmpty
        }
    }
}
