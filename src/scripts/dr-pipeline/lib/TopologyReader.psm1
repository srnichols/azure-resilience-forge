#Requires -Version 7.4

<#
.SYNOPSIS
    The topology reader of the twin-fidelity build: one source resource group, read through Azure
    Resource Graph into the SourceTopology document that the isolated address-space rules and the twin builder consume.

.DESCRIPTION
    The module reads Azure only through Invoke-ScanAzGraph (ScanQuery.psm1, which reaches az through the one door of
    the scan foundation), with nine fixed read-only queries: the group, and then the networks, security groups, route tables,
    private endpoints, private DNS zones (with their network links), user-assigned identities, network interfaces and
    virtual machines of the group. It never writes to Azure, never calls az, a REST cmdlet or an output cmdlet, and
    writes no file: the caller keeps the document.

        Get-SourceTopology -Context <pscustomobject> [-Options <IDictionary>] [-Preflight] [-Sleeper <scriptblock>]
            Returns { State, Reason, Detail, Topology, Queries, Truncated }. State is complete, partial (a query held more
            rows than the cap: Reason max-items and the kinds are in Truncated) or unavailable (Reason customer-config,
            source-not-found, topology-unreadable, role (preflight only) or timeout). A passed deadline is never partial.

        ConvertTo-SourceTopology -Rows <IDictionary> -CapturedAtUtc <datetime> [-MaxItems <1 to 2000>] [-Truncated <string[]>]
            The pure mapper from the rows that Resource Graph answered to the document. No I/O, no clock.

        Test-SourceTopology (-Topology <object> | -Json <string> | -Path <string>)
            Returns { Valid, Errors }: the schema (source-topology.schema.json) and the date of capturedAtUtc. A garbage
            input gives Valid false and never throws; a schema that is missing or accepts everything throws
            SourceTopologySchemaInvalid, because every verdict would then be wrong.

        Get-SourceTopologyDigest (-Topology <object> | -Json <string> | -Path <string>)
            The SHA-256 (lower-case hexadecimal) of the canonical JSON of the document: members sorted by ordinal order,
            no white space, capturedAtUtc included.

    The document keeps no secret, no key, no address and no value that the twin builder does not need: a member name
    that looks like a secret is refused by the schema in every object. Every member is always present (an absent single
    link is null, an absent list is []), every id and every reference is the full ARM id as it was read, and the top-level
    lists are ordered by id (by name for the zones) so that one estate gives one document.

    Shapes that rest on the documentation only (a route, a private endpoint, a peering, a delegation, a service
    endpoint, dhcpOptions, a public address link, securityProfile, zones, a Windows machine) are read as the Microsoft
    Learn documentation gives them, and are unverified: no live answer has confirmed them.

    The module is ASCII, holds no GUID literal and exports four functions.
#>

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

# Plain imports, no -Force: a test that mocks a command in the scope of a shared module keeps its mock.
Import-Module (Join-Path $PSScriptRoot 'ScanEngine.Common.psm1')
Import-Module (Join-Path $PSScriptRoot 'ScanQuery.psm1')

# The property paths of the subnets and the peerings of a virtual network and of the IP configurations of a network interface.
$script:SubnetPath = 'properties.subnets'
$script:PeeringPath = 'properties.virtualNetworkPeerings'
$script:IpConfigPath = 'properties.ipConfigurations'

# The reader's own retry: HTTP 429 only, three attempts, one and then two seconds between them.
$script:RetryAttempts = 3
$script:RetryDelaySeconds = @(1, 2)
$script:DefaultMaxItems = 500
$script:MaxItemsLimit = 2000
$script:PageSizeLimit = 1000
$script:GroupQueryCap = 5

$script:SchemaPath = [System.IO.Path]::GetFullPath([System.IO.Path]::Combine($PSScriptRoot, '..', 'schema', 'source-topology.schema.json'))
$script:SchemaChecked = ''
$script:MemberNamePattern = $null

# 1 to 90 ASCII letters, digits, hyphens, underscores, periods and parentheses, not ending in a period. No IgnoreCase and
# CultureInvariant: the Kelvin sign and the dotless i are not letters of this class, and \z refuses a trailing line feed.
$script:GroupNamePattern = '\A[A-Za-z0-9_().-]{0,89}[A-Za-z0-9_()-]\z'

$script:Kind = @('networks', 'securityGroups', 'routeTables', 'privateEndpoints', 'privateDnsZones', 'identities', 'nics', 'compute')
$script:ComputeKind = @('nics', 'compute')
$script:KindSet = [System.Collections.Generic.HashSet[string]]::new([string[]]$script:Kind, [System.StringComparer]::Ordinal)
$script:RowKeySet = [System.Collections.Generic.HashSet[string]]::new([string[]](@('group') + $script:Kind), [System.StringComparer]::Ordinal)
$script:OptionSet = [System.Collections.Generic.HashSet[string]]::new([string[]]@('sourceResourceGroups', 'maxItems', 'includeCompute'), [System.StringComparer]::Ordinal)
$script:PlatformSubnet = [System.Collections.Generic.HashSet[string]]::new([string[]]@('GatewaySubnet', 'AzureFirewallSubnet', 'AzureFirewallManagementSubnet', 'AzureBastionSubnet'), [System.StringComparer]::OrdinalIgnoreCase)

# The resource type that each kind of row must have (compared without regard to case: Resource Graph writes types in lower case).
$script:KindType = @{
    networks         = @('microsoft.network/virtualnetworks')
    securityGroups   = @('microsoft.network/networksecuritygroups')
    routeTables      = @('microsoft.network/routetables')
    privateEndpoints = @('microsoft.network/privateendpoints')
    privateDnsZones  = @('microsoft.network/privatednszones', 'microsoft.network/privatednszones/virtualnetworklinks')
    identities       = @('microsoft.managedidentity/userassignedidentities')
    nics             = @('microsoft.network/networkinterfaces')
    compute          = @('microsoft.compute/virtualmachines')
}
$script:ZoneType = 'microsoft.network/privatednszones'
$script:ZoneLinkMarker = '/virtualNetworkLinks/'

# Each query names the group once, as a literal between single quotes, takes no take or limit (the wrapper pages with the
# skip token) and projects a fixed list of columns. {group} is replaced by a name that matches GroupNamePattern.
$columns = 'project id, name, type, location, resourceGroup, properties'
$script:QueryGroup = "resourcecontainers | where type =~ 'microsoft.resources/subscriptions/resourcegroups' | where name =~ '{group}' | project id, name, type, location"
$script:KindQuery = [ordered]@{
    networks         = "resources | where type =~ 'microsoft.network/virtualnetworks' | where resourceGroup =~ '{group}' | $columns"
    securityGroups   = "resources | where type =~ 'microsoft.network/networksecuritygroups' | where resourceGroup =~ '{group}' | $columns"
    routeTables      = "resources | where type =~ 'microsoft.network/routetables' | where resourceGroup =~ '{group}' | $columns"
    privateEndpoints = "resources | where type =~ 'microsoft.network/privateendpoints' | where resourceGroup =~ '{group}' | $columns"
    privateDnsZones  = "resources | where type =~ 'microsoft.network/privatednszones' or type =~ 'microsoft.network/privatednszones/virtualnetworklinks' | where resourceGroup =~ '{group}' | $columns"
    identities       = "resources | where type =~ 'microsoft.managedidentity/userassignedidentities' | where resourceGroup =~ '{group}' | $columns"
    nics             = "resources | where type =~ 'microsoft.network/networkinterfaces' | where resourceGroup =~ '{group}' | $columns"
    compute          = "resources | where type =~ 'microsoft.compute/virtualmachines' | where resourceGroup =~ '{group}' | project id, name, type, location, resourceGroup, zones, properties"
}

#region Reading a member of a row

function Get-TopologyMember {
    [CmdletBinding()]
    param(
        [AllowNull()][object]$InputObject,
        [Parameter(Mandatory)][string]$Name
    )

    # return ,$value hands an array back whole: without the comma the pipeline unrolls it and an empty list disappears.
    if ($null -eq $InputObject -or $InputObject -is [string] -or $InputObject -is [ValueType]) { return $null }
    if ($InputObject -is [System.Collections.IDictionary]) {
        if ($InputObject.Contains($Name)) { return , $InputObject[$Name] }
        return $null
    }
    $property = $InputObject.PSObject.Properties[$Name]
    if ($null -eq $property) { return $null }
    , $property.Value
}

