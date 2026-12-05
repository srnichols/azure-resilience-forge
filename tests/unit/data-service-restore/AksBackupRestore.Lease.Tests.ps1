#Requires -Version 7.4
#Requires -Modules Pester

# The restore lease of aks-backup-restore (src/scripts/dr-pipeline/stage-modules/restore/aks-backup-restore.ps1). A restore request is not idempotent: sent twice it starts
# two restores, and a second call for one run is given a fresh context that holds none of the refs of the first. The provider therefore takes the lease of the azure-backup-restore providers (Get-RestoreLease and
# Set-RestoreLease of lib/AzureBackupRest.psm1, imported and never copied) before its one restore POST, and decides from it BEFORE the role grants: a second call for one run, on a new context that shares
# the artifacts folder, reads the lease, gives no role, sends no request, and goes on from the job that the first call started (or looks for it). Everything here is a SYNTHETIC world (the world of
# AksBackupRestore.Tests.ps1); nothing was validated against a service.
#
# The world is held once: the top-level BeforeAll of AksBackupRestore.Tests.ps1 (the stateful world on the strict fake of az, the context, the call of the provider) is read from that file by its syntax
# tree and run here, so that this file needs no copy of it. The lease functions run for real against folders of $TestDrive; the only seam that a test replaces is the write of the lease file, as the
# tests of the azure-backup-restore providers do.

BeforeAll {
    $mainTests = Join-Path $PSScriptRoot 'AksBackupRestore.Tests.ps1'
    $mainAst = [System.Management.Automation.Language.Parser]::ParseFile($mainTests, [ref]$null, [ref]$null)
    $setup = @($mainAst.EndBlock.Statements | Where-Object { $_ -is [System.Management.Automation.Language.PipelineAst] -and $_.PipelineElements[0] -is [System.Management.Automation.Language.CommandAst] -and $_.PipelineElements[0].GetCommandName() -ceq 'BeforeAll' })
    if ($setup.Count -ne 1) { throw 'AksBackupRestore.Tests.ps1 has to hold exactly one top-level BeforeAll: it is the world of this file.' }
    . $setup[0].PipelineElements[0].CommandElements[1].ScriptBlock.GetScriptBlock()
    Import-Module (Join-Path $script:Lib 'AzureBackupRest.psm1') -ErrorAction Stop

    function Get-Lease {
        param([Parameter(Mandatory)][pscustomobject]$Context)
        Get-RestoreLease -Context $Context -Provider 'aks-backup-restore' -Key $script:ClusterId
    }

    function Set-TestLease {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'A helper of a test that writes one lease into $TestDrive.')]
        param([Parameter(Mandatory)][pscustomobject]$Context, [Parameter(Mandatory)][string]$State, [string]$JobId, [string]$VaultId = $script:VaultId, [datetime]$At = ([datetime]::UtcNow.AddMinutes(-2)))
        $argument = @{ Context = $Context; Provider = 'aks-backup-restore'; Key = $script:ClusterId; State = $State; RequestedAt = $At; VaultId = $VaultId }
        if ($JobId -ne '') { $argument['JobId'] = $JobId }
        [void](Set-RestoreLease @argument)
    }

    # A second call for the run: a new context that shares the artifacts folder of the first, over the same world.
    function New-NextRun {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'A helper of a test that builds an object in memory.')]
        param([Parameter(Mandatory)][pscustomobject]$Run)
        [pscustomobject]@{ Context = (New-Context -Option $Run.Option -ArtifactsDir $Run.Context.ArtifactsDir); World = $Run.World; Option = $Run.Option }
    }

    # The words of the writes of the world after the first $Skip of them, in order.
    function Get-WriteWordAfter {
        param([Parameter(Mandatory)][pscustomobject]$World, [int]$Skip = 0)
        @(Get-WriteCall -World $World) | Select-Object -Skip $Skip | ForEach-Object { '{0} {1}' -f $_.Method, (Get-WriteWord -Path $_.Path) }
    }

    function Add-StoredJob {
        param([Parameter(Mandatory)][pscustomobject]$World, [string]$Name = 'job-restore-0001')
        $key = '{0}/backupjobs/{1}' -f $script:VaultId.ToLowerInvariant(), $Name
        $World.Store[$key] = @{ id = ('{0}/backupJobs/{1}' -f $script:VaultId, $Name); name = $Name; type = 'Microsoft.DataProtection/backupVaults/backupJobs'; properties = @{ operationCategory = 'Restore'; status = 'InProgress'; startTime = [datetime]::UtcNow.AddMinutes(-1).ToString('o', [System.Globalization.CultureInfo]::InvariantCulture); dataSourceName = 'aks-src' } }
    }
}

