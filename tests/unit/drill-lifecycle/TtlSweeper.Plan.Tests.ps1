#Requires -Version 7.4

# The TtlSweeper tests, part 2: the child guard, the run context and the plan (a split of the TtlSweeper tests by Describe; the first part is TtlSweeper.Tests.ps1). Every answer of Azure is a
# mocked wrapper: the shapes are documented (Learn: Resource Groups - Get, Resources - List By Resource Group, Backup Protected Items - List, Backup Instances - List)
# or synthetic, never measured.

BeforeDiscovery {
    $root = Join-Path $PSScriptRoot '..' '..' 'drill-lifecycle' 'fixtures' 'sweeper'
    $count = { param($Name, $Member) @((ConvertFrom-Json -InputObject ([System.IO.File]::ReadAllText((Join-Path $root $Name)))).$Member).Count }
    $script:NeverRow = @(0..((& $count 'negative-child-never-sweep-type.json' 'cases') - 1) | ForEach-Object { @{ Index = $_ } })
    $script:WorkspaceRow = @(0..((& $count 'negative-child-foreign-workspace.json' 'cases') - 1) | ForEach-Object { @{ Index = $_ } })
    $script:ItemsRow = @(0..((& $count 'negative-child-vault-with-items.json' 'cases') - 1) | ForEach-Object { @{ Index = $_ } })
    $script:BlindRow = @(0..((& $count 'negative-child-vault-unreadable.json' 'cases') - 1) | ForEach-Object { @{ Index = $_ } })
    $script:LinkRow = @(0..((& $count 'negative-child-enumeration-failed.json' 'links') - 1) | ForEach-Object { @{ Index = $_ } })
    $script:ForgedRow = @(
        @{ File = 'forged-run-id'; Reason = 'forged-run-id' }
        @{ File = 'forged-twin-group'; Reason = 'forged-twin-group' }
        @{ File = 'forged-claim-future'; Reason = 'forged-claim-time' }
        @{ File = 'forged-claim-before-window'; Reason = 'forged-claim-time' }
        @{ File = 'forged-source-group'; Reason = 'forged-source-group' }
    )
    $script:MalformedRow = @('malformed-extra-property.json', 'malformed-wrong-type.json', 'malformed-invalid-json.txt' | ForEach-Object { @{ File = $_ } })
}

