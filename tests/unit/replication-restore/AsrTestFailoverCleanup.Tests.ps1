#Requires -Version 7.4
#Requires -Modules Pester

# the cleanup handler of the kind asr-test-failover (src/scripts/dr-pipeline/stage-modules/restore/cleanup/asr-test-failover.ps1) and its
# integration with the real cleanup executor. The handler has two functions: Test-AsrTestFailoverProvenance proves that a pending test failover is the one of this run
# (its job name is on the ref), Remove-AsrTestFailoverResource starts the Site Recovery cleanup of the test failover and waits for it within ONE deadline of
# $AsrCleanupWaitSeconds on the injected clock.
# What it guards: the provenance answers; the removal, -WhatIf, the 409 retry and every typed error; the bounded wait (the fake time at the throw, the maximum-wait
# comparison with the default budget of the executor, a job that ends inside the bound and one that ends a second after it); the not-finished outcome; the call set
# of the handler; and the real Invoke-RestoreCleanup over the refs of a success result, of a failure result, of a ref with another job and of a cleanup that outlives
# the bound. Every test writes only under $TestDrive; every Azure call goes through a mocked Invoke-ScanAzRest; the clock is a fake one.

BeforeDiscovery {
    . (Join-Path $PSScriptRoot '..' '..' 'replication-restore' 'AsrTestSupport.ps1')
    # See AsrReplicationStart.Tests.ps1: this discard tells the discovery rule of tests/unit/meta that $null is no variable that only a run-phase block assigns.
    $null = $null

    $script:UnprovenCase = @(
        @{ Name = 'a ref of another run'; Mode = 'run'; Reason = 'run-id-mismatch' }
        @{ Name = 'a ref that carries no job id'; Mode = 'nojob'; Reason = 'no-job-id' }
        @{ Name = 'a ref whose job id is not a text'; Mode = 'numberjob'; Reason = 'no-job-id' }
        @{ Name = 'a ref that names another job than the pending one'; Mode = 'otherjob'; Reason = 'job-mismatch' }
    )
    $script:ReadFaultCase = @(
        @{ Name = 'a refused read'; Status = 403 }
        @{ Name = 'a server error'; Status = 500 }
        @{ Name = 'a read that gets no answer'; Status = $null }
        @{ Name = 'a read that is refused as a bad request'; Status = 400 }
    )
    $script:BoundCase = @(
        @{ Name = 'ends exactly at the bound'; Delay = 420; Outcome = 'removed' }
        @{ Name = 'ends a second after the bound'; Delay = 421; Outcome = 'not-finished' }
    )
    # Handlers as a text, each with the one thing that the rule about the vault of an item must report: the control that the rule can fail.
    $script:VaultReaderPlantedCase = @(
        @{ Name = 'the handler as it was, with a private parser of the vault id'; Expect = 'vault id parser of its own'; Text = (@(
                    'function Get-AsrTestFailoverVaultId { param([string]$ItemId) (@($ItemId.Split(''/'') | Select-Object -First 9)) -join ''/'' }'
                    'function Remove-X { $v = Get-AsrTestFailoverVaultId -ItemId $i; Wait-AsrJob -VaultId $v }') -join "`n")
        }
        @{ Name = 'an id that is split with the operator next to the reader'; Expect = 'split with -split'; Text = 'function Remove-X { $v = Get-AsrVaultIdOfItem -ItemId $i; $p = $i -split ''/''; Wait-AsrJob -VaultId $v }' }
        @{ Name = 'an id that is split with the method next to the reader'; Expect = 'split with \.Split'; Text = 'function Remove-X { $v = Get-AsrVaultIdOfItem -ItemId $i; $p = $i.Split(''/''); Wait-AsrJob -VaultId $v }' }
        @{ Name = 'a vault that is taken from the context and not from the reader'; Expect = 'does not come from Get-AsrVaultIdOfItem'; Text = 'function Remove-X { $v = $Context.VaultId; $w = Get-AsrVaultIdOfItem -ItemId $i; Wait-AsrJob -VaultId $v }' }
        @{ Name = 'a literal vault id'; Expect = 'does not come from Get-AsrVaultIdOfItem'; Text = 'function Remove-X { $w = Get-AsrVaultIdOfItem -ItemId $i; Get-AsrReplicatedItem -VaultId ''/subscriptions/x'' -ItemId $i }' }
        @{ Name = 'a variable that the reader fills once and something else fills again'; Expect = 'does not come from Get-AsrVaultIdOfItem'; Text = 'function Remove-X { $v = Get-AsrVaultIdOfItem -ItemId $i; if ($x) { $v = $Ref.vault }; Wait-AsrJob -VaultId $v }' }
        @{ Name = 'a handler that never calls the reader'; Expect = 'never calls Get-AsrVaultIdOfItem'; Text = 'function Remove-X { Wait-AsrJob -VaultId (Get-AsrVault -Id $i) }' }
    )
}

