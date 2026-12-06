#Requires -Version 7.4

<#
.SYNOPSIS
    The drift engine of the twin-fidelity build: the semantic difference between the source resource group and the twin resource group, scored per the drift specification.

.DESCRIPTION
    A read-only engine. It reads Azure only through Invoke-ScanAzGraph (ScanQuery.psm1, the one Azure door of the scan foundation), with fixed Resource Graph queries (the group, the
    resources, the role assignments and the policy states of a group), compares the controls of the two sides after the twin plan has said what differs on purpose, scores the
    difference and applies the thresholds. It starts no process, sends nothing but those queries, never writes to Azure and writes no file: the caller keeps the result.

        Get-DriftSeverity -Percent <double or null> [-WarnPercent 20] [-CriticalPercent 50]
            ok, warn, critical or unknown (null). Judged on the percentage rounded to 4 decimals, so a displayed 20 is ok.

        Read-DriftPlan -Path <string>
            The one reader of the twin plan: { GroupName, Allowance[], ExpectedName[] }. Allowance items carry Origin (omitted, substituted, added), Kind, Ref, Reason, From and To;
            ExpectedName items carry Type and Name (what the plan builds). It reads by property name only and throws a typed error (DriftPlanMissing, DriftPlanInvalid).

        ConvertTo-ControlSet (-Row <object[]> -Group <string> [-IgnoredField <string[]>] | -Topology <object>)
            The controls of one side: { Group, Control[], Resource[] }. A control is one comparable fact (a network's address spaces, a subnet's prefixes, delegations and links, one
            security rule, one route, a zone link, a machine size, a disk's encryption type, a storage account's key source, one mandatory tag...). Both sides are normalized the same
            way: the ignored fields are dropped at any depth, text is compared ignoring case (a tag value excepted) and arrays are sorted, so order never counts.

        Get-TwinDriftScore -Source <set> -Twin <set> -Plan <plan> [-ProfileId] [-Category] [-Weight] [-WarnPercent] [-CriticalPercent] [-Basis] [-IgnoredTagValue] [-Unknown]
            [-SourceAbsent] [-Skipped]
            Pure over two control sets and the plan: { State, Score, Severity, Category[], Allowance[] } in the members of the TwinDriftResult schema.

        Read-DriftSide / Invoke-DriftReadWithBackoff
            One Resource Graph table read of one group, and the retry of the engine (HTTP 429 only, three attempts, one and then two seconds, an injectable sleeper).

        Invoke-DriftEngine -Context <pscustomobject> [-Options <IDictionary>] [-Preflight]
            The whole run: the options, the groups, the plan, the reads, the convergence poll, the score. Returns { State, Reason, Detail, Drift, Queries }.

        Test-TwinDriftResult (-Result | -Json | -Path) and New-DriftFinding -Drift
            The schema check of a result, and the one finding of a warn or critical result.

    unknown is never 0: a side or a category that cannot be read is unknown and the score covers the comparable categories with lowerBound true; when nothing can be compared the state
    is unknown and the score is null.

    The module is ASCII, holds no GUID literal and exports nine functions.
#>

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

# Plain imports, no -Force: a test that mocks a command in the scope of a shared module keeps its mock.
Import-Module (Join-Path $PSScriptRoot 'ScanJson.psm1')
Import-Module (Join-Path $PSScriptRoot 'ScanEngine.Common.psm1')
Import-Module (Join-Path $PSScriptRoot 'ScanQuery.psm1')
Import-Module (Join-Path $PSScriptRoot 'TopologyReader.psm1')

# The property paths of the subnets, the peerings and the IP configurations, the same names and values as TopologyReader.psm1.
$script:SubnetPath = 'properties.subnets'
$script:PeeringPath = 'properties.virtualNetworkPeerings'
$script:IpConfigPath = 'properties.ipConfigurations'

# The back-off is the program's: HTTP 429 only, three attempts, one and then two seconds between them (a coherence test compares it with the reader's).
$script:RetryAttempts = 3
$script:RetryDelaySeconds = @(1, 2)

# The convergence poll: the interval between two reads of the twin, in seconds.
$script:ConvergeIntervalSeconds = 5
$script:DefaultConvergeSeconds = 120
$script:ConvergeSecondsLimit = 600
$script:DefaultMaxItems = 500
$script:MaxItemsLimit = 2000
$script:PageSizeLimit = 1000
$script:GroupQueryCap = 5
$script:PlanSizeLimit = 4MB

$script:SchemaPath = [System.IO.Path]::GetFullPath([System.IO.Path]::Combine($PSScriptRoot, '..', 'schema', 'twin-drift-result.schema.json'))
$script:SchemaText = $null

# 1 to 90 ASCII letters, digits, hyphens, underscores, periods and parentheses, not ending in a period (the rule of the reader: it becomes a literal in a query).
$script:GroupNamePattern = '\A[A-Za-z0-9_().-]{0,89}[A-Za-z0-9_()-]\z'
$script:SubscriptionPattern = '\A[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}\z'

# The Resource Graph tables and their queries. {group} is replaced by a name that matches GroupNamePattern, {subscription} by a lower-case subscription id; no query holds take or limit
# (the wrapper pages with the skip token). Every group and type filter is =~ (the drift specification writes ==, which is case-sensitive), and the projection is fixed per table.
$script:TableGroup = 'resourcecontainers'
$script:TableResource = 'resources'
$script:TableRole = 'authorizationresources'
$script:TablePolicy = 'policyresources'
$script:QueryGroup = "resourcecontainers | where type =~ 'microsoft.resources/subscriptions/resourcegroups' | where name =~ '{group}' | project id, name, type, location"
$script:QueryResource = "resources | where resourceGroup =~ '{group}' | project id, name, type, location, resourceGroup, kind, sku, tags, zones, properties"
# unverified: the filter on the scope (the form of the scope of an assignment, and tostring of a dynamic member in a comparison).
$script:QueryRole = "authorizationresources | where type =~ 'microsoft.authorization/roleassignments' | where tostring(properties.scope) =~ '/subscriptions/{subscription}/resourceGroups/{group}' or tostring(properties.scope) startswith '/subscriptions/{subscription}/resourceGroups/{group}/' | project id, name, type, properties"
$script:QueryPolicy = "policyresources | where type =~ 'microsoft.policyinsights/policystates' | where tostring(properties.resourceGroup) =~ '{group}' | where tostring(properties.complianceState) =~ 'NonCompliant' | project id, name, type, properties"
$script:TableQuery = @{
    $script:TableGroup    = $script:QueryGroup
    $script:TableResource = $script:QueryResource
    $script:TableRole     = $script:QueryRole
    $script:TablePolicy   = $script:QueryPolicy
}

# The six categories of the drift specification in their order, their weights, and the table that each is read from.
$script:CategoryId = @('networking', 'sku-size', 'encryption', 'tags', 'rbac', 'policies')
$script:DefaultWeight = [ordered]@{ 'networking' = 20; 'sku-size' = 15; 'encryption' = 20; 'tags' = 10; 'rbac' = 25; 'policies' = 10 }
$script:TableCategory = @{
    $script:TableResource = @('networking', 'sku-size', 'encryption', 'tags')
    $script:TableRole     = @('rbac')
    $script:TablePolicy   = @('policies')
}
$script:ProfileId = @('isolated-twin', 'full')
$script:ByDesignCategory = @('rbac', 'policies')

# The ignored fields of the drift specification (a list that leaves one out is a removal and is refused), the tag values that are not compared by default, and the twelve mandatory tags of ForgeTags
# (src/bicep/foundation/cell-core/types.bicep; a parity test reads that file).
$script:DefaultIgnoredField = @('id', 'etag', 'createdTime', 'changedTime', 'location', 'provisioningState', 'resourceGuid')
$script:DefaultIgnoredTagValue = @('forge-cell-id', 'forge-cell-type', 'forge-created-date')
$script:ForgeTagKey = @(
    'forge-environment', 'forge-owner', 'forge-cost-center', 'forge-customer-id', 'forge-cell-type', 'forge-cell-id',
    'forge-data-residency', 'forge-classification-level', 'forge-immutability-policy', 'forge-deployment-model', 'forge-partner-name', 'forge-created-date'
)
$script:OptionName = @('profile', 'warnPercent', 'criticalPercent', 'thresholdBasis', 'weights', 'categories', 'ignoredFields', 'ignoredTagValues', 'sourceFrom', 'convergeSeconds', 'maxItems')

# The kinds that the builder creates (a source item of such a kind that the twin lacks is missing) and the kinds whose one-sided items are counted only from the source.
$script:BuilderKind = @('network', 'subnet', 'securityGroup', 'securityRule', 'routeTable', 'route', 'privateDnsZone', 'dnsZoneLink')
$script:ChildKind = @('subnet', 'securityRule', 'route')
# The twin plan names its items by these kinds; an Added item names a twin resource of the type below.
$script:AddedType = @{
    identity         = 'microsoft.managedidentity/userassignedidentities'
    virtualMachine   = 'microsoft.compute/virtualmachines'
    networkInterface = 'microsoft.network/networkinterfaces'
    disk             = 'microsoft.compute/disks'
}
# What a source holds when the engine builds it from the topology document: the kinds that the document can describe.
$script:TopologyKind = @('network', 'subnet', 'securityGroup', 'securityRule', 'routeTable', 'route', 'privateDnsZone', 'dnsZoneLink', 'privateEndpoint', 'identity', 'networkInterface', 'virtualMachine')

$script:FindingRemediation = 'Review the changes in the drift artifact, then align the twin with the source or declare the difference in the twin plan.'
$script:FindingConfidence = 0.8

#region Reading values

function Get-DriftMember {
    [CmdletBinding()]
    param(
        [AllowNull()][object]$InputObject,
        [Parameter(Mandatory)][string]$Name
    )

    # return ,$value hands an array back whole: without the comma the pipeline unrolls it and an empty list disappears.
    if ($null -eq $InputObject -or $InputObject -is [string] -or $InputObject -is [ValueType]) { return $null }
    if ($InputObject -is [System.Collections.IDictionary]) {
        if ($InputObject.Contains($Name)) { return , $InputObject[$Name] }
        foreach ($key in $InputObject.Keys) {
            if ($key -is [string] -and [string]::Equals($key, $Name, [System.StringComparison]::OrdinalIgnoreCase)) { return , $InputObject[$key] }
        }
        return $null
    }
    if ($InputObject -is [System.Collections.IEnumerable]) { return $null }
    $property = $InputObject.PSObject.Properties[$Name]
    if ($null -eq $property) { return $null }
    , $property.Value
}

function Get-DriftPath {
    [CmdletBinding()]
    param(
        [AllowNull()][object]$InputObject,
        [Parameter(Mandatory)][string]$Path
    )

    $current = $InputObject
    foreach ($segment in $Path.Split('.')) {
        $current = Get-DriftMember -InputObject $current -Name $segment
        if ($null -eq $current) { return $null }
    }
    , $current
}

function Test-DriftList {
    [CmdletBinding()]
    [OutputType([bool])]
    param([AllowNull()][object]$Value)

    $null -ne $Value -and $Value -is [System.Collections.IEnumerable] -and $Value -isnot [string] -and $Value -isnot [System.Collections.IDictionary]
}

function Test-DriftObject {
    [CmdletBinding()]
    [OutputType([bool])]
    param([AllowNull()][object]$Value)

    $null -ne $Value -and $Value -isnot [string] -and $Value -isnot [ValueType] -and ($Value -is [System.Collections.IDictionary] -or $Value.PSObject.BaseObject -is [System.Management.Automation.PSCustomObject])
}

function Get-DriftObjectMember {
    # The members of a dictionary or a custom object as name and value pairs.
    [CmdletBinding()]
    param([Parameter(Mandatory)][object]$InputObject)

    $pairs = [System.Collections.Generic.List[object]]::new()
    if ($InputObject -is [System.Collections.IDictionary]) {
        foreach ($key in $InputObject.Keys) { $pairs.Add([pscustomobject]@{ Name = [string]$key; Value = $InputObject[$key] }) }
    }
    else {
        foreach ($property in $InputObject.PSObject.Properties) { $pairs.Add([pscustomobject]@{ Name = $property.Name; Value = $property.Value }) }
    }
    , $pairs.ToArray()
}

# A path of dotted member names; a name that ends in [] reads the items of a list. The values come back as a list of what was found (a list that is a member stays one item). A name that
# is an ignored field drops the field, except the last name of a path that reads an id for its name (-LeafId).
function Get-DriftPathValue {
    [CmdletBinding()]
    param(
        [AllowNull()][object]$InputObject,
        [Parameter(Mandatory)][string]$Path,
        [AllowNull()][System.Collections.Generic.HashSet[string]]$Ignored = $null,
        [switch]$LeafId
    )

    $segmentList = $Path.Split('.')
    $current = [System.Collections.Generic.List[object]]::new()
    $current.Add($InputObject)
    for ($index = 0; $index -lt $segmentList.Count; $index++) {
        $segment = $segmentList[$index]
        $project = $segment.EndsWith('[]', [System.StringComparison]::Ordinal)
        $name = $segment
        if ($project) { $name = $segment.Substring(0, $segment.Length - 2) }
        $isLeaf = ($index -eq $segmentList.Count - 1)
        if ($null -ne $Ignored -and $Ignored.Contains($name) -and -not ($LeafId -and $isLeaf)) { return , @() }
        $next = [System.Collections.Generic.List[object]]::new()
        foreach ($item in $current) {
            $value = Get-DriftMember -InputObject $item -Name $name
            if ($null -eq $value) { continue }
            if ($project) {
                if (Test-DriftList -Value $value) { foreach ($element in $value) { $next.Add($element) } }
            }
            else { $next.Add($value) }
        }
        $current = $next
    }
    , $current.ToArray()
}

#endregion

#region Normalization

function ConvertTo-DriftText {
    # Printable ASCII only and at most -MaxLength characters: what the schema of the result allows. A character outside the range becomes a question mark.
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [AllowNull()][string]$Text,
        [int]$MaxLength = 512
    )

    if ([string]::IsNullOrEmpty($Text)) { return '?' }
    $builder = [System.Text.StringBuilder]::new()
    foreach ($character in $Text.ToCharArray()) {
        if ($builder.Length -ge $MaxLength) { break }
        if ([int]$character -ge 0x20 -and [int]$character -le 0x7E) { [void]$builder.Append($character) } else { [void]$builder.Append('?') }
    }
    $builder.ToString()
}

function Get-DriftRounded {
    [CmdletBinding()]
    [OutputType([double])]
    param([Parameter(Mandatory)][double]$Value)

    [System.Math]::Round($Value, 4, [System.MidpointRounding]::AwayFromZero)
}

# A stable sort by the ordinal comparison of the text that -Key picks from each item: the order of a result never depends on the culture or the platform (Sort-Object -CaseSensitive
# compares by culture, and a culture can ignore a hyphen).
function Get-DriftOrdered {
    [CmdletBinding()]
    [OutputType([object[]])]
    param(
        [AllowNull()][AllowEmptyCollection()][object[]]$InputObject,
        [Parameter(Mandatory)][scriptblock]$Key
    )

    $entry = [System.Collections.Generic.List[object]]::new()
    $index = 0
    foreach ($item in $InputObject) {
        $entry.Add([pscustomobject]@{ Text = [string](& $Key $item); Index = $index; Item = $item })
        $index++
    }
    $entry.Sort([System.Comparison[object]] {
            param($left, $right)
            $order = [string]::CompareOrdinal($left.Text, $right.Text)
            if ($order -ne 0) { return $order }
            $left.Index.CompareTo($right.Index)
        })
    foreach ($sorted in $entry) { $sorted.Item }
}

function ConvertTo-DriftEncoded {
    [CmdletBinding()]
    [OutputType([string])]
    param([AllowNull()][string]$Text)

    '"' + [System.Text.Json.JsonEncodedText]::Encode([string]$Text).ToString() + '"'
}

