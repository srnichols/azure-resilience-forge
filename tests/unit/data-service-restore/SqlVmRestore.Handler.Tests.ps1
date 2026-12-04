#Requires -Version 7.4
#Requires -Modules Pester

# The tests of the cleanup handler of the kind sql-vm-database (src/scripts/dr-pipeline/stage-modules/restore/cleanup/sql-vm-database.ps1),
# the handler of sql-vm-restore. The tests of the provider itself and of its descriptor are not part of this repository yet.
#
# A database or the files that Azure Backup restores inside a twin VM cannot carry a tag and have no delete call of their own: the handler never deletes.
# Test-SqlVmDatabaseProvenance proves a ref by group membership plus the name or path that this run chose (the twin's VMs carry no drillId, so
# no tag is read), and Remove-SqlVmDatabaseResource answers skipped / removed-with-parent and makes no call at all. Every case runs through the REAL
# Invoke-RestoreCleanup of the stage-module framework, with -Confirm:$false, from an unrelated working directory over a strict fake of az that has no route at all: any call
# that a handler makes is a violation and a failed case. Nothing reaches Azure.
#
# What a title calls "the chosen name" is <source>_forge_<the first 10 lower-case hex digits of the SHA-256 of the run id>; what it
# calls "the chosen path" is options.filesPath of the manifest of the run.

