#Requires -Version 7.4
#Requires -Modules Pester

# TwinStack.psm1 (the Deployment Stack of the twin: names, the plan, the one CLI wrapper, the approval gate, the ownership proof, delete, the teardown check and create).
# Offline: Invoke-ScanAzRest and Invoke-TwinStackCli are mocked inside the module (no process is started), except for the few tests that put a stand-in az first on PATH to prove
# what the wrapper starts. Every stack answer is a documentation fixture (tests/twin-fidelity/fixtures/stack, "source": "documentation"; the three hand-written files of that folder have the documented shape and no such member): no real stack stands behind them.
# What it guards: the exact names and the run-id rule (-cmatch, \z); the plan (the four run tags of Get-ForgeRunTag, deny mode none by default, no bypass flag, the derived-template refusal);
# the wrapper (a positive list of options for four operations, the refusals, the bypass switch of a delete); the approval gate; the one ownership proof; the delete and its poll;
# the teardown check (deletes nothing); the deploy order (approval gate, lookup, what-if, ref, create, poll) and the cleanup of a deploy that does not complete; and the scans of the files of the group.

BeforeDiscovery {
    $script:BadRunId = @(
        @{ Name = 'empty'; Value = '' }
        @{ Name = 'upper case'; Value = 'Run-1' }
        @{ Name = 'starts with a dash'; Value = '-run-1' }
        @{ Name = 'underscore'; Value = 'run_1' }
        @{ Name = 'a trailing line feed'; Value = "run-1`n" }
        @{ Name = 'a zero-width space'; Value = ("run-1" + [char]0x200B) }
        @{ Name = 'a soft hyphen'; Value = ("run" + [char]0x00AD + "-1") }
        @{ Name = 'the Kelvin sign'; Value = ("run-" + [char]0x212A) }
        @{ Name = 'a space'; Value = 'run 1' }
        @{ Name = '41 characters'; Value = ('a' * 41) }
        @{ Name = 'a non-ASCII digit'; Value = ("run-" + [char]0x0663) }
    )
    $script:DerivedTemplate = @(
        @{ Name = 'a first segment'; Path = 'derived/main.bicep' }
        @{ Name = 'a middle segment'; Path = 'C:\repo\derived\twin.bicep' }
        @{ Name = 'upper case'; Path = 'C:\repo\DERIVED\twin.bicep' }
        @{ Name = 'mixed case behind a dot segment'; Path = 'C:\repo\.\Derived\twin.bicep' }
        @{ Name = 'a forward slash'; Path = 'C:/repo/derived/x/twin.bicep' }
    )
    $script:RefusedCall = @(
        @{ Name = 'group delete'; Operation = 'delete'; Argument = @('group', 'delete', '--name', 'rg-x', '--yes'); Detail = 'operation' }
        @{ Name = 'resource delete'; Operation = 'delete'; Argument = @('resource', 'delete', '--ids', 'x'); Detail = 'operation' }
        @{ Name = 'role assignment create'; Operation = 'create'; Argument = @('role', 'assignment', 'create'); Detail = 'operation' }
        @{ Name = 'a stack delete under the operation create'; Operation = 'create'; Argument = @('stack', 'sub', 'delete', '--name', 'x', '--action-on-unmanage', 'deleteAll'); Detail = 'operation' }
        @{ Name = 'a stack at group scope'; Operation = 'delete'; Argument = @('stack', 'group', 'delete', '--name', 'x', '--action-on-unmanage', 'deleteAll'); Detail = 'operation' }
        @{ Name = 'a delete with --no-wait (the delete has none)'; Operation = 'delete'; Argument = @('stack', 'sub', 'delete', '--name', 'x', '--action-on-unmanage', 'deleteAll', '--yes', '--no-wait'); Detail = 'option' }
        @{ Name = 'a delete by id'; Operation = 'delete'; Argument = @('stack', 'sub', 'delete', '--id', 'x', '--action-on-unmanage', 'deleteAll'); Detail = 'option' }
        @{ Name = 'the alias --aou'; Operation = 'delete'; Argument = @('stack', 'sub', 'delete', '--name', 'x', '--aou', 'deleteAll'); Detail = 'option' }
        @{ Name = 'a short name'; Operation = 'delete'; Argument = @('stack', 'sub', 'delete', '-n', 'x', '--action-on-unmanage', 'deleteAll'); Detail = 'option' }
        @{ Name = 'an abbreviation'; Operation = 'delete'; Argument = @('stack', 'sub', 'delete', '--name', 'x', '--action-on', 'deleteAll'); Detail = 'option' }
        @{ Name = 'the --flag=value form'; Operation = 'delete'; Argument = @('stack', 'sub', 'delete', '--name=x', '--action-on-unmanage', 'deleteAll'); Detail = 'option' }
        @{ Name = 'an option twice'; Operation = 'delete'; Argument = @('stack', 'sub', 'delete', '--name', 'x', '--name', 'y', '--action-on-unmanage', 'deleteAll'); Detail = 'option-twice' }
        @{ Name = 'a missing required option'; Operation = 'delete'; Argument = @('stack', 'sub', 'delete', '--name', 'x', '--yes'); Detail = 'missing-option' }
        @{ Name = 'a detach instead of deleteAll'; Operation = 'delete'; Argument = @('stack', 'sub', 'delete', '--name', 'x', '--action-on-unmanage', 'detachAll'); Detail = 'action-on-unmanage' }
        @{ Name = 'a switch that takes a value'; Operation = 'delete'; Argument = @('stack', 'sub', 'delete', '--name', 'x', '--action-on-unmanage', 'deleteAll', '--yes', 'true'); Detail = 'option-value' }
        @{ Name = 'an option without a value'; Operation = 'delete'; Argument = @('stack', 'sub', 'delete', '--name', '--action-on-unmanage', 'deleteAll'); Detail = 'option-value' }
        @{ Name = 'an option with two values'; Operation = 'delete'; Argument = @('stack', 'sub', 'delete', '--name', 'x', 'y', '--action-on-unmanage', 'deleteAll'); Detail = 'option-value' }
        @{ Name = 'a bare value'; Operation = 'delete'; Argument = @('stack', 'sub', 'delete', 'x', '--name', 'x', '--action-on-unmanage', 'deleteAll'); Detail = 'value' }
        @{ Name = 'a deny mode that is not one'; Operation = 'create'; Argument = @('stack', 'sub', 'create', '--name', 'x', '--location', 'westus', '--template-file', 't', '--action-on-unmanage', 'deleteAll', '--deny-settings-mode', 'denyAll'); Detail = 'deny-mode' }
        @{ Name = 'a tag without a value'; Operation = 'create'; Argument = @('stack', 'sub', 'create', '--name', 'x', '--location', 'westus', '--template-file', 't', '--action-on-unmanage', 'deleteAll', '--deny-settings-mode', 'none', '--tags', 'drillId'); Detail = 'tag' }
        @{ Name = 'a create without --deny-settings-mode'; Operation = 'create'; Argument = @('stack', 'sub', 'create', '--name', 'x', '--location', 'westus', '--template-file', 't', '--action-on-unmanage', 'deleteAll'); Detail = 'missing-option' }
        @{ Name = 'an empty argument'; Operation = 'delete'; Argument = @('stack', 'sub', 'delete', '--name', '', '--action-on-unmanage', 'deleteAll'); Detail = 'argument' }
        @{ Name = 'an ampersand'; Operation = 'delete'; Argument = @('stack', 'sub', 'delete', '--name', 'x&y', '--action-on-unmanage', 'deleteAll'); Detail = 'argument' }
        @{ Name = 'a percent sign'; Operation = 'delete'; Argument = @('stack', 'sub', 'delete', '--name', 'x%PATH%', '--action-on-unmanage', 'deleteAll'); Detail = 'argument' }
        @{ Name = 'a caret'; Operation = 'delete'; Argument = @('stack', 'sub', 'delete', '--name', 'x^y', '--action-on-unmanage', 'deleteAll'); Detail = 'argument' }
        @{ Name = 'a pipe'; Operation = 'delete'; Argument = @('stack', 'sub', 'delete', '--name', 'x|y', '--action-on-unmanage', 'deleteAll'); Detail = 'argument' }
        @{ Name = 'a redirect'; Operation = 'delete'; Argument = @('stack', 'sub', 'delete', '--name', 'x>y', '--action-on-unmanage', 'deleteAll'); Detail = 'argument' }
        @{ Name = 'a parenthesis'; Operation = 'delete'; Argument = @('stack', 'sub', 'delete', '--name', 'x(y)', '--action-on-unmanage', 'deleteAll'); Detail = 'argument' }
        @{ Name = 'a double quote'; Operation = 'delete'; Argument = @('stack', 'sub', 'delete', '--name', 'x"y', '--action-on-unmanage', 'deleteAll'); Detail = 'argument' }
        @{ Name = 'a line feed'; Operation = 'delete'; Argument = @('stack', 'sub', 'delete', '--name', "x`ny", '--action-on-unmanage', 'deleteAll'); Detail = 'argument' }
        @{ Name = 'a version call with an option'; Operation = 'version'; Argument = @('version', '--output', 'json'); Detail = 'option' }
        @{ Name = 'a what-if with an option that it has not'; Operation = 'whatif'; Argument = @('deployment', 'sub', 'what-if', '--location', 'westus', '--template-file', 't', '--name', 'x'); Detail = 'option' }
    )
    # The three operations that name a subscription, each as an otherwise complete call, and what a missing or a bad --subscription does to it (Detail is the reason of the refusal).
    $script:SubscriptionRefusal = foreach ($operation in @('create', 'delete', 'whatif')) {
        $call = switch ($operation) {
            'create' { @('stack', 'sub', 'create', '--name', 'x', '--location', 'westus', '--template-file', 't', '--action-on-unmanage', 'deleteAll', '--deny-settings-mode', 'none') }
            'delete' { @('stack', 'sub', 'delete', '--name', 'x', '--action-on-unmanage', 'deleteAll', '--yes') }
            default { @('deployment', 'sub', 'what-if', '--location', 'westus', '--template-file', 't') }
        }
        $guid = '00000000-0000-0000-0000-000000000003'
        @{ Name = "a $operation without --subscription"; Operation = $operation; Argument = $call; Detail = 'missing-option' }
        @{ Name = "a $operation with --subscription and no value after it"; Operation = $operation; Argument = ($call + @('--subscription')); Detail = 'option-value' }
        @{ Name = "a $operation with --subscription in front of the next option"; Operation = $operation; Argument = (@($call[0..2]) + @('--subscription') + @($call[3..($call.Count - 1)])); Detail = 'option-value' }
        @{ Name = "a $operation with an empty subscription"; Operation = $operation; Argument = ($call + @('--subscription', '')); Detail = 'argument' }
        @{ Name = "a $operation with two values after --subscription"; Operation = $operation; Argument = ($call + @('--subscription', $guid, $guid)); Detail = 'option-value' }
        @{ Name = "a $operation with --subscription twice"; Operation = $operation; Argument = ($call + @('--subscription', $guid, '--subscription', $guid)); Detail = 'option-twice' }
        @{ Name = "a $operation with a subscription in capitals"; Operation = $operation; Argument = ($call + @('--subscription', '00000000-0000-0000-0000-00000000000A')); Detail = 'subscription' }
        @{ Name = "a $operation with a subscription that has one capital letter"; Operation = $operation; Argument = ($call + @('--subscription', '00000000-0000-0000-0000-00000000000E')); Detail = 'subscription' }
        @{ Name = "a $operation with a subscription name that is no GUID"; Operation = $operation; Argument = ($call + @('--subscription', 'my-subscription')); Detail = 'subscription' }
        @{ Name = "a $operation with a GUID that has no dashes"; Operation = $operation; Argument = ($call + @('--subscription', '11111111111111111111111111111111')); Detail = 'subscription' }
        @{ Name = "a $operation with a GUID in braces"; Operation = $operation; Argument = ($call + @('--subscription', '{00000000-0000-0000-0000-000000000003}')); Detail = 'subscription' }
        @{ Name = "a $operation with a GUID and a trailing space"; Operation = $operation; Argument = ($call + @('--subscription', ($guid + ' '))); Detail = 'subscription' }
        @{ Name = "a $operation with a GUID and a zero-width space"; Operation = $operation; Argument = ($call + @('--subscription', ($guid + [char]0x200B))); Detail = 'subscription' }
    }
    $script:BypassForm = @(
        @{ Name = 'the long flag'; Token = '--bypass-stack-out-of-sync-error' }
        @{ Name = 'the alias'; Token = '--bse' }
        @{ Name = 'the long flag with a value'; Token = '--bypass-stack-out-of-sync-error=true' }
        @{ Name = 'the alias with a value'; Token = '--bse=true' }
        @{ Name = 'the long flag in capitals'; Token = '--BYPASS-STACK-OUT-OF-SYNC-ERROR' }
        @{ Name = 'the alias in capitals'; Token = '--BSE' }
    )
    $script:BypassOperation = @(
        @{ Operation = 'create' }
        @{ Operation = 'whatif' }
        @{ Operation = 'version' }
    )
    # A pattern of a permission that stops before the end of the required action (Target: write, delete or deny): Prefix is the pattern that must not cover it, Whole the pattern that does.
    $script:PrefixAction = @(
        @{ Case = 'an exact pattern that is a strict prefix of the delete action'; Target = 'delete'; Prefix = 'Microsoft.Resources/deploymentStacks/del'; Whole = 'Microsoft.Resources/deploymentStacks/delete' }
        @{ Case = 'an exact pattern that is a strict prefix of the write action'; Target = 'write'; Prefix = 'Microsoft.Resources/deploymentStacks/writ'; Whole = 'Microsoft.Resources/deploymentStacks/write' }
        @{ Case = 'an exact pattern that stops at the group of the manageDenySetting action'; Target = 'deny'; Prefix = 'Microsoft.Resources/deploymentStacks/manageDenySetting'; Whole = 'Microsoft.Resources/deploymentStacks/manageDenySetting/action' }
        @{ Case = 'a wildcard in the middle and a last segment that stops one character short'; Target = 'delete'; Prefix = 'Microsoft.Resources/*/delet'; Whole = 'Microsoft.Resources/*/delete' }
        @{ Case = 'a leading wildcard and a last segment that stops short of the end'; Target = 'deny'; Prefix = '*/manageDenySetting/act'; Whole = '*/manageDenySetting/action' }
    )
}

BeforeAll {
    $script:RepoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..' '..' '..')).Path
    $script:ModulesBefore = @(Get-Module -All | ForEach-Object { $_.Name })
    . (Join-Path $script:RepoRoot 'tests' 'twin-fidelity' '_common.ps1')
    $script:Lib = Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'lib'
    $script:FixtureRoot = Join-Path $script:RepoRoot 'tests' 'twin-fidelity' 'fixtures' 'stack'
    $script:ModulePath = Join-Path $script:Lib 'TwinStack.psm1'
    Import-Module (Join-Path $script:Lib 'ScanEngine.Common.psm1')
    Import-Module (Join-Path $script:Lib 'ForgeRunTag.psm1')
    Import-Module (Join-Path $script:Lib 'RestoreProvider.psm1')
    Import-Module (Join-Path $script:Lib 'StageOrchestrator.psm1')
    Import-Module $script:ModulePath

    $script:Sub = [guid]::NewGuid().ToString()
    $script:OtherSub = [guid]::NewGuid().ToString()
    $script:Now = [datetime]::new(2026, 11, 10, 9, 30, 0, [System.DateTimeKind]::Utc)
    $script:ActionWrite = 'Microsoft.Resources/deploymentStacks/write'
    $script:ActionDelete = 'Microsoft.Resources/deploymentStacks/delete'
    $script:ActionDeny = 'Microsoft.Resources/deploymentStacks/manageDenySetting/action'

    function Read-StackFixture {
        param([Parameter(Mandatory)][string]$Path)
        $text = [System.IO.File]::ReadAllText((Join-Path $script:FixtureRoot $Path)).Replace('<subscription-id>', $script:Sub).Replace('<other-subscription-id>', $script:OtherSub)
        ConvertFrom-Json -InputObject $text
    }

    # The permissions that three built-in roles grant for the stack actions, as Microsoft Learn lists their definitions: Contributor has the action * and not the action that manages deny settings,
    # Reader has */read, and Resource Policy Contributor has */read, the policy actions and Microsoft.Resources/deployments/*.
    function Get-RolePermission {
        param([Parameter(Mandatory)][ValidateSet('Contributor', 'Reader', 'Resource Policy Contributor')][string]$Name)
        $granted = if ($Name -ceq 'Contributor') { @($script:ActionWrite, $script:ActionDelete) } else { @() }
        , @([pscustomobject]@{ actions = [string[]]$granted; notActions = [string[]]@() })
    }

    function New-TestContext {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'A helper of a test.')]
        param([string]$RunId = 'run-1', [datetime]$Deadline = ([datetime]::UtcNow.AddMinutes(30)))
        $group = Get-TwinGroupName -RunId $RunId
        $vnet = "/subscriptions/$($script:Sub)/resourceGroups/$group/providers/Microsoft.Network/virtualNetworks/vnet-1"
        $stage1 = [pscustomobject]@{ data = [pscustomobject]@{ twin = [pscustomobject]@{ vnetId = $vnet } } }
        New-StageContext -Stage deploy -RunId $RunId -SubscriptionId $script:Sub -Region westus -SourceCellRg 'rg-source-1' -TwinRg $group -CellType validation-twin -ArtifactsDir (Join-Path $TestDrive 'artifacts') -Stage1Result $stage1 -DeadlineUtc $Deadline
    }

    function New-TestPlan {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'A helper of a test.')]
        param([string]$RunId = 'run-1', [string]$GroupMode = 'create', [string]$GroupName = $null, [string]$DenyMode = 'none', [string[]]$Principal = @(), [string]$Role = 'twin')
        if ($PSBoundParameters.ContainsKey('GroupName') -eq $false) { $GroupName = Get-TwinGroupName -RunId $RunId -Role $Role }
        $tags = Get-ForgeRunTag -RunId $RunId -TtlMinutes 150 -Now $script:Now
        New-TwinStackPlan -RunId $RunId -GroupName $GroupName -GroupMode $GroupMode -Region westus -TemplateFile (Join-Path $TestDrive 'main.bicep') -ParametersFile (Join-Path $TestDrive 'twin-builder.parameters.json') -Tag $tags -DenyMode $DenyMode -ExcludedPrincipal $Principal -Role $Role
    }

    function New-TestApproval {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'A helper of a test.')]
        param([string]$DenyMode = 'none', [string[]]$Principal = @(), [string[]]$Role = @('Contributor'))
        @{
            denyMode           = $DenyMode
            excludedPrincipals = $Principal
            stackApproval      = @{ principalId = [guid]::NewGuid().ToString(); scope = $script:Sub; roles = $Role; denyMode = $DenyMode; excludedPrincipals = $Principal }
        }
    }

    # A fake Azure in memory: every REST call is a read of a scripted answer (a list of steps; the last one repeats), every CLI call is a scripted exit code. Calls are logged in order.
    function New-FakeWorld {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'A helper of a test.')]
        param()
        [pscustomobject]@{
            Calls         = [System.Collections.Generic.List[string]]::new()
            Rest          = @{}
            RestIndex     = @{}
            Cli           = @{}
            CliIndex      = @{}
            CliCall       = [System.Collections.Generic.List[object]]::new()
            Context       = $null
            Cleanup       = $null
            CleanupCall   = [System.Collections.Generic.List[object]]::new()
        }
    }
    function Set-FakeRest {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'A helper of a test.')]
        param([Parameter(Mandatory)]$World, [Parameter(Mandatory)][string]$Uri, [Parameter(Mandatory)][AllowNull()][object[]]$Step)
        $key = ('GET ' + $Uri).ToLowerInvariant()
        $World.Rest[$key] = $Step
        $World.RestIndex[$key] = 0
    }
    function Set-FakeCli {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'A helper of a test.')]
        param([Parameter(Mandatory)]$World, [Parameter(Mandatory)][string]$Operation, [Parameter(Mandatory)][object[]]$Step)
        $World.Cli[$Operation] = $Step
        $World.CliIndex[$Operation] = 0
    }
    function Get-StackUri { param([string]$Name) "/subscriptions/$($script:Sub)/providers/Microsoft.Resources/deploymentStacks/$($Name)?api-version=2025-07-01" }
    function Get-GroupUri { param([string]$Name) "/subscriptions/$($script:Sub)/resourcegroups/$($Name)?api-version=2021-04-01" }
    function Get-ResourcesUri { param([string]$Name) "/subscriptions/$($script:Sub)/resourcegroups/$($Name)/resources?api-version=2021-04-01" }

    function Install-FakeWorld {
        param([Parameter(Mandatory)]$World)
        $w = $World
        Mock Invoke-ScanAzRest -ModuleName TwinStack -MockWith {
            param($Uri, $Method)
            $verb = $(if ($Method) { [string]$Method } else { 'GET' })
            $path = ($Uri -split '\?')[0]
            $w.Calls.Add("rest $verb $path")
            $key = ('{0} {1}' -f $verb, $Uri).ToLowerInvariant()
            if (-not $w.Rest.ContainsKey($key)) { throw "unexpected rest call: $key" }
            $steps = $w.Rest[$key]
            $index = [math]::Min($w.RestIndex[$key], $steps.Count - 1)
            $w.RestIndex[$key] = $w.RestIndex[$key] + 1
            $step = $steps[$index]
            if ($step -is [int]) {
                $exception = [ScanAzRestFailed]::new(1, $step, 'Code', [string[]]@(), "az rest failed: exit code 1, status $step, service code Code.")
                throw [System.Management.Automation.ErrorRecord]::new($exception, 'ScanAzRestFailed', [System.Management.Automation.ErrorCategory]::InvalidOperation, $null)
            }
            if ($step -is [string] -and $step -ceq 'deadline') {
                throw [System.Management.Automation.ErrorRecord]::new([ScanDeadlineExceeded]::new('deadline'), 'ScanDeadlineExceeded', [System.Management.Automation.ErrorCategory]::InvalidOperation, $null)
            }
            $step
        }.GetNewClosure()
        Mock Invoke-TwinStackCli -ModuleName TwinStack -MockWith {
            param($Operation, $Arguments, $BypassStackOutOfSync)
            $count = $(if ($null -ne $w.Context) { @($w.Context.Restore.CleanupRefs).Count } else { -1 })
            $w.Calls.Add("cli $Operation")
            $w.CliCall.Add([pscustomobject]@{ Operation = $Operation; Argument = @($Arguments); Bypass = [bool]$BypassStackOutOfSync; RefCount = $count })
            if (-not $w.Cli.ContainsKey($Operation)) { return [pscustomobject]@{ ExitCode = 0; Output = '' } }
            $steps = $w.Cli[$Operation]
            $index = [math]::Min($w.CliIndex[$Operation], $steps.Count - 1)
            $w.CliIndex[$Operation] = $w.CliIndex[$Operation] + 1
            $steps[$index]
        }.GetNewClosure()
        Mock Invoke-RestoreCleanup -ModuleName TwinStack -MockWith {
            param($CleanupRefs)
            $w.Calls.Add('cleanup')
            $w.CleanupCall.Add([pscustomobject]@{ Ref = @($CleanupRefs) })
            if ($null -ne $w.Cleanup) { return $w.Cleanup }
            [pscustomobject]@{ removed = @($CleanupRefs | ForEach-Object { [pscustomobject]@{ kind = $_.kind; resourceId = $_.resourceId; reason = 'deleted' } }); failed = @(); skipped = @(); wouldRemove = @() }
        }.GetNewClosure()
    }

    # A zero poll interval, and a clock that moves on one second at each sleep: a poll that never ends (a stack that is not removed, a mutant that skips the proof) fails at the deadline of the context instead of hanging.
    function New-ZeroWait {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'A helper of a test.')]
        param()
        $clock = @{ Now = [datetime]::UtcNow; Sleeps = [System.Collections.Generic.List[double]]::new() }
        $wait = New-TwinStackWait -PollSeconds 0 -Sleep { param([double]$Seconds) $clock.Sleeps.Add($Seconds); $clock.Now = $clock.Now.AddSeconds([math]::Max($Seconds, 1.0)) }.GetNewClosure() -UtcNow { $clock.Now }.GetNewClosure()
        [pscustomobject]@{ Wait = $wait; Clock = $clock }
    }

    # An az stand-in first on PATH (both az.cmd and an executable az for Linux): it records its arguments, prints what the test says and exits with the code that the test says.
    function New-AzStandIn {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'A helper of a test.')]
        param([Parameter(Mandatory)][string]$Directory, [int]$ExitCode = 0, [string]$Output = 'stand-in')
        $null = New-Item -ItemType Directory -Force -Path $Directory
        $log = Join-Path $Directory 'az-args.log'
        $utf8 = [System.Text.UTF8Encoding]::new($false)
        if ($IsWindows) {
            [System.IO.File]::WriteAllText((Join-Path $Directory 'az.cmd'), "@echo off`r`necho %*>>`"$log`"`r`necho $Output`r`nexit /b $ExitCode`r`n", $utf8)
        }
        else {
            $script = Join-Path $Directory 'az'
            [System.IO.File]::WriteAllText($script, "#!/bin/sh`necho `"`$*`" >> `"$log`"`necho `"$Output`"`nexit $ExitCode`n", $utf8)
            [System.IO.File]::SetUnixFileMode($script, [System.IO.UnixFileMode]::UserRead -bor [System.IO.UnixFileMode]::UserWrite -bor [System.IO.UnixFileMode]::UserExecute)
        }
        $log
    }

    # The syntax-tree scans of the group, with the planted-text controls in the tests below (a scan that cannot fail proves nothing).
    function ConvertTo-ScanTree {
        param([Parameter(Mandatory)][string]$Text)
        $tokens = $null; $parseErrors = $null
        $tree = [System.Management.Automation.Language.Parser]::ParseInput($Text, [ref]$tokens, [ref]$parseErrors)
        if ($parseErrors.Count -gt 0) { throw "Parse error: $($parseErrors[0].Message)" }
        $tree
    }
    function Get-EnclosingFunction {
        param([Parameter(Mandatory)][System.Management.Automation.Language.Ast]$Node)
        for ($parent = $Node.Parent; $parent; $parent = $parent.Parent) { if ($parent -is [System.Management.Automation.Language.FunctionDefinitionAst]) { return $parent.Name } }
        '(script)'
    }
    function Find-StringLiteral {
        param([Parameter(Mandatory)]$Tree, [Parameter(Mandatory)][string]$Pattern)
        $isText = { param($n) $n -is [System.Management.Automation.Language.StringConstantExpressionAst] -or $n -is [System.Management.Automation.Language.ExpandableStringExpressionAst] }
        @($Tree.FindAll($isText, $true) | Where-Object { $_.Value -cmatch $Pattern -or $_.Value -match $Pattern } | ForEach-Object { [pscustomobject]@{ Line = $_.Extent.StartLineNumber; Function = (Get-EnclosingFunction $_); Text = $_.Value } })
    }
    function Find-CommandCall {
        param([Parameter(Mandatory)]$Tree, [Parameter(Mandatory)][string]$NamePattern)
        @($Tree.FindAll({ param($n) $n -is [System.Management.Automation.Language.CommandAst] }, $true) | Where-Object { $_.GetCommandName() -match $NamePattern } | ForEach-Object { [pscustomobject]@{ Line = $_.Extent.StartLineNumber; Function = (Get-EnclosingFunction $_); Text = $_.GetCommandName(); Ast = $_ } })
    }
    function Get-ScriptStringArray {
        param([Parameter(Mandatory)][string]$Path, [Parameter(Mandatory)][string]$VariableName)
        $tree = ConvertTo-ScanTree -Text ([System.IO.File]::ReadAllText($Path))
        $assign = $tree.Find({ param($n) $n -is [System.Management.Automation.Language.AssignmentStatementAst] -and $n.Left -is [System.Management.Automation.Language.VariableExpressionAst] -and $n.Left.VariablePath.UserPath -ceq $VariableName }, $true)
        if (-not $assign) { throw "No assignment to `$$VariableName in $Path." }
        @($assign.Right.FindAll({ param($n) $n -is [System.Management.Automation.Language.StringConstantExpressionAst] }, $true) | ForEach-Object { $_.Value })
    }
    # The one place rule of the bypass flag: the hits of the flag and its alias as string literals, as {File, Function}. The list is kept whole with a unary comma: read it by a plain assignment.
    function Find-BypassSite {
        param([Parameter(Mandatory)][hashtable]$Source)
        $hits = [System.Collections.Generic.List[object]]::new()
        foreach ($file in $Source.Keys) {
            foreach ($hit in @(Find-StringLiteral -Tree (ConvertTo-ScanTree -Text $Source[$file]) -Pattern '--(bypass-stack-out-of-sync-error|bse)\b')) { $hits.Add([pscustomobject]@{ File = $file; Function = $hit.Function }) }
        }
        , $hits.ToArray()
    }
    function Get-ProductSource {
        $root = Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline'
        $files = [ordered]@{
            'TwinStack.psm1'              = Join-Path $root 'lib' 'TwinStack.psm1'
            'Invoke-TwinStackTeardown.ps1' = Join-Path $root 'Invoke-TwinStackTeardown.ps1'
            'twin-stack.ps1 (deploy)'     = Join-Path $root 'stage-modules' 'deploy' 'twin-stack.ps1'
            'twin-stack.ps1 (cleanup)'    = Join-Path $root 'stage-modules' 'restore' 'cleanup' 'twin-stack.ps1'
        }
        $source = [ordered]@{}
        foreach ($name in $files.Keys) { if (Test-Path -LiteralPath $files[$name]) { $source[$name] = [System.IO.File]::ReadAllText($files[$name]) } }
        $source
    }
}

