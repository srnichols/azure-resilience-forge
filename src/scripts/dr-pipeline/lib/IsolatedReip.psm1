#Requires -Version 7.4

<#
.SYNOPSIS
    The isolated network of the twin: the plan that keeps the address space of the source and nothing that leads out of the twin, the one rule table that checks a plan and an observed twin alike, and
    the read of the deployed twin.

.DESCRIPTION
    Get-IsolatedNetworkPlan turns the networks, security groups, route tables, private endpoints and private DNS zones of a SourceTopology into the network part of a twin plan. It is pure: no read, no
    write, no clock. The twin keeps every address space and every subnet prefix, because it never peers and never has a public address; a restored machine receives a dynamic address from the same subnet, and
    no address of a network interface is read, kept or planned. What it leaves out or changes is returned in the allowance lists, in closed words: Omitted (a platform subnet, a peering, a
    private endpoint, a link of a private DNS zone to a network outside the source group, a security rule that names an application security group, a link of a subnet to a security group or route table that is
    not in the source group) and Substituted (a route whose next hop can lead out of the twin becomes a None route, a custom DNS setting becomes Azure-provided DNS). The route rule is a closed allowlist:
    None and VnetLocal are kept, a VirtualAppliance only when its address lies inside the union of the twin address spaces (IPv4 arithmetic of this module's own), every other word of the seven that
    the documentation lists becomes a None route, and a word outside the seven refuses the plan with unavailable(topology-unsupported) and the detail unknown-next-hop, because nothing
    is converted by guess. An empty list of sources or destinations of a security rule is an application security group and never "any". Every subnet gets defaultOutboundAccess false.

    Get-IsolationRules is the one rule table. ConvertTo-IsolationView turns a plan, or an observed twin (Get-ObservedTwin), into one common view, and Test-TwinIsolation evaluates the table over a view, so the
    check of the plan and the check of the deployed twin cannot drift. Get-ObservedTwin reads the group, its resources and its networks, network interfaces, route tables and private endpoints through
    Invoke-ScanAzRest GET calls (strongly consistent, never Resource Graph) and keeps names, never ids and never an address of a network interface.

    A result of Get-IsolatedNetworkPlan and of Get-ObservedTwin is {State, Reason, Detail, ...} as Get-SourceTopology returns it: Detail is a short token that names no value. The module starts no process, calls
    no Invoke-RestMethod and writes nothing; the only network-shaped call is Invoke-ScanAzRest GET in Get-ObservedTwin. The module is ASCII.
#>

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

# No -Force: another file keeps the module that it holds, and a mock in the scope of this module is kept.
Import-Module (Join-Path $PSScriptRoot 'ScanEngine.Common.psm1')

# ---- constants ----

# The api-versions of the four typed reads (virtual networks, network interfaces, route tables and private endpoints).
$script:VirtualNetworkApiVersion = '2025-09-01'
$script:NetworkInterfaceApiVersion = '2025-09-01'
$script:RouteTableApiVersion = '2025-09-01'
$script:PrivateEndpointApiVersion = '2025-09-01'
# unverified: the generic list of the resources of a group and the read of the group itself. They are not among the four typed reads above; TwinStack.psm1 keeps the same value privately and this
# module imports nothing of it. It has not been measured live yet.
$script:ResourceGroupApiVersion = '2021-04-01'

# The closed vocabulary of the next-hop type: the six values of the REST enumeration RouteNextHopType and the platform-added service-endpoint type, which the frozen fixtures use. Matched ordinally and in the case written here.
$script:NextHopVocabulary = [string[]]@('None', 'VnetLocal', 'VirtualAppliance', 'Internet', 'VirtualNetworkGateway', 'VirtualApplianceEcmp', 'VirtualNetworkServiceEndpoint')
$script:NextHopSet = [System.Collections.Generic.HashSet[string]]::new([string[]]$script:NextHopVocabulary, [System.StringComparer]::Ordinal)
$script:KeptNextHop = [string[]]@('None', 'VnetLocal', 'VirtualAppliance')
$script:KeptNextHopSet = [System.Collections.Generic.HashSet[string]]::new([string[]]$script:KeptNextHop, [System.StringComparer]::Ordinal)

$script:GroupNamePattern = '\A[A-Za-z0-9_().-]{0,89}[A-Za-z0-9_()-]\z'
$script:GuidPattern = '\A[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\z'
$script:Ipv4Pattern = '(?:0|[1-9][0-9]{0,2})(?:\.(?:0|[1-9][0-9]{0,2})){3}'
$script:Invariant = [System.Text.RegularExpressions.RegexOptions]::CultureInvariant
$script:InvariantIgnoreCase = [System.Text.RegularExpressions.RegexOptions]::CultureInvariant -bor [System.Text.RegularExpressions.RegexOptions]::IgnoreCase

# The types of the resources that give the twin a way out or a way in, lower case: what the generic list of a group says. Looked up ordinally, so that an invisible character never matches.
$script:ConnectivityType = [System.Collections.Generic.Dictionary[string, string]]::new([System.StringComparer]::Ordinal)
$script:ConnectivityType['microsoft.network/publicipaddresses'] = 'public-ip'
$script:ConnectivityType['microsoft.network/virtualnetworkgateways'] = 'gateway'
$script:ConnectivityType['microsoft.network/azurefirewalls'] = 'firewall'
$script:ConnectivityType['microsoft.network/bastionhosts'] = 'bastion'
$script:ConnectivityType['microsoft.network/natgateways'] = 'nat-gateway'

# ---- small helpers (private) ----

function Get-ReipMember {
    # A member of a dictionary or of an object by name, as it is stored ($null when it has none). A list stays a list.
    [CmdletBinding()]
    param([AllowNull()][object]$InputObject, [Parameter(Mandatory)][string]$Name)

    if ($null -eq $InputObject -or $InputObject -is [string]) { return $null }
    if ($InputObject -is [System.Collections.IDictionary]) {
        foreach ($key in $InputObject.Keys) { if ([string]::Equals([string]$key, $Name, [System.StringComparison]::Ordinal)) { return , $InputObject[$key] } }
        return $null
    }
    $property = $InputObject.PSObject.Properties[$Name]
    if ($null -eq $property) { return $null }
    , $property.Value
}

function Get-ReipItem {
    # The items of a list member as an array: an absent member is an empty array, a single value is a list of one. Read by plain assignment.
    [CmdletBinding()]
    param([AllowNull()][object]$InputObject, [Parameter(Mandatory)][string]$Name)

    $value = Get-ReipMember -InputObject $InputObject -Name $Name
    if ($null -eq $value) { return , @() }
    if ($value -is [string]) { return , @($value) }
    if ($value -is [System.Collections.IEnumerable] -and $value -isnot [System.Collections.IDictionary]) { return , @($value) }
    , @($value)
}

function Test-ReipEqual {
    # Two texts are equal when they are the same characters: ordinal, never the culture (-eq and -ceq let an invisible character such as U+200B or U+00AD through).
    [CmdletBinding()]
    [OutputType([bool])]
    param([AllowNull()][object]$Left, [AllowNull()][object]$Right)

    $Left -is [string] -and $Right -is [string] -and [string]::Equals($Left, $Right, [System.StringComparison]::Ordinal)
}

function Get-ReipText {
    # A text member, or $null when it is absent or not a text.
    [CmdletBinding()]
    param([AllowNull()][object]$InputObject, [Parameter(Mandatory)][string]$Name)

    $value = Get-ReipMember -InputObject $InputObject -Name $Name
    if ($value -is [string]) { return $value }
    $null
}

function Get-ReipTextList {
    # The items of a list member as text, ready to be a member of a plan: an array of strings (never nested, never joined). Read by plain assignment.
    [CmdletBinding()]
    param([AllowNull()][object]$InputObject, [Parameter(Mandatory)][string]$Name)

    $list = [System.Collections.Generic.List[string]]::new()
    foreach ($item in (Get-ReipItem -InputObject $InputObject -Name $Name)) { if ($item -is [string]) { $list.Add($item) } }
    , $list.ToArray()
}

function Get-ReipOrdered {
    # The items ordered by one text property: ordinal ignoring case first, then ordinal, so that the order never depends on the culture or on the order of the answer.
    [CmdletBinding()]
    param([AllowNull()][object[]]$Item, [Parameter(Mandatory)][string]$Property)

    $list = [System.Collections.Generic.List[object]]::new()
    foreach ($entry in @($Item)) { if ($null -ne $entry) { $list.Add($entry) } }
    $key = $Property
    $list.Sort([System.Comparison[object]] {
            param($left, $right)
            $leftText = [string](Get-ReipText -InputObject $left -Name $key)
            $rightText = [string](Get-ReipText -InputObject $right -Name $key)
            $order = [string]::CompareOrdinal($leftText.ToUpperInvariant(), $rightText.ToUpperInvariant())
            if ($order -ne 0) { return $order }
            [string]::CompareOrdinal($leftText, $rightText)
        })
    , $list.ToArray()
}

function ConvertTo-Ipv4Number {
    # A dotted-quad IPv4 address as a number, or $null: four decimal octets from 0 to 255, no leading zero, nothing around them (a trailing line feed is refused).
    [CmdletBinding()]
    param([AllowNull()][object]$Text)

    if ($Text -isnot [string]) { return $null }
    $match = [regex]::Match($Text, ('\A({0})\.({0})\.({0})\.({0})\z' -f '0|[1-9][0-9]{0,2}'), $script:Invariant)
    if (-not $match.Success) { return $null }
    $number = 0L
    for ($index = 1; $index -le 4; $index++) {
        $octet = [int]$match.Groups[$index].Value
        if ($octet -gt 255) { return $null }
        $number = ($number -shl 8) -bor $octet
    }
    $number
}

function Test-Ipv4InPrefix {
    # Whether an IPv4 number lies inside one prefix a.b.c.d/n (n from 0 to 32). A prefix that is not IPv4 holds nothing.
    [CmdletBinding()]
    [OutputType([bool])]
    param([Parameter(Mandatory)][long]$Address, [AllowNull()][object]$Prefix)

    if ($Prefix -isnot [string]) { return $false }
    $match = [regex]::Match($Prefix, ('\A({0})/(0|[1-9][0-9]?)\z' -f $script:Ipv4Pattern), $script:Invariant)
    if (-not $match.Success) { return $false }
    $base = ConvertTo-Ipv4Number -Text $match.Groups[1].Value
    $length = [int]$match.Groups[2].Value
    if ($null -eq $base -or $length -gt 32) { return $false }
    $mask = [long]4294967295 -bxor (([long]1 -shl (32 - $length)) - 1)
    ($Address -band $mask) -eq ($base -band $mask)
}

function Test-NextHopInside {
    # Whether a next-hop address lies inside the union of the given prefixes (IPv4 only: an empty address, a non-IPv4 address and a prefix that is not IPv4 are never inside).
    [CmdletBinding()]
    [OutputType([bool])]
    param([AllowNull()][object]$Address, [AllowNull()][AllowEmptyCollection()][string[]]$Prefix)

    $number = ConvertTo-Ipv4Number -Text $Address
    if ($null -eq $number) { return $false }
    foreach ($entry in @($Prefix)) { if (Test-Ipv4InPrefix -Address $number -Prefix $entry) { return $true } }
    $false
}

function Test-ReipNextHopKept {
    # The closed allowlist of the next hop, decided in this one place for the plan and for the rule table: None and VnetLocal are kept, a VirtualAppliance only when its address lies inside the
    # union of the twin address spaces, and every other word leads out of the twin. A type that is not a text is not kept.
    [CmdletBinding()]
    [OutputType([bool])]
    param([AllowNull()][object]$Type, [AllowNull()][object]$Address, [AllowNull()][AllowEmptyCollection()][string[]]$Prefix)

    if ($Type -isnot [string] -or -not $script:KeptNextHopSet.Contains($Type)) { return $false }
    if ([string]::Equals($Type, 'VirtualAppliance', [System.StringComparison]::Ordinal)) { return (Test-NextHopInside -Address $Address -Prefix $Prefix) }
    $true
}

function New-ReipResult {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'It builds an object in memory and changes nothing.')]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][ValidateSet('complete', 'unavailable', IgnoreCase = $false)][string]$State,
        [string]$Reason,
        [string]$Detail,
        [hashtable]$Member = @{}
    )

    $result = [ordered]@{ State = $State; Reason = $(if ($PSBoundParameters.ContainsKey('Reason')) { $Reason } else { $null }); Detail = $(if ($PSBoundParameters.ContainsKey('Detail')) { $Detail } else { $null }) }
    foreach ($name in $Member.Keys) { $result[$name] = $Member[$name] }
    [pscustomobject]$result
}