function Get-TopologyPath {
    [CmdletBinding()]
    param(
        [AllowNull()][object]$InputObject,
        [Parameter(Mandatory)][string]$Path
    )

    $current = $InputObject
    foreach ($segment in $Path.Split('.')) {
        $current = Get-TopologyMember -InputObject $current -Name $segment
        if ($null -eq $current) { return $null }
    }
    , $current
}

function Test-RowList {
    [CmdletBinding()]
    [OutputType([bool])]
    param([AllowNull()][object]$Value)

    $Value -is [System.Collections.IEnumerable] -and $Value -isnot [string] -and $Value -isnot [System.Collections.IDictionary]
}

function Get-RowList {
    [CmdletBinding()]
    param([AllowNull()][object]$Value)

    if ($null -eq $Value) { return , @() }
    , @($Value)
}

# The typed error of a row that is not a row: it names the kind and never a value of the row.
function Get-RowInvalidError {
    [CmdletBinding()]
    [OutputType([System.Management.Automation.ErrorRecord])]
    param([Parameter(Mandatory)][string]$Message)

    [System.Management.Automation.ErrorRecord]::new([System.IO.InvalidDataException]::new($Message), 'TopologyRowInvalid', [System.Management.Automation.ErrorCategory]::InvalidData, $null)
}

function Get-RowIdentity {
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [AllowNull()][object]$Row,
        [Parameter(Mandatory)][string]$Kind
    )

    $id = Get-TopologyMember -InputObject $Row -Name 'id'
    $name = Get-TopologyMember -InputObject $Row -Name 'name'
    $type = Get-TopologyMember -InputObject $Row -Name 'type'
    foreach ($text in @($id, $name, $type)) {
        if ($text -isnot [string] -or $text.Length -eq 0) { throw (Get-RowInvalidError -Message "A row of the kind '$Kind' has no text id, name and type.") }
    }
    [pscustomobject]@{ Id = $id; Name = $name; Type = $type }
}

function Test-RowType {
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [Parameter(Mandatory)][string]$Kind,
        [Parameter(Mandatory)][string]$Type
    )

    foreach ($expected in $script:KindType[$Kind]) {
        if ([string]::Equals($Type, $expected, [System.StringComparison]::OrdinalIgnoreCase)) { return $true }
    }
    $false
}

# A link to another resource: its id, or null when the row has none (an empty text is no link).
function Get-LinkId {
    [CmdletBinding()]
    param([AllowNull()][object]$Value)

    if ($null -eq $Value) { return $null }
    if ($Value -isnot [string]) { throw (Get-RowInvalidError -Message 'A link of a row is not a text.') }
    if ($Value.Length -eq 0) { return $null }
    $Value
}

function ConvertTo-TextList {
    [CmdletBinding()]
    param(
        [AllowNull()][object]$Value,
        [Parameter(Mandatory)][string]$What
    )

    $list = [System.Collections.Generic.List[string]]::new()
    if ($null -ne $Value) {
        if (-not (Test-RowList -Value $Value)) { throw (Get-RowInvalidError -Message "The $What of a row is not a list.") }
        foreach ($item in $Value) {
            if ($item -isnot [string] -or $item.Length -eq 0) { throw (Get-RowInvalidError -Message "The $What of a row holds an item that is not a text.") }
            $list.Add($item)
        }
    }
    , $list.ToArray()
}

# The text at Path of each item of a list of objects (the service name of each delegation).
function ConvertTo-MemberTextList {
    [CmdletBinding()]
    param(
        [AllowNull()][object]$Value,
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)][string]$What
    )

    $list = [System.Collections.Generic.List[string]]::new()
    if ($null -ne $Value) {
        if (-not (Test-RowList -Value $Value)) { throw (Get-RowInvalidError -Message "The $What of a row is not a list.") }
        foreach ($item in $Value) {
            $text = Get-TopologyPath -InputObject $item -Path $Path
            if ($text -isnot [string] -or $text.Length -eq 0) { throw (Get-RowInvalidError -Message "The $What of a row holds an item that has no text at its place.") }
            $list.Add($text)
        }
    }
    , $list.ToArray()
}

#endregion

#region Ordering

# Upper case first, then the text itself: two texts that differ only in case have a fixed order, so the order is total
# (ordinal order of the upper-cased text, then ordinal order of the text).
function Get-SortKey {
    [CmdletBinding()]
    [OutputType([string])]
    param([AllowNull()][string]$Text)

    $value = [string]$Text
    $value.ToUpperInvariant() + [char]0 + $value
}

function Get-SortedTopologyItem {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Item,
        [Parameter(Mandatory)][string]$Key
    )

    $keyed = [System.Collections.Generic.List[string]]::new()
    for ($index = 0; $index -lt $Item.Count; $index++) {
        $keyed.Add((Get-SortKey -Text ([string]$Item[$index].$Key)) + [char]0 + $index.ToString('D8', [System.Globalization.CultureInfo]::InvariantCulture))
    }
    $keyed.Sort([System.StringComparer]::Ordinal)
    $sorted = [object[]]::new($Item.Count)
    for ($position = 0; $position -lt $keyed.Count; $position++) {
        $entry = $keyed[$position]
        $sorted[$position] = $Item[[int]::Parse($entry.Substring($entry.Length - 8), [System.Globalization.CultureInfo]::InvariantCulture)]
    }
    , $sorted
}

function Get-SortedTextList {
    [CmdletBinding()]
    param([Parameter(Mandatory)][AllowEmptyCollection()][System.Collections.Generic.List[string]]$Text)

    $keyed = [System.Collections.Generic.List[string]]::new()
    foreach ($entry in $Text) { $keyed.Add((Get-SortKey -Text $entry)) }
    $keyed.Sort([System.StringComparer]::Ordinal)
    $result = [System.Collections.Generic.List[string]]::new()
    $previous = $null
    foreach ($entry in $keyed) {
        $split = $entry.IndexOf([char]0)
        $upper = $entry.Substring(0, $split)
        if ($null -ne $previous -and [string]::Equals($previous, $upper, [System.StringComparison]::Ordinal)) { continue }
        $previous = $upper
        $result.Add($entry.Substring($split + 1))
    }
    , $result.ToArray()
}

#endregion

#region The pure mapper

function Test-GroupName {
    [CmdletBinding()]
    [OutputType([bool])]
    param([AllowNull()][object]$Name)

    $Name -is [string] -and [regex]::IsMatch($Name, $script:GroupNamePattern, [System.Text.RegularExpressions.RegexOptions]::CultureInvariant)
}

# The type of a target resource from its id: the namespace and the type segments of the last /providers/ part, never a name.
function Get-ResourceTargetType {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$ResourceId)

    $marker = '/providers/'
    $position = $ResourceId.LastIndexOf($marker, [System.StringComparison]::OrdinalIgnoreCase)
    if ($position -lt 0) { return $null }
    $segment = $ResourceId.Substring($position + $marker.Length).Split('/')
    if ($segment.Count -lt 3 -or $segment.Count % 2 -eq 0) { return $null }
    $type = [System.Collections.Generic.List[string]]::new()
    $type.Add($segment[0])
    for ($index = 1; $index -lt $segment.Count; $index += 2) { $type.Add($segment[$index]) }
    $type -join '/'
}

function ConvertTo-SubnetItem {
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([AllowNull()][object]$Subnet)

    $name = Get-TopologyMember -InputObject $Subnet -Name 'name'
    if ($name -isnot [string] -or $name.Length -eq 0) { throw (Get-RowInvalidError -Message 'A subnet has no name.') }
    # The list of prefixes wins when it has an item, and the single prefix is the list otherwise.
    $prefix = ConvertTo-TextList -Value (Get-TopologyPath -InputObject $Subnet -Path 'properties.addressPrefixes') -What 'addressPrefixes'
    if ($prefix.Count -eq 0) {
        $single = Get-TopologyPath -InputObject $Subnet -Path 'properties.addressPrefix'
        if ($single -is [string] -and $single.Length -gt 0) { $prefix = @($single) }
    }
    $outbound = Get-TopologyPath -InputObject $Subnet -Path 'properties.defaultOutboundAccess'
    if ($outbound -isnot [bool]) { $outbound = $null }
    $delegation = ConvertTo-MemberTextList -Value (Get-TopologyPath -InputObject $Subnet -Path 'properties.delegations') -Path 'properties.serviceName' -What 'delegations'
    $endpoint = ConvertTo-MemberTextList -Value (Get-TopologyPath -InputObject $Subnet -Path 'properties.serviceEndpoints') -Path 'service' -What 'serviceEndpoints'
    [pscustomobject][ordered]@{
        name                  = $name
        prefixes              = $prefix
        delegations           = $delegation
        serviceEndpoints      = $endpoint
        defaultOutboundAccess = $outbound
        nsgRef                = Get-LinkId -Value (Get-TopologyPath -InputObject $Subnet -Path 'properties.networkSecurityGroup.id')
        routeTableRef         = Get-LinkId -Value (Get-TopologyPath -InputObject $Subnet -Path 'properties.routeTable.id')
        platform              = $script:PlatformSubnet.Contains($name)
    }
}

