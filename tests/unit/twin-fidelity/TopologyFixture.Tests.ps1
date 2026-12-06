#Requires -Version 7.4
#Requires -Modules Pester

# ConvertTo-RedactedTopologyFixture, Assert-RedactedTopologyFixture, Get-JsonKeyPath and Compare-JsonKeyPaths of
# tests/twin-fidelity/_common.ps1. Offline: every document here is made up in the test (the names are invented, the addresses are documentation
# ranges) and nothing is written but under $TestDrive.
# What it guards: the wrapper replaces the names of networks, subnets, security groups, route tables, private DNS zones, identities, virtual
# machines, network interfaces, private endpoints and groups, and the name of a resource in any id, with stable placeholders such as vnet-1 (the same
# name always gets the same one, in any letter case, in every document that shares a registry, numbered in the order of first appearance), empties
# tags and descriptions, keeps the words of the API (the four platform subnet names, the resource types, the enumerations), and then hands the text to
# the shared redactor, which replaces GUIDs, addresses and hosts and throws for what it cannot replace; it is stable (its output redacted again is
# the same) and the registry never reaches the output. Assert-RedactedTopologyFixture is the gate form: it throws, naming a class and never a value,
# when redacting a document would change it. Compare-JsonKeyPaths compares two documents by property key path, because the redactor replaces values.

BeforeDiscovery {
    $script:PlatformSubnetCase = @(
        @{ Name = 'GatewaySubnet' }
        @{ Name = 'AzureFirewallSubnet' }
        @{ Name = 'AzureFirewallManagementSubnet' }
        @{ Name = 'AzureBastionSubnet' }
    )
    $script:PlantedCase = @(
        @{ Case = 'a subscription id'; Class = 'GUID'; Find = '"location": "westus"'; Replace = '"location": "westus", "subscriptionId": "00000000-0000-0000-0000-000000000003"' }
        @{ Case = 'a tenant id'; Class = 'GUID'; Find = '"location": "westus"'; Replace = '"location": "westus", "tenantId": "00000000-0000-0000-0000-000000000004"' }
        @{ Case = 'an azure.com host name'; Class = 'Azure or Microsoft host'; Find = '"location": "westus"'; Replace = '"location": "westus", "endpoint": "contoso.azure.com"' }
        @{ Case = 'a windows.net host name'; Class = 'Azure or Microsoft host'; Find = '"location": "westus"'; Replace = '"location": "westus", "endpoint": "acct.blob.core.windows.net"' }
        @{ Case = 'an IPv4 address'; Class = 'IPv4 address'; Find = '"location": "westus"'; Replace = '"location": "westus", "address": "10.20.0.4"' }
        @{ Case = 'an address that is not a documentation address'; Class = 'IPv4 address'; Find = '"location": "westus"'; Replace = '"location": "westus", "address": "192.0.20.1"' }
        @{ Case = 'an email address'; Class = 'email address'; Find = '"location": "westus"'; Replace = '"location": "westus", "contact": "alice@contoso.com"' }
        @{ Case = 'a network name'; Class = 'resource name'; Find = '"name": "vnet-1"'; Replace = '"name": "vnet-contoso-prod"' }
        @{ Case = 'a subnet name'; Class = 'resource name'; Find = '"name": "subnet-1"'; Replace = '"name": "snet-payroll"' }
        @{ Case = 'an identity name'; Class = 'resource name'; Find = '"name": "id-1"'; Replace = '"name": "id-contoso-backup"' }
        @{ Case = 'a security group name'; Class = 'resource name'; Find = '"name": "nsg-1"'; Replace = '"name": "nsg-payroll"' }
        @{ Case = 'a virtual machine name'; Class = 'resource name'; Find = '"name": "vm-1"'; Replace = '"name": "vm-sql-prod"' }
        @{ Case = 'a resource group name'; Class = 'resource name'; Find = '"resourceGroup": "rg-1"'; Replace = '"resourceGroup": "rg-contoso-prod"' }
        @{ Case = 'a tag'; Class = 'resource name'; Find = '"tags": {}'; Replace = '"tags": { "owner": "ops" }' }
        @{ Case = 'a description'; Class = 'resource name'; Find = '"description": ""'; Replace = '"description": "Allow the payroll team"' }
        # A plain value under a member that holds free text or a secret is refused whatever it looks like (three probes).
        @{ Case = 'a name under displayName'; Class = 'resource name'; Find = '"description": ""'; Replace = '"description": "", "displayName": "prod-payroll-vnet"' }
        @{ Case = 'a password under adminPassword'; Class = 'resource name'; Find = '"kind": "userAssigned"'; Replace = '"kind": "userAssigned", "adminPassword": "Sup3rS3cretValue9"' }
        @{ Case = 'a value under customData'; Class = 'resource name'; Find = '"kind": "userAssigned"'; Replace = '"kind": "userAssigned", "customData": "IyEvYmluL2Jhc2g="' }
        @{ Case = 'a value under a member called sshKeyData'; Class = 'resource name'; Find = '"kind": "userAssigned"'; Replace = '"kind": "userAssigned", "sshKeyData": "AAAAB3Nza"' }
        # A key that is a resource id with a name, a GUID, a host or an address.
        @{ Case = 'a key that is a resource id with a group and a name'; Class = 'resource name'; Find = '"kind": "userAssigned"'; Replace = '"kind": "userAssigned", "userAssignedIdentities": { "/subscriptions/<guid-1>/resourceGroups/rg-contoso-prod/providers/Microsoft.ManagedIdentity/userAssignedIdentities/id-contoso-backup": {} }' }
        @{ Case = 'a key that is a GUID'; Class = 'GUID'; Find = '"kind": "userAssigned"'; Replace = '"kind": "userAssigned", "map": { "00000000-0000-0000-0000-000000000003": {} }' }
        @{ Case = 'a key that is an azure.com host name'; Class = 'Azure or Microsoft host'; Find = '"kind": "userAssigned"'; Replace = '"kind": "userAssigned", "map": { "contoso.azure.com": 1 }' }
        @{ Case = 'a key that is an IPv4 address'; Class = 'IPv4 address'; Find = '"kind": "userAssigned"'; Replace = '"kind": "userAssigned", "map": { "10.20.0.4": 1 }' }
    )
}

BeforeAll {
    $script:RepoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..' '..' '..')).Path
    $script:CommonPath = Join-Path $script:RepoRoot 'tests' 'twin-fidelity' '_common.ps1'
    $script:ModulesBefore = @(Get-Module -All | ForEach-Object { $_.Name })
    . $script:CommonPath

    $script:Sub = '00000000-0000-0000-0000-000000000003'
    $script:Group = 'rg-contoso-prod'

    # Resource Graph rows in the shape of the answer, with the names that must not survive. Two networks, so that the numbering shows.
    function Get-LiveTopologyText {
        $vnet = "/subscriptions/$script:Sub/resourceGroups/$script:Group/providers/Microsoft.Network/virtualNetworks/vnet-contoso-prod"
        $hub = "/subscriptions/$script:Sub/resourceGroups/rg-hub-prod/providers/Microsoft.Network/virtualNetworks/vnet-hub-prod"
        $nsg = "/subscriptions/$script:Sub/resourceGroups/$script:Group/providers/Microsoft.Network/networkSecurityGroups/nsg-payroll"
        $rt = "/subscriptions/$script:Sub/resourceGroups/$script:Group/providers/Microsoft.Network/routeTables/rt-payroll"
        $zone = "/subscriptions/$script:Sub/resourceGroups/$script:Group/providers/Microsoft.Network/privateDnsZones/privatelink.blob.core.windows.net"
        $identity = "/subscriptions/$script:Sub/resourceGroups/$script:Group/providers/Microsoft.ManagedIdentity/userAssignedIdentities/id-contoso-backup"
        $machine = "/subscriptions/$script:Sub/resourceGroups/$script:Group/providers/Microsoft.Compute/virtualMachines/vm-sql-prod"
        $storage = "/subscriptions/$script:Sub/resourceGroups/rg-data-prod/providers/Microsoft.Storage/storageAccounts/stcontosopayroll"
        $document = [ordered]@{
            count     = 2
            truncated = $false
            data      = @(
                [ordered]@{
                    id            = $vnet
                    name          = 'vnet-contoso-prod'
                    type          = 'microsoft.network/virtualnetworks'
                    location      = 'westus'
                    resourceGroup = $script:Group
                    tags          = [ordered]@{ owner = 'alice@contoso.com'; ticket = 'INC12345' }
                    properties    = [ordered]@{
                        addressSpace           = [ordered]@{ addressPrefixes = @('10.20.0.0/16') }
                        dhcpOptions            = [ordered]@{ dnsServers = @('10.20.0.4') }
                        subnets                = @(
                            [ordered]@{ id = "$vnet/subnets/snet-payroll"; name = 'snet-payroll'; properties = [ordered]@{ addressPrefix = '10.20.1.0/24'; networkSecurityGroup = [ordered]@{ id = $nsg }; routeTable = [ordered]@{ id = $rt }; defaultOutboundAccess = $false; delegations = @() } }
                            [ordered]@{ id = "$vnet/subnets/GatewaySubnet"; name = 'GatewaySubnet'; properties = [ordered]@{ addressPrefix = '10.20.255.0/27' } }
                            [ordered]@{ id = "$vnet/subnets/default"; name = 'default'; properties = [ordered]@{ addressPrefix = '10.20.2.0/24'; privateEndpointNetworkPolicies = 'Disabled' } }
                        )
                        virtualNetworkPeerings = @([ordered]@{ id = "$vnet/virtualNetworkPeerings/peer-to-hub"; name = 'peer-to-hub'; properties = [ordered]@{ remoteVirtualNetwork = [ordered]@{ id = $hub }; peeringState = 'Connected' } })
                    }
                }
                [ordered]@{
                    id            = $nsg
                    name          = 'nsg-payroll'
                    type          = 'microsoft.network/networksecuritygroups'
                    location      = 'westus'
                    resourceGroup = $script:Group
                    tags          = [ordered]@{}
                    properties    = [ordered]@{ securityRules = @([ordered]@{ id = "$nsg/securityRules/allow-payroll-ssh"; name = 'allow-payroll-ssh'; properties = [ordered]@{ description = 'Allow the payroll team to reach the jump host'; protocol = 'Tcp'; access = 'Allow'; direction = 'Inbound'; priority = 100; sourceAddressPrefix = '203.0.113.45'; destinationPortRange = '22' } }) }
                }
                [ordered]@{ id = $rt; name = 'rt-payroll'; type = 'microsoft.network/routetables'; location = 'westus'; resourceGroup = $script:Group; properties = [ordered]@{ routes = @([ordered]@{ id = "$rt/routes/to-firewall"; name = 'to-firewall'; properties = [ordered]@{ addressPrefix = '0.0.0.0/0'; nextHopType = 'VirtualAppliance'; nextHopIpAddress = '10.20.0.4' } }) } }
                [ordered]@{ id = $zone; name = 'privatelink.blob.core.windows.net'; type = 'microsoft.network/privatednszones'; location = 'global'; resourceGroup = $script:Group; properties = [ordered]@{ numberOfRecordSets = 3 } }
                [ordered]@{ id = $identity; name = 'id-contoso-backup'; type = 'microsoft.managedidentity/userassignedidentities'; location = 'westus'; resourceGroup = $script:Group; properties = [ordered]@{ principalId = '22222222-2222-2222-2222-222222222222'; clientId = '44444444-4444-4444-4444-444444444444'; tenantId = '00000000-0000-0000-0000-000000000004' } }
                [ordered]@{ id = $machine; name = 'vm-sql-prod'; type = 'microsoft.compute/virtualmachines'; location = 'westus'; resourceGroup = $script:Group; properties = [ordered]@{ hardwareProfile = [ordered]@{ vmSize = 'Standard_D4s_v5' }; osProfile = [ordered]@{ computerName = 'SQLPROD01'; adminUsername = 'sqladmin' } } }
                [ordered]@{ id = "/subscriptions/$script:Sub/resourceGroups/$script:Group/providers/Microsoft.Network/privateEndpoints/pe-payroll-storage"; name = 'pe-payroll-storage'; type = 'microsoft.network/privateendpoints'; location = 'westus'; resourceGroup = $script:Group; properties = [ordered]@{ privateLinkServiceConnections = @([ordered]@{ name = 'plsc-payroll'; properties = [ordered]@{ privateLinkServiceId = $storage; groupIds = @('blob') } }) } }
            )
        }
        ConvertTo-Json -InputObject $document -Depth 20
    }

    # The names that the document above carries and that no output may hold, as written (case does not matter).
    $script:LiveName = @('vnet-contoso-prod', 'vnet-hub-prod', 'rg-contoso-prod', 'rg-hub-prod', 'rg-data-prod', 'nsg-payroll', 'rt-payroll', 'id-contoso-backup', 'vm-sql-prod', 'snet-payroll',
        'peer-to-hub', 'allow-payroll-ssh', 'to-firewall', 'pe-payroll-storage', 'plsc-payroll', 'stcontosopayroll', 'privatelink.blob.core.windows.net', 'SQLPROD01', 'sqladmin',
        'alice@contoso.com', 'INC12345', 'payroll team', '00000000-0000-0000-0000-000000000003', '10.20.', '203.0.113.45')

    function ConvertTo-NormalizedText {
        # The text of a document as one fixed form, so that two texts that differ only in layout compare equal.
        param([Parameter(Mandatory)][string]$Text)
        $options = [System.Text.Json.JsonSerializerOptions]::new()
        $options.WriteIndented = $true
        $options.Encoder = [System.Text.Encodings.Web.JavaScriptEncoder]::UnsafeRelaxedJsonEscaping
        [System.Text.Json.Nodes.JsonNode]::Parse($Text).ToJsonString($options)
    }

    function Get-Placeholder {
        # The placeholders of one kind that a text holds, in the order of the text.
        param([Parameter(Mandatory)][string]$Text, [Parameter(Mandatory)][string]$Kind)
        @([regex]::Matches($Text, '(?<![A-Za-z0-9])' + $Kind + '-[0-9]+(?![A-Za-z0-9])') | ForEach-Object { $_.Value })
    }

    # A hand-written fixture already in its redacted form: placeholders for names, a documentation range for the addresses.
    function Get-RedactedFixtureText {
        @'
{
  "schemaVersion": 1,
  "source": "documentation",
  "networks": [
    {
      "id": "/subscriptions/<guid-1>/resourceGroups/rg-1/providers/Microsoft.Network/virtualNetworks/vnet-1",
      "name": "vnet-1",
      "resourceGroup": "rg-1",
      "location": "westus",
      "tags": {},
      "description": "",
      "addressSpaces": ["192.0.2.0/24"],
      "dnsServers": ["198.51.100.4"],
      "subnets": [
        { "name": "subnet-1", "prefixes": ["192.0.2.0/25"] },
        { "name": "GatewaySubnet", "prefixes": ["192.0.2.192/27"] }
      ]
    }
  ],
  "securityGroups": [ { "name": "nsg-1", "rules": [ { "name": "rule-1", "priority": 100 } ] } ],
  "routeTables": [ { "name": "rt-1", "routes": [ { "name": "route-1", "nextHopType": "None" } ] } ],
  "identities": [ { "name": "id-1", "kind": "userAssigned" } ],
  "compute": [ { "name": "vm-1", "osFamily": "linux" } ]
}
'@
    }
}

AfterAll {
    Remove-TwinFidelityModuleSince -Before $script:ModulesBefore -RepoRoot $script:RepoRoot
}