# ---- the plan of the isolated network ----

function Get-ReipRef {
    # The ref of an allowance: the bare name, or <parent>/<child> when the same child name occurs under two parents of the topology (compared ordinally, ignoring case).
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)][string]$Parent,
        [Parameter(Mandatory)][string]$Child,
        [Parameter(Mandatory)][System.Collections.Generic.Dictionary[string, int]]$Count
    )

    if ($Count.ContainsKey($Child) -and $Count[$Child] -gt 1) { return ('{0}/{1}' -f $Parent, $Child) }
    $Child
}

function Add-ReipChildCount {
    [CmdletBinding()]
    param([Parameter(Mandatory)][System.Collections.Generic.Dictionary[string, int]]$Count, [AllowNull()][string]$Child)

    if ($null -eq $Child) { return }
    if ($Count.ContainsKey($Child)) { $Count[$Child] = $Count[$Child] + 1 } else { $Count[$Child] = 1 }
}

function Get-IsolatedNetworkPlan {
    <#
    .SYNOPSIS
        The network part of a twin plan, built from a SourceTopology: {State, Reason, Detail, Network{vnets, securityGroups, routeTables, privateDnsZones}, Omitted[], Substituted[]}.

    .DESCRIPTION
        Pure. State is complete, or unavailable with Reason topology-unsupported and the Detail unknown-next-hop (a next-hop word outside the seven of the vocabulary) or rule-ports (a security rule with no
        port range, which no real rule has). The shapes and the closed words of the allowances are fixed here: a plan holds names and never ids; every list is ordered by name (ordinal, ignoring
        case, then ordinal) so that the plan does not depend on the order of the topology; a security rule with an empty sources or destinations list is an application security group and is omitted, never
        read as any; a rule with both lists non-empty is copied as read; delegations and service endpoints of a subnet are copied as read; a link of a subnet to a security group or route table that the
        topology does not hold is omitted (subnetLink, external-target); a link of a zone to a network that the topology does not hold is omitted (dnsZoneLink, external-network).
        Omitted and Substituted are ordered by kind (in the order of the closed lists) and then by ref.

    .PARAMETER Topology
        A parsed, valid SourceTopology (Test-SourceTopology). No other check is made here.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([Parameter(Mandatory)][AllowNull()][object]$Topology)

    if ($null -eq $Topology -or $Topology -is [string] -or $Topology -is [System.ValueType] -or $Topology -is [System.Collections.IList]) {
        throw [System.ArgumentException]::new('The topology is not an object.', 'Topology')
    }
    $unavailable = { param([string]$Detail) New-ReipResult -State unavailable -Reason 'topology-unsupported' -Detail $Detail }

    $networks = Get-ReipOrdered -Item (Get-ReipItem -InputObject $Topology -Name 'networks') -Property 'name'
    $groups = Get-ReipOrdered -Item (Get-ReipItem -InputObject $Topology -Name 'securityGroups') -Property 'name'
    $tables = Get-ReipOrdered -Item (Get-ReipItem -InputObject $Topology -Name 'routeTables') -Property 'name'
    $endpoints = Get-ReipOrdered -Item (Get-ReipItem -InputObject $Topology -Name 'privateEndpoints') -Property 'name'
    $zones = Get-ReipOrdered -Item (Get-ReipItem -InputObject $Topology -Name 'privateDnsZones') -Property 'name'

    $comparer = [System.StringComparer]::OrdinalIgnoreCase
    $subnetCount = [System.Collections.Generic.Dictionary[string, int]]::new($comparer)
    $routeCount = [System.Collections.Generic.Dictionary[string, int]]::new($comparer)
    $ruleCount = [System.Collections.Generic.Dictionary[string, int]]::new($comparer)
    $groupByRef = [System.Collections.Generic.Dictionary[string, string]]::new($comparer)
    $tableByRef = [System.Collections.Generic.Dictionary[string, string]]::new($comparer)
    $networkByRef = [System.Collections.Generic.Dictionary[string, string]]::new($comparer)
    $twinPrefix = [System.Collections.Generic.List[string]]::new()

    foreach ($network in $networks) {
        $networkName = Get-ReipText -InputObject $network -Name 'name'
        $networkId = Get-ReipText -InputObject $network -Name 'id'
        if ($null -ne $networkId) { $networkByRef[$networkId] = $networkName }
        foreach ($prefix in (Get-ReipItem -InputObject $network -Name 'addressSpaces')) { if ($prefix -is [string]) { $twinPrefix.Add($prefix) } }
        foreach ($subnet in (Get-ReipItem -InputObject $network -Name 'subnets')) { Add-ReipChildCount -Count $subnetCount -Child (Get-ReipText -InputObject $subnet -Name 'name') }
    }
    foreach ($group in $groups) {
        $groupId = Get-ReipText -InputObject $group -Name 'id'
        if ($null -ne $groupId) { $groupByRef[$groupId] = Get-ReipText -InputObject $group -Name 'name' }
        foreach ($rule in (Get-ReipItem -InputObject $group -Name 'rules')) { Add-ReipChildCount -Count $ruleCount -Child (Get-ReipText -InputObject $rule -Name 'name') }
    }
    foreach ($table in $tables) {
        $tableId = Get-ReipText -InputObject $table -Name 'id'
        if ($null -ne $tableId) { $tableByRef[$tableId] = Get-ReipText -InputObject $table -Name 'name' }
        foreach ($route in (Get-ReipItem -InputObject $table -Name 'routes')) { Add-ReipChildCount -Count $routeCount -Child (Get-ReipText -InputObject $route -Name 'name') }
    }

    $omitted = [System.Collections.Generic.List[object]]::new()
    $substituted = [System.Collections.Generic.List[object]]::new()
    $omit = { param([string]$Kind, [string]$Ref, [string]$Reason) $omitted.Add([pscustomobject][ordered]@{ kind = $Kind; ref = $Ref; reason = $Reason }) }

    # security groups: the rules of the user, a rule that names an application security group left out
    $securityGroup = [System.Collections.Generic.List[object]]::new()
    foreach ($group in $groups) {
        $groupName = Get-ReipText -InputObject $group -Name 'name'
        $rules = [System.Collections.Generic.List[object]]::new()
        foreach ($rule in (Get-ReipOrdered -Item (Get-ReipItem -InputObject $group -Name 'rules') -Property 'name')) {
            $ruleName = Get-ReipText -InputObject $rule -Name 'name'
            $sources = Get-ReipItem -InputObject $rule -Name 'sources'
            $destinations = Get-ReipItem -InputObject $rule -Name 'destinations'
            if ($sources.Count -eq 0 -or $destinations.Count -eq 0) {
                & $omit 'securityRule' (Get-ReipRef -Parent $groupName -Child $ruleName -Count $ruleCount) 'asg-reference'
                continue
            }
            $sourcePorts = Get-ReipItem -InputObject $rule -Name 'sourcePorts'
            $destinationPorts = Get-ReipItem -InputObject $rule -Name 'destinationPorts'
            if ($sourcePorts.Count -eq 0 -or $destinationPorts.Count -eq 0) { return (& $unavailable 'rule-ports') }
            $rules.Add([pscustomobject][ordered]@{
                    name             = $ruleName
                    priority         = Get-ReipMember -InputObject $rule -Name 'priority'
                    direction        = Get-ReipMember -InputObject $rule -Name 'direction'
                    access           = Get-ReipMember -InputObject $rule -Name 'access'
                    protocol         = Get-ReipMember -InputObject $rule -Name 'protocol'
                    sourcePorts      = [string[]]@($sourcePorts)
                    destinationPorts = [string[]]@($destinationPorts)
                    sources          = [string[]]@($sources)
                    destinations     = [string[]]@($destinations)
                })
        }
        $ordered = [System.Collections.Generic.List[object]]::new($rules)
        $ordered.Sort([System.Comparison[object]] {
                param($left, $right)
                $byPriority = ([int]$left.priority).CompareTo([int]$right.priority)
                if ($byPriority -ne 0) { return $byPriority }
                [string]::CompareOrdinal([string]$left.name, [string]$right.name)
            })
        $securityGroup.Add([pscustomobject][ordered]@{ name = $groupName; rules = $ordered.ToArray() })
    }

    # route tables: the closed allowlist of next hops
    $routeTable = [System.Collections.Generic.List[object]]::new()
    foreach ($table in $tables) {
        $tableName = Get-ReipText -InputObject $table -Name 'name'
        $routes = [System.Collections.Generic.List[object]]::new()
        foreach ($route in (Get-ReipOrdered -Item (Get-ReipItem -InputObject $table -Name 'routes') -Property 'name')) {
            $routeName = Get-ReipText -InputObject $route -Name 'name'
            $type = Get-ReipText -InputObject $route -Name 'nextHopType'
            if ($null -eq $type -or -not $script:NextHopSet.Contains($type)) { return (& $unavailable 'unknown-next-hop') }
            $address = Get-ReipText -InputObject $route -Name 'nextHopIp'
            $isAppliance = Test-ReipEqual -Left $type -Right 'VirtualAppliance'
            $kept = Test-ReipNextHopKept -Type $type -Address $address -Prefix $twinPrefix.ToArray()
            if ($kept) {
                $routes.Add([pscustomobject][ordered]@{ name = $routeName; prefix = Get-ReipText -InputObject $route -Name 'prefix'; nextHopType = $type; nextHopIp = $(if ($isAppliance) { $address } else { $null }) })
            }
            else {
                $routes.Add([pscustomobject][ordered]@{ name = $routeName; prefix = Get-ReipText -InputObject $route -Name 'prefix'; nextHopType = 'None'; nextHopIp = $null })
                $substituted.Add([pscustomobject][ordered]@{ kind = 'route'; ref = (Get-ReipRef -Parent $tableName -Child $routeName -Count $routeCount); from = $type; to = 'None'; reason = 'next-hop-not-allowed' })
            }
        }
        $routeTable.Add([pscustomobject][ordered]@{ name = $tableName; routes = $routes.ToArray() })
    }

    # networks: every address space and prefix kept, a platform subnet and a peering left out, a custom DNS setting replaced by Azure-provided DNS
    $vnet = [System.Collections.Generic.List[object]]::new()
    foreach ($network in $networks) {
        $networkName = Get-ReipText -InputObject $network -Name 'name'
        if ([int](Get-ReipMember -InputObject $network -Name 'peeringCount') -gt 0) { & $omit 'peering' $networkName 'peering' }
        if ((Get-ReipItem -InputObject $network -Name 'dnsServers').Count -gt 0) {
            $substituted.Add([pscustomobject][ordered]@{ kind = 'dnsServers'; ref = $networkName; from = 'custom'; to = 'azure-provided'; reason = 'external-dns' })
        }
        $subnet = [System.Collections.Generic.List[object]]::new()
        foreach ($entry in (Get-ReipOrdered -Item (Get-ReipItem -InputObject $network -Name 'subnets') -Property 'name')) {
            $subnetName = Get-ReipText -InputObject $entry -Name 'name'
            $subnetRef = Get-ReipRef -Parent $networkName -Child $subnetName -Count $subnetCount
            $platform = Get-ReipMember -InputObject $entry -Name 'platform'
            if ($platform -is [bool] -and $platform) { & $omit 'subnet' $subnetRef 'platform-subnet'; continue }
            $nsg = $null
            $table = $null
            $external = $false
            $groupRef = Get-ReipText -InputObject $entry -Name 'nsgRef'
            if ($null -ne $groupRef) { if ($groupByRef.ContainsKey($groupRef)) { $nsg = $groupByRef[$groupRef] } else { $external = $true } }
            $tableRef = Get-ReipText -InputObject $entry -Name 'routeTableRef'
            if ($null -ne $tableRef) { if ($tableByRef.ContainsKey($tableRef)) { $table = $tableByRef[$tableRef] } else { $external = $true } }
            if ($external) { & $omit 'subnetLink' $subnetRef 'external-target' }
            $prefixes = Get-ReipTextList -InputObject $entry -Name 'prefixes'
            $delegations = Get-ReipTextList -InputObject $entry -Name 'delegations'
            $endpointsOfSubnet = Get-ReipTextList -InputObject $entry -Name 'serviceEndpoints'
            $subnet.Add([pscustomobject][ordered]@{
                    name                  = $subnetName
                    prefixes              = $prefixes
                    delegations           = $delegations
                    serviceEndpoints      = $endpointsOfSubnet
                    defaultOutboundAccess = $false
                    nsg                   = $nsg
                    routeTable            = $table
                })
        }
        $addressSpaces = Get-ReipTextList -InputObject $network -Name 'addressSpaces'
        $vnet.Add([pscustomobject][ordered]@{ name = $networkName; addressSpaces = $addressSpaces; subnets = $subnet.ToArray() })
    }

    # private endpoints: every one points at a target that the twin does not hold
    foreach ($endpoint in $endpoints) { & $omit 'privateEndpoint' (Get-ReipText -InputObject $endpoint -Name 'name') 'external-target' }

    # private DNS zones: linked to the networks of the twin only
    $zone = [System.Collections.Generic.List[object]]::new()
    foreach ($entry in $zones) {
        $zoneName = Get-ReipText -InputObject $entry -Name 'name'
        $linked = [System.Collections.Generic.List[object]]::new()
        $outside = $false
        foreach ($ref in (Get-ReipItem -InputObject $entry -Name 'linkedNetworkRefs')) {
            if ($ref -is [string] -and $networkByRef.ContainsKey($ref)) { $linked.Add([pscustomobject]@{ name = $networkByRef[$ref] }) } else { $outside = $true }
        }
        if ($outside) { & $omit 'dnsZoneLink' $zoneName 'external-network' }
        $names = @((Get-ReipOrdered -Item $linked.ToArray() -Property 'name') | ForEach-Object { [string]$_.name })
        $zone.Add([pscustomobject][ordered]@{ name = $zoneName; linkedVnets = [string[]]$names })
    }

    $kindOrder = @('subnet', 'peering', 'privateEndpoint', 'dnsZoneLink', 'securityRule', 'subnetLink', 'route', 'dnsServers', 'securityType', 'identity', 'virtualMachine', 'networkInterface', 'disk')
    $byKind = {
        param($left, $right)
        $order = [array]::IndexOf($kindOrder, [string]$left.kind).CompareTo([array]::IndexOf($kindOrder, [string]$right.kind))
        if ($order -ne 0) { return $order }
        $order = [string]::CompareOrdinal(([string]$left.ref).ToUpperInvariant(), ([string]$right.ref).ToUpperInvariant())
        if ($order -ne 0) { return $order }
        [string]::CompareOrdinal([string]$left.ref, [string]$right.ref)
    }
    $omitted.Sort([System.Comparison[object]]$byKind)
    $substituted.Sort([System.Comparison[object]]$byKind)

    New-ReipResult -State complete -Member @{
        Network     = [pscustomobject][ordered]@{
            vnets           = $vnet.ToArray()
            securityGroups  = $securityGroup.ToArray()
            routeTables     = $routeTable.ToArray()
            privateDnsZones = $zone.ToArray()
        }
        Omitted     = $omitted.ToArray()
        Substituted = $substituted.ToArray()
    }
}

