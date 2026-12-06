#Requires -Version 7.4
#Requires -Modules Pester

# the operator's teardown script (src/scripts/dr-pipeline/Invoke-TwinStackTeardown.ps1). In process, Invoke-ScanAzRest and Invoke-TwinStackCli are mocked inside TwinStack.psm1
# and the orphan check is a stand-in script through the -OrphanCheckPath seam (a child process that records its arguments and exits with the code of the test). A few tests run the script as a
# script, in a child pwsh, with a stateful stand-in az first on PATH: they prove the dry run writes nothing and that the out-of-sync path needs -BypassStackOutOfSync -Execute -Confirm.
# What it guards: the guards stop the script before anything is read; the two stacks are read by their derived exact names and never listed; a dry run deletes nothing; a stack is deleted
# only when Test-TwinStackOwner proves it, through Remove-TwinStack; a refused stack is reported with its reason and its managed list and makes the exit code 1; -WhatIf deletes nothing;
# the orphan check runs every time and its exit code is the exit code of the script; the bypass flag reaches the CLI only through -BypassStackOutOfSync with -Execute and -Confirm.

BeforeDiscovery {
    $script:GuardCase = @(
        @{ Case = 'a run id with an upper-case letter'; Argument = @{ RunId = 'Run-1' }; Message = 'RUN ID GUARD' }
        @{ Case = 'a run id of 41 characters'; Argument = @{ RunId = ('a' * 41) }; Message = 'RUN ID GUARD' }
        @{ Case = 'a run id that starts with a dash'; Argument = @{ RunId = '-run-1' }; Message = 'RUN ID GUARD' }
        @{ Case = 'a run id with a zero-width space'; Argument = @{ RunId = "run$([char]0x200B)-1" }; Message = 'RUN ID GUARD' }
        @{ Case = 'a run id with a soft hyphen'; Argument = @{ RunId = "ru$([char]0x00AD)n-1" }; Message = 'RUN ID GUARD' }
        @{ Case = 'a run id with a trailing line feed'; Argument = @{ RunId = "run-1`n" }; Message = 'RUN ID GUARD' }
        @{ Case = 'a run id with a slash'; Argument = @{ RunId = 'run/1' }; Message = 'RUN ID GUARD' }
        @{ Case = 'a subscription id in upper case'; Argument = @{ SubscriptionId = '00000000-0000-0000-0000-00000000000B' }; Message = 'SUBSCRIPTION GUARD' }
        @{ Case = 'a subscription id with one upper-case digit'; Argument = @{ SubscriptionId = '00000000-0000-0000-0000-00000000000A' }; Message = 'SUBSCRIPTION GUARD' }
        @{ Case = 'a subscription id that is not a GUID'; Argument = @{ SubscriptionId = 'my-subscription' }; Message = 'SUBSCRIPTION GUARD' }
        @{ Case = 'a subscription id with a trailing line feed'; Argument = @{ SubscriptionId = "00000000-0000-0000-0000-000000000000`n" }; Message = 'SUBSCRIPTION GUARD' }
        @{ Case = 'an adopted group with a slash'; Argument = @{ AdoptedGroup = 'rg-forge-dt-a/b' }; Message = 'GROUP GUARD' }
        @{ Case = 'an adopted group that is a dot segment'; Argument = @{ AdoptedGroup = '..' }; Message = 'GROUP GUARD' }
        @{ Case = 'an adopted group that ends with a period'; Argument = @{ AdoptedGroup = 'rg-forge-dt-x.' }; Message = 'GROUP GUARD' }
        @{ Case = 'an adopted group of 91 characters'; Argument = @{ AdoptedGroup = ('g' * 91) }; Message = 'GROUP GUARD' }
        @{ Case = 'an adopted group with a zero-width space'; Argument = @{ AdoptedGroup = "rg-forge-dt-$([char]0x200B)x" }; Message = 'GROUP GUARD' }
        @{ Case = 'the bypass switch without -Execute'; Argument = @{ BypassStackOutOfSync = $true; Confirm = $true }; Message = 'BYPASS GUARD' }
        @{ Case = 'the bypass switch with -Execute and without -Confirm'; Argument = @{ BypassStackOutOfSync = $true; Execute = $true }; Message = 'BYPASS GUARD' }
        @{ Case = 'the bypass switch with -Execute and -Confirm:$false'; Argument = @{ BypassStackOutOfSync = $true; Execute = $true; Confirm = $false }; Message = 'BYPASS GUARD' }
    )
    $script:Refusal = @(
        @{ Case = 'a stack that manages an extra group'; Key = 'extraGroup'; Detail = 'extra-group' }
        @{ Case = 'a stack that manages a protected group'; Key = 'managesProtectedGroup'; Detail = 'protected-group' }
        @{ Case = 'a stack that manages a resource at subscription scope'; Key = 'subscriptionResource'; Detail = 'outside-group' }
        @{ Case = 'a stack with no run tag'; Key = 'noTag'; Detail = 'no-run-tag' }
        @{ Case = 'a stack that carries another run tag'; Key = 'otherRunTag'; Detail = 'run-tag-mismatch' }
        @{ Case = 'a stack that manages a group other than the derived one'; Key = 'otherGroup'; Detail = 'group-mismatch' }
        @{ Case = 'a stack with no managed list'; Key = 'noManagedList'; Detail = 'no-managed-list' }
        @{ Case = 'an answer whose name is not the name that was asked for'; Key = 'foreignPrefixSameTag'; Detail = 'name-mismatch' }
        @{ Case = 'a stack of an adopted group, read in mode create'; Key = 'adoptGroup'; Detail = 'group-not-managed' }
        @{ Case = 'a stack that manages the group of the source CELL'; Key = 'managesSourceGroup'; Detail = 'extra-group' }
    )
}