function ConvertTo-NetworkItem {
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][object]$Row,
        [Parameter(Mandatory)][pscustomobject]$Identity
    )

    $subnet = [System.Collections.Generic.List[object]]::new()
    $subnetRow = Get-TopologyPath -InputObject $Row -Path $script:SubnetPath
    if ($null -ne $subnetRow) {
        if (-not (Test-RowList -Value $subnetRow)) { throw (Get-RowInvalidError -Message 'The subnets of a network are not a list.') }
        foreach ($entry in $subnetRow) { $subnet.Add((ConvertTo-SubnetItem -Subnet $entry)) }
    }
    $peering = Get-TopologyPath -InputObject $Row -Path $script:PeeringPath
    $peeringCount = 0
    if ($null -ne $peering) {
        if (-not (Test-RowList -Value $peering)) { throw (Get-RowInvalidError -Message 'The peerings of a network are not a list.') }
        $peeringCount = @($peering).Count
    }
    $addressSpace = ConvertTo-TextList -Value (Get-TopologyPath -InputObject $Row -Path 'properties.addressSpace.addressPrefixes') -What 'addressPrefixes'
    $dnsServer = ConvertTo-TextList -Value (Get-TopologyPath -InputObject $Row -Path 'properties.dhcpOptions.dnsServers') -What 'dnsServers'
    [pscustomobject][ordered]@{
        id            = $Identity.Id
        name          = $Identity.Name
        addressSpaces = $addressSpace
        dnsServers    = $dnsServer
        subnets       = $subnet.ToArray()
        peeringCount  = $peeringCount
    }
}

# The values of a rule field that has a single form and a plural one: the plural wins when it has an item, the single
# value is the list otherwise, and an empty value is an empty list.
function Get-RuleTextList {
    [CmdletBinding()]
    param(
        [AllowNull()][object]$Property,
        [Parameter(Mandatory)][string]$Single,
        [Parameter(Mandatory)][string]$Plural
    )

    $many = ConvertTo-TextList -Value (Get-TopologyMember -InputObject $Property -Name $Plural) -What $Plural
    if ($many.Count -gt 0) { return , $many }
    $one = Get-TopologyMember -InputObject $Property -Name $Single
    if ($null -eq $one) { return , @() }
    if ($one -isnot [string]) { throw (Get-RowInvalidError -Message "The $Single of a security rule is not a text.") }
    if ($one.Length -eq 0) { return , @() }
    , @($one)
}

function ConvertTo-RuleItem {
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([AllowNull()][object]$Rule)

    $name = Get-TopologyMember -InputObject $Rule -Name 'name'
    $property = Get-TopologyMember -InputObject $Rule -Name 'properties'
    if ($name -isnot [string] -or $name.Length -eq 0 -or $null -eq $property) { throw (Get-RowInvalidError -Message 'A security rule has no name or no properties.') }
    $priority = Get-TopologyMember -InputObject $property -Name 'priority'
    if ($priority -isnot [int] -and $priority -isnot [long]) { throw (Get-RowInvalidError -Message 'The priority of a security rule is not a whole number.') }
    $text = @{}
    foreach ($member in @('direction', 'access', 'protocol')) {
        $value = Get-TopologyMember -InputObject $property -Name $member
        if ($value -isnot [string] -or $value.Length -eq 0) { throw (Get-RowInvalidError -Message "The $member of a security rule is not a text.") }
        $text[$member] = $value
    }
    [pscustomobject][ordered]@{
        name             = $name
        priority         = $priority
        direction        = $text['direction']
        access           = $text['access']
        protocol         = $text['protocol']
        sourcePorts      = Get-RuleTextList -Property $property -Single 'sourcePortRange' -Plural 'sourcePortRanges'
        destinationPorts = Get-RuleTextList -Property $property -Single 'destinationPortRange' -Plural 'destinationPortRanges'
        sources          = Get-RuleTextList -Property $property -Single 'sourceAddressPrefix' -Plural 'sourceAddressPrefixes'
        destinations     = Get-RuleTextList -Property $property -Single 'destinationAddressPrefix' -Plural 'destinationAddressPrefixes'
    }
}

function ConvertTo-SecurityGroupItem {
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][object]$Row,
        [Parameter(Mandatory)][pscustomobject]$Identity
    )

    # Only securityRules, the rules that a user wrote: defaultSecurityRules belong to the platform.
    $rule = [System.Collections.Generic.List[object]]::new()
    $ruleRow = Get-TopologyPath -InputObject $Row -Path 'properties.securityRules'
    if ($null -ne $ruleRow) {
        if (-not (Test-RowList -Value $ruleRow)) { throw (Get-RowInvalidError -Message 'The rules of a security group are not a list.') }
        foreach ($entry in $ruleRow) { $rule.Add((ConvertTo-RuleItem -Rule $entry)) }
    }
    [pscustomobject][ordered]@{ id = $Identity.Id; name = $Identity.Name; rules = $rule.ToArray() }
}

function ConvertTo-RouteItem {
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([AllowNull()][object]$Route)

    $name = Get-TopologyMember -InputObject $Route -Name 'name'
    $prefix = Get-TopologyPath -InputObject $Route -Path 'properties.addressPrefix'
    $type = Get-TopologyPath -InputObject $Route -Path 'properties.nextHopType'
    foreach ($text in @($name, $prefix, $type)) {
        if ($text -isnot [string] -or $text.Length -eq 0) { throw (Get-RowInvalidError -Message 'A route has no name, no address prefix or no next-hop type.') }
    }
    # The next-hop address is kept as read: null when absent, and an empty text stays an empty text.
    $address = Get-TopologyPath -InputObject $Route -Path 'properties.nextHopIpAddress'
    if ($null -ne $address -and $address -isnot [string]) { throw (Get-RowInvalidError -Message 'The next-hop address of a route is not a text.') }
    [pscustomobject][ordered]@{ name = $name; prefix = $prefix; nextHopType = $type; nextHopIp = $address }
}

function ConvertTo-RouteTableItem {
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][object]$Row,
        [Parameter(Mandatory)][pscustomobject]$Identity
    )

    $route = [System.Collections.Generic.List[object]]::new()
    $routeRow = Get-TopologyPath -InputObject $Row -Path 'properties.routes'
    if ($null -ne $routeRow) {
        if (-not (Test-RowList -Value $routeRow)) { throw (Get-RowInvalidError -Message 'The routes of a route table are not a list.') }
        foreach ($entry in $routeRow) { $route.Add((ConvertTo-RouteItem -Route $entry)) }
    }
    [pscustomobject][ordered]@{ id = $Identity.Id; name = $Identity.Name; routes = $route.ToArray() }
}

function ConvertTo-PrivateEndpointItem {
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][object]$Row,
        [Parameter(Mandatory)][pscustomobject]$Identity
    )

    # The type of the first target and the distinct group ids of both connection lists, and never the id or the name of a target.
    $connection = [System.Collections.Generic.List[object]]::new()
    foreach ($path in @('properties.privateLinkServiceConnections', 'properties.manualPrivateLinkServiceConnections')) {
        $list = Get-TopologyPath -InputObject $Row -Path $path
        if ($null -eq $list) { continue }
        if (-not (Test-RowList -Value $list)) { throw (Get-RowInvalidError -Message 'The connections of a private endpoint are not a list.') }
        foreach ($entry in $list) { $connection.Add($entry) }
    }
    $targetType = $null
    $group = [System.Collections.Generic.List[string]]::new()
    $seen = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
    foreach ($entry in $connection) {
        $serviceId = Get-TopologyPath -InputObject $entry -Path 'properties.privateLinkServiceId'
        if ($null -eq $targetType -and $serviceId -is [string]) { $targetType = Get-ResourceTargetType -ResourceId $serviceId }
        $groupId = ConvertTo-TextList -Value (Get-TopologyPath -InputObject $entry -Path 'properties.groupIds') -What 'groupIds'
        foreach ($item in $groupId) {
            if ($seen.Add($item)) { $group.Add($item) }
        }
    }
    [pscustomobject][ordered]@{
        id         = $Identity.Id
        name       = $Identity.Name
        subnetRef  = Get-LinkId -Value (Get-TopologyPath -InputObject $Row -Path 'properties.subnet.id')
        targetType = $targetType
        groupIds   = $group.ToArray()
    }
}

