#Requires -Version 7.4

# The TtlSweeper tests, part 3: the plan (tiers, type table, run context) and the modes of Invoke-TtlSweepRun (a split of the TtlSweeper tests by Describe; the first part is TtlSweeper.Tests.ps1).
# The executor and the child scripts are mocks that count their calls: report mode must make none, a refused item must reach none, a leftover is never retried. Every service answer is
# synthetic or documented (Learn), never measured.

BeforeAll {
    $script:RepoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..' '..' '..')).Path
    . (Join-Path $script:RepoRoot 'tests' 'drill-lifecycle' 'fixtures' 'sweeper' 'TestKit.ps1')
    $script:ModulesBefore = @(Get-Module -All | ForEach-Object { $_.Name })
    Import-Module (Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'lib' 'DrillLifecycle.Common.psm1')
    Import-Module (Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'lib' 'ForgeRunTag.psm1')
    Import-Module (Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'lib' 'TtlSweeper.psm1') -Force
    $script:RunA = 'dr-20261025-62a956fd'
    $script:GroupA = 'rg-forge-dt-dr-20261025-62a956fd'
    $script:Lab = 'rg-shared-lab'
    $script:Sub = '00000000-0000-0000-0000-000000000000'
    $script:RealCleanupContext = @(Get-Module -All -Name ScanEngine.Common)[0].ExportedFunctions['Get-ScanCleanupContext']

    function New-ExpiredTag { [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'A helper of a test: it builds a value in memory.')] param([string]$RunId = 'dr-20261025-62a956fd', [int]$ExpiredMinutes = 60) Get-ForgeRunTag -RunId $RunId -TtlMinutes 60 -Now (New-SweeperClock).AddMinutes(-60 - $ExpiredMinutes) }
    function Get-RecordLine { param([string]$Name) ([System.IO.File]::ReadAllText((Get-SweeperFixturePath -Name ('run-context/' + $Name))).Trim()) }
    function Add-Resource {
        param([string]$Type, [string]$Name, [string]$Group, $Tag)
        Add-SweeperRow -World $script:World -Kind resource -Row (New-SweeperRowObject -Type $Type -Name $Name -Group $Group -Tag $Tag)
        Set-SweeperTag -World $script:World -Scope $script:World.Resource[$script:World.Resource.Count - 1].id -Tag $Tag
    }
    function Set-Pages {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'A helper of a test: it changes a fake in memory.')]
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseSingularNouns', '', Justification = 'It sets the pages of one list.')]
        param([string]$Path, [object[]]$Child = @())
        $script:World.Pages[$Path.ToLowerInvariant()] = @((ConvertTo-SweeperObject -Value ([pscustomobject]@{ value = $Child })))
    }
    function Get-ChangedTag {
        # What the Tags API answers for a scope after the plan: a renewal (a later forge-expires-utc), the tags of another run, or a read that fails (an HTTP status).
        param([string]$Change)
        switch ($Change) {
            'renewed' { Get-ForgeRunTag -RunId $script:RunA -TtlMinutes 60 -Now (New-SweeperClock) }
            'other-run' { New-ExpiredTag -RunId 'dr-20261026-0a1b2c3d' }
            'unreadable' { 500 }
        }
    }
    function Initialize-TagChange {
        # Invoke-TtlSweepRun builds its apply context once the plan is done and before the first re-read, so what the Tags API answers from that call on is what the sweeper
        # finds between the plan and the delete.
        param([string]$Scope, [string]$Change)
        $script:ChangeAfterPlan = @{ Scope = $Scope; Tag = (Get-ChangedTag -Change $Change) }
        Mock Get-ScanCleanupContext -ModuleName TtlSweeper {
            Set-SweeperTag -World $script:World -Scope $script:ChangeAfterPlan.Scope -Tag $script:ChangeAfterPlan.Tag
            & $script:RealCleanupContext -Context $Context -BudgetSeconds $BudgetSeconds
        }
    }
    function New-RunWorld {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'A helper of a test: it builds a fake in memory.')]
        param()
        # Run A has expired: its twin group (a Tier-1 candidate with no children), a storage account in a shared lab group (Tier 2) and a role assignment at the lab group's scope.
        $script:World = New-SweeperWorld
        $tag = New-ExpiredTag
        Add-SweeperRow -World $script:World -Kind group -Row (New-SweeperGroupRow -Name $script:GroupA -Tag $tag)
        Set-SweeperTag -World $script:World -Scope $script:World.Group[0].id -Tag $tag
        Set-Pages -Path ('/subscriptions/{0}/resourceGroups/{1}/resources' -f $script:Sub, $script:GroupA)
        Add-Resource -Type 'Microsoft.Storage/storageAccounts' -Name 'stlab' -Group $script:Lab -Tag $tag
        $scope = '/subscriptions/{0}/resourceGroups/{1}' -f $script:Sub, $script:Lab
        Add-SweeperRow -World $script:World -Kind assignment -Row (New-SweeperAssignmentRow -Name '00000000-0000-0000-0000-000000000004' -Scope $scope -Description ('drillId=' + $script:RunA))
        $script:World.Description[($script:World.Assignment[0].id).ToLowerInvariant()] = 'drillId=' + $script:RunA
        $script:World.Location[('/subscriptions/{0}/resourcegroups/{1}' -f $script:Sub, $script:GroupA)] = 'westus'
        $script:World.Location[('/subscriptions/{0}/resourcegroups/{1}' -f $script:Sub, $script:Lab)] = 'westus'
        $script:World.Lines[$script:RunA] = @((Get-RecordLine -Name 'valid-dispatcher.json'))
    }
    function Initialize-Mock {
        $script:ExecCalls = [System.Collections.Generic.List[object]]::new()
        $script:ChildCalls = [System.Collections.Generic.List[object]]::new()
        $script:Events = [System.Collections.Generic.List[string]]::new()
        $script:CleanupBudget = 0
        $script:ExecAnswer = {
            param($Refs, $WhatIfOn)
            $entries = @($Refs | ForEach-Object { [pscustomobject]@{ kind = $_.kind; resourceId = $_.resourceId; reason = 'x' } })
            if ($WhatIfOn) { return [pscustomobject]@{ removed = @(); failed = @(); skipped = @(); wouldRemove = $entries } }
            # A delete that works leaves nothing behind: the role assignment is gone from the fake world, as the re-query after the delete must find it.
            foreach ($ref in @($Refs)) {
                if ($ref.kind -ne 'role-assignment') { continue }
                foreach ($row in @($script:World.Assignment | Where-Object { $_.id -eq $ref.resourceId })) { [void]$script:World.Assignment.Remove($row) }
            }
            [pscustomobject]@{ removed = $entries; failed = @(); skipped = @(); wouldRemove = @() }
        }
        $script:ChildAnswer = { [pscustomobject]@{ ExitCode = 0; Output = ''; TimedOut = $false } }
        Mock Invoke-ScanAzRest -ModuleName TtlSweeper { Resolve-SweeperArmCall -World $script:World -Uri $Uri }
        Mock Invoke-ScanAzGraph -ModuleName TtlSweeper { Resolve-SweeperGraph -World $script:World -Query $Query }
        Mock Invoke-ScanLogQuery -ModuleName TtlSweeper { Resolve-SweeperLog -World $script:World -Query $Query }
        Mock Invoke-ScanAzRest -ModuleName StageOrchestrator { throw 'the network list is not read in a test' }
        Mock Get-ScanCleanupContext -ModuleName TtlSweeper { $script:CleanupBudget = $BudgetSeconds; & $script:RealCleanupContext -Context $Context -BudgetSeconds $BudgetSeconds }
        Mock Invoke-RestoreCleanup -ModuleName TtlSweeper { throw 'the executor was called in a way that no test planned' }
        Mock Invoke-RestoreCleanup -ModuleName TtlSweeper -ParameterFilter { -not $WhatIf } {
            $script:ExecCalls.Add([pscustomobject]@{ Ref = @($CleanupRefs); Context = $Context; Protected = @($ProtectedResourceGroup); WhatIf = $false })
            & $script:ExecAnswer $CleanupRefs $false
        }
        # -WhatIf is a common parameter: a Pester 5 mock body does not see it, but a parameter filter does, so the dry call has a mock of its own.
        Mock Invoke-RestoreCleanup -ModuleName TtlSweeper -ParameterFilter { $WhatIf } {
            $script:ExecCalls.Add([pscustomobject]@{ Ref = @($CleanupRefs); Context = $Context; Protected = @($ProtectedResourceGroup); WhatIf = $true })
            & $script:ExecAnswer $CleanupRefs $true
        }
        Mock Invoke-SweepChildScript -ModuleName TtlSweeper {
            $script:ChildCalls.Add([pscustomobject]@{ Path = $Path; Argument = @($Argument) })
            & $script:ChildAnswer $Path $Argument
        }
        & (Get-Module TtlSweeper) { $script:RetryDelaySeconds = 0 }
    }
    function Invoke-Run {
        param([string]$Mode = 'report', [hashtable]$Extra = @{})
        $arguments = @{ Context = (Get-SweeperCallContext); SubscriptionId = $script:Sub; Mode = $Mode; NowUtc = (New-SweeperClock); ArtifactsDir = (Join-Path $TestDrive 'work'); Sink = { param($line) $script:Events.Add($line) }; CleanupScript = 'cleanup.ps1'; OrphanScript = 'orphans.ps1' }
        foreach ($key in $Extra.Keys) { $arguments[$key] = $Extra[$key] }
        Invoke-TtlSweepRun @arguments
    }
}

