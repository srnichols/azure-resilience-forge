#Requires -Version 7.4

# An ordered, case-sensitive JSON reader for the tests of the twin-fidelity group. ConvertFrom-JsonElementOrdered and ConvertFrom-SpikeManifestText read a text as
# ordered dictionaries, arrays, strings, integers, doubles, booleans and null (no date is made, no key changes its place, a key that appears twice throws), and
# Get-JsonMemberEntry lists the members of a dictionary or of an object. _topology.ps1 calls them. Dot-sourced by _common.ps1; it defines functions only and runs nothing.

function ConvertFrom-JsonElementOrdered {
    <#
    .SYNOPSIS
        One JSON element as ordered dictionaries, arrays, strings, integers, doubles, booleans and null: no date is made, no key changes its place.

    .DESCRIPTION
        A list is returned with a leading comma so that an empty list and a list of one item stay lists; a caller that stores the result in a dictionary
        or adds it to a list gets the list itself and must not wrap the call in @(). A member that appears twice throws.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][System.Text.Json.JsonElement]$Element)

    switch ($Element.ValueKind) {
        'Object' {
            # Ordinal keys: [ordered]@{} ignores letter case, and a manifest or a fixture may hold two keys that differ only in case.
            $dictionary = [System.Collections.Specialized.OrderedDictionary]::new([System.StringComparer]::Ordinal)
            foreach ($member in $Element.EnumerateObject()) {
                if ($dictionary.Contains($member.Name)) { throw [System.FormatException]::new('A member appears twice in the JSON text.') }
                $dictionary[$member.Name] = ConvertFrom-JsonElementOrdered -Element $member.Value
            }
            return $dictionary
        }
        'Array' {
            $items = [System.Collections.Generic.List[object]]::new()
            foreach ($item in $Element.EnumerateArray()) { $items.Add((ConvertFrom-JsonElementOrdered -Element $item)) }
            return , $items.ToArray()
        }
        'String' { return $Element.GetString() }
        'True' { return $true }
        'False' { return $false }
        'Null' { return $null }
        default {
            $whole = [long]0
            if ($Element.TryGetInt64([ref]$whole)) { return $(if ($whole -ge [int]::MinValue -and $whole -le [int]::MaxValue) { [int]$whole } else { $whole }) }
            return $Element.GetDouble()
        }
    }
}

function ConvertFrom-SpikeManifestText {
    <#
    .SYNOPSIS
        The text of a JSON manifest as ordered dictionaries. ConvertFrom-Json would make a date of a text that looks like one and loses nothing else, but it
        has no ordered form on every version; this reader keeps the key order, keeps every date as the text it was, and refuses a key that appears twice.

    .OUTPUTS
        An ordered dictionary for an object, an array for a list (a leading comma keeps one-item and empty lists whole); throws FormatException for text that is not JSON.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][AllowEmptyString()][string]$Text)

    $document = $null
    try { $document = [System.Text.Json.JsonDocument]::Parse($Text) }
    catch [System.Text.Json.JsonException] { throw [System.FormatException]::new('The text is not JSON.') }
    try {
        $value = ConvertFrom-JsonElementOrdered -Element $document.RootElement
        return , $value
    }
    finally { $document.Dispose() }
}

function Get-JsonMemberEntry {
    <#
    .SYNOPSIS
        The members of a dictionary or of an object as name and value records; none for any other value.
    #>
    [CmdletBinding()]
    param([AllowNull()][object]$Value)

    if ($Value -is [System.Collections.IDictionary]) {
        foreach ($entry in $Value.GetEnumerator()) { [pscustomobject]@{ Name = [string]$entry.Key; Value = $entry.Value } }
    }
    elseif ($Value -is [System.Management.Automation.PSCustomObject]) {
        foreach ($property in $Value.PSObject.Properties) { [pscustomobject]@{ Name = [string]$property.Name; Value = $property.Value } }
    }
}
