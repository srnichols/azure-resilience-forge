#Requires -Version 7.4
#Requires -Modules Pester

# The tests of the cleanup handler of the kind cosmos-account
# (src/scripts/dr-pipeline/stage-modules/restore/cleanup/cosmos-account.ps1). A handler is tested through the real executor, Invoke-RestoreCleanup of
# the stage-module framework, with -Confirm:$false (Invoke-DataRestoreArmDelete asks for a confirmation of the high impact that a non-interactive run cannot answer). The Azure
# calls go through the strict fake of az (New-DataRestoreMock) and a small stateful fake of Azure Resource Manager: the tags API of an account, the
# DELETE that answers nothing (the delete of a Cosmos DB account is asynchronous) and the reads that follow it until one answers 404.
# Nothing reaches Azure and no Cosmos DB account is restored here.

BeforeAll {
    . (Join-Path $PSScriptRoot '..' '..' 'data-service-restore' '_common.ps1')
    $script:RepoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..' '..' '..')).Path
    $script:Lib = Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'lib'
    $script:Handler = Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'stage-modules' 'restore' 'cleanup' 'cosmos-account.ps1'
    $script:ModuleState = Get-DataRestoreModuleState
    $script:NoAzure = Enter-OfflineEnvironment
    $script:ExitCodeBefore = Get-DataRestoreExitCodeState
    foreach ($name in 'ScanEngine.Common', 'ScanQuery', 'StageOrchestrator', 'RestoreProvider', 'ForgeRunTag') { Import-Module (Join-Path $script:Lib "$name.psm1") -ErrorAction Stop }
    Import-Module (Join-Path $script:Lib 'DataServiceRestore.Common.psm1') -ErrorAction Stop
    & (Get-Module RestoreProvider) { $script:CleanupDeleteTiming = @{ PollSeconds = 0.01; DefaultBudgetSeconds = 300 } }

    $script:Sub = '00000000-0000-0000-0000-000000000000'
    $script:Run = 'dr-20261107-0a1b2c3d'
    $script:TwinRg = "rg-forge-vtwin-$script:Run"
    $script:SourceCellRg = 'rg-forge-cell-src'
    $script:ProdRg = 'rg-prod-app'
    $script:CosmosApi = Get-DataRestoreApiVersion -Service 'cosmos-restore'
    $script:HandlerAst = [System.Management.Automation.Language.Parser]::ParseFile($script:Handler, [ref]$null, [ref]$null)

    function Get-AccountId {
        param([string]$Group = $script:TwinRg, [string]$Name = 'cosmos-0a1b2c3d4e')
        "/subscriptions/$script:Sub/resourceGroups/$Group/providers/Microsoft.DocumentDB/databaseAccounts/$Name"
    }

    function New-Context {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'A helper of a test: it builds an object in memory.')]
        param()
        New-DataRestoreTestContext -ArtifactsDir (Join-Path $TestDrive 'artifacts') -Option @{ sourceResourceId = (Get-AccountId -Group $script:ProdRg -Name 'cosmos-src-synthetic') }
    }

    function New-Ref {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'A helper of a test: it builds an object in memory.')]
        param([string]$Id = (Get-AccountId), [string]$RunId = $script:Run, [string]$Kind = 'cosmos-account')
        [pscustomobject]@{ kind = $Kind; resourceId = $Id; createdByRunId = $RunId }
    }

    function New-Doc {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'A helper of a test: it builds an object in memory.')]
        param([string]$Id = (Get-AccountId), [hashtable]$Tag = @{ drillId = $script:Run })
        @{ id = $Id; name = ($Id -split '/')[-1]; type = 'Microsoft.DocumentDB/databaseAccounts'; tags = $Tag; properties = @{ provisioningState = 'Succeeded' } }
    }

    # A fake of the tags API and of the delete of Azure Resource Manager: GET of the tags of an id in the store, GET of the id itself, and a DELETE that
    # answers nothing and is followed by Polls reads that still find the resource and then one that answers 404.
    function New-HandlerWorld {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'A helper of a test: it builds a fake in memory.')]
        param([hashtable[]]$Resource = @(), [int]$Polls = 1, [bool]$DeleteNotFound = $false)

        $store = @{}
        foreach ($item in $Resource) { $store[([string]$item['id']).ToLowerInvariant()] = $item }
        $log = [System.Collections.Generic.List[object]]::new()
        $state = @{ Deleting = @{}; Polls = $Polls; DeleteNotFound = $DeleteNotFound }
        $notFound = Get-DataRestoreMockFailure -Status 404 -Code 'ResourceNotFound'
        $broken = Get-DataRestoreMockFailure -Status 500 -Code 'InternalServerError'
        $reply = {
            param($Call)
            $path = ([string]$Call.Path) -replace '^https://management\.azure\.com(?=/)', ''
            $key = $path.ToLowerInvariant()
            $log.Add([pscustomobject]@{ Index = $Call.Index; Method = [string]$Call.Method; Path = $path; ApiVersion = [string]$Call.ApiVersion })
            $tagsSuffix = '/providers/microsoft.resources/tags/default'
            if ($Call.Method -ceq 'GET' -and $key.EndsWith($tagsSuffix, [System.StringComparison]::Ordinal)) {
                $owner = $key.Substring(0, $key.Length - $tagsSuffix.Length)
                if (-not $store.ContainsKey($owner)) { return $notFound }
                $document = @{ id = $path; name = 'default'; properties = @{} }
                if ($store[$owner].Contains('tags')) { $document['properties']['tags'] = $store[$owner]['tags'] }
                return $document
            }
            if ($Call.Method -ceq 'GET') {
                if (-not $store.ContainsKey($key)) { return $notFound }
                if ($state.Deleting.ContainsKey($key)) {
                    if ($state.Deleting[$key] -gt 0) { $state.Deleting[$key] = $state.Deleting[$key] - 1; return $store[$key] }
                    $store.Remove($key)
                    return $notFound
                }
                return $store[$key]
            }
            if ($Call.Method -ceq 'DELETE') {
                if (-not $store.ContainsKey($key) -or $state.DeleteNotFound) { return $notFound }
                $state.Deleting[$key] = [int]$state.Polls
                return $null
            }
            $broken
        }.GetNewClosure()
        $mock = New-DataRestoreMock -Route @(@{ Pattern = '.'; Reply = $reply })
        [pscustomobject]@{ Mock = $mock; Store = $store; Log = $log; State = $state }
    }

    function Get-Count {
        param([Parameter(Mandatory)][object]$World, [Parameter(Mandatory)][string]$Method, [string]$Like = '')
        @($World.Log.ToArray() | Where-Object { $_.Method -ceq $Method -and $_.Path -like "*$Like*" }).Count
    }
}