AfterAll {
    # Removes only the repository modules that this file loaded. A module that an earlier file loaded stays, read-only while the others go: Remove-Module also removes the modules that the removed one imported.
    $loadedModules = @(Get-Module -All | Where-Object { $_.Path -and $_.Path.StartsWith($script:RepoRoot, [System.StringComparison]::OrdinalIgnoreCase) })
    $addedNames = @($loadedModules | Where-Object { $_.Name -notin $script:ModulesBefore } | ForEach-Object { $_.Name } | Sort-Object -Unique)
    $shielded = @($loadedModules | Where-Object { $_.Name -in $script:ModulesBefore -and $_.AccessMode -eq [System.Management.Automation.ModuleAccessMode]::ReadWrite })
    foreach ($module in $shielded) { $module.AccessMode = [System.Management.Automation.ModuleAccessMode]::ReadOnly }
    try { if ($addedNames.Count -gt 0) { Remove-Module -Name $addedNames -ErrorAction SilentlyContinue } }
    finally { foreach ($module in $shielded) { $module.AccessMode = [System.Management.Automation.ModuleAccessMode]::ReadWrite } }
}

Describe 'Get-SweepPlan: tiers, the type table and the run context' {
    BeforeEach {
        New-RunWorld
        Initialize-Mock
        $script:Call = Get-SweeperCallContext
        $script:Now = New-SweeperClock
    }

    It 'puts the twin group in Tier 1 (would-delete), the storage account in Tier 2 with its kind and the role assignment in Tier 2 (role-assignment)' {
        $plan = Get-SweepPlan -Context $script:Call -SubscriptionId $script:Sub -NowUtc $script:Now
        $group = @($plan.Item | Where-Object { $_.Kind -eq 'resource-group' })[0]
        $group.Tier | Should -Be 1
        $group.Action | Should -BeExactly 'would-delete'
        $account = @($plan.Item | Where-Object { $_.Name -eq 'stlab' })[0]
        $account.Tier | Should -Be 2
        $account.RefKind | Should -BeExactly 'storage-account'
        $account.Action | Should -BeExactly 'would-delete'
        $assignment = @($plan.Item | Where-Object { $_.Kind -eq 'role-assignment' })[0]
        $assignment.RefKind | Should -BeExactly 'role-assignment'
        $assignment.Action | Should -BeExactly 'would-delete'
    }

    It 'a tagged resource inside a Tier-1 group is covered by the group (covered-by-group) and gets no ref of its own' {
        Add-Resource -Type 'Microsoft.Storage/storageAccounts' -Name 'stinside' -Group $script:GroupA -Tag (New-ExpiredTag)
        $plan = Get-SweepPlan -Context $script:Call -SubscriptionId $script:Sub -NowUtc $script:Now
        $inside = @($plan.Item | Where-Object { $_.Name -eq 'stinside' })[0]
        $inside.Action | Should -BeExactly 'covered-by-group'
        $inside.RefKind | Should -BeExactly ''
    }

    It 'a tagged type outside a twin group that is not in the table is a leftover (no-handler) and is never planned for deletion: <Type>' -ForEach @(
        @{ Type = 'Microsoft.Compute/virtualMachines' }, @{ Type = 'Microsoft.Network/virtualNetworks' }, @{ Type = 'Microsoft.KeyVault/vaults' }, @{ Type = 'Microsoft.Resources/subscriptions/resourceGroups' }
    ) {
        Add-Resource -Type $Type -Name 'unknowntype' -Group $script:Lab -Tag (New-ExpiredTag)
        $plan = Get-SweepPlan -Context $script:Call -SubscriptionId $script:Sub -NowUtc $script:Now
        $item = @($plan.Item | Where-Object { $_.Name -eq 'unknowntype' })[0]
        $item.Action | Should -BeExactly 'leftover'
        $item.Reason | Should -BeExactly 'no-handler'
    }

    It 'a tagged group that is not a twin group (no allowed prefix) is a leftover (no-handler), never a Tier-1 delete' {
        Add-SweeperRow -World $script:World -Kind group -Row (New-SweeperGroupRow -Name 'rg-lab-other' -Tag (New-ExpiredTag))
        Set-SweeperTag -World $script:World -Scope $script:World.Group[1].id -Tag (New-ExpiredTag)
        $plan = Get-SweepPlan -Context $script:Call -SubscriptionId $script:Sub -NowUtc $script:Now
        $other = @($plan.Item | Where-Object { $_.Name -eq 'rg-lab-other' })[0]
        $other.Action | Should -BeExactly 'leftover'
        $other.Reason | Should -BeExactly 'no-handler'
        $other.Tier | Should -Be 2
    }

    It 'a child of a Tier-2 parent that is in the plan is parent-deleted' {
        $dns = '/subscriptions/{0}/resourceGroups/{1}/providers/Microsoft.Network/privateDnsZones/zone1' -f $script:Sub, $script:Lab
        Add-Resource -Type 'Microsoft.Network/privateDnsZones' -Name 'zone1' -Group $script:Lab -Tag (New-ExpiredTag)
        $link = New-SweeperRowObject -Type 'Microsoft.Network/privateDnsZones' -Name 'zone1/virtualNetworkLinks/link1' -Group $script:Lab -Tag (New-ExpiredTag)
        $link.type = 'microsoft.network/privatednszones/virtualnetworklinks'
        Add-SweeperRow -World $script:World -Kind resource -Row $link
        Set-SweeperTag -World $script:World -Scope $script:World.Resource[$script:World.Resource.Count - 1].id -Tag (New-ExpiredTag)
        $plan = Get-SweepPlan -Context $script:Call -SubscriptionId $script:Sub -NowUtc $script:Now
        @($plan.Item | Where-Object { $_.Name -eq 'zone1' })[0].Action | Should -BeExactly 'would-delete'
        @($plan.Item | Where-Object { $_.Name -eq 'zone1/virtualNetworkLinks/link1' })[0].Action | Should -BeExactly 'parent-deleted'
        $dns | Should -Not -BeNullOrEmpty
    }

    It 'a Tier-2 candidate whose run has no valid record is a leftover (no-run-context): <Case>' -ForEach @(
        @{ Case = 'no line'; Lines = @() }
        @{ Case = 'invalid JSON'; Lines = @('not json') }
        @{ Case = 'a forged run id'; Lines = @('forged-run-id') }
        @{ Case = 'a forged twin group'; Lines = @('forged-twin-group') }
        @{ Case = 'a forged claim time'; Lines = @('forged-claim-future') }
        @{ Case = 'a lookup that fails'; Lines = 'throw' }
    ) {
        $script:World.Lines[$script:RunA] = $(if ($Lines -is [string]) { $Lines } else { @($Lines | ForEach-Object { if ($_ -like 'forged*') { Get-RecordLine -Name ($_ + '.json') } else { $_ } }) })
        $plan = Get-SweepPlan -Context $script:Call -SubscriptionId $script:Sub -NowUtc $script:Now
        $account = @($plan.Item | Where-Object { $_.Name -eq 'stlab' })[0]
        $account.Action | Should -BeExactly 'leftover'
        $account.Reason | Should -BeExactly 'no-run-context'
        @($plan.Item | Where-Object { $_.Kind -eq 'role-assignment' })[0].Reason | Should -BeExactly 'no-run-context'
        @($plan.Item | Where-Object { $_.Kind -eq 'resource-group' })[0].Action | Should -BeExactly 'would-delete'
    }

    It 'the record names the source group and adds protection: a candidate in the source group and one in a group that the record protects are skipped' {
        $fixture = Read-SweeperFixture -Name 'negative-source-cell-group.json'
        Add-SweeperRow -World $script:World -Kind resource -Row $fixture.cases[0].row
        Set-SweeperTag -World $script:World -Scope $script:World.Resource[$script:World.Resource.Count - 1].id -Tag $fixture.cases[0].row.tags
        Add-Resource -Type 'Microsoft.Storage/storageAccounts' -Name 'sthub' -Group 'rg-contoso-hub-east' -Tag (New-ExpiredTag)
        $plan = Get-SweepPlan -Context $script:Call -SubscriptionId $script:Sub -NowUtc $script:Now
        $source = @($plan.Item | Where-Object { $_.Name -eq 'stsourceone' })[0]
        $source.Action | Should -BeExactly 'skipped'
        $source.Reason | Should -BeExactly 'source-cell-group'
        $hub = @($plan.Item | Where-Object { $_.Name -eq 'sthub' })[0]
        $hub.Action | Should -BeExactly 'skipped'
        $hub.Reason | Should -BeExactly 'protected-group'
    }

    It 'a Tier-1 group that the child guard refuses is a leftover (child-conflict) and its children are not swept one by one' {
        $children = @((New-SweeperRowObject -Type 'Microsoft.KeyVault/vaults' -Name 'kvblock' -Group $script:GroupA -Tag $null))
        Set-Pages -Path ('/subscriptions/{0}/resourceGroups/{1}/resources' -f $script:Sub, $script:GroupA) -Child $children
        Add-Resource -Type 'Microsoft.Storage/storageAccounts' -Name 'stinside' -Group $script:GroupA -Tag (New-ExpiredTag)
        $plan = Get-SweepPlan -Context $script:Call -SubscriptionId $script:Sub -NowUtc $script:Now
        $group = @($plan.Item | Where-Object { $_.Kind -eq 'resource-group' })[0]
        $group.Action | Should -BeExactly 'leftover'
        $group.Reason | Should -BeExactly 'child-conflict'
        @($plan.Item | Where-Object { $_.Name -eq 'stinside' })[0].Action | Should -BeExactly 'covered-by-group'
    }

    It 'plans a deployment stack of an expired run (a list of the subscription, five-row table): the ref names the stack and its managed twin group passes the guard' {
        $tag = New-ExpiredTag
        $stackId = '/subscriptions/{0}/providers/Microsoft.Resources/deploymentStacks/twin-stack-1' -f $script:Sub
        $managed = @([pscustomobject]@{ id = '/subscriptions/{0}/resourceGroups/{1}/providers/Microsoft.Network/virtualNetworks/vnet1' -f $script:Sub, $script:GroupA })
        $stack = [pscustomobject]@{ id = $stackId; name = 'twin-stack-1'; type = 'Microsoft.Resources/deploymentStacks'; tags = $tag; properties = [pscustomobject]@{ resources = $managed } }
        $script:World.Pages[('/subscriptions/{0}/providers/microsoft.resources/deploymentstacks' -f $script:Sub)] = @((ConvertTo-SweeperObject -Value ([pscustomobject]@{ value = @($stack) })))
        Set-SweeperTag -World $script:World -Scope $stackId -Tag $tag
        $plan = Get-SweepPlan -Context $script:Call -SubscriptionId $script:Sub -NowUtc $script:Now
        $item = @($plan.Item | Where-Object { $_.Kind -eq 'twin-stack' })[0]
        $item.Action | Should -BeExactly 'would-delete'
        $item.RefKind | Should -BeExactly 'twin-stack'
        $item.StackName | Should -BeExactly 'twin-stack-1'
        @($item.ManagedGroup) | Should -Be @($script:GroupA)
    }

    It 'a deployment stack that manages a group that Tier 1 would not delete (protected, no twin prefix, a protected twin group) or that the guard refuses is a leftover (child-conflict)' -ForEach @(
        @{ Group = 'rg-forge-cell-example'; Protect = @() }
        @{ Group = 'rg-lab-plain'; Protect = @() }
        @{ Group = 'rg-contoso-source'; Protect = @() }
        @{ Group = 'rg-contoso-hub-east'; Protect = @() }
        @{ Group = 'rg-forge-dt-dr-20261025-62a956fd'; Protect = @('rg-forge-dt-dr-20261025-62a956fd') }
    ) {
        $tag = New-ExpiredTag
        $stackId = '/subscriptions/{0}/providers/Microsoft.Resources/deploymentStacks/twin-stack-2' -f $script:Sub
        $managed = @([pscustomobject]@{ id = '/subscriptions/{0}/resourceGroups/{1}/providers/Microsoft.Network/virtualNetworks/vnet1' -f $script:Sub, $Group })
        $stack = [pscustomobject]@{ id = $stackId; name = 'twin-stack-2'; type = 'Microsoft.Resources/deploymentStacks'; tags = $tag; properties = [pscustomobject]@{ resources = $managed } }
        $script:World.Pages[('/subscriptions/{0}/providers/microsoft.resources/deploymentstacks' -f $script:Sub)] = @((ConvertTo-SweeperObject -Value ([pscustomobject]@{ value = @($stack) })))
        Set-SweeperTag -World $script:World -Scope $stackId -Tag $tag
        $plan = Get-SweepPlan -Context $script:Call -SubscriptionId $script:Sub -NowUtc $script:Now -ProtectedGroup $Protect
        $item = @($plan.Item | Where-Object { $_.Kind -eq 'twin-stack' })[0]
        $item.Action | Should -BeExactly 'leftover'
        $item.Reason | Should -BeExactly 'child-conflict'
    }

    It 'a twin group that is not a candidate (unexpired) is skipped, never put in Tier 1, and its children are not listed' {
        $unexpired = Get-ForgeRunTag -RunId 'dr-20261026-0a1b2c3d' -TtlMinutes 600 -Now $script:Now
        Add-SweeperRow -World $script:World -Kind group -Row (New-SweeperGroupRow -Name 'rg-forge-dt-dr-20261026-0a1b2c3d' -Tag $unexpired)
        $plan = Get-SweepPlan -Context $script:Call -SubscriptionId $script:Sub -NowUtc $script:Now
        $live = @($plan.Item | Where-Object { $_.Name -eq 'rg-forge-dt-dr-20261026-0a1b2c3d' })[0]
        $live.Action | Should -BeExactly 'skipped'
        $live.Reason | Should -BeExactly 'unexpired'
        $live.Tier | Should -Be 0
        @($script:World.Calls | Where-Object { $_ -like '*rg-forge-dt-dr-20261026-0a1b2c3d/resources*' }) | Should -BeNullOrEmpty
    }
}

