#Requires -Version 7.4

# Shared helpers of the offline tests of the drill lifecycle code: the scheduler, the drill queue, the notification checks, the cost line and the budget, the TTL sweeper and the continuous signals, with their libraries, job entrypoints and stage modules. Dot-source this file; it is not a module:
#     . (Join-Path $PSScriptRoot '..' '..' 'drill-lifecycle' '_common.ps1')        from a test in tests/unit/drill-lifecycle
# It dot-sources the shared helpers of the core-security tests (the fixture redaction and its leak check) and of the stage-framework tests (the offline guard and the pattern scan of the scripts); both stay unmodified.
# It defines functions and the patterns of its two scans only: nothing else runs when it is loaded, and it changes no environment variable.
#
#   Assert-DrillCommonCheck         the pattern scans of the common checks over files and folders: the forbidden patterns of the stage-framework scan, the run tag rule and the api-version rule.
#   Assert-NoHandWrittenRunTag      no file writes a run tag key (drillId, forge-drill-id, forge-ttl-minutes, forge-expires-utc, forge-role) by hand: only Get-ForgeRunTag writes them. Get-DrillRunTagFinding lists what one file does.
#   Assert-NoApiVersionLiteral      no PowerShell file spells an api-version outside Get-DrillApiVersion. Get-ApiVersionLiteralFinding lists what one file does.
#   Get-EventFixtureLeak            the leak classes that an event fixture holds, by name and never a value; the all-zero GUID of the samples is masked first.
#   Get-DrillLifecycleTestRepoRoot  the root of the repository.

Set-StrictMode -Version Latest

. (Join-Path $PSScriptRoot '..' 'core-security' '_common.ps1')
. (Join-Path $PSScriptRoot '..' 'stage-framework' '_common.ps1')

# The run tag rule. The only writer of these five keys is Get-ForgeRunTag, outside this group; a read passes.
$script:RunTagKeyList = @('forge-role', 'drillId', 'forge-drill-id', 'forge-ttl-minutes', 'forge-expires-utc')
$script:RunTagKeySet = [System.Collections.Generic.HashSet[string]]::new([string[]]$script:RunTagKeyList, [System.StringComparer]::OrdinalIgnoreCase)
$script:RunTagKeyAlternation = ($script:RunTagKeyList | ForEach-Object { [regex]::Escape($_) }) -join '|'
$script:RunTagPairRegex = [regex]::new('^(?<key>' + $script:RunTagKeyAlternation + ')=', ([System.Text.RegularExpressions.RegexOptions]::IgnoreCase -bor [System.Text.RegularExpressions.RegexOptions]::CultureInvariant))
$script:RunTagTagsOptionRegex = [regex]::new('^--tags?=(?<rest>.*)$', ([System.Text.RegularExpressions.RegexOptions]::IgnoreCase -bor [System.Text.RegularExpressions.RegexOptions]::CultureInvariant))
$script:RunTagBicepRegex = [regex]::new(
    "(?:^[ \t]*|[{,][ \t]*)(?:'(?<quoted>$script:RunTagKeyAlternation)'|(?<bare>drillId))[ \t]*:",
    ([System.Text.RegularExpressions.RegexOptions]::IgnoreCase -bor [System.Text.RegularExpressions.RegexOptions]::CultureInvariant -bor [System.Text.RegularExpressions.RegexOptions]::Multiline))

# The api-version rule. Get-DrillApiVersion is the one place that spells an api-version.
$script:ApiVersionNameRegex = [regex]::new('api[-_ ]?version', ([System.Text.RegularExpressions.RegexOptions]::IgnoreCase -bor [System.Text.RegularExpressions.RegexOptions]::CultureInvariant))
$script:ApiVersionInUrlRegex = [regex]::new('api-version=[0-9]', ([System.Text.RegularExpressions.RegexOptions]::IgnoreCase -bor [System.Text.RegularExpressions.RegexOptions]::CultureInvariant))
$script:ApiVersionShapeRegex = [regex]::new('^[0-9]{4}-[0-9]{2}-[0-9]{2}(?:-preview)?\z', [System.Text.RegularExpressions.RegexOptions]::CultureInvariant)

function Get-DrillLifecycleTestRepoRoot {
    [CmdletBinding()]
    [OutputType([string])]
    param()

    (Resolve-Path (Join-Path $PSScriptRoot '..' '..')).Path
}

