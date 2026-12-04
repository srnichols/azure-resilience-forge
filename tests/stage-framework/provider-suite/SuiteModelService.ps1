#Requires -Version 7.4

# The suite side of the service members of the generic restore-provider suite v2.4: the reader of provisioningStates, serviceDefaults, echo, parentEntries and listCollections, the optional
# members of `model` that say what the service adds to what a provider made. SuiteModel.ps1 dot-sources this file; it holds only functions. A fixture that is wrong is a problem of the fixture and never a
# throw, and a model that declares none of the members is read exactly as before (every list is empty).

Set-StrictMode -Version Latest

function Read-SuiteServiceEntryList {
    <#
    .SYNOPSIS
        The elements of one list member of the model, in order: {Present, Element}. A member that is no array is a problem, and so is one that holds more than fifty entries (a fixture that needs more is a
        world and not a rule).
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][System.Text.Json.JsonElement]$Model,
        [Parameter(Mandatory)][string]$Name,
        [Parameter(Mandatory)][AllowEmptyCollection()][System.Collections.Generic.List[string]]$Problem
    )

    $element = Get-SuiteJsonMember -Element $Model -Name $Name
    if ($null -eq $element) { return [pscustomobject]@{ Present = $false; Element = @() } }
    if ($element.ValueKind -ne [System.Text.Json.JsonValueKind]::Array) { $Problem.Add("model.$Name is not an array"); return [pscustomobject]@{ Present = $true; Element = @() } }
    $list = [System.Collections.Generic.List[System.Text.Json.JsonElement]]::new()
    foreach ($entry in $element.EnumerateArray()) { $list.Add($entry) }
    if ($list.Count -gt 50) { $Problem.Add("model.$Name holds more than 50 entries"); return [pscustomobject]@{ Present = $true; Element = @() } }
    [pscustomobject]@{ Present = $true; Element = $list.ToArray() }
}

function Test-SuiteServiceEntryMember {
    <#
    .SYNOPSIS
        Whether an entry is an object whose members are all among the known ones; a problem is added for an entry that is no object and for each member that is unknown.
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [Parameter(Mandatory)][System.Text.Json.JsonElement]$Element,
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)][string[]]$Known,
        [Parameter(Mandatory)][AllowEmptyCollection()][System.Collections.Generic.List[string]]$Problem
    )

    if ($Element.ValueKind -ne [System.Text.Json.JsonValueKind]::Object) { $Problem.Add("$Path is not an object"); return $false }
    foreach ($member in $Element.EnumerateObject()) {
        if ($Known -cnotcontains $member.Name) { $Problem.Add("$Path has the member $($member.Name), which is none of: $($Known -join ', ')") }
    }
    $true
}

function Get-SuiteServiceText {
    <#
    .SYNOPSIS
        The text of a member of an entry, or $null when the member is absent or is no text.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][System.Text.Json.JsonElement]$Element,
        [Parameter(Mandatory)][string]$Name
    )

    $member = Get-SuiteJsonMember -Element $Element -Name $Name
    if ($null -ne $member -and $member.ValueKind -eq [System.Text.Json.JsonValueKind]::String) { return $member.GetString() }
    $null
}

