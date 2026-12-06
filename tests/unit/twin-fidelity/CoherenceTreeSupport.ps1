#Requires -Version 7.4

# The three syntax-tree helpers that Coherence.Chain.Tests.ps1 uses to read the product files of the group: the tree of a text, the function that encloses a node, and the string literals of a tree that
# match a pattern. They read string-literal nodes and never the words of a comment or of a help text. Nothing here runs when it is loaded.

function ConvertTo-CoherenceTree {
    [CmdletBinding()]
    param([Parameter(Mandatory)][AllowEmptyString()][string]$Text)

    $tokens = $null
    $parseErrors = $null
    $tree = [System.Management.Automation.Language.Parser]::ParseInput($Text, [ref]$tokens, [ref]$parseErrors)
    if ($parseErrors.Count -gt 0) { throw "Parse error: $($parseErrors[0].Message)" }
    $tree
}

function Get-CoherenceEnclosingFunction {
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][System.Management.Automation.Language.Ast]$Node)

    for ($parent = $Node.Parent; $null -ne $parent; $parent = $parent.Parent) { if ($parent -is [System.Management.Automation.Language.FunctionDefinitionAst]) { return $parent.Name } }
    '(script)'
}

function Find-CoherenceString {
    # The string literals (plain and expandable) of a tree whose value matches a pattern, as {Line, Function, Text}.
    [CmdletBinding()]
    param([Parameter(Mandatory)]$Tree, [Parameter(Mandatory)][string]$Pattern)

    $isText = { param($n) $n -is [System.Management.Automation.Language.StringConstantExpressionAst] -or $n -is [System.Management.Automation.Language.ExpandableStringExpressionAst] }
    # The name of a member ([System.IO.File]::Delete) is a string constant of the tree and is not a literal of the code: it is left out.
    $isMemberName = { param($n) $n.Parent -is [System.Management.Automation.Language.MemberExpressionAst] -and [object]::ReferenceEquals($n.Parent.Member, $n) }
    @($Tree.FindAll($isText, $true) | Where-Object { $_.Value -match $Pattern -and -not (& $isMemberName $_) } | ForEach-Object { [pscustomobject]@{ Line = $_.Extent.StartLineNumber; Function = (Get-CoherenceEnclosingFunction -Node $_); Text = $_.Value } })
}