# The canonical text of a value: members sorted by name, arrays sorted, the ignored members dropped at any depth, null and empty text the same, text folded to lower case (a tag value
# keeps its case). Two values that mean the same give the same text, so a comparison of two texts is a comparison of two facts.
function ConvertTo-DriftCanonical {
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [AllowNull()][object]$Value,
        [Parameter(Mandatory)][System.Collections.Generic.HashSet[string]]$Ignored,
        [bool]$KeepCase = $false
    )

    if ($null -eq $Value) { return '""' }
    if ($Value -is [string]) {
        if ($KeepCase) { return ConvertTo-DriftEncoded -Text $Value }
        return ConvertTo-DriftEncoded -Text $Value.ToLowerInvariant()
    }
    if ($Value -is [bool]) { if ($Value) { return 'true' } else { return 'false' } }
    if ($Value -is [datetime]) { return ConvertTo-DriftEncoded -Text $Value.ToUniversalTime().ToString("yyyy-MM-dd'T'HH:mm:ss.FFFFFFF'Z'", [System.Globalization.CultureInfo]::InvariantCulture) }
    if ($Value -is [double] -or $Value -is [single]) { return ([double]$Value).ToString('R', [System.Globalization.CultureInfo]::InvariantCulture) }
    if ($Value -is [ValueType]) {
        if ($Value -is [byte] -or $Value -is [sbyte] -or $Value -is [int16] -or $Value -is [uint16] -or $Value -is [int] -or $Value -is [uint32] -or $Value -is [long] -or $Value -is [uint64] -or $Value -is [decimal]) {
            return [System.Convert]::ToString($Value, [System.Globalization.CultureInfo]::InvariantCulture)
        }
        return ConvertTo-DriftEncoded -Text ([System.Convert]::ToString($Value, [System.Globalization.CultureInfo]::InvariantCulture)).ToLowerInvariant()
    }
    if (Test-DriftObject -Value $Value) {
        $pair = [System.Collections.Generic.List[string]]::new()
        foreach ($member in (Get-DriftObjectMember -InputObject $Value)) {
            $name = $member.Name.ToLowerInvariant()
            if ($Ignored.Contains($name)) { continue }
            if ($null -eq $member.Value -or ($member.Value -is [string] -and $member.Value.Length -eq 0)) { continue }
            $pair.Add((ConvertTo-DriftEncoded -Text $name) + ':' + (ConvertTo-DriftCanonical -Value $member.Value -Ignored $Ignored -KeepCase $KeepCase))
        }
        $pair.Sort([System.StringComparer]::Ordinal)
        return '{' + ($pair -join ',') + '}'
    }
    if ($Value -is [System.Collections.IEnumerable]) {
        $element = [System.Collections.Generic.List[string]]::new()
        foreach ($item in $Value) {
            if ($null -eq $item -or ($item -is [string] -and $item.Length -eq 0)) { continue }
            $element.Add((ConvertTo-DriftCanonical -Value $item -Ignored $Ignored -KeepCase $KeepCase))
        }
        $element.Sort([System.StringComparer]::Ordinal)
        return '[' + ($element -join ',') + ']'
    }
    ConvertTo-DriftEncoded -Text ([string]$Value).ToLowerInvariant()
}

function New-DriftIgnoredSet {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'It builds a set in memory and changes nothing.')]
    [CmdletBinding()]
    [OutputType([System.Collections.Generic.HashSet[string]])]
    param([AllowEmptyCollection()][string[]]$IgnoredField)

    $set = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    foreach ($name in $IgnoredField) { [void]$set.Add($name) }
    , $set
}

# The parts of an ARM id: the resource group, the last name, and the name before a child (the network of a subnet, the zone of a link).
function Get-DriftIdPart {
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([AllowNull()][object]$Id)

    $group = $null
    $name = $null
    $parent = $null
    if ($Id -is [string] -and $Id.Length -gt 0) {
        $part = $Id.Split('/', [System.StringSplitOptions]::RemoveEmptyEntries)
        for ($index = 0; $index -lt $part.Count - 1; $index++) {
            if ([string]::Equals($part[$index], 'resourceGroups', [System.StringComparison]::OrdinalIgnoreCase)) { $group = $part[$index + 1]; break }
        }
        if ($part.Count -gt 0) { $name = $part[$part.Count - 1] }
        if ($part.Count -gt 2) { $parent = $part[$part.Count - 3] }
    }
    [pscustomobject]@{ Group = $group; Name = $name; Parent = $parent }
}

#region Errors, the plan and the control table

function New-DriftError {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'It builds an error record in memory and changes nothing.')]
    [CmdletBinding()]
    [OutputType([System.Management.Automation.ErrorRecord])]
    param(
        [Parameter(Mandatory)][string]$ErrorId,
        [Parameter(Mandatory)][string]$Message
    )

    [System.Management.Automation.ErrorRecord]::new([System.InvalidOperationException]::new($Message), $ErrorId, [System.Management.Automation.ErrorCategory]::InvalidData, $null)
}

# JSON text as plain values (a dictionary, a list, text, a whole number, a double, a boolean, null): a date-like text stays text, which ConvertFrom-Json does not do.
function ConvertFrom-DriftJsonNode {
    [CmdletBinding()]
    param([AllowNull()][System.Text.Json.Nodes.JsonNode]$Node)

    if ($null -eq $Node) { return $null }
    if ($Node -is [System.Text.Json.Nodes.JsonObject]) {
        $table = [ordered]@{}
        foreach ($pair in $Node) { $table[$pair.Key] = ConvertFrom-DriftJsonNode -Node $pair.Value }
        return $table
    }
    if ($Node -is [System.Text.Json.Nodes.JsonArray]) {
        $item = [System.Collections.Generic.List[object]]::new()
        foreach ($element in $Node) { $item.Add((ConvertFrom-DriftJsonNode -Node $element)) }
        return , $item.ToArray()
    }
    switch ($Node.GetValueKind()) {
        ([System.Text.Json.JsonValueKind]::String) { return $Node.ToString() }
        ([System.Text.Json.JsonValueKind]::Number) {
            $text = $Node.ToJsonString()
            $whole = 0L
            if ([long]::TryParse($text, [System.Globalization.NumberStyles]::AllowLeadingSign, [System.Globalization.CultureInfo]::InvariantCulture, [ref]$whole)) { return $whole }
            return [double]::Parse($text, [System.Globalization.CultureInfo]::InvariantCulture)
        }
        ([System.Text.Json.JsonValueKind]::True) { return $true }
        ([System.Text.Json.JsonValueKind]::False) { return $false }
        default { return $null }
    }
}

function Test-DriftText {
    [CmdletBinding()]
    [OutputType([bool])]
    param([AllowNull()][object]$Value)

    $Value -is [string] -and $Value.Length -gt 0 -and $Value.Trim().Length -gt 0
}

function Get-DriftPlanList {
    # A member of the plan that must be a list; every item must be an object. The items come back as a list of dictionaries.
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][object]$Plan,
        [Parameter(Mandatory)][string]$Name
    )

    $value = Get-DriftMember -InputObject $Plan -Name $Name
    if (-not (Test-DriftList -Value $value)) { throw (New-DriftError -ErrorId 'DriftPlanInvalid' -Message "The twin plan has no list '$Name'.") }
    $item = [System.Collections.Generic.List[object]]::new()
    foreach ($element in $value) {
        if ($element -isnot [System.Collections.IDictionary]) { throw (New-DriftError -ErrorId 'DriftPlanInvalid' -Message "An item of '$Name' in the twin plan is not an object.") }
        $item.Add($element)
    }
    , $item.ToArray()
}

function Read-DriftPlan {
    <#
    .SYNOPSIS
        Reads the twin plan that the twin builder writes, by property name only, and returns what the engine needs of it.

    .DESCRIPTION
        The one reader of the plan: group.name, the lists omitted, substituted and added (every item has kind, ref and reason, and a substitution may have from and to) and the lists
        vnets, securityGroups, routeTables and privateDnsZones of the member network, where twin-plan.schema.json puts them and nowhere else (every item has a name). A missing file is
        DriftPlanMissing; a file that is not JSON, not an object, over 4 MiB, without one of those members, or with a member of another shape is DriftPlanInvalid (both are errors whose
        FullyQualifiedErrorId is the word; the message names no value). Members of the plan that the engine does not read are ignored. A kind that the engine does not know is returned like
        any other (it matches nothing).

    .PARAMETER Path
        The plan file, <ArtifactsDir>/stage-modules/deploy/twin-builder.plan.json.

    .OUTPUTS
        A [pscustomobject] with GroupName, Allowance (Origin, Kind, Ref, Reason, From, To) and ExpectedName (Type, Name: the resources that the plan builds, which the convergence poll
        waits for).
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([Parameter(Mandatory)][string]$Path)

    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { throw (New-DriftError -ErrorId 'DriftPlanMissing' -Message 'The twin plan file does not exist.') }
    $file = Get-Item -LiteralPath $Path
    if ($file.Length -gt $script:PlanSizeLimit) { throw (New-DriftError -ErrorId 'DriftPlanInvalid' -Message 'The twin plan file is too large.') }
    $plan = $null
    try { $plan = ConvertFrom-DriftJsonNode -Node ([System.Text.Json.Nodes.JsonNode]::Parse([System.IO.File]::ReadAllText($file.FullName))) }
    catch { throw (New-DriftError -ErrorId 'DriftPlanInvalid' -Message 'The twin plan file is not valid JSON.') }
    if ($plan -isnot [System.Collections.IDictionary]) { throw (New-DriftError -ErrorId 'DriftPlanInvalid' -Message 'The twin plan is not an object.') }

    $groupName = Get-DriftPath -InputObject $plan -Path 'group.name'
    if (-not (Test-DriftText -Value $groupName)) { throw (New-DriftError -ErrorId 'DriftPlanInvalid' -Message 'The twin plan has no group name.') }

    $allowance = [System.Collections.Generic.List[object]]::new()
    $expected = [System.Collections.Generic.List[object]]::new()
    foreach ($origin in @('omitted', 'substituted', 'added')) {
        foreach ($entry in (Get-DriftPlanList -Plan $plan -Name $origin)) {
            $kind = Get-DriftMember -InputObject $entry -Name 'kind'
            $ref = Get-DriftMember -InputObject $entry -Name 'ref'
            $reason = Get-DriftMember -InputObject $entry -Name 'reason'
            if (-not (Test-DriftText -Value $kind) -or -not (Test-DriftText -Value $ref) -or -not (Test-DriftText -Value $reason)) {
                throw (New-DriftError -ErrorId 'DriftPlanInvalid' -Message "An item of '$origin' in the twin plan lacks its kind, its ref or its reason.")
            }
            $from = Get-DriftMember -InputObject $entry -Name 'from'
            $to = Get-DriftMember -InputObject $entry -Name 'to'
            if ($from -isnot [string]) { $from = $null }
            if ($to -isnot [string]) { $to = $null }
            $allowance.Add([pscustomobject][ordered]@{ Origin = $origin; Kind = [string]$kind; Ref = [string]$ref; Reason = [string]$reason; From = $from; To = $to })
            if ($origin -ceq 'added' -and $script:AddedType.ContainsKey([string]$kind)) { $expected.Add([pscustomobject][ordered]@{ Type = $script:AddedType[[string]$kind]; Name = [string]$ref }) }
        }
    }
    $network = Get-DriftMember -InputObject $plan -Name 'network'
    if ($network -isnot [System.Collections.IDictionary]) { throw (New-DriftError -ErrorId 'DriftPlanInvalid' -Message 'The twin plan has no member network.') }
    $built = [ordered]@{
        vnets           = 'microsoft.network/virtualnetworks'
        securityGroups  = 'microsoft.network/networksecuritygroups'
        routeTables     = 'microsoft.network/routetables'
        privateDnsZones = 'microsoft.network/privatednszones'
    }
    foreach ($list in $built.Keys) {
        foreach ($entry in (Get-DriftPlanList -Plan $network -Name $list)) {
            $name = Get-DriftMember -InputObject $entry -Name 'name'
            if (-not (Test-DriftText -Value $name)) { throw (New-DriftError -ErrorId 'DriftPlanInvalid' -Message "An item of '$list' in the twin plan has no name.") }
            $expected.Add([pscustomobject][ordered]@{ Type = $built[$list]; Name = [string]$name })
        }
    }
    [pscustomobject][ordered]@{ GroupName = [string]$groupName; Allowance = $allowance.ToArray(); ExpectedName = $expected.ToArray() }
}

# The control table, one constant for each kind of item: what a control compares. Mode: list (sorted values; the first path that has an item), scalar (the first
# path that has a value), object (the whole value, normalized), count (the items at the path), link (the name of the item that an id names; External when it is in another group) and
# subnetLink (the network and the subnet that the ids name). A path is relative to the item.
$script:FieldNetwork = @(
    @{ Name = 'addressSpaces'; Mode = 'list'; Path = @('properties.addressSpace.addressPrefixes') }
    @{ Name = 'peerings'; Mode = 'count'; Path = @($script:PeeringPath) }
)
$script:FieldSubnet = @(
    @{ Name = 'prefixes'; Mode = 'list'; Path = @('properties.addressPrefixes', 'properties.addressPrefix') }
    @{ Name = 'delegations'; Mode = 'list'; Path = @('properties.delegations[].properties.serviceName') }
    @{ Name = 'networkSecurityGroup'; Mode = 'link'; Path = @('properties.networkSecurityGroup.id') }
    @{ Name = 'routeTable'; Mode = 'link'; Path = @('properties.routeTable.id') }
)
$script:FieldRule = @(
    @{ Name = 'priority'; Mode = 'scalar'; Path = @('properties.priority') }
    @{ Name = 'direction'; Mode = 'scalar'; Path = @('properties.direction') }
    @{ Name = 'access'; Mode = 'scalar'; Path = @('properties.access') }
    @{ Name = 'protocol'; Mode = 'scalar'; Path = @('properties.protocol') }
    @{ Name = 'sourcePorts'; Mode = 'list'; Path = @('properties.sourcePortRanges', 'properties.sourcePortRange') }
    @{ Name = 'destinationPorts'; Mode = 'list'; Path = @('properties.destinationPortRanges', 'properties.destinationPortRange') }
    @{ Name = 'sources'; Mode = 'list'; Path = @('properties.sourceAddressPrefixes', 'properties.sourceAddressPrefix') }
    @{ Name = 'destinations'; Mode = 'list'; Path = @('properties.destinationAddressPrefixes', 'properties.destinationAddressPrefix') }
)
$script:FieldRoute = @(
    @{ Name = 'prefix'; Mode = 'scalar'; Path = @('properties.addressPrefix') }
    @{ Name = 'nextHopType'; Mode = 'scalar'; Path = @('properties.nextHopType') }
    @{ Name = 'nextHopIp'; Mode = 'scalar'; Path = @('properties.nextHopIpAddress') }
)
$script:FieldNic = @(
    @{ Name = 'subnet'; Mode = 'subnetLink'; Path = @(($script:IpConfigPath + '[].properties.subnet.id')) }
)
$script:FieldVirtualMachine = @(
    @{ Name = 'size'; Mode = 'scalar'; Path = @('properties.hardwareProfile.vmSize') }
    @{ Name = 'securityType'; Mode = 'scalar'; Path = @('properties.securityProfile.securityType') }
)
$script:FieldVirtualMachineEncryption = @(
    @{ Name = 'encryptionAtHost'; Mode = 'scalar'; Path = @('properties.securityProfile.encryptionAtHost') }
)
$script:FieldDisk = @(
    @{ Name = 'sku'; Mode = 'object'; Path = @('sku') }
)
$script:FieldDiskEncryption = @(
    @{ Name = 'encryptionType'; Mode = 'scalar'; Path = @('properties.encryption.type') }
)
$script:FieldStorage = @(
    @{ Name = 'keySource'; Mode = 'scalar'; Path = @('properties.encryption.keySource') }
    @{ Name = 'minimumTlsVersion'; Mode = 'scalar'; Path = @('properties.minimumTlsVersion') }
)
$script:FieldPolicy = @(
    @{ Name = 'complianceState'; Mode = 'scalar'; Path = @('properties.complianceState') }
)

