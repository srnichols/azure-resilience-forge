#Requires -Version 7.4

# JSON helpers of the manifest-extension tests and gate. Dot-source this file; it defines functions
# only and changes nothing: no variable, no environment, no file. JsonNode keeps a string exactly as written, where ConvertFrom-Json would
# turn an ISO 8601 text into a DateTime and lose its zone, so every comparison of two fixtures goes through it.
#
#   Read-JsonNode            JSON text to a JsonNode (the node travels inside a one-element array, see the comment at the function)
#   ConvertTo-CanonicalJson  a node as text with the keys in ordinal order, so that two equal documents give equal text
#   Get-JsonDifference       the JSON pointers at which two nodes differ
#   Edit-JsonText            sets or drops members of a JSON text at JSON pointers
#   ConvertTo-JsonString     a string as a JSON string literal

function Read-JsonNode {
    <#
    .SYNOPSIS
        Parses JSON text to a JsonNode. A JsonObject and a JsonArray are enumerable, so the node is returned inside a one-element array:
        a caller reads it with $node = Read-JsonNode -Text $text, which unwraps it once.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Text)

    , [System.Text.Json.Nodes.JsonNode]::Parse($Text)
}

function ConvertTo-CanonicalJson {
    <#
    .SYNOPSIS
        A node as compact text with the members of every object in ordinal order.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([AllowNull()]$Node)

    if ($null -eq $Node) { return 'null' }
    if ($Node -is [System.Text.Json.Nodes.JsonObject]) {
        $nameList = [System.Collections.Generic.List[string]]::new()
        foreach ($pair in $Node) { $nameList.Add([string]$pair.Key) }
        $nameArray = $nameList.ToArray()
        [Array]::Sort($nameArray, [System.StringComparer]::Ordinal)
        $parts = foreach ($name in $nameArray) { (ConvertTo-Json -InputObject $name -Compress) + ':' + (ConvertTo-CanonicalJson -Node $Node[$name]) }
        return '{' + (@($parts) -join ',') + '}'
    }
    if ($Node -is [System.Text.Json.Nodes.JsonArray]) {
        $items = foreach ($item in $Node) { ConvertTo-CanonicalJson -Node $item }
        return '[' + (@($items) -join ',') + ']'
    }
    $Node.ToJsonString()
}

function Get-JsonDifference {
    <#
    .SYNOPSIS
        The JSON pointers at which two nodes differ: a member that only one has, an array element that only one has, and the first node
        at which the kinds or the values differ.
    #>
    [CmdletBinding()]
    [OutputType([string[]])]
    param(
        [AllowNull()]$Left,
        [AllowNull()]$Right,
        [string]$Pointer = ''
    )

    $found = [System.Collections.Generic.List[string]]::new()
    if ($Left -is [System.Text.Json.Nodes.JsonObject] -and $Right -is [System.Text.Json.Nodes.JsonObject]) {
        $names = [System.Collections.Generic.SortedSet[string]]::new([System.StringComparer]::Ordinal)
        foreach ($pair in $Left) { [void]$names.Add([string]$pair.Key) }
        foreach ($pair in $Right) { [void]$names.Add([string]$pair.Key) }
        foreach ($name in $names) {
            $childPointer = $Pointer + '/' + $name.Replace('~', '~0').Replace('/', '~1')
            if ($Left.ContainsKey($name) -and $Right.ContainsKey($name)) {
                foreach ($difference in @(Get-JsonDifference -Left $Left[$name] -Right $Right[$name] -Pointer $childPointer)) { $found.Add($difference) }
            }
            else { $found.Add($childPointer) }
        }
        return $found.ToArray()
    }
    if ($Left -is [System.Text.Json.Nodes.JsonArray] -and $Right -is [System.Text.Json.Nodes.JsonArray]) {
        $longest = [Math]::Max($Left.Count, $Right.Count)
        for ($index = 0; $index -lt $longest; $index++) {
            $childPointer = '{0}/{1}' -f $Pointer, $index
            if ($index -ge $Left.Count -or $index -ge $Right.Count) { $found.Add($childPointer); continue }
            foreach ($difference in @(Get-JsonDifference -Left $Left[$index] -Right $Right[$index] -Pointer $childPointer)) { $found.Add($difference) }
        }
        return $found.ToArray()
    }
    if (-not [string]::Equals((ConvertTo-CanonicalJson -Node $Left), (ConvertTo-CanonicalJson -Node $Right), [System.StringComparison]::Ordinal)) { $found.Add($Pointer) }
    $found.ToArray()
}

function Edit-JsonText {
    <#
    .SYNOPSIS
        Sets or drops members of a JSON text at JSON pointers: @{ Pointer = '/spec/restore'; ValueJson = '{}' } sets, and
        @{ Pointer = '/spec/restore'; Drop = $true } drops. The edits apply in order, and the text comes back compact.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)][string]$Json,
        [Parameter(Mandatory)][hashtable[]]$Operation
    )

    $root = [System.Text.Json.Nodes.JsonNode]::Parse($Json)
    foreach ($step in $Operation) {
        $segments = @($step.Pointer.Substring(1).Split('/') | ForEach-Object { $_.Replace('~1', '/').Replace('~0', '~') })
        $parent = $root
        for ($index = 0; $index -lt ($segments.Count - 1); $index++) {
            # An if used as a value would hand the members of a JsonObject to the pipeline, so each branch assigns.
            if ($parent -is [System.Text.Json.Nodes.JsonArray]) { $parent = $parent[[int]$segments[$index]] }
            else { $parent = $parent[$segments[$index]] }
        }
        $last = $segments[$segments.Count - 1]
        $drop = $step.ContainsKey('Drop') -and $step.Drop
        if ($parent -is [System.Text.Json.Nodes.JsonArray]) {
            if ($drop) { $parent.RemoveAt([int]$last) }
            else { $parent[[int]$last] = [System.Text.Json.Nodes.JsonNode]::Parse($step.ValueJson) }
        }
        else {
            if ($drop) { [void]$parent.Remove($last) }
            else { $parent[$last] = [System.Text.Json.Nodes.JsonNode]::Parse($step.ValueJson) }
        }
    }
    $root.ToJsonString()
}

function ConvertTo-JsonString {
    <#
    .SYNOPSIS
        A string as a JSON string literal, quotes and escapes included.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][AllowEmptyString()][string]$Value)

    ConvertTo-Json -InputObject $Value -Compress
}
