#Requires -Version 7.4
#Requires -Modules Pester

# The host script MarsHostRestore.ps1 (Windows PowerShell 5.1 subset) and its one deletion code, Remove-ConnectStaging.
#
# The script is dot-sourced as a library of functions (its main block does not run when it is dot-sourced), so the guard, the remover and the Restore flow are called
# directly, with the vendor and network seams (the host facts, the credential source, the passphrase, the recovery, the upload) mocked: no test runs a vendor tool, and
# no test reaches Azure. The cases that need Windows path or link semantics carry the Windows tag and skip on other platforms; they run once in this process and once
# through a child powershell.exe (Windows PowerShell 5.1) where one exists, the Pester process building each tree (a non-elevated 5.1 session cannot create symbolic links).
# A symbolic-link case that cannot create a link skips with a recorded reason. Each case builds its own tree under $TestDrive, and its teardown removes the links that it
# made with the same non-recursive calls first, so a remover that fails cannot take a canary folder with it.

BeforeDiscovery {
    $script:OnWindows = [bool]$IsWindows
    $script:BadRunId = @(
        @{ Name = 'a dot-dot segment'; RunId = '..\sibling' }
        @{ Name = 'a dot-dot inside the shape'; RunId = 'dr-20261020-..\..\x' }
        @{ Name = 'a trailing line feed'; RunId = "dr-20261020-0a1b2c3d`n" }
        @{ Name = 'a leading space'; RunId = ' dr-20261020-0a1b2c3d' }
        @{ Name = 'upper case'; RunId = 'DR-20261020-0A1B2C3D' }
        @{ Name = 'upper-case hex only'; RunId = 'dr-20261020-0A1B2C3D' }
        @{ Name = 'Arabic-Indic digits'; RunId = ('dr-' + ((1..8 | ForEach-Object { [string][char](0x0660 + $_) }) -join '') + '-0a1b2c3d') }
        @{ Name = 'seven digits'; RunId = 'dr-2026102-0a1b2c3d' }
        @{ Name = 'nine digits'; RunId = 'dr-202610200-0a1b2c3d' }
        @{ Name = 'seven hex digits'; RunId = 'dr-20261020-0a1b2c3' }
        @{ Name = 'nine hex digits'; RunId = 'dr-20261020-0a1b2c3d4' }
        @{ Name = 'a wildcard'; RunId = 'dr-2026102*-0a1b2c3d' }
        @{ Name = 'a separator'; RunId = 'dr-20261020-0a1b2c3d\x' }
        @{ Name = 'a forward slash'; RunId = 'dr-20261020/0a1b2c3d' }
        @{ Name = 'a custom id that New-DrillRunId would pass through'; RunId = 'my-custom-run' }
        @{ Name = 'the empty text'; RunId = '' }
        @{ Name = 'a dot'; RunId = '.' }
        @{ Name = 'two dots'; RunId = '..' }
    )
    $script:Via = @(@{ Via = 'process' }, @{ Via = 'child' })
}

BeforeAll {
    $script:RepoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..' '..' '..')).Path
    . (Join-Path $script:RepoRoot 'tests' 'hybrid-connect' '_common.ps1')
    $script:ScriptPath = Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'lib' 'MarsHostRestore.ps1'
    $script:Run = 'dr-20261110-0a1b2c3d'
    $script:WindowsPowerShell = $(if ($IsWindows) { (Get-Command -Name powershell.exe -ErrorAction SilentlyContinue | Select-Object -First 1 -ExpandProperty Source) } else { $null })
    $script:Pwsh = Join-Path $PSHOME ($IsWindows ? 'pwsh.exe' : 'pwsh')
    . $script:ScriptPath
    $script:Link = [System.Collections.Generic.List[string]]::new()

    # Whether this account can create symbolic links; junctions need no right.
    $script:CanSymlink = $false
    if ($IsWindows) {
        $probe = Join-Path $TestDrive 'symlink-probe'
        $null = New-Item -ItemType Directory -Path $probe -Force
        try {
            $null = New-Item -ItemType SymbolicLink -Path (Join-Path $probe 'link') -Target (Join-Path $probe 'target-that-need-not-exist')
            $script:CanSymlink = $true
            [System.IO.File]::Delete((Join-Path $probe 'link'))
        }
        catch { $script:CanSymlink = $false }
    }

    function New-Tree {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
        param([Parameter(Mandatory)][string]$Name)
        $tree = Join-Path $TestDrive $Name
        $root = Join-Path $tree 'root'
        $folder = Join-Path $root $script:Run
        $sibling = Join-Path $tree 'sibling'
        $null = New-Item -ItemType Directory -Path $folder, $sibling -Force
        [System.IO.File]::WriteAllText((Join-Path $sibling 'canary.txt'), 'canary-content-of-the-sibling')
        $null = New-Item -ItemType Directory -Path (Join-Path $sibling 'nested') -Force
        [System.IO.File]::WriteAllText((Join-Path $sibling 'nested' 'nested-canary.txt'), 'canary-content-of-the-nested-file')
        [pscustomobject]@{ Tree = $tree; Root = $root; Folder = $folder; Sibling = $sibling }
    }

    function New-TestLink {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
        param([Parameter(Mandatory)][ValidateSet('Junction', 'SymbolicLink')][string]$Type, [Parameter(Mandatory)][string]$Path, [Parameter(Mandatory)][string]$Target)
        $null = New-Item -ItemType $Type -Path $Path -Target $Target
        $script:Link.Add($Path)
    }

    function Remove-TestLink {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
        param([Parameter(Mandatory)][string]$Path)
        try {
            $attributes = [System.IO.File]::GetAttributes($Path)
            if (($attributes -band [System.IO.FileAttributes]::Directory) -ne 0) { [System.IO.Directory]::Delete($Path) } else { [System.IO.File]::Delete($Path) }
        }
        catch { $null = $_ }
    }

    function Get-TreeFingerprint {
        param([Parameter(Mandatory)][string]$Path)
        # The prefix length is taken before the pipeline: a mocked Get-ChildItem has a parameter named Path that would shadow this one inside the stages.
        $prefixLength = $Path.Length
        @(Get-ChildItem -LiteralPath $Path -Recurse -Force -ErrorAction SilentlyContinue | Where-Object { -not $_.Attributes.HasFlag([System.IO.FileAttributes]::ReparsePoint) } | ForEach-Object {
                $content = $(if ($_.PSIsContainer) { 'dir' } else { [System.IO.File]::ReadAllText($_.FullName) })
                '{0}|{1}' -f $_.FullName.Substring($prefixLength), $content
            } | Sort-Object)
    }

    # Runs the one remover either in this process or through a child powershell.exe running the script in Cleanup mode.
    function Invoke-Remover {
        param([Parameter(Mandatory)][string]$Via, [AllowEmptyString()][string]$Root, [AllowEmptyString()][string]$RunId, [switch]$DryRun)
        if ($Via -ceq 'process') {
            try {
                $result = $(if ($DryRun) { Remove-ConnectStaging -StagingRoot $Root -RunId $RunId -WhatIf } else { Remove-ConnectStaging -StagingRoot $Root -RunId $RunId })
                return [pscustomobject]@{ Refused = $false; Message = ''; Removed = [bool]$result.stagingRemoved; Remaining = $result.stagingRemaining }
            }
            catch { return [pscustomobject]@{ Refused = $_.Exception.Message.StartsWith('staging-path-refused', [System.StringComparison]::Ordinal); Message = $_.Exception.Message; Removed = $null; Remaining = $null } }
        }
        $arguments = @('-NoProfile', '-NonInteractive', '-ExecutionPolicy', 'Bypass', '-File', $script:ScriptPath, '-Mode', 'Cleanup', '-RunId', $RunId, '-StagingRoot', $Root)
        if ($DryRun) { $arguments += '-WhatIf' }
        $text = @(& $script:WindowsPowerShell @arguments 2>&1 | ForEach-Object { [string]$_ })
        $code = $LASTEXITCODE
        $json = @($text | Where-Object { $_.StartsWith('{', [System.StringComparison]::Ordinal) } | Select-Object -Last 1)
        if ($code -eq 0 -and $json.Count -gt 0) {
            $parsed = $json[0] | ConvertFrom-Json
            return [pscustomobject]@{ Refused = $false; Message = ''; Removed = [bool]$parsed.stagingRemoved; Remaining = $parsed.stagingRemaining }
        }
        [pscustomobject]@{ Refused = (($text -join "`n") -match 'staging-path-refused'); Message = ($text -join "`n"); Removed = $null; Remaining = $null }
    }

    function Skip-WithoutChild {
        param([Parameter(Mandatory)][string]$Via)
        if ($Via -ceq 'child' -and [string]::IsNullOrEmpty($script:WindowsPowerShell)) { Set-ItResult -Skipped -Because 'no powershell.exe (Windows PowerShell 5.1) on this machine'; return $true }
        $false
    }
}

