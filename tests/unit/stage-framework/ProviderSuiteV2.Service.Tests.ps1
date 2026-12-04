#Requires -Version 7.4
#Requires -Modules Pester

# The generic restore-provider suite v2.4, part 5: what the service adds to what a provider made. The providers of the data-service-restore group showed that the fake stores what a PUT sent and stamps ONE state
# member on it, while the real services answer a database that reads Online, a private endpoint that reads Succeeded, a flexible server whose public network access reads Disabled, a cluster with a node resource
# group and an identity, an extension with its own identity, a role assignment with its scope, a server that lists an Approved connection to the private endpoint that names it, and a scope that lists the role
# assignments below it. Six opt-in members of `model` say so: provisioningStates (a stamp for each kind of resource), serviceDefaults (a member that the service adds where the PUT did not send it), echo (the
# top-level members of the PUT that a read shows, and the principals that the service assigns), parentEntries (the entry that a child adds to the parent that it names) and listCollections (the listing of an
# extension collection from the stored children). What this file guards: how the fake applies each member (every call goes through the real Invoke-ScanAzRest), how a fixture is read (what is a problem and
# where) and how the fake of a scenario is built from it. A fixture that declares none of them is read, run and judged as it always was. Nothing is written outside $TestDrive and az is never reached.

Describe 'the service members of the suite v2.4' {

    BeforeAll {
        $script:RepoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..' '..' '..')).Path
        $script:SuiteDir = Join-Path $script:RepoRoot 'tests' 'stage-framework' 'provider-suite'
        $script:LibDir = Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'lib'
        . (Join-Path $script:SuiteDir 'FakeArm.ps1')
        . (Join-Path $script:SuiteDir 'SuiteSupport.ps1')
        # CI runs every file of tests/unit in one Pester process: what this file changes in the process is given back in AfterAll (the lib modules that other files loaded stay).
        $script:ExitCodeBefore = Get-FakeArmExitCode
        $script:LibStateBefore = Get-FakeArmLibState
        $script:AzFunctionBefore = Get-Command -Name az -CommandType Function -ErrorAction SilentlyContinue | Select-Object -First 1 -ExpandProperty Definition
        function global:az { throw 'az was called by a test that must never call it' }
        Import-Module (Join-Path $script:LibDir 'ScanEngine.Common.psm1') -ErrorAction Stop
        $script:Sub = '/subscriptions/00000000-0000-0000-0000-000000000003'
        $script:Group = "$script:Sub/resourceGroups/rg-twin"
        $script:Api = 'api-version=2026-01-01'
        $script:Server = "$script:Group/providers/Microsoft.Sql/servers/srv1"
        $script:Db = "$script:Server/databases/db1"
        $script:Pe = "$script:Group/providers/Microsoft.Network/privateEndpoints/pe1"
        $script:Cluster = "$script:Group/providers/Microsoft.ContainerService/managedClusters/aks-1"
        $script:Principal = '33333333-3333-3333-3333-333333333333'
        $script:IdentityId = "$script:Group/providers/Microsoft.ManagedIdentity/userAssignedIdentities/uai-1"
        $script:IdentityId2 = "$script:Group/providers/Microsoft.ManagedIdentity/userAssignedIdentities/uai-2"
        $script:IdentityId3 = "$script:Group/providers/Microsoft.ManagedIdentity/userAssignedIdentities/uai-3"
        $script:Server2 = "$script:Group/providers/Microsoft.Sql/servers/srv2"
        $script:PeParent = 'properties.privateLinkServiceConnections[].properties.privateLinkServiceId'
        $script:PeEntry = [ordered]@{ id = '{parent}/privateEndpointConnections/{name}-conn'; properties = [ordered]@{ privateEndpoint = [ordered]@{ id = '{id}' }; privateLinkServiceConnectionState = [ordered]@{ status = 'Approved' } } }

        # The body of the PUT of a private endpoint that names its targets in properties.privateLinkServiceConnections[].properties.privateLinkServiceId.
        function New-PeBody {
            [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
            param([Parameter(Mandatory)][string[]]$Target)
            $connections = @($Target | ForEach-Object { @{ name = 'c'; properties = @{ privateLinkServiceId = $_; groupIds = @('sqlServer') } } })
            @{ location = 'westus'; properties = @{ privateLinkServiceConnections = $connections } }
        }

        function Invoke-Rest {
            param([Parameter(Mandatory)][string]$Method, [Parameter(Mandatory)][string]$Path, [object]$Body)
            if ($PSBoundParameters.ContainsKey('Body')) { Invoke-ScanAzRest -Context $script:Ctx -Uri "${Path}?$script:Api" -Method $Method -Body $Body }
            else { Invoke-ScanAzRest -Context $script:Ctx -Uri "${Path}?$script:Api" -Method $Method }
        }
        function Get-Failure {
            param([Parameter(Mandatory)][scriptblock]$Script)
            try { & $Script; $null } catch { $_ }
        }
        function New-FixtureDir {
            [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
            param([Parameter(Mandatory)][string]$Scenario)
            $dir = Join-Path $TestDrive ('fx-{0}' -f [guid]::NewGuid().ToString('N'))
            $null = New-Item -ItemType Directory -Path (Join-Path $dir 'responses') -Force
            [System.IO.File]::WriteAllText((Join-Path $dir 'scenario.json'), $Scenario)
            [System.IO.File]::WriteAllText((Join-Path $dir 'faults.json'), '{}')
            [System.IO.File]::WriteAllText((Join-Path $dir 'responses' 'a.json'), '[]')
            $dir
        }
        function Get-Model {
            param([Parameter(Mandatory)][string]$Model)
            Read-SuiteModel -ScenarioText ('{ "provider": { "kind": "native" }, "model": ' + $Model + ' }')
        }
        # The fake of a scenario whose model is the given text, built the way the container builds it: the fixture is read (a problem is an error here), then New-SuiteArm.
        function New-ServiceArm {
            [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
            param([Parameter(Mandatory)][string]$Model)
            $scenario = '{ "provider": { "kind": "native" }, "context": { "runId": "dr-20261116-0a1b2c3d", "subscriptionId": "00000000-0000-0000-0000-000000000003", "region": "westus", "sourceCellRg": "rg-s", "twinRg": "rg-twin" }, "model": ' + $Model + ', "scenarios": [ { "name": "completed", "kind": "completed" } ] }'
            $fixture = Import-SuiteFixture -FixtureDir (New-FixtureDir -Scenario $scenario)
            if (@($fixture.Problems).Count -gt 0) { throw ('the fixture has problems: ' + (@($fixture.Problems) -join '; ')) }
            New-SuiteArm -Fixture $fixture -Context (New-SuiteContext -Fixture $fixture) -ProviderScript 'x.ps1' -Scenario $fixture.Scenario.scenarios[0]
        }
        function Get-Properties {
            [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseSingularNouns', '')]
            param([Parameter(Mandatory)][string]$Id)
            (Invoke-Rest -Method GET -Path $Id).properties
        }
    }

    AfterAll {
        Remove-Item -LiteralPath Function:\az -ErrorAction SilentlyContinue
        if ($null -ne $script:AzFunctionBefore) { . ([scriptblock]::Create("function global:az {`n$($script:AzFunctionBefore)`n}")) }
        [System.AppContext]::SetData('ForgeProviderSuiteClock', $null)
        Restore-FakeArmExitCode -State $script:ExitCodeBefore
        Remove-FakeArmOwnModule -State $script:LibStateBefore
    }

    BeforeEach {
        $script:Arm = New-FakeArm
        Install-FakeArm -Arm $script:Arm
        $script:Ctx = [pscustomobject]@{ DeadlineUtc = $null }
    }

    Context 'a fake that was given none of the members' {

        It 'serves an arm that was made before these members, with none of the lists, as it always served it' {
            foreach ($name in @('PutStamps', 'ServiceDefaults', 'Echo', 'ParentEntries', 'ListCollections')) { $script:Arm.PSObject.Properties.Remove($name) }
            $script:Arm.PutStamp = [pscustomobject]@{ Member = 'state'; Value = 'Ready' }
            $null = Invoke-Rest -Method PUT -Path $script:Server -Body @{ location = 'westus'; identity = @{ type = 'SystemAssigned' }; properties = @{ privateLinkServiceConnections = @(@{ properties = @{ privateLinkServiceId = $script:Pe } }) } }
            $answer = Invoke-Rest -Method GET -Path $script:Server
            @($answer.PSObject.Properties.Name) | Should -Be @('id', 'name', 'properties', 'systemData')
            $answer.properties.state | Should -BeExactly 'Ready'
            (Get-Failure { Invoke-Rest -Method GET -Path "$script:Server/providers/Microsoft.Authorization/roleAssignments" }).Exception.StatusCode | Should -Be 404
        }

        It 'has none of them: the lists of the service members are empty and a read shows what it always showed' {
            $script:Arm.PutStamps.Count | Should -Be 0
            $script:Arm.ServiceDefaults.Count | Should -Be 0
            $script:Arm.Echo.Count | Should -Be 0
            $script:Arm.ParentEntries.Count | Should -Be 0
            $script:Arm.ListCollections.Count | Should -Be 0
            $null = Invoke-Rest -Method PUT -Path $script:Server -Body @{ location = 'westus'; identity = @{ type = 'SystemAssigned' }; sku = @{ name = 'S0' }; properties = @{ a = 1 } }
            $answer = Invoke-Rest -Method GET -Path $script:Server
            @($answer.PSObject.Properties.Name) | Should -Be @('id', 'name', 'properties', 'systemData')
            @($answer.properties.PSObject.Properties.Name) | Should -Be @('a')
        }
    }

    Context 'a stamp for each kind of resource (the fake)' {

        It 'stamps the member of an entry on a resource whose id matches and on no other' {
            Add-FakeArmStamp -Arm $script:Arm -Pattern '/databases/[^/]+\z' -Member 'status' -Value 'Online'
            foreach ($id in @($script:Server, $script:Db, $script:Pe)) { $null = Invoke-Rest -Method PUT -Path $id -Body @{ location = 'westus'; properties = @{ a = 1 } } }
            (Get-Properties -Id $script:Db).status | Should -BeExactly 'Online'
            (Get-Properties -Id $script:Server).PSObject.Properties.Name | Should -Not -Contain 'status'
            (Get-Properties -Id $script:Pe).PSObject.Properties.Name | Should -Not -Contain 'status'
        }

        It 'gives the member provisioningState to an entry that names none' {
            Add-FakeArmStamp -Arm $script:Arm -Pattern '/privateEndpoints/[^/]+\z' -Value 'Succeeded'
            $null = Invoke-Rest -Method PUT -Path $script:Pe -Body @{ location = 'westus' }
            (Get-Properties -Id $script:Pe).provisioningState | Should -BeExactly 'Succeeded'
        }

        It 'keeps the single stamp beside the entries: a resource that matches both gets both, and one that matches none gets the single stamp only' {
            $script:Arm.PutStamp = [pscustomobject]@{ Member = 'state'; Value = 'Ready' }
            Add-FakeArmStamp -Arm $script:Arm -Pattern '/databases/[^/]+\z' -Member 'status' -Value 'Online'
            foreach ($id in @($script:Server, $script:Db)) { $null = Invoke-Rest -Method PUT -Path $id -Body @{ location = 'westus' } }
            $db = Get-Properties -Id $script:Db
            $db.state | Should -BeExactly 'Ready'
            $db.status | Should -BeExactly 'Online'
            $server = Get-Properties -Id $script:Server
            $server.state | Should -BeExactly 'Ready'
            $server.PSObject.Properties.Name | Should -Not -Contain 'status'
        }

        It 'lets an entry win over the single stamp for the same member, and a later entry over an earlier one' {
            $script:Arm.PutStamp = [pscustomobject]@{ Member = 'provisioningState'; Value = 'Succeeded' }
            Add-FakeArmStamp -Arm $script:Arm -Pattern '/databases/[^/]+\z' -Value 'Updating'
            Add-FakeArmStamp -Arm $script:Arm -Pattern '/databases/db1\z' -Value 'Done'
            foreach ($id in @($script:Server, $script:Db)) { $null = Invoke-Rest -Method PUT -Path $id -Body @{ location = 'westus' } }
            (Get-Properties -Id $script:Db).provisioningState | Should -BeExactly 'Done'
            (Get-Properties -Id $script:Server).provisioningState | Should -BeExactly 'Succeeded'
        }

        It 'applies every entry that matches and not only the first' {
            Add-FakeArmStamp -Arm $script:Arm -Pattern '/databases/' -Member 'status' -Value 'Online'
            Add-FakeArmStamp -Arm $script:Arm -Pattern '/databases/' -Member 'phase' -Value 'Ready'
            $null = Invoke-Rest -Method PUT -Path $script:Db -Body @{ location = 'westus' }
            $db = Get-Properties -Id $script:Db
            $db.status | Should -BeExactly 'Online'
            $db.phase | Should -BeExactly 'Ready'
        }

        It 'ignores the letter case of the pattern and of the id' {
            Add-FakeArmStamp -Arm $script:Arm -Pattern '/DATABASES/[^/]+\z' -Member 'status' -Value 'Online'
            $null = Invoke-Rest -Method PUT -Path $script:Db -Body @{ location = 'westus' }
            (Get-Properties -Id $script:Db).status | Should -BeExactly 'Online'
        }

        It 'reads the id and not a url: a pattern that ends with \z matches the id although the url ends with the api version, and one that is anchored at the start of the id matches' {
            Add-FakeArmStamp -Arm $script:Arm -Pattern '\A/subscriptions/[^/]+/resourceGroups/rg-twin/providers/Microsoft\.Sql/servers/srv1\z' -Value 'Succeeded'
            $null = Invoke-Rest -Method PUT -Path $script:Server -Body @{ location = 'westus' }
            (Get-Properties -Id $script:Server).provisioningState | Should -BeExactly 'Succeeded'
        }

        It 'does not stamp what lies below a resource when the pattern ends with \z' {
            Add-FakeArmStamp -Arm $script:Arm -Pattern '/servers/[^/]+\z' -Member 'state' -Value 'Ready'
            foreach ($id in @($script:Server, $script:Db)) { $null = Invoke-Rest -Method PUT -Path $id -Body @{ location = 'westus' } }
            (Get-Properties -Id $script:Server).state | Should -BeExactly 'Ready'
            (Get-Properties -Id $script:Db).PSObject.Properties['state'] | Should -BeNullOrEmpty
        }

        It 'replaces a value that the body of the PUT brought, because the service owns the member, and stamps again when a PUT updates the resource' {
            Add-FakeArmStamp -Arm $script:Arm -Pattern '/databases/' -Member 'status' -Value 'Online'
            $null = Invoke-Rest -Method PUT -Path $script:Db -Body @{ location = 'westus'; properties = @{ status = 'Creating'; keep = 'k' } }
            $first = Get-Properties -Id $script:Db
            $first.status | Should -BeExactly 'Online'
            $first.keep | Should -BeExactly 'k'
            $null = Invoke-Rest -Method PUT -Path $script:Db -Body @{ location = 'westus'; properties = @{ status = 'Paused' } }
            (Get-Properties -Id $script:Db).status | Should -BeExactly 'Online'
        }

        It 'stamps what a PUT effect makes, what an action creates unless its properties give the member, and a resource that a PUT made although its answer was lost' {
            Add-FakeArmStamp -Arm $script:Arm -Pattern '/disks/' -Member 'diskState' -Value 'Attached'
            Add-FakeArmStamp -Arm $script:Arm -Pattern '/storageAccounts/' -Member 'status' -Value 'Online'
            $effectId = "$script:Group/providers/Microsoft.Compute/disks/e1"
            $null = Add-FakeArmEffect -Arm $script:Arm -Pattern '/jobs/' -ResourceId @($effectId)
            $null = Invoke-Rest -Method PUT -Path "$script:Group/providers/Microsoft.Foo/jobs/j1" -Body @{ location = 'westus' }
            $script:Arm.Resources[$effectId].Properties['diskState'] | Should -BeExactly 'Attached'
            $plain = "$script:Group/providers/Microsoft.Compute/disks/a1"
            $own = "$script:Group/providers/Microsoft.Compute/disks/a2"
            $null = Add-FakeArmPost -Arm $script:Arm -Name 'restore' -Pattern '/restore\?' -Creates @($plain, @{ Id = $own; Properties = @{ diskState = 'Detached' } })
            $null = Invoke-Rest -Method POST -Path "$script:Sub/providers/A/b/restore"
            $script:Arm.Resources[$plain].Properties['diskState'] | Should -BeExactly 'Attached'
            $script:Arm.Resources[$own].Properties['diskState'] | Should -BeExactly 'Detached' -Because 'a state that the fixture gave to the resource of an action stays'
            $account = "$script:Group/providers/Microsoft.Storage/storageAccounts/rst1"
            Add-FakeArmFault -Arm $script:Arm -Method PUT -Pattern 'storageAccounts/rst1\?' -Status 0 -AfterEffect -Times 1
            $null = Get-Failure { Invoke-Rest -Method PUT -Path $account -Body @{ location = 'westus' } }
            $script:Arm.Resources[$account].Properties['status'] | Should -BeExactly 'Online'
        }

        It 'lets an entry that names the member of the single stamp win for an action that creates a resource whose properties do not give it' {
            $script:Arm.PutStamp = [pscustomobject]@{ Member = 'provisioningState'; Value = 'Succeeded' }
            Add-FakeArmStamp -Arm $script:Arm -Pattern '/disks/' -Value 'Attached'
            $made = "$script:Group/providers/Microsoft.Compute/disks/a1"
            $null = Add-FakeArmPost -Arm $script:Arm -Name 'restore' -Pattern '/restore\?' -Creates @($made)
            $null = Invoke-Rest -Method POST -Path "$script:Sub/providers/A/b/restore"
            $script:Arm.Resources[$made].Properties['provisioningState'] | Should -BeExactly 'Attached'
        }

        It 'does not stamp the resources that exist before the run' {
            Add-FakeArmStamp -Arm $script:Arm -Pattern '/databases/' -Member 'status' -Value 'Online'
            $before = Add-FakeArmResource -Arm $script:Arm -Id $script:Db -Property @{ a = 1 }
            $before.Properties.Contains('status') | Should -BeFalse
        }
    }

    Context 'what the service adds where the PUT did not send it (the fake)' {

        It 'adds the member to the stored resource of a PUT whose id matches, inside the object that the body sent, and shows it in a read' {
            Add-FakeArmDefault -Arm $script:Arm -Pattern '/flexibleServers/[^/]+\z' -Set @(@{ Path = @('properties', 'network', 'publicNetworkAccess'); Value = 'Disabled' })
            $server = "$script:Group/providers/Microsoft.DBforMySQL/flexibleServers/mysql-1"
            $null = Invoke-Rest -Method PUT -Path $server -Body @{ location = 'westus'; properties = @{ network = @{ delegatedSubnetResourceId = '/subscriptions/x/subnets/s' } } }
            $properties = Get-Properties -Id $server
            $properties.network.delegatedSubnetResourceId | Should -BeExactly '/subscriptions/x/subnets/s'
            $properties.network.publicNetworkAccess | Should -BeExactly 'Disabled'
        }

        It 'makes the objects on the way when the body sent none' {
            Add-FakeArmDefault -Arm $script:Arm -Pattern '/flexibleServers/[^/]+\z' -Set @(@{ Path = @('properties', 'network', 'publicNetworkAccess'); Value = 'Disabled' })
            $server = "$script:Group/providers/Microsoft.DBforMySQL/flexibleServers/mysql-1"
            $null = Invoke-Rest -Method PUT -Path $server -Body @{ location = 'westus' }
            (Get-Properties -Id $server).network.publicNetworkAccess | Should -BeExactly 'Disabled'
        }

        It 'never overwrites what the provider sent, and gives a member that the body sent as null the default' {
            Add-FakeArmDefault -Arm $script:Arm -Pattern '/flexibleServers/[^/]+\z' -Set @(@{ Path = @('properties', 'network', 'publicNetworkAccess'); Value = 'Disabled' }, @{ Path = @('properties', 'version'); Value = '8.0' })
            $sent = "$script:Group/providers/Microsoft.DBforMySQL/flexibleServers/sent"
            $null = Invoke-Rest -Method PUT -Path $sent -Body @{ location = 'westus'; properties = @{ version = '5.7'; network = @{ publicNetworkAccess = 'Enabled' } } }
            $kept = Get-Properties -Id $sent
            $kept.network.publicNetworkAccess | Should -BeExactly 'Enabled'
            $kept.version | Should -BeExactly '5.7'
            $none = "$script:Group/providers/Microsoft.DBforMySQL/flexibleServers/none"
            $null = Invoke-Rest -Method PUT -Path $none -Body @{ location = 'westus'; properties = @{ version = $null; network = @{ publicNetworkAccess = $null } } }
            $filled = Get-Properties -Id $none
            $filled.network.publicNetworkAccess | Should -BeExactly 'Disabled'
            $filled.version | Should -BeExactly '8.0'
        }

        It 'adds nothing when a member on the way is no object, and keeps that member as the provider sent it' {
            Add-FakeArmDefault -Arm $script:Arm -Pattern '/flexibleServers/[^/]+\z' -Set @(@{ Path = @('properties', 'network', 'publicNetworkAccess'); Value = 'Disabled' })
            $server = "$script:Group/providers/Microsoft.DBforMySQL/flexibleServers/odd"
            $null = Invoke-Rest -Method PUT -Path $server -Body @{ location = 'westus'; properties = @{ network = 'none' } }
            (Get-Properties -Id $server).network | Should -BeExactly 'none'
        }

        It 'adds a list, an object, a number and a boolean as they are, and gives each resource a copy of its own' {
            Add-FakeArmDefault -Arm $script:Arm -Pattern '/databaseAccounts/[^/]+\z' -Set @(
                @{ Path = @('properties', 'ipRules'); Value = [object[]]@() }
                @{ Path = @('properties', 'limits'); Value = ([ordered]@{ max = 5; strict = $true; names = [object[]]@('a', 'b') }) }
            )
            $one = "$script:Group/providers/Microsoft.DocumentDB/databaseAccounts/one"
            $two = "$script:Group/providers/Microsoft.DocumentDB/databaseAccounts/two"
            foreach ($id in @($one, $two)) { $null = Invoke-Rest -Method PUT -Path $id -Body @{ location = 'westus' } }
            $first = Get-Properties -Id $one
            @($first.ipRules).Count | Should -Be 0
            $first.limits.max | Should -Be 5
            @($first.limits.PSObject.Properties.Name) | Should -Be @('max', 'strict', 'names') -Because 'a table that a fixture gave keeps the order of its keys'
            $first.limits.strict | Should -BeTrue
            @($first.limits.names) | Should -Be @('a', 'b')
            $null = Invoke-Rest -Method PATCH -Path $one -Body @{ properties = @{ limits = @{ max = 9 } } }
            (Get-Properties -Id $two).limits.max | Should -Be 5 -Because 'a PATCH of one resource never changes the default of another'
            $script:Arm.Resources[$one].Properties['limits'] | Should -Not -BeNullOrEmpty
            [object]::ReferenceEquals($script:Arm.Resources[$one].Properties['limits'], $script:Arm.Resources[$two].Properties['limits']) | Should -BeFalse
        }

        It 'expands the tokens of the texts of a value at any depth: id, name, group, subscription, scope and location' {
            Add-FakeArmDefault -Arm $script:Arm -Pattern '/managedClusters/[^/]+\z' -Set @(@{ Path = @('properties', 'echoes'); Value = ([ordered]@{ a = '{name}'; list = [object[]]@('{group}', ([ordered]@{ deeper = '{subscription}|{location}' })); id = '{id}'; scope = '[{scope}]' }) })
            $cluster = "$script:Group/providers/Microsoft.ContainerService/managedClusters/aks-1"
            $null = Invoke-Rest -Method PUT -Path $cluster -Body @{ location = 'westus' }
            $echoes = (Get-Properties -Id $cluster).echoes
            $echoes.a | Should -BeExactly 'aks-1'
            @($echoes.list)[0] | Should -BeExactly 'rg-twin'
            @($echoes.list)[1].deeper | Should -BeExactly '00000000-0000-0000-0000-000000000003|westus'
            $echoes.id | Should -BeExactly $cluster
            $echoes.scope | Should -BeExactly "[$script:Group]" -Because 'the scope of a resource is its id up to its last /providers/'
        }

        It 'gives the scope of an extension resource, which is the id before the last /providers/, and an empty scope to an id that has none' {
            Add-FakeArmDefault -Arm $script:Arm -Pattern '/roleAssignments/[^/]+\z' -Set @(@{ Path = @('properties', 'scope'); Value = '{scope}' })
            $assignment = "$script:Server/providers/Microsoft.Authorization/roleAssignments/a1"
            $null = Invoke-Rest -Method PUT -Path $assignment -Body @{ properties = @{ principalId = 'p' } }
            (Get-Properties -Id $assignment).scope | Should -BeExactly $script:Server
            Add-FakeArmDefault -Arm $script:Arm -Pattern '/resourceGroups/rg-bare\z' -Set @(@{ Path = @('properties', 'scope'); Value = 'x{scope}x' })
            $bare = "$script:Sub/resourceGroups/rg-bare"
            $null = Invoke-Rest -Method PUT -Path $bare -Body @{ location = 'westus' }
            (Get-Properties -Id $bare).scope | Should -BeExactly 'xx'
        }

        It 'applies to the resource whose id matches, with the letter case ignored, and to no other' {
            Add-FakeArmDefault -Arm $script:Arm -Pattern '/FLEXIBLESERVERS/mysql-1\z' -Set @(@{ Path = @('properties', 'added'); Value = 'yes' })
            $one = "$script:Group/providers/Microsoft.DBforMySQL/flexibleServers/mysql-1"
            $two = "$script:Group/providers/Microsoft.DBforMySQL/flexibleServers/mysql-2"
            foreach ($id in @($one, $two)) { $null = Invoke-Rest -Method PUT -Path $id -Body @{ location = 'westus' } }
            (Get-Properties -Id $one).added | Should -BeExactly 'yes'
            (Get-Properties -Id $two).PSObject.Properties['added'] | Should -BeNullOrEmpty
        }

        It 'applies the entries in the order of the list, and the first entry that gives a member keeps it' {
            Add-FakeArmDefault -Arm $script:Arm -Pattern '/flexibleServers/' -Set @(@{ Path = @('properties', 'mode'); Value = 'first' })
            Add-FakeArmDefault -Arm $script:Arm -Pattern '/flexibleServers/' -Set @(@{ Path = @('properties', 'mode'); Value = 'second' }, @{ Path = @('properties', 'other'); Value = 'o' })
            $server = "$script:Group/providers/Microsoft.DBforMySQL/flexibleServers/mysql-1"
            $null = Invoke-Rest -Method PUT -Path $server -Body @{ location = 'westus' }
            $properties = Get-Properties -Id $server
            $properties.mode | Should -BeExactly 'first'
            $properties.other | Should -BeExactly 'o'
        }

        It 'applies to a PUT whose answer was lost and to a PUT that updates the resource' {
            Add-FakeArmDefault -Arm $script:Arm -Pattern '/databaseAccounts/[^/]+\z' -Set @(@{ Path = @('properties', 'ipRules'); Value = [object[]]@() })
            $account = "$script:Group/providers/Microsoft.DocumentDB/databaseAccounts/lost"
            Add-FakeArmFault -Arm $script:Arm -Method PUT -Pattern 'databaseAccounts/lost\?' -Status 0 -AfterEffect -Times 1
            $null = Get-Failure { Invoke-Rest -Method PUT -Path $account -Body @{ location = 'westus' } }
            $script:Arm.Resources[$account].Properties.Contains('ipRules') | Should -BeTrue
            $null = Invoke-Rest -Method PUT -Path $account -Body @{ location = 'westus'; properties = @{ other = 1 } }
            $script:Arm.Resources[$account].Properties.Contains('ipRules') | Should -BeTrue -Because 'the PUT replaced the body, so the service adds its default again'
        }

        It 'does not apply to what an action creates, to what a PUT effect makes or to what exists before the run' {
            Add-FakeArmDefault -Arm $script:Arm -Pattern '/disks/' -Set @(@{ Path = @('properties', 'added'); Value = 'yes' })
            $made = "$script:Group/providers/Microsoft.Compute/disks/a1"
            $null = Add-FakeArmPost -Arm $script:Arm -Name 'restore' -Pattern '/restore\?' -Creates @($made)
            $null = Invoke-Rest -Method POST -Path "$script:Sub/providers/A/b/restore"
            $script:Arm.Resources[$made].Properties.Contains('added') | Should -BeFalse
            $effectId = "$script:Group/providers/Microsoft.Compute/disks/e1"
            $null = Add-FakeArmEffect -Arm $script:Arm -Pattern '/jobs/' -ResourceId @($effectId)
            $null = Invoke-Rest -Method PUT -Path "$script:Group/providers/Microsoft.Foo/jobs/j1" -Body @{ location = 'westus' }
            $script:Arm.Resources[$effectId].Properties.Contains('added') | Should -BeFalse
            (Add-FakeArmResource -Arm $script:Arm -Id "$script:Group/providers/Microsoft.Compute/disks/s1").Properties.Contains('added') | Should -BeFalse
        }

        It 'adds a top-level member to the stored resource and shows it in a read between the name and the properties' {
            Add-FakeArmDefault -Arm $script:Arm -Pattern '/managedClusters/[^/]+\z' -Set @(@{ Path = @('kind'); Value = 'Base' }, @{ Path = @('sku', 'name'); Value = 'Standard' })
            $cluster = "$script:Group/providers/Microsoft.ContainerService/managedClusters/aks-1"
            $null = Invoke-Rest -Method PUT -Path $cluster -Body @{ location = 'westus'; properties = @{ a = 1 } }
            $answer = Invoke-Rest -Method GET -Path $cluster
            @($answer.PSObject.Properties.Name) | Should -Be @('id', 'name', 'kind', 'sku', 'properties', 'systemData')
            $answer.kind | Should -BeExactly 'Base'
            $answer.sku.name | Should -BeExactly 'Standard'
        }
    }

    Context 'a stamp for each kind of resource (the reader)' {

        It 'reads the entries in order, with provisioningState as the member that an entry does not name' {
            $read = Get-Model -Model '{ "provisioningStates": [ { "pattern": "/databases/[^/]+\\z", "member": "status", "value": "Online" }, { "pattern": "/privateEndpoints/[^/]+\\z", "value": "Succeeded" } ] }'
            @($read.Problem) | Should -BeNullOrEmpty
            @($read.Model.ProvisioningStates).Count | Should -Be 2
            $read.Model.ProvisioningStates[0].Pattern | Should -BeExactly '/databases/[^/]+\z'
            $read.Model.ProvisioningStates[0].Member | Should -BeExactly 'status'
            $read.Model.ProvisioningStates[0].Value | Should -BeExactly 'Online'
            $read.Model.ProvisioningStates[1].Member | Should -BeExactly 'provisioningState'
            $read.Model.ProvisioningStates[1].Value | Should -BeExactly 'Succeeded'
        }

        It 'reads a model that says nothing of them, and one that says an empty list, as having none, and keeps the single stamp beside them' {
            @((Get-Model -Model '{}').Model.ProvisioningStates).Count | Should -Be 0
            $empty = Get-Model -Model '{ "provisioningStates": [] }'
            @($empty.Problem) | Should -BeNullOrEmpty
            @($empty.Model.ProvisioningStates).Count | Should -Be 0
            $both = Get-Model -Model '{ "provisioningState": "Ready", "provisioningStateMember": "state", "provisioningStates": [ { "pattern": "/d", "member": "status", "value": "Online" } ] }'
            @($both.Problem) | Should -BeNullOrEmpty
            $both.Model.ProvisioningState.Member | Should -BeExactly 'state'
            @($both.Model.ProvisioningStates).Count | Should -Be 1
        }

        It 'refuses what is wrong with it and names where: <Name>' -ForEach @(
            @{ Name = 'a list that is no array'; Model = '{ "provisioningStates": {} }'; Expect = 'model.provisioningStates is not an array' }
            @{ Name = 'an entry that is no object'; Model = '{ "provisioningStates": [ 1 ] }'; Expect = 'model.provisioningStates[0] is not an object' }
            @{ Name = 'an entry with an unknown member'; Model = '{ "provisioningStates": [ { "pattern": "/d", "value": "Online", "membr": "x" } ] }'; Expect = 'model.provisioningStates[0] has the member membr' }
            @{ Name = 'an entry with no pattern'; Model = '{ "provisioningStates": [ { "value": "Online" } ] }'; Expect = 'model.provisioningStates[0].pattern is missing' }
            @{ Name = 'an entry whose pattern is no regular expression'; Model = '{ "provisioningStates": [ { "pattern": "[", "value": "Online" } ] }'; Expect = 'model.provisioningStates[0].pattern is missing or is not a regular expression' }
            @{ Name = 'an entry whose pattern is empty'; Model = '{ "provisioningStates": [ { "pattern": "", "value": "Online" } ] }'; Expect = 'model.provisioningStates[0].pattern is missing or is not a regular expression' }
            @{ Name = 'an entry with no value'; Model = '{ "provisioningStates": [ { "pattern": "/d" } ] }'; Expect = 'model.provisioningStates[0].value is not a state name' }
            @{ Name = 'a value that is a number'; Model = '{ "provisioningStates": [ { "pattern": "/d", "value": 1 } ] }'; Expect = 'model.provisioningStates[0].value is not a state name' }
            @{ Name = 'a value with a space'; Model = '{ "provisioningStates": [ { "pattern": "/d", "value": "Not ready" } ] }'; Expect = 'model.provisioningStates[0].value is not a state name' }
            @{ Name = 'a value that starts with a digit'; Model = '{ "provisioningStates": [ { "pattern": "/d", "value": "1Ready" } ] }'; Expect = 'model.provisioningStates[0].value is not a state name' }
            @{ Name = 'a value that is empty'; Model = '{ "provisioningStates": [ { "pattern": "/d", "value": "" } ] }'; Expect = 'model.provisioningStates[0].value is not a state name' }
            @{ Name = 'a member with a dash'; Model = '{ "provisioningStates": [ { "pattern": "/d", "member": "a-b", "value": "Online" } ] }'; Expect = 'model.provisioningStates[0].member is not the name of a member of properties' }
            @{ Name = 'a member that is no text'; Model = '{ "provisioningStates": [ { "pattern": "/d", "member": 1, "value": "Online" } ] }'; Expect = 'model.provisioningStates[0].member is not the name of a member of properties' }
        ) {
            $read = Get-Model -Model $Model
            ($read.Problem -join ' | ') | Should -BeLike "*$([WildcardPattern]::Escape($Expect))*"
            @($read.Model.ProvisioningStates).Count | Should -Be 0 -Because 'an entry with a problem is left out'
        }

        It 'accepts a value with a dash, an underscore and digits, and the limit of fifty entries, and refuses the fifty-first' {
            @((Get-Model -Model '{ "provisioningStates": [ { "pattern": "/d", "value": "Not_ready-2" } ] }').Problem) | Should -BeNullOrEmpty
            $entries = @(1..50 | ForEach-Object { '{ "pattern": "/d' + $_ + '", "value": "Online" }' }) -join ', '
            @((Get-Model -Model ('{ "provisioningStates": [ ' + $entries + ' ] }')).Problem) | Should -BeNullOrEmpty
            $tooMany = @(1..51 | ForEach-Object { '{ "pattern": "/d' + $_ + '", "value": "Online" }' }) -join ', '
            ((Get-Model -Model ('{ "provisioningStates": [ ' + $tooMany + ' ] }')).Problem -join ' | ') | Should -BeLike '*model.provisioningStates holds more than 50 entries*'
        }
    }

    Context 'what the service adds where the PUT did not send it (the reader)' {

        It 'reads the entries: the paths as segments, the values as JSON that keeps a date as text, and the order of the keys' {
            $read = Get-Model -Model '{ "serviceDefaults": [ { "pattern": "/flexibleServers/[^/]+\\z", "set": { "properties.network.publicNetworkAccess": "Disabled", "properties.created": "2026-11-16T01:00:00Z", "properties.ipRules": [], "properties.limits": { "max": 5, "strict": true, "none": null }, "kind": "Base" } } ] }'
            @($read.Problem) | Should -BeNullOrEmpty
            $entry = $read.Model.ServiceDefaults[0]
            $entry.Pattern | Should -BeExactly '/flexibleServers/[^/]+\z'
            @($entry.Set).Count | Should -Be 5
            @($entry.Set[0].Path) | Should -Be @('properties', 'network', 'publicNetworkAccess')
            $entry.Set[0].Value | Should -BeExactly 'Disabled'
            $entry.Set[1].Value | Should -BeExactly '2026-11-16T01:00:00Z' -Because 'a date stays text'
            @($entry.Set[2].Value).Count | Should -Be 0
            $entry.Set[3].Value.max | Should -Be 5
            $entry.Set[3].Value.strict | Should -BeTrue
            $entry.Set[3].Value.Contains('none') | Should -BeTrue
            @($entry.Set[4].Path) | Should -Be @('kind')
        }

        It 'reads a model that says nothing of them as having none' {
            @((Get-Model -Model '{}').Model.ServiceDefaults).Count | Should -Be 0
            @((Get-Model -Model '{ "serviceDefaults": [] }').Model.ServiceDefaults).Count | Should -Be 0
        }

        It 'accepts the tokens that it offers and the first segments that it knows: <Name>' -ForEach @(
            @{ Name = 'id'; Set = '"properties.a": "{id}"' }
            @{ Name = 'name'; Set = '"properties.a": "{name}"' }
            @{ Name = 'group'; Set = '"properties.a": "MC_{group}_{name}_westus"' }
            @{ Name = 'subscription'; Set = '"properties.a": "{subscription}"' }
            @{ Name = 'scope'; Set = '"properties.a": "{scope}"' }
            @{ Name = 'location'; Set = '"properties.a": "{location}"' }
            @{ Name = 'a token deep in a value'; Set = '"properties.a": { "b": [ "{name}" ] }' }
            @{ Name = 'identity'; Set = '"identity.type": "SystemAssigned"' }
            @{ Name = 'sku'; Set = '"sku.name": "S0"' }
            @{ Name = 'kind'; Set = '"kind": "Base"' }
            @{ Name = 'zones'; Set = '"zones": [ "1" ]' }
            @{ Name = 'a path of eight segments'; Set = '"properties.a.b.c.d.e.f.g": 1' }
        ) {
            $read = Get-Model -Model ('{ "serviceDefaults": [ { "pattern": "/x", "set": { ' + $Set + ' } } ] }')
            @($read.Problem) | Should -BeNullOrEmpty
        }

        It 'refuses what is wrong with it and names where: <Name>' -ForEach @(
            @{ Name = 'a list that is no array'; Model = '{ "serviceDefaults": {} }'; Expect = 'model.serviceDefaults is not an array' }
            @{ Name = 'an entry that is no object'; Model = '{ "serviceDefaults": [ 1 ] }'; Expect = 'model.serviceDefaults[0] is not an object' }
            @{ Name = 'an entry with an unknown member'; Model = '{ "serviceDefaults": [ { "pattern": "/x", "set": { "properties.a": 1 }, "sets": {} } ] }'; Expect = 'model.serviceDefaults[0] has the member sets' }
            @{ Name = 'an entry with no pattern'; Model = '{ "serviceDefaults": [ { "set": { "properties.a": 1 } } ] }'; Expect = 'model.serviceDefaults[0].pattern is missing' }
            @{ Name = 'a pattern that is no regular expression'; Model = '{ "serviceDefaults": [ { "pattern": "(", "set": { "properties.a": 1 } } ] }'; Expect = 'model.serviceDefaults[0].pattern is missing or is not a regular expression' }
            @{ Name = 'an entry with no set'; Model = '{ "serviceDefaults": [ { "pattern": "/x" } ] }'; Expect = 'model.serviceDefaults[0].set is missing' }
            @{ Name = 'a set that is no object'; Model = '{ "serviceDefaults": [ { "pattern": "/x", "set": [] } ] }'; Expect = 'model.serviceDefaults[0].set is not an object' }
            @{ Name = 'a set that is empty'; Model = '{ "serviceDefaults": [ { "pattern": "/x", "set": {} } ] }'; Expect = 'model.serviceDefaults[0].set is empty' }
            @{ Name = 'a path that starts with an unknown segment'; Model = '{ "serviceDefaults": [ { "pattern": "/x", "set": { "tags.a": "x" } } ] }'; Expect = 'model.serviceDefaults[0].set.tags.a starts with tags, which is none of: properties, identity, sku, kind, zones' }
            @{ Name = 'properties alone'; Model = '{ "serviceDefaults": [ { "pattern": "/x", "set": { "properties": {} } } ] }'; Expect = 'model.serviceDefaults[0].set.properties needs a member below properties' }
            @{ Name = 'an empty segment'; Model = '{ "serviceDefaults": [ { "pattern": "/x", "set": { "properties..a": 1 } } ] }'; Expect = 'model.serviceDefaults[0].set.properties..a is not a dotted path' }
            @{ Name = 'a segment with a dash'; Model = '{ "serviceDefaults": [ { "pattern": "/x", "set": { "properties.a-b": 1 } } ] }'; Expect = 'model.serviceDefaults[0].set.properties.a-b is not a dotted path' }
            @{ Name = 'a segment that starts with a digit'; Model = '{ "serviceDefaults": [ { "pattern": "/x", "set": { "properties.1a": 1 } } ] }'; Expect = 'model.serviceDefaults[0].set.properties.1a is not a dotted path' }
            @{ Name = 'a path of nine segments'; Model = '{ "serviceDefaults": [ { "pattern": "/x", "set": { "properties.a.b.c.d.e.f.g.h": 1 } } ] }'; Expect = 'model.serviceDefaults[0].set.properties.a.b.c.d.e.f.g.h is not a dotted path' }
            @{ Name = 'a token that is not offered'; Model = '{ "serviceDefaults": [ { "pattern": "/x", "set": { "properties.a": "{nmae}" } } ] }'; Expect = 'model.serviceDefaults[0].set.properties.a uses the token {nmae}, which is none of: id, name, group, subscription, scope, location' }
            @{ Name = 'a token that is not offered, deep in a value'; Model = '{ "serviceDefaults": [ { "pattern": "/x", "set": { "properties.a": { "b": [ "{parent}" ] } } } ] }'; Expect = 'uses the token {parent}' }
            @{ Name = 'a time token'; Model = '{ "serviceDefaults": [ { "pattern": "/x", "set": { "properties.a": "{{now}}" } } ] }'; Expect = 'model.serviceDefaults[0].set.properties.a holds a time token' }
        ) {
            $read = Get-Model -Model $Model
            ($read.Problem -join ' | ') | Should -BeLike "*$([WildcardPattern]::Escape($Expect))*"
            @($read.Model.ServiceDefaults).Count | Should -Be 0 -Because 'an entry with a problem is left out'
        }

        It 'accepts fifty entries and refuses the fifty-first, and accepts fifty keys in a set and refuses the fifty-first' {
            $entries = @(1..50 | ForEach-Object { '{ "pattern": "/x' + $_ + '", "set": { "properties.a": 1 } }' }) -join ', '
            @((Get-Model -Model ('{ "serviceDefaults": [ ' + $entries + ' ] }')).Problem) | Should -BeNullOrEmpty
            $tooMany = @(1..51 | ForEach-Object { '{ "pattern": "/x' + $_ + '", "set": { "properties.a": 1 } }' }) -join ', '
            ((Get-Model -Model ('{ "serviceDefaults": [ ' + $tooMany + ' ] }')).Problem -join ' | ') | Should -BeLike '*model.serviceDefaults holds more than 50 entries*'
            $keys = @(1..50 | ForEach-Object { '"properties.k' + $_ + '": 1' }) -join ', '
            @((Get-Model -Model ('{ "serviceDefaults": [ { "pattern": "/x", "set": { ' + $keys + ' } } ] }')).Problem) | Should -BeNullOrEmpty
            $tooManyKeys = @(1..51 | ForEach-Object { '"properties.k' + $_ + '": 1' }) -join ', '
            ((Get-Model -Model ('{ "serviceDefaults": [ { "pattern": "/x", "set": { ' + $tooManyKeys + ' } } ] }')).Problem -join ' | ') | Should -BeLike ('*' + [WildcardPattern]::Escape('model.serviceDefaults[0].set holds more than 50 members') + '*')
        }
    }

    Context 'the top-level members that a read shows and the principals that the service assigns (the fake)' {

        It 'shows the members that an entry lists, from the body of the PUT, between the name and the properties, in the order of the entry' {
            Add-FakeArmEcho -Arm $script:Arm -Pattern '/managedClusters/[^/]+\z' -Member @('sku', 'identity')
            $null = Invoke-Rest -Method PUT -Path $script:Cluster -Body @{ location = 'westus'; identity = @{ type = 'SystemAssigned' }; sku = @{ name = 'Base'; tier = 'Free' }; properties = @{ a = 1 } }
            $answer = Invoke-Rest -Method GET -Path $script:Cluster
            @($answer.PSObject.Properties.Name) | Should -Be @('id', 'name', 'sku', 'identity', 'properties', 'systemData')
            $answer.sku.name | Should -BeExactly 'Base'
            $answer.sku.tier | Should -BeExactly 'Free'
            $answer.identity.type | Should -BeExactly 'SystemAssigned'
        }

        It 'shows only the members that an entry lists and that the body carried' {
            Add-FakeArmEcho -Arm $script:Arm -Pattern '/managedClusters/[^/]+\z' -Member @('identity', 'zones', 'kind')
            $null = Invoke-Rest -Method PUT -Path $script:Cluster -Body @{ location = 'westus'; identity = @{ type = 'SystemAssigned' }; sku = @{ name = 'Base' }; kind = 'Base'; properties = @{ a = 1 } }
            $answer = Invoke-Rest -Method GET -Path $script:Cluster
            @($answer.PSObject.Properties.Name) | Should -Be @('id', 'name', 'identity', 'kind', 'properties', 'systemData') -Because 'the sku was not listed and the zones were not sent'
        }

        It 'shows no member that the body sent as null' {
            Add-FakeArmEcho -Arm $script:Arm -Pattern '/managedClusters/[^/]+\z' -Member @('identity')
            $null = Invoke-Rest -Method PUT -Path $script:Cluster -Body @{ location = 'westus'; identity = $null; properties = @{ a = 1 } }
            @((Invoke-Rest -Method GET -Path $script:Cluster).PSObject.Properties.Name) | Should -Be @('id', 'name', 'properties', 'systemData')
        }

        It 'echoes a list in the order that the body sent it, for each resource' {
            Add-FakeArmEcho -Arm $script:Arm -Pattern '/managedClusters/' -Member @('zones')
            $other = "$script:Group/providers/Microsoft.ContainerService/managedClusters/aks-2"
            $null = Invoke-Rest -Method PUT -Path $script:Cluster -Body @{ location = 'westus'; zones = @('2', '1') }
            $null = Invoke-Rest -Method PUT -Path $other -Body @{ location = 'westus'; zones = @('3') }
            @((Invoke-Rest -Method GET -Path $script:Cluster).zones) | Should -Be @('2', '1')
            @((Invoke-Rest -Method GET -Path $other).zones) | Should -Be @('3')
        }

        It 'writes the keys of a table that the body sent in ordinal order, so that a read shows the same members in every process' {
            Add-FakeArmEcho -Arm $script:Arm -Pattern '/managedClusters/' -Member @('sku')
            $null = Invoke-Rest -Method PUT -Path $script:Cluster -Body @{ location = 'westus'; sku = [ordered]@{ tier = 'Free'; Name = 'Base'; capacity = 1 } }
            @((Invoke-Rest -Method GET -Path $script:Cluster).sku.PSObject.Properties.Name) | Should -Be @('Name', 'capacity', 'tier') -Because 'an upper-case letter comes before a lower-case one in an ordinal order'
        }

        It 'assigns the principal that an entry gives to a system-assigned identity, whatever the letter case of the type, and keeps the type that the body sent' {
            Add-FakeArmEcho -Arm $script:Arm -Pattern '/managedClusters/' -Member @('identity') -PrincipalId $script:Principal
            $lower = "$script:Group/providers/Microsoft.ContainerService/managedClusters/aks-2"
            $null = Invoke-Rest -Method PUT -Path $script:Cluster -Body @{ location = 'westus'; identity = @{ type = 'SystemAssigned' } }
            $null = Invoke-Rest -Method PUT -Path $lower -Body @{ location = 'westus'; identity = @{ type = 'systemassigned' } }
            $identity = (Invoke-Rest -Method GET -Path $script:Cluster).identity
            $identity.type | Should -BeExactly 'SystemAssigned'
            $identity.principalId | Should -BeExactly $script:Principal
            $second = (Invoke-Rest -Method GET -Path $lower).identity
            $second.type | Should -BeExactly 'systemassigned'
            $second.principalId | Should -BeExactly $script:Principal
        }

        It 'assigns it to every user-assigned identity of the body, also one that the body sent as null, keeps what the body sent for each, and gives none to the identity as a whole' {
            Add-FakeArmEcho -Arm $script:Arm -Pattern '/managedClusters/' -Member @('identity') -PrincipalId $script:Principal
            $null = Invoke-Rest -Method PUT -Path $script:Cluster -Body @{ location = 'westus'; identity = @{ type = 'UserAssigned'; userAssignedIdentities = @{ $script:IdentityId = @{}; $script:IdentityId2 = @{ clientId = 'client-2' }; $script:IdentityId3 = $null } } }
            $identity = (Invoke-Rest -Method GET -Path $script:Cluster).identity
            $identity.type | Should -BeExactly 'UserAssigned'
            $identity.PSObject.Properties['principalId'] | Should -BeNullOrEmpty
            $first = $identity.userAssignedIdentities.PSObject.Properties[$script:IdentityId].Value
            $first.principalId | Should -BeExactly $script:Principal
            $second = $identity.userAssignedIdentities.PSObject.Properties[$script:IdentityId2].Value
            $second.principalId | Should -BeExactly $script:Principal
            $second.clientId | Should -BeExactly 'client-2'
            $identity.userAssignedIdentities.PSObject.Properties[$script:IdentityId3].Value.principalId | Should -BeExactly $script:Principal
        }

        It 'assigns it to both kinds of identity of one body' {
            Add-FakeArmEcho -Arm $script:Arm -Pattern '/managedClusters/' -Member @('identity') -PrincipalId $script:Principal
            $null = Invoke-Rest -Method PUT -Path $script:Cluster -Body @{ location = 'westus'; identity = @{ type = 'SystemAssigned,UserAssigned'; userAssignedIdentities = @{ $script:IdentityId = @{} } } }
            $identity = (Invoke-Rest -Method GET -Path $script:Cluster).identity
            $identity.principalId | Should -BeExactly $script:Principal
            $identity.userAssignedIdentities.PSObject.Properties[$script:IdentityId].Value.principalId | Should -BeExactly $script:Principal
        }

        It 'assigns nothing to an identity that is of no type that has a principal, and echoes the identity as it was sent when an entry gives none' {
            Add-FakeArmEcho -Arm $script:Arm -Pattern '/managedClusters/aks-1\z' -Member @('identity') -PrincipalId $script:Principal
            Add-FakeArmEcho -Arm $script:Arm -Pattern '/managedClusters/aks-2\z' -Member @('identity')
            $none = "$script:Group/providers/Microsoft.ContainerService/managedClusters/aks-2"
            $null = Invoke-Rest -Method PUT -Path $script:Cluster -Body @{ location = 'westus'; identity = @{ type = 'None' } }
            $null = Invoke-Rest -Method PUT -Path $none -Body @{ location = 'westus'; identity = @{ type = 'SystemAssigned' } }
            $first = (Invoke-Rest -Method GET -Path $script:Cluster).identity
            $first.type | Should -BeExactly 'None'
            $first.PSObject.Properties['principalId'] | Should -BeNullOrEmpty
            $second = (Invoke-Rest -Method GET -Path $none).identity
            $second.type | Should -BeExactly 'SystemAssigned'
            $second.PSObject.Properties['principalId'] | Should -BeNullOrEmpty -Because 'the entry gave no principal'
        }

        It 'assigns a principal only to the identity that the entry lists: an entry that lists no identity gives none' {
            Add-FakeArmEcho -Arm $script:Arm -Pattern '/managedClusters/' -Member @('sku') -PrincipalId $script:Principal
            $null = Invoke-Rest -Method PUT -Path $script:Cluster -Body @{ location = 'westus'; identity = @{ type = 'SystemAssigned' }; sku = @{ name = 'Base' } }
            $answer = Invoke-Rest -Method GET -Path $script:Cluster
            $answer.PSObject.Properties['identity'] | Should -BeNullOrEmpty
            $answer.sku.name | Should -BeExactly 'Base'
        }

        It 'applies to the resource whose id matches, with the letter case ignored, and to no other' {
            Add-FakeArmEcho -Arm $script:Arm -Pattern '/MANAGEDCLUSTERS/aks-1\z' -Member @('kind')
            $other = "$script:Group/providers/Microsoft.ContainerService/managedClusters/aks-2"
            foreach ($id in @($script:Cluster, $other)) { $null = Invoke-Rest -Method PUT -Path $id -Body @{ location = 'westus'; kind = 'Base' } }
            (Invoke-Rest -Method GET -Path $script:Cluster).kind | Should -BeExactly 'Base'
            (Invoke-Rest -Method GET -Path $other).PSObject.Properties['kind'] | Should -BeNullOrEmpty
        }

        It 'applies every entry that matches: a member that two entries list is copied once, so that what the first entry assigned stays' {
            Add-FakeArmEcho -Arm $script:Arm -Pattern '/managedClusters/' -Member @('identity') -PrincipalId $script:Principal
            Add-FakeArmEcho -Arm $script:Arm -Pattern '/aks-1\z' -Member @('identity', 'kind')
            $null = Invoke-Rest -Method PUT -Path $script:Cluster -Body @{ location = 'westus'; identity = @{ type = 'SystemAssigned' }; kind = 'Base' }
            $answer = Invoke-Rest -Method GET -Path $script:Cluster
            @($answer.PSObject.Properties.Name) | Should -Be @('id', 'name', 'identity', 'kind', 'properties', 'systemData')
            $answer.identity.principalId | Should -BeExactly $script:Principal
        }

        It 'assigns the principal of the last entry that gives one' {
            Add-FakeArmEcho -Arm $script:Arm -Pattern '/managedClusters/' -Member @('identity') -PrincipalId '11111111-aaaa-aaaa-aaaa-111111111111'
            Add-FakeArmEcho -Arm $script:Arm -Pattern '/aks-1\z' -Member @('identity') -PrincipalId $script:Principal
            $null = Invoke-Rest -Method PUT -Path $script:Cluster -Body @{ location = 'westus'; identity = @{ type = 'SystemAssigned' } }
            (Invoke-Rest -Method GET -Path $script:Cluster).identity.principalId | Should -BeExactly $script:Principal
        }

        It 'echoes an identity that is no table as it was sent and assigns it nothing' {
            Add-FakeArmEcho -Arm $script:Arm -Pattern '/managedClusters/' -Member @('identity') -PrincipalId $script:Principal
            $other = "$script:Group/providers/Microsoft.ContainerService/managedClusters/aks-2"
            $null = Invoke-Rest -Method PUT -Path $script:Cluster -Body @{ location = 'westus'; identity = 'oops' }
            $null = Invoke-Rest -Method PUT -Path $other -Body @{ location = 'westus'; identity = 5 }
            (Invoke-Rest -Method GET -Path $script:Cluster).identity | Should -BeExactly 'oops'
            (Invoke-Rest -Method GET -Path $other).identity | Should -Be 5
        }

        It 'applies to a PUT whose answer was lost, and a PUT that updates the resource replaces what the one before echoed' {
            Add-FakeArmEcho -Arm $script:Arm -Pattern '/managedClusters/' -Member @('identity') -PrincipalId $script:Principal
            Add-FakeArmFault -Arm $script:Arm -Method PUT -Pattern 'managedClusters/aks-1\?' -Status 0 -AfterEffect -Times 1
            $null = Get-Failure { Invoke-Rest -Method PUT -Path $script:Cluster -Body @{ location = 'westus'; identity = @{ type = 'SystemAssigned' } } }
            $script:Arm.Resources[$script:Cluster].Top['identity']['principalId'] | Should -BeExactly $script:Principal
            $null = Invoke-Rest -Method PUT -Path $script:Cluster -Body @{ location = 'westus' }
            $script:Arm.Resources[$script:Cluster].Top.Contains('identity') | Should -BeFalse
        }

        It 'does not echo for a PATCH: it neither adds a member nor changes one that a PUT echoed' {
            Add-FakeArmEcho -Arm $script:Arm -Pattern '/managedClusters/' -Member @('identity', 'kind') -PrincipalId $script:Principal
            $null = Invoke-Rest -Method PUT -Path $script:Cluster -Body @{ location = 'westus'; identity = @{ type = 'SystemAssigned' }; properties = @{ a = 1 } }
            $null = Invoke-Rest -Method PATCH -Path $script:Cluster -Body @{ identity = @{ type = 'None' }; kind = 'Changed'; properties = @{ b = 2 } }
            $answer = Invoke-Rest -Method GET -Path $script:Cluster
            $answer.identity.type | Should -BeExactly 'SystemAssigned'
            $answer.identity.principalId | Should -BeExactly $script:Principal
            $answer.PSObject.Properties['kind'] | Should -BeNullOrEmpty
            $answer.properties.b | Should -Be 2
        }

        It 'echoes before the defaults apply: a default fills what the echo left out and never overwrites what the body sent or what the service assigned' {
            Add-FakeArmEcho -Arm $script:Arm -Pattern '/managedClusters/' -Member @('identity') -PrincipalId $script:Principal
            Add-FakeArmDefault -Arm $script:Arm -Pattern '/managedClusters/' -Set @(
                @{ Path = @('identity', 'type'); Value = 'None' }
                @{ Path = @('identity', 'principalId'); Value = 'other' }
                @{ Path = @('identity', 'tenantId'); Value = 'tenant-1' }
                @{ Path = @('kind'); Value = 'Base' }
            )
            $null = Invoke-Rest -Method PUT -Path $script:Cluster -Body @{ location = 'westus'; identity = @{ type = 'SystemAssigned' } }
            $answer = Invoke-Rest -Method GET -Path $script:Cluster
            $answer.identity.type | Should -BeExactly 'SystemAssigned'
            $answer.identity.principalId | Should -BeExactly $script:Principal
            $answer.identity.tenantId | Should -BeExactly 'tenant-1'
            @($answer.PSObject.Properties.Name) | Should -Be @('id', 'name', 'identity', 'kind', 'properties', 'systemData')
        }
    }

    Context 'the top-level members and the principal (the reader)' {

        It 'reads the entries: the pattern, the members in order and the principal, which is absent when an entry gives none' {
            $read = Get-Model -Model '{ "echo": [ { "pattern": "/managedClusters/[^/]+\\z", "members": [ "sku", "identity" ], "principalId": "33333333-3333-3333-3333-333333333333" }, { "pattern": "/x", "members": [ "kind", "zones" ] } ] }'
            @($read.Problem) | Should -BeNullOrEmpty
            @($read.Model.Echo).Count | Should -Be 2
            $read.Model.Echo[0].Pattern | Should -BeExactly '/managedClusters/[^/]+\z'
            @($read.Model.Echo[0].Member) | Should -Be @('sku', 'identity')
            $read.Model.Echo[0].PrincipalId | Should -BeExactly '33333333-3333-3333-3333-333333333333'
            @($read.Model.Echo[1].Member) | Should -Be @('kind', 'zones')
            $read.Model.Echo[1].PrincipalId | Should -BeNullOrEmpty
        }

        It 'reads a model that says nothing of it, and one that says an empty list, as having none' {
            @((Get-Model -Model '{}').Model.Echo).Count | Should -Be 0
            $empty = Get-Model -Model '{ "echo": [] }'
            @($empty.Problem) | Should -BeNullOrEmpty
            @($empty.Model.Echo).Count | Should -Be 0
        }

        It 'accepts each member that it knows, a principal in either letter case, and a member that is listed alone' {
            foreach ($name in @('identity', 'sku', 'kind', 'zones')) { @((Get-Model -Model ('{ "echo": [ { "pattern": "/x", "members": [ "' + $name + '" ] } ] }')).Problem) | Should -BeNullOrEmpty }
            @((Get-Model -Model '{ "echo": [ { "pattern": "/x", "members": [ "identity" ], "principalId": "AAAAAAAA-bbbb-CCCC-dddd-EEEEEEEEEEEE" } ] }').Problem) | Should -BeNullOrEmpty
        }

        It 'refuses what is wrong with it and names where: <Name>' -ForEach @(
            @{ Name = 'a list that is no array'; Model = '{ "echo": {} }'; Expect = 'model.echo is not an array' }
            @{ Name = 'an entry that is no object'; Model = '{ "echo": [ 1 ] }'; Expect = 'model.echo[0] is not an object' }
            @{ Name = 'an entry with an unknown member'; Model = '{ "echo": [ { "pattern": "/x", "members": [ "kind" ], "member": "x" } ] }'; Expect = 'model.echo[0] has the member member, which is none of: pattern, members, principalId' }
            @{ Name = 'an entry with no pattern'; Model = '{ "echo": [ { "members": [ "kind" ] } ] }'; Expect = 'model.echo[0].pattern is missing' }
            @{ Name = 'a pattern that is no regular expression'; Model = '{ "echo": [ { "pattern": "(", "members": [ "kind" ] } ] }'; Expect = 'model.echo[0].pattern is missing or is not a regular expression' }
            @{ Name = 'an entry with no members'; Model = '{ "echo": [ { "pattern": "/x" } ] }'; Expect = 'model.echo[0].members is missing' }
            @{ Name = 'members that are no array'; Model = '{ "echo": [ { "pattern": "/x", "members": "kind" } ] }'; Expect = 'model.echo[0].members is not an array of member names' }
            @{ Name = 'members that are empty'; Model = '{ "echo": [ { "pattern": "/x", "members": [] } ] }'; Expect = 'model.echo[0].members is empty' }
            @{ Name = 'a member that is unknown'; Model = '{ "echo": [ { "pattern": "/x", "members": [ "tags" ] } ] }'; Expect = 'model.echo[0].members[0] is not one of: identity, sku, kind, zones' }
            @{ Name = 'a member in another letter case'; Model = '{ "echo": [ { "pattern": "/x", "members": [ "kind", "Identity" ] } ] }'; Expect = 'model.echo[0].members[1] is not one of: identity, sku, kind, zones' }
            @{ Name = 'a member that is no text'; Model = '{ "echo": [ { "pattern": "/x", "members": [ 1 ] } ] }'; Expect = 'model.echo[0].members[0] is not one of: identity, sku, kind, zones' }
            @{ Name = 'a member that is listed twice'; Model = '{ "echo": [ { "pattern": "/x", "members": [ "kind", "kind" ] } ] }'; Expect = 'model.echo[0].members lists kind twice' }
            @{ Name = 'a principal that is no text'; Model = '{ "echo": [ { "pattern": "/x", "members": [ "identity" ], "principalId": 1 } ] }'; Expect = 'model.echo[0].principalId is not a GUID' }
            @{ Name = 'a principal that is no GUID'; Model = '{ "echo": [ { "pattern": "/x", "members": [ "identity" ], "principalId": "<principal>" } ] }'; Expect = 'model.echo[0].principalId is not a GUID' }
            @{ Name = 'a principal that is a GUID without its dashes'; Model = '{ "echo": [ { "pattern": "/x", "members": [ "identity" ], "principalId": "33333333333333333333333333333333" } ] }'; Expect = 'model.echo[0].principalId is not a GUID' }
            @{ Name = 'a principal with something after the GUID'; Model = '{ "echo": [ { "pattern": "/x", "members": [ "identity" ], "principalId": "33333333-3333-3333-3333-333333333333x" } ] }'; Expect = 'model.echo[0].principalId is not a GUID' }
            @{ Name = 'a principal with something before the GUID'; Model = '{ "echo": [ { "pattern": "/x", "members": [ "identity" ], "principalId": "x33333333-3333-3333-3333-333333333333" } ] }'; Expect = 'model.echo[0].principalId is not a GUID' }
            @{ Name = 'a principal with no identity among the members'; Model = '{ "echo": [ { "pattern": "/x", "members": [ "sku" ], "principalId": "33333333-3333-3333-3333-333333333333" } ] }'; Expect = 'model.echo[0].principalId needs identity among the members' }
        ) {
            $read = Get-Model -Model $Model
            ($read.Problem -join ' | ') | Should -BeLike "*$([WildcardPattern]::Escape($Expect))*"
            @($read.Model.Echo).Count | Should -Be 0 -Because 'an entry with a problem is left out'
        }

        It 'accepts fifty entries and refuses the fifty-first' {
            $entries = @(1..50 | ForEach-Object { '{ "pattern": "/x' + $_ + '", "members": [ "kind" ] }' }) -join ', '
            @((Get-Model -Model ('{ "echo": [ ' + $entries + ' ] }')).Problem) | Should -BeNullOrEmpty
            $tooMany = @(1..51 | ForEach-Object { '{ "pattern": "/x' + $_ + '", "members": [ "kind" ] }' }) -join ', '
            ((Get-Model -Model ('{ "echo": [ ' + $tooMany + ' ] }')).Problem -join ' | ') | Should -BeLike '*model.echo holds more than 50 entries*'
        }
    }

    Context 'the entry that a child adds to the parent that it names (the fake)' {

        It 'adds the entry to the list of the stored resource that the body names, with the tokens of the child and of the parent expanded' {
            Add-FakeArmParentEntry -Arm $script:Arm -Pattern '/privateEndpoints/[^/]+\z' -Parent $script:PeParent -List 'privateEndpointConnections' -Entry $script:PeEntry
            $null = Invoke-Rest -Method PUT -Path $script:Server -Body @{ location = 'westus'; properties = @{ a = 1 } }
            $null = Invoke-Rest -Method PUT -Path $script:Pe -Body (New-PeBody -Target @($script:Server))
            $properties = Get-Properties -Id $script:Server
            $connections = @($properties.privateEndpointConnections)
            $connections.Count | Should -Be 1
            $connections[0].id | Should -BeExactly "$script:Server/privateEndpointConnections/pe1-conn"
            $connections[0].properties.privateEndpoint.id | Should -BeExactly $script:Pe
            $connections[0].properties.privateLinkServiceConnectionState.status | Should -BeExactly 'Approved'
            $properties.a | Should -Be 1 -Because 'the rest of the parent is as it was'
        }

        It 'offers the tokens of the child and of the parent: id, name, group, subscription, scope, location, parent and parentName' {
            Add-FakeArmParentEntry -Arm $script:Arm -Pattern '/privateEndpoints/' -Parent $script:PeParent -List 'seen' -Entry ([ordered]@{ child = '{id}|{name}'; place = '{location}|{group}|{subscription}|{scope}'; parent = '{parent}|{parentName}' })
            $null = Invoke-Rest -Method PUT -Path $script:Server -Body @{ location = 'westus' }
            $null = Invoke-Rest -Method PUT -Path $script:Pe -Body (New-PeBody -Target @($script:Server))
            $seen = @((Get-Properties -Id $script:Server).seen)[0]
            $seen.child | Should -BeExactly "$script:Pe|pe1"
            $seen.place | Should -BeExactly "westus|rg-twin|00000000-0000-0000-0000-000000000003|$script:Group"
            $seen.parent | Should -BeExactly "$script:Server|srv1"
        }

        It 'makes the list when the parent has none and appends to the list that the parent has, after what it holds' {
            Add-FakeArmParentEntry -Arm $script:Arm -Pattern '/privateEndpoints/' -Parent $script:PeParent -List 'privateEndpointConnections' -Entry $script:PeEntry
            $null = Invoke-Rest -Method PUT -Path $script:Server -Body @{ location = 'westus'; properties = @{ privateEndpointConnections = @(@{ id = 'x/pending'; properties = @{ state = 'Pending' } }) } }
            $null = Invoke-Rest -Method PUT -Path $script:Server2 -Body @{ location = 'westus' }
            $null = Invoke-Rest -Method PUT -Path $script:Pe -Body (New-PeBody -Target @($script:Server, $script:Server2))
            $first = @((Get-Properties -Id $script:Server).privateEndpointConnections)
            $first.Count | Should -Be 2
            $first[0].id | Should -BeExactly 'x/pending'
            $first[1].id | Should -BeExactly "$script:Server/privateEndpointConnections/pe1-conn"
            @((Get-Properties -Id $script:Server2).privateEndpointConnections).Count | Should -Be 1
        }

        It 'runs over every element of an array in the path, and over a path with no array in it' {
            Add-FakeArmParentEntry -Arm $script:Arm -Pattern '/privateEndpoints/' -Parent $script:PeParent -List 'viaArray' -Entry ([ordered]@{ name = '{name}' })
            Add-FakeArmParentEntry -Arm $script:Arm -Pattern '/privateEndpoints/' -Parent 'properties.owner' -List 'viaMember' -Entry ([ordered]@{ name = '{name}' })
            Add-FakeArmParentEntry -Arm $script:Arm -Pattern '/privateEndpoints/' -Parent 'managedBy' -List 'viaTop' -Entry ([ordered]@{ name = '{name}' })
            $null = Invoke-Rest -Method PUT -Path $script:Server -Body @{ location = 'westus' }
            $null = Invoke-Rest -Method PUT -Path $script:Server2 -Body @{ location = 'westus' }
            $body = New-PeBody -Target @($script:Server, $script:Server2)
            $body['managedBy'] = $script:Server
            $body['properties']['owner'] = $script:Server2
            $null = Invoke-Rest -Method PUT -Path $script:Pe -Body $body
            @((Get-Properties -Id $script:Server).viaArray).Count | Should -Be 1
            @((Get-Properties -Id $script:Server2).viaArray).Count | Should -Be 1
            (Get-Properties -Id $script:Server).PSObject.Properties['viaMember'] | Should -BeNullOrEmpty
            @((Get-Properties -Id $script:Server2).viaMember).Count | Should -Be 1
            @((Get-Properties -Id $script:Server).viaTop).Count | Should -Be 1
            (Get-Properties -Id $script:Server2).PSObject.Properties['viaTop'] | Should -BeNullOrEmpty
        }

        It 'adds nothing for a parent that is not stored, and a PUT of the child is still answered' {
            Add-FakeArmParentEntry -Arm $script:Arm -Pattern '/privateEndpoints/' -Parent $script:PeParent -List 'privateEndpointConnections' -Entry $script:PeEntry
            $null = Invoke-Rest -Method PUT -Path $script:Pe -Body (New-PeBody -Target @($script:Server))
            $script:Arm.Resources.ContainsKey($script:Server) | Should -BeFalse
            $script:Arm.Resources.ContainsKey($script:Pe) | Should -BeTrue
        }

        It 'finds the parent whatever the letter case of the id in the body, and writes the id that is stored' {
            Add-FakeArmParentEntry -Arm $script:Arm -Pattern '/privateEndpoints/' -Parent $script:PeParent -List 'privateEndpointConnections' -Entry $script:PeEntry
            $null = Invoke-Rest -Method PUT -Path $script:Server -Body @{ location = 'westus' }
            $null = Invoke-Rest -Method PUT -Path $script:Pe -Body (New-PeBody -Target @($script:Server.ToUpperInvariant()))
            @((Get-Properties -Id $script:Server).privateEndpointConnections)[0].id | Should -BeExactly "$script:Server/privateEndpointConnections/pe1-conn"
        }

        It 'adds the entry to a resource that existed before the run too' {
            Add-FakeArmParentEntry -Arm $script:Arm -Pattern '/privateEndpoints/' -Parent $script:PeParent -List 'privateEndpointConnections' -Entry $script:PeEntry
            $null = Add-FakeArmResource -Arm $script:Arm -Id $script:Server -Property @{ a = 1 } -Location 'westus'
            $null = Invoke-Rest -Method PUT -Path $script:Pe -Body (New-PeBody -Target @($script:Server))
            @((Get-Properties -Id $script:Server).privateEndpointConnections).Count | Should -Be 1
        }

        It 'applies to the children whose id matches, with the letter case ignored, and to no other' {
            Add-FakeArmParentEntry -Arm $script:Arm -Pattern '/PRIVATEENDPOINTS/pe1\z' -Parent $script:PeParent -List 'privateEndpointConnections' -Entry $script:PeEntry
            $null = Invoke-Rest -Method PUT -Path $script:Server -Body @{ location = 'westus' }
            $null = Invoke-Rest -Method PUT -Path "$script:Group/providers/Microsoft.Network/privateEndpoints/pe2" -Body (New-PeBody -Target @($script:Server))
            (Get-Properties -Id $script:Server).PSObject.Properties['privateEndpointConnections'] | Should -BeNullOrEmpty
            $null = Invoke-Rest -Method PUT -Path $script:Pe -Body (New-PeBody -Target @($script:Server))
            @((Get-Properties -Id $script:Server).privateEndpointConnections).Count | Should -Be 1
        }

        It 'replaces the entry that has the same id when the child is put again, and does not add an equal entry that has no id twice' {
            Add-FakeArmParentEntry -Arm $script:Arm -Pattern '/privateEndpoints/' -Parent $script:PeParent -List 'privateEndpointConnections' -Entry $script:PeEntry
            Add-FakeArmParentEntry -Arm $script:Arm -Pattern '/privateEndpoints/' -Parent $script:PeParent -List 'plain' -Entry ([ordered]@{ child = '{name}' })
            $null = Invoke-Rest -Method PUT -Path $script:Server -Body @{ location = 'westus' }
            $null = Invoke-Rest -Method PUT -Path $script:Pe -Body (New-PeBody -Target @($script:Server))
            $null = Invoke-Rest -Method PUT -Path $script:Pe -Body (New-PeBody -Target @($script:Server))
            $properties = Get-Properties -Id $script:Server
            @($properties.privateEndpointConnections).Count | Should -Be 1
            @($properties.plain).Count | Should -Be 1
            $null = Invoke-Rest -Method PUT -Path "$script:Group/providers/Microsoft.Network/privateEndpoints/pe2" -Body (New-PeBody -Target @($script:Server))
            $properties = Get-Properties -Id $script:Server
            @($properties.privateEndpointConnections).Count | Should -Be 2
            @($properties.plain).Count | Should -Be 2
            @($properties.plain)[1].child | Should -BeExactly 'pe2'
        }

        It 'runs over the texts of an array at the end of the path, and finds nothing in a text that stands where an array is expected' {
            Add-FakeArmParentEntry -Arm $script:Arm -Pattern '/privateEndpoints/' -Parent 'properties.targets[]' -List 'seen' -Entry ([ordered]@{ child = '{name}' })
            $null = Invoke-Rest -Method PUT -Path $script:Server -Body @{ location = 'westus' }
            $null = Invoke-Rest -Method PUT -Path $script:Server2 -Body @{ location = 'westus' }
            $null = Invoke-Rest -Method PUT -Path $script:Pe -Body @{ location = 'westus'; properties = @{ targets = @($script:Server, 5, $script:Server2) } }
            @((Get-Properties -Id $script:Server).seen).Count | Should -Be 1
            @((Get-Properties -Id $script:Server2).seen).Count | Should -Be 1
            $null = Invoke-Rest -Method PUT -Path "$script:Group/providers/Microsoft.Network/privateEndpoints/pe2" -Body @{ location = 'westus'; properties = @{ targets = $script:Server } }
            @((Get-Properties -Id $script:Server).seen).Count | Should -Be 1 -Because 'pe2 named the server in a text and not in a list, so nothing was added for it'
        }

        It 'replaces the entry of the same id that the parent already holds, with the letter case of the id ignored' {
            Add-FakeArmParentEntry -Arm $script:Arm -Pattern '/privateEndpoints/' -Parent $script:PeParent -List 'privateEndpointConnections' -Entry $script:PeEntry
            $pending = @(@{ id = "$($script:Server.ToUpperInvariant())/privateEndpointConnections/PE1-CONN"; properties = @{ privateLinkServiceConnectionState = @{ status = 'Pending' } } })
            $null = Invoke-Rest -Method PUT -Path $script:Server -Body @{ location = 'westus'; properties = @{ privateEndpointConnections = $pending } }
            $null = Invoke-Rest -Method PUT -Path $script:Pe -Body (New-PeBody -Target @($script:Server))
            $connections = @((Get-Properties -Id $script:Server).privateEndpointConnections)
            $connections.Count | Should -Be 1
            $connections[0].properties.privateLinkServiceConnectionState.status | Should -BeExactly 'Approved'
        }

        It 'leaves alone a member of the parent that is no list' {
            Add-FakeArmParentEntry -Arm $script:Arm -Pattern '/privateEndpoints/' -Parent $script:PeParent -List 'privateEndpointConnections' -Entry $script:PeEntry
            $null = Invoke-Rest -Method PUT -Path $script:Server -Body @{ location = 'westus'; properties = @{ privateEndpointConnections = 'none' } }
            $null = Invoke-Rest -Method PUT -Path $script:Pe -Body (New-PeBody -Target @($script:Server))
            (Get-Properties -Id $script:Server).privateEndpointConnections | Should -BeExactly 'none'
        }

        It 'adds nothing when the body does not carry what the path says: no member, a null, a number, a text that is no id, or no array' {
            Add-FakeArmParentEntry -Arm $script:Arm -Pattern '/privateEndpoints/' -Parent $script:PeParent -List 'seen' -Entry ([ordered]@{ child = '{name}' })
            $null = Invoke-Rest -Method PUT -Path $script:Server -Body @{ location = 'westus' }
            $bodies = @(
                @{ location = 'westus' }
                @{ location = 'westus'; properties = @{ privateLinkServiceConnections = $null } }
                @{ location = 'westus'; properties = @{ privateLinkServiceConnections = 'x' } }
                @{ location = 'westus'; properties = @{ privateLinkServiceConnections = @{ properties = @{ privateLinkServiceId = $script:Server } } } }
                @{ location = 'westus'; properties = @{ privateLinkServiceConnections = @(@{ properties = @{ privateLinkServiceId = 5 } }, @{ properties = @{ privateLinkServiceId = $null } }, @{ properties = @{ privateLinkServiceId = '' } }, @{ properties = @{ privateLinkServiceId = '/not/stored' } }, 'x', 7) } }
            )
            foreach ($body in $bodies) { $null = Invoke-Rest -Method PUT -Path $script:Pe -Body $body }
            (Get-Properties -Id $script:Server).PSObject.Properties['seen'] | Should -BeNullOrEmpty
        }

        It 'applies to a PUT whose answer was lost' {
            Add-FakeArmParentEntry -Arm $script:Arm -Pattern '/privateEndpoints/' -Parent $script:PeParent -List 'privateEndpointConnections' -Entry $script:PeEntry
            $null = Invoke-Rest -Method PUT -Path $script:Server -Body @{ location = 'westus' }
            Add-FakeArmFault -Arm $script:Arm -Method PUT -Pattern 'privateEndpoints/pe1\?' -Status 0 -AfterEffect -Times 1
            $null = Get-Failure { Invoke-Rest -Method PUT -Path $script:Pe -Body (New-PeBody -Target @($script:Server)) }
            @((Get-Properties -Id $script:Server).privateEndpointConnections).Count | Should -Be 1
        }

        It 'keeps the entry of a child that is removed again, which is a limit that the README says' {
            Add-FakeArmParentEntry -Arm $script:Arm -Pattern '/privateEndpoints/' -Parent $script:PeParent -List 'privateEndpointConnections' -Entry $script:PeEntry
            $null = Invoke-Rest -Method PUT -Path $script:Server -Body @{ location = 'westus' }
            $null = Invoke-Rest -Method PUT -Path $script:Pe -Body (New-PeBody -Target @($script:Server))
            $null = Invoke-Rest -Method DELETE -Path $script:Pe
            $script:Arm.Resources.ContainsKey($script:Pe) | Should -BeFalse
            @((Get-Properties -Id $script:Server).privateEndpointConnections).Count | Should -Be 1
        }

        It 'gives each parent that the body names an entry with its own id, and does not apply to a PATCH of the child' {
            Add-FakeArmParentEntry -Arm $script:Arm -Pattern '/privateEndpoints/' -Parent $script:PeParent -List 'privateEndpointConnections' -Entry $script:PeEntry
            $null = Invoke-Rest -Method PUT -Path $script:Server -Body @{ location = 'westus' }
            $null = Invoke-Rest -Method PUT -Path $script:Server2 -Body @{ location = 'westus' }
            $null = Invoke-Rest -Method PUT -Path $script:Pe -Body (New-PeBody -Target @($script:Server))
            $null = Invoke-Rest -Method PATCH -Path $script:Pe -Body (New-PeBody -Target @($script:Server2))
            (Get-Properties -Id $script:Server2).PSObject.Properties['privateEndpointConnections'] | Should -BeNullOrEmpty
            $null = Invoke-Rest -Method PUT -Path $script:Pe -Body (New-PeBody -Target @($script:Server, $script:Server2))
            @((Get-Properties -Id $script:Server).privateEndpointConnections)[0].id | Should -BeExactly "$script:Server/privateEndpointConnections/pe1-conn"
            @((Get-Properties -Id $script:Server2).privateEndpointConnections)[0].id | Should -BeExactly "$script:Server2/privateEndpointConnections/pe1-conn"
        }
    }

    Context 'the entry that a child adds to the parent that it names (the reader)' {

        It 'reads the entries: the pattern, the path, the list and the entry as JSON that keeps its order' {
            $read = Get-Model -Model '{ "parentEntries": [ { "pattern": "/privateEndpoints/[^/]+\\z", "parent": "properties.privateLinkServiceConnections[].properties.privateLinkServiceId", "list": "privateEndpointConnections", "entry": { "id": "{parent}/privateEndpointConnections/{name}", "properties": { "privateEndpoint": { "id": "{id}" }, "privateLinkServiceConnectionState": { "status": "Approved" } } } } ] }'
            @($read.Problem) | Should -BeNullOrEmpty
            @($read.Model.ParentEntries).Count | Should -Be 1
            $entry = $read.Model.ParentEntries[0]
            $entry.Pattern | Should -BeExactly '/privateEndpoints/[^/]+\z'
            $entry.Parent | Should -BeExactly 'properties.privateLinkServiceConnections[].properties.privateLinkServiceId'
            $entry.List | Should -BeExactly 'privateEndpointConnections'
            @($entry.Entry.Keys) | Should -Be @('id', 'properties')
            $entry.Entry.properties.privateLinkServiceConnectionState.status | Should -BeExactly 'Approved'
        }

        It 'reads a model that says nothing of them, and one that says an empty list, as having none' {
            @((Get-Model -Model '{}').Model.ParentEntries).Count | Should -Be 0
            $empty = Get-Model -Model '{ "parentEntries": [] }'
            @($empty.Problem) | Should -BeNullOrEmpty
            @($empty.Model.ParentEntries).Count | Should -Be 0
        }

        It 'accepts the tokens that it offers, among them parent and parentName, a text as the entry and a path of eight names' {
            foreach ($entry in @('"{id}|{name}|{group}|{subscription}|{scope}|{location}|{parent}|{parentName}"', '{ "a": [ "{parentName}" ] }', '[ 1, 2 ]', '5', 'true')) {
                @((Get-Model -Model ('{ "parentEntries": [ { "pattern": "/x", "parent": "a", "list": "l", "entry": ' + $entry + ' } ] }')).Problem) | Should -BeNullOrEmpty
            }
            @((Get-Model -Model '{ "parentEntries": [ { "pattern": "/x", "parent": "a.b.c.d.e.f.g[].h", "list": "l", "entry": {} } ] }').Problem) | Should -BeNullOrEmpty
        }

        It 'refuses what is wrong with it and names where: <Name>' -ForEach @(
            @{ Name = 'a list that is no array'; Model = '{ "parentEntries": {} }'; Expect = 'model.parentEntries is not an array' }
            @{ Name = 'an entry that is no object'; Model = '{ "parentEntries": [ 1 ] }'; Expect = 'model.parentEntries[0] is not an object' }
            @{ Name = 'an entry with an unknown member'; Model = '{ "parentEntries": [ { "pattern": "/x", "parent": "a", "list": "l", "entry": {}, "lists": "x" } ] }'; Expect = 'model.parentEntries[0] has the member lists, which is none of: pattern, parent, list, entry' }
            @{ Name = 'an entry with no pattern'; Model = '{ "parentEntries": [ { "parent": "a", "list": "l", "entry": {} } ] }'; Expect = 'model.parentEntries[0].pattern is missing' }
            @{ Name = 'a pattern that is no regular expression'; Model = '{ "parentEntries": [ { "pattern": "[", "parent": "a", "list": "l", "entry": {} } ] }'; Expect = 'model.parentEntries[0].pattern is missing or is not a regular expression' }
            @{ Name = 'no path'; Model = '{ "parentEntries": [ { "pattern": "/x", "list": "l", "entry": {} } ] }'; Expect = 'model.parentEntries[0].parent is missing or is not a path in the body' }
            @{ Name = 'a path that is no text'; Model = '{ "parentEntries": [ { "pattern": "/x", "parent": 1, "list": "l", "entry": {} } ] }'; Expect = 'model.parentEntries[0].parent is missing or is not a path in the body' }
            @{ Name = 'an empty path'; Model = '{ "parentEntries": [ { "pattern": "/x", "parent": "", "list": "l", "entry": {} } ] }'; Expect = 'model.parentEntries[0].parent is missing or is not a path in the body' }
            @{ Name = 'a path with an empty segment'; Model = '{ "parentEntries": [ { "pattern": "/x", "parent": "a..b", "list": "l", "entry": {} } ] }'; Expect = 'model.parentEntries[0].parent is missing or is not a path in the body' }
            @{ Name = 'a path with a dash'; Model = '{ "parentEntries": [ { "pattern": "/x", "parent": "a-b", "list": "l", "entry": {} } ] }'; Expect = 'model.parentEntries[0].parent is missing or is not a path in the body' }
            @{ Name = 'a path with a segment that starts with a digit'; Model = '{ "parentEntries": [ { "pattern": "/x", "parent": "a.1b", "list": "l", "entry": {} } ] }'; Expect = 'model.parentEntries[0].parent is missing or is not a path in the body' }
            @{ Name = 'a path with brackets that hold something'; Model = '{ "parentEntries": [ { "pattern": "/x", "parent": "a[0].b", "list": "l", "entry": {} } ] }'; Expect = 'model.parentEntries[0].parent is missing or is not a path in the body' }
            @{ Name = 'a path with two pairs of brackets in one segment'; Model = '{ "parentEntries": [ { "pattern": "/x", "parent": "a[][]", "list": "l", "entry": {} } ] }'; Expect = 'model.parentEntries[0].parent is missing or is not a path in the body' }
            @{ Name = 'a path of nine segments'; Model = '{ "parentEntries": [ { "pattern": "/x", "parent": "a.b.c.d.e.f.g.h.i", "list": "l", "entry": {} } ] }'; Expect = 'model.parentEntries[0].parent is missing or is not a path in the body' }
            @{ Name = 'no list'; Model = '{ "parentEntries": [ { "pattern": "/x", "parent": "a", "entry": {} } ] }'; Expect = 'model.parentEntries[0].list is missing or is not the name of a member of the properties of the parent' }
            @{ Name = 'a list with a dot'; Model = '{ "parentEntries": [ { "pattern": "/x", "parent": "a", "list": "a.b", "entry": {} } ] }'; Expect = 'model.parentEntries[0].list is missing or is not the name of a member of the properties of the parent' }
            @{ Name = 'a list that is no text'; Model = '{ "parentEntries": [ { "pattern": "/x", "parent": "a", "list": 1, "entry": {} } ] }'; Expect = 'model.parentEntries[0].list is missing or is not the name of a member of the properties of the parent' }
            @{ Name = 'no entry'; Model = '{ "parentEntries": [ { "pattern": "/x", "parent": "a", "list": "l" } ] }'; Expect = 'model.parentEntries[0].entry is missing or null' }
            @{ Name = 'an entry that is null'; Model = '{ "parentEntries": [ { "pattern": "/x", "parent": "a", "list": "l", "entry": null } ] }'; Expect = 'model.parentEntries[0].entry is missing or null' }
            @{ Name = 'a token that is not offered'; Model = '{ "parentEntries": [ { "pattern": "/x", "parent": "a", "list": "l", "entry": { "a": "{prent}" } } ] }'; Expect = 'model.parentEntries[0].entry uses the token {prent}, which is none of: id, name, group, subscription, scope, location, parent, parentName' }
            @{ Name = 'a token that is not offered, deep in the entry'; Model = '{ "parentEntries": [ { "pattern": "/x", "parent": "a", "list": "l", "entry": { "a": [ { "b": "{x}" } ] } } ] }'; Expect = 'uses the token {x}' }
            @{ Name = 'a time token'; Model = '{ "parentEntries": [ { "pattern": "/x", "parent": "a", "list": "l", "entry": { "a": "{{now}}" } } ] }'; Expect = 'model.parentEntries[0].entry holds a time token' }
        ) {
            $read = Get-Model -Model $Model
            ($read.Problem -join ' | ') | Should -BeLike "*$([WildcardPattern]::Escape($Expect))*"
            @($read.Model.ParentEntries).Count | Should -Be 0 -Because 'an entry with a problem is left out'
        }

        It 'accepts fifty entries and refuses the fifty-first' {
            $entries = @(1..50 | ForEach-Object { '{ "pattern": "/x' + $_ + '", "parent": "a", "list": "l", "entry": {} }' }) -join ', '
            @((Get-Model -Model ('{ "parentEntries": [ ' + $entries + ' ] }')).Problem) | Should -BeNullOrEmpty
            $tooMany = @(1..51 | ForEach-Object { '{ "pattern": "/x' + $_ + '", "parent": "a", "list": "l", "entry": {} }' }) -join ', '
            ((Get-Model -Model ('{ "parentEntries": [ ' + $tooMany + ' ] }')).Problem -join ' | ') | Should -BeLike '*model.parentEntries holds more than 50 entries*'
        }
    }

    Context 'the listing of an extension collection from the stored children (the fake)' {

        It 'lists the stored resources whose id is the path and one segment, and no other: not one below those, one beside the collection or one of another scope' {
            Add-FakeArmListCollection -Arm $script:Arm -Pattern '/providers/Microsoft\.Authorization/roleAssignments\z'
            $collection = "$script:Cluster/providers/Microsoft.Authorization/roleAssignments"
            $null = Invoke-Rest -Method PUT -Path "$collection/ra-1" -Body @{ properties = @{ principalId = 'p1' } }
            $null = Invoke-Rest -Method PUT -Path "$collection/ra-2" -Body @{ properties = @{ principalId = 'p2' } }
            $null = Invoke-Rest -Method PUT -Path "$collection/ra-1/deeper/x" -Body @{ properties = @{ principalId = 'deeper' } }
            $null = Invoke-Rest -Method PUT -Path "$script:Cluster/providers/Microsoft.Authorization/roleDefinitions/rd-1" -Body @{ properties = @{ principalId = 'beside' } }
            $null = Invoke-Rest -Method PUT -Path "$script:Server/providers/Microsoft.Authorization/roleAssignments/ra-3" -Body @{ properties = @{ principalId = 'elsewhere' } }
            $answer = Invoke-Rest -Method GET -Path $collection
            @($answer.value).Count | Should -Be 2
            @($answer.value.id | Sort-Object) | Should -Be @("$collection/ra-1", "$collection/ra-2")
            @($answer.value[0].PSObject.Properties.Name) | Should -Be @('id', 'name', 'properties', 'systemData') -Because 'each is shown as a read of it shows it'
            @($answer.value.properties.principalId | Sort-Object) | Should -Be @('p1', 'p2')
        }

        It 'answers an empty list, and not a 404, when nothing is stored below the path' {
            Add-FakeArmListCollection -Arm $script:Arm -Pattern '/providers/Microsoft\.Authorization/roleAssignments\z'
            $answer = Invoke-Rest -Method GET -Path "$script:Cluster/providers/Microsoft.Authorization/roleAssignments"
            $answer.PSObject.Properties['value'] | Should -Not -BeNullOrEmpty
            @($answer.value).Count | Should -Be 0
        }

        It 'is a 404, as before, for a fake that was given no entry, for a collection that no entry matches and for a resource that is not stored' {
            $collection = "$script:Cluster/providers/Microsoft.Authorization/roleAssignments"
            $null = Invoke-Rest -Method PUT -Path "$collection/ra-1" -Body @{ properties = @{ principalId = 'p1' } }
            (Get-Failure { Invoke-Rest -Method GET -Path $collection }).Exception.StatusCode | Should -Be 404
            Add-FakeArmListCollection -Arm $script:Arm -Pattern '/providers/Microsoft\.Authorization/roleAssignments\z'
            (Get-Failure { Invoke-Rest -Method GET -Path "$script:Cluster/providers/Microsoft.Authorization/roleDefinitions" }).Exception.StatusCode | Should -Be 404
            (Get-Failure { Invoke-Rest -Method GET -Path "$collection/ra-9" }).Exception.StatusCode | Should -Be 404 -Because 'a resource that is not stored is no collection'
            @((Invoke-Rest -Method GET -Path $collection).value).Count | Should -Be 1
        }

        It 'lets a canned read of the path win over the listing' {
            Add-FakeArmListCollection -Arm $script:Arm -Pattern '/providers/Microsoft\.Authorization/roleAssignments\z'
            $collection = "$script:Cluster/providers/Microsoft.Authorization/roleAssignments"
            $null = Invoke-Rest -Method PUT -Path "$collection/ra-1" -Body @{ properties = @{ principalId = 'p1' } }
            Add-FakeArmResponse -Arm $script:Arm -Method GET -Pattern '/roleAssignments\?' -Body '{ "value": [ { "id": "canned" } ] }'
            @((Invoke-Rest -Method GET -Path $collection).value.id) | Should -Be @('canned')
        }

        It 'ignores the letter case of the path, in the pattern and in the ids' {
            Add-FakeArmListCollection -Arm $script:Arm -Pattern '/PROVIDERS/MICROSOFT\.AUTHORIZATION/ROLEASSIGNMENTS\z'
            $collection = "$script:Cluster/providers/Microsoft.Authorization/roleAssignments"
            $null = Invoke-Rest -Method PUT -Path "$collection/ra-1" -Body @{ properties = @{ principalId = 'p1' } }
            @((Invoke-Rest -Method GET -Path $collection).value).Count | Should -Be 1 -Because 'the pattern is in capitals and the path is not'
            @((Invoke-Rest -Method GET -Path $collection.ToUpperInvariant()).value).Count | Should -Be 1 -Because 'the ids that are stored are not in capitals and the path is'
        }

        It 'lists the resources that exist before the run and the resources that a PUT made, alike, with the members that the service added' {
            Add-FakeArmListCollection -Arm $script:Arm -Pattern '/providers/Microsoft\.Authorization/roleAssignments\z'
            Add-FakeArmDefault -Arm $script:Arm -Pattern '/roleAssignments/[^/]+\z' -Set @(@{ Path = @('properties', 'scope'); Value = '{scope}' })
            $collection = "$script:Cluster/providers/Microsoft.Authorization/roleAssignments"
            $null = Add-FakeArmResource -Arm $script:Arm -Id "$collection/ra-old" -Property @{ principalId = 'old' }
            $null = Invoke-Rest -Method PUT -Path "$collection/ra-new" -Body @{ properties = @{ principalId = 'new' } }
            $answer = Invoke-Rest -Method GET -Path $collection
            @($answer.value.properties.principalId | Sort-Object) | Should -Be @('new', 'old')
            $new = @($answer.value | Where-Object { $_.name -ceq 'ra-new' })[0]
            $new.properties.scope | Should -BeExactly $script:Cluster
        }

        It 'does not change the listings that the fake already answered: the resources of a group, the children of a stored resource and a type of a group' {
            Add-FakeArmListCollection -Arm $script:Arm -Pattern '/resources\z'
            Add-FakeArmListCollection -Arm $script:Arm -Pattern '/databases\z'
            $script:Arm.ListTypes = $true
            $null = Invoke-Rest -Method PUT -Path $script:Server -Body @{ location = 'westus' }
            $null = Invoke-Rest -Method PUT -Path $script:Db -Body @{ location = 'westus' }
            @((Invoke-Rest -Method GET -Path "$script:Group/resources").value.id) | Should -Be @($script:Server, $script:Db)
            @((Invoke-Rest -Method GET -Path "$script:Server/databases").value.id) | Should -Be @($script:Db)
            @((Invoke-Rest -Method GET -Path "$script:Group/providers/Microsoft.Sql/servers").value.id) | Should -Be @($script:Server)
        }
    }

    Context 'the listing of an extension collection (the reader)' {

        It 'reads the patterns in order' {
            $read = Get-Model -Model '{ "listCollections": [ "/providers/Microsoft\\.Authorization/roleAssignments\\z", "/privateEndpointConnections\\z" ] }'
            @($read.Problem) | Should -BeNullOrEmpty
            @($read.Model.ListCollections).Count | Should -Be 2
            $read.Model.ListCollections[0] | Should -BeExactly '/providers/Microsoft\.Authorization/roleAssignments\z'
            $read.Model.ListCollections[1] | Should -BeExactly '/privateEndpointConnections\z'
        }

        It 'reads a model that says nothing of it, and one that says an empty list, as having none' {
            @((Get-Model -Model '{}').Model.ListCollections).Count | Should -Be 0
            $empty = Get-Model -Model '{ "listCollections": [] }'
            @($empty.Problem) | Should -BeNullOrEmpty
            @($empty.Model.ListCollections).Count | Should -Be 0
        }

        It 'refuses what is wrong with it and names where, and keeps the patterns that are right: <Name>' -ForEach @(
            @{ Name = 'a list that is no array'; Model = '{ "listCollections": {} }'; Expect = 'model.listCollections is not an array'; Kept = 0 }
            @{ Name = 'a pattern that is no text'; Model = '{ "listCollections": [ 1 ] }'; Expect = 'model.listCollections[0] is not a regular expression'; Kept = 0 }
            @{ Name = 'a pattern that is no regular expression'; Model = '{ "listCollections": [ "/x\\z", "(" ] }'; Expect = 'model.listCollections[1] is not a regular expression'; Kept = 1 }
            @{ Name = 'a pattern that is empty'; Model = '{ "listCollections": [ "" ] }'; Expect = 'model.listCollections[0] is not a regular expression'; Kept = 0 }
        ) {
            $read = Get-Model -Model $Model
            ($read.Problem -join ' | ') | Should -BeLike "*$([WildcardPattern]::Escape($Expect))*"
            @($read.Model.ListCollections).Count | Should -Be $Kept
        }

        It 'accepts fifty patterns and refuses the fifty-first' {
            $patterns = @(1..50 | ForEach-Object { '"/x' + $_ + '\\z"' }) -join ', '
            @((Get-Model -Model ('{ "listCollections": [ ' + $patterns + ' ] }')).Problem) | Should -BeNullOrEmpty
            $tooMany = @(1..51 | ForEach-Object { '"/x' + $_ + '\\z"' }) -join ', '
            ((Get-Model -Model ('{ "listCollections": [ ' + $tooMany + ' ] }')).Problem -join ' | ') | Should -BeLike '*model.listCollections holds more than 50 entries*'
        }
    }

    Context 'the fake of a scenario that declares the members' {

        It 'builds the stamps and the defaults into the fake in the order of the lists, and none for a model that declares none' {
            $arm = New-ServiceArm -Model '{ "provisioningState": "Ready", "provisioningStateMember": "state", "provisioningStates": [ { "pattern": "/databases/[^/]+\\z", "member": "status", "value": "Online" }, { "pattern": "/privateEndpoints/[^/]+\\z", "value": "Succeeded" } ], "serviceDefaults": [ { "pattern": "/servers/[^/]+\\z", "set": { "properties.network.publicNetworkAccess": "Disabled" } } ] }'
            $arm.PutStamps.Count | Should -Be 2
            $arm.PutStamps[0].Pattern | Should -BeExactly '/databases/[^/]+\z'
            $arm.PutStamps[0].Member | Should -BeExactly 'status'
            $arm.PutStamps[1].Member | Should -BeExactly 'provisioningState'
            $arm.PutStamp.Member | Should -BeExactly 'state'
            $arm.ServiceDefaults.Count | Should -Be 1
            @($arm.ServiceDefaults[0].Set[0].Path) | Should -Be @('properties', 'network', 'publicNetworkAccess')
            $none = New-ServiceArm -Model '{ "provisioningState": "Ready" }'
            $none.PutStamps.Count | Should -Be 0
            $none.ServiceDefaults.Count | Should -Be 0
        }

        It 'answers a PUT of such a scenario with what the members say, through the real wrapper' {
            $arm = New-ServiceArm -Model '{ "provisioningState": "Ready", "provisioningStateMember": "state", "provisioningStates": [ { "pattern": "/databases/[^/]+\\z", "member": "status", "value": "Online" }, { "pattern": "/privateEndpoints/[^/]+\\z", "value": "Succeeded" } ], "serviceDefaults": [ { "pattern": "/servers/[^/]+\\z", "set": { "properties.network.publicNetworkAccess": "Disabled" } } ] }'
            $script:Arm = $arm
            Install-FakeArm -Arm $arm
            foreach ($id in @($script:Server, $script:Db, $script:Pe)) { $null = Invoke-Rest -Method PUT -Path $id -Body @{ location = 'westus'; properties = @{ a = 1 } } }
            $server = Get-Properties -Id $script:Server
            $server.state | Should -BeExactly 'Ready'
            $server.network.publicNetworkAccess | Should -BeExactly 'Disabled'
            $db = Get-Properties -Id $script:Db
            $db.state | Should -BeExactly 'Ready'
            $db.status | Should -BeExactly 'Online'
            $db.PSObject.Properties.Name | Should -Not -Contain 'network'
            $pe = Get-Properties -Id $script:Pe
            $pe.state | Should -BeExactly 'Ready'
            $pe.provisioningState | Should -BeExactly 'Succeeded'
        }

        It 'builds the echo into the fake in the order of the list and answers a PUT with it through the real wrapper' {
            $arm = New-ServiceArm -Model '{ "echo": [ { "pattern": "/managedClusters/[^/]+\\z", "members": [ "sku", "identity" ], "principalId": "33333333-3333-3333-3333-333333333333" }, { "pattern": "/x\\z", "members": [ "kind" ] } ] }'
            $arm.Echo.Count | Should -Be 2
            $arm.Echo[0].Pattern | Should -BeExactly '/managedClusters/[^/]+\z'
            @($arm.Echo[0].Member) | Should -Be @('sku', 'identity')
            $arm.Echo[0].PrincipalId | Should -BeExactly $script:Principal
            $arm.Echo[1].PrincipalId | Should -BeNullOrEmpty
            (New-ServiceArm -Model '{ "provisioningState": "Ready" }').Echo.Count | Should -Be 0
            $script:Arm = $arm
            Install-FakeArm -Arm $arm
            $null = Invoke-Rest -Method PUT -Path $script:Cluster -Body @{ location = 'westus'; identity = @{ type = 'SystemAssigned' }; sku = @{ name = 'Base' } }
            $answer = Invoke-Rest -Method GET -Path $script:Cluster
            @($answer.PSObject.Properties.Name) | Should -Be @('id', 'name', 'sku', 'identity', 'properties', 'systemData')
            $answer.identity.principalId | Should -BeExactly $script:Principal
        }

        It 'builds the parent entries into the fake in the order of the list and adds the entry through the real wrapper' {
            $arm = New-ServiceArm -Model '{ "parentEntries": [ { "pattern": "/privateEndpoints/[^/]+\\z", "parent": "properties.privateLinkServiceConnections[].properties.privateLinkServiceId", "list": "privateEndpointConnections", "entry": { "id": "{parent}/privateEndpointConnections/{name}", "properties": { "privateEndpoint": { "id": "{id}" } } } }, { "pattern": "/x\\z", "parent": "a", "list": "l", "entry": 1 } ] }'
            $arm.ParentEntries.Count | Should -Be 2
            $arm.ParentEntries[0].Pattern | Should -BeExactly '/privateEndpoints/[^/]+\z'
            $arm.ParentEntries[0].Parent | Should -BeExactly 'properties.privateLinkServiceConnections[].properties.privateLinkServiceId'
            $arm.ParentEntries[0].List | Should -BeExactly 'privateEndpointConnections'
            $arm.ParentEntries[1].Entry | Should -Be 1
            (New-ServiceArm -Model '{ "provisioningState": "Ready" }').ParentEntries.Count | Should -Be 0
            $script:Arm = $arm
            Install-FakeArm -Arm $arm
            $null = Invoke-Rest -Method PUT -Path $script:Server -Body @{ location = 'westus' }
            $null = Invoke-Rest -Method PUT -Path $script:Pe -Body (New-PeBody -Target @($script:Server))
            $connection = @((Get-Properties -Id $script:Server).privateEndpointConnections)[0]
            $connection.id | Should -BeExactly "$script:Server/privateEndpointConnections/pe1"
            $connection.properties.privateEndpoint.id | Should -BeExactly $script:Pe
        }

        It 'builds the listed collections into the fake in the order of the list and lists them through the real wrapper' {
            $arm = New-ServiceArm -Model '{ "listCollections": [ "/providers/Microsoft\\.Authorization/roleAssignments\\z", "/x\\z" ] }'
            $arm.ListCollections.Count | Should -Be 2
            $arm.ListCollections[0] | Should -BeExactly '/providers/Microsoft\.Authorization/roleAssignments\z'
            $arm.ListCollections[1] | Should -BeExactly '/x\z'
            (New-ServiceArm -Model '{ "provisioningState": "Ready" }').ListCollections.Count | Should -Be 0
            $script:Arm = $arm
            Install-FakeArm -Arm $arm
            $collection = "$script:Cluster/providers/Microsoft.Authorization/roleAssignments"
            $null = Invoke-Rest -Method PUT -Path "$collection/ra-1" -Body @{ properties = @{ principalId = 'p1' } }
            @((Invoke-Rest -Method GET -Path $collection).value.id) | Should -Be @("$collection/ra-1")
        }

        It 'reports the problems of the members as problems of the fixture' {
            $scenario = '{ "provider": { "kind": "native" }, "model": { "provisioningStates": [ { "pattern": "/d", "value": "no good" } ], "serviceDefaults": [ { "pattern": "/x", "set": { "tags.a": 1 } } ], "echo": [ { "pattern": "/x", "members": [ "tags" ] } ], "parentEntries": [ { "pattern": "/x", "parent": "a-b", "list": "l", "entry": {} } ], "listCollections": [ 1 ] } }'
            $problems = @((Import-SuiteFixture -FixtureDir (New-FixtureDir -Scenario $scenario)).Problems) -join ' | '
            $problems | Should -BeLike ('*' + [WildcardPattern]::Escape('model.provisioningStates[0].value is not a state name') + '*')
            $problems | Should -BeLike ('*' + [WildcardPattern]::Escape('model.serviceDefaults[0].set.tags.a starts with tags') + '*')
            $problems | Should -BeLike ('*' + [WildcardPattern]::Escape('model.echo[0].members[0] is not one of') + '*')
            $problems | Should -BeLike ('*' + [WildcardPattern]::Escape('model.parentEntries[0].parent is missing or is not a path') + '*')
            $problems | Should -BeLike ('*' + [WildcardPattern]::Escape('model.listCollections[0] is not a regular expression') + '*')
        }
    }
}
