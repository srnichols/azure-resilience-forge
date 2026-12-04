#Requires -Version 7.4
#Requires -Modules Pester

# The tests of the two cleanup handlers of azure-sql-restore (sql-server and sql-database): src/scripts/dr-pipeline/stage-modules/restore/cleanup/
# sql-server.ps1 and sql-database.ps1. This is the second file of the pair (AzureSqlRestore.Tests.ps1 holds the provider).
#
# A handler is tested only through the real Invoke-RestoreCleanup of the stage-module framework (never called directly), from Set-Location $TestDrive, with only the modules of
# the stage-module framework imported by the test and -Confirm:$false below it (the way the drill driver calls the executor). Every Azure call goes through the strict fake of az
# (New-DataRestoreMock) in the scope of ScanEngine.Common; a small stateful world answers the Tags API and the removal. A removal that answers nothing and
# a read that then answers 404 is the "202, then NotFound" of the service (az shows no status code). Nothing here reaches Azure and no test
# says that a restore was validated against Azure: every resource id and answer is synthetic.

BeforeAll {
    . (Join-Path $PSScriptRoot '..' '..' 'data-service-restore' '_common.ps1')
    $script:RepoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..' '..' '..')).Path
    $script:Lib = Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'lib'
    $script:HandlerRoot = Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'stage-modules' 'restore' 'cleanup'
    $script:ModuleState = Get-DataRestoreModuleState
    $script:NoAzure = Enter-OfflineEnvironment
    $script:ExitCodeBefore = Get-DataRestoreExitCodeState
    # RestoreProvider and the lib that it uses for its own reads, plainly and without -Force: the shared module of the data-service-restore group is NOT imported here, so that the in-body
    # import of each handler function is what brings it. StageOrchestrator builds the context.
    foreach ($name in 'RestoreProvider', 'ScanEngine.Common', 'StageOrchestrator') { Import-Module (Join-Path $script:Lib "$name.psm1") -ErrorAction Stop }
    & (Get-Module RestoreProvider) { $script:CleanupDeleteTiming = @{ PollSeconds = 0.01; DefaultBudgetSeconds = 300 } }

    $script:Sub = '00000000-0000-0000-0000-000000000000'
    $script:Run = 'dr-20261110-0a1b2c3d'
    $script:OtherRun = 'dr-20261110-ffffffff'

    function Get-HandlerAst {
        param([Parameter(Mandatory)][string]$Kind)
        $path = Join-Path $script:HandlerRoot "$Kind.ps1"
        $tokens = $null
        $errors = $null
        $tree = [System.Management.Automation.Language.Parser]::ParseFile($path, [ref]$tokens, [ref]$errors)
        [pscustomobject]@{ Path = $path; Tree = $tree; Errors = @($errors); Text = [System.IO.File]::ReadAllText($path) }
    }

    function New-Context {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'A helper of a test: it builds an object in memory.')]
        param([hashtable]$Option = @{})
        New-DataRestoreTestContext -ArtifactsDir (Join-Path $TestDrive 'artifacts') -RunId $script:Run -Option $Option
    }

    function New-Ref {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'A helper of a test: it builds an object in memory.')]
        param([Parameter(Mandatory)][string]$Kind, [Parameter(Mandatory)][string]$Id, [string]$RunId = $script:Run)
        [pscustomobject][ordered]@{ kind = $Kind; resourceId = $Id; createdByRunId = $RunId }
    }

    function Get-ResourceId {
        param([Parameter(Mandatory)][string]$Group, [Parameter(Mandatory)][string]$Type, [Parameter(Mandatory)][string]$Name, [string[]]$Child = @(), [string]$Subscription = $script:Sub)
        Get-DataRestoreTestId -Subscription $Subscription -Group $Group -Type $Type -Name $Name -Child $Child
    }

    # A stateful world on top of the strict fake of az: a store of ids with their tags, the Tags API, the read of a resource and the removal, and faults by
    # method and path that a test sets. Reads of the Tags API are counted, so that a test can see that the proof is read once by the executor and once by
    # the wrapper, and never by the handler itself.
    function New-World {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'A helper of a test: it builds an object in memory.')]
        param([hashtable[]]$Resource = @())
        $world = [pscustomobject]@{ Store = @{}; Faults = [System.Collections.Generic.List[hashtable]]::new(); Mock = $null; TagReads = 0 }
        foreach ($item in $Resource) { $world.Store[([string]$item['Id']).ToLowerInvariant()] = @{ Id = [string]$item['Id']; Tags = $item['Tags'] } }
        $failure = @{}
        foreach ($status in 404, 409, 500) { $failure[$status] = Get-DataRestoreMockFailure -Status $status -Code 'SyntheticFailure' }
        $reply = {
            param($Call)
            $path = ([string]$Call.Path) -replace '^https://management\.azure\.com(?=/)', ''
            $key = $path.ToLowerInvariant()
            foreach ($fault in $world.Faults) {
                if ($fault['Method'] -ceq $Call.Method -and $key -match $fault['Pattern'] -and [int]$fault['Times'] -gt 0) {
                    $fault['Times'] = [int]$fault['Times'] - 1
                    return $failure[[int]$fault['Status']]
                }
            }
            if ($Call.Method -ceq 'GET') {
                $tagsSuffix = '/providers/microsoft.resources/tags/default'
                if ($key.EndsWith($tagsSuffix, [System.StringComparison]::Ordinal)) {
                    $world.TagReads = [int]$world.TagReads + 1
                    $owner = $key.Substring(0, $key.Length - $tagsSuffix.Length)
                    if (-not $world.Store.ContainsKey($owner)) { return $failure[404] }
                    $tags = $world.Store[$owner]['Tags']
                    $properties = @{}
                    if ($null -ne $tags) { $properties['tags'] = $tags }
                    return @{ id = $path; name = 'default'; type = 'Microsoft.Resources/tags'; properties = $properties }
                }
                if ($world.Store.ContainsKey($key)) { return @{ id = $path; name = ($path -split '/')[-1]; properties = @{ provisioningState = 'Succeeded' } } }
                return $failure[404]
            }
            if ($Call.Method -ceq 'DELETE') {
                if (-not $world.Store.ContainsKey($key)) { return $failure[404] }
                $world.Store.Remove($key)
                return $null
            }
            $failure[500]
        }.GetNewClosure()
        $world.Mock = New-DataRestoreMock -Route @(@{ Pattern = '.'; Reply = $reply })
        $world
    }

    function Add-Fault {
        param([Parameter(Mandatory)][pscustomobject]$World, [Parameter(Mandatory)][string]$Method, [Parameter(Mandatory)][string]$Pattern, [Parameter(Mandatory)][int]$Status, [int]$Times = 1)
        $World.Faults.Add(@{ Method = $Method; Pattern = $Pattern; Status = $Status; Times = $Times })
    }

    function Invoke-Executor {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseSupportsShouldProcess', '', Justification = 'A helper of a test that forwards a switch.')]
        param([Parameter(Mandatory)][object[]]$Ref, [Parameter(Mandatory)][pscustomobject]$Context, [switch]$WhatIf)
        Push-Location $TestDrive
        try {
            if ($WhatIf) { Invoke-RestoreCleanup -CleanupRefs $Ref -Context $Context -WhatIf }
            else { Invoke-RestoreCleanup -CleanupRefs $Ref -Context $Context -Confirm:$false }
        }
        finally { Pop-Location }
    }

    function Get-DeleteCall {
        param([Parameter(Mandatory)][pscustomobject]$World)
        , @(Get-DataRestoreCallLog -Mock $World.Mock -Method 'DELETE')
    }
}