function Read-SuiteProvisioningState {
    <#
    .SYNOPSIS
        model.provisioningStates: the stamps of one kind of resource, as {Pattern, Member, Value} in order. An entry is { pattern, member?, value }: pattern a regular expression over the id of a resource,
        member a member of properties (provisioningState when the entry names none) and value a state name (letters, digits, dash and underscore, starting with a letter). An entry with a problem is left out.
    #>
    [CmdletBinding()]
    [OutputType([object[]])]
    param(
        [Parameter(Mandatory)][System.Text.Json.JsonElement]$Model,
        [Parameter(Mandatory)][AllowEmptyCollection()][System.Collections.Generic.List[string]]$Problem
    )

    $read = Read-SuiteServiceEntryList -Model $Model -Name 'provisioningStates' -Problem $Problem
    $stamps = [System.Collections.Generic.List[object]]::new()
    $invariant = [System.Text.RegularExpressions.RegexOptions]::CultureInvariant
    $position = 0
    foreach ($entry in $read.Element) {
        $path = "model.provisioningStates[$position]"
        $position++
        $before = $Problem.Count
        if (-not (Test-SuiteServiceEntryMember -Element $entry -Path $path -Known @('pattern', 'member', 'value') -Problem $Problem)) { continue }
        $pattern = Get-SuiteServiceText -Element $entry -Name 'pattern'
        if (-not (Test-SuiteRegexText -Text $pattern)) { $Problem.Add("$path.pattern is missing or is not a regular expression") }
        $value = Get-SuiteServiceText -Element $entry -Name 'value'
        if ($null -eq $value -or -not [regex]::IsMatch($value, '^[A-Za-z][A-Za-z0-9_-]{0,63}\z', $invariant)) { $Problem.Add("$path.value is not a state name (letters, digits, dash and underscore, starting with a letter): it is the value that the service stamps") }
        $member = 'provisioningState'
        if ($null -ne (Get-SuiteJsonMember -Element $entry -Name 'member')) {
            $memberText = Get-SuiteServiceText -Element $entry -Name 'member'
            if ($null -eq $memberText -or -not [regex]::IsMatch($memberText, '^[A-Za-z][A-Za-z0-9]{0,63}\z', $invariant)) { $Problem.Add("$path.member is not the name of a member of properties") }
            else { $member = $memberText }
        }
        if ($Problem.Count -eq $before) { $stamps.Add([pscustomobject]@{ Pattern = $pattern; Member = $member; Value = $value }) }
    }
    , $stamps.ToArray()
}

function Get-SuiteServiceTokenProblem {
    <#
    .SYNOPSIS
        What is wrong with the tokens of the texts of a JSON value (at any depth): a token in braces that is not among the allowed ones, and a time token ({{now}}, which the fake expands only in what it answers
        and never in a stored value). The path is the name that the problem carries.
    #>
    [CmdletBinding()]
    [OutputType([string[]])]
    param(
        [AllowNull()][object]$Value,
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)][string[]]$Allowed
    )

    $problems = [System.Collections.Generic.List[string]]::new()
    if ($Value -is [string]) {
        if ($Value.Contains('{{')) { $problems.Add("$Path holds a time token, which is not expanded in a value that the service stores: write the text another way") }
        foreach ($match in [regex]::Matches($Value, '(?<!\{)\{([A-Za-z][A-Za-z0-9]*)\}(?!\})', [System.Text.RegularExpressions.RegexOptions]::CultureInvariant)) {
            if ($Allowed -cnotcontains $match.Groups[1].Value) { $problems.Add("$Path uses the token {$($match.Groups[1].Value)}, which is none of: $($Allowed -join ', ')") }
        }
    }
    elseif ($Value -is [System.Collections.IDictionary]) { foreach ($key in @($Value.Keys)) { foreach ($text in @(Get-SuiteServiceTokenProblem -Value $Value[$key] -Path $Path -Allowed $Allowed)) { $problems.Add($text) } } }
    elseif ($Value -is [System.Collections.IEnumerable]) { foreach ($item in $Value) { foreach ($text in @(Get-SuiteServiceTokenProblem -Value $item -Path $Path -Allowed $Allowed)) { $problems.Add($text) } } }
    $problems.ToArray()
}

