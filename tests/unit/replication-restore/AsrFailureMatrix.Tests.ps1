#Requires -Version 7.4
#Requires -Modules Pester

# the stateful fake Site Recovery service (tests/replication-restore/AsrServiceFake.psm1) and the failure matrix of the replication providers (the "sweeper test"):
# the real provider script, the real cleanup executor Invoke-RestoreCleanup, the real handler and the real leftover guard, run against that fake after each way in which a call can end.
# The first Describe is the fake's own: a fake proves nothing about what it must not do until a test shows that it records every parameter, refuses what it cannot answer, advances a job
# only with the fake clock, keeps two or more of everything that the code limits and does what each fault says. The matrix Describes follow.
# Every test writes only under $TestDrive; every Azure call goes through a mocked Invoke-ScanAzRest (a default Mock that throws stands behind each one); the clock is a fake one.

BeforeDiscovery {
    . (Join-Path $PSScriptRoot '..' '..' 'replication-restore' 'AsrTestSupport.ps1')
    # See AsrReplicationStart.Tests.ps1: this discard tells the discovery rule of tests/unit/meta that $null is no variable that only a run-phase block assigns.
    $null = $null

    $script:StatusFaultCase = @(
        @{ Status = 403; ErrorId = 'Asr.Forbidden' }
        @{ Status = 409; ErrorId = 'Asr.Conflict' }
        @{ Status = 429; ErrorId = 'Asr.Refused' }
        @{ Status = 500; ErrorId = 'Asr.NoResponse' }
        @{ Status = 503; ErrorId = 'Asr.NoResponse' }
        @{ Status = $null; ErrorId = 'Asr.NoResponse' }
        @{ Status = 'deadline'; ErrorId = 'Asr.NoResponse' }
    )
    $script:FinalStateCase = @(
        @{ Final = 'Succeeded'; State = 'Succeeded'; Description = 'Completed'; HasEnd = $true; HasMachine = $true }
        @{ Final = 'Suspended'; State = 'Suspended'; Description = 'WaitingForStopTestFailover'; HasEnd = $false; HasMachine = $true }
        @{ Final = 'Failed'; State = 'Failed'; Description = 'Failed'; HasEnd = $true; HasMachine = $false }
        @{ Final = 'Cancelled'; State = 'Cancelled'; Description = 'Cancelled'; HasEnd = $true; HasMachine = $false }
        @{ Final = 'Other'; State = 'Other'; Description = 'Other'; HasEnd = $false; HasMachine = $false }
    )
    $script:UnseenShowCase = @(
        @{ Show = 'unseen'; Name = 'nothing' }
        @{ Show = 'other-scenario'; Name = 'another scenario' }
        @{ Show = 'old-start'; Name = 'a start time that is older than the clock skew allows' }
    )
    $script:RefusalCase = @(
        @{ Status = 401; ErrorId = 'Asr.Forbidden' }
        @{ Status = 403; ErrorId = 'Asr.Forbidden' }
        @{ Status = 404; ErrorId = 'Asr.NotFound' }
        @{ Status = 409; ErrorId = 'Asr.Conflict' }
        @{ Status = 422; ErrorId = 'Asr.Refused' }
    )
    $script:UnconfirmedCase = @(
        @{ Name = 'a transport failure that the service never saw'; Status = $null; Effect = 'none'; Accepted = $false }
        @{ Name = 'a 503 before the service accepted the request'; Status = 503; Effect = 'none'; Accepted = $false }
        @{ Name = 'a deadline before the service accepted the request'; Status = 'deadline'; Effect = 'none'; Accepted = $false }
        @{ Name = 'a 500 after the service accepted the request'; Status = 500; Effect = 'accept'; Accepted = $true }
        @{ Name = 'a transport failure after the service accepted the request'; Status = $null; Effect = 'accept'; Accepted = $true }
        @{ Name = 'a deadline after the service accepted the request'; Status = 'deadline'; Effect = 'accept'; Accepted = $true }
    )
    $script:ShownCase = @(
        @{ Show = 'unseen'; Name = 'an item that never shows the scenario(this also stands for a start that fails after the service accepted it)'; Pending = $false }
        @{ Show = 'other-scenario'; Name = 'an item that shows another scenario'; Pending = $true }
        @{ Show = 'old-start'; Name = 'an item that shows a start that is older than the request'; Pending = $true }
    )
    $script:TargetGroupCase = @(
        @{ Name = 'the source CELL group'; Group = 'rg-cell-test'; Where = 'group'; Reason = 'source-group' }
        @{ Name = 'a protected group (the group of the source machine of the item)'; Group = 'rg-src-test'; Where = 'group'; Reason = 'protected-group' }
        @{ Name = 'a group that does not exist'; Group = 'rg-missing'; Where = 'none'; Reason = 'group-not-found' }
        @{ Name = 'a group of another subscription'; Group = 'rg-dr-test'; Where = 'subscription'; Reason = 'other-subscription' }
        @{ Name = 'a group outside the recovery region'; Group = 'rg-dr-west'; Where = 'west'; Reason = 'other-region' }
    )
}

BeforeAll {
    $script:RepoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..' '..' '..')).Path
    $script:ModuleNamesBefore = @(Get-Module -All | ForEach-Object { $_.Name })
    . (Join-Path $PSScriptRoot '..' '..' 'replication-restore' '_common.ps1')
    . (Join-Path $PSScriptRoot '..' '..' 'replication-restore' 'AsrTestSupport.ps1')
    . (Join-Path $PSScriptRoot '..' '..' 'replication-restore' 'fixtures' 'modules' 'asr-test-failover' 'Support.ps1')
    . (Join-Path $PSScriptRoot '..' '..' 'replication-restore' 'fixtures' 'matrix' 'failure' 'Support.ps1')
    . (Join-Path $PSScriptRoot '..' '..' 'stage-framework' 'fixtures' 'rbac' 'RbacTestSupport.ps1')
    $script:NoAzure = Enter-NoAzureGuard -Root $TestDrive
    $script:Lib = Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'lib'
    $script:ProviderPath = Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'stage-modules' 'restore' 'asr-test-failover.ps1'
    $script:HandlerPath = Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'stage-modules' 'restore' 'cleanup' 'asr-test-failover.ps1'
    foreach ($name in @('ScanEngine.Common', 'ForgeRunTag', 'ScanQuery', 'RestoreProvider', 'RestorePreflight', 'RestoreRole', 'StageModule.Common', 'AsrReplication', 'AsrCleanupGuard')) {
        Import-Module (Join-Path $script:Lib "$name.psm1") -ErrorAction Stop
    }
    Import-Module (Join-Path $PSScriptRoot '..' '..' 'replication-restore' 'AsrServiceFake.psm1') -ErrorAction Stop
    . $script:HandlerPath
    $script:Network = Get-AsrTestId -Kind 'network'
    $script:Subscription = Get-AsrTestId -Kind 'subscription'

    function Get-JobOf {
        param([Parameter(Mandatory)][pscustomobject]$Case, [Parameter(Mandatory)][string]$Name)
        Get-AsrJob -Context $Case.Context -JobId $Name -VaultId $Case.Vault
    }

    function Get-GroupResource {
        # What a Resource Graph read of a group finds, through the real reader and the real query text of the guard.
        param([Parameter(Mandatory)][pscustomobject]$Case, [string]$Group = 'rg-dr-test')
        @((Invoke-ScanAzGraph -Context $Case.Context -Query ("resources | where resourceGroup =~ '{0}' | project id, name, type, tags" -f $Group) -SubscriptionId $script:Subscription).Rows)
    }
}

AfterAll {
    Exit-NoAzureGuard -Saved $script:NoAzure
    Remove-ModuleLoadedSince -Before $script:ModuleNamesBefore -RepoRoot $script:RepoRoot
}