AfterAll {
    & (Get-Module RestoreProvider) { Remove-Variable -Name CleanupDeleteTiming -Scope Script -ErrorAction SilentlyContinue }
    Restore-DataRestoreExitCodeState -State $script:ExitCodeBefore
    Exit-OfflineEnvironment -State $script:NoAzure
    Remove-DataRestoreModuleSince -State $script:ModuleState
}

Describe 'cosmos-account handler: the file' {

    It 'holds only function definitions, and exactly the two functions that the executor derives from the kind id: Test-CosmosAccountProvenance and Remove-CosmosAccountResource' {
        $statements = @($script:HandlerAst.EndBlock.Statements)
        $statements.Count | Should -Be 2
        foreach ($statement in $statements) { $statement | Should -BeOfType ([System.Management.Automation.Language.FunctionDefinitionAst]) }
        @($statements | ForEach-Object { $_.Name } | Sort-Object) | Should -Be @('Remove-CosmosAccountResource', 'Test-CosmosAccountProvenance')
        $script:HandlerAst.ParamBlock | Should -BeNullOrEmpty
        $script:HandlerAst.BeginBlock | Should -BeNullOrEmpty
        $script:HandlerAst.ProcessBlock | Should -BeNullOrEmpty
    }

    It 'is ASCII, names no script-scope variable, holds no GUID and no api-version literal' {
        $text = [System.IO.File]::ReadAllText($script:Handler)
        @($text.ToCharArray() | Where-Object { [int]$_ -gt 127 }).Count | Should -Be 0
        $text | Should -Not -Match '\$script:'
        $guid = '[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}'
        @([regex]::Matches($text, $guid) | Where-Object { $_.Value -cne '00000000-0000-0000-0000-000000000000' }).Count | Should -Be 0
        $strings = @($script:HandlerAst.FindAll({ param($node) $node -is [System.Management.Automation.Language.StringConstantExpressionAst] }, $true) | ForEach-Object { $_.Value })
        @($strings | Where-Object { $_ -match '\b[0-9]{4}-[0-9]{2}-[0-9]{2}(-preview)?\b' }).Count | Should -Be 0
    }

    It 'imports the shared module inside the body of each function, with no -Force and no -Global' {
        foreach ($function in @($script:HandlerAst.EndBlock.Statements)) {
            $imports = @($function.Body.FindAll({ param($node) $node -is [System.Management.Automation.Language.CommandAst] -and $node.GetCommandName() -ceq 'Import-Module' }, $true))
            $imports.Count | Should -Be 1 -Because "$($function.Name) imports the shared module in its own body"
            $imports[0].Extent.Text | Should -Be "Import-Module -Name (Join-Path `$PSScriptRoot '..' '..' '..' 'lib' 'DataServiceRestore.Common.psm1') -ErrorAction Stop"
            $imports[0].Extent.Text | Should -Not -Match '-Force|-Global'
        }
    }

    It 'has one delete path and no second one: no verb DELETE in any letter case, no Remove-Az command, no loop, no sleep and no direct call of Azure' {
        $strings = @($script:HandlerAst.FindAll({ param($node) $node -is [System.Management.Automation.Language.StringConstantExpressionAst] }, $true) | ForEach-Object { $_.Value })
        @($strings | Where-Object { $_ -ieq 'DELETE' }).Count | Should -Be 0
        $commands = @($script:HandlerAst.FindAll({ param($node) $node -is [System.Management.Automation.Language.CommandAst] }, $true) | ForEach-Object { $_.GetCommandName() } | Where-Object { $_ })
        @($commands | Where-Object { $_ -like 'Remove-Az*' }).Count | Should -Be 0
        $commands | Should -Not -Contain 'Invoke-ScanAzRest'
        $commands | Should -Not -Contain 'Invoke-CleanupDelete'
        $commands | Should -Not -Contain 'Start-Sleep'
        $commands | Should -Not -Contain 'Wait-DataRestoreResource'
        @($commands | Where-Object { $_ -ceq 'Invoke-DataRestoreArmDelete' }).Count | Should -Be 1
        $loops = @($script:HandlerAst.FindAll({ param($node) $node -is [System.Management.Automation.Language.LoopStatementAst] }, $true))
        $loops.Count | Should -Be 0
    }

    It 'proves the account once in the Test function, and its Remove function proves nothing itself (the wrapper of the module proves once more)' {
        $test = $script:HandlerAst.EndBlock.Statements | Where-Object { $_.Name -ceq 'Test-CosmosAccountProvenance' }
        $remove = $script:HandlerAst.EndBlock.Statements | Where-Object { $_.Name -ceq 'Remove-CosmosAccountResource' }
        @($test.Body.FindAll({ param($node) $node -is [System.Management.Automation.Language.CommandAst] -and $node.GetCommandName() -ceq 'Test-DataRestoreRunProvenance' }, $true)).Count | Should -Be 1
        @($remove.Body.FindAll({ param($node) $node -is [System.Management.Automation.Language.CommandAst] -and $node.GetCommandName() -in @('Test-DataRestoreRunProvenance', 'Test-CosmosAccountProvenance', 'Test-RunTagProvenance') }, $true)).Count | Should -Be 0
    }

    It 'reads the api-version from the module inside the function, after the import, and passes -WhatIf on' {
        $remove = $script:HandlerAst.EndBlock.Statements | Where-Object { $_.Name -ceq 'Remove-CosmosAccountResource' }
        $text = $remove.Body.Extent.Text
        $text | Should -Match 'Get-DataRestoreApiVersion -Service ''cosmos-restore'''
        $text.IndexOf('Import-Module') | Should -BeLessThan $text.IndexOf('Get-DataRestoreApiVersion')
        $text | Should -Match '-WhatIf:\$WhatIfPreference'
        @($remove.Body.ParamBlock.Parameters | ForEach-Object { $_.Name.VariablePath.UserPath }) | Should -Be @('Ref', 'Context')
    }
}

