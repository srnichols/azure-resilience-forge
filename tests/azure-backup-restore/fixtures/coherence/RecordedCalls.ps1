#Requires -Version 7.4

# The calls that the four Azure Backup restore providers send, recorded IN PROCESS. The proof of the roles and the action map
# (the roles test, which is not part of this repository yet) maps each call that a provider sends to an action and asks the roles to cover it, so it needs the calls from the provider scenarios and not from a
# file: this folder keeps no callset.json (a committed list would be one more pin that breaks when any test adds a call). The sources:
#   the suite scenarios of each provider (the committed templates of the generic provider suite, expanded the way a group does, run through the real Invoke-RestoreProvider over the fake ARM of
#   The stage-module framework), with the end of the drill (the real executor and the real cleanup handlers over a fresh fake) after the completed scenario;
#   the VM provider over the world of tests/unit/azure-backup-restore/CoherenceVmWorld.ps1 for the branches that no suite fixture has (the points listed and not named, the vault identity, the VM that the
#   Backup service makes, a restore into another subscription), each followed by the end of the drill;
#   the warm shell: the real Find-WarmShell and Invoke-WarmShellSwap over a small fake of the machines, on the fixtures of tests/azure-backup-restore/fixtures/warmshell;
#   the constructed calls: what a provider builds on a path that no scenario takes (the lists for no named point, the time ranges of an operational Blob backup), read from the line of the
#   provider's script that builds the path and checked against that text (Get-ConstructedCallSpec): they are not run.
# Every call comes back as {Provider, Source, Method, Path, Scope}: the scope is that of the proof (vault: at or below a Backup vault or a Recovery Services vault; twin: at or below the twin
# group; source: everything else, the subscription-level reads included). This file holds functions only. The suite and the world install a Pester mock of az: call them from a Pester block, after
# the caller dot-sourced FakeArm.ps1 and SuiteSupport.ps1 (the suites), _common.ps1 and CoherenceVmWorld.ps1 (the world) and imported the libraries (ScanEngine.Common, ForgeRunTag, RestoreProvider,
# RestorePreflight, RestoreRole, AzureBackupRest, RestoreWarmShell, StageModule.Common). Nothing here reaches Azure or the network; the ids are the all-ones subscription of the fixtures, the host
# example.invalid and made-up principals.

Set-StrictMode -Version Latest

function Get-DigitGuid {
    <#
    .SYNOPSIS
        A made-up GUID of one repeated digit (the placeholders of the principal, the tenant and the role definition). It is built at run time, so that no file of this folder holds a GUID but the
        all-ones subscription id that the redaction rule allows.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][ValidatePattern('\A[0-9]\z')][string]$Digit)

    '{0}-{1}-{1}-{1}-{2}' -f ([string]::new($Digit[0], 8)), ([string]::new($Digit[0], 4)), ([string]::new($Digit[0], 12))
}

function Get-RecordedCallScope {
    <#
    .SYNOPSIS
        The scope of one call for the proof: vault, twin or source. A path at or below a vault is a vault call whatever group holds the vault; a path at or below the twin group is a twin call
        (the target account of a Blob restore and the role assignments below it included); everything else is a source call (the protected resource, the subscription-level reads).
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)][AllowEmptyString()][string]$Path,
        [Parameter(Mandatory)][string]$TwinGroupId
    )

    $options = [System.Text.RegularExpressions.RegexOptions]::IgnoreCase -bor [System.Text.RegularExpressions.RegexOptions]::CultureInvariant
    if ([regex]::IsMatch($Path, '/providers/Microsoft\.(RecoveryServices/vaults|DataProtection/backupVaults)/[^/]+(/|\z)', $options)) { return 'vault' }
    $ignoreCase = [System.StringComparison]::OrdinalIgnoreCase
    if ($Path.Equals($TwinGroupId, $ignoreCase) -or $Path.StartsWith($TwinGroupId + '/', $ignoreCase)) { return 'twin' }
    'source'
}

