#Requires -Version 7.4

<#
.SYNOPSIS
    The scan for a stage context that is built by hand: the one check that StageOrchestratorContext.Tests.ps1 and the
    StageModuleContract.Tests.ps1 kit share.

.DESCRIPTION
    New-StageContext is the only constructor of a stage context. A caller never builds the object by hand, so no script or module may hold an
    object, ordered-dictionary or hashtable literal that has both a Twin and a Restore member (the two members that tell a stage context from
    any other object), except the literal in New-StageContext itself. The scan reads the syntax tree, so a comment or a string is no hit.

    Dot-source this file; it defines one function and nothing else. It lives in a subfolder of the mock modules, not beside them, because the
    kit runs every script that sits directly under its module root.
#>

function Find-HandBuiltStageContext {
    <#
    .SYNOPSIS
        The literals of a file or a folder that have both a Twin and a Restore member, as { File, Line, Function, Allowed } records.

    .DESCRIPTION
        Searches *.ps1 and *.psm1 files (a folder recursively). A key is compared without regard to case, as PowerShell compares it. A literal
        is Allowed when it sits in the function -AllowedFunction of the file -AllowedFile; every other hit is a context built by hand. A file
        that does not parse is an error, because a scan that skips it would pass what it cannot read.

    .PARAMETER Path
        A file or a folder.

    .PARAMETER AllowedFile
        The full path of the one file that may hold the constructor. Without it nothing is allowed.

    .PARAMETER AllowedFunction
        The name of the constructor. The default is New-StageContext.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject[]])]
    param(
        [Parameter(Mandatory)][string]$Path,
        [string]$AllowedFile = '',
        [string]$AllowedFunction = 'New-StageContext'
    )

    if (-not (Test-Path -LiteralPath $Path)) { throw [System.IO.FileNotFoundException]::new('The path to scan does not exist.', $Path) }
    $item = Get-Item -LiteralPath $Path
    $files = if ($item.PSIsContainer) {
        @(Get-ChildItem -LiteralPath $item.FullName -Recurse -File | Where-Object { $_.Extension -in @('.ps1', '.psm1') } | Sort-Object -Property FullName | ForEach-Object { $_.FullName })
    }
    else { @($item.FullName) }

    $found = [System.Collections.Generic.List[object]]::new()
    foreach ($file in $files) {
        $parseErrors = $null
        $tree = [System.Management.Automation.Language.Parser]::ParseFile($file, [ref]$null, [ref]$parseErrors)
        if (@($parseErrors).Count -gt 0) { throw [System.FormatException]::new("The file does not parse and cannot be scanned: $file") }
        foreach ($table in @($tree.FindAll({ param($node) $node -is [System.Management.Automation.Language.HashtableAst] }, $true))) {
            $keys = @($table.KeyValuePairs | ForEach-Object {
                    if ($_.Item1 -is [System.Management.Automation.Language.StringConstantExpressionAst]) { $_.Item1.Value } else { $_.Item1.Extent.Text }
                })
            $hasTwin = @($keys | Where-Object { [string]::Equals($_, 'Twin', [System.StringComparison]::OrdinalIgnoreCase) }).Count -gt 0
            $hasRestore = @($keys | Where-Object { [string]::Equals($_, 'Restore', [System.StringComparison]::OrdinalIgnoreCase) }).Count -gt 0
            if (-not ($hasTwin -and $hasRestore)) { continue }
            $function = ''
            for ($parent = $table.Parent; $null -ne $parent; $parent = $parent.Parent) {
                if ($parent -is [System.Management.Automation.Language.FunctionDefinitionAst]) { $function = $parent.Name; break }
            }
            $allowed = $AllowedFile.Length -gt 0 -and [string]::Equals($file, $AllowedFile, [System.StringComparison]::OrdinalIgnoreCase) -and [string]::Equals($function, $AllowedFunction, [System.StringComparison]::Ordinal)
            $found.Add([pscustomobject]@{ File = $file; Line = $table.Extent.StartLineNumber; Function = $function; Allowed = $allowed })
        }
    }
    $found.ToArray()
}
