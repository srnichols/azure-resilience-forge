#Requires -Version 7.4

# The topology fixture wrapper of the twin-fidelity group: ConvertTo-RedactedTopologyFixture, Assert-RedactedTopologyFixture, Get-JsonKeyPath and Compare-JsonKeyPaths, and the fixture of a policy
# assignment: ConvertTo-PolicyAssignmentFixtureText and Assert-PolicyFixtureNoFreeText. Dot-sourced by _common.ps1 after _json.ps1; it defines functions and a few constant lists and runs nothing.
#
# Why a wrapper: the shared redactor (ConvertTo-RedactedFixture, the core-security group) replaces what its patterns know (GUIDs, addresses, hosts, URLs, emails) and the
# names the caller lists, but a topology answer is full of names that no pattern knows: networks, subnets, security groups and rules, route tables and
# routes, private DNS zones, identities, virtual machines, network interfaces, private endpoints, peerings, resource groups, and the name of a resource in
# any resource id. This wrapper reads the document as JSON, replaces each of those names with a stable placeholder of its kind (vnet-1, subnet-1, nsg-1,
# rule-1, rt-1, route-1, zone-1, id-1, vm-1, nic-1, pe-1, peering-1, link-1, disk-1, rg-1, res-1, user-1, conn-1, ipconfig-1) that is the same for the same
# name (in any letter case) and numbered in the order of first appearance, empties tags and the members that hold free text or a secret (description, displayName, comments, notes,
# customData, userData, connectionString and any member whose name holds password, secret, key, token, credential or connection), replaces a registered name that sits in free text
# with the <name-n> placeholder of the shared redactor, and only then hands the text to the shared redactor, which throws for what it cannot replace.
# The KEYS of an object are read like the values: a key that is a resource id (identity.userAssignedIdentities is keyed by the ids of the identities) or holds a registered name (an
# ARM export's template parameters are keyed by the name of a resource with underscores) is rewritten, and two keys never collapse into one. What it never touches: the
# four platform subnet names (a rule that omits them reads the name), the resource types, the locations, the sizes, the enumerations and the numbers. The registry that a caller passes
# holds the real names; it never reaches the output and never goes to disk or console.
# The wrapper adds the encoded pass: an identifier that an answer holds in a form that no pattern of the shared redactor reads (a base64 value that decodes to text with a GUID,
# an address, a host, an e-mail address, a secret or a known name; a hardware address) is replaced by a fixed word, in values and in keys, and Assert-RedactedTopologyFixture refuses it (see the constants below).

$script:TopologyPlaceholderKind = @('vnet', 'subnet', 'nsg', 'rule', 'rt', 'route', 'zone', 'id', 'vm', 'nic', 'pe', 'peering', 'link', 'disk', 'rg', 'res', 'user', 'conn', 'ipconfig')
$script:TopologyPlaceholderName = [regex]::new('\A(?:' + ($script:TopologyPlaceholderKind -join '|') + ')-[0-9]+\z', [System.Text.RegularExpressions.RegexOptions]::CultureInvariant)

# The last segment of a resource type, in lower case, and the kind of its names.
$script:TopologyKindByType = @{
    'virtualnetworks'                   = 'vnet'
    'subnets'                           = 'subnet'
    'networksecuritygroups'             = 'nsg'
    'securityrules'                     = 'rule'
    'defaultsecurityrules'              = 'rule'
    'routetables'                       = 'rt'
    'routes'                            = 'route'
    'privatednszones'                   = 'zone'
    'virtualnetworklinks'               = 'link'
    'userassignedidentities'            = 'id'
    'virtualmachines'                   = 'vm'
    'networkinterfaces'                 = 'nic'
    'privateendpoints'                  = 'pe'
    'virtualnetworkpeerings'            = 'peering'
    'disks'                             = 'disk'
    'ipconfigurations'                  = 'ipconfig'
    'privatelinkserviceconnections'     = 'conn'
    'resourcegroups'                    = 'rg'
}

# The types of the names that a marketplace image id holds after Locations (/providers/Microsoft.Compute/Locations/<region>/Publishers/<publisher>/ArtifactTypes/<type>/Offers/<offer>/Skus/<sku>/Versions/<version>):
# a region, a publisher, an offer, a sku and a version are public words of the marketplace, not names of a resource of the tenant. A region after Locations is public in any provider.
$script:TopologyMarketplaceType = [System.Collections.Generic.HashSet[string]]::new([string[]]@('publishers', 'artifacttypes', 'offers', 'skus', 'versions'), [System.StringComparer]::Ordinal)

# The name of a property that holds a list of named items, in lower case, and the kind of the items' names.
$script:TopologyKindByList = @{
    'networks'                                = 'vnet'
    'virtualnetworks'                         = 'vnet'
    'vnets'                                   = 'vnet'
    'subnets'                                 = 'subnet'
    'securitygroups'                          = 'nsg'
    'networksecuritygroups'                   = 'nsg'
    'securityrules'                           = 'rule'
    'defaultsecurityrules'                    = 'rule'
    'rules'                                   = 'rule'
    'routetables'                             = 'rt'
    'routes'                                  = 'route'
    'zones'                                   = 'zone'
    'privatednszones'                         = 'zone'
    'virtualnetworklinks'                     = 'link'
    'links'                                   = 'link'
    'identities'                              = 'id'
    'userassignedidentities'                  = 'id'
    'compute'                                 = 'vm'
    'virtualmachines'                         = 'vm'
    'vms'                                     = 'vm'
    'networkinterfaces'                       = 'nic'
    'nics'                                    = 'nic'
    'privateendpoints'                        = 'pe'
    'virtualnetworkpeerings'                  = 'peering'
    'peerings'                                = 'peering'
    'disks'                                   = 'disk'
    'ipconfigurations'                        = 'ipconfig'
    'privatelinkserviceconnections'           = 'conn'
    'manualprivatelinkserviceconnections'     = 'conn'
}

# The names of the subnets that the platform dictates; the isolated re-IP rule that omits them reads the name, so it stays as it is.
$script:TopologyPlatformSubnet = @('GatewaySubnet', 'AzureFirewallSubnet', 'AzureFirewallManagementSubnet', 'AzureBastionSubnet')

# The members that hold free text or a secret: a plain string value under one of them is replaced whatever it looks like (a name, a password and a sentence look alike to no rule). The
# closed list, and any member whose name holds one of the words of the pattern. The members computerName and adminUsername are replaced by a placeholder of their kind (vm-1, user-1).
$script:TopologyBlankMember = @('displayName', 'description', 'comments', 'notes', 'customData', 'userData', 'connectionString')
$script:TopologyBlankPattern = [regex]::new('password|secret|key|token|credential|connection', [System.Text.RegularExpressions.RegexOptions]::IgnoreCase -bor [System.Text.RegularExpressions.RegexOptions]::CultureInvariant)

# Words of the API that a resource can also be named, which a free-text pass must leave alone (the structural pass still replaces such a name where it names a resource).
$script:TopologyApiWord = @('default', 'none', 'global', 'standard', 'basic', 'premium', 'allow', 'deny', 'inbound', 'outbound', 'internet', 'enabled', 'disabled', 'static', 'dynamic', 'linux', 'windows', 'microsoft', 'network', 'compute', 'succeeded', 'connected')

$script:TopologyDocumentationAddress = '(?<![0-9A-Za-z.])(?:192\.0\.2|198\.51\.100|203\.0\.113)\.(?:25[0-5]|2[0-4][0-9]|1[0-9]{2}|[1-9]?[0-9])(?![0-9A-Za-z]|\.[0-9])'

# What the shared redactor cannot see: an identifier that an answer holds in another form than clear text. (1) An encoded value: base64, in the standard
# alphabet or the URL-safe one, with or without padding, that decodes to text, or to bytes that hold text (also UTF-16), in which the leak check finds a GUID, an address, a host, an e-mail address,
# a secret or a name that is known (the internalId of a private DNS zone is the word ImmutableZoneIdentity, a semicolon, a GUID and a number, encoded). It is replaced by the first word below, and
# the member stays. A value that is not valid base64, whose bytes hold nothing that the leak check finds (a hash, a key, a camelCase word) or that decodes to plain words is not an identifier and
# stays. (2) A hardware address (six groups of two hex digits, or eight, joined by dashes or colons), which no rule of the shared redactor knows (the macAddress of a network interface). It is
# replaced by the second word.
$script:TopologyEncodedWord = '<encoded-id>'
$script:TopologyMacWord = '<mac-address>'
$script:TopologyEncodedMinimum = 12
# The candidates, two readings of the same text: a run of the characters of the two alphabets, the slash included (the standard alphabet has it), and a run without the slash (a value that follows
# a slash in a path). A run at least 12 characters long, with the padding that follows it; a value shorter than that decodes to fewer than 9 bytes.
$script:TopologyEncodedRun = @(
    [regex]::new('(?<![A-Za-z0-9+/_-])[A-Za-z0-9+/_-]{' + $script:TopologyEncodedMinimum + ',}={0,2}(?![A-Za-z0-9+/_-])', [System.Text.RegularExpressions.RegexOptions]::CultureInvariant)
    [regex]::new('(?<![A-Za-z0-9+_-])[A-Za-z0-9+_-]{' + $script:TopologyEncodedMinimum + ',}={0,2}(?![A-Za-z0-9+_-])', [System.Text.RegularExpressions.RegexOptions]::CultureInvariant)
)
$script:TopologyMacAddress = [regex]::new('(?<![0-9A-Fa-f])(?:(?:[0-9A-Fa-f]{2}[-:]){7}|(?:[0-9A-Fa-f]{2}[-:]){5})[0-9A-Fa-f]{2}(?![0-9A-Fa-f])', [System.Text.RegularExpressions.RegexOptions]::CultureInvariant)

