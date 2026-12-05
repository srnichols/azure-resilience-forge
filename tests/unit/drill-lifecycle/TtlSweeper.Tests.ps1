#Requires -Version 7.4

# The TtlSweeper tests, part 1: the pure selection rules (Get-SweepTagVerdict), the candidates of a fake Azure world (Get-SweepCandidates), the failure mapping and the rule that the sweeper
# holds no delete of its own. The child guard and the plan are in TtlSweeper.Plan.Tests.ps1, the tiers and the modes in TtlSweeper.Run.Tests.ps1, and the report schema, the job script and the module in TtlSweeper.Script.Tests.ps1 (a split by Describe,
# so that no test file is very long). Every service answer here is a mocked wrapper: documented (Learn) or synthetic, never measured.

BeforeDiscovery {
    $root = Join-Path $PSScriptRoot '..' '..' 'drill-lifecycle' 'fixtures' 'sweeper'
    $script:RowFile = [System.Collections.Generic.List[object]]::new()
    foreach ($name in @('negative-unexpired.json', 'negative-no-expiry-tag.json', 'negative-no-drill-id.json', 'negative-legacy-tags.json')) {
        $fixture = ConvertFrom-Json -InputObject ([System.IO.File]::ReadAllText((Join-Path $root $name)))
        $index = 0
        foreach ($case in @($fixture.cases)) { $script:RowFile.Add(@{ File = $name; Index = $index; Name = [string]$case.name; Reason = [string]$fixture._reason }); $index++ }
    }
    $expiry = ConvertFrom-Json -InputObject ([System.IO.File]::ReadAllText((Join-Path $root 'negative-bad-expiry.json')))
    $script:BadExpiry = @(0..(@($expiry.cases).Count - 1) | ForEach-Object { @{ Index = $_; Name = [string]@($expiry.cases)[$_].name } })
    $drill = ConvertFrom-Json -InputObject ([System.IO.File]::ReadAllText((Join-Path $root 'negative-bad-drill-id.json')))
    $script:BadDrill = @(0..(@($drill.cases).Count - 1) | ForEach-Object { @{ Index = $_; Name = [string]@($drill.cases)[$_].name } })
    $script:CaseFile = @('negative-protected-group.json', 'negative-source-cell-group.json', 'negative-reconfirm-failed.json' | ForEach-Object { @{ File = $_ } })
}

BeforeAll {
    $script:RepoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..' '..' '..')).Path
    . (Join-Path $script:RepoRoot 'tests' 'drill-lifecycle' 'fixtures' 'sweeper' 'TestKit.ps1')
    $script:ModulesBefore = @(Get-Module -All | ForEach-Object { $_.Name })
    $script:ModulePath = Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'lib' 'TtlSweeper.psm1'
    Import-Module (Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'lib' 'DrillLifecycle.Common.psm1')
    Import-Module (Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'lib' 'ForgeRunTag.psm1')
    Import-Module $script:ModulePath -Force

    function New-ExpiredTag {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'A helper of a test: it builds a value in memory.')]
        # The run tags of a run that expired -ExpiredMinutes minutes before the fixed clock (only Get-ForgeRunTag writes them).
        param([string]$RunId = 'dr-20261025-62a956fd', [int]$ExpiredMinutes = 60, [string]$Role)
        $arguments = @{ RunId = $RunId; TtlMinutes = 60; Now = (New-SweeperClock).AddMinutes(-60 - $ExpiredMinutes) }
        if ($PSBoundParameters.ContainsKey('Role')) { $arguments['Role'] = $Role }
        Get-ForgeRunTag @arguments
    }
    function Get-Verdict { param($Tag, [datetime]$Now = (New-SweeperClock)) Get-SweepTagVerdict -Tag (ConvertTo-SweeperObject -Value $Tag) -NowUtc $Now }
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