function Get-RunTagKeyName {
    # The run tag key that a text spells (any letter case), or $null.
    [CmdletBinding()]
    param([AllowNull()][string]$Text)

    if ($null -eq $Text) { return $null }
    if ($script:RunTagKeySet.Contains($Text)) {
        foreach ($key in $script:RunTagKeyList) { if ([string]::Equals($key, $Text, [System.StringComparison]::OrdinalIgnoreCase)) { return $key } }
    }
    $null
}

function Get-RunTagAstKey {
    # The run tag key that a syntax node writes as a constant, or $null: a quoted or bare string.
    [CmdletBinding()]
    param([AllowNull()][System.Management.Automation.Language.Ast]$Node)

    if ($Node -is [System.Management.Automation.Language.CommandExpressionAst]) { $Node = $Node.Expression }
    if ($Node -is [System.Management.Automation.Language.StringConstantExpressionAst]) { return (Get-RunTagKeyName -Text $Node.Value) }
    $null
}

function Get-RunTagPowerShellFinding {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Path)

    $parseErrors = $null
    $tree = [System.Management.Automation.Language.Parser]::ParseFile($Path, [ref]$null, [ref]$parseErrors)
    if (@($parseErrors).Count -gt 0) { throw [System.FormatException]::new("The file does not parse and cannot be scanned: $Path") }

    $found = [System.Collections.Generic.List[object]]::new()
    $add = { param($Node, $Key, $Form) $found.Add([pscustomobject]@{ Location = ('line ' + $Node.Extent.StartLineNumber); Key = $Key; Form = $Form }) }

    foreach ($hash in @($tree.FindAll({ param($n) $n -is [System.Management.Automation.Language.HashtableAst] }, $true))) {
        foreach ($pair in $hash.KeyValuePairs) {
            $key = Get-RunTagAstKey -Node $pair.Item1
            if ($null -ne $key) { & $add $pair.Item1 $key 'hashtable key' }
        }
    }
    foreach ($assignment in @($tree.FindAll({ param($n) $n -is [System.Management.Automation.Language.AssignmentStatementAst] }, $true))) {
        $left = $assignment.Left
        while ($left -is [System.Management.Automation.Language.ConvertExpressionAst]) { $left = $left.Child }
        $key = $null
        if ($left -is [System.Management.Automation.Language.IndexExpressionAst]) { $key = Get-RunTagAstKey -Node $left.Index }
        elseif ($left -is [System.Management.Automation.Language.MemberExpressionAst] -and $left -isnot [System.Management.Automation.Language.InvokeMemberExpressionAst]) { $key = Get-RunTagAstKey -Node $left.Member }
        if ($null -ne $key) { & $add $assignment $key 'index or member assignment' }
    }
    $setters = @('Add', 'Set_Item', 'TryAdd')
    foreach ($call in @($tree.FindAll({ param($n) $n -is [System.Management.Automation.Language.InvokeMemberExpressionAst] }, $true))) {
        if ($call.Member -isnot [System.Management.Automation.Language.StringConstantExpressionAst]) { continue }
        $isSetter = $false
        foreach ($name in $setters) { if ([string]::Equals($call.Member.Value, $name, [System.StringComparison]::OrdinalIgnoreCase)) { $isSetter = $true } }
        if (-not $isSetter -or @($call.Arguments).Count -lt 1) { continue }
        $key = Get-RunTagAstKey -Node $call.Arguments[0]
        if ($null -ne $key) { & $add $call $key 'method call' }
    }
    foreach ($command in @($tree.FindAll({ param($n) $n -is [System.Management.Automation.Language.CommandAst] }, $true))) {
        $elements = @($command.CommandElements)
        for ($index = 0; $index -lt $elements.Count; $index++) {
            $text = $elements[$index].Extent.Text.Trim('"', "'")
            $combined = $script:RunTagTagsOptionRegex.Match($text)
            if ($combined.Success) {
                $pair = $script:RunTagPairRegex.Match($combined.Groups['rest'].Value.Trim('"', "'"))
                if ($pair.Success) { & $add $elements[$index] (Get-RunTagKeyName -Text $pair.Groups['key'].Value) '--tags pair' }
                continue
            }
            if (-not ([string]::Equals($text, '--tags', [System.StringComparison]::OrdinalIgnoreCase) -or [string]::Equals($text, '--tag', [System.StringComparison]::OrdinalIgnoreCase))) { continue }
            for ($next = $index + 1; $next -lt $elements.Count; $next++) {
                $argument = $elements[$next].Extent.Text.Trim('"', "'")
                if ($argument.StartsWith('-', [System.StringComparison]::Ordinal)) { break }
                $pair = $script:RunTagPairRegex.Match($argument)
                if ($pair.Success) { & $add $elements[$next] (Get-RunTagKeyName -Text $pair.Groups['key'].Value) '--tags pair' }
            }
        }
    }
    $found.ToArray()
}

