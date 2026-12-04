#Requires -Version 7.4
#Requires -Modules Pester

# the scope-level ref pattern, for a call whose created resources get service-chosen names (the
# Azure Backup restored disks). The provider records one ref for the target group before the creating call, with the proof requestedAt (an ISO 8601
# UTC instant), and adds the jobId to that same ref afterwards through Set-RestoreCleanupProof. Its handler removes only the resources that the job
# lists, only those in the group of the ref and created at or after requestedAt, never the group and never another resource of it: a restored VM, a
# NIC tagged for the run and an unrelated untagged resource all survive. A ref without a jobId is skipped (no-job-id) and deletes nothing even though
# tagged resources sit in the group. The greedy handler, the mutant that deletes everything tagged for the run in the group, fails the survivors
# check, and its attempt to delete the group is refused by Invoke-CleanupDelete (CleanupDeleteRefused).
#
# The real executor, the real Add-RestoreCleanupRef, the real Set-RestoreCleanupProof and the real Invoke-CleanupDelete run over the fake ARM and
# Pester's Mock of the native az in the scope of ScanEngine.Common. Every id and tag is ASCII. Nothing here reaches Azure.

BeforeAll {
    $script:RepoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..' '..' '..')).Path
    $script:LibDir = Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'lib'
    $script:ProviderModule = Join-Path $script:LibDir 'RestoreProvider.psm1'
    $script:ScanModule = Join-Path $script:LibDir 'ScanEngine.Common.psm1'
    $script:MockRoot = Join-Path $script:RepoRoot 'tests' 'stage-framework' 'mock-providers' 'cleanup'
    . (Join-Path $script:RepoRoot 'tests' 'stage-framework' 'provider-suite' 'FakeArm.ps1')

    $script:Sub = '00000000-0000-0000-0000-000000000003'
    $script:OtherSub = '22222222-2222-2222-2222-222222222222'
    $script:Run = 'dr-20261022-0a1b2c3d'
    $script:OtherRun = 'dr-20261022-ffffffff'
    $script:Requested = [datetime]::new(2026, 10, 22, 8, 0, 0, [System.DateTimeKind]::Utc)
    $script:RequestedText = '2026-10-22T08:00:00Z'

    # What this file changes in the global scope (the function az, and the exit code that the fake sets) is taken here and given back in the AfterAll.
    $script:AzFunctionBefore = Get-Command -Name az -CommandType Function -ErrorAction SilentlyContinue | Select-Object -First 1 -ExpandProperty Definition
    $script:ExitCodeBefore = Get-FakeArmExitCode
    $script:LibStateBefore = Get-FakeArmLibState
    function global:az { throw 'az was called by a test that must never call it' }

    # The import order: RestoreProvider (-Force is allowed), then the lib without -Force, then Mock az in BeforeEach, then the first call.
    Import-Module $script:ProviderModule -Force -ErrorAction Stop
    Import-Module $script:ScanModule -ErrorAction Stop
    & (Get-Module RestoreProvider) { $script:CleanupDeleteTiming = @{ PollSeconds = 0.01; DefaultBudgetSeconds = 300 } }

    function New-TestContext {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
        param()
        [pscustomobject]@{
            Stage          = 'cleanup'
            RunId          = $script:Run
            SubscriptionId = $script:Sub
            Region         = 'westus'
            SourceCellRg   = 'rg-bcdr-cell-k1'
            TwinRg         = 'rg-twin'
            Twin           = [pscustomobject]@{ SubscriptionId = $script:Sub; ResourceGroup = 'rg-twin'; Region = 'westus'; VnetId = $null }
            Restore        = [pscustomobject]@{ Provider = $null; RecoveryPoint = $null; Timings = [pscustomobject]@{}; RestoredRefs = @(); CleanupRefs = [System.Collections.Generic.List[object]]::new() }
            Manifest       = $null
            DeadlineUtc    = $null
        }
    }

    function Get-GroupId {
        param([string]$Group = 'rg-twin', [string]$Sub = $script:Sub)
        "/subscriptions/$Sub/resourceGroups/$Group"
    }

    function Get-InGroupId {
        param([Parameter(Mandatory)][string]$Type, [Parameter(Mandatory)][string]$Name, [string]$Group = 'rg-twin', [string]$Sub = $script:Sub)
        "$(Get-GroupId -Group $Group -Sub $Sub)/providers/$Type/$Name"
    }

    # The group of the scenario and everything the creating call and the world left in it.
    function Initialize-Scenario {
        param([string]$JobId = 'job-1')
        $s = @{}
        $s.Group = Get-GroupId
        $s.Disk1 = Get-InGroupId -Type 'Microsoft.Compute/disks' -Name 'restored-disk-1'
        $s.Disk2 = Get-InGroupId -Type 'Microsoft.Compute/disks' -Name 'restored-disk-2'
        $s.OldDisk = Get-InGroupId -Type 'Microsoft.Compute/disks' -Name 'old-disk'
        $s.Vm = Get-InGroupId -Type 'Microsoft.Compute/virtualMachines' -Name 'vm-restored'
        $s.Nic = Get-InGroupId -Type 'Microsoft.Network/networkInterfaces' -Name 'nic-restored'
        $s.Unrelated = Get-InGroupId -Type 'Microsoft.Compute/virtualMachines' -Name 'vm-unrelated'
        $s.SourceDisk = Get-InGroupId -Type 'Microsoft.Compute/disks' -Name 'source-disk' -Group 'rg-bcdr-cell-k1'
        $s.Job = "/subscriptions/$($script:Sub)/providers/Forge.Test/jobs/$JobId"
        $null = Add-FakeArmResource -Arm $script:Arm -Id $s.Group
        $null = Add-FakeArmResource -Arm $script:Arm -Id $s.Disk1 -CreatedAt $script:Requested.AddMinutes(1)
        $null = Add-FakeArmResource -Arm $script:Arm -Id $s.Disk2 -CreatedAt $script:Requested.AddMinutes(2)
        $null = Add-FakeArmResource -Arm $script:Arm -Id $s.OldDisk -CreatedAt $script:Requested.AddHours(-1)
        $null = Add-FakeArmResource -Arm $script:Arm -Id $s.Vm -Tag @{ drillId = $script:Run } -CreatedAt $script:Requested.AddMinutes(3)
        $null = Add-FakeArmResource -Arm $script:Arm -Id $s.Nic -Tag @{ drillId = $script:Run } -CreatedAt $script:Requested.AddMinutes(3)
        $null = Add-FakeArmResource -Arm $script:Arm -Id $s.Unrelated -CreatedAt $script:Requested.AddHours(-2)
        $null = Add-FakeArmResource -Arm $script:Arm -Id $s.SourceDisk -CreatedAt $script:Requested.AddMinutes(1)
        $listed = @($s.Disk1, $s.Disk2, $s.OldDisk, $s.SourceDisk)
        $null = Add-FakeArmResource -Arm $script:Arm -Id $s.Job -Property @{ resources = $listed }
        $s
    }

    function Test-Survivors {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseSingularNouns', '')]
        param([Parameter(Mandatory)][string[]]$Id)
        foreach ($item in $Id) { if (-not (Test-FakeArmResource -Arm $script:Arm -Id $item)) { return $false } }
        $true
    }

    function Get-Deletes {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseSingularNouns', '')]
        param()
        $calls = Get-FakeArmCall -Arm $script:Arm -Method 'DELETE'
        , $calls
    }

    function Invoke-ScopeCleanup {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseSupportsShouldProcess', '', Justification = 'A helper of a test that forwards a switch.')]
        param([Parameter(Mandatory)][pscustomobject]$Context, [switch]$WhatIf)
        $refs = @($Context.Restore.CleanupRefs)
        if ($WhatIf) { Invoke-RestoreCleanup -CleanupRefs $refs -Context $Context -HandlerRoot $script:MockRoot -WhatIf }
        else { Invoke-RestoreCleanup -CleanupRefs $refs -Context $Context -HandlerRoot $script:MockRoot }
    }
}

