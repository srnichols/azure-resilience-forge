#Requires -Version 7.4
#Requires -Modules Pester

# the three cleanup handlers of azure-backup-vm (src/scripts/dr-pipeline/stage-modules/restore/cleanup/): vm, network-interface and
# restored-disk-set. What it guards: each file is functions only (the rule that the stage-module framework applies when it loads a handler), ASCII, holds no module-scope variable
# and no literal api-version, imports the REST module inside the function that needs it and reads every api-version from Get-AzureBackupApiVersion; each
# Test-<Kind>Provenance answers {exists, proven, reason} and each Remove-<Kind>Resource {state, reason}, and an error is thrown and never returned; vm and
# network-interface prove only by the run-id tag (Test-RunTagProvenance) and send one cleanup removal through Invoke-CleanupDelete; restored-disk-set with
# no jobId (the lost response) proves nothing and removes nothing, and with a jobId removes only the disks that the job lists or that carry this run's tag
# and that were created at or after requestedAt, one removal each, never a disk that a machine holds. The handlers run through the real
# Invoke-RestoreCleanup over the fake az of tests/azure-backup-restore/_common.ps1 (the real Invoke-ScanAzRest runs), and one child pwsh with no lib loaded
# shows that $PSScriptRoot of a function of a dot-sourced handler is the folder of the file. Each test file of this group scans its own handlers
# for the removal verb and for a Remove-Az command. Nothing reaches Azure: a shim az that exits 9 stands first on the PATH.

BeforeDiscovery {
    $script:HandlerCase = @(
        @{ Kind = 'vm'; File = 'vm.ps1'; Pascal = 'Vm'; Family = 'Compute'; DeleteCalls = 1; Type = 'Microsoft.Compute/virtualMachines' }
        @{ Kind = 'network-interface'; File = 'network-interface.ps1'; Pascal = 'NetworkInterface'; Family = 'Network'; DeleteCalls = 1; Type = 'Microsoft.Network/networkInterfaces' }
        @{ Kind = 'restored-disk-set'; File = 'restored-disk-set.ps1'; Pascal = 'RestoredDiskSet'; Family = 'Disk'; DeleteCalls = 1; Type = 'Microsoft.Compute/disks' }
    )
    $script:TagProofCase = @(
        @{ Name = 'a virtual machine'; Kind = 'vm'; Family = 'Compute'; Type = 'Microsoft.Compute/virtualMachines'; Resource = 'vm-restored-1' }
        @{ Name = 'a network interface'; Kind = 'network-interface'; Family = 'Network'; Type = 'Microsoft.Network/networkInterfaces'; Resource = 'nic-restored-1' }
    )
    $script:NotProvenTagCase = @(
        @{ Name = 'no tag at all'; Tag = @{} }
        @{ Name = 'a tag of another run'; Tag = @{ drillId = 'dr-20261105-ffffffff' } }
        @{ Name = 'the run id in capitals'; Tag = @{ drillId = 'DR-20261105-0A1B2C3D' } }
        @{ Name = 'the run id with a trailing space'; Tag = @{ drillId = 'dr-20261105-0a1b2c3d ' } }
        @{ Name = 'the run id with a zero-width space inside it'; Tag = @{ drillId = ('dr-20261105-0a1b' + [string][char]0x200B + '2c3d') } }
        @{ Name = 'the name of the tag in capitals'; Tag = @{ DRILLID = 'dr-20261105-0a1b2c3d' } }
        @{ Name = 'a list that holds the run id'; Tag = @{ drillId = @('dr-20261105-0a1b2c3d') } }
        @{ Name = 'the other tag of the group, forge-drill-id, alone'; Tag = @{ 'forge-drill-id' = 'dr-20261105-0a1b2c3d' } }
    )
    $script:ErrorStatusCase = @(
        @{ Status = 401; Reason = 'authorization-failed' }
        @{ Status = 403; Reason = 'authorization-failed' }
        @{ Status = 409; Reason = 'conflict' }
        @{ Status = 429; Reason = 'throttled' }
        @{ Status = 500; Reason = 'service-error' }
    )
    $script:BadProofCase = @(
        @{ Name = 'no requestedAt'; Proof = @{ vaultId = 'V'; jobId = 'job1' }; Reason = 'proof-invalid' }
        @{ Name = 'a requestedAt that is no instant'; Proof = @{ requestedAt = 'yesterday'; vaultId = 'V'; jobId = 'job1' }; Reason = 'proof-invalid' }
        @{ Name = 'a requestedAt with no zone'; Proof = @{ requestedAt = '2026-11-10T12:00:00'; vaultId = 'V'; jobId = 'job1' }; Reason = 'proof-invalid' }
        @{ Name = 'no vaultId'; Proof = @{ requestedAt = '2026-11-10T12:00:00.0000000Z'; jobId = 'job1' }; Reason = 'proof-invalid' }
        @{ Name = 'an empty vaultId'; Proof = @{ requestedAt = '2026-11-10T12:00:00.0000000Z'; vaultId = ''; jobId = 'job1' }; Reason = 'proof-invalid' }
        @{ Name = 'a blank jobId'; Proof = @{ requestedAt = '2026-11-10T12:00:00.0000000Z'; vaultId = 'V'; jobId = ' ' }; Reason = 'no-job-id' }
        @{ Name = 'an empty jobId'; Proof = @{ requestedAt = '2026-11-10T12:00:00.0000000Z'; vaultId = 'V'; jobId = '' }; Reason = 'no-job-id' }
    )
}