Describe 'ConvertTo-RedactedTopologyFixture: the names' {
    BeforeAll {
        $script:Live = Get-LiveTopologyText
        $script:Registry = @{}
        $script:Out = ConvertTo-RedactedTopologyFixture -Text $script:Live -Registry $script:Registry
    }

    It 'returns text that is still JSON, written with two spaces and the same members' {
        $script:Out | Should -BeOfType ([string])
        { ConvertFrom-Json -InputObject $script:Out } | Should -Not -Throw
        $script:Out | Should -Match '\{\r?\n  "count": 2,'
        (Compare-JsonKeyPaths -Reference $script:Live -Difference $script:Out).Equal | Should -BeTrue
    }

    It 'holds none of the invented names, addresses and ids, in any letter case' {
        foreach ($name in $script:LiveName) {
            $script:Out.IndexOf($name, [System.StringComparison]::OrdinalIgnoreCase) | Should -BeLessThan 0 -Because "the output holds '$($name.Substring(0, [Math]::Min(6, $name.Length)))...'"
        }
    }

    It 'replaces the name of a network with a vnet placeholder (vnet-1, vnet-2), one number for each network, in the order of first appearance' {
        $found = @(Get-Placeholder -Text $script:Out -Kind 'vnet' | Select-Object -Unique)
        $found | Should -Be @('vnet-1', 'vnet-2')
    }

    It 'gives the name of a resource the same placeholder in its name, its id and every reference to it' {
        $doc = ConvertFrom-Json -InputObject $script:Out
        $first = $doc.data[0]
        $first.name | Should -BeExactly 'vnet-1'
        $first.id | Should -Match '/virtualNetworks/vnet-1$'
        $first.properties.subnets[0].id | Should -Match '/virtualNetworks/vnet-1/subnets/subnet-1$'
        $first.properties.virtualNetworkPeerings[0].properties.remoteVirtualNetwork.id | Should -Match '/virtualNetworks/vnet-2$'
        $first.properties.virtualNetworkPeerings[0].id | Should -Match '/virtualNetworks/vnet-1/virtualNetworkPeerings/peering-1$'
    }

    It 'replaces the other kinds: group, subnet, security group, security rule, route table, route, zone, identity, virtual machine, private endpoint' {
        $out = $script:Out
        foreach ($kind in @('rg', 'subnet', 'nsg', 'rule', 'rt', 'route', 'zone', 'id', 'vm', 'pe', 'peering')) {
            @(Get-Placeholder -Text $out -Kind $kind).Count | Should -BeGreaterThan 0 -Because "no $kind placeholder"
        }
        $doc = ConvertFrom-Json -InputObject $out
        $doc.data[1].properties.securityRules[0].name | Should -BeExactly 'rule-1'
        $doc.data[2].properties.routes[0].name | Should -BeExactly 'route-1'
        $doc.data[3].name | Should -BeExactly 'zone-1'
        $doc.data[4].name | Should -BeExactly 'id-1'
        $doc.data[5].name | Should -BeExactly 'vm-1'
        $doc.data[6].name | Should -BeExactly 'pe-1'
    }

    It 'numbers the groups in the order they appear: the dev group first, the hub group second, the data group third' {
        @(Get-Placeholder -Text $script:Out -Kind 'rg' | Select-Object -Unique) | Should -Be @('rg-1', 'rg-2', 'rg-3')
        (ConvertFrom-Json -InputObject $script:Out).data[0].resourceGroup | Should -BeExactly 'rg-1'
    }

    It 'replaces the name of a resource of a type it does not know, in an id, with a res placeholder' {
        $doc = ConvertFrom-Json -InputObject $script:Out
        $doc.data[6].properties.privateLinkServiceConnections[0].properties.privateLinkServiceId | Should -Match '/Microsoft\.Storage/storageAccounts/res-1$'
    }

    It 'replaces the computer name and the admin user name of a virtual machine' {
        $doc = ConvertFrom-Json -InputObject $script:Out
        $doc.data[5].properties.osProfile.computerName | Should -BeExactly 'vm-2'
        $doc.data[5].properties.osProfile.adminUsername | Should -BeExactly 'user-1'
    }

    It 'keeps the platform subnet name <Name> as it is, because the rule that omits it reads the name' -ForEach $script:PlatformSubnetCase {
        $text = Get-LiveTopologyText
        $text = $text.Replace('GatewaySubnet', $Name)
        $out = ConvertTo-RedactedTopologyFixture -Text $text
        $out | Should -Match ('"name": "' + $Name + '"')
        $out | Should -Match ('/subnets/' + $Name + '"')
    }

    It 'keeps the platform subnet name in any letter case it was read in' {
        $text = (Get-LiveTopologyText).Replace('GatewaySubnet', 'GATEWAYSUBNET')
        (ConvertTo-RedactedTopologyFixture -Text $text) | Should -Match '"name": "GATEWAYSUBNET"'
    }

    It 'replaces the subnet that is called default, a name of the API that is also the usual name of a subnet, and leaves the word default elsewhere' {
        $doc = ConvertFrom-Json -InputObject (ConvertTo-RedactedTopologyFixture -Text ((Get-LiveTopologyText).Replace('"peeringState": "Connected"', '"peeringState": "Connected", "resolutionPolicy": "Default"')))
        $doc.data[0].properties.subnets[2].name | Should -BeExactly 'subnet-2'
        $doc.data[0].properties.virtualNetworkPeerings[0].properties.resolutionPolicy | Should -BeExactly 'Default'
    }

    It 'keeps the words of the API: the types, the locations, the sizes, the enumerations and the numbers' {
        $doc = ConvertFrom-Json -InputObject $script:Out
        $doc.data[0].type | Should -BeExactly 'microsoft.network/virtualnetworks'
        $doc.data[0].location | Should -BeExactly 'westus'
        $doc.data[3].location | Should -BeExactly 'global'
        $doc.data[5].properties.hardwareProfile.vmSize | Should -BeExactly 'Standard_D4s_v5'
        $doc.data[1].properties.securityRules[0].properties.access | Should -BeExactly 'Allow'
        $doc.data[2].properties.routes[0].properties.nextHopType | Should -BeExactly 'VirtualAppliance'
        $doc.data[1].properties.securityRules[0].properties.priority | Should -Be 100
        $doc.data[0].properties.subnets[0].properties.defaultOutboundAccess | Should -BeFalse
        $doc.count | Should -Be 2
        $doc.truncated | Should -BeFalse
    }

    It 'empties tags (the key stays, the members go) and descriptions (the key stays, the text goes)' {
        $doc = ConvertFrom-Json -InputObject $script:Out
        $doc.data[0].PSObject.Properties['tags'] | Should -Not -BeNullOrEmpty
        @($doc.data[0].tags.PSObject.Properties).Count | Should -Be 0
        $doc.data[1].properties.securityRules[0].properties.description | Should -BeExactly ''
    }

    It 'replaces the value that the shared redactor owns: the GUIDs, the addresses and the hosts' {
        $script:Out | Should -Match '<guid-[0-9]+>'
        $script:Out | Should -Match '<ip-[0-9]+>/16'
        $script:Out | Should -Not -Match '[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}'
        @(Get-FixtureLeak -Text $script:Out) | Should -HaveCount 0
    }

    It 'never writes the real names to the output, and holds them only in the registry that the caller owns' {
        @($script:Registry.Keys).Count | Should -BeGreaterThan 0
        foreach ($key in @($script:Registry.Keys)) { $script:Out.Contains($key) | Should -BeFalse }
    }
}

Describe 'ConvertTo-RedactedTopologyFixture: stability' {
    It 'gives the same text for the same document twice, with a registry of its own each time' {
        $text = Get-LiveTopologyText
        (ConvertTo-RedactedTopologyFixture -Text $text) | Should -BeExactly (ConvertTo-RedactedTopologyFixture -Text $text)
    }

    It 'gives the same name the same placeholder in a second document that shares the registry, and the next number to a new name' {
        $registry = @{}
        $first = ConvertTo-RedactedTopologyFixture -Text '{"name": "vnet-alpha", "type": "microsoft.network/virtualnetworks"}' -Registry $registry
        $second = ConvertTo-RedactedTopologyFixture -Text '{"id": "/subscriptions/00000000-0000-0000-0000-000000000003/resourceGroups/rg-a/providers/Microsoft.Network/virtualNetworks/vnet-beta", "name": "vnet-beta", "type": "microsoft.network/virtualnetworks", "subnetRef": "/subscriptions/00000000-0000-0000-0000-000000000003/resourceGroups/rg-a/providers/Microsoft.Network/virtualNetworks/VNET-ALPHA/subnets/snet-x"}' -Registry $registry
        $first | Should -Match '"name": "vnet-1"'
        $second | Should -Match '/virtualNetworks/vnet-1/subnets/subnet-1'
        $second | Should -Match '"name": "vnet-2"'
    }

    It 'numbers from one again with a new registry' {
        $a = ConvertTo-RedactedTopologyFixture -Text '{"name": "vnet-alpha", "type": "microsoft.network/virtualnetworks"}' -Registry @{}
        $b = ConvertTo-RedactedTopologyFixture -Text '{"name": "vnet-beta", "type": "microsoft.network/virtualnetworks"}' -Registry @{}
        $a | Should -BeExactly $b
    }

    It 'treats a name in another letter case as the same name' {
        $text = '{"data": [{"name": "VNet-Alpha", "type": "microsoft.network/virtualnetworks"}, {"name": "vnet-alpha", "type": "microsoft.network/virtualnetworks"}, {"name": "VNET-ALPHA", "type": "microsoft.network/virtualnetworks"}]}'
        $doc = ConvertFrom-Json -InputObject (ConvertTo-RedactedTopologyFixture -Text $text)
        @($doc.data | ForEach-Object { $_.name } | Select-Object -Unique) | Should -Be @('vnet-1')
    }

    It 'treats a name in another letter case as the same name also when the registry compares its keys in letter case' {
        $registry = [System.Activator]::CreateInstance([System.Collections.Hashtable], [System.StringComparer]::Ordinal)
        $text = '{"data": [{"name": "VNet-Alpha", "type": "microsoft.network/virtualnetworks"}, {"name": "vnet-alpha", "type": "microsoft.network/virtualnetworks"}, {"name": "VNET-ALPHA", "type": "microsoft.network/virtualnetworks"}]}'
        $doc = ConvertFrom-Json -InputObject (ConvertTo-RedactedTopologyFixture -Text $text -Registry $registry)
        @($doc.data | ForEach-Object { $_.name } | Select-Object -Unique) | Should -Be @('vnet-1')
    }

    It 'is stable: redacting the output again changes nothing, with a registry of its own and with the same one' {
        $registry = @{}
        $out = ConvertTo-RedactedTopologyFixture -Text (Get-LiveTopologyText) -Registry $registry
        ConvertTo-NormalizedText -Text (ConvertTo-RedactedTopologyFixture -Text $out) | Should -BeExactly (ConvertTo-NormalizedText -Text $out)
        ConvertTo-NormalizedText -Text (ConvertTo-RedactedTopologyFixture -Text $out -Registry $registry) | Should -BeExactly (ConvertTo-NormalizedText -Text $out)
    }

    It 'leaves a name that already has the form of a placeholder alone and gives it no number of its own' {
        $text = '{"data": [{"name": "vnet-7", "type": "microsoft.network/virtualnetworks"}, {"name": "vnet-real", "type": "microsoft.network/virtualnetworks"}]}'
        $doc = ConvertFrom-Json -InputObject (ConvertTo-RedactedTopologyFixture -Text $text)
        $doc.data[0].name | Should -BeExactly 'vnet-7'
        $doc.data[1].name | Should -BeExactly 'vnet-1'
    }

    It 'does not damage its own placeholders when a real name is a part of one (a network named net)' {
        $text = '{"id": "/subscriptions/00000000-0000-0000-0000-000000000003/resourceGroups/rg-a/providers/Microsoft.Network/virtualNetworks/net", "name": "net", "type": "microsoft.network/virtualnetworks", "properties": {"subnets": [{"name": "work"}]}}'
        $out = ConvertTo-RedactedTopologyFixture -Text $text
        $out | Should -Match '"name": "vnet-1"'
        $out | Should -Not -Match '<name-'
    }

    It 'replaces a real name that sits where no rule looks for a name (free text) with the placeholder of the shared redactor' {
        $text = '{"id": "/subscriptions/00000000-0000-0000-0000-000000000003/resourceGroups/rg-a/providers/Microsoft.Network/virtualNetworks/vnet-secret-prod", "name": "vnet-secret-prod", "properties": {"note": "owned by the team of vnet-secret-prod"}}'
        $out = ConvertTo-RedactedTopologyFixture -Text $text
        $out.IndexOf('secret', [System.StringComparison]::OrdinalIgnoreCase) | Should -BeLessThan 0
        $out | Should -Match '<name-[0-9]+>'
    }

    It 'replaces the names that the caller adds, with the placeholder of the shared redactor' {
        $out = ConvertTo-RedactedTopologyFixture -Text '{"name": "vnet-a", "type": "microsoft.network/virtualnetworks", "contact": "Dana Reyes"}' -KnownName @('Dana Reyes')
        $out | Should -Not -Match 'Dana'
        $out | Should -Match '<name-[0-9]+>'
    }
}

Describe 'ConvertTo-RedactedTopologyFixture: the documentation addresses and the refusals' {
    It 'replaces every address when it is not told otherwise, a documentation address included' {
        $out = ConvertTo-RedactedTopologyFixture -Text '{"addressSpaces": ["192.0.2.0/24", "198.51.100.0/24", "203.0.113.0/24", "10.0.0.0/8"]}'
        $out | Should -Not -Match '[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}'
        $out | Should -Match '<ip-1>/24'
    }

    It 'keeps the three documentation ranges of RFC 5737 and replaces every other address when it is allowed to' {
        $out = ConvertTo-RedactedTopologyFixture -Text '{"a": ["192.0.2.0/24", "198.51.100.7", "203.0.113.45", "10.0.0.0/8", "192.0.20.1", "192.0.3.1", "198.51.101.1", "203.0.114.1"]}' -AllowDocumentationAddress
        $out | Should -Match '192\.0\.2\.0/24'
        $out | Should -Match '198\.51\.100\.7'
        $out | Should -Match '203\.0\.113\.45'
        foreach ($other in @('10.0.0.0', '192.0.20.1', '192.0.3.1', '198.51.101.1', '203.0.114.1')) { $out.Contains($other) | Should -BeFalse -Because $other }
    }

    It 'keeps a documentation address that is the whole of a text, with a last octet of two or of three digits up to 255' {
        $out = ConvertTo-RedactedTopologyFixture -Text '{"a": ["192.0.2.12", "192.0.2.1", "192.0.2.255", "198.51.100.249", "203.0.113.200"]}' -AllowDocumentationAddress
        $out | Should -Match '192\.0\.2\.12'
        $out | Should -Match '192\.0\.2\.1"'
        $out | Should -Match '192\.0\.2\.255'
        $out | Should -Match '198\.51\.100\.249'
        $out | Should -Match '203\.0\.113\.200'
    }

    # A last octet above 255 is no address at all, so it is no documentation address either (the shared redactor cannot replace it, and the call must say so).
    It 'does not treat a documentation prefix inside a longer number, or with a last octet above 255, as a documentation address: the text cannot be redacted, so the call throws and names the class' -ForEach @(
        @{ Text = '{"a": ["1192.0.2.1"]}' }
        @{ Text = '{"a": ["192.0.2.1.5"]}' }
        @{ Text = '{"a": ["192.0.2.256"]}' }
        @{ Text = '{"a": ["198.51.100.300"]}' }
        @{ Text = '{"a": ["203.0.113.999"]}' }
    ) {
        $thrown = $null
        try { ConvertTo-RedactedTopologyFixture -Text $Text -AllowDocumentationAddress } catch { $thrown = $_ }
        $thrown | Should -Not -BeNullOrEmpty
        $thrown.Exception | Should -BeOfType ([System.InvalidOperationException])
        $thrown.Exception.Message | Should -Match 'IPv4 address'
        $thrown.Exception.Message | Should -Not -Match '1192'
    }

    It 'throws for text that is not JSON, for an empty text and for a text that is not an object or a list' -ForEach @(
        @{ Text = '' }
        @{ Text = 'not json' }
        @{ Text = '{"a": ' }
        @{ Text = '"just a string"' }
    ) {
        { ConvertTo-RedactedTopologyFixture -Text $Text } | Should -Throw
    }

    It 'throws, naming the class and never the value, for a GUID that the shared redactor cannot replace' {
        $thrown = $null
        try { ConvertTo-RedactedTopologyFixture -Text '{"a": "x11111111-1111-1111-1111-1111111111111"}' } catch { $thrown = $_ }
        $thrown | Should -Not -BeNullOrEmpty
        $thrown.Exception | Should -BeOfType ([System.InvalidOperationException])
        $thrown.Exception.Message | Should -Match 'GUID'
        $thrown.Exception.Message | Should -Not -Match '1111'
    }
}