function ConvertTo-RecordedCall {
    <#
    .SYNOPSIS
        The calls of a log (entries with Method and Path) from an index on, as records of the proof.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject[]])]
    param(
        [Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Log,
        [Parameter(Mandatory)][string]$Provider,
        [Parameter(Mandatory)][string]$Source,
        [Parameter(Mandatory)][string]$TwinGroupId,
        [int]$From = 0
    )

    for ($index = $From; $index -lt $Log.Count; $index++) {
        $path = [string]$Log[$index].Path
        [pscustomobject]@{ Provider = $Provider; Source = $Source; Method = [string]$Log[$index].Method; Path = $path; Scope = (Get-RecordedCallScope -Path $path -TwinGroupId $TwinGroupId) }
    }
}

function Initialize-RecordedSuite {
    <#
    .SYNOPSIS
        The generic provider suite of one provider, ready to run: the committed template expanded the way the harnesses expand it, the imported fixture, the suite object and the
        twin group id. Call it from a Pester block.
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'It builds objects in memory and expands a fixture into a folder of the test.')]
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][ValidateSet('azure-backup-vm', 'azure-backup-disk', 'azure-backup-files', 'azure-backup-blob')][string]$Provider,
        [Parameter(Mandatory)][string]$RepoRoot,
        [Parameter(Mandatory)][string]$Work
    )

    $fixtures = Join-Path $RepoRoot 'tests' 'azure-backup-restore' 'fixtures' 'providers'
    $template = $(if ($Provider -ceq 'azure-backup-vm') { Join-Path $fixtures $Provider } else { Join-Path $fixtures $Provider 'suite' })
    $handlers = Join-Path $RepoRoot 'src' 'scripts' 'dr-pipeline' 'stage-modules' 'restore' 'cleanup'
    $placeholder = @{
        '<subscription>' = '00000000-0000-0000-0000-000000000003'; '<service-url>' = 'https://example.invalid'; '<handler-root>' = $handlers
        '<principal>' = (Get-DigitGuid -Digit '3'); '<tenant>' = (Get-DigitGuid -Digit '2'); '<role-definition>' = (Get-DigitGuid -Digit '4')
    }
    $target = Join-Path $Work $Provider
    $null = Expand-SuiteFixture -SourceDir $template -TargetDir $target -Placeholder $placeholder
    $fixture = Import-SuiteFixture -FixtureDir $target
    if (@($fixture.Problems).Count -gt 0) { throw "The suite fixture of $Provider has problems: $(@($fixture.Problems) -join '; ')" }
    $script = Join-Path $RepoRoot 'src' 'scripts' 'dr-pipeline' 'stage-modules' 'restore' "$Provider.ps1"
    $suite = [pscustomobject]@{ ProviderScript = $script; ProviderId = $Provider; ProviderRoot = [System.IO.Path]::GetDirectoryName($script); Kind = [string]$fixture.Scenario.provider.kind; ArtifactRoot = [System.Collections.Generic.List[string]]::new() }
    $twin = '/subscriptions/{0}/resourceGroups/{1}' -f $fixture.Scenario.context.subscriptionId, $fixture.Scenario.context.twinRg
    [pscustomobject]@{ Suite = $suite; Fixture = $fixture; Twin = $twin }
}

function Get-RecordedSuiteCall {
    <#
    .SYNOPSIS
        The calls of every scenario of the generic provider suite of one provider, and of the end of the drill after each completed scenario. The template is the committed fixture of the
        provider, expanded the way the harnesses expand it. Call it from a Pester block.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject[]])]
    param(
        [Parameter(Mandatory)][ValidateSet('azure-backup-vm', 'azure-backup-disk', 'azure-backup-files', 'azure-backup-blob')][string]$Provider,
        [Parameter(Mandatory)][string]$RepoRoot,
        [Parameter(Mandatory)][string]$Work
    )

    $setup = Initialize-RecordedSuite -Provider $Provider -RepoRoot $RepoRoot -Work $Work
    $suite = $setup.Suite
    $fixture = $setup.Fixture
    $twin = $setup.Twin
    $record = [System.Collections.Generic.List[object]]::new()
    foreach ($scenario in @($fixture.Scenario.scenarios)) {
        $run = Invoke-SuiteScenario -Suite $suite -Fixture $fixture -Scenario $scenario
        foreach ($call in @(ConvertTo-RecordedCall -Log $run.Arm.Log.ToArray() -Provider $Provider -Source "suite: $($scenario.name)" -TwinGroupId $twin)) { $record.Add($call) }
        if ([string]$scenario.kind -ceq 'completed' -and $null -ne $run.Result) {
            $drill = Invoke-SuiteScenario -Suite $suite -Fixture $fixture -Scenario $scenario
            if ($null -eq $drill.Result) { throw "The completed scenario '$($scenario.name)' of $Provider did not complete a second time." }
            $before = $drill.Arm.Log.Count
            $null = Invoke-SuiteEndOfDrill -Fixture $fixture -Run $drill
            foreach ($call in @(ConvertTo-RecordedCall -Log $drill.Arm.Log.ToArray() -Provider $Provider -Source "suite drill: $($scenario.name)" -TwinGroupId $twin -From $before)) { $record.Add($call) }
        }
    }
    Remove-SuiteArtifactFolder -Suite $suite
    $record.ToArray()
}