BeforeAll {
    $script:RepoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..' '..' '..')).Path
    $script:ModulesBefore = @(Get-Module -All | ForEach-Object { $_.Name })
    . (Join-Path $script:RepoRoot 'tests' 'twin-fidelity' '_common.ps1')
    $script:Lib = Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'lib'
    $script:FixtureRoot = Join-Path $script:RepoRoot 'tests' 'twin-fidelity' 'fixtures' 'stack'
    $script:Teardown = Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'Invoke-TwinStackTeardown.ps1'
    Import-Module (Join-Path $script:Lib 'ScanEngine.Common.psm1')
    Import-Module (Join-Path $script:Lib 'ForgeRunTag.psm1')
    Import-Module (Join-Path $script:Lib 'RestoreProvider.psm1')
    Import-Module (Join-Path $script:Lib 'TwinStack.psm1')
    $script:Sub = [guid]::NewGuid().ToString()
    $script:Utf8 = [System.Text.UTF8Encoding]::new($false)
    $script:TwinName = 'stack-forge-twin-run-1'
    $script:SourceName = 'stack-forge-twin-src-run-1'
    $script:TwinPath = "/subscriptions/$($script:Sub)/providers/Microsoft.Resources/deploymentStacks/stack-forge-twin-run-1"
    $script:SourcePath = "/subscriptions/$($script:Sub)/providers/Microsoft.Resources/deploymentStacks/stack-forge-twin-src-run-1"
    $script:DeleteTwin = @('stack', 'sub', 'delete', '--name', 'stack-forge-twin-run-1', '--subscription', $script:Sub, '--action-on-unmanage', 'deleteAll', '--yes')
    $script:DeleteSource = @('stack', 'sub', 'delete', '--name', 'stack-forge-twin-src-run-1', '--subscription', $script:Sub, '--action-on-unmanage', 'deleteAll', '--yes')
    $script:OutOfSyncText = 'ERROR: The stack might not have an accurate list of managed resources because an update is incomplete.'

    function Read-StackFixture {
        param([Parameter(Mandatory)][string]$Path)
        ConvertFrom-Json -InputObject ([System.IO.File]::ReadAllText((Join-Path $script:FixtureRoot $Path)).Replace('<subscription-id>', $script:Sub))
    }
    function Copy-Fixture { param($Value) ConvertFrom-Json -InputObject (ConvertTo-Json -InputObject $Value -Depth 20) }
    function Get-Row {
        param([Parameter(Mandatory)][string]$Name)
        $stacks = (Read-StackFixture 'cleanup/stacks.json').stacks
        if ($Name -ceq 'otherGroup') {
            $row = Copy-Fixture $stacks.createGroup
            $row.properties.resources = @([pscustomobject]@{ id = "/subscriptions/$($script:Sub)/resourceGroups/rg-forge-dt-16c-other-1"; type = 'Microsoft.Resources/resourceGroups'; status = 'managed' })
            return $row
        }
        $stacks.$Name
    }
    # The source stack of the same run: the same shape under the derived source names.
    function Get-SourceRow {
        $text = ConvertTo-Json -InputObject (Get-Row 'createGroup') -Depth 20
        ConvertFrom-Json -InputObject $text.Replace('stack-forge-twin-run-1', 'stack-forge-twin-src-run-1').Replace('rg-forge-dt-16c-run-1', 'rg-forge-dt-16c-src-run-1')
    }
    # The reads of one removal: the verdict read, the read of Remove-TwinStack, then the first poll answers 404.
    function Get-RemovalStep { param([Parameter(Mandatory)]$Row) @($Row, $Row, 404) }
    function Get-BothStack { @{ 'stack-forge-twin-run-1' = (Get-RemovalStep (Get-Row 'createGroup')); 'stack-forge-twin-src-run-1' = (Get-RemovalStep (Get-SourceRow)) } }

    function Install-World {
        param([hashtable]$Stack = @{}, [object[]]$Cli = @())
        $world = [pscustomobject]@{ Read = [System.Collections.Generic.List[string]]::new(); CliCall = [System.Collections.Generic.List[object]]::new(); Stack = $Stack; Index = @{}; Cli = $Cli; CliIndex = @{ n = 0 } }
        $w = $world
        Mock Invoke-ScanAzRest -ModuleName TwinStack -MockWith {
            param($Uri)
            $path = ($Uri -split '\?')[0]
            $w.Read.Add($path)
            $name = ($path -split '/')[-1]
            $steps = $(if ($w.Stack.ContainsKey($name)) { @($w.Stack[$name]) } else { @(404) })
            $index = $(if ($w.Index.ContainsKey($name)) { [int]$w.Index[$name] } else { 0 })
            $w.Index[$name] = $index + 1
            $step = $steps[[math]::Min($index, $steps.Count - 1)]
            if ($step -is [int]) {
                $exception = [ScanAzRestFailed]::new(1, $step, 'Code', [string[]]@(), "az rest failed: exit code 1, status $step, service code Code.")
                throw [System.Management.Automation.ErrorRecord]::new($exception, 'ScanAzRestFailed', [System.Management.Automation.ErrorCategory]::InvalidOperation, $null)
            }
            $step
        }.GetNewClosure()
        Mock Invoke-TwinStackCli -ModuleName TwinStack -MockWith {
            param($Operation, $Arguments, $BypassStackOutOfSync)
            $w.CliCall.Add([pscustomobject]@{ Operation = $Operation; Argument = @($Arguments); Bypass = [bool]$BypassStackOutOfSync })
            if ($w.Cli.Count -eq 0) { return [pscustomobject]@{ ExitCode = 0; Output = '' } }
            $index = [math]::Min($w.CliIndex.n, $w.Cli.Count - 1)
            $w.CliIndex.n = $w.CliIndex.n + 1
            $w.Cli[$index]
        }.GetNewClosure()
        $world
    }

    # The orphan check of the test: a script that records the arguments it got and exits with the code the test chose.
    function New-OrphanCheck {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'A helper of a test.')]
        param([int]$ExitCode = 0)
        $directory = Join-Path $TestDrive ('orphan-' + [guid]::NewGuid().ToString('N'))
        $null = New-Item -ItemType Directory -Force -Path $directory
        $text = @'