Describe 'Assert-RedactedTopologyFixture' {
    BeforeAll {
        $script:Good = Get-RedactedFixtureText
    }

    It 'passes a fixture that is already redacted, written in any layout' {
        { Assert-RedactedTopologyFixture -Text $script:Good -AllowDocumentationAddress } | Should -Not -Throw
        $compact = (ConvertFrom-Json -InputObject $script:Good | ConvertTo-Json -Depth 10 -Compress)
        { Assert-RedactedTopologyFixture -Text $compact -AllowDocumentationAddress } | Should -Not -Throw
    }

    It 'passes the output of ConvertTo-RedactedTopologyFixture' {
        $out = ConvertTo-RedactedTopologyFixture -Text (Get-LiveTopologyText)
        { Assert-RedactedTopologyFixture -Text $out } | Should -Not -Throw
    }

    It 'refuses the documentation addresses unless it is told to allow them' {
        { Assert-RedactedTopologyFixture -Text $script:Good } | Should -Throw -ExpectedMessage '*IPv4 address*'
    }

    It 'throws for <Case> planted in a redacted fixture, naming <Class> and never the value' -ForEach $script:PlantedCase {
        $text = $script:Good
        $text.Contains($Find) | Should -BeTrue -Because 'the premise: the fixture has the text that the plant replaces'
        $planted = $text.Replace($Find, $Replace)
        $planted | Should -Not -BeExactly $text
        $thrown = $null
        try { Assert-RedactedTopologyFixture -Text $planted -AllowDocumentationAddress } catch { $thrown = $_ }
        $thrown | Should -Not -BeNullOrEmpty -Because "$Case must make the fixture fail"
        $thrown.Exception | Should -BeOfType ([System.InvalidOperationException])
        $thrown.Exception.Message | Should -Match ([regex]::Escape($Class))
        $thrown.Exception.Message | Should -Not -Match 'contoso|payroll|sql-prod|000000000003|000000000004|10\.20|192\.0\.20|ops'
    }

    It 'still allows the documentation range when it is told so, and still refuses an address outside it' {
        { Assert-RedactedTopologyFixture -Text $script:Good.Replace('198.51.100.4', '10.0.0.4') -AllowDocumentationAddress } | Should -Throw -ExpectedMessage '*IPv4 address*'
        { Assert-RedactedTopologyFixture -Text $script:Good.Replace('198.51.100.4', '203.0.113.9') -AllowDocumentationAddress } | Should -Not -Throw
    }

    It 'throws for text that is not JSON' {
        { Assert-RedactedTopologyFixture -Text 'not json' } | Should -Throw
    }

    # When no leak class explains the refusal, the message says what else can be the cause (a member that holds free text or a secret, a key that names a resource),
    # so that whoever reads it in the harness knows where to look. The two fragments are matched ordinally and case-sensitively.
    It 'says, when no leak class explains the refusal, that a free-text or secret member or a key that names a resource can be the cause' {
        $script:Good.Contains('"description": ""', [System.StringComparison]::Ordinal) | Should -BeTrue -Because 'the premise: the fixture has the text that the plant replaces'
        $planted = $script:Good.Replace('"description": ""', '"description": "", "displayName": "prod-payroll-vnet"')
        $planted | Should -Not -BeExactly $script:Good
        $thrown = $null
        try { Assert-RedactedTopologyFixture -Text $planted -AllowDocumentationAddress } catch { $thrown = $_ }
        $thrown | Should -Not -BeNullOrEmpty
        $thrown.Exception | Should -BeOfType ([System.InvalidOperationException])
        $message = $thrown.Exception.Message
        foreach ($fragment in @('free-text or secret member', 'a key that names a resource')) {
            $message.Contains($fragment, [System.StringComparison]::Ordinal) | Should -BeTrue -Because "the message was '$message'"
        }
    }

    It 'passes a document whose free-text and secret members are already empty, and refuses a key that holds a registered name' {
        { Assert-RedactedTopologyFixture -Text '{"displayName": "", "adminPassword": "", "keyVaultProperties": {"enabled": true}, "tokenLifetimeMinutes": 60}' } | Should -Not -Throw
        { Assert-RedactedTopologyFixture -Text '{"payroll-vault": 1}' -KnownName @('payroll-vault') } | Should -Throw -ExpectedMessage '*known name*'
        { Assert-RedactedTopologyFixture -Text '{"payroll-vault": 1}' } | Should -Not -Throw
    }
}

Describe 'ConvertTo-RedactedTopologyFixture: the keys, the underscore names and the members that hold free text' {
    BeforeAll {
        $script:Sub = '00000000-0000-0000-0000-000000000003'
        $script:IdentityId = "/subscriptions/$script:Sub/resourcegroups/rg-otherteam-prod/providers/Microsoft.ManagedIdentity/userAssignedIdentities/id-secretapp-prod"
        function Get-NameCount {
            param([Parameter(Mandatory)][string]$Text, [Parameter(Mandatory)][string]$Needle)
            [regex]::Matches($Text, [regex]::Escape($Needle), [System.Text.RegularExpressions.RegexOptions]::IgnoreCase).Count
        }
    }

    # An object that is keyed by resource ids kept the group and the name in clear text.
    It 'rewrites a key that is a resource id like a value: the same placeholders for the group and the name, in the key and in a value that names the same resource' {
        $document = [ordered]@{
            name          = 'vm-secretvm-01'
            type          = 'microsoft.compute/virtualmachines'
            resourceGroup = 'rg-otherteam-prod'
            identity      = [ordered]@{ type = 'UserAssigned'; userAssignedIdentities = [ordered]@{ $script:IdentityId = [ordered]@{ principalId = '22222222-2222-2222-2222-222222222222' } } }
            properties    = [ordered]@{ identityRef = $script:IdentityId }
        }
        $out = ConvertTo-RedactedTopologyFixture -Text (ConvertTo-Json -InputObject $document -Depth 8)
        Get-NameCount -Text $out -Needle 'secretapp' | Should -Be 0
        Get-NameCount -Text $out -Needle 'otherteam' | Should -Be 0
        $doc = ConvertFrom-Json -InputObject $out
        $key = @($doc.identity.userAssignedIdentities.PSObject.Properties.Name)
        $key | Should -HaveCount 1
        $key[0] | Should -Match '\A/subscriptions/<guid-1>/resourcegroups/rg-1/providers/Microsoft\.ManagedIdentity/userAssignedIdentities/id-1\z'
        $key[0] | Should -BeExactly $doc.properties.identityRef
        $doc.identity.userAssignedIdentities.($key[0]).principalId | Should -BeExactly '<guid-2>'
    }

    It 'numbers a name that first appears in a key in the order of the document, before the names of its value' {
        $other = $script:IdentityId.Replace('id-secretapp-prod', 'id-second-prod')
        $text = ConvertTo-Json -InputObject ([ordered]@{ map = [ordered]@{ $script:IdentityId = [ordered]@{ ref = $other }; $other = 1 } }) -Depth 6
        $out = ConvertTo-RedactedTopologyFixture -Text $text
        $doc = ConvertFrom-Json -InputObject $out
        $key = @($doc.map.PSObject.Properties.Name)
        $key[0] | Should -Match '/id-1\z'
        $doc.map.($key[0]).ref | Should -Match '/id-2\z'
        $key[1] | Should -Match '/id-2\z'
    }

    It 'never lets two keys collapse into one: two ids that differ in letter case only, and a key that meets a key it was rewritten to' {
        $upper = $script:IdentityId.Replace('id-secretapp-prod', 'ID-SECRETAPP-PROD')
        # Written by hand: an ordered dictionary of PowerShell would take the two keys for one.
        $text = '{"' + $script:IdentityId + '": {"n": 1}, "' + $upper + '": {"n": 2}}'
        $doc = ConvertFrom-Json -InputObject (ConvertTo-RedactedTopologyFixture -Text $text)
        $key = @($doc.PSObject.Properties.Name)
        $key | Should -HaveCount 2
        $key[0] | Should -Match '/id-1\z'
        $key[1] | Should -Match '/id-1-2\z'
        $doc.($key[0]).n | Should -Be 1
        $doc.($key[1]).n | Should -Be 2

        $taken = ConvertFrom-Json -InputObject (ConvertTo-RedactedTopologyFixture -Text '{"data": [{"name": "vnet-real-name", "type": "microsoft.network/virtualnetworks"}], "vnet-real-name": 1, "<name-1>": 2}')
        @($taken.PSObject.Properties.Name) | Should -Be @('data', '<name-1>-2', '<name-1>')
        $taken.'<name-1>-2' | Should -Be 1
        $taken.'<name-1>' | Should -Be 2
    }

    It 'replaces a key that holds a name of -KnownName, a GUID, a host or an address, with the placeholders of the shared redactor' {
        $out = ConvertTo-RedactedTopologyFixture -Text ('{"payroll-vault": 1, "' + $script:Sub + '": 2, "contoso.azure.com": 3, "10.20.0.4": 4}') -KnownName @('payroll-vault')
        $key = @((ConvertFrom-Json -InputObject $out).PSObject.Properties.Name)
        $key | Should -Be @('<name-1>', '<guid-1>', '<host-1>', '<ip-1>')
    }

    # An ARM export names every resource a second time, with underscores, in the key of a template parameter and in each [parameters('...')] reference.
    It 'rewrites the key of a template parameter and each reference to it with the underscore form of a registered name, to the same placeholder, and the name in the defaultValue' {
        $template = [ordered]@{
            parameters = [ordered]@{ virtualNetworks_vnet_secretnet_01_name = [ordered]@{ defaultValue = 'vnet-secretnet-01'; type = 'String' } }
            resources  = @([ordered]@{
                    type = 'Microsoft.Network/virtualNetworks'; apiVersion = '2025-09-01'; name = "[parameters('virtualNetworks_vnet_secretnet_01_name')]"
                    dependsOn = @("[resourceId('Microsoft.Network/virtualNetworks', parameters('virtualNetworks_vnet_secretnet_01_name'))]")
                })
        }
        $out = ConvertTo-RedactedTopologyFixture -Text (ConvertTo-Json -InputObject $template -Depth 8) -KnownName @('vnet-secretnet-01', 'vnet_secretnet_01')
        Get-NameCount -Text $out -Needle 'secretnet' | Should -Be 0
        $doc = ConvertFrom-Json -InputObject $out
        $key = @($doc.parameters.PSObject.Properties.Name)
        $key | Should -HaveCount 1
        $key[0] | Should -Match '\AvirtualNetworks_<name-[0-9]+>_name\z'
        $doc.resources[0].dependsOn[0] | Should -BeExactly ("[resourceId('Microsoft.Network/virtualNetworks', parameters('" + $key[0] + "'))]")
        $doc.parameters.($key[0]).defaultValue | Should -Match '\A<name-[0-9]+>\z'
    }

    It 'also finds the underscore form of a name that the document itself shows in a name member' {
        $text = '{"data": [{"name": "vnet-secretnet-01", "type": "microsoft.network/virtualnetworks"}], "parameters": {"virtualNetworks_vnet_secretnet_01_name": {"type": "String"}}, "dependsOn": ["[parameters(''virtualNetworks_vnet_secretnet_01_name'')]"]}'
        $out = ConvertTo-RedactedTopologyFixture -Text $text
        Get-NameCount -Text $out -Needle 'secretnet' | Should -Be 0
        $doc = ConvertFrom-Json -InputObject $out
        $key = @($doc.parameters.PSObject.Properties.Name)
        $key[0] | Should -Match '\AvirtualNetworks_<name-[0-9]+>_name\z'
        $doc.dependsOn[0] | Should -BeExactly ("[parameters('" + $key[0] + "')]")
        $doc.data[0].name | Should -BeExactly 'vnet-1'
    }

    # A plain value under a member that holds free text or a secret was kept whatever it looked like (displayName and adminPassword passed).
    It 'empties a plain string under <Member>, whatever it looks like, and keeps the key' -ForEach @(
        @{ Member = 'displayName'; Value = 'prod-payroll-vnet' }
        @{ Member = 'DisplayName'; Value = 'prod-payroll-vnet' }
        @{ Member = 'description'; Value = 'Allow the payroll team' }
        @{ Member = 'comments'; Value = 'owned by payroll' }
        @{ Member = 'notes'; Value = 'owned by payroll' }
        @{ Member = 'customData'; Value = 'IyEvYmluL2Jhc2g=' }
        @{ Member = 'userData'; Value = 'IyEvYmluL2Jhc2g=' }
        @{ Member = 'connectionString'; Value = 'Server=tcp:db;Database=x' }
        @{ Member = 'adminPassword'; Value = 'Sup3rS3cretValue9' }
        @{ Member = 'PASSWORD'; Value = 'Sup3rS3cretValue9' }
        @{ Member = 'clientSecret'; Value = 'Sup3rS3cretValue9' }
        @{ Member = 'sshKeyData'; Value = 'ssh-rsa AAAAB3Nza' }
        @{ Member = 'accessToken'; Value = 'abcdef' }
        @{ Member = 'credentialId'; Value = 'abcdef' }
        @{ Member = 'dbConnection'; Value = 'abcdef' }
    ) {
        $out = ConvertTo-RedactedTopologyFixture -Text (ConvertTo-Json -InputObject ([ordered]@{ keep = 'kept'; $Member = $Value }))
        $doc = ConvertFrom-Json -InputObject $out
        $doc.keep | Should -BeExactly 'kept'
        $doc.PSObject.Properties[$Member] | Should -Not -BeNullOrEmpty
        $doc.$Member | Should -BeExactly ''
        $out.Contains($Value) | Should -BeFalse
    }

    It 'empties the strings of a list under such a member, and leaves an object, a number and a boolean under it, and a member with no such word, alone' {
        $text = '{"publicKeys": ["ssh-rsa AAAA", "ssh-rsa BBBB"], "keyVaultProperties": {"enabled": true, "count": 3}, "tokenLifetimeMinutes": 60, "secretRotation": false, "status": "Approved", "connectionState": {"status": "Approved", "actionsRequired": "None"}}'
        $doc = ConvertFrom-Json -InputObject (ConvertTo-RedactedTopologyFixture -Text $text)
        @($doc.publicKeys) | Should -Be @('', '')
        $doc.keyVaultProperties.enabled | Should -BeTrue
        $doc.keyVaultProperties.count | Should -Be 3
        $doc.tokenLifetimeMinutes | Should -Be 60
        $doc.secretRotation | Should -BeFalse
        $doc.status | Should -BeExactly 'Approved'
        $doc.connectionState.status | Should -BeExactly 'Approved'
        $doc.connectionState.actionsRequired | Should -BeExactly 'None'
    }

    It 'still names the items of a list whose member holds a secret word: the connections of a private endpoint keep their conn placeholders' {
        $doc = ConvertFrom-Json -InputObject (ConvertTo-RedactedTopologyFixture -Text '{"privateLinkServiceConnections": [{"name": "plsc-payroll", "properties": {"groupIds": ["blob"]}}]}')
        $doc.privateLinkServiceConnections[0].name | Should -BeExactly 'conn-1'
        @($doc.privateLinkServiceConnections[0].properties.groupIds) | Should -Be @('blob')
    }

    # The bound of a registered name in free text is four characters (a shorter one would rewrite ordinary words), both sides of it.
    It 'replaces a registered name of four characters in free text and leaves one of three: abcd goes, abc stays' {
        $text = '{"data": [{"name": "abc", "type": "microsoft.network/virtualnetworks"}, {"name": "abcd", "type": "microsoft.network/virtualnetworks"}], "note": "we use abc and abcd here"}'
        $doc = ConvertFrom-Json -InputObject (ConvertTo-RedactedTopologyFixture -Text $text)
        $doc.note | Should -Match '\Awe use abc and <name-[0-9]+> here\z'
        @($doc.data | ForEach-Object { $_.name }) | Should -Be @('vnet-1', 'vnet-2')
    }

    # Tags and descriptions in any letter case.
    It 'empties a member called Tags and a member called DESCRIPTION, in any letter case' {
        $doc = ConvertFrom-SpikeManifestText -Text (ConvertTo-RedactedTopologyFixture -Text '{"Tags": {"owner": "ops"}, "TAGS": {"a": "b"}, "DESCRIPTION": "Allow the payroll team", "Description": "x"}')
        @($doc['Tags'].Keys).Count | Should -Be 0
        @($doc['TAGS'].Keys).Count | Should -Be 0
        $doc['DESCRIPTION'] | Should -BeExactly ''
        $doc['Description'] | Should -BeExactly ''
    }

    # Only a subnet may keep the name of a platform subnet (one document each: a network of that name would otherwise register the name for the free-text pass).
    It 'keeps the name of a platform subnet for a subnet only: a network or a machine of that name is replaced' -ForEach $script:PlatformSubnetCase {
        (ConvertFrom-Json -InputObject (ConvertTo-RedactedTopologyFixture -Text ('{"name": "' + $Name + '", "type": "microsoft.network/virtualnetworks"}'))).name | Should -BeExactly 'vnet-1'
        (ConvertFrom-Json -InputObject (ConvertTo-RedactedTopologyFixture -Text ('{"name": "' + $Name + '", "type": "microsoft.compute/virtualmachines"}'))).name | Should -BeExactly 'vm-1'
        (ConvertFrom-Json -InputObject (ConvertTo-RedactedTopologyFixture -Text ('{"name": "' + $Name + '", "type": "microsoft.network/virtualnetworks/subnets"}'))).name | Should -BeExactly $Name
    }

    It 'is stable: the output of a document with keys that were ids and with emptied members redacted again changes nothing' {
        $document = [ordered]@{ name = 'vm-secretvm-01'; type = 'microsoft.compute/virtualmachines'; displayName = 'x'; identity = [ordered]@{ userAssignedIdentities = [ordered]@{ $script:IdentityId = [ordered]@{ n = 1 } } } }
        $once = ConvertTo-RedactedTopologyFixture -Text (ConvertTo-Json -InputObject $document -Depth 8)
        ConvertTo-NormalizedText -Text (ConvertTo-RedactedTopologyFixture -Text $once) | Should -BeExactly (ConvertTo-NormalizedText -Text $once)
        { Assert-RedactedTopologyFixture -Text $once } | Should -Not -Throw
    }
}