function Get-TopologyPlaceholder {
    <#
    .SYNOPSIS
        The placeholder of a name of one kind, such as vnet-1: the same name always gets the same one, in any letter case, and a new name the next number of its kind.
    .DESCRIPTION
        The registry maps "t|<kind>|<name in lower case>" to the placeholder and holds one counter per kind under "#t|<kind>". Those keys cannot meet the keys of the
        shared redactor (kind|value, #kind). It holds the real names, in memory only.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)][AllowEmptyCollection()][hashtable]$Registry,
        [Parameter(Mandatory)][string]$Kind,
        [Parameter(Mandatory)][string]$Name
    )

    $key = 't|{0}|{1}' -f $Kind, $Name.ToLowerInvariant()
    if (-not $Registry.ContainsKey($key)) {
        $counter = '#t|' + $Kind
        $next = if ($Registry.ContainsKey($counter)) { [int]$Registry[$counter] + 1 } else { 1 }
        $Registry[$counter] = $next
        $Registry[$key] = '{0}-{1}' -f $Kind, $next
    }
    [string]$Registry[$key]
}

function Test-TopologyPlaceholder {
    <#
    .SYNOPSIS
        Whether a name already has the form of a placeholder of this wrapper (vnet-7), so that redacting an output again changes nothing.
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param([Parameter(Mandatory)][AllowEmptyString()][string]$Name)

    $script:TopologyPlaceholderName.IsMatch($Name)
}

function Test-TopologyPublicPair {
    <#
    .SYNOPSIS
        Whether the name of a type/name pair of a resource id is a public word and not the name of a resource of the tenant: a region (the type is locations, in any provider), or a name of the
        marketplace chain of an image id (publishers, artifacttypes, offers, skus, versions) in an id that holds locations as its first type under Microsoft.Compute.
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [Parameter(Mandatory)][AllowEmptyString()][string]$Namespace,
        [Parameter(Mandatory)][AllowEmptyString()][string]$FirstType,
        [Parameter(Mandatory)][AllowEmptyString()][string]$Type
    )

    if ([string]::Equals($Type, 'locations', [System.StringComparison]::Ordinal)) { return $true }
    [string]::Equals($Namespace, 'Microsoft.Compute', [System.StringComparison]::OrdinalIgnoreCase) -and [string]::Equals($FirstType, 'locations', [System.StringComparison]::Ordinal) -and $script:TopologyMarketplaceType.Contains($Type)
}

function Get-TopologyReplacement {
    <#
    .SYNOPSIS
        The placeholder for one name of a kind, or the name itself when it must stay (a platform subnet, a name that is a placeholder already, the kind public: a region or a name of a marketplace image); remembers a real name for the free-text pass.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)][AllowEmptyCollection()][hashtable]$Registry,
        [Parameter(Mandatory)][AllowEmptyCollection()][System.Collections.Generic.HashSet[string]]$Real,
        [Parameter(Mandatory)][string]$Kind,
        [Parameter(Mandatory)][AllowEmptyString()][string]$Name
    )

    if ($Name.Length -eq 0 -or (Test-TopologyPlaceholder -Name $Name)) { return $Name }
    if ($Kind -ceq 'public') { return $Name }
    if ($Kind -ceq 'subnet' -and @($script:TopologyPlatformSubnet | Where-Object { [string]::Equals($_, $Name, [System.StringComparison]::OrdinalIgnoreCase) }).Count -gt 0) { return $Name }
    $lower = $Name.ToLowerInvariant()
    [void]$Real.Add($lower)
    # An ARM export writes the name a second time with each character that is not a letter or a digit as an underscore, in the key of a template parameter and in each reference to it.
    $underscore = $lower -creplace '[^a-z0-9]', '_'
    if ($underscore -cne $lower -and -not $lower.StartsWith('[', [System.StringComparison]::Ordinal)) { [void]$Real.Add($underscore) }
    Get-TopologyPlaceholder -Registry $Registry -Kind $Kind -Name $Name
}

function Test-TopologyBlankMember {
    <#
    .SYNOPSIS
        Whether a member holds free text or a secret, so that its plain string value is replaced whatever it looks like: displayName, description, comments, notes, customData,
        userData, connectionString, and any member whose name holds password, secret, key, token, credential or connection (in any letter case).
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param([Parameter(Mandatory)][string]$Name)

    foreach ($member in $script:TopologyBlankMember) { if ([string]::Equals($member, $Name, [System.StringComparison]::OrdinalIgnoreCase)) { return $true } }
    $script:TopologyBlankPattern.IsMatch($Name)
}

function Set-TopologyObjectKey {
    <#
    .SYNOPSIS
        Renames keys of a JSON object, keeping the order of the members. Two keys never collapse into one: a new key that is taken already gets -2, -3 and so on.

    .PARAMETER NewKey
        The keys to rename: the old key (ordinal) and the key that replaces it.
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'It changes a node in memory only.')]
    [CmdletBinding()]
    [OutputType([void])]
    param(
        [Parameter(Mandatory)][System.Text.Json.Nodes.JsonObject]$Object,
        [Parameter(Mandatory)][System.Collections.Generic.Dictionary[string, string]]$NewKey
    )

    $pairs = [System.Collections.Generic.List[object]]::new()
    foreach ($pair in $Object) { $pairs.Add([pscustomobject]@{ Key = [string]$pair.Key; Node = $pair.Value; Next = [string]$pair.Key }) }
    $taken = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
    foreach ($item in $pairs) { if (-not $NewKey.ContainsKey($item.Key)) { [void]$taken.Add($item.Key) } }
    foreach ($item in $pairs) {
        if (-not $NewKey.ContainsKey($item.Key)) { continue }
        $candidate = $NewKey[$item.Key]
        $number = 1
        while (-not $taken.Add($candidate)) { $number++; $candidate = '{0}-{1}' -f $NewKey[$item.Key], $number }
        $item.Next = $candidate
    }
    foreach ($item in $pairs) { [void]$Object.Remove($item.Key) }
    foreach ($item in $pairs) { $Object.Add($item.Next, $item.Node) }
}

function Get-TopologyIdKind {
    <#
    .SYNOPSIS
        The kind of the last name in a resource id (virtualNetworks/x/subnets/y is a subnet), or $null when the text is no id.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][AllowEmptyString()][string]$Text)

    $match = [regex]::Match($Text, '(?i)(?<![A-Za-z0-9])/providers/(?<namespace>[^/\s"'']+)(?<rest>(?:/[^/\s"'']+)+)\z')
    if (-not $match.Success) { return $null }
    $segments = @($match.Groups['rest'].Value.TrimStart('/').Split('/'))
    if ($segments.Count -lt 2) { return $null }
    $index = $segments.Count - 2
    if (($segments.Count % 2) -ne 0) { $index = $segments.Count - 3 }
    if ($index -lt 0) { return $null }
    $type = $segments[$index].ToLowerInvariant()
    if (Test-TopologyPublicPair -Namespace $match.Groups['namespace'].Value -FirstType $segments[0].ToLowerInvariant() -Type $type) { return 'public' }
    if ($script:TopologyKindByType.ContainsKey($type)) { return [string]$script:TopologyKindByType[$type] }
    'res'
}

function Convert-TopologyIdMatch {
    <#
    .SYNOPSIS
        One resource id of a text, with the resource group and each name of a type/name pair after /providers/<namespace> replaced.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)][System.Text.RegularExpressions.Match]$Match,
        [Parameter(Mandatory)][AllowEmptyCollection()][hashtable]$Registry,
        [Parameter(Mandatory)][AllowEmptyCollection()][System.Collections.Generic.HashSet[string]]$Real
    )

    $segments = @($Match.Value.Substring(1).Split('/'))
    $count = $segments.Count
    $index = 0
    while ($index -lt $count) {
        $segment = $segments[$index]
        if ($segment -ieq 'subscriptions' -and ($index + 1) -lt $count) { $index += 2; continue }
        if ($segment -ieq 'resourceGroups' -and ($index + 1) -lt $count) {
            $segments[$index + 1] = Get-TopologyReplacement -Registry $Registry -Real $Real -Kind 'rg' -Name $segments[$index + 1]
            $index += 2
            continue
        }
        if ($segment -ieq 'providers' -and ($index + 1) -lt $count) {
            $namespace = $segments[$index + 1]
            $firstType = ''
            $index += 2
            while (($index + 1) -lt $count) {
                $type = $segments[$index].ToLowerInvariant()
                # A second provider (an extension resource: .../providers/Microsoft.Management/managementGroups/x/providers/Microsoft.Authorization/policyAssignments/y): the next segment is a
                # namespace and not the name of a resource, and the types after it belong to that namespace.
                if ([string]::Equals($type, 'providers', [System.StringComparison]::Ordinal)) {
                    $namespace = $segments[$index + 1]
                    $firstType = ''
                    $index += 2
                    continue
                }
                if ($firstType.Length -eq 0) { $firstType = $type }
                if (-not (Test-TopologyPublicPair -Namespace $namespace -FirstType $firstType -Type $type)) {
                    $kind = if ($script:TopologyKindByType.ContainsKey($type)) { [string]$script:TopologyKindByType[$type] } else { 'res' }
                    $segments[$index + 1] = Get-TopologyReplacement -Registry $Registry -Real $Real -Kind $kind -Name $segments[$index + 1]
                }
                $index += 2
            }
            continue
        }
        $index++
    }
    '/' + ($segments -join '/')
}

