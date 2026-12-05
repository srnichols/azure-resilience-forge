#Requires -Version 7.4
#Requires -Modules Pester

# src/scripts/dr-pipeline/stage-modules/protect/asr-replication-health.ps1, the read-only protect module that reports the replication health and the
# worst-case replication RPO of the replicated items of one Recovery Services vault, as one stage-module result (measurements and findings, never a guessed number).
# What it guards: the coverage matrix (every item healthy with an RPO is complete; an item with no RPO is partial(rpo-unavailable) and the measurement
# is left out; a classic item is unavailable(classic-retired) with a high finding and is never counted as covered; a hybrid item reads health and is
# partial(rpo-unavailable); an empty vault is not-applicable(no-replicated-items); no vault id is unavailable(customer-config) before any call; a 403 is
# unavailable(rbac); a passed deadline is partial(timeout) with the items read so far; more items than maxItems is partial(item-limit) with the count that was not
# read in scope.skipped); the findings (Warning is medium, Critical is high, every other word is medium and never reads as healthy; a threshold finding
# only when rpoThresholdSeconds is set); the evidence file (the allowed operations and the active location of every item, in a file under the artifacts folder
# that carries an ordinal and no machine name); the measurement (name and unit are the row of the canonical registry, the value is the maximum, built by
# Get-AsrRpoMeasurement only); the options and their bounds; -Preflight; no log line with a machine name; no call but a GET. Every test writes only under $TestDrive.
# The fixtures are documented, hand-written from the Learn schemas (tests/replication-restore/fixtures/modules/asr-replication-health): no item was ever observed.

BeforeDiscovery {
    # The coverage matrix, written once as data. ExpTotal -1 means that the result carries no scope; ExpRpo -1 means that no measurement is emitted.
    # A finding is written id:severity, in the order of the result.
    $script:MatrixCase = @(
        @{ Label = 'every item is healthy with an RPO'; Scenario = 'fixture:vault-a2a-healthy.json'; ExpState = 'complete'; ExpReason = 'none'; ExpTotal = 3; ExpInspected = 3; ExpSkipped = 0; ExpTimedOut = 0; ExpRpo = 120; ExpFinding = @() }
        @{ Label = 'one item has no RPO'; Scenario = 'fixture:vault-a2a-no-rpo.json'; ExpState = 'partial'; ExpReason = 'rpo-unavailable'; ExpTotal = 2; ExpInspected = 1; ExpSkipped = 1; ExpTimedOut = 0; ExpRpo = -1; ExpFinding = @() }
        @{ Label = 'the only item is a classic item'; Scenario = 'fixture:vault-classic.json'; ExpState = 'unavailable'; ExpReason = 'classic-retired'; ExpTotal = 1; ExpInspected = 0; ExpSkipped = 1; ExpTimedOut = 0; ExpRpo = -1; ExpFinding = @('classic-retired:high') }
        @{ Label = 'a classic item stands next to three healthy ones'; Scenario = 'fixture:vault-classic.json+fixture:vault-a2a-healthy.json'; ExpState = 'partial'; ExpReason = 'classic-retired'; ExpTotal = 4; ExpInspected = 3; ExpSkipped = 1; ExpTimedOut = 0; ExpRpo = -1; ExpFinding = @('classic-retired:high') }
        @{ Label = 'the items are hybrid (modernized VMware and Hyper-V)'; Scenario = 'fixture:vault-hybrid.json'; ExpState = 'partial'; ExpReason = 'rpo-unavailable'; ExpTotal = 2; ExpInspected = 0; ExpSkipped = 2; ExpTimedOut = 0; ExpRpo = -1; ExpFinding = @() }
        @{ Label = 'a hybrid item stands next to three healthy ones'; Scenario = 'fixture:vault-hybrid.json+fixture:vault-a2a-healthy.json'; ExpState = 'partial'; ExpReason = 'rpo-unavailable'; ExpTotal = 5; ExpInspected = 3; ExpSkipped = 2; ExpTimedOut = 0; ExpRpo = -1; ExpFinding = @() }
        @{ Label = 'the vault holds no replicated item'; Scenario = 'empty'; ExpState = 'not-applicable'; ExpReason = 'no-replicated-items'; ExpTotal = -1; ExpInspected = 0; ExpSkipped = 0; ExpTimedOut = 0; ExpRpo = -1; ExpFinding = @() }
    )

    # What the replication health of an item reads as. The service writes Normal, Warning and Critical; every other word, an empty one and an absent member are unknown and
    # are never read as healthy. A word that only the culture equates with a documented one is unknown too.
    $script:HealthCase = @(
        @{ Word = 'Normal'; ExpFinding = @() }
        @{ Word = 'Warning'; ExpFinding = @('replication-health-warning:medium') }
        @{ Word = 'Critical'; ExpFinding = @('replication-health-critical:high') }
        @{ Word = 'None'; ExpFinding = @('replication-health-unrecognized:medium') }
        @{ Word = 'Degraded'; ExpFinding = @('replication-health-unrecognized:medium') }
        @{ Word = ''; ExpFinding = @('replication-health-unrecognized:medium') }
        @{ Word = '<absent>'; ExpFinding = @('replication-health-unrecognized:medium') }
        @{ Word = 'normal'; ExpFinding = @('replication-health-unrecognized:medium') }
        @{ Word = 'NORMAL'; ExpFinding = @('replication-health-unrecognized:medium') }
        @{ Word = 'warning'; ExpFinding = @('replication-health-unrecognized:medium') }
        @{ Word = 'critical'; ExpFinding = @('replication-health-unrecognized:medium') }
        @{ Word = ('Normal' + [char]0x200B); ExpFinding = @('replication-health-unrecognized:medium') }
        @{ Word = ('Nor' + [char]0xAD + 'mal'); ExpFinding = @('replication-health-unrecognized:medium') }
        @{ Word = ('Critical' + [char]0x200B); ExpFinding = @('replication-health-unrecognized:medium') }
        @{ Word = ('Warning' + [char]0xAD); ExpFinding = @('replication-health-unrecognized:medium') }
        @{ Word = 'Normal '; ExpFinding = @('replication-health-unrecognized:medium') }
    )

    # The threshold against the three RPOs of the healthy fixture (30, 120 and 45 seconds). An RPO above the threshold is a finding; one that equals it is not.
    $script:ThresholdCase = @(
        @{ Threshold = 29; ExpOrdinal = @(1, 2, 3) }
        @{ Threshold = 30; ExpOrdinal = @(2, 3) }
        @{ Threshold = 44; ExpOrdinal = @(2, 3) }
        @{ Threshold = 45; ExpOrdinal = @(2) }
        @{ Threshold = 119; ExpOrdinal = @(2) }
        @{ Threshold = 120; ExpOrdinal = @() }
        @{ Threshold = 121; ExpOrdinal = @() }
        @{ Threshold = 31622400; ExpOrdinal = @() }
    )

    # The options that make a run unavailable(customer-config) before any call, and the bounds that are still fine. {vault} stands for the vault id of the test.
    $script:BadOptionCase = @(
        @{ Label = 'vaultId is absent'; Given = @{ maxItems = 10 }; Problem = 'vaultId' }
        @{ Label = 'vaultId is null'; Given = @{ vaultId = $null }; Problem = 'vaultId' }
        @{ Label = 'vaultId is empty'; Given = @{ vaultId = '' }; Problem = 'vaultId' }
        @{ Label = 'vaultId is blank'; Given = @{ vaultId = '   ' }; Problem = 'vaultId' }
        @{ Label = 'vaultId is a number'; Given = @{ vaultId = 7 }; Problem = 'vaultId' }
        @{ Label = 'vaultId is a list'; Given = @{ vaultId = @('{vault}') }; Problem = 'vaultId' }
        @{ Label = 'vaultId is no resource id'; Given = @{ vaultId = 'not-an-id' }; Problem = 'vaultId'; Shape = $true }
        @{ Label = 'vaultId names a group and no vault'; Given = @{ vaultId = '/subscriptions/00000000-0000-0000-0000-000000000003/resourceGroups/rg-vault-test' }; Problem = 'vaultId'; Shape = $true }
        @{ Label = 'vaultId is the id of a replicated item'; Given = @{ vaultId = '{item}' }; Problem = 'vaultId'; Shape = $true }
        @{ Label = 'maxItems is 0'; Given = @{ vaultId = '{vault}'; maxItems = 0 }; Problem = 'maxItems' }
        @{ Label = 'maxItems is 501'; Given = @{ vaultId = '{vault}'; maxItems = 501 }; Problem = 'maxItems' }
        @{ Label = 'maxItems is negative'; Given = @{ vaultId = '{vault}'; maxItems = -1 }; Problem = 'maxItems' }
        @{ Label = 'maxItems is a text'; Given = @{ vaultId = '{vault}'; maxItems = '100' }; Problem = 'maxItems' }
        @{ Label = 'maxItems has a fraction'; Given = @{ vaultId = '{vault}'; maxItems = 100.5 }; Problem = 'maxItems' }
        @{ Label = 'maxItems is a boolean'; Given = @{ vaultId = '{vault}'; maxItems = $true }; Problem = 'maxItems' }
        @{ Label = 'maxItems is null'; Given = @{ vaultId = '{vault}'; maxItems = $null }; Problem = 'maxItems' }
        @{ Label = 'maxItems is a list'; Given = @{ vaultId = '{vault}'; maxItems = @(5) }; Problem = 'maxItems' }
        @{ Label = 'maxItems is beyond the range of an integer'; Given = @{ vaultId = '{vault}'; maxItems = 9223372036854775807 }; Problem = 'maxItems' }
        @{ Label = 'rpoThresholdSeconds is 0'; Given = @{ vaultId = '{vault}'; rpoThresholdSeconds = 0 }; Problem = 'rpoThresholdSeconds' }
        @{ Label = 'rpoThresholdSeconds is 31622401'; Given = @{ vaultId = '{vault}'; rpoThresholdSeconds = 31622401 }; Problem = 'rpoThresholdSeconds' }
        @{ Label = 'rpoThresholdSeconds is negative'; Given = @{ vaultId = '{vault}'; rpoThresholdSeconds = -30 }; Problem = 'rpoThresholdSeconds' }
        @{ Label = 'rpoThresholdSeconds is a text'; Given = @{ vaultId = '{vault}'; rpoThresholdSeconds = '60' }; Problem = 'rpoThresholdSeconds' }
        @{ Label = 'rpoThresholdSeconds has a fraction'; Given = @{ vaultId = '{vault}'; rpoThresholdSeconds = 60.5 }; Problem = 'rpoThresholdSeconds' }
        @{ Label = 'rpoThresholdSeconds is a boolean'; Given = @{ vaultId = '{vault}'; rpoThresholdSeconds = $false }; Problem = 'rpoThresholdSeconds' }
        @{ Label = 'rpoThresholdSeconds is null'; Given = @{ vaultId = '{vault}'; rpoThresholdSeconds = $null }; Problem = 'rpoThresholdSeconds' }
        @{ Label = 'rpoThresholdSeconds is beyond the range of an integer'; Given = @{ vaultId = '{vault}'; rpoThresholdSeconds = 9223372036854775807 }; Problem = 'rpoThresholdSeconds' }
    )
    # The cases that -Preflight can judge: the shape of a vault id belongs to the client, so the module does not check it before a call.
    $script:BadOptionPreflightCase = @($script:BadOptionCase | Where-Object { -not $_.ContainsKey('Shape') })
    $script:GoodOptionCase = @(
        @{ Label = 'only the vault'; Given = @{ vaultId = '{vault}' } }
        @{ Label = 'maxItems is 1'; Given = @{ vaultId = '{vault}'; maxItems = 1 } }
        @{ Label = 'maxItems is 500'; Given = @{ vaultId = '{vault}'; maxItems = 500 } }
        @{ Label = 'maxItems arrives as a whole double'; Given = @{ vaultId = '{vault}'; maxItems = 50.0 } }
        @{ Label = 'rpoThresholdSeconds is 1'; Given = @{ vaultId = '{vault}'; rpoThresholdSeconds = 1 } }
        @{ Label = 'rpoThresholdSeconds is 31622400'; Given = @{ vaultId = '{vault}'; rpoThresholdSeconds = 31622400 } }
        @{ Label = 'rpoThresholdSeconds arrives as a long'; Given = @{ vaultId = '{vault}'; rpoThresholdSeconds = [long]600 } }
        @{ Label = 'an option that the module does not know is ignored'; Given = @{ vaultId = '{vault}'; somethingElse = 'x' } }
    )
}