# The value of one field of an item as canonical text, and whether it names an item outside the group.
function Get-DriftFieldValue {
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [AllowNull()][object]$Node,
        [Parameter(Mandatory)][hashtable]$Spec,
        [Parameter(Mandatory)][System.Collections.Generic.HashSet[string]]$Ignored,
        [Parameter(Mandatory)][string]$Group
    )

    $mode = [string]$Spec.Mode
    $external = $false
    $leafId = ($mode -ceq 'link' -or $mode -ceq 'subnetLink')
    $found = [System.Collections.Generic.List[object]]::new()
    foreach ($path in $Spec.Path) {
        $value = Get-DriftPathValue -InputObject $Node -Path $path -Ignored $Ignored -LeafId:$leafId
        $flat = [System.Collections.Generic.List[object]]::new()
        foreach ($item in $value) {
            if (Test-DriftList -Value $item) { foreach ($element in $item) { $flat.Add($element) } } else { $flat.Add($item) }
        }
        $kept = @($flat | Where-Object { $null -ne $_ -and -not ($_ -is [string] -and $_.Length -eq 0) })
        if ($kept.Count -gt 0) { foreach ($entry in $kept) { $found.Add($entry) }; break }
    }
    $text = '""'
    switch ($mode) {
        'list' { $text = ConvertTo-DriftCanonical -Value $found.ToArray() -Ignored $Ignored }
        'scalar' { if ($found.Count -gt 0) { $text = ConvertTo-DriftCanonical -Value $found[0] -Ignored $Ignored } }
        'object' { if ($found.Count -gt 0) { $text = ConvertTo-DriftCanonical -Value $found[0] -Ignored $Ignored } }
        'count' {
            $count = 0
            $listed = Get-DriftPathValue -InputObject $Node -Path ([string]$Spec.Path[0]) -Ignored $Ignored
            foreach ($item in $listed) { if (Test-DriftList -Value $item) { $count += @($item).Count } }
            $text = [string]$count
        }
        'link' {
            if ($found.Count -gt 0) {
                $part = Get-DriftIdPart -Id $found[0]
                $text = ConvertTo-DriftCanonical -Value $part.Name -Ignored $Ignored
                if ($null -ne $part.Group -and -not [string]::Equals($part.Group, $Group, [System.StringComparison]::OrdinalIgnoreCase)) { $external = $true }
            }
        }
        'subnetLink' {
            $name = @(foreach ($entry in $found) { $part = Get-DriftIdPart -Id $entry; [string]$part.Parent + '/' + [string]$part.Name })
            $text = ConvertTo-DriftCanonical -Value $name -Ignored $Ignored
        }
    }
    [pscustomobject]@{ Text = $text; External = $external }
}

function Get-DriftFieldSet {
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [AllowNull()][object]$Node,
        [Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Spec,
        [Parameter(Mandatory)][System.Collections.Generic.HashSet[string]]$Ignored,
        [Parameter(Mandatory)][string]$Group
    )

    $field = [ordered]@{}
    $external = @{}
    foreach ($entry in $Spec) {
        $value = Get-DriftFieldValue -Node $Node -Spec $entry -Ignored $Ignored -Group $Group
        $field[[string]$entry.Name] = $value.Text
        if ($value.External) { $external[[string]$entry.Name] = $true }
    }
    [pscustomobject]@{ Field = $field; External = $external }
}

function New-DriftControl {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'It builds an object in memory and changes nothing.')]
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][string]$Category,
        [Parameter(Mandatory)][string]$Kind,
        [Parameter(Mandatory)][string]$Name,
        [AllowNull()][string]$Parent = $null,
        [AllowNull()][System.Collections.IDictionary]$Field = $null,
        [AllowNull()][hashtable]$External = $null,
        [bool]$Primary = $true,
        [bool]$Counted = $false,
        [bool]$SourceDriven = $false,
        [string]$Key = ''
    )

    if ($Key.Length -eq 0) {
        $Key = $Name.ToLowerInvariant()
        if (-not [string]::IsNullOrEmpty($Parent)) { $Key = $Parent.ToLowerInvariant() + '/' + $Key }
    }
    $fieldTable = [ordered]@{}
    if ($null -ne $Field) { foreach ($fieldName in $Field.Keys) { $fieldTable[[string]$fieldName] = [string]$Field[$fieldName] } }
    $externalTable = @{}
    if ($null -ne $External) { foreach ($externalName in $External.Keys) { $externalTable[[string]$externalName] = [bool]$External[$externalName] } }
    [pscustomobject][ordered]@{
        Category     = $Category
        Kind         = $Kind
        Key          = $Key
        Name         = $Name
        Parent       = $Parent
        Ref          = $Name
        Primary      = $Primary
        Counted      = $Counted
        SourceDriven = $SourceDriven
        External     = $externalTable
        Field        = $fieldTable
    }
}

#region Controls from rows and from the topology document

$script:TypeKind = @{
    'microsoft.network/virtualnetworks'                     = 'network'
    'microsoft.network/networksecuritygroups'               = 'securityGroup'
    'microsoft.network/routetables'                         = 'routeTable'
    'microsoft.network/privatednszones'                     = 'privateDnsZone'
    'microsoft.network/privatednszones/virtualnetworklinks' = 'dnsZoneLink'
    'microsoft.network/networkinterfaces'                   = 'networkInterface'
    'microsoft.network/privateendpoints'                    = 'privateEndpoint'
    'microsoft.managedidentity/userassignedidentities'      = 'identity'
    'microsoft.compute/virtualmachines'                     = 'virtualMachine'
    'microsoft.compute/disks'                               = 'disk'
    'microsoft.storage/storageaccounts'                     = 'storageAccount'
}

# The category in which a resource that has no control of its own is counted when only one side has it: the networking types in networking, every other type in sku-size.
function Get-DriftExistenceCategory {
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][string]$Type)

    if ($Type.StartsWith('microsoft.network/', [System.StringComparison]::Ordinal)) { return 'networking' }
    'sku-size'
}

function Add-DriftResourceEntry {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][object]$Row,
        [Parameter(Mandatory)][string]$Type,
        [Parameter(Mandatory)][string]$Name,
        [Parameter(Mandatory)][string]$Kind,
        [Parameter(Mandatory)][AllowEmptyCollection()][System.Collections.Generic.List[object]]$Resource
    )

    $tag = @{}
    $tags = Get-DriftMember -InputObject $Row -Name 'tags'
    if (Test-DriftObject -Value $tags) {
        foreach ($member in (Get-DriftObjectMember -InputObject $tags)) { $tag[$member.Name] = [string]$member.Value }
    }
    $Resource.Add([pscustomobject][ordered]@{ Key = $Type + '|' + $Name.ToLowerInvariant(); Type = $Type; Name = $Name; Kind = $Kind; Tag = $tag })
}

function Add-DriftChildControl {
    # The items that a resource holds in a list (the subnets of a network, the rules of a security group, the routes of a route table), one control each.
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][object]$Row,
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)][string]$Kind,
        [Parameter(Mandatory)][object[]]$Spec,
        [Parameter(Mandatory)][string]$Parent,
        [Parameter(Mandatory)][string]$Group,
        [Parameter(Mandatory)][System.Collections.Generic.HashSet[string]]$Ignored,
        [Parameter(Mandatory)][AllowEmptyCollection()][System.Collections.Generic.List[object]]$Control
    )

    foreach ($child in (Get-DriftPathValue -InputObject $Row -Path ($Path + '[]') -Ignored $null)) {
        $childName = Get-DriftMember -InputObject $child -Name 'name'
        if (-not (Test-DriftText -Value $childName)) { continue }
        $set = Get-DriftFieldSet -Node $child -Spec $Spec -Ignored $Ignored -Group $Group
        $Control.Add((New-DriftControl -Category 'networking' -Kind $Kind -Name ([string]$childName) -Parent $Parent -Field $set.Field -External $set.External -Counted $true))
    }
}

function Add-DriftZoneLinkControl {
    # A link joins a zone to a network: it is matched by its zone and its network, never by its own name (the builder names the links of the twin itself).
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][object]$Row,
        [Parameter(Mandatory)][string]$Group,
        [Parameter(Mandatory)][AllowEmptyCollection()][System.Collections.Generic.List[object]]$Control
    )

    $zone = (Get-DriftIdPart -Id (Get-DriftMember -InputObject $Row -Name 'id')).Parent
    $target = Get-DriftPath -InputObject $Row -Path 'properties.virtualNetwork.id'
    $part = Get-DriftIdPart -Id $target
    if (-not (Test-DriftText -Value $zone) -or -not (Test-DriftText -Value $part.Name)) { return }
    $external = ($null -ne $part.Group -and -not [string]::Equals($part.Group, $Group, [System.StringComparison]::OrdinalIgnoreCase))
    $key = $zone.ToLowerInvariant() + '/' + $part.Name.ToLowerInvariant()
    if ($external) { $key = $zone.ToLowerInvariant() + '/ext:' + ([string]$target).ToLowerInvariant() }
    $Control.Add((New-DriftControl -Category 'networking' -Kind 'dnsZoneLink' -Name ([string]$part.Name) -Parent $zone -Counted $true -Key $key -External @{ network = $external }))
}

function Add-DriftRowControl {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][object]$Row,
        [Parameter(Mandatory)][string]$Type,
        [Parameter(Mandatory)][string]$Name,
        [Parameter(Mandatory)][string]$Group,
        [Parameter(Mandatory)][System.Collections.Generic.HashSet[string]]$Ignored,
        [Parameter(Mandatory)][AllowEmptyCollection()][System.Collections.Generic.List[object]]$Control
    )

    $kind = 'resource'
    if ($script:TypeKind.ContainsKey($Type)) { $kind = $script:TypeKind[$Type] }
    switch ($kind) {
        'network' {
            $set = Get-DriftFieldSet -Node $Row -Spec $script:FieldNetwork -Ignored $Ignored -Group $Group
            $Control.Add((New-DriftControl -Category 'networking' -Kind $kind -Name $Name -Field $set.Field -External $set.External -Counted $true))
            Add-DriftChildControl -Row $Row -Path $script:SubnetPath -Kind 'subnet' -Spec $script:FieldSubnet -Parent $Name -Group $Group -Ignored $Ignored -Control $Control
        }
        'securityGroup' {
            $Control.Add((New-DriftControl -Category 'networking' -Kind $kind -Name $Name))
            Add-DriftChildControl -Row $Row -Path 'properties.securityRules' -Kind 'securityRule' -Spec $script:FieldRule -Parent $Name -Group $Group -Ignored $Ignored -Control $Control
        }
        'routeTable' {
            $Control.Add((New-DriftControl -Category 'networking' -Kind $kind -Name $Name))
            Add-DriftChildControl -Row $Row -Path 'properties.routes' -Kind 'route' -Spec $script:FieldRoute -Parent $Name -Group $Group -Ignored $Ignored -Control $Control
        }
        'dnsZoneLink' { Add-DriftZoneLinkControl -Row $Row -Group $Group -Control $Control }
        'networkInterface' {
            $set = Get-DriftFieldSet -Node $Row -Spec $script:FieldNic -Ignored $Ignored -Group $Group
            $Control.Add((New-DriftControl -Category 'networking' -Kind $kind -Name $Name -Field $set.Field -Counted $true))
        }
        'virtualMachine' {
            $size = Get-DriftFieldSet -Node $Row -Spec $script:FieldVirtualMachine -Ignored $Ignored -Group $Group
            $Control.Add((New-DriftControl -Category 'sku-size' -Kind $kind -Name $Name -Field $size.Field -Counted $true))
            $encryption = Get-DriftFieldSet -Node $Row -Spec $script:FieldVirtualMachineEncryption -Ignored $Ignored -Group $Group
            $Control.Add((New-DriftControl -Category 'encryption' -Kind $kind -Name $Name -Field $encryption.Field -Counted $true -Primary $false))
        }
        'disk' {
            $sku = Get-DriftFieldSet -Node $Row -Spec $script:FieldDisk -Ignored $Ignored -Group $Group
            $Control.Add((New-DriftControl -Category 'sku-size' -Kind $kind -Name $Name -Field $sku.Field -Counted $true))
            $encryption = Get-DriftFieldSet -Node $Row -Spec $script:FieldDiskEncryption -Ignored $Ignored -Group $Group
            $Control.Add((New-DriftControl -Category 'encryption' -Kind $kind -Name $Name -Field $encryption.Field -Counted $true -Primary $false))
        }
        'storageAccount' {
            $set = Get-DriftFieldSet -Node $Row -Spec $script:FieldStorage -Ignored $Ignored -Group $Group
            $Control.Add((New-DriftControl -Category 'encryption' -Kind $kind -Name $Name -Field $set.Field -Counted $true))
        }
        'resource' { $Control.Add((New-DriftControl -Category (Get-DriftExistenceCategory -Type $Type) -Kind $kind -Name $Name -Parent $Type)) }
        default { $Control.Add((New-DriftControl -Category (Get-DriftExistenceCategory -Type $Type) -Kind $kind -Name $Name)) }
    }
}

function Add-DriftRoleControl {
    # A role assignment is identified by its role, its principal, the kind of principal and its scope relative to the group (its own name is a GUID that differs between the groups).
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][object]$Row,
        [Parameter(Mandatory)][string]$Group,
        [Parameter(Mandatory)][AllowEmptyCollection()][System.Collections.Generic.List[object]]$Control
    )

    $role = Get-DriftPath -InputObject $Row -Path 'properties.roleDefinitionId'
    $principal = Get-DriftPath -InputObject $Row -Path 'properties.principalId'
    $principalType = Get-DriftPath -InputObject $Row -Path 'properties.principalType'
    $scope = Get-DriftPath -InputObject $Row -Path 'properties.scope'
    if (-not (Test-DriftText -Value $role) -or -not (Test-DriftText -Value $principal) -or -not (Test-DriftText -Value $scope)) { throw (New-DriftError -ErrorId 'DriftRowInvalid' -Message 'A role assignment row lacks its role, its principal or its scope.') }
    $prefix = [regex]::Match([string]$scope, '\A/subscriptions/[^/]+/resourceGroups/([^/]+)', [System.Text.RegularExpressions.RegexOptions]::IgnoreCase -bor [System.Text.RegularExpressions.RegexOptions]::CultureInvariant)
    if (-not $prefix.Success -or -not [string]::Equals($prefix.Groups[1].Value, $Group, [System.StringComparison]::OrdinalIgnoreCase)) { return }
    $relative = ([string]$scope).Substring($prefix.Length).ToLowerInvariant()
    $roleName = (Get-DriftIdPart -Id $role).Name
    $name = '{0}|{1}|{2}|{3}' -f $roleName.ToLowerInvariant(), ([string]$principal).ToLowerInvariant(), ([string]$principalType).ToLowerInvariant(), $relative
    $Control.Add((New-DriftControl -Category 'rbac' -Kind 'roleAssignment' -Name $name -Counted $true -SourceDriven $true -Key $name))
}

function Add-DriftPolicyControl {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][object]$Row,
        [Parameter(Mandatory)][System.Collections.Generic.HashSet[string]]$Ignored,
        [Parameter(Mandatory)][string]$Group,
        [Parameter(Mandatory)][AllowEmptyCollection()][System.Collections.Generic.List[object]]$Control
    )

    $assignment = Get-DriftPath -InputObject $Row -Path 'properties.policyAssignmentName'
    $definition = Get-DriftPath -InputObject $Row -Path 'properties.policyDefinitionName'
    if (-not (Test-DriftText -Value $assignment) -or -not (Test-DriftText -Value $definition)) { throw (New-DriftError -ErrorId 'DriftRowInvalid' -Message 'A policy state row lacks its assignment or its definition.') }
    $set = Get-DriftFieldSet -Node $Row -Spec $script:FieldPolicy -Ignored $Ignored -Group $Group
    $name = '{0}|{1}' -f ([string]$assignment).ToLowerInvariant(), ([string]$definition).ToLowerInvariant()
    $Control.Add((New-DriftControl -Category 'policies' -Kind 'policyState' -Name $name -Field $set.Field -Counted $true -SourceDriven $true -Key $name))
}