# ---- the rule table and the isolation view ----

# One rule is {Id, Title, Remediation, Test}: Test takes the view and returns the refs that violate the rule. The Title names no resource: it is the title of the finding of the module isolated-reip.
$script:IsolationRule = @(
    [pscustomobject]@{
        Id          = 'peering'
        Title       = 'A virtual network of the twin has a peering, so the twin is connected to another network.'
        Remediation = 'Remove the peering from the twin, or build the twin again: the twin never peers.'
        Test        = { param($View) @($View.Peerings) }
    }
    [pscustomobject]@{
        Id          = 'public-ip'
        Title       = 'The twin has a public IP address.'
        Remediation = 'Remove the public IP address, or build the twin again: the twin never has one.'
        Test        = { param($View) @($View.PublicIps) }
    }
    [pscustomobject]@{
        Id          = 'gateway'
        Title       = 'The twin has a virtual network gateway.'
        Remediation = 'Remove the gateway, or build the twin again: the twin never has one.'
        Test        = { param($View) @($View.Gateways) }
    }
    [pscustomobject]@{
        Id          = 'firewall'
        Title       = 'The twin has an Azure Firewall.'
        Remediation = 'Remove the firewall, or build the twin again: the twin never has one.'
        Test        = { param($View) @($View.Firewalls) }
    }
    [pscustomobject]@{
        Id          = 'bastion'
        Title       = 'The twin has an Azure Bastion host.'
        Remediation = 'Remove the bastion host, or build the twin again: the twin never has one.'
        Test        = { param($View) @($View.Bastions) }
    }
    [pscustomobject]@{
        Id          = 'nat-gateway'
        Title       = 'The twin has a NAT gateway.'
        Remediation = 'Remove the NAT gateway, or build the twin again: the twin never has one.'
        Test        = { param($View) @($View.NatGateways) }
    }
    [pscustomobject]@{
        Id          = 'private-endpoint'
        Title       = 'A private endpoint of the twin points at a target outside the twin group.'
        Remediation = 'Remove the private endpoint, or build the twin again: the twin has no private endpoint to a target outside it.'
        Test        = { param($View) @($View.PrivateEndpoints | Where-Object { $_.TargetInGroup -isnot [bool] -or -not $_.TargetInGroup } | ForEach-Object { $_.Ref }) }
    }
    [pscustomobject]@{
        Id          = 'route-next-hop'
        Title       = 'A route of the twin has a next hop that can lead out of the twin.'
        Remediation = 'Replace the route with a None route, or build the twin again: only None, VnetLocal and an appliance inside the twin address space are allowed.'
        Test        = {
            param($View)
            $prefix = [string[]]@($View.AddressSpaces)
            @($View.Routes | Where-Object { -not (Test-ReipNextHopKept -Type $_.NextHopType -Address $_.NextHopIp -Prefix $prefix) } | ForEach-Object { $_.Ref })
        }
    }
    [pscustomobject]@{
        Id          = 'default-outbound-access'
        Title       = 'A subnet of the twin does not turn off default outbound access.'
        Remediation = 'Set defaultOutboundAccess to false on the subnet, or build the twin again: every subnet of the twin is private.'
        Test        = { param($View) @($View.Subnets | Where-Object { $_.DefaultOutboundAccess -isnot [bool] -or $_.DefaultOutboundAccess } | ForEach-Object { $_.Ref }) }
    }
)