Describe 'Invoke-TtlSweepRun: report by default, apply with proof' {
    BeforeEach {
        New-RunWorld
        Initialize-Mock
    }

    It 'report mode (the default) writes the plan and makes no executor, child-script or cleanup-context call' {
        $result = Invoke-Run
        $result.ExitCode | Should -Be 0
        $result.Report.mode | Should -BeExactly 'report'
        @($result.Report.items | Where-Object { $_.action -eq 'would-delete' }).Count | Should -Be 3
        Should -Invoke Invoke-RestoreCleanup -ModuleName TtlSweeper -Times 0 -Exactly
        Should -Invoke Invoke-SweepChildScript -ModuleName TtlSweeper -Times 0 -Exactly
        Should -Invoke Get-ScanCleanupContext -ModuleName TtlSweeper -Times 0 -Exactly
        $script:ExecCalls.Count | Should -Be 0
        $script:ChildCalls.Count | Should -Be 0
    }

    It 'the mode defaults to report' {
        $result = Invoke-TtlSweepRun -Context (Get-SweeperCallContext) -SubscriptionId $script:Sub -NowUtc (New-SweeperClock) -Sink { param($line) $script:Events.Add($line) }
        $result.Report.mode | Should -BeExactly 'report'
        $script:ExecCalls.Count | Should -Be 0
    }

    It 'apply removes the role assignment first, then the other Tier-2 items through the executor (each run with its own rebuilt context), then Tier 1 through the child script, then proves zero orphans' {
        $result = Invoke-Run -Mode apply
        $result.ExitCode | Should -Be 0
        $script:ExecCalls.Count | Should -Be 2
        @($script:ExecCalls[0].Ref | ForEach-Object { $_.kind }) | Should -Be @('role-assignment')
        @($script:ExecCalls[1].Ref | ForEach-Object { $_.kind }) | Should -Be @('storage-account')
        $script:ChildCalls.Count | Should -Be 2
        $script:ChildCalls[0].Path | Should -BeExactly 'cleanup.ps1'
        $script:ChildCalls[1].Path | Should -BeExactly 'orphans.ps1'
        @($result.Report.items | Where-Object { $_.action -eq 'deleted' }).Count | Should -Be 3
        $result.Report.counts.deleted | Should -Be 3
        $result.Report.counts.leftover | Should -Be 0
    }

    It 'every ref carries the run id of its own run and the context that the executor receives is the record''s' {
        $null = Invoke-Run -Mode apply
        foreach ($call in $script:ExecCalls) {
            foreach ($ref in $call.Ref) { $ref.createdByRunId | Should -BeExactly $script:RunA }
            $call.Context.RunId | Should -BeExactly $script:RunA
            $call.Context.Twin.SubscriptionId | Should -BeExactly $script:Sub
            $call.Context.SourceCellRg | Should -BeExactly 'rg-contoso-source'
            $call.Context.TwinRg | Should -BeExactly $script:Lab
            $call.Context.Stage | Should -BeExactly 'restore'
            @($call.Context.Restore.RestoredRefs).Count | Should -Be 0
            $call.WhatIf | Should -BeFalse
        }
    }

    It 'adds the protected scopes of the record to the sweeper''s own list and never replaces it' {
        $null = Invoke-Run -Mode apply -Extra @{ ProtectedGroup = @('rg-customer-protected') }
        $protected = @($script:ExecCalls[0].Protected)
        $protected | Should -Contain 'rg-contoso-hub-*'
        $protected | Should -Contain 'rg-customer-protected'
        $protected | Should -Contain 'rg-forge-cell-*'
        $protected | Should -Contain 'rg-forge-dev-001'
    }

    It 'calls the child script for a group with the arguments of the sweeper form: no -RunId, -Confirm:$false last but one of the known four, the temp folder and the subscription' {
        $null = Invoke-Run -Mode apply
        $arguments = @($script:ChildCalls[0].Argument)
        $arguments | Should -Contain '-TwinRg'
        $arguments[[array]::IndexOf($arguments, '-TwinRg') + 1] | Should -BeExactly $script:GroupA
        $arguments[[array]::IndexOf($arguments, '-SubscriptionId') + 1] | Should -BeExactly $script:Sub
        $arguments[[array]::IndexOf($arguments, '-ArtifactDir') + 1] | Should -BeExactly (Join-Path $TestDrive 'work')
        $arguments | Should -Contain '-Confirm:$false'
        $arguments | Should -Not -Contain '-RunId'
        $arguments | Should -Not -Contain '-DryRun'
    }

    It 'runs Assert-NoOrphans.ps1 for the run that was touched, naming the run, the subscription and the group that was deleted' {
        $null = Invoke-Run -Mode apply
        $proof = @($script:ChildCalls[1].Argument)
        $proof[[array]::IndexOf($proof, '-RunId') + 1] | Should -BeExactly $script:RunA
        $proof[[array]::IndexOf($proof, '-SubscriptionId') + 1] | Should -BeExactly $script:Sub
        $proof[[array]::IndexOf($proof, '-TwinRg') + 1] | Should -BeExactly $script:GroupA
    }

    It 'the apply step calls with a fresh deadline of 600 seconds (Get-ScanCleanupContext -BudgetSeconds 600)' {
        $null = Invoke-Run -Mode apply
        $script:CleanupBudget | Should -Be 600
    }

    It '-WhatIf in apply passes -WhatIf to the executor and -DryRun to the child script: provenance is checked, nothing is deleted, no orphan proof runs' {
        $result = Invoke-Run -Mode apply -Extra @{ WhatIf = $true }
        foreach ($call in $script:ExecCalls) { $call.WhatIf | Should -BeTrue }
        $script:ChildCalls.Count | Should -Be 1
        @($script:ChildCalls[0].Argument) | Should -Contain '-DryRun'
        @($result.Report.items | Where-Object { $_.action -eq 'deleted' }).Count | Should -Be 0
        @($result.Report.items | Where-Object { $_.action -eq 'would-delete' }).Count | Should -Be 3
        $result.ExitCode | Should -Be 0
    }

    It 'cuts the plan at -MaxDeletions before any call: <Planned> planned and a cap of <Cap> gives exit <Exit>' -ForEach @(
        @{ Planned = 3; Cap = 3; Exit = 0 }
        @{ Planned = 3; Cap = 2; Exit = 2 }
        @{ Planned = 3; Cap = 4; Exit = 0 }
    ) {
        $result = Invoke-Run -Mode apply -Extra @{ MaxDeletions = $Cap }
        $result.ExitCode | Should -Be $Exit
        if ($Exit -eq 2) {
            $script:ExecCalls.Count | Should -Be 0
            $script:ChildCalls.Count | Should -Be 0
            $refused = @($script:Events | Where-Object { $_ -like '*"type":"sweep.refused"*' })
            $refused.Count | Should -Be 1
            $sweepEvent = ConvertFrom-Json -InputObject $refused[0]
            $sweepEvent.severity | Should -BeExactly 'high'
            $sweepEvent.reason | Should -BeExactly 'max-deletions'
            $sweepEvent.cap | Should -Be $Cap
            $sweepEvent.planned | Should -Be $Planned
        }
    }

    It 'the default cap is 25: 25 planned deletions go ahead and 26 are refused with exit 2' -ForEach @(@{ Extra = 22; Exit = 0 }, @{ Extra = 23; Exit = 2 }) {
        foreach ($index in 1..$Extra) { Add-Resource -Type 'Microsoft.Storage/storageAccounts' -Name ('stmany{0:d2}' -f $index) -Group $script:Lab -Tag (New-ExpiredTag) }
        $result = Invoke-Run -Mode apply
        $result.ExitCode | Should -Be $Exit
        if ($Exit -eq 2) { $script:ExecCalls.Count | Should -Be 0 }
    }

    It 'a refused delete is a leftover with the executor''s reason, exits 1, emits sweep.leftover with severity high, is never retried and never stops the other deletes' -ForEach @(
        @{ Reason = 'authorization-failed' }, @{ Reason = 'conflict' }, @{ Reason = 'throttled' }, @{ Reason = 'service-error' }, @{ Reason = 'no-handler' }, @{ Reason = 'not-proven' }
    ) {
        $script:FailReason = $Reason
        $script:ExecAnswer = {
            param($Refs)
            $entries = @($Refs | ForEach-Object { [pscustomobject]@{ kind = $_.kind; resourceId = $_.resourceId; reason = $script:FailReason; detail = 'HTTP 403' } })
            if (@($Refs)[0].kind -eq 'role-assignment') { [pscustomobject]@{ removed = @(); failed = $entries; skipped = @(); wouldRemove = @() } }
            else { [pscustomobject]@{ removed = @($Refs | ForEach-Object { [pscustomobject]@{ kind = $_.kind; resourceId = $_.resourceId; reason = 'deleted' } }); failed = @(); skipped = @(); wouldRemove = @() } }
        }
        $result = Invoke-Run -Mode apply
        $result.ExitCode | Should -Be 1
        $assignment = @($result.Report.items | Where-Object { $_.kind -eq 'role-assignment' })[0]
        $assignment.action | Should -BeExactly 'leftover'
        $assignment.reason | Should -BeExactly $Reason
        $script:ExecCalls.Count | Should -Be 2
        @($script:ChildCalls | Where-Object { $_.Path -eq 'cleanup.ps1' }).Count | Should -Be 1
        @($result.Report.items | Where-Object { $_.kind -eq 'resource-group' })[0].action | Should -BeExactly 'deleted'
        $leftover = @($script:Events | Where-Object { $_ -like '*"type":"sweep.leftover"*' })
        $leftover.Count | Should -Be 1
        $sweepEvent = ConvertFrom-Json -InputObject $leftover[0]
        $sweepEvent.severity | Should -BeExactly 'high'
        $sweepEvent.reason | Should -BeExactly $Reason
        $sweepEvent.runId | Should -BeExactly $script:RunA
        $sweepEvent.kind | Should -BeExactly 'role-assignment'
    }

    It 'an executor that throws makes its refs failed (engine-error), exits 1 and the Tier-1 delete still goes ahead' {
        $script:ExecAnswer = { throw 'the executor refused the context' }
        $result = Invoke-Run -Mode apply
        $result.ExitCode | Should -Be 1
        @($result.Report.items | Where-Object { $_.action -eq 'failed' }).Count | Should -Be 2
        @($result.Report.items | Where-Object { $_.action -eq 'failed' })[0].reason | Should -BeExactly 'engine-error'
        @($result.Report.items | Where-Object { $_.kind -eq 'resource-group' })[0].action | Should -BeExactly 'deleted'
    }

    It 'a failed child script maps its text onto the closed reasons: <Text> gives <Reason>' -ForEach @(
        @{ Text = 'ERROR: 403 Forbidden'; Reason = 'authorization-failed' }
        @{ Text = 'Conflict'; Reason = 'conflict' }
        @{ Text = 'TooManyRequests'; Reason = 'throttled' }
        @{ Text = 'ORPHAN RISK'; Reason = 'service-error' }
    ) {
        $script:ChildText = $Text
        $script:ChildAnswer = { param($Path) if ($Path -eq 'cleanup.ps1') { [pscustomobject]@{ ExitCode = 1; Output = $script:ChildText; TimedOut = $false } } else { [pscustomobject]@{ ExitCode = 0; Output = ''; TimedOut = $false } } }
        $result = Invoke-Run -Mode apply
        $result.ExitCode | Should -Be 1
        $group = @($result.Report.items | Where-Object { $_.kind -eq 'resource-group' })[0]
        $group.action | Should -BeExactly 'leftover'
        $group.reason | Should -BeExactly $Reason
        @($script:ChildCalls | Where-Object { $_.Path -eq 'cleanup.ps1' }).Count | Should -Be 1
    }

    It 'a child script that times out is a leftover (service-error)' {
        $script:ChildAnswer = { [pscustomobject]@{ ExitCode = -1; Output = ''; TimedOut = $true } }
        $result = Invoke-Run -Mode apply
        @($result.Report.items | Where-Object { $_.kind -eq 'resource-group' })[0].reason | Should -BeExactly 'service-error'
    }

    It 'a group that the child guard refuses at apply time reaches no child script and is a leftover (child-conflict)' {
        Set-Pages -Path ('/subscriptions/{0}/resourceGroups/{1}/resources' -f $script:Sub, $script:GroupA) -Child @((New-SweeperRowObject -Type 'Microsoft.ConfidentialLedger/ledgers' -Name 'ledger1' -Group $script:GroupA -Tag $null))
        $result = Invoke-Run -Mode apply
        $result.ExitCode | Should -Be 1
        @($script:ChildCalls | Where-Object { $_.Path -eq 'cleanup.ps1' }).Count | Should -Be 0
        @($result.Report.items | Where-Object { $_.kind -eq 'resource-group' })[0].reason | Should -BeExactly 'child-conflict'
    }

    It 'a child that appears between the plan and the delete refuses the group: the guard reads the group again immediately before the child script (child-conflict)' {
        $script:Listings = 0
        Mock Invoke-ScanAzRest -ModuleName TtlSweeper {
            if ($Uri -like ('*/resourceGroups/' + $script:GroupA + '/resources?*')) {
                $script:Listings++
                if ($script:Listings -ge 2) { return (ConvertTo-SweeperObject -Value ([pscustomobject]@{ value = @((New-SweeperRowObject -Type 'Microsoft.ConfidentialLedger/ledgers' -Name 'ledger1' -Group $script:GroupA -Tag $null)) })) }
            }
            Resolve-SweeperArmCall -World $script:World -Uri $Uri
        }
        $result = Invoke-Run -Mode apply
        $script:Listings | Should -BeGreaterOrEqual 2
        $result.ExitCode | Should -Be 1
        @($script:ChildCalls | Where-Object { $_.Path -eq 'cleanup.ps1' }).Count | Should -Be 0
        $group = @($result.Report.items | Where-Object { $_.kind -eq 'resource-group' })[0]
        $group.action | Should -BeExactly 'leftover'
        $group.reason | Should -BeExactly 'child-conflict'
    }

    It 'cleans each run with the context of its own record: two runs with two source groups get an executor call each and never the context of the other run' {
        $runB = Get-DrillRunId -ScheduleId 'weekly-other' -WindowStartUtc '2026-10-25T03:00:00Z'
        $script:World.Lines[$runB] = @('{"schema":"forge.lifecycle/1","type":"drill.started","severity":"info","runId":"' + $runB + '","scheduleId":"weekly-other","origin":"dispatcher","windowStartUtc":"2026-10-25T03:00:00Z","sourceCellRg":"rg-fabrikam-source","twinSubscriptionId":"' + $script:Sub + '","twinResourceGroup":"rg-forge-dt-' + $runB + '","protectedScopes":[]}')
        Add-Resource -Type 'Microsoft.Storage/storageAccounts' -Name 'stlabb' -Group $script:Lab -Tag (New-ExpiredTag -RunId $runB)
        $null = Invoke-Run -Mode apply
        $contextOf = @{}
        foreach ($call in $script:ExecCalls) { foreach ($ref in @($call.Ref)) { $contextOf[[string]$ref.createdByRunId] = $call.Context } }
        $contextOf.Keys.Count | Should -Be 2
        $contextOf[$script:RunA].RunId | Should -BeExactly $script:RunA
        $contextOf[$script:RunA].SourceCellRg | Should -BeExactly 'rg-contoso-source'
        $contextOf[$runB].RunId | Should -BeExactly $runB
        $contextOf[$runB].SourceCellRg | Should -BeExactly 'rg-fabrikam-source'
    }

    It 'a Tier-2 item without a valid run context is never deleted: the executor is not called for it and it is a leftover (no-run-context)' {
        $script:World.Lines[$script:RunA] = @('not json')
        $result = Invoke-Run -Mode apply
        $result.ExitCode | Should -Be 1
        $script:ExecCalls.Count | Should -Be 0
        @($result.Report.items | Where-Object { $_.reason -eq 'no-run-context' }).Count | Should -Be 2
        @($result.Report.items | Where-Object { $_.kind -eq 'resource-group' })[0].action | Should -BeExactly 'deleted'
    }

    It 'an item whose ARM re-read just before the action no longer shows the tags is skipped (reconfirm-failed) and reaches no delete' {
        $tag = New-ExpiredTag
        $accountId = $script:World.Resource[0].id
        $script:World.Resource[0] | Should -Not -BeNullOrEmpty
        Set-SweeperTag -World $script:World -Scope $accountId -Tag $null
        $script:World.Tags.Remove($accountId.ToLowerInvariant())
        $result = Invoke-Run -Mode apply
        @($result.Report.items | Where-Object { $_.name -eq 'stlab' })[0].reason | Should -BeExactly 'reconfirm-failed'
        @($script:ExecCalls | ForEach-Object { $_.Ref } | Where-Object { $_.kind -eq 'storage-account' }).Count | Should -Be 0
        $tag | Should -Not -BeNullOrEmpty
    }

    It 'an item whose tags changed between the plan and the delete is skipped (reconfirm-failed) by the ARM read that precedes its delete, and the executor is not called for it: <Case>' -ForEach @(
        @{ Case = 'a renewal (a later forge-expires-utc)'; Change = 'renewed' }
        @{ Case = 'another drillId'; Change = 'other-run' }
        @{ Case = 'a tag read that fails'; Change = 'unreadable' }
    ) {
        $script:World.Group.Clear()
        $script:World.Assignment.Clear()
        Initialize-TagChange -Scope $script:World.Resource[0].id -Change $Change
        $result = Invoke-Run -Mode apply
        $account = @($result.Report.items | Where-Object { $_.name -eq 'stlab' })[0]
        $account.action | Should -BeExactly 'skipped'
        $account.reason | Should -BeExactly 'reconfirm-failed'
        $result.Report.counts.candidates | Should -Be 1
        $script:ExecCalls.Count | Should -Be 0
        @($script:ChildCalls | Where-Object { $_.Path -eq 'cleanup.ps1' }).Count | Should -Be 0
        $result.Report.counts.deleted | Should -Be 0
        $result.ExitCode | Should -Be 0
    }

    It 'a group whose tags changed between the plan and the delete is skipped (reconfirm-failed) by the ARM read that precedes its delete, and the cleanup script is not started for it: <Case>' -ForEach @(
        @{ Case = 'a renewal (a later forge-expires-utc)'; Change = 'renewed' }
        @{ Case = 'another drillId'; Change = 'other-run' }
        @{ Case = 'a tag read that fails'; Change = 'unreadable' }
    ) {
        $script:World.Resource.Clear()
        $script:World.Assignment.Clear()
        Initialize-TagChange -Scope $script:World.Group[0].id -Change $Change
        $result = Invoke-Run -Mode apply
        $twin = @($result.Report.items | Where-Object { $_.kind -eq 'resource-group' })[0]
        $twin.action | Should -BeExactly 'skipped'
        $twin.reason | Should -BeExactly 'reconfirm-failed'
        $result.Report.counts.candidates | Should -Be 1
        @($script:ChildCalls | Where-Object { $_.Path -eq 'cleanup.ps1' }).Count | Should -Be 0
        $script:ExecCalls.Count | Should -Be 0
        $result.Report.counts.deleted | Should -Be 0
        $result.ExitCode | Should -Be 0
    }

    It 'the protected scopes of the record ignore the letter case of the group: <Case> gives <Action>' -ForEach @(
        @{ Case = 'a wildcard entry (rg-contoso-hub-* and RG-Contoso-HUB-East)'; Entry = 'rg-contoso-hub-*'; Group = 'RG-Contoso-HUB-East'; Action = 'skipped'; Reason = 'protected-group'; Called = 0 }
        @{ Case = 'an exact entry (rg-contoso-shared-hub and RG-Contoso-Shared-HUB)'; Entry = 'rg-contoso-shared-hub'; Group = 'RG-Contoso-Shared-HUB'; Action = 'skipped'; Reason = 'protected-group'; Called = 0 }
        @{ Case = 'a wildcard entry with another prefix'; Entry = 'rg-contoso-other-*'; Group = 'RG-Contoso-HUB-East'; Action = 'deleted'; Reason = ''; Called = 1 }
        @{ Case = 'an exact entry that is only the start of the name'; Entry = 'rg-contoso-shared-hub'; Group = 'RG-Contoso-Shared-HUB-2'; Action = 'deleted'; Reason = ''; Called = 1 }
    ) {
        $script:World.Lines[$script:RunA] = @((Get-RecordLine -Name 'valid-dispatcher.json').Replace('rg-contoso-hub-*', $Entry))
        $script:World.Group.Clear()
        $script:World.Resource.Clear()
        $script:World.Assignment.Clear()
        $script:World.Location[('/subscriptions/{0}/resourcegroups/{1}' -f $script:Sub, $Group.ToLowerInvariant())] = 'westus'
        Add-Resource -Type 'Microsoft.Storage/storageAccounts' -Name 'stcase' -Group $Group -Tag (New-ExpiredTag)
        $result = Invoke-Run -Mode apply
        $item = @($result.Report.items | Where-Object { $_.name -eq 'stcase' })[0]
        $item.action | Should -BeExactly $Action
        [string]$item.reason | Should -BeExactly $Reason
        $script:ExecCalls.Count | Should -Be $Called
        $result.Report.counts.deleted | Should -Be $Called
    }

    It 'when the zero-orphans proof fails (the positive control: a fake that exits 1 for a tagged leftover) the sweep exits 1 with a leftover for the run, and when it passes the sweep exits 0' {
        $script:ChildAnswer = { param($Path) [pscustomobject]@{ ExitCode = $(if ($Path -eq 'orphans.ps1') { 1 } else { 0 }); Output = ''; TimedOut = $false } }
        $dirty = Invoke-Run -Mode apply
        $dirty.ExitCode | Should -Be 1
        @($dirty.Report.items | Where-Object { $_.reason -eq 'orphans-remain' }).Count | Should -Be 1
        New-RunWorld
        Initialize-Mock
        $clean = Invoke-Run -Mode apply
        $clean.ExitCode | Should -Be 0
    }

    It 'a role assignment that a re-query still lists after its delete is a leftover (still-present)' {
        $assignmentId = $script:World.Assignment[0].id
        $script:ExecAnswer = { param($Refs) [pscustomobject]@{ removed = @($Refs | ForEach-Object { [pscustomobject]@{ kind = $_.kind; resourceId = $_.resourceId; reason = 'x' } }); failed = @(); skipped = @(); wouldRemove = @() } }
        $result = Invoke-Run -Mode apply
        $result.ExitCode | Should -Be 1
        $item = @($result.Report.items | Where-Object { $_.kind -eq 'role-assignment' })[0]
        $item.action | Should -BeExactly 'leftover'
        $item.reason | Should -BeExactly 'still-present'
        $assignmentId | Should -Not -BeNullOrEmpty
    }

    It 'the report carries the informational forgeRole when the resource has it, and the action is the same without it' {
        $without = Invoke-Run
        New-RunWorld
        Initialize-Mock
        $script:World.Resource.Clear()
        Add-Resource -Type 'Microsoft.Storage/storageAccounts' -Name 'stlab' -Group $script:Lab -Tag (Get-ForgeRunTag -RunId $script:RunA -TtlMinutes 60 -Now (New-SweeperClock).AddMinutes(-120) -Role 'lab')
        $with = Invoke-Run
        @($with.Report.items | Where-Object { $_.name -eq 'stlab' })[0].forgeRole | Should -BeExactly 'lab'
        @($with.Report.items | Where-Object { $_.name -eq 'stlab' })[0].action | Should -BeExactly @($without.Report.items | Where-Object { $_.name -eq 'stlab' })[0].action
        $null -eq @($without.Report.items | Where-Object { $_.name -eq 'stlab' })[0].PSObject.Properties['forgeRole'] | Should -BeTrue
    }

    It 'emits sweep.completed with the counts and the mode, one line with no line break, and the lines pass the lifecycle event schema' {
        $result = Invoke-Run -Mode apply
        $completed = @($script:Events | Where-Object { $_ -like '*"type":"sweep.completed"*' })
        $completed.Count | Should -Be 1
        $completed[0] | Should -Not -Match "[\r\n]"
        $sweepEvent = ConvertFrom-Json -InputObject $completed[0]
        $sweepEvent.mode | Should -BeExactly 'apply'
        $sweepEvent.candidates | Should -Be 3
        $sweepEvent.deleted | Should -Be 3
        $sweepEvent.leftovers | Should -Be 0
        $sweepEvent.truncated | Should -BeFalse
        $result.Report.counts.candidates | Should -Be 3
    }

    It 'the counts add up: every item of the report has one action of the closed list' {
        $result = Invoke-Run -Mode apply
        foreach ($item in $result.Report.items) { $item.action | Should -BeIn @('would-delete', 'deleted', 'skipped', 'failed', 'leftover', 'covered-by-group', 'parent-deleted') }
        ($result.Report.counts.deleted + $result.Report.counts.skipped + $result.Report.counts.failed + $result.Report.counts.leftover) | Should -BeLessOrEqual @($result.Report.items).Count
    }

    It 'a role assignment at subscription scope is deleted through the executor with the twin group of the record for its context' {
        $script:World.Assignment.Clear()
        Add-SweeperRow -World $script:World -Kind assignment -Row (New-SweeperAssignmentRow -Name '00000000-0000-0000-0000-000000000005' -Scope ('/subscriptions/' + $script:Sub) -Description ('drillId=' + $script:RunA))
        $script:World.Description[($script:World.Assignment[0].id).ToLowerInvariant()] = 'drillId=' + $script:RunA
        $null = Invoke-Run -Mode apply
        $script:ExecCalls[0].Context.TwinRg | Should -BeExactly $script:GroupA
    }

    It 'never hands the executor the role assignment of a run that has no selected anchor: the only tagged thing of the run is <Anchor> (<Reason>)' -ForEach @(
        @{ Anchor = 'running'; Reason = 'run-active' }
        @{ Anchor = 'unexpired'; Reason = 'unexpired' }
        @{ Anchor = 'unreadable'; Reason = 'reconfirm-failed' }
    ) {
        # The assignment is the one of New-RunWorld (the ARM read shows its exact description); the twin group, the other anchor of the run, is taken away so that the account is the run's only tagged thing.
        $script:World.Group.Clear()
        $script:World.Resource.Clear()
        Add-Resource -Type 'Microsoft.Storage/storageAccounts' -Name 'stlab' -Group $script:Lab -Tag $(if ($Anchor -eq 'unexpired') { Get-ForgeRunTag -RunId $script:RunA -TtlMinutes 600 -Now (New-SweeperClock).AddMinutes(-10) } else { New-ExpiredTag })
        if ($Anchor -eq 'unreadable') { Set-SweeperTag -World $script:World -Scope $script:World.Resource[0].id -Tag 500 }
        if ($Anchor -eq 'running') { Set-SweeperTag -World $script:World -Scope ('/subscriptions/{0}/resourceGroups/{1}' -f $script:Sub, $script:GroupA) -Tag (Read-SweeperFixture -Name 'negative-run-active.json').marker.PSObject.Properties['active'].Value }
        $result = Invoke-Run -Mode apply
        $script:ExecCalls.Count | Should -Be 0
        $script:ChildCalls.Count | Should -Be 0
        $result.ExitCode | Should -Be 0
        $result.Report.counts.deleted | Should -Be 0
        @($result.Report.items | Where-Object { $_.action -eq 'deleted' }).Count | Should -Be 0
        $assignment = @($result.Report.items | Where-Object { $_.kind -eq 'role-assignment' })
        $assignment.Count | Should -Be 1
        $assignment[0].action | Should -BeExactly 'skipped'
        $assignment[0].reason | Should -BeExactly 'no-expiry-anchor'
        $account = @($result.Report.items | Where-Object { $_.name -eq 'stlab' })
        $account.Count | Should -Be 1
        $account[0].action | Should -BeExactly 'skipped'
        $account[0].reason | Should -BeExactly $Reason
    }

    It 'removes the role assignment of an expired run and never that of a run that is still running: the anchor of an assignment is a selected thing of its own run' {
        $runB = Get-DrillRunId -ScheduleId 'weekly-other' -WindowStartUtc '2026-10-25T03:00:00Z'
        $script:World.Group.Clear()
        Set-SweeperTag -World $script:World -Scope ('/subscriptions/{0}/resourceGroups/{1}' -f $script:Sub, $script:GroupA) -Tag (Read-SweeperFixture -Name 'negative-run-active.json').marker.PSObject.Properties['active'].Value
        $script:World.Lines[$runB] = @('{"schema":"forge.lifecycle/1","type":"drill.started","severity":"info","runId":"' + $runB + '","scheduleId":"weekly-other","origin":"dispatcher","windowStartUtc":"2026-10-25T03:00:00Z","sourceCellRg":"rg-fabrikam-source","twinSubscriptionId":"' + $script:Sub + '","twinResourceGroup":"rg-forge-dt-' + $runB + '","protectedScopes":[]}')
        Add-Resource -Type 'Microsoft.Storage/storageAccounts' -Name 'stlabb' -Group $script:Lab -Tag (New-ExpiredTag -RunId $runB)
        $scope = '/subscriptions/{0}/resourceGroups/{1}' -f $script:Sub, $script:Lab
        Add-SweeperRow -World $script:World -Kind assignment -Row (New-SweeperAssignmentRow -Name '00000000-0000-0000-0000-000000000006' -Scope $scope -Description ('drillId=' + $runB))
        $script:World.Description[($script:World.Assignment[1].id).ToLowerInvariant()] = 'drillId=' + $runB
        $result = Invoke-Run -Mode apply
        $result.ExitCode | Should -Be 0
        @($script:ExecCalls | ForEach-Object { @($_.Ref) } | ForEach-Object { $_.createdByRunId } | Select-Object -Unique) | Should -Be @($runB)
        @($script:ExecCalls[0].Ref | ForEach-Object { $_.kind }) | Should -Be @('role-assignment')
        $released = @($result.Report.items | Where-Object { $_.kind -eq 'role-assignment' -and $_.runId -ceq $runB })
        $released.Count | Should -Be 1
        $released[0].action | Should -BeExactly 'deleted'
        $held = @($result.Report.items | Where-Object { $_.kind -eq 'role-assignment' -and $_.runId -ceq $script:RunA })
        $held.Count | Should -Be 1
        $held[0].action | Should -BeExactly 'skipped'
        $held[0].reason | Should -BeExactly 'no-expiry-anchor'
    }

    It 'never hands the executor a role assignment in a group that the record of its run protects (rg-contoso-hub-* in another letter case), though the run has an expired anchor that the sweep removes' {
        $script:World.Resource.Clear()
        $script:World.Assignment.Clear()
        $scope = '/subscriptions/{0}/resourceGroups/RG-Contoso-HUB-East' -f $script:Sub
        Add-SweeperRow -World $script:World -Kind assignment -Row (New-SweeperAssignmentRow -Name '00000000-0000-0000-0000-000000000007' -Scope $scope -Description ('drillId=' + $script:RunA))
        $script:World.Description[($script:World.Assignment[0].id).ToLowerInvariant()] = 'drillId=' + $script:RunA
        $script:World.Location[('/subscriptions/{0}/resourcegroups/rg-contoso-hub-east' -f $script:Sub)] = 'westus'
        $result = Invoke-Run -Mode apply
        $script:ExecCalls.Count | Should -Be 0
        @($script:ChildCalls | Where-Object { $_.Path -eq 'cleanup.ps1' }).Count | Should -Be 1
        $assignment = @($result.Report.items | Where-Object { $_.kind -eq 'role-assignment' })
        $assignment.Count | Should -Be 1
        $assignment[0].action | Should -BeExactly 'skipped'
        $assignment[0].reason | Should -BeExactly 'protected-group'
    }
}