AfterAll {
    Restore-DataRestoreExitCodeState -State $script:ExitCodeBefore
    Exit-OfflineEnvironment -State $script:NoAzure
    Remove-DataRestoreModuleSince -State $script:ModuleState
}

Describe 'aks-backup-restore: the restore lease of a first call' {

    BeforeEach {
        Mock Start-Sleep -ModuleName RestoreProvider { }
        Mock Start-Sleep -ModuleName DataServiceRestore.Common { }
        Mock Start-Sleep -ModuleName RestoreRole { }
    }

    It 'writes requested before the restore request: when the answer of the request is lost the lease is requested, with the vault and the instant of the request and no job' {
        $run = New-AksRun -Setting @{ FailPost = '/restore' }
        $before = [datetime]::UtcNow
        $answer = Invoke-AksProvider -Run $run
        $after = [datetime]::UtcNow
        $answer.Error | Should -BeNullOrEmpty -Because "$($answer.Error)"
        $answer.Result.failure.reason | Should -BeExactly 'engine-error'
        @($run.World.Posts).Count | Should -Be 1
        $lease = Get-Lease -Context $run.Context
        $lease | Should -Not -BeNullOrEmpty -Because 'the lease is written before the request, so a request that never answered leaves it'
        $lease.State | Should -BeExactly 'requested'
        $lease.JobId | Should -BeNullOrEmpty
        $lease.VaultId | Should -BeExactly $script:VaultId
        $lease.RequestedAt | Should -BeGreaterOrEqual $before.AddSeconds(-1)
        $lease.RequestedAt | Should -BeLessOrEqual $after.AddSeconds(1)
    }

    It 'completes the lease of a completed restore: the job NAME and never its id, the vault, and the instant that the result names' {
        $run = New-AksRun
        $answer = Invoke-AksProvider -Run $run
        $answer.Result.PSObject.Properties['failure'] | Should -BeNullOrEmpty -Because (Get-CallSummary -World $run.World)
        @($run.World.Posts).Count | Should -Be 1
        $lease = Get-Lease -Context $run.Context
        $lease.State | Should -BeExactly 'completed'
        $lease.JobId | Should -BeExactly 'job-restore-0001' -Because 'the lease holds the name of the job, and a job id that is a path is not a job name'
        $lease.VaultId | Should -BeExactly $script:VaultId
        $lease.RequestedAt.ToString("yyyy-MM-dd'T'HH:mm:ss'Z'", [System.Globalization.CultureInfo]::InvariantCulture) | Should -BeExactly $answer.Result.requestedAt
    }

    It 'writes no lease and sends no request under -WhatIf' {
        $run = New-AksRun
        $answer = Invoke-AksProvider -Run $run -Preview
        $answer.Error | Should -BeNullOrEmpty -Because "$($answer.Error)"
        @($run.World.Posts).Count | Should -Be 0
        Test-Path -LiteralPath $run.Context.ArtifactsDir | Should -BeFalse
        Get-Lease -Context $run.Context | Should -BeNullOrEmpty
    }

    It 'runs as before when the context has no artifacts folder (<Case>): no lease is written and a second call sends the request again (the degradation is pinned)' -ForEach @(
        @{ Case = 'an empty folder'; Dir = '' }
        @{ Case = 'a folder that is not a full path'; Dir = 'lease-relative' }
    ) {
        $before = @(Get-ChildItem -LiteralPath $TestDrive -Recurse -Filter 'restore-lease-*' -ErrorAction SilentlyContinue).Count
        $run = New-AksRun
        $run.Context.ArtifactsDir = $Dir
        [void](Invoke-AksProvider -Run $run)
        $next = New-NextRun -Run $run
        $next.Context.ArtifactsDir = $Dir
        $again = Invoke-AksProvider -Run $next
        $again.Result.PSObject.Properties['failure'] | Should -BeNullOrEmpty -Because (Get-CallSummary -World $run.World)
        @($run.World.Posts).Count | Should -Be 2
        @(Get-ChildItem -LiteralPath $TestDrive -Recurse -Filter 'restore-lease-*' -ErrorAction SilentlyContinue).Count | Should -Be $before -Because 'no lease file is written anywhere'
        Test-Path -LiteralPath (Join-Path (Get-Location).Path 'lease-relative') | Should -BeFalse -Because 'a relative folder is never created'
    }

    It 'stops before the request, with engine-error, when the lease cannot be written: nothing is sent, no lease is left, and the roles that were given are revoked' {
        Mock Start-Sleep {} -ModuleName AzureBackupRest
        Mock Write-RestoreLeaseFile -ModuleName AzureBackupRest -MockWith { throw [System.IO.IOException]::new('held for a moment by a scanner') }
        $run = New-AksRun
        $answer = Invoke-AksProvider -Run $run
        $answer.Error | Should -BeNullOrEmpty -Because "$($answer.Error)"
        $answer.Result.failure.reason | Should -BeExactly 'engine-error'
        $answer.Result.failure.detail | Should -Match 'IOException'
        @($run.World.Posts).Count | Should -Be 0
        Get-Lease -Context $run.Context | Should -BeNullOrEmpty
        $words = @(Get-WriteSummary -World $run.World)
        @($words | Where-Object { $_ -ceq 'POST restore' }).Count | Should -Be 0
        @($words | Where-Object { $_ -ceq 'PUT roleAssignment' }).Count | Should -Be @($words | Where-Object { $_ -ceq 'DELETE roleAssignment' }).Count -Because 'every role that was given is revoked'
    }

    It 'keeps the result when a lease cannot be written after the request: the call completes, the lease stays requested, and the next call finds the job and sends nothing' {
        Mock Start-Sleep {} -ModuleName AzureBackupRest
        Mock Write-RestoreLeaseFile -ModuleName AzureBackupRest -MockWith { if ($Text -match '"state":\s*"(accepted|completed)"') { throw [System.IO.IOException]::new('held for a moment by a scanner') }; [System.IO.File]::WriteAllText($Path, $Text, [System.Text.Encoding]::ASCII) }
        $run = New-AksRun
        $first = Invoke-AksProvider -Run $run
        $first.Result.PSObject.Properties['failure'] | Should -BeNullOrEmpty -Because (Get-CallSummary -World $run.World)
        (Get-Lease -Context $run.Context).State | Should -BeExactly 'requested'
        $second = Invoke-AksProvider -Run (New-NextRun -Run $run)
        $second.Result.PSObject.Properties['failure'] | Should -BeNullOrEmpty -Because (Get-CallSummary -World $run.World)
        @($run.World.Posts).Count | Should -Be 1 -Because 'the lease that stayed requested made the second call look for the job instead of sending the request'
    }
}