Describe 'Get-SweepTagVerdict: a thing is a candidate only with run proof' {
    It 'selects a run whose expiry passed more than the grace ago and reads its drillId, the strict expiry text and no role' {
        $verdict = Get-Verdict -Tag (New-ExpiredTag)
        $verdict.Selected | Should -BeTrue
        $verdict.Reason | Should -BeExactly ''
        $verdict.RunId | Should -BeExactly 'dr-20261025-62a956fd'
        $verdict.ExpiresUtc | Should -BeExactly '2026-10-25T11:00:00Z'
        $verdict.ForgeRole | Should -BeExactly ''
    }

    It '<File> case <Index> (<Name>) is skipped as <Reason>' -ForEach $script:RowFile {
        $fixture = Read-SweeperFixture -Name $File
        $row = @($fixture.cases)[$Index].row
        $verdict = Get-SweepTagVerdict -Tag $row.tags -NowUtc (New-SweeperClock)
        $verdict.Selected | Should -BeFalse
        $verdict.Reason | Should -BeExactly $Reason
    }

    It 'negative-bad-expiry case <Index> (<Name>) is skipped as bad-expiry, with the expiry read the way a wrapper hands it over' -ForEach $script:BadExpiry {
        $fixture = Read-SweeperFixture -Name 'negative-bad-expiry.json'
        $case = @($fixture.cases)[$Index]
        $json = '{"drillId":"' + $fixture.template.runId + '","forge-expires-utc":' + (ConvertTo-Json -InputObject $case.expiry -Compress) + '}'
        $verdict = Get-SweepTagVerdict -Tag (ConvertTo-SweeperTagObject -Json $json) -NowUtc (New-SweeperClock)
        $verdict.Selected | Should -BeFalse
        # ConvertFrom-Json folds the text 24:00:00 into midnight of the next day, which is a real instant in the future: it is not selected either, as unexpired.
        if ($Name -like 'hour 24*') { $verdict.Reason | Should -BeExactly 'unexpired' }
        else { $verdict.Reason | Should -BeExactly 'bad-expiry' }
    }

    It 'negative-bad-drill-id case <Index> (<Name>) is skipped as bad-drill-id (-cmatch, [0-9] and \z: an upper-case id, a Unicode digit and a final line feed do not pass)' -ForEach $script:BadDrill {
        $fixture = Read-SweeperFixture -Name 'negative-bad-drill-id.json'
        $case = @($fixture.cases)[$Index]
        $json = '{"drillId":' + (ConvertTo-Json -InputObject $case.drillId -Compress) + ',"forge-expires-utc":"' + $fixture.template.expiry + '"}'
        $verdict = Get-SweepTagVerdict -Tag (ConvertTo-SweeperTagObject -Json $json) -NowUtc (New-SweeperClock)
        $verdict.Selected | Should -BeFalse
        $verdict.Reason | Should -BeExactly 'bad-drill-id'
    }

    It 'a drillId that is not text (a number, a list, a date) is bad-drill-id' -ForEach @(@{ Json = '{"drillId":20261025,"forge-expires-utc":"2026-10-25T09:00:00Z"}' }, @{ Json = '{"drillId":["dr-20261025-62a956fd"],"forge-expires-utc":"2026-10-25T09:00:00Z"}' }, @{ Json = '{"drillId":"2026-10-25T09:00:00Z","forge-expires-utc":"2026-10-25T09:00:00Z"}' }) {
        $verdict = Get-SweepTagVerdict -Tag (ConvertTo-SweeperTagObject -Json $Json) -NowUtc (New-SweeperClock)
        $verdict.Selected | Should -BeFalse
        $verdict.Reason | Should -BeExactly 'bad-drill-id'
    }

    It 'the grace is 15 minutes and older than it: 14 minutes 59 seconds and exactly 15 minutes are unexpired, 15 minutes 1 second is selected' -ForEach @(@{ Seconds = (14 * 60 + 59); Selected = $false }, @{ Seconds = (15 * 60); Selected = $false }, @{ Seconds = (15 * 60 + 1); Selected = $true }, @{ Seconds = (16 * 60); Selected = $true }, @{ Seconds = (13 * 60); Selected = $false }) {
        $now = New-SweeperClock
        $tag = Get-ForgeRunTag -RunId 'dr-20261025-62a956fd' -TtlMinutes 60 -Now $now.AddMinutes(-60).AddSeconds(-$Seconds)
        (Get-Verdict -Tag $tag -Now $now).Selected | Should -Be $Selected
    }

    It 'an expiry that is a day before the run date is believable and one that is more than a day before is not (the check that Invoke-TtlCleanup.ps1 also applies)' {
        $now = New-SweeperClock
        $edge = '{"drillId":"dr-20261025-62a956fd","forge-expires-utc":"2026-10-24T00:00:00Z"}'
        (Get-SweepTagVerdict -Tag (ConvertTo-SweeperTagObject -Json $edge) -NowUtc $now).Selected | Should -BeTrue
        $past = '{"drillId":"dr-20261025-62a956fd","forge-expires-utc":"2026-10-23T23:59:59Z"}'
        $verdict = Get-SweepTagVerdict -Tag (ConvertTo-SweeperTagObject -Json $past) -NowUtc $now
        $verdict.Selected | Should -BeFalse
        $verdict.Reason | Should -BeExactly 'bad-expiry'
    }

    It 'reads the expiry with the invariant culture whatever the culture of the machine is (<Label>)' -ForEach @(
        @{ Culture = 'th-TH'; Calendar = ''; Label = 'th-TH'; Probe = { [datetime]::new(2026, 11, 10).ToString('yyyy') }; Applied = '2569' }
        @{ Culture = 'ar-SA'; Calendar = 'UmAlQuraCalendar'; Label = 'ar-SA, counted by the UmAlQuraCalendar'; Probe = { [datetime]::new(2026, 11, 10).ToString('yyyy') }; Applied = '1448' }
        @{ Culture = 'tr-TR'; Calendar = ''; Label = 'tr-TR'; Probe = { 'I'.ToLower() }; Applied = [string][char]0x0131 }
    ) {
        # What a culture counts by is platform data (ar-SA: Um Al Qura on Windows and in Ubuntu 24.04, the Gregorian calendar in the newer CLDR of ubuntu-26.04), so the row sets its calendar on its own copy.
        $culture = [System.Globalization.CultureInfo]::new($Culture, $false)
        if ($Calendar -cne '') {
            $listed = @($culture.OptionalCalendars | Where-Object { $_.GetType().Name -ceq $Calendar })
            if ($listed.Count -eq 0) { Set-ItResult -Skipped -Because "this machine lists no $Calendar for $Culture; the th-TH row proves the same rule here"; return }
            $culture.DateTimeFormat.Calendar = $listed[0]
        }
        $saved = [System.Threading.Thread]::CurrentThread.CurrentCulture
        try {
            [System.Threading.Thread]::CurrentThread.CurrentCulture = $culture
            (& $Probe) | Should -BeExactly $Applied -Because 'this machine must apply the culture for the test to mean anything'
            $json = '{"drillId":"dr-20261025-62a956fd","forge-expires-utc":"2026-10-25T09:00:00Z"}'
            (Get-SweepTagVerdict -Tag (ConvertTo-SweeperTagObject -Json $json) -NowUtc (New-SweeperClock)).ExpiresUtc | Should -BeExactly '2026-10-25T09:00:00Z'
            $text = ConvertTo-SweeperTagObject -Json '{"drillId":"dr-20261025-62a956fd","forge-expires-utc":"2026-10-25T09:00:00Z"}'
            (Get-SweepTagVerdict -Tag $text -NowUtc (New-SweeperClock)).Selected | Should -BeTrue
        }
        finally { [System.Threading.Thread]::CurrentThread.CurrentCulture = $saved }
    }

    It 'reads an expiry that is a DateTime of kind <Kind> as <Expected> (a Local or Unspecified value, a fraction or a DateTimeOffset has lost its offset or is not a whole second: bad-expiry)' -ForEach @(
        @{ Kind = 'Utc'; Value = [datetime]::new(2026, 10, 25, 9, 0, 0, [System.DateTimeKind]::Utc); Expected = '2026-10-25T09:00:00Z' }
        @{ Kind = 'Local'; Value = [datetime]::new(2026, 10, 25, 9, 0, 0, [System.DateTimeKind]::Local); Expected = 'bad-expiry' }
        @{ Kind = 'Unspecified'; Value = [datetime]::new(2026, 10, 25, 9, 0, 0, [System.DateTimeKind]::Unspecified); Expected = 'bad-expiry' }
        @{ Kind = 'Utc with a fraction'; Value = [datetime]::new(2026, 10, 25, 9, 0, 0, [System.DateTimeKind]::Utc).AddTicks(5); Expected = 'bad-expiry' }
        @{ Kind = 'DateTimeOffset'; Value = [System.DateTimeOffset]::new(2026, 10, 25, 9, 0, 0, [System.TimeSpan]::Zero); Expected = 'bad-expiry' }
    ) {
        $tag = ConvertTo-SweeperTagObject -Json '{"drillId":"dr-20261025-62a956fd","forge-expires-utc":"x"}'
        $tag.PSObject.Properties['forge-expires-utc'].Value = $Value
        $verdict = Get-SweepTagVerdict -Tag $tag -NowUtc (New-SweeperClock)
        if ($Expected -ceq 'bad-expiry') { $verdict.Reason | Should -BeExactly 'bad-expiry'; $verdict.Selected | Should -BeFalse }
        else { $verdict.Selected | Should -BeTrue; $verdict.ExpiresUtc | Should -BeExactly $Expected }
    }

    It 'compares tag names without regard to letter case (Azure does), and two names that differ only by case are ambiguous and never read' {
        $upper = ConvertTo-SweeperTagObject -Json '{"DRILLID":"dr-20261025-62a956fd","Forge-Expires-UTC":"2026-10-25T09:00:00Z"}'
        (Get-SweepTagVerdict -Tag $upper -NowUtc (New-SweeperClock)).Selected | Should -BeTrue
        $twice = ConvertFrom-Json -InputObject '{"drillId":"dr-20261025-62a956fd","DRILLID":"dr-20261025-cff21b4e","forge-expires-utc":"2026-10-25T09:00:00Z"}' -AsHashTable
        (Get-SweepTagVerdict -Tag $twice -NowUtc (New-SweeperClock)).Selected | Should -BeFalse
    }

    It 'reads forge-role when the tag set carries it (planted with Get-ForgeRunTag -Role) and the verdict is the same with and without it' {
        $without = Get-Verdict -Tag (New-ExpiredTag)
        $with = Get-Verdict -Tag (New-ExpiredTag -Role 'drill-marker')
        $with.ForgeRole | Should -BeExactly 'drill-marker'
        $without.ForgeRole | Should -BeExactly ''
        $with.Selected | Should -Be $without.Selected
        $with.Reason | Should -BeExactly $without.Reason
        $with.ExpiresUtc | Should -BeExactly $without.ExpiresUtc
    }

    It 'a run that was claimed late is not expired: the expiry counts from the claim time, so a 30-minute TTL on a claim made 120 minutes after the window opened is still live 10 minutes after the claim' {
        # The window opened at 10:00 and the runner claimed it at 12:00 and wrote the tags with the claim time as -Now: the sweeper never counts from the window.
        $tag = Get-ForgeRunTag -RunId 'dr-20261025-62a956fd' -TtlMinutes 30 -Now (New-SweeperClock).AddMinutes(-10)
        $live = Get-Verdict -Tag $tag
        $live.Selected | Should -BeFalse
        $live.Reason | Should -BeExactly 'unexpired'
        $live.ExpiresUtc | Should -BeExactly '2026-10-25T12:20:00Z'
        (Get-Verdict -Tag $tag -Now (New-SweeperClock).AddMinutes(35)).Reason | Should -BeExactly 'unexpired'
        (Get-Verdict -Tag $tag -Now (New-SweeperClock).AddMinutes(36)).Selected | Should -BeTrue
    }

    It 'is pure: it reads no clock and calls nothing (it never touches Azure)' {
        Mock Invoke-ScanAzRest -ModuleName TtlSweeper { throw 'unexpected Azure call' }
        Mock Invoke-ScanAzGraph -ModuleName TtlSweeper { throw 'unexpected Azure call' }
        $null = Get-Verdict -Tag (New-ExpiredTag)
        Should -Invoke Invoke-ScanAzRest -ModuleName TtlSweeper -Times 0 -Exactly
        Should -Invoke Invoke-ScanAzGraph -ModuleName TtlSweeper -Times 0 -Exactly
    }
}

