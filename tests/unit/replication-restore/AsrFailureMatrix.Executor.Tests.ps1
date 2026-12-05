#Requires -Version 7.4
#Requires -Modules Pester

# The second part of the failure matrix of the replication providers (the "sweeper test"): what the first part (AsrFailureMatrix.Tests.ps1) does not reach.
#   - four cases through the real Invoke-RestoreProvider of the stage-module framework (a job that fails, a timeout, a stuck cleanup, a cleanup that is refused for good) that pin the second cleanup of the framework, which
#     runs with the DEFAULT budgetover every ref that the call recorded;
#   - the migration providers: the handler through the real executor, and the provider cases that only run through the shim of the test support of the optional modules ("shimmed" in the title: through the real client the
#     provider stops at unavailable(target-group)); azure-local-asr has its real-client case only (reads, no write);
#   - the None chain test: the word None that the service writes where no job runs, planted where a job name is read, and what the code does with it;
#   - the result of a successful test failover through the real conversion of the stage-module framework, with the two fixtures of the matrix.
# The service is the stateful fake of tests/replication-restore/AsrServiceFake.psm1; every Azure call goes through a mocked Invoke-ScanAzRest (a default Mock that throws stands behind each one) and the clock is a
# fake one. Every test writes only under $TestDrive.

BeforeDiscovery {
    . (Join-Path $PSScriptRoot '..' '..' 'replication-restore' 'AsrTestSupport.ps1')
    # See AsrReplicationStart.Tests.ps1: this discard tells the discovery rule of tests/unit/meta that $null is no variable that only a run-phase block assigns.
    $null = $null
}

BeforeAll {
    $script:FullMeasurement = @('restore.requested', 'restore.job.started', 'restore.job.completed', 'restore.data.ready', 'restore.job.duration', 'restore.recoverypoint.created', 'restore.recoverypoint.age', 'replication.rpo')
    $script:RepoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..' '..' '..')).Path
    $script:ModuleNamesBefore = @(Get-Module -All | ForEach-Object { $_.Name })
    . (Join-Path $PSScriptRoot '..' '..' 'replication-restore' '_common.ps1')
    . (Join-Path $PSScriptRoot '..' '..' 'replication-restore' 'AsrTestSupport.ps1')
    . (Join-Path $PSScriptRoot '..' '..' 'replication-restore' 'fixtures' 'modules' 'asr-test-failover' 'Support.ps1')
    . (Join-Path $PSScriptRoot '..' '..' 'replication-restore' 'fixtures' 'modules' 'optional' 'Support.ps1')
    . (Join-Path $PSScriptRoot '..' '..' 'replication-restore' 'fixtures' 'matrix' 'failure' 'Support.ps1')
    . (Join-Path $PSScriptRoot '..' '..' 'stage-framework' 'fixtures' 'rbac' 'RbacTestSupport.ps1')
    $script:NoAzure = Enter-NoAzureGuard -Root $TestDrive
    $script:Lib = Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'lib'
    $script:RestoreRoot = Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'stage-modules' 'restore'
    $script:ProviderPath = Join-Path $script:RestoreRoot 'asr-test-failover.ps1'
    $script:MigrationPath = Join-Path $script:RestoreRoot 'migrate-test-migration.ps1'
    $script:AzureLocalPath = Join-Path $script:RestoreRoot 'azure-local-asr.ps1'
    $script:HandlerPath = Join-Path $script:RestoreRoot 'cleanup' 'asr-test-failover.ps1'
    $script:MigrationHandlerPath = Join-Path $script:RestoreRoot 'cleanup' 'asr-test-migration.ps1'
    foreach ($name in @('ScanEngine.Common', 'ForgeRunTag', 'ScanQuery', 'RestoreProvider', 'RestorePreflight', 'RestoreRole', 'StageModule.Common', 'AsrReplication', 'AsrCleanupGuard')) {
        Import-Module (Join-Path $script:Lib "$name.psm1") -ErrorAction Stop
    }
    Import-Module (Join-Path $PSScriptRoot '..' '..' 'replication-restore' 'AsrServiceFake.psm1') -ErrorAction Stop
    . $script:HandlerPath
    . $script:MigrationHandlerPath
    $script:Subscription = Get-AsrTestId -Kind 'subscription'

    function Initialize-MigrationCase {
        # A migration item in the service of the case and the shim of the support of the optional modules that adds the two members that the client does not read yet (the target group and region): the group that
        # the shim names is the one in which the fake creates the machine of a migration item. Returns the id of the item.
        param([Parameter(Mandatory)][pscustomobject]$Case, [string]$Name = 'vm-mig-01')
        $item = Add-MatrixItem -Case $Case -Name $Name -Parameter @{ Template = 'migration' }
        $world = [pscustomobject]@{ State = @{ Target = @{} } }
        $world.State.Target[$item.ToLowerInvariant()] = @{ Group = ('/subscriptions/{0}/resourceGroups/rg-dr-test' -f $script:Subscription); Region = 'eastus' }
        Install-OmTargetShim -World $world
        $item
    }

    function Get-MissingMeasurement {
        # The names of the expected measurements that a converted stage result lacks.
        param([Parameter(Mandatory)][pscustomobject]$Converted, [Parameter(Mandatory)][string[]]$Expected)
        $present = @($Converted.measurements | ForEach-Object { $_.name })
        @($Expected | Where-Object { $present -cnotcontains $_ })
    }

    function Test-NothingLeft {
        # Whether the leftover assertion of the guard passes for the run of the case, read with a context that has no deadline.
        param([Parameter(Mandatory)][pscustomobject]$Case)
        $audit = Get-MatrixAuditContext -Case $Case
        $vault = $Case.Vault
        $runId = [string]$Case.Context.RunId
        $thrown = Get-Thrown { Assert-AsrNoLeftover -Context $audit -VaultId $vault -RunId $runId }
        $null -eq $thrown
    }
}

