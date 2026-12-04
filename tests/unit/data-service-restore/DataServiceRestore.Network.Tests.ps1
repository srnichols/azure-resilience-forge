#Requires -Version 7.4
#Requires -Modules Pester

# The tests of the three network functions of
# src/scripts/dr-pipeline/lib/DataServiceRestore.Common.psm1: New-DataRestorePrivateAccess (SQL and Cosmos DB), New-DataRestoreFlexibleNetwork
# (PostgreSQL and MySQL flexible servers) and Test-RestoredResourcePrivate (the five kinds). An expected value is never changed to make the module pass.
# The decisions that the descriptors leave open are pinned here:
#   - a result is a check { id, state, reason }: pass (id private-endpoint for a private access, target-vnet for a flexible network), unavailable (id
#     target-vnet, private-dns or private-endpoint, with a sentence in reason) or whatif (a call under -WhatIf makes no call at all, reads included).
#   - the functions decide from reads and write only after the last read (a refusal writes nothing); a cleanup ref is listed BEFORE the call that creates
#     the resource (the fake of the network sees the refs at the moment of each PUT); the link of a zone and the zone group of an endpoint are no refs.
#   - a zone or an endpoint that provenance proves this run created is adopted (nothing is written again) and listed once; a zone of the twin group that
#     this run did not create is reused when it is linked to the twin network and is never listed; a foreign endpoint of the same name is refused.
#   - Test-RestoredResourcePrivate answers { private, reason } with a closed set of tokens and never throws for a document it cannot read; it is stricter
#     than the rule of the providers in one place: EVERY approved private endpoint connection has to belong to the twin network (and one at least has to exist).
# Every Azure call goes through the strict fake of az (New-DataRestoreMock) in the scope of ScanEngine.Common; a stateful fake of the Network provider
# answers the reads and keeps what the PUTs write. Nothing reaches Azure.

BeforeAll {
    . (Join-Path $PSScriptRoot '..' '..' 'data-service-restore' '_common.ps1')
    $script:RepoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..' '..' '..')).Path
    $script:Lib = Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'lib'
    $script:ModulePath = Join-Path $script:Lib 'DataServiceRestore.Common.psm1'
    $script:ModuleState = Get-DataRestoreModuleState
    $script:NoAzure = Enter-OfflineEnvironment
    $script:ExitCodeBefore = Get-DataRestoreExitCodeState
    foreach ($name in 'ScanEngine.Common', 'ScanQuery', 'StageOrchestrator', 'RestoreProvider', 'ForgeRunTag') { Import-Module (Join-Path $script:Lib "$name.psm1") -ErrorAction Stop }
    # The module does not exist yet: this import is the first red.
    Import-Module $script:ModulePath -ErrorAction Stop

    $script:Sub = '00000000-0000-0000-0000-000000000000'
    $script:Run = 'dr-20261107-0a1b2c3d'
    $script:TwinRg = "rg-forge-vtwin-$script:Run"
    $script:VnetId = "/subscriptions/$script:Sub/resourceGroups/$script:TwinRg/providers/Microsoft.Network/virtualNetworks/vnet-forge-twin"
    $script:OtherVnetId = "/subscriptions/$script:Sub/resourceGroups/rg-other/providers/Microsoft.Network/virtualNetworks/vnet-source"
    $script:PeSubnet = "$script:VnetId/subnets/snet-forge-pe"
    $script:SqlId = "/subscriptions/$script:Sub/resourceGroups/$script:TwinRg/providers/Microsoft.Sql/servers/sql-0a1b2c3d4e"
    $script:CosmosId = "/subscriptions/$script:Sub/resourceGroups/$script:TwinRg/providers/Microsoft.DocumentDB/databaseAccounts/cosmos-0a1b2c3d4e"
    $script:PeSubnets = @(@{ Name = 'snet-forge-pe' }, @{ Name = 'snet-forge-vm' })

    function Get-Failure {
        param([Parameter(Mandatory)][scriptblock]$Script)
        try { [void](& $Script) }
        catch { return $_ }
        $null
    }

    function New-Context {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'A test helper that builds in-memory data.')]
        param([string]$Region = 'westus', [string]$RunId = $script:Run, [int]$TtlMinutes = 480, [hashtable]$Option = @{})
        New-DataRestoreTestContext -ArtifactsDir (Join-Path $TestDrive 'artifacts') -Region $Region -RunId $RunId -TtlMinutes $TtlMinutes -Option $Option
    }

    function Get-LocalPath {
        param([Parameter(Mandatory)][object]$Call)
        ([string]$Call.Path) -replace '^https://management\.azure\.com(?=/)', ''
    }

    function Get-ZoneId {
        param([Parameter(Mandatory)][string]$Name, [string]$Group = $script:TwinRg)
        Get-DataRestoreTestId -Group $Group -Type 'Microsoft.Network/privateDnsZones' -Name $Name
    }

    function Get-PeId {
        param([string]$RunId = $script:Run)
        Get-DataRestoreTestId -Group "rg-forge-vtwin-$RunId" -Type 'Microsoft.Network/privateEndpoints' -Name (New-DataRestoreName -Kind 'private-endpoint' -RunId $RunId)
    }

    function New-ZoneDoc {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'A test helper that builds in-memory data.')]
        param([Parameter(Mandatory)][string]$Name, [hashtable]$Tag)
        $doc = @{ id = (Get-ZoneId -Name $Name); name = $Name; type = 'Microsoft.Network/privateDnsZones'; location = 'global'; properties = @{ provisioningState = 'Succeeded' } }
        if ($null -ne $Tag) { $doc['tags'] = $Tag }
        $doc
    }

    function New-LinkDoc {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'A test helper that builds in-memory data.')]
        param([Parameter(Mandatory)][string]$ZoneName, [Parameter(Mandatory)][string]$VnetId, [string]$Name = 'link-existing', [hashtable]$Tag)
        $doc = @{
            id         = ((Get-ZoneId -Name $ZoneName) + '/virtualNetworkLinks/' + $Name)
            name       = $Name
            type       = 'Microsoft.Network/privateDnsZones/virtualNetworkLinks'
            location   = 'global'
            properties = @{ virtualNetwork = @{ id = $VnetId }; registrationEnabled = $false; virtualNetworkLinkState = 'Completed'; provisioningState = 'Succeeded' }
        }
        if ($null -ne $Tag) { $doc['tags'] = $Tag }
        $doc
    }

    function New-PeDoc {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'A test helper that builds in-memory data.')]
        param([hashtable]$Tag, [string]$Target = $script:SqlId, [string]$GroupId = 'sqlServer')
        $doc = @{
            id         = (Get-PeId)
            name       = (New-DataRestoreName -Kind 'private-endpoint' -RunId $script:Run)
            type       = 'Microsoft.Network/privateEndpoints'
            location   = 'westus'
            properties = @{
                provisioningState             = 'Succeeded'
                subnet                        = @{ id = $script:PeSubnet }
                privateLinkServiceConnections = @(@{ name = 'connection'; properties = @{ privateLinkServiceId = $Target; groupIds = @($GroupId) } })
            }
        }
        if ($null -ne $Tag) { $doc['tags'] = $Tag }
        $doc
    }

    function New-GroupDoc {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'A test helper that builds in-memory data.')]
        param([string]$ZoneName = 'privatelink.database.windows.net')
        @{
            id         = ((Get-PeId) + '/privateDnsZoneGroups/default')
            name       = 'default'
            properties = @{ provisioningState = 'Succeeded'; privateDnsZoneConfigs = @(@{ name = 'config'; properties = @{ privateDnsZoneId = (Get-ZoneId -Name $ZoneName) } }) }
        }
    }

    # A stateful fake of the Network provider on top of the strict fake of az: the VNet of the twin with the subnets it is given, the resources that a
    # test seeds, and every PUT stored (with the cleanup refs of the context at the moment of the PUT, so that a test can see that a ref came first).
    # (It sits in the one BeforeAll of the file: Pester keeps one BeforeAll per scope, so a second one would replace the setup above.)
    function New-FakeNetwork {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'A test helper that builds in-memory data.')]
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSReviewUnusedParameter', 'Context', Justification = 'Used inside a script block that the analyzer does not follow.')]
        param(
            [Parameter(Mandatory)][pscustomobject]$Context,
            [object[]]$Subnet = @(),
            [hashtable[]]$Resource = @(),
            [string]$Location = 'westus',
            [string]$VnetId = $script:VnetId
        )

        $store = @{}
        $created = @{}
        $puts = [System.Collections.Generic.List[object]]::new()
        $served = [System.Collections.Generic.List[object]]::new()
        $settings = @{ FailPut = ''; PeStates = @('Succeeded'); PeReads = 0 }
        $notFound = Get-DataRestoreMockFailure -Status 404 -Code 'ResourceNotFound'
        $broken = Get-DataRestoreMockFailure -Status 500 -Code 'InternalServerError'
        $subnets = [System.Collections.Generic.List[object]]::new()
        foreach ($entry in $Subnet) {
            $properties = @{ addressPrefix = '10.0.1.0/24'; delegations = @() }
            if ($entry.ContainsKey('Delegation')) { $properties['delegations'] = @(@{ name = 'delegation'; properties = @{ serviceName = $entry['Delegation'] } }) }
            $subnets.Add(@{ id = "$VnetId/subnets/$($entry['Name'])"; name = [string]$entry['Name']; properties = $properties })
        }
        $store[$VnetId.ToLowerInvariant()] = @{ id = $VnetId; name = ($VnetId -split '/')[-1]; type = 'Microsoft.Network/virtualNetworks'; location = $Location; properties = @{ subnets = $subnets.ToArray() } }
        foreach ($item in $Resource) { $store[([string]$item['id']).ToLowerInvariant()] = $item }
        $reply = {
            param($Call)
            $path = ([string]$Call.Path) -replace '^https://management\.azure\.com(?=/)', ''
            $key = $path.ToLowerInvariant()
            if ($Call.Method -ceq 'PUT') {
                $refs = @(foreach ($ref in @($Context.Restore.CleanupRefs)) { '{0} {1}' -f $ref.kind, $ref.resourceId })
                $puts.Add([pscustomobject]@{ Index = $Call.Index; Path = $path; ApiVersion = $Call.ApiVersion; Body = $Call.Body; Refs = $refs })
                if ($settings.FailPut -ne '' -and $path -match $settings.FailPut) { return $broken }
                $properties = @{}
                $body = $Call.Body
                if ($body -is [System.Collections.IDictionary] -and $body.Contains('properties')) { foreach ($name in @($body['properties'].Keys)) { $properties[$name] = $body['properties'][$name] } }
                $properties['provisioningState'] = $(if ($path -match '/privateEndpoints/[^/]+$') { [string]$settings.PeStates[0] } else { 'Succeeded' })
                $stored = @{ id = $path; name = ($path -split '/')[-1]; properties = $properties }
                foreach ($name in 'location', 'tags') { if ($body -is [System.Collections.IDictionary] -and $body.Contains($name)) { $stored[$name] = $body[$name] } }
                $store[$key] = $stored
                $created[$key] = $true
                return $stored
            }
            if ($Call.Method -ceq 'GET') {
                $tagsSuffix = '/providers/microsoft.resources/tags/default'
                if ($key.EndsWith($tagsSuffix, [System.StringComparison]::Ordinal)) {
                    $owner = $key.Substring(0, $key.Length - $tagsSuffix.Length)
                    if (-not $store.ContainsKey($owner)) { return $notFound }
                    $document = @{ id = $path; name = 'default'; properties = @{} }
                    if ($store[$owner].ContainsKey('tags')) { $document['properties']['tags'] = $store[$owner]['tags'] }
                    return $document
                }
                if ($store.ContainsKey($key)) {
                    if ($created.ContainsKey($key) -and $key -match '/privateendpoints/[^/]+$') {
                        $position = [math]::Min([int]$settings.PeReads, [int]($settings.PeStates.Count - 1))
                        $settings.PeReads = [int]$settings.PeReads + 1
                        $state = [string]$settings.PeStates[$position]
                        $served.Add([pscustomobject]@{ Index = $Call.Index; State = $state })
                        $copy = @{}
                        foreach ($name in @($store[$key].Keys)) { $copy[$name] = $store[$key][$name] }
                        $copy['properties'] = @{}
                        foreach ($name in @($store[$key]['properties'].Keys)) { $copy['properties'][$name] = $store[$key]['properties'][$name] }
                        $copy['properties']['provisioningState'] = $state
                        return $copy
                    }
                    return $store[$key]
                }
                foreach ($listed in 'privatednszones', 'virtualnetworklinks') {
                    if ($key.EndsWith('/' + $listed, [System.StringComparison]::Ordinal)) {
                        $below = @($store.Keys | Where-Object { $_.StartsWith($key + '/', [System.StringComparison]::Ordinal) -and $_.IndexOf('/', $key.Length + 1) -lt 0 } | Sort-Object | ForEach-Object { $store[$_] })
                        return @{ value = $below }
                    }
                }
                return $notFound
            }
            return $broken
        }.GetNewClosure()
        $mock = New-DataRestoreMock -Route @(@{ Pattern = '.'; Reply = $reply })
        [pscustomobject]@{ Mock = $mock; Puts = $puts; Store = $store; Settings = $settings; Served = $served }
    }

    # What the module of the data-service-restore group does for a SQL or Cosmos DB target: the context, the fake of the network and the one result.
    function Invoke-Fresh {
        param(
            [string]$Kind = 'sql-server',
            [string]$GroupId,
            [object[]]$Subnet = $script:PeSubnets,
            [hashtable[]]$Resource = @(),
            [int]$TtlMinutes = 480,
            [pscustomobject]$Context,
            [pscustomobject]$Net
        )

        if ($null -eq $Context) { $Context = New-Context -TtlMinutes $TtlMinutes }
        if ($null -eq $Net) { $Net = New-FakeNetwork -Context $Context -Subnet $Subnet -Resource $Resource }
        $target = $(if ($Kind -ceq 'cosmos-account') { $script:CosmosId } else { $script:SqlId })
        $arguments = @{ Context = $Context; TargetResourceId = $target; Kind = $Kind; Confirm = $false }
        if (-not [string]::IsNullOrEmpty($GroupId)) { $arguments['GroupId'] = $GroupId }
        $check = New-DataRestorePrivateAccess @arguments
        [pscustomobject]@{ Context = $Context; Net = $Net; Check = $check; Target = $target }
    }
}

