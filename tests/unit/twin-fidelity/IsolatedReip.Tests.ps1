#Requires -Version 7.4
#Requires -Modules Pester

# IsolatedReip.psm1 (the network plan that keeps the address space of the source and nothing that leads out of the twin, the one rule table that judges a plan and an observed twin,
# and the read of the deployed twin). Offline: Invoke-ScanAzRest is mocked inside the module, and no process is started.
# What it guards: the fourteen frozen rule fixtures (the address spaces and subnets kept, the platform subnets and the route rule, the DNS rule) run through the real ConvertTo-SourceTopology; the
# closed allowlist of next hops and the IPv4 arithmetic behind the appliance rule; the allowance words and refs; the rule table over a plan and over an observed twin (one case for each rule, the
# appliance inside the twin address space passing); the six reads of Get-ObservedTwin (their order, their api-versions, the failure of each) and the scans of the module.

BeforeDiscovery {
    $script:ReipCase = @(
        @{ Name = 'a-address-space-and-subnets-kept' }
        @{ Name = 'b-platform-subnets-omitted' }
        @{ Name = 'c-appliance-empty-address-none' }
        @{ Name = 'c-appliance-inside-kept' }
        @{ Name = 'c-appliance-outside-none' }
        @{ Name = 'c-internet-none' }
        @{ Name = 'c-none-kept' }
        @{ Name = 'c-service-endpoint-none' }
        @{ Name = 'c-virtualapplianceecmp-none' }
        @{ Name = 'c-virtualnetworkgateway-none' }
        @{ Name = 'c-vnetlocal-kept' }
        @{ Name = 'd-azure-dns-unchanged' }
        @{ Name = 'd-custom-dns-not-copied' }
    )
    $script:ChangedNextHop = @(
        @{ Word = 'Internet' }
        @{ Word = 'VirtualNetworkGateway' }
        @{ Word = 'VirtualApplianceEcmp' }
        @{ Word = 'VirtualNetworkServiceEndpoint' }
    )
    $script:UnknownNextHop = @(
        @{ Name = 'a made-up word'; Word = 'Bogus' }
        @{ Name = 'lower case internet'; Word = 'internet' }
        @{ Name = 'upper case NONE'; Word = 'NONE' }
        @{ Name = 'a trailing space'; Word = 'None ' }
        @{ Name = 'a trailing line feed'; Word = "VnetLocal`n" }
        @{ Name = 'a zero-width space'; Word = ('None' + [char]0x200B) }
        @{ Name = 'a soft hyphen'; Word = ('Vnet' + [char]0x00AD + 'Local') }
        @{ Name = 'the Kelvin sign'; Word = ('Internet' + [char]0x212A) }
        @{ Name = 'an empty word'; Word = '' }
    )
    # The twin address space of these cases is 192.0.2.0/25 (192.0.2.0 to 192.0.2.127).
    $script:Appliance = @(
        @{ Name = 'the first address of the prefix'; Address = '192.0.2.0'; Inside = $true }
        @{ Name = 'an address inside'; Address = '192.0.2.4'; Inside = $true }
        @{ Name = 'the last address of the prefix'; Address = '192.0.2.127'; Inside = $true }
        @{ Name = 'one address before the prefix'; Address = '192.0.1.255'; Inside = $false }
        @{ Name = 'one address after the prefix'; Address = '192.0.2.128'; Inside = $false }
        @{ Name = 'an address of another range'; Address = '198.51.100.4'; Inside = $false }
        @{ Name = 'a leading zero'; Address = '192.0.2.04'; Inside = $false }
        @{ Name = 'a trailing line feed'; Address = "192.0.2.4`n"; Inside = $false }
        @{ Name = 'a leading space'; Address = ' 192.0.2.4'; Inside = $false }
        @{ Name = 'an octet of 256'; Address = '192.0.2.256'; Inside = $false }
        @{ Name = 'three octets'; Address = '192.0.2'; Inside = $false }
        @{ Name = 'five octets'; Address = '192.0.2.4.5'; Inside = $false }
        @{ Name = 'a hexadecimal octet'; Address = '0xC0.0.2.4'; Inside = $false }
        @{ Name = 'a prefix instead of an address'; Address = '192.0.2.4/25'; Inside = $false }
        @{ Name = 'an IPv6 address'; Address = '2001:db8::4'; Inside = $false }
        @{ Name = 'a full-width digit'; Address = ('192.0.2.' + [char]0xFF14); Inside = $false }
        @{ Name = 'an empty address'; Address = ''; Inside = $false }
    )
    $script:ObservedCase = @(
        @{ Name = 'a peering'; Rule = 'peering'; Mutate = { param($a) $a.virtualNetworks.value[0].properties.virtualNetworkPeerings = @(@{ name = 'peer-1' }) } }
        @{ Name = 'a public IP address resource'; Rule = 'public-ip'; Mutate = { param($a) $a.resources.value += @{ id = 'x'; name = 'pip-1'; type = 'Microsoft.Network/publicIPAddresses' } } }
        @{ Name = 'a public IP address resource in lower case'; Rule = 'public-ip'; Mutate = { param($a) $a.resources.value += @{ id = 'x'; name = 'pip-1'; type = 'microsoft.network/publicipaddresses' } } }
        @{ Name = 'a network interface with a public address'; Rule = 'public-ip'; Mutate = { param($a) $a.networkInterfaces.value[0].properties.ipConfigurations[0].properties['publicIPAddress'] = @{ id = 'x' } } }
        @{ Name = 'a virtual network gateway'; Rule = 'gateway'; Mutate = { param($a) $a.resources.value += @{ id = 'x'; name = 'gw-1'; type = 'Microsoft.Network/virtualNetworkGateways' } } }
        @{ Name = 'an Azure Firewall'; Rule = 'firewall'; Mutate = { param($a) $a.resources.value += @{ id = 'x'; name = 'fw-1'; type = 'Microsoft.Network/azureFirewalls' } } }
        @{ Name = 'a bastion host'; Rule = 'bastion'; Mutate = { param($a) $a.resources.value += @{ id = 'x'; name = 'bas-1'; type = 'Microsoft.Network/bastionHosts' } } }
        @{ Name = 'a NAT gateway'; Rule = 'nat-gateway'; Mutate = { param($a) $a.resources.value += @{ id = 'x'; name = 'nat-1'; type = 'Microsoft.Network/natGateways' } } }
        @{ Name = 'a private endpoint whose target lies in another group'; Rule = 'private-endpoint'; Mutate = { param($a) $a.privateEndpoints.value = @(@{ name = 'pe-1'; properties = @{ privateLinkServiceConnections = @(@{ properties = @{ privateLinkServiceId = '/subscriptions/<subscription-id>/resourceGroups/rg-other/providers/Microsoft.Storage/storageAccounts/st1' } }) } }) } }
        @{ Name = 'a private endpoint whose target lies in another subscription'; Rule = 'private-endpoint'; Mutate = { param($a) $a.privateEndpoints.value = @(@{ name = 'pe-1'; properties = @{ privateLinkServiceConnections = @(@{ properties = @{ privateLinkServiceId = '/subscriptions/other-subscription/resourceGroups/rg-twin-1/providers/Microsoft.Storage/storageAccounts/st1' } }) } }) } }
        @{ Name = 'a private endpoint with no readable target'; Rule = 'private-endpoint'; Mutate = { param($a) $a.privateEndpoints.value = @(@{ name = 'pe-1'; properties = @{ privateLinkServiceConnections = @() } }) } }
        @{ Name = 'a private endpoint whose manual connection lies outside'; Rule = 'private-endpoint'; Mutate = { param($a) $a.privateEndpoints.value = @(@{ name = 'pe-1'; properties = @{ privateLinkServiceConnections = @(@{ properties = @{ privateLinkServiceId = '/subscriptions/<subscription-id>/resourceGroups/rg-twin-1/providers/Microsoft.Storage/storageAccounts/st1' } }); manualPrivateLinkServiceConnections = @(@{ properties = @{ privateLinkServiceId = '/subscriptions/<subscription-id>/resourceGroups/rg-other/providers/Microsoft.Sql/servers/sql1' } }) } }) } }
        @{ Name = 'a route to the Internet'; Rule = 'route-next-hop'; Mutate = { param($a) $a.routeTables.value[0].properties.routes[0].properties.nextHopType = 'Internet' } }
        @{ Name = 'a route whose next-hop type holds an invisible character'; Rule = 'route-next-hop'; Mutate = { param($a) $a.routeTables.value[0].properties.routes[0].properties.nextHopType = ('None' + [char]0x200B) } }
        @{ Name = 'a route to a virtual network gateway'; Rule = 'route-next-hop'; Mutate = { param($a) $a.routeTables.value[0].properties.routes[0].properties.nextHopType = 'VirtualNetworkGateway' } }
        @{ Name = 'a route to an ECMP appliance'; Rule = 'route-next-hop'; Mutate = { param($a) $a.routeTables.value[0].properties.routes[0].properties.nextHopType = 'VirtualApplianceEcmp' } }
        @{ Name = 'a route to a service endpoint'; Rule = 'route-next-hop'; Mutate = { param($a) $a.routeTables.value[0].properties.routes[0].properties.nextHopType = 'VirtualNetworkServiceEndpoint' } }
        @{ Name = 'a route with a word that nobody knows'; Rule = 'route-next-hop'; Mutate = { param($a) $a.routeTables.value[0].properties.routes[0].properties.nextHopType = 'Bogus' } }
        @{ Name = 'an appliance route with an empty address'; Rule = 'route-next-hop'; Mutate = { param($a) $a.routeTables.value[0].properties.routes[2].properties.nextHopIpAddress = '' } }
        @{ Name = 'an appliance route with no address'; Rule = 'route-next-hop'; Mutate = { param($a) $a.routeTables.value[0].properties.routes[2].properties.Remove('nextHopIpAddress') } }
        @{ Name = 'an appliance route outside the twin address space'; Rule = 'route-next-hop'; Mutate = { param($a) $a.routeTables.value[0].properties.routes[2].properties.nextHopIpAddress = '198.51.100.4' } }
        @{ Name = 'a subnet with default outbound access on'; Rule = 'default-outbound-access'; Mutate = { param($a) $a.virtualNetworks.value[0].properties.subnets[1].properties.defaultOutboundAccess = $true } }
        @{ Name = 'a subnet whose answer has no default outbound access'; Rule = 'default-outbound-access'; Mutate = { param($a) $a.virtualNetworks.value[0].properties.subnets[1].properties.Remove('defaultOutboundAccess') } }
        @{ Name = 'a subnet whose default outbound access is text'; Rule = 'default-outbound-access'; Mutate = { param($a) $a.virtualNetworks.value[0].properties.subnets[1].properties.defaultOutboundAccess = 'false' } }
    )
    $script:ReadFailure = @(
        @{ Name = 'the group is not found'; Step = 'group'; Status = 404; State = 'unavailable'; Reason = 'twin-not-provisioned'; Detail = 'group-missing' }
        @{ Name = 'a list is not found'; Step = 'virtualNetworks'; Status = 404; State = 'unavailable'; Reason = 'twin-not-provisioned'; Detail = 'group-missing' }
        @{ Name = 'the group answers 403'; Step = 'group'; Status = 403; State = 'unavailable'; Reason = 'role'; Detail = 'forbidden' }
        @{ Name = 'a list answers 401'; Step = 'routeTables'; Status = 401; State = 'unavailable'; Reason = 'role'; Detail = 'forbidden' }
        @{ Name = 'a list answers 403'; Step = 'privateEndpoints'; Status = 403; State = 'unavailable'; Reason = 'role'; Detail = 'forbidden' }
        @{ Name = 'a list answers 429'; Step = 'networkInterfaces'; Status = 429; State = 'unavailable'; Reason = 'engine-error'; Detail = 'read-failed' }
        @{ Name = 'a list answers 500'; Step = 'resources'; Status = 500; State = 'unavailable'; Reason = 'engine-error'; Detail = 'read-failed' }
    )
    $script:PagedList = @(
        @{ Step = 'resources' }
        @{ Step = 'virtualNetworks' }
        @{ Step = 'networkInterfaces' }
        @{ Step = 'routeTables' }
        @{ Step = 'privateEndpoints' }
    )
    $script:BadGroup = @(
        @{ Name = 'empty'; Value = '' }
        @{ Name = 'a trailing period'; Value = 'rg-twin.' }
        @{ Name = 'a trailing line feed'; Value = "rg-twin-1`n" }
        @{ Name = 'a quote'; Value = 'rg-"twin"' }
        @{ Name = 'a slash'; Value = 'rg-twin/1' }
        @{ Name = 'a space'; Value = 'rg twin' }
        @{ Name = 'the dotless i'; Value = ('rg-tw' + [char]0x0131 + 'n') }
        @{ Name = 'the Kelvin sign'; Value = ('rg-' + [char]0x212A) }
        @{ Name = 'a full-width digit'; Value = ('rg-twin-' + [char]0xFF11) }
        @{ Name = 'a zero-width space'; Value = ('rg-twin' + [char]0x200B) }
        @{ Name = '91 characters'; Value = ('a' * 91) }
    )
}