# The zones, each with the networks that its links name. A link row joins its zone by the id of the zone (the id of the
# link up to /virtualNetworkLinks/), without regard to case and never by a prefix; a link of a zone that is not in the
# list is dropped. The networks of a zone are ordered and listed once.
function ConvertTo-PrivateDnsZoneItem {
    [CmdletBinding()]
    param([Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Pair)

    $zone = [System.Collections.Generic.Dictionary[string, object]]::new([System.StringComparer]::OrdinalIgnoreCase)
    foreach ($entry in $Pair) {
        if ([string]::Equals($entry.Identity.Type, $script:ZoneType, [System.StringComparison]::OrdinalIgnoreCase)) {
            $zone[$entry.Identity.Id] = [pscustomobject]@{ Name = $entry.Identity.Name; Network = [System.Collections.Generic.List[string]]::new() }
        }
    }
    foreach ($entry in $Pair) {
        if ([string]::Equals($entry.Identity.Type, $script:ZoneType, [System.StringComparison]::OrdinalIgnoreCase)) { continue }
        $position = $entry.Identity.Id.LastIndexOf($script:ZoneLinkMarker, [System.StringComparison]::OrdinalIgnoreCase)
        if ($position -lt 1) { continue }
        $zoneId = $entry.Identity.Id.Substring(0, $position)
        if (-not $zone.ContainsKey($zoneId)) { continue }
        $network = Get-LinkId -Value (Get-TopologyPath -InputObject $entry.Row -Path 'properties.virtualNetwork.id')
        if ($null -ne $network) { $zone[$zoneId].Network.Add($network) }
    }
    $item = [System.Collections.Generic.List[object]]::new()
    foreach ($value in $zone.Values) {
        $item.Add([pscustomobject][ordered]@{ name = $value.Name; linkedNetworkRefs = (Get-SortedTextList -Text $value.Network) })
    }
    , $item.ToArray()
}

function ConvertTo-IdentityItem {
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([Parameter(Mandatory)][pscustomobject]$Identity)

    # The client id, the principal id and the tenant id of an identity are never read.
    [pscustomobject][ordered]@{ id = $Identity.Id; name = $Identity.Name; kind = 'userAssigned' }
}

function ConvertTo-NicItem {
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][object]$Row,
        [Parameter(Mandatory)][pscustomobject]$Identity
    )

    # No address, private or public, is kept: only the first subnet and whether an IP configuration links a public address.
    $subnetRef = $null
    $hasPublicAddress = $false
    $config = Get-TopologyPath -InputObject $Row -Path $script:IpConfigPath
    if ($null -ne $config) {
        if (-not (Test-RowList -Value $config)) { throw (Get-RowInvalidError -Message 'The IP configurations of a network interface are not a list.') }
        foreach ($entry in $config) {
            $subnet = Get-LinkId -Value (Get-TopologyPath -InputObject $entry -Path 'properties.subnet.id')
            if ($null -eq $subnetRef -and $null -ne $subnet) { $subnetRef = $subnet }
            $public = Get-TopologyPath -InputObject $entry -Path 'properties.publicIPAddress.id'
            if ($public -is [string] -and $public.Length -gt 0) { $hasPublicAddress = $true }
        }
    }
    [pscustomobject][ordered]@{
        id               = $Identity.Id
        name             = $Identity.Name
        subnetRef        = $subnetRef
        hasPublicAddress = $hasPublicAddress
        vmRef            = Get-LinkId -Value (Get-TopologyPath -InputObject $Row -Path 'properties.virtualMachine.id')
    }
}

function ConvertTo-VmItem {
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][object]$Row,
        [Parameter(Mandatory)][pscustomobject]$Identity
    )

    # The family comes from the type of the OS disk, compared by ordinal order: a name with a zero-width character is not linux.
    $osType = Get-TopologyPath -InputObject $Row -Path 'properties.storageProfile.osDisk.osType'
    $family = $null
    if ($osType -is [string]) {
        if ([string]::Equals($osType, 'Linux', [System.StringComparison]::OrdinalIgnoreCase)) { $family = 'linux' }
        elseif ([string]::Equals($osType, 'Windows', [System.StringComparison]::OrdinalIgnoreCase)) { $family = 'windows' }
    }
    $size = Get-TopologyPath -InputObject $Row -Path 'properties.hardwareProfile.vmSize'
    if ($null -eq $family -or $size -isnot [string] -or $size.Length -eq 0) { throw (Get-RowInvalidError -Message 'A virtual machine has no known OS type or no size.') }
    $securityType = Get-TopologyPath -InputObject $Row -Path 'properties.securityProfile.securityType'
    if ($null -ne $securityType -and $securityType -isnot [string]) { throw (Get-RowInvalidError -Message 'The security type of a virtual machine is not a text.') }
    [pscustomobject][ordered]@{
        id           = $Identity.Id
        name         = $Identity.Name
        osFamily     = $family
        size         = $size
        securityType = $securityType
        zones        = ConvertTo-TextList -Value (Get-TopologyMember -InputObject $Row -Name 'zones') -What 'zones'
    }
}

# The ordered items of one kind. A row of another type than the kind (a disk in the answer of the machine query) is not an
# item of the kind and is left out; a row that is no row at all is refused.
function ConvertTo-KindItem {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Kind,
        [Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Row
    )

    $item = [System.Collections.Generic.List[object]]::new()
    $zone = [System.Collections.Generic.List[object]]::new()
    foreach ($entry in $Row) {
        $identity = Get-RowIdentity -Row $entry -Kind $Kind
        if (-not (Test-RowType -Kind $Kind -Type $identity.Type)) { continue }
        switch ($Kind) {
            'networks' { $item.Add((ConvertTo-NetworkItem -Row $entry -Identity $identity)) }
            'securityGroups' { $item.Add((ConvertTo-SecurityGroupItem -Row $entry -Identity $identity)) }
            'routeTables' { $item.Add((ConvertTo-RouteTableItem -Row $entry -Identity $identity)) }
            'privateEndpoints' { $item.Add((ConvertTo-PrivateEndpointItem -Row $entry -Identity $identity)) }
            'privateDnsZones' { $zone.Add([pscustomobject]@{ Row = $entry; Identity = $identity }) }
            'identities' { $item.Add((ConvertTo-IdentityItem -Identity $identity)) }
            'nics' { $item.Add((ConvertTo-NicItem -Row $entry -Identity $identity)) }
            'compute' { $item.Add((ConvertTo-VmItem -Row $entry -Identity $identity)) }
        }
    }
    if ([string]::Equals($Kind, 'privateDnsZones', [System.StringComparison]::Ordinal)) {
        $zoneItem = ConvertTo-PrivateDnsZoneItem -Pair $zone.ToArray()
        return Get-SortedTopologyItem -Item $zoneItem -Key 'name'
    }
    Get-SortedTopologyItem -Item $item.ToArray() -Key 'id'
}