AfterAll {
    Remove-TwinFidelityModuleSince -Before $script:ModulesBefore -RepoRoot $script:RepoRoot
}

Describe 'the names are exact and derived from the run id' {
    It 'Get-TwinStackName gives stack-forge-twin- and the run id and, for the disposable source, stack-forge-twin-src- and the run id' {
        Get-TwinStackName -RunId 'run-1' | Should -BeExactly 'stack-forge-twin-run-1'
        Get-TwinStackName -RunId 'run-1' -Role twin | Should -BeExactly 'stack-forge-twin-run-1'
        Get-TwinStackName -RunId 'run-1' -Role source | Should -BeExactly 'stack-forge-twin-src-run-1'
    }
    It 'Get-TwinGroupName gives rg-forge-dt-16c- and the run id and, for the disposable source, rg-forge-dt-16c-src- and the run id' {
        Get-TwinGroupName -RunId 'run-1' | Should -BeExactly 'rg-forge-dt-16c-run-1'
        Get-TwinGroupName -RunId 'run-1' -Role source | Should -BeExactly 'rg-forge-dt-16c-src-run-1'
    }
    It 'accepts the first and the last length of a run id: 1 and 40 characters' {
        Get-TwinStackName -RunId 'a' | Should -BeExactly 'stack-forge-twin-a'
        Get-TwinGroupName -RunId ('a' * 40) | Should -BeExactly ('rg-forge-dt-16c-' + ('a' * 40))
        Get-TwinGroupName -RunId '0-9' | Should -BeExactly 'rg-forge-dt-16c-0-9'
    }
    It 'refuses a run id that is <Name> with the typed TwinStackPlanRefused (customer-config)' -ForEach $script:BadRunId {
        $value = $Value
        $thrown = $null
        try { $null = Get-TwinStackName -RunId $value } catch { $thrown = $_ }
        $thrown | Should -Not -BeNullOrEmpty
        $thrown.FullyQualifiedErrorId | Should -BeExactly 'TwinStackPlanRefused'
        $thrown.Exception.Reason | Should -BeExactly 'customer-config'
        $thrown.Exception.Detail | Should -BeExactly 'run-id'
        { Get-TwinGroupName -RunId $value } | Should -Throw
    }
    It 'refuses a role that carries an ignorable character' {
        { Get-TwinStackName -RunId 'run-1' -Role ('twin' + [char]0x200B) } | Should -Throw
        { Get-TwinGroupName -RunId 'run-1' -Role ('source' + [char]0x00AD) } | Should -Throw
    }
}

Describe 'Test-TwinGroupAdoptable decides create, adopt or a conflict' {
    It 'an absent group with the exact derived name is create (both roles)' {
        $state = Read-StackFixture 'group-state/absent.json'
        (Test-TwinGroupAdoptable -GroupState $state -RunId 'run-1' -Group 'rg-forge-dt-16c-run-1').Mode | Should -BeExactly 'create'
        (Test-TwinGroupAdoptable -GroupState $state -RunId 'run-1' -Group 'rg-forge-dt-16c-src-run-1').Mode | Should -BeExactly 'create'
    }
    It 'an absent group that has another name is a conflict with the reason group-name' {
        $state = Read-StackFixture 'group-state/absent.json'
        foreach ($name in @('rg-forge-dt-16c-other', 'rg-forge-dt-run-1', 'RG-FORGE-DT-16C-RUN-1', 'rg-forge-dt-16c-run-2')) {
            $answer = Test-TwinGroupAdoptable -GroupState $state -RunId 'run-1' -Group $name
            $answer.Mode | Should -BeNullOrEmpty
            $answer.Reason | Should -BeExactly 'group-name'
        }
    }
    It 'a group that carries this run drillId and an allowed prefix is adopt' {
        $answer = Test-TwinGroupAdoptable -GroupState (Read-StackFixture 'group-state/present-own.json') -RunId 'run-1' -Group 'rg-forge-dt-run-1'
        $answer.Mode | Should -BeExactly 'adopt'
        $answer.Reason | Should -BeNullOrEmpty
    }
    It 'a group with another run drillId is other-run, with none is no-run-tag, and outside the prefixes is prefix' {
        (Test-TwinGroupAdoptable -GroupState (Read-StackFixture 'group-state/present-other-run.json') -RunId 'run-1' -Group 'rg-forge-dt-run-1').Reason | Should -BeExactly 'other-run'
        (Test-TwinGroupAdoptable -GroupState (Read-StackFixture 'group-state/present-no-tag.json') -RunId 'run-1' -Group 'rg-forge-dt-run-1').Reason | Should -BeExactly 'no-run-tag'
        (Test-TwinGroupAdoptable -GroupState (Read-StackFixture 'group-state/present-bad-prefix.json') -RunId 'run-1' -Group 'rg-app-run-1').Reason | Should -BeExactly 'prefix'
    }
    It 'a protected group is refused even when it carries the tag' {
        $state = Read-StackFixture 'group-state/present-own.json'
        (Test-TwinGroupAdoptable -GroupState $state -RunId 'run-1' -Group 'rg-forge-cell-1').Reason | Should -BeExactly 'prefix'
    }
    It 'the source group is a conflict, whatever its tag and its prefix, and its name is compared without regard to letter case' {
        $state = Read-StackFixture 'group-state/present-own.json'
        (Test-TwinGroupAdoptable -GroupState $state -RunId 'run-1' -Group 'rg-forge-dt-run-1' -SourceCellRg 'rg-forge-dt-run-1').Reason | Should -BeExactly 'source-group'
        (Test-TwinGroupAdoptable -GroupState $state -RunId 'run-1' -Group 'rg-forge-dt-run-1' -SourceCellRg 'RG-FORGE-DT-RUN-1').Reason | Should -BeExactly 'source-group'
        (Test-TwinGroupAdoptable -GroupState (Read-StackFixture 'group-state/absent.json') -RunId 'run-1' -Group 'rg-forge-dt-16c-run-1' -SourceCellRg 'rg-forge-dt-16c-run-1').Reason | Should -BeExactly 'source-group'
    }
    It 'a group that holds a resource of another run is other-run' {
        $state = Read-StackFixture 'group-state/present-own.json'
        $state.resources = @([pscustomobject]@{ id = 'x'; tags = [pscustomobject]@{ drillId = 'run-2' } })
        (Test-TwinGroupAdoptable -GroupState $state -RunId 'run-1' -Group 'rg-forge-dt-run-1').Reason | Should -BeExactly 'other-run'
        $state.resources = @([pscustomobject]@{ id = 'x'; tags = [pscustomobject]@{ drillId = 'run-1' } }, [pscustomobject]@{ id = 'y'; tags = $null })
        (Test-TwinGroupAdoptable -GroupState $state -RunId 'run-1' -Group 'rg-forge-dt-run-1').Mode | Should -BeExactly 'adopt'
    }
    It 'compares the run tag ordinally and the tag name without regard to letter case' {
        $state = Read-StackFixture 'group-state/present-own.json'
        foreach ($value in @('RUN-1', ('run-1' + [char]0x200B), ('run' + [char]0x00AD + '-1'), 'run-1 ')) {
            $state.tags = [pscustomobject]@{ drillId = $value }
            (Test-TwinGroupAdoptable -GroupState $state -RunId 'run-1' -Group 'rg-forge-dt-run-1').Reason | Should -BeExactly 'other-run' -Because "the value '$([regex]::Replace($value, '[^\x20-\x7E]', '?'))'"
        }
        $state.tags = [pscustomobject]@{ DRILLID = 'run-1' }
        (Test-TwinGroupAdoptable -GroupState $state -RunId 'run-1' -Group 'rg-forge-dt-run-1').Mode | Should -BeExactly 'adopt'
        $state.tags = [System.Collections.Generic.Dictionary[string, object]]::new([System.StringComparer]::Ordinal)
        $state.tags['drillId'] = 'run-1'
        $state.tags['DRILLID'] = 'run-1'
        (Test-TwinGroupAdoptable -GroupState $state -RunId 'run-1' -Group 'rg-forge-dt-run-1').Reason | Should -BeExactly 'no-run-tag' -Because 'two names that differ only by case are ambiguous'
    }
    It 'refuses a run id that is not a run id' {
        { Test-TwinGroupAdoptable -GroupState (Read-StackFixture 'group-state/absent.json') -RunId 'Run-1' -Group 'rg-forge-dt-16c-run-1' } | Should -Throw
    }
}

Describe 'Test-TwinStackApproval is the gate that fails closed' {
    BeforeAll {
        $script:Ctx = [pscustomobject]@{ SubscriptionId = $script:Sub }
        # The verdict of the gate for deny mode denyDelete, which needs all three actions, over one permission entry.
        function Get-DenyDeleteVerdict {
            param([Parameter(Mandatory)][string[]]$Action, [string[]]$NotAction = @())
            Test-TwinStackApproval -Options (New-TestApproval -DenyMode denyDelete) -Context $script:Ctx -EffectivePermission @([pscustomobject]@{ actions = $Action; notActions = $NotAction })
        }
    }
    It 'Contributor passes for the default deny mode none (the unattended configuration)' {
        $answer = Test-TwinStackApproval -Options (New-TestApproval) -Context $script:Ctx -EffectivePermission (Get-RolePermission 'Contributor')
        $answer.Ok | Should -BeTrue
        $answer.Reason | Should -BeNullOrEmpty
        @($answer.Missing).Count | Should -Be 0
    }
    It 'a permission set that holds only the stack write and delete actions passes for none and gives missing-action for denyDelete' {
        $permission = @([pscustomobject]@{ actions = @($script:ActionWrite, $script:ActionDelete); notActions = @() })
        (Test-TwinStackApproval -Options (New-TestApproval) -Context $script:Ctx -EffectivePermission $permission).Ok | Should -BeTrue
        $answer = Test-TwinStackApproval -Options (New-TestApproval -DenyMode denyDelete) -Context $script:Ctx -EffectivePermission $permission
        $answer.Ok | Should -BeFalse
        $answer.Reason | Should -BeExactly 'role'
        $answer.Detail | Should -BeExactly 'missing-action'
        @($answer.Missing) | Should -Be @($script:ActionDeny)
    }
    It 'Reader and Resource Policy Contributor miss both actions' {
        foreach ($name in @('Reader', 'Resource Policy Contributor')) {
            $answer = Test-TwinStackApproval -Options (New-TestApproval -Role @($name)) -Context $script:Ctx -EffectivePermission (Get-RolePermission $name)
            $answer.Detail | Should -BeExactly 'missing-action'
            @($answer.Missing).Count | Should -Be 2
        }
    }
    It 'denyDelete needs manageDenySetting: Contributor misses it, a holder of the three actions passes' {
        $miss = Test-TwinStackApproval -Options (New-TestApproval -DenyMode denyDelete) -Context $script:Ctx -EffectivePermission (Get-RolePermission 'Contributor')
        $miss.Detail | Should -BeExactly 'missing-action'
        @($miss.Missing) | Should -Be @($script:ActionDeny)
        $owner = @([pscustomobject]@{ actions = @($script:ActionWrite, $script:ActionDelete, $script:ActionDeny); notActions = @() })
        (Test-TwinStackApproval -Options (New-TestApproval -DenyMode denyDelete -Role @('a custom role')) -Context $script:Ctx -EffectivePermission $owner).Ok | Should -BeTrue
    }
    It 'matches a required action against the wildcard patterns of actions and subtracts notActions' {
        $options = New-TestApproval
        (Test-TwinStackApproval -Options $options -Context $script:Ctx -EffectivePermission @([pscustomobject]@{ actions = @('*'); notActions = @() })).Ok | Should -BeTrue
        (Test-TwinStackApproval -Options $options -Context $script:Ctx -EffectivePermission @([pscustomobject]@{ actions = @('Microsoft.Resources/*'); notActions = @() })).Ok | Should -BeTrue
        (Test-TwinStackApproval -Options $options -Context $script:Ctx -EffectivePermission @([pscustomobject]@{ actions = @('microsoft.resources/deploymentstacks/*'); notActions = @() })).Ok | Should -BeTrue
        (Test-TwinStackApproval -Options $options -Context $script:Ctx -EffectivePermission @([pscustomobject]@{ actions = @('Microsoft.Resources/deploymentStacks/read'); notActions = @() })).Ok | Should -BeFalse
        $subtract = Test-TwinStackApproval -Options $options -Context $script:Ctx -EffectivePermission @([pscustomobject]@{ actions = @('*'); notActions = @('Microsoft.Resources/deploymentStacks/delete') })
        $subtract.Ok | Should -BeFalse
        @($subtract.Missing) | Should -Be @($script:ActionDelete)
        $subtractAll = Test-TwinStackApproval -Options $options -Context $script:Ctx -EffectivePermission @([pscustomobject]@{ actions = @('*'); notActions = @('Microsoft.Resources/deploymentStacks/*') })
        @($subtractAll.Missing).Count | Should -Be 2
        $split = @([pscustomobject]@{ actions = @($script:ActionWrite); notActions = @() }, [pscustomobject]@{ actions = @($script:ActionDelete); notActions = @() })
        (Test-TwinStackApproval -Options $options -Context $script:Ctx -EffectivePermission $split).Ok | Should -BeTrue
        (Test-TwinStackApproval -Options $options -Context $script:Ctx -EffectivePermission @()).Detail | Should -BeExactly 'missing-action'
        (Test-TwinStackApproval -Options $options -Context $script:Ctx -EffectivePermission @([pscustomobject]@{ actions = @('Microsoft.Resources/deploymentStacks/write*x'); notActions = @() })).Ok | Should -BeFalse
    }
    It 'a pattern of actions covers a required action whole and never as the start of it: <Case>' -ForEach $script:PrefixAction {
        $required = @{ write = $script:ActionWrite; delete = $script:ActionDelete; deny = $script:ActionDeny }
        $exact = [string[]]@($required.Keys | Where-Object { $_ -cne $Target } | Sort-Object | ForEach-Object { $required[$_] })
        $refused = Get-DenyDeleteVerdict -Action ($exact + $Prefix)
        $refused.Ok | Should -BeFalse
        $refused.Reason | Should -BeExactly 'role'
        $refused.Detail | Should -BeExactly 'missing-action'
        @($refused.Missing) | Should -Be @($required[$Target])
        (Get-DenyDeleteVerdict -Action ($exact + ($Prefix + '*'))).Ok | Should -BeTrue
        (Get-DenyDeleteVerdict -Action ($exact + $Whole)).Ok | Should -BeTrue
    }
    It 'a pattern of notActions subtracts the actions that it spans whole and none that it only starts: <Case>' -ForEach $script:PrefixAction {
        $required = @{ write = $script:ActionWrite; delete = $script:ActionDelete; deny = $script:ActionDeny }
        $starts = Get-DenyDeleteVerdict -Action @('*') -NotAction @($Prefix)
        $starts.Ok | Should -BeTrue
        @($starts.Missing).Count | Should -Be 0
        $subtracted = Get-DenyDeleteVerdict -Action @('*') -NotAction @($Prefix + '*')
        $subtracted.Ok | Should -BeFalse
        @($subtracted.Missing) | Should -Be @($required[$Target])
        $spanned = Get-DenyDeleteVerdict -Action @('*') -NotAction @($Whole)
        @($spanned.Missing) | Should -Be @($required[$Target])
    }
    It 'refuses an approval record that is absent or incomplete: stack-permission-not-approved, before any permission is read' {
        $full = New-TestApproval
        $cases = [System.Collections.Generic.List[object]]::new()
        $cases.Add(@{ denyMode = 'none' })
        $cases.Add($null)
        $cases.Add(@{ denyMode = 'none'; stackApproval = 'yes' })
        $cases.Add(@{ denyMode = 'none'; stackApproval = @(1, 2) })
        foreach ($member in @('principalId', 'scope', 'denyMode', 'excludedPrincipals', 'roles')) {
            $copy = New-TestApproval
            $copy.stackApproval.Remove($member)
            $cases.Add($copy)
        }
        $noRoles = New-TestApproval -Role @()
        $cases.Add($noRoles)
        $badPrincipal = New-TestApproval
        $badPrincipal.stackApproval.principalId = 'not-a-guid'
        $cases.Add($badPrincipal)
        foreach ($case in $cases) {
            $answer = Test-TwinStackApproval -Options $case -Context $script:Ctx -EffectivePermission (Get-RolePermission 'Contributor')
            $answer.Ok | Should -BeFalse
            $answer.Reason | Should -BeExactly 'role'
            $answer.Detail | Should -BeExactly 'stack-permission-not-approved'
        }
        $withActions = New-TestApproval -Role @()
        $withActions.stackApproval.actions = @($script:ActionWrite, $script:ActionDelete)
        (Test-TwinStackApproval -Options $withActions -Context $script:Ctx -EffectivePermission (Get-RolePermission 'Contributor')).Ok | Should -BeTrue
        (Test-TwinStackApproval -Options $full -Context $script:Ctx -EffectivePermission (Get-RolePermission 'Contributor') -RecordOnly).Ok | Should -BeTrue
        (Test-TwinStackApproval -Options $full -Context $script:Ctx -EffectivePermission @() -RecordOnly).Ok | Should -BeTrue
        (Test-TwinStackApproval -Options @{ denyMode = 'none' } -Context $script:Ctx -RecordOnly).Detail | Should -BeExactly 'stack-permission-not-approved'
    }
    It 'refuses a scope that is not the lower-case subscription of the context, compared ordinally' {
        foreach ($scope in @($script:OtherSub, $script:Sub.ToUpperInvariant(), ($script:Sub + [char]0x200B), "/subscriptions/$($script:Sub)", '')) {
            $options = New-TestApproval
            $options.stackApproval.scope = $scope
            (Test-TwinStackApproval -Options $options -Context $script:Ctx -EffectivePermission (Get-RolePermission 'Contributor')).Detail | Should -BeExactly 'stack-permission-not-approved'
        }
    }
    It 'refuses a record whose denyMode or exclusion list differs from the options of the module' {
        $options = New-TestApproval
        $options.stackApproval.denyMode = 'denyDelete'
        (Test-TwinStackApproval -Options $options -Context $script:Ctx -EffectivePermission (Get-RolePermission 'Contributor')).Detail | Should -BeExactly 'stack-permission-not-approved'
        $principal = [guid]::NewGuid().ToString()
        $differs = New-TestApproval -Principal @($principal)
        $differs.stackApproval.excludedPrincipals = @([guid]::NewGuid().ToString())
        (Test-TwinStackApproval -Options $differs -Context $script:Ctx -EffectivePermission (Get-RolePermission 'Contributor')).Detail | Should -BeExactly 'stack-permission-not-approved'
        $missingInRecord = New-TestApproval -Principal @($principal)
        $missingInRecord.stackApproval.excludedPrincipals = @()
        (Test-TwinStackApproval -Options $missingInRecord -Context $script:Ctx -EffectivePermission (Get-RolePermission 'Contributor')).Detail | Should -BeExactly 'stack-permission-not-approved'
        $same = New-TestApproval -Principal @($principal)
        (Test-TwinStackApproval -Options $same -Context $script:Ctx -EffectivePermission (Get-RolePermission 'Contributor')).Ok | Should -BeTrue
        $actions = New-TestApproval
        $actions.excludedActions = @('Microsoft.Authorization/*/read')
        $actions.stackApproval.excludedActions = @('Microsoft.Compute/*/read')
        (Test-TwinStackApproval -Options $actions -Context $script:Ctx -EffectivePermission (Get-RolePermission 'Contributor')).Detail | Should -BeExactly 'stack-permission-not-approved'
    }
    It 'denyWriteAndDelete without an explicit excluded principal is refused, with one it needs manageDenySetting' {
        $none = New-TestApproval -DenyMode denyWriteAndDelete
        (Test-TwinStackApproval -Options $none -Context $script:Ctx -EffectivePermission @([pscustomobject]@{ actions = @('*'); notActions = @() })).Detail | Should -BeExactly 'stack-permission-not-approved'
        $one = New-TestApproval -DenyMode denyWriteAndDelete -Principal @([guid]::NewGuid().ToString())
        (Test-TwinStackApproval -Options $one -Context $script:Ctx -EffectivePermission (Get-RolePermission 'Contributor')).Detail | Should -BeExactly 'missing-action'
        (Test-TwinStackApproval -Options $one -Context $script:Ctx -EffectivePermission @([pscustomobject]@{ actions = @('*'); notActions = @() })).Ok | Should -BeTrue
    }
    It 'an approval that names Azure Deployment Stack Owner is refused, in any letter case (no identity receives it)' {
        foreach ($name in @('Azure Deployment Stack Owner', 'azure deployment stack owner', 'AZURE DEPLOYMENT STACK OWNER')) {
            $options = New-TestApproval -Role @('Contributor', $name)
            $answer = Test-TwinStackApproval -Options $options -Context $script:Ctx -EffectivePermission @([pscustomobject]@{ actions = @('*'); notActions = @() })
            $answer.Ok | Should -BeFalse
            $answer.Detail | Should -BeExactly 'stack-permission-not-approved'
        }
        $similar = New-TestApproval -Role @('Azure Deployment Stack Owner 2')
        (Test-TwinStackApproval -Options $similar -Context $script:Ctx -EffectivePermission (Get-RolePermission 'Contributor')).Ok | Should -BeTrue
    }
    It 'refuses a deny mode that is not one of the three' {
        foreach ($mode in @('Deny', 'denydelete', ('none' + [char]0x200B), '')) {
            $options = New-TestApproval -DenyMode $mode
            (Test-TwinStackApproval -Options $options -Context $script:Ctx -EffectivePermission (Get-RolePermission 'Contributor')).Detail | Should -BeExactly 'stack-permission-not-approved' -Because "the mode '$([regex]::Replace($mode, '[^\x20-\x7E]', '?'))'"
        }
    }
}

