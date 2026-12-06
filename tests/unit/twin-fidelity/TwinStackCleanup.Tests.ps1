#Requires -Version 7.4
#Requires -Modules Pester

# the cleanup handler of the kind twin-stack (src/scripts/dr-pipeline/stage-modules/restore/cleanup/twin-stack.ps1), run through the REAL cleanup executor
# (Invoke-RestoreCleanup) and beside the real role-assignment handler. Invoke-ScanAzRest and Invoke-TwinStackCli are mocked inside TwinStack.psm1, so no process starts.
# What it guards: the file holds only function definitions and each function imports its library inside its own body (the executor dot-sources it from disk, from any working
# directory); a ref at subscription scope (a stack id) is accepted and removes the stack through the wrapper exactly once; the derived proof of the drill-lifecycle group sweeper's ref for the create twin
# pair only; every must-fail case leaves the stack CLI uncalled and nothing deleted; -WhatIf deletes nothing; a missing stack is skipped; an out-of-sync error is failed with
# the managed list and never retried with the bypass; an empty SourceCellRg proves nothing, and the real executor refuses such a context.

BeforeDiscovery {
    $script:MustFail = @(
        @{ Case = 'a foreign stack with the right prefix and this run drillId but another name'; Ref = 'created'; Stack = 'foreignPrefixSameTag'; Detail = 'name-mismatch' }
        @{ Case = 'the recorded name with another run tag'; Ref = 'created'; Stack = 'otherRunTag'; Detail = 'run-tag-mismatch' }
        @{ Case = 'the recorded name with no tag'; Ref = 'created'; Stack = 'noTag'; Detail = 'no-run-tag' }
        @{ Case = 'a stack that manages a protected group'; Ref = 'created'; Stack = 'managesProtectedGroup'; Detail = 'protected-group' }
        @{ Case = 'a stack that manages the source group'; Ref = 'created'; Stack = 'managesSourceGroup'; Detail = 'source-group' }
        @{ Case = 'a stack that manages an extra group'; Ref = 'created'; Stack = 'extraGroup'; Detail = 'extra-group' }
        @{ Case = 'a stack that manages a resource at subscription scope'; Ref = 'created'; Stack = 'subscriptionResource'; Detail = 'outside-group' }
        @{ Case = 'an adopt stack that manages its own group'; Ref = 'adopted'; Stack = 'adoptManagesOwnGroup'; Detail = 'adopt-manages-group' }
        @{ Case = 'a stack with no managed list'; Ref = 'created'; Stack = 'noManagedList'; Detail = 'no-managed-list' }
        @{ Case = 'an unreadable stack'; Ref = 'created'; Stack = 'unreadable'; Detail = 'stack-unreadable' }
        @{ Case = 'a ref without proof properties'; Ref = 'noProof'; Stack = 'none'; Detail = 'incomplete-proof' }
        @{ Case = 'a ref with the group id alone'; Ref = 'groupIdAlone'; Stack = 'none'; Detail = 'incomplete-proof' }
        @{ Case = 'a ref with the group mode alone'; Ref = 'groupModeAlone'; Stack = 'none'; Detail = 'incomplete-proof' }
        @{ Case = 'a ref with a stack name and a group id and no mode'; Ref = 'nameAndGroup'; Stack = 'none'; Detail = 'incomplete-proof' }
        @{ Case = 'a recorded stack name that is not the last segment of the stack id'; Ref = 'nameDiffers'; Stack = 'none'; Detail = 'name-mismatch' }
        @{ Case = 'a sweeper ref whose name is the source pair'; Ref = 'sweeperSource'; Stack = 'none'; Detail = 'not-derivable' }
        @{ Case = 'a sweeper ref whose name is another run'; Ref = 'sweeperOtherRun'; Stack = 'none'; Detail = 'not-derivable' }
        @{ Case = 'a sweeper ref and a stack that manages no group under the create name (an adopt stack)'; Ref = 'sweeper'; Stack = 'adoptGroup'; Detail = 'group-not-managed' }
        @{ Case = 'a sweeper ref and a managed group other than the derived one'; Ref = 'sweeper'; Stack = 'otherGroup'; Detail = 'group-mismatch' }
        @{ Case = 'a sweeper ref and an extra managed group'; Ref = 'sweeper'; Stack = 'extraGroup'; Detail = 'extra-group' }
        @{ Case = 'a sweeper ref and a managed resource at subscription scope'; Ref = 'sweeper'; Stack = 'subscriptionResource'; Detail = 'outside-group' }
    )
    $script:Derivation = @(
        @{ Case = 'the recorded proof is used unchanged'; Ref = 'created'; Reason = ''; Mode = 'create'; Group = 'rg-forge-dt-16c-run-1' }
        @{ Case = 'the adopted proof is used unchanged'; Ref = 'adopted'; Reason = ''; Mode = 'adopt'; Group = 'rg-forge-dt-run-1' }
        @{ Case = 'the sweeper ref derives the create twin pair'; Ref = 'sweeper'; Reason = ''; Mode = 'create'; Group = 'rg-forge-dt-16c-run-1' }
        @{ Case = 'no proof property'; Ref = 'noProof'; Reason = 'incomplete-proof'; Mode = ''; Group = '' }
        @{ Case = 'the group id alone'; Ref = 'groupIdAlone'; Reason = 'incomplete-proof'; Mode = ''; Group = '' }
        @{ Case = 'the group mode alone'; Ref = 'groupModeAlone'; Reason = 'incomplete-proof'; Mode = ''; Group = '' }
        @{ Case = 'the source pair'; Ref = 'sweeperSource'; Reason = 'not-derivable'; Mode = ''; Group = '' }
        @{ Case = 'another run name'; Ref = 'sweeperOtherRun'; Reason = 'not-derivable'; Mode = ''; Group = '' }
        @{ Case = 'a stack name that is not the last segment of the id'; Ref = 'nameDiffers'; Reason = 'name-mismatch'; Mode = ''; Group = '' }
        @{ Case = 'a group in another subscription'; Ref = 'otherSubscription'; Reason = 'group-mismatch'; Mode = ''; Group = '' }
        @{ Case = 'an id that is not a stack id'; Ref = 'notAStackId'; Reason = 'invalid-ref'; Mode = ''; Group = '' }
        @{ Case = 'a run id that is not a run id'; Ref = 'badRunId'; Reason = 'invalid-ref'; Mode = ''; Group = '' }
    )
}

