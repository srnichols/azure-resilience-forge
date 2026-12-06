#Requires -Version 7.4

# The hand-written fixtures of the isolated address-space and route rules (tests/twin-fidelity/fixtures/api/reip/).
#
# IsolatedReip.psm1 is built against these fixtures, so they are a contract: this file pins which fixtures exist (every rule, every next-hop case of rule (c)), what an envelope
# holds, that no fixture holds a real name, address or id, and that each `expected` follows from its `input` by the rules. The last point is proved by a second implementation of the
# rules that lives in this file (the oracle): the fixtures are hand-typed, and a typed mistake (an address that is not inside the space that the fixture says it is inside) would otherwise
# only show up as a failure of the production code. The oracle is not the production code and the production code does not import it.

BeforeDiscovery {
    $script:ReipName = @(
        'a-address-space-and-subnets-kept'
        'b-platform-subnets-omitted'
        'c-none-kept'
        'c-vnetlocal-kept'
        'c-appliance-inside-kept'
        'c-appliance-outside-none'
        'c-appliance-empty-address-none'
        'c-internet-none'
        'c-virtualnetworkgateway-none'
        'c-virtualapplianceecmp-none'
        'c-service-endpoint-none'
        'c-unknown-next-hop-rejected'
        'd-custom-dns-not-copied'
        'd-azure-dns-unchanged'
    )
    $script:ReipCase = @($script:ReipName | ForEach-Object { @{ Name = $_ } })
    $script:TypedMistakeCase = @(
        @{ Case = 'an appliance outside the space marked as kept'; Name = 'c-appliance-outside-none'; Edit = { param($d) $d.expected.routes[0].nextHopType = 'VirtualAppliance'; $d.expected.substituted = @() } }
        @{ Case = 'an appliance inside the space marked as substituted'; Name = 'c-appliance-inside-kept'; Edit = { param($d) $d.expected.routes[0].nextHopType = 'None'; $d.expected.substituted = @([pscustomobject]@{ kind = 'route'; ref = 'route-1'; from = 'VirtualAppliance'; to = 'None'; reason = 'next-hop-not-allowed' }) } }
        @{ Case = 'a platform subnet that is kept'; Name = 'b-platform-subnets-omitted'; Edit = { param($d) $d.expected.omitted = @($d.expected.omitted | Select-Object -First 3) } }
        @{ Case = 'a subnet prefix that is changed'; Name = 'a-address-space-and-subnets-kept'; Edit = { param($d) $d.expected.subnets[0].addressPrefix = '198.51.100.0/27' } }
        @{ Case = 'a subnet that allows default outbound access'; Name = 'a-address-space-and-subnets-kept'; Edit = { param($d) $d.expected.subnets[1].defaultOutboundAccess = $true } }
        @{ Case = 'a custom DNS setting that is not substituted'; Name = 'd-custom-dns-not-copied'; Edit = { param($d) $d.expected.substituted = @() } }
        @{ Case = 'a rejected plan that is planned anyway'; Name = 'c-unknown-next-hop-rejected'; Edit = { param($d) $d.expected.rejected = $null } }
        @{ Case = 'a service-endpoint route that is kept'; Name = 'c-service-endpoint-none'; Edit = { param($d) $d.expected.routes[0].nextHopType = 'VirtualNetworkServiceEndpoint'; $d.expected.substituted = @() } }
    )
}