AfterAll {
    Exit-NoAzureGuard -Saved $script:NoAzure
    Remove-ModuleLoadedSince -Before $script:ModuleNamesBefore -RepoRoot $script:RepoRoot
}

Describe 'the failure matrix through Invoke-RestoreProvider: the second cleanup of the framework' {
    BeforeEach {
        $script:Case = New-MatrixCase
        Install-MatrixMock -Case $script:Case
        Install-MatrixRestoreProviderMock -Case $script:Case
    }

    AfterEach {
        Assert-NoUnmeantUnanswered -Case $script:Case
    }

    It 'raises RestoreProviderError for a job that fails after two cleanups: the finally of the provider removes the test failover, the second finds the ref clean (skipped), and the partial result keeps no ref' {
        $item = Add-MatrixItem -Case $script:Case
        Set-AsrFakeBehavior -Service $script:Case.Service -Name TestFailover -Setting @{ Final = 'Failed'; DurationSeconds = 120 }
        $run = Invoke-MatrixFramework -Case $script:Case
        $run.Result | Should -BeNullOrEmpty
        $run.Error.FullyQualifiedErrorId | Should -BeExactly 'RestoreProviderError'
        $run.Error.Exception.Reason | Should -BeExactly 'job-failed'
        $partial = $run.Error.Exception.Result
        $partial.failure.reason | Should -BeExactly 'job-failed'
        @($partial.cleanupRefs) | Should -BeNullOrEmpty -Because 'the second cleanup found nothing that stayed'
        $executor = @(Get-MatrixExecutorCall -Case $script:Case)
        $executor.Count | Should -Be 2
        @($executor | Where-Object { $_.Site -cne 'RestoreProvider' }) | Should -BeNullOrEmpty
        $executor[0].BudgetSeconds | Should -Be (Get-AsrCleanupBudgetSeconds -RefCount 1) -Because 'the finally of the provider passes the explicit budget'
        @($executor[0].Result.removed).Count | Should -Be 1
        $executor[1].Bound | Should -Not -Contain 'BudgetSeconds' -Because 'the second cleanup of the framework runs with the default budget'
        $executor[1].RefCount | Should -Be 1
        @($executor[1].Result.skipped).Count | Should -Be 1
        $executor[1].Result.skipped[0].reason | Should -BeExactly 'no-pending-test-failover'
        @($executor[1].Result.removed) | Should -BeNullOrEmpty
        @(Get-MatrixCleanupCall -Case $script:Case).Count | Should -Be 1
        (Get-ItemSummary -Case $script:Case -ItemId $item).AllowedOperations | Should -Be @('TestFailover')
        Test-NothingLeft -Case $script:Case | Should -BeTrue
    }

    It 'does the same for a timeout: the handler waited for the in-flight job and cleaned, the second cleanup finds the ref clean' {
        $null = Add-MatrixItem -Case $script:Case
        $run = Invoke-MatrixFramework -Case $script:Case -Option @{ timeoutMinutes = 1 }
        $run.Error.Exception.Reason | Should -BeExactly 'timeout'
        @($run.Error.Exception.Result.cleanupRefs) | Should -BeNullOrEmpty
        $executor = @(Get-MatrixExecutorCall -Case $script:Case)
        $executor.Count | Should -Be 2
        @($executor[0].Result.removed).Count | Should -Be 1
        $executor[1].Bound | Should -Not -Contain 'BudgetSeconds'
        @($executor[1].Result.skipped).Count | Should -Be 1
        @(Get-MatrixCleanupCall -Case $script:Case).Count | Should -Be 1
        Test-NothingLeft -Case $script:Case | Should -BeTrue
    }

    It 'gives a stuck ref a second handler run: a job that outlived the bound of the first run ends inside the second, which removes the test failover and leaves the partial result no ref' {
        $null = Add-MatrixItem -Case $script:Case
        Set-AsrFakeBehavior -Service $script:Case.Service -Name TestFailover -Setting @{ DurationSeconds = 600 }
        $run = Invoke-MatrixFramework -Case $script:Case -Option @{ timeoutMinutes = 1 }
        $run.Error.Exception.Reason | Should -BeExactly 'timeout'
        $partial = $run.Error.Exception.Result
        $partial.failure.detail | Should -BeLike '*The cleanup could not remove item 1 of 1 (handler-error)*' -Because 'the detail is built from the first cleanup, before the second ran'
        @($partial.cleanupRefs) | Should -BeNullOrEmpty -Because 'the second run removed the test failover'
        $executor = @(Get-MatrixExecutorCall -Case $script:Case)
        $executor.Count | Should -Be 2
        $executor[0].Result.failed[0].reason | Should -BeExactly 'handler-error'
        @($executor[0].Result.removed) | Should -BeNullOrEmpty
        @($executor[1].Result.removed).Count | Should -Be 1
        @($executor[1].Result.failed) | Should -BeNullOrEmpty
        @(Get-MatrixCleanupCall -Case $script:Case).Count | Should -Be 1
        Test-NothingLeft -Case $script:Case | Should -BeTrue
    }

    It 'cannot finish a stuck cleanup JOB in its second run: the item now names the cleanup job and the ref names the test failover job, so the ref fails (not-proven) and the partial result keeps it' {
        $item = Add-MatrixItem -Case $script:Case
        $wait = [int](Get-AsrModuleConstant -Name AsrCleanupWaitSeconds)
        Set-AsrFakeBehavior -Service $script:Case.Service -Name TestFailover -Setting @{ Final = 'Failed'; DurationSeconds = 120 }
        Set-AsrFakeBehavior -Service $script:Case.Service -Name Cleanup -Setting @{ DurationSeconds = ($wait + 80) }
        $run = Invoke-MatrixFramework -Case $script:Case
        $run.Error.Exception.Reason | Should -BeExactly 'job-failed'
        $partial = $run.Error.Exception.Result
        $executor = @(Get-MatrixExecutorCall -Case $script:Case)
        $executor.Count | Should -Be 2
        $executor[0].Result.failed[0].reason | Should -BeExactly 'handler-error' -Because 'Asr.CleanupNotFinished'
        $executor[1].Result.failed[0].reason | Should -BeExactly 'not-proven'
        $executor[1].Result.failed[0].detail | Should -BeExactly 'job-mismatch'
        @($partial.cleanupRefs).Count | Should -Be 1 -Because 'the partial result keeps only the refs that stayed'
        $partial.cleanupRefs[0].resourceId | Should -BeExactly $item
        @(Get-MatrixCleanupCall -Case $script:Case).Count | Should -Be 1 -Because 'the second run started no second cleanup'
        $testFailoverJob = @(Get-AsrFakeJob -Service $script:Case.Service -Scenario TestFailover)[0].Name
        $cleanupJob = @(Get-AsrFakeJob -Service $script:Case.Service -Scenario TestFailoverCleanup)[0].Name
        $left = @(Get-AsrTestFailoverLeftover -Context $script:Case.Context -VaultId $script:Case.Vault)
        $left.Count | Should -Be 1
        $left[0].JobName | Should -BeExactly $cleanupJob -Because 'the item names the cleanup job'
        $left[0].JobName | Should -Not -BeExactly $testFailoverJob
        $left[0].Attribution | Should -BeExactly 'foreign' -Because 'the lease names the test failover job and no machine carries the run tags: while the cleanup job runs, the guard cannot attribute the item to the run'
        Start-AsrSleep -Seconds 200
        Test-NothingLeft -Case $script:Case | Should -BeTrue -Because 'the cleanup job ended and cleared the item'
    }

    It 'fails the second run too when the cleanup is refused for good, keeps the ref in the partial result, and the next end-of-drill call removes it once the service works' {
        $item = Add-MatrixItem -Case $script:Case
        Set-AsrFakeBehavior -Service $script:Case.Service -Name TestFailover -Setting @{ Final = 'Failed'; DurationSeconds = 120 }
        $refused = Add-AsrFakeFault -Service $script:Case.Service -Method POST -Pattern '/testFailoverCleanup\z' -Status 403
        $run = Invoke-MatrixFramework -Case $script:Case
        $run.Error.Exception.Reason | Should -BeExactly 'job-failed'
        $partial = $run.Error.Exception.Result
        $executor = @(Get-MatrixExecutorCall -Case $script:Case)
        $executor.Count | Should -Be 2
        $executor[0].Result.failed[0].reason | Should -BeExactly 'handler-error'
        $executor[1].Result.failed[0].reason | Should -BeExactly 'handler-error'
        @($partial.cleanupRefs).Count | Should -Be 1
        $partial.cleanupRefs[0].resourceId | Should -BeExactly $item
        Test-NothingLeft -Case $script:Case | Should -BeFalse
        $refused.Remaining = 0
        $drill = Invoke-MatrixDrillStep -Case $script:Case -Ref $partial.cleanupRefs
        @($drill.removed).Count | Should -Be 1
        Test-NothingLeft -Case $script:Case | Should -BeTrue
    }

    It 'returns the result of a completed call with no executor call and no second cleanup, and the end-of-drill call then removes the test failover' {
        $null = Add-MatrixItem -Case $script:Case
        $run = Invoke-MatrixFramework -Case $script:Case
        $run.Error | Should -BeNullOrEmpty
        $run.Result.PSObject.Properties['failure'] | Should -BeNullOrEmpty
        $run.Result.resolution.chosen | Should -BeExactly 'asr-test-failover'
        @($run.Result.cleanupRefs).Count | Should -Be 1
        @(Get-MatrixExecutorCall -Case $script:Case) | Should -BeNullOrEmpty
        $drill = Invoke-MatrixDrillStep -Case $script:Case -Ref $run.Result.cleanupRefs
        @($drill.removed).Count | Should -Be 1
        Test-NothingLeft -Case $script:Case | Should -BeTrue
    }

    It 'returns the partial result of an unavailable pre-flight without running the provider: no ref, no write, no executor call' {
        $item = Add-MatrixItem -Case $script:Case
        $null = Add-AsrFakeForeignTestFailover -Service $script:Case.Service -ItemId $item
        $run = Invoke-MatrixFramework -Case $script:Case
        $run.Error | Should -BeNullOrEmpty
        @($run.Result.preflight.checks | Where-Object { $_.id -ceq 'stale-test-failover' })[0].state | Should -BeExactly 'unavailable'
        @($run.Result.cleanupRefs) | Should -BeNullOrEmpty
        @(Get-MatrixWriteCall -Case $script:Case) | Should -BeNullOrEmpty
        @(Get-MatrixExecutorCall -Case $script:Case) | Should -BeNullOrEmpty
    }
}