param([string]$RunId, [string]$SubscriptionId, [string]$TwinRg = '', [switch]$DryRun)
$record = [ordered]@{ RunId = $RunId; SubscriptionId = $SubscriptionId; TwinRg = $TwinRg; DryRun = [bool]$DryRun }
[System.IO.File]::WriteAllText((Join-Path $PSScriptRoot 'orphan-call.json'), (ConvertTo-Json -InputObject $record -Compress))
'orphan check ran'
exit __EXIT__
'@
        $path = Join-Path $directory 'Assert-NoOrphans.ps1'
        [System.IO.File]::WriteAllText($path, $text.Replace('__EXIT__', [string]$ExitCode), $script:Utf8)
        [pscustomobject]@{ Path = $path; Record = (Join-Path $directory 'orphan-call.json') }
    }
    function Get-OrphanCall {
        param([Parameter(Mandatory)]$Orphan)
        if (-not (Test-Path -LiteralPath $Orphan.Record)) { return $null }
        ConvertFrom-Json -InputObject ([System.IO.File]::ReadAllText($Orphan.Record))
    }
    function Invoke-Teardown {
        param([Parameter(Mandatory)]$Orphan, [hashtable]$Argument = @{})
        $all = @{ RunId = 'run-1'; SubscriptionId = $script:Sub; OrphanCheckPath = $Orphan.Path }
        foreach ($key in $Argument.Keys) { $all[$key] = $Argument[$key] }
        $lines = @(& $script:Teardown @all *>&1 | ForEach-Object { "$_" })
        [pscustomobject]@{ Output = $lines; Text = ($lines -join "`n"); Exit = $LASTEXITCODE }
    }

    # A stateful az for the child-process tests: it serves the stacks of config.json until a delete removes them, records every call, and answers an out-of-sync error to a delete without the bypass.
    function New-StatefulAz {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'A helper of a test.')]
        param([Parameter(Mandatory)][string]$Directory, [Parameter(Mandatory)][hashtable]$Stack, [switch]$OutOfSync, [string]$CurrentSubscription = '')
        $null = New-Item -ItemType Directory -Force -Path $Directory
        $config = [ordered]@{ stacks = $Stack; outOfSync = [bool]$OutOfSync; currentSubscription = $CurrentSubscription }
        [System.IO.File]::WriteAllText((Join-Path $Directory 'config.json'), (ConvertTo-Json -InputObject $config -Depth 20), $script:Utf8)
        $standIn = @'
$dir = $PSScriptRoot
$config = Get-Content -Raw -LiteralPath (Join-Path $dir 'config.json') | ConvertFrom-Json
$statePath = Join-Path $dir 'deleted.txt'
$deleted = @(if (Test-Path -LiteralPath $statePath) { Get-Content -LiteralPath $statePath })
Add-Content -LiteralPath (Join-Path $dir 'az-calls.log') -Value ($args -join ' ')
if ($args[0] -ceq 'rest') {
    $url = $args[[array]::IndexOf($args, '--url') + 1]
    $name = ($url -split '\?')[0].Split('/')[-1]
    $row = $config.stacks.PSObject.Properties[$name]
    if ($null -ne $row -and $deleted -notcontains $name) { ConvertTo-Json -InputObject $row.Value -Depth 20; exit 0 }
    [Console]::Error.WriteLine('ERROR: 404 Not Found')
    exit 1
}
if ($args[0] -ceq 'stack' -and $args[1] -ceq 'sub' -and $args[2] -ceq 'delete') {
    $name = $args[[array]::IndexOf($args, '--name') + 1]
    $bypass = ($args -contains '--bypass-stack-out-of-sync-error')
    if ($config.outOfSync -and -not $bypass) { [Console]::Error.WriteLine('ERROR: The stack might not have an accurate list of managed resources because an update is incomplete.'); exit 1 }
    $subscriptionIndex = [array]::IndexOf($args, '--subscription')
    $actsIn = $(if ($subscriptionIndex -ge 0) { $args[$subscriptionIndex + 1] } else { [string]$config.currentSubscription })
    Add-Content -LiteralPath (Join-Path $dir 'deleted-in.txt') -Value ($name + '@' + $actsIn)
    Add-Content -LiteralPath $statePath -Value $name
    exit 0
}
[Console]::Error.WriteLine('ERROR: the stand-in does not know this call')
exit 9
'@
        [System.IO.File]::WriteAllText((Join-Path $Directory 'az-standin.ps1'), $standIn, $script:Utf8)
        $pwsh = (Get-Process -Id $PID).Path
        if ($IsWindows) {
            [System.IO.File]::WriteAllText((Join-Path $Directory 'az.cmd'), "@echo off`r`n`"$pwsh`" -NoProfile -File `"%~dp0az-standin.ps1`" %*`r`nexit /b %ERRORLEVEL%`r`n", $script:Utf8)
        }
        else {
            $shim = Join-Path $Directory 'az'
            [System.IO.File]::WriteAllText($shim, "#!/bin/sh`nexec `"$pwsh`" -NoProfile -File `"`$(dirname `"`$0`")/az-standin.ps1`" `"`$@`"`n", $script:Utf8)
            [System.IO.File]::SetUnixFileMode($shim, [System.IO.UnixFileMode]::UserRead -bor [System.IO.UnixFileMode]::UserWrite -bor [System.IO.UnixFileMode]::UserExecute)
        }
        $Directory
    }
    function Get-AzCall {
        param([Parameter(Mandatory)][string]$Directory)
        $log = Join-Path $Directory 'az-calls.log'
        if (-not (Test-Path -LiteralPath $log)) { return @() }
        @(Get-Content -LiteralPath $log)
    }
    function Invoke-ChildTeardown {
        param([Parameter(Mandatory)][string]$AzDirectory, [Parameter(Mandatory)][string[]]$Argument, [string]$Answer = '')
        $pwsh = (Get-Process -Id $PID).Path
        $saved = $env:PATH
        $env:PATH = $AzDirectory + [System.IO.Path]::PathSeparator + $env:PATH
        try {
            $all = @('-NoProfile', '-File', $script:Teardown) + $Argument
            $lines = $(if ($Answer.Length -gt 0) { @($Answer | & $pwsh @all 2>&1 | ForEach-Object { "$_" }) } else { @(& $pwsh @all 2>&1 | ForEach-Object { "$_" }) })
            [pscustomobject]@{ Output = $lines; Text = ($lines -join "`n"); Exit = $LASTEXITCODE }
        }
        finally { $env:PATH = $saved }
    }
}