BeforeAll {
    $script:RepoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..' '..' '..')).Path
    $script:ModulesBefore = @(Get-Module -All | ForEach-Object { $_.Name })
    . (Join-Path $script:RepoRoot 'tests' 'twin-fidelity' '_common.ps1')
    $script:Lib = Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'lib'
    $script:ReipDir = Join-Path $script:RepoRoot 'tests' 'twin-fidelity' 'fixtures' 'api' 'reip'
    $script:TopologyDir = Join-Path $script:RepoRoot 'tests' 'twin-fidelity' 'fixtures' 'topology'
    $script:ObservedPath = Join-Path $script:RepoRoot 'tests' 'twin-fidelity' 'fixtures' 'plan' 'observed' 'clean.json'
    $script:ModulePath = Join-Path $script:Lib 'IsolatedReip.psm1'
    $outcomePath = Join-Path $script:RepoRoot 'tests' 'twin-fidelity' 'fixtures' 'api' 'outcome.json'
    $script:Outcome = if (Test-Path -LiteralPath $outcomePath -PathType Leaf) { ConvertFrom-Json -InputObject ([System.IO.File]::ReadAllText($outcomePath)) } else { $null }
    # No -Force on any import: a Mock in the scope of a shared module is kept, and another file may hold the same modules.
    Import-Module (Join-Path $script:Lib 'ScanEngine.Common.psm1')
    Import-Module (Join-Path $script:Lib 'TopologyReader.psm1')
    Import-Module $script:ModulePath
    $script:Module = Get-Module -Name 'IsolatedReip'

    $script:Sub = [guid]::NewGuid().ToString()
    $script:Group = 'rg-twin-1'
    $script:Captured = [datetime]::new(2026, 11, 3, 10, 0, 0, [System.DateTimeKind]::Utc)

    function Read-ReipFixture {
        param([Parameter(Mandatory)][string]$Name)
        ConvertFrom-Json -InputObject ([System.IO.File]::ReadAllText((Join-Path $script:ReipDir "$Name.json"))) -Depth 30
    }

    # The topology of a rule fixture, made by the real mapper after each row has an id of the form that Resource Graph writes (the fixtures hold none).
    function ConvertTo-FixtureTopology {
        param([Parameter(Mandatory)]$Fixture)
        $rowsOf = {
            param($List)
            $rows = [System.Collections.Generic.List[object]]::new()
            foreach ($row in @($List)) {
                $row | Add-Member -NotePropertyName id -NotePropertyValue ('/subscriptions/<subscription-id>/resourceGroups/rg-1/providers/{0}/{1}' -f $row.type, $row.name) -Force
                $rows.Add($row)
            }
            , $rows.ToArray()
        }
        $group = [pscustomobject]@{ id = '/subscriptions/<subscription-id>/resourceGroups/rg-1'; name = 'rg-1'; type = 'microsoft.resources/subscriptions/resourcegroups'; location = 'westus' }
        $fixtureInput = $Fixture.input
        $rows = @{
            group            = @($group)
            networks         = & $rowsOf $fixtureInput.networks
            securityGroups   = @()
            routeTables      = & $rowsOf $fixtureInput.routeTables
            privateEndpoints = @()
            privateDnsZones  = @()
            identities       = @()
            nics             = & $rowsOf $fixtureInput.networkInterfaces
            compute          = @()
        }
        ConvertTo-SourceTopology -Rows $rows -CapturedAtUtc $script:Captured
    }

    function Get-ExpectedTopology {
        ConvertFrom-Json -InputObject ([System.IO.File]::ReadAllText((Join-Path $script:TopologyDir 'expected-topology.json'))) -Depth 30
    }

    # A minimal topology for a rule that needs only a few members: the function under test reads members by name and does not check the schema.
    function New-MiniTopology {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'A helper of a test.')]
        param([string[]]$AddressSpace = @('192.0.2.0/25'), [object[]]$Route = @(), [object[]]$Subnet = @(), [object[]]$Rule = @(), [string[]]$Zone = @())
        $id = '/subscriptions/<subscription-id>/resourceGroups/rg-1/providers/Microsoft.Network'
        [pscustomobject]@{
            networks         = @([pscustomobject]@{ id = "$id/virtualNetworks/net"; name = 'net'; addressSpaces = $AddressSpace; dnsServers = @(); subnets = $Subnet; peeringCount = 0 })
            securityGroups   = @([pscustomobject]@{ id = "$id/networkSecurityGroups/nsg"; name = 'nsg'; rules = $Rule })
            routeTables      = @([pscustomobject]@{ id = "$id/routeTables/rt"; name = 'rt'; routes = $Route })
            privateEndpoints = @()
            privateDnsZones  = @($Zone | ForEach-Object { [pscustomobject]@{ name = $_; linkedNetworkRefs = @("$id/virtualNetworks/net") } })
        }
    }

    function New-MiniRoute {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'A helper of a test.')]
        param([string]$Name = 'r', [string]$Type = 'None', [AllowNull()][object]$Address = $null)
        [pscustomobject]@{ name = $Name; prefix = '192.0.2.0/24'; nextHopType = $Type; nextHopIp = $Address }
    }

    function New-MiniSubnet {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'A helper of a test.')]
        param([string]$Name = 's', [string]$Prefix = '192.0.2.0/26', [AllowNull()][object]$Nsg = $null, [AllowNull()][object]$Table = $null, [bool]$Platform = $false)
        [pscustomobject]@{ name = $Name; prefixes = @($Prefix); delegations = @(); serviceEndpoints = @(); defaultOutboundAccess = $null; nsgRef = $Nsg; routeTableRef = $Table; platform = $Platform }
    }

    function New-MiniRule {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'A helper of a test.')]
        param([string]$Name = 'rule', [int]$Priority = 100, [string[]]$Source = @('*'), [string[]]$Destination = @('*'), [string[]]$SourcePort = @('*'), [string[]]$DestinationPort = @('22'))
        [pscustomobject]@{ name = $Name; priority = $Priority; direction = 'Inbound'; access = 'Allow'; protocol = 'Tcp'; sourcePorts = $SourcePort; destinationPorts = $DestinationPort; sources = $Source; destinations = $Destination }
    }

    function Get-Json {
        param([Parameter(Mandatory)]$Value)
        ConvertTo-Json -InputObject $Value -Depth 30 -Compress
    }

    # What the leak check finds in a plan fixture. An address of the three RFC 5737 documentation ranges is the address space of the twin and is allowed (the check reads every IPv4 address as a leak);
    # every other address stays a leak.
    function Get-PlanFixtureLeak {
        param([Parameter(Mandatory)][string]$Text)
        $leak = @(Get-FixtureLeak -Text $Text)
        $outside = @([regex]::Matches($Text, '(?<![0-9.])(?:[0-9]{1,3}\.){3}[0-9]{1,3}(?![0-9.])') | Where-Object { $_.Value -notmatch '\A(?:192\.0\.2|198\.51\.100|203\.0\.113)\.[0-9]{1,3}\z' })
        if ($outside.Count -eq 0) { $leak = @($leak | Where-Object { $_ -cne 'IPv4 address' }) }
        $leak
    }

    function Get-AllowanceText {
        # One text for a list of allowance items, ordered, so that a test compares sets of items without a dependence on their order.
        param([AllowNull()][object[]]$Item)
        (@($Item | ForEach-Object { ($_.PSObject.Properties | ForEach-Object { [string]$_.Value }) -join '|' } | Sort-Object -CaseSensitive) -join ';')
    }

    # ---- the fake Azure of Get-ObservedTwin: one scripted answer for each of the six reads, and a log of the URIs ----
    function New-ObservedWorld {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'A helper of a test.')]
        param([scriptblock]$Mutate, [switch]$AsHashtable)
        $answer = ConvertFrom-Json -InputObject ([System.IO.File]::ReadAllText($script:ObservedPath)) -AsHashtable -Depth 30
        if ($null -ne $Mutate) { & $Mutate $answer }
        $text = (ConvertTo-Json -InputObject $answer -Depth 30).Replace('<subscription-id>', $script:Sub)
        $parsed = $(if ($AsHashtable) { ConvertFrom-Json -InputObject $text -AsHashtable -Depth 30 } else { ConvertFrom-Json -InputObject $text -Depth 30 })
        [pscustomobject]@{ Answer = $parsed; Failure = @{}; Calls = [System.Collections.Generic.List[string]]::new() }
    }

    function Install-ObservedWorld {
        param([Parameter(Mandatory)]$World)
        $w = $World
        Mock Invoke-ScanAzRest -ModuleName IsolatedReip -MockWith {
            param($Uri, $Method)
            $w.Calls.Add($(if ($Method) { "$Method $Uri" } else { "GET $Uri" }))
            $path = ($Uri -split '\?')[0]
            $step = 'group'
            foreach ($candidate in @('resources', 'virtualNetworks', 'networkInterfaces', 'routeTables', 'privateEndpoints')) {
                if ($path.EndsWith("/$candidate", [System.StringComparison]::Ordinal)) { $step = $candidate }
            }
            if ($w.Failure.ContainsKey($step)) {
                $failure = $w.Failure[$step]
                if ($failure -is [string] -and $failure -ceq 'deadline') {
                    throw [System.Management.Automation.ErrorRecord]::new([ScanDeadlineExceeded]::new('deadline'), 'ScanDeadlineExceeded', [System.Management.Automation.ErrorCategory]::InvalidOperation, $null)
                }
                if ($failure -is [string] -and $failure -ceq 'plain') { throw [System.InvalidOperationException]::new('a plain failure') }
                $exception = [ScanAzRestFailed]::new(1, [int]$failure, 'Code', [string[]]@(), "az rest failed: exit code 1, status $failure, service code Code.")
                throw [System.Management.Automation.ErrorRecord]::new($exception, 'ScanAzRestFailed', [System.Management.Automation.ErrorCategory]::InvalidOperation, $null)
            }
            $w.Answer.$step
        }.GetNewClosure()
    }

    function New-TestContext {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'A helper of a test.')]
        param()
        [pscustomobject]@{ SubscriptionId = $script:Sub; TwinRg = $script:Group; DeadlineUtc = [datetime]::UtcNow.AddMinutes(10) }
    }

    # ---- the scans: the syntax tree of a file, with the planted text of the tests below ----
    function ConvertTo-ScanTree {
        param([Parameter(Mandatory)][string]$Text)
        $tokens = $null; $parseErrors = $null
        $tree = [System.Management.Automation.Language.Parser]::ParseInput($Text, [ref]$tokens, [ref]$parseErrors)
        if ($parseErrors.Count -gt 0) { throw "Parse error: $($parseErrors[0].Message)" }
        $tree
    }
    function Find-CommandCall {
        param([Parameter(Mandatory)]$Tree, [Parameter(Mandatory)][string]$NamePattern)
        $Tree.FindAll({ param($n) $n -is [System.Management.Automation.Language.CommandAst] }, $true) |
            Where-Object { $_.GetCommandName() -match $NamePattern } |
            ForEach-Object { [pscustomobject]@{ Line = $_.Extent.StartLineNumber; Name = $_.GetCommandName(); Parameter = @($_.CommandElements | Where-Object { $_ -is [System.Management.Automation.Language.CommandParameterAst] } | ForEach-Object { $_.ParameterName }) } }
    }
    function Find-ForbiddenLibraryCall {
        param([Parameter(Mandatory)]$Tree)
        @(Find-CommandCall -Tree $Tree -NamePattern '^(?i:az|az\.cmd|az\.exe|Invoke-RestMethod|irm|Invoke-WebRequest|iwr|curl|wget|Start-Process|Invoke-Expression|iex|Start-Job|Start-ThreadJob|Invoke-Command|Invoke-ScanAzGraph)$')
    }
}

AfterAll {
    Remove-TwinFidelityModuleSince -Before $script:ModulesBefore -RepoRoot $script:RepoRoot
}