function Get-SuiteScenarioResult {
    <#
    .SYNOPSIS
        The result of every scenario of the generic provider suite of one provider, as {Name, Kind, Result, Error, VaultId}: the object that Invoke-RestoreProvider returned (or $null when the call
        raised) and the id of the vault that the fixture names as the source vault of a restored ref (empty when it names none). Call it from a Pester block.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject[]])]
    param(
        [Parameter(Mandatory)][ValidateSet('azure-backup-vm', 'azure-backup-disk', 'azure-backup-files', 'azure-backup-blob')][string]$Provider,
        [Parameter(Mandatory)][string]$RepoRoot,
        [Parameter(Mandatory)][string]$Work
    )

    $setup = Initialize-RecordedSuite -Provider $Provider -RepoRoot $RepoRoot -Work $Work
    $vaultId = ''
    $expected = $setup.Fixture.Scenario.PSObject.Properties['expected']
    if ($null -ne $expected -and $null -ne $expected.Value.PSObject.Properties['sourceVaultId']) { $vaultId = [string]$expected.Value.sourceVaultId }
    foreach ($scenario in @($setup.Fixture.Scenario.scenarios)) {
        $run = Invoke-SuiteScenario -Suite $setup.Suite -Fixture $setup.Fixture -Scenario $scenario
        [pscustomobject]@{ Name = [string]$scenario.name; Kind = [string]$scenario.kind; Result = $run.Result; Error = $run.Error; VaultId = $vaultId }
    }
    Remove-SuiteArtifactFolder -Suite $setup.Suite
}

function Get-RecordedVmWorldCall {
    <#
    .SYNOPSIS
        The calls of one restore of the VM provider over the world of CoherenceVmWorld.ps1, and of the end of the drill that follows it. Variant: attach (the points listed and the newest one
        chosen), vault-identity (the system identity of the vault restores, through the role helper), backup-service (the Backup service makes the VM) or isolated (a restore into another
        subscription than the vault). Call it from a Pester block that took the guards of the world.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject[]])]
    param(
        [Parameter(Mandatory)][ValidateSet('attach', 'vault-identity', 'backup-service', 'isolated')][string]$Variant,
        [Parameter(Mandatory)][string]$RepoRoot,
        [Parameter(Mandatory)][string]$Artifacts
    )

    $tenant = Get-DigitGuid -Digit '4'
    $setting = @{}
    $override = @{}
    switch ($Variant) {
        'vault-identity' { $setting = @{ VaultIdentity = $true }; $override = @{ restoreIdentity = 'vault-system-identity' } }
        'backup-service' { $override = @{ vmCreation = 'backup-service' } }
        'isolated' {
            $point = @{ Name = '500'; Time = (Get-CoherenceIso -Value ([datetime]::UtcNow.AddDays(-1))); Tier = @(@{ type = 'HardenedRP'; status = 'Valid' }) }
            $body = @{ properties = @{ storageProfile = @{ osDisk = @{ name = 'os'; managedDisk = @{ id = 'x' } }; dataDisks = @() } } }
            $setting = @{ VaultSub = (Get-DigitGuid -Digit '9'); VaultIdentity = $true; VaultTenant = $tenant; SubscriptionTenant = $tenant; VaultCsr = 'Enabled'; PointList = @{ 'vm-source-01' = @($point) }; SourceVmBody = $body }
        }
    }
    $providerPath = Join-Path $RepoRoot 'src' 'scripts' 'dr-pipeline' 'stage-modules' 'restore' 'azure-backup-vm.ps1'
    $handlers = Join-Path $RepoRoot 'src' 'scripts' 'dr-pipeline' 'stage-modules' 'restore' 'cleanup'
    $world = New-CoherenceVmWorld -Setting $setting -ArtifactsDir $Artifacts
    $call = Invoke-CoherenceVmProvider -ProviderPath $providerPath -Context $world.Context -Option (Get-CoherenceVmOption -World $world -Override $override)
    if ($null -ne $call.Error) { throw "The VM provider raised $($call.Error.FullyQualifiedErrorId) in the world variant '$Variant': $($call.Error.Exception.Message)" }
    $result = $call.Output[0]
    if ($null -ne $result.PSObject.Properties['failure']) { throw "The VM provider failed in the world variant '$Variant': $($result.failure.reason)" }
    $null = Invoke-RestoreCleanup -CleanupRefs @($result.cleanupRefs) -Context $world.Context -HandlerRoot $handlers
    $twin = [string]$world.Cloud.Id.Group
    @(ConvertTo-RecordedCall -Log $world.Az.Calls.ToArray() -Provider 'azure-backup-vm' -Source "world: $Variant" -TwinGroupId $twin)
}