BeforeAll {
    . (Join-Path $PSScriptRoot '..' '..' 'azure-backup-restore' '_common.ps1')
    $script:RepoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..' '..' '..')).Path
    $script:LibDir = Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'lib'
    $script:CleanupDir = Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'stage-modules' 'restore' 'cleanup'
    # What this file may remove at the end: only what it loaded itself. CI runs every file of tests/unit in one process.
    $script:ModuleNamesBefore = @(Get-Module -All | ForEach-Object { $_.Name })
    $script:NoAzure = Enter-NoAzureGuard -Root $TestDrive
    $script:ExitCodeBefore = Get-TestExitCodeState

    Import-Module (Join-Path $script:LibDir 'ScanEngine.Common.psm1') -ErrorAction Stop
    Import-Module (Join-Path $script:LibDir 'RestoreProvider.psm1') -ErrorAction Stop
    Import-Module (Join-Path $script:LibDir 'AzureBackupRest.psm1') -ErrorAction Stop
    # The cleanup path polls every five seconds for the 404 after a removal; a test shortens it (the one place that the module lets a test set, and nothing else sets it).
    & (Get-Module RestoreProvider) { $script:CleanupDeleteTiming = @{ PollSeconds = 0; DefaultBudgetSeconds = 60 } }

    $script:Sub = '00000000-0000-0000-0000-000000000003'
    $script:Run = 'dr-20261105-0a1b2c3d'
    $script:TwinRg = 'rg-forge-dt-test'
    $script:GroupId = "/subscriptions/$script:Sub/resourceGroups/$script:TwinRg"
    $script:VaultId = "/subscriptions/$script:Sub/resourceGroups/rg-vault/providers/Microsoft.RecoveryServices/vaults/rsv-test-01"
    $script:RequestedAt = '2026-11-10T12:00:00.5000000Z'

    function Get-ResourceId {
        param([Parameter(Mandatory)][string]$Type, [Parameter(Mandatory)][string]$Name, [string]$Group = $script:TwinRg)
        "/subscriptions/$script:Sub/resourceGroups/$Group/providers/$Type/$Name"
    }

    # An array that keeps its shape under strict mode: a count of nothing and of one item both read through .Count.
    function Get-Call {
        param([Parameter(Mandatory)][pscustomobject]$Az, [Parameter(Mandatory)][string]$Method)
        , @($Az.Calls | Where-Object { $_.Method -ceq $Method })
    }

    # The routes of a resource that the cleanup path removes: the tags read of the proof, the removal (the service answers nothing) and the read that then says 404.
    function Get-RemovalRoute {
        param([Parameter(Mandatory)][string]$Id, [hashtable]$Tag = @{ drillId = $script:Run })
        $escaped = [regex]::Escape($Id)
        @(
            @{ Method = 'GET'; Pattern = "$escaped/providers/Microsoft\.Resources/tags/default`$"; Body = @{ properties = @{ tags = $Tag } } }
            @{ Method = 'DELETE'; Pattern = "$escaped`$"; Body = $null }
            @{ Method = 'GET'; Pattern = "$escaped`$"; Fail = @{ Status = 404; Code = 'ResourceNotFound' } }
        )
    }

    function New-DiskBody {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'It builds an object in memory.')]
        param([Parameter(Mandatory)][string]$Name, [string]$Created = '2026-11-10T12:30:00.0000000Z', [object]$ManagedBy = $null, [hashtable]$Tag = @{})
        $disk = [ordered]@{ id = (Get-ResourceId -Type 'Microsoft.Compute/disks' -Name $Name); name = $Name; tags = $Tag; properties = [ordered]@{ timeCreated = $Created } }
        if ($null -ne $ManagedBy) { $disk['managedBy'] = $ManagedBy }
        $disk
    }

    # The routes of a restore job whose output lists the disks that are named, of the disks of the twin group, and the removal of each disk.
    function Get-DiskSetRoute {
        param([Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Disk, [string[]]$ListedName = @(), [string]$JobName = 'job1')
        $listed = @{}
        foreach ($name in $ListedName) { $listed["Restored Disk $($listed.Count)"] = (Get-ResourceId -Type 'Microsoft.Compute/disks' -Name $name) }
        $routes = [System.Collections.Generic.List[hashtable]]::new()
        $routes.Add(@{ Method = 'GET'; Pattern = "$([regex]::Escape($script:VaultId))/backupJobs/$JobName`$"; Body = @{ id = "$script:VaultId/backupJobs/$JobName"; name = $JobName; properties = @{ operation = 'Restore'; status = 'Completed'; extendedInfo = @{ propertyBag = $listed } } } })
        $routes.Add(@{ Method = 'GET'; Pattern = "$([regex]::Escape($script:GroupId))/providers/Microsoft\.Compute/disks`$"; Body = @{ value = @($Disk) } })
        foreach ($item in $Disk) {
            $escaped = [regex]::Escape([string]$item.id)
            $routes.Add(@{ Method = 'DELETE'; Pattern = "$escaped`$"; Body = $null })
            $routes.Add(@{ Method = 'GET'; Pattern = "$escaped`$"; Fail = @{ Status = 404; Code = 'ResourceNotFound' } })
        }
        , $routes.ToArray()
    }

    function New-DiskSetRef {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'It builds a ref in memory.')]
        param([Parameter(Mandatory)][pscustomobject]$Context, [hashtable]$Proof = @{ requestedAt = $script:RequestedAt; vaultId = $script:VaultId; jobId = 'job1' }, [string]$Id = $script:GroupId)
        Add-RestoreCleanupRef -Context $Context -Kind 'restored-disk-set' -ResourceId $Id -Proof $Proof
    }

    # The syntax tree of a handler: parse errors, the top-level statements, the commands, the string constants, the variable scopes.
    function Get-HandlerAst {
        param([Parameter(Mandatory)][string]$File)
        $tokens = $null
        $errors = $null
        $ast = [System.Management.Automation.Language.Parser]::ParseFile((Join-Path $script:CleanupDir $File), [ref]$tokens, [ref]$errors)
        [pscustomobject]@{ Ast = $ast; Errors = @($errors) }
    }

    function Get-CommandAst {
        param([Parameter(Mandatory)]$Ast, [Parameter(Mandatory)][string]$Name)
        $wanted = $Name
        , @($Ast.FindAll({ param($node) $node -is [System.Management.Automation.Language.CommandAst] -and [string]::Equals($node.GetCommandName(), $wanted, [System.StringComparison]::OrdinalIgnoreCase) }, $true))
    }

    function Get-StringConstant {
        param([Parameter(Mandatory)]$Ast)
        @($Ast.FindAll({ param($node) $node -is [System.Management.Automation.Language.StringConstantExpressionAst] }, $true) | ForEach-Object { $_.Value })
    }
}

