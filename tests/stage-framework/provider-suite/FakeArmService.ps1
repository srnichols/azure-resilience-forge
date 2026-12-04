#Requires -Version 7.4

# What the service adds to what a provider made: the service members of the generic restore-provider suite v2.4. FakeArm.ps1 dot-sources this file; it holds only functions and is additive and
# opt-in: a fake that was never given a stamp for a kind of resource, a default, a top-level member to echo, an entry for a parent or a collection to list behaves exactly as it did before.
#
# The real services answer more than the PUT said. A database reads Online, a private endpoint Succeeded, a flexible server shows its public network access as Disabled, a cluster has a node resource group and an
# identity, an extension its own identity, a role assignment its scope, and a server lists an Approved connection to the private endpoint that names it. The fake stored the body of the PUT and stamped ONE state
# member on it, so a provider that waits for what the service adds, or reads it to prove that its restore is private, ended in a timeout that was never its fault. What this file models, and nothing else:
#   - serviceDefaults: after a PUT whose id matches, the members that the PUT did not send are added to the STORED resource (a member that the provider sent is never overwritten);
#   - the echo (top-level members of the PUT that a read shows, and the principals that the service assigns), the entry that a child adds to its parent, and the listing of an extension collection.
# A pattern is a regular expression over the id of a resource (the path without its query), letter case ignored: anchor it with \z.

Set-StrictMode -Version Latest

function Add-FakeArmStamp {
    <#
    .SYNOPSIS
        A stamp for one kind of resource: every resource that the fake makes while the scenario runs and whose id matches the pattern gets properties.<Member> = <Value>, beside the single stamp of the arm (PutStamp) and
        after it, in the order in which the entries were added. A later entry wins over an earlier one and over the single stamp for the same member.
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][pscustomobject]$Arm,
        [Parameter(Mandatory)][string]$Pattern,
        [Parameter(Mandatory)][string]$Value,
        [string]$Member = 'provisioningState'
    )

    $Arm.PutStamps.Add([pscustomobject]@{ Pattern = $Pattern; Member = $Member; Value = $Value })
}

function Add-FakeArmDefault {
    <#
    .SYNOPSIS
        A service default: after a PUT of a resource whose id matches the pattern, each member of -Set is added to the stored resource unless the PUT sent it.

    .PARAMETER Set
        The members, in order: objects { Path, Value }. A path is the segments of a dotted path whose first segment is properties or a top-level member (identity, sku, kind, zones); a value is any
        JSON value as the converter of the suite reads it (ordered tables, arrays, texts, numbers, booleans), the texts of which may hold the tokens id, name, group, subscription, scope and location in braces.
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][pscustomobject]$Arm,
        [Parameter(Mandatory)][string]$Pattern,
        [Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Set
    )

    $members = [System.Collections.Generic.List[object]]::new()
    foreach ($item in $Set) { $members.Add([pscustomobject]@{ Path = [string[]]@($item.Path); Value = $item.Value }) }
    $Arm.ServiceDefaults.Add([pscustomobject]@{ Pattern = $Pattern; Set = $members.ToArray() })
}

function Add-FakeArmEcho {
    <#
    .SYNOPSIS
        An echo for one kind of resource: after a PUT of a resource whose id matches the pattern, the top-level members of the BODY that the entry lists (identity, sku, kind, zones) are kept on the stored resource
        and shown by every read, between the name and the properties, in the order of the entry. A real service shows them; the fake showed only the properties. With -PrincipalId the service assigns that principal to
        the identity that the body sent: to identity.principalId when its type is SystemAssigned, and to every entry of identity.userAssignedIdentities.

    .PARAMETER Member
        The members to show, in order. A member that the body did not carry, or sent as null, is not shown.

    .PARAMETER PrincipalId
        The principal that the service assigns (a GUID that the fixture gives, so that a canned read can name the same one); empty for none. It needs identity among the members.
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][pscustomobject]$Arm,
        [Parameter(Mandatory)][string]$Pattern,
        [Parameter(Mandatory)][string[]]$Member,
        [AllowEmptyString()][string]$PrincipalId = ''
    )

    $Arm.Echo.Add([pscustomobject]@{ Pattern = $Pattern; Member = [string[]]@($Member); PrincipalId = $PrincipalId })
}