function Get-RecordedWarmShellCall {
    <#
    .SYNOPSIS
        The calls of the real warm-shell module, as the VM provider makes them for a compatible shell: Find-WarmShell (the restored disk, the machines of the twin group, the OS disk of the
        shell, the compute SKUs) and Invoke-WarmShellSwap (the shell with its instance view, deallocate, the PATCH of the storage profile, start). Call it from a Pester block.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject[]])]
    param(
        [Parameter(Mandatory)][string]$RepoRoot,
        [Parameter(Mandatory)][string]$Artifacts
    )

    $folder = Join-Path $RepoRoot 'tests' 'azure-backup-restore' 'fixtures' 'warmshell'
    $read = { param([string]$Name) ConvertFrom-Json -InputObject ([System.IO.File]::ReadAllText((Join-Path $folder "$Name.json"))) -AsHashtable }
    $world = [pscustomobject]@{
        Vm = (& $read 'vm-shell'); Other = (& $read 'vm-other'); ShellDisk = (& $read 'disk-shell-os'); RestoredOs = (& $read 'disk-restored-os'); RestoredData = (& $read 'disk-restored-data'); Sku = (& $read 'skus')
        Power = 'PowerState/running'; Prov = 'Succeeded'; PowerQueue = [System.Collections.Generic.Queue[string]]::new(); ProvQueue = [System.Collections.Generic.Queue[string]]::new()
    }
    $clock = [pscustomobject]@{ Now = [datetime]::new(2026, 11, 10, 20, 0, 0, [System.DateTimeKind]::Utc) }
    $now = { $clock.Now }.GetNewClosure()
    $sleep = { param([double]$Seconds) $clock.Now = $clock.Now.AddSeconds($Seconds) }.GetNewClosure()
    $vmBody = {
        param([bool]$Expand)
        $body = ConvertFrom-Json -InputObject (ConvertTo-Json -InputObject $world.Vm -Depth 20) -AsHashtable
        if ($world.PowerQueue.Count -gt 0) { $world.Power = $world.PowerQueue.Dequeue() }
        if ($world.ProvQueue.Count -gt 0) { $world.Prov = $world.ProvQueue.Dequeue() }
        $body.properties['provisioningState'] = $world.Prov
        if ($Expand) { $body.properties['instanceView'] = @{ statuses = @(@{ code = 'ProvisioningState/succeeded' }, @{ code = $world.Power }) } }
        $body
    }.GetNewClosure()
    $disk = {
        param($call)
        $name = ($call.Path -split '/')[-1]
        foreach ($candidate in @($world.RestoredOs, $world.RestoredData, $world.ShellDisk)) { if ($candidate.name -ceq $name) { return $candidate } }
        $null
    }.GetNewClosure()
    $state = New-AzRestState
    [void](Set-AzRestRoutes -State $state -Route @(
            @{ Method = 'GET'; Pattern = '/providers/Microsoft\.Compute/disks/[^/]+$'; Reply = $disk }
            @{ Method = 'GET'; Pattern = '/providers/Microsoft\.Compute/virtualMachines/vm-warm-shell$'; Reply = { param($call) & $vmBody $call.UriParameter.ContainsKey('$expand') }.GetNewClosure() }
            @{ Method = 'GET'; Pattern = '/providers/Microsoft\.Compute/virtualMachines/vm-other$'; Reply = { $world.Other }.GetNewClosure() }
            @{ Method = 'GET'; Pattern = '/resourceGroups/[^/]+/providers/Microsoft\.Compute/virtualMachines$'; Reply = { @{ value = @($world.Other, $world.Vm) } }.GetNewClosure() }
            @{ Method = 'GET'; Pattern = '/subscriptions/[^/]+/providers/Microsoft\.Compute/skus$'; Reply = { $world.Sku }.GetNewClosure() }
            @{ Method = 'POST'; Pattern = '/virtualMachines/vm-warm-shell/deallocate$'; Reply = { foreach ($word in @('PowerState/deallocating', 'PowerState/deallocating', 'PowerState/deallocated')) { $world.PowerQueue.Enqueue($word) }; $null }.GetNewClosure() }
            @{ Method = 'POST'; Pattern = '/virtualMachines/vm-warm-shell/start$'; Reply = { foreach ($word in @('PowerState/starting', 'PowerState/starting', 'PowerState/running')) { $world.PowerQueue.Enqueue($word) }; $null }.GetNewClosure() }
            @{ Method = 'PATCH'; Pattern = '/virtualMachines/vm-warm-shell$'; Reply = {
                    param($call)
                    $clock.Now = $clock.Now.AddSeconds(21)
                    $storage = $call.Body.properties.storageProfile
                    $world.Vm.properties.storageProfile.osDisk.managedDisk['id'] = $storage.osDisk.managedDisk.id
                    $world.Vm.properties.storageProfile['dataDisks'] = @($storage.dataDisks)
                    foreach ($word in @('Updating', 'Succeeded')) { $world.ProvQueue.Enqueue($word) }
                    $null
                }.GetNewClosure() }
        ))
    $context = New-RestoreTestContext -ArtifactsDir $Artifacts
    $base = '/subscriptions/{0}/resourceGroups/{1}/providers/Microsoft.Compute' -f $context.Twin.SubscriptionId, $context.Twin.ResourceGroup
    $osId = "$base/disks/restored-os-0"
    $dataId = "$base/disks/restored-data-1"
    $found = Find-WarmShell -Context $context -RestoredDisk $osId -Mode 'prefer'
    if ($found.State -cne 'found') { throw "The warm-shell scenario found no shell: $($found.State) $($found.Reason)" }
    $swap = Invoke-WarmShellSwap -Context $context -Shell ([string]$found.Shell.Id) -RestoredDisk @($osId, $dataId) -NowScript $now -SleepScript $sleep -PollIntervalSeconds 1
    if ($swap.State -cne 'completed') { throw "The warm-shell scenario did not swap: $($swap.State) $($swap.Reason)" }
    $twin = '/subscriptions/{0}/resourceGroups/{1}' -f $context.Twin.SubscriptionId, $context.Twin.ResourceGroup
    @(ConvertTo-RecordedCall -Log $state.Calls.ToArray() -Provider 'azure-backup-vm' -Source 'warm shell: prefer and swap' -TwinGroupId $twin)
}