BeforeDiscovery {
    $zeroWidth = [string][char]0x200B
    $softHyphen = [string][char]0x00AD
    $run = 'dr-20261107-0a1b2c3d'
    $hashBytes = [System.Security.Cryptography.SHA256]::HashData([System.Text.Encoding]::UTF8.GetBytes($run))
    $runHash = [System.Convert]::ToHexString($hashBytes).ToLowerInvariant().Substring(0, 10)
    $otherBytes = [System.Security.Cryptography.SHA256]::HashData([System.Text.Encoding]::UTF8.GetBytes('dr-20261107-ffffffff'))
    $otherHash = [System.Convert]::ToHexString($otherBytes).ToLowerInvariant().Substring(0, 10)

    $script:ProvenNameCases = @(
        @{ Why = 'a plain source name'; DatabaseName = "adventureworks_forge_$runHash" }
        @{ Why = 'a system database name (msdb restores only under a different name)'; DatabaseName = "msdb_forge_$runHash" }
        @{ Why = 'a source name with digits and underscores'; DatabaseName = "Sales_2019_db_forge_$runHash" }
        @{ Why = 'the longest source part of 111 characters'; DatabaseName = (('a' * 111) + "_forge_$runHash") }
        @{ Why = 'a single character source part'; DatabaseName = "x_forge_$runHash" }
    )
    $script:UnprovenNameCases = @(
        @{ Why = 'the source name itself, without the suffix'; DatabaseName = 'adventureworks' }
        @{ Why = 'the suffix without the hash'; DatabaseName = 'adventureworks_forge_' }
        @{ Why = 'the hash of another run'; DatabaseName = "adventureworks_forge_$otherHash" }
        @{ Why = 'the hash in upper case'; DatabaseName = ('adventureworks_forge_' + $runHash.ToUpperInvariant()) }
        @{ Why = 'one character after the hash'; DatabaseName = "adventureworks_forge_${runHash}x" }
        @{ Why = 'the hash cut by one character'; DatabaseName = ('adventureworks_forge_' + $runHash.Substring(0, 9)) }
        @{ Why = 'a zero-width space (U+200B) after the hash'; DatabaseName = ("adventureworks_forge_$runHash" + $zeroWidth) }
        @{ Why = 'a soft hyphen (U+00AD) inside the hash'; DatabaseName = ('adventureworks_forge_' + $runHash.Substring(0, 5) + $softHyphen + $runHash.Substring(5)) }
        @{ Why = 'a line feed after the hash'; DatabaseName = ("adventureworks_forge_$runHash" + "`n") }
        @{ Why = 'a space in the source part'; DatabaseName = "adventure works_forge_$runHash" }
        @{ Why = 'no source part'; DatabaseName = "_forge_$runHash" }
        @{ Why = 'a source part of 112 characters'; DatabaseName = (('a' * 112) + "_forge_$runHash") }
        @{ Why = 'the marker in upper case'; DatabaseName = "adventureworks_FORGE_$runHash" }
        @{ Why = 'a dash for the underscore of the marker'; DatabaseName = "adventureworks-forge_$runHash" }
        @{ Why = 'an empty name'; DatabaseName = '' }
    )
    $script:UnprovenPathCases = @(
        @{ Why = 'the path in another letter case'; Path = 'd:\forge-restore' }
        @{ Why = 'the path with a trailing backslash'; Path = 'D:\forge-restore\' }
        @{ Why = 'another path'; Path = 'D:\other-folder' }
        @{ Why = 'a zero-width space after the path'; Path = ('D:\forge-restore' + $zeroWidth) }
        @{ Why = 'a line feed after the path'; Path = ("D:\forge-restore" + "`n") }
        @{ Why = 'an empty path'; Path = '' }
    )
}

BeforeAll {
    . (Join-Path $PSScriptRoot '..' '..' 'data-service-restore' '_common.ps1')
    $script:RepoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..' '..' '..')).Path
    $script:Lib = Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'lib'
    $script:HandlerPath = Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'stage-modules' 'restore' 'cleanup' 'sql-vm-database.ps1'
    $script:ModuleState = Get-DataRestoreModuleState
    $script:NoAzure = Enter-OfflineEnvironment
    $script:ExitCodeBefore = Get-DataRestoreExitCodeState
    foreach ($name in 'ScanEngine.Common', 'ScanQuery', 'StageOrchestrator', 'RestoreProvider', 'ForgeRunTag') { Import-Module (Join-Path $script:Lib "$name.psm1") -ErrorAction Stop }

    $script:Sub = '00000000-0000-0000-0000-000000000000'
    $script:Run = 'dr-20261107-0a1b2c3d'
    $script:OtherRun = 'dr-20261107-ffffffff'
    $script:TwinRg = "rg-forge-vtwin-$script:Run"
    $script:SourceCellRg = 'rg-forge-cell-src'
    $script:ProductionRg = 'rg-prod-app'
    $script:FilesPath = 'D:\forge-restore'
    $hashBytes = [System.Security.Cryptography.SHA256]::HashData([System.Text.Encoding]::UTF8.GetBytes($script:Run))
    $script:RunHash = [System.Convert]::ToHexString($hashBytes).ToLowerInvariant().Substring(0, 10)
    $script:ChosenName = "adventureworks_forge_$script:RunHash"

    function Get-Failure {
        param([Parameter(Mandatory)][scriptblock]$Script)
        try { [void](& $Script) }
        catch { return $_ }
        $null
    }

    function New-HandlerContext {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'A helper of a test: it builds an object in memory.')]
        param([hashtable]$Option = @{ filesPath = $script:FilesPath }, [string]$RunId = $script:Run)
        New-DataRestoreTestContext -ArtifactsDir (Join-Path $TestDrive 'artifacts') -RunId $RunId -Option $Option
    }

    function Get-VmId {
        param([string]$Group = $script:TwinRg, [string]$Name = 'vm-twin-sql', [string]$Subscription = $script:Sub)
        "/subscriptions/$Subscription/resourceGroups/$Group/providers/Microsoft.Compute/virtualMachines/$Name"
    }

    # A ref of the kind sql-vm-database as Add-RestoreCleanupRef writes it: kind, resourceId, createdByRunId, and the flat proof properties.
    function New-VmRef {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'A helper of a test: it builds an object in memory.')]
        param([string]$Id = (Get-VmId), [hashtable]$Proof = @{ databaseName = $script:ChosenName }, [string]$RunId = $script:Run, [string]$Kind = 'sql-vm-database')
        $ref = [ordered]@{ kind = $Kind; resourceId = $Id; createdByRunId = $RunId }
        foreach ($key in @($Proof.Keys | Sort-Object)) { $ref[$key] = $Proof[$key] }
        [pscustomobject]$ref
    }

    # The real executor, with the confirmation that the driver passes, from a working directory that holds no handler.
    function Invoke-HandlerCleanup {
        param([Parameter(Mandatory)][pscustomobject]$Ref, [Parameter(Mandatory)][pscustomobject]$Context, [switch]$Preview)
        Push-Location -LiteralPath $TestDrive
        try {
            if ($Preview) { Invoke-RestoreCleanup -CleanupRefs @($Ref) -Context $Context -WhatIf }
            else { Invoke-RestoreCleanup -CleanupRefs @($Ref) -Context $Context -Confirm:$false }
        }
        finally { Pop-Location }
    }

    function Get-HandlerAst {
        $tokens = $null
        $errors = $null
        $tree = [System.Management.Automation.Language.Parser]::ParseFile($script:HandlerPath, [ref]$tokens, [ref]$errors)
        [pscustomobject]@{ Tree = $tree; Tokens = $tokens; Errors = @($errors) }
    }
}

AfterAll {
    Restore-DataRestoreExitCodeState -State $script:ExitCodeBefore
    Exit-OfflineEnvironment -State $script:NoAzure
    Remove-DataRestoreModuleSince -State $script:ModuleState
}