function Get-RunTagBicepFinding {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Path)

    $text = [System.IO.File]::ReadAllText($Path)
    # Comments are blanked and every line break is kept, so that a line number stays true. A // that follows a colon, a quote or a word is part of a URL.
    $text = [regex]::Replace($text, '/\*[\s\S]*?\*/', { param($m) [regex]::Replace($m.Value, '[^\r\n]', ' ') })
    $text = [regex]::Replace($text, '(?<![:''"\w])//[^\r\n]*', '')
    $found = [System.Collections.Generic.List[object]]::new()
    foreach ($match in $script:RunTagBicepRegex.Matches($text)) {
        $name = if ($match.Groups['quoted'].Success) { $match.Groups['quoted'].Value } else { $match.Groups['bare'].Value }
        $line = ([regex]::Matches($text.Substring(0, $match.Index), '\n')).Count + 1
        $found.Add([pscustomobject]@{ Location = "line $line"; Key = (Get-RunTagKeyName -Text $name); Form = 'tag property' })
    }
    $found.ToArray()
}

function Search-RunTagJsonElement {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][System.Text.Json.JsonElement]$Element,
        [Parameter(Mandatory)][AllowEmptyString()][string]$Pointer,
        [Parameter(Mandatory)][bool]$InTags,
        [Parameter(Mandatory)][AllowEmptyCollection()][System.Collections.Generic.List[object]]$Found
    )

    if ($Element.ValueKind -eq [System.Text.Json.JsonValueKind]::Object) {
        foreach ($property in $Element.EnumerateObject()) {
            if ($InTags) {
                $key = Get-RunTagKeyName -Text $property.Name
                if ($null -ne $key) { $Found.Add([pscustomobject]@{ Location = $Pointer; Key = $key; Form = 'property of a tags object' }) }
            }
            $isTags = [string]::Equals($property.Name, 'tags', [System.StringComparison]::OrdinalIgnoreCase)
            Search-RunTagJsonElement -Element $property.Value -Pointer ($Pointer + '/' + $property.Name) -InTags $isTags -Found $Found
        }
    }
    elseif ($Element.ValueKind -eq [System.Text.Json.JsonValueKind]::Array) {
        $position = 0
        foreach ($item in $Element.EnumerateArray()) {
            Search-RunTagJsonElement -Element $item -Pointer ($Pointer + '/' + $position) -InTags $false -Found $Found
            $position++
        }
    }
}

function Get-RunTagJsonFinding {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Path)

    $found = [System.Collections.Generic.List[object]]::new()
    try {
        $document = [System.Text.Json.JsonDocument]::Parse([System.IO.File]::ReadAllText($Path))
    }
    catch [System.Text.Json.JsonException] {
        throw [System.FormatException]::new("The file is not JSON and cannot be scanned: $Path")
    }
    try { Search-RunTagJsonElement -Element $document.RootElement -Pointer '' -InTags $false -Found $found }
    finally { $document.Dispose() }
    $found.ToArray()
}

function Test-RunTagJsonAllowed {
    # The two allow-listed places of the pattern scan, both JSON files and each for its own reason:
    #   (1) the recorded service responses under tests/drill-lifecycle/fixtures/api/ (not part of this repository): they are what Azure returned, so their tags are not written by this group;
    #   (2) the negative-resource fixtures, the files negative-*.json anywhere under tests/drill-lifecycle/fixtures/: their tags are hand-built on purpose, because each
    #       plants a case that the code must refuse (a missing drillId, another run's id, an expiry that has not passed), which Get-ForgeRunTag, returning one
    #       well-formed set for one run, is not meant to produce.
    [CmdletBinding()]
    [OutputType([bool])]
    param([Parameter(Mandatory)][string]$RelativePath)

    $ignoreCase = [System.Text.RegularExpressions.RegexOptions]::IgnoreCase -bor [System.Text.RegularExpressions.RegexOptions]::CultureInvariant
    [regex]::IsMatch($RelativePath, '^tests/drill-lifecycle/fixtures/api/', $ignoreCase) -or
    [regex]::IsMatch($RelativePath, '^tests/drill-lifecycle/fixtures/(?:[^/]+/)*negative-[^/]*\.json\z', $ignoreCase)
}