function Add-FakeArmListCollection {
    <#
    .SYNOPSIS
        A collection that the fake lists from what it stores: a GET whose path (no query, a trailing slash cut) matches the pattern, and that no stored resource, no listing that the fake already answers (the resources
        of a group, the children of a stored resource, a type of a group) and no canned read answers, lists as { value: [...] } the stored resources whose id is the path and one segment (an empty list when there are none,
        and not a 404), each as a read of it shows it. It is meant for the collections of an extension resource, which no stored resource has as its parent: <resource or scope>/providers/Microsoft.Authorization/roleAssignments.
        The listing has no filter: the provider filters by principal itself.
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][pscustomobject]$Arm,
        [Parameter(Mandatory)][string]$Pattern
    )

    $Arm.ListCollections.Add($Pattern)
}

function Test-FakeArmListCollection {
    <#
    .SYNOPSIS
        Whether a path is one of the collections that the arm lists (a pattern of ListCollections matches it, the letter case ignored). An arm that has no such list lists none.
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [Parameter(Mandatory)][pscustomobject]$Arm,
        [Parameter(Mandatory)][string]$Path
    )

    $list = $Arm.PSObject.Properties['ListCollections']
    if ($null -eq $list -or $null -eq $list.Value) { return $false }
    $options = [System.Text.RegularExpressions.RegexOptions]::IgnoreCase -bor [System.Text.RegularExpressions.RegexOptions]::CultureInvariant
    foreach ($pattern in $list.Value) {
        if ([regex]::IsMatch($Path, [string]$pattern, $options)) { return $true }
    }
    $false
}

function Test-FakeArmBodyPath {
    <#
    .SYNOPSIS
        Whether a text is a path into the body of a PUT: names of letters, digits and underscore (starting with a letter), each optionally followed by [] (it runs over the elements of the array that the member
        holds), joined by dots, at most eight.
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param([AllowNull()][string]$Path)

    [regex]::IsMatch($Path, '^[A-Za-z][A-Za-z0-9_]{0,63}(\[\])?(\.[A-Za-z][A-Za-z0-9_]{0,63}(\[\])?){0,7}\z', [System.Text.RegularExpressions.RegexOptions]::CultureInvariant)
}

function Add-FakeArmParentEntry {
    <#
    .SYNOPSIS
        An entry that a child adds to its parent: after a PUT of a resource whose id matches the pattern, the entry is appended to properties.<List> of every STORED resource that the path into the body names (a
        private endpoint adds an Approved connection to the account or the server that its properties.privateLinkServiceConnections[].properties.privateLinkServiceId names).

    .PARAMETER Parent
        The path into the body of the PUT (Test-FakeArmBodyPath): the ids that it finds there, as texts, are the parents.

    .PARAMETER Entry
        Any JSON value whose texts may hold the tokens of a default (id, name, group, subscription, scope, location: those of the child) and parent and parentName (the id of the stored parent and its last segment).
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][pscustomobject]$Arm,
        [Parameter(Mandatory)][string]$Pattern,
        [Parameter(Mandatory)][string]$Parent,
        [Parameter(Mandatory)][string]$List,
        [Parameter(Mandatory)][AllowNull()][object]$Entry
    )

    $Arm.ParentEntries.Add([pscustomobject]@{ Pattern = $Pattern; Parent = $Parent; List = $List; Entry = $Entry })
}

function Get-FakeArmIdToken {
    <#
    .SYNOPSIS
        The values of the tokens that a default, an entry or an echo may use for the resource of a PUT: id, name (the last segment), group and subscription (empty when the id has none), scope (the id up to its
        last /providers/, so the scope of a role assignment is the resource that it is for, and empty for an id that has no /providers/) and location (the location that the body of the PUT carried, else empty).
    #>
    [CmdletBinding()]
    [OutputType([hashtable])]
    param(
        [Parameter(Mandatory)][string]$Id,
        [AllowEmptyString()][string]$Location = ''
    )

    $trimmed = $Id.TrimEnd('/')
    $segments = $trimmed.Split('/')
    $subscription = ''
    $group = ''
    if ($segments.Count -ge 3 -and [string]::Equals($segments[1], 'subscriptions', [System.StringComparison]::OrdinalIgnoreCase)) { $subscription = $segments[2] }
    if ($segments.Count -ge 5 -and [string]::Equals($segments[3], 'resourceGroups', [System.StringComparison]::OrdinalIgnoreCase)) { $group = $segments[4] }
    $scope = ''
    $at = $trimmed.LastIndexOf('/providers/', [System.StringComparison]::OrdinalIgnoreCase)
    if ($at -gt 0) { $scope = $trimmed.Substring(0, $at) }
    @{ id = $trimmed; name = $segments[$segments.Count - 1]; group = $group; subscription = $subscription; scope = $scope; location = $Location }
}