AfterAll {
    Remove-TwinFidelityModuleSince -Before $script:ModulesBefore -RepoRoot $script:RepoRoot
}

Describe 'the declaration of the script' {
    BeforeAll {
        $tokens = $null; $parseErrors = $null
        $script:Ast = [System.Management.Automation.Language.Parser]::ParseFile($script:Teardown, [ref]$tokens, [ref]$parseErrors)
        $script:ParseErrors = @($parseErrors)
        $script:Param = @{}
        foreach ($parameter in $script:Ast.ParamBlock.Parameters) { $script:Param[$parameter.Name.VariablePath.UserPath] = $parameter }
    }
    It 'parses and declares SupportsShouldProcess with ConfirmImpact High, so that a non-interactive delete must say -Confirm:$false' {
        $script:ParseErrors.Count | Should -Be 0
        $binding = @($script:Ast.ParamBlock.Attributes | Where-Object { $_.TypeName.Name -ceq 'CmdletBinding' })
        $binding.Count | Should -Be 1
        $named = @{}
        foreach ($argument in $binding[0].NamedArguments) { $named[$argument.ArgumentName] = $argument.Argument.Extent.Text }
        $named.ContainsKey('SupportsShouldProcess') | Should -BeTrue
        $named['ConfirmImpact'] | Should -BeExactly "'High'"
    }
    It 'makes -RunId and -SubscriptionId mandatory, and takes -Execute and -BypassStackOutOfSync as switches' {
        foreach ($name in @('RunId', 'SubscriptionId')) {
            $mandatory = @($script:Param[$name].Attributes | Where-Object { $_.TypeName.Name -ceq 'Parameter' } | ForEach-Object { $_.NamedArguments } | Where-Object { $_.ArgumentName -ceq 'Mandatory' })
            $mandatory.Count | Should -Be 1 -Because $name
        }
        foreach ($name in @('Execute', 'BypassStackOutOfSync')) {
            $script:Param[$name].StaticType | Should -Be ([System.Management.Automation.SwitchParameter]) -Because $name
        }
        $script:Param.ContainsKey('OrphanCheckPath') | Should -BeTrue
        $script:Param.ContainsKey('AdoptedGroup') | Should -BeTrue
    }
    It 'the orphan check defaults to the sibling Assert-NoOrphans.ps1' {
        [System.IO.File]::ReadAllText($script:Teardown) | Should -Match "Join-Path \`$PSScriptRoot 'Assert-NoOrphans\.ps1'"
    }
}

Describe 'the guards stop the script before anything is read or deleted' {
    It '<Case>' -ForEach $script:GuardCase {
        $world = Install-World
        $orphan = New-OrphanCheck
        { Invoke-Teardown -Orphan $orphan -Argument $Argument } | Should -Throw -ExpectedMessage "*$Message*"
        @($world.Read).Count | Should -Be 0
        @($world.CliCall).Count | Should -Be 0
        Get-OrphanCall -Orphan $orphan | Should -BeNullOrEmpty
    }
    It 'an orphan check script that does not exist stops it too' {
        $world = Install-World
        $orphan = New-OrphanCheck
        { Invoke-Teardown -Orphan $orphan -Argument @{ OrphanCheckPath = (Join-Path $TestDrive 'missing.ps1') } } | Should -Throw -ExpectedMessage '*orphan check script does not exist*'
        @($world.Read).Count | Should -Be 0
    }
    It 'an empty -RunId is refused by the parameter binding' {
        $world = Install-World
        $orphan = New-OrphanCheck
        { Invoke-Teardown -Orphan $orphan -Argument @{ RunId = '' } } | Should -Throw
        @($world.Read).Count | Should -Be 0
    }
}