Describe 'the constants that the sweeper pins' {
    It 'the type table has exactly the five rows' {
        $table = @(Get-SweeperTypeTable) | ForEach-Object { $_.Type + '=' + $_.Kind } | Sort-Object
        $expected = @('Microsoft.Authorization/roleAssignments=role-assignment', 'Microsoft.Network/privateDnsZones=private-dns-zone', 'Microsoft.Network/privateEndpoints=private-endpoint', 'Microsoft.Resources/deploymentStacks=twin-stack', 'Microsoft.Storage/storageAccounts=storage-account') | Sort-Object
        $table | Should -Be $expected
    }

    It 'the never-sweep list is a named constant that cannot shrink silently' {
        $expected = @('Microsoft.ConfidentialLedger/ledgers', 'Microsoft.ConfidentialLedger/managedCCFs', 'Microsoft.DataProtection/backupVaults', 'Microsoft.KeyVault/managedHSMs', 'Microsoft.KeyVault/vaults', 'Microsoft.OperationalInsights/workspaces', 'Microsoft.RecoveryServices/vaults')
        @(Get-SweeperNeverSweepType | Sort-Object) | Should -Be $expected
    }

    It 'the extension members of the three events are pinned (the alert queries read type, severity, reason and runId only)' {
        @(Get-SweepEventMember -Type 'sweep.completed') | Should -Be @('mode', 'candidates', 'deleted', 'skipped', 'failed', 'leftovers', 'truncated')
        @(Get-SweepEventMember -Type 'sweep.leftover') | Should -Be @('reason', 'runId', 'kind')
        @(Get-SweepEventMember -Type 'sweep.refused') | Should -Be @('reason', 'cap', 'planned')
    }

    It 'the module exports exactly the names that its callers use' {
        $expected = @('ConvertTo-CleanupContext', 'ConvertTo-SweepFailure', 'ConvertTo-SweepReport', 'Get-GroupChildGuard', 'Get-RunContextRecord', 'Get-SweepCandidates', 'Get-SweepEventMember', 'Get-SweepPlan', 'Get-SweeperNeverSweepType', 'Get-SweeperTypeTable', 'Get-SweepTagCoverage', 'Get-SweepTagVerdict', 'Invoke-TtlSweepRun', 'Test-OrphanGate', 'Test-RunContextRecord')
        @((Get-Module TtlSweeper).ExportedFunctions.Keys | Sort-Object) | Should -Be ($expected | Sort-Object)
    }
}