function Expand-FakeArmServiceValue {
    <#
    .SYNOPSIS
        A copy of a JSON value in which the tokens of every text (at any depth, in tables and in lists) are replaced by their values; a token that is not in the table stays as it is. The keys of a table are
        copied as they are, except those of a table that JSON text was read into (it has no order of its own: they are copied in ordinal order, so a read shows the same members in every process). Numbers and
        booleans are copied by assignment, so no two resources share a table or a list that a default or an echo gave them.
    #>
    [CmdletBinding()]
    param(
        [AllowNull()][object]$Value,
        [Parameter(Mandatory)][hashtable]$Token
    )

    if ($null -eq $Value) { return $null }
    if ($Value -is [string]) {
        $block = {
            param($match)
            $name = $match.Groups[1].Value
            if ($Token.ContainsKey($name)) { [string]$Token[$name] } else { $match.Value }
        }.GetNewClosure()
        return [regex]::Replace($Value, '\{([A-Za-z][A-Za-z0-9]*)\}', [System.Text.RegularExpressions.MatchEvaluator]$block, [System.Text.RegularExpressions.RegexOptions]::CultureInvariant)
    }
    if ($Value -is [System.Collections.IDictionary]) {
        $table = [ordered]@{}
        $keys = [string[]]@($Value.Keys)
        if ($Value -isnot [System.Collections.Specialized.OrderedDictionary]) { [System.Array]::Sort($keys, [System.StringComparer]::Ordinal) }
        foreach ($key in $keys) { $table[$key] = Expand-FakeArmServiceValue -Value $Value[$key] -Token $Token }
        return $table
    }
    if ($Value -is [System.Collections.IEnumerable]) {
        $list = [System.Collections.Generic.List[object]]::new()
        foreach ($item in $Value) { $list.Add((Expand-FakeArmServiceValue -Value $item -Token $Token)) }
        return , $list.ToArray()
    }
    $Value
}

function Set-FakeArmMemberDefault {
    <#
    .SYNOPSIS
        Adds a member at a path of segments below a table unless the table already holds it: a member that is absent or null is set, a member with a value is left as it is. A table that lies on the way and is
        absent or null is made, and a member on the way that holds something that is not a table is left alone and nothing is added. Returns whether the member was set.
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [Parameter(Mandatory)][System.Collections.IDictionary]$Root,
        [Parameter(Mandatory)][string[]]$Path,
        [AllowNull()][object]$Value
    )

    $node = $Root
    for ($index = 0; $index -lt $Path.Count - 1; $index++) {
        $name = $Path[$index]
        $next = $null
        if ($node.Contains($name)) { $next = $node[$name] }
        if ($null -eq $next) {
            $next = [ordered]@{}
            $node[$name] = $next
        }
        elseif ($next -isnot [System.Collections.IDictionary]) { return $false }
        $node = $next
    }
    $last = $Path[$Path.Count - 1]
    if ($node.Contains($last) -and $null -ne $node[$last]) { return $false }
    $node[$last] = $Value
    $true
}

function Invoke-FakeArmServiceDefault {
    <#
    .SYNOPSIS
        Applies the defaults of the arm to the resource that a PUT has just stored: the entries whose pattern matches its id, in order, each member of an entry in order. A path that starts with properties goes
        into the properties of the resource and any other path (identity, sku, kind, zones) into its top-level members.
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][pscustomobject]$Arm,
        [Parameter(Mandatory)][pscustomobject]$Resource,
        [AllowEmptyString()][string]$Location = ''
    )

    $list = $Arm.PSObject.Properties['ServiceDefaults']
    if ($null -eq $list -or $null -eq $list.Value -or $list.Value.Count -eq 0) { return }
    $options = [System.Text.RegularExpressions.RegexOptions]::IgnoreCase -bor [System.Text.RegularExpressions.RegexOptions]::CultureInvariant
    $id = $Resource.Id.TrimEnd('/')
    $token = $null
    foreach ($entry in $list.Value) {
        if (-not [regex]::IsMatch($id, [string]$entry.Pattern, $options)) { continue }
        if ($null -eq $token) { $token = Get-FakeArmIdToken -Id $id -Location $Location }
        foreach ($item in $entry.Set) {
            $path = [string[]]@($item.Path)
            $value = Expand-FakeArmServiceValue -Value $item.Value -Token $token
            if ([string]::Equals($path[0], 'properties', [System.StringComparison]::Ordinal)) { $null = Set-FakeArmMemberDefault -Root $Resource.Properties -Path $path[1..($path.Count - 1)] -Value $value }
            else { $null = Set-FakeArmMemberDefault -Root $Resource.Top -Path $path -Value $value }
        }
    }
}

