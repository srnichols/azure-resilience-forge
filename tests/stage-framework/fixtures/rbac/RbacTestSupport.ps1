#Requires -Version 7.4

# Helpers of the tests of the restore roles (RestoreRole.Tests.ps1), of the restore pre-flight (RestorePreflight.Tests.ps1) and of the provider suite context test. Dot-source it;
# it holds functions only.
#
#   Get-ScriptFunctionText       the text of named top-level functions of a script file, read from its syntax tree: a test takes the function of a script and never copies it
#   Get-CultureCompareViolation  what a script or a module holds that compares text with the culture of the machine, one text for each place
#   Get-CultureCompareProofCase  the lines that a copy of a file is planted with to prove that the check above can fail
#   Get-CallCoverageProblem      what is wrong with the way the rows of an action map cover a recorded log of REST calls
#   Get-ObservedFixtureText      the raw text of a hand-written fixture of the observed shape (tests/stage-framework/fixtures/observed-shape)
#   Remove-ModuleLoadedSince     removes the modules of the repository that a test file loaded and leaves every module that was loaded before it

Set-StrictMode -Version Latest

function Get-ScriptFunctionText {
    <#
    .SYNOPSIS
        The text of named top-level functions of a script file, read from its syntax tree. The caller dot-sources each text in its own scope.
    #>
    [CmdletBinding()]
    [OutputType([string[]])]
    param(
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)][string[]]$Name
    )

    $errors = $null
    $tree = [System.Management.Automation.Language.Parser]::ParseFile($Path, [ref]$null, [ref]$errors)
    if (@($errors).Count -gt 0) { throw "The script '$Path' does not parse." }
    $definitions = @($tree.FindAll({ param($node) $node -is [System.Management.Automation.Language.FunctionDefinitionAst] }, $false))
    foreach ($wanted in $Name) {
        $found = @($definitions | Where-Object { [string]::Equals($_.Name, $wanted, [System.StringComparison]::Ordinal) })
        if ($found.Count -ne 1) { throw "The script '$Path' defines $($found.Count) top-level functions named '$wanted'." }
        $found[0].Extent.Text
    }
}

function Get-CultureCompareViolation {
    <#
    .SYNOPSIS
        What a script or a module holds that compares text with the culture of the machine, one text for each place. On ICU the comparison of the culture ignores zero-width and soft-hyphen
        characters, so 'vm' -ceq ('vm' + [char]0x200B) is true on PowerShell 7: an exact word, an id or a token is compared with [string]::Equals(a, b, [System.StringComparison]::Ordinal).
        Found: a case-sensitive operator (-ceq, -cne, -ccontains, -cnotcontains, -cin, -cnotin, -clike, -cnotlike, -cgt, -cge, -clt, -cle), a switch with -CaseSensitive (it compares the same
        way) and a -eq, -ne, -like or -notlike (also -ieq and the like) with a text constant on one side. A regular expression (-cmatch, [regex]::IsMatch) compares characters and is no finding.
    #>
    [CmdletBinding()]
    [OutputType([string[]])]
    param([Parameter(Mandatory)][string]$Path)

    $errors = $null
    $tree = [System.Management.Automation.Language.Parser]::ParseFile($Path, [ref]$null, [ref]$errors)
    if (@($errors).Count -gt 0) { throw "The file '$Path' does not parse." }
    $caseSensitive = @('Ceq', 'Cne', 'Cgt', 'Cge', 'Clt', 'Cle', 'Clike', 'Cnotlike', 'Ccontains', 'Cnotcontains', 'Cin', 'Cnotin')
    $textCompare = @('Eq', 'Ne', 'Ieq', 'Ine', 'Like', 'Notlike', 'Ilike', 'Inotlike')
    $isText = { param($node) $node -is [System.Management.Automation.Language.StringConstantExpressionAst] -or $node -is [System.Management.Automation.Language.ExpandableStringExpressionAst] }
    $found = [System.Collections.Generic.List[string]]::new()
    foreach ($node in @($tree.FindAll({ param($candidate) $candidate -is [System.Management.Automation.Language.BinaryExpressionAst] }, $true))) {
        $operator = $node.Operator.ToString()
        if ($caseSensitive -contains $operator) { $found.Add("the operator -$($operator.ToLowerInvariant()) at line $($node.Extent.StartLineNumber)"); continue }
        if ($textCompare -contains $operator -and ((& $isText $node.Left) -or (& $isText $node.Right))) { $found.Add("a text compare with -$($operator.ToLowerInvariant()) at line $($node.Extent.StartLineNumber)") }
    }
    foreach ($node in @($tree.FindAll({ param($candidate) $candidate -is [System.Management.Automation.Language.SwitchStatementAst] }, $true))) {
        if (($node.Flags -band [System.Management.Automation.Language.SwitchFlags]::CaseSensitive) -ne 0) { $found.Add("a case-sensitive switch at line $($node.Extent.StartLineNumber)") }
    }
    $found.ToArray()
}