function ConvertTo-SourceTopology {
    <#
    .SYNOPSIS
        Maps the rows that Resource Graph answered into the SourceTopology document. Pure: no I/O, no clock.

    .PARAMETER Rows
        A dictionary with the key group (the row of the source group: name and location) and, for each kind that was read,
        the key of the kind (networks, securityGroups, routeTables, privateEndpoints, privateDnsZones, identities, nics,
        compute) with the list of its rows. A key of any other name is refused, and a kind that is not there is an empty list.

    .PARAMETER CapturedAtUtc
        The time of the capture, of the kind Utc. It is written in whole seconds with the letter Z.

    .PARAMETER MaxItems
        The cap that applied to each query, 1 to 2000, written to limits.maxItems.

    .PARAMETER Truncated
        The kinds whose query was cut at the cap; limits.truncated names them, once each, in the order of the kinds.

    .OUTPUTS
        A [pscustomobject] with schemaVersion, capturedAtUtc, source, the eight lists and limits. A row that is not a row
        raises an error with the id TopologyRowInvalid, whose message names the kind and never a value.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][System.Collections.IDictionary]$Rows,
        [Parameter(Mandatory)][datetime]$CapturedAtUtc,
        [ValidateRange(1, 2000)][int]$MaxItems = 500,
        [string[]]$Truncated = @()
    )

    foreach ($key in $Rows.Keys) {
        if (-not $script:RowKeySet.Contains([string]$key)) { throw [System.ArgumentException]::new('Rows holds a key that is neither group nor a kind of the topology.', 'Rows') }
    }
    foreach ($kind in $Truncated) {
        if (-not $script:KindSet.Contains($kind)) { throw [System.ArgumentException]::new('Truncated names a kind that does not exist.', 'Truncated') }
    }
    if ($CapturedAtUtc.Kind -ne [System.DateTimeKind]::Utc) { throw [System.ArgumentException]::new('CapturedAtUtc must be a time of the kind Utc.', 'CapturedAtUtc') }

    $groupValue = $null
    if ($Rows.Contains('group')) { $groupValue = $Rows['group'] }
    $groupList = Get-RowList -Value $groupValue
    if ($groupList.Count -eq 0) { throw (Get-RowInvalidError -Message 'The row of the source group is missing.') }
    $groupName = Get-TopologyMember -InputObject $groupList[0] -Name 'name'
    $region = Get-TopologyMember -InputObject $groupList[0] -Name 'location'
    foreach ($text in @($groupName, $region)) {
        if ($text -isnot [string] -or $text.Length -eq 0) { throw (Get-RowInvalidError -Message 'The row of the source group has no name or no location.') }
    }

    $item = @{}
    foreach ($kind in $script:Kind) {
        $value = $null
        if ($Rows.Contains($kind)) { $value = $Rows[$kind] }
        $item[$kind] = ConvertTo-KindItem -Kind $kind -Row (Get-RowList -Value $value)
    }
    $cut = [System.Collections.Generic.HashSet[string]]::new([string[]]$Truncated, [System.StringComparer]::Ordinal)
    $truncatedKind = [System.Collections.Generic.List[string]]::new()
    foreach ($kind in $script:Kind) {
        if ($cut.Contains($kind)) { $truncatedKind.Add($kind) }
    }

    [pscustomobject][ordered]@{
        schemaVersion    = 1
        capturedAtUtc    = $CapturedAtUtc.ToString("yyyy-MM-dd'T'HH:mm:ss'Z'", [System.Globalization.CultureInfo]::InvariantCulture)
        source           = [pscustomobject][ordered]@{ resourceGroup = $groupName; region = $region }
        networks         = $item['networks']
        securityGroups   = $item['securityGroups']
        routeTables      = $item['routeTables']
        privateEndpoints = $item['privateEndpoints']
        privateDnsZones  = $item['privateDnsZones']
        identities       = $item['identities']
        nics             = $item['nics']
        compute          = $item['compute']
        limits           = [pscustomobject][ordered]@{ maxItems = $MaxItems; truncated = $truncatedKind.ToArray() }
    }
}

#endregion

#region The reader

function Test-DeadlinePassed {
    [CmdletBinding()]
    [OutputType([bool])]
    param([Parameter(Mandatory)][pscustomobject]$Context)

    $deadline = Get-TopologyMember -InputObject $Context -Name 'DeadlineUtc'
    if ($deadline -isnot [datetime]) { return $false }
    [datetime]::UtcNow -ge $deadline.ToUniversalTime()
}

function Get-TopologyResult {
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][ValidateSet('complete', 'partial', 'unavailable')][string]$State,
        [string]$Reason,
        [string]$Detail,
        [AllowNull()][object]$Topology,
        [int]$Queries = 0,
        [string[]]$Truncated = @(),
        [string[]]$Problem = @(),
        [string[]]$Kind = @()
    )

    $reasonValue = $null
    if (-not [string]::IsNullOrEmpty($Reason)) { $reasonValue = $Reason }
    $detailValue = $null
    if (-not [string]::IsNullOrEmpty($Detail)) { $detailValue = $Detail }
    [pscustomobject][ordered]@{ State = $State; Reason = $reasonValue; Detail = $detailValue; Topology = $Topology; Queries = $Queries; Truncated = $Truncated; Problem = $Problem; Kind = $Kind }
}

# The settings of the run: the options of the descriptor, checked by name (case-sensitive), type and range. A problem is a
# short token and never the value that was given.
function Resolve-TopologySetting {
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([AllowNull()][System.Collections.IDictionary]$Options)

    $setting = [pscustomobject]@{ Problem = $null; MaxItems = $script:DefaultMaxItems; IncludeCompute = $true; Group = [string[]]@() }
    if ($null -eq $Options) { return $setting }
    foreach ($key in $Options.Keys) {
        if ($key -isnot [string] -or -not $script:OptionSet.Contains($key)) { $setting.Problem = 'unknown-option'; return $setting }
    }
    if ($Options.Contains('maxItems')) {
        $value = $Options['maxItems']
        if (($value -isnot [int] -and $value -isnot [long]) -or $value -lt 1 -or $value -gt $script:MaxItemsLimit) { $setting.Problem = 'max-items-option'; return $setting }
        $setting.MaxItems = [int]$value
    }
    if ($Options.Contains('includeCompute')) {
        $value = $Options['includeCompute']
        if ($value -isnot [bool]) { $setting.Problem = 'include-compute-option'; return $setting }
        $setting.IncludeCompute = $value
    }
    if ($Options.Contains('sourceResourceGroups')) {
        $value = $Options['sourceResourceGroups']
        if (-not (Test-RowList -Value $value)) { $setting.Problem = 'source-groups-option'; return $setting }
        $list = @($value)
        if ($list.Count -gt 1) { $setting.Problem = 'more-than-one-group'; return $setting }
        if ($list.Count -eq 1) {
            if (-not (Test-GroupName -Name $list[0])) { $setting.Problem = 'group-name'; return $setting }
            $setting.Group = [string[]]@($list[0])
        }
    }
    $setting
}

# The source group: the option, then spec.source.production of the manifest, then the source group of the context. A value
# that is there and is not a group name is a problem; there is no fall back to the next source.
function Resolve-SourceGroup {
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][pscustomobject]$Context,
        [Parameter(Mandatory)][pscustomobject]$Setting
    )

    if ($Setting.Group.Count -eq 1) { return [pscustomobject]@{ Problem = $null; Name = $Setting.Group[0] } }
    $production = Get-TopologyPath -InputObject $Context -Path 'Manifest.spec.source.production'
    if ($null -ne $production) {
        if (Test-GroupName -Name $production) { return [pscustomobject]@{ Problem = $null; Name = $production } }
        return [pscustomobject]@{ Problem = 'manifest-group'; Name = $null }
    }
    $cell = Get-TopologyMember -InputObject $Context -Name 'SourceCellRg'
    if ($null -eq $cell) { return [pscustomobject]@{ Problem = 'no-source-group'; Name = $null } }
    if (Test-GroupName -Name $cell) { return [pscustomobject]@{ Problem = $null; Name = $cell } }
    [pscustomobject]@{ Problem = 'group-name'; Name = $null }
}

# The HTTP status of a failure of the Azure door, or null when it has none.
function Get-FailureCode {
    [CmdletBinding()]
    param([Parameter(Mandatory)][System.Management.Automation.ErrorRecord]$ErrorRecord)

    $exception = $ErrorRecord.Exception
    while ($null -ne $exception) {
        if ($exception -is [ScanAzRestFailed]) {
            $number = 0
            if ($null -ne $exception.StatusCode -and [int]::TryParse([string]$exception.StatusCode, [System.Globalization.NumberStyles]::None, [System.Globalization.CultureInfo]::InvariantCulture, [ref]$number)) { return $number }
            return $null
        }
        $exception = $exception.InnerException
    }
    $null
}

function Get-ReadFailure {
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][string]$Reason,
        [Parameter(Mandatory)][string]$Detail,
        [bool]$Role = $false
    )

    [pscustomobject]@{ Failed = $true; Reason = $Reason; Detail = $Detail; Role = $Role; Row = @(); Cut = $false }
}