BeforeAll {
    $script:RepoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..' '..' '..')).Path
    . (Join-Path $script:RepoRoot 'tests' 'twin-fidelity' '_common.ps1')
    $script:ReipFolder = Join-Path $script:RepoRoot 'tests' 'twin-fidelity' 'fixtures' 'api' 'reip'

    $script:PlatformSubnet = @('GatewaySubnet', 'AzureFirewallSubnet', 'AzureFirewallManagementSubnet', 'AzureBastionSubnet')
    # The documented vocabulary: the six values of the REST enumeration RouteNextHopType and the platform-added service-endpoint type.
    $script:Vocabulary = @('VirtualNetworkGateway', 'VnetLocal', 'Internet', 'VirtualAppliance', 'VirtualApplianceEcmp', 'None', 'VirtualNetworkServiceEndpoint')
    $script:DocumentationRange = @('192.0.2.0/24', '198.51.100.0/24', '203.0.113.0/24')

    function Get-ReipText {
        param([Parameter(Mandatory)][string]$Name)
        [System.IO.File]::ReadAllText((Join-Path $script:ReipFolder ($Name + '.json')))
    }

    function Get-ReipDocument {
        param([Parameter(Mandatory)][string]$Name)
        ConvertFrom-Json -InputObject (Get-ReipText -Name $Name)
    }

    function ConvertTo-Ipv4Number {
        param([AllowNull()][string]$Address)
        $match = [regex]::Match([string]$Address, '\A(?<a>[0-9]{1,3})\.(?<b>[0-9]{1,3})\.(?<c>[0-9]{1,3})\.(?<d>[0-9]{1,3})\z')
        if (-not $match.Success) { return $null }
        $number = [uint64]0
        foreach ($part in 'a', 'b', 'c', 'd') {
            $octet = [int]$match.Groups[$part].Value
            if ($octet -gt 255) { return $null }
            $number = $number * 256 + $octet
        }
        $number
    }

    function Test-AddressInPrefix {
        param([AllowNull()][string]$Address, [Parameter(Mandatory)][string]$Prefix)
        $parts = $Prefix.Split('/')
        $base = ConvertTo-Ipv4Number -Address $parts[0]
        $number = ConvertTo-Ipv4Number -Address $Address
        if ($null -eq $base -or $null -eq $number -or $parts.Count -ne 2) { return $false }
        $length = [int]$parts[1]
        $size = [uint64][math]::Pow(2, 32 - $length)
        $start = $base - ($base % $size)
        $number -ge $start -and $number -lt ($start + $size)
    }

    # The rules (a) to (d), written a second time, from the input of a fixture to the shape of its `expected`.
    function Get-ReferencePlan {
        param([Parameter(Mandatory)][object]$Source)
        $plan = [ordered]@{ addressSpaces = @(); subnets = @(); routes = @(); omitted = @(); substituted = @(); rejected = $null; forbiddenValues = @() }
        $space = @(foreach ($network in @($Source.networks)) { foreach ($prefix in @($network.properties.addressSpace.addressPrefixes)) { $prefix } })
        foreach ($table in @($Source.routeTables)) {
            foreach ($route in @($table.properties.routes)) {
                if ($route.properties.nextHopType -cnotin $script:Vocabulary) {
                    $plan['rejected'] = [ordered]@{ result = 'unavailable(topology-unsupported)'; reason = 'unknown-next-hop' }
                    return $plan
                }
            }
        }
        $forbidden = [System.Collections.Generic.List[string]]::new()
        foreach ($network in @($Source.networks)) {
            $plan['addressSpaces'] += , ([ordered]@{ vnet = $network.name; prefixes = @($network.properties.addressSpace.addressPrefixes) })
            foreach ($subnet in @($network.properties.subnets)) {
                if ($subnet.name -cin $script:PlatformSubnet) { $plan['omitted'] += , ([ordered]@{ kind = 'subnet'; ref = $subnet.name; reason = 'platform-subnet' }) }
                else { $plan['subnets'] += , ([ordered]@{ vnet = $network.name; name = $subnet.name; addressPrefix = $subnet.properties.addressPrefix; defaultOutboundAccess = $false }) }
            }
            $options = $network.properties.PSObject.Properties['dhcpOptions']
            $dns = @(if ($null -ne $options) { $options.Value.dnsServers })
            if ($dns.Count -gt 0) {
                $plan['substituted'] += , ([ordered]@{ kind = 'dnsServers'; ref = $network.name; from = 'custom'; to = 'azure-provided'; reason = 'external-dns' })
                foreach ($server in $dns) { $forbidden.Add([string]$server) }
            }
        }
        foreach ($table in @($Source.routeTables)) {
            foreach ($route in @($table.properties.routes)) {
                $type = [string]$route.properties.nextHopType
                $address = if ($route.properties.PSObject.Properties['nextHopIpAddress']) { [string]$route.properties.nextHopIpAddress } else { '' }
                $inside = $address.Length -gt 0 -and @($space | Where-Object { Test-AddressInPrefix -Address $address -Prefix $_ }).Count -gt 0
                if ($type -cin @('None', 'VnetLocal')) {
                    $plan['routes'] += , ([ordered]@{ routeTable = $table.name; name = $route.name; addressPrefix = $route.properties.addressPrefix; nextHopType = $type })
                }
                elseif ($type -ceq 'VirtualAppliance' -and $inside) {
                    $plan['routes'] += , ([ordered]@{ routeTable = $table.name; name = $route.name; addressPrefix = $route.properties.addressPrefix; nextHopType = $type; nextHopIpAddress = $address })
                }
                else {
                    $plan['routes'] += , ([ordered]@{ routeTable = $table.name; name = $route.name; addressPrefix = $route.properties.addressPrefix; nextHopType = 'None' })
                    $plan['substituted'] += , ([ordered]@{ kind = 'route'; ref = $route.name; from = $type; to = 'None'; reason = 'next-hop-not-allowed' })
                    if ($address.Length -gt 0) { $forbidden.Add($address) }
                }
            }
        }
        foreach ($nic in @($Source.networkInterfaces)) {
            foreach ($configuration in @($nic.properties.ipConfigurations)) { $forbidden.Add([string]$configuration.properties.privateIPAddress) }
        }
        $plan['forbiddenValues'] = [string[]]@($forbidden.ToArray() | Sort-Object -Unique -CaseSensitive)
        $plan
    }

    # The expected plan of a fixture and the reference plan, both as compact JSON of the same members, so that a difference shows as text.
    function ConvertTo-PlanText {
        param([Parameter(Mandatory)][object]$Plan)
        $copy = [ordered]@{}
        foreach ($name in @('addressSpaces', 'subnets', 'routes', 'omitted', 'substituted', 'rejected')) { $copy[$name] = $Plan.$name }
        ConvertTo-Json -InputObject $copy -Depth 20 -Compress
    }

    function Get-SortedForbidden {
        param([Parameter(Mandatory)][object]$Plan)
        $list = [string[]]@($Plan.forbiddenValues)
        [array]::Sort($list, [System.StringComparer]::Ordinal)
        $list
    }
}