Describe 'IsolatedReip.psm1: the plan keeps the address space and the subnets of the source and follows the frozen rule fixtures' {
    It 'plans what the fixture says: <Name>' -ForEach $script:ReipCase {
        $fixture = Read-ReipFixture -Name $Name
        $result = Get-IsolatedNetworkPlan -Topology (ConvertTo-FixtureTopology -Fixture $fixture)
        $result.State | Should -BeExactly 'complete'
        @($fixture.expected.addressSpaces).Count | Should -BeGreaterThan 0
        @($result.Network.vnets).Count | Should -Be @($fixture.expected.addressSpaces).Count
        foreach ($expected in @($fixture.expected.addressSpaces)) {
            $vnet = @($result.Network.vnets | Where-Object { $_.name -ceq $expected.vnet })
            $vnet.Count | Should -Be 1
            ($vnet[0].addressSpaces -join ',') | Should -BeExactly (@($expected.prefixes) -join ',')
        }
        $actualSubnet = @(foreach ($v in $result.Network.vnets) { foreach ($s in $v.subnets) { '{0}|{1}|{2}|{3}' -f $v.name, $s.name, ($s.prefixes -join ','), $s.defaultOutboundAccess } })
        $expectedSubnet = @(foreach ($s in $fixture.expected.subnets) { '{0}|{1}|{2}|{3}' -f $s.vnet, $s.name, $s.addressPrefix, $s.defaultOutboundAccess })
        (($actualSubnet | Sort-Object -CaseSensitive) -join ';') | Should -BeExactly (($expectedSubnet | Sort-Object -CaseSensitive) -join ';')
        $actualRoute = @(foreach ($t in $result.Network.routeTables) { foreach ($r in $t.routes) { '{0}|{1}|{2}|{3}|{4}' -f $t.name, $r.name, $r.prefix, $r.nextHopType, $r.nextHopIp } })
        $expectedRoute = @(foreach ($r in $fixture.expected.routes) { '{0}|{1}|{2}|{3}|{4}' -f $r.routeTable, $r.name, $r.addressPrefix, $r.nextHopType, $(if ($null -ne $r.PSObject.Properties['nextHopIpAddress']) { $r.nextHopIpAddress } else { '' }) })
        (($actualRoute | Sort-Object -CaseSensitive) -join ';') | Should -BeExactly (($expectedRoute | Sort-Object -CaseSensitive) -join ';')
        Get-AllowanceText -Item $result.Omitted | Should -BeExactly (Get-AllowanceText -Item $fixture.expected.omitted)
        Get-AllowanceText -Item $result.Substituted | Should -BeExactly (Get-AllowanceText -Item $fixture.expected.substituted)
        $text = Get-Json -Value $result
        foreach ($forbidden in @($fixture.expected.forbiddenValues)) { $text.Contains($forbidden) | Should -BeFalse -Because "the plan must not hold $forbidden" }
    }

    It 'refuses the plan for a next hop outside the vocabulary and plans nothing: c-unknown-next-hop-rejected' {
        $fixture = Read-ReipFixture -Name 'c-unknown-next-hop-rejected'
        $result = Get-IsolatedNetworkPlan -Topology (ConvertTo-FixtureTopology -Fixture $fixture)
        $result.State | Should -BeExactly 'unavailable'
        $result.Reason | Should -BeExactly 'topology-unsupported'
        $result.Detail | Should -BeExactly 'unknown-next-hop'
        ('unavailable(' + $result.Reason + ')') | Should -BeExactly $fixture.expected.rejected.result
        $result.Detail | Should -BeExactly $fixture.expected.rejected.reason
        $result.PSObject.Properties.Name | Should -Not -Contain 'Network'
        $result.PSObject.Properties.Name | Should -Not -Contain 'Omitted'
    }

    It 'keeps every address space and every subnet prefix of the topology, including several prefixes for one network and one subnet' {
        $topology = Get-ExpectedTopology
        $topology.networks[0].subnets[1].prefixes = @('192.0.2.64/27', '192.0.2.96/27')
        $result = Get-IsolatedNetworkPlan -Topology $topology
        ($result.Network.vnets[0].addressSpaces -join ',') | Should -BeExactly '192.0.2.0/25,192.0.2.128/25'
        $subnet = @($result.Network.vnets[0].subnets | Where-Object { $_.name -ceq 'subnet-2' })
        ($subnet[0].prefixes -join ',') | Should -BeExactly '192.0.2.64/27,192.0.2.96/27'
    }

    It 'sets defaultOutboundAccess to false on every subnet, whatever the source says: true, false or nothing' {
        $topology = Get-ExpectedTopology
        $topology.networks[0].subnets[0].defaultOutboundAccess = $true
        $topology.networks[0].subnets[1].defaultOutboundAccess = $false
        $result = Get-IsolatedNetworkPlan -Topology $topology
        $subnet = @($result.Network.vnets[0].subnets)
        $subnet.Count | Should -Be 2
        foreach ($entry in $subnet) { $entry.defaultOutboundAccess | Should -BeOfType [bool]; $entry.defaultOutboundAccess | Should -BeFalse }
    }

    It 'copies the delegations and the service endpoints of a subnet as read' {
        $result = Get-IsolatedNetworkPlan -Topology (Get-ExpectedTopology)
        $subnet = @($result.Network.vnets[0].subnets | Where-Object { $_.name -ceq 'subnet-1' })
        ($subnet[0].delegations -join ',') | Should -BeExactly 'Microsoft.DBforMySQL/flexibleServers'
        ($subnet[0].serviceEndpoints -join ',') | Should -BeExactly 'Microsoft.Storage'
        $other = @($result.Network.vnets[0].subnets | Where-Object { $_.name -ceq 'subnet-2' })
        @($other[0].delegations).Count | Should -Be 0
        @($other[0].serviceEndpoints).Count | Should -Be 0
    }

    It 'holds no address of a network interface and no address of a DNS server: not in the plan of a topology that carries them in its fixtures' {
        $result = Get-IsolatedNetworkPlan -Topology (Get-ExpectedTopology)
        $text = Get-Json -Value $result
        $text.Contains('198.51.100.5') | Should -BeFalse -Because 'the custom DNS server is not copied'
        $text.Contains('198.51.100.4') | Should -BeFalse -Because 'the appliance outside the twin address space is not copied'
        @($result.Network.vnets[0].PSObject.Properties.Name) -join ',' | Should -BeExactly 'name,addressSpaces,subnets'
        @($result.Network.vnets[0].subnets[0].PSObject.Properties.Name) -join ',' | Should -BeExactly 'name,prefixes,delegations,serviceEndpoints,defaultOutboundAccess,nsg,routeTable'
    }

    It 'is pure: no read of Azure, whatever the topology holds' {
        Mock Invoke-ScanAzRest -ModuleName IsolatedReip -MockWith { throw 'a pure function must not read Azure' }
        $null = Get-IsolatedNetworkPlan -Topology (Get-ExpectedTopology)
        Should -Invoke Invoke-ScanAzRest -ModuleName IsolatedReip -Times 0 -Exactly
    }

    It 'does not depend on the order of the networks, subnets, routes, rules and zones of the topology' {
        $topology = Get-ExpectedTopology
        $first = Get-Json -Value (Get-IsolatedNetworkPlan -Topology $topology)
        $second = Get-ExpectedTopology
        [array]::Reverse($second.networks[0].subnets)
        [array]::Reverse($second.routeTables[0].routes)
        [array]::Reverse($second.securityGroups[0].rules)
        [array]::Reverse($second.privateEndpoints)
        [array]::Reverse($second.privateDnsZones)
        Get-Json -Value (Get-IsolatedNetworkPlan -Topology $second) | Should -BeExactly $first
    }

    It 'orders the lists by name, ordinal ignoring case: a name in capitals comes with its lower-case neighbours, not before them all' {
        $topology = New-MiniTopology -Subnet @((New-MiniSubnet -Name 'b-lower' -Prefix '192.0.2.0/27'), (New-MiniSubnet -Name 'A-upper' -Prefix '192.0.2.32/27'), (New-MiniSubnet -Name 'c-lower' -Prefix '192.0.2.64/27'))
        $result = Get-IsolatedNetworkPlan -Topology $topology
        (@($result.Network.vnets[0].subnets | ForEach-Object { $_.name }) -join ',') | Should -BeExactly 'A-upper,b-lower,c-lower'
    }

    It 'refuses a topology that is no object, as an argument error' {
        { Get-IsolatedNetworkPlan -Topology 'text' } | Should -Throw -ExceptionType ([System.ArgumentException])
        { Get-IsolatedNetworkPlan -Topology 7 } | Should -Throw -ExceptionType ([System.ArgumentException])
        { Get-IsolatedNetworkPlan -Topology @(1, 2) } | Should -Throw -ExceptionType ([System.ArgumentException])
        { Get-IsolatedNetworkPlan -Topology $null } | Should -Throw -ExceptionType ([System.ArgumentException])
    }

    It 'plans an empty topology as a plan with no network and no allowance' {
        $result = Get-IsolatedNetworkPlan -Topology ([pscustomobject]@{ networks = @(); securityGroups = @(); routeTables = @(); privateEndpoints = @(); privateDnsZones = @() })
        $result.State | Should -BeExactly 'complete'
        @($result.Network.vnets).Count | Should -Be 0
        @($result.Network.securityGroups).Count | Should -Be 0
        @($result.Omitted).Count | Should -Be 0
        @($result.Substituted).Count | Should -Be 0
    }
}

Describe 'IsolatedReip.psm1: platform subnets, peerings, private endpoints, custom DNS and zone links are left out or replaced, with the closed words of the allowance lists' {
    It 'omits the subnet of the expected topology that is a platform subnet, with the reason platform-subnet and the bare name' {
        $result = Get-IsolatedNetworkPlan -Topology (Get-ExpectedTopology)
        $item = @($result.Omitted | Where-Object { $_.kind -ceq 'subnet' })
        $item.Count | Should -Be 1
        $item[0].ref | Should -BeExactly 'GatewaySubnet'
        $item[0].reason | Should -BeExactly 'platform-subnet'
        @($result.Network.vnets[0].subnets | Where-Object { $_.name -ceq 'GatewaySubnet' }).Count | Should -Be 0
    }

    It 'reads the platform flag of a subnet as a boolean: only the boolean true makes a platform subnet, and the text true, the number 1, null and a missing flag do not' {
        $flagCase = @('boolean true', 'boolean false', 'text true', 'number 1', 'null', 'missing')
        foreach ($label in $flagCase) {
            $subnet = New-MiniSubnet -Name 'flagged'
            switch ($label) {
                'boolean true' { $subnet.platform = $true }
                'text true' { $subnet.platform = 'true' }
                'number 1' { $subnet.platform = 1 }
                'null' { $subnet.platform = $null }
                'missing' { $null = $subnet.PSObject.Properties.Remove('platform') }
            }
            $result = Get-IsolatedNetworkPlan -Topology (New-MiniTopology -Subnet @($subnet))
            $omitted = @($result.Omitted | Where-Object { $_.kind -ceq 'subnet' })
            $kept = @($result.Network.vnets[0].subnets | ForEach-Object { $_.name })
            if ($label -ceq 'boolean true') {
                $omitted.Count | Should -Be 1
                $omitted[0].ref | Should -BeExactly 'flagged'
                $omitted[0].reason | Should -BeExactly 'platform-subnet'
                $kept.Count | Should -Be 0
            }
            else {
                $omitted.Count | Should -Be 0 -Because "the platform flag is $label"
                ($kept -join ',') | Should -BeExactly 'flagged' -Because "the platform flag is $label"
            }
        }
    }

    It 'omits one peering for each network with a peering count above zero (the count itself is not kept)' {
        $topology = New-MiniTopology
        $second = [pscustomobject]@{ id = '/subscriptions/<subscription-id>/resourceGroups/rg-1/providers/Microsoft.Network/virtualNetworks/net-2'; name = 'net-2'; addressSpaces = @('192.0.2.128/25'); dnsServers = @(); subnets = @(); peeringCount = 3 }
        $third = [pscustomobject]@{ id = '/subscriptions/<subscription-id>/resourceGroups/rg-1/providers/Microsoft.Network/virtualNetworks/net-3'; name = 'net-3'; addressSpaces = @('198.51.100.0/25'); dnsServers = @(); subnets = @(); peeringCount = 0 }
        $topology.networks[0].peeringCount = 1
        $topology.networks = @($topology.networks[0], $second, $third)
        $items = @((Get-IsolatedNetworkPlan -Topology $topology).Omitted | Where-Object { $_.kind -ceq 'peering' })
        (@($items | ForEach-Object { $_.ref }) -join ',') | Should -BeExactly 'net,net-2'
        foreach ($item in $items) { $item.reason | Should -BeExactly 'peering' }
    }

    It 'omits every private endpoint with the reason external-target, by its name' {
        $result = Get-IsolatedNetworkPlan -Topology (Get-ExpectedTopology)
        $items = @($result.Omitted | Where-Object { $_.kind -ceq 'privateEndpoint' })
        (@($items | ForEach-Object { $_.ref }) -join ',') | Should -BeExactly 'pe-1,pe-2'
        foreach ($item in $items) { $item.reason | Should -BeExactly 'external-target' }
    }

    It 'replaces custom DNS by Azure-provided DNS for each network that has a custom server, naming the network, and for no other' {
        $result = Get-IsolatedNetworkPlan -Topology (Get-ExpectedTopology)
        $items = @($result.Substituted | Where-Object { $_.kind -ceq 'dnsServers' })
        $items.Count | Should -Be 1
        $items[0].ref | Should -BeExactly 'vnet-1'
        $items[0].from | Should -BeExactly 'custom'
        $items[0].to | Should -BeExactly 'azure-provided'
        $items[0].reason | Should -BeExactly 'external-dns'
        $topology = Get-ExpectedTopology
        $topology.networks[0].dnsServers = @()
        @((Get-IsolatedNetworkPlan -Topology $topology).Substituted | Where-Object { $_.kind -ceq 'dnsServers' }).Count | Should -Be 0
    }

    It 'links a zone to the networks of the source group only, omits the link to a network outside it once per zone, and keeps the zone' {
        $result = Get-IsolatedNetworkPlan -Topology (Get-ExpectedTopology)
        $zone1 = @($result.Network.privateDnsZones | Where-Object { $_.name -ceq 'zone-1' })
        $zone2 = @($result.Network.privateDnsZones | Where-Object { $_.name -ceq 'zone-2' })
        ($zone1[0].linkedVnets -join ',') | Should -BeExactly 'vnet-1'
        ($zone2[0].linkedVnets -join ',') | Should -BeExactly 'vnet-1'
        $items = @($result.Omitted | Where-Object { $_.kind -ceq 'dnsZoneLink' })
        $items.Count | Should -Be 1
        $items[0].ref | Should -BeExactly 'zone-2'
        $items[0].reason | Should -BeExactly 'external-network'
    }

    It 'omits one dnsZoneLink for a zone with two links to outside networks, keeps the zone with no link when every link is outside, and matches a link to a network without regard to case' {
        $topology = New-MiniTopology
        $topology.privateDnsZones = @(
            [pscustomobject]@{ name = 'zone-a'; linkedNetworkRefs = @('/subscriptions/<subscription-id>/resourceGroups/rg-2/providers/Microsoft.Network/virtualNetworks/x', '/subscriptions/<subscription-id>/resourceGroups/rg-3/providers/Microsoft.Network/virtualNetworks/y') }
            [pscustomobject]@{ name = 'zone-b'; linkedNetworkRefs = @('/SUBSCRIPTIONS/<subscription-id>/RESOURCEGROUPS/RG-1/PROVIDERS/MICROSOFT.NETWORK/VIRTUALNETWORKS/NET') }
        )
        $result = Get-IsolatedNetworkPlan -Topology $topology
        $zoneA = @($result.Network.privateDnsZones | Where-Object { $_.name -ceq 'zone-a' })
        $zoneB = @($result.Network.privateDnsZones | Where-Object { $_.name -ceq 'zone-b' })
        @($zoneA[0].linkedVnets).Count | Should -Be 0
        ($zoneB[0].linkedVnets -join ',') | Should -BeExactly 'net'
        $items = @($result.Omitted | Where-Object { $_.kind -ceq 'dnsZoneLink' })
        (@($items | ForEach-Object { $_.ref }) -join ',') | Should -BeExactly 'zone-a'
    }
}