function Convert-TopologyIdText {
    <#
    .SYNOPSIS
        Replaces the names in every resource id of a text: the resource group, and each name of a type/name pair after /providers/<namespace>.

    .DESCRIPTION
        The subscription id stays for the shared redactor, which turns it into a GUID placeholder. A type that the wrapper does not know gives a res placeholder. A segment that is a
        placeholder already is left alone.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)][AllowEmptyString()][string]$Text,
        [Parameter(Mandatory)][AllowEmptyCollection()][hashtable]$Registry,
        [Parameter(Mandatory)][AllowEmptyCollection()][System.Collections.Generic.HashSet[string]]$Real
    )

    if ($Text.IndexOf('/', [System.StringComparison]::Ordinal) -lt 0) { return $Text }
    # Read here, so that the use inside the evaluator is not the only one (PSReviewUnusedParameter does not see into a nested script block).
    $context = @{ Registry = $Registry; Real = $Real }
    $evaluator = { param($Match) Convert-TopologyIdMatch -Match $Match -Registry $context.Registry -Real $context.Real }
    [regex]::Replace($Text, '(?i)(?<![A-Za-z0-9])/(?:subscriptions|resourceGroups|providers)/[^\s"'']+', $evaluator)
}

function Get-TopologyNameKind {
    <#
    .SYNOPSIS
        The kind of the name that a JSON object carries in its name property, from its type, else from its id, else from the property that lists it; $null when none of them says.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)][System.Text.Json.Nodes.JsonObject]$Object,
        [AllowNull()][string]$ItemKind
    )

    $type = $Object['type']
    if ($type -is [System.Text.Json.Nodes.JsonValue] -and $type.GetValueKind() -eq [System.Text.Json.JsonValueKind]::String) {
        $text = $type.GetValue[string]()
        if ($text.Contains('/')) {
            $last = $text.Substring($text.LastIndexOf('/') + 1).ToLowerInvariant()
            if ($script:TopologyKindByType.ContainsKey($last)) { return [string]$script:TopologyKindByType[$last] }
            return 'res'
        }
    }
    $identifier = $Object['id']
    if ($identifier -is [System.Text.Json.Nodes.JsonValue] -and $identifier.GetValueKind() -eq [System.Text.Json.JsonValueKind]::String) {
        $fromId = Get-TopologyIdKind -Text ($identifier.GetValue[string]())
        if ($null -ne $fromId) { return $fromId }
    }
    if (-not [string]::IsNullOrEmpty($ItemKind)) { return $ItemKind }
    $null
}

function Convert-TopologyNode {
    <#
    .SYNOPSIS
        The structural pass: walks a JSON node in document order and replaces the names of resources (the name of a resource, a resource group, a computer, an admin user,
        and every name in a resource id, in a value or in a key), empties tags and the members that hold free text or a secret. Changes the node in place.
    #>
    [CmdletBinding()]
    [OutputType([void])]
    param(
        [AllowNull()][System.Text.Json.Nodes.JsonNode]$Node,
        [AllowNull()][string]$ItemKind,
        [Parameter(Mandatory)][AllowEmptyCollection()][hashtable]$Registry,
        [Parameter(Mandatory)][AllowEmptyCollection()][System.Collections.Generic.HashSet[string]]$Real
    )

    if ($Node -is [System.Text.Json.Nodes.JsonObject]) {
        $names = [System.Collections.Generic.List[string]]::new()
        foreach ($pair in $Node) { $names.Add($pair.Key) }
        $newKey = [System.Collections.Generic.Dictionary[string, string]]::new([System.StringComparer]::Ordinal)
        foreach ($name in $names) {
            # A key can be a resource id (the userAssignedIdentities of a virtual machine are keyed by the ids of the identities): the names in it are replaced like those of a value.
            $keyText = Convert-TopologyIdText -Text $name -Registry $Registry -Real $Real
            if ($keyText -cne $name) { $newKey[$name] = $keyText }
            $value = $Node[$name]
            $isText = $value -is [System.Text.Json.Nodes.JsonValue] -and $value.GetValueKind() -eq [System.Text.Json.JsonValueKind]::String
            $listKind = $null
            if ($value -is [System.Text.Json.Nodes.JsonArray] -and $script:TopologyKindByList.ContainsKey($name.ToLowerInvariant())) { $listKind = [string]$script:TopologyKindByList[$name.ToLowerInvariant()] }
            if ($name -ieq 'tags' -and $value -is [System.Text.Json.Nodes.JsonObject]) { $Node[$name] = [System.Text.Json.Nodes.JsonObject]::new(); continue }
            if (Test-TopologyBlankMember -Name $name) {
                if ($isText) {
                    if ($value.GetValue[string]().Length -gt 0) { $Node[$name] = [System.Text.Json.Nodes.JsonValue]::Create('') }
                    continue
                }
                if ($value -is [System.Text.Json.Nodes.JsonArray]) {
                    for ($index = 0; $index -lt $value.Count; $index++) {
                        $item = $value[$index]
                        if ($item -is [System.Text.Json.Nodes.JsonValue] -and $item.GetValueKind() -eq [System.Text.Json.JsonValueKind]::String) {
                            if ($item.GetValue[string]().Length -gt 0) { $value[$index] = [System.Text.Json.Nodes.JsonValue]::Create('') }
                        }
                        else { Convert-TopologyNode -Node $item -ItemKind $listKind -Registry $Registry -Real $Real }
                    }
                    continue
                }
            }
            if ($isText) {
                $text = $value.GetValue[string]()
                $kind = $null
                if ($name -ceq 'name') { $kind = Get-TopologyNameKind -Object $Node -ItemKind $ItemKind }
                elseif ($name -ieq 'resourceGroup') { $kind = 'rg' }
                elseif ($name -ieq 'computerName') { $kind = 'vm' }
                elseif ($name -ieq 'adminUsername') { $kind = 'user' }
                if ($null -ne $kind) { $replacement = Get-TopologyReplacement -Registry $Registry -Real $Real -Kind $kind -Name $text }
                else { $replacement = Convert-TopologyIdText -Text $text -Registry $Registry -Real $Real }
                if ($replacement -cne $text) { $Node[$name] = [System.Text.Json.Nodes.JsonValue]::Create($replacement) }
                continue
            }
            Convert-TopologyNode -Node $value -ItemKind $listKind -Registry $Registry -Real $Real
        }
        if ($newKey.Count -gt 0) { Set-TopologyObjectKey -Object $Node -NewKey $newKey }
        return
    }
    if ($Node -is [System.Text.Json.Nodes.JsonArray]) {
        for ($index = 0; $index -lt $Node.Count; $index++) {
            $item = $Node[$index]
            if ($item -is [System.Text.Json.Nodes.JsonValue] -and $item.GetValueKind() -eq [System.Text.Json.JsonValueKind]::String) {
                $text = $item.GetValue[string]()
                $replacement = Convert-TopologyIdText -Text $text -Registry $Registry -Real $Real
                if ($replacement -cne $text) { $Node[$index] = [System.Text.Json.Nodes.JsonValue]::Create($replacement) }
            }
            else { Convert-TopologyNode -Node $item -ItemKind $ItemKind -Registry $Registry -Real $Real }
        }
    }
}

function Get-TopologyScanName {
    <#
    .SYNOPSIS
        The registered real names that the free-text pass and the decoded-text check read for: at least four characters, no word of the API, no placeholder; the longest first.
    #>
    [CmdletBinding()]
    [OutputType([string[]])]
    param([Parameter(Mandatory)][AllowEmptyCollection()][System.Collections.Generic.HashSet[string]]$Real)

    $apiWord = @($script:TopologyApiWord)
    [string[]]@($Real | Where-Object { $_.Length -ge 4 -and $_ -cnotin $apiWord -and -not (Test-TopologyPlaceholder -Name $_) } |
            Sort-Object -Property @{ Expression = { $_.Length }; Descending = $true }, @{ Expression = { $_ }; Descending = $false })
}

function Get-TopologyNameScan {
    <#
    .SYNOPSIS
        The pattern of the free-text pass and of the final check: placeholders first (so that a real name that is a part of one cannot damage it), then the registered
        real names of at least four characters that are no word of the API, whole tokens, in any letter case; $null when there is no such name.
    #>
    [CmdletBinding()]
    [OutputType([regex])]
    param([Parameter(Mandatory)][AllowEmptyCollection()][System.Collections.Generic.HashSet[string]]$Real)

    $names = @(Get-TopologyScanName -Real $Real)
    if ($names.Count -eq 0) { return $null }
    $placeholder = '(?<![A-Za-z0-9])(?:' + ($script:TopologyPlaceholderKind -join '|') + ')-[0-9]+(?![A-Za-z0-9])|<(?:name|guid|host|ip|email)-[0-9]+>|<(?:encoded-id|mac-address)>'
    $known = '(?<![A-Za-z0-9])(?:' + (($names | ForEach-Object { [regex]::Escape($_) }) -join '|') + ')(?![A-Za-z0-9])'
    [regex]::new('(?<placeholder>' + $placeholder + ')|(?<known>' + $known + ')', [System.Text.RegularExpressions.RegexOptions]::IgnoreCase -bor [System.Text.RegularExpressions.RegexOptions]::CultureInvariant)
}

