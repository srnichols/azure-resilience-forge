#Requires -Version 7.4
#Requires -Modules Pester

# what the wiring changed in the provider azure-backup-files (src/scripts/dr-pipeline/stage-modules/restore/azure-backup-files.ps1), in tests that are new:
# options.index ( the position of the share in a batch, 0 to 499, the index of the name of the run-scoped target account) and, in later parts of this
# file, the selection of the point. The cloud is the fake az of tests/azure-backup-restore/_common.ps1 behind the real Invoke-ScanAzRest, over the synthetic fixtures (no Azure Files item was available to read). Nothing reaches Azure.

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
    $script:ProviderPath = Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'stage-modules' 'restore' 'azure-backup-files.ps1'
    $script:FixtureDir = Join-Path $script:RepoRoot 'tests' 'azure-backup-restore' 'fixtures' 'providers' 'azure-backup-files' 'synthetic'
    $script:ModuleNamesBefore = @(Get-Module -All | ForEach-Object { $_.Name })
    $script:NoAzure = Enter-NoAzureGuard -Root $TestDrive
    $script:ExitCodeBefore = Get-TestExitCodeState
    foreach ($name in 'ScanEngine.Common', 'ForgeRunTag', 'AzureBackupRest', 'RestorePreflight', 'RestoreProvider', 'StageModule.Common') {
        Import-Module (Join-Path $script:LibDir "$name.psm1") -ErrorAction Stop
    }
    & (Get-Module RestoreProvider) { $script:CleanupDeleteTiming = @{ PollSeconds = 0.01; DefaultBudgetSeconds = 300 } }

    $script:Sub = '00000000-0000-0000-0000-000000000003'
    $script:VaultId = "/subscriptions/$script:Sub/resourceGroups/rg-bkp-vault/providers/Microsoft.RecoveryServices/vaults/rsv-files-01"
    $script:ItemId = "$script:VaultId/backupFabrics/Azure/protectionContainers/storagecontainer;Storage;rg-source;stsrc01/protectedItems/azurefileshare;shareitem01"
    $script:PointId = "$script:ItemId/recoveryPoints/rp-f0001"
    $script:SourceAccountId = "/subscriptions/$script:Sub/resourceGroups/rg-source/providers/Microsoft.Storage/storageAccounts/stsrc01"
    $script:ShareName = 'share-src-01'
    $script:TwinGroupName = 'rg-forge-dt-test'
    $script:TwinId = "/subscriptions/$script:Sub/resourceGroups/$script:TwinGroupName"
    $script:RunId = 'dr-20261105-0a1b2c3d'

    function Read-FilesFixture {
        param([Parameter(Mandatory)][string]$Name)
        (ConvertFrom-Json -InputObject (Get-Content -LiteralPath (Join-Path $script:FixtureDir $Name) -Raw -Encoding utf8) -AsHashtable)['body']
    }

    # The name of the run-scoped target account of one index, as the provider derives it.
    function Get-AccountName {
        param([int]$Index = 0)
        New-RestoreResourceName -RunId $script:RunId -Index $Index -Prefix 'rsf' -Kind 'StorageAccount'
    }

    # A fake az for the pre-flight of a Files restore (the vault is in eastus, the twin in westus) that refuses the creation of the target account: the ref of the account is recorded
    # before that call, so the ref and the call show the name that the index made, and the provider ends in a failure that removes what it created.
    function New-FilesWorld {
        param([object[]]$Extra = @(), [string]$ContextSubscription = '')
        $subscription = $(if ($ContextSubscription.Length -gt 0) { $ContextSubscription } else { $script:Sub })
        $context = New-RestoreTestContext -RunId $script:RunId -SubscriptionId $subscription -TwinRg $script:TwinGroupName
        $state = New-AzRestState
        $notFound = @{ Status = 404; Code = 'ResourceNotFound' }
        $route = @(
                @{ Method = 'GET'; Pattern = [regex]::Escape($script:VaultId) + '$'; Body = (Read-FilesFixture -Name 'recovery-services-vault.json') }
                @{ Method = 'GET'; Pattern = [regex]::Escape($script:ItemId) + '$'; Body = (Read-FilesFixture -Name 'protected-item.json') }
                @{ Method = 'GET'; Pattern = [regex]::Escape($script:PointId) + '$'; Body = (Read-FilesFixture -Name 'recovery-point-snapshot.json') }
                @{ Method = 'GET'; Pattern = [regex]::Escape($script:SourceAccountId) + '$'; Body = (Read-FilesFixture -Name 'source-account.json') }
                @{ Method = 'GET'; Pattern = [regex]::Escape($script:TwinId) + '/providers/Microsoft\.Resources/tags/default$'; Body = @{ properties = @{ tags = @{} } } }
                @{ Method = 'GET'; Pattern = '/providers/Microsoft\.Authorization/permissions$'; Body = @{ value = @(@{ actions = @('*'); notActions = @(); dataActions = @(); notDataActions = @() }) } }
                @{ Method = 'GET'; Pattern = [regex]::Escape("$script:VaultId/backupJobs") + '$'; Body = @{ value = @() } }
                @{ Method = 'GET'; Pattern = '/storageAccounts/rsf'; Fail = $notFound }
                @{ Method = 'PUT'; Pattern = '/storageAccounts/rsf'; Fail = @{ Status = 403; Code = 'AuthorizationFailed' } }
                @{ Method = '*'; Pattern = '.*'; Fail = $notFound }
            )
        [void](Set-AzRestRoutes -State $state -Route (@($Extra) + $route))
        [pscustomobject]@{ State = $state; Context = $context; Options = @{ sourceStorageAccountId = $script:SourceAccountId; shareName = $script:ShareName; recoveryPoint = @{ id = $script:PointId } } }
    }

    function Invoke-FilesProvider {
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
    & (Get-Module RestoreProvider) { Remove-Variable -Name CleanupDeleteTiming -Scope Script -ErrorAction SilentlyContinue }
    Restore-TestExitCodeState -State $script:ExitCodeBefore
    Exit-NoAzureGuard -Saved $script:NoAzure
    Remove-TestModuleSince -Before $script:ModuleNamesBefore -RepoRoot $script:RepoRoot
}