BeforeDiscovery {
    # Each form of an encoded text that hides an identifier: the standard alphabet and the URL-safe one, with and without the padding.
    $script:EncodedFormCase = @(
        @{ Form = 'the standard alphabet with padding'; Alphabet = 'standard'; NoPadding = $false }
        @{ Form = 'the standard alphabet without padding'; Alphabet = 'standard'; NoPadding = $true }
        @{ Form = 'the URL-safe alphabet with padding'; Alphabet = 'urlsafe'; NoPadding = $false }
        @{ Form = 'the URL-safe alphabet without padding'; Alphabet = 'urlsafe'; NoPadding = $true }
    )
    # What an encoded text can hide besides a GUID: each of the classes of the leak check that the decoded text is read for.
    $script:HiddenClassCase = @(
        @{ Case = 'an e-mail address'; Class = 'email address'; Payload = 'owner;alice@contoso.com;active'; KnownName = @() }
        @{ Case = 'an IPv4 address'; Class = 'IPv4 address'; Payload = 'server;10.20.30.4;active'; KnownName = @() }
        @{ Case = 'an Azure host name'; Class = 'Azure or Microsoft host'; Payload = 'endpoint;acct.blob.core.windows.net;active'; KnownName = @() }
        @{ Case = 'a name that the caller lists'; Class = 'known name'; Payload = 'label;vnet-contoso-prod;active'; KnownName = @('vnet-contoso-prod') }
    )
    # Decoded text that is plain words: it is no identifier, so the value stays.
    $script:PlainEncodedCase = @(
        @{ Case = 'plain words'; Text = 'The quick brown fox jumps over the lazy dog, twice' }
        @{ Case = 'the shape of an internalId without a GUID'; Text = 'ImmutableZoneIdentity;zone;0' }
        @{ Case = 'a sentence with a number'; Text = 'rotate the credentials every 90 days, then rest' }
    )
    # A text inside bytes that are no text: after four bytes that no UTF-8 text holds, in UTF-16 (little endian), and in UTF-16 that begins on the second byte.
    $script:InBytesCase = @(
        @{ Case = 'after four bytes that no UTF-8 text holds'; Layout = 'prefixed' }
        @{ Case = 'in UTF-16 (little endian)'; Layout = 'utf16' }
        @{ Case = 'in UTF-16 that begins on the second byte'; Layout = 'utf16-shifted' }
    )
    # Text that is made of the letters of the alphabet and looks like an encoded value, and is not one: a camelCase name, a path, a size, a hyphenated name.
    $script:LooksEncodedCase = @(
        @{ Case = 'a long camelCase name'; Value = 'maxNumberOfVirtualNetworkLinksWithRegistration' }
        @{ Case = 'a long path with slashes and no dot'; Value = 'networkInterfaces/ipConfigurations/privateIPAddress/subnet' }
        @{ Case = 'a size with underscores'; Value = 'Standard_D4s_v5_Promo_Family_Name' }
        @{ Case = 'a long hyphenated name'; Value = 'very-long-hyphenated-name-without-any-dots-at-all' }
        @{ Case = 'a run whose length leaves one character over a multiple of four'; Value = 'AAAAAAAAAAAAAAAAA' }
        @{ Case = 'a run of 12 letters'; Value = 'abcdefghijkl' }
    )
    # A hardware address in each spelling that an answer writes.
    $script:MacSpellingCase = @(
        @{ Case = 'dashes, upper case'; Value = '02-00-00-12-34-AB' }
        @{ Case = 'dashes, lower case'; Value = '02-00-00-12-34-ab' }
        @{ Case = 'colons, lower case'; Value = '02:00:00:12:34:ab' }
        @{ Case = 'colons, upper case'; Value = '02:00:00:12:34:AB' }
        @{ Case = 'mixed separators'; Value = '02-00:00-12:34-AB' }
        @{ Case = 'eight groups (the 64-bit form), dashes'; Value = '02-00-00-ff-fe-12-34-ab' }
        @{ Case = 'eight groups (the 64-bit form), colons'; Value = '02:00:00:FF:FE:12:34:AB' }
    )
    # Text that is no hardware address: a GUID, a time, a short list, groups of other widths and a run of hex digits.
    $script:NotMacCase = @(
        @{ Case = 'five groups of two hex digits'; Value = '02-00-00-12-34' }
        @{ Case = 'six groups of three hex digits'; Value = '002-000-000-123-345-abc' }
        @{ Case = 'twelve hex digits without a separator'; Value = '0200001234ab' }
        @{ Case = 'a time'; Value = '10:20:30' }
        @{ Case = 'hex digits glued to the left'; Value = 'a02-00-00-12-34-ab' }
        @{ Case = 'hex digits glued to the right'; Value = '02-00-00-12-34-abc' }
    )
}