Describe 'New-TwinStackPlan builds the argument arrays over plain values' {
    BeforeAll {
        $script:Tags = Get-ForgeRunTag -RunId 'run-1' -TtlMinutes 150 -Now $script:Now
        $script:TemplatePath = Join-Path $TestDrive 'main.bicep'
        $script:ParametersPath = Join-Path $TestDrive 'twin-builder.parameters.json'
    }
    It 'the default plan is exactly this argument array, with deny mode none and the four run tags of Get-ForgeRunTag' {
        $plan = New-TestPlan
        $expected = @('stack', 'sub', 'create', '--name', 'stack-forge-twin-run-1', '--location', 'westus', '--template-file', $script:TemplatePath, '--parameters', ('@' + $script:ParametersPath),
            '--action-on-unmanage', 'deleteAll', '--deny-settings-mode', 'none', '--tags', 'drillId=run-1', 'forge-drill-id=run-1', 'forge-expires-utc=2026-11-10T12:00:00Z', 'forge-ttl-minutes=150', '--yes', '--no-wait')
        $plan.Operation | Should -BeExactly 'create'
        @($plan.Arguments).Count | Should -Be $expected.Count
        for ($i = 0; $i -lt $expected.Count; $i++) { $plan.Arguments[$i] | Should -BeExactly $expected[$i] }
        $plan.DenyMode | Should -BeExactly 'none'
        $plan.StackName | Should -BeExactly 'stack-forge-twin-run-1'
        $plan.GroupMode | Should -BeExactly 'create'
    }
    It 'a plan built without the deny option carries deny mode none by the default of the function itself, and an empty or null option is none too' {
        $tags = Get-ForgeRunTag -RunId 'run-1' -TtlMinutes 150 -Now $script:Now
        $common = @{ RunId = 'run-1'; GroupName = 'rg-forge-dt-16c-run-1'; GroupMode = 'create'; Region = 'westus'; TemplateFile = $script:TemplatePath; ParametersFile = $script:ParametersPath; Tag = $tags }
        foreach ($plan in @((New-TwinStackPlan @common), (New-TwinStackPlan @common -DenyMode ''), (New-TwinStackPlan @common -DenyMode $null))) {
            $plan.DenyMode | Should -BeExactly 'none'
            @($plan.Arguments)[@($plan.Arguments).IndexOf('--deny-settings-mode') + 1] | Should -BeExactly 'none'
        }
    }
    It 'the stack --tags equal the real Get-ForgeRunTag output, whatever the order of its keys, with no role tag and no lab tag' {
        $plan = New-TestPlan
        $index = [array]::IndexOf([string[]]$plan.Arguments, '--tags')
        $items = @($plan.Arguments[($index + 1)..($plan.Arguments.Count - 3)])
        $items.Count | Should -Be 4
        $fromPlan = @{}
        foreach ($item in $items) { $pair = $item.Split('=', 2); $fromPlan[$pair[0]] = $pair[1] }
        $fromPlan.Count | Should -Be $script:Tags.Count
        foreach ($key in $script:Tags.Keys) { $fromPlan[$key] | Should -BeExactly $script:Tags[$key] }
        $role = 'forge-' + 'role'
        $lab = 'forge-' + 'lab'
        @($plan.Arguments | Where-Object { $_ -match "^($role|$lab)=" }).Count | Should -Be 0
    }
    It 'the what-if arguments are the documented ones' {
        $plan = New-TestPlan
        $expected = @('deployment', 'sub', 'what-if', '--location', 'westus', '--template-file', $script:TemplatePath, '--parameters', ('@' + $script:ParametersPath), '--no-pretty-print', '--only-show-errors')
        @($plan.WhatIfArguments) | Should -Be $expected
    }
    It 'denyDelete is emitted only when asked for, and the default is never denyDelete' {
        (New-TestPlan -DenyMode denyDelete).Arguments | Should -Contain 'denyDelete'
        (New-TestPlan).Arguments | Should -Not -Contain 'denyDelete'
        (New-TestPlan).Arguments | Should -Not -Contain 'denyWriteAndDelete'
    }
    It 'denyWriteAndDelete needs one to five explicit excluded principals: none and six are customer-config (deny-needs-principals)' {
        $thrown = $null
        try { $null = New-TestPlan -DenyMode denyWriteAndDelete } catch { $thrown = $_ }
        $thrown.FullyQualifiedErrorId | Should -BeExactly 'TwinStackPlanRefused'
        $thrown.Exception.Reason | Should -BeExactly 'customer-config'
        $thrown.Exception.Detail | Should -BeExactly 'deny-needs-principals'
        $guid = { [guid]::NewGuid().ToString() }
        $one = New-TestPlan -DenyMode denyWriteAndDelete -Principal @(& $guid)
        $one.Arguments | Should -Contain '--deny-settings-excluded-principals'
        (New-TestPlan -DenyMode denyWriteAndDelete -Principal @(1..5 | ForEach-Object { & $guid })).Arguments | Should -Contain 'denyWriteAndDelete'
        { New-TestPlan -DenyMode denyWriteAndDelete -Principal @(1..6 | ForEach-Object { & $guid }) } | Should -Throw
        { New-TestPlan -DenyMode denyDelete -Principal @(1..6 | ForEach-Object { & $guid }) } | Should -Throw
        { New-TestPlan -DenyMode denyWriteAndDelete -Principal @('not-a-guid') } | Should -Throw
    }
    It 'at most 200 excluded actions: 200 pass, 201 are refused, and an action name must look like one' {
        $tags = $script:Tags
        $make = { param([int]$Count, [string[]]$Name) New-TwinStackPlan -RunId 'run-1' -GroupName 'rg-forge-dt-16c-run-1' -GroupMode create -Region westus -TemplateFile $script:TemplatePath -ParametersFile $script:ParametersPath -Tag $tags -ExcludedAction $(if ($Name) { $Name } else { @(1..$Count | ForEach-Object { "Microsoft.Compute/virtualMachines/action$_/read" }) }) }
        { & $make 200 } | Should -Not -Throw
        { & $make 201 } | Should -Throw
        { & $make 1 -Name @('bad action with spaces') } | Should -Throw
        (& $make 2).Arguments | Should -Contain '--deny-settings-excluded-actions'
    }
    It 'refuses a deny mode that is not one of the three, in any spelling' {
        foreach ($mode in @('Deny', 'denydelete', ('none' + [char]0x200B), 'denyAll')) { { New-TestPlan -DenyMode $mode } | Should -Throw }
    }
    It 'never emits the out-of-sync bypass flag, in any variant of the plan' {
        $plans = @((New-TestPlan), (New-TestPlan -DenyMode denyDelete), (New-TestPlan -DenyMode denyWriteAndDelete -Principal @([guid]::NewGuid().ToString())), (New-TestPlan -Role source),
            (New-TestPlan -GroupMode adopt -GroupName 'rg-forge-dt-run-1'))
        foreach ($plan in $plans) {
            @($plan.Arguments | Where-Object { $_ -match '(?i)bypass|^--bse' }).Count | Should -Be 0
            @($plan.WhatIfArguments | Where-Object { $_ -match '(?i)bypass|^--bse' }).Count | Should -Be 0
        }
    }
    It 'names the source stack for the disposable source and checks the group name of the role' {
        $plan = New-TestPlan -Role source
        $plan.StackName | Should -BeExactly 'stack-forge-twin-src-run-1'
        $plan.GroupName | Should -BeExactly 'rg-forge-dt-16c-src-run-1'
        $plan.Arguments | Should -Contain 'stack-forge-twin-src-run-1'
        { New-TwinStackPlan -RunId 'run-1' -GroupName 'rg-forge-dt-16c-run-1' -GroupMode create -Region westus -TemplateFile $script:TemplatePath -ParametersFile $script:ParametersPath -Tag $script:Tags -Role source } | Should -Throw
    }
    It 'in mode create the group must be the exact derived name, in mode adopt it needs an allowed prefix and must not be protected' {
        foreach ($name in @('rg-forge-dt-16c-other', 'rg-forge-dt-run-1', 'RG-FORGE-DT-16C-RUN-1', '')) {
            $thrown = $null
            try { $null = New-TestPlan -GroupName $name -GroupMode create } catch { $thrown = $_ }
            if ($name.Length -eq 0) { $thrown | Should -Not -BeNullOrEmpty } else { $thrown.Exception.Detail | Should -BeExactly 'group-name' }
        }
        (New-TestPlan -GroupMode adopt -GroupName 'rg-forge-dt-run-1').GroupMode | Should -BeExactly 'adopt'
        foreach ($name in @('rg-app-1', 'rg-forge-cell-1', 'rg-forge-dt-', '..', 'rg-forge-dt-x/y')) {
            { New-TestPlan -GroupMode adopt -GroupName $name } | Should -Throw
        }
        { New-TestPlan -GroupMode replace } | Should -Throw
        { New-TestPlan -GroupMode 'Create' } | Should -Throw
    }
    It 'refuses a region, a parameters file and a template that az would read differently' {
        $tags = $script:Tags
        $call = { param([hashtable]$Change) $arguments = @{ RunId = 'run-1'; GroupName = 'rg-forge-dt-16c-run-1'; GroupMode = 'create'; Region = 'westus'; TemplateFile = $script:TemplatePath; ParametersFile = $script:ParametersPath; Tag = $tags }; foreach ($key in $Change.Keys) { $arguments[$key] = $Change[$key] }; New-TwinStackPlan @arguments }
        { & $call @{ Region = 'West US' } } | Should -Throw
        { & $call @{ Region = '' } } | Should -Throw
        { & $call @{ Region = ('westus' + [char]0x200B) } } | Should -Throw
        { & $call @{ ParametersFile = 'a&b.json' } } | Should -Throw
        { & $call @{ TemplateFile = 'a%PATH%.bicep' } } | Should -Throw
        { & $call @{ TemplateFile = '' } } | Should -Throw
        { & $call @{ TemplateFile = "a`nb.bicep" } } | Should -Throw
        { & $call @{ Region = 'westus' } } | Should -Not -Throw
    }
    It 'refuses a template under a folder named derived (<Name>) with review-required, before any call' -ForEach $script:DerivedTemplate {
        $path = $Path
        $thrown = $null
        try { $null = New-TwinStackPlan -RunId 'run-1' -GroupName 'rg-forge-dt-16c-run-1' -GroupMode create -Region westus -TemplateFile $path -ParametersFile $script:ParametersPath -Tag $script:Tags } catch { $thrown = $_ }
        $thrown.FullyQualifiedErrorId | Should -BeExactly 'TwinStackPlanRefused'
        $thrown.Exception.Reason | Should -BeExactly 'review-required'
        $thrown.Exception.Detail | Should -BeExactly 'derived-template'
    }
    It 'the derived refusal comes first: a bad run id with a derived template is review-required' {
        $thrown = $null
        try { $null = New-TwinStackPlan -RunId 'RUN' -GroupName 'x' -GroupMode create -Region 'x' -TemplateFile 'derived/x.bicep' -ParametersFile 'p.json' -Tag $null } catch { $thrown = $_ }
        $thrown.Exception.Reason | Should -BeExactly 'review-required'
    }
    It 'a segment after the dots are resolved decides: a derived folder that is left by .. is no segment, and a name that only contains the word is none' {
        foreach ($path in @('C:\repo\derived\..\twin.bicep', 'C:\repo\derivedx\twin.bicep', 'C:\repo\xderived\twin.bicep', 'C:\repo\derived.bicep', 'C:\repo\my-derived\twin.bicep')) {
            { New-TwinStackPlan -RunId 'run-1' -GroupName 'rg-forge-dt-16c-run-1' -GroupMode create -Region westus -TemplateFile $path -ParametersFile $script:ParametersPath -Tag $script:Tags } | Should -Not -Throw -Because $path
        }
        { New-TwinStackPlan -RunId 'run-1' -GroupName 'rg-forge-dt-16c-run-1' -GroupMode create -Region westus -TemplateFile 'C:\repo\derived\..\derived\twin.bicep' -ParametersFile $script:ParametersPath -Tag $script:Tags } | Should -Throw
    }
    It 'the stack carries exactly the four run tags of one run: a missing, an extra, a foreign or a malformed tag is refused' {
        $call = { param($Tag) New-TwinStackPlan -RunId 'run-1' -GroupName 'rg-forge-dt-16c-run-1' -GroupMode create -Region westus -TemplateFile $script:TemplatePath -ParametersFile $script:ParametersPath -Tag $Tag }
        { & $call $script:Tags } | Should -Not -Throw
        foreach ($key in @($script:Tags.Keys)) { $copy = @{} + $script:Tags; $copy.Remove($key); { & $call $copy } | Should -Throw -Because "without $key" }
        $extra = @{} + $script:Tags; $extra['forge-' + 'role'] = 'compute-shell'; { & $call $extra } | Should -Throw
        $extra = @{} + $script:Tags; $extra['forge-' + 'lab'] = 'lab-1'; { & $call $extra } | Should -Throw
        $extra = @{} + $script:Tags; $extra['other'] = 'x'; { & $call $extra } | Should -Throw
        $foreign = Get-ForgeRunTag -RunId 'run-2' -TtlMinutes 150 -Now $script:Now
        { & $call $foreign } | Should -Throw
        $badExpiry = @{} + $script:Tags; $badExpiry['forge-expires-utc'] = '2026-11-10 12:00'; { & $call $badExpiry } | Should -Throw
        $badTtl = @{} + $script:Tags; $badTtl['forge-ttl-minutes'] = '0'; { & $call $badTtl } | Should -Throw
        { & $call $null } | Should -Throw
        { & $call ([pscustomobject]$script:Tags) } | Should -Not -Throw
    }
    It 'ConvertTo-TwinRunTag takes the four keys by name and writes a date that ConvertFrom-Json read back as the text of Get-ForgeRunTag' {
        $json = ConvertFrom-Json -InputObject ('{"tags":' + (ConvertTo-Json -InputObject $script:Tags -Compress) + '}')
        $json.tags.'forge-expires-utc' | Should -BeOfType ([datetime])
        $tags = ConvertTo-TwinRunTag -Tag $json.tags
        $tags.Count | Should -Be 4
        foreach ($key in $script:Tags.Keys) { $tags[$key] | Should -BeExactly $script:Tags[$key] }
        $withTwelve = [pscustomobject]@{ drillId = 'run-1'; 'forge-drill-id' = 'run-1'; 'forge-ttl-minutes' = '150'; 'forge-expires-utc' = '2026-11-10T12:00:00Z'; 'forge-cell-type' = 'validationTwin' }
        (ConvertTo-TwinRunTag -Tag $withTwelve).Count | Should -Be 4
        { ConvertTo-TwinRunTag -Tag ([pscustomobject]@{ drillId = 'run-1' }) } | Should -Throw
        { ConvertTo-TwinRunTag -Tag ([pscustomobject]@{ drillId = 1; 'forge-drill-id' = 'run-1'; 'forge-ttl-minutes' = '150'; 'forge-expires-utc' = '2026-11-10T12:00:00Z' }) } | Should -Throw
    }
}

Describe 'Get-TwinStackTemplatePath resolves the repository template' {
    It 'is src/bicep/foundation/twin-builder/main.bicep under the root that it is given' {
        $root = Join-Path $TestDrive 'repo'
        $folder = Join-Path $root 'src' 'bicep' 'foundation' 'twin-builder'
        $null = New-Item -ItemType Directory -Force -Path $folder
        [System.IO.File]::WriteAllText((Join-Path $folder 'main.bicep'), 'targetScope = ''subscription''')
        Get-TwinStackTemplatePath -RepoRoot $root | Should -BeExactly ([System.IO.Path]::GetFullPath((Join-Path $folder 'main.bicep')))
    }
    It 'a missing file is customer-config with the detail template-missing' {
        $thrown = $null
        try { $null = Get-TwinStackTemplatePath -RepoRoot (Join-Path $TestDrive 'no-such-repo') } catch { $thrown = $_ }
        $thrown.FullyQualifiedErrorId | Should -BeExactly 'TwinStackPlanRefused'
        $thrown.Exception.Reason | Should -BeExactly 'customer-config'
        $thrown.Exception.Detail | Should -BeExactly 'template-missing'
    }
    It 'refuses a root that makes the path hold a segment named derived' {
        $root = Join-Path $TestDrive 'derived' 'repo'
        $folder = Join-Path $root 'src' 'bicep' 'foundation' 'twin-builder'
        $null = New-Item -ItemType Directory -Force -Path $folder
        [System.IO.File]::WriteAllText((Join-Path $folder 'main.bicep'), 'x')
        $thrown = $null
        try { $null = Get-TwinStackTemplatePath -RepoRoot $root } catch { $thrown = $_ }
        $thrown.Exception.Reason | Should -BeExactly 'review-required'
    }
    It 'the default root is this repository, which holds no stack template' {
        $expected = [System.IO.Path]::GetFullPath((Join-Path $script:RepoRoot 'src' 'bicep' 'foundation' 'twin-builder' 'main.bicep'))
        if (Test-Path -LiteralPath $expected) { Get-TwinStackTemplatePath | Should -BeExactly $expected }
        else { { Get-TwinStackTemplatePath } | Should -Throw }
    }
}

Describe 'Invoke-TwinStackCli is the one function that starts az, and it refuses everything else' {
    It 'refuses <Name> with the typed TwinStackCliRefused (detail <Detail>) before az starts' -ForEach $script:RefusedCall {
        $operation = $Operation
        $argument = [string[]]$Argument
        $detail = $Detail
        $thrown = $null
        try { $null = Invoke-TwinStackCli -Operation $operation -Arguments $argument } catch { $thrown = $_ }
        $thrown | Should -Not -BeNullOrEmpty
        $thrown.FullyQualifiedErrorId | Should -BeExactly 'TwinStackCliRefused'
        $thrown.Exception.Detail | Should -BeExactly $detail
    }
    It 'refuses <Name> (detail <Detail>), and az is never started' -ForEach $script:SubscriptionRefusal {
        $directory = Join-Path $TestDrive ('bin-' + [guid]::NewGuid().ToString('N'))
        $log = New-AzStandIn -Directory $directory
        $savedPath = $env:PATH
        $env:PATH = $directory + [System.IO.Path]::PathSeparator + $env:PATH
        $thrown = $null
        try { $null = Invoke-TwinStackCli -Operation $Operation -Arguments ([string[]]$Argument) } catch { $thrown = $_ }
        finally { $env:PATH = $savedPath }
        $thrown | Should -Not -BeNullOrEmpty -Because 'the call was not refused'
        $thrown.FullyQualifiedErrorId | Should -BeExactly 'TwinStackCliRefused'
        $thrown.Exception.Detail | Should -BeExactly $Detail
        Test-Path -LiteralPath $log | Should -BeFalse -Because 'az was started'
    }
    It 'starts az for a create, a what-if and a delete that name their subscription (a lower-case GUID), with the id as it was given' {
        $directory = Join-Path $TestDrive ('bin-' + [guid]::NewGuid().ToString('N'))
        $log = New-AzStandIn -Directory $directory
        $plan = New-TestPlan
        $pin = @('--subscription', $script:Sub)
        $savedPath = $env:PATH
        $env:PATH = $directory + [System.IO.Path]::PathSeparator + $env:PATH
        try {
            $null = Invoke-TwinStackCli -Operation whatif -Arguments ([string[]](@($plan.WhatIfArguments) + $pin))
            $null = Invoke-TwinStackCli -Operation create -Arguments ([string[]](@($plan.Arguments) + $pin))
            $null = Invoke-TwinStackCli -Operation delete -Arguments @('stack', 'sub', 'delete', '--name', 'stack-forge-twin-run-1', '--subscription', $script:Sub, '--action-on-unmanage', 'deleteAll', '--yes')
        }
        finally { $env:PATH = $savedPath }
        $lines = @(Get-Content -LiteralPath $log)
        $lines.Count | Should -Be 3
        $lines[0] | Should -Match '^deployment sub what-if '
        $lines[1] | Should -Match '^stack sub create '
        $lines[2].Trim() | Should -BeExactly "stack sub delete --name stack-forge-twin-run-1 --subscription $($script:Sub) --action-on-unmanage deleteAll --yes"
        foreach ($line in $lines) { $line.Trim() | Should -Match ('--subscription ' + [regex]::Escape($script:Sub) + '(\s|$)') }
    }
    It 'refuses the out-of-sync bypass flag in a <Name> form, in every operation' -ForEach $script:BypassForm {
        $token = $Token
        $plan = New-TestPlan
        $deleteArguments = @('stack', 'sub', 'delete', '--name', 'stack-forge-twin-run-1', '--action-on-unmanage', 'deleteAll', '--yes')
        foreach ($case in @(@{ Operation = 'create'; Argument = @($plan.Arguments) + $token }, @{ Operation = 'delete'; Argument = $deleteArguments + $token }, @{ Operation = 'whatif'; Argument = @($plan.WhatIfArguments) + $token }, @{ Operation = 'version'; Argument = @('version', $token) })) {
            $thrown = $null
            try { $null = Invoke-TwinStackCli -Operation $case.Operation -Arguments ([string[]]$case.Argument) } catch { $thrown = $_ }
            $thrown.FullyQualifiedErrorId | Should -BeExactly 'TwinStackCliRefused'
            $thrown.Exception.Detail | Should -BeExactly 'bypass'
        }
    }
    It 'refuses the bypass switch for <Operation>: it belongs to a delete alone' -ForEach $script:BypassOperation {
        $operation = $Operation
        $plan = New-TestPlan
        $argument = switch ($operation) { 'create' { @($plan.Arguments) } 'whatif' { @($plan.WhatIfArguments) } default { @('version') } }
        $thrown = $null
        try { $null = Invoke-TwinStackCli -Operation $operation -Arguments ([string[]]$argument) -BypassStackOutOfSync } catch { $thrown = $_ }
        $thrown.FullyQualifiedErrorId | Should -BeExactly 'TwinStackCliRefused'
        $thrown.Exception.Detail | Should -BeExactly 'bypass'
    }
    It 'refuses an operation that is not one of the four, and an ignorable character in it' {
        { Invoke-TwinStackCli -Operation 'list' -Arguments @('stack', 'sub', 'list') } | Should -Throw
        { Invoke-TwinStackCli -Operation ('delete' + [char]0x200B) -Arguments @('stack', 'sub', 'delete') } | Should -Throw
        { Invoke-TwinStackCli -Operation 'Delete' -Arguments @('stack', 'sub', 'delete') } | Should -Throw
    }
    It 'starts az with exactly the arguments, returns the exit code and a redacted output, for each operation' {
        $directory = Join-Path $TestDrive ('bin-' + [guid]::NewGuid().ToString('N'))
        $value = [guid]::NewGuid().ToString('N')
        $name = 'client' + '_secret'
        $log = New-AzStandIn -Directory $directory -ExitCode 3 -Output "ERROR: denied $name=$value"
        $savedPath = $env:PATH
        $env:PATH = $directory + [System.IO.Path]::PathSeparator + $env:PATH
        try {
            $call = Invoke-TwinStackCli -Operation delete -Arguments @('stack', 'sub', 'delete', '--name', 'stack-forge-twin-run-1', '--subscription', $script:Sub, '--action-on-unmanage', 'deleteAll', '--yes')
        }
        finally { $env:PATH = $savedPath }
        $call.ExitCode | Should -Be 3
        $call.Output | Should -Match 'ERROR: denied'
        $call.Output | Should -Not -Match ([regex]::Escape($value))
        $call.Output | Should -Match '<redacted>'
        (Get-Content -LiteralPath $log -Raw).Trim() | Should -BeExactly "stack sub delete --name stack-forge-twin-run-1 --subscription $($script:Sub) --action-on-unmanage deleteAll --yes"
    }
    It 'cuts a long output at 300 characters and never returns the exit code of another call' {
        $directory = Join-Path $TestDrive ('bin-' + [guid]::NewGuid().ToString('N'))
        $null = New-AzStandIn -Directory $directory -ExitCode 0 -Output ('x' * 900)
        $savedPath = $env:PATH
        $env:PATH = $directory + [System.IO.Path]::PathSeparator + $env:PATH
        try { $call = Invoke-TwinStackCli -Operation version -Arguments @('version') }
        finally { $env:PATH = $savedPath }
        $call.ExitCode | Should -Be 0
        $call.Output.Length | Should -BeLessOrEqual 303
    }
    It 'the switch appends the bypass flag to a delete, once, at the end, and nothing else does' {
        $directory = Join-Path $TestDrive ('bin-' + [guid]::NewGuid().ToString('N'))
        $log = New-AzStandIn -Directory $directory
        $savedPath = $env:PATH
        $env:PATH = $directory + [System.IO.Path]::PathSeparator + $env:PATH
        try {
            $null = Invoke-TwinStackCli -Operation delete -Arguments @('stack', 'sub', 'delete', '--name', 'stack-forge-twin-run-1', '--subscription', $script:Sub, '--action-on-unmanage', 'deleteAll', '--yes') -BypassStackOutOfSync
            $null = Invoke-TwinStackCli -Operation delete -Arguments @('stack', 'sub', 'delete', '--name', 'stack-forge-twin-run-1', '--subscription', $script:Sub, '--action-on-unmanage', 'deleteAll', '--yes')
        }
        finally { $env:PATH = $savedPath }
        $lines = @(Get-Content -LiteralPath $log)
        $lines.Count | Should -Be 2
        $lines[0].Trim() | Should -BeExactly "stack sub delete --name stack-forge-twin-run-1 --subscription $($script:Sub) --action-on-unmanage deleteAll --yes --bypass-stack-out-of-sync-error"
        $lines[1] | Should -Not -Match 'bypass'
    }
}