Describe 'the failure matrix for the migration providers: the handler through the real executor, the provider through the shim' {
    BeforeEach {
        $script:Case = New-MatrixCase
        Install-MatrixMock -Case $script:Case
        Install-MatrixSpy -Case $script:Case
    }

    AfterEach {
        Assert-NoUnmeantUnanswered -Case $script:Case
    }

    It 'shimmed: migrate-test-migration hands back the ref with the job name and a machine, and the real executor reaches both functions of the handler: removed once (Remove-AsrTestMigrationResource), then skipped (Test-AsrTestMigrationProvenance)' {
        $item = Initialize-MigrationCase -Case $script:Case
        $run = Invoke-MatrixProvider -Case $script:Case -ProviderPath $script:MigrationPath
        $run.Error | Should -BeNullOrEmpty
        $result = $run.Result
        $result.PSObject.Properties['failure'] | Should -BeNullOrEmpty
        @(Get-MatrixExecutorCall -Case $script:Case) | Should -BeNullOrEmpty -Because 'a completed call keeps its refs'
        @(Get-MatrixStartCall -Case $script:Case -Migration).Count | Should -Be 1
        $job = @(Get-AsrFakeJob -Service $script:Case.Service -Scenario TestMigrate)[0]
        @($result.cleanupRefs).Count | Should -Be 1
        $ref = Get-MatrixRefOf -Ref $result.cleanupRefs -ItemId $item
        $ref.kind | Should -BeExactly 'asr-test-migration'
        $ref.jobId | Should -BeExactly $job.Name
        @($result.findings | Where-Object { $_.id -ceq 'pre-migration-rehearsal' }).Count | Should -Be 1
        @($result.restoredRefs).Count | Should -Be 1
        $result.restoredRefs[0].resourceId | Should -BeLike ('/subscriptions/{0}/resourceGroups/rg-dr-test/providers/Microsoft.Compute/virtualMachines/*' -f $script:Subscription)
        $first = Invoke-MatrixDrillStep -Case $script:Case -Ref $result.cleanupRefs
        @($first.removed).Count | Should -Be 1
        $first.removed[0].reason | Should -BeExactly 'cleaned'
        @(Get-MatrixCleanupCall -Case $script:Case -Migration).Count | Should -Be 1
        $second = Invoke-MatrixDrillStep -Case $script:Case -Ref $result.cleanupRefs
        @($second.skipped).Count | Should -Be 1
        $second.skipped[0].reason | Should -BeExactly 'no-pending-test-migration'
        @(Get-MatrixCleanupCall -Case $script:Case -Migration).Count | Should -Be 1
        @(Get-AsrFakeResource -Service $script:Case.Service) | Should -BeNullOrEmpty
    }

    It 'shimmed: a test migration whose job fails is cleaned by the finally of the provider with the explicit budget, once, and nothing is left' {
        $item = Initialize-MigrationCase -Case $script:Case
        Set-AsrFakeBehavior -Service $script:Case.Service -Name MigrationTest -Setting @{ Final = 'Failed'; DurationSeconds = 120 }
        $run = Invoke-MatrixProvider -Case $script:Case -ProviderPath $script:MigrationPath
        $run.Error | Should -BeNullOrEmpty
        $run.Result.failure.reason | Should -BeExactly 'job-failed'
        $executor = @(Get-MatrixExecutorCall -Case $script:Case)
        $executor.Count | Should -Be 1
        $executor[0].BudgetSeconds | Should -Be (Get-AsrCleanupBudgetSeconds -RefCount 1)
        @($executor[0].Result.removed).Count | Should -Be 1
        @(Get-MatrixCleanupCall -Case $script:Case -Migration).Count | Should -Be 1
        $summary = Get-AsrMigrationItem -Context $script:Case.Context -VaultId $script:Case.Vault -ItemId $item
        $summary.CurrentJobName | Should -BeExactly '' -Because 'the item names no job any more (it lists TestMigrateCleanup even when idle: the quoted sample)'
        $summary.TestMigrateState | Should -BeExactly 'None'
    }

    It 'shimmed: a foreign pending test migration is flagged stale-test-migration, never adopted or cleaned; a ref with another job id is failed (not-proven) by the executor and refused by the handler with Asr.ProvenanceUnproven' {
        $item = Initialize-MigrationCase -Case $script:Case
        $job = Add-AsrFakeForeignTestFailover -Service $script:Case.Service -ItemId $item
        $run = Invoke-MatrixProvider -Case $script:Case -ProviderPath $script:MigrationPath
        $stale = @($run.Result.preflight.checks | Where-Object { $_.id -ceq 'stale-test-migration' })
        $stale.Count | Should -Be 1
        $stale[0].state | Should -BeExactly 'unavailable'
        @($run.Result.cleanupRefs) | Should -BeNullOrEmpty
        @(Get-MatrixWriteCall -Case $script:Case) | Should -BeNullOrEmpty
        $ref = Add-RestoreCleanupRef -Context $script:Case.Context -Kind 'asr-test-migration' -ResourceId $item -Proof @{ jobId = '00000000-0000-0000-0000-00000000000b' }
        $drill = Invoke-MatrixDrillStep -Case $script:Case -Ref @($ref)
        @($drill.failed).Count | Should -Be 1
        $drill.failed[0].reason | Should -BeExactly 'not-proven'
        $drill.failed[0].detail | Should -BeExactly 'job-mismatch'
        (Get-Thrown { Remove-AsrTestMigrationResource -Ref $ref -Context $script:Case.Context }).FullyQualifiedErrorId | Should -BeExactly 'Asr.ProvenanceUnproven'
        @(Get-MatrixCleanupCall -Case $script:Case -Migration) | Should -BeNullOrEmpty
        (Get-AsrMigrationItem -Context $script:Case.Context -VaultId $script:Case.Vault -ItemId $item).CurrentJobName | Should -BeExactly $job
    }

    It 'azure-local-asr, through the real client, reads and writes nothing: the item of the placeholder type reads as another kind, so the module answers unavailable(provider-type-unconfirmed)' {
        $null = Add-MatrixItem -Case $script:Case -Name 'vm-hci-01' -Parameter @{ Template = 'azure-local' }
        $run = Invoke-MatrixProvider -Case $script:Case -ProviderPath $script:AzureLocalPath -Option @{ sourceCloud = 'on-premises' }
        $run.Error | Should -BeNullOrEmpty
        $check = @($run.Result.preflight.checks | Where-Object { $_.id -ceq 'provider-type-unconfirmed' })
        $check.Count | Should -Be 1
        $check[0].state | Should -BeExactly 'unavailable'
        @($run.Result.cleanupRefs) | Should -BeNullOrEmpty
        @($run.Result.restoredRefs) | Should -BeNullOrEmpty
        @(Get-MatrixWriteCall -Case $script:Case) | Should -BeNullOrEmpty
        @(Get-MatrixSpyCall -Case $script:Case) | Should -BeNullOrEmpty
        @(Get-MatrixExecutorCall -Case $script:Case) | Should -BeNullOrEmpty
    }
}