function Set-FakeArmIdentityPrincipal {
    <#
    .SYNOPSIS
        The principal that the service assigns to an identity that a PUT sent: identity.principalId when its type holds SystemAssigned, and principalId in every entry of identity.userAssignedIdentities (an entry
        that is null becomes an object that holds it). An identity that is no table, and a type that has no principal (None), get nothing.
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
    [CmdletBinding()]
    param(
        [AllowNull()][object]$Identity,
        [Parameter(Mandatory)][string]$PrincipalId
    )

    if ($Identity -isnot [System.Collections.IDictionary]) { return }
    $options = [System.Text.RegularExpressions.RegexOptions]::IgnoreCase -bor [System.Text.RegularExpressions.RegexOptions]::CultureInvariant
    $type = ''
    if ($Identity.Contains('type') -and $Identity['type'] -is [string]) { $type = $Identity['type'] }
    if ([regex]::IsMatch($type, 'SystemAssigned', $options)) { $Identity['principalId'] = $PrincipalId }
    if (-not $Identity.Contains('userAssignedIdentities') -or $Identity['userAssignedIdentities'] -isnot [System.Collections.IDictionary]) { return }
    $assigned = $Identity['userAssignedIdentities']
    foreach ($key in @($assigned.Keys)) {
        if ($assigned[$key] -is [System.Collections.IDictionary]) { $assigned[$key]['principalId'] = $PrincipalId }
        elseif ($null -eq $assigned[$key]) { $assigned[$key] = [ordered]@{ principalId = $PrincipalId } }
    }
}

function Invoke-FakeArmEcho {
    <#
    .SYNOPSIS
        Applies the echo of the arm to the resource that a PUT has just stored: for each entry whose pattern matches its id, in order, the members that it lists and that the body carried (not null) are copied to the
        top-level members of the resource (a member that an entry before it copied is not copied again), and its principal, when it gives one, is assigned to the identity.
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][pscustomobject]$Arm,
        [Parameter(Mandatory)][pscustomobject]$Resource,
        [Parameter(Mandatory)][System.Collections.IDictionary]$Body
    )

    $list = $Arm.PSObject.Properties['Echo']
    if ($null -eq $list -or $null -eq $list.Value -or $list.Value.Count -eq 0) { return }
    $options = [System.Text.RegularExpressions.RegexOptions]::IgnoreCase -bor [System.Text.RegularExpressions.RegexOptions]::CultureInvariant
    $id = $Resource.Id.TrimEnd('/')
    foreach ($entry in $list.Value) {
        if (-not [regex]::IsMatch($id, [string]$entry.Pattern, $options)) { continue }
        foreach ($name in $entry.Member) {
            if ($Resource.Top.Contains($name) -or -not $Body.Contains($name) -or $null -eq $Body[$name]) { continue }
            $Resource.Top[$name] = Expand-FakeArmServiceValue -Value $Body[$name] -Token @{}
        }
        if ($entry.PrincipalId.Length -gt 0 -and $Resource.Top.Contains('identity')) { Set-FakeArmIdentityPrincipal -Identity $Resource.Top['identity'] -PrincipalId $entry.PrincipalId }
    }
}

function Get-FakeArmBodyPathValue {
    <#
    .SYNOPSIS
        The texts that a path into the body of a PUT finds (Test-FakeArmBodyPath), in order: a segment with [] runs over the elements of the array that the member holds, and a member that is absent, null, no table
        where the path goes on, or not an array where [] stands, finds nothing. Only a text counts at the end of the path. A text that the body holds twice is found twice (the entry that it adds is added once).
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)][System.Collections.IDictionary]$Body,
        [Parameter(Mandatory)][string]$Path
    )

    $nodes = [System.Collections.Generic.List[object]]::new()
    $nodes.Add($Body)
    foreach ($segment in $Path.Split('.')) {
        $each = $segment.EndsWith('[]', [System.StringComparison]::Ordinal)
        $name = $(if ($each) { $segment.Substring(0, $segment.Length - 2) } else { $segment })
        $next = [System.Collections.Generic.List[object]]::new()
        foreach ($node in $nodes) {
            if ($node -isnot [System.Collections.IDictionary] -or -not $node.Contains($name)) { continue }
            $value = $node[$name]
            if (-not $each) { if ($null -ne $value) { $next.Add($value) }; continue }
            if ($value -is [System.Collections.IEnumerable] -and $value -isnot [string] -and $value -isnot [System.Collections.IDictionary]) { foreach ($item in $value) { $next.Add($item) } }
        }
        $nodes = $next
    }
    foreach ($node in $nodes) { if ($node -is [string]) { $node } }
}