Describe 'ConvertTo-RedactedTopologyFixture: an identifier hidden in an encoded value' {
    BeforeAll {
        # The encoded texts are built here from a made-up GUID, so that this file holds no encoded literal.
        $script:HiddenGuid = '00000000-0000-0000-0000-000000000001'
        # A text that begins with ??> so that the standard alphabet gives a + and a /, which the URL-safe alphabet writes as - and _.
        $script:HiddenPayload = '??>zone;' + $script:HiddenGuid + ';0'

        function ConvertTo-EncodedText {
            param([Parameter(Mandatory)][string]$Text, [string]$Alphabet = 'standard', [switch]$NoPadding)
            $encoded = [System.Convert]::ToBase64String([System.Text.Encoding]::UTF8.GetBytes($Text))
            if ($Alphabet -ceq 'urlsafe') { $encoded = $encoded.Replace('+', '-').Replace('/', '_') }
            if ($NoPadding) { $encoded = $encoded.TrimEnd('=') }
            $encoded
        }

        # A private DNS zone answer in the shape of Resource Graph: the member properties.internalId holds the value that is given.
        function Get-ZoneText {
            param([Parameter(Mandatory)][string]$InternalId, [string]$Extra = '')
            $zone = "/subscriptions/$script:Sub/resourceGroups/rg-contoso-prod/providers/Microsoft.Network/privateDnsZones/privatelink.blob.core.windows.net"
            $properties = [ordered]@{ internalId = $InternalId; maxNumberOfRecordSets = 25000; maxNumberOfVirtualNetworkLinksWithRegistration = 100; numberOfRecordSets = 1; provisioningState = 'Succeeded' }
            if ($Extra.Length -gt 0) { $properties['label'] = $Extra }
            ConvertTo-Json -Depth 10 -InputObject ([ordered]@{
                    count = 1
                    data  = @([ordered]@{ id = $zone; name = 'privatelink.blob.core.windows.net'; type = 'microsoft.network/privatednszones'; location = 'global'; resourceGroup = 'rg-contoso-prod'; tags = [ordered]@{}; properties = $properties })
                })
        }

        function Get-ZoneMember {
            param([Parameter(Mandatory)][string]$Text)
            (ConvertFrom-Json -InputObject $Text).data[0].properties
        }

        # A virtual network with a name that is given, and a member of free text that holds the label that is given.
        function Get-NetworkText {
            param([Parameter(Mandatory)][string]$Name, [Parameter(Mandatory)][string]$Label)
            $id = "/subscriptions/$script:Sub/resourceGroups/rg-contoso-prod/providers/Microsoft.Network/virtualNetworks/$Name"
            ConvertTo-Json -Depth 10 -InputObject ([ordered]@{ count = 1; data = @([ordered]@{ id = $id; name = $Name; type = 'microsoft.network/virtualnetworks'; location = 'westus'; resourceGroup = 'rg-contoso-prod'; tags = [ordered]@{}; properties = [ordered]@{ label = $Label } }) })
        }

        # The bytes of a text in one of the layouts of the cases: a comma keeps the bytes together as one value.
        function Get-LayoutByte {
            param([Parameter(Mandatory)][string]$Layout, [Parameter(Mandatory)][string]$Payload)
            switch ($Layout) {
                'prefixed' { , ([byte[]]@(0xFF, 0xFE, 0x01, 0x02) + [System.Text.Encoding]::UTF8.GetBytes($Payload)) }
                'utf16' { , [System.Text.Encoding]::Unicode.GetBytes($Payload) }
                'utf16-shifted' { , ([byte[]]@(0x01) + [System.Text.Encoding]::Unicode.GetBytes($Payload)) }
            }
        }
    }

    It 'builds the premises of the forms: the standard alphabet has a + or a /, the URL-safe one has a - or an _, and the padding exists' {
        $standard = ConvertTo-EncodedText -Text $script:HiddenPayload
        $urlsafe = ConvertTo-EncodedText -Text $script:HiddenPayload -Alphabet 'urlsafe'
        $standard | Should -Match '[+/]'
        $standard | Should -Match '=\z'
        $urlsafe | Should -Not -Match '[+/]'
        $urlsafe | Should -Match '[-_]'
        (ConvertTo-EncodedText -Text $script:HiddenPayload -NoPadding) | Should -Not -Match '='
    }

    It 'replaces an internalId that decodes to a word, a GUID and a number (<Form>) with the fixed word, and keeps the member' -ForEach $script:EncodedFormCase {
        $encoded = ConvertTo-EncodedText -Text $script:HiddenPayload -Alphabet $Alphabet -NoPadding:$NoPadding
        $text = Get-ZoneText -InternalId $encoded
        $out = ConvertTo-RedactedTopologyFixture -Text $text
        $out.Contains($encoded, [System.StringComparison]::Ordinal) | Should -BeFalse
        (Get-ZoneMember -Text $out).internalId | Should -BeExactly '<encoded-id>'
        (Compare-JsonKeyPaths -Reference $text -Difference $out).Equal | Should -BeTrue
        # The members around it are what they were: the shape that a reader reads does not move.
        $member = Get-ZoneMember -Text $out
        $member.numberOfRecordSets | Should -Be 1
        $member.provisioningState | Should -BeExactly 'Succeeded'
        $member.maxNumberOfVirtualNetworkLinksWithRegistration | Should -Be 100
    }

    It 'replaces the shape of the zone answer exactly: a word of 21 letters, a semicolon, a GUID, a semicolon and a number' {
        $encoded = ConvertTo-EncodedText -Text ('ImmutableZoneIdentity;' + $script:HiddenGuid + ';0')
        $out = ConvertTo-RedactedTopologyFixture -Text (Get-ZoneText -InternalId $encoded)
        (Get-ZoneMember -Text $out).internalId | Should -BeExactly '<encoded-id>'
        $out | Should -Not -Match 'Immutable'
    }

    It 'reads the decoded text for each class of the leak check, not for the GUID only: <Case>' -ForEach $script:HiddenClassCase {
        $encoded = ConvertTo-EncodedText -Text $Payload
        $text = Get-ZoneText -InternalId $encoded
        $out = ConvertTo-RedactedTopologyFixture -Text $text -KnownName $KnownName
        (Get-ZoneMember -Text $out).internalId | Should -BeExactly '<encoded-id>'
        $out.Contains($encoded, [System.StringComparison]::Ordinal) | Should -BeFalse
    }

    It 'reads the decoded text for a name that the document itself showed, as well as for a name that the caller lists' {
        $document = ConvertFrom-Json -InputObject (Get-ZoneText -InternalId (ConvertTo-EncodedText -Text 'label;vnet-contoso-prod;active'))
        $document.data[0].properties | Add-Member -NotePropertyName 'peer' -NotePropertyValue ([pscustomobject]@{ id = "/subscriptions/$script:Sub/resourceGroups/rg-contoso-prod/providers/Microsoft.Network/virtualNetworks/vnet-contoso-prod" })
        $out = ConvertTo-RedactedTopologyFixture -Text (ConvertTo-Json -InputObject $document -Depth 10)
        (Get-ZoneMember -Text $out).internalId | Should -BeExactly '<encoded-id>'
    }

    It 'keeps an encoded value that decodes to plain words: <Case>' -ForEach $script:PlainEncodedCase {
        $encoded = ConvertTo-EncodedText -Text $Text
        $encoded.Length | Should -BeGreaterThan 11 -Because 'the premise: the value is long enough to be read at all'
        $out = ConvertTo-RedactedTopologyFixture -Text (Get-ZoneText -InternalId $encoded)
        (Get-ZoneMember -Text $out).internalId | Should -BeExactly $encoded
    }

    It 'keeps a value that only looks like an encoded one: <Case>' -ForEach $script:LooksEncodedCase {
        $out = ConvertTo-RedactedTopologyFixture -Text (Get-ZoneText -InternalId 'x' -Extra $Value)
        (Get-ZoneMember -Text $out).label | Should -BeExactly $Value
    }

    It 'keeps a long camelCase member name, in a key and in the list of key paths' {
        $out = ConvertTo-RedactedTopologyFixture -Text (Get-ZoneText -InternalId 'x')
        $out | Should -Match '"maxNumberOfVirtualNetworkLinksWithRegistration": 100'
        (Get-ZoneMember -Text $out).PSObject.Properties.Name | Should -Contain 'maxNumberOfVirtualNetworkLinksWithRegistration'
    }

    It 'keeps a value that decodes to bytes that are no text, and a value that is not valid base64 (an undecodable or binary result is not read)' {
        $binary = [System.Convert]::ToBase64String([byte[]]@(0x80) * 24)
        $binary.Length | Should -BeGreaterThan 11
        $out = ConvertTo-RedactedTopologyFixture -Text (Get-ZoneText -InternalId $binary)
        (Get-ZoneMember -Text $out).internalId | Should -BeExactly $binary
        $control = [System.Convert]::ToBase64String([byte[]]@(1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16))
        (Get-ZoneMember -Text (ConvertTo-RedactedTopologyFixture -Text (Get-ZoneText -InternalId $control))).internalId | Should -BeExactly $control
    }

    It 'replaces an identifier that is text inside bytes that are no text: <Case>' -ForEach $script:InBytesCase {
        $bytes = Get-LayoutByte -Layout $Layout -Payload ('zone;' + $script:HiddenGuid + ';0')
        $encoded = [System.Convert]::ToBase64String($bytes)
        $out = ConvertTo-RedactedTopologyFixture -Text (Get-ZoneText -InternalId $encoded)
        $out.Contains($encoded, [System.StringComparison]::Ordinal) | Should -BeFalse
        (Get-ZoneMember -Text $out).internalId | Should -BeExactly '<encoded-id>'
    }

    It 'keeps bytes that hold plain words only, in the same layouts: <Case>' -ForEach $script:InBytesCase {
        $encoded = [System.Convert]::ToBase64String((Get-LayoutByte -Layout $Layout -Payload 'plain words and nothing else'))
        $encoded.Length | Should -BeGreaterThan 11
        (Get-ZoneMember -Text (ConvertTo-RedactedTopologyFixture -Text (Get-ZoneText -InternalId $encoded))).internalId | Should -BeExactly $encoded
    }

    It 'reads a run of 12 characters and leaves a run of 11 characters and its padding' {
        # The shortest text that holds an address ends in a semicolon here, so that 9 bytes give 12 characters and the same text without the semicolon (8 bytes) gives 11 characters and one =.
        $twelve = [System.Convert]::ToBase64String([System.Text.Encoding]::UTF8.GetBytes('a@b.test;'))
        $eleven = [System.Convert]::ToBase64String([System.Text.Encoding]::UTF8.GetBytes('a@b.test'))
        $twelve | Should -Match '\A[A-Za-z0-9+/]{12}\z'
        $eleven | Should -Match '\A[A-Za-z0-9+/]{11}=\z'
        (Get-ZoneMember -Text (ConvertTo-RedactedTopologyFixture -Text (Get-ZoneText -InternalId $twelve))).internalId | Should -BeExactly '<encoded-id>'
        (Get-ZoneMember -Text (ConvertTo-RedactedTopologyFixture -Text (Get-ZoneText -InternalId $eleven))).internalId | Should -BeExactly $eleven
    }

    It 'does not count the padding in the minimum: the decoder alone reads 12 characters and refuses 11 characters and one =' {
        $twelve = [System.Convert]::ToBase64String([System.Text.Encoding]::UTF8.GetBytes('a@b.test;'))
        $eleven = [System.Convert]::ToBase64String([System.Text.Encoding]::UTF8.GetBytes('a@b.test'))
        ConvertFrom-TopologyEncodedRun -Run $twelve | Should -BeExactly 'a@b.test;'
        ConvertFrom-TopologyEncodedRun -Run $eleven | Should -BeNullOrEmpty
    }

    It 'reads a run whose padding is one character too long: a producer that pads badly hides an identifier as well' {
        # 47 bytes give a body of 3 characters over a multiple of four and one = of padding; a second = makes the padding wrong.
        $encoded = ConvertTo-EncodedText -Text ('??>zone;' + $script:HiddenGuid + ';00')
        $encoded | Should -Match '[^=]=\z'
        $bad = $encoded + '='
        $out = ConvertTo-RedactedTopologyFixture -Text (Get-ZoneText -InternalId $bad)
        $out.Contains($bad, [System.StringComparison]::Ordinal) | Should -BeFalse
        (Get-ZoneMember -Text $out).internalId | Should -BeExactly '<encoded-id>'
    }

    It 'replaces an encoded value that is an item of a list, and one that is a member of an object in a list' {
        $encoded = ConvertTo-EncodedText -Text $script:HiddenPayload
        $out = ConvertTo-RedactedTopologyFixture -Text ('{"count": 1, "items": ["' + $encoded + '", "plain", {"nested": "' + $encoded + '"}]}')
        $items = (ConvertFrom-Json -InputObject $out).items
        $items[0] | Should -BeExactly '<encoded-id>'
        $items[1] | Should -BeExactly 'plain'
        $items[2].nested | Should -BeExactly '<encoded-id>'
        $out.Contains($encoded, [System.StringComparison]::Ordinal) | Should -BeFalse
    }

    It 'keeps the two fixed words when a resource is named like a part of one of them: the free-text pass reads a word as a placeholder' {
        foreach ($case in @(@{ Name = 'encoded'; Word = '<encoded-id>' }, @{ Name = 'address'; Word = '<mac-address>' })) {
            $out = ConvertTo-RedactedTopologyFixture -Text (Get-NetworkText -Name $case.Name -Label ('the ' + $case.Name + ' one: ' + $case.Word))
            (ConvertFrom-Json -InputObject $out).data[0].properties.label | Should -BeExactly ('the <name-1> one: ' + $case.Word) -Because "the network is named '$($case.Name)'"
        }
    }

    It 'replaces a hidden identifier that is part of a longer text, after a slash, a colon and a semicolon' {
        $encoded = ConvertTo-EncodedText -Text $script:HiddenPayload -Alphabet 'urlsafe' -NoPadding
        foreach ($template in @('/blobServices/default/containers/{0}', 'ref:{0}', 'x;{0};y', '{0} and more words', 'id={0}')) {
            $value = $template -f $encoded
            $out = ConvertTo-RedactedTopologyFixture -Text (Get-ZoneText -InternalId 'x' -Extra $value)
            $label = (Get-ZoneMember -Text $out).label
            $label | Should -BeExactly ($template -f '<encoded-id>') -Because "the template was '$template'"
        }
    }

    It 'replaces a key that hides an identifier, and gives two such keys two names' {
        $one = ConvertTo-EncodedText -Text $script:HiddenPayload
        $two = ConvertTo-EncodedText -Text ('??>zone;' + '00000000-0000-0000-0000-000000000002' + ';0')
        $json = '{"count": 1, "map": {"' + $one + '": 1, "' + $two + '": 2, "plainKey": 3}}'
        $out = ConvertTo-RedactedTopologyFixture -Text $json
        $out.Contains($one, [System.StringComparison]::Ordinal) | Should -BeFalse
        $out.Contains($two, [System.StringComparison]::Ordinal) | Should -BeFalse
        @((ConvertFrom-Json -InputObject $out).map.PSObject.Properties.Name) | Should -Be @('<encoded-id>', '<encoded-id>-2', 'plainKey')
    }

    It 'is stable: the output of a document with an encoded identifier redacted again changes nothing, and the registry holds none of it' {
        $registry = @{}
        $once = ConvertTo-RedactedTopologyFixture -Text (Get-ZoneText -InternalId (ConvertTo-EncodedText -Text $script:HiddenPayload)) -Registry $registry
        ConvertTo-NormalizedText -Text (ConvertTo-RedactedTopologyFixture -Text $once) | Should -BeExactly (ConvertTo-NormalizedText -Text $once)
        (@($registry.Keys) + @($registry.Values)) -join ' ' | Should -Not -Match 'zone;|0123456789ab|Pz8'
    }

    It 'is read by the gate form: a fixture that holds such a value is refused, naming the class and never the value' {
        $encoded = ConvertTo-EncodedText -Text $script:HiddenPayload
        $thrown = $null
        try { Assert-RedactedTopologyFixture -Text (Get-ZoneText -InternalId $encoded) } catch { $thrown = $_ }
        # The zone is not redacted in this text (its names are real), so the refusal can also come from the names: the class that this test is about is named.
        $thrown | Should -Not -BeNullOrEmpty
        $thrown.Exception | Should -BeOfType ([System.InvalidOperationException])
        $thrown.Exception.Message | Should -Match 'encoded identifier'
        $thrown.Exception.Message.Contains($encoded, [System.StringComparison]::Ordinal) | Should -BeFalse
        $thrown.Exception.Message | Should -Not -Match '0123456789ab|zone;'
    }

    It 'is read by the gate form on a fixture that is redacted in every other way, in each form of the text: <Form>' -ForEach $script:EncodedFormCase {
        $encoded = ConvertTo-EncodedText -Text $script:HiddenPayload -Alphabet $Alphabet -NoPadding:$NoPadding
        $clean = ConvertTo-RedactedTopologyFixture -Text (Get-ZoneText -InternalId 'x')
        { Assert-RedactedTopologyFixture -Text $clean } | Should -Not -Throw
        $planted = $clean.Replace('"internalId": "x"', '"internalId": "' + $encoded + '"')
        $planted | Should -Not -BeExactly $clean
        { Assert-RedactedTopologyFixture -Text $planted } | Should -Throw -ExpectedMessage '*encoded identifier*'
    }

    It 'passes the gate form for the output of the converter, for plain encoded words and for the words that only look encoded' {
        $out = ConvertTo-RedactedTopologyFixture -Text (Get-ZoneText -InternalId (ConvertTo-EncodedText -Text $script:HiddenPayload))
        { Assert-RedactedTopologyFixture -Text $out } | Should -Not -Throw
        $plain = ConvertTo-RedactedTopologyFixture -Text (Get-ZoneText -InternalId (ConvertTo-EncodedText -Text 'ImmutableZoneIdentity;zone;0') -Extra 'maxNumberOfVirtualNetworkLinksWithRegistration')
        { Assert-RedactedTopologyFixture -Text $plain } | Should -Not -Throw
    }

    It 'reads the decoded text for the names that the gate is given, as the converter does' {
        $clean = ConvertTo-RedactedTopologyFixture -Text (Get-ZoneText -InternalId 'x')
        $planted = $clean.Replace('"internalId": "x"', '"internalId": "' + (ConvertTo-EncodedText -Text 'label;vnet-contoso-prod;active') + '"')
        { Assert-RedactedTopologyFixture -Text $planted } | Should -Not -Throw
        { Assert-RedactedTopologyFixture -Text $planted -KnownName @('vnet-contoso-prod') } | Should -Throw -ExpectedMessage '*encoded identifier*'
    }
}

Describe 'ConvertTo-RedactedTopologyFixture: a hardware address' {
    BeforeAll {
        function Get-NicText {
            param([Parameter(Mandatory)][string]$Mac)
            ConvertTo-Json -Depth 10 -InputObject ([ordered]@{ count = 1; data = @([ordered]@{ name = 'nic-contoso-prod'; type = 'microsoft.network/networkinterfaces'; location = 'westus'; properties = [ordered]@{ macAddress = $Mac; nicType = 'Standard' } }) })
        }
    }

    It 'replaces a hardware address (<Case>) with the fixed word, and keeps the member' -ForEach $script:MacSpellingCase {
        $text = Get-NicText -Mac $Value
        $out = ConvertTo-RedactedTopologyFixture -Text $text
        $out.IndexOf($Value, [System.StringComparison]::OrdinalIgnoreCase) | Should -BeLessThan 0
        (ConvertFrom-Json -InputObject $out).data[0].properties.macAddress | Should -BeExactly '<mac-address>'
        (Compare-JsonKeyPaths -Reference $text -Difference $out).Equal | Should -BeTrue
    }

    It 'keeps what is no hardware address: <Case>' -ForEach $script:NotMacCase {
        $out = ConvertTo-RedactedTopologyFixture -Text (Get-NicText -Mac $Value)
        (ConvertFrom-Json -InputObject $out).data[0].properties.macAddress | Should -BeExactly $Value
    }

    It 'replaces a hardware address that is part of a longer text, and each of two' {
        $out = ConvertTo-RedactedTopologyFixture -Text (Get-NicText -Mac 'link 02-00-00-12-34-ab and 02:00:00:56:78:cd up')
        (ConvertFrom-Json -InputObject $out).data[0].properties.macAddress | Should -BeExactly 'link <mac-address> and <mac-address> up'
    }

    It 'is stable, and is refused by the gate form when it is left in a fixture, naming the class and never the value' {
        $once = ConvertTo-RedactedTopologyFixture -Text (Get-NicText -Mac '02-00-00-12-34-ab')
        ConvertTo-NormalizedText -Text (ConvertTo-RedactedTopologyFixture -Text $once) | Should -BeExactly (ConvertTo-NormalizedText -Text $once)
        { Assert-RedactedTopologyFixture -Text $once } | Should -Not -Throw
        $thrown = $null
        try { Assert-RedactedTopologyFixture -Text $once.Replace('<mac-address>', '02-00-00-12-34-ab') } catch { $thrown = $_ }
        $thrown | Should -Not -BeNullOrEmpty
        $thrown.Exception | Should -BeOfType ([System.InvalidOperationException])
        $thrown.Exception.Message | Should -Match 'MAC address'
        $thrown.Exception.Message | Should -Not -Match '02-00-00'
    }
}

