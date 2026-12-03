#Requires -Version 7.4

# Shared helpers of the offline unit tests of the stage-module framework. Dot-source this file; it is not a module. It defines functions only: nothing
# else runs when it is loaded and it changes no environment variable.
#
#   Assert-NoForbiddenPatterns  the pattern scan that the tests run over the scripts and modules they guard: Write-Host in a library function, an empty
#                               catch block, a token handed to a log or a file, Test-Json in a file without #Requires -Version 7.4, and the rules for the
#                               mocks of a test file.

Set-StrictMode -Version Latest

function Get-MockCallInfo {
    <#
    .SYNOPSIS
        What one Pester Mock call names: the command, the module, whether it has a -ParameterFilter and its body.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][System.Management.Automation.Language.CommandAst]$Command)

    $known = @('CommandName', 'MockWith', 'Verifiable', 'ParameterFilter', 'ModuleName', 'RemoveParameterType', 'RemoveParameterValidation')
    $switches = @('Verifiable', 'RemoveParameterType', 'RemoveParameterValidation')
    $info = @{ Command = ''; Module = ''; Filtered = $false; Body = $null }
    $position = 0
    $pending = $null
    foreach ($element in @($Command.CommandElements | Select-Object -Skip 1)) {
        if ($element -is [System.Management.Automation.Language.CommandParameterAst]) {
            $candidate = @($known | Where-Object { $_.StartsWith($element.ParameterName, [System.StringComparison]::OrdinalIgnoreCase) })
            $resolved = if ($candidate.Count -eq 1) { $candidate[0] } else { $null }
            if ($resolved -ceq 'ParameterFilter') { $info.Filtered = $true }
            if ($null -ne $element.Argument) {
                if ($resolved -ceq 'ModuleName') { $info.Module = $element.Argument.Extent.Text.Trim('''"') }
                if ($resolved -ceq 'CommandName') { $info.Command = $element.Argument.Extent.Text.Trim('''"') }
                if ($resolved -ceq 'MockWith') { $info.Body = $element.Argument }
            }
            elseif ($null -ne $resolved -and $resolved -cnotin $switches) { $pending = $resolved }
            continue
        }
        $text = $element.Extent.Text.Trim('''"')
        if ($null -ne $pending) {
            if ($pending -ceq 'ModuleName') { $info.Module = $text }
            elseif ($pending -ceq 'CommandName') { $info.Command = $text }
            elseif ($pending -ceq 'MockWith') { $info.Body = $element }
            $pending = $null
            continue
        }
        if ($position -eq 0) { $info.Command = $text }
        elseif ($position -eq 1) { $info.Body = $element }
        $position++
    }
    $info
}

function Test-AstInFinally {
    <#
    .SYNOPSIS
        Whether a node lies inside the finally block of a try statement.
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param([Parameter(Mandatory)][System.Management.Automation.Language.Ast]$Node)

    for ($parent = $Node.Parent; $null -ne $parent; $parent = $parent.Parent) {
        if ($parent -is [System.Management.Automation.Language.TryStatementAst] -and $null -ne $parent.Finally -and
            $parent.Finally.Extent.StartOffset -le $Node.Extent.StartOffset -and $Node.Extent.EndOffset -le $parent.Finally.Extent.EndOffset) { return $true }
    }
    $false
}

function Get-ForbiddenPatternFinding {
    <#
    .SYNOPSIS
        The forbidden patterns of one PowerShell file, as {Line, Rule} records. The rule names the pattern and never quotes the file.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject[]])]
    param([Parameter(Mandatory)][string]$Path)

    $parseErrors = $null
    $tree = [System.Management.Automation.Language.Parser]::ParseFile($Path, [ref]$null, [ref]$parseErrors)
    if (@($parseErrors).Count -gt 0) { throw [System.FormatException]::new("The file does not parse and cannot be scanned: $Path") }

    $findings = [System.Collections.Generic.List[object]]::new()
    $fileName = [System.IO.Path]::GetFileName($Path)
    $commands = @($tree.FindAll({ param($node) $node -is [System.Management.Automation.Language.CommandAst] }, $true))
    $named = { param([string]$Name) @($commands | Where-Object { [string]::Equals($_.GetCommandName(), $Name, [System.StringComparison]::OrdinalIgnoreCase) }) }

    foreach ($command in (& $named 'Write-Host')) {
        $inFunction = $false
        for ($parent = $command.Parent; $null -ne $parent; $parent = $parent.Parent) {
            if ($parent -is [System.Management.Automation.Language.FunctionDefinitionAst]) { $inFunction = $true; break }
        }
        if ($inFunction -or $Path.EndsWith('.psm1', [System.StringComparison]::OrdinalIgnoreCase)) {
            $findings.Add([pscustomobject]@{ Line = $command.Extent.StartLineNumber; Rule = 'Write-Host in a library function' })
        }
    }

    foreach ($clause in @($tree.FindAll({ param($node) $node -is [System.Management.Automation.Language.CatchClauseAst] }, $true))) {
        if ($clause.Body.Statements.Count -eq 0) { $findings.Add([pscustomobject]@{ Line = $clause.Extent.StartLineNumber; Rule = 'empty catch block' }) }
    }

    $logging = @('Write-Host', 'Write-Output', 'Write-Verbose', 'Write-Debug', 'Write-Information', 'Write-Warning', 'Write-Error', 'Out-File', 'Add-Content', 'Set-Content', 'Tee-Object', 'Out-Host')
    foreach ($command in $commands) {
        $commandName = $command.GetCommandName()
        if ($null -eq $commandName -or $commandName -inotin $logging) { continue }
        $leaks = $false
        foreach ($element in @($command.CommandElements | Select-Object -Skip 1)) {
            foreach ($variable in @($element.FindAll({ param($node) $node -is [System.Management.Automation.Language.VariableExpressionAst] }, $true))) {
                if ($variable.VariablePath.UserPath -match '(?i)token|bearer|secret|password|apikey|accesskey') { $leaks = $true }
            }
            foreach ($string in @($element.FindAll({ param($node) $node -is [System.Management.Automation.Language.StringConstantExpressionAst] -or $node -is [System.Management.Automation.Language.ExpandableStringExpressionAst] }, $true))) {
                if ($string.Value -match '(?i)authorization:|\bbearer\s') { $leaks = $true }
            }
        }
        if ($leaks) { $findings.Add([pscustomobject]@{ Line = $command.Extent.StartLineNumber; Rule = "token written by $commandName (a log, an output or a file must never hold a token)" }) }
    }

    $requires = $tree.ScriptRequirements
    $floor = if ($null -ne $requires -and $null -ne $requires.RequiredPSVersion) { $requires.RequiredPSVersion } else { $null }
    foreach ($command in (& $named 'Test-Json')) {
        if ($null -eq $floor -or $floor -lt [version]'7.4') {
            $findings.Add([pscustomobject]@{ Line = $command.Extent.StartLineNumber; Rule = 'Test-Json in a file without #Requires -Version 7.4' })
        }
    }

    if ($fileName -imatch '\.Tests\.ps1\z' -or $Path -imatch 'provider-?suite') {
        foreach ($forbidden in @('Assert-MockCalled', 'Assert-VerifiableMock')) {
            foreach ($command in (& $named $forbidden)) { $findings.Add([pscustomobject]@{ Line = $command.Extent.StartLineNumber; Rule = "$forbidden (use Should -Invoke)" }) }
        }
        $mocks = @((& $named 'Mock') | ForEach-Object { [pscustomobject]@{ Ast = $_; Info = (Get-MockCallInfo -Command $_) } })
        foreach ($mock in @($mocks | Where-Object { $_.Info.Filtered })) {
            $safeDefault = @($mocks | Where-Object {
                    -not $_.Info.Filtered -and
                    [string]::Equals($_.Info.Command, $mock.Info.Command, [System.StringComparison]::OrdinalIgnoreCase) -and
                    [string]::Equals($_.Info.Module, $mock.Info.Module, [System.StringComparison]::OrdinalIgnoreCase) -and
                    $null -ne $_.Info.Body -and
                    @($_.Info.Body.FindAll({ param($node) $node -is [System.Management.Automation.Language.ThrowStatementAst] }, $true)).Count -gt 0
                })
            if ($safeDefault.Count -eq 0) {
                $findings.Add([pscustomobject]@{ Line = $mock.Ast.Extent.StartLineNumber; Rule = 'filtered Mock with no default Mock of the same command whose body throws' })
            }
        }
    }

    $findings.ToArray()
}

function Assert-NoForbiddenPatterns {
    <#
    .SYNOPSIS
        The pattern scan of every harness: fails when a PowerShell file holds a forbidden pattern.

    .DESCRIPTION
        Reads the syntax tree of each *.ps1 and *.psm1 file (a folder is searched recursively) and flags: Write-Host in a function of a
        script and anywhere in a module; an empty catch block; a token, bearer, secret, password or key variable, or an Authorization:
        or Bearer text, handed to a logging or file-writing command; a Test-Json call in a file without #Requires -Version 7.4; in every
        *.Tests.ps1 file and the provider suite, Assert-MockCalled and Assert-VerifiableMock, and a Mock with -ParameterFilter that has
        no default Mock of the same command (and module) whose body throws. It throws once with every finding as file:line and the rule, and never
        the text of the line. A path that does not exist, or a file that does not parse, is an error too.

    .PARAMETER Path
        Files and folders to scan.
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseSingularNouns', '')]
    [CmdletBinding()]
    param([Parameter(Mandatory)][string[]]$Path)

    $files = [System.Collections.Generic.List[string]]::new()
    foreach ($entry in $Path) {
        if (-not (Test-Path -LiteralPath $entry)) { throw [System.IO.FileNotFoundException]::new('The path to scan does not exist.', $entry) }
        $item = Get-Item -LiteralPath $entry
        if ($item.PSIsContainer) {
            foreach ($file in @(Get-ChildItem -LiteralPath $item.FullName -Recurse -File | Where-Object { $_.Extension -in @('.ps1', '.psm1') } | Sort-Object -Property FullName)) { $files.Add($file.FullName) }
        }
        else { $files.Add($item.FullName) }
    }

    $lines = [System.Collections.Generic.List[string]]::new()
    foreach ($file in $files) {
        foreach ($finding in @(Get-ForbiddenPatternFinding -Path $file)) { $lines.Add(('{0}:{1}: {2}' -f $file, $finding.Line, $finding.Rule)) }
    }
    if ($lines.Count -gt 0) {
        throw [System.InvalidOperationException]::new("Forbidden patterns were found ($($lines.Count)):`n  " + ($lines -join "`n  "))
    }
}