function Convert-TopologyFreeText {
    <#
    .SYNOPSIS
        The free-text pass: replaces a registered real name that sits in a string value or in a key (where no rule looks for a name) with the <name-n> placeholder of the shared
        redactor. Changes the node in place.
    #>
    [CmdletBinding()]
    [OutputType([void])]
    param(
        [AllowNull()][System.Text.Json.Nodes.JsonNode]$Node,
        [Parameter(Mandatory)][regex]$Scan,
        [Parameter(Mandatory)][AllowEmptyCollection()][hashtable]$Registry
    )

    # Read here, so that the use inside the script blocks is not the only one (PSReviewUnusedParameter does not see into a nested script block).
    $context = @{ Scan = $Scan; Registry = $Registry }
    $evaluator = {
        param($Match)
        if (-not $Match.Groups['known'].Success) { return $Match.Value }
        Get-FixturePlaceholder -Registry $context.Registry -Kind 'name' -Value $Match.Value
    }
    $replaceIn = $null
    $replaceIn = {
        param($Current)
        if ($Current -is [System.Text.Json.Nodes.JsonObject]) {
            $names = [System.Collections.Generic.List[string]]::new()
            foreach ($pair in $Current) { $names.Add($pair.Key) }
            $newKey = [System.Collections.Generic.Dictionary[string, string]]::new([System.StringComparer]::Ordinal)
            foreach ($name in $names) {
                # A key is read like a value: a registered name in it (the name of a resource, or its underscore form in the key of a template parameter) is replaced.
                $keyText = $context.Scan.Replace($name, $evaluator)
                if ($keyText -cne $name) { $newKey[$name] = $keyText }
                $child = $Current[$name]
                if ($child -is [System.Text.Json.Nodes.JsonValue] -and $child.GetValueKind() -eq [System.Text.Json.JsonValueKind]::String) {
                    $text = $child.GetValue[string]()
                    $changed = $context.Scan.Replace($text, $evaluator)
                    if ($changed -cne $text) { $Current[$name] = [System.Text.Json.Nodes.JsonValue]::Create($changed) }
                }
                else { & $replaceIn $child }
            }
            if ($newKey.Count -gt 0) { Set-TopologyObjectKey -Object $Current -NewKey $newKey }
        }
        elseif ($Current -is [System.Text.Json.Nodes.JsonArray]) {
            for ($index = 0; $index -lt $Current.Count; $index++) {
                $child = $Current[$index]
                if ($child -is [System.Text.Json.Nodes.JsonValue] -and $child.GetValueKind() -eq [System.Text.Json.JsonValueKind]::String) {
                    $text = $child.GetValue[string]()
                    $changed = $context.Scan.Replace($text, $evaluator)
                    if ($changed -cne $text) { $Current[$index] = [System.Text.Json.Nodes.JsonValue]::Create($changed) }
                }
                else { & $replaceIn $child }
            }
        }
    }
    & $replaceIn $Node
}

function ConvertTo-TopologyJsonText {
    <#
    .SYNOPSIS
        A JSON node as the text of the fixtures: two spaces, line feeds only, no escape for an angle bracket, an ampersand or an apostrophe.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][System.Text.Json.Nodes.JsonNode]$Node)

    $options = [System.Text.Json.JsonSerializerOptions]::new()
    $options.WriteIndented = $true
    $options.Encoder = [System.Text.Encodings.Web.JavaScriptEncoder]::UnsafeRelaxedJsonEscaping
    $Node.ToJsonString($options).Replace("`r`n", "`n")
}

function ConvertFrom-TopologyJsonText {
    <#
    .SYNOPSIS
        The node of a JSON text that is an object or a list; throws for anything else, and for text that is not JSON, without the text in the message.
    #>
    [CmdletBinding()]
    [OutputType([System.Text.Json.Nodes.JsonNode])]
    param([Parameter(Mandatory)][AllowEmptyString()][string]$Text)

    if ([string]::IsNullOrWhiteSpace($Text)) { throw [System.FormatException]::new('The fixture text is empty.') }
    $node = $null
    try { $node = [System.Text.Json.Nodes.JsonNode]::Parse($Text) }
    catch { throw [System.FormatException]::new('The fixture text is not JSON, or a member appears twice.') }
    if ($node -isnot [System.Text.Json.Nodes.JsonObject] -and $node -isnot [System.Text.Json.Nodes.JsonArray]) { throw [System.FormatException]::new('The fixture text must be a JSON object or a JSON list.') }
    # A leading comma: a JsonArray and a JsonObject are enumerable, and a function would unroll them.
    , $node
}

function Protect-TopologyDocumentationAddress {
    <#
    .SYNOPSIS
        Replaces each address of the three documentation ranges of RFC 5737 with a token that no redaction rule matches, and returns the text and the tokens.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([Parameter(Mandatory)][AllowEmptyString()][string]$Text)

    $tokens = [ordered]@{}
    $protected = [regex]::Replace($Text, $script:TopologyDocumentationAddress, {
            param($m)
            $token = '~dip{0:D5}~' -f $tokens.Count
            $tokens[$token] = $m.Value
            $token
        }, [System.Text.RegularExpressions.RegexOptions]::CultureInvariant)
    [pscustomobject]@{ Text = $protected; Token = $tokens }
}

function ConvertTo-TopologyReading {
    <#
    .SYNOPSIS
        The bytes read as text for the leak check: from -Offset, -Width bytes at a time (1: a character per byte; 2: UTF-16, little endian). A printable ASCII character, a tab and a line break are kept; anything else is a space.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][byte[]]$Byte, [Parameter(Mandatory)][int]$Offset, [Parameter(Mandatory)][ValidateRange(1, 2)][int]$Width)

    $builder = [System.Text.StringBuilder]::new()
    for ($index = $Offset; $index + $Width -le $Byte.Length; $index += $Width) {
        $value = [int]$Byte[$index]
        $high = if ($Width -eq 2) { [int]$Byte[$index + 1] } else { 0 }
        if ($high -eq 0 -and (($value -ge 0x20 -and $value -le 0x7E) -or $value -eq 9 -or $value -eq 10 -or $value -eq 13)) { [void]$builder.Append([char]$value) }
        else { [void]$builder.Append(' ') }
    }
    $builder.ToString()
}

function ConvertFrom-TopologyEncodedRun {
    <#
    .SYNOPSIS
        The text that a run of base64 characters decodes to (the standard alphabet or the URL-safe one, with or without padding), or $null when it is not valid base64.

    .DESCRIPTION
        Bytes that are UTF-8 with no invalid sequence and no control character other than a tab or a line break are that text. Other bytes (a structure that holds a text, a text in UTF-16) are read as
        their printable characters, three ways, one per line: a character per byte, and UTF-16 from the first byte and from the second. The reading of a hash or a key holds no GUID, address, host or
        name, so nothing is replaced for it. A run shorter than 12 characters, and one whose length leaves one character over a multiple of four, is not base64.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][AllowEmptyString()][string]$Run)

    $body = $Run.TrimEnd('=')
    if ($body.Length -lt $script:TopologyEncodedMinimum -or ($body.Length % 4) -eq 1) { return $null }
    $standard = $body.Replace('-', '+').Replace('_', '/')
    $padded = $standard + ('=' * ((4 - ($standard.Length % 4)) % 4))
    $bytes = $null
    try { $bytes = [System.Convert]::FromBase64String($padded) }
    catch [System.FormatException] { return $null }
    $text = $null
    try { $text = [System.Text.UTF8Encoding]::new($false, $true).GetString($bytes) }
    catch [System.Text.DecoderFallbackException] { $text = $null }
    if ($null -ne $text) {
        $isText = $true
        foreach ($character in $text.ToCharArray()) {
            if ([char]::IsControl($character) -and $character -ne "`t" -and $character -ne "`r" -and $character -ne "`n") { $isText = $false; break }
        }
        if ($isText) { return $text }
    }
    @(
        ConvertTo-TopologyReading -Byte $bytes -Offset 0 -Width 1
        ConvertTo-TopologyReading -Byte $bytes -Offset 0 -Width 2
        ConvertTo-TopologyReading -Byte $bytes -Offset 1 -Width 2
    ) -join "`n"
}

function Test-TopologyEncodedRun {
    <#
    .SYNOPSIS
        Whether a run of base64 characters decodes to text that holds an identifier: a class of the leak check of the shared redactor (GUID, address, host, e-mail address, URL, secret, known name).
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param([Parameter(Mandatory)][AllowEmptyString()][string]$Run, [string[]]$KnownName = @())

    $decoded = ConvertFrom-TopologyEncodedRun -Run $Run
    if ($null -eq $decoded) { return $false }
    @(Get-FixtureLeak -Text $decoded -KnownName $KnownName).Count -gt 0
}

function Get-TopologyDecodeName {
    <#
    .SYNOPSIS
        The names that a decoded text is read for: those that the caller lists (at least three characters, as the shared redactor wants) and the real names that the document showed.
    #>
    [CmdletBinding()]
    [OutputType([string[]])]
    param([string[]]$KnownName = @(), [Parameter(Mandatory)][AllowEmptyCollection()][System.Collections.Generic.HashSet[string]]$Real)

    [string[]]@(@($KnownName | Where-Object { -not [string]::IsNullOrWhiteSpace($_) -and $_.Trim().Length -ge 3 } | ForEach-Object { $_.Trim() }) + @(Get-TopologyScanName -Real $Real))
}

function Convert-TopologyEncodedText {
    <#
    .SYNOPSIS
        A text with each hardware address and each encoded run that hides an identifier replaced by its fixed word; adds the class of each replacement to -Found.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)][AllowEmptyString()][string]$Text,
        [Parameter(Mandatory)][AllowEmptyCollection()][string[]]$KnownName,
        [Parameter(Mandatory)][AllowEmptyCollection()][System.Collections.Generic.HashSet[string]]$Found
    )

    $result = $Text
    if ($script:TopologyMacAddress.IsMatch($result)) {
        [void]$Found.Add('MAC address')
        $result = $script:TopologyMacAddress.Replace($result, $script:TopologyMacWord)
    }
    # Read here, so that the use inside the script block is not the only one (PSReviewUnusedParameter does not see into a nested script block).
    $context = @{ KnownName = $KnownName; Found = $Found; Word = $script:TopologyEncodedWord }
    $evaluator = {
        param($Match)
        if (-not (Test-TopologyEncodedRun -Run $Match.Value -KnownName $context.KnownName)) { return $Match.Value }
        [void]$context.Found.Add('encoded identifier')
        $context.Word
    }
    foreach ($pattern in $script:TopologyEncodedRun) { $result = $pattern.Replace($result, $evaluator) }
    $result
}