function Get-DrillRunTagFinding {
    <#
    .SYNOPSIS
        The run tag keys that one file writes by hand, as {Path, Location, Key, Form}; never the text of the line or the value.

    .DESCRIPTION
        Only Get-ForgeRunTag writes drillId, forge-drill-id, forge-ttl-minutes and forge-expires-utc, and with -Role the informational forge-role
        (five keys). A write is, in a PowerShell file (read with the language parser): a hashtable or object key, an index or member
        assignment, a call of Add, Set_Item or TryAdd with the key as its first argument, and a <key>= pair after --tags or --tag in a command; in a Bicep
        or Bicep parameter file (read as text with the comments blanked): a property named like the key; in a JSON file: a property of an object that is the
        value of a member named tags, at any depth. A read passes (an index or member read, ContainsKey, a comparison, a call of Get-ForgeRunTag). The
        keys are compared without regard to letter case. A PowerShell file that does not parse and a JSON file that is not JSON throw, never pass. Other
        file types are not read.

        The allow-list (Test-RunTagJsonAllowed) covers JSON files only: the recorded responses under tests/drill-lifecycle/fixtures/api/ and the files
        negative-*.json under tests/drill-lifecycle/fixtures/.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject[]])]
    param(
        [Parameter(Mandatory)][string]$Path,
        [string]$RepoRoot = (Get-DrillLifecycleTestRepoRoot)
    )

    $full = [System.IO.Path]::GetFullPath($Path)
    $relative = [System.IO.Path]::GetRelativePath($RepoRoot, $full).Replace('\', '/')
    $extension = [System.IO.Path]::GetExtension($full)
    $raw = @()
    if ([string]::Equals($extension, '.ps1', [System.StringComparison]::OrdinalIgnoreCase) -or [string]::Equals($extension, '.psm1', [System.StringComparison]::OrdinalIgnoreCase)) {
        $raw = @(Get-RunTagPowerShellFinding -Path $full)
    }
    elseif ([string]::Equals($extension, '.bicep', [System.StringComparison]::OrdinalIgnoreCase) -or [string]::Equals($extension, '.bicepparam', [System.StringComparison]::OrdinalIgnoreCase)) {
        $raw = @(Get-RunTagBicepFinding -Path $full)
    }
    elseif ([string]::Equals($extension, '.json', [System.StringComparison]::OrdinalIgnoreCase)) {
        if (Test-RunTagJsonAllowed -RelativePath $relative) { return }
        $raw = @(Get-RunTagJsonFinding -Path $full)
    }
    foreach ($item in $raw) { [pscustomobject]@{ Path = $relative; Location = $item.Location; Key = $item.Key; Form = $item.Form } }
}

function Expand-ScanPath {
    # The files that a scan reads: a file as it is, a folder recursively; a path that does not exist is an error.
    [CmdletBinding()]
    [OutputType([string[]])]
    param([Parameter(Mandatory)][string[]]$Path, [Parameter(Mandatory)][string[]]$Extension)

    foreach ($entry in $Path) {
        if (-not (Test-Path -LiteralPath $entry)) { throw [System.IO.FileNotFoundException]::new("The path to scan does not exist: $entry", $entry) }
        $item = Get-Item -LiteralPath $entry
        if ($item.PSIsContainer) {
            foreach ($file in @(Get-ChildItem -LiteralPath $item.FullName -Recurse -File | Where-Object { $_.Extension -iin $Extension } | Sort-Object -Property FullName)) { $file.FullName }
        }
        else { $item.FullName }
    }
}

function Assert-NoHandWrittenRunTag {
    <#
    .SYNOPSIS
        The run tag rule of the common checks over files and folders: throws once with every finding as file and place and the key, never the line.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string[]]$Path,
        [string]$RepoRoot = (Get-DrillLifecycleTestRepoRoot)
    )

    $lines = [System.Collections.Generic.List[string]]::new()
    foreach ($file in @(Expand-ScanPath -Path $Path -Extension @('.ps1', '.psm1', '.bicep', '.bicepparam', '.json'))) {
        foreach ($finding in @(Get-DrillRunTagFinding -Path $file -RepoRoot $RepoRoot)) {
            $lines.Add(('{0}:{1}: run tag key {2} written by hand ({3}); only Get-ForgeRunTag writes it' -f $finding.Path, $finding.Location, $finding.Key, $finding.Form))
        }
    }
    if ($lines.Count -gt 0) {
        throw [System.InvalidOperationException]::new("Run tag keys written by hand ($($lines.Count)):`n  " + ($lines -join "`n  "))
    }
}

