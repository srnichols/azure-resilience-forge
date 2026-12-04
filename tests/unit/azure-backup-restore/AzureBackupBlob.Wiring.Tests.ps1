#Requires -Version 7.4
#Requires -Modules Pester

# what the wiring changed in the provider azure-backup-blob (src/scripts/dr-pipeline/stage-modules/restore/azure-backup-blob.ps1), in tests that are new:
# the network checks of a Backup vault, which the provider reads from the vault answer through the one reader of AzureBackupRest when the core
# answers vault-id-invalid, the Backup-vault job read under its real name, and, in later parts of this file, options.index and the selection of the point. The cloud is the fake az of
# tests/azure-backup-restore/_common.ps1 behind the real Invoke-ScanAzRest, over the synthetic fixtures (no Backup vault was available to read).
# Nothing reaches Azure.

[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSAvoidGlobalVars', '', Justification = 'The mock of the core checks runs in another scope, where only a global variable reaches the state of the test.')]
[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'The helpers of the test build objects and routes in memory.')]
param()

BeforeAll {
    . (Join-Path $PSScriptRoot '..' '..' 'azure-backup-restore' '_common.ps1')
    $script:RepoRoot = Get-RestoreTestRepoRoot
    $script:ModuleNamesBefore = @(Get-Module -All | ForEach-Object { $_.Name })
    $script:NoAzure = Enter-NoAzureGuard -Root $TestDrive
    $script:ExitCodeBefore = Get-TestExitCodeState

    $lib = Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'lib'
    foreach ($name in @('ScanEngine.Common', 'AzureBackupRest', 'ForgeRunTag', 'RestoreProvider', 'RestorePreflight', 'RestoreRole')) {
        Import-Module (Join-Path $lib "$name.psm1") -ErrorAction Stop
    }
    $script:ProviderPath = Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'stage-modules' 'restore' 'azure-backup-blob.ps1'
    $script:FixtureDir = Join-Path $script:RepoRoot 'tests' 'azure-backup-restore' 'fixtures' 'providers' 'azure-backup-blob'
    $script:Sub = '00000000-0000-0000-0000-000000000003'
    $script:PrincipalId = '22222222-2222-2222-2222-222222222222'
    $script:VaultId = "/subscriptions/$script:Sub/resourceGroups/rg-bv-example/providers/Microsoft.DataProtection/backupVaults/bv-example"
    $script:InstanceId = "$script:VaultId/backupInstances/bi-example"
    $script:PointId = "$script:InstanceId/recoveryPoints/rp0001"
    $script:SourceAccountId = "/subscriptions/$script:Sub/resourceGroups/rg-src-example/providers/Microsoft.Storage/storageAccounts/stsrcexample"
    $script:RoleGuid = '33333333-3333-3333-3333-333333333333'
    $script:TwinGroupId = "/subscriptions/$script:Sub/resourceGroups/rg-forge-dt-test"

    function Get-BlobFixtureText {
        param([Parameter(Mandatory)][string]$Name)
        $text = [System.IO.File]::ReadAllText((Join-Path $script:FixtureDir "$Name.json")).Replace('<guid-principal>', $script:PrincipalId).Replace('<guid-role>', $script:RoleGuid)
        $document = [System.Text.Json.JsonDocument]::Parse($text)
        try { $document.RootElement.GetProperty('body').GetRawText() }
        finally { $document.Dispose() }
    }

    # The Backup vault of the fixture, with the members of its properties replaced or added: what a vault that says something about its network looks like.
    function Get-BlobVaultText {
        param([hashtable]$Property = @{})
        $document = ConvertFrom-Json -InputObject (Get-BlobFixtureText 'vault-system-identity') -AsHashtable
        foreach ($key in $Property.Keys) { $document['properties'][$key] = $Property[$key] }
        ConvertTo-Json -InputObject $document -Depth 20 -Compress
    }

    function New-BlobWorld {
        param([string]$VaultText = '', [string]$Point = 'recovery-point-vaulted', [object[]]$Extra = @())
        $az = New-AzRestState
        $route = [System.Collections.Generic.List[hashtable]]::new()
        if ($VaultText.Length -eq 0) { $VaultText = Get-BlobFixtureText 'vault-system-identity' }
        $route.Add(@{ Method = 'GET'; Pattern = '/backupVaults/bv-example$'; Json = $VaultText })
        $route.Add(@{ Method = 'GET'; Pattern = '/backupVaults/bv-example/backupInstances$'; Json = (Get-BlobFixtureText 'backup-instance-list') })
        $route.Add(@{ Method = 'GET'; Pattern = '/backupInstances/bi-example$'; Json = (Get-BlobFixtureText 'backup-instance') })
        $route.Add(@{ Method = 'GET'; Pattern = '/providers/Microsoft\.Authorization/roleDefinitions$'; RequireParameter = '$filter'; Json = (Get-BlobFixtureText 'role-custom-blob-restore-target') })
        $route.Add(@{ Method = 'GET'; Pattern = '/providers/Microsoft\.Authorization/permissions$'; Json = '{"value":[{"actions":["*"],"notActions":[]}]}' })
        if ($Point.Length -gt 0) { $route.Add(@{ Method = 'GET'; Pattern = '/recoveryPoints/rp0001$'; Json = (Get-BlobFixtureText $Point) }) }
        [void](Set-AzRestRoutes -State $az -Route (@($Extra) + $route.ToArray()))
        $az
    }

    function New-BlobOption {
        param([hashtable]$Override = @{})
        $option = @{ vaultId = $script:VaultId; sourceStorageAccountId = $script:SourceAccountId; containers = @('container-a'); recoveryPoint = @{ id = $script:PointId } }
        foreach ($key in $Override.Keys) {
            if ($null -eq $Override[$key]) { $option.Remove($key) }
            else { $option[$key] = $Override[$key] }
        }
        $option
    }

    function Invoke-BlobProvider {
        param([Parameter(Mandatory)][pscustomobject]$Context, [hashtable]$Option = (New-BlobOption), [switch]$Preflight)
        if ($Preflight) { return @(& $script:ProviderPath -Context $Context -Options $Option -Preflight) }
        @(& $script:ProviderPath -Context $Context -Options $Option)
    }

    function Get-CheckOf {
        param([Parameter(Mandatory)][object]$Answer, [Parameter(Mandatory)][string]$Id)
        $match = @($Answer.checks | Where-Object { $_.id -ceq $Id })
        if ($match.Count -eq 0) { return $null }
        $match[0]
    }
}