Describe 'the stateful fake service (AsrServiceFake)' {
    BeforeEach {
        $script:Case = New-MatrixCase
        Install-MatrixMock -Case $script:Case
    }

    AfterEach {
        # A call that no route answers is thrown, and a handler turns a throw into failed(handler-error): no test of this Describe may leave one behind that it did not mean.
        Assert-NoUnmeantUnanswered -Case $script:Case
    }

    Context 'what it records' {
        It 'declares every parameter of the real door in the body of its Mock, so that no bound parameter goes unseen' {
            $real = @((Get-Command -Name Invoke-ScanAzRest -Module ScanEngine.Common).Parameters.Keys | Where-Object { [System.Management.Automation.Cmdlet]::CommonParameters -cnotcontains $_ -and [System.Management.Automation.Cmdlet]::OptionalCommonParameters -cnotcontains $_ })
            [string[]]$declared = Get-AsrFakeDoorParameter
            [string[]]$real | Should -Not -BeNullOrEmpty
            ($declared | Sort-Object) -join ' ' | Should -BeExactly (($real | Sort-Object) -join ' ')
            $body = Get-AsrFakeRequestBody -Service $script:Case.Service
            [string[]]$inBody = @($body.Ast.ParamBlock.Parameters | ForEach-Object { $_.Name.VariablePath.UserPath })
            $inBody -join ' ' | Should -BeExactly ($declared -join ' ')
        }

        It 'records every parameter that a call binds, -Headers and -Resource and -UriParameter included, and the phase and the instant' {
            $null = Add-MatrixItem -Case $script:Case
            Set-AsrFakePhase -Service $script:Case.Service -Phase 'probe'
            $uri = '{0}{1}/replicationProtectedItems?api-version=2026-07-01' -f 'https://management.azure.com', $script:Case.Vault
            $null = & (Get-Module -Name AsrReplication) { param($Context, $Uri) Invoke-ScanAzRest -Context $Context -Uri $Uri -Method GET -Headers @{ 'If-Match' = 'etag' } -Resource 'https://example.test' -UriParameter @{ '$skipToken' = 'token' } } $script:Case.Context $uri
            $call = @(Get-AsrFakeCall -Service $script:Case.Service)[-1]
            $call.BoundKey | Should -Be @('Context', 'Headers', 'Method', 'Resource', 'Uri', 'UriParameter')
            $call.Headers['If-Match'] | Should -BeExactly 'etag'
            $call.Resource | Should -BeExactly 'https://example.test'
            $call.UriParameter['$skipToken'] | Should -BeExactly 'token'
            $call.Method | Should -BeExactly 'GET'
            $call.Path | Should -BeExactly ($script:Case.Vault + '/replicationProtectedItems')
            $call.Query | Should -BeExactly 'api-version=2026-07-01'
            $call.Phase | Should -BeExactly 'probe'
            $call.At | Should -Be $script:Case.Timeline.Now
        }

        It 'records a call of the client with its method, path, query and body, and no parameter that the client does not pass' {
            $item = Add-MatrixItem -Case $script:Case
            $null = Start-TestFailoverOf -Case $script:Case -ItemId $item
            $post = @(Get-AsrFakeCall -Service $script:Case.Service -Method POST)[0]
            $post.Path | Should -BeExactly ($item + '/testFailover')
            $post.Body.properties.networkId | Should -BeExactly $script:Network
            $post.BoundKey | Should -Be @('Body', 'Context', 'Method', 'Uri')
            @(Get-AsrFakeCall -Service $script:Case.Service | Where-Object { $null -ne $_.Headers -or $null -ne $_.Resource }) | Should -BeNullOrEmpty
            @(Get-AsrFakeCall -Service $script:Case.Service | Where-Object { $_.Extra.Count -gt 0 }) | Should -BeNullOrEmpty
        }

        It 'copies the cleanup refs and the lease files at each write and each job read and at no read of an item, and a later change does not reach the copy' {
            $item = Add-MatrixItem -Case $script:Case
            $ref = [pscustomobject]@{ kind = 'asr-test-failover'; resourceId = $item; createdByRunId = $script:Case.Context.RunId }
            $script:Case.Context.Restore.CleanupRefs = @($ref)
            $null = Write-AsrLease -Context $script:Case.Context -ItemId $item -StartRequestedUtc $script:Case.Timeline.Now -ExpiresUtc $script:Case.Timeline.Now.AddHours(1)
            $job = Start-TestFailoverOf -Case $script:Case -ItemId $item
            $null = Get-JobOf -Case $script:Case -Name $job
            Add-Member -InputObject $ref -NotePropertyName 'jobId' -NotePropertyValue $job
            $calls = @(Get-AsrFakeCall -Service $script:Case.Service)
            $get = @($calls | Where-Object { $_.Method -ceq 'GET' -and $_.Path -like '*/replicationProtectedItems/*' })
            $get.Count | Should -BeGreaterThan 0
            @($get | Where-Object { $_.Refs.Count -gt 0 -or $_.Leases.Count -gt 0 }) | Should -BeNullOrEmpty -Because 'an item read takes no snapshot'
            $post = @($calls | Where-Object { $_.Method -ceq 'POST' })[0]
            $post.Refs.Count | Should -Be 1
            $post.Refs[0].PSObject.Properties['jobId'] | Should -BeNullOrEmpty -Because 'the snapshot is a copy of the ref as it was at the POST'
            $post.Leases.Count | Should -Be 1
            $jobRead = @($calls | Where-Object { $_.Path -like '*/replicationJobs/*' })[0]
            $jobRead.Refs.Count | Should -Be 1
        }
    }

    Context 'what it refuses' {
        It 'throws for a call that no route answers, records it as unanswered and never returns an empty answer' {
            $null = Add-MatrixItem -Case $script:Case
            # Each element is in parentheses: the comma binds tighter than the plus, and two strings without them would be one.
            $script:Case.Meant.Add(('GET ' + $script:Case.Vault + '/replicationAppliances'))
            $script:Case.Meant.Add(('POST ' + $script:Case.Vault + '/replicationFabrics/f/replicationProtectionContainers/c/replicationProtectedItems/vm-app-01/plannedFailover'))
            $thrown = Get-Thrown { Get-AsrReplicationAppliance -Context $script:Case.Context -VaultId $script:Case.Vault }
            $thrown | Should -Not -BeNullOrEmpty
            $thrown.Exception | Should -BeOfType ([System.InvalidOperationException])
            $thrown.Exception.Message | Should -BeLike 'The fake service has no answer for GET*'
            $item = (Get-AsrFakeVaultId -Service $script:Case.Service) + '/replicationFabrics/f/replicationProtectionContainers/c/replicationProtectedItems/vm-app-01'
            $failover = Get-Thrown { & (Get-Module -Name AsrReplication) { param($Context, $Uri) Invoke-ScanAzRest -Context $Context -Uri $Uri -Method POST -Body @{ properties = @{} } } $script:Case.Context ('https://management.azure.com' + $item + '/plannedFailover?api-version=2026-07-01') }
            $failover.Exception.Message | Should -BeLike 'The fake service has no answer for POST*' -Because 'no route exists for a planned failover'
            @(Get-AsrFakeUnanswered -Service $script:Case.Service).Count | Should -Be 2
            @(Get-AsrFakeCall -Service $script:Case.Service | Where-Object { $_.Outcome -ceq 'unanswered' }).Count | Should -Be 2
        }

        It 'throws for a Resource Graph query text that it does not know' {
            $script:Case.Meant.Add('POST /providers/Microsoft.ResourceGraph/resources')
            $thrown = Get-Thrown { Invoke-ScanAzGraph -Context $script:Case.Context -Query 'resources | take 1' -SubscriptionId $script:Subscription }
            $thrown.Exception.Message | Should -BeLike '*no answer for this Resource Graph query text*'
        }

        It 'refuses a start whose body the service refuses, with a 400: no network, a recovery point of another item, another instance type' {
            $one = Add-MatrixItem -Case $script:Case
            $two = Add-MatrixItem -Case $script:Case -Name 'vm-app-02'
            $post = { param($Context, $Uri, $Body) $null = Invoke-ScanAzRest -Context $Context -Uri $Uri -Method POST -Body $Body }
            $module = Get-Module -Name AsrReplication
            $uri = 'https://management.azure.com' + $one + '/testFailover?api-version=2026-07-01'
            $good = { param($Point, $Type, $Network) @{ properties = @{ failoverDirection = 'PrimaryToRecovery'; networkType = 'VmNetworkAsInput'; networkId = $Network; providerSpecificDetails = @{ instanceType = $Type; recoveryPointId = $Point } } } }
            $noNetwork = & $good $null 'A2A' ''
            $otherItemPoint = & $good ($two + '/recoveryPoints/point-0003') 'A2A' $script:Network
            $otherType = & $good $null 'InMageRcm' $script:Network
            foreach ($body in @($noNetwork, $otherItemPoint, $otherType)) {
                $thrown = Get-Thrown { & $module $post $script:Case.Context $uri $body }
                $thrown.FullyQualifiedErrorId | Should -BeExactly 'ScanAzRestFailed'
                $thrown.Exception.StatusCode | Should -Be 400
            }
            (Get-ItemSummary -Case $script:Case -ItemId $one).AllowedOperations | Should -Be @('TestFailover') -Because 'a refused start changes nothing'
            @(Get-AsrFakeJob -Service $script:Case.Service) | Should -BeNullOrEmpty
        }

        It 'refuses a second start while the item is pending, a cleanup when nothing is pending and a request after the deadline of the context' {
            $item = Add-MatrixItem -Case $script:Case
            $null = Start-TestFailoverOf -Case $script:Case -ItemId $item
            (Get-Thrown { Start-TestFailoverOf -Case $script:Case -ItemId $item }).FullyQualifiedErrorId | Should -BeExactly 'Asr.Conflict'
            $other = Add-MatrixItem -Case $script:Case -Name 'vm-app-02'
            $cleanup = Get-Thrown { & (Get-Module -Name AsrReplication) { param($Context, $Uri) $null = Invoke-ScanAzRest -Context $Context -Uri $Uri -Method POST -Body @{ properties = @{ comments = 'x' } } } $script:Case.Context ('https://management.azure.com' + $other + '/testFailoverCleanup?api-version=2026-07-01') }
            $cleanup.Exception.StatusCode | Should -Be 400
            $script:Case.Context.DeadlineUtc = $script:Case.Timeline.Now.AddSeconds(-1)
            (Get-Thrown { Get-AsrReplicatedItem -Context $script:Case.Context -VaultId $script:Case.Vault -ItemId $other }).FullyQualifiedErrorId | Should -BeExactly 'Asr.NoResponse'
            @(Get-AsrFakeCall -Service $script:Case.Service)[-1].Outcome | Should -BeExactly 'deadline'
        }
    }

    Context 'the items and the recovery points' {
        It 'lists seven items (the bound of maxItems is six and one over it), answers each by its id without regard to letter case and a missing one with a 404' {
            $ids = @(1..7 | ForEach-Object { Add-MatrixItem -Case $script:Case -Name ('vm-app-0{0}' -f $_) })
            @(Get-AsrReplicatedItem -Context $script:Case.Context -VaultId $script:Case.Vault).Count | Should -Be 7
            (Get-AsrReplicatedItem -Context $script:Case.Context -VaultId $script:Case.Vault -ItemId $ids[3].ToUpperInvariant()).name | Should -BeExactly 'vm-app-04'
            $missing = ($ids[0] -replace 'vm-app-01\z', 'vm-gone')
            (Get-Thrown { Get-AsrReplicatedItem -Context $script:Case.Context -VaultId $script:Case.Vault -ItemId $missing }).FullyQualifiedErrorId | Should -BeExactly 'Asr.NotFound'
        }

        It 'gives each item its own recovery points, latest first, with ids that start with the id of the item' {
            $one = Add-MatrixItem -Case $script:Case
            $two = Add-MatrixItem -Case $script:Case -Name 'vm-app-02'
            foreach ($item in @($one, $two)) {
                $points = @(Get-AsrRecoveryPoint -Context $script:Case.Context -ItemId $item)
                $points.Count | Should -Be 3
                $points[0].Name | Should -BeExactly 'point-0003'
                foreach ($point in $points) { $point.Id | Should -BeLike ($item + '/recoveryPoints/*') }
            }
        }

        It 'holds the item with the details that were asked for: another recovery group and region, another source machine, a health, a protection state, no RPO and a test machine name' {
            $group = '/subscriptions/{0}/resourceGroups/rg-dr-other' -f $script:Subscription
            $item = Add-MatrixItem -Case $script:Case -Name 'vm-app-09' -Parameter @{ RecoveryGroupId = $group; RecoveryRegion = 'westeurope'; Health = 'Critical'; ProtectionState = 'Unprotected'; NoRpo = $true; TestMachineName = 'machine-9' }
            $summary = Get-ItemSummary -Case $script:Case -ItemId $item
            $summary.RecoveryResourceGroupId | Should -BeExactly $group
            $summary.RecoveryRegion | Should -BeExactly 'westeurope'
            $summary.ReplicationHealth | Should -BeExactly 'Critical'
            $summary.ProtectionState | Should -BeExactly 'Unprotected'
            $summary.RpoSeconds | Should -BeNullOrEmpty
            $summary.TestMachineName | Should -BeExactly 'machine-9'
            (Get-ItemSummary -Case $script:Case -ItemId (Add-MatrixItem -Case $script:Case -Name 'vm-app-10')).TestMachineName | Should -BeExactly 'vm-app-10-test'
        }
    }

    Context 'a start' {
        It 'makes the item pending: the cleanup is its only allowed operation, its scenario is the test failover with the full job id and the time of the request, and the job is the one that the client confirmed' {
            $item = Add-MatrixItem -Case $script:Case
            $job = Start-TestFailoverOf -Case $script:Case -ItemId $item
            $summary = Get-ItemSummary -Case $script:Case -ItemId $item
            $summary.AllowedOperations | Should -Be @('TestFailoverCleanup')
            $summary.CurrentScenarioName | Should -BeExactly 'TestFailover'
            $summary.CurrentJobName | Should -BeExactly $job
            $summary.TestFailoverState | Should -BeExactly 'WaitingForCompletion'
            $summary.CurrentScenarioStartUtc | Should -Be $script:Case.Timeline.Now
            (Test-AsrPendingJob -Item $summary -JobId $job).JobMatches | Should -BeTrue
            @(Get-AsrFakeJob -Service $script:Case.Service).Count | Should -Be 1
            (Get-JobOf -Case $script:Case -Name $job).ScenarioName | Should -BeExactly 'TestFailover'
        }

        It 'takes the latest point for a null recovery point and the point of the item that the request names, and names the point on the job' {
            $item = Add-MatrixItem -Case $script:Case
            $other = Add-MatrixItem -Case $script:Case -Name 'vm-app-02'
            $latest = Start-TestFailoverOf -Case $script:Case -ItemId $item
            $named = Start-TestFailoverOf -Case $script:Case -ItemId $other -Point ($other + '/recoveryPoints/point-0001')
            $script:Case.Timeline.Now = $script:Case.Timeline.Now.AddSeconds(300)
            (Get-JobOf -Case $script:Case -Name $latest).RecoveryPointId | Should -BeExactly ($item + '/recoveryPoints/point-0003')
            (Get-JobOf -Case $script:Case -Name $named).RecoveryPointId | Should -BeExactly ($other + '/recoveryPoints/point-0001')
        }

        It 'gives two items of one run two jobs of their own and two machines in two recovery groups' {
            $groupTwo = '/subscriptions/{0}/resourceGroups/rg-dr-two' -f $script:Subscription
            Add-AsrFakeGroup -Service $script:Case.Service -Name 'rg-dr-two' -Location 'eastus'
            $one = Add-MatrixItem -Case $script:Case
            $two = Add-MatrixItem -Case $script:Case -Name 'vm-app-02' -Parameter @{ RecoveryGroupId = $groupTwo }
            $jobOne = Start-TestFailoverOf -Case $script:Case -ItemId $one
            $jobTwo = Start-TestFailoverOf -Case $script:Case -ItemId $two
            $jobOne | Should -Not -BeExactly $jobTwo
            $script:Case.Timeline.Now = $script:Case.Timeline.Now.AddSeconds(240)
            @(Get-GroupResource -Case $script:Case -Group 'rg-dr-test' | Where-Object { $_.type -ceq 'microsoft.compute/virtualmachines' }).Count | Should -Be 1
            @(Get-GroupResource -Case $script:Case -Group 'rg-dr-two' | Where-Object { $_.type -ceq 'microsoft.compute/virtualmachines' }).Count | Should -Be 1
        }

        It 'accepts a start and answers 202 with no body when that is what the behaviour says' {
            $item = Add-MatrixItem -Case $script:Case
            Set-AsrFakeBehavior -Service $script:Case.Service -Name TestFailover -Setting @{ Answer = 202 }
            $answer = & (Get-Module -Name AsrReplication) { param($Context, $Uri) Invoke-ScanAzRest -Context $Context -Uri $Uri -Method POST -Body @{ properties = @{ failoverDirection = 'PrimaryToRecovery'; networkType = 'VmNetworkAsInput'; networkId = 'n'; providerSpecificDetails = @{ instanceType = 'A2A'; recoveryPointId = $null } } } } $script:Case.Context ('https://management.azure.com' + $item + '/testFailover?api-version=2026-07-01')
            $answer | Should -BeNullOrEmpty
            (Get-ItemSummary -Case $script:Case -ItemId $item).AllowedOperations | Should -Be @('TestFailoverCleanup')
        }

        It 'refuses a setting that the behaviour does not have' {
            { Set-AsrFakeBehavior -Service $script:Case.Service -Name TestFailover -Setting @{ Speed = 'fast' } } | Should -Throw -ExceptionType ([System.ArgumentException])
        }
    }

    Context 'the jobs and the fake clock' {
        It 'advances a job with the fake clock and with nothing else: reads, real time and the number of polls do not, the sleep that reaches the end does, at that second' {
            $item = Add-MatrixItem -Case $script:Case
            $job = Start-TestFailoverOf -Case $script:Case -ItemId $item
            $before = $script:Case.Timeline.Now
            foreach ($read in 1..10) { (Get-JobOf -Case $script:Case -Name $job).State | Should -BeExactly 'InProgress' }
            1..10 | ForEach-Object { $null = Get-AsrNow }
            Start-Sleep -Milliseconds 40
            $script:Case.Timeline.Now | Should -Be $before
            Start-AsrSleep -Seconds 239
            (Get-JobOf -Case $script:Case -Name $job).State | Should -BeExactly 'InProgress'
            Start-AsrSleep -Seconds 1
            (Get-JobOf -Case $script:Case -Name $job).State | Should -BeExactly 'Suspended'
            $script:Case.Timeline.Now | Should -Be $before.AddSeconds(240)
        }

        It 'puts a job in each final state with the members that the state has: <State>' -ForEach $script:FinalStateCase {
            $item = Add-MatrixItem -Case $script:Case
            Set-AsrFakeBehavior -Service $script:Case.Service -Name TestFailover -Setting @{ Final = $Final; DurationSeconds = 60 }
            $job = Start-TestFailoverOf -Case $script:Case -ItemId $item
            Start-AsrSleep -Seconds 60
            $body = Get-JobOf -Case $script:Case -Name $job
            $body.State | Should -BeExactly $State
            $body.StateDescription | Should -BeExactly $Description
            ($null -ne $body.EndUtc) | Should -Be $HasEnd
            if ($Final -ceq 'Failed') { @($body.Errors).Count | Should -BeGreaterThan 0 }
            if ($HasMachine) { $body.TestVmName | Should -BeExactly 'vm-app-01-test' } else { $body.TestVmName | Should -BeNullOrEmpty }
        }

        It 'never ends a job whose behaviour is never, however long the clock sleeps' {
            $item = Add-MatrixItem -Case $script:Case
            Set-AsrFakeBehavior -Service $script:Case.Service -Name TestFailover -Setting @{ Final = 'never' }
            $job = Start-TestFailoverOf -Case $script:Case -ItemId $item
            Start-AsrSleep -Seconds 86000
            (Get-JobOf -Case $script:Case -Name $job).State | Should -BeExactly 'InProgress'
        }

        It 'caps the fake time of one executor call: a sleep past the window throws and does not advance the clock, and outside a window there is no cap' {
            $timeline = $script:Case.Timeline
            $start = $timeline.Now
            Enter-AsrFakeWindow -Timeline $timeline -Seconds 100
            Start-AsrSleep -Seconds 60
            $thrown = Get-Thrown { Start-AsrSleep -Seconds 60 }
            $thrown.Exception.Message | Should -BeLike '*cap of one executor call (100 s)*'
            $timeline.Now | Should -Be $start.AddSeconds(60)
            Exit-AsrFakeWindow -Timeline $timeline | Should -Be 60
            Start-AsrSleep -Seconds 5000
            $timeline.Now | Should -Be $start.AddSeconds(5060)
            @($timeline.Windows).Count | Should -Be 1
        }

        It 'cancels the caller once, in the sleep that would reach the instant it was told, and then waits as before' {
            $timeline = $script:Case.Timeline
            $start = $timeline.Now
            Set-AsrFakeCancel -Timeline $timeline -After 100
            Start-AsrSleep -Seconds 60
            $thrown = Get-Thrown { Start-AsrSleep -Seconds 40 }
            $thrown.Exception | Should -BeOfType ([System.OperationCanceledException])
            $timeline.Now | Should -Be $start.AddSeconds(60) -Because 'the sleep that cancels does not advance the clock'
            Start-AsrSleep -Seconds 40
            $timeline.Now | Should -Be $start.AddSeconds(100)
        }

        It 'throws when the clock is read or slept on too often, so that a loop that never ends cannot hang a run' {
            $small = New-AsrFakeTimeline -MaxReads 3 -MaxSleeps 2
            $now = Get-AsrFakeNowBody -Timeline $small
            $sleep = Get-AsrFakeSleepBody -Timeline $small
            1..3 | ForEach-Object { $null = & $now }
            { & $now } | Should -Throw '*read too often*'
            & $sleep 1
            & $sleep 1
            { & $sleep 1 } | Should -Throw '*slept too often*'
        }
    }

    Context 'the hand-over, the tags and the Resource Graph' {
        It 'creates the machine, its network interface and its disk in the recovery group at the hand-over and not before, and a read of the group finds them' {
            $item = Add-MatrixItem -Case $script:Case
            $null = Start-TestFailoverOf -Case $script:Case -ItemId $item
            @(Get-GroupResource -Case $script:Case) | Should -BeNullOrEmpty
            Start-AsrSleep -Seconds 240
            $rows = @(Get-GroupResource -Case $script:Case)
            $rows.Count | Should -Be 3
            ($rows | ForEach-Object { $_.type } | Sort-Object) | Should -Be @('microsoft.compute/disks', 'microsoft.compute/virtualmachines', 'microsoft.network/networkinterfaces')
            @($rows | Where-Object { $_.type -ceq 'microsoft.compute/virtualmachines' })[0].id | Should -BeExactly ((Get-AsrTestId -Kind 'recovery-group') + '/providers/Microsoft.Compute/virtualMachines/vm-app-01-test')
            @($rows | Where-Object { $null -ne $_.tags }) | Should -BeNullOrEmpty
        }

        It 'creates no machine for a job that failed, and none when the behaviour says so' {
            $item = Add-MatrixItem -Case $script:Case
            Set-AsrFakeBehavior -Service $script:Case.Service -Name TestFailover -Setting @{ Final = 'Failed' }
            $null = Start-TestFailoverOf -Case $script:Case -ItemId $item
            Start-AsrSleep -Seconds 240
            @(Get-GroupResource -Case $script:Case) | Should -BeNullOrEmpty
            (Get-ItemSummary -Case $script:Case -ItemId $item).AllowedOperations | Should -Be @('TestFailoverCleanup') -Because 'a failed test failover still waits for its cleanup unless the behaviour says that it does not'
        }

        It 'merges the tags of a tags merge onto the machine and keeps the tags that were there, through the real Set-AsrRunTags' {
            $item = Add-MatrixItem -Case $script:Case
            $null = Start-TestFailoverOf -Case $script:Case -ItemId $item
            Start-AsrSleep -Seconds 240
            $machine = @(Get-AsrFakeResource -Service $script:Case.Service -Type 'Microsoft.Compute/virtualMachines')[0]
            $machine.Tag['owner'] = 'someone-else'
            $tags = Set-AsrRunTags -Context $script:Case.Context -ResourceId $machine.Id -RunId $script:Case.Context.RunId -ExpiresUtc $script:Case.Timeline.Now.AddHours(2)
            $row = @(Get-GroupResource -Case $script:Case | Where-Object { $_.type -ceq 'microsoft.compute/virtualmachines' })[0]
            foreach ($key in $tags.Keys) {
                # The expiry is a date to ConvertFrom-Json, as the guard knows: a UTC date with no fraction of a second is the text that was merged.
                $actual = $row.tags.$key
                if ($actual -is [datetime]) { $actual = $actual.ToUniversalTime().ToString("yyyy-MM-dd'T'HH:mm:ss'Z'", [cultureinfo]::InvariantCulture) }
                $actual | Should -BeExactly $tags[$key]
            }
            $row.tags.owner | Should -BeExactly 'someone-else'
            @(Get-GroupResource -Case $script:Case | Where-Object { $_.type -cne 'microsoft.compute/virtualmachines' -and $null -ne $_.tags }) | Should -BeNullOrEmpty -Because 'only the machine is tagged'
            $patch = @(Get-AsrFakeCall -Service $script:Case.Service -Method PATCH)
            $patch.Count | Should -Be 1
            $patch[0].Body.operation | Should -BeExactly 'Merge'
        }

        It 'answers a tags merge for a resource that is not there with a 404, and refuses another operation than Merge' {
            $item = Add-MatrixItem -Case $script:Case
            $ghost = (Get-AsrTestId -Kind 'recovery-group') + '/providers/Microsoft.Compute/virtualMachines/ghost'
            (Get-Thrown { Set-AsrRunTags -Context $script:Case.Context -ResourceId $ghost -RunId $script:Case.Context.RunId -ExpiresUtc $script:Case.Timeline.Now.AddHours(1) }).FullyQualifiedErrorId | Should -BeExactly 'Asr.NotFound'
            $null = Start-TestFailoverOf -Case $script:Case -ItemId $item
            Start-AsrSleep -Seconds 240
            $machine = @(Get-AsrFakeResource -Service $script:Case.Service -Type 'Microsoft.Compute/virtualMachines')[0]
            $replace = Get-Thrown { & (Get-Module -Name AsrReplication) { param($Context, $Uri) $null = Invoke-ScanAzRest -Context $Context -Uri $Uri -Method PATCH -Body @{ operation = 'Replace'; properties = @{ tags = @{ a = 'b' } } } } $script:Case.Context ('https://management.azure.com' + $machine.Id + '/providers/Microsoft.Resources/tags/default?api-version=2021-04-01') }
            $replace.Exception.StatusCode | Should -Be 400
        }

        It 'finds a resource group by name in its own subscription and by no other, a network by id, and answers an empty list for what is not there' {
            Add-AsrFakeGroup -Service $script:Case.Service -Name 'rg-elsewhere' -Location 'westus' -Subscription '00000000-0000-0000-0000-000000000002'
            Add-AsrFakeNetwork -Service $script:Case.Service -Id $script:Network -Location 'eastus'
            $ask = { param($Query, $Subscription) @((Invoke-ScanAzGraph -Context $script:Case.Context -Query $Query -SubscriptionId $Subscription).Rows) }
            $group = "resourcecontainers | where type =~ 'microsoft.resources/subscriptions/resourcegroups' | where name =~ '{0}' | project name, location"
            @(& $ask ($group -f 'RG-DR-TEST') $script:Subscription)[0].location | Should -BeExactly 'eastus'
            @(& $ask ($group -f 'rg-elsewhere') $script:Subscription) | Should -BeNullOrEmpty
            @(& $ask ($group -f 'rg-elsewhere') '00000000-0000-0000-0000-000000000002')[0].location | Should -BeExactly 'westus'
            @(& $ask ($group -f 'rg-nowhere') $script:Subscription) | Should -BeNullOrEmpty
            $network = "resources | where type =~ 'microsoft.network/virtualnetworks' | where id =~ '{0}' | project id, location"
            @(& $ask ($network -f $script:Network) $script:Subscription)[0].location | Should -BeExactly 'eastus'
            @(& $ask ($network -f ($script:Network + '-2')) $script:Subscription) | Should -BeNullOrEmpty
        }
    }

    Context 'a cleanup' {
        It 'is refused with a 409 while the job of the pending test failover runs, and accepted when it has ended' {
            $item = Add-MatrixItem -Case $script:Case
            $null = Start-TestFailoverOf -Case $script:Case -ItemId $item
            (Get-Thrown { Start-AsrTestFailoverCleanup -Context $script:Case.Context -ItemId $item -RunId $script:Case.Context.RunId }).FullyQualifiedErrorId | Should -BeExactly 'Asr.Conflict'
            Start-AsrSleep -Seconds 240
            $job = Start-AsrTestFailoverCleanup -Context $script:Case.Context -ItemId $item -RunId $script:Case.Context.RunId
            $job | Should -Not -BeExactly 'already-clean'
            (Get-ItemSummary -Case $script:Case -ItemId $item).CurrentScenarioName | Should -BeExactly 'TestFailoverCleanup'
        }

        It 'sends nothing and answers already-clean for an item that waits for no cleanup' {
            $item = Add-MatrixItem -Case $script:Case
            Start-AsrTestFailoverCleanup -Context $script:Case.Context -ItemId $item -RunId $script:Case.Context.RunId | Should -BeExactly 'already-clean'
            @(Get-AsrFakeCall -Service $script:Case.Service -Method POST) | Should -BeNullOrEmpty
        }

        It 'that completes clears the item, the machine, its network interface and its disk when its job ends and not before' {
            $item = Add-MatrixItem -Case $script:Case
            $null = Start-TestFailoverOf -Case $script:Case -ItemId $item
            Start-AsrSleep -Seconds 240
            $cleanup = Start-AsrTestFailoverCleanup -Context $script:Case.Context -ItemId $item -RunId $script:Case.Context.RunId
            Start-AsrSleep -Seconds 179
            (Get-JobOf -Case $script:Case -Name $cleanup).State | Should -BeExactly 'InProgress'
            (Get-ItemSummary -Case $script:Case -ItemId $item).AllowedOperations | Should -Be @('TestFailoverCleanup')
            @(Get-GroupResource -Case $script:Case).Count | Should -Be 3
            Start-AsrSleep -Seconds 1
            (Get-JobOf -Case $script:Case -Name $cleanup).State | Should -BeExactly 'Succeeded'
            $after = Get-ItemSummary -Case $script:Case -ItemId $item
            $after.AllowedOperations | Should -Be @('TestFailover')
            $after.TestFailoverState | Should -BeExactly 'MarkedForDeletion'
            $after.CurrentJobName | Should -BeNullOrEmpty
            @(Get-GroupResource -Case $script:Case) | Should -BeNullOrEmpty
            (Test-AsrPendingJob -Item $after -JobId $cleanup).Pending | Should -BeFalse
        }

        It 'that is accepted and ignored ends its job Succeeded and leaves the item listing the test failover again with the original job, and the machine' {
            $item = Add-MatrixItem -Case $script:Case
            $original = Start-TestFailoverOf -Case $script:Case -ItemId $item
            Start-AsrSleep -Seconds 240
            Set-AsrFakeBehavior -Service $script:Case.Service -Name Cleanup -Setting @{ Mode = 'ignored' }
            $cleanup = Start-AsrTestFailoverCleanup -Context $script:Case.Context -ItemId $item -RunId $script:Case.Context.RunId
            Start-AsrSleep -Seconds 180
            (Get-JobOf -Case $script:Case -Name $cleanup).State | Should -BeExactly 'Succeeded'
            $after = Get-ItemSummary -Case $script:Case -ItemId $item
            $after.AllowedOperations | Should -Be @('TestFailoverCleanup')
            $after.CurrentJobName | Should -BeExactly $original
            @(Get-GroupResource -Case $script:Case).Count | Should -Be 3
        }

        It 'that fails ends its job Failed and puts the item back as the behaviour says: with the original job, with the cleanup job, or listing the cleanup and naming no job' {
            $item = Add-MatrixItem -Case $script:Case
            $original = Start-TestFailoverOf -Case $script:Case -ItemId $item
            Start-AsrSleep -Seconds 240
            Set-AsrFakeBehavior -Service $script:Case.Service -Name Cleanup -Setting @{ Mode = 'fails' }
            $cleanup = Start-AsrTestFailoverCleanup -Context $script:Case.Context -ItemId $item -RunId $script:Case.Context.RunId
            $failed = Get-Thrown { Wait-AsrJob -Context $script:Case.Context -JobId $cleanup -VaultId $script:Case.Vault -TimeoutMinutes 5 -PollSeconds 10 }
            $failed.FullyQualifiedErrorId | Should -BeExactly 'Asr.JobFailed'
            (Get-ItemSummary -Case $script:Case -ItemId $item).CurrentJobName | Should -BeExactly $original
            Set-AsrFakeBehavior -Service $script:Case.Service -Name Cleanup -Setting @{ ItemAfterFail = 'no-job' }
            $second = Start-AsrTestFailoverCleanup -Context $script:Case.Context -ItemId $item -RunId $script:Case.Context.RunId
            Start-AsrSleep -Seconds 180
            $noJob = Get-ItemSummary -Case $script:Case -ItemId $item
            $noJob.AllowedOperations | Should -Be @('TestFailoverCleanup')
            $noJob.CurrentJobName | Should -BeNullOrEmpty -Because 'the item lists the cleanup and names no job: Test-AsrPendingJob reads it as not pending'
            (Test-AsrPendingJob -Item $noJob -JobId $original).Pending | Should -BeFalse
            $second | Should -Not -BeNullOrEmpty
        }

        It 'whose job never ends stays in progress, and the item names the cleanup job' {
            $item = Add-MatrixItem -Case $script:Case
            $null = Start-TestFailoverOf -Case $script:Case -ItemId $item
            Start-AsrSleep -Seconds 240
            Set-AsrFakeBehavior -Service $script:Case.Service -Name Cleanup -Setting @{ Mode = 'never-ends' }
            $cleanup = Start-AsrTestFailoverCleanup -Context $script:Case.Context -ItemId $item -RunId $script:Case.Context.RunId
            Start-AsrSleep -Seconds 80000
            (Get-JobOf -Case $script:Case -Name $cleanup).State | Should -BeExactly 'InProgress'
            (Get-ItemSummary -Case $script:Case -ItemId $item).CurrentJobName | Should -BeExactly $cleanup
        }

        It 'that shows the item as cleaned at once (the Learn sample) is never confirmed by the client: Asr.JobUnconfirmed after the confirmation time, and the machine goes when the job ends' {
            $item = Add-MatrixItem -Case $script:Case
            $null = Start-TestFailoverOf -Case $script:Case -ItemId $item
            Start-AsrSleep -Seconds 240
            Set-AsrFakeBehavior -Service $script:Case.Service -Name Cleanup -Setting @{ ItemShows = 'none' }
            $started = $script:Case.Timeline.Now
            $thrown = Get-Thrown { Start-AsrTestFailoverCleanup -Context $script:Case.Context -ItemId $item -RunId $script:Case.Context.RunId }
            $thrown.FullyQualifiedErrorId | Should -BeExactly 'Asr.JobUnconfirmed'
            ($script:Case.Timeline.Now - $started).TotalSeconds | Should -BeGreaterOrEqual ([int](Get-AsrModuleConstant -Name AsrStartConfirmSeconds))
            (Get-ItemSummary -Case $script:Case -ItemId $item).TestFailoverState | Should -BeExactly 'MarkedForDeletion'
            @(Get-GroupResource -Case $script:Case) | Should -BeNullOrEmpty -Because 'the cleanup job ended while the client waited'
        }
    }

    Context 'a migration item' {
        It 'lists only TestMigrateCleanup while its test migration is pending, starts with the agentless body and a recovery point of the item, and is cleared by its cleanup' {
            $item = Add-MatrixItem -Case $script:Case -Name 'vm-mig-01' -Parameter @{ Template = 'migration' }
            $idle = Get-AsrMigrationItem -Context $script:Case.Context -VaultId $script:Case.Vault -ItemId $item
            $idle.AllowedOperations | Should -Contain 'TestMigrate'
            $point = @(Get-AsrMigrationRecoveryPoint -Context $script:Case.Context -ItemId $item)[0]
            $point.Id | Should -BeLike ($item + '/migrationRecoveryPoints/*')
            $job = Start-AsrTestMigrate -Context $script:Case.Context -ItemId $item -NetworkId $script:Network -RecoveryPointId $point.Id -Kind 'vmware-cbt'
            $pending = Get-AsrMigrationItem -Context $script:Case.Context -VaultId $script:Case.Vault -ItemId $item
            $pending.AllowedOperations | Should -Be @('TestMigrateCleanup')
            $pending.CurrentScenarioName | Should -BeExactly 'TestMigrate'
            $pending.CurrentJobName | Should -BeExactly $job
            # Test-AsrPendingJob reads a summary through TestFailoverState, which a migration summary does not have (both migration files give it a pending item of their own): the proof is checked on the members.
            $pending.CurrentScenarioName | Should -BeExactly 'TestMigrate'
            Start-AsrSleep -Seconds 240
            $cleanup = Start-AsrTestMigrateCleanup -Context $script:Case.Context -ItemId $item -RunId $script:Case.Context.RunId
            Start-AsrSleep -Seconds 180
            (Get-JobOf -Case $script:Case -Name $cleanup).State | Should -BeExactly 'Succeeded'
            $after = Get-AsrMigrationItem -Context $script:Case.Context -VaultId $script:Case.Vault -ItemId $item
            $after.AllowedOperations | Should -Contain 'TestMigrate'
            $after.CurrentJobName | Should -BeNullOrEmpty
        }

        It 'refuses a migration action on a replicated item and a failover action on a migration item with a 404' {
            $migration = Add-MatrixItem -Case $script:Case -Name 'vm-mig-01' -Parameter @{ Template = 'migration' }
            $protected = Add-MatrixItem -Case $script:Case
            $module = Get-Module -Name AsrReplication
            $send = { param($Context, $Uri) $null = Invoke-ScanAzRest -Context $Context -Uri $Uri -Method POST -Body @{ properties = @{ comments = 'x' } } }
            (Get-Thrown { & $module $send $script:Case.Context ('https://management.azure.com' + $protected + '/testMigrateCleanup?api-version=2026-07-01') }).Exception.StatusCode | Should -Be 404
            (Get-Thrown { & $module $send $script:Case.Context ('https://management.azure.com' + $migration + '/testFailoverCleanup?api-version=2026-07-01') }).Exception.StatusCode | Should -Be 404
        }
    }

    Context 'the faults' {
        It 'raises the typed error of the client for a fault of <Status> before the service accepted a start, and the item stays idle' -ForEach $script:StatusFaultCase {
            $item = Add-MatrixItem -Case $script:Case
            $null = Add-AsrFakeFault -Service $script:Case.Service -Method POST -Pattern '/testFailover\z' -Status $Status
            (Get-Thrown { Start-TestFailoverOf -Case $script:Case -ItemId $item }).FullyQualifiedErrorId | Should -BeExactly $ErrorId
            (Get-ItemSummary -Case $script:Case -ItemId $item).AllowedOperations | Should -Be @('TestFailover')
            @(Get-AsrFakeJob -Service $script:Case.Service) | Should -BeNullOrEmpty
        }

        It 'raises the same error AFTER the service accepted a start when the effect says accept: the item is pending and no job of the run is known' {
            $item = Add-MatrixItem -Case $script:Case
            $null = Add-AsrFakeFault -Service $script:Case.Service -Method POST -Pattern '/testFailover\z' -Status 503 -Effect accept
            (Get-Thrown { Start-TestFailoverOf -Case $script:Case -ItemId $item }).FullyQualifiedErrorId | Should -BeExactly 'Asr.NoResponse'
            $summary = Get-ItemSummary -Case $script:Case -ItemId $item
            $summary.AllowedOperations | Should -Be @('TestFailoverCleanup')
            @(Get-AsrFakeJob -Service $script:Case.Service).Count | Should -Be 1
            (@(Get-AsrFakeJob -Service $script:Case.Service)[0]).Owner | Should -BeExactly 'run'
        }

        It 'lets another operator start a test failover while ours gets no answer, when the effect says foreign: the item is pending with a job that is not ours and a machine with no tags' {
            $item = Add-MatrixItem -Case $script:Case
            $null = Add-AsrFakeFault -Service $script:Case.Service -Method POST -Pattern '/testFailover\z' -Status $null -Effect foreign
            (Get-Thrown { Start-TestFailoverOf -Case $script:Case -ItemId $item }).FullyQualifiedErrorId | Should -BeExactly 'Asr.NoResponse'
            $job = @(Get-AsrFakeJob -Service $script:Case.Service)
            $job.Count | Should -Be 1
            $job[0].Owner | Should -BeExactly 'foreign'
            $summary = Get-ItemSummary -Case $script:Case -ItemId $item
            $summary.CurrentJobName | Should -BeExactly $job[0].Name
            @(Get-GroupResource -Case $script:Case).Count | Should -Be 3
            @(Get-GroupResource -Case $script:Case | Where-Object { $null -ne $_.tags }) | Should -BeNullOrEmpty
        }

        It 'lets the first calls through and fails the next ones: -Skip and -Times' {
            $item = Add-MatrixItem -Case $script:Case
            $fault = Add-AsrFakeFault -Service $script:Case.Service -Method GET -Pattern '/replicationProtectedItems/vm-app-01\z' -Status 500 -Skip 1 -Times 2
            $read = { Get-AsrReplicatedItem -Context $script:Case.Context -VaultId $script:Case.Vault -ItemId $item }
            { & $read } | Should -Not -Throw
            (Get-Thrown $read).FullyQualifiedErrorId | Should -BeExactly 'Asr.NoResponse'
            (Get-Thrown $read).FullyQualifiedErrorId | Should -BeExactly 'Asr.NoResponse'
            { & $read } | Should -Not -Throw
            $fault.Hits | Should -Be 4
        }

        It 'refuses a fault with a status that is neither a number, nothing nor the word deadline' {
            { Add-AsrFakeFault -Service $script:Case.Service -Method POST -Pattern 'x' -Status 'slow' } | Should -Throw -ExceptionType ([System.ArgumentException])
        }

        It 'keeps a fault that does not match the path away from the other calls, and a tags merge that fails raises its status for the merge only' {
            $item = Add-MatrixItem -Case $script:Case
            $null = Add-AsrFakeFault -Service $script:Case.Service -Method PATCH -Pattern '/providers/Microsoft\.Resources/tags/default\z' -Status 403
            $null = Start-TestFailoverOf -Case $script:Case -ItemId $item
            Start-AsrSleep -Seconds 240
            $machine = @(Get-AsrFakeResource -Service $script:Case.Service -Type 'Microsoft.Compute/virtualMachines')[0]
            (Get-Thrown { Set-AsrRunTags -Context $script:Case.Context -ResourceId $machine.Id -RunId $script:Case.Context.RunId -ExpiresUtc $script:Case.Timeline.Now.AddHours(1) }).FullyQualifiedErrorId | Should -BeExactly 'Asr.Forbidden'
            { Get-ItemSummary -Case $script:Case -ItemId $item } | Should -Not -Throw
        }
    }

    Context 'a foreign test failover and what the behaviour of a start can show' {
        It 'puts a foreign test failover on an item: pending, a job of the foreign owner, an untagged machine, or tagged ones when it is asked for them' {
            $item = Add-MatrixItem -Case $script:Case
            $job = Add-AsrFakeForeignTestFailover -Service $script:Case.Service -ItemId $item -Tag @{ team = 'other' }
            (Get-ItemSummary -Case $script:Case -ItemId $item).CurrentJobName | Should -BeExactly $job
            @(Get-AsrFakeJob -Service $script:Case.Service)[0].Owner | Should -BeExactly 'foreign'
            $machine = @(Get-GroupResource -Case $script:Case | Where-Object { $_.type -ceq 'microsoft.compute/virtualmachines' })[0]
            $machine.tags.team | Should -BeExactly 'other'
            (Get-Thrown { Start-TestFailoverOf -Case $script:Case -ItemId $item }).FullyQualifiedErrorId | Should -BeExactly 'Asr.Conflict'
        }

        It 'plants the current scenario of an item, the word None included: the pending overlay lists only the cleanup and the client reads None as no job; the idle overlay lists the test failover' {
            $item = Add-MatrixItem -Case $script:Case
            Set-AsrFakeCurrentJob -Service $script:Case.Service -ItemId $item -Scenario TestFailover -JobName None -Pending
            $summary = Get-ItemSummary -Case $script:Case -ItemId $item
            $summary.AllowedOperations | Should -Be @('TestFailoverCleanup')
            $summary.CurrentScenarioName | Should -BeExactly 'TestFailover'
            $summary.CurrentJobName | Should -BeExactly '' -Because 'the client reads the word None as no job'
            (Get-AsrFakeItemBody -Service $script:Case.Service -ItemId $item).properties.currentScenario.jobId | Should -BeLike '*/replicationJobs/None'
            Set-AsrFakeCurrentJob -Service $script:Case.Service -ItemId $item -Scenario None -JobName ''
            (Get-ItemSummary -Case $script:Case -ItemId $item).AllowedOperations | Should -Be @('TestFailover')
            (Get-Thrown { Set-AsrFakeCurrentJob -Service $script:Case.Service -ItemId ($item + '-x') -Scenario None -JobName '' }).Exception | Should -BeOfType ([System.ArgumentException])
        }

        It 'shows <Name> on the item for ItemShows <Show>, and the client confirms none of them: Asr.JobUnconfirmed after the confirmation time' -ForEach $script:UnseenShowCase {
            $item = Add-MatrixItem -Case $script:Case
            Set-AsrFakeBehavior -Service $script:Case.Service -Name TestFailover -Setting @{ ItemShows = $Show }
            $thrown = Get-Thrown { Start-TestFailoverOf -Case $script:Case -ItemId $item }
            $thrown.FullyQualifiedErrorId | Should -BeExactly 'Asr.JobUnconfirmed'
            $script:Case.Timeline.Now | Should -BeGreaterOrEqual $script:Case.Timeline.Start.AddSeconds([int](Get-AsrModuleConstant -Name AsrStartConfirmSeconds))
        }
    }
}