Describe 'options.index of the Files provider' {

    It 'refuses the index <Name> as customer-config with the reason index-invalid, before any call' -ForEach $script:BadIndexCase {
        $world = New-FilesWorld
        $world.Options['index'] = $Value
        $run = Invoke-FilesProvider -World $world -Preflight
        $run.Error | Should -BeNullOrEmpty -Because "$($run.Error)"
        $checks = @($run.Output[0].checks)
        $checks.Count | Should -Be 1
        $checks[0].id | Should -BeExactly 'customer-config'
        $checks[0].state | Should -BeExactly 'unavailable'
        $checks[0].reason | Should -BeExactly 'index-invalid'
        $world.State.Calls.Count | Should -Be 0
    }

    It 'takes the index <Name> and names the run-scoped target account from it, and the ref and the call follow the name' -ForEach $script:GoodIndexCase {
        $world = New-FilesWorld
        if ($null -ne $Value) { $world.Options['index'] = $Value }
        $run = Invoke-FilesProvider -World $world
        $run.Error | Should -BeNullOrEmpty -Because "$($run.Error)"
        $expected = "$script:TwinId/providers/Microsoft.Storage/storageAccounts/$(Get-AccountName -Index $Expected)"
        $refs = @($world.Context.Restore.CleanupRefs | Where-Object { $_.kind -ceq 'storage-account' })
        $refs.Count | Should -BeGreaterOrEqual 1
        $refs[0].resourceId | Should -BeExactly $expected
        $put = @($world.State.Calls | Where-Object { $_.Method -ceq 'PUT' })
        $put.Count | Should -Be 1
        $put[0].Path | Should -BeExactly $expected
        $run.Output[0].failure.reason | Should -BeExactly 'staging-storage'
    }

    It 'gives another account at index 3 than at index 0' {
        (Get-AccountName -Index 0) | Should -Not -BeExactly (Get-AccountName -Index 3)
        (Get-AccountName -Index 3) | Should -Match '^rsf0003'
    }

    It 'checks the index after the account id and the share name' {
        $world = New-FilesWorld
        $world.Options['index'] = 500
        $world.Options['shareName'] = 'Bad_Share'
        (Invoke-FilesProvider -World $world -Preflight).Output[0].checks[0].reason | Should -BeExactly 'share-name-invalid'
        $world.Options['shareName'] = $script:ShareName
        (Invoke-FilesProvider -World $world -Preflight).Output[0].checks[0].reason | Should -BeExactly 'index-invalid'
    }

    It 'reads the option once, with a literal key' {
        $text = [System.IO.File]::ReadAllText($script:ProviderPath)
        [regex]::Matches($text, "\`$Options\['index'\]").Count | Should -Be 1
    }
}

