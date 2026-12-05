#Requires -Version 7.4
#Requires -Modules Pester

# the restore provider asr-test-failover (src/scripts/dr-pipeline/stage-modules/restore/asr-test-failover.ps1). The provider starts a Site Recovery
# test failover into the twin's isolated network, polls the job to the hand-over, and returns a restore-provider-result result; the cleanup handler of the kind
# (AsrTestFailoverCleanup.Tests.ps1) removes the pending test failover later.
# What it guards: the options and their bounds (an invalid one fails before any Azure call); the pre-flight, which sends reads only, with the target-group rule for the
# recovery group of the item (five mutants); the success hand-over (no executor call, the refs and the lease in the order of the calls, the machine in the recovery
# group, no sourceVaultId, the replication RPO, the tag-failed finding); every incomplete path (one executor call in finally with the explicit budget, the original
# failure kept, a lost start never adopted); the role case; the descriptor; and the call set.
# Every test writes only under $TestDrive; every Azure call goes through a mocked Invoke-ScanAzRest; the clock is a fake one.

BeforeDiscovery {
    . (Join-Path $PSScriptRoot '..' '..' 'replication-restore' 'AsrTestSupport.ps1')
    # See AsrReplicationStart.Tests.ps1: this discard tells the discovery rule of tests/unit/meta that $null is no variable that only a run-phase block assigns.
    $null = $null

    $script:BoundCase = @(
        @{ Option = 'timeoutMinutes'; Low = 1; High = 240; Below = 0; Above = 241 }
        @{ Option = 'pollSeconds'; Low = 5; High = 300; Below = 4; Above = 301 }
        @{ Option = 'holdMinutes'; Low = 1; High = 480; Below = 0; Above = 481 }
        @{ Option = 'maxItems'; Low = 1; High = 6; Below = 0; Above = 7 }
    )
    $script:BadOptionCase = @(
        @{ Name = 'no vaultId'; Change = { param($o) $o.Remove('vaultId') } }
        @{ Name = 'a vaultId that is not a vault id'; Change = { param($o) $o['vaultId'] = '/subscriptions/not-a-vault' } }
        @{ Name = 'a vaultId that is a list'; Change = { param($o) $o['vaultId'] = @($o['vaultId'], $o['vaultId']) } }
        @{ Name = 'a networkId that is not an id'; Change = { param($o) $o['networkId'] = 'vnet-twin' } }
        @{ Name = 'a recoveryPointOption of another letter case'; Change = { param($o) $o['recoveryPointOption'] = 'Latest' } }
        @{ Name = 'a recoveryPointOption that is not one of the four'; Change = { param($o) $o['recoveryPointOption'] = 'newest' } }
        @{ Name = 'custom with no recoveryPointAt'; Change = { param($o) $o['recoveryPointOption'] = 'custom' } }
        @{ Name = 'custom with a recoveryPointAt that is no date'; Change = { param($o) $o['recoveryPointOption'] = 'custom'; $o['recoveryPointAt'] = 'yesterday' } }
        @{ Name = 'custom with a recoveryPointAt that has no zone'; Change = { param($o) $o['recoveryPointOption'] = 'custom'; $o['recoveryPointAt'] = '2026-11-10T08:50:00' } }
        @{ Name = 'a sourceCloud that is not one of the four'; Change = { param($o) $o['sourceCloud'] = 'azure-stack' } }
        @{ Name = 'a sourceCloud of another letter case'; Change = { param($o) $o['sourceCloud'] = 'Azure' } }
        @{ Name = 'an empty sourceTypes'; Change = { param($o) $o['sourceTypes'] = @() } }
        @{ Name = 'a sourceTypes that names the classic kind'; Change = { param($o) $o['sourceTypes'] = @('vmware-classic') } }
        @{ Name = 'a sourceTypes that names an unknown kind'; Change = { param($o) $o['sourceTypes'] = @('a2a', 'vmware-x') } }
        @{ Name = 'an itemNames that holds an empty name'; Change = { param($o) $o['itemNames'] = @('vm-app-01', '') } }
        @{ Name = 'an itemNames that holds a name with a slash'; Change = { param($o) $o['itemNames'] = @('vm/app') } }
        @{ Name = 'a timeoutMinutes that is a text'; Change = { param($o) $o['timeoutMinutes'] = '60' } }
        @{ Name = 'a pollSeconds that is a fraction'; Change = { param($o) $o['pollSeconds'] = 7.5 } }
        @{ Name = 'a maxItems that is a boolean'; Change = { param($o) $o['maxItems'] = $true } }
        @{ Name = 'an option that the module does not have'; Change = { param($o) $o['cleanupMode'] = 'immediate' } }
        @{ Name = 'a twinRole with no principalId'; Change = { param($o) $o['twinRole'] = @{ roleDefinition = 'role-id' } } }
        @{ Name = 'a twinRole whose principalId is no GUID'; Change = { param($o) $o['twinRole'] = @{ principalId = 'not-a-guid'; roleDefinition = 'role-id' } } }
        @{ Name = 'a twinRole with no roleDefinition'; Change = { param($o) $o['twinRole'] = @{ principalId = '00000000-0000-0000-0000-000000000005' } } }
    )
    $script:TargetGroupCase = @(
        @{ Name = 'the source CELL group'; Rule = 'source-group'; Group = 'rg-cell-test'; Subscription = ''; Graph = 'group' }
        @{ Name = 'a protected group (the group of the source machine of the item)'; Rule = 'protected-group'; Group = 'rg-src-test'; Subscription = ''; Graph = 'group' }
        @{ Name = 'a group that does not exist'; Rule = 'group-not-found'; Group = 'rg-dr-test'; Subscription = ''; Graph = 'groupMissing' }
        @{ Name = 'a group of another subscription'; Rule = 'other-subscription'; Group = 'rg-dr-test'; Subscription = '00000000-0000-0000-0000-000000000002'; Graph = 'group' }
        @{ Name = 'a group outside the recovery region'; Rule = 'other-region'; Group = 'rg-dr-test'; Subscription = ''; Graph = 'groupOtherRegion' }
    )
    $script:StateCase = @(
        @{ Name = 'a critical health'; Detail = @{ Health = 'Critical' }; Id = 'replication-state' }
        @{ Name = 'an empty health'; Detail = @{ Health = '' }; Id = 'replication-state' }
        @{ Name = 'a protection state that is not Protected'; Detail = @{ Protection = 'UnprotectedCandidate' }; Id = 'replication-state' }
        @{ Name = 'an empty protection state'; Detail = @{ Protection = '' }; Id = 'replication-state' }
    )
    $script:NetworkCase = @(
        @{ Name = 'the recovery network of the item'; Reason = 'is-recovery-network'; Net = 'recovery'; GraphName = 'network' }
        @{ Name = 'a network outside the resource group of the twin'; Reason = 'outside-twin-group'; Net = 'other-group'; GraphName = 'network' }
        @{ Name = 'a network of another subscription'; Reason = 'outside-twin-group'; Net = 'other-subscription'; GraphName = 'network' }
        @{ Name = 'no network at all: no networkId option and no network of the twin'; Reason = 'network-unknown'; Net = 'none'; GraphName = 'network' }
        @{ Name = 'the network of the twin when the twin lies in another region than the recovery region'; Reason = 'region-mismatch'; Net = 'twin-region'; GraphName = 'network' }
        @{ Name = 'a second twin network that the graph places in another region'; Reason = 'region-mismatch'; Net = 'second'; GraphName = 'networkOtherRegion' }
        @{ Name = 'a second twin network that the graph does not find'; Reason = 'network-not-found'; Net = 'second'; GraphName = 'networkMissing' }
        @{ Name = 'a second twin network whose read is refused'; Reason = 'network-read-failed'; Net = 'second'; GraphName = 'refused' }
    )
    $script:PointCase = @(
        @{ Option = 'latest-processed'; At = $null; Sent = 'point-0003'; Result = 'point-0003'; Consistency = 'crash'; Created = '2026-11-10T08:55:00Z' }
        @{ Option = 'latest-app-consistent'; At = $null; Sent = 'point-0002'; Result = 'point-0002'; Consistency = 'application'; Created = '2026-11-10T08:40:00Z' }
        @{ Option = 'custom'; At = '2026-11-10T08:20:00Z'; Sent = 'point-0001'; Result = 'point-0001'; Consistency = 'crash'; Created = '2026-11-10T08:10:00Z' }
        @{ Option = 'latest'; At = $null; Sent = $null; Result = 'point-0003'; Consistency = 'crash'; Created = '2026-11-10T08:55:00Z' }
    )
    $script:IncompleteCase = @(
        @{ Name = 'a start that the service refuses'; Case = 'start-refused'; Reason = 'start-failed' }
        @{ Name = 'a start that conflicts with a running job'; Case = 'start-conflict'; Reason = 'start-failed' }
        @{ Name = 'a start that gets no answer'; Case = 'start-lost'; Reason = 'start-unconfirmed' }
        @{ Name = 'a start that the item never shows'; Case = 'start-unseen'; Reason = 'start-unconfirmed' }
        @{ Name = 'a job that fails'; Case = 'job-failed'; Reason = 'job-failed' }
        @{ Name = 'a job that stops in the state Other'; Case = 'job-other'; Reason = 'job-failed' }
        @{ Name = 'a job that waits suspended for something other than the stop of the test failover'; Case = 'job-suspended-other'; Reason = 'job-failed' }
        @{ Name = 'a job that never reaches the hand-over'; Case = 'job-never-ends'; Reason = 'timeout' }
    )
}