function Convert-TopologyEncodedNode {
    <#
    .SYNOPSIS
        The encoded pass: replaces, in every string value and every key of a JSON node, each hardware address and each encoded run that hides an identifier. Changes the node in place.
    #>
    [CmdletBinding()]
    [OutputType([void])]
    param(
        [AllowNull()][System.Text.Json.Nodes.JsonNode]$Node,
        [Parameter(Mandatory)][AllowEmptyCollection()][string[]]$KnownName,
        [Parameter(Mandatory)][AllowEmptyCollection()][System.Collections.Generic.HashSet[string]]$Found
    )

    if ($Node -is [System.Text.Json.Nodes.JsonObject]) {
        $names = [System.Collections.Generic.List[string]]::new()
        foreach ($pair in $Node) { $names.Add($pair.Key) }
        $newKey = [System.Collections.Generic.Dictionary[string, string]]::new([System.StringComparer]::Ordinal)
        foreach ($name in $names) {
            $keyText = Convert-TopologyEncodedText -Text $name -KnownName $KnownName -Found $Found
            if ($keyText -cne $name) { $newKey[$name] = $keyText }
            $child = $Node[$name]
            if ($child -is [System.Text.Json.Nodes.JsonValue] -and $child.GetValueKind() -eq [System.Text.Json.JsonValueKind]::String) {
                $text = $child.GetValue[string]()
                $changed = Convert-TopologyEncodedText -Text $text -KnownName $KnownName -Found $Found
                if ($changed -cne $text) { $Node[$name] = [System.Text.Json.Nodes.JsonValue]::Create($changed) }
            }
            else { Convert-TopologyEncodedNode -Node $child -KnownName $KnownName -Found $Found }
        }
        if ($newKey.Count -gt 0) { Set-TopologyObjectKey -Object $Node -NewKey $newKey }
    }
    elseif ($Node -is [System.Text.Json.Nodes.JsonArray]) {
        for ($index = 0; $index -lt $Node.Count; $index++) {
            $child = $Node[$index]
            if ($child -is [System.Text.Json.Nodes.JsonValue] -and $child.GetValueKind() -eq [System.Text.Json.JsonValueKind]::String) {
                $text = $child.GetValue[string]()
                $changed = Convert-TopologyEncodedText -Text $text -KnownName $KnownName -Found $Found
                if ($changed -cne $text) { $Node[$index] = [System.Text.Json.Nodes.JsonValue]::Create($changed) }
            }
            else { Convert-TopologyEncodedNode -Node $child -KnownName $KnownName -Found $Found }
        }
    }
}

function Get-TopologyEncodedLeak {
    <#
    .SYNOPSIS
        The classes that the encoded pass finds in the text of a fixture, in a fixed order: encoded identifier, MAC address. Nothing for a text that is not JSON (the caller refuses that).
    #>
    [CmdletBinding()]
    [OutputType([string[]])]
    param([Parameter(Mandatory)][AllowEmptyString()][string]$Text, [string[]]$KnownName = @())

    $root = $null
    try { $root = ConvertFrom-TopologyJsonText -Text $Text }
    catch [System.FormatException] { return [string[]]@() }
    $found = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
    $real = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
    Convert-TopologyEncodedNode -Node $root -KnownName @(Get-TopologyDecodeName -KnownName $KnownName -Real $real) -Found $found
    [string[]]@(@('encoded identifier', 'MAC address') | Where-Object { $found.Contains($_) })
}

function ConvertTo-RedactedTopologyFixture {
    <#
    .SYNOPSIS
        A topology answer or a hand-written network sample as the text of a fixture that holds no name, id, address or host of a real environment.

    .DESCRIPTION
        The steps, in this order: the text is read as JSON (an object or a list, else it throws); each name of a resource, resource group, computer or admin user, and each
        name in a resource id, becomes the placeholder of its kind (vnet-1, subnet-1, nsg-1, rule-1, rt-1, route-1, zone-1, id-1, vm-1, nic-1, pe-1, peering-1, link-1, disk-1,
        rg-1, res-1, user-1, conn-1, ipconfig-1; one number for one name in any letter case, in the order of first appearance, and the numbering continues in a second call
        that shares the registry); a key that is a resource id gets the same treatment (and two keys never collapse into one: a key that is taken gets -2, -3); tags become {} and
        the members that hold free text or a secret ""; a registered name of four characters or more, or its underscore form, that sits in a string value or in a key, where no rule
        looks for a name, becomes <name-n>; the document is written with two spaces and line feeds; the shared redactor (ConvertTo-RedactedFixture) replaces the GUIDs, addresses,
        hosts, URLs and emails (in values and in keys) and the names of -KnownName and throws for what it cannot replace. The platform subnet names
        (GatewaySubnet, AzureFirewallSubnet, AzureFirewallManagementSubnet, AzureBastionSubnet), the types, the locations, the sizes and the enumerations are kept. A name that
        already has the form of a placeholder is left alone, so the output of a call is accepted again unchanged. Every exception names a class and never a value.

        The members that hold free text or a secret, whose plain string value (and the strings of a list under such a member) is emptied whatever it looks like: displayName, description,
        comments, notes, customData, userData, connectionString, and any member whose name holds password, secret, key, token, credential or connection, in any letter case. The members
        computerName and adminUsername are replaced by a placeholder of their kind.

    .PARAMETER Text
        The JSON text.

    .PARAMETER KnownName
        Names the wrapper cannot know (as for ConvertTo-RedactedFixture): taken from the settings of the environment at run time, never typed into code.

    .PARAMETER Registry
        A hashtable that several calls share, so that one name has one placeholder in every fixture of a run. It holds the real names, in memory only.

    .PARAMETER AllowDocumentationAddress
        Keeps the addresses of the three documentation ranges of RFC 5737 (192.0.2.0/24, 198.51.100.0/24, 203.0.113.0/24) and replaces every other address; for the hand-written
        samples, whose rules need addresses that are inside or outside a range. Without it every address becomes <ip-n>.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)][AllowEmptyString()][string]$Text,
        [string[]]$KnownName = @(),
        [hashtable]$Registry,
        [switch]$AllowDocumentationAddress
    )

    if ($null -eq $Registry) { $Registry = @{} }
    $root = ConvertFrom-TopologyJsonText -Text $Text
    $real = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
    Convert-TopologyNode -Node $root -ItemKind $null -Registry $Registry -Real $real
    $scan = Get-TopologyNameScan -Real $real
    if ($null -ne $scan) { Convert-TopologyFreeText -Node $root -Scan $scan -Registry $Registry }
    $encodedFound = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
    Convert-TopologyEncodedNode -Node $root -KnownName @(Get-TopologyDecodeName -KnownName $KnownName -Real $real) -Found $encodedFound
    $result = ConvertTo-TopologyJsonText -Node $root

    $protected = $null
    if ($AllowDocumentationAddress) {
        $protected = Protect-TopologyDocumentationAddress -Text $result
        $result = $protected.Text
    }
    $result = ConvertTo-RedactedFixture -Text $result -KnownName $KnownName -Registry $Registry
    if ($null -ne $protected) {
        foreach ($token in $protected.Token.Keys) { $result = $result.Replace($token, [string]$protected.Token[$token]) }
    }
    $result
}

function Assert-RedactedTopologyFixture {
    <#
    .SYNOPSIS
        The gate form of the wrapper: throws, naming a class and never a value, when redacting a document would change it.

    .DESCRIPTION
        First the leak check of the shared redactor over the text (GUID, IPv4 address, IPv6 address, Azure or Microsoft host, email address, URL, known name, secret; the documentation
        addresses are not counted when they are allowed). Then the document is redacted with a registry of its own and compared with itself in a fixed layout: a name, a tag, a description,
        a free-text or secret member or a key that names a resource that the wrapper would replace makes it throw "resource name, tag or description ...". A text that is not JSON throws.
        A fixture that this passes needs no further redaction.
    #>
    [CmdletBinding()]
    [OutputType([void])]
    param(
        [Parameter(Mandatory)][AllowEmptyString()][string]$Text,
        [string[]]$KnownName = @(),
        [switch]$AllowDocumentationAddress
    )

    $subject = $Text
    if ($AllowDocumentationAddress) { $subject = (Protect-TopologyDocumentationAddress -Text $Text).Text }
    $classes = [System.Collections.Generic.List[string]]::new()
    foreach ($class in @(Get-FixtureLeak -Text $subject -KnownName $KnownName)) { $classes.Add($class) }
    foreach ($class in @(Get-TopologyEncodedLeak -Text $subject -KnownName $KnownName)) { $classes.Add($class) }
    if ($classes.Count -gt 0) { throw [System.InvalidOperationException]::new('The fixture is not redacted; the leak check finds: ' + ($classes -join ', ') + '.') }

    $own = ConvertTo-TopologyJsonText -Node (ConvertFrom-TopologyJsonText -Text $Text)
    $redacted = ConvertTo-RedactedTopologyFixture -Text $Text -KnownName $KnownName -Registry @{} -AllowDocumentationAddress:$AllowDocumentationAddress
    if ($redacted -cne $own) { throw [System.InvalidOperationException]::new('The fixture is not redacted: it holds a resource name, tag or description (or a free-text or secret member, or a key that names a resource) that redaction would change.') }
}