# The last pass over a set: a control that occurs twice is kept once, and the ref of each control is its allowance ref: the bare name, or parent/child for a child kind whose name occurs
# under two parents; the link of a zone and an unknown resource are parent/name.
function Complete-DriftControlSet {
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][string]$Group,
        [Parameter(Mandatory)][AllowEmptyCollection()][System.Collections.Generic.List[object]]$Control,
        [Parameter(Mandatory)][AllowEmptyCollection()][System.Collections.Generic.List[object]]$Resource
    )

    $seen = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
    $kept = [System.Collections.Generic.List[object]]::new()
    foreach ($entry in $Control) { if ($seen.Add($entry.Category + '|' + $entry.Kind + '|' + $entry.Key)) { $kept.Add($entry) } }
    $count = [System.Collections.Generic.Dictionary[string, int]]::new([System.StringComparer]::Ordinal)
    foreach ($entry in $kept) {
        if ($script:ChildKind -contains $entry.Kind -and $entry.Category -ceq 'networking') {
            $name = $entry.Kind + '|' + $entry.Name.ToLowerInvariant()
            $number = 0
            [void]$count.TryGetValue($name, [ref]$number)
            $count[$name] = $number + 1
        }
    }
    foreach ($entry in $kept) {
        $entry.Ref = $entry.Name
        if ($entry.Kind -ceq 'dnsZoneLink' -or $entry.Kind -ceq 'resource') { $entry.Ref = [string]$entry.Parent + '/' + $entry.Name }
        elseif ($script:ChildKind -contains $entry.Kind -and $entry.Category -ceq 'networking') {
            $number = 0
            [void]$count.TryGetValue($entry.Kind + '|' + $entry.Name.ToLowerInvariant(), [ref]$number)
            if ($number -gt 1) { $entry.Ref = [string]$entry.Parent + '/' + $entry.Name }
        }
    }
    [pscustomobject][ordered]@{ Group = $Group; Control = $kept.ToArray(); Resource = $Resource.ToArray() }
}

function ConvertFrom-DriftTopology {
    # The source side from the SourceTopology document of the topology reader: the kinds that the document can describe, with the same fields and the same canonical text as the rows give.
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][object]$Topology,
        [Parameter(Mandatory)][System.Collections.Generic.HashSet[string]]$Ignored
    )

    $group = [string](Get-DriftPath -InputObject $Topology -Path 'source.resourceGroup')
    $control = [System.Collections.Generic.List[object]]::new()
    $listOf = {
        param([object]$Node, [string]$Name)
        $value = Get-DriftMember -InputObject $Node -Name $Name
        if (Test-DriftList -Value $value) { return , @($value) }
        , @()
    }
    $linkOf = {
        param([object]$Id)
        $text = '""'
        $external = $false
        if (Test-DriftText -Value $Id) {
            $part = Get-DriftIdPart -Id $Id
            $text = ConvertTo-DriftCanonical -Value $part.Name -Ignored $Ignored
            if ($null -ne $part.Group -and -not [string]::Equals($part.Group, $group, [System.StringComparison]::OrdinalIgnoreCase)) { $external = $true }
        }
        [pscustomobject]@{ Text = $text; External = $external }
    }

    foreach ($network in (& $listOf $Topology 'networks')) {
        $name = [string](Get-DriftMember -InputObject $network -Name 'name')
        $count = Get-DriftMember -InputObject $network -Name 'peeringCount'
        $peerings = '0'
        if ($count -is [int] -or $count -is [long]) { $peerings = [string]$count }
        $field = [ordered]@{
            addressSpaces = ConvertTo-DriftCanonical -Value (& $listOf $network 'addressSpaces') -Ignored $Ignored
            peerings      = $peerings
        }
        $control.Add((New-DriftControl -Category 'networking' -Kind 'network' -Name $name -Field $field -Counted $true))
        foreach ($subnet in (& $listOf $network 'subnets')) {
            $nsg = & $linkOf (Get-DriftMember -InputObject $subnet -Name 'nsgRef')
            $routeTable = & $linkOf (Get-DriftMember -InputObject $subnet -Name 'routeTableRef')
            $subnetField = [ordered]@{
                prefixes             = ConvertTo-DriftCanonical -Value (& $listOf $subnet 'prefixes') -Ignored $Ignored
                delegations          = ConvertTo-DriftCanonical -Value (& $listOf $subnet 'delegations') -Ignored $Ignored
                networkSecurityGroup = $nsg.Text
                routeTable           = $routeTable.Text
            }
            $external = @{}
            if ($nsg.External) { $external['networkSecurityGroup'] = $true }
            if ($routeTable.External) { $external['routeTable'] = $true }
            $control.Add((New-DriftControl -Category 'networking' -Kind 'subnet' -Name ([string](Get-DriftMember -InputObject $subnet -Name 'name')) -Parent $name -Field $subnetField -External $external -Counted $true))
        }
    }
    foreach ($securityGroup in (& $listOf $Topology 'securityGroups')) {
        $name = [string](Get-DriftMember -InputObject $securityGroup -Name 'name')
        $control.Add((New-DriftControl -Category 'networking' -Kind 'securityGroup' -Name $name))
        foreach ($rule in (& $listOf $securityGroup 'rules')) {
            $ruleField = [ordered]@{}
            foreach ($member in @('priority', 'direction', 'access', 'protocol')) { $ruleField[$member] = ConvertTo-DriftCanonical -Value (Get-DriftMember -InputObject $rule -Name $member) -Ignored $Ignored }
            foreach ($member in @('sourcePorts', 'destinationPorts', 'sources', 'destinations')) { $ruleField[$member] = ConvertTo-DriftCanonical -Value (& $listOf $rule $member) -Ignored $Ignored }
            $control.Add((New-DriftControl -Category 'networking' -Kind 'securityRule' -Name ([string](Get-DriftMember -InputObject $rule -Name 'name')) -Parent $name -Field $ruleField -Counted $true))
        }
    }
    foreach ($routeTable in (& $listOf $Topology 'routeTables')) {
        $name = [string](Get-DriftMember -InputObject $routeTable -Name 'name')
        $control.Add((New-DriftControl -Category 'networking' -Kind 'routeTable' -Name $name))
        foreach ($route in (& $listOf $routeTable 'routes')) {
            $routeField = [ordered]@{
                prefix      = ConvertTo-DriftCanonical -Value (Get-DriftMember -InputObject $route -Name 'prefix') -Ignored $Ignored
                nextHopType = ConvertTo-DriftCanonical -Value (Get-DriftMember -InputObject $route -Name 'nextHopType') -Ignored $Ignored
                nextHopIp   = ConvertTo-DriftCanonical -Value (Get-DriftMember -InputObject $route -Name 'nextHopIp') -Ignored $Ignored
            }
            $control.Add((New-DriftControl -Category 'networking' -Kind 'route' -Name ([string](Get-DriftMember -InputObject $route -Name 'name')) -Parent $name -Field $routeField -Counted $true))
        }
    }
    foreach ($zone in (& $listOf $Topology 'privateDnsZones')) {
        $name = [string](Get-DriftMember -InputObject $zone -Name 'name')
        $control.Add((New-DriftControl -Category 'networking' -Kind 'privateDnsZone' -Name $name))
        foreach ($reference in (& $listOf $zone 'linkedNetworkRefs')) {
            $part = Get-DriftIdPart -Id $reference
            if (-not (Test-DriftText -Value $part.Name)) { continue }
            $external = ($null -ne $part.Group -and -not [string]::Equals($part.Group, $group, [System.StringComparison]::OrdinalIgnoreCase))
            $key = $name.ToLowerInvariant() + '/' + $part.Name.ToLowerInvariant()
            if ($external) { $key = $name.ToLowerInvariant() + '/ext:' + ([string]$reference).ToLowerInvariant() }
            $control.Add((New-DriftControl -Category 'networking' -Kind 'dnsZoneLink' -Name ([string]$part.Name) -Parent $name -Counted $true -Key $key -External @{ network = $external }))
        }
    }
    foreach ($endpoint in (& $listOf $Topology 'privateEndpoints')) { $control.Add((New-DriftControl -Category 'networking' -Kind 'privateEndpoint' -Name ([string](Get-DriftMember -InputObject $endpoint -Name 'name')))) }
    foreach ($identity in (& $listOf $Topology 'identities')) { $control.Add((New-DriftControl -Category 'sku-size' -Kind 'identity' -Name ([string](Get-DriftMember -InputObject $identity -Name 'name')))) }
    foreach ($nic in (& $listOf $Topology 'nics')) {
        $reference = Get-DriftMember -InputObject $nic -Name 'subnetRef'
        $subnet = @()
        if (Test-DriftText -Value $reference) { $part = Get-DriftIdPart -Id $reference; $subnet = @([string]$part.Parent + '/' + [string]$part.Name) }
        $nicField = [ordered]@{ subnet = ConvertTo-DriftCanonical -Value $subnet -Ignored $Ignored }
        $control.Add((New-DriftControl -Category 'networking' -Kind 'networkInterface' -Name ([string](Get-DriftMember -InputObject $nic -Name 'name')) -Field $nicField -Counted $true))
    }
    foreach ($machine in (& $listOf $Topology 'compute')) {
        $machineField = [ordered]@{
            size         = ConvertTo-DriftCanonical -Value (Get-DriftMember -InputObject $machine -Name 'size') -Ignored $Ignored
            securityType = ConvertTo-DriftCanonical -Value (Get-DriftMember -InputObject $machine -Name 'securityType') -Ignored $Ignored
        }
        $control.Add((New-DriftControl -Category 'sku-size' -Kind 'virtualMachine' -Name ([string](Get-DriftMember -InputObject $machine -Name 'name')) -Field $machineField -Counted $true))
    }
    Complete-DriftControlSet -Group $group -Control $control -Resource ([System.Collections.Generic.List[object]]::new())
}

function ConvertTo-ControlSet {
    <#
    .SYNOPSIS
        The controls of one side, from the rows that Resource Graph answered or from the SourceTopology document.

    .DESCRIPTION
        -Row with -Group reads the rows of one table of one group (-Table resources, authorizationresources or policyresources); -Topology reads the document of the topology reader. Both give the same
        shape: { Group, Control[], Resource[] }. A control has Category, Kind, Key, Name, Parent, Ref, Primary, Counted, SourceDriven, External and Field (the compared members as canonical
        text); a resource (the top-level resources of the resources table) has Key, Type, Name, Kind and Tag, for the tags category. Text is compared ignoring case (a tag value excepted),
        arrays are sorted, null and empty are the same, and every ignored field is dropped at any depth.

        A row that is no object, or has no type and name, or (for a role assignment or a policy state) lacks what identifies it, is the error DriftRowInvalid; its message names no value.

    .PARAMETER IgnoredField
        The member names that are never compared (the seven of the drift specification, and the additions of the manifest), ignoring case.
    #>
    [CmdletBinding(DefaultParameterSetName = 'Row')]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory, ParameterSetName = 'Row')][AllowEmptyCollection()][object[]]$Row,
        [Parameter(Mandatory, ParameterSetName = 'Row')][string]$Group,
        [Parameter(ParameterSetName = 'Row')][ValidateSet('resources', 'authorizationresources', 'policyresources')][string]$Table = 'resources',
        [Parameter(Mandatory, ParameterSetName = 'Topology')][object]$Topology,
        [string[]]$IgnoredField = $script:DefaultIgnoredField
    )

    $ignored = New-DriftIgnoredSet -IgnoredField $IgnoredField
    if ($PSCmdlet.ParameterSetName -ceq 'Topology') { return ConvertFrom-DriftTopology -Topology $Topology -Ignored $ignored }

    $control = [System.Collections.Generic.List[object]]::new()
    $resource = [System.Collections.Generic.List[object]]::new()
    foreach ($entry in $Row) {
        if (-not (Test-DriftObject -Value $entry)) { throw (New-DriftError -ErrorId 'DriftRowInvalid' -Message 'A Resource Graph row is not an object.') }
        if ([string]::Equals($Table, 'authorizationresources', [System.StringComparison]::OrdinalIgnoreCase)) { Add-DriftRoleControl -Row $entry -Group $Group -Control $control; continue }
        if ([string]::Equals($Table, 'policyresources', [System.StringComparison]::OrdinalIgnoreCase)) { Add-DriftPolicyControl -Row $entry -Ignored $ignored -Group $Group -Control $control; continue }
        $type = Get-DriftMember -InputObject $entry -Name 'type'
        $name = Get-DriftMember -InputObject $entry -Name 'name'
        if (-not (Test-DriftText -Value $type) -or -not (Test-DriftText -Value $name)) { throw (New-DriftError -ErrorId 'DriftRowInvalid' -Message 'A Resource Graph row has no type or no name.') }
        $typeKey = ([string]$type).ToLowerInvariant()
        Add-DriftRowControl -Row $entry -Type $typeKey -Name ([string]$name) -Group $Group -Ignored $ignored -Control $control
        $kind = 'resource'
        if ($script:TypeKind.ContainsKey($typeKey)) { $kind = $script:TypeKind[$typeKey] }
        Add-DriftResourceEntry -Row $entry -Type $typeKey -Name ([string]$name) -Kind $kind -Resource $resource
    }
    Complete-DriftControlSet -Group $Group -Control $control -Resource $resource
}

#endregion

#region The score

function Get-DriftSeverity {
    <#
    .SYNOPSIS
        The severity of a drift percentage: ok, warn, critical, or unknown when nothing could be scored.

    .DESCRIPTION
        Above CriticalPercent is critical and above WarnPercent is warn, else ok; the boundaries are not exceeded (20 is ok and 50 is warn at the defaults). The percentage is rounded to
        4 decimals first, away from zero, because that is what the result shows: a value of 20.00004 shows 20 and is ok.

    .PARAMETER Percent
        The percentage on the chosen basis, or $null.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)][AllowNull()][Nullable[double]]$Percent,
        [double]$WarnPercent = 20,
        [double]$CriticalPercent = 50
    )

    if ($null -eq $Percent) { return 'unknown' }
    $shown = Get-DriftRounded -Value ([double]$Percent)
    if ($shown -gt $CriticalPercent) { return 'critical' }
    if ($shown -gt $WarnPercent) { return 'warn' }
    'ok'
}

function Test-DriftAllowed {
    # Whether an allowance of the list names the control: the same kind and the same ref (ignoring case), where the ref is the control's own ref or parent/child. With -ByParent the ref
    # names the parent (the zone of a link).
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [AllowNull()][AllowEmptyCollection()][object[]]$List,
        [Parameter(Mandatory)][string]$Kind,
        [Parameter(Mandatory)][object]$Control,
        [switch]$ByParent
    )

    foreach ($item in $List) {
        if (-not [string]::Equals($item.Kind, $Kind, [System.StringComparison]::OrdinalIgnoreCase)) { continue }
        if ($ByParent) {
            if ($null -ne $Control.Parent -and [string]::Equals($item.Ref, $Control.Parent, [System.StringComparison]::OrdinalIgnoreCase)) { return $true }
            continue
        }
        if ([string]::Equals($item.Ref, $Control.Ref, [System.StringComparison]::OrdinalIgnoreCase)) { return $true }
        if (-not [string]::IsNullOrEmpty($Control.Parent) -and [string]::Equals($item.Ref, ($Control.Parent + '/' + $Control.Name), [System.StringComparison]::OrdinalIgnoreCase)) { return $true }
    }
    $false
}

function Get-DriftControlIndex {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][object]$Set,
        [Parameter(Mandatory)][string]$Category
    )

    $index = [System.Collections.Generic.Dictionary[string, object]]::new([System.StringComparer]::Ordinal)
    foreach ($entry in $Set.Control) {
        if ($entry.Category -cne $Category) { continue }
        $key = $entry.Kind + '|' + $entry.Key
        if (-not $index.ContainsKey($key)) { $index[$key] = $entry }
    }
    , $index
}