Describe 'Get-SweepCandidates on a fake Azure world (mocked wrappers: synthetic answers)' {
    BeforeEach {
        $script:World = New-SweeperWorld
        $script:Now = New-SweeperClock
        $script:Context = Get-SweeperCallContext
        Mock Invoke-ScanAzRest -ModuleName TtlSweeper { Resolve-SweeperArmCall -World $script:World -Uri $Uri }
        Mock Invoke-ScanAzGraph -ModuleName TtlSweeper { Resolve-SweeperGraph -World $script:World -Query $Query }
        Mock Invoke-ScanLogQuery -ModuleName TtlSweeper { Resolve-SweeperLog -World $script:World -Query $Query }
        $script:Marker = '/subscriptions/{0}/resourceGroups/rg-forge-dt-dr-20261025-62a956fd' -f $script:SweeperSubscription
    }

    It 'selects an expired tagged storage account, re-reads its tags through ARM immediately before the action and reports the resource, its group and its expiry' {
        $tag = New-ExpiredTag
        Add-SweeperRow -World $script:World -Kind resource -Row (New-SweeperRowObject -Type 'Microsoft.Storage/storageAccounts' -Name 'stexpired' -Group 'rg-forge-dt-dr-20261025-62a956fd' -Tag $tag)
        $row = $script:World.Resource[0]
        Set-SweeperTag -World $script:World -Scope $row.id -Tag $tag
        $result = Get-SweepCandidates -Context $script:Context -SubscriptionId $script:SweeperSubscription -NowUtc $script:Now
        @($result.Item).Count | Should -Be 1
        $result.Item[0].Selected | Should -BeTrue
        $result.Item[0].Action | Should -BeExactly 'candidate'
        $result.Item[0].RunId | Should -BeExactly 'dr-20261025-62a956fd'
        $result.Item[0].ExpiresUtc | Should -BeExactly '2026-10-25T11:00:00Z'
        $result.Item[0].ResourceGroup | Should -BeExactly 'rg-forge-dt-dr-20261025-62a956fd'
        @($script:World.Calls | Where-Object { $_ -like 'arm *providers/Microsoft.Resources/tags/default*' }).Count | Should -BeGreaterOrEqual 1
    }

    It 'skips a candidate that the ARM Tags read does not confirm: <Name> (reconfirm-failed)' -ForEach @(0..3 | ForEach-Object { @{ Index = $_; Name = [string]@((ConvertFrom-Json ([System.IO.File]::ReadAllText((Join-Path $PSScriptRoot '..' '..' 'drill-lifecycle' 'fixtures' 'sweeper' 'negative-reconfirm-failed.json')))).cases)[$_].name } }) {
        $fixture = Read-SweeperFixture -Name 'negative-reconfirm-failed.json'
        $case = @($fixture.cases)[$Index]
        Add-SweeperRow -World $script:World -Kind resource -Row $case.row
        $scope = $script:World.Resource[0].id
        $armError = $case.PSObject.Properties['armError']
        if ($null -ne $armError) { Set-SweeperTag -World $script:World -Scope $scope -Tag ([int]$armError.Value) }
        else { Set-SweeperTag -World $script:World -Scope $scope -Tag $case.armTags }
        $item = @((Get-SweepCandidates -Context $script:Context -SubscriptionId $script:SweeperSubscription -NowUtc $script:Now).Item)[0]
        $item.Selected | Should -BeFalse
        $item.Reason | Should -BeExactly 'reconfirm-failed'
    }

    It 'skips a candidate in a protected group (the parity list in any letter case, the exact name, and a name from FORGE_PROTECTED_RGS): negative-protected-group case <Index>' -ForEach @(0..3 | ForEach-Object { @{ Index = $_ } }) {
        $fixture = Read-SweeperFixture -Name 'negative-protected-group.json'
        $case = @($fixture.cases)[$Index]
        $kind = $(if ($case.source -eq 'groups') { 'group' } else { 'resource' })
        Add-SweeperRow -World $script:World -Kind $kind -Row $case.row
        $result = Get-SweepCandidates -Context $script:Context -SubscriptionId $script:SweeperSubscription -NowUtc $script:Now -ProtectedGroup @($fixture.protectedAdditional)
        $item = @($result.Item)[0]
        $item.Selected | Should -BeFalse
        $item.Reason | Should -BeExactly 'protected-group'
        Should -Invoke Invoke-ScanAzRest -ModuleName TtlSweeper -Times 0 -Exactly -ParameterFilter { $Uri -like '*tags/default*' }
    }

    It 'a protected name that the environment adds is protected only when it is passed (the default list alone does not hold it)' {
        $fixture = Read-SweeperFixture -Name 'negative-protected-group.json'
        $case = @($fixture.cases)[3]
        Add-SweeperRow -World $script:World -Kind resource -Row $case.row
        Set-SweeperTag -World $script:World -Scope $script:World.Resource[0].id -Tag $case.row.tags
        $item = @((Get-SweepCandidates -Context $script:Context -SubscriptionId $script:SweeperSubscription -NowUtc $script:Now).Item)[0]
        $item.Reason | Should -Not -BeExactly 'protected-group'
    }

    It 'a protected-name compare is exact: a prefix of a protected prefix, or a name that merely contains it, is not protected' -ForEach @(@{ Group = 'rg-forge-cel' }, @{ Group = 'my-rg-forge-cell-example' }) {
        $tag = New-ExpiredTag
        Add-SweeperRow -World $script:World -Kind resource -Row (New-SweeperRowObject -Type 'Microsoft.Storage/storageAccounts' -Name 'stnear' -Group $Group -Tag $tag)
        Set-SweeperTag -World $script:World -Scope $script:World.Resource[0].id -Tag $tag
        @((Get-SweepCandidates -Context $script:Context -SubscriptionId $script:SweeperSubscription -NowUtc $script:Now).Item)[0].Selected | Should -BeTrue
    }

    It 'limits the run with -RunId and -ResourceGroup: nothing outside the listed groups is selected and a role assignment at subscription scope is outside any group filter' {
        $tag = New-ExpiredTag
        $other = New-ExpiredTag -RunId 'dr-20261025-cff21b4e'
        Add-SweeperRow -World $script:World -Kind resource -Row (New-SweeperRowObject -Type 'Microsoft.Storage/storageAccounts' -Name 'stlisted' -Group 'rg-forge-dt-dr-20261025-62a956fd' -Tag $tag)
        Add-SweeperRow -World $script:World -Kind resource -Row (New-SweeperRowObject -Type 'Microsoft.Storage/storageAccounts' -Name 'stother' -Group 'rg-forge-dt-dr-20261025-cff21b4e' -Tag $other)
        foreach ($row in $script:World.Resource) { Set-SweeperTag -World $script:World -Scope $row.id -Tag $(if ($row.name -eq 'stlisted') { $tag } else { $other }) }
        Add-SweeperRow -World $script:World -Kind assignment -Row (New-SweeperAssignmentRow -Name '00000000-0000-0000-0000-000000000002' -Scope ('/subscriptions/' + $script:SweeperSubscription) -Description 'drillId=dr-20261025-62a956fd')
        $byGroup = Get-SweepCandidates -Context $script:Context -SubscriptionId $script:SweeperSubscription -NowUtc $script:Now -ResourceGroup @('RG-FORGE-DT-DR-20261025-62A956FD')
        @($byGroup.Item | ForEach-Object { $_.Name }) | Should -Be @('stlisted')
        $byRun = Get-SweepCandidates -Context $script:Context -SubscriptionId $script:SweeperSubscription -NowUtc $script:Now -RunId 'dr-20261025-cff21b4e'
        @($byRun.Item | ForEach-Object { $_.Name }) | Should -Be @('stother')
        $all = Get-SweepCandidates -Context $script:Context -SubscriptionId $script:SweeperSubscription -NowUtc $script:Now
        @($all.Item).Count | Should -Be 3
    }

    It 'reads forge-role without changing the action: the same candidate with and without the informational tag gets the same action (and the role reaches the item)' {
        $results = foreach ($withRole in @($false, $true)) {
            $script:World = New-SweeperWorld
            $tag = $(if ($withRole) { New-ExpiredTag -Role 'lab' } else { New-ExpiredTag })
            Add-SweeperRow -World $script:World -Kind resource -Row (New-SweeperRowObject -Type 'Microsoft.Storage/storageAccounts' -Name 'strole' -Group 'rg-forge-dt-dr-20261025-62a956fd' -Tag $tag)
            Set-SweeperTag -World $script:World -Scope $script:World.Resource[0].id -Tag $tag
            @((Get-SweepCandidates -Context $script:Context -SubscriptionId $script:SweeperSubscription -NowUtc $script:Now).Item)[0]
        }
        $results[0].Action | Should -BeExactly $results[1].Action
        $results[0].Selected | Should -Be $results[1].Selected
        $results[1].ForgeRole | Should -BeExactly 'lab'
        $results[0].ForgeRole | Should -BeExactly ''
    }

    It 'a run that is still running (the marker group says running and the claim is younger than maxRunMinutes) is never a candidate; a stale run is judged by its expiry; a run with no state tag by its expiry alone' -ForEach @(
        @{ Marker = 'active'; Selected = $false; Reason = 'run-active' }
        @{ Marker = 'activeByOneMinute'; Selected = $false; Reason = 'run-active' }
        @{ Marker = 'exactlyAtTheBound'; Selected = $true; Reason = '' }
        @{ Marker = 'staleByOneMinute'; Selected = $true; Reason = '' }
        @{ Marker = 'runningWithNoClaim'; Selected = $false; Reason = 'run-active' }
        @{ Marker = 'runningWithBadClaim'; Selected = $false; Reason = 'run-active' }
        @{ Marker = 'completed'; Selected = $true; Reason = '' }
        @{ Marker = 'failed'; Selected = $true; Reason = '' }
        @{ Marker = 'noStateTag'; Selected = $true; Reason = '' }
    ) {
        $fixture = Read-SweeperFixture -Name 'negative-run-active.json'
        $row = $fixture.cases[0].row
        Add-SweeperRow -World $script:World -Kind resource -Row $row
        Set-SweeperTag -World $script:World -Scope $script:World.Resource[0].id -Tag $row.tags
        Set-SweeperTag -World $script:World -Scope $script:Marker -Tag $fixture.marker.PSObject.Properties[$Marker].Value
        $item = @((Get-SweepCandidates -Context $script:Context -SubscriptionId $script:SweeperSubscription -NowUtc $script:Now -MaxRunMinutes 300).Item)[0]
        $item.Selected | Should -Be $Selected
        $item.Reason | Should -BeExactly $Reason
    }

    It 'a run with no marker group (404) is judged by its expiry, and a marker group that cannot be read is a skip, never a delete (reconfirm-failed)' {
        $tag = New-ExpiredTag
        Add-SweeperRow -World $script:World -Kind resource -Row (New-SweeperRowObject -Type 'Microsoft.Storage/storageAccounts' -Name 'stmarker' -Group 'rg-forge-dt-dr-20261025-62a956fd' -Tag $tag)
        Set-SweeperTag -World $script:World -Scope $script:World.Resource[0].id -Tag $tag
        @((Get-SweepCandidates -Context $script:Context -SubscriptionId $script:SweeperSubscription -NowUtc $script:Now).Item)[0].Selected | Should -BeTrue
        Set-SweeperTag -World $script:World -Scope $script:Marker -Tag 500
        $item = @((Get-SweepCandidates -Context $script:Context -SubscriptionId $script:SweeperSubscription -NowUtc $script:Now).Item)[0]
        $item.Selected | Should -BeFalse
        $item.Reason | Should -BeExactly 'reconfirm-failed'
    }

    It 'a role assignment is a candidate only when its description is exactly drillId= and the run id and its run has a selected anchor; one without an anchor is listed and skipped (no-expiry-anchor)' {
        $fixture = Read-SweeperFixture -Name 'negative-no-expiry-anchor.json'
        Add-SweeperRow -World $script:World -Kind assignment -Row $fixture.cases[0].row
        $item = @((Get-SweepCandidates -Context $script:Context -SubscriptionId $script:SweeperSubscription -NowUtc $script:Now).Item)[0]
        $item.Selected | Should -BeFalse
        $item.Reason | Should -BeExactly 'no-expiry-anchor'
        $item.Kind | Should -BeExactly 'role-assignment'
    }

    It 'a role assignment of a run that has no selected anchor is skipped as no-expiry-anchor, and the thing that would have anchored it keeps its own reason: the only tagged thing of the run is <Anchor> (<Reason>)' -ForEach @(
        @{ Anchor = 'running'; Reason = 'run-active' }
        @{ Anchor = 'unexpired'; Reason = 'unexpired' }
        @{ Anchor = 'unreadable'; Reason = 'reconfirm-failed' }
    ) {
        # The ARM read of the assignment shows its exact description in every world, so that only the anchor stands between the assignment and Selected.
        $tag = $(if ($Anchor -eq 'unexpired') { Get-ForgeRunTag -RunId 'dr-20261025-62a956fd' -TtlMinutes 600 -Now (New-SweeperClock).AddMinutes(-10) } else { New-ExpiredTag })
        Add-SweeperRow -World $script:World -Kind resource -Row (New-SweeperRowObject -Type 'Microsoft.Storage/storageAccounts' -Name 'stflight' -Group 'rg-shared-lab' -Tag $tag)
        Set-SweeperTag -World $script:World -Scope $script:World.Resource[0].id -Tag $(if ($Anchor -eq 'unreadable') { 500 } else { $tag })
        if ($Anchor -eq 'running') { Set-SweeperTag -World $script:World -Scope $script:Marker -Tag (Read-SweeperFixture -Name 'negative-run-active.json').marker.PSObject.Properties['active'].Value }
        $scope = '/subscriptions/{0}/resourceGroups/rg-shared-lab' -f $script:SweeperSubscription
        Add-SweeperRow -World $script:World -Kind assignment -Row (New-SweeperAssignmentRow -Name '00000000-0000-0000-0000-000000000005' -Scope $scope -Description 'drillId=dr-20261025-62a956fd')
        $script:World.Description[($script:World.Assignment[0].id).ToLowerInvariant()] = 'drillId=dr-20261025-62a956fd'
        $found = Get-SweepCandidates -Context $script:Context -SubscriptionId $script:SweeperSubscription -NowUtc $script:Now
        $thing = @($found.Item | Where-Object { $_.Kind -eq 'resource' })
        $thing.Count | Should -Be 1
        $thing[0].Selected | Should -BeFalse
        $thing[0].Reason | Should -BeExactly $Reason
        $assignment = @($found.Item | Where-Object { $_.Kind -eq 'role-assignment' })
        $assignment.Count | Should -Be 1
        $assignment[0].Selected | Should -BeFalse
        $assignment[0].Action | Should -BeExactly 'skipped'
        $assignment[0].Reason | Should -BeExactly 'no-expiry-anchor'
    }

    It 'the anchor of a role assignment is a selected thing of its own run: the expired anchor of another run does not release the assignment of a run that is still running' {
        $done = New-ExpiredTag -RunId 'dr-20261025-cff21b4e' -ExpiredMinutes 30
        $flight = New-ExpiredTag
        Add-SweeperRow -World $script:World -Kind resource -Row (New-SweeperRowObject -Type 'Microsoft.Storage/storageAccounts' -Name 'stdone' -Group 'rg-shared-lab' -Tag $done)
        Add-SweeperRow -World $script:World -Kind resource -Row (New-SweeperRowObject -Type 'Microsoft.Storage/storageAccounts' -Name 'stflight' -Group 'rg-shared-lab' -Tag $flight)
        Set-SweeperTag -World $script:World -Scope $script:World.Resource[0].id -Tag $done
        Set-SweeperTag -World $script:World -Scope $script:World.Resource[1].id -Tag $flight
        Set-SweeperTag -World $script:World -Scope $script:Marker -Tag (Read-SweeperFixture -Name 'negative-run-active.json').marker.PSObject.Properties['active'].Value
        $scope = '/subscriptions/{0}/resourceGroups/rg-shared-lab' -f $script:SweeperSubscription
        foreach ($pair in @(@('00000000-0000-0000-0000-000000000007', 'dr-20261025-cff21b4e'), @('00000000-0000-0000-0000-000000000008', 'dr-20261025-62a956fd'))) {
            Add-SweeperRow -World $script:World -Kind assignment -Row (New-SweeperAssignmentRow -Name $pair[0] -Scope $scope -Description ('drillId=' + $pair[1]))
            $script:World.Description[($script:World.Assignment[$script:World.Assignment.Count - 1].id).ToLowerInvariant()] = 'drillId=' + $pair[1]
        }
        $found = Get-SweepCandidates -Context $script:Context -SubscriptionId $script:SweeperSubscription -NowUtc $script:Now
        @($found.Item | Where-Object { $_.Name -eq 'stflight' })[0].Reason | Should -BeExactly 'run-active'
        $released = @($found.Item | Where-Object { $_.Kind -eq 'role-assignment' -and $_.RunId -ceq 'dr-20261025-cff21b4e' })
        $released.Count | Should -Be 1
        $released[0].Selected | Should -BeTrue
        $released[0].ExpiresUtc | Should -BeExactly '2026-10-25T11:30:00Z'
        $held = @($found.Item | Where-Object { $_.Kind -eq 'role-assignment' -and $_.RunId -ceq 'dr-20261025-62a956fd' })
        $held.Count | Should -Be 1
        $held[0].Selected | Should -BeFalse
        $held[0].Reason | Should -BeExactly 'no-expiry-anchor'
    }

    It 'a role assignment at group scope in a protected group is skipped as protected-group even when its run has an expired anchor and its description is exact: <Case>' -ForEach @(
        @{ Case = 'a CELL group of the parity list in another letter case'; Group = 'RG-Forge-CELL-001'; Protect = @() }
        @{ Case = 'a group that the operator protects through the environment'; Group = 'rg-customer-protected'; Protect = @('rg-customer-protected') }
    ) {
        $tag = New-ExpiredTag
        Add-SweeperRow -World $script:World -Kind resource -Row (New-SweeperRowObject -Type 'Microsoft.Storage/storageAccounts' -Name 'stanchor' -Group 'rg-forge-dt-dr-20261025-62a956fd' -Tag $tag)
        Set-SweeperTag -World $script:World -Scope $script:World.Resource[0].id -Tag $tag
        $scope = '/subscriptions/{0}/resourceGroups/{1}' -f $script:SweeperSubscription, $Group
        Add-SweeperRow -World $script:World -Kind assignment -Row (New-SweeperAssignmentRow -Name '00000000-0000-0000-0000-000000000006' -Scope $scope -Description 'drillId=dr-20261025-62a956fd')
        $script:World.Description[($script:World.Assignment[0].id).ToLowerInvariant()] = 'drillId=dr-20261025-62a956fd'
        $found = Get-SweepCandidates -Context $script:Context -SubscriptionId $script:SweeperSubscription -NowUtc $script:Now -ProtectedGroup $Protect
        @($found.Item | Where-Object { $_.Kind -eq 'resource' })[0].Selected | Should -BeTrue
        $assignment = @($found.Item | Where-Object { $_.Kind -eq 'role-assignment' })
        $assignment.Count | Should -Be 1
        $assignment[0].Selected | Should -BeFalse
        $assignment[0].Action | Should -BeExactly 'skipped'
        $assignment[0].Reason | Should -BeExactly 'protected-group'
    }

    It 'a role assignment with an expired anchor is a candidate; a description that only starts with drillId= (a prefix, more text, another case, a Unicode digit) is not' -ForEach @(
        @{ Description = 'drillId=dr-20261025-62a956fd'; Selected = $true; Reason = '' }
        @{ Description = 'drillId=dr-20261025-62a956fd and more'; Selected = $false; Reason = 'bad-drill-id' }
        @{ Description = 'drillId=dr-20261025-62a956fd '; Selected = $false; Reason = 'bad-drill-id' }
        @{ Description = 'drillId=DR-20261025-62A956FD'; Selected = $false; Reason = 'bad-drill-id' }
        @{ Description = 'drillId=dr-20261025-62a956f'; Selected = $false; Reason = 'bad-drill-id' }
        @{ Description = 'drillid=dr-20261025-62a956fd'; Selected = $false; Reason = 'bad-drill-id' }
        @{ Description = ('drillId=dr-' + [string][char]0x0662 + '0261025-62a956fd'); Selected = $false; Reason = 'bad-drill-id' }
    ) {
        $tag = New-ExpiredTag
        Add-SweeperRow -World $script:World -Kind resource -Row (New-SweeperRowObject -Type 'Microsoft.Storage/storageAccounts' -Name 'stanchor' -Group 'rg-forge-dt-dr-20261025-62a956fd' -Tag $tag)
        Set-SweeperTag -World $script:World -Scope $script:World.Resource[0].id -Tag $tag
        $scope = '/subscriptions/{0}/resourceGroups/rg-forge-dt-dr-20261025-62a956fd' -f $script:SweeperSubscription
        $name = '00000000-0000-0000-0000-000000000003'
        Add-SweeperRow -World $script:World -Kind assignment -Row (New-SweeperAssignmentRow -Name $name -Scope $scope -Description $Description)
        $script:World.Description[($script:World.Assignment[0].id).ToLowerInvariant()] = $Description
        $assignment = @((Get-SweepCandidates -Context $script:Context -SubscriptionId $script:SweeperSubscription -NowUtc $script:Now).Item | Where-Object { $_.Kind -eq 'role-assignment' })[0]
        $assignment.Selected | Should -Be $Selected
        $assignment.Reason | Should -BeExactly $Reason
    }

    It 'a role assignment is never deleted when the ARM read made immediately before the action shows another description' {
        $tag = New-ExpiredTag
        Add-SweeperRow -World $script:World -Kind resource -Row (New-SweeperRowObject -Type 'Microsoft.Storage/storageAccounts' -Name 'stanchor' -Group 'rg-forge-dt-dr-20261025-62a956fd' -Tag $tag)
        Set-SweeperTag -World $script:World -Scope $script:World.Resource[0].id -Tag $tag
        $scope = '/subscriptions/{0}/resourceGroups/rg-forge-dt-dr-20261025-62a956fd' -f $script:SweeperSubscription
        Add-SweeperRow -World $script:World -Kind assignment -Row (New-SweeperAssignmentRow -Name '00000000-0000-0000-0000-000000000004' -Scope $scope -Description 'drillId=dr-20261025-62a956fd')
        $script:World.Description[($script:World.Assignment[0].id).ToLowerInvariant()] = 'someone else wrote this'
        $assignment = @((Get-SweepCandidates -Context $script:Context -SubscriptionId $script:SweeperSubscription -NowUtc $script:Now).Item | Where-Object { $_.Kind -eq 'role-assignment' })[0]
        $assignment.Selected | Should -BeFalse
        $assignment.Reason | Should -BeExactly 'reconfirm-failed'
    }

    It 'a role assignment whose description the ARM read made immediately before the action cannot give (the fake ARM answers 404 for it) is listed and never selected: reconfirm-failed' {
        $tag = New-ExpiredTag
        Add-SweeperRow -World $script:World -Kind resource -Row (New-SweeperRowObject -Type 'Microsoft.Storage/storageAccounts' -Name 'stanchor' -Group 'rg-forge-dt-dr-20261025-62a956fd' -Tag $tag)
        Set-SweeperTag -World $script:World -Scope $script:World.Resource[0].id -Tag $tag
        $scope = '/subscriptions/{0}/resourceGroups/rg-forge-dt-dr-20261025-62a956fd' -f $script:SweeperSubscription
        Add-SweeperRow -World $script:World -Kind assignment -Row (New-SweeperAssignmentRow -Name '00000000-0000-0000-0000-00000000000a' -Scope $scope -Description 'drillId=dr-20261025-62a956fd')
        $script:World.Description.ContainsKey(($script:World.Assignment[0].id).ToLowerInvariant()) | Should -BeFalse -Because 'the world holds no description for the assignment, so the re-read fails with a 404'
        $assignment = @((Get-SweepCandidates -Context $script:Context -SubscriptionId $script:SweeperSubscription -NowUtc $script:Now).Item | Where-Object { $_.Kind -eq 'role-assignment' })
        $assignment.Count | Should -Be 1
        $assignment[0].Selected | Should -BeFalse
        $assignment[0].Reason | Should -BeExactly 'reconfirm-failed'
        @($script:World.Calls | Where-Object { $_ -like 'arm *roleAssignments/00000000-0000-0000-0000-00000000000a*' }).Count | Should -Be 1 -Because 'the read was made, and it failed'
    }

    It 'a role assignment is skipped as reconfirm-failed when the ARM read made immediately before the action shows a description that is not exactly drillId= and its own run id: <Case>' -ForEach @(
        @{ Case = 'the id of another run'; Shown = 'drillId=dr-20261026-0a1b2c3d' }
        @{ Case = 'its own id and more text'; Shown = 'drillId=dr-20261025-62a956fd and more' }
        @{ Case = 'its own id in another letter case'; Shown = 'drillId=DR-20261025-62A956FD' }
    ) {
        $tag = New-ExpiredTag
        Add-SweeperRow -World $script:World -Kind resource -Row (New-SweeperRowObject -Type 'Microsoft.Storage/storageAccounts' -Name 'stanchor' -Group 'rg-forge-dt-dr-20261025-62a956fd' -Tag $tag)
        Set-SweeperTag -World $script:World -Scope $script:World.Resource[0].id -Tag $tag
        $scope = '/subscriptions/{0}/resourceGroups/rg-forge-dt-dr-20261025-62a956fd' -f $script:SweeperSubscription
        Add-SweeperRow -World $script:World -Kind assignment -Row (New-SweeperAssignmentRow -Name '00000000-0000-0000-0000-000000000009' -Scope $scope -Description 'drillId=dr-20261025-62a956fd')
        $script:World.Description[($script:World.Assignment[0].id).ToLowerInvariant()] = $Shown
        $assignment = @((Get-SweepCandidates -Context $script:Context -SubscriptionId $script:SweeperSubscription -NowUtc $script:Now).Item | Where-Object { $_.Kind -eq 'role-assignment' })
        $assignment.Count | Should -Be 1
        $assignment[0].Selected | Should -BeFalse
        $assignment[0].Reason | Should -BeExactly 'reconfirm-failed'
    }

    It 'says so when the read of the world is incomplete (Truncated) and fails when the Resource Graph read fails' {
        Mock Invoke-ScanAzGraph -ModuleName TtlSweeper { [pscustomobject]@{ Rows = @(); Truncated = $true } }
        (Get-SweepCandidates -Context $script:Context -SubscriptionId $script:SweeperSubscription -NowUtc $script:Now).Truncated | Should -BeTrue
        Mock Invoke-ScanAzGraph -ModuleName TtlSweeper { throw 'graph is down' }
        { Get-SweepCandidates -Context $script:Context -SubscriptionId $script:SweeperSubscription -NowUtc $script:Now } | Should -Throw
    }

    It 'refuses a subscription id that is not a GUID before any call' {
        { Get-SweepCandidates -Context $script:Context -SubscriptionId 'not-a-guid' -NowUtc $script:Now } | Should -Throw
        Should -Invoke Invoke-ScanAzGraph -ModuleName TtlSweeper -Times 0 -Exactly
    }

    It 'refuses a protected name that it cannot read (<Name>) before any call: a pattern that cannot be read must never shrink the protection' -ForEach @(@{ Name = 'a name with a space' }, @{ Name = 'two*stars*' }, @{ Name = 'star*in*the*middle' }) {
        $value = $(if ($Name -eq 'a name with a space') { 'rg bad name' } else { $Name })
        { Get-SweepCandidates -Context $script:Context -SubscriptionId $script:SweeperSubscription -NowUtc $script:Now -ProtectedGroup @($value) } | Should -Throw
        Should -Invoke Invoke-ScanAzGraph -ModuleName TtlSweeper -Times 0 -Exactly
    }
}