Describe 'IsolatedReip.psm1: the route rule is a closed allowlist and the appliance rule is IPv4 arithmetic of its own' {
    It 'keeps a None route and a VnetLocal route as they are, with no address' {
        $topology = New-MiniTopology -Route @((New-MiniRoute -Name 'r-none' -Type 'None'), (New-MiniRoute -Name 'r-local' -Type 'VnetLocal'))
        $result = Get-IsolatedNetworkPlan -Topology $topology
        $routes = @($result.Network.routeTables[0].routes)
        (@($routes | ForEach-Object { '{0}:{1}:{2}' -f $_.name, $_.nextHopType, $_.nextHopIp }) -join ',') | Should -BeExactly 'r-local:VnetLocal:,r-none:None:'
        @($result.Substituted).Count | Should -Be 0
    }

    It 'turns a route with the next hop <Word> into a None route and records the substitution' -ForEach $script:ChangedNextHop {
        $topology = New-MiniTopology -Route @((New-MiniRoute -Name 'r-1' -Type $Word))
        $result = Get-IsolatedNetworkPlan -Topology $topology
        $result.State | Should -BeExactly 'complete'
        $route = $result.Network.routeTables[0].routes[0]
        $route.nextHopType | Should -BeExactly 'None'
        $route.nextHopIp | Should -BeNullOrEmpty
        $route.prefix | Should -BeExactly '192.0.2.0/24'
        $item = @($result.Substituted)
        $item.Count | Should -Be 1
        $item[0].kind | Should -BeExactly 'route'
        $item[0].ref | Should -BeExactly 'r-1'
        $item[0].from | Should -BeExactly $Word
        $item[0].to | Should -BeExactly 'None'
        $item[0].reason | Should -BeExactly 'next-hop-not-allowed'
    }

    It 'refuses the plan for the next-hop word that is outside the seven: <Name>' -ForEach $script:UnknownNextHop {
        $topology = New-MiniTopology -Route @((New-MiniRoute -Name 'r-1' -Type 'None'), (New-MiniRoute -Name 'r-2' -Type $Word))
        $result = Get-IsolatedNetworkPlan -Topology $topology
        $result.State | Should -BeExactly 'unavailable'
        $result.Reason | Should -BeExactly 'topology-unsupported'
        $result.Detail | Should -BeExactly 'unknown-next-hop'
    }

    It 'treats an appliance address as <Name>' -ForEach $script:Appliance {
        $topology = New-MiniTopology -AddressSpace @('192.0.2.0/25') -Route @((New-MiniRoute -Name 'r-1' -Type 'VirtualAppliance' -Address $Address))
        $result = Get-IsolatedNetworkPlan -Topology $topology
        $route = $result.Network.routeTables[0].routes[0]
        if ($Inside) {
            $route.nextHopType | Should -BeExactly 'VirtualAppliance'
            $route.nextHopIp | Should -BeExactly $Address
            @($result.Substituted).Count | Should -Be 0
        }
        else {
            $route.nextHopType | Should -BeExactly 'None'
            $route.nextHopIp | Should -BeNullOrEmpty
            @($result.Substituted).Count | Should -Be 1
            $result.Substituted[0].from | Should -BeExactly 'VirtualAppliance'
        }
    }

    It 'refuses an octet above 255 whose bits would land inside the address space if they were ORed into the octet before: <Name>' -ForEach @(
        @{ Name = '203.0.112.256 would read as 203.0.113.0'; Space = '203.0.113.0/24'; Address = '203.0.112.256' }
        @{ Name = '192.0.0.512 would read as 192.0.2.0'; Space = '192.0.2.0/25'; Address = '192.0.0.512' }
    ) {
        $topology = New-MiniTopology -AddressSpace @($Space) -Route @((New-MiniRoute -Name 'r-1' -Type 'VirtualAppliance' -Address $Address))
        $route = (Get-IsolatedNetworkPlan -Topology $topology).Network.routeTables[0].routes[0]
        $route.nextHopType | Should -BeExactly 'None'
        $route.nextHopIp | Should -BeNullOrEmpty
    }

    It 'treats an appliance address that is null as outside, and the text of a null address never reaches the plan' {
        $topology = New-MiniTopology -Route @((New-MiniRoute -Name 'r-1' -Type 'VirtualAppliance' -Address $null))
        $route = (Get-IsolatedNetworkPlan -Topology $topology).Network.routeTables[0].routes[0]
        $route.nextHopType | Should -BeExactly 'None'
    }

    It 'decides the next hop in one place: the plan keeps a route exactly when the rule table finds no violation in the same route, for every word of the vocabulary and an address inside, outside and none' {
        foreach ($word in @(& $script:Module { $script:NextHopVocabulary })) {
            foreach ($address in @('192.0.2.9', '198.51.100.9', $null)) {
                $topology = New-MiniTopology -AddressSpace @('192.0.2.0/25') -Route @((New-MiniRoute -Name 'r-1' -Type $word -Address $address))
                $kept = (Get-IsolatedNetworkPlan -Topology $topology).Network.routeTables[0].routes[0].nextHopType -ceq $word
                $route = [pscustomobject]@{ Table = 'rt'; Name = 'r-1'; NextHopType = $word; NextHopIp = $address }
                $observed = [pscustomobject]@{ Networks = @([pscustomobject]@{ Name = 'vnet'; AddressSpaces = @('192.0.2.0/25'); PeeringCount = 0; Subnets = @() }); Resources = @(); Nics = @(); PrivateEndpoints = @(); Routes = @($route) }
                (Test-TwinIsolation -Observed $observed).Compliant | Should -Be $kept -Because "$word with the address '$address'"
            }
        }
    }

    It 'takes the union of the address spaces of every network of the topology as the twin address space' {
        $topology = New-MiniTopology -AddressSpace @('192.0.2.0/25') -Route @((New-MiniRoute -Name 'r-1' -Type 'VirtualAppliance' -Address '198.51.100.9'))
        $other = [pscustomobject]@{ id = '/subscriptions/<subscription-id>/resourceGroups/rg-1/providers/Microsoft.Network/virtualNetworks/net-2'; name = 'net-2'; addressSpaces = @('198.51.100.0/24'); dnsServers = @(); subnets = @(); peeringCount = 0 }
        $topology.networks = @($topology.networks[0], $other)
        (Get-IsolatedNetworkPlan -Topology $topology).Network.routeTables[0].routes[0].nextHopType | Should -BeExactly 'VirtualAppliance'
    }

    It 'reads a prefix of /32 as one address, a prefix of /0 as every IPv4 address, and a prefix that is not IPv4 as nothing' {
        $one = New-MiniTopology -AddressSpace @('192.0.2.7/32') -Route @((New-MiniRoute -Name 'in' -Type 'VirtualAppliance' -Address '192.0.2.7'), (New-MiniRoute -Name 'out' -Type 'VirtualAppliance' -Address '192.0.2.8'))
        $routes = @((Get-IsolatedNetworkPlan -Topology $one).Network.routeTables[0].routes)
        (@($routes | ForEach-Object { '{0}:{1}' -f $_.name, $_.nextHopType }) -join ',') | Should -BeExactly 'in:VirtualAppliance,out:None'
        $all = New-MiniTopology -AddressSpace @('0.0.0.0/0') -Route @((New-MiniRoute -Name 'r' -Type 'VirtualAppliance' -Address '203.0.113.200'))
        (Get-IsolatedNetworkPlan -Topology $all).Network.routeTables[0].routes[0].nextHopType | Should -BeExactly 'VirtualAppliance'
        $six = New-MiniTopology -AddressSpace @('2001:db8::/32') -Route @((New-MiniRoute -Name 'r' -Type 'VirtualAppliance' -Address '192.0.2.4'))
        (Get-IsolatedNetworkPlan -Topology $six).Network.routeTables[0].routes[0].nextHopType | Should -BeExactly 'None'
    }

    It 'reads a prefix with host bits set by its network part, and a malformed prefix as nothing' {
        $set = New-MiniTopology -AddressSpace @('192.0.2.77/25') -Route @((New-MiniRoute -Name 'r' -Type 'VirtualAppliance' -Address '192.0.2.1'))
        (Get-IsolatedNetworkPlan -Topology $set).Network.routeTables[0].routes[0].nextHopType | Should -BeExactly 'VirtualAppliance'
        foreach ($bad in @('192.0.2.0/33', '192.0.2.0/', '192.0.2.0', '192.0.2.0/025', '192.0.2.0/25 ', "192.0.2.0/25`n", '192.0.2.0/-1')) {
            $topology = New-MiniTopology -AddressSpace @($bad) -Route @((New-MiniRoute -Name 'r' -Type 'VirtualAppliance' -Address '192.0.2.1'))
            (Get-IsolatedNetworkPlan -Topology $topology).Network.routeTables[0].routes[0].nextHopType | Should -BeExactly 'None' -Because "the prefix '$($bad.Replace("`n", '\n'))' holds nothing"
        }
    }

    It 'names a route by the route table and the route only when the same route name occurs under two route tables' {
        $topology = New-MiniTopology -Route @((New-MiniRoute -Name 'shared' -Type 'Internet'), (New-MiniRoute -Name 'only-here' -Type 'Internet'))
        $topology.routeTables = @($topology.routeTables[0], [pscustomobject]@{ id = '/subscriptions/<subscription-id>/resourceGroups/rg-1/providers/Microsoft.Network/routeTables/rt-2'; name = 'rt-2'; routes = @((New-MiniRoute -Name 'SHARED' -Type 'Internet')) })
        $refs = @((Get-IsolatedNetworkPlan -Topology $topology).Substituted | ForEach-Object { $_.ref })
        ($refs | Sort-Object -CaseSensitive) -join ',' | Should -BeExactly 'only-here,rt-2/SHARED,rt/shared'
    }
}

Describe 'IsolatedReip.psm1: security rules, links of a subnet and the refs of the allowances' {
    It 'omits a rule whose sources are empty, as an application security group, and never reads the empty list as any' {
        $topology = New-MiniTopology -Rule @((New-MiniRule -Name 'asg-src' -Source @()), (New-MiniRule -Name 'plain' -Priority 200))
        $result = Get-IsolatedNetworkPlan -Topology $topology
        (@($result.Network.securityGroups[0].rules | ForEach-Object { $_.name }) -join ',') | Should -BeExactly 'plain'
        $item = @($result.Omitted | Where-Object { $_.kind -ceq 'securityRule' })
        $item.Count | Should -Be 1
        $item[0].ref | Should -BeExactly 'asg-src'
        $item[0].reason | Should -BeExactly 'asg-reference'
        (Get-Json -Value $result).Contains('asg-src"') | Should -BeTrue
        @($result.Network.securityGroups[0].rules | Where-Object { @($_.sources).Count -eq 0 -or @($_.destinations).Count -eq 0 }).Count | Should -Be 0
    }

    It 'omits a rule whose destinations are empty, and a rule whose two lists are empty once' {
        $topology = New-MiniTopology -Rule @((New-MiniRule -Name 'asg-dst' -Destination @()), (New-MiniRule -Name 'asg-both' -Priority 300 -Source @() -Destination @()))
        $result = Get-IsolatedNetworkPlan -Topology $topology
        @($result.Network.securityGroups[0].rules).Count | Should -Be 0
        (@($result.Omitted | Where-Object { $_.kind -ceq 'securityRule' } | ForEach-Object { $_.ref }) -join ',') | Should -BeExactly 'asg-both,asg-dst'
    }

    It 'copies a rule with both lists non-empty as read, in the order of the priority, and a list of one item stays a list of one' {
        $topology = New-MiniTopology -Rule @((New-MiniRule -Name 'b' -Priority 200 -Source @('192.0.2.0/26') -Destination @('VirtualNetwork') -DestinationPort @('80', '443')), (New-MiniRule -Name 'a' -Priority 300 -Source @('*') -Destination @('*')))
        $rules = @((Get-IsolatedNetworkPlan -Topology $topology).Network.securityGroups[0].rules)
        (@($rules | ForEach-Object { $_.name }) -join ',') | Should -BeExactly 'b,a'
        ($rules[0].sources -join ',') | Should -BeExactly '192.0.2.0/26'
        ($rules[0].destinations -join ',') | Should -BeExactly 'VirtualNetwork'
        ($rules[0].destinationPorts -join ',') | Should -BeExactly '80,443'
        $rules[1].sources.GetType().Name | Should -BeExactly 'String[]'
        @($rules[1].sources).Count | Should -Be 1
        $rules[0].priority | Should -Be 200
        $rules[0].direction | Should -BeExactly 'Inbound'
        $rules[0].access | Should -BeExactly 'Allow'
        $rules[0].protocol | Should -BeExactly 'Tcp'
    }

    It 'refuses the plan for a rule with no port range, which no real rule has' {
        $topology = New-MiniTopology -Rule @((New-MiniRule -Name 'no-ports' -DestinationPort @()))
        $result = Get-IsolatedNetworkPlan -Topology $topology
        $result.State | Should -BeExactly 'unavailable'
        $result.Reason | Should -BeExactly 'topology-unsupported'
        $result.Detail | Should -BeExactly 'rule-ports'
        $topology = New-MiniTopology -Rule @((New-MiniRule -Name 'no-source-ports' -SourcePort @()))
        (Get-IsolatedNetworkPlan -Topology $topology).Detail | Should -BeExactly 'rule-ports'
    }

    It 'rebuilds the link of a subnet to a security group and a route table of the source group by name, and to nothing when there is no link' {
        $id = '/subscriptions/<subscription-id>/resourceGroups/rg-1/providers/Microsoft.Network'
        $topology = New-MiniTopology -Subnet @((New-MiniSubnet -Name 'linked' -Nsg "$id/networkSecurityGroups/nsg" -Table "$id/routeTables/rt"), (New-MiniSubnet -Name 'upper-case-link' -Prefix '192.0.2.32/27' -Nsg "$($id.ToUpperInvariant())/NETWORKSECURITYGROUPS/NSG"), (New-MiniSubnet -Name 'bare' -Prefix '192.0.2.64/27'))
        $result = Get-IsolatedNetworkPlan -Topology $topology
        $subnets = @($result.Network.vnets[0].subnets)
        (@($subnets | ForEach-Object { '{0}:{1}:{2}' -f $_.name, $_.nsg, $_.routeTable }) -join ',') | Should -BeExactly 'bare::,linked:nsg:rt,upper-case-link:nsg:'
        @($result.Omitted | Where-Object { $_.kind -ceq 'subnetLink' }).Count | Should -Be 0
    }

    It 'omits the link of a subnet to a security group or a route table that is not in the source group, once for each subnet, and keeps the subnet without that link' {
        $id = '/subscriptions/<subscription-id>/resourceGroups/rg-1/providers/Microsoft.Network'
        $other = '/subscriptions/<subscription-id>/resourceGroups/rg-other/providers/Microsoft.Network'
        $topology = New-MiniTopology -Subnet @((New-MiniSubnet -Name 'nsg-out' -Nsg "$other/networkSecurityGroups/x"), (New-MiniSubnet -Name 'table-out' -Prefix '192.0.2.32/27' -Table "$other/routeTables/y"), (New-MiniSubnet -Name 'both-out' -Prefix '192.0.2.64/27' -Nsg "$other/networkSecurityGroups/x" -Table "$other/routeTables/y"), (New-MiniSubnet -Name 'mixed' -Prefix '192.0.2.96/27' -Nsg "$id/networkSecurityGroups/nsg" -Table "$other/routeTables/y"))
        $result = Get-IsolatedNetworkPlan -Topology $topology
        $items = @($result.Omitted | Where-Object { $_.kind -ceq 'subnetLink' })
        (@($items | ForEach-Object { $_.ref }) -join ',') | Should -BeExactly 'both-out,mixed,nsg-out,table-out'
        foreach ($item in $items) { $item.reason | Should -BeExactly 'external-target' }
        $subnets = @($result.Network.vnets[0].subnets)
        (@($subnets | ForEach-Object { '{0}:{1}:{2}' -f $_.name, $_.nsg, $_.routeTable }) -join ',') | Should -BeExactly 'both-out::,mixed:nsg:,nsg-out::,table-out::'
    }

    It 'names a subnet and a rule by the parent and the child when the same child name occurs under two parents, ignoring case, and by the bare name otherwise' {
        $id = '/subscriptions/<subscription-id>/resourceGroups/rg-1/providers/Microsoft.Network'
        $topology = New-MiniTopology -Subnet @((New-MiniSubnet -Name 'GatewaySubnet' -Platform $true), (New-MiniSubnet -Name 'AzureBastionSubnet' -Prefix '192.0.2.32/27' -Platform $true)) -Rule @((New-MiniRule -Name 'rule-x' -Source @()), (New-MiniRule -Name 'rule-y' -Priority 200 -Source @()))
        $topology.networks = @($topology.networks[0], [pscustomobject]@{ id = "$id/virtualNetworks/net-2"; name = 'net-2'; addressSpaces = @('192.0.2.128/25'); dnsServers = @(); peeringCount = 0; subnets = @((New-MiniSubnet -Name 'gatewaysubnet' -Prefix '192.0.2.128/27' -Platform $true)) })
        $topology.securityGroups = @($topology.securityGroups[0], [pscustomobject]@{ id = "$id/networkSecurityGroups/nsg-2"; name = 'nsg-2'; rules = @((New-MiniRule -Name 'RULE-X' -Source @())) })
        $result = Get-IsolatedNetworkPlan -Topology $topology
        $subnetRef = @($result.Omitted | Where-Object { $_.kind -ceq 'subnet' } | ForEach-Object { $_.ref })
        ($subnetRef | Sort-Object -CaseSensitive) -join ',' | Should -BeExactly 'AzureBastionSubnet,net-2/gatewaysubnet,net/GatewaySubnet'
        $ruleRef = @($result.Omitted | Where-Object { $_.kind -ceq 'securityRule' } | ForEach-Object { $_.ref })
        ($ruleRef | Sort-Object -CaseSensitive) -join ',' | Should -BeExactly 'nsg-2/RULE-X,nsg/rule-x,rule-y'
    }

    It 'orders the allowances by kind, in the order of the closed lists, and then by ref' {
        $result = Get-IsolatedNetworkPlan -Topology (Get-ExpectedTopology)
        (@($result.Omitted | ForEach-Object { $_.kind }) -join ',') | Should -BeExactly 'subnet,peering,privateEndpoint,privateEndpoint,dnsZoneLink'
        $kinds = @($result.Substituted | ForEach-Object { $_.kind })
        ($kinds -join ',') | Should -BeExactly 'route,route,route,route,route,route,dnsServers'
    }
}

Describe 'IsolatedReip.psm1: the rule table is one list, and it judges a plan and an observed twin alike' {
    It 'Get-IsolationRules lists the nine rules in their fixed order, each with an id, a title that names no resource, a remediation and a test' {
        $rules = @(Get-IsolationRules)
        (@($rules | ForEach-Object { $_.Id }) -join ',') | Should -BeExactly 'peering,public-ip,gateway,firewall,bastion,nat-gateway,private-endpoint,route-next-hop,default-outbound-access'
        foreach ($rule in $rules) {
            $rule.Id | Should -Match '\A[a-z][a-z-]{2,30}\z'
            $rule.Title | Should -Not -BeNullOrEmpty
            $rule.Title | Should -Not -Match '[<>{}"]'
            $rule.Remediation | Should -Not -BeNullOrEmpty
            $rule.Test | Should -BeOfType [scriptblock]
        }
    }

    It 'judges the plan of the expected topology compliant' {
        $plan = [pscustomobject]@{ network = (Get-IsolatedNetworkPlan -Topology (Get-ExpectedTopology)).Network }
        $verdict = Test-TwinIsolation -Plan $plan
        $verdict.Compliant | Should -BeTrue
        @($verdict.Violation).Count | Should -Be 0
    }

    It 'fails a plan with a route to <Word> (the rule route-next-hop) and names the route' -ForEach $script:ChangedNextHop {
        $network = (Get-IsolatedNetworkPlan -Topology (Get-ExpectedTopology)).Network
        $network.routeTables[0].routes[0].nextHopType = $Word
        $verdict = Test-TwinIsolation -Plan ([pscustomobject]@{ network = $network })
        $verdict.Compliant | Should -BeFalse
        @($verdict.Violation).Count | Should -Be 1
        $verdict.Violation[0].Rule | Should -BeExactly 'route-next-hop'
        $verdict.Violation[0].Ref | Should -BeExactly 'rt-1/route-1'
    }

    It 'fails a plan whose route type holds an invisible character, which is not the word that it looks like' {
        foreach ($word in @(('None' + [char]0x200B), ('Vnet' + [char]0x00AD + 'Local'), ('VirtualAppliance' + [char]0x200B))) {
            $network = (Get-IsolatedNetworkPlan -Topology (Get-ExpectedTopology)).Network
            $network.routeTables[0].routes[0].nextHopType = $word
            $verdict = Test-TwinIsolation -Plan ([pscustomobject]@{ network = $network })
            $verdict.Compliant | Should -BeFalse
            $verdict.Violation[0].Rule | Should -BeExactly 'route-next-hop'
        }
    }

    It 'fails a plan whose appliance route lies outside the twin address space or has no address, and passes one that lies inside' {
        $network = (Get-IsolatedNetworkPlan -Topology (Get-ExpectedTopology)).Network
        $route = $network.routeTables[0].routes[5]
        $route.nextHopType | Should -BeExactly 'VirtualAppliance'
        (Test-TwinIsolation -Plan ([pscustomobject]@{ network = $network })).Compliant | Should -BeTrue
        $route.nextHopIp = '198.51.100.4'
        (Test-TwinIsolation -Plan ([pscustomobject]@{ network = $network })).Compliant | Should -BeFalse
        $route.nextHopIp = ''
        (Test-TwinIsolation -Plan ([pscustomobject]@{ network = $network })).Compliant | Should -BeFalse
        $route.nextHopIp = $null
        (Test-TwinIsolation -Plan ([pscustomobject]@{ network = $network })).Compliant | Should -BeFalse
    }

    It 'fails a plan whose subnet does not say defaultOutboundAccess false: true, nothing, null and text' {
        foreach ($value in @($true, 'false', 0)) {
            $network = (Get-IsolatedNetworkPlan -Topology (Get-ExpectedTopology)).Network
            $network.vnets[0].subnets[0].defaultOutboundAccess = $value
            $verdict = Test-TwinIsolation -Plan ([pscustomobject]@{ network = $network })
            $verdict.Compliant | Should -BeFalse -Because "the value '$value' is not false"
            $verdict.Violation[0].Rule | Should -BeExactly 'default-outbound-access'
            $verdict.Violation[0].Ref | Should -BeExactly 'vnet-1/subnet-1'
        }
        $network = (Get-IsolatedNetworkPlan -Topology (Get-ExpectedTopology)).Network
        $network.vnets[0].subnets[0].defaultOutboundAccess = $null
        (Test-TwinIsolation -Plan ([pscustomobject]@{ network = $network })).Compliant | Should -BeFalse
        $network.vnets[0].subnets[0].PSObject.Properties.Remove('defaultOutboundAccess')
        (Test-TwinIsolation -Plan ([pscustomobject]@{ network = $network })).Compliant | Should -BeFalse
    }

    It 'lists the violations in the order of the rule table and then by ref, and a plan has no resource that the other rules could find' {
        $network = (Get-IsolatedNetworkPlan -Topology (Get-ExpectedTopology)).Network
        $network.vnets[0].subnets[1].defaultOutboundAccess = $true
        $network.vnets[0].subnets[0].defaultOutboundAccess = $true
        $network.routeTables[0].routes[1].nextHopType = 'Internet'
        $network.routeTables[0].routes[0].nextHopType = 'Internet'
        $verdict = Test-TwinIsolation -Plan ([pscustomobject]@{ network = $network })
        (@($verdict.Violation | ForEach-Object { '{0}={1}' -f $_.Rule, $_.Ref }) -join ',') | Should -BeExactly 'route-next-hop=rt-1/route-1,route-next-hop=rt-1/route-2,default-outbound-access=vnet-1/subnet-1,default-outbound-access=vnet-1/subnet-2'
        $clean = ConvertTo-IsolationView -Plan ([pscustomobject]@{ network = (Get-IsolatedNetworkPlan -Topology (Get-ExpectedTopology)).Network })
        foreach ($name in @('Peerings', 'PublicIps', 'Gateways', 'Firewalls', 'Bastions', 'NatGateways', 'PrivateEndpoints')) { @($clean.$name).Count | Should -Be 0 -Because "a plan has no $name" }
    }

    It 'reads the plan and the observed twin into the same view members' {
        $plan = ConvertTo-IsolationView -Plan ([pscustomobject]@{ network = (Get-IsolatedNetworkPlan -Topology (Get-ExpectedTopology)).Network })
        $world = New-ObservedWorld
        Install-ObservedWorld -World $world
        $observed = ConvertTo-IsolationView -Observed (Get-ObservedTwin -Context (New-TestContext)).Observed
        (@($plan.PSObject.Properties.Name) -join ',') | Should -BeExactly (@($observed.PSObject.Properties.Name) -join ',')
    }

    It 'judges the observed twin of the clean fixture compliant, with the appliance route inside the address space passing' {
        $world = New-ObservedWorld
        Install-ObservedWorld -World $world
        $read = Get-ObservedTwin -Context (New-TestContext)
        $read.State | Should -BeExactly 'complete'
        $verdict = Test-TwinIsolation -Observed $read.Observed
        $verdict.Compliant | Should -BeTrue
        @($verdict.Violation).Count | Should -Be 0
    }

    It 'fails the observed twin for <Name> with the rule <Rule> and with no other rule' -ForEach $script:ObservedCase {
        $world = New-ObservedWorld -Mutate $Mutate -AsHashtable
        Install-ObservedWorld -World $world
        $read = Get-ObservedTwin -Context (New-TestContext)
        $read.State | Should -BeExactly 'complete'
        $verdict = Test-TwinIsolation -Observed $read.Observed
        $verdict.Compliant | Should -BeFalse
        (@($verdict.Violation | ForEach-Object { $_.Rule } | Sort-Object -Unique) -join ',') | Should -BeExactly $Rule
    }

    It 'fails closed for an observed private endpoint whose target is not known to be in the group: false, no member, null, text and a number; and passes one that is' {
        $space = @([pscustomobject]@{ Name = 'vnet-1'; AddressSpaces = @('192.0.2.0/24'); PeeringCount = 0; Subnets = @() })
        $endpointCase = @(
            [pscustomobject]@{ Name = 'pe-1'; TargetInGroup = $false }
            [pscustomobject]@{ Name = 'pe-1' }
            [pscustomobject]@{ Name = 'pe-1'; TargetInGroup = $null }
            [pscustomobject]@{ Name = 'pe-1'; TargetInGroup = 'true' }
            [pscustomobject]@{ Name = 'pe-1'; TargetInGroup = 1 }
        )
        foreach ($endpoint in $endpointCase) {
            $observed = [pscustomobject]@{ Networks = $space; Resources = @(); Nics = @(); Routes = @(); PrivateEndpoints = @($endpoint) }
            $verdict = Test-TwinIsolation -Observed $observed
            $flag = $endpoint.PSObject.Properties['TargetInGroup']
            $shown = $(if ($null -eq $flag) { 'missing' } else { "'$($flag.Value)'" })
            $verdict.Compliant | Should -BeFalse -Because "the target flag is $shown"
            (@($verdict.Violation | ForEach-Object { '{0}={1}' -f $_.Rule, $_.Ref }) -join ',') | Should -BeExactly 'private-endpoint=pe-1'
        }
        $inside = [pscustomobject]@{ Networks = $space; Resources = @(); Nics = @(); Routes = @(); PrivateEndpoints = @([pscustomobject]@{ Name = 'pe-1'; TargetInGroup = $true }) }
        (Test-TwinIsolation -Observed $inside).Compliant | Should -BeTrue
    }

    It 'fails closed for an observed network interface whose public-address flag is not exactly false: true, no member, null, text and a number; and passes false' {
        $space = @([pscustomobject]@{ Name = 'vnet-1'; AddressSpaces = @('192.0.2.0/24'); PeeringCount = 0; Subnets = @() })
        $nicCase = @(
            [pscustomobject]@{ Name = 'nic-1'; HasPublicAddress = $true }
            [pscustomobject]@{ Name = 'nic-1' }
            [pscustomobject]@{ Name = 'nic-1'; HasPublicAddress = $null }
            [pscustomobject]@{ Name = 'nic-1'; HasPublicAddress = 'false' }
            [pscustomobject]@{ Name = 'nic-1'; HasPublicAddress = 0 }
        )
        foreach ($nic in $nicCase) {
            $observed = [pscustomobject]@{ Networks = $space; Resources = @(); Nics = @($nic); Routes = @(); PrivateEndpoints = @() }
            $verdict = Test-TwinIsolation -Observed $observed
            $flag = $nic.PSObject.Properties['HasPublicAddress']
            $shown = $(if ($null -eq $flag) { 'missing' } else { "'$($flag.Value)'" })
            $verdict.Compliant | Should -BeFalse -Because "the flag is $shown"
            (@($verdict.Violation | ForEach-Object { '{0}={1}' -f $_.Rule, $_.Ref }) -join ',') | Should -BeExactly 'public-ip=nic-1'
        }
        $private = [pscustomobject]@{ Networks = $space; Resources = @(); Nics = @([pscustomobject]@{ Name = 'nic-1'; HasPublicAddress = $false }); Routes = @(); PrivateEndpoints = @() }
        (Test-TwinIsolation -Observed $private).Compliant | Should -BeTrue
    }

    It 'names each violating resource in the Violation and in nothing else of a title, and a rule is judged once for every resource' {
        $world = New-ObservedWorld -AsHashtable -Mutate { param($a) $a.resources.value += @(@{ id = 'x'; name = 'pip-1'; type = 'Microsoft.Network/publicIPAddresses' }, @{ id = 'y'; name = 'pip-2'; type = 'Microsoft.Network/publicIPAddresses' }) }
        Install-ObservedWorld -World $world
        $verdict = Test-TwinIsolation -Observed (Get-ObservedTwin -Context (New-TestContext)).Observed
        (@($verdict.Violation | ForEach-Object { '{0}={1}' -f $_.Rule, $_.Ref }) -join ',') | Should -BeExactly 'public-ip=pip-1,public-ip=pip-2'
        foreach ($rule in @(Get-IsolationRules)) { $rule.Title | Should -Not -Match 'pip-' }
    }
}

Describe 'IsolatedReip.psm1: Get-ObservedTwin reads the deployed twin through six GET calls' {
    It 'reads the group, the generic list and the four typed lists, in that order, with the api-versions of the recorded manifest' {
        if ($null -eq $script:Outcome) {
            Set-ItResult -Skipped -Because 'the recorded manifest of the live read is not part of this repository'
            return
        }
        $world = New-ObservedWorld
        Install-ObservedWorld -World $world
        $null = Get-ObservedTwin -Context (New-TestContext)
        $base = "/subscriptions/$($script:Sub)/resourcegroups/rg-twin-1"
        $network = "/subscriptions/$($script:Sub)/resourceGroups/rg-twin-1/providers/Microsoft.Network"
        $expected = @(
            "GET $base`?api-version=2021-04-01"
            "GET $base/resources`?api-version=2021-04-01"
            "GET $network/virtualNetworks`?api-version=$($script:Outcome.readApiVersions.virtualNetworks)"
            "GET $network/networkInterfaces`?api-version=$($script:Outcome.readApiVersions.networkInterfaces)"
            "GET $network/routeTables`?api-version=$($script:Outcome.readApiVersions.routeTables)"
            "GET $network/privateEndpoints`?api-version=$($script:Outcome.readApiVersions.privateEndpoints)"
        )
        $world.Calls.ToArray() | Should -Be $expected
    }

    It 'sends no Method other than the default GET, never a body and never Resource Graph' {
        $world = New-ObservedWorld
        Install-ObservedWorld -World $world
        $null = Get-ObservedTwin -Context (New-TestContext)
        Should -Invoke Invoke-ScanAzRest -ModuleName IsolatedReip -Times 6 -Exactly
        Should -Invoke Invoke-ScanAzRest -ModuleName IsolatedReip -Times 0 -Exactly -ParameterFilter { $Method -and $Method -cne 'GET' }
        Should -Invoke Invoke-ScanAzRest -ModuleName IsolatedReip -Times 0 -Exactly -ParameterFilter { $PesterBoundParameters.ContainsKey('Body') }
        $world.Calls | ForEach-Object { $_ | Should -Not -Match 'resourcegraph' }
    }

    It 'keeps names and facts and never an id, an address of a network interface or a subscription' {
        $world = New-ObservedWorld
        Install-ObservedWorld -World $world
        $observed = (Get-ObservedTwin -Context (New-TestContext)).Observed
        $observed.Group | Should -BeExactly 'rg-twin-1'
        (@($observed.Networks | ForEach-Object { $_.Name }) -join ',') | Should -BeExactly 'vnet-1'
        (@($observed.Networks[0].AddressSpaces) -join ',') | Should -BeExactly '192.0.2.0/25,192.0.2.128/25'
        $observed.Networks[0].PeeringCount | Should -Be 0
        (@($observed.Networks[0].Subnets | ForEach-Object { '{0}={1}' -f $_.Name, $_.DefaultOutboundAccess }) -join ',') | Should -BeExactly 'subnet-1=False,subnet-2=False'
        (@($observed.Nics | ForEach-Object { '{0}={1}' -f $_.Name, $_.HasPublicAddress }) -join ',') | Should -BeExactly 'nic-1=False'
        (@($observed.Routes | ForEach-Object { '{0}/{1}={2}:{3}' -f $_.Table, $_.Name, $_.NextHopType, $_.NextHopIp }) -join ',') | Should -BeExactly 'rt-1/route-1=None:,rt-1/route-2=VnetLocal:,rt-1/route-3=VirtualAppliance:192.0.2.4'
        (@($observed.Resources | ForEach-Object { $_.Type }).Count) | Should -Be 5
        $text = ConvertTo-Json -InputObject $observed -Depth 10
        $text.Contains($script:Sub) | Should -BeFalse
        $text.Contains('/subscriptions/') | Should -BeFalse
    }

    It 'reads the same observed twin from answers that are objects and from answers that are dictionaries' {
        $objectWorld = New-ObservedWorld
        Install-ObservedWorld -World $objectWorld
        $fromObject = ConvertTo-Json -InputObject (Get-ObservedTwin -Context (New-TestContext)).Observed -Depth 10
        $dictionaryWorld = New-ObservedWorld -AsHashtable
        Install-ObservedWorld -World $dictionaryWorld
        $fromDictionary = ConvertTo-Json -InputObject (Get-ObservedTwin -Context (New-TestContext)).Observed -Depth 10
        $fromDictionary | Should -BeExactly $fromObject
    }

    It 'takes the group and the subscription of the context, and an explicit -Group and -SubscriptionId win over it' {
        $world = New-ObservedWorld
        Install-ObservedWorld -World $world
        $null = Get-ObservedTwin -Context (New-TestContext) -Group 'rg-other' -SubscriptionId '00000000-0000-0000-0000-000000000000'
        $world.Calls[0] | Should -BeExactly 'GET /subscriptions/00000000-0000-0000-0000-000000000000/resourcegroups/rg-other?api-version=2021-04-01'
    }

    It 'refuses a group name that cannot be a group, before any read: <Name>' -ForEach $script:BadGroup {
        $world = New-ObservedWorld
        Install-ObservedWorld -World $world
        { Get-ObservedTwin -Context (New-TestContext) -Group $Value } | Should -Throw -ExceptionType ([System.ArgumentException])
        $world.Calls.Count | Should -Be 0
    }

    It 'refuses a subscription id that is not a lower-case GUID, before any read' {
        $world = New-ObservedWorld
        Install-ObservedWorld -World $world
        foreach ($bad in @('', 'not-a-guid', $script:Sub.ToUpperInvariant(), "$($script:Sub)`n", ($script:Sub + [char]0x200B))) {
            { Get-ObservedTwin -Context (New-TestContext) -SubscriptionId $bad } | Should -Throw -ExceptionType ([System.ArgumentException])
        }
        $world.Calls.Count | Should -Be 0
    }

    It 'answers unavailable(<Reason>) with the detail <Detail> when <Name>' -ForEach $script:ReadFailure {
        $world = New-ObservedWorld
        $world.Failure[$Step] = $Status
        Install-ObservedWorld -World $world
        $read = Get-ObservedTwin -Context (New-TestContext)
        $read.State | Should -BeExactly $State
        $read.Reason | Should -BeExactly $Reason
        $read.Detail | Should -BeExactly $Detail
        $read.Observed | Should -BeNullOrEmpty
    }

    It 'stops at the first failed read and sends no read after it' {
        $world = New-ObservedWorld
        $world.Failure['virtualNetworks'] = 403
        Install-ObservedWorld -World $world
        $null = Get-ObservedTwin -Context (New-TestContext)
        $world.Calls.Count | Should -Be 3
    }

    It 'answers unavailable(timeout) for a passed deadline, whichever read meets it' {
        foreach ($step in @('group', 'resources', 'routeTables')) {
            $world = New-ObservedWorld
            $world.Failure[$step] = 'deadline'
            Install-ObservedWorld -World $world
            $read = Get-ObservedTwin -Context (New-TestContext)
            $read.State | Should -BeExactly 'unavailable'
            $read.Reason | Should -BeExactly 'timeout'
            $read.Detail | Should -BeExactly 'deadline'
        }
    }

    It 'answers unavailable(engine-error) with the detail paged for a next link in the <Step> answer, and does not follow it' -ForEach $script:PagedList {
        $world = New-ObservedWorld -AsHashtable
        $world.Answer[$Step]['nextLink'] = 'https://management.azure.com/next?page=2'
        Install-ObservedWorld -World $world
        $read = Get-ObservedTwin -Context (New-TestContext)
        $read.State | Should -BeExactly 'unavailable'
        $read.Reason | Should -BeExactly 'engine-error'
        $read.Detail | Should -BeExactly 'paged'
        @($world.Calls | Where-Object { $_ -match 'next' }).Count | Should -Be 0
    }

    It 'treats an empty next link as no next link' {
        $world = New-ObservedWorld -AsHashtable -Mutate { param($a) $a.virtualNetworks['nextLink'] = '' }
        Install-ObservedWorld -World $world
        (Get-ObservedTwin -Context (New-TestContext)).State | Should -BeExactly 'complete'
    }

    It 'answers engine-error with the detail read-empty for an empty answer and read-shape for a value that is not a list' {
        $world = New-ObservedWorld -AsHashtable
        $world.Answer['routeTables'] = $null
        Install-ObservedWorld -World $world
        $read = Get-ObservedTwin -Context (New-TestContext)
        $read.Reason | Should -BeExactly 'engine-error'
        $read.Detail | Should -BeExactly 'read-empty'
        $world = New-ObservedWorld -AsHashtable
        $world.Answer['networkInterfaces'] = @{ value = @{ not = 'a list' } }
        Install-ObservedWorld -World $world
        $read = Get-ObservedTwin -Context (New-TestContext)
        $read.Reason | Should -BeExactly 'engine-error'
        $read.Detail | Should -BeExactly 'read-shape'
    }

    It 'does not hide a failure that is not the typed failure of the REST door: it reaches the caller' {
        $world = New-ObservedWorld
        $world.Failure['resources'] = 'plain'
        Install-ObservedWorld -World $world
        { Get-ObservedTwin -Context (New-TestContext) } | Should -Throw -ExceptionType ([System.InvalidOperationException])
    }

    It 'reads a twin with no resource and no network as an empty observed twin that passes every rule' {
        $world = New-ObservedWorld -AsHashtable -Mutate { param($a) foreach ($key in @('resources', 'virtualNetworks', 'networkInterfaces', 'routeTables', 'privateEndpoints')) { $a[$key].value = @() } }
        Install-ObservedWorld -World $world
        $read = Get-ObservedTwin -Context (New-TestContext)
        $read.State | Should -BeExactly 'complete'
        @($read.Observed.Networks).Count | Should -Be 0
        (Test-TwinIsolation -Observed $read.Observed).Compliant | Should -BeTrue
    }

    It 'reads the one private endpoint whose every target lies in the twin group as inside' {
        $world = New-ObservedWorld -AsHashtable -Mutate { param($a) $a.privateEndpoints.value = @(@{ name = 'pe-1'; properties = @{ privateLinkServiceConnections = @(@{ properties = @{ privateLinkServiceId = '/SUBSCRIPTIONS/<subscription-id>/RESOURCEGROUPS/RG-TWIN-1/providers/Microsoft.Storage/storageAccounts/st1' } }) } }) }
        Install-ObservedWorld -World $world
        $read = Get-ObservedTwin -Context (New-TestContext)
        $read.Observed.PrivateEndpoints[0].TargetInGroup | Should -BeTrue
        (Test-TwinIsolation -Observed $read.Observed).Compliant | Should -BeTrue
    }
}