function Get-ConstructedCallSpec {
    <#
    .SYNOPSIS
        The calls that a provider builds on a path that no scenario of the suites takes, because the suites name the point (the instances of a Backup vault listed and the points of a backup instance
        listed for no named point: Disk and Blob; the restorable time ranges of an operational Blob backup; the protected items of a Recovery Services vault listed and the points of a protected item
        listed for no named point: Files). One row each: the provider, the method, the base of the path (a Recovery Services vault, a protected item, a Backup vault or a backup instance), its last
        segment, and a pattern for the line of the provider's script that builds the path, which must match exactly once (Get-ConstructedCallProblem), so that a script that builds another path
        sends the proof back to this table. unverified: these calls are read from the code, no scenario ran them.
    #>
    [CmdletBinding()]
    [OutputType([hashtable[]])]
    param()

    @(
        @{ Provider = 'azure-backup-files'; Method = 'GET'; Base = 'recovery-services-vault'; Segment = 'backupProtectedItems'; Text = '-Path \(\$Option\.VaultId \+ ''/backupProtectedItems''\)' }
        @{ Provider = 'azure-backup-files'; Method = 'GET'; Base = 'protected-item'; Segment = 'recoveryPoints'; Text = '-Path \(\$ItemId \+ ''/recoveryPoints''\)' }
        @{ Provider = 'azure-backup-disk'; Method = 'GET'; Base = 'backup-vault'; Segment = 'backupInstances'; Text = '-Path \(\$Option\.VaultId \+ ''/backupInstances''\)' }
        @{ Provider = 'azure-backup-disk'; Method = 'GET'; Base = 'backup-instance'; Segment = 'recoveryPoints'; Text = '-Path \(\$InstanceId \+ ''/recoveryPoints''\)' }
        @{ Provider = 'azure-backup-blob'; Method = 'GET'; Base = 'backup-vault'; Segment = 'backupInstances'; Text = '\$path = "\$VaultId/backupInstances"' }
        @{ Provider = 'azure-backup-blob'; Method = 'GET'; Base = 'backup-instance'; Segment = 'recoveryPoints'; Text = '-Path \(\$InstanceId \+ ''/recoveryPoints''\)' }
        @{ Provider = 'azure-backup-blob'; Method = 'POST'; Base = 'backup-instance'; Segment = 'findRestorableTimeRanges'; Text = '-Method ''POST'' -Path "\$InstanceId/findRestorableTimeRanges"' }
    )
}