Describe 'Test-TwinStackOwner is the one ownership proof' {
    BeforeAll {
        $script:Stacks = Read-StackFixture 'cleanup/stacks.json'
        $script:CreateExpected = [pscustomobject]@{ StackName = 'stack-forge-twin-run-1'; GroupId = "/subscriptions/$($script:Sub)/resourceGroups/rg-forge-dt-16c-run-1"; GroupMode = 'create'; RunId = 'run-1' }
        $script:AdoptExpected = [pscustomobject]@{ StackName = 'stack-forge-twin-run-1'; GroupId = "/subscriptions/$($script:Sub)/resourceGroups/rg-forge-dt-run-1"; GroupMode = 'adopt'; RunId = 'run-1' }
        # A stack of run-1 that manages one group and one network inside it, with an Expected that names that same group: what can refuse it is then the name of the group alone.
        function New-GroupNameCase {
            [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'A helper of a test.')]
            param([Parameter(Mandatory)][string]$StackName, [Parameter(Mandatory)][string]$Group)
            $groupId = "/subscriptions/$($script:Sub)/resourceGroups/$Group"
            $networkId = "$groupId/providers/Microsoft.Network/virtualNetworks/vnet-1"
            $stack = (Read-StackFixture 'cleanup/stacks.json').stacks.createGroup
            $stack.name = $StackName
            $stack.properties.resources[0].id = $groupId
            $stack.properties.resources[1].id = $networkId
            [pscustomobject]@{
                Stack    = $stack
                Expected = [pscustomobject]@{ StackName = $StackName; GroupId = $groupId; GroupMode = 'create'; RunId = 'run-1' }
                Managed  = [string[]]@($groupId, $networkId)
            }
        }
    }
    It 'proves the stack that this run created, in mode create and in mode adopt, and returns the managed list' {
        $create = Test-TwinStackOwner -Stack $script:Stacks.stacks.createGroup -Expected $script:CreateExpected -SourceCellRg 'rg-source-1'
        $create.Proven | Should -BeTrue
        $create.Reason | Should -BeNullOrEmpty
        @($create.Managed).Count | Should -Be 2
        $adopt = Test-TwinStackOwner -Stack $script:Stacks.stacks.adoptGroup -Expected $script:AdoptExpected -SourceCellRg 'rg-source-1'
        $adopt.Proven | Should -BeTrue
        @($adopt.Managed).Count | Should -Be 1
    }
    It 'proves the stack of the disposable source with the source names' {
        $stack = Read-StackFixture 'cleanup/stacks.json'
        $source = $stack.stacks.createGroup
        $source.name = 'stack-forge-twin-src-run-1'
        $source.properties.resources[0].id = "/subscriptions/$($script:Sub)/resourceGroups/rg-forge-dt-16c-src-run-1"
        $source.properties.resources[1].id = "/subscriptions/$($script:Sub)/resourceGroups/rg-forge-dt-16c-src-run-1/providers/Microsoft.Network/virtualNetworks/vnet-1"
        $expected = [pscustomobject]@{ StackName = 'stack-forge-twin-src-run-1'; GroupId = "/subscriptions/$($script:Sub)/resourceGroups/rg-forge-dt-16c-src-run-1"; GroupMode = 'create'; RunId = 'run-1' }
        (Test-TwinStackOwner -Stack $source -Expected $expected).Proven | Should -BeTrue
        $wrong = [pscustomobject]@{ StackName = 'stack-forge-twin-src-run-1'; GroupId = "/subscriptions/$($script:Sub)/resourceGroups/rg-forge-dt-16c-run-1"; GroupMode = 'create'; RunId = 'run-1' }
        (Test-TwinStackOwner -Stack $source -Expected $wrong).Reason | Should -BeExactly 'group-mismatch'
    }
    It 'refuses with the reason <Reason>: <Case>' -ForEach @(
        @{ Case = 'a foreign stack that has the right prefix and this run drillId but another name'; Key = 'foreignPrefixSameTag'; Mode = 'create'; Reason = 'name-mismatch' }
        @{ Case = 'the recorded name with another run tag'; Key = 'otherRunTag'; Mode = 'create'; Reason = 'run-tag-mismatch' }
        @{ Case = 'the recorded name with no tag'; Key = 'noTag'; Mode = 'create'; Reason = 'no-run-tag' }
        @{ Case = 'a stack that manages a protected group'; Key = 'managesProtectedGroup'; Mode = 'create'; Reason = 'protected-group' }
        @{ Case = 'a stack that manages the source group'; Key = 'managesSourceGroup'; Mode = 'create'; Reason = 'source-group' }
        @{ Case = 'a stack that manages an extra group'; Key = 'extraGroup'; Mode = 'create'; Reason = 'extra-group' }
        @{ Case = 'a stack that manages the group of the derived name in another subscription'; Key = 'otherSubscriptionGroup'; Mode = 'create'; Reason = 'group-mismatch' }
        @{ Case = 'a stack that manages a resource at subscription scope'; Key = 'subscriptionResource'; Mode = 'create'; Reason = 'outside-group' }
        @{ Case = 'an adopt stack that manages its own group'; Key = 'adoptManagesOwnGroup'; Mode = 'adopt'; Reason = 'adopt-manages-group' }
        @{ Case = 'a create stack that manages no group (it looks like an adopt stack)'; Key = 'adoptGroup'; Mode = 'create'; Reason = 'group-not-managed' }
        @{ Case = 'a stack with no managed list'; Key = 'noManagedList'; Mode = 'create'; Reason = 'no-managed-list' }
    ) {
        $stack = $script:Stacks.stacks.$Key
        $expected = $(if ($Mode -ceq 'adopt') { $script:AdoptExpected } else { $script:CreateExpected })
        $answer = Test-TwinStackOwner -Stack $stack -Expected $expected -SourceCellRg 'rg-source-1'
        $answer.Proven | Should -BeFalse
        $answer.Reason | Should -BeExactly $Reason
    }
    It 'in mode create the one managed group has the name that the run id and the role derive, and no other: <Case>' -ForEach @(
        @{ Case = 'a group that differs from the derived name in one character'; StackName = 'stack-forge-twin-run-1'; Group = 'rg-forge-dt-16c-run-2'; Derived = 'rg-forge-dt-16c-run-1' }
        @{ Case = 'a group that is the derived name and one more character'; StackName = 'stack-forge-twin-run-1'; Group = 'rg-forge-dt-16c-run-1x'; Derived = 'rg-forge-dt-16c-run-1' }
        @{ Case = 'another twin group, as a forged or a stale ref would name it'; StackName = 'stack-forge-twin-run-1'; Group = 'rg-forge-dt-16c-other-run'; Derived = 'rg-forge-dt-16c-run-1' }
        @{ Case = 'the derived group of the source role, for the stack of the twin role'; StackName = 'stack-forge-twin-run-1'; Group = 'rg-forge-dt-16c-src-run-1'; Derived = 'rg-forge-dt-16c-run-1' }
        @{ Case = 'the derived group of the twin role, for the stack of the source role'; StackName = 'stack-forge-twin-src-run-1'; Group = 'rg-forge-dt-16c-run-1'; Derived = 'rg-forge-dt-16c-src-run-1' }
    ) {
        $forged = New-GroupNameCase -StackName $StackName -Group $Group
        $refusal = Test-TwinStackOwner -Stack $forged.Stack -Expected $forged.Expected -SourceCellRg 'rg-source-1'
        $refusal.Proven | Should -BeFalse
        $refusal.Reason | Should -BeExactly 'group-name'
        ($refusal.Managed -join '|') | Should -BeExactly ($forged.Managed -join '|')
        $genuine = New-GroupNameCase -StackName $StackName -Group $Derived
        $proof = Test-TwinStackOwner -Stack $genuine.Stack -Expected $genuine.Expected -SourceCellRg 'rg-source-1'
        $proof.Proven | Should -BeTrue
        $proof.Reason | Should -BeNullOrEmpty
        ($proof.Managed -join '|') | Should -BeExactly ($genuine.Managed -join '|')
    }
    It 'a stack that cannot be read, or that is not an object, is not proven' {
        foreach ($stack in @($null, 'text', 7, '')) { (Test-TwinStackOwner -Stack $stack -Expected $script:CreateExpected).Reason | Should -BeExactly 'unreadable' }
    }
    It 'an Expected that is incomplete, not derived from the run id or of another mode proves nothing' {
        $stack = $script:Stacks.stacks.createGroup
        $cases = @(
            @{ Change = @{ StackName = $null }; Reason = 'expected-invalid' }
            @{ Change = @{ GroupId = 'not-an-id' }; Reason = 'expected-invalid' }
            @{ Change = @{ GroupId = "/subscriptions/$($script:Sub)" }; Reason = 'expected-invalid' }
            @{ Change = @{ GroupMode = 'replace' }; Reason = 'expected-invalid' }
            @{ Change = @{ GroupMode = 'Create' }; Reason = 'expected-invalid' }
            @{ Change = @{ RunId = 'Run-1' }; Reason = 'expected-invalid' }
            @{ Change = @{ RunId = 'run-2' }; Reason = 'name-not-derived' }
            @{ Change = @{ StackName = 'stack-forge-twin-other-1' }; Reason = 'name-not-derived' }
            @{ Change = @{ StackName = 'stack-forge-twin-run-1-extra' }; Reason = 'name-not-derived' }
        )
        foreach ($case in $cases) {
            $values = @{ StackName = 'stack-forge-twin-run-1'; GroupId = $script:CreateExpected.GroupId; GroupMode = 'create'; RunId = 'run-1' }
            foreach ($key in $case.Change.Keys) { $values[$key] = $case.Change[$key] }
            (Test-TwinStackOwner -Stack $stack -Expected ([pscustomobject]$values)).Reason | Should -BeExactly $case.Reason
        }
        (Test-TwinStackOwner -Stack $stack -Expected $null).Reason | Should -BeExactly 'expected-invalid'
    }
    It 'compares the name and the run tag ordinally: an invisible character, another letter case or a date is another value' {
        foreach ($value in @('RUN-1', ('run-1' + [char]0x200B), ('run' + [char]0x00AD + '-1'), ('run-' + [char]0x212A), 'run-1 ')) {
            $stack = Read-StackFixture 'cleanup/stacks.json'
            $stack.stacks.createGroup.tags = [pscustomobject]@{ drillId = $value }
            (Test-TwinStackOwner -Stack $stack.stacks.createGroup -Expected $script:CreateExpected).Reason | Should -BeExactly 'run-tag-mismatch' -Because "the value '$([regex]::Replace($value, '[^\x20-\x7E]', '?'))'"
        }
        $named = Read-StackFixture 'cleanup/stacks.json'
        $named.stacks.createGroup.name = 'STACK-FORGE-TWIN-RUN-1'
        (Test-TwinStackOwner -Stack $named.stacks.createGroup -Expected $script:CreateExpected).Reason | Should -BeExactly 'name-mismatch'
        $named.stacks.createGroup.name = ('stack-forge-twin-run-1' + [char]0x200B)
        (Test-TwinStackOwner -Stack $named.stacks.createGroup -Expected $script:CreateExpected).Reason | Should -BeExactly 'name-mismatch'
        $date = Read-StackFixture 'cleanup/stacks.json'
        $date.stacks.createGroup.tags = [pscustomobject]@{ drillId = [datetime]::UtcNow }
        (Test-TwinStackOwner -Stack $date.stacks.createGroup -Expected $script:CreateExpected).Reason | Should -BeExactly 'run-tag-mismatch'
        $caseTag = Read-StackFixture 'cleanup/stacks.json'
        $caseTag.stacks.createGroup.tags = [pscustomobject]@{ DRILLID = 'run-1' }
        (Test-TwinStackOwner -Stack $caseTag.stacks.createGroup -Expected $script:CreateExpected).Proven | Should -BeTrue
    }
    It 'reads an id without regard to letter case, as Azure does, and refuses an id that cannot be read' {
        $upper = Read-StackFixture 'cleanup/stacks.json'
        foreach ($entry in $upper.stacks.createGroup.properties.resources) { $entry.id = $entry.id.ToUpperInvariant().Replace('RESOURCEGROUPS', 'resourceGroups') }
        (Test-TwinStackOwner -Stack $upper.stacks.createGroup -Expected $script:CreateExpected).Proven | Should -BeTrue
        foreach ($bad in @('not-an-id', "/subscriptions/$($script:Sub)", '', $null, "/subscriptions/$($script:Sub)/resourceGroups/../providers/Microsoft.Network/virtualNetworks/x")) {
            $stack = Read-StackFixture 'cleanup/stacks.json'
            $stack.stacks.createGroup.properties.resources[1].id = $bad
            (Test-TwinStackOwner -Stack $stack.stacks.createGroup -Expected $script:CreateExpected).Reason | Should -BeExactly 'managed-id-unreadable'
        }
        $other = Read-StackFixture 'cleanup/stacks.json'
        $other.stacks.createGroup.properties.resources[1].id = "/subscriptions/$($script:OtherSub)/resourceGroups/rg-forge-dt-16c-run-1/providers/Microsoft.Network/virtualNetworks/vnet-1"
        (Test-TwinStackOwner -Stack $other.stacks.createGroup -Expected $script:CreateExpected).Reason | Should -BeExactly 'outside-group'
    }
    It 'the source group and the protected list are checked whatever the mode, and the expected group is checked too' {
        $source = Test-TwinStackOwner -Stack $script:Stacks.stacks.adoptGroup -Expected $script:AdoptExpected -SourceCellRg 'RG-FORGE-DT-RUN-1'
        $source.Reason | Should -BeExactly 'source-group'
        $protectedExpected = [pscustomobject]@{ StackName = 'stack-forge-twin-run-1'; GroupId = "/subscriptions/$($script:Sub)/resourceGroups/rg-forge-cell-1"; GroupMode = 'adopt'; RunId = 'run-1' }
        (Test-TwinStackOwner -Stack $script:Stacks.stacks.adoptGroup -Expected $protectedExpected).Reason | Should -BeExactly 'protected-group'
        (Test-TwinStackOwner -Stack $script:Stacks.stacks.createGroup -Expected $script:CreateExpected -ProtectedGroup @('rg-forge-dt-16c-run-1')).Reason | Should -BeExactly 'protected-group'
        $prefix = [pscustomobject]@{ StackName = 'stack-forge-twin-run-1'; GroupId = "/subscriptions/$($script:Sub)/resourceGroups/rg-app-1"; GroupMode = 'adopt'; RunId = 'run-1' }
        $outside = Read-StackFixture 'cleanup/stacks.json'
        $outside.stacks.adoptGroup.properties.resources[0].id = "/subscriptions/$($script:Sub)/resourceGroups/rg-app-1/providers/Microsoft.Network/virtualNetworks/vnet-1"
        (Test-TwinStackOwner -Stack $outside.stacks.adoptGroup -Expected $prefix).Reason | Should -BeExactly 'group-prefix'
    }
    It 'an empty managed list is a stack that manages nothing: not a create stack, and an adopt stack with nothing to delete' {
        $empty = Read-StackFixture 'cleanup/stacks.json'
        $empty.stacks.createGroup.properties.resources = @()
        (Test-TwinStackOwner -Stack $empty.stacks.createGroup -Expected $script:CreateExpected).Reason | Should -BeExactly 'group-not-managed'
        $empty.stacks.adoptGroup.properties.resources = @()
        (Test-TwinStackOwner -Stack $empty.stacks.adoptGroup -Expected $script:AdoptExpected).Proven | Should -BeTrue
        $one = Read-StackFixture 'cleanup/stacks.json'
        $one.stacks.createGroup.properties.resources = @($one.stacks.createGroup.properties.resources[0])
        (Test-TwinStackOwner -Stack $one.stacks.createGroup -Expected $script:CreateExpected).Proven | Should -BeTrue
    }
}

Describe 'Remove-TwinStack deletes only a proven stack, synchronously, and reads it until it is gone' {
    BeforeEach {
        $script:World = New-FakeWorld
        Install-FakeWorld -World $script:World
        $script:Ctx = New-TestContext
        $script:World.Context = $script:Ctx
        $script:Zero = New-ZeroWait
        $script:Expected = [pscustomobject]@{ StackName = 'stack-forge-twin-run-1'; GroupId = "/subscriptions/$($script:Sub)/resourceGroups/rg-forge-dt-16c-run-1"; GroupMode = 'create'; RunId = 'run-1' }
        $script:Row = (Read-StackFixture 'cleanup/stacks.json').stacks
    }
    It 'reads the stack, proves it, deletes it once with the documented arguments (no --no-wait), reads until 404, and says removed' {
        Set-FakeRest -World $script:World -Uri (Get-StackUri 'stack-forge-twin-run-1') -Step @($script:Row.createGroup, (Read-StackFixture 'deleting.json'), 404)
        $answer = Remove-TwinStack -Context $script:Ctx -Expected $script:Expected -SourceCellRg 'rg-source-1' -Wait $script:Zero.Wait
        $answer.state | Should -BeExactly 'removed'
        $answer.reason | Should -BeExactly 'deleted'
        @($script:World.CliCall).Count | Should -Be 1
        $script:World.CliCall[0].Operation | Should -BeExactly 'delete'
        @($script:World.CliCall[0].Argument) | Should -Be @('stack', 'sub', 'delete', '--name', 'stack-forge-twin-run-1', '--subscription', $script:Sub, '--action-on-unmanage', 'deleteAll', '--yes')
        $script:World.CliCall[0].Bypass | Should -BeFalse
        ($script:World.Calls -join '|') | Should -BeExactly 'rest GET /subscriptions/{0}/providers/Microsoft.Resources/deploymentStacks/stack-forge-twin-run-1|cli delete|rest GET /subscriptions/{0}/providers/Microsoft.Resources/deploymentStacks/stack-forge-twin-run-1|rest GET /subscriptions/{0}/providers/Microsoft.Resources/deploymentStacks/stack-forge-twin-run-1'.Replace('{0}', $script:Sub)
    }
    It 'a stack that is already gone is skipped (not-found) and the CLI is never called' {
        Set-FakeRest -World $script:World -Uri (Get-StackUri 'stack-forge-twin-run-1') -Step @(404)
        $answer = Remove-TwinStack -Context $script:Ctx -Expected $script:Expected -Wait $script:Zero.Wait
        $answer.state | Should -BeExactly 'skipped'
        $answer.reason | Should -BeExactly 'not-found'
        @($script:World.CliCall).Count | Should -Be 0
    }
    It 'does not delete a stack that is not proven (<Key>), and says why with the managed list' -ForEach @(
        @{ Key = 'foreignPrefixSameTag'; Reason = 'name-mismatch' }
        @{ Key = 'otherRunTag'; Reason = 'run-tag-mismatch' }
        @{ Key = 'noTag'; Reason = 'no-run-tag' }
        @{ Key = 'managesProtectedGroup'; Reason = 'protected-group' }
        @{ Key = 'managesSourceGroup'; Reason = 'source-group' }
        @{ Key = 'extraGroup'; Reason = 'extra-group' }
        @{ Key = 'subscriptionResource'; Reason = 'outside-group' }
        @{ Key = 'noManagedList'; Reason = 'no-managed-list' }
    ) {
        Set-FakeRest -World $script:World -Uri (Get-StackUri 'stack-forge-twin-run-1') -Step @($script:Row.$Key)
        $thrown = $null
        try { $null = Remove-TwinStack -Context $script:Ctx -Expected $script:Expected -SourceCellRg 'rg-source-1' -Wait $script:Zero.Wait } catch { $thrown = $_ }
        $thrown.FullyQualifiedErrorId | Should -BeExactly 'TwinStackCleanupFailed'
        $thrown.Exception.Reason | Should -BeExactly 'cleanup-failed'
        $thrown.Exception.Detail | Should -BeExactly ('not-proven-' + $Reason)
        @($script:World.CliCall).Count | Should -Be 0
    }
    It 'a stack that cannot be read (a failure other than 404, or an empty answer) is not deleted' {
        foreach ($step in @(500, 403, $null)) {
            $script:World = New-FakeWorld
            Install-FakeWorld -World $script:World
            Set-FakeRest -World $script:World -Uri (Get-StackUri 'stack-forge-twin-run-1') -Step @($step)
            $thrown = $null
            try { $null = Remove-TwinStack -Context $script:Ctx -Expected $script:Expected -Wait $script:Zero.Wait } catch { $thrown = $_ }
            $thrown.Exception.Detail | Should -BeExactly 'stack-unreadable'
            @($script:World.CliCall).Count | Should -Be 0
        }
    }
    It 'an out-of-sync error is a failure with the managed list and is never retried with the bypass' {
        $fixture = Read-StackFixture 'outofsync-error.json'
        Set-FakeRest -World $script:World -Uri (Get-StackUri 'stack-forge-twin-run-1') -Step @($script:Row.createGroup)
        Set-FakeCli -World $script:World -Operation delete -Step @([pscustomobject]@{ ExitCode = [int]$fixture.exitCode; Output = [string]$fixture.output })
        $thrown = $null
        try { $null = Remove-TwinStack -Context $script:Ctx -Expected $script:Expected -SourceCellRg 'rg-source-1' -Wait $script:Zero.Wait } catch { $thrown = $_ }
        $thrown.FullyQualifiedErrorId | Should -BeExactly 'TwinStackCleanupFailed'
        $thrown.Exception.Detail | Should -BeExactly 'out-of-sync'
        @($thrown.Exception.Managed).Count | Should -Be 2
        @($thrown.Exception.Managed)[0] | Should -Match '/resourceGroups/rg-forge-dt-16c-run-1$'
        @($script:World.CliCall).Count | Should -Be 1
        $script:World.CliCall[0].Bypass | Should -BeFalse
    }
    It 'a delete that fails for another reason is delete-failed, and a stack still there at the deadline is delete-timeout (a 100-year deadline and a deadline of a fraction of a second)' {
        Set-FakeRest -World $script:World -Uri (Get-StackUri 'stack-forge-twin-run-1') -Step @($script:Row.createGroup, (Read-StackFixture 'deleting.json'))
        Set-FakeCli -World $script:World -Operation delete -Step @([pscustomobject]@{ ExitCode = 1; Output = 'ERROR: boom' })
        $thrown = $null
        try { $null = Remove-TwinStack -Context $script:Ctx -Expected $script:Expected -Wait $script:Zero.Wait } catch { $thrown = $_ }
        $thrown.Exception.Detail | Should -BeExactly 'delete-failed'

        $world = New-FakeWorld
        Install-FakeWorld -World $world
        Set-FakeRest -World $world -Uri (Get-StackUri 'stack-forge-twin-run-1') -Step @($script:Row.createGroup, (Read-StackFixture 'deleting.json'))
        $zero = New-ZeroWait
        $context = New-TestContext -Deadline $zero.Clock.Now.AddSeconds(0.6)
        $world.Context = $context
        $clock = $zero.Clock
        $wait = New-TwinStackWait -PollSeconds 0.25 -Sleep { param([double]$Seconds) $clock.Now = $clock.Now.AddSeconds($Seconds); $clock.Sleeps.Add($Seconds) }.GetNewClosure() -UtcNow { $clock.Now }.GetNewClosure()
        $thrown = $null
        try { $null = Remove-TwinStack -Context $context -Expected $script:Expected -Wait $wait } catch { $thrown = $_ }
        $thrown.Exception.Detail | Should -BeExactly 'delete-timeout'
        @($world.CliCall).Count | Should -Be 1
        ($clock.Sleeps | Measure-Object -Sum).Sum | Should -BeLessOrEqual 0.6000001
        @($clock.Sleeps).Count | Should -BeGreaterThan 1
        @($clock.Sleeps | Where-Object { $_ -gt 0.25 }).Count | Should -Be 0

        $far = New-FakeWorld
        Install-FakeWorld -World $far
        Set-FakeRest -World $far -Uri (Get-StackUri 'stack-forge-twin-run-1') -Step @($script:Row.createGroup, (Read-StackFixture 'deleting.json'), 404)
        $farContext = New-TestContext -Deadline ([datetime]::UtcNow.AddYears(100))
        $far.Context = $farContext
        (Remove-TwinStack -Context $farContext -Expected $script:Expected -Wait (New-ZeroWait).Wait).state | Should -BeExactly 'removed'
    }
    It 'the switch -BypassStackOutOfSync reaches the CLI wrapper, and only then' {
        Set-FakeRest -World $script:World -Uri (Get-StackUri 'stack-forge-twin-run-1') -Step @($script:Row.createGroup, 404)
        $null = Remove-TwinStack -Context $script:Ctx -Expected $script:Expected -BypassStackOutOfSync -Wait $script:Zero.Wait
        $script:World.CliCall[0].Bypass | Should -BeTrue
    }
    It 'pins the delete to the subscription of the proof (the group id of Expected): --subscription and the id, once, right after the name, and the grammar of the wrapper accepts the call' {
        Set-FakeRest -World $script:World -Uri (Get-StackUri 'stack-forge-twin-run-1') -Step @($script:Row.createGroup, 404)
        $null = Remove-TwinStack -Context $script:Ctx -Expected $script:Expected -SourceCellRg 'rg-source-1' -Wait $script:Zero.Wait
        $argument = @($script:World.CliCall[0].Argument)
        @($argument | Where-Object { $_ -ceq '--subscription' }).Count | Should -Be 1
        $argument.IndexOf('--subscription') | Should -Be ($argument.IndexOf('--name') + 2)
        $argument[$argument.IndexOf('--subscription') + 1] | Should -BeExactly $script:Sub
        { & (Get-Module TwinStack) { param($Argument) Assert-TwinCliArgument -Operation delete -Argument $Argument } ([string[]]$argument) } | Should -Not -Throw
    }
    It 'a proof in one subscription and a context of another is refused (subscription-mismatch) before anything is read or deleted' {
        $expected = [pscustomobject]@{ StackName = 'stack-forge-twin-run-1'; GroupId = "/subscriptions/$($script:OtherSub)/resourceGroups/rg-forge-dt-16c-run-1"; GroupMode = 'create'; RunId = 'run-1' }
        $row = ConvertFrom-Json -InputObject ((ConvertTo-Json -InputObject $script:Row.createGroup -Depth 20).Replace($script:Sub, $script:OtherSub))
        Set-FakeRest -World $script:World -Uri "/subscriptions/$($script:OtherSub)/providers/Microsoft.Resources/deploymentStacks/stack-forge-twin-run-1?api-version=2025-07-01" -Step @($row, 404)
        $thrown = $null
        try { $null = Remove-TwinStack -Context $script:Ctx -Expected $expected -SourceCellRg 'rg-source-1' -Wait $script:Zero.Wait } catch { $thrown = $_ }
        $thrown | Should -Not -BeNullOrEmpty -Because 'the stack was proven and deleted in a subscription that the context does not name'
        $thrown.FullyQualifiedErrorId | Should -BeExactly 'TwinStackCleanupFailed'
        $thrown.Exception.Reason | Should -BeExactly 'cleanup-failed'
        $thrown.Exception.Detail | Should -BeExactly 'subscription-mismatch'
        @($script:World.Calls).Count | Should -Be 0
    }
    It 'a context that names no subscription (<Case>) refuses the delete too (subscription-mismatch): nothing is read and nothing is deleted' -ForEach @(
        @{ Case = 'no member'; Kind = 'absent' }
        @{ Case = 'an empty text'; Kind = 'empty' }
        @{ Case = 'a blank text'; Kind = 'blank' }
        @{ Case = 'a number'; Kind = 'number' }
    ) {
        $bare = [pscustomobject]@{ RunId = 'run-1'; DeadlineUtc = [datetime]::UtcNow.AddMinutes(30) }
        switch ($Kind) {
            'empty' { Add-Member -InputObject $bare -NotePropertyName SubscriptionId -NotePropertyValue '' }
            'blank' { Add-Member -InputObject $bare -NotePropertyName SubscriptionId -NotePropertyValue '  ' }
            'number' { Add-Member -InputObject $bare -NotePropertyName SubscriptionId -NotePropertyValue 7 }
        }
        Set-FakeRest -World $script:World -Uri (Get-StackUri 'stack-forge-twin-run-1') -Step @($script:Row.createGroup, 404)
        $thrown = $null
        try { $null = Remove-TwinStack -Context $bare -Expected $script:Expected -SourceCellRg 'rg-source-1' -Wait $script:Zero.Wait } catch { $thrown = $_ }
        $thrown | Should -Not -BeNullOrEmpty -Because 'the delete went ahead'
        $thrown.Exception.Detail | Should -BeExactly 'subscription-mismatch'
        @($script:World.Calls).Count | Should -Be 0
    }
    It 'the proof and the context may spell the subscription in different letter cases (<Case>): the delete goes out with the lower-case id' -ForEach @(
        @{ Case = 'the proof in capitals'; ProofCase = 'upper'; ContextCase = 'lower' }
        @{ Case = 'the context in capitals'; ProofCase = 'lower'; ContextCase = 'upper' }
    ) {
        $proofSubscription = $(if ($ProofCase -ceq 'upper') { $script:Sub.ToUpperInvariant() } else { $script:Sub })
        $spelled = New-TestContext
        if ($ContextCase -ceq 'upper') { $spelled.SubscriptionId = $script:Sub.ToUpperInvariant() }
        $script:World.Context = $spelled
        $expected = [pscustomobject]@{ StackName = 'stack-forge-twin-run-1'; GroupId = "/subscriptions/$proofSubscription/resourceGroups/rg-forge-dt-16c-run-1"; GroupMode = 'create'; RunId = 'run-1' }
        Set-FakeRest -World $script:World -Uri (Get-StackUri 'stack-forge-twin-run-1') -Step @($script:Row.createGroup, 404)
        $answer = Remove-TwinStack -Context $spelled -Expected $expected -SourceCellRg 'rg-source-1' -Wait $script:Zero.Wait
        $answer.state | Should -BeExactly 'removed'
        $argument = @($script:World.CliCall[0].Argument)
        $argument[$argument.IndexOf('--subscription') + 1] | Should -BeExactly $script:Sub
    }
    It 'refuses an Expected that has no group id' {
        $thrown = $null
        try { $null = Remove-TwinStack -Context $script:Ctx -Expected ([pscustomobject]@{ StackName = 'x' }) -Wait $script:Zero.Wait } catch { $thrown = $_ }
        $thrown.Exception.Detail | Should -BeExactly 'expected-invalid'
        @($script:World.CliCall).Count | Should -Be 0
    }
    It 'a context with no deadline gets 60 minutes from the clock of the wait, and a context with a deadline keeps it as UTC' {
        $zero = New-ZeroWait
        $start = $zero.Clock.Now
        $none = & (Get-Module TwinStack) { param($Wait) Get-TwinDeadline -Context ([pscustomobject]@{ SubscriptionId = 'x' }) -Wait $Wait } $zero.Wait
        ($none - $start).TotalSeconds | Should -Be 3600
        $local = [datetime]::new(2030, 1, 2, 3, 4, 5, [System.DateTimeKind]::Local)
        $kept = & (Get-Module TwinStack) { param($Wait, $Context) Get-TwinDeadline -Context $Context -Wait $Wait } $zero.Wait ([pscustomobject]@{ DeadlineUtc = $local })
        $kept.Kind | Should -Be ([System.DateTimeKind]::Utc)
        $kept.Ticks | Should -Be $local.ToUniversalTime().Ticks
    }
    It 'the clock of a poll waits 15 seconds by default and refuses an interval that is not a finite number of seconds of zero or more' {
        (New-TwinStackWait).PollSeconds | Should -Be 15
        (New-TwinStackWait -PollSeconds 0).PollSeconds | Should -Be 0
        foreach ($bad in @(-1.0, [double]::NaN, [double]::PositiveInfinity, [double]::NegativeInfinity)) { { New-TwinStackWait -PollSeconds $bad } | Should -Throw -ExceptionType ([System.ArgumentException]) }
        $now = & (New-TwinStackWait).UtcNow
        $now.Kind | Should -Be ([System.DateTimeKind]::Utc)
        [math]::Abs(([datetime]::UtcNow - $now).TotalSeconds) | Should -BeLessThan 60
    }
}