AfterAll {
    & (Get-Module RestoreProvider) { Remove-Variable -Name CleanupDeleteTiming -Scope Script -ErrorAction SilentlyContinue }
    Restore-TestExitCodeState -State $script:ExitCodeBefore
    Exit-NoAzureGuard -Saved $script:NoAzure
    Remove-TestModuleSince -Before $script:ModuleNamesBefore -RepoRoot $script:RepoRoot
}

Describe 'the handler files of this module' {

    It 'exists as <File>, parses without an error and is ASCII' -ForEach $script:HandlerCase {
        $path = Join-Path $script:CleanupDir $File
        Test-Path -LiteralPath $path -PathType Leaf | Should -BeTrue
        (Get-HandlerAst -File $File).Errors.Count | Should -Be 0
        $bad = @([System.IO.File]::ReadAllBytes($path) | Where-Object { $_ -gt 127 })
        $bad.Count | Should -Be 0
    }

    It 'holds only function definitions at the top level of <File> (the stage-module framework rejects any other statement as handler-invalid)' -ForEach $script:HandlerCase {
        $ast = (Get-HandlerAst -File $File).Ast
        $ast.ParamBlock | Should -BeNullOrEmpty
        $ast.BeginBlock | Should -BeNullOrEmpty
        $ast.ProcessBlock | Should -BeNullOrEmpty
        @($ast.UsingStatements).Count | Should -Be 0
        @($ast.EndBlock.Statements).Count | Should -BeGreaterThan 1
        foreach ($statement in @($ast.EndBlock.Statements)) { $statement | Should -BeOfType ([System.Management.Automation.Language.FunctionDefinitionAst]) }
    }

    It 'defines Test-<Pascal>Provenance and Remove-<Pascal>Resource of <File>, each with the parameters Ref and Context' -ForEach $script:HandlerCase {
        $ast = (Get-HandlerAst -File $File).Ast
        foreach ($name in @("Test-${Pascal}Provenance", "Remove-${Pascal}Resource")) {
            $function = @($ast.FindAll({ param($node) $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -ceq $name }, $false))
            $function.Count | Should -Be 1 -Because "the function $name"
            $parameter = @($function[0].Body.ParamBlock.Parameters | ForEach-Object { $_.Name.VariablePath.UserPath })
            $parameter | Should -Be @('Ref', 'Context')
        }
    }

    It 'is accepted by the file check of the executor (Test-RestoreCleanupHandlerFile of the stage-module framework) for <File>' -ForEach $script:HandlerCase {
        $accepted = & (Get-Module RestoreProvider) { param($path, $remove, $test) Test-RestoreCleanupHandlerFile -Path $path -RemoveName $remove -TestName $test } (Join-Path $script:CleanupDir $File) "Remove-${Pascal}Resource" "Test-${Pascal}Provenance"
        $accepted | Should -BeTrue
    }

    It 'holds no variable of the script or global scope in <File> (a dot-sourced file keeps none)' -ForEach $script:HandlerCase {
        $ast = (Get-HandlerAst -File $File).Ast
        $scoped = @($ast.FindAll({ param($node) $node -is [System.Management.Automation.Language.VariableExpressionAst] -and ($node.VariablePath.IsScript -or $node.VariablePath.IsGlobal -or $node.VariablePath.DriveName -ceq 'env') }, $true))
        $scoped.Count | Should -Be 0
        (Get-CommandAst -Ast $ast -Name 'Set-StrictMode').Count | Should -Be 0
    }

    It 'imports the REST module only inside a function, by the folder of the file, without -Force and without -Global, in <File>' -ForEach $script:HandlerCase {
        $ast = (Get-HandlerAst -File $File).Ast
        $import = Get-CommandAst -Ast $ast -Name 'Import-Module'
        $import.Count | Should -BeGreaterOrEqual 1
        foreach ($command in $import) {
            $parameter = @($command.CommandElements | Where-Object { $_ -is [System.Management.Automation.Language.CommandParameterAst] } | ForEach-Object { $_.ParameterName })
            $parameter | Should -Not -Contain 'Force'
            $parameter | Should -Not -Contain 'Global'
            $command.Extent.Text | Should -Match 'Join-Path \$PSScriptRoot ''\.\.'' ''\.\.'' ''\.\.'' ''lib'' ''AzureBackupRest\.psm1'''
            $inside = $false
            for ($parent = $command.Parent; $null -ne $parent; $parent = $parent.Parent) { if ($parent -is [System.Management.Automation.Language.FunctionDefinitionAst]) { $inside = $true } }
            $inside | Should -BeTrue
        }
    }

    It 'reads its api-version from Get-AzureBackupApiVersion -Family <Family> and writes no api-version or date literal in <File>' -ForEach $script:HandlerCase {
        $ast = (Get-HandlerAst -File $File).Ast
        $call = Get-CommandAst -Ast $ast -Name 'Get-AzureBackupApiVersion'
        $call.Count | Should -Be 1
        $call[0].Extent.Text | Should -BeExactly "Get-AzureBackupApiVersion -Family '$Family'"
        $constants = Get-StringConstant -Ast $ast
        foreach ($text in $constants) {
            $text | Should -Not -Match '(?i)api-version'
            $text | Should -Not -Match '[0-9]{4}-[0-9]{2}-[0-9]{2}'
        }
    }

    It 'sends its removal only through Invoke-CleanupDelete, once, in <File>: no removal verb, no Remove-Az command, no REST call of its own' -ForEach $script:HandlerCase {
        $ast = (Get-HandlerAst -File $File).Ast
        (Get-CommandAst -Ast $ast -Name 'Invoke-CleanupDelete').Count | Should -Be $DeleteCalls
        $verb = @(Get-StringConstant -Ast $ast | Where-Object { [string]::Equals($_, 'DELETE', [System.StringComparison]::OrdinalIgnoreCase) })
        $verb.Count | Should -Be 0
        $azure = @($ast.FindAll({ param($node) $node -is [System.Management.Automation.Language.CommandAst] -and "$($node.GetCommandName())" -match '(?i)^Remove-Az' }, $true))
        $azure.Count | Should -Be 0
        foreach ($name in @('Invoke-ScanAzRest', 'Invoke-AzureBackupRest', 'Invoke-TwinResourceRest', 'Invoke-RestMethod', 'Invoke-WebRequest', 'az', 'Remove-Item')) {
            (Get-CommandAst -Ast $ast -Name $name).Count | Should -Be 0 -Because "the command $name"
        }
        $text = [System.IO.File]::ReadAllText((Join-Path $script:CleanupDir $File))
        $text | Should -Not -Match '(?i)\bDELETE\b' -Because 'the word is not in the file, in a comment or in code'
    }
}

