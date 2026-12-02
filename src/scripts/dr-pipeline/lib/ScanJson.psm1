#Requires -Version 7.4

# ConvertTo-ScanJson: ConvertTo-Json for the Scan station, with the digits of a [System.Numerics.BigInteger] kept on every PowerShell that
# the scripts support (floor 7.4).
#
# Why it exists. PowerShell 7.4 writes a BigInteger with ConvertTo-Json as an object of its properties
# ({"IsPowerOfTwo":true,...,"Sign":1}) and the digits are lost; 7.6 writes the number. ConvertFrom-Json makes a BigInteger of
# every integer above [long]::MaxValue, so a module result can carry one, and on 7.4 the schema check and the files of the Scan station
# held an object where an integer belongs. A [decimal] is no way out: ConvertTo-Json writes 7 as 7.0 and a decimal holds at most 7.9e28.
#
# How it works. A value that holds no BigInteger goes to ConvertTo-Json as it is. A value that holds one is copied along the path to each
# BigInteger (what holds none is not copied), each BigInteger is replaced in the copy by a marker string, bigint_<token>_<digits>, and the
# marker with its quotes is replaced by the digits in the text. The token is new for each call. When the value holds that token, the
# text is made again with a new one, three times at most.
#
# What it looks into. A dictionary, an enumerable and a custom object, down to the levels that -Depth opens. An object of any other type
# is left to ConvertTo-Json, which is what the callers of this module had before.

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$script:MaxAttempts = 3

function New-ScanJsonToken {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
    [CmdletBinding()]
    [OutputType([string])]
    param()

    [guid]::NewGuid().ToString('N')
}

function Test-ScanJsonBigInteger {
    # True when ConvertTo-Json -Depth $Depth writes a BigInteger of $Value. It opens the containers down to level $Depth (the value is level
    # 0) and writes the scalars in them, so a BigInteger counts down to level $Depth + 1; a container deeper than that is written as its type
    # name. The walk runs for every result that is written, so it is flat, inline and copies nothing; it reads a dictionary, an enumerable and
    # a custom object the way Copy-ScanJsonValue does.
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [Parameter(Mandatory)][AllowNull()][object]$Value,
        [Parameter(Mandatory)][int]$Depth
    )

    $level = 0
    $current = [System.Collections.Generic.List[object]]::new()
    $current.Add($Value)
    while ($current.Count -gt 0) {
        $next = [System.Collections.Generic.List[object]]::new()
        foreach ($item in $current) {
            if ($null -eq $item -or $item -is [string]) { continue }
            if ($item -is [ValueType]) {
                if ($item -is [System.Numerics.BigInteger]) { return $true }
                continue
            }
            if ($level -gt $Depth) { continue }
            if ($item -is [System.Collections.IDictionary]) {
                foreach ($pair in $item.GetEnumerator()) { $next.Add($pair.Value) }
            }
            elseif ($item -is [System.Collections.IEnumerable]) {
                foreach ($child in $item) { $next.Add($child) }
            }
            elseif ($item.PSObject.BaseObject -is [System.Management.Automation.PSCustomObject]) {
                foreach ($property in $item.PSObject.Properties) { $next.Add($property.Value) }
            }
        }
        $current = $next
        $level++
    }
    $false
}

function Copy-ScanJsonValue {
    # A copy of $Value in which each BigInteger is its marker string; what holds no BigInteger is returned as it is, not copied. A dictionary
    # becomes an ordered dictionary with case-sensitive keys in the same order, an enumerable an array and a custom object a custom object,
    # so that ConvertTo-Json opens each of them at the level where it opened the original. A simple function on purpose: it is called once
    # for each container of a value that holds a BigInteger.
    param(
        [AllowNull()][object]$Value,
        [int]$Level,
        [int]$Depth,
        [hashtable]$Marker
    )

    if ($Value -is [System.Numerics.BigInteger]) {
        $Marker.Replaced++
        return $Marker.Prefix + ([System.Numerics.BigInteger]$Value).ToString('D', [System.Globalization.CultureInfo]::InvariantCulture)
    }
    if ($null -eq $Value -or $Value -is [string] -or $Value -is [ValueType] -or $Level -gt $Depth) { return , $Value }

    $replacedBefore = $Marker.Replaced
    $next = $Level + 1
    if ($Value -is [System.Collections.IDictionary]) {
        $copy = [System.Collections.Specialized.OrderedDictionary]::new([System.StringComparer]::Ordinal)
        foreach ($pair in $Value.GetEnumerator()) {
            $copy.Add($pair.Key, (Copy-ScanJsonValue -Value $pair.Value -Level $next -Depth $Depth -Marker $Marker))
        }
    }
    elseif ($Value -is [System.Collections.IEnumerable]) {
        $items = [System.Collections.Generic.List[object]]::new()
        foreach ($child in $Value) {
            $items.Add((Copy-ScanJsonValue -Value $child -Level $next -Depth $Depth -Marker $Marker))
        }
        $copy = $items.ToArray()
    }
    elseif ($Value.PSObject.BaseObject -is [System.Management.Automation.PSCustomObject]) {
        $members = [System.Collections.Specialized.OrderedDictionary]::new([System.StringComparer]::Ordinal)
        foreach ($property in $Value.PSObject.Properties) {
            $members.Add($property.Name, (Copy-ScanJsonValue -Value $property.Value -Level $next -Depth $Depth -Marker $Marker))
        }
        $copy = [pscustomobject]$members
    }
    else { return , $Value }

    if ($Marker.Replaced -eq $replacedBefore) { return , $Value }
    , $copy
}

