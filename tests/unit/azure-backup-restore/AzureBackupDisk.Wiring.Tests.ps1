#Requires -Version 7.4
#Requires -Modules Pester

# what the wiring changed in the provider azure-backup-disk (src/scripts/dr-pipeline/stage-modules/restore/azure-backup-disk.ps1), in tests that are new:
# options.index ( the position of the disk in a batch, 0 to 499, the index of the default name of the target disk) and, in later parts of this file,
# the selection of the point. The cloud is the fake az of tests/azure-backup-restore/_common.ps1 behind the real Invoke-ScanAzRest, over the synthetic fixtures (no Backup vault was available to read). Nothing reaches Azure.

[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'The helpers of the test build objects and routes in memory.')]
param()

BeforeDiscovery {
    $script:BadIndexCase = @(
        @{ Name = '500, one past the last'; Value = 500 }
        @{ Name = '-1'; Value = -1 }
        @{ Name = '10000'; Value = 10000 }
        @{ Name = 'the fraction 1.5'; Value = 1.5 }
        @{ Name = 'a double that is a whole number'; Value = 3.0 }
        @{ Name = 'the text 3'; Value = '3' }
        @{ Name = 'the boolean true'; Value = $true }
        @{ Name = 'a list of one number'; Value = @(3) }
        @{ Name = 'an object'; Value = @{ value = 3 } }
        @{ Name = 'an empty text'; Value = '' }
    )
    $script:GoodIndexCase = @(
        @{ Name = 'none (the default is 0)'; Value = $null; Expected = 0 }
        @{ Name = '0'; Value = 0; Expected = 0 }
        @{ Name = '3'; Value = 3; Expected = 3 }
        @{ Name = 'a long 7'; Value = [long]7; Expected = 7 }
        @{ Name = '499, the last'; Value = 499; Expected = 499 }
    )
}