# What a failure of the door means: a passed deadline is timeout, and everything else is topology-unreadable (a 401 or a
# 403 is also marked as a role problem, which only the preflight reports as such).
function Get-FailureKind {
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([Parameter(Mandatory)][System.Management.Automation.ErrorRecord]$ErrorRecord)

    $exception = $ErrorRecord.Exception
    while ($null -ne $exception) {
        if ($exception -is [ScanDeadlineExceeded]) { return Get-ReadFailure -Reason 'timeout' -Detail 'deadline' }
        if ($exception -is [ScanAzRestRefused]) { return Get-ReadFailure -Reason 'topology-unreadable' -Detail 'refused' }
        $exception = $exception.InnerException
    }
    $code = Get-FailureCode -ErrorRecord $ErrorRecord
    if ($null -eq $code) { return Get-ReadFailure -Reason 'topology-unreadable' -Detail 'unexpected' }
    Get-ReadFailure -Reason 'topology-unreadable' -Detail ('http-' + $code.ToString([System.Globalization.CultureInfo]::InvariantCulture)) -Role ($code -eq 401 -or $code -eq 403)
}

# One query, with the retry of the reader: an HTTP 429 is tried again, up to three attempts and with one and then two
# seconds between them; every other failure goes straight to the caller, and so does a passed deadline.
function Invoke-TopologyQuery {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][pscustomobject]$Context,
        [Parameter(Mandatory)][string]$Query,
        [Parameter(Mandatory)][int]$PageSize,
        [Parameter(Mandatory)][int]$MaxPages,
        [Parameter(Mandatory)][pscustomobject]$State,
        [Parameter(Mandatory)][scriptblock]$Sleeper
    )

    for ($attempt = 1; $attempt -le $script:RetryAttempts; $attempt++) {
        $State.Queries++
        try {
            return Invoke-ScanAzGraph -Context $Context -Query $Query -PageSize $PageSize -MaxPages $MaxPages
        }
        catch {
            $code = Get-FailureCode -ErrorRecord $_
            if ($code -ne 429 -or $attempt -ge $script:RetryAttempts) { throw }
            & $Sleeper $script:RetryDelaySeconds[$attempt - 1]
            if (Test-DeadlinePassed -Context $Context) { throw [ScanDeadlineExceeded]::new('The deadline passed while the query waited to be tried again.') }
        }
    }
}

# One kind: the query, cut at the cap. It never throws: a failure comes back as Failed with the reason of the stage. The
# wrapper answers a passed deadline with the rows so far and Truncated, and that is a timeout and never a cut kind.
function Read-TopologyKind {
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][pscustomobject]$Context,
        [Parameter(Mandatory)][string]$Query,
        [Parameter(Mandatory)][int]$Cap,
        [Parameter(Mandatory)][pscustomobject]$State,
        [Parameter(Mandatory)][scriptblock]$Sleeper
    )

    if (Test-DeadlinePassed -Context $Context) { return Get-ReadFailure -Reason 'timeout' -Detail 'deadline' }
    $pageSize = [System.Math]::Min($Cap, $script:PageSizeLimit)
    $pageCount = [int][System.Math]::Floor(($Cap + $pageSize - 1) / [double]$pageSize)
    try {
        $answer = Invoke-TopologyQuery -Context $Context -Query $Query -PageSize $pageSize -MaxPages $pageCount -State $State -Sleeper $Sleeper
    }
    catch {
        return Get-FailureKind -ErrorRecord $_
    }
    $row = Get-RowList -Value (Get-TopologyMember -InputObject $answer -Name 'Rows')
    $cut = (Get-TopologyMember -InputObject $answer -Name 'Truncated') -eq $true
    if ($cut -and (Test-DeadlinePassed -Context $Context)) { return Get-ReadFailure -Reason 'timeout' -Detail 'deadline' }
    if ($row.Count -gt $Cap) {
        $row = @($row[0..($Cap - 1)])
        $cut = $true
    }
    [pscustomobject]@{ Failed = $false; Reason = $null; Detail = $null; Role = $false; Row = $row; Cut = $cut }
}

function Find-GroupRow {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Row,
        [Parameter(Mandatory)][string]$Name
    )

    foreach ($entry in $Row) {
        $found = Get-TopologyMember -InputObject $entry -Name 'name'
        if ($found -is [string] -and [string]::Equals($found, $Name, [System.StringComparison]::OrdinalIgnoreCase)) { return $entry }
    }
    $null
}

function Get-SourceTopology {
    <#
    .SYNOPSIS
        Reads the topology of one source resource group through Resource Graph, and returns it with the state of the read.

    .DESCRIPTION
        The group is the first of: Options.sourceResourceGroups (at most one name), spec.source.production of the manifest
        of the context, the source group of the context. The nine queries run in order (the group, then the eight kinds;
        includeCompute false leaves out the network interfaces and the machines), each cut at maxItems rows. Nothing is
        written, and the source is never changed: a query is the only thing that is sent.

        State: complete; partial with Reason max-items (a kind held more rows than the cap, named in Truncated, and the
        document says so in limits.truncated); unavailable with Reason customer-config (an option or the group name is
        wrong, Detail says which, and no query was sent), source-not-found (the group has no row), topology-unreadable (a
        query failed, a row is not a row, or the document breaks the schema) or timeout (the deadline of the context
        passed; never a partial document). A 403 is not retried; an HTTP 429 is, up to three attempts.

        With -Preflight only the options, the deadline and the one query of the group run: State complete means that the
        source group can be read, a 401 or a 403 is Reason role, and no topology is built.

    .PARAMETER Context
        The stage context: SubscriptionId, SourceCellRg, Manifest and DeadlineUtc are read.

    .PARAMETER Options
        sourceResourceGroups (a list of at most one group name), maxItems (a whole number, 1 to 2000, default 500) and
        includeCompute (a boolean, default true). An option of another name, in any letter case, is customer-config.

    .PARAMETER Sleeper
        The wait between two attempts of a 429, called with the seconds. The default is a real wait.

    .OUTPUTS
        A [pscustomobject] with State, Reason, Detail, Topology (null unless complete or partial), Queries (the attempts
        that were sent, retries included), Truncated (the cut kinds, in the order of the kinds), Kind (the kinds that were
        read, in order, when complete or partial: eight, or six with includeCompute false) and Problem (the messages of
        the validator when Detail is schema, empty otherwise). Detail is a short token that names no value: unknown-option,
        max-items-option, include-compute-option, source-groups-option, more-than-one-group, group-name, manifest-group,
        no-source-group, deadline, refused, unexpected, http-NNN, row-invalid or schema.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][pscustomobject]$Context,
        [System.Collections.IDictionary]$Options = @{},
        [switch]$Preflight,
        [scriptblock]$Sleeper = { param([double]$Seconds) Start-Sleep -Seconds $Seconds }
    )

    $setting = Resolve-TopologySetting -Options $Options
    if ($null -ne $setting.Problem) { return Get-TopologyResult -State unavailable -Reason customer-config -Detail $setting.Problem }
    $group = Resolve-SourceGroup -Context $Context -Setting $setting
    if ($null -ne $group.Problem) { return Get-TopologyResult -State unavailable -Reason customer-config -Detail $group.Problem }
    if (Test-DeadlinePassed -Context $Context) { return Get-TopologyResult -State unavailable -Reason timeout -Detail deadline }

    $state = [pscustomobject]@{ Queries = 0 }
    $read = Read-TopologyKind -Context $Context -Query $script:QueryGroup.Replace('{group}', $group.Name) -Cap $script:GroupQueryCap -State $state -Sleeper $Sleeper
    if ($read.Failed) {
        $reason = $read.Reason
        if ($Preflight -and $read.Role) { $reason = 'role' }
        return Get-TopologyResult -State unavailable -Reason $reason -Detail $read.Detail -Queries $state.Queries
    }
    $groupRow = Find-GroupRow -Row $read.Row -Name $group.Name
    if ($null -eq $groupRow) { return Get-TopologyResult -State unavailable -Reason source-not-found -Queries $state.Queries }
    if ($Preflight) { return Get-TopologyResult -State complete -Queries $state.Queries }

    $rowOf = @{ group = @($groupRow) }
    $cutKind = [System.Collections.Generic.List[string]]::new()
    $readKind = [System.Collections.Generic.List[string]]::new()
    foreach ($kind in $script:Kind) {
        if (-not $setting.IncludeCompute -and $script:ComputeKind -contains $kind) { continue }
        $read = Read-TopologyKind -Context $Context -Query $script:KindQuery[$kind].Replace('{group}', $group.Name) -Cap $setting.MaxItems -State $state -Sleeper $Sleeper
        if ($read.Failed) { return Get-TopologyResult -State unavailable -Reason $read.Reason -Detail $read.Detail -Queries $state.Queries }
        $rowOf[$kind] = $read.Row
        $readKind.Add($kind)
        if ($read.Cut) { $cutKind.Add($kind) }
    }

    try {
        $topology = ConvertTo-SourceTopology -Rows $rowOf -CapturedAtUtc ([datetime]::UtcNow) -MaxItems $setting.MaxItems -Truncated $cutKind.ToArray()
    }
    catch {
        if ([string]::Equals($_.FullyQualifiedErrorId, 'TopologyRowInvalid', [System.StringComparison]::Ordinal)) {
            return Get-TopologyResult -State unavailable -Reason topology-unreadable -Detail row-invalid -Queries $state.Queries
        }
        throw
    }
    $verdict = Test-SourceTopology -Topology $topology
    if (-not $verdict.Valid) { return Get-TopologyResult -State unavailable -Reason topology-unreadable -Detail schema -Queries $state.Queries -Problem $verdict.Errors }
    if ($cutKind.Count -gt 0) { return Get-TopologyResult -State partial -Reason max-items -Topology $topology -Queries $state.Queries -Truncated $cutKind.ToArray() -Kind $readKind.ToArray() }
    Get-TopologyResult -State complete -Topology $topology -Queries $state.Queries -Kind $readKind.ToArray()
}