Describe 'a pre-flight of the Files provider records no cleanup ref and sends no write' {

    It 'leaves the cleanup refs of the context empty and sends reads only, where the real run on the same context records the ref of the account and sends its PUT' {
        $world = New-FilesWorld
        $pre = Invoke-FilesProvider -World $world -Preflight
        $pre.Error | Should -BeNullOrEmpty -Because "$($pre.Error)"
        @($world.Context.Restore.CleanupRefs).Count | Should -Be 0
        @($world.State.Calls | Where-Object { $_.Method -cne 'GET' }).Count | Should -Be 0
        $real = Invoke-FilesProvider -World $world
        $real.Error | Should -BeNullOrEmpty -Because "$($real.Error)"
        @($world.Context.Restore.CleanupRefs | ForEach-Object { $_.kind }) | Should -Contain 'storage-account'
        @($world.State.Calls | Where-Object { $_.Method -ceq 'PUT' }).Count | Should -Be 1
    }

    It 'records no ref and sends no call when the pre-flight is unavailable before its first read' {
        $world = New-FilesWorld
        $world.Options['index'] = 500
        $pre = Invoke-FilesProvider -World $world -Preflight
        $pre.Output[0].checks[0].reason | Should -BeExactly 'index-invalid'
        @($world.Context.Restore.CleanupRefs).Count | Should -Be 0
        $world.State.Calls.Count | Should -Be 0
    }
}