Describe 'the handler sql-vm-database proves a twin VM by group membership plus the chosen name or path (no tag is read)' {

    BeforeEach {
        # A fake of az with no route at all: a call of any kind is a violation, and the log shows what a case sent.
        $script:Fake = New-DataRestoreMock
    }

    It 'skips a database ref of a VM in this run''s twin group as removed-with-parent, and makes no call: <Why>' -ForEach $script:ProvenNameCases {
        $outcome = Invoke-HandlerCleanup -Ref (New-VmRef -Proof @{ databaseName = $DatabaseName }) -Context (New-HandlerContext)
        @($outcome.failed).Count | Should -Be 0
        @($outcome.removed).Count | Should -Be 0
        @($outcome.wouldRemove).Count | Should -Be 0
        @($outcome.skipped).Count | Should -Be 1
        $outcome.skipped[0].kind | Should -BeExactly 'sql-vm-database'
        $outcome.skipped[0].reason | Should -BeExactly 'removed-with-parent'
        @(Get-DataRestoreCallLog -Mock $script:Fake).Count | Should -Be 0
        $script:Fake.Violations.Count | Should -Be 0
    }

    It 'skips a files ref whose path is the one that this run chose (options.filesPath of its manifest) as removed-with-parent' {
        $outcome = Invoke-HandlerCleanup -Ref (New-VmRef -Proof @{ path = $script:FilesPath }) -Context (New-HandlerContext)
        @($outcome.failed).Count | Should -Be 0
        @($outcome.skipped).Count | Should -Be 1
        $outcome.skipped[0].reason | Should -BeExactly 'removed-with-parent'
        @(Get-DataRestoreCallLog -Mock $script:Fake).Count | Should -Be 0
    }

    It 'applies the proof of group membership plus the chosen name: the verdict is proven with no reason, and no tag is read because the twin''s VMs carry no drillId' {
        . $script:HandlerPath
        $verdict = Test-SqlVmDatabaseProvenance -Ref (New-VmRef) -Context (New-HandlerContext)
        @($verdict).Count | Should -Be 1
        $verdict.exists | Should -BeTrue
        $verdict.proven | Should -BeTrue
        $verdict.reason | Should -BeNullOrEmpty
        @(Get-DataRestoreCallLog -Mock $script:Fake).Count | Should -Be 0
    }

    It 'proves a VM id written in another letter case, as Azure compares ids (the group, the subscription and the words of the id)' {
        $id = "/SUBSCRIPTIONS/$script:Sub/RESOURCEGROUPS/$($script:TwinRg.ToUpperInvariant())/PROVIDERS/MICROSOFT.COMPUTE/VIRTUALMACHINES/VM-TWIN-SQL"
        $outcome = Invoke-HandlerCleanup -Ref (New-VmRef -Id $id) -Context (New-HandlerContext)
        @($outcome.failed).Count | Should -Be 0
        @($outcome.skipped).Count | Should -Be 1
        $outcome.skipped[0].reason | Should -BeExactly 'removed-with-parent'
    }

    It 'keeps the jobId and every other proof property of the ref: a ref that holds a jobId is proven the same way' {
        $ref = New-VmRef -Proof @{ databaseName = $script:ChosenName; jobId = 'job-1'; requestedAt = '2026-11-07T10:00:00Z' }
        $outcome = Invoke-HandlerCleanup -Ref $ref -Context (New-HandlerContext)
        @($outcome.failed).Count | Should -Be 0
        $outcome.skipped[0].reason | Should -BeExactly 'removed-with-parent'
        $ref.jobId | Should -BeExactly 'job-1'
        $ref.databaseName | Should -BeExactly $script:ChosenName
    }

    It 'gives the same answer on a second pass over the same ref (every pass is skipped, none removes anything)' {
        $ref = New-VmRef
        $context = New-HandlerContext
        $first = Invoke-HandlerCleanup -Ref $ref -Context $context
        $second = Invoke-HandlerCleanup -Ref $ref -Context $context
        @($first.skipped).Count | Should -Be 1
        @($second.skipped).Count | Should -Be 1
        $second.skipped[0].reason | Should -BeExactly 'removed-with-parent'
        @(Get-DataRestoreCallLog -Mock $script:Fake).Count | Should -Be 0
    }

    It 'lists a proven ref in wouldRemove under -WhatIf and never calls Remove-: nothing is skipped and nothing is sent' {
        $outcome = Invoke-HandlerCleanup -Ref (New-VmRef) -Context (New-HandlerContext) -Preview
        @($outcome.wouldRemove).Count | Should -Be 1
        $outcome.wouldRemove[0].kind | Should -BeExactly 'sql-vm-database'
        @($outcome.skipped).Count | Should -Be 0
        @($outcome.failed).Count | Should -Be 0
        @(Get-DataRestoreCallLog -Mock $script:Fake).Count | Should -Be 0
    }
}