Describe 'the None chain test: the word that the service writes where no job runs, planted where a job name is read' {
    BeforeEach {
        $script:Case = New-MatrixCase
        Install-MatrixMock -Case $script:Case
        Install-MatrixSpy -Case $script:Case
    }

    AfterEach {
        Assert-NoUnmeantUnanswered -Case $script:Case
    }

    It 'in the current scenario of the item (.../replicationJobs/None, the cleanup listed): the item is not pending, the guard finds no leftover, the reconciler hands nothing over, and the handler and the executor say skipped' {
        $item = Add-MatrixItem -Case $script:Case
        Set-AsrFakeBehavior -Service $script:Case.Service -Name TestFailover -Setting @{ Machine = $false }
        $job = Start-TestFailoverOf -Case $script:Case -ItemId $item
        Set-AsrFakeCurrentJob -Service $script:Case.Service -ItemId $item -Scenario TestFailover -JobName None -Pending
        $summary = Get-ItemSummary -Case $script:Case -ItemId $item
        $summary.AllowedOperations | Should -Contain 'TestFailoverCleanup'
        $summary.CurrentJobName | Should -BeExactly '' -Because 'the word None reads as no job'
        foreach ($asked in @('None', $job, '')) {
            $pending = Test-AsrPendingJob -Item $summary -JobId $asked
            $pending.Pending | Should -BeFalse
            $pending.JobMatches | Should -BeFalse
            $pending.CurrentJobName | Should -BeExactly ''
        }
        @(Get-AsrTestFailoverLeftover -Context $script:Case.Context -VaultId $script:Case.Vault) | Should -BeNullOrEmpty
        Set-AsrFakePhase -Service $script:Case.Service -Phase 'reconcile'
        $reconciled = Invoke-AsrOrphanReconcile -Context $script:Case.Context -VaultId $script:Case.Vault -Now $script:Case.Timeline.Now.AddDays(30)
        @($reconciled.removed) | Should -BeNullOrEmpty
        @($reconciled.failed) | Should -BeNullOrEmpty
        @($reconciled.held) | Should -BeNullOrEmpty
        @($reconciled.foreign) | Should -BeNullOrEmpty
        @(Get-MatrixExecutorCall -Case $script:Case -Site AsrCleanupGuard) | Should -BeNullOrEmpty
        $ref = Add-RestoreCleanupRef -Context $script:Case.Context -Kind 'asr-test-failover' -ResourceId $item -Proof @{ jobId = $job }
        (Remove-AsrTestFailoverResource -Ref $ref -Context $script:Case.Context).state | Should -BeExactly 'skipped'
        $drill = Invoke-MatrixDrillStep -Case $script:Case -Ref @($ref)
        @($drill.skipped).Count | Should -Be 1
        $drill.skipped[0].reason | Should -BeExactly 'no-pending-test-failover'
        @(Get-MatrixCleanupCall -Case $script:Case) | Should -BeNullOrEmpty
        Test-NothingLeft -Case $script:Case | Should -BeTrue
    }

    It 'in a lease (Write-AsrLease -JobName None passes the name pattern): the lease claims no pending job, so another operator''s test failover stays foreign, stale for the next run, and untouched by the reconciler' {
        $item = Add-MatrixItem -Case $script:Case
        $job = Add-AsrFakeForeignTestFailover -Service $script:Case.Service -ItemId $item -NoMachine
        $now = $script:Case.Timeline.Now
        $lease = Write-AsrLease -Context $script:Case.Context -ItemId $item -StartRequestedUtc $now -ExpiresUtc $now.AddHours(2) -JobName None
        $lease.JobName | Should -BeExactly 'None'
        $left = @(Get-AsrTestFailoverLeftover -Context $script:Case.Context -VaultId $script:Case.Vault)
        $left.Count | Should -Be 1
        $left[0].Attribution | Should -BeExactly 'foreign'
        $left[0].JobName | Should -BeExactly $job
        $run = Invoke-MatrixProvider -Case $script:Case -ProviderPath $script:ProviderPath
        @($run.Result.preflight.checks | Where-Object { $_.id -ceq 'stale-test-failover' })[0].state | Should -BeExactly 'unavailable' -Because 'the lease names None and not the pending job'
        @(Get-MatrixWriteCall -Case $script:Case) | Should -BeNullOrEmpty
        Set-AsrFakePhase -Service $script:Case.Service -Phase 'reconcile'
        $reconciled = Invoke-AsrOrphanReconcile -Context $script:Case.Context -VaultId $script:Case.Vault -Now $now.AddDays(30)
        @($reconciled.foreign).Count | Should -Be 1
        @($reconciled.removed) | Should -BeNullOrEmpty
        @(Get-MatrixCleanupCall -Case $script:Case) | Should -BeNullOrEmpty
    }

    It 'in a lease of an idle item: the provider reads it as a named lease whose job is no longer pending (start-failed, as the code does), and sends no start' {
        $item = Add-MatrixItem -Case $script:Case
        $now = $script:Case.Timeline.Now
        $null = Write-AsrLease -Context $script:Case.Context -ItemId $item -StartRequestedUtc $now -ExpiresUtc $now.AddHours(2) -JobName None
        $run = Invoke-MatrixProvider -Case $script:Case -ProviderPath $script:ProviderPath
        $run.Error | Should -BeNullOrEmpty
        $run.Result.failure.reason | Should -BeExactly 'start-failed'
        $run.Result.failure.detail | Should -BeLike '*no longer pending*'
        @(Get-MatrixStartCall -Case $script:Case) | Should -BeNullOrEmpty
        @(Get-MatrixSpyCall -Case $script:Case -Name 'Set-RestoreCleanupProof') | Should -BeNullOrEmpty
        $executor = @(Get-MatrixExecutorCall -Case $script:Case)
        @($executor[0].Result.skipped).Count | Should -Be 1
    }

    It 'as the jobId of a ref: None never proves a pending test failover (failed, not-proven), the handler refuses it with Asr.ProvenanceUnproven, and over an idle item the executor says skipped' {
        $item = Add-MatrixItem -Case $script:Case
        $other = Add-MatrixItem -Case $script:Case -Name 'vm-app-02'
        $null = Add-AsrFakeForeignTestFailover -Service $script:Case.Service -ItemId $item -NoMachine
        $pendingRef = Add-RestoreCleanupRef -Context $script:Case.Context -Kind 'asr-test-failover' -ResourceId $item -Proof @{ jobId = 'None' }
        $idleRef = Add-RestoreCleanupRef -Context $script:Case.Context -Kind 'asr-test-failover' -ResourceId $other -Proof @{ jobId = 'None' }
        $drill = Invoke-MatrixDrillStep -Case $script:Case -Ref @($pendingRef, $idleRef)
        @($drill.failed).Count | Should -Be 1
        $drill.failed[0].resourceId | Should -BeExactly $item
        $drill.failed[0].reason | Should -BeExactly 'not-proven'
        $drill.failed[0].detail | Should -BeExactly 'job-mismatch'
        @($drill.skipped).Count | Should -Be 1
        $drill.skipped[0].resourceId | Should -BeExactly $other
        (Get-Thrown { Remove-AsrTestFailoverResource -Ref $pendingRef -Context $script:Case.Context }).FullyQualifiedErrorId | Should -BeExactly 'Asr.ProvenanceUnproven'
        @(Get-MatrixCleanupCall -Case $script:Case) | Should -BeNullOrEmpty
    }

    It 'over a machine that the run tagged: None hides the test failover from the guard (nothing is pending) and the executor says skipped, but Assert-AsrNoLeftover still finds the tagged machine as a resource of the run' {
        $item = Add-MatrixItem -Case $script:Case
        $run = Invoke-MatrixProvider -Case $script:Case -ProviderPath $script:ProviderPath
        $run.Result.PSObject.Properties['failure'] | Should -BeNullOrEmpty
        Set-AsrFakeCurrentJob -Service $script:Case.Service -ItemId $item -Scenario TestFailover -JobName None -Pending
        @(Get-AsrTestFailoverLeftover -Context $script:Case.Context -VaultId $script:Case.Vault) | Should -BeNullOrEmpty
        $drill = Invoke-MatrixDrillStep -Case $script:Case -Ref $run.Result.cleanupRefs
        @($drill.skipped).Count | Should -Be 1
        @($drill.removed) | Should -BeNullOrEmpty
        @(Get-MatrixCleanupCall -Case $script:Case) | Should -BeNullOrEmpty
        $thrown = Get-Thrown { Assert-AsrNoLeftover -Context (Get-MatrixAuditContext -Case $script:Case) -VaultId $script:Case.Vault -RunId $script:Case.Context.RunId }
        $thrown.FullyQualifiedErrorId | Should -BeExactly 'Asr.LeftoverFound'
        @($thrown.Exception.Items | Where-Object { $_ -like 'resource-*' }).Count | Should -Be 1 -Because 'the tagged machine is found by its tags, not through a job name'
        @($thrown.Exception.Items | Where-Object { $_ -like 'leftover-*' }) | Should -BeNullOrEmpty
    }
}