AfterAll {
    & (Get-Module RestoreProvider) { Remove-Variable -Name CleanupDeleteTiming -Scope Script -ErrorAction SilentlyContinue }
    Restore-DataRestoreExitCodeState -State $script:ExitCodeBefore
    Exit-OfflineEnvironment -State $script:NoAzure
    Remove-DataRestoreModuleSince -State $script:ModuleState
}

Describe 'the handler files <HandlerKind>' -ForEach @(
    @{ HandlerKind = 'sql-server'; Pascal = 'SqlServer' }
    @{ HandlerKind = 'sql-database'; Pascal = 'SqlDatabase' }
) {

    BeforeAll {
        $script:Handler = Get-HandlerAst -Kind $HandlerKind
        $script:Functions = @($script:Handler.Tree.FindAll({ param($node) $node -is [System.Management.Automation.Language.FunctionDefinitionAst] }, $true))
    }

    It 'parse, are ASCII and hold no GUID and no tab' {
        $script:Handler.Errors.Count | Should -Be 0
        [regex]::IsMatch($script:Handler.Text, '[^\x09\x0A\x0D\x20-\x7E]') | Should -BeFalse
        [regex]::IsMatch($script:Handler.Text, '[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12}') | Should -BeFalse
    }

    It 'hold only function definitions at the top level, and exactly the two functions of the kind' {
        $script:Handler.Tree.EndBlock.Statements.Count | Should -Be 2
        foreach ($statement in $script:Handler.Tree.EndBlock.Statements) { $statement | Should -BeOfType ([System.Management.Automation.Language.FunctionDefinitionAst]) }
        $names = @($script:Functions | ForEach-Object { $_.Name } | Sort-Object)
        $names.Count | Should -Be 2
        $names[0] | Should -BeExactly "Remove-${Pascal}Resource"
        $names[1] | Should -BeExactly "Test-${Pascal}Provenance"
        $null -eq $script:Handler.Tree.ParamBlock | Should -BeTrue
        $null -eq $script:Handler.Tree.BeginBlock | Should -BeTrue
        $null -eq $script:Handler.Tree.ProcessBlock | Should -BeTrue
        @($script:Handler.Tree.UsingStatements).Count | Should -Be 0
    }

    It 'declare the parameters Ref and Context on both functions, and Remove- declares SupportsShouldProcess' {
        foreach ($function in $script:Functions) {
            $names = @($function.Body.ParamBlock.Parameters | ForEach-Object { $_.Name.VariablePath.UserPath })
            $names.Count | Should -Be 2
            $names[0] | Should -BeExactly 'Ref'
            $names[1] | Should -BeExactly 'Context'
        }
        $remove = @($script:Functions | Where-Object { $_.Name -ceq "Remove-${Pascal}Resource" })[0]
        $binding = @($remove.Body.ParamBlock.Attributes | Where-Object { $_.TypeName.Name -ceq 'CmdletBinding' })
        $binding.Count | Should -Be 1
        @($binding[0].NamedArguments | Where-Object { $_.ArgumentName -ceq 'SupportsShouldProcess' }).Count | Should -Be 1
    }

    It 'import the shared module in the body of each function, first, by the folder of their own file, with no -Force and no -Global' {
        foreach ($function in $script:Functions) {
            $statements = @($function.Body.EndBlock.Statements)
            $import = $statements[0].PipelineElements[0]
            $import | Should -BeOfType ([System.Management.Automation.Language.CommandAst])
            $import.GetCommandName() | Should -BeExactly 'Import-Module'
            $text = $import.Extent.Text
            $text | Should -Match 'PSScriptRoot'
            $text | Should -Match "'lib' 'DataServiceRestore\.Common\.psm1'"
            $text | Should -Match '-ErrorAction Stop'
            $text | Should -Not -Match '-Force'
            $text | Should -Not -Match '-Global'
            @($import.CommandElements | Where-Object { $_ -is [System.Management.Automation.Language.CommandParameterAst] } | ForEach-Object { $_.ParameterName } | Sort-Object) |
                Should -Be @('ErrorAction', 'Name')
            $callsBefore = @($function.Body.FindAll({ param($node) $node -is [System.Management.Automation.Language.CommandAst] -and $node.GetCommandName() -in @('Test-DataRestoreRunProvenance', 'Invoke-DataRestoreArmDelete', 'Get-DataRestoreApiVersion') -and $node.Extent.StartOffset -lt $import.Extent.EndOffset }, $true))
            $callsBefore.Count | Should -Be 0
        }
    }

    It 'prove through Test-DataRestoreRunProvenance only, and remove through Invoke-DataRestoreArmDelete only, with the api-version of azure-sql-restore read after the import' {
        $test = @($script:Functions | Where-Object { $_.Name -ceq "Test-${Pascal}Provenance" })[0]
        $remove = @($script:Functions | Where-Object { $_.Name -ceq "Remove-${Pascal}Resource" })[0]
        $testCalls = @($test.Body.FindAll({ param($node) $node -is [System.Management.Automation.Language.CommandAst] }, $true) | ForEach-Object { $_.GetCommandName() })
        $testCalls | Should -Be @('Import-Module', 'Join-Path', 'Test-DataRestoreRunProvenance')
        $removeCalls = @($remove.Body.FindAll({ param($node) $node -is [System.Management.Automation.Language.CommandAst] }, $true) | ForEach-Object { $_.GetCommandName() })
        $removeCalls | Should -Be @('Import-Module', 'Join-Path', 'Invoke-DataRestoreArmDelete', 'Get-DataRestoreApiVersion')
        $remove.Extent.Text | Should -Match "Get-DataRestoreApiVersion -Service 'azure-sql-restore'"
    }

    It 'hold no api-version literal, no string constant equal to DELETE in any letter case, no Remove-Az command, no tag read and no Tags API text' {
        $strings = @($script:Handler.Tree.FindAll({ param($node) $node -is [System.Management.Automation.Language.StringConstantExpressionAst] -or $node -is [System.Management.Automation.Language.ExpandableStringExpressionAst] }, $true))
        foreach ($string in $strings) {
            [string]$string.Value | Should -Not -Match '(?i)\A\s*delete\s*\z'
            [string]$string.Value | Should -Not -Match '[0-9]{4}-[0-9]{2}-[0-9]{2}'
            [string]$string.Value | Should -Not -Match '(?i)tags/default|api-version'
        }
        $commands = @($script:Handler.Tree.FindAll({ param($node) $node -is [System.Management.Automation.Language.CommandAst] }, $true) | ForEach-Object { $_.GetCommandName() })
        @($commands | Where-Object { $_ -like 'Remove-Az*' }).Count | Should -Be 0
        @($commands | Where-Object { $_ -in @('Invoke-ScanAzRest', 'Invoke-CleanupDelete', 'Test-RunTagProvenance', 'Start-Sleep') }).Count | Should -Be 0
        @($script:Handler.Tree.FindAll({ param($node) $node -is [System.Management.Automation.Language.LoopStatementAst] }, $true)).Count | Should -Be 0
        $script:Handler.Text | Should -Not -Match '\$script:'
    }
}