Describe 'the dry run, which is the default' {
    It 'reads the two stacks by their derived names, deletes nothing and has the orphan check validate without a query' {
        $world = Install-World -Stack (Get-BothStack)
        $orphan = New-OrphanCheck
        $result = Invoke-Teardown -Orphan $orphan
        $result.Exit | Should -Be 0
        $result.Text | Should -Match 'DRY RUN: nothing is deleted'
        $result.Text | Should -Match 'stack-forge-twin-run-1: proven'
        $result.Text | Should -Match 'stack-forge-twin-src-run-1: proven'
        $result.Text | Should -Match 'it would be deleted with -Execute'
        @($world.Read) | Should -Be @($script:TwinPath, $script:SourcePath)
        @($world.CliCall).Count | Should -Be 0
        $call = Get-OrphanCall -Orphan $orphan
        $call.DryRun | Should -BeTrue
        $call.TwinRg | Should -BeExactly ''
        $call.RunId | Should -BeExactly 'run-1'
        $call.SubscriptionId | Should -BeExactly $script:Sub
    }
    It 'prints the managed list of a stack that it would delete, so that a person can read it first' {
        $null = Install-World -Stack (Get-BothStack)
        $result = Invoke-Teardown -Orphan (New-OrphanCheck)
        $result.Text | Should -Match 'managed: 2 item\(s\)'
        $result.Text | Should -Match 'resourceGroups/rg-forge-dt-16c-run-1,'
        $result.Text | Should -Match 'rg-forge-dt-16c-src-run-1'
    }
    It 'a stack that would be refused is reported with its reason and the exit code is 1, with nothing deleted' {
        $world = Install-World -Stack @{ 'stack-forge-twin-run-1' = @((Get-Row 'extraGroup')) }
        $orphan = New-OrphanCheck
        $result = Invoke-Teardown -Orphan $orphan
        $result.Exit | Should -Be 1
        $result.Text | Should -Match 'REFUSED \(extra-group\)'
        $result.Text | Should -Match 'rg-forge-dt-16c-extra-1'
        @($world.CliCall).Count | Should -Be 0
        (Get-OrphanCall -Orphan $orphan).DryRun | Should -BeTrue
    }
    It 'a wrong run id finds nothing: both stacks are not found, nothing is deleted, and the orphan check still runs for that run id' {
        $world = Install-World -Stack (Get-BothStack)
        $orphan = New-OrphanCheck
        $result = Invoke-Teardown -Orphan $orphan -Argument @{ RunId = 'run-2'; Execute = $true; Confirm = $false }
        $result.Exit | Should -Be 0
        ([regex]::Matches($result.Text, 'not found, nothing to delete')).Count | Should -Be 2
        @($world.Read) | Should -Be @($script:TwinPath.Replace('run-1', 'run-2'), $script:SourcePath.Replace('run-1', 'run-2'))
        @($world.CliCall).Count | Should -Be 0
        (Get-OrphanCall -Orphan $orphan).RunId | Should -BeExactly 'run-2'
    }
}

Describe 'a stack is read by its exact name, never listed, never found by a tag' {
    It 'a foreign stack that carries this run''s tag under another name is never read and never deleted' {
        $foreign = Get-Row 'foreignPrefixSameTag'
        $world = Install-World -Stack @{ 'stack-forge-twin-run-1' = @(404); 'stack-forge-twin-src-run-1' = @(404); $foreign.name = @($foreign) }
        $result = Invoke-Teardown -Orphan (New-OrphanCheck) -Argument @{ Execute = $true; Confirm = $false }
        $result.Exit | Should -Be 0
        @($world.Read) | Should -Be @($script:TwinPath, $script:SourcePath)
        $world.Read | Should -Not -Contain ($script:TwinPath.Replace('stack-forge-twin-run-1', $foreign.name))
        @($world.CliCall).Count | Should -Be 0
    }
    It 'every read is one GET of a stack by a derived name: no list, no group, no resource query' {
        $world = Install-World -Stack (Get-BothStack)
        $null = Invoke-Teardown -Orphan (New-OrphanCheck) -Argument @{ Execute = $true; Confirm = $false }
        @($world.Read).Count | Should -BeGreaterThan 0
        foreach ($path in $world.Read) { $path | Should -Match '^/subscriptions/[0-9a-f-]{36}/providers/Microsoft\.Resources/deploymentStacks/stack-forge-twin(-src)?-run-1$' }
    }
}