BeforeAll {
    $script:RepoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..' '..' '..')).Path
    $script:ModuleNamesBefore = @(Get-Module -All | ForEach-Object { $_.Name })
    . (Join-Path $PSScriptRoot '..' '..' 'replication-restore' '_common.ps1')
    . (Join-Path $PSScriptRoot '..' '..' 'replication-restore' 'AsrTestSupport.ps1')
    . (Join-Path $PSScriptRoot '..' '..' 'replication-restore' 'fixtures' 'modules' 'asr-test-failover' 'Support.ps1')
    . (Join-Path $PSScriptRoot '..' '..' 'stage-framework' 'fixtures' 'rbac' 'RbacTestSupport.ps1')
    $script:NoAzure = Enter-NoAzureGuard -Root $TestDrive
    $script:Lib = Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'lib'
    $script:ProviderPath = Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'stage-modules' 'restore' 'asr-test-failover.ps1'
    $script:HandlerPath = Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'stage-modules' 'restore' 'cleanup' 'asr-test-failover.ps1'
    foreach ($name in @('ScanEngine.Common', 'ForgeRunTag', 'ScanQuery', 'RestoreProvider', 'RestorePreflight', 'RestoreRole', 'StageModule.Common', 'AsrReplication')) {
        Import-Module (Join-Path $script:Lib "$name.psm1") -ErrorAction Stop
    }
    . $script:HandlerPath
    $script:Vault = Get-AsrTestId -Kind 'vault'
    $script:ItemId = Get-AsrTestId -Kind 'item'
    $script:JobName = Get-AsrTestId -Kind 'job'
    $script:CleanupJob = '00000000-0000-0000-0000-000000000007'

    function New-HandlerRef {
        # The cleanup ref that the provider records for the item: kind, resource id, run id and the job name that started the test failover.
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'It builds an object in memory.')]
        param([string]$Mode = 'normal')
        $ref = [pscustomobject][ordered]@{ kind = 'asr-test-failover'; resourceId = $script:ItemId; createdByRunId = $script:Context.RunId; jobId = $script:JobName }
        switch ($Mode) {
            'run' { $ref.createdByRunId = 'dr-20261110-ffffffff' }
            'nojob' { $ref.PSObject.Properties.Remove('jobId') }
            'numberjob' { $ref.jobId = 42 }
            'otherjob' { $ref.jobId = Get-AsrTestId -Kind 'job2' }
        }
        $ref
    }

    function Get-WriteCall {
        param([Parameter(Mandatory)][pscustomobject]$World)
        @($World.Calls | Where-Object { $_.Method -cne 'GET' -and $_.Path -notlike '*/providers/Microsoft.ResourceGraph/*' })
    }

    function Set-JobBody {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'A helper of a test.')]
        param([Parameter(Mandatory)][pscustomobject]$World, [Parameter(Mandatory)][string]$Name, [string]$Job = 'job')
        $World.State.Jobs[(Get-AsrTestId -Kind $Job)] = $World.State.Jobs[$Name]
    }

    function Get-Thrown {
        # The ErrorRecord that a script block throws, or $null.
        param([Parameter(Mandatory)][scriptblock]$Script)
        try { $null = & $Script } catch { return $_ }
        $null
    }

    function Get-ExecutorDefault {
        # The default of -BudgetSeconds as the parameter block of Invoke-RestoreCleanup states it, read from the module and never copied.
        $tree = [System.Management.Automation.Language.Parser]::ParseFile((Join-Path $script:Lib 'RestoreProvider.psm1'), [ref]$null, [ref]$null)
        $function = @($tree.FindAll({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -ceq 'Invoke-RestoreCleanup' }, $true))[0]
        $parameter = @($function.Body.ParamBlock.Parameters | Where-Object { $_.Name.VariablePath.UserPath -ceq 'BudgetSeconds' })[0]
        [int]$parameter.DefaultValue.Value
    }

    function Get-VaultIdReaderProblem {
        # What is wrong with a handler text about the vault of an item: the vault id comes from Get-AsrVaultIdOfItem and from nowhere else, no function of the text is a vault id
        # parser and no id is split on a slash. The rule reads the syntax tree and not the words of the text; no problem is a clean handler.
        param([Parameter(Mandatory)][string]$Text)
        $problem = [System.Collections.Generic.List[string]]::new()
        $tree = [System.Management.Automation.Language.Parser]::ParseInput($Text, [ref]$null, [ref]$null)
        $isReaderCall = { param($node) $node -is [System.Management.Automation.Language.CommandAst] -and $node.GetCommandName() -ceq 'Get-AsrVaultIdOfItem' }
        foreach ($function in @($tree.FindAll({ param($node) $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -match 'Vault' }, $true))) { $problem.Add("the function $($function.Name) is a vault id parser of its own") }
        foreach ($call in @($tree.FindAll({ param($node) $node -is [System.Management.Automation.Language.InvokeMemberExpressionAst] -and $node.Member.Extent.Text -ieq 'Split' }, $true))) { $problem.Add('an id is split with .Split') }
        foreach ($operator in @($tree.FindAll({ param($node) $node -is [System.Management.Automation.Language.BinaryExpressionAst] -and $node.Operator -in @([System.Management.Automation.Language.TokenKind]::Isplit, [System.Management.Automation.Language.TokenKind]::Csplit) }, $true))) { $problem.Add('an id is split with -split') }
        if (@($tree.FindAll($isReaderCall, $true)).Count -eq 0) { $problem.Add('the text never calls Get-AsrVaultIdOfItem') }
        foreach ($command in @($tree.FindAll({ param($node) $node -is [System.Management.Automation.Language.CommandAst] }, $true))) {
            $element = @($command.CommandElements)
            for ($at = 0; $at -lt $element.Count; $at++) {
                if ($element[$at] -isnot [System.Management.Automation.Language.CommandParameterAst] -or $element[$at].ParameterName -cne 'VaultId') { continue }
                $argument = $(if ($null -ne $element[$at].Argument) { $element[$at].Argument } elseif ($at + 1 -lt $element.Count) { $element[$at + 1] } else { $null })
                $fromReader = $false
                if ($argument -is [System.Management.Automation.Language.ParenExpressionAst]) { $fromReader = @($argument.FindAll($isReaderCall, $true)).Count -gt 0 }
                elseif ($argument -is [System.Management.Automation.Language.VariableExpressionAst]) {
                    $scope = $command.Parent
                    while ($null -ne $scope -and $scope -isnot [System.Management.Automation.Language.FunctionDefinitionAst]) { $scope = $scope.Parent }
                    $variable = $argument.VariablePath.UserPath
                    $assigned = @($(if ($null -ne $scope) { $scope.FindAll({ param($node) $node -is [System.Management.Automation.Language.AssignmentStatementAst] -and $node.Left -is [System.Management.Automation.Language.VariableExpressionAst] -and $node.Left.VariablePath.UserPath -ieq $variable }, $true) }))
                    $fromReader = $assigned.Count -gt 0 -and @($assigned | Where-Object { @($_.Right.FindAll($isReaderCall, $true)).Count -eq 0 }).Count -eq 0
                }
                if (-not $fromReader) { $problem.Add("a -VaultId argument ($($element[$at].Extent.Text) $($argument.Extent.Text)) does not come from Get-AsrVaultIdOfItem") }
            }
        }
        $problem.ToArray()
    }
}

