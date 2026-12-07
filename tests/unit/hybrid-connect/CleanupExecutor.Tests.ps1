#Requires -Version 7.4
#Requires -Modules Pester

# The one hybrid-connect cleanup handler, connect-staging-container.ps1, runs through the real executor Invoke-RestoreCleanup and the real
# Invoke-CleanupDelete, over the in-memory ARM of tests/stage-framework/provider-suite/FakeArm.ps1 underneath the real Invoke-ScanAzRest (the only mock is the native az, so
# every REST call is recorded). The context comes from New-StageContext, the ref is registered with Add-RestoreCleanupRef before the container exists, the handler is found from
# the default handler root, and the working directory is an unrelated folder. The executor loads the handler long after a provider returned and with only a ref and a context.
#
# The first Describe runs in a child pwsh that has no lib module loaded at all (a loaded lib is visible to every scope and would hide a handler that forgot its own import,
# and CI runs every file of tests/unit in one process). Every id and message is ASCII; no test spells a container metadata name: each case builds its metadata with Get-ForgeRunTag
# and ConvertTo-ContainerMetadata and then removes, replaces or alters an entry.

BeforeDiscovery {
    $script:UnprovenCase = @(
        @{ Name = 'no run-id entry'; Variant = 'no-run-entry'; Detail = 'no-run-tag' }
        @{ Name = 'a run-id entry of another run'; Variant = 'other-run'; Detail = 'run-id-mismatch' }
        @{ Name = 'no expiry entry'; Variant = 'no-expiry-entry'; Detail = 'no-expiry-tag' }
        @{ Name = 'the expiry under the key spelled like the tag'; Variant = 'tag-spelling-expiry'; Detail = 'no-expiry-tag' }
        @{ Name = 'no metadata member at all'; Variant = 'no-metadata'; Detail = 'no-run-tag' }
        @{ Name = 'an expiry that is not a date'; Variant = 'text-expiry'; Detail = 'no-expiry-tag' }
    )
    $script:RefusalCase = @(
        @{ Status = 403; Reason = 'authorization-failed' }
        @{ Status = 409; Reason = 'conflict' }
        @{ Status = 429; Reason = 'throttled' }
        @{ Status = 500; Reason = 'service-error' }
    )
}