Describe 'a stack that is not proven is refused, with its reason and its managed list, and is never deleted' {
    It '<Case> (create mode, -Execute): REFUSED (<Detail>), the exit code is 1, the stack CLI is never called' -ForEach $script:Refusal {
        $row = Get-Row $Key
        $world = Install-World -Stack @{ 'stack-forge-twin-run-1' = @($row, $row, 404) }
        $orphan = New-OrphanCheck
        $result = Invoke-Teardown -Orphan $orphan -Argument @{ Execute = $true; Confirm = $false }
        $result.Exit | Should -Be 1
        $result.Text | Should -Match ([regex]::Escape("REFUSED ($Detail)"))
        @($world.CliCall).Count | Should -Be 0
        (Get-OrphanCall -Orphan $orphan).TwinRg | Should -BeExactly 'rg-forge-dt-16c-run-1'
    }
    It 'an unreadable stack is refused (stack-unreadable) and nothing is deleted' {
        $world = Install-World -Stack @{ 'stack-forge-twin-run-1' = @(500) }
        $result = Invoke-Teardown -Orphan (New-OrphanCheck) -Argument @{ Execute = $true; Confirm = $false }
        $result.Exit | Should -Be 1
        $result.Text | Should -Match 'REFUSED \(stack-unreadable\)'
        @($world.CliCall).Count | Should -Be 0
    }
    It 'a refused twin stack does not stop the source stack, which is proven and deleted' {
        $row = Get-Row 'extraGroup'
        $world = Install-World -Stack @{ 'stack-forge-twin-run-1' = @($row, $row, 404); 'stack-forge-twin-src-run-1' = (Get-RemovalStep (Get-SourceRow)) }
        $result = Invoke-Teardown -Orphan (New-OrphanCheck) -Argument @{ Execute = $true; Confirm = $false }
        $result.Exit | Should -Be 1
        @($world.CliCall).Count | Should -Be 1
        @($world.CliCall[0].Argument) | Should -Be $script:DeleteSource
    }
    It 'adopt mode: a stack that manages its own group is refused (adopt-manages-group)' {
        $row = Get-Row 'adoptManagesOwnGroup'
        $world = Install-World -Stack @{ 'stack-forge-twin-run-1' = @($row, $row, 404) }
        $result = Invoke-Teardown -Orphan (New-OrphanCheck) -Argument @{ AdoptedGroup = 'rg-forge-dt-run-1'; Execute = $true; Confirm = $false }
        $result.Exit | Should -Be 1
        $result.Text | Should -Match 'REFUSED \(adopt-manages-group\)'
        @($world.CliCall).Count | Should -Be 0
    }
    It 'adopt mode: <Case> is refused (<Detail>)' -ForEach @(
        @{ Case = 'a protected group'; Group = 'rg-forge-cell-1'; Detail = 'protected-group' }
        @{ Case = 'a group outside the allowed prefixes'; Group = 'rg-someone-else-1'; Detail = 'group-prefix' }
        @{ Case = 'a group that is exactly an allowed prefix'; Group = 'rg-forge-dt-'; Detail = 'group-prefix' }
    ) {
        $row = Get-Row 'adoptGroup'
        $world = Install-World -Stack @{ 'stack-forge-twin-run-1' = @($row, $row, 404) }
        $result = Invoke-Teardown -Orphan (New-OrphanCheck) -Argument @{ AdoptedGroup = $Group; Execute = $true; Confirm = $false }
        $result.Exit | Should -Be 1
        $result.Text | Should -Match ([regex]::Escape("REFUSED ($Detail)"))
        @($world.CliCall).Count | Should -Be 0
    }
}