#endregion

#region The validator and the digest

function Get-SchemaInvalidError {
    [CmdletBinding()]
    [OutputType([System.Management.Automation.ErrorRecord])]
    param([Parameter(Mandatory)][string]$Message)

    [System.Management.Automation.ErrorRecord]::new([System.InvalidOperationException]::new($Message), 'SourceTopologySchemaInvalid', [System.Management.Automation.ErrorCategory]::InvalidData, $null)
}

# The text of the schema, once it has been checked: a verdict of a schema that accepts everything would be wrong for every
# document, so a schema that accepts {} (or that cannot be read) is refused. The check is cached by the hash of the text.
function Get-TopologySchemaText {
    [CmdletBinding()]
    [OutputType([string])]
    param()

    if (-not [System.IO.File]::Exists($script:SchemaPath)) { throw (Get-SchemaInvalidError -Message 'The source-topology schema is missing.') }
    $text = [System.IO.File]::ReadAllText($script:SchemaPath)
    $hash = [System.Convert]::ToHexString([System.Security.Cryptography.SHA256]::HashData([System.Text.Encoding]::UTF8.GetBytes($text)))
    if (-not [string]::Equals($hash, $script:SchemaChecked, [System.StringComparison]::Ordinal)) {
        $acceptsEmpty = $true
        try { $acceptsEmpty = [bool]('{}' | Test-Json -Schema $text -ErrorAction SilentlyContinue) }
        catch { throw (Get-SchemaInvalidError -Message 'The source-topology schema cannot be used.') }
        if ($acceptsEmpty) { throw (Get-SchemaInvalidError -Message 'The source-topology schema accepts an empty object: it is not the schema.') }
        $script:MemberNamePattern = Get-MemberNamePattern -SchemaText $text
        $script:SchemaChecked = $hash
    }
    $text
}

# The deny pattern of the member names, read from the schema (memberName.not.pattern) so that the schema stays the one place
# that holds it. Test-Json says nothing of a violation of "not", so the validator finds the place of such a member itself.
function Get-MemberNamePattern {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$SchemaText)

    $root = [System.Text.Json.Nodes.JsonNode]::Parse($SchemaText)
    $node = $root
    foreach ($step in @('$defs', 'memberName', 'not', 'pattern')) {
        if ($node -isnot [System.Text.Json.Nodes.JsonObject]) { return $null }
        $node = $node[$step]
    }
    if ($node -isnot [System.Text.Json.Nodes.JsonValue]) { return $null }
    $node.ToString()
}

function Find-SecretMember {
    [CmdletBinding()]
    param(
        [AllowNull()][System.Text.Json.Nodes.JsonNode]$Node,
        [Parameter(Mandatory)][string]$Pattern,
        [Parameter(Mandatory)][AllowEmptyString()][string]$Place,
        [Parameter(Mandatory)][AllowEmptyCollection()][System.Collections.Generic.List[string]]$Found
    )

    if ($Node -is [System.Text.Json.Nodes.JsonObject]) {
        foreach ($pair in $Node) {
            $child = $Place + '/' + $pair.Key
            if ([regex]::IsMatch($pair.Key, $Pattern, [System.Text.RegularExpressions.RegexOptions]::CultureInvariant)) { $Found.Add($child) }
            Find-SecretMember -Node $pair.Value -Pattern $Pattern -Place $child -Found $Found
        }
    }
    elseif ($Node -is [System.Text.Json.Nodes.JsonArray]) {
        $index = 0
        foreach ($item in $Node) {
            Find-SecretMember -Node $item -Pattern $Pattern -Place ($Place + '/' + $index.ToString([System.Globalization.CultureInfo]::InvariantCulture)) -Found $Found
            $index++
        }
    }
}

# The JSON text of a document, from an object, from text or from a file. An object is written by this function and not by
# ConvertTo-Json, so that a [datetime] is written in UTC with the letter Z whatever its kind.
function Add-TopologyJson {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][System.Text.StringBuilder]$Builder,
        [AllowNull()][object]$Value,
        [Parameter(Mandatory)][int]$Depth
    )

    if ($Depth -gt 32) { throw [System.InvalidOperationException]::new('The document is nested too deeply.') }
    if ($null -eq $Value) { $null = $Builder.Append('null') }
    elseif ($Value -is [bool]) { $null = $Builder.Append($(if ($Value) { 'true' } else { 'false' })) }
    elseif ($Value -is [string]) { $null = $Builder.Append([System.Text.Json.Nodes.JsonValue]::Create($Value).ToJsonString()) }
    elseif ($Value -is [datetime]) { $null = $Builder.Append('"' + (Format-TopologyTime -Time $Value) + '"') }
    elseif ($Value -is [ValueType]) { $null = $Builder.Append([System.Convert]::ToString($Value, [System.Globalization.CultureInfo]::InvariantCulture)) }
    elseif ($Value -is [System.Collections.IDictionary]) {
        $null = $Builder.Append('{')
        $first = $true
        foreach ($key in $Value.Keys) {
            if (-not $first) { $null = $Builder.Append(',') }
            $first = $false
            $null = $Builder.Append([System.Text.Json.Nodes.JsonValue]::Create([string]$key).ToJsonString()).Append(':')
            Add-TopologyJson -Builder $Builder -Value $Value[$key] -Depth ($Depth + 1)
        }
        $null = $Builder.Append('}')
    }
    elseif ($Value -is [System.Collections.IEnumerable]) {
        $null = $Builder.Append('[')
        $first = $true
        foreach ($item in $Value) {
            if (-not $first) { $null = $Builder.Append(',') }
            $first = $false
            Add-TopologyJson -Builder $Builder -Value $item -Depth ($Depth + 1)
        }
        $null = $Builder.Append(']')
    }
    else {
        $null = $Builder.Append('{')
        $first = $true
        foreach ($property in $Value.PSObject.Properties) {
            if (-not $first) { $null = $Builder.Append(',') }
            $first = $false
            $null = $Builder.Append([System.Text.Json.Nodes.JsonValue]::Create($property.Name).ToJsonString()).Append(':')
            Add-TopologyJson -Builder $Builder -Value $property.Value -Depth ($Depth + 1)
        }
        $null = $Builder.Append('}')
    }
}

function Format-TopologyTime {
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][datetime]$Time)

    $utc = $Time
    if ($Time.Kind -eq [System.DateTimeKind]::Local) { $utc = $Time.ToUniversalTime() }
    elseif ($Time.Kind -eq [System.DateTimeKind]::Unspecified) { $utc = [datetime]::SpecifyKind($Time, [System.DateTimeKind]::Utc) }
    $utc.ToString("yyyy-MM-dd'T'HH:mm:ss.FFFFFFF'Z'", [System.Globalization.CultureInfo]::InvariantCulture)
}

function Get-TopologyText {
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)][ValidateSet('Topology', 'Json', 'Path')][string]$Source,
        [AllowNull()][object]$Value
    )

    if ([string]::Equals($Source, 'Json', [System.StringComparison]::Ordinal)) { return [string]$Value }
    if ([string]::Equals($Source, 'Path', [System.StringComparison]::Ordinal)) {
        return [System.IO.File]::ReadAllText($ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath([string]$Value))
    }
    $builder = [System.Text.StringBuilder]::new()
    Add-TopologyJson -Builder $builder -Value $Value -Depth 0
    $builder.ToString()
}