Describe 'cosmos-account handler: through the real cleanup executor' {

    BeforeEach {
        Push-Location -LiteralPath $TestDrive
    }

    AfterEach {
        Pop-Location
    }

    It 'removes an account that the run-id tag proves this run created: one DELETE, then reads until the account is gone, and nothing is waited for by the handler' {
        $context = New-Context
        $world = New-HandlerWorld -Resource @(New-Doc) -Polls 2
        $outcome = Invoke-RestoreCleanup -CleanupRefs @(New-Ref) -Context $context -Confirm:$false
        @($outcome.removed).Count | Should -Be 1
        @($outcome.failed).Count | Should -Be 0
        @($outcome.removed)[0].kind | Should -BeExactly 'cosmos-account'
        @($outcome.removed)[0].resourceId | Should -BeExactly (Get-AccountId)
        $deletes = @($world.Log.ToArray() | Where-Object { $_.Method -ceq 'DELETE' })
        $deletes.Count | Should -Be 1
        $deletes[0].Path | Should -BeExactly (Get-AccountId)
        $deletes[0].ApiVersion | Should -BeExactly $script:CosmosApi
        (Get-Count $world 'GET' 'cosmos-0a1b2c3d4e') | Should -BeGreaterThan 2
        $world.Store.ContainsKey((Get-AccountId).ToLowerInvariant()) | Should -BeFalse
    }

    It 'reads the proof twice for one removed ref and no more: once in the Test function of the executor and once in the wrapper of the module' {
        $world = New-HandlerWorld -Resource @(New-Doc)
        [void](Invoke-RestoreCleanup -CleanupRefs @(New-Ref) -Context (New-Context) -Confirm:$false)
        (Get-Count $world 'GET' '/providers/Microsoft.Resources/tags/default') | Should -Be 2
    }

    It 'skips an account that is not there, without a delete' {
        $world = New-HandlerWorld
        $outcome = Invoke-RestoreCleanup -CleanupRefs @(New-Ref) -Context (New-Context) -Confirm:$false
        @($outcome.skipped).Count | Should -Be 1
        @($outcome.skipped)[0].reason | Should -BeExactly 'not-found'
        @($outcome.removed).Count | Should -Be 0
        @($outcome.failed).Count | Should -Be 0
        (Get-Count $world 'DELETE') | Should -Be 0
    }

    It 'skips an account that is gone when the delete arrives (a 404 on the DELETE is skipped)' {
        $world = New-HandlerWorld -Resource @(New-Doc) -DeleteNotFound $true
        $outcome = Invoke-RestoreCleanup -CleanupRefs @(New-Ref) -Context (New-Context) -Confirm:$false
        @($outcome.skipped).Count | Should -Be 1
        @($outcome.removed).Count | Should -Be 0
        @($outcome.failed).Count | Should -Be 0
        (Get-Count $world 'DELETE') | Should -Be 1
    }

    It 'a second pass over the same refs skips all of them' {
        $world = New-HandlerWorld -Resource @(New-Doc)
        $context = New-Context
        $first = Invoke-RestoreCleanup -CleanupRefs @(New-Ref) -Context $context -Confirm:$false
        @($first.removed).Count | Should -Be 1
        $second = Invoke-RestoreCleanup -CleanupRefs @(New-Ref) -Context $context -Confirm:$false
        @($second.skipped).Count | Should -Be 1
        @($second.removed).Count | Should -Be 0
        (Get-Count $world 'DELETE') | Should -Be 1
    }

    It 'does not remove an account that is not proven this run''s, and reports it as failed: <Name>' -ForEach @(
        @{ Name = 'an account with no run-id tag'; Tag = @{}; Reason = 'not-tagged' }
        @{ Name = 'an account with other tags only'; Tag = @{ owner = 'someone' }; Reason = 'not-tagged' }
        @{ Name = 'another run''s account'; Tag = @{ drillId = 'dr-20261107-ffffffff' }; Reason = 'tag-mismatch' }
        @{ Name = 'a run id in another letter case'; Tag = @{ drillId = 'DR-20261107-0A1B2C3D' }; Reason = 'tag-mismatch' }
    ) {
        $world = New-HandlerWorld -Resource @(New-Doc -Tag $Tag)
        $outcome = Invoke-RestoreCleanup -CleanupRefs @(New-Ref) -Context (New-Context) -Confirm:$false
        @($outcome.failed).Count | Should -Be 1
        @($outcome.failed)[0].reason | Should -BeExactly 'not-proven'
        @($outcome.failed)[0].detail | Should -BeExactly $Reason
        @($outcome.removed).Count | Should -Be 0
        (Get-Count $world 'DELETE') | Should -Be 0
        $world.Store.ContainsKey((Get-AccountId).ToLowerInvariant()) | Should -BeTrue
    }

    It 'does not remove a ref that carries another run id: the executor refuses it before the handler is loaded' {
        $world = New-HandlerWorld -Resource @(New-Doc)
        $outcome = Invoke-RestoreCleanup -CleanupRefs @(New-Ref -RunId 'dr-20261107-ffffffff') -Context (New-Context) -Confirm:$false
        @($outcome.failed).Count | Should -Be 1
        @($outcome.failed)[0].reason | Should -BeExactly 'run-id-mismatch'
        @($world.Log).Count | Should -Be 0
    }

    It 'never touches the source account or an account of the source CELL group: the executor protects the group and no call is made' {
        $world = New-HandlerWorld -Resource @(New-Doc -Id (Get-AccountId -Group $script:SourceCellRg))
        $outcome = Invoke-RestoreCleanup -CleanupRefs @(New-Ref -Id (Get-AccountId -Group $script:SourceCellRg)) -Context (New-Context) -Confirm:$false
        @($outcome.failed).Count | Should -Be 1
        @($outcome.failed)[0].reason | Should -BeExactly 'source-protected'
        @($world.Log).Count | Should -Be 0
    }

    It 'never touches an account of the production group of the manifest even when it carries the run-id tag: the proof refuses it without a read' {
        $id = Get-AccountId -Group $script:ProdRg -Name 'cosmos-src-synthetic'
        $world = New-HandlerWorld -Resource @(New-Doc -Id $id)
        $outcome = Invoke-RestoreCleanup -CleanupRefs @(New-Ref -Id $id) -Context (New-Context) -Confirm:$false
        @($outcome.failed).Count | Should -Be 1
        @($outcome.failed)[0].reason | Should -BeExactly 'not-proven'
        @($outcome.failed)[0].detail | Should -Not -BeNullOrEmpty
        @($outcome.removed).Count | Should -Be 0
        @($world.Log).Count | Should -Be 0
    }

    It 'never removes an id of a group or of a subscription: <Name>' -ForEach @(
        @{ Name = 'the twin group'; Which = 'twin' }
        @{ Name = 'a group that is not the twin group'; Which = 'other' }
        @{ Name = 'the subscription'; Which = 'subscription' }
    ) {
        $id = switch ($Which) {
            'twin' { "/subscriptions/$script:Sub/resourceGroups/$script:TwinRg" }
            'other' { "/subscriptions/$script:Sub/resourceGroups/rg-other" }
            'subscription' { "/subscriptions/$script:Sub" }
        }
        $world = New-HandlerWorld -Resource @(New-Doc)
        $outcome = Invoke-RestoreCleanup -CleanupRefs @(New-Ref -Id $id) -Context (New-Context) -Confirm:$false
        @($outcome.removed).Count | Should -Be 0
        @($outcome.failed).Count | Should -Be 1
        (Get-Count $world 'DELETE') | Should -Be 0
    }

    It 'never removes a resource that is not a Cosmos DB account, whatever its tag says (the kind and the type of the id must agree)' {
        $id = "/subscriptions/$script:Sub/resourceGroups/$script:TwinRg/providers/Microsoft.Storage/storageAccounts/stg0a1b2c3d4e"
        $world = New-HandlerWorld -Resource @(New-Doc -Id $id)
        $outcome = Invoke-RestoreCleanup -CleanupRefs @(New-Ref -Id $id) -Context (New-Context) -Confirm:$false
        @($outcome.removed).Count | Should -Be 0
        @($outcome.failed).Count | Should -Be 1
        (Get-Count $world 'DELETE') | Should -Be 0
    }

    It 'lists a proven ref as wouldRemove and deletes nothing under -WhatIf' {
        $world = New-HandlerWorld -Resource @(New-Doc)
        $outcome = Invoke-RestoreCleanup -CleanupRefs @(New-Ref) -Context (New-Context) -WhatIf
        @($outcome.wouldRemove).Count | Should -Be 1
        @($outcome.removed).Count | Should -Be 0
        (Get-Count $world 'DELETE') | Should -Be 0
    }

    It 'reports a failing service as failed and never throws: a 500 on the DELETE' {
        $world = New-HandlerWorld -Resource @(New-Doc)
        Add-DataRestoreRoute -Mock $world.Mock -Route @(@{ Method = 'DELETE'; Pattern = '/databaseAccounts/'; Fail = @{ Status = 500; Code = 'InternalServerError' } })
        $outcome = Invoke-RestoreCleanup -CleanupRefs @(New-Ref) -Context (New-Context) -Confirm:$false
        @($outcome.failed).Count | Should -Be 1
        @($outcome.removed).Count | Should -Be 0
    }

    It 'removes the accounts of a list one by one in the order given, and one failing handler does not stop the others' {
        $first = Get-AccountId -Name 'cosmos-aaaaaaaaaa'
        $second = Get-AccountId -Name 'cosmos-bbbbbbbbbb'
        [void](New-HandlerWorld -Resource @((New-Doc -Id $first -Tag @{}), (New-Doc -Id $second)))
        $outcome = Invoke-RestoreCleanup -CleanupRefs @((New-Ref -Id $first), (New-Ref -Id $second)) -Context (New-Context) -Confirm:$false
        @($outcome.failed | ForEach-Object { $_.resourceId }) | Should -Be @($first)
        @($outcome.removed | ForEach-Object { $_.resourceId }) | Should -Be @($second)
    }
}