Describe 'IsolatedReip.psm1: the constants and the files of the module' {
    It 'holds the api-version of each typed read that the recorded manifest holds for it' {
        if ($null -eq $script:Outcome) {
            Set-ItResult -Skipped -Because 'the recorded manifest of the live read is not part of this repository'
            return
        }
        $versions = & $script:Module { @{ virtualNetworks = $script:VirtualNetworkApiVersion; networkInterfaces = $script:NetworkInterfaceApiVersion; routeTables = $script:RouteTableApiVersion; privateEndpoints = $script:PrivateEndpointApiVersion } }
        foreach ($name in @('virtualNetworks', 'networkInterfaces', 'routeTables', 'privateEndpoints')) {
            $versions[$name] | Should -BeExactly $script:Outcome.readApiVersions.$name -Because "the constant of $name equals readApiVersions of the manifest"
            $script:Outcome.readApiVersions.$name | Should -Match '\A[0-9]{4}-[0-9]{2}-[0-9]{2}\z'
        }
    }

    It 'holds the api-version of the generic list of the resources of a group as a named constant of its own (unverified: the recorded manifest has none)' {
        if ($null -eq $script:Outcome) {
            Set-ItResult -Skipped -Because 'the recorded manifest of the live read is not part of this repository'
            return
        }
        (& $script:Module { $script:ResourceGroupApiVersion }) | Should -BeExactly '2021-04-01'
        $script:Outcome.readApiVersions.PSObject.Properties.Name | Should -Not -Contain 'resourceGroups'
    }

    It 'knows every next-hop word of the recorded manifest, and the seventh word of the documented vocabulary' {
        if ($null -eq $script:Outcome) {
            Set-ItResult -Skipped -Because 'the recorded manifest of the live read is not part of this repository'
            return
        }
        $vocabulary = & $script:Module { $script:NextHopVocabulary }
        foreach ($word in @($script:Outcome.nextHopTypes)) { $vocabulary | Should -Contain $word }
        $vocabulary | Should -Contain 'VirtualNetworkServiceEndpoint'
        @($vocabulary).Count | Should -Be 7
        (& $script:Module { $script:KeptNextHop }) -join ',' | Should -BeExactly 'None,VnetLocal,VirtualAppliance'
    }

    It 'exports exactly the five functions of the module and nothing else' {
        (@($script:Module.ExportedFunctions.Keys | Sort-Object) -join ',') | Should -BeExactly 'ConvertTo-IsolationView,Get-IsolatedNetworkPlan,Get-IsolationRules,Get-ObservedTwin,Test-TwinIsolation'
        @($script:Module.ExportedVariables.Keys).Count | Should -Be 0
    }

    It 'starts no process, calls no REST method of its own and holds no Resource Graph call; its one read is Invoke-ScanAzRest, once, with no method' {
        $tree = ConvertTo-ScanTree -Text ([System.IO.File]::ReadAllText($script:ModulePath))
        @(Find-ForbiddenLibraryCall -Tree $tree).Count | Should -Be 0
        $reads = @(Find-CommandCall -Tree $tree -NamePattern '^Invoke-ScanAzRest$')
        $reads.Count | Should -Be 1
        $reads[0].Parameter | Should -Not -Contain 'Method'
        $reads[0].Parameter | Should -Not -Contain 'Body'
    }

    It 'the scan for a forbidden call finds the planted calls and nothing in clean text' {
        $planted = ConvertTo-ScanTree -Text "function A { & az bicep build }`nfunction B { Invoke-RestMethod -Uri x }`nfunction C { Start-Process pwsh }`nfunction D { Invoke-ScanAzGraph -Query x }"
        @(Find-ForbiddenLibraryCall -Tree $planted).Count | Should -Be 4
        @(Find-ForbiddenLibraryCall -Tree (ConvertTo-ScanTree -Text 'function Get-Plan { param($Name) "rg-$Name" }')).Count | Should -Be 0
    }

    It 'holds no GUID literal (the legacy gate of the pipeline) and only ASCII' {
        $text = [System.IO.File]::ReadAllText($script:ModulePath)
        $text | Should -Not -Match '[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}'
        $text | Should -Not -Match '[^\x00-\x7F]'
    }

    It 'the observed fixture is a documentation fixture with no GUID, no host and nothing that the leak check finds' {
        $text = [System.IO.File]::ReadAllText($script:ObservedPath)
        (ConvertFrom-Json -InputObject $text).source | Should -BeExactly 'documentation'
        $text | Should -Not -Match '[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}'
        @(Get-PlanFixtureLeak -Text $text).Count | Should -Be 0
        @(Get-PlanFixtureLeak -Text ($text + '"x": "203.0.114.9"')).Count | Should -BeGreaterThan 0
        $text.EndsWith("`n", [System.StringComparison]::Ordinal) | Should -BeTrue
    }
}