# ---- what the fixture of a policy assignment may keep ----
#
# An assignment holds text that a person typed (a non-compliance message, a description, a display name, the metadata that a tool adds) and the times and the people of its metadata and its system
# data, and no rule of the redactor knows them: a live answer can hold a program name, a wiki path and the times and the people of a change. So the fixture of an assignment is
# built from what it may keep and not from what it may not (ConvertTo-PolicyAssignmentFixtureText): the members below, at their paths, kept when their value has the form of what the API puts there;
# every other string becomes one constant ('') and every other number another (0), a boolean and a null stay, and the keys that are left stay as the shape of the answer. Assert-PolicyFixtureNoFreeText
# is the rule that says so for any fixture under policy/, for the writer of the driver and for the harness.
$script:PolicyStringConstant = ''
$script:PolicyNumberConstant = 0
# A key that may stay as shape: an identifier. A key that is not one (a resource id, a sentence) is dropped, because it may hold an id or a name.
$script:PolicyKeyPattern = [regex]::new('\A[A-Za-z][A-Za-z0-9_]{0,63}\z', [System.Text.RegularExpressions.RegexOptions]::CultureInvariant)
$script:PolicyIdPattern = [regex]::new('\A/(?:subscriptions|providers)/[A-Za-z0-9._()/-]{1,1000}\z', [System.Text.RegularExpressions.RegexOptions]::CultureInvariant)
$script:PolicyNamePattern = [regex]::new('\A[A-Za-z0-9._()-]{1,128}\z', [System.Text.RegularExpressions.RegexOptions]::CultureInvariant)
$script:PolicyTypePattern = [regex]::new('\A[A-Za-z0-9.]{1,64}(?:/[A-Za-z0-9.]{1,64}){0,4}\z', [System.Text.RegularExpressions.RegexOptions]::CultureInvariant)
$script:PolicyDefinitionIdPattern = [regex]::new(
    '\A/(?:subscriptions/[A-Za-z0-9._()-]{1,128}/|providers/Microsoft\.Management/managementGroups/[A-Za-z0-9._()-]{1,128}/)?providers/Microsoft\.Authorization/policy(?:Set)?Definitions/[A-Za-z0-9._()-]{1,128}\z',
    [System.Text.RegularExpressions.RegexOptions]::IgnoreCase -bor [System.Text.RegularExpressions.RegexOptions]::CultureInvariant)
$script:PolicyEffectWord = [System.Collections.Generic.HashSet[string]]::new([string[]]@('Append', 'Audit', 'AuditIfNotExists', 'Deny', 'DenyAction', 'DeployIfNotExists', 'Disabled', 'Manual', 'Modify', 'AddToNetworkGroup', 'Mutate'), [System.StringComparer]::OrdinalIgnoreCase)
$script:PolicyEnforcementWord = [System.Collections.Generic.HashSet[string]]::new([string[]]@('Default', 'DoNotEnforce'), [System.StringComparer]::OrdinalIgnoreCase)
$script:PolicyIdentityTypeWord = [System.Collections.Generic.HashSet[string]]::new([string[]]@('None', 'SystemAssigned', 'UserAssigned', 'SystemAssigned, UserAssigned', 'SystemAssigned,UserAssigned'), [System.StringComparer]::OrdinalIgnoreCase)
# The public regions of Azure (their programmatic names) and the word of a policy that applies everywhere.
$script:PolicyLocationWord = [System.Collections.Generic.HashSet[string]]::new([string[]]@(
        'global', 'eastus', 'eastus2', 'eastus3', 'westus', 'westus2', 'westus3', 'centralus', 'northcentralus', 'southcentralus', 'westcentralus', 'canadacentral', 'canadaeast', 'mexicocentral',
        'brazilsouth', 'brazilsoutheast', 'chilecentral', 'northeurope', 'westeurope', 'uksouth', 'ukwest', 'francecentral', 'francesouth', 'germanywestcentral', 'germanynorth', 'switzerlandnorth',
        'switzerlandwest', 'norwayeast', 'norwaywest', 'swedencentral', 'polandcentral', 'italynorth', 'spaincentral', 'eastasia', 'southeastasia', 'japaneast', 'japanwest', 'koreacentral', 'koreasouth',
        'australiaeast', 'australiasoutheast', 'australiacentral', 'australiacentral2', 'newzealandnorth', 'indonesiacentral', 'malaysiawest', 'centralindia', 'southindia', 'westindia', 'jioindiawest',
        'jioindiacentral', 'uaenorth', 'uaecentral', 'qatarcentral', 'israelcentral', 'southafricanorth', 'southafricawest'), [System.StringComparer]::OrdinalIgnoreCase)
# The keys of the metadata of an assignment that the portal and the tools of Azure write; every other key is the user's (data, like the keys of tags) and is dropped.
$script:PolicyMetadataKey = [System.Collections.Generic.HashSet[string]]::new([string[]]@('assignedBy', 'createdBy', 'createdOn', 'updatedBy', 'updatedOn', 'parameterScopes', 'category', 'version'), [System.StringComparer]::OrdinalIgnoreCase)
# The names (lower case, without underscore or dash) of the members of the metadata and the system data that say who and when; the rule wants the constant there, in any letter case.
$script:PolicyPersonTimeName = [System.Collections.Generic.HashSet[string]]::new([string[]]@(
        'createdon', 'createdat', 'createdby', 'createdbytype', 'updatedon', 'updatedat', 'updatedby', 'assignedon', 'assignedat', 'assignedby',
        'lastmodifiedon', 'lastmodifiedat', 'lastmodifiedby', 'lastmodifiedbytype', 'modifiedon', 'modifiedat', 'modifiedby'), [System.StringComparer]::Ordinal)
$script:PolicyTimeText = [regex]::new('\A\s*[0-9]{4}-[0-9]{2}-[0-9]{2}', [System.Text.RegularExpressions.RegexOptions]::CultureInvariant)

function Get-PolicyNodeKind {
    <#
    .SYNOPSIS
        The kind of a JSON node: object, array, string, number, boolean or null.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([AllowNull()][System.Text.Json.Nodes.JsonNode]$Node)

    if ($null -eq $Node) { return 'null' }
    if ($Node -is [System.Text.Json.Nodes.JsonObject]) { return 'object' }
    if ($Node -is [System.Text.Json.Nodes.JsonArray]) { return 'array' }
    switch ($Node.GetValueKind()) {
        ([System.Text.Json.JsonValueKind]::String) { return 'string' }
        ([System.Text.Json.JsonValueKind]::Number) { return 'number' }
        ([System.Text.Json.JsonValueKind]::True) { return 'boolean' }
        ([System.Text.Json.JsonValueKind]::False) { return 'boolean' }
    }
    'null'
}

function ConvertTo-PolicyDeniedNode {
    <#
    .SYNOPSIS
        A copy of a node that keeps its shape and nothing that it says: every string becomes the constant '', every number 0, a boolean and a null stay, and a key that is not an identifier is dropped.
    #>
    [CmdletBinding()]
    [OutputType([System.Text.Json.Nodes.JsonNode])]
    param([AllowNull()][System.Text.Json.Nodes.JsonNode]$Node)

    switch (Get-PolicyNodeKind -Node $Node) {
        'object' {
            $copy = [System.Text.Json.Nodes.JsonObject]::new()
            foreach ($pair in $Node) {
                if ($script:PolicyKeyPattern.IsMatch($pair.Key)) { $copy.Add($pair.Key, (ConvertTo-PolicyDeniedNode -Node $pair.Value)) }
            }
            return , $copy
        }
        'array' {
            $copy = [System.Text.Json.Nodes.JsonArray]::new()
            foreach ($item in $Node) { $copy.Add((ConvertTo-PolicyDeniedNode -Node $item)) }
            return , $copy
        }
        'string' { return [System.Text.Json.Nodes.JsonValue]::Create($script:PolicyStringConstant) }
        'number' { return [System.Text.Json.Nodes.JsonValue]::Create($script:PolicyNumberConstant) }
        'boolean' { return $Node.DeepClone() }
    }
    $null
}

function ConvertTo-PolicyKeptNode {
    <#
    .SYNOPSIS
        A string node that has the form of what the API puts here (it matches the pattern or is in the set) as it is; anything else as the denied copy of the node.
    #>
    [CmdletBinding()]
    [OutputType([System.Text.Json.Nodes.JsonNode])]
    param(
        [AllowNull()][System.Text.Json.Nodes.JsonNode]$Node,
        [regex]$Pattern,
        [System.Collections.Generic.HashSet[string]]$Set
    )

    if ((Get-PolicyNodeKind -Node $Node) -ceq 'string') {
        $text = $Node.GetValue[string]()
        if (($null -ne $Pattern -and $Pattern.IsMatch($text)) -or ($null -ne $Set -and $Set.Contains($text))) { return [System.Text.Json.Nodes.JsonValue]::Create($text) }
    }
    ConvertTo-PolicyDeniedNode -Node $Node
}