BeforeAll {
    $script:RepoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..' '..' '..')).Path
    . (Join-Path $script:RepoRoot 'tests' 'hybrid-connect' '_common.ps1')
    . (Join-Path $script:RepoRoot 'tests' 'stage-framework' 'provider-suite' 'FakeArm.ps1')
    # FakeArm returns the calls inside a one-item list that @() keeps as one item; this copy returns the calls themselves, so that @(Get-FakeArmCall ...).Count is the number of calls.
    function Get-FakeArmCall {
        [CmdletBinding()]
        param([Parameter(Mandatory)][pscustomobject]$Arm, [string]$Method, [string]$Like)
        $calls = @($Arm.Log.ToArray())
        if (-not [string]::IsNullOrEmpty($Method)) { $calls = @($calls | Where-Object { [string]::Equals($_.Method, $Method, [System.StringComparison]::Ordinal) }) }
        if (-not [string]::IsNullOrEmpty($Like)) { $calls = @($calls | Where-Object { $_.Path.IndexOf($Like, [System.StringComparison]::OrdinalIgnoreCase) -ge 0 }) }
        $calls
    }
    $script:LibDir = Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'lib'
    $script:ModuleNameBefore = @(Get-Module -All | ForEach-Object { $_.Name })
    $script:LibStateBefore = Get-FakeArmLibState
    $script:ExitBefore = Get-ExitCodeState
    $script:AzBefore = Get-Command -Name az -CommandType Function -ErrorAction SilentlyContinue | Select-Object -First 1 -ExpandProperty Definition
    $script:LocationBefore = (Get-Location).Path
    function global:az { throw 'az was called by a test that must never call it' }
    $script:Pwsh = Join-Path $PSHOME ($IsWindows ? 'pwsh.exe' : 'pwsh')

    # RestoreProvider loads first, followed by the wrapper module and the az mock before the first call.
    Import-Module (Join-Path $script:LibDir 'ForgeRunTag.psm1') -Force -ErrorAction Stop
    Import-Module (Join-Path $script:LibDir 'RestoreProvider.psm1') -Force -ErrorAction Stop
    Import-Module (Join-Path $script:LibDir 'ScanEngine.Common.psm1') -ErrorAction Stop
    Import-Module (Join-Path $script:LibDir 'StageOrchestrator.psm1') -ErrorAction Stop
    Import-Module (Join-Path $script:LibDir 'ConnectCommon.psm1') -ErrorAction Stop
    $script:Surface = Register-ContainerMetadataSurface
    Set-Location -LiteralPath $TestDrive

    $script:Sub = '11111111-1111-1111-1111-111111111111'
    $script:OtherSub = '22222222-2222-2222-2222-222222222222'
    $script:Run = 'dr-20261110-0a1b2c3d'
    $script:OtherRun = 'dr-20261110-ffffffff'
    $script:TwinRg = 'rg-forge-conn-twin'
    $script:SourceRg = 'rg-cell-source'
    $script:ProtectedRg = 'rg-source-ingest'
    $script:OtherRg = 'rg-other'
    $script:FixedNow = [datetime]::new(2026, 11, 10, 18, 0, 0, [System.DateTimeKind]::Utc)
    $script:Tag = Get-ForgeRunTag -RunId $script:Run -TtlMinutes 120 -Now $script:FixedNow
    $script:Mapped = ConvertTo-ContainerMetadata -RunTag $script:Tag
    $script:RunKey = @($script:Mapped.Keys | Where-Object { [string]::Equals([string]$script:Mapped[$_], $script:Run, [System.StringComparison]::Ordinal) })[0]
    $script:ExpiryKey = @($script:Mapped.Keys | Where-Object { [string]::Equals([string]$script:Mapped[$_], [string]$script:Tag['forge-expires-utc'], [System.StringComparison]::Ordinal) })[0]
    $script:ManifestApiVersion = Get-ConnectApiVersion -Service storage

    function Get-ContainerId {
        param([string]$Group = $script:TwinRg, [string]$Sub = $script:Sub, [string]$Container = 'restore-staging')
        "/subscriptions/$Sub/resourceGroups/$Group/providers/Microsoft.Storage/storageAccounts/sttwin01/blobServices/default/containers/$Container"
    }

    function New-StagingContext {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
        param()
        $vnet = "/subscriptions/$($script:Sub)/resourcegroups/$($script:TwinRg)/providers/microsoft.network/virtualnetworks/vnet-twin"
        $stage1 = [pscustomobject]@{ data = [pscustomobject]@{ twin = [pscustomobject]@{ vnetId = $vnet } } }
        New-StageContext -Stage restore -RunId $script:Run -SubscriptionId $script:Sub -Region westus -SourceCellRg $script:SourceRg -TwinRg $script:TwinRg -CellType validation-twin `
            -ArtifactsDir (Join-Path ([System.IO.Path]::GetTempPath()) 'forge-hybrid-connect-never-created') -Stage1Result $stage1 -Extension @{ TtlMinutes = 120 }
    }

    function Get-VariantProperty {
        param([Parameter(Mandatory)][string]$Variant)
        $meta = [System.Collections.Specialized.OrderedDictionary]::new([System.StringComparer]::Ordinal)
        foreach ($key in $script:Mapped.Keys) { $meta[$key] = $script:Mapped[$key] }
        switch ($Variant) {
            'no-metadata' { return @{ publicAccess = 'None' } }
            'no-run-entry' { $meta.Remove($script:RunKey) }
            'other-run' { $meta[$script:RunKey] = $script:OtherRun }
            'no-expiry-entry' { $meta.Remove($script:ExpiryKey) }
            'text-expiry' { $meta[$script:ExpiryKey] = 'tomorrow' }
            'tag-spelling-expiry' { $value = $meta[$script:ExpiryKey]; $meta.Remove($script:ExpiryKey); $meta['forge-expires-utc'] = $value }
            default { }
        }
        @{ metadata = $meta }
    }

    # One run of the executor over a fresh fake: the refs are registered before the containers exist, as a provider does, and then the fake is filled.
    function Invoke-Cleanup {
        param(
            [Parameter(Mandatory)][hashtable[]]$Container,
            [string[]]$ProtectedGroup,
            [scriptblock]$Fault,
            [switch]$DryRun
        )
        $arm = New-FakeArm
        $arm.CaptureStack = $true
        Install-FakeArm -Arm $arm
        $context = New-StagingContext
        foreach ($entry in $Container) { $null = Add-RestoreCleanupRef -Context $context -Kind 'connect-staging-container' -ResourceId $entry.Id }
        foreach ($entry in $Container) { if ($entry.ContainsKey('Variant')) { $null = Add-FakeArmResource -Arm $arm -Id $entry.Id -Property (Get-VariantProperty -Variant $entry.Variant) } }
        if ($null -ne $Fault) { & $Fault $arm }
        $arguments = @{ CleanupRefs = @($context.Restore.CleanupRefs); Context = $context }
        if ($PSBoundParameters.ContainsKey('ProtectedGroup')) { $arguments['ProtectedResourceGroup'] = $ProtectedGroup }
        $outcome = $(if ($DryRun) { Invoke-RestoreCleanup @arguments -WhatIf } else { Invoke-RestoreCleanup @arguments })
        [pscustomobject]@{ Arm = $arm; Context = $context; Outcome = $outcome }
    }
}

AfterAll {
    Set-Location -LiteralPath $script:LocationBefore
    Remove-Item -LiteralPath Function:\az -ErrorAction SilentlyContinue
    if ($null -ne $script:AzBefore) { . ([scriptblock]::Create("function global:az {`n$($script:AzBefore)`n}")) }
    Restore-ExitCodeState -State $script:ExitBefore
    Remove-FakeArmOwnModule -State $script:LibStateBefore
    Remove-ModuleLoadedSince -Before $script:ModuleNameBefore
}

Describe 'the handler loads its own modules: a session in which no lib module is loaded' {

    BeforeAll {
        $script:ChildScript = @'
param([Parameter(Mandatory)][string]$RepoRoot, [Parameter(Mandatory)][string]$InputPath, [Parameter(Mandatory)][string]$OutputPath)
$ErrorActionPreference = 'Stop'
$result = [ordered]@{ Error = ''; BeforeScan = -1; BeforeMapping = -1; Removed = -1; Failed = -1; RemovedReason = ''; Deletes = -1; AfterScan = -1; AfterMapping = -1; Violations = -1 }
try {
    $in = Get-Content -LiteralPath $InputPath -Raw | ConvertFrom-Json
    . (Join-Path $RepoRoot 'tests' 'stage-framework' 'provider-suite' 'FakeArm.ps1')
    $arm = New-FakeArm
    [System.AppContext]::SetData('ChildArm', $arm)
    [System.AppContext]::SetData('ChildHandle', (Get-Command -Name Invoke-FakeArmRequest -CommandType Function).ScriptBlock)
    function global:az { & ([System.AppContext]::GetData('ChildHandle')) ([System.AppContext]::GetData('ChildArm')) @($args | ForEach-Object { "$_" }) }
    Import-Module (Join-Path $RepoRoot 'src' 'scripts' 'dr-pipeline' 'lib' 'RestoreProvider.psm1') -ErrorAction Stop
    $module = Get-Module -Name RestoreProvider
    $result.BeforeScan = & $module { @(Get-Command -Name Invoke-ScanAzRest -ErrorAction SilentlyContinue).Count }
    $result.BeforeMapping = & $module { @(Get-Command -Name ConvertTo-ContainerMetadata -ErrorAction SilentlyContinue).Count }
    $metadata = @{}
    foreach ($property in $in.Metadata.PSObject.Properties) { $metadata[$property.Name] = $property.Value }
    $null = Add-FakeArmResource -Arm $arm -Id $in.Ref.resourceId -Property @{ metadata = $metadata }
    $outcome = Invoke-RestoreCleanup -CleanupRefs @($in.Ref) -Context $in.Context
    $result.Removed = @($outcome.removed).Count
    $result.Failed = @($outcome.failed).Count
    $result.RemovedReason = $(if (@($outcome.removed).Count -gt 0) { [string]$outcome.removed[0].reason } else { '' })
    $result.Deletes = @($arm.Log.ToArray() | Where-Object { $_.Method -ceq 'DELETE' }).Count
    $result.Violations = $arm.Violations.Count
    $result.AfterScan = & $module { @(Get-Command -Name Invoke-ScanAzRest -ErrorAction SilentlyContinue).Count }
    $result.AfterMapping = & $module { @(Get-Command -Name ConvertTo-ContainerMetadata -ErrorAction SilentlyContinue).Count }
}
catch { $result.Error = [string]$_.FullyQualifiedErrorId + ': ' + [string]$_.Exception.Message }
[System.IO.File]::WriteAllText($OutputPath, (ConvertTo-Json -InputObject $result -Compress))
'@
        $script:ChildScriptPath = Join-Path $TestDrive 'child-first-case.ps1'
        [System.IO.File]::WriteAllText($script:ChildScriptPath, $script:ChildScript)
        $context = New-StagingContext
        $id = Get-ContainerId
        $ref = Add-RestoreCleanupRef -Context $context -Kind 'connect-staging-container' -ResourceId $id
        $inputPath = Join-Path $TestDrive 'child-first-case-input.json'
        $outputPath = Join-Path $TestDrive 'child-first-case-output.json'
        $json = ConvertTo-Json -InputObject ([ordered]@{ Context = $context; Ref = $ref; Metadata = $script:Mapped }) -Depth 12
        [System.IO.File]::WriteAllText($inputPath, $json)
        $null = & $script:Pwsh -NoProfile -NonInteractive -File $script:ChildScriptPath -RepoRoot $script:RepoRoot -InputPath $inputPath -OutputPath $outputPath
        $script:Child = Get-Content -LiteralPath $outputPath -Raw | ConvertFrom-Json
    }

    It 'ran without an error' {
        $script:Child.Error | Should -BeNullOrEmpty
    }

    It 'started with no lib module visible in the scope of the executor' {
        $script:Child.BeforeScan | Should -Be 0
        $script:Child.BeforeMapping | Should -Be 0
    }

    It 'removed the proven container: the handler imported the module of the wrapper and the module of the mapping by itself, so both resolve in the scope of the executor afterwards' {
        $script:Child.Removed | Should -Be 1
        $script:Child.Failed | Should -Be 0
        $script:Child.RemovedReason | Should -BeExactly 'deleted'
        $script:Child.Deletes | Should -Be 1
        $script:Child.Violations | Should -Be 0
        $script:Child.AfterScan | Should -BeGreaterThan 0
        $script:Child.AfterMapping | Should -BeGreaterThan 0
    }
}

Describe 'the executor over the staging container' {

    It 'starts from an unrelated working directory and the real mapping' {
        (Get-Location).Path | Should -BeExactly (Resolve-Path -LiteralPath $TestDrive).Path
        $script:Surface | Should -BeExactly 'real'
    }

    Context 'absent' {
        It 'is skipped with not-found after one GET and no DELETE' {
            $run = Invoke-Cleanup -Container @(@{ Id = (Get-ContainerId) })
            @($run.Outcome.skipped).Count | Should -Be 1
            $run.Outcome.skipped[0].reason | Should -BeExactly 'not-found'
            $run.Outcome.skipped[0].kind | Should -BeExactly 'connect-staging-container'
            @($run.Outcome.removed).Count | Should -Be 0
            @($run.Outcome.failed).Count | Should -Be 0
            @(Get-FakeArmCall -Arm $run.Arm -Method GET).Count | Should -Be 1
            @(Get-FakeArmCall -Arm $run.Arm -Method DELETE).Count | Should -Be 0
            @(Get-FakeArmCall -Arm $run.Arm).Count | Should -Be 1
        }
    }

    Context 'unproven: <Name>' -ForEach $script:UnprovenCase {
        It 'is failed (not-proven) with the reason of the handler, and Remove- is never called: no DELETE' {
            $id = Get-ContainerId
            $run = Invoke-Cleanup -Container @(@{ Id = $id; Variant = $Variant })
            @($run.Outcome.failed).Count | Should -Be 1
            $run.Outcome.failed[0].reason | Should -BeExactly 'not-proven'
            $run.Outcome.failed[0].detail | Should -BeExactly $Detail
            @($run.Outcome.removed).Count | Should -Be 0
            @($run.Outcome.skipped).Count | Should -Be 0
            @(Get-FakeArmCall -Arm $run.Arm -Method DELETE).Count | Should -Be 0
            @(Get-FakeArmCall -Arm $run.Arm).Count | Should -Be 1 -Because 'one GET, the proof read'
            (Test-FakeArmResource -Arm $run.Arm -Id $id) | Should -BeTrue
        }
    }

    Context 'proven' {
        It 'is removed after exactly one DELETE of exactly the container id, with the storage api-version of the committed manifest, through Invoke-CleanupDelete' {
            $id = Get-ContainerId
            $run = Invoke-Cleanup -Container @(@{ Id = $id; Variant = 'proven' })
            @($run.Outcome.removed).Count | Should -Be 1
            $run.Outcome.removed[0].kind | Should -BeExactly 'connect-staging-container'
            $run.Outcome.removed[0].resourceId | Should -BeExactly $id
            $run.Outcome.removed[0].reason | Should -BeExactly 'deleted'
            @($run.Outcome.failed).Count | Should -Be 0
            $deletes = @(Get-FakeArmCall -Arm $run.Arm -Method DELETE)
            $deletes.Count | Should -Be 1
            $deletes[0].Path | Should -BeExactly $id
            $deletes[0].ApiVersion | Should -BeExactly ('api-version=' + $script:ManifestApiVersion)
            $deletes[0].Via | Should -Contain 'Invoke-CleanupDelete'
            $deletes[0].Via | Should -Contain 'Invoke-RestoreCleanup'
            (Test-FakeArmResource -Arm $run.Arm -Id $id) | Should -BeFalse
            @($run.Arm.Violations).Count | Should -Be 0
        }

        It 'is skipped on a second call, with no DELETE' {
            $id = Get-ContainerId
            $first = Invoke-Cleanup -Container @(@{ Id = $id; Variant = 'proven' })
            $second = Invoke-RestoreCleanup -CleanupRefs @($first.Context.Restore.CleanupRefs) -Context $first.Context
            @($second.removed).Count | Should -Be 0
            @($second.skipped).Count | Should -Be 1
            $second.skipped[0].reason | Should -BeExactly 'not-found'
            @(Get-FakeArmCall -Arm $first.Arm -Method DELETE).Count | Should -Be 1
        }

        It 'reports the container as would-remove under -WhatIf and sends no DELETE' {
            $id = Get-ContainerId
            $run = Invoke-Cleanup -Container @(@{ Id = $id; Variant = 'proven' }) -DryRun
            @($run.Outcome.wouldRemove).Count | Should -Be 1
            $run.Outcome.wouldRemove[0].resourceId | Should -BeExactly $id
            @($run.Outcome.removed).Count | Should -Be 0
            @(Get-FakeArmCall -Arm $run.Arm -Method DELETE).Count | Should -Be 0
            (Test-FakeArmResource -Arm $run.Arm -Id $id) | Should -BeTrue
        }
    }

    Context 'the scope checks of the executor come before any handler' {
        It 'fails a ref in the source CELL group with source-protected and makes no ARM call at all' {
            $id = Get-ContainerId -Group $script:SourceRg
            $run = Invoke-Cleanup -Container @(@{ Id = $id; Variant = 'proven' })
            @($run.Outcome.failed).Count | Should -Be 1
            $run.Outcome.failed[0].reason | Should -BeExactly 'source-protected'
            @(Get-FakeArmCall -Arm $run.Arm).Count | Should -Be 0
            (Test-FakeArmResource -Arm $run.Arm -Id $id) | Should -BeTrue
        }

        It 'fails a ref in another protected source group with source-protected and makes no ARM call at all' {
            $id = Get-ContainerId -Group $script:ProtectedRg
            $run = Invoke-Cleanup -Container @(@{ Id = $id; Variant = 'proven' }) -ProtectedGroup @($script:ProtectedRg)
            @($run.Outcome.failed).Count | Should -Be 1
            $run.Outcome.failed[0].reason | Should -BeExactly 'source-protected'
            @(Get-FakeArmCall -Arm $run.Arm).Count | Should -Be 0
        }

        It 'fails a ref of another subscription with outside-twin-scope and makes no ARM call at all' {
            $id = Get-ContainerId -Sub $script:OtherSub
            $run = Invoke-Cleanup -Container @(@{ Id = $id; Variant = 'proven' })
            @($run.Outcome.failed).Count | Should -Be 1
            $run.Outcome.failed[0].reason | Should -BeExactly 'outside-twin-scope'
            @(Get-FakeArmCall -Arm $run.Arm).Count | Should -Be 0
        }

        It 'fails a ref in another group of the twin subscription as handler-error (the handler refuses it): no DELETE, and no call at all' {
            $id = Get-ContainerId -Group $script:OtherRg
            $run = Invoke-Cleanup -Container @(@{ Id = $id; Variant = 'proven' })
            @($run.Outcome.failed).Count | Should -Be 1
            $run.Outcome.failed[0].reason | Should -BeExactly 'handler-error'
            @(Get-FakeArmCall -Arm $run.Arm -Method DELETE).Count | Should -Be 0
            @(Get-FakeArmCall -Arm $run.Arm).Count | Should -Be 0
            (Test-FakeArmResource -Arm $run.Arm -Id $id) | Should -BeTrue
        }
    }

    Context 'a failure of a call' {
        It 'fails a 403 at the read as handler-error and never removes the container' {
            $id = Get-ContainerId
            $run = Invoke-Cleanup -Container @(@{ Id = $id; Variant = 'proven' }) -Fault { param($Arm) Add-FakeArmFault -Arm $Arm -Method GET -Pattern 'containers' -Status 403 -Code 'AuthorizationFailed' }
            @($run.Outcome.failed).Count | Should -Be 1
            $run.Outcome.failed[0].reason | Should -BeExactly 'handler-error'
            @($run.Outcome.removed).Count | Should -Be 0
            @(Get-FakeArmCall -Arm $run.Arm -Method DELETE).Count | Should -Be 0
            (Test-FakeArmResource -Arm $run.Arm -Id $id) | Should -BeTrue
        }

        It 'fails a delete that the service refuses with <Status> as <Reason>, through the real Invoke-CleanupDelete, and never removes the container' -ForEach $script:RefusalCase {
            $id = Get-ContainerId
            $run = Invoke-Cleanup -Container @(@{ Id = $id; Variant = 'proven' }) -Fault { param($Arm) Add-FakeArmFault -Arm $Arm -Method DELETE -Pattern 'containers' -Status $Status -Code 'ServiceCodeOfTheRefusal' }
            @($run.Outcome.failed).Count | Should -Be 1
            $run.Outcome.failed[0].reason | Should -BeExactly $Reason
            $run.Outcome.failed[0].resourceId | Should -BeExactly $id
            @($run.Outcome.removed).Count | Should -Be 0
            @(Get-FakeArmCall -Arm $run.Arm -Method DELETE).Count | Should -Be 1
            (Test-FakeArmResource -Arm $run.Arm -Id $id) | Should -BeTrue
        }

        It 'fails a delete that times out (an answer with no status) as service-error and never removes the container' {
            $id = Get-ContainerId
            $run = Invoke-Cleanup -Container @(@{ Id = $id; Variant = 'proven' }) -Fault { param($Arm) Add-FakeArmFault -Arm $Arm -Method DELETE -Pattern 'containers' -Status 0 }
            @($run.Outcome.failed).Count | Should -Be 1
            $run.Outcome.failed[0].reason | Should -BeExactly 'service-error'
            @($run.Outcome.removed).Count | Should -Be 0
        }

        It 'keeps no message of the service in the entry of a failed ref' {
            $id = Get-ContainerId
            $run = Invoke-Cleanup -Container @(@{ Id = $id; Variant = 'proven' }) -Fault { param($Arm) Add-FakeArmFault -Arm $Arm -Method DELETE -Pattern 'containers' -Status 403 -Code 'AuthorizationFailed' }
            (ConvertTo-Json -InputObject $run.Outcome -Depth 6) | Should -Not -Match 'sentinel'
        }
    }

    Context 'several refs' {
        It 'goes on after a failing ref: a refused one, an unproven one and a proven one give one entry each, and only the proven one is removed' {
            $refused = Get-ContainerId -Group $script:OtherRg -Container 'refused-one'
            $unproven = Get-ContainerId -Container 'unproven-one'
            $proven = Get-ContainerId -Container 'proven-one'
            $run = Invoke-Cleanup -Container @(@{ Id = $refused; Variant = 'proven' }, @{ Id = $unproven; Variant = 'no-run-entry' }, @{ Id = $proven; Variant = 'proven' })
            @($run.Outcome.failed).Count | Should -Be 2
            @($run.Outcome.removed).Count | Should -Be 1
            $run.Outcome.removed[0].resourceId | Should -BeExactly $proven
            $deletes = @(Get-FakeArmCall -Arm $run.Arm -Method DELETE)
            $deletes.Count | Should -Be 1
            $deletes[0].Path | Should -BeExactly $proven
            (Test-FakeArmResource -Arm $run.Arm -Id $unproven) | Should -BeTrue
            (Test-FakeArmResource -Arm $run.Arm -Id $refused) | Should -BeTrue
        }

        It 'fails a ref of another run with run-id-mismatch and makes no ARM call' {
            $arm = New-FakeArm
            Install-FakeArm -Arm $arm
            $context = New-StagingContext
            $id = Get-ContainerId
            $null = Add-FakeArmResource -Arm $arm -Id $id -Property (Get-VariantProperty -Variant 'proven')
            $foreign = [pscustomobject][ordered]@{ kind = 'connect-staging-container'; resourceId = $id; createdByRunId = $script:OtherRun }
            $outcome = Invoke-RestoreCleanup -CleanupRefs @($foreign) -Context $context
            @($outcome.failed).Count | Should -Be 1
            $outcome.failed[0].reason | Should -BeExactly 'run-id-mismatch'
            @($arm.Log.ToArray()).Count | Should -Be 0
        }
    }
}