Describe 'Test-TwinTeardown checks and deletes nothing' {
    BeforeEach {
        $script:World = New-FakeWorld
        Install-FakeWorld -World $script:World
        $script:Ctx = New-TestContext
        $script:Resources = Read-StackFixture 'residual-resources.json'
    }
    It 'create: stack gone and group 404 is ok' {
        Set-FakeRest -World $script:World -Uri (Get-StackUri 'stack-forge-twin-run-1') -Step @(404)
        Set-FakeRest -World $script:World -Uri (Get-GroupUri 'rg-forge-dt-16c-run-1') -Step @(404)
        $answer = Test-TwinTeardown -Context $script:Ctx -RunId 'run-1' -Group 'rg-forge-dt-16c-run-1' -GroupMode create
        $answer.stackGone | Should -BeTrue
        $answer.groupState | Should -BeExactly 'absent'
        @($answer.residual).Count | Should -Be 0
        $answer.ok | Should -BeTrue
    }
    It 'create: a group that is still there is not ok and lists its resources; a stack that is still there is not ok' {
        Set-FakeRest -World $script:World -Uri (Get-StackUri 'stack-forge-twin-run-1') -Step @(404)
        Set-FakeRest -World $script:World -Uri (Get-GroupUri 'rg-forge-dt-16c-run-1') -Step @([pscustomobject]@{ name = 'rg-forge-dt-16c-run-1' })
        Set-FakeRest -World $script:World -Uri (Get-ResourcesUri 'rg-forge-dt-16c-run-1') -Step @($script:Resources)
        $answer = Test-TwinTeardown -Context $script:Ctx -RunId 'run-1' -Group 'rg-forge-dt-16c-run-1' -GroupMode create
        $answer.ok | Should -BeFalse
        $answer.groupState | Should -BeExactly 'present'
        @($answer.residual).Count | Should -Be 2
        $stillThere = New-FakeWorld
        Install-FakeWorld -World $stillThere
        Set-FakeRest -World $stillThere -Uri (Get-StackUri 'stack-forge-twin-run-1') -Step @((Read-StackFixture 'deleting.json'))
        Set-FakeRest -World $stillThere -Uri (Get-GroupUri 'rg-forge-dt-16c-run-1') -Step @(404)
        $second = Test-TwinTeardown -Context $script:Ctx -RunId 'run-1' -Group 'rg-forge-dt-16c-run-1' -GroupMode create
        $second.stackGone | Should -BeFalse
        $second.ok | Should -BeFalse
    }
    It 'adopt: the group stays, and every resource of it is a residual, tagged or not' {
        Set-FakeRest -World $script:World -Uri (Get-StackUri 'stack-forge-twin-run-1') -Step @(404)
        Set-FakeRest -World $script:World -Uri (Get-GroupUri 'rg-forge-dt-run-1') -Step @([pscustomobject]@{ name = 'rg-forge-dt-run-1' })
        Set-FakeRest -World $script:World -Uri (Get-ResourcesUri 'rg-forge-dt-run-1') -Step @($script:Resources)
        $answer = Test-TwinTeardown -Context $script:Ctx -RunId 'run-1' -Group 'rg-forge-dt-run-1' -GroupMode adopt
        $answer.ok | Should -BeFalse
        @($answer.residual).Count | Should -Be 2
        @($answer.residual) | Should -Contain "/subscriptions/$($script:Sub)/resourceGroups/rg-forge-dt-16c-run-1/providers/Microsoft.Network/networkInterfaces/nic-1"
    }
    It 'adopt: a group with nothing left in it is ok, and a resource list that cannot be read is not' {
        Set-FakeRest -World $script:World -Uri (Get-StackUri 'stack-forge-twin-run-1') -Step @(404)
        Set-FakeRest -World $script:World -Uri (Get-GroupUri 'rg-forge-dt-run-1') -Step @([pscustomobject]@{ name = 'rg-forge-dt-run-1' })
        Set-FakeRest -World $script:World -Uri (Get-ResourcesUri 'rg-forge-dt-run-1') -Step @([pscustomobject]@{ value = @() })
        (Test-TwinTeardown -Context $script:Ctx -RunId 'run-1' -Group 'rg-forge-dt-run-1' -GroupMode adopt).ok | Should -BeTrue
        $broken = New-FakeWorld
        Install-FakeWorld -World $broken
        Set-FakeRest -World $broken -Uri (Get-StackUri 'stack-forge-twin-run-1') -Step @(404)
        Set-FakeRest -World $broken -Uri (Get-GroupUri 'rg-forge-dt-run-1') -Step @([pscustomobject]@{ name = 'rg-forge-dt-run-1' })
        Set-FakeRest -World $broken -Uri (Get-ResourcesUri 'rg-forge-dt-run-1') -Step @(500)
        (Test-TwinTeardown -Context $script:Ctx -RunId 'run-1' -Group 'rg-forge-dt-run-1' -GroupMode adopt).ok | Should -BeFalse
    }
    It 'an unreadable group or stack is not ok (never read as gone), and nothing is ever deleted or written' {
        Set-FakeRest -World $script:World -Uri (Get-StackUri 'stack-forge-twin-run-1') -Step @(500)
        Set-FakeRest -World $script:World -Uri (Get-GroupUri 'rg-forge-dt-16c-run-1') -Step @(500)
        $answer = Test-TwinTeardown -Context $script:Ctx -RunId 'run-1' -Group 'rg-forge-dt-16c-run-1' -GroupMode create
        $answer.stackGone | Should -BeFalse
        $answer.groupState | Should -BeExactly 'unknown'
        $answer.ok | Should -BeFalse
        @($script:World.CliCall).Count | Should -Be 0
        @($script:World.Calls | Where-Object { $_ -notmatch '^rest GET ' }).Count | Should -Be 0
        Should -Invoke Invoke-ScanAzRest -ModuleName TwinStack -Times 0 -ParameterFilter { $Method -and $Method -cne 'GET' }
    }
    It 'reads the stack of the source role by its own name' {
        Set-FakeRest -World $script:World -Uri (Get-StackUri 'stack-forge-twin-src-run-1') -Step @(404)
        Set-FakeRest -World $script:World -Uri (Get-GroupUri 'rg-forge-dt-16c-src-run-1') -Step @(404)
        (Test-TwinTeardown -Context $script:Ctx -RunId 'run-1' -Group 'rg-forge-dt-16c-src-run-1' -GroupMode create -Role source).ok | Should -BeTrue
    }
}

Describe 'New-TwinStack creates in the order lookup, what-if, ref, create, poll' {
    BeforeEach {
        $script:World = New-FakeWorld
        Install-FakeWorld -World $script:World
        $script:Ctx = New-TestContext
        $script:World.Context = $script:Ctx
        $script:Zero = New-ZeroWait
        $script:Plan = New-TestPlan
        $script:StackUri = Get-StackUri 'stack-forge-twin-run-1'
    }
    It 'runs the lookup, then the what-if with no ref, then the create with the ref recorded, then polls until succeeded, and returns what it read' {
        Set-FakeRest -World $script:World -Uri $script:StackUri -Step @(404, (Read-StackFixture 'deploying.json'), (Read-StackFixture 'deploying.json'), (Read-StackFixture 'succeeded.json'))
        $deployed = New-TwinStack -Context $script:Ctx -Plan $script:Plan -Wait $script:Zero.Wait
        ($script:World.Calls | ForEach-Object { ($_ -split ' ')[0..1] -join ' ' }) -join ',' | Should -BeExactly 'rest GET,cli whatif,cli create,rest GET,rest GET,rest GET'
        $script:World.CliCall[0].RefCount | Should -Be 0
        $script:World.CliCall[1].RefCount | Should -Be 1
        @($script:World.CliCall[0].Argument) | Should -Be (@($script:Plan.WhatIfArguments) + @('--subscription', $script:Sub))
        @($script:World.CliCall[1].Argument) | Should -Be (@($script:Plan.Arguments) + @('--subscription', $script:Sub))
        $deployed.ProvisioningState | Should -BeExactly 'succeeded'
        $deployed.StackName | Should -BeExactly 'stack-forge-twin-run-1'
        $deployed.StackId | Should -BeExactly "/subscriptions/$($script:Sub)/providers/Microsoft.Resources/deploymentStacks/stack-forge-twin-run-1"
        $deployed.GroupId | Should -BeExactly "/subscriptions/$($script:Sub)/resourceGroups/rg-forge-dt-16c-run-1"
        $deployed.GroupMode | Should -BeExactly 'create'
        $deployed.ManagedCount | Should -Be 3
        $deployed.Outputs.groupName | Should -BeExactly 'rg-forge-dt-16c-run-1'
        $deployed.Outputs.vnetId | Should -Match '/virtualNetworks/vnet-1$'
        $deployed.Stack.properties.provisioningState | Should -BeExactly 'succeeded'
    }
    It 'pins the what-if and the create to the subscription of the context: --subscription and the lower-case id close each array, once, and the grammar of the wrapper accepts both' {
        Set-FakeRest -World $script:World -Uri $script:StackUri -Step @(404, (Read-StackFixture 'succeeded.json'))
        $null = New-TwinStack -Context $script:Ctx -Plan $script:Plan -Wait $script:Zero.Wait
        $module = Get-Module TwinStack
        @($script:World.CliCall).Count | Should -Be 2
        foreach ($index in 0..1) {
            $call = $script:World.CliCall[$index]
            $call.Operation | Should -BeExactly @('whatif', 'create')[$index]
            $argument = @($call.Argument)
            @($argument | Where-Object { $_ -ceq '--subscription' }).Count | Should -Be 1
            $argument[-2] | Should -BeExactly '--subscription'
            $argument[-1] | Should -BeExactly $script:Sub
            { & $module { param($Operation, $Argument) Assert-TwinCliArgument -Operation $Operation -Argument $Argument } $call.Operation ([string[]]$argument) } | Should -Not -Throw
        }
    }
    It 'takes the subscription of the context in whatever letter case it is spelled, and gives the CLI the lower-case id' {
        $spelled = New-TestContext
        $spelled.SubscriptionId = $script:Sub.ToUpperInvariant()
        $script:World.Context = $spelled
        Set-FakeRest -World $script:World -Uri $script:StackUri -Step @(404, (Read-StackFixture 'succeeded.json'))
        $null = New-TwinStack -Context $spelled -Plan $script:Plan -Wait $script:Zero.Wait
        @($script:World.CliCall).Count | Should -Be 2
        foreach ($call in $script:World.CliCall) { @($call.Argument)[-1] | Should -BeExactly $script:Sub }
    }
    It 'records the cleanup ref with -Context, the kind twin-stack, the stack id and the proof properties stackName, groupId and groupMode' {
        Set-FakeRest -World $script:World -Uri $script:StackUri -Step @(404, (Read-StackFixture 'succeeded.json'))
        $null = New-TwinStack -Context $script:Ctx -Plan $script:Plan -Wait $script:Zero.Wait
        $refs = @($script:Ctx.Restore.CleanupRefs)
        $refs.Count | Should -Be 1
        $refs[0].kind | Should -BeExactly 'twin-stack'
        $refs[0].resourceId | Should -BeExactly "/subscriptions/$($script:Sub)/providers/Microsoft.Resources/deploymentStacks/stack-forge-twin-run-1"
        $refs[0].createdByRunId | Should -BeExactly 'run-1'
        $refs[0].stackName | Should -BeExactly 'stack-forge-twin-run-1'
        $refs[0].groupId | Should -BeExactly "/subscriptions/$($script:Sub)/resourceGroups/rg-forge-dt-16c-run-1"
        $refs[0].groupMode | Should -BeExactly 'create'
    }
    It 'a stack of that exact name that exists is refused (stack-exists): no what-if, no ref, no create' {
        Set-FakeRest -World $script:World -Uri $script:StackUri -Step @((Read-StackFixture 'succeeded.json'))
        $thrown = $null
        try { $null = New-TwinStack -Context $script:Ctx -Plan $script:Plan -Wait $script:Zero.Wait } catch { $thrown = $_ }
        $thrown.FullyQualifiedErrorId | Should -BeExactly 'TwinStackPlanRefused'
        $thrown.Exception.Reason | Should -BeExactly 'twin-group-conflict'
        $thrown.Exception.Detail | Should -BeExactly 'stack-exists'
        @($script:World.CliCall).Count | Should -Be 0
        @($script:Ctx.Restore.CleanupRefs).Count | Should -Be 0
    }
    It 'a lookup that fails other than with 404 creates nothing' {
        Set-FakeRest -World $script:World -Uri $script:StackUri -Step @(500)
        $thrown = $null
        try { $null = New-TwinStack -Context $script:Ctx -Plan $script:Plan -Wait $script:Zero.Wait } catch { $thrown = $_ }
        $thrown.Exception.Reason | Should -BeExactly 'deploy-failed'
        $thrown.Exception.Detail | Should -BeExactly 'stack-unreadable'
        @($script:World.CliCall).Count | Should -Be 0
    }
    It 'a what-if that fails is deploy-failed (whatif) and records no ref and starts no create' {
        Set-FakeRest -World $script:World -Uri $script:StackUri -Step @(404)
        Set-FakeCli -World $script:World -Operation whatif -Step @([pscustomobject]@{ ExitCode = 1; Output = 'ERROR: denied' })
        $thrown = $null
        try { $null = New-TwinStack -Context $script:Ctx -Plan $script:Plan -Wait $script:Zero.Wait } catch { $thrown = $_ }
        $thrown.FullyQualifiedErrorId | Should -BeExactly 'TwinStackDeployFailed'
        $thrown.Exception.Detail | Should -BeExactly 'whatif'
        @($script:World.CliCall | Where-Object { $_.Operation -ceq 'create' }).Count | Should -Be 0
        @($script:Ctx.Restore.CleanupRefs).Count | Should -Be 0
    }
    It 'a create that fails still leaves its ref (it may have created before it failed)' {
        Set-FakeRest -World $script:World -Uri $script:StackUri -Step @(404)
        Set-FakeCli -World $script:World -Operation create -Step @([pscustomobject]@{ ExitCode = 1; Output = 'ERROR: timed out' })
        $thrown = $null
        try { $null = New-TwinStack -Context $script:Ctx -Plan $script:Plan -Wait $script:Zero.Wait } catch { $thrown = $_ }
        $thrown.Exception.Detail | Should -BeExactly 'create'
        @($script:Ctx.Restore.CleanupRefs).Count | Should -Be 1
    }
    It 'a stack that ends failed or canceled is deploy-failed with that word, and one that is not there yet is waited for' {
        foreach ($case in @(@{ Row = (Read-StackFixture 'failed.json'); Word = 'failed' }, @{ Row = $null; Word = 'canceled' })) {
            $world = New-FakeWorld
            Install-FakeWorld -World $world
            $context = New-TestContext
            $world.Context = $context
            $row = $case.Row
            if ($null -eq $row) { $row = Read-StackFixture 'deploying.json'; $row.properties.provisioningState = 'canceled' }
            Set-FakeRest -World $world -Uri $script:StackUri -Step @(404, 404, $row)
            $thrown = $null
            try { $null = New-TwinStack -Context $context -Plan $script:Plan -Wait (New-ZeroWait).Wait } catch { $thrown = $_ }
            $thrown.FullyQualifiedErrorId | Should -BeExactly 'TwinStackDeployFailed'
            $thrown.Exception.Detail | Should -BeExactly $case.Word
            @($world.Calls | Where-Object { $_ -match '^rest GET' }).Count | Should -Be 3
        }
    }
    It 'a stack that is still deploying at the deadline is deploy-failed (timeout)' {
        $zero = New-ZeroWait
        $clock = $zero.Clock
        $context = New-TestContext -Deadline $clock.Now.AddSeconds(5)
        $script:World.Context = $context
        Set-FakeRest -World $script:World -Uri $script:StackUri -Step @(404, (Read-StackFixture 'deploying.json'))
        $wait = New-TwinStackWait -PollSeconds 2 -Sleep { param([double]$Seconds) $clock.Now = $clock.Now.AddSeconds($Seconds) }.GetNewClosure() -UtcNow { $clock.Now }.GetNewClosure()
        $thrown = $null
        try { $null = New-TwinStack -Context $context -Plan $script:Plan -Wait $wait } catch { $thrown = $_ }
        $thrown.Exception.Detail | Should -BeExactly 'timeout'
        @($context.Restore.CleanupRefs).Count | Should -Be 1
    }
    It 'a deadline that the REST door reports is a timeout too' {
        Set-FakeRest -World $script:World -Uri $script:StackUri -Step @(404, 'deadline')
        $thrown = $null
        try { $null = New-TwinStack -Context $script:Ctx -Plan $script:Plan -Wait $script:Zero.Wait } catch { $thrown = $_ }
        $thrown.Exception.Detail | Should -BeExactly 'timeout'
    }
    It 'the ref of an adopt plan carries the adopted group id and the mode adopt' {
        $plan = New-TestPlan -GroupMode adopt -GroupName 'rg-forge-dt-run-1'
        Set-FakeRest -World $script:World -Uri $script:StackUri -Step @(404, (Read-StackFixture 'succeeded.json'))
        $null = New-TwinStack -Context $script:Ctx -Plan $plan -Wait $script:Zero.Wait
        $ref = @($script:Ctx.Restore.CleanupRefs)[0]
        $ref.groupMode | Should -BeExactly 'adopt'
        $ref.groupId | Should -BeExactly "/subscriptions/$($script:Sub)/resourceGroups/rg-forge-dt-run-1"
    }
}

Describe 'Invoke-TwinStackDeployWithCleanup: the approval gate first, and a deploy that does not complete is removed and verified' {
    BeforeEach {
        $script:World = New-FakeWorld
        Install-FakeWorld -World $script:World
        $script:Ctx = New-TestContext
        $script:World.Context = $script:Ctx
        $script:Zero = New-ZeroWait
        $script:Plan = New-TestPlan
        $script:StackUri = Get-StackUri 'stack-forge-twin-run-1'
        $script:Permission = Get-RolePermission 'Contributor'
        $script:Options = New-TestApproval
    }
    It 'the call order is approval gate, stack lookup, what-if, ref, create, poll, and a completed deploy keeps its ref and removes nothing' {
        Set-FakeRest -World $script:World -Uri $script:StackUri -Step @(404, (Read-StackFixture 'succeeded.json'))
        $answer = Invoke-TwinStackDeployWithCleanup -Context $script:Ctx -Options $script:Options -EffectivePermission $script:Permission -Plan $script:Plan -Wait $script:Zero.Wait
        $answer.Succeeded | Should -BeTrue
        $answer.Deployment.ManagedCount | Should -Be 3
        ($script:World.Calls | ForEach-Object { ($_ -split ' ')[0..1] -join ' ' }) -join ',' | Should -BeExactly 'rest GET,cli whatif,cli create,rest GET'
        @($script:Ctx.Restore.CleanupRefs).Count | Should -Be 1
        @($script:World.CleanupCall).Count | Should -Be 0
        Should -Invoke Invoke-RestoreCleanup -ModuleName TwinStack -Times 0
    }
    It 'a deploy that ends failed is removed through the executor for the refs that this call recorded, then verified; the removed ref leaves the context' {
        $null = Add-RestoreCleanupRef -Context $script:Ctx -Kind 'storage-account' -ResourceId "/subscriptions/$($script:Sub)/resourceGroups/rg-forge-dt-16c-run-1/providers/Microsoft.Storage/storageAccounts/sa1"
        Set-FakeRest -World $script:World -Uri $script:StackUri -Step @(404, (Read-StackFixture 'failed.json'), 404)
        Set-FakeRest -World $script:World -Uri (Get-GroupUri 'rg-forge-dt-16c-run-1') -Step @(404)
        $answer = Invoke-TwinStackDeployWithCleanup -Context $script:Ctx -Options $script:Options -EffectivePermission $script:Permission -Plan $script:Plan -Wait $script:Zero.Wait
        $answer.Succeeded | Should -BeFalse
        $answer.Reason | Should -BeExactly 'deploy-failed'
        $answer.Detail | Should -BeExactly 'failed'
        @($script:World.CleanupCall).Count | Should -Be 1
        @($script:World.CleanupCall[0].Ref).Count | Should -Be 1
        $script:World.CleanupCall[0].Ref[0].kind | Should -BeExactly 'twin-stack'
        $answer.Teardown.ok | Should -BeTrue
        @($script:Ctx.Restore.CleanupRefs).Count | Should -Be 1
        @($script:Ctx.Restore.CleanupRefs)[0].kind | Should -BeExactly 'storage-account'
        ($script:World.Calls -join ',') | Should -Match 'cleanup,rest GET /subscriptions/[^ ]+/providers/Microsoft.Resources/deploymentStacks/stack-forge-twin-run-1,rest GET /subscriptions/[^ ]+/resourcegroups/rg-forge-dt-16c-run-1$'
    }
    It 'a deploy of the source role that ends failed is verified against the stack and the group of the SOURCE role, and the twin stack is never read' {
        $plan = New-TestPlan -Role source
        Set-FakeRest -World $script:World -Uri (Get-StackUri 'stack-forge-twin-src-run-1') -Step @(404, (Read-StackFixture 'failed.json'), 404)
        Set-FakeRest -World $script:World -Uri (Get-GroupUri 'rg-forge-dt-16c-src-run-1') -Step @(404)
        $answer = Invoke-TwinStackDeployWithCleanup -Context $script:Ctx -Options $script:Options -EffectivePermission $script:Permission -Plan $plan -Wait $script:Zero.Wait
        $answer.Succeeded | Should -BeFalse
        $answer.Reason | Should -BeExactly 'deploy-failed'
        $answer.Detail | Should -BeExactly 'failed'
        $answer.Teardown.stackGone | Should -BeTrue
        $answer.Teardown.ok | Should -BeTrue
        $calls = @($script:World.Calls)
        $afterCleanup = @($calls | Select-Object -Skip ([array]::IndexOf($calls, 'cleanup') + 1))
        $afterCleanup | Should -Be @("rest GET /subscriptions/$($script:Sub)/providers/Microsoft.Resources/deploymentStacks/stack-forge-twin-src-run-1", "rest GET /subscriptions/$($script:Sub)/resourcegroups/rg-forge-dt-16c-src-run-1")
        @($calls | Where-Object { $_ -match 'deploymentStacks/stack-forge-twin-run-1$' }).Count | Should -Be 0
    }
    It 'a deploy that times out after the create is removed too, and a create that failed leaves its ref for the executor' {
        $zero = New-ZeroWait
        $clock = $zero.Clock
        $context = New-TestContext -Deadline $clock.Now.AddSeconds(3)
        $script:World.Context = $context
        Set-FakeRest -World $script:World -Uri $script:StackUri -Step @(404, (Read-StackFixture 'deploying.json'), 404)
        Set-FakeRest -World $script:World -Uri (Get-GroupUri 'rg-forge-dt-16c-run-1') -Step @(404)
        $wait = New-TwinStackWait -PollSeconds 1 -Sleep { param([double]$Seconds) $clock.Now = $clock.Now.AddSeconds($Seconds) }.GetNewClosure() -UtcNow { $clock.Now }.GetNewClosure()
        $answer = Invoke-TwinStackDeployWithCleanup -Context $context -Options $script:Options -EffectivePermission $script:Permission -Plan $script:Plan -Wait $wait
        $answer.Reason | Should -BeExactly 'deploy-failed'
        $answer.Detail | Should -BeExactly 'timeout'
        @($script:World.CleanupCall).Count | Should -Be 1

        $world = New-FakeWorld
        Install-FakeWorld -World $world
        $second = New-TestContext
        $world.Context = $second
        Set-FakeRest -World $world -Uri $script:StackUri -Step @(404)
        Set-FakeRest -World $world -Uri (Get-GroupUri 'rg-forge-dt-16c-run-1') -Step @(404)
        Set-FakeCli -World $world -Operation create -Step @([pscustomobject]@{ ExitCode = 1; Output = 'ERROR: timed out' })
        $failedCreate = Invoke-TwinStackDeployWithCleanup -Context $second -Options $script:Options -EffectivePermission $script:Permission -Plan $script:Plan -Wait (New-ZeroWait).Wait
        $failedCreate.Detail | Should -BeExactly 'create'
        @($world.CleanupCall).Count | Should -Be 1
    }
    It 'a what-if that fails records no ref, so nothing is removed and nothing is checked' {
        Set-FakeRest -World $script:World -Uri $script:StackUri -Step @(404)
        Set-FakeCli -World $script:World -Operation whatif -Step @([pscustomobject]@{ ExitCode = 1; Output = 'ERROR' })
        $answer = Invoke-TwinStackDeployWithCleanup -Context $script:Ctx -Options $script:Options -EffectivePermission $script:Permission -Plan $script:Plan -Wait $script:Zero.Wait
        $answer.Reason | Should -BeExactly 'deploy-failed'
        $answer.Detail | Should -BeExactly 'whatif'
        @($script:World.CleanupCall).Count | Should -Be 0
        $answer.Teardown | Should -BeNullOrEmpty
    }
    It 'an existing stack of that name is twin-group-conflict, and it is never removed (no ref was recorded for it)' {
        Set-FakeRest -World $script:World -Uri $script:StackUri -Step @((Read-StackFixture 'succeeded.json'))
        $answer = Invoke-TwinStackDeployWithCleanup -Context $script:Ctx -Options $script:Options -EffectivePermission $script:Permission -Plan $script:Plan -Wait $script:Zero.Wait
        $answer.Reason | Should -BeExactly 'twin-group-conflict'
        $answer.Detail | Should -BeExactly 'stack-exists'
        @($script:World.CleanupCall).Count | Should -Be 0
        @($script:World.CliCall).Count | Should -Be 0
    }
    It 'a cleanup that fails, or a teardown that leaves something, is cleanup-failed with the residual ids, and the ref stays' {
        Set-FakeRest -World $script:World -Uri $script:StackUri -Step @(404, (Read-StackFixture 'failed.json'))
        Set-FakeRest -World $script:World -Uri (Get-GroupUri 'rg-forge-dt-16c-run-1') -Step @([pscustomobject]@{ name = 'g' })
        Set-FakeRest -World $script:World -Uri (Get-ResourcesUri 'rg-forge-dt-16c-run-1') -Step @((Read-StackFixture 'residual-resources.json'))
        $stackId = "/subscriptions/$($script:Sub)/providers/Microsoft.Resources/deploymentStacks/stack-forge-twin-run-1"
        $script:World.Cleanup = [pscustomobject]@{ removed = @(); failed = @([pscustomobject]@{ kind = 'twin-stack'; resourceId = $stackId; reason = 'handler-error' }); skipped = @(); wouldRemove = @() }
        $answer = Invoke-TwinStackDeployWithCleanup -Context $script:Ctx -Options $script:Options -EffectivePermission $script:Permission -Plan $script:Plan -Wait $script:Zero.Wait
        $answer.Reason | Should -BeExactly 'cleanup-failed'
        @($answer.ResidualId).Count | Should -Be 2
        @($script:Ctx.Restore.CleanupRefs).Count | Should -Be 1
    }
    It 'an exception that is not a typed one passes on, after the cleanup ran' {
        Set-FakeRest -World $script:World -Uri $script:StackUri -Step @(404)
        Set-FakeRest -World $script:World -Uri (Get-GroupUri 'rg-forge-dt-16c-run-1') -Step @(404)
        Mock Invoke-TwinStackCli -ModuleName TwinStack -MockWith {
            param($Operation)
            if ($Operation -ceq 'create') { throw [System.InvalidOperationException]::new('boom') }
            [pscustomobject]@{ ExitCode = 0; Output = '' }
        }
        { Invoke-TwinStackDeployWithCleanup -Context $script:Ctx -Options $script:Options -EffectivePermission $script:Permission -Plan $script:Plan -Wait $script:Zero.Wait } | Should -Throw -ExceptionType ([System.InvalidOperationException])
        Should -Invoke Invoke-RestoreCleanup -ModuleName TwinStack -Times 1
    }
}