function ConvertTo-PolicyParameterValueNode {
    <#
    .SYNOPSIS
        The value of a parameter of an assignment: a boolean, a number and a null as they are, a string only when it is a word of the policy effects or a public region, every string else as '', and a list or an object member by member.
    #>
    [CmdletBinding()]
    [OutputType([System.Text.Json.Nodes.JsonNode])]
    param([AllowNull()][System.Text.Json.Nodes.JsonNode]$Node)

    switch (Get-PolicyNodeKind -Node $Node) {
        'string' {
            $text = $Node.GetValue[string]()
            if ($script:PolicyEffectWord.Contains($text) -or $script:PolicyLocationWord.Contains($text)) { return [System.Text.Json.Nodes.JsonValue]::Create($text) }
            return [System.Text.Json.Nodes.JsonValue]::Create($script:PolicyStringConstant)
        }
        'number' { return $Node.DeepClone() }
        'boolean' { return $Node.DeepClone() }
        'array' {
            $copy = [System.Text.Json.Nodes.JsonArray]::new()
            foreach ($item in $Node) { $copy.Add((ConvertTo-PolicyParameterValueNode -Node $item)) }
            return , $copy
        }
        'object' {
            $copy = [System.Text.Json.Nodes.JsonObject]::new()
            foreach ($pair in $Node) {
                if ($script:PolicyKeyPattern.IsMatch($pair.Key)) { $copy.Add($pair.Key, (ConvertTo-PolicyParameterValueNode -Node $pair.Value)) }
            }
            return , $copy
        }
    }
    $null
}

function ConvertTo-PolicyParameterNode {
    <#
    .SYNOPSIS
        The parameters of an assignment: the names stay (the keys), each value as ConvertTo-PolicyParameterValueNode says, every other member of a parameter denied.
    #>
    [CmdletBinding()]
    [OutputType([System.Text.Json.Nodes.JsonNode])]
    param([AllowNull()][System.Text.Json.Nodes.JsonNode]$Node)

    if ((Get-PolicyNodeKind -Node $Node) -cne 'object') { return ConvertTo-PolicyDeniedNode -Node $Node }
    $copy = [System.Text.Json.Nodes.JsonObject]::new()
    foreach ($pair in $Node) {
        if (-not $script:PolicyKeyPattern.IsMatch($pair.Key)) { continue }
        if ((Get-PolicyNodeKind -Node $pair.Value) -ceq 'object') {
            $wrapper = [System.Text.Json.Nodes.JsonObject]::new()
            foreach ($member in $pair.Value) {
                if (-not $script:PolicyKeyPattern.IsMatch($member.Key)) { continue }
                if ($member.Key -ieq 'value') { $wrapper.Add($member.Key, (ConvertTo-PolicyParameterValueNode -Node $member.Value)) }
                else { $wrapper.Add($member.Key, (ConvertTo-PolicyDeniedNode -Node $member.Value)) }
            }
            $copy.Add($pair.Key, $wrapper)
        }
        else { $copy.Add($pair.Key, (ConvertTo-PolicyParameterValueNode -Node $pair.Value)) }
    }
    , $copy
}

function ConvertTo-PolicyMetadataNode {
    <#
    .SYNOPSIS
        The metadata of an assignment: only the keys that the portal and the tools of Azure write, each with the denied copy of its value (a person or a time becomes ''); every key of the user is dropped.
    #>
    [CmdletBinding()]
    [OutputType([System.Text.Json.Nodes.JsonNode])]
    param([AllowNull()][System.Text.Json.Nodes.JsonNode]$Node)

    if ((Get-PolicyNodeKind -Node $Node) -cne 'object') { return ConvertTo-PolicyDeniedNode -Node $Node }
    $copy = [System.Text.Json.Nodes.JsonObject]::new()
    foreach ($pair in $Node) {
        if ($script:PolicyMetadataKey.Contains($pair.Key) -and $script:PolicyKeyPattern.IsMatch($pair.Key)) { $copy.Add($pair.Key, (ConvertTo-PolicyDeniedNode -Node $pair.Value)) }
    }
    , $copy
}

function ConvertTo-PolicyIdentityNode {
    <#
    .SYNOPSIS
        The identity of an assignment: its type when it is one of the types of the API; the ids that it holds (principal, tenant, identities) as ''.
    #>
    [CmdletBinding()]
    [OutputType([System.Text.Json.Nodes.JsonNode])]
    param([AllowNull()][System.Text.Json.Nodes.JsonNode]$Node)

    if ((Get-PolicyNodeKind -Node $Node) -cne 'object') { return ConvertTo-PolicyDeniedNode -Node $Node }
    $copy = [System.Text.Json.Nodes.JsonObject]::new()
    foreach ($pair in $Node) {
        if (-not $script:PolicyKeyPattern.IsMatch($pair.Key)) { continue }
        if ($pair.Key -ieq 'type') { $copy.Add($pair.Key, (ConvertTo-PolicyKeptNode -Node $pair.Value -Set $script:PolicyIdentityTypeWord)) }
        else { $copy.Add($pair.Key, (ConvertTo-PolicyDeniedNode -Node $pair.Value)) }
    }
    , $copy
}

function ConvertTo-PolicyPropertiesNode {
    <#
    .SYNOPSIS
        The properties of an assignment: policyDefinitionId, scope, notScopes (ids), enforcementMode (a word of the API), the parameters and the metadata as their functions say; every other member (description, displayName, nonComplianceMessages, instanceId, ...) denied.
    #>
    [CmdletBinding()]
    [OutputType([System.Text.Json.Nodes.JsonNode])]
    param([AllowNull()][System.Text.Json.Nodes.JsonNode]$Node)

    if ((Get-PolicyNodeKind -Node $Node) -cne 'object') { return ConvertTo-PolicyDeniedNode -Node $Node }
    $copy = [System.Text.Json.Nodes.JsonObject]::new()
    foreach ($pair in $Node) {
        if (-not $script:PolicyKeyPattern.IsMatch($pair.Key)) { continue }
        switch ($pair.Key.ToLowerInvariant()) {
            'policydefinitionid' { $copy.Add($pair.Key, (ConvertTo-PolicyKeptNode -Node $pair.Value -Pattern $script:PolicyDefinitionIdPattern)) }
            'enforcementmode' { $copy.Add($pair.Key, (ConvertTo-PolicyKeptNode -Node $pair.Value -Set $script:PolicyEnforcementWord)) }
            'scope' { $copy.Add($pair.Key, (ConvertTo-PolicyKeptNode -Node $pair.Value -Pattern $script:PolicyIdPattern)) }
            'notscopes' {
                if ((Get-PolicyNodeKind -Node $pair.Value) -ceq 'array') {
                    $list = [System.Text.Json.Nodes.JsonArray]::new()
                    foreach ($item in $pair.Value) { $list.Add((ConvertTo-PolicyKeptNode -Node $item -Pattern $script:PolicyIdPattern)) }
                    $copy.Add($pair.Key, $list)
                }
                else { $copy.Add($pair.Key, (ConvertTo-PolicyDeniedNode -Node $pair.Value)) }
            }
            'parameters' { $copy.Add($pair.Key, (ConvertTo-PolicyParameterNode -Node $pair.Value)) }
            'metadata' { $copy.Add($pair.Key, (ConvertTo-PolicyMetadataNode -Node $pair.Value)) }
            default { $copy.Add($pair.Key, (ConvertTo-PolicyDeniedNode -Node $pair.Value)) }
        }
    }
    , $copy
}

function ConvertTo-PolicyAssignmentNode {
    <#
    .SYNOPSIS
        One policy assignment: id, name, type (the form of an ARM id, a name and a type), location (a public region), identity and properties as their functions say; every other member (systemData and the rest) denied.
    #>
    [CmdletBinding()]
    [OutputType([System.Text.Json.Nodes.JsonNode])]
    param([AllowNull()][System.Text.Json.Nodes.JsonNode]$Node)

    if ((Get-PolicyNodeKind -Node $Node) -cne 'object') { return ConvertTo-PolicyDeniedNode -Node $Node }
    $copy = [System.Text.Json.Nodes.JsonObject]::new()
    foreach ($pair in $Node) {
        if (-not $script:PolicyKeyPattern.IsMatch($pair.Key)) { continue }
        switch ($pair.Key.ToLowerInvariant()) {
            'id' { $copy.Add($pair.Key, (ConvertTo-PolicyKeptNode -Node $pair.Value -Pattern $script:PolicyIdPattern)) }
            'name' { $copy.Add($pair.Key, (ConvertTo-PolicyKeptNode -Node $pair.Value -Pattern $script:PolicyNamePattern)) }
            'type' { $copy.Add($pair.Key, (ConvertTo-PolicyKeptNode -Node $pair.Value -Pattern $script:PolicyTypePattern)) }
            'location' { $copy.Add($pair.Key, (ConvertTo-PolicyKeptNode -Node $pair.Value -Set $script:PolicyLocationWord)) }
            'identity' { $copy.Add($pair.Key, (ConvertTo-PolicyIdentityNode -Node $pair.Value)) }
            'properties' { $copy.Add($pair.Key, (ConvertTo-PolicyPropertiesNode -Node $pair.Value)) }
            default { $copy.Add($pair.Key, (ConvertTo-PolicyDeniedNode -Node $pair.Value)) }
        }
    }
    , $copy
}