BeforeAll {
    . (Join-Path $PSScriptRoot '..' '..' 'azure-backup-restore' '_common.ps1')
    $script:RepoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..' '..' '..')).Path
    $script:LibDir = Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'lib'
    $script:ProviderPath = Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'stage-modules' 'restore' 'azure-backup-disk.ps1'
    $script:FixtureDir = Join-Path $script:RepoRoot 'tests' 'azure-backup-restore' 'fixtures' 'providers' 'azure-backup-disk' 'synthetic'
    $script:ModuleNamesBefore = @(Get-Module -All | ForEach-Object { $_.Name })
    $script:NoAzure = Enter-NoAzureGuard -Root $TestDrive
    $script:ExitCodeBefore = Get-TestExitCodeState
    foreach ($name in 'ScanEngine.Common', 'ForgeRunTag', 'AzureBackupRest', 'RestorePreflight', 'RestoreRole', 'RestoreProvider', 'StageModule.Common') {
        Import-Module (Join-Path $script:LibDir "$name.psm1") -ErrorAction Stop
    }

    $script:Sub = '00000000-0000-0000-0000-000000000003'
    $script:Principal = 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa'
    $script:Tenant = 'bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb'
    $script:RoleGuid = '55555555-5555-5555-5555-555555555555'
    $script:Run = 'dr-20261105-0a1b2c3d'
    $script:TwinGroupName = 'rg-forge-dt-test'
    $script:VaultId = "/subscriptions/$script:Sub/resourceGroups/rg-bkp-vault/providers/Microsoft.DataProtection/backupVaults/bv-disk-01"
    $script:InstanceId = "$script:VaultId/backupInstances/bi-disk-01"
    $script:PointId = "$script:InstanceId/recoveryPoints/rp-0001"
    $script:SourceDiskId = "/subscriptions/$script:Sub/resourceGroups/rg-source/providers/Microsoft.Compute/disks/disk-src-01"
    $script:TwinId = "/subscriptions/$script:Sub/resourceGroups/$script:TwinGroupName"

    function Read-DiskFixture {
        param([Parameter(Mandatory)][string]$Name, [hashtable]$Replace = @{})
        $text = Get-Content -LiteralPath (Join-Path $script:FixtureDir $Name) -Raw -Encoding utf8
        foreach ($key in $Replace.Keys) { $text = $text.Replace([string]$key, [string]$Replace[$key]) }
        $document = ConvertFrom-Json -InputObject $text -AsHashtable
        if ($document.ContainsKey('body')) { return $document['body'] }
        @{ value = $document['value'] }
    }

    # The default name of the target disk of one index, as the provider derives it.
    function Get-DiskName {
        param([int]$Index = 0)
        New-RestoreResourceName -RunId $script:Run -Index $Index -Prefix 'rst'
    }

    # A fake az for the pre-flight of a disk restore whose target disk is already there and tagged with the run: the provider then adopts it and writes nothing, so a call shows the
    # name that the index made without a restore job. A call that no route answers is a violation of the state.
    function New-DiskWorld {
        param([int]$Index = 0, [string]$TargetName = '', [object[]]$Extra = @(), [string]$ContextSubscription = '')
        $subscription = $(if ($ContextSubscription.Length -gt 0) { $ContextSubscription } else { $script:Sub })
        $context = New-RestoreTestContext -RunId $script:Run -SubscriptionId $subscription -TwinRg $script:TwinGroupName
        $name = $(if ($TargetName.Length -gt 0) { $TargetName } else { Get-DiskName -Index $Index })
        $target = "$script:TwinId/providers/Microsoft.Compute/disks/$name"
        $disk = Read-DiskFixture -Name 'restored-disk.json'
        $disk['id'] = $target
        $disk['name'] = $name
        $disk['tags'] = @{ drillId = $script:Run; 'forge-ttl-minutes' = '480' }
        $state = New-AzRestState
        $notFound = @{ Status = 404; Code = 'ResourceNotFound' }
        $route = @(
            @{ Method = 'GET'; Pattern = [regex]::Escape($script:VaultId) + '$'; Body = (Read-DiskFixture -Name 'backup-vault.json' -Replace @{ '<guid-1>' = $script:Principal; '<guid-2>' = $script:Tenant }) }
            @{ Method = 'GET'; Pattern = [regex]::Escape($script:InstanceId) + '$'; Body = (Read-DiskFixture -Name 'backup-instance.json') }
            @{ Method = 'GET'; Pattern = [regex]::Escape($script:PointId) + '$'; Body = (Read-DiskFixture -Name 'recovery-point-operational.json') }
            @{ Method = 'GET'; Pattern = [regex]::Escape($script:SourceDiskId) + '$'; Body = (Read-DiskFixture -Name 'source-disk.json') }
            @{ Method = 'GET'; Pattern = '/providers/Microsoft\.Authorization/roleDefinitions$'; RequireParameter = '$filter'; Body = (Read-DiskFixture -Name 'role-custom-disk-restore-target.json' -Replace @{ '<guid-5>' = $script:RoleGuid }) }
            @{ Method = 'GET'; Pattern = '/providers/Microsoft\.Authorization/permissions$'; Body = @{ value = @(@{ actions = @('*'); notActions = @(); dataActions = @(); notDataActions = @() }) } }
            @{ Method = 'GET'; Pattern = [regex]::Escape($script:TwinId) + '/providers/Microsoft\.Resources/tags/default$'; Body = @{ properties = @{ tags = @{} } } }
            @{ Method = 'GET'; Pattern = [regex]::Escape($target) + '$'; Body = $disk }
            @{ Method = 'GET'; Pattern = [regex]::Escape($target) + '/providers/Microsoft\.Resources/tags/default$'; Body = @{ properties = @{ tags = $disk['tags'] } } }
            @{ Method = '*'; Pattern = '.*'; Fail = $notFound }
        )
        [void](Set-AzRestRoutes -State $state -Route (@($Extra) + $route))
        [pscustomobject]@{ State = $state; Context = $context; Target = $target; Options = @{ vaultId = $script:VaultId; sourceDiskId = $script:SourceDiskId; recoveryPoint = @{ id = $script:PointId } } }
    }

    function Invoke-DiskProvider {
        param([Parameter(Mandatory)][pscustomobject]$World, [switch]$Preflight)
        Push-Location $TestDrive
        try {
            $arguments = @{ Context = $World.Context; Options = $World.Options }
            if ($Preflight) { $arguments['Preflight'] = $true }
            [pscustomobject]@{ Output = @(& $script:ProviderPath @arguments); Error = $null }
        }
        catch { [pscustomobject]@{ Output = @(); Error = $_ } }
        finally { Pop-Location }
    }
}