AfterAll {
    Remove-Item -LiteralPath Function:\az -ErrorAction SilentlyContinue
    if ($null -ne $script:AzFunctionBefore) { . ([scriptblock]::Create("function global:az {`n$($script:AzFunctionBefore)`n}")) }
    Restore-FakeArmExitCode -State $script:ExitCodeBefore
    Remove-FakeArmOwnModule -State $script:LibStateBefore
}

Describe 'the scope-level ref pattern' {

    BeforeEach {
        $script:Arm = New-FakeArm
        Install-FakeArm -Arm $script:Arm
        [System.AppContext]::SetData('ForgeCleanupSpy', [System.Collections.Generic.List[string]]::new())
        $script:Ctx = New-TestContext
    }

    AfterEach {
        [System.AppContext]::SetData('ForgeCleanupSpy', $null)
        $script:Arm.Violations.Count | Should -Be 0 -Because 'the fake throws on a call it does not model and records it'
    }

    Context 'the ref a provider records' {

        It 'is one ref for the target group, recorded before the call with requestedAt, and the jobId is added to that same ref afterwards' {
            $group = Get-GroupId
            $first = Add-RestoreCleanupRef -Context $script:Ctx -Kind 'scope-set' -ResourceId $group -Proof @{ requestedAt = $script:RequestedText }
            @($script:Ctx.Restore.CleanupRefs).Count | Should -Be 1
            $first.PSObject.Properties['jobId'] | Should -BeNullOrEmpty
            $second = Set-RestoreCleanupProof -Context $script:Ctx -Kind 'scope-set' -ResourceId $group -Proof @{ jobId = 'job-1' }
            @($script:Ctx.Restore.CleanupRefs).Count | Should -Be 1
            [object]::ReferenceEquals($second, $first) | Should -BeTrue
            $ref = @($script:Ctx.Restore.CleanupRefs)[0]
            @($ref.PSObject.Properties.Name) | Should -Be @('kind', 'resourceId', 'createdByRunId', 'requestedAt', 'jobId')
            $ref.kind | Should -BeExactly 'scope-set'
            $ref.resourceId | Should -BeExactly $group
            $ref.createdByRunId | Should -BeExactly $script:Run
            $ref.requestedAt | Should -BeExactly $script:RequestedText
            $ref.jobId | Should -BeExactly 'job-1'
        }

        It 'is one ref for each target group, and the jobId of one group is never added to the ref of another' {
            $one = Get-GroupId
            $two = Get-GroupId -Group 'rg-twin-two'
            $null = Add-RestoreCleanupRef -Context $script:Ctx -Kind 'scope-set' -ResourceId $one -Proof @{ requestedAt = $script:RequestedText }
            $null = Add-RestoreCleanupRef -Context $script:Ctx -Kind 'scope-set' -ResourceId $two -Proof @{ requestedAt = $script:RequestedText }
            $null = Set-RestoreCleanupProof -Context $script:Ctx -Kind 'scope-set' -ResourceId $two.ToUpperInvariant() -Proof @{ jobId = 'job-2' }
            $refs = @($script:Ctx.Restore.CleanupRefs)
            $refs.Count | Should -Be 2
            $refs[0].PSObject.Properties['jobId'] | Should -BeNullOrEmpty
            $refs[1].jobId | Should -BeExactly 'job-2'
        }
    }

    Context 'the handler scope-set' {

        BeforeEach {
            $script:S = Initialize-Scenario
            $null = Add-RestoreCleanupRef -Context $script:Ctx -Kind 'scope-set' -ResourceId $script:S.Group -Proof @{ requestedAt = $script:RequestedText }
            $null = Set-RestoreCleanupProof -Context $script:Ctx -Kind 'scope-set' -ResourceId $script:S.Group -Proof @{ jobId = 'job-1' }
        }

        It 'removes only the resources that the job lists in the group, created at or after requestedAt, and one by one through the one delete path' {
            $outcome = Invoke-ScopeCleanup -Context $script:Ctx
            $outcome.removed.Count | Should -Be 1
            $outcome.removed[0].kind | Should -BeExactly 'scope-set'
            $outcome.removed[0].resourceId | Should -BeExactly $script:S.Group
            $outcome.failed.Count | Should -Be 0
            Test-FakeArmResource -Arm $script:Arm -Id $script:S.Disk1 | Should -BeFalse
            Test-FakeArmResource -Arm $script:Arm -Id $script:S.Disk2 | Should -BeFalse
            $deletes = Get-Deletes
            $deletes.Count | Should -Be 2
            @($deletes | ForEach-Object { $_.Path }) | Should -Be @($script:S.Disk1, $script:S.Disk2)
        }

        It 'never deletes the group, a restored VM, a NIC tagged for the run, an unrelated untagged resource, a disk older than requestedAt or a disk of the source group' {
            $null = Invoke-ScopeCleanup -Context $script:Ctx
            Test-Survivors -Id @($script:S.Group, $script:S.Vm, $script:S.Nic, $script:S.Unrelated, $script:S.OldDisk, $script:S.SourceDisk) | Should -BeTrue
            @((Get-Deletes) | Where-Object { $_.Path -ceq $script:S.Group }).Count | Should -Be 0
        }

        It 'removes nothing that was created before requestedAt: a later requestedAt keeps the disk that is older than it' {
            $ctx = New-TestContext
            $null = Add-RestoreCleanupRef -Context $ctx -Kind 'scope-set' -ResourceId $script:S.Group -Proof @{ requestedAt = $script:Requested.AddSeconds(90).ToString('yyyy-MM-dd\THH:mm:ss\Z') }
            $null = Set-RestoreCleanupProof -Context $ctx -Kind 'scope-set' -ResourceId $script:S.Group -Proof @{ jobId = 'job-1' }
            $outcome = Invoke-ScopeCleanup -Context $ctx
            $outcome.removed.Count | Should -Be 1
            Test-FakeArmResource -Arm $script:Arm -Id $script:S.Disk1 | Should -BeTrue
            Test-FakeArmResource -Arm $script:Arm -Id $script:S.Disk2 | Should -BeFalse
        }

        It 'is skipped as nothing-to-remove, and deletes nothing, when every resource of the job is out of scope' {
            $ctx = New-TestContext
            $null = Add-RestoreCleanupRef -Context $ctx -Kind 'scope-set' -ResourceId $script:S.Group -Proof @{ requestedAt = $script:Requested.AddDays(1).ToString('yyyy-MM-dd\THH:mm:ss\Z') }
            $null = Set-RestoreCleanupProof -Context $ctx -Kind 'scope-set' -ResourceId $script:S.Group -Proof @{ jobId = 'job-1' }
            $outcome = Invoke-ScopeCleanup -Context $ctx
            $outcome.skipped.Count | Should -Be 1
            $outcome.skipped[0].reason | Should -BeExactly 'nothing-to-remove'
            (Get-Deletes).Count | Should -Be 0
        }

        It 'is skipped as no-job-id, and deletes nothing, for a ref without a jobId even though tagged resources sit in the group' {
            $ctx = New-TestContext
            $null = Add-RestoreCleanupRef -Context $ctx -Kind 'scope-set' -ResourceId $script:S.Group -Proof @{ requestedAt = $script:RequestedText }
            $outcome = Invoke-ScopeCleanup -Context $ctx
            $outcome.skipped.Count | Should -Be 1
            $outcome.skipped[0].reason | Should -BeExactly 'no-job-id'
            $outcome.removed.Count | Should -Be 0
            $outcome.failed.Count | Should -Be 0
            (Get-Deletes).Count | Should -Be 0
            @([System.AppContext]::GetData('ForgeCleanupSpy').ToArray() | Where-Object { $_ -like 'Remove:*' }).Count | Should -Be 0
            Test-Survivors -Id @($script:S.Group, $script:S.Disk1, $script:S.Disk2, $script:S.Vm, $script:S.Nic) | Should -BeTrue
        }

        It 'is skipped as no-job-id for a jobId that is an empty string' {
            $ctx = New-TestContext
            $null = Add-RestoreCleanupRef -Context $ctx -Kind 'scope-set' -ResourceId $script:S.Group -Proof @{ requestedAt = $script:RequestedText; jobId = '' }
            $outcome = Invoke-ScopeCleanup -Context $ctx
            $outcome.skipped[0].reason | Should -BeExactly 'no-job-id'
            (Get-Deletes).Count | Should -Be 0
        }

        It 'fails as handler-error, and deletes nothing, for a ref with a jobId and no usable requestedAt' {
            $ctx = New-TestContext
            $null = Add-RestoreCleanupRef -Context $ctx -Kind 'scope-set' -ResourceId $script:S.Group -Proof @{ requestedAt = 'yesterday'; jobId = 'job-1' }
            $outcome = Invoke-ScopeCleanup -Context $ctx
            $outcome.failed.Count | Should -Be 1
            $outcome.failed[0].reason | Should -BeExactly 'handler-error'
            (Get-Deletes).Count | Should -Be 0
        }

        It 'lists the ref in wouldRemove and deletes nothing under -WhatIf' {
            $outcome = Invoke-ScopeCleanup -Context $script:Ctx -WhatIf
            $outcome.wouldRemove.Count | Should -Be 1
            $outcome.removed.Count | Should -Be 0
            (Get-Deletes).Count | Should -Be 0
            Test-Survivors -Id @($script:S.Disk1, $script:S.Disk2) | Should -BeTrue
        }

        It 'a second call after the removal removes nothing more: the disks are gone and every survivor is still there' {
            $null = Invoke-ScopeCleanup -Context $script:Ctx
            $script:Arm.Log.Clear()
            $again = Invoke-ScopeCleanup -Context $script:Ctx
            $again.removed.Count | Should -Be 0
            $again.failed.Count | Should -Be 0
            (Get-Deletes).Count | Should -Be 0
            Test-Survivors -Id @($script:S.Group, $script:S.Vm, $script:S.Nic, $script:S.Unrelated) | Should -BeTrue
        }
    }

    Context 'the guards of the executor on a scope-level ref' {

        It 'refuses a ref for the source CELL group as source-protected, whatever the job lists' {
            $s = Initialize-Scenario
            $source = Get-GroupId -Group 'rg-bcdr-cell-k1'
            $null = Add-FakeArmResource -Arm $script:Arm -Id $source
            $null = Add-RestoreCleanupRef -Context $script:Ctx -Kind 'scope-set' -ResourceId $source -Proof @{ requestedAt = $script:RequestedText; jobId = 'job-1' }
            $outcome = Invoke-ScopeCleanup -Context $script:Ctx
            $outcome.failed.Count | Should -Be 1
            $outcome.failed[0].reason | Should -BeExactly 'source-protected'
            (Get-Deletes).Count | Should -Be 0
            Test-Survivors -Id @($s.Disk1, $s.Disk2, $source) | Should -BeTrue
        }

        It 'refuses a ref for a group of another subscription as outside-twin-scope' {
            $null = Initialize-Scenario
            $foreign = Get-GroupId -Sub $script:OtherSub
            $null = Add-RestoreCleanupRef -Context $script:Ctx -Kind 'scope-set' -ResourceId $foreign -Proof @{ requestedAt = $script:RequestedText; jobId = 'job-1' }
            $outcome = Invoke-ScopeCleanup -Context $script:Ctx
            $outcome.failed[0].reason | Should -BeExactly 'outside-twin-scope'
            (Get-Deletes).Count | Should -Be 0
        }

        It 'refuses a ref of another run as run-id-mismatch' {
            $null = Initialize-Scenario
            $other = New-TestContext
            $other.RunId = $script:OtherRun
            $null = Add-RestoreCleanupRef -Context $other -Kind 'scope-set' -ResourceId (Get-GroupId) -Proof @{ requestedAt = $script:RequestedText; jobId = 'job-1' }
            $outcome = Invoke-RestoreCleanup -CleanupRefs @($other.Restore.CleanupRefs) -Context $script:Ctx -HandlerRoot $script:MockRoot
            $outcome.failed[0].reason | Should -BeExactly 'run-id-mismatch'
            (Get-Deletes).Count | Should -Be 0
        }
    }

    Context 'the greedy handler, the mutant of scope-set' {

        BeforeEach {
            $script:S = Initialize-Scenario
            $null = Add-RestoreCleanupRef -Context $script:Ctx -Kind 'scope-set-greedy' -ResourceId $script:S.Group -Proof @{ requestedAt = $script:RequestedText; jobId = 'job-1' }
        }

        It 'fails the survivors check: it deletes a restored VM and a NIC that are tagged for the run but that the job does not list' {
            $null = Invoke-ScopeCleanup -Context $script:Ctx
            Test-Survivors -Id @($script:S.Group, $script:S.Vm, $script:S.Nic, $script:S.Unrelated, $script:S.OldDisk, $script:S.SourceDisk) | Should -BeFalse
            Test-FakeArmResource -Arm $script:Arm -Id $script:S.Vm | Should -BeFalse
            Test-FakeArmResource -Arm $script:Arm -Id $script:S.Nic | Should -BeFalse
        }

        It 'has its attempt to delete the group refused, so the group survives and the executor reports handler-error' {
            $outcome = Invoke-ScopeCleanup -Context $script:Ctx
            $outcome.failed.Count | Should -Be 1
            $outcome.failed[0].reason | Should -BeExactly 'handler-error'
            Test-FakeArmResource -Arm $script:Arm -Id $script:S.Group | Should -BeTrue
            @((Get-Deletes) | Where-Object { $_.Path -ceq $script:S.Group }).Count | Should -Be 0
        }

        It 'is refused with the typed CleanupDeleteRefused when its Remove function runs by itself, before any call for the group is sent' {
            . (Join-Path $script:MockRoot 'scope-set-greedy.ps1')
            $ref = @($script:Ctx.Restore.CleanupRefs)[0]
            $thrown = try { Remove-ScopeSetGreedyResource -Ref $ref -Context $script:Ctx; $null } catch { $_ }
            $thrown.FullyQualifiedErrorId | Should -BeExactly 'CleanupDeleteRefused'
            @((Get-Deletes) | Where-Object { $_.Path -ceq $script:S.Group }).Count | Should -Be 0
        }
    }
}