Describe 'the run that deletes' {
    It '-Execute -Confirm:$false deletes both proven stacks, the twin first, with exactly the delete arguments, then runs the orphan check for the twin group' {
        $world = Install-World -Stack (Get-BothStack)
        $orphan = New-OrphanCheck
        $result = Invoke-Teardown -Orphan $orphan -Argument @{ Execute = $true; Confirm = $false }
        $result.Exit | Should -Be 0
        @($world.CliCall).Count | Should -Be 2
        @($world.CliCall[0].Argument) | Should -Be $script:DeleteTwin
        @($world.CliCall[1].Argument) | Should -Be $script:DeleteSource
        foreach ($call in $world.CliCall) {
            $call.Operation | Should -BeExactly 'delete'
            $call.Bypass | Should -BeFalse
        }
        ([regex]::Matches($result.Text, 'removed \(deleted\)')).Count | Should -Be 2
        $result.Text | Should -Not -Match 'DRY RUN'
        $call = Get-OrphanCall -Orphan $orphan
        $call.DryRun | Should -BeFalse
        $call.TwinRg | Should -BeExactly 'rg-forge-dt-16c-run-1'
    }
    It 'every stack delete carries the -SubscriptionId of the run and every read goes to it, for both stacks, in a subscription other than the default of the tests' {
        $other = [guid]::NewGuid().ToString()
        $move = { param($Row) ConvertFrom-Json -InputObject ((ConvertTo-Json -InputObject $Row -Depth 20).Replace($script:Sub, $other)) }
        $world = Install-World -Stack @{ 'stack-forge-twin-run-1' = (Get-RemovalStep (& $move (Get-Row 'createGroup'))); 'stack-forge-twin-src-run-1' = (Get-RemovalStep (& $move (Get-SourceRow))) }
        $result = Invoke-Teardown -Orphan (New-OrphanCheck) -Argument @{ SubscriptionId = $other; Execute = $true; Confirm = $false }
        $result.Exit | Should -Be 0 -Because $result.Text
        @($world.CliCall).Count | Should -Be 2
        foreach ($call in $world.CliCall) {
            $argument = @($call.Argument)
            @($argument | Where-Object { $_ -ceq '--subscription' }).Count | Should -Be 1
            $argument[$argument.IndexOf('--subscription') + 1] | Should -BeExactly $other
        }
        @($world.Read).Count | Should -BeGreaterThan 0
        foreach ($path in $world.Read) { $path | Should -Match ('^/subscriptions/' + [regex]::Escape($other) + '/') }
    }
    It 'proves again just before each delete: a stack that changed after the verdict is refused and not deleted' {
        $good = Get-Row 'createGroup'
        $bad = Get-Row 'extraGroup'
        $world = Install-World -Stack @{ 'stack-forge-twin-run-1' = @($good, $bad, 404) }
        $result = Invoke-Teardown -Orphan (New-OrphanCheck) -Argument @{ Execute = $true; Confirm = $false }
        $result.Exit | Should -Be 1
        $result.Text | Should -Match 'FAILED \(not-proven-extra-group\)'
        @($world.CliCall).Count | Should -Be 0
    }
    It 'with only the twin stack there is one delete, and the missing source stack is not an error' {
        $world = Install-World -Stack @{ 'stack-forge-twin-run-1' = (Get-RemovalStep (Get-Row 'createGroup')) }
        $result = Invoke-Teardown -Orphan (New-OrphanCheck) -Argument @{ Execute = $true; Confirm = $false }
        $result.Exit | Should -Be 0
        @($world.CliCall).Count | Should -Be 1
        $result.Text | Should -Match 'stack-forge-twin-src-run-1: not found'
    }
    It 'adopt mode: the stack beside an adopted group is deleted, and the orphan check is not told to look for a group that stays' {
        $world = Install-World -Stack @{ 'stack-forge-twin-run-1' = (Get-RemovalStep (Get-Row 'adoptGroup')) }
        $orphan = New-OrphanCheck
        $result = Invoke-Teardown -Orphan $orphan -Argument @{ AdoptedGroup = 'rg-forge-dt-run-1'; Execute = $true; Confirm = $false }
        $result.Exit | Should -Be 0
        @($world.CliCall).Count | Should -Be 1
        $call = Get-OrphanCall -Orphan $orphan
        $call.TwinRg | Should -BeExactly ''
        $call.DryRun | Should -BeFalse
    }
    It '-WhatIf with -Execute deletes nothing and the orphan check only validates' {
        $world = Install-World -Stack (Get-BothStack)
        $orphan = New-OrphanCheck
        $result = Invoke-Teardown -Orphan $orphan -Argument @{ Execute = $true; WhatIf = $true }
        $result.Exit | Should -Be 0
        @($world.CliCall).Count | Should -Be 0
        ([regex]::Matches($result.Text, 'not deleted \(declined or -WhatIf\)')).Count | Should -Be 2
        (Get-OrphanCall -Orphan $orphan).DryRun | Should -BeTrue
    }
    It 'a failed delete is FAILED (delete-failed) with the managed list, exit 1, and the stack is not retried' {
        $world = Install-World -Stack @{ 'stack-forge-twin-run-1' = @((Get-Row 'createGroup'), (Get-Row 'createGroup')) } -Cli @([pscustomobject]@{ ExitCode = 1; Output = 'ERROR: denied' })
        $result = Invoke-Teardown -Orphan (New-OrphanCheck) -Argument @{ Execute = $true; Confirm = $false }
        $result.Exit | Should -Be 1
        $result.Text | Should -Match 'FAILED \(delete-failed\); managed: 2 item\(s\)'
        @($world.CliCall).Count | Should -Be 1
    }
    It 'an out-of-sync error is FAILED (out-of-sync) with the managed list and the way to the bypass, and the bypass is never passed on its own' {
        $world = Install-World -Stack @{ 'stack-forge-twin-run-1' = @((Get-Row 'createGroup'), (Get-Row 'createGroup')) } -Cli @([pscustomobject]@{ ExitCode = 1; Output = $script:OutOfSyncText })
        $result = Invoke-Teardown -Orphan (New-OrphanCheck) -Argument @{ Execute = $true; Confirm = $false }
        $result.Exit | Should -Be 1
        $result.Text | Should -Match 'FAILED \(out-of-sync\); managed: 2 item\(s\)'
        $result.Text | Should -Match '-BypassStackOutOfSync -Execute -Confirm'
        @($world.CliCall).Count | Should -Be 1
        $world.CliCall[0].Bypass | Should -BeFalse
        @($world.CliCall[0].Argument) | Should -Not -Contain '--bypass-stack-out-of-sync-error'
    }
    It 'an error of another kind from the removal is reported by its type only, and the exit code is 1' {
        $null = Install-World -Stack @{ 'stack-forge-twin-run-1' = @((Get-Row 'createGroup'), (Get-Row 'createGroup')) }
        Mock Invoke-TwinStackCli -ModuleName TwinStack -MockWith { throw [System.InvalidOperationException]::new('secret-value-that-must-not-print') }
        $result = Invoke-Teardown -Orphan (New-OrphanCheck) -Argument @{ Execute = $true; Confirm = $false }
        $result.Exit | Should -Be 1
        $result.Text | Should -Match 'FAILED \(unexpected error: InvalidOperationException\)'
        $result.Text | Should -Not -Match 'secret-value-that-must-not-print'
    }
}

Describe 'the exit code is the exit code of the orphan check, and 1 when a stack was refused or failed' {
    It 'an orphan check that exits <Orphan> after a clean run gives <Expected>' -ForEach @(
        @{ Orphan = 0; Expected = 0 }
        @{ Orphan = 1; Expected = 1 }
        @{ Orphan = 3; Expected = 3 }
    ) {
        $null = Install-World -Stack (Get-BothStack)
        $result = Invoke-Teardown -Orphan (New-OrphanCheck -ExitCode $Orphan) -Argument @{ Execute = $true; Confirm = $false }
        $result.Exit | Should -Be $Expected
        $result.Text | Should -Match 'orphan check ran'
    }
    It 'a refused stack with an orphan check that exits 0 gives 1, and with one that exits 3 gives 3' {
        $row = Get-Row 'extraGroup'
        $null = Install-World -Stack @{ 'stack-forge-twin-run-1' = @($row, $row, 404) }
        (Invoke-Teardown -Orphan (New-OrphanCheck -ExitCode 0) -Argument @{ Execute = $true; Confirm = $false }).Exit | Should -Be 1
        $null = Install-World -Stack @{ 'stack-forge-twin-run-1' = @($row, $row, 404) }
        (Invoke-Teardown -Orphan (New-OrphanCheck -ExitCode 3) -Argument @{ Execute = $true; Confirm = $false }).Exit | Should -Be 3
    }
}