Describe 'Get-TwinGroupState reads the group and its resources through the REST door' {
    BeforeEach {
        $script:World = New-FakeWorld
        Install-FakeWorld -World $script:World
        $script:Ctx = New-TestContext
    }
    It 'a 404 is exists false, and a group is read with its tags and the tags of its resources' {
        Set-FakeRest -World $script:World -Uri (Get-GroupUri 'rg-forge-dt-run-1') -Step @(404)
        (Get-TwinGroupState -Context $script:Ctx -SubscriptionId $script:Sub -Group 'rg-forge-dt-run-1').exists | Should -BeFalse
        $world = New-FakeWorld
        Install-FakeWorld -World $world
        Set-FakeRest -World $world -Uri (Get-GroupUri 'rg-forge-dt-run-1') -Step @([pscustomobject]@{ name = 'rg-forge-dt-run-1'; tags = [pscustomobject]@{ drillId = 'run-1' } })
        Set-FakeRest -World $world -Uri (Get-ResourcesUri 'rg-forge-dt-run-1') -Step @((Read-StackFixture 'residual-resources.json'))
        $state = Get-TwinGroupState -Context $script:Ctx -SubscriptionId $script:Sub -Group 'rg-forge-dt-run-1'
        $state.exists | Should -BeTrue
        @($state.resources).Count | Should -Be 2
        (Test-TwinGroupAdoptable -GroupState $state -RunId 'run-1' -Group 'rg-forge-dt-run-1').Mode | Should -BeExactly 'adopt'
    }
    It 'a failure other than 404 is deploy-failed (group-unreadable): a group whose state is unknown is not used' {
        Set-FakeRest -World $script:World -Uri (Get-GroupUri 'rg-forge-dt-run-1') -Step @(500)
        $thrown = $null
        try { $null = Get-TwinGroupState -Context $script:Ctx -SubscriptionId $script:Sub -Group 'rg-forge-dt-run-1' } catch { $thrown = $_ }
        $thrown.Exception.Detail | Should -BeExactly 'group-unreadable'
    }
    It 'refuses a subscription that is no GUID and a group name that goes into a path' {
        { Get-TwinGroupState -Context $script:Ctx -SubscriptionId 'x' -Group 'rg-forge-dt-run-1' } | Should -Throw
        { Get-TwinGroupState -Context $script:Ctx -SubscriptionId $script:Sub -Group '..' } | Should -Throw
        { Get-TwinGroupState -Context $script:Ctx -SubscriptionId $script:Sub -Group 'rg/x' } | Should -Throw
    }
}

Describe 'Test-TwinStackOutOfSyncText recognises the message and nothing else' {
    It 'holds the documented sentence, in the fixture text and in a longer text, and nothing else is the error' {
        Test-TwinStackOutOfSyncText -Text ([string](Read-StackFixture 'outofsync-error.json').output) | Should -BeTrue
        Test-TwinStackOutOfSyncText -Text 'prefix might not have an accurate list of managed resources suffix' | Should -BeTrue
        Test-TwinStackOutOfSyncText -Text 'MIGHT NOT HAVE AN ACCURATE LIST OF MANAGED RESOURCES' | Should -BeFalse
        Test-TwinStackOutOfSyncText -Text 'might not have an accurate list' | Should -BeFalse
        Test-TwinStackOutOfSyncText -Text '' | Should -BeFalse
        Test-TwinStackOutOfSyncText -Text $null | Should -BeFalse
    }
    It 'survives the redaction of the wrapper: a stack name and an id in the message do not hide the sentence' {
        $text = [string](Read-StackFixture 'outofsync-error.json').output
        Test-TwinStackOutOfSyncText -Text (ConvertTo-ScanRedactedMessage -Text $text) | Should -BeTrue
    }
}

Describe 'the stack fixtures parse, say that they are documentation, and carry what the tests read' {
    It '<File> is JSON that says source documentation and holds no GUID' -ForEach @(
        @{ File = 'succeeded.json' }, @{ File = 'deploying.json' }, @{ File = 'failed.json' }, @{ File = 'deleting.json' }, @{ File = 'outofsync-error.json' }, @{ File = 'notfound.json' },
        @{ File = 'list-with-other-stacks.json' }, @{ File = 'residual-resources.json' }, @{ File = 'group-state/absent.json' }, @{ File = 'group-state/present-own.json' },
        @{ File = 'group-state/present-other-run.json' }, @{ File = 'group-state/present-no-tag.json' }, @{ File = 'group-state/present-bad-prefix.json' }, @{ File = 'cleanup/refs.json' }, @{ File = 'cleanup/stacks.json' }
    ) {
        $text = [System.IO.File]::ReadAllText((Join-Path $script:FixtureRoot $File))
        $json = ConvertFrom-Json -InputObject $text
        $json.source | Should -BeExactly 'documentation'
        @(Get-FixtureLeak -Text $text).Count | Should -Be 0
        $text | Should -Not -Match '[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}'
        $text.EndsWith("`n") | Should -BeTrue
    }
    It 'every stack row has an id, a name, tags, a provisioning state and a managed list where the tests read one' {
        foreach ($file in @('succeeded.json', 'deploying.json', 'failed.json', 'deleting.json')) {
            $row = Read-StackFixture $file
            $row.name | Should -BeExactly 'stack-forge-twin-run-1'
            $row.tags.drillId | Should -BeExactly 'run-1'
            $row.properties.provisioningState | Should -Not -BeNullOrEmpty
            ($row.properties.PSObject.Properties.Name -contains 'resources') | Should -BeTrue
        }
        (Read-StackFixture 'failed.json').properties.error.code | Should -Not -BeNullOrEmpty
        (Read-StackFixture 'succeeded.json').properties.resources.Count | Should -Be 3
        (Read-StackFixture 'list-with-other-stacks.json').value.Count | Should -Be 3
        $refs = (Read-StackFixture 'cleanup/refs.json').refs
        foreach ($name in @('created', 'adopted', 'noProof', 'sweeper')) { $refs.$name.kind | Should -BeExactly 'twin-stack' }
        (Read-StackFixture 'cleanup/stacks.json').stacks.PSObject.Properties.Name.Count | Should -BeGreaterOrEqual 11
    }
}

Describe 'the run tags: the plan carries the four of them, and a stack that succeeded must carry them' {
    BeforeEach {
        $script:World = New-FakeWorld
        Install-FakeWorld -World $script:World
        $script:Ctx = New-TestContext
        $script:World.Context = $script:Ctx
        $script:Zero = New-ZeroWait
        $script:Plan = New-TestPlan
        $script:StackUri = Get-StackUri 'stack-forge-twin-run-1'
    }
    It 'New-TwinStackPlan returns the four run tags that Get-ForgeRunTag wrote as Tag, and no other key' {
        $real = Get-ForgeRunTag -RunId 'run-1' -TtlMinutes 150 -Now $script:Now
        @($script:Plan.Tag.Keys | Sort-Object -CaseSensitive) | Should -Be @('drillId', 'forge-drill-id', 'forge-expires-utc', 'forge-ttl-minutes')
        foreach ($name in $real.Keys) { $script:Plan.Tag[$name] | Should -BeExactly $real[$name] }
    }
    It 'Test-TwinStackTag passes the row of the fixture, whose expiry ConvertFrom-Json made a date of' {
        $row = Read-StackFixture 'succeeded.json'
        $row.tags.'forge-expires-utc' | Should -BeOfType ([datetime])
        $check = Test-TwinStackTag -Stack $row -Tag $script:Plan.Tag
        $check.Ok | Should -BeTrue
        @($check.Missing).Count | Should -Be 0
    }
    It 'Test-TwinStackTag names the tags that are absent or differ, never a value, and compares the names without regard to case' {
        $row = Read-StackFixture 'succeeded.json'
        $row.tags.PSObject.Properties.Remove('forge-ttl-minutes')
        $row.tags.drillId = 'run-2'
        $check = Test-TwinStackTag -Stack $row -Tag $script:Plan.Tag
        $check.Ok | Should -BeFalse
        @($check.Missing) | Should -Be @('drillId', 'forge-ttl-minutes')
        $upper = Read-StackFixture 'succeeded.json'
        $upper.tags = [pscustomobject]@{ DRILLID = 'run-1'; 'FORGE-DRILL-ID' = 'run-1'; 'Forge-Ttl-Minutes' = '150'; 'forge-expires-utc' = '2026-11-10T12:00:00Z' }
        (Test-TwinStackTag -Stack $upper -Tag $script:Plan.Tag).Ok | Should -BeTrue
        (Test-TwinStackTag -Stack $null -Tag $script:Plan.Tag).Ok | Should -BeFalse
        @((Test-TwinStackTag -Stack ([pscustomobject]@{ name = 'x' }) -Tag $script:Plan.Tag).Missing).Count | Should -Be 4
    }
    It 'a stack that succeeded without the run tags is deploy-failed (tags-missing), and its ref stays recorded for the cleanup' {
        $row = Read-StackFixture 'succeeded.json'
        $row.tags = [pscustomobject]@{}
        Set-FakeRest -World $script:World -Uri $script:StackUri -Step @(404, $row)
        $thrown = $null
        try { $null = New-TwinStack -Context $script:Ctx -Plan $script:Plan -Wait $script:Zero.Wait } catch { $thrown = $_ }
        $thrown.FullyQualifiedErrorId | Should -BeExactly 'TwinStackDeployFailed'
        $thrown.Exception.Detail | Should -BeExactly 'tags-missing'
        @($script:Ctx.Restore.CleanupRefs).Count | Should -Be 1
    }
    It 'through Invoke-TwinStackDeployWithCleanup that stack is removed through the executor and reported as deploy-failed (tags-missing)' {
        $row = Read-StackFixture 'succeeded.json'
        $row.tags = [pscustomobject]@{}
        Set-FakeRest -World $script:World -Uri $script:StackUri -Step @(404, $row, 404)
        Set-FakeRest -World $script:World -Uri (Get-GroupUri 'rg-forge-dt-16c-run-1') -Step @(404)
        $answer = Invoke-TwinStackDeployWithCleanup -Context $script:Ctx -Options (New-TestApproval) -EffectivePermission (Get-RolePermission 'Contributor') -Plan $script:Plan -Wait $script:Zero.Wait
        $answer.Succeeded | Should -BeFalse
        $answer.Reason | Should -BeExactly 'deploy-failed'
        $answer.Detail | Should -BeExactly 'tags-missing'
        @($script:World.CleanupCall).Count | Should -Be 1
    }
}

Describe 'the reads of the pre-flight go through the REST door and the wrapper' {
    BeforeEach {
        $script:World = New-FakeWorld
        Install-FakeWorld -World $script:World
        $script:Ctx = New-TestContext
        $script:World.Context = $script:Ctx
        $script:PermissionUri = "/subscriptions/$($script:Sub)/providers/Microsoft.Authorization/permissions?api-version=2022-04-01"
        $script:ListUri = "/subscriptions/$($script:Sub)/providers/Microsoft.Resources/deploymentStacks?api-version=2025-07-01"
        $script:ObservedPermission = ConvertFrom-Json -InputObject ([System.IO.File]::ReadAllText((Join-Path $script:RepoRoot 'tests' 'twin-fidelity' 'fixtures' 'stack' 'permissions-subscription.json')))
    }
    It 'Get-TwinEffectivePermission reads the permissions of the subscription at the api-version of the module and returns the entries' {
        Set-FakeRest -World $script:World -Uri $script:PermissionUri -Step @($script:ObservedPermission)
        $read = Get-TwinEffectivePermission -Context $script:Ctx -SubscriptionId $script:Sub
        $read.State | Should -BeExactly 'ok'
        @($read.Permission).Count | Should -Be 1
        @($read.Permission[0].actions) | Should -Be @('*')
        @($read.Permission[0].notActions).Count | Should -Be 0
        ($script:World.Calls -join ',') | Should -BeExactly "rest GET /subscriptions/$($script:Sub)/providers/Microsoft.Authorization/permissions"
        (Test-TwinStackApproval -Options (New-TestApproval) -Context $script:Ctx -EffectivePermission $read.Permission).Ok | Should -BeTrue
    }
    It 'Get-TwinEffectivePermission keeps the actions and the notActions of every entry and drops what is not text, so that a denied delete shows as a missing action' {
        $answer = [pscustomobject]@{ value = @([pscustomobject]@{ actions = @('Microsoft.Resources/*', 5); notActions = @('Microsoft.Resources/deploymentStacks/delete') }, [pscustomobject]@{ actions = @(); dataActions = @('x') }) }
        Set-FakeRest -World $script:World -Uri $script:PermissionUri -Step @($answer)
        $read = Get-TwinEffectivePermission -Context $script:Ctx -SubscriptionId $script:Sub
        @($read.Permission).Count | Should -Be 2
        @($read.Permission[0].actions) | Should -Be @('Microsoft.Resources/*')
        @($read.Permission[0].notActions) | Should -Be @('Microsoft.Resources/deploymentStacks/delete')
        @($read.Permission[1].actions).Count | Should -Be 0
        $gate = Test-TwinStackApproval -Options (New-TestApproval) -Context $script:Ctx -EffectivePermission $read.Permission
        $gate.Detail | Should -BeExactly 'missing-action'
        @($gate.Missing) | Should -Be @('Microsoft.Resources/deploymentStacks/delete')
    }
    It 'Get-TwinEffectivePermission is unreadable for a refused read, an empty answer and an answer with no value list, and a deadline passes on' -ForEach @(
        @{ Name = 'a refused read'; Step = 403 }
        @{ Name = 'an empty answer'; Step = 'EMPTY' }
        @{ Name = 'an answer without a value list'; Step = [pscustomobject]@{ other = 1 } }
        @{ Name = 'a value that is text'; Step = [pscustomobject]@{ value = 'x' } }
    ) {
        $answer = $(if ($Step -is [string] -and $Step -ceq 'EMPTY') { $null } else { $Step })
        Set-FakeRest -World $script:World -Uri $script:PermissionUri -Step @($answer)
        $read = Get-TwinEffectivePermission -Context $script:Ctx -SubscriptionId $script:Sub
        $read.State | Should -BeExactly 'unreadable'
        @($read.Permission).Count | Should -Be 0
    }
    It 'Get-TwinEffectivePermission and Get-TwinStackCount let ScanDeadlineExceeded through and refuse a subscription that is no GUID' {
        Set-FakeRest -World $script:World -Uri $script:PermissionUri -Step @('deadline')
        Set-FakeRest -World $script:World -Uri $script:ListUri -Step @('deadline')
        { Get-TwinEffectivePermission -Context $script:Ctx -SubscriptionId $script:Sub } | Should -Throw -ExceptionType ([ScanDeadlineExceeded])
        { Get-TwinStackCount -Context $script:Ctx -SubscriptionId $script:Sub } | Should -Throw -ExceptionType ([ScanDeadlineExceeded])
        { Get-TwinEffectivePermission -Context $script:Ctx -SubscriptionId 'x' } | Should -Throw
        { Get-TwinStackCount -Context $script:Ctx -SubscriptionId 'x' } | Should -Throw
    }
    It 'Get-TwinStackCount counts an empty list (none) and the list with other stacks (three), both within the quota' {
        Set-FakeRest -World $script:World -Uri $script:ListUri -Step @((ConvertFrom-Json -InputObject ([System.IO.File]::ReadAllText((Join-Path $script:RepoRoot 'tests' 'twin-fidelity' 'fixtures' 'stack' 'stack-list.json')))))
        $none = Get-TwinStackCount -Context $script:Ctx -SubscriptionId $script:Sub
        $none.Count | Should -Be 0
        $none.Ok | Should -BeTrue
        $none.State | Should -BeExactly 'ok'
        $none.Threshold | Should -Be 720
        $none.Detail | Should -BeNullOrEmpty
        Set-FakeRest -World $script:World -Uri $script:ListUri -Step @((Read-StackFixture 'list-with-other-stacks.json'))
        (Get-TwinStackCount -Context $script:Ctx -SubscriptionId $script:Sub).Count | Should -Be 3
        ($script:World.Calls | Select-Object -First 1) | Should -BeExactly "rest GET /subscriptions/$($script:Sub)/providers/Microsoft.Resources/deploymentStacks"
    }
    It 'the threshold is 90 percent of 800: <Count> stacks give Ok <Ok>' -ForEach @(
        @{ Count = 0; Ok = $true }
        @{ Count = 719; Ok = $true }
        @{ Count = 720; Ok = $false }
        @{ Count = 800; Ok = $false }
    ) {
        $items = [object[]]::new($Count)
        for ($index = 0; $index -lt $Count; $index++) { $items[$index] = [pscustomobject]@{ name = "stack-$index" } }
        Set-FakeRest -World $script:World -Uri $script:ListUri -Step @([pscustomobject]@{ value = $items })
        $answer = Get-TwinStackCount -Context $script:Ctx -SubscriptionId $script:Sub
        $answer.Ok | Should -Be $Ok
        $answer.Count | Should -Be $Count
        $answer.Detail | Should -Be $(if ($Ok) { $null } else { 'stack-quota' })
    }
    It 'a list with a next link is not counted whole (count-incomplete), and at the threshold it is stack-quota whatever the state' {
        Set-FakeRest -World $script:World -Uri $script:ListUri -Step @([pscustomobject]@{ value = @([pscustomobject]@{ name = 'a' }); nextLink = 'https://management.azure.com/next?api-version=2025-07-01&$skiptoken=x' })
        $partial = Get-TwinStackCount -Context $script:Ctx -SubscriptionId $script:Sub
        $partial.State | Should -BeExactly 'incomplete'
        $partial.Ok | Should -BeFalse
        $partial.Detail | Should -BeExactly 'count-incomplete'
        $items = [object[]]::new(720)
        for ($index = 0; $index -lt 720; $index++) { $items[$index] = [pscustomobject]@{ name = "stack-$index" } }
        Set-FakeRest -World $script:World -Uri $script:ListUri -Step @([pscustomobject]@{ value = $items; nextLink = 'https://management.azure.com/next' })
        (Get-TwinStackCount -Context $script:Ctx -SubscriptionId $script:Sub).Detail | Should -BeExactly 'stack-quota'
    }
    It 'a list that cannot be read is not within the quota (count-unreadable)' -ForEach @(
        @{ Name = 'a refused read'; Step = 500 }
        @{ Name = 'an empty answer'; Step = 'EMPTY' }
        @{ Name = 'an answer without a value list'; Step = [pscustomobject]@{ other = 1 } }
    ) {
        $listed = $(if ($Step -is [string] -and $Step -ceq 'EMPTY') { $null } else { $Step })
        Set-FakeRest -World $script:World -Uri $script:ListUri -Step @($listed)
        $answer = Get-TwinStackCount -Context $script:Ctx -SubscriptionId $script:Sub
        $answer.Ok | Should -BeFalse
        $answer.State | Should -BeExactly 'unreadable'
        $answer.Detail | Should -BeExactly 'count-unreadable'
    }
    It 'Test-TwinCliVersion runs only the version operation and compares the numbers, not the text: <Text> gives Ok <Ok> (<Detail>)' -ForEach @(
        @{ Text = '2.92.0'; Ok = $true; Detail = '' }
        @{ Text = '2.61.0'; Ok = $true; Detail = '' }
        @{ Text = '2.60.9'; Ok = $false; Detail = 'cli-too-old' }
        @{ Text = '2.9.100'; Ok = $false; Detail = 'cli-too-old' }
        @{ Text = '2.100.0'; Ok = $true; Detail = '' }
        @{ Text = '3.0.0'; Ok = $true; Detail = '' }
        @{ Text = '1.99.99'; Ok = $false; Detail = 'cli-too-old' }
    ) {
        Set-FakeCli -World $script:World -Operation version -Step @([pscustomobject]@{ ExitCode = 0; Output = "{`n  `"azure-cli`": `"$Text`",`n  `"azure-cli-core`": `"$Text`"`n}" })
        $check = Test-TwinCliVersion
        $check.Ok | Should -Be $Ok
        [string]$check.Detail | Should -BeExactly $Detail
        $check.Version.ToString() | Should -BeExactly $Text
        @($script:World.CliCall).Count | Should -Be 1
        $script:World.CliCall[0].Operation | Should -BeExactly 'version'
        @($script:World.CliCall[0].Argument) | Should -Be @('version')
        $script:World.CliCall[0].Bypass | Should -BeFalse
    }
    It 'Test-TwinCliVersion reads the version fixture, and a failed or unreadable answer is not ok' {
        $lines = (ConvertFrom-Json -InputObject ([System.IO.File]::ReadAllText((Join-Path $script:RepoRoot 'tests' 'twin-fidelity' 'fixtures' 'stack' 'cli-version.json')))).lines
        Set-FakeCli -World $script:World -Operation version -Step @([pscustomobject]@{ ExitCode = 0; Output = ($lines -join "`n") })
        (Test-TwinCliVersion).Version.ToString() | Should -BeExactly '2.92.0'
        Set-FakeCli -World $script:World -Operation version -Step @([pscustomobject]@{ ExitCode = 1; Output = '{ "azure-cli": "2.92.0" }' })
        (Test-TwinCliVersion).Detail | Should -BeExactly 'cli-failed'
        foreach ($text in @('', '{}', '{ "azure-cli-core": "2.92.0" }', '{ "azure-cli": "x.y.z" }', '{ "azure-cli": "2.92" }')) {
            Set-FakeCli -World $script:World -Operation version -Step @([pscustomobject]@{ ExitCode = 0; Output = $text })
            $check = Test-TwinCliVersion
            $check.Ok | Should -BeFalse -Because $text
            $check.Detail | Should -BeExactly 'cli-unparsed' -Because $text
        }
    }
}