Describe 'vm and network-interface: proof by the run-id tag and one removal' {

    BeforeEach {
        $script:Context = New-RestoreTestContext -RunId $script:Run -SubscriptionId $script:Sub -TwinRg $script:TwinRg
        $script:Az = New-AzRestState
        [void](Set-AzRestRoutes -State $script:Az -Route @(@{ Method = '*'; Pattern = '.*'; Fail = @{ Status = 404; Code = 'ResourceNotFound' } }))
    }

    It 'removes <Name> that carries the tag of this run: one removal, of that id, with the api-version of the <Family> family, after one tags read' -ForEach $script:TagProofCase {
        $id = Get-ResourceId -Type $Type -Name $Resource
        [void](Set-AzRestRoutes -State $script:Az -Route (Get-RemovalRoute -Id $id))
        $ref = Add-RestoreCleanupRef -Context $script:Context -Kind $Kind -ResourceId $id
        $outcome = Invoke-RestoreCleanup -CleanupRefs @($ref) -Context $script:Context
        @($outcome.removed).Count | Should -Be 1
        @($outcome.failed).Count | Should -Be 0
        @($outcome.skipped).Count | Should -Be 0
        $outcome.removed[0].kind | Should -BeExactly $Kind
        $deletes = Get-Call -Az $script:Az -Method 'DELETE'
        $deletes.Count | Should -Be 1
        $deletes[0].Path | Should -BeExactly $id
        $deletes[0].ApiVersion | Should -BeExactly (Get-AzureBackupApiVersion -Family $Family)
        $tagRead = @($script:Az.Calls | Where-Object { $_.Method -ceq 'GET' -and $_.Path -ceq "$id/providers/Microsoft.Resources/tags/default" })
        $tagRead.Count | Should -Be 1
        $tagRead[0].ApiVersion | Should -BeExactly '2021-04-01'
        @($script:Az.Violations).Count | Should -Be 0
    }

    It 'does not remove <Name> when the proof is <Variant> (nothing is sent but the tags read)' -ForEach @(
        foreach ($case in $script:TagProofCase) { foreach ($variant in $script:NotProvenTagCase) { @{ Name = $case.Name; Kind = $case.Kind; Type = $case.Type; Resource = $case.Resource; Variant = $variant.Name; Tag = $variant.Tag } } }
    ) {
        $id = Get-ResourceId -Type $Type -Name $Resource
        [void](Set-AzRestRoutes -State $script:Az -Route (Get-RemovalRoute -Id $id -Tag $Tag))
        $ref = Add-RestoreCleanupRef -Context $script:Context -Kind $Kind -ResourceId $id
        $outcome = Invoke-RestoreCleanup -CleanupRefs @($ref) -Context $script:Context
        @($outcome.removed).Count | Should -Be 0
        @($outcome.failed).Count | Should -Be 1
        $outcome.failed[0].reason | Should -BeExactly 'not-proven'
        (Get-Call -Az $script:Az -Method 'DELETE').Count | Should -Be 0
    }

    It 'proves by the tag and not by the name: <Name> whose name holds the run id but whose tag is another run is not removed' -ForEach $script:TagProofCase {
        $id = Get-ResourceId -Type $Type -Name "$Resource-$script:Run"
        [void](Set-AzRestRoutes -State $script:Az -Route (Get-RemovalRoute -Id $id -Tag @{ drillId = 'dr-20261105-ffffffff' }))
        $ref = Add-RestoreCleanupRef -Context $script:Context -Kind $Kind -ResourceId $id
        $outcome = Invoke-RestoreCleanup -CleanupRefs @($ref) -Context $script:Context
        @($outcome.removed).Count | Should -Be 0
        $outcome.failed[0].reason | Should -BeExactly 'not-proven'
        (Get-Call -Az $script:Az -Method 'DELETE').Count | Should -Be 0
    }

    It 'skips <Name> that is already gone (the tags read answers 404): exists false, nothing removed' -ForEach $script:TagProofCase {
        $id = Get-ResourceId -Type $Type -Name $Resource
        $ref = Add-RestoreCleanupRef -Context $script:Context -Kind $Kind -ResourceId $id
        $outcome = Invoke-RestoreCleanup -CleanupRefs @($ref) -Context $script:Context
        @($outcome.skipped).Count | Should -Be 1
        $outcome.skipped[0].reason | Should -BeExactly 'not-found'
        (Get-Call -Az $script:Az -Method 'DELETE').Count | Should -Be 0
    }

    It 'does not remove a resource of another type under the kind <Kind>: the id of a disk is wrong-type and nothing is read or sent' -ForEach $script:TagProofCase {
        $id = Get-ResourceId -Type 'Microsoft.Compute/disks' -Name 'disk-1'
        [void](Set-AzRestRoutes -State $script:Az -Route (Get-RemovalRoute -Id $id))
        $ref = Add-RestoreCleanupRef -Context $script:Context -Kind $Kind -ResourceId $id
        $outcome = Invoke-RestoreCleanup -CleanupRefs @($ref) -Context $script:Context
        @($outcome.failed).Count | Should -Be 1
        $outcome.failed[0].reason | Should -BeExactly 'not-proven'
        $outcome.failed[0].detail | Should -BeExactly 'wrong-type'
        $script:Az.Calls.Count | Should -Be 0
    }

    It 'does not remove a child of <Name>: an extension under the id is wrong-type' -ForEach $script:TagProofCase {
        $id = (Get-ResourceId -Type $Type -Name $Resource) + '/extensions/ext1'
        $ref = Add-RestoreCleanupRef -Context $script:Context -Kind $Kind -ResourceId $id
        $outcome = Invoke-RestoreCleanup -CleanupRefs @($ref) -Context $script:Context
        @($outcome.removed).Count | Should -Be 0
        $outcome.failed[0].detail | Should -BeExactly 'wrong-type'
        $script:Az.Calls.Count | Should -Be 0
    }

    It 'throws the failure of a refused removal and never returns it: <Status> from the service is the closed reason <Reason> of <Name>' -ForEach @(
        foreach ($case in $script:TagProofCase) { foreach ($status in $script:ErrorStatusCase) { @{ Name = $case.Name; Kind = $case.Kind; Type = $case.Type; Resource = $case.Resource; Status = $status.Status; Reason = $status.Reason } } }
    ) {
        $id = Get-ResourceId -Type $Type -Name $Resource
        $escaped = [regex]::Escape($id)
        [void](Set-AzRestRoutes -State $script:Az -Route @(
                @{ Method = 'GET'; Pattern = "$escaped/providers/Microsoft\.Resources/tags/default`$"; Body = @{ properties = @{ tags = @{ drillId = $script:Run } } } }
                @{ Method = 'DELETE'; Pattern = "$escaped`$"; Fail = @{ Status = $Status; Code = 'Refused' } }
            ))
        $ref = Add-RestoreCleanupRef -Context $script:Context -Kind $Kind -ResourceId $id
        $outcome = Invoke-RestoreCleanup -CleanupRefs @($ref) -Context $script:Context
        @($outcome.removed).Count | Should -Be 0
        $outcome.failed[0].reason | Should -BeExactly $Reason
    }

    It 'answers the pinned envelopes of <Kind> when it is called directly: exists and proven are booleans and the removal answers state and reason' -ForEach $script:TagProofCase {
        . (Join-Path $script:CleanupDir "$Kind.ps1")
        $pascal = (@($Kind.Split('-') | ForEach-Object { $_.Substring(0, 1).ToUpperInvariant() + $_.Substring(1) })) -join ''
        $id = Get-ResourceId -Type $Type -Name $Resource
        [void](Set-AzRestRoutes -State $script:Az -Route (Get-RemovalRoute -Id $id))
        $ref = Add-RestoreCleanupRef -Context $script:Context -Kind $Kind -ResourceId $id
        $proof = & "Test-${pascal}Provenance" -Ref $ref -Context $script:Context
        $proof.exists | Should -BeOfType ([bool])
        $proof.proven | Should -BeOfType ([bool])
        $proof.exists | Should -BeTrue
        $proof.proven | Should -BeTrue
        $removal = & "Remove-${pascal}Resource" -Ref $ref -Context $script:Context
        $removal.state | Should -BeExactly 'removed'
        $removal.reason | Should -Match '^[a-z0-9][a-z0-9-]{0,63}$'
    }
}