Describe 'a function of a dot-sourced file finds the folder of its own file in $PSScriptRoot (the probe that the way the executor loads a handler needs)' {

    It 'gives the folder of the file inside a function that the executor loads from another folder' {
        $folder = Join-Path $TestDrive 'probe'
        [void](New-Item -ItemType Directory -Path $folder -Force)
        $probe = "function Get-ProbeFolder { [CmdletBinding()] param() `$PSScriptRoot }`n"
        [System.IO.File]::WriteAllText((Join-Path $folder 'probe.ps1'), $probe, [System.Text.UTF8Encoding]::new($false))
        Push-Location $TestDrive
        try { . (Join-Path $folder 'probe.ps1') }
        finally { Pop-Location }
        $found = Get-ProbeFolder
        $found | Should -BeOfType ([string])
        [string]::Equals([System.IO.Path]::GetFullPath($found), [System.IO.Path]::GetFullPath($folder), [System.StringComparison]::OrdinalIgnoreCase) | Should -BeTrue
    }
}

Describe 'the handlers through the real executor: <HandlerKind>' -ForEach @(
    @{ HandlerKind = 'sql-server'; ResourceType = 'Microsoft.Sql/servers'; Name = 'sql-0a1b2c3d4e'; ChildPair = @() }
    @{ HandlerKind = 'sql-database'; ResourceType = 'Microsoft.Sql/servers'; Name = 'sql-0a1b2c3d4e'; ChildPair = @('databases', 'sqldb-0a1b2c3d4e') }
) {

    BeforeEach {
        $script:Ctx = New-Context
        $script:Twin = $script:Ctx.Twin.ResourceGroup
        $script:Id = Get-ResourceId -Group $script:Twin -Type $ResourceType -Name $Name -Child $ChildPair
        $script:World = New-World -Resource @(@{ Id = $script:Id; Tags = @{ drillId = $script:Run; 'forge-drill-id' = $script:Run } })
    }

    It 'removes a resource that is tagged for the run: the removal is sent once, at the api-version of azure-sql-restore, and the proof is read twice and never by the handler' {
        $outcome = Invoke-Executor -Ref @(New-Ref -Kind $HandlerKind -Id $script:Id) -Context $script:Ctx
        $outcome.removed.Count | Should -Be 1
        $outcome.failed.Count | Should -Be 0
        $outcome.skipped.Count | Should -Be 0
        $outcome.removed[0].kind | Should -BeExactly $HandlerKind
        $outcome.removed[0].resourceId | Should -BeExactly $script:Id
        $outcome.removed[0].reason | Should -BeExactly 'deleted'
        $deletes = Get-DeleteCall -World $script:World
        $deletes.Count | Should -Be 1
        $deletes[0].Path | Should -BeExactly $script:Id
        $deletes[0].ApiVersion | Should -BeExactly '2023-08-01'
        $script:World.Store.ContainsKey($script:Id.ToLowerInvariant()) | Should -BeFalse
        $script:World.TagReads | Should -Be 2 -Because 'one proof by Test-<Kind>Provenance (the executor) and one by Invoke-DataRestoreArmDelete; the handler reads none of its own'
        @($script:World.Mock.Violations).Count | Should -Be 0
        Assert-OnlyTwinWrites -Mock $script:World.Mock -Context $script:Ctx
    }

    It 'reads a removal that answers nothing and a read that then answers 404 as removed, and leaves a second pass all skipped' {
        $first = Invoke-Executor -Ref @(New-Ref -Kind $HandlerKind -Id $script:Id) -Context $script:Ctx
        $first.removed.Count | Should -Be 1
        $second = Invoke-Executor -Ref @(New-Ref -Kind $HandlerKind -Id $script:Id) -Context $script:Ctx
        $second.removed.Count | Should -Be 0
        $second.failed.Count | Should -Be 0
        $second.skipped.Count | Should -Be 1
        $second.skipped[0].reason | Should -BeExactly 'not-found'
        (Get-DeleteCall -World $script:World).Count | Should -Be 1
    }

    It 'skips a resource whose removal answers 404 after both proofs (it vanished in between), and one that is gone before the second proof' {
        Add-Fault -World $script:World -Method 'DELETE' -Pattern '.' -Status 404
        $raced = Invoke-Executor -Ref @(New-Ref -Kind $HandlerKind -Id $script:Id) -Context $script:Ctx
        $raced.skipped.Count | Should -Be 1
        $raced.skipped[0].reason | Should -BeExactly 'not-found'
        $raced.removed.Count | Should -Be 0
        $raced.failed.Count | Should -Be 0
        Add-Fault -World $script:World -Method 'GET' -Pattern 'tags/default' -Status 404 -Times 100
        $second = Invoke-Executor -Ref @(New-Ref -Kind $HandlerKind -Id $script:Id) -Context $script:Ctx
        $second.skipped.Count | Should -Be 1
        $second.skipped[0].reason | Should -BeExactly 'not-found'
    }

    It 'removes nothing for a resource that is untagged, tagged for another run or tagged with another case of the tag name, and reports each as failed with not-proven' {
        $untagged = Get-ResourceId -Group $script:Twin -Type $ResourceType -Name 'sql-untagged1' -Child $ChildPair
        $other = Get-ResourceId -Group $script:Twin -Type $ResourceType -Name 'sql-otherrun1' -Child $ChildPair
        $caseOnly = Get-ResourceId -Group $script:Twin -Type $ResourceType -Name 'sql-caseonly1' -Child $ChildPair
        $zeroWidth = Get-ResourceId -Group $script:Twin -Type $ResourceType -Name 'sql-zerowidth' -Child $ChildPair
        $world = New-World -Resource @(
            @{ Id = $untagged; Tags = $null }
            @{ Id = $other; Tags = @{ drillId = $script:OtherRun } }
            @{ Id = $caseOnly; Tags = @{ drillid = $script:Run } }
            @{ Id = $zeroWidth; Tags = @{ drillId = ($script:Run + [char]0x200B) } }
        )
        $refs = @($untagged, $other, $caseOnly, $zeroWidth | ForEach-Object { New-Ref -Kind $HandlerKind -Id $_ })
        $outcome = Invoke-Executor -Ref $refs -Context $script:Ctx
        $outcome.failed.Count | Should -Be 4
        foreach ($entry in $outcome.failed) { $entry.reason | Should -BeExactly 'not-proven' }
        $outcome.removed.Count | Should -Be 0
        (Get-DeleteCall -World $world).Count | Should -Be 0
        foreach ($id in $untagged, $other, $caseOnly, $zeroWidth) { $world.Store.ContainsKey($id.ToLowerInvariant()) | Should -BeTrue }
    }

    It 'refuses a ref of another run before it reads or removes anything' {
        $outcome = Invoke-Executor -Ref @(New-Ref -Kind $HandlerKind -Id $script:Id -RunId $script:OtherRun) -Context $script:Ctx
        $outcome.failed.Count | Should -Be 1
        $outcome.failed[0].reason | Should -BeExactly 'run-id-mismatch'
        $script:World.TagReads | Should -Be 0
        (Get-DeleteCall -World $script:World).Count | Should -Be 0
    }

    It 'refuses the source side and an id outside the twin, and reads nothing for them: <Place>' -ForEach @(
        @{ Place = 'a resource in the source CELL group'; Group = 'rg-forge-cell-src'; Subscription = '00000000-0000-0000-0000-000000000000'; Reason = 'source-protected'; Detail = $null }
        @{ Place = 'a resource in the production group of the manifest'; Group = 'rg-prod-app'; Subscription = '00000000-0000-0000-0000-000000000000'; Reason = 'not-proven'; Detail = 'source-protected' }
        @{ Place = 'a resource in another group of the twin subscription'; Group = 'rg-other-app'; Subscription = '00000000-0000-0000-0000-000000000000'; Reason = 'not-proven'; Detail = 'outside-twin-group' }
        @{ Place = 'a resource in another subscription'; Group = 'rg-forge-vtwin-dr-20261110-0a1b2c3d'; Subscription = '00000000-0000-0000-0000-000000000003'; Reason = 'outside-twin-scope'; Detail = $null }
    ) {
        $foreign = Get-ResourceId -Group $Group -Type $ResourceType -Name $Name -Child $ChildPair -Subscription $Subscription
        $world = New-World -Resource @(@{ Id = $foreign; Tags = @{ drillId = $script:Run } })
        $outcome = Invoke-Executor -Ref @(New-Ref -Kind $HandlerKind -Id $foreign) -Context $script:Ctx
        $outcome.failed.Count | Should -Be 1
        $outcome.failed[0].reason | Should -BeExactly $Reason
        if ($null -ne $Detail) { $outcome.failed[0].detail | Should -BeExactly $Detail }
        $world.TagReads | Should -Be 0
        (Get-DeleteCall -World $world).Count | Should -Be 0
        $world.Store.ContainsKey($foreign.ToLowerInvariant()) | Should -BeTrue
    }

    It 'refuses the group of the source resource that options.sourceResourceId names, though the twin could be mistaken for it' {
        $sourceGroup = 'rg-source-sql'
        $sourceDb = Get-ResourceId -Group $sourceGroup -Type 'Microsoft.Sql/servers' -Name 'sql-source1' -Child @('databases', 'db-source1')
        $context = New-Context -Option @{ sourceResourceId = $sourceDb }
        $inSource = Get-ResourceId -Group $sourceGroup -Type $ResourceType -Name 'sql-source1' -Child $ChildPair
        $world = New-World -Resource @(@{ Id = $inSource; Tags = @{ drillId = $script:Run } })
        $outcome = Invoke-Executor -Ref @(New-Ref -Kind $HandlerKind -Id $inSource) -Context $context
        $outcome.failed.Count | Should -Be 1
        $outcome.failed[0].reason | Should -BeExactly 'not-proven'
        $outcome.failed[0].detail | Should -BeExactly 'source-protected'
        (Get-DeleteCall -World $world).Count | Should -Be 0
    }

    It 'refuses the id of a resource group and the id of a subscription: nothing is read and nothing is removed' {
        $group = "/subscriptions/$script:Sub/resourceGroups/$script:Twin"
        $world = New-World -Resource @(@{ Id = $group; Tags = @{ drillId = $script:Run } })
        $outcome = Invoke-Executor -Ref @(New-Ref -Kind $HandlerKind -Id $group) -Context $script:Ctx
        $outcome.failed.Count | Should -Be 1
        $outcome.failed[0].reason | Should -BeExactly 'not-proven'
        $outcome.failed[0].detail | Should -BeExactly 'group-level'
        $world.TagReads | Should -Be 0
        (Get-DeleteCall -World $world).Count | Should -Be 0
        $subscription = "/subscriptions/$script:Sub"
        $second = Invoke-Executor -Ref @(New-Ref -Kind $HandlerKind -Id $subscription) -Context $script:Ctx
        $second.failed.Count | Should -Be 1
        (Get-DeleteCall -World $world).Count | Should -Be 0
    }

    It 'refuses a tagged resource of another type than the kind names: the handler fails and nothing is removed' {
        $vault = Get-ResourceId -Group $script:Twin -Type 'Microsoft.KeyVault/vaults' -Name 'kv-twin1'
        $world = New-World -Resource @(@{ Id = $vault; Tags = @{ drillId = $script:Run } })
        $outcome = Invoke-Executor -Ref @(New-Ref -Kind $HandlerKind -Id $vault) -Context $script:Ctx
        $outcome.failed.Count | Should -Be 1
        $outcome.failed[0].reason | Should -BeExactly 'handler-error'
        (Get-DeleteCall -World $world).Count | Should -Be 0
        $world.Store.ContainsKey($vault.ToLowerInvariant()) | Should -BeTrue
    }

    It 'reports a refused removal as failed with its closed reason and still removes the other refs' {
        $second = Get-ResourceId -Group $script:Twin -Type $ResourceType -Name 'sql-second01' -Child $ChildPair
        $world = New-World -Resource @(
            @{ Id = $script:Id; Tags = @{ drillId = $script:Run } }
            @{ Id = $second; Tags = @{ drillId = $script:Run } }
        )
        Add-Fault -World $world -Method 'DELETE' -Pattern ([regex]::Escape($script:Id.ToLowerInvariant())) -Status 409
        $outcome = Invoke-Executor -Ref @((New-Ref -Kind $HandlerKind -Id $script:Id), (New-Ref -Kind $HandlerKind -Id $second)) -Context $script:Ctx
        $outcome.failed.Count | Should -Be 1
        $outcome.failed[0].resourceId | Should -BeExactly $script:Id
        $outcome.failed[0].reason | Should -BeExactly 'conflict'
        $outcome.removed.Count | Should -Be 1
        $outcome.removed[0].resourceId | Should -BeExactly $second
        $world.Store.ContainsKey($script:Id.ToLowerInvariant()) | Should -BeTrue
        $world.Store.ContainsKey($second.ToLowerInvariant()) | Should -BeFalse
    }

    It 'lists a proven ref in wouldRemove under -WhatIf and sends no removal' {
        $outcome = Invoke-Executor -Ref @(New-Ref -Kind $HandlerKind -Id $script:Id) -Context $script:Ctx -WhatIf
        $outcome.wouldRemove.Count | Should -Be 1
        $outcome.removed.Count | Should -Be 0
        $outcome.failed.Count | Should -Be 0
        (Get-DeleteCall -World $script:World).Count | Should -Be 0
        $script:World.Store.ContainsKey($script:Id.ToLowerInvariant()) | Should -BeTrue
    }

    It 'removes nothing when the proof cannot be read (a 500 on the Tags API), and says failed and not skipped' {
        Add-Fault -World $script:World -Method 'GET' -Pattern 'tags/default' -Status 500 -Times 100
        $outcome = Invoke-Executor -Ref @(New-Ref -Kind $HandlerKind -Id $script:Id) -Context $script:Ctx
        $outcome.failed.Count | Should -Be 1
        $outcome.skipped.Count | Should -Be 0
        (Get-DeleteCall -World $script:World).Count | Should -Be 0
    }
}