Describe 'ConvertTo-SweepFailure: the reason of a leftover is a token that the executor or the mapping gives, never message text' {
    It 'keeps the executor reason <Reason> unchanged' -ForEach @(
        @{ Reason = 'authorization-failed' }, @{ Reason = 'conflict' }, @{ Reason = 'throttled' }, @{ Reason = 'service-error' }, @{ Reason = 'no-handler' }, @{ Reason = 'not-proven' }, @{ Reason = 'cleanup-timeout' }, @{ Reason = 'handler-error' }
    ) {
        (ConvertTo-SweepFailure -Failed ([pscustomobject]@{ kind = 'storage-account'; resourceId = 'x'; reason = $Reason })).Reason | Should -BeExactly $Reason
    }

    It 'an executor item whose reason is service-error and that carries the text 403 elsewhere stays service-error (the reason alone decides)' {
        $failed = [pscustomobject]@{ kind = 'storage-account'; resourceId = '/subscriptions/x/403'; reason = 'service-error'; detail = 'HTTP 403 AuthorizationFailed 429 409' }
        (ConvertTo-SweepFailure -Failed $failed).Reason | Should -BeExactly 'service-error'
    }

    It 'an executor reason that is not a token becomes service-error' -ForEach @(@{ Value = 'Forbidden' }, @{ Value = 'the delete was refused with 403' }, @{ Value = '' }, @{ Value = 'UPPER' }) {
        (ConvertTo-SweepFailure -Failed ([pscustomobject]@{ reason = $Value })).Reason | Should -BeExactly 'service-error'
    }

    It 'an executor item with no reason member, and no item at all, becomes service-error' {
        (ConvertTo-SweepFailure -Failed ([pscustomobject]@{ kind = 'x' })).Reason | Should -BeExactly 'service-error'
        (ConvertTo-SweepFailure -Failed ([pscustomobject]@{ reason = 403 })).Reason | Should -BeExactly 'service-error'
    }

    It 'maps the text of the child script: <Text> gives <Expected>' -ForEach @(
        @{ Text = 'ERROR: 403 Forbidden'; Expected = 'authorization-failed' }
        @{ Text = 'ERROR: 401 Unauthorized'; Expected = 'authorization-failed' }
        @{ Text = 'The client does not have authorization: AuthorizationFailed'; Expected = 'authorization-failed' }
        @{ Text = 'ERROR: 409 something'; Expected = 'conflict' }
        @{ Text = 'Conflict: the resource is locked'; Expected = 'conflict' }
        @{ Text = 'HTTP 429 slow down'; Expected = 'throttled' }
        @{ Text = 'TooManyRequests'; Expected = 'throttled' }
        @{ Text = 'ORPHAN RISK: container stalls'; Expected = 'service-error' }
        @{ Text = ''; Expected = 'service-error' }
        @{ Text = 'HTTP 1403 and 4290 and 14090'; Expected = 'service-error' }
    ) {
        (ConvertTo-SweepFailure -Output $Text).Reason | Should -BeExactly $Expected
    }

    It 'never returns text that is not a token' {
        foreach ($text in @('403 AuthorizationFailed', 'x', 'ERROR: 429')) { (ConvertTo-SweepFailure -Output $text).Reason | Should -Match '^[a-z][a-z0-9-]{0,63}$' }
    }
}