BeforeDiscovery {
    $script:EntryOptionRefusal = @(
        @{ Name = 'an option that does not exist'; Option = @{ other = 1 }; Words = 'does not have' }
        @{ Name = 'an option that does not exist beside phase'; Option = @{ phase = 'plan'; other = 1 }; Words = 'does not have' }
        @{ Name = 'the option in another letter case'; Option = @{ Phase = 'plan' }; Words = 'does not have' }
        @{ Name = 'a phase that does not exist'; Option = @{ phase = 'live' }; Words = 'plan or observed' }
        @{ Name = 'phase in capitals'; Option = @{ phase = 'Plan' }; Words = 'plan or observed' }
        @{ Name = 'phase with a trailing space'; Option = @{ phase = 'plan ' }; Words = 'plan or observed' }
        @{ Name = 'phase with a trailing line feed'; Option = @{ phase = "observed`n" }; Words = 'plan or observed' }
        @{ Name = 'phase with a zero-width space'; Option = @{ phase = ('plan' + [char]0x200B) }; Words = 'plan or observed' }
        @{ Name = 'phase as a number'; Option = @{ phase = 5 }; Words = 'plan or observed' }
        @{ Name = 'phase as a list'; Option = @{ phase = @('plan') }; Words = 'plan or observed' }
        @{ Name = 'phase as null'; Option = @{ phase = $null }; Words = 'plan or observed' }
        @{ Name = 'an empty phase'; Option = @{ phase = '' }; Words = 'plan or observed' }
    )
    $script:EntryOptionAccepted = @(
        @{ Name = 'no option'; Option = @{} }
        @{ Name = 'the phase plan'; Option = @{ phase = 'plan' } }
        @{ Name = 'the phase observed'; Option = @{ phase = 'observed' } }
    )
    $script:EntryPlanProblem = @(
        @{ Name = 'a file that is not JSON'; Text = 'this is not json' }
        @{ Name = 'an empty file'; Text = '' }
        @{ Name = 'a JSON array'; Text = '[]' }
        @{ Name = 'a JSON string'; Text = '"plan"' }
        @{ Name = 'a JSON number'; Text = '5' }
        @{ Name = 'JSON null'; Text = 'null' }
        @{ Name = 'an empty object'; Text = '{}' }
        @{ Name = 'a network that is text'; Text = '{"network":"x"}' }
        @{ Name = 'a network that is a list'; Text = '{"network":[]}' }
        @{ Name = 'a network without vnets'; Text = '{"network":{}}' }
    )
    $script:EntryPlanViolation = @(
        @{ Name = 'a route to the Internet'; Rule = 'route-next-hop'; Ref = 'rt-1/route-1'; Mutate = { param($p) $p['network']['routeTables'][0]['routes'][0]['nextHopType'] = 'Internet' } }
        @{ Name = 'a route to a virtual network gateway'; Rule = 'route-next-hop'; Ref = 'rt-1/route-1'; Mutate = { param($p) $p['network']['routeTables'][0]['routes'][0]['nextHopType'] = 'VirtualNetworkGateway' } }
        @{ Name = 'an appliance route outside the twin address space'; Rule = 'route-next-hop'; Ref = 'rt-1/route-6'; Mutate = { param($p) $p['network']['routeTables'][0]['routes'][5]['nextHopIp'] = '198.51.100.4' } }
        @{ Name = 'an appliance route with no address'; Rule = 'route-next-hop'; Ref = 'rt-1/route-6'; Mutate = { param($p) $p['network']['routeTables'][0]['routes'][5]['nextHopIp'] = $null } }
        @{ Name = 'a subnet with default outbound access on'; Rule = 'default-outbound-access'; Ref = 'vnet-1/subnet-1'; Mutate = { param($p) $p['network']['vnets'][0]['subnets'][0]['defaultOutboundAccess'] = $true } }
        @{ Name = 'a subnet without default outbound access'; Rule = 'default-outbound-access'; Ref = 'vnet-1/subnet-2'; Mutate = { param($p) $p['network']['vnets'][0]['subnets'][1].Remove('defaultOutboundAccess') } }
    )
    $script:EntryBadContext = @(
        @{ Name = 'no subscription'; Override = @{ SubscriptionId = '' }; PreflightOk = $false }
        @{ Name = 'a subscription that is not a GUID'; Override = @{ SubscriptionId = 'not-a-guid' }; PreflightOk = $true }
        @{ Name = 'a subscription in capitals'; Override = @{ SubscriptionId = '00000000-0000-0000-0000-00000000000A' }; PreflightOk = $true }
        @{ Name = 'no twin group'; Override = @{ TwinRg = '' }; PreflightOk = $false }
        @{ Name = 'a twin group with a trailing period'; Override = @{ TwinRg = 'rg-twin.' }; PreflightOk = $true }
        @{ Name = 'a twin group with a slash'; Override = @{ TwinRg = 'rg-twin/1' }; PreflightOk = $true }
        @{ Name = 'a twin group of 91 characters'; Override = @{ TwinRg = ('a' * 91) }; PreflightOk = $true }
    )
}