function Get-IsolationRules {
    <#
    .SYNOPSIS
        The one rule table of the isolation of the twin, in its fixed order: records {Id, Title, Remediation, Test}.

    .DESCRIPTION
        The closed list of the rule ids is the list of the finding ids of the module isolated-reip (isolation-<Id>). Test is a script block that takes a view (ConvertTo-IsolationView) and returns the refs that
        violate the rule. The plan and the observed twin are both judged by this table.
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseSingularNouns', '', Justification = 'The name is part of the interface of the module.')]
    [CmdletBinding()]
    param()

    $script:IsolationRule
}

function Get-ReipViewPart {
    # An empty view: every list empty, so that a source that cannot have a kind of resource leaves it empty.
    [CmdletBinding()]
    param()

    [ordered]@{
        Peerings         = @()
        PublicIps        = @()
        Gateways         = @()
        Firewalls        = @()
        Bastions         = @()
        NatGateways      = @()
        PrivateEndpoints = @()
        Routes           = @()
        Subnets          = @()
        AddressSpaces    = @()
    }
}

function ConvertTo-IsolationView {
    <#
    .SYNOPSIS
        One common view of a twin plan (-Plan) or of an observed twin (-Observed, the Observed member of Get-ObservedTwin) for the rule table.

    .DESCRIPTION
        The view holds lists of refs: Peerings, PublicIps, Gateways, Firewalls, Bastions and NatGateways (names), PrivateEndpoints ({Ref, TargetInGroup}), Routes ({Ref, NextHopType, NextHopIp}), Subnets
        ({Ref, DefaultOutboundAccess}) and AddressSpaces (the prefixes of the networks, the union that an appliance address must lie in). A plan has no peering, address, gateway, firewall, bastion host,
        NAT gateway or private endpoint to show (its schema has no member for them), so those lists are empty for it; its routes and subnets are read from its members.
    #>
    [CmdletBinding(DefaultParameterSetName = 'Plan')]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory, ParameterSetName = 'Plan')][AllowNull()][object]$Plan,
        [Parameter(Mandatory, ParameterSetName = 'Observed')][AllowNull()][object]$Observed
    )

    $view = Get-ReipViewPart
    if ($PSCmdlet.ParameterSetName -ceq 'Plan') {
        $network = Get-ReipMember -InputObject $Plan -Name 'network'
        $space = [System.Collections.Generic.List[string]]::new()
        $subnets = [System.Collections.Generic.List[object]]::new()
        foreach ($entry in (Get-ReipItem -InputObject $network -Name 'vnets')) {
            $networkName = [string](Get-ReipText -InputObject $entry -Name 'name')
            foreach ($prefix in (Get-ReipItem -InputObject $entry -Name 'addressSpaces')) { if ($prefix -is [string]) { $space.Add($prefix) } }
            foreach ($subnet in (Get-ReipItem -InputObject $entry -Name 'subnets')) {
                $subnets.Add([pscustomobject]@{ Ref = ('{0}/{1}' -f $networkName, [string](Get-ReipText -InputObject $subnet -Name 'name')); DefaultOutboundAccess = (Get-ReipMember -InputObject $subnet -Name 'defaultOutboundAccess') })
            }
        }
        $routes = [System.Collections.Generic.List[object]]::new()
        foreach ($table in (Get-ReipItem -InputObject $network -Name 'routeTables')) {
            $tableName = [string](Get-ReipText -InputObject $table -Name 'name')
            foreach ($route in (Get-ReipItem -InputObject $table -Name 'routes')) {
                $routes.Add([pscustomobject]@{ Ref = ('{0}/{1}' -f $tableName, [string](Get-ReipText -InputObject $route -Name 'name')); NextHopType = (Get-ReipMember -InputObject $route -Name 'nextHopType'); NextHopIp = (Get-ReipMember -InputObject $route -Name 'nextHopIp') })
            }
        }
        $view['AddressSpaces'] = $space.ToArray()
        $view['Subnets'] = $subnets.ToArray()
        $view['Routes'] = $routes.ToArray()
        return [pscustomobject]$view
    }

    $space = [System.Collections.Generic.List[string]]::new()
    $subnets = [System.Collections.Generic.List[object]]::new()
    $peerings = [System.Collections.Generic.List[string]]::new()
    foreach ($entry in (Get-ReipItem -InputObject $Observed -Name 'Networks')) {
        $networkName = [string](Get-ReipText -InputObject $entry -Name 'Name')
        foreach ($prefix in (Get-ReipItem -InputObject $entry -Name 'AddressSpaces')) { if ($prefix -is [string]) { $space.Add($prefix) } }
        if ([int](Get-ReipMember -InputObject $entry -Name 'PeeringCount') -gt 0) { $peerings.Add($networkName) }
        foreach ($subnet in (Get-ReipItem -InputObject $entry -Name 'Subnets')) {
            $subnets.Add([pscustomobject]@{ Ref = ('{0}/{1}' -f $networkName, [string](Get-ReipText -InputObject $subnet -Name 'Name')); DefaultOutboundAccess = (Get-ReipMember -InputObject $subnet -Name 'DefaultOutboundAccess') })
        }
    }
    $publicIp = [System.Collections.Generic.List[string]]::new()
    $kind = @{ 'public-ip' = $publicIp; 'gateway' = [System.Collections.Generic.List[string]]::new(); 'firewall' = [System.Collections.Generic.List[string]]::new(); 'bastion' = [System.Collections.Generic.List[string]]::new(); 'nat-gateway' = [System.Collections.Generic.List[string]]::new() }
    foreach ($resource in (Get-ReipItem -InputObject $Observed -Name 'Resources')) {
        $type = ([string](Get-ReipText -InputObject $resource -Name 'Type')).ToLowerInvariant()
        $rule = $null
        if ($script:ConnectivityType.TryGetValue($type, [ref]$rule)) { $kind[$rule].Add([string](Get-ReipText -InputObject $resource -Name 'Name')) }
    }
    foreach ($nic in (Get-ReipItem -InputObject $Observed -Name 'Nics')) {
        $hasPublic = Get-ReipMember -InputObject $nic -Name 'HasPublicAddress'
        if ($hasPublic -isnot [bool] -or $hasPublic) { $publicIp.Add([string](Get-ReipText -InputObject $nic -Name 'Name')) }
    }
    $routes = [System.Collections.Generic.List[object]]::new()
    foreach ($route in (Get-ReipItem -InputObject $Observed -Name 'Routes')) {
        $routes.Add([pscustomobject]@{ Ref = ('{0}/{1}' -f [string](Get-ReipText -InputObject $route -Name 'Table'), [string](Get-ReipText -InputObject $route -Name 'Name')); NextHopType = (Get-ReipMember -InputObject $route -Name 'NextHopType'); NextHopIp = (Get-ReipMember -InputObject $route -Name 'NextHopIp') })
    }
    $endpoints = [System.Collections.Generic.List[object]]::new()
    foreach ($endpoint in (Get-ReipItem -InputObject $Observed -Name 'PrivateEndpoints')) {
        $endpoints.Add([pscustomobject]@{ Ref = [string](Get-ReipText -InputObject $endpoint -Name 'Name'); TargetInGroup = (Get-ReipMember -InputObject $endpoint -Name 'TargetInGroup') })
    }
    $view['AddressSpaces'] = $space.ToArray()
    $view['Subnets'] = $subnets.ToArray()
    $view['Routes'] = $routes.ToArray()
    $view['Peerings'] = $peerings.ToArray()
    $view['PublicIps'] = $publicIp.ToArray()
    $view['Gateways'] = $kind['gateway'].ToArray()
    $view['Firewalls'] = $kind['firewall'].ToArray()
    $view['Bastions'] = $kind['bastion'].ToArray()
    $view['NatGateways'] = $kind['nat-gateway'].ToArray()
    $view['PrivateEndpoints'] = $endpoints.ToArray()
    [pscustomobject]$view
}