Describe 'aks-backup-restore: a second call for one run on a new context that shares the artifacts folder' {

    BeforeEach {
        Mock Start-Sleep -ModuleName RestoreProvider { }
        Mock Start-Sleep -ModuleName DataServiceRestore.Common { }
        Mock Start-Sleep -ModuleName RestoreRole { }
    }

    It 'sends no restore POST, gives no role, completes, and hands over the same refs and the same result as the first call' {
        $run = New-AksRun
        $first = Invoke-AksProvider -Run $run
        $first.Result.PSObject.Properties['failure'] | Should -BeNullOrEmpty -Because (Get-CallSummary -World $run.World)
        $writes = @(Get-WriteCall -World $run.World).Count
        $grants = @(Get-RoleGrant -World $run.World).Count
        $next = New-NextRun -Run $run
        $second = Invoke-AksProvider -Run $next
        $second.Error | Should -BeNullOrEmpty -Because "$($second.Error)"
        $second.Result.PSObject.Properties['failure'] | Should -BeNullOrEmpty -Because (Get-CallSummary -World $run.World)
        @($run.World.Posts).Count | Should -Be 1
        $after = @(Get-WriteWordAfter -World $run.World -Skip $writes)
        @($after | Where-Object { $_ -match 'restore|roleAssignment' }).Count | Should -Be 0 -Because "the second call wrote: $($after -join ', ')"
        @(Get-RoleGrant -World $run.World).Count | Should -Be $grants
        (@($second.Result.cleanupRefs | ForEach-Object { '{0}|{1}' -f $_.kind, $_.resourceId }) -join ',') | Should -BeExactly (@($first.Result.cleanupRefs | ForEach-Object { '{0}|{1}' -f $_.kind, $_.resourceId }) -join ',')
        @($second.Result.restoredRefs).Count | Should -Be 1
        $second.Result.restoredRefs[0].resourceId | Should -BeExactly $first.Result.restoredRefs[0].resourceId
        $second.Result.requestedAt | Should -BeExactly $first.Result.requestedAt -Because 'the instant of the request is the one in the lease'
        (Get-Lease -Context $next.Context).State | Should -BeExactly 'completed'
    }

    It 'keeps the adopted cluster and storage refs off an incomplete NEW-context cleanup when a later step fails' {
        $run = New-AksRun
        $first = Invoke-AksProvider -Run $run
        $first.Result.PSObject.Properties['failure'] | Should -BeNullOrEmpty -Because (Get-CallSummary -World $run.World)
        $next = New-NextRun -Run $run
        @($next.Context.Restore.CleanupRefs).Count | Should -Be 0 -Because 'the new context starts without the first call''s refs'
        $run.World.Settings.FailPut = '/providers/Microsoft\.KubernetesConfiguration/extensions/'
        $second = Invoke-AksProvider -Run $next
        $second.Result.failure.reason | Should -BeExactly 'engine-error'
        @(Get-PutOf -World $run.World -Word 'cluster').Count | Should -Be 1 -Because 'the second call adopts the cluster of the first call'
        @(Get-PutOf -World $run.World -Word 'extaccount').Count | Should -Be 1 -Because 'the second call adopts the extension storage of the first call'
        $adoptedId = @($script:ClusterId, $script:ExtAccountId)
        @($run.World.Deletes | Where-Object { $adoptedId -icontains $_.Path }).Count | Should -Be 0 -Because 'an incomplete retry does not delete resources adopted from the completed first call'
        @($next.Context.Restore.CleanupRefs).Count | Should -Be 2 -Because 'adopted refs are retained for handover'
        @($second.Result.cleanupRefs | Where-Object { $adoptedId -icontains $_.resourceId }).Count | Should -Be 2
        $run.World.Store.ContainsKey($script:ClusterId.ToLowerInvariant()) | Should -BeTrue
        $run.World.Store.ContainsKey($script:ExtAccountId.ToLowerInvariant()) | Should -BeTrue
    }

    It 'hands adopted cluster and storage refs through Invoke-RestoreProvider without the shared cleanup deleting them' {
        $run = New-AksRun
        $first = Invoke-AksProvider -Run $run
        $first.Result.PSObject.Properties['failure'] | Should -BeNullOrEmpty -Because (Get-CallSummary -World $run.World)
        $next = New-NextRun -Run $run
        $next.World.Settings.FailPut = '/providers/Microsoft\.KubernetesConfiguration/extensions/'
        $plan = [pscustomobject]@{ chosen = 'aks-backup-restore'; chosenKind = 'native'; skipped = @() }
        $thrown = $null
        Push-Location -LiteralPath $TestDrive
        try { [void](Invoke-RestoreProvider -Plan $plan -Context $next.Context -ProviderRoot $script:RestoreFolder) }
        catch { $thrown = $_ }
        finally { Pop-Location }
        $thrown.FullyQualifiedErrorId | Should -BeExactly 'RestoreProviderError'
        $thrown.Exception.Reason | Should -BeExactly 'engine-error'
        $refs = @($thrown.Exception.Result.cleanupRefs)
        @($refs).Count | Should -Be 2
        @($refs | Where-Object { [bool]$_.adopted }).Count | Should -Be 2
        $adoptedId = @($script:ClusterId, $script:ExtAccountId)
        @($run.World.Deletes | Where-Object { $adoptedId -icontains $_.Path }).Count | Should -Be 0 -Because 'the shared cleanup cannot remove resources adopted from the first call'
        $run.World.Store.ContainsKey($script:ClusterId.ToLowerInvariant()) | Should -BeTrue
        $run.World.Store.ContainsKey($script:ExtAccountId.ToLowerInvariant()) | Should -BeTrue
    }

    It 'follows the job that a requested lease leads to, with no second request and no role: the lease becomes accepted and then completed' {
        $run = New-AksRun -Setting @{ DeadlineAfterPost = $true }
        $first = Invoke-AksProvider -Run $run
        $first.Result.failure.reason | Should -BeExactly 'timeout'
        $requested = Get-Lease -Context $run.Context
        $requested.State | Should -BeExactly 'requested'
        $run.World.Settings.DeadlineAfterPost = $false
        $writes = @(Get-WriteCall -World $run.World).Count
        $grants = @(Get-RoleGrant -World $run.World).Count
        $next = New-NextRun -Run $run
        $second = Invoke-AksProvider -Run $next
        $second.Result.PSObject.Properties['failure'] | Should -BeNullOrEmpty -Because (Get-CallSummary -World $run.World)
        @($run.World.Posts).Count | Should -Be 1
        @(Get-RoleGrant -World $run.World).Count | Should -Be $grants -Because 'a call that sends no request gives no role'
        @(Get-WriteWordAfter -World $run.World -Skip $writes | Where-Object { $_ -match 'roleAssignment|restore' }).Count | Should -Be 0
        $lease = Get-Lease -Context $next.Context
        $lease.State | Should -BeExactly 'completed'
        $lease.JobId | Should -BeExactly 'job-restore-0001'
        $lease.RequestedAt | Should -Be $requested.RequestedAt -Because 'the instant of the first request is kept'
    }

    It 'ends in engine-error with no request, no role and the lease unchanged when a requested lease has no job in the vault' {
        $run = New-AksRun -Setting @{ FailPost = '/restore' }
        [void](Invoke-AksProvider -Run $run)
        $run.World.Settings.FailPost = ''
        $before = Get-Lease -Context $run.Context
        $grants = @(Get-RoleGrant -World $run.World).Count
        $second = Invoke-AksProvider -Run (New-NextRun -Run $run)
        $second.Result.failure.reason | Should -BeExactly 'engine-error'
        $second.Result.failure.detail | Should -Match 'No restore job of the vault started after the request'
        @($run.World.Posts).Count | Should -Be 1
        @(Get-RoleGrant -World $run.World).Count | Should -Be $grants
        $after = Get-Lease -Context $run.Context
        $after.State | Should -BeExactly 'requested'
        $after.RequestedAt | Should -Be $before.RequestedAt
        $after.JobId | Should -BeNullOrEmpty
    }

    It 'ends in engine-error with no request and the lease unchanged when a requested lease has two jobs that could be its own' {
        $run = New-AksRun -Setting @{ DeadlineAfterPost = $true; ExtraRestoreJobs = 1 }
        $first = Invoke-AksProvider -Run $run
        $first.Result.failure.reason | Should -BeExactly 'timeout'
        $run.World.Settings.DeadlineAfterPost = $false
        $second = Invoke-AksProvider -Run (New-NextRun -Run $run)
        $second.Result.failure.reason | Should -BeExactly 'engine-error'
        $second.Result.failure.detail | Should -Match 'More than one restore job of the vault started after the request'
        @($run.World.Posts).Count | Should -Be 1
        (Get-Lease -Context $run.Context).State | Should -BeExactly 'requested'
    }

    It 'ends in engine-error with no request and no role, and the lease unchanged, when the job of an accepted lease ended Failed' {
        $run = New-AksRun -Setting @{ JobStatuses = @('Failed') }
        Set-TestLease -Context $run.Context -State 'accepted' -JobId 'job-restore-0001'
        Add-StoredJob -World $run.World
        $answer = Invoke-AksProvider -Run $run
        $answer.Result.failure.reason | Should -BeExactly 'engine-error'
        $answer.Result.failure.detail | Should -Match 'status Failed'
        @($run.World.Posts).Count | Should -Be 0
        @(Get-RoleGrant -World $run.World).Count | Should -Be 0 -Because 'no role is given for a request that is not sent'
        $lease = Get-Lease -Context $run.Context
        $lease.State | Should -BeExactly 'accepted'
        $lease.JobId | Should -BeExactly 'job-restore-0001'
    }

    It 'frees the lease when the service refuses the request with <Status>, so that a retry sends exactly one request' -ForEach @(
        @{ Status = 400 }, @{ Status = 403 }, @{ Status = 409 }
    ) {
        $run = New-AksRun -Setting @{ FailPost = '/restore'; FailStatus = $Status; FailCode = 'Refused' }
        $first = Invoke-AksProvider -Run $run
        $first.Result.PSObject.Properties['failure'] | Should -Not -BeNullOrEmpty
        (Get-Lease -Context $run.Context).State | Should -BeExactly 'abandoned'
        $run.World.Settings.FailPost = ''
        $second = Invoke-AksProvider -Run (New-NextRun -Run $run)
        $second.Result.PSObject.Properties['failure'] | Should -BeNullOrEmpty -Because (Get-CallSummary -World $run.World)
        @($run.World.Posts).Count | Should -Be 2 -Because 'one refused request and one retry'
        (Get-Lease -Context $run.Context).State | Should -BeExactly 'completed'
    }

    It 'keeps the lease requested when the answer of the request is lost (<Status>), and the next call sends no request' -ForEach @(
        @{ Status = 500 }, @{ Status = 503 }, @{ Status = 408 }
    ) {
        $run = New-AksRun -Setting @{ FailPost = '/restore'; FailStatus = $Status; FailCode = 'Lost' }
        $first = Invoke-AksProvider -Run $run
        $first.Result.failure.reason | Should -BeExactly 'engine-error'
        (Get-Lease -Context $run.Context).State | Should -BeExactly 'requested'
        $run.World.Settings.FailPost = ''
        $second = Invoke-AksProvider -Run (New-NextRun -Run $run)
        $second.Result.failure.reason | Should -BeExactly 'engine-error'
        @($run.World.Posts).Count | Should -Be 1 -Because 'a lost answer proves nothing, so no second request is sent for the run'
        (Get-Lease -Context $run.Context).State | Should -BeExactly 'requested'
    }

    It 'honours no lease of another vault: the request is sent and the lease is written for this vault' {
        $run = New-AksRun
        Set-TestLease -Context $run.Context -State 'accepted' -JobId 'job-restore-0009' -VaultId ($script:VaultId -replace 'bv-forge-src', 'bv-other')
        $answer = Invoke-AksProvider -Run $run
        $answer.Result.PSObject.Properties['failure'] | Should -BeNullOrEmpty -Because (Get-CallSummary -World $run.World)
        @($run.World.Posts).Count | Should -Be 1
        $lease = Get-Lease -Context $run.Context
        $lease.VaultId | Should -BeExactly $script:VaultId
        $lease.JobId | Should -BeExactly 'job-restore-0001'
    }

    It 'honours a completed lease only for the cluster that it adopted: when the cluster is gone a new request is sent, with its roles' {
        $run = New-AksRun
        [void](Invoke-AksProvider -Run $run)
        $run.World.Store.Remove($script:ClusterId.ToLowerInvariant())
        $grants = @(Get-RoleGrant -World $run.World).Count
        $second = Invoke-AksProvider -Run (New-NextRun -Run $run)
        $second.Result.PSObject.Properties['failure'] | Should -BeNullOrEmpty -Because (Get-CallSummary -World $run.World)
        @($run.World.Posts).Count | Should -Be 2
        @(Get-RoleGrant -World $run.World).Count | Should -BeGreaterThan $grants -Because 'a call that sends the request gives its roles'
    }
}