AfterAll {
    Restore-TestExitCodeState -State $script:ExitCodeBefore
    Exit-NoAzureGuard -Saved $script:NoAzure
    Remove-TestModuleSince -Before $script:ModuleNamesBefore -RepoRoot $script:RepoRoot
}

Describe 'options.index of the Disk provider' {

    It 'refuses the index <Name> as customer-config with the reason index-invalid, before any call' -ForEach $script:BadIndexCase {
        $world = New-DiskWorld
        $world.Options['index'] = $Value
        $run = Invoke-DiskProvider -World $world -Preflight
        $run.Error | Should -BeNullOrEmpty -Because "$($run.Error)"
        $checks = @($run.Output[0].checks)
        $checks.Count | Should -Be 1
        $checks[0].id | Should -BeExactly 'customer-config'
        $checks[0].state | Should -BeExactly 'unavailable'
        $checks[0].reason | Should -BeExactly 'index-invalid'
        $world.State.Calls.Count | Should -Be 0
    }

    It 'takes the index <Name> and names the target disk from it: the default name carries the index' -ForEach $script:GoodIndexCase {
        $world = New-DiskWorld -TargetName (Get-DiskName -Index $Expected)
        if ($null -ne $Value) { $world.Options['index'] = $Value }
        $run = Invoke-DiskProvider -World $world
        $run.Error | Should -BeNullOrEmpty -Because "$($run.Error)"
        $result = $run.Output[0]
        $result.PSObject.Properties['failure'] | Should -BeNullOrEmpty
        @($result.restoredRefs).Count | Should -Be 1
        $result.restoredRefs[0].resourceId | Should -BeExactly "$script:TwinId/providers/Microsoft.Compute/disks/$(Get-DiskName -Index $Expected)"
        $result.cleanupRefs[0].resourceId | Should -BeExactly $result.restoredRefs[0].resourceId
        @($world.State.Calls | Where-Object { $_.Method -cne 'GET' }).Count | Should -Be 0
        $world.State.Violations.Count | Should -Be 0
    }

    It 'gives the as-built name at index 0 and another name at index 3, and the ref follows the name' {
        (Get-DiskName -Index 0) | Should -Not -BeExactly (Get-DiskName -Index 3)
        $world = New-DiskWorld -TargetName (Get-DiskName -Index 0)
        $world.Options['index'] = 3
        [void](Invoke-DiskProvider -World $world)
        # the disk of index 3 is not there (only the one of index 0 is), so the provider asked for the name of index 3 and a restore would have created that one
        @($world.State.Calls | Where-Object { $_.Method -ceq 'GET' -and $_.Path -like "*/disks/$(Get-DiskName -Index 3)" }).Count | Should -BeGreaterOrEqual 1
        @($world.State.Calls | Where-Object { $_.Path -like "*/disks/$(Get-DiskName -Index 0)" }).Count | Should -Be 0
    }

    It 'leaves a name that the caller gave alone: the index changes the default name only' {
        $world = New-DiskWorld -TargetName 'disk-given-01'
        $world.Options['targetDiskName'] = 'disk-given-01'
        $world.Options['index'] = 3
        $run = Invoke-DiskProvider -World $world
        $run.Error | Should -BeNullOrEmpty -Because "$($run.Error)"
        $run.Output[0].restoredRefs[0].resourceId | Should -BeExactly "$script:TwinId/providers/Microsoft.Compute/disks/disk-given-01"
    }

    It 'checks the index after the ids of the vault and of the disk and before the name' {
        $world = New-DiskWorld
        $world.Options['index'] = 500
        $world.Options['sourceDiskId'] = 'not an id'
        $run = Invoke-DiskProvider -World $world -Preflight
        $run.Output[0].checks[0].reason | Should -BeExactly 'source-disk-id-invalid'
        $world.Options['sourceDiskId'] = $script:SourceDiskId
        $world.Options['targetDiskName'] = 'bad/name'
        $run = Invoke-DiskProvider -World $world -Preflight
        $run.Output[0].checks[0].reason | Should -BeExactly 'index-invalid'
    }

    It 'reads the option once, with a literal key' {
        $text = [System.IO.File]::ReadAllText($script:ProviderPath)
        [regex]::Matches($text, "\`$Options\['index'\]").Count | Should -Be 1
    }
}