Describe 'Read-TwinBuilderPlan reads the plan and the parameters file by property name' {
    BeforeAll {
        function Write-PlanFile {
            param([Parameter(Mandatory)][string]$Artifacts, [AllowNull()][object]$Json, [switch]$NoParameters)
            $folder = Join-Path $Artifacts 'stage-modules' 'deploy'
            $null = New-Item -ItemType Directory -Force -Path $folder
            $utf8 = [System.Text.UTF8Encoding]::new($false)
            if ($null -ne $Json) { [System.IO.File]::WriteAllText((Join-Path $folder 'twin-builder.plan.json'), [string]$Json, $utf8) }
            if (-not $NoParameters) { [System.IO.File]::WriteAllBytes((Join-Path $folder 'twin-builder.parameters.json'), [byte[]](0, 255, 7, 8)) }
        }
        $script:GoodPlan = @'
{ "group": { "name": "rg-forge-dt-16c-run-1", "mode": "create", "region": "westus" },
  "tags": { "drillId": "run-1", "forge-drill-id": "run-1", "forge-ttl-minutes": "150", "forge-expires-utc": "2026-11-10T12:00:00Z", "costCenter": "x" } }
'@
    }
    BeforeEach { $script:Artifacts = Join-Path $TestDrive ('a-' + [guid]::NewGuid().ToString('N')) }
    It 'returns the group, the region, the tags object and the path of the parameters file, without reading that file' {
        Write-PlanFile -Artifacts $script:Artifacts -Json $script:GoodPlan
        $plan = Read-TwinBuilderPlan -ArtifactsDir $script:Artifacts
        $plan.GroupName | Should -BeExactly 'rg-forge-dt-16c-run-1'
        $plan.GroupMode | Should -BeExactly 'create'
        $plan.Region | Should -BeExactly 'westus'
        $plan.ParametersFile | Should -BeExactly (Join-Path $script:Artifacts 'stage-modules' 'deploy' 'twin-builder.parameters.json')
        $plan.Tag.costCenter | Should -BeExactly 'x'
    }
    It 'the whole group tag set goes in: ConvertTo-TwinRunTag takes the four run tags by key and writes the date back as text' {
        Write-PlanFile -Artifacts $script:Artifacts -Json $script:GoodPlan
        $plan = Read-TwinBuilderPlan -ArtifactsDir $script:Artifacts
        $plan.Tag.'forge-expires-utc' | Should -BeOfType ([datetime])
        $tag = ConvertTo-TwinRunTag -Tag $plan.Tag
        @($tag.Keys | Sort-Object -CaseSensitive) | Should -Be @('drillId', 'forge-drill-id', 'forge-expires-utc', 'forge-ttl-minutes')
        $tag['forge-expires-utc'] | Should -BeExactly '2026-11-10T12:00:00Z'
        $tag['forge-ttl-minutes'] | Should -BeExactly '150'
    }
    It '<Name> is customer-config with the detail <Detail>' -ForEach @(
        @{ Name = 'a missing plan'; Detail = 'plan-missing'; Json = 'NONE'; NoParameters = $false }
        @{ Name = 'a missing parameters file'; Detail = 'plan-missing'; Json = 'GOOD'; NoParameters = $true }
        @{ Name = 'a plan that is not JSON'; Detail = 'plan-invalid'; Json = '{'; NoParameters = $false }
        @{ Name = 'a plan that is an array'; Detail = 'plan-invalid'; Json = '[]'; NoParameters = $false }
        @{ Name = 'a plan that is a text'; Detail = 'plan-invalid'; Json = '"x"'; NoParameters = $false }
        @{ Name = 'a plan that is null'; Detail = 'plan-invalid'; Json = 'null'; NoParameters = $false }
        @{ Name = 'a plan without a group'; Detail = 'plan-invalid'; Json = '{ "tags": {} }'; NoParameters = $false }
        @{ Name = 'a plan without a group name'; Detail = 'plan-invalid'; Json = '{ "group": { "mode": "create", "region": "westus" }, "tags": {} }'; NoParameters = $false }
        @{ Name = 'a plan without a group mode'; Detail = 'plan-invalid'; Json = '{ "group": { "name": "g", "region": "westus" }, "tags": {} }'; NoParameters = $false }
        @{ Name = 'a plan without a region'; Detail = 'plan-invalid'; Json = '{ "group": { "name": "g", "mode": "create" }, "tags": {} }'; NoParameters = $false }
        @{ Name = 'a group name that is a number'; Detail = 'plan-invalid'; Json = '{ "group": { "name": 5, "mode": "create", "region": "westus" }, "tags": {} }'; NoParameters = $false }
        @{ Name = 'a group name that is empty'; Detail = 'plan-invalid'; Json = '{ "group": { "name": "", "mode": "create", "region": "westus" }, "tags": {} }'; NoParameters = $false }
        @{ Name = 'a plan without tags'; Detail = 'plan-invalid'; Json = '{ "group": { "name": "g", "mode": "create", "region": "westus" } }'; NoParameters = $false }
        @{ Name = 'tags that are a list'; Detail = 'plan-invalid'; Json = '{ "group": { "name": "g", "mode": "create", "region": "westus" }, "tags": ["drillId"] }'; NoParameters = $false }
        @{ Name = 'tags that are a text'; Detail = 'plan-invalid'; Json = '{ "group": { "name": "g", "mode": "create", "region": "westus" }, "tags": "x" }'; NoParameters = $false }
    ) {
        $json = switch ($Json) { 'GOOD' { $script:GoodPlan } 'NONE' { $null } default { $Json } }
        Write-PlanFile -Artifacts $script:Artifacts -Json $json -NoParameters:$NoParameters
        $thrown = $null
        try { $null = Read-TwinBuilderPlan -ArtifactsDir $script:Artifacts } catch { $thrown = $_ }
        $thrown.FullyQualifiedErrorId | Should -BeExactly 'TwinStackPlanRefused'
        $thrown.Exception.Reason | Should -BeExactly 'customer-config'
        $thrown.Exception.Detail | Should -BeExactly $Detail
    }
    It 'an artifacts folder that is empty or absent is plan-missing' -ForEach @(@{ Folder = 'EMPTY' }, @{ Folder = 'NULL' }, @{ Folder = 'ABSENT' }) {
        $folder = switch ($Folder) { 'EMPTY' { '' } 'NULL' { $null } default { Join-Path $TestDrive 'nowhere' } }
        $thrown = $null
        try { $null = Read-TwinBuilderPlan -ArtifactsDir $folder } catch { $thrown = $_ }
        $thrown.Exception.Detail | Should -BeExactly 'plan-missing'
    }
}

Describe 'the module entrypoint twin-stack.ps1 answers the pre-flight and returns one stage-module result' {
    BeforeAll {
        $script:Entry = Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'stage-modules' 'deploy' 'twin-stack.ps1'
        $script:Module = Get-Module TwinStack
        $script:OriginalRoot = & $script:Module { $script:RepoRoot }
        $script:PermissionUri = "/subscriptions/$($script:Sub)/providers/Microsoft.Authorization/permissions?api-version=2022-04-01"
        $script:ListUri = "/subscriptions/$($script:Sub)/providers/Microsoft.Resources/deploymentStacks?api-version=2025-07-01"
        $script:GroupUri = Get-GroupUri 'rg-forge-dt-16c-run-1'
        $script:StackUri = Get-StackUri 'stack-forge-twin-run-1'

        function Read-ApiFixture {
            param([Parameter(Mandatory)][string]$Path)
            ConvertFrom-Json -InputObject ([System.IO.File]::ReadAllText((Join-Path $script:RepoRoot 'tests' 'twin-fidelity' 'fixtures' 'stack' $Path)))
        }
        # The plan and the parameters file that the twin builder would have written, with the group tag set of Get-ForgeRunTag and one more key.
        function Write-TwinPlan {
            param([Parameter(Mandatory)]$Context, [string]$GroupMode = 'create', [string]$GroupName = 'rg-forge-dt-16c-run-1')
            $folder = Join-Path $Context.ArtifactsDir 'stage-modules' 'deploy'
            $null = New-Item -ItemType Directory -Force -Path $folder
            $tags = Get-ForgeRunTag -RunId 'run-1' -TtlMinutes 150 -Now $script:Now
            $tags['costCenter'] = 'x'
            $plan = [ordered]@{ group = [ordered]@{ name = $GroupName; mode = $GroupMode; region = 'westus' }; tags = $tags }
            $utf8 = [System.Text.UTF8Encoding]::new($false)
            [System.IO.File]::WriteAllText((Join-Path $folder 'twin-builder.plan.json'), (ConvertTo-Json -InputObject $plan -Depth 4), $utf8)
            [System.IO.File]::WriteAllText((Join-Path $folder 'twin-builder.parameters.json'), '{}', $utf8)
        }
        # The stack template is not in this repository: the module gets a repository root of its own under the test drive (the module-scope variable that Get-TwinStackTemplatePath reads),
        # and the real function resolves, refuses or misses the template there. AfterEach puts the root back.
        function Install-Template {
            param([switch]$Missing, [switch]$Derived)
            $root = $(if ($Derived) { Join-Path $TestDrive 'derived' 'repo' } elseif ($Missing) { Join-Path $TestDrive 'no-repo' } else { Join-Path $TestDrive 'repo' })
            $file = Join-Path $root 'src' 'bicep' 'foundation' 'twin-builder' 'main.bicep'
            if (-not $Missing) {
                $null = New-Item -ItemType Directory -Force -Path (Split-Path -Parent $file)
                [System.IO.File]::WriteAllText($file, 'targetScope = ''subscription''', [System.Text.UTF8Encoding]::new($false))
            }
            & $script:Module { param($Root) $script:RepoRoot = $Root } $root
        }
        function Install-ReadyWorld {
            param([Parameter(Mandatory)]$World, [object]$Permission = $null)
            if ($null -eq $Permission) { $Permission = Read-ApiFixture 'permissions-subscription.json' }
            Set-FakeRest -World $World -Uri $script:PermissionUri -Step @($Permission)
            Set-FakeRest -World $World -Uri $script:ListUri -Step @((Read-ApiFixture 'stack-list.json'))
            Set-FakeRest -World $World -Uri $script:GroupUri -Step @(404)
            Set-FakeRest -World $World -Uri $script:StackUri -Step @(404, (Read-StackFixture 'succeeded.json'))
            Set-FakeCli -World $World -Operation version -Step @([pscustomobject]@{ ExitCode = 0; Output = '{ "azure-cli": "2.92.0", "azure-cli-core": "2.92.0" }' })
        }
        function Get-ShortCall {
            param([Parameter(Mandatory)]$World)
            @($World.Calls | ForEach-Object {
                    if ($_ -match 'Microsoft.Authorization/permissions$') { 'rest permissions' }
                    elseif ($_ -match 'deploymentStacks/stack-forge-twin-run-1$') { 'rest stack' }
                    elseif ($_ -match 'deploymentStacks$') { 'rest list' }
                    elseif ($_ -match 'resourcegroups/rg-forge-dt-16c-run-1$') { 'rest group' }
                    else { $_ }
                })
        }
        function Get-Summary {
            param([Parameter(Mandatory)]$Context)
            $path = Join-Path $Context.ArtifactsDir 'stage-modules' 'deploy' 'twin-stack.summary.json'
            if (-not (Test-Path -LiteralPath $path)) { return $null }
            ConvertFrom-Json -InputObject ([System.IO.File]::ReadAllText($path))
        }
    }
    BeforeEach {
        $script:World = New-FakeWorld
        Install-FakeWorld -World $script:World
        $script:Ctx = New-TestContext
        $script:World.Context = $script:Ctx
        Remove-Item -LiteralPath $script:Ctx.ArtifactsDir -Recurse -Force -ErrorAction SilentlyContinue
        Install-Template
        $script:Options = New-TestApproval
    }
    AfterEach {
        & $script:Module { param($Root) $script:RepoRoot = $Root } $script:OriginalRoot
    }

    Context 'the pre-flight' {
        It 'with no approval record the first row is role, and nothing is read' {
            $rows = @(& $script:Entry -Context $script:Ctx -Options @{} -Preflight)
            $rows.Count | Should -Be 1
            $rows[0].id | Should -BeExactly 'role'
            $rows[0].ok | Should -BeFalse
            $rows[0].message | Should -BeExactly 'stack-permission-not-approved'
            @($script:World.Calls).Count | Should -Be 0
        }
        It 'a record that names Azure Deployment Stack Owner is refused before any read' {
            $rows = @(& $script:Entry -Context $script:Ctx -Options (New-TestApproval -Role @('Azure Deployment Stack Owner')) -Preflight)
            $rows[-1].id | Should -BeExactly 'role'
            @($script:World.Calls).Count | Should -Be 0
        }
        It 'every check passes: six rows, all ok, in the order of the plan, and the reads are one call each' {
            Write-TwinPlan -Context $script:Ctx
            Install-ReadyWorld -World $script:World
            $rows = @(& $script:Entry -Context $script:Ctx -Options $script:Options -Preflight)
            @($rows | ForEach-Object { $_.id }) | Should -Be @('approval-record', 'plan-files', 'cli-version', 'effective-permissions', 'stack-count', 'group-state')
            foreach ($row in $rows) {
                $row.ok | Should -BeTrue
                $row.id | Should -Match '^[a-z0-9][a-z0-9-]{0,63}$'
                $row.kind | Should -Not -BeNullOrEmpty
                $row.message | Should -BeOfType ([string])
            }
            (Get-ShortCall -World $script:World) -join ',' | Should -BeExactly 'cli version,rest permissions,rest list,rest group'
        }
        It 'the pre-flight changes nothing: no file, no ref, no create, and the only CLI call is the version' {
            Write-TwinPlan -Context $script:Ctx
            Install-ReadyWorld -World $script:World
            $before = @(Get-ChildItem -LiteralPath $script:Ctx.ArtifactsDir -Recurse -File | ForEach-Object { '{0}|{1}' -f $_.FullName, $_.Length })
            $null = @(& $script:Entry -Context $script:Ctx -Options $script:Options -Preflight)
            $after = @(Get-ChildItem -LiteralPath $script:Ctx.ArtifactsDir -Recurse -File | ForEach-Object { '{0}|{1}' -f $_.FullName, $_.Length })
            $after | Should -Be $before
            @($script:Ctx.Restore.CleanupRefs).Count | Should -Be 0
            @($script:World.CliCall | ForEach-Object { $_.Operation }) | Should -Be @('version')
        }
        It 'the pre-flight reads under -WhatIf too: it changes nothing, so it answers' {
            Write-TwinPlan -Context $script:Ctx
            Install-ReadyWorld -World $script:World
            $WhatIfPreference = $true
            $rows = @(& $script:Entry -Context $script:Ctx -Options $script:Options -Preflight)
            $rows.Count | Should -Be 6
        }
        It 'a twin plan that is missing is customer-config before any Azure call' {
            $rows = @(& $script:Entry -Context $script:Ctx -Options $script:Options -Preflight)
            $rows[-1].id | Should -BeExactly 'customer-config'
            $rows[-1].message | Should -BeExactly 'plan-missing'
            @($script:World.Calls).Count | Should -Be 0
        }
        It 'a twin plan that is not valid is customer-config (plan-invalid)' {
            $folder = Join-Path $script:Ctx.ArtifactsDir 'stage-modules' 'deploy'
            $null = New-Item -ItemType Directory -Force -Path $folder
            [System.IO.File]::WriteAllText((Join-Path $folder 'twin-builder.plan.json'), '{', [System.Text.UTF8Encoding]::new($false))
            [System.IO.File]::WriteAllText((Join-Path $folder 'twin-builder.parameters.json'), '{}', [System.Text.UTF8Encoding]::new($false))
            $rows = @(& $script:Entry -Context $script:Ctx -Options $script:Options -Preflight)
            $rows[-1].id | Should -BeExactly 'customer-config'
            $rows[-1].message | Should -BeExactly 'plan-invalid'
        }
        It 'a stack template that is missing is customer-config (template-missing), and one under a folder named derived is review-required' {
            Write-TwinPlan -Context $script:Ctx
            Install-Template -Missing
            $rows = @(& $script:Entry -Context $script:Ctx -Options $script:Options -Preflight)
            $rows[-1].id | Should -BeExactly 'customer-config'
            $rows[-1].message | Should -BeExactly 'template-missing'
            Install-Template -Derived
            $rows = @(& $script:Entry -Context $script:Ctx -Options $script:Options -Preflight)
            $rows[-1].id | Should -BeExactly 'review-required'
            $rows[-1].message | Should -BeExactly 'derived-template'
            @($script:World.Calls).Count | Should -Be 0
        }
        It 'a CLI that is too old, a failed version call and an answer with no version are customer-config, and nothing after the version is read' {
            Write-TwinPlan -Context $script:Ctx
            Install-ReadyWorld -World $script:World
            Set-FakeCli -World $script:World -Operation version -Step @([pscustomobject]@{ ExitCode = 0; Output = '{ "azure-cli": "2.60.9" }' })
            $rows = @(& $script:Entry -Context $script:Ctx -Options $script:Options -Preflight)
            $rows[-1].id | Should -BeExactly 'customer-config'
            $rows[-1].message | Should -BeExactly 'cli-too-old'
            (Get-ShortCall -World $script:World) -join ',' | Should -BeExactly 'cli version'
            Set-FakeCli -World $script:World -Operation version -Step @([pscustomobject]@{ ExitCode = 1; Output = '' })
            @(& $script:Entry -Context $script:Ctx -Options $script:Options -Preflight)[-1].message | Should -BeExactly 'cli-failed'
        }
        It 'a subscription at 720 stacks is quota, one with a next link is quota (count-incomplete), and an unreadable list is quota (count-unreadable)' {
            Write-TwinPlan -Context $script:Ctx
            Install-ReadyWorld -World $script:World
            $items = [object[]]::new(720)
            for ($index = 0; $index -lt 720; $index++) { $items[$index] = [pscustomobject]@{ name = "stack-$index" } }
            Set-FakeRest -World $script:World -Uri $script:ListUri -Step @([pscustomobject]@{ value = $items })
            $rows = @(& $script:Entry -Context $script:Ctx -Options $script:Options -Preflight)
            $rows[-1].id | Should -BeExactly 'quota'
            $rows[-1].message | Should -BeExactly 'stack-quota'
            Set-FakeRest -World $script:World -Uri $script:ListUri -Step @([pscustomobject]@{ value = @(); nextLink = 'https://management.azure.com/next' })
            @(& $script:Entry -Context $script:Ctx -Options $script:Options -Preflight)[-1].message | Should -BeExactly 'count-incomplete'
            Set-FakeRest -World $script:World -Uri $script:ListUri -Step @(500)
            @(& $script:Entry -Context $script:Ctx -Options $script:Options -Preflight)[-1].message | Should -BeExactly 'count-unreadable'
        }
        It 'a group of another run, a group without the run tag and a group that the plan would create over are twin-group-conflict' {
            Write-TwinPlan -Context $script:Ctx
            Install-ReadyWorld -World $script:World
            Set-FakeRest -World $script:World -Uri $script:GroupUri -Step @([pscustomobject]@{ name = 'rg-forge-dt-16c-run-1'; tags = [pscustomobject]@{ drillId = 'run-2' } })
            Set-FakeRest -World $script:World -Uri (Get-ResourcesUri 'rg-forge-dt-16c-run-1') -Step @([pscustomobject]@{ value = @() })
            $rows = @(& $script:Entry -Context $script:Ctx -Options $script:Options -Preflight)
            $rows[-1].id | Should -BeExactly 'twin-group-conflict'
            $rows[-1].message | Should -BeExactly 'other-run'
            Set-FakeRest -World $script:World -Uri $script:GroupUri -Step @([pscustomobject]@{ name = 'rg-forge-dt-16c-run-1'; tags = [pscustomobject]@{} })
            @(& $script:Entry -Context $script:Ctx -Options $script:Options -Preflight)[-1].message | Should -BeExactly 'no-run-tag'
            Set-FakeRest -World $script:World -Uri $script:GroupUri -Step @([pscustomobject]@{ name = 'rg-forge-dt-16c-run-1'; tags = [pscustomobject]@{ drillId = 'run-1' } })
            $rows = @(& $script:Entry -Context $script:Ctx -Options $script:Options -Preflight)
            $rows[-1].id | Should -BeExactly 'twin-group-conflict'
            $rows[-1].message | Should -BeExactly 'mode-mismatch'
        }
        It 'a plan in mode adopt over a group that is absent is twin-group-conflict (mode-mismatch), and over this run''s group it passes' {
            Write-TwinPlan -Context $script:Ctx -GroupMode adopt -GroupName 'rg-forge-dt-run-1'
            Install-ReadyWorld -World $script:World
            Set-FakeRest -World $script:World -Uri (Get-GroupUri 'rg-forge-dt-run-1') -Step @(404)
            $rows = @(& $script:Entry -Context $script:Ctx -Options $script:Options -Preflight)
            $rows[-1].id | Should -BeExactly 'twin-group-conflict'
            Set-FakeRest -World $script:World -Uri (Get-GroupUri 'rg-forge-dt-run-1') -Step @([pscustomobject]@{ name = 'rg-forge-dt-run-1'; tags = [pscustomobject]@{ drillId = 'run-1' } })
            Set-FakeRest -World $script:World -Uri (Get-ResourcesUri 'rg-forge-dt-run-1') -Step @([pscustomobject]@{ value = @() })
            $rows = @(& $script:Entry -Context $script:Ctx -Options $script:Options -Preflight)
            $rows[-1].id | Should -BeExactly 'group-state'
            $rows[-1].ok | Should -BeTrue
        }
        It 'a group that cannot be read is twin-group-conflict (group-unreadable)' {
            Write-TwinPlan -Context $script:Ctx
            Install-ReadyWorld -World $script:World
            Set-FakeRest -World $script:World -Uri $script:GroupUri -Step @(500)
            $rows = @(& $script:Entry -Context $script:Ctx -Options $script:Options -Preflight)
            $rows[-1].id | Should -BeExactly 'twin-group-conflict'
            $rows[-1].message | Should -BeExactly 'group-unreadable'
        }
        It 'never throws: a deadline is the row timeout, and an unexpected exception is engine-error that names its type and never its message' {
            Write-TwinPlan -Context $script:Ctx
            Install-ReadyWorld -World $script:World
            Set-FakeRest -World $script:World -Uri $script:PermissionUri -Step @('deadline')
            $rows = @(& $script:Entry -Context $script:Ctx -Options $script:Options -Preflight)
            $rows[-1].id | Should -BeExactly 'timeout'
            $rows[-1].ok | Should -BeFalse
            Mock Invoke-TwinStackCli -ModuleName TwinStack -MockWith { throw [System.InvalidOperationException]::new('secret-value-that-must-not-print') }
            $rows = @(& $script:Entry -Context $script:Ctx -Options $script:Options -Preflight)
            $rows[-1].id | Should -BeExactly 'engine-error'
            $rows[-1].message | Should -BeExactly 'InvalidOperationException'
            ($rows | ConvertTo-Json -Compress) | Should -Not -Match 'secret-value-that-must-not-print'
        }
    }

    Context 'the body' {
        It 'under -WhatIf the result is not-applicable (whatif), and nothing is called or written' {
            Write-TwinPlan -Context $script:Ctx
            Install-ReadyWorld -World $script:World
            $WhatIfPreference = $true
            $result = & $script:Entry -Context $script:Ctx -Options $script:Options
            $result.coverage.state | Should -BeExactly 'not-applicable'
            $result.coverage.reason | Should -BeExactly 'whatif'
            (Test-StageModuleResult -Result $result).Valid | Should -BeTrue
            @($script:World.Calls).Count | Should -Be 0
            Get-Summary -Context $script:Ctx | Should -BeNullOrEmpty
        }
        It 'without a twin plan it is unavailable (customer-config), calls nothing, and says plan-missing in its summary' {
            $result = & $script:Entry -Context $script:Ctx -Options $script:Options
            $result.coverage.state | Should -BeExactly 'unavailable'
            $result.coverage.reason | Should -BeExactly 'customer-config'
            $result.module.id | Should -BeExactly 'twin-stack'
            $result.stage | Should -BeExactly 'deploy'
            $result.evidence.artifactPath | Should -BeExactly 'stage-modules/deploy/twin-stack.summary.json'
            $summary = Get-Summary -Context $script:Ctx
            $summary.outcome | Should -BeExactly 'unavailable'
            $summary.reason | Should -BeExactly 'customer-config'
            $summary.detail | Should -BeExactly 'plan-missing'
            $summary.stackName | Should -BeExactly 'stack-forge-twin-run-1'
            @($script:World.Calls).Count | Should -Be 0
            (Test-StageModuleResult -Result $result).Valid | Should -BeTrue
        }
        It 'a deploy that succeeds is complete: the order is permissions, lookup, what-if, create, poll; the ref stays; the summary holds the name, the count and the mode and no id' {
            Write-TwinPlan -Context $script:Ctx
            Install-ReadyWorld -World $script:World
            $result = & $script:Entry -Context $script:Ctx -Options $script:Options
            (Test-StageModuleResult -Result $result).Valid | Should -BeTrue
            $result.coverage.state | Should -BeExactly 'complete'
            $result.coverage.fraction | Should -Be 1
            $result.coverage.scope.unit | Should -BeExactly 'stack'
            $result.coverage.scope.total | Should -Be 1
            $result.coverage.scope.inspected | Should -Be 1
            $result.evidence.artifactPath | Should -BeExactly 'stage-modules/deploy/twin-stack.summary.json'
            (Get-ShortCall -World $script:World) -join ',' | Should -BeExactly 'rest permissions,rest stack,cli whatif,cli create,rest stack'
            @($script:Ctx.Restore.CleanupRefs).Count | Should -Be 1
            @($script:Ctx.Restore.CleanupRefs)[0].kind | Should -BeExactly 'twin-stack'
            @($script:World.CleanupCall).Count | Should -Be 0
            $summary = Get-Summary -Context $script:Ctx
            $summary.outcome | Should -BeExactly 'complete'
            $summary.stackName | Should -BeExactly 'stack-forge-twin-run-1'
            $summary.managedCount | Should -Be 3
            $summary.groupMode | Should -BeExactly 'create'
            $text = [System.IO.File]::ReadAllText((Join-Path $script:Ctx.ArtifactsDir 'stage-modules' 'deploy' 'twin-stack.summary.json'))
            $text | Should -Not -Match '/subscriptions/'
            $text | Should -Not -Match '[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}'
        }
        It 'the create carries the four run tags of the plan and no other tag, the default deny mode none, no bypass flag and the template of the repository' {
            Write-TwinPlan -Context $script:Ctx
            Install-ReadyWorld -World $script:World
            $null = & $script:Entry -Context $script:Ctx -Options $script:Options
            $create = @($script:World.CliCall | Where-Object { $_.Operation -ceq 'create' })
            $create.Count | Should -Be 1
            $argument = @($create[0].Argument)
            $argument | Should -Contain '--deny-settings-mode'
            $argument[$argument.IndexOf('--deny-settings-mode') + 1] | Should -BeExactly 'none'
            $tagStart = $argument.IndexOf('--tags') + 1
            $tags = @($argument[$tagStart..($tagStart + 3)])
            $tags | Should -Be @('drillId=run-1', 'forge-drill-id=run-1', 'forge-expires-utc=2026-11-10T12:00:00Z', 'forge-ttl-minutes=150')
            $argument[$tagStart + 4] | Should -BeExactly '--yes'
            @($argument | Where-Object { $_ -match 'costCenter|bypass|bse' }).Count | Should -Be 0
            $argument[$argument.IndexOf('--template-file') + 1] | Should -BeExactly (Join-Path $TestDrive 'repo' 'src' 'bicep' 'foundation' 'twin-builder' 'main.bicep')
            $argument[$argument.IndexOf('--location') + 1] | Should -BeExactly 'westus'
        }
        It 'the option denyDelete reaches the create when the approval says so and the caller holds the deny-setting action' {
            Write-TwinPlan -Context $script:Ctx
            Install-ReadyWorld -World $script:World
            $null = & $script:Entry -Context $script:Ctx -Options (New-TestApproval -DenyMode denyDelete)
            $create = @($script:World.CliCall | Where-Object { $_.Operation -ceq 'create' })
            $create.Count | Should -Be 1
            @($create[0].Argument)[@($create[0].Argument).IndexOf('--deny-settings-mode') + 1] | Should -BeExactly 'denyDelete'
        }
        It 'denyWriteAndDelete with excluded principals and actions reaches the create, each list in the order that the options give it' {
            Write-TwinPlan -Context $script:Ctx
            Install-ReadyWorld -World $script:World
            $principal = @([guid]::NewGuid().ToString(), [guid]::NewGuid().ToString())
            $action = @('Microsoft.Resources/subscriptions/resourceGroups/read', 'Microsoft.Authorization/locks/read')
            $options = New-TestApproval -DenyMode denyWriteAndDelete -Principal $principal
            $options['excludedActions'] = $action
            $null = & $script:Entry -Context $script:Ctx -Options $options
            $create = @($script:World.CliCall | Where-Object { $_.Operation -ceq 'create' })
            $create.Count | Should -Be 1
            $argument = @($create[0].Argument)
            $argument[$argument.IndexOf('--deny-settings-mode') + 1] | Should -BeExactly 'denyWriteAndDelete'
            $start = $argument.IndexOf('--deny-settings-excluded-principals') + 1
            @($argument[$start..($start + 1)]) | Should -Be $principal
            $argument[$start + 2] | Should -BeExactly '--deny-settings-excluded-actions'
            @($argument[($start + 3)..($start + 4)]) | Should -Be $action
        }
        It 'denyWriteAndDelete without an excluded principal is customer-config (deny-needs-principals) before any call' {
            Write-TwinPlan -Context $script:Ctx
            Install-ReadyWorld -World $script:World
            $options = New-TestApproval -DenyMode denyWriteAndDelete
            $result = & $script:Entry -Context $script:Ctx -Options $options
            $result.coverage.state | Should -BeExactly 'unavailable'
            $result.coverage.reason | Should -BeExactly 'customer-config'
            (Get-Summary -Context $script:Ctx).detail | Should -BeExactly 'deny-needs-principals'
            @($script:World.Calls).Count | Should -Be 0
        }
        It 'a permissions read that fails is unavailable (role) with the detail probe-unavailable, and nothing else is called' {
            Write-TwinPlan -Context $script:Ctx
            Install-ReadyWorld -World $script:World
            Set-FakeRest -World $script:World -Uri $script:PermissionUri -Step @(403)
            $result = & $script:Entry -Context $script:Ctx -Options $script:Options
            $result.coverage.reason | Should -BeExactly 'role'
            (Get-Summary -Context $script:Ctx).detail | Should -BeExactly 'probe-unavailable'
            @($script:World.CliCall).Count | Should -Be 0
        }
        It 'an approval record that is absent is unavailable (role) before the permissions are read' {
            Write-TwinPlan -Context $script:Ctx
            Install-ReadyWorld -World $script:World
            $result = & $script:Entry -Context $script:Ctx -Options @{}
            $result.coverage.reason | Should -BeExactly 'role'
            (Get-Summary -Context $script:Ctx).detail | Should -BeExactly 'stack-permission-not-approved'
            @($script:World.CliCall).Count | Should -Be 0
        }
        It 'a stack that exists is unavailable (twin-group-conflict): no what-if, no create, no ref' {
            Write-TwinPlan -Context $script:Ctx
            Install-ReadyWorld -World $script:World
            Set-FakeRest -World $script:World -Uri $script:StackUri -Step @((Read-StackFixture 'succeeded.json'))
            $result = & $script:Entry -Context $script:Ctx -Options $script:Options
            $result.coverage.state | Should -BeExactly 'unavailable'
            $result.coverage.reason | Should -BeExactly 'twin-group-conflict'
            (Get-Summary -Context $script:Ctx).detail | Should -BeExactly 'stack-exists'
            @($script:World.CliCall).Count | Should -Be 0
            @($script:Ctx.Restore.CleanupRefs).Count | Should -Be 0
        }
        It 'a deploy that ends failed is unavailable (deploy-failed) after the executor ran, and the ref that it removed leaves the context' {
            Write-TwinPlan -Context $script:Ctx
            Install-ReadyWorld -World $script:World
            Set-FakeRest -World $script:World -Uri $script:StackUri -Step @(404, (Read-StackFixture 'failed.json'), 404)
            $result = & $script:Entry -Context $script:Ctx -Options $script:Options
            $result.coverage.state | Should -BeExactly 'unavailable'
            $result.coverage.reason | Should -BeExactly 'deploy-failed'
            (Get-Summary -Context $script:Ctx).detail | Should -BeExactly 'failed'
            @($script:World.CleanupCall).Count | Should -Be 1
            @($script:Ctx.Restore.CleanupRefs).Count | Should -Be 0
            (Test-StageModuleResult -Result $result).Valid | Should -BeTrue
        }
        It 'a cleanup that leaves something is unavailable (cleanup-failed)' {
            Write-TwinPlan -Context $script:Ctx
            Install-ReadyWorld -World $script:World
            Set-FakeRest -World $script:World -Uri $script:StackUri -Step @(404, (Read-StackFixture 'failed.json'))
            $stackId = "/subscriptions/$($script:Sub)/providers/Microsoft.Resources/deploymentStacks/stack-forge-twin-run-1"
            $script:World.Cleanup = [pscustomobject]@{ removed = @(); failed = @([pscustomobject]@{ kind = 'twin-stack'; resourceId = $stackId; reason = 'handler-error' }); skipped = @(); wouldRemove = @() }
            $result = & $script:Entry -Context $script:Ctx -Options $script:Options
            $result.coverage.reason | Should -BeExactly 'cleanup-failed'
            @($script:Ctx.Restore.CleanupRefs).Count | Should -Be 1
        }
        It 'a group name that is not the derived one is customer-config (group-name), and nothing is called' {
            Write-TwinPlan -Context $script:Ctx -GroupName 'rg-forge-dt-16c-other'
            Install-ReadyWorld -World $script:World
            $result = & $script:Entry -Context $script:Ctx -Options $script:Options
            $result.coverage.reason | Should -BeExactly 'customer-config'
            (Get-Summary -Context $script:Ctx).detail | Should -BeExactly 'group-name'
            @($script:World.Calls).Count | Should -Be 0
        }
        It 'a template under a folder named derived is unavailable (review-required) before any call' {
            Write-TwinPlan -Context $script:Ctx
            Install-ReadyWorld -World $script:World
            Install-Template -Derived
            $result = & $script:Entry -Context $script:Ctx -Options $script:Options
            $result.coverage.reason | Should -BeExactly 'review-required'
            @($script:World.Calls).Count | Should -Be 0
        }
        It 'a passed deadline raises ScanDeadlineExceeded, which the orchestrator turns into timeout' {
            Write-TwinPlan -Context $script:Ctx
            Install-ReadyWorld -World $script:World
            Set-FakeRest -World $script:World -Uri $script:PermissionUri -Step @('deadline')
            { & $script:Entry -Context $script:Ctx -Options $script:Options } | Should -Throw -ExceptionType ([ScanDeadlineExceeded])
        }
        It 'an exception that is not a typed one passes on instead of being turned into a result' {
            Write-TwinPlan -Context $script:Ctx
            Install-ReadyWorld -World $script:World
            Mock Invoke-TwinStackCli -ModuleName TwinStack -MockWith {
                param($Operation)
                if ($Operation -ceq 'create') { throw [System.InvalidOperationException]::new('boom') }
                [pscustomobject]@{ ExitCode = 0; Output = '' }
            }
            { & $script:Entry -Context $script:Ctx -Options $script:Options } | Should -Throw -ExceptionType ([System.InvalidOperationException])
        }
    }
}