Describe 'the source of the host script' {

    BeforeAll {
        $script:Text = [System.IO.File]::ReadAllText($script:ScriptPath)
        $script:ParseError = $null
        $script:Ast = [System.Management.Automation.Language.Parser]::ParseInput($script:Text, [ref]$null, [ref]$script:ParseError)
        $script:Command = @($script:Ast.FindAll({ param($node) $node -is [System.Management.Automation.Language.CommandAst] }, $true))
        $script:FunctionAst = @($script:Ast.FindAll({ param($node) $node -is [System.Management.Automation.Language.FunctionDefinitionAst] }, $true))
        function Get-Enclosing {
            param([Parameter(Mandatory)][System.Management.Automation.Language.Ast]$Node)
            $parent = $Node.Parent
            while ($null -ne $parent) {
                if ($parent -is [System.Management.Automation.Language.FunctionDefinitionAst]) { return $parent.Name }
                $parent = $parent.Parent
            }
            ''
        }
    }

    It 'parses without an error, and asks for Windows PowerShell 5.1' {
        @($script:ParseError).Count | Should -Be 0
        $script:Text | Should -Match '(?m)^#Requires -Version 5\.1\s*$'
    }

    It 'stays in the Windows PowerShell 5.1 subset: no ternary, null-coalescing, null-conditional or pipeline-chain node in its syntax tree' {
        $offenders = @($script:Ast.FindAll({
                    param($node)
                    $name = $node.GetType().Name
                    $name -in @('TernaryExpressionAst', 'PipelineChainAst', 'NullConditionalMemberAccessAst', 'NullConditionalIndexExpressionAst') -or
                    ($node -is [System.Management.Automation.Language.BinaryExpressionAst] -and [string]$node.Operator -eq 'QuestionQuestion') -or
                    ($node -is [System.Management.Automation.Language.AssignmentStatementAst] -and [string]$node.Operator -eq 'QuestionQuestionEquals')
                }, $true))
        $offenders.Count | Should -Be 0
    }

    It 'uses no Join-Path with more than two segments, no IsPathFullyQualified and no $IsWindows: none of them exists in Windows PowerShell 5.1' {
        $script:Text | Should -Not -Match 'IsPathFullyQualified'
        $script:Text | Should -Not -Match '\$IsWindows'
        foreach ($command in $script:Command) {
            if ($command.GetCommandName() -ceq 'Join-Path') { @($command.CommandElements).Count | Should -BeLessOrEqual 3 }
        }
    }

    It 'has the three modes and the documented staging root as the default of -StagingRoot' {
        $parameters = @($script:Ast.ParamBlock.Parameters)
        $mode = @($parameters | Where-Object { $_.Name.VariablePath.UserPath -ceq 'Mode' })[0]
        $set = @($mode.Attributes | Where-Object { $_.TypeName.Name -ceq 'ValidateSet' })[0]
        @($set.PositionalArguments | ForEach-Object { $_.Value }) | Should -Be @('Check', 'Restore', 'Cleanup')
        $root = @($parameters | Where-Object { $_.Name.VariablePath.UserPath -ceq 'StagingRoot' })[0]
        $default = [string]$root.DefaultValue.Value
        $default | Should -BeExactly 'C:\ProgramData\ForgeConnect\restore-staging'
        $default.EndsWith('\') | Should -BeFalse
        [System.IO.Path]::GetPathRoot($default).TrimEnd('\') | Should -Not -BeExactly $default
    }

    It 'has no deletion command but the one remover: no Remove-Item or alias of it, and no method call named Delete on an object' {
        foreach ($command in $script:Command) {
            $name = [string]$command.GetCommandName()
            @('Remove-Item', 'ri', 'rm', 'del', 'erase', 'rd', 'rmdir') | Should -Not -Contain $name
        }
        $instanceDelete = @($script:Ast.FindAll({ param($node) $node -is [System.Management.Automation.Language.InvokeMemberExpressionAst] -and -not $node.Static -and [string]$node.Member.Value -ceq 'Delete' }, $true))
        $instanceDelete.Count | Should -Be 0
    }

    It 'has the argument -Recurse on no command but Get-ChildItem' {
        $with = @($script:Command | Where-Object { @($_.CommandElements | Where-Object { $_ -is [System.Management.Automation.Language.CommandParameterAst] -and $_.ParameterName.Length -ge 3 -and 'Recurse'.StartsWith($_.ParameterName, [System.StringComparison]::OrdinalIgnoreCase) }).Count -gt 0 })
        $with.Count | Should -BeGreaterThan 0
        foreach ($command in $with) { $command.GetCommandName() | Should -BeExactly 'Get-ChildItem' }
    }

    It 'calls [System.IO.File]::Delete and [System.IO.Directory]::Delete only inside Remove-ConnectStaging, and the directory call never with $true' {
        $static = @($script:Ast.FindAll({ param($node) $node -is [System.Management.Automation.Language.InvokeMemberExpressionAst] -and $node.Static -and [string]$node.Member.Value -ceq 'Delete' }, $true))
        $static.Count | Should -BeGreaterThan 0
        foreach ($call in $static) {
            Get-Enclosing -Node $call | Should -BeExactly 'Remove-ConnectStaging'
            $type = $call.Expression.TypeName.FullName
            @('System.IO.File', 'System.IO.Directory') | Should -Contain $type
            if ($type -ceq 'System.IO.Directory') {
                @($call.Arguments).Count | Should -BeLessOrEqual 2
                if (@($call.Arguments).Count -eq 2) { $call.Arguments[1].Extent.Text | Should -BeExactly '$false' }
            }
            else { @($call.Arguments).Count | Should -Be 1 }
        }
    }

    It 'has no SAS and no account key anywhere: AzCopy signs in with Microsoft Entra' {
        foreach ($pattern in @('sig=', 'sv=20', 'SharedAccessSignature', 'AccountKey', 'DefaultEndpointsProtocol', '\?se=', 'sas-token')) { $script:Text | Should -Not -Match $pattern }
    }

    It 'writes no passphrase or credential anywhere: no Export-Clixml, ConvertFrom-SecureString, Out-File, Set-Content, Add-Content, event-log or telemetry call, and no Write-Host' {
        $banned = @('Export-Clixml', 'ConvertFrom-SecureString', 'Out-File', 'Set-Content', 'Add-Content', 'Write-EventLog', 'New-WinEvent', 'Write-Host', 'Start-Transcript', 'Set-PSDebug', 'Send-ValidationTelemetry')
        foreach ($command in $script:Command) { $banned | Should -Not -Contain ([string]$command.GetCommandName()) }
        $script:Text | Should -Not -Match 'TrackEvent|ApplicationInsights|Write-Information'
    }

    It 'puts no passphrase, credential, token or secret variable on the command line of azcopy, the one external program' {
        $external = @($script:Command | Where-Object { [string]$_.GetCommandName() -ceq 'azcopy' -or $_.InvocationOperator -eq [System.Management.Automation.Language.TokenKind]::Ampersand })
        $azcopy = @($external | Where-Object { $_.CommandElements[0].Extent.Text -ceq 'azcopy' })
        $azcopy.Count | Should -Be 1
        $variables = @($azcopy[0].FindAll({ param($node) $node -is [System.Management.Automation.Language.VariableExpressionAst] }, $true) | ForEach-Object { $_.VariablePath.UserPath })
        $variables.Count | Should -BeGreaterThan 0
        foreach ($name in $variables) { $name | Should -Not -Match '(?i)pass|cred|secret|token|key|pin' }
    }

    It 'holds no GUID literal (the 7E gate reads every script of the pipeline)' {
        $script:Text | Should -Not -Match '[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}'
    }

    It 'defines the one remover and the guard as functions, and Remove-ConnectStaging is the only function that deletes' {
        $names = @($script:FunctionAst | ForEach-Object { $_.Name })
        $names | Should -Contain 'Remove-ConnectStaging'
        $names | Should -Contain 'Get-ConnectStagingFolder'
        $deleters = @($script:FunctionAst | Where-Object { $_.Body.Extent.Text -cmatch '\]::Delete\(' } | ForEach-Object { $_.Name })
        $deleters | Should -Be @('Remove-ConnectStaging')
    }

    It 'runs the link rules of the guard first: in Invoke-ConnectHostRestore at the top of the function, before the -WhatIf return, the host facts and the first file operation, and in Remove-ConnectStaging before its walk' {
        $isGuard = { param($node) $node -is [System.Management.Automation.Language.CommandAst] -and [string]$node.GetCommandName() -ceq 'Get-ConnectStagingLinkState' }
        $restore = @($script:FunctionAst | Where-Object { $_.Name -ceq 'Invoke-ConnectHostRestore' })[0]
        $guard = @($restore.FindAll($isGuard, $true))
        $guard.Count | Should -Be 2 -Because 'one call at the top of the function and one right before the staging folder is created'
        $conditional = @('IfStatementAst', 'TryStatementAst', 'TrapStatementAst', 'ForEachStatementAst', 'ForStatementAst', 'WhileStatementAst', 'DoWhileStatementAst', 'DoUntilStatementAst', 'SwitchStatementAst', 'ScriptBlockExpressionAst')
        for ($parent = $guard[0].Parent; $null -ne $parent -and -not [object]::ReferenceEquals($parent, $restore.Body); $parent = $parent.Parent) { $conditional | Should -Not -Contain $parent.GetType().Name }
        $later = @($restore.FindAll({ param($node) ($node -is [System.Management.Automation.Language.CommandAst] -and [string]$node.GetCommandName() -ceq 'Get-ConnectHostFact') -or
                    ($node -is [System.Management.Automation.Language.InvokeMemberExpressionAst] -and $node.Static -and [string]$node.Member.Value -ceq 'CreateDirectory') -or
                    ($node -is [System.Management.Automation.Language.VariableExpressionAst] -and $node.VariablePath.UserPath -ceq 'WhatIfPreference') }, $true))
        $later.Count | Should -BeGreaterOrEqual 3
        foreach ($node in $later) { $guard[0].Extent.StartOffset | Should -BeLessThan $node.Extent.StartOffset -Because $node.Extent.Text }
        $remover = @($script:FunctionAst | Where-Object { $_.Name -ceq 'Remove-ConnectStaging' })[0]
        $removerGuard = @($remover.FindAll($isGuard, $true))
        $removerGuard.Count | Should -Be 1
        $walk = @($remover.FindAll({ param($node) $node -is [System.Management.Automation.Language.CommandAst] -and [string]$node.GetCommandName() -ceq 'Get-ConnectStagingListing' }, $true))
        $walk.Count | Should -BeGreaterThan 0
        $removerGuard[0].Extent.StartOffset | Should -BeLessThan $walk[0].Extent.StartOffset
    }

    It 'runs the link rules of the guard a second time right before the staging folder is created: after the passphrase is read, as the statement just before CreateDirectory, and a refusal of the guard is never turned into a result' {
        $isGuard = { param($node) $node -is [System.Management.Automation.Language.CommandAst] -and [string]$node.GetCommandName() -ceq 'Get-ConnectStagingLinkState' }
        $restore = @($script:FunctionAst | Where-Object { $_.Name -ceq 'Invoke-ConnectHostRestore' })[0]
        $guard = @($restore.FindAll($isGuard, $true))
        $guard.Count | Should -Be 2
        $passphrase = @($restore.FindAll({ param($node) $node -is [System.Management.Automation.Language.CommandAst] -and [string]$node.GetCommandName() -ceq 'Get-ConnectPassphrase' }, $true))
        $passphrase.Count | Should -Be 1
        $create = @($restore.FindAll({ param($node) $node -is [System.Management.Automation.Language.InvokeMemberExpressionAst] -and $node.Static -and [string]$node.Member.Value -ceq 'CreateDirectory' }, $true))
        $create.Count | Should -Be 1
        $guard[1].Extent.StartOffset | Should -BeGreaterThan $passphrase[0].Extent.EndOffset -Because 'the passphrase is read over the network: the check has to come after it'
        $guard[1].Extent.EndOffset | Should -BeLessThan $create[0].Extent.StartOffset
        # The statement that holds the second call is followed, in the same block, by the statement that holds CreateDirectory.
        $statement = $guard[1]
        while ($null -ne $statement.Parent -and $statement.Parent -isnot [System.Management.Automation.Language.StatementBlockAst] -and $statement.Parent -isnot [System.Management.Automation.Language.NamedBlockAst]) { $statement = $statement.Parent }
        $siblings = @($statement.Parent.Statements)
        $position = [array]::IndexOf($siblings, $statement)
        $position | Should -BeGreaterOrEqual 0
        $next = $siblings[$position + 1]
        $next.Extent.StartOffset | Should -BeLessOrEqual $create[0].Extent.StartOffset
        $next.Extent.EndOffset | Should -BeGreaterOrEqual $create[0].Extent.EndOffset
        # The try that holds it hands a refusal of the guard on: its catch throws again for that error id before it turns anything into a failed result.
        $try = @($restore.FindAll({ param($node) $node -is [System.Management.Automation.Language.TryStatementAst] -and $null -ne $node.Finally }, $true))
        $try.Count | Should -Be 1
        $catch = $try[0].CatchClauses[0]
        $rethrow = @($catch.Body.FindAll({ param($node) $node -is [System.Management.Automation.Language.ThrowStatementAst] -and $null -eq $node.Pipeline }, $true))
        $rethrow.Count | Should -Be 1
        $catch.Body.Statements[0].Extent.Text | Should -Match 'staging-path-refused'
    }
}

Describe 'the guard refuses a run id of the wrong shape before any file operation, on every platform' {

    It 'refuses <Name> with a message that starts staging-path-refused, and touches nothing' -ForEach $script:BadRunId {
        $tree = Join-Path $TestDrive 'bad-run-id'
        $null = New-Item -ItemType Directory -Path $tree -Force
        $before = @(Get-ChildItem -LiteralPath $TestDrive -Recurse -Force | ForEach-Object { $_.FullName })
        $thrown = $null
        try { $null = Get-ConnectStagingFolder -StagingRoot (Join-Path $tree 'root') -RunId $RunId } catch { $thrown = $_ }
        $thrown | Should -Not -BeNullOrEmpty
        $thrown.Exception.Message | Should -Match '^staging-path-refused'
        $thrown.FullyQualifiedErrorId | Should -BeExactly 'staging-path-refused'
        $after = @(Get-ChildItem -LiteralPath $TestDrive -Recurse -Force | ForEach-Object { $_.FullName })
        $after | Should -Be $before
    }

    It 'refuses <Name> in the remover too, before any file operation' -ForEach $script:BadRunId {
        $tree = Join-Path $TestDrive 'bad-run-id-remover'
        $null = New-Item -ItemType Directory -Path (Join-Path $tree 'root') -Force
        { Remove-ConnectStaging -StagingRoot (Join-Path $tree 'root') -RunId $RunId } | Should -Throw 'staging-path-refused*'
    }

    It 'refuses a null run id' {
        { Get-ConnectStagingFolder -StagingRoot 'C:\x\root' -RunId $null } | Should -Throw 'staging-path-refused*'
    }
}

Describe 'the guard on a Windows path' -Tag 'Windows' {

    It 'accepts exactly <StagingRoot>\<RunId> and returns that folder' -Skip:(-not $script:OnWindows) {
        Get-ConnectStagingFolder -StagingRoot 'C:\ProgramData\ForgeConnect\restore-staging' -RunId $script:Run | Should -BeExactly ('C:\ProgramData\ForgeConnect\restore-staging\' + $script:Run)
        Get-ConnectStagingFolder -StagingRoot '\\server\share\forge' -RunId $script:Run | Should -BeExactly ('\\server\share\forge\' + $script:Run)
    }

    It 'refuses the root <Root> before any file operation' -Skip:(-not $script:OnWindows) -ForEach @(
        @{ Root = '' }
        @{ Root = 'restore-staging' }
        @{ Root = '.\restore-staging' }
        @{ Root = 'C:\x\root\' }
        @{ Root = 'C:\x\root/' }
        @{ Root = 'C:/x/root' }
        @{ Root = 'C:\x\\root' }
        @{ Root = 'C:\x\root\..\outside' }
        @{ Root = 'C:\x\.\root' }
        @{ Root = 'C:\' }
        @{ Root = 'C:' }
        @{ Root = '\\server\share' }
        @{ Root = '\\?\C:\x\root' }
        @{ Root = '\\.\C:\x\root' }
        @{ Root = 'c:\X\root\..\..\X\root' }
    ) {
        { Get-ConnectStagingFolder -StagingRoot $Root -RunId $script:Run } | Should -Throw 'staging-path-refused*'
    }

    It 'gives the reason of each rule: <Root>' -Skip:(-not $script:OnWindows) -ForEach @(
        @{ Root = 'C:\x\root\'; Reason = 'trailing-separator' }
        @{ Root = 'C:\'; Reason = 'trailing-separator' }
        @{ Root = '\\?\C:\x'; Reason = 'device-path' }
        @{ Root = '\\server\share'; Reason = 'drive-or-share-root' }
        @{ Root = 'C:\x\root\..\outside'; Reason = 'root-not-normalized' }
        @{ Root = 'rel\root'; Reason = 'root-not-normalized' }
        @{ Root = 'C:\x\root<nul>'; Reason = 'path-unresolvable' }
        @{ Root = ''; Reason = 'root-empty' }
    ) {
        $verdict = Get-ConnectStagingFolderOrReason -StagingRoot $Root.Replace('<nul>', [string][char]0) -RunId $script:Run
        $verdict.Reason | Should -BeExactly $Reason
        $verdict.Folder | Should -BeNullOrEmpty
    }
}

Describe 'Remove-ConnectStaging must fail safe: links are removed as links, a bad path is refused' -Tag 'Windows' {

    AfterEach {
        foreach ($path in @($script:Link.ToArray() | Sort-Object -Property { $_.Length } -Descending)) { Remove-TestLink -Path $path }
        $script:Link.Clear()
    }

    It 'removes a junction inside the staging folder as itself: the sibling and both canaries survive (<Via>)' -Skip:(-not $script:OnWindows) -ForEach $script:Via {
        if (Skip-WithoutChild -Via $Via) { return }
        $t = New-Tree -Name "junction-$Via"
        [System.IO.File]::WriteAllText((Join-Path $t.Folder 'plain.txt'), 'plain')
        New-TestLink -Type Junction -Path (Join-Path $t.Folder 'link-to-sibling') -Target $t.Sibling
        $siblingBefore = Get-TreeFingerprint -Path $t.Sibling
        $outcome = Invoke-Remover -Via $Via -Root $t.Root -RunId $script:Run
        $outcome.Refused | Should -BeFalse -Because $outcome.Message
        $outcome.Removed | Should -BeTrue
        $outcome.Remaining | Should -Be 0
        Test-Path -LiteralPath $t.Folder | Should -BeFalse
        Test-Path -LiteralPath (Join-Path $t.Sibling 'canary.txt') | Should -BeTrue
        Test-Path -LiteralPath (Join-Path $t.Sibling 'nested' 'nested-canary.txt') | Should -BeTrue
        Get-TreeFingerprint -Path $t.Sibling | Should -Be $siblingBefore
    }

    It 'removes a junction that points back at the root as itself and changes nothing outside the staging folder (<Via>)' -Skip:(-not $script:OnWindows) -ForEach $script:Via {
        if (Skip-WithoutChild -Via $Via) { return }
        $t = New-Tree -Name "loop-$Via"
        New-TestLink -Type Junction -Path (Join-Path $t.Folder 'link-to-root') -Target $t.Root
        $before = Get-TreeFingerprint -Path $t.Tree
        $outcome = Invoke-Remover -Via $Via -Root $t.Root -RunId $script:Run
        $outcome.Refused | Should -BeFalse -Because $outcome.Message
        $outcome.Removed | Should -BeTrue
        Test-Path -LiteralPath $t.Folder | Should -BeFalse
        Test-Path -LiteralPath $t.Root | Should -BeTrue
        $expected = @($before | Where-Object { -not $_.StartsWith('\root\' + $script:Run, [System.StringComparison]::OrdinalIgnoreCase) })
        Get-TreeFingerprint -Path $t.Tree | Should -Be $expected
    }

    It 'removes a dangling junction as itself (<Via>)' -Skip:(-not $script:OnWindows) -ForEach $script:Via {
        if (Skip-WithoutChild -Via $Via) { return }
        $t = New-Tree -Name "dangling-$Via"
        $gone = Join-Path $t.Tree 'will-be-gone'
        $null = New-Item -ItemType Directory -Path $gone
        New-TestLink -Type Junction -Path (Join-Path $t.Folder 'dangling') -Target $gone
        [System.IO.Directory]::Delete($gone)
        $outcome = Invoke-Remover -Via $Via -Root $t.Root -RunId $script:Run
        $outcome.Refused | Should -BeFalse -Because $outcome.Message
        $outcome.Removed | Should -BeTrue
        $outcome.Remaining | Should -Be 0
        Test-Path -LiteralPath $t.Folder | Should -BeFalse
    }

    It 'removes a symbolic link to a file and a symbolic link to a directory as links: their targets and the content survive (<Via>)' -Skip:(-not $script:OnWindows) -ForEach $script:Via {
        if (Skip-WithoutChild -Via $Via) { return }
        if (-not $script:CanSymlink) { Set-ItResult -Skipped -Because 'this account cannot create symbolic links (no elevation and no developer mode)'; return }
        $t = New-Tree -Name "symlink-$Via"
        New-TestLink -Type SymbolicLink -Path (Join-Path $t.Folder 'file-link') -Target (Join-Path $t.Sibling 'canary.txt')
        New-TestLink -Type SymbolicLink -Path (Join-Path $t.Folder 'dir-link') -Target $t.Sibling
        $siblingBefore = Get-TreeFingerprint -Path $t.Sibling
        $outcome = Invoke-Remover -Via $Via -Root $t.Root -RunId $script:Run
        $outcome.Refused | Should -BeFalse -Because $outcome.Message
        $outcome.Removed | Should -BeTrue
        $outcome.Remaining | Should -Be 0
        [System.IO.File]::ReadAllText((Join-Path $t.Sibling 'canary.txt')) | Should -BeExactly 'canary-content-of-the-sibling'
        Get-TreeFingerprint -Path $t.Sibling | Should -Be $siblingBefore
    }

    It 'refuses a root of <Case> before any file operation: nothing is created or deleted and the canary folder is intact (<Via>)' -Skip:(-not $script:OnWindows) -ForEach @(
        @{ Case = 'the form <tree>\root\..\outside'; Via = 'process'; Kind = 'dotdot' }
        @{ Case = 'the form <tree>\root\..\outside'; Via = 'child'; Kind = 'dotdot' }
        @{ Case = 'a relative path'; Via = 'process'; Kind = 'relative' }
        @{ Case = 'a trailing separator'; Via = 'process'; Kind = 'trailing' }
        @{ Case = 'a trailing separator'; Via = 'child'; Kind = 'trailing' }
        @{ Case = 'forward slashes'; Via = 'process'; Kind = 'forward' }
        @{ Case = 'a doubled separator'; Via = 'process'; Kind = 'doubled' }
        @{ Case = 'a drive root'; Via = 'process'; Kind = 'drive' }
        @{ Case = 'a device path'; Via = 'process'; Kind = 'device' }
        @{ Case = 'a device path'; Via = 'child'; Kind = 'device' }
    ) {
        if (Skip-WithoutChild -Via $Via) { return }
        $t = New-Tree -Name "outside-$Kind-$Via"
        $outside = Join-Path $t.Tree 'outside'
        $canaryFolder = Join-Path $outside $script:Run
        $null = New-Item -ItemType Directory -Path $canaryFolder -Force
        [System.IO.File]::WriteAllText((Join-Path $canaryFolder 'canary.txt'), 'must-survive')
        $root = switch ($Kind) {
            'dotdot' { $t.Tree + '\root\..\outside' }
            'relative' { 'outside' }
            'trailing' { $outside + '\' }
            'forward' { $outside.Replace('\', '/') }
            'doubled' { $t.Tree + '\\outside' }
            'drive' { [System.IO.Path]::GetPathRoot($t.Tree) }
            'device' { '\\?\' + $outside }
        }
        $before = Get-TreeFingerprint -Path $t.Tree
        $outcome = Invoke-Remover -Via $Via -Root $root -RunId $script:Run
        $outcome.Refused | Should -BeTrue -Because $outcome.Message
        Test-Path -LiteralPath (Join-Path $canaryFolder 'canary.txt') | Should -BeTrue
        Get-TreeFingerprint -Path $t.Tree | Should -Be $before
    }

    It 'refuses a staging folder that is itself a junction, and the files of its target survive (<Via>)' -Skip:(-not $script:OnWindows) -ForEach $script:Via {
        if (Skip-WithoutChild -Via $Via) { return }
        $t = New-Tree -Name "folder-junction-$Via"
        [System.IO.Directory]::Delete($t.Folder)
        New-TestLink -Type Junction -Path $t.Folder -Target $t.Sibling
        $before = Get-TreeFingerprint -Path $t.Sibling
        $outcome = Invoke-Remover -Via $Via -Root $t.Root -RunId $script:Run
        $outcome.Refused | Should -BeTrue -Because $outcome.Message
        Get-TreeFingerprint -Path $t.Sibling | Should -Be $before
        Test-Path -LiteralPath (Join-Path $t.Sibling 'canary.txt') | Should -BeTrue
    }

    It 'refuses a StagingRoot that is a junction, and the files of its target survive (<Via>)' -Skip:(-not $script:OnWindows) -ForEach $script:Via {
        if (Skip-WithoutChild -Via $Via) { return }
        $t = New-Tree -Name "root-junction-$Via"
        $real = Join-Path $t.Tree 'real-root'
        $realFolder = Join-Path $real $script:Run
        $null = New-Item -ItemType Directory -Path $realFolder -Force
        [System.IO.File]::WriteAllText((Join-Path $realFolder 'canary.txt'), 'must-survive-behind-the-root-link')
        Remove-Item -LiteralPath $t.Root -Recurse -Force
        New-TestLink -Type Junction -Path $t.Root -Target $real
        $before = Get-TreeFingerprint -Path $real
        $outcome = Invoke-Remover -Via $Via -Root $t.Root -RunId $script:Run
        $outcome.Refused | Should -BeTrue -Because $outcome.Message
        Get-TreeFingerprint -Path $real | Should -Be $before
    }

    It 'removes a plain tree with nested folders and a read-only file completely, and leaves its sibling untouched (<Via>)' -Skip:(-not $script:OnWindows) -ForEach $script:Via {
        if (Skip-WithoutChild -Via $Via) { return }
        $t = New-Tree -Name "plain-$Via"
        $deep = Join-Path $t.Folder 'a' 'b' 'c'
        $null = New-Item -ItemType Directory -Path $deep -Force
        [System.IO.File]::WriteAllText((Join-Path $deep 'deep.txt'), 'deep')
        $readOnly = Join-Path $t.Folder 'a' 'readonly.txt'
        [System.IO.File]::WriteAllText($readOnly, 'read-only')
        [System.IO.File]::SetAttributes($readOnly, [System.IO.FileAttributes]::ReadOnly)
        $null = New-Item -ItemType Directory -Path (Join-Path $t.Folder 'empty') -Force
        $before = Get-TreeFingerprint -Path $t.Sibling
        $outcome = Invoke-Remover -Via $Via -Root $t.Root -RunId $script:Run
        $outcome.Refused | Should -BeFalse -Because $outcome.Message
        $outcome.Removed | Should -BeTrue
        $outcome.Remaining | Should -Be 0
        Test-Path -LiteralPath $t.Folder | Should -BeFalse
        Test-Path -LiteralPath $t.Root | Should -BeTrue
        Get-TreeFingerprint -Path $t.Sibling | Should -Be $before
    }

    It 'treats a folder that is not there as removed (<Via>)' -Skip:(-not $script:OnWindows) -ForEach $script:Via {
        if (Skip-WithoutChild -Via $Via) { return }
        $t = New-Tree -Name "absent-$Via"
        [System.IO.Directory]::Delete($t.Folder)
        $outcome = Invoke-Remover -Via $Via -Root $t.Root -RunId $script:Run
        $outcome.Refused | Should -BeFalse -Because $outcome.Message
        $outcome.Removed | Should -BeTrue
        $outcome.Remaining | Should -Be 0
    }

    It 'treats a root that is not there as removed (<Via>)' -Skip:(-not $script:OnWindows) -ForEach $script:Via {
        if (Skip-WithoutChild -Via $Via) { return }
        $t = New-Tree -Name "no-root-$Via"
        $outcome = Invoke-Remover -Via $Via -Root (Join-Path $t.Tree 'never-made') -RunId $script:Run
        $outcome.Refused | Should -BeFalse -Because $outcome.Message
        $outcome.Removed | Should -BeTrue
    }

    It 'removes everything else and reports stagingRemoved false with a remainder of at least 1 when one file is held open (<Via>)' -Skip:(-not $script:OnWindows) -ForEach $script:Via {
        if (Skip-WithoutChild -Via $Via) { return }
        $t = New-Tree -Name "locked-$Via"
        [System.IO.File]::WriteAllText((Join-Path $t.Folder 'free.txt'), 'free')
        $null = New-Item -ItemType Directory -Path (Join-Path $t.Folder 'sub') -Force
        [System.IO.File]::WriteAllText((Join-Path $t.Folder 'sub' 'free-too.txt'), 'free too')
        $lockedPath = Join-Path $t.Folder 'locked.txt'
        [System.IO.File]::WriteAllText($lockedPath, 'locked')
        $stream = [System.IO.File]::Open($lockedPath, [System.IO.FileMode]::Open, [System.IO.FileAccess]::ReadWrite, [System.IO.FileShare]::None)
        try { $outcome = Invoke-Remover -Via $Via -Root $t.Root -RunId $script:Run }
        finally { $stream.Dispose() }
        $outcome.Refused | Should -BeFalse -Because $outcome.Message
        $outcome.Removed | Should -BeFalse
        $outcome.Remaining | Should -BeGreaterOrEqual 1
        Test-Path -LiteralPath (Join-Path $t.Folder 'free.txt') | Should -BeFalse
        Test-Path -LiteralPath (Join-Path $t.Folder 'sub') | Should -BeFalse
        Test-Path -LiteralPath $lockedPath | Should -BeTrue
    }

    It 'removes nothing under -WhatIf, and runs the guard and the walk (<Via>)' -Skip:(-not $script:OnWindows) -ForEach $script:Via {
        if (Skip-WithoutChild -Via $Via) { return }
        $t = New-Tree -Name "whatif-$Via"
        [System.IO.File]::WriteAllText((Join-Path $t.Folder 'keep.txt'), 'keep')
        $before = Get-TreeFingerprint -Path $t.Tree
        $outcome = Invoke-Remover -Via $Via -Root $t.Root -RunId $script:Run -DryRun
        $outcome.Refused | Should -BeFalse -Because $outcome.Message
        $outcome.Removed | Should -BeFalse
        $outcome.Remaining | Should -BeGreaterOrEqual 1
        Get-TreeFingerprint -Path $t.Tree | Should -Be $before
        $refused = Invoke-Remover -Via $Via -Root ($t.Tree + '\root\..\root') -RunId $script:Run -DryRun
        $refused.Refused | Should -BeTrue
    }

    It 'keeps the staging folder, counts an error and reports stagingRemoved false when the folder has become a link since the guard (the last read, right before the folder is removed)' -Skip:(-not $script:OnWindows) {
        $t = New-Tree -Name 'race'
        # The guard reads the root and the folder (two reads); the third read is the one right before the folder is removed: from there on the folder is a link.
        $script:ReparseRead = 0
        Mock Test-ConnectReparsePoint { $script:ReparseRead++; $script:ReparseRead -ge 3 }
        $outcome = Invoke-Remover -Via 'process' -Root $t.Root -RunId $script:Run
        $outcome.Refused | Should -BeFalse -Because $outcome.Message
        $outcome.Removed | Should -BeFalse
        $outcome.Remaining | Should -BeGreaterOrEqual 1
        Test-Path -LiteralPath $t.Folder | Should -BeTrue
        Test-Path -LiteralPath (Join-Path $t.Sibling 'nested' 'nested-canary.txt') | Should -BeTrue
        $script:ReparseRead | Should -BeGreaterOrEqual 3
    }

    It 'removes nothing under -WhatIf, not even an empty staging folder (<Via>)' -Skip:(-not $script:OnWindows) -ForEach $script:Via {
        if (Skip-WithoutChild -Via $Via) { return }
        $t = New-Tree -Name "whatif-empty-$Via"
        $outcome = Invoke-Remover -Via $Via -Root $t.Root -RunId $script:Run -DryRun
        $outcome.Refused | Should -BeFalse -Because $outcome.Message
        $outcome.Removed | Should -BeFalse
        $outcome.Remaining | Should -BeGreaterOrEqual 1
        Test-Path -LiteralPath $t.Folder | Should -BeTrue
    }

    It 'removes hidden and system entries too, which only a listing with -Force shows (<Via>)' -Skip:(-not $script:OnWindows) -ForEach $script:Via {
        if (Skip-WithoutChild -Via $Via) { return }
        $t = New-Tree -Name "hidden-$Via"
        $hiddenFile = Join-Path $t.Folder 'hidden.txt'
        [System.IO.File]::WriteAllText($hiddenFile, 'hidden')
        [System.IO.File]::SetAttributes($hiddenFile, [System.IO.FileAttributes]::Hidden)
        $hiddenFolder = Join-Path $t.Folder 'system-folder'
        $null = New-Item -ItemType Directory -Path $hiddenFolder -Force
        $inner = Join-Path $hiddenFolder 'inner.txt'
        [System.IO.File]::WriteAllText($inner, 'inner')
        [System.IO.File]::SetAttributes($inner, [System.IO.FileAttributes]::Hidden -bor [System.IO.FileAttributes]::System)
        [System.IO.File]::SetAttributes($hiddenFolder, [System.IO.FileAttributes]::Directory -bor [System.IO.FileAttributes]::Hidden -bor [System.IO.FileAttributes]::System)
        $outcome = Invoke-Remover -Via $Via -Root $t.Root -RunId $script:Run
        $outcome.Refused | Should -BeFalse -Because $outcome.Message
        $outcome.Removed | Should -BeTrue
        $outcome.Remaining | Should -Be 0
        Test-Path -LiteralPath $t.Folder | Should -BeFalse
    }
}

Describe 'the work list of the remover (pure string logic, on every platform)' {

    BeforeAll {
        function New-Entry {
            [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
            param([Parameter(Mandatory)][string]$Path, [string]$Kind = 'file')
            $attributes = switch ($Kind) {
                'file' { [System.IO.FileAttributes]::Archive }
                'dir' { [System.IO.FileAttributes]::Directory }
                'link-dir' { [System.IO.FileAttributes]::Directory -bor [System.IO.FileAttributes]::ReparsePoint }
                'link-file' { [System.IO.FileAttributes]::Archive -bor [System.IO.FileAttributes]::ReparsePoint }
            }
            [pscustomobject]@{ FullName = $Path; Attributes = $attributes }
        }
        $script:F = 'C:\r\dr-20261110-0a1b2c3d'
    }

    It 'drops every entry that lies under a listed reparse point, so the target of a link is never touched' {
        $listing = @(
            (New-Entry -Path "$($script:F)\link" -Kind 'link-dir')
            (New-Entry -Path "$($script:F)\link\inside.txt")
            (New-Entry -Path "$($script:F)\link\deeper" -Kind 'dir')
            (New-Entry -Path "$($script:F)\link\deeper\x.txt")
            (New-Entry -Path "$($script:F)\plain" -Kind 'dir')
            (New-Entry -Path "$($script:F)\plain\p.txt")
        )
        $work = Get-ConnectStagingWorkList -Listing $listing
        $work | Should -Contain "$($script:F)\link"
        $work | Should -Contain "$($script:F)\plain"
        $work | Should -Contain "$($script:F)\plain\p.txt"
        $work | Should -Not -Contain "$($script:F)\link\inside.txt"
        $work | Should -Not -Contain "$($script:F)\link\deeper"
        $work | Should -Not -Contain "$($script:F)\link\deeper\x.txt"
        @($work).Count | Should -Be 3
    }

    It 'compares the link path without regard to letter case, as Windows does, and only at a separator' {
        $listing = @(
            (New-Entry -Path "$($script:F)\Link" -Kind 'link-dir')
            (New-Entry -Path "$($script:F)\LINK\upper.txt")
            (New-Entry -Path "$($script:F)\linkage\kept.txt")
            (New-Entry -Path "$($script:F)\linkage" -Kind 'dir')
            (New-Entry -Path "$($script:F)\flink" -Kind 'link-file')
        )
        $work = Get-ConnectStagingWorkList -Listing $listing
        $work | Should -Not -Contain "$($script:F)\LINK\upper.txt"
        $work | Should -Contain "$($script:F)\linkage\kept.txt"
        $work | Should -Contain "$($script:F)\linkage"
        $work | Should -Contain "$($script:F)\flink"
        $work | Should -Contain "$($script:F)\Link"
    }

    It 'orders the entries deepest first, so a directory is emptied before it is removed' {
        $listing = @(
            (New-Entry -Path "$($script:F)\a" -Kind 'dir')
            (New-Entry -Path "$($script:F)\a\b" -Kind 'dir')
            (New-Entry -Path "$($script:F)\a\b\c" -Kind 'dir')
            (New-Entry -Path "$($script:F)\a\b\c\d.txt")
            (New-Entry -Path "$($script:F)\z.txt")
        )
        $work = Get-ConnectStagingWorkList -Listing $listing
        $work[0] | Should -BeExactly "$($script:F)\a\b\c\d.txt"
        $work[1] | Should -BeExactly "$($script:F)\a\b\c"
        $work[2] | Should -BeExactly "$($script:F)\a\b"
        @($work[3], $work[4]) | Should -Contain "$($script:F)\a"
    }

    It 'returns an empty list for an empty listing and for nothing, and never nothing at all' {
        $empty = Get-ConnectStagingWorkList -Listing @()
        ($empty -is [System.Array]) | Should -BeTrue
        $empty.Count | Should -Be 0
        $none = Get-ConnectStagingWorkList -Listing $null
        ($none -is [System.Array]) | Should -BeTrue
        $none.Count | Should -Be 0
    }

    It 'keeps a list of one entry as a list' {
        $one = Get-ConnectStagingWorkList -Listing @((New-Entry -Path "$($script:F)\only.txt"))
        ($one -is [System.Array]) | Should -BeTrue
        $one.Count | Should -Be 1
    }
}

Describe 'a stale listing cannot make the remover delete through a link' -Tag 'Windows' {

    AfterEach {
        foreach ($path in @($script:Link.ToArray() | Sort-Object -Property { $_.Length } -Descending)) { Remove-TestLink -Path $path }
        $script:Link.Clear()
    }

    It 'recognizes a path below a directory that is a junction, and a path below a plain directory is not below a link' -Skip:(-not $script:OnWindows) {
        $t = New-Tree -Name 'below-link'
        New-TestLink -Type Junction -Path (Join-Path $t.Folder 'victim') -Target $t.Sibling
        $null = New-Item -ItemType Directory -Path (Join-Path $t.Folder 'plain' 'deep') -Force
        Test-ConnectBelowLink -Path (Join-Path $t.Folder 'victim' 'canary.txt') -Folder $t.Folder | Should -BeTrue
        Test-ConnectBelowLink -Path (Join-Path $t.Folder 'victim' 'nested' 'nested-canary.txt') -Folder $t.Folder | Should -BeTrue
        Test-ConnectBelowLink -Path (Join-Path $t.Folder 'plain' 'deep') -Folder $t.Folder | Should -BeFalse
        Test-ConnectBelowLink -Path (Join-Path $t.Folder 'plain') -Folder $t.Folder | Should -BeFalse
    }

    It 'removes the junction as itself and leaves the canary of its target when the listing, made before the directory was swapped for a junction, names a file below it' -Skip:(-not $script:OnWindows) {
        $t = New-Tree -Name 'stale-listing'
        New-TestLink -Type Junction -Path (Join-Path $t.Folder 'victim') -Target $t.Sibling
        $script:StaleFolder = $t.Folder
        $script:StaleListing = @(
            [pscustomobject]@{ FullName = (Join-Path $t.Folder 'victim'); Attributes = [System.IO.FileAttributes]::Directory }
            [pscustomobject]@{ FullName = (Join-Path $t.Folder 'victim' 'canary.txt'); Attributes = [System.IO.FileAttributes]::Archive }
            [pscustomobject]@{ FullName = (Join-Path $t.Folder 'victim' 'nested' 'nested-canary.txt'); Attributes = [System.IO.FileAttributes]::Archive }
        )
        Mock Get-ConnectStagingListing { $script:StaleListing }
        $before = Get-TreeFingerprint -Path $t.Sibling
        $result = Remove-ConnectStaging -StagingRoot $t.Root -RunId $script:Run
        $result.errors | Should -BeGreaterOrEqual 1 -Because 'the two entries below the link were skipped'
        Get-TreeFingerprint -Path $t.Sibling | Should -Be $before
        Test-Path -LiteralPath (Join-Path $t.Sibling 'canary.txt') | Should -BeTrue
        Test-Path -LiteralPath (Join-Path $t.Sibling 'nested' 'nested-canary.txt') | Should -BeTrue
        Test-Path -LiteralPath (Join-Path $t.Folder 'victim') | Should -BeFalse -Because 'the junction itself is removed, as a link'
    }
}

Describe 'the script as a script' -Tag 'Windows' {

    It 'refuses a missing mode with a terminating error (<Via>)' -Skip:(-not $script:OnWindows) -ForEach $script:Via {
        if (Skip-WithoutChild -Via $Via) { return }
        $exe = $(if ($Via -ceq 'child') { $script:WindowsPowerShell } else { $script:Pwsh })
        $text = @(& $exe -NoProfile -NonInteractive -File $script:ScriptPath -RunId $script:Run 2>&1 | ForEach-Object { [string]$_ })
        $LASTEXITCODE | Should -Not -Be 0
        ($text -join "`n") | Should -Match 'staging-path-refused'
    }

    It 'prints one bounded JSON object in Check mode, with the facts of this host and no content of a file (<Via>)' -Skip:(-not $script:OnWindows) -ForEach $script:Via {
        if (Skip-WithoutChild -Via $Via) { return }
        $exe = $(if ($Via -ceq 'child') { $script:WindowsPowerShell } else { $script:Pwsh })
        $t = New-Tree -Name "check-$Via"
        $credential = Join-Path $t.Tree 'owner-vault-file.bin'
        $canary = New-ConnectCanary
        [System.IO.File]::WriteAllText($credential, $canary)
        $text = @(& $exe -NoProfile -NonInteractive -File $script:ScriptPath -Mode Check -RunId $script:Run -StagingRoot $t.Root -VaultFilePath $credential 2>&1 | ForEach-Object { [string]$_ })
        $LASTEXITCODE | Should -Be 0
        $joined = $text -join "`n"
        $joined.Length | Should -BeLessThan 1500
        $joined | Should -Not -Match ([regex]::Escape($canary))
        $result = ($text | Where-Object { $_.StartsWith('{') } | Select-Object -Last 1) | ConvertFrom-Json
        $result.mode | Should -BeExactly 'Check'
        $result.windows | Should -BeTrue
        $result.credentialSource | Should -BeExactly 'file'
        $result.credentialFileAgeDays | Should -Be 0
        Test-Path -LiteralPath $t.Folder | Should -BeTrue -Because 'Check creates nothing and removes nothing'
    }

    It 'reports the credential file of another age and no credential as none or interactive, and never reads it (<Via>)' -Skip:(-not $script:OnWindows) -ForEach $script:Via {
        if (Skip-WithoutChild -Via $Via) { return }
        $exe = $(if ($Via -ceq 'child') { $script:WindowsPowerShell } else { $script:Pwsh })
        $t = New-Tree -Name "check-age-$Via"
        $old = Join-Path $t.Tree 'old-vault-file.bin'
        [System.IO.File]::WriteAllText($old, 'x')
        [System.IO.File]::SetLastWriteTimeUtc($old, [datetime]::UtcNow.AddDays(-11))
        $text = @(& $exe -NoProfile -NonInteractive -File $script:ScriptPath -Mode Check -RunId $script:Run -StagingRoot $t.Root -VaultFilePath $old 2>&1 | ForEach-Object { [string]$_ })
        $result = ($text | Where-Object { $_.StartsWith('{') } | Select-Object -Last 1) | ConvertFrom-Json
        $result.credentialSource | Should -Not -BeExactly 'file'
        $result.credentialFileAgeDays | Should -BeGreaterOrEqual 10
    }

    It 'removes its own folder in Cleanup mode and prints stagingRemoved true (<Via>)' -Skip:(-not $script:OnWindows) -ForEach $script:Via {
        if (Skip-WithoutChild -Via $Via) { return }
        $exe = $(if ($Via -ceq 'child') { $script:WindowsPowerShell } else { $script:Pwsh })
        $t = New-Tree -Name "cleanup-$Via"
        [System.IO.File]::WriteAllText((Join-Path $t.Folder 'x.txt'), 'x')
        $text = @(& $exe -NoProfile -NonInteractive -File $script:ScriptPath -Mode Cleanup -RunId $script:Run -StagingRoot $t.Root 2>&1 | ForEach-Object { [string]$_ })
        $LASTEXITCODE | Should -Be 0
        $result = ($text | Where-Object { $_.StartsWith('{') } | Select-Object -Last 1) | ConvertFrom-Json
        $result.state | Should -BeExactly 'completed'
        $result.stagingRemoved | Should -BeTrue
        $result.stagingRemaining | Should -Be 0
        $result.stagingPath | Should -BeExactly $t.Folder
        Test-Path -LiteralPath $t.Folder | Should -BeFalse
    }
}

Describe 'the Restore mode, with the vendor and network seams mocked' -Tag 'Windows' {

    BeforeEach {
        $script:Canary = New-ConnectCanary -Kind 'jwt'
        $script:PassCanary = New-ConnectCanary -Kind 'account-key'
        $script:T = New-Tree -Name ('restore-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
        [System.IO.Directory]::Delete($script:T.Folder)
        $script:CredentialFile = Join-Path $script:T.Tree 'owner-vault-file.bin'
        [System.IO.File]::WriteAllText($script:CredentialFile, $script:Canary)
        $script:Calls = [System.Collections.Generic.List[string]]::new()
        Mock Get-ConnectHostFact { [pscustomobject]@{ windows = $true; serverCore = $false; agentPresent = $true; agentVersion = '2.0.9999.0' } }
        Mock Get-ConnectCredentialSource { [pscustomobject]@{ source = 'file'; fileAgeDays = 1 } }
        Mock Test-ConnectRecoveryMounted { $false }
        Mock Get-ConnectPassphrase { $secure = [System.Security.SecureString]::new(); foreach ($character in $script:PassCanary.ToCharArray()) { $secure.AppendChar($character) }; $secure }
        Mock Invoke-ConnectRecovery {
            $script:Calls.Add('recovery')
            [System.IO.File]::WriteAllText((Join-Path $Destination 'restored.txt'), 'restored content')
            $null = New-Item -ItemType Directory -Path (Join-Path $Destination 'sub') -Force
            [System.IO.File]::WriteAllText((Join-Path $Destination 'sub' 'more.txt'), 'more')
            [pscustomobject]@{ startedAt = [datetime]::UtcNow.AddMinutes(-2); completedAt = [datetime]::UtcNow.AddMinutes(-1) }
        }
        Mock Send-ConnectStaging { $script:Calls.Add('upload') }
    }

    It 'restores, uploads, counts and removes its staging folder: a completed result with ISO 8601 times and no remainder' -Skip:(-not $script:OnWindows) {
        $result = Invoke-ConnectHostRestore -RunId $script:Run -StagingRoot $script:T.Root -Item @('C:\data') -StorageAccountName 'sttwin01' -ContainerName 'restore-staging' -SecretUri 'https://vault.example.invalid/secrets/passphrase'
        $result['state'] | Should -BeExactly 'completed'
        $result['reason'] | Should -BeExactly ''
        $result['fileCount'] | Should -Be 2
        $result['bytes'] | Should -Be ('restored content'.Length + 'more'.Length)
        $result['stagingPath'] | Should -BeExactly $script:T.Folder
        $result['stagingRemoved'] | Should -BeTrue
        $result['stagingRemaining'] | Should -Be 0
        foreach ($name in @('jobStartedAt', 'jobCompletedAt', 'uploadCompletedAt')) { $result[$name] | Should -Match '^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}Z$' }
        $script:Calls.ToArray() | Should -Be @('recovery', 'upload')
        Test-Path -LiteralPath $script:T.Folder | Should -BeFalse
        Should -Invoke Invoke-ConnectRecovery -Times 1 -Exactly -ParameterFilter { $Destination -ceq $script:T.Folder -and -not $Alternate }
        Should -Invoke Send-ConnectStaging -Times 1 -Exactly
        (@($result.Keys | Sort-Object)) | Should -Be @('bytes', 'fileCount', 'jobCompletedAt', 'jobStartedAt', 'mode', 'reason', 'recoveryPointTime', 'stagingPath', 'stagingRemaining', 'stagingRemoved', 'state', 'uploadCompletedAt')
    }

    It 'never restores to the original location and never mounts a recovery volume: the destination is the staging folder, and the mount check runs before anything is created' -Skip:(-not $script:OnWindows) {
        $null = Invoke-ConnectHostRestore -RunId $script:Run -StagingRoot $script:T.Root -Item @('C:\data') -StorageAccountName 'sttwin01' -ContainerName 'restore-staging'
        Should -Invoke Test-ConnectRecoveryMounted -Times 1 -Exactly
        Should -Invoke Invoke-ConnectRecovery -Times 1 -Exactly -ParameterFilter { $Destination.StartsWith($script:T.Root + '\', [System.StringComparison]::Ordinal) }
    }

    It 'refuses to start while a recovery volume is mounted, before any file operation' -Skip:(-not $script:OnWindows) {
        Mock Test-ConnectRecoveryMounted { $true }
        $result = Invoke-ConnectHostRestore -RunId $script:Run -StagingRoot $script:T.Root -Item @('C:\data') -StorageAccountName 'sttwin01' -ContainerName 'restore-staging'
        $result['state'] | Should -BeExactly 'failed'
        $result['reason'] | Should -BeExactly 'recovery-mounted'
        $script:Calls.Count | Should -Be 0
        Test-Path -LiteralPath $script:T.Folder | Should -BeFalse
    }

    It 'answers unavailable(restore-host) for <Case>, before any file operation' -Skip:(-not $script:OnWindows) -ForEach @(
        @{ Case = 'a host that is not Windows'; Windows = $false; Core = $false; Agent = $true }
        @{ Case = 'Windows Server Core'; Windows = $true; Core = $true; Agent = $true }
        @{ Case = 'a host with no MARS agent'; Windows = $true; Core = $false; Agent = $false }
    ) {
        Mock Get-ConnectHostFact { [pscustomobject]@{ windows = $Windows; serverCore = $Core; agentPresent = $Agent; agentVersion = $null } }
        $result = Invoke-ConnectHostRestore -RunId $script:Run -StagingRoot $script:T.Root -Item @('C:\data') -StorageAccountName 'sttwin01' -ContainerName 'restore-staging'
        $result['state'] | Should -BeExactly 'unavailable'
        $result['reason'] | Should -BeExactly 'restore-host'
        $script:Calls.Count | Should -Be 0
        Test-Path -LiteralPath $script:T.Folder | Should -BeFalse
    }

    It 'answers unavailable(credential-unavailable) for an alternate-machine recovery with no credential, before any restore or file operation' -Skip:(-not $script:OnWindows) {
        Mock Get-ConnectCredentialSource { [pscustomobject]@{ source = 'none'; fileAgeDays = $null } }
        $result = Invoke-ConnectHostRestore -RunId $script:Run -StagingRoot $script:T.Root -Item @('C:\data') -SourceMachine 'another-machine' -StorageAccountName 'sttwin01' -ContainerName 'restore-staging' -VaultFilePath $script:CredentialFile
        $result['state'] | Should -BeExactly 'unavailable'
        $result['reason'] | Should -BeExactly 'credential-unavailable'
        $script:Calls.Count | Should -Be 0
        Should -Invoke Get-ConnectPassphrase -Times 0 -Exactly
        Test-Path -LiteralPath $script:T.Folder | Should -BeFalse
    }

    It 'goes on for an alternate-machine recovery that has a credential, and says so to the recovery seam' -Skip:(-not $script:OnWindows) {
        $result = Invoke-ConnectHostRestore -RunId $script:Run -StagingRoot $script:T.Root -Item @('C:\data') -SourceMachine 'another-machine' -StorageAccountName 'sttwin01' -ContainerName 'restore-staging' -VaultFilePath $script:CredentialFile
        $result['state'] | Should -BeExactly 'completed'
        Should -Invoke Invoke-ConnectRecovery -Times 1 -Exactly -ParameterFilter { $Alternate }
    }

    It 'does not ask for a credential for the machine whose backups are restored' -Skip:(-not $script:OnWindows) {
        $null = Invoke-ConnectHostRestore -RunId $script:Run -StagingRoot $script:T.Root -Item @('C:\data') -SourceMachine $env:COMPUTERNAME -StorageAccountName 'sttwin01' -ContainerName 'restore-staging'
        Should -Invoke Get-ConnectCredentialSource -Times 0 -Exactly
    }

    It 'turns a failed restore into a failed result with a generic reason, and still removes its staging folder in finally' -Skip:(-not $script:OnWindows) {
        Mock Invoke-ConnectRecovery {
            [System.IO.File]::WriteAllText((Join-Path $Destination 'partial.txt'), 'partial')
            throw ('the recovery failed and says ' + $script:PassCanary)
        }
        $result = Invoke-ConnectHostRestore -RunId $script:Run -StagingRoot $script:T.Root -Item @('C:\data') -StorageAccountName 'sttwin01' -ContainerName 'restore-staging'
        $result['state'] | Should -BeExactly 'failed'
        $result['reason'] | Should -BeExactly 'restore-failed'
        $result['stagingRemoved'] | Should -BeTrue
        $result['stagingRemaining'] | Should -Be 0
        Test-Path -LiteralPath $script:T.Folder | Should -BeFalse
        (ConvertTo-Json -InputObject $result -Compress) | Should -Not -Match ([regex]::Escape($script:PassCanary))
    }

    It 'keeps the reason of a failure that is one of the fixed tokens of the script' -Skip:(-not $script:OnWindows) {
        Mock Send-ConnectStaging { throw 'upload-failed' }
        $result = Invoke-ConnectHostRestore -RunId $script:Run -StagingRoot $script:T.Root -Item @('C:\data') -StorageAccountName 'sttwin01' -ContainerName 'restore-staging'
        $result['state'] | Should -BeExactly 'failed'
        $result['reason'] | Should -BeExactly 'upload-failed'
        $result['stagingRemoved'] | Should -BeTrue
    }

    It 'reports stagingRemoved false with a remainder when a file is held open at the end, and keeps the original outcome' -Skip:(-not $script:OnWindows) {
        $script:Held = $null
        Mock Invoke-ConnectRecovery {
            $path = Join-Path $Destination 'held.txt'
            [System.IO.File]::WriteAllText($path, 'held')
            $script:Held = [System.IO.File]::Open($path, [System.IO.FileMode]::Open, [System.IO.FileAccess]::ReadWrite, [System.IO.FileShare]::None)
            [pscustomobject]@{ startedAt = [datetime]::UtcNow; completedAt = [datetime]::UtcNow }
        }
        try { $result = Invoke-ConnectHostRestore -RunId $script:Run -StagingRoot $script:T.Root -Item @('C:\data') -StorageAccountName 'sttwin01' -ContainerName 'restore-staging' }
        finally { if ($null -ne $script:Held) { $script:Held.Dispose() } }
        $result['state'] | Should -BeExactly 'completed'
        $result['stagingRemoved'] | Should -BeFalse
        $result['stagingRemaining'] | Should -BeGreaterOrEqual 1
    }

    It 'reports stagingRemoved false with no remainder figure when the removal itself throws, and keeps the outcome of the restore' -Skip:(-not $script:OnWindows) {
        Mock Remove-ConnectStaging { throw 'the removal exploded' }
        $result = Invoke-ConnectHostRestore -RunId $script:Run -StagingRoot $script:T.Root -Item @('C:\data') -StorageAccountName 'sttwin01' -ContainerName 'restore-staging'
        $result['state'] | Should -BeExactly 'completed'
        $result['stagingRemoved'] | Should -BeFalse
        $result['stagingRemaining'] | Should -BeNullOrEmpty
        (ConvertTo-Json -InputObject $result -Compress) | Should -Not -Match 'exploded'
    }

    It 'refuses a run id of the wrong shape and a bad root before it creates anything' -Skip:(-not $script:OnWindows) {
        { Invoke-ConnectHostRestore -RunId '..\x' -StagingRoot $script:T.Root -Item @('C:\data') -StorageAccountName 'sttwin01' -ContainerName 'restore-staging' } | Should -Throw 'staging-path-refused*'
        { Invoke-ConnectHostRestore -RunId $script:Run -StagingRoot ($script:T.Root + '\') -Item @('C:\data') -StorageAccountName 'sttwin01' -ContainerName 'restore-staging' } | Should -Throw 'staging-path-refused*'
        $script:Calls.Count | Should -Be 0
    }

    It 'does nothing under -WhatIf: no seam is called and no folder is made' -Skip:(-not $script:OnWindows) {
        $result = Invoke-ConnectHostRestore -RunId $script:Run -StagingRoot $script:T.Root -Item @('C:\data') -StorageAccountName 'sttwin01' -ContainerName 'restore-staging' -WhatIf
        $result['state'] | Should -BeExactly 'whatif'
        $script:Calls.Count | Should -Be 0
        Should -Invoke Get-ConnectHostFact -Times 0 -Exactly
        Test-Path -LiteralPath $script:T.Folder | Should -BeFalse
    }

    It 'answers a restore with no items or no target with a failed result and creates nothing' -Skip:(-not $script:OnWindows) {
        $result = Invoke-ConnectHostRestore -RunId $script:Run -StagingRoot $script:T.Root -StorageAccountName 'sttwin01' -ContainerName 'restore-staging'
        $result['state'] | Should -BeExactly 'failed'
        $result['reason'] | Should -BeExactly 'restore-options'
        Test-Path -LiteralPath $script:T.Folder | Should -BeFalse
    }

    It 'answers a restore that lacks <Name> with the reason restore-options, calls no seam and creates nothing' -Skip:(-not $script:OnWindows) -ForEach @(
        @{ Name = 'an empty list of items'; Arguments = @{ Item = @(); StorageAccountName = 'sttwin01'; ContainerName = 'restore-staging' } }
        @{ Name = 'the storage account'; Arguments = @{ Item = @('C:\data'); ContainerName = 'restore-staging' } }
        @{ Name = 'the container'; Arguments = @{ Item = @('C:\data'); StorageAccountName = 'sttwin01' } }
    ) {
        $arguments = @{ RunId = $script:Run; StagingRoot = $script:T.Root } + $Arguments
        $result = Invoke-ConnectHostRestore @arguments
        $result['state'] | Should -BeExactly 'failed'
        $result['reason'] | Should -BeExactly 'restore-options'
        Test-Path -LiteralPath $script:T.Folder | Should -BeFalse
        $script:Calls.Count | Should -Be 0
    }

    It 'leaks no canary on any path: <Path>, with verbose and debug streams on and a transcript around the call' -Skip:(-not $script:OnWindows) -ForEach @(
        @{ Path = 'success' }
        @{ Path = 'credential-unavailable' }
        @{ Path = 'a failed restore' }
        @{ Path = 'a thrown exception' }
        @{ Path = 'whatif' }
    ) {
        switch ($Path) {
            'credential-unavailable' { Mock Get-ConnectCredentialSource { [pscustomobject]@{ source = 'none'; fileAgeDays = $null } } }
            'a failed restore' { Mock Invoke-ConnectRecovery { throw 'restore-failed' } }
            'a thrown exception' { Mock Invoke-ConnectRecovery { throw [System.InvalidOperationException]::new('boom') } }
            default { }
        }
        $transcript = Join-Path $script:T.Tree 'transcript.txt'
        $arguments = @{ RunId = $script:Run; StagingRoot = $script:T.Root; Item = @('C:\data'); StorageAccountName = 'sttwin01'; ContainerName = 'restore-staging'; VaultFilePath = $script:CredentialFile; SourceMachine = 'another-machine' }
        if ($Path -ceq 'whatif') { $arguments['WhatIf'] = $true }
        $VerbosePreference = 'Continue'
        $DebugPreference = 'Continue'
        Start-Transcript -LiteralPath $transcript -Force | Out-Null
        try { $captured = @(Invoke-ConnectHostRestore @arguments *>&1) }
        finally { Stop-Transcript | Out-Null; $VerbosePreference = 'SilentlyContinue'; $DebugPreference = 'SilentlyContinue' }
        $everything = (($captured | ForEach-Object { [string]$_ }) -join "`n") + "`n" + [System.IO.File]::ReadAllText($transcript)
        foreach ($canary in @($script:Canary, $script:PassCanary)) { $everything | Should -Not -Match ([regex]::Escape($canary)) }
        foreach ($file in @(Get-ChildItem -LiteralPath $script:T.Tree -Recurse -File -Force | Where-Object { $_.FullName -cne $script:CredentialFile })) {
            $text = [System.IO.File]::ReadAllText($file.FullName)
            foreach ($canary in @($script:Canary, $script:PassCanary)) { $text | Should -Not -Match ([regex]::Escape($canary)) }
        }
        [System.IO.File]::ReadAllText($script:CredentialFile) | Should -BeExactly $script:Canary -Because 'the vault file is used where it lies: never moved, rewritten or removed'
    }
}

Describe 'the link rules of the guard, over a mocked read of the link state (every platform)' {

    BeforeEach { $script:Read = [System.Collections.Generic.List[string]]::new() }

    It 'answers the link state of the root and then of the folder, and $null for what is not there' {
        Mock Test-ConnectReparsePoint { $script:Read.Add($Path); $false }
        $state = Get-ConnectStagingLinkState -StagingRoot 'C:\x\root' -Folder ('C:\x\root\' + $script:Run)
        $state.rootLink | Should -BeFalse
        $state.folderLink | Should -BeFalse
        $script:Read.ToArray() | Should -Be @('C:\x\root', ('C:\x\root\' + $script:Run))
        Mock Test-ConnectReparsePoint { $null }
        $absent = Get-ConnectStagingLinkState -StagingRoot 'C:\x\root' -Folder ('C:\x\root\' + $script:Run)
        $absent.rootLink | Should -BeNullOrEmpty
        $absent.folderLink | Should -BeNullOrEmpty
    }

    It 'refuses a root that is a link with root-is-reparse-point, and does not read the folder' {
        Mock Test-ConnectReparsePoint { $script:Read.Add($Path); $true }
        $thrown = $null
        try { $null = Get-ConnectStagingLinkState -StagingRoot 'C:\x\root' -Folder ('C:\x\root\' + $script:Run) } catch { $thrown = $_ }
        $thrown | Should -Not -BeNullOrEmpty
        $thrown.Exception.Message | Should -BeExactly 'staging-path-refused: root-is-reparse-point'
        $thrown.FullyQualifiedErrorId | Should -BeExactly 'staging-path-refused'
        $script:Read.ToArray() | Should -Be @('C:\x\root')
    }

    It 'refuses a folder that is a link with folder-is-reparse-point' {
        Mock Test-ConnectReparsePoint { $script:Read.Add($Path); $Path.EndsWith($script:Run) }
        $thrown = $null
        try { $null = Get-ConnectStagingLinkState -StagingRoot 'C:\x\root' -Folder ('C:\x\root\' + $script:Run) } catch { $thrown = $_ }
        $thrown | Should -Not -BeNullOrEmpty
        $thrown.Exception.Message | Should -BeExactly 'staging-path-refused: folder-is-reparse-point'
        $script:Read.Count | Should -Be 2
    }

    It 'refuses with path-unresolvable when the link state cannot be read' {
        Mock Test-ConnectReparsePoint { throw 'the attributes cannot be read' }
        $thrown = $null
        try { $null = Get-ConnectStagingLinkState -StagingRoot 'C:\x\root' -Folder ('C:\x\root\' + $script:Run) } catch { $thrown = $_ }
        $thrown | Should -Not -BeNullOrEmpty
        $thrown.Exception.Message | Should -BeExactly 'staging-path-refused: path-unresolvable'
    }
}

Describe 'a link on the staging root or on the run folder is refused by Restore and by Cleanup before anything is created or written' -Tag 'Windows' {

    BeforeEach {
        $script:T = New-Tree -Name ('links-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
        [System.IO.Directory]::Delete($script:T.Folder)
        $script:Calls = [System.Collections.Generic.List[string]]::new()
        Mock Get-ConnectHostFact { [pscustomobject]@{ windows = $true; serverCore = $false; agentPresent = $true; agentVersion = '2.0.9999.0' } }
        Mock Get-ConnectCredentialSource { [pscustomobject]@{ source = 'file'; fileAgeDays = 1 } }
        Mock Test-ConnectRecoveryMounted { $false }
        Mock Get-ConnectPassphrase { [System.Security.SecureString]::new() }
        Mock Invoke-ConnectRecovery {
            $script:Calls.Add('recovery')
            [System.IO.File]::WriteAllText((Join-Path $Destination 'restored.txt'), 'restored content')
            [pscustomobject]@{ startedAt = [datetime]::UtcNow.AddMinutes(-2); completedAt = [datetime]::UtcNow.AddMinutes(-1) }
        }
        Mock Send-ConnectStaging { $script:Calls.Add('upload') }
    }

    AfterEach {
        foreach ($path in @($script:Link.ToArray() | Sort-Object -Property { $_.Length } -Descending)) { Remove-TestLink -Path $path }
        $script:Link.Clear()
    }

    BeforeAll {
        # One call of a mode in this process, the way the script's main block makes it: a refusal is a terminating error, and what it returns is what the mode returned.
        function Invoke-InProcess {
            param([Parameter(Mandatory)][string]$Entry, [Parameter(Mandatory)][string]$Root, [switch]$DryRun)
            $outcome = [pscustomobject]@{ Thrown = $null; Result = $null }
            try {
                if ($Entry -ceq 'Restore') {
                    $arguments = @{ RunId = $script:Run; StagingRoot = $Root; Item = @('C:\data'); StorageAccountName = 'sttwin01'; ContainerName = 'restore-staging' }
                    if ($DryRun) { $arguments['WhatIf'] = $true }
                    $outcome.Result = Invoke-ConnectHostRestore @arguments
                }
                else { $outcome.Result = Invoke-ConnectHostCleanup -RunId $script:Run -StagingRoot $Root }
            }
            catch { $outcome.Thrown = $_ }
            $outcome
        }
    }

    It 'refuses a StagingRoot that is a junction: nothing is created, written or removed, and nothing reaches the target of the link (<Entry>)' -Skip:(-not $script:OnWindows) -ForEach @(@{ Entry = 'Restore' }, @{ Entry = 'Cleanup' }) {
        $real = Join-Path $script:T.Tree 'real-root'
        $null = New-Item -ItemType Directory -Path $real -Force
        [System.IO.File]::WriteAllText((Join-Path $real 'canary.txt'), 'must-survive-behind-the-root-link')
        [System.IO.Directory]::Delete($script:T.Root)
        New-TestLink -Type Junction -Path $script:T.Root -Target $real
        $before = Get-TreeFingerprint -Path $real
        $outcome = Invoke-InProcess -Entry $Entry -Root $script:T.Root
        $outcome.Thrown | Should -Not -BeNullOrEmpty -Because 'a link on the root ends the run'
        $outcome.Thrown.Exception.Message | Should -BeExactly 'staging-path-refused: root-is-reparse-point'
        $outcome.Thrown.FullyQualifiedErrorId | Should -BeExactly 'staging-path-refused'
        $outcome.Result | Should -BeNullOrEmpty
        Get-TreeFingerprint -Path $real | Should -Be $before
        Test-Path -LiteralPath (Join-Path $real $script:Run) | Should -BeFalse
        Test-Path -LiteralPath (Join-Path $real 'restored.txt') | Should -BeFalse
        $script:Calls.Count | Should -Be 0
        if ($Entry -ceq 'Restore') {
            Should -Invoke Get-ConnectHostFact -Times 0 -Exactly
            Should -Invoke Get-ConnectPassphrase -Times 0 -Exactly
        }
    }

    It 'refuses a run folder that is a junction: nothing is created, written or removed, and nothing reaches the target of the link (<Entry>)' -Skip:(-not $script:OnWindows) -ForEach @(@{ Entry = 'Restore' }, @{ Entry = 'Cleanup' }) {
        New-TestLink -Type Junction -Path $script:T.Folder -Target $script:T.Sibling
        $before = Get-TreeFingerprint -Path $script:T.Sibling
        $outcome = Invoke-InProcess -Entry $Entry -Root $script:T.Root
        $outcome.Thrown | Should -Not -BeNullOrEmpty -Because 'a link on the run folder ends the run'
        $outcome.Thrown.Exception.Message | Should -BeExactly 'staging-path-refused: folder-is-reparse-point'
        $outcome.Result | Should -BeNullOrEmpty
        Get-TreeFingerprint -Path $script:T.Sibling | Should -Be $before
        Test-Path -LiteralPath (Join-Path $script:T.Sibling 'restored.txt') | Should -BeFalse
        Test-Path -LiteralPath (Join-Path $script:T.Sibling 'canary.txt') | Should -BeTrue
        $script:Calls.Count | Should -Be 0
        if ($Entry -ceq 'Restore') { Should -Invoke Get-ConnectHostFact -Times 0 -Exactly }
    }

    It 'runs the link rules under -WhatIf too: a Restore that would write through a junction root is refused, not announced' -Skip:(-not $script:OnWindows) {
        $real = Join-Path $script:T.Tree 'real-root'
        $null = New-Item -ItemType Directory -Path $real -Force
        [System.IO.Directory]::Delete($script:T.Root)
        New-TestLink -Type Junction -Path $script:T.Root -Target $real
        $outcome = Invoke-InProcess -Entry 'Restore' -Root $script:T.Root -DryRun
        $outcome.Thrown | Should -Not -BeNullOrEmpty
        $outcome.Thrown.Exception.Message | Should -BeExactly 'staging-path-refused: root-is-reparse-point'
        $outcome.Result | Should -BeNullOrEmpty
        Test-Path -LiteralPath (Join-Path $real $script:Run) | Should -BeFalse
    }

    It 'still restores through a plain root: completed, the staging folder removed, and the sibling folder untouched' -Skip:(-not $script:OnWindows) {
        $before = Get-TreeFingerprint -Path $script:T.Sibling
        $outcome = Invoke-InProcess -Entry 'Restore' -Root $script:T.Root
        $outcome.Thrown | Should -BeNullOrEmpty -Because ([string]$outcome.Thrown)
        $outcome.Result['state'] | Should -BeExactly 'completed'
        $outcome.Result['stagingRemoved'] | Should -BeTrue
        $outcome.Result['stagingRemaining'] | Should -Be 0
        $script:Calls.ToArray() | Should -Be @('recovery', 'upload')
        Test-Path -LiteralPath $script:T.Folder | Should -BeFalse
        Get-TreeFingerprint -Path $script:T.Sibling | Should -Be $before
    }

    It 'refuses a <Where> that has become a link since the start check, right before the staging folder is created: the passphrase was read, nothing is created or written, and the refusal ends the run' -Skip:(-not $script:OnWindows) -ForEach @(
        @{ Where = 'root'; LinkAt = 3; Reason = 'root-is-reparse-point' }
        @{ Where = 'folder'; LinkAt = 4; Reason = 'folder-is-reparse-point' }
    ) {
        # The start check reads the root and then the folder (two reads, neither a link). The check right before CreateDirectory reads them again: from the read LinkAt on, the answer is a link.
        $script:Reads = 0
        $script:LinkAt = $LinkAt
        $script:ReadPaths = [System.Collections.Generic.List[string]]::new()
        Mock Test-ConnectReparsePoint { $script:Reads++; $script:ReadPaths.Add($Path); $script:Reads -ge $script:LinkAt }
        $outcome = Invoke-InProcess -Entry 'Restore' -Root $script:T.Root
        $outcome.Thrown | Should -Not -BeNullOrEmpty -Because 'a link that appears after the start check ends the run too'
        $outcome.Thrown.Exception.Message | Should -BeExactly ('staging-path-refused: ' + $Reason)
        $outcome.Thrown.FullyQualifiedErrorId | Should -BeExactly 'staging-path-refused'
        $outcome.Result | Should -BeNullOrEmpty
        $script:Reads | Should -Be $LinkAt
        # Each check reads the root and then the run folder, so the second check reads the root (third read) and then the folder (fourth), and not one of them twice.
        $expectedPaths = @($script:T.Root, $script:T.Folder, $script:T.Root, $script:T.Folder)
        @($script:ReadPaths) | Should -Be @($expectedPaths[0..($LinkAt - 1)])
        Should -Invoke Get-ConnectPassphrase -Times 1 -Exactly
        Should -Invoke Invoke-ConnectRecovery -Times 0 -Exactly
        $script:Calls.Count | Should -Be 0
        Test-Path -LiteralPath $script:T.Folder | Should -BeFalse
    }

    It 'refuses a root that is swapped for a junction while the passphrase is being read: nothing reaches the target of the link' -Skip:(-not $script:OnWindows) {
        $real = Join-Path $script:T.Tree 'real-root'
        $null = New-Item -ItemType Directory -Path $real -Force
        [System.IO.File]::WriteAllText((Join-Path $real 'canary.txt'), 'must-survive-behind-the-swapped-root')
        $script:SwapRoot = $script:T.Root
        $script:SwapTarget = $real
        Mock Get-ConnectPassphrase {
            [System.IO.Directory]::Delete($script:SwapRoot)
            New-TestLink -Type Junction -Path $script:SwapRoot -Target $script:SwapTarget
            [System.Security.SecureString]::new()
        }
        $before = Get-TreeFingerprint -Path $real
        $outcome = Invoke-InProcess -Entry 'Restore' -Root $script:T.Root
        $outcome.Thrown | Should -Not -BeNullOrEmpty -Because 'the root became a junction after the start check'
        $outcome.Thrown.Exception.Message | Should -BeExactly 'staging-path-refused: root-is-reparse-point'
        $outcome.Result | Should -BeNullOrEmpty
        Get-TreeFingerprint -Path $real | Should -Be $before
        Test-Path -LiteralPath (Join-Path $real $script:Run) | Should -BeFalse
        Test-Path -LiteralPath (Join-Path $real 'restored.txt') | Should -BeFalse
        $script:Calls.Count | Should -Be 0
    }

    It 'refuses a link on the root or on the run folder in a child Windows PowerShell 5.1 too, with no result printed and the target untouched (<Entry>, a link on the <Where>)' -Skip:(-not $script:OnWindows) -ForEach @(
        @{ Entry = 'Restore'; Where = 'root' }
        @{ Entry = 'Restore'; Where = 'folder' }
        @{ Entry = 'Cleanup'; Where = 'root' }
        @{ Entry = 'Cleanup'; Where = 'folder' }
    ) {
        if (Skip-WithoutChild -Via 'child') { return }
        $real = Join-Path $script:T.Tree 'real-root'
        if ($Where -ceq 'root') {
            $null = New-Item -ItemType Directory -Path $real -Force
            [System.IO.File]::WriteAllText((Join-Path $real 'canary.txt'), 'must-survive-behind-the-root-link')
            [System.IO.Directory]::Delete($script:T.Root)
            New-TestLink -Type Junction -Path $script:T.Root -Target $real
            $watched = $real
        }
        else {
            New-TestLink -Type Junction -Path $script:T.Folder -Target $script:T.Sibling
            $watched = $script:T.Sibling
        }
        $before = Get-TreeFingerprint -Path $watched
        $arguments = @('-NoProfile', '-NonInteractive', '-ExecutionPolicy', 'Bypass', '-File', $script:ScriptPath, '-Mode', $Entry, '-RunId', $script:Run, '-StagingRoot', $script:T.Root)
        if ($Entry -ceq 'Restore') { $arguments += @('-Item', 'C:\data', '-StorageAccountName', 'sttwin01', '-ContainerName', 'restore-staging') }
        $text = @(& $script:WindowsPowerShell @arguments 2>&1 | ForEach-Object { [string]$_ })
        $LASTEXITCODE | Should -Not -Be 0 -Because ($text -join ' ')
        # The child's host may wrap a long error line anywhere, so the lines are joined with nothing between them and the blanks are dropped before the message is looked for.
        (($text -join '') -replace '\s', '') | Should -Match ('staging-path-refused:{0}-is-reparse-point' -f $Where)
        @($text | Where-Object { $_.StartsWith('{', [System.StringComparison]::Ordinal) }) | Should -HaveCount 0 -Because 'a refused run prints no result'
        Get-TreeFingerprint -Path $watched | Should -Be $before
        Test-Path -LiteralPath (Join-Path $watched $script:Run) | Should -BeFalse
    }
}

Describe 'the vendor-facing functions of the host script, over stubs of the agent cmdlets, AzCopy, Get-Volume and the identity endpoint' {

    BeforeAll {
        $script:ExitBefore = Get-ExitCodeState
        $script:LoginBefore = $env:AZCOPY_AUTO_LOGIN_TYPE
        # The agent cmdlets are on no machine of the group, and Get-Volume and azcopy are not everywhere, so stubs of the same names stand in: the logic of the script is under test,
        # the parameters of the agent are not verified. Each stub records what it was given.
        function Get-OBAlternateBackupServer { param([Alias('VaultCredentials')]$Vault) $script:OB.Add([pscustomobject]@{ Cmdlet = 'Get-OBAlternateBackupServer'; Argument = $Vault }); 'alternate-server' }
        function Get-OBRecoverableSource { param($Server) $script:OB.Add([pscustomobject]@{ Cmdlet = 'Get-OBRecoverableSource'; Argument = $Server }); @('first-source', 'second-source') }
        function Get-OBRecoverableItem {
            param($Source, $RecoverableItem)
            if ($PSBoundParameters.ContainsKey('Source')) {
                $script:OB.Add([pscustomobject]@{ Cmdlet = 'Get-OBRecoverableItem'; Argument = $Source })
                return $script:Points
            }
            $script:OB.Add([pscustomobject]@{ Cmdlet = 'Get-OBRecoverableItem'; Argument = $RecoverableItem })
            $script:Contents
        }
        function New-OBRecoveryOption {
            [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
            param($DestinationPath, $OverwriteType)
            $script:OB.Add([pscustomobject]@{ Cmdlet = 'New-OBRecoveryOption'; Argument = "$DestinationPath|$OverwriteType" })
            'the-option'
        }
        function Start-OBRecovery {
            [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
            param($RecoverableItem, $RecoveryOption, [System.Security.SecureString]$EncryptionPassphrase)
            $script:OB.Add([pscustomobject]@{ Cmdlet = 'Start-OBRecovery'; Argument = @($RecoverableItem, $RecoveryOption, $EncryptionPassphrase) })
        }
        function Get-Volume { [CmdletBinding()] param() $script:Volumes }
        function azcopy {
            $script:Azcopy.Add(@($args))
            Set-Variable -Name LASTEXITCODE -Scope Global -Value $script:AzcopyExit
        }
    }

    AfterAll {
        Restore-ExitCodeState -State $script:ExitBefore
        $env:AZCOPY_AUTO_LOGIN_TYPE = $script:LoginBefore
    }

    BeforeEach {
        $script:OB = [System.Collections.Generic.List[object]]::new()
        $script:Azcopy = [System.Collections.Generic.List[object]]::new()
        $script:Rest = [System.Collections.Generic.List[object]]::new()
        $script:AzcopyExit = 0
        $script:Volumes = @()
        $script:Points = @(
            [pscustomobject]@{ Name = 'p-old'; PointInTime = [datetime]::new(2026, 11, 6, 1, 0, 0, [System.DateTimeKind]::Utc) }
            [pscustomobject]@{ Name = 'p-new'; PointInTime = [datetime]::new(2026, 11, 8, 1, 0, 0, [System.DateTimeKind]::Utc) }
            [pscustomobject]@{ Name = 'p-mid'; PointInTime = [datetime]::new(2026, 11, 7, 1, 0, 0, [System.DateTimeKind]::Utc) }
        )
        $script:Contents = @(
            [pscustomobject]@{ ItemNameFriendly = 'D:\Data\Reports'; Id = 'c-reports' }
            [pscustomobject]@{ ItemNameFriendly = 'E:\Other'; Id = 'c-other' }
        )
        $script:Secure = [System.Security.SecureString]::new()
        foreach ($character in 'a-passphrase-canary'.ToCharArray()) { $script:Secure.AppendChar($character) }
        Mock Import-Module { }
    }

    It 'restores the item of the newest recovery point into the folder with the Skip option and the passphrase, from the first source, with no alternate server' {
        $job = Invoke-ConnectRecovery -Item @('D:\Data\Reports') -RecoveryPointTime '' -Destination 'C:\staging\run' -Passphrase $script:Secure -VaultFilePath ''
        $job.completedAt | Should -BeGreaterOrEqual $job.startedAt
        $call = $script:OB.ToArray()
        (@($call | ForEach-Object { $_.Cmdlet }) -join ',') | Should -BeExactly 'Get-OBRecoverableSource,Get-OBRecoverableItem,Get-OBRecoverableItem,New-OBRecoveryOption,Start-OBRecovery'
        $call[0].Argument | Should -BeNullOrEmpty
        $call[1].Argument | Should -BeExactly 'first-source'
        $call[2].Argument.Name | Should -BeExactly 'p-new'
        $call[3].Argument | Should -BeExactly 'C:\staging\run|Skip'
        $call[4].Argument[0].Id | Should -BeExactly 'c-reports'
        $call[4].Argument[1] | Should -BeExactly 'the-option'
        [object]::ReferenceEquals($call[4].Argument[2], $script:Secure) | Should -BeTrue
        Should -Invoke Import-Module -Times 1 -Exactly -ParameterFilter { $Name -ceq 'MSOnlineBackup' }
    }

    It 'asks for the alternate backup server of the vault credential file only for an alternate-machine recovery that names the file' {
        $null = Invoke-ConnectRecovery -Item @('D:\Data\Reports') -RecoveryPointTime '' -Destination 'C:\s' -Passphrase $script:Secure -VaultFilePath 'C:\vault\owner.vaultcredentials' -Alternate
        $first = $script:OB.ToArray()
        $first[0].Cmdlet | Should -BeExactly 'Get-OBAlternateBackupServer'
        $first[0].Argument | Should -BeExactly 'C:\vault\owner.vaultcredentials'
        $first[1].Cmdlet | Should -BeExactly 'Get-OBRecoverableSource'
        $first[1].Argument | Should -BeExactly 'alternate-server'
        $script:OB.Clear()
        $null = Invoke-ConnectRecovery -Item @('D:\Data\Reports') -RecoveryPointTime '' -Destination 'C:\s' -Passphrase $script:Secure -VaultFilePath 'C:\vault\owner.vaultcredentials'
        @($script:OB | Where-Object { $_.Cmdlet -ceq 'Get-OBAlternateBackupServer' }) | Should -HaveCount 0
        $script:OB.Clear()
        $null = Invoke-ConnectRecovery -Item @('D:\Data\Reports') -RecoveryPointTime '' -Destination 'C:\s' -Passphrase $script:Secure -VaultFilePath '' -Alternate
        @($script:OB | Where-Object { $_.Cmdlet -ceq 'Get-OBAlternateBackupServer' }) | Should -HaveCount 0
    }

    It 'restores the recovery point that is exactly at the requested time, and says recovery-point-not-found when no point is, or the source holds none' {
        $null = Invoke-ConnectRecovery -Item @('D:\Data\Reports') -RecoveryPointTime '2026-11-07T01:00:00Z' -Destination 'C:\s' -Passphrase $script:Secure -VaultFilePath ''
        @($script:OB | Where-Object { $_.Cmdlet -ceq 'Get-OBRecoverableItem' })[1].Argument.Name | Should -BeExactly 'p-mid'
        { Invoke-ConnectRecovery -Item @('D:\Data\Reports') -RecoveryPointTime '2026-11-07T01:00:01Z' -Destination 'C:\s' -Passphrase $script:Secure -VaultFilePath '' } | Should -Throw 'recovery-point-not-found'
        $script:Points = @()
        { Invoke-ConnectRecovery -Item @('D:\Data\Reports') -RecoveryPointTime '' -Destination 'C:\s' -Passphrase $script:Secure -VaultFilePath '' } | Should -Throw 'recovery-point-not-found'
    }

    It 'restores every item in turn, matching an item by the start of its friendly name, and says recovery-item-not-found for one that the point does not hold' {
        $null = Invoke-ConnectRecovery -Item @('D:\Data\Reports', 'E:\Oth') -RecoveryPointTime '' -Destination 'C:\s' -Passphrase $script:Secure -VaultFilePath ''
        (@($script:OB | Where-Object { $_.Cmdlet -ceq 'Start-OBRecovery' } | ForEach-Object { $_.Argument[0].Id }) -join ',') | Should -BeExactly 'c-reports,c-other'
        $script:OB.Clear()
        { Invoke-ConnectRecovery -Item @('Z:\missing') -RecoveryPointTime '' -Destination 'C:\s' -Passphrase $script:Secure -VaultFilePath '' } | Should -Throw 'recovery-item-not-found'
        @($script:OB | Where-Object { $_.Cmdlet -ceq 'Start-OBRecovery' }) | Should -HaveCount 0
    }

    It 'copies the folder to the container with AzCopy, never with a SAS, signs in with the managed identity only when asked and keeps a login type that is set, and throws upload-failed for a failed copy' {
        try {
            $env:AZCOPY_AUTO_LOGIN_TYPE = $null
            Send-ConnectStaging -Folder 'C:\staging\run' -Account 'sttwin01' -Container 'restore-run'
            $script:Azcopy | Should -HaveCount 1
            ($script:Azcopy[0] -join ' ') | Should -BeExactly 'copy C:\staging\run\* https://sttwin01.blob.core.windows.net/restore-run --recursive --output-level essential'
            ($script:Azcopy[0] -join ' ') | Should -Not -Match 'sig=|sv='
            $env:AZCOPY_AUTO_LOGIN_TYPE | Should -BeNullOrEmpty
            Send-ConnectStaging -Folder 'C:\staging\run' -Account 'sttwin01' -Container 'restore-run' -UseManagedIdentity
            $env:AZCOPY_AUTO_LOGIN_TYPE | Should -BeExactly 'MSI'
            $env:AZCOPY_AUTO_LOGIN_TYPE = 'DEVICE'
            Send-ConnectStaging -Folder 'C:\staging\run' -Account 'sttwin01' -Container 'restore-run' -UseManagedIdentity
            $env:AZCOPY_AUTO_LOGIN_TYPE | Should -BeExactly 'DEVICE'
            $script:AzcopyExit = 1
            { Send-ConnectStaging -Folder 'C:\staging\run' -Account 'sttwin01' -Container 'restore-run' } | Should -Throw 'upload-failed'
        }
        finally { $env:AZCOPY_AUTO_LOGIN_TYPE = $script:LoginBefore }
    }

    It 'reads the passphrase from the secret URI with the token of the identity endpoint and returns it read-only; with no URI it asks the owner' {
        $secretValue = 'secret-value-' + [guid]::NewGuid().ToString('N')
        $script:SecretValue = $secretValue
        Mock Invoke-RestMethod {
            $script:Rest.Add([pscustomobject]@{ Uri = $Uri; Headers = $Headers })
            if ($Uri -like 'http://169.254.169.254/*') { return [pscustomobject]@{ access_token = 'token-canary' } }
            [pscustomobject]@{ value = $script:SecretValue }
        }
        Mock Read-Host { $script:Secure }
        $secure = Get-ConnectPassphrase -SecretUri 'https://kv-forge-test.vault.azure.net/secrets/mars-passphrase'
        $script:Rest | Should -HaveCount 2
        $script:Rest[0].Uri | Should -Match '^http://169\.254\.169\.254/metadata/identity/oauth2/token\?api-version=\d{4}-\d{2}-\d{2}&resource=https%3A%2F%2Fvault\.azure\.net$'
        $script:Rest[0].Headers['Metadata'] | Should -BeExactly 'true'
        $script:Rest[1].Uri | Should -Match '^https://kv-forge-test\.vault\.azure\.net/secrets/mars-passphrase\?api-version=\d{4}-\d{2}-\d{2}$'
        $script:Rest[1].Headers['Authorization'] | Should -BeExactly 'Bearer token-canary'
        $secure | Should -BeOfType ([System.Security.SecureString])
        $secure.IsReadOnly() | Should -BeTrue
        $secure.Length | Should -Be $secretValue.Length
        Should -Invoke Read-Host -Times 0 -Exactly
        $typed = Get-ConnectPassphrase -SecretUri ''
        [object]::ReferenceEquals($typed, $script:Secure) | Should -BeTrue
        Should -Invoke Read-Host -Times 1 -Exactly -ParameterFilter { $AsSecureString.IsPresent }
        $script:Rest | Should -HaveCount 2
    }

    It 'says that a recovery volume is mounted only when a volume carries the label of the agent' {
        $script:Volumes = @([pscustomobject]@{ FileSystemLabel = 'System' }, [pscustomobject]@{ FileSystemLabel = '' })
        Test-ConnectRecoveryMounted | Should -BeFalse
        $script:Volumes = @()
        Test-ConnectRecoveryMounted | Should -BeFalse
        $script:Volumes = @([pscustomobject]@{ FileSystemLabel = 'System' }, [pscustomobject]@{ FileSystemLabel = 'Microsoft Azure Backup 2026-11-08' })
        Test-ConnectRecoveryMounted | Should -BeTrue
    }

    It 'counts the files of the staging folder, hidden ones included, and their bytes' {
        $folder = Join-Path $TestDrive 'stat'
        $null = New-Item -ItemType Directory -Path (Join-Path $folder 'sub') -Force
        [System.IO.File]::WriteAllText((Join-Path $folder 'a.txt'), 'abc')
        [System.IO.File]::WriteAllText((Join-Path $folder 'sub' 'b.txt'), 'abcde')
        $hidden = Join-Path $folder 'h.txt'
        [System.IO.File]::WriteAllText($hidden, 'abcdefg')
        [System.IO.File]::SetAttributes($hidden, [System.IO.FileAttributes]::Hidden)
        $stat = Get-ConnectStagingStat -Folder $folder
        $stat.count | Should -Be 3
        $stat.bytes | Should -Be 15
    }

    It 'accepts a vault credential file of exactly the age limit and not one a day older, and reports the age in whole days' {
        $file = Join-Path $TestDrive 'vault-age.bin'
        [System.IO.File]::WriteAllText($file, 'x')
        [System.IO.File]::SetLastWriteTimeUtc($file, [datetime]::UtcNow.AddDays(-10).AddMinutes(-5))
        $atLimit = Get-ConnectCredentialSource -VaultFilePath $file
        $atLimit.source | Should -BeExactly 'file'
        $atLimit.fileAgeDays | Should -Be 10
        [System.IO.File]::SetLastWriteTimeUtc($file, [datetime]::UtcNow.AddDays(-11).AddMinutes(-5))
        $older = Get-ConnectCredentialSource -VaultFilePath $file
        $older.source | Should -Not -BeExactly 'file'
        $older.fileAgeDays | Should -Be 11
        $missing = Get-ConnectCredentialSource -VaultFilePath (Join-Path $TestDrive 'no-such-file.bin')
        $missing.source | Should -Not -BeExactly 'file'
        $missing.fileAgeDays | Should -BeNullOrEmpty
        (Get-ConnectCredentialSource -VaultFilePath '').source | Should -Not -BeExactly 'file'
    }

    It 'keeps a failure reason only when it is one of the fixed tokens: <Name>' -ForEach @(
        @{ Name = 'a token'; Message = 'upload-failed'; Expected = 'upload-failed' }
        @{ Name = 'a token of 64 characters'; Message = ('a' * 64); Expected = ('a' * 64) }
        @{ Name = 'a token of 65 characters'; Message = ('a' * 65); Expected = 'restore-failed' }
        @{ Name = 'upper case'; Message = 'Upload-Failed'; Expected = 'restore-failed' }
        @{ Name = 'a trailing line feed'; Message = "upload-failed`n"; Expected = 'restore-failed' }
        @{ Name = 'text with a path'; Message = 'Access to the path C:\secret\x is denied'; Expected = 'restore-failed' }
        @{ Name = 'a digit first'; Message = '1-failed'; Expected = 'restore-failed' }
    ) {
        $record = [System.Management.Automation.ErrorRecord]::new([System.InvalidOperationException]::new($Message), 'Test', [System.Management.Automation.ErrorCategory]::NotSpecified, $null)
        Get-ConnectFailureReason -ErrorRecord $record | Should -BeExactly $Expected
    }

    It 'answers the Check mode from the facts of the host: os for a host that is not Windows, restore-host for Server Core and for no agent, ok for a host that fits (<Name>)' -Skip:(-not $script:OnWindows) -ForEach @(
        @{ Name = 'not Windows'; Fact = @{ windows = $false; serverCore = $false; agentPresent = $true }; State = 'unavailable'; Reason = 'os' }
        @{ Name = 'Server Core'; Fact = @{ windows = $true; serverCore = $true; agentPresent = $true }; State = 'unavailable'; Reason = 'restore-host' }
        @{ Name = 'no agent'; Fact = @{ windows = $true; serverCore = $false; agentPresent = $false }; State = 'unavailable'; Reason = 'restore-host' }
        @{ Name = 'a host that fits'; Fact = @{ windows = $true; serverCore = $false; agentPresent = $true }; State = 'ok'; Reason = '' }
    ) {
        $script:Fact = $Fact
        Mock Get-ConnectHostFact { [pscustomobject]@{ windows = $script:Fact.windows; serverCore = $script:Fact.serverCore; agentPresent = $script:Fact.agentPresent; agentVersion = '2.0.9262.0' } }
        Mock Get-ConnectCredentialSource { [pscustomobject]@{ source = 'file'; fileAgeDays = 3 } }
        $t = New-Tree -Name ('check-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
        $result = Invoke-ConnectHostCheck -RunId $script:Run -StagingRoot $t.Root -VaultFilePath ''
        $result['mode'] | Should -BeExactly 'Check'
        $result['state'] | Should -BeExactly $State
        $result['reason'] | Should -BeExactly $Reason
        $result['windows'] | Should -Be $Fact.windows
        $result['serverCore'] | Should -Be $Fact.serverCore
        $result['agentPresent'] | Should -Be $Fact.agentPresent
        $result['credentialSource'] | Should -BeExactly 'file'
        $result['credentialFileAgeDays'] | Should -Be 3
        $result['stagingPath'] | Should -BeExactly $t.Folder
    }

    It 'answers the Cleanup mode with the state failed and the reason staging-not-removed while something remains, and completed once the folder is gone' -Skip:(-not $script:OnWindows) {
        $t = New-Tree -Name 'cleanup-held'
        $held = Join-Path $t.Folder 'held.txt'
        [System.IO.File]::WriteAllText($held, 'held')
        $stream = [System.IO.File]::Open($held, [System.IO.FileMode]::Open, [System.IO.FileAccess]::ReadWrite, [System.IO.FileShare]::None)
        try { $failed = Invoke-ConnectHostCleanup -RunId $script:Run -StagingRoot $t.Root }
        finally { $stream.Dispose() }
        $failed['mode'] | Should -BeExactly 'Cleanup'
        $failed['state'] | Should -BeExactly 'failed'
        $failed['reason'] | Should -BeExactly 'staging-not-removed'
        $failed['stagingRemoved'] | Should -BeFalse
        $failed['stagingRemaining'] | Should -BeGreaterOrEqual 1
        $done = Invoke-ConnectHostCleanup -RunId $script:Run -StagingRoot $t.Root
        $done['state'] | Should -BeExactly 'completed'
        $done['reason'] | Should -BeExactly ''
        $done['stagingRemoved'] | Should -BeTrue
        $done['stagingRemaining'] | Should -Be 0
    }

    It 'refuses with staging-path-refused, and removes nothing, when the link state of the root or the folder cannot be read' -Skip:(-not $script:OnWindows) {
        $t = New-Tree -Name 'unreadable'
        Mock Test-ConnectReparsePoint { throw 'the attributes cannot be read' }
        { Remove-ConnectStaging -StagingRoot $t.Root -RunId $script:Run } | Should -Throw 'staging-path-refused*'
        Test-Path -LiteralPath $t.Folder | Should -BeTrue
    }

    It 'writes a time as ISO 8601 UTC text and gives nothing for no time' {
        Get-ConnectIsoUtc -Time $null | Should -BeNullOrEmpty
        Get-ConnectIsoUtc -Time ([datetime]::new(2026, 11, 10, 18, 5, 9, [System.DateTimeKind]::Utc)) | Should -BeExactly '2026-11-10T18:05:09Z'
    }

    It 'caps the remainder that it reports at 1000 entries' -Skip:(-not $script:OnWindows) {
        $t = New-Tree -Name 'cap'
        $script:ListCall = 0
        Mock Get-ConnectStagingListing {
            $script:ListCall++
            if ($script:ListCall -ge 2) { 1..1500 | ForEach-Object { [pscustomobject]@{ FullName = "x$_"; Attributes = [System.IO.FileAttributes]::Normal } } }
        }
        $result = Remove-ConnectStaging -StagingRoot $t.Root -RunId $script:Run -WhatIf
        $result.stagingRemoved | Should -BeFalse
        $result.stagingRemaining | Should -Be 1000
    }

    It 'reads Server Core from the installation type and the agent from the module MSOnlineBackup' -Skip:(-not $script:OnWindows) {
        Mock Get-ItemProperty { [pscustomobject]@{ InstallationType = 'Server Core' } }
        Mock Get-Module { [pscustomobject]@{ Version = [version]'2.0.9262.0' } }
        $core = Get-ConnectHostFact
        $core.windows | Should -BeTrue
        $core.serverCore | Should -BeTrue
        $core.agentPresent | Should -BeTrue
        $core.agentVersion | Should -BeExactly '2.0.9262.0'
        Mock Get-ItemProperty { [pscustomobject]@{ InstallationType = 'Server' } }
        Mock Get-Module { }
        $full = Get-ConnectHostFact
        $full.serverCore | Should -BeFalse
        $full.agentPresent | Should -BeFalse
        $full.agentVersion | Should -BeNullOrEmpty
        Mock Get-ItemProperty { throw 'no registry' }
        (Get-ConnectHostFact).serverCore | Should -BeFalse
    }
}