AfterAll {
    Remove-Variable -Name BlobWiringMock -Scope Global -ErrorAction SilentlyContinue
    Restore-TestExitCodeState -State $script:ExitCodeBefore
    Exit-NoAzureGuard -Saved $script:NoAzure
    Remove-TestModuleSince -Before $script:ModuleNamesBefore -RepoRoot $script:RepoRoot
}

Describe 'the network checks of a Backup vault come from the vault answer, through the reader of AzureBackupRest' {

    BeforeDiscovery {
        $approved = @(@{ properties = @{ privateLinkServiceConnectionState = @{ status = 'Approved' } } })
        $pending = @(@{ properties = @{ privateLinkServiceConnectionState = @{ status = 'Pending' } } })
        $script:NetworkCase = @(
            @{ Name = 'the vault names no network setting'; Property = @{}; Endpoint = $null; Dns = $null }
            @{ Name = 'public network access is Enabled'; Property = @{ publicNetworkAccess = 'Enabled' }; Endpoint = $null; Dns = $null }
            @{ Name = 'public network access is Disabled and there is no private endpoint'; Property = @{ publicNetworkAccess = 'Disabled' }; Endpoint = 'no-private-endpoint'; Dns = $null }
            @{ Name = 'public network access is Disabled and the private endpoint is pending'; Property = @{ publicNetworkAccess = 'Disabled'; privateEndpointConnections = $pending }; Endpoint = 'private-endpoint-not-approved'; Dns = $null }
            @{ Name = 'public network access is Disabled and the private endpoint is approved'; Property = @{ publicNetworkAccess = 'Disabled'; privateEndpointConnections = $approved }; Endpoint = $null; Dns = 'private-dns-not-evaluated' }
            @{ Name = 'the vault says enabled in lower case'; Property = @{ publicNetworkAccess = 'enabled' }; Endpoint = 'vault-network-unreadable'; Dns = 'vault-network-unreadable' }
            @{ Name = 'the vault says Enabled with a trailing space'; Property = @{ publicNetworkAccess = 'Enabled ' }; Endpoint = 'vault-network-unreadable'; Dns = 'vault-network-unreadable' }
            @{ Name = 'the vault says a number'; Property = @{ publicNetworkAccess = 1 }; Endpoint = 'vault-network-unreadable'; Dns = 'vault-network-unreadable' }
        )
    }

    BeforeEach {
        Clear-AzureBackupCallLog
        $script:Context = New-RestoreTestContext
    }

    It 'gives private-endpoint <Endpoint> and private-dns <Dns> when <Name>' -ForEach $script:NetworkCase {
        $script:Az = New-BlobWorld -VaultText (Get-BlobVaultText -Property $Property)
        $answer = Invoke-BlobProvider -Context $script:Context -Preflight
        $answer.Count | Should -Be 1
        $endpointCheck = Get-CheckOf -Answer $answer[0] -Id 'private-endpoint'
        $dnsCheck = Get-CheckOf -Answer $answer[0] -Id 'private-dns'
        $endpointCheck.reason | Should -BeExactly $Endpoint
        $dnsCheck.reason | Should -BeExactly $Dns
        $endpointCheck.state | Should -BeExactly $(if ($null -eq $Endpoint) { 'pass' } else { 'unavailable' })
        $dnsCheck.state | Should -BeExactly $(if ($null -eq $Dns) { 'pass' } else { 'unavailable' })
        @($script:Az.Calls | Where-Object { $_.Method -cne 'GET' }).Count | Should -Be 0
        $script:Az.Violations.Count | Should -Be 0
    }

    It 'reads the vault answer once and judges both checks from it' {
        $script:Az = New-BlobWorld -VaultText (Get-BlobVaultText -Property @{ publicNetworkAccess = 'Disabled' })
        [void](Invoke-BlobProvider -Context $script:Context -Preflight)
        @($script:Az.Calls | Where-Object { $_.Method -ceq 'GET' -and $_.Path -match '/backupVaults/bv-example$' }).Count | Should -Be 1
    }

    It 'keeps a word of the core checks when the core does not say vault-id-invalid: the reader decides only where the stage-module framework cannot read the vault' {
        $script:Az = New-BlobWorld -VaultText (Get-BlobVaultText -Property @{ publicNetworkAccess = 'Enabled' })
        $global:BlobWiringMock = @{ Reason = @{ 'private-endpoint' = 'no-private-endpoint'; 'private-dns' = 'zone-missing-blob' } }
        Mock Test-RestorePreflight {
            $verdict = $global:BlobWiringMock.Reason
            [pscustomobject]@{ checks = @($Checks | ForEach-Object { [pscustomobject]@{ id = $_.Id; state = $(if ($verdict.ContainsKey($_.Id)) { 'unavailable' } else { 'pass' }); reason = $(if ($verdict.ContainsKey($_.Id)) { $verdict[$_.Id] } else { $null }) } }) }
        }
        $answer = Invoke-BlobProvider -Context $script:Context -Preflight
        (Get-CheckOf -Answer $answer[0] -Id 'private-endpoint').reason | Should -BeExactly 'no-private-endpoint'
        (Get-CheckOf -Answer $answer[0] -Id 'private-dns').reason | Should -BeExactly 'zone-missing-blob'
    }

    It 'hands the reader the vault that it read, never a missing one: the core answer vault-id-invalid with a vault that says Disabled is no-private-endpoint and not vault-not-found' {
        $script:Az = New-BlobWorld -VaultText (Get-BlobVaultText -Property @{ publicNetworkAccess = 'Disabled' })
        $answer = Invoke-BlobProvider -Context $script:Context -Preflight
        (Get-CheckOf -Answer $answer[0] -Id 'private-endpoint').reason | Should -Not -BeExactly 'vault-not-found'
        (Get-CheckOf -Answer $answer[0] -Id 'private-endpoint').reason | Should -BeExactly 'no-private-endpoint'
    }
}