function Test-TwinIsolation {
    <#
    .SYNOPSIS
        Judges a twin plan (-Plan) or an observed twin (-Observed) by the one rule table: {Compliant, Violation[{Rule, Ref}]}.

    .DESCRIPTION
        Violation is ordered by the rule table and then by ref (ordinal). A rule whose Test finds no ref is satisfied. Nothing is read: the observed twin is the Observed member that Get-ObservedTwin returned.
    #>
    [CmdletBinding(DefaultParameterSetName = 'Plan')]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory, ParameterSetName = 'Plan')][AllowNull()][object]$Plan,
        [Parameter(Mandatory, ParameterSetName = 'Observed')][AllowNull()][object]$Observed
    )

    $view = $(if ($PSCmdlet.ParameterSetName -ceq 'Plan') { ConvertTo-IsolationView -Plan $Plan } else { ConvertTo-IsolationView -Observed $Observed })
    $violation = [System.Collections.Generic.List[object]]::new()
    foreach ($rule in $script:IsolationRule) {
        $refs = [System.Collections.Generic.List[string]]::new()
        foreach ($ref in @(& $rule.Test $view)) { $refs.Add([string]$ref) }
        $refs.Sort([System.StringComparer]::Ordinal)
        foreach ($ref in $refs) { $violation.Add([pscustomobject][ordered]@{ Rule = $rule.Id; Ref = $ref }) }
    }
    [pscustomobject][ordered]@{ Compliant = ($violation.Count -eq 0); Violation = $violation.ToArray() }
}