function Add-FakeArmListEntry {
    <#
    .SYNOPSIS
        Appends an entry to properties.<List> of a stored resource: the list is made when the resource has none, a member that holds no list is left alone, an entry that has the same id as one in the list (an
        object whose id is a text) takes its place, and an entry that equals one in the list (the same JSON) is not added twice.
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][pscustomobject]$Resource,
        [Parameter(Mandatory)][string]$List,
        [Parameter(Mandatory)][AllowNull()][object]$Entry
    )

    $properties = $Resource.Properties
    $current = $null
    if ($properties.Contains($List)) { $current = $properties[$List] }
    if ($null -ne $current -and ($current -isnot [System.Collections.IEnumerable] -or $current -is [string] -or $current -is [System.Collections.IDictionary])) { return }
    $items = [System.Collections.Generic.List[object]]::new()
    if ($null -ne $current) { foreach ($item in $current) { $items.Add($item) } }
    $entryId = $null
    if ($Entry -is [System.Collections.IDictionary] -and $Entry.Contains('id') -and $Entry['id'] -is [string]) { $entryId = $Entry['id'] }
    $entryJson = ConvertTo-Json -InputObject $Entry -Depth 10 -Compress
    $placed = $false
    for ($index = 0; $index -lt $items.Count -and -not $placed; $index++) {
        $item = $items[$index]
        $sameId = $null -ne $entryId -and $item -is [System.Collections.IDictionary] -and $item.Contains('id') -and [string]::Equals([string]$item['id'], $entryId, [System.StringComparison]::OrdinalIgnoreCase)
        if ($sameId) { $items[$index] = $Entry; $placed = $true }
        elseif ((ConvertTo-Json -InputObject $item -Depth 10 -Compress) -ceq $entryJson) { $placed = $true }
    }
    if (-not $placed) { $items.Add($Entry) }
    $properties[$List] = $items.ToArray()
}

function Invoke-FakeArmParentEntry {
    <#
    .SYNOPSIS
        Applies the parent entries of the arm to the resource that a PUT has just stored: for each entry whose pattern matches its id, in order, every stored resource that the path into the body names gets the entry
        (the tokens of the entry expanded for this child and this parent). A parent that is not stored gets nothing.
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][pscustomobject]$Arm,
        [Parameter(Mandatory)][pscustomobject]$Resource,
        [Parameter(Mandatory)][System.Collections.IDictionary]$Body,
        [AllowEmptyString()][string]$Location = ''
    )

    $list = $Arm.PSObject.Properties['ParentEntries']
    if ($null -eq $list -or $null -eq $list.Value -or $list.Value.Count -eq 0) { return }
    $options = [System.Text.RegularExpressions.RegexOptions]::IgnoreCase -bor [System.Text.RegularExpressions.RegexOptions]::CultureInvariant
    $id = $Resource.Id.TrimEnd('/')
    foreach ($entry in $list.Value) {
        if (-not [regex]::IsMatch($id, [string]$entry.Pattern, $options)) { continue }
        foreach ($parentId in @(Get-FakeArmBodyPathValue -Body $Body -Path $entry.Parent)) {
            $parent = $null
            if (-not $Arm.Resources.TryGetValue($parentId.TrimEnd('/'), [ref]$parent)) { continue }
            $storedId = $parent.Id.TrimEnd('/')
            $token = Get-FakeArmIdToken -Id $id -Location $Location
            $token['parent'] = $storedId
            $token['parentName'] = $storedId.Substring($storedId.LastIndexOf('/') + 1)
            Add-FakeArmListEntry -Resource $parent -List $entry.List -Entry (Expand-FakeArmServiceValue -Value $entry.Entry -Token $token)
        }
    }
}

function Invoke-FakeArmPutService {
    <#
    .SYNOPSIS
        What the service adds to the resource that a PUT has just stored, in this order (the stamps of the arm were applied before): the echo of the members of the body, then the defaults, then the entries that the
        child adds to the parents that its body names. A fake that has none of the members changes nothing.
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][pscustomobject]$Arm,
        [Parameter(Mandatory)][pscustomobject]$Resource,
        [Parameter(Mandatory)][System.Collections.IDictionary]$Body
    )

    $location = ''
    if ($Body.Contains('location') -and $Body['location'] -is [string]) { $location = $Body['location'] }
    Invoke-FakeArmEcho -Arm $Arm -Resource $Resource -Body $Body
    Invoke-FakeArmServiceDefault -Arm $Arm -Resource $Resource -Location $location
    Invoke-FakeArmParentEntry -Arm $Arm -Resource $Resource -Body $Body -Location $location
}