Describe 'a pre-flight of the Disk provider records no cleanup ref and sends no write' {

    It 'leaves the cleanup refs of the context empty and sends reads only, where the real run on the same context records the ref of the disk' {
        $world = New-DiskWorld
        $pre = Invoke-DiskProvider -World $world -Preflight
        $pre.Error | Should -BeNullOrEmpty -Because "$($pre.Error)"
        @($world.Context.Restore.CleanupRefs).Count | Should -Be 0
        @($world.State.Calls | Where-Object { $_.Method -cne 'GET' }).Count | Should -Be 0
        $real = Invoke-DiskProvider -World $world
        $real.Error | Should -BeNullOrEmpty -Because "$($real.Error)"
        @($world.Context.Restore.CleanupRefs | ForEach-Object { $_.kind }) | Should -Be @('disk')
    }

    It 'records no ref and sends no call when the pre-flight is unavailable before its first read' {
        $world = New-DiskWorld
        $world.Options['index'] = 500
        $pre = Invoke-DiskProvider -World $world -Preflight
        $pre.Output[0].checks[0].reason | Should -BeExactly 'index-invalid'
        @($world.Context.Restore.CleanupRefs).Count | Should -Be 0
        $world.State.Calls.Count | Should -Be 0
    }
}

Describe 'the choice of the recovery point in the Disk provider' {

    BeforeAll {
        function New-DiskPointBody {
            param([Parameter(Mandatory)][string]$Name, [Parameter(Mandatory)][datetime]$Time, [string]$Store = 'OperationalStore')
            @{
                id         = "$script:InstanceId/recoveryPoints/$Name"
                name       = $Name
                type       = 'Microsoft.DataProtection/backupVaults/backupInstances/recoveryPoints'
                properties = @{
                    objectType                     = 'AzureBackupDiscreteRecoveryPoint'
                    friendlyName                   = $Name
                    recoveryPointId                = $Name
                    recoveryPointTime              = $Time.ToUniversalTime().ToString("yyyy-MM-dd'T'HH:mm:ss'Z'", [cultureinfo]::InvariantCulture)
                    recoveryPointType              = 'Incremental'
                    recoveryPointState             = 'Completed'
                    recoveryPointDataStoresDetails = @(@{ type = $Store; state = 'COMMITTED'; id = "ds-$Name"; visible = $true })
                }
            }
        }

        # The instance list (the instance of the fixture, found by its data source), the list of its points (a second page when Paged) and each point by its id.
        function Get-SelectionRoute {
            param([hashtable[]]$Point = @(), [switch]$Paged, [switch]$NoInstance, [switch]$NeverEnding)
            $list = [regex]::Escape($script:InstanceId) + '/recoveryPoints$'
            $route = [System.Collections.Generic.List[hashtable]]::new()
            $instance = [System.Collections.Generic.List[object]]::new()
            if (-not $NoInstance) { $instance.Add((Read-DiskFixture -Name 'backup-instance.json')) }
            $route.Add(@{ Method = 'GET'; Pattern = [regex]::Escape($script:VaultId) + '/backupInstances$'; Body = @{ value = $instance.ToArray() } })
            $next = "https://management.azure.com$script:InstanceId/recoveryPoints`?api-version=2025-09-01&`$skipToken=page2"
            if ($NeverEnding) { $route.Add(@{ Method = 'GET'; Pattern = $list; Body = @{ value = @(); nextLink = $next } }) }
            elseif ($Paged -and $Point.Count -gt 1) {
                $route.Add(@{ Method = 'GET'; Pattern = $list; RequireParameter = '$skipToken'; Body = @{ value = @($Point | Select-Object -Skip 1) } })
                $route.Add(@{ Method = 'GET'; Pattern = $list; Body = @{ value = @($Point[0]); nextLink = $next } })
            }
            else { $route.Add(@{ Method = 'GET'; Pattern = $list; Body = @{ value = @($Point) } }) }
            foreach ($body in $Point) { $route.Add(@{ Method = 'GET'; Pattern = [regex]::Escape($body['id']) + '$'; Body = $body }) }
            , $route.ToArray()
        }

        # A world in which no point is named: the provider finds the instance and lists its points.
        function New-ChosenDiskWorld {
            param([hashtable[]]$Point = @(), [switch]$Paged, [switch]$NoInstance, [switch]$NeverEnding, [string]$ContextSubscription = '')
            $world = New-DiskWorld -Extra (Get-SelectionRoute -Point $Point -Paged:$Paged -NoInstance:$NoInstance -NeverEnding:$NeverEnding) -ContextSubscription $ContextSubscription
            [void]$world.Options.Remove('recoveryPoint')
            $world
        }

        function Set-DiskManifestChoice {
            param([Parameter(Mandatory)][pscustomobject]$World, [Parameter(Mandatory)][hashtable]$Choice)
            $World.Context.Manifest = [pscustomobject]@{ spec = [pscustomobject]@{ restore = [pscustomobject]@{ recoveryPoint = [pscustomobject]$Choice } } }
        }

        function Get-PointRead {
            param([Parameter(Mandatory)][pscustomobject]$World)
            @($World.State.Calls | Where-Object { $_.Method -ceq 'GET' -and $_.Path -match '/recoveryPoints/[^/]+$' } | ForEach-Object { ($_.Path -split '/')[-1] })
        }

        function Get-CheckOf {
            param([Parameter(Mandatory)][pscustomobject]$Result, [Parameter(Mandatory)][string]$Id)
            @($Result.preflight.checks | Where-Object { $_.id -ceq $Id })[0]
        }

        function Get-FindingOf {
            param([Parameter(Mandatory)][pscustomobject]$Result)
            if ($null -eq $Result.PSObject.Properties['findings']) { return @() }
            @($Result.findings)
        }
    }

    BeforeDiscovery {
        $script:BadChoiceCase = @(
            @{ Name = 'a tierPreference that is none of the three'; Choice = @{ tierPreference = 'bogus' }; Reason = 'recovery-point-preference-invalid' }
            @{ Name = 'a selection that is neither latest nor at'; Choice = @{ selection = 'newest' }; Reason = 'recovery-point-preference-invalid' }
            @{ Name = 'a selection of at with no instant'; Choice = @{ selection = 'at' }; Reason = 'recovery-point-at-invalid' }
            @{ Name = 'an instant that is not one'; Choice = @{ at = 'yesterday' }; Reason = 'recovery-point-at-invalid' }
            @{ Name = 'an instant without a zone'; Choice = @{ at = '2026-11-01T00:00:00' }; Reason = 'recovery-point-at-invalid' }
            @{ Name = 'a selection of latest with an instant'; Choice = @{ selection = 'latest'; at = '2026-11-01T00:00:00Z' }; Reason = 'recovery-point-preference-invalid' }
        )
    }

    It 'chooses the newest point of the operational store from a list in any order, and reads only that point' {
        $now = [datetime]::UtcNow
        $world = New-ChosenDiskWorld -Point @((New-DiskPointBody -Name 'p1' -Time $now.AddDays(-3)), (New-DiskPointBody -Name 'p3' -Time $now.AddDays(-1)), (New-DiskPointBody -Name 'p2' -Time $now.AddDays(-2)))
        $run = Invoke-DiskProvider -World $world
        $run.Error | Should -BeNullOrEmpty -Because "$($run.Error)"
        $result = $run.Output[0]
        $result.PSObject.Properties['failure'] | Should -BeNullOrEmpty
        $result.recoveryPoint.id | Should -BeExactly "$script:InstanceId/recoveryPoints/p3"
        $result.recoveryPoint.tier | Should -BeExactly 'snapshot'
        @(Get-PointRead -World $world) | Should -Be @('p3')
        @(Get-FindingOf -Result $result).Count | Should -Be 0
    }

    It 'never chooses a point that is dated after now' {
        $now = [datetime]::UtcNow
        $world = New-ChosenDiskWorld -Point @((New-DiskPointBody -Name 'p9' -Time $now.AddDays(5)), (New-DiskPointBody -Name 'p1' -Time $now.AddDays(-2)))
        $run = Invoke-DiskProvider -World $world
        $run.Error | Should -BeNullOrEmpty -Because "$($run.Error)"
        $run.Output[0].recoveryPoint.id | Should -BeExactly "$script:InstanceId/recoveryPoints/p1"
    }

    It 'chooses the newest point that is not after the instant of the options or, for none there, of the manifest, and the options win' {
        $now = [datetime]::UtcNow
        $point = @((New-DiskPointBody -Name 'p1' -Time $now.AddDays(-3)), (New-DiskPointBody -Name 'p2' -Time $now.AddDays(-2)), (New-DiskPointBody -Name 'p3' -Time $now.AddDays(-1)))
        $world = New-ChosenDiskWorld -Point $point
        $world.Options['recoveryPoint'] = @{ selection = 'at'; at = $now.AddDays(-2).AddHours(1).ToUniversalTime().ToString('o') }
        $fromOption = Invoke-DiskProvider -World $world
        $fromOption.Error | Should -BeNullOrEmpty -Because "$($fromOption.Error)"
        $fromOption.Output[0].recoveryPoint.id | Should -BeExactly "$script:InstanceId/recoveryPoints/p2"
        $world = New-ChosenDiskWorld -Point $point
        Set-DiskManifestChoice -World $world -Choice @{ selection = 'at'; at = $now.AddDays(-3).AddHours(1).ToUniversalTime().ToString('o') }
        $fromManifest = Invoke-DiskProvider -World $world
        $fromManifest.Error | Should -BeNullOrEmpty -Because "$($fromManifest.Error)"
        $fromManifest.Output[0].recoveryPoint.id | Should -BeExactly "$script:InstanceId/recoveryPoints/p1"
        $world = New-ChosenDiskWorld -Point $point
        Set-DiskManifestChoice -World $world -Choice @{ selection = 'at'; at = $now.AddDays(-3).AddHours(1).ToUniversalTime().ToString('o') }
        $world.Options['recoveryPoint'] = @{ at = $now.AddDays(-2).AddHours(1).ToUniversalTime().ToString('o') }
        $both = Invoke-DiskProvider -World $world
        $both.Error | Should -BeNullOrEmpty -Because "$($both.Error)"
        $both.Output[0].recoveryPoint.id | Should -BeExactly "$script:InstanceId/recoveryPoints/p2"
    }

    It 'falls back to the vault copy when no point has an operational copy, says so, and takes the tier for not supported by a disk restore' {
        $now = [datetime]::UtcNow
        $world = New-ChosenDiskWorld -Point @((New-DiskPointBody -Name 'p1' -Time $now.AddDays(-2) -Store 'VaultStore'), (New-DiskPointBody -Name 'p2' -Time $now.AddDays(-1) -Store 'VaultStore'))
        $run = Invoke-DiskProvider -World $world
        $run.Error | Should -BeNullOrEmpty -Because "$($run.Error)"
        $check = Get-CheckOf -Result $run.Output[0] -Id 'retention'
        $check.state | Should -BeExactly 'unavailable'
        $check.reason | Should -BeExactly 'tier-not-supported'
        @(Get-FindingOf -Result $run.Output[0] | ForEach-Object { $_.id }) | Should -Contain 'snapshot-retention-expired'
        @($world.State.Calls | Where-Object { $_.Method -cne 'GET' }).Count | Should -Be 0
    }

    It 'reads a manifest tierPreference of vault as vault-only: a point whose operational copy still exists is not chosen' {
        $now = [datetime]::UtcNow
        $world = New-ChosenDiskWorld -Point @((New-DiskPointBody -Name 'p1' -Time $now.AddDays(-1)))
        Set-DiskManifestChoice -World $world -Choice @{ tierPreference = 'vault' }
        $vault = Invoke-DiskProvider -World $world
        $vault.Error | Should -BeNullOrEmpty -Because "$($vault.Error)"
        (Get-CheckOf -Result $vault.Output[0] -Id 'retention').reason | Should -BeExactly 'no-recovery-point'
        $world = New-ChosenDiskWorld -Point @((New-DiskPointBody -Name 'p1' -Time $now.AddDays(-1)))
        Set-DiskManifestChoice -World $world -Choice @{ tierPreference = 'any' }
        $any = Invoke-DiskProvider -World $world
        $any.Error | Should -BeNullOrEmpty -Because "$($any.Error)"
        $any.Output[0].recoveryPoint.id | Should -BeExactly "$script:InstanceId/recoveryPoints/p1"
    }

    It 'reads the second page of the list too, and the newest point of it wins' {
        $now = [datetime]::UtcNow
        $world = New-ChosenDiskWorld -Paged -Point @((New-DiskPointBody -Name 'p1' -Time $now.AddDays(-3)), (New-DiskPointBody -Name 'p3' -Time $now.AddDays(-1)), (New-DiskPointBody -Name 'p2' -Time $now.AddDays(-2)))
        $run = Invoke-DiskProvider -World $world
        $run.Error | Should -BeNullOrEmpty -Because "$($run.Error)"
        $run.Output[0].recoveryPoint.id | Should -BeExactly "$script:InstanceId/recoveryPoints/p3"
        @($world.State.Calls | Where-Object { $_.Method -ceq 'GET' -and $_.Path -match '/recoveryPoints$' }).Count | Should -Be 2
    }

    It 'takes a list that never ends for unavailable(recovery-point-list-incomplete) after 20 pages and not one more' {
        $world = New-ChosenDiskWorld -NeverEnding
        $run = Invoke-DiskProvider -World $world
        $run.Error | Should -BeNullOrEmpty -Because "$($run.Error)"
        (Get-CheckOf -Result $run.Output[0] -Id 'retention').reason | Should -BeExactly 'recovery-point-list-incomplete'
        @($world.State.Calls | Where-Object { $_.Method -ceq 'GET' -and $_.Path -match '/recoveryPoints$' }).Count | Should -Be 20
    }

    It 'takes <Name> for unavailable(<Reason>) of the check retention, and writes nothing' -ForEach @(
        @{ Name = 'a list with no point'; Reason = 'no-recovery-point'; Instance = $true; Point = @() }
        @{ Name = 'a vault that has no instance of the source disk'; Reason = 'protected-item-not-found'; Instance = $false; Point = @() }
    ) {
        $world = New-ChosenDiskWorld -NoInstance:(-not $Instance) -Point $Point
        $run = Invoke-DiskProvider -World $world
        $run.Error | Should -BeNullOrEmpty -Because "$($run.Error)"
        (Get-CheckOf -Result $run.Output[0] -Id 'retention').reason | Should -BeExactly $Reason
        @($world.State.Calls | Where-Object { $_.Method -cne 'GET' }).Count | Should -Be 0
    }

    It 'refuses <Name> as customer-config with the reason <Reason>, in the manifest and in the options, before any list' -ForEach $script:BadChoiceCase {
        $world = New-ChosenDiskWorld -Point @((New-DiskPointBody -Name 'p1' -Time ([datetime]::UtcNow.AddDays(-1))))
        Set-DiskManifestChoice -World $world -Choice $Choice
        $fromManifest = Invoke-DiskProvider -World $world
        $fromManifest.Error | Should -BeNullOrEmpty -Because "$($fromManifest.Error)"
        (Get-CheckOf -Result $fromManifest.Output[0] -Id 'customer-config').reason | Should -BeExactly $Reason
        @($world.State.Calls | Where-Object { $_.Path -match '/recoveryPoints$|/backupInstances$' }).Count | Should -Be 0
        $world = New-ChosenDiskWorld -Point @((New-DiskPointBody -Name 'p1' -Time ([datetime]::UtcNow.AddDays(-1))))
        $world.Options['recoveryPoint'] = $Choice
        $fromOption = Invoke-DiskProvider -World $world
        $fromOption.Error | Should -BeNullOrEmpty -Because "$($fromOption.Error)"
        (Get-CheckOf -Result $fromOption.Output[0] -Id 'customer-config').reason | Should -BeExactly $Reason
    }

    It 'reads a point that is named as built: no instance list, no point list, and the eligibility is asked all the same without a read of the subscription' {
        $world = New-DiskWorld
        $run = Invoke-DiskProvider -World $world
        $run.Error | Should -BeNullOrEmpty -Because "$($run.Error)"
        $run.Output[0].PSObject.Properties['failure'] | Should -BeNullOrEmpty
        @(Get-FindingOf -Result $run.Output[0]).Count | Should -Be 0
        @($world.State.Calls | Where-Object { $_.Path -match '/recoveryPoints$|/backupInstances$' }).Count | Should -Be 0
        @($world.State.Calls | Where-Object { $_.Path -ceq "/subscriptions/$script:Sub" }).Count | Should -Be 0
    }

    It 'takes the point that the options name and not the one of the context when the two differ: the option wins, as in the other three providers' {
        $world = New-DiskWorld
        $world.Context.Restore.RecoveryPoint = [pscustomobject]@{ id = "$script:InstanceId/recoveryPoints/rp-0002" }
        $run = Invoke-DiskProvider -World $world -Preflight
        $run.Error | Should -BeNullOrEmpty -Because "$($run.Error)"
        $unavailable = @($run.Output[0].checks | Where-Object { $_.state -ceq 'unavailable' })
        $unavailable.Count | Should -Be 0 -Because (($unavailable | ForEach-Object { "$($_.id): $($_.reason)" }) -join '; ')
        @(Get-PointRead -World $world) | Should -Be @('rp-0001')
    }

    It 'refuses a named point of the operational store for a twin in another subscription: csr-constraint with csr-snapshot-tier, appended last, one read of the subscription, no write' {
        $other = '99999999-9999-9999-9999-999999999999'
        $world = New-DiskWorld -ContextSubscription $other
        $run = Invoke-DiskProvider -World $world
        $run.Error | Should -BeNullOrEmpty -Because "$($run.Error)"
        $check = Get-CheckOf -Result $run.Output[0] -Id 'csr-constraint'
        $check.state | Should -BeExactly 'unavailable'
        $check.reason | Should -BeExactly 'csr-snapshot-tier'
        @($run.Output[0].preflight.checks)[-1].id | Should -BeExactly 'csr-constraint'
        @($world.State.Calls | Where-Object { $_.Method -ceq 'GET' -and $_.Path -ceq "/subscriptions/$other" }).Count | Should -Be 1
        @($world.State.Calls | Where-Object { $_.Method -cne 'GET' }).Count | Should -Be 0
    }

    It 'reads the point for a twin in another subscription as vault-only: a point whose operational copy exists is not chosen, and the tier is changed with a finding' {
        $other = '99999999-9999-9999-9999-999999999999'
        $world = New-ChosenDiskWorld -ContextSubscription $other -Point @((New-DiskPointBody -Name 'p1' -Time ([datetime]::UtcNow.AddDays(-1))))
        $run = Invoke-DiskProvider -World $world
        $run.Error | Should -BeNullOrEmpty -Because "$($run.Error)"
        (Get-CheckOf -Result $run.Output[0] -Id 'retention').reason | Should -BeExactly 'no-recovery-point'
        @(Get-FindingOf -Result $run.Output[0] | ForEach-Object { $_.id }) | Should -Contain 'tier-changed'
        @(Get-FindingOf -Result $run.Output[0] | ForEach-Object { $_.id }) | Should -Not -Contain 'subnet-unresolved'
    }

    It 'lists no point when the target is not available (the twin has no region): the check region is unavailable, nothing is chosen, and nothing is written' {
        $world = New-ChosenDiskWorld -Point @((New-DiskPointBody -Name 'p1' -Time ([datetime]::UtcNow.AddDays(-1))))
        $world.Context.Twin.Region = $null
        $run = Invoke-DiskProvider -World $world
        $run.Error | Should -BeNullOrEmpty -Because "$($run.Error)"
        (Get-CheckOf -Result $run.Output[0] -Id 'region').state | Should -BeExactly 'unavailable'
        (Get-CheckOf -Result $run.Output[0] -Id 'retention').reason | Should -BeExactly 'no-recovery-point'
        @($world.State.Calls | Where-Object { $_.Path -match '/recoveryPoints$' }).Count | Should -Be 0
        @($world.State.Calls | Where-Object { $_.Method -cne 'GET' }).Count | Should -Be 0
    }
}