Describe 'the script as a script: a child pwsh with a stateful stand-in az first on PATH' {
    It 'a dry run starts only reads: no stack delete, no group call, nothing written' {
        $directory = Join-Path $TestDrive ('az-' + [guid]::NewGuid().ToString('N'))
        $null = New-StatefulAz -Directory $directory -Stack @{ 'stack-forge-twin-run-1' = (Get-Row 'createGroup') }
        $orphan = New-OrphanCheck
        $result = Invoke-ChildTeardown -AzDirectory $directory -Argument @('-RunId', 'run-1', '-SubscriptionId', $script:Sub, '-OrphanCheckPath', $orphan.Path)
        $result.Exit | Should -Be 0 -Because $result.Text
        $result.Text | Should -Match 'DRY RUN'
        $calls = @(Get-AzCall -Directory $directory)
        $calls.Count | Should -Be 2
        foreach ($call in $calls) { $call | Should -Match '^rest --method get --url /subscriptions/[0-9a-f-]{36}/providers/Microsoft\.Resources/deploymentStacks/stack-forge-twin(-src)?-run-1\?api-version=' }
        Test-Path -LiteralPath (Join-Path $directory 'deleted.txt') | Should -BeFalse
        (Get-OrphanCall -Orphan $orphan).DryRun | Should -BeTrue
    }
    It 'the out-of-sync cycle: a delete without the bypass fails and keeps the stack; -BypassStackOutOfSync -Execute -Confirm passes the flag, once, and removes it' {
        $directory = Join-Path $TestDrive ('az-' + [guid]::NewGuid().ToString('N'))
        $null = New-StatefulAz -Directory $directory -Stack @{ 'stack-forge-twin-run-1' = (Get-Row 'createGroup') } -OutOfSync
        $orphan = New-OrphanCheck
        $first = Invoke-ChildTeardown -AzDirectory $directory -Answer 'N' -Argument @('-RunId', 'run-1', '-SubscriptionId', $script:Sub, '-OrphanCheckPath', $orphan.Path, '-Execute', '-Confirm:$false')
        $first.Exit | Should -Be 1 -Because $first.Text
        $first.Text | Should -Match 'FAILED \(out-of-sync\)'
        $deletes = @(Get-AzCall -Directory $directory | Where-Object { $_ -match '^stack sub delete' })
        $deletes.Count | Should -Be 1
        $deletes[0] | Should -Be "stack sub delete --name stack-forge-twin-run-1 --subscription $($script:Sub) --action-on-unmanage deleteAll --yes"
        Test-Path -LiteralPath (Join-Path $directory 'deleted.txt') | Should -BeFalse

        $second = Invoke-ChildTeardown -AzDirectory $directory -Answer 'A' -Argument @('-RunId', 'run-1', '-SubscriptionId', $script:Sub, '-OrphanCheckPath', $orphan.Path, '-Execute', '-BypassStackOutOfSync', '-Confirm')
        $second.Exit | Should -Be 0 -Because $second.Text
        $second.Text | Should -Match 'removed \(deleted\)'
        $flagged = @(Get-AzCall -Directory $directory | Where-Object { $_ -match '^stack sub delete' -and $_ -match '--bypass-stack-out-of-sync-error' })
        $flagged.Count | Should -Be 1
        $flagged[0] | Should -Be "stack sub delete --name stack-forge-twin-run-1 --subscription $($script:Sub) --action-on-unmanage deleteAll --yes --bypass-stack-out-of-sync-error"
        (Get-Content -LiteralPath (Join-Path $directory 'deleted.txt')) | Should -Be 'stack-forge-twin-run-1'
    }
    It 'the delete is sent to the subscription of -SubscriptionId and not to the one that the CLI is set to (the stand-in acts in its current subscription when a call names none)' {
        $directory = Join-Path $TestDrive ('az-' + [guid]::NewGuid().ToString('N'))
        $current = [guid]::NewGuid().ToString()
        $null = New-StatefulAz -Directory $directory -Stack @{ 'stack-forge-twin-run-1' = (Get-Row 'createGroup') } -CurrentSubscription $current
        $orphan = New-OrphanCheck
        $result = Invoke-ChildTeardown -AzDirectory $directory -Argument @('-RunId', 'run-1', '-SubscriptionId', $script:Sub, '-OrphanCheckPath', $orphan.Path, '-Execute', '-Confirm:$false')
        $result.Exit | Should -Be 0 -Because $result.Text
        $result.Text | Should -Match 'removed \(deleted\)'
        @(Get-Content -LiteralPath (Join-Path $directory 'deleted-in.txt')) | Should -Be @("stack-forge-twin-run-1@$($script:Sub)")
    }
    It 'answering No to the confirmation keeps the stack, even with -BypassStackOutOfSync' {
        $directory = Join-Path $TestDrive ('az-' + [guid]::NewGuid().ToString('N'))
        $null = New-StatefulAz -Directory $directory -Stack @{ 'stack-forge-twin-run-1' = (Get-Row 'createGroup') } -OutOfSync
        $orphan = New-OrphanCheck
        $result = Invoke-ChildTeardown -AzDirectory $directory -Answer 'N' -Argument @('-RunId', 'run-1', '-SubscriptionId', $script:Sub, '-OrphanCheckPath', $orphan.Path, '-Execute', '-BypassStackOutOfSync', '-Confirm')
        $result.Text | Should -Match 'not deleted \(declined or -WhatIf\)'
        @(Get-AzCall -Directory $directory | Where-Object { $_ -match '^stack sub delete' }).Count | Should -Be 0
        Test-Path -LiteralPath (Join-Path $directory 'deleted.txt') | Should -BeFalse
    }
}