Describe 'the reip fixtures (rules a to d)' {
    It 'holds exactly the fixtures that this file lists, named by rule and case, and nothing else' -ForEach @(@{ Expected = $script:ReipName }) {
        Test-Path -LiteralPath $script:ReipFolder -PathType Container | Should -BeTrue
        $actual = @(Get-ChildItem -LiteralPath $script:ReipFolder -Force | ForEach-Object { $_.Name } | Sort-Object -CaseSensitive)
        $actual | Should -Be @($Expected | ForEach-Object { $_ + '.json' } | Sort-Object -CaseSensitive)
    }

    It 'has a fixture for each of the four rules and for every next-hop case of rule (c), judged from the inputs and not from the names' -ForEach @(@{ Expected = $script:ReipName }) {
        $category = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
        $rule = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
        foreach ($name in $Expected) {
            $document = Get-ReipDocument -Name $name
            $null = $rule.Add([string]$document.rule)
            $space = @(foreach ($network in @($document.input.networks)) { foreach ($prefix in @($network.properties.addressSpace.addressPrefixes)) { $prefix } })
            foreach ($table in @($document.input.routeTables)) {
                foreach ($route in @($table.properties.routes)) {
                    $type = [string]$route.properties.nextHopType
                    $address = if ($route.properties.PSObject.Properties['nextHopIpAddress']) { [string]$route.properties.nextHopIpAddress } else { '' }
                    if ($type -ceq 'VirtualAppliance') {
                        $inside = $address.Length -gt 0 -and @($space | Where-Object { Test-AddressInPrefix -Address $address -Prefix $_ }).Count -gt 0
                        $null = $category.Add($(if ($address.Length -eq 0) { 'appliance-empty-address' } elseif ($inside) { 'appliance-inside' } else { 'appliance-outside' }))
                    }
                    else { $null = $category.Add($(if ($type -cin $script:Vocabulary) { $type } else { 'unknown' })) }
                }
            }
        }
        @($rule | Sort-Object) | Should -Be @('a', 'b', 'c', 'd')
        $wanted = @('Internet', 'None', 'VirtualApplianceEcmp', 'VirtualNetworkGateway', 'VirtualNetworkServiceEndpoint', 'VnetLocal', 'appliance-empty-address', 'appliance-inside', 'appliance-outside', 'unknown')
        @($category | Sort-Object) | Should -Be @($wanted | Sort-Object)
    }

    It '<Name> is JSON with the closed envelope, a rule and a case that agree with its file name, and a summary' -ForEach $script:ReipCase {
        $document = Get-ReipDocument -Name $Name
        @($document.PSObject.Properties.Name) | Should -Be @('schemaVersion', 'rule', 'case', 'source', 'summary', 'input', 'expected')
        $document.schemaVersion | Should -Be 1
        ($Name.Substring(0, 2)) | Should -BeExactly ($document.rule + '-')
        $Name.Substring(2) | Should -BeExactly $document.case
        $document.source | Should -BeExactly 'documentation'
        $document.summary | Should -MatchExactly '\A[^\r\n]{40,600}\z'
        @($document.input.PSObject.Properties.Name) | Should -Be @('networks', 'routeTables', 'networkInterfaces')
        @($document.expected.PSObject.Properties.Name) | Should -Be @('addressSpaces', 'subnets', 'routes', 'omitted', 'substituted', 'rejected', 'forbiddenValues')
        foreach ($name in @('networks', 'routeTables', 'networkInterfaces')) { ($document.input.$name -is [System.Array]) | Should -BeTrue -Because 'an empty list must stay a list' }
        foreach ($name in @('addressSpaces', 'subnets', 'routes', 'omitted', 'substituted', 'forbiddenValues')) { ($document.expected.$name -is [System.Array]) | Should -BeTrue -Because 'an empty list must stay a list' }
    }

    It '<Name> passes the leak check and the name check, holds only documentation addresses, and needs no further redaction' -ForEach $script:ReipCase {
        $text = Get-ReipText -Name $Name
        { Assert-RedactedTopologyFixture -Text $text -AllowDocumentationAddress } | Should -Not -Throw
        @(Get-FixtureLeak -Text (Protect-TopologyDocumentationAddress -Text $text).Text).Count | Should -Be 0
        foreach ($match in [regex]::Matches($text, '\b(?:[0-9]{1,3}\.){3}[0-9]{1,3}\b')) {
            @($script:DocumentationRange | Where-Object { Test-AddressInPrefix -Address $match.Value -Prefix $_ }).Count | Should -Be 1 -Because 'every address of a fixture is in a documentation range of RFC 5737'
        }
        $text | Should -Not -Match '[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}'
        $text | Should -Not -Match '(?i)https?://|@[a-z0-9-]+\.[a-z]|\bsecret\b|password|token'
    }

    It '<Name> names its resources with the placeholders of their kind and its ids with placeholders for the subscription and the group' -ForEach $script:ReipCase {
        $document = Get-ReipDocument -Name $Name
        $names = [System.Collections.Generic.List[string]]::new()
        foreach ($network in @($document.input.networks)) {
            $names.Add([string]$network.name)
            foreach ($subnet in @($network.properties.subnets)) {
                if ($subnet.name -cnotin $script:PlatformSubnet) { $names.Add([string]$subnet.name) }
                $table = $subnet.properties.PSObject.Properties['routeTable']
                if ($null -ne $table) { $table.Value.id | Should -MatchExactly '\A/subscriptions/<subscription-id>/resourceGroups/rg-[0-9]+/providers/Microsoft\.Network/routeTables/rt-[0-9]+\z' }
            }
        }
        foreach ($table in @($document.input.routeTables)) {
            $names.Add([string]$table.name)
            foreach ($route in @($table.properties.routes)) { $names.Add([string]$route.name) }
        }
        foreach ($nic in @($document.input.networkInterfaces)) {
            $names.Add([string]$nic.name)
            foreach ($configuration in @($nic.properties.ipConfigurations)) {
                $names.Add([string]$configuration.name)
                $configuration.properties.subnet.id | Should -MatchExactly '\A/subscriptions/<subscription-id>/resourceGroups/rg-[0-9]+/providers/Microsoft\.Network/virtualNetworks/vnet-[0-9]+/subnets/subnet-[0-9]+\z'
            }
        }
        foreach ($item in $names) { $item | Should -MatchExactly '\A(?:vnet|subnet|rt|route|nic|ipconfig)-[0-9]+\z' }
    }

    It '<Name> says what the rules say about its input: the expected plan equals the plan of the reference rules' -ForEach $script:ReipCase {
        $document = Get-ReipDocument -Name $Name
        $reference = Get-ReferencePlan -Source $document.input
        ConvertTo-PlanText -Plan $document.expected | Should -BeExactly (ConvertTo-PlanText -Plan $reference)
        Get-SortedForbidden -Plan $document.expected | Should -Be (Get-SortedForbidden -Plan $reference)
    }

    It '<Name> keeps its address spaces and subnet prefixes whole, and every kept subnet has defaultOutboundAccess false' -ForEach $script:ReipCase {
        $document = Get-ReipDocument -Name $Name
        if ($null -ne $document.expected.rejected) { @($document.expected.addressSpaces).Count | Should -Be 0; return }
        $source = @(foreach ($network in @($document.input.networks)) { foreach ($prefix in @($network.properties.addressSpace.addressPrefixes)) { $prefix } })
        $planned = @(foreach ($space in @($document.expected.addressSpaces)) { foreach ($prefix in @($space.prefixes)) { $prefix } })
        $planned | Should -Be $source
        $expectedSubnet = @($document.expected.subnets | ForEach-Object { $_.addressPrefix })
        $sourceSubnet = @(foreach ($network in @($document.input.networks)) { foreach ($subnet in @($network.properties.subnets)) { if ($subnet.name -cnotin $script:PlatformSubnet) { $subnet.properties.addressPrefix } } })
        $expectedSubnet | Should -Be $sourceSubnet
        foreach ($subnet in @($document.expected.subnets)) { $subnet.defaultOutboundAccess | Should -BeFalse }
    }

    It '<Name> carries no NIC address and no DNS server address in its expected plan, and lists them as forbidden values' -ForEach $script:ReipCase {
        $document = Get-ReipDocument -Name $Name
        $planText = ConvertTo-PlanText -Plan $document.expected
        $address = @(
            foreach ($nic in @($document.input.networkInterfaces)) { foreach ($configuration in @($nic.properties.ipConfigurations)) { $configuration.properties.privateIPAddress } }
            foreach ($network in @($document.input.networks)) { $options = $network.properties.PSObject.Properties['dhcpOptions']; if ($null -ne $options) { $options.Value.dnsServers } }
        )
        foreach ($item in $address) {
            $planText | Should -Not -Match ([regex]::Escape([string]$item))
            @($document.expected.forbiddenValues) | Should -Contain $item
        }
    }

    It '<Name> turns every route but the in-twin appliance into a None route that is listed in substituted, with the type it came from' -ForEach @($script:ReipCase | Where-Object { $_.Name -like 'c-*' -and $_.Name -notlike '*kept' -and $_.Name -notlike '*rejected' }) {
        $document = Get-ReipDocument -Name $Name
        @($document.expected.routes).Count | Should -Be 1
        $document.expected.routes[0].nextHopType | Should -BeExactly 'None'
        $document.expected.routes[0].PSObject.Properties.Name | Should -Not -Contain 'nextHopIpAddress'
        @($document.expected.substituted).Count | Should -Be 1
        $document.expected.substituted[0].kind | Should -BeExactly 'route'
        $document.expected.substituted[0].to | Should -BeExactly 'None'
        $document.expected.substituted[0].reason | Should -BeExactly 'next-hop-not-allowed'
        $document.expected.substituted[0].from | Should -BeExactly $document.input.routeTables[0].properties.routes[0].properties.nextHopType
        $document.expected.substituted[0].ref | Should -BeExactly $document.expected.routes[0].name
    }

    It 'rejects the plan for a next-hop type outside the vocabulary, fail closed, and plans nothing' {
        $document = Get-ReipDocument -Name 'c-unknown-next-hop-rejected'
        $document.expected.rejected.result | Should -BeExactly 'unavailable(topology-unsupported)'
        $document.expected.rejected.reason | Should -BeExactly 'unknown-next-hop'
        foreach ($name in @('addressSpaces', 'subnets', 'routes', 'omitted', 'substituted', 'forbiddenValues')) { @($document.expected.$name).Count | Should -Be 0 }
        $document.input.routeTables[0].properties.routes[0].properties.nextHopType | Should -Not -BeIn $script:Vocabulary
    }

    It 'plans no rejection for any other fixture, and uses only the documented vocabulary there' -ForEach @(@{ Expected = $script:ReipName }) {
        foreach ($name in @($Expected | Where-Object { $_ -ne 'c-unknown-next-hop-rejected' })) {
            $document = Get-ReipDocument -Name $name
            $document.expected.rejected | Should -BeNullOrEmpty
            foreach ($table in @($document.input.routeTables)) { foreach ($route in @($table.properties.routes)) { $route.properties.nextHopType | Should -BeIn $script:Vocabulary } }
        }
    }
}