Describe 'the Remove- function of <HandlerKind>, called by itself' -ForEach @(
    @{ HandlerKind = 'sql-server'; Pascal = 'SqlServer'; ResourceType = 'Microsoft.Sql/servers'; ChildPair = @() }
    @{ HandlerKind = 'sql-database'; Pascal = 'SqlDatabase'; ResourceType = 'Microsoft.Sql/servers'; ChildPair = @('databases', 'sqldb-0a1b2c3d4e') }
) {

    BeforeAll {
        . (Join-Path $script:HandlerRoot "$HandlerKind.ps1")
    }

    BeforeEach {
        $script:Ctx = New-Context
        $script:Id = Get-ResourceId -Group $script:Ctx.Twin.ResourceGroup -Type $ResourceType -Name 'sql-0a1b2c3d4e' -Child $ChildPair
        $script:World = New-World -Resource @(@{ Id = $script:Id; Tags = @{ drillId = $script:Run } })
    }

    It 'makes no call at all under -WhatIf: not a read of the proof and not a removal, and returns nothing' {
        $answer = @(& "Remove-${Pascal}Resource" -Ref (New-Ref -Kind $HandlerKind -Id $script:Id) -Context $script:Ctx -WhatIf)
        $answer.Count | Should -Be 0
        @($script:World.Mock.Calls).Count | Should -Be 0
        $script:World.Store.ContainsKey($script:Id.ToLowerInvariant()) | Should -BeTrue
    }

    It 'removes the resource and answers one { state, reason } when nobody says -WhatIf' {
        $answer = @(& "Remove-${Pascal}Resource" -Ref (New-Ref -Kind $HandlerKind -Id $script:Id) -Context $script:Ctx -Confirm:$false)
        $answer.Count | Should -Be 1
        $answer[0].state | Should -BeExactly 'removed'
        $answer[0].reason | Should -BeExactly 'deleted'
        (Get-DeleteCall -World $script:World).Count | Should -Be 1
    }

    It 'answers one { exists, proven, reason } from the Test- function and reads the tag once' {
        $answer = @(& "Test-${Pascal}Provenance" -Ref (New-Ref -Kind $HandlerKind -Id $script:Id) -Context $script:Ctx)
        $answer.Count | Should -Be 1
        $answer[0].exists | Should -BeTrue
        $answer[0].proven | Should -BeTrue
        $script:World.TagReads | Should -Be 1
        (Get-DeleteCall -World $script:World).Count | Should -Be 0
    }
}