# The first member, in the fixed order of the control, in which two controls differ; $null when they do not. A member that an allowance exempts is not looked at.
function Compare-DriftField {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][object]$Source,
        [Parameter(Mandatory)][object]$Twin,
        [Parameter(Mandatory)][object]$Allow
    )

    $exempt = @()
    switch ($Source.Kind) {
        'subnet' { if (Test-DriftAllowed -List $Allow.Omitted -Kind 'subnetLink' -Control $Source) { $exempt = @($Source.External.Keys | Where-Object { $Source.External[$_] }) } }
        'network' { if (Test-DriftAllowed -List $Allow.Omitted -Kind 'peering' -Control $Source) { $exempt = @('peerings') } }
        'virtualMachine' { if (Test-DriftAllowed -List $Allow.Substituted -Kind 'securityType' -Control $Source) { $exempt = @('securityType') } }
    }
    $name = [System.Collections.Generic.List[string]]::new()
    foreach ($member in $Source.Field.Keys) { $name.Add([string]$member) }
    foreach ($member in $Twin.Field.Keys) { if (-not $name.Contains([string]$member)) { $name.Add([string]$member) } }
    foreach ($member in $name) {
        if ($exempt -contains $member) { continue }
        $left = ''
        $right = ''
        if ($Source.Field.Contains($member)) { $left = [string]$Source.Field[$member] }
        if ($Twin.Field.Contains($member)) { $right = [string]$Twin.Field[$member] }
        if (-not [string]::Equals($left, $right, [System.StringComparison]::Ordinal)) { return $member }
    }
    $null
}

function New-DriftChange {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'It builds an object in memory and changes nothing.')]
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][string]$Category,
        [Parameter(Mandatory)][string]$Kind,
        [Parameter(Mandatory)][string]$Ref,
        [Parameter(Mandatory)][ValidateSet('changed', 'missing', 'orphan')][string]$Change,
        [AllowNull()][object]$Field = $null
    )

    [pscustomobject][ordered]@{ controlId = (ConvertTo-DriftText -Text ($Category + '/' + $Kind + '/' + $Ref)); kind = $Change; field = $Field }
}

# The tags of the mirrored resources: each of the twelve mandatory tags that the source resource carries is one control, compared for presence and (unless the key is ignored) value.
function Compare-DriftTag {
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][object]$Source,
        [Parameter(Mandatory)][object]$Twin,
        [Parameter(Mandatory)][AllowEmptyCollection()][string[]]$IgnoredTagValue
    )

    $twinByKey = [System.Collections.Generic.Dictionary[string, object]]::new([System.StringComparer]::Ordinal)
    foreach ($entry in $Twin.Resource) { if (-not $twinByKey.ContainsKey($entry.Key)) { $twinByKey[$entry.Key] = $entry } }
    $change = [System.Collections.Generic.List[object]]::new()
    $total = 0
    foreach ($entry in @($Source.Resource | Sort-Object -Property Key -CaseSensitive)) {
        $twinEntry = $null
        if (-not $twinByKey.TryGetValue($entry.Key, [ref]$twinEntry)) { continue }
        foreach ($tagKey in $script:ForgeTagKey) {
            if (-not $entry.Tag.ContainsKey($tagKey)) { continue }
            $total++
            $field = $null
            if (-not $twinEntry.Tag.ContainsKey($tagKey)) { $field = 'presence' }
            elseif (-not ($IgnoredTagValue | Where-Object { [string]::Equals($_, $tagKey, [System.StringComparison]::OrdinalIgnoreCase) }) -and -not [string]::Equals([string]$entry.Tag[$tagKey], [string]$twinEntry.Tag[$tagKey], [System.StringComparison]::Ordinal)) { $field = 'value' }
            if ($null -ne $field) { $change.Add((New-DriftChange -Category 'tags' -Kind 'tag' -Ref ($entry.Kind + '/' + $entry.Name + '/' + $tagKey) -Change 'changed' -Field $field)) }
        }
    }
    [pscustomobject]@{ Total = $total; Change = $change.ToArray(); Restored = @() }
}

# One category: the controls that exist on both sides are compared; a control of one side only is missing, an orphan, allowed by the plan, or (a source item that the builder does not create)
# restored later.
function Compare-DriftCategory {
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][string]$Name,
        [Parameter(Mandatory)][object]$Source,
        [Parameter(Mandatory)][object]$Twin,
        [Parameter(Mandatory)][object]$Allow,
        [Parameter(Mandatory)][AllowEmptyCollection()][string[]]$IgnoredTagValue
    )

    if ($Name -ceq 'tags') { return Compare-DriftTag -Source $Source -Twin $Twin -IgnoredTagValue $IgnoredTagValue }
    $sourceIndex = Get-DriftControlIndex -Set $Source -Category $Name
    $twinIndex = Get-DriftControlIndex -Set $Twin -Category $Name
    $change = [System.Collections.Generic.List[object]]::new()
    $restored = [System.Collections.Generic.List[object]]::new()
    $total = 0
    foreach ($key in $sourceIndex.Keys) {
        $left = $sourceIndex[$key]
        $right = $null
        if ($twinIndex.TryGetValue($key, [ref]$right)) {
            if (-not $left.Counted) { continue }
            if ((Test-DriftAllowed -List $Allow.Substituted -Kind $left.Kind -Control $left) -or (Test-DriftAllowed -List $Allow.Substituted -Kind $right.Kind -Control $right)) { continue }
            $total++
            $field = Compare-DriftField -Source $left -Twin $right -Allow $Allow
            if ($null -ne $field) { $change.Add((New-DriftChange -Category $Name -Kind $left.Kind -Ref $left.Ref -Change 'changed' -Field $field)) }
            continue
        }
        if (-not $left.Primary) { continue }
        $byParent = ($left.Kind -ceq 'dnsZoneLink')
        if ($byParent -and -not ($left.External.ContainsKey('network') -and $left.External['network'])) { $byParent = $false }
        if ($byParent) { $allowed = Test-DriftAllowed -List $Allow.Omitted -Kind 'dnsZoneLink' -Control $left -ByParent } else { $allowed = Test-DriftAllowed -List $Allow.Omitted -Kind $left.Kind -Control $left }
        if ($allowed -or (Test-DriftAllowed -List $Allow.Substituted -Kind $left.Kind -Control $left)) { continue }
        if ($left.SourceDriven -or $script:BuilderKind -contains $left.Kind) {
            $total++
            $change.Add((New-DriftChange -Category $Name -Kind $left.Kind -Ref $left.Ref -Change 'missing'))
            continue
        }
        $restored.Add([pscustomobject][ordered]@{ kind = $left.Kind; ref = $left.Ref; reason = 'restored-later' })
    }
    foreach ($key in $twinIndex.Keys) {
        $right = $twinIndex[$key]
        if ($sourceIndex.ContainsKey($key) -or -not $right.Primary -or $right.SourceDriven) { continue }
        if ((Test-DriftAllowed -List $Allow.Added -Kind $right.Kind -Control $right) -or (Test-DriftAllowed -List $Allow.Substituted -Kind $right.Kind -Control $right)) { continue }
        $total++
        $change.Add((New-DriftChange -Category $Name -Kind $right.Kind -Ref $right.Ref -Change 'orphan'))
    }
    [pscustomobject]@{ Total = $total; Change = $change.ToArray(); Restored = $restored.ToArray() }
}

function Get-DriftAllowanceIndex {
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([Parameter(Mandatory)][object]$Plan)

    $omitted = [System.Collections.Generic.List[object]]::new()
    $substituted = [System.Collections.Generic.List[object]]::new()
    $added = [System.Collections.Generic.List[object]]::new()
    foreach ($item in @($Plan.Allowance)) {
        switch ($item.Origin) {
            'omitted' { $omitted.Add($item) }
            'substituted' { $substituted.Add($item) }
            'added' { $added.Add($item) }
        }
    }
    [pscustomobject]@{ Omitted = $omitted.ToArray(); Substituted = $substituted.ToArray(); Added = $added.ToArray() }
}

function Get-TwinDriftScore {
    <#
    .SYNOPSIS
        Scores the difference between two control sets, given the twin plan: pure, no clock and no I/O.

    .DESCRIPTION
        For each category: not-applicable (by-design for rbac and policies in the isolated-twin profile, not-selected, source-absent, or no-controls when no control is compared), unknown
        (the reason is in -Unknown, or twin-absent when -Skipped) or compared. A control is compared when it exists on both sides or is counted missing (the source has it, the builder
        creates its kind and the plan does not allow it) or orphan (only the twin has it and the plan does not allow it); an allowed item is neither compared nor counted; a source item
        of a kind that the builder does not create is allowed as restored-later. In rbac and policies a twin-only item is ignored.

        ratioPercent is the changed controls over the compared controls of all compared categories times 100; weightedPercent applies the weights of the compared categories, renormalized,
        to each category's changed ratio (when those weights add up to 0 it is the ratio). Both are rounded to 4 decimals and the severity is judged on the rounded value of the chosen basis.
        With no compared category: unknown (score null) when a category is unknown, else scored with 0 and ok. -SourceAbsent is case E1 of the drift specification: scored 100 and critical. -Skipped is E2: skipped.

    .PARAMETER Source
        The control set of the source side (ConvertTo-ControlSet).

    .PARAMETER Twin
        The control set of the twin side.

    .PARAMETER Plan
        The result of Read-DriftPlan.

    .PARAMETER Unknown
        A dictionary of category id to the reason (source-not-in-topology, max-items, unreadable, not-converged) that the category could not be read.

    .OUTPUTS
        A [pscustomobject] with State, Score (ratioPercent, weightedPercent, lowerBound; null unless scored), Severity, Category (id, state, reason, controls, weight, changes) and
        Allowance (kind, ref, reason).
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][object]$Source,
        [Parameter(Mandatory)][object]$Twin,
        [Parameter(Mandatory)][object]$Plan,
        [ValidateSet('isolated-twin', 'full')][string]$ProfileId = 'isolated-twin',
        [string[]]$Category = $script:CategoryId,
        [System.Collections.IDictionary]$Weight = $script:DefaultWeight,
        [double]$WarnPercent = 20,
        [double]$CriticalPercent = 50,
        [ValidateSet('ratio', 'weighted')][string]$Basis = 'ratio',
        [string[]]$IgnoredTagValue = $script:DefaultIgnoredTagValue,
        [System.Collections.IDictionary]$Unknown = @{},
        [switch]$SourceAbsent,
        [switch]$Skipped
    )

    $allow = Get-DriftAllowanceIndex -Plan $Plan
    $selected = [System.Collections.Generic.HashSet[string]]::new([string[]]$Category, [System.StringComparer]::Ordinal)
    $categoryOut = [System.Collections.Generic.List[object]]::new()
    $restored = [System.Collections.Generic.List[object]]::new()
    $compared = [System.Collections.Generic.List[object]]::new()
    $unknownCount = 0
    foreach ($id in $script:CategoryId) {
        $categoryWeight = [double]$Weight[$id]
        $state = 'compared'
        $reason = $null
        $total = 0
        $change = @()
        if ($ProfileId -ceq 'isolated-twin' -and $script:ByDesignCategory -contains $id) { $state = 'not-applicable'; $reason = 'by-design' }
        elseif (-not $selected.Contains($id)) { $state = 'not-applicable'; $reason = 'not-selected' }
        elseif ($SourceAbsent) { $state = 'not-applicable'; $reason = 'source-absent' }
        elseif ($Skipped) { $state = 'unknown'; $reason = 'twin-absent' }
        elseif ($Unknown.Contains($id)) { $state = 'unknown'; $reason = [string]$Unknown[$id] }
        else {
            $result = Compare-DriftCategory -Name $id -Source $Source -Twin $Twin -Allow $allow -IgnoredTagValue $IgnoredTagValue
            foreach ($entry in $result.Restored) { $restored.Add($entry) }
            $total = [int]$result.Total
            $change = @(Get-DriftOrdered -InputObject $result.Change -Key { param($entry) $entry.controlId })
            if ($total -eq 0) { $state = 'not-applicable'; $reason = 'no-controls' }
        }
        if ($state -ceq 'unknown') { $unknownCount++ }
        if ($state -ceq 'compared') { $compared.Add([pscustomobject]@{ Total = $total; Changed = $change.Count; Weight = $categoryWeight }) }
        $categoryOut.Add([pscustomobject][ordered]@{
                id       = $id
                state    = $state
                reason   = $reason
                controls = [pscustomobject][ordered]@{ total = $total; changed = $change.Count }
                weight   = $Weight[$id]
                changes  = $change
            })
    }

    $changedAll = 0
    $totalAll = 0
    $weightSum = 0.0
    $weightedSum = 0.0
    foreach ($entry in $compared) {
        $changedAll += $entry.Changed
        $totalAll += $entry.Total
        $weightSum += $entry.Weight
        $weightedSum += $entry.Weight * ($entry.Changed * 100.0 / $entry.Total)
    }
    $score = $null
    $severity = 'unknown'
    $stateOut = 'scored'
    if ($Skipped) { $stateOut = 'skipped' }
    elseif ($SourceAbsent) {
        $score = [pscustomobject][ordered]@{ ratioPercent = 100.0; weightedPercent = 100.0; lowerBound = $false }
        $severity = 'critical'
    }
    elseif ($compared.Count -eq 0 -and $unknownCount -gt 0) { $stateOut = 'unknown' }
    else {
        $ratio = 0.0
        $weighted = 0.0
        if ($totalAll -gt 0) {
            $ratio = Get-DriftRounded -Value ($changedAll * 100.0 / $totalAll)
            $weighted = $ratio
            if ($weightSum -gt 0) { $weighted = Get-DriftRounded -Value ($weightedSum / $weightSum) }
        }
        $score = [pscustomobject][ordered]@{ ratioPercent = $ratio; weightedPercent = $weighted; lowerBound = ($unknownCount -gt 0) }
        $driving = $ratio
        if ($Basis -ceq 'weighted') { $driving = $weighted }
        $severity = Get-DriftSeverity -Percent $driving -WarnPercent $WarnPercent -CriticalPercent $CriticalPercent
    }

    $allowanceOut = [System.Collections.Generic.List[object]]::new()
    foreach ($item in @($Plan.Allowance)) {
        $allowanceOut.Add([pscustomobject][ordered]@{ kind = (ConvertTo-DriftText -Text $item.Kind -MaxLength 64); ref = (ConvertTo-DriftText -Text $item.Ref); reason = (ConvertTo-DriftText -Text $item.Reason -MaxLength 256) })
    }
    foreach ($entry in @(Get-DriftOrdered -InputObject $restored.ToArray() -Key { param($item) $item.kind + [string][char]0 + $item.ref })) {
        $allowanceOut.Add([pscustomobject][ordered]@{ kind = (ConvertTo-DriftText -Text $entry.kind -MaxLength 64); ref = (ConvertTo-DriftText -Text $entry.ref); reason = $entry.reason })
    }
    [pscustomobject][ordered]@{ State = $stateOut; Score = $score; Severity = $severity; Category = $categoryOut.ToArray(); Allowance = $allowanceOut.ToArray() }
}

#endregion

#region The result document and its finding

function Get-DriftSchemaText {
    [CmdletBinding()]
    [OutputType([string])]
    param()

    if ($null -ne $script:SchemaText) { return $script:SchemaText }
    if (-not (Test-Path -LiteralPath $script:SchemaPath -PathType Leaf)) { throw (New-DriftError -ErrorId 'DriftSchemaInvalid' -Message 'The schema file of the drift result is missing.') }
    $text = [System.IO.File]::ReadAllText($script:SchemaPath)
    # A schema that cannot be parsed makes Test-Json answer true for every document and one that accepts everything is as bad: both are refused here.
    if ([bool]('{}' | Test-Json -Schema $text -ErrorAction SilentlyContinue)) { throw (New-DriftError -ErrorId 'DriftSchemaInvalid' -Message 'The schema of the drift result accepts an empty object.') }
    $script:SchemaText = $text
    $text
}