Describe 'no second deleter: the sweeper source holds no DELETE of its own' {
    BeforeAll {
        function Get-SweeperDeleterFinding {
            # The deleting calls that a PowerShell source holds: a DELETE method, az ... delete and Remove-Az*. Only the two sanctioned callers may delete, and they are not in this list.
            param([Parameter(Mandatory)][string]$Text)
            $tree = [System.Management.Automation.Language.Parser]::ParseInput($Text, [ref]$null, [ref]$null)
            $found = [System.Collections.Generic.List[string]]::new()
            $reported = [System.Collections.Generic.HashSet[int]]::new()
            foreach ($string in $tree.FindAll({ param($n) $n -is [System.Management.Automation.Language.StringConstantExpressionAst] }, $true)) {
                if ([string]::Equals($string.Value, 'DELETE', [System.StringComparison]::OrdinalIgnoreCase) -and $reported.Add($string.Extent.StartLineNumber)) { $found.Add('DELETE method at line ' + $string.Extent.StartLineNumber) }
            }
            foreach ($command in $tree.FindAll({ param($n) $n -is [System.Management.Automation.Language.CommandAst] }, $true)) {
                $name = $command.GetCommandName()
                if ($null -ne $name -and $name -like 'Remove-Az*' -and $reported.Add($command.Extent.StartLineNumber)) { $found.Add($name + ' at line ' + $command.Extent.StartLineNumber) }
                $words = @($command.CommandElements | ForEach-Object { $_.Extent.Text.Trim('"', "'") })
                if ($name -ieq 'az' -and @($words | Where-Object { $_ -ieq 'delete' }).Count -gt 0 -and $reported.Add($command.Extent.StartLineNumber)) { $found.Add('az delete at line ' + $command.Extent.StartLineNumber) }
            }
            @($found)
        }
    }

    It 'finds nothing in TtlSweeper.psm1, Invoke-TtlSweep.ps1 and the ttl-sweeper adapter: <File>' -ForEach @(@{ File = 'lib/TtlSweeper.psm1' }, @{ File = 'Invoke-TtlSweep.ps1' }, @{ File = 'stage-modules/score/ttl-sweeper.ps1' }) {
        $path = Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' $File
        Test-Path -LiteralPath $path | Should -BeTrue
        @(Get-SweeperDeleterFinding -Text ([System.IO.File]::ReadAllText($path))) | Should -BeNullOrEmpty
    }

    It 'the scan can fail: it finds a DELETE method, az ... delete and Remove-Az* in planted samples and nothing in a clean one' -ForEach @(
        @{ Sample = 'Invoke-ScanAzRest -Uri $u -Method DELETE'; Hits = 1 }
        @{ Sample = "Invoke-ScanAzRest -Uri `$u -Method 'delete'"; Hits = 1 }
        @{ Sample = 'az group delete --name x --yes'; Hits = 1 }
        @{ Sample = 'Remove-AzResourceGroup -Name x'; Hits = 1 }
        @{ Sample = 'Remove-AzRoleAssignment -ObjectId x'; Hits = 1 }
        @{ Sample = 'Invoke-RestoreCleanup -CleanupRefs $refs -Context $c'; Hits = 0 }
        @{ Sample = 'Remove-Item -LiteralPath $temp'; Hits = 0 }
    ) {
        @(Get-SweeperDeleterFinding -Text $Sample).Count | Should -Be $Hits
    }
}