BeforeAll {
    $script:RepoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..' '..' '..')).Path
    $script:ModulesBefore = @(Get-Module -All | ForEach-Object { $_.Name })
    . (Join-Path $script:RepoRoot 'tests' 'twin-fidelity' '_common.ps1')
    $script:Lib = Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'lib'
    $script:FixtureRoot = Join-Path $script:RepoRoot 'tests' 'twin-fidelity' 'fixtures' 'stack'
    $script:HandlerPath = Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'stage-modules' 'restore' 'cleanup' 'twin-stack.ps1'
    Import-Module (Join-Path $script:Lib 'ScanEngine.Common.psm1')
    Import-Module (Join-Path $script:Lib 'ForgeRunTag.psm1')
    Import-Module (Join-Path $script:Lib 'RestoreProvider.psm1')
    Import-Module (Join-Path $script:Lib 'StageOrchestrator.psm1')
    Import-Module (Join-Path $script:Lib 'TwinStack.psm1')
    $script:Sub = [guid]::NewGuid().ToString()
    $script:OtherSub = [guid]::NewGuid().ToString()

    function Read-StackFixture {
        param([Parameter(Mandatory)][string]$Path)
        ConvertFrom-Json -InputObject ([System.IO.File]::ReadAllText((Join-Path $script:FixtureRoot $Path)).Replace('<subscription-id>', $script:Sub))
    }
    function Copy-Fixture { param($Value) ConvertFrom-Json -InputObject (ConvertTo-Json -InputObject $Value -Depth 20) }

    # The refs of the fixture and the variants that the must-fail cases need.
    function Get-TestRef {
        param([Parameter(Mandatory)][string]$Name)
        $refs = (Read-StackFixture 'cleanup/refs.json').refs
        $stackId = $refs.created.resourceId
        switch ($Name) {
            'created' { return $refs.created }
            'adopted' { return $refs.adopted }
            'noProof' { return $refs.noProof }
            'sweeper' { return $refs.sweeper }
            'groupIdAlone' { $ref = Copy-Fixture $refs.created; $ref.PSObject.Properties.Remove('groupMode'); return $ref }
            'groupModeAlone' { $ref = Copy-Fixture $refs.created; $ref.PSObject.Properties.Remove('groupId'); return $ref }
            'nameAndGroup' { $ref = Copy-Fixture $refs.created; $ref.PSObject.Properties.Remove('groupMode'); return $ref }
            'nameDiffers' { $ref = Copy-Fixture $refs.created; $ref.stackName = 'stack-forge-twin-run-x'; return $ref }
            'sweeperSource' { $ref = Copy-Fixture $refs.sweeper; $ref.stackName = 'stack-forge-twin-src-run-1'; $ref.resourceId = $stackId.Replace('stack-forge-twin-run-1', 'stack-forge-twin-src-run-1'); return $ref }
            'sweeperOtherRun' { $ref = Copy-Fixture $refs.sweeper; $ref.stackName = 'stack-forge-twin-run-2'; $ref.resourceId = $stackId.Replace('stack-forge-twin-run-1', 'stack-forge-twin-run-2'); return $ref }
            'otherSubscription' { $ref = Copy-Fixture $refs.created; $ref.groupId = $ref.groupId.Replace($script:Sub, $script:OtherSub); return $ref }
            'notAStackId' { $ref = Copy-Fixture $refs.created; $ref.resourceId = "/subscriptions/$($script:Sub)/resourceGroups/rg-forge-dt-16c-run-1"; return $ref }
            'badRunId' { $ref = Copy-Fixture $refs.created; $ref.createdByRunId = 'Run-1'; return $ref }
        }
        throw "no ref $Name"
    }
    function Get-TestStack {
        param([Parameter(Mandatory)][string]$Name)
        $stacks = (Read-StackFixture 'cleanup/stacks.json').stacks
        if ($Name -ceq 'otherGroup') {
            $row = Copy-Fixture $stacks.createGroup
            $row.properties.resources = @([pscustomobject]@{ id = "/subscriptions/$($script:Sub)/resourceGroups/rg-forge-dt-16c-other-1"; type = 'Microsoft.Resources/resourceGroups'; status = 'managed' })
            return $row
        }
        $stacks.$Name
    }

    function New-TestContext {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'A helper of a test.')]
        param([string]$SourceCellRg = 'rg-source-1')
        $group = Get-TwinGroupName -RunId 'run-1'
        $vnet = "/subscriptions/$($script:Sub)/resourceGroups/$group/providers/Microsoft.Network/virtualNetworks/vnet-1"
        $stage1 = [pscustomobject]@{ data = [pscustomobject]@{ twin = [pscustomobject]@{ vnetId = $vnet } } }
        New-StageContext -Stage deploy -RunId 'run-1' -SubscriptionId $script:Sub -Region westus -SourceCellRg $SourceCellRg -TwinRg $group -CellType validation-twin -ArtifactsDir (Join-Path $TestDrive 'artifacts') -Stage1Result $stage1 -DeadlineUtc ([datetime]::UtcNow.AddMinutes(30))
    }

    function Install-StackWorld {
        param([Parameter(Mandatory)][hashtable]$Step, [object[]]$Cli = @())
        $world = [pscustomobject]@{ Calls = [System.Collections.Generic.List[string]]::new(); CliCall = [System.Collections.Generic.List[object]]::new(); Step = $Step; Index = @{ n = 0 }; Cli = $Cli; CliIndex = @{ n = 0 } }
        $w = $world
        Mock Invoke-ScanAzRest -ModuleName TwinStack -MockWith {
            param($Uri)
            $w.Calls.Add('rest ' + (($Uri -split '\?')[0]))
            $steps = @($w.Step['stack'])
            $index = [math]::Min($w.Index.n, $steps.Count - 1)
            $w.Index.n = $w.Index.n + 1
            $step = $steps[$index]
            if ($step -is [int]) {
                $exception = [ScanAzRestFailed]::new(1, $step, 'Code', [string[]]@(), "az rest failed: exit code 1, status $step, service code Code.")
                throw [System.Management.Automation.ErrorRecord]::new($exception, 'ScanAzRestFailed', [System.Management.Automation.ErrorCategory]::InvalidOperation, $null)
            }
            $step
        }.GetNewClosure()
        Mock Invoke-TwinStackCli -ModuleName TwinStack -MockWith {
            param($Operation, $Arguments, $BypassStackOutOfSync)
            $w.Calls.Add("cli $Operation")
            $w.CliCall.Add([pscustomobject]@{ Operation = $Operation; Argument = @($Arguments); Bypass = [bool]$BypassStackOutOfSync })
            if ($w.Cli.Count -eq 0) { return [pscustomobject]@{ ExitCode = 0; Output = '' } }
            $index = [math]::Min($w.CliIndex.n, $w.Cli.Count - 1)
            $w.CliIndex.n = $w.CliIndex.n + 1
            $w.Cli[$index]
        }.GetNewClosure()
        $world
    }
    function Get-WorldStep {
        # The stack reads of one removal: the provenance read, the read of Remove-TwinStack, then the polls until the stack is gone.
        param([Parameter(Mandatory)]$Row)
        @{ stack = @($Row, $Row, 404) }
    }
}