function Test-TwinDriftResult {
    <#
    .SYNOPSIS
        Checks a TwinDriftResult against its schema and its own arithmetic.

    .DESCRIPTION
        The result is an object (-Result), JSON text (-Json) or a file (-Path). The verdict is the boolean of Test-Json (a violation of "not" has no message), plus: readAt is a date and a
        time that exist, and for each category the number of changes equals controls.changed and controls.changed is at most controls.total. Garbage in is Valid false and never an
        exception; a schema that is missing or accepts everything raises DriftSchemaInvalid.

    .OUTPUTS
        A [pscustomobject] with Valid and Errors.
    #>
    [CmdletBinding(DefaultParameterSetName = 'Result')]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory, ParameterSetName = 'Result')][AllowNull()][object]$Result,
        [Parameter(Mandatory, ParameterSetName = 'Json')][AllowNull()][AllowEmptyString()][string]$Json,
        [Parameter(Mandatory, ParameterSetName = 'Path')][string]$Path
    )

    $schema = Get-DriftSchemaText
    $fail = { param([string]$Message) [pscustomobject][ordered]@{ Valid = $false; Errors = @($Message) } }
    $text = $null
    switch ($PSCmdlet.ParameterSetName) {
        'Json' { $text = $Json }
        'Path' {
            try { $text = [System.IO.File]::ReadAllText($ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($Path)) }
            catch { return & $fail 'The file of the result cannot be read.' }
        }
        default {
            if (-not (Test-DriftObject -Value $Result)) { return & $fail 'The result is not an object.' }
            try { $text = ConvertTo-ScanJson -InputObject $Result -Depth 20 }
            catch { return & $fail 'The result cannot be written as JSON.' }
        }
    }
    if ([string]::IsNullOrWhiteSpace($text)) { return & $fail 'The document is empty.' }
    $verdict = $false
    try { $verdict = [bool]($text | Test-Json -Schema $schema -ErrorAction SilentlyContinue) }
    catch { return & $fail 'The document could not be checked against the schema.' }
    if (-not $verdict) { return & $fail 'The document does not match the schema.' }

    $document = $null
    try { $document = ConvertFrom-DriftJsonNode -Node ([System.Text.Json.Nodes.JsonNode]::Parse($text)) }
    catch { return & $fail 'The document is not valid JSON.' }
    $stamp = [string](Get-DriftMember -InputObject $document -Name 'readAt')
    $parsed = [datetime]::MinValue
    if (-not [datetime]::TryParseExact($stamp, "yyyy-MM-dd'T'HH:mm:ss'Z'", [System.Globalization.CultureInfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::AdjustToUniversal, [ref]$parsed)) {
        return & $fail 'readAt is not a date and a time that exist.'
    }
    $categoryList = Get-DriftMember -InputObject $document -Name 'categories'
    foreach ($entry in $categoryList) {
        $changed = [long](Get-DriftPath -InputObject $entry -Path 'controls.changed')
        $changeList = Get-DriftMember -InputObject $entry -Name 'changes'
        $count = @($changeList).Count
        if ($changed -ne $count) { return & $fail ('The category ' + [string](Get-DriftMember -InputObject $entry -Name 'id') + ' lists ' + $count + ' changes and counts ' + $changed + '.') }
        if ($changed -gt [long](Get-DriftPath -InputObject $entry -Path 'controls.total')) { return & $fail ('The category ' + [string](Get-DriftMember -InputObject $entry -Name 'id') + ' counts more changed controls than controls.') }
    }
    [pscustomobject][ordered]@{ Valid = $true; Errors = @() }
}

function New-DriftFinding {
    <#
    .SYNOPSIS
        The one finding of a warn or critical result; $null for any other severity.

    .DESCRIPTION
        id twin-drift, severity medium for warn and critical for critical, category configuration, a title with the driving percentage, the basis and the counts of each compared category (never
        a resource name), no resourceRef and no evidenceRef, a fixed remediation and a fixed confidence.

    .PARAMETER Drift
        A TwinDriftResult (the document, as an object).
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'It builds an object in memory and changes nothing.')]
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([Parameter(Mandatory)][object]$Drift)

    $severity = [string](Get-DriftMember -InputObject $Drift -Name 'severity')
    if ($severity -cne 'warn' -and $severity -cne 'critical') { return $null }
    $basis = [string](Get-DriftPath -InputObject $Drift -Path 'thresholds.basis')
    $score = Get-DriftMember -InputObject $Drift -Name 'score'
    $percent = [double](Get-DriftMember -InputObject $score -Name 'ratioPercent')
    if ($basis -ceq 'weighted') { $percent = [double](Get-DriftMember -InputObject $score -Name 'weightedPercent') }
    $categoryList = Get-DriftMember -InputObject $Drift -Name 'categories'
    $part = @(foreach ($entry in $categoryList) {
            if ([string](Get-DriftMember -InputObject $entry -Name 'state') -ceq 'compared') {
                '{0} {1}/{2}' -f [string](Get-DriftMember -InputObject $entry -Name 'id'), [string](Get-DriftPath -InputObject $entry -Path 'controls.changed'), [string](Get-DriftPath -InputObject $entry -Path 'controls.total')
            }
        })
    $tail = $part -join ', '
    if ([string](Get-DriftPath -InputObject $Drift -Path 'sides.source') -ceq 'absent') { $tail = 'the source resource group was not found' }
    $word = 'warn'
    $level = 'medium'
    if ($severity -ceq 'critical') { $word = 'critical'; $level = 'critical' }
    $title = 'Twin drift is {0} on the {1} basis at {2}%: {3}' -f $word, $basis, $percent.ToString('0.####', [System.Globalization.CultureInfo]::InvariantCulture), $tail
    [pscustomobject][ordered]@{ id = 'twin-drift'; severity = $level; category = 'configuration'; title = $title; remediation = $script:FindingRemediation; confidence = $script:FindingConfidence }
}

#endregion

#region Reading

function Test-DriftDeadlinePassed {
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [Parameter(Mandatory)][pscustomobject]$Context,
        [Parameter(Mandatory)][scriptblock]$UtcNow
    )

    $deadline = Get-DriftMember -InputObject $Context -Name 'DeadlineUtc'
    if ($deadline -isnot [datetime]) { return $false }
    ([datetime](& $UtcNow)).ToUniversalTime() -ge $deadline.ToUniversalTime()
}

function Test-DriftGroupName {
    [CmdletBinding()]
    [OutputType([bool])]
    param([AllowNull()][object]$Name)

    $Name -is [string] -and [regex]::IsMatch($Name, $script:GroupNamePattern, [System.Text.RegularExpressions.RegexOptions]::CultureInvariant)
}

# The HTTP status of a failure of the Azure door, or null when it has none.
function Get-DriftFailureCode {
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

function Get-DriftReadFailure {
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][string]$Reason,
        [Parameter(Mandatory)][string]$Detail,
        [bool]$Role = $false
    )

    [pscustomobject][ordered]@{ Failed = $true; Reason = $Reason; Detail = $Detail; Role = $Role; Row = @(); Cut = $false }
}

# What a failure of the door means: a passed deadline is timeout, everything else is unreadable (a 401 or a 403 is also marked as a role problem).
function Get-DriftFailureKind {
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([Parameter(Mandatory)][System.Management.Automation.ErrorRecord]$ErrorRecord)

    $exception = $ErrorRecord.Exception
    while ($null -ne $exception) {
        if ($exception -is [ScanDeadlineExceeded]) { return Get-DriftReadFailure -Reason 'timeout' -Detail 'deadline' }
        if ($exception -is [ScanAzRestRefused]) { return Get-DriftReadFailure -Reason 'unreadable' -Detail 'refused' }
        $exception = $exception.InnerException
    }
    $code = Get-DriftFailureCode -ErrorRecord $ErrorRecord
    if ($null -eq $code) { return Get-DriftReadFailure -Reason 'unreadable' -Detail 'unexpected' }
    Get-DriftReadFailure -Reason 'unreadable' -Detail ('http-' + $code.ToString([System.Globalization.CultureInfo]::InvariantCulture)) -Role ($code -eq 401 -or $code -eq 403)
}

function Invoke-DriftReadWithBackoff {
    <#
    .SYNOPSIS
        One Resource Graph query, with the retry of the engine: an HTTP 429 is tried again.

    .DESCRIPTION
        Up to three attempts ($script:RetryAttempts) with one and then two seconds ($script:RetryDelaySeconds) between them, through the sleeper; every other failure, a 401 and a 403
        included, goes straight to the caller, and a deadline that has passed after a wait is the typed ScanDeadlineExceeded. The attempts that are sent are counted in State.Queries. The
        constants are the program's (the topology reader holds the same): a coherence test compares them.

    .PARAMETER Sleeper
        The wait between two attempts, called with the seconds. The default is a real wait.

    .PARAMETER UtcNow
        The clock, returning a [datetime]. The default is the real one.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][pscustomobject]$Context,
        [Parameter(Mandatory)][string]$Query,
        [Parameter(Mandatory)][int]$PageSize,
        [Parameter(Mandatory)][int]$MaxPages,
        [pscustomobject]$State = ([pscustomobject]@{ Queries = 0 }),
        [scriptblock]$Sleeper = { param([double]$Seconds) Start-Sleep -Seconds $Seconds },
        [scriptblock]$UtcNow = { [datetime]::UtcNow }
    )

    for ($attempt = 1; $attempt -le $script:RetryAttempts; $attempt++) {
        $State.Queries++
        try {
            return Invoke-ScanAzGraph -Context $Context -Query $Query -PageSize $PageSize -MaxPages $MaxPages
        }
        catch {
            $code = Get-DriftFailureCode -ErrorRecord $_
            if ($code -ne 429 -or $attempt -ge $script:RetryAttempts) { throw }
            & $Sleeper $script:RetryDelaySeconds[$attempt - 1]
            if (Test-DriftDeadlinePassed -Context $Context -UtcNow $UtcNow) { throw [ScanDeadlineExceeded]::new('The deadline passed while the query waited to be tried again.') }
        }
    }
}

function Read-DriftSide {
    <#
    .SYNOPSIS
        Reads one table of one group through Resource Graph, cut at the cap, and never throws for a failure of the read.

    .DESCRIPTION
        -Table is resourcecontainers (the row of the group: cap 5), resources, authorizationresources or policyresources (the queries of the drift specification, with the fixed projections). The group name
        must match the pattern of the reader before it becomes a literal in the query (ArgumentException otherwise, before any call). The page size is the lesser of MaxItems and 1000 and
        the page count is the ceiling of MaxItems over the page size; a cut or truncated read is Cut; a deadline that passes during the read is a failure with Reason timeout, never a cut.

    .OUTPUTS
        A [pscustomobject] with Failed, Reason (timeout or unreadable), Detail (deadline, refused, unexpected, http-NNN), Role (a 401 or a 403), Row and Cut.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][pscustomobject]$Context,
        [Parameter(Mandatory)][string]$Group,
        [Parameter(Mandatory)][ValidateSet('resourcecontainers', 'resources', 'authorizationresources', 'policyresources')][string]$Table,
        [ValidateRange(1, 2000)][int]$MaxItems = $script:DefaultMaxItems,
        [pscustomobject]$State = ([pscustomobject]@{ Queries = 0 }),
        [scriptblock]$Sleeper = { param([double]$Seconds) Start-Sleep -Seconds $Seconds },
        [scriptblock]$UtcNow = { [datetime]::UtcNow }
    )

    if (-not (Test-DriftGroupName -Name $Group)) { throw [System.ArgumentException]::new('The group name is not a valid resource group name.', 'Group') }
    $query = $script:TableQuery[$Table]
    if ($query.Contains('{subscription}')) {
        $subscription = Get-DriftMember -InputObject $Context -Name 'SubscriptionId'
        if ($subscription -isnot [string] -or -not [regex]::IsMatch($subscription, $script:SubscriptionPattern, [System.Text.RegularExpressions.RegexOptions]::CultureInvariant)) {
            throw [System.ArgumentException]::new('The context needs a lower-case subscription id.', 'Context')
        }
        $query = $query.Replace('{subscription}', $subscription.ToLowerInvariant())
    }
    $query = $query.Replace('{group}', $Group)
    $cap = $MaxItems
    if ($Table -ceq $script:TableGroup) { $cap = $script:GroupQueryCap }
    if (Test-DriftDeadlinePassed -Context $Context -UtcNow $UtcNow) { return Get-DriftReadFailure -Reason 'timeout' -Detail 'deadline' }
    $pageSize = [System.Math]::Min($cap, $script:PageSizeLimit)
    $pageCount = [int][System.Math]::Floor(($cap + $pageSize - 1) / [double]$pageSize)
    try {
        $answer = Invoke-DriftReadWithBackoff -Context $Context -Query $query -PageSize $pageSize -MaxPages $pageCount -State $State -Sleeper $Sleeper -UtcNow $UtcNow
    }
    catch {
        return Get-DriftFailureKind -ErrorRecord $_
    }
    $row = @()
    $rows = Get-DriftMember -InputObject $answer -Name 'Rows'
    if (Test-DriftList -Value $rows) { $row = @($rows) }
    $cut = (Get-DriftMember -InputObject $answer -Name 'Truncated') -eq $true
    if ($cut -and (Test-DriftDeadlinePassed -Context $Context -UtcNow $UtcNow)) { return Get-DriftReadFailure -Reason 'timeout' -Detail 'deadline' }
    if ($row.Count -gt $cap) {
        $row = @($row[0..($cap - 1)])
        $cut = $true
    }
    [pscustomobject][ordered]@{ Failed = $false; Reason = $null; Detail = $null; Role = $false; Row = $row; Cut = $cut }
}

function Find-DriftGroupRow {
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Row,
        [Parameter(Mandatory)][string]$Group
    )

    foreach ($entry in $Row) {
        $found = Get-DriftMember -InputObject $entry -Name 'name'
        if ($found -is [string] -and [string]::Equals($found, $Group, [System.StringComparison]::OrdinalIgnoreCase)) { return $true }
    }
    $false
}

# The twin is converged when every resource that the plan builds is there, by type and name ignoring case; extra resources do not matter.
function Test-DriftConverged {
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Row,
        [Parameter(Mandatory)][AllowEmptyCollection()][object[]]$ExpectedName
    )

    $present = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
    foreach ($entry in $Row) {
        $type = Get-DriftMember -InputObject $entry -Name 'type'
        $name = Get-DriftMember -InputObject $entry -Name 'name'
        if ($type -is [string] -and $name -is [string]) { [void]$present.Add($type.ToLowerInvariant() + '|' + $name.ToLowerInvariant()) }
    }
    foreach ($expected in $ExpectedName) {
        if (-not $present.Contains(([string]$expected.Type).ToLowerInvariant() + '|' + ([string]$expected.Name).ToLowerInvariant())) { return $false }
    }
    $true
}