function Get-ValidationResult {
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([AllowEmptyCollection()][string[]]$Problem = @())

    [pscustomobject][ordered]@{ Valid = ($Problem.Count -eq 0); Errors = $Problem }
}

# capturedAtUtc has the shape that the schema gives and must also be a date and a time that exist (Test-Json does not assert
# the format, so 2026-02-30 passes the pattern).
function Test-CapturedAt {
    [CmdletBinding()]
    [OutputType([bool])]
    param([Parameter(Mandatory)][string]$Text)

    $root = [System.Text.Json.Nodes.JsonNode]::Parse($Text)
    if ($root -isnot [System.Text.Json.Nodes.JsonObject]) { return $true }
    $node = $root['capturedAtUtc']
    if ($node -isnot [System.Text.Json.Nodes.JsonValue]) { return $true }
    $stamp = $node.ToString()
    if ($stamp.Length -lt 19) { return $false }
    $parsed = [datetime]::MinValue
    [datetime]::TryParseExact($stamp.Substring(0, 19), "yyyy-MM-dd'T'HH:mm:ss", [System.Globalization.CultureInfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::None, [ref]$parsed)
}

function Test-SourceTopology {
    <#
    .SYNOPSIS
        Checks a SourceTopology document against its schema and the date of capturedAtUtc.

    .DESCRIPTION
        The document is an object (-Topology), JSON text (-Json) or a file (-Path). The verdict is the boolean of Test-Json
        (a violation of "not" has no message, so the messages alone cannot be trusted), plus the existence of the date.
        A value that is no document, text that is not JSON and a file that is not there are Valid false with an error, and
        never an exception. A schema that is missing or that accepts everything raises SourceTopologySchemaInvalid.

    .OUTPUTS
        A [pscustomobject] with Valid and Errors (a list of messages, empty when Valid).
    #>
    [CmdletBinding(DefaultParameterSetName = 'Topology')]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory, ParameterSetName = 'Topology')][AllowNull()][object]$Topology,
        [Parameter(Mandatory, ParameterSetName = 'Json')][AllowNull()][AllowEmptyString()][string]$Json,
        [Parameter(Mandatory, ParameterSetName = 'Path')][string]$Path
    )

    $schema = Get-TopologySchemaText
    $text = $null
    switch ($PSCmdlet.ParameterSetName) {
        'Json' { $text = $Json }
        'Path' {
            try { $text = Get-TopologyText -Source Path -Value $Path }
            catch { return Get-ValidationResult -Problem @('The file of the topology cannot be read.') }
        }
        default {
            if ($null -eq $Topology -or $Topology -is [string] -or $Topology -is [ValueType] -or ($Topology -is [System.Collections.IEnumerable] -and $Topology -isnot [System.Collections.IDictionary])) {
                return Get-ValidationResult -Problem @('The topology is not an object.')
            }
            try { $text = Get-TopologyText -Source Topology -Value $Topology }
            catch { return Get-ValidationResult -Problem @('The topology cannot be written as JSON.') }
        }
    }
    if ([string]::IsNullOrWhiteSpace($text)) { return Get-ValidationResult -Problem @('The document is empty.') }

    $verdict = $false
    $failure = $null
    try { $verdict = [bool]($text | Test-Json -Schema $schema -ErrorAction SilentlyContinue -ErrorVariable failure) }
    catch { return Get-ValidationResult -Problem @('The document could not be checked against the schema.') }
    if ($verdict) {
        if (Test-CapturedAt -Text $text) { return Get-ValidationResult }
        return Get-ValidationResult -Problem @('capturedAtUtc is not a date and a time that exist.')
    }
    $message = [System.Collections.Generic.List[string]]::new()
    foreach ($record in @($failure)) {
        if ($record -isnot [System.Management.Automation.ErrorRecord]) { continue }
        $detail = $record.ToString()
        if ($detail.Length -gt 300) { $detail = $detail.Substring(0, 300) }
        $message.Add($detail)
    }
    $root = $null
    try { $root = [System.Text.Json.Nodes.JsonNode]::Parse($text) }
    catch { $root = $null }
    if ($null -ne $root -and $null -ne $script:MemberNamePattern) {
        $found = [System.Collections.Generic.List[string]]::new()
        Find-SecretMember -Node $root -Pattern $script:MemberNamePattern -Place '' -Found $found
        foreach ($place in $found) { $message.Add("A member name that looks like a secret is not allowed, at $place") }
    }
    if ($message.Count -eq 0) { $message.Add('The document does not match the schema.') }
    Get-ValidationResult -Problem $message.ToArray()
}

function Add-CanonicalElement {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][System.Text.StringBuilder]$Builder,
        [Parameter(Mandatory)][System.Text.Json.JsonElement]$Element
    )

    switch ($Element.ValueKind.ToString()) {
        'Object' {
            $member = [System.Collections.Generic.Dictionary[string, System.Text.Json.JsonElement]]::new([System.StringComparer]::Ordinal)
            foreach ($property in $Element.EnumerateObject()) {
                if (-not $member.TryAdd($property.Name, $property.Value)) { throw [System.FormatException]::new('The document holds a member name twice.') }
            }
            $name = [System.Collections.Generic.List[string]]::new($member.Keys)
            $name.Sort([System.StringComparer]::Ordinal)
            $null = $Builder.Append('{')
            $first = $true
            foreach ($key in $name) {
                if (-not $first) { $null = $Builder.Append(',') }
                $first = $false
                $null = $Builder.Append([System.Text.Json.Nodes.JsonValue]::Create($key).ToJsonString()).Append(':')
                Add-CanonicalElement -Builder $Builder -Element $member[$key]
            }
            $null = $Builder.Append('}')
        }
        'Array' {
            $null = $Builder.Append('[')
            $first = $true
            foreach ($item in $Element.EnumerateArray()) {
                if (-not $first) { $null = $Builder.Append(',') }
                $first = $false
                Add-CanonicalElement -Builder $Builder -Element $item
            }
            $null = $Builder.Append(']')
        }
        'String' { $null = $Builder.Append([System.Text.Json.Nodes.JsonValue]::Create($Element.GetString()).ToJsonString()) }
        'Number' { $null = $Builder.Append($Element.GetRawText()) }
        'True' { $null = $Builder.Append('true') }
        'False' { $null = $Builder.Append('false') }
        'Null' { $null = $Builder.Append('null') }
        default { throw [System.FormatException]::new('The document holds a value that is not JSON.') }
    }
}

function Get-SourceTopologyDigest {
    <#
    .SYNOPSIS
        The SHA-256 of the canonical JSON of a SourceTopology document, in lower-case hexadecimal.

    .DESCRIPTION
        The canonical form has the members of every object in ordinal order, no white space, strings written the same way
        whether the input escaped a character or not, and numbers as they were written. capturedAtUtc is part of the document,
        so two captures of one estate have two digests. The document is an object (-Topology), JSON text (-Json) or a file
        (-Path). Text that is not JSON, a file that is not there and a member name that is there twice raise an error.
    #>
    [CmdletBinding(DefaultParameterSetName = 'Topology')]
    [OutputType([string])]
    param(
        [Parameter(Mandatory, ParameterSetName = 'Topology')][ValidateNotNull()][object]$Topology,
        [Parameter(Mandatory, ParameterSetName = 'Json')][ValidateNotNullOrEmpty()][string]$Json,
        [Parameter(Mandatory, ParameterSetName = 'Path')][ValidateNotNullOrEmpty()][string]$Path
    )

    $source = $PSCmdlet.ParameterSetName
    $value = $Topology
    if ([string]::Equals($source, 'Json', [System.StringComparison]::Ordinal)) { $value = $Json }
    elseif ([string]::Equals($source, 'Path', [System.StringComparison]::Ordinal)) { $value = $Path }
    $text = Get-TopologyText -Source $source -Value $value

    $document = [System.Text.Json.JsonDocument]::Parse($text, [System.Text.Json.JsonDocumentOptions]::new())
    try {
        $builder = [System.Text.StringBuilder]::new()
        Add-CanonicalElement -Builder $builder -Element $document.RootElement
        $canonical = $builder.ToString()
    }
    finally { $document.Dispose() }
    [System.Convert]::ToHexString([System.Security.Cryptography.SHA256]::HashData([System.Text.Encoding]::UTF8.GetBytes($canonical))).ToLowerInvariant()
}

#endregion

Export-ModuleMember -Function @('ConvertTo-SourceTopology', 'Get-SourceTopology', 'Get-SourceTopologyDigest', 'Test-SourceTopology')