function ConvertTo-PolicyAssignmentFixtureText {
    <#
    .SYNOPSIS
        The answer of a policy assignments read (a list, a bare list or one assignment) as the text of a fixture that holds no free text, no person and no time; the input is not changed.

    .DESCRIPTION
        What stays, at its path: id, name and type of each assignment (the redaction of the fixture replaces the names and the ids that they hold), location when it is a public region,
        identity.type, properties.policyDefinitionId, properties.scope, properties.notScopes, properties.enforcementMode, the keys of properties.parameters with their values when these are a boolean, a number, a
        word of the policy effects or a public region (a list or an object of such values too), the keys that the portal writes into properties.metadata, and the shape of everything else. Every other
        string (a description, a display name, the message of a non-compliance message, the times and the people of metadata and systemData, an id of an identity, a parameter value that is not one of
        the words above) becomes '', every other number 0. A member of the list answer other than value (nextLink) is denied the same way. The text that this returns is JSON of two spaces and line feeds, and
        goes on to the redaction of the fixture (ConvertTo-RedactedTopologyFixture), which replaces the names and the ids that stay.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][AllowEmptyString()][string]$Text)

    $root = ConvertFrom-TopologyJsonText -Text $Text
    if ($root -is [System.Text.Json.Nodes.JsonArray]) {
        $result = [System.Text.Json.Nodes.JsonArray]::new()
        foreach ($item in $root) { $result.Add((ConvertTo-PolicyAssignmentNode -Node $item)) }
    }
    elseif ($root['value'] -is [System.Text.Json.Nodes.JsonArray]) {
        $result = [System.Text.Json.Nodes.JsonObject]::new()
        foreach ($pair in $root) {
            if (-not $script:PolicyKeyPattern.IsMatch($pair.Key)) { continue }
            if ($pair.Key -ceq 'value') {
                $list = [System.Text.Json.Nodes.JsonArray]::new()
                foreach ($item in $pair.Value) { $list.Add((ConvertTo-PolicyAssignmentNode -Node $item)) }
                $result.Add($pair.Key, $list)
            }
            else { $result.Add($pair.Key, (ConvertTo-PolicyDeniedNode -Node $pair.Value)) }
        }
    }
    else { $result = ConvertTo-PolicyAssignmentNode -Node $root }
    ConvertTo-TopologyJsonText -Node $result
}

function Test-PolicyConstantNode {
    <#
    .SYNOPSIS
        Whether every leaf under a node is a constant of the policy fixtures: '' for a string, 0 for a number, a boolean or a null.
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param([AllowNull()][System.Text.Json.Nodes.JsonNode]$Node)

    switch (Get-PolicyNodeKind -Node $Node) {
        'object' { foreach ($pair in $Node) { if (-not (Test-PolicyConstantNode -Node $pair.Value)) { return $false } } return $true }
        'array' { foreach ($item in $Node) { if (-not (Test-PolicyConstantNode -Node $item)) { return $false } } return $true }
        'string' { return ($Node.GetValue[string]().Length -eq 0) }
        'number' { return ($Node.ToJsonString() -ceq '0') }
    }
    $true
}

function Find-PolicyFreeTextClass {
    <#
    .SYNOPSIS
        Adds to a list the classes of free text, person and time that a node holds: a leaf under nonComplianceMessages that is not the constant, a member of metadata or systemData that names a
        time or a person (any letter case, underscores and dashes ignored) and does not hold the constant, a time-shaped string under metadata or systemData.
    #>
    [CmdletBinding()]
    [OutputType([void])]
    param(
        [AllowNull()][System.Text.Json.Nodes.JsonNode]$Node,
        [Parameter(Mandatory)][bool]$InMetadata,
        [Parameter(Mandatory)][bool]$InMessage,
        [Parameter(Mandatory)][AllowEmptyCollection()][System.Collections.Generic.List[string]]$Class
    )

    switch (Get-PolicyNodeKind -Node $Node) {
        'object' {
            foreach ($pair in $Node) {
                $lower = $pair.Key.ToLowerInvariant()
                $meta = $InMetadata -or $lower -ceq 'metadata' -or $lower -ceq 'systemdata'
                $message = $InMessage -or $lower -ceq 'noncompliancemessages'
                if ($meta -and $script:PolicyPersonTimeName.Contains($lower.Replace('_', '').Replace('-', '')) -and -not (Test-PolicyConstantNode -Node $pair.Value)) {
                    $Class.Add('a member of metadata or systemData that names a time or a person and does not hold the constant')
                }
                Find-PolicyFreeTextClass -Node $pair.Value -InMetadata $meta -InMessage $message -Class $Class
            }
        }
        'array' { foreach ($item in $Node) { Find-PolicyFreeTextClass -Node $item -InMetadata $InMetadata -InMessage $InMessage -Class $Class } }
        'string' {
            $text = $Node.GetValue[string]()
            if ($InMessage -and $text.Length -gt 0) { $Class.Add('a non-compliance message that is not the constant') }
            if ($InMetadata -and $script:PolicyTimeText.IsMatch($text)) { $Class.Add('a time under metadata or systemData') }
        }
        'number' { if ($InMessage -and $Node.ToJsonString() -cne '0') { $Class.Add('a non-compliance message that is not the constant') } }
    }
}

function Assert-PolicyFixtureNoFreeText {
    <#
    .SYNOPSIS
        The rule for every fixture under policy/: throws, naming a class and never a value, when the text holds the free text of a non-compliance message, or a time or a person under metadata or systemData.

    .DESCRIPTION
        A leaf under nonComplianceMessages (an object or a list of them, any depth) must be '' (or 0, a boolean, a null). A member of an object named metadata or systemData (any depth, any letter case) whose
        name is createdOn, createdAt, createdBy, createdByType, updatedOn, updatedAt, updatedBy, assignedOn, assignedAt, assignedBy, lastModifiedOn, lastModifiedAt, lastModifiedBy, lastModifiedByType,
        modifiedOn, modifiedAt or modifiedBy (any letter case; an underscore or a dash in the name is ignored) must hold the constant too, and no string under metadata or systemData may begin like a
        timestamp, whatever its member is called. The definitions of built-in policies (name, version and category in their metadata) pass.
    #>
    [CmdletBinding()]
    [OutputType([void])]
    param([Parameter(Mandatory)][AllowEmptyString()][string]$Text)

    $root = ConvertFrom-TopologyJsonText -Text $Text
    $class = [System.Collections.Generic.List[string]]::new()
    Find-PolicyFreeTextClass -Node $root -InMetadata $false -InMessage $false -Class $class
    if ($class.Count -gt 0) { throw [System.InvalidOperationException]::new('The policy fixture holds free text, a person or a time: ' + (@($class | Select-Object -Unique) -join '; ') + '.') }
}

function Add-JsonKeyPath {
    <#
    .SYNOPSIS
        Adds the key paths of one value to a set: a.b for a member, [] for the items of a list (recorded only when the list has an item), the members of a tags object not at all.
    #>
    [CmdletBinding()]
    [OutputType([void])]
    param(
        [AllowNull()][object]$Value,
        [Parameter(Mandatory)][AllowEmptyString()][string]$Prefix,
        [Parameter(Mandatory)][AllowEmptyCollection()][System.Collections.Generic.SortedSet[string]]$Set
    )

    if ($Value -is [System.Collections.IDictionary] -or $Value -is [System.Management.Automation.PSCustomObject]) {
        foreach ($member in @(Get-JsonMemberEntry -Value $Value)) {
            $path = if ($Prefix.Length -eq 0) { $member.Name } else { $Prefix + '.' + $member.Name }
            [void]$Set.Add($path)
            if ([string]::Equals($member.Name, 'tags', [System.StringComparison]::OrdinalIgnoreCase) -and ($member.Value -is [System.Collections.IDictionary] -or $member.Value -is [System.Management.Automation.PSCustomObject])) { continue }
            Add-JsonKeyPath -Value $member.Value -Prefix $path -Set $Set
        }
        return
    }
    if ($Value -is [System.Collections.IEnumerable] -and $Value -isnot [string]) {
        $items = @($Value)
        $path = $Prefix + '[]'
        if ($items.Count -gt 0) { [void]$Set.Add($path) }
        foreach ($item in $items) { Add-JsonKeyPath -Value $item -Prefix $path -Set $Set }
    }
}

function Get-JsonKeyPath {
    <#
    .SYNOPSIS
        The property key paths of a JSON document, sorted ordinally and without duplicates: a.b for a member, [] for the items of a list, the union over the items.

    .DESCRIPTION
        A redactor replaces values and a path says what a document has, so two documents that differ only in values have the same paths. The members of a tags object are data and not shape
        (their keys are the user's), so only the path of tags itself is listed. A list with no item lists its own path only; a scalar root has no path; a list root starts with [].
    #>
    [CmdletBinding()]
    [OutputType([string[]])]
    param([Parameter(Mandatory)][AllowNull()][object]$Json)

    $document = $Json
    if ($Json -is [string]) { $document = ConvertFrom-SpikeManifestText -Text $Json }
    $set = [System.Collections.Generic.SortedSet[string]]::new([System.StringComparer]::Ordinal)
    Add-JsonKeyPath -Value $document -Prefix '' -Set $set
    [string[]]@($set)
}

function Compare-JsonKeyPaths {
    <#
    .SYNOPSIS
        Compares two JSON documents by their property key paths: {Equal, OnlyInReference, OnlyInDifference}.

    .DESCRIPTION
        The plural name is part of the interface of the wrapper, so the analyzer's singular-noun rule is suppressed.
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseSingularNouns', '', Justification = 'The name is the contract of the plan.')]
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][AllowNull()][object]$Reference,
        [Parameter(Mandatory)][AllowNull()][object]$Difference
    )

    $referencePath = [string[]]@(Get-JsonKeyPath -Json $Reference)
    $differencePath = [string[]]@(Get-JsonKeyPath -Json $Difference)
    $onlyReference = [string[]]@($referencePath | Where-Object { $_ -cnotin $differencePath })
    $onlyDifference = [string[]]@($differencePath | Where-Object { $_ -cnotin $referencePath })
    [pscustomobject]@{ Equal = ($onlyReference.Count -eq 0 -and $onlyDifference.Count -eq 0); OnlyInReference = $onlyReference; OnlyInDifference = $onlyDifference }
}