BeforeAll {
    $script:RepoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..' '..' '..')).Path
    $script:ModuleNamesBefore = @(Get-Module -All | ForEach-Object { $_.Name })
    . (Join-Path $PSScriptRoot '..' '..' 'replication-restore' '_common.ps1')
    . (Join-Path $PSScriptRoot '..' '..' 'replication-restore' 'AsrTestSupport.ps1')
    . (Join-Path $PSScriptRoot '..' '..' 'replication-restore' 'fixtures' 'modules' 'asr-test-failover' 'Support.ps1')
    . (Join-Path $PSScriptRoot '..' '..' 'replication-restore' 'fixtures' 'matrix' 'DefaultsProposal.ps1')
    . (Join-Path $PSScriptRoot '..' '..' 'stage-framework' 'fixtures' 'rbac' 'RbacTestSupport.ps1')
    $script:NoAzure = Enter-NoAzureGuard -Root $TestDrive
    $script:Lib = Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'lib'
    $script:ProviderPath = Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'stage-modules' 'restore' 'asr-test-failover.ps1'
    foreach ($name in @('ScanEngine.Common', 'ForgeRunTag', 'ScanQuery', 'RestoreProvider', 'RestorePreflight', 'RestoreRole', 'StageModule.Common', 'AsrReplication')) {
        Import-Module (Join-Path $script:Lib "$name.psm1") -ErrorAction Stop
    }
    $script:Vault = Get-AsrTestId -Kind 'vault'
    $script:ItemId = Get-AsrTestId -Kind 'item'
    $script:Network = Get-AsrTestId -Kind 'network'

    function Get-BaseOption {
        [OutputType([hashtable])]
        param()
        @{ vaultId = $script:Vault }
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

    function Set-ItemDetail {
        # Changes one member of the provider-specific details of the (first) item of a world.
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'A helper of a test.')]
        param([Parameter(Mandatory)][pscustomobject]$World, [Parameter(Mandatory)][string]$Name, [AllowNull()][object]$Value)
        $item = @($World.State.Items.Values)[0]
        $item.properties.providerSpecificDetails[$Name] = $Value
    }

    $script:C203Schema = Get-Content -LiteralPath (Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'schema' 'restore-provider-result.schema.json') -Raw

    function Get-C203Problem {
        # What Test-Json finds wrong with a result against the restore-provider-result schema: nothing for a valid one.
        param([Parameter(Mandatory)][object]$Result)
        $json = ConvertTo-Json -InputObject $Result -Depth 30 -Compress
        $problem = $null
        $null = Test-Json -Json $json -Schema $script:C203Schema -ErrorVariable problem -ErrorAction SilentlyContinue
        @($problem | ForEach-Object { $_.Exception.Message })
    }

    function Invoke-Provider {
        param([hashtable]$Option)
        if ($null -eq $Option) { $Option = Get-BaseOption }
        & $script:ProviderPath -Context $script:Context -Options $Option
    }

    function Get-StartCall {
        param([Parameter(Mandatory)][pscustomobject]$World)
        @($World.Calls | Where-Object { $_.Method -ceq 'POST' -and $_.Path -match '/testFailover\z' })
    }

    function Set-JobBody {
        # Makes the job that the next start of the world gives (job, then job2) answer with one of the documented bodies of jobs.json.
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'A helper of a test.')]
        param([Parameter(Mandatory)][pscustomobject]$World, [Parameter(Mandatory)][string]$Name, [string]$Job = 'job')
        $World.State.Jobs[(Get-AsrTestId -Kind $Job)] = $World.State.Jobs[$Name]
    }

    function Get-JobBodyCopy {
        param([Parameter(Mandatory)][pscustomobject]$World, [Parameter(Mandatory)][string]$Name)
        ConvertFrom-Json -InputObject (ConvertTo-Json -InputObject $World.State.Jobs[$Name] -Depth 30) -AsHashtable -Depth 30
    }

    function Set-IncompleteCase {
        # One of the ways in which a call does not complete, set up in a world.
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'A helper of a test.')]
        param([Parameter(Mandatory)][pscustomobject]$World, [Parameter(Mandatory)][string]$Case)
        switch ($Case) {
            'start-refused' { Add-TfFault -World $World -Method 'POST' -Pattern '/testFailover\z' -Status 403 }
            'start-conflict' { Add-TfFault -World $World -Method 'POST' -Pattern '/testFailover\z' -Status 409 }
            'start-lost' { Add-TfFault -World $World -Method 'POST' -Pattern '/testFailover\z' -Status $null }
            'start-unseen' { $World.State.OnStart = { param($W, $Call, $ItemId) $null = $Call; $W.State.Items[$ItemId] } }
            'job-failed' { Set-JobBody -World $World -Name 'failed' }
            'job-other' { Set-JobBody -World $World -Name 'other' }
            'job-suspended-other' {
                $body = Get-JobBodyCopy -World $World -Name 'suspended'
                $body.properties.stateDescription = 'WaitingForSomethingElse'
                $World.State.Jobs[(Get-AsrTestId -Kind 'job')] = $body
            }
            'job-never-ends' { Set-JobBody -World $World -Name 'inProgress' }
            default { throw "unknown case $Case" }
        }
    }
}

AfterAll {
    Exit-NoAzureGuard -Saved $script:NoAzure
    Remove-ModuleLoadedSince -Before $script:ModuleNamesBefore -RepoRoot $script:RepoRoot
}