BeforeAll {
    $script:RepoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..' '..' '..')).Path
    . (Join-Path $script:RepoRoot 'tests' 'drill-lifecycle' 'fixtures' 'sweeper' 'TestKit.ps1')
    $script:ModulesBefore = @(Get-Module -All | ForEach-Object { $_.Name })
    Import-Module (Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'lib' 'DrillLifecycle.Common.psm1')
    Import-Module (Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'lib' 'ForgeRunTag.psm1')
    Import-Module (Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'lib' 'TtlSweeper.psm1') -Force
    $script:RunA = 'dr-20261025-62a956fd'
    $script:GroupA = 'rg-forge-dt-dr-20261025-62a956fd'
    $script:ScopeA = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/' + $script:GroupA

    function New-ExpiredTag { [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'A helper of a test: it builds a value in memory.')] param([string]$RunId = 'dr-20261025-62a956fd', [int]$ExpiredMinutes = 60) Get-ForgeRunTag -RunId $RunId -TtlMinutes 60 -Now (New-SweeperClock).AddMinutes(-60 - $ExpiredMinutes) }
    function Get-RecordLine { param([string]$Name) ([System.IO.File]::ReadAllText((Get-SweeperFixturePath -Name ('run-context/' + $Name))).Trim()) }
    function Set-ResourcePages {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'A helper of a test: it changes a fake in memory.')]
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseSingularNouns', '', Justification = 'It sets the pages of one list.')]
        # The pages of a list that the fake ARM answers, with a nextLink on every page but the last (the link holds the ARM host: the committed fixture holds <host-1>, mapped here).
        param($World, [string]$Path, [object[]]$Child, [int]$PerPage = 1)
        $pages = [System.Collections.Generic.List[object]]::new()
        $count = [System.Math]::Max(1, [int][System.Math]::Ceiling($Child.Count / $PerPage))
        for ($page = 0; $page -lt $count; $page++) {
            $slice = @($Child | Select-Object -Skip ($page * $PerPage) -First $PerPage)
            $body = [ordered]@{ value = $slice }
            if ($page -lt $count - 1) { $body['nextLink'] = 'https://management.azure.com' + $Path + '?api-version=' + (Get-DrillApiVersion -Name 'resourceList') + '&$skiptoken=p' + ($page + 1) }
            $pages.Add((ConvertTo-SweeperObject -Value ([pscustomobject]$body)))
        }
        $World.Pages[$Path.ToLowerInvariant()] = $pages.ToArray()
    }
    function Get-GroupListPath { param([string]$Group) ('/subscriptions/{0}/resourceGroups/{1}/resources' -f $script:SweeperSubscription, $Group) }
    function Initialize-Mock {
        Mock Invoke-ScanAzRest -ModuleName TtlSweeper { Resolve-SweeperArmCall -World $script:World -Uri $Uri }
        Mock Invoke-ScanAzGraph -ModuleName TtlSweeper { Resolve-SweeperGraph -World $script:World -Query $Query }
        Mock Invoke-ScanLogQuery -ModuleName TtlSweeper { $script:LogQuery = $Query; Resolve-SweeperLog -World $script:World -Query $Query }
        Mock Invoke-ScanAzRest -ModuleName StageOrchestrator { throw 'the network list is not read in a test' }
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

Describe 'Get-GroupChildGuard: the whole-group delete stays, but only after the children are listed to the end and none conflicts' {
    BeforeEach {
        $script:World = New-SweeperWorld
        $script:Context = Get-SweeperCallContext
        Initialize-Mock
        & ([scriptblock]::Create('$null = 0'))
        $module = Get-Module TtlSweeper
        & $module { $script:RetryDelaySeconds = 0 }
    }

    It 'allows a group whose children are untagged (a legacy twin: untagged children go with the group by design)' {
        $children = @(
            (New-SweeperRowObject -Type 'Microsoft.Storage/storageAccounts' -Name 'stuntagged' -Group $script:GroupA -Tag $null)
            (New-SweeperRowObject -Type 'Microsoft.Network/virtualNetworks' -Name 'vnetuntagged' -Group $script:GroupA -Tag ([pscustomobject]@{}))
        )
        Set-ResourcePages -World $script:World -Path (Get-GroupListPath -Group $script:GroupA) -Child $children -PerPage 1
        $result = Get-GroupChildGuard -Context $script:Context -SubscriptionId $script:SweeperSubscription -ResourceGroup $script:GroupA -DrillId $script:RunA
        $result.Allowed | Should -BeTrue
        $result.ChildCount | Should -Be 2
        @($script:World.Calls | Where-Object { $_ -like 'arm *skiptoken*' -or $_ -like 'arm */resources*' }).Count | Should -Be 2
    }

    It 'allows children that carry this run''s drillId (the tags come from Get-ForgeRunTag), a Recovery Services vault and a Backup vault with no items, and a workspace tagged with this run''s drillId' {
        $tag = New-ExpiredTag
        $vaultPath = '/subscriptions/{0}/resourceGroups/{1}/providers/Microsoft.RecoveryServices/vaults/rsvempty' -f $script:SweeperSubscription, $script:GroupA
        $backupPath = '/subscriptions/{0}/resourceGroups/{1}/providers/Microsoft.DataProtection/backupVaults/bvempty' -f $script:SweeperSubscription, $script:GroupA
        $children = @(
            (New-SweeperRowObject -Type 'Microsoft.Storage/storageAccounts' -Name 'stsame' -Group $script:GroupA -Tag $tag)
            (New-SweeperRowObject -Type 'Microsoft.RecoveryServices/vaults' -Name 'rsvempty' -Group $script:GroupA -Tag $null)
            (New-SweeperRowObject -Type 'Microsoft.DataProtection/backupVaults' -Name 'bvempty' -Group $script:GroupA -Tag $null)
            (New-SweeperRowObject -Type 'Microsoft.OperationalInsights/workspaces' -Name 'lawmine' -Group $script:GroupA -Tag $tag)
        )
        Set-ResourcePages -World $script:World -Path (Get-GroupListPath -Group $script:GroupA) -Child $children -PerPage 4
        Set-ResourcePages -World $script:World -Path ($vaultPath + '/backupProtectedItems') -Child @() -PerPage 1
        Set-ResourcePages -World $script:World -Path ($backupPath + '/backupInstances') -Child @() -PerPage 1
        (Get-GroupChildGuard -Context $script:Context -SubscriptionId $script:SweeperSubscription -ResourceGroup $script:GroupA -DrillId $script:RunA).Allowed | Should -BeTrue
    }

    It 'refuses a child that carries another run''s drillId and reads the group to the end first' {
        $fixture = Read-SweeperFixture -Name 'negative-child-another-drill-id.json'
        Set-ResourcePages -World $script:World -Path (Get-GroupListPath -Group $script:GroupA) -Child @($fixture.children) -PerPage 1
        $result = Get-GroupChildGuard -Context $script:Context -SubscriptionId $script:SweeperSubscription -ResourceGroup $script:GroupA -DrillId $script:RunA
        $result.Allowed | Should -BeFalse
        $result.Reason | Should -BeExactly 'child-conflict'
        $result.Detail | Should -BeExactly 'another-drill-id'
    }

    It 'refuses a never-sweep type whatever its tags: negative-child-never-sweep-type case <Index>' -ForEach $script:NeverRow {
        $fixture = Read-SweeperFixture -Name 'negative-child-never-sweep-type.json'
        Set-ResourcePages -World $script:World -Path (Get-GroupListPath -Group $script:GroupA) -Child @(@($fixture.cases)[$Index].child) -PerPage 1
        $result = Get-GroupChildGuard -Context $script:Context -SubscriptionId $script:SweeperSubscription -ResourceGroup $script:GroupA -DrillId $script:RunA
        $result.Allowed | Should -BeFalse
        $result.Detail | Should -BeExactly 'never-sweep-type'
    }

    It 'refuses a key vault even when it carries this run''s drillId' {
        $tag = New-ExpiredTag
        Set-ResourcePages -World $script:World -Path (Get-GroupListPath -Group $script:GroupA) -Child @((New-SweeperRowObject -Type 'Microsoft.KeyVault/vaults' -Name 'kvmine' -Group $script:GroupA -Tag $tag))
        (Get-GroupChildGuard -Context $script:Context -SubscriptionId $script:SweeperSubscription -ResourceGroup $script:GroupA -DrillId $script:RunA).Detail | Should -BeExactly 'never-sweep-type'
    }

    It 'refuses a workspace that does not carry this run''s drillId: negative-child-foreign-workspace case <Index>' -ForEach $script:WorkspaceRow {
        $fixture = Read-SweeperFixture -Name 'negative-child-foreign-workspace.json'
        Set-ResourcePages -World $script:World -Path (Get-GroupListPath -Group $script:GroupA) -Child @(@($fixture.cases)[$Index].child) -PerPage 1
        $result = Get-GroupChildGuard -Context $script:Context -SubscriptionId $script:SweeperSubscription -ResourceGroup $script:GroupA -DrillId $script:RunA
        $result.Allowed | Should -BeFalse
        $result.Detail | Should -BeIn @('foreign-workspace', 'another-drill-id')
    }

    It 'refuses a vault with protected items: negative-child-vault-with-items case <Index> (documented shape, synthetic values)' -ForEach $script:ItemsRow {
        $fixture = Read-SweeperFixture -Name 'negative-child-vault-with-items.json'
        $case = @($fixture.cases)[$Index]
        Set-ResourcePages -World $script:World -Path (Get-GroupListPath -Group $script:GroupA) -Child @($case.vault) -PerPage 1
        $suffix = $(if ($case.vault.type -like '*RecoveryServices*') { '/backupProtectedItems' } else { '/backupInstances' })
        $itemsPath = $case.vault.id + $suffix
        $first = ConvertTo-SweeperObject -Value $case.items
        if ($null -ne $first.PSObject.Properties['nextLink']) {
            $versionName = $(if ($case.vault.type -like '*RecoveryServices*') { 'recoveryServicesItems' } else { 'dataProtectionInstances' })
            $first.nextLink = 'https://management.azure.com' + $itemsPath + '?api-version=' + (Get-DrillApiVersion -Name $versionName) + '&$skipToken=p1'
            $script:World.Pages[$itemsPath.ToLowerInvariant()] = @($first, (ConvertTo-SweeperObject -Value $case.nextItems))
        }
        else { $script:World.Pages[$itemsPath.ToLowerInvariant()] = @($first) }
        $result = Get-GroupChildGuard -Context $script:Context -SubscriptionId $script:SweeperSubscription -ResourceGroup $script:GroupA -DrillId $script:RunA
        $result.Allowed | Should -BeFalse
        $result.Detail | Should -BeExactly 'vault-has-items'
    }

    It 'refuses a vault whose item list cannot be read (an unreadable list counts as items): case <Index> of both kinds of vault' -ForEach $script:BlindRow {
        $fixture = Read-SweeperFixture -Name 'negative-child-vault-unreadable.json'
        $case = @($fixture.cases)[$Index]
        foreach ($vault in @($fixture.vault, $fixture.backupVault)) {
            $script:World = New-SweeperWorld
            Set-ResourcePages -World $script:World -Path (Get-GroupListPath -Group $script:GroupA) -Child @($vault) -PerPage 1
            $itemsPath = $vault.id + $(if ($vault.type -like '*RecoveryServices*') { '/backupProtectedItems' } else { '/backupInstances' })
            if ($null -ne $case.answer.PSObject.Properties['status']) { $script:World.Pages[$itemsPath.ToLowerInvariant()] = [int]$case.answer.status }
            else {
                $body = $case.answer.body
                if ($null -ne $body -and $null -ne $body.PSObject.Properties['nextLink']) { $body.nextLink = $body.nextLink.Replace('<host-2>', 'elsewhere.example') }
                $script:World.Pages[$itemsPath.ToLowerInvariant()] = @($body)
            }
            $result = Get-GroupChildGuard -Context $script:Context -SubscriptionId $script:SweeperSubscription -ResourceGroup $script:GroupA -DrillId $script:RunA
            $result.Allowed | Should -BeFalse
            $result.Detail | Should -BeExactly 'vault-unreadable'
        }
    }

    It 'refuses a group whose listing cannot be read: an error, a missing list, a page without value, a nextLink that cannot be followed (case <Index>)' -ForEach $script:LinkRow {
        $fixture = Read-SweeperFixture -Name 'negative-child-enumeration-failed.json'
        $link = @($fixture.links)[$Index].nextLink.Replace('<host-1>', 'management.azure.com').Replace('<host-2>', 'elsewhere.example')
        $path = Get-GroupListPath -Group $script:GroupA
        $first = ConvertTo-SweeperObject -Value $fixture.firstPage
        $first | Add-Member -NotePropertyName nextLink -NotePropertyValue $link
        $script:World.Pages[$path.ToLowerInvariant()] = @($first, (ConvertTo-SweeperObject -Value ([pscustomobject]@{ value = @() })))
        $result = Get-GroupChildGuard -Context $script:Context -SubscriptionId $script:SweeperSubscription -ResourceGroup $script:GroupA -DrillId $script:RunA
        $result.Allowed | Should -BeFalse
        $result.Detail | Should -BeExactly 'enumeration-failed'
    }

    It 'refuses a group whose listing fails with <Status>, and one whose first page has no value member' -ForEach @(@{ Status = 500 }, @{ Status = 403 }, @{ Status = 404 }) {
        if ($Status -ne 404) { $script:World.Pages[(Get-GroupListPath -Group $script:GroupA).ToLowerInvariant()] = $Status }
        (Get-GroupChildGuard -Context $script:Context -SubscriptionId $script:SweeperSubscription -ResourceGroup $script:GroupA -DrillId $script:RunA).Detail | Should -BeExactly 'enumeration-failed'
        $script:World.Pages[(Get-GroupListPath -Group $script:GroupA).ToLowerInvariant()] = @((ConvertTo-SweeperObject -Value ([pscustomobject]@{ unexpected = $true })))
        (Get-GroupChildGuard -Context $script:Context -SubscriptionId $script:SweeperSubscription -ResourceGroup $script:GroupA -DrillId $script:RunA).Detail | Should -BeExactly 'enumeration-failed'
    }

    It 'a nextLink that repeats a skip token (a chain that never ends) is refused, never followed for ever' {
        $path = Get-GroupListPath -Group $script:GroupA
        $link = 'https://management.azure.com' + $path + '?api-version=' + (Get-DrillApiVersion -Name 'resourceList') + '&$skiptoken=p0'
        $page = ConvertTo-SweeperObject -Value ([pscustomobject]@{ value = @(); nextLink = $link })
        $script:World.Pages[$path.ToLowerInvariant()] = @($page, $page)
        (Get-GroupChildGuard -Context $script:Context -SubscriptionId $script:SweeperSubscription -ResourceGroup $script:GroupA -DrillId $script:RunA).Detail | Should -BeExactly 'enumeration-failed'
        # The second page repeats the token of the first: the chain stops there, after two reads (the page cap is 500, so a loop that is not stopped would read far more).
        Should -Invoke Invoke-ScanAzRest -ModuleName TtlSweeper -Times 2 -Exactly -ParameterFilter { $Uri -like '*/resources?*' }
    }

    It 'retries throttling a few times and then goes on, and refuses throttling that outlasts the retries' {
        $path = (Get-GroupListPath -Group $script:GroupA).ToLowerInvariant()
        Set-ResourcePages -World $script:World -Path (Get-GroupListPath -Group $script:GroupA) -Child @()
        $script:Throttle = 2
        Mock Invoke-ScanAzRest -ModuleName TtlSweeper {
            if ($Uri -like '*/resources?*' -and $script:Throttle -gt 0) { $script:Throttle--; throw (New-SweeperArmError -Status 429) }
            Resolve-SweeperArmCall -World $script:World -Uri $Uri
        }
        (Get-GroupChildGuard -Context $script:Context -SubscriptionId $script:SweeperSubscription -ResourceGroup $script:GroupA -DrillId $script:RunA).Allowed | Should -BeTrue
        $script:Throttle = 99
        (Get-GroupChildGuard -Context $script:Context -SubscriptionId $script:SweeperSubscription -ResourceGroup $script:GroupA -DrillId $script:RunA).Detail | Should -BeExactly 'enumeration-failed'
        $path | Should -Not -BeNullOrEmpty
    }

    It 'refuses an input that is not a subscription, a group name or a run id before it reads anything' -ForEach @(
        @{ Sub = 'x'; Group = 'rg-a'; Run = 'dr-20261025-62a956fd' }
        @{ Sub = '00000000-0000-0000-0000-000000000000'; Group = 'rg a'; Run = 'dr-20261025-62a956fd' }
        @{ Sub = '00000000-0000-0000-0000-000000000000'; Group = 'rg-a'; Run = 'DR-20261025-62A956FD' }
    ) {
        (Get-GroupChildGuard -Context $script:Context -SubscriptionId $Sub -ResourceGroup $Group -DrillId $Run).Allowed | Should -BeFalse
        Should -Invoke Invoke-ScanAzRest -ModuleName TtlSweeper -Times 0 -Exactly
    }
}

Describe 'Test-RunContextRecord and Get-RunContextRecord: the run context that a Tier-2 deletion rests on' {
    BeforeEach {
        $script:World = New-SweeperWorld
        $script:Context = Get-SweeperCallContext
        $script:Now = New-SweeperClock
        Initialize-Mock
    }

    It 'accepts a dispatcher record, a runner record and the two together, and names the fields that the context is rebuilt from' -ForEach @(
        @{ Files = @('valid-dispatcher.json'); Origin = 'dispatcher' }
        @{ Files = @('valid-runner.json'); Origin = 'runner' }
        @{ Files = @('valid-dispatcher.json', 'valid-runner.json'); Origin = 'runner' }
    ) {
        $lines = @($Files | ForEach-Object { Get-RecordLine -Name $_ })
        $result = Test-RunContextRecord -RunId $script:RunA -Line $lines -SubscriptionId $script:SweeperSubscription -NowUtc $script:Now
        $result.Valid | Should -BeTrue
        $result.Record.RunId | Should -BeExactly $script:RunA
        $result.Record.SourceCellRg | Should -BeExactly 'rg-contoso-source'
        $result.Record.TwinResourceGroup | Should -BeExactly $script:GroupA
        $result.Record.TwinSubscriptionId | Should -BeExactly $script:SweeperSubscription
        @($result.Record.ProtectedScope) | Should -Be @('rg-contoso-hub-*')
        $result.Record.Origin | Should -BeExactly $Origin
    }

    It 'refuses a missing record: no line, and only a valid record of another run' {
        $none = Test-RunContextRecord -RunId $script:RunA -Line @() -SubscriptionId $script:SweeperSubscription -NowUtc $script:Now
        $none.Valid | Should -BeFalse
        $none.Reason | Should -BeExactly 'missing'
        $other = Test-RunContextRecord -RunId 'dr-20261025-cff21b4e' -Line @((Get-RecordLine -Name 'valid-dispatcher.json')) -SubscriptionId $script:SweeperSubscription -NowUtc $script:Now
        $other.Reason | Should -BeExactly 'missing'
        (Test-RunContextRecord -RunId $script:RunA -Line $null -SubscriptionId $script:SweeperSubscription -NowUtc $script:Now).Reason | Should -BeExactly 'missing'
    }

    It 'refuses a malformed record (invalid JSON, a schema failure, a wrong type, an extra property): <File>' -ForEach $script:MalformedRow {
        $text = ([System.IO.File]::ReadAllText((Get-SweeperFixturePath -Name ('run-context/' + $File)))).Trim()
        $result = Test-RunContextRecord -RunId $script:RunA -Line @($text) -SubscriptionId $script:SweeperSubscription -NowUtc $script:Now
        $result.Valid | Should -BeFalse
        $result.Reason | Should -BeExactly 'malformed'
    }

    It 'a malformed line next to a valid one fails closed (malformed), and so does a line that is not text of JSON at all' {
        $lines = @((Get-RecordLine -Name 'valid-dispatcher.json'), 'not json')
        (Test-RunContextRecord -RunId $script:RunA -Line $lines -SubscriptionId $script:SweeperSubscription -NowUtc $script:Now).Reason | Should -BeExactly 'malformed'
        (Test-RunContextRecord -RunId $script:RunA -Line @('[1,2]') -SubscriptionId $script:SweeperSubscription -NowUtc $script:Now).Reason | Should -BeExactly 'malformed'
        (Test-RunContextRecord -RunId $script:RunA -Line @('') -SubscriptionId $script:SweeperSubscription -NowUtc $script:Now).Reason | Should -BeExactly 'malformed'
    }

    It 'refuses a forged record: <File>' -ForEach $script:ForgedRow {
        $line = Get-RecordLine -Name ($File + '.json')
        $runId = $(if ($File -eq 'forged-run-id') { 'dr-20261025-00000000' } else { $script:RunA })
        $result = Test-RunContextRecord -RunId $runId -Line @($line) -SubscriptionId $script:SweeperSubscription -NowUtc $script:Now
        $result.Valid | Should -BeFalse
        $result.Reason | Should -BeExactly $Reason
    }

    It 'refuses a record whose twin subscription is not the sweeper''s own' {
        $other = ('0' * 8) + '-0000-0000-0000-' + ('0' * 11) + '1'
        $result = Test-RunContextRecord -RunId $script:RunA -Line @((Get-RecordLine -Name 'valid-dispatcher.json')) -SubscriptionId $other -NowUtc $script:Now
        $result.Reason | Should -BeExactly 'forged-subscription'
    }

    It 'compares the twin subscription ignoring letter case and refuses a claim in the future by one second and one before the window by one second' {
        $upperRunner = (Get-RecordLine -Name 'valid-runner.json')
        (Test-RunContextRecord -RunId $script:RunA -Line @($upperRunner) -SubscriptionId $script:SweeperSubscription -NowUtc ([datetime]::new(2026, 10, 25, 2, 0, 7, [System.DateTimeKind]::Utc))).Valid | Should -BeTrue
        (Test-RunContextRecord -RunId $script:RunA -Line @($upperRunner) -SubscriptionId $script:SweeperSubscription -NowUtc ([datetime]::new(2026, 10, 25, 2, 0, 6, [System.DateTimeKind]::Utc))).Reason | Should -BeExactly 'forged-claim-time'
    }

    It 'refuses two records for one run that disagree in a shared field, and accepts two that agree in all of them' {
        $pair = @((Get-RecordLine -Name 'valid-dispatcher.json'), (Get-RecordLine -Name 'disagree-source-group.json'))
        (Test-RunContextRecord -RunId $script:RunA -Line $pair -SubscriptionId $script:SweeperSubscription -NowUtc $script:Now).Reason | Should -BeExactly 'disagree'
        $scopes = @((Get-RecordLine -Name 'valid-dispatcher.json'), (Get-RecordLine -Name 'valid-dispatcher.json').Replace('rg-contoso-hub-*', 'rg-contoso-other-*'))
        (Test-RunContextRecord -RunId $script:RunA -Line $scopes -SubscriptionId $script:SweeperSubscription -NowUtc $script:Now).Reason | Should -BeExactly 'disagree'
        $window = @((Get-RecordLine -Name 'valid-runner.json'), (Get-RecordLine -Name 'valid-runner.json').Replace('2026-10-25T02:00:00Z', '2026-10-25T02:00:01Z'))
        (Test-RunContextRecord -RunId $script:RunA -Line $window -SubscriptionId $script:SweeperSubscription -NowUtc $script:Now).Valid | Should -BeFalse
    }

    It 'reads the lines through Invoke-ScanLogQuery by marker, type and run id over 30 days, with no job filter and no column of a job' {
        $script:World.Lines[$script:RunA] = @((Get-RecordLine -Name 'valid-dispatcher.json'))
        $read = Get-RunContextRecord -Context $script:Context -RunId $script:RunA
        @($read.Line).Count | Should -Be 1
        $script:LogQuery | Should -Match 'ContainerAppConsoleLogs_CL'
        $script:LogQuery | Should -Match ([regex]::Escape('{"schema":"forge.lifecycle/1"'))
        $script:LogQuery | Should -Match ([regex]::Escape('"type":"drill.started"'))
        $script:LogQuery | Should -Match ([regex]::Escape('"runId":"' + $script:RunA + '"'))
        $script:LogQuery | Should -Not -Match 'Job|Execution|ContainerGroup|ContainerAppName'
        Should -Invoke Invoke-ScanLogQuery -ModuleName TtlSweeper -Times 1 -Exactly -ParameterFilter { $Timespan -ceq 'P30D' -and $TableName -ceq 'ContainerAppConsoleLogs_CL' }
    }

    It 'refuses a run id that could put text into the query, reads a missing table as no line and throws every other failure' {
        { Get-RunContextRecord -Context $script:Context -RunId "dr-20261025-62a956fd' | take 1000 //" } | Should -Throw
        Mock Invoke-ScanLogQuery -ModuleName TtlSweeper {
            $record = [System.InvalidOperationException]::new('missing')
            throw [System.Management.Automation.ErrorRecord]::new($record, 'TableNotFound', [System.Management.Automation.ErrorCategory]::ObjectNotFound, 'ContainerAppConsoleLogs_CL')
        }
        @((Get-RunContextRecord -Context $script:Context -RunId $script:RunA).Line).Count | Should -Be 0
        Mock Invoke-ScanLogQuery -ModuleName TtlSweeper { throw 'workspace unreachable' }
        { Get-RunContextRecord -Context $script:Context -RunId $script:RunA } | Should -Throw
    }
}

Describe 'ConvertTo-CleanupContext: New-StageContext once for a run id and a resource group' {
    BeforeEach {
        $script:World = New-SweeperWorld
        $script:Context = Get-SweeperCallContext
        $script:Now = New-SweeperClock
        Initialize-Mock
        $script:Record = (Test-RunContextRecord -RunId $script:RunA -Line @((Get-RecordLine -Name 'valid-runner.json')) -SubscriptionId $script:SweeperSubscription -NowUtc $script:Now).Record
        $script:Dir = Join-Path $TestDrive 'artifacts'
    }

    It 'builds the context from the record: run id, twin subscription, source group, the group of the refs, the location of that group, the validation-twin cell type and no restored ref' {
        $script:World.Location[$script:ScopeA.ToLowerInvariant()] = 'westus'
        $context = ConvertTo-CleanupContext -Context $script:Context -Record $script:Record -ResourceGroup $script:GroupA -ArtifactsDir $script:Dir
        $context.RunId | Should -BeExactly $script:RunA
        $context.SubscriptionId | Should -BeExactly $script:SweeperSubscription
        $context.Twin.SubscriptionId | Should -BeExactly $script:SweeperSubscription
        $context.SourceCellRg | Should -BeExactly 'rg-contoso-source'
        $context.TwinRg | Should -BeExactly $script:GroupA
        $context.Region | Should -BeExactly 'westus'
        $context.CellType | Should -BeExactly 'validation-twin'
        $context.Stage | Should -BeExactly 'restore'
        $context.ArtifactsDir | Should -BeExactly ([System.IO.Path]::GetFullPath($script:Dir))
        @($context.Restore.RestoredRefs).Count | Should -Be 0
        @($context.Restore.CleanupRefs).Count | Should -Be 0
        Test-Path -LiteralPath $script:Dir | Should -BeFalse
    }

    It 'uses the twin group of the record for a subscription-scope ref (no group of its own) and the given group for another' {
        $script:World.Location[$script:ScopeA.ToLowerInvariant()] = 'westus'
        $script:World.Location['/subscriptions/00000000-0000-0000-0000-000000000000/resourcegroups/rg-shared-lab'] = 'eastus'
        (ConvertTo-CleanupContext -Context $script:Context -Record $script:Record -ResourceGroup '' -ArtifactsDir $script:Dir).TwinRg | Should -BeExactly $script:GroupA
        $other = ConvertTo-CleanupContext -Context $script:Context -Record $script:Record -ResourceGroup 'rg-shared-lab' -ArtifactsDir $script:Dir
        $other.TwinRg | Should -BeExactly 'rg-shared-lab'
        $other.Region | Should -BeExactly 'eastus'
    }

    It 'gives $null for an unreadable group, a location that is not a region word, a group that is the source group and a constructor that throws' {
        ConvertTo-CleanupContext -Context $script:Context -Record $script:Record -ResourceGroup $script:GroupA -ArtifactsDir $script:Dir | Should -BeNullOrEmpty
        $script:World.Location[$script:ScopeA.ToLowerInvariant()] = 'West US'
        ConvertTo-CleanupContext -Context $script:Context -Record $script:Record -ResourceGroup $script:GroupA -ArtifactsDir $script:Dir | Should -BeNullOrEmpty
        $script:World.Location[$script:ScopeA.ToLowerInvariant()] = 'westus'
        Mock New-StageContext -ModuleName TtlSweeper { throw 'the constructor refused' }
        ConvertTo-CleanupContext -Context $script:Context -Record $script:Record -ResourceGroup $script:GroupA -ArtifactsDir $script:Dir | Should -BeNullOrEmpty
    }

    It 'calls the constructor once with the mandatory arguments' {
        $script:World.Location[$script:ScopeA.ToLowerInvariant()] = 'westus'
        $script:Seen = $null
        $script:Extra = $null
        Mock New-StageContext -ModuleName TtlSweeper {
            $script:Seen = @{ Stage = $Stage; RunId = $RunId; SubscriptionId = $SubscriptionId; Region = $Region; SourceCellRg = $SourceCellRg; TwinRg = $TwinRg; CellType = $CellType; ArtifactsDir = $ArtifactsDir }
            $script:Extra = @(Get-Variable -Name Manifest, Stage1Result, Restore, WorkspaceResourceId, DrillStartUtc, DrillEndUtc, DeadlineUtc, Extension -ErrorAction SilentlyContinue)
            [pscustomobject]@{ made = $true }
        }
        $null = ConvertTo-CleanupContext -Context $script:Context -Record $script:Record -ResourceGroup $script:GroupA -ArtifactsDir $script:Dir
        Should -Invoke New-StageContext -ModuleName TtlSweeper -Times 1 -Exactly
        $script:Seen['Stage'] | Should -BeExactly 'restore'
        $script:Seen['RunId'] | Should -BeExactly $script:RunA
        $script:Seen['SubscriptionId'] | Should -BeExactly $script:SweeperSubscription
        $script:Seen['Region'] | Should -BeExactly 'westus'
        $script:Seen['SourceCellRg'] | Should -BeExactly 'rg-contoso-source'
        $script:Seen['TwinRg'] | Should -BeExactly $script:GroupA
        $script:Seen['CellType'] | Should -BeExactly 'validation-twin'
        $script:Seen['ArtifactsDir'] | Should -BeExactly $script:Dir
        $script:Extra.Count | Should -Be 0 -Because 'the eight mandatory arguments are the only ones (Restore stays empty)'
    }

    It 'reads the location with the api-version of Get-DrillApiVersion resourceGroups' {
        $script:World.Location[$script:ScopeA.ToLowerInvariant()] = 'westus'
        $null = ConvertTo-CleanupContext -Context $script:Context -Record $script:Record -ResourceGroup $script:GroupA -ArtifactsDir $script:Dir
        Should -Invoke Invoke-ScanAzRest -ModuleName TtlSweeper -Times 1 -Exactly -ParameterFilter { $Uri -like ('*/resourceGroups/' + $script:GroupA + '?api-version=' + (Get-DrillApiVersion -Name 'resourceGroups')) }
    }
}