Describe 'the descriptor twin-stack.json' {
    BeforeAll {
        $script:Module = Get-Module TwinStack
        $script:DescriptorPath = Join-Path $script:RepoRoot 'src' 'manifests' 'catalog' 'stage-modules' 'deploy' 'twin-stack.json'
        $script:DescriptorText = [System.IO.File]::ReadAllText($script:DescriptorPath)
        $script:Descriptor = ConvertFrom-Json -InputObject $script:DescriptorText
        $script:SchemaPath = Join-Path $script:RepoRoot 'src' 'manifests' 'schema' 'stage-module-descriptor.schema.json'
        function Test-OptionValue {
            param([Parameter(Mandatory)][string]$Name, [AllowNull()][object]$Value)
            $schema = ConvertTo-Json -InputObject $script:Descriptor.options.schema.properties.$Name -Depth 20 -Compress
            $json = ConvertTo-Json -InputObject $Value -Depth 20 -Compress
            [bool](Test-Json -Json $json -Schema $schema -ErrorAction SilentlyContinue)
        }
        function New-ApprovalRecord {
            [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'A helper of a test.')]
            param()
            @{ principalId = [guid]::NewGuid().ToString(); scope = $script:Sub; roles = @('Contributor'); denyMode = 'none'; excludedPrincipals = @() }
        }
    }
    It 'is valid under the descriptor schema, is named by its id, and its script is next to the other entrypoints of the stage' {
        (Test-Json -Json $script:DescriptorText -SchemaFile $script:SchemaPath -ErrorAction SilentlyContinue) | Should -BeTrue
        $script:Descriptor.id | Should -BeExactly 'twin-stack'
        [System.IO.Path]::GetFileNameWithoutExtension($script:DescriptorPath) | Should -BeExactly 'twin-stack'
        $script:Descriptor.implementation.script | Should -BeExactly 'twin-stack.ps1'
        Test-Path -LiteralPath (Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'stage-modules' 'deploy' $script:Descriptor.implementation.script) | Should -BeTrue
    }
    It 'carries the members that the descriptor schema names' {
        $d = $script:Descriptor
        $d.stage | Should -BeExactly 'deploy'
        $d.class | Should -BeExactly 'twin-builder'
        $d.tier | Should -BeExactly 'P2'
        $d.native | Should -BeTrue
        $d.group | Should -BeExactly 'twin-fidelity'
        $d.maturity | Should -BeExactly 'ga'
        $d.status | Should -BeExactly 'in-development'
        @($d.appliesTo) | Should -Be @('environment')
        $d.verdictSource | Should -BeExactly 'control-plane'
        $d.weight | Should -Be 1
        @($d.egress).Count | Should -Be 0
        @($d.retires).Count | Should -Be 0
        @($d.docs) | Should -Be @('S01', 'S04', 'S06')
        $d.billing.model | Should -BeExactly 'episodic'
        $d.billing.unit | Should -BeExactly 'run'
        @($d.prerequisites | ForEach-Object { $_.id }) | Should -Be @('quota', 'twin-group-conflict')
    }
    It 'lists the reasons that the module returns beyond its prerequisite ids and the canonical ones, and each is a token' {
        $reasons = @($script:Descriptor.reasons)
        $reasons | Should -Be @('deploy-failed', 'cleanup-failed', 'review-required', 'whatif')
        $canonical = @((ConvertFrom-Json -InputObject ([System.IO.File]::ReadAllText((Join-Path $script:RepoRoot 'src' 'manifests' 'catalog' 'stage-modules' 'canonical-registry.json')))).unavailableReasons)
        foreach ($reason in $reasons) {
            $reason | Should -Match '^[a-z0-9][a-z0-9-]{0,63}$'
            $canonical | Should -Not -Contain $reason
            @($script:Descriptor.prerequisites | ForEach-Object { $_.id }) | Should -Not -Contain $reason
        }
    }
    It 'every reason that the entrypoint returns is canonical, a prerequisite or listed' {
        $known = @((ConvertFrom-Json -InputObject ([System.IO.File]::ReadAllText((Join-Path $script:RepoRoot 'src' 'manifests' 'catalog' 'stage-modules' 'canonical-registry.json')))).unavailableReasons) + @($script:Descriptor.reasons) + @($script:Descriptor.prerequisites | ForEach-Object { $_.id })
        foreach ($reason in @('role', 'customer-config', 'quota', 'timeout', 'engine-error', 'twin-group-conflict', 'deploy-failed', 'cleanup-failed', 'review-required')) { $known | Should -Contain $reason }
    }
    It 'the options are closed, hold no $id, and give timeoutMinutes 60 in the defaults and the schema' {
        $schema = $script:Descriptor.options.schema
        $schema.type | Should -BeExactly 'object'
        $schema.additionalProperties | Should -BeFalse
        $schema.PSObject.Properties.Name | Should -Not -Contain '$id'
        @($schema.properties.PSObject.Properties.Name | Sort-Object) | Should -Be @('denyMode', 'excludedActions', 'excludedPrincipals', 'stackApproval', 'timeoutMinutes', 'ttlMinutes')
        $script:Descriptor.options.defaults.timeoutMinutes | Should -Be 60
        $script:Descriptor.options.defaults.denyMode | Should -BeExactly 'none'
        $script:Descriptor.options.defaults.PSObject.Properties.Name | Should -Not -Contain 'stackApproval'
        $script:DescriptorText | Should -Not -Match 'actionOnUnmanage'
    }
    It 'the limits of the options are those of the module: five principals, 200 actions, the three deny modes' {
        $schema = $script:Descriptor.options.schema
        $schema.properties.excludedPrincipals.maxItems | Should -Be (& $script:Module { $script:MaxExcludedPrincipals })
        $schema.properties.excludedActions.maxItems | Should -Be (& $script:Module { $script:MaxExcludedActions })
        @($schema.properties.denyMode.enum) | Should -Be @('none', 'denyDelete', 'denyWriteAndDelete')
        @(& $script:Module { $script:DenyModes } | Sort-Object) | Should -Be @($schema.properties.denyMode.enum | Sort-Object)
        $schema.properties.stackApproval.properties.excludedPrincipals.maxItems | Should -Be 5
        $schema.properties.stackApproval.properties.excludedActions.maxItems | Should -Be 200
    }
    It 'the record that the approval gate reads is the record that the option describes: the same members, no more and no fewer' {
        $source = [System.IO.File]::ReadAllText((Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'lib' 'TwinStack.psm1'))
        $read = @([regex]::Matches($source, "Get-TwinMember -InputObject \`$approval -Name '([A-Za-z]+)'") | ForEach-Object { $_.Groups[1].Value } | Sort-Object -Unique)
        $read.Count | Should -BeGreaterOrEqual 6
        $declared = @($script:Descriptor.options.schema.properties.stackApproval.properties.PSObject.Properties.Name | Sort-Object)
        $declared | Should -Be $read
    }
    It 'accepts the approval record that the gate reads and refuses the incomplete ones' {
        Test-OptionValue -Name 'stackApproval' -Value (New-ApprovalRecord) | Should -BeTrue
        $withActions = New-ApprovalRecord
        $withActions.Remove('roles')
        $withActions['actions'] = @('Microsoft.Resources/deploymentStacks/write', 'Microsoft.Resources/deploymentStacks/delete')
        Test-OptionValue -Name 'stackApproval' -Value $withActions | Should -BeTrue
        foreach ($missing in @('principalId', 'scope', 'denyMode', 'excludedPrincipals')) {
            $record = New-ApprovalRecord
            $record.Remove($missing)
            Test-OptionValue -Name 'stackApproval' -Value $record | Should -BeFalse -Because "no $missing"
        }
        $noRoles = New-ApprovalRecord
        $noRoles.Remove('roles')
        Test-OptionValue -Name 'stackApproval' -Value $noRoles | Should -BeFalse -Because 'neither roles nor actions'
        $upper = New-ApprovalRecord
        $upper['scope'] = $script:Sub.ToUpperInvariant()
        Test-OptionValue -Name 'stackApproval' -Value $upper | Should -BeFalse -Because 'the scope is the lower-case subscription id'
        $extra = New-ApprovalRecord
        $extra['note'] = 'x'
        Test-OptionValue -Name 'stackApproval' -Value $extra | Should -BeFalse -Because 'the record is closed'
        $many = New-ApprovalRecord
        $many['excludedPrincipals'] = @(1..6 | ForEach-Object { [guid]::NewGuid().ToString() })
        Test-OptionValue -Name 'stackApproval' -Value $many | Should -BeFalse
        $badMode = New-ApprovalRecord
        $badMode['denyMode'] = 'denyAll'
        Test-OptionValue -Name 'stackApproval' -Value $badMode | Should -BeFalse
    }
    It 'the bounds of the other options: <Name> accepts <Good> and refuses <Bad>' -ForEach @(
        @{ Name = 'denyMode'; Good = 'denyDelete'; Bad = 'None' }
        @{ Name = 'denyMode'; Good = 'denyWriteAndDelete'; Bad = 'denyAll' }
        @{ Name = 'timeoutMinutes'; Good = 1440; Bad = 1441 }
        @{ Name = 'timeoutMinutes'; Good = 1; Bad = 0 }
        @{ Name = 'timeoutMinutes'; Good = 60; Bad = 1.5 }
        @{ Name = 'ttlMinutes'; Good = 20160; Bad = 20161 }
        @{ Name = 'ttlMinutes'; Good = 1; Bad = 0 }
    ) {
        Test-OptionValue -Name $Name -Value $Good | Should -BeTrue
        Test-OptionValue -Name $Name -Value $Bad | Should -BeFalse
    }
    It 'the list options take at most five principals that are GUIDs and at most 200 actions, without duplicates' {
        $guid = { [guid]::NewGuid().ToString() }
        Test-OptionValue -Name 'excludedPrincipals' -Value @(1..5 | ForEach-Object { & $guid }) | Should -BeTrue
        Test-OptionValue -Name 'excludedPrincipals' -Value @(1..6 | ForEach-Object { & $guid }) | Should -BeFalse
        Test-OptionValue -Name 'excludedPrincipals' -Value @('not-a-guid') | Should -BeFalse
        $same = & $guid
        Test-OptionValue -Name 'excludedPrincipals' -Value @($same, $same) | Should -BeFalse
        Test-OptionValue -Name 'excludedActions' -Value @(1..200 | ForEach-Object { "Microsoft.Resources/x$_/read" }) | Should -BeTrue
        Test-OptionValue -Name 'excludedActions' -Value @(1..201 | ForEach-Object { "Microsoft.Resources/x$_/read" }) | Should -BeFalse
        Test-OptionValue -Name 'excludedActions' -Value @('has space') | Should -BeFalse
    }
    It 'names one identity role, Contributor at the subscription, whose reason gives the custom-role alternative, and never names the Stack Owner role' {
        @($script:Descriptor.identityRoles).Count | Should -Be 1
        $role = $script:Descriptor.identityRoles[0]
        $role.kind | Should -BeExactly 'builtin'
        $role.name | Should -BeExactly 'Contributor'
        $role.scope | Should -BeExactly 'subscription'
        $role.reason | Should -Match 'custom role'
        $role.reason | Should -Match 'stack write and delete actions'
        $script:DescriptorText | Should -Not -Match '(?i)stack\s*owner'
        $script:DescriptorText | Should -Not -Match '(?i)stack\s*contributor'
    }
    It 'is off by default for the five CELL types, in advisory mode and not required' {
        $byCellType = $script:Descriptor.defaults.byCellType
        @($byCellType.PSObject.Properties.Name | Sort-Object) | Should -Be @('analytics', 'forensic', 'recovery-twin-ephemeral', 'recovery-twin-persistent', 'validation-twin')
        foreach ($name in $byCellType.PSObject.Properties.Name) {
            $byCellType.$name.enabled | Should -BeFalse
            $byCellType.$name.mode | Should -BeExactly 'advisory'
            $byCellType.$name.required | Should -BeFalse
        }
    }
    It 'names no decision, amendment or slice id in any of its texts: the descriptor is catalog data that a page can show' {
        $script:DescriptorText | Should -Not -Match '\b(?:A|D|OQ|C|CGI|DC)-\d+\b'
        $script:DescriptorText | Should -Not -Match '(?i)\bslice\s+\d'
    }
}

Describe 'the scans of the files of the group, each proved on planted text' {
    BeforeAll { $script:Source = Get-ProductSource }
    It 'finds a planted az call outside the wrapper, an az literal in an argument list and a call through & az' {
        $planted = @'
function Invoke-TwinStackCli { param($A) & az stack sub delete @A }
function Remove-Thing { & az group delete --name x }
function Test-Thing { $x = 'az'; Start-Process az }
'@
        $tree = ConvertTo-ScanTree -Text $planted
        $calls = @(Find-CommandCall -Tree $tree -NamePattern '^(?i:az)$')
        ($calls | Where-Object { $_.Function -cne 'Invoke-TwinStackCli' }).Count | Should -Be 1
        @(Find-StringLiteral -Tree $tree -Pattern '^(?i:az)$' | Where-Object { $_.Function -cne 'Invoke-TwinStackCli' }).Count | Should -Be 3
        @(Find-CommandCall -Tree $tree -NamePattern '^(?i:Start-Process)$').Count | Should -Be 1
    }
    It 'az is started only inside Invoke-TwinStackCli, and no file of the group starts a process, an expression or a web request' {
        $script:Source.Keys.Count | Should -BeGreaterOrEqual 1
        foreach ($file in $script:Source.Keys) {
            $tree = ConvertTo-ScanTree -Text $script:Source[$file]
            @(Find-CommandCall -Tree $tree -NamePattern '^(?i:az|az\.cmd)$' | Where-Object { $_.Function -cne 'Invoke-TwinStackCli' }).Count | Should -Be 0 -Because "$file calls az"
            @(Find-StringLiteral -Tree $tree -Pattern '^(?i:az)$' | Where-Object { $_.Function -cne 'Invoke-TwinStackCli' }).Count | Should -Be 0 -Because "$file names az"
            @(Find-CommandCall -Tree $tree -NamePattern '^(?i:Invoke-Expression|Invoke-RestMethod|Invoke-WebRequest|Invoke-Command|iex|curl|wget|Start-Process)$').Count | Should -Be 0 -Because "$file starts something else" | Out-Null
        }
    }
    It 'finds a planted DELETE call site, a planted Remove-Az and a planted group delete' {
        $planted = @'
function Invoke-TwinStackCli { param($A) & az stack sub delete @A }
function Remove-Thing { Remove-AzResourceGroup -Name 'rg-x' -Force }
function Test-Thing { $verb = 'DELETE'; Invoke-ScanAzRest -Context $c -Uri $u -Method DELETE }
function Other { Invoke-ScanAzRest -Context $c -Uri $u -Method 'delete' }
'@
        $tree = ConvertTo-ScanTree -Text $planted
        @(Find-CommandCall -Tree $tree -NamePattern '^(?i:Remove-Az\w*)$').Count | Should -Be 1
        @(Find-StringLiteral -Tree $tree -Pattern '^(?i:delete)$' | Where-Object { $_.Function -cnotin @('Invoke-TwinStackCli') }).Count | Should -Be 3
        @(Find-CommandCall -Tree $tree -NamePattern '^Invoke-ScanAzRest$' | Where-Object { @($_.Ast.CommandElements | Where-Object { $_ -is [System.Management.Automation.Language.CommandParameterAst] -and $_.ParameterName -match '^M' }).Count -gt 0 }).Count | Should -Be 2
    }
    It 'no file of the group removes anything by a cmdlet, sends a REST call that is not a read, or holds a delete word outside the stack delete' {
        foreach ($file in $script:Source.Keys) {
            $tree = ConvertTo-ScanTree -Text $script:Source[$file]
            @(Find-CommandCall -Tree $tree -NamePattern '^(?i:Remove-Az\w*|Remove-AzResourceGroup|az)$' | Where-Object { $_.Function -cne 'Invoke-TwinStackCli' }).Count | Should -Be 0 -Because $file
            foreach ($call in @(Find-CommandCall -Tree $tree -NamePattern '^Invoke-ScanAzRest$')) {
                @($call.Ast.CommandElements | Where-Object { $_ -is [System.Management.Automation.Language.CommandParameterAst] -and $_.ParameterName -match '^M' }).Count | Should -Be 0 -Because "$file line $($call.Line) sends a verb"
            }
            $allowed = @('Remove-TwinStack', 'Invoke-TwinStackCli', '(script)', 'Assert-TwinCliArgument')
            $deleteHits = @(Find-StringLiteral -Tree $tree -Pattern '^(?i:delete)$' | Where-Object { $_.Function -cnotin $allowed })
            $deleteHits.Count | Should -Be 0 -Because "$file names delete in $((@($deleteHits | ForEach-Object { $_.Function }) -join ', '))"
            @(Find-StringLiteral -Tree $tree -Pattern '(?i)group\s+delete|resource\s+delete|account\s+set|\brest\b.*\bdelete\b').Count | Should -Be 0 -Because $file
        }
    }
    It 'finds a planted forge-role and forge-lab literal, in a string, an expandable string and a hashtable key' {
        $planted = @'
function A { $t = @{ 'forge-role' = 'x' } }
function B { "forge-lab-$x" }
function C { 'drillId' }
'@
        $tree = ConvertTo-ScanTree -Text $planted
        @(Find-StringLiteral -Tree $tree -Pattern 'forge-(role|lab)').Count | Should -Be 2
    }
    It 'no file of the group holds a forge-role or a forge-lab literal: the registry tags come only from Get-ForgeRunTag' {
        foreach ($file in $script:Source.Keys) {
            @(Find-StringLiteral -Tree (ConvertTo-ScanTree -Text $script:Source[$file]) -Pattern 'forge-(role|lab)').Count | Should -Be 0 -Because $file
        }
    }
    It 'the bypass flag stands in two places only, the module (its refusal table and its append under the operator switch) and the teardown script, and a planted third copy is found' {
        $plantedSource = [ordered]@{ 'TwinStack.psm1' = '$script:BypassFlag = ''--bypass-stack-out-of-sync-error'''; 'Invoke-TwinStackTeardown.ps1' = 'function F { ''run with --bypass-stack-out-of-sync-error'' }'; 'twin-stack.ps1 (deploy)' = '$x = ''--bse'''; 'New.ps1' = 'function G { @(''--bypass-stack-out-of-sync-error'') }' }
        $hits = Find-BypassSite -Source $plantedSource
        @($hits | Where-Object { -not (($_.File -ceq 'TwinStack.psm1' -and $_.Function -ceq '(script)') -or $_.File -ceq 'Invoke-TwinStackTeardown.ps1') }).Count | Should -Be 2
        $real = Find-BypassSite -Source $script:Source
        $real.Count | Should -BeGreaterOrEqual 1
        foreach ($hit in $real) { (($hit.File -ceq 'TwinStack.psm1' -and $hit.Function -ceq '(script)') -or $hit.File -ceq 'Invoke-TwinStackTeardown.ps1') | Should -BeTrue -Because "$($hit.File) $($hit.Function)" }
        @($real | Where-Object { $_.File -ceq 'TwinStack.psm1' }).Count | Should -Be 2 -Because 'the flag and its alias, both in the refusal table at script scope'
    }
}