function Get-ApiVersionShapedString {
    # The string constants of a syntax node that have the shape of an api-version (yyyy-MM-dd, or with -preview).
    [CmdletBinding()]
    param([AllowNull()][System.Management.Automation.Language.Ast]$Node)

    if ($null -eq $Node) { return }
    foreach ($string in @($Node.FindAll({ param($n) $n -is [System.Management.Automation.Language.StringConstantExpressionAst] }, $true))) {
        if ($script:ApiVersionShapeRegex.IsMatch($string.Value)) { $string }
    }
}

function Get-ApiVersionLiteralFinding {
    <#
    .SYNOPSIS
        The api-version literals that a PowerShell file spells, as {Path, Location, Form}; never the text.

    .DESCRIPTION
        Get-DrillApiVersion of src/scripts/dr-pipeline/lib/DrillLifecycle.Common.psm1 is the only place that may spell an api-version. A finding is a
        string that holds api-version= followed by a digit; a date-shaped string given to a parameter named like ApiVersion; one assigned to a variable,
        member or index named like it; and one under a hashtable key named like it. A date in any other place is a date. Only .ps1 and .psm1 files are read
        (a JSON fixture and a Bicep file spell versions by nature); the module itself is exempt by its path under the repository root.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject[]])]
    param(
        [Parameter(Mandatory)][string]$Path,
        [string]$RepoRoot = (Get-DrillLifecycleTestRepoRoot)
    )

    $full = [System.IO.Path]::GetFullPath($Path)
    $relative = [System.IO.Path]::GetRelativePath($RepoRoot, $full).Replace('\', '/')
    $extension = [System.IO.Path]::GetExtension($full)
    if (-not ([string]::Equals($extension, '.ps1', [System.StringComparison]::OrdinalIgnoreCase) -or [string]::Equals($extension, '.psm1', [System.StringComparison]::OrdinalIgnoreCase))) { return }
    if ([string]::Equals($relative, 'src/scripts/dr-pipeline/lib/DrillLifecycle.Common.psm1', [System.StringComparison]::OrdinalIgnoreCase)) { return }

    $parseErrors = $null
    $tree = [System.Management.Automation.Language.Parser]::ParseFile($full, [ref]$null, [ref]$parseErrors)
    if (@($parseErrors).Count -gt 0) { throw [System.FormatException]::new("The file does not parse and cannot be scanned: $full") }

    $found = [System.Collections.Generic.List[object]]::new()
    $add = { param($Node, $Form) $found.Add([pscustomobject]@{ Path = $relative; Location = ('line ' + $Node.Extent.StartLineNumber); Form = $Form }) }

    foreach ($string in @($tree.FindAll({ param($n) $n -is [System.Management.Automation.Language.StringConstantExpressionAst] -or $n -is [System.Management.Automation.Language.ExpandableStringExpressionAst] }, $true))) {
        if ($script:ApiVersionInUrlRegex.IsMatch($string.Value)) { & $add $string 'api-version in a string' }
    }
    foreach ($command in @($tree.FindAll({ param($n) $n -is [System.Management.Automation.Language.CommandAst] }, $true))) {
        $elements = @($command.CommandElements)
        for ($index = 0; $index -lt $elements.Count; $index++) {
            $element = $elements[$index]
            if ($element -isnot [System.Management.Automation.Language.CommandParameterAst] -or -not $script:ApiVersionNameRegex.IsMatch($element.ParameterName)) { continue }
            $candidate = if ($null -ne $element.Argument) { $element.Argument } elseif ($index + 1 -lt $elements.Count) { $elements[$index + 1] } else { $null }
            foreach ($string in @(Get-ApiVersionShapedString -Node $candidate)) { & $add $string 'parameter' }
        }
    }
    foreach ($assignment in @($tree.FindAll({ param($n) $n -is [System.Management.Automation.Language.AssignmentStatementAst] }, $true))) {
        $left = $assignment.Left
        while ($left -is [System.Management.Automation.Language.ConvertExpressionAst]) { $left = $left.Child }
        $name = $null
        if ($left -is [System.Management.Automation.Language.VariableExpressionAst]) { $name = $left.VariablePath.UserPath }
        elseif ($left -is [System.Management.Automation.Language.MemberExpressionAst] -and $left.Member -is [System.Management.Automation.Language.StringConstantExpressionAst]) { $name = $left.Member.Value }
        elseif ($left -is [System.Management.Automation.Language.IndexExpressionAst] -and $left.Index -is [System.Management.Automation.Language.StringConstantExpressionAst]) { $name = $left.Index.Value }
        if ($null -eq $name -or -not $script:ApiVersionNameRegex.IsMatch($name)) { continue }
        foreach ($string in @(Get-ApiVersionShapedString -Node $assignment.Right)) { & $add $string 'assignment' }
    }
    foreach ($hash in @($tree.FindAll({ param($n) $n -is [System.Management.Automation.Language.HashtableAst] }, $true))) {
        foreach ($pair in $hash.KeyValuePairs) {
            if ($pair.Item1 -isnot [System.Management.Automation.Language.StringConstantExpressionAst] -or -not $script:ApiVersionNameRegex.IsMatch($pair.Item1.Value)) { continue }
            foreach ($string in @(Get-ApiVersionShapedString -Node $pair.Item2)) { & $add $string 'hashtable' }
        }
    }
    $found.ToArray()
}