BeforeAll {
    $script:RepoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..' '..' '..')).Path
    $script:ModuleNamesBefore = @(Get-Module -All | ForEach-Object { $_.Name })
    . (Join-Path $PSScriptRoot '..' '..' 'replication-restore' '_common.ps1')
    . (Join-Path $PSScriptRoot '..' '..' 'replication-restore' 'AsrTestSupport.ps1')
    . (Join-Path $PSScriptRoot '..' '..' 'replication-restore' 'fixtures' 'matrix' 'DefaultsProposal.ps1')
    . (Join-Path $PSScriptRoot '..' '..' 'stage-framework' 'fixtures' 'rbac' 'RbacTestSupport.ps1')
    $script:NoAzure = Enter-NoAzureGuard -Root $TestDrive
    $script:Lib = Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'lib'
    Import-Module (Join-Path $script:Lib 'StageModule.Common.psm1') -ErrorAction Stop
    Import-Module (Join-Path $script:Lib 'AsrReplication.psm1') -ErrorAction Stop
    $script:ModulePath = Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'stage-modules' 'protect' 'asr-replication-health.ps1'
    $script:FixtureRoot = Join-Path $script:RepoRoot 'tests' 'replication-restore' 'fixtures' 'modules' 'asr-replication-health'
    $script:ArtifactRelative = 'stage-modules/protect/asr-replication-health/items.json'

    function Get-HealthFixtureItem {
        # The items of one fixture file, with every token of it expanded to the ids of the test (the JSON holds tokens only: a fixture may not hold a GUID). A name is vm-secret-<n>, so that a
        # test can look for it; -Offset shifts every number, so that two fixtures can stand in one vault without a repeated id.
        param([Parameter(Mandatory)][string]$Name, [int]$Offset = 0)
        $text = [System.IO.File]::ReadAllText((Join-Path $script:FixtureRoot $Name))
        $container = Get-AsrTestId -Kind 'container'
        $subscription = Get-AsrTestId -Kind 'subscription'
        foreach ($hit in @([regex]::Matches($text, '<(?<kind>item-id|name|source-machine-id)-(?<n>[0-9]+)>') | Sort-Object -Property Index -Descending)) {
            $number = [int]$hit.Groups['n'].Value + $Offset
            $kind = $hit.Groups['kind'].Value
            $replacement = "/subscriptions/$subscription/resourceGroups/rg-src-test/providers/Microsoft.Compute/virtualMachines/vm-secret-$number"
            if ($kind -ceq 'item-id') { $replacement = $container + '/replicationProtectedItems/vm-secret-' + $number }
            if ($kind -ceq 'name') { $replacement = 'vm-secret-' + $number }
            $text = $text.Remove($hit.Index, $hit.Length).Insert($hit.Index, $replacement)
        }
        $text = $text.Replace('<recovery-group-id-1>', (Get-AsrTestId -Kind 'recovery-group'))
        $text = $text.Replace('<network-id-1>', "/subscriptions/$subscription/resourceGroups/rg-dr-test/providers/Microsoft.Network/virtualNetworks/vnet-dr-test")
        $text = $text.Replace('<job-id-1>', ((Get-AsrTestId -Kind 'vault') + '/replicationJobs/' + (Get-AsrTestId -Kind 'job')))
        $document = ConvertFrom-Json -InputObject $text -AsHashtable
        @($document['value'])
    }

    function Get-HealthScenarioItem {
        # The items of a scenario of the matrix: a fixture, several fixtures joined by +, or an empty list (a vault that holds no item).
        param([Parameter(Mandatory)][string]$Scenario)
        if ($Scenario -ceq 'empty') { return @() }
        $items = [System.Collections.Generic.List[object]]::new()
        $offset = 0
        foreach ($part in $Scenario.Split('+')) {
            foreach ($item in @(Get-HealthFixtureItem -Name $part.Substring('fixture:'.Length) -Offset $offset)) { $items.Add($item) }
            $offset += 10
        }
        $items.ToArray()
    }

    function Get-HealthGeneratedItem {
        # One Azure-to-Azure item of the shape that the test support builds, for the tests that need many items or one item with a given health word or RPO.
        param([Parameter(Mandatory)][int]$Index, [string]$Health = 'Normal', [int]$Rpo = 30)
        $state = (New-AsrWorld).State
        $state.Health = $Health
        if ($Rpo -lt 0) { [void]$state.Details.Remove('rpoInSeconds') } else { $state.Details['rpoInSeconds'] = $Rpo }
        $body = New-AsrItemBody -State $state -Id ((Get-AsrTestId -Kind 'container') + '/replicationProtectedItems/vm-gen-' + $Index)
        $body
    }

    function Install-HealthWorld {
        # A fake Site Recovery service whose vault-level list answers with the given items (one page, or the given pages), behind Invoke-ScanAzRest.
        param([Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Item, [object[]]$Page)
        $world = New-AsrWorld
        if ($null -ne $Page) { $world.State.Pages = $Page } else { $world.State.Pages = @(@{ Items = @($Item); Next = $null }) }
        Install-AsrWorld -World $world
        $world
    }

    function Install-HealthFailure {
        # The vault-level list fails with the given HTTP status (no status is a transport failure).
        param([AllowNull()][object]$Status)
        $world = New-AsrWorld
        $fail = ${function:New-AsrWrapperError}
        $failure = & $fail -Status $Status
        Add-AsrFakeRoute -World $world -Method GET -Pattern '/replicationProtectedItems$' -Reply ({ throw $failure }.GetNewClosure())
        Install-AsrWorld -World $world
        $world
    }

    function Get-HealthContext {
        param([string]$ArtifactsDir = '', [Nullable[datetime]]$DeadlineUtc)
        if ($null -ne $DeadlineUtc) { New-AsrTestContext -ArtifactsDir $ArtifactsDir -DeadlineUtc $DeadlineUtc } else { New-AsrTestContext -ArtifactsDir $ArtifactsDir }
    }

    function Get-HealthOption {
        # The options of a case with the stand-ins of the vault and of an item replaced by their ids.
        param([Parameter(Mandatory)][hashtable]$Given)
        $options = @{}
        foreach ($key in $Given.Keys) {
            $value = $Given[$key]
            if ($value -is [string] -and $value -ceq '{vault}') { $value = Get-AsrTestId -Kind 'vault' }
            elseif ($value -is [string] -and $value -ceq '{item}') { $value = Get-AsrTestId -Kind 'item' }
            elseif ($value -is [array] -and $value.Count -eq 1 -and $value[0] -ceq '{vault}') { $value = @((Get-AsrTestId -Kind 'vault')) }
            $options[$key] = $value
        }
        $options
    }

    function Invoke-HealthModule {
        # One run of the script: the options with the vault of the test unless they name their own (-Exact leaves them as they are). -Extra adds parameters of the script itself, such as Preflight and WhatIf.
        param([hashtable]$Option = @{}, [pscustomobject]$Context = (Get-HealthContext), [hashtable]$Extra = @{}, [switch]$Exact)
        $table = @{}
        if (-not $Exact) { $table['vaultId'] = Get-AsrTestId -Kind 'vault' }
        foreach ($key in $Option.Keys) { $table[$key] = $Option[$key] }
        & $script:ModulePath -Context $Context -Options $table @Extra
    }

    function Get-HealthBulkItem {
        # Many items of one shape (an Azure-to-Azure item with an RPO of 30 seconds), made from one world: the tests of the default limit of the module need more than a hundred of them.
        param([Parameter(Mandatory)][int]$Count)
        $state = (New-AsrWorld).State
        $container = Get-AsrTestId -Kind 'container'
        @(for ($index = 1; $index -le $Count; $index++) { New-AsrItemBody -State $state -Id ($container + '/replicationProtectedItems/vm-bulk-' + $index) })
    }

    function Get-HealthFindingText {
        # The findings of a result as id:severity, in the order of the result.
        param([Parameter(Mandatory)][pscustomobject]$Result)
        @($Result.findings | ForEach-Object { $_.id + ':' + $_.severity })
    }

    function Get-HealthNoInfoFinding {
        # The findings that are about an item or about the module, without the notes of severity info that only say what to do.
        param([Parameter(Mandatory)][pscustomobject]$Result)
        @($Result.findings | Where-Object { -not [string]::Equals([string]$_.severity, 'info', [System.StringComparison]::Ordinal) } | ForEach-Object { $_.id + ':' + $_.severity })
    }
}

AfterAll {
    Exit-NoAzureGuard -Saved $script:NoAzure
    Remove-ModuleLoadedSince -Before $script:ModuleNamesBefore -RepoRoot $script:RepoRoot
}

Describe 'the coverage matrix of the module' {

    BeforeEach {
        $script:Clock = New-AsrFakeClock
        $clock = $script:Clock
        Mock -CommandName Get-AsrNow -MockWith ({ $clock.Now }.GetNewClosure())
        Mock -CommandName Get-AsrNow -ModuleName AsrReplication -MockWith ({ $clock.Now }.GetNewClosure())
    }

    It 'gives <Label> the coverage <ExpState> with the reason <ExpReason>' -ForEach $script:MatrixCase {
        $world = Install-HealthWorld -Item @(Get-HealthScenarioItem -Scenario $Scenario)
        $result = Invoke-HealthModule
        $result.coverage.state | Should -BeExactly $ExpState
        if ($ExpReason -ceq 'none') { $result.coverage.PSObject.Properties['reason'] | Should -BeNullOrEmpty }
        else { $result.coverage.reason | Should -BeExactly $ExpReason }
        $world.Calls.Count | Should -Be 1
    }

    It 'gives <Label> the scope that the matrix names, and the units add up to the total' -ForEach $script:MatrixCase {
        [void](Install-HealthWorld -Item @(Get-HealthScenarioItem -Scenario $Scenario))
        $result = Invoke-HealthModule
        if ($ExpTotal -lt 0) {
            $result.coverage.PSObject.Properties['scope'] | Should -BeNullOrEmpty
            $result.coverage.fraction | Should -Be 0
        }
        else {
            $scope = $result.coverage.scope
            $scope.unit | Should -BeExactly 'item'
            $scope.total | Should -Be $ExpTotal
            $scope.inspected | Should -Be $ExpInspected
            $scope.skipped | Should -Be $ExpSkipped
            $scope.timedOut | Should -Be $ExpTimedOut
            $scope.failed | Should -Be 0
            ($scope.inspected + $scope.skipped + $scope.timedOut + $scope.failed) | Should -Be $scope.total
            $result.coverage.fraction | Should -Be ([double]$ExpInspected / [double]$ExpTotal)
        }
    }

    It 'gives <Label> the findings that the matrix names' -ForEach $script:MatrixCase {
        [void](Install-HealthWorld -Item @(Get-HealthScenarioItem -Scenario $Scenario))
        $result = Invoke-HealthModule
        @(Get-HealthNoInfoFinding -Result $result) | Should -Be @($ExpFinding)
    }

    It 'gives <Label> a measurement only when the matrix names one, and then its maximum' -ForEach $script:MatrixCase {
        [void](Install-HealthWorld -Item @(Get-HealthScenarioItem -Scenario $Scenario))
        $result = Invoke-HealthModule
        ($result.measurements -is [System.Array]) | Should -BeTrue
        if ($ExpRpo -lt 0) { @($result.measurements).Count | Should -Be 0 }
        else {
            @($result.measurements).Count | Should -Be 1
            $result.measurements[0].value | Should -Be $ExpRpo
        }
    }

    It 'returns for <Label> one native result that is valid under the stage-result contract, for the module and the stage, advisory and not required' -ForEach $script:MatrixCase {
        [void](Install-HealthWorld -Item @(Get-HealthScenarioItem -Scenario $Scenario))
        $output = @(Invoke-HealthModule)
        $output.Count | Should -Be 1
        $result = $output[0]
        (Test-StageModuleResult -Result $result).Valid | Should -BeTrue
        $result.schemaVersion | Should -BeExactly '2.0'
        $result.stage | Should -BeExactly 'protect'
        $result.module.id | Should -BeExactly 'asr-replication-health'
        $result.mode | Should -BeExactly 'advisory'
        $result.required | Should -BeFalse
    }

    It 'never counts a classic item as covered, whatever stands next to it' {
        [void](Install-HealthWorld -Item @(Get-HealthScenarioItem -Scenario 'fixture:vault-classic.json+fixture:vault-a2a-healthy.json'))
        $result = Invoke-HealthModule
        $result.coverage.state | Should -Not -BeExactly 'complete'
        $result.coverage.scope.inspected | Should -BeLessThan $result.coverage.scope.total
        @($result.findings | Where-Object { $_.id -ceq 'classic-retired' }).Count | Should -Be 1
    }

    It 'names the classic item in the finding, with the retirement and with what to do, and no machine name in its words' {
        [void](Install-HealthWorld -Item @(Get-HealthScenarioItem -Scenario 'fixture:vault-classic.json'))
        $finding = @((Invoke-HealthModule).findings | Where-Object { $_.id -ceq 'classic-retired' })
        $finding.Count | Should -Be 1
        $finding[0].severity | Should -BeExactly 'high'
        $finding[0].category | Should -BeExactly 'posture'
        $finding[0].resourceRef | Should -Be ((Get-AsrTestId -Kind 'container') + '/replicationProtectedItems/vm-secret-1')
        $finding[0].title | Should -BeLike '*classic*March 2026*'
        $finding[0].title | Should -Not -BeLike '*vm-secret*'
        $finding[0].remediation | Should -BeLike '*modernized replication appliance*'
        $finding[0].remediation | Should -Not -BeLike '*vm-secret*'
    }

    It 'treats a list of one item and a list of many alike: the one item is not unrolled into something else' {
        [void](Install-HealthWorld -Item @((Get-HealthGeneratedItem -Index 1)))
        $result = Invoke-HealthModule
        $result.coverage.state | Should -BeExactly 'complete'
        $result.coverage.scope.total | Should -Be 1
        $result.measurements[0].value | Should -Be 30
    }

    It 'reads the items of every page, in the order of the service, and counts them all' {
        $first = @((Get-HealthGeneratedItem -Index 1 -Rpo 10), (Get-HealthGeneratedItem -Index 2 -Rpo 20))
        $second = @((Get-HealthGeneratedItem -Index 3 -Rpo 90))
        $link = 'https://management.azure.com' + (Get-AsrTestId -Kind 'vault') + '/replicationProtectedItems?api-version=2026-07-01&$skiptoken=1'
        $world = Install-HealthWorld -Item @() -Page @(@{ Items = $first; Next = $link }, @{ Items = $second; Next = $null })
        $result = Invoke-HealthModule
        $result.coverage.scope.total | Should -Be 3
        $result.coverage.scope.inspected | Should -Be 3
        $result.measurements[0].value | Should -Be 90
        $world.Calls.Count | Should -Be 2
    }
}

Describe 'the health of an item' {

    BeforeEach {
        $script:Clock = New-AsrFakeClock
        $clock = $script:Clock
        Mock -CommandName Get-AsrNow -MockWith ({ $clock.Now }.GetNewClosure())
        Mock -CommandName Get-AsrNow -ModuleName AsrReplication -MockWith ({ $clock.Now }.GetNewClosure())
    }

    It 'reads the health word [<Word>] of the only item as the findings <ExpFinding>' -ForEach $script:HealthCase {
        $item = Get-HealthGeneratedItem -Index 1
        if ($Word -ceq '<absent>') { [void]$item.properties.Remove('replicationHealth') } else { $item.properties.replicationHealth = $Word }
        [void](Install-HealthWorld -Item @($item))
        $result = Invoke-HealthModule
        @(Get-HealthNoInfoFinding -Result $result) | Should -Be @($ExpFinding)
        $result.coverage.state | Should -BeExactly 'complete'
    }

    It 'puts a finding of the health of item <Ordinal> at that item, with the ordinal in its title and no word of the service in it' -ForEach @(@{ Ordinal = 1 }, @{ Ordinal = 2 }, @{ Ordinal = 3 }) {
        $items = @((Get-HealthGeneratedItem -Index 1), (Get-HealthGeneratedItem -Index 2), (Get-HealthGeneratedItem -Index 3))
        $items[$Ordinal - 1].properties.replicationHealth = 'Critical'
        [void](Install-HealthWorld -Item $items)
        $finding = @((Invoke-HealthModule).findings | Where-Object { $_.id -ceq 'replication-health-critical' })
        $finding.Count | Should -Be 1
        $finding[0].resourceRef | Should -Be ((Get-AsrTestId -Kind 'container') + '/replicationProtectedItems/vm-gen-' + $Ordinal)
        $finding[0].title | Should -BeLike "*item $Ordinal*"
        $finding[0].category | Should -BeExactly 'recovery'
        $finding[0].remediation | Should -Not -BeNullOrEmpty
    }

    It 'gives an unrecognized health word a title that quotes nothing of the answer' {
        $item = Get-HealthGeneratedItem -Index 1
        $item.properties.replicationHealth = 'vm-secret-looking-word'
        [void](Install-HealthWorld -Item @($item))
        $finding = @((Invoke-HealthModule).findings | Where-Object { $_.id -ceq 'replication-health-unrecognized' })
        $finding.Count | Should -Be 1
        $finding[0].title | Should -Not -BeLike '*vm-secret*'
        $finding[0].remediation | Should -Not -BeLike '*vm-secret*'
    }

    It 'points the finding at the vault when an item has no id' {
        $item = Get-HealthGeneratedItem -Index 1 -Health 'Critical'
        [void]$item.Remove('id')
        [void](Install-HealthWorld -Item @($item))
        $found = @((Invoke-HealthModule).findings | Where-Object { $_.id -ceq 'replication-health-critical' })
        $found.Count | Should -Be 1
        $found[0].resourceRef | Should -BeExactly (Get-AsrTestId -Kind 'vault')
    }

    It 'reads the health of a hybrid item too: a Warning of a modernized VMware item is a finding' {
        $items = @(Get-HealthScenarioItem -Scenario 'fixture:vault-hybrid.json')
        $items[0].properties.replicationHealth = 'Warning'
        [void](Install-HealthWorld -Item $items)
        $result = Invoke-HealthModule
        @(Get-HealthNoInfoFinding -Result $result) | Should -Be @('replication-health-warning:medium')
        $result.coverage.reason | Should -BeExactly 'rpo-unavailable'
    }

    It 'reads no health finding for a classic item: its only finding is the retirement' {
        $items = @(Get-HealthScenarioItem -Scenario 'fixture:vault-classic.json')
        $items[0].properties.replicationHealth = 'Critical'
        [void](Install-HealthWorld -Item $items)
        @(Get-HealthNoInfoFinding -Result (Invoke-HealthModule)) | Should -Be @('classic-retired:high')
    }
}

Describe 'the RPO threshold (evidence only unless rpoThresholdSeconds is set)' {

    BeforeEach {
        $script:Clock = New-AsrFakeClock
        $clock = $script:Clock
        Mock -CommandName Get-AsrNow -MockWith ({ $clock.Now }.GetNewClosure())
        Mock -CommandName Get-AsrNow -ModuleName AsrReplication -MockWith ({ $clock.Now }.GetNewClosure())
    }

    It 'makes no finding of an RPO when no threshold is set, however high the RPO' {
        [void](Install-HealthWorld -Item @(Get-HealthScenarioItem -Scenario 'fixture:vault-a2a-healthy.json'))
        $result = Invoke-HealthModule
        @($result.findings).Count | Should -Be 0
        $result.measurements[0].value | Should -Be 120
    }

    It 'with the threshold <Threshold> finds the items <ExpOrdinal> above it and no other, one medium finding each, in the order of the items' -ForEach $script:ThresholdCase {
        [void](Install-HealthWorld -Item @(Get-HealthScenarioItem -Scenario 'fixture:vault-a2a-healthy.json'))
        $result = Invoke-HealthModule -Option @{ rpoThresholdSeconds = $Threshold }
        $found = @($result.findings | Where-Object { $_.id -ceq 'replication-rpo-above-threshold' })
        $found.Count | Should -Be @($ExpOrdinal).Count
        $position = 0
        foreach ($ordinal in @($ExpOrdinal)) {
            $found[$position].severity | Should -BeExactly 'medium'
            $found[$position].category | Should -BeExactly 'recovery'
            $found[$position].title | Should -BeLike "*item $ordinal*"
            $found[$position].resourceRef | Should -Be ((Get-AsrTestId -Kind 'container') + '/replicationProtectedItems/vm-secret-' + $ordinal)
            $position++
        }
        @($result.findings | Where-Object { $_.id -cne 'replication-rpo-above-threshold' }).Count | Should -Be 0
    }

    It 'invents no threshold: the same RPO is a finding with a threshold below it and evidence only without one' {
        $item = Get-HealthGeneratedItem -Index 1 -Rpo 3600
        [void](Install-HealthWorld -Item @($item))
        @((Invoke-HealthModule).findings).Count | Should -Be 0
        [void](Install-HealthWorld -Item @($item))
        @((Invoke-HealthModule -Option @{ rpoThresholdSeconds = 3599 }).findings).Count | Should -Be 1
    }

    It 'makes no finding for an item that has no RPO, with a threshold or without one' {
        [void](Install-HealthWorld -Item @(Get-HealthScenarioItem -Scenario 'fixture:vault-hybrid.json'))
        $result = Invoke-HealthModule -Option @{ rpoThresholdSeconds = 1 }
        @($result.findings | Where-Object { $_.id -ceq 'replication-rpo-above-threshold' }).Count | Should -Be 0
    }

    It 'puts the finding of the health of an item before the finding of its RPO' {
        $item = Get-HealthGeneratedItem -Index 1 -Health 'Warning' -Rpo 500
        [void](Install-HealthWorld -Item @($item))
        @(Get-HealthNoInfoFinding -Result (Invoke-HealthModule -Option @{ rpoThresholdSeconds = 100 })) | Should -Be @('replication-health-warning:medium', 'replication-rpo-above-threshold:medium')
    }

    It 'writes the RPO and the threshold in the title of the finding, as numbers of the invariant culture' {
        $item = Get-HealthGeneratedItem -Index 1
        $item.properties.providerSpecificDetails.rpoInSeconds = 120.5
        [void](Install-HealthWorld -Item @($item))
        $saved = [System.Threading.Thread]::CurrentThread.CurrentCulture
        try {
            [System.Threading.Thread]::CurrentThread.CurrentCulture = [cultureinfo]::GetCultureInfo('de-DE')
            $result = Invoke-HealthModule -Option @{ rpoThresholdSeconds = 100 }
        }
        finally { [System.Threading.Thread]::CurrentThread.CurrentCulture = $saved }
        $found = @($result.findings | Where-Object { $_.id -ceq 'replication-rpo-above-threshold' })
        $found.Count | Should -Be 1
        $found[0].title | Should -BeLike '*item 1*the RPO is 120.5 seconds*threshold of 100 seconds*'
    }

    It 'checks the threshold of an item that was read in a partial result as well' {
        $items = @((Get-HealthGeneratedItem -Index 1 -Rpo 500), (Get-HealthGeneratedItem -Index 2 -Rpo -1))
        [void](Install-HealthWorld -Item $items)
        $result = Invoke-HealthModule -Option @{ rpoThresholdSeconds = 100 }
        $result.coverage.state | Should -BeExactly 'partial'
        @($result.findings | Where-Object { $_.id -ceq 'replication-rpo-above-threshold' }).Count | Should -Be 1
    }
}

Describe 'the measurement replication.rpo (names and units come from the registry reader, the value from Get-AsrRpoMeasurement)' {

    BeforeEach {
        $script:Clock = New-AsrFakeClock
        $clock = $script:Clock
        Mock -CommandName Get-AsrNow -MockWith ({ $clock.Now }.GetNewClosure())
        Mock -CommandName Get-AsrNow -ModuleName AsrReplication -MockWith ({ $clock.Now }.GetNewClosure())
    }

    It 'has the name and the unit of the row that Get-CanonicalMeasurementName returns, and the row exists' {
        $row = Get-CanonicalMeasurementName -Name 'replication.rpo'
        $row | Should -Not -BeNullOrEmpty -Because 'a null row means that the registry has no replication.rpo and the group stops (a the stage-module framework gap)'
        [void](Install-HealthWorld -Item @(Get-HealthScenarioItem -Scenario 'fixture:vault-a2a-healthy.json'))
        $measurement = (Invoke-HealthModule).measurements
        @($measurement).Count | Should -Be 1
        $measurement[0].name | Should -BeExactly $row.Name
        $measurement[0].unit | Should -BeExactly $row.Unit
        $row.Unit | Should -BeExactly 's'
    }

    It 'comes from the platform, with an observation time that is a UTC text with a Z' {
        [void](Install-HealthWorld -Item @(Get-HealthScenarioItem -Scenario 'fixture:vault-a2a-healthy.json'))
        $measurement = (Invoke-HealthModule).measurements[0]
        $measurement.source | Should -BeExactly 'platform'
        $measurement.observedAt | Should -Match '\A[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9:.]+Z\z'
    }

    It 'is what Get-AsrRpoMeasurement returns for the same items, field by field: the module builds no measurement of its own' {
        $items = @(Get-HealthScenarioItem -Scenario 'fixture:vault-a2a-healthy.json')
        [void](Install-HealthWorld -Item $items)
        $measurement = (Invoke-HealthModule).measurements[0]
        $expected = Get-AsrRpoMeasurement -Item @($items | ForEach-Object { ConvertTo-AsrItemSummary -Item $_ })
        $expected | Should -Not -BeNullOrEmpty
        $measurement.value | Should -Be $expected.value
        $measurement.observedAt | Should -BeExactly $expected.observedAt
        $measurement.name | Should -BeExactly $expected.name
        $measurement.unit | Should -BeExactly $expected.unit
        $measurement.source | Should -BeExactly $expected.source
    }

    It 'is the maximum of the RPOs, wherever the largest one stands in the list' -ForEach @(
        @{ Rpos = @(500, 20, 30); ExpMax = 500 }
        @{ Rpos = @(20, 500, 30); ExpMax = 500 }
        @{ Rpos = @(20, 30, 500); ExpMax = 500 }
        @{ Rpos = @(7); ExpMax = 7 }
        @{ Rpos = @(0, 0); ExpMax = 0 }
        @{ Rpos = @(31622400, 1); ExpMax = 31622400 }
    ) {
        $items = @(for ($index = 0; $index -lt $Rpos.Count; $index++) { Get-HealthGeneratedItem -Index ($index + 1) -Rpo $Rpos[$index] })
        [void](Install-HealthWorld -Item $items)
        $measurement = (Invoke-HealthModule).measurements
        @($measurement).Count | Should -Be 1
        $measurement[0].value | Should -Be $ExpMax
    }

    It 'is left out, never zero or an estimate, when an item reports no RPO: <Where>' -ForEach @(
        @{ Where = 'the first of two'; Rpos = @(-1, 90) }
        @{ Where = 'the last of two'; Rpos = @(90, -1) }
        @{ Where = 'the only item'; Rpos = @(-1) }
        @{ Where = 'the middle of three'; Rpos = @(10, -1, 90) }
    ) {
        $items = @(for ($index = 0; $index -lt $Rpos.Count; $index++) { Get-HealthGeneratedItem -Index ($index + 1) -Rpo $Rpos[$index] })
        [void](Install-HealthWorld -Item $items)
        $result = Invoke-HealthModule
        @($result.measurements).Count | Should -Be 0
        $result.coverage.state | Should -BeExactly 'partial'
        $result.coverage.reason | Should -BeExactly 'rpo-unavailable'
    }

    It 'is left out when an RPO is not a number: a text, a negative number and a boolean read as no RPO' -ForEach @(
        @{ Bad = '120' }
        @{ Bad = -5 }
        @{ Bad = $true }
    ) {
        $item = Get-HealthGeneratedItem -Index 1
        $item.properties.providerSpecificDetails.rpoInSeconds = $Bad
        [void](Install-HealthWorld -Item @($item))
        $result = Invoke-HealthModule
        @($result.measurements).Count | Should -Be 0
        $result.coverage.reason | Should -BeExactly 'rpo-unavailable'
    }

    It 'is left out when only some of the items were read, because the maximum of a part is not the worst case' {
        $items = @(1..4 | ForEach-Object { Get-HealthGeneratedItem -Index $_ -Rpo (10 * $_) })
        [void](Install-HealthWorld -Item $items)
        $result = Invoke-HealthModule -Option @{ maxItems = 2 }
        $result.coverage.state | Should -BeExactly 'partial'
        @($result.measurements).Count | Should -Be 0
    }

    It 'is left out when a classic item stands in the vault, because the RPO of a classic item is not read' {
        [void](Install-HealthWorld -Item @(Get-HealthScenarioItem -Scenario 'fixture:vault-classic.json+fixture:vault-a2a-healthy.json'))
        @((Invoke-HealthModule).measurements).Count | Should -Be 0
    }
}

Describe 'a read that fails' {

    BeforeEach {
        $script:Clock = New-AsrFakeClock
        $clock = $script:Clock
        Mock -CommandName Get-AsrNow -MockWith ({ $clock.Now }.GetNewClosure())
        Mock -CommandName Get-AsrNow -ModuleName AsrReplication -MockWith ({ $clock.Now }.GetNewClosure())
    }

    It 'gives a 403 the coverage unavailable with the reason rbac, a note of what to grant, no scope and no measurement' -ForEach @(@{ Status = 403 }, @{ Status = 401 }) {
        [void](Install-HealthFailure -Status $Status)
        $result = Invoke-HealthModule
        $result.coverage.state | Should -BeExactly 'unavailable'
        $result.coverage.reason | Should -BeExactly 'rbac'
        $result.coverage.PSObject.Properties['scope'] | Should -BeNullOrEmpty
        @($result.measurements).Count | Should -Be 0
        (Test-StageModuleResult -Result $result).Valid | Should -BeTrue
        $note = @($result.findings)
        $note.Count | Should -Be 1
        $note[0].severity | Should -BeExactly 'info'
        $note[0].category | Should -BeExactly 'configuration'
        $note[0].remediation | Should -BeLike '*Site Recovery*'
    }

    It 'lets a <Status> go to the orchestrator as the typed error <ErrorId>, which it reports as engine-error' -ForEach @(
        @{ Status = 404; ErrorId = 'Asr.NotFound' }
        @{ Status = 409; ErrorId = 'Asr.Conflict' }
        @{ Status = 400; ErrorId = 'Asr.Refused' }
        @{ Status = 429; ErrorId = 'Asr.Refused' }
        @{ Status = 500; ErrorId = 'Asr.NoResponse' }
        @{ Status = 503; ErrorId = 'Asr.NoResponse' }
    ) {
        [void](Install-HealthFailure -Status $Status)
        { Invoke-HealthModule } | Should -Throw -ErrorId $ErrorId
    }

    It 'lets a transport failure with no status go as Asr.NoResponse' {
        [void](Install-HealthFailure -Status $null)
        { Invoke-HealthModule } | Should -Throw -ErrorId 'Asr.NoResponse'
    }

    It 'lets an answer in a shape that the client refuses go as Asr.Refused' {
        $world = New-AsrWorld
        Add-AsrFakeRoute -World $world -Method GET -Pattern '/replicationProtectedItems$' -Reply { @{ value = 'not a list' } }
        Install-AsrWorld -World $world
        { Invoke-HealthModule } | Should -Throw -ErrorId 'Asr.Refused'
    }

    It 'lets an argument error that is not about the vault go as it is, and any other error with it' -ForEach @(
        @{ Label = 'an argument error about another parameter'; Kind = 'argument' }
        @{ Label = 'an error of no known kind'; Kind = 'invalid' }
    ) {
        if ($Kind -ceq 'argument') { Mock -CommandName Get-AsrReplicatedItem -MockWith { throw [System.ArgumentException]::new('a parameter of the call is wrong', 'Context') } }
        else { Mock -CommandName Get-AsrReplicatedItem -MockWith { throw [System.InvalidOperationException]::new('the client failed') } }
        $expected = $(if ($Kind -ceq 'argument') { [System.ArgumentException] } else { [System.InvalidOperationException] })
        { Invoke-HealthModule } | Should -Throw -ExceptionType $expected
    }

    It 'never maps a failure that is not a 401 or 403 to rbac' {
        [void](Install-HealthFailure -Status 404)
        $failure = $null
        try { [void](Invoke-HealthModule) } catch { $failure = $_ }
        $failure | Should -Not -BeNullOrEmpty
        $failure.FullyQualifiedErrorId | Should -BeExactly 'Asr.NotFound'
    }
}

Describe 'the deadline of the context (partial(timeout), and the items that were read before it are kept)' {

    BeforeEach {
        $script:Clock = New-AsrFakeClock
        Add-Member -InputObject $script:Clock -NotePropertyName Step -NotePropertyValue 0
        $clock = $script:Clock
        # The module reads the clock once at its start, once for each item while a deadline is set, and once at its end, and each of its reads moves the clock on by Step seconds (a test sets
        # $script:Clock.Step). The reads of the client do not move it, so that their number cannot change the instant at which an item is reached.
        Mock -CommandName Get-AsrNow -MockWith ({
                $clock.Reads++
                if ($clock.Reads -gt $clock.MaxReads) { throw 'the fake clock was read too often: a loop that never ends' }
                $moment = $clock.Now
                $clock.Now = $moment.AddSeconds($clock.Step)
                $moment
            }.GetNewClosure())
        Mock -CommandName Get-AsrNow -ModuleName AsrReplication -MockWith ({ $clock.Start }.GetNewClosure())
    }

    It 'ends as partial(timeout) with no call when the deadline <Label>' -ForEach @(
        @{ Label = 'passed an hour ago'; Seconds = -3600 }
        @{ Label = 'passed a second ago'; Seconds = -1 }
        @{ Label = 'is this very instant'; Seconds = 0 }
    ) {
        $world = Install-HealthWorld -Item @(Get-HealthScenarioItem -Scenario 'fixture:vault-a2a-healthy.json')
        $result = Invoke-HealthModule -Context (Get-HealthContext -DeadlineUtc $script:Clock.Start.AddSeconds($Seconds))
        $result.coverage.state | Should -BeExactly 'partial'
        $result.coverage.reason | Should -BeExactly 'timeout'
        $result.coverage.scope.unit | Should -BeExactly 'item'
        $result.coverage.scope.total | Should -Be 0
        $result.coverage.scope.inspected | Should -Be 0
        $result.coverage.scope.timedOut | Should -Be 0
        $result.coverage.fraction | Should -Be 0
        $world.Calls.Count | Should -Be 0
        @($result.findings).Count | Should -Be 0
        @($result.measurements).Count | Should -Be 0
        (Test-StageModuleResult -Result $result).Valid | Should -BeTrue
    }

    It 'reads the list when the deadline is one second ahead and the clock does not move' {
        $world = Install-HealthWorld -Item @(Get-HealthScenarioItem -Scenario 'fixture:vault-a2a-healthy.json')
        $result = Invoke-HealthModule -Context (Get-HealthContext -DeadlineUtc $script:Clock.Start.AddSeconds(1))
        $result.coverage.state | Should -BeExactly 'complete'
        $world.Calls.Count | Should -Be 1
    }

    It 'stops at the item that the clock reaches at the deadline: <Label>' -ForEach @(
        @{ Label = 'a deadline between the second and the third item'; AfterSeconds = 25; ExpInspected = 2 }
        @{ Label = 'a deadline that is exactly the instant at which the third item is reached'; AfterSeconds = 30; ExpInspected = 2 }
        @{ Label = 'a deadline one second after the instant at which the third item is reached'; AfterSeconds = 31; ExpInspected = 3 }
        @{ Label = 'a deadline that is the instant at which the first item is reached'; AfterSeconds = 10; ExpInspected = 0 }
        @{ Label = 'a deadline after the last item'; AfterSeconds = 600; ExpInspected = 5 }
    ) {
        $script:Clock.Step = 10
        [void](Install-HealthWorld -Item @(1..5 | ForEach-Object { Get-HealthGeneratedItem -Index $_ -Rpo (10 * $_) }))
        $result = Invoke-HealthModule -Context (Get-HealthContext -DeadlineUtc $script:Clock.Start.AddSeconds($AfterSeconds))
        $scope = $result.coverage.scope
        $scope.total | Should -Be 5
        $scope.inspected | Should -Be $ExpInspected
        $scope.timedOut | Should -Be (5 - $ExpInspected)
        $scope.skipped | Should -Be 0
        $scope.failed | Should -Be 0
        if ($ExpInspected -eq 5) {
            $result.coverage.state | Should -BeExactly 'complete'
            @($result.measurements).Count | Should -Be 1
            $result.measurements[0].value | Should -Be 50
        }
        else {
            $result.coverage.state | Should -BeExactly 'partial'
            $result.coverage.reason | Should -BeExactly 'timeout'
            $result.coverage.fraction | Should -Be ([double]$ExpInspected / 5.0)
            @($result.measurements).Count | Should -Be 0
        }
        (Test-StageModuleResult -Result $result).Valid | Should -BeTrue
    }

    It 'makes no finding for an item that the deadline kept it from reaching, and one for an item that it reached (<Label>)' -ForEach @(
        @{ Label = 'the deadline comes before the fourth item'; AfterSeconds = 25; ExpCritical = 0; ExpAbove = 2 }
        @{ Label = 'the deadline comes after the last item'; AfterSeconds = 600; ExpCritical = 1; ExpAbove = 5 }
    ) {
        $script:Clock.Step = 10
        $items = @(1..5 | ForEach-Object { Get-HealthGeneratedItem -Index $_ -Rpo 500 })
        $items[3].properties.replicationHealth = 'Critical'
        [void](Install-HealthWorld -Item $items)
        $result = Invoke-HealthModule -Option @{ rpoThresholdSeconds = 100 } -Context (Get-HealthContext -DeadlineUtc $script:Clock.Start.AddSeconds($AfterSeconds))
        @($result.findings | Where-Object { $_.id -ceq 'replication-health-critical' }).Count | Should -Be $ExpCritical
        @($result.findings | Where-Object { $_.id -ceq 'replication-rpo-above-threshold' }).Count | Should -Be $ExpAbove
    }

    It 'gives the reason timeout before the reason item-limit when both hold, and counts every item once' {
        $script:Clock.Step = 10
        [void](Install-HealthWorld -Item @(1..5 | ForEach-Object { Get-HealthGeneratedItem -Index $_ }))
        $result = Invoke-HealthModule -Option @{ maxItems = 3 } -Context (Get-HealthContext -DeadlineUtc $script:Clock.Start.AddSeconds(25))
        $result.coverage.state | Should -BeExactly 'partial'
        $result.coverage.reason | Should -BeExactly 'timeout'
        $scope = $result.coverage.scope
        $scope.total | Should -Be 5
        $scope.inspected | Should -Be 2
        $scope.timedOut | Should -Be 1
        $scope.skipped | Should -Be 2
    }

    It 'asks the clock nothing per item when the context has no deadline, however far the clock moves' -ForEach @(
        @{ Form = 'no member DeadlineUtc' }
        @{ Form = 'a member DeadlineUtc that is null' }
    ) {
        $script:Clock.Step = 100000
        [void](Install-HealthWorld -Item @(1..5 | ForEach-Object { Get-HealthGeneratedItem -Index $_ }))
        $context = Get-HealthContext
        if ($Form -clike '*null') { $context | Add-Member -NotePropertyName DeadlineUtc -NotePropertyValue $null }
        $result = Invoke-HealthModule -Context $context
        $result.coverage.state | Should -BeExactly 'complete'
        $result.coverage.scope.inspected | Should -Be 5
        $script:Clock.Reads | Should -BeLessThan 6 -Because 'the module reads the clock at its start and at its end, and the client reads it for the measurement'
    }

    It 'reads a deadline that is <Label>' -ForEach @(
        @{ Label = 'a UTC date that has passed'; Kind = 'Utc'; ExpState = 'partial' }
        @{ Label = 'a date of unspecified kind that has passed, as UTC'; Kind = 'Unspecified'; ExpState = 'partial' }
        @{ Label = 'a UTC date that is ahead'; Kind = 'UtcAhead'; ExpState = 'complete' }
        @{ Label = 'a date of unspecified kind that is ahead, as UTC'; Kind = 'UnspecifiedAhead'; ExpState = 'complete' }
    ) {
        [void](Install-HealthWorld -Item @(Get-HealthGeneratedItem -Index 1))
        $past = $script:Clock.Start.AddSeconds(-5)
        $ahead = $script:Clock.Start.AddSeconds(5)
        $deadline = switch ($Kind) {
            'Utc' { $past }
            'UtcAhead' { $ahead }
            'Unspecified' { [datetime]::SpecifyKind($past, [System.DateTimeKind]::Unspecified) }
            'UnspecifiedAhead' { [datetime]::SpecifyKind($ahead, [System.DateTimeKind]::Unspecified) }
        }
        (Invoke-HealthModule -Context (Get-HealthContext -DeadlineUtc $deadline)).coverage.state | Should -BeExactly $ExpState
    }

    It 'converts the deadline of a local date to UTC before it compares it' {
        [void](Install-HealthWorld -Item @(Get-HealthGeneratedItem -Index 1))
        $ahead = $script:Clock.Start.AddSeconds(5).ToLocalTime()
        $ahead.Kind | Should -Be ([System.DateTimeKind]::Local)
        (Invoke-HealthModule -Context (Get-HealthContext -DeadlineUtc $ahead)).coverage.state | Should -BeExactly 'complete'
        $passed = $script:Clock.Start.AddSeconds(-5).ToLocalTime()
        (Invoke-HealthModule -Context (Get-HealthContext -DeadlineUtc $passed)).coverage.state | Should -BeExactly 'partial'
    }

    It 'refuses a deadline that is not a date, as an error of the call and not as a missing deadline' {
        [void](Install-HealthWorld -Item @(Get-HealthGeneratedItem -Index 1))
        $context = Get-HealthContext
        $context | Add-Member -NotePropertyName DeadlineUtc -NotePropertyValue 'tomorrow'
        { Invoke-HealthModule -Context $context } | Should -Throw -ExceptionType ([System.ArgumentException])
    }

    It 'turns a failed read into partial(timeout) when the deadline had passed by then' {
        $world = New-AsrWorld
        $clock = $script:Clock
        $fail = ${function:New-AsrWrapperError}
        Add-AsrFakeRoute -World $world -Method GET -Pattern '/replicationProtectedItems$' -Reply ({ $clock.Now = $clock.Now.AddMinutes(30); throw (& $fail -Status $null) }.GetNewClosure())
        Install-AsrWorld -World $world
        $result = Invoke-HealthModule -Context (Get-HealthContext -DeadlineUtc $script:Clock.Start.AddMinutes(10))
        $result.coverage.state | Should -BeExactly 'partial'
        $result.coverage.reason | Should -BeExactly 'timeout'
        $result.coverage.scope.inspected | Should -Be 0
        $result.coverage.scope.total | Should -Be 0
        @($result.findings).Count | Should -Be 0
        (Test-StageModuleResult -Result $result).Valid | Should -BeTrue
    }

    It 'lets a failed read go as Asr.NoResponse when the deadline has not passed by then' -ForEach @(@{ Status = $null }, @{ Status = 503 }) {
        [void](Install-HealthFailure -Status $Status)
        { Invoke-HealthModule -Context (Get-HealthContext -DeadlineUtc $script:Clock.Start.AddMinutes(10)) } | Should -Throw -ErrorId 'Asr.NoResponse'
    }

    It 'lets a failed read that is no transport failure go as its own error, whatever the clock says' {
        $world = New-AsrWorld
        $clock = $script:Clock
        $fail = ${function:New-AsrWrapperError}
        Add-AsrFakeRoute -World $world -Method GET -Pattern '/replicationProtectedItems$' -Reply ({ $clock.Now = $clock.Now.AddMinutes(30); throw (& $fail -Status 404) }.GetNewClosure())
        Install-AsrWorld -World $world
        { Invoke-HealthModule -Context (Get-HealthContext -DeadlineUtc $script:Clock.Start.AddMinutes(10)) } | Should -Throw -ErrorId 'Asr.NotFound'
    }
}

Describe 'the item limit maxItems (the items that were not read are counted in scope.skipped)' {

    BeforeEach {
        $script:Clock = New-AsrFakeClock
        $clock = $script:Clock
        Mock -CommandName Get-AsrNow -MockWith ({ $clock.Now }.GetNewClosure())
        Mock -CommandName Get-AsrNow -ModuleName AsrReplication -MockWith ({ $clock.Now }.GetNewClosure())
    }

    It 'reads <Count> items with the limit <Max> as <ExpState> with <ExpInspected> inspected and <ExpSkipped> skipped' -ForEach @(
        @{ Max = 1; Count = 1; ExpState = 'complete'; ExpInspected = 1; ExpSkipped = 0 }
        @{ Max = 3; Count = 3; ExpState = 'complete'; ExpInspected = 3; ExpSkipped = 0 }
        @{ Max = 3; Count = 2; ExpState = 'complete'; ExpInspected = 2; ExpSkipped = 0 }
        @{ Max = 3; Count = 4; ExpState = 'partial'; ExpInspected = 3; ExpSkipped = 1 }
        @{ Max = 2; Count = 3; ExpState = 'partial'; ExpInspected = 2; ExpSkipped = 1 }
        @{ Max = 1; Count = 4; ExpState = 'partial'; ExpInspected = 1; ExpSkipped = 3 }
    ) {
        $world = Install-HealthWorld -Item @(1..$Count | ForEach-Object { Get-HealthGeneratedItem -Index $_ -Rpo (10 * $_) })
        $result = Invoke-HealthModule -Option @{ maxItems = $Max }
        $result.coverage.state | Should -BeExactly $ExpState
        $result.coverage.scope.total | Should -Be $Count
        $result.coverage.scope.inspected | Should -Be $ExpInspected
        $result.coverage.scope.skipped | Should -Be $ExpSkipped
        $result.coverage.scope.timedOut | Should -Be 0
        $result.coverage.scope.failed | Should -Be 0
        $world.Calls.Count | Should -Be 1 -Because 'the limit is on the items that are evaluated; the list is read to its end'
        if ($ExpState -ceq 'partial') {
            $result.coverage.reason | Should -BeExactly 'item-limit'
            @($result.measurements).Count | Should -Be 0 -Because 'the maximum of a part of the items is not the worst case'
            $note = @($result.findings | Where-Object { $_.id -ceq 'item-limit' })
            $note.Count | Should -Be 1
            $note[0].severity | Should -BeExactly 'info'
            $note[0].category | Should -BeExactly 'configuration'
            $note[0].remediation | Should -BeLike '*maxItems*'
        }
        else {
            @($result.findings | Where-Object { $_.id -ceq 'item-limit' }).Count | Should -Be 0
            @($result.measurements).Count | Should -Be 1
        }
        (Test-StageModuleResult -Result $result).Valid | Should -BeTrue
    }

    It 'has the default limit of 100 items: <Count> items are <ExpState> with <ExpSkipped> skipped' -ForEach @(
        @{ Count = 100; ExpState = 'complete'; ExpSkipped = 0 }
        @{ Count = 101; ExpState = 'partial'; ExpSkipped = 1 }
    ) {
        [void](Install-HealthWorld -Item @(Get-HealthBulkItem -Count $Count))
        $result = Invoke-HealthModule
        $result.coverage.state | Should -BeExactly $ExpState
        $result.coverage.scope.total | Should -Be $Count
        $result.coverage.scope.skipped | Should -Be $ExpSkipped
    }

    It 'evaluates no item beyond the limit: no finding of its health, its retirement or its RPO' {
        $items = @(
            (Get-HealthGeneratedItem -Index 1 -Rpo 10)
            (Get-HealthGeneratedItem -Index 2 -Health 'Critical' -Rpo 999)
            (Get-HealthScenarioItem -Scenario 'fixture:vault-classic.json')
        )
        [void](Install-HealthWorld -Item $items)
        $result = Invoke-HealthModule -Option @{ maxItems = 1; rpoThresholdSeconds = 100 }
        @(Get-HealthNoInfoFinding -Result $result).Count | Should -Be 0
        $result.coverage.reason | Should -BeExactly 'item-limit'
    }

    It 'evaluates the items of the limit in the order of the list, and says what it left out' {
        $items = @(1..4 | ForEach-Object { Get-HealthGeneratedItem -Index $_ -Health 'Warning' })
        [void](Install-HealthWorld -Item $items)
        $found = @((Invoke-HealthModule -Option @{ maxItems = 2 }).findings | Where-Object { $_.id -ceq 'replication-health-warning' })
        $found.Count | Should -Be 2
        $found[0].title | Should -BeLike '*item 1*'
        $found[1].title | Should -BeLike '*item 2*'
    }
}

Describe 'the reason of a partial or unavailable result when several things hold (priority: timeout, item-limit, classic-retired, rpo-unavailable)' {

    BeforeEach {
        $script:Clock = New-AsrFakeClock
        $clock = $script:Clock
        Mock -CommandName Get-AsrNow -MockWith ({ $clock.Now }.GetNewClosure())
        Mock -CommandName Get-AsrNow -ModuleName AsrReplication -MockWith ({ $clock.Now }.GetNewClosure())
    }

    It 'gives <Label> the coverage <ExpState> with the reason <ExpReason>' -ForEach @(
        @{ Label = 'a classic item and an item without an RPO'; Scenario = 'fixture:vault-classic.json+fixture:vault-a2a-no-rpo.json'; Max = 100; ExpState = 'partial'; ExpReason = 'classic-retired' }
        @{ Label = 'a classic item and a hybrid item'; Scenario = 'fixture:vault-classic.json+fixture:vault-hybrid.json'; Max = 100; ExpState = 'partial'; ExpReason = 'classic-retired' }
        @{ Label = 'a hybrid item and an item without an RPO'; Scenario = 'fixture:vault-hybrid.json+fixture:vault-a2a-no-rpo.json'; Max = 100; ExpState = 'partial'; ExpReason = 'rpo-unavailable' }
        @{ Label = 'three classic items and the limit 100'; Scenario = 'fixture:vault-classic.json+fixture:vault-classic.json+fixture:vault-classic.json'; Max = 100; ExpState = 'unavailable'; ExpReason = 'classic-retired' }
        @{ Label = 'three classic items and the limit 3'; Scenario = 'fixture:vault-classic.json+fixture:vault-classic.json+fixture:vault-classic.json'; Max = 3; ExpState = 'unavailable'; ExpReason = 'classic-retired' }
        @{ Label = 'three classic items and the limit 2'; Scenario = 'fixture:vault-classic.json+fixture:vault-classic.json+fixture:vault-classic.json'; Max = 2; ExpState = 'partial'; ExpReason = 'item-limit' }
        @{ Label = 'a classic item, an item without an RPO and more items than the limit'; Scenario = 'fixture:vault-classic.json+fixture:vault-a2a-no-rpo.json+fixture:vault-a2a-healthy.json'; Max = 3; ExpState = 'partial'; ExpReason = 'item-limit' }
        @{ Label = 'items without an RPO and more items than the limit'; Scenario = 'fixture:vault-a2a-no-rpo.json+fixture:vault-a2a-healthy.json'; Max = 2; ExpState = 'partial'; ExpReason = 'item-limit' }
    ) {
        [void](Install-HealthWorld -Item @(Get-HealthScenarioItem -Scenario $Scenario))
        $result = Invoke-HealthModule -Option @{ maxItems = $Max }
        $result.coverage.state | Should -BeExactly $ExpState
        $result.coverage.reason | Should -BeExactly $ExpReason
        $scope = $result.coverage.scope
        ($scope.inspected + $scope.skipped + $scope.timedOut + $scope.failed) | Should -Be $scope.total
        (Test-StageModuleResult -Result $result).Valid | Should -BeTrue
    }

    It 'counts a classic item of a vault of classic items as skipped and none as inspected' {
        [void](Install-HealthWorld -Item @(Get-HealthScenarioItem -Scenario 'fixture:vault-classic.json+fixture:vault-classic.json'))
        $result = Invoke-HealthModule
        $result.coverage.scope.total | Should -Be 2
        $result.coverage.scope.inspected | Should -Be 0
        $result.coverage.scope.skipped | Should -Be 2
        @($result.findings | Where-Object { $_.id -ceq 'classic-retired' }).Count | Should -Be 2
        $result.coverage.fraction | Should -Be 0
    }
}

Describe 'the evidence file (the result holds pointers only; the facts of every item are in a file under the artifacts folder)' {

    BeforeEach {
        $script:Clock = New-AsrFakeClock
        $clock = $script:Clock
        Mock -CommandName Get-AsrNow -MockWith ({ $clock.Now }.GetNewClosure())
        Mock -CommandName Get-AsrNow -ModuleName AsrReplication -MockWith ({ $clock.Now }.GetNewClosure())
    }

    It 'writes items.json under the artifacts folder, alone, and points at it from the result' {
        [void](Install-HealthWorld -Item @(Get-HealthScenarioItem -Scenario 'fixture:vault-a2a-healthy.json'))
        $artifacts = Join-Path $TestDrive 'evidence-pointer'
        $output = @(Invoke-HealthModule -Context (Get-HealthContext -ArtifactsDir $artifacts))
        $output.Count | Should -Be 1
        $result = $output[0]
        $result.evidence.artifactPath | Should -BeExactly $script:ArtifactRelative
        @($result.evidence.PSObject.Properties).Count | Should -Be 1
        (Test-StageModuleResult -Result $result).Valid | Should -BeTrue
        $file = Join-Path $artifacts 'stage-modules' 'protect' 'asr-replication-health' 'items.json'
        Test-Path -LiteralPath $file -PathType Leaf | Should -BeTrue
        @(Get-ChildItem -LiteralPath $artifacts -Recurse -File).Count | Should -Be 1
    }

    It 'writes the file as UTF-8 text with no byte order mark' {
        [void](Install-HealthWorld -Item @(Get-HealthScenarioItem -Scenario 'fixture:vault-a2a-healthy.json'))
        $artifacts = Join-Path $TestDrive 'evidence-bom'
        [void](Invoke-HealthModule -Context (Get-HealthContext -ArtifactsDir $artifacts))
        $bytes = [System.IO.File]::ReadAllBytes((Join-Path $artifacts 'stage-modules' 'protect' 'asr-replication-health' 'items.json'))
        $bytes.Length | Should -BeGreaterThan 3
        ($bytes[0] -eq 0xEF -and $bytes[1] -eq 0xBB -and $bytes[2] -eq 0xBF) | Should -BeFalse
        { [System.Text.UTF8Encoding]::new($false, $true).GetString($bytes) } | Should -Not -Throw
    }

    It 'holds for every item the ordinal, the kind, the health, the states, the allowed operations, the active location and the RPO, and no name' {
        [void](Install-HealthWorld -Item @(Get-HealthScenarioItem -Scenario 'fixture:vault-a2a-healthy.json'))
        $artifacts = Join-Path $TestDrive 'evidence-content'
        [void](Invoke-HealthModule -Context (Get-HealthContext -ArtifactsDir $artifacts))
        $text = [System.IO.File]::ReadAllText((Join-Path $artifacts 'stage-modules' 'protect' 'asr-replication-health' 'items.json'))
        $document = ConvertFrom-Json -InputObject $text -AsHashtable
        ((@($document.Keys) | Sort-Object -CaseSensitive) -join ',') | Should -BeExactly 'items,listed,schemaVersion'
        $document['schemaVersion'] | Should -Be 1
        $document['listed'] | Should -Be 3
        @($document['items']).Count | Should -Be 3
        $member = 'activeLocation,allowedOperations,kind,lastHeartbeatUtc,ordinal,protectionState,replicationHealth,rpoCalculatedUtc,rpoSeconds,testFailoverState'
        for ($index = 0; $index -lt 3; $index++) {
            ((@($document['items'][$index].Keys) | Sort-Object -CaseSensitive) -join ',') | Should -BeExactly $member
            $document['items'][$index]['ordinal'] | Should -Be ($index + 1)
            $document['items'][$index]['kind'] | Should -BeExactly 'a2a'
            $document['items'][$index]['replicationHealth'] | Should -BeExactly 'Normal'
        }
        $first = $document['items'][0]
        $second = $document['items'][1]
        $third = $document['items'][2]
        (@($first['allowedOperations']) -join ',') | Should -BeExactly 'PlannedFailover,UnplannedFailover,DisableProtection,TestFailover'
        $first['activeLocation'] | Should -BeExactly 'Primary'
        $first['rpoSeconds'] | Should -Be 30
        (@($second['allowedOperations']) -join ',') | Should -BeExactly 'DisableProtection,TestFailover'
        $second['activeLocation'] | Should -BeExactly 'Recovery'
        $second['rpoSeconds'] | Should -Be 120
        (@($third['allowedOperations']) -join ',') | Should -BeExactly 'TestFailoverCleanup'
        $third['testFailoverState'] | Should -BeExactly 'WaitingForCompletion'
        $third['protectionState'] | Should -BeExactly 'Protected'
        $text | Should -Match '"rpoCalculatedUtc":\s*"2026-11-07T11:59:30\.0000000Z"'
        $text | Should -Match '"lastHeartbeatUtc":\s*"2026-11-07T11:59:55\.0000000Z"'
        $text | Should -Not -Match 'vm-secret|rsv-test-01|rg-vault-test|rg-src-test|rg-dr-test|/subscriptions|00000000-0000-0000-0000|replicationFabrics'
    }

    It 'writes a list of one operation as a list, and an item that carries no operation as an empty list' {
        $items = @((Get-HealthGeneratedItem -Index 1), (Get-HealthGeneratedItem -Index 2))
        $items[0].properties.allowedOperations = @('TestFailover')
        $items[1].properties.allowedOperations = @()
        [void](Install-HealthWorld -Item $items)
        $artifacts = Join-Path $TestDrive 'evidence-lists'
        [void](Invoke-HealthModule -Context (Get-HealthContext -ArtifactsDir $artifacts))
        $text = [System.IO.File]::ReadAllText((Join-Path $artifacts 'stage-modules' 'protect' 'asr-replication-health' 'items.json'))
        $document = ConvertFrom-Json -InputObject $text -AsHashtable
        ($document['items'][0]['allowedOperations'] -is [System.Collections.IList]) | Should -BeTrue
        @($document['items'][0]['allowedOperations']).Count | Should -Be 1
        ($document['items'][1]['allowedOperations'] -is [System.Collections.IList]) | Should -BeTrue
        @($document['items'][1]['allowedOperations']).Count | Should -Be 0
    }

    It 'writes what the service did not say as null, for the items that carry no RPO (a hybrid item and a classic one)' {
        [void](Install-HealthWorld -Item @(Get-HealthScenarioItem -Scenario 'fixture:vault-hybrid.json+fixture:vault-classic.json'))
        $artifacts = Join-Path $TestDrive 'evidence-null'
        [void](Invoke-HealthModule -Context (Get-HealthContext -ArtifactsDir $artifacts))
        $document = ConvertFrom-Json -InputObject ([System.IO.File]::ReadAllText((Join-Path $artifacts 'stage-modules' 'protect' 'asr-replication-health' 'items.json'))) -AsHashtable
        $document['listed'] | Should -Be 3
        $document['items'][0]['kind'] | Should -BeExactly 'vmware-modernized'
        $document['items'][1]['kind'] | Should -BeExactly 'hyperv'
        $document['items'][2]['kind'] | Should -BeExactly 'vmware-classic'
        foreach ($entry in @($document['items'])) {
            $entry['rpoSeconds'] | Should -BeNullOrEmpty
            $entry['rpoCalculatedUtc'] | Should -BeNullOrEmpty
            $entry['allowedOperations'] | Should -Not -BeNullOrEmpty -Because 'an item of every kind carries its allowed operations'
        }
    }

    It 'lists every item that the vault answered, also the ones beyond the limit, with their ordinals in the order of the list' {
        [void](Install-HealthWorld -Item @(1..4 | ForEach-Object { Get-HealthGeneratedItem -Index $_ }))
        $artifacts = Join-Path $TestDrive 'evidence-limit'
        [void](Invoke-HealthModule -Option @{ maxItems = 2 } -Context (Get-HealthContext -ArtifactsDir $artifacts))
        $document = ConvertFrom-Json -InputObject ([System.IO.File]::ReadAllText((Join-Path $artifacts 'stage-modules' 'protect' 'asr-replication-health' 'items.json'))) -AsHashtable
        $document['listed'] | Should -Be 4
        (@($document['items'] | ForEach-Object { $_['ordinal'] }) -join ',') | Should -BeExactly '1,2,3,4'
    }

    It 'points the finding of an item at the entry of that item, and the notes at nothing' {
        $items = @(Get-HealthScenarioItem -Scenario 'fixture:vault-classic.json+fixture:vault-a2a-healthy.json')
        $items[2].properties.replicationHealth = 'Critical'
        [void](Install-HealthWorld -Item $items)
        $result = Invoke-HealthModule -Option @{ rpoThresholdSeconds = 100; maxItems = 3 } -Context (Get-HealthContext -ArtifactsDir (Join-Path $TestDrive 'evidence-refs'))
        $health = @($result.findings | Where-Object { $_.id -ceq 'replication-health-critical' })
        $health.Count | Should -Be 1
        $health[0].evidenceRef | Should -BeExactly ($script:ArtifactRelative + '#items/3')
        $rpo = @($result.findings | Where-Object { $_.id -ceq 'replication-rpo-above-threshold' })
        $rpo.Count | Should -Be 1
        $rpo[0].evidenceRef | Should -BeExactly ($script:ArtifactRelative + '#items/3')
        $classic = @($result.findings | Where-Object { $_.id -ceq 'classic-retired' })
        $classic.Count | Should -Be 1
        $classic[0].evidenceRef | Should -BeExactly ($script:ArtifactRelative + '#items/1')
        $note = @($result.findings | Where-Object { $_.id -ceq 'item-limit' })
        $note.Count | Should -Be 1
        $note[0].PSObject.Properties['evidenceRef'] | Should -BeNullOrEmpty
    }

    It 'overwrites the file of an earlier run, and a second run is no error' {
        [void](Install-HealthWorld -Item @(Get-HealthScenarioItem -Scenario 'fixture:vault-a2a-healthy.json'))
        $artifacts = Join-Path $TestDrive 'evidence-twice'
        [void](Invoke-HealthModule -Context (Get-HealthContext -ArtifactsDir $artifacts))
        [void](Install-HealthWorld -Item @(Get-HealthGeneratedItem -Index 1))
        $result = Invoke-HealthModule -Context (Get-HealthContext -ArtifactsDir $artifacts)
        $result.evidence.artifactPath | Should -BeExactly $script:ArtifactRelative
        $document = ConvertFrom-Json -InputObject ([System.IO.File]::ReadAllText((Join-Path $artifacts 'stage-modules' 'protect' 'asr-replication-health' 'items.json'))) -AsHashtable
        $document['listed'] | Should -Be 1
    }

    It 'writes no file and gives no pointer when the context has no artifacts folder: <Label>' -ForEach @(
        @{ Label = 'an empty text'; Dir = '' }
        @{ Label = 'a blank text'; Dir = '   ' }
        @{ Label = 'no member at all'; Dir = '<absent>' }
    ) {
        [void](Install-HealthWorld -Item @(Get-HealthScenarioItem -Scenario 'fixture:vault-a2a-healthy.json'))
        $context = Get-HealthContext -ArtifactsDir $(if ($Dir -ceq '<absent>') { '' } else { $Dir })
        if ($Dir -ceq '<absent>') { [void]$context.PSObject.Properties.Remove('ArtifactsDir') }
        $result = Invoke-HealthModule -Context $context
        $result.PSObject.Properties['evidence'] | Should -BeNullOrEmpty
        @($result.findings | Where-Object { $null -ne $_.PSObject.Properties['evidenceRef'] }).Count | Should -Be 0
        @($result.findings).Count | Should -Be 0 -Because 'no file was tried, so no note says that one failed'
        $result.coverage.state | Should -BeExactly 'complete'
    }

    It 'writes no file when there is no item to write: an empty vault and a bad option' {
        $artifacts = Join-Path $TestDrive 'evidence-none'
        [void](Install-HealthWorld -Item @())
        $result = Invoke-HealthModule -Context (Get-HealthContext -ArtifactsDir $artifacts)
        $result.coverage.state | Should -BeExactly 'not-applicable'
        $result.PSObject.Properties['evidence'] | Should -BeNullOrEmpty
        $bad = Invoke-HealthModule -Option @{ maxItems = 0 } -Context (Get-HealthContext -ArtifactsDir $artifacts)
        $bad.coverage.reason | Should -BeExactly 'customer-config'
        Test-Path -LiteralPath $artifacts | Should -BeFalse
    }

    It 'writes no file when the deadline had passed before the list was read' {
        [void](Install-HealthWorld -Item @(Get-HealthScenarioItem -Scenario 'fixture:vault-a2a-healthy.json'))
        $artifacts = Join-Path $TestDrive 'evidence-deadline'
        $result = Invoke-HealthModule -Context (Get-HealthContext -ArtifactsDir $artifacts -DeadlineUtc $script:Clock.Start)
        $result.coverage.reason | Should -BeExactly 'timeout'
        Test-Path -LiteralPath $artifacts | Should -BeFalse
    }

    It 'still answers when the file cannot be written: a warning of fixed text, a note, and no pointer' {
        [void](Install-HealthWorld -Item @(Get-HealthScenarioItem -Scenario 'fixture:vault-a2a-healthy.json'))
        $blocker = Join-Path $TestDrive 'evidence-blocker'
        [System.IO.File]::WriteAllText($blocker, 'a file where a folder is needed')
        $WarningPreference = 'Continue'
        $stream = @(& { Invoke-HealthModule -Context (Get-HealthContext -ArtifactsDir (Join-Path $blocker 'inner')) } *>&1)
        $warning = @($stream | Where-Object { $_ -is [System.Management.Automation.WarningRecord] })
        $result = @($stream | Where-Object { $null -ne $_.PSObject.Properties['schemaVersion'] })
        $result.Count | Should -Be 1
        $warning.Count | Should -BeGreaterThan 0
        ([string]$warning[0]) | Should -Not -BeLike '*evidence-blocker*'
        ([string]$warning[0]) | Should -Not -BeLike '*vm-secret*'
        $result[0].coverage.state | Should -BeExactly 'complete'
        $result[0].PSObject.Properties['evidence'] | Should -BeNullOrEmpty
        $note = @($result[0].findings | Where-Object { $_.id -ceq 'evidence-not-written' })
        $note.Count | Should -Be 1
        $note[0].severity | Should -BeExactly 'info'
        $note[0].category | Should -BeExactly 'configuration'
        @($result[0].findings | Where-Object { $null -ne $_.PSObject.Properties['evidenceRef'] }).Count | Should -Be 0
        (Test-StageModuleResult -Result $result[0]).Valid | Should -BeTrue
    }

    It 'writes nothing under -WhatIf, still reads the list, and gives no pointer' {
        $world = Install-HealthWorld -Item @(Get-HealthScenarioItem -Scenario 'fixture:vault-a2a-healthy.json')
        $artifacts = Join-Path $TestDrive 'evidence-whatif'
        $result = Invoke-HealthModule -Context (Get-HealthContext -ArtifactsDir $artifacts) -Extra @{ WhatIf = $true }
        $world.Calls.Count | Should -Be 1
        $result.coverage.state | Should -BeExactly 'complete'
        $result.PSObject.Properties['evidence'] | Should -BeNullOrEmpty
        @($result.findings | Where-Object { $_.id -ceq 'evidence-not-written' }).Count | Should -Be 0
        Test-Path -LiteralPath $artifacts | Should -BeFalse
    }
}

Describe 'the options: a bad option is unavailable(customer-config) before any call, and the note names the option and quotes no value' {

    BeforeEach {
        $script:Clock = New-AsrFakeClock
        $clock = $script:Clock
        Mock -CommandName Get-AsrNow -MockWith ({ $clock.Now }.GetNewClosure())
        Mock -CommandName Get-AsrNow -ModuleName AsrReplication -MockWith ({ $clock.Now }.GetNewClosure())
    }

    It 'gives <Label> the coverage unavailable(customer-config), no scope, no measurement and no call' -ForEach $script:BadOptionCase {
        $world = Install-HealthWorld -Item @(Get-HealthGeneratedItem -Index 1)
        $result = Invoke-HealthModule -Option (Get-HealthOption -Given $Given) -Exact
        $result.coverage.state | Should -BeExactly 'unavailable'
        $result.coverage.reason | Should -BeExactly 'customer-config'
        $result.coverage.PSObject.Properties['scope'] | Should -BeNullOrEmpty
        @($result.measurements).Count | Should -Be 0
        $world.Calls.Count | Should -Be 0
        (Test-StageModuleResult -Result $result).Valid | Should -BeTrue
    }

    It 'names the option of <Label> in the one note, with what to set' -ForEach $script:BadOptionCase {
        [void](Install-HealthWorld -Item @(Get-HealthGeneratedItem -Index 1))
        $note = @((Invoke-HealthModule -Option (Get-HealthOption -Given $Given) -Exact).findings)
        $note.Count | Should -Be 1
        $note[0].id | Should -BeExactly 'customer-config'
        $note[0].severity | Should -BeExactly 'info'
        $note[0].category | Should -BeExactly 'configuration'
        $note[0].title | Should -BeLike "*$Problem*"
        $note[0].remediation | Should -BeLike "*options.$Problem*"
    }

    It 'names the first of the bad options, in the order vaultId, maxItems, rpoThresholdSeconds' -ForEach @(
        @{ Given = @{ maxItems = 0; rpoThresholdSeconds = 0 }; Problem = 'vaultId' }
        @{ Given = @{ vaultId = '{vault}'; maxItems = 0; rpoThresholdSeconds = 0 }; Problem = 'maxItems' }
        @{ Given = @{ vaultId = '{vault}'; rpoThresholdSeconds = 0 }; Problem = 'rpoThresholdSeconds' }
    ) {
        [void](Install-HealthWorld -Item @(Get-HealthGeneratedItem -Index 1))
        $note = @((Invoke-HealthModule -Option (Get-HealthOption -Given $Given) -Exact).findings)
        $note.Count | Should -Be 1
        $note[0].title | Should -BeLike "*$Problem*"
    }

    It 'quotes no value of an option in the result, whatever the option is' -ForEach @(
        @{ Name = 'vaultId' }
        @{ Name = 'maxItems' }
        @{ Name = 'rpoThresholdSeconds' }
    ) {
        $canary = 'vm-secret-canary-value'
        [void](Install-HealthWorld -Item @(Get-HealthGeneratedItem -Index 1))
        $given = @{ vaultId = (Get-AsrTestId -Kind 'vault') }
        $given[$Name] = $canary
        $result = Invoke-HealthModule -Option $given -Exact
        $result.coverage.reason | Should -BeExactly 'customer-config'
        (ConvertTo-Json -InputObject $result -Depth 10) | Should -Not -BeLike "*$canary*"
    }

    It 'accepts <Label> and reads the list once' -ForEach $script:GoodOptionCase {
        $world = Install-HealthWorld -Item @(Get-HealthGeneratedItem -Index 1)
        $result = Invoke-HealthModule -Option (Get-HealthOption -Given $Given) -Exact
        $result.coverage.state | Should -BeExactly 'complete'
        $world.Calls.Count | Should -Be 1
    }

    It 'is unavailable(customer-config) with the defaults of the descriptor alone, which name no vault' {
        $world = Install-HealthWorld -Item @(Get-HealthGeneratedItem -Index 1)
        $result = Invoke-HealthModule -Option @{ maxItems = 100 } -Exact
        $result.coverage.state | Should -BeExactly 'unavailable'
        $result.coverage.reason | Should -BeExactly 'customer-config'
        $world.Calls.Count | Should -Be 0
        (Test-StageModuleResult -Result $result).Valid | Should -BeTrue
    }

    It 'treats options that are null as no options, in the run and in the preflight' {
        $world = Install-HealthWorld -Item @(Get-HealthGeneratedItem -Index 1)
        (& $script:ModulePath -Context (Get-HealthContext) -Options $null).coverage.reason | Should -BeExactly 'customer-config'
        @(& $script:ModulePath -Context (Get-HealthContext) -Options $null -Preflight)[0].ok | Should -BeFalse
        $world.Calls.Count | Should -Be 0
    }

    It 'is unavailable(customer-config) when no options are given at all' {
        $world = Install-HealthWorld -Item @(Get-HealthGeneratedItem -Index 1)
        $result = & $script:ModulePath -Context (Get-HealthContext)
        $result.coverage.reason | Should -BeExactly 'customer-config'
        $world.Calls.Count | Should -Be 0
    }

    It 'reads the options in any letter case of the key, as a hashtable does' {
        $world = Install-HealthWorld -Item @(Get-HealthGeneratedItem -Index 1)
        $result = & $script:ModulePath -Context (Get-HealthContext) -Options @{ VAULTID = (Get-AsrTestId -Kind 'vault'); MAXITEMS = 5 }
        $result.coverage.state | Should -BeExactly 'complete'
        $world.Calls.Count | Should -Be 1
    }
}

Describe '-Preflight (the stage-module framework contract: rows, no call, no file, never a throw)' {

    BeforeEach {
        $script:Clock = New-AsrFakeClock
        $clock = $script:Clock
        Mock -CommandName Get-AsrNow -MockWith ({ $clock.Now }.GetNewClosure())
        Mock -CommandName Get-AsrNow -ModuleName AsrReplication -MockWith ({ $clock.Now }.GetNewClosure())
    }

    It 'answers one row customer-config that is ok when the options are good, and makes no call' {
        $world = Install-HealthWorld -Item @(Get-HealthGeneratedItem -Index 1)
        $rows = @(Invoke-HealthModule -Extra @{ Preflight = $true })
        $rows.Count | Should -Be 1
        $rows[0].id | Should -BeExactly 'customer-config'
        $rows[0].kind | Should -BeExactly 'customer-config'
        ($rows[0].ok -is [bool]) | Should -BeTrue
        $rows[0].ok | Should -BeTrue
        $rows[0].message | Should -Not -BeNullOrEmpty
        $world.Calls.Count | Should -Be 0
    }

    It 'answers ok = false for <Label>, with a message and a remediation that name the option and quote no value' -ForEach $script:BadOptionPreflightCase {
        $world = Install-HealthWorld -Item @(Get-HealthGeneratedItem -Index 1)
        $rows = @(Invoke-HealthModule -Option (Get-HealthOption -Given $Given) -Exact -Extra @{ Preflight = $true })
        $rows.Count | Should -Be 1
        $rows[0].id | Should -BeExactly 'customer-config'
        $rows[0].kind | Should -BeExactly 'customer-config'
        ($rows[0].ok -is [bool]) | Should -BeTrue
        $rows[0].ok | Should -BeFalse
        $rows[0].message | Should -BeLike "*$Problem*"
        $rows[0].remediation | Should -BeLike "*options.$Problem*"
        $world.Calls.Count | Should -Be 0
    }

    It 'leaves the shape of the vault id to the client, which is asked in the run and not in the preflight' {
        $world = Install-HealthWorld -Item @(Get-HealthGeneratedItem -Index 1)
        $rows = @(Invoke-HealthModule -Option @{ vaultId = 'not-an-id' } -Exact -Extra @{ Preflight = $true })
        $rows[0].ok | Should -BeTrue
        $world.Calls.Count | Should -Be 0
    }

    It 'never throws, whatever the context and the options are: <Label>' -ForEach @(
        @{ Label = 'a bare context'; Bare = $true; Given = @{ vaultId = '{vault}' } }
        @{ Label = 'options that are all bad'; Bare = $false; Given = @{ vaultId = $null; maxItems = 'x'; rpoThresholdSeconds = @(1, 2) } }
        @{ Label = 'options that hold more than the module knows'; Bare = $false; Given = @{ vaultId = '{vault}'; other = @{ nested = 1 } } }
    ) {
        [void](Install-HealthWorld -Item @(Get-HealthGeneratedItem -Index 1))
        $context = $(if ($Bare) { [pscustomobject]@{} } else { Get-HealthContext })
        { $script:Rows = @(Invoke-HealthModule -Option (Get-HealthOption -Given $Given) -Context $context -Exact -Extra @{ Preflight = $true }) } | Should -Not -Throw
        @($script:Rows).Count | Should -Be 1
    }

    It 'answers with no options at all' {
        $rows = @(& $script:ModulePath -Context (Get-HealthContext) -Preflight)
        $rows.Count | Should -Be 1
        $rows[0].ok | Should -BeFalse
    }

    It 'writes nothing and does not create the artifacts folder' {
        [void](Install-HealthWorld -Item @(Get-HealthGeneratedItem -Index 1))
        $artifacts = Join-Path $TestDrive 'preflight-none'
        [void](Invoke-HealthModule -Context (Get-HealthContext -ArtifactsDir $artifacts) -Extra @{ Preflight = $true })
        Test-Path -LiteralPath $artifacts | Should -BeFalse
    }
}

Describe 'the log lines of the module (no machine name, no id, no host output)' {

    BeforeEach {
        $script:Clock = New-AsrFakeClock
        $clock = $script:Clock
        Mock -CommandName Get-AsrNow -MockWith ({ $clock.Now }.GetNewClosure())
        Mock -CommandName Get-AsrNow -ModuleName AsrReplication -MockWith ({ $clock.Now }.GetNewClosure())
    }

    It 'writes verbose lines that name no machine, vault, group or subscription: <Label>' -ForEach @(
        @{ Label = 'healthy items, a threshold and an artifacts folder'; Scenario = 'fixture:vault-a2a-healthy.json'; Critical = $true; Blocked = $false; Failure = 0 }
        @{ Label = 'a classic item and a hybrid item'; Scenario = 'fixture:vault-classic.json+fixture:vault-hybrid.json'; Critical = $false; Blocked = $false; Failure = 0 }
        @{ Label = 'an artifacts folder that cannot be written'; Scenario = 'fixture:vault-a2a-healthy.json'; Critical = $false; Blocked = $true; Failure = 0 }
        @{ Label = 'a read that is refused'; Scenario = 'fixture:vault-a2a-healthy.json'; Critical = $false; Blocked = $false; Failure = 403 }
    ) {
        $items = @(Get-HealthScenarioItem -Scenario $Scenario)
        if ($Critical) { $items[1].properties.replicationHealth = 'Critical' }
        if ($Failure -gt 0) { [void](Install-HealthFailure -Status $Failure) } else { [void](Install-HealthWorld -Item $items) }
        $artifacts = Join-Path $TestDrive 'log-folder'
        if ($Blocked) {
            $artifacts = Join-Path $TestDrive 'log-blocker'
            [System.IO.File]::WriteAllText($artifacts, 'a file where a folder is needed')
            $artifacts = Join-Path $artifacts 'inner'
        }
        $VerbosePreference = 'Continue'
        $InformationPreference = 'Continue'
        $WarningPreference = 'Continue'
        $stream = @(& { Invoke-HealthModule -Option @{ rpoThresholdSeconds = 50 } -Context (Get-HealthContext -ArtifactsDir $artifacts) } *>&1)
        $record = @($stream | Where-Object { $null -eq $_.PSObject.Properties['schemaVersion'] })
        @($record | Where-Object { $_ -is [System.Management.Automation.VerboseRecord] }).Count | Should -BeGreaterThan 0
        @($record | Where-Object { $_ -is [System.Management.Automation.InformationRecord] }).Count | Should -Be 0 -Because 'a module never writes to the host'
        @($record | Where-Object { $_ -is [System.Management.Automation.ErrorRecord] }).Count | Should -Be 0
        $text = (@($record | ForEach-Object { [string]$_ }) -join "`n")
        $text | Should -Not -Match 'vm-secret|vm-gen|rsv-test-01|rg-vault-test|rg-src-test|rg-dr-test|00000000-0000-0000-0000|log-folder|log-blocker|/subscriptions'
    }
}

Describe 'the module reads and nothing else (call set: GET only; no reprotect, no failback)' {

    BeforeEach {
        $script:Clock = New-AsrFakeClock
        $clock = $script:Clock
        Mock -CommandName Get-AsrNow -MockWith ({ $clock.Now }.GetNewClosure())
        Mock -CommandName Get-AsrNow -ModuleName AsrReplication -MockWith ({ $clock.Now }.GetNewClosure())
    }

    It 'sends one GET to the list of replicated items of the vault and no other request, whatever the items hold' {
        $items = @(Get-HealthScenarioItem -Scenario 'fixture:vault-a2a-healthy.json+fixture:vault-classic.json+fixture:vault-hybrid.json')
        $world = Install-HealthWorld -Item $items
        [void](Invoke-HealthModule -Option @{ rpoThresholdSeconds = 40 } -Context (Get-HealthContext -ArtifactsDir (Join-Path $TestDrive 'read-only')))
        $world.Calls.Count | Should -Be 1
        $world.Calls[0].Method | Should -BeExactly 'GET'
        $world.Calls[0].Path | Should -BeExactly ((Get-AsrTestId -Kind 'vault') + '/replicationProtectedItems')
    }

    It 'calls no writer of the client: a reprotect, a failback, a test failover, a cleanup, a tag and a lease are never started' {
        $writer = @('Start-AsrTestFailover', 'Start-AsrTestFailoverCleanup', 'Start-AsrTestMigrate', 'Start-AsrTestMigrateCleanup', 'Set-AsrRunTags', 'Write-AsrLease')
        foreach ($name in $writer) {
            Mock -CommandName $name -MockWith { throw 'a writer of the client was called' }
            Mock -CommandName $name -ModuleName AsrReplication -MockWith { throw 'a writer of the client was called' }
        }
        $items = @(Get-HealthScenarioItem -Scenario 'fixture:vault-a2a-healthy.json+fixture:vault-classic.json')
        $items[1].properties.replicationHealth = 'Critical'
        [void](Install-HealthWorld -Item $items)
        $result = Invoke-HealthModule -Option @{ rpoThresholdSeconds = 40 } -Context (Get-HealthContext -ArtifactsDir (Join-Path $TestDrive 'read-only-writers'))
        $result.coverage.state | Should -BeExactly 'partial'
        foreach ($name in $writer) {
            Should -Invoke -CommandName $name -Exactly -Times 0
            Should -Invoke -CommandName $name -ModuleName AsrReplication -Exactly -Times 0
        }
    }
}

Describe 'the descriptor of the module (the stage-descriptor contract) and its row in the README' {

    BeforeAll {
        $script:DescriptorPath = Join-Path $script:RepoRoot 'src' 'manifests' 'catalog' 'stage-modules' 'protect' 'asr-replication-health.json'
        $script:SchemaPath = Join-Path $script:RepoRoot 'src' 'manifests' 'schema' 'stage-module-descriptor.schema.json'
        $script:RegistryPath = Join-Path $script:RepoRoot 'src' 'manifests' 'catalog' 'stage-modules' 'canonical-registry.json'
        $script:ReadmePath = Join-Path $script:RepoRoot 'src' 'manifests' 'catalog' 'stage-modules' 'README.md'
        $script:DescriptorText = [System.IO.File]::ReadAllText($script:DescriptorPath)
        $script:Descriptor = ConvertFrom-Json -InputObject $script:DescriptorText -Depth 50
        $script:Registry = ConvertFrom-Json -InputObject ([System.IO.File]::ReadAllText($script:RegistryPath)) -Depth 50
        Import-Module (Join-Path $script:Lib 'StageProfile.psm1') -ErrorAction Stop
        # A catalog of its own, so that the descriptor is judged alone and a defect of another descriptor cannot fail these tests.
        $script:CatalogRoot = Join-Path $TestDrive 'catalog'
        $folder = Join-Path $script:CatalogRoot 'stage-modules' 'protect'
        [void](New-Item -ItemType Directory -Path $folder -Force)
        Copy-Item -LiteralPath $script:DescriptorPath -Destination (Join-Path $folder 'asr-replication-health.json')
        $script:Catalog = @(Get-StageModuleCatalog -CatalogRoot $script:CatalogRoot)
    }

    BeforeEach {
        $script:Clock = New-AsrFakeClock
        $clock = $script:Clock
        Mock -CommandName Get-AsrNow -MockWith ({ $clock.Now }.GetNewClosure())
        Mock -CommandName Get-AsrNow -ModuleName AsrReplication -MockWith ({ $clock.Now }.GetNewClosure())
    }

    It 'validates against the descriptor schema' {
        Test-Json -Json $script:DescriptorText -Schema ([System.IO.File]::ReadAllText($script:SchemaPath)) | Should -BeTrue
    }

    It 'loads through the framework from a catalog of its own, as the one descriptor of the protect stage' {
        $script:Catalog.Count | Should -Be 1
        $script:Catalog[0].id | Should -BeExactly 'asr-replication-health'
        $script:Catalog[0].stage | Should -BeExactly 'protect'
    }

    It 'names its script by a plain file name, and that script is the module that the tests run, in the folder of the stage' {
        $script:Descriptor.implementation.script | Should -BeExactly (Split-Path -Leaf $script:ModulePath)
        (Split-Path -Leaf (Split-Path -Parent $script:ModulePath)) | Should -BeExactly $script:Descriptor.stage
        Test-Path -LiteralPath $script:ModulePath -PathType Leaf | Should -BeTrue
    }

    It 'carries the identity of the module: stage protect, class protection-posture, in development, native, advisory by default' {
        $d = $script:Descriptor
        $d.id | Should -BeExactly 'asr-replication-health'
        $d.stage | Should -BeExactly 'protect'
        $d.class | Should -BeExactly 'protection-posture'
        $d.status | Should -BeExactly 'in-development'
        $d.maturity | Should -BeExactly 'ga'
        $d.native | Should -BeTrue
        $d.tier | Should -BeExactly 'P1'
        $d.group | Should -BeExactly 'replication-restore'
        $d.weight | Should -Be 0
        $d.verdictSource | Should -BeExactly 'cloud-side'
        (@($d.appliesTo) -join ',') | Should -BeExactly 'vm-disk'
    }

    It 'has the defaults of the matrix in every CELL type, read from defaults-proposal.json: advisory, never required, and on only where the matrix says on' {
        $byType = $script:Descriptor.defaults.byCellType
        $matrix = Get-ProposedDefaultRow -Id 'asr-replication-health'
        (@($byType.PSObject.Properties.Name) | Sort-Object -CaseSensitive) -join ',' | Should -BeExactly 'analytics,forensic,recovery-twin-ephemeral,recovery-twin-persistent,validation-twin'
        (@($matrix.Keys) | Sort-Object -CaseSensitive) -join ',' | Should -BeExactly 'analytics,forensic,recovery-twin-ephemeral,recovery-twin-persistent,validation-twin'
        foreach ($property in @($byType.PSObject.Properties)) {
            $property.Value.enabled | Should -Be $matrix[$property.Name].enabled -Because "the matrix says that the module is on: $($matrix[$property.Name].enabled) in $($property.Name)"
            $property.Value.mode | Should -BeExactly 'advisory'
            $property.Value.required | Should -BeFalse
        }
    }

    It 'names the customer-config prerequisite, the custom role at the vault that holds the one action of its read, no billing and no egress' {
        $d = $script:Descriptor
        @($d.prerequisites).Count | Should -Be 1
        $d.prerequisites[0].id | Should -BeExactly 'customer-config'
        $d.prerequisites[0].kind | Should -BeExactly 'customer-config'
        @($d.identityRoles).Count | Should -Be 1
        $d.identityRoles[0].kind | Should -BeExactly 'custom'
        $d.identityRoles[0].name | Should -BeExactly 'Forge Site Recovery Health Reader'
        $d.identityRoles[0].scope | Should -BeExactly 'vault'
        @($d.identityRoles[0].actions) | Should -Be @('Microsoft.RecoveryServices/vaults/replicationProtectedItems/read')
        $d.identityRoles[0].reason | Should -BeLike 'provisional until a live run confirms the role design*'
        $d.billing.model | Should -BeExactly 'none'
        $d.billing.unit | Should -BeExactly 'none'
        $d.billing.notes | Should -BeExactly 'reads only'
        @($d.egress).Count | Should -Be 0
        (@($d.docs) -join ',') | Should -BeExactly 'S05,S12'
        @($d.retires).Count | Should -Be 0
    }

    It 'lists the reasons that are not canonical, and only those' {
        $listed = @($script:Descriptor.reasons)
        ($listed | Sort-Object -CaseSensitive) -join ',' | Should -BeExactly 'item-limit,no-replicated-items,rbac,rpo-unavailable'
        foreach ($reason in $listed) { @($script:Registry.unavailableReasons) | Should -Not -Contain $reason -Because "$reason is listed because it is not canonical" }
        foreach ($reason in @('timeout', 'customer-config', 'classic-retired')) { @($script:Registry.unavailableReasons) | Should -Contain $reason }
    }

    It 'answers for <Label> a reason that is canonical or listed in the descriptor' -ForEach $script:MatrixCase {
        [void](Install-HealthWorld -Item @(Get-HealthScenarioItem -Scenario $Scenario))
        $reason = (Invoke-HealthModule).coverage.PSObject.Properties['reason']
        if ($null -ne $reason) { (@($script:Registry.unavailableReasons) + @($script:Descriptor.reasons)) | Should -Contain $reason.Value }
    }

    It 'answers a 403 with a reason that is listed, and the item limit with one that is listed' {
        [void](Install-HealthFailure -Status 403)
        $rbac = (Invoke-HealthModule).coverage.reason
        [void](Install-HealthWorld -Item @(1..2 | ForEach-Object { Get-HealthGeneratedItem -Index $_ }))
        $limit = (Invoke-HealthModule -Option @{ maxItems = 1 }).coverage.reason
        foreach ($reason in @($rbac, $limit)) { @($script:Descriptor.reasons) | Should -Contain $reason }
    }

    It 'closes its option schema and names the three options, with no list of required ones' {
        $schema = $script:Descriptor.options.schema
        $schema.type | Should -BeExactly 'object'
        $schema.additionalProperties | Should -BeFalse
        (@($schema.properties.PSObject.Properties.Name) | Sort-Object -CaseSensitive) -join ',' | Should -BeExactly 'maxItems,rpoThresholdSeconds,vaultId'
        $schema.PSObject.Properties['required'] | Should -BeNullOrEmpty -Because 'a missing vault is the customer-config answer of the module, which a required option would turn into an error of the profile'
        $schema.properties.vaultId.type | Should -BeExactly 'string'
        $schema.properties.vaultId.minLength | Should -Be 1
    }

    It 'gives maxItems the bounds 1 and 500 and the default 100, in the schema and in the defaults' {
        $schema = $script:Descriptor.options.schema.properties.maxItems
        $schema.type | Should -BeExactly 'integer'
        $schema.minimum | Should -Be 1
        $schema.maximum | Should -Be 500
        $schema.default | Should -Be 100
        $script:Descriptor.options.defaults.maxItems | Should -Be 100
        @($script:Descriptor.options.defaults.PSObject.Properties).Count | Should -Be 1
    }

    It 'gives rpoThresholdSeconds the bounds 1 and 31622400 and no default' {
        $schema = $script:Descriptor.options.schema.properties.rpoThresholdSeconds
        $schema.type | Should -BeExactly 'integer'
        $schema.minimum | Should -Be 1
        $schema.maximum | Should -Be 31622400
        $schema.PSObject.Properties['default'] | Should -BeNullOrEmpty
        $script:Descriptor.options.defaults.PSObject.Properties['rpoThresholdSeconds'] | Should -BeNullOrEmpty
    }

    It 'judges the options of a profile like the module does, with the same bounds: <Label>' -ForEach @(
        @{ Label = 'no option at all'; OptionJson = '{}'; ExpValid = $true; ExpText = '' }
        @{ Label = 'the vault alone'; OptionJson = '{"vaultId":"x"}'; ExpValid = $true; ExpText = '' }
        @{ Label = 'both bounds at their lowest'; OptionJson = '{"maxItems":1,"rpoThresholdSeconds":1}'; ExpValid = $true; ExpText = '' }
        @{ Label = 'both bounds at their highest'; OptionJson = '{"maxItems":500,"rpoThresholdSeconds":31622400}'; ExpValid = $true; ExpText = '' }
        @{ Label = 'maxItems 0'; OptionJson = '{"maxItems":0}'; ExpValid = $false; ExpText = "option 'maxItems' is invalid" }
        @{ Label = 'maxItems 501'; OptionJson = '{"maxItems":501}'; ExpValid = $false; ExpText = "option 'maxItems' is invalid" }
        @{ Label = 'maxItems as text'; OptionJson = '{"maxItems":"100"}'; ExpValid = $false; ExpText = "option 'maxItems' is invalid" }
        @{ Label = 'maxItems with a fraction'; OptionJson = '{"maxItems":100.5}'; ExpValid = $false; ExpText = "option 'maxItems' is invalid" }
        @{ Label = 'maxItems null'; OptionJson = '{"maxItems":null}'; ExpValid = $false; ExpText = "option 'maxItems' is invalid" }
        @{ Label = 'rpoThresholdSeconds 0'; OptionJson = '{"rpoThresholdSeconds":0}'; ExpValid = $false; ExpText = "option 'rpoThresholdSeconds' is invalid" }
        @{ Label = 'rpoThresholdSeconds 31622401'; OptionJson = '{"rpoThresholdSeconds":31622401}'; ExpValid = $false; ExpText = "option 'rpoThresholdSeconds' is invalid" }
        @{ Label = 'rpoThresholdSeconds as text'; OptionJson = '{"rpoThresholdSeconds":"60"}'; ExpValid = $false; ExpText = "option 'rpoThresholdSeconds' is invalid" }
        @{ Label = 'an empty vaultId'; OptionJson = '{"vaultId":""}'; ExpValid = $false; ExpText = "option 'vaultId' is invalid" }
        @{ Label = 'a vaultId that is a number'; OptionJson = '{"vaultId":7}'; ExpValid = $false; ExpText = "option 'vaultId' is invalid" }
        @{ Label = 'an option that the module does not know'; OptionJson = '{"somethingElse":1}'; ExpValid = $false; ExpText = "unknown option 'somethingElse'" }
    ) {
        $json = '{"spec":{"modules":{"asr-replication-health":{"enabled":true,"options":' + $OptionJson + '}}}}'
        $check = Test-StageProfile -Document (ConvertFrom-Json -InputObject $json) -Catalog $script:Catalog
        $check.Valid | Should -Be $ExpValid
        if ($ExpText.Length -gt 0) { ($check.Errors -join '|') | Should -BeLike "*$ExpText*" }
    }

    It 'has its row in the Stage modules table of the README, once, with the stage, id, class, maturity and group of the descriptor' {
        $d = $script:Descriptor
        $expected = '| {0} | {1} | {2} | {3} | {4} |' -f $d.stage, $d.id, $d.class, $d.maturity, $d.group
        $expected | Should -BeExactly '| protect | asr-replication-health | protection-posture | ga | replication-restore |'
        if ([System.IO.File]::ReadAllText($script:ReadmePath) -notmatch '(?m)^\| protect \|') {
            Set-ItResult -Skipped -Because 'the catalog README of this repository has no table of the stage modules'
            return
        }
        $line = @([System.IO.File]::ReadAllText($script:ReadmePath) -split '\r?\n')
        @($line | Where-Object { $_ -ceq $expected }).Count | Should -Be 1
        $at = [array]::IndexOf($line, $expected)
        $heading = [array]::IndexOf($line, '## Stage modules')
        $next = [array]::IndexOf($line, '## How to add a module')
        $at | Should -BeGreaterThan $heading
        $at | Should -BeLessThan $next
    }
}

BeforeDiscovery {
    # The planted violations of the pattern scan: a text for every rule that the scan must flag as that rule, and the texts that it must let through (so that a scan that flags everything proves nothing).
    $script:PlantedViolation = @(
        @{ Rule = 'site-recovery-path'; Text = '$uri = "$vault/replicationProtectedItems"' }
        @{ Rule = 'site-recovery-path'; Text = '$uri = "https://management.azure.com$path"' }
        @{ Rule = 'site-recovery-path'; Text = '$query = "?api-version=2026-07-01"' }
        @{ Rule = 'site-recovery-path'; Text = '$type = "Microsoft.RecoveryServices/vaults"' }
        @{ Rule = 'asr-command'; Text = 'Start-AsrTestFailover -Context $Context -ItemId $id' }
        @{ Rule = 'asr-command'; Text = 'Set-AsrRunTags -Context $Context' }
        @{ Rule = 'asr-command'; Text = 'Wait-AsrJob -Context $Context' }
        @{ Rule = 'azure-door'; Text = 'Invoke-ScanAzRest -Context $Context -Method GET -Uri $uri' }
        @{ Rule = 'azure-door'; Text = 'Invoke-RestMethod -Uri $uri' }
        @{ Rule = 'azure-door'; Text = 'az rest --url $uri' }
        @{ Rule = 'write-verb'; Text = 'Invoke-Thing -Method POST' }
        @{ Rule = 'write-verb'; Text = '$verb = ''DELETE''' }
        @{ Rule = 'write-verb'; Text = 'Invoke-Thing -Method Patch' }
        @{ Rule = 'write-host'; Text = 'Write-Host "hello"' }
        @{ Rule = 'empty-catch'; Text = 'try { Get-Thing } catch { }' }
        @{ Rule = 'empty-catch'; Text = "try { Get-Thing }`ncatch [System.IO.IOException] {`n    # nothing`n}" }
        @{ Rule = 'direct-clock'; Text = '$now = [datetime]::UtcNow' }
        @{ Rule = 'direct-clock'; Text = '$now = Get-Date' }
        @{ Rule = 'direct-clock'; Text = 'Start-Sleep -Seconds 1' }
        @{ Rule = 'own-measurement'; Text = 'New-StageMeasurement -Name x -Value 1 -Unit s -Source platform' }
        @{ Rule = 'own-measurement'; Text = '$name = ''replication.rpo''' }
        @{ Rule = 'forced-import'; Text = 'Import-Module $path -Force' }
        @{ Rule = 'log-variable'; Text = 'Write-Verbose "reading $($item.Name)"' }
        @{ Rule = 'log-variable'; Text = 'Write-Warning "could not write $file"' }
    )
    $script:CleanText = @(
        @{ Label = 'the clock seam, the readers and a log line of counts'; Text = '$now = Get-AsrNow; $items = @(Get-AsrReplicatedItem -Context $Context -VaultId $v); Write-Verbose "the vault lists $total items, $inspected inspected."' }
        @{ Label = 'a catch that says what happened'; Text = 'try { Get-Thing } catch { Write-Warning ''fixed text'' }' }
        @{ Label = 'a date that is made from a given one'; Text = '[datetime]::SpecifyKind($value, [System.DateTimeKind]::Utc)' }
        @{ Label = 'a plain import'; Text = 'Import-Module (Join-Path $libRoot ''x.psm1'')' }
        @{ Label = 'the words of the matrix'; Text = '$state = ''partial''; $reason = ''item-limit''' }
        @{ Label = 'the three readers of the client'; Text = 'ConvertTo-AsrItemSummary -Item $_; Get-AsrRpoMeasurement -Item $summary' }
    )
    $script:ScanRule = @(foreach ($rule in @('site-recovery-path', 'asr-command', 'azure-door', 'write-verb', 'write-host', 'empty-catch', 'direct-clock', 'own-measurement', 'forced-import', 'log-variable')) {
            @{ Rule = $rule; Proof = @($script:PlantedViolation | Where-Object { $_.Rule -ceq $rule }).Count }
        })
}

Describe 'the premises of the module that the client library and the recorded manifest settle, restated so that a change of them fails here' {

    BeforeAll {
        $script:OutcomePath = Join-Path $script:RepoRoot 'tests' 'replication-restore' 'fixtures' 'api' 'outcome.json'
        $script:Outcome = $null
        if (Test-Path -LiteralPath $script:OutcomePath) { $script:Outcome = ConvertFrom-Json -InputObject ([System.IO.File]::ReadAllText($script:OutcomePath)) -Depth 50 }
    }

    BeforeEach {
        $script:Clock = New-AsrFakeClock
        $clock = $script:Clock
        Mock -CommandName Get-AsrNow -MockWith ({ $clock.Now }.GetNewClosure())
        Mock -CommandName Get-AsrNow -ModuleName AsrReplication -MockWith ({ $clock.Now }.GetNewClosure())
    }

    It 'has no provider type in the manifest, so that no hybrid RPO member is named and a hybrid item reads no RPO' {
        if (Skip-WhenNoRecording -Path $script:OutcomePath) { return }
        @($script:Outcome.vaults.providerTypes).Count | Should -Be 0
    }

    It 'reads the kind of an item from its provider details: <Type> is <ExpKind>, and only an Azure-to-Azure item reads an RPO' -ForEach @(
        @{ Type = 'A2A'; ExpKind = 'a2a'; ExpRpo = $true }
        @{ Type = 'InMageRcm'; ExpKind = 'vmware-modernized'; ExpRpo = $false }
        @{ Type = 'HyperVReplicaAzure'; ExpKind = 'hyperv'; ExpRpo = $false }
        @{ Type = 'InMageAzureV2'; ExpKind = 'vmware-classic'; ExpRpo = $false }
        @{ Type = 'SomethingNew'; ExpKind = 'other'; ExpRpo = $false }
    ) {
        $item = Get-HealthGeneratedItem -Index 1
        $item.properties.providerSpecificDetails.instanceType = $Type
        $summary = ConvertTo-AsrItemSummary -Item $item
        $summary.Kind | Should -BeExactly $ExpKind
        if ($ExpRpo) { $summary.RpoSeconds | Should -Be 30 } else { $summary.RpoSeconds | Should -BeNullOrEmpty -Because 'the client reads the RPO member of the Azure-to-Azure kind only' }
    }

    It 'takes the four readers of the client from the client library and nothing else from it' {
        foreach ($name in @('Get-AsrReplicatedItem', 'ConvertTo-AsrItemSummary', 'Get-AsrRpoMeasurement', 'Get-AsrNow')) {
            Get-Command -Name $name -Module AsrReplication -ErrorAction Ignore | Should -Not -BeNullOrEmpty
        }
    }

    It 'reads the words of the replication health of Learn (None, Normal, Warning, Critical) so that only Normal is healthy' -ForEach @(
        @{ Word = 'None'; ExpFindings = 1 }
        @{ Word = 'Normal'; ExpFindings = 0 }
        @{ Word = 'Warning'; ExpFindings = 1 }
        @{ Word = 'Critical'; ExpFindings = 1 }
    ) {
        $item = Get-HealthGeneratedItem -Index 1 -Health $Word
        [void](Install-HealthWorld -Item @($item))
        @(Get-HealthNoInfoFinding -Result (Invoke-HealthModule)).Count | Should -Be $ExpFindings
    }

    It 'passes the fixture checker of the group: every fixture is documented and holds no id, host or secret, and the call set is no fixture' {
        @(Get-AsrFixtureProblem -Root $script:FixtureRoot).Count | Should -Be 0
    }

    It 'says in every fixture that it is documented and was never observed' {
        foreach ($file in @(Get-ChildItem -LiteralPath $script:FixtureRoot -Filter '*.json' -File | Where-Object { $_.Name -cne 'callset.json' })) {
            $document = ConvertFrom-Json -InputObject ([System.IO.File]::ReadAllText($file.FullName)) -Depth 50
            $document.provenance | Should -BeExactly 'documented' -Because $file.Name
            $document.note | Should -BeLike '*observed*fixture-verified*' -Because $file.Name
        }
    }
}

Describe 'the pattern scan of the module script, with its planted violations' {

    BeforeAll {
        function Find-ModuleScriptViolation {
            # The rows {Rule, Match} that the pattern scan finds in the text of the module script: a path, a host or an api-version of the service, a command of the client other than the four readers,
            # a way to the service that is not the client, an HTTP write verb, Write-Host, an empty catch, a read of the clock that is not Get-AsrNow, a measurement that is not the client's, a forced
            # import, and a log line that names anything but a count.
            param([Parameter(Mandatory)][string]$Text)
            $reader = @('Get-AsrReplicatedItem', 'ConvertTo-AsrItemSummary', 'Get-AsrRpoMeasurement', 'Get-AsrNow')
            $counted = @('total', 'inspected', 'skipped', 'timedOut', 'state')
            $rule = [ordered]@{
                'site-recovery-path' = '(?i)replication(?:Fabrics|ProtectionContainers|ProtectedItems|MigrationItems|Jobs|Policies|RecoveryPlans|Alerts)|recoveryPoints|Microsoft\.RecoveryServices|management\.azure\.com|api-version|/subscriptions/'
                'azure-door'         = '(?i)\b(?:Invoke-ScanAzRest|Invoke-RestMethod|Invoke-WebRequest|Start-Process|Invoke-AzRestMethod|Invoke-AzResourceAction)\b|(?<![\w.$-])az\s+[a-z]'
                'write-verb'         = '(?i:-Method\s+[''"]?(?:Post|Put|Patch|Delete)\b)|\b(?:POST|PUT|PATCH|DELETE)\b'
                'write-host'         = '\bWrite-Host\b'
                'empty-catch'        = '(?s)catch\s*(?:\[[^\]]*\]\s*)*\{\s*(?:#[^\r\n]*\s*)*\}'
                'direct-clock'       = '(?i)\[(?:system\.)?datetime(?:offset)?\]::(?:utcnow|now|today)|\bGet-Date\b|\bStart-Sleep\b'
                'own-measurement'    = 'replication\.rpo|\bNew-StageMeasurement\b'
                'forced-import'      = '\bImport-Module\b[^\r\n]*\s-Force\b'
            }
            foreach ($name in $rule.Keys) {
                foreach ($hit in [regex]::Matches($Text, $rule[$name], [System.Text.RegularExpressions.RegexOptions]::CultureInvariant)) { [pscustomobject]@{ Rule = $name; Match = $hit.Value } }
            }
            foreach ($hit in [regex]::Matches($Text, '\b[A-Za-z]+-Asr[A-Za-z]*\b', [System.Text.RegularExpressions.RegexOptions]::CultureInvariant)) {
                if ($hit.Value -cnotin $reader) { [pscustomobject]@{ Rule = 'asr-command'; Match = $hit.Value } }
            }
            foreach ($line in ($Text -split '\r?\n')) {
                $log = [regex]::Match($line, '^\s*(?:Write-Verbose|Write-Warning|Write-Information|Write-Output|Write-Error)\b(?<rest>.*)$', [System.Text.RegularExpressions.RegexOptions]::CultureInvariant)
                if (-not $log.Success) { continue }
                foreach ($variable in [regex]::Matches($log.Groups['rest'].Value, '\$(?:\(|\{)?(?<name>[A-Za-z_][A-Za-z0-9_]*)', [System.Text.RegularExpressions.RegexOptions]::CultureInvariant)) {
                    if ($variable.Groups['name'].Value -cnotin $counted) { [pscustomobject]@{ Rule = 'log-variable'; Match = $variable.Value } }
                }
            }
        }
    }

    It 'finds nothing in the script of the module' {
        $found = @(Find-ModuleScriptViolation -Text ([System.IO.File]::ReadAllText($script:ModulePath)))
        $found.Count | Should -Be 0 -Because (($found | ForEach-Object { $_.Rule + ': ' + $_.Match }) -join '; ')
    }

    It 'flags the rule <Rule> in a text that breaks it: <Text>' -ForEach $script:PlantedViolation {
        @(Find-ModuleScriptViolation -Text $Text | Where-Object { $_.Rule -ceq $Rule }).Count | Should -BeGreaterThan 0
    }

    It 'flags nothing in a text that holds only what the module may hold: <Label>' -ForEach $script:CleanText {
        @(Find-ModuleScriptViolation -Text $Text).Count | Should -Be 0
    }

    It 'has a planted violation for the rule <Rule>, so that the rule has a proof that it can fail' -ForEach $script:ScanRule {
        $Proof | Should -BeGreaterThan 0
    }
}

Describe 'the call set of the module' {

    BeforeAll {
        $script:CallSetPath = Join-Path $script:FixtureRoot 'callset.json'

        function ConvertTo-CallPattern {
            # The path of a recorded call with every name replaced by the placeholder of its segment.
            param([Parameter(Mandatory)][string]$Path)
            $pattern = $Path
            $pattern = [regex]::Replace($pattern, '\A/subscriptions/[0-9A-Fa-f-]{36}', '/subscriptions/{subscriptionId}')
            $pattern = [regex]::Replace($pattern, '/resourceGroups/[^/]+', '/resourceGroups/{resourceGroup}')
            $pattern = [regex]::Replace($pattern, '/vaults/[^/]+', '/vaults/{vault}')
            $pattern = [regex]::Replace($pattern, '/replicationFabrics/[^/]+', '/replicationFabrics/{fabric}')
            $pattern = [regex]::Replace($pattern, '/replicationProtectionContainers/[^/]+', '/replicationProtectionContainers/{container}')
            $pattern = [regex]::Replace($pattern, '/(replicationProtectedItems|replicationMigrationItems)/[^/]+', '/$1/{item}')
            $pattern = [regex]::Replace($pattern, '/replicationJobs/[^/]+', '/replicationJobs/{job}')
            $pattern
        }

        function Get-SortedCallRow {
            # Distinct {method, pathPattern} rows ordered by pathPattern and then method, both ordinal, as the file orders them.
            param([Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Row)
            $keyed = @($Row | ForEach-Object { [pscustomobject]@{ Key = ($_.pathPattern + [string][char]0 + $_.method); Row = $_ } })
            $keys = [string[]]@($keyed | ForEach-Object { $_.Key } | Select-Object -Unique)
            [System.Array]::Sort($keys, [System.StringComparer]::Ordinal)
            foreach ($key in $keys) { ($keyed | Where-Object { [string]::Equals($_.Key, $key, [System.StringComparison]::Ordinal) } | Select-Object -First 1).Row }
        }

        function Get-RecordedCallRow {
            param([Parameter(Mandatory)][pscustomobject]$World)
            $rows = @($World.Calls | ForEach-Object { [pscustomobject]@{ method = $_.Method; pathPattern = (ConvertTo-CallPattern -Path $_.Path) } })
            @(Get-SortedCallRow -Row $rows)
        }

        function Find-UnapprovedCall {
            # The rows that are not a read: the module sends no write at all.
            param([Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Row)
            foreach ($row in $Row) { if (-not [string]::Equals([string]$row.method, 'GET', [System.StringComparison]::Ordinal)) { $row } }
        }

        function Invoke-CallSetFlow {
            # Every call that the module can make, in several runs against one world: a vault of two pages, a limit with a threshold and an artifacts folder, -WhatIf and -Preflight.
            $first = @((Get-HealthGeneratedItem -Index 1 -Rpo 10), (Get-HealthGeneratedItem -Index 2 -Rpo 20))
            $second = @((Get-HealthGeneratedItem -Index 3 -Rpo 90))
            $link = 'https://management.azure.com' + (Get-AsrTestId -Kind 'vault') + '/replicationProtectedItems?api-version=2026-07-01&$skiptoken=1'
            $world = Install-HealthWorld -Item @() -Page @(@{ Items = $first; Next = $link }, @{ Items = $second; Next = $null })
            [void](Invoke-HealthModule)
            [void](Invoke-HealthModule -Option @{ maxItems = 1; rpoThresholdSeconds = 15 } -Context (Get-HealthContext -ArtifactsDir (Join-Path $TestDrive 'call-set')))
            [void](Invoke-HealthModule -Extra @{ WhatIf = $true })
            [void](Invoke-HealthModule -Extra @{ Preflight = $true })
            $world
        }

        $script:CallSet = [System.IO.File]::ReadAllText($script:CallSetPath) | ConvertFrom-Json
    }

    BeforeEach {
        $script:Clock = New-AsrFakeClock
        $clock = $script:Clock
        Mock -CommandName Get-AsrNow -MockWith ({ $clock.Now }.GetNewClosure())
        Mock -CommandName Get-AsrNow -ModuleName AsrReplication -MockWith ({ $clock.Now }.GetNewClosure())
    }

    It 'is the call set file: schema version 1, a restore list of one row, an empty cleanup list, each row a method and a path pattern' {
        @($script:CallSet.PSObject.Properties.Name) | Should -Be @('schemaVersion', 'restore', 'cleanup')
        $script:CallSet.schemaVersion | Should -Be 1
        @($script:CallSet.restore).Count | Should -Be 1
        @($script:CallSet.cleanup).Count | Should -Be 0
        foreach ($row in @($script:CallSet.restore)) { @($row.PSObject.Properties.Name) | Should -Be @('method', 'pathPattern') }
    }

    It 'has rows that are distinct and ordered by path pattern and then method, with no api-version or query and only the placeholders of the call sets' {
        $rows = @($script:CallSet.restore)
        $sorted = @(Get-SortedCallRow -Row $rows)
        $sorted.Count | Should -Be $rows.Count
        @($rows | ForEach-Object { $_.method + ' ' + $_.pathPattern }) | Should -Be @($sorted | ForEach-Object { $_.method + ' ' + $_.pathPattern })
        foreach ($row in $rows) {
            $row.pathPattern | Should -Not -Match '[?&=]|api-version'
            $row.pathPattern | Should -Match '\A/subscriptions/\{subscriptionId\}/resourceGroups/\{resourceGroup\}/providers/'
            ($row.pathPattern -replace '\{(?:subscriptionId|resourceGroup|vault|fabric|container|item|job)\}', '') | Should -Not -Match '[{}]'
        }
    }

    It 'names GET only, and the one path of the list of the replicated items of a vault' {
        foreach ($row in @($script:CallSet.restore)) { $row.method | Should -BeExactly 'GET' }
        @(Find-UnapprovedCall -Row @($script:CallSet.restore)).Count | Should -Be 0
        $script:CallSet.restore[0].pathPattern | Should -BeExactly '/subscriptions/{subscriptionId}/resourceGroups/{resourceGroup}/providers/Microsoft.RecoveryServices/vaults/{vault}/replicationProtectedItems'
    }

    It 'is what the module sends: every call recorded through the mock, normalised, equals the restore list' {
        $world = Invoke-CallSetFlow
        $recorded = @(Get-RecordedCallRow -World $world)
        @($recorded | ForEach-Object { $_.method + ' ' + $_.pathPattern }) | Should -Be @($script:CallSet.restore | ForEach-Object { $_.method + ' ' + $_.pathPattern })
        @(Find-UnapprovedCall -Row $recorded).Count | Should -Be 0
        $world.Calls.Count | Should -Be 6 -Because 'two pages for each of three runs; the preflight makes no call'
    }

    It 'never sends a request that carries a query other than the api-version, or any other host than the ARM host' {
        $world = Invoke-CallSetFlow
        foreach ($call in $world.Calls) {
            $call.Query | Should -Match '\Aapi-version=[0-9]{4}-[0-9]{2}-[0-9]{2}\z'
            $call.Uri | Should -BeLike 'https://management.azure.com/subscriptions/*'
        }
    }

    It 'passes exactly Context, Method and Uri to the wrapper for the first page, and the skip token as UriParameter for the next' {
        $world = Invoke-CallSetFlow
        foreach ($call in $world.Calls) {
            $expected = @('Context', 'Method', 'Uri') + $(if ($null -ne $call.UriParameter) { @('UriParameter') } else { @() })
            @($call.BoundKey | Sort-Object) | Should -Be @($expected | Sort-Object) -Because "$($call.Method) $($call.Path)"
            @($call.Extra).Count | Should -Be 0
        }
        @($world.Calls | Where-Object { $null -ne $_.UriParameter }).Count | Should -Be 3
    }

    It 'finds a call that the call set must not hold: <Label>' -ForEach @(
        @{ Label = 'a POST'; Method = 'POST'; Path = '/subscriptions/{subscriptionId}/resourceGroups/{resourceGroup}/providers/Microsoft.RecoveryServices/vaults/{vault}/replicationFabrics/{fabric}/replicationProtectionContainers/{container}/replicationProtectedItems/{item}/testFailover' }
        @{ Label = 'a PATCH'; Method = 'PATCH'; Path = '/subscriptions/{subscriptionId}/resourceGroups/{resourceGroup}/providers/Microsoft.Compute/virtualMachines/{item}' }
        @{ Label = 'a PUT'; Method = 'PUT'; Path = '/subscriptions/{subscriptionId}/resourceGroups/{resourceGroup}/providers/Microsoft.RecoveryServices/vaults/{vault}' }
        @{ Label = 'a DELETE'; Method = 'DELETE'; Path = '/subscriptions/{subscriptionId}/resourceGroups/{resourceGroup}/providers/Microsoft.RecoveryServices/vaults/{vault}' }
    ) {
        @(Find-UnapprovedCall -Row @([pscustomobject]@{ method = $Method; pathPattern = $Path })).Count | Should -Be 1
    }

    It 'fails the comparison when a call is added or changed: a control over the recorded rows' {
        $world = Invoke-CallSetFlow
        $world.Calls.Add([pscustomobject]@{ Method = 'POST'; Path = ((Get-AsrTestId -Kind 'item') + '/plannedFailover'); Uri = ''; Query = ''; Body = $null; UriParameter = $null; Phase = 'restore'; ApiVersion = '' })
        $recorded = @(Get-RecordedCallRow -World $world)
        (@($recorded | ForEach-Object { $_.method + ' ' + $_.pathPattern }) -join "`n") | Should -Not -BeExactly (@($script:CallSet.restore | ForEach-Object { $_.method + ' ' + $_.pathPattern }) -join "`n")
        @(Find-UnapprovedCall -Row $recorded).Count | Should -Be 1
    }
}

# ---- end of part D ----