function ConvertTo-ScanJson {
    <#
    .SYNOPSIS
        ConvertTo-Json for the Scan station: writes the digits of a [System.Numerics.BigInteger] on PowerShell 7.4 as 7.6 does.

    .DESCRIPTION
        PowerShell 7.4 writes a BigInteger as an object of its properties, and 7.6 writes the number. This function writes the
        number on both: the digits of the value, with a hyphen for a negative number and every digit of a number of any size, whatever the
        culture of the thread.

        A value that holds no BigInteger is written by ConvertTo-Json as it is, and the text is the text of ConvertTo-Json. So is everything
        else in a value that holds one: an object of a type other than a dictionary, an enumerable and a custom object is left to
        ConvertTo-Json, and a container that -Depth does not open is written as ConvertTo-Json writes it.

        The value that is passed in is not changed.

        A BigInteger goes through ConvertTo-Json as a marker string, bigint_TOKEN_DIGITS, in a copy of the value, and the marker with its
        quotes is replaced by the digits in the text. The token is 32 hexadecimal digits and is new for each call. When the value holds the
        token, the text is made again with a new token, three times at most, and then the function stops with the error
        ScanJsonMarkerCollision.

    .PARAMETER InputObject
        The value to write. It may be null.

    .PARAMETER Depth
        How many levels of containers ConvertTo-Json opens, from 0 to 100. The default is 2, as in ConvertTo-Json.

    .PARAMETER Compress
        Writes the text without white space, as ConvertTo-Json -Compress does.

    .EXAMPLE
        ConvertTo-ScanJson -InputObject ([ordered]@{ inspected = [System.Numerics.BigInteger]::Pow(2, 70) }) -Depth 20 -Compress

        Writes {"inspected":1180591620717411303424} on every PowerShell that the scripts support.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory, Position = 0)][AllowNull()][object]$InputObject,
        [ValidateRange(0, 100)][int]$Depth = 2,
        [switch]$Compress
    )

    if (-not (Test-ScanJsonBigInteger -Value $InputObject -Depth $Depth)) {
        return ConvertTo-Json -InputObject $InputObject -Depth $Depth -Compress:$Compress
    }

    for ($attempt = 1; $attempt -le $script:MaxAttempts; $attempt++) {
        $token = New-ScanJsonToken
        $marker = @{ Prefix = "bigint_${token}_"; Replaced = 0 }
        $copy = Copy-ScanJsonValue -Value $InputObject -Level 0 -Depth $Depth -Marker $marker
        $json = ConvertTo-Json -InputObject $copy -Depth $Depth -Compress:$Compress
        $pattern = '"' + [regex]::Escape($marker.Prefix) + '(?<digits>-?[0-9]+)"'
        if ([regex]::Matches($json, $pattern).Count -ne $marker.Replaced) { continue }
        $text = [regex]::Replace($json, $pattern, '${digits}')
        if (-not $text.Contains($token)) { return $text }
    }

    throw [System.Management.Automation.ErrorRecord]::new(
        [System.InvalidOperationException]::new("ConvertTo-ScanJson found no marker token that the value does not hold, in $($script:MaxAttempts) tries."),
        'ScanJsonMarkerCollision',
        [System.Management.Automation.ErrorCategory]::InvalidData,
        $null)
}

Export-ModuleMember -Function ConvertTo-ScanJson