Describe 'ConvertTo-RedactedTopologyFixture: the words of the API inside resource ids (a second provider, a region, the names of a marketplace image) and the name of a resource group' {
    BeforeAll {
        function Get-IdDocumentText {
            param([Parameter(Mandatory)][string]$Id, [string]$Name = 'x', [string]$Type = 'microsoft.compute/virtualmachines', [string]$Location = 'westus')
            ConvertTo-Json -Depth 10 -InputObject ([ordered]@{ data = @([ordered]@{ id = $Id; name = $Name; type = $Type; location = $Location }) })
        }
    }

    It 'keeps the namespace of an extension resource: the policy assignment of a management group names the group and the assignment and nothing of the provider' {
        $scope = '/providers/Microsoft.Management/managementGroups/mg-contoso-root'
        $document = ConvertTo-Json -Depth 10 -InputObject ([ordered]@{ data = @([ordered]@{
                        id = $scope + '/providers/Microsoft.Authorization/policyAssignments/pa-contoso-deny'
                        name = 'pa-contoso-deny'
                        type = 'Microsoft.Authorization/policyAssignments'
                        properties = [ordered]@{ scope = $scope; policyDefinitionId = $scope + '/providers/Microsoft.Authorization/policyDefinitions/pd-contoso-deny' }
                    }) })
        $out = ConvertTo-RedactedTopologyFixture -Text $document
        $row = (ConvertFrom-Json -InputObject $out).data[0]
        $row.id | Should -BeExactly '/providers/Microsoft.Management/managementGroups/res-1/providers/Microsoft.Authorization/policyAssignments/res-2'
        $row.name | Should -BeExactly 'res-2'
        $row.type | Should -BeExactly 'Microsoft.Authorization/policyAssignments'
        $row.properties.scope | Should -BeExactly '/providers/Microsoft.Management/managementGroups/res-1'
        $row.properties.policyDefinitionId | Should -BeExactly '/providers/Microsoft.Management/managementGroups/res-1/providers/Microsoft.Authorization/policyDefinitions/res-3'
        $out | Should -Not -Match 'mg-contoso-root|pa-contoso-deny|pd-contoso-deny|<name-'
    }

    It 'keeps the namespace of a second provider after a resource id too: a role assignment on a virtual machine' {
        $id = "/subscriptions/$script:Sub/resourceGroups/rg-contoso-prod/providers/Microsoft.Compute/virtualMachines/vm-sql-prod/providers/Microsoft.Authorization/roleAssignments/pa-contoso-reader"
        $out = ConvertTo-RedactedTopologyFixture -Text (Get-IdDocumentText -Id $id -Name 'pa-contoso-reader' -Type 'Microsoft.Authorization/roleAssignments')
        (ConvertFrom-Json -InputObject $out).data[0].id | Should -BeExactly '/subscriptions/<guid-1>/resourceGroups/rg-1/providers/Microsoft.Compute/virtualMachines/vm-1/providers/Microsoft.Authorization/roleAssignments/res-1'
        $out | Should -Not -Match 'vm-sql-prod|pa-contoso-reader|<name-'
    }

    It 'keeps a region, and the names of a marketplace image, in the id of an image, in any letter case, and everything that holds the region in the document' {
        $image = "/Subscriptions/$script:Sub/Providers/Microsoft.Compute/Locations/westus/Publishers/Canonical/ArtifactTypes/VMImage/Offers/0001-com-ubuntu-server-jammy/Skus/22_04-lts-gen2/Versions/22.04.202604270"
        $document = ConvertTo-Json -Depth 10 -InputObject ([ordered]@{ data = @([ordered]@{
                        id = $image
                        location = 'westus'
                        name = '22.04.202604270'
                        properties = [ordered]@{ storageProfile = [ordered]@{ imageReference = [ordered]@{ publisher = 'Canonical'; offer = '0001-com-ubuntu-server-jammy'; sku = '22_04-lts-gen2'; exactVersion = '22.04.202604270' } } }
                    }) })
        $out = ConvertTo-RedactedTopologyFixture -Text $document
        $row = (ConvertFrom-Json -InputObject $out).data[0]
        $row.id | Should -BeExactly '/Subscriptions/<guid-1>/Providers/Microsoft.Compute/Locations/westus/Publishers/Canonical/ArtifactTypes/VMImage/Offers/0001-com-ubuntu-server-jammy/Skus/22_04-lts-gen2/Versions/22.04.202604270'
        $row.location | Should -BeExactly 'westus'
        $row.name | Should -BeExactly '22.04.202604270'
        $row.properties.storageProfile.imageReference.publisher | Should -BeExactly 'Canonical'
        $row.properties.storageProfile.imageReference.offer | Should -BeExactly '0001-com-ubuntu-server-jammy'
        $row.properties.storageProfile.imageReference.sku | Should -BeExactly '22_04-lts-gen2'
        $row.properties.storageProfile.imageReference.exactVersion | Should -BeExactly '22.04.202604270'
        $out | Should -Not -Match '<name-|res-'
    }

    It 'keeps the names of the marketplace chain in a lower-case id as well' {
        $out = ConvertTo-RedactedTopologyFixture -Text (Get-IdDocumentText -Id '/subscriptions/x/providers/microsoft.compute/locations/westus/publishers/canonical/artifacttypes/vmimage/offers/o1/skus/s1/versions/v1')
        (ConvertFrom-Json -InputObject $out).data[0].id | Should -BeExactly '/subscriptions/x/providers/microsoft.compute/locations/westus/publishers/canonical/artifacttypes/vmimage/offers/o1/skus/s1/versions/v1'
    }

    It 'replaces the names of a gallery image: its versions are named by the tenant, and only the id of a marketplace image is public' {
        $id = "/subscriptions/$script:Sub/resourceGroups/rg-contoso-prod/providers/Microsoft.Compute/galleries/gal-contoso/images/img-payroll/versions/1.0.0"
        $out = ConvertTo-RedactedTopologyFixture -Text (Get-IdDocumentText -Id $id -Type 'microsoft.compute/galleries/images/versions')
        $id2 = (ConvertFrom-Json -InputObject $out).data[0].id
        $id2 | Should -BeExactly '/subscriptions/<guid-1>/resourceGroups/rg-1/providers/Microsoft.Compute/galleries/res-1/images/res-2/versions/res-3'
        $out | Should -Not -Match 'gal-contoso|img-payroll'
    }

    It 'keeps the region after locations in any provider, and replaces the names of the tenant after it' {
        $id = "/subscriptions/$script:Sub/providers/Microsoft.Sql/locations/westus/longTermRetentionServers/srv-contoso/longTermRetentionDatabases/db-payroll"
        $out = ConvertTo-RedactedTopologyFixture -Text (Get-IdDocumentText -Id $id -Type 'microsoft.sql/locations/longtermretentionservers/longtermretentiondatabases')
        (ConvertFrom-Json -InputObject $out).data[0].id | Should -BeExactly '/subscriptions/<guid-1>/providers/Microsoft.Sql/locations/westus/longTermRetentionServers/res-1/longTermRetentionDatabases/res-2'
        $out | Should -Not -Match 'srv-contoso|db-payroll'
    }

    It 'replaces the names of the tenant after a region in a provider that is not Microsoft.Compute: the marketplace chain is public only under Microsoft.Compute' {
        $id = "/subscriptions/$script:Sub/providers/Microsoft.Contoso/locations/westus/publishers/pub-contoso/offers/off-payroll"
        $out = ConvertTo-RedactedTopologyFixture -Text (Get-IdDocumentText -Id $id -Type 'microsoft.contoso/locations/publishers/offers')
        (ConvertFrom-Json -InputObject $out).data[0].id | Should -BeExactly '/subscriptions/<guid-1>/providers/Microsoft.Contoso/locations/westus/publishers/res-1/offers/res-2'
        $out | Should -Not -Match 'pub-contoso|off-payroll'
    }

    It 'reads the first type again after a second provider: a gallery after a region is not a marketplace chain' {
        $id = "/subscriptions/$script:Sub/providers/Microsoft.Compute/locations/westus/providers/Microsoft.Compute/galleries/gal-contoso/images/img-payroll/versions/1.0.0"
        $out = ConvertTo-RedactedTopologyFixture -Text (Get-IdDocumentText -Id $id -Type 'microsoft.compute/galleries/images/versions')
        (ConvertFrom-Json -InputObject $out).data[0].id | Should -BeExactly '/subscriptions/<guid-1>/providers/Microsoft.Compute/locations/westus/providers/Microsoft.Compute/galleries/res-1/images/res-2/versions/res-3'
        $out | Should -Not -Match 'gal-contoso|img-payroll'
    }

    It 'names a resource group by one placeholder in its id, its name member and every member that holds it' {
        $document = ConvertTo-Json -Depth 10 -InputObject ([ordered]@{ data = @(
                    [ordered]@{ id = "/subscriptions/$script:Sub/resourceGroups/rg-contoso-prod"; name = 'rg-contoso-prod'; type = 'microsoft.resources/subscriptions/resourcegroups'; location = 'westus'; tags = [ordered]@{} }
                    [ordered]@{ id = "/subscriptions/$script:Sub/resourceGroups/rg-contoso-prod/providers/Microsoft.Network/virtualNetworks/vnet-contoso-prod"; name = 'vnet-contoso-prod'; type = 'microsoft.network/virtualnetworks'; resourceGroup = 'rg-contoso-prod' }
                ) })
        $out = ConvertTo-RedactedTopologyFixture -Text $document
        $rows = @((ConvertFrom-Json -InputObject $out).data)
        $rows[0].id | Should -BeExactly '/subscriptions/<guid-1>/resourceGroups/rg-1'
        $rows[0].name | Should -BeExactly 'rg-1'
        $rows[1].resourceGroup | Should -BeExactly 'rg-1'
        $rows[1].id | Should -Match '/resourceGroups/rg-1/providers/'
        $out | Should -Not -Match 'rg-contoso-prod|res-'
    }
}

Describe 'Get-JsonKeyPath' {
    It 'lists the key paths of a document, sorted ordinally, with an array item written []' {
        $paths = @(Get-JsonKeyPath -Json '{"b": {"c": 1, "a": [1, 2]}, "A": [{"x": 1}, {"y": 2}], "z": null}')
        $paths | Should -Be @('A', 'A[]', 'A[].x', 'A[].y', 'b', 'b.a', 'b.a[]', 'b.c', 'z')
    }

    It 'counts the path of an empty array and not the path of an item it does not have' {
        $paths = @(Get-JsonKeyPath -Json '{"a": [], "b": {}}')
        $paths | Should -Be @('a', 'b')
    }

    It 'reads the keys of the items of every element: the union' {
        $paths = @(Get-JsonKeyPath -Json '{"a": [{"x": 1}, {"y": 2}, {"x": 3, "z": [4]}]}')
        $paths | Should -Be @('a', 'a[]', 'a[].x', 'a[].y', 'a[].z', 'a[].z[]')
    }

    It 'does not care about values, key order or white space' {
        $one = @(Get-JsonKeyPath -Json '{"a":1,"b":{"c":"x"}}')
        $two = @(Get-JsonKeyPath -Json "{ `"b`": { `"c`": 99 },`n `"a`": 5 }")
        $one | Should -Be $two
    }

    It 'compares keys in letter case' {
        @(Get-JsonKeyPath -Json '{"Name": 1, "name": 2}') | Should -Be @('Name', 'name')
    }

    It 'lists the path of a tags object and not its members, which are the user''s data and not the shape of the API' {
        @(Get-JsonKeyPath -Json '{"tags": {"owner": "a", "ticket": "b"}, "x": {"tags": {"k": 1}}, "list": [{"tags": {"m": 2}}]}') | Should -Be @('list', 'list[]', 'list[].tags', 'tags', 'x', 'x.tags')
        @(Get-JsonKeyPath -Json '{"tags": [1]}') | Should -Be @('tags', 'tags[]')
    }

    # The key paths agree with the driver, which empties tags in any letter case, and are sorted by code point whatever the culture.
    It 'lists the path of a member called Tags in any letter case and not its members' {
        @(Get-JsonKeyPath -Json '{"Tags": {"owner": 1}, "TAGS": {"x": 1}, "x": {"tAgS": {"k": 1}}}') | Should -Be @('TAGS', 'Tags', 'x', 'x.tAgS')
    }

    It 'sorts keys that differ in letter case by code point, not by the culture' {
        @(Get-JsonKeyPath -Json '{"a": 1, "B": 2, "c": 3, "A": 4}') | Should -Be @('A', 'B', 'a', 'c')
        $saved = [System.Globalization.CultureInfo]::CurrentCulture
        try {
            [System.Globalization.CultureInfo]::CurrentCulture = [System.Globalization.CultureInfo]::GetCultureInfo('cs-CZ')
            @(Get-JsonKeyPath -Json '{"h": 1, "ch": 2}') | Should -Be @('ch', 'h')
        }
        finally { [System.Globalization.CultureInfo]::CurrentCulture = $saved }
    }

    It 'reads a document that was parsed already as well as text' {
        $parsed = ConvertFrom-Json -InputObject '{"a": {"b": [1]}}'
        @(Get-JsonKeyPath -Json $parsed) | Should -Be @('a', 'a.b', 'a.b[]')
    }

    It 'returns a list for a root that is a list and for a scalar root: the path of the root is empty' {
        @(Get-JsonKeyPath -Json '[{"a": 1}]') | Should -Be @('[]', '[].a')
        @(Get-JsonKeyPath -Json '5') | Should -HaveCount 0
    }

    It 'throws for text that is not JSON' {
        { Get-JsonKeyPath -Json 'not json' } | Should -Throw
    }
}

Describe 'Compare-JsonKeyPaths' {
    It 'finds two documents equal when they differ only in values, and in the values that a redactor changes' {
        $result = Compare-JsonKeyPaths -Reference '{"addr": "10.0.0.4", "n": {"a": 1}}' -Difference '{"addr": "<ip-1>", "n": {"a": 2}}'
        $result.Equal | Should -BeTrue
        @($result.OnlyInReference) | Should -HaveCount 0
        @($result.OnlyInDifference) | Should -HaveCount 0
    }

    It 'names the path that only the reference has and the path that only the other document has' {
        $result = Compare-JsonKeyPaths -Reference '{"a": 1, "b": {"c": 1, "d": 2}}' -Difference '{"a": 1, "b": {"c": 1, "e": 2}, "f": 3}'
        $result.Equal | Should -BeFalse
        @($result.OnlyInReference) | Should -Be @('b.d')
        @($result.OnlyInDifference) | Should -Be @('b.e', 'f')
    }

    It 'sees a value that changed kind: a scalar that became an object, and a list that became empty' {
        $scalar = Compare-JsonKeyPaths -Reference '{"a": 1}' -Difference '{"a": {"b": 1}}'
        $scalar.Equal | Should -BeFalse
        @($scalar.OnlyInDifference) | Should -Be @('a.b')
        $empty = Compare-JsonKeyPaths -Reference '{"a": [1]}' -Difference '{"a": []}'
        $empty.Equal | Should -BeFalse
        @($empty.OnlyInReference) | Should -Be @('a[]')
    }

    It 'is the check that a redacted document keeps the shape of the original' {
        $live = Get-LiveTopologyText
        $out = ConvertTo-RedactedTopologyFixture -Text $live
        (Compare-JsonKeyPaths -Reference $live -Difference $out).Equal | Should -BeTrue
    }

    It 'accepts documents that were parsed already' {
        (Compare-JsonKeyPaths -Reference (ConvertFrom-Json -InputObject '{"a": 1}') -Difference '{"a": 2}').Equal | Should -BeTrue
    }
}

# The fixture of a policy assignment is built from what it may keep (ConvertTo-PolicyAssignmentFixtureText), and every fixture under policy/
# must pass Assert-PolicyFixtureNoFreeText. Every document here is made up; a value that is shaped like a secret is built at run time from fragments.
BeforeDiscovery {
    $script:PersonTimeName = @('createdOn', 'createdAt', 'createdBy', 'createdByType', 'updatedOn', 'updatedAt', 'updatedBy', 'assignedOn', 'assignedAt', 'assignedBy', 'lastModifiedOn', 'lastModifiedAt', 'lastModifiedBy', 'lastModifiedByType', 'modifiedOn', 'modifiedAt', 'modifiedBy')
    $script:PersonTimeCase = @(foreach ($container in @('systemData', 'metadata')) {
            foreach ($name in $script:PersonTimeName) {
                @{ Container = $container; Member = $name; Spelling = 'camel' }
                @{ Container = $container; Member = ($name.Substring(0, 1).ToUpperInvariant() + $name.Substring(1)); Spelling = 'Pascal' }
            }
        })
    $script:OtherSpellingCase = @(
        @{ Spelling = 'snake case'; Member = 'created_on' }
        @{ Spelling = 'dashes'; Member = 'last-modified-by' }
        @{ Spelling = 'upper case'; Member = 'CREATEDBY' }
        @{ Spelling = 'upper snake case'; Member = 'LAST_MODIFIED_AT' }
    )
    # The places of an assignment where a person can type, and one value of each kind that no fixture may hold.
    $script:TypedPlace = @(
        @{ Place = 'the description'; Path = 'properties.description' }
        @{ Place = 'the display name'; Path = 'properties.displayName' }
        @{ Place = 'a non-compliance message'; Path = 'properties.nonComplianceMessages[0].message' }
        @{ Place = 'the reference of a non-compliance message'; Path = 'properties.nonComplianceMessages[0].policyDefinitionReferenceId' }
        @{ Place = 'a value of the metadata'; Path = 'properties.metadata.assignedBy' }
        @{ Place = 'a key of the metadata that the user chose'; Path = 'properties.metadata.userKey' }
        @{ Place = 'a value of the system data'; Path = 'systemData.createdBy' }
        @{ Place = 'a parameter value'; Path = 'properties.parameters.tagName.value' }
        @{ Place = 'a parameter value in a list'; Path = 'properties.parameters.listOfAllowedLocations.value[1]' }
        @{ Place = 'a member of a parameter besides its value'; Path = 'properties.parameters.tagName.reference' }
        @{ Place = 'a member that the sanitizer does not know'; Path = 'properties.extraNote' }
        @{ Place = 'the version of the definition'; Path = 'properties.definitionVersion' }
        @{ Place = 'the instance id'; Path = 'properties.instanceId' }
        @{ Place = 'the principal of the identity'; Path = 'identity.principalId' }
        @{ Place = 'the next link of the list'; Path = 'nextLink' }
    )
}