Describe 'the failure matrix: the real provider, the real cleanup executor and the real handler over the stateful fake service' {
    BeforeEach {
        $script:Case = New-MatrixCase
        Install-MatrixMock -Case $script:Case
        Install-MatrixSpy -Case $script:Case
    }

    AfterEach {
        Assert-NoUnmeantUnanswered -Case $script:Case
    }

    Context 'success' {
        It 'makes no executor call, hands back the ref with the job name and a machine in the recovery group, and leaves a test failover that its lease proves to be the run''s' {
            $item = Add-MatrixItem -Case $script:Case
            $run = Invoke-MatrixProvider -Case $script:Case -ProviderPath $script:ProviderPath
            $run.Error | Should -BeNullOrEmpty
            $result = $run.Result
            $result.PSObject.Properties['failure'] | Should -BeNullOrEmpty
            @(Get-MatrixExecutorCall -Case $script:Case) | Should -BeNullOrEmpty -Because 'a completed call keeps its refs: the end-of-drill step removes them'
            @($result.cleanupRefs).Count | Should -Be 1
            $job = @(Get-AsrFakeJob -Service $script:Case.Service -Scenario TestFailover)[0]
            $ref = Get-MatrixRefOf -Ref $result.cleanupRefs -ItemId $item
            $ref.kind | Should -BeExactly 'asr-test-failover'
            $ref.jobId | Should -BeExactly $job.Name
            $ref.createdByRunId | Should -BeExactly $script:Case.Context.RunId
            @($result.restoredRefs).Count | Should -Be 1
            $result.restoredRefs[0].resourceId | Should -BeExactly ('/subscriptions/{0}/resourceGroups/rg-dr-test/providers/Microsoft.Compute/virtualMachines/vm-app-01-test' -f $script:Subscription)
            $check = @($result.preflight.checks | Where-Object { $_.id -ceq 'target-group' })[0]
            $check.state | Should -BeExactly 'pass'
            $check.reason | Should -BeExactly 'recovery group rg-dr-test'
            $left = @(Get-AsrTestFailoverLeftover -Context $script:Case.Context -VaultId $script:Case.Vault)
            $left.Count | Should -Be 1
            $left[0].Attribution | Should -BeExactly 'owned'
            $left[0].Basis | Should -BeExactly 'lease'
            $left[0].RunId | Should -BeExactly $script:Case.Context.RunId
            $left[0].JobName | Should -BeExactly $job.Name
            $left[0].ResourceIds | Should -Be @($result.restoredRefs[0].resourceId)
        }

        It 'leaves a test failover that the tags of its machine prove to be the run''s when the lease is gone' {
            $null = Add-MatrixItem -Case $script:Case
            $run = Invoke-MatrixProvider -Case $script:Case -ProviderPath $script:ProviderPath
            $run.Error | Should -BeNullOrEmpty
            Get-ChildItem -LiteralPath $script:Case.Context.ArtifactsDir -Filter 'asr-lease-*.json' -File | Remove-Item
            $left = @(Get-AsrTestFailoverLeftover -Context $script:Case.Context -VaultId $script:Case.Vault)
            $left.Count | Should -Be 1
            $left[0].Attribution | Should -BeExactly 'owned'
            $left[0].Basis | Should -BeExactly 'tags'
            $left[0].RunId | Should -BeExactly $script:Case.Context.RunId
        }

        It 'is removed by the end-of-drill call of the driver with the default budget, a second call reports it skipped, and nothing is left' {
            $null = Add-MatrixItem -Case $script:Case
            $run = Invoke-MatrixProvider -Case $script:Case -ProviderPath $script:ProviderPath
            $first = Invoke-MatrixDrillStep -Case $script:Case -Ref $run.Result.cleanupRefs
            @($first.removed).Count | Should -Be 1
            $first.removed[0].reason | Should -BeExactly 'cleaned'
            @($first.failed) | Should -BeNullOrEmpty
            @($first.skipped) | Should -BeNullOrEmpty
            $call = @(Get-MatrixExecutorCall -Case $script:Case)
            $call.Count | Should -Be 1
            $call[0].Site | Should -BeExactly 'script'
            $call[0].Bound | Should -Not -Contain 'BudgetSeconds' -Because 'the driver makes the call with the default budget of the executor'
            @(Get-AsrFakeResource -Service $script:Case.Service) | Should -BeNullOrEmpty
            { Assert-AsrNoLeftover -Context $script:Case.Context -VaultId $script:Case.Vault -RunId $script:Case.Context.RunId } | Should -Not -Throw
            $second = Invoke-MatrixDrillStep -Case $script:Case -Ref $run.Result.cleanupRefs
            @($second.skipped).Count | Should -Be 1
            $second.skipped[0].reason | Should -BeExactly 'no-pending-test-failover'
            @($second.removed) | Should -BeNullOrEmpty
            @(Get-MatrixCleanupCall -Case $script:Case).Count | Should -Be 1 -Because 'the second call sent nothing'
        }

        It 'is only previewed by the reconciler under -WhatIf: the executor gets -WhatIf, lists the item as wouldRemove, sends no cleanup and leaves the item, and the real call that follows removes it' {
            $null = Add-MatrixItem -Case $script:Case
            $null = Invoke-MatrixProvider -Case $script:Case -ProviderPath $script:ProviderPath
            $left = @(Get-AsrTestFailoverLeftover -Context $script:Case.Context -VaultId $script:Case.Vault)[0]
            Set-AsrFakePhase -Service $script:Case.Service -Phase 'reconcile'
            $preview = Invoke-AsrOrphanReconcile -Context $script:Case.Context -VaultId $script:Case.Vault -Now $left.ExpiresUtc -WhatIf
            @($preview.wouldRemove).Count | Should -Be 1
            @($preview.removed) | Should -BeNullOrEmpty
            $call = @(Get-MatrixExecutorCall -Case $script:Case -Site AsrCleanupGuard)
            $call.Count | Should -Be 1
            $call[0].Bound | Should -Contain 'WhatIf' -Because 'a preview reaches the executor as one'
            @(Get-MatrixCleanupCall -Case $script:Case) | Should -BeNullOrEmpty -Because 'a preview sends nothing'
            @(Get-AsrTestFailoverLeftover -Context $script:Case.Context -VaultId $script:Case.Vault).Count | Should -Be 1
            $real = Invoke-AsrOrphanReconcile -Context $script:Case.Context -VaultId $script:Case.Vault -Now $left.ExpiresUtc
            @($real.removed).Count | Should -Be 1
            @($real.wouldRemove) | Should -BeNullOrEmpty
            @(Get-MatrixCleanupCall -Case $script:Case).Count | Should -Be 1
            { Assert-AsrNoLeftover -Context $script:Case.Context -VaultId $script:Case.Vault -RunId $script:Case.Context.RunId } | Should -Not -Throw
        }

        It 'is handed to the executor by the reconciler once its hold has ended, when the end-of-drill call never happens, and not before' {
            $null = Add-MatrixItem -Case $script:Case
            $run = Invoke-MatrixProvider -Case $script:Case -ProviderPath $script:ProviderPath
            $left = @(Get-AsrTestFailoverLeftover -Context $script:Case.Context -VaultId $script:Case.Vault)[0]
            Set-AsrFakePhase -Service $script:Case.Service -Phase 'reconcile'
            $early = Invoke-AsrOrphanReconcile -Context $script:Case.Context -VaultId $script:Case.Vault -Now $left.ExpiresUtc.AddSeconds(-1)
            @($early.held).Count | Should -Be 1
            @($early.removed) | Should -BeNullOrEmpty
            @(Get-MatrixExecutorCall -Case $script:Case) | Should -BeNullOrEmpty
            $late = Invoke-AsrOrphanReconcile -Context $script:Case.Context -VaultId $script:Case.Vault -Now $left.ExpiresUtc
            @($late.removed).Count | Should -Be 1
            @($late.failed) | Should -BeNullOrEmpty
            $call = @(Get-MatrixExecutorCall -Case $script:Case)
            $call.Count | Should -Be 1
            $call[0].Site | Should -BeExactly 'AsrCleanupGuard'
            $call[0].BudgetSeconds | Should -Be (Get-AsrCleanupBudgetSeconds -RefCount 1)
            { Assert-AsrNoLeftover -Context $script:Case.Context -VaultId $script:Case.Vault -RunId $script:Case.Context.RunId } | Should -Not -Throw
            @($run.Result.cleanupRefs).Count | Should -Be 1
        }
    }

    Context 'the ref and the proof around the start call' {
        It 'records the ref and the lease with no job name before the start POST, and the proof with the confirmed job name after the start returned and before the first poll' {
            $item = Add-MatrixItem -Case $script:Case
            $null = Invoke-MatrixProvider -Case $script:Case -ProviderPath $script:ProviderPath
            $add = @(Get-MatrixSpyCall -Case $script:Case -Name 'Add-RestoreCleanupRef')
            $start = @(Get-MatrixSpyCall -Case $script:Case -Name 'Start-AsrTestFailover')
            $set = @(Get-MatrixSpyCall -Case $script:Case -Name 'Set-RestoreCleanupProof')
            $add.Count | Should -Be 1 -Because 'no second Add-RestoreCleanupRef for the item'
            $start.Count | Should -Be 1
            $set.Count | Should -Be 1
            $post = @(Get-MatrixStartCall -Case $script:Case)
            $post.Count | Should -Be 1
            $firstPoll = @(Get-AsrFakeCall -Service $script:Case.Service -PathPattern '/replicationJobs/')[0]
            $add[0].Bound['ResourceId'] | Should -BeExactly $item
            $add[0].Exit | Should -BeLessOrEqual $start[0].Entry
            $start[0].Entry | Should -BeLessOrEqual $post[0].Index
            $post[0].Index | Should -BeLessThan $start[0].Exit
            $start[0].Exit | Should -BeLessOrEqual $set[0].Entry -Because 'the proof is set after the start function returned'
            $set[0].Exit | Should -BeLessOrEqual $firstPoll.Index -Because 'the proof is set before the first poll'
            $post[0].Refs.Count | Should -Be 1
            $post[0].Refs[0].PSObject.Properties['jobId'] | Should -BeNullOrEmpty -Because 'the ref exists when the request goes out and knows no job yet'
            $post[0].Leases.Count | Should -Be 1
            @(($post[0].Leases[0] | ConvertFrom-Json).PSObject.Properties | Where-Object { $_.Name -ceq 'jobName' -and $null -ne $_.Value }) | Should -BeNullOrEmpty -Because 'the lease is written with no job name before the request'
            $job = @(Get-AsrFakeJob -Service $script:Case.Service -Scenario TestFailover)[0].Name
            $set[0].Bound['Proof']['jobId'] | Should -BeExactly $job -Because 'the proof is the job name that the item confirmed'
            $firstPoll.Refs[0].jobId | Should -BeExactly $job
            ($firstPoll.Leases[0] | ConvertFrom-Json).jobName | Should -BeExactly $job
        }

        It 'does the same for every item of a call: each ref before its own POST, each proof before the first poll, and one ref for each item' {
            $one = Add-MatrixItem -Case $script:Case
            $two = Add-MatrixItem -Case $script:Case -Name 'vm-app-02'
            $null = Invoke-MatrixProvider -Case $script:Case -ProviderPath $script:ProviderPath
            $add = @(Get-MatrixSpyCall -Case $script:Case -Name 'Add-RestoreCleanupRef')
            $set = @(Get-MatrixSpyCall -Case $script:Case -Name 'Set-RestoreCleanupProof')
            $add.Count | Should -Be 2
            $set.Count | Should -Be 2
            $firstPoll = @(Get-AsrFakeCall -Service $script:Case.Service -PathPattern '/replicationJobs/')[0]
            foreach ($item in @($one, $two)) {
                $post = @(Get-MatrixStartCall -Case $script:Case | Where-Object { $_.Path -like ($item + '/*') })
                $post.Count | Should -Be 1
                $mine = @($add | Where-Object { $_.Bound['ResourceId'] -ceq $item })
                $mine.Count | Should -Be 1
                $mine[0].Exit | Should -BeLessOrEqual $post[0].Index
                $proof = @($set | Where-Object { $_.Bound['ResourceId'] -ceq $item })
                $proof.Count | Should -Be 1
                $proof[0].Entry | Should -BeGreaterThan $post[0].Index
                $proof[0].Exit | Should -BeLessOrEqual $firstPoll.Index
            }
        }
    }

    Context 'the start is refused with a 4xx' {
        It 'ends start-failed for a <Status> (<ErrorId>): nothing was started, the executor finds nothing pending (skipped), the ref knows no job and nothing is left' -ForEach $script:RefusalCase {
            $item = Add-MatrixItem -Case $script:Case
            $null = Add-AsrFakeFault -Service $script:Case.Service -Method POST -Pattern '/testFailover\z' -Status $Status
            $run = Invoke-MatrixProvider -Case $script:Case -ProviderPath $script:ProviderPath
            $run.Error | Should -BeNullOrEmpty
            $result = $run.Result
            $result.failure.reason | Should -BeExactly 'start-failed'
            $result.failure.detail | Should -BeLike "*$ErrorId*"
            @(Get-MatrixStartCall -Case $script:Case).Count | Should -Be 1
            @(Get-MatrixSpyCall -Case $script:Case -Name 'Set-RestoreCleanupProof') | Should -BeNullOrEmpty -Because 'no job was confirmed'
            @($result.cleanupRefs).Count | Should -Be 1
            (Get-MatrixRefOf -Ref $result.cleanupRefs -ItemId $item).PSObject.Properties['jobId'] | Should -BeNullOrEmpty
            $executor = @(Get-MatrixExecutorCall -Case $script:Case)
            $executor.Count | Should -Be 1
            $executor[0].BudgetSeconds | Should -Be (Get-AsrCleanupBudgetSeconds -RefCount 1)
            @($executor[0].Result.skipped).Count | Should -Be 1
            $executor[0].Result.skipped[0].reason | Should -BeExactly 'no-pending-test-failover'
            @($executor[0].Result.removed) | Should -BeNullOrEmpty
            @($executor[0].Result.failed) | Should -BeNullOrEmpty
            @(Get-MatrixCleanupCall -Case $script:Case) | Should -BeNullOrEmpty
            (Get-ItemSummary -Case $script:Case -ItemId $item).AllowedOperations | Should -Be @('TestFailover')
            { Assert-AsrNoLeftover -Context $script:Case.Context -VaultId $script:Case.Vault -RunId $script:Case.Context.RunId } | Should -Not -Throw
        }
    }

    Context 'the start gets no answer that settles whether the service accepted it' {
        It 'ends start-unconfirmed for <Name>: the ref has no job id, nothing is adopted or cleaned, and the next run says what the item is' -ForEach $script:UnconfirmedCase {
            $item = Add-MatrixItem -Case $script:Case
            $null = Add-AsrFakeFault -Service $script:Case.Service -Method POST -Pattern '/testFailover\z' -Status $Status -Effect $Effect
            $run = Invoke-MatrixProvider -Case $script:Case -ProviderPath $script:ProviderPath
            $run.Error | Should -BeNullOrEmpty
            $result = $run.Result
            $result.failure.reason | Should -BeExactly 'start-unconfirmed'
            $result.failure.detail | Should -BeLike '*item 1 of 1*'
            $result.failure.detail | Should -BeLike '*"Cleanup test failover"*'
            $result.failure.detail | Should -Not -BeLike '*vm-app-01*' -Because 'an item is named by its place, never by its name'
            (Get-MatrixRefOf -Ref $result.cleanupRefs -ItemId $item).PSObject.Properties['jobId'] | Should -BeNullOrEmpty
            @(Get-MatrixSpyCall -Case $script:Case -Name 'Set-RestoreCleanupProof') | Should -BeNullOrEmpty -Because 'no job was adopted'
            $executor = @(Get-MatrixExecutorCall -Case $script:Case)
            $executor.Count | Should -Be 1 -Because 'the finally calls the executor once'
            if ($Accepted) {
                @($executor[0].Result.failed).Count | Should -Be 1
                $executor[0].Result.failed[0].reason | Should -BeExactly 'not-proven'
                $executor[0].Result.failed[0].detail | Should -BeExactly 'no-job-id'
                (Get-ItemSummary -Case $script:Case -ItemId $item).AllowedOperations | Should -Contain 'TestFailoverCleanup' -Because 'the service accepted the request, so the item stays pending'
            }
            else {
                @($executor[0].Result.skipped).Count | Should -Be 1
                $executor[0].Result.skipped[0].reason | Should -BeExactly 'no-pending-test-failover'
                (Get-ItemSummary -Case $script:Case -ItemId $item).AllowedOperations | Should -Be @('TestFailover')
            }
            @(Get-MatrixCleanupCall -Case $script:Case) | Should -BeNullOrEmpty -Because 'nothing is cleaned automatically'
            $next = Invoke-MatrixProvider -Case $script:Case -ProviderPath $script:ProviderPath -Context (New-MatrixNextContext -Case $script:Case) -Preflight
            $stale = @($next.Result.checks | Where-Object { $_.id -ceq 'stale-test-failover' })
            $stale.Count | Should -Be 1
            $stale[0].state | Should -BeExactly $(if ($Accepted) { 'unavailable' } else { 'pass' })
            if ($Accepted) { $stale[0].reason | Should -BeExactly 'a-test-failover-that-this-run-did-not-start-is-pending' }
        }

        It 'ends start-unconfirmed for <Name>, the same way, after the confirmation time and with nothing adopted' -ForEach $script:ShownCase {
            $item = Add-MatrixItem -Case $script:Case
            Set-AsrFakeBehavior -Service $script:Case.Service -Name TestFailover -Setting @{ ItemShows = $Show }
            $run = Invoke-MatrixProvider -Case $script:Case -ProviderPath $script:ProviderPath
            $run.Error | Should -BeNullOrEmpty
            $run.Result.failure.reason | Should -BeExactly 'start-unconfirmed'
            $script:Case.Timeline.Now | Should -BeGreaterOrEqual $script:Case.Timeline.Start.AddSeconds([int](Get-AsrModuleConstant -Name AsrStartConfirmSeconds))
            (Get-MatrixRefOf -Ref $run.Result.cleanupRefs -ItemId $item).PSObject.Properties['jobId'] | Should -BeNullOrEmpty
            @(Get-MatrixSpyCall -Case $script:Case -Name 'Set-RestoreCleanupProof') | Should -BeNullOrEmpty
            $executor = @(Get-MatrixExecutorCall -Case $script:Case)
            $executor.Count | Should -Be 1
            if ($Pending) {
                $executor[0].Result.failed[0].reason | Should -BeExactly 'not-proven'
                $executor[0].Result.failed[0].detail | Should -BeExactly 'no-job-id'
            }
            else { $executor[0].Result.skipped[0].reason | Should -BeExactly 'no-pending-test-failover' }
            @(Get-MatrixCleanupCall -Case $script:Case) | Should -BeNullOrEmpty
            $next = Invoke-MatrixProvider -Case $script:Case -ProviderPath $script:ProviderPath -Context (New-MatrixNextContext -Case $script:Case) -Preflight
            @($next.Result.checks | Where-Object { $_.id -ceq 'stale-test-failover' })[0].state | Should -BeExactly $(if ($Pending) { 'unavailable' } else { 'pass' })
        }

        It 'ends start-unconfirmed with no proof and no job id when the start function hands back no job name at all (the provider guards it; the real client throws instead, so a Mock stands for the empty answer)' {
            $item = Add-MatrixItem -Case $script:Case
            Mock -CommandName Start-AsrTestFailover -MockWith { $null }
            $run = Invoke-MatrixProvider -Case $script:Case -ProviderPath $script:ProviderPath
            $run.Error | Should -BeNullOrEmpty
            $run.Result.failure.reason | Should -BeExactly 'start-unconfirmed'
            $run.Result.failure.detail | Should -BeLike '*"Cleanup test failover"*'
            (Get-MatrixRefOf -Ref $run.Result.cleanupRefs -ItemId $item).PSObject.Properties['jobId'] | Should -BeNullOrEmpty
            @(Get-MatrixSpyCall -Case $script:Case -Name 'Set-RestoreCleanupProof') | Should -BeNullOrEmpty -Because 'no job name was confirmed, so none is kept'
            @(Get-MatrixStartCall -Case $script:Case) | Should -BeNullOrEmpty -Because 'the Mock stands for the whole start function, so nothing was sent'
            $lease = @(Get-AsrLease -Context $script:Case.Context -ItemId $item)
            $lease.Count | Should -Be 1
            $lease[0].JobName | Should -BeNullOrEmpty -Because 'the lease was written before the start and names no job'
            $executor = @(Get-MatrixExecutorCall -Case $script:Case)
            $executor.Count | Should -Be 1
            @($executor[0].Result.skipped).Count | Should -Be 1
            $executor[0].Result.skipped[0].reason | Should -BeExactly 'no-pending-test-failover'
            @(Get-MatrixCleanupCall -Case $script:Case) | Should -BeNullOrEmpty
        }

        It 'sends no second start for the run: a lease with no job name from the earlier call gives start-unconfirmed again, with no POST' {
            $item = Add-MatrixItem -Case $script:Case
            $fault = Add-AsrFakeFault -Service $script:Case.Service -Method POST -Pattern '/testFailover\z' -Status $null
            $first = Invoke-MatrixProvider -Case $script:Case -ProviderPath $script:ProviderPath
            $first.Result.failure.reason | Should -BeExactly 'start-unconfirmed'
            $fault.Remaining = 0
            $second = Invoke-MatrixProvider -Case $script:Case -ProviderPath $script:ProviderPath
            $second.Error | Should -BeNullOrEmpty
            $second.Result.failure.reason | Should -BeExactly 'start-unconfirmed'
            @(Get-MatrixStartCall -Case $script:Case).Count | Should -Be 1 -Because 'one RunId never sends a second start'
            @($second.Result.cleanupRefs).Count | Should -Be 1
            (Get-ItemSummary -Case $script:Case -ItemId $item).AllowedOperations | Should -Be @('TestFailover')
        }
    }

    Context 'the collision mutant: another operator''s test failover appears while the start gets no answer' {
        It 'is never adopted, never cleaned, and flagged stale-test-failover by the next run; the reconciler never hands it over' {
            $item = Add-MatrixItem -Case $script:Case
            $null = Add-AsrFakeFault -Service $script:Case.Service -Method POST -Pattern '/testFailover\z' -Status $null -Effect foreign
            $run = Invoke-MatrixProvider -Case $script:Case -ProviderPath $script:ProviderPath
            $run.Error | Should -BeNullOrEmpty
            $run.Result.failure.reason | Should -BeExactly 'start-unconfirmed'
            $foreign = @(Get-AsrFakeJob -Service $script:Case.Service | Where-Object { $_.Owner -ceq 'foreign' })
            $foreign.Count | Should -Be 1
            $summary = Get-ItemSummary -Case $script:Case -ItemId $item
            $summary.CurrentJobName | Should -BeExactly $foreign[0].Name -Because 'the service shows the job of the other operator on the item'
            $ref = Get-MatrixRefOf -Ref $run.Result.cleanupRefs -ItemId $item
            $ref.PSObject.Properties['jobId'] | Should -BeNullOrEmpty -Because 'an implementation that adopted the pending job would give the ref the name of a job that is not the run''s'
            @(Get-MatrixSpyCall -Case $script:Case -Name 'Set-RestoreCleanupProof') | Should -BeNullOrEmpty
            @(Get-MatrixCleanupCall -Case $script:Case) | Should -BeNullOrEmpty -Because 'the call log holds no cleanup POST'
            $executor = @(Get-MatrixExecutorCall -Case $script:Case)
            $executor[0].Result.failed[0].reason | Should -BeExactly 'not-proven'
            $executor[0].Result.failed[0].detail | Should -BeExactly 'no-job-id'
            $next = Invoke-MatrixProvider -Case $script:Case -ProviderPath $script:ProviderPath -Context (New-MatrixNextContext -Case $script:Case) -Preflight
            @($next.Result.checks | Where-Object { $_.id -ceq 'stale-test-failover' })[0].state | Should -BeExactly 'unavailable'
            Set-AsrFakePhase -Service $script:Case.Service -Phase 'reconcile'
            $far = $script:Case.Timeline.Now.AddDays(3)
            $reconciled = Invoke-AsrOrphanReconcile -Context $script:Case.Context -VaultId $script:Case.Vault -Now $far
            @($reconciled.foreign).Count | Should -Be 1
            @($reconciled.removed) | Should -BeNullOrEmpty
            @(Get-MatrixExecutorCall -Case $script:Case -Site AsrCleanupGuard) | Should -BeNullOrEmpty
            @(Get-MatrixCleanupCall -Case $script:Case) | Should -BeNullOrEmpty
            @(Get-AsrFakeJob -Service $script:Case.Service | Where-Object { $_.Owner -ceq 'foreign' }).Count | Should -Be 1
            (Get-ItemSummary -Case $script:Case -ItemId $item).CurrentJobName | Should -BeExactly $foreign[0].Name -Because 'the other operator''s test failover is untouched'
        }
    }

    Context 'the recovery group of the item (target-group)' {
        It 'gives unavailable(target-group) for <Name>, records no ref and makes no write' -ForEach $script:TargetGroupCase {
            $subscription = $script:Subscription
            $groupSubscription = $(if ($Where -ceq 'subscription') { $subscription -replace '^0', '1' } else { $subscription })
            if ($Where -ceq 'group') { Add-AsrFakeGroup -Service $script:Case.Service -Name $Group -Location 'eastus' }
            if ($Where -ceq 'west') { Add-AsrFakeGroup -Service $script:Case.Service -Name $Group -Location 'westus' }
            $groupId = '/subscriptions/{0}/resourceGroups/{1}' -f $groupSubscription, $Group
            $null = Add-MatrixItem -Case $script:Case -Parameter @{ RecoveryGroupId = $groupId }
            $run = Invoke-MatrixProvider -Case $script:Case -ProviderPath $script:ProviderPath
            $run.Error | Should -BeNullOrEmpty
            $check = @($run.Result.preflight.checks | Where-Object { $_.id -ceq 'target-group' })
            $check.Count | Should -Be 1
            $check[0].state | Should -BeExactly 'unavailable'
            $check[0].reason | Should -BeLike "$Reason*"
            @($run.Result.cleanupRefs) | Should -BeNullOrEmpty
            @($run.Result.restoredRefs) | Should -BeNullOrEmpty
            $run.Result.PSObject.Properties['failure'] | Should -BeNullOrEmpty
            @(Get-MatrixWriteCall -Case $script:Case) | Should -BeNullOrEmpty -Because 'the call log holds reads only'
            @(Get-MatrixSpyCall -Case $script:Case) | Should -BeNullOrEmpty -Because 'no ref, no proof and no start'
            @(Get-MatrixExecutorCall -Case $script:Case) | Should -BeNullOrEmpty
        }
    }

    Context 'the tag merge fails' {
        It 'is still a success with every ref: a medium finding says that the backstop does not cover the machine, the result is a valid restore-provider-result result, the conversion copies the finding unchanged, and the drill step removes the item' {
            $item = Add-MatrixItem -Case $script:Case
            $null = Add-AsrFakeFault -Service $script:Case.Service -Method PATCH -Pattern '/providers/Microsoft\.Resources/tags/default\z' -Status 403
            $run = Invoke-MatrixProvider -Case $script:Case -ProviderPath $script:ProviderPath
            $run.Error | Should -BeNullOrEmpty
            $result = $run.Result
            $result.PSObject.Properties['failure'] | Should -BeNullOrEmpty
            @($result.cleanupRefs).Count | Should -Be 1
            @($result.restoredRefs).Count | Should -Be 1
            @($result.findings).Count | Should -Be 1
            $finding = $result.findings[0]
            $finding.id | Should -BeExactly 'tag-failed'
            $finding.severity | Should -BeExactly 'medium'
            $finding.resourceRef | Should -BeExactly $result.restoredRefs[0].resourceId
            $finding.remediation | Should -BeLike '*the drill-lifecycle group sweeper backstop*does not cover this machine*'
            @(Get-AsrFakeResource -Service $script:Case.Service -Type 'Microsoft.Compute/virtualMachines')[0].Tag.Count | Should -Be 0 -Because 'the merge was refused'
            @(Get-MatrixC203Problem -Result $result) | Should -BeNullOrEmpty
            $converted = ConvertTo-RestoreModuleResult -Result $result -Mode advisory
            @($converted.findings).Count | Should -Be 1 -Because 'the conversion adds no finding of its own'
            (ConvertTo-Json -InputObject $converted.findings[0] -Depth 5 -Compress) | Should -BeExactly (ConvertTo-Json -InputObject $finding -Depth 5 -Compress)
            $drill = Invoke-MatrixDrillStep -Case $script:Case -Ref $result.cleanupRefs
            @($drill.removed).Count | Should -Be 1
            $drill.removed[0].resourceId | Should -BeExactly $item
        }
    }

    Context 'the job fails, times out, or the caller cancels' {
        It 'ends job-failed when the job ends <Final>: the finally calls the executor once with the ref, the cleanup removes the test failover, and nothing is left' -ForEach @(@{ Final = 'Failed' }, @{ Final = 'Cancelled' }, @{ Final = 'Other' }) {
            $item = Add-MatrixItem -Case $script:Case
            Set-AsrFakeBehavior -Service $script:Case.Service -Name TestFailover -Setting @{ Final = $Final; DurationSeconds = 120 }
            $run = Invoke-MatrixProvider -Case $script:Case -ProviderPath $script:ProviderPath
            $run.Error | Should -BeNullOrEmpty
            $run.Result.failure.reason | Should -BeExactly 'job-failed'
            $run.Result.failure.detail | Should -BeLike '*item 1 of 1*'
            @($run.Result.restoredRefs) | Should -BeNullOrEmpty
            @($run.Result.cleanupRefs).Count | Should -Be 1
            @(Get-MatrixC203Problem -Result $run.Result) | Should -BeNullOrEmpty
            $executor = @(Get-MatrixExecutorCall -Case $script:Case)
            $executor.Count | Should -Be 1
            $executor[0].RefCount | Should -Be 1
            $executor[0].BudgetSeconds | Should -Be (Get-AsrCleanupBudgetSeconds -RefCount 1)
            @($executor[0].Result.removed).Count | Should -Be 1
            @($executor[0].Result.failed) | Should -BeNullOrEmpty
            @(Get-MatrixCleanupCall -Case $script:Case).Count | Should -Be 1
            @(Get-AsrFakeResource -Service $script:Case.Service) | Should -BeNullOrEmpty
            (Get-ItemSummary -Case $script:Case -ItemId $item).AllowedOperations | Should -Be @('TestFailover')
            { Assert-AsrNoLeftover -Context $script:Case.Context -VaultId $script:Case.Vault -RunId $script:Case.Context.RunId } | Should -Not -Throw
        }

        It 'ends job-failed and the executor says skipped when the service puts the item back to idle after the failed job (the other world: nothing is pending, no cleanup is sent)' {
            $item = Add-MatrixItem -Case $script:Case
            Set-AsrFakeBehavior -Service $script:Case.Service -Name TestFailover -Setting @{ Final = 'Failed'; DurationSeconds = 120; ItemAfterFailure = 'idle' }
            $run = Invoke-MatrixProvider -Case $script:Case -ProviderPath $script:ProviderPath
            $run.Error | Should -BeNullOrEmpty
            $run.Result.failure.reason | Should -BeExactly 'job-failed'
            @($run.Result.cleanupRefs).Count | Should -Be 1
            $executor = @(Get-MatrixExecutorCall -Case $script:Case)
            $executor.Count | Should -Be 1
            @($executor[0].Result.skipped).Count | Should -Be 1
            $executor[0].Result.skipped[0].reason | Should -BeExactly 'no-pending-test-failover'
            @($executor[0].Result.removed) | Should -BeNullOrEmpty
            @(Get-MatrixCleanupCall -Case $script:Case) | Should -BeNullOrEmpty
            (Get-ItemSummary -Case $script:Case -ItemId $item).AllowedOperations | Should -Be @('TestFailover')
            { Assert-AsrNoLeftover -Context $script:Case.Context -VaultId $script:Case.Vault -RunId $script:Case.Context.RunId } | Should -Not -Throw
        }

        It 'ends timeout when the job outlives the wait of the provider: the handler waits for the in-flight job within the bound of the cleanup, then cleans' {
            $null = Add-MatrixItem -Case $script:Case
            $run = Invoke-MatrixProvider -Case $script:Case -ProviderPath $script:ProviderPath -Option @{ timeoutMinutes = 1 }
            $run.Error | Should -BeNullOrEmpty
            $run.Result.failure.reason | Should -BeExactly 'timeout'
            $run.Result.failure.detail | Should -BeLike '*item 1 of 1*1 minutes*'
            $job = @(Get-AsrFakeJob -Service $script:Case.Service -Scenario TestFailover)[0]
            $executor = @(Get-MatrixExecutorCall -Case $script:Case)
            $executor.Count | Should -Be 1
            @($executor[0].Result.removed).Count | Should -Be 1
            $cleanup = @(Get-MatrixCleanupCall -Case $script:Case)
            $cleanup.Count | Should -Be 1
            $cleanup[0].At | Should -BeGreaterOrEqual $job.EndUtc -Because 'the handler waited for the job to end before it started the cleanup'
            @(Get-AsrFakeCall -Service $script:Case.Service -Method POST | Where-Object { $_.Outcome -ceq 'refused' }) | Should -BeNullOrEmpty -Because 'no cleanup request was refused: the handler did not start it while the job ran'
            { Assert-AsrNoLeftover -Context $script:Case.Context -VaultId $script:Case.Vault -RunId $script:Case.Context.RunId } | Should -Not -Throw
        }

        It 'throws Asr.CleanupNotFinished from the handler itself when the in-flight job outlives its bound, and starts no cleanup' {
            $item = Add-MatrixItem -Case $script:Case
            Set-AsrFakeBehavior -Service $script:Case.Service -Name TestFailover -Setting @{ DurationSeconds = 900 }
            $job = Start-TestFailoverOf -Case $script:Case -ItemId $item
            $ref = Add-RestoreCleanupRef -Context $script:Case.Context -Kind 'asr-test-failover' -ResourceId $item -Proof @{ jobId = $job }
            $thrown = Get-Thrown { Remove-AsrTestFailoverResource -Ref $ref -Context $script:Case.Context }
            $thrown.FullyQualifiedErrorId | Should -BeExactly 'Asr.CleanupNotFinished'
            $thrown.Exception.SecondsWaited | Should -BeGreaterOrEqual ([int](Get-AsrModuleConstant -Name AsrCleanupWaitSeconds))
            @(Get-MatrixCleanupCall -Case $script:Case) | Should -BeNullOrEmpty
        }

        It 'keeps the ref and the test failover owned when the job outlives the bound of the cleanup too, and the reconciler finishes it once the job has ended' {
            $item = Add-MatrixItem -Case $script:Case
            Set-AsrFakeBehavior -Service $script:Case.Service -Name TestFailover -Setting @{ DurationSeconds = 900 }
            $run = Invoke-MatrixProvider -Case $script:Case -ProviderPath $script:ProviderPath -Option @{ timeoutMinutes = 1 }
            $run.Result.failure.reason | Should -BeExactly 'timeout'
            $run.Result.failure.detail | Should -BeLike '*The cleanup could not remove item 1 of 1 (handler-error)*stays owned by the run*'
            @($run.Result.cleanupRefs).Count | Should -Be 1
            $executor = @(Get-MatrixExecutorCall -Case $script:Case)
            $executor.Count | Should -Be 1
            $executor[0].Result.failed[0].reason | Should -BeExactly 'handler-error'
            @($executor[0].Result.removed) | Should -BeNullOrEmpty
            @(Get-MatrixCleanupCall -Case $script:Case) | Should -BeNullOrEmpty -Because 'the job was still in flight at the bound, so no cleanup was started'
            (Get-Thrown { Assert-AsrNoLeftover -Context $script:Case.Context -VaultId $script:Case.Vault -RunId $script:Case.Context.RunId }).FullyQualifiedErrorId | Should -BeExactly 'Asr.LeftoverFound'
            Start-AsrSleep -Seconds 600
            Set-AsrFakePhase -Service $script:Case.Service -Phase 'reconcile'
            $left = @(Get-AsrTestFailoverLeftover -Context $script:Case.Context -VaultId $script:Case.Vault)
            $left.Count | Should -Be 1
            $left[0].Attribution | Should -BeExactly 'owned'
            $reconciled = Invoke-AsrOrphanReconcile -Context $script:Case.Context -VaultId $script:Case.Vault -Now $left[0].ExpiresUtc
            @($reconciled.removed).Count | Should -Be 1
            $reconciled.removed[0].resourceId | Should -BeExactly $item
            { Assert-AsrNoLeftover -Context $script:Case.Context -VaultId $script:Case.Vault -RunId $script:Case.Context.RunId } | Should -Not -Throw
        }

        It 'calls the executor once with every ref when the caller cancels while the provider polls, and nothing is left' {
            $null = Add-MatrixItem -Case $script:Case
            $null = Add-MatrixItem -Case $script:Case -Name 'vm-app-02'
            Set-AsrFakeCancel -Timeline $script:Case.Timeline -After 45
            $run = Invoke-MatrixProvider -Case $script:Case -ProviderPath $script:ProviderPath
            $run.Result | Should -BeNullOrEmpty
            $run.Error.Exception | Should -BeOfType ([System.OperationCanceledException])
            $executor = @(Get-MatrixExecutorCall -Case $script:Case)
            $executor.Count | Should -Be 1 -Because 'one call over every ref'
            $executor[0].RefCount | Should -Be 2
            $executor[0].BudgetSeconds | Should -Be (Get-AsrCleanupBudgetSeconds -RefCount 2)
            @($executor[0].Result.removed).Count | Should -Be 2
            { Assert-AsrNoLeftover -Context $script:Case.Context -VaultId $script:Case.Vault -RunId $script:Case.Context.RunId } | Should -Not -Throw
        }
    }

    Context 'the cleanup fails, and the deadline of the run has passed' {
        It 'retries a cleanup request that the service refuses with a 409 twice, and then removes the test failover' {
            $null = Add-MatrixItem -Case $script:Case
            $run = Invoke-MatrixProvider -Case $script:Case -ProviderPath $script:ProviderPath
            $null = Add-AsrFakeFault -Service $script:Case.Service -Method POST -Pattern '/testFailoverCleanup\z' -Status 409 -Times 2
            $drill = Invoke-MatrixDrillStep -Case $script:Case -Ref $run.Result.cleanupRefs
            @($drill.removed).Count | Should -Be 1
            @($drill.failed) | Should -BeNullOrEmpty
            @(Get-MatrixCleanupCall -Case $script:Case).Count | Should -Be 3
            @(Get-AsrFakeCall -Service $script:Case.Service -Method POST | Where-Object { $_.Outcome -ceq 'fault' }).Count | Should -Be 2
            { Assert-AsrNoLeftover -Context $script:Case.Context -VaultId $script:Case.Vault -RunId $script:Case.Context.RunId } | Should -Not -Throw
        }

        It 'fails for good when the cleanup is refused for good: the executor reports failed, the result keeps every ref and names the failed one, and the reconciler finishes it later' {
            $item = Add-MatrixItem -Case $script:Case
            Set-AsrFakeBehavior -Service $script:Case.Service -Name TestFailover -Setting @{ Final = 'Failed'; DurationSeconds = 120 }
            $refused = Add-AsrFakeFault -Service $script:Case.Service -Method POST -Pattern '/testFailoverCleanup\z' -Status 403
            $run = Invoke-MatrixProvider -Case $script:Case -ProviderPath $script:ProviderPath
            $run.Result.failure.reason | Should -BeExactly 'job-failed'
            $run.Result.failure.detail | Should -BeLike '*The cleanup could not remove item 1 of 1 (handler-error); it stays owned by the run for the next cleanup.*'
            @($run.Result.cleanupRefs).Count | Should -Be 1
            $executor = @(Get-MatrixExecutorCall -Case $script:Case)
            @($executor[0].Result.failed).Count | Should -Be 1
            $executor[0].Result.failed[0].resourceId | Should -BeExactly $item
            @($executor[0].Result.removed) | Should -BeNullOrEmpty
            (Get-Thrown { Assert-AsrNoLeftover -Context $script:Case.Context -VaultId $script:Case.Vault -RunId $script:Case.Context.RunId }).FullyQualifiedErrorId | Should -BeExactly 'Asr.LeftoverFound'
            $refused.Remaining = 0
            Set-AsrFakePhase -Service $script:Case.Service -Phase 'reconcile'
            $left = @(Get-AsrTestFailoverLeftover -Context $script:Case.Context -VaultId $script:Case.Vault)[0]
            $reconciled = Invoke-AsrOrphanReconcile -Context $script:Case.Context -VaultId $script:Case.Vault -Now $left.ExpiresUtc
            @($reconciled.removed).Count | Should -Be 1
            { Assert-AsrNoLeftover -Context $script:Case.Context -VaultId $script:Case.Vault -RunId $script:Case.Context.RunId } | Should -Not -Throw
        }

        It 'fails when the cleanup job itself ends Failed, keeps the item owned with its original job, and the reconciler finishes it when the service works again' {
            $item = Add-MatrixItem -Case $script:Case
            $run = Invoke-MatrixProvider -Case $script:Case -ProviderPath $script:ProviderPath
            Set-AsrFakeBehavior -Service $script:Case.Service -Name Cleanup -Setting @{ Mode = 'fails' }
            $drill = Invoke-MatrixDrillStep -Case $script:Case -Ref $run.Result.cleanupRefs
            @($drill.failed).Count | Should -Be 1
            $drill.failed[0].reason | Should -BeExactly 'handler-error'
            @($drill.removed) | Should -BeNullOrEmpty
            $left = @(Get-AsrTestFailoverLeftover -Context $script:Case.Context -VaultId $script:Case.Vault)
            $left.Count | Should -Be 1
            $left[0].JobName | Should -BeExactly $run.Result.cleanupRefs[0].jobId -Because 'the item lists the test failover again with its original job'
            Set-AsrFakeBehavior -Service $script:Case.Service -Name Cleanup -Setting @{ Mode = 'completes' }
            Set-AsrFakePhase -Service $script:Case.Service -Phase 'reconcile'
            $reconciled = Invoke-AsrOrphanReconcile -Context $script:Case.Context -VaultId $script:Case.Vault -Now $left[0].ExpiresUtc
            @($reconciled.removed).Count | Should -Be 1
            $reconciled.removed[0].resourceId | Should -BeExactly $item
        }

        It 'still cleans up when the deadline of the run has passed before the cleanup starts (the provider times out on it, and the cleanup has a bound of its own)' {
            $script:Case = New-MatrixCase -DeadlineUtc ([datetime]::new(2026, 11, 10, 9, 1, 40, [System.DateTimeKind]::Utc))
            Install-MatrixMock -Case $script:Case
            Install-MatrixSpy -Case $script:Case
            $null = Add-MatrixItem -Case $script:Case
            $run = Invoke-MatrixProvider -Case $script:Case -ProviderPath $script:ProviderPath
            $run.Error | Should -BeNullOrEmpty
            $run.Result.failure.reason | Should -BeExactly 'timeout'
            $script:Case.Timeline.Now | Should -BeGreaterThan $script:Case.Context.DeadlineUtc
            $executor = @(Get-MatrixExecutorCall -Case $script:Case)
            @($executor[0].Result.removed).Count | Should -Be 1
            @(Get-MatrixCleanupCall -Case $script:Case).Count | Should -Be 1
            { Assert-AsrNoLeftover -Context (Get-MatrixAuditContext -Case $script:Case) -VaultId $script:Case.Vault -RunId $script:Case.Context.RunId } | Should -Not -Throw
        }

        It 'still cleans up in the end-of-drill step when the deadline of the run passed long before' {
            $script:Case = New-MatrixCase -DeadlineUtc ([datetime]::new(2026, 11, 10, 10, 0, 0, [System.DateTimeKind]::Utc))
            Install-MatrixMock -Case $script:Case
            Install-MatrixSpy -Case $script:Case
            $null = Add-MatrixItem -Case $script:Case
            $run = Invoke-MatrixProvider -Case $script:Case -ProviderPath $script:ProviderPath
            $run.Result.PSObject.Properties['failure'] | Should -BeNullOrEmpty
            Start-AsrSleep -Seconds 4000
            $script:Case.Timeline.Now | Should -BeGreaterThan $script:Case.Context.DeadlineUtc
            $drill = Invoke-MatrixDrillStep -Case $script:Case -Ref $run.Result.cleanupRefs
            @($drill.removed).Count | Should -Be 1
            { Assert-AsrNoLeftover -Context (Get-MatrixAuditContext -Case $script:Case) -VaultId $script:Case.Vault -RunId $script:Case.Context.RunId } | Should -Not -Throw
        }
    }

    Context 'a cleanup job that outlives the bound of the handler (Asr.CleanupNotFinished)' {
        It 'fails the ref and keeps it, and the reconciler has nothing left to remove once the job has ended and cleared the item (the first world)' {
            $item = Add-MatrixItem -Case $script:Case
            $run = Invoke-MatrixProvider -Case $script:Case -ProviderPath $script:ProviderPath
            $wait = [int](Get-AsrModuleConstant -Name AsrCleanupWaitSeconds)
            Set-AsrFakeBehavior -Service $script:Case.Service -Name Cleanup -Setting @{ DurationSeconds = ($wait + 80) }
            $drill = Invoke-MatrixDrillStep -Case $script:Case -Ref $run.Result.cleanupRefs
            @($drill.failed).Count | Should -Be 1
            $drill.failed[0].reason | Should -BeExactly 'handler-error' -Because 'the executor never reports a ref whose cleanup has not finished as removed or skipped'
            @($drill.removed) | Should -BeNullOrEmpty
            @($drill.skipped) | Should -BeNullOrEmpty
            @($run.Result.cleanupRefs).Count | Should -Be 1 -Because 'the ref stays in cleanupRefs'
            (Get-MatrixExecutorCall -Case $script:Case)[0].Used | Should -BeLessThan ($wait + 20) -Because 'the handler waited for its own bound and not longer'
            (Get-Thrown { Assert-AsrNoLeftover -Context $script:Case.Context -VaultId $script:Case.Vault -RunId $script:Case.Context.RunId }).FullyQualifiedErrorId | Should -BeExactly 'Asr.LeftoverFound' -Because 'the item still waits and is owned'
            Start-AsrSleep -Seconds 300
            Set-AsrFakePhase -Service $script:Case.Service -Phase 'reconcile'
            $reconciled = Invoke-AsrOrphanReconcile -Context $script:Case.Context -VaultId $script:Case.Vault -Now $script:Case.Timeline.Now.AddDays(1)
            @($reconciled.removed) | Should -BeNullOrEmpty -Because 'the cleanup job ended and cleared the item, so there is nothing to hand over'
            @($reconciled.failed) | Should -BeNullOrEmpty
            @(Get-MatrixCleanupCall -Case $script:Case).Count | Should -Be 1 -Because 'the reconciler started no second cleanup'
            { Assert-AsrNoLeftover -Context $script:Case.Context -VaultId $script:Case.Vault -RunId $script:Case.Context.RunId } | Should -Not -Throw
            @(Get-AsrFakeResource -Service $script:Case.Service) | Should -BeNullOrEmpty
            $item | Should -Not -BeNullOrEmpty
        }

        It 'fails the ref, and the reconciler reports it removed once the cleanup job has ended without applying the cleanup: true for the second world, in which the item lists the test failover again' {
            $item = Add-MatrixItem -Case $script:Case
            $run = Invoke-MatrixProvider -Case $script:Case -ProviderPath $script:ProviderPath
            $wait = [int](Get-AsrModuleConstant -Name AsrCleanupWaitSeconds)
            Set-AsrFakeBehavior -Service $script:Case.Service -Name Cleanup -Setting @{ Mode = 'ignored'; DurationSeconds = ($wait + 80) }
            $drill = Invoke-MatrixDrillStep -Case $script:Case -Ref $run.Result.cleanupRefs
            $drill.failed[0].reason | Should -BeExactly 'handler-error'
            Start-AsrSleep -Seconds 300
            $left = @(Get-AsrTestFailoverLeftover -Context $script:Case.Context -VaultId $script:Case.Vault)
            $left.Count | Should -Be 1
            $left[0].Attribution | Should -BeExactly 'owned'
            $left[0].JobName | Should -BeExactly $run.Result.cleanupRefs[0].jobId -Because 'the item lists the test failover again with its original job'
            (Get-Thrown { Assert-AsrNoLeftover -Context $script:Case.Context -VaultId $script:Case.Vault -RunId $script:Case.Context.RunId }).FullyQualifiedErrorId | Should -BeExactly 'Asr.LeftoverFound'
            Set-AsrFakeBehavior -Service $script:Case.Service -Name Cleanup -Setting @{ Mode = 'completes'; DurationSeconds = 180 }
            Set-AsrFakePhase -Service $script:Case.Service -Phase 'reconcile'
            $reconciled = Invoke-AsrOrphanReconcile -Context $script:Case.Context -VaultId $script:Case.Vault -Now $left[0].ExpiresUtc
            @($reconciled.removed).Count | Should -Be 1
            $reconciled.removed[0].resourceId | Should -BeExactly $item
            { Assert-AsrNoLeftover -Context $script:Case.Context -VaultId $script:Case.Vault -RunId $script:Case.Context.RunId } | Should -Not -Throw
        }

        It 'unverified (no live call has answered it): a cleanup that the item shows as None at once is never confirmed (Asr.JobUnconfirmed after the confirmation time), so the handler throws and the executor fails the ref, which stays' {
            $null = Add-MatrixItem -Case $script:Case
            $run = Invoke-MatrixProvider -Case $script:Case -ProviderPath $script:ProviderPath
            Set-AsrFakeBehavior -Service $script:Case.Service -Name Cleanup -Setting @{ ItemShows = 'none' }
            $before = $script:Case.Timeline.Now
            $thrown = Get-Thrown { Remove-AsrTestFailoverResource -Ref $run.Result.cleanupRefs[0] -Context $script:Case.Context }
            $thrown.FullyQualifiedErrorId | Should -BeExactly 'Asr.JobUnconfirmed'
            ($script:Case.Timeline.Now - $before).TotalSeconds | Should -BeGreaterOrEqual ([int](Get-AsrModuleConstant -Name AsrStartConfirmSeconds))
        }

        It 'as built: through the executor the ref is failed (handler-error) and stays, the next reconcile finds nothing, and nothing is left' {
            $null = Add-MatrixItem -Case $script:Case
            $run = Invoke-MatrixProvider -Case $script:Case -ProviderPath $script:ProviderPath
            Set-AsrFakeBehavior -Service $script:Case.Service -Name Cleanup -Setting @{ ItemShows = 'none' }
            $drill = Invoke-MatrixDrillStep -Case $script:Case -Ref $run.Result.cleanupRefs
            @($drill.failed).Count | Should -Be 1
            $drill.failed[0].reason | Should -BeExactly 'handler-error'
            (Get-MatrixExecutorCall -Case $script:Case)[0].Used | Should -BeGreaterOrEqual ([int](Get-AsrModuleConstant -Name AsrStartConfirmSeconds))
            @($run.Result.cleanupRefs).Count | Should -Be 1
            Set-AsrFakePhase -Service $script:Case.Service -Phase 'reconcile'
            $reconciled = Invoke-AsrOrphanReconcile -Context $script:Case.Context -VaultId $script:Case.Vault -Now $script:Case.Timeline.Now.AddDays(1)
            @($reconciled.removed) | Should -BeNullOrEmpty
            @($reconciled.failed) | Should -BeNullOrEmpty
            { Assert-AsrNoLeftover -Context $script:Case.Context -VaultId $script:Case.Vault -RunId $script:Case.Context.RunId } | Should -Not -Throw
            @(Get-AsrFakeResource -Service $script:Case.Service) | Should -BeNullOrEmpty
        }
    }

    Context 'the budget' {
        It 'finishes with the default budget of the end-of-drill call a cleanup job that takes the wait bound less one poll interval, with no cleanup-timeout (cannot fail on the fake clock: the structural fit below is the proof)' {
            $null = Add-MatrixItem -Case $script:Case
            $run = Invoke-MatrixProvider -Case $script:Case -ProviderPath $script:ProviderPath
            $wait = [int](Get-AsrModuleConstant -Name AsrCleanupWaitSeconds)
            Set-AsrFakeBehavior -Service $script:Case.Service -Name Cleanup -Setting @{ DurationSeconds = ($wait - 10) }
            $drill = Invoke-MatrixDrillStep -Case $script:Case -Ref $run.Result.cleanupRefs
            @($drill.removed).Count | Should -Be 1
            @($drill.failed) | Should -BeNullOrEmpty
            (Get-MatrixExecutorCall -Case $script:Case)[0].Bound | Should -Not -Contain 'BudgetSeconds'
        }

        It 'fits the wait bound and the margin inside the default budget of the executor: the structural proof that a handler which keeps its bound finishes inside it' {
            $wait = [int](Get-AsrModuleConstant -Name AsrCleanupWaitSeconds)
            $margin = [int](Get-AsrModuleConstant -Name AsrCleanupMarginSeconds)
            ($wait + $margin) | Should -BeLessOrEqual (Get-AsrExecutorBudgetDefault)
            (Get-AsrCleanupBudgetSeconds -RefCount 1) | Should -Be (($wait + $margin) + $margin)
        }

        It 'passes the explicit budget of Get-AsrCleanupBudgetSeconds from the provider finally (one call over every ref, so the refs share it): <Refs> ref(s)' -ForEach @(@{ Refs = 1 }, @{ Refs = 2 }, @{ Refs = 3 }) {
            foreach ($number in 1..$Refs) { $null = Add-MatrixItem -Case $script:Case -Name ('vm-app-0{0}' -f $number) }
            Set-AsrFakeBehavior -Service $script:Case.Service -Name TestFailover -Setting @{ Final = 'Failed'; DurationSeconds = 60 }
            $null = Invoke-MatrixProvider -Case $script:Case -ProviderPath $script:ProviderPath
            $executor = @(Get-MatrixExecutorCall -Case $script:Case)
            $executor.Count | Should -Be 1
            $executor[0].Site | Should -BeExactly 'script'
            $executor[0].RefCount | Should -Be $Refs
            $executor[0].BudgetSeconds | Should -Be (Get-AsrCleanupBudgetSeconds -RefCount $Refs)
            @($executor[0].Result.removed).Count | Should -Be $Refs
        }

        It 'passes the explicit budget, capped at the most that the executor takes, from the reconciler: 7 refs of one run in one call' {
            $names = 1..7 | ForEach-Object { 'vm-app-0{0}' -f $_ }
            foreach ($name in $names) { $null = Add-MatrixItem -Case $script:Case -Name $name }
            $first = Invoke-MatrixProvider -Case $script:Case -ProviderPath $script:ProviderPath -Option @{ itemNames = @($names[0..5]); maxItems = 6 }
            $first.Result.PSObject.Properties['failure'] | Should -BeNullOrEmpty
            $second = Invoke-MatrixProvider -Case $script:Case -ProviderPath $script:ProviderPath -Option @{ itemNames = @($names[6]) }
            $second.Result.PSObject.Properties['failure'] | Should -BeNullOrEmpty
            @(Get-MatrixExecutorCall -Case $script:Case) | Should -BeNullOrEmpty
            Set-AsrFakePhase -Service $script:Case.Service -Phase 'reconcile'
            $left = @(Get-AsrTestFailoverLeftover -Context $script:Case.Context -VaultId $script:Case.Vault)
            $left.Count | Should -Be 7
            $reconciled = Invoke-AsrOrphanReconcile -Context $script:Case.Context -VaultId $script:Case.Vault -Now $left[0].ExpiresUtc.AddDays(1)
            @($reconciled.removed).Count | Should -Be 7
            $executor = @(Get-MatrixExecutorCall -Case $script:Case)
            $executor.Count | Should -Be 1 -Because 'one run, one call'
            $executor[0].Site | Should -BeExactly 'AsrCleanupGuard'
            $executor[0].RefCount | Should -Be 7
            $executor[0].BudgetSeconds | Should -Be (Get-AsrCleanupBudgetSeconds -RefCount 7)
            $executor[0].BudgetSeconds | Should -Be 3600
        }
    }

    Context 'a foreign test failover is pending' {
        It 'gives unavailable(stale-test-failover) with no ref, no write and no executor call, and the reconciler never hands the foreign job over' {
            $item = Add-MatrixItem -Case $script:Case
            $job = Add-AsrFakeForeignTestFailover -Service $script:Case.Service -ItemId $item
            $run = Invoke-MatrixProvider -Case $script:Case -ProviderPath $script:ProviderPath
            $run.Error | Should -BeNullOrEmpty
            $stale = @($run.Result.preflight.checks | Where-Object { $_.id -ceq 'stale-test-failover' })
            $stale.Count | Should -Be 1
            $stale[0].state | Should -BeExactly 'unavailable'
            @($run.Result.cleanupRefs) | Should -BeNullOrEmpty
            @(Get-MatrixWriteCall -Case $script:Case) | Should -BeNullOrEmpty
            @(Get-MatrixSpyCall -Case $script:Case) | Should -BeNullOrEmpty
            @(Get-MatrixExecutorCall -Case $script:Case) | Should -BeNullOrEmpty
            Set-AsrFakePhase -Service $script:Case.Service -Phase 'reconcile'
            $reconciled = Invoke-AsrOrphanReconcile -Context $script:Case.Context -VaultId $script:Case.Vault -Now $script:Case.Timeline.Now.AddDays(7)
            @($reconciled.foreign).Count | Should -Be 1
            @($reconciled.removed) | Should -BeNullOrEmpty
            @(Get-MatrixExecutorCall -Case $script:Case) | Should -BeNullOrEmpty
            @(Get-MatrixWriteCall -Case $script:Case) | Should -BeNullOrEmpty
            (Get-ItemSummary -Case $script:Case -ItemId $item).CurrentJobName | Should -BeExactly $job
        }

        It 'fails a ref whose job id is not the pending job (not-proven), cleans nothing, and the handler called directly refuses it with Asr.ProvenanceUnproven' {
            $item = Add-MatrixItem -Case $script:Case
            $job = Add-AsrFakeForeignTestFailover -Service $script:Case.Service -ItemId $item
            $ref = Add-RestoreCleanupRef -Context $script:Case.Context -Kind 'asr-test-failover' -ResourceId $item -Proof @{ jobId = '00000000-0000-0000-0000-00000000000b' }
            $drill = Invoke-MatrixDrillStep -Case $script:Case -Ref @($ref)
            @($drill.failed).Count | Should -Be 1
            $drill.failed[0].reason | Should -BeExactly 'not-proven'
            $drill.failed[0].detail | Should -BeExactly 'job-mismatch'
            @($drill.removed) | Should -BeNullOrEmpty
            @(Get-MatrixCleanupCall -Case $script:Case) | Should -BeNullOrEmpty
            (Get-Thrown { Remove-AsrTestFailoverResource -Ref $ref -Context $script:Case.Context }).FullyQualifiedErrorId | Should -BeExactly 'Asr.ProvenanceUnproven'
            @(Get-MatrixCleanupCall -Case $script:Case) | Should -BeNullOrEmpty -Because 'the handler refused before it sent anything'
            (Get-ItemSummary -Case $script:Case -ItemId $item).CurrentJobName | Should -BeExactly $job
        }
    }

    Context 'the same run id twice, and an item that is already clean' {
        It 'sends no second test failover for one run id: the second call rebuilds its result from the lease and the ref, with no second ref' {
            $item = Add-MatrixItem -Case $script:Case
            $first = Invoke-MatrixProvider -Case $script:Case -ProviderPath $script:ProviderPath
            $second = Invoke-MatrixProvider -Case $script:Case -ProviderPath $script:ProviderPath
            $second.Error | Should -BeNullOrEmpty
            $second.Result.PSObject.Properties['failure'] | Should -BeNullOrEmpty
            @(Get-MatrixStartCall -Case $script:Case).Count | Should -Be 1
            @(Get-MatrixSpyCall -Case $script:Case -Name 'Add-RestoreCleanupRef').Count | Should -Be 1
            @($second.Result.cleanupRefs).Count | Should -Be 1
            (Get-MatrixRefOf -Ref $second.Result.cleanupRefs -ItemId $item).jobId | Should -BeExactly (Get-MatrixRefOf -Ref $first.Result.cleanupRefs -ItemId $item).jobId
            @($second.Result.restoredRefs).Count | Should -Be 1
            @(Get-AsrFakeJob -Service $script:Case.Service -Scenario TestFailover).Count | Should -Be 1
        }

        It 'reports an item that is already clean as skipped, and sends no cleanup for it' {
            $item = Add-MatrixItem -Case $script:Case
            $ref = Add-RestoreCleanupRef -Context $script:Case.Context -Kind 'asr-test-failover' -ResourceId $item -Proof @{ jobId = '00000000-0000-0000-0000-00000000000c' }
            $drill = Invoke-MatrixDrillStep -Case $script:Case -Ref @($ref)
            @($drill.skipped).Count | Should -Be 1
            $drill.skipped[0].reason | Should -BeExactly 'no-pending-test-failover'
            @(Get-MatrixCleanupCall -Case $script:Case) | Should -BeNullOrEmpty
        }
    }

    Context 'the negative controls: each assertion above must be able to fail' {
        It 'control: a cleanup that the service accepts and ignores makes the handler fail with Asr.CleanupNotApplied, the executor report failed, and Assert-AsrNoLeftover throw' {
            $null = Add-MatrixItem -Case $script:Case
            $run = Invoke-MatrixProvider -Case $script:Case -ProviderPath $script:ProviderPath
            Set-AsrFakeBehavior -Service $script:Case.Service -Name Cleanup -Setting @{ Mode = 'ignored' }
            $thrown = Get-Thrown { Remove-AsrTestFailoverResource -Ref $run.Result.cleanupRefs[0] -Context $script:Case.Context }
            $thrown.FullyQualifiedErrorId | Should -BeExactly 'Asr.CleanupNotApplied'
            $drill = Invoke-MatrixDrillStep -Case $script:Case -Ref $run.Result.cleanupRefs
            @($drill.failed).Count | Should -Be 1
            $drill.failed[0].reason | Should -BeExactly 'handler-error'
            @($drill.removed) | Should -BeNullOrEmpty
            (Get-Thrown { Assert-AsrNoLeftover -Context $script:Case.Context -VaultId $script:Case.Vault -RunId $script:Case.Context.RunId }).FullyQualifiedErrorId | Should -BeExactly 'Asr.LeftoverFound'
        }

        It 'control: a leftover that was seeded into the fake is found by Get-AsrTestFailoverLeftover, and Assert-AsrNoLeftover throws for it' {
            $item = Add-MatrixItem -Case $script:Case
            $job = Start-TestFailoverOf -Case $script:Case -ItemId $item
            Start-AsrSleep -Seconds 240
            $machine = @(Get-AsrFakeResource -Service $script:Case.Service -Type 'Microsoft.Compute/virtualMachines')[0]
            $null = Set-AsrRunTags -Context $script:Case.Context -ResourceId $machine.Id -RunId $script:Case.Context.RunId -ExpiresUtc $script:Case.Timeline.Now.AddHours(2)
            $left = @(Get-AsrTestFailoverLeftover -Context $script:Case.Context -VaultId $script:Case.Vault)
            $left.Count | Should -Be 1
            $left[0].Attribution | Should -BeExactly 'owned'
            $left[0].Basis | Should -BeExactly 'tags'
            $left[0].RunId | Should -BeExactly $script:Case.Context.RunId
            $left[0].JobName | Should -BeExactly $job
            $left[0].ResourceIds | Should -Contain $machine.Id
            (Get-Thrown { Assert-AsrNoLeftover -Context $script:Case.Context -VaultId $script:Case.Vault -RunId $script:Case.Context.RunId }).FullyQualifiedErrorId | Should -BeExactly 'Asr.LeftoverFound'
        }

        It 'control: a foreign leftover that was seeded into the fake survives Invoke-AsrOrphanReconcile untouched, and a ref with a wrong job id survives the executor' {
            $item = Add-MatrixItem -Case $script:Case
            $job = Add-AsrFakeForeignTestFailover -Service $script:Case.Service -ItemId $item -Tag @{ team = 'other' }
            Set-AsrFakePhase -Service $script:Case.Service -Phase 'reconcile'
            $reconciled = Invoke-AsrOrphanReconcile -Context $script:Case.Context -VaultId $script:Case.Vault -Now $script:Case.Timeline.Now.AddDays(30)
            @($reconciled.foreign).Count | Should -Be 1
            @($reconciled.removed) | Should -BeNullOrEmpty
            @($reconciled.failed) | Should -BeNullOrEmpty
            @(Get-MatrixCleanupCall -Case $script:Case) | Should -BeNullOrEmpty
            $ref = Add-RestoreCleanupRef -Context $script:Case.Context -Kind 'asr-test-failover' -ResourceId $item -Proof @{ jobId = '00000000-0000-0000-0000-00000000000d' }
            $drill = Invoke-MatrixDrillStep -Case $script:Case -Ref @($ref)
            @($drill.failed).Count | Should -Be 1
            @($drill.removed) | Should -BeNullOrEmpty
            @(Get-MatrixCleanupCall -Case $script:Case) | Should -BeNullOrEmpty
            (Get-ItemSummary -Case $script:Case -ItemId $item).CurrentJobName | Should -BeExactly $job
            @(Get-AsrFakeResource -Service $script:Case.Service -Type 'Microsoft.Compute/virtualMachines').Count | Should -Be 1
        }

        It 'control: a start whose answer is lost while another operator''s job is pending leaves the ref with no job id (an implementation that adopts the pending job fails here)' {
            $item = Add-MatrixItem -Case $script:Case
            $null = Add-AsrFakeFault -Service $script:Case.Service -Method POST -Pattern '/testFailover\z' -Status $null -Effect foreign
            $run = Invoke-MatrixProvider -Case $script:Case -ProviderPath $script:ProviderPath
            $foreign = @(Get-AsrFakeJob -Service $script:Case.Service | Where-Object { $_.Owner -ceq 'foreign' })[0].Name
            (Get-ItemSummary -Case $script:Case -ItemId $item).CurrentJobName | Should -BeExactly $foreign
            (Get-MatrixRefOf -Ref $run.Result.cleanupRefs -ItemId $item).PSObject.Properties['jobId'] | Should -BeNullOrEmpty
            @($run.Result.cleanupRefs | Where-Object { $_.PSObject.Properties['jobId'] -and $_.jobId -ceq $foreign }) | Should -BeNullOrEmpty
        }

        It 'control: a cleanup job that never ends makes the handler throw Asr.CleanupNotFinished at its bound, which a handler with no bound would fail by tripping the cap of the fake clock' {
            $null = Add-MatrixItem -Case $script:Case
            $run = Invoke-MatrixProvider -Case $script:Case -ProviderPath $script:ProviderPath
            Set-AsrFakeBehavior -Service $script:Case.Service -Name Cleanup -Setting @{ Mode = 'never-ends' }
            $wait = [int](Get-AsrModuleConstant -Name AsrCleanupWaitSeconds)
            $before = $script:Case.Timeline.Now
            $thrown = Get-Thrown { Remove-AsrTestFailoverResource -Ref $run.Result.cleanupRefs[0] -Context $script:Case.Context }
            $thrown.FullyQualifiedErrorId | Should -BeExactly 'Asr.CleanupNotFinished'
            $thrown.Exception.SecondsWaited | Should -BeGreaterOrEqual $wait
            ($script:Case.Timeline.Now - $before).TotalSeconds | Should -BeLessThan ($wait + 30)
        }

        It 'control: the same cleanup job through the executor gives failed (handler-error) inside the cap of the fake clock for one executor call' {
            $null = Add-MatrixItem -Case $script:Case
            $run = Invoke-MatrixProvider -Case $script:Case -ProviderPath $script:ProviderPath
            Set-AsrFakeBehavior -Service $script:Case.Service -Name Cleanup -Setting @{ Mode = 'never-ends' }
            $wait = [int](Get-AsrModuleConstant -Name AsrCleanupWaitSeconds)
            $drill = Invoke-MatrixDrillStep -Case $script:Case -Ref $run.Result.cleanupRefs
            $drill.failed[0].reason | Should -BeExactly 'handler-error'
            $call = @(Get-MatrixExecutorCall -Case $script:Case)[0]
            $call.Used | Should -BeLessThan ($wait + 30)
            $call.Used | Should -BeGreaterOrEqual $wait
            @($script:Case.Timeline.Windows).Count | Should -Be 1
        }
    }
}