Describe 'options.index of the Blob provider' {

    BeforeDiscovery {
        $script:BadIndexCase = @(
            @{ Name = '500, one past the last'; Value = 500 }
            @{ Name = '-1'; Value = -1 }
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

    BeforeEach {
        Clear-AzureBackupCallLog
        $script:Context = New-RestoreTestContext
        $script:Az = New-BlobWorld
        # the creation of the target account is refused, so the call ends there; the ref of the account was recorded before it and the call shows the name
        [void](Set-AzRestRoutes -State $script:Az -Route @(@{ Method = 'PUT'; Pattern = '/storageAccounts/blb'; Fail = @{ Status = 403; Code = 'AuthorizationFailed' } }))
    }

    It 'refuses the index <Name> as customer-config with the reason index-invalid, before any call' -ForEach $script:BadIndexCase {
        $answer = Invoke-BlobProvider -Context $script:Context -Option (New-BlobOption -Override @{ index = $Value }) -Preflight
        @($answer[0].checks).Count | Should -Be 1
        $answer[0].checks[0].id | Should -BeExactly 'customer-config'
        $answer[0].checks[0].state | Should -BeExactly 'unavailable'
        $answer[0].checks[0].reason | Should -BeExactly 'index-invalid'
        $script:Az.Calls.Count | Should -Be 0
    }

    It 'takes the index <Name> and names the run-scoped target account from it, and the ref and the call follow the name' -ForEach $script:GoodIndexCase {
        $override = @{}
        if ($null -ne $Value) { $override['index'] = $Value }
        $caught = $null
        try { [void](Invoke-BlobProvider -Context $script:Context -Option (New-BlobOption -Override $override)) }
        catch { $caught = $_ }
        $caught | Should -Not -BeNullOrEmpty -Because 'the creation of the target account was refused and the provider lets that error through'
        $name = New-RestoreResourceName -RunId $script:Context.RunId -Index $Expected -Prefix 'blb' -Kind 'StorageAccount'
        $expectedId = "$script:TwinGroupId/providers/Microsoft.Storage/storageAccounts/$name"
        $refs = @($script:Context.Restore.CleanupRefs | Where-Object { $_.kind -ceq 'storage-account' })
        $refs.Count | Should -BeGreaterOrEqual 1
        $refs[0].resourceId | Should -BeExactly $expectedId
        $put = @($script:Az.Calls | Where-Object { $_.Method -ceq 'PUT' })
        $put.Count | Should -Be 1
        $put[0].Path | Should -BeExactly $expectedId
        $name | Should -Match ('^blb{0:D4}' -f $Expected)
    }

    It 'gives another account at index 3 than at index 0' {
        (New-RestoreResourceName -RunId $script:Context.RunId -Index 0 -Prefix 'blb' -Kind 'StorageAccount') | Should -Not -BeExactly (New-RestoreResourceName -RunId $script:Context.RunId -Index 3 -Prefix 'blb' -Kind 'StorageAccount')
    }

    It 'checks the index after the vault and the source account and before the containers' {
        $answer = Invoke-BlobProvider -Context $script:Context -Option (New-BlobOption -Override @{ index = 500; containers = 'Bad_Container' }) -Preflight
        $answer[0].checks[0].reason | Should -BeExactly 'index-invalid'
        $answer = Invoke-BlobProvider -Context $script:Context -Option (New-BlobOption -Override @{ index = 500; sourceStorageAccountId = $null }) -Preflight
        $answer[0].checks[0].reason | Should -BeExactly 'source-account-id-missing'
    }

    It 'reads the option once, with a literal key' {
        $text = [System.IO.File]::ReadAllText($script:ProviderPath)
        [regex]::Matches($text, "\`$Options\['index'\]").Count | Should -Be 1
    }
}

Describe 'the job read of a Backup vault is named as the provider operations of Microsoft.DataProtection name it' {

    BeforeEach {
        Clear-AzureBackupCallLog
        $script:Context = New-RestoreTestContext
        $script:Az = New-BlobWorld
    }

    It 'asks the role check for backupJobs/read at the vault and for no jobs/read' {
        $global:BlobWiringMock = @{ Input = $null }
        Mock Test-RestorePreflight {
            $global:BlobWiringMock.Input = $Checks
            [pscustomobject]@{ checks = @($Checks | ForEach-Object { [pscustomobject]@{ id = $_.Id; state = 'pass'; reason = $null } }) }
        }
        [void](Invoke-BlobProvider -Context $script:Context -Preflight)
        $role = @($global:BlobWiringMock.Input | Where-Object { $_.Id -ceq 'role' })
        $role.Count | Should -Be 1
        $vault = @($role[0].Requirement | Where-Object { $_.Scope -ceq $script:VaultId })
        $vault.Count | Should -Be 1
        @($vault[0].Action) | Should -Contain 'Microsoft.DataProtection/backupVaults/backupJobs/read'
        @($vault[0].Action) | Should -Not -Contain 'Microsoft.DataProtection/backupVaults/jobs/read'
    }

    It 'writes no action name of the form backupVaults/jobs/ anywhere in the provider (the name does not exist)' {
        $text = [System.IO.File]::ReadAllText($script:ProviderPath)
        [regex]::IsMatch($text, 'Microsoft\.DataProtection/backupVaults/jobs/read') | Should -BeFalse
    }
}

Describe 'a pre-flight of the Blob provider records no cleanup ref and sends no write' {

    BeforeEach {
        Clear-AzureBackupCallLog
        $script:Context = New-RestoreTestContext
        $script:Az = New-BlobWorld
        # the creation of the target account is refused, so the real run ends there, after the ref of the account was recorded
        [void](Set-AzRestRoutes -State $script:Az -Route @(@{ Method = 'PUT'; Pattern = '/storageAccounts/blb'; Fail = @{ Status = 403; Code = 'AuthorizationFailed' } }))
    }

    It 'leaves the cleanup refs of the context empty and sends reads only, where the real run on the same context records the ref of the account and sends its PUT' {
        $pre = Invoke-BlobProvider -Context $script:Context -Preflight
        $pre.Count | Should -Be 1
        @($script:Context.Restore.CleanupRefs).Count | Should -Be 0
        @($script:Az.Calls | Where-Object { $_.Method -cne 'GET' }).Count | Should -Be 0
        $caught = $null
        try { [void](Invoke-BlobProvider -Context $script:Context) }
        catch { $caught = $_ }
        $caught | Should -Not -BeNullOrEmpty -Because 'the creation of the target account was refused and the provider lets that error through'
        @($script:Context.Restore.CleanupRefs | ForEach-Object { $_.kind }) | Should -Contain 'storage-account'
        @($script:Az.Calls | Where-Object { $_.Method -ceq 'PUT' }).Count | Should -Be 1
    }

    It 'records no ref and sends no call when the pre-flight is unavailable before its first read' {
        $answer = Invoke-BlobProvider -Context $script:Context -Option (New-BlobOption -Override @{ index = 500 }) -Preflight
        $answer[0].checks[0].reason | Should -BeExactly 'index-invalid'
        @($script:Context.Restore.CleanupRefs).Count | Should -Be 0
        $script:Az.Calls.Count | Should -Be 0
    }
}

Describe 'the choice of the recovery point in the Blob provider' {

    BeforeAll {
        function New-BlobPointBody {
            param([Parameter(Mandatory)][string]$Name, [Parameter(Mandatory)][datetime]$Time, [string]$Store = 'VaultStore')
            $instant = $Time.ToUniversalTime().ToString("yyyy-MM-dd'T'HH:mm:ss'Z'", [cultureinfo]::InvariantCulture)
            @{
                id         = "$script:InstanceId/recoveryPoints/$Name"
                name       = $Name
                type       = 'Microsoft.DataProtection/backupVaults/backupInstances/recoveryPoints'
                properties = @{
                    objectType                     = 'AzureBackupDiscreteRecoveryPoint'
                    recoveryPointId                = $Name
                    recoveryPointTime              = $instant
                    recoveryPointType              = 'Discrete'
                    recoveryPointDataStoresDetails = @(@{ id = "ds-$Name"; type = $Store; state = 'COMMITTED'; creationTime = $instant; expiryTime = $Time.ToUniversalTime().AddDays(30).ToString("yyyy-MM-dd'T'HH:mm:ss'Z'", [cultureinfo]::InvariantCulture); visible = $true })
                }
            }
        }

        # The list of the points of the instance (a second page when Paged, a list that never ends when NeverEnding) and each point by its id.
        function Get-SelectionRoute {
            param([hashtable[]]$Point = @(), [switch]$Paged, [switch]$NeverEnding, [switch]$Ranges)
            $list = '/backupInstances/bi-example/recoveryPoints$'
            $next = "https://management.azure.com$script:InstanceId/recoveryPoints`?api-version=2025-09-01&`$skipToken=page2"
            $route = [System.Collections.Generic.List[hashtable]]::new()
            if ($NeverEnding) { $route.Add(@{ Method = 'GET'; Pattern = $list; Json = (@{ value = @(); nextLink = $next } | ConvertTo-Json -Depth 12 -Compress) }) }
            elseif ($Paged -and $Point.Count -gt 1) {
                $route.Add(@{ Method = 'GET'; Pattern = $list; RequireParameter = '$skipToken'; Json = (@{ value = @($Point | Select-Object -Skip 1) } | ConvertTo-Json -Depth 12 -Compress) })
                $route.Add(@{ Method = 'GET'; Pattern = $list; Json = (@{ value = @($Point[0]); nextLink = $next } | ConvertTo-Json -Depth 12 -Compress) })
            }
            else { $route.Add(@{ Method = 'GET'; Pattern = $list; Json = (@{ value = @($Point) } | ConvertTo-Json -Depth 12 -Compress) }) }
            foreach ($body in $Point) { $route.Add(@{ Method = 'GET'; Pattern = ('/recoveryPoints/' + $body['name'] + '$'); Json = ($body | ConvertTo-Json -Depth 12 -Compress) }) }
            if ($Ranges) { $route.Add(@{ Method = 'POST'; Pattern = '/backupInstances/bi-example/findRestorableTimeRanges$'; Json = (Get-BlobFixtureText 'restorable-time-ranges') }) }
            , $route.ToArray()
        }

        # A world in which no point is handed over: the provider finds the instance and lists its points.
        function New-ChosenBlobWorld {
            param([hashtable[]]$Point = @(), [switch]$Paged, [switch]$NeverEnding, [switch]$Ranges, [string]$VaultText = '', [object[]]$More = @())
            $route = Get-SelectionRoute -Point $Point -Paged:$Paged -NeverEnding:$NeverEnding -Ranges:$Ranges
            New-BlobWorld -VaultText $VaultText -Point '' -Extra (@($More) + $route)
        }

        function New-ChosenBlobOption {
            param([hashtable]$Recovery = $null)
            $override = @{ recoveryPoint = $null }
            if ($null -ne $Recovery) { $override['recoveryPoint'] = $Recovery }
            New-BlobOption -Override $override
        }

        function Set-BlobManifestChoice {
            param([Parameter(Mandatory)][pscustomobject]$Context, [Parameter(Mandatory)][hashtable]$Choice)
            $Context.Manifest = [pscustomobject]@{ spec = [pscustomobject]@{ restore = [pscustomobject]@{ recoveryPoint = [pscustomobject]$Choice } } }
        }

        function Get-PointRead {
            param([Parameter(Mandatory)][pscustomobject]$State)
            @($State.Calls | Where-Object { $_.Method -ceq 'GET' -and $_.Path -match '/recoveryPoints/[^/]+$' } | ForEach-Object { ($_.Path -split '/')[-1] })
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

    BeforeEach {
        Clear-AzureBackupCallLog
        $script:Context = New-RestoreTestContext
    }

    It 'chooses the newest vault point from a list in any order, reads only that point, and the backup is vaulted' {
        $now = [datetime]::UtcNow
        $script:Az = New-ChosenBlobWorld -Point @((New-BlobPointBody -Name 'p1' -Time $now.AddDays(-3)), (New-BlobPointBody -Name 'p3' -Time $now.AddDays(-1)), (New-BlobPointBody -Name 'p2' -Time $now.AddDays(-2)))
        $answer = Invoke-BlobProvider -Context $script:Context -Option (New-ChosenBlobOption) -Preflight
        @(Get-PointRead -State $script:Az) | Should -Be @('p3')
        (Get-CheckOf -Answer $answer[0] -Id 'retention').state | Should -BeExactly 'pass'
        (Get-CheckOf -Answer $answer[0] -Id 'vault-identity').state | Should -BeExactly 'pass'
        @($script:Az.Calls | Where-Object { $_.Method -ceq 'POST' }).Count | Should -Be 0
    }

    It 'never chooses a point that is dated after now' {
        $now = [datetime]::UtcNow
        $script:Az = New-ChosenBlobWorld -Point @((New-BlobPointBody -Name 'p9' -Time $now.AddDays(5)), (New-BlobPointBody -Name 'p1' -Time $now.AddDays(-2)))
        [void](Invoke-BlobProvider -Context $script:Context -Option (New-ChosenBlobOption) -Preflight)
        @(Get-PointRead -State $script:Az) | Should -Be @('p1')
    }

    It 'chooses the newest point that is not after the instant of the options or, for none there, of the manifest, and the options win' {
        $now = [datetime]::UtcNow
        $point = @((New-BlobPointBody -Name 'p1' -Time $now.AddDays(-3)), (New-BlobPointBody -Name 'p2' -Time $now.AddDays(-2)), (New-BlobPointBody -Name 'p3' -Time $now.AddDays(-1)))
        $script:Az = New-ChosenBlobWorld -Point $point
        [void](Invoke-BlobProvider -Context $script:Context -Option (New-ChosenBlobOption -Recovery @{ selection = 'at'; at = $now.AddDays(-2).AddHours(1).ToUniversalTime().ToString('o') }) -Preflight)
        @(Get-PointRead -State $script:Az) | Should -Be @('p2')
        Clear-AzureBackupCallLog
        $script:Az = New-ChosenBlobWorld -Point $point
        Set-BlobManifestChoice -Context $script:Context -Choice @{ selection = 'at'; at = $now.AddDays(-3).AddHours(1).ToUniversalTime().ToString('o') }
        [void](Invoke-BlobProvider -Context $script:Context -Option (New-ChosenBlobOption) -Preflight)
        @(Get-PointRead -State $script:Az) | Should -Be @('p1')
        Clear-AzureBackupCallLog
        $script:Az = New-ChosenBlobWorld -Point $point
        [void](Invoke-BlobProvider -Context $script:Context -Option (New-ChosenBlobOption -Recovery @{ at = $now.AddDays(-2).AddHours(1).ToUniversalTime().ToString('o') }) -Preflight)
        @(Get-PointRead -State $script:Az) | Should -Be @('p2')
    }

    It 'reads the second page of the list too, and the newest point of it wins' {
        $now = [datetime]::UtcNow
        $script:Az = New-ChosenBlobWorld -Paged -Point @((New-BlobPointBody -Name 'p1' -Time $now.AddDays(-3)), (New-BlobPointBody -Name 'p3' -Time $now.AddDays(-1)), (New-BlobPointBody -Name 'p2' -Time $now.AddDays(-2)))
        [void](Invoke-BlobProvider -Context $script:Context -Option (New-ChosenBlobOption) -Preflight)
        @(Get-PointRead -State $script:Az) | Should -Be @('p3')
        @($script:Az.Calls | Where-Object { $_.Method -ceq 'GET' -and $_.Path -match '/recoveryPoints$' }).Count | Should -Be 2
    }

    It 'takes a list that never ends for customer-config with recovery-point-list-incomplete after 20 pages and not one more' {
        $script:Az = New-ChosenBlobWorld -NeverEnding
        $answer = Invoke-BlobProvider -Context $script:Context -Option (New-ChosenBlobOption) -Preflight
        (Get-CheckOf -Answer $answer[0] -Id 'customer-config').reason | Should -BeExactly 'recovery-point-list-incomplete'
        @($script:Az.Calls | Where-Object { $_.Method -ceq 'GET' -and $_.Path -match '/recoveryPoints$' }).Count | Should -Be 20
    }

    It 'takes points of the operational store only for no vaulted point: the operational range is read as built, and the backup is in-place-only' {
        $now = [datetime]::UtcNow
        $script:Az = New-ChosenBlobWorld -Ranges -Point @((New-BlobPointBody -Name 'p1' -Time $now.AddDays(-1) -Store 'OperationalStore'))
        $answer = Invoke-BlobProvider -Context $script:Context -Option (New-ChosenBlobOption) -Preflight
        @($answer[0].checks).Count | Should -Be 0
        @(Get-PointRead -State $script:Az).Count | Should -Be 0
        @($script:Az.Calls | Where-Object { $_.Method -ceq 'POST' -and $_.Path -match '/findRestorableTimeRanges$' }).Count | Should -Be 1
    }

    It 'refuses <Name> as customer-config with the reason <Reason>, in the manifest and in the options, before any read of the instance' -ForEach $script:BadChoiceCase {
        $script:Az = New-ChosenBlobWorld -Point @((New-BlobPointBody -Name 'p1' -Time ([datetime]::UtcNow.AddDays(-1))))
        Set-BlobManifestChoice -Context $script:Context -Choice $Choice
        $fromManifest = Invoke-BlobProvider -Context $script:Context -Option (New-ChosenBlobOption) -Preflight
        (Get-CheckOf -Answer $fromManifest[0] -Id 'customer-config').reason | Should -BeExactly $Reason
        @($script:Az.Calls | Where-Object { $_.Path -match '/backupInstances' }).Count | Should -Be 0
        $script:Context = New-RestoreTestContext
        $script:Az = New-ChosenBlobWorld -Point @((New-BlobPointBody -Name 'p1' -Time ([datetime]::UtcNow.AddDays(-1))))
        $fromOption = Invoke-BlobProvider -Context $script:Context -Option (New-ChosenBlobOption -Recovery $Choice) -Preflight
        (Get-CheckOf -Answer $fromOption[0] -Id 'customer-config').reason | Should -BeExactly $Reason
    }

    It 'reads a handed point as built: no list, and the eligibility is asked all the same, with no read of the subscription or of the source account' {
        $script:Az = New-BlobWorld
        $answer = Invoke-BlobProvider -Context $script:Context -Preflight
        @($answer[0].checks | Where-Object { $_.state -ceq 'unavailable' }).Count | Should -Be 0
        @($script:Az.Calls | Where-Object { $_.Path -match '/recoveryPoints$' }).Count | Should -Be 0
        @($script:Az.Calls | Where-Object { $_.Path -ceq "/subscriptions/$script:Sub" -or $_.Path -ceq $script:SourceAccountId }).Count | Should -Be 0
    }

    It 'takes the point that the options name and not the one of the context when the two differ: the option wins, as in the other three providers' {
        $script:Az = New-BlobWorld
        $script:Context.Restore.RecoveryPoint = [pscustomobject]@{ id = "$script:InstanceId/recoveryPoints/rp0002" }
        $answer = Invoke-BlobProvider -Context $script:Context -Preflight
        @($answer[0].checks | Where-Object { $_.state -ceq 'unavailable' }).Count | Should -Be 0
        @(Get-PointRead -State $script:Az) | Should -Be @('rp0001')
    }

    It 'asks the eligibility about the region of the vault, where the target account is made, and not about the region of the twin: a vault in eastus and a twin in westus refuse nothing' {
        $document = ConvertFrom-Json -InputObject (Get-BlobVaultText) -AsHashtable
        $document['location'] = 'eastus'
        $script:Az = New-BlobWorld -VaultText (ConvertTo-Json -InputObject $document -Depth 20 -Compress)
        $script:Context.Twin.Region | Should -BeExactly 'westus'
        $answer = Invoke-BlobProvider -Context $script:Context -Preflight
        @($answer[0].checks | Where-Object { $_.state -ceq 'unavailable' }).Count | Should -Be 0
        @($answer[0].checks | Where-Object { $_.id -ceq 'region' }).Count | Should -Be 0
    }

    It 'lists no point when the target is not available (the twin has no region): nothing is listed and no point is read' {
        $script:Az = New-ChosenBlobWorld -Point @((New-BlobPointBody -Name 'p1' -Time ([datetime]::UtcNow.AddDays(-1)))) -Ranges
        $script:Context.Twin.Region = $null
        $answer = Invoke-BlobProvider -Context $script:Context -Option (New-ChosenBlobOption) -Preflight
        @($answer).Count | Should -BeGreaterThan 0
        @($script:Az.Calls | Where-Object { $_.Path -match '/recoveryPoints$' }).Count | Should -Be 0
        @(Get-PointRead -State $script:Az).Count | Should -Be 0
    }

    Context 'a twin in another subscription than the vault' {

        BeforeAll {
            $script:Other = '99999999-9999-9999-9999-999999999999'
            function Get-CsrVaultText {
                param([string]$State = 'Enabled')
                Get-BlobVaultText -Property @{ restoreSettings = @{ crossSubscriptionRestoreSettings = @{ crossSubscriptionRestoreState = $State } } }
            }
            function Get-IsolatedRoute {
                param([string]$KeySource = 'Microsoft.Storage', [switch]$NoAccount)
                $route = [System.Collections.Generic.List[hashtable]]::new()
                $route.Add(@{ Method = 'GET'; Pattern = ('/subscriptions/' + $script:Other + '$'); Json = ('{"subscriptionId":"' + $script:Other + '","state":"Enabled"}') })
                if (-not $NoAccount) { $route.Add(@{ Method = 'GET'; Pattern = '/storageAccounts/stsrcexample$'; Json = ('{"properties":{"encryption":{"keySource":"' + $KeySource + '"}}}') }) }
                , $route.ToArray()
            }
        }

        It 'restores a vaulted point into another subscription when the vault allows it and the source is not encrypted with a key of the customer: the tenants and the account are read once each' {
            $script:Context = New-RestoreTestContext -SubscriptionId $script:Other
            $script:Az = New-BlobWorld -VaultText (Get-CsrVaultText) -Extra (Get-IsolatedRoute)
            $answer = Invoke-BlobProvider -Context $script:Context -Preflight
            @($answer[0].checks | Where-Object { $_.id -ceq 'csr-constraint' }).Count | Should -Be 0
            (Get-CheckOf -Answer $answer[0] -Id 'retention').state | Should -BeExactly 'pass'
            @($script:Az.Calls | Where-Object { $_.Method -ceq 'GET' -and $_.Path -ceq "/subscriptions/$script:Other" }).Count | Should -Be 1
            @($script:Az.Calls | Where-Object { $_.Method -ceq 'GET' -and $_.Path -ceq $script:SourceAccountId }).Count | Should -Be 1
        }

        It 'refuses with unavailable(csr-constraint) and the reason <Reason> when <Name>, appended last' -ForEach @(
            @{ Name = 'the vault says Disabled'; State = 'Disabled'; KeySource = 'Microsoft.Storage'; NoAccount = $false; Reason = 'csr-vault-disabled' }
            @{ Name = 'the source account is encrypted with a key of the customer'; State = 'Enabled'; KeySource = 'Microsoft.Keyvault'; NoAccount = $false; Reason = 'csr-cmk' }
            @{ Name = 'the source account cannot be read, so the key fact is unknown'; State = 'Enabled'; KeySource = 'Microsoft.Storage'; NoAccount = $true; Reason = 'csr-fact-unknown' }
        ) {
            $script:Context = New-RestoreTestContext -SubscriptionId $script:Other
            $script:Az = New-BlobWorld -VaultText (Get-CsrVaultText -State $State) -Extra (Get-IsolatedRoute -KeySource $KeySource -NoAccount:$NoAccount)
            $answer = Invoke-BlobProvider -Context $script:Context -Preflight
            $check = Get-CheckOf -Answer $answer[0] -Id 'csr-constraint'
            $check.state | Should -BeExactly 'unavailable'
            $check.reason | Should -BeExactly $Reason
            @($answer[0].checks)[-1].id | Should -BeExactly 'csr-constraint'
            @($script:Az.Calls | Where-Object { $_.Method -cne 'GET' }).Count | Should -Be 0
        }
    }
}