Describe 'the sql-database handler and a database of an existing SQL managed instance' {

    BeforeEach {
        $script:Instance = Get-ResourceId -Group 'rg-existing-mi' -Type 'Microsoft.Sql/managedInstances' -Name 'mi-existing1'
        $script:MiDb = $script:Instance + '/databases/midb-0a1b2c3d4e'
        $script:Ctx = New-Context -Option @{ targetKind = 'managed-instance'; targetManagedInstanceId = $script:Instance }
    }

    It 'removes the database and only the database: the instance is never read for removal and never removed' {
        $world = New-World -Resource @(@{ Id = $script:MiDb; Tags = @{ drillId = $script:Run } }; @{ Id = $script:Instance; Tags = @{ drillId = $script:Run } })
        $outcome = Invoke-Executor -Ref @(New-Ref -Kind 'sql-database' -Id $script:MiDb) -Context $script:Ctx
        $outcome.removed.Count | Should -Be 1
        $outcome.removed[0].resourceId | Should -BeExactly $script:MiDb
        $deletes = Get-DeleteCall -World $world
        $deletes.Count | Should -Be 1
        $deletes[0].Path | Should -BeExactly $script:MiDb
        $world.Store.ContainsKey($script:Instance.ToLowerInvariant()) | Should -BeTrue
        $world.Store.ContainsKey($script:MiDb.ToLowerInvariant()) | Should -BeFalse
        # the one named exception to the twin group is a write toward the instance's database, which Assert-OnlyTwinWrites allows only by name
        { Assert-OnlyTwinWrites -Mock $world.Mock -Context $script:Ctx } | Should -Throw
        { Assert-OnlyTwinWrites -Mock $world.Mock -Context $script:Ctx -AllowedCall @(@{ Name = 'managed-instance-database'; Method = 'DELETE'; PathPattern = '/managedInstances/[^/]+/databases/[^/]+\z' }) } | Should -Not -Throw
    }

    It 'proves the database by its own id, so the ref of an untagged or another run database is failed and nothing is removed' {
        $untagged = Get-ResourceId -Group 'rg-existing-mi' -Type 'Microsoft.Sql/managedInstances' -Name 'mi-existing1' -Child @('databases', 'midb-untagged')
        $other = Get-ResourceId -Group 'rg-existing-mi' -Type 'Microsoft.Sql/managedInstances' -Name 'mi-existing1' -Child @('databases', 'midb-other')
        $world = New-World -Resource @(@{ Id = $untagged; Tags = $null }; @{ Id = $other; Tags = @{ drillId = $script:OtherRun } }; @{ Id = $script:Instance; Tags = @{ drillId = $script:Run } })
        $outcome = Invoke-Executor -Ref @((New-Ref -Kind 'sql-database' -Id $untagged), (New-Ref -Kind 'sql-database' -Id $other)) -Context $script:Ctx
        $outcome.failed.Count | Should -Be 2
        (Get-DeleteCall -World $world).Count | Should -Be 0
    }

    It 'does not remove the instance through a ref of the kind sql-database or sql-server, even when the instance is tagged for the run' {
        $world = New-World -Resource @(@{ Id = $script:Instance; Tags = @{ drillId = $script:Run } })
        $asDatabase = Invoke-Executor -Ref @(New-Ref -Kind 'sql-database' -Id $script:Instance) -Context $script:Ctx
        $asDatabase.failed.Count | Should -Be 1
        $asServer = Invoke-Executor -Ref @(New-Ref -Kind 'sql-server' -Id $script:Instance) -Context $script:Ctx
        $asServer.failed.Count | Should -Be 1
        (Get-DeleteCall -World $world).Count | Should -Be 0
        $world.Store.ContainsKey($script:Instance.ToLowerInvariant()) | Should -BeTrue
    }

    It 'refuses a database of the instance when the manifest names no managed instance, and a database of another instance' {
        $world = New-World -Resource @(@{ Id = $script:MiDb; Tags = @{ drillId = $script:Run } })
        $noOption = New-Context
        $outcome = Invoke-Executor -Ref @(New-Ref -Kind 'sql-database' -Id $script:MiDb) -Context $noOption
        $outcome.failed.Count | Should -Be 1
        $outcome.failed[0].detail | Should -BeExactly 'outside-twin-group'
        $otherInstance = Get-ResourceId -Group 'rg-existing-mi' -Type 'Microsoft.Sql/managedInstances' -Name 'mi-another1' -Child @('databases', 'midb-0a1b2c3d4e')
        $world2 = New-World -Resource @(@{ Id = $otherInstance; Tags = @{ drillId = $script:Run } })
        $second = Invoke-Executor -Ref @(New-Ref -Kind 'sql-database' -Id $otherInstance) -Context $script:Ctx
        $second.failed.Count | Should -Be 1
        $second.failed[0].detail | Should -BeExactly 'outside-twin-group'
        (Get-DeleteCall -World $world).Count | Should -Be 0
        (Get-DeleteCall -World $world2).Count | Should -Be 0
    }

    It 'refuses a database of an instance in another subscription than the twin' {
        $foreignInstance = Get-ResourceId -Group 'rg-existing-mi' -Type 'Microsoft.Sql/managedInstances' -Name 'mi-existing1' -Subscription '00000000-0000-0000-0000-000000000003'
        $foreignDb = $foreignInstance + '/databases/midb-0a1b2c3d4e'
        $context = New-Context -Option @{ targetKind = 'managed-instance'; targetManagedInstanceId = $foreignInstance }
        $world = New-World -Resource @(@{ Id = $foreignDb; Tags = @{ drillId = $script:Run } })
        $outcome = Invoke-Executor -Ref @(New-Ref -Kind 'sql-database' -Id $foreignDb) -Context $context
        $outcome.failed.Count | Should -Be 1
        $outcome.failed[0].reason | Should -BeExactly 'outside-twin-scope'
        (Get-DeleteCall -World $world).Count | Should -Be 0
    }
}