function Read-SuiteServiceDefault {
    <#
    .SYNOPSIS
        model.serviceDefaults: the members that the service adds where a PUT did not send them, as {Pattern, Set} in order, Set being {Path, Value} in the order of the keys. An entry is { pattern, set } and set is an
        object whose keys are dotted paths (names of letters, digits and underscore, at most eight, joined by dots) that start with properties (and then name a member below it) or with a top-level member of the
        envelope (identity, sku, kind, zones) and whose values are any JSON; the texts of a value may hold the tokens id, name, group, subscription, scope and location in braces. An entry with a problem is left out.
    #>
    [CmdletBinding()]
    [OutputType([object[]])]
    param(
        [Parameter(Mandatory)][System.Text.Json.JsonElement]$Model,
        [Parameter(Mandatory)][AllowEmptyCollection()][System.Collections.Generic.List[string]]$Problem
    )

    $read = Read-SuiteServiceEntryList -Model $Model -Name 'serviceDefaults' -Problem $Problem
    $entries = [System.Collections.Generic.List[object]]::new()
    $invariant = [System.Text.RegularExpressions.RegexOptions]::CultureInvariant
    $firstSegment = @('properties', 'identity', 'sku', 'kind', 'zones')
    $token = @('id', 'name', 'group', 'subscription', 'scope', 'location')
    $position = 0
    foreach ($entry in $read.Element) {
        $path = "model.serviceDefaults[$position]"
        $position++
        $before = $Problem.Count
        if (-not (Test-SuiteServiceEntryMember -Element $entry -Path $path -Known @('pattern', 'set') -Problem $Problem)) { continue }
        $pattern = Get-SuiteServiceText -Element $entry -Name 'pattern'
        if (-not (Test-SuiteRegexText -Text $pattern)) { $Problem.Add("$path.pattern is missing or is not a regular expression") }
        $members = [System.Collections.Generic.List[object]]::new()
        $setElement = Get-SuiteJsonMember -Element $entry -Name 'set'
        if ($null -eq $setElement) { $Problem.Add("$path.set is missing: it holds the members that the service adds") }
        elseif ($setElement.ValueKind -ne [System.Text.Json.JsonValueKind]::Object) { $Problem.Add("$path.set is not an object whose keys are dotted paths") }
        else {
            $keys = @($setElement.EnumerateObject())
            if ($keys.Count -eq 0) { $Problem.Add("$path.set is empty") }
            elseif ($keys.Count -gt 50) { $Problem.Add("$path.set holds more than 50 members") }
            else {
                foreach ($property in $keys) {
                    $keyPath = "$path.set.$($property.Name)"
                    $segment = [string[]]@($property.Name.Split('.'))
                    $valid = $segment.Count -le 8
                    foreach ($name in $segment) { if (-not [regex]::IsMatch($name, '^[A-Za-z][A-Za-z0-9_]{0,63}\z', $invariant)) { $valid = $false } }
                    if (-not $valid) { $Problem.Add("$keyPath is not a dotted path (names of letters, digits and underscore, at most eight, joined by dots)"); continue }
                    if ($firstSegment -cnotcontains $segment[0]) { $Problem.Add("$keyPath starts with $($segment[0]), which is none of: $($firstSegment -join ', ')"); continue }
                    if ($segment[0] -ceq 'properties' -and $segment.Count -eq 1) { $Problem.Add("$keyPath needs a member below properties: the properties as a whole are what the PUT sent"); continue }
                    $value = ConvertFrom-FakeArmJsonElement -Element $property.Value
                    foreach ($text in @(Get-SuiteServiceTokenProblem -Value $value -Path $keyPath -Allowed $token)) { $Problem.Add($text) }
                    $members.Add([pscustomobject]@{ Path = $segment; Value = $value })
                }
            }
        }
        if ($Problem.Count -eq $before) { $entries.Add([pscustomobject]@{ Pattern = $pattern; Set = $members.ToArray() }) }
    }
    , $entries.ToArray()
}