# ---- the observed twin ----

function Resolve-ReipFailure {
    # What a failed read means for the result: {Reason, Detail}. A passed deadline is a timeout, a 404 a twin that is not provisioned, a 401 or 403 a missing role, any other answer an engine error.
    # Anything that is not the typed failure of the REST door is the caller's to see, so it is returned as $null.
    [CmdletBinding()]
    param([Parameter(Mandatory)][System.Management.Automation.ErrorRecord]$ErrorRecord)

    $id = $ErrorRecord.FullyQualifiedErrorId
    if ([string]::Equals($id, 'ScanDeadlineExceeded', [System.StringComparison]::Ordinal)) { return [pscustomobject]@{ Reason = 'timeout'; Detail = 'deadline' } }
    if (-not [string]::Equals($id, 'ScanAzRestFailed', [System.StringComparison]::Ordinal)) { return $null }
    $status = Get-ReipMember -InputObject $ErrorRecord.Exception -Name 'StatusCode'
    if ($status -is [int] -and $status -eq 404) { return [pscustomobject]@{ Reason = 'twin-not-provisioned'; Detail = 'group-missing' } }
    if ($status -is [int] -and ($status -eq 401 -or $status -eq 403)) { return [pscustomobject]@{ Reason = 'role'; Detail = 'forbidden' } }
    [pscustomobject]@{ Reason = 'engine-error'; Detail = 'read-failed' }
}