function Get-CultureCompareProofCase {
    <#
    .SYNOPSIS
        The lines that a copy of a file is planted with to prove that Get-CultureCompareViolation can fail, each with the text that its finding has to hold.
    #>
    [CmdletBinding()]
    [OutputType([hashtable[]])]
    param()

    @(
        @{ Label = '-ceq'; Tail = '$planted -ceq ''vm'''; Expect = '-ceq' }
        @{ Label = '-cne'; Tail = '$planted -cne ''vm'''; Expect = '-cne' }
        @{ Label = '-ccontains'; Tail = '@(''a'', ''b'') -ccontains $planted'; Expect = '-ccontains' }
        @{ Label = '-cnotcontains'; Tail = '@(''a'', ''b'') -cnotcontains $planted'; Expect = '-cnotcontains' }
        @{ Label = '-cin'; Tail = '$planted -cin @(''a'', ''b'')'; Expect = '-cin' }
        @{ Label = 'a case-sensitive switch'; Tail = 'switch -CaseSensitive ($planted) { ''vm'' { 1 } }'; Expect = 'case-sensitive switch' }
        @{ Label = '-eq with a text constant'; Tail = '$planted -eq ''vm'''; Expect = 'text compare' }
        @{ Label = '-ne with a text constant on the left'; Tail = '''vm'' -ne $planted'; Expect = 'text compare' }
        @{ Label = '-like with a text constant'; Tail = '$planted -like ''v*'''; Expect = 'text compare' }
    )
}

function Get-CallCoverageProblem {
    <#
    .SYNOPSIS
        What is wrong with the way a recorded log of REST calls is mapped by the rows of an action map: one text for each distinct call that maps to no action
        or to rows that name different actions. It needs ConvertTo-RequiredAction in the scope of the caller.
    #>
    [CmdletBinding()]
    [OutputType([string[]])]
    param(
        [Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Log,
        [Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Row
    )

    $seen = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
    foreach ($call in $Log) {
        $key = '{0} {1}' -f $call.Method, $call.Path
        if (-not $seen.Add($key)) { continue }
        try { $null = ConvertTo-RequiredAction -Method $call.Method -Url $call.Path -Row $Row }
        catch { "$key : $($_.Exception.Message)" }
    }
}

function Get-ObservedFixtureText {
    <#
    .SYNOPSIS
        The raw text of a hand-written fixture of the observed shape (tests/stage-framework/fixtures/observed-shape/...).
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)][string]$RepoRoot,
        [Parameter(Mandatory)][string]$Relative
    )

    [System.IO.File]::ReadAllText([System.IO.Path]::GetFullPath((Join-Path (Join-Path $RepoRoot 'tests/stage-framework/fixtures/observed-shape') $Relative)))
}

function Remove-ModuleLoadedSince {
    <#
    .SYNOPSIS
        Removes the modules of this repository that were loaded after a record of module names was taken, and leaves every module that was loaded before it as it was.
    .DESCRIPTION
        A test file records the names of Get-Module -All before it loads anything and calls this in AfterAll. A module that another file, or a module of another file, holds (ScanEngine.Common) has to stay:
        removing it orphans the modules that still hold the old instance, and a Mock on the next instance does not reach them. Remove-Module also removes, transitively,
        the modules that the removed module imported, unless they were imported at the top level, so a lib that was loaded before and that only a module imported (ScanJson; ScanEngine.Common after a file
        that imported ScanQuery) would go with a module of this file. The modules of the record are therefore made read-only while the others are removed (Remove-Module without -Force skips a read-only
        module) and each gets its access mode back. A module that is loaded only inside a module of the record (a lazy Import-Module -Scope Local) cannot be found by name and stays.
    .PARAMETER Before
        The names of the modules that were loaded before the file loaded anything: @(Get-Module -All | ForEach-Object { $_.Name }).
    .PARAMETER RepoRoot
        The root of the repository: only modules whose file is below it are looked at, never a module of PowerShell or of Pester.
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'A helper of a test.')]
    [CmdletBinding()]
    [OutputType([void])]
    param(
        [Parameter(Mandatory)][AllowEmptyCollection()][string[]]$Before,
        [Parameter(Mandatory)][string]$RepoRoot
    )

    $root = [System.IO.Path]::GetFullPath($RepoRoot)
    $loaded = @(Get-Module -All | Where-Object { $_.Path -and $_.Path.StartsWith($root, [System.StringComparison]::OrdinalIgnoreCase) })
    $since = @($loaded | Where-Object { $_.Name -notin $Before } | ForEach-Object { $_.Name } | Sort-Object -Unique)
    $shielded = [System.Collections.Generic.List[object]]::new()
    foreach ($module in @($loaded | Where-Object { $_.Name -in $Before -and $_.AccessMode -eq [System.Management.Automation.ModuleAccessMode]::ReadWrite })) {
        $shielded.Add([pscustomobject]@{ Module = $module; Mode = $module.AccessMode })
        $module.AccessMode = [System.Management.Automation.ModuleAccessMode]::ReadOnly
    }
    try { if ($since.Count -gt 0) { Remove-Module -Name $since -ErrorAction SilentlyContinue } }
    finally { foreach ($entry in $shielded) { $entry.Module.AccessMode = $entry.Mode } }
}