# The poll of the twin: the row of the group first, then the resources until every name of the plan is there. It ends when the twin converged, when ConvergeSeconds are over
# (absent: no row of the group, E2; not-converged: the row without the names), when the deadline of the context passes first (timeout) or when a read fails or is cut. The interval is
# a constant, the wait and the clock are injected, and a counter ends the loop if a test double never lets the time pass.
function Wait-DriftTwin {
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][pscustomobject]$Context,
        [Parameter(Mandatory)][string]$Group,
        [Parameter(Mandatory)][AllowEmptyCollection()][object[]]$ExpectedName,
        [Parameter(Mandatory)][pscustomobject]$Setting,
        [Parameter(Mandatory)][pscustomobject]$State,
        [Parameter(Mandatory)][scriptblock]$Sleeper,
        [Parameter(Mandatory)][scriptblock]$UtcNow
    )

    $start = ([datetime](& $UtcNow)).ToUniversalTime()
    $limit = $start.AddSeconds($Setting.ConvergeSeconds)
    $deadline = Get-DriftMember -InputObject $Context -Name 'DeadlineUtc'
    if ($deadline -is [datetime]) { $deadline = $deadline.ToUniversalTime() } else { $deadline = $null }
    $present = $false
    $turn = 0
    while ($true) {
        if (Test-DriftDeadlinePassed -Context $Context -UtcNow $UtcNow) { return [pscustomobject]@{ Outcome = 'timeout'; Row = @(); Failure = (Get-DriftReadFailure -Reason 'timeout' -Detail 'deadline') } }
        $groupRead = Read-DriftSide -Context $Context -Group $Group -Table $script:TableGroup -State $State -Sleeper $Sleeper -UtcNow $UtcNow
        if ($groupRead.Failed) { return [pscustomobject]@{ Outcome = $(if ($groupRead.Reason -ceq 'timeout') { 'timeout' } else { 'failed' }); Row = @(); Failure = $groupRead } }
        $present = Find-DriftGroupRow -Row $groupRead.Row -Group $Group
        if ($present) {
            $read = Read-DriftSide -Context $Context -Group $Group -Table $script:TableResource -MaxItems $Setting.MaxItems -State $State -Sleeper $Sleeper -UtcNow $UtcNow
            if ($read.Failed) { return [pscustomobject]@{ Outcome = $(if ($read.Reason -ceq 'timeout') { 'timeout' } else { 'failed' }); Row = @(); Failure = $read } }
            if ($read.Cut) { return [pscustomobject]@{ Outcome = 'cut'; Row = $read.Row; Failure = $null } }
            if (Test-DriftConverged -Row $read.Row -ExpectedName $ExpectedName) { return [pscustomobject]@{ Outcome = 'converged'; Row = $read.Row; Failure = $null } }
        }
        $now = ([datetime](& $UtcNow)).ToUniversalTime()
        if ($null -ne $deadline -and $now -ge $deadline) { return [pscustomobject]@{ Outcome = 'timeout'; Row = @(); Failure = (Get-DriftReadFailure -Reason 'timeout' -Detail 'deadline') } }
        $turn++
        if ($now -ge $limit -or $turn -gt $Setting.ConvergeSeconds + 3) { break }
        $wait = [System.Math]::Min([double]$script:ConvergeIntervalSeconds, ($limit - $now).TotalSeconds)
        if ($null -ne $deadline) { $wait = [System.Math]::Min($wait, ($deadline - $now).TotalSeconds) }
        & $Sleeper $wait
    }
    $outcome = 'absent'
    if ($present) { $outcome = 'not-converged' }
    [pscustomobject]@{ Outcome = $outcome; Row = @(); Failure = $null }
}

#endregion

#region The options and the run

function Test-DriftNumber {
    [CmdletBinding()]
    [OutputType([bool])]
    param([AllowNull()][object]$Value)

    if ($Value -is [double] -or $Value -is [single]) { return (-not [double]::IsNaN([double]$Value) -and -not [double]::IsInfinity([double]$Value)) }
    $Value -is [int] -or $Value -is [long] -or $Value -is [decimal]
}

function Test-DriftWhole {
    [CmdletBinding()]
    [OutputType([bool])]
    param([AllowNull()][object]$Value)

    $Value -is [int] -or $Value -is [long]
}

function Test-DriftTextList {
    # A list of at least -Minimum items that are all text (not empty, at most 512 characters).
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [AllowNull()][object]$Value,
        [int]$Minimum = 0
    )

    if (-not (Test-DriftList -Value $Value)) { return $false }
    $count = 0
    foreach ($item in $Value) {
        if ($item -isnot [string] -or $item.Length -eq 0 -or $item.Length -gt 512) { return $false }
        $count++
    }
    $count -ge $Minimum
}

# The settings of the run: the options of the descriptor, checked by name (case-sensitive), type and range. A problem is a short token that names the option and never its value.
function Resolve-DriftSetting {
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([AllowNull()][System.Collections.IDictionary]$Options)

    $setting = [pscustomobject][ordered]@{
        Problem         = $null
        ProfileId       = 'isolated-twin'
        WarnPercent     = 20.0
        CriticalPercent = 50.0
        Basis           = 'ratio'
        Weight          = $script:DefaultWeight
        Category        = [string[]]$script:CategoryId
        IgnoredField    = [string[]]$script:DefaultIgnoredField
        IgnoredTagValue = [string[]]$script:DefaultIgnoredTagValue
        SourceFrom      = 'live'
        ConvergeSeconds = $script:DefaultConvergeSeconds
        MaxItems        = $script:DefaultMaxItems
    }
    if ($null -eq $Options) { return $setting }
    foreach ($key in $Options.Keys) {
        if ($key -isnot [string] -or $script:OptionName -cnotcontains $key) { $setting.Problem = 'unknown-option'; return $setting }
    }
    if ($Options.Contains('profile')) {
        $value = $Options['profile']
        if ($value -isnot [string] -or $script:ProfileId -cnotcontains $value) { $setting.Problem = 'profile-option'; return $setting }
        $setting.ProfileId = $value
    }
    foreach ($name in @('warnPercent', 'criticalPercent')) {
        if ($Options.Contains($name)) {
            if (-not (Test-DriftNumber -Value $Options[$name])) { $setting.Problem = 'thresholds-option'; return $setting }
            if ($name -ceq 'warnPercent') { $setting.WarnPercent = [double]$Options[$name] } else { $setting.CriticalPercent = [double]$Options[$name] }
        }
    }
    if (-not ($setting.WarnPercent -ge 0 -and $setting.WarnPercent -lt $setting.CriticalPercent -and $setting.CriticalPercent -le 100)) { $setting.Problem = 'thresholds-option'; return $setting }
    if ($Options.Contains('thresholdBasis')) {
        $value = $Options['thresholdBasis']
        if ($value -isnot [string] -or @('ratio', 'weighted') -cnotcontains $value) { $setting.Problem = 'basis-option'; return $setting }
        $setting.Basis = $value
    }
    if ($Options.Contains('weights')) {
        $value = $Options['weights']
        if (-not (Test-DriftObject -Value $value)) { $setting.Problem = 'weights-option'; return $setting }
        $member = Get-DriftObjectMember -InputObject $value
        $map = [ordered]@{}
        $sum = 0.0
        foreach ($entry in $member) {
            if ($script:CategoryId -cnotcontains $entry.Name -or $map.Contains($entry.Name) -or -not (Test-DriftNumber -Value $entry.Value) -or [double]$entry.Value -lt 0) { $setting.Problem = 'weights-option'; return $setting }
            $map[$entry.Name] = $entry.Value
            $sum += [double]$entry.Value
        }
        if ($map.Count -ne $script:CategoryId.Count -or $sum -le 0) { $setting.Problem = 'weights-option'; return $setting }
        $ordered = [ordered]@{}
        foreach ($id in $script:CategoryId) { $ordered[$id] = $map[$id] }
        $setting.Weight = $ordered
    }
    if ($Options.Contains('categories')) {
        $value = $Options['categories']
        if (-not (Test-DriftTextList -Value $value -Minimum 1)) { $setting.Problem = 'categories-option'; return $setting }
        $seen = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
        foreach ($item in $value) {
            if ($script:CategoryId -cnotcontains $item -or -not $seen.Add($item)) { $setting.Problem = 'categories-option'; return $setting }
        }
        $setting.Category = [string[]]@($value)
    }
    if ($Options.Contains('ignoredFields')) {
        $value = $Options['ignoredFields']
        if (-not (Test-DriftTextList -Value $value)) { $setting.Problem = 'ignored-fields-option'; return $setting }
        foreach ($required in $script:DefaultIgnoredField) {
            if (@($value) -cnotcontains $required) { $setting.Problem = 'ignored-fields-option'; return $setting }
        }
        $setting.IgnoredField = [string[]]@($value)
    }
    if ($Options.Contains('ignoredTagValues')) {
        $value = $Options['ignoredTagValues']
        if (-not (Test-DriftTextList -Value $value)) { $setting.Problem = 'ignored-tag-values-option'; return $setting }
        $setting.IgnoredTagValue = [string[]]@($value)
    }
    if ($Options.Contains('sourceFrom')) {
        $value = $Options['sourceFrom']
        if ($value -isnot [string] -or @('live', 'topology') -cnotcontains $value) { $setting.Problem = 'source-from-option'; return $setting }
        $setting.SourceFrom = $value
    }
    if ($Options.Contains('convergeSeconds')) {
        $value = $Options['convergeSeconds']
        if (-not (Test-DriftWhole -Value $value) -or $value -lt 0 -or $value -gt $script:ConvergeSecondsLimit) { $setting.Problem = 'converge-option'; return $setting }
        $setting.ConvergeSeconds = [int]$value
    }
    if ($Options.Contains('maxItems')) {
        $value = $Options['maxItems']
        if (-not (Test-DriftWhole -Value $value) -or $value -lt 1 -or $value -gt $script:MaxItemsLimit) { $setting.Problem = 'max-items-option'; return $setting }
        $setting.MaxItems = [int]$value
    }
    $setting
}

# The groups: the source group is spec.source.production of the manifest, else the source group of the context (a value that is there and is not a group name is a problem, with no fall
# back); the twin group is the twin group of the context. The source group is not needed when the source is the topology document.
function Resolve-DriftGroup {
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][pscustomobject]$Context,
        [Parameter(Mandatory)][string]$SourceFrom
    )

    $twin = Get-DriftMember -InputObject $Context -Name 'TwinRg'
    if (-not (Test-DriftGroupName -Name $twin)) { return [pscustomobject]@{ Problem = 'group-name'; Source = $null; Twin = $null } }
    $source = $null
    if ($SourceFrom -ceq 'live') {
        $production = Get-DriftPath -InputObject $Context -Path 'Manifest.spec.source.production'
        if ($null -ne $production) {
            if (-not (Test-DriftGroupName -Name $production)) { return [pscustomobject]@{ Problem = 'manifest-group'; Source = $null; Twin = $null } }
            $source = [string]$production
        }
        else {
            $cell = Get-DriftMember -InputObject $Context -Name 'SourceCellRg'
            if ($null -eq $cell) { return [pscustomobject]@{ Problem = 'no-source-group'; Source = $null; Twin = $null } }
            if (-not (Test-DriftGroupName -Name $cell)) { return [pscustomobject]@{ Problem = 'group-name'; Source = $null; Twin = $null } }
            $source = [string]$cell
        }
    }
    [pscustomobject]@{ Problem = $null; Source = $source; Twin = [string]$twin }
}

function Get-DriftRun {
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][ValidateSet('complete', 'partial', 'unavailable')][string]$State,
        [string]$Reason,
        [string]$Detail,
        [AllowNull()][object]$Drift = $null,
        [int]$Queries = 0
    )

    $reasonValue = $null
    if (-not [string]::IsNullOrEmpty($Reason)) { $reasonValue = $Reason }
    $detailValue = $null
    if (-not [string]::IsNullOrEmpty($Detail)) { $detailValue = $Detail }
    [pscustomobject][ordered]@{ State = $State; Reason = $reasonValue; Detail = $detailValue; Drift = $Drift; Queries = $Queries }
}

function Add-DriftUnknown {
    # Marks the categories that a table feeds as unknown, the first reason of a category standing.
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][hashtable]$Unknown,
        [Parameter(Mandatory)][string]$Table,
        [Parameter(Mandatory)][string]$Reason
    )

    foreach ($id in $script:TableCategory[$Table]) { if (-not $Unknown.ContainsKey($id)) { $Unknown[$id] = $Reason } }
}

# The module state of a result: scored with no unknown category is complete, scored with one is partial, unknown and skipped are unavailable.
function Get-DriftModuleState {
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][object]$Drift,
        [Parameter(Mandatory)][pscustomobject]$Flag
    )

    $state = [string](Get-DriftMember -InputObject $Drift -Name 'state')
    if ($state -ceq 'skipped') { return [pscustomobject]@{ State = 'unavailable'; Reason = 'twin-not-provisioned'; Detail = 'twin-absent' } }
    $categoryList = Get-DriftMember -InputObject $Drift -Name 'categories'
    $unknownReason = @(foreach ($entry in $categoryList) {
            if ([string](Get-DriftMember -InputObject $entry -Name 'state') -ceq 'unknown') { [string](Get-DriftMember -InputObject $entry -Name 'reason') }
        })
    if ($state -ceq 'scored') {
        if ($unknownReason.Count -eq 0) { return [pscustomobject]@{ State = 'complete'; Reason = $null; Detail = $null } }
        $reason = 'max-items'
        foreach ($item in $unknownReason) { if ($item -cne 'max-items') { $reason = 'drift-side-unreadable' } }
        return [pscustomobject]@{ State = 'partial'; Reason = $reason; Detail = $null }
    }
    if ($Flag.Role) { return [pscustomobject]@{ State = 'unavailable'; Reason = 'role'; Detail = 'unreadable' } }
    if ($Flag.NotConverged) { return [pscustomobject]@{ State = 'unavailable'; Reason = 'drift-side-unreadable'; Detail = 'not-converged' } }
    $only = 'drift-side-unreadable'
    if ($unknownReason.Count -gt 0 -and @($unknownReason | Where-Object { $_ -cne 'max-items' }).Count -eq 0) { $only = 'max-items' }
    [pscustomobject]@{ State = 'unavailable'; Reason = $only; Detail = 'unreadable' }
}