AfterAll {
    Remove-TwinFidelityModuleSince -Before $script:ModulesBefore -RepoRoot $script:RepoRoot
}

Describe 'the handler file holds only functions and imports its library inside each function' {
    BeforeAll {
        $tokens = $null; $errors = $null
        $script:Ast = [System.Management.Automation.Language.Parser]::ParseFile($script:HandlerPath, [ref]$tokens, [ref]$errors)
        $script:ParseErrors = @($errors)
    }
    It 'parses, has no top-level statement but function definitions, no param block, no begin, process or using' {
        $script:ParseErrors.Count | Should -Be 0
        $script:Ast.ParamBlock | Should -BeNullOrEmpty
        $script:Ast.BeginBlock | Should -BeNullOrEmpty
        $script:Ast.ProcessBlock | Should -BeNullOrEmpty
        @($script:Ast.UsingStatements).Count | Should -Be 0
        $statements = @($script:Ast.EndBlock.Statements)
        $statements.Count | Should -Be 2
        foreach ($statement in $statements) { $statement | Should -BeOfType ([System.Management.Automation.Language.FunctionDefinitionAst]) }
        @($statements | ForEach-Object { $_.Name } | Sort-Object) | Should -Be @('Remove-TwinStackResource', 'Test-TwinStackProvenance')
    }
    It 'a planted file with a top-level statement, or with Set-StrictMode before the functions, is refused by the same rule' {
        $isFunctionsOnly = {
            param([string]$Text)
            $t = $null; $e = $null
            $tree = [System.Management.Automation.Language.Parser]::ParseInput($Text, [ref]$t, [ref]$e)
            ($e.Count -eq 0) -and ($null -eq $tree.ParamBlock) -and (@($tree.EndBlock.Statements | Where-Object { $_ -isnot [System.Management.Automation.Language.FunctionDefinitionAst] }).Count -eq 0)
        }
        (& $isFunctionsOnly ([System.IO.File]::ReadAllText($script:HandlerPath))) | Should -BeTrue
        (& $isFunctionsOnly "Set-StrictMode -Version Latest`nfunction A { 1 }") | Should -BeFalse
        (& $isFunctionsOnly "function A { 1 }`nImport-Module x") | Should -BeFalse
        (& $isFunctionsOnly "param([string]`$X)`nfunction A { 1 }") | Should -BeFalse
    }
    It 'each function imports TwinStack.psm1 in its own body by a path built from $PSScriptRoot, with no -Force and no -Global' {
        foreach ($function in @($script:Ast.EndBlock.Statements)) {
            $imports = @($function.Body.FindAll({ param($n) $n -is [System.Management.Automation.Language.CommandAst] -and $n.GetCommandName() -eq 'Import-Module' }, $true))
            $imports.Count | Should -Be 1 -Because $function.Name
            $text = $imports[0].Extent.Text
            $text | Should -Match 'PSScriptRoot'
            $text | Should -Match 'TwinStack\.psm1'
            $text | Should -Not -Match '(?i)-Force|-Global'
        }
        $topLevelImport = @($script:Ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.CommandAst] -and $n.GetCommandName() -eq 'Import-Module' -and $null -eq (& { for ($p = $n.Parent; $p; $p = $p.Parent) { if ($p -is [System.Management.Automation.Language.FunctionDefinitionAst]) { return $p } } }) }, $true))
        $topLevelImport.Count | Should -Be 0
    }
    It 'the handler sits under cleanup/ next to the four handlers of the restore cleanup (a name check)' {
        $names = @(Get-ChildItem -LiteralPath (Split-Path -Parent $script:HandlerPath) -File | ForEach-Object { $_.Name })
        foreach ($name in @('private-dns-zone.ps1', 'private-endpoint.ps1', 'role-assignment.ps1', 'storage-account.ps1', 'twin-stack.ps1')) { $names | Should -Contain $name }
    }
}