function Get-ConstructedCall {
    <#
    .SYNOPSIS
        The calls of Get-ConstructedCallSpec as records of the proof ({Provider, Source, Method, Path, Scope}), on made-up names below the all-ones subscription. Nothing is run: the path is the
        base of the row and its last segment.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject[]])]
    param()

    $group = '/subscriptions/00000000-0000-0000-0000-000000000003/resourceGroups/rg-vault'
    $recoveryVault = "$group/providers/Microsoft.RecoveryServices/vaults/rsv-constructed"
    $backupVault = "$group/providers/Microsoft.DataProtection/backupVaults/bv-constructed"
    $base = @{
        'recovery-services-vault' = $recoveryVault
        'protected-item'          = "$recoveryVault/backupFabrics/Azure/protectionContainers/c-constructed/protectedItems/p-constructed"
        'backup-vault'            = $backupVault
        'backup-instance'         = "$backupVault/backupInstances/bi-constructed"
    }
    $twin = '/subscriptions/00000000-0000-0000-0000-000000000003/resourceGroups/rg-twin-constructed'
    foreach ($spec in @(Get-ConstructedCallSpec)) {
        $path = '{0}/{1}' -f $base[[string]$spec.Base], $spec.Segment
        [pscustomobject]@{ Provider = [string]$spec.Provider; Source = "constructed: $($spec.Method) $($spec.Base)/$($spec.Segment)"; Method = [string]$spec.Method; Path = $path; Scope = (Get-RecordedCallScope -Path $path -TwinGroupId $twin) }
    }
}

function Get-ConstructedCallProblem {
    <#
    .SYNOPSIS
        What is wrong with the text of a provider's script for one row of Get-ConstructedCallSpec: the line that builds the path is not there exactly once. A script that builds another path, or this
        one twice, has to be read again by whoever changed it.
    #>
    [CmdletBinding()]
    [OutputType([string[]])]
    param([Parameter(Mandatory)][hashtable]$Spec, [Parameter(Mandatory)][AllowEmptyString()][string]$ProviderText)

    $count = [regex]::Matches($ProviderText, [string]$Spec.Text, [System.Text.RegularExpressions.RegexOptions]::CultureInvariant).Count
    if ($count -ne 1) { [string[]]@("the script of $($Spec.Provider) holds the line that builds $($Spec.Method) .../$($Spec.Segment) $count times and the proof expects it once: read the provider again and fix Get-ConstructedCallSpec") }
}