# The document, scored from two control sets, validated against its schema, with the module state that goes with it.
function Complete-DriftRun {
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][pscustomobject]$Context,
        [Parameter(Mandatory)][pscustomobject]$Setting,
        [Parameter(Mandatory)][object]$Plan,
        [Parameter(Mandatory)][object]$Source,
        [Parameter(Mandatory)][object]$Twin,
        [Parameter(Mandatory)][hashtable]$Unknown,
        [Parameter(Mandatory)][pscustomobject]$Sides,
        [Parameter(Mandatory)][datetime]$ReadAt,
        [Parameter(Mandatory)][pscustomobject]$Flag,
        [Parameter(Mandatory)][int]$Queries,
        [ValidateSet('scored', 'sourceAbsent', 'skipped')][string]$Mode = 'scored'
    )

    $score = Get-TwinDriftScore -Source $Source -Twin $Twin -Plan $Plan -ProfileId $Setting.ProfileId -Category $Setting.Category -Weight $Setting.Weight -WarnPercent $Setting.WarnPercent `
        -CriticalPercent $Setting.CriticalPercent -Basis $Setting.Basis -IgnoredTagValue $Setting.IgnoredTagValue -Unknown $Unknown -SourceAbsent:($Mode -ceq 'sourceAbsent') -Skipped:($Mode -ceq 'skipped')
    $drift = [pscustomobject][ordered]@{
        schemaVersion = 1
        runId         = [string](Get-DriftMember -InputObject $Context -Name 'RunId')
        profile       = $Setting.ProfileId
        thresholds    = [pscustomobject][ordered]@{ warnPercent = $Setting.WarnPercent; criticalPercent = $Setting.CriticalPercent; basis = $Setting.Basis }
        state         = $score.State
        score         = $score.Score
        severity      = $score.Severity
        categories    = $score.Category
        allowances    = $score.Allowance
        sides         = [pscustomobject][ordered]@{ source = $Sides.Source; twin = $Sides.Twin }
        readAt        = $ReadAt.ToString("yyyy-MM-dd'T'HH:mm:ss'Z'", [System.Globalization.CultureInfo]::InvariantCulture)
    }
    if (-not (Test-TwinDriftResult -Result $drift).Valid) { return Get-DriftRun -State unavailable -Reason engine-error -Detail schema -Queries $Queries }
    $module = Get-DriftModuleState -Drift $drift -Flag $Flag
    Get-DriftRun -State $module.State -Reason $module.Reason -Detail $module.Detail -Drift $drift -Queries $Queries
}

function Limit-DriftControlSet {
    # The controls of the kinds that the topology document can describe: with the source taken from the document, a twin disk or a storage account has no source to be compared with.
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][object]$Set,
        [Parameter(Mandatory)][string[]]$Kind
    )

    $keep = @($Set.Control | Where-Object { $Kind -ccontains $_.Kind })
    [pscustomobject][ordered]@{ Group = $Set.Group; Control = $keep; Resource = @() }
}

function Join-DriftControlSet {
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][object]$Set,
        [Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Control
    )

    [pscustomobject][ordered]@{ Group = $Set.Group; Control = @(@($Set.Control) + @($Control)); Resource = @($Set.Resource) }
}

# A 401 or a 403 marks the run as a role problem (the module reason role); any other failure of a read leaves the category unknown, and the module reason is drift-side-unreadable.
function Register-DriftFailure {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][pscustomobject]$Flag,
        [Parameter(Mandatory)][pscustomobject]$Failure
    )

    if ($Failure.Role) { $Flag.Role = $true }
}

# The first read of the checks that need no plan: the options and the group were valid, so one cheap query says whether Resource Graph can be read (the source group, or the twin group when
# the source is the topology document). A group that has no row is not a failure here: the body scores a missing source group as E1.
function Invoke-DriftPreflight {
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][pscustomobject]$Context,
        [Parameter(Mandatory)][pscustomobject]$Setting,
        [Parameter(Mandatory)][pscustomobject]$Group,
        [Parameter(Mandatory)][pscustomobject]$State,
        [Parameter(Mandatory)][scriptblock]$Sleeper,
        [Parameter(Mandatory)][scriptblock]$UtcNow
    )

    $name = $Group.Source
    if ($Setting.SourceFrom -ceq 'topology') { $name = $Group.Twin }
    $read = Read-DriftSide -Context $Context -Group $name -Table $script:TableGroup -State $State -Sleeper $Sleeper -UtcNow $UtcNow
    if ($read.Failed) {
        if ($read.Reason -ceq 'timeout') { return Get-DriftRun -State unavailable -Reason timeout -Detail $read.Detail -Queries $State.Queries }
        if ($read.Role) { return Get-DriftRun -State unavailable -Reason role -Detail $read.Detail -Queries $State.Queries }
        return Get-DriftRun -State unavailable -Reason drift-side-unreadable -Detail $read.Detail -Queries $State.Queries
    }
    Get-DriftRun -State complete -Queries $State.Queries
}

function Invoke-DriftEngine {
    <#
    .SYNOPSIS
        The whole run of the drift engine: the options, the groups, the plan, the reads, the convergence poll and the score.

    .DESCRIPTION
        The source group is spec.source.production of the manifest, else Context.SourceCellRg; the twin group is Context.TwinRg; the plan is read from
        <ArtifactsDir>/stage-modules/deploy/twin-builder.plan.json and its group must be the twin group. The source is read live (Options.sourceFrom live) or taken from
        <ArtifactsDir>/stage-modules/deploy/topology-reader.topology.json (topology: the categories that the document cannot fill, encryption, tags and in the full profile rbac and
        policies, are unknown with the reason source-not-in-topology). The twin is always read live, after the poll of its group row and of the names that the plan builds.

        State: complete (scored, no category unknown, or case E1 of the drift specification), partial (scored, a category unknown: Reason drift-side-unreadable, or max-items when every unknown category was
        cut), unavailable with Reason customer-config (an option, a group name, the subscription id, the plan or the topology is wrong: Detail says which, and nothing was read), timeout (the
        deadline passed; never a score), role (a 401 or 403, nothing could be compared), drift-side-unreadable (nothing could be compared, or the twin did not converge: Detail
        not-converged), max-items (nothing could be compared and every unknown category was cut), engine-error (the result broke its own schema) or twin-not-provisioned (E2). Drift is
        the TwinDriftResult document when there is one (complete, partial, and unavailable except for customer-config and timeout). With -Preflight only the options and the groups are
        checked and one cheap query runs.

    .PARAMETER Context
        The stage context of New-StageContext: SubscriptionId, RunId, SourceCellRg, TwinRg, Manifest, ArtifactsDir and DeadlineUtc are read.

    .PARAMETER Options
        profile, warnPercent, criticalPercent, thresholdBasis, weights, categories, ignoredFields, ignoredTagValues, sourceFrom, convergeSeconds and maxItems. An option of another name,
        in any letter case, is customer-config.

    .PARAMETER Sleeper
        The wait between two attempts and between two reads of the poll, called with the seconds. The default is a real wait.

    .PARAMETER UtcNow
        The clock, returning a [datetime]. The default is the real one.

    .OUTPUTS
        A [pscustomobject] with State, Reason, Detail (a token that names no value), Drift and Queries (the attempts that were sent, retries included).
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][pscustomobject]$Context,
        [System.Collections.IDictionary]$Options = @{},
        [switch]$Preflight,
        [scriptblock]$Sleeper = { param([double]$Seconds) Start-Sleep -Seconds $Seconds },
        [scriptblock]$UtcNow = { [datetime]::UtcNow }
    )

    $setting = Resolve-DriftSetting -Options $Options
    if ($null -ne $setting.Problem) { return Get-DriftRun -State unavailable -Reason customer-config -Detail $setting.Problem }
    $group = Resolve-DriftGroup -Context $Context -SourceFrom $setting.SourceFrom
    if ($null -ne $group.Problem) { return Get-DriftRun -State unavailable -Reason customer-config -Detail $group.Problem }
    $subscription = Get-DriftMember -InputObject $Context -Name 'SubscriptionId'
    if ($subscription -isnot [string] -or -not [regex]::IsMatch($subscription, $script:SubscriptionPattern, [System.Text.RegularExpressions.RegexOptions]::CultureInvariant)) { return Get-DriftRun -State unavailable -Reason customer-config -Detail subscription-id }
    if (Test-DriftDeadlinePassed -Context $Context -UtcNow $UtcNow) { return Get-DriftRun -State unavailable -Reason timeout -Detail deadline }
    $state = [pscustomobject]@{ Queries = 0 }
    if ($Preflight) { return Invoke-DriftPreflight -Context $Context -Setting $setting -Group $group -State $state -Sleeper $Sleeper -UtcNow $UtcNow }

    $artifacts = [string](Get-DriftMember -InputObject $Context -Name 'ArtifactsDir')
    $plan = $null
    try { $plan = Read-DriftPlan -Path ([System.IO.Path]::Combine($artifacts, 'stage-modules', 'deploy', 'twin-builder.plan.json')) }
    catch {
        $detail = 'plan-invalid'
        if ([string]::Equals($_.FullyQualifiedErrorId, 'DriftPlanMissing', [System.StringComparison]::Ordinal)) { $detail = 'plan-missing' }
        return Get-DriftRun -State unavailable -Reason customer-config -Detail $detail
    }
    if (-not [string]::Equals($plan.GroupName, $group.Twin, [System.StringComparison]::OrdinalIgnoreCase)) { return Get-DriftRun -State unavailable -Reason customer-config -Detail twin-group-mismatch }

    $live = ($setting.SourceFrom -ceq 'live')
    $sourceSet = [pscustomobject][ordered]@{ Group = ''; Control = @(); Resource = @() }
    if (-not $live) {
        $topologyPath = [System.IO.Path]::Combine($artifacts, 'stage-modules', 'deploy', 'topology-reader.topology.json')
        if (-not (Test-Path -LiteralPath $topologyPath -PathType Leaf)) { return Get-DriftRun -State unavailable -Reason customer-config -Detail topology-missing }
        if (-not (Test-SourceTopology -Path $topologyPath).Valid) { return Get-DriftRun -State unavailable -Reason customer-config -Detail topology-invalid }
        try { $sourceSet = ConvertTo-ControlSet -Topology (ConvertFrom-DriftJsonNode -Node ([System.Text.Json.Nodes.JsonNode]::Parse([System.IO.File]::ReadAllText($topologyPath)))) -IgnoredField $setting.IgnoredField }
        catch { return Get-DriftRun -State unavailable -Reason customer-config -Detail topology-invalid }
    }

    $now = ([datetime](& $UtcNow)).ToUniversalTime()
    $readAt = [datetime]::new($now.Ticks - ($now.Ticks % [System.TimeSpan]::TicksPerSecond), [System.DateTimeKind]::Utc)
    $unknown = @{}
    $flag = [pscustomobject]@{ Role = $false; NotConverged = $false }
    $sides = [pscustomobject]@{ Source = 'read'; Twin = 'read' }
    $nothing = [pscustomobject][ordered]@{ Group = ''; Control = @(); Resource = @() }
    $finish = {
        param([string]$Mode, [object]$Source, [object]$Twin)
        Complete-DriftRun -Context $Context -Setting $setting -Plan $plan -Source $Source -Twin $Twin -Unknown $unknown -Sides $sides -ReadAt $readAt -Flag $flag -Queries $state.Queries -Mode $Mode
    }
    $allTable = @($script:TableResource, $script:TableRole, $script:TablePolicy)

    if ($live) {
        $sourceGroup = Read-DriftSide -Context $Context -Group $group.Source -Table $script:TableGroup -State $state -Sleeper $Sleeper -UtcNow $UtcNow
        $sourceFound = $false
        if (-not $sourceGroup.Failed) { $sourceFound = Find-DriftGroupRow -Row $sourceGroup.Row -Group $group.Source }
        if ($sourceGroup.Failed -or -not $sourceFound) {
            if ($sourceGroup.Failed) {
                if ($sourceGroup.Reason -ceq 'timeout') { return Get-DriftRun -State unavailable -Reason timeout -Detail deadline -Queries $state.Queries }
                $sides.Source = 'unreadable'
                Register-DriftFailure -Flag $flag -Failure $sourceGroup
                foreach ($table in $allTable) { Add-DriftUnknown -Unknown $unknown -Table $table -Reason 'unreadable' }
            }
            else { $sides.Source = 'absent' }
            $twinGroup = Read-DriftSide -Context $Context -Group $group.Twin -Table $script:TableGroup -State $state -Sleeper $Sleeper -UtcNow $UtcNow
            if ($twinGroup.Failed) {
                if ($twinGroup.Reason -ceq 'timeout') { return Get-DriftRun -State unavailable -Reason timeout -Detail deadline -Queries $state.Queries }
                $sides.Twin = 'unreadable'
                Register-DriftFailure -Flag $flag -Failure $twinGroup
            }
            elseif (-not (Find-DriftGroupRow -Row $twinGroup.Row -Group $group.Twin)) { $sides.Twin = 'absent' }
            $mode = 'sourceAbsent'
            if ($sourceGroup.Failed) { $mode = 'scored' }
            return & $finish $mode $nothing $nothing
        }
    }

    $wait = Wait-DriftTwin -Context $Context -Group $group.Twin -ExpectedName $plan.ExpectedName -Setting $setting -State $state -Sleeper $Sleeper -UtcNow $UtcNow
    $twinRow = @()
    switch ($wait.Outcome) {
        'timeout' { return Get-DriftRun -State unavailable -Reason timeout -Detail deadline -Queries $state.Queries }
        'absent' { $sides.Twin = 'absent'; return & $finish 'skipped' $nothing $nothing }
        'failed' {
            $sides.Twin = 'unreadable'
            Register-DriftFailure -Flag $flag -Failure $wait.Failure
            foreach ($table in $allTable) { Add-DriftUnknown -Unknown $unknown -Table $table -Reason 'unreadable' }
            return & $finish 'scored' $nothing $nothing
        }
        'not-converged' {
            $sides.Twin = 'unreadable'
            $flag.NotConverged = $true
            foreach ($table in $allTable) { Add-DriftUnknown -Unknown $unknown -Table $table -Reason 'not-converged' }
            return & $finish 'scored' $nothing $nothing
        }
        'cut' { Add-DriftUnknown -Unknown $unknown -Table $script:TableResource -Reason 'max-items'; $twinRow = @($wait.Row) }
        default { $twinRow = @($wait.Row) }
    }

    $sourceRow = @()
    if (-not $live) {
        foreach ($id in @('encryption', 'tags', 'rbac', 'policies')) { if (-not $unknown.ContainsKey($id)) { $unknown[$id] = 'source-not-in-topology' } }
    }
    elseif (-not $unknown.ContainsKey('networking')) {
        # A twin whose resources are cut leaves nothing to compare, so the source is not read for it.
        $sourceRead = Read-DriftSide -Context $Context -Group $group.Source -Table $script:TableResource -MaxItems $setting.MaxItems -State $state -Sleeper $Sleeper -UtcNow $UtcNow
        if ($sourceRead.Failed) {
            if ($sourceRead.Reason -ceq 'timeout') { return Get-DriftRun -State unavailable -Reason timeout -Detail deadline -Queries $state.Queries }
            $sides.Source = 'unreadable'
            Register-DriftFailure -Flag $flag -Failure $sourceRead
            Add-DriftUnknown -Unknown $unknown -Table $script:TableResource -Reason 'unreadable'
        }
        else {
            $sourceRow = @($sourceRead.Row)
            if ($sourceRead.Cut) { Add-DriftUnknown -Unknown $unknown -Table $script:TableResource -Reason 'max-items' }
        }
    }

    $twinSet = $nothing
    try {
        if ($live -and -not $unknown.ContainsKey('networking')) { $sourceSet = ConvertTo-ControlSet -Row $sourceRow -Group $group.Source -IgnoredField $setting.IgnoredField }
        if (-not $unknown.ContainsKey('networking') -or $unknown['networking'] -ceq 'source-not-in-topology') { $twinSet = ConvertTo-ControlSet -Row $twinRow -Group $group.Twin -IgnoredField $setting.IgnoredField }
    }
    catch {
        if (-not [string]::Equals($_.FullyQualifiedErrorId, 'DriftRowInvalid', [System.StringComparison]::Ordinal)) { throw }
        Add-DriftUnknown -Unknown $unknown -Table $script:TableResource -Reason 'unreadable'
        $sourceSet = $nothing
        $twinSet = $nothing
    }
    if (-not $live) { $twinSet = Limit-DriftControlSet -Set $twinSet -Kind $script:TopologyKind }

    if ($live -and $setting.ProfileId -ceq 'full') {
        foreach ($table in @($script:TableRole, $script:TablePolicy)) {
            if ($setting.Category -cnotcontains $script:TableCategory[$table][0]) { continue }
            $sourceSide = Read-DriftSide -Context $Context -Group $group.Source -Table $table -MaxItems $setting.MaxItems -State $state -Sleeper $Sleeper -UtcNow $UtcNow
            $twinSide = Read-DriftSide -Context $Context -Group $group.Twin -Table $table -MaxItems $setting.MaxItems -State $state -Sleeper $Sleeper -UtcNow $UtcNow
            foreach ($read in @($sourceSide, $twinSide)) { if ($read.Failed -and $read.Reason -ceq 'timeout') { return Get-DriftRun -State unavailable -Reason timeout -Detail deadline -Queries $state.Queries } }
            if ($sourceSide.Failed -or $twinSide.Failed) {
                foreach ($read in @($sourceSide, $twinSide)) { if ($read.Failed) { Register-DriftFailure -Flag $flag -Failure $read } }
                Add-DriftUnknown -Unknown $unknown -Table $table -Reason 'unreadable'
                continue
            }
            if ($sourceSide.Cut -or $twinSide.Cut) { Add-DriftUnknown -Unknown $unknown -Table $table -Reason 'max-items'; continue }
            try {
                $sourceSet = Join-DriftControlSet -Set $sourceSet -Control (ConvertTo-ControlSet -Row $sourceSide.Row -Group $group.Source -Table $table -IgnoredField $setting.IgnoredField).Control
                $twinSet = Join-DriftControlSet -Set $twinSet -Control (ConvertTo-ControlSet -Row $twinSide.Row -Group $group.Twin -Table $table -IgnoredField $setting.IgnoredField).Control
            }
            catch {
                if (-not [string]::Equals($_.FullyQualifiedErrorId, 'DriftRowInvalid', [System.StringComparison]::Ordinal)) { throw }
                Add-DriftUnknown -Unknown $unknown -Table $table -Reason 'unreadable'
            }
        }
    }
    & $finish 'scored' $sourceSet $twinSet
}

#endregion

Export-ModuleMember -Function Get-DriftSeverity, ConvertTo-ControlSet, Get-TwinDriftScore, Read-DriftPlan, Read-DriftSide, Invoke-DriftReadWithBackoff, Invoke-DriftEngine, Test-TwinDriftResult, New-DriftFinding