Describe 'the choice of the recovery point in the Files provider' {

    BeforeAll {
        function New-FilesPointBody {
            param([Parameter(Mandatory)][string]$Name, [Parameter(Mandatory)][datetime]$Time, [string]$Tier = 'InstantRP')
            @{
                id         = "$script:ItemId/recoveryPoints/$Name"
                name       = $Name
                type       = 'Microsoft.RecoveryServices/vaults/backupFabrics/protectionContainers/protectedItems/recoveryPoints'
                properties = @{
                    objectType               = 'AzureFileShareRecoveryPoint'
                    recoveryPointType        = 'FileSystemConsistent'
                    recoveryPointTime        = $Time.ToUniversalTime().ToString("yyyy-MM-dd'T'HH:mm:ss'Z'", [cultureinfo]::InvariantCulture)
                    recoveryPointSizeInGB    = 12
                    recoveryPointTierDetails = @(@{ type = $Tier; status = 'Valid' })
                    recoveryPointProperties  = @{ ruleName = 'daily'; isSoftDeleted = $false }
                }
            }
        }

        # The protected items of the vault (the item of the fixture, found by its account and its share), the list of its points (a second page when Paged) and each point by its id.
        function Get-SelectionRoute {
            param([hashtable[]]$Point = @(), [switch]$Paged, [switch]$NoItem, [switch]$NeverEnding)
            $list = [regex]::Escape($script:ItemId) + '/recoveryPoints$'
            $route = [System.Collections.Generic.List[hashtable]]::new()
            $item = [System.Collections.Generic.List[object]]::new()
            if (-not $NoItem) { $item.Add((Read-FilesFixture -Name 'protected-item.json')) }
            $route.Add(@{ Method = 'GET'; Pattern = [regex]::Escape($script:VaultId) + '/backupProtectedItems$'; Body = @{ value = $item.ToArray() } })
            $next = "https://management.azure.com$script:ItemId/recoveryPoints`?api-version=2025-02-01&`$skipToken=page2"
            if ($NeverEnding) { $route.Add(@{ Method = 'GET'; Pattern = $list; Body = @{ value = @(); nextLink = $next } }) }
            elseif ($Paged -and $Point.Count -gt 1) {
                $route.Add(@{ Method = 'GET'; Pattern = $list; RequireParameter = '$skipToken'; Body = @{ value = @($Point | Select-Object -Skip 1) } })
                $route.Add(@{ Method = 'GET'; Pattern = $list; Body = @{ value = @($Point[0]); nextLink = $next } })
            }
            else { $route.Add(@{ Method = 'GET'; Pattern = $list; Body = @{ value = @($Point) } }) }
            foreach ($body in $Point) { $route.Add(@{ Method = 'GET'; Pattern = [regex]::Escape($body['id']) + '$'; Body = $body }) }
            , $route.ToArray()
        }

        # A world in which no point is named and the vault is: the provider finds the item of the share and lists its points.
        function New-ChosenFilesWorld {
            param([hashtable[]]$Point = @(), [switch]$Paged, [switch]$NoItem, [switch]$NeverEnding, [string]$ContextSubscription = '')
            $world = New-FilesWorld -Extra (Get-SelectionRoute -Point $Point -Paged:$Paged -NoItem:$NoItem -NeverEnding:$NeverEnding) -ContextSubscription $ContextSubscription
            [void]$world.Options.Remove('recoveryPoint')
            $world.Options['vaultId'] = $script:VaultId
            $world
        }

        function Set-FilesManifestChoice {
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

    It 'chooses the newest point that has a snapshot from a list in any order, and reads only that point' {
        $now = [datetime]::UtcNow
        $world = New-ChosenFilesWorld -Point @((New-FilesPointBody -Name 'p1' -Time $now.AddDays(-3)), (New-FilesPointBody -Name 'p3' -Time $now.AddDays(-1)), (New-FilesPointBody -Name 'p2' -Time $now.AddDays(-2)))
        $run = Invoke-FilesProvider -World $world
        $run.Error | Should -BeNullOrEmpty -Because "$($run.Error)"
        @(Get-PointRead -World $world) | Should -Be @('p3')
        @(Get-FindingOf -Result $run.Output[0] | ForEach-Object { $_.id }) | Should -Not -Contain 'snapshot-retention-expired'
        @($world.State.Calls | Where-Object { $_.Method -ceq 'GET' -and $_.Path -ceq "$script:VaultId/backupProtectedItems" }).Count | Should -Be 1
        # the call goes on to the account, so the pre-flight passed with the chosen point and the target that is in the region of the vault
        $run.Output[0].failure.reason | Should -BeExactly 'staging-storage'
    }

    It 'never chooses a point that is dated after now' {
        $now = [datetime]::UtcNow
        $world = New-ChosenFilesWorld -Point @((New-FilesPointBody -Name 'p9' -Time $now.AddDays(5)), (New-FilesPointBody -Name 'p1' -Time $now.AddDays(-2)))
        $run = Invoke-FilesProvider -World $world -Preflight
        $run.Error | Should -BeNullOrEmpty -Because "$($run.Error)"
        @(Get-PointRead -World $world) | Should -Be @('p1')
    }

    It 'chooses the newest point that is not after the instant of the options or, for none there, of the manifest, and the options win' {
        $now = [datetime]::UtcNow
        $point = @((New-FilesPointBody -Name 'p1' -Time $now.AddDays(-3)), (New-FilesPointBody -Name 'p2' -Time $now.AddDays(-2)), (New-FilesPointBody -Name 'p3' -Time $now.AddDays(-1)))
        $world = New-ChosenFilesWorld -Point $point
        $world.Options['recoveryPoint'] = @{ selection = 'at'; at = $now.AddDays(-2).AddHours(1).ToUniversalTime().ToString('o') }
        [void](Invoke-FilesProvider -World $world -Preflight)
        @(Get-PointRead -World $world) | Should -Be @('p2')
        $world = New-ChosenFilesWorld -Point $point
        Set-FilesManifestChoice -World $world -Choice @{ selection = 'at'; at = $now.AddDays(-3).AddHours(1).ToUniversalTime().ToString('o') }
        [void](Invoke-FilesProvider -World $world -Preflight)
        @(Get-PointRead -World $world) | Should -Be @('p1')
        $world = New-ChosenFilesWorld -Point $point
        Set-FilesManifestChoice -World $world -Choice @{ selection = 'at'; at = $now.AddDays(-3).AddHours(1).ToUniversalTime().ToString('o') }
        $world.Options['recoveryPoint'] = @{ at = $now.AddDays(-2).AddHours(1).ToUniversalTime().ToString('o') }
        [void](Invoke-FilesProvider -World $world -Preflight)
        @(Get-PointRead -World $world) | Should -Be @('p2')
    }

    It 'falls back to the vault copy when no point has a snapshot any more, says so with an info finding, and a whole-share restore reads the vault tier' {
        $now = [datetime]::UtcNow
        $world = New-ChosenFilesWorld -Point @((New-FilesPointBody -Name 'p1' -Time $now.AddDays(-2) -Tier 'HardenedRP'), (New-FilesPointBody -Name 'p2' -Time $now.AddDays(-1) -Tier 'HardenedRP'))
        $run = Invoke-FilesProvider -World $world
        $run.Error | Should -BeNullOrEmpty -Because "$($run.Error)"
        @(Get-PointRead -World $world) | Should -Be @('p2')
        $expired = @(Get-FindingOf -Result $run.Output[0] | Where-Object { $_.id -ceq 'snapshot-retention-expired' })
        $expired.Count | Should -Be 1
        $expired[0].severity | Should -BeExactly 'info'
    }

    It 'reads a manifest tierPreference of vault as vault-only: a point whose snapshot still exists is not chosen, and any reads it' {
        $now = [datetime]::UtcNow
        $world = New-ChosenFilesWorld -Point @((New-FilesPointBody -Name 'p1' -Time $now.AddDays(-1)))
        Set-FilesManifestChoice -World $world -Choice @{ tierPreference = 'vault' }
        $vault = Invoke-FilesProvider -World $world
        $vault.Error | Should -BeNullOrEmpty -Because "$($vault.Error)"
        (Get-CheckOf -Result $vault.Output[0] -Id 'retention').reason | Should -BeExactly 'no-recovery-point'
        $world = New-ChosenFilesWorld -Point @((New-FilesPointBody -Name 'p1' -Time $now.AddDays(-1)))
        Set-FilesManifestChoice -World $world -Choice @{ tierPreference = 'any' }
        [void](Invoke-FilesProvider -World $world -Preflight)
        @(Get-PointRead -World $world) | Should -Be @('p1')
    }

    It 'reads the second page of the list too, and the newest point of it wins' {
        $now = [datetime]::UtcNow
        $world = New-ChosenFilesWorld -Paged -Point @((New-FilesPointBody -Name 'p1' -Time $now.AddDays(-3)), (New-FilesPointBody -Name 'p3' -Time $now.AddDays(-1)), (New-FilesPointBody -Name 'p2' -Time $now.AddDays(-2)))
        [void](Invoke-FilesProvider -World $world -Preflight)
        @(Get-PointRead -World $world) | Should -Be @('p3')
        @($world.State.Calls | Where-Object { $_.Method -ceq 'GET' -and $_.Path -match '/recoveryPoints$' }).Count | Should -Be 2
    }

    It 'takes a list that never ends for unavailable(recovery-point-list-incomplete) after 20 pages and not one more' {
        $world = New-ChosenFilesWorld -NeverEnding
        $run = Invoke-FilesProvider -World $world
        $run.Error | Should -BeNullOrEmpty -Because "$($run.Error)"
        (Get-CheckOf -Result $run.Output[0] -Id 'retention').reason | Should -BeExactly 'recovery-point-list-incomplete'
        @($world.State.Calls | Where-Object { $_.Method -ceq 'GET' -and $_.Path -match '/recoveryPoints$' }).Count | Should -Be 20
    }

    It 'takes <Name> for unavailable(<Reason>) of the check retention, and writes nothing' -ForEach @(
        @{ Name = 'a list with no point'; Reason = 'no-recovery-point'; Item = $true }
        @{ Name = 'a vault with no protected item of the share'; Reason = 'protected-item-not-found'; Item = $false }
    ) {
        $world = New-ChosenFilesWorld -NoItem:(-not $Item)
        $run = Invoke-FilesProvider -World $world
        $run.Error | Should -BeNullOrEmpty -Because "$($run.Error)"
        (Get-CheckOf -Result $run.Output[0] -Id 'retention').reason | Should -BeExactly $Reason
        @($world.State.Calls | Where-Object { $_.Method -cne 'GET' }).Count | Should -Be 0
    }

    It 'refuses <Name> as customer-config with the reason <Reason>, in the manifest and in the options, before any list' -ForEach $script:BadChoiceCase {
        $world = New-ChosenFilesWorld -Point @((New-FilesPointBody -Name 'p1' -Time ([datetime]::UtcNow.AddDays(-1))))
        Set-FilesManifestChoice -World $world -Choice $Choice
        $fromManifest = Invoke-FilesProvider -World $world
        $fromManifest.Error | Should -BeNullOrEmpty -Because "$($fromManifest.Error)"
        (Get-CheckOf -Result $fromManifest.Output[0] -Id 'customer-config').reason | Should -BeExactly $Reason
        @($world.State.Calls | Where-Object { $_.Path -match '/recoveryPoints$|/backupProtectedItems$' }).Count | Should -Be 0
        $world = New-ChosenFilesWorld -Point @((New-FilesPointBody -Name 'p1' -Time ([datetime]::UtcNow.AddDays(-1))))
        $world.Options['recoveryPoint'] = $Choice
        $fromOption = Invoke-FilesProvider -World $world
        $fromOption.Error | Should -BeNullOrEmpty -Because "$($fromOption.Error)"
        (Get-CheckOf -Result $fromOption.Output[0] -Id 'customer-config').reason | Should -BeExactly $Reason
    }

    It 'needs the vault only when no point is named: customer-config with vault-id-missing for none, vault-id-invalid for one that is not a vault, and recovery-point-not-of-vault for another vault' {
        $world = New-FilesWorld
        [void]$world.Options.Remove('recoveryPoint')
        $none = Invoke-FilesProvider -World $world -Preflight
        @($none.Output[0].checks)[0].reason | Should -BeExactly 'vault-id-missing'
        $world.State.Calls.Count | Should -Be 0
        $world = New-FilesWorld
        $world.Options['vaultId'] = $script:SourceAccountId
        $bad = Invoke-FilesProvider -World $world -Preflight
        @($bad.Output[0].checks)[0].reason | Should -BeExactly 'vault-id-invalid'
        $world = New-FilesWorld
        $world.Options['vaultId'] = $script:VaultId.Replace('rsv-files-01', 'rsv-other-01')
        $other = Invoke-FilesProvider -World $world -Preflight
        (Get-CheckOf -Result ([pscustomobject]@{ preflight = $other.Output[0] }) -Id 'customer-config').reason | Should -BeExactly 'recovery-point-not-of-vault'
        $world = New-FilesWorld
        $world.Options['vaultId'] = $script:VaultId
        $same = Invoke-FilesProvider -World $world -Preflight
        @($same.Output[0].checks | Where-Object { $_.state -ceq 'unavailable' }).Count | Should -Be 0
    }

    It 'reads a point that is named as built: no list, the vault region for the target (the vault is in eastus and the twin in westus), and no read of the subscription' {
        $world = New-FilesWorld
        $run = Invoke-FilesProvider -World $world -Preflight
        $run.Error | Should -BeNullOrEmpty -Because "$($run.Error)"
        @($run.Output[0].checks | Where-Object { $_.state -ceq 'unavailable' }).Count | Should -Be 0
        @($world.State.Calls | Where-Object { $_.Path -match '/recoveryPoints$|/backupProtectedItems$' }).Count | Should -Be 0
        @($world.State.Calls | Where-Object { $_.Path -ceq "/subscriptions/$script:Sub" }).Count | Should -Be 0
    }

    It 'takes the point that the options name and not the one of the context when the two differ: the option wins, as in the other three providers' {
        $world = New-FilesWorld
        $world.Context.Restore.RecoveryPoint = [pscustomobject]@{ id = "$script:ItemId/recoveryPoints/rp-f0002" }
        $run = Invoke-FilesProvider -World $world -Preflight
        $run.Error | Should -BeNullOrEmpty -Because "$($run.Error)"
        $unavailable = @($run.Output[0].checks | Where-Object { $_.state -ceq 'unavailable' })
        $unavailable.Count | Should -Be 0 -Because (($unavailable | ForEach-Object { "$($_.id): $($_.reason)" }) -join '; ')
        @(Get-PointRead -World $world) | Should -Be @('rp-f0001')
    }

    It 'refuses a named snapshot point for a twin in another subscription: csr-constraint with csr-snapshot-tier, appended last, one read of the subscription, no write' {
        $other = '99999999-9999-9999-9999-999999999999'
        $world = New-FilesWorld -ContextSubscription $other
        $run = Invoke-FilesProvider -World $world
        $run.Error | Should -BeNullOrEmpty -Because "$($run.Error)"
        $check = Get-CheckOf -Result $run.Output[0] -Id 'csr-constraint'
        $check.state | Should -BeExactly 'unavailable'
        $check.reason | Should -BeExactly 'csr-snapshot-tier'
        @($run.Output[0].preflight.checks)[-1].id | Should -BeExactly 'csr-constraint'
        @($world.State.Calls | Where-Object { $_.Method -ceq 'GET' -and $_.Path -ceq "/subscriptions/$other" }).Count | Should -Be 1
        @($world.State.Calls | Where-Object { $_.Method -cne 'GET' }).Count | Should -Be 0
    }

    It 'reads the point for a twin in another subscription as vault-only: a point whose snapshot exists is not chosen, and the tier is changed with a finding' {
        $other = '99999999-9999-9999-9999-999999999999'
        $world = New-ChosenFilesWorld -ContextSubscription $other -Point @((New-FilesPointBody -Name 'p1' -Time ([datetime]::UtcNow.AddDays(-1))))
        $run = Invoke-FilesProvider -World $world
        $run.Error | Should -BeNullOrEmpty -Because "$($run.Error)"
        (Get-CheckOf -Result $run.Output[0] -Id 'retention').reason | Should -BeExactly 'no-recovery-point'
        @(Get-FindingOf -Result $run.Output[0] | ForEach-Object { $_.id }) | Should -Contain 'tier-changed'
        @(Get-FindingOf -Result $run.Output[0] | ForEach-Object { $_.id }) | Should -Not -Contain 'subnet-unresolved'
    }

    It 'refuses a vault-tier point for a twin in another subscription when the vault does not say that Cross Subscription Restore is enabled: fail closed with csr-vault-state-unknown' {
        $other = '99999999-9999-9999-9999-999999999999'
        $world = New-ChosenFilesWorld -ContextSubscription $other -Point @((New-FilesPointBody -Name 'p1' -Time ([datetime]::UtcNow.AddDays(-1)) -Tier 'HardenedRP'))
        $run = Invoke-FilesProvider -World $world
        $run.Error | Should -BeNullOrEmpty -Because "$($run.Error)"
        (Get-CheckOf -Result $run.Output[0] -Id 'csr-constraint').reason | Should -BeExactly 'csr-vault-state-unknown'
        @($world.State.Calls | Where-Object { $_.Method -cne 'GET' }).Count | Should -Be 0
    }

    It 'lists no point when the target is not available (the twin has no region): the check region is unavailable, nothing is chosen, and nothing is written' {
        $world = New-ChosenFilesWorld -Point @((New-FilesPointBody -Name 'p1' -Time ([datetime]::UtcNow.AddDays(-1))))
        $world.Context.Twin.Region = $null
        $run = Invoke-FilesProvider -World $world
        $run.Error | Should -BeNullOrEmpty -Because "$($run.Error)"
        (Get-CheckOf -Result $run.Output[0] -Id 'region').state | Should -BeExactly 'unavailable'
        (Get-CheckOf -Result $run.Output[0] -Id 'retention').reason | Should -BeExactly 'no-recovery-point'
        @($world.State.Calls | Where-Object { $_.Path -match '/recoveryPoints$' }).Count | Should -Be 0
        @($world.State.Calls | Where-Object { $_.Method -cne 'GET' }).Count | Should -Be 0
    }
}