Describe 'restored-disk-set: the scope-level ref of the disks that the Backup service names' {

    BeforeEach {
        $script:Context = New-RestoreTestContext -RunId $script:Run -SubscriptionId $script:Sub -TwinRg $script:TwinRg
        $script:Az = New-AzRestState
        [void](Set-AzRestRoutes -State $script:Az -Route @(@{ Method = '*'; Pattern = '.*'; Fail = @{ Status = 404; Code = 'ResourceNotFound' } }))
    }

    It 'with no jobId (the response of the restore request was lost) proves nothing: exists false, nothing is read and nothing is removed' {
        $disk = @((New-DiskBody -Name 'disk-os' -Tag @{ drillId = $script:Run }))
        [void](Set-AzRestRoutes -State $script:Az -Route (Get-DiskSetRoute -Disk $disk -ListedName @('disk-os')))
        $ref = New-DiskSetRef -Context $script:Context -Proof @{ requestedAt = $script:RequestedAt; vaultId = $script:VaultId }
        $outcome = Invoke-RestoreCleanup -CleanupRefs @($ref) -Context $script:Context
        @($outcome.removed).Count | Should -Be 0
        @($outcome.failed).Count | Should -Be 0
        @($outcome.skipped).Count | Should -Be 1
        $outcome.skipped[0].reason | Should -BeExactly 'no-job-id'
        $script:Az.Calls.Count | Should -Be 0
    }

    It 'with no jobId the removal itself deletes nothing and answers skipped when it is called directly' {
        . (Join-Path $script:CleanupDir 'restored-disk-set.ps1')
        $disk = @((New-DiskBody -Name 'disk-os' -Tag @{ drillId = $script:Run }))
        [void](Set-AzRestRoutes -State $script:Az -Route (Get-DiskSetRoute -Disk $disk -ListedName @('disk-os')))
        $ref = New-DiskSetRef -Context $script:Context -Proof @{ requestedAt = $script:RequestedAt; vaultId = $script:VaultId }
        $proof = Test-RestoredDiskSetProvenance -Ref $ref -Context $script:Context
        $proof.exists | Should -BeFalse
        $proof.proven | Should -BeFalse
        $removal = Remove-RestoredDiskSetResource -Ref $ref -Context $script:Context
        $removal.state | Should -BeExactly 'skipped'
        $removal.reason | Should -BeExactly 'no-job-id'
        $script:Az.Calls.Count | Should -Be 0
    }

    It 'with a jobId removes the disk that the job lists, once, by its id, with the Disk api-version, after reading the job in the vault of the proof' {
        $disk = @((New-DiskBody -Name 'disk-os'))
        [void](Set-AzRestRoutes -State $script:Az -Route (Get-DiskSetRoute -Disk $disk -ListedName @('disk-os')))
        $ref = New-DiskSetRef -Context $script:Context
        $outcome = Invoke-RestoreCleanup -CleanupRefs @($ref) -Context $script:Context
        @($outcome.removed).Count | Should -Be 1
        $outcome.removed[0].kind | Should -BeExactly 'restored-disk-set'
        $deletes = Get-Call -Az $script:Az -Method 'DELETE'
        $deletes.Count | Should -Be 1
        $deletes[0].Path | Should -BeExactly (Get-ResourceId -Type 'Microsoft.Compute/disks' -Name 'disk-os')
        $deletes[0].ApiVersion | Should -BeExactly (Get-AzureBackupApiVersion -Family 'Disk')
        $job = @($script:Az.Calls | Where-Object { $_.Method -ceq 'GET' -and $_.Path -ceq "$script:VaultId/backupJobs/job1" })
        $job.Count | Should -Be 1
        $job[0].ApiVersion | Should -BeExactly (Get-AzureBackupApiVersion -Family 'RecoveryServicesBackup')
        @($script:Az.Violations).Count | Should -Be 0
    }

    It 'removes one disk per call of the removal verb and no other resource: two listed disks and a bystander give exactly two removals' {
        $disk = @(
            (New-DiskBody -Name 'disk-os')
            (New-DiskBody -Name 'disk-data-0')
            (New-DiskBody -Name 'disk-bystander' -Tag @{ drillId = 'dr-20261105-ffffffff' })
        )
        [void](Set-AzRestRoutes -State $script:Az -Route (Get-DiskSetRoute -Disk $disk -ListedName @('disk-os', 'disk-data-0')))
        $ref = New-DiskSetRef -Context $script:Context
        $outcome = Invoke-RestoreCleanup -CleanupRefs @($ref) -Context $script:Context
        @($outcome.removed).Count | Should -Be 1
        $path = @($script:Az.Calls | Where-Object { $_.Method -ceq 'DELETE' } | ForEach-Object { $_.Path } | Sort-Object)
        $path | Should -Be @((Get-ResourceId -Type 'Microsoft.Compute/disks' -Name 'disk-data-0'), (Get-ResourceId -Type 'Microsoft.Compute/disks' -Name 'disk-os'))
    }

    It 'removes a disk that carries the tag of this run when the job does not list it' {
        $disk = @((New-DiskBody -Name 'disk-tagged' -Tag @{ drillId = $script:Run }))
        [void](Set-AzRestRoutes -State $script:Az -Route (Get-DiskSetRoute -Disk $disk))
        $ref = New-DiskSetRef -Context $script:Context
        $outcome = Invoke-RestoreCleanup -CleanupRefs @($ref) -Context $script:Context
        @($outcome.removed).Count | Should -Be 1
        (Get-Call -Az $script:Az -Method 'DELETE').Count | Should -Be 1
    }

    It 'never removes a disk that was created before requestedAt, listed and tagged as it is' {
        $disk = @((New-DiskBody -Name 'disk-old' -Created '2026-11-10T11:59:59.0000000Z' -Tag @{ drillId = $script:Run }))
        [void](Set-AzRestRoutes -State $script:Az -Route (Get-DiskSetRoute -Disk $disk -ListedName @('disk-old')))
        $ref = New-DiskSetRef -Context $script:Context
        $outcome = Invoke-RestoreCleanup -CleanupRefs @($ref) -Context $script:Context
        @($outcome.removed).Count | Should -Be 0
        $outcome.skipped[0].reason | Should -BeExactly 'nothing-to-remove'
        (Get-Call -Az $script:Az -Method 'DELETE').Count | Should -Be 0
    }

    It 'compares the creation time with requestedAt to the tick: a disk created at requestedAt goes, one created a tick before stays' {
        $disk = @(
            (New-DiskBody -Name 'disk-at' -Created '2026-11-10T12:00:00.5000000Z')
            (New-DiskBody -Name 'disk-before' -Created '2026-11-10T12:00:00.4999999Z')
        )
        [void](Set-AzRestRoutes -State $script:Az -Route (Get-DiskSetRoute -Disk $disk -ListedName @('disk-at', 'disk-before')))
        $ref = New-DiskSetRef -Context $script:Context
        [void](Invoke-RestoreCleanup -CleanupRefs @($ref) -Context $script:Context)
        $path = @($script:Az.Calls | Where-Object { $_.Method -ceq 'DELETE' } | ForEach-Object { $_.Path })
        $path | Should -Be @((Get-ResourceId -Type 'Microsoft.Compute/disks' -Name 'disk-at'))
    }

    It 'never removes a disk of another run or an untagged disk that the job does not list' {
        $disk = @(
            (New-DiskBody -Name 'disk-other-run' -Tag @{ drillId = 'dr-20261105-ffffffff' })
            (New-DiskBody -Name 'disk-untagged')
            (New-DiskBody -Name 'disk-name-holds-run' -Tag @{})
        )
        [void](Set-AzRestRoutes -State $script:Az -Route (Get-DiskSetRoute -Disk $disk))
        $ref = New-DiskSetRef -Context $script:Context
        $outcome = Invoke-RestoreCleanup -CleanupRefs @($ref) -Context $script:Context
        @($outcome.removed).Count | Should -Be 0
        (Get-Call -Az $script:Az -Method 'DELETE').Count | Should -Be 0
    }

    It 'never removes a disk whose managedBy is set: the ref is skipped with the reason disk-attached and nothing is sent' {
        $disk = @((New-DiskBody -Name 'disk-attached' -ManagedBy (Get-ResourceId -Type 'Microsoft.Compute/virtualMachines' -Name 'vm-restored-1') -Tag @{ drillId = $script:Run }))
        [void](Set-AzRestRoutes -State $script:Az -Route (Get-DiskSetRoute -Disk $disk -ListedName @('disk-attached')))
        $ref = New-DiskSetRef -Context $script:Context
        $outcome = Invoke-RestoreCleanup -CleanupRefs @($ref) -Context $script:Context
        @($outcome.removed).Count | Should -Be 0
        @($outcome.skipped).Count | Should -Be 1
        $outcome.skipped[0].reason | Should -BeExactly 'disk-attached'
        (Get-Call -Az $script:Az -Method 'DELETE').Count | Should -Be 0
    }

    It 'removes the free disk and fails the ref when another disk is still attached (an error is thrown, so the ref stays for another attempt), and never removes the attached one' {
        $disk = @(
            (New-DiskBody -Name 'disk-attached' -ManagedBy (Get-ResourceId -Type 'Microsoft.Compute/virtualMachines' -Name 'vm-restored-1'))
            (New-DiskBody -Name 'disk-free')
        )
        [void](Set-AzRestRoutes -State $script:Az -Route (Get-DiskSetRoute -Disk $disk -ListedName @('disk-attached', 'disk-free')))
        $ref = New-DiskSetRef -Context $script:Context
        $outcome = Invoke-RestoreCleanup -CleanupRefs @($ref) -Context $script:Context
        @($outcome.removed).Count | Should -Be 0
        @($outcome.failed).Count | Should -Be 1
        $outcome.failed[0].reason | Should -BeExactly 'handler-error'
        $path = @($script:Az.Calls | Where-Object { $_.Method -ceq 'DELETE' } | ForEach-Object { $_.Path })
        $path | Should -Be @((Get-ResourceId -Type 'Microsoft.Compute/disks' -Name 'disk-free'))
    }

    It 'skips the ref with nothing to remove when the job lists no disk and none carries the tag' {
        [void](Set-AzRestRoutes -State $script:Az -Route (Get-DiskSetRoute -Disk @()))
        $ref = New-DiskSetRef -Context $script:Context
        $outcome = Invoke-RestoreCleanup -CleanupRefs @($ref) -Context $script:Context
        @($outcome.skipped).Count | Should -Be 1
        $outcome.skipped[0].reason | Should -BeExactly 'nothing-to-remove'
        (Get-Call -Az $script:Az -Method 'DELETE').Count | Should -Be 0
    }

    It 'does not prove a ref whose proof is unusable (<Name>) and sends nothing' -ForEach $script:BadProofCase {
        $given = @{}
        foreach ($key in $Proof.Keys) { $given[$key] = $Proof[$key] }
        if ($given.ContainsKey('vaultId') -and $given['vaultId'] -ceq 'V') { $given['vaultId'] = $script:VaultId }
        $ref = New-DiskSetRef -Context $script:Context -Proof $given
        $outcome = Invoke-RestoreCleanup -CleanupRefs @($ref) -Context $script:Context
        @($outcome.removed).Count | Should -Be 0
        if ($Reason -ceq 'no-job-id') { $outcome.skipped[0].reason | Should -BeExactly 'no-job-id' }
        else {
            $outcome.failed[0].reason | Should -BeExactly 'not-proven'
            $outcome.failed[0].detail | Should -BeExactly 'proof-invalid'
        }
        $script:Az.Calls.Count | Should -Be 0
    }

    It 'does not prove a ref for another group than the twin group: wrong-scope, and nothing is sent' {
        $other = "/subscriptions/$script:Sub/resourceGroups/rg-forge-dt-other"
        $ref = New-DiskSetRef -Context $script:Context -Id $other
        $outcome = Invoke-RestoreCleanup -CleanupRefs @($ref) -Context $script:Context
        @($outcome.removed).Count | Should -Be 0
        $outcome.failed[0].detail | Should -BeExactly 'wrong-scope'
        $script:Az.Calls.Count | Should -Be 0
    }

    It 'answers the pinned envelopes when it is called directly: exists and proven are booleans, the removal answers state and reason' {
        . (Join-Path $script:CleanupDir 'restored-disk-set.ps1')
        $disk = @((New-DiskBody -Name 'disk-os'))
        [void](Set-AzRestRoutes -State $script:Az -Route (Get-DiskSetRoute -Disk $disk -ListedName @('disk-os')))
        $ref = New-DiskSetRef -Context $script:Context
        $proof = Test-RestoredDiskSetProvenance -Ref $ref -Context $script:Context
        $proof.exists | Should -BeOfType ([bool])
        $proof.proven | Should -BeOfType ([bool])
        $proof.exists | Should -BeTrue
        $proof.proven | Should -BeTrue
        $removal = Remove-RestoredDiskSetResource -Ref $ref -Context $script:Context
        $removal.state | Should -BeExactly 'removed'
        $removal.reason | Should -Match '^[a-z0-9][a-z0-9-]{0,63}$'
    }

    It 'throws, and does not return, when the removal of a disk is refused' {
        $disk = @((New-DiskBody -Name 'disk-os'))
        $routes = Get-DiskSetRoute -Disk $disk -ListedName @('disk-os')
        $routes = @($routes | Where-Object { $_.Method -cne 'DELETE' }) + @(@{ Method = 'DELETE'; Pattern = ([regex]::Escape($disk[0].id) + '$'); Fail = @{ Status = 403; Code = 'Refused' } })
        [void](Set-AzRestRoutes -State $script:Az -Route @($routes | ForEach-Object { $_ }))
        $ref = New-DiskSetRef -Context $script:Context
        $outcome = Invoke-RestoreCleanup -CleanupRefs @($ref) -Context $script:Context
        @($outcome.removed).Count | Should -Be 0
        $outcome.failed[0].reason | Should -BeExactly 'authorization-failed'
    }
}