function Read-ReipList {
    # One GET of a list: the items of value[], or the failure. A next link is a page that this module does not follow, which fails closed.
    [CmdletBinding()]
    param([Parameter(Mandatory)][pscustomobject]$Context, [Parameter(Mandatory)][string]$Uri)

    try { $answer = Invoke-ScanAzRest -Context $Context -Uri $Uri }
    catch {
        $failure = Resolve-ReipFailure -ErrorRecord $_
        if ($null -eq $failure) { throw }
        return [pscustomobject]@{ Failed = $true; Reason = $failure.Reason; Detail = $failure.Detail; Item = @() }
    }
    if ($null -eq $answer -or $answer -is [string] -or $answer -is [System.ValueType]) { return [pscustomobject]@{ Failed = $true; Reason = 'engine-error'; Detail = 'read-empty'; Item = @() } }
    $link = Get-ReipMember -InputObject $answer -Name 'nextLink'
    if ($link -is [string] -and $link.Length -gt 0) { return [pscustomobject]@{ Failed = $true; Reason = 'engine-error'; Detail = 'paged'; Item = @() } }
    $items = Get-ReipMember -InputObject $answer -Name 'value'
    if ($null -ne $items -and $items -isnot [System.Collections.IList]) { return [pscustomobject]@{ Failed = $true; Reason = 'engine-error'; Detail = 'read-shape'; Item = @() } }
    $list = [System.Collections.Generic.List[object]]::new()
    foreach ($entry in @($items)) { if ($null -ne $entry) { $list.Add($entry) } }
    [pscustomobject]@{ Failed = $false; Reason = $null; Detail = $null; Item = $list.ToArray() }
}

function Get-ReipTargetGroup {
    # Whether an ARM id lies in the given subscription and group (ordinal, ignoring case). $false for anything that is not such an id.
    [CmdletBinding()]
    [OutputType([bool])]
    param([AllowNull()][object]$Id, [Parameter(Mandatory)][string]$SubscriptionId, [Parameter(Mandatory)][string]$Group)

    if ($Id -isnot [string]) { return $false }
    $match = [regex]::Match($Id, '\A/subscriptions/([^/]+)/resourceGroups/([^/]+)/providers/', $script:InvariantIgnoreCase)
    if (-not $match.Success) { return $false }
    [string]::Equals($match.Groups[1].Value, $SubscriptionId, [System.StringComparison]::OrdinalIgnoreCase) -and [string]::Equals($match.Groups[2].Value, $Group, [System.StringComparison]::OrdinalIgnoreCase)
}