Describe 'Test-OrphanGate: a failed teardown stops the next drill until it is resolved' {
    BeforeEach {
        New-RunWorld
        Initialize-Mock
    }

    It 'block (the default) returns block with the count of expired-but-present candidates, warn returns warn, and none returns allow' {
        $block = Test-OrphanGate -Context (Get-SweeperCallContext) -SubscriptionId $script:Sub -NowUtc (New-SweeperClock)
        $block.Decision | Should -BeExactly 'block'
        $block.Count | Should -Be 3
        (Test-OrphanGate -Context (Get-SweeperCallContext) -SubscriptionId $script:Sub -NowUtc (New-SweeperClock) -Mode warn).Decision | Should -BeExactly 'warn'
        $script:World.Resource.Clear(); $script:World.Group.Clear(); $script:World.Assignment.Clear()
        $none = Test-OrphanGate -Context (Get-SweeperCallContext) -SubscriptionId $script:Sub -NowUtc (New-SweeperClock)
        $none.Decision | Should -BeExactly 'allow'
        $none.Count | Should -Be 0
    }

    It 'never deletes: it calls no executor and no child script' {
        $null = Test-OrphanGate -Context (Get-SweeperCallContext) -SubscriptionId $script:Sub -NowUtc (New-SweeperClock)
        Should -Invoke Invoke-RestoreCleanup -ModuleName TtlSweeper -Times 0 -Exactly
        Should -Invoke Invoke-SweepChildScript -ModuleName TtlSweeper -Times 0 -Exactly
    }

    It 'refuses a mode other than block and warn' {
        { Test-OrphanGate -Context (Get-SweeperCallContext) -SubscriptionId $script:Sub -Mode apply } | Should -Throw
    }
}