Describe 'the result of a successful test failover through the real conversion of the stage-module framework, with the two fixtures of the matrix' {
    BeforeEach {
        $script:Case = New-MatrixCase
        Install-MatrixMock -Case $script:Case
        Install-MatrixSpy -Case $script:Case
    }

    AfterEach {
        Assert-NoUnmeantUnanswered -Case $script:Case
    }

    It 'a Succeeded job with an end time gives the full list of measurements with their canonical units and the test machine as a restored ref, and a result that lacks one timing fails the same check (the negative control)' {
        $null = Add-MatrixItem -Case $script:Case
        Set-AsrFakeBehavior -Service $script:Case.Service -Name TestFailover -Setting @{ Final = 'Succeeded'; DurationSeconds = 300 }
        $run = Invoke-MatrixProvider -Case $script:Case -ProviderPath $script:ProviderPath
        $result = $run.Result
        $result.PSObject.Properties['failure'] | Should -BeNullOrEmpty
        $converted = ConvertTo-RestoreModuleResult -Result $result -Mode advisory
        @(Get-MissingMeasurement -Converted $converted -Expected $script:FullMeasurement) | Should -BeNullOrEmpty
        foreach ($measurement in @($converted.measurements)) {
            $row = Get-CanonicalMeasurementName -Name $measurement.name
            $row | Should -Not -BeNullOrEmpty -Because "$($measurement.name) is canonical"
            $measurement.unit | Should -BeExactly $row.Unit
        }
        @($result.restoredRefs).Count | Should -Be 1
        $machine = $result.restoredRefs[0]
        $machine.kind | Should -BeExactly 'vm'
        $machine.shape | Should -BeExactly 'vm-disk'
        $machine.resourceId | Should -BeLike ('/subscriptions/{0}/resourceGroups/rg-dr-test/providers/Microsoft.Compute/virtualMachines/*' -f $script:Subscription) -Because 'the machine lies in the recovery group that target-group named'
        $machine.PSObject.Properties['sourceVaultId'] | Should -BeNullOrEmpty -Because 'the test failover creates the machine; no backup vault restored it'
        $mutated = $result.PSObject.Copy()
        $mutated.jobCompletedAt = $null
        $lacking = ConvertTo-RestoreModuleResult -Result $mutated -Mode advisory
        @(Get-MissingMeasurement -Converted $lacking -Expected $script:FullMeasurement) | Should -Not -BeNullOrEmpty -Because 'a fixture that lacks one timing must fail the check'
    }

    It 'a Suspended hand-over gives the list without restore.job.completed and restore.job.duration (asserted absent), and everything else of the list' {
        $null = Add-MatrixItem -Case $script:Case
        $run = Invoke-MatrixProvider -Case $script:Case -ProviderPath $script:ProviderPath
        $result = $run.Result
        $result.PSObject.Properties['failure'] | Should -BeNullOrEmpty
        $result.jobCompletedAt | Should -BeNullOrEmpty -Because 'a job that waits suspended has no end time'
        $converted = ConvertTo-RestoreModuleResult -Result $result -Mode advisory
        $names = @($converted.measurements | ForEach-Object { $_.name })
        $names | Should -Not -Contain 'restore.job.completed'
        $names | Should -Not -Contain 'restore.job.duration'
        @(Get-MissingMeasurement -Converted $converted -Expected @($script:FullMeasurement | Where-Object { $_ -cne 'restore.job.completed' -and $_ -cne 'restore.job.duration' })) | Should -BeNullOrEmpty
        foreach ($measurement in @($converted.measurements)) { $measurement.unit | Should -BeExactly (Get-CanonicalMeasurementName -Name $measurement.name).Unit }
        @($result.restoredRefs).Count | Should -Be 1
        $result.restoredRefs[0].PSObject.Properties['sourceVaultId'] | Should -BeNullOrEmpty
    }
}