function Get-ObservedTwin {
    <#
    .SYNOPSIS
        Reads the deployed twin group through Invoke-ScanAzRest GET calls and returns {State, Reason, Detail, Observed}: the names and facts that the isolation rules need, never an id and never an address.

    .DESCRIPTION
        Six reads, in this order: the group, the generic list of its resources, and the lists of its virtual networks, network interfaces, route tables and private endpoints (api-versions: the
        constants of this module). They are GET calls of the Resource Manager, which are strongly consistent; Resource Graph is never used, because it lags
        behind a deployment. State is complete or unavailable: twin-not-provisioned for a 404, role for a 401 or 403, engine-error with the detail paged for an answer that has a next link, read-failed,
        read-empty or read-shape for another failure, timeout for a passed deadline (Invoke-ScanAzRest raises it before it sends anything). Observed holds: Group, Networks ({Name, AddressSpaces,
        PeeringCount, Subnets[{Name, DefaultOutboundAccess}]}; DefaultOutboundAccess is $null when the answer has none), Nics ({Name, HasPublicAddress}), Routes ({Table, Name, NextHopType, NextHopIp}),
        PrivateEndpoints ({Name, TargetInGroup}; a private endpoint with no readable target is not in the group) and Resources ({Type, Name}).

    .PARAMETER Group
        The twin group: 1 to 90 ASCII letters, digits, hyphens, underscores, periods and parentheses, not ending in a period. The default is Context.TwinRg.

    .PARAMETER SubscriptionId
        A GUID. The default is Context.SubscriptionId.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][pscustomobject]$Context,
        [string]$Group,
        [string]$SubscriptionId
    )

    if (-not $PSBoundParameters.ContainsKey('Group')) { $Group = [string](Get-ReipMember -InputObject $Context -Name 'TwinRg') }
    if (-not $PSBoundParameters.ContainsKey('SubscriptionId')) { $SubscriptionId = [string](Get-ReipMember -InputObject $Context -Name 'SubscriptionId') }
    if ($Group -cnotmatch $script:GroupNamePattern) { throw [System.ArgumentException]::new('The group name is 1 to 90 ASCII letters, digits, hyphens, underscores, periods and parentheses, not ending in a period.', 'Group') }
    if ($SubscriptionId -cnotmatch $script:GuidPattern) { throw [System.ArgumentException]::new('The subscription id is a lower-case GUID.', 'SubscriptionId') }

    $groupBase = '/subscriptions/{0}/resourcegroups/{1}' -f $SubscriptionId, $Group
    $networkBase = '/subscriptions/{0}/resourceGroups/{1}/providers/Microsoft.Network' -f $SubscriptionId, $Group
    $fail = { param($Read) New-ReipResult -State unavailable -Reason $Read.Reason -Detail $Read.Detail -Member @{ Observed = $null } }

    # The group itself: a 404 here is the twin that is not provisioned. Its answer is checked as the others are, but only the failure matters.
    $groupRead = Read-ReipList -Context $Context -Uri ('{0}?api-version={1}' -f $groupBase, $script:ResourceGroupApiVersion)
    if ($groupRead.Failed) { return (& $fail $groupRead) }
    $resourceRead = Read-ReipList -Context $Context -Uri ('{0}/resources?api-version={1}' -f $groupBase, $script:ResourceGroupApiVersion)
    if ($resourceRead.Failed) { return (& $fail $resourceRead) }
    $networkRead = Read-ReipList -Context $Context -Uri ('{0}/virtualNetworks?api-version={1}' -f $networkBase, $script:VirtualNetworkApiVersion)
    if ($networkRead.Failed) { return (& $fail $networkRead) }
    $nicRead = Read-ReipList -Context $Context -Uri ('{0}/networkInterfaces?api-version={1}' -f $networkBase, $script:NetworkInterfaceApiVersion)
    if ($nicRead.Failed) { return (& $fail $nicRead) }
    $tableRead = Read-ReipList -Context $Context -Uri ('{0}/routeTables?api-version={1}' -f $networkBase, $script:RouteTableApiVersion)
    if ($tableRead.Failed) { return (& $fail $tableRead) }
    $endpointRead = Read-ReipList -Context $Context -Uri ('{0}/privateEndpoints?api-version={1}' -f $networkBase, $script:PrivateEndpointApiVersion)
    if ($endpointRead.Failed) { return (& $fail $endpointRead) }

    $resources = [System.Collections.Generic.List[object]]::new()
    foreach ($item in $resourceRead.Item) {
        $resources.Add([pscustomobject][ordered]@{ Type = [string](Get-ReipText -InputObject $item -Name 'type'); Name = [string](Get-ReipText -InputObject $item -Name 'name') })
    }

    $networks = [System.Collections.Generic.List[object]]::new()
    foreach ($item in $networkRead.Item) {
        $properties = Get-ReipMember -InputObject $item -Name 'properties'
        $space = Get-ReipMember -InputObject $properties -Name 'addressSpace'
        $prefixes = [System.Collections.Generic.List[string]]::new()
        foreach ($prefix in (Get-ReipItem -InputObject $space -Name 'addressPrefixes')) { if ($prefix -is [string]) { $prefixes.Add($prefix) } }
        $subnets = [System.Collections.Generic.List[object]]::new()
        foreach ($subnet in (Get-ReipItem -InputObject $properties -Name 'subnets')) {
            $outbound = Get-ReipMember -InputObject (Get-ReipMember -InputObject $subnet -Name 'properties') -Name 'defaultOutboundAccess'
            $subnets.Add([pscustomobject][ordered]@{ Name = [string](Get-ReipText -InputObject $subnet -Name 'name'); DefaultOutboundAccess = $(if ($outbound -is [bool]) { $outbound } else { $null }) })
        }
        $networks.Add([pscustomobject][ordered]@{
                Name          = [string](Get-ReipText -InputObject $item -Name 'name')
                AddressSpaces = $prefixes.ToArray()
                PeeringCount  = (Get-ReipItem -InputObject $properties -Name 'virtualNetworkPeerings').Count
                Subnets       = $subnets.ToArray()
            })
    }

    $nics = [System.Collections.Generic.List[object]]::new()
    foreach ($item in $nicRead.Item) {
        $public = $false
        foreach ($configuration in (Get-ReipItem -InputObject (Get-ReipMember -InputObject $item -Name 'properties') -Name 'ipConfigurations')) {
            if ($null -ne (Get-ReipMember -InputObject (Get-ReipMember -InputObject $configuration -Name 'properties') -Name 'publicIPAddress')) { $public = $true }
        }
        $nics.Add([pscustomobject][ordered]@{ Name = [string](Get-ReipText -InputObject $item -Name 'name'); HasPublicAddress = $public })
    }

    $routes = [System.Collections.Generic.List[object]]::new()
    foreach ($item in $tableRead.Item) {
        $tableName = [string](Get-ReipText -InputObject $item -Name 'name')
        foreach ($route in (Get-ReipItem -InputObject (Get-ReipMember -InputObject $item -Name 'properties') -Name 'routes')) {
            $properties = Get-ReipMember -InputObject $route -Name 'properties'
            $routes.Add([pscustomobject][ordered]@{
                    Table       = $tableName
                    Name        = [string](Get-ReipText -InputObject $route -Name 'name')
                    NextHopType = Get-ReipText -InputObject $properties -Name 'nextHopType'
                    NextHopIp   = Get-ReipText -InputObject $properties -Name 'nextHopIpAddress'
                })
        }
    }

    $endpoints = [System.Collections.Generic.List[object]]::new()
    foreach ($item in $endpointRead.Item) {
        $properties = Get-ReipMember -InputObject $item -Name 'properties'
        $target = [System.Collections.Generic.List[string]]::new()
        foreach ($listName in @('privateLinkServiceConnections', 'manualPrivateLinkServiceConnections')) {
            foreach ($connection in (Get-ReipItem -InputObject $properties -Name $listName)) {
                $id = Get-ReipText -InputObject (Get-ReipMember -InputObject $connection -Name 'properties') -Name 'privateLinkServiceId'
                $target.Add($(if ($null -ne $id) { $id } else { '' }))
            }
        }
        $inside = $target.Count -gt 0
        foreach ($id in $target) { if (-not (Get-ReipTargetGroup -Id $id -SubscriptionId $SubscriptionId -Group $Group)) { $inside = $false } }
        $endpoints.Add([pscustomobject][ordered]@{ Name = [string](Get-ReipText -InputObject $item -Name 'name'); TargetInGroup = $inside })
    }

    New-ReipResult -State complete -Member @{
        Observed = [pscustomobject][ordered]@{
            Group            = $Group
            Networks         = $networks.ToArray()
            Nics             = $nics.ToArray()
            Routes           = $routes.ToArray()
            PrivateEndpoints = $endpoints.ToArray()
            Resources        = $resources.ToArray()
        }
    }
}

Export-ModuleMember -Function Get-IsolationRules, ConvertTo-IsolationView, Get-IsolatedNetworkPlan, Test-TwinIsolation, Get-ObservedTwin