Describe 'the handlers in a session that has only RestoreProvider loaded' {

    BeforeAll {
        # The first case: a lib module that the test has imported is visible to every scope and hides a handler that has no import of its own, so this case
        # runs in a child pwsh whose only import is RestoreProvider. The child shows that the shared module of the data-service-restore group is not loaded before the executor loads the
        # handlers, and that the removal of both kinds worked all the same: only the import in the body of each function can have brought it.
        $script:ChildScript = @'
param([Parameter(Mandatory)][string]$RepoRoot, [Parameter(Mandatory)][string]$InputPath, [Parameter(Mandatory)][string]$OutputPath)
$ErrorActionPreference = 'Stop'
$result = [ordered]@{ Error = ''; SharedBefore = -1; Removed = -1; Failed = -1; Kinds = ''; Deletes = -1; Violations = -1 }
try {
    $in = Get-Content -LiteralPath $InputPath -Raw | ConvertFrom-Json
    . (Join-Path $RepoRoot 'tests' 'data-service-restore' '_common.ps1')
    $store = @{}
    foreach ($id in @($in.Ids)) { $store[([string]$id).ToLowerInvariant()] = $true }
    $notFound = Get-DataRestoreMockFailure -Status 404 -Code 'ResourceNotFound'
    $runId = [string]$in.Run
    $reply = {
        param($Call)
        $path = ([string]$Call.Path) -replace '^https://management\.azure\.com(?=/)', ''
        $key = $path.ToLowerInvariant()
        $tagsSuffix = '/providers/microsoft.resources/tags/default'
        if ($Call.Method -ceq 'GET' -and $key.EndsWith($tagsSuffix, [System.StringComparison]::Ordinal)) {
            $owner = $key.Substring(0, $key.Length - $tagsSuffix.Length)
            if (-not $store.ContainsKey($owner)) { return $notFound }
            return @{ id = $path; name = 'default'; properties = @{ tags = @{ drillId = $runId } } }
        }
        if ($Call.Method -ceq 'GET') { if ($store.ContainsKey($key)) { return @{ id = $path; properties = @{} } } return $notFound }
        if ($Call.Method -ceq 'DELETE') { if ($store.ContainsKey($key)) { $store.Remove($key); return $null } return $notFound }
        $notFound
    }.GetNewClosure()
    $state = [pscustomobject]@{ Calls = [System.Collections.Generic.List[object]]::new(); Violations = [System.Collections.Generic.List[string]]::new(); Routes = [System.Collections.Generic.List[object]]::new() }
    $state.Routes.Add((New-DataRestoreMockRoute -Entry @{ Pattern = '.'; Reply = $reply }))
    $global:DsrHandle = (Get-Command -Name Invoke-DataRestoreMockRequest -CommandType Function).ScriptBlock
    $global:DsrState = $state
    function global:az { & $global:DsrHandle $global:DsrState @($args | ForEach-Object { "$_" }) }
    Import-Module (Join-Path $RepoRoot 'src' 'scripts' 'dr-pipeline' 'lib' 'RestoreProvider.psm1') -ErrorAction Stop
    & (Get-Module RestoreProvider) { $script:CleanupDeleteTiming = @{ PollSeconds = 0.01; DefaultBudgetSeconds = 300 } }
    $result.SharedBefore = @(Get-Module -Name DataServiceRestore.Common -ErrorAction SilentlyContinue).Count
    $refs = @($in.Refs)
    Push-Location (Split-Path -Parent $OutputPath)
    try { $outcome = Invoke-RestoreCleanup -CleanupRefs $refs -Context $in.Context -Confirm:$false }
    finally { Pop-Location }
    $result.Removed = @($outcome.removed).Count
    $result.Failed = @($outcome.failed).Count
    $result.Kinds = (@($outcome.removed | ForEach-Object { [string]$_.kind }) -join ',')
    $result.Deletes = @($state.Calls | Where-Object { $_.Method -ceq 'DELETE' }).Count
    $result.Violations = $state.Violations.Count
}
catch { $result.Error = [string]$_.Exception.Message }
[System.IO.File]::WriteAllText($OutputPath, (ConvertTo-Json -InputObject $result), [System.Text.UTF8Encoding]::new($false))
'@
    }

    It 'imports the shared module in the body of each handler function, so both kinds are removed by an executor that was given nothing else' {
        $work = Join-Path $TestDrive 'child'
        [void](New-Item -ItemType Directory -Path $work -Force)
        $twin = 'rg-forge-vtwin-' + $script:Run
        $serverId = Get-ResourceId -Group $twin -Type 'Microsoft.Sql/servers' -Name 'sql-child0001'
        $databaseId = Get-ResourceId -Group $twin -Type 'Microsoft.Sql/servers' -Name 'sql-child0001' -Child @('databases', 'sqldb-child0001')
        $context = [ordered]@{
            RunId          = $script:Run
            SubscriptionId = $script:Sub
            SourceCellRg   = 'rg-forge-cell-src'
            TwinRg         = $twin
            Twin           = [ordered]@{ SubscriptionId = $script:Sub; ResourceGroup = $twin; Region = 'westus'; VnetId = $null }
            Restore        = [ordered]@{ Provider = $null; RecoveryPoint = $null; Timings = [ordered]@{}; RestoredRefs = @(); CleanupRefs = @() }
            Manifest       = [ordered]@{ spec = [ordered]@{ source = [ordered]@{ production = 'rg-prod-app' }; restore = [ordered]@{ options = [ordered]@{} } } }
            DeadlineUtc    = $null
        }
        $payload = [ordered]@{
            Run     = $script:Run
            Ids     = @($serverId, $databaseId)
            Context = $context
            Refs    = @((New-Ref -Kind 'sql-database' -Id $databaseId), (New-Ref -Kind 'sql-server' -Id $serverId))
        }
        $childPath = Join-Path $work 'child.ps1'
        $inputPath = Join-Path $work 'input.json'
        $outputPath = Join-Path $work 'output.json'
        [System.IO.File]::WriteAllText($childPath, $script:ChildScript, [System.Text.UTF8Encoding]::new($false))
        [System.IO.File]::WriteAllText($inputPath, (ConvertTo-Json -InputObject $payload -Depth 8), [System.Text.UTF8Encoding]::new($false))
        $exitCode = Get-DataRestoreExitCodeState
        try { $text = (& (Get-Process -Id $PID).Path -NoProfile -File $childPath -RepoRoot $script:RepoRoot -InputPath $inputPath -OutputPath $outputPath 2>&1 | Out-String) }
        finally { Restore-DataRestoreExitCodeState -State $exitCode }
        Test-Path -LiteralPath $outputPath | Should -BeTrue -Because "the child wrote no result: $text"
        $child = Get-Content -LiteralPath $outputPath -Raw | ConvertFrom-Json
        $child.Error | Should -BeNullOrEmpty
        $child.SharedBefore | Should -Be 0
        $child.Failed | Should -Be 0
        $child.Removed | Should -Be 2
        $child.Kinds | Should -BeExactly 'sql-database,sql-server'
        $child.Deletes | Should -Be 2
        $child.Violations | Should -Be 0
    }
}