Describe 'the provider script' {
    BeforeEach {
        $script:Clock = New-AsrFakeClock -Start ([datetime]::new(2026, 11, 10, 9, 0, 0, [System.DateTimeKind]::Utc))
        $script:Context = New-TfContext -ArtifactsDir (Join-Path $TestDrive ('artifacts-' + [guid]::NewGuid().ToString('N')))
        $script:World = New-TfWorld -Clock $script:Clock -Context $script:Context
        Install-TfWorld -World $script:World
        Install-TfClock -Clock $script:Clock
        Mock -CommandName Test-RestorePreflight -MockWith { throw 'Test-RestorePreflight was called with no mock for this case' }
        Mock -CommandName Test-RestorePreflight -MockWith {
            param($Context, $Checks)
            $null = $Context
            [pscustomobject]@{ checks = @($Checks | ForEach-Object { [pscustomobject]@{ id = $(if ($_ -is [string]) { $_ } else { [string]$_['Id'] }); state = 'pass'; reason = $null } }) }
        }
    }

    Context 'the parameters' {
        It 'takes Context, Options and a switch Preflight, as every module script does' {
            $tree = [System.Management.Automation.Language.Parser]::ParseFile($script:ProviderPath, [ref]$null, [ref]$null)
            $names = @($tree.ParamBlock.Parameters | ForEach-Object { $_.Name.VariablePath.UserPath })
            $names | Should -Be @('Context', 'Options', 'Preflight')
            @($tree.ParamBlock.Parameters | Where-Object { $_.Name.VariablePath.UserPath -ceq 'Preflight' })[0].StaticType | Should -Be ([switch])
        }
    }

    Context 'the options' {
        It 'accepts the smallest set: only vaultId' {
            $answer = & $script:ProviderPath -Context $script:Context -Options (Get-BaseOption) -Preflight
            @($answer.checks | Where-Object { $_.state -ceq 'unavailable' }) | Should -BeNullOrEmpty
        }

        It 'refuses <Name> before any Azure call, with the check options in the pre-flight and an ArgumentException in the run' -ForEach $script:BadOptionCase {
            $options = Get-BaseOption
            & $Change $options
            $answer = & $script:ProviderPath -Context $script:Context -Options $options -Preflight
            @($answer.checks).Count | Should -Be 1
            $answer.checks[0].id | Should -BeExactly 'options'
            $answer.checks[0].state | Should -BeExactly 'unavailable'
            $answer.checks[0].reason | Should -BeExactly 'invalid-option'
            { & $script:ProviderPath -Context $script:Context -Options $options } | Should -Throw -ExceptionType ([System.ArgumentException])
            $script:World.Calls.Count | Should -Be 0 -Because 'no call is sent for an option that is wrong'
            Should -Invoke -CommandName Test-RestorePreflight -Times 0 -Exactly
        }

        It 'accepts <Option> at both of its bounds and refuses one beyond each' -ForEach $script:BoundCase {
            foreach ($value in @($Low, $High)) {
                $options = Get-BaseOption
                $options[$Option] = $value
                $answer = & $script:ProviderPath -Context $script:Context -Options $options -Preflight
                @($answer.checks | Where-Object { $_.id -ceq 'options' }) | Should -BeNullOrEmpty -Because "$Option $value is inside its bounds"
            }
            foreach ($value in @($Below, $Above)) {
                $options = Get-BaseOption
                $options[$Option] = $value
                $answer = & $script:ProviderPath -Context $script:Context -Options $options -Preflight
                @(Get-Check -Answer $answer -Id 'options').Count | Should -Be 1 -Because "$Option $value is outside its bounds"
            }
        }

        It 'accepts a long that fits (a JSON integer is an Int64) and refuses a number that is no integer' {
            $options = Get-BaseOption
            $options['timeoutMinutes'] = [long]60
            @((& $script:ProviderPath -Context $script:Context -Options $options -Preflight).checks | Where-Object { $_.id -ceq 'options' }) | Should -BeNullOrEmpty
            $options['timeoutMinutes'] = 60.5
            (& $script:ProviderPath -Context $script:Context -Options $options -Preflight).checks[0].id | Should -BeExactly 'options'
        }

        It 'has no cleanup-mode option: the cleanup point is fixed by the cleanup executor' {
            $options = Get-BaseOption
            $options['cleanupMode'] = 'immediate'
            (& $script:ProviderPath -Context $script:Context -Options $options -Preflight).checks[0].id | Should -BeExactly 'options'
        }
    }

    Context 'the pre-flight' {
        It 'sends reads only, writes no ref and passes for a healthy item, in the order of the checks' {
            $answer = & $script:ProviderPath -Context $script:Context -Options (Get-BaseOption) -Preflight
            @($answer.checks | ForEach-Object { $_.id }) | Should -Be @('replication-state', 'recovery-point', 'stale-test-failover', 'target-group', 'network-isolation', 'target-vnet', 'region', 'role')
            @($answer.checks | Where-Object { $_.state -cne 'pass' }) | Should -BeNullOrEmpty
            foreach ($check in @($answer.checks)) { @($check.PSObject.Properties.Name) | Should -Be @('id', 'state', 'reason') }
            @(Get-WriteCall -World $script:World) | Should -BeNullOrEmpty
            @($script:Context.Restore.CleanupRefs) | Should -BeNullOrEmpty
            @($script:World.Calls | Where-Object { $_.Method -cne 'GET' -and $_.Path -notlike '*ResourceGraph*' }) | Should -BeNullOrEmpty
        }

        It 'gives the sourceCloud <Cloud> the check dr-unsupported and sends no call' -ForEach @(@{ Cloud = 'aws' }, @{ Cloud = 'gcp' }) {
            $options = Get-BaseOption
            $options['sourceCloud'] = $Cloud
            $answer = & $script:ProviderPath -Context $script:Context -Options $options -Preflight
            $answer.checks[0].id | Should -BeExactly 'dr-unsupported'
            $answer.checks[0].state | Should -BeExactly 'unavailable'
            $answer.checks[0].reason | Should -BeExactly 'source-cloud'
            $script:World.Calls.Count | Should -Be 0
            Should -Invoke -CommandName Test-RestorePreflight -Times 0 -Exactly
        }

        It 'reads the sourceCloud <Cloud> like an Azure source' -ForEach @(@{ Cloud = 'azure' }, @{ Cloud = 'on-premises' }) {
            $options = Get-BaseOption
            $options['sourceCloud'] = $Cloud
            @((& $script:ProviderPath -Context $script:Context -Options $options -Preflight).checks | Where-Object { $_.state -ceq 'unavailable' }) | Should -BeNullOrEmpty
        }

        It 'answers item-limit and writes nothing when more items match than maxItems allows' {
            $null = Add-TfItem -World $script:World -Name 'vm-app-02'
            $null = Add-TfItem -World $script:World -Name 'vm-app-03'
            $options = Get-BaseOption
            $options['maxItems'] = 2
            $first = Get-FirstUnavailable -Answer (& $script:ProviderPath -Context $script:Context -Options $options -Preflight)
            $first.id | Should -BeExactly 'item-limit'
            @(Get-WriteCall -World $script:World) | Should -BeNullOrEmpty
            $options['maxItems'] = 3
            @((& $script:ProviderPath -Context $script:Context -Options $options -Preflight).checks | Where-Object { $_.state -ceq 'unavailable' }) | Should -BeNullOrEmpty
            $result = & $script:ProviderPath -Context $script:Context -Options (@{ vaultId = $script:Vault; maxItems = 2 })
            $result.preflight.checks[0].id | Should -BeExactly 'item-limit'
            @($result.cleanupRefs) | Should -BeNullOrEmpty
            @(Get-WriteCall -World $script:World) | Should -BeNullOrEmpty
        }

        It 'refuses <Name> as replication-state' -ForEach $script:StateCase {
            $item = @($script:World.State.Items.Values)[0]
            if ($Detail.ContainsKey('Health')) { $item.properties.replicationHealth = $Detail.Health }
            if ($Detail.ContainsKey('Protection')) { $item.properties.protectionState = $Detail.Protection }
            $first = Get-FirstUnavailable -Answer (& $script:ProviderPath -Context $script:Context -Options (Get-BaseOption) -Preflight)
            $first.id | Should -BeExactly $Id
        }

        It 'lets a warning health pass: only a critical one stops the test failover' {
            @($script:World.State.Items.Values)[0].properties.replicationHealth = 'Warning'
            @((& $script:ProviderPath -Context $script:Context -Options (Get-BaseOption) -Preflight).checks | Where-Object { $_.state -ceq 'unavailable' }) | Should -BeNullOrEmpty
        }

        It 'reports a classic item as classic-retired when the options name it, and when it is all that the vault holds' {
            $item = @($script:World.State.Items.Values)[0]
            $item.properties.providerSpecificDetails.instanceType = 'InMageAzureV2'
            (Get-FirstUnavailable -Answer (& $script:ProviderPath -Context $script:Context -Options (Get-BaseOption) -Preflight)).id | Should -BeExactly 'classic-retired'
            (Get-FirstUnavailable -Answer (& $script:ProviderPath -Context $script:Context -Options (@{ vaultId = $script:Vault; itemNames = @('vm-app-01') }) -Preflight)).id | Should -BeExactly 'classic-retired'
            @(Get-WriteCall -World $script:World) | Should -BeNullOrEmpty
        }

        It 'leaves a classic item out when a modernized one is in the vault, and never targets it' {
            $second = Add-TfItem -World $script:World -Name 'vm-app-02'
            $script:World.State.Items[$second].properties.providerSpecificDetails.instanceType = 'InMageAzureV2'
            @((& $script:ProviderPath -Context $script:Context -Options (Get-BaseOption) -Preflight).checks | Where-Object { $_.state -ceq 'unavailable' }) | Should -BeNullOrEmpty
            $result = & $script:ProviderPath -Context $script:Context -Options (Get-BaseOption)
            @($result.cleanupRefs | ForEach-Object { $_.resourceId }) | Should -Not -Contain $second
        }

        It 'does not target a hybrid kind unless sourceTypes names it, and then fails closed at target-group: the client reads no recovery group of a hybrid kind' {
            $item = @($script:World.State.Items.Values)[0]
            $item.properties.providerSpecificDetails.instanceType = 'HyperVReplicaAzure'
            (Get-FirstUnavailable -Answer (& $script:ProviderPath -Context $script:Context -Options (Get-BaseOption) -Preflight)).id | Should -BeExactly 'replication-state'
            $options = Get-BaseOption
            $options['sourceTypes'] = @('hyperv')
            $answer = & $script:ProviderPath -Context $script:Context -Options $options -Preflight
            (Get-Check -Answer $answer -Id 'replication-state')[0].state | Should -BeExactly 'pass'
            $first = Get-FirstUnavailable -Answer $answer
            $first.id | Should -BeExactly 'target-group'
            $first.reason | Should -BeLike 'group-unreadable*'
            @(Get-WriteCall -World $script:World) | Should -BeNullOrEmpty
        }

        It 'answers replication-state for an item that itemNames names and the vault does not hold' {
            $options = Get-BaseOption
            $options['itemNames'] = @('vm-missing')
            $first = Get-FirstUnavailable -Answer (& $script:ProviderPath -Context $script:Context -Options $options -Preflight)
            $first.id | Should -BeExactly 'replication-state'
            $first.reason | Should -BeExactly 'item-not-found'
        }

        It 'picks the items that itemNames names, without regard to letter case' {
            $null = Add-TfItem -World $script:World -Name 'vm-app-02'
            $options = Get-BaseOption
            $options['itemNames'] = @('VM-APP-02')
            $result = & $script:ProviderPath -Context $script:Context -Options $options
            @($result.cleanupRefs).Count | Should -Be 1
            $result.cleanupRefs[0].resourceId | Should -BeLike '*/replicationProtectedItems/vm-app-02'
        }

        It 'answers rbac for a vault that refuses the read, and replication-state for a vault that is missing or does not answer' -ForEach @(
            @{ Status = 403; Id = 'rbac' }
            @{ Status = 401; Id = 'rbac' }
            @{ Status = 404; Id = 'replication-state' }
            @{ Status = $null; Id = 'replication-state' }
        ) {
            Add-TfFault -World $script:World -Method 'GET' -Pattern '/replicationProtectedItems\z' -Status $Status
            $answer = & $script:ProviderPath -Context $script:Context -Options (Get-BaseOption) -Preflight
            @($answer.checks).Count | Should -Be 1
            $answer.checks[0].id | Should -BeExactly $Id
            $answer.checks[0].state | Should -BeExactly 'unavailable'
        }

        It 'answers recovery-point when no point fits the option, and nothing when the latest point is asked for' {
            $script:World.State.Points = @()
            (Get-FirstUnavailable -Answer (& $script:ProviderPath -Context $script:Context -Options (Get-BaseOption) -Preflight)).id | Should -BeExactly 'recovery-point'
            $options = Get-BaseOption
            $options['recoveryPointOption'] = 'latest'
            @((& $script:ProviderPath -Context $script:Context -Options $options -Preflight).checks | Where-Object { $_.state -ceq 'unavailable' }) | Should -BeNullOrEmpty
        }

        It 'answers recovery-point for an app-consistent point that does not exist, and for a custom time before the oldest point' {
            $script:World.State.Points = @($script:World.State.Points | Where-Object { $_.properties.recoveryPointType -ceq 'CrashConsistent' })
            $options = Get-BaseOption
            $options['recoveryPointOption'] = 'latest-app-consistent'
            (Get-FirstUnavailable -Answer (& $script:ProviderPath -Context $script:Context -Options $options -Preflight)).id | Should -BeExactly 'recovery-point'
            $options['recoveryPointOption'] = 'custom'
            $options['recoveryPointAt'] = '2026-11-10T08:00:00Z'
            (Get-FirstUnavailable -Answer (& $script:ProviderPath -Context $script:Context -Options $options -Preflight)).id | Should -BeExactly 'recovery-point'
            $options['recoveryPointAt'] = '2026-11-10T08:30:00Z'
            @((& $script:ProviderPath -Context $script:Context -Options $options -Preflight).checks | Where-Object { $_.state -ceq 'unavailable' }) | Should -BeNullOrEmpty
        }

        It 'answers stale-test-failover for a pending test failover that this run did not start, and names no ref' {
            Set-TfPending -World $script:World -ItemId $script:ItemId -JobName (Get-AsrTestId -Kind 'job2')
            $first = Get-FirstUnavailable -Answer (& $script:ProviderPath -Context $script:Context -Options (Get-BaseOption) -Preflight)
            $first.id | Should -BeExactly 'stale-test-failover'
            @(Get-WriteCall -World $script:World) | Should -BeNullOrEmpty
            @($script:Context.Restore.CleanupRefs) | Should -BeNullOrEmpty
        }

        It 'answers stale-test-failover for an item that lists the cleanup although it names no job' {
            $properties = @($script:World.State.Items.Values)[0].properties
            $properties.allowedOperations = @('TestFailoverCleanup')
            (Get-FirstUnavailable -Answer (& $script:ProviderPath -Context $script:Context -Options (Get-BaseOption) -Preflight)).id | Should -BeExactly 'stale-test-failover'
        }

        It 'does not call a pending test failover stale when the lease of this run names its job, and does when the lease names another job' {
            Set-TfPending -World $script:World -ItemId $script:ItemId -JobName (Get-AsrTestId -Kind 'job')
            $now = $script:Clock.Now
            $null = Write-AsrLease -Context $script:Context -ItemId $script:ItemId -StartRequestedUtc $now -ExpiresUtc $now.AddMinutes(120) -JobName (Get-AsrTestId -Kind 'job')
            @((& $script:ProviderPath -Context $script:Context -Options (Get-BaseOption) -Preflight).checks | Where-Object { $_.state -ceq 'unavailable' }) | Should -BeNullOrEmpty
            $null = Write-AsrLease -Context $script:Context -ItemId $script:ItemId -StartRequestedUtc $now -ExpiresUtc $now.AddMinutes(120) -JobName (Get-AsrTestId -Kind 'job2')
            (Get-FirstUnavailable -Answer (& $script:ProviderPath -Context $script:Context -Options (Get-BaseOption) -Preflight)).id | Should -BeExactly 'stale-test-failover'
        }

        It 'answers artifacts-dir when the context has no folder for the lease, and sends no call' {
            $script:Context.ArtifactsDir = ''
            $answer = & $script:ProviderPath -Context $script:Context -Options (Get-BaseOption) -Preflight
            (Get-FirstUnavailable -Answer $answer).id | Should -BeExactly 'artifacts-dir'
            $script:World.Calls.Count | Should -Be 0
        }
    }

    Context 'the target-group pre-flight: the machine lands in the recovery group of the item' {
        It 'passes for the recovery group, names it in the reason and reads the group in the subscription of the item' {
            $answer = & $script:ProviderPath -Context $script:Context -Options (Get-BaseOption) -Preflight
            $check = (Get-Check -Answer $answer -Id 'target-group')[0]
            $check.state | Should -BeExactly 'pass'
            $check.reason | Should -BeExactly 'recovery group rg-dr-test'
            $graph = @($script:World.Calls | Where-Object { $_.Path -like '*ResourceGraph*' -and ([string]$_.Body['query']) -match 'resourcegroups' })
            $graph.Count | Should -Be 1
            @($graph[0].Body['subscriptions']) | Should -Be @((Get-AsrTestId -Kind 'subscription'))
            [string]$graph[0].Body['query'] | Should -Match "name =~ 'rg-dr-test'"
        }

        It 'answers unavailable(target-group) for <Name> and neither records a ref nor sends a write' -ForEach $script:TargetGroupCase {
            $subscription = $(if ($Subscription.Length -gt 0) { $Subscription } else { Get-AsrTestId -Kind 'subscription' })
            Set-ItemDetail -World $script:World -Name 'recoveryAzureResourceGroupId' -Value "/subscriptions/$subscription/resourceGroups/$Group"
            $script:World.State.GraphGroup = $Graph
            $answer = & $script:ProviderPath -Context $script:Context -Options (Get-BaseOption) -Preflight
            $first = Get-FirstUnavailable -Answer $answer
            $first.id | Should -BeExactly 'target-group'
            $first.reason | Should -BeLike "$Rule*"
            $first.reason | Should -BeLike "*recovery group $Group*"
            $result = & $script:ProviderPath -Context $script:Context -Options (Get-BaseOption)
            ($result.preflight.checks | Where-Object { $_.state -ceq 'unavailable' } | Select-Object -First 1).id | Should -BeExactly 'target-group'
            $result.recoveryPoint | Should -BeNullOrEmpty
            @($result.cleanupRefs) | Should -BeNullOrEmpty
            @($result.restoredRefs) | Should -BeNullOrEmpty
            @($script:Context.Restore.CleanupRefs) | Should -BeNullOrEmpty -Because 'Add-RestoreCleanupRef is never called for a group that is refused'
            @(Get-WriteCall -World $script:World) | Should -BeNullOrEmpty -Because 'the call set of a refused group holds reads only'
        }

        It 'answers unavailable(target-group) when the item names no recovery group, and when the group cannot be read' {
            Set-ItemDetail -World $script:World -Name 'recoveryAzureResourceGroupId' -Value $null
            (Get-FirstUnavailable -Answer (& $script:ProviderPath -Context $script:Context -Options (Get-BaseOption) -Preflight)).id | Should -BeExactly 'target-group'
            Set-ItemDetail -World $script:World -Name 'recoveryAzureResourceGroupId' -Value ('/subscriptions/' + (Get-AsrTestId -Kind 'subscription') + '/resourceGroups/rg-dr-test')
            $script:World.State.GraphGroup = $null
            $first = Get-FirstUnavailable -Answer (& $script:ProviderPath -Context $script:Context -Options (Get-BaseOption) -Preflight)
            $first.id | Should -BeExactly 'target-group'
            $first.reason | Should -BeLike 'group-read-failed*'
        }

        It 'protects the group of the source machine of the item and the source CELL group, through the one definition of a protected group' {
            $text = [System.IO.File]::ReadAllText($script:ProviderPath)
            $tree = [System.Management.Automation.Language.Parser]::ParseFile($script:ProviderPath, [ref]$null, [ref]$null)
            $called = @($tree.FindAll({ param($n) $n -is [System.Management.Automation.Language.CommandAst] }, $true) | ForEach-Object { $_.GetCommandName() })
            $called | Should -Contain 'Get-RestoreProtectedGroup'
            $called | Should -Contain 'Assert-NotSourceCellRg'
            @($tree.FindAll({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and ($n.Name -ceq 'Assert-NotSourceCellRg' -or $n.Name -ceq 'Get-RestoreProtectedGroup') }, $true)) | Should -BeNullOrEmpty -Because 'the definitions are called and never copied'
            $text | Should -Match 'ProtectedResourceGroup'
        }

        It 'adds no vault to the protected groups: the vault of the pair lives in the recovery group and must not block it' {
            $item = @($script:World.State.Items.Values)[0]
            $item.id | Should -BeLike '*rg-vault-test*'
            $answer = & $script:ProviderPath -Context $script:Context -Options (Get-BaseOption) -Preflight
            (Get-Check -Answer $answer -Id 'target-group')[0].state | Should -BeExactly 'pass'
            Set-ItemDetail -World $script:World -Name 'recoveryAzureResourceGroupId' -Value ('/subscriptions/' + (Get-AsrTestId -Kind 'subscription') + '/resourceGroups/rg-vault-test')
            $script:World.State.Graph['group'].data[0].name = 'rg-vault-test'
            (Get-Check -Answer (& $script:ProviderPath -Context $script:Context -Options (Get-BaseOption) -Preflight) -Id 'target-group')[0].state | Should -BeExactly 'pass' -Because 'the vault group is the recovery group in this pair'
        }
    }

    Context 'the network-isolation pre-flight: the test machine attaches to the isolated network of the twin' {
        It 'answers unavailable(network-isolation) with <Reason> for <Name>, and neither records a ref nor sends a write' -ForEach $script:NetworkCase {
            $subscription = Get-AsrTestId -Kind 'subscription'
            $options = Get-BaseOption
            switch ($Net) {
                'recovery' { $options['networkId'] = "/subscriptions/$subscription/resourceGroups/rg-dr-test/providers/Microsoft.Network/virtualNetworks/vnet-dr-test" }
                'other-group' { $options['networkId'] = "/subscriptions/$subscription/resourceGroups/rg-other/providers/Microsoft.Network/virtualNetworks/vnet-x" }
                'other-subscription' { $options['networkId'] = '/subscriptions/00000000-0000-0000-0000-000000000002/resourceGroups/rg-twin-test/providers/Microsoft.Network/virtualNetworks/vnet-x' }
                'none' { $script:Context.Twin.VnetId = $null }
                'twin-region' { $script:Context.Twin.Region = 'westus' }
                'second' {
                    $options['networkId'] = "/subscriptions/$subscription/resourceGroups/rg-twin-test/providers/Microsoft.Network/virtualNetworks/vnet-second"
                    $script:World.State.GraphNet = $(if ($GraphName -ceq 'refused') { $null } else { $GraphName })
                }
            }
            $first = Get-FirstUnavailable -Answer (& $script:ProviderPath -Context $script:Context -Options $options -Preflight)
            $first.id | Should -BeExactly 'network-isolation'
            $first.reason | Should -BeExactly $Reason
            $result = & $script:ProviderPath -Context $script:Context -Options $options
            ($result.preflight.checks | Where-Object { $_.state -ceq 'unavailable' } | Select-Object -First 1).id | Should -BeExactly 'network-isolation'
            @($result.cleanupRefs) | Should -BeNullOrEmpty
            @(Get-WriteCall -World $script:World) | Should -BeNullOrEmpty
        }

        It 'passes for the network of the twin with no read of the network, and for a second network of the twin group in the recovery region with one read of its location' {
            $answer = & $script:ProviderPath -Context $script:Context -Options (Get-BaseOption) -Preflight
            (Get-Check -Answer $answer -Id 'network-isolation')[0].state | Should -BeExactly 'pass'
            @($script:World.Calls | Where-Object { $_.Path -like '*ResourceGraph*' -and ([string]$_.Body['query']) -match 'virtualnetworks' }).Count | Should -Be 0
            $options = Get-BaseOption
            $options['networkId'] = '/subscriptions/' + (Get-AsrTestId -Kind 'subscription') + '/resourceGroups/rg-twin-test/providers/Microsoft.Network/virtualNetworks/vnet-second'
            $second = & $script:ProviderPath -Context $script:Context -Options $options -Preflight
            (Get-Check -Answer $second -Id 'network-isolation')[0].state | Should -BeExactly 'pass'
            @($script:World.Calls | Where-Object { $_.Path -like '*ResourceGraph*' -and ([string]$_.Body['query']) -match 'virtualnetworks' }).Count | Should -Be 1
        }
    }

    Context 'the success hand-over' {
        BeforeEach {
            Set-JobBody -World $script:World -Name 'suspended'
            Mock -CommandName Invoke-RestoreCleanup -MockWith { [pscustomobject]@{ removed = @(); failed = @(); skipped = @(); wouldRemove = @() } }
        }

        It 'returns a restore-provider-result result: the platform times, the point of the record, the machine in the recovery group, one ref for the item, the RPO and the cost' {
            $result = Invoke-Provider
            @(Get-C203Problem -Result $result) | Should -BeNullOrEmpty
            $result.provider.id | Should -BeExactly 'asr-test-failover'
            $result.provider.kind | Should -BeExactly 'native'
            $result.recoveryPoint.tier | Should -BeExactly 'replica'
            $result.recoveryPoint.source | Should -BeExactly 'azure-site-recovery'
            $result.recoveryPoint.consistency | Should -BeExactly 'crash'
            $result.recoveryPoint.createdAt | Should -BeExactly '2026-11-10T08:55:00Z'
            $result.recoveryPoint.id | Should -BeLike '*/replicationProtectedItems/vm-app-01/recoveryPoints/point-0003'
            $result.requestedAt | Should -BeExactly '2026-11-10T09:00:00Z'
            $result.jobStartedAt | Should -BeExactly '2026-11-10T09:00:20Z'
            $result.jobCompletedAt | Should -BeNullOrEmpty -Because 'the job waits suspended for the stop of the test failover and has no end time'
            $result.dataReadyAt | Should -BeExactly '2026-11-10T09:00:00Z' -Because 'the Forge timer: the instant at which the wait returned'
            @($result.restoredRefs).Count | Should -Be 1
            $machine = $result.restoredRefs[0]
            $machine.kind | Should -BeExactly 'vm'
            $machine.shape | Should -BeExactly 'vm-disk'
            $machine.resourceId | Should -BeExactly ('/subscriptions/' + (Get-AsrTestId -Kind 'subscription') + '/resourceGroups/rg-dr-test/providers/Microsoft.Compute/virtualMachines/vm-app-01-test')
            @($machine.PSObject.Properties.Name) | Should -Not -Contain 'sourceVaultId' -Because 'the vault must not make the recovery group a protected group'
            $named = (Get-Check -Answer $result.preflight -Id 'target-group')[0].reason -replace '\Arecovery group ', ''
            $machine.resourceId | Should -BeLike "*/resourceGroups/$named/providers/Microsoft.Compute/*" -Because 'the machine lies in the recovery group that the target-group check named'
            @($result.cleanupRefs).Count | Should -Be 1
            @($result.cleanupRefs[0].PSObject.Properties.Name) | Should -Be @('kind', 'resourceId', 'createdByRunId', 'jobId')
            $result.cleanupRefs[0].kind | Should -BeExactly 'asr-test-failover'
            $result.cleanupRefs[0].resourceId | Should -BeExactly $script:ItemId
            $result.cleanupRefs[0].createdByRunId | Should -BeExactly $script:Context.RunId
            $result.cleanupRefs[0].jobId | Should -BeExactly (Get-AsrTestId -Kind 'job')
            $result.cost.unit | Should -BeExactly 'vm-hour'
            $result.cost.meteredUnits | Should -Be 2
            @($result.measurements).Count | Should -Be 1
            $result.measurements[0].name | Should -BeExactly 'replication.rpo'
            $result.measurements[0].value | Should -Be 30
            $result.measurements[0].unit | Should -BeExactly 's'
            $result.measurements[0].source | Should -BeExactly 'platform'
            $result.PSObject.Properties['failure'] | Should -BeNullOrEmpty
            $result.PSObject.Properties['findings'] | Should -BeNullOrEmpty
        }

        It 'does not call the cleanup executor and starts no cleanup on the success path: the driver removes the refs at the end of the drill' {
            $null = Invoke-Provider
            Should -Invoke -CommandName Invoke-RestoreCleanup -Times 0 -Exactly
            @($script:World.Calls | Where-Object { $_.Path -like '*testFailoverCleanup*' }) | Should -BeNullOrEmpty
        }

        It 'hands over a job that succeeded, and takes jobCompletedAt from its record' {
            Set-JobBody -World $script:World -Name 'succeeded'
            $result = Invoke-Provider
            $result.PSObject.Properties['failure'] | Should -BeNullOrEmpty
            $result.jobCompletedAt | Should -BeExactly '2026-11-10T09:07:50Z'
        }

        It 'waits for a job that is in progress and hands over when it waits suspended, with dataReadyAt at the instant the wait returned' {
            $reads = @{ Count = 0 }
            $inProgress = $script:World.State.Jobs['inProgress']
            $suspended = $script:World.State.Jobs['suspended']
            $script:World.State.Jobs[(Get-AsrTestId -Kind 'job')] = ({ param($W, $Name) $null = $W, $Name; $reads.Count++; if ($reads.Count -le 3) { $inProgress } else { $suspended } }.GetNewClosure())
            $result = Invoke-Provider
            $result.PSObject.Properties['failure'] | Should -BeNullOrEmpty
            @($script:Clock.Sleeps).Count | Should -Be 3
            $result.dataReadyAt | Should -BeExactly '2026-11-10T09:01:30Z' -Because 'three polls of 30 seconds after the start'
        }

        It 'sends the start for the point that the option names: <Option>' -ForEach $script:PointCase {
            $options = Get-BaseOption
            $options['recoveryPointOption'] = $Option
            if ($null -ne $At) { $options['recoveryPointAt'] = $At }
            $answer = Invoke-Provider -Option $options
            $answer.PSObject.Properties['failure'] | Should -BeNullOrEmpty
            $posted = (Get-StartCall -World $script:World)[0].Body.properties.providerSpecificDetails.recoveryPointId
            if ($null -eq $Sent) { $posted | Should -BeNullOrEmpty -Because 'the latest point is a JSON null' } else { $posted | Should -BeLike "*/recoveryPoints/$Sent" }
            $answer.recoveryPoint.id | Should -BeLike "*/recoveryPoints/$Result"
            $answer.recoveryPoint.consistency | Should -BeExactly $Consistency
            $answer.recoveryPoint.createdAt | Should -BeExactly $Created
            @(Get-C203Problem -Result $answer) | Should -BeNullOrEmpty
        }

        It 'reports the consistency unknown when no record of the list matches the point that the job names' {
            $body = Get-JobBodyCopy -World $script:World -Name 'suspended'
            $body.properties.customDetails.protectedItemDetails[0].recoveryPointId = $script:ItemId + '/recoveryPoints/point-9999'
            $script:World.State.Jobs[(Get-AsrTestId -Kind 'job')] = $body
            $options = Get-BaseOption
            $options['recoveryPointOption'] = 'latest'
            $result = Invoke-Provider -Option $options
            $result.recoveryPoint.consistency | Should -BeExactly 'unknown'
            $result.recoveryPoint.createdAt | Should -BeExactly '2026-11-10T08:55:00Z'
        }

        It 'records the ref before the start POST, the proof before the first poll, and the lease with no name before the POST and with the name before the first poll' {
            $null = Invoke-Provider
            $post = @($script:World.Snapshots | Where-Object { $_.Method -ceq 'POST' })
            $post.Count | Should -Be 1
            @($post[0].Refs).Count | Should -Be 1
            $post[0].Refs[0].kind | Should -BeExactly 'asr-test-failover'
            @($post[0].Refs[0].PSObject.Properties.Name) | Should -Not -Contain 'jobId' -Because 'the job is not known before the start returns'
            @($post[0].Leases).Count | Should -Be 1
            (ConvertFrom-Json -InputObject $post[0].Leases[0]).jobName | Should -BeNullOrEmpty
            $firstRead = @($script:World.Snapshots | Where-Object { $_.Method -ceq 'GET' -and $_.Path -like '*/replicationJobs/*' })[0]
            $firstRead.Index | Should -BeGreaterThan $post[0].Index
            @($firstRead.Refs).Count | Should -Be 1
            $firstRead.Refs[0].jobId | Should -BeExactly (Get-AsrTestId -Kind 'job')
            (ConvertFrom-Json -InputObject $firstRead.Leases[0]).jobName | Should -BeExactly (Get-AsrTestId -Kind 'job')
            @($script:Context.Restore.CleanupRefs).Count | Should -Be 1 -Because 'the provider never records a second ref for the item'
        }

        It 'sends no write but the start POST and the tags merge, and the tags carry the run and the end of the hold' {
            $null = Invoke-Provider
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

        It 'retries the move of the lease through the client when the file system refuses it for a moment, and the call still completes' {
            $moves = @{ Count = 0 }
            Mock -CommandName Move-AsrLeaseFile -ModuleName AsrReplication -MockWith ({
                    param($Source, $Destination)
                    $moves.Count++
                    if ($moves.Count -eq 1) { throw [System.UnauthorizedAccessException]::new('Access to the path is denied.') }
                    [System.IO.File]::Move($Source, $Destination, $true)
                }.GetNewClosure())
            $result = Invoke-Provider
            $result.PSObject.Properties['failure'] | Should -BeNullOrEmpty
            $moves.Count | Should -Be 3 -Because 'one refused move, its retry, and the move of the lease with the job name'
            $script:Clock.Sleeps | Should -Contain 0.2 -Because 'the client waits through Start-AsrSleep, so the fake clock sees it'
            $lease = @(Get-AsrLease -Context $script:Context)
            $lease.Count | Should -Be 1
            $lease[0].JobName | Should -BeExactly $result.cleanupRefs[0].jobId
        }

        It 'holds no retry of its own: in neither provider script a loop or a try statement contains a call of Write-AsrLease, and neither sleeps (the client owns the retry): <File>' -ForEach @(@{ File = 'asr-test-failover.ps1' }, @{ File = 'azure-local-asr.ps1' }) {
            $path = Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'stage-modules' 'restore' $File
            $tree = [System.Management.Automation.Language.Parser]::ParseFile($path, [ref]$null, [ref]$null)
            $retry = @($tree.FindAll({ param($node) ($node -is [System.Management.Automation.Language.LoopStatementAst] -or $node -is [System.Management.Automation.Language.TryStatementAst]) -and $node.Extent.Text -match '(?i)\bWrite-AsrLease\b' }, $true))
            $retry.Count | Should -Be 0 -Because 'a loop or a try around Write-AsrLease is a retry of the provider'
            $sleeps = @($tree.FindAll({ param($node) $node -is [System.Management.Automation.Language.CommandAst] -and $node.GetCommandName() -imatch '\A(?:Start-Sleep|Start-AsrSleep)\z' }, $true))
            $sleeps.Count | Should -Be 0
            $calls = @($tree.FindAll({ param($node) $node -is [System.Management.Automation.Language.CommandAst] -and $node.GetCommandName() -ieq 'Write-AsrLease' }, $true))
            $calls.Count | Should -Be 2 -Because 'the lease with no name before the start and the lease with the name after it'
        }

        It 'sends the calls that callset.json lists for the restore, and no other' {
            $null = Invoke-Provider
            $file = ConvertFrom-Json -InputObject ([System.IO.File]::ReadAllText((Join-Path $script:RepoRoot 'tests' 'replication-restore' 'fixtures' 'modules' 'asr-test-failover' 'callset.json')))
            $file.schemaVersion | Should -Be 1
            @(Get-TfCallSetText -Call $script:World.Calls) | Should -Be @(Get-TfCallSetText -Row $file.restore)
        }

        It 'returns the first result for a second call of the same run, with no second POST and no second ref' {
            $first = Invoke-Provider
            $second = Invoke-Provider
            @(Get-StartCall -World $script:World).Count | Should -Be 1
            @($script:Context.Restore.CleanupRefs).Count | Should -Be 1
            (ConvertTo-Json -InputObject $second -Depth 20) | Should -BeExactly (ConvertTo-Json -InputObject $first -Depth 20)
        }

        It 'rebuilds the ref and its proof from the lease when the call comes with a context that has none, and still sends no POST' {
            $null = Invoke-Provider
            $fresh = New-TfContext -ArtifactsDir $script:Context.ArtifactsDir
            $script:World.State.Context = $fresh
            $again = & $script:ProviderPath -Context $fresh -Options (Get-BaseOption)
            @(Get-StartCall -World $script:World).Count | Should -Be 1
            @($fresh.Restore.CleanupRefs).Count | Should -Be 1
            $fresh.Restore.CleanupRefs[0].jobId | Should -BeExactly (Get-AsrTestId -Kind 'job')
            $again.cleanupRefs[0].jobId | Should -BeExactly (Get-AsrTestId -Kind 'job')
        }

        It 'never fails the call for a tag merge that fails: the medium finding tag-failed carries the text about the drill-lifecycle group sweeper backstop' {
            Add-TfFault -World $script:World -Method 'PATCH' -Pattern 'tags/default\z' -Status 403
            $result = Invoke-Provider
            $result.PSObject.Properties['failure'] | Should -BeNullOrEmpty
            @($result.cleanupRefs).Count | Should -Be 1
            @($result.restoredRefs).Count | Should -Be 1
            @($result.findings).Count | Should -Be 1
            $found = $result.findings[0]
            $found.id | Should -BeExactly 'tag-failed'
            $found.severity | Should -BeExactly 'medium'
            $found.category | Should -BeExactly 'configuration'
            $found.resourceRef | Should -BeExactly $result.restoredRefs[0].resourceId
            $found.title | Should -Not -BeNullOrEmpty
            $found.remediation | Should -Match 'the drill-lifecycle group sweeper backstop'
            $found.remediation | Should -Match 'until the cleanup runs|at the end of the drill'
            @(Get-C203Problem -Result $result) | Should -BeNullOrEmpty
            Should -Invoke -CommandName Invoke-RestoreCleanup -Times 0 -Exactly
        }

        It 'returns no machine ref and the finding machine-unnamed when neither the job record nor the item names the test machine' {
            Set-ItemDetail -World $script:World -Name 'tfoAzureVMName' -Value $null
            $body = Get-JobBodyCopy -World $script:World -Name 'suspended'
            $null = $body.properties.customDetails.protectedItemDetails[0].Remove('testVmName')
            $script:World.State.Jobs[(Get-AsrTestId -Kind 'job')] = $body
            $result = Invoke-Provider
            $result.PSObject.Properties['failure'] | Should -BeNullOrEmpty
            @($result.restoredRefs) | Should -BeNullOrEmpty
            @($result.cleanupRefs).Count | Should -Be 1
            $result.findings[0].id | Should -BeExactly 'machine-unnamed'
            @(Get-WriteCall -World $script:World | Where-Object { $_.Method -ceq 'PATCH' }) | Should -BeNullOrEmpty
            @(Get-C203Problem -Result $result) | Should -BeNullOrEmpty
        }

        It 'starts every item with its own ref, lease and proof, hands over one machine for each, and reports the oldest point' {
            $null = Add-TfItem -World $script:World -Name 'vm-app-02'
            $body = Get-JobBodyCopy -World $script:World -Name 'suspended'
            $body.properties.customDetails.protectedItemDetails[0].testVmName = 'vm-app-02-test'
            $script:World.State.Jobs[(Get-AsrTestId -Kind 'job2')] = $body
            $options = Get-BaseOption
            $options['recoveryPointOption'] = 'latest-processed'
            $result = Invoke-Provider -Option $options
            @(Get-C203Problem -Result $result) | Should -BeNullOrEmpty
            @($result.cleanupRefs).Count | Should -Be 2
            @($result.cleanupRefs | ForEach-Object { $_.jobId }) | Should -Be @((Get-AsrTestId -Kind 'job'), (Get-AsrTestId -Kind 'job2'))
            @($result.restoredRefs | ForEach-Object { $_.resourceId } | Sort-Object -Unique).Count | Should -Be 2
            @(Get-StartCall -World $script:World).Count | Should -Be 2
            $second = @($script:World.Snapshots | Where-Object { $_.Method -ceq 'POST' })[1]
            @($second.Refs).Count | Should -Be 2
            $second.Refs[0].jobId | Should -BeExactly (Get-AsrTestId -Kind 'job')
            @($second.Refs[1].PSObject.Properties.Name) | Should -Not -Contain 'jobId'
            $result.cost.meteredUnits | Should -Be 4
            Should -Invoke -CommandName Invoke-RestoreCleanup -Times 0 -Exactly
        }
    }

    Context 'every path where the call did not complete' {
        BeforeEach {
            Set-JobBody -World $script:World -Name 'suspended'
            Mock -CommandName Invoke-RestoreCleanup -MockWith { [pscustomobject]@{ removed = @(); failed = @(); skipped = @(); wouldRemove = @() } }
        }

        It 'cleans up once in finally with the explicit budget, keeps the ref and answers <Reason> for <Name>' -ForEach $script:IncompleteCase {
            Set-IncompleteCase -World $script:World -Case $Case
            $options = Get-BaseOption
            $options['timeoutMinutes'] = 1
            $result = Invoke-Provider -Option $options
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
            Set-IncompleteCase -World $script:World -Case 'start-lost'
            $result = Invoke-Provider
            $result.failure.reason | Should -BeExactly 'start-unconfirmed'
            $result.failure.detail | Should -Match 'item 1 of 1'
            $result.failure.detail | Should -Match 'Cleanup test failover pending'
            $result.failure.detail | Should -Match 'Replicated items'
            $result.failure.detail | Should -Match 'stale-test-failover'
            @($result.cleanupRefs[0].PSObject.Properties.Name) | Should -Not -Contain 'jobId'
        }

        It 'never adopts a test failover that another operator started between the pre-flight and the lost response (the collision mutant)' {
            $script:World.State.OnStart = { param($W, $Call, $ItemId) $null = $Call; Set-TfPending -World $W -ItemId $ItemId -JobName (Get-AsrTestId -Kind 'job2'); throw (New-AsrWrapperError -Status $null) }
            $result = Invoke-Provider
            $result.failure.reason | Should -BeExactly 'start-unconfirmed'
            @($result.cleanupRefs[0].PSObject.Properties.Name) | Should -Not -Contain 'jobId' -Because 'the pending job of the other operator is never adopted'
            @($script:Context.Restore.CleanupRefs[0].PSObject.Properties.Name) | Should -Not -Contain 'jobId'
            @($script:World.Calls | Where-Object { $_.Path -like '*testFailoverCleanup*' }) | Should -BeNullOrEmpty
            $item = $script:World.State.Items[$script:ItemId]
            $item.properties.currentScenario.jobId | Should -BeLike ('*/replicationJobs/' + (Get-AsrTestId -Kind 'job2')) -Because 'the other job is still pending'
        }

        It 'answers start-unconfirmed for a second call whose lease names no job, and sends no POST' {
            $now = $script:Clock.Now
            $null = Write-AsrLease -Context $script:Context -ItemId $script:ItemId -StartRequestedUtc $now -ExpiresUtc $now.AddMinutes(120)
            $result = Invoke-Provider
            $result.failure.reason | Should -BeExactly 'start-unconfirmed'
            @(Get-StartCall -World $script:World).Count | Should -Be 0
            Should -Invoke -CommandName Invoke-RestoreCleanup -Times 1 -Exactly
        }

        It 'sends no second POST for a second call whose test failover was cleaned up in between, and answers start-failed' {
            $null = Invoke-Provider
            Set-TfCleaned -World $script:World -ItemId $script:ItemId
            $result = Invoke-Provider
            $result.failure.reason | Should -BeExactly 'start-failed'
            @(Get-StartCall -World $script:World).Count | Should -Be 1
        }

        It 'cleans up the refs of every item that was started when a later item cannot be started, with the budget for the refs of the call' {
            $null = Add-TfItem -World $script:World -Name 'vm-app-02'
            $script:World.State.OnStart = {
                param($W, $Call, $ItemId)
                $null = $Call
                if ($ItemId -like '*/vm-app-02') { throw (New-AsrWrapperError -Status 403 -Code 'AuthorizationFailed') }
                Set-TfPending -World $W -ItemId $ItemId -JobName (Get-AsrTestId -Kind 'job')
                $W.State.Items[$ItemId]
            }
            $result = Invoke-Provider
            $result.failure.reason | Should -BeExactly 'start-failed'
            $result.failure.detail | Should -Match 'item 2 of 2'
            @($result.cleanupRefs).Count | Should -Be 2
            $budget = Get-AsrCleanupBudgetSeconds -RefCount 2
            Should -Invoke -CommandName Invoke-RestoreCleanup -Times 1 -Exactly -ParameterFilter { @($CleanupRefs).Count -eq 2 -and $BudgetSeconds -eq $budget }
        }

        It 'passes the deadline of the context to the wait: a deadline that passes is the reason timeout' {
            $script:Context.DeadlineUtc = $script:Clock.Now.AddMinutes(2)
            Set-IncompleteCase -World $script:World -Case 'job-never-ends'
            $result = Invoke-Provider
            $result.failure.reason | Should -BeExactly 'timeout'
            ($script:Clock.Now - $script:Clock.Start).TotalMinutes | Should -BeLessOrEqual 2.5
        }

        It 'names a ref that the executor reported failed in failure.detail, by its place, and keeps the original reason and every ref' {
            Set-IncompleteCase -World $script:World -Case 'job-failed'
            Mock -CommandName Invoke-RestoreCleanup -MockWith {
                [pscustomobject]@{ removed = @(); failed = @([pscustomobject]@{ kind = 'asr-test-failover'; resourceId = (Get-AsrTestId -Kind 'item'); reason = 'not-proven'; detail = 'job-mismatch' }); skipped = @(); wouldRemove = @() }
            }
            $result = Invoke-Provider
            $result.failure.reason | Should -BeExactly 'job-failed'
            $result.failure.detail | Should -Match 'could not remove item 1 of 1 \(not-proven\)'
            $result.failure.detail | Should -Not -Match 'vm-app'
            @($result.cleanupRefs).Count | Should -Be 1
        }

        It 'never throws out of finally when the executor itself fails, and keeps the original reason' {
            Set-IncompleteCase -World $script:World -Case 'job-failed'
            Mock -CommandName Invoke-RestoreCleanup -MockWith { throw [System.ArgumentException]::new('the context cannot protect anything') }
            $result = Invoke-Provider
            $result.failure.reason | Should -BeExactly 'job-failed'
            $result.failure.detail | Should -Match 'The cleanup call itself failed'
            @($result.cleanupRefs).Count | Should -Be 1
        }

        It 'gives up after the third refusal of the lease move and never retries another error, and the executor cleans up once in each case' {
            $calls = @{ Count = 0 }
            Mock -CommandName Move-AsrLeaseFile -ModuleName AsrReplication -MockWith ({ param($Source, $Destination) $null = $Source; $null = $Destination; $calls.Count++; throw [System.IO.IOException]::new('The process cannot access the file because it is being used by another process.') }.GetNewClosure())
            $thrown = $null
            try { $null = Invoke-Provider } catch { $thrown = $_ }
            $thrown | Should -Not -BeNullOrEmpty
            $thrown.Exception | Should -BeOfType ([System.IO.IOException])
            $calls.Count | Should -Be 3
            @($script:Clock.Sleeps | Where-Object { $_ -lt 1 }) | Should -Be @(0.2, 0.4)
            Should -Invoke -CommandName Invoke-RestoreCleanup -Times 1 -Exactly
            $other = @{ Count = 0 }
            Mock -CommandName Move-AsrLeaseFile -ModuleName AsrReplication -MockWith ({ param($Source, $Destination) $null = $Source; $null = $Destination; $other.Count++; throw [System.ArgumentException]::new('a lease that cannot be written') }.GetNewClosure())
            $thrownOther = $null
            try { $null = Invoke-Provider } catch { $thrownOther = $_ }
            $thrownOther.Exception | Should -BeOfType ([System.ArgumentException])
            $other.Count | Should -Be 1
            Should -Invoke -CommandName Invoke-RestoreCleanup -Times 2 -Exactly
        }

        It 'lets an error that is not of the client go on up, after the cleanup of finally has run, and the error is not masked' {
            Mock -CommandName Start-AsrTestFailover -MockWith { throw [System.InvalidOperationException]::new('a bug of the caller') }
            $thrown = $null
            try { $null = Invoke-Provider } catch { $thrown = $_ }
            $thrown.Exception | Should -BeOfType ([System.InvalidOperationException])
            $thrown.Exception.Message | Should -BeExactly 'a bug of the caller'
            Should -Invoke -CommandName Invoke-RestoreCleanup -Times 1 -Exactly
        }
    }

    Context 'the role case: the one call that may need a role on the twin network' {
        BeforeAll {
            $script:TwinPrincipal = '00000000-0000-0000-0000-000000000005'
            $script:TwinRoleId = '00000000-0000-0000-0000-000000000006'
        }

        BeforeEach {
            Set-JobBody -World $script:World -Name 'suspended'
            Mock -CommandName Invoke-RestoreCleanup -MockWith { [pscustomobject]@{ removed = @(); failed = @(); skipped = @(); wouldRemove = @() } }
            # A mock body runs in the scope of the script that calls it, where $script: is the script of the provider: the mock keeps the spy in a closure.
            $spy = @{ World = $script:World; AtEntry = -1; Wrapped = 0 }
            $script:RoleSpy = $spy
            Mock -CommandName Invoke-WithRestoreRole -MockWith ({
                    param($ScriptBlock)
                    $spy.AtEntry = $spy.World.Calls.Count
                    $spy.Wrapped++
                    $value = & $ScriptBlock
                    [pscustomobject]@{ State = 'completed'; Reason = $null; Detail = $null; Value = $value }
                }.GetNewClosure())
        }

        It 'runs both findings: the call is wrapped exactly when the finding says that the start needs the role' {
            foreach ($finding in @('yes', 'no')) {
                $script:Context = New-TfContext -ArtifactsDir (Join-Path $TestDrive ('artifacts-' + $finding))
                $script:World = New-TfWorld -Clock $script:Clock -Context $script:Context
                Install-TfWorld -World $script:World
                Set-JobBody -World $script:World -Name 'suspended'
                $script:RoleSpy.World = $script:World
                $script:RoleSpy.Wrapped = 0
                $options = Get-BaseOption
                if ($finding -ceq 'yes') { $options['twinRole'] = @{ principalId = $script:TwinPrincipal; roleDefinition = $script:TwinRoleId } }
                $answer = Invoke-Provider -Option $options
                $answer.PSObject.Properties['failure'] | Should -BeNullOrEmpty
                $script:RoleSpy.Wrapped | Should -Be $(if ($finding -ceq 'yes') { 1 } else { 0 }) -Because "the finding is $finding"
                @(Get-StartCall -World $script:World).Count | Should -Be 1
            }
        }

        It 'wraps the start call, and only it, in one Invoke-WithRestoreRole at the scope of the twin network, with the principal, the role and the actions of the twin network' {
            $options = Get-BaseOption
            $options['twinRole'] = @{ principalId = $script:TwinPrincipal; roleDefinition = $script:TwinRoleId }
            $answer = Invoke-Provider -Option $options
            $answer.PSObject.Properties['failure'] | Should -BeNullOrEmpty
            Should -Invoke -CommandName Invoke-WithRestoreRole -Times 1 -Exactly
            Should -Invoke -CommandName Invoke-WithRestoreRole -Times 1 -Exactly -ParameterFilter {
                $Scope -ceq (Get-AsrTestId -Kind 'network') -and $PrincipalId -ceq '00000000-0000-0000-0000-000000000005' -and $RoleDefinition.Id -ceq '00000000-0000-0000-0000-000000000006' -and @($RoleDefinition.Actions).Count -gt 0
            }
            $entry = $script:RoleSpy.AtEntry
            $entry | Should -BeGreaterThan 0
            @($script:World.Calls | Select-Object -Skip $entry)[0].Method | Should -BeExactly 'POST' -Because 'the start POST is the first call that the role covers'
            @($script:World.Calls | Select-Object -First $entry | Where-Object { $_.Method -ceq 'POST' -and $_.Path -notlike '*ResourceGraph*' }) | Should -BeNullOrEmpty -Because 'no write goes out before the role is held'
            @(Get-C203Problem -Result $answer) | Should -BeNullOrEmpty
        }

        It 'leaves the core role check out of the pre-flight when twinRole is given, and keeps it when it is not' {
            $options = Get-BaseOption
            @((& $script:ProviderPath -Context $script:Context -Options $options -Preflight).checks | Where-Object { $_.id -ceq 'role' }).Count | Should -Be 1
            $options['twinRole'] = @{ principalId = $script:TwinPrincipal; roleDefinition = $script:TwinRoleId }
            @((& $script:ProviderPath -Context $script:Context -Options $options -Preflight).checks | Where-Object { $_.id -ceq 'role' }).Count | Should -Be 0
        }

        It 'answers start-failed and sends no POST when the role does not become ready, and cleans up the refs of the call once' {
            Mock -CommandName Invoke-WithRestoreRole -MockWith { [pscustomobject]@{ State = 'unavailable'; Reason = 'role'; Detail = 'propagation'; Value = $null } }
            $options = Get-BaseOption
            $options['twinRole'] = @{ principalId = $script:TwinPrincipal; roleDefinition = $script:TwinRoleId }
            $result = Invoke-Provider -Option $options
            $result.failure.reason | Should -BeExactly 'start-failed'
            $result.failure.detail | Should -Match 'role'
            @(Get-StartCall -World $script:World).Count | Should -Be 0
            Should -Invoke -CommandName Invoke-RestoreCleanup -Times 1 -Exactly
        }

        It 'passes a role definition that carries its own actions through as it is' {
            $options = Get-BaseOption
            $options['twinRole'] = @{ principalId = $script:TwinPrincipal; roleDefinition = @{ Id = $script:TwinRoleId; Actions = @('Microsoft.Network/virtualNetworks/read') } }
            $null = Invoke-Provider -Option $options
            Should -Invoke -CommandName Invoke-WithRestoreRole -Times 1 -Exactly -ParameterFilter { @($RoleDefinition.Actions).Count -eq 1 -and $RoleDefinition.Actions[0] -ceq 'Microsoft.Network/virtualNetworks/read' }
        }
    }

    Context 'the structure of the script' {
        BeforeAll {
            $script:Tree = [System.Management.Automation.Language.Parser]::ParseFile($script:ProviderPath, [ref]$null, [ref]$null)
            $script:Commands = @($script:Tree.FindAll({ param($n) $n -is [System.Management.Automation.Language.CommandAst] }, $true))
        }

        It 'calls the cleanup executor once, in the finally of a try, and no other cleanup, delete or wrapper call' {
            $executor = @($script:Commands | Where-Object { $_.GetCommandName() -ceq 'Invoke-RestoreCleanup' })
            $executor.Count | Should -Be 1
            $inFinally = $false
            for ($node = $executor[0].Parent; $null -ne $node; $node = $node.Parent) {
                if ($node -is [System.Management.Automation.Language.TryStatementAst] -and $null -ne $node.Finally -and $node.Finally.Extent.StartOffset -le $executor[0].Extent.StartOffset -and $node.Finally.Extent.EndOffset -ge $executor[0].Extent.EndOffset) { $inFinally = $true }
            }
            $inFinally | Should -BeTrue
            $forbidden = @($script:Commands | ForEach-Object { $_.GetCommandName() } | Where-Object { $_ -match '\A(Remove-|Invoke-CleanupDelete|Start-AsrTestFailoverCleanup|Start-AsrTestMigrateCleanup|Invoke-AsrOrphanReconcile|Clear-|Stop-|Invoke-RestMethod|Invoke-WebRequest|az\z)' })
            $forbidden | Should -BeNullOrEmpty
        }

        It 'passes the budget of the executor from Get-AsrCleanupBudgetSeconds and never as a literal' {
            $executor = @($script:Commands | Where-Object { $_.GetCommandName() -ceq 'Invoke-RestoreCleanup' })[0]
            $elements = @($executor.CommandElements)
            $at = -1
            for ($i = 0; $i -lt $elements.Count; $i++) { if ($elements[$i] -is [System.Management.Automation.Language.CommandParameterAst] -and $elements[$i].ParameterName -ceq 'BudgetSeconds') { $at = $i } }
            $at | Should -BeGreaterThan 0
            $argument = $elements[$at + 1]
            $argument | Should -BeOfType ([System.Management.Automation.Language.ParenExpressionAst])
            @($argument.FindAll({ param($n) $n -is [System.Management.Automation.Language.CommandAst] -and $n.GetCommandName() -ceq 'Get-AsrCleanupBudgetSeconds' }, $true)).Count | Should -Be 1
            @($script:Tree.FindAll({ param($n) $n -is [System.Management.Automation.Language.ConstantExpressionAst] -and $n.Value -is [int] -and $n.Value -in @(600, 660, 1200, 3600) }, $true)) | Should -BeNullOrEmpty
        }

        It 'checks the group of the recovery machine with Assert-NotSourceCellRg before it reads the group, and starts nothing before the pre-flight has been made' {
            $function = @($script:Tree.FindAll({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -ceq 'Test-TargetGroup' }, $true))[0]
            $inside = @($function.FindAll({ param($n) $n -is [System.Management.Automation.Language.CommandAst] }, $true))
            $assert = @($inside | Where-Object { $_.GetCommandName() -ceq 'Assert-NotSourceCellRg' })
            $read = @($inside | Where-Object { $_.GetCommandName() -ceq 'Invoke-ScanAzGraph' })
            $assert.Count | Should -BeGreaterThan 0
            $read.Count | Should -BeGreaterThan 0
            $assert[0].Extent.StartOffset | Should -BeLessThan $read[0].Extent.StartOffset
            $preflight = @($script:Commands | Where-Object { $_.GetCommandName() -ceq 'Get-Preflight' })
            $start = @($script:Commands | Where-Object { $_.GetCommandName() -ceq 'Invoke-ItemStart' })
            $preflight.Count | Should -BeGreaterThan 0
            $start.Count | Should -BeGreaterThan 0
            $preflight[-1].Extent.StartOffset | Should -BeLessThan $start[0].Extent.StartOffset
        }

        It 'holds no Site Recovery path, no Write-Host and no empty catch' {
            $text = [System.IO.File]::ReadAllText($script:ProviderPath)
            $text | Should -Not -Match 'replicationFabrics'
            @($script:Commands | Where-Object { $_.GetCommandName() -ceq 'Write-Host' }) | Should -BeNullOrEmpty
            $catches = @($script:Tree.FindAll({ param($n) $n -is [System.Management.Automation.Language.CatchClauseAst] }, $true))
            @($catches | Where-Object { @($_.Body.Statements).Count -eq 0 }) | Should -BeNullOrEmpty
        }
    }

    Context 'the descriptor' {
        BeforeAll {
            $script:DescriptorPath = Join-Path $script:RepoRoot 'src' 'manifests' 'catalog' 'stage-modules' 'restore' 'asr-test-failover.json'
            $script:DescriptorText = [System.IO.File]::ReadAllText($script:DescriptorPath)
            $script:Descriptor = ConvertFrom-Json -InputObject $script:DescriptorText -AsHashtable -Depth 40
            $script:DescriptorSchema = [System.IO.File]::ReadAllText((Join-Path $script:RepoRoot 'src' 'manifests' 'schema' 'stage-module-descriptor.schema.json'))
            $script:Registry = ConvertFrom-Json -InputObject ([System.IO.File]::ReadAllText((Join-Path $script:RepoRoot 'src' 'manifests' 'catalog' 'stage-modules' 'canonical-registry.json'))) -AsHashtable -Depth 40
            $script:Tree = [System.Management.Automation.Language.Parser]::ParseFile($script:ProviderPath, [ref]$null, [ref]$null)
        }

        It 'validates against the stage-descriptor schema and holds its members' {
            $problem = $null
            $null = Test-Json -Json $script:DescriptorText -Schema $script:DescriptorSchema -ErrorVariable problem -ErrorAction SilentlyContinue
            @($problem | ForEach-Object { $_.Exception.Message }) | Should -BeNullOrEmpty
            $script:Descriptor.id | Should -BeExactly 'asr-test-failover'
            $script:Descriptor.stage | Should -BeExactly 'restore'
            $script:Descriptor.class | Should -BeExactly 'restore-provider'
            $script:Descriptor.maturity | Should -BeExactly 'ga'
            $script:Descriptor.tier | Should -BeExactly 'P1'
            $script:Descriptor.native | Should -BeTrue
            $script:Descriptor.status | Should -BeExactly 'in-development'
            $script:Descriptor.implementation.script | Should -BeExactly 'asr-test-failover.ps1'
            Test-Path -LiteralPath (Join-Path (Split-Path -Parent (Split-Path -Parent $script:DescriptorPath)) '..' '..' '..' 'scripts' 'dr-pipeline' 'stage-modules' 'restore' $script:Descriptor.implementation.script) | Should -BeTrue
        }

        It 'has the defaults of the matrix in every CELL type, read from defaults-proposal.json: advisory, never required, and on only where the matrix says on' {
            $cells = $script:Descriptor.defaults.byCellType
            $matrix = Get-ProposedDefaultRow -Id 'asr-test-failover'
            @($cells.Keys).Count | Should -Be 5
            @($matrix.Keys).Count | Should -Be 5
            foreach ($type in $cells.Keys) {
                $matrix.ContainsKey($type) | Should -BeTrue -Because "the matrix names the CELL type $type"
                $cells[$type].enabled | Should -Be $matrix[$type].enabled -Because $type
                $cells[$type].mode | Should -BeExactly 'advisory' -Because $type
                $cells[$type].required | Should -BeFalse -Because $type
            }
        }

        It 'names the roles at the scopes vault, source and twin-rg: the custom role at the vault, the built-in Reader at the source and the custom run role on the network of the twin, which holds the two actions that the provider types; and lists its prerequisites with the backup-provider that applies it to a source' {
            @($script:Descriptor.identityRoles | ForEach-Object { $_.scope } | Sort-Object -Unique) | Should -Be @('source', 'twin-rg', 'vault')
            $vaultRole = @($script:Descriptor.identityRoles | Where-Object { $_.scope -ceq 'vault' })
            $vaultRole.Count | Should -Be 1
            $vaultRole[0].kind | Should -BeExactly 'custom'
            $vaultRole[0].name | Should -BeExactly 'Forge Site Recovery Test Failover'
            @($script:Descriptor.identityRoles | Where-Object { $_.scope -ceq 'source' } | ForEach-Object { $_.kind + ':' + $_.name }) | Should -Be @('builtin:Reader')
            $twinRole = @($script:Descriptor.identityRoles | Where-Object { $_.scope -ceq 'twin-rg' })
            $twinRole.Count | Should -Be 1
            $twinRole[0].kind | Should -BeExactly 'custom'
            $typed = @($script:Tree.FindAll({ param($n) $n -is [System.Management.Automation.Language.AssignmentStatementAst] -and $n.Left -is [System.Management.Automation.Language.VariableExpressionAst] -and $n.Left.VariablePath.UserPath -ceq 'twinNetworkAction' }, $true))
            $typed.Count | Should -Be 1
            @($twinRole[0].actions | Sort-Object -CaseSensitive) | Should -Be @($typed[0].Right.Expression.SafeGetValue() | Sort-Object -CaseSensitive)
            $ids = @($script:Descriptor.prerequisites | ForEach-Object { $_.id })
            $ids | Should -Be @('replication-state', 'recovery-point', 'stale-test-failover', 'network-isolation', 'backup-provider')
            $provider = @($script:Descriptor.prerequisites | Where-Object { $_.id -ceq 'backup-provider' })[0]
            $provider.kind | Should -BeExactly 'customer-config'
            @($provider.values) | Should -Be @('azure-site-recovery')
            $ids | Should -Not -Contain 'target-group' -Because 'target-group is a core id that the provider evaluates for the recovery group of the item'
        }

        It 'lists every unavailable reason that the script emits, and no reason that it never emits' {
            $commands = @($script:Tree.FindAll({ param($n) $n -is [System.Management.Automation.Language.CommandAst] }, $true))
            $emitted = [System.Collections.Generic.List[string]]::new()
            foreach ($name in @('New-Check', 'Build-Failure')) {
                foreach ($command in @($commands | Where-Object { $_.GetCommandName() -ceq $name })) {
                    $first = @($command.CommandElements)[1]
                    if ($first -is [System.Management.Automation.Language.StringConstantExpressionAst]) { $emitted.Add($first.Value) }
                }
            }
            $emitted.Count | Should -BeGreaterThan 8
            $known = @($script:Registry.unavailableReasons) + @($script:Descriptor.prerequisites | ForEach-Object { $_.id }) + @($script:Descriptor.reasons)
            @($emitted | Where-Object { $known -cnotcontains $_ } | Sort-Object -Unique) | Should -BeNullOrEmpty -Because 'every reason is canonical, a prerequisite or listed in the descriptor'
            $own = @($script:Descriptor.reasons)
            @($own | Where-Object { $emitted -cnotcontains $_ }) | Should -BeNullOrEmpty -Because 'a reason that the script never emits is not listed'
        }

        It 'has the option twinRole exactly when the recorded finding says that the start needs a role on the twin network' {
            $manifestPath = Join-Path $script:RepoRoot 'tests' 'replication-restore' 'fixtures' 'api' 'outcome.json'
            if (Skip-WhenNoRecording -Path $manifestPath) { return }
            $finding = [string](ConvertFrom-Json -InputObject ([System.IO.File]::ReadAllText($manifestPath)) -AsHashtable -Depth 30).roles.startNeedsTwinNetworkRole
            $script:Descriptor.options.schema.properties.ContainsKey('twinRole') | Should -Be ($finding -ceq 'yes')
        }

        It 'states the bounds and the defaults that the script enforces, and accepts and refuses the same options as the script: <Option> <Value>' -ForEach @(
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
            @{ Option = 'sourceCloud'; Value = 'gcp'; Good = $true }
            @{ Option = 'sourceCloud'; Value = 'azure-stack'; Good = $false }
            @{ Option = 'recoveryPointOption'; Value = 'latest-app-consistent'; Good = $true }
            @{ Option = 'recoveryPointOption'; Value = 'custom'; Good = $false }
        ) {
            $options = Get-BaseOption
            $options[$Option] = $Value
            $schemaVerdict = [bool](Test-Json -Json (ConvertTo-Json -InputObject $options -Depth 10 -Compress) -Schema (ConvertTo-Json -InputObject $script:Descriptor.options.schema -Depth 40) -ErrorAction SilentlyContinue)
            $scriptVerdict = @((& $script:ProviderPath -Context $script:Context -Options $options -Preflight).checks | Where-Object { $_.id -ceq 'options' }).Count -eq 0
            $schemaVerdict | Should -Be $Good -Because 'the schema of the descriptor'
            $scriptVerdict | Should -Be $Good -Because 'the script'
        }

        It 'carries its defaults' {
            $defaults = $script:Descriptor.options.defaults
            $defaults.recoveryPointOption | Should -BeExactly 'latest-processed'
            $defaults.sourceCloud | Should -BeExactly 'azure'
            @($defaults.sourceTypes) | Should -Be @('a2a')
            $defaults.timeoutMinutes | Should -Be 60
            $defaults.pollSeconds | Should -Be 30
            $defaults.holdMinutes | Should -Be 120
            $defaults.maxItems | Should -Be 5
            $script:Descriptor.options.schema.required | Should -Be @('vaultId')
        }

        It 'is the one row of the catalog README for the stage restore' {
            $readme = [System.IO.File]::ReadAllText((Join-Path $script:RepoRoot 'src' 'manifests' 'catalog' 'stage-modules' 'README.md'))
            if ($readme -notmatch '(?m)^\| restore \|') {
                Set-ItResult -Skipped -Because 'the catalog README of this repository has no table of the stage modules'
                return
            }
            $readme | Should -Match '(?m)^\| restore \| asr-test-failover \| restore-provider \| ga \| replication-restore \|\r?$'
        }
    }
}