Describe 'a handler that runs with no lib loaded ($PSScriptRoot of a function of a dot-sourced file is the folder of the file)' {

    It 'removes a vm, a network-interface and the disks of a disk set from a session that has only RestoreProvider and a working directory elsewhere' {
        $script:ChildScript = @'
param([Parameter(Mandatory)][string]$RepoRoot, [Parameter(Mandatory)][string]$OutputPath)
$ErrorActionPreference = 'Stop'
$result = [ordered]@{ Error = ''; Removed = -1; Failed = -1; Skipped = -1; LibBefore = -1; Deletes = -1; Reasons = '' }
try {
    $sub = '00000000-0000-0000-0000-000000000003'
    $run = 'dr-20261105-0a1b2c3d'
    $group = "/subscriptions/$sub/resourceGroups/rg-forge-dt-test"
    $vault = "/subscriptions/$sub/resourceGroups/rg-vault/providers/Microsoft.RecoveryServices/vaults/rsv-test-01"
    $vm = "$group/providers/Microsoft.Compute/virtualMachines/vm1"
    $nic = "$group/providers/Microsoft.Network/networkInterfaces/nic1"
    $disk = "$group/providers/Microsoft.Compute/disks/disk1"
    $global:ChildState = @{ Deleted = [System.Collections.Generic.List[string]]::new(); Gone = [System.Collections.Generic.HashSet[string]]::new(); Run = $run; Group = $group; Vault = $vault; Disk = $disk }
    function global:az {
        $a = @($args | ForEach-Object { "$_" })
        $method = $a[$a.IndexOf('--method') + 1]
        $url = $a[$a.IndexOf('--url') + 1]
        $path = $url.Split('?')[0]
        $state = $global:ChildState
        $global:LASTEXITCODE = 0
        if ($state.Gone.Contains($path)) { $global:LASTEXITCODE = 1; return 'ERROR: Not Found({"error":{"code":"ResourceNotFound","message":"gone"}})' }
        if ($method -eq 'delete') { [void]$state.Deleted.Add($path); [void]$state.Gone.Add($path); return }
        if ($path.EndsWith('/providers/Microsoft.Resources/tags/default')) { return (@{ properties = @{ tags = @{ drillId = $state.Run } } } | ConvertTo-Json -Depth 6 -Compress) }
        if ($path -eq "$($state.Vault)/backupJobs/job1") { return (@{ properties = @{ operation = 'Restore'; status = 'Completed'; extendedInfo = @{ propertyBag = @{ d = $state.Disk } } } } | ConvertTo-Json -Depth 8 -Compress) }
        if ($path -eq "$($state.Group)/providers/Microsoft.Compute/disks") { return (@{ value = @(@{ id = $state.Disk; name = 'disk1'; tags = @{}; properties = @{ timeCreated = '2026-11-10T12:30:00.0000000Z' } }) } | ConvertTo-Json -Depth 8 -Compress) }
        $global:LASTEXITCODE = 1
        return 'ERROR: Not Found({"error":{"code":"ResourceNotFound","message":"unknown"}})'
    }
    Import-Module (Join-Path $RepoRoot 'src' 'scripts' 'dr-pipeline' 'lib' 'RestoreProvider.psm1') -ErrorAction Stop
    $result.LibBefore = @(Get-Command -Name Get-AzureBackupApiVersion -ErrorAction SilentlyContinue).Count
    Set-Location -LiteralPath ([System.IO.Path]::GetTempPath())
    & (Get-Module RestoreProvider) { $script:CleanupDeleteTiming = @{ PollSeconds = 0; DefaultBudgetSeconds = 30 } }
    Import-Module (Join-Path $RepoRoot 'src' 'scripts' 'dr-pipeline' 'lib' 'StageOrchestrator.psm1') -ErrorAction Stop
    $stage1 = [pscustomobject]@{ data = [pscustomobject]@{ twin = [pscustomobject]@{ vnetId = "$group/providers/Microsoft.Network/virtualNetworks/vnet1" } } }
    $context = New-StageContext -Stage restore -RunId $run -SubscriptionId $sub -Region westus -SourceCellRg rg-forge-cell-src -TwinRg rg-forge-dt-test -CellType validation-twin -ArtifactsDir (Join-Path ([System.IO.Path]::GetTempPath()) 'child-artifacts') -Stage1Result $stage1
    $refs = @(
        (Add-RestoreCleanupRef -Context $context -Kind 'vm' -ResourceId $vm)
        (Add-RestoreCleanupRef -Context $context -Kind 'network-interface' -ResourceId $nic)
        (Add-RestoreCleanupRef -Context $context -Kind 'restored-disk-set' -ResourceId $group -Proof @{ requestedAt = '2026-11-10T12:00:00.0000000Z'; vaultId = $vault; jobId = 'job1' })
    )
    $outcome = Invoke-RestoreCleanup -CleanupRefs $refs -Context $context
    $result.Removed = @($outcome.removed).Count
    $result.Failed = @($outcome.failed).Count
    $result.Skipped = @($outcome.skipped).Count
    $result.Deletes = $global:ChildState.Deleted.Count
    $result.Reasons = (@($outcome.failed) | ForEach-Object { "$($_.kind):$($_.reason):$($_.detail)" }) -join ';'
}
catch { $result.Error = [string]$_.Exception.Message }
[System.IO.File]::WriteAllText($OutputPath, (ConvertTo-Json -InputObject $result), [System.Text.UTF8Encoding]::new($false))
'@
        $scriptPath = Join-Path $TestDrive 'child-handlers.ps1'
        $outputPath = Join-Path $TestDrive 'child-handlers.json'
        [System.IO.File]::WriteAllText($scriptPath, $script:ChildScript, [System.Text.UTF8Encoding]::new($false))
        $pwsh = (Get-Process -Id $PID).Path
        $output = @(& $pwsh -NoProfile -File $scriptPath -RepoRoot $script:RepoRoot -OutputPath $outputPath 2>&1)
        Test-Path -LiteralPath $outputPath | Should -BeTrue -Because "the child wrote no result: $($output -join ' | ')"
        $child = Get-Content -LiteralPath $outputPath -Raw | ConvertFrom-Json
        $child.Error | Should -BeExactly ''
        $child.LibBefore | Should -Be 0 -Because 'a session with no REST module loaded is the case that hides a missing import'
        $child.Failed | Should -Be 0 -Because $child.Reasons
        $child.Removed | Should -Be 3
        $child.Deletes | Should -Be 3
    }
}