AfterAll {
    Restore-DataRestoreExitCodeState -State $script:ExitCodeBefore
    Exit-OfflineEnvironment -State $script:NoAzure
    Remove-DataRestoreModuleSince -State $script:ModuleState
}

Describe 'New-DataRestorePrivateAccess' {

    BeforeEach {
        # The wait of the module must not sleep in a test.
        Mock Start-Sleep -ModuleName DataServiceRestore.Common { }
    }

    Context 'what it refuses before any call' {

        It 'refuses the kind <Kind> with the typed DataRestoreKindUnsupported, and makes no call and lists nothing' -ForEach @(
            @{ Kind = 'postgres-server' }, @{ Kind = 'mysql-server' }, @{ Kind = 'aks-cluster' }, @{ Kind = 'sql-database' }, @{ Kind = 'sql-vm-database' }
            @{ Kind = 'SQL-SERVER' }, @{ Kind = 'cosmos-account ' }, @{ Kind = 'unknown' }
        ) {
            $context = New-Context
            $net = New-FakeNetwork -Context $context -Subnet $script:PeSubnets
            $failure = Get-Failure { New-DataRestorePrivateAccess -Context $context -TargetResourceId $script:SqlId -Kind $Kind -Confirm:$false }
            $failure | Should -Not -BeNullOrEmpty
            $failure.FullyQualifiedErrorId | Should -Match 'DataRestoreKindUnsupported'
            @(Get-DataRestoreCallLog -Mock $net.Mock).Count | Should -Be 0
            @($context.Restore.CleanupRefs).Count | Should -Be 0
        }

        It 'refuses the kind under -WhatIf as well: the typed error comes before the question of the change' {
            $context = New-Context
            $failure = Get-Failure { New-DataRestorePrivateAccess -Context $context -TargetResourceId $script:SqlId -Kind 'postgres-server' -WhatIf }
            $failure.FullyQualifiedErrorId | Should -Match 'DataRestoreKindUnsupported'
        }

        It 'refuses a group id that the kind does not have: <Why>' -ForEach @(
            @{ Why = 'a SQL server with the group id of Cosmos DB'; Kind = 'sql-server'; Group = 'Sql' }
            @{ Why = 'a Cosmos DB account with the group id of SQL'; Kind = 'cosmos-account'; Group = 'sqlServer' }
            @{ Why = 'a Cosmos DB account with a group id in another letter case'; Kind = 'cosmos-account'; Group = 'sql' }
            @{ Why = 'a Cosmos DB account with a group id that no API has'; Kind = 'cosmos-account'; Group = 'Redis' }
            @{ Why = 'a Cosmos DB account with a zero-width space after the group id'; Kind = 'cosmos-account'; Group = ('Sql' + [char]0x200B) }
        ) {
            $context = New-Context
            $net = New-FakeNetwork -Context $context -Subnet $script:PeSubnets
            $target = $(if ($Kind -ceq 'sql-server') { $script:SqlId } else { $script:CosmosId })
            $failure = Get-Failure { New-DataRestorePrivateAccess -Context $context -TargetResourceId $target -Kind $Kind -GroupId $Group -Confirm:$false }
            $failure | Should -Not -BeNullOrEmpty
            $failure.FullyQualifiedErrorId | Should -Match 'DataRestoreKindUnsupported'
            @(Get-DataRestoreCallLog -Mock $net.Mock).Count | Should -Be 0
        }

        It 'refuses a target in <Where> with the typed DataRestoreWriteRefused, because the connection would be a write toward it, and reads nothing' -ForEach @(
            @{ Where = 'the source CELL group'; Id = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-forge-cell-src/providers/Microsoft.Sql/servers/s' }
            @{ Where = 'the production group'; Id = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-prod-app/providers/Microsoft.Sql/servers/s' }
            @{ Where = 'the production group in another letter case'; Id = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/RG-PROD-APP/providers/Microsoft.Sql/servers/s' }
            @{ Where = 'a group that is the production group with a soft hyphen in it'; Id = ('/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-prod-' + [char]0x00AD + 'app/providers/Microsoft.Sql/servers/s') }
            @{ Where = 'a group that is the source CELL group with a zero-width space in it'; Id = ('/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-forge-cell-' + [char]0x200B + 'src/providers/Microsoft.Sql/servers/s') }
            @{ Where = 'another group'; Id = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-else/providers/Microsoft.Sql/servers/s' }
            @{ Where = 'another subscription'; Id = '/subscriptions/00000000-0000-0000-0000-000000000003/resourceGroups/rg-forge-vtwin-dr-20261107-0a1b2c3d/providers/Microsoft.Sql/servers/s' }
            @{ Where = 'the twin group itself, as a group-level id'; Id = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-forge-vtwin-dr-20261107-0a1b2c3d' }
        ) {
            $context = New-Context
            $net = New-FakeNetwork -Context $context -Subnet $script:PeSubnets
            $failure = Get-Failure { New-DataRestorePrivateAccess -Context $context -TargetResourceId $Id -Kind 'sql-server' -Confirm:$false }
            $failure | Should -Not -BeNullOrEmpty
            $failure.FullyQualifiedErrorId | Should -Match 'DataRestoreWriteRefused'
            @(Get-DataRestoreCallLog -Mock $net.Mock).Count | Should -Be 0
            @($context.Restore.CleanupRefs).Count | Should -Be 0
        }

        # The typed errors of this function name no value of the caller.
        It 'names neither the kind, the group id nor the id of the target in the message of its typed errors' {
            $context = New-Context
            $net = New-FakeNetwork -Context $context -Subnet $script:PeSubnets
            $kind = Get-Failure { New-DataRestorePrivateAccess -Context $context -TargetResourceId $script:SqlId -Kind 'redis-secret-kind-31' -Confirm:$false }
            $kind.FullyQualifiedErrorId | Should -Match 'DataRestoreKindUnsupported'
            $kind.Exception.Message | Should -Not -Match 'redis-secret-kind-31'
            $group = Get-Failure { New-DataRestorePrivateAccess -Context $context -TargetResourceId $script:CosmosId -Kind 'cosmos-account' -GroupId 'secret-group-id-42' -Confirm:$false }
            $group.FullyQualifiedErrorId | Should -Match 'DataRestoreKindUnsupported'
            $group.Exception.Message | Should -Not -Match 'secret-group-id-42'
            $target = Get-Failure { New-DataRestorePrivateAccess -Context $context -TargetResourceId '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-secret-group-77/providers/Microsoft.Sql/servers/sql-secret-name-55' -Kind 'sql-server' -Confirm:$false }
            $target.FullyQualifiedErrorId | Should -Match 'DataRestoreWriteRefused'
            $target.Exception.Message | Should -Not -Match 'rg-secret-group-77|sql-secret-name-55'
            @(Get-DataRestoreCallLog -Mock $net.Mock).Count | Should -Be 0
        }
    }

    Context 'the subnet of the endpoint' {

        It 'is unavailable(target-vnet), and writes and lists nothing, when <Why>' -ForEach @(
            @{ Why = 'the twin network has no subnet'; Names = @() }
            @{ Why = 'no subnet name ends -pe'; Names = @('snet-forge-vm', 'snet-forge-app') }
            @{ Why = 'a name only has pe inside it'; Names = @('snet-pe-forge') }
            @{ Why = 'a name ends -pe2'; Names = @('snet-forge-pe2') }
            @{ Why = 'a name ends pe with no dash'; Names = @('snetpe') }
            @{ Why = 'a name ends -pe and a space'; Names = @('snet-forge-pe ') }
            @{ Why = 'a name ends -pe and a zero-width space'; Names = @(('snet-forge-pe' + [char]0x200B)) }
            @{ Why = 'two names end -pe'; Names = @('snet-a-pe', 'snet-b-pe') }
        ) {
            $context = New-Context
            $subnets = @($Names | ForEach-Object { @{ Name = $_ } })
            $net = New-FakeNetwork -Context $context -Subnet $subnets
            $check = New-DataRestorePrivateAccess -Context $context -TargetResourceId $script:SqlId -Kind 'sql-server' -Confirm:$false
            @($check).Count | Should -Be 1
            $check.id | Should -BeExactly 'target-vnet'
            $check.state | Should -BeExactly 'unavailable'
            $check.reason | Should -Not -BeNullOrEmpty
            @($net.Puts).Count | Should -Be 0
            @(Get-DataRestoreCallLog -Mock $net.Mock | Where-Object { $_.Method -cne 'GET' }).Count | Should -Be 0
            @($context.Restore.CleanupRefs).Count | Should -Be 0
        }

        It 'picks the one subnet whose name ends -pe among others and reads the twin network, not another' {
            $run = Invoke-Fresh -Subnet @(@{ Name = 'snet-forge-vm' }, @{ Name = 'snet-forge-pe' }, @{ Name = 'snet-forge-pe-not' })
            $run.Check.state | Should -BeExactly 'pass'
            $run.Check.subnetId | Should -BeExactly $script:PeSubnet
            @(Get-DataRestoreCallLog -Mock $run.Net.Mock -Method GET | Where-Object { (Get-LocalPath -Call $_) -ceq $script:VnetId }).Count | Should -BeGreaterThan 0
        }
    }

    Context 'the creation of a private access' {

        It 'creates the zone, its link, the endpoint and the zone group, in this order, and decides from its reads before the first write' {
            $run = Invoke-Fresh
            $calls = @(Get-DataRestoreCallLog -Mock $run.Net.Mock)
            $puts = @($calls | Where-Object { $_.Method -ceq 'PUT' })
            $puts.Count | Should -Be 4
            $zoneId = Get-ZoneId -Name 'privatelink.database.windows.net'
            (Get-LocalPath -Call $puts[0]) | Should -BeExactly $zoneId
            (Get-LocalPath -Call $puts[1]) | Should -MatchExactly ('^' + [regex]::Escape($zoneId) + '/virtualNetworkLinks/[A-Za-z0-9][A-Za-z0-9._-]{0,79}$')
            (Get-LocalPath -Call $puts[2]) | Should -BeExactly (Get-PeId)
            (Get-LocalPath -Call $puts[3]) | Should -BeExactly ((Get-PeId) + '/privateDnsZoneGroups/default')
            $before = @($calls | Where-Object { $_.Index -lt $puts[0].Index })
            @($before | Where-Object { (Get-LocalPath -Call $_) -ceq $script:VnetId }).Count | Should -BeGreaterThan 0
            @($before | Where-Object { (Get-LocalPath -Call $_) -ceq $zoneId }).Count | Should -BeGreaterThan 0
            @($before | Where-Object { (Get-LocalPath -Call $_) -ceq (Get-PeId) }).Count | Should -BeGreaterThan 0
            @($calls | Where-Object { $_.Method -cnotin @('GET', 'PUT') }).Count | Should -Be 0
            @($run.Net.Mock.Violations).Count | Should -Be 0
            { Assert-OnlyTwinWrites -Mock $run.Net.Mock -Context $run.Context } | Should -Not -Throw
        }

        It 'lists the zone and then the endpoint in the cleanup refs before the call that creates each, and lists nothing else' {
            $run = Invoke-Fresh
            $zoneId = Get-ZoneId -Name 'privatelink.database.windows.net'
            $zonePut = @($run.Net.Puts | Where-Object { $_.Path -ceq $zoneId })
            $zonePut.Count | Should -Be 1
            $zonePut[0].Refs | Should -Contain "private-dns-zone $zoneId"
            $zonePut[0].Refs | Should -Not -Contain ('private-endpoint ' + (Get-PeId))
            $pePut = @($run.Net.Puts | Where-Object { $_.Path -ceq (Get-PeId) })
            $pePut.Count | Should -Be 1
            $pePut[0].Refs | Should -Contain ('private-endpoint ' + (Get-PeId))
            $refs = @($run.Context.Restore.CleanupRefs)
            $refs.Count | Should -Be 2
            $refs[0].kind | Should -BeExactly 'private-dns-zone'
            $refs[0].resourceId | Should -BeExactly $zoneId
            $refs[1].kind | Should -BeExactly 'private-endpoint'
            $refs[1].resourceId | Should -BeExactly (Get-PeId)
            foreach ($ref in $refs) { $ref.createdByRunId | Should -BeExactly $script:Run }
        }

        It 'tags the zone, the link and the endpoint with Get-ForgeRunTag for this run and the time to live of the context (<Minutes> minutes)' -ForEach @(
            @{ Minutes = 480 }, @{ Minutes = 60 }
        ) {
            $run = Invoke-Fresh -TtlMinutes $Minutes
            $tagged = @($run.Net.Puts | Where-Object { $_.Path -notmatch '/privateDnsZoneGroups/' })
            $tagged.Count | Should -Be 3
            foreach ($put in $tagged) {
                $tags = $put.Body['tags']
                $tags | Should -Not -BeNullOrEmpty -Because "the tags of $($put.Path)"
                (Test-ForgeRunTag -RunTag $tags -RunId $script:Run) | Should -BeTrue -Because "the tags of $($put.Path)"
                $tags['drillId'] | Should -BeExactly $script:Run
                $tags['forge-ttl-minutes'] | Should -BeExactly ([string]$Minutes)
                $expires = [datetime]::ParseExact($tags['forge-expires-utc'], 'yyyy-MM-ddTHH:mm:ssZ', [cultureinfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::AssumeUniversal -bor [System.Globalization.DateTimeStyles]::AdjustToUniversal)
                $expires | Should -BeGreaterThan ([datetime]::UtcNow.AddMinutes($Minutes - 10))
                $expires | Should -BeLessThan ([datetime]::UtcNow.AddMinutes($Minutes + 10))
            }
        }

        It 'creates the endpoint for the target and the group id of the kind, in the -pe subnet and the region of the twin, and a zone group that names the zone: <Kind>' -ForEach @(
            @{ Kind = 'sql-server'; Group = 'sqlServer'; Zone = 'privatelink.database.windows.net' }
            @{ Kind = 'cosmos-account'; Group = 'Sql'; Zone = 'privatelink.documents.azure.com' }
        ) {
            $run = Invoke-Fresh -Kind $Kind
            $pe = @($run.Net.Puts | Where-Object { $_.Path -ceq (Get-PeId) })[0]
            $pe.Body['location'] | Should -BeExactly 'westus'
            $pe.Body['properties']['subnet']['id'] | Should -BeExactly $script:PeSubnet
            $pe.Body['properties'].ContainsKey('manualPrivateLinkServiceConnections') | Should -BeFalse
            $connections = @($pe.Body['properties']['privateLinkServiceConnections'])
            $connections.Count | Should -Be 1
            $connections[0]['name'] | Should -MatchExactly '^[A-Za-z0-9][A-Za-z0-9._-]{0,79}$'
            $connections[0]['properties']['privateLinkServiceId'] | Should -BeExactly $run.Target
            @($connections[0]['properties']['groupIds']) | Should -Be @($Group)
            $groupPut = @($run.Net.Puts | Where-Object { $_.Path -match '/privateDnsZoneGroups/' })
            $groupPut.Count | Should -Be 1
            $configs = @($groupPut[0].Body['properties']['privateDnsZoneConfigs'])
            $configs.Count | Should -Be 1
            $configs[0]['properties']['privateDnsZoneId'] | Should -BeExactly (Get-ZoneId -Name $Zone)
            $run.Check.privateDnsZoneId | Should -BeExactly (Get-ZoneId -Name $Zone)
        }

        It 'creates the zone global and the link to the twin network without registration' {
            $run = Invoke-Fresh
            $zonePut = @($run.Net.Puts | Where-Object { $_.Path -ceq (Get-ZoneId -Name 'privatelink.database.windows.net') })[0]
            $zonePut.Body['location'] | Should -BeExactly 'global'
            $linkPut = @($run.Net.Puts | Where-Object { $_.Path -match '/virtualNetworkLinks/' })[0]
            $linkPut.Body['location'] | Should -BeExactly 'global'
            $linkPut.Body['properties']['virtualNetwork']['id'] | Should -BeExactly $script:VnetId
            $linkPut.Body['properties']['registrationEnabled'] | Should -BeOfType [bool]
            $linkPut.Body['properties']['registrationEnabled'] | Should -BeFalse
        }

        It 'takes the group id and the zone of a Cosmos DB API from one table: <GroupId> goes to <Zone>' -ForEach @(
            @{ GroupId = 'Sql'; Zone = 'privatelink.documents.azure.com' }
            @{ GroupId = 'MongoDB'; Zone = 'privatelink.mongo.cosmos.azure.com' }
            @{ GroupId = 'Gremlin'; Zone = 'privatelink.gremlin.cosmos.azure.com' }
            @{ GroupId = 'Table'; Zone = 'privatelink.table.cosmos.azure.com' }
        ) {
            $run = Invoke-Fresh -Kind 'cosmos-account' -GroupId $GroupId
            @($run.Net.Puts | Where-Object { $_.Path -ceq (Get-ZoneId -Name $Zone) }).Count | Should -Be 1
            $pe = @($run.Net.Puts | Where-Object { $_.Path -ceq (Get-PeId) })[0]
            @($pe.Body['properties']['privateLinkServiceConnections'][0]['properties']['groupIds']) | Should -Be @($GroupId)
            $run.Check.state | Should -BeExactly 'pass'
        }

        It 'returns one check that passes with what a provider needs, and no secret' {
            $run = Invoke-Fresh
            @($run.Check).Count | Should -Be 1
            $run.Check.id | Should -BeExactly 'private-endpoint'
            $run.Check.state | Should -BeExactly 'pass'
            $run.Check.reason | Should -BeNullOrEmpty
            $run.Check.privateEndpointId | Should -BeExactly (Get-PeId)
            $run.Check.privateDnsZoneId | Should -BeExactly (Get-ZoneId -Name 'privatelink.database.windows.net')
            $run.Check.subnetId | Should -BeExactly $script:PeSubnet
            { Assert-NoSecretInResult -Result $run.Check } | Should -Not -Throw
        }

        It 'sends every call with the api-version of its service' {
            $run = Invoke-Fresh
            $calls = @(Get-DataRestoreCallLog -Mock $run.Net.Mock)
            $calls.Count | Should -BeGreaterThan 4
            foreach ($call in $calls) {
                $path = Get-LocalPath -Call $call
                if ($path -match '/providers/Microsoft\.Resources/tags/') { $expected = '2021-04-01' }
                elseif ($path -match '/privateDnsZones(/|$)') { $expected = Get-DataRestoreApiVersion -Service 'private-dns' }
                else { $expected = Get-DataRestoreApiVersion -Service 'private-access' }
                $call.ApiVersion | Should -BeExactly $expected -Because "$($call.Method) $path"
            }
        }

        It 'never changes the source side: no write leaves the twin group, and nothing is deleted or patched' {
            $run = Invoke-Fresh -Kind 'cosmos-account'
            { Assert-OnlyTwinWrites -Mock $run.Net.Mock -Context $run.Context } | Should -Not -Throw
            @(Get-DataRestoreCallLog -Mock $run.Net.Mock | Where-Object { $_.Method -cin @('DELETE', 'PATCH', 'POST') }).Count | Should -Be 0
        }
    }

    Context 'a second call, a resumed run and what already exists' {

        It 'writes nothing the second time with the same context and keeps the same two refs' {
            $run = Invoke-Fresh
            $writes = @($run.Net.Puts).Count
            $second = Invoke-Fresh -Context $run.Context -Net $run.Net
            @($run.Net.Puts).Count | Should -Be $writes
            $second.Check.state | Should -BeExactly 'pass'
            $second.Check.privateEndpointId | Should -BeExactly $run.Check.privateEndpointId
            $second.Check.privateDnsZoneId | Should -BeExactly $run.Check.privateDnsZoneId
            @($run.Context.Restore.CleanupRefs).Count | Should -Be 2
        }

        It 'adopts a zone, a link, an endpoint and a zone group that provenance proves this run created: no write, and each of the two refs once' {
            $tag = Get-ForgeRunTag -RunId $script:Run -TtlMinutes 480
            $seed = @(
                (New-ZoneDoc -Name 'privatelink.database.windows.net' -Tag $tag)
                (New-LinkDoc -ZoneName 'privatelink.database.windows.net' -VnetId $script:VnetId -Tag $tag)
                (New-PeDoc -Tag $tag)
                (New-GroupDoc)
            )
            $run = Invoke-Fresh -Resource $seed
            @($run.Net.Puts).Count | Should -Be 0
            $run.Check.state | Should -BeExactly 'pass'
            $run.Check.privateEndpointId | Should -BeExactly (Get-PeId)
            $refs = @($run.Context.Restore.CleanupRefs)
            $refs.Count | Should -Be 2
            (@($refs | ForEach-Object { '{0} {1}' -f $_.kind, $_.resourceId } | Sort-Object) -join '|') | Should -BeExactly ((@("private-dns-zone $(Get-ZoneId -Name 'privatelink.database.windows.net')", ('private-endpoint ' + (Get-PeId))) | Sort-Object) -join '|')
        }

        It 'resumes after a crash between the endpoint and its zone group: only the zone group is written, and the zone and the endpoint are listed once' {
            $tag = Get-ForgeRunTag -RunId $script:Run -TtlMinutes 480
            $seed = @(
                (New-ZoneDoc -Name 'privatelink.database.windows.net' -Tag $tag)
                (New-LinkDoc -ZoneName 'privatelink.database.windows.net' -VnetId $script:VnetId -Tag $tag)
                (New-PeDoc -Tag $tag)
            )
            $run = Invoke-Fresh -Resource $seed
            @($run.Net.Puts).Count | Should -Be 1
            $run.Net.Puts[0].Path | Should -BeExactly ((Get-PeId) + '/privateDnsZoneGroups/default')
            @($run.Context.Restore.CleanupRefs).Count | Should -Be 2
            $run.Check.state | Should -BeExactly 'pass'
        }

        It 'reuses a zone that this run did not create, when <Why> and it is linked to the twin network: no write to it, no ref for it' -ForEach @(
            @{ Why = 'it has no tag'; Tag = @{} }
            @{ Why = 'it carries the drillId of another run'; Tag = @{ drillId = 'dr-20261107-ffffffff' } }
            @{ Why = 'it carries the drillId of this run in another letter case'; Tag = @{ drillId = 'DR-20261107-0A1B2C3D' } }
            @{ Why = 'it carries another tag only'; Tag = @{ owner = 'twin-builder' } }
        ) {
            $zone = 'privatelink.database.windows.net'
            $run = Invoke-Fresh -Resource @((New-ZoneDoc -Name $zone -Tag $Tag), (New-LinkDoc -ZoneName $zone -VnetId $script:VnetId))
            $paths = @($run.Net.Puts | ForEach-Object { $_.Path })
            $paths | Should -Not -Contain (Get-ZoneId -Name $zone)
            @($paths | Where-Object { $_ -match '/virtualNetworkLinks/' }).Count | Should -Be 0
            $paths | Should -Contain (Get-PeId)
            $run.Check.state | Should -BeExactly 'pass'
            $run.Check.privateDnsZoneId | Should -BeExactly (Get-ZoneId -Name $zone)
            $refs = @($run.Context.Restore.CleanupRefs)
            $refs.Count | Should -Be 1
            $refs[0].kind | Should -BeExactly 'private-endpoint'
            $groupPut = @($run.Net.Puts | Where-Object { $_.Path -match '/privateDnsZoneGroups/' })[0]
            @($groupPut.Body['properties']['privateDnsZoneConfigs'])[0]['properties']['privateDnsZoneId'] | Should -BeExactly (Get-ZoneId -Name $zone)
        }

        It 'is unavailable(private-dns), and writes and lists nothing, when a zone exists that this run did not create and <Why>' -ForEach @(
            @{ Why = 'it has no link'; Linked = 'none' }
            @{ Why = 'it is linked to another network only'; Linked = 'other' }
        ) {
            $zone = 'privatelink.database.windows.net'
            $seed = @(New-ZoneDoc -Name $zone -Tag @{ owner = 'twin-builder' })
            if ($Linked -ceq 'other') { $seed += New-LinkDoc -ZoneName $zone -VnetId $script:OtherVnetId }
            $run = Invoke-Fresh -Resource $seed
            @($run.Check).Count | Should -Be 1
            $run.Check.id | Should -BeExactly 'private-dns'
            $run.Check.state | Should -BeExactly 'unavailable'
            $run.Check.reason | Should -Not -BeNullOrEmpty
            @($run.Net.Puts).Count | Should -Be 0
            @($run.Context.Restore.CleanupRefs).Count | Should -Be 0
        }

        It 'is unavailable(private-endpoint), and writes and lists nothing, when an endpoint of the name of this run exists that this run did not create' {
            $run = Invoke-Fresh -Resource @(New-PeDoc -Tag @{ owner = 'someone' })
            $run.Check.id | Should -BeExactly 'private-endpoint'
            $run.Check.state | Should -BeExactly 'unavailable'
            $run.Check.reason | Should -Not -BeNullOrEmpty
            @($run.Net.Puts).Count | Should -Be 0
            @($run.Context.Restore.CleanupRefs).Count | Should -Be 0
        }
    }

    Context 'a failure while it creates' {

        It 'keeps the two refs and raises the error of the wrapper when the endpoint cannot be created, and writes no zone group' {
            $context = New-Context
            $net = New-FakeNetwork -Context $context -Subnet $script:PeSubnets
            $net.Settings.FailPut = '/privateEndpoints/[^/]+$'
            $failure = Get-Failure { Invoke-Fresh -Context $context -Net $net }
            $failure | Should -Not -BeNullOrEmpty
            $failure.FullyQualifiedErrorId | Should -Match 'ScanAzRestFailed'
            @($context.Restore.CleanupRefs | ForEach-Object { $_.kind }) | Should -Be @('private-dns-zone', 'private-endpoint')
            @($net.Puts | Where-Object { $_.Path -match '/privateDnsZoneGroups/' }).Count | Should -Be 0
        }

        It 'keeps the zone ref, writes no link and raises the error of the wrapper when the zone cannot be created' {
            $context = New-Context
            $net = New-FakeNetwork -Context $context -Subnet $script:PeSubnets
            $net.Settings.FailPut = '/privateDnsZones/[^/]+$'
            $failure = Get-Failure { Invoke-Fresh -Context $context -Net $net }
            $failure.FullyQualifiedErrorId | Should -Match 'ScanAzRestFailed'
            @($context.Restore.CleanupRefs | ForEach-Object { $_.kind }) | Should -Be @('private-dns-zone')
            @($net.Puts | Where-Object { $_.Path -match '/virtualNetworkLinks/' }).Count | Should -Be 0
        }

        It 'waits until the endpoint is Succeeded before it writes the zone group' {
            $context = New-Context
            $net = New-FakeNetwork -Context $context -Subnet $script:PeSubnets
            $net.Settings.PeStates = @('Updating', 'Updating', 'Succeeded')
            $run = Invoke-Fresh -Context $context -Net $net
            $run.Check.state | Should -BeExactly 'pass'
            $ready = @($net.Served | Where-Object { $_.State -ceq 'Succeeded' })
            $ready.Count | Should -BeGreaterThan 0
            $groupPut = @($net.Puts | Where-Object { $_.Path -match '/privateDnsZoneGroups/' })
            $groupPut.Count | Should -Be 1
            $groupPut[0].Index | Should -BeGreaterThan $ready[0].Index
        }

        It 'is unavailable(private-endpoint) and writes no zone group when the endpoint ends in the provisioning state Failed, and keeps its refs' {
            $context = New-Context
            $net = New-FakeNetwork -Context $context -Subnet $script:PeSubnets
            $net.Settings.PeStates = @('Failed')
            $run = Invoke-Fresh -Context $context -Net $net
            $run.Check.id | Should -BeExactly 'private-endpoint'
            $run.Check.state | Should -BeExactly 'unavailable'
            $run.Check.reason | Should -Not -BeNullOrEmpty
            @($net.Puts | Where-Object { $_.Path -match '/privateDnsZoneGroups/' }).Count | Should -Be 0
            @($context.Restore.CleanupRefs).Count | Should -Be 2
        }
    }

    Context 'under -WhatIf' {

        It 'makes no call at all, reads included, lists nothing and says whatif' {
            $context = New-Context
            $net = New-FakeNetwork -Context $context -Subnet $script:PeSubnets
            $check = New-DataRestorePrivateAccess -Context $context -TargetResourceId $script:SqlId -Kind 'sql-server' -WhatIf
            @(Get-DataRestoreCallLog -Mock $net.Mock).Count | Should -Be 0
            @($context.Restore.CleanupRefs).Count | Should -Be 0
            @($check).Count | Should -Be 1
            $check.id | Should -BeExactly 'private-endpoint'
            $check.state | Should -BeExactly 'whatif'
        }
    }
}

Describe 'New-DataRestoreFlexibleNetwork' {

    BeforeAll {
        $script:PgService = 'Microsoft.DBforPostgreSQL/flexibleServers'
        $script:MySqlService = 'Microsoft.DBforMySQL/flexibleServers'
        $script:PgSubnets = @(@{ Name = 'snet-forge-vm' }, @{ Name = 'snet-forge-pg'; Delegation = $script:PgService }, @{ Name = 'snet-forge-my'; Delegation = $script:MySqlService })

        function Invoke-Flex {
            param(
                [string]$Kind = 'postgres-server',
                [object[]]$Subnet = $script:PgSubnets,
                [hashtable[]]$Resource = @(),
                [object]$Option,
                [string]$Location = 'westus',
                [string]$Region = 'westus',
                [string]$RunId = $script:Run,
                [pscustomobject]$Context,
                [pscustomobject]$Net
            )

            if ($null -eq $Context) { $Context = New-Context -Region $Region -RunId $RunId }
            if ($null -eq $Net) { $Net = New-FakeNetwork -Context $Context -Subnet $Subnet -Resource $Resource -Location $Location -VnetId $Context.Twin.VnetId }
            $arguments = @{ Context = $Context; Kind = $Kind; Confirm = $false }
            if ($PSBoundParameters.ContainsKey('Option')) { $arguments['Options'] = $Option }
            $check = New-DataRestoreFlexibleNetwork @arguments
            [pscustomobject]@{ Context = $Context; Net = $Net; Check = $check }
        }

        function Get-ZonePut {
            param([Parameter(Mandatory)][pscustomobject]$Net)
            @($Net.Puts | Where-Object { $_.Path -match '/privateDnsZones/[^/]+$' })
        }
    }

    BeforeEach {
        Mock Start-Sleep -ModuleName DataServiceRestore.Common { }
    }

    Context 'what it refuses before any call' {

        It 'refuses the kind <Kind> with the typed DataRestoreKindUnsupported, and makes no call and lists nothing' -ForEach @(
            @{ Kind = 'sql-server' }, @{ Kind = 'cosmos-account' }, @{ Kind = 'aks-cluster' }, @{ Kind = 'Postgres-Server' }, @{ Kind = 'postgres-server ' }, @{ Kind = 'postgres' }
        ) {
            $context = New-Context
            $net = New-FakeNetwork -Context $context -Subnet $script:PgSubnets
            $failure = Get-Failure { New-DataRestoreFlexibleNetwork -Context $context -Kind $Kind -Confirm:$false }
            $failure | Should -Not -BeNullOrEmpty
            $failure.FullyQualifiedErrorId | Should -Match 'DataRestoreKindUnsupported'
            @(Get-DataRestoreCallLog -Mock $net.Mock).Count | Should -Be 0
            @($context.Restore.CleanupRefs).Count | Should -Be 0
        }

        # The typed error names no value of the caller.
        It 'does not quote the kind that it refuses in the message' {
            $context = New-Context
            $net = New-FakeNetwork -Context $context -Subnet $script:PgSubnets
            $failure = Get-Failure { New-DataRestoreFlexibleNetwork -Context $context -Kind 'redis-secret-kind-31' -Confirm:$false }
            $failure.FullyQualifiedErrorId | Should -Match 'DataRestoreKindUnsupported'
            $failure.Exception.Message | Should -Not -Match 'redis-secret-kind-31'
            @(Get-DataRestoreCallLog -Mock $net.Mock).Count | Should -Be 0
        }
    }

    Context 'the delegated subnet' {

        It 'takes the one subnet of the twin network that is delegated to the service of <Kind>' -ForEach @(
            @{ Kind = 'postgres-server'; Name = 'snet-forge-pg' }
            @{ Kind = 'mysql-server'; Name = 'snet-forge-my' }
        ) {
            $run = Invoke-Flex -Kind $Kind
            @($run.Check).Count | Should -Be 1
            $run.Check.id | Should -BeExactly 'target-vnet'
            $run.Check.state | Should -BeExactly 'pass'
            $run.Check.reason | Should -BeNullOrEmpty
            $run.Check.delegatedSubnetId | Should -BeExactly "$script:VnetId/subnets/$Name"
            { Assert-NoSecretInResult -Result $run.Check } | Should -Not -Throw
        }

        It 'is unavailable(target-vnet), and writes and lists nothing, when <Why>' -ForEach @(
            @{ Why = 'the twin network has no subnet'; Subnets = @(); Needle = 'Microsoft\.DBforPostgreSQL/flexibleServers' }
            @{ Why = 'no subnet is delegated'; Subnets = @(@{ Name = 'snet-a' }, @{ Name = 'snet-b' }); Needle = 'Microsoft\.DBforPostgreSQL/flexibleServers' }
            @{ Why = 'the only delegated subnet is delegated to MySQL'; Subnets = @(@{ Name = 'snet-my'; Delegation = 'Microsoft.DBforMySQL/flexibleServers' }); Needle = 'Microsoft\.DBforPostgreSQL/flexibleServers' }
            @{ Why = 'the only delegated subnet is delegated to another service'; Subnets = @(@{ Name = 'snet-web'; Delegation = 'Microsoft.Web/serverFarms' }); Needle = 'Microsoft\.DBforPostgreSQL/flexibleServers' }
            @{ Why = 'two subnets are delegated and none is named'; Subnets = @(@{ Name = 'snet-a'; Delegation = 'Microsoft.DBforPostgreSQL/flexibleServers' }, @{ Name = 'snet-b'; Delegation = 'Microsoft.DBforPostgreSQL/flexibleServers' }); Needle = 'delegatedSubnetId' }
        ) {
            $run = Invoke-Flex -Subnet $Subnets
            @($run.Check).Count | Should -Be 1
            $run.Check.id | Should -BeExactly 'target-vnet'
            $run.Check.state | Should -BeExactly 'unavailable'
            $run.Check.reason | Should -Match $Needle
            @($run.Net.Puts).Count | Should -Be 0
            @($run.Context.Restore.CleanupRefs).Count | Should -Be 0
        }

        It 'takes the subnet that options.delegatedSubnetId names, also among two delegated subnets, given as <Shape>' -ForEach @(
            @{ Shape = 'a hashtable' }, @{ Shape = 'an object' }
        ) {
            $subnets = @(@{ Name = 'snet-pg-a'; Delegation = $script:PgService }, @{ Name = 'snet-pg-b'; Delegation = $script:PgService })
            $named = "$script:VnetId/subnets/snet-pg-b"
            $option = $(if ($Shape -ceq 'a hashtable') { @{ delegatedSubnetId = $named } } else { [pscustomobject]@{ delegatedSubnetId = $named } })
            $run = Invoke-Flex -Subnet $subnets -Option $option
            $run.Check.state | Should -BeExactly 'pass'
            $run.Check.delegatedSubnetId | Should -BeExactly $named
        }

        It 'is unavailable(target-vnet), and writes nothing, when the subnet that options.delegatedSubnetId names does not qualify: <Why>' -ForEach @(
            @{ Why = 'it is a subnet of another network'; Named = 'other' }
            @{ Why = 'it is not delegated'; Named = 'plain' }
            @{ Why = 'it is delegated to the other service'; Named = 'mysql' }
            @{ Why = 'it does not exist in the twin network'; Named = 'missing' }
            @{ Why = 'it names the network and not a subnet'; Named = 'network' }
            @{ Why = 'it has a trailing space'; Named = 'space' }
        ) {
            $subnets = @(@{ Name = 'snet-pg'; Delegation = $script:PgService }, @{ Name = 'snet-plain' }, @{ Name = 'snet-my'; Delegation = $script:MySqlService })
            $named = switch ($Named) {
                'other' { "$script:OtherVnetId/subnets/snet-pg" }
                'plain' { "$script:VnetId/subnets/snet-plain" }
                'mysql' { "$script:VnetId/subnets/snet-my" }
                'missing' { "$script:VnetId/subnets/snet-nope" }
                'network' { $script:VnetId }
                'space' { "$script:VnetId/subnets/snet-pg " }
            }
            $run = Invoke-Flex -Subnet $subnets -Option @{ delegatedSubnetId = $named }
            $run.Check.id | Should -BeExactly 'target-vnet'
            $run.Check.state | Should -BeExactly 'unavailable'
            $run.Check.reason | Should -Not -BeNullOrEmpty
            @($run.Net.Puts).Count | Should -Be 0
            @($run.Context.Restore.CleanupRefs).Count | Should -Be 0
        }

        It 'is unavailable(target-vnet), and writes nothing, when the twin network lies in another region than the twin' {
            $run = Invoke-Flex -Location 'eastus' -Region 'westus'
            $run.Check.id | Should -BeExactly 'target-vnet'
            $run.Check.state | Should -BeExactly 'unavailable'
            $run.Check.reason | Should -Match 'region'
            @($run.Net.Puts).Count | Should -Be 0
        }
    }

    Context 'the private DNS zone' {

        It 'creates a tagged zone and its link when the twin group has none, and lists the zone before the call that creates it: <Kind>' -ForEach @(
            @{ Kind = 'postgres-server'; Suffix = 'postgres.database.azure.com'; Delegation = 'Microsoft.DBforPostgreSQL/flexibleServers' }
            @{ Kind = 'mysql-server'; Suffix = 'mysql.database.azure.com'; Delegation = 'Microsoft.DBforMySQL/flexibleServers' }
        ) {
            $run = Invoke-Flex -Kind $Kind -Subnet @(@{ Name = 'snet-flex'; Delegation = $Delegation })
            $puts = @($run.Net.Puts)
            $puts.Count | Should -Be 2
            $zoneName = ($puts[0].Path -split '/')[-1]
            $puts[0].Path | Should -BeExactly (Get-ZoneId -Name $zoneName)
            $zoneName | Should -MatchExactly ('^[a-z0-9]([a-z0-9-]*[a-z0-9])?(\.[a-z0-9]([a-z0-9-]*[a-z0-9])?)+\.' + [regex]::Escape($Suffix) + '$')
            $before = $zoneName.Substring(0, $zoneName.Length - $Suffix.Length - 1)
            @($before -split '\.').Count | Should -BeGreaterOrEqual 2 -Because 'a name with one label before the suffix could be the name of a server'
            $puts[1].Path | Should -MatchExactly ('^' + [regex]::Escape($puts[0].Path) + '/virtualNetworkLinks/[A-Za-z0-9][A-Za-z0-9._-]{0,79}$')
            $puts[0].Refs | Should -Contain ('private-dns-zone ' + (Get-ZoneId -Name $zoneName))
            $refs = @($run.Context.Restore.CleanupRefs)
            $refs.Count | Should -Be 1
            $refs[0].kind | Should -BeExactly 'private-dns-zone'
            $refs[0].resourceId | Should -BeExactly (Get-ZoneId -Name $zoneName)
            $refs[0].createdByRunId | Should -BeExactly $script:Run
            foreach ($put in $puts) {
                (Test-ForgeRunTag -RunTag $put.Body['tags'] -RunId $script:Run) | Should -BeTrue -Because "the tags of $($put.Path)"
                $put.Body['location'] | Should -BeExactly 'global'
            }
            $puts[1].Body['properties']['virtualNetwork']['id'] | Should -BeExactly $script:VnetId
            $puts[1].Body['properties']['registrationEnabled'] | Should -BeFalse
            $run.Check.state | Should -BeExactly 'pass'
            $run.Check.privateDnsZoneId | Should -BeExactly (Get-ZoneId -Name $zoneName)
        }

        It 'creates nothing but the zone and its link: no subnet, no endpoint, no delete, and no write outside the twin group' {
            $run = Invoke-Flex
            $calls = @(Get-DataRestoreCallLog -Mock $run.Net.Mock)
            @($calls | Where-Object { $_.Method -cnotin @('GET', 'PUT') }).Count | Should -Be 0
            foreach ($put in @($run.Net.Puts)) { $put.Path | Should -Match '/privateDnsZones/' }
            @($run.Net.Puts | Where-Object { $_.Path -match '/subnets/|/privateEndpoints/|/virtualNetworks/[^/]+$' }).Count | Should -Be 0
            { Assert-OnlyTwinWrites -Mock $run.Net.Mock -Context $run.Context } | Should -Not -Throw
            @($run.Net.Mock.Violations).Count | Should -Be 0
        }

        It 'names the zone the same way for the same run, and differently for another run' {
            $first = @(Get-ZonePut -Net (Invoke-Flex).Net)
            $second = @(Get-ZonePut -Net (Invoke-Flex).Net)
            $first.Count | Should -Be 1
            $second[0].Path | Should -BeExactly $first[0].Path
            $other = Invoke-Flex -RunId 'dr-20261108-ffffffff'
            $otherPut = @(Get-ZonePut -Net $other.Net)
            $otherPut.Count | Should -Be 1
            ($otherPut[0].Path -split '/')[-1] | Should -Not -BeExactly (($first[0].Path -split '/')[-1])
        }

        It 'reuses a zone of the twin group that is linked to the twin network and ends with the suffix of the service: no write, no ref' {
            $name = 'zone-a.private.postgres.database.azure.com'
            $run = Invoke-Flex -Resource @((New-ZoneDoc -Name $name -Tag @{ owner = 'twin-builder' }), (New-LinkDoc -ZoneName $name -VnetId $script:VnetId))
            @($run.Net.Puts).Count | Should -Be 0
            $run.Check.state | Should -BeExactly 'pass'
            $run.Check.privateDnsZoneId | Should -BeExactly (Get-ZoneId -Name $name)
            @($run.Context.Restore.CleanupRefs).Count | Should -Be 0
        }

        It 'takes the first of several linked zones in ordinal order of the name' {
            $names = @('zone-b.private.postgres.database.azure.com', 'zone-a.private.postgres.database.azure.com', 'zone-c.private.postgres.database.azure.com')
            $seed = @()
            foreach ($name in $names) { $seed += New-ZoneDoc -Name $name; $seed += New-LinkDoc -ZoneName $name -VnetId $script:VnetId }
            $run = Invoke-Flex -Resource $seed
            $run.Check.privateDnsZoneId | Should -BeExactly (Get-ZoneId -Name 'zone-a.private.postgres.database.azure.com')
            @($run.Net.Puts).Count | Should -Be 0
        }

        It 'does not reuse <Why>, and creates a zone of its own and lists it' -ForEach @(
            @{ Why = 'a zone that is linked to another network only'; Name = 'zone-a.private.postgres.database.azure.com'; Linked = 'other' }
            @{ Why = 'a zone that has no link'; Name = 'zone-a.private.postgres.database.azure.com'; Linked = 'none' }
            @{ Why = 'a zone of the other service'; Name = 'zone-a.private.mysql.database.azure.com'; Linked = 'twin' }
            @{ Why = 'a zone whose name only ends like the suffix'; Name = 'evilpostgres.database.azure.com'; Linked = 'twin' }
        ) {
            $seed = @(New-ZoneDoc -Name $Name)
            if ($Linked -ceq 'other') { $seed += New-LinkDoc -ZoneName $Name -VnetId $script:OtherVnetId }
            if ($Linked -ceq 'twin') { $seed += New-LinkDoc -ZoneName $Name -VnetId $script:VnetId }
            $run = Invoke-Flex -Resource $seed
            $zonePut = @(Get-ZonePut -Net $run.Net)
            $zonePut.Count | Should -Be 1
            $zonePut[0].Path | Should -Not -BeExactly (Get-ZoneId -Name $Name)
            $run.Check.state | Should -BeExactly 'pass'
            $run.Check.privateDnsZoneId | Should -BeExactly $zonePut[0].Path
            @($run.Context.Restore.CleanupRefs).Count | Should -Be 1
        }

        It 'adopts the zone that provenance proves this run created, for a context that has no refs yet: no write, one ref' {
            $created = Invoke-Flex
            $zoneName = (@(Get-ZonePut -Net $created.Net)[0].Path -split '/')[-1]
            $tag = Get-ForgeRunTag -RunId $script:Run -TtlMinutes 480
            $again = Invoke-Flex -Resource @((New-ZoneDoc -Name $zoneName -Tag $tag), (New-LinkDoc -ZoneName $zoneName -VnetId $script:VnetId -Tag $tag))
            @($again.Net.Puts).Count | Should -Be 0
            $again.Check.privateDnsZoneId | Should -BeExactly (Get-ZoneId -Name $zoneName)
            $refs = @($again.Context.Restore.CleanupRefs)
            $refs.Count | Should -Be 1
            $refs[0].kind | Should -BeExactly 'private-dns-zone'
            $refs[0].resourceId | Should -BeExactly (Get-ZoneId -Name $zoneName)
        }

        It 'writes nothing the second time with the same context and keeps the one ref' {
            $run = Invoke-Flex
            $writes = @($run.Net.Puts).Count
            $second = Invoke-Flex -Context $run.Context -Net $run.Net
            @($run.Net.Puts).Count | Should -Be $writes
            $second.Check.state | Should -BeExactly 'pass'
            $second.Check.privateDnsZoneId | Should -BeExactly $run.Check.privateDnsZoneId
            @($run.Context.Restore.CleanupRefs).Count | Should -Be 1
        }

        It 'keeps the ref, writes no link and raises the error of the wrapper when the zone cannot be created' {
            $context = New-Context
            $net = New-FakeNetwork -Context $context -Subnet $script:PgSubnets
            $net.Settings.FailPut = '/privateDnsZones/[^/]+$'
            $failure = Get-Failure { Invoke-Flex -Context $context -Net $net }
            $failure | Should -Not -BeNullOrEmpty
            $failure.FullyQualifiedErrorId | Should -Match 'ScanAzRestFailed'
            @($context.Restore.CleanupRefs | ForEach-Object { $_.kind }) | Should -Be @('private-dns-zone')
            @($net.Puts | Where-Object { $_.Path -match '/virtualNetworkLinks/' }).Count | Should -Be 0
        }

        It 'sends every call with the api-version of its service' {
            $run = Invoke-Flex
            foreach ($call in @(Get-DataRestoreCallLog -Mock $run.Net.Mock)) {
                $path = Get-LocalPath -Call $call
                if ($path -match '/providers/Microsoft\.Resources/tags/') { $expected = '2021-04-01' }
                elseif ($path -match '/privateDnsZones(/|$)') { $expected = Get-DataRestoreApiVersion -Service 'private-dns' }
                else { $expected = Get-DataRestoreApiVersion -Service 'private-access' }
                $call.ApiVersion | Should -BeExactly $expected -Because "$($call.Method) $path"
            }
        }
    }

    Context 'under -WhatIf' {

        It 'makes no call at all, reads included, lists nothing and says whatif' {
            $context = New-Context
            $net = New-FakeNetwork -Context $context -Subnet $script:PgSubnets
            $check = New-DataRestoreFlexibleNetwork -Context $context -Kind 'postgres-server' -WhatIf
            @(Get-DataRestoreCallLog -Mock $net.Mock).Count | Should -Be 0
            @($context.Restore.CleanupRefs).Count | Should -Be 0
            @($check).Count | Should -Be 1
            $check.id | Should -BeExactly 'target-vnet'
            $check.state | Should -BeExactly 'whatif'
        }
    }
}

Describe 'Test-RestoredResourcePrivate' {

    BeforeAll {
        function New-PrivateFake {
            [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'A test helper that builds in-memory data.')]
            param([object[]]$FirewallRule = @(), [object[]]$VnetRule = @(), [hashtable]$Endpoint = @{}, [bool]$RulesDenied = $false)

            $denied = Get-DataRestoreMockFailure -Status 403 -Code 'AuthorizationFailed'
            $notFound = Get-DataRestoreMockFailure -Status 404 -Code 'ResourceNotFound'
            $rules = @{ firewall = @($FirewallRule); vnet = @($VnetRule); denied = $RulesDenied }
            $endpoints = $Endpoint
            $reply = {
                param($Call)
                $path = ([string]$Call.Path) -replace '^https://management\.azure\.com(?=/)', ''
                $key = $path.ToLowerInvariant()
                if ($Call.Method -cne 'GET') { return $denied }
                if ($key.EndsWith('/firewallrules') -or $key.EndsWith('/virtualnetworkrules')) {
                    if ($rules.denied) { return $denied }
                    if ($key.EndsWith('/firewallrules')) { return @{ value = $rules.firewall } }
                    return @{ value = $rules.vnet }
                }
                if ($endpoints.ContainsKey($key)) {
                    $subnet = [string]$endpoints[$key]
                    if ($subnet -ceq 'DENIED') { return $denied }
                    return @{ id = $path; name = ($path -split '/')[-1]; properties = @{ subnet = @{ id = $subnet } } }
                }
                return $notFound
            }.GetNewClosure()
            New-DataRestoreMock -Route @(@{ Pattern = '.'; Reply = $reply })
        }

        function New-Connection {
            [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'A test helper that builds in-memory data.')]
            param([string]$Owner, [string]$Pe, [string]$Status)
            $name = ($Pe -split '/')[-1]
            @{ id = "$Owner/privateEndpointConnections/$name"; name = $name; properties = @{ privateEndpoint = @{ id = $Pe }; privateLinkServiceConnectionState = @{ status = $Status; description = 'approved by the test' } } }
        }

        # The positive document of a kind and, for a case, the one change that makes it not private (a case is one violation, never two).
        function Get-PrivateCase {
            param([Parameter(Mandatory)][string]$Kind, [Parameter(Mandatory)][string]$Case)

            $twinSubnet = "$script:VnetId/subnets/snet-forge-pe"
            $flexSubnet = "$script:VnetId/subnets/snet-forge-flex"
            $otherSubnet = "$script:OtherVnetId/subnets/snet-pe"
            $group = "/subscriptions/$script:Sub/resourceGroups/$script:TwinRg/providers"
            $peOne = "$group/Microsoft.Network/privateEndpoints/pep-one"
            $peTwo = "$group/Microsoft.Network/privateEndpoints/pep-two"
            $endpoint = @{}
            $endpoint[$peOne.ToLowerInvariant()] = $twinSubnet
            $setup = @{ Doc = $null; FirewallRule = @(); VnetRule = @(); Endpoint = $endpoint; RulesDenied = $false }
            switch -CaseSensitive ($Kind) {
                'sql-server' {
                    $id = "$group/Microsoft.Sql/servers/sql-0a1b2c3d4e"
                    $setup.Doc = @{ id = $id; name = 'sql-0a1b2c3d4e'; type = 'Microsoft.Sql/servers'; location = 'westus'; properties = @{ publicNetworkAccess = 'Disabled'; privateEndpointConnections = @(New-Connection -Owner $id -Pe $peOne -Status 'Approved') } }
                }
                'cosmos-account' {
                    $id = "$group/Microsoft.DocumentDB/databaseAccounts/cosmos-0a1b2c3d4e"
                    $setup.Doc = @{ id = $id; name = 'cosmos-0a1b2c3d4e'; type = 'Microsoft.DocumentDB/databaseAccounts'; location = 'westus'; properties = @{ publicNetworkAccess = 'Disabled'; ipRules = @(); virtualNetworkRules = @(); isVirtualNetworkFilterEnabled = $false; privateEndpointConnections = @(New-Connection -Owner $id -Pe $peOne -Status 'Approved') } }
                }
                'postgres-server' {
                    $setup.Doc = @{ id = "$group/Microsoft.DBforPostgreSQL/flexibleServers/psql-0a1b2c3d4e"; name = 'psql-0a1b2c3d4e'; type = 'Microsoft.DBforPostgreSQL/flexibleServers'; location = 'westus'; properties = @{ network = @{ publicNetworkAccess = 'Disabled'; delegatedSubnetResourceId = $flexSubnet; privateDnsZoneArmResourceId = (Get-ZoneId -Name 'zone-a.private.postgres.database.azure.com') } } }
                }
                'mysql-server' {
                    $setup.Doc = @{ id = "$group/Microsoft.DBforMySQL/flexibleServers/mysql-0a1b2c3d4e"; name = 'mysql-0a1b2c3d4e'; type = 'Microsoft.DBforMySQL/flexibleServers'; location = 'westus'; properties = @{ network = @{ publicNetworkAccess = 'Disabled'; delegatedSubnetResourceId = $flexSubnet; privateDnsZoneResourceId = (Get-ZoneId -Name 'zone-a.private.mysql.database.azure.com') } } }
                }
                'aks-cluster' {
                    $setup.Doc = @{ id = "$group/Microsoft.ContainerService/managedClusters/aks-0a1b2c3d4e"; name = 'aks-0a1b2c3d4e'; type = 'Microsoft.ContainerService/managedClusters'; location = 'westus'; properties = @{ apiServerAccessProfile = @{ enablePrivateCluster = $true } } }
                }
            }
            $properties = $setup.Doc['properties']
            $isFlex = $Kind -cin @('postgres-server', 'mysql-server')
            switch -CaseSensitive ($Case) {
                'private' { }
                'public-access-not-disabled' { if ($isFlex) { $properties['network']['publicNetworkAccess'] = 'Enabled' } else { $properties['publicNetworkAccess'] = 'Enabled' } }
                'public-access-missing' { if ($isFlex) { $properties['network'].Remove('publicNetworkAccess') } else { $properties.Remove('publicNetworkAccess') } }
                'ip-rule' { if ($Kind -ceq 'sql-server') { $setup.FirewallRule = @(@{ name = 'rule1'; properties = @{ startIpAddress = '203.0.113.10'; endIpAddress = '203.0.113.10' } }) } else { $properties['ipRules'] = @(@{ ipAddressOrRange = '203.0.113.10' }) } }
                'zero-rule' { if ($Kind -ceq 'sql-server') { $setup.FirewallRule = @(@{ name = 'AllowAllWindowsAzureIps'; properties = @{ startIpAddress = '0.0.0.0'; endIpAddress = '0.0.0.0' } }) } else { $properties['ipRules'] = @(@{ ipAddressOrRange = '0.0.0.0' }) } }
                'network-rule' { if ($Kind -ceq 'sql-server') { $setup.VnetRule = @(@{ name = 'rule1'; properties = @{ virtualNetworkSubnetId = "$script:OtherVnetId/subnets/snet-app" } }) } else { $properties['virtualNetworkRules'] = @(@{ id = "$script:OtherVnetId/subnets/snet-app"; ignoreMissingVNetServiceEndpoint = $false }) } }
                'rules-denied' { $setup.RulesDenied = $true }
                'no-connection' { $properties['privateEndpointConnections'] = @() }
                'connections-missing' { $properties.Remove('privateEndpointConnections') }
                'pending' { $properties['privateEndpointConnections'][0]['properties']['privateLinkServiceConnectionState']['status'] = 'Pending' }
                'rejected' { $properties['privateEndpointConnections'][0]['properties']['privateLinkServiceConnectionState']['status'] = 'Rejected' }
                'disconnected' { $properties['privateEndpointConnections'][0]['properties']['privateLinkServiceConnectionState']['status'] = 'Disconnected' }
                'pe-other-vnet' { $endpoint[$peOne.ToLowerInvariant()] = $otherSubnet }
                'pe-denied' { $endpoint[$peOne.ToLowerInvariant()] = 'DENIED' }
                'pe-missing' { $endpoint.Remove($peOne.ToLowerInvariant()) }
                'pe-prefix' { $endpoint[$peOne.ToLowerInvariant()] = "$script:VnetId-evil/subnets/snet-pe" }
                'one-outside' {
                    $properties['privateEndpointConnections'] = @($properties['privateEndpointConnections'][0], (New-Connection -Owner $setup.Doc['id'] -Pe $peTwo -Status 'Approved'))
                    $endpoint[$peTwo.ToLowerInvariant()] = $otherSubnet
                }
                'pending-outside' {
                    $properties['privateEndpointConnections'] = @($properties['privateEndpointConnections'][0], (New-Connection -Owner $setup.Doc['id'] -Pe $peTwo -Status 'Pending'))
                    $endpoint[$peTwo.ToLowerInvariant()] = $otherSubnet
                }
                'no-delegated-subnet' { $properties['network'].Remove('delegatedSubnetResourceId') }
                'network-missing' { $properties.Remove('network') }
                'subnet-other-vnet' { $properties['network']['delegatedSubnetResourceId'] = "$script:OtherVnetId/subnets/snet-flex" }
                'subnet-prefix' { $properties['network']['delegatedSubnetResourceId'] = "$script:VnetId-evil/subnets/snet-flex" }
                'api-server-public' { $properties['apiServerAccessProfile']['enablePrivateCluster'] = $false }
                'profile-missing' { $properties.Remove('apiServerAccessProfile') }
                'string-true' { $properties['apiServerAccessProfile']['enablePrivateCluster'] = 'true' }
                'flag-missing' { $properties['apiServerAccessProfile'].Remove('enablePrivateCluster') }
            }
            $setup
        }

        function Invoke-PrivateCase {
            param([Parameter(Mandatory)][string]$Kind, [Parameter(Mandatory)][string]$Case, [string]$Shape = 'hashtable')
            $parts = Get-PrivateCase -Kind $Kind -Case $Case
            $mock = New-PrivateFake -FirewallRule $parts.FirewallRule -VnetRule $parts.VnetRule -Endpoint $parts.Endpoint -RulesDenied $parts.RulesDenied
            $doc = $(if ($Shape -ceq 'object') { ConvertFrom-Json -InputObject (ConvertTo-Json -InputObject $parts.Doc -Depth 12) } else { $parts.Doc })
            $verdict = Test-RestoredResourcePrivate -Resource $doc -Kind $Kind -Context (New-Context)
            [pscustomobject]@{ Verdict = $verdict; Mock = $mock }
        }
    }

    It 'says private for the positive document of <Kind>, given as <Shape>, and reads only what it needs' -ForEach @(
        @{ Kind = 'sql-server'; Shape = 'hashtable' }, @{ Kind = 'sql-server'; Shape = 'object' }
        @{ Kind = 'cosmos-account'; Shape = 'hashtable' }, @{ Kind = 'cosmos-account'; Shape = 'object' }
        @{ Kind = 'postgres-server'; Shape = 'hashtable' }, @{ Kind = 'postgres-server'; Shape = 'object' }
        @{ Kind = 'mysql-server'; Shape = 'hashtable' }, @{ Kind = 'mysql-server'; Shape = 'object' }
        @{ Kind = 'aks-cluster'; Shape = 'hashtable' }, @{ Kind = 'aks-cluster'; Shape = 'object' }
    ) {
        $run = Invoke-PrivateCase -Kind $Kind -Case 'private' -Shape $Shape
        @($run.Verdict).Count | Should -Be 1
        $run.Verdict.private | Should -BeOfType [bool]
        $run.Verdict.private | Should -BeTrue
        $run.Verdict.reason | Should -BeNullOrEmpty
        @($run.Mock.Violations).Count | Should -Be 0
        @(Get-DataRestoreCallLog -Mock $run.Mock | Where-Object { $_.Method -cne 'GET' }).Count | Should -Be 0
        $expectedCalls = switch ($Kind) { 'sql-server' { 3 } 'cosmos-account' { 1 } default { 0 } }
        @(Get-DataRestoreCallLog -Mock $run.Mock).Count | Should -Be $expectedCalls
    }

    It 'says not private for <Kind> when <Case>, with the reason <Reason>' -ForEach @(
        @{ Kind = 'sql-server'; Case = 'public-access-not-disabled'; Reason = 'public-access-not-disabled' }
        @{ Kind = 'sql-server'; Case = 'public-access-missing'; Reason = 'public-access-not-disabled' }
        @{ Kind = 'sql-server'; Case = 'ip-rule'; Reason = 'ip-rule-present' }
        @{ Kind = 'sql-server'; Case = 'zero-rule'; Reason = 'ip-rule-present' }
        @{ Kind = 'sql-server'; Case = 'network-rule'; Reason = 'network-rule-present' }
        @{ Kind = 'sql-server'; Case = 'rules-denied'; Reason = 'unverifiable' }
        @{ Kind = 'sql-server'; Case = 'no-connection'; Reason = 'no-approved-private-endpoint' }
        @{ Kind = 'sql-server'; Case = 'connections-missing'; Reason = 'no-approved-private-endpoint' }
        @{ Kind = 'sql-server'; Case = 'pending'; Reason = 'no-approved-private-endpoint' }
        @{ Kind = 'sql-server'; Case = 'rejected'; Reason = 'no-approved-private-endpoint' }
        @{ Kind = 'sql-server'; Case = 'disconnected'; Reason = 'no-approved-private-endpoint' }
        @{ Kind = 'sql-server'; Case = 'pe-other-vnet'; Reason = 'private-endpoint-outside-twin' }
        @{ Kind = 'sql-server'; Case = 'pe-prefix'; Reason = 'private-endpoint-outside-twin' }
        @{ Kind = 'sql-server'; Case = 'one-outside'; Reason = 'private-endpoint-outside-twin' }
        @{ Kind = 'sql-server'; Case = 'pe-denied'; Reason = 'unverifiable' }
        @{ Kind = 'sql-server'; Case = 'pe-missing'; Reason = 'unverifiable' }
        @{ Kind = 'cosmos-account'; Case = 'public-access-not-disabled'; Reason = 'public-access-not-disabled' }
        @{ Kind = 'cosmos-account'; Case = 'public-access-missing'; Reason = 'public-access-not-disabled' }
        @{ Kind = 'cosmos-account'; Case = 'ip-rule'; Reason = 'ip-rule-present' }
        @{ Kind = 'cosmos-account'; Case = 'zero-rule'; Reason = 'ip-rule-present' }
        @{ Kind = 'cosmos-account'; Case = 'network-rule'; Reason = 'network-rule-present' }
        @{ Kind = 'cosmos-account'; Case = 'no-connection'; Reason = 'no-approved-private-endpoint' }
        @{ Kind = 'cosmos-account'; Case = 'connections-missing'; Reason = 'no-approved-private-endpoint' }
        @{ Kind = 'cosmos-account'; Case = 'pending'; Reason = 'no-approved-private-endpoint' }
        @{ Kind = 'cosmos-account'; Case = 'pe-other-vnet'; Reason = 'private-endpoint-outside-twin' }
        @{ Kind = 'cosmos-account'; Case = 'one-outside'; Reason = 'private-endpoint-outside-twin' }
        @{ Kind = 'cosmos-account'; Case = 'pe-denied'; Reason = 'unverifiable' }
        @{ Kind = 'postgres-server'; Case = 'public-access-not-disabled'; Reason = 'public-access-not-disabled' }
        @{ Kind = 'postgres-server'; Case = 'public-access-missing'; Reason = 'public-access-not-disabled' }
        @{ Kind = 'postgres-server'; Case = 'no-delegated-subnet'; Reason = 'not-vnet-integrated' }
        @{ Kind = 'postgres-server'; Case = 'network-missing'; Reason = 'not-vnet-integrated' }
        @{ Kind = 'postgres-server'; Case = 'subnet-other-vnet'; Reason = 'subnet-outside-twin' }
        @{ Kind = 'postgres-server'; Case = 'subnet-prefix'; Reason = 'subnet-outside-twin' }
        @{ Kind = 'mysql-server'; Case = 'public-access-not-disabled'; Reason = 'public-access-not-disabled' }
        @{ Kind = 'mysql-server'; Case = 'public-access-missing'; Reason = 'public-access-not-disabled' }
        @{ Kind = 'mysql-server'; Case = 'no-delegated-subnet'; Reason = 'not-vnet-integrated' }
        @{ Kind = 'mysql-server'; Case = 'network-missing'; Reason = 'not-vnet-integrated' }
        @{ Kind = 'mysql-server'; Case = 'subnet-other-vnet'; Reason = 'subnet-outside-twin' }
        @{ Kind = 'mysql-server'; Case = 'subnet-prefix'; Reason = 'subnet-outside-twin' }
        @{ Kind = 'aks-cluster'; Case = 'api-server-public'; Reason = 'api-server-public' }
        @{ Kind = 'aks-cluster'; Case = 'profile-missing'; Reason = 'api-server-public' }
        @{ Kind = 'aks-cluster'; Case = 'flag-missing'; Reason = 'api-server-public' }
        @{ Kind = 'aks-cluster'; Case = 'string-true'; Reason = 'api-server-public' }
    ) {
        $run = Invoke-PrivateCase -Kind $Kind -Case $Case
        @($run.Verdict).Count | Should -Be 1
        $run.Verdict.private | Should -BeOfType [bool]
        $run.Verdict.private | Should -BeFalse
        $run.Verdict.reason | Should -BeExactly $Reason
        @(Get-DataRestoreCallLog -Mock $run.Mock | Where-Object { $_.Method -cne 'GET' }).Count | Should -Be 0
    }

    It 'ignores a connection that is pending next to an approved one in the twin network: only an approved connection can reach the resource' -ForEach @(
        @{ Kind = 'sql-server' }, @{ Kind = 'cosmos-account' }
    ) {
        $run = Invoke-PrivateCase -Kind $Kind -Case 'pending-outside'
        $run.Verdict.private | Should -BeTrue
    }

    It 'reads the rules of a SQL server and its endpoint, each with the api-version of its service, and nothing else' {
        $run = Invoke-PrivateCase -Kind 'sql-server' -Case 'private'
        $calls = @(Get-DataRestoreCallLog -Mock $run.Mock)
        $rules = @($calls | Where-Object { $_.Path -match '/(firewallRules|virtualNetworkRules)$' })
        $rules.Count | Should -Be 2
        foreach ($call in $rules) { $call.ApiVersion | Should -BeExactly (Get-DataRestoreApiVersion -Service 'azure-sql-restore') }
        $endpoints = @($calls | Where-Object { $_.Path -match '/privateEndpoints/' })
        $endpoints.Count | Should -Be 1
        $endpoints[0].ApiVersion | Should -BeExactly (Get-DataRestoreApiVersion -Service 'private-access')
        @($rules | ForEach-Object { $_.Path -match '^/subscriptions/' } | Where-Object { -not $_ }).Count | Should -Be 0
    }

    It 'says not private, and does not throw, for a document it cannot read: <Why>' -ForEach @(
        @{ Why = 'nothing'; Shape = 'nothing' }
        @{ Why = 'an empty list'; Shape = 'empty list' }
        @{ Why = 'a text'; Shape = 'text' }
        @{ Why = 'a number'; Shape = 'number' }
        @{ Why = 'an empty hashtable'; Shape = 'empty hashtable' }
        @{ Why = 'an empty object'; Shape = 'empty object' }
        @{ Why = 'a list of two good documents'; Shape = 'list' }
    ) {
        foreach ($kind in @('sql-server', 'cosmos-account', 'postgres-server', 'mysql-server', 'aks-cluster')) {
            $good = (Get-PrivateCase -Kind $kind -Case 'private').Doc
            $document = switch ($Shape) {
                'nothing' { $null }
                'empty list' { , @() }
                'text' { 'private' }
                'number' { 42 }
                'empty hashtable' { @{} }
                'empty object' { [pscustomobject]@{} }
                'list' { , @($good, $good) }
            }
            $mock = New-PrivateFake
            $verdict = $null
            $failure = $null
            try { $verdict = Test-RestoredResourcePrivate -Resource $document -Kind $kind -Context (New-Context) }
            catch { $failure = $_ }
            $failure | Should -BeNullOrEmpty -Because "$kind with $Why"
            @($verdict).Count | Should -Be 1
            $verdict.private | Should -BeFalse -Because "$kind with $Why"
            $verdict.reason | Should -MatchExactly '^[a-z0-9][a-z0-9-]{0,63}$'
            @(Get-DataRestoreCallLog -Mock $mock | Where-Object { $_.Method -cne 'GET' }).Count | Should -Be 0
        }
    }

    It 'refuses the kind <Kind> with the typed DataRestoreKindUnsupported and makes no call' -ForEach @(
        @{ Kind = 'sql-database' }, @{ Kind = 'sql-vm-database' }, @{ Kind = 'unknown' }, @{ Kind = 'SQL-SERVER' }, @{ Kind = 'sql-server ' }
    ) {
        $mock = New-PrivateFake
        $failure = Get-Failure { Test-RestoredResourcePrivate -Resource (Get-PrivateCase -Kind 'sql-server' -Case 'private').Doc -Kind $Kind -Context (New-Context) }
        $failure | Should -Not -BeNullOrEmpty
        $failure.FullyQualifiedErrorId | Should -Match 'DataRestoreKindUnsupported'
        @(Get-DataRestoreCallLog -Mock $mock).Count | Should -Be 0
    }

    It 'answers the same for the same document: it keeps no state between calls' {
        $first = Invoke-PrivateCase -Kind 'sql-server' -Case 'private'
        $second = Invoke-PrivateCase -Kind 'sql-server' -Case 'ip-rule'
        $third = Invoke-PrivateCase -Kind 'sql-server' -Case 'private'
        $first.Verdict.private | Should -BeTrue
        $second.Verdict.private | Should -BeFalse
        $third.Verdict.private | Should -BeTrue
    }
}