Describe 'ConvertTo-PolicyAssignmentFixtureText: the fixture of an assignment keeps its structure and nothing that a person typed' {
    BeforeAll {
        # An answer of the policy assignments read with the words that no fixture may hold in every place where a person can type (made up; the secret-shaped value is built from fragments).
        function Get-PlantedAnswer {
            $secret = 'gh' + 'p_' + ('A1b2' * 9)
            [ordered]@{
                value    = @(
                    [ordered]@{
                        properties = [ordered]@{
                            displayName           = 'Guardrail of the Frobnicate program'
                            description           = 'See the wiki: /wiki/Frobnicate/Runbook'
                            policyDefinitionId    = '/providers/Microsoft.Authorization/policyDefinitions/res-3'
                            definitionVersion     = '1.*.*'
                            scope                 = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-1'
                            notScopes             = @('/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-2', 'a free sentence in a scope list')
                            parameters            = [ordered]@{
                                effect                 = [ordered]@{ value = 'Deny' }
                                listOfAllowedLocations = [ordered]@{ value = @('eastus', 'Frobnicate-region', 'westus2') }
                                tagName                = [ordered]@{ value = 'Quuxcenter' }
                                maxAge                 = [ordered]@{ value = 90 }
                                enabled                = [ordered]@{ value = $true }
                                withReference          = [ordered]@{ value = 'x'; reference = 'frobref' }
                            }
                            metadata              = [ordered]@{ assignedBy = 'Jane Q Person'; createdBy = '00000000-0000-0000-0000-000000000001'; createdOn = '2026-11-09T12:01:02.3456789Z'; updatedOn = '2026-11-09T12:01:02Z'; Quuxcenter = 'free'; parameterScopes = [ordered]@{ effect = '/subscriptions/x/resourceGroups/y' } }
                            enforcementMode       = 'Default'
                            nonComplianceMessages = @([ordered]@{ message = "Contact the Frobnicate team: $secret"; policyDefinitionReferenceId = 'frobref' }, [ordered]@{ message = 'second message of Quuxcenter' })
                            instanceId            = '00000000-0000-0000-0000-000000000003'
                            overrides             = @([ordered]@{ kind = 'policyEffect'; value = 'Audit' })
                        }
                        systemData = [ordered]@{ createdBy = 'jane.person@example.test'; createdByType = 'User'; createdAt = '2026-11-09T12:00:00Z'; lastModifiedBy = 'Jane Q Person'; lastModifiedAt = '2026-11-09T13:00:00Z'; revision = 7 }
                        identity   = [ordered]@{ type = 'SystemAssigned'; principalId = '22222222-2222-2222-2222-222222222222'; tenantId = '00000000-0000-0000-0000-000000000004'; userAssignedIdentities = [ordered]@{ '/subscriptions/x/resourceGroups/y/providers/Microsoft.ManagedIdentity/userAssignedIdentities/frobid' = [ordered]@{ clientId = 'c' } } }
                        location   = 'eastus'
                        id         = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-1/providers/Microsoft.Authorization/policyAssignments/pa-sample'
                        type       = 'Microsoft.Authorization/policyAssignments'
                        name       = 'pa-sample'
                    }
                )
                nextLink = 'https://example.test/next?skiptoken=abc'
            }
        }
        $script:PlantedSecret = 'gh' + 'p_' + ('A1b2' * 9)
        $script:PlantedWord = @('Frobnicate', 'Quuxcenter', 'Jane Q Person', 'jane.person@', '/wiki/', 'wiki', '2026-11-09', 'second message', 'a free sentence', 'frobref', 'frobid', 'skiptoken', 'example.test',
            '0000-000000000003', '22222222-2222', '0000-000000000004', '0000-000000000001', $script:PlantedSecret)
        function ConvertTo-Node { param([Parameter(Mandatory)][string]$Text) , [System.Text.Json.Nodes.JsonNode]::Parse($Text) }
        $script:Text = ConvertTo-Json -InputObject (Get-PlantedAnswer) -Depth 30
        $script:Out = ConvertTo-PolicyAssignmentFixtureText -Text $script:Text
        $script:OutNode = ConvertTo-Node -Text $script:Out
        $script:Item = $script:OutNode['value'][0]
    }

    It 'leaves none of the made-up words: the description, the display name, the messages, the people and the times, the ids of the identities and the text of a parameter are all gone' {
        foreach ($word in $script:PlantedWord) { $script:Out.Contains($word) | Should -BeFalse -Because "the word '$word' must not survive" }
    }

    It 'keeps what the guardrails module reads back: the name of the assignment, its policyDefinitionId and the effect value' {
        $script:Item['name'].GetValue[string]() | Should -BeExactly 'pa-sample'
        $script:Item['properties']['policyDefinitionId'].GetValue[string]() | Should -BeExactly '/providers/Microsoft.Authorization/policyDefinitions/res-3'
        $script:Item['properties']['parameters']['effect']['value'].GetValue[string]() | Should -BeExactly 'Deny'
    }

    It 'keeps the id, the type, the location, the identity type, the scope, the scopes that are left out and the enforcement mode' {
        $script:Item['id'].GetValue[string]() | Should -Match 'policyAssignments/pa-sample\z'
        $script:Item['type'].GetValue[string]() | Should -BeExactly 'Microsoft.Authorization/policyAssignments'
        $script:Item['location'].GetValue[string]() | Should -BeExactly 'eastus'
        $script:Item['identity']['type'].GetValue[string]() | Should -BeExactly 'SystemAssigned'
        $script:Item['properties']['scope'].GetValue[string]() | Should -Match '/resourceGroups/rg-1\z'
        $script:Item['properties']['notScopes'][0].GetValue[string]() | Should -Match '/resourceGroups/rg-2\z'
        $script:Item['properties']['notScopes'][1].GetValue[string]() | Should -BeExactly ''
        $script:Item['properties']['enforcementMode'].GetValue[string]() | Should -BeExactly 'Default'
    }

    It 'keeps the names of the parameters, and a value only when it is a boolean, a number, a word of the policy effects or a public region; any other text of a parameter is the empty string' {
        $parameters = $script:Item['properties']['parameters']
        @($parameters.AsObject().GetEnumerator() | ForEach-Object { $_.Key }) | Should -Be @('effect', 'listOfAllowedLocations', 'tagName', 'maxAge', 'enabled', 'withReference')
        $parameters['listOfAllowedLocations']['value'][0].GetValue[string]() | Should -BeExactly 'eastus'
        $parameters['listOfAllowedLocations']['value'][1].GetValue[string]() | Should -BeExactly ''
        $parameters['listOfAllowedLocations']['value'][2].GetValue[string]() | Should -BeExactly 'westus2'
        $parameters['tagName']['value'].GetValue[string]() | Should -BeExactly ''
        $parameters['maxAge']['value'].GetValue[int]() | Should -Be 90
        $parameters['enabled']['value'].GetValue[bool]() | Should -BeTrue
        $parameters['withReference']['value'].GetValue[string]() | Should -BeExactly ''
        $parameters['withReference']['reference'].GetValue[string]() | Should -BeExactly ''
    }

    It 'replaces the message of every non-compliance message, the second as well as the first, and keeps the list as long as it was' {
        $messages = $script:Item['properties']['nonComplianceMessages']
        $messages.Count | Should -Be 2
        $messages[0]['message'].GetValue[string]() | Should -BeExactly ''
        $messages[1]['message'].GetValue[string]() | Should -BeExactly ''
        $messages[0]['policyDefinitionReferenceId'].GetValue[string]() | Should -BeExactly ''
    }

    It 'keeps of the metadata only the keys that the portal writes, each as the constant, and drops the key that the user chose; the system data keeps its keys as constants and a number as 0' {
        $metadata = $script:Item['properties']['metadata']
        @($metadata.AsObject().GetEnumerator() | ForEach-Object { $_.Key }) | Should -Be @('assignedBy', 'createdBy', 'createdOn', 'updatedOn', 'parameterScopes')
        foreach ($key in 'assignedBy', 'createdBy', 'createdOn', 'updatedOn') { $metadata[$key].GetValue[string]() | Should -BeExactly '' -Because $key }
        $metadata['parameterScopes']['effect'].GetValue[string]() | Should -BeExactly ''
        $system = $script:Item['systemData']
        @($system.AsObject().GetEnumerator() | ForEach-Object { $_.Key }) | Should -Be @('createdBy', 'createdByType', 'createdAt', 'lastModifiedBy', 'lastModifiedAt', 'revision')
        foreach ($key in 'createdBy', 'createdByType', 'createdAt', 'lastModifiedBy', 'lastModifiedAt') { $system[$key].GetValue[string]() | Should -BeExactly '' -Because $key }
        $system['revision'].GetValue[int]() | Should -Be 0
    }

    It 'makes every string of a member that it does not know the empty string and every number 0, keeps a boolean and a null, and keeps the shape of lists and objects' {
        $text = '{"value":[{"properties":{"extra":{"name":"x","count":5,"ratio":2.5,"flag":true,"off":false,"nothing":null,"list":["a",1,false,null,{"k":"v"}]}}}]}'
        $node = ConvertTo-Node -Text (ConvertTo-PolicyAssignmentFixtureText -Text $text)
        $extra = $node['value'][0]['properties']['extra']
        $extra['name'].GetValue[string]() | Should -BeExactly ''
        $extra['count'].GetValue[int]() | Should -Be 0
        $extra['ratio'].ToJsonString() | Should -BeExactly '0'
        $extra['flag'].GetValue[bool]() | Should -BeTrue
        $extra['off'].GetValue[bool]() | Should -BeFalse
        $null -eq $extra['nothing'] | Should -BeTrue
        $extra['list'].Count | Should -Be 5
        $extra['list'][0].GetValue[string]() | Should -BeExactly ''
        $extra['list'][1].GetValue[int]() | Should -Be 0
        $extra['list'][3] | Should -BeNullOrEmpty
        $extra['list'][4]['k'].GetValue[string]() | Should -BeExactly ''
    }

    It 'drops a key that is not an identifier, at any depth: a resource id, a sentence, an empty key and a key that starts with a digit' {
        $text = '{"value":[{"properties":{"extra":{"/subscriptions/x":1,"a sentence":2,"":3,"9lives":4,"fine_key":5,"nested":{"/id":"v","ok":"v"}}}}]}'
        $node = ConvertTo-Node -Text (ConvertTo-PolicyAssignmentFixtureText -Text $text)
        $extra = $node['value'][0]['properties']['extra']
        @($extra.AsObject().GetEnumerator() | ForEach-Object { $_.Key }) | Should -Be @('fine_key', 'nested')
        @($extra['nested'].AsObject().GetEnumerator() | ForEach-Object { $_.Key }) | Should -Be @('ok')
        @($script:Item['identity']['userAssignedIdentities'].AsObject().GetEnumerator()).Count | Should -Be 0
    }

    It 'denies a value that has not the form of what the API puts there: <Case>' -ForEach @(
        @{ Case = 'a policyDefinitionId that is a wiki path'; Json = '{"properties":{"policyDefinitionId":"/wiki/Frobnicate/Runbook"}}'; Path = 'properties.policyDefinitionId' }
        @{ Case = 'a policyDefinitionId that is a sentence'; Json = '{"properties":{"policyDefinitionId":"the Frobnicate definition"}}'; Path = 'properties.policyDefinitionId' }
        @{ Case = 'a scope that is a sentence'; Json = '{"properties":{"scope":"the Frobnicate scope"}}'; Path = 'properties.scope' }
        @{ Case = 'an id that is a sentence'; Json = '{"id":"the Frobnicate assignment"}'; Path = 'id' }
        @{ Case = 'a name with a space'; Json = '{"name":"Frobnicate team"}'; Path = 'name' }
        @{ Case = 'a type that is a sentence'; Json = '{"type":"a Frobnicate type"}'; Path = 'type' }
        @{ Case = 'a location that is not a region'; Json = '{"location":"Frobnicate"}'; Path = 'location' }
        @{ Case = 'an identity type that is not one'; Json = '{"identity":{"type":"Frobnicate"}}'; Path = 'identity.type' }
        @{ Case = 'an enforcement mode that is not one'; Json = '{"properties":{"enforcementMode":"Frobnicate"}}'; Path = 'properties.enforcementMode' }
        @{ Case = 'a scope that is not a string'; Json = '{"properties":{"scope":{"name":"Frobnicate"}}}'; Path = 'properties.scope.name' }
    ) {
        $node = ConvertTo-Node -Text (ConvertTo-PolicyAssignmentFixtureText -Text ('{"value":[' + $Json + ']}'))
        $current = $node['value'][0]
        foreach ($step in $Path.Split('.')) { $current = $current[$step] }
        $current.GetValue[string]() | Should -BeExactly ''
    }

    It 'keeps a word of the policy effects as it is written, in any letter case, and a public region in any letter case, and denies a word that is neither' {
        $text = '{"value":[{"properties":{"parameters":{"a":{"value":"deny"},"b":{"value":"AUDITIFNOTEXISTS"},"c":{"value":"EastUS"},"d":{"value":"global"},"e":{"value":"Deny, then more"},"f":{"value":"Frobnicate"}}}}]}'
        $parameters = (ConvertTo-Node -Text (ConvertTo-PolicyAssignmentFixtureText -Text $text))['value'][0]['properties']['parameters']
        $parameters['a']['value'].GetValue[string]() | Should -BeExactly 'deny'
        $parameters['b']['value'].GetValue[string]() | Should -BeExactly 'AUDITIFNOTEXISTS'
        $parameters['c']['value'].GetValue[string]() | Should -BeExactly 'EastUS'
        $parameters['d']['value'].GetValue[string]() | Should -BeExactly 'global'
        $parameters['e']['value'].GetValue[string]() | Should -BeExactly ''
        $parameters['f']['value'].GetValue[string]() | Should -BeExactly ''
    }

    It 'cleans a parameter value that is a list or an object member by member, and a parameter that is not wrapped in a value member the same way' {
        $text = '{"value":[{"properties":{"parameters":{"a":{"value":{"mode":"Deny","owner":"Frobnicate","/id":"x","n":3}},"b":"Frobnicate","c":"Audit","d":[true,"Frobnicate","westus"]}}}]}'
        $parameters = (ConvertTo-Node -Text (ConvertTo-PolicyAssignmentFixtureText -Text $text))['value'][0]['properties']['parameters']
        $parameters['a']['value']['mode'].GetValue[string]() | Should -BeExactly 'Deny'
        $parameters['a']['value']['owner'].GetValue[string]() | Should -BeExactly ''
        $parameters['a']['value']['n'].GetValue[int]() | Should -Be 3
        @($parameters['a']['value'].AsObject().GetEnumerator() | ForEach-Object { $_.Key }) | Should -Be @('mode', 'owner', 'n')
        $parameters['b'].GetValue[string]() | Should -BeExactly ''
        $parameters['c'].GetValue[string]() | Should -BeExactly 'Audit'
        $parameters['d'][0].GetValue[bool]() | Should -BeTrue
        $parameters['d'][1].GetValue[string]() | Should -BeExactly ''
        $parameters['d'][2].GetValue[string]() | Should -BeExactly 'westus'
    }

    It 'keeps the number and the order of the assignments, and a bare list, a single assignment and the next link of a list are handled' {
        $two = '{"value":[{"name":"first"},{"name":"second"},{"name":"third"}],"nextLink":"https://example.test/next"}'
        $node = ConvertTo-Node -Text (ConvertTo-PolicyAssignmentFixtureText -Text $two)
        @($node['value'] | ForEach-Object { $_['name'].GetValue[string]() }) | Should -Be @('first', 'second', 'third')
        $node['nextLink'].GetValue[string]() | Should -BeExactly ''
        $bare = ConvertTo-Node -Text (ConvertTo-PolicyAssignmentFixtureText -Text '[{"name":"first","properties":{"description":"Frobnicate"}}]')
        $bare[0]['name'].GetValue[string]() | Should -BeExactly 'first'
        $bare[0]['properties']['description'].GetValue[string]() | Should -BeExactly ''
        $single = ConvertTo-Node -Text (ConvertTo-PolicyAssignmentFixtureText -Text '{"name":"only","properties":{"description":"Frobnicate"},"systemData":{"createdBy":"Jane"}}')
        $single['name'].GetValue[string]() | Should -BeExactly 'only'
        $single['properties']['description'].GetValue[string]() | Should -BeExactly ''
        $single['systemData']['createdBy'].GetValue[string]() | Should -BeExactly ''
    }

    It 'is stable under itself: what it returns, it returns unchanged' {
        ConvertTo-PolicyAssignmentFixtureText -Text $script:Out | Should -BeExactly $script:Out
    }

    It 'leaves nothing of a secret-shaped value that a person typed in <Place>' -ForEach $script:TypedPlace {
        $document = ConvertTo-Node -Text $script:Text
        $parts = @([regex]::Matches($Path, '[A-Za-z]+|\[[0-9]+\]') | ForEach-Object { $_.Value })
        $holder = $document['value'][0]
        if ($Path -ceq 'nextLink') { $holder = $document }
        $leaf = $parts[-1]
        foreach ($part in @($parts | Select-Object -SkipLast 1)) {
            if ($Path -ceq 'nextLink') { break }
            if ($part -match '^\[([0-9]+)\]$') { $holder = $holder[[int]$Matches[1]] } else { $holder = $holder[$part] }
        }
        $planted = 'pre-' + $script:PlantedSecret + '-post'
        if ($leaf -match '^\[([0-9]+)\]$') { $holder[[int]$Matches[1]] = [System.Text.Json.Nodes.JsonValue]::Create($planted) }
        else { $holder[$leaf] = [System.Text.Json.Nodes.JsonValue]::Create($planted) }
        $out = ConvertTo-PolicyAssignmentFixtureText -Text $document.ToJsonString()
        $out.Contains($script:PlantedSecret) | Should -BeFalse
        $out.Contains('pre-') | Should -BeFalse
    }

    It 'gives a result that the rule accepts and that the redaction of the fixture then leaves stable: the pipeline of the driver' {
        Assert-PolicyFixtureNoFreeText -Text $script:Out
        $redacted = ConvertTo-RedactedTopologyFixture -Text $script:Out
        Assert-PolicyFixtureNoFreeText -Text $redacted
        Assert-RedactedTopologyFixture -Text $redacted
        foreach ($word in $script:PlantedWord) { $redacted.Contains($word) | Should -BeFalse -Because "the word '$word' must not survive" }
        ($redacted -split "`n" | Where-Object { $_ -match '"(name|id)"' }) -join ' ' | Should -Not -Match 'pa-sample'
    }

    It 'leaves no name of a management group, a custom definition or an assignment that is inherited: the redaction of the fixture replaces each in the ids that stay' {
        $mg = '/providers/Microsoft.Management/managementGroups/mg-frobnicate-platform'
        $sub = '/subscriptions/00000000-0000-0000-0000-000000000000'
        $answer = [ordered]@{ value = @(
                [ordered]@{
                    id         = "$mg/providers/Microsoft.Authorization/policyAssignments/pa-frobnicate-baseline"
                    name       = 'pa-frobnicate-baseline'
                    type       = 'Microsoft.Authorization/policyAssignments'
                    properties = [ordered]@{
                        scope              = $mg
                        policyDefinitionId = "$mg/providers/Microsoft.Authorization/policySetDefinitions/frobnicate-initiative"
                        notScopes          = @("$sub/resourceGroups/rg-frobnicate", "$mg/providers/Microsoft.Management/managementGroups/mg-frobnicate-sandbox")
                        parameters         = [ordered]@{ effect = [ordered]@{ value = 'Audit' } }
                    }
                }
                [ordered]@{ id = "$sub/providers/Microsoft.Authorization/policyAssignments/frobnicate-sub-assignment"; name = 'frobnicate-sub-assignment'; type = 'Microsoft.Authorization/policyAssignments'; properties = [ordered]@{ scope = $sub; policyDefinitionId = "$sub/providers/Microsoft.Authorization/policyDefinitions/frobnicate-custom" } }
            )
        }
        $sanitized = ConvertTo-PolicyAssignmentFixtureText -Text (ConvertTo-Json -InputObject $answer -Depth 10)
        $redacted = ConvertTo-RedactedTopologyFixture -Text $sanitized
        $redacted.ToLowerInvariant().Contains('frobnicate') | Should -BeFalse
        $redacted | Should -Match 'managementGroups/res-[0-9]+/providers/Microsoft\.Authorization/policySetDefinitions/res-[0-9]+'
        $item = (ConvertFrom-Json -InputObject $redacted).value[0]
        $item.properties.parameters.effect.value | Should -BeExactly 'Audit'
        Assert-PolicyFixtureNoFreeText -Text $redacted
        Assert-RedactedTopologyFixture -Text $redacted
    }

    It 'refuses text that is not JSON without putting the text into the message' {
        $failure = $null
        try { $null = ConvertTo-PolicyAssignmentFixtureText -Text 'not json at all, Frobnicate' } catch { $failure = $_ }
        $failure.Exception | Should -BeOfType ([System.FormatException])
        $failure.Exception.Message | Should -Not -Match 'Frobnicate'
    }
}