Describe 'aks-backup-restore: the lease at the end of a call that did not complete' {

    BeforeEach {
        Mock Start-Sleep -ModuleName RestoreProvider { }
        Mock Start-Sleep -ModuleName DataServiceRestore.Common { }
        Mock Start-Sleep -ModuleName RestoreRole { }
    }

    It 'abandons the lease of a call whose job ended <Status> when the cleanup left nothing, so that a retry sends the request again' -ForEach @(
        @{ Status = 'Failed' }, @{ Status = 'Cancelled' }
    ) {
        $run = New-AksRun -Setting @{ JobStatuses = @('InProgress', $Status) }
        $first = Invoke-AksProvider -Run $run
        $first.Result.failure.reason | Should -BeExactly 'engine-error'
        $run.World.Store.ContainsKey($script:ClusterId.ToLowerInvariant()) | Should -BeFalse -Because 'the cleanup removed what the call created'
        (Get-Lease -Context $run.Context).State | Should -BeExactly 'abandoned'
        $run.World.Settings.JobStatuses = @('InProgress', 'Completed')
        $run.World.Counters.JobReads = 0
        $second = Invoke-AksProvider -Run (New-NextRun -Run $run)
        $second.Result.PSObject.Properties['failure'] | Should -BeNullOrEmpty -Because (Get-CallSummary -World $run.World)
        @($run.World.Posts).Count | Should -Be 2
    }

    It 'keeps the lease of a call whose job ended Failed when the cleanup left something: the next call goes on from the job' {
        $run = New-AksRun -Setting @{ JobStatuses = @('InProgress', 'Failed'); FailDelete = 'managedClusters' }
        $first = Invoke-AksProvider -Run $run
        $first.Result.failure.reason | Should -BeExactly 'engine-error'
        @($first.Result.findings | Where-Object { $_.id -ceq 'aks-cleanup-failed' }).Count | Should -BeGreaterThan 0 -Because 'the delete of the cluster is refused in this world'
        $lease = Get-Lease -Context $run.Context
        $lease.State | Should -BeExactly 'accepted'
        $lease.JobId | Should -BeExactly 'job-restore-0001'
    }

    It 'keeps the lease of a call whose job ended Failed when the delete of the cluster is refused and the roles were revoked: the cleanup left the cluster, so the next call goes on from the job' {
        $run = New-AksRun -Setting @{ JobStatuses = @('InProgress', 'Failed'); FailDelete = 'managedClusters/aks-[0-9a-f]{10}\z' }
        $first = Invoke-AksProvider -Run $run
        $first.Result.failure.reason | Should -BeExactly 'engine-error'
        @($first.Result.findings | Where-Object { $_.id -ceq 'aks-cleanup-failed' }).Count | Should -BeGreaterThan 0 -Because 'the delete of the cluster is refused in this world, and the delete of a role assignment is not'
        $lease = Get-Lease -Context $run.Context
        $lease.State | Should -BeExactly 'accepted' -Because 'the job is over but the cleanup left the cluster: only a call that left nothing frees the lease'
        $lease.JobId | Should -BeExactly 'job-restore-0001'
    }

    It 'keeps the lease of a call whose job is still running at the deadline: the job is not over, so the next call goes on from it' {
        $run = New-AksRun -Setting @{ JobStatuses = @('InProgress'); DeadlineAfterJobList = $true }
        $first = Invoke-AksProvider -Run $run
        $first.Result.failure.reason | Should -BeExactly 'timeout'
        $lease = Get-Lease -Context $run.Context
        $lease.State | Should -BeExactly 'accepted'
        $lease.JobId | Should -BeExactly 'job-restore-0001'
    }
}