function Read-SuiteEcho {
    <#
    .SYNOPSIS
        model.echo: the top-level members of a PUT that a read shows, as {Pattern, Member, PrincipalId} in order (Member the names in order, PrincipalId $null for none). An entry is { pattern, members, principalId? }:
        pattern a regular expression over the id of a resource, members a non-empty list of names among identity, sku, kind and zones (none twice) and principalId a GUID, which the service assigns to the identity and
        so needs identity among the members. An entry with a problem is left out.
    #>
    [CmdletBinding()]
    [OutputType([object[]])]
    param(
        [Parameter(Mandatory)][System.Text.Json.JsonElement]$Model,
        [Parameter(Mandatory)][AllowEmptyCollection()][System.Collections.Generic.List[string]]$Problem
    )

    $read = Read-SuiteServiceEntryList -Model $Model -Name 'echo' -Problem $Problem
    $entries = [System.Collections.Generic.List[object]]::new()
    $known = @('identity', 'sku', 'kind', 'zones')
    $position = 0
    foreach ($entry in $read.Element) {
        $path = "model.echo[$position]"
        $position++
        $before = $Problem.Count
        if (-not (Test-SuiteServiceEntryMember -Element $entry -Path $path -Known @('pattern', 'members', 'principalId') -Problem $Problem)) { continue }
        $pattern = Get-SuiteServiceText -Element $entry -Name 'pattern'
        if (-not (Test-SuiteRegexText -Text $pattern)) { $Problem.Add("$path.pattern is missing or is not a regular expression") }
        $members = [System.Collections.Generic.List[string]]::new()
        $membersElement = Get-SuiteJsonMember -Element $entry -Name 'members'
        if ($null -eq $membersElement) { $Problem.Add("$path.members is missing: it lists the members of the PUT that a read shows") }
        elseif ($membersElement.ValueKind -ne [System.Text.Json.JsonValueKind]::Array) { $Problem.Add("$path.members is not an array of member names") }
        else {
            $index = 0
            foreach ($item in $membersElement.EnumerateArray()) {
                $name = $null
                if ($item.ValueKind -eq [System.Text.Json.JsonValueKind]::String) { $name = $item.GetString() }
                if ($null -eq $name -or $known -cnotcontains $name) { $Problem.Add("$path.members[$index] is not one of: $($known -join ', ')") }
                elseif ($members.Contains($name)) { $Problem.Add("$path.members lists $name twice") }
                else { $members.Add($name) }
                $index++
            }
            if ($index -eq 0) { $Problem.Add("$path.members is empty") }
        }
        $principal = $null
        if ($null -ne (Get-SuiteJsonMember -Element $entry -Name 'principalId')) {
            $text = Get-SuiteServiceText -Element $entry -Name 'principalId'
            if ($null -eq $text -or -not [regex]::IsMatch($text, '^[0-9a-fA-F]{8}(-[0-9a-fA-F]{4}){3}-[0-9a-fA-F]{12}\z', [System.Text.RegularExpressions.RegexOptions]::CultureInvariant)) { $Problem.Add("$path.principalId is not a GUID") }
            elseif ($members -cnotcontains 'identity') { $Problem.Add("$path.principalId needs identity among the members: the service assigns it to the identity that the PUT sent") }
            else { $principal = $text }
        }
        if ($Problem.Count -eq $before) { $entries.Add([pscustomobject]@{ Pattern = $pattern; Member = $members.ToArray(); PrincipalId = $principal }) }
    }
    , $entries.ToArray()
}