Describe 'cosmos-account handler: the module is imported by the handler itself' {

    It 'answers the proof in a fresh process that loaded only the executor and the fake of az, because the handler imports the shared module' {
        $failureText = Get-DataRestoreMockFailureText -Status 404 -Code 'ResourceNotFound'
        $child = @'
$ErrorActionPreference = 'Stop'
. $env:COSMOS_TEST_COMMON
foreach ($name in 'ScanEngine.Common', 'ScanQuery', 'StageOrchestrator', 'RestoreProvider', 'ForgeRunTag') { Import-Module (Join-Path $env:COSMOS_TEST_LIB "$name.psm1") }
if ($null -ne (Get-Module -Name DataServiceRestore.Common)) { throw 'the shared module was loaded before the handler' }
function global:az { $global:LASTEXITCODE = 1; $env:COSMOS_TEST_FAIL }
. $env:COSMOS_TEST_HANDLER
$context = New-DataRestoreTestContext -ArtifactsDir $env:COSMOS_TEST_ART -Option @{ sourceResourceId = ($env:COSMOS_TEST_ID -replace 'rg-forge-vtwin-[^/]+', 'rg-prod-app') }
$ref = [pscustomobject]@{ kind = 'cosmos-account'; resourceId = $env:COSMOS_TEST_ID; createdByRunId = $context.RunId }
$answer = Test-CosmosAccountProvenance -Ref $ref -Context $context
if ($null -eq (Get-Module -Name DataServiceRestore.Common)) { throw 'the handler did not import the shared module' }
[pscustomobject]@{ exists = $answer.exists; proven = $answer.proven; reason = $answer.reason } | ConvertTo-Json -Compress
'@
        $env:COSMOS_TEST_COMMON = Join-Path $script:RepoRoot 'tests' 'data-service-restore' '_common.ps1'
        $env:COSMOS_TEST_LIB = $script:Lib
        $env:COSMOS_TEST_HANDLER = $script:Handler
        $env:COSMOS_TEST_FAIL = $failureText
        $env:COSMOS_TEST_ART = Join-Path $TestDrive 'child-artifacts'
        $env:COSMOS_TEST_ID = Get-AccountId
        try {
            $output = @(& pwsh -NoProfile -NonInteractive -Command $child 2>&1 | ForEach-Object { "$_" })
        }
        finally {
            foreach ($name in 'COSMOS_TEST_COMMON', 'COSMOS_TEST_LIB', 'COSMOS_TEST_HANDLER', 'COSMOS_TEST_FAIL', 'COSMOS_TEST_ART', 'COSMOS_TEST_ID') { Remove-Item -Path "Env:\$name" -ErrorAction SilentlyContinue }
        }
        ($output | Select-Object -Last 1) | Should -BeExactly '{"exists":false,"proven":false,"reason":"not-found"}' -Because ($output -join ' | ')
    }
}