Describe 'aks-backup-restore: the lease in the text of the provider' {

    BeforeAll {
        $script:LeaseTree = [System.Management.Automation.Language.Parser]::ParseFile($script:ProviderPath, [ref]$null, [ref]$null)
        $script:LeaseCommands = @($script:LeaseTree.FindAll({ param($node) $node -is [System.Management.Automation.Language.CommandAst] }, $true))
        $script:LeaseText = [System.IO.File]::ReadAllText($script:ProviderPath)
        $script:LeaseOwner = { param($node) for ($parent = $node.Parent; $null -ne $parent; $parent = $parent.Parent) { if ($parent -is [System.Management.Automation.Language.FunctionDefinitionAst]) { return $parent.Name } } }
    }

    It 'imports the lease module of the azure-backup-restore providers by a plain import from its own lib folder, and defines no lease function, no lease file name and no record of its own' {
        $loops = @($script:LeaseTree.FindAll({ param($node) $node -is [System.Management.Automation.Language.ForEachStatementAst] -and $node.Extent.Text -match 'Import-Module' }, $true))
        $loops.Count | Should -Be 1
        @($loops[0].Condition.FindAll({ param($node) $node -is [System.Management.Automation.Language.StringConstantExpressionAst] }, $true) | ForEach-Object { $_.Value }) | Should -Contain 'AzureBackupRest'
        $imports = @($script:LeaseCommands | Where-Object { $_.GetCommandName() -ceq 'Import-Module' })
        $imports.Count | Should -Be 1
        $imports[0].Extent.Text | Should -Not -Match '-Force|-Global'
        $definitions = @($script:LeaseTree.FindAll({ param($node) $node -is [System.Management.Automation.Language.FunctionDefinitionAst] }, $true) | ForEach-Object { $_.Name })
        foreach ($name in 'Get-RestoreLease', 'Set-RestoreLease', 'Test-RestoreRequestRefused', 'Read-RestoreLeaseFile', 'Write-RestoreLeaseFile', 'Get-RestoreLeaseFolder') { $definitions | Should -Not -Contain $name }
        $script:LeaseText | Should -Not -Match 'restore-lease-|schemaVersion'
        $setCall = @($script:LeaseCommands | Where-Object { $_.GetCommandName() -ceq 'Set-RestoreLease' })
        $setCall.Count | Should -Be 1 -Because 'one function writes the lease'
        (& $script:LeaseOwner $setCall[0]) | Should -BeExactly 'Save-AksLease'
        @($script:LeaseCommands | Where-Object { $_.GetCommandName() -ceq 'Get-RestoreLease' }).Count | Should -Be 1
    }

    It 'writes the lease requested before its one restore POST in Invoke-AksRestoreAndWait, and writes abandoned for a refusal that proves the request was not taken, after it' {
        $post = @($script:LeaseCommands | Where-Object { $_.GetCommandName() -ceq 'Invoke-ScanAzRest' -and $_.Extent.Text -cmatch '-Method POST' })
        $post.Count | Should -Be 1
        (& $script:LeaseOwner $post[0]) | Should -BeExactly 'Invoke-AksRestoreAndWait'
        $requested = @($script:LeaseCommands | Where-Object { $_.GetCommandName() -ceq 'Save-AksLease' -and $_.Extent.Text -cmatch "-State 'requested'" })
        $requested.Count | Should -Be 1
        $requested[0].Extent.StartOffset | Should -BeLessThan $post[0].Extent.StartOffset
        $refused = @($script:LeaseCommands | Where-Object { $_.GetCommandName() -ceq 'Test-RestoreRequestRefused' })
        $refused.Count | Should -Be 1
        $refused[0].Extent.StartOffset | Should -BeGreaterThan $post[0].Extent.StartOffset
        $abandoned = @($script:LeaseCommands | Where-Object { $_.GetCommandName() -ceq 'Save-AksLease' -and $_.Extent.Text -cmatch "-State 'abandoned'" })
        (@($abandoned | ForEach-Object { & $script:LeaseOwner $_ } | Sort-Object) -join ',') | Should -BeExactly 'Invoke-AksRestoreAndWait,Invoke-AksRun'
    }

    It 'decides from the lease before the role grants: the decision is taken before the grants are built and before the chain of the role helper, and the grants are built only for a first call' {
        $create = @($script:LeaseTree.FindAll({ param($node) $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -ceq 'Invoke-AksCreateAndRestore' }, $true))
        $create.Count | Should -Be 1
        $inside = @($create[0].FindAll({ param($node) $node -is [System.Management.Automation.Language.CommandAst] }, $true))
        $decision = @($inside | Where-Object { $_.GetCommandName() -ceq 'Get-AksLeaseDecision' })
        $grants = @($inside | Where-Object { $_.GetCommandName() -ceq 'Get-AksGrantList' })
        $chain = @($inside | Where-Object { $_.GetCommandName() -ceq 'Invoke-AksGrantChain' })
        $decision.Count | Should -Be 1
        $grants.Count | Should -Be 1
        $chain.Count | Should -Be 1
        $decision[0].Extent.StartOffset | Should -BeLessThan $grants[0].Extent.StartOffset
        $decision[0].Extent.StartOffset | Should -BeLessThan $chain[0].Extent.StartOffset
        $branch = @($create[0].FindAll({ param($node) $node -is [System.Management.Automation.Language.IfStatementAst] -and $node.Extent.Text -match 'Mode -ceq ''first''' -and $node.Extent.Text -match 'Get-AksGrantList' }, $true))
        $branch.Count | Should -BeGreaterThan 0 -Because 'the grants are built inside the branch of a first call'
    }

    It 'hands the lease the NAME of the job, taken from the last segment of the id that the search returns, and never the id' {
        $saves = @($script:LeaseCommands | Where-Object { $_.GetCommandName() -ceq 'Save-AksLease' -and $_.Extent.Text -cmatch "-State '(accepted|completed)'" })
        $saves.Count | Should -Be 2
        foreach ($save in $saves) { $save.Extent.Text | Should -Match '-JobName \$jobId\.Substring\(\$jobId\.LastIndexOf\(''/''\) \+ 1\)' }
    }
}