AfterAll {
    Exit-NoAzureGuard -Saved $script:NoAzure
    Remove-ModuleLoadedSince -Before $script:ModuleNamesBefore -RepoRoot $script:RepoRoot
}

Describe 'the handler of the kind asr-test-failover' {
    BeforeEach {
        $script:Clock = New-AsrFakeClock -Start ([datetime]::new(2026, 11, 10, 10, 0, 0, [System.DateTimeKind]::Utc))
        $script:Context = New-TfContext -ArtifactsDir (Join-Path $TestDrive ('artifacts-' + [guid]::NewGuid().ToString('N')))
        $script:World = New-TfWorld -Clock $script:Clock -Context $script:Context
        $script:World.Phase = 'cleanup'
        Install-TfWorld -World $script:World
        Install-TfClock -Clock $script:Clock
        Set-JobBody -World $script:World -Name 'suspended'
        Set-TfPending -World $script:World -ItemId $script:ItemId -JobName $script:JobName
        $script:Ref = New-HandlerRef
        $script:Context.Restore.CleanupRefs = @($script:Ref)
    }

    Context 'the file' {
        BeforeAll {
            $script:Tree = [System.Management.Automation.Language.Parser]::ParseFile($script:HandlerPath, [ref]$null, [ref]$null)
        }

        It 'holds function definitions only, defines both functions of the kind with the parameters Ref and Context, and no statement runs when it is loaded' {
            $script:Tree.ParamBlock | Should -BeNullOrEmpty
            @($script:Tree.EndBlock.Statements | Where-Object { $_ -isnot [System.Management.Automation.Language.FunctionDefinitionAst] }) | Should -BeNullOrEmpty
            foreach ($name in @('Test-AsrTestFailoverProvenance', 'Remove-AsrTestFailoverResource')) {
                $function = @($script:Tree.EndBlock.Statements | Where-Object { $_.Name -ceq $name })
                $function.Count | Should -Be 1
                $names = @($function[0].Body.ParamBlock.Parameters | ForEach-Object { $_.Name.VariablePath.UserPath })
                @($names | Where-Object { $_ -ceq 'Ref' }).Count | Should -Be 1
                @($names | Where-Object { $_ -ceq 'Context' }).Count | Should -Be 1
                $imports = @($function[0].FindAll({ param($n) $n -is [System.Management.Automation.Language.CommandAst] -and $n.GetCommandName() -ceq 'Import-Module' }, $true))
                $imports.Count | Should -BeGreaterThan 0 -Because "$name imports AsrReplication.psm1 in its body"
                $imports[0].Extent.Text | Should -Match "'AsrReplication\.psm1'"
            }
        }

        It 'holds no Site Recovery path, no delete verb or direct delete, no tag read and no Write-Host' {
            $text = [System.IO.File]::ReadAllText($script:HandlerPath)
            $text | Should -Not -Match 'replicationFabrics'
            $text | Should -Not -MatchExactly '\bDELETE\b'
            $text | Should -Not -Match 'Remove-Az|Invoke-CleanupDelete|Invoke-RestMethod|Invoke-WebRequest'
            $text | Should -Not -Match 'Microsoft\.Resources/tags'
            $commands = @($script:Tree.FindAll({ param($n) $n -is [System.Management.Automation.Language.CommandAst] }, $true) | ForEach-Object { $_.GetCommandName() })
            $commands | Should -Not -Contain 'Write-Host'
            @($commands | Where-Object { $_ -match '\ARemove-' }) | Should -BeNullOrEmpty
            @($script:Tree.FindAll({ param($n) $n -is [System.Management.Automation.Language.CatchClauseAst] -and @($n.Body.Statements).Count -eq 0 }, $true)) | Should -BeNullOrEmpty -Because 'no empty catch'
        }

        # the handler parsed the vault id of an item with a private function of its own until the client exported Get-AsrVaultIdOfItem. One reader keeps the one definition of what a vault id is.
        It 'takes the vault of every item from Get-AsrVaultIdOfItem and defines and splits no vault id of its own' {
            @(Get-VaultIdReaderProblem -Text ([System.IO.File]::ReadAllText($script:HandlerPath))) | Should -BeNullOrEmpty
            $calls = @($script:Tree.FindAll({ param($n) $n -is [System.Management.Automation.Language.CommandAst] -and $n.GetCommandName() -ceq 'Get-AsrVaultIdOfItem' }, $true))
            $calls.Count | Should -BeGreaterThan 1 -Because 'the proof and the removal each read the vault of the item'
        }

        It 'reports <Name> (the control: the rule about the vault of an item can fail)' -ForEach $script:VaultReaderPlantedCase {
            $found = @(Get-VaultIdReaderProblem -Text $Text | Where-Object { $_ -match $Expect })
            $found.Count | Should -BeGreaterThan 0
        }

        It 'lets a handler that takes the vault of every item from the reader pass (the control: the rule is no blanket refusal)' {
            $clean = 'function Remove-X { $v = Get-AsrVaultIdOfItem -ItemId $i; $item = Get-AsrReplicatedItem -Context $c -VaultId (Get-AsrVaultIdOfItem -ItemId $i) -ItemId $i; Wait-AsrJob -VaultId $v }'
            @(Get-VaultIdReaderProblem -Text $clean) | Should -BeNullOrEmpty
        }
    }

    Context 'Test-AsrTestFailoverProvenance' {
        It 'proves the pending test failover whose job the ref names, without regard to letter case, and returns exists, proven and reason only' {
            $answer = Test-AsrTestFailoverProvenance -Ref $script:Ref -Context $script:Context
            $answer.exists | Should -BeTrue
            $answer.proven | Should -BeTrue
            $answer.reason | Should -BeNullOrEmpty
            @($answer.PSObject.Properties.Name) | Should -Be @('exists', 'proven', 'reason')
            $script:Ref.jobId = $script:JobName.ToUpperInvariant()
            (Test-AsrTestFailoverProvenance -Ref $script:Ref -Context $script:Context).proven | Should -BeTrue
        }

        It 'answers exists false with no-pending-test-failover when the item shows none, and when the item is gone' {
            Set-TfCleaned -World $script:World -ItemId $script:ItemId
            $answer = Test-AsrTestFailoverProvenance -Ref $script:Ref -Context $script:Context
            $answer.exists | Should -BeFalse
            $answer.reason | Should -BeExactly 'no-pending-test-failover'
            Add-TfFault -World $script:World -Method 'GET' -Pattern '/replicationProtectedItems/vm-app-01\z' -Status 404
            $gone = Test-AsrTestFailoverProvenance -Ref $script:Ref -Context $script:Context
            $gone.exists | Should -BeFalse
            $gone.reason | Should -BeExactly 'no-pending-test-failover'
        }

        It 'answers exists true, proven false and <Reason> for <Name>' -ForEach $script:UnprovenCase {
            $ref = New-HandlerRef -Mode $Mode
            $answer = Test-AsrTestFailoverProvenance -Ref $ref -Context $script:Context
            $answer.exists | Should -BeTrue
            $answer.proven | Should -BeFalse
            $answer.reason | Should -BeExactly $Reason
        }

        It 'answers exists false for a ref that has no job id when nothing is pending, as the executor skips it' {
            Set-TfCleaned -World $script:World -ItemId $script:ItemId
            $answer = Test-AsrTestFailoverProvenance -Ref (New-HandlerRef -Mode 'nojob') -Context $script:Context
            $answer.exists | Should -BeFalse
        }

        It 'answers read-failed, never throws and never sets operatorManaged for <Name>' -ForEach $script:ReadFaultCase {
            Add-TfFault -World $script:World -Method 'GET' -Pattern '/replicationProtectedItems/vm-app-01\z' -Status $Status
            $thrown = Get-Thrown { Test-AsrTestFailoverProvenance -Ref $script:Ref -Context $script:Context }
            $thrown | Should -BeNullOrEmpty
            $answer = Test-AsrTestFailoverProvenance -Ref $script:Ref -Context $script:Context
            $answer.exists | Should -BeTrue
            $answer.proven | Should -BeFalse
            $answer.reason | Should -BeExactly 'read-failed'
            @($answer.PSObject.Properties.Name) | Should -Not -Contain 'operatorManaged'
        }

        It 'reads the item once with a GET and reads no tag and sends no write' {
            $null = Test-AsrTestFailoverProvenance -Ref $script:Ref -Context $script:Context
            $script:World.Calls.Count | Should -Be 1
            $script:World.Calls[0].Method | Should -BeExactly 'GET'
            $script:World.Calls[0].Path | Should -BeLike '*/replicationProtectedItems/vm-app-01'
        }
    }

    Context 'Remove-AsrTestFailoverResource' {
        It 'starts the cleanup of a proven pending test failover once, waits for its job, re-reads the item and returns removed' {
            Set-TfCleanupBehavior -World $script:World -Mode 'completes'
            $answer = Remove-AsrTestFailoverResource -Ref $script:Ref -Context $script:Context
            $answer.state | Should -BeExactly 'removed'
            $answer.reason | Should -BeExactly 'cleaned'
            $writes = @(Get-WriteCall -World $script:World)
            $writes.Count | Should -Be 1
            $writes[0].Method | Should -BeExactly 'POST'
            $writes[0].Path | Should -BeLike '*/replicationProtectedItems/vm-app-01/testFailoverCleanup'
            $writes[0].Body.properties.comments | Should -BeExactly ('forge drill ' + $script:Context.RunId)
            @($script:World.Calls | ForEach-Object { $_.Method } | Sort-Object -Unique) | Should -Be @('GET', 'POST') -Because 'the call set is reads and the one cleanup POST'
            @($script:World.State.Items[$script:ItemId].properties.allowedOperations) | Should -Not -Contain 'TestFailoverCleanup'
        }

        It 'returns skipped with no write when nothing is pending, and exists false is what the proof says' {
            Set-TfCleaned -World $script:World -ItemId $script:ItemId
            $answer = Remove-AsrTestFailoverResource -Ref $script:Ref -Context $script:Context
            $answer.state | Should -BeExactly 'skipped'
            $answer.reason | Should -BeExactly 'no-pending-test-failover'
            @(Get-WriteCall -World $script:World) | Should -BeNullOrEmpty
        }

        It 'throws Asr.ProvenanceUnproven for <Name>, and starts no cleanup' -ForEach $script:UnprovenCase {
            $thrown = Get-Thrown { Remove-AsrTestFailoverResource -Ref (New-HandlerRef -Mode $Mode) -Context $script:Context }
            $thrown.FullyQualifiedErrorId | Should -BeExactly 'Asr.ProvenanceUnproven'
            @(Get-WriteCall -World $script:World) | Should -BeNullOrEmpty
        }

        It 'does nothing under -WhatIf: reads only, and returns skipped with the reason what-if' {
            $answer = Remove-AsrTestFailoverResource -Ref $script:Ref -Context $script:Context -WhatIf
            $answer.state | Should -BeExactly 'skipped'
            $answer.reason | Should -BeExactly 'what-if'
            @(Get-WriteCall -World $script:World) | Should -BeNullOrEmpty
        }

        It 'retries a 409 while a job runs with a back-off inside the one deadline, then removes' {
            Set-TfCleanupBehavior -World $script:World -Mode 'completes'
            Add-TfFault -World $script:World -Method 'POST' -Pattern '/testFailoverCleanup\z' -Status 409 -Times 2
            $answer = Remove-AsrTestFailoverResource -Ref $script:Ref -Context $script:Context
            $answer.state | Should -BeExactly 'removed'
            @($script:World.Calls | Where-Object { $_.Method -ceq 'POST' }).Count | Should -Be 3 -Because 'two refused attempts and the one that the service takes'
            @($script:Clock.Sleeps | Select-Object -First 2) | Should -Be @(10, 20)
        }

        It 'throws Asr.CleanupNotFinished for a 409 that never ends, at the bound, and sends no write that the service takes' {
            Set-TfCleanupBehavior -World $script:World -Mode 'completes'
            Add-TfFault -World $script:World -Method 'POST' -Pattern '/testFailoverCleanup\z' -Status 409
            $start = $script:Clock.Now
            $thrown = Get-Thrown { Remove-AsrTestFailoverResource -Ref $script:Ref -Context $script:Context }
            $thrown.FullyQualifiedErrorId | Should -BeExactly 'Asr.CleanupNotFinished'
            ($script:Clock.Now - $start).TotalSeconds | Should -BeLessOrEqual ($AsrCleanupWaitSeconds + 10)
            ($script:Clock.Now - $start).TotalSeconds | Should -BeGreaterOrEqual $AsrCleanupWaitSeconds
        }

        It 'throws Asr.JobUnconfirmed when the job of the cleanup cannot be confirmed, and the item stays pending with no second POST' {
            $script:World.State.OnCleanup = { param($W, $Call, $ItemId) $null = $Call; $W.State.Items[$ItemId] }
            $thrown = Get-Thrown { Remove-AsrTestFailoverResource -Ref $script:Ref -Context $script:Context }
            $thrown.FullyQualifiedErrorId | Should -BeExactly 'Asr.JobUnconfirmed'
            @($script:World.Calls | Where-Object { $_.Method -ceq 'POST' }).Count | Should -Be 1
            (Test-AsrTestFailoverProvenance -Ref $script:Ref -Context $script:Context).proven | Should -BeTrue
        }

        It 'throws Asr.CleanupNotApplied when the service accepts the cleanup and ignores it' {
            Set-TfCleanupBehavior -World $script:World -Mode 'ignored'
            $thrown = Get-Thrown { Remove-AsrTestFailoverResource -Ref $script:Ref -Context $script:Context }
            $thrown.FullyQualifiedErrorId | Should -BeExactly 'Asr.CleanupNotApplied'
        }

        It 'lets the error of a cleanup job that fails go up as Asr.JobFailed' {
            Set-TfCleanupBehavior -World $script:World -Mode 'fails'
            $thrown = Get-Thrown { Remove-AsrTestFailoverResource -Ref $script:Ref -Context $script:Context }
            $thrown.FullyQualifiedErrorId | Should -BeExactly 'Asr.JobFailed'
        }

        It 'is not stopped by a deadline of the drill that has passed: the deadline is its own' {
            $script:Context.DeadlineUtc = $script:Clock.Now.AddMinutes(-30)
            Set-TfCleanupBehavior -World $script:World -Mode 'completes'
            (Remove-AsrTestFailoverResource -Ref $script:Ref -Context $script:Context).state | Should -BeExactly 'removed'
        }

        It 'waits for a test failover job that is still in flight, and cleans up after it has ended' {
            $reads = @{ Count = 0 }
            $inProgress = $script:World.State.Jobs['inProgress']
            $suspended = $script:World.State.Jobs['suspended']
            $script:World.State.Jobs[$script:JobName] = ({ param($W, $Name) $null = $W, $Name; $reads.Count++; if ($reads.Count -le 2) { $inProgress } else { $suspended } }.GetNewClosure())
            Set-TfCleanupBehavior -World $script:World -Mode 'completes'
            (Remove-AsrTestFailoverResource -Ref $script:Ref -Context $script:Context).state | Should -BeExactly 'removed'
            @($script:Clock.Sleeps | Select-Object -First 2) | Should -Be @(10, 10) -Because 'the job is polled every ten seconds'
        }

        It 'cleans up a test failover whose job failed: the cleanup does not need the job to have succeeded' {
            Set-JobBody -World $script:World -Name 'failed'
            Set-TfCleanupBehavior -World $script:World -Mode 'completes'
            (Remove-AsrTestFailoverResource -Ref $script:Ref -Context $script:Context).state | Should -BeExactly 'removed'
        }
    }

    Context 'the bounded wait and the not-finished outcome' {
        It 'throws Asr.CleanupNotFinished for a test failover job that never ends, at the bound plus at most one poll, with the item by its place and no machine name' {
            Set-JobBody -World $script:World -Name 'inProgress'
            $start = $script:Clock.Now
            $thrown = Get-Thrown { Remove-AsrTestFailoverResource -Ref $script:Ref -Context $script:Context }
            $thrown.FullyQualifiedErrorId | Should -BeExactly 'Asr.CleanupNotFinished'
            $elapsed = ($script:Clock.Now - $start).TotalSeconds
            $elapsed | Should -BeGreaterOrEqual $AsrCleanupWaitSeconds
            $elapsed | Should -BeLessOrEqual ($AsrCleanupWaitSeconds + 10)
            $thrown.Exception.SecondsWaited | Should -BeGreaterOrEqual $AsrCleanupWaitSeconds
            @($thrown.Exception.Items) | Should -Be @('item 1')
            $thrown.Exception.JobName | Should -BeNullOrEmpty -Because 'no cleanup job was confirmed'
            ($thrown.Exception.Message + ($thrown.Exception.Items -join ' ')) | Should -Not -Match 'vm-app'
        }

        It 'throws Asr.CleanupNotFinished for a cleanup job that never ends and names the cleanup job and the seconds waited' {
            Set-TfCleanupBehavior -World $script:World -Mode 'never-ends'
            $start = $script:Clock.Now
            $thrown = Get-Thrown { Remove-AsrTestFailoverResource -Ref $script:Ref -Context $script:Context }
            $thrown.FullyQualifiedErrorId | Should -BeExactly 'Asr.CleanupNotFinished'
            $elapsed = ($script:Clock.Now - $start).TotalSeconds
            $elapsed | Should -BeGreaterOrEqual $AsrCleanupWaitSeconds
            $elapsed | Should -BeLessOrEqual ($AsrCleanupWaitSeconds + 10)
            $thrown.Exception.JobName | Should -BeExactly $script:CleanupJob
            $thrown.Exception.SecondsWaited | Should -BeGreaterOrEqual $AsrCleanupWaitSeconds
        }

        It 'ends its wait earlier than the deadline of an executor that starts at the same time with the default budget' {
            $default = Get-ExecutorDefault
            ($AsrCleanupWaitSeconds + $AsrCleanupMarginSeconds) | Should -BeLessOrEqual $default
            Set-JobBody -World $script:World -Name 'inProgress'
            $start = $script:Clock.Now
            $null = Get-Thrown { Remove-AsrTestFailoverResource -Ref $script:Ref -Context $script:Context }
            ($script:Clock.Now - $start).TotalSeconds | Should -BeLessThan $default
            (Get-AsrCleanupBudgetSeconds -RefCount 1) | Should -BeGreaterThan $default -Because 'the explicit budget of the finally call is larger than the bound of the handler'
        }

        It 'gives <Outcome> for a cleanup job that <Name>' -ForEach $script:BoundCase {
            Set-TfCleanupBehavior -World $script:World -Mode 'never-ends'
            $endAt = $script:Clock.Now.AddSeconds($Delay)
            $jobs = (Get-TfFixture -Name 'jobs').jobs
            $setCleaned = ${function:Set-TfCleaned}
            $script:World.State.Jobs[$script:CleanupJob] = ({
                    param($W, $Name)
                    $null = $Name
                    if ($W.State.Clock.Now -lt $endAt) { return $jobs.cleanupInProgress }
                    & $setCleaned $W (@($W.State.Items.Keys)[0])
                    $jobs.cleanupSucceeded
                }.GetNewClosure())
            $thrown = Get-Thrown { Remove-AsrTestFailoverResource -Ref $script:Ref -Context $script:Context }
            if ($Outcome -ceq 'removed') { $thrown | Should -BeNullOrEmpty } else { $thrown.FullyQualifiedErrorId | Should -BeExactly 'Asr.CleanupNotFinished' }
        }

        It 'keeps the pending test failover for a job that never ends: no second POST, no delete, the same job on the item, still proven, and a later attempt finishes it' {
            Set-JobBody -World $script:World -Name 'inProgress'
            $thrown = Get-Thrown { Remove-AsrTestFailoverResource -Ref $script:Ref -Context $script:Context }
            $thrown.FullyQualifiedErrorId | Should -BeExactly 'Asr.CleanupNotFinished'
            @(Get-WriteCall -World $script:World) | Should -BeNullOrEmpty -Because 'the cleanup was never started, so no second one can be'
            $script:World.State.Items[$script:ItemId].properties.currentScenario.jobId | Should -BeLike "*/replicationJobs/$($script:JobName)"
            @($script:World.State.Items[$script:ItemId].properties.allowedOperations) | Should -Contain 'TestFailoverCleanup'
            (Test-AsrTestFailoverProvenance -Ref $script:Ref -Context $script:Context).proven | Should -BeTrue
            Set-JobBody -World $script:World -Name 'suspended'
            Set-TfCleanupBehavior -World $script:World -Mode 'completes'
            (Remove-AsrTestFailoverResource -Ref $script:Ref -Context $script:Context).state | Should -BeExactly 'removed'
        }

        It 'starts no second cleanup for a cleanup job that never ends, and leaves the item listing the cleanup; the item then names the cleanup job, so the proof of the ref no longer matches it' {
            Set-TfCleanupBehavior -World $script:World -Mode 'never-ends'
            $thrown = Get-Thrown { Remove-AsrTestFailoverResource -Ref $script:Ref -Context $script:Context }
            $thrown.FullyQualifiedErrorId | Should -BeExactly 'Asr.CleanupNotFinished'
            @(Get-WriteCall -World $script:World).Count | Should -Be 1 -Because 'exactly one cleanup POST and no delete'
            @($script:World.State.Items[$script:ItemId].properties.allowedOperations) | Should -Contain 'TestFailoverCleanup'
            $answer = Test-AsrTestFailoverProvenance -Ref $script:Ref -Context $script:Context
            $answer.exists | Should -BeTrue
            $answer.reason | Should -BeExactly 'job-mismatch' -Because 'the current job of the item is the cleanup job, not the test failover job of the ref: a later attempt is the reconciler''s'
        }
    }

    Context 'the call set of the handler' {
        It 'holds the item read, the cleanup POST and the job read, as callset.json says' {
            Set-TfCleanupBehavior -World $script:World -Mode 'completes'
            $null = Remove-AsrTestFailoverResource -Ref $script:Ref -Context $script:Context
            $file = ConvertFrom-Json -InputObject ([System.IO.File]::ReadAllText((Join-Path $PSScriptRoot '..' '..' 'replication-restore' 'fixtures' 'modules' 'asr-test-failover' 'callset.json')))
            $file.schemaVersion | Should -Be 1
            @(Get-TfCallSetText -Call $script:World.Calls) | Should -Be @(Get-TfCallSetText -Row $file.cleanup)
        }
    }
}