function Read-SuiteParentEntry {
    <#
    .SYNOPSIS
        model.parentEntries: the entry that a child adds to the parent that its body names, as {Pattern, Parent, List, Entry} in order. An entry is { pattern, parent, list, entry }: pattern a regular expression over the
        id of the child, parent a path into the body of its PUT (names of letters, digits and underscore, each optionally followed by [], joined by dots, at most eight) that finds the ids of the parents, list the name
        of a member of the properties of a parent, and entry any JSON that is not null, the texts of which may hold the tokens id, name, group, subscription, scope and location (those of the child) and parent and
        parentName (the stored id of the parent and its last segment). An entry with a problem is left out.
    #>
    [CmdletBinding()]
    [OutputType([object[]])]
    param(
        [Parameter(Mandatory)][System.Text.Json.JsonElement]$Model,
        [Parameter(Mandatory)][AllowEmptyCollection()][System.Collections.Generic.List[string]]$Problem
    )

    $read = Read-SuiteServiceEntryList -Model $Model -Name 'parentEntries' -Problem $Problem
    $entries = [System.Collections.Generic.List[object]]::new()
    $token = @('id', 'name', 'group', 'subscription', 'scope', 'location', 'parent', 'parentName')
    $position = 0
    foreach ($entry in $read.Element) {
        $path = "model.parentEntries[$position]"
        $position++
        $before = $Problem.Count
        if (-not (Test-SuiteServiceEntryMember -Element $entry -Path $path -Known @('pattern', 'parent', 'list', 'entry') -Problem $Problem)) { continue }
        $pattern = Get-SuiteServiceText -Element $entry -Name 'pattern'
        if (-not (Test-SuiteRegexText -Text $pattern)) { $Problem.Add("$path.pattern is missing or is not a regular expression") }
        $parent = Get-SuiteServiceText -Element $entry -Name 'parent'
        if (-not (Test-FakeArmBodyPath -Path $parent)) { $Problem.Add("$path.parent is missing or is not a path in the body of the PUT (names of letters, digits and underscore, each optionally followed by [], joined by dots, at most eight)") }
        $list = Get-SuiteServiceText -Element $entry -Name 'list'
        if ($null -eq $list -or -not [regex]::IsMatch($list, '^[A-Za-z][A-Za-z0-9]{0,63}\z', [System.Text.RegularExpressions.RegexOptions]::CultureInvariant)) { $Problem.Add("$path.list is missing or is not the name of a member of the properties of the parent") }
        $value = $null
        $entryElement = Get-SuiteJsonMember -Element $entry -Name 'entry'
        if ($null -eq $entryElement -or $entryElement.ValueKind -eq [System.Text.Json.JsonValueKind]::Null) { $Problem.Add("$path.entry is missing or null: it is the entry that the service adds to the list of the parent") }
        else {
            $value = ConvertFrom-FakeArmJsonElement -Element $entryElement
            foreach ($text in @(Get-SuiteServiceTokenProblem -Value $value -Path "$path.entry" -Allowed $token)) { $Problem.Add($text) }
        }
        if ($Problem.Count -eq $before) { $entries.Add([pscustomobject]@{ Pattern = $pattern; Parent = $parent; List = $list; Entry = $value }) }
    }
    , $entries.ToArray()
}

function Read-SuiteListCollection {
    <#
    .SYNOPSIS
        model.listCollections: the collections that the fake lists from the stored children, as the patterns in order (regular expressions over the path of a GET, the query cut). An element that is no regular expression
        is a problem and is left out.
    #>
    [CmdletBinding()]
    [OutputType([string[]])]
    param(
        [Parameter(Mandatory)][System.Text.Json.JsonElement]$Model,
        [Parameter(Mandatory)][AllowEmptyCollection()][System.Collections.Generic.List[string]]$Problem
    )

    $read = Read-SuiteServiceEntryList -Model $Model -Name 'listCollections' -Problem $Problem
    $patterns = [System.Collections.Generic.List[string]]::new()
    $position = 0
    foreach ($element in $read.Element) {
        $text = $null
        if ($element.ValueKind -eq [System.Text.Json.JsonValueKind]::String) { $text = $element.GetString() }
        if (Test-SuiteRegexText -Text $text) { $patterns.Add($text) }
        else { $Problem.Add("model.listCollections[$position] is not a regular expression") }
        $position++
    }
    , $patterns.ToArray()
}

function Read-SuiteServiceModel {
    <#
    .SYNOPSIS
        The service members of a model: {ProvisioningStates, ServiceDefaults, Echo, ParentEntries, ListCollections}, each an array that is empty when the model does not declare the member, and the problems of what it declares (added to -Problem).
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][System.Text.Json.JsonElement]$Model,
        [Parameter(Mandatory)][AllowEmptyCollection()][System.Collections.Generic.List[string]]$Problem
    )

    # No @() around a call: the array that a reader returns with a leading comma is one object, and @() would wrap it once more.
    $states = Read-SuiteProvisioningState -Model $Model -Problem $Problem
    $defaults = Read-SuiteServiceDefault -Model $Model -Problem $Problem
    $echo = Read-SuiteEcho -Model $Model -Problem $Problem
    $parents = Read-SuiteParentEntry -Model $Model -Problem $Problem
    $collections = Read-SuiteListCollection -Model $Model -Problem $Problem
    [pscustomobject]@{ ProvisioningStates = $states; ServiceDefaults = $defaults; Echo = $echo; ParentEntries = $parents; ListCollections = $collections }
}