Describe 'the handler sql-vm-database refuses to prove what this run did not choose, and the executor reports it in failed[], never as skipped' {

    BeforeEach {
        $script:Fake = New-DataRestoreMock
    }

    It 'reports a name that this run did not choose as not-proven with the reason name-not-chosen: <Why>' -ForEach $script:UnprovenNameCases {
        $outcome = Invoke-HandlerCleanup -Ref (New-VmRef -Proof @{ databaseName = $DatabaseName }) -Context (New-HandlerContext)
        @($outcome.skipped).Count | Should -Be 0
        @($outcome.removed).Count | Should -Be 0
        @($outcome.failed).Count | Should -Be 1
        $outcome.failed[0].reason | Should -BeExactly 'not-proven'
        $outcome.failed[0].detail | Should -BeExactly 'name-not-chosen'
        @(Get-DataRestoreCallLog -Mock $script:Fake).Count | Should -Be 0
    }

    It 'reports a path that this run did not choose as not-proven with the reason path-not-chosen: <Why>' -ForEach $script:UnprovenPathCases {
        $outcome = Invoke-HandlerCleanup -Ref (New-VmRef -Proof @{ path = $Path }) -Context (New-HandlerContext)
        @($outcome.skipped).Count | Should -Be 0
        @($outcome.failed).Count | Should -Be 1
        $outcome.failed[0].reason | Should -BeExactly 'not-proven'
        $outcome.failed[0].detail | Should -BeExactly 'path-not-chosen'
    }

    It 'reports a path as not chosen when the manifest of the run names no filesPath, whatever the ref holds' {
        $outcome = Invoke-HandlerCleanup -Ref (New-VmRef -Proof @{ path = $script:FilesPath }) -Context (New-HandlerContext -Option @{})
        @($outcome.failed).Count | Should -Be 1
        $outcome.failed[0].detail | Should -BeExactly 'path-not-chosen'
    }

    It 'reports a ref that holds neither a name nor a path as no-proof' {
        $outcome = Invoke-HandlerCleanup -Ref (New-VmRef -Proof @{}) -Context (New-HandlerContext)
        @($outcome.failed).Count | Should -Be 1
        $outcome.failed[0].detail | Should -BeExactly 'no-proof'
    }

    It 'reports a ref that holds a name and a path as ambiguous-proof, although both are the ones that this run chose' {
        $outcome = Invoke-HandlerCleanup -Ref (New-VmRef -Proof @{ databaseName = $script:ChosenName; path = $script:FilesPath }) -Context (New-HandlerContext)
        @($outcome.failed).Count | Should -Be 1
        $outcome.failed[0].detail | Should -BeExactly 'ambiguous-proof'
    }

    It 'reports a name or a path that is not a text as not chosen: <Why>' -ForEach @(
        @{ Why = 'a number as the name'; Proof = @{ databaseName = 12345 }; Detail = 'name-not-chosen' }
        @{ Why = 'the boolean true as the name'; Proof = @{ databaseName = $true }; Detail = 'name-not-chosen' }
        @{ Why = 'a number as the path'; Proof = @{ path = 12345 }; Detail = 'path-not-chosen' }
        @{ Why = 'the boolean true as the path'; Proof = @{ path = $true }; Detail = 'path-not-chosen' }
    ) {
        $outcome = Invoke-HandlerCleanup -Ref (New-VmRef -Proof $Proof) -Context (New-HandlerContext)
        @($outcome.skipped).Count | Should -Be 0
        @($outcome.failed).Count | Should -Be 1
        $outcome.failed[0].detail | Should -BeExactly $Detail
    }

    It 'reports a VM of another group of the twin subscription as outside-twin-group, with the containment of the module' {
        $outcome = Invoke-HandlerCleanup -Ref (New-VmRef -Id (Get-VmId -Group 'rg-another-group')) -Context (New-HandlerContext)
        @($outcome.skipped).Count | Should -Be 0
        @($outcome.failed).Count | Should -Be 1
        $outcome.failed[0].reason | Should -BeExactly 'not-proven'
        $outcome.failed[0].detail | Should -BeExactly 'outside-twin-group'
    }

    It 'reports a VM of the production group as source-protected: the module names the protected group, the executor does not know it' {
        $outcome = Invoke-HandlerCleanup -Ref (New-VmRef -Id (Get-VmId -Group $script:ProductionRg)) -Context (New-HandlerContext)
        @($outcome.skipped).Count | Should -Be 0
        @($outcome.failed).Count | Should -Be 1
        $outcome.failed[0].detail | Should -BeExactly 'source-protected'
    }

    It 'reports a VM of the source CELL group as source-protected, a refusal that the executor makes before it asks the handler' {
        $outcome = Invoke-HandlerCleanup -Ref (New-VmRef -Id (Get-VmId -Group $script:SourceCellRg)) -Context (New-HandlerContext)
        @($outcome.skipped).Count | Should -Be 0
        @($outcome.failed).Count | Should -Be 1
        $outcome.failed[0].reason | Should -BeExactly 'source-protected'
    }

    It 'reports a VM of another subscription as outside-twin-scope, a refusal that the executor makes before it asks the handler' {
        $outcome = Invoke-HandlerCleanup -Ref (New-VmRef -Id (Get-VmId -Subscription '00000000-0000-0000-0000-000000000003')) -Context (New-HandlerContext)
        @($outcome.skipped).Count | Should -Be 0
        @($outcome.failed).Count | Should -Be 1
        $outcome.failed[0].reason | Should -BeExactly 'outside-twin-scope'
    }

    It 'reports a ref of another run as run-id-mismatch, although its name carries the hash of this run' {
        $outcome = Invoke-HandlerCleanup -Ref (New-VmRef -RunId $script:OtherRun) -Context (New-HandlerContext)
        @($outcome.skipped).Count | Should -Be 0
        @($outcome.failed).Count | Should -Be 1
        $outcome.failed[0].reason | Should -BeExactly 'run-id-mismatch'
    }

    It 'reports the id of the twin resource group itself as group-level, never as proven' {
        $outcome = Invoke-HandlerCleanup -Ref (New-VmRef -Id "/subscriptions/$script:Sub/resourceGroups/$script:TwinRg") -Context (New-HandlerContext)
        @($outcome.skipped).Count | Should -Be 0
        @($outcome.failed).Count | Should -Be 1
        $outcome.failed[0].detail | Should -BeExactly 'group-level'
    }

    It 'reports the id of the subscription as group-level, never as proven' {
        $outcome = Invoke-HandlerCleanup -Ref (New-VmRef -Id "/subscriptions/$script:Sub") -Context (New-HandlerContext)
        @($outcome.skipped).Count | Should -Be 0
        @($outcome.failed).Count | Should -Be 1
        $outcome.failed[0].detail | Should -BeExactly 'group-level'
    }

    It 'reports an id that holds a query, a dot segment or an invisible character as invalid-id: <Why>' -ForEach @(
        @{ Why = 'a query'; Suffix = '?api-version=2026-04-01' }
        @{ Why = 'a dot segment'; Suffix = '/..' }
        @{ Why = 'a zero-width space'; Suffix = ([string][char]0x200B) }
        @{ Why = 'a trailing slash'; Suffix = '/' }
    ) {
        $outcome = Invoke-HandlerCleanup -Ref (New-VmRef -Id ((Get-VmId) + $Suffix)) -Context (New-HandlerContext)
        @($outcome.skipped).Count | Should -Be 0
        @($outcome.failed).Count | Should -Be 1
        $outcome.failed[0].reason | Should -BeIn @('invalid-ref', 'not-proven')
        @(Get-DataRestoreCallLog -Mock $script:Fake).Count | Should -Be 0
    }

    It 'reports a resource that is not a virtual machine of the twin group as wrong-type: <Why>' -ForEach @(
        @{ Why = 'a SQL server'; Id = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-forge-vtwin-dr-20261107-0a1b2c3d/providers/Microsoft.Sql/servers/sql-twin" }
        @{ Why = 'an extension of the VM'; Id = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-forge-vtwin-dr-20261107-0a1b2c3d/providers/Microsoft.Compute/virtualMachines/vm-twin-sql/extensions/ext1" }
        @{ Why = 'a scale set'; Id = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-forge-vtwin-dr-20261107-0a1b2c3d/providers/Microsoft.Compute/virtualMachineScaleSets/vmss-twin" }
        @{ Why = 'a disk'; Id = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-forge-vtwin-dr-20261107-0a1b2c3d/providers/Microsoft.Compute/disks/disk-twin" }
    ) {
        $outcome = Invoke-HandlerCleanup -Ref (New-VmRef -Id $Id) -Context (New-HandlerContext)
        @($outcome.skipped).Count | Should -Be 0
        @($outcome.failed).Count | Should -Be 1
        $outcome.failed[0].detail | Should -BeExactly 'wrong-type'
    }

    It 'gives a closed reason token as the detail of a refusal and never a part of the id, the group or the name that it refused' {
        $outcome = Invoke-HandlerCleanup -Ref (New-VmRef -Id (Get-VmId -Group 'rg-another-group' -Name 'vm-secret-name') -Proof @{ databaseName = 'secretdb_forge_abc' }) -Context (New-HandlerContext)
        $outcome.failed[0].detail | Should -Match '\A[a-z0-9][a-z0-9-]{0,63}\z'
        $outcome.failed[0].detail | Should -Not -Match 'rg-another-group|vm-secret-name|secretdb'
    }
}

Describe 'the handler sql-vm-database as a file: what the executor asks of it' {

    It 'holds only function definitions, and the two functions of the kind with the parameters Ref and Context: the executor loads it' {
        $ast = Get-HandlerAst
        $ast.Errors.Count | Should -Be 0
        $ast.Tree.EndBlock.Statements.Count | Should -BeGreaterThan 1
        foreach ($statement in @($ast.Tree.EndBlock.Statements)) { $statement | Should -BeOfType ([System.Management.Automation.Language.FunctionDefinitionAst]) }
        $names = @($ast.Tree.EndBlock.Statements | ForEach-Object { $_.Name })
        $names | Should -Contain 'Test-SqlVmDatabaseProvenance'
        $names | Should -Contain 'Remove-SqlVmDatabaseResource'
        foreach ($name in 'Test-SqlVmDatabaseProvenance', 'Remove-SqlVmDatabaseResource') {
            $function = @($ast.Tree.EndBlock.Statements | Where-Object { $_.Name -ceq $name })[0]
            $parameters = @($function.Body.ParamBlock.Parameters | ForEach-Object { $_.Name.VariablePath.UserPath })
            $parameters | Should -Contain 'Ref'
            $parameters | Should -Contain 'Context'
        }
    }

    It 'defines exactly the functions that it is meant to have, so that no delete path can hide in a helper' {
        $names = @((Get-HandlerAst).Tree.EndBlock.Statements | ForEach-Object { $_.Name } | Sort-Object)
        $names | Should -BeExactly @('Get-SqlVmDatabaseRunHash', 'Remove-SqlVmDatabaseResource', 'Test-SqlVmDatabaseProvenance', 'Test-SqlVmDatabaseVmId')
    }

    It 'starts each of its two functions with the plain import of the shared module (no -Force, no -Global, the folder of the file)' {
        $ast = Get-HandlerAst
        foreach ($name in 'Test-SqlVmDatabaseProvenance', 'Remove-SqlVmDatabaseResource') {
            $function = @($ast.Tree.EndBlock.Statements | Where-Object { $_.Name -ceq $name })[0]
            $first = $function.Body.EndBlock.Statements[0]
            $first | Should -BeOfType ([System.Management.Automation.Language.PipelineAst])
            $command = $first.PipelineElements[0]
            $command.GetCommandName() | Should -BeExactly 'Import-Module'
            $text = $command.Extent.Text
            $text | Should -Match 'DataServiceRestore\.Common\.psm1'
            $text | Should -Match '-ErrorAction Stop'
            $text | Should -Not -Match '(?i)-Force|-Global'
            $text | Should -Match '\$PSScriptRoot'
        }
    }

    It 'sends no DELETE, names no api-version, reads no tag, calls no Azure and holds no $script: variable: the commands of the file are a closed list' {
        $ast = Get-HandlerAst
        $commands = @($ast.Tree.FindAll({ param($node) $node -is [System.Management.Automation.Language.CommandAst] }, $true) | ForEach-Object { $_.GetCommandName() } | Where-Object { $null -ne $_ } | Sort-Object -Unique)
        $allowed = @('Import-Module', 'Join-Path', 'Assert-DataRestoreWriteTarget', 'Get-SqlVmDatabaseRunHash', 'Test-SqlVmDatabaseVmId')
        foreach ($command in $commands) { $allowed | Should -Contain $command }
        $isText = { param($node) $node -is [System.Management.Automation.Language.StringConstantExpressionAst] -or $node -is [System.Management.Automation.Language.ExpandableStringExpressionAst] }
        @($ast.Tree.FindAll({ param($node) (& $isText $node) -and ($node.Value.Trim() -ieq 'DELETE') }, $true)).Count | Should -Be 0
        @($ast.Tree.FindAll({ param($node) (& $isText $node) -and ($node.Value -match '\d{4}-\d{2}-\d{2}(-preview)?')  }, $true)).Count | Should -Be 0
        @($ast.Tree.FindAll({ param($node) (& $isText $node) -and ($node.Value -match '(?i)Microsoft\.Resources/tags|drillId|forge-drill-id') }, $true)).Count | Should -Be 0
        @($ast.Tree.FindAll({ param($node) $node -is [System.Management.Automation.Language.VariableExpressionAst] -and $node.VariablePath.UserPath -match '^(?i:script:)' }, $true)).Count | Should -Be 0
        @($ast.Tree.FindAll({ param($node) $node -is [System.Management.Automation.Language.CommandAst] -and $null -ne $node.GetCommandName() -and $node.GetCommandName() -match '^(?i:Remove-Az|az)' }, $true)).Count | Should -Be 0
    }

    It 'is ASCII, has no empty catch and no Write-Host' {
        $bytes = [System.IO.File]::ReadAllBytes($script:HandlerPath)
        @($bytes | Where-Object { $_ -gt 127 }).Count | Should -Be 0
        $ast = Get-HandlerAst
        @($ast.Tree.FindAll({ param($node) $node -is [System.Management.Automation.Language.CatchClauseAst] -and $node.Body.Statements.Count -eq 0 }, $true)).Count | Should -Be 0
        @($ast.Tree.FindAll({ param($node) $node -is [System.Management.Automation.Language.CommandAst] -and $node.GetCommandName() -ieq 'Write-Host' }, $true)).Count | Should -Be 0
    }

    It 'passes the stage-module framework''s own check of a handler file (functions only, both functions, Ref and Context)' {
        $module = Get-Module -Name RestoreProvider
        $accepted = & $module { param($Path) Test-RestoreCleanupHandlerFile -Path $Path -RemoveName 'Remove-SqlVmDatabaseResource' -TestName 'Test-SqlVmDatabaseProvenance' } $script:HandlerPath
        $accepted | Should -BeTrue
    }

    It 'answers removed-with-parent from Remove-SqlVmDatabaseResource with SupportsShouldProcess, and makes no call even when it is asked to act' {
        $script:Fake = New-DataRestoreMock
        . $script:HandlerPath
        $command = Get-Command -Name Remove-SqlVmDatabaseResource
        $command.Parameters.ContainsKey('WhatIf') | Should -BeTrue
        $answer = @(Remove-SqlVmDatabaseResource -Ref (New-VmRef) -Context (New-HandlerContext) -Confirm:$false)
        $answer.Count | Should -Be 1
        $answer[0].state | Should -BeExactly 'skipped'
        $answer[0].reason | Should -BeExactly 'removed-with-parent'
        $whatIf = @(Remove-SqlVmDatabaseResource -Ref (New-VmRef) -Context (New-HandlerContext) -WhatIf)
        $whatIf.Count | Should -Be 1
        $whatIf[0].state | Should -BeExactly 'skipped'
        @(Get-DataRestoreCallLog -Mock $script:Fake).Count | Should -Be 0
    }

    It 'resolves $PSScriptRoot inside a function of a dot-sourced file to the folder of that file (a probe, unverified until it has run)' {
        $probe = Join-Path $TestDrive 'probe-folder'
        [void](New-Item -ItemType Directory -Path $probe -Force)
        $file = Join-Path $probe 'probe.ps1'
        [System.IO.File]::WriteAllText($file, "function Get-ProbeFolder { `$PSScriptRoot }`n", [System.Text.UTF8Encoding]::new($false))
        . $file
        (Get-ProbeFolder) | Should -BeExactly $probe
    }

    It 'computes the run hash of the name as the first 10 lower-case hex digits of the SHA-256 of the UTF-8 run id' {
        . $script:HandlerPath
        Get-SqlVmDatabaseRunHash -RunId 'abc' | Should -BeExactly 'ba7816bf8f'
        Get-SqlVmDatabaseRunHash -RunId $script:Run | Should -BeExactly $script:RunHash
        (Get-SqlVmDatabaseRunHash -RunId 'dr-20261107-ffffffff') | Should -Not -BeExactly $script:RunHash
    }

    It 'agrees with the hash of New-DataRestoreName, the hash that every other name of the group carries' {
        . $script:HandlerPath
        Import-Module (Join-Path $script:Lib 'DataServiceRestore.Common.psm1') -ErrorAction Stop
        $name = New-DataRestoreName -Kind 'sql-database' -RunId $script:Run
        $name | Should -BeExactly ('sqldb-' + (Get-SqlVmDatabaseRunHash -RunId $script:Run))
    }
}

Describe 'the handler sql-vm-database imports the shared module by itself' {

    BeforeAll {
        # A loaded lib is visible to every scope and hides a handler that has no import of its own, and CI runs every file of tests/unit in one process in
        # which other files keep their libs loaded: these cases run in a child pwsh that has loaded only RestoreProvider.
        $script:ChildScript = @'
param([Parameter(Mandatory)][string]$RepoRoot, [Parameter(Mandatory)][string]$InputPath, [Parameter(Mandatory)][string]$OutputPath, [string]$HandlerRoot = '')
$ErrorActionPreference = 'Stop'
$result = [ordered]@{ Error = ''; ModuleBefore = -1; ModuleAfter = -1; Removed = -1; Failed = -1; Skipped = -1; Reason = ''; Detail = '' }
try {
    $in = Get-Content -LiteralPath $InputPath -Raw | ConvertFrom-Json
    function global:az { $global:LASTEXITCODE = 99; throw 'az must not be called by this case' }
    Import-Module (Join-Path $RepoRoot 'src' 'scripts' 'dr-pipeline' 'lib' 'RestoreProvider.psm1') -ErrorAction Stop
    $result.ModuleBefore = @(Get-Module -All -Name DataServiceRestore.Common).Count
    $arguments = @{ CleanupRefs = @($in.Ref); Context = $in.Context; Confirm = $false }
    if ($HandlerRoot.Length -gt 0) { $arguments['HandlerRoot'] = $HandlerRoot }
    $outcome = Invoke-RestoreCleanup @arguments
    $result.Removed = @($outcome.removed).Count
    $result.Failed = @($outcome.failed).Count
    $result.Skipped = @($outcome.skipped).Count
    if (@($outcome.skipped).Count -gt 0) { $result.Reason = [string]$outcome.skipped[0].reason }
    if (@($outcome.failed).Count -gt 0) {
        $result.Reason = [string]$outcome.failed[0].reason
        if ($null -ne $outcome.failed[0].PSObject.Properties['detail']) { $result.Detail = [string]$outcome.failed[0].detail }
    }
    $result.ModuleAfter = @(Get-Module -All -Name DataServiceRestore.Common).Count
}
catch { $result.Error = [string]$_.Exception.Message }
[System.IO.File]::WriteAllText($OutputPath, (ConvertTo-Json -InputObject $result), [System.Text.UTF8Encoding]::new($false))
'@
        function Invoke-HandlerChild {
            param([string]$HandlerRoot = '')
            $work = Join-Path $TestDrive ('child-' + [guid]::NewGuid().ToString('N'))
            [void](New-Item -ItemType Directory -Path $work -Force)
            $childPath = Join-Path $work 'child.ps1'
            $inputPath = Join-Path $work 'input.json'
            $outputPath = Join-Path $work 'output.json'
            [System.IO.File]::WriteAllText($childPath, $script:ChildScript, [System.Text.UTF8Encoding]::new($false))
            $context = [pscustomobject]@{
                RunId          = $script:Run
                SubscriptionId = $script:Sub
                Region         = 'westus'
                SourceCellRg   = $script:SourceCellRg
                TwinRg         = $script:TwinRg
                Twin           = [pscustomobject]@{ SubscriptionId = $script:Sub; ResourceGroup = $script:TwinRg; Region = 'westus'; VnetId = $null }
                Restore        = [pscustomobject]@{ Provider = $null; RecoveryPoint = $null; Timings = [pscustomobject]@{}; RestoredRefs = @(); CleanupRefs = @() }
                Manifest       = [pscustomobject]@{ spec = [pscustomobject]@{ source = [pscustomobject]@{ production = $script:ProductionRg }; restore = [pscustomobject]@{ options = [pscustomobject]@{ filesPath = $script:FilesPath } } } }
                DeadlineUtc    = $null
            }
            $payload = [ordered]@{ Ref = (New-VmRef); Context = $context }
            [System.IO.File]::WriteAllText($inputPath, (ConvertTo-Json -InputObject $payload -Depth 8), [System.Text.UTF8Encoding]::new($false))
            $exitCode = Get-DataRestoreExitCodeState
            Push-Location -LiteralPath $work
            try { $text = (& (Get-Process -Id $PID).Path -NoProfile -File $childPath -RepoRoot $script:RepoRoot -InputPath $inputPath -OutputPath $outputPath -HandlerRoot $HandlerRoot 2>&1 | Out-String) }
            finally { Pop-Location; Restore-DataRestoreExitCodeState -State $exitCode }
            if (-not (Test-Path -LiteralPath $outputPath)) { return [pscustomobject]@{ Error = "the child wrote no result: $text" } }
            ConvertFrom-Json -InputObject ([System.IO.File]::ReadAllText($outputPath))
        }
    }

    It 'proves and skips the ref in a session that has loaded no lib but RestoreProvider: the handler loads the shared module itself' {
        $result = Invoke-HandlerChild
        $result.Error | Should -BeExactly ''
        $result.ModuleBefore | Should -Be 0
        $result.Skipped | Should -Be 1
        $result.Failed | Should -Be 0
        $result.Reason | Should -BeExactly 'removed-with-parent'
        $result.ModuleAfter | Should -Be 1
    }

    It 'fails closed in that session when the two imports are taken out of a copy of the handler: the proof is not-proven with the reason proof-unavailable (the control: the case can fail)' {
        $copyFolder = Join-Path $TestDrive 'copy-handler'
        [void](New-Item -ItemType Directory -Path $copyFolder -Force)
        $text = [System.IO.File]::ReadAllText($script:HandlerPath)
        $mutated = [regex]::Replace($text, '(?m)^\s*Import-Module .*$', '')
        $mutated | Should -Not -BeExactly $text
        [System.IO.File]::WriteAllText((Join-Path $copyFolder 'sql-vm-database.ps1'), $mutated, [System.Text.UTF8Encoding]::new($false))
        $result = Invoke-HandlerChild -HandlerRoot $copyFolder
        $result.Error | Should -BeExactly ''
        $result.Skipped | Should -Be 0
        $result.Failed | Should -Be 1
        $result.Reason | Should -BeExactly 'not-proven'
        $result.Detail | Should -BeExactly 'proof-unavailable'
        $result.ModuleAfter | Should -Be 0
    }
}