Describe 'isolated-reip.ps1: the stage module judges the plan or the deployed twin by the one rule table' {
    BeforeAll {
        $script:ReipEntry = Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'stage-modules' 'deploy' 'isolated-reip.ps1'
        $script:ReipDescriptorPath = Join-Path $script:RepoRoot 'src' 'manifests' 'catalog' 'stage-modules' 'deploy' 'isolated-reip.json'
        $script:MixedPlanPath = Join-Path $script:RepoRoot 'tests' 'twin-fidelity' 'fixtures' 'plan' 'mixed.json'
        $script:RuleId = @(Get-IsolationRules | ForEach-Object { $_.Id })
        Import-Module (Join-Path $script:Lib 'ScanJson.psm1')
        Import-Module (Join-Path $script:Lib 'StageModule.Common.psm1')

        # A fresh artifacts folder in the test drive. The plan of the builder is in it, unless -NoPlan or the text of -PlanText.
        function New-EntryRoot {
            [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'A helper of a test.')]
            param([switch]$NoPlan, [AllowEmptyString()][string]$PlanText)
            $root = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
            $folder = Join-Path $root 'stage-modules' 'deploy'
            [void][System.IO.Directory]::CreateDirectory($folder)
            if (-not $NoPlan) {
                $content = $(if ($PSBoundParameters.ContainsKey('PlanText')) { $PlanText } else { [System.IO.File]::ReadAllText($script:MixedPlanPath) })
                [System.IO.File]::WriteAllText((Join-Path $folder 'twin-builder.plan.json'), $content, [System.Text.UTF8Encoding]::new($false))
            }
            $root
        }

        function New-EntryContext {
            [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'A helper of a test.')]
            param([string]$Artifacts = '', [hashtable]$Override = @{})
            $context = [ordered]@{ SubscriptionId = $script:Sub; TwinRg = $script:Group; ArtifactsDir = $Artifacts; DeadlineUtc = [datetime]::UtcNow.AddMinutes(10) }
            foreach ($key in $Override.Keys) { $context[$key] = $Override[$key] }
            [pscustomobject]$context
        }

        function Invoke-ReipEntry {
            param([Parameter(Mandatory)]$Context, [hashtable]$Option = @{}, [switch]$Preflight)
            if ($Preflight) { return , @(& $script:ReipEntry -Context $Context -Options $Option -Preflight) }
            & $script:ReipEntry -Context $Context -Options $Option
        }

        function Get-PlanTable {
            ConvertFrom-Json -InputObject ([System.IO.File]::ReadAllText($script:MixedPlanPath)) -AsHashtable -Depth 30
        }

        function Get-TreeSnapshot {
            param([Parameter(Mandatory)][string]$Root)
            (@(Get-ChildItem -LiteralPath $Root -Recurse -File | Sort-Object FullName | ForEach-Object { '{0}|{1}|{2}' -f $_.FullName, $_.Length, $_.LastWriteTimeUtc.Ticks })) -join "`n"
        }

        # Whether the options pass the option schema of the descriptor: the verdict of Test-Json, which is a boolean.
        function Test-DescriptorOption {
            param([Parameter(Mandatory)][hashtable]$Option)
            $descriptor = ConvertFrom-Json -InputObject ([System.IO.File]::ReadAllText($script:ReipDescriptorPath)) -Depth 30
            $schema = ConvertTo-Json -InputObject $descriptor.options.schema -Depth 30
            [bool](ConvertTo-Json -InputObject $Option -Depth 10 | Test-Json -Schema $schema -ErrorAction SilentlyContinue)
        }
    }

    It 'answers -Preflight with the one row customer-config, ok, when the input of the phase is there: <Name>' -ForEach $script:EntryOptionAccepted {
        $row = Invoke-ReipEntry -Context (New-EntryContext -Artifacts (New-EntryRoot)) -Option $Option -Preflight
        $row | Should -HaveCount 1
        (@($row[0].PSObject.Properties.Name) -join ',') | Should -BeExactly 'id,ok,kind,message'
        $row[0].id | Should -BeExactly 'customer-config'
        $row[0].ok | Should -BeTrue
        $row[0].kind | Should -BeExactly 'customer-config'
        Test-DescriptorOption -Option $Option | Should -BeTrue
    }

    It 'refuses an option that is not valid, in the pre-flight, in the run and in the schema of the descriptor alike: <Name>' -ForEach $script:EntryOptionRefusal {
        $context = New-EntryContext -Artifacts (New-EntryRoot)
        $row = Invoke-ReipEntry -Context $context -Option $Option -Preflight
        $row | Should -HaveCount 1
        (@($row[0].PSObject.Properties.Name) -join ',') | Should -BeExactly 'id,ok,kind,message,remediation'
        $row[0].id | Should -BeExactly 'customer-config'
        $row[0].ok | Should -BeFalse
        $row[0].message | Should -Match $Words
        $row[0].remediation.Length | Should -BeGreaterThan 0
        $result = Invoke-ReipEntry -Context $context -Option $Option
        $result.coverage.state | Should -BeExactly 'unavailable'
        $result.coverage.reason | Should -BeExactly 'customer-config'
        @($result.findings) | Should -HaveCount 0
        Test-DescriptorOption -Option $Option | Should -BeFalse
    }

    It 'finds nothing in the plan that the twin builder wrote, with the coverage complete over the nine rules, and reads nothing in Azure' {
        Mock Invoke-ScanAzRest -ModuleName IsolatedReip -MockWith { throw 'the phase plan reads nothing' }
        $result = Invoke-ReipEntry -Context (New-EntryContext -Artifacts (New-EntryRoot)) -Option @{ phase = 'plan' }
        (Test-StageModuleResult -Result $result).Valid | Should -BeTrue
        $result.stage | Should -BeExactly 'deploy'
        $result.module.id | Should -BeExactly 'isolated-reip'
        $result.module.class | Should -BeExactly 'twin-builder'
        $result.module.maturity | Should -BeExactly 'ga'
        (@($result.module.sources) -join ',') | Should -BeExactly 'twin-plan'
        $result.coverage.state | Should -BeExactly 'complete'
        $result.coverage.scope.unit | Should -BeExactly 'rule'
        $result.coverage.scope.total | Should -Be $script:RuleId.Count
        $result.coverage.scope.inspected | Should -Be $script:RuleId.Count
        $script:RuleId.Count | Should -Be 9
        @($result.findings) | Should -HaveCount 0
        $result.PSObject.Properties.Name | Should -Not -Contain 'evidence'
        Should -Invoke Invoke-ScanAzRest -ModuleName IsolatedReip -Times 0 -Exactly
    }

    It 'takes the phase plan when the option is not given' {
        $row = Invoke-ReipEntry -Context (New-EntryContext -Artifacts (New-EntryRoot -NoPlan)) -Option @{} -Preflight
        $row[0].message | Should -Match 'plan was not found'
    }

    It 'finds the violated rule in a plan that was changed, as one critical finding of the category configuration: <Name>' -ForEach $script:EntryPlanViolation {
        $table = Get-PlanTable
        & $Mutate $table
        $root = New-EntryRoot -PlanText (ConvertTo-Json -InputObject $table -Depth 30)
        $result = Invoke-ReipEntry -Context (New-EntryContext -Artifacts $root) -Option @{ phase = 'plan' }
        $result.coverage.state | Should -BeExactly 'complete'
        @($result.findings) | Should -HaveCount 1
        $finding = @($result.findings)[0]
        $expected = @(Get-IsolationRules | Where-Object { $_.Id -ceq $Rule })[0]
        $finding.id | Should -BeExactly "isolation-$Rule"
        $finding.severity | Should -BeExactly 'critical'
        $finding.category | Should -BeExactly 'configuration'
        $finding.title | Should -BeExactly $expected.Title
        $finding.remediation | Should -BeExactly $expected.Remediation
        $finding.resourceRef | Should -BeExactly $Ref
        $finding.evidenceRef | Should -BeExactly 'stage-modules/deploy/twin-builder.plan.json'
        $finding.PSObject.Properties.Name | Should -Not -Contain 'confidence'
    }

    It 'gives one finding for each violated rule in a plan, in the order of the rule table' {
        $table = Get-PlanTable
        $table['network']['routeTables'][0]['routes'][0]['nextHopType'] = 'Internet'
        $table['network']['vnets'][0]['subnets'][0]['defaultOutboundAccess'] = $true
        $result = Invoke-ReipEntry -Context (New-EntryContext -Artifacts (New-EntryRoot -PlanText (ConvertTo-Json -InputObject $table -Depth 30))) -Option @{ phase = 'plan' }
        (@($result.findings | ForEach-Object { $_.id }) -join ',') | Should -BeExactly 'isolation-route-next-hop,isolation-default-outbound-access'
    }

    It 'shows the first 20 refs of a rule and counts the rest: <Count> refs' -ForEach @(
        @{ Count = 20; Suffix = '' }
        @{ Count = 21; Suffix = ' and 1 more' }
        @{ Count = 25; Suffix = ' and 5 more' }
    ) {
        $table = Get-PlanTable
        $routes = [System.Collections.Generic.List[object]]::new()
        $routes.AddRange([object[]]$table['network']['routeTables'][0]['routes'])
        foreach ($index in 1..$Count) { $routes.Add(@{ name = ('extra-{0:00}' -f $index); prefix = '192.0.2.0/24'; nextHopType = 'Internet'; nextHopIp = $null }) }
        $table['network']['routeTables'][0]['routes'] = $routes.ToArray()
        $result = Invoke-ReipEntry -Context (New-EntryContext -Artifacts (New-EntryRoot -PlanText (ConvertTo-Json -InputObject $table -Depth 30))) -Option @{ phase = 'plan' }
        @($result.findings) | Should -HaveCount 1
        $shown = (@(1..20 | ForEach-Object { 'rt-1/extra-{0:00}' -f $_ }) -join ', ') + $Suffix
        @($result.findings)[0].resourceRef | Should -BeExactly $shown
    }

    It 'is unavailable(customer-config) with no finding, and says so in the pre-flight, when the file of the plan is not a plan: <Name>' -ForEach $script:EntryPlanProblem {
        $context = New-EntryContext -Artifacts (New-EntryRoot -PlanText $Text)
        $result = Invoke-ReipEntry -Context $context -Option @{ phase = 'plan' }
        $result.coverage.state | Should -BeExactly 'unavailable'
        $result.coverage.reason | Should -BeExactly 'customer-config'
        @($result.findings) | Should -HaveCount 0
        $row = Invoke-ReipEntry -Context $context -Option @{ phase = 'plan' } -Preflight
        $row | Should -HaveCount 1
        $row[0].ok | Should -BeFalse
        $row[0].message | Should -Match 'not a plan'
    }

    It 'is unavailable(customer-config) when there is no plan: <Name>' -ForEach @(
        @{ Name = 'the folder has none'; Artifacts = 'empty-root' }
        @{ Name = 'the run has no artifacts folder'; Artifacts = 'none' }
        @{ Name = 'the folder is not there'; Artifacts = 'missing' }
    ) {
        $path = switch ($Artifacts) { 'empty-root' { New-EntryRoot -NoPlan } 'none' { '' } default { Join-Path $TestDrive 'no-such-folder' } }
        $context = New-EntryContext -Artifacts $path
        $result = Invoke-ReipEntry -Context $context -Option @{ phase = 'plan' }
        $result.coverage.state | Should -BeExactly 'unavailable'
        $result.coverage.reason | Should -BeExactly 'customer-config'
        $row = Invoke-ReipEntry -Context $context -Option @{ phase = 'plan' } -Preflight
        $row[0].ok | Should -BeFalse
        $row[0].message | Should -Match 'plan was not found'
    }

    It 'reads the deployed twin through the six reads and finds nothing in the clean twin' {
        $world = New-ObservedWorld
        Install-ObservedWorld -World $world
        $result = Invoke-ReipEntry -Context (New-EntryContext -Artifacts $TestDrive) -Option @{ phase = 'observed' }
        (Test-StageModuleResult -Result $result).Valid | Should -BeTrue
        $result.coverage.state | Should -BeExactly 'complete'
        $result.coverage.scope.total | Should -Be 9
        @($result.findings) | Should -HaveCount 0
        $world.Calls.Count | Should -Be 6
        (@($result.module.sources) -join ',') | Should -BeExactly 'azure-resource-manager'
    }

    It 'finds the rule of the observed twin that is broken, with the refs and no evidence file: <Name>' -ForEach $script:ObservedCase {
        $world = New-ObservedWorld -Mutate $Mutate -AsHashtable
        Install-ObservedWorld -World $world
        $result = Invoke-ReipEntry -Context (New-EntryContext -Artifacts $TestDrive) -Option @{ phase = 'observed' }
        $result.coverage.state | Should -BeExactly 'complete'
        @($result.findings) | Should -HaveCount 1
        $finding = @($result.findings)[0]
        $finding.id | Should -BeExactly "isolation-$Rule"
        $finding.severity | Should -BeExactly 'critical'
        $finding.category | Should -BeExactly 'configuration'
        $finding.resourceRef.Length | Should -BeGreaterThan 0
        $finding.PSObject.Properties.Name | Should -Not -Contain 'evidenceRef'
    }

    It 'gives one finding for each of the nine rules when the twin breaks them all, in the order of the rule table' -ForEach @(@{ Cases = $script:ObservedCase }) {
        $picked = @('a peering', 'a public IP address resource', 'a virtual network gateway', 'an Azure Firewall', 'a bastion host', 'a NAT gateway', 'a private endpoint whose target lies in another group', 'a route to the Internet', 'a subnet with default outbound access on')
        $mutators = @($picked | ForEach-Object { $wanted = $_; @($Cases | Where-Object { $_.Name -ceq $wanted })[0].Mutate })
        $mutators | Should -HaveCount 9
        $mutate = { param($a) foreach ($each in $mutators) { & $each $a } }.GetNewClosure()
        $world = New-ObservedWorld -Mutate $mutate -AsHashtable
        Install-ObservedWorld -World $world
        $result = Invoke-ReipEntry -Context (New-EntryContext -Artifacts $TestDrive) -Option @{ phase = 'observed' }
        (@($result.findings | ForEach-Object { $_.id }) -join ',') | Should -BeExactly (@($script:RuleId | ForEach-Object { "isolation-$_" }) -join ',')
    }

    It 'answers unavailable(<Reason>) with no finding when the read fails: <Name>' -ForEach $script:ReadFailure {
        $world = New-ObservedWorld
        $world.Failure[$Step] = $Status
        Install-ObservedWorld -World $world
        $result = Invoke-ReipEntry -Context (New-EntryContext -Artifacts $TestDrive) -Option @{ phase = 'observed' }
        $result.coverage.state | Should -BeExactly 'unavailable'
        $result.coverage.reason | Should -BeExactly $Reason
        @($result.findings) | Should -HaveCount 0
    }

    It 'answers unavailable(timeout) when the deadline passes during a read, and unavailable(engine-error) for a page that it does not follow' {
        $world = New-ObservedWorld
        $world.Failure['routeTables'] = 'deadline'
        Install-ObservedWorld -World $world
        (Invoke-ReipEntry -Context (New-EntryContext -Artifacts $TestDrive) -Option @{ phase = 'observed' }).coverage.reason | Should -BeExactly 'timeout'
        $paged = New-ObservedWorld -AsHashtable
        $paged.Answer['virtualNetworks']['nextLink'] = 'https://management.azure.com/next?page=2'
        Install-ObservedWorld -World $paged
        $result = Invoke-ReipEntry -Context (New-EntryContext -Artifacts $TestDrive) -Option @{ phase = 'observed' }
        $result.coverage.state | Should -BeExactly 'unavailable'
        $result.coverage.reason | Should -BeExactly 'engine-error'
    }

    It 'lets a failure that is not the typed failure of the REST door reach the orchestrator' {
        $world = New-ObservedWorld
        $world.Failure['resources'] = 'plain'
        Install-ObservedWorld -World $world
        { Invoke-ReipEntry -Context (New-EntryContext -Artifacts $TestDrive) -Option @{ phase = 'observed' } } | Should -Throw -ExceptionType ([System.InvalidOperationException])
    }

    It 'is unavailable(customer-config) before any read when the run has no valid subscription or twin group: <Name>' -ForEach $script:EntryBadContext {
        $world = New-ObservedWorld
        Install-ObservedWorld -World $world
        $context = New-EntryContext -Artifacts $TestDrive -Override $Override
        $result = Invoke-ReipEntry -Context $context -Option @{ phase = 'observed' }
        $result.coverage.state | Should -BeExactly 'unavailable'
        $result.coverage.reason | Should -BeExactly 'customer-config'
        $world.Calls.Count | Should -Be 0
        $row = Invoke-ReipEntry -Context $context -Option @{ phase = 'observed' } -Preflight
        $row | Should -HaveCount 1
        $row[0].ok | Should -Be $PreflightOk
    }

    It 'writes nothing: the artifacts folder is the same after a run of each phase and of each pre-flight' {
        $root = New-EntryRoot
        $before = Get-TreeSnapshot -Root $root
        $world = New-ObservedWorld
        Install-ObservedWorld -World $world
        foreach ($phase in @('plan', 'observed')) {
            $context = New-EntryContext -Artifacts $root
            [void](Invoke-ReipEntry -Context $context -Option @{ phase = $phase })
            [void](Invoke-ReipEntry -Context $context -Option @{ phase = $phase } -Preflight)
        }
        Get-TreeSnapshot -Root $root | Should -BeExactly $before
    }

    It 'answers the pre-flight without any read in Azure, in either phase' {
        $world = New-ObservedWorld
        Install-ObservedWorld -World $world
        foreach ($phase in @('plan', 'observed')) { [void](Invoke-ReipEntry -Context (New-EntryContext -Artifacts (New-EntryRoot)) -Option @{ phase = $phase } -Preflight) }
        $world.Calls.Count | Should -Be 0
    }

    It 'answers the pre-flight with the row engine-error, and does not throw, for a failure that it did not expect; the run lets that failure through' {
        $root = New-EntryRoot
        $stream = [System.IO.File]::Open((Join-Path $root 'stage-modules' 'deploy' 'twin-builder.plan.json'), [System.IO.FileMode]::Open, [System.IO.FileAccess]::ReadWrite, [System.IO.FileShare]::None)
        try {
            $context = New-EntryContext -Artifacts $root
            $row = Invoke-ReipEntry -Context $context -Option @{ phase = 'plan' } -Preflight
            $row | Should -HaveCount 1
            $row[0].id | Should -BeExactly 'engine-error'
            $row[0].ok | Should -BeFalse
            $row[0].kind | Should -BeExactly 'tool'
            $row[0].message | Should -BeExactly 'IOException'
            { Invoke-ReipEntry -Context $context -Option @{ phase = 'plan' } } | Should -Throw -ExceptionType ([System.Management.Automation.MethodInvocationException])
        }
        finally { $stream.Dispose() }
    }

    It 'agrees with its descriptor: the option, its default, the prerequisite, the reasons, the role and the script' {
        $descriptor = ConvertFrom-Json -InputObject ([System.IO.File]::ReadAllText($script:ReipDescriptorPath)) -Depth 30
        $descriptor.id | Should -BeExactly 'isolated-reip'
        $descriptor.stage | Should -BeExactly 'deploy'
        $descriptor.class | Should -BeExactly 'twin-builder'
        $descriptor.implementation.script | Should -BeExactly 'isolated-reip.ps1'
        (Split-Path -Leaf $script:ReipEntry) | Should -BeExactly $descriptor.implementation.script
        (@($descriptor.options.schema.properties.phase.enum) -join ',') | Should -BeExactly 'plan,observed'
        $descriptor.options.defaults.phase | Should -BeExactly 'plan'
        (@($descriptor.options.schema.properties.PSObject.Properties.Name) -join ',') | Should -BeExactly 'phase'
        $descriptor.options.schema.additionalProperties | Should -BeFalse
        (@($descriptor.prerequisites | ForEach-Object { $_.id }) -join ',') | Should -BeExactly 'customer-config'
        (@($descriptor.reasons) -join ',') | Should -BeExactly 'topology-unsupported,twin-not-provisioned'
        @($descriptor.identityRoles) | Should -HaveCount 1
        $descriptor.identityRoles[0].kind | Should -BeExactly 'builtin'
        $descriptor.identityRoles[0].name | Should -BeExactly 'Reader'
        $descriptor.identityRoles[0].scope | Should -BeExactly 'twin-rg'
        $descriptor.maturity | Should -BeExactly 'ga'
        $descriptor.defaults.byCellType.PSObject.Properties.Value | ForEach-Object { $_.enabled | Should -BeFalse }
    }

    It 'starts no process, makes no REST call and no Resource Graph call, and writes nothing to the host, in the entrypoint' {
        $tree = ConvertTo-ScanTree -Text ([System.IO.File]::ReadAllText($script:ReipEntry))
        @(Find-ForbiddenLibraryCall -Tree $tree) | Should -HaveCount 0
        @(Find-CommandCall -Tree $tree -NamePattern '^(?i:Write-Host|Invoke-ScanAzRest)$') | Should -HaveCount 0
    }
}