Describe 'the oracle of the reip tests and its negative controls' {
    It 'reads an address inside a prefix at its edges, and refuses an address outside, an invalid address and a bad prefix' -ForEach @(
        @{ Case = 'the first address'; Address = '198.51.100.0'; Prefix = '198.51.100.0/24'; Expected = $true }
        @{ Case = 'the last address'; Address = '198.51.100.255'; Prefix = '198.51.100.0/24'; Expected = $true }
        @{ Case = 'the next address after the range'; Address = '198.51.101.0'; Prefix = '198.51.100.0/24'; Expected = $false }
        @{ Case = 'the address before the range'; Address = '198.51.99.255'; Prefix = '198.51.100.0/24'; Expected = $false }
        @{ Case = 'the half of a split space'; Address = '198.51.100.130'; Prefix = '198.51.100.128/25'; Expected = $true }
        @{ Case = 'the other half'; Address = '198.51.100.30'; Prefix = '198.51.100.128/25'; Expected = $false }
        @{ Case = 'a host prefix'; Address = '198.51.100.4'; Prefix = '198.51.100.4/32'; Expected = $true }
        @{ Case = 'a prefix with host bits set'; Address = '198.51.100.20'; Prefix = '198.51.100.17/24'; Expected = $true }
        @{ Case = 'an empty address'; Address = ''; Prefix = '198.51.100.0/24'; Expected = $false }
        @{ Case = 'a text that is not an address'; Address = '198.51.100'; Prefix = '198.51.100.0/24'; Expected = $false }
        @{ Case = 'an octet above 255'; Address = '198.51.100.256'; Prefix = '198.51.100.0/24'; Expected = $false }
        @{ Case = 'a prefix without a length'; Address = '198.51.100.4'; Prefix = '198.51.100.0'; Expected = $false }
    ) {
        Test-AddressInPrefix -Address $Address -Prefix $Prefix | Should -Be $Expected
    }

    It 'sees a typed mistake in an expected plan: <Case>' -ForEach $script:TypedMistakeCase {
        $document = Get-ReipDocument -Name $Name
        $reference = Get-ReferencePlan -Source $document.input
        ConvertTo-PlanText -Plan $document.expected | Should -BeExactly (ConvertTo-PlanText -Plan $reference)
        & $Edit $document
        ConvertTo-PlanText -Plan $document.expected | Should -Not -BeExactly (ConvertTo-PlanText -Plan $reference)
    }

    It 'sees a change of the input that the expected plan does not follow' {
        $document = Get-ReipDocument -Name 'c-appliance-inside-kept'
        $document.input.routeTables[0].properties.routes[0].properties.nextHopIpAddress = '203.0.113.4'
        ConvertTo-PlanText -Plan (Get-ReferencePlan -Source $document.input) | Should -Not -BeExactly (ConvertTo-PlanText -Plan $document.expected)
        $dns = Get-ReipDocument -Name 'd-azure-dns-unchanged'
        $dns.input.networks[0].properties.dhcpOptions.dnsServers = @('203.0.113.53')
        ConvertTo-PlanText -Plan (Get-ReferencePlan -Source $dns.input) | Should -Not -BeExactly (ConvertTo-PlanText -Plan $dns.expected)
    }

    It 'refuses a fixture that a real environment has leaked into: <Case>' -ForEach @(
        @{ Case = 'an address outside the documentation ranges'; Find = '198.51.100.4'; Replace = '10.50.60.70' }
        @{ Case = 'a subscription id'; Find = '<subscription-id>'; Replace = '00000000-0000-0000-0000-000000000003' }
        @{ Case = 'a real resource name'; Find = '"name": "vnet-1"'; Replace = '"name": "vnet-prod-westus"' }
        @{ Case = 'a tag'; Find = '"location": "westus",'; Replace = '"location": "westus", "tags": { "owner": "someone" },' }
        @{ Case = 'a description of the resource'; Find = '"location": "westus",'; Replace = '"location": "westus", "description": "the production network of the billing team",' }
    ) {
        $text = Get-ReipText -Name 'a-address-space-and-subnets-kept'
        $text | Should -Match ([regex]::Escape($Find))
        $mutated = $text.Replace($Find, $Replace)
        $mutated | Should -Not -BeExactly $text
        { Assert-RedactedTopologyFixture -Text $mutated -AllowDocumentationAddress } | Should -Throw
    }
}