Describe 'Get-TwinStackExpected reads what a ref proves' {
    It '<Case>' -ForEach $script:Derivation {
        $answer = Get-TwinStackExpected -Ref (Get-TestRef -Name $Ref)
        if ($Reason.Length -eq 0) {
            $answer.Reason | Should -BeNullOrEmpty
            $answer.Expected.GroupMode | Should -BeExactly $Mode
            $answer.Expected.GroupId | Should -BeExactly "/subscriptions/$($script:Sub)/resourceGroups/$Group"
            $answer.Expected.RunId | Should -BeExactly 'run-1'
            $answer.Expected.StackName | Should -BeExactly 'stack-forge-twin-run-1'
            $answer.SubscriptionId | Should -BeExactly $script:Sub
        }
        else {
            $answer.Expected | Should -BeNullOrEmpty
            $answer.Reason | Should -BeExactly $Reason
        }
    }
    It 'derives the group in the subscription of the stack id, whatever the letter case of the id' {
        $ref = Get-TestRef -Name 'sweeper'
        $ref.resourceId = $ref.resourceId.ToUpperInvariant().Replace('MICROSOFT.RESOURCES', 'Microsoft.Resources').Replace('DEPLOYMENTSTACKS', 'deploymentStacks').Replace('STACK-FORGE-TWIN-RUN-1', 'stack-forge-twin-run-1')
        $answer = Get-TwinStackExpected -Ref $ref
        $answer.Reason | Should -BeNullOrEmpty
        $answer.Expected.GroupId | Should -BeExactly ("/subscriptions/$($script:Sub.ToUpperInvariant())/resourceGroups/rg-forge-dt-16c-run-1")
    }
    It 'a ref that is not an object proves nothing' {
        foreach ($value in @($null, 'x', 7)) { (Get-TwinStackExpected -Ref $value).Reason | Should -BeExactly 'invalid-ref' }
    }
}

