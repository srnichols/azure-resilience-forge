#Requires -Version 7.4

# Helpers that the three reader test files (tests/unit/protection-posture) share. Dot-source it:
#     . (Join-Path $PSScriptRoot '..' '..' 'protection-posture' 'fixtures' 'reader' 'ReaderTestSupport.ps1')       from a test in tests/unit/protection-posture
# It defines functions only and changes nothing: no variable of the caller, no environment variable, no file.
#
#   The schema fixtures of fixtures/reader/schema: one valid document and a file of cases for each schema. A case is the valid document with a few
#   operations applied (set a member, remove a member; a path is a list of member names and list positions, because a check id holds a dot), so
#   that one valid document and a list of changes hold what would otherwise be dozens of files, and every invalid case differs from the valid
#   one by exactly the change that the schema must refuse.
#     Get-ReaderCaseSet      reads a case file and returns the schema text, the base document and every case as JSON text.
#     Get-ReaderCaseProblem  the problems of one case file: the base and every valid case accepted, every invalid case refused.
#   The text of a secret, built at run time (New-ReaderSecretShape), so that no committed file holds one.

Set-StrictMode -Version Latest

function Read-ReaderText {
    <#
    .SYNOPSIS
        Reads a text file as strict UTF-8 (an invalid byte is an error, a byte order mark is dropped).
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][string]$Path)

    [System.IO.File]::ReadAllText($Path, [System.Text.UTF8Encoding]::new($false, $true))
}

function Invoke-ReaderOperation {
    <#
    .SYNOPSIS
        Applies one operation (op set or remove, and a path) to a JSON tree in place.
    .DESCRIPTION
        A path segment that is a number is a position in a list, and any other segment is a member name. set puts a deep copy of the value
        (a JSON null puts a null); remove takes a member or a list item away. A path that leads nowhere is an error: a case that does not change
        what it says it changes would pass for the wrong reason.
    #>
    [CmdletBinding()]
    [OutputType([void])]
    param(
        [Parameter(Mandatory)][System.Text.Json.Nodes.JsonNode]$Root,
        [Parameter(Mandatory)][System.Text.Json.Nodes.JsonObject]$Operation
    )

    $path = $Operation['path'].AsArray()
    if ($path.Count -lt 1) { throw 'An operation needs a path.' }
    $segment = { param($node) if ($node.GetValueKind() -eq [System.Text.Json.JsonValueKind]::Number) { [int]$node.GetValue[int]() } else { [string]$node.GetValue[string]() } }

    $parent = $Root
    for ($index = 0; $index -lt ($path.Count - 1); $index++) {
        $key = & $segment $path[$index]
        # Two statements and no $x = if (...): the pipeline would unroll a JSON object or list that the assignment of an if returns.
        if ($key -is [int]) { $child = $parent.AsArray()[$key] } else { $child = $parent.AsObject()[$key] }
        if ($null -eq $child) { throw "The path of an operation leads nowhere at segment $index." }
        $parent = $child
    }
    $last = & $segment $path[$path.Count - 1]
    $verb = $Operation['op'].GetValue[string]()
    switch ($verb) {
        'set' {
            $value = $null
            if ($Operation.ContainsKey('value') -and $null -ne $Operation['value']) { $value = $Operation['value'].DeepClone() }
            if ($last -is [int]) { $parent.AsArray()[$last] = $value } else { $parent.AsObject()[$last] = $value }
        }
        'remove' {
            if ($last -is [int]) { $parent.AsArray().RemoveAt($last) }
            else { if (-not $parent.AsObject().Remove($last)) { throw 'A remove operation names a member that is not there.' } }
        }
        default { throw "An operation is set or remove, not '$verb'." }
    }
}

function Get-ReaderMutatedJson {
    <#
    .SYNOPSIS
        The JSON text of a base document with the operations of one case applied, in order.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)][string]$BaseJson,
        [Parameter(Mandatory)][System.Text.Json.Nodes.JsonNode]$Case
    )

    $root = [System.Text.Json.Nodes.JsonNode]::Parse($BaseJson)
    foreach ($operation in $Case['ops'].AsArray()) { Invoke-ReaderOperation -Root $root -Operation $operation.AsObject() }
    $root.ToJsonString()
}

function Get-ReaderCaseSet {
    <#
    .SYNOPSIS
        Reads a case file of fixtures/reader/schema.

    .OUTPUTS
        Schema (the text of the schema), Base (the text of the valid document), Valid and Invalid (each a list of Name, Why and Json: the text of
        the document with the operations of the case applied).
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][string]$RepoRoot,
        [Parameter(Mandatory)][string]$CasePath
    )

    $file = [System.Text.Json.Nodes.JsonNode]::Parse((Read-ReaderText -Path $CasePath))
    $schemaRelative = $file['schema'].GetValue[string]()
    $baseRelative = $file['base'].GetValue[string]()
    $separator = [System.IO.Path]::DirectorySeparatorChar
    $schemaText = Read-ReaderText -Path (Join-Path $RepoRoot ($schemaRelative -replace '/', $separator))
    $baseText = Read-ReaderText -Path (Join-Path $RepoRoot ($baseRelative -replace '/', $separator))
    $build = {
        param($List)
        foreach ($case in $List.AsArray()) {
            [pscustomobject]@{
                Name = $case['name'].GetValue[string]()
                Why  = $case['why'].GetValue[string]()
                Json = Get-ReaderMutatedJson -BaseJson $baseText -Case $case
            }
        }
    }
    [pscustomobject]@{
        Schema  = $schemaText
        Base    = $baseText
        Valid   = @(& $build $file['valid'])
        Invalid = @(& $build $file['invalid'])
    }
}