Describe 'Assert-PolicyFixtureNoFreeText: the rule for every fixture under policy/' {
    BeforeAll {
        $script:PersonTimeName = @('createdOn', 'createdAt', 'createdBy', 'createdByType', 'updatedOn', 'updatedAt', 'updatedBy', 'assignedOn', 'assignedAt', 'assignedBy', 'lastModifiedOn', 'lastModifiedAt', 'lastModifiedBy', 'lastModifiedByType', 'modifiedOn', 'modifiedAt', 'modifiedBy')
        # An assignment with one member that the test chooses, in the system data or in the metadata of its properties.
        function New-PolicyFixtureText {
            [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'A helper of a test that builds a text in memory.')]
            [CmdletBinding()]
            param([Parameter(Mandatory)][string]$Container, [Parameter(Mandatory)][string]$Member, [AllowNull()][object]$Value)
            $item = [ordered]@{ name = 'res-1'; type = 'Microsoft.Authorization/policyAssignments'; properties = [ordered]@{ displayName = ''; enforcementMode = 'Default' } }
            if ($Container -ceq 'metadata') { $item['properties']['metadata'] = [ordered]@{ $Member = $Value } }
            else { $item['systemData'] = [ordered]@{ $Member = $Value } }
            ConvertTo-Json -InputObject ([ordered]@{ value = @($item) }) -Depth 10
        }
        function New-MessageFixtureText {
            [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'A helper of a test that builds a text in memory.')]
            [CmdletBinding()]
            param([Parameter(Mandatory)][AllowNull()][AllowEmptyCollection()][object]$Message)
            ConvertTo-Json -InputObject ([ordered]@{ value = @([ordered]@{ name = 'res-1'; properties = [ordered]@{ nonComplianceMessages = $Message } }) }) -Depth 10
        }
        function Get-Refusal {
            param([Parameter(Mandatory)][string]$Text)
            try { Assert-PolicyFixtureNoFreeText -Text $Text; $null } catch { $_ }
        }
    }

    It 'refuses <Member> in <Container> when it holds a person or a time (<Spelling> spelling)' -ForEach $script:PersonTimeCase {
        $failure = Get-Refusal -Text (New-PolicyFixtureText -Container $Container -Member $Member -Value 'somebody')
        $failure | Should -Not -BeNullOrEmpty
        $failure.Exception | Should -BeOfType ([System.InvalidOperationException])
        $failure.Exception.Message | Should -Match 'names a time or a person'
    }

    It 'refuses the member <Member> in any other spelling that the normal form of the name ignores' -ForEach $script:OtherSpellingCase {
        foreach ($container in 'systemData', 'metadata') {
            (Get-Refusal -Text (New-PolicyFixtureText -Container $container -Member $Member -Value 'somebody')) | Should -Not -BeNullOrEmpty -Because "$Member in $container"
        }
    }

    It 'accepts every one of these members in <Container> when it holds the constant: the empty string, 0, a boolean or a null' -ForEach @(@{ Container = 'systemData' }, @{ Container = 'metadata' }) {
        foreach ($name in $script:PersonTimeName) {
            foreach ($value in @('', 0, $false, $null)) {
                Get-Refusal -Text (New-PolicyFixtureText -Container $Container -Member $name -Value $value) | Should -BeNullOrEmpty -Because "$name in $Container"
            }
        }
    }

    It 'refuses a person or a time that is not a string: a number other than 0, an object and a list that hold anything but constants' {
        foreach ($value in @(1731163262, [ordered]@{ name = 'somebody' }, @('somebody'), @(@{ nested = @('somebody') }))) {
            (Get-Refusal -Text (New-PolicyFixtureText -Container 'systemData' -Member 'createdBy' -Value $value)) | Should -Not -BeNullOrEmpty
        }
        foreach ($value in @([ordered]@{ name = '' }, @('', 0), @(), [ordered]@{})) {
            Get-Refusal -Text (New-PolicyFixtureText -Container 'systemData' -Member 'createdBy' -Value $value) | Should -BeNullOrEmpty
        }
    }

    It 'refuses a time-shaped string under metadata or systemData whatever its member is called, at any depth' {
        foreach ($value in @('2026-11-09T12:01:02Z', '2026-11-09 12:01', '  2026-11-09T12:01:02.3456789Z', '2026-11-09')) {
            foreach ($container in 'systemData', 'metadata') {
                (Get-Refusal -Text (New-PolicyFixtureText -Container $container -Member 'assignedDate' -Value $value)) | Should -Not -BeNullOrEmpty -Because "$value in $container"
                (Get-Refusal -Text (New-PolicyFixtureText -Container $container -Member 'note' -Value ([ordered]@{ deep = @([ordered]@{ when = $value }) }))) | Should -Not -BeNullOrEmpty -Because "$value deep in $container"
            }
        }
        (Get-Refusal -Text (New-PolicyFixtureText -Container 'metadata' -Member 'note' -Value '2026-11-09T12:01:02Z')).Exception.Message | Should -Match 'a time under metadata or systemData'
    }

    It 'accepts what the metadata of a definition holds: a category, a version, and a number that is not a time' {
        foreach ($container in 'systemData', 'metadata') {
            Get-Refusal -Text (New-PolicyFixtureText -Container $container -Member 'version' -Value '1.1.0') | Should -BeNullOrEmpty
            Get-Refusal -Text (New-PolicyFixtureText -Container $container -Member 'category' -Value 'General') | Should -BeNullOrEmpty
            Get-Refusal -Text (New-PolicyFixtureText -Container $container -Member 'revision' -Value 7) | Should -BeNullOrEmpty
        }
    }

    It 'does not look for people or times outside the metadata and the system data' {
        $text = '{"name":"res-1","createdBy":"somebody","properties":{"assignedBy":"somebody","when":"2026-11-09T12:00:00Z"}}'
        Get-Refusal -Text $text | Should -BeNullOrEmpty
    }

    It 'refuses a non-compliance message that is not the constant: a string, a number, a list, an object, the second of two and a reference' {
        foreach ($message in @(
                @([ordered]@{ message = 'Contact the team' }),
                @([ordered]@{ message = 5 }),
                @([ordered]@{ message = @('a', 'b') }),
                @([ordered]@{ message = [ordered]@{ text = 'x' } }),
                @([ordered]@{ message = '' }, [ordered]@{ message = 'the second one' }),
                @([ordered]@{ message = ''; policyDefinitionReferenceId = 'a reference' }),
                [ordered]@{ message = 'an object where a list is expected' }
            )) {
            $failure = Get-Refusal -Text (New-MessageFixtureText -Message $message)
            $failure | Should -Not -BeNullOrEmpty
            $failure.Exception.Message | Should -Match 'non-compliance message that is not the constant'
        }
    }

    It 'accepts a non-compliance message that is the constant: the empty string, 0, a null, and a list of them' {
        foreach ($message in @(
                @([ordered]@{ message = '' }),
                @([ordered]@{ message = 0 }),
                @([ordered]@{ message = $null }),
                @([ordered]@{ message = '' }, [ordered]@{ message = ''; policyDefinitionReferenceId = '' }),
                @()
            )) {
            Get-Refusal -Text (New-MessageFixtureText -Message $message) | Should -BeNullOrEmpty
        }
    }

    It 'finds a message under nonComplianceMessages in any letter case, and leaves a member called message elsewhere alone' {
        $upper = '{"value":[{"properties":{"NonComplianceMessages":[{"Message":"text"}]}}]}'
        Get-Refusal -Text $upper | Should -Not -BeNullOrEmpty
        $elsewhere = '{"value":[{"properties":{"status":{"message":"text"},"parameters":{"message":{"value":"x"}}}}]}'
        Get-Refusal -Text $elsewhere | Should -BeNullOrEmpty
    }

    It 'names a class and never a value in what it throws' {
        $text = ConvertTo-Json -InputObject ([ordered]@{ value = @([ordered]@{ properties = [ordered]@{ nonComplianceMessages = @([ordered]@{ message = 'Frobnicate runbook' }); metadata = [ordered]@{ createdBy = 'Jane Q Person'; note = '2026-11-09T12:00:00Z' } } }) }) -Depth 10
        $failure = Get-Refusal -Text $text
        $failure.Exception.Message | Should -Not -Match 'Frobnicate|Jane|2026'
        $failure.Exception.Message | Should -Match 'non-compliance message'
        $failure.Exception.Message | Should -Match 'names a time or a person'
        $failure.Exception.Message | Should -Match 'a time under metadata'
    }

    It 'accepts the three recorded fixtures of built-in policy definitions' {
        $folder = Join-Path $script:RepoRoot 'tests' 'twin-fidelity' 'fixtures' 'api' 'policy'
        if (-not (Test-Path -LiteralPath $folder -PathType Container)) {
            Set-ItResult -Skipped -Because 'the recorded fixtures of the live read are not part of this repository'
            return
        }
        $files = @(Get-ChildItem -LiteralPath $folder -File -Filter '*.json')
        $files.Count | Should -BeGreaterOrEqual 3
        foreach ($file in $files) { Get-Refusal -Text ([System.IO.File]::ReadAllText($file.FullName)) | Should -BeNullOrEmpty -Because $file.Name }
    }

    It 'throws for text that is not JSON, without the text' {
        $failure = Get-Refusal -Text 'not json, Frobnicate'
        $failure.Exception | Should -BeOfType ([System.FormatException])
        $failure.Exception.Message | Should -Not -Match 'Frobnicate'
    }
}