function Assert-NoApiVersionLiteral {
    <#
    .SYNOPSIS
        The api-version rule of the common checks over files and folders: throws once with every finding as file and line, never the text.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string[]]$Path,
        [string]$RepoRoot = (Get-DrillLifecycleTestRepoRoot)
    )

    $lines = [System.Collections.Generic.List[string]]::new()
    foreach ($file in @(Expand-ScanPath -Path $Path -Extension @('.ps1', '.psm1'))) {
        foreach ($finding in @(Get-ApiVersionLiteralFinding -Path $file -RepoRoot $RepoRoot)) {
            $lines.Add(('{0}:{1}: api-version literal ({2}); the only place that spells one is Get-DrillApiVersion' -f $finding.Path, $finding.Location, $finding.Form))
        }
    }
    if ($lines.Count -gt 0) {
        throw [System.InvalidOperationException]::new("Api-version literals outside Get-DrillApiVersion ($($lines.Count)):`n  " + ($lines -join "`n  "))
    }
}

function Get-EventFixtureLeak {
    <#
    .SYNOPSIS
        The leak classes (Get-FixtureLeak) that an event fixture holds, by name and never a value.

    .DESCRIPTION
        The samples of the lifecycle events carry the all-zero GUID as their one placeholder id (twinSubscriptionId). It is masked first, as the placeholder
        <guid-1>, and only when it stands alone: a GUID that merely contains it, or any other GUID, is still found. Every other class of the leak check (an
        address, an Azure or Microsoft host, a URL, an e-mail address, a secret) applies as it does to a recorded response.
    #>
    [CmdletBinding()]
    [OutputType([string[]])]
    param([Parameter(Mandatory)][string]$Path)

    $text = [System.IO.File]::ReadAllText($Path)
    $masked = [regex]::Replace($text, '(?<![0-9A-Fa-f])00000000-0000-0000-0000-000000000000(?![0-9A-Fa-f])', '<guid-1>')
    Get-FixtureLeak -Text $masked
}

function Assert-DrillCommonCheck {
    <#
    .SYNOPSIS
        The pattern scans of the common checks over files: the forbidden patterns of the stage-module framework scan (Write-Host in a library function, an empty
        catch, a token logged, Test-Json without #Requires, Assert-MockCalled, a filtered Mock without a throwing default, a harness that starts Pester outside
        the offline guard), the run tag rule and the api-version rule.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string[]]$Path,
        [string]$RepoRoot = (Get-DrillLifecycleTestRepoRoot)
    )

    $scripts = @($Path | Where-Object { $_ -match '\.(?:ps1|psm1)\z' -or (Test-Path -LiteralPath $_ -PathType Container) })
    if ($scripts.Count -gt 0) { Assert-NoForbiddenPatterns -Path $scripts }
    Assert-NoHandWrittenRunTag -Path $Path -RepoRoot $RepoRoot
    Assert-NoApiVersionLiteral -Path $Path -RepoRoot $RepoRoot
}