Describe 'the handler through the real cleanup executor' {
    BeforeEach {
        $script:Context = New-TestContext
    }
    It 'accepts a ref at subscription scope (the stack id) and removes the stack through the wrapper exactly once (a created group)' {
        $world = Install-StackWorld -Step (Get-WorldStep -Row (Get-TestStack 'createGroup'))
        $answer = Invoke-RestoreCleanup -CleanupRefs @((Get-TestRef 'created')) -Context $script:Context
        @($answer.removed).Count | Should -Be 1
        @($answer.failed).Count | Should -Be 0
        $answer.removed[0].kind | Should -BeExactly 'twin-stack'
        $answer.removed[0].reason | Should -BeExactly 'deleted'
        @($world.CliCall).Count | Should -Be 1
        @($world.CliCall[0].Argument) | Should -Be @('stack', 'sub', 'delete', '--name', 'stack-forge-twin-run-1', '--subscription', $script:Sub, '--action-on-unmanage', 'deleteAll', '--yes')
        $world.CliCall[0].Bypass | Should -BeFalse
    }
    It 'removes the stack of an adopted group, which manages no group, exactly once' {
        $world = Install-StackWorld -Step (Get-WorldStep -Row (Get-TestStack 'adoptGroup'))
        $answer = Invoke-RestoreCleanup -CleanupRefs @((Get-TestRef 'adopted')) -Context $script:Context
        @($answer.removed).Count | Should -Be 1
        @($world.CliCall).Count | Should -Be 1
    }
    It 'removes the stack of the ref that the drill-lifecycle group sweeper builds {kind, resourceId, createdByRunId, stackName}: the derived pair, exactly one delete' {
        $world = Install-StackWorld -Step (Get-WorldStep -Row (Get-TestStack 'createGroup'))
        $answer = Invoke-RestoreCleanup -CleanupRefs @((Get-TestRef 'sweeper')) -Context $script:Context
        @($answer.removed).Count | Should -Be 1
        @($world.CliCall).Count | Should -Be 1
    }
    It 'refuses (failed, not-proven, detail <Detail>) with the stack CLI never called: <Case>' -ForEach $script:MustFail {
        if ($Stack -ceq 'unreadable') { $steps = @(500) }
        elseif ($Stack -ceq 'none') { $steps = @(404) }
        else { $steps = @((Get-TestStack $Stack)) }
        $world = Install-StackWorld -Step @{ stack = $steps }
        $answer = Invoke-RestoreCleanup -CleanupRefs @((Get-TestRef $Ref)) -Context $script:Context
        @($answer.failed).Count | Should -Be 1
        @($answer.removed).Count | Should -Be 0
        @($answer.skipped).Count | Should -Be 0
        $answer.failed[0].reason | Should -BeExactly 'not-proven'
        $answer.failed[0].detail | Should -BeExactly $Detail
        @($world.CliCall).Count | Should -Be 0
    }
    It 'a stack that is gone is skipped, and the CLI is never called' {
        $world = Install-StackWorld -Step @{ stack = @(404) }
        $answer = Invoke-RestoreCleanup -CleanupRefs @((Get-TestRef 'created')) -Context $script:Context
        @($answer.skipped).Count | Should -Be 1
        $answer.skipped[0].reason | Should -BeExactly 'not-found'
        @($world.CliCall).Count | Should -Be 0
    }
    It '-WhatIf deletes nothing and lists the ref in wouldRemove' {
        $world = Install-StackWorld -Step @{ stack = @((Get-TestStack 'createGroup')) }
        $answer = Invoke-RestoreCleanup -CleanupRefs @((Get-TestRef 'created')) -Context $script:Context -WhatIf
        @($answer.wouldRemove).Count | Should -Be 1
        @($answer.removed).Count | Should -Be 0
        @($answer.failed).Count | Should -Be 0
        @($world.CliCall).Count | Should -Be 0
    }
    It 'a ref whose stack id spells the subscription in capitals is removed, and the delete carries the lower-case id of the subscription' {
        $world = Install-StackWorld -Step (Get-WorldStep -Row (Get-TestStack 'createGroup'))
        $ref = Get-TestRef 'sweeper'
        $ref.resourceId = "/subscriptions/$($script:Sub.ToUpperInvariant())/providers/Microsoft.Resources/deploymentStacks/stack-forge-twin-run-1"
        $answer = Invoke-RestoreCleanup -CleanupRefs @($ref) -Context $script:Context
        @($answer.removed).Count | Should -Be 1
        @($world.CliCall).Count | Should -Be 1
        $argument = @($world.CliCall[0].Argument)
        $argument[$argument.IndexOf('--subscription') + 1] | Should -BeExactly $script:Sub
    }
    It 'the removal of the handler refuses a context that names another subscription than the ref, called directly (the check of the executor does not stand before it): nothing is read and nothing is deleted' {
        $world = Install-StackWorld -Step (Get-WorldStep -Row (Get-TestStack 'createGroup'))
        . $script:HandlerPath
        $elsewhere = New-TestContext
        $elsewhere.SubscriptionId = $script:OtherSub
        $elsewhere.Twin.SubscriptionId = $script:OtherSub
        $thrown = $null
        try { $null = Remove-TwinStackResource -Ref (Get-TestRef 'created') -Context $elsewhere } catch { $thrown = $_ }
        $thrown | Should -Not -BeNullOrEmpty -Because 'the stack was read and deleted for a context of another subscription'
        $thrown.FullyQualifiedErrorId | Should -BeExactly 'TwinStackCleanupFailed'
        $thrown.Exception.Detail | Should -BeExactly 'subscription-mismatch'
        @($world.Calls).Count | Should -Be 0
    }
    It 'an out-of-sync error is one failed entry (handler-error) and one CLI call, and the bypass is never used' {
        $fixture = Read-StackFixture 'outofsync-error.json'
        $world = Install-StackWorld -Step (Get-WorldStep -Row (Get-TestStack 'createGroup')) -Cli @([pscustomobject]@{ ExitCode = [int]$fixture.exitCode; Output = [string]$fixture.output })
        $answer = Invoke-RestoreCleanup -CleanupRefs @((Get-TestRef 'created')) -Context $script:Context
        @($answer.failed).Count | Should -Be 1
        $answer.failed[0].reason | Should -BeExactly 'handler-error'
        @($world.CliCall).Count | Should -Be 1
        $world.CliCall[0].Bypass | Should -BeFalse
        @($answer.removed).Count | Should -Be 0
    }
    It 'the handler itself throws the typed TwinStackCleanupFailed with the reason and the managed list of an out-of-sync error' {
        $fixture = Read-StackFixture 'outofsync-error.json'
        $null = Install-StackWorld -Step (Get-WorldStep -Row (Get-TestStack 'createGroup')) -Cli @([pscustomobject]@{ ExitCode = [int]$fixture.exitCode; Output = [string]$fixture.output })
        . $script:HandlerPath
        $thrown = $null
        try { $null = Remove-TwinStackResource -Ref (Get-TestRef 'created') -Context $script:Context } catch { $thrown = $_ }
        $thrown.FullyQualifiedErrorId | Should -BeExactly 'TwinStackCleanupFailed'
        $thrown.Exception.Reason | Should -BeExactly 'cleanup-failed'
        $thrown.Exception.Detail | Should -BeExactly 'out-of-sync'
        @($thrown.Exception.Managed).Count | Should -Be 2
        $unproven = $null
        try { $null = Remove-TwinStackResource -Ref (Get-TestRef 'noProof') -Context $script:Context } catch { $unproven = $_ }
        $unproven.Exception.Detail | Should -BeExactly 'incomplete-proof'
    }
    It 'the removal of the handler passes the source group to the proof itself, called directly (the check of the executor does not stand before it): a stack that manages the source group is refused as source-group and nothing is deleted' {
        $world = Install-StackWorld -Step @{ stack = @((Get-TestStack 'managesSourceGroup')) }
        . $script:HandlerPath
        $thrown = $null
        try { $null = Remove-TwinStackResource -Ref (Get-TestRef 'created') -Context $script:Context } catch { $thrown = $_ }
        $thrown.FullyQualifiedErrorId | Should -BeExactly 'TwinStackCleanupFailed'
        $thrown.Exception.Detail | Should -BeExactly 'not-proven-source-group'
        @($thrown.Exception.Managed).Count | Should -Be 2
        @($world.CliCall).Count | Should -Be 0
    }
    It 'the removal of the handler refuses a context with no source group (the member is missing, empty or blank), called directly: nothing is read and nothing is deleted' {
        $world = Install-StackWorld -Step @{ stack = @((Get-TestStack 'createGroup')) }
        . $script:HandlerPath
        $missing = [pscustomobject]@{ SubscriptionId = $script:Sub; RunId = 'run-1' }
        $empty = [pscustomobject]@{ SourceCellRg = ''; SubscriptionId = $script:Sub; RunId = 'run-1' }
        $blank = [pscustomobject]@{ SourceCellRg = '   '; SubscriptionId = $script:Sub; RunId = 'run-1' }
        foreach ($context in @($missing, $empty, $blank)) {
            $thrown = $null
            try { $null = Remove-TwinStackResource -Ref (Get-TestRef 'created') -Context $context } catch { $thrown = $_ }
            $thrown.FullyQualifiedErrorId | Should -BeExactly 'TwinStackCleanupFailed'
            $thrown.Exception.Detail | Should -BeExactly 'no-source-group'
        }
        @($world.CliCall).Count | Should -Be 0
        @($world.Calls).Count | Should -Be 0
    }
    It 'an empty SourceCellRg proves nothing on the handler, and the real executor refuses such a context before any ref' {
        $null = Install-StackWorld -Step @{ stack = @((Get-TestStack 'createGroup')) }
        . $script:HandlerPath
        $blank = [pscustomobject]@{ SourceCellRg = ''; SubscriptionId = $script:Sub; RunId = 'run-1' }
        $answer = Test-TwinStackProvenance -Ref (Get-TestRef 'created') -Context $blank
        $answer.proven | Should -BeFalse
        $answer.reason | Should -BeExactly 'no-source-group'
        $withSpaces = [pscustomobject]@{ SourceCellRg = '   '; SubscriptionId = $script:Sub; RunId = 'run-1' }
        (Test-TwinStackProvenance -Ref (Get-TestRef 'created') -Context $withSpaces).proven | Should -BeFalse
        $context = New-TestContext
        $context.SourceCellRg = ''
        { Invoke-RestoreCleanup -CleanupRefs @((Get-TestRef 'created')) -Context $context } | Should -Throw
        Should -Invoke Invoke-TwinStackCli -ModuleName TwinStack -Times 0
    }
    It 'works from any working directory with only RestoreProvider.psm1 imported by the test: after Set-Location to $TestDrive' {
        $world = Install-StackWorld -Step (Get-WorldStep -Row (Get-TestStack 'createGroup'))
        $before = Get-Location
        try {
            Set-Location -LiteralPath $TestDrive
            $answer = Invoke-RestoreCleanup -CleanupRefs @((Get-TestRef 'created')) -Context $script:Context
        }
        finally { Set-Location -LiteralPath $before.Path }
        @($answer.removed).Count | Should -Be 1
        @($answer.failed).Count | Should -Be 0
        @($world.CliCall).Count | Should -Be 1
    }
    It 'a child process that imports only RestoreProvider.psm1 runs the handler through the executor from another working directory (no leaning on the imports of the caller)' {
        $script = @'
$ErrorActionPreference = 'Stop'
Set-Location -LiteralPath $env:TWIN_CLEANUP_CWD
Import-Module -Name $env:TWIN_CLEANUP_PROVIDER
$ref = [pscustomobject]@{ kind = 'twin-stack'; resourceId = '/subscriptions/' + $env:TWIN_CLEANUP_SUB + '/providers/Microsoft.Resources/deploymentStacks/stack-forge-twin-run-1'; createdByRunId = 'run-1'; stackName = 'stack-forge-twin-run-1'; groupId = '/subscriptions/' + $env:TWIN_CLEANUP_SUB + '/resourceGroups/rg-forge-dt-16c-run-1'; groupMode = 'create' }
$context = [pscustomobject]@{ RunId = 'run-1'; SourceCellRg = 'rg-source-1'; SubscriptionId = $env:TWIN_CLEANUP_SUB; Twin = [pscustomobject]@{ SubscriptionId = $env:TWIN_CLEANUP_SUB }; Restore = [pscustomobject]@{ CleanupRefs = @(); RestoredRefs = @() } }
$answer = Invoke-RestoreCleanup -CleanupRefs @($ref) -Context $context -WhatIf
'wouldRemove=' + @($answer.wouldRemove).Count + ' failed=' + @($answer.failed).Count + ' reason=' + $(if (@($answer.failed).Count -gt 0) { $answer.failed[0].reason } else { '' })
'@
        $azStub = Join-Path $TestDrive ('child-bin-' + [guid]::NewGuid().ToString('N'))
        $null = New-Item -ItemType Directory -Force -Path $azStub
        $utf8 = [System.Text.UTF8Encoding]::new($false)
        if ($IsWindows) { [System.IO.File]::WriteAllText((Join-Path $azStub 'az.cmd'), "@echo off`r`necho {} `r`nexit /b 1`r`n", $utf8) }
        else {
            $sh = Join-Path $azStub 'az'
            [System.IO.File]::WriteAllText($sh, "#!/bin/sh`necho '{}'`nexit 1`n", $utf8)
            [System.IO.File]::SetUnixFileMode($sh, [System.IO.UnixFileMode]::UserRead -bor [System.IO.UnixFileMode]::UserWrite -bor [System.IO.UnixFileMode]::UserExecute)
        }
        $saved = @{ PATH = $env:PATH; TWIN_CLEANUP_CWD = $env:TWIN_CLEANUP_CWD; TWIN_CLEANUP_PROVIDER = $env:TWIN_CLEANUP_PROVIDER; TWIN_CLEANUP_SUB = $env:TWIN_CLEANUP_SUB }
        $env:PATH = $azStub + [System.IO.Path]::PathSeparator + $env:PATH
        $env:TWIN_CLEANUP_CWD = $TestDrive
        $env:TWIN_CLEANUP_PROVIDER = Join-Path $script:Lib 'RestoreProvider.psm1'
        $env:TWIN_CLEANUP_SUB = $script:Sub
        try { $output = @(& (Get-Process -Id $PID).Path -NoProfile -Command $script 2>&1 | ForEach-Object { "$_" }) }
        finally { foreach ($key in $saved.Keys) { [System.Environment]::SetEnvironmentVariable($key, $saved[$key]) } }
        $text = $output -join "`n"
        # The handler is found and loaded (the executor does not say no-handler or handler-invalid), then the stack read fails at the stand-in az: the ref is failed, never wouldRemove.
        $text | Should -Match 'wouldRemove=0 failed=1'
        $text | Should -Not -Match 'no-handler|handler-invalid'
    }
    It 'runs beside the real role-assignment handler in one call: each ref is judged by its own handler and one failing handler does not stop the other' {
        $world = Install-StackWorld -Step (Get-WorldStep -Row (Get-TestStack 'createGroup'))
        $roleRef = [pscustomobject]@{ kind = 'role-assignment'; resourceId = "/subscriptions/$($script:Sub)/resourceGroups/rg-forge-dt-16c-run-1/providers/Microsoft.Storage/storageAccounts/not-a-role"; createdByRunId = 'run-1' }
        $answer = Invoke-RestoreCleanup -CleanupRefs @($roleRef, (Get-TestRef 'created')) -Context $script:Context
        @($answer.failed).Count | Should -Be 1
        $answer.failed[0].kind | Should -BeExactly 'role-assignment'
        $answer.failed[0].reason | Should -BeExactly 'not-proven'
        $answer.failed[0].detail | Should -BeExactly 'wrong-type'
        @($answer.removed).Count | Should -Be 1
        $answer.removed[0].kind | Should -BeExactly 'twin-stack'
        @($world.CliCall).Count | Should -Be 1
    }
    It 'a second call after the removal finds the stack gone and returns only skipped' {
        $row = Get-TestStack 'createGroup'
        $null = Install-StackWorld -Step @{ stack = @($row, $row, 404) }
        $first = Invoke-RestoreCleanup -CleanupRefs @((Get-TestRef 'created')) -Context $script:Context
        @($first.removed).Count | Should -Be 1
        $second = Invoke-RestoreCleanup -CleanupRefs @((Get-TestRef 'created')) -Context $script:Context
        @($second.removed).Count | Should -Be 0
        @($second.skipped).Count | Should -Be 1
    }
    It 'a ref of another run is refused by the executor itself (run-id-mismatch), and a ref in another subscription is outside-twin-scope: the handler is never asked' {
        $world = Install-StackWorld -Step @{ stack = @((Get-TestStack 'createGroup')) }
        $foreign = Get-TestRef 'created'
        $foreign.createdByRunId = 'run-2'
        $answer = Invoke-RestoreCleanup -CleanupRefs @($foreign) -Context $script:Context
        $answer.failed[0].reason | Should -BeExactly 'run-id-mismatch'
        $other = Get-TestRef 'created'
        $other.resourceId = $other.resourceId.Replace($script:Sub, $script:OtherSub)
        (Invoke-RestoreCleanup -CleanupRefs @($other) -Context $script:Context).failed[0].reason | Should -BeExactly 'outside-twin-scope'
        @($world.Calls).Count | Should -Be 0
    }
}