function Test-ReaderSchema {
    <#
    .SYNOPSIS
        Whether a JSON text is valid for a schema text (the verdict of Test-Json, which gives no place for most violations).
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [Parameter(Mandatory)][string]$Json,
        [Parameter(Mandatory)][string]$SchemaText
    )

    [bool](Test-Json -Json $Json -Schema $SchemaText -ErrorAction SilentlyContinue)
}

function Get-ReaderCaseProblem {
    <#
    .SYNOPSIS
        The problems of one case file: a schema that accepts an empty object, a base or a valid case that the schema refuses, an invalid case that it
        accepts, a name used twice. An empty list is a case file that the schema keeps.
    #>
    [CmdletBinding()]
    [OutputType([string[]])]
    param(
        [Parameter(Mandatory)][string]$RepoRoot,
        [Parameter(Mandatory)][string]$CasePath
    )

    $problems = [System.Collections.Generic.List[string]]::new()
    $label = Split-Path -Leaf $CasePath
    $set = Get-ReaderCaseSet -RepoRoot $RepoRoot -CasePath $CasePath
    if (Test-ReaderSchema -Json '{}' -SchemaText $set.Schema) { $problems.Add("${label}: the schema accepts an empty object, so it would pass everything") }
    if (-not (Test-ReaderSchema -Json $set.Base -SchemaText $set.Schema)) { $problems.Add("${label}: the base document is not valid") }
    $seen = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
    foreach ($case in $set.Valid) {
        if (-not $seen.Add($case.Name)) { $problems.Add("${label}: the case '$($case.Name)' is listed twice") }
        if (-not (Test-ReaderSchema -Json $case.Json -SchemaText $set.Schema)) { $problems.Add("${label}: the valid case '$($case.Name)' is refused") }
    }
    foreach ($case in $set.Invalid) {
        if (-not $seen.Add($case.Name)) { $problems.Add("${label}: the case '$($case.Name)' is listed twice") }
        if (Test-ReaderSchema -Json $case.Json -SchemaText $set.Schema) { $problems.Add("${label}: the invalid case '$($case.Name)' is accepted") }
    }
    , $problems.ToArray()
}

function New-ReaderSetCase {
    <#
    .SYNOPSIS
        A case of one set operation (a path and a value), built at run time: the way a test plants a value that no committed file may hold.
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'Builds an object in memory.')]
    [CmdletBinding()]
    [OutputType([System.Text.Json.Nodes.JsonNode])]
    param(
        [Parameter(Mandatory)][object[]]$Path,
        [AllowNull()][object]$Value
    )

    $text = ConvertTo-Json -Compress -Depth 8 -InputObject ([ordered]@{ ops = @([ordered]@{ op = 'set'; path = @($Path); value = $Value }) })
    $case = [System.Text.Json.Nodes.JsonNode]::Parse($text)
    # The comma keeps the pipeline from unrolling a JSON object into its members.
    , $case
}

function Get-ReaderCanonicalJson {
    <#
    .SYNOPSIS
        A JSON text with the members of every object in ordinal order, so that two definitions that say the same thing compare equal as text.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][AllowNull()][object]$Value)

    $canonical = {
        param($Node)
        if ($null -eq $Node) { return $null }
        if ($Node -is [System.Management.Automation.PSCustomObject]) {
            $sorted = [ordered]@{}
            foreach ($name in @($Node.PSObject.Properties.Name | Sort-Object -CaseSensitive { $_ })) { $sorted[$name] = & $canonical $Node.$name }
            return $sorted
        }
        if ($Node -is [System.Array]) { return , @($Node | ForEach-Object { & $canonical $_ }) }
        $Node
    }
    ConvertTo-Json -Compress -Depth 50 -InputObject (& $canonical $Value)
}

function New-ReaderSecretShape {
    <#
    .SYNOPSIS
        A text with the shape of a secret, built when it is called: a signed token (jwt), a SAS signature in a query string (sas) or a storage
        key in a connection string (key). The shapes are the ones that StageModule.Common refuses in a result; no committed file holds one.
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'Builds a string in memory.')]
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][ValidateSet('jwt', 'sas', 'key')][string]$Kind)

    switch ($Kind) {
        'jwt' { 'eyJ' + ('a' * 12) + '.eyJ' + ('b' * 12) + '.' + ('c' * 12) }
        'sas' { 'https://storage.example.test/container?sv=2025-01-05&sig=' + ('A' * 20) }
        'key' { 'AccountKey=' + ('k' * 24) + '==' }
    }
}