Describe 'the real cleanup executor over the refs of the provider' {
    BeforeEach {
        $script:Clock = New-AsrFakeClock -Start ([datetime]::new(2026, 11, 10, 9, 0, 0, [System.DateTimeKind]::Utc))
        $script:Context = New-TfContext -ArtifactsDir (Join-Path $TestDrive ('artifacts-' + [guid]::NewGuid().ToString('N')))
        $script:World = New-TfWorld -Clock $script:Clock -Context $script:Context
        $script:World.Phase = 'restore'
        Install-TfWorld -World $script:World
        Install-TfClock -Clock $script:Clock
        Set-JobBody -World $script:World -Name 'suspended'
        Mock -CommandName Test-RestorePreflight -MockWith { throw 'Test-RestorePreflight was called with no mock for this case' }
        Mock -CommandName Test-RestorePreflight -MockWith {
            param($Context, $Checks)
            $null = $Context
            [pscustomobject]@{ checks = @($Checks | ForEach-Object { [pscustomobject]@{ id = $(if ($_ -is [string]) { $_ } else { [string]$_['Id'] }); state = 'pass'; reason = $null } }) }
        }
    }

    It 'removes the refs of a success result, as the end-of-drill finally of the driver passes them, and skips them in a second call' {
        $result = & $script:ProviderPath -Context $script:Context -Options @{ vaultId = $script:Vault }
        $result.PSObject.Properties['failure'] | Should -BeNullOrEmpty
        @($result.cleanupRefs).Count | Should -Be 1
        $script:World.Phase = 'cleanup'
        Set-TfCleanupBehavior -World $script:World -Mode 'completes'
        $first = Invoke-RestoreCleanup -CleanupRefs @($result.cleanupRefs) -Context $script:Context
        @($first.removed).Count | Should -Be 1
        $first.removed[0].kind | Should -BeExactly 'asr-test-failover'
        $first.removed[0].resourceId | Should -BeExactly $script:ItemId
        $first.removed[0].reason | Should -BeExactly 'cleaned'
        @($first.failed) | Should -BeNullOrEmpty
        @($first.skipped) | Should -BeNullOrEmpty
        $second = Invoke-RestoreCleanup -CleanupRefs @($result.cleanupRefs) -Context $script:Context
        @($second.skipped).Count | Should -Be 1
        $second.skipped[0].reason | Should -BeExactly 'no-pending-test-failover'
        @($second.removed) | Should -BeNullOrEmpty
        @($script:World.Calls | Where-Object { $_.Phase -ceq 'cleanup' -and $_.Method -ceq 'POST' -and $_.Path -like '*testFailoverCleanup' }).Count | Should -Be 1 -Because 'the second call starts nothing'
    }

    It 'skips every ref of a result that carries a failure, which the finally of the provider has already cleaned up' {
        $script:World.State.Jobs[$script:JobName] = $script:World.State.Jobs['failed']
        Set-TfCleanupBehavior -World $script:World -Mode 'completes'
        $result = & $script:ProviderPath -Context $script:Context -Options @{ vaultId = $script:Vault }
        $result.failure.reason | Should -BeExactly 'job-failed'
        @($result.cleanupRefs).Count | Should -Be 1
        $posts = @($script:World.Calls | Where-Object { $_.Method -ceq 'POST' -and $_.Path -like '*testFailoverCleanup' }).Count
        $posts | Should -Be 1 -Because 'the finally of the provider removed the test failover through the executor'
        $driver = Invoke-RestoreCleanup -CleanupRefs @($result.cleanupRefs) -Context $script:Context
        @($driver.skipped).Count | Should -Be 1
        @($driver.removed) | Should -BeNullOrEmpty
        @($driver.failed) | Should -BeNullOrEmpty
        @($script:World.Calls | Where-Object { $_.Method -ceq 'POST' -and $_.Path -like '*testFailoverCleanup' }).Count | Should -Be $posts
    }

    It 'fails, and cleans nothing, for a ref whose job id differs from the pending job' {
        $null = & $script:ProviderPath -Context $script:Context -Options @{ vaultId = $script:Vault }
        $script:World.Phase = 'cleanup'
        Set-TfCleanupBehavior -World $script:World -Mode 'completes'
        $ref = [pscustomobject][ordered]@{ kind = 'asr-test-failover'; resourceId = $script:ItemId; createdByRunId = $script:Context.RunId; jobId = (Get-AsrTestId -Kind 'job2') }
        $answer = Invoke-RestoreCleanup -CleanupRefs @($ref) -Context $script:Context
        @($answer.failed).Count | Should -Be 1
        $answer.failed[0].reason | Should -BeExactly 'not-proven'
        $answer.failed[0].detail | Should -BeExactly 'job-mismatch'
        @($answer.removed) | Should -BeNullOrEmpty
        @($script:World.Calls | Where-Object { $_.Phase -ceq 'cleanup' -and $_.Method -ceq 'POST' }) | Should -BeNullOrEmpty
        @($script:World.State.Items[$script:ItemId].properties.allowedOperations) | Should -Contain 'TestFailoverCleanup'
    }

    It 'reports failed, never removed or skipped, for a cleanup job that outlives the bound, keeps the ref, and removes once a later attempt can' {
        $result = & $script:ProviderPath -Context $script:Context -Options @{ vaultId = $script:Vault }
        $script:World.Phase = 'cleanup'
        Set-TfCleanupBehavior -World $script:World -Mode 'never-ends'
        $refs = @($result.cleanupRefs)
        $first = Invoke-RestoreCleanup -CleanupRefs $refs -Context $script:Context
        @($first.failed).Count | Should -Be 1
        $first.failed[0].reason | Should -BeExactly 'handler-error'
        @($first.removed) | Should -BeNullOrEmpty
        @($first.skipped) | Should -BeNullOrEmpty
        @($refs).Count | Should -Be 1 -Because 'the ref stays in the list that the driver keeps'
        # The stuck cleanup job ends without clearing the item, which lists the pending test failover of the run again: the next attempt can finish it.
        Set-TfPending -World $script:World -ItemId $script:ItemId -JobName $script:JobName
        Set-TfCleanupBehavior -World $script:World -Mode 'completes'
        $later = Invoke-RestoreCleanup -CleanupRefs $refs -Context $script:Context
        @($later.removed).Count | Should -Be 1
        @($later.failed) | Should -BeNullOrEmpty
    }

    It 'never cleans a test failover that another operator started, for the refs of a start that was never confirmed' {
        $script:World.State.OnStart = { param($W, $Call, $ItemId) $null = $Call; Set-TfPending -World $W -ItemId $ItemId -JobName (Get-AsrTestId -Kind 'job2'); throw (New-AsrWrapperError -Status $null) }
        Set-TfCleanupBehavior -World $script:World -Mode 'completes'
        $result = & $script:ProviderPath -Context $script:Context -Options @{ vaultId = $script:Vault }
        $result.failure.reason | Should -BeExactly 'start-unconfirmed'
        @($script:World.Calls | Where-Object { $_.Method -ceq 'POST' -and $_.Path -like '*testFailoverCleanup' }) | Should -BeNullOrEmpty -Because 'the executor proved nothing and the handler started no cleanup'
        $script:World.State.Items[$script:ItemId].properties.currentScenario.jobId | Should -BeLike ('*/replicationJobs/' + (Get-AsrTestId -Kind 'job2'))
        $driver = Invoke-RestoreCleanup -CleanupRefs @($result.cleanupRefs) -Context $script:Context
        @($driver.failed).Count | Should -Be 1
        $driver.failed[0].detail | Should -BeExactly 'no-job-id'
        @($driver.removed) | Should -BeNullOrEmpty
        @($script:World.Calls | Where-Object { $_.Method -ceq 'POST' -and $_.Path -like '*testFailoverCleanup' }) | Should -BeNullOrEmpty
    }
}
